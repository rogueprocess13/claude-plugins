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

expect "no file: nothing" "" "$(line)"

printf '{"pid": %s, "held": [], "noticed": {}}\n' "$$" >"$F"
expect "an empty list: nothing" "" "$(line)"

printf '{"pid": %s, "held": [{"tid": "TST-1", "code": "LOG_UNREADABLE", "reason": "link", "file": "TST-1-pipeline.log", "since": 1}, {"tid": "TST-2", "reason": "oversize"}]}\n' "$$" >"$F"
out=$(line)
case "$out" in
"2 ticket(s) held, fleetd cannot read a log file (LOG_UNREADABLE): TST-1 (link), TST-2 (oversize)."*) pass "two holds: one line with ticket and reason" ;;
*) fail "two holds: one line with ticket and reason" "$out" ;;
esac
expect "one line" "1" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')"

printf '{"pid": 999999999, "held": [{"tid": "TST-1", "reason": "link"}]}\n' >"$F"
expect "a fleetd that no longer runs: nothing" "" "$(line)"

printf '{"pid": %s, "held": [{"tid": "TST-1; rm -rf /", "reason": "link"}, {"tid": "TST-2", "reason": "<b>x</b>"}, {"tid": "TST-3", "reason": "not-regular"}]}\n' "$$" >"$F"
out=$(line)
case "$out" in
"1 ticket(s) held"*"TST-3 (not-regular)."*) pass "a value that is no id or reason code is left out" ;;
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
"7 ticket(s) held"*"TST-5 (link) and 2 more."*) pass "more than five: counted, not listed" ;;
*) fail "more than five: counted, not listed" "$out" ;;
esac

printf 'not json\n' >"$F"
expect "an unreadable file: nothing, exit 0" "0|" "$(
  rc=0
  o=$(line) || rc=$?
  echo "$rc|$o"
)"

DATA='{"pipelines": [], "summary": {"total": 0}, "attention": []}'
printf '{"pid": %s, "held": [{"tid": "TST-1", "reason": "link"}]}\n' "$$" >"$F"
dash=$(fleet_render_dashboard_from_data "$DATA" "$TMP/ws" 2>/dev/null || true)
if grep -q '^Log unreadable: 1 ticket(s) held' <<<"$dash"; then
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

echo ""
echo "fleet-dashboard-log-unreadable: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
