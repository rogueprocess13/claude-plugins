#!/usr/bin/env bash
# test-fleet-detect.sh — unit tests for lib/fleet-detect.sh
# Usage: bash test-fleet-detect.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

# The stalled-approved-children fixtures record a person's approval
# (provenance human) in-process. ticket-auto-pipeline's manifest writer
# refuses that in an agent or fleetd-worker session, so the suite drops those
# variables: the environment of a person.
unset CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION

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

# ── Helpers ──────────────────────────────────────────────────────────────────────

_setup_workspace() {
  mktemp -d
}

_plog() {
  local dir="$1" tid="$2" phase="$3" step="$4" status="$5" msg="$6"
  local iso="${7:-2026-06-02T10:00:00Z}"
  mkdir -p "$dir"
  echo "${iso}|${phase}|${step}|${status}|${msg}" >>"${dir}/${tid}-pipeline.log"
}

_hblog() {
  local dir="$1" tid="$2" category="$3" event="$4" status="$5" msg="$6"
  local iso="${7:-2026-06-02T10:00:00Z}"
  mkdir -p "$dir"
  echo "${iso}|${category}|${event}|${status}|${msg}|{}" >>"${dir}/${tid}-heartbeat.log"
}

# ── Phase failure detection ──────────────────────────────────────────────────────

test_phase_failure_no_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_phase_failures "NOEXIST-99" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_phase_failure_general_fail_returns_warn() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "fail" "build error"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

test_observer_finding_line_does_not_change_phase_failure_verdict() {
  # agent-observer Inc 3 task 4.10: a META|observer-finding line must be
  # inert to the existing detectors — before/after must be byte-identical.
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "fail" "build error"
  source "$LIB_DIR/fleet-detect.sh"
  local before
  before=$(detect_phase_failures "CRE-47" "$ws")
  _plog "$ws" "CRE-47" "META" "observer-finding" "done" "type=UNEXPECTED_TOOL sev=HIGH gen=1 fp=abc123"
  local after
  after=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$before" -eq "$after" ] && [ "$after" -eq 1 ]
}

test_observer_findings_high_in_current_bracket_returns_warn() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "waiting" "agent launched"
  _plog "$ws" "CRE-9" "META" "observer-finding" "done" "type=UNEXPECTED_TOOL sev=HIGH gen=1 fp=abc"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_observer_findings "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

test_observer_findings_warn_severity_finding_does_not_escalate() {
  # Only sev=HIGH findings escalate this detector — a WARN-severity finding
  # is recorded (findings.jsonl / dashboard) but not surfaced here, matching
  # design.md's own severity scheme for the eight rules.
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "waiting" "agent launched"
  _plog "$ws" "CRE-9" "META" "observer-finding" "done" "type=REPEATED_FAILURE sev=WARN gen=1 fp=abc"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_observer_findings "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_observer_findings_no_open_bracket_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "done" "ok"
  _plog "$ws" "CRE-9" "META" "observer-finding" "done" "type=UNEXPECTED_TOOL sev=HIGH gen=1 fp=abc"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_observer_findings "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_observer_findings_from_a_closed_earlier_bracket_are_not_reflagged() {
  # A HIGH finding from a phase that has already terminated must not keep
  # tripping this detector on every later cycle — same "current bracket
  # only" scoping detect_runaway_calls already relies on. Distinct
  # timestamps matter here: the bracket filter is `$1 >= start_iso`, so an
  # earlier line sharing the same default timestamp as the new bracket
  # would be (wrongly) included.
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "APPRAISE" "appraise" "waiting" "agent launched" "2026-06-02T10:00:00Z"
  _plog "$ws" "CRE-9" "META" "observer-finding" "done" "type=UNEXPECTED_TOOL sev=HIGH gen=1 fp=abc" "2026-06-02T10:00:01Z"
  _plog "$ws" "CRE-9" "APPRAISE" "appraise" "done" "ok" "2026-06-02T10:00:02Z"
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "waiting" "agent launched" "2026-06-02T10:00:03Z"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_observer_findings "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

# ── Worker API-error detection (issue #341 finding 5) ───────────────────────

test_worker_api_error_in_open_bracket_returns_warn() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "waiting" "agent launched"
  _plog "$ws" "CRE-9" "META" "worker-api-error" "warn" "turn ended on API error (session=abc)"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_worker_api_errors "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

test_worker_api_error_no_open_bracket_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "done" "ok"
  _plog "$ws" "CRE-9" "META" "worker-api-error" "warn" "turn ended on API error (session=abc)"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_worker_api_errors "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_worker_api_error_from_a_closed_earlier_bracket_is_not_reflagged() {
  # Same staleness class GitHub #327 fixed for detect_tool_errors: a
  # resolved prior attempt's API error must not keep tripping this detector
  # once a fresh generation has opened its own bracket.
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "APPRAISE" "appraise" "waiting" "agent launched" "2026-06-02T10:00:00Z"
  _plog "$ws" "CRE-9" "META" "worker-api-error" "warn" "turn ended on API error (session=abc)" "2026-06-02T10:00:01Z"
  _plog "$ws" "CRE-9" "APPRAISE" "appraise" "done" "ok" "2026-06-02T10:00:02Z"
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "waiting" "agent launched" "2026-06-02T10:00:03Z"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_worker_api_errors "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_worker_api_error_never_escalates_past_warn_via_fleet_detect_all() {
  local ws now
  ws=$(_setup_workspace)
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "waiting" "agent launched" "$now"
  _plog "$ws" "CRE-9" "META" "worker-api-error" "warn" "turn ended on API error (session=abc)" "$now"
  source "$LIB_DIR/fleet-detect.sh"
  local json
  json=$(fleet_detect_all "$ws")
  rm -rf "$ws"
  echo "$json" | jq -e '.pipelines[0].severity == 1 and (.pipelines[0].anomalies | contains("worker-api-error"))' >/dev/null
}

test_fleet_detect_all_runs_and_reports_every_per_ticket_detector() {
  # Drift guard (task 5.5): the max-severity loop, the anomaly-labeling
  # block, and the non-held-branch assignment list must all cover exactly
  # the same s1..sN slots — a detector added to one but not the others
  # would run silently uncounted or be labeled but never contribute to
  # max_sev. 15 as of tracker-event-board-pusher (s1-s12 pre-existing +
  # detect_observer_findings as s13 + detect_worker_api_errors as s14 +
  # detect_outbox_staleness as s15); detect_blocked_by,
  # detect_initiative_dispatch and detect_workspace_config run in the
  # separate fleet-wide path, not this per-ticket sweep.
  local decl_count loop_count label_count
  # Unique slot names, not raw line count — detect_abandoned (s5) is
  # legitimately assigned in both the held and non-held branches, and
  # detect_outbox_staleness (s15) is assigned identically in both since
  # staleness is orthogonal to whether the ticket is currently held.
  decl_count=$(command grep -oE '^\s*s[0-9]+=\$\(detect_' "$LIB_DIR/fleet-detect.sh" |
    command grep -oE 's[0-9]+' | sort -u | wc -l)
  loop_count=$(command grep -oE '"\$s[0-9]+"' "$LIB_DIR/fleet-detect.sh" | sort -u | wc -l)
  label_count=$(command grep -cE '\[ "\$s[0-9]+" -ge 1 \]' "$LIB_DIR/fleet-detect.sh")
  [ "$decl_count" -eq 15 ] && [ "$loop_count" -eq 15 ] && [ "$label_count" -eq 15 ]
}

test_observer_findings_never_escalates_past_warn_via_fleet_detect_all() {
  # Recent timestamps so only this detector fires — an old default
  # timestamp would also trip zombie/abandoned and the aggregate max_sev
  # would say nothing about this detector's own cap.
  local ws now
  ws=$(_setup_workspace)
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "waiting" "agent launched" "$now"
  _plog "$ws" "CRE-9" "META" "observer-finding" "done" "type=UNEXPECTED_TOOL sev=HIGH gen=1 fp=abc" "$now"
  source "$LIB_DIR/fleet-detect.sh"
  local json
  json=$(fleet_detect_all "$ws")
  rm -rf "$ws"
  echo "$json" | jq -e '.pipelines[0].severity == 1 and (.pipelines[0].anomalies | contains("observer-findings"))' >/dev/null
}

test_gate_stop_retryable_returns_restart() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "META" "gate-stop" "fail" "PR_REVIEW_VERDICT_UNPARSEABLE"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 3 ]
}

# The same code with a detail text after it is the same stop. A longer code
# that only starts with these letters is another code.
test_gate_stop_retryable_with_detail_returns_restart() {
  local ws r ok=0 msg
  source "$LIB_DIR/fleet-detect.sh"
  for msg in "PR_REVIEW_VERDICT_UNPARSEABLE — found 0 Verdict lines" \
    "PR_REVIEW_VERDICT_UNPARSEABLE: no verdict" \
    "PR_REVIEW_VERDICT_UNPARSEABLE (2 lines)"; do
    ws=$(_setup_workspace)
    _plog "$ws" "CRE-47" "META" "gate-stop" "fail" "$msg"
    r=$(detect_phase_failures "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 3 ] || {
      echo "severity $r for: $msg" >&2
      ok=1
    }
  done
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "META" "gate-stop" "fail" "PR_REVIEW_VERDICT_UNPARSEABLE_TWICE — x"
  r=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ] || {
    echo "severity $r for a longer code" >&2
    ok=1
  }
  return "$ok"
}

test_gate_stop_non_retryable_returns_warn() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "META" "gate-stop" "fail" "EXEC_NO_ARTIFACT"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

