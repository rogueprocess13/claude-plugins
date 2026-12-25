#!/usr/bin/env bash
# test-jq16-empty-input.sh — `jq -e` on empty input exits 0 on jq 1.6 (Debian
# 12) and 4 on jq 1.7, so a validity check written as `… | jq -e <filter>`
# lets an empty value through there. The checks read with -s instead
# (`jq -es '.[] | <filter>'`), which fails on empty input on both versions.
# Every case runs with jq16-shim.sh first on PATH, so it fails on any jq
# version when a check loses its -s.
# Usage: bash test-jq16-empty-input.sh [test_name_filter]
# -u (nounset) intentionally omitted — see test-detect-resume.sh.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
# shellcheck source=jq16-shim.sh
source "$SCRIPT_DIR/jq16-shim.sh"

exec </dev/null
unset REPOS_ROOT FLEET_PIPELINE_LOG_DIR TAP_LOG LOG_FILE HB_LOG_FILE AUTONOMY \
  FLEET_GENERATION FLEET_STATE_DIR FLEET_WORKER_PID FLEET_SCRIPT_ROOT \
  FLEET_CONTROL_STATE_DIR FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR \
  LINEAR_API_KEY MERGE_POLICY UAT_POLICY COMPLEXITY TICKET_DIR LOG_DIR

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
jq16_shim_install "$WORK/bin"
export PATH="$WORK/bin:$PATH" HOME="$WORK/home"
# flow.sh reads its libraries from the synced home copy.
mkdir -p "$HOME/.claude/skills"
ln -s "$LIB_DIR" "$HOME/.claude/skills/lib"
ln -s "$PLUGIN_DIR/skills/ticket-flow" "$HOME/.claude/skills/ticket-flow"

PASS=0
FAIL=0
FILTER="${1:-}"

# Each case runs in its own shell (functions stay out of each other's way)
# with a fresh REPOS_ROOT.
_run() {
  local name="$1" out
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return 0
  rm -rf "$WORK/r"
  mkdir -p "$WORK/r/logs"
  if out=$(
    export REPOS_ROOT="$WORK/r" FLEET_PIPELINE_LOG_DIR="$WORK/r/logs"
    cd "$REPOS_ROOT"
    "$name" 2>&1
  ); then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    [ -z "$out" ] || sed 's/^/    /' <<<"$out"
    ((FAIL++)) || true
  fi
}

# _manifest <text> — T-1's manifest with exactly this text.
_manifest() {
  mkdir -p .ticket-auto/initiatives/_index .ticket-auto/initiatives/_adhoc/tickets/T-1/planner
  echo _adhoc >.ticket-auto/initiatives/_index/T-1.initiative
  M="$PWD/.ticket-auto/initiatives/_adhoc/tickets/T-1/planner/manifest.json"
  printf '%s' "$1" >"$M"
}
_rc_is() {
  local want="$1" rc=0
  shift
  "$@" || rc=$?
  [ "$rc" -eq "$want" ] || {
    echo "rc $rc, expected $want: $*"
    return 1
  }
}

# ── the shim itself ─────────────────────────────────────────────────────────

test_shim_behaves_like_jq_16() {
  printf '' | _rc_is 0 jq -e .a &&
    printf ' \n' | _rc_is 0 jq -er 'type == "array"' &&
    printf '{"a":1}' | _rc_is 1 jq -e .b &&
    printf '{"a":1}' | _rc_is 4 jq -e 'empty' &&
    printf '' | _rc_is 4 jq -es '.[] | .a' &&
    printf '{"a":1}' | _rc_is 0 jq -es '.[] | .a' || return 1
  : >empty.json
  _rc_is 0 jq -e --arg x 1 .a empty.json
}

# ── names jq 1.6 refuses ────────────────────────────────────────────────────

# jq 1.6 has no variable named like one of its keywords: `--arg label x`, or
# `as $end`, is a syntax error there and fine on jq 1.7.
test_no_variable_is_named_like_a_keyword() {
  local words='(def|end|if|then|elif|else|as|reduce|foreach|try|catch|label|import|include|and|or)'
  local root="$PLUGIN_DIR/.." hits
  hits=$(grep -rnE --include='*.sh' --include='*.py' --include='*.md' --exclude-dir=tests --exclude-dir=evals \
    -e "--(arg|argjson|slurpfile|rawfile)[[:space:]]+${words}[[:space:]]" \
    -e "[[:space:]]as [$]${words}([^A-Za-z0-9_]|$)" \
    "$root/ticket-auto-pipeline" "$root/fleet-controller" "$root/ticket-planner" "$root/grill-me") || true
  [ -z "$hits" ] || {
    echo "$hits"
    return 1
  }
}

