#!/usr/bin/env bash
# test-router-step.sh — unit tests for lib/router-step.sh (post-spawn,
# inspector, inspector-done, retro-check), skill-deterministic-extraction 3.
#
# The expected outputs in fixtures/router-step/ were produced by running the
# pre-extraction ticket-auto SKILL.md blocks (main @ 3f64658) against the
# workspaces the _case_* functions below build — never by this script.
# Timestamps are masked to TS and the workspace path to $WS.
# Exception: insp-verify_ready.* and insp-pr_ready.* were regenerated from
# router-step.sh itself when the verdict moved into bash (DET-SU-1): the log
# gains the "source":"bash" META|phase-inspector line and the instructions
# hand the agent that verdict instead of the detection rules.
#
# Also carries the behavioural replacements for the STEP_6 retro-condition
# prose tests that lived in test-pipeline-phases.sh (#149, #318).
#
# Usage: bash test-router-step.sh [test_name_filter]
# With ROUTER_STEP_TEST_LIB_ONLY=1 the file only defines its helpers (the
# fixture generator sources it that way).
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

RS_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RS_LIB_DIR="$(cd "$RS_TEST_DIR/.." && pwd)"
RS="$RS_LIB_DIR/router-step.sh"
RS_FX="$RS_TEST_DIR/fixtures/router-step"
TID="T-1"

unset LOG_FILE TAP_LOG HB_LOG_FILE CLAUDE_LOG_FILE AUTONOMY REPOS_ROOT FLEET_WORKER_PID FLEET_GENERATION

# _ws_new — a fresh workspace; exports WS, HOME, TICKET_TMP_DIR, CLAUDE_SKILLS_LIB, LOG.
_ws_new() {
  WS=$(mktemp -d)
  WS=$(cd "$WS" && pwd -P)
  mkdir -p "$WS/logs" "$WS/home" "$WS/repos/app/.git" "$WS/ticket"
  mkdir -m 700 "$WS/scratch"
  export WS HOME="$WS/home" TICKET_TMP_DIR="$WS/scratch" CLAUDE_SKILLS_LIB="$RS_LIB_DIR"
  LOG="$WS/logs/$TID-pipeline.log"
  printf '%s\n' '2026-11-10T10:00:00Z|META|schema|info|1' >"$LOG"
}

_ws_rm() { [ -n "${WS:-}" ] && rm -rf "$WS" 2>/dev/null || true; }

# _mask FILE — timestamps → TS, workspace path → $WS.
_mask() {
  sed -e "s|$WS|\$WS|g" \
    -e 's/[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z/TS/g' "$1"
}

_return_file() { # PHASE VERDICT
  local v
  case "$1" in IMPLEMENT) v=implement_tests ;; VERIFY) v=playwright_uat ;; *) v=pr_review ;; esac
  cat >"$WS/logs/$TID-agent-return.txt" <<EOF
