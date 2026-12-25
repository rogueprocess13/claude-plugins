#!/usr/bin/env bash
# test-fleet-reconcile.sh — unit tests for fleet-reconcile.sh
# (fleetd startup orphan reconciliation).
# Usage: bash test-fleet-reconcile.sh [test_name_filter]
set -eo pipefail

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

# ── CI-safe declare guards ─────────────────────────────────────────────────────
if ! declare -f _plog >/dev/null 2>&1; then
  _plog() {
    # file phase step status msg — deterministic append
    local file="$1" phase="$2" step="$3" status="$4" msg="$5"
    mkdir -p "$(dirname "$file")"
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|${phase}|${step}|${status}|${msg}" >>"$file"
  }
fi
if ! declare -f hb_decision >/dev/null 2>&1; then
  hb_decision() { :; }
fi

source "$LIB_DIR/fleet-reconcile.sh"

# ── Helpers ─────────────────────────────────────────────────────────────────────

_setup_workspace() {
  mktemp -d
}

# Write one pipeline log line: _plog_line <log_file> <phase> <step> <status> <msg>
_plog_line() {
  local file="$1" phase="$2" step="$3" status="$4" msg="$5"
  mkdir -p "$(dirname "$file")"
  echo "2026-08-17T10:00:00Z|${phase}|${step}|${status}|${msg}" >>"$file"
}

# Derive the queue file the same way the dispatch/reconcile paths do.
_reconcile_queue_file() {
  local ws="$1"
  FLEET_INSTANCE_ID="${FLEET_INSTANCE_ID:-test-reconcile}" _fleet_queue_file "$ws"
}

# Env every reconciliation test runs under: auto-restart on (fleet_can_restart
# gate), mutex dir pointed at a nonexistent path (no false defer).
_reconcile_env() {
  local ws="$1"
  export FLEET_AUTO_RESTART=true
  export TICKET_FLOW_LOCK_DIR="$ws/no-flow-locks"
  export FLEET_PIPELINE_LOG_DIR="$ws"
}

# ── Classification tests (fleet_ticket_terminal_state) ─────────────────────────

test_classify_done() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-9-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "$log_file" "META" "outcome" "info" "completed: STEP_6"

  local state
  state=$(fleet_ticket_terminal_state "CRE-9" "$log_file")
  [ "$state" = "done" ] || {
    echo "expected done, got $state" >&2
    return 1
  }
}

# GitHub #314: fleet-controller's own orphan-reconciliation appends
# META|fleet-restart|... to a completed ticket's log (e.g. a week after it
# shipped, misreading "no recent heartbeat" as an orphan signal). Before the
# fix, `_last_effective_line` only skipped a trailing `worker-exit` run, so
# this restart marker became the new "effective last line" and the ticket
# re-classified as incomplete — restart-eligible forever after. Must still
# classify done.
test_classify_done_despite_trailing_fleet_restart_line() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-15-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "$log_file" "META" "outcome" "info" "completed: STEP_6"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart orphan-reconciliation"

  local state
  state=$(fleet_ticket_terminal_state "CRE-15" "$log_file")
  [ "$state" = "done" ] || {
    echo "expected done, got $state" >&2
    return 1
  }
}

# A ticket opened again after a completed run, before its new run wrote
# `META|run-id`: the completed outcome no longer decides (the pipeline's
# detect-resume.sh reads these shapes the same way). One log per shape.
test_classify_reopened_after_completed_is_not_done() {
  local ws shape state n=0 bad=0
  ws=$(_setup_workspace)
  while IFS= read -r shape; do
    [ -n "$shape" ] || continue
    n=$((n + 1))
    local log_file="${ws}/CRE-R${n}-pipeline.log"
    _plog_line "$log_file" "META" "run-id" "info" '{"run_id":"r1"}'
    _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
    _plog_line "$log_file" "META" "outcome" "info" "completed: STEP_6"
    _plog_line "$log_file" "META" "tokens" "info" "in=1 out=2"
    echo "2026-12-24T10:00:00Z|${shape}" >>"$log_file"
    _plog_line "$log_file" "META" "model" "info" "x"
    state=$(fleet_ticket_terminal_state "CRE-R${n}" "$log_file")
    [ "$state" = "incomplete" ] || {
      echo "${shape}: expected incomplete, got ${state}" >&2
      bad=1
    }
  done <<'SHAPES'
META|trigger-def|info|uat-fail:{"from":["UAT"],"to":"Ready"}
META|trigger-def|info|re-claim:{"to":null}
META|trigger-def|info|human-reject:{"to":"Backlog"}
META|trigger-def|info|human-approve:{"to":"Ready"}
META|trigger-def|info|pr-iterate:{"to":"Ready"}
META|trigger-def|info|needs-info:{"to":null}
META|trigger-def|info|a-trigger-nobody-listed
META|ticket-start|info|by=person epoch=1 from-line=9
META|verify-attempts-reset|info|a person asked
META|human-hold|waiting|{"hold_id":"h1"}
SHAPES
  [ "$n" -eq 10 ] && [ "$bad" -eq 0 ]
}

# What a reopen shape does not change: the two triggers that close a finished
# ticket leave it done, and a held or stopped outcome is read as before (a
# `needs-info` trigger and a `human-hold` record follow every `held: human`
# outcome, and must not make the held ticket look resumable).
test_classify_reopen_shapes_leave_other_outcomes_alone() {
  local ws state bad=0 row outcome shape want n=0
  ws=$(_setup_workspace)
  while IFS='~' read -r outcome shape want; do
    [ -n "$outcome" ] || continue
    n=$((n + 1))
    local log_file="${ws}/CRE-K${n}-pipeline.log"
    _plog_line "$log_file" "META" "run-id" "info" '{"run_id":"r1"}'
    _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
    _plog_line "$log_file" "META" "outcome" "info" "$outcome"
    echo "2026-12-24T10:00:00Z|${shape}" >>"$log_file"
    state=$(fleet_ticket_terminal_state "CRE-K${n}" "$log_file")
    [ "$state" = "$want" ] || {
      echo "${outcome} + ${shape}: expected ${want}, got ${state}" >&2
      bad=1
    }
  done <<'ROWS'
completed: STEP_6~META|trigger-def|info|uat-pass:{"to":"Done"}~done
completed: STEP_6~META|trigger-def|info|merge-observed:{"to":"Done"}~done
completed: STEP_6~META|trigger-def|info|uat-pass~done
completed: STEP_6~META|verifier-result|info|PASS~done
held: human~META|trigger-def|info|needs-info:{"to":null}~gate-held
held: human~META|human-hold|waiting|{"hold_id":"h1"}~gate-held
held: gate~META|trigger-def|info|human-approve:{"to":"Ready"}~gate-held
cancelled: by a person~META|trigger-def|info|re-claim:{"to":null}~done
ROWS
  [ "$n" -eq 8 ] && [ "$bad" -eq 0 ]
}

# A bare gate-stop marker with no outcome line: the process died before
# pipeline-finalize.sh could finalize (the CRE-9 incident shape). The gate is
# structural, but its condition may since have been fixed by a human — so it
# classifies gate-stopped, distinct from done, and a scoped resume may retry it.
test_classify_gate_stop() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-8-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  _plog_line "$log_file" "META" "gate-stop" "fail" "EXEC_NO_ARTIFACT"

  local state
  state=$(fleet_ticket_terminal_state "CRE-8" "$log_file")
  [ "$state" = "gate-stopped" ] || {
    echo "expected gate-stopped (condition may be fixable), got $state" >&2
    return 1
  }
}

