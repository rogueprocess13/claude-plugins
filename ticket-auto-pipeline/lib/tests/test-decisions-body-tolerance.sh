#!/usr/bin/env bash
# test-decisions-body-tolerance.sh — planner-decisions-report slice B2+3
# (design D7, spec ticket-body-decisions-tolerance).
#
# A planned ticket body may carry a `## Decisions` section: bullets that
# record how each decision was settled. Its words ("test user", "fixture",
# "| Layer |", a backticked `a > b` path, ...) must never satisfy a body
# reader. The adversarial section in fixtures/decisions/ is written to hit
# every whole-body matcher; for every fixtures/dor/*.md body this test
# inserts it and asserts the verdicts do not move:
#   - check_ticket_ready: DOR_STATUS, DOR_SCORE, DOR_MISSING, DOR_ADVISORY,
#     DOR_DIMENSIONS and DOR_GAPS, with default settings and with every
#     DOR_STRICT_* switch on; only the section/unit hash maps may differ;
#   - check_planned_body: exit code and BODY_CHECK_MISSING;
#   - verify_readiness_score: the VR_* values.
# It also pins the semantic evaluator prompt and the ticket-critique wording.
# Usage: bash test-decisions-body-tolerance.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
DOR_FIXTURES="$SCRIPT_DIR/fixtures/dor"
DEC_FIXTURES="$SCRIPT_DIR/fixtures/decisions"
SECTION_FILE="$DEC_FIXTURES/adversarial-section.md"

source "$LIB_DIR/notes-parse.sh"
source "$LIB_DIR/dor-semantic.sh" # sources dor-check.sh -> planned-ticket-body-check.sh
source "$LIB_DIR/verify-readiness.sh"
set +e

# Hermetic: no developer catalog (test-dor-check.sh does the same).
resolve_test_user_catalog() { return 1; }

PASS=0
FAIL=0
_pass() {
  PASS=$((PASS + 1))
}
_fail() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}
_eq() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then _pass; else _fail "$1"$'\n'"  expected: $2"$'\n'"  actual:   $3"; fi
}

TMP_ROOT=$(mktemp -d)
export REPOS_ROOT="$TMP_ROOT"
trap 'rm -rf "$TMP_ROOT"' EXIT

STRICT_VARS="DOR_STRICT_TEST_DATA DOR_STRICT_VPLAN DOR_STRICT_VERIFY_MODE DOR_STRICT_EDGE_CASES
DOR_STRICT_AC_SHAPE DOR_STRICT_SCOPE_FILES DOR_STRICT_AC_IMPL DOR_STRICT_VERIFICATION
DOR_STRICT_CATALOG DOR_STRICT_TEST_DATA_SOURCE"

# _with_section <body-file> <section-file> — the body with the section
# inserted directly before `## Verification Plan` (the composer's place,
# D5), else before `## Planner Context`, else at the end.
_with_section() {
  awk -v sec="$2" '
    function emit(   l) { while ((getline l < sec) > 0) print l; close(sec); print ""; done = 1 }
    !done && /^## (Verification Plan|Planner Context)[ \t]*$/ { emit() }
    { print }
    END { if (!done) { print ""; while ((getline l < sec) > 0) print l } }
  ' "$1"
}

# _dor_sig — the verdict fields check_ticket_ready just set.
_dor_sig() {
  printf 'status=%s score=%s missing=%s advisory=%s dims=%s gaps=%s' \
    "$DOR_STATUS" "$DOR_SCORE" "$DOR_MISSING" "$DOR_ADVISORY" "$DOR_DIMENSIONS" "$DOR_GAPS"
}

_ready_sig() { # <body-file> <type> <strict:0|1>
  if [ "$3" = 1 ]; then
    (
      for v in $STRICT_VARS; do export "$v=true"; done
      check_ticket_ready "TOL-1" --body "$1" --type "$2" --no-fetch >/dev/null 2>&1
      echo "rc=$? $(_dor_sig)"
    )
  else
    (
      for v in $STRICT_VARS; do unset "$v"; done
      check_ticket_ready "TOL-1" --body "$1" --type "$2" --no-fetch >/dev/null 2>&1
      echo "rc=$? $(_dor_sig)"
    )
  fi
}

_planned_sig() { # <body-file> <type>
  check_planned_body "TOL-1" "$2" "$(cat "$1")" "false" >/dev/null 2>&1
  echo "rc=$? missing=$BODY_CHECK_MISSING"
}

