#!/usr/bin/env bash
# test-fleet-dashboard-log-unreadable.sh — the dashboard's "Log unreadable"
# line (fleet_log_unreadable_line, fleet-dashboard.sh), which shows an
# operator the tickets a live fleetd holds with LOG_UNREADABLE
# (control-trust-audit, slice S6; fleetd/log_hold.py writes the file).
#
# Covers: no file, an empty list and a dead fleetd print nothing; a live
# fleetd's holds are one line with ticket and reason; values that are not
# an id or a reason code are never printed; more than five tickets are
# counted, not listed; the dashboard and the report carry the line and are
# unchanged without the file.
#
# Run: bash fleet-controller/lib/tests/test-fleet-dashboard-log-unreadable.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0
pass() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "FAIL: $1: $2"
  FAIL=$((FAIL + 1))
}
expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME" "$TMP/ws"
unset FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR

# shellcheck source=/dev/null
source "$LIB_DIR/fleet-dashboard.sh" 2>/dev/null

F="$TMP/ws/fleetd-log-unreadable.json"
line() { fleet_log_unreadable_line "$TMP/ws"; }

# The state file counts only with the pid of fleetd's own pidfile: this
# shell stands in for fleetd.
export FLEETD_PIDFILE="$TMP/fleetd.pid"
unset TICKET_TMP_DIR
printf '%s\n0.0.0\n' "$$" >"$FLEETD_PIDFILE"

expect "no file: nothing" "" "$(line)"

printf '{"pid": %s, "held": [], "noticed": {}}\n' "$$" >"$F"
expect "an empty list: nothing" "" "$(line)"

printf '{"pid": %s, "held": [{"tid": "TST-1", "code": "LOG_UNREADABLE", "reason": "link", "file": "TST-1-pipeline.log", "since": 1}, {"tid": "TST-2", "reason": "oversize"}]}\n' "$$" >"$F"
out=$(line)
case "$out" in
"2 ticket(s) with a log file that is not read (LOG_UNREADABLE): TST-1 "*"(link), TST-2 "*"(oversize)."*"FLEET_LOG_READ_LIMIT_MB"*) pass "two holds: one line with ticket and reason" ;;
*) fail "two holds: one line with ticket and reason" "$out" ;;
esac
expect "one line" "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')"

printf '{"pid": 999999999, "held": [{"tid": "TST-1", "reason": "link"}]}\n' >"$F"
expect "a fleetd that no longer runs: nothing" "" "$(line)"

printf '{"pid": %s, "held": [{"tid": "TST-1; rm -rf /", "reason": "link"}, {"tid": "TST-2", "reason": "<b>x</b>"}, {"tid": "TST-3", "reason": "not-regular"}]}\n' "$$" >"$F"
out=$(line)
case "$out" in
"1 ticket(s) with"*"TST-3 "*"(not-regular)."*) pass "a value that is no id or reason code is left out" ;;
*) fail "a value that is no id or reason code is left out" "$out" ;;
esac
case "$out" in
*"rm -rf"* | *"<b>"*) fail "no foreign text is printed" "$out" ;;
*) pass "no foreign text is printed" ;;
esac

{
  printf '{"pid": %s, "held": [' "$$"
  for i in 1 2 3 4 5 6 7; do
    printf '%s{"tid": "TST-%s", "reason": "link"}' "$([ "$i" -gt 1 ] && echo ,)" "$i"
  done
  printf ']}\n'
} >"$F"
out=$(line)
case "$out" in
"7 ticket(s) with"*"TST-5 "*"(link) and 2 more."*) pass "more than five: counted, not listed" ;;
*) fail "more than five: counted, not listed" "$out" ;;
esac

# replay-failed: the log can be read again, what the hold put off failed.
printf '{"pid": %s, "held": [], "replay_failed": ["TST-8", "TST-9; rm -rf /", 7]}\n' "$$" >"$F"
out=$(line)
expect "replay-failed alone: its own sentence, ids of a fixed shape only" "2 ticket(s) whose log can be read again, but what the hold put off failed (replay-failed): TST-8, 7. fleetd tries again every 10 minutes; a fleetd restart reconciles them." "$out"
printf '{"pid": %s, "held": [{"tid": "TST-1", "reason": "link"}], "replay_failed": ["TST-8"]}\n' "$$" >"$F"
out=$(line)
case "$out" in
"1 ticket(s) with a log file that is not read"*"Put a regular file back at that name. 1 ticket(s) whose log can be read again"*"(replay-failed): TST-8. "*) pass "a hold and a replay-failed ticket: both, one line" ;;
*) fail "a hold and a replay-failed ticket: both, one line" "$out" ;;
esac
expect "still one line" "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
printf '{"pid": 999999999, "held": [], "replay_failed": ["TST-8"]}\n' >"$F"
expect "replay-failed of a fleetd that no longer runs: nothing" "" "$(line)"
printf '{"pid": %s, "held": [], "replay_failed": "TST-8"}\n' "$$" >"$F"
expect "replay_failed that is no list: nothing" "" "$(line)"

printf 'not json\n' >"$F"
expect "an unreadable file: nothing, exit 0" "0|" "$(
  rc=0
  o=$(line) || rc=$?
  echo "$rc|$o"
)"

