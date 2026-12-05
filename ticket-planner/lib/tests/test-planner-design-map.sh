#!/usr/bin/env bash
# test-planner-design-map.sh — the design map (planner-ui-foundation-and-design-map
# D9): one case per scenario of specs/planner-design-map that is about the map.
# Bash builds one table row per UI spec (screen, design files, spec, ticket),
# writes it as a marked block of specs/INDEX.md that lives beside the test-data
# block, never deletes INDEX.md, and writes nothing when the pipeline library
# is missing.
#
# Run: bash ticket-planner/lib/tests/test-planner-design-map.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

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
source "${LIB_DIR}/planner-testdata-synth.sh"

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

BEGIN_M='<!-- planner:design-map begin -->'
END_M='<!-- planner:design-map end -->'

N=0
# new_init — a fresh initiative; sets INIT, IDIR and SPECS.
new_init() {
  N=$((N + 1))
  INIT="INIT-DMAP-${N}"
  planner_state_init "$INIT" "an idea" >/dev/null
  IDIR="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}"
  SPECS="${IDIR}/artifacts/specs"
  mkdir -p "$SPECS"
}

# mk_spec <slug> <scope: fe|be> <last nav step, or nonav> [<design section body>]
mk_spec() {
  local slug="$1" scope="$2" step="$3" design="${4:-}"
  {
    printf '# Spec: %s\n\n## Title\n%s\n\n## Labels\nfeature\n\n## Description\n\nText.\n\n' "$slug" "$slug"
    case "$scope" in
    fe) printf '## Scope\n\n| Layer | Service | Area |\n| ----- | ------- | ---- |\n| FE    | web     | `web/src/%s.tsx` |\n\n' "$slug" ;;
    be) printf '## Scope\n\n| Layer | Service | Area |\n| ----- | ------- | ---- |\n| BE    | api     | `api/src/%s.py` |\n\n' "$slug" ;;
    esac
    if [ "$step" != nonav ]; then
      printf '## Navigation Path\n\n1. Sign in.\n2. %s\n\n' "$step"
    fi
    if [ -n "$design" ]; then
      printf '## Design reference\n\n%s\n\n' "$design"
    fi
    printf '## Reads\n\n| Key | Source |\n|-----|--------|\n| `user.id` | framework:auth_user |\n'
  } >"${SPECS}/${slug}.md"
}

# design <files as written on the **Design:** line> — a valid section body.
design() {
  printf '**Design:** %s\n\n| Region | Decision |\n| ------ | -------- |\n| Header | match |\n' "$1"
}

# rows — the table, built in a subshell as the two callers do.
rows() { (planner_design_map_rows "$INIT" "$SPECS"); }
# row <slug> — the table row of one spec.
row() { rows | awk -F' [|] ' -v s="$1" '$3 == s'; }
warns() { grep -c '|META|design-map|warn|' "${IDIR}/state.log" || true; }
# created <slug> <id> — a created ticket intent.
created() {
  mkdir -p "${IDIR}/.intents"
  jq -nc --arg k "ticket-$1" --arg id "$2" \
    '{entity_key: $k, linear_id: $id, created_at: "2026-01-01T00:00:00Z", status: "created"}' \
    >"${IDIR}/.intents/ticket-$1.json"
}

echo "--- spec with a design file ---"
new_init
mk_spec order-list fe 'Open **Orders** in the header.' "$(design '`order-list.png`')"
out=$(rows)
assert_eq "header row" "$(sed -n 1p <<<"$out")" "| Screen | Design | Spec | Ticket |"
assert_eq "one data row" "$(grep -c . <<<"$out")" "3"
assert_eq "row: last step, file, slug, no ticket" "$(row order-list)" \
  "| Open **Orders** in the header. | order-list.png | order-list | - |"

echo "--- spec with no design reference; an invalid one ---"
new_init
mk_spec plain fe 'Open the plain page.'
mk_spec broken fe 'Open the broken page.' '**Design:** `broken.png`'
assert_eq "no section: missing" "$(row plain)" "| Open the plain page. | missing | plain | - |"
assert_eq "no Region rows (invalid): missing" "$(row broken)" "| Open the broken page. | missing | broken | - |"