# The NORMAL gate-stop shape, and the one that matters for real traffic:
# pipeline-finalize.sh runs at every gate-stop exit and writes the log's last
# line as META|outcome|info|stopped: gate-stop <CODE>. That lands in the
# outcome branch, which returns before the bare-marker grep above is ever
# reached — so this case is NOT covered by test_classify_gate_stop, and a fix
# to the grep alone would leave it silently classifying done.
test_classify_gate_stop_clean_exit_outcome_message() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-9-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  _plog_line "$log_file" "META" "gate-stop" "fail" "ZERO_AC"
  _plog_line "$log_file" "META" "outcome" "info" \
    "stopped: gate-stop ZERO_AC — ticket has zero acceptance criteria; nothing verifiable exists"

  local state
  state=$(fleet_ticket_terminal_state "CRE-9" "$log_file")
  [ "$state" = "gate-stopped" ] || {
    echo "expected gate-stopped (clean-exit outcome message), got $state" >&2
    return 1
  }
}

# VERIFY_EXHAUSTED is a gate-stop code like any other and classifies the same
# way. Retrying it can never actually succeed (its attempt counter is derived
# from append-only log history), but that is a resume-eligibility concern —
# classification deliberately does not special-case it (design Decision 4).
test_classify_verify_exhausted_is_gate_stopped() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-12-pipeline.log"
  _plog_line "$log_file" "VERIFY" "verify" "fail" "attempt 2"
  _plog_line "$log_file" "META" "gate-stop" "fail" "VERIFY_EXHAUSTED"
  _plog_line "$log_file" "META" "outcome" "info" "stopped: gate-stop VERIFY_EXHAUSTED"

  local state
  state=$(fleet_ticket_terminal_state "CRE-12" "$log_file")
  [ "$state" = "gate-stopped" ] || {
    echo "expected gate-stopped (no per-code special-casing), got $state" >&2
    return 1
  }
}

# A dead-letter last line wins over a gate-stop marker earlier in the log.
# A ticket that gate-stopped, was retried to the cap and then dead-lettered
# carries BOTH markers; if the gate-stop grep won, the ticket would become
# retry-eligible again under scope and loop past its own restart cap.
test_classify_dead_letter_beats_gate_stop_marker() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-13-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  _plog_line "$log_file" "META" "gate-stop" "fail" "ZERO_AC"
  _plog_line "$log_file" "META" "dead-letter" "warn" "reason=orphaned-after-max-restarts"

  local state
  state=$(fleet_ticket_terminal_state "CRE-13" "$log_file")
  [ "$state" = "done" ] || {
    echo "expected done (dead-letter is terminal even with a gate-stop), got $state" >&2
    return 1
  }
}

# A verified fleet-kill writes META|outcome|...|stopped: fleet-kill (...) — the
# pipeline is resumable (kill = pause, stop-file pin = stop), so it classifies
# incomplete unless a gate-stop marker exists in the log.
test_classify_fleet_kill_resumable() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-9-pipeline.log"
  _plog_line "$log_file" "EXEC" "exec" "start" "mid-flight"
  _plog_line "$log_file" "META" "outcome" "info" "stopped: fleet-kill (SIGTERM); auto-kill"

  local state
  state=$(fleet_ticket_terminal_state "CRE-9" "$log_file")
  [ "$state" = "incomplete" ] || {
    echo "expected incomplete (kill is resumable), got $state" >&2
    return 1
  }
}

test_classify_fleet_kill_after_gate_stop_done() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-8-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  # Gate-stopped, then killed while cleaning up. Not incomplete (the gate is
  # real and a plain resume would hit it again) and not done (the condition
  # may since have been fixed) — the third route to gate-stopped.
  _plog_line "$log_file" "META" "gate-stop" "fail" "EXEC_NO_ARTIFACT"
  _plog_line "$log_file" "META" "outcome" "info" "stopped: fleet-kill (SIGKILL); operator-stop"

  local state
  state=$(fleet_ticket_terminal_state "CRE-8" "$log_file")
  [ "$state" = "gate-stopped" ] || {
    echo "expected gate-stopped (kill over a gate-stopped log), got $state" >&2
    return 1
  }
}

# kill-unverified means the worker may still be running — the kill path itself
# falls through to incomplete; pin it with a test.
test_classify_kill_unverified_incomplete() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-7-pipeline.log"
  _plog_line "$log_file" "EXEC" "exec" "start" "mid-flight"
  _plog_line "$log_file" "META" "kill-unverified" "warn" "still alive after SIGKILL"

  local state
  state=$(fleet_ticket_terminal_state "CRE-7" "$log_file")
  [ "$state" = "incomplete" ] || {
    echo "expected incomplete (kill-unverified), got $state" >&2
    return 1
  }
}

test_classify_gate_held() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-11-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  _plog_line "$log_file" "META" "gate-held" "info" "held"
  _plog_line "$log_file" "META" "outcome" "info" "held: gate"

  local state
  state=$(fleet_ticket_terminal_state "CRE-11" "$log_file")
  [ "$state" = "gate-held" ] || {
    echo "expected gate-held, got $state" >&2
    return 1
  }
}

test_classify_gate_held_crash_before_finalize() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-10-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  # Crash between the held marker and the finalize call — last line is the
  # held marker itself, no outcome yet.
  _plog_line "$log_file" "META" "gate-held" "info" "held"

  local state
  state=$(fleet_ticket_terminal_state "CRE-10" "$log_file")
  [ "$state" = "gate-held" ] || {
    echo "expected gate-held, got $state" >&2
    return 1
  }
}

test_classify_unrecognised_hold_kind_still_gate_held() {
  # Every hold kind means the same thing to this classifier — "parked, not
  # dispatchable" — so an unrecognised future kind must still classify as
  # gate-held via the `held: ` prefix match, never fall through to `done`
  # (which is documented as permanent and never reconsidered).
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-12-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  _plog_line "$log_file" "META" "outcome" "info" "held: some-future-kind"

  local state
  state=$(fleet_ticket_terminal_state "CRE-12" "$log_file")
  [ "$state" = "gate-held" ] || {
    echo "expected gate-held for an unrecognised hold kind, got $state" >&2
    return 1
  }
}

test_classify_incomplete() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-14-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "$log_file" "IMPLEMENT" "implement" "start" "mid-flight"

  local state
  state=$(fleet_ticket_terminal_state "CRE-14" "$log_file")
  [ "$state" = "incomplete" ] || {
    echo "expected incomplete, got $state" >&2
    return 1
  }
}

test_classify_dead_letter_terminal() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-18-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "$log_file" "META" "dead-letter" "warn" "reason=orphaned-after-max-restarts"

  local state
  state=$(fleet_ticket_terminal_state "CRE-18" "$log_file")
  [ "$state" = "done" ] || {
    echo "expected done (dead-letter is terminal), got $state" >&2
    return 1
  }
}

test_classify_missing_log() {
  local ws
  ws=$(_setup_workspace)
  local state
  state=$(fleet_ticket_terminal_state "CRE-0" "${ws}/CRE-0-pipeline.log")
  [ "$state" = "incomplete" ] || {
    echo "expected incomplete for missing log, got $state" >&2
    return 1
  }
}

