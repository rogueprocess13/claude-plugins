#!/usr/bin/env bash
# test-fleet-dashboard-control-facts.sh — the dashboard's "Control facts"
# line (fleet_control_facts_line, fleet-dashboard.sh), from the status file
# a fleetd with FLEET_CONTROL_FACTS on writes (control-recorded-facts,
# slice 2; control-facts-status.json).
#
# Covers: no file and a dead fleetd print nothing; a live fleetd's state is
# one line of numbers and fixed words; a fault says the ledger is not
# usable; foreign text is never printed; a link and an oversized file are
# not read.
#
# Run: bash fleet-controller/lib/tests/test-fleet-dashboard-control-facts.sh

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

F="$TMP/ws/control-facts-status.json"
line() { fleet_control_facts_line "$TMP/ws"; }

export FLEETD_PIDFILE="$TMP/fleetd.pid"
unset TICKET_TMP_DIR
printf '%s\n0.0.0\n' "$$" >"$FLEETD_PIDFILE"

expect "no file (flag off): nothing" "" "$(line)"

printf '{"pid": %s, "state": "ok", "pending": 0, "gap": 0, "tickets": 2}\n' "$$" >"$F"
out=$(line)
case "$out" in
"recording (ledger ok, 2 ticket(s), 0 record(s) waiting, 0 dropped). Observe only"*) pass "ok: one line" ;;
*) fail "ok: one line" "$out" ;;
esac

printf '{"pid": %s, "state": "fault", "pending": 3, "gap": 1, "tickets": 1}\n' "$$" >"$F"
out=$(line)
case "$out" in
"recording to memory only: the ledger is not usable (3 record(s) waiting, 1 dropped)."*) pass "fault: says so" ;;
*) fail "fault: says so" "$out" ;;
esac

printf '{"pid": 999999999, "state": "ok"}\n' >"$F"
expect "a fleetd that no longer runs: nothing" "" "$(line)"

printf '{"pid": %s, "state": "<b>x</b>; rm -rf /", "pending": "9; ls", "gap": 0, "tickets": 0}\n' "$$" >"$F"
out=$(line)
case "$out" in
*"rm -rf"* | *"<b>"* | *"; ls"*) fail "no foreign text is printed" "$out" ;;
*"ledger unknown"*"0 record(s) waiting"*) pass "no foreign text is printed" ;;
*) fail "no foreign text is printed" "$out" ;;
esac

rm -f "$F"
printf '{"pid": %s, "state": "ok"}\n' "$$" >"$TMP/real.json"
ln -s "$TMP/real.json" "$F"
expect "a link: nothing" "" "$(line)"
rm -f "$F"

{
  printf '{"pid": %s, "state": "ok", "x": "' "$$"
  head -c 70000 /dev/zero | tr '\0' a
  printf '"}\n'
} >"$F"
expect "over 64 KiB: nothing" "" "$(line)"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
