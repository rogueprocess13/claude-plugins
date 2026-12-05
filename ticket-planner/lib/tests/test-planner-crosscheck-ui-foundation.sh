#!/usr/bin/env bash
# test-planner-crosscheck-ui-foundation.sh — the Crosscheck UI foundation
# family (planner-ui-foundation-and-design-map): one case per scenario of
# specs/planner-ui-foundation that belongs to the family. UI_FOUNDATION_MISSING,
# UI_FOUNDATION_DUPLICATE and UI_FOUNDATION_NOT_BLOCKING are warn-level, read
# whole tokens from the Labels line, count only UI specs, and stay silent once
# a ticket is created.
#
# Run: bash ticket-planner/lib/tests/test-planner-crosscheck-ui-foundation.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."
TEST_SCRIPT_DIR="$SCRIPT_DIR"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT
export REPOS_ROOT="${TMPDIR}/repos"
mkdir -p "$REPOS_ROOT"
# No installed plugin cache and no synced skills lib: the pipeline library
# resolves to this checkout.
export HOME="${TMPDIR}/home"
mkdir -p "$HOME"

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-router.sh"
source "${LIB_DIR}/planner-crosscheck.sh"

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
assert_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$3', got '$2'"; fi
}
assert_contains() {
  case "$2" in
  *"$3"*) pass "$1" ;;
  *) fail "$1" "missing '$3' in: $2" ;;
  esac
}
assert_not_contains() {
  case "$2" in
  *"$3"*) fail "$1" "unexpected '$3' in: $2" ;;
  *) pass "$1" ;;
  esac
}
count() { grep -c -- "$1" <<<"$2" || true; }

N=0
# new_init — a fresh initiative; sets INIT and SPECS.
new_init() {
  N=$((N + 1))
  INIT="INIT-UIF-${N}"
  planner_state_init "$INIT" "an idea" >/dev/null
  SPECS="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}/artifacts/specs"
  mkdir -p "$SPECS"
}

# mk_spec <slug> <labels line> <nav: nav|nonav> <scope: fe|be|none>
mk_spec() {
  local slug="$1" labels="$2" nav="$3" scope="$4"
  {
    printf '# Spec: %s\n\n## Title\n%s\n\n## Labels\n%s\n\n## Description\n\nText.\n\n' "$slug" "$slug" "$labels"
    case "$scope" in
    fe) printf '## Scope\n\n| Layer | Service | Area |\n| ----- | ------- | ---- |\n| FE    | web     | `web/src/%s.tsx` |\n\n' "$slug" ;;
    be) printf '## Scope\n\n| Layer | Service | Area |\n| ----- | ------- | ---- |\n| BE    | api     | `api/src/%s.py` |\n\n' "$slug" ;;
    esac
    if [ "$nav" = nav ]; then
      printf '## Navigation Path\n\n1. Sign in.\n2. Open **%s**.\n\n' "$slug"
    fi
    printf '## Reads\n\n| Key | Source |\n|-----|--------|\n| `user.id` | framework:auth_user |\n'
  } >"${SPECS}/${slug}.md"
}

run() { planner_crosscheck_ui_foundation "$INIT"; }

echo "--- registration ---"
for code in UI_FOUNDATION_MISSING UI_FOUNDATION_DUPLICATE UI_FOUNDATION_NOT_BLOCKING; do
  assert_eq "${code} is a warn code" "$(_planner_crosscheck_is_warn_code "$code" && echo yes)" "yes"
  assert_not_contains "${code} is not a unit check" " ${PLANNER_CROSSCHECK_UNIT_CHECKS:-} " "$code"
  assert_not_contains "${code} is not a per-instance code" "${PLANNER_CROSSCHECK_INSTANCE_CODES:-}" "$code"
done
assert_contains "the orchestrator runs the family" "$(declare -f planner_crosscheck_run)" "planner_crosscheck_ui_foundation"

echo "--- SCRIPT_DIR survives (first load of the pipeline library) ---"
new_init
mk_spec page-a "feature" nav fe
mk_spec page-b "feature" nav fe
mk_spec page-c "feature" nav fe
assert_eq "pipeline library not loaded yet" "$(declare -f _scope_is_backend_only >/dev/null 2>&1 && echo loaded || echo no)" "no"
SCRIPT_DIR="/caller/own/dir"
out=$(run)
planner_crosscheck_ui_foundation "$INIT" >/dev/null
assert_eq "SCRIPT_DIR unchanged after the family ran" "$SCRIPT_DIR" "/caller/own/dir"
assert_eq "pipeline library loaded by the family" "$(declare -f _scope_is_backend_only >/dev/null 2>&1 && echo loaded || echo no)" "loaded"
SCRIPT_DIR="$TEST_SCRIPT_DIR"

