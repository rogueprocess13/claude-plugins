#!/usr/bin/env bash
# test-exit-path.sh — tests for lib/exit-path.sh
# (run-failure-classification, langfuse-evidence-layer Phase 5).
# -u (nounset) intentionally omitted — see test-detect-resume.sh.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_tmp_log() {
  local tmp
  tmp=$(mktemp -d)
  printf '%s' "$tmp/T.log"
}

# ── Sourcing has no side effects (task 10.4) ────────────────────────────────────

test_sourcing_alone_has_no_side_effects() {
  local tmp before after
  tmp=$(mktemp -d)
  before=$(find "$tmp" -type f | wc -l)
  (cd "$tmp" && bash -c "source '$LIB_DIR/exit-path.sh'")
  after=$(find "$tmp" -type f | wc -l)
  local ok
  [ "$before" -eq 0 ] && [ "$after" -eq 0 ]
  ok=$?
  rm -rf "$tmp"
  return $ok
}

test_sourcing_defines_functions_only() {
  bash -c "source '$LIB_DIR/exit-path.sh'; declare -f derive_failure_class >/dev/null && declare -f derive_failure_phase >/dev/null && declare -f _derive_exit_path >/dev/null"
}

# ── derive_failure_class: one case per vocabulary branch (task 10.7) ───────────

test_class_human_intervention() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|META|run-id|info|{"run_id":"T-1-2026-01-01T00:00:00Z-1"}
2026-01-01T00:01:00Z|META|human-hold|waiting|{"reason":"needs-decision"}
2026-01-01T00:01:01Z|META|outcome|info|held: human
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "human_intervention" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_approval_gate_via_held_outcome() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|outcome|info|held: gate' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "approval_gate" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_approval_gate_via_revoked() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|APPROVAL_REVOKED' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "approval_gate" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_verification_failure() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|VERIFY_EXHAUSTED' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "verification_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_review_failure_via_exhaustion() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|PR_REVIEW_EXHAUSTED' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "review_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_review_failure_via_unparseable_verdict() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|PR_REVIEW_VERDICT_UNPARSEABLE' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "review_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_review_failure_via_blocked_adversarial() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "review_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_test_failure() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|VERIFY|verify|waiting|attempt 1
2026-01-01T00:00:10Z|META|verifier-result|info|{"verifier":"playwright_uat","verdict":"FAIL","phase":"VERIFY"}
2026-01-01T00:00:11Z|VERIFY|verify|fail|FAIL criterion 2
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "test_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_orchestration_failure_via_router_error() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|router-error|fail|dispatch table load failed' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "orchestration_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_orchestration_failure_via_named_gate_stop() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|EXEC_NO_ARTIFACT' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "orchestration_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