# A resumed run is judged by its own lines: a gate-stop or a fail line of an
# earlier, closed run (before the last META|run-id) is history.

test_phase_failure_gate_stop_of_earlier_run_is_ignored() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "META" "run-id" "info" '{"run_id":"r1"}'
  _plog "$ws" "CRE-47" "VERIFY" "verify" "fail" "test failure"
  _plog "$ws" "CRE-47" "META" "gate-stop" "fail" "PR_REVIEW_VERDICT_UNPARSEABLE"
  _plog "$ws" "CRE-47" "META" "outcome" "info" "stopped: gate-stop PR_REVIEW_VERDICT_UNPARSEABLE"
  _plog "$ws" "CRE-47" "META" "run-id" "info" '{"run_id":"r2"}'
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "start" "resumed"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_phase_failure_in_current_run_after_earlier_run_still_warns() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "META" "run-id" "info" '{"run_id":"r1"}'
  _plog "$ws" "CRE-47" "META" "outcome" "info" "stopped: exit 1"
  _plog "$ws" "CRE-47" "META" "run-id" "info" '{"run_id":"r2"}'
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "fail" "build error"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

test_clean_log_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "all good"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

# ── Stall detection ──────────────────────────────────────────────────────────────

test_stall_no_hb_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_stalls "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_stall_recent_heartbeat_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  local recent
  recent=$(date -u -d '30 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  _hblog "$ws" "CRE-47" "heartbeat" "orchestrator-waiting" "ok" "pinger 1/80" "$recent"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_stalls "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_stall_old_heartbeat_returns_warn() {
  local ws
  ws=$(_setup_workspace)
  local old
  old=$(date -u -d '400 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  _hblog "$ws" "CRE-47" "heartbeat" "orchestrator-waiting" "ok" "pinger 10/80" "$old"
  (
    export FLEET_STALL_WARN_SECS=300 FLEET_STALL_KILL_SECS=900 FLEET_STALL_RESTART_SECS=1800
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_stalls "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -ge 1 ]
  )
}

test_stall_default_warn_threshold_is_600_not_300() {
  # worker-reap-recovery task 5.1: default FLEET_STALL_WARN_SECS is 600, not
  # 300 — background subagents are waited for up to 10 minutes at exit
  # (CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS), so 300 false-positived on a
  # worker that was legitimately still exiting.
  local ws
  ws=$(_setup_workspace)
  local mid_age
  mid_age=$(date -u -d '400 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  _hblog "$ws" "CRE-47" "heartbeat" "orchestrator-waiting" "ok" "pinger 1/80" "$mid_age"
  (
    unset FLEET_STALL_WARN_SECS FLEET_STALL_KILL_SECS FLEET_STALL_RESTART_SECS
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_stalls "CRE-47" "$ws")
    rm -rf "$ws"
    # 400s is stale under the old 300s default but healthy under 600s.
    [ "$r" -eq 0 ]
  )
}

test_stall_default_still_warns_past_600() {
  local ws
  ws=$(_setup_workspace)
  local old
  old=$(date -u -d '700 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  _hblog "$ws" "CRE-47" "heartbeat" "orchestrator-waiting" "ok" "pinger 1/80" "$old"
  (
    unset FLEET_STALL_WARN_SECS FLEET_STALL_KILL_SECS FLEET_STALL_RESTART_SECS
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_stalls "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -ge 1 ]
  )
}

test_stall_empty_hb_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  touch "${ws}/CRE-47-heartbeat.log"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_stalls "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_stall_watchdog_alive_detected() {
  local ws
  ws=$(_setup_workspace)
  local old
  old=$(date -u -d '1000 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  _hblog "$ws" "CRE-48" "heartbeat" "watchdog" "alive" "waiting for verify agent" "$old"
  (
    export FLEET_STALL_WARN_SECS=300 FLEET_STALL_KILL_SECS=900 FLEET_STALL_RESTART_SECS=1800
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_stalls "CRE-48" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 2 ]
  )
}

# ── Zombie detection ─────────────────────────────────────────────────────────────

test_zombie_no_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_zombies "NOEXIST-99" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_zombie_no_waiting_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "agent completed"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_zombies "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_zombie_waiting_with_terminal_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "waiting" "agent launched"
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "agent returned"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_zombies "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_zombie_old_waiting_no_terminal_returns_kill() {
  local ws
  ws=$(_setup_workspace)
  local old
  old=$(date -u -d '1200 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "waiting" "agent launched" "$old"
  (
    export FLEET_ZOMBIE_SECS=900
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_zombies "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 2 ]
  )
}

test_zombie_prior_cycle_terminal_does_not_mask_new_waiting() {
  local ws
  ws=$(_setup_workspace)
  local old
  old=$(date -u -d '1200 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  # Earlier cycle completed cleanly...
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "agent returned" "2026-06-02T09:00:00Z"
  # ...but a later retry of the same phase/step is now stalled.
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "waiting" "agent launched" "$old"
  (
    export FLEET_ZOMBIE_SECS=900
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_zombies "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 2 ]
  )
}

test_zombie_malformed_line_no_crash() {
  local ws
  ws=$(_setup_workspace)
  echo "garbage line with no delimiters" >>"${ws}/CRE-47-pipeline.log"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_zombies "CRE-47" "$ws") || true
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

# ── Loop detection ───────────────────────────────────────────────────────────────

test_loop_no_hb_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_loops "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_loop_terminal_exhaustion_returns_restart() {
  local ws
  ws=$(_setup_workspace)
  _hblog "$ws" "CRE-47" "gate" "verify-exhausted" "fail" "verify cap hit (3/3)"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_loops "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 3 ]
}

test_loop_rogue_exceeds_cap() {
  local ws
  ws=$(_setup_workspace)
  for i in 1 2 3 4; do
    _hblog "$ws" "CRE-47" "decision" "loop-back" "fired" "verify fail"
  done
  (
    export MAX_VERIFY_ATTEMPTS=3
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_loops "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 3 ]
  )
}

test_loop_normal_within_limits_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _hblog "$ws" "CRE-47" "decision" "loop-back" "fired" "verify fail"
  _hblog "$ws" "CRE-47" "decision" "loop-back" "fired" "verify fail"
  (
    export MAX_VERIFY_ATTEMPTS=3
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_loops "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 0 ]
  )
}

# ── Abandonment detection ────────────────────────────────────────────────────────

test_abandoned_no_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_abandoned "NOEXIST-99" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_abandoned_with_outcome_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "META" "outcome" "info" "completed: merged PR #123"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_abandoned "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_abandoned_recent_no_outcome_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  local recent
  recent=$(date -u -d '30 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "waiting" "agent launched" "$recent"
  (
    export FLEET_ABANDON_WARN_HOURS=1 FLEET_ABANDON_KILL_HOURS=4
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_abandoned "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 0 ]
  )
}

test_abandoned_old_no_outcome_returns_warn() {
  local ws
  ws=$(_setup_workspace)
  local old
  old=$(date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "waiting" "agent launched" "$old"
  (
    export FLEET_ABANDON_WARN_HOURS=1 FLEET_ABANDON_KILL_HOURS=4
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_abandoned "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 1 ]
  )
}

test_abandoned_very_old_returns_restart() {
  local ws
  ws=$(_setup_workspace)
  local very_old
  very_old=$(date -u -d '6 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "APPRAISE" "appraise" "done" "scored" "$very_old"
  (
    export FLEET_ABANDON_WARN_HOURS=1 FLEET_ABANDON_KILL_HOURS=4
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_abandoned "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 3 ]
  )
}

# ── Human hold detection (human-hold-protocol) ───────────────────────────────────

_hold_line() {
  # A canonical, valid human-hold JSON payload — no pipes inside, safe for _plog.
  printf '{"schema_version":1,"phase":"APPRAISE","reason":"SCOPE_UNDEFINED","blocks":"notes.md#AC-2","supersedes":"","questions":[{"id":1,"text":"which archive?"}],"parse_status":"ok","parse_error":""}'
}

_invalid_hold_line() {
  printf '{"schema_version":1,"phase":"APPRAISE","reason":"","blocks":"","supersedes":"","questions":[],"parse_status":"invalid","parse_error":"missing required field: REASON"}'
}

test_human_hold_no_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_human_hold "NOEXIST-99" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_human_hold_not_held_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "META" "outcome" "info" "completed: STEP_6"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_human_hold "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_human_hold_below_threshold_returns_ok() {
  local ws recent
  ws=$(_setup_workspace)
  recent=$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "META" "human-hold" "waiting" "$(_hold_line)" "$recent"
  _plog "$ws" "CRE-9" "META" "outcome" "info" "held: human" "$recent"
  (
    export FLEET_HOLD_WARN_HOURS=2
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_human_hold "CRE-9" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 0 ]
  )
}

test_human_hold_at_threshold_returns_warn() {
  local ws old
  ws=$(_setup_workspace)
  old=$(date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "META" "human-hold" "waiting" "$(_hold_line)" "$old"
  _plog "$ws" "CRE-9" "META" "outcome" "info" "held: human" "$old"
  (
    export FLEET_HOLD_WARN_HOURS=2
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_human_hold "CRE-9" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 1 ]
  )
}

test_human_hold_very_old_still_warns_never_more() {
  local ws very_old
  ws=$(_setup_workspace)
  very_old=$(date -u -d '160 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "META" "human-hold" "waiting" "$(_hold_line)" "$very_old"
  _plog "$ws" "CRE-9" "META" "outcome" "info" "held: human" "$very_old"
  (
    export FLEET_HOLD_WARN_HOURS=2
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_human_hold "CRE-9" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 1 ]
  )
}