# ── flow.sh ─────────────────────────────────────────────────────────────────

_flow() {
  local out
  out=$(bash "$PLUGIN_DIR/skills/ticket-flow/flow.sh" T-1 appraise-start 2>&1) || {
    echo "flow.sh rc $?: $out"
    return 1
  }
  M=".ticket-auto/initiatives/_adhoc/tickets/T-1/planner/manifest.json"
  [ "$(jq -c '[.stage, .flags, .rev]' "$M")" = '["Todo",[],1]' ] || {
    cat "$M"
    return 1
  }
}
test_flow_no_manifest() { _flow; }
test_flow_manifest_without_flags() {
  _manifest '{"type":null,"initiative":null,"blocked_by":[],"dispatch":false}'
  _flow
}
test_flow_manifest_with_flags() {
  _manifest '{"type":null,"initiative":null,"blocked_by":[],"dispatch":false,"flags":[]}'
  _flow
}

# ── events and manifest ─────────────────────────────────────────────────────

test_emit_event_blank_data_refused() {
  source "$LIB_DIR/events.sh"
  _rc_is 2 emit_event T-1 appraise-started ' ' && ! [ -s logs/T-1-outbox.jsonl ]
}

test_manifest_read_empty_file_is_malformed() {
  source "$LIB_DIR/manifest-read.sh"
  _manifest ''
  _rc_is 2 get_ticket_manifest_field T-1 stage
}

test_empty_epic_manifest_claims_no_child() {
  source "$LIB_DIR/manifest-read.sh"
  _manifest '{"initiative":null}'
  mkdir -p .ticket-auto/initiatives/E-9/epic
  : >.ticket-auto/initiatives/E-9/epic/manifest.json
  [ -z "$(resolve_ticket_epic T-1)" ]
}

test_manifest_write_empty_json_refused() {
  source "$LIB_DIR/manifest-read.sh"
  source "$LIB_DIR/manifest-write.sh"
  local body='{"stage":"Review","ready":{"status":"ready"}}'
  _manifest "$body"
  _rc_is 3 set_ticket_transition T-1 Ready '' '' &&
    _rc_is 3 set_ticket_semantic T-1 '' &&
    _rc_is 3 set_ticket_lineage T-1 '' &&
    _rc_is 3 set_ticket_harness_error T-1 '' &&
    _rc_is 3 set_ticket_readiness T-1 ready ' ' &&
    _rc_is 3 write_ticket_manifest T-1 INIT-1 bug ' ' &&
    _rc_is 3 backfill_ticket_fields T-1 bug '' '[]' ' ' &&
    [ "$(cat "$M")" = "$body" ]
}

# A manifest file with no JSON in it (zero bytes, or only white space) is a
# failed write: jq prints nothing for it and exits 0, and a blank line written
# back would report rev 1 with no stage, flags or rev stored.
test_transition_on_empty_manifest_file_fails() {
  source "$LIB_DIR/manifest-read.sh"
  source "$LIB_DIR/manifest-write.sh"
  local text
  for text in '' ' ' $'\n'; do
    _manifest "$text"
    MANIFEST_TRANSITION_REV=""
    _rc_is 1 set_ticket_transition T-1 Ready '[]' '' || return 1
    [ -z "$MANIFEST_TRANSITION_REV" ] && printf '%s' "$text" | cmp -s - "$M" || {
      echo "rev='$MANIFEST_TRANSITION_REV' file='$(cat "$M")'"
      return 1
    }
  done
  _manifest ''
  local out rc=0
  out=$(bash "$PLUGIN_DIR/skills/ticket-flow/flow.sh" T-1 appraise-start 2>&1) || rc=$?
  [ "$rc" -eq 1 ] && grep -q 'manifest write failed for T-1' <<<"$out" && ! [ -s logs/T-1-outbox.jsonl ] || {
    echo "flow.sh rc $rc: $out"
    return 1
  }
}

test_empty_manifest_holds_no_approved_plan() {
  source "$LIB_DIR/manifest-read.sh"
  source "$LIB_DIR/plan-binding.sh"
  _manifest ''
  _rc_is 2 _pb_recorded T-1
}

# ── gates and merge ─────────────────────────────────────────────────────────

test_regression_state_empty_manifest_cannot_be_evaluated() {
  _manifest ''
  source "$LIB_DIR/manifest-read.sh"
  source "$LIB_DIR/manifest-write.sh"
  source "$LIB_DIR/regression-risk.sh"
  _rc_is 2 regression_risk_state T-1
}