# ── Reconciliation tests (fleet_reconcile_orphans) ─────────────────────────────

test_orphan_reenqueued_exactly_once() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-14-pipeline.log" "APPRAISE" "appraise" "start" "investigating"

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  [ -f "$queue_file" ] || {
    echo "queue file not created" >&2
    return 1
  }
  local count
  count=$(grep -c '"tid":"CRE-14"' "$queue_file" 2>/dev/null || true)
  [ "$count" = "1" ] || {
    echo "expected exactly one queue entry for CRE-14, got ${count}" >&2
    return 1
  }
  # Entry schema: identical to a normal initial-dispatch entry — no branch/
  # epic fields.
  local entry
  entry=$(grep '"tid":"CRE-14"' "$queue_file" | head -1)
  echo "$entry" | jq -e 'has("branch") or has("epic") or has("base")' >/dev/null 2>&1 && {
    echo "re-enqueue entry carries branch/epic fields: $entry" >&2
    return 1
  }
  echo "$entry" | jq -e '.dispatch_type == "initial" and (.generation >= 1) and (.restarts == 0)' >/dev/null 2>&1 || {
    echo "re-enqueue entry schema mismatch: $entry" >&2
    return 1
  }
  # Restart marker written to the ticket's own log.
  grep -q '|META|fleet-restart|' "${ws}/CRE-14-pipeline.log" || {
    echo "META|fleet-restart| marker missing from pipeline log" >&2
    return 1
  }

  # Run again — already queued now, must not double-enqueue.
  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null
  count=$(grep -c '"tid":"CRE-14"' "$queue_file" 2>/dev/null || true)
  [ "$count" = "1" ] || {
    echo "expected still one queue entry after second pass, got ${count}" >&2
    return 1
  }
  return 0
}

test_done_and_gate_held_left_alone() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-9-pipeline.log" "META" "outcome" "info" "completed: STEP_6"
  _plog_line "${ws}/CRE-11-pipeline.log" "META" "gate-held" "info" "held"
  _plog_line "${ws}/CRE-11-pipeline.log" "META" "outcome" "info" "held: gate"

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  if [ -f "$queue_file" ]; then
    ! grep -q '"tid":"CRE-9"' "$queue_file" 2>/dev/null || {
      echo "completed ticket CRE-9 was re-enqueued" >&2
      return 1
    }
    ! grep -q '"tid":"CRE-11"' "$queue_file" 2>/dev/null || {
      echo "gate-held ticket CRE-11 was re-enqueued" >&2
      return 1
    }
  fi
  return 0
}

# GitHub #314 end-to-end: a genuinely-completed ticket whose log picked up a
# stray META|fleet-restart|... line after its outcome (the exact CRE-15/
# CRE-17/CRE-19/WIL-62 incident shape) must not be re-enqueued by orphan
# reconciliation — it is already done, not an orphan.
test_completed_ticket_with_trailing_fleet_restart_not_reenqueued() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-15-pipeline.log" "META" "outcome" "info" "completed: STEP_6"
  _plog_line "${ws}/CRE-15-pipeline.log" "META" "fleet-restart" "info" "restart orphan-reconciliation"

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  if [ -f "$queue_file" ]; then
    ! grep -q '"tid":"CRE-15"' "$queue_file" 2>/dev/null || {
      echo "completed ticket CRE-15 was re-enqueued despite trailing fleet-restart line" >&2
      return 1
    }
  fi
  return 0
}

test_adopted_live_skipped() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-12-pipeline.log" "IMPLEMENT" "implement" "start" "mid-flight"
  _plog_line "${ws}/CRE-15-pipeline.log" "IMPLEMENT" "implement" "start" "mid-flight"

  # CRE-12 was adopted live by scan_workers.
  fleet_reconcile_orphans "$ws" "$queue_file" "CRE-12" >/dev/null

  if [ -f "$queue_file" ]; then
    ! grep -q '"tid":"CRE-12"' "$queue_file" 2>/dev/null || {
      echo "adopted-live ticket CRE-12 was re-enqueued" >&2
      return 1
    }
  fi
  # The non-adopted orphan must still be re-enqueued.
  [ -f "$queue_file" ] && grep -q '"tid":"CRE-15"' "$queue_file" || {
    echo "non-adopted orphan CRE-15 was not re-enqueued" >&2
    return 1
  }
  return 0
}

# A live worker process (cmdline contains the /ticket-auto invocation) must
# never be re-enqueued — the fork→registry crash window and PID=0 sentinel
# registry entries used to make reconciliation spawn a second worker onto an
# already-running ticket.
test_live_worker_process_skipped() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-21-pipeline.log" "IMPLEMENT" "implement" "start" "mid-flight"
  _plog_line "${ws}/CRE-22-pipeline.log" "IMPLEMENT" "implement" "start" "mid-flight"

  # Simulate a live worker for CRE-21: pgrep matches its ticket-auto
  # invocation. Function scope is global in bash, so unset at the end.
  pgrep() {
    case "$2" in
    *CRE-21*) return 0 ;;
    *) return 1 ;;
    esac
  }

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  [ ! -f "$queue_file" ] || ! grep -q '"tid":"CRE-21"' "$queue_file" 2>/dev/null || {
    echo "live-worker ticket CRE-21 was re-enqueued" >&2
    unset -f pgrep
    return 1
  }
  # The genuinely orphaned ticket must still be re-enqueued.
  [ -f "$queue_file" ] && grep -q '"tid":"CRE-22"' "$queue_file" || {
    echo "non-live orphan CRE-22 was not re-enqueued" >&2
    unset -f pgrep
    return 1
  }
  unset -f pgrep
  return 0
}

# Default config: FLEET_AUTO_RESTART unset must still re-enqueue orphans —
# resume-on-failure is the feature; it may not require an undocumented env
# var to work at all.
test_auto_restart_default_enabled() {
  local ws
  ws=$(_setup_workspace)
  unset FLEET_AUTO_RESTART
  export TICKET_FLOW_LOCK_DIR="$ws/no-flow-locks"
  export FLEET_PIPELINE_LOG_DIR="$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-19-pipeline.log" "IMPLEMENT" "implement" "start" "mid-flight"

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  [ -f "$queue_file" ] && grep -q '"tid":"CRE-19"' "$queue_file" || {
    echo "orphan not re-enqueued under default (unset) FLEET_AUTO_RESTART" >&2
    return 1
  }
  return 0
}

# Explicit opt-out must skip re-enqueue AND say why — a silent skip is how
# a misconfigured gate goes unnoticed.
test_auto_restart_disabled_skipped_with_reason() {
  local ws
  ws=$(_setup_workspace)
  export FLEET_AUTO_RESTART=false
  export TICKET_FLOW_LOCK_DIR="$ws/no-flow-locks"
  export FLEET_PIPELINE_LOG_DIR="$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-20-pipeline.log" "IMPLEMENT" "implement" "start" "mid-flight"

  local out
  out=$(fleet_reconcile_orphans "$ws" "$queue_file" "" 2>&1)

  [ ! -f "$queue_file" ] || ! grep -q '"tid":"CRE-20"' "$queue_file" 2>/dev/null || {
    echo "ticket re-enqueued despite FLEET_AUTO_RESTART=false" >&2
    return 1
  }
  grep -q "auto-restart disabled" <<<"$out" || {
    echo "expected disabled-reason in output, got: $out" >&2
    return 1
  }
  return 0
}

