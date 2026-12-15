#!/usr/bin/env bash
# test-fleet-dashboard-spawn-hold.sh — the dashboard's, the report's and the
# monitor's "Worker start refused" line (fleet_spawn_hold_line,
# fleet-dashboard.sh), from the status file fleetd writes when the spawner
# starts no worker for a ticket (two-user-split P2, fleetd-spawn-hold.json).
#
# Run: bash fleet-controller/lib/tests/test-fleet-dashboard-spawn-hold.sh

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
has() {
  case "$3" in *"$2"*) pass "$1" ;; *) fail "$1" "no '$2' in '$3'" ;; esac
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME" "$TMP/ws" "$TMP/control"
unset FLEET_STATE_DIR TICKET_TMP_DIR
export FLEET_CONTROL_STATE_DIR="$TMP/control"
export FLEETD_PIDFILE="$TMP/fleetd.pid"
printf '%s\n0.0.0\n' "$$" >"$FLEETD_PIDFILE"

# shellcheck source=/dev/null
source "$LIB_DIR/fleet-dashboard.sh" 2>/dev/null

F="$TMP/control/fleetd-spawn-hold.json"
line() { fleet_spawn_hold_line "$TMP/ws"; }
row() { printf '{"tid": "%s", "code": "%s", "shown": %s}' "$1" "$2" "${3:-true}"; }
file() { printf '{"pid": %s, "held": [%s]}\n' "$1" "$2" >"$F"; }
EMPTY='{"pipelines": [], "total": 0}'

expect "no file: nothing" "" "$(line)"
out=$(fleet_render_dashboard_from_data "$EMPTY" "$TMP/ws" 2>/dev/null) || true
case "$out" in *"Worker start refused"*) fail "no file: no line on the dashboard" "$out" ;; *) pass "no file: no line on the dashboard" ;; esac

file "$$" ""
expect "no ticket: nothing" "" "$(line)"

file "$$" "$(row T-1 ENV_REFUSED), $(row T-2 LIMIT_REACHED false)"
out=$(line)
has "one ticket" "1 ticket(s) held" "$out"
has "ticket and code" "T-1 (ENV_REFUSED)" "$out"
case "$out" in *T-2*) fail "a short wait is not shown" "$out" ;; *) pass "a short wait is not shown" ;; esac
has "on the dashboard" "Worker start refused: 1 ticket(s)" \
  "$(fleet_render_dashboard_from_data "$EMPTY" "$TMP/ws" 2>/dev/null || true)"
fleet_write_report_from_data "$EMPTY" "$TMP/ws" >/dev/null 2>&1 || true
has "in the report" "**Worker start refused:** 1 ticket(s)" \
  "$(find "$TMP" -name '*.md' -exec cat {} +)"

file "$$" "$(row '$(id)' ENV_REFUSED), $(row T-3 'a b'), $(row T-4 START_FAILED)"
out=$(line)
has "foreign text is not shown" "1 ticket(s) held, the spawner starts no worker for them: T-4 (START_FAILED)." "$out"

file "$$" "$(for i in 1 2 3 4 5 6; do row "T-$i" CWD_REFUSED && printf ','; done)$(row T-7 CWD_REFUSED)"
has "five at most" "T-5 (CWD_REFUSED) and 2 more" "$(line)"

file 999999999 "$(row T-1 ENV_REFUSED)"
expect "another pid: nothing" "" "$(line)"

file "$$" "$(row T-1 ENV_REFUSED)"
mv "$F" "$TMP/real.json"
ln -s "$TMP/real.json" "$F"
expect "a link: nothing" "" "$(line)"

has "the monitor prints it" 'Worker start refused: ${spawn_line}' "$(cat "$LIB_DIR/fleet-monitor.sh")"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
