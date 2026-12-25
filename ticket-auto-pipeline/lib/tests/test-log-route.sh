#!/usr/bin/env bash
# test-log-route.sh — a ticket's pipeline-log lines land in its own log only
# (GitHub #904, lib/log-route.sh).
#
# Covers:
#   1. log_route_for_ticket: a foreign <OTHER>-pipeline.log is swapped for the
#      ticket's own log when that log exists, with one META|log-misroute line.
#   2. Left alone: own log, own log not there yet, non-ticket names, bad ids.
#   3. plog.sh with TICKET_ID set never writes into another ticket's log.
#   4. spawn_agent_post's terminal line goes to TICKET_ID's own log.
#   5. flow.sh's lines go to its ticket's own log.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-log-route.sh

set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${TEST_DIR}/.." && pwd)"
PLUGIN_DIR="$(cd "${LIB_DIR}/.." && pwd)"
export CLAUDE_SKILLS_LIB="$LIB_DIR"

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

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export TICKET_TMP_DIR="$TMP/scratch"
unset CLAUDE_CODE_SESSION_ID REPOS_ROOT FLEET_GENERATION FLEET_WORKER_PID

# shellcheck source=../log-route.sh
source "$LIB_DIR/log-route.sh"

_fresh() {
  rm -rf "$TMP/logs"
  mkdir -p "$TMP/logs"
  echo "2026-01-01T00:00:00Z|META|schema|info|1" >"$TMP/logs/AAA-1-pipeline.log"
  echo "2026-01-01T00:00:00Z|META|schema|info|1" >"$TMP/logs/BBB-2-pipeline.log"
}

echo "1. log_route_for_ticket redirects a foreign log"
_fresh
out=$(log_route_for_ticket AAA-1 "$TMP/logs/BBB-2-pipeline.log" 2>/dev/null)
if [ "$out" = "$TMP/logs/AAA-1-pipeline.log" ] &&
  [ "$(grep -c '|META|log-misroute|warn|line for AAA-1 addressed to BBB-2-pipeline.log' "$TMP/logs/AAA-1-pipeline.log")" = 1 ] &&
  [ "$(wc -l <"$TMP/logs/BBB-2-pipeline.log")" -eq 1 ]; then
  pass "foreign log swapped for own, one misroute line, foreign log untouched"
else
  fail "redirect" "out=$out"
fi

echo "2. left alone when it cannot be judged"
_fresh
ok=true
[ "$(log_route_for_ticket AAA-1 "$TMP/logs/AAA-1-pipeline.log")" = "$TMP/logs/AAA-1-pipeline.log" ] || ok=false
[ "$(log_route_for_ticket CCC-3 "$TMP/logs/BBB-2-pipeline.log" 2>/dev/null)" = "$TMP/logs/BBB-2-pipeline.log" ] || ok=false
[ "$(log_route_for_ticket AAA-1 "$TMP/logs/notes.log")" = "$TMP/logs/notes.log" ] || ok=false
[ "$(log_route_for_ticket '{TICKET_ID}' "$TMP/logs/BBB-2-pipeline.log")" = "$TMP/logs/BBB-2-pipeline.log" ] || ok=false
[ "$(log_route_for_ticket AAA-1 "")" = "" ] || ok=false
! grep -q log-misroute "$TMP/logs/AAA-1-pipeline.log" "$TMP/logs/BBB-2-pipeline.log" || ok=false
if $ok; then pass "own log, missing own log, non-ticket name, placeholder id, empty path"; else fail "no-op cases" "see above"; fi

echo "3. plog.sh with a foreign log"
_fresh
TICKET_ID=AAA-1 bash "$LIB_DIR/plog.sh" --log-file "$TMP/logs/BBB-2-pipeline.log" MAINTENANCE maintenance done "ok" 2>/dev/null
if ! grep -q '|MAINTENANCE|maintenance|done|' "$TMP/logs/BBB-2-pipeline.log" &&
  grep -q '|MAINTENANCE|maintenance|done|ok' "$TMP/logs/AAA-1-pipeline.log"; then
  pass "AAA-1's MAINTENANCE line lands in AAA-1's log, not BBB-2's"
else
  fail "plog.sh" "$(cat "$TMP/logs/BBB-2-pipeline.log")"
fi

