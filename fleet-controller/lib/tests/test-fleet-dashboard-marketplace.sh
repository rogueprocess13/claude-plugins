#!/usr/bin/env bash
# test-fleet-dashboard-marketplace.sh — the dashboard's "Marketplace" line
# (fleet_marketplace_mix_line, fleet-dashboard.sh), from the state file
# fleetd writes at its start while ticket-auto-pipeline is installed from
# another marketplace than fleet-controller (plugin-repo-split D14,
# fleetd-marketplace.json).
#
# Covers: no file prints nothing; each of the two reasons has its line; a
# dead fleetd, a link, an oversized file, equal names and foreign text are
# not shown; the control directory is read first.
#
# Run: bash fleet-controller/lib/tests/test-fleet-dashboard-marketplace.sh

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

F="$TMP/ws/fleetd-marketplace.json"
line() { fleet_marketplace_mix_line "$TMP/ws"; }
put() { printf '{"pid": %s, "pipeline": "%s", "expected": "%s", "why": "%s", "noticed": true}\n' "$1" "$2" "$3" "$4" >"$F"; }

export FLEETD_PIDFILE="$TMP/fleetd.pid"
unset TICKET_TMP_DIR
printf '%s\n0.0.0\n' "$$" >"$FLEETD_PIDFILE"

expect "no file: nothing" "" "$(line)"

put "$$" public-one private-one fleet
expect "another marketplace than fleet-controller" \
  "ticket-auto-pipeline is installed from public-one, fleet-controller from private-one: install all four plugins from one marketplace" \
  "$(line)"

put "$$" private-two private-one workers
expect "another marketplace than the workers enable" \
  "ticket-auto-pipeline is installed from private-two, workers enable it from private-one: set FLEET_WORKER_PLUGIN_MARKETPLACE=private-two" \
  "$(line)"

put "$$" same same fleet
expect "equal names: nothing" "" "$(line)"

put "$$" 'bad name' private-one fleet
expect "a name with a space: nothing" "" "$(line)"
put "$$" public-one '$(id)' fleet
expect "a name with shell text: nothing" "" "$(line)"

put 4194999 public-one private-one fleet
expect "another pid than fleetd's: nothing" "" "$(line)"

put "$$" public-one private-one fleet
mv "$F" "$TMP/real.json"
ln -s "$TMP/real.json" "$F"
expect "a link: nothing" "" "$(line)"
rm -f "$F"

{
  printf '{"pid": %s, "pipeline": "public-one", "expected": "private-one", "why": "fleet", "pad": "' "$$"
  head -c 5000 /dev/zero | tr '\0' 'x'
  printf '"}\n'
} >"$F"
expect "over 4 KiB: nothing" "" "$(line)"

echo 'not json' >"$F"
expect "not JSON: nothing" "" "$(line)"
rm -f "$F"

mkdir -p "$TMP/control"
F="$TMP/control/fleetd-marketplace.json"
put "$$" public-one private-one fleet
out=$(FLEET_CONTROL_STATE_DIR="$TMP/control" fleet_marketplace_mix_line "$TMP/ws")
case "$out" in
"ticket-auto-pipeline is installed from public-one,"*) pass "control directory is read first" ;;
*) fail "control directory is read first" "$out" ;;
esac

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