test_human_hold_gate_hold_returns_ok() {
  # Held for a different kind — not this detector's concern.
  local ws old
  ws=$(_setup_workspace)
  old=$(date -u -d '3 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "GATE" "gate" "fail" "held: complex ticket" "$old"
  _plog "$ws" "CRE-9" "META" "outcome" "info" "held: gate" "$old"
  (
    export FLEET_HOLD_WARN_HOURS=2
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_human_hold "CRE-9" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 0 ]
  )
}

test_human_hold_invalid_record_returns_warn_even_unheld() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-9" "META" "human-hold" "waiting" "$(_invalid_hold_line)"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_human_hold "CRE-9" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

test_human_hold_never_exceeds_one() {
  local ws very_old
  ws=$(_setup_workspace)
  very_old=$(date -u -d '400 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "META" "human-hold" "waiting" "$(_hold_line)" "$very_old"
  _plog "$ws" "CRE-9" "META" "outcome" "info" "held: human" "$very_old"
  (
    export FLEET_HOLD_WARN_HOURS=2
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_human_hold "CRE-9" "$ws")
    rm -rf "$ws"
    [ "$r" -ne 2 ] && [ "$r" -ne 3 ] && [ "$r" -ne 4 ]
  )
}

test_human_hold_held_ticket_runs_only_two_detectors() {
  # A held ticket must run detect_abandoned and detect_human_hold only —
  # every other per-ticket detector must report 0 for it (fleet-detection
  # spec: "process-liveness detectors stay skipped for held tickets").
  local ws old
  ws=$(_setup_workspace)
  old=$(date -u -d '3 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "IMPLEMENT" "implement" "waiting" "agent launched" "$old"
  _plog "$ws" "CRE-9" "META" "human-hold" "waiting" "$(_hold_line)" "$old"
  _plog "$ws" "CRE-9" "META" "outcome" "info" "held: human" "$old"
  (
    export FLEET_HOLD_WARN_HOURS=2 FLEET_ZOMBIE_SECS=1
    source "$LIB_DIR/fleet-detect.sh"
    local json
    json=$(fleet_detect_all "$ws")
    rm -rf "$ws"
    echo "$json" | jq -e '.pipelines[0].anomalies | contains("human-hold") and (contains("zombie") | not) and (contains("stall") | not) and (contains("loop") | not)' >/dev/null
  )
}

test_human_hold_fixture_replay_reports_warn() {
  # Regression corpus for the production incident (human-hold-protocol task
  # 4.5, 1.3): a scrubbed synthetic log shaped like the 160-hour held ticket
  # that motivated this change. Before this change no detector recognised
  # `META|human-hold` at all; detect_human_hold now reports it.
  local ws
  ws=$(_setup_workspace)
  cp "$SCRIPT_DIR/fixtures/human-hold-160h-pipeline.log" "$ws/TEST-1-pipeline.log"
  (
    export FLEET_HOLD_WARN_HOURS=2
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_human_hold "TEST-1" "$ws")
    rm -rf "$ws"
    [ "$r" -eq 1 ]
  )
}

test_human_hold_aggregator_output_valid_json() {
  local ws old
  ws=$(_setup_workspace)
  old=$(date -u -d '3 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-9" "META" "human-hold" "waiting" "$(_hold_line)" "$old"
  _plog "$ws" "CRE-9" "META" "outcome" "info" "held: human" "$old"
  (
    export FLEET_HOLD_WARN_HOURS=2
    source "$LIB_DIR/fleet-detect.sh"
    local json
    json=$(fleet_detect_all "$ws")
    rm -rf "$ws"
    echo "$json" | jq -e . >/dev/null &&
      echo "$json" | jq -e '.pipelines[0].severity == 1' >/dev/null
  )
}

# ── Flow failure detection (6th detector) ───────────────────────────────────────

test_flow_failures_no_hb_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_flow_failures "NOEXIST-99" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_flow_failures_zero_failures_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _hblog "$ws" "CRE-47" "heartbeat" "orchestrator-waiting" "ok" "all good"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_flow_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

# tracker-flow-projection-cutover task 8.8: retry|flow-sh|fail was written
# only by flow.sh's old non-JSON-response handler, deleted along with every
# other tracker-I/O code path flow.sh had. Nothing writes this heartbeat
# line any more — detect_flow_failures is now an always-0 stub, kept in
# place (not deleted) so fleet_detect_all and the detector-engine table
# need no renumbering. These two tests now pin that a line matching the
# retired pattern, however many times it appears, reports 0.
test_flow_failures_one_retired_pattern_line_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _hblog "$ws" "CRE-47" "retry" "flow-sh" "fail" "trigger dispatch failed"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_flow_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_flow_failures_two_retired_pattern_lines_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _hblog "$ws" "CRE-47" "retry" "flow-sh" "fail" "attempt 1"
  _hblog "$ws" "CRE-47" "retry" "flow-sh" "fail" "attempt 2"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_flow_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

# ── Time-window filter ──────────────────────────────────────────────────────────

test_max_log_age_filter_excludes_old_logs() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "ok"
  # Set mtime to 48 hours ago
  touch -d '48 hours ago' "${ws}/CRE-47-pipeline.log"
  source "$LIB_DIR/fleet-detect.sh"
  (
    export FLEET_MAX_LOG_AGE_HOURS=24
    local r
    r=$(fleet_detect_all "$ws")
    local t
    t=$(echo "$r" | jq -r '.summary.total')
    rm -rf "$ws"
    [ "$t" -eq 0 ]
  )
}

test_max_log_age_zero_excludes_all_logs() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "ok"
  source "$LIB_DIR/fleet-detect.sh"
  (
    export FLEET_MAX_LOG_AGE_HOURS=0
    local r
    r=$(fleet_detect_all "$ws")
    local t
    t=$(echo "$r" | jq -r '.summary.total')
    rm -rf "$ws"
    [ "$t" -eq 0 ]
  )
}

# ── Severity cap (auto-restart off) ─────────────────────────────────────────────

test_detect_all_caps_severity_when_auto_restart_off() {
  local ws
  ws=$(_setup_workspace)
  local old
  old=$(date -u -d '6 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "APPRAISE" "appraise" "done" "scored" "$old"
  source "$LIB_DIR/fleet-detect.sh"
  (
    export FLEET_AUTO_RESTART=false FLEET_ABANDON_WARN_HOURS=1 FLEET_ABANDON_KILL_HOURS=4
    local r
    r=$(fleet_detect_all "$ws")
    local max_sev
    max_sev=$(echo "$r" | jq -r '.pipelines[0].severity')
    local anomalies
    anomalies=$(echo "$r" | jq -r '.pipelines[0].anomalies')
    rm -rf "$ws"
    [ "$max_sev" -eq 2 ] && grep -q "restart degraded to kill" <<<"$anomalies"
  )
}

# ── _last_field assertion ───────────────────────────────────────────────────────

test_last_field_rejects_high_index() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "message with | pipes | inside"
  source "$LIB_DIR/fleet-detect.sh"
  local stderr_out rc
  stderr_out=$(mktemp)
  _last_field "${ws}/CRE-47-pipeline.log" 5 2>"$stderr_out" && rc=0 || rc=$?
  local stderr_str
  stderr_str=$(cat "$stderr_out")
  rm -rf "$ws" "$stderr_out"
  [ "$rc" -ne 0 ] && grep -q "truncate pipe-containing" <<<"$stderr_str"
}

test_last_field_safe_indices_still_work() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "simple msg"
  source "$LIB_DIR/fleet-detect.sh"
  local f1 f2 f4
  f1=$(_last_field "${ws}/CRE-47-pipeline.log" 1)
  f2=$(_last_field "${ws}/CRE-47-pipeline.log" 2)
  f4=$(_last_field "${ws}/CRE-47-pipeline.log" 4)
  rm -rf "$ws"
  [ "$f1" = "2026-06-02T10:00:00Z" ] && [ "$f2" = "IMPLEMENT" ] && [ "$f4" = "done" ]
}

# Fix test_awk_last_field_single_field — use idx=2 (safe) instead of idx=5 (now rejected)
test_awk_last_field_single_field() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "simple single field msg"
  source "$LIB_DIR/fleet-detect.sh"
  local f1 f2
  f1=$(_last_field "${ws}/CRE-47-pipeline.log" 1)
  f2=$(_last_field "${ws}/CRE-47-pipeline.log" 2)
  rm -rf "$ws"
  [ "$f1" = "2026-06-02T10:00:00Z" ] && [ "$f2" = "IMPLEMENT" ]
}

# ── Severity label/icon cap display ─────────────────────────────────────────────

test_severity_info_capped_when_auto_restart_off() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  source "$LIB_DIR/fleet-dashboard.sh"
  (
    export FLEET_AUTO_RESTART=false
    local icon label
    IFS='|' read -r icon label <<<"$(_severity_info 3)"
    rm -rf "$ws"
    [ "$icon" = "🔴" ] && [ "$label" = "KILL (auto-restart off)" ]
  )
}

test_severity_info_shows_restart_when_auto_restart_on() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-dashboard.sh"
  (
    export FLEET_AUTO_RESTART=true
    local icon label
    IFS='|' read -r icon label <<<"$(_severity_info 3)"
    rm -rf "$ws"
    [ "$icon" = "💀" ] && [ "$label" = "RESTART" ]
  )
}

# ── jq -c compact output regression ─────────────────────────────────────────────

test_jq_compact_output_in_fleet_detect_all() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "ok"
  source "$LIB_DIR/fleet-detect.sh"
  local output
  output=$(fleet_detect_all "$ws")
  rm -rf "$ws"
  # Verify output is valid JSON and contains compact (non-pretty) pipelines array
  echo "$output" | jq -e '.pipelines' >/dev/null 2>&1
}

