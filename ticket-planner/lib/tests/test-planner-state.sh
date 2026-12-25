#!/usr/bin/env bash
# test-planner-state.sh — Tests for planner-state.sh position derivation and state log.
#
# Run: bash ticket-planner/lib/tests/test-planner-state.sh
#
# Test 13 deliberately redefines planner_phase_sequence (sourced from
# planner-state.sh) to prove derived count/position follow a sequence change.
# Static analysis below flags every earlier call as "used before its later
# local definition" (SC2218), which is backwards for a function resolved
# dynamically at call time, not lexically.
# shellcheck disable=SC2218

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."
PLUGIN_ROOT="${SCRIPT_DIR}/../.."

# Source the state library
source "${LIB_DIR}/planner-state.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

# Override REPOS_ROOT for testing
REPOS_ROOT="$TMPDIR"

PASS=0
FAIL=0

pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}

echo "=== planner-state.sh tests ==="

# ── Test 1: position derivation from empty log ──────────────────────────────────

echo "--- Test 1: position derivation from empty log ---"

pos=$(planner_position_derive "INIT-NEW")
if [ "$pos" = "Appraisal" ]; then
  pass "empty log returns Appraisal (first phase)"
else
  fail "empty log returns Appraisal" "got '$pos'"
fi

# ── Test 2: position derivation after one completed phase ───────────────────────

echo "--- Test 2: position after one completed phase ---"

planner_state_init "INIT-1" "test idea"
planner_state_write "INIT-1" "Appraisal" "appraise" "done" "scope established"

pos=$(planner_position_derive "INIT-1")
if [ "$pos" = "Discovery" ]; then
  pass "after Appraisal done, next is Discovery"
else
  fail "after Appraisal done, next is Discovery" "got '$pos'"
fi

# ── Test 3: position derivation after multiple completed phases ─────────────────

echo "--- Test 3: position after multiple phases ---"

planner_state_write "INIT-1" "Discovery" "discover" "done" "context gathered"
planner_state_write "INIT-1" "Architecture" "architect" "done" "approach chosen"

pos=$(planner_position_derive "INIT-1")
if [ "$pos" = "Specify" ]; then
  pass "after Architecture done, next is Specify"
else
  fail "after Architecture done, next is Specify" "got '$pos'"
fi

# ── Test 4: resume at crashed phase (start but no done/fail) ────────────────────

echo "--- Test 4: resume at crashed phase ---"

planner_state_write "INIT-1" "Specify" "synthesize" "start" "spawning Specify agent"
# No done/fail for Specify — simulates crash

pos=$(planner_position_derive "INIT-1")
if [ "$pos" = "Specify" ]; then
  pass "crashed Specify phase resumes at Specify"
else
  fail "crashed Specify phase resumes at Specify" "got '$pos'"
fi

# ── Test 5: terminal phase returns empty ────────────────────────────────────────

echo "--- Test 5: terminal phase returns empty ---"

planner_state_init "INIT-DONE" "completed idea"
ALL_PHASES=()
planner_phase_sequence ALL_PHASES
for phase in "${ALL_PHASES[@]}"; do
  planner_state_write "INIT-DONE" "$phase" "$(echo "$phase" | tr '[:upper:]' '[:lower:]')" "done" "$phase complete"
done

pos=$(planner_position_derive "INIT-DONE")
if [ -z "$pos" ]; then
  pass "all phases complete returns empty (finished)"
else
  fail "all phases complete returns empty" "got '$pos'"
fi

# ── Test 6: phase_is_done detection ─────────────────────────────────────────────

echo "--- Test 6: phase_is_done ---"

if planner_phase_is_done "INIT-1" "Appraisal"; then
  pass "Appraisal is done in INIT-1"
else
  fail "Appraisal is done in INIT-1" "phase_is_done returned false"
fi

if ! planner_phase_is_done "INIT-1" "Review"; then
  pass "Review is not done in INIT-1"
else
  fail "Review is not done in INIT-1" "phase_is_done returned true"
fi

# ── Test 7: transition validation ───────────────────────────────────────────────

echo "--- Test 7: transition validation ---"

if planner_phase_validate_transition "INIT-T" "Appraisal" "Discovery"; then
  pass "Appraisal → Discovery is legal"
