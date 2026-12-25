#!/usr/bin/env bash
# test-verify-retry-decide.sh — unit tests for lib/verify-retry-decide.sh
# (review finding DET-RV-3: the router's post-verify retry check grepped the
# whole log against a stale counter, so FAIL-then-PASS re-implemented).
# Usage: bash test-verify-retry-decide.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
VRD="$LIB_DIR/verify-retry-decide.sh"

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

_ws=""
_setup() { _ws=$(mktemp -d); }
_teardown() { rm -rf "$_ws" 2>/dev/null || true; }

_line() { echo "2026-10-01T00:00:0${3:-0}Z|$1|$2" >>"$_ws/log"; }

# _decide [args...] — prints the eval-safe block and evaluates it.
_decide() {
  local out
  unset VERIFY_ENV_BLOCK
  out=$(bash "$VRD" "$@" "$_ws/log")
  eval "$out"
}

test_fail_then_pass_advances() {
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL criterion 2'
  _line IMPLEMENT 'implement|done|re-implemented'
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|done|PASS all criteria'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = advance ] && [ "$VERIFY_LATEST" = "done" ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_single_fail_retries() {
  _setup
  _line VERIFY 'verify|fail|FAIL'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_two_fails_exhaust() {
  # Counter recomputed after the attempt: a second FAIL reaches the cap of 2
  # immediately, no extra re-implement.
  _setup
  _line VERIFY 'verify|fail|FAIL'
  _line IMPLEMENT 'implement|done|re'
  _line VERIFY 'verify|fail|FAIL again'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = exhausted ] && [ "$VERIFY_ATTEMPTS" = 2 ] && [ "$VERIFY_CAP" = 2 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_duplicate_terminal_lines_are_one_attempt() {
  # #573: the agent's own terminal fail plus the router's spawn_agent_post
  # fail (META line between them) are one attempt — retry, not exhausted.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|criterion 2 not met'
  _line META 'tokens|info|VERIFY:1/2/3/4'
  _line VERIFY 'verify|fail|FAIL — criterion 2 not met'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# #865: an environment block (a verify-env-up.sh gate-stop) judged no code.
test_env_block_is_not_an_attempt() {
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line META 'gate-stop|fail|VERIFY_WORKTREE_FAILED — platform @ wil-1-x'
  _line VERIFY 'verify|fail|BLOCK 0/3'
  _line VERIFY 'verify|fail|FAIL — BLOCK 0/3'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = env-blocked ] && [ "$VERIFY_ATTEMPTS" = 0 ] &&
    [ "$VERIFY_ENV_BLOCK" = VERIFY_WORKTREE_FAILED ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_env_block_then_real_fail_retries() {
  # The stack was fixed and VERIFY ran again: a real FAIL is attempt 1.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line META 'gate-stop|fail|VERIFY_ENV_NOT_STARTED — no env-start.sh'
  _line VERIFY 'verify|fail|BLOCK'
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL criterion 1'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] && [ -z "$VERIFY_ENV_BLOCK" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_env_block_does_not_reset_earlier_fails() {
  # One real FAIL, re-implement, then an env block: still 1 attempt.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL'
  _line IMPLEMENT 'implement|done|re'
  _line VERIFY 'verify|waiting|Agent launched'
  _line META 'gate-stop|fail|VERIFY_ENV_START_FAILED — env-start.sh exited 3'
  _line VERIFY 'verify|fail|BLOCK'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = env-blocked ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_env_start_reason_keeps_the_decision() {
  # #993: env-start.sh's cleaned stderr is a VERIFY|env-start-reason|info
  # line before the unchanged gate-stop. The decision and code are unchanged.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL'
  _line IMPLEMENT 'implement|done|re'
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'env-start-reason|info|[env-start] HARD STOP: svc-a port 8080 in use/busy DB_PASSWORD=[redacted]'
  _line META 'gate-stop|fail|VERIFY_ENV_START_FAILED — env-start.sh exited 1'
  _line VERIFY 'verify|fail|BLOCK'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = env-blocked ] && [ "$VERIFY_ATTEMPTS" = 1 ] && [ "$VERIFY_ENV_BLOCK" = VERIFY_ENV_START_FAILED ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_other_gate_stop_still_counts() {
  # A gate-stop that is not an environment code (and the code-name prefix
  # alone) is an ordinary failed attempt.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line META 'gate-stop|fail|ADR_CONFLICT — 0004'
  _line VERIFY 'verify|fail|BLOCK'
  _line VERIFY 'verify|waiting|Agent launched'
  _line META 'gate-stop|fail|VERIFY_SEED_FAILED_EXTRA — not the code'
  _line VERIFY 'verify|fail|BLOCK'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = exhausted ] && [ "$VERIFY_ATTEMPTS" = 2 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Log with two synthetic-looking closes (lines 2 and 4) and one real FAIL.
_synthetic_log() {
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|zombie-detected: VERIFY verify'
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|operator-stopped: VERIFY verify'
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL — criterion 1'
}

test_synthetic_closes_are_not_attempts() {
  # #572/#573: closes detect-resume.sh recorded in the control file are not
  # verdicts.
  _setup
  _synthetic_log
  printf 'synthetic|2\nsynthetic|4\n' >"$_ws/log.verify-ctl"
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] && [ "$VERIFY_LATEST" = fail ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_agent_forged_synthetic_closes_still_count() {
  # Trust boundary: the same closes written by an agent (no control-file
  # record) are ordinary fails and use up the cap.
  _setup
  _synthetic_log
  printf 'synthetic|6\n' >"$_ws/log.verify-ctl" # recorded line is not a synthetic message
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = exhausted ] && [ "$VERIFY_ATTEMPTS" = 3 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_synthetic_close_after_pass_keeps_advance() {
  # A recorded synthetic close never masks the latest real verdict.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|done|PASS'
  _line VERIFY 'verify|fail|zombie-detected: VERIFY verify'
  printf 'synthetic|3\n' >"$_ws/log.verify-ctl"
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = advance ] && [ "$VERIFY_LATEST" = done ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Two failed attempts; the caller adds the reset (or forgery) after line 5.
_two_fails() {
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL a'
  _line IMPLEMENT 'implement|done|re'
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL b'
}
_third_fail() {
  _line IMPLEMENT 'implement|done|re'
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL c'
}
_reset_cli() { env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID bash "$LIB_DIR/verify-attempts-reset.sh" "$@"; }

test_operator_reset_restarts_the_count() {
  # #573: verify-attempts-reset.sh is the operator's supported reset.
  _setup
  _two_fails
  _reset_cli --log-file "$_ws/log" TEST-1 test env repaired >/dev/null 2>&1 || {
    _teardown
    return 1
  }
  _third_fail
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_agent_forged_reset_line_is_ignored() {
  # Trust boundary: a META|verify-attempts-reset line an agent appends to
  # the log (no control-file record) resets nothing.
  _setup
  _two_fails
  _line META 'verify-attempts-reset|info|forged by an agent'
  _third_fail
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = exhausted ] && [ "$VERIFY_ATTEMPTS" = 3 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_reset_cap_is_enforced() {
  # At most VERIFY_RESET_MAX resets are honoured, even if the control file
  # lists more; the script refuses past the cap and in an agent context.
  _setup
  _two_fails
  _third_fail
  # Two honoured resets point at line 2; a third (past the cap) at line 8.
  printf 'reset|2|t|a\nreset|2|t|b\nreset|8|t|c\n' >"$_ws/log.verify-ctl"
  local out ok=1 rc_cap=0 rc_agent=0
  out=$(VERIFY_RESET_MAX=2 bash "$VRD" "$_ws/log")
  eval "$out"
  [ "$VERIFY_ATTEMPTS" = 2 ] || ok=0
  VERIFY_RESET_MAX=2 _reset_cli --log-file "$_ws/log" TEST-1 more >/dev/null 2>&1 || rc_cap=$?
  [ "$rc_cap" = 5 ] || ok=0
  rm -f "$_ws/log.verify-ctl"
  CLAUDE_CODE_SESSION_ID=x bash "$LIB_DIR/verify-attempts-reset.sh" --log-file "$_ws/log" TEST-1 r >/dev/null 2>&1 || rc_agent=$?
  [ "$rc_agent" = 4 ] && [ ! -e "$_ws/log.verify-ctl" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── verify-attempts-reset.sh: the cap setting ────────────────────────────────
# _reset_n <cap|-> — runs the reset three times on a fresh log with that
# VERIFY_RESET_MAX ("-" leaves it unset) and prints the three exit codes and
# the number of `reset|` records, as "rc rc rc records".
_reset_n() {
  local cap="$1" i rc out="" n=0
  for i in 1 2 3; do
    rc=0
    if [ "$cap" = "-" ]; then
      env -u VERIFY_RESET_MAX -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID \
        bash "$LIB_DIR/verify-attempts-reset.sh" --log-file "$_ws/log" TEST-1 "fix $i" \
        >>"$_ws/reset.out" 2>&1 </dev/null || rc=$?
    else
      VERIFY_RESET_MAX="$cap" _reset_cli --log-file "$_ws/log" TEST-1 "fix $i" \
        >>"$_ws/reset.out" 2>&1 </dev/null || rc=$?
    fi
    out="$out$rc "
  done
  [ ! -f "$_ws/log.verify-ctl" ] || n=$(grep -c '^reset|' "$_ws/log.verify-ctl" || true)
  echo "$out$n"
}

test_reset_cap_default_is_two() {
  # Header: "Refuses once VERIFY_RESET_MAX (default 2) resets are on record
  # (exit 5)".
  _setup
  _two_fails
  local got ok=1
  got=$(_reset_n -)
  [ "$got" = "0 0 5 2" ] || {
    echo "  unset: got '$got', want '0 0 5 2'"
    ok=0
  }
  # The refused run adds no audit line to the log either.
  [ "$(grep -c '|META|verify-attempts-reset|' "$_ws/log")" = 2 ] || ok=0
  grep -q 'recorded for TEST-1 at log line [0-9]* (2/2)' "$_ws/reset.out" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_reset_cap_zero_refuses_every_reset() {
  # Zero resets on record already meets a cap of 0.
  _setup
  _two_fails
  local got ok=1 before
  before=$(wc -l <"$_ws/log")
  got=$(_reset_n 0)
  [ "$got" = "5 5 5 0" ] || {
    echo "  cap 0: got '$got', want '5 5 5 0'"
    ok=0
  }
  [ ! -e "$_ws/log.verify-ctl" ] && [ "$(wc -l <"$_ws/log")" = "$before" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_reset_cap_not_a_number_is_two() {
  # A cap that is no whole number counts as the default, as the counters
  # read it (lib/start-point.sh: "cap not a number counts as 2").
  local v got ok=1
  for v in abc -1 2x; do
    _setup
    _two_fails
    got=$(_reset_n "$v")
    [ "$got" = "0 0 5 2" ] || {
      echo "  cap '$v': got '$got', want '0 0 5 2'"
      ok=0
    }
    grep -q 'VERIFY_RESET_MAX=2 ' "$_ws/reset.out" || ok=0
    _teardown
  done
  [ "$ok" = 1 ]
}

test_reset_cap_one_and_three() {
  # The setting is the cap: the count of records never passes it.
  local ok=1 got
  _setup
  _two_fails
  got=$(_reset_n 1)
  [ "$got" = "0 5 5 1" ] || {
    echo "  cap 1: got '$got', want '0 5 5 1'"
    ok=0
  }
  _teardown
  _setup
  _two_fails
  got=$(_reset_n 3)
  [ "$got" = "0 0 0 3" ] || {
    echo "  cap 3: got '$got', want '0 0 0 3'"
    ok=0
  }
  _teardown
  [ "$ok" = 1 ]
}

test_two_resets_at_once_keep_the_cap() {
  # One reset on record, cap 2, two runs at the same time: one records, one is
  # refused (exit 5), and the control file holds exactly 2 records. `date` is
  # the script's one outside call between its cap check and its append; the
  # stub holds each run there until both have arrived (or 3 s have passed, for
  # a script that takes a lock before the check).
  _setup
  _two_fails
  printf 'reset|1|t|first\n' >"$_ws/log.verify-ctl"
  mkdir -p "$_ws/bin" "$_ws/gate"
  cat >"$_ws/bin/date" <<STUB
#!/usr/bin/env bash
: >"$_ws/gate/in.\$\$"
i=0
while [ ! -e "$_ws/gate/go" ] && [ \$i -lt 100 ]; do sleep 0.1; i=\$((i + 1)); done
exec /bin/date "\$@"
STUB
  chmod +x "$_ws/bin/date"
  local p1 p2 rc1=0 rc2=0 i=0 n ok=1
  PATH="$_ws/bin:$PATH" VERIFY_RESET_MAX=2 _reset_cli --log-file "$_ws/log" TEST-1 one >/dev/null 2>&1 </dev/null &
  p1=$!
  PATH="$_ws/bin:$PATH" VERIFY_RESET_MAX=2 _reset_cli --log-file "$_ws/log" TEST-1 two >/dev/null 2>&1 </dev/null &
  p2=$!
  while [ "$(find "$_ws/gate" -name 'in.*' | wc -l)" -lt 2 ] && [ "$i" -lt 30 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  : >"$_ws/gate/go"
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?
  n=$(grep -c '^reset|' "$_ws/log.verify-ctl" || true)
  [ "$n" = 2 ] || {
    echo "  records: got $n, want 2 (exit codes $rc1 $rc2)"
    ok=0
  }
  case "$rc1 $rc2" in "0 5" | "5 0") ;; *) ok=0 ;; esac
  _teardown
  [ "$ok" = 1 ]
}

test_first_pass_advances() {
  _setup
  _line VERIFY 'verify|done|PASS'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = advance ] && [ "$VERIFY_ATTEMPTS" = 0 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_inspector_and_checkpoint_lines_ignored() {
  # phase-inspector-verify and checkpoint lines are not the verify terminal.
  _setup
  _line VERIFY 'verify|fail|FAIL'
  _line VERIFY 'verify|done|PASS'
  _line VERIFY 'phase-inspector-verify|fail|inspector failed'
  _line VERIFY 'checkpoint|done|criterion-1-pass'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = advance ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_no_terminal_is_not_advanced() {
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_LATEST" = none ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_cap_read_from_table() {
  _setup
  echo '{"steps":[{"step_id":"STEP_4_5","loop":{"max_iterations":3}}]}' >"$_ws/t.json"
  _line VERIFY 'verify|fail|FAIL'
  _line VERIFY 'verify|fail|FAIL'
  _decide --table "$_ws/t.json"
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_CAP" = 3 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_default_table_cap_is_two() {
  _setup
  _line VERIFY 'verify|fail|FAIL'
  _decide
  local ok=1
  [ "$VERIFY_CAP" = 2 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_usage_rc2() {
  local rc=0
  bash "$VRD" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ]
}

# #1006: a VERIFY BLOCK with its hold record holds for a person.
_HOLD='human-hold|waiting|{"schema_version":1,"phase":"VERIFY","reason":"APPROVAL_REQUIRED","blocks":"notes.md#Verification-Plan","supersedes":"","questions":[{"id":1,"text":"q"}],"parse_status":"ok","parse_error":""}'
# What post-spawn writes before the hold: the route anchor and the parsed
# record. The hold counts only after both, and only for a BLOCK record.
_ANCHOR='phase-route-anchor|info|VERIFY attempt=1'
_REC='phase-result|info|{"schema_version":1,"phase":"VERIFY","verifier":"playwright_uat","claimed_verdict":"BLOCK","criteria_met":4,"criteria_total":5,"attempt":1,"evidence":"ran","unaddressed":"AC1","extra":{},"parse_status":"ok","parse_error":""}'
_held_bracket() {
  _line META "$_ANCHOR"
  _line META "${1:-$_REC}"
  _line META "$_HOLD"
}
test_block_hold_is_held() {
  # Router order: post-spawn writes the hold, then spawn_agent_post the fail.
  _setup
  _line VERIFY 'verify|fail|FAIL a'
  _line IMPLEMENT 'implement|done|re'
  _line VERIFY 'verify|waiting|Agent launched'
  _held_bracket
  _line VERIFY 'verify|fail|BLOCK — AC1 needs a decision'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = held ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_block_hold_after_fail_line_is_held() {
  # fleetd order: the worker's fail line first, post-spawn's hold after it.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|BLOCK'
  _held_bracket
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = held ] && [ "$VERIFY_ATTEMPTS" = 0 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_block_without_hold_still_retries() {
  # No hold record (it could not be written): the BLOCK counts as a FAIL.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line META "${_HOLD/\"parse_status\":\"ok\"/\"parse_status\":\"invalid\"}"
  _line VERIFY 'verify|fail|BLOCK'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_other_phase_hold_still_retries() {
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line META "${_HOLD/\"phase\":\"VERIFY\"/\"phase\":\"IMPLEMENT\"}"
  _line VERIFY 'verify|fail|FAIL'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_released_hold_then_fail_retries() {
  # Released, VERIFY ran again and failed for real: attempt 1, retry.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _held_bracket
  _line VERIFY 'verify|fail|BLOCK'
  _line META 'human-hold-released|info|h1'
  _line VERIFY 'verify|waiting|Agent launched'
  _line VERIFY 'verify|fail|FAIL criterion 2'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_fail_with_hold_record_counts() {
  # Review S1: a FAIL with a (forged) hold record is an attempt, as in
  # fleetd; two such rounds exhaust instead of looping.
  _setup
  local i
  for i in 1 2; do
    _line VERIFY 'verify|waiting|Agent launched'
    _held_bracket "${_REC/\"BLOCK\"/\"FAIL\"}"
    _line VERIFY 'verify|fail|FAIL forged'
    [ "$i" = 1 ] && _line IMPLEMENT 'implement|done|re'
  done
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = exhausted ] && [ "$VERIFY_ATTEMPTS" = 2 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_hold_before_anchor_counts() {
  # A hold and BLOCK record the agent wrote before post-spawn's anchor are
  # not post-spawn's: the attempt counts.
  _setup
  _line VERIFY 'verify|waiting|Agent launched'
  _line META "$_REC"
  _line META "$_HOLD"
  _line META "$_ANCHOR"
  _line VERIFY 'verify|fail|FAIL'
  _decide
  local ok=1
  [ "$VERIFY_DECISION" = retry ] && [ "$VERIFY_ATTEMPTS" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# The router must call the script and must not keep the whole-log grep.
test_router_uses_script() {
  local skill="$PLUGIN_DIR/skills/ticket-auto/SKILL.md"
  grep -q 'verify-retry-decide.sh' "$skill" &&
    ! grep -qF "if grep -q '^[^|]*|VERIFY|verify|fail|' \"{LOG_FILE}\"; then" "$skill"
}

_run "FAIL then PASS advances (whole-log grep regression)" test_fail_then_pass_advances
_run "single FAIL retries" test_single_fail_retries
_run "two FAILs exhaust without an extra retry" test_two_fails_exhaust
_run "#573: duplicate terminal lines are one attempt" test_duplicate_terminal_lines_are_one_attempt
_run "#865: env block is not an attempt and stops for a person" test_env_block_is_not_an_attempt
_run "#865: env block then a real FAIL retries as attempt 1" test_env_block_then_real_fail_retries
_run "#865: env block keeps earlier real attempts" test_env_block_does_not_reset_earlier_fails
_run "#993: a start-reason line keeps the decision" test_env_start_reason_keeps_the_decision
_run "#865: a non-env gate-stop still counts" test_other_gate_stop_still_counts
_run "#572/#573: zombie and operator-stop closes are not attempts" test_synthetic_closes_are_not_attempts
_run "a synthetic close never masks a PASS" test_synthetic_close_after_pass_keeps_advance
_run "#573: verify-attempts-reset.sh restarts the count" test_operator_reset_restarts_the_count
_run "trust: an agent-written reset line is ignored" test_agent_forged_reset_line_is_ignored
_run "trust: agent-written synthetic closes still count" test_agent_forged_synthetic_closes_still_count
_run "trust: reset cap and agent-context refusal" test_reset_cap_is_enforced
_run "first-attempt PASS advances" test_first_pass_advances
_run "inspector/checkpoint lines ignored" test_inspector_and_checkpoint_lines_ignored
_run "no terminal is never advanced" test_no_terminal_is_not_advanced
_run "cap read from dispatch table" test_cap_read_from_table
_run "real dispatch table cap is 2" test_default_table_cap_is_two
_run "usage error rc 2" test_usage_rc2
_run "#1006: a VERIFY BLOCK with its hold is held, not an attempt" test_block_hold_is_held
_run "#1006: a hold written after the fail line is held" test_block_hold_after_fail_line_is_held
_run "#1006: a BLOCK without a valid hold still retries" test_block_without_hold_still_retries
_run "#1006: another phase's hold does not hold VERIFY" test_other_phase_hold_still_retries
_run "#1006: a released hold, then a real FAIL, retries" test_released_hold_then_fail_retries
_run "#1006: a FAIL with a hold record counts and exhausts" test_fail_with_hold_record_counts
_run "#1006: a hold before the route anchor counts" test_hold_before_anchor_counts
_run "router uses verify-retry-decide.sh" test_router_uses_script
_run "reset cap: unset is 2" test_reset_cap_default_is_two
_run "reset cap: 0 refuses every reset" test_reset_cap_zero_refuses_every_reset
_run "reset cap: not a number counts as 2" test_reset_cap_not_a_number_is_two
_run "reset cap: 1 and 3" test_reset_cap_one_and_three
_run "reset cap: two resets at once" test_two_resets_at_once_keep_the_cap

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