test_at_cap_dead_lettered_not_reenqueued() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  FLEET_MAX_RESTARTS=2
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-16-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  # Two prior restarts — already at the cap.
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart stall-kill"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart zombie-kill"

  local out
  out=$(fleet_reconcile_orphans "$ws" "$queue_file" "" 2>&1)

  [ ! -f "$queue_file" ] || ! grep -q '"tid":"CRE-16"' "$queue_file" 2>/dev/null || {
    echo "capped ticket CRE-16 was re-enqueued" >&2
    return 1
  }
  local dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  [ -f "$dead_letter_file" ] && grep -q '"tid":"CRE-16"' "$dead_letter_file" 2>/dev/null || {
    echo "capped ticket CRE-16 missing from dead-letter file" >&2
    return 1
  }
  grep -q 'orphaned-after-max-restarts' "$dead_letter_file" || {
    echo "dead-letter reason missing: $(cat "$dead_letter_file" 2>/dev/null)" >&2
    return 1
  }
  # Structured notification line naming ticket + reason.
  grep -q "fleet-dead-letter|tid=CRE-16|reason=orphaned-after-max-restarts" <<<"$out" || {
    echo "expected structured fleet-dead-letter line, got: $out" >&2
    return 1
  }
  # Terminal marker on the ticket's own pipeline log (overseer-scannable).
  grep -q '|META|dead-letter|warn|reason=orphaned-after-max-restarts' "$log_file" || {
    echo "META|dead-letter marker missing from pipeline log" >&2
    return 1
  }
  # Idempotency: a second reconciliation must not duplicate the dead-letter.
  local dl_count_before
  dl_count_before=$(grep -c '"tid":"CRE-16"' "$dead_letter_file" 2>/dev/null || true)
  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null
  local dl_count_after
  dl_count_after=$(grep -c '"tid":"CRE-16"' "$dead_letter_file" 2>/dev/null || true)
  [ "$dl_count_before" = "$dl_count_after" ] || {
    echo "duplicate dead-letter entries across reconciliation passes: before=${dl_count_before} after=${dl_count_after}" >&2
    return 1
  }
  return 0
}

# ── Dead-letter reason classification (_fleet_dead_letter_reason, GitHub #331) ──
# Mitigation: distinguish the EXEC-phase-silent-exit-after-a-clean-Task-
# sub-agent-return dead-letter cause from a generic crash-loop dead-letter,
# without changing when/whether a ticket gets dead-lettered.

test_dead_letter_reason_exec_silent_exit_signature() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-60-pipeline.log"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart orphan-reconciliation"
  _plog_line "$log_file" "EXEC" "adversarial-review" "start" "Spawning adversarial agent"
  _plog_line "$log_file" "META" "worker-exit" "done" "code=0 type=exit gen=2 killed_by_fleet=false"

  local reason
  reason=$(_fleet_dead_letter_reason "CRE-60" "$log_file")
  rm -rf "$ws"
  [ "$reason" = "exec-silent-exit-after-subagent-return" ] || {
    echo "expected exec-silent-exit-after-subagent-return, got $reason" >&2
    return 1
  }
  return 0
}

test_dead_letter_reason_generic_crash_not_relabeled() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-61-pipeline.log"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart orphan-reconciliation"
  _plog_line "$log_file" "IMPLEMENT" "implement" "start" "implementing"
  _plog_line "$log_file" "META" "worker-exit" "fail" "code=1 type=exit gen=2 killed_by_fleet=false"

  local reason
  reason=$(_fleet_dead_letter_reason "CRE-61" "$log_file")
  rm -rf "$ws"
  [ "$reason" = "orphaned-after-max-restarts" ] || {
    echo "expected generic reason for a non-EXEC crash, got $reason" >&2
    return 1
  }
  return 0
}

test_dead_letter_reason_completed_exec_step_not_relabeled() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-62-pipeline.log"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart orphan-reconciliation"
  _plog_line "$log_file" "EXEC" "adversarial-review" "start" "Spawning adversarial agent"
  _plog_line "$log_file" "EXEC" "adversarial-review" "done" "PASS"
  _plog_line "$log_file" "META" "worker-exit" "fail" "code=1 type=exit gen=2 killed_by_fleet=false"

  local reason
  reason=$(_fleet_dead_letter_reason "CRE-62" "$log_file")
  rm -rf "$ws"
  [ "$reason" = "orphaned-after-max-restarts" ] || {
    echo "expected generic reason once the EXEC step closed cleanly, got $reason" >&2
    return 1
  }
  return 0
}

test_dead_letter_reason_real_gate_stop_not_relabeled() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-63-pipeline.log"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart orphan-reconciliation"
  _plog_line "$log_file" "EXEC" "adversarial-review" "start" "Spawning adversarial agent"
  _plog_line "$log_file" "META" "gate-stop" "fail" "ADVERSARIAL_BLOCKED — blocking issues"
  _plog_line "$log_file" "META" "worker-exit" "fail" "code=1 type=exit gen=2 killed_by_fleet=false"

  local reason
  reason=$(_fleet_dead_letter_reason "CRE-63" "$log_file")
  rm -rf "$ws"
  [ "$reason" = "orphaned-after-max-restarts" ] || {
    echo "expected generic reason — a real gate-stop must never be relabeled as a silent exit, got $reason" >&2
    return 1
  }
  return 0
}

test_dead_letter_reason_scoped_to_latest_restart_window() {
  local ws
  ws=$(_setup_workspace)
  local log_file="${ws}/CRE-64-pipeline.log"
  # An EARLIER attempt shows the silent-exit signature...
  _plog_line "$log_file" "EXEC" "adversarial-review" "start" "Spawning adversarial agent"
  _plog_line "$log_file" "META" "worker-exit" "done" "code=0 type=exit gen=1 killed_by_fleet=false"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart orphan-reconciliation"
  # ...but the LATEST attempt is a plain crash, unrelated to that signature.
  _plog_line "$log_file" "IMPLEMENT" "implement" "start" "implementing"
  _plog_line "$log_file" "META" "worker-exit" "fail" "code=1 type=exit gen=2 killed_by_fleet=false"

  local reason
  reason=$(_fleet_dead_letter_reason "CRE-64" "$log_file")
  rm -rf "$ws"
  [ "$reason" = "orphaned-after-max-restarts" ] || {
    echo "expected generic reason — a stale earlier-attempt signature must not leak into the current classification, got $reason" >&2
    return 1
  }
  return 0
}

