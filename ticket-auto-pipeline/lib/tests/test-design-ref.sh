#!/usr/bin/env bash
# test-design-ref.sh — the `## Design reference` section and the
# design-compare checklist (GitHub #858, lib/design-ref.sh).
#
#   - parse: present / none / absent / invalid bodies;
#   - root: env, CLAUDE.md, relative under REPOS_ROOT;
#   - init: design copies, the checklist skeleton, a kept checklist on resume;
#   - mark: only known results and rows;
#   - review: ✅ present, ❌ missing or deviating `match` region (exit 1),
#     ⚠️ unchecked, nothing for deviate/defer regions or a body without the
#     section;
#   - the ticket-create templates and the verify / pr-review skills carry it.
# Usage: bash test-design-ref.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
DREF="$LIB_DIR/design-ref.sh"

PASS=0
FAIL=0
_pass() {
  echo "PASS: $1"
  ((PASS++)) || true
}
_fail() {
  echo "FAIL: $1"
  ((FAIL++)) || true
}
assert_eq() {
  if [ "$2" = "$3" ]; then _pass "$1"; else _fail "$1 (got '$2', want '$3')"; fi
}
assert_has() {
  if grep -qF -- "$3" <<<"$2"; then _pass "$1"; else _fail "$1 (missing '$3' in: $2)"; fi
}
assert_not_has() {
  if grep -qF -- "$3" <<<"$2"; then _fail "$1 (unexpected '$3')"; else _pass "$1"; fi
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
unset DESIGN_ROOT REPOS_ROOT

_body() { # name, then the Design reference section text (may be empty)
  local d="$WORK/$1"
  mkdir -p "$d"
  {
    printf '# T-1: checkout\n\n## Acceptance Criteria\n\n- [ ] shows the stock panel\n\n## Navigation Path\n\n1. Open Checkout\n\n'
    [ -z "$2" ] || printf '%s\n' "$2"
    printf '\n## Scope\n\n| Layer | Service | Area |\n| ----- | ------- | ---- |\n| FE | gateway | checkout page |\n\n## Test User\n\nadmin\n'
  } >"$d/context.md"
  printf '%s' "$d"
}

GOOD='## Design reference

**Design:** `screens/checkout.png`, `screens/checkout-390.png`

| Region | Decision |
|---|---|
| Stock panel, left of the scan section | match |
| Scan section | deviate: one column, no camera |
| Promo banner | defer: a plain text notice |
| Footer buttons fixed to the bottom | match |'

echo "=== parse ==="
d=$(_body good "$GOOD")
out=$(bash "$DREF" parse "$d")
assert_has "present" "$out" "DESIGN_REF=present"
assert_has "first file" "$out" "DESIGN_FILE=screens/checkout.png"
assert_has "second file" "$out" "DESIGN_FILE=screens/checkout-390.png"
assert_has "match region" "$out" $'REGION=1\tStock panel, left of the scan section\tmatch\t'
assert_has "deviate note" "$out" $'REGION=2\tScan section\tdeviate\tone column, no camera'
assert_has "defer note" "$out" $'REGION=3\tPromo banner\tdefer\ta plain text notice'
assert_eq "four regions" "$(grep -c '^REGION=' <<<"$out")" 4
assert_eq "wanted on" "$(bash "$DREF" wanted "$d")" "DESIGN_COMPARE=on"

d=$(_body none '## Design reference

**Design:** none — admin settings page, no mockup was made')
assert_eq "none with reason" "$(bash "$DREF" parse "$d" | head -1)" "DESIGN_REF=none"
assert_eq "none: wanted off" "$(bash "$DREF" wanted "$d")" "DESIGN_COMPARE=off"

d=$(_body nonebare '## Design reference

**Design:** none')
out=$(bash "$DREF" parse "$d")
assert_has "none without reason is invalid" "$out" "DESIGN_REF=invalid"

d=$(_body absent "")
assert_eq "absent" "$(bash "$DREF" parse "$d")" "DESIGN_REF=absent"
assert_eq "absent: wanted off" "$(bash "$DREF" wanted "$d")" "DESIGN_COMPARE=off"

d=$(_body badkind '## Design reference

**Design:** `a.png`

| Region | Decision |
|---|---|
| Header | looks close |')
out=$(bash "$DREF" parse "$d")
assert_has "unknown decision is invalid" "$out" "DESIGN_REF=invalid"
assert_has "problem names the region" "$out" "'Header'"

d=$(_body noreason '## Design reference

**Design:** `a.png`

| Region | Decision |
|---|---|
| Header | defer: |')
assert_has "defer without reason is invalid" "$(bash "$DREF" parse "$d")" "DESIGN_REF=invalid"

d=$(_body norows '## Design reference

**Design:** `a.png`')
assert_has "no rows is invalid" "$(bash "$DREF" parse "$d")" "no Region | Decision rows"

d=$(_body noline '## Design reference

| Region | Decision |
|---|---|
| Header | match |')
assert_has "no Design line is invalid" "$(bash "$DREF" parse "$d")" "DESIGN_REF=invalid"

d=$(_body fenced '```
## Design reference
```')
assert_eq "heading in a fence is not a section" "$(bash "$DREF" parse "$d")" "DESIGN_REF=absent"

echo "=== root ==="
rc=0
bash "$DREF" root >/dev/null || rc=$?
assert_eq "unset: exit 1" "$rc" 1
assert_eq "env" "$(DESIGN_ROOT=/abs/designs/ bash "$DREF" root)" "/abs/designs"
mkdir -p "$WORK/repos"
printf 'REPOS_ROOT = %s\n`DESIGN_ROOT` = `design/wireframes`\n' "$WORK/repos" >"$WORK/repos/CLAUDE.md"
assert_eq "CLAUDE.md, relative under REPOS_ROOT" "$(REPOS_ROOT="$WORK/repos" bash "$DREF" root)" "$WORK/repos/design/wireframes"
assert_eq "env wins over CLAUDE.md" "$(REPOS_ROOT="$WORK/repos" DESIGN_ROOT=/x bash "$DREF" root)" "/x"

echo "=== init / mark ==="
mkdir -p "$WORK/repos/design/wireframes/screens"
printf 'PNG1' >"$WORK/repos/design/wireframes/screens/checkout.png"
d=$(_body good2 "$GOOD")
out=$(REPOS_ROOT="$WORK/repos" bash "$DREF" init "$d")
dc="$d/artifacts/design-compare"
assert_has "dir printed" "$out" "DESIGN_COMPARE_DIR=$dc"
assert_has "found design copied" "$out" "DESIGN_COPY=$dc/design-checkout.png"
assert_eq "copy content" "$(cat "$dc/design-checkout.png")" "PNG1"
assert_has "missing design reported" "$out" "DESIGN_FILE_MISSING=screens/checkout-390.png"
assert_eq "checklist rows" "$(grep -vc '^#' "$dc/checklist.tsv")" 4
assert_eq "result starts empty" "$(awk -F'\t' '$1 == 1 { print "[" $4 "]" }' "$dc/checklist.tsv")" "[]"

bash "$DREF" mark "$d" 1 present "stock panel is left at 1280 and above at 390"
assert_eq "mark present" "$(awk -F'\t' '$1 == 1 { print $4 }' "$dc/checklist.tsv")" "present"
rc=0
bash "$DREF" mark "$d" 1 close 2>/dev/null || rc=$?
assert_eq "mark: bad result exit 2" "$rc" 2
rc=0
bash "$DREF" mark "$d" 9 present 2>/dev/null || rc=$?
assert_eq "mark: unknown row exit 2" "$rc" 2
REPOS_ROOT="$WORK/repos" bash "$DREF" init "$d" >/dev/null
assert_eq "re-init keeps results (resume)" "$(awk -F'\t' '$1 == 1 { print $4 }' "$dc/checklist.tsv")" "present"
rc=0
bash "$DREF" init "$(_body absent2 "")" >/dev/null || rc=$?
assert_eq "init with no design: exit 1" "$rc" 1

echo "=== init refuses paths outside DESIGN_ROOT ==="
printf 'SECRET' >"$WORK/secret.png"
printf 'KEY' >"$WORK/repos/design/notes.txt"
ln -sf "$WORK/secret.png" "$WORK/repos/design/wireframes/link.png"
EVIL='## Design reference

**Design:** `'"$WORK"'/secret.png`, `../../secret.png`, `screens/../../../secret.png`, `../notes.txt`, `link.png`, `~/x.png`

| Region | Decision |
| ------ | -------- |
| Header | match |'
ed=$(_body evil "$EVIL")
out=$(REPOS_ROOT="$WORK/repos" bash "$DREF" init "$ed")
edc="$ed/artifacts/design-compare"
assert_has "absolute path refused" "$out" "DESIGN_FILE_REFUSED=$WORK/secret.png (absolute path)"
assert_has "dot-dot refused" "$out" "DESIGN_FILE_REFUSED=../../secret.png ('..' in the path)"
assert_has "inner dot-dot refused" "$out" "DESIGN_FILE_REFUSED=screens/../../../secret.png ('..' in the path)"
assert_has "home path refused" "$out" "DESIGN_FILE_REFUSED=~/x.png (absolute path)"
assert_has "symlink out of root refused" "$out" "DESIGN_FILE_REFUSED=link.png (resolves outside DESIGN_ROOT)"
assert_eq "nothing copied" "$(find "$edc" -type f -name 'design-*' | wc -l)" 0
EXT='## Design reference

**Design:** `notes.txt`

| Region | Decision |
| ------ | -------- |
| Header | match |'
printf 'KEY' >"$WORK/repos/design/wireframes/notes.txt"
ed=$(_body evil3 "$EXT")
out=$(REPOS_ROOT="$WORK/repos" bash "$DREF" init "$ed")
assert_has "non-design extension refused" "$out" "DESIGN_FILE_REFUSED=notes.txt (not a design file"
ed=$(_body noroot "$GOOD")
out=$(REPOS_ROOT="$WORK/norepo" bash "$DREF" init "$ed")
assert_has "no DESIGN_ROOT: nothing read" "$out" "DESIGN_FILE_REFUSED=screens/checkout.png (DESIGN_ROOT is not set"

echo "=== review ==="
rc=0
out=$(bash "$DREF" review "$d" --from 5) || rc=$?
assert_eq "unchecked match region: exit 0" "$rc" 0
assert_has "present row ✅, numbered from 5" "$out" $'5\tDesign: \'Stock panel, left of the scan section\' matches the design\t✅'
assert_has "unchecked row ⚠️" "$out" $'6\tDesign: \'Footer buttons fixed to the bottom\' was not checked against the design (no verify result)\t⚠️'
assert_not_has "deviate region not reviewed" "$out" "Scan section"
assert_not_has "defer region not reviewed" "$out" "Promo banner"

bash "$DREF" mark "$d" 4 missing "buttons scroll with the page at 390"
rc=0
out=$(bash "$DREF" review "$d") || rc=$?
assert_eq "missing match region: exit 1" "$rc" 1
assert_has "missing row ❌" "$out" $'2\tDesign: \'Footer buttons fixed to the bottom\' should match the design, but verify marked it missing\t❌'

printf '1\tThe stock panel shows\t✅\n' >"$WORK/rows.tsv"
bash "$DREF" review "$d" --from 2 >>"$WORK/rows.tsv" || true
comment=$(bash "$LIB_DIR/pr-review-comment.sh" render --ticket T-1 --url https://x/T-1 --rows "$WORK/rows.tsv")
assert_not_has "a missing match region keeps the review verdict off ✅" "$comment" "All requirements"
assert_has "the rendered review names the region" "$comment" "Footer buttons fixed to the bottom"

bash "$DREF" mark "$d" 4 deviate
rc=0
bash "$DREF" review "$d" >/dev/null || rc=$?
assert_eq "deviating match region: exit 1" "$rc" 1

d=$(_body good3 "$GOOD")
out=$(bash "$DREF" review "$d")
assert_has "no checklist ⚠️" "$out" "(no design-compare checklist)"
rc=0
out=$(bash "$DREF" review "$(_body absent3 "")") || rc=$?
assert_eq "no section: no rows" "$out" ""
assert_eq "no section: exit 0" "$rc" 0

echo "=== init: two design files with one base name ==="
mkdir -p "$WORK/repos/design/wireframes/a" "$WORK/repos/design/wireframes/b"
printf 'IMG-A' >"$WORK/repos/design/wireframes/a/x.png"
printf 'IMG-B' >"$WORK/repos/design/wireframes/b/x.png"
SAME='## Design reference

**Design:** `a/x.png`, `b/x.png`, `a/x.png`

| Region | Decision |
|---|---|
| Header | match |'
sd=$(_body same "$SAME")
out=$(REPOS_ROOT="$WORK/repos" bash "$DREF" init "$sd")
mapfile -t copies < <(grep '^DESIGN_COPY=' <<<"$out" | cut -d= -f2-)
assert_eq "one copy line per listed file" "${#copies[@]}" 3
if [ "${copies[0]:-}" != "${copies[1]:-}" ]; then _pass "two paths for two files"; else _fail "both files copied to ${copies[0]:-}"; fi
assert_eq "first file keeps its content" "$(cat "${copies[0]:-/nonexistent}" 2>/dev/null)" "IMG-A"
assert_eq "second file keeps its content" "$(cat "${copies[1]:-/nonexistent}" 2>/dev/null)" "IMG-B"
assert_eq "the first keeps the plain name" "${copies[0]:-}" "$sd/artifacts/design-compare/design-x.png"
assert_eq "a file listed twice is one copy" "${copies[2]:-}" "${copies[0]:-}"
out2=$(REPOS_ROOT="$WORK/repos" bash "$DREF" init "$sd")
assert_eq "a second init gives the same names" "$(grep '^DESIGN_COPY=' <<<"$out2")" "$(grep '^DESIGN_COPY=' <<<"$out")"

echo "=== a checklist result belongs to its region ==="
REG1='## Design reference

**Design:** `screens/checkout.png`

| Region | Decision |
|---|---|
| Header | match |
| Side panel | match |'
rd=$(_body regions "$REG1")
REPOS_ROOT="$WORK/repos" bash "$DREF" init "$rd" >/dev/null
bash "$DREF" mark "$rd" 1 present "header is on top"
bash "$DREF" mark "$rd" 2 present "panel is left"
cp "$rd/context.md" "$WORK/regions-old.md"
_body regions "${REG1/Header/Footer}" >/dev/null
out=$(bash "$DREF" review "$rd")
assert_has "review before a new init: a changed region is not checked" "$out" "'Footer' was not checked against the design"
assert_not_has "review before a new init: no tick for the changed region" "$out" "'Footer' matches"
REPOS_ROOT="$WORK/repos" bash "$DREF" init "$rd" >/dev/null
rcl="$rd/artifacts/design-compare/checklist.tsv"
assert_eq "init: the changed region is in the checklist" "$(awk -F'\t' '$1 == 1 { print $2 "[" $4 "]" }' "$rcl")" "Footer[]"
assert_eq "init: an unchanged region keeps its result and note" "$(awk -F'\t' '$1 == 2 { print $2 "[" $4 "][" $5 "]" }' "$rcl")" "Side panel[present][panel is left ]"
out=$(bash "$DREF" review "$rd")
assert_has "review after init: the changed region is not checked" "$out" "'Footer' was not checked against the design (no verify result)"
assert_has "review after init: the unchanged region keeps its tick" "$out" "'Side panel' matches the design"
bash "$DREF" mark "$rd" 1 missing
cp "$WORK/regions-old.md" "$rd/context.md"
rc=0
out=$(bash "$DREF" review "$rd") || rc=$?
assert_eq "a result for another region fails nothing" "$rc" 0
assert_has "a result for another region is not this region's" "$out" "'Header' was not checked against the design"

echo "=== readiness: DESIGN_REF_MISSING ==="
# Runs check_ticket_ready in a subshell per case: <body-dir> <type> [env...]
_dor() {
  local dir="$1" type="$2"
  shift 2
  (
    for kv in "$@"; do export "${kv?}"; done
    source "$LIB_DIR/dor-check.sh"
    resolve_test_user_catalog() { return 1; }
    rc=0
    check_ticket_ready DR-1 --body "$dir/context.md" --type "$type" --no-fetch >/dev/null 2>&1 || rc=$?
    printf '%s %s %s %s\n' "$(jq -r '.DESIGN_REF_MISSING.pass | tostring' <<<"$DOR_CHECKS")" \
      "$(jq -r '.DESIGN_REF_MISSING.class' <<<"$DOR_CHECKS")" \
      "$(jq -r 'index("DESIGN_REF_MISSING") != null' <<<"$DOR_MISSING")" \
      "$(jq -r 'index("DESIGN_REF_MISSING") != null' <<<"$DOR_ADVISORY")"
  )
}
noroot="REPOS_ROOT=$WORK/none"
mkdir -p "$WORK/none"
assert_eq "absent, no DESIGN_ROOT: advisory" "$(_dor "$WORK/absent" feature "$noroot")" "true advisory false true"
assert_eq "absent, DESIGN_ROOT set: hard" "$(_dor "$WORK/absent" feature "$noroot" DESIGN_ROOT=/d)" "true hard true false"
assert_eq "absent, DESIGN_ROOT in CLAUDE.md: hard" "$(_dor "$WORK/absent" improvement "REPOS_ROOT=$WORK/repos")" "true hard true false"
assert_eq "present, DESIGN_ROOT set: passes" "$(_dor "$WORK/good" feature "$noroot" DESIGN_ROOT=/d)" "false hard false false"
assert_eq "none with reason: passes" "$(_dor "$WORK/none" feature "$noroot" DESIGN_ROOT=/d)" "false hard false false"
assert_eq "invalid, DESIGN_ROOT set: hard" "$(_dor "$WORK/badkind" feature "$noroot" DESIGN_ROOT=/d)" "true hard true false"
assert_eq "bug: inapplicable" "$(_dor "$WORK/absent" bug "$noroot" DESIGN_ROOT=/d)" "null inapplicable false false"
assert_eq "chore: inapplicable" "$(_dor "$WORK/absent" chore "$noroot" DESIGN_ROOT=/d)" "null inapplicable false false"
d="$WORK/nonav"
mkdir -p "$d"
printf '# T-1\n\n## Acceptance Criteria\n\n- [ ] the job retries\n\n## Test User\n\nadmin\n' >"$d/context.md"
assert_eq "no Navigation Path: inapplicable" "$(_dor "$d" feature "$noroot" DESIGN_ROOT=/d)" "null inapplicable false false"
f=$(mktemp -d)
cp "$PLUGIN_DIR/templates/feature.md" "$f/context.md"
assert_has "unfilled template section is invalid" "$(bash "$DREF" parse "$f")" "template placeholders"
rm -rf "$f"

echo "=== templates and skills ==="
for t in feature improvement; do
  f="$PLUGIN_DIR/templates/$t.md"
  grep -q '^## Design reference$' "$f" && _pass "$t template has the section" || _fail "$t template has no ## Design reference"
done
for t in bug chore security; do
  ! grep -q '^## Design reference' "$PLUGIN_DIR/templates/$t.md" && _pass "$t template has no section" || _fail "$t template has a Design reference"
done
grep -qF 'references/design-compare.md' "$PLUGIN_DIR/skills/ticket-verify/SKILL.md" &&
  _pass "ticket-verify loads the design-compare reference" || _fail "ticket-verify does not load references/design-compare.md"
ref="$PLUGIN_DIR/skills/ticket-verify/references/design-compare.md"
for want in 'width` 1280' 'width` 390' 'artifacts/design-compare' 'design-ref.sh init' 'design-ref.sh mark'; do
  grep -qF -- "$want" "$ref" && _pass "design-compare.md: $want" || _fail "design-compare.md lacks: $want"
done
grep -qF 'design-ref.sh review' "$PLUGIN_DIR/skills/ticket-pr-review/SKILL.md" &&
  _pass "ticket-pr-review runs design-ref.sh review" || _fail "ticket-pr-review does not run design-ref.sh review"

echo
echo "test-design-ref.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