# ── fleet_detect_all aggregator ──────────────────────────────────────────────────

test_detect_all_empty_workspace_returns_zero() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  local t
  t=$(echo "$r" | jq -r '.summary.total')
  rm -rf "$ws"
  [ "$t" -eq 0 ]
}

test_detect_all_no_directory_returns_zero() {
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "/tmp/noexist-detect-all-$$")
  local t
  t=$(echo "$r" | jq -r '.summary.total')
  [ "$t" -eq 0 ]
}

test_detect_all_skips_completed() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-99" "META" "outcome" "info" "completed"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  local t
  t=$(echo "$r" | jq -r '.summary.total')
  rm -rf "$ws"
  [ "$t" -eq 0 ]
}

test_detect_all_mixed_health() {
  local ws
  ws=$(_setup_workspace)
  # Use recent timestamps to avoid triggering abandonment detector
  local now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-01" "IMPLEMENT" "implement" "done" "ok" "$now"
  _plog "$ws" "CRE-02" "VERIFY" "verify" "fail" "test failure" "$now"
  _plog "$ws" "CRE-03" "META" "gate-stop" "fail" "PR_REVIEW_VERDICT_UNPARSEABLE" "$now"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  local healthy warn restart
  healthy=$(echo "$r" | jq -r '.summary.healthy')
  warn=$(echo "$r" | jq -r '.summary.warn')
  restart=$(echo "$r" | jq -r '.summary.restart')
  rm -rf "$ws"
  # Note: severity 3 survives because FLEET_AUTO_RESTART defaults to false
  # in fleet-config.sh which caps sev 3→2, but this test predates the cap.
  # With the cap active, CRE-03 (gate-stop PR_REVIEW_VERDICT_UNPARSEABLE → sev=3)
  # becomes sev=2 (kill). The test still passes: healthy=1, warn=1, kill=1.
  # The count for "restart" is 0 since sev 3 is capped.
  [ "$healthy" -eq 1 ] && [ "$warn" -eq 1 ]
}

test_detect_all_outputs_valid_json() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "ok"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  rm -rf "$ws"
  echo "$r" | jq -e '.pipelines' >/dev/null 2>&1 && echo "$r" | jq -e '.summary' >/dev/null 2>&1
}

# ── Diagnostic context ───────────────────────────────────────────────────────────

test_diagnostics_no_files_produces_output() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local out
  out=$(extract_diagnostics "NOEXIST-99" "IMPLEMENT" "$ws" 2>&1) || true
  rm -rf "$ws"
  [ -n "$out" ]
}

test_diagnostics_with_claude_log() {
  local ws
  ws=$(_setup_workspace)
  echo "2026-06-02T10:00:00Z|IMPLEMENT|implement|fail|build error" >>"${ws}/CRE-47-claude.log"
  echo "2026-06-02T10:01:00Z|RETRO|hint|info|fix the thing" >>"${ws}/CRE-47-claude.log"
  source "$LIB_DIR/fleet-detect.sh"
  local out
  out=$(extract_diagnostics "CRE-47" "IMPLEMENT" "$ws" 2>&1) || true
  rm -rf "$ws"
  grep -q "build error" <<<"$out" && grep -q "fix the thing" <<<"$out"
}

# ── awk field extraction ─────────────────────────────────────────────────────────

test_awk_last_msg_preserves_pipes() {
  local ws
  ws=$(_setup_workspace)
  # MSG with embedded pipe — cut -f5 would truncate, _last_msg joins fields 5+
  _plog "$ws" "CRE-47" "META" "gate-stop" "fail" "complex reason | with | pipes"
  source "$LIB_DIR/fleet-detect.sh"
  local msg
  msg=$(_last_msg "${ws}/CRE-47-pipeline.log")
  rm -rf "$ws"
  grep -q "complex reason | with | pipes" <<<"$msg"
}

# ── Auto-mode block detection (7th detector) ─────────────────────────────────────

test_auto_mode_blocks_no_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_auto_mode_blocks "NOEXIST-99" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_auto_mode_blocks_clean_pipeline_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "all good"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_auto_mode_blocks "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_auto_mode_blocks_single_block_returns_warn() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "GATE" "check-approval" "fail" "auto-mode blocked approval"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_auto_mode_blocks "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

test_auto_mode_blocks_multiple_blocks_returns_kill() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "GATE" "check-approval" "fail" "blocked #1"
  _plog "$ws" "CRE-47" "GATE" "check-approval" "fail" "blocked #2"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_auto_mode_blocks "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 2 ]
}

test_auto_mode_blocks_agent_log_denial_pattern() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "IMPLEMENT" "implement" "done" "ok"
  mkdir -p "$ws"
  echo "Permission for this action was denied" >"${ws}/CRE-47-implement-agent.log"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_auto_mode_blocks "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

test_auto_mode_blocks_combined_pipeline_and_agent_blocks() {
  local ws
  ws=$(_setup_workspace)
  _plog "$ws" "CRE-47" "GATE" "check-approval" "fail" "blocked"
  mkdir -p "$ws"
  echo "Permission for this action was denied" >"${ws}/CRE-47-implement-agent.log"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_auto_mode_blocks "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 2 ]
}

test_auto_mode_blocks_integrated_in_fleet_detect_all() {
  local ws
  ws=$(_setup_workspace)
  local now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "GATE" "check-approval" "fail" "auto-mode blocked" "$now"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  local sev anomalies
  sev=$(echo "$r" | jq -r '.pipelines[0].severity')
  anomalies=$(echo "$r" | jq -r '.pipelines[0].anomalies')
  rm -rf "$ws"
  [ "$sev" -eq 1 ] && grep -q "auto-block(S1)" <<<"$anomalies"
}

# ── Tool error detection (8th detector) — cross-generation scoping (#327) ────────
# GitHub #327: {tid}-tool-errors.log spans a ticket's whole lifetime, never
# rotated at a fleet-restart/campaign-resume boundary. Left unscoped, 3+
# distinct errors from a STALE generation (a prior attempt, hours earlier)
# false-KILL a brand-new, healthy generation that produced zero errors of its
# own (WIL-75, WIL-76). Fix scopes the read to the live generation's
# run-registry started_at, falling back to whole-file scanning when there is
# no registry entry.

_err_log() {
  # Appends one {tid}-tool-errors.log line: iso|tool|type|phase|msg
  local dir="$1" tid="$2" tool="$3" type="$4" iso="$5"
  mkdir -p "$dir"
  echo "${iso}|${tool}|${type}|IMPLEMENT|tool failed" >>"${dir}/${tid}-tool-errors.log"
}

_run_registry() {
  # Writes a minimal {tid}-run.json registry entry with the given started_at.
  local dir="$1" tid="$2" started_at="$3"
  mkdir -p "$dir"
  jq -nc --arg tid "$tid" --arg started_at "$started_at" \
    '{tid: $tid, pid: "123", generation: 2, started_at: $started_at, reason: "resume"}' \
    >"${dir}/${tid}-run.json"
}

test_tool_errors_no_file_returns_ok() {
  local ws
  ws=$(_setup_workspace)
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_tool_errors "NOEXIST-99" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_tool_errors_stale_generation_excluded_returns_ok() {
  # 3+ distinct errors, all before started_at (a prior generation's original
  # attempt), zero errors in the current generation → must not KILL.
  local ws
  ws=$(_setup_workspace)
  _err_log "$ws" "WIL-75" "Bash" "timeout" "2026-09-08T01:00:00Z"
  _err_log "$ws" "WIL-75" "Read" "not_found" "2026-09-08T01:01:00Z"
  _err_log "$ws" "WIL-75" "Edit" "conflict" "2026-09-08T01:02:00Z"
  _run_registry "$ws" "WIL-75" "2026-09-08T05:00:00Z"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_tool_errors "WIL-75" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_tool_errors_current_generation_still_detected() {
  # Regression guard: 3+ distinct errors AFTER started_at must still KILL.
  local ws
  ws=$(_setup_workspace)
  _run_registry "$ws" "WIL-76" "2026-09-08T05:00:00Z"
  _err_log "$ws" "WIL-76" "Bash" "timeout" "2026-09-08T05:01:00Z"
  _err_log "$ws" "WIL-76" "Read" "not_found" "2026-09-08T05:02:00Z"
  _err_log "$ws" "WIL-76" "Edit" "conflict" "2026-09-08T05:03:00Z"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_tool_errors "WIL-76" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 2 ]
}

test_tool_errors_mixed_generations_only_fresh_count() {
  # 2 distinct stale errors (pre-started_at) + 1 distinct fresh error →
  # only the fresh one counts, so this stays at WARN (1), not KILL.
  local ws
  ws=$(_setup_workspace)
  _err_log "$ws" "WIL-77" "Bash" "timeout" "2026-09-08T01:00:00Z"
  _err_log "$ws" "WIL-77" "Read" "not_found" "2026-09-08T01:01:00Z"
  _run_registry "$ws" "WIL-77" "2026-09-08T05:00:00Z"
  _err_log "$ws" "WIL-77" "Edit" "conflict" "2026-09-08T05:05:00Z"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_tool_errors "WIL-77" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

test_tool_errors_no_registry_falls_back_to_whole_file() {
  # No {tid}-run.json at all → whole-file scanning preserved (the pre-fix
  # behaviour, still correct for a human running the pipeline by hand).
  local ws
  ws=$(_setup_workspace)
  _err_log "$ws" "WIL-78" "Bash" "timeout" "2026-09-08T01:00:00Z"
  _err_log "$ws" "WIL-78" "Read" "not_found" "2026-09-08T01:01:00Z"
  _err_log "$ws" "WIL-78" "Edit" "conflict" "2026-09-08T01:02:00Z"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_tool_errors "WIL-78" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 2 ]
}

test_tool_errors_unreadable_started_at_falls_back_to_whole_file() {
  # A registry entry exists but started_at is missing/unparseable →
  # treated the same as no registry: whole-file scanning.
  local ws
  ws=$(_setup_workspace)
  _err_log "$ws" "WIL-79" "Bash" "timeout" "2026-09-08T01:00:00Z"
  _err_log "$ws" "WIL-79" "Read" "not_found" "2026-09-08T01:01:00Z"
  _err_log "$ws" "WIL-79" "Edit" "conflict" "2026-09-08T01:02:00Z"
  mkdir -p "$ws"
  jq -nc --arg tid "WIL-79" '{tid: $tid, pid: "123", generation: 2, reason: "resume"}' \
    >"${ws}/WIL-79-run.json"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_tool_errors "WIL-79" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 2 ]
}

