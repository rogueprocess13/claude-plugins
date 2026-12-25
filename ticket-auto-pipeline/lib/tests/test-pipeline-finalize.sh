#!/usr/bin/env bash
# test-pipeline-finalize.sh — unit tests for lib/pipeline-finalize.sh's
# post-outcome evidence sequence (Commercial Evidence MVP, Branch B).
# Sandboxes $HOME so the postmortem script's plugin-cache lookup never
# escapes the test, and stubs `gh`/linear-api.sh where needed.
# Usage: bash test-pipeline-finalize.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail
# Control facts (slice 5) change the merge and the sweep; these cases are flag-off.
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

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

_ws=""
_setup() {
  _ws=$(mktemp -d)
  mkdir -p "$_ws/logs" "$_ws/home/.claude/plugins/cache" "$_ws/bin"
}
_teardown() { rm -rf "$_ws" 2>/dev/null || true; }

# grep -c prints "0" AND exits 1 on zero matches — `x=$(grep -c ... || echo 0)`
# double-counts that case ("0\n0"). This helper trusts grep's own count line
# and never appends a second one.
_count_kind() {
  local pattern="$1" file="$2" n
  n=$(grep -c "$pattern" "$file" 2>/dev/null || true)
  echo "${n:-0}"
}

_finalize() {
  local tid="$1" exit_code="$2" log="$3"
  PATH="$_ws/bin:$PATH" HOME="$_ws/home" bash "$LIB_DIR/pipeline-finalize.sh" "$tid" "$exit_code" "$log"
}

# ── held: human branch (human-hold-protocol) ─────────────────────────────────

test_held_human_written_for_unreleased_valid_hold() {
  _setup
  local log="$_ws/logs/CRE-9-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|APPRAISE|setup-workspace|start|begin
2026-09-01T00:00:02Z|META|human-hold|waiting|{"schema_version":1,"phase":"APPRAISE","reason":"SCOPE_UNDEFINED","blocks":"notes.md#AC-2","supersedes":"","questions":[{"id":1,"text":"which archive?"}],"parse_status":"ok","parse_error":""}
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-9" 1 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  grep -q '|META|outcome|info|held: human' <<<"$last"
}

test_invalid_human_hold_does_not_park() {
  _setup
  local log="$_ws/logs/CRE-10-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:02Z|META|human-hold|waiting|{"schema_version":1,"phase":"APPRAISE","reason":"","blocks":"","supersedes":"","questions":[],"parse_status":"invalid","parse_error":"missing required field: REASON"}
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-10" 1 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  ! grep -q 'held: human' <<<"$last"
}

test_released_human_hold_does_not_re_park() {
  _setup
  local log="$_ws/logs/CRE-11-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:02Z|META|human-hold|waiting|{"schema_version":1,"phase":"APPRAISE","reason":"SCOPE_UNDEFINED","blocks":"notes.md#AC-2","supersedes":"","questions":[{"id":1,"text":"which archive?"}],"parse_status":"ok","parse_error":""}
2026-09-01T01:00:00Z|META|human-hold-released|info|hold:CRE-11:g1:a1
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-11" 1 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  ! grep -q 'held: human' <<<"$last"
}

# ── FINALIZE_FALSE_SUCCESS_OUTCOME (issue #357) ──────────────────────────────
# An unreleased hold must win over EXIT_CODE==0 — the router reaches STEP_6
# (or the STEP_2_5 gate-held call site) with a clean exit code precisely
# *because* a hold is not a crash, not because the run actually completed.

test_unreleased_human_hold_wins_over_clean_exit_code() {
  _setup
  local log="$_ws/logs/WIL-82-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:02Z|META|human-hold|waiting|{"schema_version":1,"phase":"EXEC","reason":"SCOPE_UNDEFINED","blocks":"notes.md#AC-2","supersedes":"","questions":[{"id":1,"text":"which archive?"}],"parse_status":"ok","parse_error":""}
EOF
  unset LINEAR_API_KEY
  _finalize "WIL-82" 0 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  grep -q '|META|outcome|info|held: human' <<<"$last"
}

