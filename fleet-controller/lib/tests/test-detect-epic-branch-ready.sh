#!/usr/bin/env bash
# test-detect-epic-branch-ready.sh — tests for the D-12 epic-branch-readiness
# detector's actuation wiring (epic_branch_open_pr) and its use of the
# canonical epic_branch_children_done helper.
#
# tracker-planner-and-fallback-cutover (3.4/3.11): both the readiness check
# (epic_branch_children_done) and the detector's own population/state reads
# are manifest-only now — no live get_epics_by_label/get_parent_with_children
# fallback exists anywhere in this call path any more. Every fixture here
# seeds a real epic manifest (write_epic_manifest/set_epic_stage) plus each
# child's own pipeline-log terminal state (ticket_pipeline_terminal_done),
# instead of mocking a live Linear response.
#
# Usage: bash test-detect-epic-branch-ready.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TAP_LIB_DIR="$(cd "$LIB_DIR/../../ticket-auto-pipeline/lib" && pwd)"

# The actuation tests below never send the epic walkthrough message, whatever
# the caller's environment holds. The walkthrough tests unset this again and
# replace fleet_slack_post with a stub.
export FLEET_EPIC_WALKTHROUGH_NOTIFY=false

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

# ── Stubs (CI-safe, before sourcing the library) ───────────────────────────────

if ! declare -f get_issue >/dev/null 2>&1; then
  get_issue() { echo '{"identifier":"STUB","description":""}'; }
fi

source "$TAP_LIB_DIR/planned-ticket-check.sh" 2>/dev/null || true
source "$TAP_LIB_DIR/branch-directive-check.sh" 2>/dev/null || true
source "$TAP_LIB_DIR/manifest-write.sh" 2>/dev/null || true
source "$TAP_LIB_DIR/epic-branch.sh" 2>/dev/null || true
source "$LIB_DIR/fleet-detect.sh" 2>/dev/null || true

# ── Fixtures ────────────────────────────────────────────────────────────────────

# Seeds an epic manifest for the detector: EPIC_ID, BRANCH (empty string —
# not omitted — means "no directive"), CHILDREN_JSON (array of ticket ids),
# and an optional STAGE (Backlog/Review/UAT/Done; empty leaves it unset,
# which the never-regress short-circuit treats as active).
_seed_epic() {
  local repos_root="$1" epic_id="$2" branch="$3" children_json="$4" stage="${5:-}"
  REPOS_ROOT="$repos_root" write_epic_manifest "$epic_id" "$branch" "per-ticket" "manual" "$children_json" >/dev/null
  # fleet_local_epics (the detector's own population source) filters to
  # dispatch == true — write_epic_manifest alone leaves it false.
  REPOS_ROOT="$repos_root" stamp_epic_dispatch "$epic_id" >/dev/null
  [ -n "$stage" ] && REPOS_ROOT="$repos_root" set_epic_stage "$epic_id" "$stage" >/dev/null
  return 0
}

# Marks $tid's pipeline log as terminally done (ticket_pipeline_terminal_done).
_seed_child_done() {
  local ws="$1" tid="$2"
  mkdir -p "$ws"
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >>"${ws}/${tid}-pipeline.log"
}

# $tid has a pipeline log, but it is not yet terminal — still in progress.
_seed_child_in_progress() {
  local ws="$1" tid="$2"
  mkdir -p "$ws"
  echo "2026-01-01T00:00:00Z|IMPLEMENT|implement|start|" >>"${ws}/${tid}-pipeline.log"
}

# Fixture REPOS_ROOT: two git repos (tracked set) + one non-git dir.
_make_repos_root() {
  local root="$1"
  mkdir -p "$root/repo-a" "$root/repo-b" "$root/not-a-repo"
  git -C "$root/repo-a" init -q -b main 2>/dev/null || git -C "$root/repo-a" init -q
  git -C "$root/repo-b" init -q -b main 2>/dev/null || git -C "$root/repo-b" init -q
}

# Record epic_branch_open_pr invocations into _OPEN_PR_CALLS (global).
_mock_open_pr_recorder() {
  _OPEN_PR_CALLS="$1"
  epic_branch_open_pr() {
    echo "$2" >>"$_OPEN_PR_CALLS"
    EPIC_BRANCH_PR_STATE="open"
    return 0
  }
}

# Recorder that returns success WITHOUT any PR existing — the shape the real
# helper takes when the repo has no epic commits, or nothing was opened. Exit 0
# here must NOT be read as evidence that a PR is open.
_mock_open_pr_no_pr() {
  _OPEN_PR_CALLS="$1"
  epic_branch_open_pr() {
    echo "$2" >>"$_OPEN_PR_CALLS"
    EPIC_BRANCH_PR_STATE="none"
    return 0
  }
}

# Like _mock_open_pr_recorder, but also writes prose to stdout — this is what
# the real epic_branch_open_pr does (progress lines, the created PR URL). The
# detector's own stdout is captured by command substitution, so any leak here
# corrupts its JSON result.
_mock_open_pr_noisy() {
  _OPEN_PR_CALLS="$1"
  epic_branch_open_pr() {
    echo "$2" >>"$_OPEN_PR_CALLS"
    echo "epic-branch: opening integration PR for $1 in $2"
    echo "https://github.com/example/repo/pull/42"
    EPIC_BRANCH_PR_STATE="open"
    return 0
  }
}

# Run the detector in a clean subshell with the given env, capture stdout.
# Ordering matters: the real epic-branch.sh is sourced BEFORE the open_pr
# recorder mock is installed, so the detector's lazy `! declare -f
# epic_branch_children_done` source is skipped and the mock survives. Manifest
# state (epic + pipeline logs) is seeded by the caller in the parent shell
# before this runs — nothing here mocks a live Linear read any more.
_run_detector() {
  local ws="$1" repos_root="$2" auto_pr="$3" calls_file="$4"
  bash -c "
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    $(declare -f _mock_open_pr_recorder)
    _mock_open_pr_recorder '$calls_file'
    REPOS_ROOT='$repos_root'
    FLEET_EPIC_AUTO_PR='$auto_pr'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-detect.sh'
    _fleet_scan_epic_branch_ready '$ws' 2>/dev/null
  " 2>/dev/null || true
}

# Run the detector with a recording stub for the state-advancement helper, so
# tests can assert how many times (and whether) the epic was advanced.
_run_detector_recording_advance() {
  local ws="$1" repos_root="$2" calls_file="$3" advance_file="$4" mock_fn="${5:-_mock_open_pr_recorder}"
  bash -c "
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    $(declare -f _mock_open_pr_recorder _mock_open_pr_no_pr)
    $mock_fn '$calls_file'
    REPOS_ROOT='$repos_root'
    FLEET_EPIC_AUTO_PR='true'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-detect.sh'
    _fleet_advance_epic_state() { echo \"\$1\" >> '$advance_file'; return 0; }
    _fleet_scan_epic_branch_ready '$ws' 2>/dev/null
  " 2>/dev/null || true
}

# ── Tests ───────────────────────────────────────────────────────────────────────

test_opens_pr_once_per_tracked_repo_when_ready() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  local out
  out=$(_run_detector "$ws" "$repos_root" "true" "$calls_file")

  # Finding reported at severity 1
  [ "$(echo "$out" | jq -r '.severity')" = "1" ] || {
    echo "expected severity 1, got: $out" >&2
    return 1
  }
  # open_pr called once per tracked git repo, never for the non-git dir
  local a_count b_count n_count
  a_count=$(grep -c "repo-a" "$calls_file" 2>/dev/null || true)
  b_count=$(grep -c "repo-b" "$calls_file" 2>/dev/null || true)
  n_count=$(grep -c "not-a-repo" "$calls_file" 2>/dev/null || true)
  [ "$a_count" = "1" ] && [ "$b_count" = "1" ] && [ "$n_count" = "0" ] || {
    echo "expected one call per tracked repo (a=1,b=1,n=0), got a=$a_count b=$b_count n=$n_count; calls: $(cat "$calls_file" 2>/dev/null)" >&2
    return 1
  }
  return 0
}

test_no_pr_when_not_ready() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  _seed_child_in_progress "$ws" "CRE-2"

  local out
  out=$(_run_detector "$ws" "$repos_root" "true" "$calls_file")

  [ "$(echo "$out" | jq -r '.severity')" = "0" ] || {
    echo "expected severity 0 when not ready, got: $out" >&2
    return 1
  }
  [ ! -s "$calls_file" ] || {
    echo "open_pr called despite not ready: $(cat "$calls_file")" >&2
    return 1
  }
  return 0
}