echo "--- design stated as none ---"
new_init
mk_spec later fe 'Open the later page.' '**Design:** none — no wireframe yet'
assert_eq "none with the reason" "$(row later)" "| Open the later page. | none — no wireframe yet | later | - |"

echo "--- which specs get a row; sorted by slug ---"
new_init
mk_spec zeta fe 'Open zeta.' "$(design '`zeta.png`')"
mk_spec alpha fe 'Open alpha.' "$(design '`alpha.png`, `alpha-empty.png`')"
mk_spec backend be 'Call the endpoint.'
mk_spec nonav fe nonav "$(design '`nonav.png`')"
mk_spec shell fe 'Open the shell.'
sed -i 's/^feature$/chore, ui-foundation/' "${SPECS}/shell.md"
printf '# Index\n' >"${SPECS}/INDEX.md"
out=$(rows)
assert_eq "two rows" "$(grep -c '^| Open' <<<"$out")" "2"
assert_eq "sorted by slug" "$(awk -F' [|] ' 'NR > 2 { print $3 }' <<<"$out" | paste -sd, -)" "alpha,zeta"
assert_contains "two files in one cell" "$out" "| alpha.png, alpha-empty.png | alpha |"
assert_not_contains "backend-only spec has no row" "$out" "backend"
assert_not_contains "spec with no Navigation Path has no row" "$out" "nonav"
assert_not_contains "the foundation spec has no row" "$out" "shell"

echo "--- two specs, one file; three specs ---"
new_init
mk_spec list fe 'Open the list.' "$(design '`orders.png`')"
mk_spec detail fe 'Open the detail.' "$(design '`orders.png`')"
assert_contains "list names detail" "$(row list)" "| orders.png (also: detail) | list |"
assert_contains "detail names list" "$(row detail)" "| orders.png (also: list) | detail |"
mk_spec edit fe 'Open the edit form.' "$(design '`orders.png`, `edit.png`')"
assert_contains "three specs: the others, sorted" "$(row list)" "| orders.png (also: detail, edit) | list |"
assert_contains "three specs: the middle one" "$(row edit)" "| orders.png (also: detail, list), edit.png | edit |"
assert_not_contains "a file one spec names is not marked" "$(row edit)" "edit.png (also"

echo "--- label: pipe escaped, cut at 80 characters ---"
new_init
mk_spec piped fe 'Choose A | B in the menu.' "$(design '`piped.png`')"
long=$(printf 'x%.0s' $(seq 1 120))
mk_spec longlabel fe "$long" "$(design '`long.png`')"
assert_eq "pipe escaped, still four cells" "$(row piped)" '| Choose A \| B in the menu. | piped.png | piped | - |'
label=$(row longlabel | awk -F' [|] ' '{ sub(/^[|] /, "", $1); print $1 }')
assert_eq "label is 80 characters" "${#label}" "80"

