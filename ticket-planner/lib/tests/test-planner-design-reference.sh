#!/usr/bin/env bash
# test-planner-design-reference.sh — the planner side of GitHub #858.
#
#   1. A spec's `## Design reference` survives planner_ticket_body_compose,
#      and ticket-auto-pipeline's design-ref.sh reads it from the body.
#   2. The Specify prompt carries the Design reference and layout-criteria
#      rules, and says whether DESIGN_REF_MISSING blocks this project: hard
#      with a DESIGN_ROOT (env or the REPOS_ROOT CLAUDE.md field), a warning
#      without one.
#   3. _planner_design_root returns what the pipeline's design_ref_root
#      returns (GitHub #943); the prompt shows a root under REPOS_ROOT as
#      relative.
#   4. The `ui-foundation` / `ui-foundation:existing` Labels tokens change no
#      type, dependency list or composed body (planner-ui-foundation).
#   5. The fixture foundation spec passes the planned body check, the
#      Crosscheck body family and strict DoR.
#   6. The Specify prompt states the foundation rule inside the #858 bullet.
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

echo "--- 3. one DESIGN_ROOT for planner and pipeline (GitHub #943) ---"
# A fresh shell that loads only the prompt lib: the lookup must find
# design-ref.sh itself. HOME is the scratch one, so the plugin cache and
# ~/.claude/skills/lib are empty and step 3 (the sibling checkout) answers.
# `_PLANNER_PIPELINE_LIB_SIBLING_DIR` moves step 3 to a missing directory.
# `PLUGIN_ROOT_SELF` does the same for plugin_root (lib/plugin-root.sh), which
# would otherwise resolve this checkout's sibling pipeline in step 1.
root_in() { # <sibling-dir|""> <DESIGN_ROOT|""> -> _planner_design_root
  env -u DESIGN_ROOT HOME="$HOME" REPOS_ROOT="$REPOS_ROOT" LIB_DIR="$LIB_DIR" SIB="$1" DR="$2" bash -c '
    [ -n "$SIB" ] && export _PLANNER_PIPELINE_LIB_SIBLING_DIR="$SIB" PLUGIN_ROOT_SELF="$SIB"
    [ -n "$DR" ] && export DESIGN_ROOT="$DR"
    source "$LIB_DIR/planner-phase-prompts.sh"
    _planner_design_root'
}
rules_in() { # <sibling-dir|""> <DESIGN_ROOT|""> -> _planner_design_prompt_rules
  env -u DESIGN_ROOT HOME="$HOME" REPOS_ROOT="$REPOS_ROOT" LIB_DIR="$LIB_DIR" SIB="$1" DR="$2" bash -c '
    [ -n "$SIB" ] && export _PLANNER_PIPELINE_LIB_SIBLING_DIR="$SIB" PLUGIN_ROOT_SELF="$SIB"
    [ -n "$DR" ] && export DESIGN_ROOT="$DR"
    source "$LIB_DIR/planner-phase-prompts.sh"
    _planner_design_prompt_rules'
}
assert_not_contains() {
  if grep -qF -- "$3" <<<"$2"; then fail "$1 (present: $3)"; else pass "$1"; fi
}
NO_LIB="${TMP_ROOT}/no-such-lib"
ABS_NOTE='Write each design path relative to the design root, never as an absolute path.'

assert_eq "the lookup finds the sibling checkout's design-ref.sh" \
  "$(HOME="$HOME" LIB_DIR="$LIB_DIR" bash -c 'source "$LIB_DIR/planner-plugin-cache.sh"; cd "$(dirname "$(planner_pipeline_lib_path design-ref.sh)")" && pwd')" "$TAP_LIB_DIR"