# An older pipeline lib has no control-git.sh: no repository is found, so no
# integration PR is opened. That must be one clear stderr line per run, for
# any number of ready epics, never silence.
test_missing_control_git_says_so_once_per_run() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1"]'
  _seed_epic "$repos_root" "INIT-43" "epic/other-branch" '["CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  local err
  err=$(bash -c "
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    $(declare -f _mock_open_pr_recorder)
    _mock_open_pr_recorder '$calls_file'
    REPOS_ROOT='$repos_root'
    FLEET_EPIC_AUTO_PR='true'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-detect.sh' 2>/dev/null
    source '$LIB_DIR/fleet-dispatch.sh' 2>/dev/null
    # What fleet-dispatch.sh leaves behind when it found no control-git.sh.
    _FLEET_CONTROL_GIT_MISSING=1
    control_git() { return 127; }
    _fleet_scan_epic_branch_ready '$ws' 2>&1 >/dev/null
  " || true)

  [ "$(grep -c 'CONTROL_GIT_UNAVAILABLE' <<<"$err")" = "1" ] || {
    echo "expected one CONTROL_GIT_UNAVAILABLE line for two ready epics, got: $err" >&2
    return 1
  }
  [ ! -s "$calls_file" ] || {
    echo "open_pr was called with no repository read: $(cat "$calls_file")" >&2
    return 1
  }
  rm -rf "$ws"
}

test_no_pr_when_auto_pr_disabled_but_finding_reported() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  # FLEET_EPIC_AUTO_PR left unset (default false).
  local out
  out=$(bash -c "
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    $(declare -f _mock_open_pr_recorder)
    _mock_open_pr_recorder '$calls_file'
    REPOS_ROOT='$repos_root'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-detect.sh'
    _fleet_scan_epic_branch_ready '$ws' 2>/dev/null
  " 2>/dev/null || true)

  [ "$(echo "$out" | jq -r '.severity')" = "1" ] || {
    echo "expected severity 1 (finding reported) with auto-pr off, got: $out" >&2
    return 1
  }
  [ ! -s "$calls_file" ] || {
    echo "open_pr called despite FLEET_EPIC_AUTO_PR disabled: $(cat "$calls_file")" >&2
    return 1
  }
  return 0
}

test_repeated_cycles_are_noops_via_helper_idempotency() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  _run_detector "$ws" "$repos_root" "true" "$calls_file" >/dev/null
  _run_detector "$ws" "$repos_root" "true" "$calls_file" >/dev/null

  # The detector delegates idempotency to epic_branch_open_pr (existing-PR
  # check, unit-tested in test-epic-branch.sh). At the detector level the
  # second cycle must produce identical per-repo call coverage — the recorder
  # mock counts every call, so two cycles yield two calls per repo and no
  # detector-level explosion or drift.
  local a_count b_count
  a_count=$(grep -c "repo-a" "$calls_file" 2>/dev/null || true)
  b_count=$(grep -c "repo-b" "$calls_file" 2>/dev/null || true)
  [ "$a_count" = "2" ] && [ "$b_count" = "2" ] || {
    echo "expected 2 calls per repo across 2 cycles, got a=$a_count b=$b_count" >&2
    return 1
  }
  return 0
}

test_never_merges_regardless_of_config() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  local gh_log="${ws}/gh.log"
  rm -f "$calls_file" "$gh_log"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  # Wrap gh so any merge invocation is recorded — none may ever occur from
  # the detector, regardless of FLEET_EPIC_AUTO_PR.
  bash -c "
    gh() { echo \"gh \$*\" >> '$gh_log'; return 0; }
    export -f gh
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    $(declare -f _mock_open_pr_recorder)
    _mock_open_pr_recorder '$calls_file'
    REPOS_ROOT='$repos_root'
    FLEET_EPIC_AUTO_PR=true
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-detect.sh'
    _fleet_scan_epic_branch_ready '$ws' >/dev/null 2>&1
  " >/dev/null 2>&1 || true

  ! grep -q "merge" "$gh_log" 2>/dev/null || {
    echo "gh merge invoked from detector: $(cat "$gh_log")" >&2
    return 1
  }
  return 0
}

test_readiness_matches_children_done_helper() {
  local repos_root
  repos_root=$(mktemp -d)
  local ws_ready ws_notready
  ws_ready=$(mktemp -d)
  ws_notready=$(mktemp -d)

  # Same manifest shape fed to both the helper and the detector — the
  # detector's severity must agree with the helper's exit code in both
  # ready and not-ready cases.
  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws_ready" "CRE-1"
  _seed_child_done "$ws_ready" "CRE-2"
  _seed_child_done "$ws_notready" "CRE-1"
  _seed_child_in_progress "$ws_notready" "CRE-2"

  local helper_ready=0 helper_notready=0
  REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$ws_ready" epic_branch_children_done "INIT-42" 2>/dev/null || helper_ready=$?
  REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$ws_notready" epic_branch_children_done "INIT-42" 2>/dev/null || helper_notready=$?

  local ready_out notready_out
  ready_out=$(bash -c "
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    REPOS_ROOT='$repos_root'
    FLEET_PIPELINE_LOG_DIR='$ws_ready'
    source '$LIB_DIR/fleet-detect.sh'
    _fleet_scan_epic_branch_ready '$ws_ready' 2>/dev/null
  " 2>/dev/null || true)

  notready_out=$(bash -c "
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    REPOS_ROOT='$repos_root'
    FLEET_PIPELINE_LOG_DIR='$ws_notready'
    source '$LIB_DIR/fleet-detect.sh'
    _fleet_scan_epic_branch_ready '$ws_notready' 2>/dev/null
  " 2>/dev/null || true)

  [ "$helper_ready" = "0" ] || {
    echo "helper should report ready for all-done fixture (rc=$helper_ready)" >&2
    return 1
  }
  [ "$helper_notready" != "0" ] || {
    echo "helper should report not-ready for in-progress fixture" >&2
    return 1
  }
  [ "$(echo "$ready_out" | jq -r '.severity')" = "1" ] || {
    echo "detector should report ready (sev 1) for all-done fixture: $ready_out" >&2
    return 1
  }
  [ "$(echo "$notready_out" | jq -r '.severity')" = "0" ] || {
    echo "detector should report not-ready (sev 0) for in-progress fixture: $notready_out" >&2
    return 1
  }
  return 0
}

# A child listed on the epic manifest with no pipeline log at all (never
# dispatched/started) must block readiness the same as an in-progress one —
# the manifest-only helper has no "excluded from consideration" concept any
# more (the retired live path's "non-planned children don't count" filter
# no longer exists: epic_branch_children_done iterates every manifest child
# unconditionally). This is the manifest-era replacement for the old
# non-planned-child test, which asserted a filter that is gone.
test_unstarted_child_blocks_ready() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  # CRE-2 has no pipeline log at all.

  local out
  out=$(_run_detector "$ws" "$repos_root" "true" "$calls_file")

  [ "$(echo "$out" | jq -r '.severity')" = "0" ] || {
    echo "expected severity 0 (unstarted child blocks readiness), got: $out" >&2
    return 1
  }
  [ ! -s "$calls_file" ] || {
    echo "open_pr called despite an unstarted child: $(cat "$calls_file")" >&2
    return 1
  }
  return 0
}

test_no_directive_never_reaches_actuation() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  # Empty branch field — the manifest-only "no directive" case.
  _seed_epic "$repos_root" "INIT-42" "" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  local out
  out=$(_run_detector "$ws" "$repos_root" "true" "$calls_file")

  [ "$(echo "$out" | jq -r '.severity')" = "0" ] || {
    echo "expected severity 0 without directive, got: $out" >&2
    return 1
  }
  [ ! -s "$calls_file" ] || {
    echo "open_pr called without directive: $(cat "$calls_file")" >&2
    return 1
  }
  return 0
}

