#!/usr/bin/env bash
# test-fleet-jq16-empty-input.sh — fleet-controller's JSON checks reject
# empty input on jq 1.6 too, where `jq -e` exits 0 for it. Runs with the
# pipeline's jq16-shim.sh first on PATH, so it fails on any jq version when a
# check is written as `jq -e` without -s or another guard.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../../../ticket-auto-pipeline/lib/tests/jq16-shim.sh
source "$SCRIPT_DIR/../../../ticket-auto-pipeline/lib/tests/jq16-shim.sh"

exec </dev/null
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
jq16_shim_install "$WORK/bin"
export PATH="$WORK/bin:$PATH"

PASS=0
FAIL=0
_run() {
  if "$1" >/dev/null 2>&1; then
    echo "PASS: $1"
    ((PASS++)) || true
  else
    echo "FAIL: $1"
    ((FAIL++)) || true
  fi
}

# One function out of a library, so no other file is sourced.
_fn() { eval "$(sed -n "/^$2() {/,/^}/p" "$LIB_DIR/$1")" && declare -f "$2" >/dev/null; }

test_feedback_line_without_payload_is_rejected() {
  _fn fleet-feedback.sh _parse_feedback_payload || return 1
  ! _parse_feedback_payload '2026-01-01T00:00:00Z|META|planner-feedback|info|' &&
    [ "$(_parse_feedback_payload 't|META|planner-feedback|info|{"a":1}')" = '{"a":1}' ]
}

test_blank_queue_line_is_not_the_ticket() {
  _fn fleet-dispatch.sh _queue_has_ticket || return 1
  printf ' \n' >"$WORK/queue"
  ! _queue_has_ticket T-1 "$WORK/queue" || return 1
  printf '{"tid":"T-1"}\n' >>"$WORK/queue"
  _queue_has_ticket T-1 "$WORK/queue"
}

test_empty_settings_file_sets_no_flag() {
  mkdir -p "$WORK/ws/.claude"
  : >"$WORK/ws/.claude/settings.local.json"
  local out
  out=$(bash "$LIB_DIR/fleet-features.sh" --workspace "$WORK/ws" \
    --json --no-env --catalog "$LIB_DIR/../features.json") || return 1
  [ "$(jq '[.flags[] | select(.source == "settings.local.json")] | length' <<<"$out")" = 0 ]
}

_run test_feedback_line_without_payload_is_rejected
_run test_blank_queue_line_is_not_the_ticket
_run test_empty_settings_file_sets_no_flag

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