else
  fail "Appraisal → Discovery is legal" "validator rejected legal transition"
fi

if ! planner_phase_validate_transition "INIT-T" "Appraisal" "Architecture" 2>/dev/null; then
  pass "Appraisal → Architecture is illegal (skipping Discovery)"
else
  fail "Appraisal → Architecture is illegal" "validator accepted skipping transition"
fi

if planner_phase_validate_transition "INIT-T" "Appraisal" "Appraisal" 2>/dev/null; then
  pass "Appraisal → Appraisal is legal (resume same phase)"
else
  fail "Appraisal → Appraisal is legal" "validator rejected resume-same"
fi

# ── Test 8: partial trailing write ignored ──────────────────────────────────────

echo "--- Test 8: partial trailing write ignored ---"

planner_state_init "INIT-PARTIAL" "partial test"
planner_state_write "INIT-PARTIAL" "Appraisal" "appraise" "done" "done"
# Simulate a partial write by appending truncated data
echo "2026-07-21T00:00:00Z|Discovery|disc" >>"$REPOS_ROOT/.ticket-auto/initiatives/INIT-PARTIAL/state.log"

pos=$(planner_position_derive "INIT-PARTIAL")
if [ "$pos" = "Discovery" ]; then
  pass "partial trailing write is ignored (position still after last valid done)"
else
  fail "partial trailing write is ignored" "got '$pos'"
fi

# ── Test 9: unknown initiative reports error ────────────────────────────────────

echo "--- Test 9: unknown initiative ---"

if ! planner_resume "INIT-NONEXISTENT" 2>/dev/null; then
  pass "unknown initiative errors rather than silently created"
else
  fail "unknown initiative errors" "planner_resume with nonexistent ID succeeded"
fi

# ── Test 10: planner_initiative_dir tolerates a symlinked REPOS_ROOT ────────────

echo "--- Test 10: symlinked REPOS_ROOT ---"

REAL_ROOT="$TMPDIR/real-root"
mkdir -p "$REAL_ROOT"
SYMLINK_ROOT="$TMPDIR/symlink-root"
ln -s "$REAL_ROOT" "$SYMLINK_ROOT"

(
  REPOS_ROOT="$SYMLINK_ROOT"
  if resolved_dir=$(planner_initiative_dir "INIT-SYMLINK-1"); then
    echo "PASS: resolved_dir=$resolved_dir"
  else
    echo "FAIL"
  fi
) >"$TMPDIR/symlink-test-1.out" 2>&1

if grep -q "^PASS" "$TMPDIR/symlink-test-1.out"; then
  pass "planner_initiative_dir succeeds when REPOS_ROOT contains a symlink"
else
  fail "planner_initiative_dir succeeds when REPOS_ROOT contains a symlink" "$(cat "$TMPDIR/symlink-test-1.out")"
fi

(
  REPOS_ROOT="$SYMLINK_ROOT"
  if dir=$(planner_initiative_dir_init "INIT-SYMLINK-2") && [ -d "${dir}/artifacts" ] && [ -d "${dir}/feedback" ]; then
    echo "PASS"
  else
    echo "FAIL"
  fi
) >"$TMPDIR/symlink-test-2.out" 2>&1

if grep -q "^PASS" "$TMPDIR/symlink-test-2.out"; then
  pass "planner_initiative_dir_init creates artifacts/feedback dirs through a symlinked REPOS_ROOT"
else
  fail "planner_initiative_dir_init creates artifacts/feedback dirs through a symlinked REPOS_ROOT" "$(cat "$TMPDIR/symlink-test-2.out")"
fi

# ── Test 11: planner_initiative_dir_init propagates failure instead of mkdir'ing garbage ──

echo "--- Test 11: dir_init propagates planner_initiative_dir failure ---"

(
  REPOS_ROOT="$TMPDIR"
  if planner_initiative_dir_init "../escape-attempt" >/dev/null 2>&1; then
    echo "FAIL: dir_init succeeded on an invalid ID"
  else
    echo "PASS"
  fi
) >"$TMPDIR/escape-test.out" 2>&1