test_actuation_stdout_does_not_contaminate_result() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  rm -f "$calls_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]'
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  local out
  out=$(bash -c "
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    $(declare -f _mock_open_pr_noisy)
    _mock_open_pr_noisy '$calls_file'
    REPOS_ROOT='$repos_root'
    FLEET_EPIC_AUTO_PR='true'
    FLEET_PIPELINE_LOG_DIR='$ws'
    source '$LIB_DIR/fleet-detect.sh'
    _fleet_scan_epic_branch_ready '$ws' 2>/dev/null
  " 2>/dev/null || true)

  # Guard against a vacuous assertion: the PR path must actually have run,
  # otherwise there was no output to contaminate with.
  [ -s "$calls_file" ] || {
    echo "open_pr never invoked — purity assertion would be vacuous" >&2
    return 1
  }

  echo "$out" | jq -e . >/dev/null 2>&1 || {
    echo "detector stdout is not parseable JSON: $out" >&2
    return 1
  }
  [ "$(echo "$out" | jq -r '.severity')" = "1" ] || {
    echo "expected severity 1, got: $out" >&2
    return 1
  }
  if echo "$out" | command grep -q "pull/42"; then
    echo "actuation stdout leaked into detector result: $out" >&2
    return 1
  fi
  return 0
}

test_epic_already_advanced_is_skipped_before_repo_work() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  local advance_file="${ws}/advance.log"
  rm -f "$calls_file" "$advance_file"

  # Epic already at Review — an operator (or an earlier cycle) advanced it.
  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]' "Review"
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  local out
  out=$(_run_detector_recording_advance "$ws" "$repos_root" "$calls_file" "$advance_file")

  # Skipped before ANY per-repository work.
  [ ! -s "$calls_file" ] || {
    echo "  per-repo work performed for an already-advanced epic: $(cat "$calls_file")" >&2
    return 1
  }
  [ ! -s "$advance_file" ] || {
    echo "  epic state advanced again — this is the regression loop: $(cat "$advance_file")" >&2
    return 1
  }
  [ "$(echo "$out" | jq -r '.severity')" = "0" ] || {
    echo "  expected severity 0 for a skipped epic, got: $out" >&2
    return 1
  }
  return 0
}

test_completed_epic_is_not_rescanned() {
  # The dispatch-eligibility flag is never removed, so without the guard a
  # Done epic is rescanned — repo loop included — on every cycle forever.
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  local advance_file="${ws}/advance.log"
  rm -f "$calls_file" "$advance_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]' "Done"
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"

  _run_detector_recording_advance "$ws" "$repos_root" "$calls_file" "$advance_file" >/dev/null

  [ ! -s "$calls_file" ] || {
    echo "  completed epic was rescanned: $(cat "$calls_file")" >&2
    return 1
  }
  return 0
}

test_epic_not_regressed_across_repeated_cycles() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  local advance_file="${ws}/advance.log"
  rm -f "$calls_file" "$advance_file"

  # Cycle 1: epic still in Backlog — advancement expected exactly once.
  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]' "Backlog"
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"
  _run_detector_recording_advance "$ws" "$repos_root" "$calls_file" "$advance_file" >/dev/null

  local first_count
  first_count=$(grep -c "INIT-42" "$advance_file" 2>/dev/null || true)
  [ "$first_count" = "1" ] || {
    echo "  expected exactly 1 advancement on the first cycle, got $first_count" >&2
    return 1
  }

  # Cycles 2 and 3: the epic is now at Review (what a real advance would set)
  # — no further advancement, ever.
  REPOS_ROOT="$repos_root" set_epic_stage "INIT-42" "Review" >/dev/null
  _run_detector_recording_advance "$ws" "$repos_root" "$calls_file" "$advance_file" >/dev/null
  _run_detector_recording_advance "$ws" "$repos_root" "$calls_file" "$advance_file" >/dev/null

  local total
  total=$(grep -c "INIT-42" "$advance_file" 2>/dev/null || true)
  [ "$total" = "1" ] || {
    echo "  epic advanced $total times across 3 cycles — expected 1" >&2
    return 1
  }
  return 0
}

# two-user-split P3b: an epic whose stage control was refused may be past
# integration already, so it is left alone. The same exit code with no
# two-user deployment (a malformed file) goes on as before.
_mock_refused_stage() { # runs in the detector's shell, after the libraries
  _mock_open_pr_recorder "$1"
  eval "real_$(declare -f get_epic_manifest_field)"
  get_epic_manifest_field() {
    [ "$2" != stage ] || return 2
    real_get_epic_manifest_field "$@"
  }
  manifest_refused() { return "$refused"; }
  # Sourced again by fleet-detect.sh: keep these two.
  readonly -f get_epic_manifest_field manifest_refused
}
test_no_advance_when_the_epic_stage_is_refused() {
  local refused count
  for refused in 0 1; do
    local ws repos_root
    ws=$(mktemp -d)
    repos_root="${ws}/repos"
    _make_repos_root "$repos_root"
    _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1"]' "Backlog"
    _seed_child_done "$ws" "CRE-1"
    (
      export refused
      export -f _mock_refused_stage
      _run_detector_recording_advance "$ws" "$repos_root" "$ws/calls" "$ws/advance" _mock_refused_stage >/dev/null
    )
    count=$(grep -c "INIT-42" "$ws/advance" 2>/dev/null || true)
    [ "${count:-0}" = "$refused" ] || {
      echo "  refused=$refused: advanced ${count:-0} times" >&2
      return 1
    }
  done
}

test_advance_once_per_epic_not_per_repo() {
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  local advance_file="${ws}/advance.log"
  rm -f "$calls_file" "$advance_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]' "Backlog"
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"
  _run_detector_recording_advance "$ws" "$repos_root" "$calls_file" "$advance_file" >/dev/null

  # Two tracked repos were visited...
  local repo_calls
  repo_calls=$(grep -c "repo-" "$calls_file" 2>/dev/null || true)
  [ "$repo_calls" = "2" ] || {
    echo "  expected 2 per-repo calls, got $repo_calls" >&2
    return 1
  }
  # ...but the epic advanced exactly once.
  local advances
  advances=$(grep -c "INIT-42" "$advance_file" 2>/dev/null || true)
  [ "$advances" = "1" ] || {
    echo "  expected 1 advancement across 2 repos, got $advances" >&2
    return 1
  }
  return 0
}

test_no_advance_when_no_pr_observed() {
  # The PR helper returns success while opening nothing. Loop completion must
  # not be mistaken for evidence that an integration PR exists.
  local ws
  ws=$(mktemp -d)
  local repos_root="${ws}/repos"
  _make_repos_root "$repos_root"
  local calls_file="${ws}/calls.log"
  local advance_file="${ws}/advance.log"
  rm -f "$calls_file" "$advance_file"

  _seed_epic "$repos_root" "INIT-42" "epic/test-branch" '["CRE-1","CRE-2"]' "Backlog"
  _seed_child_done "$ws" "CRE-1"
  _seed_child_done "$ws" "CRE-2"
  _run_detector_recording_advance "$ws" "$repos_root" "$calls_file" "$advance_file" "_mock_open_pr_no_pr" >/dev/null

  # The loop ran over both repos and returned success...
  [ -s "$calls_file" ] || {
    echo "  PR routine never invoked — assertion would be vacuous" >&2
    return 1
  }
  # ...and the epic was NOT advanced.
  [ ! -s "$advance_file" ] || {
    echo "  epic advanced with zero PRs open: $(cat "$advance_file")" >&2
    return 1
  }
  return 0
}

# ── Epic walkthrough message (epic-walkthrough) ─────────────────────────────────
# _fleet_epic_walkthrough_check runs inside the scan. Slack is never reached:
# fleet_slack_post is replaced by a stub that appends the message text to a
# file, one line per post.

_WALK_MSG_FMT='Every ticket of %s is Done. To watch the epic as one film, run from the tickets root: `bash ~/.claude/skills/lib/record-stitch.sh video --epic %s`. It builds the video when usable frames exist.'

# A workspace with a tickets root (the scan's cwd) and a REPOS_ROOT.
_walk_ws() {
  local ws
  ws=$(mktemp -d)
  mkdir -p "$ws/tickets" "$ws/repos"
  echo "$ws"
}

# Gives $tid a ticket dir with a recordings manifest. CONTENT empty = an
# empty file.
_seed_recordings() {
  local ws="$1" tid="$2" content="${3-{\"status\":\"ok\"\}}"
  local dir="$ws/tickets/${tid}--made-up-slug/artifacts/recordings"
  mkdir -p "$dir"
  if [ -n "$content" ]; then
    printf '%s\n' "$content" >"$dir/manifest.jsonl"
  else
    : >"$dir/manifest.jsonl"
  fi
}