echo "--- three UI specs, no answer ---"
assert_eq "one finding" "$(grep -c . <<<"$out")" "1"
assert_contains "UI_FOUNDATION_MISSING names the UI specs" "$out" \
  "planner-crosscheck-ui-foundation: UI_FOUNDATION_MISSING 3 UI specs (page-a, page-b, page-c)"
planner_crosscheck_ui_foundation "$INIT" >/dev/null
assert_eq "always returns 0" "$?" "0"

echo "--- an unset SCRIPT_DIR stays unset ---"
out=$(bash -c '
  export REPOS_ROOT="$1" HOME="$2"
  source "$3/planner-crosscheck-ui-foundation.sh"
  unset SCRIPT_DIR
  planner_crosscheck_ui_foundation "$4" >/dev/null
  echo "set=${SCRIPT_DIR+yes}"
  planner_crosscheck_ui_foundation "$4"
' _ "$REPOS_ROOT" "$HOME" "$LIB_DIR" "$INIT" 2>&1)
assert_contains "SCRIPT_DIR not created by the family" "$out" "set="
assert_not_contains "SCRIPT_DIR not created by the family (no value)" "$out" "set=yes"
assert_contains "the family runs when sourced on its own" "$out" "UI_FOUNDATION_MISSING 3 UI specs"

echo "--- backend spec with a navigation path ---"
new_init
mk_spec page-a "feature" nav fe
mk_spec admin-job "feature" nav be
assert_eq "one UI spec + one BE spec with a Navigation Path: nothing" "$(run)" ""
mk_spec page-b "feature" nav fe
out=$(run)
assert_contains "the BE spec is not counted" "$out" "UI_FOUNDATION_MISSING 2 UI specs (page-a, page-b)"
assert_not_contains "the BE spec is not named" "$out" "admin-job"

echo "--- no Scope table ---"
new_init
mk_spec page-a "feature" nav fe
mk_spec page-b "feature" nav none
out=$(run)
assert_contains "a Navigation Path with no Scope table is a UI spec" "$out" "UI_FOUNDATION_MISSING 2 UI specs (page-a, page-b)"

echo "--- a spec with no Navigation Path is not a UI spec ---"
new_init
mk_spec page-a "feature" nav fe
mk_spec widget "feature" nonav fe
assert_eq "FE Scope alone does not count" "$(run)" ""
printf '# Spec: fenced\n\n## Labels\nfeature\n\n## Scope\n\n| Layer | Service | Area |\n| --- | --- | --- |\n| FE | web | `a.tsx` |\n\n```\n## Navigation Path\n```\n' >"${SPECS}/fenced.md"
assert_eq "a fenced Navigation Path heading does not count" "$(run)" ""

echo "--- token on a synthesized test-data spec; INDEX.md ---"
new_init
mk_spec page-a "feature" nav fe
mk_spec page-b "feature" nav fe
mk_spec page-a-test-data "chore, ui-foundation" nav fe
sed -i '1i <!-- planner:testdata-synth v1 -->' "${SPECS}/page-a-test-data.md"
printf '# Index\n\n## Labels\nchore, ui-foundation, ui-foundation:existing\n\n## Navigation Path\n\n1. x\n' >"${SPECS}/INDEX.md"
out=$(run)
assert_eq "one finding" "$(grep -c . <<<"$out")" "1"
assert_contains "the synthesized spec is not a foundation and not a UI spec" "$out" "UI_FOUNDATION_MISSING 2 UI specs (page-a, page-b)"

echo "--- one UI spec ---"
new_init
mk_spec page-a "feature" nav fe
mk_spec api-a "feature" nonav be
assert_eq "one UI spec, neither token: nothing" "$(run)" ""

echo "--- foundation plus one UI spec ---"
new_init
mk_spec app-shell "chore, ui-foundation" nonav fe
mk_spec page-a "feature, blocked-by:app-shell" nav fe
assert_eq "blocked by the foundation: nothing" "$(run)" ""
mk_spec page-a "feature" nav fe
assert_eq "not blocked by the foundation: nothing" "$(run)" ""

echo "--- existing foundation stated ---"
new_init
mk_spec page-a "feature, ui-foundation:existing" nav fe
mk_spec page-b "feature" nav fe
mk_spec page-c "feature, blocked-by:page-b" nav fe
assert_eq "three UI specs, one carries ui-foundation:existing: nothing" "$(run)" ""
mk_spec page-a 'feature, `ui-foundation:existing`' nav fe
assert_eq "a backticked token reads the same" "$(run)" ""
assert_eq "ui-foundation:existing is never read as ui-foundation" \
  "$(_planner_xuf_has_token "${SPECS}/page-a.md" "ui-foundation" && echo marked || echo no)" "no"
mk_spec page-a "feature, ui-foundation:existing-later" nav fe
assert_contains "a longer token is not the existing statement" "$(run)" "UI_FOUNDATION_MISSING 3 UI specs"

echo "--- two marked specs ---"
new_init
mk_spec app-shell "chore, ui-foundation" nonav fe
mk_spec theme "chore,ui-foundation" nonav fe
mk_spec page-a "feature, blocked-by:app-shell" nav fe
mk_spec page-b "feature" nav fe
out=$(run)
assert_eq "one finding" "$(grep -c . <<<"$out")" "1"
assert_contains "UI_FOUNDATION_DUPLICATE names both slugs" "$out" \
  "UI_FOUNDATION_DUPLICATE more than one foundation answer — ui-foundation on app-shell, theme"
assert_not_contains "no UI_FOUNDATION_NOT_BLOCKING with a duplicate" "$out" "UI_FOUNDATION_NOT_BLOCKING"

echo "--- marked spec and existing statement ---"
new_init
mk_spec app-shell "chore, ui-foundation" nonav fe
mk_spec page-a "feature, ui-foundation:existing, blocked-by:app-shell" nav fe
mk_spec page-b "feature" nav fe
out=$(run)
assert_eq "one finding" "$(grep -c . <<<"$out")" "1"
assert_contains "UI_FOUNDATION_DUPLICATE names the marked spec" "$out" "ui-foundation on app-shell"
assert_contains "UI_FOUNDATION_DUPLICATE names the existing statement" "$out" "ui-foundation:existing on page-a"
assert_not_contains "no UI_FOUNDATION_NOT_BLOCKING with an existing statement" "$out" "UI_FOUNDATION_NOT_BLOCKING"

echo "--- direct edge present ---"
new_init
mk_spec app-shell "chore, ui-foundation" nonav fe
mk_spec page-a "feature, blocked-by:app-shell" nav fe
mk_spec page-b 'feature, `blocked-by:app`' nav fe
mk_spec page-c "feature, blocked-by:page-a, blocked-by:app-shell" nav fe
assert_eq "full slug, unambiguous prefix, second token: nothing" "$(run)" ""

echo "--- only a transitive edge ---"
new_init
mk_spec app-shell "chore, ui-foundation" nonav fe
mk_spec page-a "feature, blocked-by:app-shell" nav fe
mk_spec page-b "feature, blocked-by:page-a" nav fe
out=$(run)
assert_eq "one finding" "$(grep -c . <<<"$out")" "1"
assert_contains "UI_FOUNDATION_NOT_BLOCKING names the spec with no direct edge" "$out" \
  "planner-crosscheck-ui-foundation: UI_FOUNDATION_NOT_BLOCKING page-b has no direct blocked-by:app-shell"
mk_spec page-c "feature" nav fe
assert_eq "one finding per UI spec" "$(count UI_FOUNDATION_NOT_BLOCKING "$(run)")" "2"

echo "--- ambiguous prefix ---"
new_init
mk_spec shell-base "chore, ui-foundation" nonav fe
mk_spec shell-extra "chore" nonav be
mk_spec page-a "feature, blocked-by:shell-base" nav fe
mk_spec page-b "feature, blocked-by:shell" nav fe
out=$(run)
assert_eq "one finding" "$(grep -c . <<<"$out")" "1"
assert_contains "a prefix of two slugs does not count" "$out" "UI_FOUNDATION_NOT_BLOCKING page-b has no direct blocked-by:shell-base"

echo "--- re-plan after tickets exist ---"
new_init
mk_spec page-a "feature" nav fe
mk_spec page-b "feature" nav fe
mk_spec page-c "feature" nav fe
mk_spec api-a "feature" nonav be
assert_contains "before any ticket: the finding" "$(run)" "UI_FOUNDATION_MISSING"
mkdir -p "${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}/.intents"
printf '{"entity_key":"ticket-api-a","status":"intent"}\n' >"${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}/.intents/ticket-api-a.json"
assert_contains "an intent never marked created does not silence it" "$(run)" "UI_FOUNDATION_MISSING"
printf '{"entity_key":"ticket-api-a","status":"created","linear_id":"ABC-1"}\n' >"${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}/.intents/ticket-api-a.json"
assert_eq "one spec has a created ticket: nothing" "$(run)" ""

echo "--- pipeline library missing ---"
new_init
mk_spec page-a "feature" nav fe
mk_spec page-b "feature" nav fe
mk_spec page-c "feature" nav fe
out=$(bash -c '
  export REPOS_ROOT="$1" HOME="$2"
  source "$3/planner-crosscheck-ui-foundation.sh"
  export _PLANNER_PIPELINE_LIB_SIBLING_DIR="$1/no-such-dir" PLUGIN_ROOT_SELF="$1/no-such-dir"
  planner_crosscheck_ui_foundation "$4"
  echo "rc=$?"
' _ "$REPOS_ROOT" "$HOME" "$LIB_DIR" "$INIT" 2>&1)
assert_eq "no finding, rc 0" "$out" "rc=0"
log=$(planner_state_log "$INIT")
assert_eq "one warn line" "$(grep -c '|META|ui-foundation|warn|' "$log")" "1"
assert_contains "the warn line names the missing file" "$(grep '|META|ui-foundation|warn|' "$log")" \
  "planned-ticket-body-check.sh not found"
assert_contains "the warn line says the check did not run" "$(grep '|META|ui-foundation|warn|' "$log")" "did not run"
assert_eq "not written as a Crosscheck finding" "$(grep -c '|META|crosscheck|' "$log")" "0"
# Fewer than two specs with a Navigation Path: the library is never needed.
new_init
mk_spec page-a "feature" nav fe
out=$(bash -c '
  export REPOS_ROOT="$1" HOME="$2"
  source "$3/planner-crosscheck-ui-foundation.sh"
  export _PLANNER_PIPELINE_LIB_SIBLING_DIR="$1/no-such-dir" PLUGIN_ROOT_SELF="$1/no-such-dir"
  planner_crosscheck_ui_foundation "$4"
' _ "$REPOS_ROOT" "$HOME" "$LIB_DIR" "$INIT" 2>&1)
assert_eq "one UI spec, library missing: no output" "$out" ""
assert_eq "one UI spec, library missing: no warn line" "$(grep -c '|META|ui-foundation|warn|' "$(planner_state_log "$INIT")")" "0"

echo "--- findings do not halt (full Crosscheck run) ---"
FIX="${LIB_DIR}/tests/fixtures/crosscheck"
run_fixture() {
  local name="$1" contract
  new_init
  cp "${FIX}/${name}/specs/"*.md "$SPECS/"
  for contract in ticket-body-v2 spec-ownership-v1; do
    planner_state_write "$INIT" META contract start "$contract" >/dev/null 2>&1
  done
  planner_specify_result_write "$INIT" >/dev/null
  planner_crosscheck_run "$INIT" >/dev/null 2>&1
  RUN_RC=$?
  LOG=$(planner_state_log "$INIT")
}
run_fixture ui-foundation-missing
assert_eq "the phase passes" "$RUN_RC" "0"
assert_eq "blocking count 0" "$(grep -c '|META|crosscheck|fail|' "$LOG")" "0"
assert_eq "one warn line" "$(grep -c '|META|crosscheck|warn|' "$LOG")" "1"
assert_contains "logged as META|crosscheck|warn" "$(cat "$LOG")" "|META|crosscheck|warn|info UI_FOUNDATION_MISSING 2 UI specs (order-detail, order-list)"
assert_contains "the phase result line is done" "$(grep '|Crosscheck|check|done|' "$LOG")" "clean (1 warn, 0 accepted)"
assert_contains "the status summary counts it as warn" "$(planner_crosscheck_findings_summary "$INIT")" "1 warn UI_FOUNDATION_MISSING"

run_fixture ui-foundation-not-blocking
assert_eq "not-blocking: the phase passes" "$RUN_RC" "0"
assert_contains "not-blocking: logged as warn" "$(cat "$LOG")" "|META|crosscheck|warn|info UI_FOUNDATION_NOT_BLOCKING order-detail"
run_fixture ui-foundation-duplicate
assert_eq "duplicate: the phase passes" "$RUN_RC" "0"
assert_contains "duplicate: logged as warn" "$(cat "$LOG")" "|META|crosscheck|warn|info UI_FOUNDATION_DUPLICATE"
run_fixture ui-foundation-clean
assert_eq "clean: no warn" "$(grep -c '|META|crosscheck|warn|' "$LOG")" "0"

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