if grep -q "^PASS" "$TMPDIR/escape-test.out"; then
  pass "planner_initiative_dir_init fails (not mkdir) when planner_initiative_dir rejects the ID"
else
  fail "planner_initiative_dir_init fails when planner_initiative_dir rejects the ID" "$(cat "$TMPDIR/escape-test.out")"
fi

# ── Test 11b: duplicate-done guard allows re-runs (issue #452) ───────────────

echo "--- Test 11b: duplicate-done guard allows done after a re-run start ---"

_count_status() {
  grep -c "^[^|]*|$2|$3|$4|" "$(planner_state_log "$1")" || true
}

_seed_through_consensus() {
  local id="$1" p
  planner_state_init "$id" "rerun idea" >/dev/null
  for p in Appraisal Discovery Architecture Specify Review Consensus; do
    planner_state_write "$id" "$p" "run" "done" "ok"
  done
}

# Shape 1: done → start → done writes the second done
_seed_through_consensus "INIT-RERUN-1"
planner_state_write "INIT-RERUN-1" "Crosscheck" "check" "start" "running"
planner_state_write "INIT-RERUN-1" "Crosscheck" "check" "done" "clean"
planner_state_write "INIT-RERUN-1" "Crosscheck" "check" "start" "re-running"
planner_state_write "INIT-RERUN-1" "Crosscheck" "check" "done" "clean again" 2>/dev/null
n=$(_count_status "INIT-RERUN-1" Crosscheck check done)
if [ "$n" = "2" ]; then
  pass "done → start → done writes the second done"
else
  fail "done → start → done writes the second done" "got $n done entries, expected 2"
fi
pos=$(planner_position_derive "INIT-RERUN-1")
if [ "$pos" = "EpicGen" ]; then
  pass "position advances to EpicGen after a clean Crosscheck re-run"
else
  fail "position advances to EpicGen after a clean Crosscheck re-run" "got '$pos'"
fi

# Shape 2: done → start → fail → start → done writes the final done. An
# operator amend to the post-Consensus artifacts in between makes Consensus the
# latest completed phase, so a suppressed done leaves the trailing Crosscheck
# start as the resume point — the live loop from the issue.
_seed_through_consensus "INIT-RERUN-2"
planner_state_write "INIT-RERUN-2" "Crosscheck" "check" "start" "running"
planner_state_write "INIT-RERUN-2" "Crosscheck" "check" "done" "clean"
planner_state_write "INIT-RERUN-2" "Consensus" "amend" "start" "operator amend"
planner_state_write "INIT-RERUN-2" "Consensus" "amend" "done" "amended"
planner_state_write "INIT-RERUN-2" "Crosscheck" "check" "start" "re-running"
planner_state_write "INIT-RERUN-2" "Crosscheck" "check" "fail" "2 blocking"
planner_state_write "INIT-RERUN-2" "Crosscheck" "check" "start" "re-running"
planner_state_write "INIT-RERUN-2" "META" "create-authorized" "done" "operator passed --create"
planner_state_write "INIT-RERUN-2" "Crosscheck" "check" "done" "clean" 2>/dev/null
last=$(grep "^[^|]*|Crosscheck|check|" "$(planner_state_log "INIT-RERUN-2")" | tail -1 | cut -d'|' -f4)
if [ "$last" = "done" ]; then
  pass "done → start → fail → start → done writes the final done"
else
  fail "done → start → fail → start → done writes the final done" "last Crosscheck/check status is '$last'"
fi
pos=$(planner_position_derive "INIT-RERUN-2")
if [ "$pos" = "EpicGen" ]; then
  pass "position advances to EpicGen after fail → clean re-run"
else
  fail "position advances to EpicGen after fail → clean re-run" "got '$pos'"
fi

# Shape 3: done → done with no intervening start is still suppressed
_seed_through_consensus "INIT-RERUN-3"
planner_state_write "INIT-RERUN-3" "Crosscheck" "check" "start" "running"
planner_state_write "INIT-RERUN-3" "Crosscheck" "check" "done" "clean"
# A suppressed duplicate returns 3, not 0, so the writer knows the log kept the
# earlier line (seam-bash-derives, rehearsal F70). This suite runs under
# set -e, so the rc is captured, not left to abort the script.
dup_rc=0
err=$(planner_state_write "INIT-RERUN-3" "Crosscheck" "check" "done" "dup" 2>&1 >/dev/null) || dup_rc=$?
n=$(_count_status "INIT-RERUN-3" Crosscheck check done)
if [ "$n" = "1" ] && [ "$dup_rc" = "3" ] && [[ "$err" == *"duplicate done for Crosscheck/check not written (rc 3)"* ]]; then
  pass "done → done without an intervening start is still suppressed, rc 3"