# Runs one scan in a new process (a restart, as far as the mark goes) and
# prints the scan's stdout. FLAG empty = FLEET_EPIC_WALKTHROUGH_NOTIFY unset.
_run_walk_scan() {
  local ws="$1" posts="$2" flag="${3:-}"
  bash -c "
    cd '$ws/tickets' || exit 1
    unset FLEET_STATE_DIR SLACK_BOT_TOKEN SLACK_CHANNEL FLEET_EPIC_WALKTHROUGH_NOTIFY
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    REPOS_ROOT='$ws/repos'
    FLEET_EPIC_AUTO_PR='false'
    FLEET_PIPELINE_LOG_DIR='$ws'
    [ -z '$flag' ] || FLEET_EPIC_WALKTHROUGH_NOTIFY='$flag'
    source '$LIB_DIR/fleet-detect.sh'
    source '$LIB_DIR/fleet-notify.sh'
    fleet_slack_post() { printf '%s\n' \"\$3\" >>'$posts'; return 0; }
    _fleet_scan_epic_branch_ready '$ws' 2>/dev/null
  " 2>/dev/null || true
}

_walk_posts() {
  local n=0
  [ -f "$1" ] && n=$(wc -l <"$1" | tr -d ' ')
  echo "$n"
}

# Epic TST-900 with children TST-901 and TST-902, both Done, both recorded.
_walk_ready_fixture() {
  local ws="$1" branch="${2-epic/tst-900}" stage="${3:-}"
  _seed_epic "$ws/repos" "TST-900" "$branch" '["TST-901","TST-902"]' "$stage"
  _seed_child_done "$ws" "TST-901"
  _seed_child_done "$ws" "TST-902"
  _seed_recordings "$ws" "TST-901"
  _seed_recordings "$ws" "TST-902"
}

test_walk_posts_once_with_exact_text() {
  local ws posts expected
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _walk_ready_fixture "$ws"
  _run_walk_scan "$ws" "$posts" >/dev/null
  # shellcheck disable=SC2059
  expected=$(printf "$_WALK_MSG_FMT" "TST-900" "TST-900")
  [ "$(_walk_posts "$posts")" = "1" ] || {
    echo "  expected 1 post, got $(_walk_posts "$posts")" >&2
    return 1
  }
  [ "$(cat "$posts")" = "$expected" ] || {
    echo "  message text differs: $(cat "$posts")" >&2
    return 1
  }
  [ -s "$ws/TST-900-walkthrough-notify.json" ] || return 1
  jq -e '.children == 2 and (.claimed_at | length > 0)' "$ws/TST-900-walkthrough-notify.json" >/dev/null || return 1
  # A later scan posts nothing.
  _run_walk_scan "$ws" "$posts" >/dev/null
  _run_walk_scan "$ws" "$posts" >/dev/null
  [ "$(_walk_posts "$posts")" = "1" ]
}

test_walk_no_recordings_no_post_no_mark() {
  local ws posts
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _seed_epic "$ws/repos" "TST-900" "epic/tst-900" '["TST-901","TST-902"]'
  _seed_child_done "$ws" "TST-901"
  _seed_child_done "$ws" "TST-902"
  mkdir -p "$ws/tickets/TST-901--made-up-slug"
  _run_walk_scan "$ws" "$posts" >/dev/null
  [ "$(_walk_posts "$posts")" = "0" ] && [ ! -e "$ws/TST-900-walkthrough-notify.json" ]
}

test_walk_empty_recordings_manifest_no_post() {
  local ws posts
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _seed_epic "$ws/repos" "TST-900" "epic/tst-900" '["TST-901","TST-902"]'
  _seed_child_done "$ws" "TST-901"
  _seed_child_done "$ws" "TST-902"
  _seed_recordings "$ws" "TST-901" ""
  _run_walk_scan "$ws" "$posts" >/dev/null
  [ "$(_walk_posts "$posts")" = "0" ] && [ ! -e "$ws/TST-900-walkthrough-notify.json" ]
}

test_walk_one_child_not_done_no_post() {
  local ws posts
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _seed_epic "$ws/repos" "TST-900" "epic/tst-900" '["TST-901","TST-902","TST-903"]'
  _seed_child_done "$ws" "TST-901"
  _seed_child_done "$ws" "TST-902"
  _seed_child_in_progress "$ws" "TST-903"
  _seed_recordings "$ws" "TST-901"
  _seed_recordings "$ws" "TST-902"
  _run_walk_scan "$ws" "$posts" >/dev/null
  [ "$(_walk_posts "$posts")" = "0" ] && [ ! -e "$ws/TST-900-walkthrough-notify.json" ]
}

test_walk_epic_without_branch_posts() {
  local ws posts out
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _walk_ready_fixture "$ws" ""
  out=$(_run_walk_scan "$ws" "$posts")
  # No directive: the scan itself still reports nothing ready.
  [ "$out" = '{"severity":0,"findings":""}' ] || {
    echo "  scan result: $out" >&2
    return 1
  }
  [ "$(_walk_posts "$posts")" = "1" ]
}

test_walk_epic_at_review_posts() {
  local ws posts
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _walk_ready_fixture "$ws" "epic/tst-900" "Review"
  _run_walk_scan "$ws" "$posts" >/dev/null
  [ "$(_walk_posts "$posts")" = "1" ]
}

test_walk_epic_at_done_no_post() {
  local ws posts
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _walk_ready_fixture "$ws" "epic/tst-900" "Done"
  _run_walk_scan "$ws" "$posts" >/dev/null
  [ "$(_walk_posts "$posts")" = "0" ] && [ ! -e "$ws/TST-900-walkthrough-notify.json" ]
}

# The mark is a file in the state dir, so a new process (a fleet restart, or
# another scanner) that finds it posts nothing.
test_walk_mark_present_after_restart_no_post() {
  local ws posts
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _walk_ready_fixture "$ws"
  printf '{"claimed_at": "2026-01-01T00:00:00Z", "children": 2}\n' >"$ws/TST-900-walkthrough-notify.json"
  _run_walk_scan "$ws" "$posts" >/dev/null
  [ "$(_walk_posts "$posts")" = "0" ]
}

test_walk_two_scans_at_once_post_once() {
  local ws posts i
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _walk_ready_fixture "$ws"
  for i in 1 2; do
    _run_walk_scan "$ws" "$posts" >/dev/null &
  done
  wait
  [ "$(_walk_posts "$posts")" = "1" ] || {
    echo "  expected 1 post from two concurrent scans, got $(_walk_posts "$posts")" >&2
    return 1
  }
}

test_walk_flag_off_no_post_no_mark() {
  local ws posts
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _walk_ready_fixture "$ws"
  _run_walk_scan "$ws" "$posts" "false" >/dev/null
  [ "$(_walk_posts "$posts")" = "0" ] && [ ! -e "$ws/TST-900-walkthrough-notify.json" ]
}

# The check prints nothing on stdout: the scan's JSON is the same with the
# flag off, with the check posting, and on a later scan that finds the mark.
test_walk_scan_result_unchanged() {
  local ws posts off on again
  ws=$(_walk_ws)
  posts="$ws/posts.log"
  _walk_ready_fixture "$ws"
  off=$(_run_walk_scan "$ws" "$posts" "false")
  [ "$(_walk_posts "$posts")" = "0" ] || return 1
  on=$(_run_walk_scan "$ws" "$posts")
  [ "$(_walk_posts "$posts")" = "1" ] || return 1
  again=$(_run_walk_scan "$ws" "$posts")
  [ "$off" = '{"severity":1,"findings":"1 epic(s) ready for integration PR: TST-900"}' ] || {
    echo "  scan result with flag off: $off" >&2
    return 1
  }
  [ "$on" = "$off" ] && [ "$again" = "$off" ]
}

# ── Epic cleanup sweep (epic-cleanup-sweep) ─────────────────────────────────────
# _fleet_epic_cleanup_sweep_check runs inside the scan, right after the
# walkthrough check. The sweep script and create.sh are stubs, Slack is a
# stub, and nothing reaches a network. The stub sweep does not attach a
# ticket, so the epic stays ready and the tests can see the hold by itself.

# Writes the stub sweep and the stub create.sh into the workspace. The stub
# sweep appends one line per call to sweep-calls.log and acts by the word in
# sweep-mode:
#   done | none | created | failed-final   write that state, print the lines
#   slow-done   sleep, then `done` (for the two-scans-at-once case)
#   fail-seq    one more failed attempt: `failed` with next_try_at 300 s
#               later, `failed-final` on the third
#   broken      exit 1, nothing printed, nothing written
#   noisy-done  `done`, with extra text on stdout
_sweep_stubs() {
  local ws="$1"
  cat >"$ws/stub-sweep.sh" <<'STUB'
#!/usr/bin/env bash
here="$(cd "$(dirname "$0")" && pwd)"
epic="$1"
state_file=""
while [ $# -gt 0 ]; do
  if [ "$1" = "--state-file" ]; then
    state_file="$2"
  fi
  shift
done
echo "$epic create=${EPIC_CLEANUP_SWEEP_CREATE_SH:-}" >>"$here/sweep-calls.log"
mode=$(cat "$here/sweep-mode" 2>/dev/null || echo done)
now="${EPIC_CLEANUP_SWEEP_NOW:-1000}"
write() {
  jq -n --arg s "$1" --arg t "$2" --argjson a "$3" --argjson n "$4" --arg e "$5" \
    '{state: $s, tid: $t, attempts: $a, next_try_at: $n, last_error: $e, at: "2026-01-01T00:00:00Z"}' \
    >"$state_file.tmp" && mv -f "$state_file.tmp" "$state_file"
}
case "$mode" in
broken) exit 1 ;;
none)
  write none "" 0 0 ""
  printf 'SWEEP=none\nTID=\n'
  ;;
created)
  write created "TST-950" 0 0 ""
  printf 'SWEEP=created\nTID=TST-950\n'
  ;;
