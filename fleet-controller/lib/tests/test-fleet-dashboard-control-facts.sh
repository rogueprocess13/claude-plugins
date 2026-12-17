#!/usr/bin/env bash
# test-fleet-dashboard-control-facts.sh — the dashboard's "Control facts"
# line (fleet_control_facts_line, fleet-dashboard.sh), from the status file
# a fleetd with FLEET_CONTROL_FACTS on writes (control-recorded-facts,
# slice 2; control-facts-status.json).
#
# Covers: no file and a dead fleetd print nothing; a live fleetd's state is
# one line of numbers and fixed words; a fault says the ledger is not
# usable; foreign text is never printed; a link and an oversized file are
# not read. The "Control hold" line (fleet_control_hold_line, slice 4c-C):
# held tickets with their code and seconds left, at most five, the same
# file checks; a DIRECTIVE_CHANGED person pause names its epic and the
# confirm command, and says to repair a faulted ledger first (slice 6b-B2).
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

# ── fleet_control_hold_line (slice 4c-C) ──
rm -f "$F"
hold() { fleet_control_hold_line "$TMP/ws"; }
expect "hold: no file: nothing" "" "$(hold)"

printf '{"pid": %s, "state": "ok", "control_holds": [], "control_holds_total": 0}\n' "$$" >"$F"
expect "hold: none held: nothing" "" "$(hold)"

printf '{"pid": %s, "state": "ok", "control_holds": [{"tid": "TST-1", "code": "PR_UNKNOWN", "remaining_secs": 120}, {"tid": "TST-2", "code": "MODE_LOOSENED", "remaining_secs": null}], "control_holds_total": 2}\n' "$$" >"$F"
out=$(hold)
case "$out" in
"2 ticket(s) paused by a control hold: TST-1 (PR_UNKNOWN, 120s left), TST-2 (MODE_LOOSENED, until a person releases it)."*"no step is dispatched"*) pass "hold: one line with ids, codes and seconds" ;;
*) fail "hold: one line with ids, codes and seconds" "$out" ;;
esac

printf '{"pid": 999999999, "control_holds": [{"tid": "TST-1", "code": "PR_UNKNOWN", "remaining_secs": 1}]}\n' >"$F"
expect "hold: a fleetd that no longer runs: nothing" "" "$(hold)"

printf '{"pid": %s, "control_holds": [{"tid": "TST-1; rm -rf /", "code": "PR_UNKNOWN", "remaining_secs": 1}, {"tid": "TST-3", "code": "<b>x</b>", "remaining_secs": 1}, {"tid": "TST-4", "code": "GATE_LINE_FORGED", "remaining_secs": "9; ls"}], "control_holds_total": 3}\n' "$$" >"$F"
out=$(hold)
case "$out" in
*"rm -rf"* | *"<b>"* | *"; ls"*) fail "hold: no foreign text is printed" "$out" ;;
"3 ticket(s) paused by a control hold: TST-4 (GATE_LINE_FORGED, until a person releases it) and 2 more."*) pass "hold: no foreign text is printed" ;;
*) fail "hold: no foreign text is printed" "$out" ;;
esac

{
  printf '{"pid": %s, "control_holds_total": 9, "control_holds": [' "$$"
  for i in 1 2 3 4 5 6 7; do
    printf '{"tid": "TST-%s", "code": "PR_UNKNOWN", "remaining_secs": 5}' "$i"
    [ "$i" = 7 ] || printf ','
  done
  printf ']}\n'
} >"$F"
out=$(hold)
case "$out" in
"9 ticket(s) paused by a control hold: TST-1 (PR_UNKNOWN, 5s left), "*"TST-5 (PR_UNKNOWN, 5s left) and 4 more."*) pass "hold: at most five, the rest counted" ;;
*) fail "hold: at most five, the rest counted" "$out" ;;
esac

rm -f "$F"
printf '{"pid": %s, "control_holds": [{"tid": "TST-1", "code": "PR_UNKNOWN", "remaining_secs": 1}]}\n' "$$" >"$TMP/real.json"
ln -s "$TMP/real.json" "$F"
expect "hold: a link: nothing" "" "$(hold)"
rm -f "$F"