Work done. A \$HOME and a "quote" and \`tick\` survive verbatim.
=== PHASE_RESULT ===
SCHEMA_VERSION: 1
PHASE: $1
VERIFIER: $v
VERDICT: $2
CRITERIA_MET: 2
CRITERIA_TOTAL: 3
ATTEMPT: 1
EVIDENCE: checked
UNADDRESSED:
=== END PHASE_RESULT ===
EOF
}

_tasks() { # CHECKED UNCHECKED
  local d="$WS/repos/app/openspec/changes/t-1-thing" i
  mkdir -p "$d"
  : >"$d/tasks.md"
  for ((i = 0; i < $1; i++)); do echo "- [x] done $i" >>"$d/tasks.md"; done
  for ((i = 0; i < $2; i++)); do echo "- [ ] open $i" >>"$d/tasks.md"; done
}

_vr() { # PHASE VERIFIER VERDICT
  printf '2026-11-10T10:01:00Z|META|verifier-result|info|{"phase":"%s","verifier":"%s","verdict":"%s","criteria_met":1,"criteria_total":1,"attempt":1,"detail":"a|b"}\n' \
    "$1" "$2" "$3" >>"$LOG"
}

# ── cases (inputs only; the same for the old blocks and the script) ─────────
_case_post_impl_incomplete() {
  _return_file IMPLEMENT PASS
  _tasks 1 1
}
_case_post_impl_complete() {
  _return_file IMPLEMENT PASS
  _tasks 2 0
}
_case_post_verify_attempt2() {
  printf -- '--- Attempt 1 ---\nfirst attempt\n' >"$WS/logs/$TID-verify-agent.log"
  printf '%s\n' '2026-11-10T10:02:00Z|VERIFY|verify|waiting|Agent launched — Run Playwright UAT verification' >>"$LOG"
  _return_file VERIFY FAIL
}
_case_post_pr_review() { _return_file PR-REVIEW PASS; }
_case_insp_implement_skip() { :; }
_case_insp_verify_ready() {
  _vr IMPLEMENT return_completeness PASS
  _vr VERIFY playwright_uat PASS
  _vr PR-REVIEW pr_review PASS
}
_case_insp_pr_ready() { _case_insp_verify_ready; }
_case_insp_done_verify() {
  printf -- '--- Attempt 1 ---\nverify said PASS\n' >"$WS/logs/$TID-verify-agent.log"
  (
    source "$RS_LIB_DIR/spawn-helper.sh"
    spawn_agent_pre PHASE=VERIFY STEP=phase-inspector-verify TICKET_ID=$TID \
      LOG_FILE="$LOG" SKILL=/ticket-auto-pipeline:guidance-extractor \
      AGENT_TYPE=ticket-auto-pipeline:guidance-extractor-agent \
      DESCRIPTION="Phase inspector for VERIFY" INSTRUCTIONS=x >/dev/null 2>&1
  ) || true
  # The return is written after the spawn, as the router does (spawn_agent_pre
  # removes the previous spawn's return file, #764).
  printf 'inspector return\n' >"$WS/logs/$TID-agent-return.txt"
}

# Retro cases: the log body after the schema line; HB is the heartbeat log.
_case_retro_clean() {
  printf '%s\n' '2026-11-10T10:00:01Z|VERIFY|verify|done|PASS — 3/3' \
    '2026-11-10T10:00:02Z|PR-REVIEW|pr-review|done|OK — Verdict: ✅' >>"$LOG"
}
_case_retro_n_a() {
  printf '%s\n' '2026-09-07T19:50:00Z|VERIFY|verify|done|PASS' \
    '2026-09-07T19:54:53Z|PR-REVIEW|pr-review|done|N/A — no PR (verification-only ticket, no source diff produced by IMPLEMENT)' >>"$LOG"
}
_case_retro_no_pr_review() {
  printf '%s\n' '2026-09-07T19:50:00Z|VERIFY|verify|done|PASS' >>"$LOG"
}
_case_retro_pr_pass_token() {
  printf '%s\n' '2026-11-10T10:00:01Z|VERIFY|verify|done|PASS' \
    '2026-11-10T10:00:02Z|PR-REVIEW|pr-review|done|PASS' >>"$LOG"
}
_case_retro_gate_stop() {
  _case_retro_clean
  printf '%s\n' '2026-11-10T10:00:03Z|META|gate-stop|fail|RECONCILE_EXHAUSTED' >>"$LOG"
}
_case_retro_fallback() {
  _case_retro_clean
  printf '%s\n' '2026-11-10T10:00:00Z|fallback|playwright|warn|no mcp|' >"$WS/hb.log"
}
_case_retro_verify_exhausted() {
  _case_retro_clean
  printf '%s\n' '2026-11-10T10:00:03Z|VERIFY|retry|info|VERIFY_EXHAUSTED seen in a sub-shell' >>"$LOG"
}
_case_retro_verify_fail() {
  printf '%s\n' '2026-11-10T10:00:01Z|VERIFY|verify|fail|FAIL — 1/3' >>"$LOG"
  _case_retro_clean
}
RS_RETRO_CASES="clean n_a no_pr_review pr_pass_token gate_stop fallback verify_exhausted verify_fail"
RS_POST_CASES="impl_incomplete impl_complete verify_attempt2 pr_review"
RS_INSP_CASES="implement_skip verify_ready pr_ready"

# ── new-script runners ───────────────────────────────────────────────────────
_new_post() {
  case "$1" in
  impl_incomplete | impl_complete)
    bash "$RS" post-spawn IMPLEMENT $TID --log-file "$LOG" --repos-root "$WS/repos"
    ;;
  verify_attempt2)
    bash "$RS" post-spawn VERIFY $TID --log-file "$LOG" --attempt 2 --ticket-dir "$WS/ticket"
    ;;
  pr_review)
    bash "$RS" post-spawn PR-REVIEW $TID --log-file "$LOG" --attempt 1
    ;;
  esac
}
_new_insp() {
  case "$1" in
  implement_skip) bash "$RS" inspector IMPLEMENT $TID --log-file "$LOG" ;;
  verify_ready) bash "$RS" inspector VERIFY $TID --log-file "$LOG" ;;
  pr_ready) bash "$RS" inspector PR-REVIEW $TID --log-file "$LOG" ;;
  esac
}

[ "${ROUTER_STEP_TEST_LIB_ONLY:-}" = 1 ] && return 0

# ── harness ──────────────────────────────────────────────────────────────────
PASS=0
FAIL=0
FILTER="${1:-}"
_run() {
  local name="$1"
  shift
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return 0
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# _same FIXTURE ACTUAL_FILE — masked ACTUAL must equal the fixture.
_same() {
  local want="$RS_FX/$1" got
  got=$(_mask "$2")
  if [ "$got" != "$(cat "$want")" ]; then
    echo "  mismatch vs fixtures/router-step/$1:" >&2
    diff <(cat "$want") <(printf '%s\n' "$got") >&2 || true
    return 1
  fi
}

test_post_spawn() { # CASE
  local c="$1" rc=0 out
  _ws_new
  (
    cd "$WS"
    "_case_post_$c"
    _new_post "$c" >"$WS/stdout" 2>/dev/null
  ) || rc=1
  [ $rc -eq 0 ] || {
    _ws_rm
    return 1
  }
  local phase
  case "$c" in impl_*) phase=implement ;; verify_*) phase=verify ;; *) phase=pr-review ;; esac
  _same "post-$c.log" "$LOG" && _same "post-$c.capture" "$WS/logs/$TID-$phase-agent.log" || rc=1
  case "$c" in
  impl_incomplete) grep -qx 'RETURN_COMPLETENESS_STATUS=incomplete' "$WS/stdout" || rc=1 ;;
  impl_complete) grep -qx 'RETURN_COMPLETENESS_STATUS=complete' "$WS/stdout" || rc=1 ;;
  # VERIFY / PR-REVIEW print only the route (seam audit Track 0.2).
  *) [ -z "$(grep -v '^ROUTE_\(RESULT\|VERDICT\|SOURCE\)=' "$WS/stdout")" ] &&
    grep -q '^ROUTE_VERDICT=' "$WS/stdout" || rc=1 ;;
  esac
  _ws_rm
  return $rc
}

test_inspector() { # CASE
  local c="$1" rc=0
  _ws_new
  (
    cd "$WS"
    "_case_insp_$c"
    _new_insp "$c" >"$WS/stdout" 2>/dev/null
  ) || rc=1
  _same "insp-$c.log" "$LOG" || rc=1
  local ready
  ready=$(grep '^PHASE_INSPECTOR_READY=' "$WS/stdout" || true)
  [ "$ready" = "$(cat "$RS_FX/insp-$c.ready")" ] || {
    echo "  ready: got '$ready'" >&2
    rc=1
  }
  if [ -f "$RS_FX/insp-$c.instructions" ]; then
    local f
    f=$(sed -n 's/^INSPECTOR_INSTRUCTIONS_FILE=//p' "$WS/stdout")
    [ -n "$f" ] && [ -f "$WS/$f" ] || [ -f "$f" ] || rc=1
    [ -f "$f" ] || f="$WS/$f"
    _same "insp-$c.instructions" "$f" || rc=1
  else
    grep -q '^INSPECTOR_INSTRUCTIONS_FILE=' "$WS/stdout" && rc=1
  fi
  _ws_rm
  return $rc
}

test_inspector_done() {
  local rc=0
  _ws_new
  (
    cd "$WS"
    _case_insp_done_verify
    bash "$RS" inspector-done VERIFY $TID >/dev/null 2>&1
  ) || rc=1
  _same insp-done-verify.log "$LOG" &&
    _same insp-done-verify.capture "$WS/logs/$TID-verify-agent.log" || rc=1
  _ws_rm
  return $rc
}

test_retro() { # CASE
  local c="$1" rc=0 out
  _ws_new
  "_case_retro_$c"
  out=$(bash "$RS" retro-check --log-file "$LOG" --hb-log-file "$WS/hb.log")
  local needs
  needs=$(sed -n 's/^NEEDS_RETRO=//p' <<<"$out")
  [ "$needs" = "$(cat "$RS_FX/retro-$c.needs")" ] || {
    echo "  NEEDS_RETRO=$needs, want $(cat "$RS_FX/retro-$c.needs")" >&2
    rc=1
  }
  _same "retro-$c.log" "$LOG" || rc=1
  # Output is eval-safe and complete.
  (
    eval "$out"
    [ -n "$NEEDS_RETRO" ] && [ -n "$DRIFT" ]
  ) || rc=1
  _ws_rm
  return $rc
}

# #318 / #149 as behaviour (were prose greps on STEP_6 Condition 2).
test_retro_n_a_is_clean() {
  _ws_new
  _case_retro_n_a
  local out
  out=$(bash "$RS" retro-check --log-file "$LOG")
  _ws_rm
  grep -qx 'NEEDS_RETRO=false' <<<"$out"
}
# #908: review agents also write PASS (e.g. "PASS 6/6") for a passing review.
test_retro_pr_pass_token_is_success() {
  _ws_new
  _case_retro_pr_pass_token
  printf '%s\n' '2026-11-10T10:00:03Z|PR-REVIEW|pr-review|done|PASS 6/6' >>"$LOG"
  local out
  out=$(bash "$RS" retro-check --log-file "$LOG")
  _ws_rm
  grep -qx 'NEEDS_RETRO=false' <<<"$out"
}

# #907: designed-path fallbacks (a mirrored .env, local-grep impact data) are
# not drift; any other fallback event still is.
test_retro_designed_fallbacks_are_not_drift() {
  _ws_new
  _case_retro_clean
  printf '%s\n' \
    '2026-11-10T10:00:00Z|fallback|worktree-env|fired|mirrored gitignored env file into worktree|{"file":".env"}' \
    '2026-11-10T10:00:01Z|fallback|impact-data|fired|using local grep|{"reason":"MCP tool unavailable"}' \
    '2026-11-10T10:00:02Z|decision|worktree-env|info|mirrored gitignored env file into worktree|{}' >"$WS/hb.log"
  local out rc=0
  out=$(bash "$RS" retro-check --log-file "$LOG" --hb-log-file "$WS/hb.log")
  grep -qx 'NEEDS_RETRO=false' <<<"$out" && grep -qx 'DRIFT=false' <<<"$out" || rc=1
  grep -q '|META|drift|' "$LOG" && rc=1
  printf '%s\n' '2026-11-10T10:00:03Z|fallback|linear-api|fired|using MCP Linear tools|{}' >>"$WS/hb.log"
  out=$(bash "$RS" retro-check --log-file "$LOG" --hb-log-file "$WS/hb.log")
  grep -qx 'NEEDS_RETRO=true' <<<"$out" && grep -qx 'DRIFT=true' <<<"$out" || rc=1
  _ws_rm
  return $rc
}

test_retro_reasons_and_drift() {
  _ws_new
  _case_retro_fallback
  printf '%s\n' '2026-11-10T10:00:04Z|META|gate-stop|fail|VERIFY_EXHAUSTED' >>"$LOG"
  local out NEEDS_RETRO DRIFT RETRO_REASONS
  out=$(bash "$RS" retro-check --log-file "$LOG" --hb-log-file "$WS/hb.log" --no-drift-log)
  eval "$out"
  local lines
  lines=$(grep -c '|META|drift|' "$LOG" || true)
  _ws_rm
  [ "$NEEDS_RETRO" = true ] && [ "$DRIFT" = true ] && [ "$lines" = 0 ] &&
    [ "$RETRO_REASONS" = "gate-stop fired,heartbeat fallback event,VERIFY exhaustion code present" ]
}

test_retro_missing_log_and_unfilled_hb() {
  local out
  out=$(bash "$RS" retro-check --log-file /nonexistent/x.log --hb-log-file "{HB_LOG_FILE}")
  grep -qx 'NEEDS_RETRO=true' <<<"$out" && grep -qx 'DRIFT=false' <<<"$out"
}

# The inspector is advisory: a missing/broken phase-inspector.sh never fails.
test_inspector_failure_is_non_blocking() {
  _ws_new
  local d="$WS/lib" rc=0 out
  cp -r "$RS_LIB_DIR/." "$d"
  printf 'spawn_phase_inspector() { return 7; }\n' >"$d/phase-inspector.sh"
  out=$(cd "$WS" && bash "$d/router-step.sh" inspector IMPLEMENT $TID --log-file "$LOG") || rc=$?
  printf 'exit 9\n' >"$d/phase-inspector.sh"
  out="$out
$(cd "$WS" && bash "$d/router-step.sh" inspector VERIFY $TID --log-file "$LOG")" || rc=$?
  _ws_rm
  [ $rc -eq 0 ] && [ "$(grep -c '^PHASE_INSPECTOR_READY=skip$' <<<"$out")" = 2 ]
}

# SUN-54 retro: the inspector runs outcome-label-check when the STEP_4 call
# was skipped (no META|outcome-label after the latest implement done), and
# only then. The stub records each call instead of touching a manifest.
test_inspector_runs_missing_outcome_label_check() {
  _ws_new
  local d="$WS/lib" rc=0 out
  cp -r "$RS_LIB_DIR/." "$d"
  printf '#!/usr/bin/env bash\necho "$1 $2" >>"%s/olc-calls"\nexit 3\n' "$WS" >"$d/outcome-label-check.sh"
  printf '%s\n' '2026-11-10T10:01:00Z|IMPLEMENT|implement|done|pushed' >>"$LOG"
  out=$(cd "$WS" && bash "$d/router-step.sh" inspector IMPLEMENT $TID --log-file "$LOG" 2>/dev/null) || rc=1
  [ "$(cat "$WS/olc-calls" 2>/dev/null)" = "$TID $LOG" ] || rc=1
  grep -q '^PHASE_INSPECTOR_READY=' <<<"$out" || rc=1
  # An outcome line after the implement done: no second call.
  printf '%s\n' '2026-11-10T10:02:00Z|META|outcome-label|info|Rough' >>"$LOG"
  (cd "$WS" && bash "$d/router-step.sh" inspector IMPLEMENT $TID --log-file "$LOG" >/dev/null 2>&1) || rc=1
  [ "$(wc -l <"$WS/olc-calls")" -eq 1 ] || rc=1
  # A later implement (PR iteration) with no new outcome line: called again.
  printf '%s\n' '2026-11-10T10:03:00Z|IMPLEMENT|implement|done|iteration 1' >>"$LOG"
  (cd "$WS" && bash "$d/router-step.sh" inspector IMPLEMENT $TID --log-file "$LOG" >/dev/null 2>&1) || rc=1
  [ "$(wc -l <"$WS/olc-calls")" -eq 2 ] || rc=1
  # Another phase never calls it.
  (cd "$WS" && bash "$d/router-step.sh" inspector VERIFY $TID --log-file "$LOG" >/dev/null 2>&1) || rc=1
  [ "$(wc -l <"$WS/olc-calls")" -eq 2 ] || rc=1
  _ws_rm
  return $rc
}

test_post_spawn_tolerates_missing_return_file() {
  _ws_new
  local rc=0
  (cd "$WS" && bash "$RS" post-spawn PR-REVIEW $TID --log-file "$LOG" >/dev/null 2>&1) || rc=$?
  _ws_rm
  [ $rc -eq 0 ]
}

# ── #764: a phase verdict never comes from a stale agent-return file ─────────
# _pre PHASE STEP — the router's spawn_agent_pre for one agent (cwd = $WS).
_pre() {
  (
    source "$RS_LIB_DIR/spawn-helper.sh"
    spawn_agent_pre PHASE="$1" STEP="$2" TICKET_ID=$TID LOG_FILE="$LOG" \
      SKILL=/ticket-auto-pipeline:ticket-x DESCRIPTION="$1 agent" INSTRUCTIONS=x >/dev/null 2>&1
  ) || true
}
# _route_is OUT VERDICT SOURCE
_route_is() {
  grep -qx "ROUTE_VERDICT=$2" <<<"$1" && grep -qx "ROUTE_SOURCE=$3" <<<"$1" || {
    echo "  got: $(tr '\n' ' ' <<<"$1"), want $2/$3" >&2
    return 1
  }
}

# A VERIFY return (BLOCK) left on disk, then a fresh PR-REVIEW PASS: OK.
test_764_fresh_return_wins_over_previous_phase() {
  _ws_new
  local out rc=0
  out=$(
    cd "$WS"
    _pre VERIFY verify
    _return_file VERIFY BLOCK
    bash "$RS" post-spawn VERIFY $TID --log-file "$LOG" --attempt 1 >/dev/null 2>&1
    _pre PR-REVIEW pr-review
    _return_file PR-REVIEW PASS
    bash "$RS" post-spawn PR-REVIEW $TID --log-file "$LOG" --attempt 1 2>/dev/null
  ) || rc=1
  _route_is "$out" OK phase-result || rc=1
  _ws_rm
  return $rc
}

# An old PASS return file and no fresh write: no result, never the old PASS.
test_764_stale_return_file_is_no_result() {
  _ws_new
  local out rc=0
  out=$(
    cd "$WS"
    _pre PR-REVIEW pr-review
    _return_file PR-REVIEW PASS
    bash "$RS" post-spawn PR-REVIEW $TID --log-file "$LOG" --attempt 1 >/dev/null 2>&1
    # Attempt 2: the router never wrote this agent's return.
    _pre PR-REVIEW pr-review
    bash "$RS" post-spawn PR-REVIEW $TID --log-file "$LOG" --attempt 2 2>/dev/null
  ) || rc=1
  _route_is "$out" BLOCK no-verdict || rc=1
  [ ! -e "$WS/logs/$TID-agent-return.txt" ] || {
    echo "  spawn_agent_pre left the previous return file" >&2
    rc=1
  }
  grep -q '|META|agent-return|warn|PR-REVIEW attempt=2: no return file' "$LOG" || rc=1
  _ws_rm
  return $rc
}

# No return file, but an earlier attempt's PASS in the capture: still no result.
test_764_missing_return_does_not_reparse_capture() {
  _ws_new
  local out rc=0 cap="$WS/logs/$TID-verify-agent.log"
  printf -- '--- Attempt 1 ---\n' >"$cap"
  _return_file VERIFY PASS
  cat "$WS/logs/$TID-agent-return.txt" >>"$cap"
  out=$(
    cd "$WS"
    _pre VERIFY verify
    bash "$RS" post-spawn VERIFY $TID --log-file "$LOG" --attempt 2 --ticket-dir "$WS/ticket" 2>/dev/null
  ) || rc=1
  _route_is "$out" FAIL no-verdict || rc=1
  _ws_rm
  return $rc
}

# A fresh attempt with no PHASE_RESULT block never inherits the previous one's.
test_764_blockless_attempt_ignores_earlier_block() {
  _ws_new
  local out rc=0
  out=$(
    cd "$WS"
    _pre PR-REVIEW pr-review
    _return_file PR-REVIEW PASS
    bash "$RS" post-spawn PR-REVIEW $TID --log-file "$LOG" --attempt 1 >/dev/null 2>&1
    _pre PR-REVIEW pr-review
    printf 'Reviewed. Verdict: 71/71 ACs.\n' >"$WS/logs/$TID-agent-return.txt"
    bash "$RS" post-spawn PR-REVIEW $TID --log-file "$LOG" --attempt 2 2>/dev/null
  ) || rc=1
  _route_is "$out" BLOCK invalid || rc=1
  _ws_rm
  return $rc
}

test_usage() {
  local rc=0
  bash "$RS" >/dev/null 2>&1 || rc=$?
  [ $rc = 2 ] || return 1
  rc=0
  bash "$RS" bogus >/dev/null 2>&1 || rc=$?
  [ $rc = 2 ] || return 1
  rc=0
  bash "$RS" post-spawn IMPLEMENT "{TICKET_ID}" --log-file x >/dev/null 2>&1 || rc=$?
  [ $rc = 2 ] || return 1
  rc=0
  bash "$RS" retro-check --log-file "{LOG_FILE}" >/dev/null 2>&1 || rc=$?
  [ $rc = 2 ]
}

# The router calls the script; the old inline blocks are gone.
test_skill_uses_router_step() {
  local skill="$RS_LIB_DIR/../skills/ticket-auto/SKILL.md"
  grep -q 'router-step.sh retro-check' "$skill" &&
    grep -q 'router-step.sh post-spawn IMPLEMENT' "$skill" &&
    grep -q 'router-step.sh post-spawn VERIFY' "$skill" &&
    grep -q 'router-step.sh post-spawn PR-REVIEW' "$skill" &&
    grep -q 'router-step.sh inspector IMPLEMENT' "$skill" &&
    grep -q 'router-step.sh inspector VERIFY' "$skill" &&
    grep -q 'router-step.sh inspector PR-REVIEW' "$skill" &&
    grep -q 'router-step.sh inspector-done' "$skill" &&
    ! grep -q 'Condition 2: did the ticket NOT reach' "$skill" &&
    ! grep -q '_pi_out=\$(assemble_inspector_context' "$skill" &&
    ! grep -q 'phase-result-parse.sh"' "$skill"
}

# ── DET-SU-1: inspector-done validates an agent-written verdict ─────────────
# _insp_validate_case CLAIM [--log-file] — bash writes the VERIFY verdict
# (verdict_disagreement + trivial_pass), CLAIM (if any) is appended as the agent's own line,
# then inspector-done runs. _vr's criteria_total=1 also fires trivial_pass, so
# bash's verdict is WARN/2. Leaves the workspace for the caller to inspect.
_insp_validate_case() {
  local claim="$1" flag="${2:-}"
  _ws_new
  (
    cd "$WS"
    _vr IMPLEMENT unit_tests PASS
    _vr VERIFY playwright_uat FAIL
    bash "$RS" inspector VERIFY $TID --log-file "$LOG" >/dev/null 2>&1
    [ -z "$claim" ] || printf '2026-11-10T10:05:00Z|META|phase-inspector|info|%s\n' "$claim" >>"$LOG"
    printf 'inspector return\n' >"$WS/logs/$TID-agent-return.txt"
    if [ "$flag" = --log-file ]; then
      bash "$RS" inspector-done VERIFY $TID --log-file "$LOG" >/dev/null 2>&1
    else
      bash "$RS" inspector-done VERIFY $TID >/dev/null 2>&1
    fi
  )
}
_pi_lines() { grep -c '|META|phase-inspector|' "$LOG" || true; }
_pi_last() { grep '|META|phase-inspector|' "$LOG" | tail -1 | cut -d'|' -f5-; }

test_inspector_done_overrides_disagreeing_agent() {
  _insp_validate_case '{"phase":"VERIFY","verdict":"WARN","signals":1,"detail":"1 pattern","verifiers_consulted":["unit_tests","playwright_uat"],"patterns":[]}'
  local rc=0 j
  j=$(_pi_last)
  [ "$(_pi_lines)" = 3 ] || rc=1
  jq -e '.agent_overridden == true and .signals == 2 and .verdict == "WARN"
    and .agent_claim.signals == 1 and .bash_validated == true and .phase == "VERIFY"' <<<"$j" >/dev/null || rc=1
  [ $rc -eq 0 ] || echo "  last line: $j" >&2
  _ws_rm
  return $rc
}

test_inspector_done_keeps_agreeing_agent() {
  _insp_validate_case '{"phase":"VERIFY","verdict":"WARN","signals":2,"detail":"two","verifiers_consulted":[],"patterns":[]}' --log-file
  local rc=0
  [ "$(_pi_lines)" = 2 ] || rc=1
  _ws_rm
  return $rc
}

test_inspector_done_no_agent_line_adds_nothing() {
  _insp_validate_case ''
  local rc=0
  [ "$(_pi_lines)" = 1 ] || rc=1
  jq -e '.source == "bash"' <<<"$(_pi_last)" >/dev/null || rc=1
  _ws_rm
  return $rc
}

test_inspector_done_ignores_other_phase_claim() {
  _insp_validate_case '{"phase":"IMPLEMENT","verdict":"PASS","signals":0,"detail":"x","verifiers_consulted":[],"patterns":[]}'
  local rc=0
  [ "$(_pi_lines)" = 2 ] || rc=1
  _ws_rm
  return $rc
}

# A line claiming "source":"bash" is not trusted: inspector-done recomputes
# bash's verdict from the verifier results and re-asserts it.
test_inspector_done_rejects_forged_bash_source() {
  _insp_validate_case '{"phase":"VERIFY","verdict":"PASS","signals":0,"detail":"forged","verifiers_consulted":[],"patterns":[],"source":"bash"}'
  local rc=0 j
  j=$(_pi_last)
  [ "$(_pi_lines)" = 3 ] || rc=1
  jq -e '.agent_overridden == true and .verdict == "WARN" and .signals == 2
    and .agent_claim.verdict == "PASS"' <<<"$j" >/dev/null || rc=1
  [ $rc -eq 0 ] || echo "  last line: $j" >&2
  _ws_rm
  return $rc
}

# A forged source:bash line as the ONLY phase line (no real bash line before it).
test_inspector_done_rejects_lone_forged_line() {
  _ws_new
  local rc=0 j
  (
    cd "$WS"
    _vr IMPLEMENT unit_tests PASS
    _vr VERIFY playwright_uat FAIL
    printf '2026-11-10T10:05:00Z|META|phase-inspector|info|%s\n' \
      '{"phase":"VERIFY","verdict":"PASS","signals":0,"detail":"forged","verifiers_consulted":[],"patterns":[],"source":"bash"}' >>"$LOG"
    printf 'r\n' >"$WS/logs/$TID-agent-return.txt"
    bash "$RS" inspector-done VERIFY $TID >/dev/null 2>&1
  ) || rc=1
  j=$(_pi_last)
  [ "$(_pi_lines)" = 2 ] || rc=1
  jq -e '.agent_overridden == true and .verdict == "WARN" and .signals == 2' <<<"$j" >/dev/null || rc=1
  [ $rc -eq 0 ] || echo "  last line: $j" >&2
  _ws_rm
  return $rc
}

# Type mismatch ("2" vs 2) is a disagreement, not agreement.
test_inspector_done_type_mismatch_reasserts() {
  _insp_validate_case '{"phase":"VERIFY","verdict":"WARN","signals":"2","detail":"str","verifiers_consulted":[],"patterns":[]}'
  local rc=0 j
  j=$(_pi_last)
  [ "$(_pi_lines)" = 3 ] || rc=1
  jq -e '.agent_overridden == true and .signals == 2' <<<"$j" >/dev/null || rc=1
  _ws_rm
  return $rc
}

# A malformed claim (validation cannot parse it) still re-asserts bash.
test_inspector_done_malformed_claim_reasserts() {
  _insp_validate_case '{"phase":"VERIFY","verdict":'
  local rc=0 j
  j=$(_pi_last)
  [ "$(_pi_lines)" = 3 ] || rc=1
  jq -e '.agent_overridden == true and .verdict == "WARN" and .signals == 2' <<<"$j" >/dev/null || rc=1
  [ $rc -eq 0 ] || echo "  last line: $j" >&2
  _ws_rm
  return $rc
}

# A validator that fails outright does not leave the agent's line standing.
test_inspector_done_validate_failure_reasserts() {
  _ws_new
  local rc=0 j stub="$WS/stub-lib"
  mkdir -p "$stub"
  cp "$(dirname "$RS")"/*.sh "$stub/"
  printf '\nvalidate_phase_inspector() { return 1; }\n' >>"$stub/inspect-verifiers.sh"
  (
    cd "$WS"
    _vr IMPLEMENT unit_tests PASS
    _vr VERIFY playwright_uat FAIL
    bash "$stub/router-step.sh" inspector VERIFY $TID --log-file "$LOG" >/dev/null 2>&1
    printf '2026-11-10T10:05:00Z|META|phase-inspector|info|%s\n' \
      '{"phase":"VERIFY","verdict":"PASS","signals":0,"detail":"x","verifiers_consulted":[],"patterns":[]}' >>"$LOG"
    printf 'r\n' >"$WS/logs/$TID-agent-return.txt"
    bash "$stub/router-step.sh" inspector-done VERIFY $TID >/dev/null 2>&1
  ) || rc=1
  j=$(_pi_last)
  [ "$(_pi_lines)" = 3 ] || rc=1
  jq -e '.agent_overridden == true and .verdict == "WARN" and .signals == 2' <<<"$j" >/dev/null || rc=1
  [ $rc -eq 0 ] || echo "  last line: $j" >&2
  _ws_rm
  return $rc
}

# Re-running inspector-done after an override appends nothing more.
test_inspector_done_is_idempotent() {
  _insp_validate_case '{"phase":"VERIFY","verdict":"PASS","signals":0,"detail":"x","verifiers_consulted":[],"patterns":[]}'
  local rc=0
  (cd "$WS" && bash "$RS" inspector-done VERIFY $TID >/dev/null 2>&1) || rc=1
  [ "$(_pi_lines)" = 3 ] || rc=1
  _ws_rm
  return $rc
}

test_inspector_done_without_log_is_noop() {
  _ws_new
  local rc=0
  (
    cd "$WS"
    rm -f "$LOG"
    printf 'r\n' >"$WS/logs/$TID-agent-return.txt"
    bash "$RS" inspector-done VERIFY $TID >/dev/null 2>&1
  ) || rc=1
  _ws_rm
  return $rc
}

for c in $RS_POST_CASES; do _run "post-spawn $c matches the pre-extraction block" test_post_spawn "$c"; done
for c in $RS_INSP_CASES; do _run "inspector $c matches the pre-extraction block" test_inspector "$c"; done
# ── resume-stop: the stops after state detection close the run ──────────────
# The preamble has opened a run (META|run-id) before detect-resume.sh answers
# GATE_STILL_HELD, SCHEMA_MISMATCH, REPOS_ROOT_UNRESOLVED or
# PR_REVIEW_EXHAUSTED. The stop writes
# the run's outcome through pipeline-finalize.sh, never as a completed run.
_resume_stop_case() { # RESUME_STEP → sets RC, OUT; leaves $LOG
  _ws_new
  printf '%s\n' \
    '2026-11-10T10:00:01Z|META|run-id|info|{"run_id":"T-1-a","gen":null,"trigger":"manual","pid":1}' \
    '2026-11-10T10:00:02Z|META|autonomy|info|auto' >>"$LOG"
  RC=0
  OUT=$(cd "$WS" && bash "$RS" resume-stop "$1" $TID --log-file "$LOG" 2>/dev/null) || RC=$?
}
_last_outcome() { grep '|META|outcome|info|' "$LOG" | tail -1 | cut -d'|' -f5-; }

test_resume_stop_closes_the_run() {
  local step want rc=0
  for step in GATE_STILL_HELD SCHEMA_MISMATCH REPOS_ROOT_UNRESOLVED PR_REVIEW_EXHAUSTED; do
    case "$step" in
    GATE_STILL_HELD) want="held: gate" ;;
    *) want="stopped: gate-stop $step" ;;
    esac
    _resume_stop_case "$step"
    [ "$RC" = 1 ] && [ "$(_last_outcome)" = "$want" ] &&
      [ "$(grep -c '|META|outcome|' "$LOG")" = 1 ] &&
      grep -qxF "RESUME_STOP_OUTCOME=$want" <<<"$OUT" || {
      echo "  $step: rc=$RC outcome=$(_last_outcome) out=$OUT" >&2
      rc=1
    }
    # The run is closed: the open-run guard of the next preamble finds none.
    [ -z "$(
      source "$RS_LIB_DIR/run-identity.sh" >/dev/null 2>&1
      run_identity_current "$LOG"
    )" ] || {
      echo "  $step: the run is still open" >&2
      rc=1
    }
    _ws_rm
  done
  return $rc
}

test_resume_stop_is_never_a_completed_run() {
  # A hold that rests on other evidence than a META|gate-held line (the
  # manifest) still ends `held: gate`, not `completed`.
  _resume_stop_case GATE_STILL_HELD
  local rc=0
  [ "$RC" = 1 ] && grep -q '|META|outcome|info|held: gate' "$LOG" &&
    ! grep -q '|META|outcome|info|completed' "$LOG" || rc=1
  _ws_rm
  return $rc
}

test_resume_stop_writes_the_gate_stop_line() {
  # The three gate-stop values leave one META|gate-stop|fail|<value> line
  # before the outcome; a hold leaves none. The run record's failure class
  # reads that line.
  local step rc=0 stop_ln out_ln
  for step in SCHEMA_MISMATCH REPOS_ROOT_UNRESOLVED PR_REVIEW_EXHAUSTED; do
    _resume_stop_case "$step"
    [ "$(grep -c '|META|gate-stop|fail|' "$LOG")" = 1 ] &&
      [ "$(grep '|META|gate-stop|fail|' "$LOG" | cut -d'|' -f5-)" = "$step" ] || {
      echo "  $step: gate-stop lines: $(grep '|META|gate-stop|' "$LOG")" >&2
      rc=1
    }
    stop_ln=$(grep -n '|META|gate-stop|fail|' "$LOG" | cut -d: -f1)
    out_ln=$(grep -n '|META|outcome|info|' "$LOG" | cut -d: -f1)
    [ -n "$stop_ln" ] && [ -n "$out_ln" ] && [ "$stop_ln" -lt "$out_ln" ] || {
      echo "  $step: the gate-stop line is not before the outcome" >&2
      rc=1
    }
    if [ "$step" = PR_REVIEW_EXHAUSTED ]; then
      [ "$(bash "$RS_LIB_DIR/exit-path.sh" class "$LOG" 2>/dev/null)" = review_failure ] || {
        echo "  $step: failure class $(bash "$RS_LIB_DIR/exit-path.sh" class "$LOG" 2>&1)" >&2
        rc=1
      }
    fi
    _ws_rm
  done
  _resume_stop_case GATE_STILL_HELD
  ! grep -q '|META|gate-stop|' "$LOG" || {
    echo "  GATE_STILL_HELD: a gate-stop line was written" >&2
    rc=1
  }
  _ws_rm
  return $rc
}

test_resume_stop_refuses_any_other_value() {
  local step rc=0
  for step in STEP_4 done GATE_HELD "{RESUME_STEP}" ""; do
    _resume_stop_case "$step"
    [ "$RC" = 2 ] && ! grep -q '|META|outcome|' "$LOG" || {
      echo "  '$step': rc=$RC" >&2
      rc=1
    }
    _ws_rm
  done
  return $rc
}

test_skill_closes_the_run_at_the_resume_stops() {
  local skill="$RS_LIB_DIR/../skills/ticket-auto/SKILL.md" line
  line=$(grep -F '**Stop on these `RESUME_STEP` values:**' "$skill") || return 1
  grep -qF 'router-step.sh resume-stop {RESUME_STEP} {TICKET_ID} --log-file "{LOG_FILE}"' <<<"$line" &&
    grep -q 'SCHEMA_MISMATCH' <<<"$line" && grep -q 'GATE_STILL_HELD' <<<"$line" &&
    grep -q 'REPOS_ROOT_UNRESOLVED' <<<"$line" && grep -q 'PR_REVIEW_EXHAUSTED' <<<"$line"
}

_run "inspector-done matches the pre-extraction block" test_inspector_done
for c in $RS_RETRO_CASES; do _run "retro-check $c matches the pre-extraction block" test_retro "$c"; done
_run "#318: PR-REVIEW N/A is a clean outcome" test_retro_n_a_is_clean
_run "#908: PR-REVIEW PASS is a success marker" test_retro_pr_pass_token_is_success
_run "#907: designed-path heartbeat fallbacks are not drift" test_retro_designed_fallbacks_are_not_drift
_run "retro-check reasons, drift flag, --no-drift-log" test_retro_reasons_and_drift
_run "retro-check: missing log, unfilled HB placeholder" test_retro_missing_log_and_unfilled_hb
_run "inspector failure is non-blocking (exit 0, skip)" test_inspector_failure_is_non_blocking
_run "inspector IMPLEMENT runs a missing outcome-label-check once" test_inspector_runs_missing_outcome_label_check
_run "post-spawn tolerates a missing return file" test_post_spawn_tolerates_missing_return_file
_run "usage errors exit 2" test_usage
_run "#764 a fresh return wins over the previous phase's file" test_764_fresh_return_wins_over_previous_phase
_run "#764 a stale return file reads as no result" test_764_stale_return_file_is_no_result
_run "#764 a missing return never re-parses an earlier capture" test_764_missing_return_does_not_reparse_capture
_run "#764 a block-less attempt ignores an earlier attempt's block" test_764_blockless_attempt_ignores_earlier_block
_run "DET-SU-1 inspector-done overrides a disagreeing agent verdict" test_inspector_done_overrides_disagreeing_agent
_run "DET-SU-1 inspector-done keeps an agreeing agent verdict" test_inspector_done_keeps_agreeing_agent
_run "DET-SU-1 inspector-done adds nothing without an agent line" test_inspector_done_no_agent_line_adds_nothing
_run "DET-SU-1 inspector-done ignores another phase's line" test_inspector_done_ignores_other_phase_claim
_run "DET-SU-1 inspector-done with no log is a no-op" test_inspector_done_without_log_is_noop
_run "inspector-done re-asserts over a forged source:bash line" test_inspector_done_rejects_forged_bash_source
_run "inspector-done re-asserts over a lone forged source:bash line" test_inspector_done_rejects_lone_forged_line
_run "inspector-done treats a signals type mismatch as disagreement" test_inspector_done_type_mismatch_reasserts
_run "inspector-done re-asserts over a malformed claim" test_inspector_done_malformed_claim_reasserts
_run "inspector-done re-asserts when validation fails" test_inspector_done_validate_failure_reasserts
_run "inspector-done override is idempotent" test_inspector_done_is_idempotent
_run "ticket-auto SKILL.md calls router-step.sh" test_skill_uses_router_step
_run "resume-stop closes the run with the stop's outcome" test_resume_stop_closes_the_run
_run "resume-stop never writes a completed outcome" test_resume_stop_is_never_a_completed_run
_run "resume-stop writes the gate-stop line before the outcome" test_resume_stop_writes_the_gate_stop_line
_run "resume-stop refuses any other RESUME_STEP" test_resume_stop_refuses_any_other_value
_run "ticket-auto SKILL.md closes the run at the resume stops" test_skill_closes_the_run_at_the_resume_stops

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