test_released_human_hold_does_not_block_clean_completion() {
  _setup
  local log="$_ws/logs/CRE-12-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:02Z|META|human-hold|waiting|{"schema_version":1,"phase":"EXEC","reason":"SCOPE_UNDEFINED","blocks":"notes.md#AC-2","supersedes":"","questions":[{"id":1,"text":"which archive?"}],"parse_status":"ok","parse_error":""}
2026-09-01T01:00:00Z|META|human-hold-released|info|hold:CRE-12:g1:a1
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-12" 0 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  grep -q '|META|outcome|info|completed: STEP_6' <<<"$last"
}

# ── held: gate branch (mirrors held: human, issue #357) ──────────────────────

test_gate_held_written_for_unreleased_hold_even_with_clean_exit_code() {
  # This is the STEP_2_5 call site's actual shape: gate-check.sh exits 1,
  # the router writes META|gate-held, then calls pipeline-finalize.sh with
  # EXIT_CODE=0 (a hold is not a crash). Before the fix, EXIT_CODE==0 was
  # checked first and this always overwrote the hold with "completed:
  # STEP_6" — dead code, 100% reproducible on every gate-held run.
  _setup
  local log="$_ws/logs/CRE-13-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|GATE|gate|fail|held: complex ticket
2026-09-01T00:00:02Z|META|gate-held|info|held
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-13" 0 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  grep -q '|META|outcome|info|held: gate' <<<"$last"
}

test_resolved_gate_hold_does_not_re_hold_a_clean_completion() {
  # A later GATE|gate|done| marker (gate-check.sh's auto-approve/reapprove
  # completion) means the hold from earlier in this same run was resolved —
  # the run must still score "completed" at STEP_6, not "held: gate".
  _setup
  local log="$_ws/logs/CRE-14-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|GATE|gate|fail|held: complex ticket
2026-09-01T00:00:02Z|META|gate-held|info|held
2026-09-01T01:00:00Z|GATE|gate|done|manual mode overridden: approved label + Ready state confirmed in Linear (complex ticket)
2026-09-01T01:00:01Z|IMPLEMENT|implement|done|ok
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-14" 0 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  grep -q '|META|outcome|info|completed: STEP_6' <<<"$last"
}

test_resolved_gate_hold_via_reconcile_clean_does_not_re_hold() {
  _setup
  local log="$_ws/logs/CRE-15-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|GATE|gate|fail|held: complex ticket
2026-09-01T00:00:02Z|META|gate-held|info|held
2026-09-01T01:00:00Z|GATE|reconcile|done|clean
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-15" 0 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  grep -q '|META|outcome|info|completed: STEP_6' <<<"$last"
}

# GitHub #820: the reapprove gate's hold is closed by GATE|reapprove|done|
# (the gate itself, or detect-resume's release after a person's approval).
test_resolved_reapprove_hold_does_not_re_hold() {
  _setup
  local log="$_ws/logs/CRE-16-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|GATE|reapprove|fail|held: the amended plan needs a person's approval
2026-09-01T00:00:02Z|META|gate-held|info|held
2026-09-01T01:00:00Z|GATE|reapprove|done|released: a person's approval (resume)
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-16" 0 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  _teardown
  grep -q '|META|outcome|info|completed: STEP_6' <<<"$last"
}

# ── Outcome ordering ─────────────────────────────────────────────────────────

test_outcome_remains_last_line() {
  _setup
  local log="$_ws/logs/CRE-1-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-1-a","gen":null,"trigger":"manual","pid":1}
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-1" 0 "$log" >/dev/null 2>&1
  local last
  last=$(tail -1 "$log")
  local runs_lines
  runs_lines=$(wc -l <"$_ws/logs/runs.jsonl" 2>/dev/null || echo 0)
  _teardown
  grep -q '|META|outcome|info|' <<<"$last" && [ "$runs_lines" -ge 1 ]
}

test_exactly_one_run_line() {
  _setup
  local log="$_ws/logs/CRE-2-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-2-a","gen":null,"trigger":"manual","pid":1}
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-2" 0 "$log" >/dev/null 2>&1
  local count
  count=$(_count_kind '"kind":"run"' "$_ws/logs/runs.jsonl")
  _teardown
  [ "$count" -eq 1 ]
}

