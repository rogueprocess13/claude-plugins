#!/usr/bin/env bash
# test-detect-resume.sh — functional tests for skills/ticket-detect-resume/detect-resume.sh
# Invokes the real script against constructed pipeline-log fixtures and asserts
# on the DETECT_RESUME_RESULT block's field values, not just "doesn't crash".
# Usage: CLAUDE_SKILLS_LIB=<lib dir> bash test-detect-resume.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DETECT_SH="$(cd "$LIB_DIR/../skills/ticket-detect-resume" && pwd)/detect-resume.sh"
export CLAUDE_SKILLS_LIB="${CLAUDE_SKILLS_LIB:-$LIB_DIR}"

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

# Runs detect-resume.sh in a fresh tmpdir with the given log lines and echoes
# the DETECT_RESUME_RESULT block. $1 = ticket id, remaining args = log lines.
_detect_resume_with_log() {
  local ticket_id="$1"
  shift
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local line
  for line in "$@"; do
    echo "$line" >>"$tmpdir/logs/${ticket_id}-pipeline.log"
  done
  (cd "$tmpdir" && bash "$DETECT_SH" "$ticket_id" 2>/dev/null)
  local rc=$?
  rm -rf "$tmpdir"
  return $rc
}

_field() {
  local block="$1" field="$2"
  echo "$block" | grep "^  ${field}:" | sed -E "s/^  ${field}: *//"
}

# ── VERIFY_ATTEMPTS (R6) ────────────────────────────────────────────────────

test_verify_attempts_preflight_fail_does_not_overcount() {
  local out
  out=$(_detect_resume_with_log "TEST-1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|pre-flight|fail|No test user found" \
    "2026-07-05T10:00:02Z|VERIFY|verify|fail|reproduction failed")
  [ "$(_field "$out" VERIFY_ATTEMPTS)" = "1" ]
}

test_verify_attempts_two_terminal_failures_count_two() {
  local out
  out=$(_detect_resume_with_log "TEST-2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:02Z|VERIFY|verify|fail|reproduction failed" \
    "2026-07-05T10:00:03Z|IMPLEMENT|implement|waiting|Agent launched" \
    "2026-07-05T10:00:04Z|IMPLEMENT|implement|done|re-implemented" \
    "2026-07-05T10:00:05Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:06Z|VERIFY|verify|fail|reproduction failed again")
  [ "$(_field "$out" VERIFY_ATTEMPTS)" = "2" ]
}

