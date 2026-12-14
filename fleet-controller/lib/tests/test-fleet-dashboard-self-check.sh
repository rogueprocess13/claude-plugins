#!/usr/bin/env bash
# test-fleet-dashboard-self-check.sh — the dashboard's and the monitor's
# "Self-check" line (fleet_self_check_line, fleet-dashboard.sh), from the
# status file fleetd writes only when a deployment file is present
# (two-user-split P1, fleetd-self-check.json).
#
# Covers: no file prints nothing (no deployment file, as today); a passed
# check prints nothing; a failed check names its items; a dead fleetd, a
# link, an oversized file and foreign text are not shown.
#
# Run: bash fleet-controller/lib/tests/test-fleet-dashboard-self-check.sh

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

F="$TMP/ws/fleetd-self-check.json"
line() { fleet_self_check_line "$TMP/ws"; }

export FLEETD_PIDFILE="$TMP/fleetd.pid"
unset TICKET_TMP_DIR
printf '%s\n0.0.0\n' "$$" >"$FLEETD_PIDFILE"

expect "no file (no deployment file): nothing" "" "$(line)"

printf '{"pid": %s, "result": "pass", "failed": []}\n' "$$" >"$F"
expect "passed: nothing" "" "$(line)"

printf '{"pid": %s, "result": "fail", "failed": ["phase-dispatch", "worker-env"]}\n' "$$" >"$F"
out=$(line)
case "$out" in
"FAIL (phase-dispatch, worker-env): fleetd dispatches nothing until every item passes"*) pass "failed: names the items" ;;
*) fail "failed: names the items" "$out" ;;
esac

printf '{"pid": %s, "result": "fail", "failed": ["$(rm -rf /)", "Bad Id", "control-dir"]}\n' "$$" >"$F"
out=$(line)
case "$out" in
"FAIL (control-dir):"*) pass "foreign text is not shown" ;;
*) fail "foreign text is not shown" "$out" ;;
esac

printf '{"pid": %s, "result": "fail", "failed": ["x y"]}\n' "$$" >"$F"
case "$(line)" in
"FAIL (unknown):"*) pass "no shown id: unknown" ;;
*) fail "no shown id: unknown" "$(line)" ;;
esac

printf '{"pid": 999999999, "result": "fail", "failed": ["control-dir"]}\n' >"$F"
expect "another pid: nothing" "" "$(line)"

rm -f "$F"
printf '{"pid": %s, "result": "fail", "failed": ["control-dir"]}\n' "$$" >"$TMP/real.json"
ln -s "$TMP/real.json" "$F"
expect "a link: nothing" "" "$(line)"
rm -f "$F"

{
  printf '{"pid": %s, "result": "fail", "failed": ["control-dir"], "pad": "' "$$"
  head -c 70000 /dev/zero | tr '\0' 'a'
  printf '"}\n'
} >"$F"
expect "oversized: nothing" "" "$(line)"

printf '{"pid": %s, "result": "fail", "failed": ["control-dir"]}\n' "$$" >"$F"
mkdir -p "$TMP/control"
mv "$F" "$TMP/control/fleetd-self-check.json"
out=$(FLEET_CONTROL_STATE_DIR="$TMP/control" fleet_self_check_line "$TMP/ws")
case "$out" in
"FAIL (control-dir):"*) pass "control directory is read first" ;;
*) fail "control directory is read first" "$out" ;;
esac

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