echo "--- no absolute path, even with an absolute DESIGN_ROOT ---"
new_init
mkdir -p "${REPOS_ROOT}/design"
mk_spec rel fe 'Open rel.' "$(design '`screens/rel.png`')"
mk_spec abs fe 'Open abs.' "$(design "\`${REPOS_ROOT}/design/abs.png\`")"
out=$(DESIGN_ROOT="${REPOS_ROOT}/design" rows)
assert_not_contains "no REPOS_ROOT in the table" "$out" "$REPOS_ROOT"
assert_contains "relative file kept as written" "$out" "| screens/rel.png | rel |"
assert_contains "a file written as an absolute path is missing" "$out" "| Open abs. | missing | abs |"
DESIGN_ROOT="${REPOS_ROOT}/design" planner_design_map_update "$INIT" "$SPECS"
assert_not_contains "no REPOS_ROOT in INDEX.md" "$(cat "${SPECS}/INDEX.md")" "$REPOS_ROOT"

echo "--- the block in INDEX.md; second run ---"
new_init
mk_spec order-list fe 'Open the list.' "$(design '`order-list.png`')"
printf '# Index\n\n- order-list\n' >"${SPECS}/INDEX.md"
planner_design_map_update "$INIT" "$SPECS"
assert_eq "update returns 0" "$?" "0"
idx=$(cat "${SPECS}/INDEX.md")
assert_eq "Specify's lines kept, one blank line, then the block" "$(sed -n 1,5p <<<"$idx")" \
  "$(printf '# Index\n\n- order-list\n\n%s' "$BEGIN_M")"
assert_eq "block ends the file" "$(tail -1 <<<"$idx")" "$END_M"
assert_contains "block holds the rows" "$idx" "$(rows)"
assert_eq "no temp file left" "$(find "$SPECS" -name 'INDEX.md.*' | wc -l | tr -d ' ')" "0"
cp "${SPECS}/INDEX.md" "${TMPDIR}/index.first"
ino=$(stat -c %i "${SPECS}/INDEX.md")
planner_design_map_update "$INIT" "$SPECS"
if cmp -s "${SPECS}/INDEX.md" "${TMPDIR}/index.first"; then pass "second run: byte-identical"; else fail "second run" "INDEX.md changed"; fi
assert_eq "second run: file not replaced" "$(stat -c %i "${SPECS}/INDEX.md")" "$ino"
# A changed spec changes only the block.
mk_spec order-list fe 'Open the list.' "$(design '`order-list-v2.png`')"
planner_design_map_update "$INIT" "$SPECS"
idx=$(cat "${SPECS}/INDEX.md")
assert_contains "changed spec: new row" "$idx" "order-list-v2.png"
assert_eq "changed spec: one block" "$(grep -cxF -- "$BEGIN_M" <<<"$idx")" "1"
assert_eq "changed spec: the rest kept" "$(sed -n 1,3p <<<"$idx")" "$(printf '# Index\n\n- order-list')"
# No INDEX.md yet: the block is the file.
new_init
mk_spec solo fe 'Open solo.' "$(design '`solo.png`')"
planner_design_map_update "$INIT" "$SPECS"
assert_eq "no INDEX.md: created, block first" "$(sed -n 1p "${SPECS}/INDEX.md")" "$BEGIN_M"

echo "--- test-data block present, then the map ---"
new_init
mk_spec order-list fe 'Open the list.' "$(design '`order-list.png`')"
printf '# Index\n' >"${SPECS}/INDEX.md"
sidecar="${TMPDIR}/sidecar.json"
echo '{"td_specs":[{"slug":"order-list-test-data","kind":"single","consumers":["order-list"],"dispatched":false}]}' >"$sidecar"
_planner_tds_index_update "$SPECS" "$sidecar"
td_block() { sed -n "/^${PLANNER_TESTDATA_SYNTH_INDEX_BEGIN}\$/,/^${PLANNER_TESTDATA_SYNTH_INDEX_END}\$/p" "${SPECS}/INDEX.md"; }
td_before=$(td_block)
assert_contains "fixture: test-data block written" "$td_before" "order-list-test-data"
planner_design_map_update "$INIT" "$SPECS"
assert_eq "test-data block byte-unchanged" "$(td_block)" "$td_before"
assert_contains "map block added" "$(cat "${SPECS}/INDEX.md")" "$BEGIN_M"
assert_eq "the map block stands before the test-data block" \
  "$(grep -n -xF -e "$BEGIN_M" -e "$PLANNER_TESTDATA_SYNTH_INDEX_BEGIN" "${SPECS}/INDEX.md" | cut -d: -f2- | paste -sd' ' -)" \
  "${BEGIN_M} ${PLANNER_TESTDATA_SYNTH_INDEX_BEGIN}"
# Both writers again, in Crosscheck's order: nothing moves.
cp "${SPECS}/INDEX.md" "${TMPDIR}/index.both"
_planner_tds_index_update "$SPECS" "$sidecar"
planner_design_map_update "$INIT" "$SPECS"
if cmp -s "${SPECS}/INDEX.md" "${TMPDIR}/index.both"; then pass "both writers again: byte-identical"; else fail "both writers" "INDEX.md changed"; fi
# The map block removed again: the file is what the test-data writer left.
cp "${SPECS}/order-list.md" "${TMPDIR}/order-list.keep"
rm -f "${SPECS}/order-list.md"
planner_design_map_update "$INIT" "$SPECS"
assert_eq "map removed: index and test-data block as before" "$(cat "${SPECS}/INDEX.md")" "$(printf '# Index\n\n%s' "$td_before")"
# A file that holds the blocks in the other order settles after one run.
cp "${TMPDIR}/order-list.keep" "${SPECS}/order-list.md"
printf '# Index\n\n%s\n\n%s\nold row\n%s\n' "$td_before" "$BEGIN_M" "$END_M" >"${SPECS}/INDEX.md"
planner_design_map_update "$INIT" "$SPECS"
_planner_tds_index_update "$SPECS" "$sidecar"
if cmp -s "${SPECS}/INDEX.md" "${TMPDIR}/index.both"; then pass "other order: settles on the same file"; else fail "other order" "$(cat "${SPECS}/INDEX.md")"; fi
assert_eq "one map block" "$(grep -cxF -- "$BEGIN_M" "${SPECS}/INDEX.md")" "1"
assert_eq "one test-data block" "$(grep -cxF -- "$PLANNER_TESTDATA_SYNTH_INDEX_BEGIN" "${SPECS}/INDEX.md")" "1"

echo "--- the map, then the test-data writer with nothing to write ---"
new_init
mk_spec order-list fe 'Open the list.' "$(design '`order-list.png`')"
planner_design_map_update "$INIT" "$SPECS"
cp "${SPECS}/INDEX.md" "${TMPDIR}/index.maponly"
echo '{"td_specs":[]}' >"$sidecar"
_planner_tds_index_update "$SPECS" "$sidecar"
if [ -f "${SPECS}/INDEX.md" ]; then pass "INDEX.md still exists"; else fail "INDEX.md" "deleted"; fi
if cmp -s "${SPECS}/INDEX.md" "${TMPDIR}/index.maponly"; then pass "map block unchanged"; else fail "map block" "changed"; fi
# The test-data writer removes its own block from a file that also holds the map.
echo '{"td_specs":[{"slug":"order-list-test-data","kind":"single","consumers":["order-list"],"dispatched":false}]}' >"$sidecar"
_planner_tds_index_update "$SPECS" "$sidecar"
echo '{"td_specs":[]}' >"$sidecar"
_planner_tds_index_update "$SPECS" "$sidecar"
if [ -f "${SPECS}/INDEX.md" ] && grep -qxF -- "$BEGIN_M" "${SPECS}/INDEX.md"; then
  pass "test-data block removed: INDEX.md and the map block stay"
else
  fail "test-data block removed" "INDEX.md or the map block is gone"
fi

echo "--- no UI specs ---"
new_init
mk_spec order-list fe 'Open the list.' "$(design '`order-list.png`')"
printf '# Index\n\n- order-list\n' >"${SPECS}/INDEX.md"
planner_design_map_update "$INIT" "$SPECS"
printf '\nA closing note.\n' >>"${SPECS}/INDEX.md"
rm -f "${SPECS}/order-list.md"
mk_spec api-only be nonav
assert_eq "rows: nothing" "$(rows)" ""
planner_design_map_update "$INIT" "$SPECS"
assert_eq "block removed, the other text remains" "$(cat "${SPECS}/INDEX.md")" "$(printf '# Index\n\n- order-list\n\nA closing note.')"
# The block was the whole file: the file stays, empty.
new_init
mk_spec solo fe 'Open solo.' "$(design '`solo.png`')"
planner_design_map_update "$INIT" "$SPECS"
rm -f "${SPECS}/solo.md"
planner_design_map_update "$INIT" "$SPECS"
if [ -f "${SPECS}/INDEX.md" ]; then pass "INDEX.md is never deleted"; else fail "INDEX.md" "deleted"; fi
assert_eq "and holds no block" "$(grep -c 'design-map' "${SPECS}/INDEX.md" || true)" "0"
# No block and no UI spec: the file is not touched.
new_init
mk_spec api-only be nonav
printf '# Index\n\n\n' >"${SPECS}/INDEX.md"
cp "${SPECS}/INDEX.md" "${TMPDIR}/index.plain"
planner_design_map_update "$INIT" "$SPECS"
if cmp -s "${SPECS}/INDEX.md" "${TMPDIR}/index.plain"; then pass "no block, no UI spec: untouched"; else fail "untouched" "changed"; fi
if [ ! -e "${SPECS}/../nothing" ] && [ "$(warns)" = "0" ]; then pass "no warn line"; else fail "warn" "logged"; fi

echo "--- a begin marker with no end marker ---"
new_init
mk_spec order-list fe 'Open the list.' "$(design '`order-list.png`')"
printf '# Index\n%s\n- kept line\n' "$BEGIN_M" >"${SPECS}/INDEX.md"
cp "${SPECS}/INDEX.md" "${TMPDIR}/index.open"
planner_design_map_update "$INIT" "$SPECS"
if cmp -s "${SPECS}/INDEX.md" "${TMPDIR}/index.open"; then pass "INDEX.md untouched"; else fail "open marker" "INDEX.md changed"; fi
assert_eq "one warn line" "$(warns)" "1"

echo "--- design library missing ---"
new_init
mk_spec order-list fe 'Open the list.' "$(design '`order-list.png`')"
printf '# Index\n' >"${SPECS}/INDEX.md"
cp "${SPECS}/INDEX.md" "${TMPDIR}/index.nolib"
# A fresh shell: a pipeline function already declared here is not looked up again.
missing_run() {
  _PLANNER_PIPELINE_LIB_SIBLING_DIR="${TMPDIR}/no-such-dir" PLUGIN_ROOT_SELF="${TMPDIR}/no-such-dir" bash -c '
    source "$1/planner-state.sh"; source "$1/planner-router.sh"; source "$1/planner-crosscheck.sh"
    '"$1" _ "$LIB_DIR" "$INIT" "$SPECS"
}
missing_run 'planner_design_map_update "$2" "$3"; echo "rc=$?"' >"${TMPDIR}/missing.out" 2>&1
assert_eq "update returns 0, prints nothing else" "$(cat "${TMPDIR}/missing.out")" "rc=0"
if cmp -s "${SPECS}/INDEX.md" "${TMPDIR}/index.nolib"; then pass "INDEX.md unchanged"; else fail "library missing" "INDEX.md changed"; fi
assert_eq "one warn line" "$(warns)" "1"
assert_contains "the line names the file" "$(grep '|META|design-map|warn|' "${IDIR}/state.log")" "design-ref.sh not found"
assert_eq "rows: rc 2, nothing printed" "$(missing_run '(planner_design_map_rows "$2" "$3"); echo "rc=$?"' 2>&1)" "rc=2"
# The Crosscheck result is the same with and without the library. The fixture
# has one UI spec, so the UI foundation family does not need its library.
new_init
mk_spec order-list fe 'Open the list.' "$(design '`order-list.png`')"
printf '# Index\n' >"${SPECS}/INDEX.md"
printf '# Proposal\n\nText.\n' >"${IDIR}/artifacts/proposal.md"
res_missing=$(missing_run 'planner_crosscheck_run "$2" 2>&1; echo "rc=$?"' | tail -2)
assert_eq "Crosscheck with the library missing: INDEX.md unchanged" "$(cat "${SPECS}/INDEX.md")" "# Index"
assert_eq "Crosscheck with the library missing: one warn line" "$(warns)" "1"
checks_missing=$(grep -c '|Crosscheck|check|' "${IDIR}/state.log")
res_present=$(
  planner_crosscheck_run "$INIT" 2>&1
  echo "rc=$?"
)
res_present=$(tail -2 <<<"$res_present")
strip_units() { sed -E 's/ units=[^ ]*//'; }
assert_eq "same Crosscheck result line and rc" "$(strip_units <<<"$res_missing")" "$(strip_units <<<"$res_present")"
assert_eq "same number of Crosscheck|check lines per run" "$(($(grep -c '|Crosscheck|check|' "${IDIR}/state.log") - checks_missing))" "$checks_missing"

echo "--- Crosscheck writes the block; totals and log lines unchanged ---"
new_init
cp "${SCRIPT_DIR}/fixtures/crosscheck/ui-foundation-clean/specs/"*.md "$SPECS/"
printf '# Proposal\n\nText.\n' >"${IDIR}/artifacts/proposal.md"
before_findings=$(grep -c '|META|crosscheck|' "${IDIR}/state.log" || true)
out=$(planner_crosscheck_run "$INIT" 2>&1)
rc=$?
idx=$(cat "${SPECS}/INDEX.md" 2>/dev/null)
assert_contains "INDEX.md has the block" "$idx" "$BEGIN_M"
assert_contains "row of order-detail" "$idx" "| order-detail.png | order-detail | - |"
assert_contains "row of order-list" "$idx" "| order-list.png | order-list | - |"
assert_not_contains "the foundation spec has no row" "$idx" "app-shell"
assert_eq "no design-map line among the findings" "$(grep '|META|crosscheck|' "${IDIR}/state.log" | grep -ci 'design' || true)" "0"
assert_eq "no Crosscheck|design-map step line" "$(grep -c '|Crosscheck|design' "${IDIR}/state.log" || true)" "0"
assert_eq "no warn line" "$(warns)" "0"
# The same specs without the map call give the same result.
planner_state_init "INIT-DMAP-REF" "an idea" >/dev/null
RSPECS="${REPOS_ROOT}/.ticket-auto/initiatives/INIT-DMAP-REF/artifacts/specs"
mkdir -p "$RSPECS"
cp "${SCRIPT_DIR}/fixtures/crosscheck/ui-foundation-clean/specs/"*.md "$RSPECS/"
printf '# Proposal\n\nText.\n' >"${RSPECS}/../proposal.md"
ref_out=$(
  unset -f planner_design_map_update
  planner_crosscheck_run "INIT-DMAP-REF" 2>&1
  echo "rc=$?"
)
# The units field counts sibling initiatives, which differ between the two runs.
assert_eq "result line and rc equal with and without the map call" \
  "$(printf '%s\nrc=%s\n' "$out" "$rc" | tail -2 | strip_units)" "$(tail -2 <<<"$ref_out" | strip_units)"
norm_init() { sed -E 's/INIT-DMAP-[A-Z0-9]+/INIT/g'; }
if [ -f "${RSPECS}/INDEX.md" ]; then fail "reference run" "wrote INDEX.md"; else pass "reference run (no map function) writes no INDEX.md"; fi
assert_eq "same finding lines" \
  "$(grep '|META|crosscheck|' "${IDIR}/state.log" | cut -d'|' -f2- | tail -n +$((before_findings + 1)) | norm_init)" \
  "$(grep '|META|crosscheck|' "${REPOS_ROOT}/.ticket-auto/initiatives/INIT-DMAP-REF/state.log" | cut -d'|' -f2- | norm_init)"
cp "${SPECS}/INDEX.md" "${TMPDIR}/index.x1"
planner_crosscheck_run "$INIT" >/dev/null 2>&1
if cmp -s "${SPECS}/INDEX.md" "${TMPDIR}/index.x1"; then pass "second Crosscheck run: INDEX.md byte-identical"; else fail "second Crosscheck run" "INDEX.md changed"; fi
if declare -f design_ref_parse >/dev/null 2>&1; then fail "library" "design-ref.sh leaked into the Crosscheck shell"; else pass "design-ref.sh stays out of the Crosscheck shell"; fi

echo "--- ticket ids ---"
created order-list T-101
assert_contains "created ticket: its id" "$(row order-list)" "| order-list | T-101 |"
assert_contains "no ticket: -" "$(row order-detail)" "| order-detail | - |"
mkdir -p "${IDIR}/.intents"
echo '{"entity_key":"ticket-order-detail","linear_id":"T-999","status":"pending"}' >"${IDIR}/.intents/ticket-order-detail.json"
assert_contains "an intent that is not created: -" "$(row order-detail)" "| order-detail | - |"
planner_design_map_update "$INIT" "$SPECS"
assert_contains "the block is refreshed with the id" "$(cat "${SPECS}/INDEX.md")" "| order-list | T-101 |"

echo ""
echo "=== Results: ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