# Integration: fleet_reconcile_orphans' dead-letter branch actually calls the
# classifier and threads the result through every write site (queue entry,
# pipeline-log marker, structured stdout line) — not just that the classifier
# itself works in isolation.
test_dead_letter_wiring_uses_exec_silent_exit_reason() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  FLEET_MAX_RESTARTS=2
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-65-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart stall-kill"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart zombie-kill"
  # The latest (capped) attempt shows the silent-exit signature.
  _plog_line "$log_file" "EXEC" "adversarial-review" "start" "Spawning adversarial agent"
  _plog_line "$log_file" "META" "worker-exit" "done" "code=0 type=exit gen=3 killed_by_fleet=false"

  local out
  out=$(fleet_reconcile_orphans "$ws" "$queue_file" "" 2>&1)

  local dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  grep -q '"tid":"CRE-65"' "$dead_letter_file" 2>/dev/null &&
    grep -q '"reason":"exec-silent-exit-after-subagent-return"' "$dead_letter_file" || {
    echo "expected distinct reason in dead-letter file: $(cat "$dead_letter_file" 2>/dev/null)" >&2
    return 1
  }
  grep -q "fleet-dead-letter|tid=CRE-65|reason=exec-silent-exit-after-subagent-return" <<<"$out" || {
    echo "expected structured fleet-dead-letter line with distinct reason, got: $out" >&2
    return 1
  }
  grep -q '|META|dead-letter|warn|reason=exec-silent-exit-after-subagent-return' "$log_file" || {
    echo "distinct reason missing from pipeline log META marker" >&2
    return 1
  }
  return 0
}

# Generation continuity: a reconcile entry must exceed any fenced
# predecessor, or the bash monitor/consume path would spawn the resumed
# worker at generation 1 and flow.sh's fence guard would reject it as a
# superseded zombie (fleetd re-derives generations itself; the bash path
# trusts the entry).
test_reconcile_entry_continues_fenced_generation() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  # Fenced at generation 3; preserved last-generation side record says 2.
  echo "3" >"${ws}/CRE-24-fence"
  echo '{"generation":2}' >"${ws}/CRE-24-last-generation"

  _plog_line "${ws}/CRE-24-pipeline.log" "IMPLEMENT" "implement" "start" "mid-flight"
  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  local entry_gen
  entry_gen=$(grep '"tid":"CRE-24"' "$queue_file" | head -1 | jq -r '.generation // 0')
  [ "$entry_gen" -gt 3 ] || {
    echo "reconcile entry generation ${entry_gen} does not exceed fence (3)" >&2
    return 1
  }
  return 0
}

# Full crash-resume chain at bash level: worker crashes mid-IMPLEMENT →
# restart reconcile re-enqueues (marker #1) → worker consumes, crashes again
# → reconcile re-enqueues (marker #2) → worker consumes, crashes again → at
# cap → dead-lettered, never re-enqueued. The chain terminates at the cap
# instead of looping forever.
test_chained_crash_resume_reaches_cap() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  FLEET_MAX_RESTARTS=2
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-23-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "$log_file" "IMPLEMENT" "implement" "waiting" "mid-flight"

  # Restart #1: reconcile re-enqueues with exactly one restart marker.
  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null
  [ -f "$queue_file" ] && grep -q '"tid":"CRE-23"' "$queue_file" || {
    echo "chained: first reconcile did not re-enqueue" >&2
    return 1
  }
  [ "$(grep -c '|META|fleet-restart|' "$log_file" 2>/dev/null || true)" = "1" ] || {
    echo "chained: expected exactly one restart marker after first re-enqueue" >&2
    return 1
  }

  # Worker consumes (queue rewritten without the entry), spawns, crashes again.
  rm -f "$queue_file"

  # Restart #2: count 1 < cap 2 → re-enqueued again.
  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null
  [ -f "$queue_file" ] && grep -q '"tid":"CRE-23"' "$queue_file" || {
    echo "chained: second reconcile did not re-enqueue (count 1/2)" >&2
    return 1
  }
  [ "$(grep -c '|META|fleet-restart|' "$log_file" 2>/dev/null || true)" = "2" ] || {
    echo "chained: expected two restart markers after second re-enqueue" >&2
    return 1
  }

  # Worker consumes again, crashes again → count 2 = cap → dead-lettered.
  rm -f "$queue_file"
  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null
  [ ! -f "$queue_file" ] || ! grep -q '"tid":"CRE-23"' "$queue_file" 2>/dev/null || {
    echo "chained: ticket re-enqueued past the restart cap" >&2
    return 1
  }
  local dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  grep -q '"tid":"CRE-23"' "$dead_letter_file" 2>/dev/null &&
    grep -q 'orphaned-after-max-restarts' "$dead_letter_file" || {
    echo "chained: capped ticket not dead-lettered" >&2
    return 1
  }
  return 0
}

test_live_reap_and_reconcile_share_one_cap() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  FLEET_MAX_RESTARTS=2
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-17-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  # One restart already recorded via the live-reap path.
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart stall-kill"

  # First reconciliation: count 1 < cap 2 → re-enqueued.
  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null
  local count
  count=$(grep -c '"tid":"CRE-17"' "$queue_file" 2>/dev/null || true)
  [ "$count" = "1" ] || {
    echo "first reconciliation should re-enqueue (count 1/2), queue has ${count}" >&2
    return 1
  }

  # Remove the queue entry to simulate consumption, then reconcile again:
  # combined count is now 2 (live-reap 1 + reconcile 1) → dead-lettered,
  # NOT re-enqueued. Two independent counters would re-enqueue here.
  rm -f "$queue_file"
  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null
  [ ! -f "$queue_file" ] || ! grep -q '"tid":"CRE-17"' "$queue_file" 2>/dev/null || {
    echo "ticket at combined cap was re-enqueued on second reconciliation" >&2
    return 1
  }
  local dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  [ -f "$dead_letter_file" ] && grep -q '"tid":"CRE-17"' "$dead_letter_file" 2>/dev/null || {
    echo "ticket at combined cap missing from dead-letter file" >&2
    return 1
  }
  return 0
}

# ── Campaign-scope reconciliation (FLEET_RECONCILE_TIDS/EPIC/DRY_RUN) ──────────

test_scoped_tids_only_resume_listed() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-9-pipeline.log" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "${ws}/CRE-10-pipeline.log" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "${ws}/CRE-11-pipeline.log" "APPRAISE" "appraise" "start" "investigating"

  local out
  out=$(FLEET_RECONCILE_TIDS="CRE-9 CRE-10" fleet_reconcile_orphans "$ws" "$queue_file" "" 2>&1)

  grep -q '"tid":"CRE-9"' "$queue_file" 2>/dev/null &&
    grep -q '"tid":"CRE-10"' "$queue_file" 2>/dev/null || {
    echo "scoped tids CRE-9/CRE-10 missing from queue: $(cat "$queue_file" 2>/dev/null)" >&2
    return 1
  }
  [ ! -f "$queue_file" ] || ! grep -q '"tid":"CRE-11"' "$queue_file" 2>/dev/null || {
    echo "out-of-scope tid CRE-11 was enqueued" >&2
    return 1
  }
  # Real-mode resume lines — the supervisor's dispatch_epic parses these.
  grep -q '^  resumed CRE-9$' <<<"$out" || {
    echo "expected '  resumed CRE-9' line, got: $out" >&2
    return 1
  }
  grep -q '^  resumed CRE-10$' <<<"$out" || {
    echo "expected '  resumed CRE-10' line, got: $out" >&2
    return 1
  }
  return 0
}

test_dry_run_resume_writes_nothing() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-25-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"

  local out
  out=$(FLEET_RECONCILE_DRY_RUN=1 fleet_reconcile_orphans "$ws" "$queue_file" "" 2>&1)

  grep -q '\[DRY-RUN\] would resume CRE-25' <<<"$out" || {
    echo "expected dry-run would-resume line, got: $out" >&2
    return 1
  }
  [ ! -f "$queue_file" ] || ! grep -q '"tid":"CRE-25"' "$queue_file" 2>/dev/null || {
    echo "dry-run wrote a queue entry" >&2
    return 1
  }
  grep -q '|META|fleet-restart|' "$log_file" 2>/dev/null && {
    echo "dry-run wrote a fleet-restart marker" >&2
    return 1
  }
  return 0
}