assert_eq "the lookup returns 1 and prints nothing when no copy exists" \
  "$(HOME="$HOME" LIB_DIR="$LIB_DIR" _PLANNER_PIPELINE_LIB_SIBLING_DIR="$NO_LIB" PLUGIN_ROOT_SELF="$NO_LIB" bash -c 'source "$LIB_DIR/planner-plugin-cache.sh"; planner_pipeline_lib_path design-ref.sh; echo "rc=$?"')" "rc=1"

# CLAUDE.md still says `design/wireframes` (relative).
assert_eq "relative root: resolved under REPOS_ROOT" "$(root_in "" "")" "${REPOS_ROOT}/design/wireframes"
assert_eq "relative root: the same value as the pipeline" "$(root_in "" "")" "$(env -u DESIGN_ROOT REPOS_ROOT="$REPOS_ROOT" bash "${TAP_LIB_DIR}/design-ref.sh" root)"
R=$(rules_in "" "")
assert_contains "relative root: the prompt shows it relative" "$R" '(`DESIGN_ROOT` = `design/wireframes`)'
assert_not_contains "relative root: no host path in the prompt" "$R" "$REPOS_ROOT"
assert_contains "set root: design paths are never absolute" "$R" "$ABS_NOTE"

assert_eq "trailing slash: stripped" "$(root_in "" "design/wireframes/")" "${REPOS_ROOT}/design/wireframes"
assert_contains "trailing slash: shown without it" "$(rules_in "" "design/wireframes/")" '(`DESIGN_ROOT` = `design/wireframes`)'

assert_eq "absolute root under REPOS_ROOT: kept" "$(root_in "" "${REPOS_ROOT}/design")" "${REPOS_ROOT}/design"
R=$(rules_in "" "${REPOS_ROOT}/design")
assert_contains "absolute root under REPOS_ROOT: shown relative" "$R" '(`DESIGN_ROOT` = `design`)'
assert_not_contains "absolute root under REPOS_ROOT: no host path in the prompt" "$R" "${REPOS_ROOT}/design"
assert_contains "absolute root outside REPOS_ROOT: shown as declared" "$(rules_in "" "/srv/designs")" '(`DESIGN_ROOT` = `/srv/designs`)'

assert_eq "library missing: the unresolved CLAUDE.md value" "$(root_in "$NO_LIB" "")" "design/wireframes"
assert_eq "library missing: the unresolved env value" "$(root_in "$NO_LIB" "design/wireframes/")" "design/wireframes/"
assert_contains "library missing: the rule still blocks" "$(rules_in "$NO_LIB" "")" '(`DESIGN_ROOT` = `design/wireframes`)'

# workspace-claude-md: the fallback calls the pipeline's claude_md_setting
# when it is loaded. With no generated file the answer is the regex's.
root_in_cmf() { # <sibling-dir> -> _planner_design_root with claude-md-field.sh loaded
  env -u DESIGN_ROOT HOME="$HOME" REPOS_ROOT="$REPOS_ROOT" LIB_DIR="$LIB_DIR" TAP="$TAP_LIB_DIR" SIB="$1" bash -c '
    export _PLANNER_PIPELINE_LIB_SIBLING_DIR="$SIB" PLUGIN_ROOT_SELF="$SIB"
    source "$TAP/claude-md-field.sh"
    source "$LIB_DIR/planner-phase-prompts.sh"
    _planner_design_root'
}
mkdir -p "${REPOS_ROOT}/.ticket-auto" "${TMP_ROOT}/tickets/logs"
printf '%s\n' "${TMP_ROOT}/tickets/logs" >"${REPOS_ROOT}/.ticket-auto/log-dir"
printf '`DESIGN_ROOT` = `design/hand`\n' >"${TMP_ROOT}/tickets/CLAUDE.md"
assert_eq "fallback with the settings reader, no generated file: as before" "$(root_in_cmf "$NO_LIB")" "design/wireframes"
_gen_part='`DESIGN_ROOT` = `design/generated`
'
{
  printf '%s' "$_gen_part"
  printf '<!-- workspace-claude-md END inputs=%s text=%s -->\n' "$(printf 'a%.0s' $(seq 64))" \
    "$(printf '%s' "$_gen_part" | sha256sum | cut -d' ' -f1)"
} >"${TMP_ROOT}/tickets/CLAUDE.md"
assert_eq "fallback with the settings reader, generated file: its value" "$(root_in_cmf "$NO_LIB")" "design/generated"
assert_eq "fallback without the settings reader: the regex, as before" "$(root_in "$NO_LIB" "")" "design/wireframes"
assert_eq "design_ref_root found, generated file: its value, resolved" "$(root_in "" "")" "${REPOS_ROOT}/design/generated"
rm -rf "${REPOS_ROOT}/.ticket-auto/log-dir" "${TMP_ROOT}/tickets"

