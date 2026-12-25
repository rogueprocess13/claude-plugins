#!/usr/bin/env bash
# test-planner-spec-validate.sh — Tests for planner-spec-validate.sh.
#
# Pinned here: a Signals block that parses but is not a JSON object has none
# of the required fields, so the spec does not pass.
#
# Run: bash ticket-planner/lib/tests/test-planner-spec-validate.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${LIB_DIR}/planner-spec-validate.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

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

# write_spec <name> <signals json>
write_spec() {
  {
    printf '## Title\nA spec\n\n## Description\nText.\n\n## Labels\nfeature\n\n## Signals\n'
    printf '```json\n%s\n```\n' "$2"
  } >"${WORK}/$1.md"
}

GOOD='{"services_identified":1,"symbols_resolved":1,"prior_art_found":false,"complexity":"simple","exploration_depth":"full"}'

write_spec good "$GOOD"
if planner_spec_validate_one "${WORK}/good.md" 2>/dev/null; then
  pass "a spec with every Signals field passes"
else
  fail "a spec with every Signals field passes" "rc 1"
fi

write_spec missing '{"services_identified":1}'
if planner_spec_validate_one "${WORK}/missing.md" 2>/dev/null; then
  fail "an object with a field missing fails" "rc 0"
else
  pass "an object with a field missing fails"
fi

for shape in '["x"]' '"str"' '7'; do
  write_spec shape "$shape"
  out=$(planner_spec_validate_one "${WORK}/shape.md" 2>&1)
  rc=$?
  if [ "$rc" -eq 1 ] && grep -q "Signals JSON" <<<"$out"; then
    pass "a Signals block that is ${shape} fails"
  else
    fail "a Signals block that is ${shape} fails" "rc=${rc} out=${out}"
  fi
done

# Required sections (the header: "every spec file has required sections").
# A spec that lacks one of the four fails, and the message names that section
# and no other.
for section in "## Title" "## Description" "## Labels" "## Signals"; do
  write_spec nosec "$GOOD"
  grep -vxF "$section" "${WORK}/nosec.md" >"${WORK}/nosec.tmp" && mv "${WORK}/nosec.tmp" "${WORK}/nosec.md"
  out=$(planner_spec_validate_one "${WORK}/nosec.md" 2>&1)
  rc=$?
  if [ "$rc" -eq 1 ] && [ "$(grep -c "missing section" <<<"$out")" -eq 1 ] &&
    grep -qF "nosec.md — missing section: ${section}" <<<"$out"; then
    pass "a spec with no '${section}' heading fails and names it"
  else
    fail "a spec with no '${section}' heading fails and names it" "rc=${rc} out=${out}"
  fi
done
out=$(planner_spec_validate_one "${WORK}/no-such-spec.md" 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && grep -qF "spec file not found: ${WORK}/no-such-spec.md" <<<"$out"; then
  pass "a spec file that does not exist fails"
else
  fail "a spec file that does not exist fails" "rc=${rc} out=${out}"
fi

# A required section is a `##` heading outside a code fence whose text starts
# with the name: a deeper heading or a fenced line is not the section.
{
  printf '### Titles\nA spec\n\n## Description\nText.\n\n'
  printf '```\n## Labels\nfeature\n```\n\n## Signals\n'
  printf '```json\n%s\n```\n' "$GOOD"
} >"${WORK}/decoy.md"
out=$(planner_spec_validate_one "${WORK}/decoy.md" 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && grep -qF "missing section: ## Title" <<<"$out" &&
  grep -qF "missing section: ## Labels" <<<"$out"; then
  pass "a '### Titles' heading and a fenced '## Labels' line are not the required sections"
else
  fail "a '### Titles' heading and a fenced '## Labels' line are not the required sections" "rc=${rc} out=${out}"
fi

{
  printf 'See the ## Title of the other spec.\n\n## Description\nText.\n\n'
  printf '~~~markdown\n## Title\n~~~\n\n## Labels\nfeature\n\n## Signals\n'
  printf '```json\n%s\n```\n' "$GOOD"
} >"${WORK}/decoy2.md"
out=$(planner_spec_validate_one "${WORK}/decoy2.md" 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && [ "$(grep -c "missing section" <<<"$out")" -eq 1 ] &&
  grep -qF "missing section: ## Title" <<<"$out"; then
  pass "'## Title' in a sentence or in a tilde fence is not the section"
else
  fail "'## Title' in a sentence or in a tilde fence is not the section" "rc=${rc} out=${out}"
fi

{
  printf '## Title: the export\nA spec\n\n## **Description**\nText.\n\n## labels (draft)\nfeature\n\n## Signals\n'
  printf '```json\n%s\n```\n' "$GOOD"
} >"${WORK}/loose.md"
if out=$(planner_spec_validate_one "${WORK}/loose.md" 2>&1); then
  pass "a '##' heading that starts with the name passes (any case, bold, text after it)"
else
  fail "a '##' heading that starts with the name passes (any case, bold, text after it)" "out=${out}"
fi

# planner_spec_validate_all: a specs directory with nothing to validate is
# not a pass (the header: it validates that every spec file is well formed).
export REPOS_ROOT="${WORK}/repos"
SPECS="${REPOS_ROOT}/.ticket-auto/initiatives/INIT-1-1000/artifacts/specs"
mkdir -p "$SPECS"
printf '# Index\n' >"${SPECS}/INDEX.md"
out=$(planner_spec_validate_all INIT-1-1000 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && grep -q "no spec files" <<<"$out"; then
  pass "a specs directory with only INDEX.md fails"
else
  fail "a specs directory with only INDEX.md fails" "rc=${rc} out=${out}"
fi
write_spec good "$GOOD"
cp "${WORK}/good.md" "${SPECS}/spec-1.md"
out=$(planner_spec_validate_all INIT-1-1000 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && grep -q "1 passed, 0 failed out of 1" <<<"$out"; then
  pass "a specs directory with one good spec passes"
else
  fail "a specs directory with one good spec passes" "rc=${rc} out=${out}"
fi

echo ""
echo "=== planner spec validate: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