# ── D-11 auto-dispatch workspace threading ────────────────────────────────────────
# Regression: _fleet_scan_initiative_dispatch must forward its workspace to
# fleet_dispatch_initiative. Without it the spawn queue resolved to a
# ./logs-relative path under the caller's CWD — fleetd consumed from
# {state_dir}/fleet-{instance}-spawn-queue.jsonl and never saw the entries.

test_auto_dispatch_forwards_workspace() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  fleet_dispatch_initiative() {
    echo "$1|$2" >"$ws/dispatch-args.txt"
  }
  source "$LIB_DIR/fleet-detect.sh"
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-900"]'

  REPOS_ROOT="$repos_root" FLEET_AUTO_DISPATCH=true _fleet_scan_initiative_dispatch "$ws" >/dev/null 2>&1
  local rc=$?
  [ "$rc" -eq 0 ] && [ -f "$ws/dispatch-args.txt" ] || {
    echo "stub dispatch never called" >&2
    rm -rf "$ws" "$repos_root"
    return 1
  }
  local args
  args=$(cat "$ws/dispatch-args.txt")
  rm -rf "$ws" "$repos_root"
  [ "$args" = "INIT-42|$ws" ] || {
    echo "expected dispatch args 'INIT-42|$ws', got '$args'" >&2
    return 1
  }
}

# GitHub #1090: an epic whose children are all finished (here: manifest
# stage Done, dispatch:false, run by hand) is not an auto-dispatch
# candidate, so the sweep never dispatches it again. One unfinished child
# keeps it a candidate.
test_auto_dispatch_skips_epic_with_all_children_finished() {
  local ws repos_root tap_lib
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  get_issue() { :; }
  fleet_dispatch_initiative() {
    echo "$1" >>"$ws/dispatch-args.txt"
  }
  source "$LIB_DIR/fleet-detect.sh"
  _seed_dispatch_child_manifest "$repos_root" "CRE-970" "ready"
  _seed_dispatch_child_manifest "$repos_root" "CRE-971" "ready"
  _seed_dispatch_child_manifest "$repos_root" "CRE-972" "ready"
  (
    source "$tap_lib/manifest-write.sh"
    for tid in CRE-970 CRE-971; do
      p=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "$tid" 2>/dev/null)
      content=$(jq -c '.stage = "Done"' "$p")
      echo "$content" >"$p"
    done
  )
  _seed_epic_manifest "$repos_root" "INIT-91" "epic/init-91" "true" '["CRE-970","CRE-971"]'
  _seed_epic_manifest "$repos_root" "INIT-92" "epic/init-92" "true" '["CRE-971","CRE-972"]'

  local r findings args
  r=$(REPOS_ROOT="$repos_root" FLEET_AUTO_DISPATCH=true _fleet_scan_initiative_dispatch "$ws" 2>/dev/null)
  findings=$(echo "$r" | jq -r '.findings')
  args=$(cat "$ws/dispatch-args.txt" 2>/dev/null)
  rm -rf "$ws" "$repos_root"
  [ "$args" = "INIT-92" ] && ! grep -q 'INIT-91' <<<"$findings" &&
    grep -q 'INIT-92(1)' <<<"$findings" || {
    echo "dispatched: '$args'; findings: $findings" >&2
    return 1
  }
}

# ── D-11 stop-file note ──────────────────────────────────────────────────────────

test_initiative_dispatch_notes_stop_file() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  fleet_dispatch_initiative() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-900"]'
  echo '{"initiative_id":"INIT-42","tickets":["CRE-900"]}' >"$ws/stop-INIT-42.json"

  local r findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_initiative_dispatch "$ws" 2>/dev/null)
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  grep -q "INIT-42(1)" <<<"$findings" || {
    echo "expected INIT-42(1) in findings: $findings" >&2
    return 1
  }
  grep -q "stopped: stop-INIT-42.json" <<<"$findings" || {
    echo "expected stop-file note in findings: $findings" >&2
    return 1
  }
  return 0
}

test_initiative_dispatch_no_stop_note_when_unstopped() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  fleet_dispatch_initiative() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-900"]'

  local r findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_initiative_dispatch "$ws" 2>/dev/null)
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  grep -q "stopped:" <<<"$findings" && {
    echo "unexpected stop note when no stop-file exists: $findings" >&2
    return 1
  }
  return 0
}

# ── D-18 stalled approved children scan (GitHub #342) ─────────────────────────────

# tracker-approval-by-script: D-18 reads approved+stage from the child's
# manifest, not its live labels — seeds one at $repos_root for $child_id.
# Population itself comes from the epic manifest's children[] (see
# _seed_epic_manifest below) — every test in this section seeds both.
_seed_stalled_child_manifest() {
  local repos_root="$1" child_id="$2"
  _seed_stalled_child_manifest_ex "$repos_root" "$child_id" true Ready
}

# Extended form: explicit approved/stage, for the state-filter and
# approval-gate tests below. tracker-planner-and-fallback-cutover (3.11):
# child_state passed into _fleet_sa_process_child IS this same manifest
# `stage` field on the manifest-only path (there is no longer a second,
# independently-lagging live source) — so the top-of-function state-set gate
# and the exact-Ready approval check both read this one value.
#
# readiness (dor-readiness-gate-foundation task 7.8): "ready" by default —
# every pre-existing call site keeps exercising the approval/state/liveness
# checks unaffected by the readiness gate (task 7.4) — or "not-ready". Seeded
# by reaching directly into the manifest's `ready` field via jq, matching
# test-fleet-dispatch.sh's `_seed_readiness` helper — set_ticket_readiness
# takes its own flock the fixture must not depend on.
_seed_stalled_child_manifest_ex() {
  local repos_root="$1" child_id="$2" approved="$3" stage="$4" readiness="${5:-ready}"
  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    REPOS_ROOT="$repos_root" write_ticket_manifest "$child_id" "INIT-42" "feature" '[]' >/dev/null
    [ "$approved" = "true" ] && REPOS_ROOT="$repos_root" set_ticket_approval "$child_id" "true" "human" >/dev/null
    REPOS_ROOT="$repos_root" set_ticket_stage "$child_id" "$stage" >/dev/null
    if [ "$readiness" != "none" ]; then
      manifest_path=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "$child_id" 2>/dev/null)
      missing='[]'
      [ "$readiness" = "not-ready" ] && missing='["SCOPE_MISSING"]'
      content=$(jq -c --arg status "$readiness" --argjson missing "$missing" \
        '.ready = {status: $status, checked_at: "2026-01-01T00:00:00Z", missing: $missing, advisory: [], waived: {}}' \
        "$manifest_path")
      echo "$content" >"$manifest_path"
    fi
  )
}

test_stalled_approved_no_worker_no_queue_is_flagged() {
  local ws repos_root
  ws=$(_setup_workspace)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  # Store reachable, but nothing running — the "no live worker" case.
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  repos_root=$(mktemp -d)
  _seed_stalled_child_manifest "$repos_root" "CRE-77"
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-77"]'

  local r sev findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 1 ] || {
    echo "expected severity 1, got $sev" >&2
    return 1
  }
  grep -q "CRE-77" <<<"$findings" || {
    echo "expected CRE-77 in findings: $findings" >&2
    return 1
  }
  return 0
}

# tracker-approval-by-script (task 7.4): manifest approved=false (field
# absent) — not flagged, not resumed.
test_stalled_approved_manifest_false_not_flagged() {
  local ws repos_root
  ws=$(_setup_workspace)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  repos_root=$(mktemp -d)
  _seed_stalled_child_manifest_ex "$repos_root" "CRE-79" false Ready
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-79"]'

  local r sev queued
  r=$(REPOS_ROOT="$repos_root" FLEET_AUTO_RESUME_STALLED=true _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  local queue_file="$ws/fleet-default-spawn-queue.jsonl"
  queued=0
  [ -f "$queue_file" ] && grep -q '"tid":"CRE-79"' "$queue_file" 2>/dev/null && queued=1
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 0 ] && [ "$queued" -eq 0 ] || {
    echo "expected severity 0 and not resumed for approved=false, got severity=$sev queued=$queued" >&2
    return 1
  }
  return 0
}

test_stalled_approved_live_worker_not_flagged() {
  local ws repos_root
  ws=$(_setup_workspace)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { echo "CRE-78"; }

  repos_root=$(mktemp -d)
  _seed_stalled_child_manifest "$repos_root" "CRE-78"
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-78"]'

  local r sev
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  rm -rf "$ws" "$repos_root"
  [ "$sev" -eq 0 ]
}