failed-final)
  write failed-final "" 1 0 "create.sh exit 2: body <!here> not | ready"
  printf 'SWEEP=failed-final\nTID=\n'
  ;;
fail-seq)
  attempts=$(jq -r '.attempts // 0' "$state_file" 2>/dev/null || echo 0)
  attempts=$((attempts + 1))
  if [ "$attempts" -ge 3 ]; then
    write failed-final "" "$attempts" 0 "create.sh exit 4: tracker down"
    printf 'SWEEP=failed-final\nTID=\n'
  else
    write failed "" "$attempts" "$((now + 300))" "create.sh exit 4: tracker down"
    printf 'SWEEP=failed\nTID=\n'
  fi
  ;;
slow-done)
  sleep 2
  write done "TST-950" 0 0 ""
  printf 'SWEEP=created\nTID=TST-950\n'
  ;;
noisy-done)
  write done "TST-950" 0 0 ""
  printf 'some text\n{"id":"TST-950"}\nSWEEP=created\nTID=TST-950\n'
  ;;
*)
  write done "TST-950" 0 0 ""
  printf 'SWEEP=created\nTID=TST-950\n'
  ;;
esac
exit 0
STUB
  printf '#!/usr/bin/env bash\nexit 0\n' >"$ws/stub-create.sh"
}

# _run_sweep_scan <ws> [flag] [fleetd] [auto_pr] [key] [now]
# One scan in a new process; prints the scan's stdout. Defaults: flag true,
# FLEETD_SCAN=1, FLEET_EPIC_AUTO_PR false, LINEAR_API_KEY set. An argument
# given as "-" leaves that variable unset. Records: pr-calls.log (repos the
# integration PR helper was called for), advance.log (epic state advances),
# posts.log (Slack texts), stderr.log.
_run_sweep_scan() {
  local ws="$1" flag="${2:-true}" fleetd="${3:-1}" auto_pr="${4:-false}" key="${5:-tst-key}" now="${6:-}"
  bash -c "
    cd '$ws/tickets' || exit 1
    unset FLEET_STATE_DIR SLACK_BOT_TOKEN SLACK_CHANNEL FLEET_EPIC_CLEANUP_SWEEP FLEETD_SCAN
    unset LINEAR_API_KEY EPIC_CLEANUP_SWEEP_NOW EPIC_CLEANUP_SWEEP_CREATE_SH
    get_issue() { echo '{\"identifier\":\"STUB\",\"description\":\"\"}'; }
    source '$TAP_LIB_DIR/planned-ticket-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/branch-directive-check.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/manifest-write.sh' 2>/dev/null || true
    source '$TAP_LIB_DIR/epic-branch.sh' 2>/dev/null || true
    $(declare -f _mock_open_pr_recorder)
    _mock_open_pr_recorder '$ws/pr-calls.log'
    export REPOS_ROOT='$ws/repos'
    FLEET_EPIC_AUTO_PR='$auto_pr'
    export FLEET_PIPELINE_LOG_DIR='$ws'
    [ '$flag' = '-' ] || export FLEET_EPIC_CLEANUP_SWEEP='$flag'
    [ '$fleetd' = '-' ] || export FLEETD_SCAN='$fleetd'
    [ '$key' = '-' ] || export LINEAR_API_KEY='$key'
    [ -z '$now' ] || export EPIC_CLEANUP_SWEEP_NOW='$now'
    source '$LIB_DIR/fleet-detect.sh'
    source '$LIB_DIR/fleet-notify.sh'
    fleet_slack_post() { printf '%s\n' \"\$3\" >>'$ws/posts.log'; return 0; }
    _fleet_advance_epic_state() { echo \"\$1\" >>'$ws/advance.log'; return 0; }
    if [ ! -e '$ws/no-stub-sweep' ]; then
      _fleet_epic_cleanup_sweep_script() { echo '$ws/stub-sweep.sh'; }
    fi
    if [ -e '$ws/no-create' ]; then
      _fleet_epic_cleanup_sweep_create_sh() { return 1; }
    else
      _fleet_epic_cleanup_sweep_create_sh() { echo '$ws/stub-create.sh'; }
    fi
    _fleet_scan_epic_branch_ready '$ws' 2>>'$ws/stderr.log'
  " 2>/dev/null || true
}

_lines() {
  local n=0
  [ -f "$1" ] && n=$(wc -l <"$1" | tr -d ' ')
  echo "$n"
}

_sweep_state() {
  jq -r '.state // "unreadable"' "$1/$2-cleanup-sweep.json" 2>/dev/null || echo "missing"
}

# A workspace past its first-enable scan, with epic TST-900 (children
# TST-901 and TST-902, both Done) and the stubs. STAGE and BRANCH as in
# _seed_epic.
_sweep_ws() {
  local ws branch="${1-epic/tst-900}" stage="${2:-}"
  ws=$(_walk_ws)
  _make_repos_root "$ws/repos"
  _sweep_stubs "$ws"
  date -u +%Y-%m-%dT%H:%M:%SZ >"$ws/cleanup-sweep-enabled-at"
  _seed_epic "$ws/repos" "TST-900" "$branch" '["TST-901","TST-902"]' "$stage"
  _seed_child_done "$ws" "TST-901"
  _seed_child_done "$ws" "TST-902"
  echo "$ws"
}

# One review note in TST-901's notes.md, where the real collector finds it.
_seed_review_note() {
  local ws="$1" dir="$1/tickets/TST-901--made-up-slug"
  mkdir -p "$dir"
  {
    printf '# Notes\n\n## Review Notes\n\n'
    printf '<!-- REVIEW-NOTES pr=12 -->\n'
    printf '### PR #12 — 2026-01-01 (fix threshold: major)\n'
    printf '%s\n' '- #2 partial minor — Error text is translated'
    printf '<!-- /REVIEW-NOTES pr=12 -->\n'
  } >"$dir/notes.md"
}

_sweep_untouched() {
  local ws="$1"
  [ "$(_lines "$ws/sweep-calls.log")" = "0" ] &&
    [ ! -e "$ws/TST-900-cleanup-sweep.json" ] &&
    [ ! -e "$ws/TST-900-cleanup-sweep.lock" ]
}

test_sweep_flag_off_does_nothing() {
  local ws
  ws=$(_sweep_ws)
  rm -f "$ws/cleanup-sweep-enabled-at"
  _run_sweep_scan "$ws" "false" >/dev/null
  _run_sweep_scan "$ws" "-" >/dev/null
  _sweep_untouched "$ws" && [ ! -e "$ws/cleanup-sweep-enabled-at" ]
}

test_sweep_without_fleetd_marker_does_nothing() {
  local ws
  ws=$(_sweep_ws)
  rm -f "$ws/cleanup-sweep-enabled-at"
  _run_sweep_scan "$ws" "true" "-" >/dev/null
  _run_sweep_scan "$ws" "true" "0" >/dev/null
  _sweep_untouched "$ws" && [ ! -e "$ws/cleanup-sweep-enabled-at" ]
}

test_sweep_env_missing_one_stderr_line_no_state() {
  local ws
  ws=$(_sweep_ws)
  _run_sweep_scan "$ws" "true" "1" "false" "-" >/dev/null
  _sweep_untouched "$ws" || return 1
  [ "$(grep -c 'LINEAR_API_KEY' "$ws/stderr.log")" = "1" ]
}

test_sweep_first_enable_writes_baseline() {
  local ws
  ws=$(_sweep_ws)
  rm -f "$ws/cleanup-sweep-enabled-at"
  _seed_epic "$ws/repos" "TST-800" "" '["TST-801"]'
  _seed_child_done "$ws" "TST-801"
  _seed_epic "$ws/repos" "TST-700" "epic/tst-700" '["TST-701"]'
  _seed_child_in_progress "$ws" "TST-701"
  _run_sweep_scan "$ws" >/dev/null
  [ -s "$ws/cleanup-sweep-enabled-at" ] || return 1
  [ "$(_sweep_state "$ws" TST-900)" = "baseline" ] || return 1
  [ "$(_sweep_state "$ws" TST-800)" = "baseline" ] || return 1
  jq -e '.tid == "" and .attempts == 0 and .next_try_at == 0 and .last_error == "" and (.at | length > 0)' \
    "$ws/TST-900-cleanup-sweep.json" >/dev/null || return 1
  # The epic that was not complete got no state, and is swept when it is.
  [ ! -e "$ws/TST-700-cleanup-sweep.json" ] || return 1
  _run_sweep_scan "$ws" >/dev/null
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "0" ] || return 1
  _seed_child_done "$ws" "TST-701"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(cat "$ws/sweep-calls.log")" = "TST-700 create=$ws/stub-create.sh" ] &&
    [ "$(_sweep_state "$ws" TST-900)" = "baseline" ]
}

test_sweep_first_enable_baselines_epics_that_do_not_dispatch() {
  local ws
  ws=$(_sweep_ws)
  rm -f "$ws/cleanup-sweep-enabled-at"
  # TST-800: complete, dispatch is not true. TST-700: not complete, dispatch
  # is not true.
  REPOS_ROOT="$ws/repos" write_epic_manifest "TST-800" "epic/tst-800" "per-ticket" "manual" '["TST-801"]' >/dev/null
  _seed_child_done "$ws" "TST-801"
  REPOS_ROOT="$ws/repos" write_epic_manifest "TST-700" "epic/tst-700" "per-ticket" "manual" '["TST-701"]' >/dev/null
  _seed_child_in_progress "$ws" "TST-701"
  _run_sweep_scan "$ws" >/dev/null
  [ -s "$ws/cleanup-sweep-enabled-at" ] || return 1
  [ "$(_sweep_state "$ws" TST-900)" = "baseline" ] || return 1
  [ "$(_sweep_state "$ws" TST-800)" = "baseline" ] || return 1
  [ ! -e "$ws/TST-700-cleanup-sweep.json" ] || return 1
  # Dispatch turned on later: the old complete epic is never swept, and the
  # one that completes after the first enable is.
  REPOS_ROOT="$ws/repos" stamp_epic_dispatch "TST-800" >/dev/null
  REPOS_ROOT="$ws/repos" stamp_epic_dispatch "TST-700" >/dev/null
  _seed_child_done "$ws" "TST-701"
  _run_sweep_scan "$ws" >/dev/null
  _run_sweep_scan "$ws" >/dev/null
  [ "$(cat "$ws/sweep-calls.log")" = "TST-700 create=$ws/stub-create.sh" ] &&
    [ "$(_sweep_state "$ws" TST-800)" = "baseline" ]
}

test_sweep_runs_for_epic_completed_after_enable() {
  local ws
  ws=$(_sweep_ws "")
  _run_sweep_scan "$ws" >/dev/null
  [ "$(cat "$ws/sweep-calls.log")" = "TST-900 create=$ws/stub-create.sh" ] || return 1
  [ "$(_sweep_state "$ws" TST-900)" = "done" ]
}

test_sweep_second_scan_does_not_call_again() {
  local ws
  ws=$(_sweep_ws)
  _run_sweep_scan "$ws" >/dev/null
  _run_sweep_scan "$ws" >/dev/null
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ] && [ "$(_sweep_state "$ws" TST-900)" = "done" ]
}