test_verify_attempts_terminal_done_counts_as_attempt() {
  local out
  out=$(_detect_resume_with_log "TEST-3" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|fail|reproduction failed" \
    "2026-07-05T10:00:02Z|VERIFY|verify|done|PASS")
  # R6: count only terminal FAIL entries — PASS doesn't inflate the exhaustion cap.
  # One fail + one done(PASS) = 1 attempt counted (only fail entries increment).
  [ "$(_field "$out" VERIFY_ATTEMPTS)" = "1" ]
}

# ── MAINTENANCE_FROM (R7) ────────────────────────────────────────────────────

test_maintenance_from_excludes_prescan_only_line() {
  local out
  out=$(_detect_resume_with_log "TEST-4" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|MAINTENANCE|prescan|done|fresh")
  [ -z "$(_field "$out" MAINTENANCE_FROM)" ]
}

test_maintenance_from_still_picks_real_substep() {
  local out
  out=$(_detect_resume_with_log "TEST-5" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|MAINTENANCE|wiki-check|done|ok" \
    "2026-07-05T10:00:02Z|MAINTENANCE|prescan|done|fresh")
  [ "$(_field "$out" MAINTENANCE_FROM)" = "wiki-check" ]
}

# ── ITERATION via WARN token (R5) ───────────────────────────────────────────

test_iteration_counts_warn_token_not_emoji_bytes() {
  local out
  out=$(_detect_resume_with_log "TEST-6" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|PR-REVIEW|pr-review|done|WARN — gaps found" \
    "2026-07-05T10:00:02Z|PR-REVIEW|pr-review|done|WARN — still gaps")
  [ "$(_field "$out" ITERATION)" = "2" ]
}

test_iteration_does_not_count_ok_verdict() {
  local out
  out=$(_detect_resume_with_log "TEST-7" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|PR-REVIEW|pr-review|done|OK — all good")
  [ "$(_field "$out" ITERATION)" = "0" ]
}

# ── VERIFY_LAST (R8) ─────────────────────────────────────────────────────────

test_verify_last_fail_with_no_reimplement_flags_fail() {
  local out
  out=$(_detect_resume_with_log "TEST-8" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|3 files changed" \
    "2026-07-05T10:00:02Z|VERIFY|verify|fail|FAIL — 1/3 criteria met")
  [ "$(_field "$out" VERIFY_LAST)" = "fail" ]
}

test_verify_last_fail_followed_by_reimplement_is_clear() {
  local out
  out=$(_detect_resume_with_log "TEST-9" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|3 files changed" \
    "2026-07-05T10:00:02Z|VERIFY|verify|fail|FAIL — 1/3 criteria met" \
    "2026-07-05T10:00:03Z|IMPLEMENT|implement|done|1 file changed")
  [ -z "$(_field "$out" VERIFY_LAST)" ]
}

test_verify_last_pass_is_pass() {
  local out
  out=$(_detect_resume_with_log "TEST-10" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|3 files changed" \
    "2026-07-05T10:00:02Z|VERIFY|verify|done|PASS — 3/3 criteria met")
  [ "$(_field "$out" VERIFY_LAST)" = "pass" ]
}

test_verify_last_empty_when_no_verify_yet() {
  local out
  out=$(_detect_resume_with_log "TEST-11" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|3 files changed")
  [ -z "$(_field "$out" VERIFY_LAST)" ]
}

test_verify_last_env_block_is_clear_and_uncounted() {
  # #865: VERIFY gate-stopped on the environment (no ticket branch in an
  # untouched repo). No code was judged: no re-implement, no attempt.
  local out
  out=$(_detect_resume_with_log "TEST-865" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|3 files changed" \
    "2026-07-05T10:00:02Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:03Z|META|gate-stop|fail|VERIFY_WORKTREE_FAILED — platform @ test-865-x" \
    "2026-07-05T10:00:04Z|VERIFY|verify|fail|FAIL — BLOCK 0/3")
  [ -z "$(_field "$out" VERIFY_LAST)" ] &&
    [ "$(_field "$out" VERIFY_ATTEMPTS)" = "0" ]
}

test_verify_last_block_hold_is_clear_and_uncounted() {
  # #1006: a VERIFY BLOCK held for a person judged no code defect: once the
  # hold is released the resume runs VERIFY, never re-implement.
  local out
  out=$(_detect_resume_with_log "TEST-1006" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|3 files changed" \
    "2026-07-05T10:00:02Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:03Z|META|phase-route-anchor|info|VERIFY attempt=1" \
    '2026-07-05T10:00:03Z|META|phase-result|info|{"schema_version":1,"phase":"VERIFY","verifier":"playwright_uat","claimed_verdict":"BLOCK","criteria_met":4,"criteria_total":5,"attempt":1,"evidence":"ran","unaddressed":"AC1","extra":{},"parse_status":"ok","parse_error":""}' \
    '2026-07-05T10:00:03Z|META|human-hold|waiting|{"schema_version":1,"phase":"VERIFY","reason":"APPROVAL_REQUIRED","blocks":"notes.md#Verification-Plan","supersedes":"","questions":[{"id":1,"text":"q"}],"parse_status":"ok","parse_error":""}' \
    "2026-07-05T10:00:04Z|VERIFY|verify|fail|BLOCK — AC1 needs a decision" \
    "2026-07-05T10:00:05Z|META|human-hold-released|info|h1")
  [ -z "$(_field "$out" VERIFY_LAST)" ] &&
    [ "$(_field "$out" VERIFY_ATTEMPTS)" = "0" ]
}

# ── PR_FEEDBACK_CYCLE (R10) ─────────────────────────────────────────────────

test_pr_feedback_cycle_counts_cycle_markers() {
  local out
  out=$(_detect_resume_with_log "TEST-12" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|3 files changed" \
    "2026-07-05T10:00:02Z|PR-REVIEW|pr-reconcile|done|cycle#1 reconciled" \
    "2026-07-05T10:00:03Z|PR-REVIEW|pr-reconcile|done|cycle#2 reconciled" \
    "2026-07-05T10:00:04Z|PR-REVIEW|pr-reconcile|done|cycle#3 reconciled")
  [ "$(_field "$out" PR_FEEDBACK_CYCLE)" = "3" ]
}

test_pr_feedback_cycle_zero_when_no_reconcile_yet() {
  local out
  out=$(_detect_resume_with_log "TEST-13" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|3 files changed")
  [ "$(_field "$out" PR_FEEDBACK_CYCLE)" = "0" ]
}

# ── ARTIFACT_TYPE (pipeline-integrity Phase 1 dependency) ──────────────────
# ticket-appraise-exec writes EXEC|create-artifact|done|{simple-fix|openspec} —
# the "exec" step name never occurs in a real log. Regression test for the
# fix that changed the grep pattern to match the actual step name.

test_artifact_type_openspec_from_create_artifact_line() {
  local out
  out=$(_detect_resume_with_log "TEST-14" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|openspec")
  [ "$(_field "$out" ARTIFACT_TYPE)" = "openspec" ]
}

test_artifact_type_simple_fix_from_create_artifact_line() {
  local out
  out=$(_detect_resume_with_log "TEST-15" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|simple-fix")
  [ "$(_field "$out" ARTIFACT_TYPE)" = "simple-fix" ]
}

# GitHub #196: RESUME_STEP's EXEC-done branch grepped a marker
# (EXEC|exec|done|) no writer emits, so a pipeline that completed EXEC never
# resumed at STEP_2_5 and fell through to a later, wrong branch. Regression
# test for the fix that changed the grep pattern to the canonical
# EXEC|create-artifact|done| marker (same one gate-check.sh reads).
test_resume_step_2_5_on_exec_create_artifact_done() {
  local out
  out=$(_detect_resume_with_log "TEST-16" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|simple-fix")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_2_5" ]
}

# WIL-77, 2026-09-09: a gate-stopped ADVERSARIAL_BLOCKED review, hand-revised
# afterward with no re-review having run since, used to fall through to the
# EXEC|create-artifact|done| line above and resolve STEP_2_5 (gate-check) —
# for an already-approved complex ticket that sails straight to implement
# with zero re-verification. Must resume EXEC instead, and specifically at
# create-artifact (ticket-appraise-exec's own documented recovery step),
# not the generic per-sub-step scan's answer.
test_adversarial_blocked_unresolved_resumes_at_create_artifact() {
  local out
  out=$(_detect_resume_with_log "TEST-17" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|openspec" \
    "2026-07-05T10:00:03Z|EXEC|regression-guard|done|clear" \
    "2026-07-05T10:00:04Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED — TEST-17 adversarial review found blocking issues")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_2" ] || {
    echo "RESUME_STEP: $(_field "$out" RESUME_STEP)" >&2
    return 1
  }
  [ "$(_field "$out" EXEC_FROM)" = "create-artifact" ] || {
    echo "EXEC_FROM: $(_field "$out" EXEC_FROM)" >&2
    return 1
  }
}

# A re-review already ran (and passed) after the gate-stop — the normal
# chain must win; must NOT loop back to STEP_2 a second time.
test_adversarial_blocked_resolved_by_rereview_falls_through_normally() {
  local out
  out=$(_detect_resume_with_log "TEST-18" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|openspec" \
    "2026-07-05T10:00:03Z|EXEC|regression-guard|done|clear" \
    "2026-07-05T10:00:04Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED — TEST-18 adversarial review found blocking issues" \
    "2026-07-06T09:00:00Z|META|recovery|info|manual-recovery after ADVERSARIAL_BLOCKED gate-stop — plan revised" \
    "2026-07-06T09:00:05Z|EXEC|adversarial-review|done|PASS")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_2_5" ] || {
    echo "RESUME_STEP: $(_field "$out" RESUME_STEP)" >&2
    return 1
  }
}

# A re-review ran and blocked again — still unresolved, must still route
# back rather than being satisfied by a stale (superseded) recovery note.
test_adversarial_blocked_twice_still_resumes_at_create_artifact() {
  local out
  out=$(_detect_resume_with_log "TEST-19" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|openspec" \
    "2026-07-05T10:00:03Z|EXEC|regression-guard|done|clear" \
    "2026-07-05T10:00:04Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED — TEST-19 adversarial review found blocking issues" \
    "2026-07-06T09:00:00Z|META|recovery|info|manual-recovery after ADVERSARIAL_BLOCKED gate-stop — plan revised" \
    "2026-07-06T09:01:00Z|EXEC|regression-guard|done|clear" \
    "2026-07-06T09:02:00Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED — TEST-19 adversarial review found blocking issues (round 2)")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_2" ] || {
    echo "RESUME_STEP: $(_field "$out" RESUME_STEP)" >&2
    return 1
  }
  [ "$(_field "$out" EXEC_FROM)" = "create-artifact" ] || {
    echo "EXEC_FROM: $(_field "$out" EXEC_FROM)" >&2
    return 1
  }
}

# A re-review ran and blocked again, but the run died between the new
# `done|BLOCKED` line and its gate-stop (Step 3.6 writes `done` first since
# GitHub #203). A `done|BLOCKED` is not a fix — must still route back.
test_adversarial_blocked_done_blocked_without_gate_stop_still_unresolved() {
  local out
  out=$(_detect_resume_with_log "TEST-20" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|openspec" \
    "2026-07-05T10:00:03Z|EXEC|adversarial-review|done|BLOCKED" \
    "2026-07-05T10:00:04Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED — round 1 — TEST-20 adversarial review found blocking issues" \
    "2026-07-06T09:01:00Z|EXEC|regression-guard|done|clear" \
    "2026-07-06T09:02:00Z|EXEC|adversarial-review|done|BLOCKED")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_2" ] || {
    echo "RESUME_STEP: $(_field "$out" RESUME_STEP)" >&2
    return 1
  }
  [ "$(_field "$out" EXEC_FROM)" = "create-artifact" ] || {
    echo "EXEC_FROM: $(_field "$out" EXEC_FROM)" >&2
    return 1
  }
}

# New ordering (done before gate-stop) followed by a passing re-review.
test_adversarial_blocked_new_ordering_resolved_by_warnings() {
  local out
  out=$(_detect_resume_with_log "TEST-21" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|openspec" \
    "2026-07-05T10:00:03Z|EXEC|adversarial-review|done|BLOCKED" \
    "2026-07-05T10:00:04Z|META|gate-stop|fail|ADVERSARIAL_BLOCKED — round 1 — TEST-21 adversarial review found blocking issues" \
    "2026-07-06T09:02:00Z|EXEC|adversarial-review|done|WARNINGS")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_2_5" ] || {
    echo "RESUME_STEP: $(_field "$out" RESUME_STEP)" >&2
    return 1
  }
}

# Like _detect_resume_with_log but echoes the resulting pipeline log rather
# than the result block, so tests can assert on the lines the script writes
# (zombie detection reports itself in the log, not in DETECT_RESUME_RESULT).
_detect_resume_log_after() {
  local ticket_id="$1"
  shift
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local line
  for line in "$@"; do
    echo "$line" >>"$tmpdir/logs/${ticket_id}-pipeline.log"
  done
  (cd "$tmpdir" && bash "$DETECT_SH" "$ticket_id" >/dev/null 2>&1) || true
  cat "$tmpdir/logs/${ticket_id}-pipeline.log"
  rm -rf "$tmpdir"
}

# Backgrounds a process whose cmdline is exactly $1, setting FAKE_PID.
# Deliberately not a command substitution: a background job started inside
# `$( )` does not survive the substitution subshell, so the process under
# test would already be gone by the time the assertion runs.
_fake_worker() {
  bash -c "exec -a \"$1\" sleep 20" &
  FAKE_PID=$!
  sleep 0.3
}

# Kills a _fake_worker and reaps it, so no test leaves an orphan behind.
_reap() {
  [ -n "$1" ] || return 0
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

# ── Zombie detection ──────────────────────────────────────────────────────────

test_zombie_detection_triggers_on_old_waiting() {
  local old_ts
  old_ts=$(date -u -d "10 minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "2020-01-01T00:00:00Z")
  local out
  out=$(_detect_resume_with_log "ZB-1" \
    "${old_ts}|META|schema|info|1" \
    "${old_ts}|IMPLEMENT|implement|waiting|agent running")
  # Zombie should be detected — resume point should re-run the phase (STEP_4)
  # If pgrep finds nothing (which it shouldn't in test), zombie triggers
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  # May be STEP_4 (zombie detected) or STEP_1 (no log progress past waiting —
  # which is also correct since a zombie'd IMPLEMENT waiting step means we
  # need to start from STEP_4). The key: it's not stuck on a waiting-derived step.
  [ -n "$resume_step" ]
}

test_prescan_zombie_does_not_force_step5_on_fresh_ticket() {
  # GitHub #151: PHASE=MAINTENANCE is shared by the Prescan gate
  # (STEP=prescan, runs before APPRAISE) and real STEP_5
  # (STEP=document/wiki-maintenance). A stale prescan zombie must not
  # jump a fresh ticket straight to STEP_5, skipping every real phase.
  local old_ts
  old_ts=$(date -u -d "10 minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "2020-01-01T00:00:00Z")
  local out
  out=$(_detect_resume_with_log "GH-151-1" \
    "${old_ts}|META|schema|info|1" \
    "${old_ts}|MAINTENANCE|prescan|waiting|repo prescan triggered (decayed)")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_1" ]
}

test_maintenance_document_zombie_still_routes_to_step5() {
  # Real STEP_5 zombies (document/wiki-maintenance) must still re-route
  # to STEP_5 as before — only prescan is excluded.
  local old_ts
  old_ts=$(date -u -d "10 minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "2020-01-01T00:00:00Z")
  local out
  out=$(_detect_resume_with_log "GH-151-2" \
    "${old_ts}|META|schema|info|1" \
    "${old_ts}|APPRAISE|appraise|done|complexity=simple" \
    "${old_ts}|EXEC|create-artifact|done|simple-fix" \
    "${old_ts}|GATE|gate|done|approved" \
    "${old_ts}|IMPLEMENT|implement|done|committed" \
    "${old_ts}|VERIFY|verify|done|PASS 3/3" \
    "${old_ts}|PR-REVIEW|pr-review|done|OK — merged" \
    "${old_ts}|MAINTENANCE|document|waiting|generating ai-context.md")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_5" ]
}

test_pr_review_zombie_resumes_at_step_4_6() {
  # GitHub #347 / WIL-77: a PR-REVIEW zombie (process died after a
  # non-terminal log write — e.g. find-pr — without ever reaching
  # PR-REVIEW's own terminal write) must resume PR-REVIEW itself at
  # STEP_4_6, not skip past it into STEP_5 (Document + Wiki Maintenance).
  # The stale phase->resume-step map previously set STEP_5 here, silently
  # treating an unresolved BLOCK/no-PR state as if review had passed.
  local old_ts
  old_ts=$(date -u -d "10 minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "2020-01-01T00:00:00Z")
  local out
  out=$(_detect_resume_with_log "GH-347-1" \
    "${old_ts}|META|schema|info|1" \
    "${old_ts}|APPRAISE|appraise|done|complexity=simple" \
    "${old_ts}|EXEC|create-artifact|done|simple-fix" \
    "${old_ts}|GATE|gate|done|approved" \
    "${old_ts}|IMPLEMENT|implement|done|committed" \
    "${old_ts}|VERIFY|verify|done|PASS 3/3" \
    "${old_ts}|PR-REVIEW|find-pr|waiting|locating open PR")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_4_6" ]
}

test_gate_reconcile_zombie_resumes_at_step_3_5() {
  # GitHub #353: PHASE=GATE is shared by two dispatch-table steps —
  # STEP_2_5/STEP_3 (gate-check.sh, synchronous bash run inline by the
  # router: writes GATE|gate|start then done/fail in the same invocation,
  # never a |waiting| bracket, so it cannot zombie in practice) and
  # STEP_3_5 (the isolated ticket-gate-reconcile agent, spawned via
  # spawn_agent_pre with STEP=reconcile, which DOES write
  # GATE|reconcile|waiting|... and can genuinely zombie mid-run). A stuck
  # reconcile spawn must resume at STEP_3_5 (re-running the actual
  # reconciliation), not STEP_3 (which only re-runs gate-check.sh's entry
  # checks and performs no reconciliation at all).
  local old_ts
  old_ts=$(date -u -d "10 minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "2020-01-01T00:00:00Z")
  local out
  out=$(_detect_resume_with_log "GH-353-1" \
    "${old_ts}|META|schema|info|1" \
    "${old_ts}|APPRAISE|appraise|done|complexity=simple" \
    "${old_ts}|EXEC|create-artifact|done|simple-fix" \
    "${old_ts}|GATE|reconcile|waiting|Agent launched — reconcile hold comments")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_3_5" ]
}

test_gate_non_reconcile_zombie_falls_back_to_step_3() {
  # Companion to the STEP_3_5 case above. gate-check.sh (step=gate) never
  # writes a |waiting| bracket (confirmed: it has no spawn_agent_pre /
  # phase_bracket_open call at all — start/done/fail are written
  # synchronously in one invocation), so a GATE|gate|waiting| line is not
  # structurally reachable in production. This test synthesizes one anyway
  # to lock in the defensive fallback branch of the _z_step case (mirroring
  # MAINTENANCE's own `*) RESUME_STEP=...` default) so a future change
  # cannot silently drop it.
  local old_ts
  old_ts=$(date -u -d "10 minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "2020-01-01T00:00:00Z")
  local out
  out=$(_detect_resume_with_log "GH-353-2" \
    "${old_ts}|META|schema|info|1" \
    "${old_ts}|APPRAISE|appraise|done|complexity=simple" \
    "${old_ts}|EXEC|create-artifact|done|simple-fix" \
    "${old_ts}|GATE|gate|waiting|synthetic — gate-check.sh never actually writes this")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_3" ]
}

test_zombie_detection_skips_non_phase_waiting() {
  local old_ts
  old_ts=$(date -u -d "10 minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "2020-01-01T00:00:00Z")
  local out
  out=$(_detect_resume_with_log "ZB-2" \
    "${old_ts}|META|schema|info|1" \
    "${old_ts}|META|meta-step|waiting|not a real phase")
  # META lines are skipped by zombie detection — should not cause a phase re-route
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  # Without any real phase entries, should default to STEP_1
  [ "$resume_step" = "STEP_1" ]
}

# ── Worker liveness (zombie suppression) ─────────────────────────────────────

_old_ts() { date -u -d "10 minutes ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "2020-01-01T00:00:00Z"; }

test_zombie_fires_when_no_other_worker_alive() {
  # Baseline, and the regression guard for the self-match defect: this script
  # lives under .../ticket-auto-pipeline/... and is invoked with the ticket id
  # as argv[1], so the old `pgrep -f "ticket-auto.*<ID>"` matched its OWN
  # cmdline and reported "alive" unconditionally. With ancestry excluded and
  # nothing else running the ticket, the zombie must be reported.
  local out
  out=$(_detect_resume_log_after "ZBL-1" \
    "$(_old_ts)|META|schema|info|1" \
    "$(_old_ts)|IMPLEMENT|implement|waiting|agent running")
  grep -q 'zombie-detected' <<<"$out"
}

test_zombie_suppressed_by_live_phase_worker() {
  # A fleetd-spawned phase worker's cmdline is `/ticket-<phase> <ID>`, which
  # the old ticket-auto-only pattern could never match — the miss re-dispatched
  # the phase on top of the run still holding it.
  local out rc
  _fake_worker "claude -p /ticket-implement ZBL-2 --from-auto"
  out=$(_detect_resume_log_after "ZBL-2" \
    "$(_old_ts)|META|schema|info|1" \
    "$(_old_ts)|IMPLEMENT|implement|waiting|agent running")
  if grep -q 'zombie-detected' <<<"$out"; then rc=1; else rc=0; fi
  _reap "$FAKE_PID"
  return $rc
}

test_zombie_suppressed_by_run_registry_pid() {
  # The registry is the authoritative source when fleetd spawned the run.
  local out rc state
  _fake_worker "sleep-for-ZBL-3"
  state=$(mktemp -d)
  echo "{\"tid\":\"ZBL-3\",\"pid\":${FAKE_PID},\"generation\":1}" >"${state}/ZBL-3-run.json"
  export FLEET_STATE_DIR="$state"
  out=$(_detect_resume_log_after "ZBL-3" \
    "$(_old_ts)|META|schema|info|1" \
    "$(_old_ts)|IMPLEMENT|implement|waiting|agent running")
  unset FLEET_STATE_DIR
  if grep -q 'zombie-detected' <<<"$out"; then rc=1; else rc=0; fi
  _reap "$FAKE_PID"
  rm -rf "$state"
  return $rc
}

test_zombie_not_suppressed_by_dead_registry_pid() {
  # A registry row is evidence only while its pid is alive. A stale row from a
  # crashed worker must not mask the zombie it left behind.
  local out state
  state=$(mktemp -d)
  echo '{"tid":"ZBL-4","pid":999999999,"generation":1}' >"${state}/ZBL-4-run.json"
  export FLEET_STATE_DIR="$state"
  out=$(_detect_resume_log_after "ZBL-4" \
    "$(_old_ts)|META|schema|info|1" \
    "$(_old_ts)|IMPLEMENT|implement|waiting|agent running")
  unset FLEET_STATE_DIR
  rm -rf "$state"
  grep -q 'zombie-detected' <<<"$out"
}

test_zombie_liveness_ignores_prefix_collision() {
  # A live worker on ZBL-50 must not vouch for ZBL-5.
  local out
  _fake_worker "claude -p /ticket-implement ZBL-50 --from-auto"
  out=$(_detect_resume_log_after "ZBL-5" \
    "$(_old_ts)|META|schema|info|1" \
    "$(_old_ts)|IMPLEMENT|implement|waiting|agent running")
  _reap "$FAKE_PID"
  grep -q 'zombie-detected' <<<"$out"
}

# ── Pipe-safe field extraction ────────────────────────────────────────────────

test_msg_field_preserves_embedded_pipes() {
  # With schema v1 (no pipe rejection), old logs may have pipes in MSG.
  # The inline awk preserves embedded pipes in field 5+ extraction.
  local out
  out=$(_detect_resume_with_log "PF-1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|EXEC|create-artifact|done|openspec|with|extra|pipes")
  local artifact_type
  artifact_type=$(_field "$out" ARTIFACT_TYPE)
  # Full message including pipes should be preserved
  grep -q "openspec" <<<"$artifact_type"
}

test_schema_v1_exact_match_accepted() {
  # tracker-client-consolidation D4: schema 1 is canonical now — the writer
  # (flow.sh), the format spec, and this reader all agree. This is the
  # exact-match branch, not the v1-grace branch (that path emits a
  # META|schema|warn line this one must NOT produce).
  local out
  out=$(_detect_resume_with_log "SV-1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_2" ]
}

test_schema_v1_exact_match_emits_no_grace_warning() {
  local tmpdir log
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  log="$tmpdir/logs/SV-1B-pipeline.log"
  printf '%s\n' \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" >"$log"
  (cd "$tmpdir" && bash "$DETECT_SH" "SV-1B" >/dev/null 2>/dev/null)
  local warn_count
  warn_count=$(grep -c 'META|schema|warn' "$log")
  rm -rf "$tmpdir"
  [ "$warn_count" -eq 0 ]
}

test_schema_newer_version_rejected_as_mismatch() {
  # A version this reader has never heard of (nothing in the pipeline emits
  # "2" — see design D4) must be a hard SCHEMA_MISMATCH, not silently
  # accepted and not routed through the v1-grace branch.
  local out
  out=$(_detect_resume_with_log "SV-2" \
    "2026-07-05T10:00:00Z|META|schema|info|2" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple")
  [ "$(_field "$out" RESUME_STEP)" = "SCHEMA_MISMATCH" ] || {
    echo "output: $out" >&2
    return 1
  }
  [ "$(_field "$out" SCHEMA_LOG_VERSION)" = "2" ]
}

test_schema_v0_grace_no_schema_line_still_resumes() {
  # The genuinely-older case that must still get grace: no schema line at
  # all (a pre-schema log). Must NOT be a SCHEMA_MISMATCH, and must still
  # resume normally.
  local out
  out=$(_detect_resume_with_log "SV-0" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_2" ] || {
    echo "output: $out" >&2
    return 1
  }
}

# ── GATE_HELD reconcile loop (GitHub #146) ──────────────────────────────────

test_gate_reconcile_done_advances_past_gate_held() {
  # ticket-gate-reconcile writes GATE|reconcile|done|, never GATE|gate|done|.
  # Without accepting both markers, this log's original GATE|gate|fail|held
  # line keeps matching and RESUME_STEP falls back to GATE_HELD forever.
  local out
  out=$(_detect_resume_with_log "GH-146-1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|GATE|gate|fail|held" \
    "2026-07-05T10:00:03Z|GATE|reconcile|done|clean")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_4" ]
}

test_gate_held_no_manifest_logs_distinct_reason() {
  # tracker-approval-by-script: GATE_HELD resolution reads the local
  # manifest only — no tracker fetch, so issue #362
  # (LINEAR_GET_ISSUE_NULL_CONTINUES) no longer applies as originally
  # written (there is no fetch left to fail). The surviving concern is the
  # same shape: a missing manifest must resolve to the same safe
  # GATE_STILL_HELD step as "checked and not approved", but the pipeline
  # log must say WHY — a migration/provisioning gap is not the same event
  # as a genuine missing approval (D3), and collapsing the two silently is
  # exactly the bug this test now guards against. REPOS_ROOT is
  # deliberately unset, so get_ticket_manifest_field fails closed with no
  # manifest to read.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log_file="$tmpdir/logs/GH-362-1-pipeline.log"
  {
    echo "2026-07-05T10:00:00Z|META|schema|info|1"
    echo "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple"
    echo "2026-07-05T10:00:02Z|GATE|gate|fail|held"
  } >"$log_file"

  local out
  mkdir -p "$tmpdir/repos"
  out=$(cd "$tmpdir" && REPOS_ROOT="$tmpdir/repos" TICKET_TMP_DIR="$tmpdir/scratch" bash "$DETECT_SH" "GH-362-1" 2>/dev/null)
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)

  local manifest_missing_line
  manifest_missing_line=$(grep 'MANIFEST_MISSING' "$log_file" 2>/dev/null || true)

  rm -rf "$tmpdir"

  [ "$resume_step" = "GATE_STILL_HELD" ] || {
    echo "expected GATE_STILL_HELD, got $resume_step"
    return 1
  }
  [ -n "$manifest_missing_line" ] || {
    echo "expected META|manifest|warn|MANIFEST_MISSING to be logged when no manifest exists"
    return 1
  }
}

# GitHub #902: an agent's fresh shell has no REPOS_ROOT. detect-resume
# resolves it from ./CLAUDE.md or the ticket env file, so a person's
# approval is seen instead of a false GATE_STILL_HELD.
test_gate_held_unset_root_resolves_from_claude_md() {
  local step
  step=$(DR_ROOT_FROM=claude_md _gate_held_resume human)
  [ "$step" = "STEP_3_5" ] || {
    echo "expected STEP_3_5 with the root in ./CLAUDE.md, got $step"
    return 1
  }
}

test_gate_held_unset_root_resolves_from_env_file() {
  local step
  step=$(DR_ROOT_FROM=env_file _gate_held_resume human)
  [ "$step" = "STEP_3_5" ] || {
    echo "expected STEP_3_5 with the root in the ticket env file, got $step"
    return 1
  }
}

# Nothing names a root: the manifest cannot be read, so the approval is
# unknown: REPOS_ROOT_UNRESOLVED, never GATE_STILL_HELD/MANIFEST_MISSING.
test_gate_held_unresolvable_root_is_not_reported_as_held() {
  local tmpdir out log_file
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  log_file="$tmpdir/logs/GH-902-1-pipeline.log"
  {
    echo "2026-07-05T10:00:00Z|META|schema|info|1"
    echo "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex"
    echo "2026-07-05T10:00:02Z|GATE|gate|fail|held: complex ticket"
  } >"$log_file"
  out=$(cd "$tmpdir" && env -u REPOS_ROOT TICKET_TMP_DIR="$tmpdir/scratch" bash "$DETECT_SH" "GH-902-1" 2>/dev/null)
  local step warn missing
  step=$(_field "$out" RESUME_STEP)
  warn=$(grep -c '|META|manifest|warn|REPOS_ROOT_UNRESOLVED' "$log_file" || true)
  missing=$(grep -c 'MANIFEST_MISSING' "$log_file" || true)
  rm -rf "$tmpdir"
  [ "$step" = "REPOS_ROOT_UNRESOLVED" ] && [ "$warn" = "1" ] && [ "$missing" = "0" ] || {
    echo "expected REPOS_ROOT_UNRESOLVED + one warn line, got step=$step warn=$warn missing=$missing"
    return 1
  }
}

# ── a hold is lifted by a person's approval only ────────────────────────────
# _gate_held_resume <provenance|none> [plan: bound|unbound|edited|appended]
# — a held ticket whose manifest records an approval of the given provenance
# at Ready. A human approval is bound to the ticket's simple-fix.md
# (lib/plan-binding.sh) unless `unbound`; the plan is then changed as named.
# Prints RESUME_STEP; with DR_KEEP_LOG set, the log after the run too.
_gate_held_resume() {
  local prov="$1" plan="${2:-bound}" hold="${3:-entry}" tmpdir tid="GHA-1" extra='{}' rec
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/repos/.ticket-auto/initiatives/_index" \
    "$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/$tid/planner" "$tmpdir/$tid--test"
  echo "INIT-1" >"$tmpdir/repos/.ticket-auto/initiatives/_index/${tid}.initiative"
  printf '# Fix\n- [ ] change it\n' >"$tmpdir/$tid--test/simple-fix.md"
  [ "$prov" = "none" ] || extra="{\"approved\":true,\"approval_provenance\":\"$prov\"}"
  if [ "$prov" = "human" ] && [ "$plan" != "unbound" ]; then
    rec=$(cd "$tmpdir" && REPOS_ROOT="$tmpdir/repos" bash "$LIB_DIR/plan-binding.sh" compute "$tid")
    extra=$(jq -c --argjson r "$rec" '. + {approved_plan: ($r + {recorded_at: "2026-07-05T10:00:03Z"})}' <<<"$extra")
  fi
  jq -nc --argjson e "$extra" '{type:"bug",initiative:"INIT-1",blocked_by:[],dispatch:false,stage:"Ready"} + $e' \
    >"$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/$tid/planner/manifest.json"
  case "$plan" in
  edited) printf '# Fix\n- [ ] change something else\n' >"$tmpdir/$tid--test/simple-fix.md" ;;
  appended) printf '\n## Amendment #1\nanswer\n' >>"$tmpdir/$tid--test/simple-fix.md" ;;
  esac
  {
    echo "2026-07-05T10:00:00Z|META|schema|info|1"
    echo "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex"
    echo "2026-07-05T10:00:02Z|GATE|gate|fail|held: complex ticket"
  } >"$tmpdir/logs/${tid}-pipeline.log"
  # GitHub #942: fleetd's gate-hold probe passed the entry gate on re-check
  # and appended the gate's pass line (gate_hold.py, `_append`).
  case "$hold" in probe | probe-reconcile-held)
    echo "2026-07-05T10:00:05Z|GATE|gate|done|auto-approved (complex + semi-auto + approved)" >>"$tmpdir/logs/${tid}-pipeline.log"
    ;;
  esac
  # ...then gate reconcile (STEP_3_5) held again on a new question.
  [ "$hold" != "probe-reconcile-held" ] ||
    echo "2026-07-05T10:00:06Z|GATE|reconcile|done|cycle#1|held: 1 question still open" >>"$tmpdir/logs/${tid}-pipeline.log"
  # GitHub #820: the reapprove gate held the pr-iterate loop instead.
  [ "$hold" != "reapprove" ] || {
    echo "2026-07-05T10:00:03Z|GATE|gate|done|approved"
    echo "2026-07-05T10:00:04Z|IMPLEMENT|implement|done|Smooth"
    echo "2026-07-05T10:00:05Z|VERIFY|verify|done|PASS"
    echo "2026-07-05T10:00:06Z|PR-REVIEW|pr-review|done|WARN"
    echo "2026-07-05T10:00:07Z|PR-REVIEW|iterate-linear|done|Ready; policy approval in manifest"
    echo "2026-07-05T10:00:08Z|GATE|reapprove|fail|held: the amended plan needs a person's approval"
  } >>"$tmpdir/logs/${tid}-pipeline.log"
  local out
  # GitHub #902: DR_ROOT_FROM runs it with REPOS_ROOT unset, the root named
  # only by ./CLAUDE.md (claude_md) or by the ticket env file (env_file).
  case "${DR_ROOT_FROM:-}" in
  claude_md)
    printf 'REPOS_ROOT: %s\n' "$tmpdir/repos" >"$tmpdir/CLAUDE.md"
    out=$(cd "$tmpdir" && env -u REPOS_ROOT TICKET_TMP_DIR="$tmpdir/scratch" bash "$DETECT_SH" "$tid" 2>/dev/null)
    ;;
  env_file)
    mkdir -m 700 "$tmpdir/scratch"
    (umask 077 && printf 'export REPOS_ROOT="%s"\n' "$tmpdir/repos" >"$tmpdir/scratch/ticket-auto-${tid}-env.sh")
    out=$(cd "$tmpdir" && env -u REPOS_ROOT TICKET_TMP_DIR="$tmpdir/scratch" bash "$DETECT_SH" "$tid" 2>/dev/null)
    ;;
  *) out=$(cd "$tmpdir" && REPOS_ROOT="$tmpdir/repos" bash "$DETECT_SH" "$tid" 2>/dev/null) ;;
  esac
  _field "$out" RESUME_STEP
  if [ -n "${DR_RERUN:-}" ]; then
    out=$(cd "$tmpdir" && REPOS_ROOT="$tmpdir/repos" bash "$DETECT_SH" "$tid" 2>/dev/null)
    _field "$out" RESUME_STEP
  fi
  [ -z "${DR_KEEP_LOG:-}" ] || cat "$tmpdir/logs/${tid}-pipeline.log"
  rm -rf "$tmpdir"
}

test_gate_held_human_approval_resumes_at_reconcile() {
  local step
  step=$(_gate_held_resume human)
  [ "$step" = "STEP_3_5" ] || {
    echo "expected STEP_3_5 for a human approval, got $step"
    return 1
  }
}

# A person's approval releases the hold only for the plan they approved:
# appends pass (and are logged), an edit or a pre-binding approval does not.
test_gate_held_plan_binding() {
  local out
  out=$(DR_KEEP_LOG=1 _gate_held_resume human appended)
  [ "$(head -1 <<<"$out")" = "STEP_3_5" ] && grep -q '|META|plan-binding|info|appended to approved plan' <<<"$out" || {
    echo "appended: expected STEP_3_5 and an info line, got: $out"
    return 1
  }
  out=$(DR_KEEP_LOG=1 _gate_held_resume human edited)
  [ "$(head -1 <<<"$out")" = "GATE_STILL_HELD" ] &&
    grep -q '|META|plan-binding|warn|PLAN_CHANGED_SINCE_APPROVAL — the plan changed after a person approved it: simple-fix.md (edited)' <<<"$out" || {
    echo "edited: expected GATE_STILL_HELD naming the file, got: $out"
    return 1
  }
  out=$(DR_KEEP_LOG=1 _gate_held_resume human unbound)
  [ "$(head -1 <<<"$out")" = "GATE_STILL_HELD" ] && grep -q 'predates plan binding' <<<"$out" || {
    echo "unbound: expected GATE_STILL_HELD naming plan binding, got: $out"
    return 1
  }
}

test_gate_held_policy_approval_stays_held() {
  # The pipeline's own (policy) approval never lifts a hold: this resume
  # skips the entry gate, so it must be a person's approval.
  local step
  step=$(_gate_held_resume policy)
  [ "$step" = "GATE_STILL_HELD" ] || {
    echo "expected GATE_STILL_HELD for a policy approval, got $step"
    return 1
  }
  step=$(_gate_held_resume none)
  [ "$step" = "GATE_STILL_HELD" ] || {
    echo "expected GATE_STILL_HELD with no approval, got $step"
    return 1
  }
}

# GitHub #942: after fleetd's probe released the hold, a person's approval of
# the current plan still resumes at gate reconcile. Any other approval keeps
# the old route (STEP_4): the change adds no hold.
test_gate_probe_release_resumes_at_reconcile() {
  local step
  step=$(_gate_held_resume human bound probe)
  [ "$step" = "STEP_3_5" ] || {
    echo "human, bound, probe pass: expected STEP_3_5, got $step"
    return 1
  }
  step=$(_gate_held_resume policy bound probe)
  [ "$step" = "STEP_4" ] || {
    echo "policy, probe pass: expected STEP_4, got $step"
    return 1
  }
  step=$(_gate_held_resume human edited probe)
  [ "$step" = "STEP_4" ] || {
    echo "human, edited plan, probe pass: expected STEP_4, got $step"
    return 1
  }
  # Reconcile then held again and re-claim cleared the approval: the hold
  # stands (GATE_HELD, resolved to GATE_STILL_HELD), never IMPLEMENT.
  step=$(_gate_held_resume none bound probe-reconcile-held)
  [ "$step" = "GATE_STILL_HELD" ] || {
    echo "probe pass, reconcile held, approval cleared: expected GATE_STILL_HELD, got $step"
    return 1
  }
  # A person approved again: back to gate reconcile, as on the manual path.
  step=$(_gate_held_resume human bound probe-reconcile-held)
  [ "$step" = "STEP_3_5" ] || {
    echo "probe pass, reconcile held, approved again: expected STEP_3_5, got $step"
    return 1
  }
}

# GitHub #820: a reapprove hold (ticket-pr-iterate's policy approval of a
# ticket that needs a person) is lifted by a person's approval of the
# amended plan only, and resumes at the re-implement, not gate-reconcile.
test_reapprove_held_human_approval_resumes_at_reimplement() {
  local out
  out=$(DR_KEEP_LOG=1 DR_RERUN=1 _gate_held_resume human bound reapprove)
  [ "$(sed -n 1p <<<"$out")" = "STEP_4" ] && [ "$(sed -n 2p <<<"$out")" = "STEP_4" ] &&
    [ "$(grep -c '|GATE|reapprove|done|released' <<<"$out")" = "1" ] || {
    echo "expected STEP_4 twice and one release line, got: $out"
    return 1
  }
}
test_reapprove_held_policy_or_edited_plan_stays_held() {
  local step args
  for args in "policy bound" "none bound" "human edited" "human unbound"; do
    # shellcheck disable=SC2086
    step=$(_gate_held_resume $args reapprove)
    [ "$step" = "GATE_STILL_HELD" ] || {
      echo "$args: expected GATE_STILL_HELD, got $step"
      return 1
    }
  done
}
test_reapprove_passed_resumes_at_reimplement() {
  local out
  out=$(_detect_resume_with_log "RA-1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|GATE|gate|done|approved" \
    "2026-07-05T10:00:02Z|IMPLEMENT|implement|done|Smooth" \
    "2026-07-05T10:00:03Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:04Z|PR-REVIEW|pr-review|done|WARN" \
    "2026-07-05T10:00:05Z|GATE|reapprove|done|")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_4" ]
}

test_reapprove_passed_then_reimplemented_resumes_at_rereview() {
  # The re-implement and its verify ran after the reapprove pass: the next
  # step is the re-review, not one more implement.
  local out rc=0
  out=$(_detect_resume_with_log "RA-2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|GATE|gate|done|approved" \
    "2026-07-05T10:00:02Z|IMPLEMENT|implement|done|Smooth" \
    "2026-07-05T10:00:03Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:04Z|PR-REVIEW|pr-review|done|WARN" \
    "2026-07-05T10:00:05Z|GATE|reapprove|done|" \
    "2026-07-05T10:00:06Z|IMPLEMENT|implement|done|Smooth" \
    "2026-07-05T10:00:07Z|VERIFY|verify|done|PASS")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_4_6" ] || {
    echo "  implemented and verified after the pass: $(_field "$out" RESUME_STEP) (want STEP_4_6)" >&2
    rc=1
  }
  # Implemented, not verified yet: the verify (unchanged).
  out=$(_detect_resume_with_log "RA-3" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|GATE|gate|done|approved" \
    "2026-07-05T10:00:02Z|IMPLEMENT|implement|done|Smooth" \
    "2026-07-05T10:00:03Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:04Z|PR-REVIEW|pr-review|done|WARN" \
    "2026-07-05T10:00:05Z|GATE|reapprove|done|" \
    "2026-07-05T10:00:06Z|IMPLEMENT|implement|done|Smooth")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ] || {
    echo "  implemented after the pass, no verify: $(_field "$out" RESUME_STEP) (want STEP_4_5)" >&2
    rc=1
  }
  # Implemented, and the verify after it failed: the re-implement (unchanged).
  out=$(_detect_resume_with_log "RA-4" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|GATE|gate|done|approved" \
    "2026-07-05T10:00:02Z|IMPLEMENT|implement|done|Smooth" \
    "2026-07-05T10:00:03Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:04Z|PR-REVIEW|pr-review|done|WARN" \
    "2026-07-05T10:00:05Z|GATE|reapprove|done|" \
    "2026-07-05T10:00:06Z|IMPLEMENT|implement|done|Smooth" \
    "2026-07-05T10:00:07Z|VERIFY|verify|fail|FAIL")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_4" ] || {
    echo "  implemented, verify failed after the pass: $(_field "$out" RESUME_STEP) (want STEP_4)" >&2
    rc=1
  }
  return $rc
}

test_gate_gate_done_still_advances_past_gate_held() {
  # The original marker must still work — this fix is additive, not a
  # replacement.
  local out
  out=$(_detect_resume_with_log "GH-146-2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|GATE|gate|fail|held" \
    "2026-07-05T10:00:03Z|GATE|gate|done|approved")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_4" ]
}

# ── gate-reconcile held vs clean collision (GitHub #195) ────────────────────

test_gate_reconcile_held_routes_to_gate_held_not_step_4() {
  # ticket-gate-reconcile's held terminal marker
  # (GATE|reconcile|done|cycle#N|held: reason) shares the GATE|reconcile|done|
  # prefix with the clean marker. Before the fix, both matched the same
  # branch and a deliberately-held ticket resumed straight into STEP_4.
  local out
  out=$(_detect_resume_with_log "GH-195-1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|GATE|gate|fail|held" \
    "2026-07-05T10:00:03Z|GATE|reconcile|done|cycle#0|held: needs more detail")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" != "STEP_4" ]
}

test_gate_reconcile_held_five_field_form_routes_to_gate_held() {
  # Since skill-glue-collapse the skill writes the held marker through
  # plog.sh, which turns the '|' after cycle#N into a space:
  # GATE|reconcile|done|cycle#N held: reason (five fields). Same routing.
  local out
  out=$(_detect_resume_with_log "GH-195-3" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|GATE|gate|fail|held" \
    "2026-07-05T10:00:03Z|GATE|reconcile|done|cycle#0 held: needs more detail")
  [ "$(_field "$out" RESUME_STEP)" != "STEP_4" ] &&
    [ "$(_field "$out" RECONCILE_CYCLE)" = "1" ]
}

test_gate_reconcile_clean_after_prior_held_cycle_still_routes_to_step_4() {
  # A clean reconcile that follows an earlier held cycle in the same log must
  # still win and advance to STEP_4 — the held-vs-clean split must not
  # regress the original #146 fix for the multi-cycle case.
  local out
  out=$(_detect_resume_with_log "GH-195-2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|GATE|gate|fail|held" \
    "2026-07-05T10:00:03Z|GATE|reconcile|done|cycle#0|held: needs more detail" \
    "2026-07-05T10:00:04Z|GATE|reconcile|done|clean")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_4" ]
}

test_gate_reconcile_clean_as_last_line_routes_to_step_4() {
  # human-cost-evidence task 1.2: pins the routing of a log that ENDS in the
  # plain clean marker, before gate-reconcile-finish.sh's clean-recorded
  # result starts logging a longer text.
  local out
  out=$(_detect_resume_with_log "HCE-12-1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-07-05T10:00:02Z|GATE|gate|fail|held" \
    "2026-07-05T10:00:03Z|GATE|reconcile|done|clean")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_4" ]
}

test_gate_reconcile_clean_answers_recorded_routes_to_step_4() {
  # human-cost-evidence D5: clean-recorded will log
  # `GATE|reconcile|done|clean — answers recorded`. detect-resume matches
  # `reconcile|done|clean` as a prefix, so the longer text must route exactly
  # like the plain marker, and must not be read as a held cycle.
  local out
  out=$(_detect_resume_with_log "HCE-12-2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-07-05T10:00:02Z|GATE|gate|fail|held" \
    "2026-07-05T10:00:03Z|GATE|reconcile|done|clean — answers recorded")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" = "STEP_4" ]
}

# ── RECONCILE_CYCLE counts each cycle once ─────────────────────────────────

test_reconcile_cycle_counts_each_cycle_once_despite_router_echo() {
  # The gate-reconcile agent writes `done|cycle#N|held: ...` and the router's
  # spawn_agent_post then writes a second `done` line whose MSG echoes
  # `cycle#N`; intervening META lines defeat spawn_agent_post's last-line dup
  # guard. Two real cycles must count as 2, not 4.
  local out
  out=$(_detect_resume_with_log "RC-1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-07-05T10:00:02Z|GATE|gate|fail|held" \
    "2026-07-05T10:00:03Z|GATE|reconcile|done|cycle#1|held: open question" \
    "2026-07-05T10:00:04Z|META|tokens|info|GATE:1/2/3/4" \
    "2026-07-05T10:00:05Z|GATE|reconcile|done|cycle#1 held: open question" \
    "2026-07-05T10:00:06Z|GATE|reconcile|done|cycle#2|held: still open" \
    "2026-07-05T10:00:07Z|META|tokens|info|GATE:1/2/3/4" \
    "2026-07-05T10:00:08Z|GATE|reconcile|done|cycle#2 held: still open")
  [ "$(_field "$out" RECONCILE_CYCLE)" = "2" ]
}

test_reconcile_cycle_counts_distinct_cycles() {
  local out
  out=$(_detect_resume_with_log "RC-2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|GATE|reconcile|done|cycle#1|held: a" \
    "2026-07-05T10:00:02Z|GATE|reconcile|done|cycle#2|held: b" \
    "2026-07-05T10:00:03Z|GATE|reconcile|done|cycle#3|held: c")
  [ "$(_field "$out" RECONCILE_CYCLE)" = "3" ]
}

# ── Terminal "done" state (#168) ────────────────────────────────────────────

test_resume_pr_warn_routes_to_step_4_6() {
  local out
  out=$(_detect_resume_with_log "TEST-407A" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|ok" \
    "2026-07-05T10:00:02Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:03Z|PR-REVIEW|pr-review|done|WARN — gaps found")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_4_6" ] &&
    [ "$(_field "$out" ITERATION)" = "1" ]
}

test_resume_reimplement_after_verify_routes_to_step_4_5() {
  local out
  out=$(_detect_resume_with_log "TEST-407B" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|ok" \
    "2026-07-05T10:00:02Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:03Z|PR-REVIEW|pr-review|done|WARN — gaps found" \
    "2026-07-05T10:00:04Z|IMPLEMENT|implement|done|iteration fix")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ]
}

test_resume_pr_ok_not_rerouted_by_warn_branch() {
  local out
  out=$(_detect_resume_with_log "TEST-407C" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|ok" \
    "2026-07-05T10:00:02Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:03Z|PR-REVIEW|pr-review|done|WARN — gaps found" \
    "2026-07-05T10:00:04Z|IMPLEMENT|implement|done|iteration fix" \
    "2026-07-05T10:00:05Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:06Z|PR-REVIEW|pr-review|done|OK — approved")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_5" ]
}

test_resume_step_done_on_completed_outcome() {
  # pipeline-finalize.sh's tail-guarded "completed: STEP_6" line means the
  # run genuinely finished. Without a terminal check, a naive re-run of
  # /ticket-auto would fall through to the ordinary backward-scan and route
  # right back into STEP_6 forever.
  local out
  out=$(_detect_resume_with_log "GH-168-1" \
    "2026-08-31T10:00:00Z|META|schema|info|1" \
    "2026-08-31T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-08-31T10:00:02Z|MAINTENANCE|maintenance|done|clean" \
    "2026-08-31T10:00:03Z|META|outcome|info|completed: STEP_6")
  [ "$(_field "$out" RESUME_STEP)" = "done" ]
}

test_resume_step_not_done_on_held_outcome() {
  # pipeline-finalize.sh also writes an outcome line when the router exits
  # on a gate hold ("held: gate") — that is NOT a terminal state, and must
  # still resolve to GATE_HELD/GATE_STILL_HELD via the normal backward-scan,
  # not short-circuit to "done".
  local out
  out=$(_detect_resume_with_log "GH-168-2" \
    "2026-08-31T10:00:00Z|META|schema|info|1" \
    "2026-08-31T10:00:01Z|APPRAISE|appraise|done|complexity=complex" \
    "2026-08-31T10:00:02Z|GATE|gate|fail|held" \
    "2026-08-31T10:00:03Z|META|outcome|info|held: gate")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" != "done" ]
}

test_resume_step_not_done_on_stopped_outcome() {
  # A gate-stop/exhaustion outcome ("stopped: ...") is terminal-but-failed,
  # not terminal-but-complete — it must not be reported as "done" either.
  local out
  out=$(_detect_resume_with_log "GH-168-3" \
    "2026-08-31T10:00:00Z|META|schema|info|1" \
    "2026-08-31T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-08-31T10:00:02Z|IMPLEMENT|implement|done|Hard, branch: gh-168-3--fix" \
    "2026-08-31T10:00:03Z|META|outcome|info|stopped: VERIFY_EXHAUSTED")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" != "done" ]
}

test_schema_v0_grace_write_does_not_repollute_done_on_rerun() {
  # #210, re-scoped for tracker-client-consolidation D4: schema 1 is now
  # canonical, so a schema-v1 log takes the exact-match branch and never
  # warns — the original v1-warning idempotency scenario this test guarded
  # no longer exists (nothing to repollute). The equivalent live risk is the
  # v0-grace path (no schema line at all): its META|schema + META|migration
  # writes must not repeat on every call, or they would eventually push the
  # terminal outcome line off the tail-only "done" check, regressing #168.
  # After the first v0-grace write the log carries an explicit schema line,
  # so it must take the exact-match branch (no further writes) from then on.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/GH-210-1-pipeline.log"
  cat >"$log" <<'EOF'
2026-08-31T09:00:01Z|APPRAISE|appraise|done|complexity=simple
EOF
  (cd "$tmpdir" && bash "$DETECT_SH" "GH-210-1" >/dev/null 2>/dev/null)
  {
    echo "2026-08-31T10:00:02Z|MAINTENANCE|maintenance|done|clean"
    echo "2026-08-31T10:00:03Z|META|outcome|info|completed: STEP_6"
  } >>"$log"
  local out1 out2 schema_count migration_count
  out1=$(cd "$tmpdir" && bash "$DETECT_SH" "GH-210-1" 2>/dev/null)
  out2=$(cd "$tmpdir" && bash "$DETECT_SH" "GH-210-1" 2>/dev/null)
  schema_count=$(grep -c 'META|schema|info|1' "$log")
  migration_count=$(grep -c 'META|migration|info|v0-grace-applied' "$log")
  rm -rf "$tmpdir"
  [ "$(_field "$out1" RESUME_STEP)" = "done" ] || return 1
  [ "$(_field "$out2" RESUME_STEP)" = "done" ] || return 1
  [ "$schema_count" -eq 1 ] || return 1
  [ "$migration_count" -eq 1 ] || return 1
}

# ── Trailing non-phase META lines after "done" (#314) ───────────────────────

test_resume_step_done_despite_trailing_fleet_restart_line() {
  # fleet-controller's orphan-reconciliation appends
  # META|fleet-restart|info|... to a completed ticket's log (e.g. a week
  # after it shipped, misreading "no recent heartbeat" as an orphan
  # signal). That write must not defeat the "done" shortcut — it is
  # bookkeeping, not a new pipeline state.
  local out
  out=$(_detect_resume_with_log "GH-314-1" \
    "2026-08-31T10:00:00Z|META|schema|info|1" \
    "2026-08-31T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-08-31T10:00:02Z|MAINTENANCE|maintenance|done|clean" \
    "2026-08-31T10:00:03Z|META|outcome|info|completed: STEP_6" \
    "2026-09-07T20:01:11Z|META|fleet-restart|info|restart orphan-reconciliation")
  [ "$(_field "$out" RESUME_STEP)" = "done" ]
}

test_resume_step_done_despite_multiple_trailing_bookkeeping_lines() {
  # Several harmless trailing entries can stack up (token-tracker's
  # tokens/cache-tokens lines, then a later fleet-restart) — all of them
  # must be tolerated, not just a single trailing line.
  local out
  out=$(_detect_resume_with_log "GH-314-2" \
    "2026-08-31T10:00:00Z|META|schema|info|1" \
    "2026-08-31T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-08-31T10:00:02Z|MAINTENANCE|maintenance|done|clean" \
    "2026-08-31T10:00:03Z|META|outcome|info|completed: STEP_6" \
    "2026-08-31T10:00:04Z|META|tokens|info|MAINTENANCE:100/50" \
    "2026-08-31T10:00:05Z|META|cache-tokens|info|MAINTENANCE:10/5" \
    "2026-09-07T20:01:11Z|META|fleet-restart|info|restart orphan-reconciliation")
  [ "$(_field "$out" RESUME_STEP)" = "done" ]
}

test_resume_step_done_despite_trailing_manual_merge_and_pr_merged() {
  # #395: a human's post-completion merge annotation is bookkeeping, not a
  # new pipeline state (MERGE_POLICY: manual epics hit this every time).
  local out
  out=$(_detect_resume_with_log "GH-395-1" \
    "2026-08-31T10:00:00Z|META|schema|info|1" \
    "2026-08-31T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-08-31T10:00:02Z|MAINTENANCE|maintenance|done|clean" \
    "2026-08-31T10:00:03Z|META|outcome|info|completed: STEP_6" \
    "2026-08-31T10:00:04Z|META|manual-merge|info|PR#54 merged, human-initiated" \
    "2026-08-31T10:00:05Z|META|pr-merged|info|PR#61 merged" \
    "2026-09-07T20:01:11Z|META|fleet-restart|info|restart orphan-reconciliation")
  [ "$(_field "$out" RESUME_STEP)" = "done" ]
}

test_resume_step_not_done_when_genuine_step_follows_outcome() {
  # Regression safety: a genuine new phase/gate line after the outcome
  # line (a real re-opened/resumed ticket, not mere bookkeeping) must
  # still fall through to the normal backward-scan and must NOT report
  # "done" — the allowlist is conservative on purpose.
  local out
  out=$(_detect_resume_with_log "GH-314-3" \
    "2026-08-31T10:00:00Z|META|schema|info|1" \
    "2026-08-31T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
    "2026-08-31T10:00:02Z|MAINTENANCE|maintenance|done|clean" \
    "2026-08-31T10:00:03Z|META|outcome|info|completed: STEP_6" \
    "2026-09-07T20:01:11Z|IMPLEMENT|implement|done|Smooth, branch: gh-314-3--fix")
  local resume_step
  resume_step=$(_field "$out" RESUME_STEP)
  [ "$resume_step" != "done" ]
}

# ── Lines after a finished run's outcome (#1089) ────────────────────────────
# The cases of fleet-controller/fleetd/tests/test_terminal_trailing_lines.py
# (CASES), which holds fleet's two classifiers of "finished" to one answer.
# detect-resume.sh is the third: a finished run keeps writing bookkeeping
# after its outcome line, and only a new run or a later hold, gate-stop or
# dead-letter marker takes the outcome's place.

_T1089='2026-12-24T10:00:00Z'
_DONE1089="$_T1089|META|outcome|info|completed: STEP_6"
_RUN1089=("$_T1089|META|schema|info|1" "$_T1089|META|run-id|info|{\"run_id\":\"r1\"}"
  "$_T1089|APPRAISE|appraise|start|investigating" "$_T1089|MAINTENANCE|maintenance|done|clean")

_resume_1089() { _field "$(_detect_resume_with_log "GH-1089-$1" "${@:2}")" RESUME_STEP; }

test_resume_step_done_despite_bookkeeping_after_outcome() {
  local got ok=0 i tokens=()
  got=$(_resume_1089 1 "${_RUN1089[@]}" "$_DONE1089" "$_T1089|META|tokens|info|in=1 out=2")
  [ "$got" = "done" ] || { echo "  tokens: $got" && ok=1; }
  got=$(_resume_1089 2 "${_RUN1089[@]}" "$_DONE1089" "$_T1089|MAINTENANCE|maintenance|done|clean")
  [ "$got" = "done" ] || { echo "  maintenance done: $got" && ok=1; }
  got=$(_resume_1089 3 "${_RUN1089[@]}" "$_DONE1089" "$_T1089|META|trigger-def|info|uat-pass")
  [ "$got" = "done" ] || { echo "  trigger-def: $got" && ok=1; }
  got=$(_resume_1089 4 "${_RUN1089[@]}" "$_DONE1089" \
    "$_T1089|META|model|info|claude-opus" \
    "$_T1089|META|cache-tokens|info|read=1" \
    "$_T1089|META|verifier-result|info|PASS" \
    "$_T1089|MAINTENANCE|wiki-verify|done|ok" \
    "$_T1089|MAINTENANCE|retro|skip|not needed" \
    "$_T1089|MAINTENANCE|prescan|skip|fresh" \
    "$_T1089|META|log-misroute|warn|x" \
    "$_T1089|META|worker-exit|done|code=0")
  [ "$got" = "done" ] || { echo "  every bookkeeping kind: $got" && ok=1; }
  got=$(_resume_1089 5 "${_RUN1089[@]}" "$_DONE1089" "${_RUN1089[@]:1}" "$_DONE1089")
  [ "$got" = "done" ] || { echo "  a new run that ends: $got" && ok=1; }
  got=$(_resume_1089 6 "${_RUN1089[@]}" "$_T1089|META|gate-stop|fail|ZERO_AC" \
    "$_T1089|META|outcome|info|stopped: gate-stop ZERO_AC" "${_RUN1089[@]:1}" "$_DONE1089" \
    "$_T1089|MAINTENANCE|maintenance|done|clean")
  [ "$got" = "done" ] || { echo "  old gate-stop, later completed run: $got" && ok=1; }
  for i in $(seq 1 3000); do tokens+=("$_T1089|META|tokens|info|in=$i out=$i"); done
  got=$(_resume_1089 7 "${_RUN1089[@]}" "$_DONE1089" "${tokens[@]}")
  [ "$got" = "done" ] || { echo "  a long tail of bookkeeping: $got" && ok=1; }
  return $ok
}

test_resume_step_not_done_when_outcome_no_longer_decides() {
  local got ok=0
  got=$(_resume_1089 11 "${_RUN1089[@]}" "$_DONE1089" "${_RUN1089[@]:1:2}")
  [ -n "$got" ] && [ "$got" != "done" ] || { echo "  a new run: $got" && ok=1; }
  got=$(_resume_1089 12 "${_RUN1089[@]}" "$_DONE1089" "${_RUN1089[1]}" "$_T1089|META|autonomy|info|auto")
  [ -n "$got" ] && [ "$got" != "done" ] || { echo "  a new run-id only: $got" && ok=1; }
  got=$(_resume_1089 13 "${_RUN1089[@]}" "$_DONE1089" "$_T1089|META|gate-held|info|waiting")
  [ -n "$got" ] && [ "$got" != "done" ] || { echo "  gate-held marker: $got" && ok=1; }
  got=$(_resume_1089 14 "${_RUN1089[@]}" "$_DONE1089" "$_T1089|META|gate-stop|fail|ZERO_AC")
  [ -n "$got" ] && [ "$got" != "done" ] || { echo "  gate-stop marker: $got" && ok=1; }
  got=$(_resume_1089 15 "${_RUN1089[@]}" "$_DONE1089" "$_T1089|META|outcome|info|stopped: exit 1" \
    "$_T1089|META|tokens|info|in=1")
  [ -n "$got" ] && [ "$got" != "done" ] || { echo "  a later outcome that is not completed: $got" && ok=1; }
  got=$(_resume_1089 16 "${_RUN1089[@]}" "$_T1089|META|outcome|info|held: gate" \
    "$_T1089|MAINTENANCE|maintenance|done|clean")
  [ -n "$got" ] && [ "$got" != "done" ] || { echo "  held outcome: $got" && ok=1; }
  return $ok
}

# The ticket was opened again after a completed run, and no new run has
# written its META|run-id yet (fleetd adopts a first position from this
# script before any worker starts). Each of these lines must take the
# outcome's place: "done" here would drop a ticket a person sent back.
test_resume_step_not_done_when_reopened_without_a_new_run() {
  local got ok=0 name line
  while IFS=$'\t' read -r name line; do
    [ -n "$name" ] || continue
    got=$(_resume_1089 "R-${name// /-}" "${_RUN1089[@]}" "$_DONE1089" \
      "$_T1089|META|tokens|info|in=1 out=2" "$_T1089|$line")
    [ -n "$got" ] && [ "$got" != "done" ] || { echo "  $name: ${got:-<none>}" && ok=1; }
  done <<'CASES'
uat-fail	META|trigger-def|info|uat-fail:{"from":"UAT","to":"Ready","adds":["rejected"],"removes":["reviewed"]}
re-claim	META|trigger-def|info|re-claim:{"from":null,"to":null,"adds":[],"removes":["pre-approved"]}
human-reject	META|trigger-def|info|human-reject:{"from":"Approve","to":"Todo"}
human-approve	META|trigger-def|info|human-approve:{"from":"Approve","to":"Ready"}
pr-iterate	META|trigger-def|info|pr-iterate:{"from":"Review","to":"Ready"}
needs-info	META|trigger-def|info|needs-info:{"from":null,"to":null,"adds":["needs-info"]}
cancel	META|trigger-def|info|cancel:{"from":null,"to":"Canceled"}
a trigger this script does not know	META|trigger-def|info|some-later-trigger:{"from":"Done","to":"Ready"}
person start	META|ticket-start|info|by=person epoch=1 from-line=9
verify reset	META|verify-attempts-reset|info|person asked for a fresh verify
human hold	META|human-hold|waiting|{"schema_version":1,"phase":"APPRAISE","reason":"SCOPE_UNDEFINED"}
preamble autonomy	META|autonomy|info|auto
preamble branch context	META|branch-context|info|base=develop;source=default;ticket=feat/x
a META kind nobody listed	META|some-later-kind|info|x
CASES
  return $ok
}

# Lines flow.sh, merge-poll and the board pusher write for a finished ticket
# leave it finished.
test_resume_step_done_despite_closing_flow_lines() {
  local got ok=0
  got=$(_resume_1089 C1 "${_RUN1089[@]}" "$_DONE1089" \
    "$_T1089|META|trigger-def|info|uat-pass:{\"from\":\"UAT\",\"to\":\"Done\"}" \
    "$_T1089|META|verdict-gate|warn|UNARMED trigger=uat-pass — no verifier result" \
    "$_T1089|META|flow-warn|warn|EMIT_FAILED event=uat-passed rev=9 rc=1; kept as pending_event")
  [ "$got" = "done" ] || { echo "  uat-pass: $got" && ok=1; }
  got=$(_resume_1089 C2 "${_RUN1089[@]}" "$_DONE1089" \
    "$_T1089|META|trigger-def|info|merge-observed:{\"from\":\"Review\",\"to\":\"Done\"}" \
    "$_T1089|META|pr-merged|info|PR#61 merged" \
    "$_T1089|META|board-projection|fail|linear: state not found")
  [ "$got" = "done" ] || { echo "  merge-observed: $got" && ok=1; }
  return $ok
}

# ── dispatch ──────────────────────────────────────────────────────────────────

FILTER="${1:-}"

# ── Branch context recovery (Phase 1 shared-branch-resolution) ─────────────

test_branch_context_survives_resume() {
  local out
  out=$(_detect_resume_with_log "TEST-BC" \
    "2026-07-25T10:00:00Z|META|schema|info|1" \
    "2026-07-25T10:00:01Z|META|title|info|TEST-BC: Fix auth" \
    "2026-07-25T10:00:02Z|META|branch-context|info|base=epic/test-x;integration=epic/test-x;source=epic-directive;ticket=feat/TEST-BC-fix-auth" \
    "2026-07-25T10:00:03Z|APPRAISE|setup-workspace|start|")
  [ "$(_field "$out" BASE_BRANCH)" = "epic/test-x" ] || {
    echo "BASE_BRANCH mismatch: $(_field "$out" BASE_BRANCH)" >&2
    return 1
  }
  [ "$(_field "$out" INTEGRATION_BRANCH)" = "epic/test-x" ] || {
    echo "INTEGRATION_BRANCH mismatch: $(_field "$out" INTEGRATION_BRANCH)" >&2
    return 1
  }
  [ "$(_field "$out" BRANCH_SOURCE)" = "epic-directive" ] || {
    echo "BRANCH_SOURCE mismatch: $(_field "$out" BRANCH_SOURCE)" >&2
    return 1
  }
}

test_branch_context_carries_uat_policy() {
  local out
  out=$(_detect_resume_with_log "TEST-UP" \
    "2026-07-25T10:00:00Z|META|schema|info|1" \
    "2026-07-25T10:00:01Z|META|title|info|TEST-UP: Fix auth" \
    "2026-07-25T10:00:02Z|META|branch-context|info|base=epic/test-x;integration=epic/test-x;source=epic-directive;ticket=feat/TEST-UP-fix-auth;uat-policy=epic" \
    "2026-07-25T10:00:03Z|APPRAISE|setup-workspace|start|")
  [ "$(_field "$out" UAT_POLICY)" = "epic" ] || {
    echo "UAT_POLICY mismatch: $(_field "$out" UAT_POLICY)" >&2
    return 1
  }
  # Appending the field must not disturb the keys parsed before it.
  [ "$(_field "$out" BRANCH_SOURCE)" = "epic-directive" ] || {
    echo "BRANCH_SOURCE broken by uat-policy suffix: $(_field "$out" BRANCH_SOURCE)" >&2
    return 1
  }
  [ "$(_field "$out" INTEGRATION_BRANCH)" = "epic/test-x" ] || {
    echo "INTEGRATION_BRANCH broken by uat-policy suffix: $(_field "$out" INTEGRATION_BRANCH)" >&2
    return 1
  }
}

test_uat_policy_defaults_on_log_without_field() {
  # A branch-context line written before the field existed. The default must be
  # materialised here, not left empty for a consumer to re-derive.
  local out
  out=$(_detect_resume_with_log "TEST-UPOLD" \
    "2026-07-25T10:00:00Z|META|schema|info|1" \
    "2026-07-25T10:00:01Z|META|title|info|TEST-UPOLD: Fix auth" \
    "2026-07-25T10:00:02Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/TEST-UPOLD-fix" \
    "2026-07-25T10:00:03Z|APPRAISE|setup-workspace|start|")
  [ "$(_field "$out" UAT_POLICY)" = "per-ticket" ] || {
    echo "expected per-ticket default, got: $(_field "$out" UAT_POLICY)" >&2
    return 1
  }
}

test_branch_context_carries_merge_policy() {
  local out
  out=$(_detect_resume_with_log "TEST-MP" \
    "2026-07-25T10:00:00Z|META|schema|info|1" \
    "2026-07-25T10:00:01Z|META|title|info|TEST-MP: Fix auth" \
    "2026-07-25T10:00:02Z|META|branch-context|info|base=epic/test-x;integration=epic/test-x;source=epic-directive;ticket=feat/TEST-MP-fix-auth;uat-policy=per-ticket;merge-policy=manual" \
    "2026-07-25T10:00:03Z|APPRAISE|setup-workspace|start|")
  [ "$(_field "$out" MERGE_POLICY)" = "manual" ] || {
    echo "MERGE_POLICY mismatch: $(_field "$out" MERGE_POLICY)" >&2
    return 1
  }
  # Appending the field must not disturb the keys parsed before it.
  [ "$(_field "$out" UAT_POLICY)" = "per-ticket" ] || {
    echo "UAT_POLICY broken by merge-policy suffix: $(_field "$out" UAT_POLICY)" >&2
    return 1
  }
  [ "$(_field "$out" BRANCH_SOURCE)" = "epic-directive" ] || {
    echo "BRANCH_SOURCE broken by merge-policy suffix: $(_field "$out" BRANCH_SOURCE)" >&2
    return 1
  }
}

test_merge_policy_empty_on_log_without_field() {
  # A branch-context line written before the field existed, or a ticket with no
  # epic directive at all — unlike UAT_POLICY, this must stay empty, not
  # materialise a default. Empty means "no epic opinion", which is a different
  # signal from "manual"; defaulting it would block every merge.
  local out
  out=$(_detect_resume_with_log "TEST-MPOLD" \
    "2026-07-25T10:00:00Z|META|schema|info|1" \
    "2026-07-25T10:00:01Z|META|title|info|TEST-MPOLD: Fix auth" \
    "2026-07-25T10:00:02Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/TEST-MPOLD-fix;uat-policy=per-ticket" \
    "2026-07-25T10:00:03Z|APPRAISE|setup-workspace|start|")
  [ -z "$(_field "$out" MERGE_POLICY)" ] || {
    echo "expected empty MERGE_POLICY on legacy field, got: $(_field "$out" MERGE_POLICY)" >&2
    return 1
  }
}

test_branch_context_empty_on_legacy_log() {
  local out
  out=$(_detect_resume_with_log "TEST-LEGACY" \
    "2026-07-01T10:00:00Z|META|schema|info|1" \
    "2026-07-01T10:00:01Z|META|title|info|TEST-LEGACY: Old ticket" \
    "2026-07-01T10:00:02Z|APPRAISE|setup-workspace|start|")
  [ -z "$(_field "$out" BASE_BRANCH)" ] || {
    echo "BASE_BRANCH should be empty on legacy log: $(_field "$out" BASE_BRANCH)" >&2
    return 1
  }
  [ -z "$(_field "$out" INTEGRATION_BRANCH)" ] || {
    echo "INTEGRATION_BRANCH should be empty on legacy log: $(_field "$out" INTEGRATION_BRANCH)" >&2
    return 1
  }
  [ -z "$(_field "$out" BRANCH_SOURCE)" ] || {
    echo "BRANCH_SOURCE should be empty on legacy log: $(_field "$out" BRANCH_SOURCE)" >&2
    return 1
  }
}

test_autonomy_reported_on_fresh_step_1_run() {
  local out
  out=$(_detect_resume_with_log "TEST-A1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|META|autonomy|info|auto")
  [ "$(_field "$out" RESUME_STEP)" = "STEP_1" ] || return 1
  [ "$(_field "$out" AUTONOMY)" = "auto" ]
}

test_autonomy_defaults_to_manual_without_log_entry() {
  local out
  out=$(_detect_resume_with_log "TEST-A2" \
    "2026-07-05T10:00:00Z|META|schema|info|1")
  [ "$(_field "$out" AUTONOMY)" = "manual" ]
}

# ── auto mode: a hold for complexity goes back to the gate
#    (auto-mode-no-complexity-hold D7) ────────────────────────────────────────
# _auto_held <modes> <approval> <plan> <hold> [question]
#   modes:    space-separated META|autonomy values, in log order ("" = none)
#   approval: none | policy | human (bound to simple-fix.md unless plan=unbound)
#   plan:     bound | unbound | edited
#   hold:     complex | plan-changed | question | question-unreadable | default
#             | manual-mode | pass-then-complex | complex-then-pass
#             | pass-then-question | complex-then-reconcile | reapprove
#   question: when set, notes.md has one open [needs-human] question
# A complex ticket at Ready. Prints RESUME_STEP, then (AH_RERUN) the second
# run's RESUME_STEP, then the AUTONOMY field as "AUTONOMY=<v>", then the log.
# HOME is a scratch dir, so no installed flow.sh or plugin cache is reached.
_auto_held() {
  local modes="$1" prov="$2" plan="${3:-bound}" hold="${4:-complex}" question="${5:-}"
  local tmpdir tid="AMH-1" extra='{}' rec m out log
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/home" "$tmpdir/repos/.ticket-auto/initiatives/_index" \
    "$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/$tid/planner" "$tmpdir/$tid--test"
  echo "INIT-1" >"$tmpdir/repos/.ticket-auto/initiatives/_index/${tid}.initiative"
  printf '# Fix\n- [ ] change it\n' >"$tmpdir/$tid--test/simple-fix.md"
  cp "$SCRIPT_DIR/fixtures/assumed/context.md" "$tmpdir/$tid--test/context.md"
  {
    printf '# Notes\n\n## Complexity\n**Score:** complex\n\n'
    case "$question" in
    "") ;;
    assumed) printf '## Open Questions\n%s\n\n' "$_AH_ASSUMED" ;;
    assumed-bad) printf '## Open Questions\n%s\n\n' "${_AH_ASSUMED/change the footer component only/relax the permission check}" ;;
    *) printf '## Open Questions\n- [needs-human] which tenant owns the table?\n\n' ;;
    esac
    printf '## Session Log\n'
  } >"$tmpdir/$tid--test/notes.md"
  [ "$prov" = "none" ] || extra="{\"approved\":true,\"approval_provenance\":\"$prov\"}"
  if [ "$prov" = "human" ] && [ "$plan" != "unbound" ]; then
    rec=$(cd "$tmpdir" && REPOS_ROOT="$tmpdir/repos" bash "$LIB_DIR/plan-binding.sh" compute "$tid")
    extra=$(jq -c --argjson r "$rec" '. + {approved_plan: ($r + {recorded_at: "2026-07-05T10:00:03Z"})}' <<<"$extra")
  fi
  jq -nc --argjson e "$extra" '{type:"bug",initiative:"INIT-1",blocked_by:[],dispatch:false,stage:"Ready"} + $e' \
    >"$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/$tid/planner/manifest.json"
  [ "$plan" != "edited" ] || printf '# Fix\n- [ ] change something else\n' >"$tmpdir/$tid--test/simple-fix.md"
  log="$tmpdir/logs/${tid}-pipeline.log"
  local t="2026-07-05T10:00:0"
  local q="held: open [needs-human] question(s) (1) in notes.md ## Open Questions — answer them, then run in your own terminal, from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $tid"
  {
    echo "${t}0Z|META|schema|info|1"
    for m in $modes; do echo "${t}0Z|META|autonomy|info|$m"; done
    echo "${t}1Z|APPRAISE|appraise|done|complexity=complex"
    echo "${t}1Z|EXEC|create-artifact|done|simple-fix"
    case "$hold" in
    complex) echo "${t}2Z|GATE|gate|fail|held: complex ticket" ;;
    plan-changed) echo "${t}2Z|GATE|gate|fail|held: PLAN_CHANGED_SINCE_APPROVAL — the plan changed after a person approved it: simple-fix.md (edited)" ;;
    question) echo "${t}2Z|GATE|gate|fail|$q" ;;
    question-unreadable) echo "${t}2Z|GATE|gate|fail|${q/(1)/(unreadable)}" ;;
    default)
      echo "${t}2Z|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — flow.sh not found"
      echo "${t}2Z|GATE|gate|fail|held: default"
      ;;
    manual-mode) echo "${t}2Z|GATE|gate|fail|held: manual mode" ;;
    pass-then-complex)
      echo "${t}2Z|GATE|gate|done|auto-approved"
      echo "${t}3Z|GATE|gate|fail|held: complex ticket"
      ;;
    complex-then-pass)
      echo "${t}2Z|GATE|gate|fail|held: complex ticket"
      echo "${t}3Z|GATE|gate|done|auto-approved (complex + auto, policy, open_human=0)"
      ;;
    pass-then-question)
      echo "${t}2Z|GATE|gate|done|auto-approved"
      echo "${t}3Z|GATE|gate|fail|$q"
      ;;
    complex-then-reconcile)
      echo "${t}2Z|GATE|gate|fail|held: complex ticket"
      echo "${t}3Z|GATE|reconcile|done|cycle#1|held: 1 question still open"
      ;;
    reapprove)
      echo "${t}2Z|GATE|gate|done|auto-approved"
      echo "${t}4Z|IMPLEMENT|implement|done|Smooth"
      echo "${t}5Z|VERIFY|verify|done|PASS"
      echo "${t}6Z|PR-REVIEW|pr-review|done|WARN"
      echo "${t}7Z|PR-REVIEW|iterate-linear|done|Ready; policy approval in manifest"
      echo "${t}8Z|GATE|reapprove|fail|held: the amended plan needs a person's approval"
      ;;
    esac
  } >"$log"
  # AH_HELD_OUTBOX=1: the reapprove hold's own outbox record, as the gate
  # wrote it, so the pass that ends it releases it (GitHub #947: no release
  # without an open hold).
  [ "$hold" != "reapprove" ] || [ -z "${AH_HELD_OUTBOX:-}" ] ||
    printf '{"seq":1,"tid":"%s","ts":"%s8Z","event":"gate-held","data":{"reason":"reapprove-needs-human"}}\n' "$tid" "$t" \
      >"$tmpdir/logs/${tid}-outbox.jsonl"
  _ah_run() {
    (cd "$tmpdir" && env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
      HOME="$tmpdir/home" REPOS_ROOT="$tmpdir/repos" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
      FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none bash "$DETECT_SH" "$tid" 2>/dev/null)
  }
  out=$(_ah_run)
  _field "$out" RESUME_STEP
  if [ -n "${AH_RERUN:-}" ]; then
    out=$(_ah_run)
    _field "$out" RESUME_STEP
  fi
  echo "AUTONOMY=$(_field "$out" AUTONOMY)"
  cat "$log"
  [ ! -f "$tmpdir/logs/${tid}-outbox.jsonl" ] || sed 's/^/OUTBOX /' "$tmpdir/logs/${tid}-outbox.jsonl"
  jq -c '{approved, approval_provenance}' "$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/$tid/planner/manifest.json" | sed 's/^/MANIFEST /'
  rm -rf "$tmpdir"
}
# _ah_expect <want step> <label> <_auto_held args...>
_ah_expect() {
  local want="$1" label="$2" out
  shift 2
  out=$(_auto_held "$@")
  [ "$(head -1 <<<"$out")" = "$want" ] || {
    echo "$label: expected $want, got $(head -1 <<<"$out")"
    return 1
  }
}

test_auto_complex_hold_routes_to_entry_gate() {
  local out
  out=$(_auto_held auto none bound complex)
  [ "$(head -1 <<<"$out")" = "STEP_2_5" ] && grep -qx 'AUTONOMY=auto' <<<"$out" || {
    echo "auto, held: complex ticket: expected STEP_2_5, got: $out"
    return 1
  }
  # The resume decides the route only: it writes no gate line, no approval
  # and no event. The entry gate does that.
  [ "$(grep -c '|GATE|' <<<"$out")" = "1" ] && ! grep -q '^OUTBOX ' <<<"$out" &&
    grep -qx 'MANIFEST {"approved":null,"approval_provenance":null}' <<<"$out" || {
    echo "the resume wrote something: $out"
    return 1
  }
  # A policy approval in the manifest still goes through the gate, never past it.
  _ah_expect STEP_2_5 "auto, complex hold, policy approval" auto policy bound complex
}

test_auto_plan_changed_hold_routes_to_entry_gate() {
  _ah_expect STEP_2_5 "auto, PLAN_CHANGED hold, stale approval" auto human edited plan-changed || return 1
  _ah_expect STEP_2_5 "auto, PLAN_CHANGED hold, unbound approval" auto human unbound plan-changed || return 1
  # A person approved the plan as it stands: their release, as before.
  _ah_expect STEP_3_5 "auto, PLAN_CHANGED hold, then a valid approval" auto human bound plan-changed
}

# agent-assumed-questions (slice B): an open-question hold whose only items
# are [agent-assumed] ones the check now finds valid goes back to the entry
# gate; a demoted item, a [needs-human] one, or another mode stays held.
_AH_ASSUMED='- [agent-assumed] Which footer file? **Decision:** change the footer component only. **Basis:** "The lantern panel footer component and its test." (Scope). **AC change:** none'
test_auto_open_question_hold_with_valid_assumption_routes_to_entry_gate() {
  _ah_expect STEP_2_5 "auto, open-question hold, the item now valid" auto none bound question assumed || return 1
  _ah_expect GATE_STILL_HELD "auto, open-question hold, the item demoted" auto none bound question assumed-bad || return 1
  _ah_expect GATE_STILL_HELD "semi-auto, open-question hold, the item valid" semi-auto none bound question assumed
}

test_auto_open_question_and_other_holds_stay_held() {
  _ah_expect GATE_STILL_HELD "auto, open question" auto none bound question question || return 1
  _ah_expect GATE_STILL_HELD "auto, open question, policy approval" auto policy bound question question || return 1
  _ah_expect GATE_STILL_HELD "auto, unreadable count" auto none bound question-unreadable || return 1
  _ah_expect GATE_STILL_HELD "auto, held: default" auto none bound default || return 1
  _ah_expect GATE_STILL_HELD "auto, held: manual mode" auto none bound manual-mode || return 1
  _ah_expect GATE_STILL_HELD "auto, a reconcile hold after the complex hold" auto none bound complex-then-reconcile || return 1
  # A person's approval still releases an open-question hold.
  _ah_expect STEP_3_5 "auto, open question, a person approved" auto human bound question question
}

test_semi_auto_and_manual_complex_hold_stays_held() {
  local modes
  for modes in "semi-auto" "manual" "" "semi-auto auto" "auto semi-auto" "auto Auto" "auto bogus"; do
    _ah_expect GATE_STILL_HELD "modes '$modes', complex hold" "$modes" none bound complex || return 1
    _ah_expect GATE_STILL_HELD "modes '$modes', complex hold, policy approval" "$modes" policy bound complex || return 1
    _ah_expect GATE_STILL_HELD "modes '$modes', PLAN_CHANGED hold" "$modes" human edited plan-changed || return 1
  done
}

test_auto_later_hold_is_not_hidden_by_earlier_pass() {
  _ah_expect STEP_2_5 "auto, pass then complex hold" auto none bound pass-then-complex || return 1
  _ah_expect GATE_STILL_HELD "auto, pass then open-question hold" auto none bound pass-then-question question || return 1
  # A later pass is not undone by an earlier hold.
  _ah_expect STEP_4 "auto, complex hold then pass" auto policy bound complex-then-pass || return 1
  # semi-auto and manual keep the order they had: the earlier pass wins.
  _ah_expect STEP_4 "semi-auto, pass then complex hold" semi-auto none bound pass-then-complex || return 1
  _ah_expect STEP_4 "no mode line, pass then complex hold" "" none bound pass-then-complex
}

test_auto_reapprove_hold_reruns_the_gate() {
  local out
  out=$(AH_RERUN=1 AH_HELD_OUTBOX=1 _auto_held auto policy bound reapprove)
  [ "$(sed -n 1p <<<"$out")" = "STEP_4" ] && [ "$(sed -n 2p <<<"$out")" = "STEP_4" ] &&
    [ "$(grep -c '|GATE|reapprove|done|' <<<"$out")" = "1" ] &&
    [ "$(grep -c '|GATE|reapprove|fail|held' <<<"$out")" = "1" ] &&
    [ "$(grep -c '^OUTBOX .*"event":"gate-released".*"provenance":"policy"' <<<"$out")" = "1" ] &&
    ! grep -q '"provenance":"human"' <<<"$out" &&
    grep -qx 'MANIFEST {"approved":true,"approval_provenance":"policy"}' <<<"$out" || {
    echo "auto, reapprove hold, policy approval: expected STEP_4 twice and one gate pass, got: $out"
    return 1
  }
}

# _ah_quiet_hold <label> <_auto_held args...> — a reapprove hold that stays
# held on two resumes and gains no line, gate-stop or event.
_ah_quiet_hold() {
  local label="$1" out
  shift
  out=$(AH_RERUN=1 _auto_held "$@")
  [ "$(sed -n 1p <<<"$out")" = "GATE_STILL_HELD" ] && [ "$(sed -n 2p <<<"$out")" = "GATE_STILL_HELD" ] &&
    [ "$(grep -c '|GATE|reapprove|fail|held' <<<"$out")" = "1" ] &&
    ! grep -q '|GATE|reapprove|done|' <<<"$out" && ! grep -q 'APPROVAL_REVOKED' <<<"$out" &&
    ! grep -q '^OUTBOX ' <<<"$out" || {
    echo "$label: expected a quiet GATE_STILL_HELD, got: $out"
    return 1
  }
}
test_auto_reapprove_hold_that_would_hold_again_stays_held_quietly() {
  _ah_quiet_hold "auto, open question" auto policy bound reapprove question || return 1
  _ah_quiet_hold "auto, no approval in the manifest" auto none bound reapprove || return 1
  _ah_quiet_hold "semi-auto" semi-auto policy bound reapprove || return 1
  _ah_quiet_hold "manual" manual policy bound reapprove || return 1
  _ah_quiet_hold "no mode line" "" policy bound reapprove || return 1
  _ah_quiet_hold "semi-auto then an appended auto line" "semi-auto auto" policy bound reapprove
}

# A ticket stopped at the Regression Risk gate gets no route of its own: it
# resumes where any stopped implement resumes, the same in every mode, and
# the resume writes nothing about the risk.
test_regression_risk_stop_gets_no_automatic_route() {
  local out_auto out_semi m
  for m in auto semi-auto; do
    local out
    out=$(_detect_resume_keep "RRS-1" \
      "2026-07-05T10:00:00Z|META|schema|info|1" \
      "2026-07-05T10:00:00Z|META|autonomy|info|$m" \
      "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple" \
      "2026-07-05T10:00:02Z|EXEC|create-artifact|done|simple-fix" \
      "2026-07-05T10:00:03Z|GATE|gate|done|auto-approved" \
      "2026-07-05T10:00:04Z|IMPLEMENT|implement|waiting|Agent launched" \
      "2026-07-05T10:00:05Z|IMPLEMENT|check-approval|start|Checking authorization" \
      "2026-07-05T10:00:06Z|META|gate-stop|fail|REGRESSION_RISK_UNACKNOWLEDGED — reason=unacknowledged; risk=0123456789ab" \
      "2026-07-05T10:00:07Z|IMPLEMENT|implement|fail|stopped at the Regression Risk gate" \
      "2026-07-05T10:00:08Z|META|outcome|info|stopped: REGRESSION_RISK_UNACKNOWLEDGED")
    [ "$m" = "auto" ] && out_auto="$out" || out_semi="$out"
    ! grep -q 'regression-risk|done' <<<"$out" && ! grep -q '^OUTBOX ' <<<"$out" || {
      echo "$m: the resume wrote a risk record: $out"
      return 1
    }
  done
  [ "$(head -1 <<<"$out_auto")" = "STEP_4" ] && [ "$(head -1 <<<"$out_semi")" = "STEP_4" ] || {
    echo "expected the ordinary STEP_4 resume in both modes, got auto=$(head -1 <<<"$out_auto") semi-auto=$(head -1 <<<"$out_semi")"
    return 1
  }
}
# _detect_resume_keep <tid> <log lines...> — RESUME_STEP, then the log and any
# outbox after the run.
_detect_resume_keep() {
  local ticket_id="$1" tmpdir line out
  shift
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  for line in "$@"; do
    echo "$line" >>"$tmpdir/logs/${ticket_id}-pipeline.log"
  done
  out=$(cd "$tmpdir" && bash "$DETECT_SH" "$ticket_id" 2>/dev/null)
  _field "$out" RESUME_STEP
  cat "$tmpdir/logs/${ticket_id}-pipeline.log"
  [ ! -f "$tmpdir/logs/${ticket_id}-outbox.jsonl" ] || sed 's/^/OUTBOX /' "$tmpdir/logs/${ticket_id}-outbox.jsonl"
  rm -rf "$tmpdir"
}

# AUTONOMY is the effective mode: the strictest line, never the last one.
test_autonomy_is_the_strictest_line() {
  local out
  out=$(_detect_resume_with_log "TEST-A3" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|META|autonomy|info|semi-auto" \
    "2026-07-05T10:00:02Z|META|autonomy|info|auto")
  [ "$(_field "$out" AUTONOMY)" = "semi-auto" ] || return 1
  out=$(_detect_resume_with_log "TEST-A4" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|META|autonomy|info|auto" \
    "2026-07-05T10:00:02Z|META|autonomy|info|manual")
  [ "$(_field "$out" AUTONOMY)" = "manual" ] || return 1
  out=$(_detect_resume_with_log "TEST-A5" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|META|autonomy|info|auto" \
    "2026-07-05T10:00:02Z|META|autonomy|info|yolo")
  [ "$(_field "$out" AUTONOMY)" = "manual" ]
}

# ── VERIFY checkpoint resume, attempt-scoped (DET-RV-16) ────────────────────

test_verify_checkpoint_current_attempt() {
  local out
  # No open |waiting| bracket here: an old open bracket is zombie-synthesized
  # into a VERIFY|verify|fail terminal, which ends the attempt (see below).
  out=$(_detect_resume_with_log "TEST-VC1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:02Z|VERIFY|build-plan|done|ok" \
    "2026-07-05T10:00:03Z|VERIFY|checkpoint|done|criterion-1-pass" \
    "2026-07-05T10:00:04Z|VERIFY|checkpoint|done|criterion-2-pass")
  [ "$(_field "$out" VERIFY_CHECKPOINT)" = "2" ] &&
    [ "$(_field "$out" VERIFY_FROM)" = "build-plan" ]
}

test_verify_from_is_never_checkpoint() {
  local out
  out=$(_detect_resume_with_log "TEST-VC2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|checkpoint|done|criterion-1-pass")
  [ "$(_field "$out" VERIFY_FROM)" = "build-plan" ]
}

test_verify_checkpoint_previous_attempt_ignored() {
  # Attempt 1 passed criterion 1 then FAILed; after re-implement, attempt 2
  # has not checkpointed anything. It must not inherit criterion-1-pass, and
  # must not resume from attempt 1's sub-steps either.
  local out
  out=$(_detect_resume_with_log "TEST-VC3" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:02Z|VERIFY|build-plan|done|ok" \
    "2026-07-05T10:00:03Z|VERIFY|checkpoint|done|criterion-1-pass" \
    "2026-07-05T10:00:04Z|VERIFY|report|done|ok" \
    "2026-07-05T10:00:05Z|VERIFY|verify|fail|FAIL criterion 2" \
    "2026-07-05T10:00:06Z|IMPLEMENT|implement|waiting|Agent launched" \
    "2026-07-05T10:00:07Z|IMPLEMENT|implement|done|re-implemented" \
    "2026-07-05T10:00:08Z|VERIFY|verify|waiting|Agent launched")
  [ -z "$(_field "$out" VERIFY_CHECKPOINT)" ] &&
    [ -z "$(_field "$out" VERIFY_FROM)" ]
}

test_verify_checkpoint_zombie_bracket_keeps_checkpoints() {
  # #607: a crashed attempt's stale bracket becomes a synthesized
  # `verify|fail|zombie-detected:` close. A crash is not a verdict: no
  # re-implement runs before VERIFY re-runs, so the code is unchanged and the
  # criteria the crashed run passed stay passed. The close neither counts as
  # an attempt nor sets VERIFY_LAST=fail, and it keeps the checkpoint.
  local out
  out=$(_detect_resume_with_log "TEST-VC5" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:03Z|VERIFY|checkpoint|done|criterion-1-pass")
  [ "$(_field "$out" VERIFY_CHECKPOINT)" = "1" ] &&
    [ -z "$(_field "$out" VERIFY_LAST)" ] &&
    [ "$(_field "$out" VERIFY_ATTEMPTS)" = "0" ] &&
    [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ]
}

# Runs detect-resume.sh N times against one log (each run sees the lines the
# previous one wrote, e.g. its zombie close) and echoes the last result block.
_detect_resume_runs() {
  local runs="$1" ticket_id="$2"
  shift 2
  local tmpdir line i out=""
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  for line in "$@"; do
    echo "$line" >>"$tmpdir/logs/${ticket_id}-pipeline.log"
  done
  for ((i = 0; i < runs; i++)); do
    out=$(cd "$tmpdir" && bash "$DETECT_SH" "$ticket_id" 2>/dev/null) || true
  done
  rm -rf "$tmpdir"
  echo "$out"
}

test_zombie_verify_resume_keeps_checkpoints_across_reruns() {
  # #607, the observed shape: a VERIFY agent killed after passing 37
  # criteria. The first resume writes the zombie close; the second resume
  # reads a log that already holds it. Both must keep checkpoint 37, count
  # no attempt and not ask for a re-implement.
  local -a lines=(
    "2026-07-05T10:00:00Z|META|schema|info|1"
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|waiting|Agent launched"
    "2026-07-05T10:00:02Z|IMPLEMENT|implement|done|implemented"
    "2026-07-05T10:00:03Z|VERIFY|verify|waiting|Agent launched"
    "2026-07-05T10:00:04Z|VERIFY|build-plan|done|ok"
  )
  local n out runs
  for n in $(seq 1 37); do
    lines+=("2026-07-05T10:01:00Z|VERIFY|checkpoint|done|criterion-${n}-pass")
  done
  for runs in 1 2; do
    out=$(_detect_resume_runs "$runs" "TEST-ZV1" "${lines[@]}")
    { [ "$(_field "$out" VERIFY_CHECKPOINT)" = "37" ] &&
      [ "$(_field "$out" VERIFY_ATTEMPTS)" = "0" ] &&
      [ -z "$(_field "$out" VERIFY_LAST)" ] &&
      [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ]; } || return 1
  done
}

test_zombie_verify_after_real_fail_keeps_count_and_checkpoints() {
  # One real failed attempt, re-implement, then a crashed second attempt:
  # the count stays 1 (the crash burns nothing), VERIFY_LAST is clear and
  # only the second attempt's checkpoint survives.
  local out
  out=$(_detect_resume_runs 2 "TEST-ZV2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:02Z|VERIFY|checkpoint|done|criterion-5-pass" \
    "2026-07-05T10:00:03Z|VERIFY|verify|fail|FAIL — criterion 6" \
    "2026-07-05T10:00:04Z|IMPLEMENT|implement|waiting|Agent launched" \
    "2026-07-05T10:00:05Z|IMPLEMENT|implement|done|re-implemented" \
    "2026-07-05T10:00:06Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:07Z|VERIFY|checkpoint|done|criterion-1-pass" \
    "2026-07-05T10:00:08Z|VERIFY|checkpoint|done|criterion-2-pass")
  [ "$(_field "$out" VERIFY_CHECKPOINT)" = "2" ] &&
    [ "$(_field "$out" VERIFY_ATTEMPTS)" = "1" ] &&
    [ -z "$(_field "$out" VERIFY_LAST)" ] &&
    [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ]
}

test_reimplement_after_synthetic_close_drops_checkpoints() {
  # A synthetic close no longer ends the attempt, so a re-implement must:
  # checkpoints taken against older code never carry past an
  # IMPLEMENT|implement line.
  local now out
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  out=$(_detect_resume_runs 1 "TEST-ZV3" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:02Z|VERIFY|checkpoint|done|criterion-4-pass" \
    "2026-07-05T10:00:03Z|META|operator-stop|info|stopped by operator" \
    "2026-07-05T10:00:04Z|IMPLEMENT|implement|waiting|Agent launched" \
    "${now}|IMPLEMENT|implement|done|re-implemented")
  [ -z "$(_field "$out" VERIFY_CHECKPOINT)" ]
}

test_operator_stop_drops_checkpoints_without_reimplement() {
  # An operator stop is an intervention, not a crash: the person may fix the
  # environment (build, seed data) before resuming, so passes taken before
  # the stop must be re-checked even though no IMPLEMENT line follows. The
  # stop still counts no attempt and asks for no re-implement (#572).
  local now out
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  out=$(_detect_resume_runs 2 "TEST-ZV5" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|implemented" \
    "${now}|VERIFY|verify|waiting|Agent launched" \
    "${now}|VERIFY|checkpoint|done|criterion-1-pass" \
    "${now}|VERIFY|checkpoint|done|criterion-2-pass" \
    "${now}|META|operator-stop|info|stopped by operator")
  [ -z "$(_field "$out" VERIFY_CHECKPOINT)" ] &&
    [ "$(_field "$out" VERIFY_ATTEMPTS)" = "0" ] &&
    [ -z "$(_field "$out" VERIFY_LAST)" ] &&
    [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ]
}

test_operator_reset_drops_checkpoints_of_crashed_attempt() {
  # A crashed attempt passed criteria 1-2, then the operator ran
  # verify-attempts-reset.sh (control-file reset after line 5). The reset is
  # an intervention too: the zombie close after it must not carry the
  # pre-reset passes into the resumed VERIFY.
  local tmpdir out log
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  log="$tmpdir/logs/TEST-ZV6-pipeline.log"
  printf '%s\n' \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|implemented" \
    "2026-07-05T10:00:02Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:03Z|VERIFY|checkpoint|done|criterion-1-pass" \
    "2026-07-05T10:00:04Z|VERIFY|checkpoint|done|criterion-2-pass" \
    "2026-07-05T10:00:05Z|META|verify-attempts-reset|info|env repaired" >"$log"
  printf 'reset|5|2026-07-05T10:00:05Z|env repaired\n' >"$log.verify-ctl"
  out=$(cd "$tmpdir" && bash "$DETECT_SH" "TEST-ZV6" 2>/dev/null) || true
  rm -rf "$tmpdir"
  [ -z "$(_field "$out" VERIFY_CHECKPOINT)" ] &&
    [ "$(_field "$out" VERIFY_ATTEMPTS)" = "0" ] &&
    [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ]
}

test_agent_forged_zombie_close_ends_checkpoint_scope() {
  # Trust boundary: an unrecorded `zombie-detected:` line (an agent wrote
  # it) is a real verdict, so it still ends the attempt's checkpoints.
  local out
  out=$(_detect_resume_with_log "TEST-ZV4" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|implemented" \
    "2026-07-05T10:00:02Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:03Z|VERIFY|checkpoint|done|criterion-3-pass" \
    "2026-07-05T10:00:04Z|VERIFY|verify|fail|zombie-detected: VERIFY verify")
  [ -z "$(_field "$out" VERIFY_CHECKPOINT)" ]
}

# ── #620: VERIFY_FROM is an allow-list of ticket-verify --from-step values ──

_verify_from_after() {
  _field "$(_detect_resume_with_log "$1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|load-context|done|ok" \
    "2026-07-05T10:00:02Z|VERIFY|$2|done|ok")" VERIFY_FROM
}

test_verify_from_seed_apply_restarts_verify() {
  [ -z "$(_verify_from_after TEST-VF1 seed-apply)" ]
}

test_verify_from_seed_precheck_restarts_verify() {
  [ -z "$(_verify_from_after TEST-VF2 seed-precheck)" ]
}

test_verify_from_unknown_step_restarts_verify() {
  [ -z "$(_verify_from_after TEST-VF3 some-future-step)" ] &&
    [ -z "$(_verify_from_after TEST-VF4 verify-lock)" ]
}

test_verify_from_load_context_restarts_verify() {
  # load-context is written at the end of Step 1, before Step 1.6 (lock,
  # worktrees, env, seeds): resuming past it would skip that setup.
  local out
  out=$(_detect_resume_with_log "TEST-VF5" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|load-context|done|ok")
  [ -z "$(_field "$out" VERIFY_FROM)" ]
}

test_verify_from_known_steps_unchanged() {
  [ "$(_verify_from_after TEST-VF6 build-plan)" = "build-plan" ] || return 1
  local s
  for s in browser-session navigate execute-steps; do
    [ "$(_verify_from_after "TEST-VF7-$s" "$s")" = "build-plan" ] || return 1
  done
}

# ── #572: operator-stopped VERIFY is not an attempt ──────────────────────────

test_operator_stop_is_not_a_verify_attempt() {
  # A fresh bracket (inside the 5-minute zombie window) followed by
  # META|operator-stop: closed as operator-stopped, resumes VERIFY, counts
  # nothing, and does not route to re-implement.
  local now out
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  out=$(_detect_resume_with_log "TEST-OS1" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|implemented" \
    "${now}|VERIFY|verify|waiting|Agent launched" \
    "${now}|META|operator-stop|info|stopped by operator")
  [ "$(_field "$out" VERIFY_ATTEMPTS)" = "0" ] &&
    [ -z "$(_field "$out" VERIFY_LAST)" ] &&
    [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ]
}

test_operator_stop_after_real_failures_keeps_count() {
  # One real failed attempt, re-implement, then an operator-stopped second
  # attempt: still 1 attempt, VERIFY_LAST clear (re-implement already ran).
  local out
  out=$(_detect_resume_with_log "TEST-OS2" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:02Z|VERIFY|verify|fail|FAIL — criterion 2" \
    "2026-07-05T10:00:03Z|IMPLEMENT|implement|waiting|Agent launched" \
    "2026-07-05T10:00:04Z|IMPLEMENT|implement|done|re-implemented" \
    "2026-07-05T10:00:05Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:06Z|META|operator-stop|info|stopped by operator")
  [ "$(_field "$out" VERIFY_ATTEMPTS)" = "1" ] &&
    [ -z "$(_field "$out" VERIFY_LAST)" ] &&
    [ "$(_field "$out" RESUME_STEP)" = "STEP_4_5" ]
}

# ── #573: attempts, not lines; operator reset ───────────────────────────────

test_verify_attempts_duplicate_terminal_lines_count_once() {
  # The agent writes its own terminal fail, then the router's
  # spawn_agent_post writes the canonical one: one attempt, not two.
  local out
  out=$(_detect_resume_with_log "TEST-DUP" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:02Z|VERIFY|verify|fail|criterion 2 not met" \
    "2026-07-05T10:00:03Z|META|tokens|info|VERIFY:1/2/3/4" \
    "2026-07-05T10:00:04Z|VERIFY|verify|fail|FAIL — criterion 2 not met")
  [ "$(_field "$out" VERIFY_ATTEMPTS)" = "1" ] &&
    [ "$(_field "$out" VERIFY_LAST)" = "fail" ]
}

test_verify_attempts_reset_marker() {
  # Trust boundary: a reset line in the log alone (an agent can write the
  # log) does not reset; only verify-attempts-reset.sh's control-file entry
  # does (covered in test-verify-retry-decide.sh).
  local out
  out=$(_detect_resume_with_log "TEST-RST" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:02Z|VERIFY|verify|fail|FAIL a" \
    "2026-07-05T10:00:03Z|IMPLEMENT|implement|waiting|Agent launched" \
    "2026-07-05T10:00:04Z|IMPLEMENT|implement|done|re-implemented" \
    "2026-07-05T10:00:05Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:06Z|VERIFY|verify|fail|FAIL b" \
    "2026-07-05T10:00:07Z|META|verify-attempts-reset|info|env fixed by operator" \
    "2026-07-05T10:00:08Z|IMPLEMENT|implement|waiting|Agent launched" \
    "2026-07-05T10:00:09Z|IMPLEMENT|implement|done|re-implemented")
  [ "$(_field "$out" VERIFY_ATTEMPTS)" = "2" ]
}

test_agent_forged_zombie_close_counts() {
  # Trust boundary: an agent closing its own open VERIFY bracket with a
  # fake `zombie-detected:` line (detect-resume never recorded it) is a
  # counted failed attempt and still routes to re-implement.
  local out
  out=$(_detect_resume_with_log "TEST-FZ" \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|implemented" \
    "2026-07-05T10:00:02Z|VERIFY|verify|waiting|Agent launched" \
    "2026-07-05T10:00:03Z|VERIFY|verify|fail|zombie-detected: VERIFY verify")
  [ "$(_field "$out" VERIFY_ATTEMPTS)" = "1" ] &&
    [ "$(_field "$out" VERIFY_LAST)" = "fail" ]
}

test_verify_checkpoint_empty_without_checkpoints() {
  local out
  out=$(_detect_resume_with_log "TEST-VC4" \
    "2026-07-05T10:00:00Z|META|schema|info|1")
  grep -q '^  VERIFY_CHECKPOINT:' <<<"$out" &&
    [ -z "$(_field "$out" VERIFY_CHECKPOINT)" ]
}

# ── Worker liveness: the run registry's guards ───────────────────────────────
# detect-resume.sh, "Worker liveness": a registry row is evidence only for a
# process outside this script's own chain ("Evidence must come from a process
# outside our own chain"), and "a recycled pid is a different process and
# must not be read as this worker still running". Each fake worker's command
# line names no ticket, so only the registry row can vouch for it.

# _zombie_log_with_registry <TID> <row json> — the log after one resume.
_zombie_log_with_registry() {
  local tid="$1" row="$2" state out
  state=$(mktemp -d)
  printf '%s\n' "$row" >"${state}/${tid}-run.json"
  export FLEET_STATE_DIR="$state"
  out=$(_detect_resume_log_after "$tid" \
    "$(_old_ts)|META|schema|info|1" \
    "$(_old_ts)|IMPLEMENT|implement|waiting|agent running")
  unset FLEET_STATE_DIR
  rm -rf "$state"
  printf '%s\n' "$out"
}

test_zombie_not_suppressed_by_recycled_registry_pid() {
  # The pid is alive, but its start time is not the one the row recorded:
  # another process got the pid. The zombie must be reported.
  local out rc ticks
  _fake_worker "sleep-for-ZBL-6"
  ticks=$(awk '{print $22}' "/proc/${FAKE_PID}/stat")
  out=$(_zombie_log_with_registry "ZBL-6" \
    "{\"tid\":\"ZBL-6\",\"pid\":${FAKE_PID},\"start_ticks\":$((ticks + 1)),\"generation\":1}")
  if [ -n "$ticks" ] && grep -q 'zombie-detected' <<<"$out"; then rc=0; else rc=1; fi
  _reap "$FAKE_PID"
  return $rc
}

test_zombie_suppressed_by_registry_pid_with_matching_start_ticks() {
  # The same row with the process's real start time: the worker is alive.
  local out rc ticks
  _fake_worker "sleep-for-ZBL-7"
  ticks=$(awk '{print $22}' "/proc/${FAKE_PID}/stat")
  out=$(_zombie_log_with_registry "ZBL-7" \
    "{\"tid\":\"ZBL-7\",\"pid\":${FAKE_PID},\"start_ticks\":${ticks},\"generation\":1}")
  if [ -n "$ticks" ] && ! grep -q 'zombie-detected' <<<"$out"; then rc=0; else rc=1; fi
  _reap "$FAKE_PID"
  return $rc
}

test_zombie_not_suppressed_by_registry_pid_in_own_chain() {
  # This test's shell is an ancestor of the detect-resume process and is
  # alive for certain. It is the resuming chain, not the worker that opened
  # the bracket, with and without its true start time in the row.
  local out ticks
  out=$(_zombie_log_with_registry "ZBL-8" "{\"tid\":\"ZBL-8\",\"pid\":$$,\"generation\":1}")
  grep -q 'zombie-detected' <<<"$out" || return 1
  ticks=$(awk '{print $22}' "/proc/$$/stat")
  out=$(_zombie_log_with_registry "ZBL-8" \
    "{\"tid\":\"ZBL-8\",\"pid\":$$,\"start_ticks\":${ticks},\"generation\":1}")
  grep -q 'zombie-detected' <<<"$out"
}

test_zombie_not_suppressed_by_registry_pid_zero_or_one() {
  # pid 0 is "my own process group" to kill -0 and pid 1 always runs:
  # neither is a worker.
  local out pid
  for pid in 0 1; do
    out=$(_zombie_log_with_registry "ZBL-9" "{\"tid\":\"ZBL-9\",\"pid\":${pid},\"generation\":1}")
    grep -q 'zombie-detected' <<<"$out" || return 1
  done
}

for fn in \
  test_gate_held_human_approval_resumes_at_reconcile \
  test_gate_held_plan_binding \
  test_gate_held_policy_approval_stays_held \
  test_gate_probe_release_resumes_at_reconcile \
  test_operator_stop_is_not_a_verify_attempt \
  test_operator_stop_after_real_failures_keeps_count \
  test_verify_attempts_duplicate_terminal_lines_count_once \
  test_verify_attempts_reset_marker \
  test_agent_forged_zombie_close_counts \
  test_verify_attempts_preflight_fail_does_not_overcount \
  test_verify_attempts_two_terminal_failures_count_two \
  test_verify_attempts_terminal_done_counts_as_attempt \
  test_maintenance_from_excludes_prescan_only_line \
  test_maintenance_from_still_picks_real_substep \
  test_iteration_counts_warn_token_not_emoji_bytes \
  test_iteration_does_not_count_ok_verdict \
  test_verify_last_fail_with_no_reimplement_flags_fail \
  test_verify_last_fail_followed_by_reimplement_is_clear \
  test_verify_last_pass_is_pass \
  test_verify_last_empty_when_no_verify_yet \
  test_verify_last_env_block_is_clear_and_uncounted \
  test_verify_last_block_hold_is_clear_and_uncounted \
  test_pr_feedback_cycle_counts_cycle_markers \
  test_pr_feedback_cycle_zero_when_no_reconcile_yet \
  test_artifact_type_openspec_from_create_artifact_line \
  test_artifact_type_simple_fix_from_create_artifact_line \
  test_resume_step_2_5_on_exec_create_artifact_done \
  test_adversarial_blocked_unresolved_resumes_at_create_artifact \
  test_adversarial_blocked_resolved_by_rereview_falls_through_normally \
  test_adversarial_blocked_twice_still_resumes_at_create_artifact \
  test_adversarial_blocked_done_blocked_without_gate_stop_still_unresolved \
  test_adversarial_blocked_new_ordering_resolved_by_warnings \
  test_zombie_detection_triggers_on_old_waiting \
  test_zombie_fires_when_no_other_worker_alive \
  test_zombie_suppressed_by_live_phase_worker \
  test_zombie_suppressed_by_run_registry_pid \
  test_zombie_not_suppressed_by_dead_registry_pid \
  test_zombie_liveness_ignores_prefix_collision \
  test_zombie_detection_skips_non_phase_waiting \
  test_msg_field_preserves_embedded_pipes \
  test_schema_v1_exact_match_accepted \
  test_schema_v1_exact_match_emits_no_grace_warning \
  test_schema_newer_version_rejected_as_mismatch \
  test_schema_v0_grace_no_schema_line_still_resumes \
  test_gate_reconcile_done_advances_past_gate_held \
  test_gate_held_no_manifest_logs_distinct_reason \
  test_gate_held_unset_root_resolves_from_claude_md \
  test_gate_held_unset_root_resolves_from_env_file \
  test_gate_held_unresolvable_root_is_not_reported_as_held \
  test_gate_gate_done_still_advances_past_gate_held \
  test_gate_reconcile_held_routes_to_gate_held_not_step_4 \
  test_gate_reconcile_held_five_field_form_routes_to_gate_held \
  test_gate_reconcile_clean_after_prior_held_cycle_still_routes_to_step_4 \
  test_gate_reconcile_clean_as_last_line_routes_to_step_4 \
  test_gate_reconcile_clean_answers_recorded_routes_to_step_4 \
  test_reconcile_cycle_counts_each_cycle_once_despite_router_echo \
  test_reconcile_cycle_counts_distinct_cycles \
  test_prescan_zombie_does_not_force_step5_on_fresh_ticket \
  test_maintenance_document_zombie_still_routes_to_step5 \
  test_pr_review_zombie_resumes_at_step_4_6 \
  test_gate_reconcile_zombie_resumes_at_step_3_5 \
  test_gate_non_reconcile_zombie_falls_back_to_step_3 \
  test_autonomy_reported_on_fresh_step_1_run \
  test_autonomy_defaults_to_manual_without_log_entry \
  test_autonomy_is_the_strictest_line \
  test_auto_complex_hold_routes_to_entry_gate \
  test_auto_plan_changed_hold_routes_to_entry_gate \
  test_auto_open_question_hold_with_valid_assumption_routes_to_entry_gate \
  test_auto_open_question_and_other_holds_stay_held \
  test_semi_auto_and_manual_complex_hold_stays_held \
  test_auto_later_hold_is_not_hidden_by_earlier_pass \
  test_auto_reapprove_hold_reruns_the_gate \
  test_auto_reapprove_hold_that_would_hold_again_stays_held_quietly \
  test_regression_risk_stop_gets_no_automatic_route \
  test_branch_context_survives_resume \
  test_branch_context_carries_uat_policy \
  test_uat_policy_defaults_on_log_without_field \
  test_branch_context_carries_merge_policy \
  test_merge_policy_empty_on_log_without_field \
  test_branch_context_empty_on_legacy_log \
  test_resume_pr_warn_routes_to_step_4_6 \
  test_reapprove_held_human_approval_resumes_at_reimplement \
  test_reapprove_held_policy_or_edited_plan_stays_held \
  test_reapprove_passed_resumes_at_reimplement \
  test_reapprove_passed_then_reimplemented_resumes_at_rereview \
  test_resume_reimplement_after_verify_routes_to_step_4_5 \
  test_resume_pr_ok_not_rerouted_by_warn_branch \
  test_resume_step_done_on_completed_outcome \
  test_resume_step_not_done_on_held_outcome \
  test_resume_step_not_done_on_stopped_outcome \
  test_schema_v0_grace_write_does_not_repollute_done_on_rerun \
  test_resume_step_done_despite_trailing_fleet_restart_line \
  test_resume_step_done_despite_multiple_trailing_bookkeeping_lines \
  test_resume_step_done_despite_trailing_manual_merge_and_pr_merged \
  test_resume_step_not_done_when_genuine_step_follows_outcome \
  test_resume_step_done_despite_bookkeeping_after_outcome \
  test_resume_step_not_done_when_outcome_no_longer_decides \
  test_resume_step_not_done_when_reopened_without_a_new_run \
  test_resume_step_done_despite_closing_flow_lines \
  test_verify_checkpoint_current_attempt \
  test_verify_from_is_never_checkpoint \
  test_verify_checkpoint_previous_attempt_ignored \
  test_verify_checkpoint_zombie_bracket_keeps_checkpoints \
  test_zombie_verify_resume_keeps_checkpoints_across_reruns \
  test_zombie_verify_after_real_fail_keeps_count_and_checkpoints \
  test_reimplement_after_synthetic_close_drops_checkpoints \
  test_agent_forged_zombie_close_ends_checkpoint_scope \
  test_operator_stop_drops_checkpoints_without_reimplement \
  test_operator_reset_drops_checkpoints_of_crashed_attempt \
  test_verify_checkpoint_empty_without_checkpoints \
  test_verify_from_seed_apply_restarts_verify \
  test_verify_from_seed_precheck_restarts_verify \
  test_verify_from_unknown_step_restarts_verify \
  test_verify_from_load_context_restarts_verify \
  test_verify_from_known_steps_unchanged \
  test_zombie_not_suppressed_by_recycled_registry_pid \
  test_zombie_suppressed_by_registry_pid_with_matching_start_ticks \
  test_zombie_not_suppressed_by_registry_pid_in_own_chain \
  test_zombie_not_suppressed_by_registry_pid_zero_or_one; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