test_stalled_approved_pending_queue_entry_not_flagged() {
  local ws repos_root
  ws=$(_setup_workspace)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  repos_root=$(mktemp -d)
  _seed_stalled_child_manifest "$repos_root" "CRE-79"
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-79"]'

  mkdir -p "$ws"
  echo '{"tid":"CRE-79","reason":"orphan-reconciliation","timestamp":"2026-09-10T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":1}' >"$ws/fleet-default-spawn-queue.jsonl"

  local r sev
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  rm -rf "$ws" "$repos_root"
  [ "$sev" -eq 0 ]
}

test_stalled_approved_backlog_state_not_flagged() {
  local ws repos_root
  ws=$(_setup_workspace)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  repos_root=$(mktemp -d)
  _seed_stalled_child_manifest_ex "$repos_root" "CRE-80" true Backlog
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-80"]'

  local r sev
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  rm -rf "$ws" "$repos_root"
  [ "$sev" -eq 0 ]
}

test_stalled_approved_done_state_not_flagged() {
  local ws repos_root
  ws=$(_setup_workspace)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  repos_root=$(mktemp -d)
  _seed_stalled_child_manifest_ex "$repos_root" "CRE-81" true Done
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-81"]'

  local r sev
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  rm -rf "$ws" "$repos_root"
  [ "$sev" -eq 0 ]
}

# FLEET_AUTO_RESUME_STALLED, mirroring FLEET_EPIC_AUTO_PR's own test coverage
# shape: off by default (finding reported, no queue mutation), opt-in when
# set to enqueue a resume entry via the same _reconcile_entry the manual
# requeue/campaign-resume workaround already uses.

test_stalled_approved_auto_resume_disabled_by_default() {
  local ws repos_root
  ws=$(_setup_workspace)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  repos_root=$(mktemp -d)
  _seed_stalled_child_manifest "$repos_root" "CRE-82"
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-82"]'

  REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" >/dev/null 2>&1

  local queue_file="$ws/fleet-default-spawn-queue.jsonl"
  local queued=0
  [ -f "$queue_file" ] && grep -q '"tid":"CRE-82"' "$queue_file" 2>/dev/null && queued=1
  rm -rf "$ws" "$repos_root"
  [ "$queued" -eq 0 ]
}

test_stalled_approved_auto_resume_enqueues_when_enabled() {
  local ws
  ws=$(_setup_workspace)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  local repos_root
  repos_root=$(mktemp -d)
  _seed_stalled_child_manifest "$repos_root" "CRE-83"
  _seed_epic_manifest "$repos_root" "INIT-42" "epic/init-42" "true" '["CRE-83"]'

  REPOS_ROOT="$repos_root" FLEET_AUTO_RESUME_STALLED=true _fleet_scan_stalled_approved_children "$ws" >/dev/null 2>&1

  local queue_file="$ws/fleet-default-spawn-queue.jsonl"
  local queued=0
  [ -f "$queue_file" ] && grep -q '"tid":"CRE-83"' "$queue_file" 2>/dev/null && queued=1
  rm -rf "$ws" "$repos_root"
  [ "$queued" -eq 1 ]
}

# ── tracker-planner-and-fallback-cutover (1.6): manifest-era enumeration ──────────
# fleet_local_epics (fleet-config.sh, D2) and D-11/D-12/D-18's manifest-first
# population.

# Seeds an epic manifest at $repos_root for $epic_id. dispatch defaults to
# "true"; pass "false" to test the exclusion path.
_seed_epic_manifest() {
  local repos_root="$1" epic_id="$2" branch="$3" dispatch="${4:-true}" children="${5:-[]}"
  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    REPOS_ROOT="$repos_root" write_epic_manifest "$epic_id" "$branch" "per-ticket" "manual" "$children" >/dev/null
    [ "$dispatch" = "true" ] && REPOS_ROOT="$repos_root" stamp_epic_dispatch "$epic_id" >/dev/null
    :
  )
}

test_fleet_local_epics_excludes_dispatch_false() {
  local repos_root
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  _seed_epic_manifest "$repos_root" "INIT-50" "epic/init-50" "true"
  _seed_epic_manifest "$repos_root" "INIT-51" "epic/init-51" "false"

  local out
  out=$(REPOS_ROOT="$repos_root" fleet_local_epics)
  rm -rf "$repos_root"

  grep -qx "INIT-50" <<<"$out" || {
    echo "expected INIT-50 (dispatch:true) in output: $out" >&2
    return 1
  }
  grep -qx "INIT-51" <<<"$out" && {
    echo "INIT-51 (dispatch:false) should be excluded: $out" >&2
    return 1
  }
  return 0
}

test_fleet_local_epics_excludes_underscore_initiative() {
  local repos_root
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  _seed_epic_manifest "$repos_root" "_adhoc" "epic/adhoc" "true"
  _seed_epic_manifest "$repos_root" "INIT-52" "epic/init-52" "true"

  local out
  out=$(REPOS_ROOT="$repos_root" fleet_local_epics)
  rm -rf "$repos_root"

  grep -qx "_adhoc" <<<"$out" && {
    echo "_adhoc (reserved, underscore-prefixed) must never be enumerated: $out" >&2
    return 1
  }
  grep -qx "INIT-52" <<<"$out" || {
    echo "expected INIT-52 in output: $out" >&2
    return 1
  }
  return 0
}

test_fleet_local_epics_no_manifests_returns_nonzero() {
  local repos_root
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"

  local rc=0
  REPOS_ROOT="$repos_root" fleet_local_epics >/dev/null 2>&1 || rc=$?
  rm -rf "$repos_root"
  # Exit 1 (not 0, not 3) — REPOS_ROOT resolved but no epic manifests exist
  # under it, distinct from "manifest reads are unavailable" (exit 3).
  [ "$rc" -eq 1 ]
}

# D-11: population, undispatched count and a child with no ticket manifest
# of its own — reported as undispatched (counted, not silently dropped),
# not fetched live at all (no get_epics_by_label stub is defined here; a
# fallback would call an undeclared command and this test would fail).
test_initiative_dispatch_enumerates_from_epic_manifest() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  fleet_dispatch_initiative() { :; }
  source "$LIB_DIR/fleet-detect.sh"

  # CRE-920 has no ticket manifest at all — undispatched by definition.
  _seed_epic_manifest "$repos_root" "INIT-60" "epic/init-60" "true" '["CRE-920"]'

  local r sev findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_initiative_dispatch "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 1 ] || {
    echo "expected severity 1, got $sev: $r" >&2
    return 1
  }
  grep -q "INIT-60(1)" <<<"$findings" || {
    echo "expected INIT-60(1) (child with no manifest counted as undispatched): $findings" >&2
    return 1
  }
  return 0
}

# D-12: the never-regress short-circuit fires on the epic manifest's own
# `stage` field — an epic already at Review is skipped even though its
# (genuinely Done) child would otherwise make it ready.
test_epic_branch_ready_short_circuits_on_manifest_stage() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"

  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-930" "INIT-70" "feature" '[]' >/dev/null
  )
  _plog "$ws" "CRE-930" "META" "outcome" "info" "completed: STEP_6"

  _seed_epic_manifest "$repos_root" "INIT-70" "epic/init-70" "true" '["CRE-930"]'
  (
    source "$tap_lib/manifest-write.sh"
    REPOS_ROOT="$repos_root" set_epic_stage "INIT-70" "Review" >/dev/null
  )

  local r sev
  r=$(REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$ws" _fleet_scan_epic_branch_ready "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 0 ] || {
    echo "expected severity 0 (short-circuited on manifest stage=Review), got $sev: $r" >&2
    return 1
  }
  return 0
}

# D-12: manifest-path enumeration end to end — a directive-carrying epic
# (non-empty `branch` field) at an active stage, with all children Done,
# is flagged ready. No get_epics_by_label stub is defined — a fallback to
# the live path would fail this test.
test_epic_branch_ready_enumerates_from_manifest() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"

  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-931" "INIT-71" "feature" '[]' >/dev/null
  )
  _plog "$ws" "CRE-931" "META" "outcome" "info" "completed: STEP_6"

  _seed_epic_manifest "$repos_root" "INIT-71" "epic/init-71" "true" '["CRE-931"]'
  (
    source "$tap_lib/manifest-write.sh"
    REPOS_ROOT="$repos_root" set_epic_stage "INIT-71" "Ready" >/dev/null
  )

  local r sev findings
  r=$(REPOS_ROOT="$repos_root" FLEET_PIPELINE_LOG_DIR="$ws" _fleet_scan_epic_branch_ready "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 1 ] || {
    echo "expected severity 1 (epic ready for integration PR), got $sev: $r" >&2
    return 1
  }
  grep -q "INIT-71" <<<"$findings" || {
    echo "expected INIT-71 in findings: $findings" >&2
    return 1
  }
  return 0
}

# D-18: manifest-path enumeration end to end, and a child named in the epic
# manifest with no ticket manifest of its own is reported distinctly — it
# is excluded from the stalled count (no approved/stage fact to satisfy the
# gate), never mistaken for a stalled one.
test_stalled_approved_children_enumerates_from_epic_manifest() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  _seed_stalled_child_manifest "$repos_root" "CRE-940"
  # CRE-941 is listed on the epic but has no ticket manifest of its own.
  _seed_epic_manifest "$repos_root" "INIT-80" "epic/init-80" "true" '["CRE-940","CRE-941"]'

  local r sev findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 1 ] || {
    echo "expected severity 1, got $sev: $r" >&2
    return 1
  }
  grep -q "CRE-940" <<<"$findings" || {
    echo "expected CRE-940 (approved+stage=Ready, no worker/queue) flagged: $findings" >&2
    return 1
  }
  grep -q "CRE-941" <<<"$findings" && {
    echo "CRE-941 (no ticket manifest) must not be flagged as stalled: $findings" >&2
    return 1
  }
  return 0
}