test_dry_run_cap_reports_dead_letter_without_writing() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  FLEET_MAX_RESTARTS=2
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-26-pipeline.log"
  _plog_line "$log_file" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart stall-kill"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart zombie-kill"

  local out
  out=$(FLEET_RECONCILE_DRY_RUN=1 fleet_reconcile_orphans "$ws" "$queue_file" "" 2>&1)

  grep -q '\[DRY-RUN\] would dead-letter CRE-26 (restart cap)' <<<"$out" || {
    echo "expected dry-run dead-letter line, got: $out" >&2
    return 1
  }
  local dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  if [ -f "$dead_letter_file" ] && grep -q '"tid":"CRE-26"' "$dead_letter_file" 2>/dev/null; then
    echo "dry-run wrote a dead-letter entry" >&2
    return 1
  fi
  return 0
}

test_campaign_resume_reason() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-27-pipeline.log" "APPRAISE" "appraise" "start" "investigating"

  FLEET_RECONCILE_EPIC=CRE-6 fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  local reason
  reason=$(grep '"tid":"CRE-27"' "$queue_file" | head -1 | jq -r '.reason // ""')
  [ "$reason" = "campaign-resume from CRE-6" ] || {
    echo "expected reason 'campaign-resume from CRE-6', got '$reason'" >&2
    return 1
  }
  return 0
}

# The CRE-9 case this change exists for: a gate-stop whose condition a human
# has since fixed. Under an explicit epic scope it is re-enqueued; the worker's
# own gate-check re-verifies live (fleet performs no per-code re-verification).
test_scoped_resume_reenqueues_gate_stopped() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-9-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  _plog_line "$log_file" "META" "gate-stop" "fail" "ZERO_AC"
  _plog_line "$log_file" "META" "outcome" "info" "stopped: gate-stop ZERO_AC — no acceptance criteria"

  FLEET_RECONCILE_EPIC=CRE-6 fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  local reason
  reason=$(grep '"tid":"CRE-9"' "$queue_file" 2>/dev/null | head -1 | jq -r '.reason // ""')
  [ "$reason" = "campaign-resume from CRE-6" ] || {
    echo "expected gate-stopped CRE-9 re-enqueued as campaign-resume, got '$reason'" >&2
    return 1
  }
  return 0
}

# A gate-held ticket that has since been approved. Reconcile does NOT check the
# label itself — it re-enqueues speculatively and lets detect-resume.sh make the
# live call, which is the single place that check lives.
test_scoped_resume_reenqueues_gate_held() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-11-pipeline.log"
  _plog_line "$log_file" "META" "gate-held" "info" "held"
  _plog_line "$log_file" "META" "outcome" "info" "held: gate"

  FLEET_RECONCILE_EPIC=CRE-6 fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  local reason
  reason=$(grep '"tid":"CRE-11"' "$queue_file" 2>/dev/null | head -1 | jq -r '.reason // ""')
  [ "$reason" = "campaign-resume from CRE-6" ] || {
    echo "expected gate-held CRE-11 re-enqueued as campaign-resume, got '$reason'" >&2
    return 1
  }
  return 0
}

# Guards the scoped/unscoped split: an idle fleetd's passive startup scan must
# never spend restart credits or kick off implementation on a freshly-approved
# or freshly-fixed ticket. Only an explicit human --resume may do that.
test_unscoped_leaves_gate_stopped_and_gate_held_alone() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-9-pipeline.log" "META" "gate-stop" "fail" "ZERO_AC"
  _plog_line "${ws}/CRE-9-pipeline.log" "META" "outcome" "info" "stopped: gate-stop ZERO_AC"
  _plog_line "${ws}/CRE-11-pipeline.log" "META" "gate-held" "info" "held"
  _plog_line "${ws}/CRE-11-pipeline.log" "META" "outcome" "info" "held: gate"

  local out
  out=$(fleet_reconcile_orphans "$ws" "$queue_file" "" 2>&1)

  if [ -f "$queue_file" ]; then
    ! grep -q '"tid":"CRE-9"' "$queue_file" 2>/dev/null || {
      echo "gate-stopped CRE-9 re-enqueued without epic scope" >&2
      return 1
    }
    ! grep -q '"tid":"CRE-11"' "$queue_file" 2>/dev/null || {
      echo "gate-held CRE-11 re-enqueued without epic scope" >&2
      return 1
    }
  fi
  # The skip line must name the scope reason, not read like a genuine done —
  # this is exactly how the original CRE-9 stall was diagnosed from fleetd.log.
  grep -q "CRE-9 — gate-stopped, left alone (no epic scope)" <<<"$out" || {
    echo "expected scope-qualified skip line, got: $out" >&2
    return 1
  }
  return 0
}

# `held: gate` and `held: human` both classify as the generic `gate-held`
# state — the notify wiring must tell them apart by re-reading the outcome
# line itself. Run in a subshell with fleet-notify.sh sourced fresh and a
# stub curl on PATH, so this does not affect any other test's environment.
test_unscoped_gate_held_notifies_only_for_held_gate() (
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-50-pipeline.log" "META" "gate-held" "info" "held"
  _plog_line "${ws}/CRE-50-pipeline.log" "META" "outcome" "info" "held: gate"
  _plog_line "${ws}/CRE-51-pipeline.log" "META" "gate-held" "info" "held"
  _plog_line "${ws}/CRE-51-pipeline.log" "META" "outcome" "info" "held: human"

  bindir=$(mktemp -d)
  cat >"$bindir/curl" <<'STUB'
#!/usr/bin/env bash
payload=""
prev=""
for arg in "$@"; do
  [ "$prev" = "-d" ] && payload="$arg"
  prev="$arg"
done
echo "$payload" >>"$FAKE_CURL_LOG"
printf '{"ok": true, "ts": "1700000000.000100"}'
STUB
  chmod +x "$bindir/curl"

  export FAKE_CURL_LOG="$ws/.curl-calls"
  : >"$FAKE_CURL_LOG"
  export SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts"
  export PATH="$bindir:$PATH"
  source "$LIB_DIR/fleet-notify.sh"

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null 2>&1

  grep -q "CRE-50" "$FAKE_CURL_LOG" || {
    echo "expected a Slack call for held:gate CRE-50, got: $(cat "$FAKE_CURL_LOG")" >&2
    return 1
  }
  grep -q "CRE-51" "$FAKE_CURL_LOG" && {
    echo "held:human CRE-51 must not go through fleet_notify_gate_held" >&2
    return 1
  }
  return 0
)

