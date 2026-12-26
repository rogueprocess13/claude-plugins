#!/usr/bin/env bash
# test-fleet-dispatch.sh — unit tests for fleet-dispatch.sh
# Tests dispatch logic with mock Linear API responses.
# Usage: bash test-fleet-dispatch.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TAP_LIB_DIR="$(cd "$LIB_DIR/../../ticket-auto-pipeline/lib" && pwd)"
source "$TAP_LIB_DIR/manifest-write.sh"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# ── Mock helpers ─────────────────────────────────────────────────────────────────

_setup_workspace() {
  mktemp -d
}

# _wait_live <pgrep -f pattern> — wait until a just-started worker stand-in is
# visible to pgrep under its own command line (the exec has happened). A fixed
# short sleep was too short on a loaded host.
_wait_live() {
  local n=0
  while [ "$n" -lt 100 ]; do
    pgrep -f "$1" >/dev/null 2>&1 && return 0
    sleep 0.1
    n=$((n + 1))
  done
  return 1
}

# Mock: get_issue and get_epics_by_label, both returning UNWRAPPED data
# (tracker-client-consolidation — no direct GraphQL query in fleet-dispatch.sh
# anymore). fleet_dispatch_initiative's Step 1 always calls get_issue on the
# initiative id first (to preserve the distinct "not found" vs "not in
# execution state" messages a label-filtered list alone can't make), then
# get_epics_by_label for the children-with-priority shape. get_issue is also
# called per blocked-by target further down, so its mock must dispatch on
# argument rather than answering unconditionally.
_mock_get_issue_epic_state_execution() {
  get_issue() {
    case "$1" in
    INIT-42) echo '{"identifier":"INIT-42","labels":{"nodes":[{"name":"state:execution"},{"name":"INIT-42"}]}}' ;;
    *) return 1 ;;
    esac
  }
}

_mock_get_issue_epic_no_execution() {
  get_issue() {
    case "$1" in
    INIT-42) echo '{"identifier":"INIT-42","labels":{"nodes":[{"name":"INIT-42"}]}}' ;;
    *) return 1 ;;
    esac
  }
}

_mock_get_issue_epic_and_blocker_done() {
  get_issue() {
    case "$1" in
    INIT-42) echo '{"identifier":"INIT-42","labels":{"nodes":[{"name":"state:execution"}]}}' ;;
    CRE-100) echo '{"identifier":"CRE-100","state":{"name":"Done"},"labels":{"nodes":[]}}' ;;
    *) return 1 ;;
    esac
  }
}

# get_epics_by_label returns a bare unwrapped array — one object per epic
# carrying the label, same shape linear-api.sh's real function produces.
_mock_epics_by_label_with_children() {
  get_epics_by_label() {
    echo '[{"identifier":"INIT-42","labels":{"nodes":[{"name":"state:execution"}]},"children":{"nodes":[
        {"identifier":"CRE-101","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"planned"}]},"priority":3},
        {"identifier":"CRE-102","state":{"name":"In Progress"},"labels":{"nodes":[{"name":"planned"}]},"priority":1},
        {"identifier":"CRE-103","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"planned"},{"name":"blocked-by:CRE-100"}]},"priority":2}
      ]}}]'
  }
}

# No-op — retained only for call-site compatibility. Every epic mock this
# was historically paired with omits `.description` entirely, and
# _get_epic_description's `.description // ""` already reads an absent
# field as "no directive" (ensure_epic_branch returns 0/no-op on that) with
# no override needed. tracker-client-consolidation made get_issue do double
# duty — Step 1's own epic fetch, not just the directive check's — so an
# unconditional override here would clobber whichever get_issue mock the
# epic-population helper it's paired with just installed.
_mock_epic_no_directive() {
  :
}

# ── Manifest seed helpers (tracker-planner-and-fallback-cutover, 3.9) ─────────────
# fleet_dispatch_initiative no longer reads get_issue/get_epics_by_label for
# epic eligibility, children enumeration, or blocked-by resolution — these
# replace the _mock_get_issue_epic_*/_mock_epics_by_label_* helpers above
# with real manifest writes. write_epic_manifest/write_ticket_manifest/
# stamp_epic_dispatch/stamp_ticket_dispatch are already in scope inside a
# subshell that has sourced fleet-dispatch.sh (it guard-sources
# manifest-write.sh itself) — no separate source needed here.

# _seed_epic <repos_root> <epic_id> <dispatch:true|false> [child_tid ...]
_seed_epic() {
  local repos_root="$1" epic_id="$2" dispatch="$3"
  shift 3
  local children_json='[]'
  if [ "$#" -gt 0 ]; then
    children_json=$(printf '%s\n' "$@" | jq -R -s -c 'split("\n") | map(select(length > 0))')
  fi
  REPOS_ROOT="$repos_root" write_epic_manifest "$epic_id" "epic/x" "per-ticket" "manual" "$children_json" >/dev/null
  [ "$dispatch" = "true" ] && REPOS_ROOT="$repos_root" stamp_epic_dispatch "$epic_id" >/dev/null
  return 0
}

# _seed_readiness <repos_root> <tid> <status:ready|not-ready> [missing_json]
# Reaches directly into the manifest's `ready` field via jq rather than
# set_ticket_readiness — several existing tests in this suite stub `flock`
# globally to exercise the queue-append contention/dead-letter paths, and
# set_ticket_readiness takes its own manifest flock internally
# (_manifest_lock); a fixture helper must not silently no-op under
# an unrelated test's flock mock. Same "no dedicated writer for this shape —
# reach in directly" precedent test-gate-check.sh already uses for the
# `flags` field.
_seed_readiness() {
  local repos_root="$1" tid="$2" status="$3" missing="${4:-[]}"
  local manifest_path
  manifest_path=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  local content
  content=$(jq -c --arg status "$status" --argjson missing "$missing" \
    '.ready = {status: $status, checked_at: "2026-01-01T00:00:00Z", missing: $missing, advisory: [], waived: {}}' \
    "$manifest_path") || return 1
  echo "$content" >"$manifest_path"
}

# _seed_stage <repos_root> <tid> <stage>: the manifest's `stage`.
_seed_stage() {
  local p
  p=$(REPOS_ROOT="$1" get_ticket_manifest_path "$2") || return 1
  jq -c --arg s "$3" '.stage = $s' "$p" >"$p.tmp" && mv "$p.tmp" "$p"
}

# _seed_child <repos_root> <tid> <epic_id> <dispatch:true|false> [blocked_by_csv] [readiness]
# readiness (dor-readiness-gate-foundation task 7.7): "ready" (default — every
# pre-existing call site keeps exercising blocked-by/enqueue logic
# unaffected by the readiness gate), "not-ready", or "none" (seeds no `ready`
# field at all, exercising ensure_ticket_readiness's self-healing live
# computation — with no LINEAR_API_KEY/body available in this test
# environment, that live computation resolves `unavailable`, which the
# dispatch/detect readiness gate correctly treats as not-ready).
_seed_child() {
  local repos_root="$1" tid="$2" epic_id="$3" dispatch="$4" blocked_csv="${5:-}" readiness="${6:-ready}"
  local blocked_json='[]'
  if [ -n "$blocked_csv" ]; then
    blocked_json=$(echo "$blocked_csv" | tr ',' '\n' | jq -R -s -c 'split("\n") | map(select(length > 0))')
  fi
  REPOS_ROOT="$repos_root" write_ticket_manifest "$tid" "$epic_id" "bug" "$blocked_json" >/dev/null
  if [ "$dispatch" = "true" ]; then
    REPOS_ROOT="$repos_root" stamp_ticket_dispatch "$tid" >/dev/null
    # A dispatched child has started: past the first stage. One that never
    # started is a lost child (dispatch-faults-everywhere B2), which the
    # tests of test-fleet-dispatch-waits.sh seed on purpose.
    _seed_stage "$repos_root" "$tid" "In Progress"
  fi
  case "$readiness" in
  none) ;;
  not-ready) _seed_readiness "$repos_root" "$tid" "not-ready" '["SCOPE_MISSING"]' ;;
  *) _seed_readiness "$repos_root" "$tid" "ready" ;;
  esac
  return 0
}

# _seed_blocker_done <workspace> <tid> — a completed pipeline log line, so
# ticket_pipeline_terminal_done reports this blocker Done. Absence of any
# log line (the default) reads as "not yet Done" — no separate "in
# progress" seed is needed for that case.
_seed_blocker_done() {
  local ws="$1" tid="$2"
  mkdir -p "$ws"
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >>"${ws}/${tid}-pipeline.log"
}

# ── Tests ───────────────────────────────────────────────────────────────────────

test_dispatch_no_linear_api() {
  local ws
  ws=$(_setup_workspace)
  # tracker-planner-and-fallback-cutover (3.9): dispatch is manifest-only
  # now, so linear-api.sh availability no longer matters here at all — an
  # initiative with no local epic manifest reports that directly.
  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh' 2>/dev/null
    fleet_dispatch_initiative 'INIT-99' '$ws' 2>&1
  " 2>/dev/null || true)
  grep -qi "no local epic manifest" <<<"$output" && return 0 || {
    echo "output: $output"
    return 1
  }
}

test_dispatch_missing_initiative_arg() {
  local ws
  ws=$(_setup_workspace)

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh' 2>/dev/null
    fleet_dispatch_initiative '' '$ws' 2>&1
  " 2>/dev/null || true)
  grep -qi "required" <<<"$output" && return 0 || {
    echo "output: $output"
    return 1
  }
}

test_dispatch_no_state_execution() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-nose REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic)
    _seed_epic '$repos_root' INIT-42 false
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"
  grep -qi "not in execution" <<<"$output" && return 0 || {
    echo "output: $output"
    return 1
  }
}

test_dispatch_no_child_tickets() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-nochild REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic)
    _seed_epic '$repos_root' INIT-42 true
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"
  grep -qi "no child tickets\|no dispatchable" <<<"$output" && return 0 || {
    echo "output: $output"
    return 1
  }
}

# Shared manifest fixture matching the old _mock_epics_by_label_with_children
# shape: CRE-101 eligible (dispatch:false, unblocked), CRE-102 already
# dispatched (dispatch:true — the manifest model's only "already moving"
# signal, replacing the old live "In Progress" state check), CRE-103
# eligible but blocked-by CRE-100.
_seed_with_children_fixture() {
  local repos_root="$1"
  _seed_epic "$repos_root" INIT-42 true CRE-101 CRE-102 CRE-103
  _seed_child "$repos_root" CRE-101 INIT-42 false
  _seed_child "$repos_root" CRE-102 INIT-42 true
  _seed_child "$repos_root" CRE-103 INIT-42 false CRE-100
}

test_dispatch_with_children_extracts_correctly() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-children REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"
  # CRE-101: dispatch:false, unblocked → should be enqueued
  # CRE-102: dispatch:true already → skipped
  # CRE-103: dispatch:false but blocked-by CRE-100 (no completed log) → skipped
  grep -q "CRE-101" <<<"$output" && return 0 || {
    echo "output: $output"
    return 1
  }
}

# tracker-client-consolidation design R1 (retargeted at the manifest path by
# 3.9): the enumeration must assert a NON-EMPTY dispatchable set from a
# realistic fixture, not merely "does not crash".
test_dispatch_epics_by_label_site_yields_non_empty_dispatch() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-nonempty REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  local enqueued
  enqueued=$(echo "$output" | grep -c '\[DRY-RUN\] would enqueue:' || true)
  [ "$enqueued" -gt 0 ] || {
    echo "expected a non-empty enqueue set; output: $output" >&2
    return 1
  }
}

test_dispatch_blocker_done_unblocks() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-unblock REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_blocker_done)
    _seed_epic '$repos_root' INIT-42 true CRE-103
    _seed_child '$repos_root' CRE-103 INIT-42 false CRE-100
    _seed_blocker_done '$ws' CRE-100
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"
  # CRE-103: blocker CRE-100 is Done → should be enqueued
  grep -q "CRE-103" <<<"$output" && return 0 || {
    echo "output: $output"
    return 1
  }
}

# GitHub #770: a cancelled blocker (manifest stage Canceled) never releases a
# dependent — even one whose earlier run completed with no PR, which alone
# reads as Done — and dispatch names it as the reason.
_seed_cancelled() {
  local repos_root="$1" tid="$2" p
  p=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "$tid") || return 1
  jq -c '.stage = "Canceled"' "$p" >"$p.tmp" && mv "$p.tmp" "$p"
}

test_dispatch_cancelled_blocker_keeps_dependent_blocked() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-cancel-blocker REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_blocker_done _seed_cancelled)
    _seed_epic '$repos_root' INIT-42 true CRE-103
    _seed_child '$repos_root' CRE-103 INIT-42 false CRE-100
    _seed_child '$repos_root' CRE-100 INIT-41 true
    _seed_blocker_done '$ws' CRE-100
    _seed_cancelled '$repos_root' CRE-100
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root" "$ws"
  grep -q 'blocked by CRE-100 (cancelled' <<<"$output" &&
    grep -q '^  blocked CRE-103$' <<<"$output" &&
    ! grep -q 'would enqueue: .*CRE-103' <<<"$output" &&
    grep -q 'blocked 1 ' <<<"$output" || {
    echo "output: $output"
    return 1
  }
}

# A cancelled child is never dispatched, and is named on every pass.
test_dispatch_skips_cancelled_child() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-cancel-child REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_cancelled)
    _seed_epic '$repos_root' INIT-42 true CRE-101 CRE-102
    _seed_child '$repos_root' CRE-101 INIT-42 false
    _seed_child '$repos_root' CRE-102 INIT-42 false
    _seed_cancelled '$repos_root' CRE-102
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root" "$ws"
  grep -q '^  cancelled CRE-102 ' <<<"$output" &&
    grep -q 'would enqueue: .*CRE-101' <<<"$output" &&
    ! grep -q 'would enqueue: .*CRE-102' <<<"$output" || {
    echo "output: $output"
    return 1
  }
}

# GitHub #1090: a child run by hand with /ticket-auto keeps dispatch:false
# after it is finished. Dispatch skips it, named as finished, whether the
# manifest says Done or only the pipeline log does (here with a
# maintenance line after the outcome, GitHub #1089). An unfinished child
# with dispatch:false is still dispatched.
test_dispatch_skips_finished_child() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  mkdir -p "$ws"
  printf '%s\n' '2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6' \
    '2026-01-01T00:00:01Z|MAINTENANCE|maintenance|done|clean' >"$ws/CRE-103-pipeline.log"

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-finished-child REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child)
    _seed_epic '$repos_root' INIT-42 true CRE-101 CRE-102 CRE-103
    _seed_child '$repos_root' CRE-101 INIT-42 false
    _seed_child '$repos_root' CRE-102 INIT-42 false
    _seed_stage '$repos_root' CRE-102 Done
    _seed_child '$repos_root' CRE-103 INIT-42 false
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root" "$ws"
  grep -q '^  skip CRE-102 (finished: manifest stage Done)' <<<"$output" &&
    grep -q '^  skip CRE-103 (finished: pipeline log done)' <<<"$output" &&
    grep -q 'would enqueue: .*CRE-101' <<<"$output" &&
    ! grep -q 'would enqueue: .*CRE-10[23]' <<<"$output" || {
    echo "output: $output"
    return 1
  }
}

# two-user-split P3b: a child whose manifest control was refused is not
# dispatched: "empty" must not read as "not dispatched" or "no blockers".
# Without a two-user deployment exit 2 (malformed) changes nothing.
_dispatch_with_refused_reads() { # <0 refused | 1 not two-user>
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-refused REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child)
    _seed_epic '$repos_root' INIT-42 true CRE-101 CRE-102 CRE-103
    _seed_child '$repos_root' CRE-101 INIT-42 false
    _seed_child '$repos_root' CRE-102 INIT-42 false
    _seed_child '$repos_root' CRE-103 INIT-42 false CRE-100
    eval \"real_\$(declare -f get_ticket_manifest_field)\"
    get_ticket_manifest_field() {
      case \"\$1 \$2\" in 'CRE-102 dispatch' | 'CRE-103 blocked_by') return 2 ;; esac
      real_get_ticket_manifest_field \"\$@\"
    }
    manifest_refused() { [ \"\$1\" -eq 2 ] && return $1; return 1; }
    # The library is sourced again on the way: keep these two.
    readonly -f get_ticket_manifest_field manifest_refused
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true
  rm -rf "$repos_root" "$ws"
}
test_dispatch_skips_a_child_whose_manifest_is_refused() {
  local output
  output=$(_dispatch_with_refused_reads 0)
  grep -q '^  skip CRE-102 (its manifest was refused' <<<"$output" &&
    grep -q '^  skip CRE-103 (its manifest was refused' <<<"$output" &&
    grep -q 'would enqueue: .*CRE-101' <<<"$output" &&
    ! grep -Eq 'would enqueue: .*CRE-10[23]' <<<"$output" || {
    echo "output: $output"
    return 1
  }
  output=$(_dispatch_with_refused_reads 1)
  grep -q 'would enqueue: .*CRE-102' <<<"$output" && grep -q 'would enqueue: .*CRE-103' <<<"$output"
}

# epic-cleanup-sweep: the cleanup ticket is created by create.sh, so its own
# manifest says initiative `_adhoc`, dispatch false. It is dispatched because
# the epic's children[] lists it, not because of its own initiative field.
test_dispatch_enqueues_adhoc_child_listed_in_children() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-adhoc-child REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child)
    _seed_epic '$repos_root' TST-40 true TST-41 TST-42
    _seed_child '$repos_root' TST-41 TST-40 true
    _seed_child '$repos_root' TST-42 _adhoc false
    [ \"\$(get_ticket_manifest_field TST-42 initiative)\" = '_adhoc' ] || echo 'FIXTURE: not _adhoc'
    fleet_dispatch_initiative 'TST-40' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root" "$ws"
  ! grep -q 'FIXTURE' <<<"$output" &&
    grep -q 'would enqueue: .*TST-42' <<<"$output" &&
    ! grep -q 'would enqueue: .*TST-41' <<<"$output" || {
    echo "output: $output"
    return 1
  }
}

# epic-cleanup-sweep: a cancelled cleanup ticket does not hold its epic, so
# the dispatch pass does not say the epic cannot integrate. Any other
# cancelled child of the same epic still gets that message.
test_dispatch_cancelled_cleanup_ticket_has_no_cannot_integrate_message() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-cancel-cleanup REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_cancelled)
    _seed_epic '$repos_root' TST-40 true TST-41 TST-42 TST-43
    _seed_child '$repos_root' TST-41 TST-40 false
    _seed_child '$repos_root' TST-42 _adhoc false
    _seed_child '$repos_root' TST-43 TST-40 false
    set_epic_cleanup_ticket TST-40 TST-42 >/dev/null || echo 'FIXTURE: mark failed'
    _seed_cancelled '$repos_root' TST-42
    _seed_cancelled '$repos_root' TST-43
    fleet_dispatch_initiative 'TST-40' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root" "$ws"
  ! grep -q 'FIXTURE' <<<"$output" &&
    grep -q '^  cancelled TST-42 ' <<<"$output" &&
    ! grep -q 'TST-42.*cannot integrate' <<<"$output" &&
    grep -q '^  cancelled TST-43 .*cannot integrate' <<<"$output" &&
    ! grep -q 'would enqueue: .*TST-42' <<<"$output" &&
    grep -q 'would enqueue: .*TST-41' <<<"$output" || {
    echo "output: $output"
    return 1
  }
}