test_idempotent_rerun_does_not_duplicate_run_event() {
  _setup
  local log="$_ws/logs/CRE-3-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-3-a","gen":null,"trigger":"manual","pid":1}
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-3" 0 "$log" >/dev/null 2>&1
  _finalize "CRE-3" 0 "$log" >/dev/null 2>&1
  local count
  count=$(_count_kind '"kind":"run"' "$_ws/logs/runs.jsonl")
  _teardown
  [ "$count" -eq 1 ] || {
    echo "expected exactly 1 run event after two finalize calls, got $count"
    return 1
  }
}

test_no_linear_key_skips_human_event_only() {
  _setup
  local log="$_ws/logs/CRE-4-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-4-a","gen":null,"trigger":"manual","pid":1}
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-4" 0 "$log" >/dev/null 2>&1
  local run_count human_count
  run_count=$(_count_kind '"kind":"run"' "$_ws/logs/runs.jsonl")
  human_count=$(_count_kind '"kind":"human"' "$_ws/logs/runs.jsonl")
  _teardown
  [ "$run_count" -eq 1 ] && [ "$human_count" -eq 0 ]
}

test_no_gh_skips_merge_sweep_only() {
  _setup
  # No pr in the run window at all → merge_poll_sweep must not even be
  # attempted (has_pr guard), regardless of gh availability.
  local log="$_ws/logs/CRE-5-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-5-a","gen":null,"trigger":"manual","pid":1}
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-5" 0 "$log" >/dev/null 2>&1
  local merge_count
  merge_count=$(_count_kind '"kind":"merge"' "$_ws/logs/runs.jsonl")
  _teardown
  [ "$merge_count" -eq 0 ]
}

test_exit_code_preserved_nonzero() {
  _setup
  local log="$_ws/logs/CRE-6-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-6-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|gate-stop|fail|EXEC_NO_ARTIFACT
EOF
  unset LINEAR_API_KEY
  local rc=0
  _finalize "CRE-6" 2 "$log" >/dev/null 2>&1 || rc=$?
  local outcome
  outcome=$(tail -1 "$log")
  _teardown
  [ "$rc" -eq 2 ] && grep -q 'gate-stop EXEC_NO_ARTIFACT' <<<"$outcome"
}

test_full_sequence_with_pr_and_linear_key() {
  _setup
  cat >"$_ws/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"deadbeef"}}'
EOF
  chmod +x "$_ws/bin/gh"

  cat >"$_ws/linear-api.sh" <<'EOF'
get_issue_history() { echo '[{"id":"h1","createdAt":"2026-09-01T00:00:05Z","actor":{"id":"human-1","name":"Jane"},"botActor":null,"addedLabels":[{"name":"approved"}]}]'; }
get_comments() { echo '[]'; }
get_me() { echo '{"id":"bot-1","name":"pipeline-bot"}'; }
EOF
  local workdir="$_ws/work"
  mkdir -p "$workdir/logs"
  cp "$LIB_DIR/pipeline-finalize.sh" "$LIB_DIR/run-summary.sh" "$LIB_DIR/merge-poll.sh" "$LIB_DIR/worker-zone.sh" "$workdir/"
  cp "$_ws/linear-api.sh" "$workdir/linear-api.sh"

  local log="$workdir/logs/CRE-7-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-7-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|pr-created|info|{"pr":42,"url":"https://github.com/acme/repo/pull/42","repo":"acme/repo"}
EOF
  LINEAR_API_KEY=fake PATH="$_ws/bin:$PATH" HOME="$_ws/home" bash "$workdir/pipeline-finalize.sh" "CRE-7" 0 "$log" >/dev/null 2>&1
  local run_count merge_count human_count has_provenance
  run_count=$(_count_kind '"kind":"run"' "$workdir/logs/runs.jsonl")
  merge_count=$(_count_kind '"kind":"merge"' "$workdir/logs/runs.jsonl")
  human_count=$(_count_kind '"kind":"human"' "$workdir/logs/runs.jsonl")
  # tracker-approval-by-script: no manifest exists for CRE-7 here, and there
  # is no live-history fallback left to derive "human" from — the field is
  # null. The addedLabels/"approved" history entry below only still backs
  # approved_by/approved_at (a broader evidentiary concern this change
  # doesn't touch), not approval_provenance.
  has_provenance=0
  grep -q '"approval_provenance":null' "$workdir/logs/runs.jsonl" && has_provenance=1
  _teardown
  [ "$run_count" -eq 1 ] && [ "$merge_count" -eq 1 ] && [ "$human_count" -eq 1 ] && [ "$has_provenance" -eq 1 ]
}