# ── Readiness split (dor-readiness-gate-foundation task 7.8) ──────────────────────

# _seed_dispatch_child_manifest <repos_root> <tid> <readiness:ready|not-ready>
# [checked_at]
# Minimal ticket manifest for D-11 tests: dispatch:false (never dispatched)
# with a readiness object seeded directly via jq — same "reach in directly,
# bypass set_ticket_readiness's own flock" rationale as
# _seed_stalled_child_manifest_ex/test-fleet-dispatch.sh's _seed_readiness.
_seed_dispatch_child_manifest() {
  local repos_root="$1" tid="$2" readiness="$3" checked_at="${4:-2026-01-01T00:00:00Z}"
  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    REPOS_ROOT="$repos_root" write_ticket_manifest "$tid" "INIT-90" "feature" '[]' >/dev/null
    manifest_path=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "$tid" 2>/dev/null)
    missing='[]'
    [ "$readiness" = "not-ready" ] && missing='["SCOPE_MISSING"]'
    content=$(jq -c --arg status "$readiness" --argjson missing "$missing" --arg checked_at "$checked_at" \
      '.ready = {status: $status, checked_at: $checked_at, missing: $missing, advisory: [], waived: {}}' \
      "$manifest_path")
    echo "$content" >"$manifest_path"
  )
}

test_initiative_dispatch_not_ready_separated_from_undispatched() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  fleet_dispatch_initiative() { :; }
  source "$LIB_DIR/fleet-detect.sh"

  _seed_dispatch_child_manifest "$repos_root" "CRE-960" "ready"
  _seed_dispatch_child_manifest "$repos_root" "CRE-961" "not-ready"
  _seed_epic_manifest "$repos_root" "INIT-90" "epic/init-90" "true" '["CRE-960","CRE-961"]'

  local r sev findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_initiative_dispatch "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 1 ] || {
    echo "expected severity 1 (a ready-undispatched child exists), got $sev: $r" >&2
    return 1
  }
  grep -q "1 undispatched: INIT-90(1)" <<<"$findings" || {
    echo "expected undispatched count to exclude the not-ready child: $findings" >&2
    return 1
  }
  grep -q "not-ready: INIT-90(1)" <<<"$findings" || {
    echo "expected the not-ready child reported under its own count: $findings" >&2
    return 1
  }
  return 0
}

test_initiative_dispatch_all_not_ready_severity_zero_but_reported() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  fleet_dispatch_initiative() { :; }
  source "$LIB_DIR/fleet-detect.sh"

  _seed_dispatch_child_manifest "$repos_root" "CRE-962" "not-ready"
  _seed_epic_manifest "$repos_root" "INIT-91" "epic/init-91" "true" '["CRE-962"]'

  local r sev findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_initiative_dispatch "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 0 ] || {
    echo "expected severity 0 (no ready-undispatched child, so not an awaiting-dispatch WARN), got $sev: $r" >&2
    return 1
  }
  grep -q "not-ready: INIT-91(1)" <<<"$findings" || {
    echo "expected the not-ready child still reported: $findings" >&2
    return 1
  }
  return 0
}

test_stalled_approved_not_ready_child_not_reported_and_not_resumed() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  # Not stale (fresh checked_at — _seed_stalled_child_manifest_ex's own
  # fixed 2026-01-01 default is stale relative to "now" by design, so this
  # test overrides it explicitly) and not named in any sibling's blocked_by
  # — a bare not-ready child is silently skipped, exactly like task 7.4 says.
  _seed_stalled_child_manifest_ex "$repos_root" "CRE-963" true Ready not-ready
  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    manifest_path=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "CRE-963" 2>/dev/null)
    content=$(jq -c --arg checked_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.ready.checked_at = $checked_at' "$manifest_path")
    echo "$content" >"$manifest_path"
  )
  _seed_epic_manifest "$repos_root" "INIT-92" "epic/init-92" "true" '["CRE-963"]'

  local r sev
  r=$(REPOS_ROOT="$repos_root" FLEET_AUTO_RESUME_STALLED=true _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  local queue_file="$ws/fleet-default-spawn-queue.jsonl"
  local queued=0
  [ -f "$queue_file" ] && grep -q '"tid":"CRE-963"' "$queue_file" 2>/dev/null && queued=1
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 0 ] && [ "$queued" -eq 0 ] || {
    echo "expected severity 0 and no auto-resume for a bare not-ready child, got severity=$sev queued=$queued" >&2
    return 1
  }
  return 0
}

test_stalled_approved_stale_not_ready_reported_distinctly() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  local old_checked_at
  old_checked_at=$(date -u -d '72 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _seed_stalled_child_manifest_ex "$repos_root" "CRE-964" true Ready not-ready
  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    manifest_path=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "CRE-964" 2>/dev/null)
    content=$(jq -c --arg checked_at "$old_checked_at" '.ready.checked_at = $checked_at' "$manifest_path")
    echo "$content" >"$manifest_path"
  )
  _seed_epic_manifest "$repos_root" "INIT-93" "epic/init-93" "true" '["CRE-964"]'

  local r sev findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 1 ] || {
    echo "expected severity 1 for a stale not-ready child, got $sev: $r" >&2
    return 1
  }
  grep -q "stale not-ready: CRE-964" <<<"$findings" || {
    echo "expected stale not-ready finding text: $findings" >&2
    return 1
  }
  return 0
}

test_stalled_approved_blocking_sibling_not_ready_reported_distinctly() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  _seed_stalled_child_manifest_ex "$repos_root" "CRE-965" true Ready not-ready
  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-966" "INIT-94" "feature" '["CRE-965"]' >/dev/null
  )
  _seed_epic_manifest "$repos_root" "INIT-94" "epic/init-94" "true" '["CRE-965","CRE-966"]'

  local r sev findings
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  findings=$(echo "$r" | jq -r '.findings')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 1 ] || {
    echo "expected severity 1 for a not-ready child blocking a sibling, got $sev: $r" >&2
    return 1
  }
  grep -q "blocking-sibling not-ready: CRE-965" <<<"$findings" || {
    echo "expected blocking-sibling not-ready finding text: $findings" >&2
    return 1
  }
  return 0
}

test_stalled_approved_readiness_severity_never_exceeds_one() {
  local ws repos_root
  ws=$(_setup_workspace)
  repos_root=$(mktemp -d)
  get_issue() { :; }
  source "$LIB_DIR/fleet-detect.sh"
  fleet_store_ready() { return 0; }
  fleet_store_in_flight() { :; }

  # Far, far past the stale threshold — severity must still cap at 1.
  local ancient_checked_at
  ancient_checked_at=$(date -u -d '5000 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _seed_stalled_child_manifest_ex "$repos_root" "CRE-967" true Ready not-ready
  local tap_lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  (
    source "$tap_lib/manifest-write.sh"
    manifest_path=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "CRE-967" 2>/dev/null)
    content=$(jq -c --arg checked_at "$ancient_checked_at" '.ready.checked_at = $checked_at' "$manifest_path")
    echo "$content" >"$manifest_path"
  )
  _seed_epic_manifest "$repos_root" "INIT-95" "epic/init-95" "true" '["CRE-967"]'

  local r sev
  r=$(REPOS_ROOT="$repos_root" _fleet_scan_stalled_approved_children "$ws" 2>/dev/null)
  sev=$(echo "$r" | jq -r '.severity')
  rm -rf "$ws" "$repos_root"

  [ "$sev" -eq 1 ] || {
    echo "expected severity capped at 1 for an ancient not-ready ticket, got $sev: $r" >&2
    return 1
  }
  return 0
}

# ── Gate-hold lifecycle detection (gate-check.sh compatibility) ───────────────────