# The log record /ticket-cancel writes is terminal for every fleet reader:
# no resume, no detector, no "needs attention" entry.
test_cancelled_outcome_is_terminal_for_fleet() {
  local ws
  ws=$(_setup_workspace)
  {
    echo "2026-01-01T00:00:00Z|META|schema|info|1"
    echo "2026-01-01T00:00:01Z|IMPLEMENT|implement|waiting|spawned"
    echo "2026-01-01T00:00:02Z|META|cancel|info|reason=obsolete; from=Ready; by=operator"
    echo "2026-01-01T00:00:02Z|META|outcome|info|cancelled: obsolete"
  } >"$ws/CRE-9-pipeline.log"

  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-cancel-terminal
    source '$LIB_DIR/fleet-dispatch.sh'
    source '$LIB_DIR/fleet-detect.sh'
    echo \"state=\$(fleet_ticket_terminal_state CRE-9 '$ws/CRE-9-pipeline.log')\"
    _pipeline_genuinely_terminal CRE-9 '$ws' && echo terminal=yes
    _pipeline_is_held CRE-9 '$ws' || echo held=no
    echo \"attention=[\$(_pipeline_attention_entry CRE-9 '$ws')]\"
  " 2>/dev/null || true)
  local py="unknown"
  if command -v python3 >/dev/null 2>&1; then
    py=$(cd "$LIB_DIR/.." && python3 -c "
import sys
sys.path.insert(0, '.')
from fleetd import supervisor
print(supervisor._log_reached_terminal('$ws', 'CRE-9'))" 2>/dev/null) || py="error"
  fi
  rm -rf "$ws"
  grep -q '^state=done$' <<<"$output" && grep -q '^terminal=yes$' <<<"$output" &&
    grep -q '^held=no$' <<<"$output" && grep -q '^attention=\[\]$' <<<"$output" &&
    [ "$py" = "True" ] || {
    echo "output: $output py=$py"
    return 1
  }
}

test_dispatch_dry_run_no_write() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  local queue_file
  queue_file="/tmp/fleet-test-dry-run-spawn-queue.jsonl"
  rm -f "$queue_file"

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-dry-run REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"
  grep -qi "DRY-RUN" <<<"$output" && return 0 || {
    echo "output: $output"
    return 1
  }
}

test_dispatch_queue_idempotent() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  local queue_file
  queue_file="${ws}/fleet-test-idem-spawn-queue.jsonl"
  rm -f "$queue_file"

  bash -c "
    FLEET_INSTANCE_ID=test-idem REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1 >/dev/null
  " 2>/dev/null || true

  # Run again → should not duplicate. tracker-planner-and-fallback-cutover
  # (3.9): a real (non-dry-run) enqueue now stamps the child manifest's own
  # dispatch flag at the same point (task 1.6), so a re-run excludes CRE-101
  # from the dispatchable set one step earlier than the queue-file
  # "already queued" check this test used to key on — that check still
  # exists (Step 5) but is no longer reachable for THIS re-run shape. The
  # underlying idempotency property is "enqueued 0" and exactly one queue
  # line, which is what genuinely matters here.
  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-idem REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  local cre101_count
  cre101_count=$(grep -c '"tid":"CRE-101"' "$queue_file" 2>/dev/null || true)
  rm -rf "$repos_root"
  if grep -q "enqueued 0 ticket(s)" <<<"$output" && [ "$cre101_count" = "1" ]; then
    return 0
  fi
  echo "output: $output; CRE-101 queue lines: $cre101_count"
  return 1
}

test_dispatch_fleet_max_concurrent_enforced() {
  local ws
  ws=$(_setup_workspace)
  local queue_file
  queue_file="/tmp/fleet-test-cap-spawn-queue.jsonl"
  rm -f "$queue_file"

  # Create 2 LIVE pipelines: a log without an outcome line does not consume
  # a slot by itself (live-only capacity) — the run-registry pid must be
  # actually alive. Use sleep children so kill -0 succeeds.
  sleep 30 &
  local act1_pid=$!
  sleep 30 &
  local act2_pid=$!
  # Kill the sleepers on every exit path — a failure inside the dispatch
  # subshell below must not leak 30-second processes.
  trap 'kill "$act1_pid" "$act2_pid" 2>/dev/null || true' EXIT
  _plog() {
    local dir="$1" tid="$2" phase="$3" step="$4" status="$5" msg="$6"
    mkdir -p "$dir"
    echo "2026-07-07T10:00:00Z|${phase}|${step}|${status}|${msg}" >>"${dir}/${tid}-pipeline.log"
  }
  _plog "$ws" "ACT-001" "IMPLEMENT" "implement" "done" "active"
  _plog "$ws" "ACT-002" "VERIFY" "verify" "start" "active"
  echo "{\"tid\":\"ACT-001\",\"pid\":\"${act1_pid}\",\"generation\":1,\"reason\":\"test\"}" >"$ws/ACT-001-run.json"
  echo "{\"tid\":\"ACT-002\",\"pid\":\"${act2_pid}\",\"generation\":1,\"reason\":\"test\"}" >"$ws/ACT-002-run.json"

  local repos_root
  repos_root=$(mktemp -d)
  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-cap FLEET_MAX_CONCURRENT=3 REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  kill "$act1_pid" "$act2_pid" 2>/dev/null || true
  rm -rf "$repos_root"
  # 2 live + max 3 → only 1 slot available
  grep -q "can enqueue up to 1" <<<"$output" && return 0 || {
    echo "output: $output"
    return 1
  }
}

# plugin-repo-split: the cap file replaces FLEET_MAX_CONCURRENT, up and down.
test_dispatch_uses_the_live_ticket_cap() {
  local ws repos_root cap output
  repos_root=$(mktemp -d)
  for cap in 1 9; do
    ws=$(_setup_workspace)
    echo "$cap" >"$ws/fleetd-ticket-cap"
    output=$(bash -c "
      FLEET_INSTANCE_ID=test-livecap FLEET_MAX_CONCURRENT=3 REPOS_ROOT='$repos_root' FLEET_DRY_RUN=true
      source '$LIB_DIR/fleet-dispatch.sh'
      $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
      _seed_with_children_fixture '$repos_root'
      fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
    " 2>/dev/null || true)
    grep -q "0/${cap} active.*can enqueue up to ${cap}\$" <<<"$output" || {
      echo "cap ${cap}: $output"
      rm -rf "$repos_root"
      return 1
    }
  done
  rm -rf "$repos_root"
}

# ── Queue durability tests ─────────────────────────────────────────────────────

test_queue_entry_has_generation_field() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  local queue_file="${ws}/fleet-test-gen-spawn-queue.jsonl"
  rm -f "$queue_file"

  bash -c "
    FLEET_INSTANCE_ID=test-gen REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1 >/dev/null
  " 2>/dev/null || true
  rm -rf "$repos_root"

  if [ -f "$queue_file" ]; then
    local has_gen
    has_gen=$(jq -r '.generation // "missing"' "$queue_file" 2>/dev/null | head -1)
    [[ "$has_gen" != "missing" ]] && [[ "$has_gen" -ge 1 ]] && return 0
  fi
  echo "queue file $queue_file missing or generation field absent"
  return 1
}

test_queue_entry_survives_simulated_restart() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  local queue_file="${ws}/fleet-test-restart-spawn-queue.jsonl"
  rm -f "$queue_file"

  bash -c "
    FLEET_INSTANCE_ID=test-restart REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1 >/dev/null
  " 2>/dev/null || true
  rm -rf "$repos_root"

  # Real restart simulation: a FRESH shell re-sources the library (as a
  # restarted daemon/monitor would) and re-reads the durable queue file.
  # The entry must be intact AND recognized — that recognition is exactly
  # what prevents re-investigation/re-dispatch after a restart.
  bash -c "
    FLEET_INSTANCE_ID=test-restart
    source '$LIB_DIR/fleet-dispatch.sh'
    _queue_has_ticket 'CRE-101' '$queue_file'
  " 2>/dev/null || {
    echo "queue entry lost or unrecognized after restart"
    return 1
  }
  # Entry must still be valid JSON with the expected fields.
  jq -e 'select(.tid == "CRE-101") | .generation >= 1' "$queue_file" >/dev/null 2>&1 || {
    echo "queue entry not valid JSON with expected fields: $(cat "$queue_file")"
    return 1
  }
  return 0
}

test_dead_letter_on_exhausted_retries() {
  local ws
  ws=$(_setup_workspace)
  local queue_file="${ws}/fleet-test-dl-spawn-queue.jsonl"
  local dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  rm -f "$queue_file" "$dead_letter_file"

  # Force the real retry→dead-letter path (flock always fails), then verify
  # the dead-letter file's claim: "human-readable and replayable" — the
  # dead-lettered entry must be replayable into a working queue.
  local repos_root
  repos_root=$(mktemp -d)
  local output
  output=$(bash -c "
    # FD 200 is manifest-write.sh's per-manifest lock (review ARCH-4): the
    # seeders and the dispatch stamp take it, so it passes through to the
    # real flock. Only the queue lock is mocked.
    flock() { [ \"\${*: -1}\" = 200 ] && { command flock \"\$@\"; return; }; return 1; }
    export -f flock
    FLEET_INSTANCE_ID=test-dl
    FLEET_QUEUE_LOCK_TIMEOUT=1
    FLEET_QUEUE_MAX_RETRIES=2
    FLEET_QUEUE_RETRY_BACKOFF_SECS=1
    REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -qi "dead-letter" <<<"$output" || {
    echo "expected dead-letter message in output: $output" >&2
    rm -rf "$ws"
    return 1
  }
  [ -f "$dead_letter_file" ] || {
    echo "dead-letter file not created" >&2
    rm -rf "$ws"
    return 1
  }

  # Cross-verify: the dead-lettered entry matches what dispatch intended —
  # a planned ticket from INIT-42, not arbitrary test content.
  local entry
  entry=$(grep -m1 '"tid":"CRE-101"' "$dead_letter_file" 2>/dev/null || true)
  [ -n "$entry" ] || {
    echo "dead-letter file missing the dispatched ticket: $(cat "$dead_letter_file")" >&2
    rm -rf "$ws"
    return 1
  }
  echo "$entry" | jq -e '.tid == "CRE-101" and .dispatch_type == "initial"' >/dev/null 2>&1 || {
    echo "dead-letter entry malformed: $entry" >&2
    rm -rf "$ws"
    return 1
  }

  # Replayability: feed the dead-lettered entry back through the shared
  # append into a fresh queue — it must land as a valid queue entry.
  local replay_queue="${ws}/fleet-test-dl-replay.jsonl"
  rm -f "$replay_queue"
  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_queue_append '$entry' '$replay_queue' 2>/dev/null
  " || {
    echo "dead-letter entry not replayable" >&2
    rm -rf "$ws"
    return 1
  }
  jq -e '.tid == "CRE-101"' "$replay_queue" >/dev/null 2>&1 || {
    echo "replayed entry not valid JSON in queue: $(cat "$replay_queue" 2>/dev/null)" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# GitHub #332: plain _fleet_queue_append replay of a dead-lettered entry
# lands the entry back on the queue (test_dead_letter_on_exhausted_retries
# above), but both consume paths then silently drop it again because the
# ticket's own pipeline log still ends in a dead-letter marker.
# fleet_requeue_dead_letter is the sanctioned fix: it must stamp
# override_terminal: true onto the entry before appending.
test_requeue_dead_letter_stamps_override_terminal() {
  local ws
  ws=$(_setup_workspace)
  local queue_file="${ws}/fleet-test-req-spawn-queue.jsonl"
  rm -f "$queue_file"

  local entry='{"tid":"CRE-200","reason":"orphaned-after-max-restarts","generation":2}'
  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_requeue_dead_letter '$entry' '$queue_file' 2>/dev/null
  " || {
    echo "fleet_requeue_dead_letter failed" >&2
    rm -rf "$ws"
    return 1
  }

  [ -f "$queue_file" ] || {
    echo "queue file not created by fleet_requeue_dead_letter" >&2
    rm -rf "$ws"
    return 1
  }

  jq -e '.tid == "CRE-200" and .override_terminal == true' "$queue_file" >/dev/null 2>&1 || {
    echo "requeued entry missing override_terminal: true: $(cat "$queue_file")" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# _as_deployment <answer of `spawner-run mode`, '' for none> <bash text> —
# run the text with fleet-dispatch.sh sourced on a host that has a
# deployment file.
_as_deployment() {
  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _FLEET_DEPLOYMENT_FILE=/dev/null
    _fleet_spawner_run() { [ -n '$1' ] && echo '$1'; }
    $2
  "
}

# Managed: the epic's manifest can name children no person has seen, so the
# initiative is refused, also as a dry run, and nothing is written. No answer
# of the launcher counts as managed.
test_managed_refuses_an_initiative() {
  local ws mode args rc out
  ws=$(_setup_workspace)
  for mode in 'two_user=1 managed=1 code=-' ''; do
    for args in '' --dry-run --resume; do
      rc=0
      out=$(_as_deployment "$mode" \
        "fleet_dispatch_initiative INIT-42 '$ws' $args" 2>&1) || rc=$?
      if [ "$rc" != 4 ] || [ "$out" != "Start the initiative in the dashboard." ] ||
        [ -n "$(ls -A "$ws")" ]; then
        echo "mode='$mode' args='$args': rc=$rc out=$out" >&2
        rm -rf "$ws"
        return 1
      fi
    done
  done
  rc=0
  out=$(_as_deployment 'two_user=1 managed=0 code=-' \
    "fleet_dispatch_initiative INIT-42 '$ws' --dry-run" 2>&1) || rc=$?
  rm -rf "$ws"
  [ "$rc" != 4 ] && ! grep -q 'in the dashboard' <<<"$out"
}

# A person's requeue says who, and when, in every deployment
# (dispatch-faults-everywhere R2): fleetd gives the ticket fresh loop limits
# for it when not managed, and starts it at all only for a person when
# managed. An agent session or a fleetd worker gets the entry as it always
# was, byte for byte, and one line that says it gives no fresh limits.
test_requeue_says_by_person_for_a_person() {
  local ws var out entry plain='{"tid":"CRE-200","timestamp":"2026-01-01T00:00:00Z","override_terminal":true}'
  ws=$(_setup_workspace)
  entry='{"tid":"CRE-200","timestamp":"2026-01-01T00:00:00Z"}'
  local unset_all=(env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION)
  "${unset_all[@]}" bash -c "source '$LIB_DIR/fleet-dispatch.sh'
    _FLEET_DEPLOYMENT_FILE=/nonexistent
    fleet_requeue_dead_letter '$entry' '$ws/none'" >/dev/null 2>&1
  _as_deployment_person() { "${unset_all[@]}" bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _FLEET_DEPLOYMENT_FILE=/dev/null
    _fleet_spawner_run() { echo '$1'; }
    $2"; }
  _as_deployment_person 'two_user=1 managed=0 code=-' \
    "fleet_requeue_dead_letter '$entry' '$ws/two'" >/dev/null 2>&1
  _as_deployment_person 'two_user=1 managed=1 code=-' \
    "fleet_requeue_dead_letter '$entry' '$ws/managed'" >/dev/null 2>&1
  local ok=0 f
  for f in none two managed; do
    jq -e '.by == "person" and .override_terminal and
      (.timestamp | fromdateiso8601) > (now - 60)' "$ws/$f" >/dev/null || {
      echo "$f: $(cat "$ws/$f" 2>/dev/null)" >&2
      ok=1
    }
  done
  for var in CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION; do
    out=$("${unset_all[@]}" "$var=1" bash -c "source '$LIB_DIR/fleet-dispatch.sh'
      _FLEET_DEPLOYMENT_FILE=/nonexistent
      fleet_requeue_dead_letter '$entry' '$ws/agent-$var'" 2>&1 >/dev/null)
    [ "$(cat "$ws/agent-$var")" = "$plain" ] && grep -q 'gives no fresh loop limits' <<<"$out" || {
      echo "$var: $(cat "$ws/agent-$var" 2>/dev/null) / $out" >&2
      ok=1
    }
  done
  rm -rf "$ws"
  return "$ok"
}

# A malformed entry must not be silently swallowed — refuse and report,
# rather than appending garbage with a bypass field stamped onto it.
test_requeue_dead_letter_rejects_malformed_entry() {
  local ws
  ws=$(_setup_workspace)
  local queue_file="${ws}/fleet-test-req-bad-spawn-queue.jsonl"
  rm -f "$queue_file"

  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_requeue_dead_letter 'not-json' '$queue_file' 2>/dev/null
  " && {
    echo "fleet_requeue_dead_letter should have failed on malformed input" >&2
    rm -rf "$ws"
    return 1
  }

  [ -s "$queue_file" ] && {
    echo "malformed entry should not have been appended: $(cat "$queue_file")" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# ── Torn/corrupt queue line handling ────────────────────────────────────────────

# A torn JSON line containing the tid substring must NOT make
# _queue_has_ticket match — the old substring grep skipped the ticket forever
# (fleetd also skips malformed lines, so nothing would ever spawn it).
test_torn_queue_line_does_not_false_match() {
  local ws
  ws=$(_setup_workspace)
  local queue_file="${ws}/fleet-test-torn-spawn-queue.jsonl"
  rm -f "$queue_file"

  # Torn append: tid present as substring, JSON unterminated.
  echo '{"tid":"CRE-101","reason":"planned-dispatch from IN' >>"$queue_file"

  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _queue_has_ticket 'CRE-101' '$queue_file'
  " 2>/dev/null && {
    echo "torn line false-matched _queue_has_ticket"
    return 1
  }
  return 0
}

# End-to-end: dispatch with a pre-existing torn line must still enqueue the
# ticket it names (valid JSON entry appears), instead of skipping it.
test_dispatch_enqueues_despite_torn_queue_line() {
  local ws
  ws=$(_setup_workspace)
  # Must match the queue file dispatch derives: $ws + instance id
  # fleet-test-torn-dispatch → {ws}/fleet-test-torn-dispatch-spawn-queue.jsonl
  local queue_file="${ws}/fleet-test-torn-dispatch-spawn-queue.jsonl"
  rm -f "$queue_file"
  echo '{"tid":"CRE-101","reason":"planned-dispatch from IN' >>"$queue_file"

  local repos_root
  repos_root=$(mktemp -d)
  bash -c "
    FLEET_INSTANCE_ID=test-torn-dispatch REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1 >/dev/null
  " 2>/dev/null || true
  rm -rf "$repos_root"

  # Match only COMPLETE single-line JSON (the torn line also contains the
  # tid substring — that is the point of the regression).
  grep '"tid":"CRE-101".*}$' "$queue_file" | head -1 | jq -e '.tid == "CRE-101"' >/dev/null 2>&1 || {
    echo "ticket CRE-101 not enqueued despite torn line: $(cat "$queue_file")" >&2
    return 1
  }
  return 0
}

# Exercise the retry→dead-letter path by mocking flock to always fail.
# This avoids timing-sensitive lock contention between processes and
# deterministically tests the retry loop, backoff, and dead-letter logic.
test_contended_append_retried_then_dead_lettered() {
  local ws
  ws=$(_setup_workspace)
  # Derive paths via the constructor so they match what the dispatch uses
  source "$LIB_DIR/fleet-config.sh"
  local instance_id="test-contend"
  local queue_file dead_letter_file
  queue_file=$(FLEET_INSTANCE_ID="$instance_id" _fleet_queue_file "$ws")
  dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  rm -f "$queue_file" "$dead_letter_file"

  local repos_root
  repos_root=$(mktemp -d)
  local output
  output=$(bash -c "
    # Mock flock to always fail (simulate permanent lock contention)
    # FD 200 is manifest-write.sh's per-manifest lock (review ARCH-4): the
    # seeders and the dispatch stamp take it, so it passes through to the
    # real flock. Only the queue lock is mocked.
    flock() { [ \"\${*: -1}\" = 200 ] && { command flock \"\$@\"; return; }; return 1; }
    export -f flock

    FLEET_INSTANCE_ID='$instance_id'
    FLEET_QUEUE_LOCK_TIMEOUT=1
    FLEET_QUEUE_MAX_RETRIES=2
    FLEET_QUEUE_RETRY_BACKOFF_SECS=1
    REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  # The dispatch should have written a dead-letter error to stderr and dead-letter
  # the entry to the dead-letter file
  grep -qi "dead-letter" <<<"$output" || {
    echo "expected dead-letter message in output: $output" >&2
    rm -rf "$ws"
    return 1
  }

  # Structured notification line: names the ticket and the reason.
  grep -q "fleet-dead-letter|tid=CRE-101|reason=queue-contention-exhausted" <<<"$output" || {
    echo "expected structured fleet-dead-letter line in output: $output" >&2
    rm -rf "$ws"
    return 1
  }

  if [ -f "$dead_letter_file" ] && grep -q "CRE-101" "$dead_letter_file" 2>/dev/null; then
    rm -rf "$ws"
    return 0
  fi
  echo "dead-letter file $dead_letter_file missing or missing CRE-101 entry" >&2
  rm -rf "$ws"
  return 1
}

# Verify that when flock succeeds after a failure, the retry loop recovers
# and the entry lands in the queue.
test_contended_append_retried_and_lands() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  source "$LIB_DIR/fleet-config.sh"
  local instance_id="test-retry-land"
  local queue_file
  queue_file=$(FLEET_INSTANCE_ID="$instance_id" _fleet_queue_file "$ws")
  rm -f "$queue_file"

  local output
  output=$(bash -c "
    # Mock flock: fail on first call, succeed on subsequent calls
    _mock_flock() {
      local _attempt_file='${ws}/.flock-attempts'
      local _count=0
      [ -f \"\$_attempt_file\" ] && _count=\$(cat \"\$_attempt_file\" 2>/dev/null || echo 0)
      _count=\$((_count + 1))
      echo \"\$_count\" > \"\$_attempt_file\"
      [ \"\$_count\" -le 1 ] && return 1
      return 0
    }
    # FD 200 (manifest lock, review ARCH-4) passes through uncounted.
    flock() { [ \"\${*: -1}\" = 200 ] && { command flock \"\$@\"; return; }; _mock_flock \"\$@\"; }
    export -f flock _mock_flock

    rm -f '${ws}/.flock-attempts'

    FLEET_INSTANCE_ID='$instance_id'
    FLEET_QUEUE_LOCK_TIMEOUT=1
    FLEET_QUEUE_MAX_RETRIES=3
    FLEET_QUEUE_RETRY_BACKOFF_SECS=1
    REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)

  # After first flock failure, second attempt should succeed
  if [ -f "$queue_file" ] && grep -q "CRE-101" "$queue_file" 2>/dev/null; then
    rm -rf "$ws" "$repos_root"
    return 0
  fi
  echo "queue file $queue_file missing expected CRE-101; output: $output" >&2
  rm -rf "$ws" "$repos_root"
  return 1
}

# ── Multi-repo epic branch precondition tests ──────────────────────────────────

# Fixture: REPOS_ROOT containing two git repos and one non-git directory.
_make_multi_repo_root() {
  local root="$1"
  mkdir -p "$root/repo-a" "$root/repo-b" "$root/not-a-repo"
  git -C "$root/repo-a" init -q -b main 2>/dev/null || git -C "$root/repo-a" init -q
  git -C "$root/repo-b" init -q -b main 2>/dev/null || git -C "$root/repo-b" init -q
}

# Mock ensure_epic_branch/epic_branch_sync: record the repo path passed for each
# call, optionally failing for a repo whose path contains $_FAIL_REPO.
# NOTE: _MOCK_CALLS_FILE is deliberately global (not local) — the mocks read it
# at call time, after _mock_branch_ops has returned, so a local would be gone.
_mock_branch_ops() {
  _MOCK_CALLS_FILE="$1"
  ensure_epic_branch() {
    echo "ensure:$2" >>"$_MOCK_CALLS_FILE"
    case "${_FAIL_REPO:-}" in
    "") return 0 ;;
    *) case "$2" in
      *"$_FAIL_REPO"*) return 1 ;;
      *) return 0 ;;
      esac ;;
    esac
  }
  epic_branch_sync() {
    echo "sync:$2" >>"$_MOCK_CALLS_FILE"
    case "${_SYNC_FAIL_REPO:-}" in
    "") return 0 ;;
    *) case "$2" in
      *"$_SYNC_FAIL_REPO"*) return 1 ;;
      *) return 0 ;;
      esac ;;
    esac
  }
}

test_multi_repo_creation_covers_all_repos() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  _make_multi_repo_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-mrepo
    REPOS_ROOT='$repos_root'
    source '$TAP_LIB_DIR/manifest-write.sh'
    $(declare -f _mock_branch_ops)
    _mock_branch_ops '$calls_file'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)

  # Both git repos must be visited; the non-git directory must not.
  grep -q "ensure:.*repo-a" "$calls_file" 2>/dev/null || {
    echo "ensure_epic_branch not called for repo-a; calls: $(cat "$calls_file" 2>/dev/null)" >&2
    return 1
  }
  grep -q "ensure:.*repo-b" "$calls_file" 2>/dev/null || {
    echo "ensure_epic_branch not called for repo-b; calls: $(cat "$calls_file" 2>/dev/null)" >&2
    return 1
  }
  grep -q "not-a-repo" "$calls_file" 2>/dev/null && {
    echo "non-git directory visited: $(cat "$calls_file")" >&2
    return 1
  }
  # Dispatch still proceeded (dry-run enqueue of CRE-101)
  grep -q "CRE-101" <<<"$output" || {
    echo "expected CRE-101 enqueue after multi-repo creation; output: $output" >&2
    return 1
  }
  return 0
}

test_multi_repo_creation_failure_gate_stops() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  _make_multi_repo_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-mrepo-fail
    REPOS_ROOT='$repos_root'
    _FAIL_REPO='repo-b'
    source '$TAP_LIB_DIR/manifest-write.sh'
    $(declare -f _mock_branch_ops)
    _mock_branch_ops '$calls_file'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)

  # Gate-stop must name the failing repo and enqueue nothing.
  grep -q "EPIC_BRANCH_UNAVAILABLE" <<<"$output" || {
    echo "expected EPIC_BRANCH_UNAVAILABLE; output: $output" >&2
    return 1
  }
  grep -q "repo-b" <<<"$output" || {
    echo "gate-stop must name failing repo; output: $output" >&2
    return 1
  }
  grep -q "would enqueue" <<<"$output" && {
    echo "children enqueued despite gate-stop; output: $output" >&2
    return 1
  }
  return 0
}

