#!/usr/bin/env bash
# test-planner-design-reference.sh — the planner side of GitHub #858.
#
#   1. A spec's `## Design reference` survives planner_ticket_body_compose,
#      and ticket-auto-pipeline's design-ref.sh reads it from the body.
#   2. The Specify prompt carries the Design reference and layout-criteria
#      rules, and says whether DESIGN_REF_MISSING blocks this project: hard
#      with a DESIGN_ROOT (env or the REPOS_ROOT CLAUDE.md field), a warning
#      without one.
#
# Usage: bash ticket-planner/lib/tests/test-planner-design-reference.sh

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TAP_LIB_DIR="$(cd "${LIB_DIR}/../../ticket-auto-pipeline/lib" && pwd)"

TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
export HOME="${TMP_ROOT}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${TMP_ROOT}/repos"
mkdir -p "$REPOS_ROOT"
unset DESIGN_ROOT

source "${TAP_LIB_DIR}/notes-parse.sh"
source "${TAP_LIB_DIR}/dor-check.sh"
source "${TAP_LIB_DIR}/planned-ticket-check.sh"
source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-ticket-validate.sh"
source "${LIB_DIR}/planner-ticket-body.sh"
source "${LIB_DIR}/planner-router.sh"
source "${LIB_DIR}/planner-phase-prompts.sh"
set +e

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1"
  FAIL=$((FAIL + 1))
}
assert_contains() {
  if grep -qF -- "$3" <<<"$2"; then pass "$1"; else fail "$1 (missing: $3)"; fi
}
assert_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}

echo "--- 1. the composed body keeps the Design reference ---"
SPEC="${TMP_ROOT}/spec.md"
cat >"$SPEC" <<'SPEC'
# Spec: checkout layout

## Title
Checkout shows the stock panel beside the scan section

## Labels
feature

## Description

## Summary
Lay out the checkout page as the wireframe shows.

## Acceptance Criteria
- [ ] At 1280px the stock panel is left of the scan section
- [ ] At 390px Cancel and Continue stay fixed to the bottom

## Scope
| Layer | Service | Area |
| ----- | ------- | ---- |
| FE | gateway | checkout page |

## Test User
`admin` — password `admin`

## Navigation Path
`Sales > Checkout`

## Design reference

**Design:** `screens/checkout.png`

| Region | Decision |
| ------ | -------- |
| Stock panel, left of the scan section | match |
| Promo banner | defer: a plain text notice |
SPEC
CTX=$(planner_context_generate '{"Schema-Version":1,"Initiative":"INIT-TEST","Epic":"EPIC-1","Confidence":0.9,"Strategy":"Balanced","Decision":"Lay out checkout","Affected Services":"gateway","Target Symbols":"checkout:frontend/checkout.js","Pre-approved":true,"Generated":"2026-12-03T00:00:00Z","Regenerate":false}')
body=$(planner_ticket_body_compose "$SPEC" "$CTX" 2>/dev/null)
assert_contains "the body carries the section" "$body" $'## Design reference\n\n**Design:** `screens/checkout.png`'
mkdir -p "${TMP_ROOT}/tdir"
printf '%s\n' "$body" >"${TMP_ROOT}/tdir/context.md"
assert_eq "design-ref.sh reads it from the body" "$(bash "${TAP_LIB_DIR}/design-ref.sh" parse "${TMP_ROOT}/tdir" | head -1)" "DESIGN_REF=present"

echo "--- 2. the Specify prompt ---"
P=$(planner_prompt_specify "INIT-TEST" "an idea" "${REPOS_ROOT}/.ticket-auto/initiatives/INIT-TEST")
assert_contains "names the section" "$P" '**Design reference (UI specs, GitHub #858)**'
assert_contains "region decisions" "$P" '`match`, `deviate: <reason>` or'
assert_contains "a cut region is deferred, not dropped" "$P" 'is never just'
assert_contains "layout criteria at two widths" "$P" '1280px desktop, 390px phone'
assert_contains "no pixel comparison" "$P" 'Never a pixel, colour or font comparison.'
assert_contains "no DESIGN_ROOT: a warning" "$P" 'This project declares no `DESIGN_ROOT`.'
P=$(DESIGN_ROOT=/srv/designs planner_prompt_specify "INIT-TEST" "an idea" "${REPOS_ROOT}/.ticket-auto/initiatives/INIT-TEST")
assert_contains "env DESIGN_ROOT: blocking" "$P" '(`DESIGN_ROOT` = `/srv/designs`)'
assert_contains "env DESIGN_ROOT: must" "$P" '**must** carry `## Design reference`'
printf '`DESIGN_ROOT` = `design/wireframes`\n' >"${REPOS_ROOT}/CLAUDE.md"
P=$(planner_prompt_specify "INIT-TEST" "an idea" "${REPOS_ROOT}/.ticket-auto/initiatives/INIT-TEST")
assert_contains "CLAUDE.md DESIGN_ROOT: blocking" "$P" '(`DESIGN_ROOT` = `design/wireframes`)'

echo
echo "test-planner-design-reference.sh: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
