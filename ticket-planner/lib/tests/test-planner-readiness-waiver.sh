#!/usr/bin/env bash
# test-planner-readiness-waiver.sh — the planner's readers of a ticket's
# readiness waivers give the answers of ticket-auto-pipeline's table
# (lib/tests/fixtures/readiness-waiver/table.tsv), the same table its
# manifest-write.sh status rules are run through
# (ticket-auto-pipeline/lib/tests/test-readiness-waiver.sh).
#
# Covers:
#   1. The `def unwaived:` jq line of planner-refinement.sh and of
#      planner-stop-describe.sh is the text of manifest-write.sh's.
#   2. Each copy gives the table's answer for every row.
#   3. Neither file still subtracts the waiver keys by hand.
#   4. _planner_refinement_unevaluated_from, a real reader: a ticket whose
#      only unwaived codes are harness codes is named; under the legacy
#      waiver `*` it is not.
#
# Run: bash ticket-planner/lib/tests/test-planner-readiness-waiver.sh

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/.."
TAP_LIB="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
TABLE="$TAP_LIB/tests/fixtures/readiness-waiver/table.tsv"

PASS=0
FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "PASS: $1"
}
_no() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1"
}
_def_of() { grep -m1 -o 'def unwaived:.*;' "$1"; }

WANT=$(_def_of "$TAP_LIB/manifest-write.sh")
[ -n "$WANT" ] || _no "manifest-write.sh holds the unwaived rule"

for f in planner-refinement.sh planner-stop-describe.sh; do
  def=$(_def_of "$LIB_DIR/$f")
  if [ -n "$def" ] && [ "$def" = "$WANT" ]; then
    _ok "$f holds manifest-write.sh's unwaived rule"
  else
    _no "$f holds manifest-write.sh's unwaived rule"
  fi
  n=0
  while IFS=$'\t' read -r name missing waived want status; do
    case "$name" in '' | '#'*) continue ;; esac
    n=$((n + 1))
    got=$(jq -nc --argjson m "$missing" --argjson w "$waived" \
      "${def:-def unwaived: error;}"' {missing: $m, waived: ($w | map({(.): {}}) | add // {})} | unwaived | sort' 2>/dev/null) || got="(jq failed)"
    if [ "$got" = "$want" ]; then _ok "$f: $name"; else _no "$f: $name (got $got, want $want)"; fi
  done <"$TABLE"
  [ "$n" -ge 8 ] || _no "$f: the table has rows (read $n)"
  left=$(grep -nE 'waived[^;]*\| *keys|waived[^;]*has\(|waived_keys' "$LIB_DIR/$f" | grep -v 'def unwaived:' | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -z "$left" ]; then _ok "$f: every reader goes through unwaived"; else _no "$f: a waiver rule of its own is left: $left"; fi
done

# ── 4. a real reader ─────────────────────────────────────────────────────────
# shellcheck source=/dev/null
source "$LIB_DIR/planner-refinement.sh" 2>/dev/null
if declare -f _planner_refinement_unevaluated_from >/dev/null 2>&1; then
  base='{"status":"not-ready","missing":["SEMANTIC_UNAVAILABLE"],"harness_error":{"code":"SEMANTIC_UNAVAILABLE","reason":"x"}}'
  out=$(_planner_refinement_unevaluated_from "$base")
  if [ -n "$out" ]; then _ok "an unevaluated ticket is named"; else _no "an unevaluated ticket is named"; fi
  out=$(_planner_refinement_unevaluated_from "$(jq -c '.waived = {"*": {by: "legacy-backfill"}}' <<<"$base")")
  if [ -z "$out" ]; then _ok "under the legacy waiver it is not"; else _no "under the legacy waiver it is not (got: $out)"; fi
  out=$(_planner_refinement_unevaluated_from "$(jq -c '.waived = {"AC_VAGUE": {by: "p"}}' <<<"$base")")
  if [ -n "$out" ]; then _ok "a waiver of another code changes nothing"; else _no "a waiver of another code changes nothing"; fi
else
  _no "_planner_refinement_unevaluated_from is defined"
fi

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