# control-trust-audit S8: with a pipeline lib that has no control-git.sh
# (older than 0.202.0, or a half-copied one) fleet-dispatch.sh never runs git
# in the wrapper's place. It says so once when sourced and refuses the epic,
# on stdout too, instead of finding "no repositories" and enqueueing children
# with no branch check.
_lib_tree_without_control_git() { # <dest> <keep the stand-in snippet: yes|no>
  local dest="$1" keep="$2" f
  mkdir -p "$dest/fleet-controller/lib" "$dest/ticket-auto-pipeline/lib" "$dest/home"
  cp "$LIB_DIR"/*.sh "$dest/fleet-controller/lib/"
  cp -r "$TAP_LIB_DIR"/*.sh "$TAP_LIB_DIR/board-drivers" "$dest/ticket-auto-pipeline/lib/" 2>/dev/null || true
  mkdir -p "$dest/ticket-auto-pipeline/skills"
  cp -r "$TAP_LIB_DIR/../skills/ticket-flow" "$dest/ticket-auto-pipeline/skills/"
  rm -f "$dest/ticket-auto-pipeline/lib/control-git.sh"
  if [ "$keep" = "no" ]; then
    # An older epic-branch.sh: plain names, no stand-in.
    for f in "$dest/ticket-auto-pipeline/lib"/*.sh; do
      sed -i '/^if ! declare -f control_git/,/^fi$/d' "$f"
    done
  fi
}

_control_git_missing_case() { # <keep>
  local ws tree out err
  ws=$(_setup_workspace)
  tree="${ws}/tree"
  _lib_tree_without_control_git "$tree" "$1"
  local repos_root="${ws}/repos"
  _make_multi_repo_root "$repos_root"
  local calls_file="${ws}/calls.log"
  : >"$calls_file"
  out=$(HOME="$tree/home" bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-cg-missing
    REPOS_ROOT='$repos_root'
    source '$tree/ticket-auto-pipeline/lib/manifest-write.sh'
    source '$tree/fleet-controller/lib/fleet-dispatch.sh'
    $(declare -f _mock_branch_ops)
    _mock_branch_ops '$calls_file'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    echo \"FLAG=\${_FLEET_CONTROL_GIT_MISSING}\"
    control_git '$repos_root/repo-a' rev-parse HEAD; echo \"RC=\$?\"
    fleet_dispatch_initiative 'INIT-42' '$ws'
  " 2>"${ws}/err" || true)
  err=$(cat "${ws}/err")
  grep -q "^FLAG=1$" <<<"$out" || {
    echo "flag not set; out: $out err: $err" >&2
    return 1
  }
  grep -q "^RC=127$" <<<"$out" || {
    echo "stand-in did not return 127; out: $out" >&2
    return 1
  }
  grep -q "fleet-dispatch: control_git is missing" <<<"$err" || {
    echo "no source-time stderr line; err: $err" >&2
    return 1
  }
  grep -q "^CONTROL_GIT_UNAVAILABLE: initiative INIT-42" <<<"$out" || {
    echo "refusal not on stdout; out: $out" >&2
    return 1
  }
  grep -q "CONTROL_GIT_UNAVAILABLE: initiative INIT-42" <<<"$err" || {
    echo "refusal not on stderr; err: $err" >&2
    return 1
  }
  if grep -q "would enqueue" <<<"$out" || [ -s "$calls_file" ]; then
    echo "dispatch went on; out: $out calls: $(cat "$calls_file")" >&2
    return 1
  fi
  return 0
}
test_control_git_missing_older_pipeline_lib_refuses_epic() { _control_git_missing_case no; }
test_control_git_missing_half_copied_lib_refuses_epic() { _control_git_missing_case yes; }

# With no epic-branch.sh loaded the branch of an epic that names one cannot
# be ensured: the dispatch stops, as it does for a missing control-git.sh.
# An epic whose manifest names no branch has nothing to ensure and goes on.
_no_epic_branch_lib_case() { # <branch in the epic manifest>
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  _make_multi_repo_root "$repos_root"
  bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-no-epic-branch-lib
    REPOS_ROOT='$repos_root'
    source '$TAP_LIB_DIR/manifest-write.sh'
    source '$LIB_DIR/fleet-dispatch.sh'
    unset -f ensure_epic_branch epic_branch_sync
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    write_epic_manifest INIT-42 '$1' per-ticket manual >/dev/null
    fleet_dispatch_initiative 'INIT-42' '$ws'
  " >"${ws}/out" 2>"${ws}/err" || true
  _NEB_OUT=$(cat "${ws}/out")
  _NEB_ERR=$(cat "${ws}/err")
  rm -rf "$ws"
}

test_no_epic_branch_lib_stops_an_epic_that_names_a_branch() {
  _no_epic_branch_lib_case "epic/x"
  [ "$(tail -1 <<<"$_NEB_OUT" | grep -c '^EPIC_BRANCH_UNAVAILABLE: initiative INIT-42 ')" = "1" ] || {
    echo "the stop is not the last stdout line; out: $_NEB_OUT" >&2
    return 1
  }
  grep -q "EPIC_BRANCH_UNAVAILABLE: initiative INIT-42 .*epic/x" <<<"$_NEB_ERR" || {
    echo "no stderr copy that names the branch; err: $_NEB_ERR" >&2
    return 1
  }
  if grep -q "would enqueue" <<<"$_NEB_OUT"; then
    echo "dispatch went on; out: $_NEB_OUT" >&2
    return 1
  fi
  return 0
}

test_no_epic_branch_lib_goes_on_for_an_epic_with_no_branch() {
  _no_epic_branch_lib_case ""
  if grep -q "EPIC_BRANCH_UNAVAILABLE" <<<"$_NEB_OUT$_NEB_ERR"; then
    echo "stopped an epic with no branch; out: $_NEB_OUT err: $_NEB_ERR" >&2
    return 1
  fi
  grep -q "would enqueue" <<<"$_NEB_OUT" || {
    echo "dispatch did not go on; out: $_NEB_OUT err: $_NEB_ERR" >&2
    return 1
  }
  return 0
}

# GH #381: the gate-stop must reach STDOUT. supervisor.py's dispatch_epic
# reports the last stdout line as the /dispatch response message, so a
# stderr-only gate-stop rendered as a clean empty no-op — the failure was
# invisible to the caller that triggered the dispatch.
test_epic_branch_gate_stop_reaches_stdout() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  _make_multi_repo_root "$repos_root"

  # stderr is discarded, so anything asserted below came from stdout.
  local stdout_only
  stdout_only=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-gatestop-stdout
    REPOS_ROOT='$repos_root'
    source '$TAP_LIB_DIR/manifest-write.sh'
    ensure_epic_branch() {
      echo \"epic-branch: failed to push branch 'epic/x' to origin: HOOK-REJECTED-381\" >&2
      return 1
    }
    epic_branch_sync() { return 0; }
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws'
  " 2>/dev/null || true)

  grep -q "EPIC_BRANCH_UNAVAILABLE" <<<"$stdout_only" || {
    echo "gate-stop did not reach stdout; stdout: $stdout_only" >&2
    rm -rf "$ws"
    return 1
  }

  # The reason from ensure_epic_branch must survive into the gate-stop line.
  grep -q "HOOK-REJECTED-381" <<<"$stdout_only" || {
    echo "gate-stop lost the underlying reason; stdout: $stdout_only" >&2
    rm -rf "$ws"
    return 1
  }

  # dispatch_epic's contract is the LAST stdout line.
  local last_line
  last_line=$(printf '%s' "$stdout_only" | tail -1)
  case "$last_line" in
  EPIC_BRANCH_UNAVAILABLE*) ;;
  *)
    echo "gate-stop is not the last stdout line; last: $last_line" >&2
    rm -rf "$ws"
    return 1
    ;;
  esac

  rm -rf "$ws"
  return 0
}

test_multi_repo_sync_failure_does_not_block() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  _make_multi_repo_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-mrepo-syncfail
    REPOS_ROOT='$repos_root'
    _SYNC_FAIL_REPO='repo-a'
    source '$TAP_LIB_DIR/manifest-write.sh'
    $(declare -f _mock_branch_ops)
    _mock_branch_ops '$calls_file'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
    _seed_with_children_fixture '$repos_root'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)

  # Sync failure reported...
  grep -q "sync warning" <<<"$output" || {
    echo "expected sync warning; output: $output" >&2
    return 1
  }
  # ...but sync still attempted for the remaining repo...
  grep -q "sync:.*repo-b" "$calls_file" 2>/dev/null || {
    echo "sync not attempted for repo-b after repo-a failure; calls: $(cat "$calls_file" 2>/dev/null)" >&2
    return 1
  }
  # ...and ready children still enqueue.
  grep -q "CRE-101" <<<"$output" || {
    echo "expected CRE-101 enqueue despite sync failure; output: $output" >&2
    return 1
  }
  return 0
}

# ── Nested-repo discovery tests (_fleet_repos_under_root) ──────────────────────

# Fixture: REPOS_ROOT with top-level repos plus repos nested two levels deep
# under non-repo grouping directories (microservices/<svc>, endpoints/<svc>) —
# the credit-network.biz-style layout from issue #125.
_make_nested_repo_root() {
  local root="$1"
  mkdir -p "$root/top-repo" "$root/microservices/gateway" "$root/microservices/bom" \
    "$root/endpoints/transunion" "$root/not-a-repo"
  git -C "$root/top-repo" init -q -b main 2>/dev/null || git -C "$root/top-repo" init -q
  git -C "$root/microservices/gateway" init -q -b main 2>/dev/null || git -C "$root/microservices/gateway" init -q
  git -C "$root/microservices/bom" init -q -b main 2>/dev/null || git -C "$root/microservices/bom" init -q
  git -C "$root/endpoints/transunion" init -q -b main 2>/dev/null || git -C "$root/endpoints/transunion" init -q
}

test_repos_under_root_finds_nested_repos() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  _make_nested_repo_root "$repos_root"

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_repos_under_root '$repos_root'
  ")

  for expect in top-repo microservices/gateway microservices/bom endpoints/transunion; do
    grep -q "$expect" <<<"$output" || {
      echo "expected '$expect' in enumeration; got: $output" >&2
      return 1
    }
  done
  grep -q "not-a-repo" <<<"$output" && {
    echo "non-git directory enumerated: $output" >&2
    return 1
  }
  return 0
}

# A folder inside a repository's work tree is not a repository of its own:
# `rev-parse --git-dir` answers in every subfolder of a work tree.
test_repos_under_root_single_repo_root_lists_itself_only() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  mkdir -p "$repos_root/a" "$repos_root/b/c"
  git -C "$repos_root" init -q -b main 2>/dev/null || git -C "$repos_root" init -q

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_repos_under_root '$repos_root'
  ")

  [ "$output" = "$repos_root" ] || {
    echo "expected the root only; got: $output" >&2
    return 1
  }
}

test_repos_under_root_repo_root_with_child_clones() {
  # The tickets-root layout: the root is a repository and holds clones.
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  mkdir -p "$repos_root/docs" "$repos_root/svc/src" "$repos_root/group/api/src"
  git -C "$repos_root" init -q -b main 2>/dev/null || git -C "$repos_root" init -q
  git -C "$repos_root/svc" init -q -b main 2>/dev/null || git -C "$repos_root/svc" init -q
  git -C "$repos_root/group/api" init -q -b main 2>/dev/null || git -C "$repos_root/group/api" init -q

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_repos_under_root '$repos_root'
  " | sed 's:/*$::' | sort)

  local want
  want=$(printf '%s\n' "$repos_root" "$repos_root/group/api" "$repos_root/svc" | sort)
  [ "$output" = "$want" ] || {
    echo "expected the root and its two clones; got: $output" >&2
    return 1
  }
}

# The walk asks git only about a folder that has a `.git` entry: the plain
# folders of a repository (src, node_modules, ...) cost no git process and
# are never listed, however many there are.
test_repos_under_root_asks_git_only_for_git_entries() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos" calls="${ws}/git-calls" i
  mkdir -p "$repos_root/svc/src/deep" "$repos_root/group/api/src" "$repos_root/notrepo/.git"
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    mkdir -p "$repos_root/node_modules/pkg$i/lib" "$repos_root/src/mod$i"
  done
  git -C "$repos_root" init -q -b main 2>/dev/null || git -C "$repos_root" init -q
  git -C "$repos_root/svc" init -q -b main 2>/dev/null || git -C "$repos_root/svc" init -q
  git -C "$repos_root/group/api" init -q -b main 2>/dev/null || git -C "$repos_root/group/api" init -q

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    control_git() {
      echo \"\$1\" >>'$calls'
      local d=\"\$1\"
      shift
      command git -C \"\$d\" \"\$@\"
    }
    _fleet_repos_under_root '$repos_root'
  " | sed 's:/*$::' | sort)

  local want n
  want=$(printf '%s\n' "$repos_root" "$repos_root/group/api" "$repos_root/svc" | sort)
  [ "$output" = "$want" ] || {
    echo "expected the root and its two clones; got: $output" >&2
    return 1
  }
  # One call each for the root, svc, group/api and notrepo (an empty .git).
  n=$(grep -c . "$calls")
  [ "$n" -eq 4 ] || {
    echo "expected 4 git calls, got $n: $(cat "$calls")" >&2
    return 1
  }
  ! grep -q "node_modules\|/src\|/svc/[^/]" "$calls" || {
    echo "git was asked about a plain folder or inside a repo: $(cat "$calls")" >&2
    return 1
  }
}

test_repos_under_root_respects_depth_limit() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  _make_nested_repo_root "$repos_root"

  local output
  output=$(bash -c "
    FLEET_EPIC_REPOS_DEPTH=1
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_repos_under_root '$repos_root'
  ")

  grep -q "top-repo" <<<"$output" || {
    echo "expected top-repo at depth 1; got: $output" >&2
    return 1
  }
  grep -q "microservices/gateway" <<<"$output" && {
    echo "depth limit not respected — nested repo found at depth 1: $output" >&2
    return 1
  }
  return 0
}

test_repos_under_root_explicit_override() {
  local ws
  ws=$(_setup_workspace)
  local repos_root="${ws}/repos"
  _make_nested_repo_root "$repos_root"

  local output
  output=$(bash -c "
    FLEET_EPIC_REPOS='${repos_root}/microservices/gateway,${repos_root}/endpoints/transunion'
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_repos_under_root '$repos_root'
  ")

  local count
  count=$(echo "$output" | grep -c .)
  [ "$count" -eq 2 ] || {
    echo "expected exactly 2 repos from override; got: $output" >&2
    return 1
  }
  grep -q "microservices/gateway" <<<"$output" || {
    echo "override missing gateway; got: $output" >&2
    return 1
  }
  grep -q "endpoints/transunion" <<<"$output" || {
    echo "override missing transunion; got: $output" >&2
    return 1
  }
  grep -q "top-repo" <<<"$output" && {
    echo "override should bypass discovery entirely — top-repo leaked in: $output" >&2
    return 1
  }
  return 0
}

# ── Priority ordering tests ─────────────────────────────────────────────────────

# Manifest counterpart of the old _mock_epic_query_priorities. Priority is
# deliberately NOT part of the ticket manifest schema (out of scope for
# tracker-planner-and-fallback-cutover) — fleet-dispatch.sh still fetches it
# live per eligible child via get_issue — so this seeds INIT-42 (dispatch:
# true) with each given tid as an unblocked, not-yet-dispatched child
# manifest, then defines get_issue() to answer that tid's priority from a
# global map. Prio values are Linear's numeric priority: 1=Urgent, 2=High,
# 3=Medium, 4=Low, 0=No priority.
# _seed_priority_children <repos_root> <tid:priority> [...]
_seed_priority_children() {
  local repos_root="$1"
  shift
  declare -gA _PRIORITY_MAP=()
  local tids=() pair tid prio
  for pair in "$@"; do
    tid="${pair%%:*}"
    prio="${pair##*:}"
    tids+=("$tid")
    _PRIORITY_MAP["$tid"]="$prio"
  done
  _seed_epic "$repos_root" INIT-42 true "${tids[@]}"
  for tid in "${tids[@]}"; do
    _seed_child "$repos_root" "$tid" INIT-42 false
  done
  get_issue() {
    case "${_PRIORITY_MAP[$1]+set}" in
    set) echo "{\"priority\":${_PRIORITY_MAP[$1]}}" ;;
    *) return 1 ;;
    esac
  }
}

# Extract the enqueue order from dry-run output as space-separated TIDs.
_dispatch_order() {
  echo "$1" | grep -o '"tid":"[A-Z]*-[A-Z0-9]*"' | sed 's/"tid":"//;s/"//' | tr '\n' ' ' | sed 's/ $//'
}

# _test_dispatch_order <name> <expected order> <max_concurrent> <tid:priority> [...]
_test_dispatch_order() {
  local name="$1" expected="$2" max_concurrent="$3"
  shift 3
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-prio-${name} REPOS_ROOT='$repos_root'
    FLEET_MAX_CONCURRENT=${max_concurrent}
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_priority_children _mock_epic_no_directive)
    _seed_priority_children '$repos_root' $*
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  local order
  order=$(_dispatch_order "$output")
  [ "$order" = "$expected" ] || {
    echo "expected order [$expected], got [$order]; output: $output" >&2
    return 1
  }
  return 0
}

test_priority_urgent_before_low() {
  _test_dispatch_order "urglow" "CRE-URG CRE-LOW" 3 CRE-LOW:4 CRE-URG:1
}

test_priority_no_priority_sorts_last_not_first() {
  _test_dispatch_order "nonelast" "CRE-URG CRE-LOW CRE-NONE" 3 CRE-NONE:0 CRE-LOW:4 CRE-URG:1
}

test_priority_all_five_levels_full_order() {
  _test_dispatch_order "fivelevels" "CRE-URG CRE-HIGH CRE-MED CRE-LOW CRE-NONE" 5 \
    CRE-LOW:4 CRE-NONE:0 CRE-HIGH:2 CRE-URG:1 CRE-MED:3
}

# ── Campaign resume: dispatch reconcile hook + summary ──────────────────────────

# Manifest counterpart of the old _mock_epic_query_campaign. TEST-1 is
# "mid-flight" — already dispatched (manifest dispatch:true), so Step 2's
# eligibility loop never sees it; it is a resume candidate only, surfaced
# through the campaign-reconcile pass keyed off its own incomplete pipeline
# log (seeded separately via _test_plog). TEST-2 is a normal, not-yet-
# dispatched planned child. get_issue is stubbed (never a real match) so an
# unmocked call never falls through fleet-dispatch.sh's own top-of-file
# linear-api.sh sourcing to a real tracker read during these hermetic tests.
_seed_campaign_fixture() {
  local repos_root="$1"
  _seed_epic "$repos_root" INIT-42 true TEST-1 TEST-2
  _seed_child "$repos_root" TEST-1 INIT-42 true
  _seed_child "$repos_root" TEST-2 INIT-42 false
  get_issue() { return 1; }
}

# _seed_midflight_child <repos_root> <epic> <tid>
# Single-child variant of _seed_campaign_fixture: <epic> (dispatch:true)
# with exactly one already-dispatched (mid-flight) child <tid> — used by
# tests whose only child is a resume/reconcile candidate, never a fresh
# Step-2 eligibility one.
_seed_midflight_child() {
  local repos_root="$1" epic="$2" tid="$3"
  _seed_epic "$repos_root" "$epic" true "$tid"
  _seed_child "$repos_root" "$tid" "$epic" true
}

# Fake tid (TEST-*) — never matches a real pgrep pattern, keeping the
# live-worker check hermetic without mocking pgrep.
_test_plog() {
  local dir="$1" tid="$2"
  mkdir -p "$dir"
  echo "2026-07-07T10:00:00Z|EXEC|exec|start|mid-flight" >"${dir}/${tid}-pipeline.log"
}

test_dispatch_resumes_incomplete_child() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _test_plog "$ws" "TEST-1"
  local queue_file="${ws}/fleet-test-resume-spawn-queue.jsonl"

  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-resume REPOS_ROOT='$repos_root'
    FLEET_AUTO_RESTART=true
    TICKET_FLOW_LOCK_DIR='$ws/no-flow-locks'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_campaign_fixture _mock_epic_no_directive)
    _seed_campaign_fixture '$repos_root'
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q '^  resumed TEST-1$' <<<"$output" || {
    echo "expected '  resumed TEST-1' line; output: $output" >&2
    return 1
  }
  grep -q 'resumed 1 |' <<<"$output" || {
    echo "expected 'resumed 1' in summary; output: $output" >&2
    return 1
  }
  # Queue gains the resume entry with the campaign reason.
  [ -f "$queue_file" ] && grep -q '"tid":"TEST-1"' "$queue_file" 2>/dev/null && {
    local reason
    reason=$(grep '"tid":"TEST-1"' "$queue_file" | head -1 | jq -r '.reason // ""')
    [ "$reason" = "campaign-resume from INIT-42" ] || {
      echo "expected campaign-resume reason, got '$reason'" >&2
      return 1
    }
  } || {
    echo "resume entry missing from queue: $(cat "$queue_file" 2>/dev/null)" >&2
    return 1
  }
  # Summary is the LAST stdout line.
  local last_line
  last_line=$(echo "$output" | tail -1)
  grep -q '^fleet_dispatch: resumed 1 | dead-lettered 0 | blocked 0 | not_ready 0 | enqueued 1 ticket(s) for INIT-42$' <<<"$last_line" || {
    echo "expected summary as last line, got '$last_line'" >&2
    return 1
  }
  return 0
}

# fleet 0.139.8: a person's dispatch (--by-person, which the script's own
# entry point and fleetd's POST /dispatch pass) reaches the campaign
# reconcile as its fifth argument `person`, so fleet_can_restart does not
# refuse it by the auto-restart switch with two users. Without the flag (the
# automatic FLEET_AUTO_DISPATCH caller) the argument is empty.
test_dispatch_passes_a_persons_mark_to_the_reconcile() {
  local ws repos_root flag want out
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _test_plog "$ws" "TEST-1"
  for flag in '' '--by-person' '--resume --by-person'; do
    want='MARK=[] EPIC=INIT-42'
    case "$flag" in *--by-person*) want='MARK=[person] EPIC=INIT-42' ;; esac
    out=$(bash -c "
      FLEET_INSTANCE_ID=test-mark REPOS_ROOT='$repos_root'
      TICKET_FLOW_LOCK_DIR='$ws/no-flow-locks'
      FLEET_PIPELINE_LOG_DIR='$ws'
      source '$LIB_DIR/fleet-dispatch.sh'
      $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_campaign_fixture _mock_epic_no_directive)
      _seed_campaign_fixture '$repos_root'
      _mock_epic_no_directive
      fleet_reconcile_orphans() { echo \"MARK=[\$5] EPIC=\$FLEET_RECONCILE_EPIC\"; }
      fleet_dispatch_initiative 'INIT-42' '$ws' $flag 2>&1
    " 2>/dev/null || true)
    grep -qxF "$want" <<<"$out" || {
      echo "flag='$flag': expected '$want'; output: $out" >&2
      rm -rf "$repos_root" "$ws"
      return 1
    }
  done
  rm -rf "$repos_root" "$ws"
  # The script's own entry point: a person's command from a person's shell;
  # an agent session or a fleetd worker (human_terminal_agent_context) gets
  # no mark. The entry block is run as written, with the call stubbed.
  local entry var
  entry=$(mktemp)
  sed -n '/^  INITIATIVE_ID="\${1:-}"$/,/^fi$/p' "$LIB_DIR/fleet-dispatch.sh" | sed '$d' >"$entry"
  for var in '' CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION; do
    want='ARGS EP-1 ws'
    [ -z "$var" ] && want='ARGS EP-1 ws --by-person'
    out=$(env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
      ${var:+"$var=1"} bash -c "
      source '$LIB_DIR/fleet-dispatch.sh'
      fleet_dispatch_initiative() { echo \"ARGS \$*\"; }
      set -- EP-1 ws
      source '$entry'
    " 2>/dev/null)
    [ "$out" = "$want" ] || {
      echo "entry point with '${var:-no agent}': got '$out', want '$want'" >&2
      rm -f "$entry"
      return 1
    }
  done
  rm -f "$entry"
}

# dispatch-faults-everywhere R2: a person's dispatch (--by-person, with the
# mark still holding where the entries are written) queues every new child
# and every campaign resume with `by: person`, so fleetd gives each fresh
# loop limits. Without --by-person, or in an agent session or a fleetd worker
# with it, the entries carry no `by`, and one stderr line says so; the
# FLEET_AUTO_DISPATCH sweep (--auto) stays quiet.
test_dispatch_marks_a_persons_entries() {
  local ws repos_root flag var want err queue_file n=0
  for case in 'by-person:' ':' 'auto:' 'by-person:CLAUDE_CODE_SESSION_ID' \
    'by-person:FLEET_WORKER_PID' 'by-person:FLEET_GENERATION'; do
    flag=${case%%:*} var=${case#*:}
    n=$((n + 1))
    ws=$(_setup_workspace)
    repos_root=$(mktemp -d)
    _test_plog "$ws" "TEST-1"
    queue_file="${ws}/fleet-test-mark${n}-spawn-queue.jsonl"
    err=$(env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
      ${var:+"$var=1"} bash -c "
      FLEET_INSTANCE_ID=test-mark${n} REPOS_ROOT='$repos_root'
      FLEET_AUTO_RESTART=true
      TICKET_FLOW_LOCK_DIR='$ws/no-flow-locks'
      FLEET_PIPELINE_LOG_DIR='$ws'
      source '$LIB_DIR/fleet-dispatch.sh'
      $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_campaign_fixture _mock_epic_no_directive)
      _seed_campaign_fixture '$repos_root'
      _mock_epic_no_directive
      fleet_dispatch_initiative 'INIT-42' '$ws' ${flag:+--$flag} >/dev/null
    " 2>&1 || true)
    want='[]'
    [ "$flag" = by-person ] && [ -z "$var" ] && want='["person","person"]'
    local got
    got=$(jq -sc '[.[] | select(.tid == "TEST-1" or .tid == "TEST-2")] |
      if length == 2 then [.[].by // empty] else "entries: \(length)" end' "$queue_file" 2>/dev/null)
    local said=0 want_said=0
    grep -q 'gives no fresh loop limits' <<<"$err" && said=1
    # The line is for a writer a person could have run: not for the
    # automatic sweep (--auto), not for a marked dispatch.
    [ "$want" = '[]' ] && [ "$flag" != auto ] && want_said=1
    if [ "$got" != "$want" ] || [ "$said" != "$want_said" ]; then
      echo "case '$case': by=$got (want $want), line=$said; queue: $(cat "$queue_file" 2>/dev/null)" >&2
      rm -rf "$repos_root" "$ws"
      return 1
    fi
    rm -rf "$repos_root" "$ws"
  done
  return 0
}

test_dispatch_dry_run_resume_leaves_queue_untouched() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _test_plog "$ws" "TEST-1"
  local queue_file="${ws}/fleet-test-dryresume-spawn-queue.jsonl"

  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-dryresume REPOS_ROOT='$repos_root'
    FLEET_DRY_RUN=true
    FLEET_AUTO_RESTART=true
    TICKET_FLOW_LOCK_DIR='$ws/no-flow-locks'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_campaign_fixture _mock_epic_no_directive)
    _seed_campaign_fixture '$repos_root'
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q '\[DRY-RUN\] would resume TEST-1' <<<"$output" || {
    echo "expected dry-run would-resume line; output: $output" >&2
    return 1
  }
  [ ! -f "$queue_file" ] || ! grep -q '"tid":"TEST-1"' "$queue_file" 2>/dev/null || {
    echo "dry-run wrote a resume queue entry" >&2
    return 1
  }
  grep -q '|META|fleet-restart|' "${ws}/TEST-1-pipeline.log" 2>/dev/null && {
    echo "dry-run wrote a restart marker" >&2
    return 1
  }
  local last_line
  last_line=$(echo "$output" | tail -1)
  grep -q '^\[DRY-RUN\] would resume 1 | blocked 0 | not_ready 0 | would enqueue 1 ticket(s) for INIT-42$' <<<"$last_line" || {
    echo "expected dry-run summary as last line, got '$last_line'" >&2
    return 1
  }
  return 0
}

# A dead pipeline log (no outcome, no worker, no registry pid) must NOT
# consume a capacity slot — the regression this whole change fixes.
test_dispatch_dead_log_does_not_jam_campaign() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _test_plog "$ws" "TEST-DEAD"
  local queue_file="${ws}/fleet-test-deadlog-spawn-queue.jsonl"

  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-deadlog FLEET_MAX_CONCURRENT=1 REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_campaign_fixture _mock_epic_no_directive)
    _seed_campaign_fixture '$repos_root'
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  # TEST-DEAD is not a child of INIT-42, so it was never a candidate for
  # resume — but under the old count it consumed the single slot and TEST-2
  # was never enqueued. Live-only: 0 active → full slot for TEST-2.
  [ -f "$queue_file" ] && grep -q '"tid":"TEST-2"' "$queue_file" 2>/dev/null || {
    echo "dead log jammed dispatch; output: $output; queue: $(cat "$queue_file" 2>/dev/null)" >&2
    return 1
  }
  return 0
}

# The epic's own pending queue entries reserve capacity — a re-dispatch with
# a pending resume entry must not over-enqueue past FLEET_MAX_CONCURRENT.
test_dispatch_reserves_queued_for_epic_slots() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  local queue_file="${ws}/fleet-test-reserve-spawn-queue.jsonl"
  echo '{"tid":"TEST-1","reason":"campaign-resume from INIT-42","timestamp":"2026-08-18T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >"$queue_file"

  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-reserve FLEET_MAX_CONCURRENT=1 REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_campaign_fixture _mock_epic_no_directive)
    _seed_campaign_fixture '$repos_root'
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  # 0 live + 1 queued-for-epic = slot gone → at capacity, TEST-2 not enqueued.
  grep -q "at capacity" <<<"$output" || {
    echo "expected at-capacity; output: $output" >&2
    return 1
  }
  [ "$(grep -c '"tid":"TEST-2"' "$queue_file" 2>/dev/null || true)" = "0" ] || {
    echo "TEST-2 enqueued despite queued-for-epic reservation" >&2
    return 1
  }
  return 0
}

# Every child skipped by blocked-by resolution → blocked N in the summary,
# never a silent "no dispatchable tickets". Manifest model: CRE-103 is
# blocked-by CRE-100, and CRE-100 has no pipeline log at all — "no evidence
# of Done" is what ticket_pipeline_terminal_done treats as blocked (no
# separate live "In Progress" state to fetch anymore).
test_dispatch_reports_blocked_children() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-blocked REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root' INIT-42 true CRE-103
    _seed_child '$repos_root' CRE-103 INIT-42 false CRE-100
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q '^  blocked CRE-103$' <<<"$output" || {
    echo "expected '  blocked CRE-103' line; output: $output" >&2
    return 1
  }
  local last_line
  last_line=$(echo "$output" | tail -1)
  grep -q '^\[DRY-RUN\] would resume 0 | blocked 1 | not_ready 0 | would enqueue 0 ticket(s) for INIT-42$' <<<"$last_line" || {
    echo "expected blocked summary as last line, got '$last_line'" >&2
    return 1
  }
  return 0
}

# tracker-read-failure-policy's distinct "unreadable blocker" fail-closed path
# (test_dispatch_blocker_unreadable_not_enqueued / _all_blockers_unreadable_
# exits_clean, formerly here) was retired by tracker-planner-and-fallback-
# cutover task 3.9: blocked-by resolution no longer calls get_issue on the
# blocker at all — it reads the blocker's OWN pipeline log locally via
# ticket_pipeline_terminal_done (manifest-read.sh), which has no distinct
# "read failed" outcome, only "log shows Done" or "it doesn't" (test above
# covers the latter). Deleted per this migration's own convention: a test
# for a retired code path is deleted, not adapted to assert something the
# code no longer does.

# ── Campaign resume: stop pins incomplete children ──────────────────────────────

# Children query mock for fleet_stop_initiative's step 0 — now routed through
# get_parent_with_children (the client). $1 is the same wrapped
# {"data":{"issue":{"children":{"nodes":[...]}}}} shape the old raw-curl
# fixtures used (test literals unchanged); reshaped here into
# get_parent_with_children's real unwrapped {parent:{...}, children:[...]}
# output, with a non-null parent.id so the "epic exists" guard passes.
# NOTE: _STOP_CHILDREN_JSON is deliberately global (not local) — the mock
# reads it at call time, after _mock_stop_children_query has returned.
_mock_stop_children_query() {
  _STOP_CHILDREN_JSON="$1"
  get_parent_with_children() {
    echo "$_STOP_CHILDREN_JSON" | jq -c '{parent: {id: "epic-1", identifier: "INIT-42"}, children: .data.issue.children.nodes}'
  }
}

# Incomplete-pipeline child, empty queue, no live workers → the child must
# still land in the stop-file's tickets array (the CRE-9 `tickets: []` gap).
test_stop_pins_incomplete_child_with_empty_queue() {
  local ws
  ws=$(_setup_workspace)
  _test_plog "$ws" "TEST-9"
  local children_json='{"data":{"issue":{"children":{"nodes":[{"identifier":"TEST-9"}]}}}}'

  local output
  output=$(bash -c "
    LINEAR_API_KEY=dummy
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _mock_stop_children_query)
    _mock_stop_children_query '$children_json'
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q '  pinned TEST-9 (incomplete pipeline)' <<<"$output" || {
    echo "expected incomplete-pipeline pin line; output: $output" >&2
    return 1
  }
  jq -e '.tickets == ["TEST-9"]' "$ws/stop-INIT-42.json" >/dev/null 2>&1 || {
    echo "stop-file tickets: $(cat "$ws/stop-INIT-42.json" 2>/dev/null)" >&2
    return 1
  }
  return 0
}

# Stop purges campaign-resume-reasoned entries (reason match) AND child-tid
# entries with other reasons (tid match); other epics' entries are kept.
test_stop_purges_campaign_resume_and_child_tid_entries() {
  local ws
  ws=$(_setup_workspace)
  echo '{"tid":"TEST-10","reason":"campaign-resume from INIT-42","timestamp":"2026-08-18T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >"$ws/fleet-default-spawn-queue.jsonl"
  echo '{"tid":"TEST-11","reason":"orphan-reconciliation","timestamp":"2026-08-18T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >>"$ws/fleet-default-spawn-queue.jsonl"
  echo '{"tid":"TEST-KEEP","reason":"campaign-resume from INIT-43","timestamp":"2026-08-18T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >>"$ws/fleet-default-spawn-queue.jsonl"
  local children_json='{"data":{"issue":{"children":{"nodes":[{"identifier":"TEST-11"}]}}}}'

  local output
  output=$(bash -c "
    LINEAR_API_KEY=dummy
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _mock_stop_children_query)
    _mock_stop_children_query '$children_json'
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q 'purged=\["TEST-10","TEST-11"\]' <<<"$output" || {
    echo "expected TEST-10 (reason) + TEST-11 (tid) purged; output: $output" >&2
    return 1
  }
  grep -q '"tid":"TEST-KEEP"' "$ws/fleet-default-spawn-queue.jsonl" 2>/dev/null || {
    echo "INIT-43 entry must be kept; queue: $(cat "$ws/fleet-default-spawn-queue.jsonl" 2>/dev/null)" >&2
    return 1
  }
  grep -q '"tid":"TEST-10"' "$ws/fleet-default-spawn-queue.jsonl" 2>/dev/null && {
    echo "TEST-10 not purged" >&2
    return 1
  }
  return 0
}

# Children-query failure degrades: warning on stderr, stop still completes.
test_stop_children_query_failure_degrades() {
  local ws
  ws=$(_setup_workspace)

  local output
  output=$(bash -c "
    LINEAR_API_KEY=dummy
    source '$LIB_DIR/fleet-dispatch.sh'
    get_parent_with_children() { return 1; }
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q 'cannot fetch children of INIT-42' <<<"$output" || {
    echo "expected children-fetch warning; output: $output" >&2
    return 1
  }
  grep -q 'STOP_RESULT|purged=\[\]|killed=\[\]' <<<"$output" || {
    echo "stop did not complete after children-query failure; output: $output" >&2
    return 1
  }
  [ -f "$ws/stop-INIT-42.json" ] || {
    echo "stop-file missing despite degradation" >&2
    return 1
  }
  return 0
}

# ── Run all tests ────────────────────────────────────────────────────────────────

_run "dispatch_no_linear_api" test_dispatch_no_linear_api
_run "dispatch_missing_initiative_arg" test_dispatch_missing_initiative_arg
_run "dispatch_no_state_execution" test_dispatch_no_state_execution
_run "dispatch_no_child_tickets" test_dispatch_no_child_tickets
_run "dispatch_with_children_correctly" test_dispatch_with_children_extracts_correctly
_run "dispatch_epics_by_label_non_empty" test_dispatch_epics_by_label_site_yields_non_empty_dispatch
_run "dispatch_blocker_done_unblocks" test_dispatch_blocker_done_unblocks
_run "dispatch_cancelled_blocker_keeps_dependent_blocked" test_dispatch_cancelled_blocker_keeps_dependent_blocked
_run "dispatch_skips_cancelled_child" test_dispatch_skips_cancelled_child
_run "dispatch_skips_finished_child" test_dispatch_skips_finished_child
_run "dispatch_skips_a_refused_child" test_dispatch_skips_a_child_whose_manifest_is_refused
_run "dispatch enqueues an _adhoc child listed in children[]" test_dispatch_enqueues_adhoc_child_listed_in_children
_run "cancelled cleanup ticket: no cannot-integrate message" test_dispatch_cancelled_cleanup_ticket_has_no_cannot_integrate_message
_run "cancelled_outcome_is_terminal_for_fleet" test_cancelled_outcome_is_terminal_for_fleet
_run "dispatch_dry_run" test_dispatch_dry_run_no_write
_run "dispatch_queue_idempotent" test_dispatch_queue_idempotent
_run "dispatch_max_concurrent_enforced" test_dispatch_fleet_max_concurrent_enforced
_run "dispatch_uses_the_live_ticket_cap" test_dispatch_uses_the_live_ticket_cap
_run "queue_entry_has_generation" test_queue_entry_has_generation_field
_run "queue_entry_survives_restart" test_queue_entry_survives_simulated_restart
_run "dead_letter_on_exhausted_retries" test_dead_letter_on_exhausted_retries
_run "requeue_dead_letter_stamps_override_terminal" test_requeue_dead_letter_stamps_override_terminal
_run "managed_refuses_an_initiative" test_managed_refuses_an_initiative
_run "requeue_says_by_person_for_a_person" test_requeue_says_by_person_for_a_person
_run "dispatch_marks_a_persons_entries" test_dispatch_marks_a_persons_entries
_run "requeue_dead_letter_rejects_malformed_entry" test_requeue_dead_letter_rejects_malformed_entry
_run "contended_append_retried_then_dead_lettered" test_contended_append_retried_then_dead_lettered
_run "contended_append_retried_and_lands" test_contended_append_retried_and_lands
_run "torn_queue_line_no_false_match" test_torn_queue_line_does_not_false_match
_run "dispatch_enqueues_despite_torn_queue_line" test_dispatch_enqueues_despite_torn_queue_line
_run "multi_repo_creation_covers_all_repos" test_multi_repo_creation_covers_all_repos
_run "multi_repo_creation_failure_gate_stops" test_multi_repo_creation_failure_gate_stops
_run "multi_repo_sync_failure_does_not_block" test_multi_repo_sync_failure_does_not_block
_run "control_git_missing_older_pipeline_lib_refuses_epic" test_control_git_missing_older_pipeline_lib_refuses_epic
_run "control_git_missing_half_copied_lib_refuses_epic" test_control_git_missing_half_copied_lib_refuses_epic
_run "no_epic_branch_lib_stops_an_epic_that_names_a_branch" test_no_epic_branch_lib_stops_an_epic_that_names_a_branch
_run "no_epic_branch_lib_goes_on_for_an_epic_with_no_branch" test_no_epic_branch_lib_goes_on_for_an_epic_with_no_branch
_run "epic_branch_gate_stop_reaches_stdout" test_epic_branch_gate_stop_reaches_stdout
_run "priority_urgent_before_low" test_priority_urgent_before_low
_run "priority_no_priority_sorts_last" test_priority_no_priority_sorts_last_not_first
_run "priority_all_five_levels_order" test_priority_all_five_levels_full_order

# ── Epic-scoped dispatch lock + stop-file gate ────────────────────────────────────

test_concurrent_same_epic_dispatch_single_entry() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _seed_with_children_fixture "$repos_root"
  _seed_blocker_done "$ws" CRE-100

  # Two concurrent dispatches of the same epic — the epic-scoped flock must
  # serialize them so each ticket is enqueued exactly once.
  bash -c "
    REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-42' '$ws'
  " 2>/dev/null &
  local pid1=$!
  bash -c "
    REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-42' '$ws'
  " 2>/dev/null &
  local pid2=$!
  wait "$pid1" "$pid2" 2>/dev/null || true
  rm -rf "$repos_root"

  local queue_file
  queue_file="$ws/fleet-default-spawn-queue.jsonl"
  [ -f "$queue_file" ] || {
    echo "queue file missing"
    return 1
  }
  local count
  count=$(grep -c '"tid":"CRE-10' "$queue_file" || true)
  # CRE-101 and CRE-103 dispatchable (CRE-102 in progress, CRE-103 blocked-by Done)
  [ "$count" -eq 2 ] || {
    echo "expected 2 entries, got $count"
    return 1
  }
  local tids
  tids=$(jq -r '.tid' "$queue_file" 2>/dev/null | sort | uniq -c | awk '$1 > 1' | wc -l)
  [ "$tids" -eq 0 ] || {
    echo "duplicate entries found"
    return 1
  }
  return 0
}

test_dispatch_lock_different_epics_do_not_block() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _seed_with_children_fixture "$repos_root"
  _seed_blocker_done "$ws" CRE-100
  local queue_file
  queue_file="$ws/fleet-default-spawn-queue.jsonl"

  # Hold INIT-43's dispatch lock; dispatching INIT-42 must not block on it.
  (
    flock -x 9
    sleep 2
  ) 9>"${queue_file}.INIT-43.dispatch.lock" &
  local holder=$!
  sleep 0.3

  local output
  output=$(bash -c "
    REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  wait "$holder" 2>/dev/null || true
  rm -rf "$repos_root"

  grep -q "enqueued" <<<"$output" || {
    echo "output: $output"
    return 1
  }
  return 0
}

test_stopped_epic_enqueues_nothing() {
  local ws
  ws=$(_setup_workspace)
  echo '{"initiative_id":"INIT-42","stopped_at":"2026-08-18T00:00:00Z","reason":"test","tickets":["CRE-101"]}' >"$ws/stop-INIT-42.json"

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _mock_epics_by_label_with_children)
    _mock_epics_by_label_with_children
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q "stopped" <<<"$output" || {
    echo "output: $output"
    return 1
  }
  [ ! -f "$ws/fleet-default-spawn-queue.jsonl" ] || {
    echo "queue should not exist"
    return 1
  }
  return 0
}

test_resume_clears_and_dispatches() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _seed_with_children_fixture "$repos_root"
  _seed_blocker_done "$ws" CRE-100
  echo '{"initiative_id":"INIT-42","stopped_at":"2026-08-18T00:00:00Z","reason":"test","tickets":["CRE-101"]}' >"$ws/stop-INIT-42.json"

  local output
  output=$(bash -c "
    REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-42' '$ws' --resume 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q "stop-file cleared" <<<"$output" || {
    echo "output: $output"
    return 1
  }
  [ ! -f "$ws/stop-INIT-42.json" ] || {
    echo "stop-file should be cleared"
    return 1
  }
  [ -f "$ws/fleet-default-spawn-queue.jsonl" ] || {
    echo "queue should exist"
    return 1
  }
  return 0
}

test_stop_file_inert_to_other_epics() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _seed_with_children_fixture "$repos_root"
  _seed_blocker_done "$ws" CRE-100
  echo '{"initiative_id":"INIT-43","stopped_at":"2026-08-18T00:00:00Z","reason":"test","tickets":[]}' >"$ws/stop-INIT-43.json"

  local output
  output=$(bash -c "
    REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q "enqueued" <<<"$output" || {
    echo "output: $output"
    return 1
  }
  return 0
}

# A stop file is replaced whole or not at all: a write that fails keeps the
# file that was there, and no partly written file gets the stop file's name.
test_stop_write_keeps_earlier_file_on_failure() {
  local ws before after rc=0
  ws=$(_setup_workspace)
  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_stop_write '$ws' 'INIT-42' '[\"CRE-101\"]' 'first'
  " >/dev/null 2>&1 || return 1
  before=$(jq -c '.tickets' "$ws/stop-INIT-42.json") || return 1
  [ "$before" = '["CRE-101"]' ] || return 1
  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_stop_write '$ws' 'INIT-42' 'not json' 'second'
  " >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || {
    echo "a failed write returned 0" >&2
    return 1
  }
  after=$(jq -c '.tickets' "$ws/stop-INIT-42.json" 2>/dev/null) || after="unreadable"
  [ "$after" = "$before" ] || {
    echo "stop file after a failed write: $after" >&2
    return 1
  }
  [ "$(find "$ws" -maxdepth 1 -name 'stop-INIT-42.json*' | wc -l)" -eq 1 ] || {
    echo "a temporary file was left behind" >&2
    return 1
  }
  return 0
}

test_stop_initiative_purges_and_writes_stop_file() {
  local ws
  ws=$(_setup_workspace)
  echo '{"tid":"CRE-101","reason":"planned-dispatch from INIT-42","timestamp":"2026-08-18T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >"$ws/fleet-default-spawn-queue.jsonl"
  echo '{"tid":"CRE-102","reason":"planned-dispatch from INIT-42","timestamp":"2026-08-18T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >>"$ws/fleet-default-spawn-queue.jsonl"
  # A run-registry entry with a guaranteed-dead PID — the liveness guard must
  # skip it without a kill and without pinning.
  echo '{"tid":"CRE-102","pid":"999999999","generation":1,"started_at":"2026-08-18T00:00:00Z","reason":"planned-dispatch from INIT-42"}' >"$ws/CRE-102-run.json"

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_stop_initiative 'INIT-42' 'test reason' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q "STOP_RESULT|purged=\[\"CRE-101\",\"CRE-102\"\]|killed=\[\]" <<<"$output" || {
    echo "output: $output"
    return 1
  }
  [ -f "$ws/stop-INIT-42.json" ] || {
    echo "stop-file missing"
    return 1
  }
  local tickets
  tickets=$(jq -c '.tickets' "$ws/stop-INIT-42.json" 2>/dev/null)
  [ "$tickets" = '["CRE-101","CRE-102"]' ] || {
    echo "tickets: $tickets"
    return 1
  }
  # Queue purged of both entries.
  [ ! -f "$ws/fleet-default-spawn-queue.jsonl" ] || {
    echo "queue should be gone"
    return 1
  }
  return 0
}

test_stop_initiative_idempotent() {
  local ws
  ws=$(_setup_workspace)

  local output2
  output2=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_stop_initiative 'INIT-42' 'first' '$ws' 2>&1 >/dev/null
    fleet_stop_initiative 'INIT-42' 'second' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q "STOP_RESULT|purged=\[\]|killed=\[\]" <<<"$output2" || {
    echo "output: $output2"
    return 1
  }
  return 0
}

# F2: purge flock failure must abort the stop — no silent "success" report,
# queue untouched, no stop-file.
test_stop_purge_flock_failure_aborts() {
  local ws
  ws=$(_setup_workspace)
  echo '{"tid":"CRE-101","reason":"planned-dispatch from INIT-42","timestamp":"2026-08-18T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >"$ws/fleet-default-spawn-queue.jsonl"

  local output rc
  output=$(bash -c "
    flock() { return 1; }
    export -f flock
    FLEET_QUEUE_LOCK_TIMEOUT=1
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null)
  rc=$?

  [ "$rc" -ne 0 ] || {
    echo "expected non-zero rc on purge flock failure, got $rc; output: $output" >&2
    rm -rf "$ws"
    return 1
  }
  grep -q "stop aborted" <<<"$output" || {
    echo "expected abort message; output: $output" >&2
    rm -rf "$ws"
    return 1
  }
  grep -q "CRE-101" "$ws/fleet-default-spawn-queue.jsonl" || {
    echo "queue entry lost on failed purge" >&2
    rm -rf "$ws"
    return 1
  }
  [ ! -f "$ws/stop-INIT-42.json" ] || {
    echo "stop-file written despite failed purge" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# F2: the purge re-reads the queue UNDER the flock. An append landing when
# the lock is acquired (another epic's dispatch) must survive the rewrite —
# the pre-fix code read first and clobbered such appends with stale content.
test_stop_purge_keeps_entry_appended_at_lock_time() {
  local ws
  ws=$(_setup_workspace)
  echo '{"tid":"CRE-101","reason":"planned-dispatch from INIT-42","timestamp":"2026-08-18T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >"$ws/fleet-default-spawn-queue.jsonl"

  local output
  output=$(bash -c "
    # On lock acquisition, a concurrent dispatcher for INIT-99 appends its
    # entry — the purge must see it and keep it (it re-reads after flock).
    flock() {
      echo '{\"tid\":\"CRE-201\",\"reason\":\"planned-dispatch from INIT-99\",\"timestamp\":\"2026-08-18T00:00:00Z\",\"restarts\":0,\"dispatch_type\":\"initial\",\"generation\":1}' >>'$ws/fleet-default-spawn-queue.jsonl'
      return 0
    }
    export -f flock
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q "CRE-201" "$ws/fleet-default-spawn-queue.jsonl" || {
    echo "concurrent append clobbered by purge; queue: $(cat "$ws/fleet-default-spawn-queue.jsonl")" >&2
    rm -rf "$ws"
    return 1
  }
  grep -q "CRE-101" "$ws/fleet-default-spawn-queue.jsonl" && {
    echo "INIT-42 entry not purged; queue: $(cat "$ws/fleet-default-spawn-queue.jsonl")" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# F3: a refused kill (rc != 0) must pin the tid WITHOUT reporting it killed.
# The stand-in is defined after the source (sourcing loads the real
# fleet_kill_pipeline over an earlier one) and records its call, so the
# "refused" branch of the stop is the one that runs.
test_stop_kill_refused_pins_not_killed() {
  local ws
  ws=$(_setup_workspace)
  sleep 30 &
  local worker_pid=$!
  echo "{\"tid\":\"CRE-102\",\"pid\":\"${worker_pid}\",\"generation\":1,\"started_at\":\"2026-08-18T00:00:00Z\",\"reason\":\"planned-dispatch from INIT-42\"}" >"$ws/CRE-102-run.json"

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_kill_pipeline() {
      printf '%s|%s\n' \"\$1\" \"\$2\" >>'$ws/kill-calls'
      return 1
    }
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)
  kill "$worker_pid" 2>/dev/null || true
  wait "$worker_pid" 2>/dev/null || true

  [ "$(cat "$ws/kill-calls" 2>/dev/null)" = "CRE-102|epic-stop INIT-42" ] || {
    echo "kill stand-in calls: $(cat "$ws/kill-calls" 2>/dev/null || echo none)" >&2
    rm -rf "$ws"
    return 1
  }
  grep -q '^  kill refused for CRE-102 — pinned, still supervised$' <<<"$output" || {
    echo "no refused line: $output" >&2
    rm -rf "$ws"
    return 1
  }
  grep -q 'STOP_RESULT|purged=\[\]|killed=\[\]|pinned=\["CRE-102"\]' <<<"$output" || {
    echo "output: $output" >&2
    rm -rf "$ws"
    return 1
  }
  jq -e '.tickets == ["CRE-102"]' "$ws/stop-INIT-42.json" >/dev/null 2>&1 || {
    echo "stop-file tickets: $(cat "$ws/stop-INIT-42.json")" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# A child's worker that did not start as a dispatch of this epic (the orphan
# reconcile, a person's start) is stopped with the epic when the tracker
# named the children. The kill is a stand-in that records its call and the
# stop file's tickets at that moment; nothing is signalled.
test_stop_kills_child_worker_started_another_way() {
  local ws
  ws=$(_setup_workspace)
  sleep 30 &
  local worker_pid=$!
  echo "{\"tid\":\"CRE-102\",\"pid\":\"${worker_pid}\",\"generation\":1,\"started_at\":\"2026-08-18T00:00:00Z\",\"reason\":\"orphan-reconciliation\"}" >"$ws/CRE-102-run.json"
  echo "{\"tid\":\"CRE-900\",\"pid\":\"${worker_pid}\",\"generation\":1,\"started_at\":\"2026-08-18T00:00:00Z\",\"reason\":\"person-start\"}" >"$ws/CRE-900-run.json"
  local children_json='{"data":{"issue":{"children":{"nodes":[{"identifier":"CRE-102"}]}}}}'

  local output
  output=$(bash -c "
    LINEAR_API_KEY=dummy
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _mock_stop_children_query)
    _mock_stop_children_query '$children_json'
    fleet_kill_pipeline() {
      printf '%s|%s|%s\n' \"\$1\" \"\$2\" \"\$(jq -c '.tickets' '$ws/stop-INIT-42.json' 2>/dev/null)\" >>'$ws/kill-calls'
      return 1
    }
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)
  kill "$worker_pid" 2>/dev/null || true
  wait "$worker_pid" 2>/dev/null || true

  [ "$(cat "$ws/kill-calls" 2>/dev/null)" = 'CRE-102|epic-stop INIT-42|["CRE-102"]' ] || {
    echo "kill stand-in calls: $(cat "$ws/kill-calls" 2>/dev/null || echo none)" >&2
    rm -rf "$ws"
    return 1
  }
  grep -q 'STOP_RESULT|purged=\[\]|killed=\[\]|pinned=\["CRE-102"\]' <<<"$output" || {
    echo "output: $output" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# With the tracker not reachable the child list is every log in the
# workspace, so it names other epics' tickets: only a worker whose run
# reason names this epic is stopped.
test_stop_fallback_list_kills_by_reason_only() {
  local ws
  ws=$(_setup_workspace)
  _test_plog "$ws" "CRE-102"
  _test_plog "$ws" "CRE-103"
  sleep 30 &
  local worker_pid=$!
  echo "{\"tid\":\"CRE-102\",\"pid\":\"${worker_pid}\",\"generation\":1,\"started_at\":\"2026-08-18T00:00:00Z\",\"reason\":\"orphan-reconciliation\"}" >"$ws/CRE-102-run.json"
  echo "{\"tid\":\"CRE-103\",\"pid\":\"${worker_pid}\",\"generation\":1,\"started_at\":\"2026-08-18T00:00:00Z\",\"reason\":\"campaign-resume from INIT-42\"}" >"$ws/CRE-103-run.json"

  local output
  output=$(bash -c "
    unset LINEAR_API_KEY
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_kill_pipeline() {
      printf '%s|%s\n' \"\$1\" \"\$2\" >>'$ws/kill-calls'
      return 1
    }
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)
  kill "$worker_pid" 2>/dev/null || true
  wait "$worker_pid" 2>/dev/null || true

  grep -q 'falling back to state-dir derivation' <<<"$output" || {
    echo "the fallback list was not used: $output" >&2
    rm -rf "$ws"
    return 1
  }
  [ "$(cat "$ws/kill-calls" 2>/dev/null)" = "CRE-103|epic-stop INIT-42" ] || {
    echo "kill stand-in calls: $(cat "$ws/kill-calls" 2>/dev/null || echo none)" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# The stop file names the ticket before its worker is killed: a fleetd cycle
# that sees the dead worker between the kill and the end of the stop must
# find the pin.
test_stop_pins_before_the_kill() {
  local ws
  ws=$(_setup_workspace)
  sleep 30 &
  local worker_pid=$!
  echo "{\"tid\":\"CRE-102\",\"pid\":\"${worker_pid}\",\"generation\":1,\"started_at\":\"2026-08-18T00:00:00Z\",\"reason\":\"planned-dispatch from INIT-42\"}" >"$ws/CRE-102-run.json"

  # The stand-in is defined after the source: sourcing loads the real one.
  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_kill_pipeline() {
      cat '$ws/stop-INIT-42.json' >'$ws/seen-at-kill' 2>/dev/null
      return 1
    }
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " >/dev/null 2>&1 || true
  kill "$worker_pid" 2>/dev/null || true

  jq -e '.tickets | index("CRE-102") != null' "$ws/seen-at-kill" >/dev/null 2>&1 || {
    echo "stop file at kill time: $(cat "$ws/seen-at-kill" 2>/dev/null || echo none)" >&2
    rm -rf "$ws"
    return 1
  }
  jq -e '.tickets == ["CRE-102"]' "$ws/stop-INIT-42.json" >/dev/null 2>&1 || {
    echo "final stop-file tickets: $(cat "$ws/stop-INIT-42.json")" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# F6: a kill that returns success without terminating (kill-unverified
# survivor) is pinned, never reported killed. The stand-in is defined after
# the source and records its call: it says "killed" and leaves the worker
# alive, so only the stop's own liveness check keeps the ticket out of
# `killed`.
test_stop_unverified_survivor_pinned_not_killed() {
  local ws
  ws=$(_setup_workspace)
  sleep 30 &
  local worker_pid=$!
  echo "{\"tid\":\"CRE-102\",\"pid\":\"${worker_pid}\",\"generation\":1,\"started_at\":\"2026-08-18T00:00:00Z\",\"reason\":\"planned-dispatch from INIT-42\"}" >"$ws/CRE-102-run.json"

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_kill_pipeline() {
      printf '%s|%s\n' \"\$1\" \"\$2\" >>'$ws/kill-calls'
      return 0
    }
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)
  kill "$worker_pid" 2>/dev/null || true
  wait "$worker_pid" 2>/dev/null || true

  [ "$(cat "$ws/kill-calls" 2>/dev/null)" = "CRE-102|epic-stop INIT-42" ] || {
    echo "kill stand-in calls: $(cat "$ws/kill-calls" 2>/dev/null || echo none)" >&2
    rm -rf "$ws"
    return 1
  }
  grep -q '^  CRE-102 survived escalation (kill-unverified) — pinned$' <<<"$output" || {
    echo "no survivor line: $output" >&2
    rm -rf "$ws"
    return 1
  }
  grep -q 'killed=\[\]|pinned=\["CRE-102"\]' <<<"$output" || {
    echo "output: $output" >&2
    rm -rf "$ws"
    return 1
  }
  jq -e '.tickets == ["CRE-102"]' "$ws/stop-INIT-42.json" >/dev/null 2>&1 || {
    echo "stop-file tickets: $(cat "$ws/stop-INIT-42.json")" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# F6: a dead worker with NO queue entry must be pinned on the FIRST stop —
# otherwise restart reconciliation resurrects the stopped epic's ticket.
test_stop_dead_worker_without_queue_entry_pinned() {
  local ws
  ws=$(_setup_workspace)
  echo '{"tid":"CRE-102","pid":"999999999","generation":1,"started_at":"2026-08-18T00:00:00Z","reason":"planned-dispatch from INIT-42"}' >"$ws/CRE-102-run.json"

  local output
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q 'purged=\[\]|killed=\[\]|pinned=\["CRE-102"\]' <<<"$output" || {
    echo "output: $output" >&2
    rm -rf "$ws"
    return 1
  }
  jq -e '.tickets == ["CRE-102"]' "$ws/stop-INIT-42.json" >/dev/null 2>&1 || {
    echo "stop-file tickets: $(cat "$ws/stop-INIT-42.json")" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

# ── Review fixes: fail-closed stop, dedupe, pinned reconcile, pid-reuse ────────

# F06: children-query failure must FAIL CLOSED on the pin guarantee — every
# incomplete pipeline log in the workspace is pinned (completed logs are not).
test_stop_children_query_failure_pins_incomplete_workspace_logs() {
  local ws
  ws=$(_setup_workspace)
  _test_plog "$ws" "TEST-6"
  echo "2026-07-07T10:00:00Z|META|outcome|info|completed" >"$ws/TEST-7-pipeline.log"

  local output
  output=$(bash -c "
    LINEAR_API_KEY=dummy
    source '$LIB_DIR/fleet-dispatch.sh'
    get_parent_with_children() { return 1; }
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q 'cannot fetch children of INIT-42' <<<"$output" || {
    echo "expected children-fetch warning; output: $output" >&2
    return 1
  }
  jq -e '.tickets == ["TEST-6"]' "$ws/stop-INIT-42.json" >/dev/null 2>&1 || {
    echo "expected incomplete TEST-6 pinned, completed TEST-7 not; stop-file: $(cat "$ws/stop-INIT-42.json" 2>/dev/null)" >&2
    return 1
  }
  return 0
}

# F07: two concurrent appends of the same tid produce exactly one queue entry —
# the dedupe re-check lives inside the flock.
test_queue_append_dedupes_under_lock() {
  local ws queue_file
  ws=$(_setup_workspace)
  queue_file="${ws}/fleet-dedupe-spawn-queue.jsonl"
  local entry='{"tid":"TEST-D1","reason":"campaign-resume from INIT-42","generation":1}'

  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_queue_append '$entry' '$queue_file' &
    _fleet_queue_append '$entry' '$queue_file' &
    wait
  " 2>/dev/null || true

  local count
  count=$(grep -c '"tid":"TEST-D1"' "$queue_file" 2>/dev/null || echo 0)
  [ "$count" -eq 1 ] || {
    echo "expected exactly 1 entry for TEST-D1, got ${count}: $(cat "$queue_file" 2>/dev/null)" >&2
    return 1
  }
  return 0
}

# F08: dispatch's campaign-resume hook passes the workspace's stop-file pins —
# a ticket pinned by ANY stop-file must not gain a resume entry.
test_dispatch_reconcile_respects_stop_pins() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _test_plog "$ws" "TEST-P"
  echo '{"initiative_id":"INIT-43","stopped_at":"2026-08-18T00:00:00Z","reason":"test","tickets":["TEST-P"]}' >"$ws/stop-INIT-43.json"

  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-pin REPOS_ROOT='$repos_root'
    FLEET_AUTO_RESTART=true
    TICKET_FLOW_LOCK_DIR='$ws/no-flow-locks'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_midflight_child _mock_epic_no_directive)
    _seed_midflight_child '$repos_root' INIT-42 TEST-P
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q 'TEST-P — pinned by stop-file, left alone' <<<"$output" || {
    echo "expected pinned-skip line; output: $output" >&2
    return 1
  }
  if grep -q '"tid":"TEST-P"' "$ws/fleet-test-pin-spawn-queue.jsonl" 2>/dev/null; then
    echo "pinned TEST-P gained a resume entry" >&2
    return 1
  fi
  return 0
}

# F12: a reused PID fails the /proc start-time check — a dead worker whose
# pid was recycled by an unrelated process must not count as live.
test_registry_pid_alive_rejects_reused_pid() {
  local ws other_pid
  ws=$(_setup_workspace)
  sleep 30 &
  other_pid=$!
  trap 'kill "$other_pid" 2>/dev/null || true' EXIT

  echo "{\"tid\":\"TEST-R1\",\"pid\":\"${other_pid}\",\"generation\":1,\"reason\":\"test\",\"started_at\":\"2020-01-01T00:00:00Z\"}" >"$ws/TEST-R1-run.json"
  if bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _registry_pid_alive 'TEST-R1' '$ws'
  " 2>/dev/null; then
    echo "reused pid (started_at mismatch) counted as live" >&2
    return 1
  fi

  # Positive control: matching started_at → live.
  echo "{\"tid\":\"TEST-R2\",\"pid\":\"${other_pid}\",\"generation\":1,\"reason\":\"test\",\"started_at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" >"$ws/TEST-R2-run.json"
  bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _registry_pid_alive 'TEST-R2' '$ws'
  " 2>/dev/null || {
    echo "matching start time not counted as live" >&2
    return 1
  }
  return 0
}

# F13: a kill-outcome log with a SURVIVING worker still counts as active
# (the kill was written before verification); once the worker dies it frees
# the slot.
test_active_count_kill_outcome_live_worker_counts_active() {
  local ws wk_pid count
  ws=$(_setup_workspace)
  bash -c 'exec -a "claude -p /ticket-auto TEST-K --auto" sleep 30' &
  wk_pid=$!
  trap 'kill "$wk_pid" 2>/dev/null || true' EXIT
  _wait_live "ticket-auto TEST-K( |\$)"
  echo "2026-07-07T10:00:00Z|META|outcome|info|stopped: fleet-kill (SIGTERM)" >"$ws/TEST-K-pipeline.log"

  count=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _active_pipeline_count '$ws'
  " 2>/dev/null || echo -1)
  [ "$count" -eq 1 ] || {
    echo "expected count 1 (survivor with kill outcome), got ${count}" >&2
    return 1
  }

  kill "$wk_pid" 2>/dev/null || true
  wait "$wk_pid" 2>/dev/null || true
  count=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _active_pipeline_count '$ws'
  " 2>/dev/null || echo -1)
  [ "$count" -eq 0 ] || {
    echo "expected count 0 (worker dead), got ${count}" >&2
    return 1
  }
  return 0
}

# _plant_refused <ws> <prefix> — six logs this side does not read, of tickets
# no manifest names: a link to a mid-flight log, a link to a finished log, a
# dangling link, a FIFO, a directory and (not as root) a file with no read
# permission.
_plant_refused() {
  local ws="$1" p="$2"
  mkdir -p "$ws/.elsewhere"
  echo "2026-07-07T10:00:00Z|EXEC|exec|start|mid-flight" >"$ws/.elsewhere/running.log"
  echo "2026-07-07T10:00:00Z|META|outcome|info|completed: STEP_6" >"$ws/.elsewhere/done.log"
  ln -s "$ws/.elsewhere/running.log" "$ws/${p}-1-pipeline.log"
  ln -s "$ws/.elsewhere/done.log" "$ws/${p}-2-pipeline.log"
  ln -s "$ws/.elsewhere/absent.log" "$ws/${p}-3-pipeline.log"
  mkfifo "$ws/${p}-4-pipeline.log"
  mkdir "$ws/${p}-5-pipeline.log"
  if [ "$(id -u)" != "0" ]; then
    echo "2026-07-07T10:00:00Z|EXEC|exec|start|mid-flight" >"$ws/${p}-6-pipeline.log"
    chmod 000 "$ws/${p}-6-pipeline.log"
  fi
}

# Review M1: a log this side does not read takes a dispatch slot only when
# its worker is live. Planted logs of tickets nobody runs count 0, every
# kind alike.
test_active_count_refused_log_without_worker_counts_zero() {
  local ws count
  ws=$(_setup_workspace)
  _plant_refused "$ws" PLANT
  count=$(timeout 30 bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _active_pipeline_count '$ws'
  " 2>/dev/null || echo -1)
  chmod 600 "$ws"/PLANT-6-pipeline.log 2>/dev/null || true
  [ "$count" -eq 0 ] || {
    echo "expected count 0 for refused logs with no live worker, got ${count}" >&2
    return 1
  }
  return 0
}

# ... and a refused log whose worker IS live counts 1, as any live pipeline.
test_active_count_refused_log_with_live_worker_counts_one() {
  local ws wk_pid count
  ws=$(_setup_workspace)
  mkdir -p "$ws/.elsewhere"
  echo "2026-07-07T10:00:00Z|EXEC|exec|start|mid-flight" >"$ws/.elsewhere/running.log"
  ln -s "$ws/.elsewhere/running.log" "$ws/LIVELNK-7-pipeline.log"
  mkfifo "$ws/DEADFIFO-8-pipeline.log"
  bash -c 'exec -a "claude -p /ticket-auto LIVELNK-7 --auto" sleep 30' &
  wk_pid=$!
  trap 'kill "$wk_pid" 2>/dev/null || true' EXIT
  _wait_live "ticket-auto LIVELNK-7( |\$)"
  count=$(timeout 30 bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _active_pipeline_count '$ws'
  " 2>/dev/null || echo -1)
  kill "$wk_pid" 2>/dev/null || true
  wait "$wk_pid" 2>/dev/null || true
  [ "$count" -eq 1 ] || {
    echo "expected count 1 (refused log, live worker), got ${count}" >&2
    return 1
  }
  return 0
}

# The reviewer's case: one epic with ready tickets, planted refused logs of
# tickets no manifest names. Dispatch says and enqueues what it does without
# the planted files.
test_dispatch_planted_refused_logs_do_not_fill_capacity() {
  local out_plain out_planted ws repos_root kind
  for kind in plain planted; do
    ws=$(_setup_workspace)
    repos_root=$(mktemp -d)
    [ "$kind" = planted ] && _plant_refused "$ws" PLANT
    local out
    out=$(timeout 120 bash -c "
      FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-planted FLEET_MAX_CONCURRENT=4 REPOS_ROOT='$repos_root'
      source '$LIB_DIR/fleet-dispatch.sh'
      $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_with_children_fixture)
      _seed_with_children_fixture '$repos_root'
      fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
    " 2>/dev/null || true)
    chmod 600 "$ws"/PLANT-6-pipeline.log 2>/dev/null || true
    rm -rf "$repos_root"
    # The timestamp of the would-be queue entry differs between two runs,
    # and each refused log is one "left alone" stderr line of the reconcile.
    out=$(sed -E 's/"timestamp":"[^"]*"/"timestamp":"T"/' <<<"$out" | grep -v 'log unreadable, left alone' || true)
    if [ "$kind" = plain ]; then out_plain="$out"; else out_planted="$out"; fi
  done
  grep -q "can enqueue up to 4" <<<"$out_plain" || {
    echo "baseline did not report 4 free slots: $out_plain" >&2
    return 1
  }
  grep -q "at capacity" <<<"$out_planted" && {
    echo "planted logs filled the capacity: $out_planted" >&2
    return 1
  }
  [ "$out_plain" = "$out_planted" ] || {
    echo "dispatch output differs with planted refused logs" >&2
    diff <(echo "$out_plain") <(echo "$out_planted") >&2 || true
    return 1
  }
  return 0
}

# An epic stop pins a child whose log is not read, whatever the log's target
# says: a link to a finished log, and a dangling link.
test_stop_pins_child_with_refused_log() {
  local ws
  ws=$(_setup_workspace)
  mkdir -p "$ws/.elsewhere"
  echo "2026-07-07T10:00:00Z|META|outcome|info|completed: STEP_6" >"$ws/.elsewhere/done.log"
  ln -s "$ws/.elsewhere/done.log" "$ws/TEST-9-pipeline.log"
  ln -s "$ws/.elsewhere/absent.log" "$ws/TEST-8-pipeline.log"
  local children_json='{"data":{"issue":{"children":{"nodes":[{"identifier":"TEST-9"},{"identifier":"TEST-8"}]}}}}'

  local output
  output=$(timeout 60 bash -c "
    LINEAR_API_KEY=dummy
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _mock_stop_children_query)
    _mock_stop_children_query '$children_json'
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
  " 2>/dev/null || true)

  grep -q '  pinned TEST-9 (log unreadable)' <<<"$output" || {
    echo "expected an unreadable-log pin for the linked log; output: $output" >&2
    return 1
  }
  grep -q '  pinned TEST-8 (log unreadable)' <<<"$output" || {
    echo "expected an unreadable-log pin for the dangling link; output: $output" >&2
    return 1
  }
  jq -e '(.tickets | sort) == ["TEST-8","TEST-9"]' "$ws/stop-INIT-42.json" >/dev/null 2>&1 || {
    echo "stop-file tickets: $(cat "$ws/stop-INIT-42.json" 2>/dev/null)" >&2
    return 1
  }
  return 0
}

# F16: two dispatch runs over the same workspace enqueue each ticket exactly
# once — the second run is a no-op resume (resumed 0, enqueued 0).
test_dispatch_twice_single_entry_per_tid() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  _test_plog "$ws" "TEST-1"
  local queue_file="${ws}/fleet-test-twice-spawn-queue.jsonl"

  # Run 2 seeds a fresh manifest tree against the same queue: the
  # manifests look un-dispatched again, so only the queue's own per-tid
  # dedup can keep run 2 from enqueuing. Re-seeding the same tree no longer
  # resets run 1's dispatch stamp (write_ticket_manifest keeps lifecycle
  # fields on a re-run, review ARCH-4), which would short-circuit run 2 at
  # "no dispatchable tickets" before the queue is ever consulted.
  local repos_root2
  repos_root2=$(mktemp -d)
  local run1 run2
  run1=$(bash -c "
    FLEET_INSTANCE_ID=test-twice REPOS_ROOT='$repos_root'
    FLEET_AUTO_RESTART=true
    TICKET_FLOW_LOCK_DIR='$ws/no-flow-locks'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_campaign_fixture _mock_epic_no_directive)
    _seed_campaign_fixture '$repos_root'
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  run2=$(bash -c "
    FLEET_INSTANCE_ID=test-twice REPOS_ROOT='$repos_root2'
    FLEET_AUTO_RESTART=true
    TICKET_FLOW_LOCK_DIR='$ws/no-flow-locks'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_campaign_fixture _mock_epic_no_directive)
    _seed_campaign_fixture '$repos_root2'
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root" "$repos_root2"

  for tid in TEST-1 TEST-2; do
    local n
    n=$(grep -c "\"tid\":\"${tid}\"" "$queue_file" 2>/dev/null || echo 0)
    [ "$n" -eq 1 ] || {
      echo "expected exactly 1 queue entry for ${tid}, got ${n}: $(cat "$queue_file" 2>/dev/null)" >&2
      return 1
    }
  done
  echo "$run2" | tail -1 | grep -q 'resumed 0 | dead-lettered 0 | blocked 0 | not_ready 0 | enqueued 0' || {
    echo "expected no-op second run; got: $(echo "$run2" | tail -1)" >&2
    return 1
  }
  return 0
}

# F17: a child at the restart cap dead-letters during dispatch's campaign
# reconcile — the summary surfaces it (no silent "resumed 0").
test_dispatch_dead_letter_at_restart_cap_reported() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  echo "2026-07-07T10:00:00Z|EXEC|exec|start|mid-flight" >"$ws/TEST-8-pipeline.log"
  echo "2026-07-07T10:01:00Z|META|fleet-restart|info|restart 1" >>"$ws/TEST-8-pipeline.log"
  echo "2026-07-07T10:02:00Z|META|fleet-restart|info|restart 2" >>"$ws/TEST-8-pipeline.log"

  local output
  output=$(bash -c "
    FLEET_INSTANCE_ID=test-dlc REPOS_ROOT='$repos_root'
    FLEET_AUTO_RESTART=true
    FLEET_MAX_RESTARTS=2
    TICKET_FLOW_LOCK_DIR='$ws/no-flow-locks'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _seed_midflight_child _mock_epic_no_directive)
    _seed_midflight_child '$repos_root' INIT-42 TEST-8
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q 'fleet-dead-letter|tid=TEST-8|reason=orphaned-after-max-restarts' <<<"$output" || {
    echo "expected dead-letter line; output: $output" >&2
    return 1
  }
  echo "$output" | tail -1 | grep -q 'dead-lettered 1 |' || {
    echo "expected dead-lettered 1 in summary; got: $(echo "$output" | tail -1)" >&2
    return 1
  }
  grep -q '"tid":"TEST-8"' "$ws/fleet-test-dlc-spawn-queue-dead-letter.jsonl" 2>/dev/null || {
    echo "dead-letter file entry missing" >&2
    return 1
  }
  return 0
}

_run "dispatch_resumes_incomplete_child" test_dispatch_resumes_incomplete_child
_run "dispatch_passes_a_persons_mark_to_the_reconcile" test_dispatch_passes_a_persons_mark_to_the_reconcile
_run "dispatch_dry_run_resume_leaves_queue_untouched" test_dispatch_dry_run_resume_leaves_queue_untouched
_run "dispatch_dead_log_does_not_jam_campaign" test_dispatch_dead_log_does_not_jam_campaign
_run "dispatch_reserves_queued_for_epic_slots" test_dispatch_reserves_queued_for_epic_slots
_run "dispatch_reports_blocked_children" test_dispatch_reports_blocked_children
_run "stop_pins_incomplete_child_with_empty_queue" test_stop_pins_incomplete_child_with_empty_queue
# ... and so does one whose worker is live only in the run registry: no
# process carries the ticket id on its command line (a phase worker, an
# adopted one), the run record names a live pid with its start time. One
# slot per such ticket; a run record of a dead or reused pid gives none.
test_active_count_refused_log_registry_only_counts_one() {
  local ws wk_pid count now
  ws=$(_setup_workspace)
  mkdir -p "$ws/.elsewhere"
  echo "2026-07-07T10:00:00Z|EXEC|exec|start|mid-flight" >"$ws/.elsewhere/running.log"
  ln -s "$ws/.elsewhere/running.log" "$ws/REGLNK-1-pipeline.log"
  mkfifo "$ws/REGFIFO-2-pipeline.log"
  mkdir "$ws/REGDIR-3-pipeline.log"
  ln -s "$ws/.elsewhere/running.log" "$ws/REGOLD-4-pipeline.log"
  ln -s "$ws/.elsewhere/running.log" "$ws/REGNONE-5-pipeline.log"
  sleep 30 &
  wk_pid=$!
  trap 'kill "$wk_pid" 2>/dev/null || true' EXIT
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # Live in the registry: the link and the FIFO.
  echo "{\"tid\":\"REGLNK-1\",\"pid\":\"${wk_pid}\",\"generation\":1,\"reason\":\"test\",\"started_at\":\"${now}\"}" >"$ws/REGLNK-1-run.json"
  echo "{\"tid\":\"REGFIFO-2\",\"pid\":\"${wk_pid}\",\"generation\":1,\"reason\":\"test\",\"started_at\":\"${now}\"}" >"$ws/REGFIFO-2-run.json"
  # A reused pid (start time does not match) and a pid that is gone: no slot.
  echo "{\"tid\":\"REGOLD-4\",\"pid\":\"${wk_pid}\",\"generation\":1,\"reason\":\"test\",\"started_at\":\"2020-01-01T00:00:00Z\"}" >"$ws/REGOLD-4-run.json"
  echo "{\"tid\":\"REGDIR-3\",\"pid\":\"999999999\",\"generation\":1,\"reason\":\"test\",\"started_at\":\"${now}\"}" >"$ws/REGDIR-3-run.json"
  if pgrep -f 'REGLNK-1|REGFIFO-2' >/dev/null 2>&1; then
    echo "a process names the ticket: the case would not be registry-only" >&2
    return 1
  fi
  count=$(timeout 30 bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_tid_live() { return 1; }
    _active_pipeline_count '$ws'
  " 2>/dev/null || echo -1)
  [ "$count" -eq 2 ] || {
    kill "$wk_pid" 2>/dev/null || true
    echo "expected count 2 (two refused logs live in the registry only), got ${count}" >&2
    return 1
  }
  # No liveness source at all: nothing counts.
  count=$(timeout 30 bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_tid_live() { return 1; }
    _registry_pid_alive() { return 1; }
    _active_pipeline_count '$ws'
  " 2>/dev/null || echo -1)
  [ "$count" -eq 0 ] || {
    kill "$wk_pid" 2>/dev/null || true
    echo "expected count 0 with no liveness source, got ${count}" >&2
    return 1
  }
  kill "$wk_pid" 2>/dev/null || true
  wait "$wk_pid" 2>/dev/null || true
  count=$(timeout 30 bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    _fleet_tid_live() { return 1; }
    _active_pipeline_count '$ws'
  " 2>/dev/null || echo -1)
  [ "$count" -eq 0 ] || {
    echo "expected count 0 once the registry's worker is gone, got ${count}" >&2
    return 1
  }
  return 0
}
_run "stop_purges_campaign_resume_and_child_tid_entries" test_stop_purges_campaign_resume_and_child_tid_entries
_run "stop_children_query_failure_degrades" test_stop_children_query_failure_degrades
_run "stop_purge_flock_failure_aborts" test_stop_purge_flock_failure_aborts
_run "stop_write_keeps_earlier_file_on_failure" test_stop_write_keeps_earlier_file_on_failure
_run "stop_purge_keeps_entry_appended_at_lock_time" test_stop_purge_keeps_entry_appended_at_lock_time
_run "stop_kill_refused_pins_not_killed" test_stop_kill_refused_pins_not_killed
_run "stop_pins_before_the_kill" test_stop_pins_before_the_kill
_run "stop_kills_child_worker_started_another_way" test_stop_kills_child_worker_started_another_way
_run "stop_fallback_list_kills_by_reason_only" test_stop_fallback_list_kills_by_reason_only
_run "stop_unverified_survivor_pinned_not_killed" test_stop_unverified_survivor_pinned_not_killed
_run "stop_dead_worker_without_queue_entry_pinned" test_stop_dead_worker_without_queue_entry_pinned
_run "stop_children_query_failure_pins_incomplete_workspace_logs" test_stop_children_query_failure_pins_incomplete_workspace_logs
_run "queue_append_dedupes_under_lock" test_queue_append_dedupes_under_lock
_run "dispatch_reconcile_respects_stop_pins" test_dispatch_reconcile_respects_stop_pins
_run "registry_pid_alive_rejects_reused_pid" test_registry_pid_alive_rejects_reused_pid
_run "active_count_kill_outcome_live_worker_counts_active" test_active_count_kill_outcome_live_worker_counts_active
_run "active_count_refused_log_without_worker_counts_zero" test_active_count_refused_log_without_worker_counts_zero
_run "active_count_refused_log_with_live_worker_counts_one" test_active_count_refused_log_with_live_worker_counts_one
_run "active_count_refused_log_registry_only_counts_one" test_active_count_refused_log_registry_only_counts_one
_run "dispatch_planted_refused_logs_do_not_fill_capacity" test_dispatch_planted_refused_logs_do_not_fill_capacity
_run "stop_pins_child_with_refused_log" test_stop_pins_child_with_refused_log
_run "dispatch_twice_single_entry_per_tid" test_dispatch_twice_single_entry_per_tid
_run "dispatch_dead_letter_at_restart_cap_reported" test_dispatch_dead_letter_at_restart_cap_reported
_run "concurrent_same_epic_dispatch_single_entry" test_concurrent_same_epic_dispatch_single_entry
_run "dispatch_lock_different_epics_do_not_block" test_dispatch_lock_different_epics_do_not_block
_run "stopped_epic_enqueues_nothing" test_stopped_epic_enqueues_nothing
_run "resume_clears_and_dispatches" test_resume_clears_and_dispatches
_run "stop_file_inert_to_other_epics" test_stop_file_inert_to_other_epics
_run "stop_initiative_purges_and_writes_stop_file" test_stop_initiative_purges_and_writes_stop_file
_run "stop_initiative_idempotent" test_stop_initiative_idempotent
_run "repos_under_root_finds_nested_repos" test_repos_under_root_finds_nested_repos
_run "repos_under_root_respects_depth_limit" test_repos_under_root_respects_depth_limit
_run "repos_under_root_explicit_override" test_repos_under_root_explicit_override
_run "repos_under_root_single_repo_root_lists_itself_only" test_repos_under_root_single_repo_root_lists_itself_only
_run "repos_under_root_repo_root_with_child_clones" test_repos_under_root_repo_root_with_child_clones
_run "repos_under_root_asks_git_only_for_git_entries" test_repos_under_root_asks_git_only_for_git_entries

# ── tracker-local-facts-read-migration (task 4.1-4.4) ───────────────────────

test_dispatch_manifest_epic_not_dispatched() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_epic_manifest "INIT-60" "epic/x" "epic" "manual" '[]' >/dev/null

  local output
  output=$(bash -c "
    REPOS_ROOT='$repos_root'
    FLEET_DRY_RUN=true
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-60' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q "not in execution state (manifest dispatch=false)" <<<"$output" || {
    echo "expected manifest-sourced not-in-execution message, got: $output" >&2
    return 1
  }
  ! grep -q "enqueued" <<<"$output" || {
    echo "should not have enqueued anything: $output" >&2
    return 1
  }
}
_run "dispatch_manifest_epic_not_dispatched" test_dispatch_manifest_epic_not_dispatched

test_dispatch_manifest_full_localization() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  REPOS_ROOT="$repos_root" write_epic_manifest "INIT-61" "epic/x" "epic" "manual" \
    '["CRE-410","CRE-411","CRE-412"]' >/dev/null
  REPOS_ROOT="$repos_root" stamp_epic_dispatch "INIT-61" >/dev/null

  # CRE-410: already dispatched — must not be re-enqueued.
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-410" "INIT-61" "bug" '[]' >/dev/null
  REPOS_ROOT="$repos_root" stamp_ticket_dispatch "CRE-410" >/dev/null
  _seed_stage "$repos_root" "CRE-410" "In Progress"
  _seed_readiness "$repos_root" "CRE-410" "ready"

  # CRE-411: undispatched, blocked_by an unfinished ticket (no pipeline log).
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-411" "INIT-61" "bug" '["CRE-409"]' >/dev/null
  _seed_readiness "$repos_root" "CRE-411" "ready"

  # CRE-412: undispatched, blocked_by a Done ticket — dispatchable.
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-412" "INIT-61" "bug" '["CRE-408"]' >/dev/null
  _seed_readiness "$repos_root" "CRE-412" "ready"
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >"$ws/CRE-408-pipeline.log"

  # No get_issue/get_epics_by_label mock declared anywhere — proves this
  # path issues no live tracker call at all.
  local output
  output=$(bash -c "
    REPOS_ROOT='$repos_root'
    FLEET_DRY_RUN=true
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-61' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q "would enqueue: .*CRE-412" <<<"$output" || {
    echo "expected CRE-412 to be enqueued: $output" >&2
    return 1
  }
  ! grep -q "CRE-410" <<<"$output" || {
    echo "already-dispatched CRE-410 should never be considered: $output" >&2
    return 1
  }
  grep -q "blocked CRE-411" <<<"$output" || {
    echo "expected CRE-411 reported as blocked: $output" >&2
    return 1
  }
}
_run "dispatch_manifest_full_localization" test_dispatch_manifest_full_localization

# GitHub #412: a blocker whose run completed but left its PR for a human
# (`completed: STEP_6` is written either way) must not release its
# dependent until the merge is recorded. Three blockers, one per state:
# CRE-430 PR open, CRE-431 PR closed unmerged, CRE-432 PR with no merge
# evidence at all. Then merge-poll records CRE-430's merge — the next pass
# (no new pipeline run) releases CRE-440.
test_dispatch_blocker_unmerged_pr_holds_dependent() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  REPOS_ROOT="$repos_root" write_epic_manifest "INIT-63" "epic/x" "epic" "manual" \
    '["CRE-440","CRE-441","CRE-442"]' >/dev/null
  REPOS_ROOT="$repos_root" stamp_epic_dispatch "INIT-63" >/dev/null
  local child blocker
  for child in CRE-440:CRE-430 CRE-441:CRE-431 CRE-442:CRE-432; do
    blocker="${child#*:}"
    child="${child%%:*}"
    REPOS_ROOT="$repos_root" write_ticket_manifest "$child" "INIT-63" "bug" "[\"$blocker\"]" >/dev/null
    _seed_readiness "$repos_root" "$child" "ready"
    {
      echo "2026-01-01T00:00:01Z|META|pr-created|info|{\"pr\":${blocker#CRE-},\"url\":null,\"repo\":\"acme/repo\"}"
      echo "2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|skipped: pipeline autonomy=manual requires human merge"
      echo "2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6"
    } >"$ws/${blocker}-pipeline.log"
  done
  echo '{"kind":"merge","tid":"CRE-430","pr":430,"repo":"acme/repo","state":"open"}' >>"$ws/runs.jsonl"
  echo '{"kind":"merge","tid":"CRE-431","pr":431,"repo":"acme/repo","state":"closed"}' >>"$ws/runs.jsonl"

  local script="
    REPOS_ROOT='$repos_root'
    FLEET_DRY_RUN=true
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-63' '$ws' 2>&1
  "
  local output
  output=$(bash -c "$script" 2>/dev/null || true)

  local rc=0
  grep -q "blocked by CRE-430 (run completed, PR still open" <<<"$output" || {
    echo "expected CRE-430's open PR to block CRE-440: $output" >&2
    rc=1
  }
  grep -q "blocked by CRE-431 (PR closed unmerged" <<<"$output" || {
    echo "expected CRE-431's closed-unmerged PR to block (and be surfaced): $output" >&2
    rc=1
  }
  grep -q "blocked by CRE-432 (run completed, PR merge state unknown" <<<"$output" || {
    echo "expected CRE-432's unknown merge state to block: $output" >&2
    rc=1
  }
  ! grep -q "would enqueue:" <<<"$output" || {
    echo "nothing should be enqueued while every blocker's PR is unmerged: $output" >&2
    rc=1
  }

  # The human merges CRE-430's PR; fleetd's periodic merge-poll sweep
  # appends the merge event. The next dispatch pass releases CRE-440 only.
  echo '{"kind":"merge","tid":"CRE-430","pr":430,"repo":"acme/repo","state":"merged"}' >>"$ws/runs.jsonl"
  output=$(bash -c "$script" 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q "blocked-by CRE-430 resolved (Done, merged)" <<<"$output" || {
    echo "expected CRE-430 resolved once merged: $output" >&2
    rc=1
  }
  grep -q "would enqueue: .*CRE-440" <<<"$output" || {
    echo "expected CRE-440 enqueued after its blocker merged: $output" >&2
    rc=1
  }
  ! grep -qE "would enqueue: .*CRE-44[12]" <<<"$output" || {
    echo "CRE-441/CRE-442 must stay blocked: $output" >&2
    rc=1
  }
  return "$rc"
}
_run "dispatch_blocker_unmerged_pr_holds_dependent" test_dispatch_blocker_unmerged_pr_holds_dependent

# tracker-planner-and-fallback-cutover task 3.9 retired the per-child live
# get_issue fallback entirely (fleet-dispatch.sh:643-649) — a child named in
# the epic manifest with no ticket manifest of its own is now a reported
# data-integrity gap, never a live-fetch-and-enqueue path. Renamed and
# rewritten from the old test_dispatch_manifest_per_child_fallback, which
# asserted the retired "no manifest, live fallback" behavior.
test_dispatch_manifest_per_child_skipped_without_manifest() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  REPOS_ROOT="$repos_root" write_epic_manifest "INIT-62" "epic/x" "epic" "manual" '["CRE-420"]' >/dev/null
  REPOS_ROOT="$repos_root" stamp_epic_dispatch "INIT-62" >/dev/null
  # CRE-420 has NO ticket manifest — must be skipped, not live-fetched.

  local output
  output=$(bash -c "
    REPOS_ROOT='$repos_root'
    FLEET_DRY_RUN=true
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    get_issue() { return 1; }
    fleet_dispatch_initiative 'INIT-62' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q "skip CRE-420 (no ticket manifest)" <<<"$output" || {
    echo "expected CRE-420 to be skipped for having no ticket manifest: $output" >&2
    return 1
  }
  grep -q "would enqueue: .*CRE-420" <<<"$output" && {
    echo "CRE-420 must never be enqueued with no ticket manifest: $output" >&2
    return 1
  }
  return 0
}
_run "dispatch_manifest_per_child_skipped_without_manifest" test_dispatch_manifest_per_child_skipped_without_manifest

test_dispatch_stamps_ticket_manifest_on_real_enqueue() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  REPOS_ROOT="$repos_root" write_epic_manifest "INIT-63" "epic/x" "epic" "manual" '["CRE-430"]' >/dev/null
  REPOS_ROOT="$repos_root" stamp_epic_dispatch "INIT-63" >/dev/null
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-430" "INIT-63" "bug" '[]' >/dev/null
  _seed_readiness "$repos_root" "CRE-430" "ready"

  # Real (non-dry-run) enqueue — task 1.6's dispatch stamp must fire.
  bash -c "
    REPOS_ROOT='$repos_root'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-dispatch.sh'
    fleet_dispatch_initiative 'INIT-63' '$ws' >/dev/null 2>&1
  "

  local dispatch_flag
  dispatch_flag=$(REPOS_ROOT="$repos_root" get_ticket_manifest_field "CRE-430" dispatch 2>/dev/null)
  rm -rf "$repos_root"

  [ "$dispatch_flag" = "true" ] || {
    echo "expected CRE-430's manifest dispatch flag to be stamped true after real enqueue, got '$dispatch_flag'" >&2
    return 1
  }
}
_run "dispatch_stamps_ticket_manifest_on_real_enqueue" test_dispatch_stamps_ticket_manifest_on_real_enqueue

# ═══════════════════════════════════════════════════════════════════════════
# Readiness exclusion (dor-readiness-gate-foundation task 7.7)
# ═══════════════════════════════════════════════════════════════════════════

# A body with every section check_planned_body (and, since dor-quality-score,
# INTENT_MISSING/REPRO_NO_EXPECTED_ACTUAL) requires — based on
# test-gate-check.sh's own Check 2.7e fixture, plus a Reproduction Steps
# section and Expected/Actual Behaviour: _seed_child always writes manifest
# type "bug" (hardcoded, matching every other fixture in this file), and
# REPRO_MISSING/REPRO_NO_EXPECTED_ACTUAL are hard codes for type=bug — so a
# live readiness computation (no cached `ready` field) resolves `ready`, not
# `not-ready`.
_full_planned_body='## Steps to Reproduce
1. Log in as `admin` (password: `admin`)
2. Navigate via `Settings > Handovers` — do NOT paste a URL
3. Click Save with the form in a valid state

## Expected Behaviour
The handover saves and a confirmation toast appears.

## Actual Behaviour
The Save button does nothing and no toast appears.

## Acceptance Criteria
- [ ] Save button works
- [ ] Error toast appears

## Test User
`admin` — password `admin`

## Scope
| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | gateway | page |

## Navigation Path
`Settings > Handovers > Save`

## Steps to Reproduce
1. Open the page
2. Click save
'

# Not-ready child excluded and counted separately from a blocked one — the
# fleet-dispatch spec's "Not-ready children are counted distinctly from
# blocked children" scenario.
test_dispatch_not_ready_child_excluded_and_counted_separately() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-notready REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root' INIT-42 true CRE-201 CRE-202
    _seed_child '$repos_root' CRE-201 INIT-42 false '' not-ready
    _seed_child '$repos_root' CRE-202 INIT-42 false CRE-100
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q '^  not-ready CRE-201 ' <<<"$output" || {
    echo "expected CRE-201 reported not-ready; output: $output" >&2
    return 1
  }
  grep -q '^  blocked CRE-202$' <<<"$output" || {
    echo "expected CRE-202 reported blocked; output: $output" >&2
    return 1
  }
  local last_line
  last_line=$(echo "$output" | tail -1)
  grep -q '^\[DRY-RUN\] would resume 0 | blocked 1 | not_ready 1 | would enqueue 0 ticket(s) for INIT-42$' <<<"$last_line" || {
    echo "expected blocked/not_ready counted separately, got '$last_line'" >&2
    return 1
  }
  return 0
}
_run "dispatch_not_ready_child_excluded_and_counted_separately" test_dispatch_not_ready_child_excluded_and_counted_separately

# A child with no cached readiness field at all is evaluated live via
# ensure_ticket_readiness — the computed result, not a hardcoded exclusion,
# decides whether it dispatches. Proven both directions: unavailable (no
# body reachable in this test environment) excludes it, and a live body
# resolved through a mocked get_issue lets it through.
test_dispatch_no_readiness_field_computed_live_unavailable_excludes() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-liveunavail REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root' INIT-42 true CRE-301
    _seed_child '$repos_root' CRE-301 INIT-42 false '' none
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q '^  not-ready CRE-301 ' <<<"$output" || {
    echo "expected CRE-301 (no cached readiness, no body reachable) excluded as not-ready; output: $output" >&2
    return 1
  }
}
_run "dispatch_no_readiness_field_computed_live_unavailable_excludes" test_dispatch_no_readiness_field_computed_live_unavailable_excludes

test_dispatch_no_readiness_field_computed_live_body_admits() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local fake_issue
  fake_issue=$(jq -n --arg desc "$_full_planned_body" '{id:"CRE-302",identifier:"CRE-302",title:"Test",description:$desc}')

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-livebody REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    get_issue() { echo '$fake_issue'; }
    _seed_epic '$repos_root' INIT-42 true CRE-302
    _seed_child '$repos_root' CRE-302 INIT-42 false '' none
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q 'would enqueue: .*CRE-302' <<<"$output" || {
    echo "expected CRE-302 (no cached readiness, live body resolves ready) enqueued; output: $output" >&2
    return 1
  }
  grep -q '^  not-ready CRE-302 ' <<<"$output" && {
    echo "CRE-302 should not be excluded once live computation resolves ready; output: $output" >&2
    return 1
  }
  return 0
}
_run "dispatch_no_readiness_field_computed_live_body_admits" test_dispatch_no_readiness_field_computed_live_body_admits

# A needs-info-flagged child is excluded even with a cached `ready: ready`
# object — the flag check is always live (ticket_dispatch_blocked_by_flags),
# never satisfied from the cached readiness verdict.
test_dispatch_needs_info_child_excluded() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-needsinfo REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root' INIT-42 true CRE-303
    _seed_child '$repos_root' CRE-303 INIT-42 false
    _mock_epic_no_directive
    manifest_path=\$(get_ticket_manifest_path CRE-303)
    tmp=\$(jq -c '.flags = [\"needs-info\"]' \"\$manifest_path\")
    echo \"\$tmp\" >\"\$manifest_path\"
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q '^  not-ready CRE-303 .*needs_info=true' <<<"$output" || {
    echo "expected CRE-303 excluded for needs-info flag; output: $output" >&2
    return 1
  }
  grep -q 'would enqueue: .*CRE-303' <<<"$output" && {
    echo "CRE-303 must never be enqueued while needs-info is set; output: $output" >&2
    return 1
  }
  return 0
}
_run "dispatch_needs_info_child_excluded" test_dispatch_needs_info_child_excluded

# ═══════════════════════════════════════════════════════════════════════════
# Score/gaps reporting (dor-quality-score task 8.8) — reported only, never
# routed on. A not-ready child's cached score/gaps appear in the summary
# line; a not-ready child with no cached score changes nothing about the
# dispatch decision itself (score presence is purely cosmetic on the line).
# ═══════════════════════════════════════════════════════════════════════════

test_dispatch_not_ready_summary_includes_score_and_gaps() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-scoregaps REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root' INIT-42 true CRE-501
    _seed_child '$repos_root' CRE-501 INIT-42 false '' not-ready
    manifest_path=\$(get_ticket_manifest_path CRE-501)
    tmp=\$(jq -c '.ready.score = 41 | .ready.gaps = [\"requirement_completeness\", \"deep_scope_ambiguity\"]' \"\$manifest_path\")
    echo \"\$tmp\" >\"\$manifest_path\"
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q '^  not-ready CRE-501 .*score=41 gaps=requirement_completeness,deep_scope_ambiguity' <<<"$output" || {
    echo "expected CRE-501's not-ready line to report score=41 and its gaps; output: $output" >&2
    return 1
  }
  return 0
}
_run "dispatch_not_ready_summary_includes_score_and_gaps" test_dispatch_not_ready_summary_includes_score_and_gaps

# dor-semantic-evaluator task 7.2: a child carrying a SEMANTIC_* code (from
# ready.missing) is refused (excluded from enqueue, counted under
# not_ready) and the code is named in the not-ready summary line, alongside
# a disputed deterministic code's reason and waive command.
test_dispatch_semantic_scope_child_refused_and_reported() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-semscope REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root' INIT-42 true CRE-701
    _seed_child '$repos_root' CRE-701 INIT-42 false '' not-ready
    manifest_path=\$(get_ticket_manifest_path CRE-701)
    tmp=\$(jq -c '.ready.missing = [\"SEMANTIC_SCOPE\", \"AC_VAGUE\"]
      | .ready.semantic = {evaluator:\"dor-semantic-v1\",
          audit:[{code:\"AC_VAGUE\", verdict:\"disputed\", reason:\"AC-4 already qualifies this\"}]}' \"\$manifest_path\")
    echo \"\$tmp\" >\"\$manifest_path\"
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q 'not-ready CRE-701' <<<"$output" || {
    echo "expected CRE-701 to be reported not-ready; output: $output" >&2
    return 1
  }
  grep -q 'CRE-701 .*not enqueue' <<<"$output" && {
    echo "CRE-701 must not be enqueued: $output" >&2
    return 1
  }
  grep -q 'semantic=SEMANTIC_SCOPE' <<<"$output" || {
    echo "expected semantic=SEMANTIC_SCOPE in the not-ready line; output: $output" >&2
    return 1
  }
  grep -q 'disputed=\[AC_VAGUE (AC-4 already qualifies this) — waive: dor-check.sh --waive CRE-701 AC_VAGUE' <<<"$output" || {
    echo "expected the disputed AC_VAGUE entry with its waive command; output: $output" >&2
    return 1
  }
  grep -qE 'not_ready [1-9]' <<<"$output" || {
    echo "expected the fleet summary line to count CRE-701 under not_ready; output: $output" >&2
    return 1
  }
  return 0
}
_run "dispatch_semantic_scope_child_refused_and_reported" test_dispatch_semantic_scope_child_refused_and_reported

# planner-refinement-convergence task 5.2: a disputed code that the audit
# demoted (a key of ready.demoted) gets no waive hint — it no longer blocks,
# so there is nothing to waive — while an undemoted dispute keeps its hint.
test_dispatch_demoted_dispute_has_no_waive_hint() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-demoted REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root' INIT-42 true CRE-702
    _seed_child '$repos_root' CRE-702 INIT-42 false '' not-ready
    manifest_path=\$(get_ticket_manifest_path CRE-702)
    tmp=\$(jq -c '.ready.missing = [\"NAV_PATH_MISSING\"]
      | .ready.advisory = [\"AC_VAGUE\"]
      | .ready.demoted = {AC_VAGUE:{by:\"dor-semantic-audit\", reason:\"AC-4 already qualifies this\",
          quote:\"q\", body_hash:\"sha256:x\", evaluator:\"dor-semantic-v1\"}}
      | .ready.semantic = {evaluator:\"dor-semantic-v1\",
          audit:[{code:\"AC_VAGUE\", verdict:\"disputed\", reason:\"AC-4 already qualifies this\"},
                 {code:\"NAV_PATH_MISSING\", verdict:\"disputed\", reason:\"nav is in the intro\"}]}' \"\$manifest_path\")
    echo \"\$tmp\" >\"\$manifest_path\"
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q 'not-ready CRE-702' <<<"$output" || {
    echo "expected CRE-702 to be reported not-ready; output: $output" >&2
    return 1
  }
  grep -q 'waive CRE-702 AC_VAGUE' <<<"$output" && {
    echo "a demoted code must not get a waive hint; output: $output" >&2
    return 1
  }
  grep -q 'disputed=\[NAV_PATH_MISSING (nav is in the intro) — waive: dor-check.sh --waive CRE-702 NAV_PATH_MISSING' <<<"$output" || {
    echo "expected the undemoted NAV_PATH_MISSING dispute to keep its waive hint; output: $output" >&2
    return 1
  }
  return 0
}
_run "dispatch_demoted_dispute_has_no_waive_hint" test_dispatch_demoted_dispute_has_no_waive_hint

# planner-refinement-convergence task 5.2: a child whose only hard code was
# demoted by the audit (set_ticket_demotions moves it to advisory and
# recomputes status) is ready and is enqueued — dispatch reads status /
# missing only, never ready.demoted.
test_dispatch_child_with_only_demoted_code_is_enqueued() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)

  local output
  output=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-demoted-only REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root' INIT-42 true CRE-703
    _seed_child '$repos_root' CRE-703 INIT-42 false '' none
    _seed_readiness '$repos_root' CRE-703 not-ready '[\"AC_VAGUE\"]'
    manifest_path=\$(get_ticket_manifest_path CRE-703)
    tmp=\$(jq -c '.ready.body_hash = \"sha256:x\"' \"\$manifest_path\")
    echo \"\$tmp\" >\"\$manifest_path\"
    set_ticket_demotions CRE-703 '{\"AC_VAGUE\":{\"by\":\"dor-semantic-audit\",\"reason\":\"r\",\"quote\":\"q\",\"body_hash\":\"sha256:x\",\"evaluator\":\"dor-semantic-v1\"}}' || echo 'DEMOTE-FAILED'
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>&1
  " 2>/dev/null || true)
  rm -rf "$repos_root"

  grep -q 'DEMOTE-FAILED' <<<"$output" && {
    echo "set_ticket_demotions fixture write failed; output: $output" >&2
    return 1
  }
  grep -q 'not-ready CRE-703' <<<"$output" && {
    echo "CRE-703's only hard code was demoted, it must not be not-ready; output: $output" >&2
    return 1
  }
  grep -q '\[DRY-RUN\] would enqueue:.*CRE-703' <<<"$output" || {
    echo "expected CRE-703 to be enqueued; output: $output" >&2
    return 1
  }
  return 0
}
_run "dispatch_child_with_only_demoted_code_is_enqueued" test_dispatch_child_with_only_demoted_code_is_enqueued

test_dispatch_decision_identical_with_and_without_score() {
  local ws1 ws2 repos_root1 repos_root2 out_with out_without
  ws1=$(_setup_workspace)
  repos_root1=$(mktemp -d)
  out_with=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-withscore REPOS_ROOT='$repos_root1'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root1' INIT-42 true CRE-601
    _seed_child '$repos_root1' CRE-601 INIT-42 false '' not-ready
    manifest_path=\$(get_ticket_manifest_path CRE-601)
    tmp=\$(jq -c '.ready.score = 41' \"\$manifest_path\")
    echo \"\$tmp\" >\"\$manifest_path\"
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws1' 2>&1 | tail -1
  " 2>/dev/null || true)
  rm -rf "$repos_root1"

  ws2=$(_setup_workspace)
  repos_root2=$(mktemp -d)
  out_without=$(bash -c "
    FLEET_DRY_RUN=true FLEET_INSTANCE_ID=test-withoutscore REPOS_ROOT='$repos_root2'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child _mock_epic_no_directive)
    _seed_epic '$repos_root2' INIT-42 true CRE-601
    _seed_child '$repos_root2' CRE-601 INIT-42 false '' not-ready
    _mock_epic_no_directive
    fleet_dispatch_initiative 'INIT-42' '$ws2' 2>&1 | tail -1
  " 2>/dev/null || true)
  rm -rf "$repos_root2"

  [ "$out_with" = "$out_without" ] || {
    echo "expected the dispatch summary/decision line to be identical with and without a cached score; with='$out_with' without='$out_without'" >&2
    return 1
  }
  return 0
}
_run "dispatch_decision_identical_with_and_without_score" test_dispatch_decision_identical_with_and_without_score

# A child whose queue append ends in the dead-letter file is counted in the
# summary line, which POST /dispatch returns as its message.
test_dispatch_summary_counts_dead_lettered_child() {
  local ws repos_root last
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  last=$(bash -c "
    FLEET_INSTANCE_ID=test-dlcount REPOS_ROOT='$repos_root'
    source '$LIB_DIR/fleet-dispatch.sh'
    $(declare -f _seed_epic _seed_readiness _seed_stage _seed_child)
    _seed_epic '$repos_root' INIT-42 true CRE-101
    _seed_child '$repos_root' CRE-101 INIT-42 false
    _fleet_queue_append() { return 1; }
    fleet_dispatch_initiative 'INIT-42' '$ws' 2>/dev/null | tail -1
  " 2>/dev/null || true)
  rm -rf "$repos_root" "$ws"
  case "$last" in
  *"dead-lettered 1 |"*"enqueued 0 ticket(s) for INIT-42") return 0 ;;
  esac
  echo "summary: $last" >&2
  return 1
}
_run "dispatch_summary_counts_dead_lettered_child" test_dispatch_summary_counts_dead_lettered_child

# The script run as a command passes --resume on when it follows the workspace.
test_cli_resume_after_workspace_clears_stop_file() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  echo '{"initiative_id":"INIT-42","stopped_at":"2026-08-18T00:00:00Z","reason":"test","tickets":[]}' >"$ws/stop-INIT-42.json"
  REPOS_ROOT="$repos_root" FLEET_DRY_RUN=true TICKET_LIB_SYNC_CHECK=off \
    bash "$LIB_DIR/fleet-dispatch.sh" INIT-42 "$ws" --resume >"$ws/out" 2>&1 || true
  if [ -f "$ws/stop-INIT-42.json" ]; then
    echo "stop file kept: $(cat "$ws/out")" >&2
    rm -rf "$repos_root" "$ws"
    return 1
  fi
  rm -rf "$repos_root" "$ws"
  return 0
}
_run "cli_resume_after_workspace_clears_stop_file" test_cli_resume_after_workspace_clears_stop_file

# A kill that the stand-in really makes (it ends the test's own sleeper,
# waits until the process is gone, and says so; the stop runs in a subshell,
# which cannot `wait` for it) is the one case reported in `killed`. With the two tests above
# (refused, and "killed" with the worker still alive) this pins what an epic
# stop reports today for a worker whose run file names the epic.
test_stop_verified_kill_is_reported_killed() {
  local ws output
  ws=$(_setup_workspace)
  output=$(bash -c "
    source '$LIB_DIR/fleet-dispatch.sh'
    sleep 30 &
    worker_pid=\$!
    echo '{\"tid\":\"CRE-102\",\"pid\":\"'\$worker_pid'\",\"generation\":1,\"started_at\":\"2026-08-18T00:00:00Z\",\"reason\":\"planned-dispatch from INIT-42\"}' >'$ws/CRE-102-run.json'
    fleet_kill_pipeline() {
      local n=0
      kill \"\$worker_pid\" 2>/dev/null
      while kill -0 \"\$worker_pid\" 2>/dev/null && [ \"\$n\" -lt 100 ]; do
        sleep 0.05
        n=\$((n + 1))
      done
      return 0
    }
    fleet_stop_initiative 'INIT-42' 'test' '$ws' 2>&1
    kill \"\$worker_pid\" 2>/dev/null
    wait \"\$worker_pid\" 2>/dev/null
    true
  " 2>/dev/null || true)

  grep -q '^  killed CRE-102$' <<<"$output" &&
    grep -q 'STOP_RESULT|purged=\[\]|killed=\["CRE-102"\]|pinned=\[\]' <<<"$output" || {
    echo "output: $output" >&2
    rm -rf "$ws"
    return 1
  }
  jq -e '.tickets == ["CRE-102"]' "$ws/stop-INIT-42.json" >/dev/null 2>&1 || {
    echo "stop-file tickets: $(cat "$ws/stop-INIT-42.json")" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}
_run "stop_verified_kill_is_reported_killed" test_stop_verified_kill_is_reported_killed

# ── The stand-in for a missing or too old worker-zone.sh ───────────────────────
# fleet-dispatch.sh defines `_wz_absent` and `wz_view` itself when no worker-zone.sh
# with `_wz_deployment` is beside it: "the plain commands stand in; with a
# deployment file they refuse". The file is sourced through a link in a
# folder that holds nothing else (or an older worker-zone.sh): every fleet
# script carries the same generated loader and the last one sourced wins, so
# only alone is it this file's copy that answers. The stand-in reads
# the fixed path /etc/fleet-controller/deployment.json, so the probe's own
# `[` sends a test of that one path to a scratch file; every other test is
# the builtin. Nothing under /etc is read or written. HOME is a scratch folder
# with no synced scripts, and no ticket-auto-pipeline checkout is beside the
# link, so no later `source` finds a whole worker-zone.sh either.
_wz_fallback_probe() { # <old|none>: prints one line per case
  local d rc=0
  d=$(mktemp -d)
  mkdir "$d/lib" "$d/home"
  ln -s "$LIB_DIR/fleet-dispatch.sh" "$d/lib/"
  if [ "$1" = old ]; then
    printf '%s\n' 'wz_view() { _WZ_PATH="old:$1"; }' >"$d/lib/worker-zone.sh"
  fi
  cat >"$d/probe.sh" <<'PROBE'
dep="$1/deployment.json"
function [ {
  if builtin [ "${2:-}" = /etc/fleet-controller/deployment.json ]; then
    builtin [ "$1" "$dep" ]
  else
    builtin [ "$@"
  fi
}
source "$1/lib/$2" >/dev/null 2>&1
set +e
if declare -f _wz_deployment >/dev/null 2>&1; then echo "loaded=real"; else echo "loaded=stand-in"; fi
one() {
  local rc=0
  _WZ_PATH=unset
  wz_view /some/X 2>"$1/err" || rc=$?
  echo "$2: rc=$rc path=$_WZ_PATH err=$(cat "$1/err")"
}
one "$1" absent
wz_view_scan /some; echo "scan: rc=$?"
: >"$dep"
one "$1" file
wz_view_scan /some; echo "scan: rc=$?"
rm -f "$dep"
ln -s /nonexistent/deployment.json "$dep"
one "$1" link
PROBE
  env -u CLAUDE_SKILLS_LIB -u FLEET_SCRIPT_ROOT HOME="$d/home" TICKET_LIB_SYNC_CHECK=off \
    bash "$d/probe.sh" "$d" fleet-dispatch.sh 2>&1 || rc=$?
  echo "probe rc=$rc"
  rm -rf "$d"
}

_wz_fallback_expect() {
  cat <<'WANT'
loaded=stand-in
absent: rc=0 path=/some/X err=
scan: rc=0
file: rc=1 path=/dev/null/refused err=worker-zone.sh is missing or too old in a two-user deployment; refused: /some/X
scan: rc=0
link: rc=1 path=/dev/null/refused err=worker-zone.sh is missing or too old in a two-user deployment; refused: /some/X
probe rc=0
WANT
}

test_wz_fallback_refuses_only_with_a_deployment_file() {
  local got
  got=$(_wz_fallback_probe none)
  [ "$got" = "$(_wz_fallback_expect)" ] || {
    echo "no worker-zone.sh: $got" >&2
    return 1
  }
}

test_wz_fallback_replaces_an_older_worker_zone() {
  local got
  got=$(_wz_fallback_probe old)
  [ "$got" = "$(_wz_fallback_expect)" ] || {
    echo "older worker-zone.sh: $got" >&2
    return 1
  }
}
_run "wz_fallback_refuses_only_with_a_deployment_file" test_wz_fallback_refuses_only_with_a_deployment_file
_run "wz_fallback_replaces_an_older_worker_zone" test_wz_fallback_replaces_an_older_worker_zone

echo ""
echo "=== Results ==="
echo "PASS: $PASS | FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