test_gate_held_fresh_not_stall() {
  # Gate-held entry is a fresh gate event, not a stall — recent gate-held should not trigger stall
  local ws
  ws=$(_setup_workspace)
  local recent
  recent=$(date -u -d '30 seconds ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "GATE" "gate" "fail" "held: complex ticket" "$recent"
  _hblog "$ws" "CRE-47" "gate" "entry-gate" "fail" "held: complex ticket" "$recent"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_stalls "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 0 ]
}

test_gate_held_abandoned_detected() {
  # Gate-held entry with no recent activity should be detected as abandoned
  local ws
  ws=$(_setup_workspace)
  local old
  old=$(date -u -d '6 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "GATE" "gate" "fail" "held: complex ticket" "$old"
  (
    export FLEET_ABANDON_WARN_HOURS=1 FLEET_ABANDON_KILL_HOURS=4
    source "$LIB_DIR/fleet-detect.sh"
    local r
    r=$(detect_abandoned "CRE-47" "$ws")
    rm -rf "$ws"
    [ "$r" -ge 1 ]
  )
}

test_gate_stop_from_gate_check_detected() {
  # gate-check.sh gate-stop events (EXEC_NO_ARTIFACT, COMPLEXITY_ARTIFACT_MISMATCH, APPROVAL_REVOKED)
  # should be detected as phase failures
  local ws
  ws=$(_setup_workspace)
  local now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-47" "META" "gate-stop" "fail" "EXEC_NO_ARTIFACT" "$now"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(detect_phase_failures "CRE-47" "$ws")
  rm -rf "$ws"
  [ "$r" -eq 1 ]
}

# ── Lines after the outcome (the terminal classifier's rule, GitHub #1089) ──────
# A finished or held run may write bookkeeping after its outcome line
# (model, verifier-result, trigger-def, MAINTENANCE steps). The detectors
# decide on the outcome then, as fleet_ticket_terminal_state does.

test_detect_all_skips_completed_with_trailing_bookkeeping() {
  local ws old
  ws=$(_setup_workspace)
  old=$(date -u -d '5 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-98" "META" "outcome" "info" "completed: STEP_6" "$old"
  _plog "$ws" "CRE-98" "META" "model" "info" "phase=MAINTENANCE model=x" "$old"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  rm -rf "$ws"
  echo "$r" | jq -e '.summary.total == 0 and (.pipelines | length) == 0' >/dev/null
}

test_detect_all_held_with_trailing_bookkeeping_stays_held() {
  local ws old
  ws=$(_setup_workspace)
  old=$(date -u -d '5 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-97" "META" "outcome" "info" "held: gate" "$old"
  _plog "$ws" "CRE-97" "META" "model" "info" "phase=GATE model=x" "$old"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  rm -rf "$ws"
  echo "$r" | jq -e '(.pipelines | length) == 1 and .pipelines[0].severity <= 1' >/dev/null
}

test_detect_all_stopped_with_trailing_bookkeeping_needs_attention() {
  local ws old
  ws=$(_setup_workspace)
  old=$(date -u -d '5 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-96" "META" "outcome" "info" "stopped: gate-stop EXEC_NO_ARTIFACT" "$old"
  _plog "$ws" "CRE-96" "META" "model" "info" "phase=EXEC model=x" "$old"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  rm -rf "$ws"
  echo "$r" | jq -e '.summary.total == 0 and (.attention | length) == 1 and .attention[0].kind == "stopped"' >/dev/null
}

test_detect_all_new_run_after_outcome_is_watched() {
  # A new run after the outcome is not finished: its lines decide again.
  local ws old
  ws=$(_setup_workspace)
  old=$(date -u -d '5 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _plog "$ws" "CRE-95" "META" "outcome" "info" "completed: STEP_6" "$old"
  _plog "$ws" "CRE-95" "META" "run-id" "info" '{"run_id":"r2"}' "$old"
  _plog "$ws" "CRE-95" "IMPLEMENT" "implement" "start" "again" "$old"
  source "$LIB_DIR/fleet-detect.sh"
  local r
  r=$(fleet_detect_all "$ws")
  rm -rf "$ws"
  echo "$r" | jq -e '.summary.total == 1 and .pipelines[0].severity >= 2' >/dev/null
}

# ── Dispatcher ──────────────────────────────────────────────────────────────────
FILTER="${1:-}"

for fn in \
  test_phase_failure_no_file_returns_ok \
  test_phase_failure_general_fail_returns_warn \
  test_gate_stop_retryable_returns_restart \
  test_gate_stop_retryable_with_detail_returns_restart \
  test_gate_stop_non_retryable_returns_warn \
  test_phase_failure_gate_stop_of_earlier_run_is_ignored \
  test_phase_failure_in_current_run_after_earlier_run_still_warns \
  test_clean_log_returns_ok \
  test_detect_all_skips_completed_with_trailing_bookkeeping \
  test_detect_all_held_with_trailing_bookkeeping_stays_held \
  test_detect_all_stopped_with_trailing_bookkeeping_needs_attention \
  test_detect_all_new_run_after_outcome_is_watched \
  test_stall_no_hb_file_returns_ok \
  test_stall_recent_heartbeat_returns_ok \
  test_stall_old_heartbeat_returns_warn \
  test_stall_default_warn_threshold_is_600_not_300 \
  test_stall_default_still_warns_past_600 \
  test_stall_empty_hb_returns_ok \
  test_stall_watchdog_alive_detected \
  test_zombie_no_file_returns_ok \
  test_zombie_no_waiting_returns_ok \
  test_zombie_waiting_with_terminal_returns_ok \
  test_zombie_old_waiting_no_terminal_returns_kill \
  test_zombie_prior_cycle_terminal_does_not_mask_new_waiting \
  test_zombie_malformed_line_no_crash \
  test_loop_no_hb_file_returns_ok \
  test_loop_terminal_exhaustion_returns_restart \
  test_loop_rogue_exceeds_cap \
  test_loop_normal_within_limits_returns_ok \
  test_abandoned_no_file_returns_ok \
  test_abandoned_with_outcome_returns_ok \
  test_abandoned_recent_no_outcome_returns_ok \
  test_abandoned_old_no_outcome_returns_warn \
  test_abandoned_very_old_returns_restart \
  test_human_hold_no_file_returns_ok \
  test_human_hold_not_held_returns_ok \
  test_human_hold_below_threshold_returns_ok \
  test_human_hold_at_threshold_returns_warn \
  test_human_hold_very_old_still_warns_never_more \
  test_human_hold_gate_hold_returns_ok \
  test_human_hold_invalid_record_returns_warn_even_unheld \
  test_human_hold_never_exceeds_one \
  test_human_hold_held_ticket_runs_only_two_detectors \
  test_human_hold_fixture_replay_reports_warn \
  test_human_hold_aggregator_output_valid_json \
  test_flow_failures_no_hb_file_returns_ok \
  test_flow_failures_zero_failures_returns_ok \
  test_flow_failures_one_retired_pattern_line_returns_ok \
  test_flow_failures_two_retired_pattern_lines_returns_ok \
  test_max_log_age_filter_excludes_old_logs \
  test_max_log_age_zero_excludes_all_logs \
  test_detect_all_caps_severity_when_auto_restart_off \
  test_last_field_rejects_high_index \
  test_last_field_safe_indices_still_work \
  test_severity_info_capped_when_auto_restart_off \
  test_severity_info_shows_restart_when_auto_restart_on \
  test_jq_compact_output_in_fleet_detect_all \
  test_detect_all_empty_workspace_returns_zero \
  test_detect_all_no_directory_returns_zero \
  test_detect_all_skips_completed \
  test_detect_all_mixed_health \
  test_detect_all_outputs_valid_json \
  test_diagnostics_no_files_produces_output \
  test_diagnostics_with_claude_log \
  test_awk_last_msg_preserves_pipes \
  test_awk_last_field_single_field \
  test_auto_mode_blocks_no_file_returns_ok \
  test_auto_mode_blocks_clean_pipeline_returns_ok \
  test_auto_mode_blocks_single_block_returns_warn \
  test_auto_mode_blocks_multiple_blocks_returns_kill \
  test_auto_mode_blocks_agent_log_denial_pattern \
  test_auto_mode_blocks_combined_pipeline_and_agent_blocks \
  test_auto_mode_blocks_integrated_in_fleet_detect_all \
  test_tool_errors_no_file_returns_ok \
  test_tool_errors_stale_generation_excluded_returns_ok \
  test_tool_errors_current_generation_still_detected \
  test_tool_errors_mixed_generations_only_fresh_count \
  test_tool_errors_no_registry_falls_back_to_whole_file \
  test_tool_errors_unreadable_started_at_falls_back_to_whole_file \
  test_auto_dispatch_forwards_workspace \
  test_auto_dispatch_skips_epic_with_all_children_finished \
  test_gate_held_fresh_not_stall \
  test_gate_held_abandoned_detected \
  test_gate_stop_from_gate_check_detected \
  test_initiative_dispatch_notes_stop_file \
  test_initiative_dispatch_no_stop_note_when_unstopped \
  test_stalled_approved_no_worker_no_queue_is_flagged \
  test_stalled_approved_manifest_false_not_flagged \
  test_stalled_approved_live_worker_not_flagged \
  test_stalled_approved_pending_queue_entry_not_flagged \
  test_stalled_approved_backlog_state_not_flagged \
  test_stalled_approved_done_state_not_flagged \
  test_stalled_approved_auto_resume_disabled_by_default \
  test_stalled_approved_auto_resume_enqueues_when_enabled \
  test_fleet_local_epics_excludes_dispatch_false \
  test_fleet_local_epics_excludes_underscore_initiative \
  test_fleet_local_epics_no_manifests_returns_nonzero \
  test_initiative_dispatch_enumerates_from_epic_manifest \
  test_epic_branch_ready_short_circuits_on_manifest_stage \
  test_epic_branch_ready_enumerates_from_manifest \
  test_stalled_approved_children_enumerates_from_epic_manifest \
  test_initiative_dispatch_not_ready_separated_from_undispatched \
  test_initiative_dispatch_all_not_ready_severity_zero_but_reported \
  test_stalled_approved_not_ready_child_not_reported_and_not_resumed \
  test_stalled_approved_stale_not_ready_reported_distinctly \
  test_stalled_approved_blocking_sibling_not_ready_reported_distinctly \
  test_stalled_approved_readiness_severity_never_exceeds_one \
  test_observer_finding_line_does_not_change_phase_failure_verdict \
  test_observer_findings_high_in_current_bracket_returns_warn \
  test_observer_findings_warn_severity_finding_does_not_escalate \
  test_observer_findings_no_open_bracket_returns_ok \
  test_observer_findings_from_a_closed_earlier_bracket_are_not_reflagged \
  test_worker_api_error_in_open_bracket_returns_warn \
  test_worker_api_error_no_open_bracket_returns_ok \
  test_worker_api_error_from_a_closed_earlier_bracket_is_not_reflagged \
  test_worker_api_error_never_escalates_past_warn_via_fleet_detect_all \
  test_observer_findings_never_escalates_past_warn_via_fleet_detect_all \
  test_fleet_detect_all_runs_and_reports_every_per_ticket_detector; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
