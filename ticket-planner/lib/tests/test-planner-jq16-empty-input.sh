#!/usr/bin/env bash
# test-planner-jq16-empty-input.sh — the planner's validity checks refuse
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
export PATH="$WORK/bin:$PATH" REPOS_ROOT="$WORK/r"
mkdir -p "$REPOS_ROOT"
: >"$WORK/empty.json"

PASS=0
FAIL=0
# _fails <name> <lib> <function> [args...] — the call exits non-zero.
_fails() {
  local name="$1" lib="$2"
  shift 2
  if (source "$LIB_DIR/$lib" && declare -f "$1" >/dev/null) >/dev/null 2>&1 &&
    ! (source "$LIB_DIR/$lib" && "$@") >/dev/null 2>&1; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_fails "empty Specify result file is malformed" planner-phase-results.sh planner_specify_result_slugs "$WORK/empty.json"
_fails "empty Consensus result file is malformed" planner-phase-results.sh planner_consensus_result_counts "$WORK/empty.json"
# These two fail later on anyway; what the check adds is the reason.
_says() {
  local name="$1" lib="$2" text="$3" err
  shift 3
  err=$( (source "$LIB_DIR/$lib" && "$@") 2>&1 >/dev/null) || true
  if grep -qF -- "$text" <<<"$err"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}
_says "empty planner context is named invalid" planner-context-gen.sh "invalid JSON input" planner_context_generate ""
_says "empty branch directive is named invalid" branch-directive-gen.sh "invalid JSON input" branch_directive_generate ""

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