# ── approval_provenance attribution (tracker-approval-by-script) ────────────
# runs.jsonl's human-approval attribution reads the manifest's
# approval_provenance field only — no live IssueHistory fallback remains
# (ticket-local-manifest spec: "The approval fields are the authoritative
# approval decision"). test_full_sequence_with_pr_and_linear_key above pins
# the no-manifest case (null, not derived from history). This test pins the
# manifest-present case: a manifest recording "policy" wins even though the
# live IssueHistory scan (deliberately contradictory here) would otherwise
# suggest "human" — proving there is no fallback to that scan at all.
test_manifest_approval_provenance_read_over_live_fallback() {
  _setup
  cat >"$_ws/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"deadbeef"}}'
EOF
  chmod +x "$_ws/bin/gh"

  cat >"$_ws/linear-api.sh" <<'EOF'
get_issue_history() { echo '[{"id":"h1","createdAt":"2026-09-01T00:00:05Z","actor":{"id":"human-1","name":"Jane"},"botActor":null,"addedLabels":[{"name":"approved"}]}]'; }
get_comments() { echo '[]'; }
get_me() { echo '{"id":"bot-1","name":"pipeline-bot"}'; }
EOF
  local workdir="$_ws/work"
  mkdir -p "$workdir/logs"
  cp "$LIB_DIR/pipeline-finalize.sh" "$LIB_DIR/run-summary.sh" "$LIB_DIR/merge-poll.sh" "$LIB_DIR/worker-zone.sh" \
    "$LIB_DIR/manifest-write.sh" "$LIB_DIR/manifest-read.sh" "$workdir/"
  cp "$_ws/linear-api.sh" "$workdir/linear-api.sh"

  local repos_root="$_ws/repos"
  mkdir -p "$repos_root/.ticket-auto/initiatives/_index" \
    "$repos_root/.ticket-auto/initiatives/INIT-1/tickets/CRE-8/planner"
  echo "INIT-1" >"$repos_root/.ticket-auto/initiatives/_index/CRE-8.initiative"
  echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"approved":true,"approval_provenance":"policy"}' \
    >"$repos_root/.ticket-auto/initiatives/INIT-1/tickets/CRE-8/planner/manifest.json"

  local log="$workdir/logs/CRE-8-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-8-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|pr-created|info|{"pr":42,"url":"https://github.com/acme/repo/pull/42","repo":"acme/repo"}
EOF
  LINEAR_API_KEY=fake REPOS_ROOT="$repos_root" PATH="$_ws/bin:$PATH" HOME="$_ws/home" \
    bash "$workdir/pipeline-finalize.sh" "CRE-8" 0 "$log" >/dev/null 2>&1
  local human_count has_provenance
  human_count=$(_count_kind '"kind":"human"' "$workdir/logs/runs.jsonl")
  has_provenance=0
  grep -q '"approval_provenance":"policy"' "$workdir/logs/runs.jsonl" && has_provenance=1
  _teardown
  [ "$human_count" -eq 1 ] && [ "$has_provenance" -eq 1 ]
}

# ── human event from the local manifest (human-cost-evidence D6) ────────────