# CRITIQUE_NOT_RUN — the evaluator failed, so nothing about the ticket's
# readiness is known: it must not classify as readiness (a ticket fault).
test_class_orchestration_failure_via_critique_not_run() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|CRITIQUE_NOT_RUN — critique started but wrote no section' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "orchestration_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_orchestration_failure_via_unnamed_gate_stop_catchall() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|ZERO_AC' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "orchestration_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_timeout_on_stall_kill() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|outcome|info|stopped: fleet-kill (SIGTERM); auto-kill: stall(S2)' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "timeout" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_infrastructure_failure_on_non_stall_kill() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|outcome|info|stopped: fleet-kill (SIGTERM); auto-kill: tool-errors(S2)' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "infrastructure_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_a_pre_c0_kill_with_bare_auto_kill_string_classifies_infrastructure_failure() {
  # task 10.9 — historical replay must not change meaning: a log written
  # before the anomaly was threaded into the reason still classifies
  # infrastructure_failure exactly as it always did.
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|outcome|info|stopped: fleet-kill (SIGTERM); auto-kill' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "infrastructure_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_infrastructure_failure_on_worker_api_error() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|IMPLEMENT|implement|waiting|x
2026-01-01T00:00:10Z|META|worker-api-error|warn|
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; EXIT_CODE=1 derive_failure_class '$log'")" = "infrastructure_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_agent_failure_fallback() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|APPRAISE|complexity-sweep|waiting|x
2026-01-01T00:00:10Z|META|verifier-result|info|{"verifier":"gate_check","verdict":"FAIL","phase":"GATE"}
2026-01-01T00:00:11Z|APPRAISE|complexity-sweep|fail|gate check failed
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "agent_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_agent_failure_via_phase_inspector() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:00:10Z|META|phase-inspector|info|{"phase":"IMPLEMENT","verdict":"FAIL","signals":1}' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "agent_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

# ── readiness (readiness-as-evidence, dor-readiness-gate-foundation §9) ────────

test_class_readiness_via_ticket_not_ready_gate_stop() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|TICKET_NOT_READY' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "readiness" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_readiness_via_planned_body_incomplete_gate_stop() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|PLANNED_BODY_INCOMPLETE' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "readiness" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_readiness_via_critique_blocked_gate_stop() {
  # CRITIQUE_BLOCKED is peeled off by the readiness branch ahead of
  # review_failure's gate-stop:CRITIQUE_BLOCKED* case, which can no longer
  # be reached.
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|CRITIQUE_BLOCKED' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "readiness" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_readiness_via_plan_missing_gate_hold_line_not_outcome() {
  # pipeline-finalize.sh writes the bare literal "held: gate" for every
  # unreleased gate hold, plan-missing or not — the design's original draft
  # would have matched this against $outcome and found nothing. The real
  # reason only exists in the GATE|gate|fail|held: plan missing log line
  # (gate-check.sh), which is what this must match against instead.
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|GATE|gate|fail|held: plan missing 2/5 verification prerequisites (mode=browser test_user=0 nav=1 expected=1 env=1)
2026-01-01T00:00:01Z|META|outcome|info|held: gate
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "readiness" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

_class_of_two_run_log() {
  # $1: the line of run 1 that must not decide the class of run 2.
  local log got
  log=$(_tmp_log)
  cat >"$log" <<EOF
2026-01-01T00:00:00Z|META|run-id|info|{"run_id":"T-1-2026-01-01T00:00:00Z-1"}
$1
2026-01-01T00:00:02Z|META|outcome|info|held: gate
2026-01-02T00:00:00Z|META|run-id|info|{"run_id":"T-1-2026-01-02T00:00:00Z-2"}
2026-01-02T00:10:00Z|META|gate-stop|fail|VERIFY_EXHAUSTED
2026-01-02T00:10:01Z|META|outcome|info|stopped: gate-stop VERIFY_EXHAUSTED
EOF
  got=$(bash -c "source '$LIB_DIR/exit-path.sh'; EXIT_CODE=1 derive_failure_class '$log'")
  rm -f "$log"
  rmdir "${log%/*}" 2>/dev/null || true
  [ "$got" = "verification_failure" ] && return 0
  echo "  got class: $got (want verification_failure)" >&2
  return 1
}

test_class_ignores_a_plan_missing_hold_of_an_earlier_run() {
  # Run 1 was held for a missing plan and the plan was added. Run 2 ends with
  # VERIFY_EXHAUSTED: the class is that of run 2, not of the resolved hold.
  _class_of_two_run_log '2026-01-01T00:00:01Z|GATE|gate|fail|held: plan missing 2/5 verification prerequisites (mode=browser test_user=0 nav=1 expected=1 env=1)'
}

test_class_ignores_a_revoked_approval_of_an_earlier_run() {
  _class_of_two_run_log '2026-01-01T00:00:01Z|META|gate-stop|fail|APPROVAL_REVOKED'
}

test_class_approval_gate_still_wins_when_no_plan_missing_line() {
  # A held: gate outcome with no plan-missing log line (e.g. a complex-
  # ticket approval gate) must still classify approval_gate, not readiness —
  # the readiness match is scoped to the specific log-line evidence, not the
  # generic "held: gate" outcome shape.
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|GATE|gate|fail|held: awaiting human approval
2026-01-01T00:00:01Z|META|outcome|info|held: gate
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "approval_gate" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_class_readiness_completed_run_still_classifies_none() {
  # The completed: -> none override (FINALIZE_FALSE_SUCCESS_OUTCOME) is
  # authoritative regardless of vocabulary additions — a run that resolved
  # its readiness stop and went on to complete must not carry a scar.
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|META|gate-stop|fail|TICKET_NOT_READY
2026-01-01T00:00:10Z|IMPLEMENT|implement|done|ok
2026-01-01T00:00:11Z|META|outcome|info|completed: STEP_6
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "none" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_readiness_reclassification_is_retroactive_on_an_archived_log() {
  # Design.md Decision 9's migration-safety note: derive_failure_class is a
  # pure on-demand re-derivation, not a value frozen at write time, so an
  # already-archived log carrying CRITIQUE_BLOCKED — dated well before this
  # change shipped — now reports readiness instead of its former
  # review_failure. Intentional; asserted here so it is never "discovered".
  local log
  log=$(_tmp_log)
  echo '2025-01-01T00:01:01Z|META|gate-stop|fail|CRITIQUE_BLOCKED' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "readiness" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

# ── Exit path is scoped to the current run (#821) ─────────────────────────────

test_exit_path_ignores_gate_stop_from_an_earlier_run() {
  # A gate-stop from an earlier, held run must not become the exit path of a
  # later run that completed normally.
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|META|run-id|info|{"run_id":"T-1-2026-01-01T00:00:00Z-1"}
2026-01-01T00:09:00Z|META|gate-stop|fail|REGRESSION_RISK_UNACKNOWLEDGED — reason=unacknowledged; risk=abc
2026-01-01T00:09:01Z|META|outcome|info|held: gate
2026-01-02T00:00:00Z|META|run-id|info|{"run_id":"T-1-2026-01-02T00:00:00Z-2"}
2026-01-02T00:10:00Z|IMPLEMENT|implement|done|ok
2026-01-02T00:20:00Z|META|outcome|info|completed: STEP_6
EOF
  local got ok
  got=$(bash -c "source '$LIB_DIR/exit-path.sh'; LOG_FILE='$log' EXIT_CODE=0 _derive_exit_path ''")
  [ "$got" = "completed" ]
  ok=$?
  [ $ok -eq 0 ] || echo "  got exit path: $got" >&2
  rm -rf "$(dirname "$log")"
  return $ok
}

test_exit_path_reports_gate_stop_of_the_current_run() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|META|run-id|info|{"run_id":"T-1-2026-01-01T00:00:00Z-1"}
2026-01-01T00:09:00Z|META|gate-stop|fail|EXEC_NO_ARTIFACT
2026-01-02T00:00:00Z|META|run-id|info|{"run_id":"T-1-2026-01-02T00:00:00Z-2"}
2026-01-02T00:10:00Z|META|gate-stop|fail|COMPLEXITY_ARTIFACT_MISMATCH
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; LOG_FILE='$log' EXIT_CODE=1 _derive_exit_path ''")" = "gate-stop:COMPLEXITY_ARTIFACT_MISMATCH" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_exit_path_without_run_id_reads_whole_log() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:09:00Z|META|gate-stop|fail|EXEC_NO_ARTIFACT' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; LOG_FILE='$log' EXIT_CODE=0 _derive_exit_path ''")" = "gate-stop:EXEC_NO_ARTIFACT" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

# ── Invariant: completed outcome never carries a failure_class (issue #357) ────

test_completed_outcome_overrides_stale_gate_stop_evidence() {
  # FINALIZE_FALSE_SUCCESS_OUTCOME: a gate-stop marker from an earlier,
  # superseded generation must not leak into failure_class once the run's
  # own final outcome line says the run actually completed.
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|META|gate-stop|fail|RECONCILE_EXHAUSTED
2026-01-01T00:00:10Z|IMPLEMENT|implement|done|ok
2026-01-01T00:00:11Z|META|outcome|info|completed: STEP_6
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "none" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_completed_outcome_overrides_stale_verify_exhausted_evidence() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|META|gate-stop|fail|VERIFY_EXHAUSTED
2026-01-01T00:00:10Z|VERIFY|verify|done|PASS
2026-01-01T00:00:11Z|META|outcome|info|completed: STEP_6
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "none" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_override_line_appears_when_evidence_is_actually_suppressed() {
  # Cheap observability mitigation added on review of issue #357: the
  # override must leave a breadcrumb on the log it fired against, exactly
  # when it actually suppressed a non-none classification — so a future
  # hold/park mechanism that forgets its own pipeline-finalize.sh check
  # doesn't silently lose this signal the way #357 itself did.
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|META|gate-stop|fail|RECONCILE_EXHAUSTED
2026-01-01T00:00:10Z|IMPLEMENT|implement|done|ok
2026-01-01T00:00:11Z|META|outcome|info|completed: STEP_6
EOF
  bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'" >/dev/null
  local ok
  grep -q '|META|failure-class-override|info|.*"suppressed_class":"orchestration_failure"' "$log"
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_no_override_line_on_a_genuinely_clean_completed_run() {
  # The common case: nothing was suppressed (evidence chain already returns
  # none on its own), so no breadcrumb should appear — logging a no-op
  # override on every clean run would just be noise.
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|IMPLEMENT|implement|waiting|x
2026-01-01T00:00:10Z|IMPLEMENT|implement|done|ok
2026-01-01T00:00:11Z|META|outcome|info|completed: STEP_6
EOF
  bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'" >/dev/null
  local ok
  ! grep -q 'failure-class-override' "$log"
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_held_gate_outcome_still_classifies_approval_gate_not_none() {
  # Sanity check that the new invariant's prefix match ("^completed:") is
  # specific to a genuinely completed run and does not swallow a real
  # held: gate outcome.
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|outcome|info|held: gate' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "approval_gate" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

# ── Clean-run and repeatability guarantees (task 10.8) ─────────────────────────

test_clean_run_classifies_none_with_none_phase() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|IMPLEMENT|implement|waiting|x
2026-01-01T00:00:10Z|IMPLEMENT|implement|done|ok
2026-01-01T00:00:11Z|META|outcome|info|complete
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "none" ] &&
    [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_phase '$log'")" = "none" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_a_resolved_return_incomplete_warning_does_not_override_a_completed_run() {
  # Found replaying real archived logs (task 10.10): a run held mid-retry on
  # RETURN_INCOMPLETE, then resolved it and completed cleanly on a later
  # attempt. The stale warning must not make an otherwise-clean run classify
  # as orchestration_failure.
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|IMPLEMENT|implement|waiting|x
2026-01-01T00:00:05Z|META|gate-warn|info|RETURN_INCOMPLETE — UNCHECKED_BOXES (unchecked=2/5, artifact=openspec)
2026-01-01T00:00:06Z|IMPLEMENT|implement|fail|IMPLEMENT_RETRY
2026-01-01T00:00:10Z|IMPLEMENT|implement|waiting|retry
2026-01-01T00:00:20Z|IMPLEMENT|implement|done|ok
2026-01-01T00:00:21Z|META|outcome|info|completed: STEP_6
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "none" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_an_unresolved_return_incomplete_warning_still_classifies_orchestration_failure() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|IMPLEMENT|implement|waiting|x
2026-01-01T00:00:05Z|META|gate-warn|info|RETURN_INCOMPLETE — UNCHECKED_BOXES (unchecked=2/5, artifact=openspec)
2026-01-01T00:00:06Z|IMPLEMENT|implement|fail|IMPLEMENT_RETRY
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; EXIT_CODE=1 derive_failure_class '$log'")" = "orchestration_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_review_failure_matches_a_code_with_trailing_detail_text() {
  # Also found by replay: real gate-stop lines carry trailing detail after
  # the bare code (e.g. "ADVERSARIAL_BLOCKED — <description>"), which
  # `_derive_exit_path`'s exact-string branches never match — the classifier
  # must match by prefix, not exact string, against the raw gate-stop shape.
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED — WIL-77 adversarial review found blocking issues' >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "review_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_review_failure_matches_adversarial_blocked_with_round_detail() {
  # GitHub #203: Step 3.6 now writes the round number into the detail, and
  # the `done|BLOCKED` line precedes the gate-stop. Prefix match must hold.
  local log
  log=$(_tmp_log)
  {
    echo '2026-01-01T00:01:00Z|EXEC|adversarial-review|done|BLOCKED'
    echo '2026-01-01T00:01:01Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED — round 3 — X-1 adversarial review found blocking issues'
  } >"$log"
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")" = "review_failure" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_classification_is_repeatable() {
  local log
  log=$(_tmp_log)
  echo '2026-01-01T00:01:01Z|META|gate-stop|fail|VERIFY_EXHAUSTED' >"$log"
  local a b ok
  a=$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")
  b=$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_class '$log'")
  [ "$a" = "$b" ] && [ -n "$a" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

test_no_model_is_invoked() {
  # No `claude` binary call anywhere in the classifier's implementation. The
  # folder name `.claude/` (the worker-zone loader's fallback path) is not a
  # call; the word anywhere else is, a program below that folder too.
  _names_a_model_call() { sed 's|\.claude/||g' | grep -E '\bclaude\b' >/dev/null; }
  local call
  for call in 'claude -p x' 'x=$(claude -p x)' '"$HOME/.claude/local/claude" -p x' '/usr/bin/claude'; do
    _names_a_model_call <<<"$call" || return 1
  done
  ! _names_a_model_call <"$LIB_DIR/exit-path.sh"
}

# ── derive_failure_phase ─────────────────────────────────────────────────────────

test_phase_reports_last_failing_verifier_phase() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|VERIFY|verify|waiting|attempt 1
2026-01-01T00:00:10Z|META|verifier-result|info|{"verifier":"playwright_uat","verdict":"FAIL","phase":"VERIFY"}
2026-01-01T00:00:11Z|VERIFY|verify|fail|FAIL criterion 2
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_phase '$log'")" = "VERIFY" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

# #656: the verifier-result scan breaks out of its read loop at the first FAIL
# (newest first). With a log far larger than a pipe buffer, the writer feeding
# that loop used to die of SIGPIPE, and a `set -euo pipefail` caller then
# exited 141 with no output. 5 runs, so a timing-dependent failure shows.
test_phase_survives_early_break_on_a_large_log() {
  local log i
  log=$(_tmp_log)
  {
    echo "2026-01-01T00:00:00Z|VERIFY|verify|waiting|attempt 1"
    for i in $(seq 1 4000); do
      echo "2026-01-01T00:00:01Z|META|verifier-result|info|{\"verifier\":\"playwright_uat\",\"verdict\":\"PASS\",\"phase\":\"IMPLEMENT\",\"pad\":\"$(printf '%0100d' 0)\"}"
    done
    echo '2026-01-01T00:00:10Z|META|verifier-result|info|{"verifier":"playwright_uat","verdict":"FAIL","phase":"VERIFY"}'
    echo "2026-01-01T00:00:11Z|VERIFY|verify|fail|FAIL criterion 2"
  } >"$log"
  local ok=0 out
  for i in $(seq 1 5); do
    # Called directly, not inside $(...): bash turns errexit off in a command
    # substitution, which hides the failure from a caller that captures it.
    out=$(bash -c "set -euo pipefail; source '$LIB_DIR/exit-path.sh'; derive_failure_phase '$log'") || {
      ok=1
      break
    }
    [ "$out" = "VERIFY" ] || {
      ok=1
      break
    }
  done
  rm -rf "$(dirname "$log")"
  return $ok
}

# #656: the fallback lookups must not fail a direct `set -euo pipefail` caller
# when a grep in them matches nothing (no verifier results, no fail bracket).
test_phase_fallbacks_are_errexit_safe() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|IMPLEMENT|implement|waiting|x
2026-01-01T00:00:11Z|META|gate-stop|fail|EXEC_NO_ARTIFACT
EOF
  local ok=0 out
  out=$(bash -c "set -euo pipefail; source '$LIB_DIR/exit-path.sh'; derive_failure_phase '$log'") || ok=1
  [ "$out" = "IMPLEMENT" ] || ok=1
  rm -rf "$(dirname "$log")"
  return $ok
}

test_phase_falls_back_to_last_running_phase_for_a_gate_stop() {
  local log
  log=$(_tmp_log)
  cat >"$log" <<'EOF'
2026-01-01T00:00:00Z|IMPLEMENT|implement|waiting|x
2026-01-01T00:00:10Z|IMPLEMENT|implement|done|ok
2026-01-01T00:00:11Z|META|gate-stop|fail|EXEC_NO_ARTIFACT
EOF
  local ok
  [ "$(bash -c "source '$LIB_DIR/exit-path.sh'; derive_failure_phase '$log'")" = "IMPLEMENT" ]
  ok=$?
  rm -rf "$(dirname "$log")"
  return $ok
}

_run "sourcing alone has no side effects" test_sourcing_alone_has_no_side_effects
_run "sourcing defines functions only" test_sourcing_defines_functions_only
_run "class: human_intervention" test_class_human_intervention
_run "class: approval_gate via held outcome" test_class_approval_gate_via_held_outcome
_run "class: approval_gate via revoked approval" test_class_approval_gate_via_revoked
_run "class: verification_failure" test_class_verification_failure
_run "class: review_failure via exhaustion" test_class_review_failure_via_exhaustion
_run "class: review_failure via unparseable verdict" test_class_review_failure_via_unparseable_verdict
_run "class: review_failure via blocked adversarial review" test_class_review_failure_via_blocked_adversarial
_run "class: test_failure" test_class_test_failure
_run "class: orchestration_failure via router error" test_class_orchestration_failure_via_router_error
_run "class: orchestration_failure via named gate-stop" test_class_orchestration_failure_via_named_gate_stop
_run "class: orchestration_failure via CRITIQUE_NOT_RUN gate-stop" test_class_orchestration_failure_via_critique_not_run
_run "class: orchestration_failure via unnamed gate-stop catch-all" test_class_orchestration_failure_via_unnamed_gate_stop_catchall
_run "class: timeout on stall kill" test_class_timeout_on_stall_kill
_run "class: infrastructure_failure on non-stall kill" test_class_infrastructure_failure_on_non_stall_kill
_run "pre-C0 bare auto-kill string classifies infrastructure_failure" test_a_pre_c0_kill_with_bare_auto_kill_string_classifies_infrastructure_failure
_run "class: infrastructure_failure on worker API error" test_class_infrastructure_failure_on_worker_api_error
_run "class: agent_failure fallback" test_class_agent_failure_fallback
_run "class: agent_failure via phase-inspector" test_class_agent_failure_via_phase_inspector
_run "class: readiness via TICKET_NOT_READY gate-stop" test_class_readiness_via_ticket_not_ready_gate_stop
_run "class: readiness via PLANNED_BODY_INCOMPLETE gate-stop" test_class_readiness_via_planned_body_incomplete_gate_stop
_run "class: readiness via CRITIQUE_BLOCKED gate-stop" test_class_readiness_via_critique_blocked_gate_stop
_run "class: readiness via plan-missing gate-hold log line, not outcome" test_class_readiness_via_plan_missing_gate_hold_line_not_outcome
_run "class: approval_gate still wins with no plan-missing log line" test_class_approval_gate_still_wins_when_no_plan_missing_line
_run "class: a plan-missing hold of an earlier run is ignored" test_class_ignores_a_plan_missing_hold_of_an_earlier_run
_run "class: a revoked approval of an earlier run is ignored" test_class_ignores_a_revoked_approval_of_an_earlier_run
_run "class: readiness completed run still classifies none" test_class_readiness_completed_run_still_classifies_none
_run "readiness reclassification is retroactive on an archived log" test_readiness_reclassification_is_retroactive_on_an_archived_log
_run "exit path ignores a gate-stop from an earlier run (#821)" test_exit_path_ignores_gate_stop_from_an_earlier_run
_run "exit path reports the current run's gate-stop (#821)" test_exit_path_reports_gate_stop_of_the_current_run
_run "exit path without a run-id reads the whole log" test_exit_path_without_run_id_reads_whole_log
_run "completed outcome overrides stale gate-stop evidence"test_completed_outcome_overrides_stale_gate_stop_evidence
_run "completed outcome overrides stale VERIFY_EXHAUSTED evidence" test_completed_outcome_overrides_stale_verify_exhausted_evidence
_run "held: gate outcome still classifies approval_gate, not none" test_held_gate_outcome_still_classifies_approval_gate_not_none
_run "override breadcrumb appears when evidence is actually suppressed" test_override_line_appears_when_evidence_is_actually_suppressed
_run "no override breadcrumb on a genuinely clean completed run" test_no_override_line_on_a_genuinely_clean_completed_run
_run "clean run classifies none/none" test_clean_run_classifies_none_with_none_phase
_run "a resolved RETURN_INCOMPLETE warning does not override a completed run" test_a_resolved_return_incomplete_warning_does_not_override_a_completed_run
_run "an unresolved RETURN_INCOMPLETE warning still classifies orchestration_failure" test_an_unresolved_return_incomplete_warning_still_classifies_orchestration_failure
_run "review_failure matches a code with trailing detail text" test_review_failure_matches_a_code_with_trailing_detail_text
_run "review_failure matches ADVERSARIAL_BLOCKED with round detail" test_review_failure_matches_adversarial_blocked_with_round_detail
_run "classification is repeatable" test_classification_is_repeatable
_run "no model is invoked" test_no_model_is_invoked
_run "phase: reports last failing verifier's phase" test_phase_reports_last_failing_verifier_phase
_run "phase: falls back to last running phase for a gate-stop" test_phase_falls_back_to_last_running_phase_for_a_gate_stop
_run "phase: survives an early loop exit on a large log (#656)" test_phase_survives_early_break_on_a_large_log
_run "phase: fallbacks are safe under set -e (#656)" test_phase_fallbacks_are_errexit_safe

echo ""
echo "exit-path: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