# The pid must be fleetd's own (its pidfile), not any live pid.
HELD='"held": [{"tid": "TST-1", "reason": "link"}]'
sleep 60 &
OTHER=$!
printf '{"pid": %s, %s}\n' "$OTHER" "$HELD" >"$F"
expect "another live pid than the pidfile's: nothing" "" "$(line)"
printf '{"pid": %s, %s}\n' "$$" "$HELD" >"$F"
printf '%s\n' "$OTHER" >"$FLEETD_PIDFILE"
expect "the pidfile names another process: nothing" "" "$(line)"
kill "$OTHER" 2>/dev/null || true
rm -f "$FLEETD_PIDFILE"
expect "no pidfile: nothing" "" "$(FLEETD_PIDFILE="" TICKET_TMP_DIR="$TMP/none" line)"
printf '%s\n' "$$" >"$TMP/real.pid"
ln -s "$TMP/real.pid" "$FLEETD_PIDFILE"
expect "a pidfile that is a link: nothing" "" "$(line)"
rm -f "$FLEETD_PIDFILE"
mkdir -p "$TMP/scratch"
printf '%s\n' "$$" >"$TMP/scratch/fleetd.pid"
case "$(FLEETD_PIDFILE="" TICKET_TMP_DIR="$TMP/scratch" line)" in
"1 ticket(s) with"*) pass "the pidfile in the scratch directory is found" ;;
*) fail "the pidfile in the scratch directory is found" "" ;;
esac
case "$(FLEETD_PIDFILE="" TICKET_TMP_DIR="$TMP/none" FLEET_CONTROL_STATE_DIR="$TMP/scratch" line)" in
"1 ticket(s) with"*) pass "the pidfile in the control directory is found" ;;
*) fail "the pidfile in the control directory is found" "" ;;
esac
printf '%s\n0.0.0\n' "$$" >"$FLEETD_PIDFILE"

# The state file itself: a link, a FIFO and a file over 256 KiB are not read.
mv "$F" "$TMP/real-state.json"
ln -s "$TMP/real-state.json" "$F"
expect "a state file that is a link: nothing" "" "$(line)"
rm -f "$F"
mkfifo "$F"
expect "a state file that is a FIFO: nothing, no wait" "" "$(timeout 10 bash -c 'source "$1" 2>/dev/null; fleet_log_unreadable_line "$2"' _ "$LIB_DIR/fleet-dashboard.sh" "$TMP/ws")"
rm -f "$F"
{
  printf '{"pid": %s, %s, "pad": "' "$$" "$HELD"
  head -c 300000 /dev/zero | tr '\0' 'x'
  printf '"}\n'
} >"$F"
expect "a state file over 256 KiB: nothing" "" "$(line)"
# A ticket id of 65 characters is not one.
LONG=$(head -c 65 /dev/zero | tr '\0' 'A')
printf '{"pid": %s, "held": [{"tid": "%s", "reason": "link"}, {"tid": "TST-1", "reason": "link"}]}\n' "$$" "$LONG" >"$F"
case "$(line)" in
"1 ticket(s) with"*"TST-1 (link)"*) pass "a ticket id over 64 characters is left out" ;;
*) fail "a ticket id over 64 characters is left out" "$(line)" ;;
esac

DATA='{"pipelines": [], "summary": {"total": 0}, "attention": []}'
printf '{"pid": %s, "held": [{"tid": "TST-1", "reason": "link"}]}\n' "$$" >"$F"
dash=$(fleet_render_dashboard_from_data "$DATA" "$TMP/ws" 2>/dev/null || true)
if grep -q '^Log unreadable: 1 ticket(s) with' <<<"$dash"; then
  pass "the dashboard carries the line"
else
  fail "the dashboard carries the line" "$(head -6 <<<"$dash")"
fi
rm -f "$F"
dash2=$(fleet_render_dashboard_from_data "$DATA" "$TMP/ws" 2>/dev/null || true)
if grep -q 'Log unreadable' <<<"$dash2"; then
  fail "no file: the dashboard has no such line" "$(head -6 <<<"$dash2")"
else
  pass "no file: the dashboard has no such line"
fi
expect "the line is the only difference" "$(grep -v '^Time:' <<<"$dash2")" \
  "$(grep -v '^Time:\|^Log unreadable:' <<<"$dash")"

# The rows the bash scan refused (fleet_detect_all's log_unreadable), with no
# fleetd file at all, and the file's base name.
SCAN='{"pipelines":[],"fleet_wide":[],"summary":{"total":0,"healthy":0,"warn":0,"kill":0,"restart":0},"attention":[],"log_unreadable":[{"tid":"TST-8","reason":"symlink","file":"TST-8-pipeline.log"},{"tid":"TST-9","reason":"not-regular","file":"../x"}]}'
out=$(fleet_log_unreadable_line "$TMP/ws" "$SCAN")
case "$out" in
"2 ticket(s) with"*"TST-8 TST-8-pipeline.log (symlink), TST-9 (not-regular)."*"Put a regular file back"*) pass "scan rows: base name shown, a name that is no base name left out" ;;
*) fail "scan rows: base name shown, a name that is no base name left out" "$out" ;;
esac
case "$out" in
*FLEET_LOG_READ_LIMIT_MB*) fail "no oversize row: the limit setting is not named" "$out" ;;
*) pass "no oversize row: the limit setting is not named" ;;
esac
dash3=$(fleet_render_dashboard_from_data "$SCAN" "$TMP/ws" 2>/dev/null || true)
if grep -q '^Log unreadable: 2 ticket(s) with' <<<"$dash3"; then
  pass "the dashboard prints the scan's rows"
else
  fail "the dashboard prints the scan's rows" "$(head -6 <<<"$dash3")"
fi

echo ""
echo "fleet-dashboard-log-unreadable: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