# _hc_ticket <tid> — a workdir with the lib copies, a ticket manifest under
# $_ws/repos and a two-line log; sets _hc_work, _hc_log, _hc_manifest.
_hc_ticket() {
  local tid="$1"
  _hc_work="$_ws/work"
  mkdir -p "$_hc_work/logs" "$_ws/repos/.ticket-auto/initiatives/_index" \
    "$_ws/repos/.ticket-auto/initiatives/INIT-1/tickets/$tid/planner"
  cp "$LIB_DIR/pipeline-finalize.sh" "$LIB_DIR/run-summary.sh" "$LIB_DIR/merge-poll.sh" "$LIB_DIR/worker-zone.sh" \
    "$LIB_DIR/manifest-write.sh" "$LIB_DIR/manifest-read.sh" "$_hc_work/"
  echo "INIT-1" >"$_ws/repos/.ticket-auto/initiatives/_index/$tid.initiative"
  _hc_manifest="$_ws/repos/.ticket-auto/initiatives/INIT-1/tickets/$tid/planner/manifest.json"
  echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"stage":"Approve"}' >"$_hc_manifest"
  _hc_log="$_hc_work/logs/$tid-pipeline.log"
  printf '%s\n' '2026-09-01T00:00:00Z|META|schema|info|1' \
    "2026-09-01T00:00:01Z|META|run-id|info|{\"run_id\":\"$tid-a\",\"gen\":null,\"trigger\":\"manual\",\"pid\":1}" >"$_hc_log"
}
# _hc_approve <tid> [clear] — a person's approval through the real writers
# (a person's environment: no agent or worker variables), then optionally the
# clear implement-complete does.
_hc_approve() {
  (
    unset CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION
    export REPOS_ROOT="$_ws/repos"
    source "$LIB_DIR/manifest-write.sh"
    set_ticket_approval "$1" true human &&
      set_ticket_approved_plan "$1" '{"type":"simple-fix","id":"'"$(printf 'a%.0s' {1..64})"'","files":[{"path":"simple-fix.md","size":1,"sha256":"'"$(printf 'b%.0s' {1..64})"'"}]}' "Pat Example" &&
      { [ "${2:-}" != clear ] || set_ticket_approval "$1" false; }
  )
}
_hc_finalize() {
  REPOS_ROOT="$_ws/repos" PATH="$_ws/bin:$PATH" HOME="$_ws/home" \
    bash "$_hc_work/pipeline-finalize.sh" "$1" 0 "$_hc_log" >/dev/null 2>&1 || true
}
_hc_human() { jq -c 'select(.kind == "human")' "$_hc_work/logs/runs.jsonl" 2>/dev/null; }

# Spec scenario "No tracker key": approval time, approver and provenance come
# from the manifest; the tracker's counters are null.
test_human_event_from_manifest_without_tracker_key() {
  _setup
  _hc_ticket TKT-21
  _hc_approve TKT-21 || return 1
  unset LINEAR_API_KEY
  _hc_finalize TKT-21
  local h want_at got at
  h=$(_hc_human)
  want_at=$(jq -r '.approved_plan.recorded_at' "$_hc_manifest")
  got=$(jq -c '[.tid, .run_id, .approved_by, .approval_provenance, .approval_state, .human_actions, .comment_words]' <<<"$h")
  at=$(jq -r '.approved_at' <<<"$h")
  _teardown
  [ "$got" = '["TKT-21","TKT-21-a","Pat Example","human","current",null,null]' ] && [ -n "$want_at" ] && [ "$at" = "$want_at" ] || {
    echo "human event: $h (want approved_at $want_at)"
    return 1
  }
}

# A finished run finalizes after implement-complete cleared the approval: the
# event still names it, from last_approval, and says the approval is cleared.
test_human_event_survives_the_approval_clear() {
  _setup
  _hc_ticket TKT-22
  _hc_approve TKT-22 clear || return 1
  unset LINEAR_API_KEY
  local cleared want_at h got
  cleared=$(jq -c '[.approved, .approval_provenance, .approved_plan]' "$_hc_manifest")
  want_at=$(jq -r '.last_approval.at' "$_hc_manifest")
  _hc_finalize TKT-22
  h=$(_hc_human)
  got=$(jq -c '[.approved_by, .approved_at, .approval_provenance, .approval_state, .human_actions]' <<<"$h")
  _teardown
  [ "$cleared" = '[null,null,null]' ] && [ -n "$want_at" ] &&
    [ "$got" = "[\"Pat Example\",\"$want_at\",\"human\",\"cleared\",null]" ] || {
    echo "cleared=$cleared human event: $h"
    return 1
  }
}