test_sweep_no_notes_is_final() {
  local ws
  ws=$(_sweep_ws)
  echo none >"$ws/sweep-mode"
  _run_sweep_scan "$ws" "true" "1" "true" >/dev/null
  [ "$(_sweep_state "$ws" TST-900)" = "none" ] || return 1
  # `none` does not hold the epic: the integration PR step ran in that scan.
  [ "$(_lines "$ws/pr-calls.log")" = "2" ] || return 1
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ]
}

test_sweep_two_scans_at_once_call_once() {
  local ws
  ws=$(_sweep_ws)
  echo slow-done >"$ws/sweep-mode"
  _run_sweep_scan "$ws" >/dev/null &
  sleep 0.5
  _run_sweep_scan "$ws" >/dev/null
  # The second scan could not take the lock: it returned while the first
  # was still inside the sweep.
  [ "$(_sweep_state "$ws" TST-900)" != "done" ] || {
    echo "  the second scan waited for the first" >&2
    wait
    return 1
  }
  wait
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ] && [ "$(_sweep_state "$ws" TST-900)" = "done" ]
}

test_sweep_epic_at_review_with_notes_warns_once() {
  local ws
  ws=$(_sweep_ws "epic/tst-900" "Review")
  _seed_review_note "$ws"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_sweep_state "$ws" TST-900)" = "none" ] || return 1
  [ "$(_lines "$ws/sweep-calls.log")" = "0" ] || return 1
  [ "$(_lines "$ws/cleanup-sweep.log")" = "1" ] || return 1
  grep -q '|META|cleanup-sweep|warn|skipped TST-900: stage Review, 1 review note' "$ws/cleanup-sweep.log" || return 1
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/cleanup-sweep.log")" = "1" ] && [ "$(_lines "$ws/posts.log")" = "0" ]
}

test_sweep_epic_at_uat_with_notes_warns() {
  local ws
  ws=$(_sweep_ws "" "UAT")
  _seed_review_note "$ws"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_sweep_state "$ws" TST-900)" = "none" ] &&
    [ "$(_lines "$ws/sweep-calls.log")" = "0" ] &&
    grep -q 'skipped TST-900: stage UAT' "$ws/cleanup-sweep.log"
}

test_sweep_epic_at_done_writes_nothing() {
  local ws
  ws=$(_sweep_ws "epic/tst-900" "Done")
  _seed_review_note "$ws"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "0" ] &&
    [ ! -e "$ws/TST-900-cleanup-sweep.json" ] &&
    [ ! -e "$ws/cleanup-sweep.log" ]
}

test_sweep_not_dispatching_or_incomplete_does_not_run() {
  local ws
  ws=$(_sweep_ws)
  # TST-800: complete, but its manifest has no dispatch=true.
  REPOS_ROOT="$ws/repos" write_epic_manifest "TST-800" "epic/tst-800" "per-ticket" "manual" '["TST-801"]' >/dev/null
  _seed_child_done "$ws" "TST-801"
  # TST-700: dispatching, one child still running.
  _seed_epic "$ws/repos" "TST-700" "epic/tst-700" '["TST-701","TST-702"]'
  _seed_child_done "$ws" "TST-701"
  _seed_child_in_progress "$ws" "TST-702"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(cat "$ws/sweep-calls.log")" = "TST-900 create=$ws/stub-create.sh" ] &&
    [ ! -e "$ws/TST-800-cleanup-sweep.json" ] &&
    [ ! -e "$ws/TST-700-cleanup-sweep.json" ]
}

test_sweep_failure_waits_for_next_try_at() {
  local ws
  ws=$(_sweep_ws)
  echo fail-seq >"$ws/sweep-mode"
  _run_sweep_scan "$ws" "true" "1" "true" "tst-key" "1000" >/dev/null
  [ "$(_sweep_state "$ws" TST-900)" = "failed" ] || return 1
  [ "$(jq -r '.next_try_at' "$ws/TST-900-cleanup-sweep.json")" = "1300" ] || return 1
  # Create failed in this scan: no integration PR, no advance, no notice.
  [ "$(_lines "$ws/pr-calls.log")" = "0" ] && [ "$(_lines "$ws/advance.log")" = "0" ] || return 1
  # Before next_try_at the sweep is not called, and the epic is still held.
  _run_sweep_scan "$ws" "true" "1" "true" "tst-key" "1299" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ] || return 1
  [ "$(_lines "$ws/pr-calls.log")" = "0" ] || return 1
  # At next_try_at it is called again.
  _run_sweep_scan "$ws" "true" "1" "true" "tst-key" "1300" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "2" ] || return 1
  [ "$(jq -r '.attempts' "$ws/TST-900-cleanup-sweep.json")" = "2" ] || return 1
  [ "$(_lines "$ws/posts.log")" = "0" ] && [ "$(_lines "$ws/pr-calls.log")" = "0" ]
}