# gate-hold-notify: fleetd's gate-hold intake already notified this hold
# (sidecar keyed on the outbox record's `{seq}@{ts}`). The reconcile pass keys
# the same record the same way, so it sends nothing more.
test_unscoped_gate_held_skips_hold_fleetd_notified() (
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-52-pipeline.log" "META" "gate-held" "info" "held"
  _plog_line "${ws}/CRE-52-pipeline.log" "META" "outcome" "info" "held: gate"
  echo '{"seq":5,"ts":"2026-08-17T09:59:00Z","event":"gate-held","data":{"reason":"complex-ticket"}}' \
    >"${ws}/CRE-52-outbox.jsonl"
  key=$(printf '%s' "5@2026-08-17T09:59:00Z" | sha256sum | awk '{print $1}')
  printf '{"key": "%s", "notify_state": "sent"}' "$key" >"${ws}/CRE-52-gate-held-notify.json"

  bindir=$(mktemp -d)
  cat >"$bindir/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_CURL_LOG"
printf '{"ok": true, "ts": "1700000000.000100"}'
STUB
  chmod +x "$bindir/curl"
  export FAKE_CURL_LOG="$ws/.curl-calls"
  : >"$FAKE_CURL_LOG"
  export SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts"
  export PATH="$bindir:$PATH"
  source "$LIB_DIR/fleet-notify.sh"

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null 2>&1

  [ ! -s "$FAKE_CURL_LOG" ] || {
    echo "expected no Slack call for an already-notified hold, got: $(cat "$FAKE_CURL_LOG")" >&2
    return 1
  }
)

# Shared setup for the two key-derivation tests below: a stub curl that logs
# every call, Slack configured, fleet-notify.sh sourced.
_gate_key_curl_stub() {
  local ws="$1" bindir
  bindir=$(mktemp -d)
  cat >"$bindir/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_CURL_LOG"
printf '{"ok": true, "ts": "1700000000.000100"}'
STUB
  chmod +x "$bindir/curl"
  export FAKE_CURL_LOG="$ws/.curl-calls"
  : >"$FAKE_CURL_LOG"
  export SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts"
  export PATH="$bindir:$PATH"
  source "$LIB_DIR/fleet-notify.sh"
}

# The ticket has no outbox file. fleetd and reconcile both fall back to the
# `held: gate` outcome line's timestamp (`fleet_gate_held_key`), so a hold
# fleetd already notified gets no second message from reconcile.
test_unscoped_gate_held_no_outbox_shares_fleetd_key() (
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"
  _plog_line "${ws}/CRE-53-pipeline.log" "META" "outcome" "info" "held: gate"
  _gate_key_curl_stub "$ws"

  # fleetd's call: the same derivation, run first.
  key=$(fleet_gate_held_key CRE-53 "${ws}/CRE-53-pipeline.log")
  [ "$key" = "2026-08-17T10:00:00Z" ] || {
    echo "expected the outcome line timestamp as the key, got: $key" >&2
    return 1
  }
  fleet_notify_gate_held CRE-53 "$ws" "$key" >/dev/null 2>&1

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null 2>&1

  n=$(wc -l <"$FAKE_CURL_LOG")
  [ "$n" -eq 1 ] || {
    echo "expected exactly one Slack call for a no-outbox hold, got $n" >&2
    return 1
  }
)

# The outbox lives in the resolved log dir (FLEET_PIPELINE_LOG_DIR), not
# beside the pipeline log in the state dir. Reconcile reads it from there,
# the same dir fleetd's intake reads, so the keys still match.
test_unscoped_gate_held_reads_outbox_from_resolved_log_dir() (
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  logdir=$(mktemp -d)
  export FLEET_PIPELINE_LOG_DIR="$logdir"
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"
  _plog_line "${ws}/CRE-54-pipeline.log" "META" "outcome" "info" "held: gate"
  echo '{"seq":7,"ts":"2026-08-17T09:59:00Z","event":"gate-held","data":{"reason":"complex-ticket"}}' \
    >"${logdir}/CRE-54-outbox.jsonl"
  _gate_key_curl_stub "$ws"
  fleet_notify_gate_held CRE-54 "$ws" "7@2026-08-17T09:59:00Z" >/dev/null 2>&1

  fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null 2>&1

  n=$(wc -l <"$FAKE_CURL_LOG")
  rm -rf "$logdir"
  [ "$n" -eq 1 ] || {
    echo "expected exactly one Slack call, got $n" >&2
    return 1
  }
)

# A still-broken gate-stop is bounded by the existing restart cap: it retries,
# then dead-letters, and further scoped resumes leave it alone. No new counter,
# no infinite-retry surface. Also covers VERIFY_EXHAUSTED, whose retry can never
# succeed — it simply burns the same cap and dead-letters like any other.
test_scoped_resume_gate_stopped_caps_then_dead_letters() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  FLEET_MAX_RESTARTS=2
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  local log_file="${ws}/CRE-17-pipeline.log"
  _plog_line "$log_file" "GATE" "gate" "start" "checking"
  _plog_line "$log_file" "META" "gate-stop" "fail" "ZERO_AC"
  _plog_line "$log_file" "META" "outcome" "info" "stopped: gate-stop ZERO_AC"
  # Already at the cap — two prior restarts.
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart campaign-resume from CRE-6"
  _plog_line "$log_file" "META" "fleet-restart" "info" "restart campaign-resume from CRE-6"

  local out
  out=$(FLEET_RECONCILE_EPIC=CRE-6 fleet_reconcile_orphans "$ws" "$queue_file" "" 2>&1)

  [ ! -f "$queue_file" ] || ! grep -q '"tid":"CRE-17"' "$queue_file" 2>/dev/null || {
    echo "capped gate-stopped CRE-17 was re-enqueued" >&2
    return 1
  }
  local dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  grep -q '"tid":"CRE-17"' "$dead_letter_file" 2>/dev/null || {
    echo "capped gate-stopped CRE-17 missing from dead-letter file" >&2
    return 1
  }

  # Once dead-lettered, the log's last line is the dead-letter marker — which
  # must outrank the gate-stop marker still sitting earlier in the same log.
  # If it did not, the ticket would classify gate-stopped again and loop past
  # its own cap, re-dead-lettering on every scoped resume.
  local state
  state=$(fleet_ticket_terminal_state "CRE-17" "$log_file")
  [ "$state" = "done" ] || {
    echo "expected done after dead-letter, got $state (cap would be defeated)" >&2
    return 1
  }
  local dl_before dl_after
  dl_before=$(grep -c '"tid":"CRE-17"' "$dead_letter_file" 2>/dev/null || true)
  FLEET_RECONCILE_EPIC=CRE-6 fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null
  dl_after=$(grep -c '"tid":"CRE-17"' "$dead_letter_file" 2>/dev/null || true)
  [ "$dl_before" = "$dl_after" ] || {
    echo "scoped resume duplicated dead-letter: before=${dl_before} after=${dl_after}" >&2
    return 1
  }
  return 0
}

test_empty_tids_global_behavior_unchanged() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  _plog_line "${ws}/CRE-28-pipeline.log" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "${ws}/CRE-29-pipeline.log" "APPRAISE" "appraise" "start" "investigating"

  # Explicitly unset the scope env — the startup path must stay global.
  FLEET_RECONCILE_TIDS= fleet_reconcile_orphans "$ws" "$queue_file" "" >/dev/null

  grep -q '"tid":"CRE-28"' "$queue_file" 2>/dev/null &&
    grep -q '"tid":"CRE-29"' "$queue_file" 2>/dev/null || {
    echo "global scan missed tickets when TIDS unset" >&2
    return 1
  }
  local reason
  reason=$(grep '"tid":"CRE-28"' "$queue_file" | head -1 | jq -r '.reason // ""')
  [ "$reason" = "orphan-reconciliation" ] || {
    echo "expected startup reason 'orphan-reconciliation', got '$reason'" >&2
    return 1
  }
  return 0
}