echo "4. spawn_agent_post with a foreign LOG_FILE"
_fresh
(
  cd "$TMP"
  # shellcheck source=../spawn-helper.sh
  source "$LIB_DIR/spawn-helper.sh" >/dev/null 2>&1
  spawn_agent_post TICKET_ID=AAA-1 PHASE=MAINTENANCE STEP=maintenance RESULT=done \
    MSG="wiki ok" LOG_FILE="$TMP/logs/BBB-2-pipeline.log" >/dev/null 2>&1 || true
)
if ! grep -q '|MAINTENANCE|maintenance|' "$TMP/logs/BBB-2-pipeline.log" &&
  grep -q '|MAINTENANCE|maintenance|done|' "$TMP/logs/AAA-1-pipeline.log"; then
  pass "terminal line in AAA-1's log; BBB-2's log has none (no false STEP_6 for BBB-2)"
else
  fail "spawn_agent_post" "BBB-2: $(cat "$TMP/logs/BBB-2-pipeline.log") / AAA-1: $(cat "$TMP/logs/AAA-1-pipeline.log")"
fi

echo "5. flow.sh with a foreign LOG_FILE"
_fresh
mkdir -p "$TMP/repos/.ticket-auto/initiatives/_index" "$TMP/repos/.ticket-auto/initiatives/INIT-1/tickets/AAA-1/planner"
echo INIT-1 >"$TMP/repos/.ticket-auto/initiatives/_index/AAA-1.initiative"
echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"stage":"Todo"}' \
  >"$TMP/repos/.ticket-auto/initiatives/INIT-1/tickets/AAA-1/planner/manifest.json"
(cd "$TMP" && FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none REPOS_ROOT="$TMP/repos" \
  LOG_FILE="$TMP/logs/BBB-2-pipeline.log" TICKET_FLOW_LOCK_DIR="$TMP/logs" \
  FLEET_PIPELINE_LOG_DIR="$TMP/logs" bash "$PLUGIN_DIR/skills/ticket-flow/flow.sh" AAA-1 needs-info >/dev/null 2>&1) || true
if [ "$(wc -l <"$TMP/logs/BBB-2-pipeline.log")" -eq 1 ] &&
  grep -q '|META|trigger-def|info|needs-info' "$TMP/logs/AAA-1-pipeline.log"; then
  pass "flow.sh's lines for AAA-1 go to AAA-1's log"
else
  fail "flow.sh" "BBB-2: $(cat "$TMP/logs/BBB-2-pipeline.log")"
fi

echo "6. flow-run.sh's own failure line with a foreign LOG_FILE"
_fresh
(cd "$TMP" && FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none REPOS_ROOT="$TMP/repos" \
  LOG_FILE="$TMP/logs/BBB-2-pipeline.log" TICKET_FLOW_LOCK_DIR="$TMP/logs" \
  FLEET_PIPELINE_LOG_DIR="$TMP/logs" FLOW_RUN_FLOW_SH="$PLUGIN_DIR/skills/ticket-flow/flow.sh" \
  bash "$LIB_DIR/flow-run.sh" AAA-1 no-such-trigger >/dev/null 2>&1) || true
if [ "$(wc -l <"$TMP/logs/BBB-2-pipeline.log")" -eq 1 ] &&
  grep -q '|META|flow-error|fail|exit 3: no-such-trigger' "$TMP/logs/AAA-1-pipeline.log" &&
  [ "$(grep -c '|META|log-misroute|warn|' "$TMP/logs/AAA-1-pipeline.log")" = 1 ]; then
  pass "flow-run.sh's flow-error line for AAA-1 goes to AAA-1's log, one misroute line"
else
  fail "flow-run.sh" "BBB-2: $(cat "$TMP/logs/BBB-2-pipeline.log") / AAA-1: $(cat "$TMP/logs/AAA-1-pipeline.log")"
fi
_fresh
(cd "$TMP" && FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none REPOS_ROOT="$TMP/repos" \
  TICKET_FLOW_LOCK_DIR="$TMP/logs" FLEET_PIPELINE_LOG_DIR="$TMP/logs" \
  FLOW_RUN_FLOW_SH="$PLUGIN_DIR/skills/ticket-flow/flow.sh" \
  bash "$LIB_DIR/flow-run.sh" --log-file "$TMP/logs/BBB-2-pipeline.log" AAA-1 no-such-trigger --dry-run >/dev/null 2>&1) || true
if [ "$(wc -l <"$TMP/logs/BBB-2-pipeline.log")" -eq 1 ] &&
  grep -q '|META|flow-error|fail|exit 3: no-such-trigger' "$TMP/logs/AAA-1-pipeline.log"; then
  pass "the same in a dry run"
else
  fail "flow-run.sh dry run" "BBB-2: $(cat "$TMP/logs/BBB-2-pipeline.log") / AAA-1: $(cat "$TMP/logs/AAA-1-pipeline.log")"
fi

echo ""
echo "log-route: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