test_sweep_three_failures_one_notice_epic_released() {
  local ws
  ws=$(_sweep_ws)
  echo fail-seq >"$ws/sweep-mode"
  _run_sweep_scan "$ws" "true" "1" "true" "tst-key" "1000" >/dev/null
  _run_sweep_scan "$ws" "true" "1" "true" "tst-key" "2000" >/dev/null
  [ "$(_lines "$ws/posts.log")" = "0" ] && [ "$(_lines "$ws/pr-calls.log")" = "0" ] || return 1
  _run_sweep_scan "$ws" "true" "1" "true" "tst-key" "3000" >/dev/null
  [ "$(_sweep_state "$ws" TST-900)" = "failed-final" ] || return 1
  [ "$(_lines "$ws/posts.log")" = "1" ] || {
    echo "  expected 1 notice, got $(_lines "$ws/posts.log")" >&2
    return 1
  }
  grep -q 'TST-900' "$ws/posts.log" && grep -q 'create.sh exit 4: tracker down' "$ws/posts.log" || return 1
  [ "$(_lines "$ws/cleanup-sweep.log")" = "1" ] || return 1
  grep -q '|META|cleanup-sweep|warn|failed-final TST-900: .*create.sh exit 4: tracker down' "$ws/cleanup-sweep.log" || return 1
  # Released in the scan that gave up: the integration PR step ran.
  [ "$(_lines "$ws/pr-calls.log")" = "2" ] && [ "$(_lines "$ws/advance.log")" = "1" ] || return 1
  # Later scans: no call, no second notice, no second log line.
  _run_sweep_scan "$ws" "true" "1" "true" "tst-key" "9000" >/dev/null
  _run_sweep_scan "$ws" "true" "1" "true" "tst-key" "9999" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "3" ] &&
    [ "$(_lines "$ws/posts.log")" = "1" ] &&
    [ "$(_lines "$ws/cleanup-sweep.log")" = "1" ] &&
    [ "$(_lines "$ws/pr-calls.log")" = "6" ]
}

test_sweep_final_failure_text_is_cleaned() {
  local ws
  ws=$(_sweep_ws)
  echo failed-final >"$ws/sweep-mode"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/posts.log")" = "1" ] || return 1
  ! grep -q '[<>|]' "$ws/posts.log" || return 1
  # Five fields: the error text added no pipe to the log line.
  [ "$(awk -F'|' '{ print NF }' "$ws/cleanup-sweep.log")" = "5" ]
}

test_sweep_state_created_holds_integration_pr() {
  local ws
  ws=$(_sweep_ws)
  echo created >"$ws/sweep-mode"
  printf '{"state":"created","tid":"TST-950","attempts":0,"next_try_at":0,"last_error":"","at":"2026-01-01T00:00:00Z"}\n' \
    >"$ws/TST-900-cleanup-sweep.json"
  local out
  out=$(_run_sweep_scan "$ws" "true" "1" "true")
  # Resumed (the sweep was called), still `created`, so held.
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ] || return 1
  [ "$(_lines "$ws/pr-calls.log")" = "0" ] && [ "$(_lines "$ws/advance.log")" = "0" ] || {
    echo "  integration step ran while the sweep state was created" >&2
    return 1
  }
  # The finding itself is not changed by the hold.
  [ "$out" = '{"severity":1,"findings":"1 epic(s) ready for integration PR: TST-900"}' ] || return 1
  # A dashboard scan (no fleetd marker) is held too, and calls nothing.
  _run_sweep_scan "$ws" "true" "-" "true" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ] && [ "$(_lines "$ws/pr-calls.log")" = "0" ] || return 1
  # `creating` holds as well.
  printf '{"state":"creating","tid":"","attempts":0,"next_try_at":0,"last_error":"","at":"2026-01-01T00:00:00Z"}\n' \
    >"$ws/TST-900-cleanup-sweep.json"
  _run_sweep_scan "$ws" "true" "-" "true" >/dev/null
  [ "$(_lines "$ws/pr-calls.log")" = "0" ] || return 1
  # Settled: the next fleetd scan reaches `done` and opens the PR.
  echo done >"$ws/sweep-mode"
  _run_sweep_scan "$ws" "true" "1" "true" >/dev/null
  [ "$(_sweep_state "$ws" TST-900)" = "done" ] &&
    [ "$(_lines "$ws/pr-calls.log")" = "2" ] &&
    [ "$(_lines "$ws/advance.log")" = "1" ]
}

test_sweep_hold_needs_the_flag() {
  local ws
  ws=$(_sweep_ws)
  printf '{"state":"failed","tid":"","attempts":1,"next_try_at":99999999999,"last_error":"x","at":"2026-01-01T00:00:00Z"}\n' \
    >"$ws/TST-900-cleanup-sweep.json"
  _run_sweep_scan "$ws" "true" "1" "true" >/dev/null
  [ "$(_lines "$ws/pr-calls.log")" = "0" ] || return 1
  # Flag off: the state would never settle, so it holds nothing.
  _run_sweep_scan "$ws" "false" "1" "true" >/dev/null
  [ "$(_lines "$ws/pr-calls.log")" = "2" ] && [ "$(_lines "$ws/sweep-calls.log")" = "0" ]
}

test_sweep_broken_run_changes_nothing() {
  local ws
  ws=$(_sweep_ws)
  echo broken >"$ws/sweep-mode"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ] || return 1
  [ ! -e "$ws/TST-900-cleanup-sweep.json" ] && [ "$(_lines "$ws/posts.log")" = "0" ] || return 1
  grep -q 'gave no result (exit 1)' "$ws/stderr.log" || return 1
  # An unreadable state file is never read as "no state".
  echo done >"$ws/sweep-mode"
  echo 'not json' >"$ws/TST-900-cleanup-sweep.json"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ] && [ "$(cat "$ws/TST-900-cleanup-sweep.json")" = "not json" ]
}

test_sweep_not_called_without_create_sh() {
  local ws
  ws=$(_sweep_ws)
  : >"$ws/no-create"
  _run_sweep_scan "$ws" >/dev/null
  [ "$(_lines "$ws/sweep-calls.log")" = "0" ] &&
    [ ! -e "$ws/TST-900-cleanup-sweep.json" ] &&
    grep -q 'create.sh not found' "$ws/stderr.log"
}

# The real sweep script behind the check, with only create.sh a stub: the
# arguments fleet passes are the ones the script takes, the ticket is attached,
# and the epic is then not ready until that ticket is done.
test_sweep_real_script_attaches_ticket_and_epic_waits() {
  local ws out
  ws=$(_sweep_ws)
  _seed_review_note "$ws"
  : >"$ws/no-stub-sweep"
  cat >"$ws/stub-create.sh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/create-calls.log"
printf '{"identifier":"TST-950"}\n'
exit 5
STUB
  out=$(_run_sweep_scan "$ws" "true" "1" "true")
  [ "$(_lines "$ws/create-calls.log")" = "1" ] || {
    echo "  create.sh calls: $(_lines "$ws/create-calls.log"); stderr: $(cat "$ws/stderr.log" 2>/dev/null)" >&2
    return 1
  }
  grep -q -- '--parent TST-900' "$ws/create-calls.log" || return 1
  [ "$(_sweep_state "$ws" TST-900)" = "done" ] || return 1
  [ "$(REPOS_ROOT="$ws/repos" get_epic_manifest_field TST-900 cleanup_ticket)" = "TST-950" ] || return 1
  REPOS_ROOT="$ws/repos" get_epic_manifest_field TST-900 children | jq -e 'index("TST-950") != null' >/dev/null || return 1
  # Attached in this scan, so the epic is not ready: no finding, no PR.
  [ "$out" = '{"severity":0,"findings":""}' ] || {
    echo "  scan result: $out" >&2
    return 1
  }
  [ "$(_lines "$ws/pr-calls.log")" = "0" ] || return 1
  # The cleanup ticket is done: ready again, and no second ticket.
  _seed_child_done "$ws" "TST-950"
  out=$(_run_sweep_scan "$ws" "true" "1" "true")
  [ "$out" = '{"severity":1,"findings":"1 epic(s) ready for integration PR: TST-900"}' ] &&
    [ "$(_lines "$ws/create-calls.log")" = "1" ] &&
    [ "$(_lines "$ws/pr-calls.log")" = "2" ]
}

