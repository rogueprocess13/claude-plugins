#!/usr/bin/env bash
# test-planner-signals-block.sh — Tests for planner-signals-block.sh and its
# four readers.
#
# Pinned here:
#   1. The helper returns the first fenced block under `## Signals` and
#      nothing else: not a fence above the heading, not a second fence in the
#      section, not a `## Signals` line inside a fence.
#   2. It reads the same block as planner_ticketgen_signals (the TicketGen
#      reader) for every fixture.
#   3. Each reader still sees the Signals block when the spec holds a json
#      example above `## Signals`: the citation linter checks TargetSymbols,
#      the uniform-Signals family counts the spec, the spec validator passes
#      it, and the branch recommender reads its dependencies.
#
# Run: bash ticket-planner/lib/tests/test-planner-signals-block.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"

[ -f "${LIB_DIR}/planner-signals-block.sh" ] && source "${LIB_DIR}/planner-signals-block.sh"
source "${LIB_DIR}/planner-ticket-body.sh"
source "${LIB_DIR}/planner-crosscheck-citations.sh"
source "${LIB_DIR}/planner-crosscheck-signals.sh"
source "${LIB_DIR}/planner-spec-validate.sh"
source "${LIB_DIR}/planner-deps-check.sh"

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}

SIG='{"services_identified":1,"symbols_resolved":2,"prior_art_found":true,"complexity":"simple","exploration_depth":"full"}'
F="${WORK}/fx"
mkdir -p "$F"

# spec <name> <labels> <signals json> — a spec with a json example above
# `## Signals`.
spec() {
  {
    printf '## Title\nSpec %s\n\n## Description\nThe request body is:\n\n' "$1"
    printf '```json\n{"example": true}\n```\n\n'
    printf '## Labels\n%s\n\n## Signals\n\n```json\n%s\n```\n' "$2" "$3"
  } >"${F}/$1.md"
}

echo "=== planner-signals-block tests ==="
echo "--- the helper ---"

if ! declare -f planner_signals_block >/dev/null; then
  fail "planner_signals_block is defined" "missing"
else
  spec above "feature" "$SIG"
  got=$(planner_signals_block "${F}/above.md")
  [ "$got" = "$SIG" ] && pass "a fence above the heading is not the block" || fail "a fence above the heading is not the block" "$got"
  got=$(planner_signals_block "${F}/above.md" line)
  [ "$got" = 16 ] && pass "line mode prints the line of the block's opening fence" || fail "line mode prints the line of the block's opening fence" "$got"

  printf '## Signals\n```json\n%s\n```\n\nExample:\n```json\n{"second": 1}\n```\n' "$SIG" >"${F}/two.md"
  got=$(planner_signals_block "${F}/two.md")
  [ "$got" = "$SIG" ] && pass "a second fence in the section is not read" || fail "a second fence in the section is not read" "$got"

  printf '## Description\n```\n## Signals\n```\n\n~~~json\n{"not": "signals"}\n~~~\n\n## Signals\r\n~~~\r\n%s\r\n~~~\r\n' "$SIG" >"${F}/fenced-heading.md"
  got=$(planner_signals_block "${F}/fenced-heading.md")
  [ "$got" = "$SIG" ] && pass "a heading inside a fence opens no section; CR is dropped" || fail "a heading inside a fence opens no section; CR is dropped" "$got"

  printf '## Title\nx\n\n```json\n%s\n```\n' "$SIG" >"${F}/none.md"
  got=$(planner_signals_block "${F}/none.md")
  rc=$?
  [ -z "$got" ] && [ "$rc" = 0 ] && pass "no Signals section: nothing, rc 0" || fail "no Signals section: nothing, rc 0" "rc=$rc $got"
  planner_signals_block "${F}/absent.md" >/dev/null 2>&1
  [ $? = 1 ] && pass "an unreadable file: rc 1" || fail "an unreadable file: rc 1" "rc 0"

  for f in above two fenced-heading none; do
    a=$(planner_signals_block "${F}/${f}.md" | jq -ce 'select(type == "object")' 2>/dev/null || true)
    b=$(planner_ticketgen_signals "${F}/${f}.md" 2>/dev/null || true)
    [ "$a" = "$b" ] && pass "same block as the TicketGen reader: ${f}" || fail "same block as the TicketGen reader: ${f}" "'$a' vs '$b'"
  done
fi

echo "--- the four readers, with a json example above the heading ---"

mkdir -p "${REPOS_ROOT}/app/lib"
printf 'export function realOne() {}\n' >"${REPOS_ROOT}/app/lib/real.ts"
spec cite "feature" '{"TargetSymbols": "ghost:lib/real.ts:1"}'
out=$(planner_crosscheck_citations_one "${F}/cite.md" "$REPOS_ROOT" 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && grep -q "CITATION_SYMBOL_MISMATCH ${F}/cite.md:16 " <<<"$out"; then
  pass "citations: TargetSymbols are checked, reported at the block's line"
else
  fail "citations: TargetSymbols are checked, reported at the block's line" "rc=$rc $out"
fi

spec sig "feature" "$SIG"
got=$(_planner_crosscheck_signals_extract "${F}/sig.md")
want=$(jq -S -c . <<<"$SIG")
[ "$got" = "$want" ] && pass "uniform-Signals family: the block is extracted" || fail "uniform-Signals family: the block is extracted" "$got"

out=$(planner_spec_validate_one "${F}/sig.md" 2>&1)
rc=$?
[ "$rc" = 0 ] && pass "spec validator: the spec passes" || fail "spec validator: the spec passes" "rc=$rc $out"
spec badsig "feature" '{"services_identified":1}'
out=$(planner_spec_validate_one "${F}/badsig.md" 2>&1)
rc=$?
[ "$rc" = 1 ] && grep -q "missing fields" <<<"$out" && pass "spec validator: a missing field is still found" ||
  fail "spec validator: a missing field is still found" "rc=$rc $out"

INIT="INIT-1700000000-7001"
SPECS="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}/artifacts/specs"
mkdir -p "$SPECS"
spec s-a "feature" "$SIG"
spec s-b "feature, blocked-by:s-a" "$SIG"
spec s-c "feature, blocked-by:s-b" "$SIG"
cp "${F}/s-a.md" "${F}/s-b.md" "${F}/s-c.md" "$SPECS/"
out=$(planner_branch_directive_recommend "$INIT" 2>&1)
rc=$?
if [ "$rc" = 0 ] && [ "$(jq -r '"\(.recommend) \(.ticket_count) \(.chain_depth)"' <<<"$out" 2>/dev/null)" = "true 3 2" ]; then
  pass "branch recommender: the dependency chain is read"
else
  fail "branch recommender: the dependency chain is read" "rc=$rc $out"
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