else
  fail "done → done without an intervening start is still suppressed, rc 3" "got $n done entries, rc ${dup_rc}, stderr '$err'"
fi

# ── Test 11c: Epic Gen's project sub-step is not the end of the phase ─────────

echo "--- Test 11c: EpicGen project done/skip does not complete EpicGen ---"

# Epic Gen's project gate writes `EpicGen|project|done` (a project was
# resolved) or `EpicGen|project|skip` (none set) before it creates the epic.
# A create that then fails, or a run that dies after `create|start`, has not
# finished Epic Gen: the position stays EpicGen so the epic is created on resume.
_epicgen_case() {
  local id="$1" project_status="$2" tail_status="$3" label="$4" pos
  _seed_through_consensus "$id"
  planner_state_write "$id" "Crosscheck" "check" "done" "clean"
  planner_state_write "$id" "EpicGen" "project" "$project_status" "project gate"
  planner_state_write "$id" "EpicGen" "create" "start" "Creating Linear epic for initiative"
  if [ "$tail_status" = "fail" ]; then
    planner_state_write "$id" "EpicGen" "create" "fail" "Linear issueCreate failed"
  fi
  pos=$(planner_position_derive "$id")
  if [ "$pos" = "EpicGen" ]; then
    pass "$label"
  else
    fail "$label" "got '$pos', expected 'EpicGen'"
  fi
}
_epicgen_case "INIT-EPIC-1" done fail "project done, create fail resumes at EpicGen"
_epicgen_case "INIT-EPIC-2" skip fail "project skip, create fail resumes at EpicGen"
_epicgen_case "INIT-EPIC-3" done start "project done, create start resumes at EpicGen"
_epicgen_case "INIT-EPIC-4" skip start "project skip, create start resumes at EpicGen"

# The project line alone (run died right after the gate) is not a finished phase.
_seed_through_consensus "INIT-EPIC-5"
planner_state_write "INIT-EPIC-5" "Crosscheck" "check" "done" "clean"
planner_state_write "INIT-EPIC-5" "EpicGen" "project" "skip" "no project set"
pos=$(planner_position_derive "INIT-EPIC-5")
if [ "$pos" = "EpicGen" ]; then
  pass "project skip alone resumes at EpicGen"
else
  fail "project skip alone resumes at EpicGen" "got '$pos', expected 'EpicGen'"
fi

# A created epic still completes the phase.
_seed_through_consensus "INIT-EPIC-6"
planner_state_write "INIT-EPIC-6" "Crosscheck" "check" "done" "clean"
planner_state_write "INIT-EPIC-6" "EpicGen" "project" "skip" "no project set"
planner_state_write "INIT-EPIC-6" "EpicGen" "create" "start" "Creating Linear epic for initiative"
planner_state_write "INIT-EPIC-6" "EpicGen" "create" "done" "EPIC_ID=X-1"
pos=$(planner_position_derive "INIT-EPIC-6")
if [ "$pos" = "TicketGen" ]; then
  pass "create done advances to TicketGen"
else
  fail "create done advances to TicketGen" "got '$pos', expected 'TicketGen'"
fi

# ── Test 11d: a failed Branch Directive step leaves Epic Gen unfinished ───────

echo "--- Test 11d: EpicGen branch-directive fail does not complete EpicGen ---"