UNSET_RULE='This project declares no `DESIGN_ROOT`. Still write `## Design reference` when the idea, intent or discovery names a design (wireframe, mockup, prototype) for a screen; otherwise leave it out (Refinement only warns, `DESIGN_REF_MISSING`).'
mv "${REPOS_ROOT}/CLAUDE.md" "${REPOS_ROOT}/CLAUDE.md.off"
assert_eq "unset root: prints nothing" "$(root_in "" "")" ""
assert_eq "unset root: the rule is unchanged" "$(rules_in "" "")" "$UNSET_RULE"
assert_eq "unset root, library missing: prints nothing" "$(root_in "$NO_LIB" "")" ""
assert_eq "unset root, library missing: the rule is unchanged" "$(rules_in "$NO_LIB" "")" "$UNSET_RULE"
mv "${REPOS_ROOT}/CLAUDE.md.off" "${REPOS_ROOT}/CLAUDE.md"

echo "--- 4. the ui-foundation tokens reach no ticket (planner-ui-foundation) ---"
# The fixture group 3's Crosscheck family also runs on: one foundation spec
# (app-shell) and two UI specs that wait for it.
# LIB_DIR, not SCRIPT_DIR: sourcing planned-ticket-body-check.sh resets SCRIPT_DIR.
UIF_DIR="${LIB_DIR}/tests/fixtures/crosscheck/ui-foundation-clean/specs"
source "${LIB_DIR}/planner-body-template.sh"
source "${LIB_DIR}/planner-crosscheck-body.sh"
source "${TAP_LIB_DIR}/verify-mode.sh"
set +e
with_dir="${TMP_ROOT}/uif-with"
without_dir="${TMP_ROOT}/uif-without"
mkdir -p "$with_dir" "$without_dir"
cp "$UIF_DIR"/*.md "$with_dir/"
cp "$UIF_DIR"/*.md "$without_dir/"
# with: app-shell keeps `ui-foundation`, order-list gains `ui-foundation:existing`
# (bare and backticked forms). without: neither token anywhere.
sed -i 's/^feature, blocked-by:app-shell$/feature, `ui-foundation:existing`, blocked-by:app-shell/' "$with_dir/order-list.md"
sed -i 's/^chore, ui-foundation$/chore/' "$without_dir/app-shell.md"
assert_contains "fixture: app-shell carries the bare token" "$(cat "$with_dir/app-shell.md")" $'## Labels\nchore, ui-foundation'
assert_contains "fixture: order-list carries the existing token" "$(cat "$with_dir/order-list.md")" 'feature, `ui-foundation:existing`, blocked-by:app-shell'
if grep -q 'ui-foundation' "$without_dir"/*.md; then fail "fixture: the plain copy has no token"; else pass "fixture: the plain copy has no token"; fi
UIF_CTX=$(planner_context_generate '{"Schema-Version":1,"Initiative":"INIT-TEST","Epic":"EPIC-1","Confidence":0.9,"Strategy":"Balanced","Decision":"One theme, one shell","Affected Services":"web","Target Symbols":"AppShell:web/src/layout/AppShell.tsx","Pre-approved":true,"Generated":"2026-12-03T00:00:00Z","Regenerate":false,"Kind":"enabler","Enables":["O1"]}')
for entry in app-shell:chore order-list:feature; do
  slug="${entry%%:*}"
  want_type="${entry##*:}"
  assert_eq "${slug}: TicketGen type with the token" "$(planner_ticketgen_spec_type "$with_dir/${slug}.md" 2>/dev/null)" "$want_type"
  assert_eq "${slug}: body-template type with the token" "$(planner_body_spec_type "$with_dir/${slug}.md")" "$want_type"
  assert_eq "${slug}: same dependency list" "$(planner_ticketgen_spec_deps "$with_dir/${slug}.md" "$with_dir")" "$(planner_ticketgen_spec_deps "$without_dir/${slug}.md" "$without_dir")"
  b_with=$(planner_ticket_body_compose "$with_dir/${slug}.md" "$UIF_CTX" 2>/dev/null)
  b_without=$(planner_ticket_body_compose "$without_dir/${slug}.md" "$UIF_CTX" 2>/dev/null)
  if [ -n "$b_with" ] && [ "$b_with" = "$b_without" ]; then
    pass "${slug}: the composed body is byte-identical"
  else
    fail "${slug}: the composed body is byte-identical"
  fi
  assert_not_contains "${slug}: the token is not in the body" "$b_with" 'ui-foundation'
done
assert_eq "app-shell: no dependency" "$(planner_ticketgen_spec_deps "$with_dir/app-shell.md" "$with_dir")" ""
assert_eq "order-list: waits for app-shell only" "$(planner_ticketgen_spec_deps "$with_dir/order-list.md" "$with_dir")" "app-shell"
assert_eq "order-detail: a direct edge to app-shell" "$(planner_ticketgen_spec_deps "$with_dir/order-detail.md" "$with_dir" | head -1)" "app-shell"

echo "--- 5. a foundation spec of the stated shape passes the gates ---"
FND="${UIF_DIR}/app-shell.md"
assert_eq "shape: type chore" "$(planner_body_spec_type "$FND")" "chore"
assert_eq "shape: verify mode build-only" "$(planner_body_verify_mode "$FND")" "build-only"
if grep -q '^## Navigation Path' "$FND"; then fail "shape: no Navigation Path"; else pass "shape: no Navigation Path"; fi
if grep -q '^## Design reference' "$FND"; then fail "shape: no Design reference"; else pass "shape: no Design reference"; fi
if grep -q '^## Errors and Edge Cases' "$FND"; then fail "shape: no Errors and Edge Cases"; else pass "shape: no Errors and Edge Cases"; fi
assert_eq "shape: Kind enabler with Enables" "$(planner_ticketgen_signals "$FND" | jq -c '[.Kind, .Serves, .Enables]')" '["enabler",[],["O1"]]'
assert_eq "shape: Writes is None." "$(planner_body_section "$FND" "writes" | awk 'NF { print; exit }')" "None."
assert_eq "shape: Reads is None." "$(planner_body_section "$FND" "reads" | awk 'NF { print; exit }')" "None."
assert_eq "Crosscheck body family: no finding" "$(planner_crosscheck_body_one "$FND")" ""
FND_BODY_FILE="${TMP_ROOT}/app-shell.body.md"
planner_ticket_body_compose "$FND" "$UIF_CTX" >"$FND_BODY_FILE" 2>/dev/null
FND_BODY=$(cat "$FND_BODY_FILE")
assert_eq "the pipeline classifies the body as declared" "$(verify_mode_shape "$FND_BODY")" "build-only"
rc=0
check_planned_body "UIF-1" "chore" "$FND_BODY" "false" || rc=$?
assert_eq "planned body check: complete" "${rc} ${BODY_CHECK_MISSING}" "0 "
rc=0
planner_validate_ticket "$FND_BODY" true chore 2>/dev/null || rc=$?
assert_eq "planner_validate_ticket (Planner Context + body sections)" "$rc" "0"
# Refinement's own switches, then every ticket-body-v2 switch as well.
rc=0
DOR_STRICT_TEST_DATA=true DOR_STRICT_VPLAN=true \
  check_ticket_ready "UIF-1" --body "$FND_BODY_FILE" --type chore --no-fetch || rc=$?
assert_eq "strict DoR (Refinement): ready, nothing missing" "${rc} ${DOR_STATUS} ${DOR_MISSING}" "0 ready []"
for code in NAV_PATH_MISSING DESIGN_REF_MISSING EDGE_CASES_MISSING VERIFY_MODE_INVALID TEST_USER_MISSING; do
  assert_not_contains "strict DoR (Refinement): no ${code}" "${DOR_MISSING} ${DOR_ADVISORY}" "$code"
done
rc=0
DOR_STRICT_TEST_DATA=true DOR_STRICT_VPLAN=true DOR_STRICT_VERIFY_MODE=true DOR_STRICT_EDGE_CASES=true \
  DOR_STRICT_AC_SHAPE=true DOR_STRICT_SCOPE_FILES=true DESIGN_ROOT=design \
  check_ticket_ready "UIF-1" --body "$FND_BODY_FILE" --type chore --no-fetch || rc=$?
assert_eq "every strict switch and a DESIGN_ROOT: ready, nothing missing" "${rc} ${DOR_STATUS} ${DOR_MISSING}" "0 ready []"

echo "--- 6. the Specify prompt states the foundation rule ---"
P=$(planner_prompt_specify "INIT-TEST" "an idea" "${REPOS_ROOT}/.ticket-auto/initiatives/INIT-TEST")
DR_BULLET=$(awk '/^- \*\*Design reference \(UI specs, GitHub #858\)\*\*/ { on = 1 } on && /^- \*\*Labels line\*\*/ { exit } on { print }' <<<"$P")
assert_contains "the rule is inside the Design reference bullet" "$DR_BULLET" '**UI foundation.**'
assert_contains "condition: no created ticket, two or more UI specs" "$DR_BULLET" 'no spec has a created ticket yet and two or more'
assert_contains "the foundation token" "$DR_BULLET" 'the bare token `ui-foundation` on its `## Labels` line'
assert_contains "the existing token" "$DR_BULLET" '`ui-foundation:existing` on the `## Labels` line of one UI spec'
assert_contains "existing: says where the parts are" "$DR_BULLET" "name where they are in that spec's Description"
assert_contains "what the foundation owns" "$DR_BULLET" 'owns the theme, the shared components and the layout shell'
assert_contains "every UI spec waits for it directly" "$DR_BULLET" 'carries a direct `blocked-by:<its slug>`'
assert_contains "shape: chore, enabler, Enables" "$DR_BULLET" 'type `chore`, `Kind: enabler` with `Enables`'
assert_contains "shape: no Navigation Path" "$DR_BULLET" 'no `## Navigation Path`'
assert_contains "shape: the verify mode" "$DR_BULLET" '`**Verify mode:** build-only`'
assert_contains "shape: Test User" "$DR_BULLET" '`## Test User`'
assert_contains "shape: Writes and Reads" "$DR_BULLET" '`## Writes` and `## Reads`'
assert_contains "shape: depends on no other spec" "$DR_BULLET" 'no `blocked-by`'
assert_eq "no inserted line starts a Labels line bullet" "$(grep -c '^- \*\*Labels line\*\*' <<<"$P")" "1"
if [[ "$P" == *$'`UI_FOUNDATION_DUPLICATE`, `UI_FOUNDATION_NOT_BLOCKING`).\n- **Labels line**'* ]]; then
  pass "the Labels line bullet follows the rule directly"
else
  fail "the Labels line bullet follows the rule directly"
fi

echo
echo "test-planner-design-reference.sh: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