# ── Run all tests ────────────────────────────────────────────────────────────────

_run "classify done" test_classify_done
_run "classify done despite trailing fleet-restart line" test_classify_done_despite_trailing_fleet_restart_line
_run "classify a ticket reopened after a completed run as incomplete" test_classify_reopened_after_completed_is_not_done
_run "reopen shapes leave other outcomes alone" test_classify_reopen_shapes_leave_other_outcomes_alone
_run "classify bare gate-stop marker as gate-stopped" test_classify_gate_stop
_run "classify clean-exit gate-stop outcome as gate-stopped" test_classify_gate_stop_clean_exit_outcome_message
_run "classify VERIFY_EXHAUSTED as gate-stopped" test_classify_verify_exhausted_is_gate_stopped
_run "classify dead-letter over gate-stop marker as done" test_classify_dead_letter_beats_gate_stop_marker
_run "classify fleet-kill as resumable" test_classify_fleet_kill_resumable
_run "classify fleet-kill after gate-stop as gate-stopped" test_classify_fleet_kill_after_gate_stop_done
_run "classify kill-unverified as incomplete" test_classify_kill_unverified_incomplete
_run "classify gate-held" test_classify_gate_held
_run "classify gate-held crash before finalize" test_classify_gate_held_crash_before_finalize
_run "classify unrecognised hold kind as gate-held" test_classify_unrecognised_hold_kind_still_gate_held
_run "classify incomplete" test_classify_incomplete
_run "classify missing log" test_classify_missing_log
_run "classify dead-letter terminal" test_classify_dead_letter_terminal
_run "orphan re-enqueued exactly once" test_orphan_reenqueued_exactly_once
_run "done and gate-held left alone" test_done_and_gate_held_left_alone
_run "completed ticket with trailing fleet-restart line not re-enqueued" test_completed_ticket_with_trailing_fleet_restart_not_reenqueued
_run "adopted-live skipped" test_adopted_live_skipped
_run "live worker process skipped" test_live_worker_process_skipped
_run "auto-restart default enabled" test_auto_restart_default_enabled
_run "auto-restart disabled skipped with reason" test_auto_restart_disabled_skipped_with_reason
_run "at cap dead-lettered not re-enqueued" test_at_cap_dead_lettered_not_reenqueued
_run "dead-letter reason: EXEC silent exit signature" test_dead_letter_reason_exec_silent_exit_signature
_run "dead-letter reason: generic crash not relabeled" test_dead_letter_reason_generic_crash_not_relabeled
_run "dead-letter reason: closed EXEC step not relabeled" test_dead_letter_reason_completed_exec_step_not_relabeled
_run "dead-letter reason: real gate-stop not relabeled" test_dead_letter_reason_real_gate_stop_not_relabeled
_run "dead-letter reason: scoped to latest restart window" test_dead_letter_reason_scoped_to_latest_restart_window
_run "dead-letter wiring uses exec-silent-exit reason end to end" test_dead_letter_wiring_uses_exec_silent_exit_reason
_run "reconcile entry continues fenced generation" test_reconcile_entry_continues_fenced_generation
_run "chained crash-resume reaches cap then dead-letters" test_chained_crash_resume_reaches_cap
_run "live-reap and reconcile share one cap" test_live_reap_and_reconcile_share_one_cap
_run "scoped tids only resume listed" test_scoped_tids_only_resume_listed
_run "dry-run resume writes nothing" test_dry_run_resume_writes_nothing
_run "dry-run cap reports dead-letter without writing" test_dry_run_cap_reports_dead_letter_without_writing
_run "campaign resume reason" test_campaign_resume_reason
_run "scoped resume re-enqueues gate-stopped" test_scoped_resume_reenqueues_gate_stopped
_run "scoped resume re-enqueues gate-held" test_scoped_resume_reenqueues_gate_held
_run "unscoped leaves gate-stopped and gate-held alone" test_unscoped_leaves_gate_stopped_and_gate_held_alone
_run "unscoped gate-held notifies only for held:gate" test_unscoped_gate_held_notifies_only_for_held_gate
_run "unscoped gate-held skips a hold fleetd notified" test_unscoped_gate_held_skips_hold_fleetd_notified
_run "unscoped gate-held with no outbox shares fleetd's key" test_unscoped_gate_held_no_outbox_shares_fleetd_key
_run "unscoped gate-held reads the outbox from the resolved log dir" test_unscoped_gate_held_reads_outbox_from_resolved_log_dir
_run "scoped resume gate-stopped caps then dead-letters" test_scoped_resume_gate_stopped_caps_then_dead_letters
_run "empty tids global behavior unchanged" test_empty_tids_global_behavior_unchanged

# ── Stop-file pins (fleet-epic-stop) ─────────────────────────────────────────────

test_pinned_tid_not_reenqueued() {
  local ws
  ws=$(_setup_workspace)
  _reconcile_env "$ws"
  local queue_file
  queue_file=$(_reconcile_queue_file "$ws")
  rm -f "$queue_file" "${queue_file%.jsonl}-dead-letter.jsonl"

  # Both tickets are incomplete orphans; CRE-14 is pinned by a stop-file.
  _plog_line "${ws}/CRE-14-pipeline.log" "APPRAISE" "appraise" "start" "investigating"
  _plog_line "${ws}/CRE-15-pipeline.log" "APPRAISE" "appraise" "start" "investigating"
  echo '{"initiative_id":"INIT-42","tickets":["CRE-14"]}' >"$ws/stop-INIT-42.json"

  fleet_reconcile_orphans "$ws" "$queue_file" "" "CRE-14" >/dev/null

  if grep -q '"tid":"CRE-14"' "$queue_file" 2>/dev/null; then
    echo "pinned tid was re-enqueued" >&2
    rm -rf "$ws"
    return 1
  fi
  grep -q '"tid":"CRE-15"' "$queue_file" 2>/dev/null || {
    echo "unpinned tid was not re-enqueued" >&2
    rm -rf "$ws"
    return 1
  }
  rm -rf "$ws"
  return 0
}

_run "pinned tid not re-enqueued" test_pinned_tid_not_reenqueued

# F05: _fleet_tid_live must be anchored at the tid's right edge — a live
# CRE-70 worker must not satisfy a CRE-7 liveness check (pgrep -f is a
# substring ERE match otherwise).
test_tid_live_prefix_anchored() {
  bash -c 'exec -a "claude -p /ticket-auto CRE-70 --auto" sleep 30' &
  local wk_pid=$!
  trap 'kill "$wk_pid" 2>/dev/null || true' EXIT
  sleep 0.3

  if bash -c "
    source '$LIB_DIR/fleet-reconcile.sh'
    _fleet_tid_live 'CRE-7'
  " 2>/dev/null; then
    echo "CRE-70 worker matched CRE-7 tid — unanchored pattern" >&2
    return 1
  fi
  if ! bash -c "
    source '$LIB_DIR/fleet-reconcile.sh'
    _fleet_tid_live 'CRE-70'
  " 2>/dev/null; then
    echo "CRE-70 worker did not match its own tid" >&2
    return 1
  fi
  return 0
}

_run "tid_live_prefix_anchored" test_tid_live_prefix_anchored

echo ""
echo "=== Results ==="
echo "PASS: $PASS | FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