test_merge_gate_blocks_on_empty_checks_output() {
  mkdir -p gh wt
  # merge-at-reviewed-commit: the head commit and base read answers, so the
  # empty checks output is what blocks.
  printf '#!/usr/bin/env bash\necho "$*" >>%q\ncase "$*" in *headRefOid*) echo %q ;; "pr view"*) echo feat ;; esac\nexit 0\n' \
    "$PWD/gh.calls" '{"headRefOid":"1111111111111111111111111111111111111111","baseRefName":"main"}' >gh/gh
  chmod +x gh/gh
  (
    cd wt
    git init -q -b main .
    git config user.email t@t && git config user.name t
    git commit -q --allow-empty -m base
    git update-ref refs/remotes/origin/main HEAD
    git update-ref refs/remotes/origin/feat HEAD
  )
  # The review recorded that head and base, so the reviewed-commit check
  # passes and the checks read is what decides.
  printf '%s\n' '2026-10-01T00:00:00Z|PR-REVIEW|find-pr|start|Finding PR' \
    '2026-10-01T00:00:00Z|META|pr-reviewed|info|acme/app#12 1111111111111111111111111111111111111111 main' >log
  local out rc=0
  out=$(PATH="$PWD/gh:$PATH" AUTONOMY=auto COMPLEXITY=simple REPOS_ROOT="" \
    bash "$LIB_DIR/pr-merge-gate.sh" --log-file "$PWD/log" --repo acme/app --pr 12 \
    --base main --head feat --worktree "$PWD/wt" T-1 2>&1) || rc=$?
  [ "$rc" -eq 3 ] && grep -q 'could not read CI check status' <<<"$out" &&
    ! grep -q '/merge -X PUT' gh.calls || {
    echo "rc $rc: $out"
    return 1
  }
}

test_merge_poll_empty_gh_output_is_a_failed_read() {
  source "$LIB_DIR/merge-poll.sh"
  timeout() { :; }
  _rc_is 1 merge_poll_one T-1 12 acme/app
}

# ── tracker reads ───────────────────────────────────────────────────────────

test_jq_guard_rejects_empty_response() {
  source "$LIB_DIR/linear-api.sh"
  ! _jq_guard '' '.data.issue' object && ! _jq_guard ' ' '.data.issue' object &&
    _jq_guard '{"data":{"issue":{}}}' '.data.issue' object
}

# ── logs and records ────────────────────────────────────────────────────────

test_trajectory_skips_empty_payload() {
  printf '%s\n' '2026-01-01T00:00:00Z|APPRAISE|appraise|start|x' \
    '2026-01-01T00:00:01Z|META|model|info|' \
    '2026-01-01T00:00:02Z|META|verifier-result|info|' >logs/T-1-pipeline.log
  bash -c 'source "$1"; traj_generate T-1 --output "$2"' _ "$LIB_DIR/trajectory.sh" "$PWD/t.jsonl"
  jq -s . t.jsonl >/dev/null && [ "$(wc -l <t.jsonl)" -eq 1 ]
}

test_inspector_without_results_leaves_the_log() {
  printf '%s\n' '2026-01-01T00:00:00Z|VERIFY|verify|start|x' >logs/T-1-pipeline.log
  cp logs/T-1-pipeline.log before
  eval "$(sed -n '/^_rs_inspector_validate() {/,/^}/p' "$LIB_DIR/router-step.sh")"
  _rs_extra_phases() { :; }
  mkdir stub
  echo 'compute_inspector_verdict() { :; }' >stub/phase-inspector.sh
  echo 'validate_phase_inspector() { :; }' >stub/inspect-verifiers.sh
  _RS_DIR="$PWD/stub" _rs_log_file="$PWD/logs/T-1-pipeline.log" _rs_tid=T-1 _rs_phase=VERIFY
  _rs_inspector_validate && cmp before logs/T-1-pipeline.log
}

test_finalize_writes_the_run_into_an_empty_runs_file() {
  printf '%s\n' '2026-01-01T00:00:00Z|META|schema|info|1' \
    '2026-01-01T00:00:00Z|META|run-id|info|{"run_id":"r-1","gen":1,"trigger":"manual"}' \
    '2026-01-01T00:00:01Z|APPRAISE|appraise|start|x' >logs/T-1-pipeline.log
  : >logs/runs.jsonl
  LOG_FILE="$PWD/logs/T-1-pipeline.log" bash "$LIB_DIR/pipeline-finalize.sh" T-1 0 "$PWD/logs/T-1-pipeline.log" || true
  grep -q '"run_id":"r-1"' logs/runs.jsonl
}

test_empty_mcp_file_names_no_server() {
  source "$LIB_DIR/verify-preflight.sh"
  : >.mcp.json
  _rc_is 1 _vp_has_server "$PWD/.mcp.json" .mcpServers
}

for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do _run "$t"; done
echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