_vr_sig() { # <artifact-file> <mode-text>
  verify_readiness_score "$1" "$2" "" "" >/dev/null 2>&1
  echo "user=$VR_TEST_USER nav=$VR_NAV exp=$VR_EXPECTED env=$VR_ENV build=$VR_BUILD_COMMAND/$VR_BUILD_OUTCOME mode=$VR_MODE vmode=$VR_VERIFY_MODE req=$VR_REQUIRED miss=$VR_MISSING list=$VR_MISSING_LIST status=$VR_STATUS"
}

_fixture_type() { # README table type, else feature
  local n t
  n=$(basename "$1" | cut -c1-2)
  t=$(awk -F'|' -v n="$n" '$2 ~ "^ "n" $" { gsub(/ /, "", $4); sub(/\(.*/, "", $4); print $4; exit }' "$DOR_FIXTURES/README.md")
  case "$t" in bug | feature | chore | improvement | security) echo "$t" ;; *) echo feature ;; esac
}

# ── 1. Adversarial goldens over every DoR fixture ───────────────────────

n_fix=0
for f in "$DOR_FIXTURES"/*.md; do
  [ "$(basename "$f")" = README.md ] && continue
  n_fix=$((n_fix + 1))
  name=$(basename "$f" .md)
  with="$TMP_ROOT/$name.with.md"
  _with_section "$f" "$SECTION_FILE" >"$with"
  grep -qx '## Decisions' "$with" || _fail "$name: section not inserted"

  ftype=$(_fixture_type "$f")
  for t in $(printf '%s\n' "$ftype" bug | sort -u); do
    for strict in 0 1; do
      _eq "check_ticket_ready $name type=$t strict=$strict" "$(_ready_sig "$f" "$t" "$strict")" "$(_ready_sig "$with" "$t" "$strict")"
    done
  done

  for t in bug feature improvement chore; do
    _eq "check_planned_body $name type=$t" "$(_planned_sig "$f" "$t")" "$(_planned_sig "$with" "$t")"
  done

  base_text=$(cat "$f")
  _eq "verify_readiness_score $name" "$(_vr_sig "$f" "$base_text")" "$(_vr_sig "$with" "$base_text")"
done
[ "$n_fix" -ge 30 ] && _pass || _fail "expected the 30+ DoR fixtures, found $n_fix"

# ── 2. Only the hash maps see the section ───────────────────────────────

f="$DOR_FIXTURES/01-excellent.md"
with="$TMP_ROOT/01-excellent.with.md"
check_ticket_ready "TOL-1" --body "$f" --type feature --no-fetch >/dev/null 2>&1
h_without="$DOR_SECTION_HASHES" u_without="$DOR_UNIT_HASHES" b_without="$DOR_BODY_HASH"
check_ticket_ready "TOL-1" --body "$with" --type feature --no-fetch >/dev/null 2>&1
_eq "section hash map has a Decisions key" "true" "$(jq -r 'has("Decisions")' <<<"$DOR_SECTION_HASHES")"
_eq "unit hash map has a Decisions key" "true" "$(jq -r 'has("Decisions")' <<<"$DOR_UNIT_HASHES")"
_eq "no Decisions key without the section" "false" "$(jq -r 'has("Decisions")' <<<"$h_without")"
[ "$DOR_BODY_HASH" != "$b_without" ] && _pass || _fail "body hash must cover the original body"
_eq "other section hashes unchanged" "$(jq -cS . <<<"$h_without")" "$(jq -cS 'del(.Decisions)' <<<"$DOR_SECTION_HASHES")"
_eq "other unit hashes unchanged" "$(jq -cS . <<<"$u_without")" "$(jq -cS 'del(.Decisions)' <<<"$DOR_UNIT_HASHES")"

# The composer-style fixture (fixtures/decisions/body-with-decisions.md,
# reused by later slices) reads as 01-excellent does.
_eq "body-with-decisions fixture verdict" "$(_ready_sig "$f" feature 0)" "$(_ready_sig "$DEC_FIXTURES/body-with-decisions.md" feature 0)"
_eq "body-with-decisions fixture verdict, strict" "$(_ready_sig "$f" feature 1)" "$(_ready_sig "$DEC_FIXTURES/body-with-decisions.md" feature 1)"

# ── 3. Spec scenarios: words only in Decisions ──────────────────────────

cat >"$TMP_ROOT/no-user.md" <<'EOF'
## Summary
Show a confirmation toast after saving the profile page.

## Acceptance Criteria
- [ ] Saving the profile shows "Saved"

## Scope
| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | gateway | profile |

## Navigation Path
`Settings > Profile`

## Decisions

- confirmed — test user for this page: the owner's own account, owner answer, round 1.
- confirmed — testdata — seed data prerequisite fixture: confirmed
EOF
check_planned_body "TOL-2" "bug" "$(cat "$TMP_ROOT/no-user.md")" "false" >/dev/null 2>&1
case ",$BODY_CHECK_MISSING," in *",Test User,"*) _pass ;; *) _fail "check_planned_body: Test User named only in Decisions must be missing (got '$BODY_CHECK_MISSING')" ;; esac
case ",$BODY_CHECK_MISSING," in *",Test Data Prerequisites,"*) _pass ;; *) _fail "check_planned_body: test-data words only in Decisions must not count (got '$BODY_CHECK_MISSING')" ;; esac
check_ticket_ready "TOL-2" --body "$TMP_ROOT/no-user.md" --type feature --no-fetch >/dev/null 2>&1
_eq "check_ticket_ready: TEST_USER_MISSING from Decisions-only words" "true" "$(jq -r 'index("TEST_USER_MISSING") != null' <<<"$DOR_MISSING")"
verify_readiness_score "$TMP_ROOT/no-user.md" "$(cat "$TMP_ROOT/no-user.md")" "" "" >/dev/null 2>&1
_eq "verify_readiness_score: VR_ENV ignores the Decisions bullet" "0" "$VR_ENV"

# verify_readiness_artifact_text drops the section per file of a change dir.
mkdir -p "$TMP_ROOT/change/specs"
cp "$TMP_ROOT/no-user.md" "$TMP_ROOT/change/proposal.md"
printf '## Decisions\n\n- fixture prerequisite\n\n## Other\nkept line\n' >"$TMP_ROOT/change/specs/spec.md"
vr_text=$(verify_readiness_artifact_text "$TMP_ROOT/change")
grep -q 'kept line' <<<"$vr_text" && _pass || _fail "artifact text keeps sections after Decisions"
grep -qiE 'fixture|seed data' <<<"$vr_text" && _fail "artifact text still holds Decisions bullets" || _pass

# ── 4. _body_without_section unit cases ─────────────────────────────────

if declare -f _body_without_section >/dev/null 2>&1; then
  b=$'## A\none\n\n## Decisions\n- x\n### Sub\n- y\n\n## B\ntwo'
  _eq "strip: section and its ### subsections removed" $'## A\none\n\n## B\ntwo' "$(_body_without_section "$b" Decisions)"
  b=$'## A\n```\n## Decisions\n- inside fence\n```\n## B'
  _eq "strip: heading inside a fence is not a heading" "$b" "$(_body_without_section "$b" Decisions)"
  b=$'## A\n## Decisions\n```\n## B\n```\n- still decisions\n## C\nc'
  _eq "strip: a fenced ## line does not end the section" $'## A\n## C\nc' "$(_body_without_section "$b" Decisions)"
  b=$'## A\n### Decisions\n- kept\n## Decisions made\n- kept too'
  _eq "strip: only the exact ## Decisions heading" "$b" "$(_body_without_section "$b" Decisions)"
  b=$'## A\r\n## Decisions\r\n- x\r\n## B\r\nb'
  _eq "strip: CRLF heading" $'## A\r\n## B\r\nb' "$(_body_without_section "$b" Decisions)"
  b=$'## A\na\n## Decisions\n- last section'
  _eq "strip: section at the end" $'## A\na' "$(_body_without_section "$b" Decisions)"
  for f in "$DOR_FIXTURES"/*.md; do
    _eq "strip: identity on $(basename "$f")" "$(cat "$f")" "$(_body_without_section "$(cat "$f")" Decisions)"
  done
else
  _fail "_body_without_section is not defined"
fi

# ── 5. Semantic evaluator prompt (design D7) ────────────────────────────

# Pinned on main (319e520a) before this slice, for 01-excellent.md with
# relative paths body.md / result.txt / det.json.
PIN_SCAN="411e06d42120f29a1e88d21d815f8008cb6f1a1f6a18136f83d5be58bd297276"
PIN_AUDIT="250301775999e2fd9689cd9f2adc239d48c9b2d171cc231593e21bc7986bf09a"
DEC_SENTENCE='`## Decisions` records how each decision was settled. Raise'
pdir="$TMP_ROOT/prompt"
mkdir -p "$pdir"
(
  cd "$pdir" || exit 1
  cp "$DOR_FIXTURES/01-excellent.md" body.md
  dor_semantic_prompt scan TOL-1 body.md result.txt | sha256sum | cut -d' ' -f1 >scan.sha
  dor_semantic_prompt audit TOL-1 body.md result.txt det.json | sha256sum | cut -d' ' -f1 >audit.sha
  dor_semantic_prompt scan TOL-1 body.md result.txt >scan-without.txt
  dor_semantic_prompt audit TOL-1 body.md result.txt det.json >audit-without.txt
  cp "$DEC_FIXTURES/body-with-decisions.md" body.md
  dor_semantic_prompt scan TOL-1 body.md result.txt >scan-with.txt
  dor_semantic_prompt audit TOL-1 body.md result.txt det.json >audit-with.txt
)
_eq "scan prompt without the section is byte-identical to main" "$PIN_SCAN" "$(cat "$pdir/scan.sha")"
_eq "audit prompt without the section is byte-identical to main" "$PIN_AUDIT" "$(cat "$pdir/audit.sha")"
for k in scan audit; do
  _eq "$k prompt holds the Decisions sentence once" "1" "$(grep -cF "$DEC_SENTENCE" "$pdir/$k-with.txt")"
  _eq "$k prompt without the section has no sentence" "0" "$(grep -cF "$DEC_SENTENCE" "$pdir/$k-without.txt")"
  # Remove the inserted lines (the sentence, up to the next rule, `3. `):
  # with them gone the prompt equals the one for a body without the heading
  # (same paths, so same data block).
  _eq "$k prompt minus the sentence equals the prompt without it" \
    "$(cat "$pdir/$k-without.txt")" \
    "$(awk '/`## Decisions` records how each decision was settled/ { skip = 1 } skip && /^3\. / { skip = 0 } !skip' "$pdir/$k-with.txt")"
done

# ── 6. Verify-mode inputs ignore the section ────────────────────────────

# A bullet naming `Test User:` and `no UI` would turn a browser ticket into
# api-only/live-backend if the classifier read it.
cat >"$TMP_ROOT/mode-section.md" <<'EOF'
## Decisions

- confirmed — **Test User:** N/A; Test User: None, no UI, no screen, API only (owner answer, round 1).
- defaulted — Verify mode: live-backend; docs-only; no API; mvn verify (`verify_mode`), the planner's default.
EOF
for f in "$DOR_FIXTURES/01-excellent.md" "$DOR_FIXTURES/07-fe-no-test-user.md" "$DOR_FIXTURES/08-fe-no-nav-path.md"; do
  name=$(basename "$f" .md)
  withm="$TMP_ROOT/$name.mode.md"
  _with_section "$f" "$TMP_ROOT/mode-section.md" >"$withm"
  # verify_readiness_score: the <mode-text> carries the section too.
  _eq "verify_readiness_score mode-text $name" "$(_vr_sig "$f" "$(cat "$f")")" "$(_vr_sig "$withm" "$(cat "$withm")")"
  # verify_mode_text: the description, the plan and context.md each.
  mkdir -p "$TMP_ROOT/vm-$name/a" "$TMP_ROOT/vm-$name/b"
  cp "$f" "$TMP_ROOT/vm-$name/a/context.md"
  cp "$withm" "$TMP_ROOT/vm-$name/b/context.md"
  t_a=$(verify_mode_text "$f" "$TMP_ROOT/vm-$name/a" "$f")
  t_b=$(verify_mode_text "$withm" "$TMP_ROOT/vm-$name/b" "$withm")
  _eq "verify_mode_text shape $name" "$(verify_mode_shape "$t_a")" "$(verify_mode_shape "$t_b")"
  _eq "verify_mode_text classify $name" "$(verify_mode_classify "$t_a")" "$(verify_mode_classify "$t_b")"
  _eq "verify_mode_text gate profile $name" "$(verify_mode_gate_profile "$t_a" 0 0)" "$(verify_mode_gate_profile "$t_b" 0 0)"
done

# ── 7. ticket-critique wording ──────────────────────────────────────────

CRIT="$PLUGIN_DIR/skills/ticket-critique/SKILL.md"
_eq "ticket-critique Check 3 names Decisions bullets as records" "1" \
  "$(grep -cF 'Bullets under `## Decisions` are records of how a decision was made, not data the ticket assumes exists.' "$CRIT")"

echo
echo "test-decisions-body-tolerance: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