# Epic Gen writes `create|done` before the Branch Directive write-back and the
# epic manifest (steps 5c/5d). When that step then fails, the phase failed.
_epicgen_directive_case() {
  local id="$1" want="$2" label="$3" pos
  shift 3
  _seed_through_consensus "$id"
  planner_state_write "$id" "Crosscheck" "check" "done" "clean"
  planner_state_write "$id" "EpicGen" "project" "skip" "no project set"
  planner_state_write "$id" "EpicGen" "create" "done" "EPIC_ID=X-1"
  while [ $# -gt 0 ]; do
    planner_state_write "$id" "$1" "$2" "$3" "test"
    shift 3
  done
  pos=$(planner_position_derive "$id")
  if [ "$pos" = "$want" ]; then
    pass "$label"
  else
    fail "$label" "got '$pos', expected '$want'"
  fi
}
_epicgen_directive_case "INIT-EPIC-7" EpicGen "create done, directive fail resumes at EpicGen" \
  EpicGen branch-directive fail
# Re-entry (a second `create|done` is a duplicate the log never takes): 5c
# writes its done line, then 5d fails again.
_epicgen_directive_case "INIT-EPIC-8" EpicGen "directive done, then fail (5d) resumes at EpicGen" \
  EpicGen branch-directive fail EpicGen branch-directive done EpicGen branch-directive fail
_epicgen_directive_case "INIT-EPIC-9" TicketGen "directive fail, then done on re-entry advances" \
  EpicGen branch-directive fail EpicGen branch-directive done
_epicgen_directive_case "INIT-EPIC-10" TicketGen "directive done advances to TicketGen" \
  EpicGen branch-directive done
# A log that already moved on keeps its position.
_epicgen_directive_case "INIT-EPIC-11" TicketGen "Ticket Gen already started stays at TicketGen" \
  EpicGen branch-directive fail TicketGen generate start
_epicgen_directive_case "INIT-EPIC-12" Refinement "Ticket Gen already done stays past it" \
  EpicGen branch-directive fail TicketGen verify done

# ── Test 12: planner_phase_count / planner_phase_position ──────────────────────

echo "--- Test 12: planner_phase_count / planner_phase_position ---"

SEQ=()
planner_phase_sequence SEQ

count=$(planner_phase_count)
if [ "$count" = "${#SEQ[@]}" ]; then
  pass "planner_phase_count matches planner_phase_sequence length"
else
  fail "planner_phase_count matches sequence length" "got '$count', expected '${#SEQ[@]}'"
fi

pos=$(planner_phase_position Appraisal)
if [ "$pos" = "1" ]; then
  pass "planner_phase_position Appraisal is 1"
else
  fail "planner_phase_position Appraisal is 1" "got '$pos'"
fi

pos=$(planner_phase_position Completed)
if [ "$pos" = "$count" ]; then
  pass "planner_phase_position Completed equals planner_phase_count"
else
  fail "planner_phase_position Completed equals planner_phase_count" "got '$pos', expected '$count'"
fi

rc=0
out=$(planner_phase_position Banana 2>/dev/null) || rc=$?
if [ "$rc" -ne 0 ] && [ -z "$out" ]; then
  pass "planner_phase_position Banana exits non-zero with empty output"
else
  fail "planner_phase_position Banana exits non-zero with empty output" "rc=$rc out='$out'"
fi

# ── Test 13: inserting a phase needs only the sequence edit ────────────────────

echo "--- Test 13: derived count/position follow a sequence change ---"

planner_phase_sequence() {
  local -n _seq="$1"
  _seq=(
    "Appraisal" "Discovery" "Architecture" "Specify" "Review" "Consensus"
    "Crosscheck" "EpicGen" "TicketGen" "Refinement" "SyntheticPhase" "Completed"
  )
}

new_count=$(planner_phase_count)
if [ "$new_count" = "$((count + 1))" ]; then
  pass "planner_phase_count grows by one after inserting a phase"
else
  fail "planner_phase_count grows by one after inserting a phase" "got '$new_count', expected '$((count + 1))'"
fi

new_pos=$(planner_phase_position Completed)
if [ "$new_pos" = "$new_count" ]; then
  pass "Completed's derived position follows the sequence change"
else
  fail "Completed's derived position follows the sequence change" "got '$new_pos', expected '$new_count'"
fi

ticketgen_pos=$(planner_phase_position TicketGen)
if [ "$ticketgen_pos" = "9" ]; then
  pass "phases before the insertion point keep their position"
else
  fail "phases before the insertion point keep their position" "got '$ticketgen_pos', expected '9'"
fi

# ── Summary ─────────────────────────────────────────────────────────────────────

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