# A policy approval has a time and no approver; no approval on record and no
# key writes no human event at all.
test_human_event_policy_approval_and_none() {
  _setup
  _hc_ticket TKT-23
  (
    export REPOS_ROOT="$_ws/repos"
    source "$LIB_DIR/manifest-write.sh"
    set_ticket_approval TKT-23 true policy
  ) || return 1
  unset LINEAR_API_KEY
  _hc_finalize TKT-23
  local got at n
  got=$(_hc_human | jq -c '[.approved_by, .approval_provenance, .approval_state]')
  at=$(_hc_human | jq -r '.approved_at')
  _teardown
  [ "$got" = '[null,"policy","current"]' ] && [[ "$at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || {
    echo "policy: $got at=$at"
    return 1
  }
  _setup
  _hc_ticket TKT-24
  _hc_finalize TKT-24
  n=$(_count_kind '"kind":"human"' "$_hc_work/logs/runs.jsonl")
  _teardown
  [ "$n" -eq 0 ]
}

# With a tracker key the counters are the tracker's, the approval is still the
# manifest's (never the old "approved" label entry), and a failed fetch gives
# null counters, not zeros.
test_human_event_with_tracker_key_keeps_manifest_approval() {
  _setup
  _hc_ticket TKT-25
  _hc_approve TKT-25 || return 1
  {
    echo "get_issue_history() { echo '[{\"id\":\"h1\",\"createdAt\":\"2026-09-01T00:00:05Z\",\"actor\":{\"id\":\"human-1\",\"name\":\"Jane\"},\"botActor\":null,\"addedLabels\":[{\"name\":\"approved\"}]},{\"id\":\"h2\",\"createdAt\":\"2026-09-01T00:00:06Z\",\"actor\":{\"id\":\"bot-1\",\"name\":\"bot\"},\"botActor\":null}]'; }"
    echo "get_comments() { echo '[{\"body\":\"use the v2 API\",\"user\":{\"id\":\"human-1\"}},{\"body\":\"plan posted\",\"user\":{\"id\":\"bot-1\"}}]'; }"
    echo "get_me() { echo '{\"id\":\"bot-1\",\"name\":\"pipeline-bot\"}'; }"
  } >"$_hc_work/linear-api.sh"
  LINEAR_API_KEY=fake _hc_finalize TKT-25
  local got
  got=$(_hc_human | jq -c '[.approved_by, .approval_provenance, .approval_state, .human_actions, .comment_words]')
  _teardown
  [ "$got" = '["Pat Example","human","current",1,4]' ] || {
    echo "with key: $got"
    return 1
  }
  _setup
  _hc_ticket TKT-26
  _hc_approve TKT-26 || return 1
  printf 'get_issue_history() { return 1; }\nget_comments() { echo "not json"; }\nget_me() { return 1; }\n' >"$_hc_work/linear-api.sh"
  LINEAR_API_KEY=fake _hc_finalize TKT-26
  got=$(_hc_human | jq -c '[.approved_by, .human_actions, .comment_words]')
  _teardown
  [ "$got" = '["Pat Example",null,null]' ] || {
    echo "fetch failed: $got"
    return 1
  }
}

# The outcome of a run that ended with a non-zero exit code names a gate-stop
# or an exhaustion only when the current run wrote it: the lines from the last
# META|run-id line on (exit-path.sh's window). A code of an earlier, resolved
# run is not this run's outcome.
_pf_outcome_of() { grep '|META|outcome|info|' "$1" | tail -1 | cut -d'|' -f5-; }

test_outcome_ignores_the_gate_stop_of_an_earlier_run() {
  _setup
  local log="$_ws/logs/CRE-30-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-30-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|gate-stop|fail|EXEC_NO_ARTIFACT
2026-09-01T00:00:03Z|META|outcome|info|stopped: gate-stop EXEC_NO_ARTIFACT
2026-09-02T00:00:01Z|META|run-id|info|{"run_id":"CRE-30-b","gen":null,"trigger":"manual","pid":2}
2026-09-02T00:00:02Z|IMPLEMENT|implement|waiting|working
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-30" 1 "$log" >/dev/null 2>&1 || true
  local got
  got=$(_pf_outcome_of "$log")
  _teardown
  [ "$got" = "stopped: exit 1" ] || {
    echo "outcome: $got" >&2
    return 1
  }
}

test_outcome_names_the_gate_stop_of_the_current_run() {
  _setup
  local log="$_ws/logs/CRE-31-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-31-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|gate-stop|fail|EXEC_NO_ARTIFACT
2026-09-01T00:00:03Z|META|outcome|info|stopped: gate-stop EXEC_NO_ARTIFACT
2026-09-02T00:00:01Z|META|run-id|info|{"run_id":"CRE-31-b","gen":null,"trigger":"manual","pid":2}
2026-09-02T00:00:02Z|META|gate-stop|fail|APPROVAL_REVOKED
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-31" 1 "$log" >/dev/null 2>&1 || true
  local got
  got=$(_pf_outcome_of "$log")
  _teardown
  [ "$got" = "stopped: gate-stop APPROVAL_REVOKED" ] || {
    echo "outcome: $got" >&2
    return 1
  }
}

test_outcome_ignores_the_exhaustion_of_an_earlier_run() {
  _setup
  local log="$_ws/logs/CRE-32-pipeline.log" got="" word
  unset LINEAR_API_KEY
  for word in VERIFY_EXHAUSTED PR_FEEDBACK_EXHAUSTED; do
    cat >"$log" <<EOF
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-32-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|VERIFY|verify|fail|${word} after 3 attempts
2026-09-01T00:00:03Z|META|outcome|info|stopped: ${word}
2026-09-02T00:00:01Z|META|run-id|info|{"run_id":"CRE-32-b","gen":null,"trigger":"manual","pid":2}
2026-09-02T00:00:02Z|IMPLEMENT|implement|waiting|working
EOF
    _finalize "CRE-32" 3 "$log" >/dev/null 2>&1 || true
    got="$got$(_pf_outcome_of "$log");"
  done
  _teardown
  [ "$got" = "stopped: exit 3;stopped: exit 3;" ] || {
    echo "outcomes: $got" >&2
    return 1
  }
}

test_outcome_reads_a_log_without_a_run_id_whole() {
  _setup
  local log="$_ws/logs/CRE-33-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:02Z|META|gate-stop|fail|EXEC_NO_ARTIFACT
2026-09-01T00:00:03Z|IMPLEMENT|implement|waiting|working
EOF
  unset LINEAR_API_KEY
  _finalize "CRE-33" 1 "$log" >/dev/null 2>&1 || true
  local got
  got=$(_pf_outcome_of "$log")
  _teardown
  [ "$got" = "stopped: gate-stop EXEC_NO_ARTIFACT" ] || {
    echo "outcome: $got" >&2
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Dispatcher
# ═══════════════════════════════════════════════════════════════════════════════

FILTER="${1:-}"

for fn in \
  test_held_human_written_for_unreleased_valid_hold \
  test_invalid_human_hold_does_not_park \
  test_released_human_hold_does_not_re_park \
  test_unreleased_human_hold_wins_over_clean_exit_code \
  test_released_human_hold_does_not_block_clean_completion \
  test_gate_held_written_for_unreleased_hold_even_with_clean_exit_code \
  test_resolved_gate_hold_does_not_re_hold_a_clean_completion \
  test_resolved_gate_hold_via_reconcile_clean_does_not_re_hold \
  test_resolved_reapprove_hold_does_not_re_hold \
  test_outcome_remains_last_line \
  test_exactly_one_run_line \
  test_idempotent_rerun_does_not_duplicate_run_event \
  test_no_linear_key_skips_human_event_only \
  test_no_gh_skips_merge_sweep_only \
  test_exit_code_preserved_nonzero \
  test_outcome_ignores_the_gate_stop_of_an_earlier_run \
  test_outcome_names_the_gate_stop_of_the_current_run \
  test_outcome_ignores_the_exhaustion_of_an_earlier_run \
  test_outcome_reads_a_log_without_a_run_id_whole \
  test_full_sequence_with_pr_and_linear_key \
  test_manifest_approval_provenance_read_over_live_fallback \
  test_human_event_from_manifest_without_tracker_key \
  test_human_event_survives_the_approval_clear \
  test_human_event_policy_approval_and_none \
  test_human_event_with_tracker_key_keeps_manifest_approval; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
