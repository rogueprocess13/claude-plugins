#!/usr/bin/env bash
# test-fleet-detect-wz-guard.sh — the wz_guard seam in fleet-detect.sh's
# _pipeline_rows (control-trust-audit, slice S7). wz_guard itself is
# ticket-auto-pipeline's lib/log-dir.sh; its own test is that plugin's
# lib/tests/test-wz-guard.sh.
#
# Covers:
#   1. Old against new for an ordinary log: _pipeline_rows, _pipeline_lines
#      and two detectors give the same output and exit code with the real
#      guard as with a guard that allows everything (the code before).
#   2. A log that is a symbolic link gives no rows (exit 1), as a missing
#      log does; before the guard the link was followed.
#   3. A missing log and a FIFO at the name stay "no rows", with no block.
#   4. No wz_guard (a synced log-dir.sh older than the guard): the log is
#      read as before, and one message says what to update.
#   5. Safe under `set -eu`.
#
# Run: bash fleet-controller/lib/tests/test-fleet-detect-wz-guard.sh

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
WS="$TMP/logs"
mkdir -p "$WS"

cat >"$WS/TST-1-pipeline.log" <<'EOF'
2026-01-01T00:00:00Z|META|schema|info|1
2026-01-01T00:00:01Z|APPRAISE|appraise|waiting|spawned
2026-01-01T00:00:02Z|APPRAISE|appraise|done|ok
2026-01-01T00:00:03Z|IMPLEMENT|implement|waiting|spawned
2026-01-01T00:00:04Z|IMPLEMENT|build|fail|tests failed
2026-01-01T00:00:05Z|VERIFY|verify|waiting|spawned
EOF

# run <real|open|none> <function> [args...] — "<rc>|<stdout>", 20 s bound.
run() {
  local mode="$1" rc=0 out
  shift
  out=$(FLEET_STORE_ENABLE=false FLEET_PIPELINE_LOG_DIR="$WS" timeout 20 bash -c '
    source "$1" 2>/dev/null
    case "$2" in
    open) fleet_log_refused() { return 1; } ;;
    none) unset -f wz_guard ;;
    esac
    shift 2
    "$@"' _ "$LIB_DIR/fleet-detect.sh" "$mode" "$@" 2>/dev/null) || rc=$?
  echo "$rc|$out"
}

echo "1. ordinary log: guard on = guard open"
for call in \
  "_pipeline_rows TST-1 $WS" \
  "_pipeline_lines TST-1 $WS" \
  "_pipeline_rows TST-1" \
  "detect_phase_failures TST-1 $WS" \
  "detect_zombies TST-1 $WS"; do
  # shellcheck disable=SC2086
  expect "1: ${call%% *} ${call#* }" "$(run open $call)" "$(run real $call)"
done
rows=$(run real _pipeline_rows TST-1 "$WS")
expect "1: six rows, numbered" "6" "$(printf '%s\n' "${rows#*|}" | grep -c '^[0-9]*:')"
expect "1: exit 0" "0" "${rows%%|*}"

echo "2. a linked log"
mv "$WS/TST-1-pipeline.log" "$TMP/real.log"
ln -s "$TMP/real.log" "$WS/TST-1-pipeline.log"
expect "2: no rows, exit 1" "1|" "$(run real _pipeline_rows TST-1 "$WS")"
before=$(run open _pipeline_rows TST-1 "$WS")
expect "2: (before the guard the link was followed)" "0" "${before%%|*}"
expect "2: a detector answers as for a ticket with no log" \
  "$(run real detect_phase_failures TST-9 "$WS")" "$(run real detect_phase_failures TST-1 "$WS")"
rm "$WS/TST-1-pipeline.log"

echo "3. missing, FIFO"
expect "3: a missing log is exit 1" "1|" "$(run real _pipeline_rows TST-1 "$WS")"
expect "3: (and was before)" "1|" "$(run open _pipeline_rows TST-1 "$WS")"
mkfifo "$WS/TST-1-pipeline.log"
expect "3: a FIFO is exit 1, no block" "1|" "$(run real _pipeline_rows TST-1 "$WS")"
rm "$WS/TST-1-pipeline.log"
mv "$TMP/real.log" "$WS/TST-1-pipeline.log"
expect "3: the log is read again once it is a file" "0" "$(
  r=$(run real _pipeline_rows TST-1 "$WS")
  echo "${r%%|*}"
)"

echo "4. no wz_guard"
expect "4: the log is read as with an open guard" "$(run open _pipeline_rows TST-1 "$WS")" "$(run none _pipeline_rows TST-1 "$WS")"
err=$(FLEET_STORE_ENABLE=false bash -c 'source "$1" 2>/dev/null; unset -f wz_guard; _pipeline_rows TST-1 "$2"' _ \
  "$LIB_DIR/fleet-detect.sh" "$WS" 2>&1 >/dev/null || true)
case "$err" in
*"wz_guard not found"*"Update ticket-auto-pipeline"*) pass "4: the message names the function and the fix" ;;
*) fail "4: the message names the function and the fix" "$err" ;;
esac
expect "4: one line" "1" "$(printf '%s\n' "$err" | wc -l | tr -d ' ')"

echo "5. set -eu"
out=$(FLEET_STORE_ENABLE=false bash -c '
  source "$1" 2>/dev/null
  set -eu
  n=$(_pipeline_rows TST-1 "$2" | wc -l | tr -d " ")
  _pipeline_rows TST-9 "$2" || echo "missing=$?"
  echo "rows=$n"' _ "$LIB_DIR/fleet-detect.sh" "$WS" 2>/dev/null) || out="died:$?"
expect "5: a set -eu caller goes on" "missing=1 rows=6" "$(echo "$out" | tr '\n' ' ' | sed 's/ $//')"

echo ""
echo "fleet-detect-wz-guard: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