# ── the directive hold (slice 6b-B2): a person pause ──
printf '{"pid": %s, "state": "ok", "control_holds": [{"tid": "TST-1", "code": "DIRECTIVE_CHANGED", "remaining_secs": null, "epic": "EP-4"}], "control_holds_total": 1}\n' "$$" >"$F"
out=$(hold)
case "$out" in
"1 ticket(s) paused by a control hold: TST-1 (DIRECTIVE_CHANGED, waits for a person: fleet-directive-confirm.sh EP-4). Their epic's Branch Directive changed to a looser one: a person confirms it"*"fleetd merges nothing for them"*) pass "directive: waits for a person, names the epic and the command" ;;
*) fail "directive: waits for a person, names the epic and the command" "$out" ;;
esac

printf '{"pid": %s, "state": "fault", "control_holds": [{"tid": "TST-1", "code": "DIRECTIVE_CHANGED", "remaining_secs": null, "epic": "EP-4"}], "control_holds_total": 1}\n' "$$" >"$F"
out=$(hold)
case "$out" in
"1 ticket(s) paused by a control hold: TST-1 (DIRECTIVE_CHANGED, ledger fault: repair it, then confirm: fleet-directive-confirm.sh EP-4)."*) pass "directive: a ledger fault says repair it first" ;;
*) fail "directive: a ledger fault says repair it first" "$out" ;;
esac

printf '{"pid": %s, "state": "ok", "control_holds": [{"tid": "TST-1", "code": "DIRECTIVE_CHANGED", "remaining_secs": null, "epic": "EP-4; rm -rf /"}, {"tid": "TST-2", "code": "PR_UNKNOWN", "remaining_secs": 30}], "control_holds_total": 2}\n' "$$" >"$F"
out=$(hold)
case "$out" in
*"rm -rf"*) fail "directive: a foreign epic is not printed" "$out" ;;
"2 ticket(s) paused by a control hold: TST-1 (DIRECTIVE_CHANGED, waits for a person: fleet-directive-confirm.sh <epic>), TST-2 (PR_UNKNOWN, 30s left). A worker's lines contradict fleetd's control facts, or an epic's Branch Directive changed"*) pass "directive: a foreign epic is not printed; mixed codes" ;;
*) fail "directive: a foreign epic is not printed; mixed codes" "$out" ;;
esac

# Managed (control-enforcement E3): the dashboard decides, no command.
printf '{"pid": %s, "state": "ok", "control_holds": [{"tid": "TST-1", "code": "DIRECTIVE_CHANGED", "remaining_secs": null, "epic": "EP-4"}], "control_holds_total": 1}\n' "$$" >"$F"
out=$(
  fleet_managed() { return 0; }
  hold
)
case "$out" in
*fleet-directive-confirm* | *terminal*) fail "directive: managed names no command" "$out" ;;
"1 ticket(s) paused by a control hold: TST-1 (DIRECTIVE_CHANGED, waits for a person: open EP-4 in the dashboard, then Decisions)."*"a person confirms it in the dashboard, or"*) pass "directive: managed names no command" ;;
*) fail "directive: managed names no command" "$out" ;;
esac

# Follow-up FU-N2: a dotted ticket id is shown (the recorder's rule); one
# that starts with a dot is not.
printf '{"pid": %s, "state": "ok", "control_holds": [{"tid": "A.1", "code": "DIRECTIVE_CHANGED", "remaining_secs": null, "epic": "EP.4"}, {"tid": ".A", "code": "PR_UNKNOWN", "remaining_secs": 3}], "control_holds_total": 2}\n' "$$" >"$F"
out=$(hold)
case "$out" in
*"(PR_UNKNOWN"*) fail "directive: a dotted id is shown, a leading dot is not" "$out" ;;
"2 ticket(s) paused by a control hold: A.1 (DIRECTIVE_CHANGED, waits for a person: fleet-directive-confirm.sh EP.4) and 1 more."*) pass "directive: a dotted id is shown, a leading dot is not" ;;
*) fail "directive: a dotted id is shown, a leading dot is not" "$out" ;;
esac

printf '{"pid": 999999999, "state": "ok", "control_holds": [{"tid": "TST-1", "code": "DIRECTIVE_CHANGED", "remaining_secs": null, "epic": "EP-4"}]}\n' >"$F"
expect "directive: a fleetd that no longer runs: nothing" "" "$(hold)"

# Flag off: fleetd writes no status file, and nothing else is read.
rm -f "$F"
printf '{"pid": %s, "control_holds": [{"tid": "TST-1", "code": "DIRECTIVE_CHANGED", "epic": "EP-4"}]}\n' "$$" >"$TMP/ws/control-holds.json"
expect "directive: flag off (no status file): nothing, the hold file is not read" "" "$(hold)"
rm -f "$TMP/ws/control-holds.json"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