# The check adds nothing to the scan's stdout, although the sweep prints.
test_sweep_scan_stdout_unchanged() {
  local ws off on again
  ws=$(_sweep_ws)
  echo noisy-done >"$ws/sweep-mode"
  off=$(_run_sweep_scan "$ws" "false")
  [ "$(_lines "$ws/sweep-calls.log")" = "0" ] || return 1
  on=$(_run_sweep_scan "$ws")
  [ "$(_lines "$ws/sweep-calls.log")" = "1" ] || return 1
  again=$(_run_sweep_scan "$ws")
  [ "$off" = '{"severity":1,"findings":"1 epic(s) ready for integration PR: TST-900"}' ] || {
    echo "  scan result with flag off: $off" >&2
    return 1
  }
  [ "$on" = "$off" ] && [ "$again" = "$off" ]
}

# Fleet finds the pipeline's files in the checkout first, then in the synced
# install under ~/.claude/skills.
test_sweep_resolves_pipeline_files() {
  local tmp out
  tmp=$(mktemp -d)
  # 1. This checkout: the real files.
  out=$(bash -c "
    source '$LIB_DIR/fleet-detect.sh'
    HOME='$tmp/home'
    _fleet_epic_cleanup_sweep_create_sh
    _fleet_epic_cleanup_sweep_script
    _fleet_epic_cleanup_sweep_notes_script
  " 2>/dev/null) || return 1
  [ "$(sed -n 1p <<<"$out")" -ef "$TAP_LIB_DIR/../skills/ticket-create/create.sh" ] || return 1
  [ "$(sed -n 2p <<<"$out")" -ef "$TAP_LIB_DIR/epic-cleanup-sweep.sh" ] || return 1
  [ "$(sed -n 3p <<<"$out")" -ef "$TAP_LIB_DIR/epic-review-notes.sh" ] || return 1
  # 2. An install with no sibling plugin: the synced copies.
  mkdir -p "$tmp/home/.claude/skills/ticket-create" "$tmp/home/.claude/skills/lib" "$tmp/plugin/lib"
  : >"$tmp/home/.claude/skills/ticket-create/create.sh"
  : >"$tmp/home/.claude/skills/lib/epic-cleanup-sweep.sh"
  out=$(bash -c "
    source '$LIB_DIR/fleet-detect.sh'
    HOME='$tmp/home'
    _CONFIG_DIR='$tmp/plugin/lib'
    _fleet_epic_cleanup_sweep_create_sh
    _fleet_epic_cleanup_sweep_script
    _fleet_epic_cleanup_sweep_notes_script || echo 'none'
  " 2>/dev/null) || return 1
  [ "$(sed -n 1p <<<"$out")" = "$tmp/home/.claude/skills/ticket-create/create.sh" ] || return 1
  [ "$(sed -n 2p <<<"$out")" = "$tmp/home/.claude/skills/lib/epic-cleanup-sweep.sh" ] || return 1
  # 3. Found nowhere: return 1, nothing printed.
  [ "$(sed -n 3p <<<"$out")" = "none" ] || return 1
  rm -rf "$tmp"
}

# ── Run all tests ────────────────────────────────────────────────────────────────

_run "opens_pr_once_per_tracked_repo_when_ready" test_opens_pr_once_per_tracked_repo_when_ready
_run "no_pr_when_not_ready" test_no_pr_when_not_ready
_run "no_pr_when_auto_pr_disabled_but_finding_reported" test_no_pr_when_auto_pr_disabled_but_finding_reported
_run "missing_control_git_says_so_once_per_run" test_missing_control_git_says_so_once_per_run
_run "repeated_cycles_are_noops_via_helper_idempotency" test_repeated_cycles_are_noops_via_helper_idempotency
_run "no_advance_when_the_epic_stage_is_refused" test_no_advance_when_the_epic_stage_is_refused
_run "never_merges_regardless_of_config" test_never_merges_regardless_of_config
_run "readiness_matches_children_done_helper" test_readiness_matches_children_done_helper
_run "unstarted child blocks ready" test_unstarted_child_blocks_ready
_run "no_directive_never_reaches_actuation" test_no_directive_never_reaches_actuation
_run "actuation_stdout_does_not_contaminate_result" test_actuation_stdout_does_not_contaminate_result
_run "epic already advanced is skipped before repo work" test_epic_already_advanced_is_skipped_before_repo_work
_run "completed epic is not rescanned" test_completed_epic_is_not_rescanned
_run "epic is not regressed across repeated cycles" test_epic_not_regressed_across_repeated_cycles
_run "advancement is once per epic, not per repo" test_advance_once_per_epic_not_per_repo
_run "no advancement when no PR is observed open" test_no_advance_when_no_pr_observed
_run "walkthrough: posts once with the exact text" test_walk_posts_once_with_exact_text
_run "walkthrough: no recordings, no post, no mark" test_walk_no_recordings_no_post_no_mark
_run "walkthrough: empty recordings manifest, no post" test_walk_empty_recordings_manifest_no_post
_run "walkthrough: one child not done, no post" test_walk_one_child_not_done_no_post
_run "walkthrough: epic without a branch posts" test_walk_epic_without_branch_posts
_run "walkthrough: epic at Review posts" test_walk_epic_at_review_posts
_run "walkthrough: epic at Done, no post" test_walk_epic_at_done_no_post
_run "walkthrough: mark present after a restart, no post" test_walk_mark_present_after_restart_no_post
_run "walkthrough: two scans at once post once" test_walk_two_scans_at_once_post_once
_run "walkthrough: flag off, no post, no mark" test_walk_flag_off_no_post_no_mark
_run "walkthrough: scan result unchanged" test_walk_scan_result_unchanged
_run "sweep: flag off does nothing" test_sweep_flag_off_does_nothing
_run "sweep: no fleetd marker, nothing written" test_sweep_without_fleetd_marker_does_nothing
_run "sweep: environment missing, one stderr line, no state" test_sweep_env_missing_one_stderr_line_no_state
_run "sweep: first enable writes baseline, no ticket later" test_sweep_first_enable_writes_baseline
_run "sweep: first enable covers complete epics that do not dispatch" test_sweep_first_enable_baselines_epics_that_do_not_dispatch
_run "sweep: runs for an epic complete after enable" test_sweep_runs_for_epic_completed_after_enable
_run "sweep: second scan does not call again" test_sweep_second_scan_does_not_call_again
_run "sweep: no notes is final" test_sweep_no_notes_is_final
_run "sweep: two scans at once call once" test_sweep_two_scans_at_once_call_once
_run "sweep: epic at Review with notes, one warn line, state none" test_sweep_epic_at_review_with_notes_warns_once
_run "sweep: epic at UAT with notes warns" test_sweep_epic_at_uat_with_notes_warns
_run "sweep: epic at Done, nothing written" test_sweep_epic_at_done_writes_nothing
_run "sweep: not dispatching or not complete, no run" test_sweep_not_dispatching_or_incomplete_does_not_run
_run "sweep: a failure waits for next_try_at and holds the PR" test_sweep_failure_waits_for_next_try_at
_run "sweep: three failures, one notice, epic released" test_sweep_three_failures_one_notice_epic_released
_run "sweep: final failure text is cleaned" test_sweep_final_failure_text_is_cleaned
_run "sweep: state created holds the integration PR" test_sweep_state_created_holds_integration_pr
_run "sweep: the hold needs the flag" test_sweep_hold_needs_the_flag
_run "sweep: a broken run changes nothing" test_sweep_broken_run_changes_nothing
_run "sweep: not called without create.sh" test_sweep_not_called_without_create_sh
_run "sweep: real script attaches the ticket and the epic waits" test_sweep_real_script_attaches_ticket_and_epic_waits
_run "sweep: scan stdout unchanged" test_sweep_scan_stdout_unchanged
_run "sweep: pipeline files resolved, checkout then install" test_sweep_resolves_pipeline_files

echo ""
echo "=== Results ==="
echo "PASS: $PASS | FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
