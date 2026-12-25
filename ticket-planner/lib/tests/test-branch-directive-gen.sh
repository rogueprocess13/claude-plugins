#!/usr/bin/env bash
# test-branch-directive-gen.sh — Tests for branch-directive-gen.sh
#
# Tests the generator in isolation plus round-trip validation through
# the downstream branch-directive-check.sh validator.
#
# Usage: bash lib/tests/test-branch-directive-gen.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

# ── Declare-guard stubs (SessionStart hooks don't run in CI) ──────────────────

# Stub heartbeat functions (if heartbeat.sh is sourced transitively)
if ! declare -f hb_init >/dev/null 2>&1; then
  hb_init() { :; }
  hb_heartbeat() { :; }
  hb_gate() { :; }
  hb_decision() { :; }
  hb_fallback() { :; }
  hb_api() { :; }
  hb_retry() { :; }
  hb_source() { :; }
fi

# Stub Linear API functions (if linear-api.sh is sourced transitively)
if ! declare -f get_issue >/dev/null 2>&1; then
  get_issue() { echo '{"id":"'${1:-}'","description":"'${2:-}'"}'; }
  get_comments() { echo "[]"; }
  get_team() { echo "{}"; }
  get_me() { echo "{}"; }
  update_issue() { :; }
  save_comment() { :; }
  get_project_config() { echo "{}"; }
fi

source "${LIB_DIR}/branch-directive-gen.sh"
source "${LIB_DIR}/planner-phase-prompts.sh"

PASS=0
FAIL=0

# ── Resolve cross-plugin validator ─────────────────────────────────────────────

# Three-level fallback: plugin cache → skills lib → relative path
VALIDATOR=""
if [ -f "${CLAUDE_PLUGIN_ROOT:-}/../../ticket-auto-pipeline/current/lib/branch-directive-check.sh" ]; then
  VALIDATOR="${CLAUDE_PLUGIN_ROOT}/../../ticket-auto-pipeline/current/lib/branch-directive-check.sh"
elif [ -f "${SCRIPT_DIR}/../../../ticket-auto-pipeline/lib/branch-directive-check.sh" ]; then
  VALIDATOR="${SCRIPT_DIR}/../../../ticket-auto-pipeline/lib/branch-directive-check.sh"
elif [ -f "${SCRIPT_DIR}/../../ticket-auto-pipeline/lib/branch-directive-check.sh" ]; then
  VALIDATOR="${SCRIPT_DIR}/../../ticket-auto-pipeline/lib/branch-directive-check.sh"
fi

# ── Generator rejection tests ─────────────────────────────────────────────────

echo "=== Generator rejection tests ==="

# Test G1: Missing required field
echo "--- G1: missing field → rejected ---"
MISSING='{"initiative_id":"INIT-42","title_slug":"test","base_branch":"develop","merge_policy":"manual"}'
branch_directive_generate "$MISSING" >/dev/null 2>&1 && echo "FAIL: missing field accepted" && FAIL=$((FAIL + 1)) || {
  echo "PASS: missing field rejected"
  PASS=$((PASS + 1))
}

# Test G2: Invalid Merge Policy
echo "--- G2: invalid merge policy → rejected ---"
BAD_MERGE='{"initiative_id":"INIT-42","title_slug":"test","base_branch":"develop","merge_policy":"auto","sync_policy":"none"}'
branch_directive_generate "$BAD_MERGE" >/dev/null 2>&1 && echo "FAIL: bad merge policy accepted" && FAIL=$((FAIL + 1)) || {
  echo "PASS: bad merge policy rejected"
  PASS=$((PASS + 1))
}

# Test G3: Invalid Sync Policy
echo "--- G3: invalid sync policy → rejected ---"
BAD_SYNC='{"initiative_id":"INIT-42","title_slug":"test","base_branch":"develop","merge_policy":"manual","sync_policy":"force-push"}'
branch_directive_generate "$BAD_SYNC" >/dev/null 2>&1 && echo "FAIL: bad sync policy accepted" && FAIL=$((FAIL + 1)) || {
  echo "PASS: bad sync policy rejected"
  PASS=$((PASS + 1))
}

# Test G3b: a Base the directive checker refuses
echo "--- G3b: invalid base branch → rejected ---"
for bad_base in Develop 'a b' 'x/../y' 'trail/' "$(printf 'a%.0s' $(seq 1 100))"; do
  BAD_BASE=$(jq -cn --arg b "$bad_base" '{initiative_id:"INIT-42",title_slug:"test",base_branch:$b,merge_policy:"manual",sync_policy:"none"}')
  if out=$(branch_directive_generate "$BAD_BASE" 2>/dev/null) || [ -n "$out" ]; then
    echo "FAIL: base '${bad_base:0:20}' accepted"
    FAIL=$((FAIL + 1))
  else
    echo "PASS: base '${bad_base:0:20}' rejected, nothing printed"
    PASS=$((PASS + 1))
  fi
done

# Test G4: Unparseable JSON
echo "--- G4: unparseable JSON → rejected ---"
branch_directive_generate "not json" >/dev/null 2>&1 && echo "FAIL: unparseable accepted" && FAIL=$((FAIL + 1)) || {
  echo "PASS: unparseable rejected"
  PASS=$((PASS + 1))
}

# ── Generator output tests ────────────────────────────────────────────────────

echo ""
echo "=== Generator output tests ==="

# Test G5: Valid input produces expected output
echo "--- G5: valid input → formatted block ---"
VALID='{"initiative_id":"INIT-42","title_slug":"debt-collection","base_branch":"develop","merge_policy":"manual","sync_policy":"none"}'
OUTPUT=$(branch_directive_generate "$VALID")
grep -q "## Branch Directive" <<<"$OUTPUT" && echo "PASS: output has header" && PASS=$((PASS + 1)) || {
  echo "FAIL: missing header"
  FAIL=$((FAIL + 1))
}
grep -q "^\*\*Schema-Version:\*\*" <<<"$OUTPUT" && echo "PASS: Schema-Version present" && PASS=$((PASS + 1)) || {
  echo "FAIL: missing Schema-Version"
  FAIL=$((FAIL + 1))
}
grep -q "^\*\*Branch:\*\*" <<<"$OUTPUT" && echo "PASS: Branch present" && PASS=$((PASS + 1)) || {
  echo "FAIL: missing Branch"
  FAIL=$((FAIL + 1))
}
grep -q "^\*\*Base:\*\*" <<<"$OUTPUT" && echo "PASS: Base present" && PASS=$((PASS + 1)) || {
  echo "FAIL: missing Base"
  FAIL=$((FAIL + 1))
}
grep -q "^\*\*Merge Policy:\*\*" <<<"$OUTPUT" && echo "PASS: Merge Policy present" && PASS=$((PASS + 1)) || {
  echo "FAIL: missing Merge Policy"
  FAIL=$((FAIL + 1))
}
grep -q "^\*\*Sync Policy:\*\*" <<<"$OUTPUT" && echo "PASS: Sync Policy present" && PASS=$((PASS + 1)) || {
  echo "FAIL: missing Sync Policy"
  FAIL=$((FAIL + 1))
}
grep -qE "^\*\*Created:\*\* [0-9]{4}-[0-9]{2}-[0-9]{2}T" <<<"$OUTPUT" && echo "PASS: Created timestamp present" && PASS=$((PASS + 1)) || {
  echo "FAIL: missing or malformed Created"
  FAIL=$((FAIL + 1))
}

# Test G6: Fields appear in exact expected order
echo "--- G6: field order matches validator expectation ---"
FIELD_ORDER=$(echo "$OUTPUT" | grep -E '^\*\*[A-Z]' | sed 's/\*\*\([^*]*\):\*\*.*/\1/')
EXPECTED_ORDER="Schema-Version
Branch
Base
Merge Policy
Sync Policy
Created"
if [ "$FIELD_ORDER" = "$EXPECTED_ORDER" ]; then
  echo "PASS: field order matches validator"
  PASS=$((PASS + 1))
else
  echo "FAIL: field order mismatch"
  echo "  Expected: $EXPECTED_ORDER"
  echo "  Got:      $FIELD_ORDER"
  FAIL=$((FAIL + 1))
fi

# ── Round-trip validator tests ────────────────────────────────────────────────

echo ""
echo "=== Round-trip validator tests ==="

if [ -n "$VALIDATOR" ] && [ -f "$VALIDATOR" ]; then
  echo "Using validator: $VALIDATOR"

  # Resolve and source validator prerequisites
  # branch-directive-check.sh depends on _extract_md_section and _extract_field
  # from planned-ticket-check.sh (same plugin directory as the validator).
  VALIDATOR_DIR="$(dirname "$VALIDATOR")"
  PLANNED_TICKET_CHECK="${VALIDATOR_DIR}/planned-ticket-check.sh"

  if [ -f "$PLANNED_TICKET_CHECK" ]; then
    source "$PLANNED_TICKET_CHECK" 2>/dev/null || true
  fi
  source "$VALIDATOR" 2>/dev/null || true

  # Test R1: Generated output passes the validator
  echo "--- R1: generated block passes validator ---"
  VALID_OUTPUT=$(branch_directive_generate "$VALID")
  if declare -f check_branch_directive_description >/dev/null 2>&1; then
    # Build a description containing the directive block
    FULL_DESC="# Epic: Debt Collection

Some description text.

${VALID_OUTPUT}"
    check_branch_directive_description "$FULL_DESC" >/dev/null 2>&1 && rc=$? || rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "PASS: generated output passes validator (rc=0)"
      PASS=$((PASS + 1))
    else
      echo "FAIL: validator rejected generated output (rc=$rc)"
      echo "  check_branch_directive_check output: $(check_branch_directive_description "$FULL_DESC" 2>&1 || true)"
      FAIL=$((FAIL + 1))
    fi
  else
    echo "SKIP: check_branch_directive_description not available (prereq source failed)"
  fi

  # Test R1b: one rule for a branch name in three places. The generator's
  # rule is the validator's; the planner's base rule refuses everything the
  # validator refuses (and `.lock` names besides).
  echo "--- R1b: branch name rule, generator and planner against the validator ---"
  source "${LIB_DIR}/planner-state.sh"
  source "${LIB_DIR}/planner-crosscheck-repo-ref.sh"
  NAME99=$(printf 'a%.0s' $(seq 1 99))
  for name in develop main release/1.2 feat_x-y 0start a "$NAME99" "${NAME99}a" Develop release/V2 \
    '' -main .hidden /lead trail/ a..b 'a b' 'a$b' 'a;b' 'a~b' 'a*b'; do
    _validate_branch_name "$name" && want=0 || want=1
    branch_directive_name_valid "$name" && got=0 || got=1
    if [ "$got" -eq "$want" ]; then
      PASS=$((PASS + 1))
    else
      echo "FAIL: generator rule on '${name:0:20}': ${got}, validator ${want}"
      FAIL=$((FAIL + 1))
    fi
    planner_base_branch_name_valid "$name" && got=0 || got=1
    if [ "$got" -eq "$want" ]; then
      PASS=$((PASS + 1))
    else
      echo "FAIL: planner base rule on '${name:0:20}': ${got}, validator ${want}"
      FAIL=$((FAIL + 1))
    fi
  done
  echo "PASS: branch name rule table done"

  # Test R2: Branch name from derive passes validator
  echo "--- R2: derived branch name is valid ---"
  DERIVED_NAME=$(branch_directive_name_derive "INIT-42" "debt-collection-v2")
  if _validate_branch_name "$DERIVED_NAME" 2>/dev/null; then
    echo "PASS: derived name '$DERIVED_NAME' passes _validate_branch_name"
    PASS=$((PASS + 1))
  else
    echo "FAIL: derived name '$DERIVED_NAME' failed validator"
    FAIL=$((FAIL + 1))
  fi
else
  echo "SKIP: validator not found at any of the expected paths"
  echo "  Checked: plugin cache, skills lib, relative path"
fi

# ── Branch naming tests ──────────────────────────────────────────────────────

echo ""
echo "=== Branch naming tests ==="

# Test N1: Normal name derivation
echo "--- N1: normal name ---"
NAME=$(branch_directive_name_derive "INIT-42" "debt-collection-v2")
echo "  Derived: $NAME"
grep -qE '^epic/init-[0-9]+-' <<<"$NAME" && echo "PASS: normal name derived correctly" && PASS=$((PASS + 1)) || {
  echo "FAIL: unexpected name format"
  FAIL=$((FAIL + 1))
}

# Test N2: Long title truncated cleanly
echo "--- N2: long title truncated ---"
LONG_SLUG=$(python3 -c "print('x' * 70)" 2>/dev/null || printf 'x%.0s' {1..70})
NAME=$(branch_directive_name_derive "INIT-42" "$LONG_SLUG")
echo "  Derived: $NAME (${#NAME} chars)"
[ "${#NAME}" -le 60 ] && echo "PASS: truncated to 60 chars" && PASS=$((PASS + 1)) || {
  echo "FAIL: too long (${#NAME})"
  FAIL=$((FAIL + 1))
}
grep -qv -- '-$' <<<"$NAME" && echo "PASS: no trailing dash" && PASS=$((PASS + 1)) || {
  echo "FAIL: trailing dash"
  FAIL=$((FAIL + 1))
}
grep -qv '/$' <<<"$NAME" && echo "PASS: no trailing slash" && PASS=$((PASS + 1)) || {
  echo "FAIL: trailing slash"
  FAIL=$((FAIL + 1))
}

# Test N3: Title with special chars sanitized
echo "--- N3: special chars sanitized ---"
NAME=$(branch_directive_name_derive "INIT-99" "My Cool Feature!!! (2026)")
echo "  Derived: $NAME"
grep -qv '[!() ]' <<<"$NAME" && echo "PASS: special chars removed" && PASS=$((PASS + 1)) || {
  echo "FAIL: special chars remain"
  FAIL=$((FAIL + 1))
}

# Test N4: Uppercase lowered
echo "--- N4: uppercase lowered ---"
NAME=$(branch_directive_name_derive "INIT-42" "Debt-Collection-V2")
echo "  Derived: $NAME"
grep -q "^epic/init-42-debt-collection-v2$" <<<"$NAME" && echo "PASS: correctly lowercased" && PASS=$((PASS + 1)) || {
  echo "FAIL: not lowercased correctly"
  FAIL=$((FAIL + 1))
}

# Test N5: Leading char is always alphanumeric
echo "--- N5: leading char check ---"
NAME=$(branch_directive_name_derive "INIT-1" "-bad-start")
echo "  Derived: $NAME"
grep -qE '^[a-z0-9]' <<<"$NAME" && echo "PASS: valid leading char" && PASS=$((PASS + 1)) || {
  echo "FAIL: bad leading char"
  FAIL=$((FAIL + 1))
}

# Test N6: No parent path traversal
echo "--- N6: no path traversal ---"
NAME=$(branch_directive_name_derive "INIT-42" "debt-collection-v2")
if ! grep -q '\.\.' <<<"$NAME"; then
  echo "PASS: no .. in name"
  PASS=$((PASS + 1))
else
  echo "FAIL: contains .."
  FAIL=$((FAIL + 1))
fi

# ── UAT Policy (optional field) ───────────────────────────────────────────────

echo ""
echo "=== UAT Policy tests ==="

UAT_EPIC_JSON='{"initiative_id":"INIT-42","title_slug":"debt-collection","base_branch":"develop","merge_policy":"manual","sync_policy":"none","uat_policy":"epic"}'
UAT_PER_TICKET_JSON='{"initiative_id":"INIT-42","title_slug":"debt-collection","base_branch":"develop","merge_policy":"manual","sync_policy":"none","uat_policy":"per-ticket"}'
UAT_BAD_JSON='{"initiative_id":"INIT-42","title_slug":"debt-collection","base_branch":"develop","merge_policy":"manual","sync_policy":"none","uat_policy":"team"}'
UAT_ABSENT_JSON='{"initiative_id":"INIT-42","title_slug":"debt-collection","base_branch":"develop","merge_policy":"manual","sync_policy":"none"}'

echo "--- U1: uat_policy emitted when supplied ---"
OUT=$(branch_directive_generate "$UAT_EPIC_JSON")
if grep -q '^\*\*UAT Policy:\*\* epic$' <<<"$OUT"; then
  echo "PASS: UAT Policy line emitted"
  PASS=$((PASS + 1))
else
  echo "FAIL: UAT Policy line missing from output"
  echo "$OUT"
  FAIL=$((FAIL + 1))
fi

echo "--- U2: field omitted entirely when not supplied ---"
OUT=$(branch_directive_generate "$UAT_ABSENT_JSON")
if grep -q 'UAT Policy' <<<"$OUT"; then
  echo "FAIL: UAT Policy emitted although not requested — pre-existing epics must be byte-identical"
  FAIL=$((FAIL + 1))
else
  echo "PASS: no UAT Policy line when unset"
  PASS=$((PASS + 1))
fi

echo "--- U3: invalid value rejected with no output ---"
OUT=$(branch_directive_generate "$UAT_BAD_JSON" 2>/dev/null) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] && [ -z "$OUT" ]; then
  echo "PASS: invalid uat_policy rejected (rc=$rc, no output)"
  PASS=$((PASS + 1))
else
  echo "FAIL: invalid uat_policy accepted (rc=$rc, output='$OUT')"
  FAIL=$((FAIL + 1))
fi

echo "--- U4: generated epic-policy block round-trips through the validator ---"
if declare -f check_branch_directive_description >/dev/null 2>&1; then
  UAT_OUTPUT=$(branch_directive_generate "$UAT_EPIC_JSON")
  FULL_DESC="# Epic: Debt Collection

Some description text.

${UAT_OUTPUT}"
  PARSED=$(check_branch_directive_description "$FULL_DESC" 2>/dev/null) && rc=0 || rc=$?
  RESOLVED=$(echo "$PARSED" | sed -n "s/^BRANCH_DIRECTIVE_UAT_POLICY='\\(.*\\)'$/\\1/p")
  if [ "$rc" -eq 0 ] && [ "$RESOLVED" = "epic" ]; then
    echo "PASS: round-trip resolves UAT_POLICY=epic"
    PASS=$((PASS + 1))
  else
    echo "FAIL: round-trip rc=$rc resolved='$RESOLVED'"
    FAIL=$((FAIL + 1))
  fi
else
  echo "SKIP: validator not available"
fi

echo "--- U5: per-ticket round-trips as per-ticket ---"
if declare -f check_branch_directive_description >/dev/null 2>&1; then
  UAT_OUTPUT=$(branch_directive_generate "$UAT_PER_TICKET_JSON")
  PARSED=$(check_branch_directive_description "$UAT_OUTPUT" 2>/dev/null) && rc=0 || rc=$?
  RESOLVED=$(echo "$PARSED" | sed -n "s/^BRANCH_DIRECTIVE_UAT_POLICY='\\(.*\\)'$/\\1/p")
  if [ "$rc" -eq 0 ] && [ "$RESOLVED" = "per-ticket" ]; then
    echo "PASS: round-trip resolves UAT_POLICY=per-ticket"
    PASS=$((PASS + 1))
  else
    echo "FAIL: round-trip rc=$rc resolved='$RESOLVED'"
    FAIL=$((FAIL + 1))
  fi
else
  echo "SKIP: validator not available"
fi

echo "--- U6: omitted field round-trips to the per-ticket default ---"
if declare -f check_branch_directive_description >/dev/null 2>&1; then
  UAT_OUTPUT=$(branch_directive_generate "$UAT_ABSENT_JSON")
  PARSED=$(check_branch_directive_description "$UAT_OUTPUT" 2>/dev/null) && rc=0 || rc=$?
  RESOLVED=$(echo "$PARSED" | sed -n "s/^BRANCH_DIRECTIVE_UAT_POLICY='\\(.*\\)'$/\\1/p")
  if [ "$rc" -eq 0 ] && [ "$RESOLVED" = "per-ticket" ]; then
    echo "PASS: absent field resolves to per-ticket"
    PASS=$((PASS + 1))
  else
    echo "FAIL: rc=$rc resolved='$RESOLVED'"
    FAIL=$((FAIL + 1))
  fi
else
  echo "SKIP: validator not available"
fi

# ── Markdown helper sourcing tests (#228) ────────────────────────────────────
#
# _extract_md_section / _extract_field are defined in ticket-auto-pipeline's
# planned-ticket-check.sh, not here. The Epic Gen phase prompt used to call them
# without sourcing anything that defines them, so its Branch Directive
# idempotency check silently read empty and re-appended a duplicate block.

echo ""
echo "=== Markdown helper sourcing tests ==="

# Test M1: the resolver finds planned-ticket-check.sh
echo "--- M1: _resolve_planned_ticket_check resolves ---"
PTC_PATH=$(_resolve_planned_ticket_check) || true
if [ -n "$PTC_PATH" ] && [ -f "$PTC_PATH" ]; then
  echo "PASS: resolved to $PTC_PATH"
  PASS=$((PASS + 1))
else
  echo "FAIL: planned-ticket-check.sh not resolved"
  FAIL=$((FAIL + 1))
fi

# Test M2: sourcing helper makes both functions available
echo "--- M2: branch_directive_source_md_helpers declares both helpers ---"
if [ -n "$PTC_PATH" ]; then
  M2_RC=0
  branch_directive_source_md_helpers || M2_RC=$?
  if [ "$M2_RC" -eq 0 ] &&
    declare -f _extract_md_section >/dev/null 2>&1 &&
    declare -f _extract_field >/dev/null 2>&1; then
    echo "PASS: _extract_md_section and _extract_field are declared"
    PASS=$((PASS + 1))
  else
    echo "FAIL: helpers not declared after sourcing (rc=$M2_RC)"
    FAIL=$((FAIL + 1))
  fi
else
  echo "SKIP: planned-ticket-check.sh not available"
fi

# Test M3: round-trip — a generated directive is readable back out of a
# description by exactly the call convention the Epic Gen prompt uses.
# _extract_md_section takes positional args; _extract_field reads stdin.
echo "--- M3: generated directive round-trips through the md helpers ---"
if declare -f _extract_md_section >/dev/null 2>&1; then
  M3_BLOCK=$(branch_directive_generate "$VALID")
  M3_DESC="# Epic: Debt Collection

Body text that must survive extraction.

${M3_BLOCK}"
  M3_SECTION=$(_extract_md_section "$M3_DESC" "Branch Directive")
  M3_BRANCH=$(echo "$M3_SECTION" | _extract_field "Branch")
  M3_EXPECTED=$(echo "$M3_BLOCK" | _extract_field "Branch")
  if [ -n "$M3_BRANCH" ] && [ "$M3_BRANCH" = "$M3_EXPECTED" ]; then
    echo "PASS: extracted Branch='$M3_BRANCH'"
    PASS=$((PASS + 1))
  else
    echo "FAIL: extracted='$M3_BRANCH' expected='$M3_EXPECTED'"
    FAIL=$((FAIL + 1))
  fi

  # A description with no directive must extract empty — this is the branch the
  # idempotency check depends on to decide whether to append.
  M3_EMPTY=$(_extract_md_section "# Epic: no directive here" "Branch Directive")
  if [ -z "$M3_EMPTY" ]; then
    echo "PASS: absent directive extracts empty"
    PASS=$((PASS + 1))
  else
    echo "FAIL: absent directive extracted '$M3_EMPTY'"
    FAIL=$((FAIL + 1))
  fi
else
  echo "SKIP: md helpers not available"
fi

# Test M4: the Epic Gen phase prompt sources the helpers before calling them,
# and uses the positional call convention (not a stdin pipe).
echo "--- M4: Epic Gen prompt sources helpers before use ---"
PROMPTS="${LIB_DIR}/planner-phase-prompts.sh"
SOURCE_LINE=$(grep -n 'branch_directive_source_md_helpers ||' "$PROMPTS" | head -1 | cut -d: -f1)
# The invocation form only — prose and comments mentioning the name don't count.
USE_LINE=$(grep -n '$(_extract_md_section' "$PROMPTS" | head -1 | cut -d: -f1)
if [ -n "$SOURCE_LINE" ] && [ -n "$USE_LINE" ] && [ "$SOURCE_LINE" -lt "$USE_LINE" ]; then
  echo "PASS: sourced at line $SOURCE_LINE, first used at line $USE_LINE"
  PASS=$((PASS + 1))
else
  echo "FAIL: helpers used at line ${USE_LINE:-none} without a preceding source (${SOURCE_LINE:-none})"
  FAIL=$((FAIL + 1))
fi

if grep -q '|[[:space:]]*_extract_md_section' "$PROMPTS"; then
  echo "FAIL: _extract_md_section piped on stdin — it takes positional args"
  FAIL=$((FAIL + 1))
else
  echo "PASS: no stdin-piped _extract_md_section call"
  PASS=$((PASS + 1))
fi

# Test M5: a re-entering Epic Gen run (existing epic) must not exit the phase —
# the Branch Directive step (5c) needs to run afterward (#265). Render the
# rendered prompt, not just grep the source, so escaping bugs would also fail
# this test.
echo "--- M5: Epic Gen re-entry does not exit before the Branch Directive step ---"
if declare -f planner_prompt_epicgen >/dev/null 2>&1; then
  M5_RENDERED=$(planner_prompt_epicgen "INIT-265" "idea" "/tmp/planner-test-sd")

  if grep -qi 'exit agent' <<<"$M5_RENDERED"; then
    echo "FAIL: rendered prompt still instructs the agent to exit on an existing epic"
    FAIL=$((FAIL + 1))
  else
    echo "PASS: no exit-on-existing-epic instruction in the rendered prompt"
    PASS=$((PASS + 1))
  fi

  # The existing-epic branch must bind CREATED_EPIC_ID — the same variable step
  # 5c's planner_linear_get_issue call reads — not a separate existing_epic var
  # that leaves CREATED_EPIC_ID unset on the re-entry path.
  M5_EXIST_LINE=$(echo "$M5_RENDERED" | grep -n 'planner_entity_exists' | head -1 | cut -d: -f1)
  M5_BIND_LINE=$(echo "$M5_RENDERED" | grep -n 'CREATED_EPIC_ID="\$(planner_entity_get_id' | head -1 | cut -d: -f1)
  M5_5C_LINE=$(echo "$M5_RENDERED" | grep -n 'planner_linear_get_issue "\$CREATED_EPIC_ID"' | head -1 | cut -d: -f1)
  if [ -n "$M5_EXIST_LINE" ] && [ -n "$M5_BIND_LINE" ] && [ -n "$M5_5C_LINE" ] &&
    [ "$M5_BIND_LINE" -gt "$M5_EXIST_LINE" ] && [ "$M5_5C_LINE" -gt "$M5_BIND_LINE" ]; then
    echo "PASS: existing-epic path binds CREATED_EPIC_ID, reachable from step 5c"
    PASS=$((PASS + 1))
  else
    echo "FAIL: existing-epic path does not bind CREATED_EPIC_ID ahead of step 5c (exists=${M5_EXIST_LINE:-none} bind=${M5_BIND_LINE:-none} 5c=${M5_5C_LINE:-none})"
    FAIL=$((FAIL + 1))
  fi

  if grep -q 'existing_epic' <<<"$M5_RENDERED"; then
    echo "FAIL: rendered prompt still references the old existing_epic variable"
    FAIL=$((FAIL + 1))
  else
    echo "PASS: no lingering existing_epic reference"
    PASS=$((PASS + 1))
  fi

  # Every extracted bash fence must still be syntactically valid after the fix.
  M5_TMPDIR=$(mktemp -d)
  echo "$M5_RENDERED" | awk -v dir="$M5_TMPDIR" \
    '/^```bash$/{flag=1; n++; f=dir"/block-"n".sh"; next} /^```$/{flag=0; next} flag{print > f}'
  M5_BLOCK_FAIL=0
  for f in "$M5_TMPDIR"/block-*.sh; do
    [ -f "$f" ] || continue
    bash -n "$f" 2>/dev/null || M5_BLOCK_FAIL=1
  done
  rm -rf "$M5_TMPDIR"
  if [ "$M5_BLOCK_FAIL" -eq 0 ]; then
    echo "PASS: all rendered bash fences are syntactically valid"
    PASS=$((PASS + 1))
  else
    echo "FAIL: a rendered bash fence has a syntax error"
    FAIL=$((FAIL + 1))
  fi
else
  echo "SKIP: planner_prompt_epicgen not available"
fi

# Test M6 (#498): step 5c writes the description back with a real helper call,
# and step 5d sources the checker before calling it and fails loudly when it is
# missing or yields an empty branch — never `|| true` into an empty manifest.
echo "--- M6: Epic Gen 5c writes back, 5d sources the checker and fails loudly ---"
if declare -f planner_prompt_epicgen >/dev/null 2>&1; then
  M6_RENDERED=$(planner_prompt_epicgen "INIT-498" "idea" "/tmp/planner-test-sd")

  if grep -q 'Linear API update call' <<<"$M6_RENDERED"; then
    echo "FAIL: step 5c still carries the update-call placeholder"
    FAIL=$((FAIL + 1))
  elif grep -q 'planner_linear_update_issue_description "\$CREATED_EPIC_ID" "\$NEW_DESCRIPTION"' <<<"$M6_RENDERED"; then
    echo "PASS: step 5c calls planner_linear_update_issue_description"
    PASS=$((PASS + 1))
  else
    echo "FAIL: step 5c does not call planner_linear_update_issue_description"
    FAIL=$((FAIL + 1))
  fi

  M6_SRC_LINE=$(echo "$M6_RENDERED" | grep -n 'if ! branch_directive_source_checker' | head -1 | cut -d: -f1 || true)
  M6_USE_LINE=$(echo "$M6_RENDERED" | grep -n '$(check_branch_directive_description' | head -1 | cut -d: -f1 || true)
  if [ -n "$M6_SRC_LINE" ] && [ -n "$M6_USE_LINE" ] && [ "$M6_SRC_LINE" -lt "$M6_USE_LINE" ]; then
    echo "PASS: checker sourced at line $M6_SRC_LINE before use at line $M6_USE_LINE"
    PASS=$((PASS + 1))
  else
    echo "FAIL: checker used at line ${M6_USE_LINE:-none} without a preceding source (${M6_SRC_LINE:-none})"
    FAIL=$((FAIL + 1))
  fi

  if echo "$M6_RENDERED" | grep 'check_branch_directive_description "' | grep -qE '\|\| true|2>/dev/null'; then
    echo "FAIL: checker call still swallows its failure"
    FAIL=$((FAIL + 1))
  else
    echo "PASS: checker call does not swallow its failure"
    PASS=$((PASS + 1))
  fi

  # Behavioural: run the rendered step 5d fence verbatim in a fresh shell with
  # only the manifest/state-log writers stubbed.
  M6_TMP=$(mktemp -d)
  # Here-string, not `echo | awk`: awk exits early at the closing fence, and
  # under pipefail an unread echo would take SIGPIPE (GitHub #894).
  awk '/^### 5d\./{s=1} s&&/^```bash$/{f=1; next} f&&/^```$/{exit} f{print}' <<<"$M6_RENDERED" >"$M6_TMP/5d.sh"
  M6_PLUGIN_ROOT="$(cd "$LIB_DIR/.." && pwd)"
  M6_PTC="$(cd "$LIB_DIR/../../ticket-auto-pipeline/lib" 2>/dev/null && pwd)/planned-ticket-check.sh"
  M6_DIRECTIVE=$(branch_directive_generate "$VALID")

  # $1 = plugin root, $2 = EMIT_DIRECTIVE, $3 = description (NEW_DESCRIPTION)
  _m6_run() {
    (
      cd "$M6_TMP" || exit 99
      CLAUDE_PLUGIN_ROOT="$1" EMIT_DIRECTIVE="$2" NEW_DESCRIPTION="$3" \
        CREATED_EPIC_ID="CRE-1" M6_OUT="$M6_TMP/manifest.args" M6_PTC="$M6_PTC" \
        HOME="$M6_TMP/home" bash -c '
          planner_state_write() { echo "STATE $*" >>"$(dirname "$M6_OUT")/state.log"; }
          planner_manifest_source_helpers() { return 0; }
          write_epic_manifest() { printf "%s\n" "$@" >"$M6_OUT"; }
          [ -f "$M6_PTC" ] && source "$M6_PTC"
          source ./5d.sh
        '
    )
  }

  if [ ! -s "$M6_TMP/5d.sh" ] || [ ! -f "$M6_PTC" ]; then
    echo "SKIP: step 5d fence or planned-ticket-check.sh not available"
  else
    # A: a freshly appended directive lands in the manifest with branch + merge policy.
    rm -f "$M6_TMP/manifest.args" "$M6_TMP/state.log"
    M6_RC=0
    _m6_run "$M6_PLUGIN_ROOT" true "# Epic

${M6_DIRECTIVE}" >/dev/null 2>&1 || M6_RC=$?
    M6_BRANCH=$(sed -n 2p "$M6_TMP/manifest.args" 2>/dev/null || true)
    M6_MERGE=$(sed -n 4p "$M6_TMP/manifest.args" 2>/dev/null || true)
    M6_EXPECTED=$(echo "$M6_DIRECTIVE" | sed -n 's/^\*\*Branch:\*\* //p')
    if [ "$M6_RC" -eq 0 ] && [ -n "$M6_BRANCH" ] && [ "$M6_BRANCH" = "$M6_EXPECTED" ] && [ "$M6_MERGE" = "manual" ]; then
      echo "PASS: manifest written with branch='$M6_BRANCH' merge_policy='$M6_MERGE'"
      PASS=$((PASS + 1))
    else
      echo "FAIL: manifest branch='$M6_BRANCH' merge='$M6_MERGE' rc=$M6_RC (expected '$M6_EXPECTED'/manual/0)"
      FAIL=$((FAIL + 1))
    fi

    # B: checker unresolvable → phase fails, no manifest written.
    mkdir -p "$M6_TMP/root/lib"
    cp "$LIB_DIR/branch-directive-gen.sh" "$LIB_DIR/planner-plugin-cache.sh" "$M6_TMP/root/lib/"
    rm -f "$M6_TMP/manifest.args" "$M6_TMP/state.log"
    M6_RC=0
    _m6_run "$M6_TMP/root" true "# Epic

${M6_DIRECTIVE}" >/dev/null 2>&1 || M6_RC=$?
    if [ "$M6_RC" -ne 0 ] && [ ! -f "$M6_TMP/manifest.args" ] &&
      grep -q 'branch-directive-check.sh not found' "$M6_TMP/state.log" 2>/dev/null; then
      echo "PASS: missing checker fails the phase (rc=$M6_RC) with no manifest written"
      PASS=$((PASS + 1))
    else
      echo "FAIL: missing checker rc=$M6_RC manifest=$([ -f "$M6_TMP/manifest.args" ] && echo written || echo none)"
      FAIL=$((FAIL + 1))
    fi

    # C: directive expected but absent → phase fails, no empty manifest.
    rm -f "$M6_TMP/manifest.args" "$M6_TMP/state.log"
    M6_RC=0
    _m6_run "$M6_PLUGIN_ROOT" true "# Epic with no directive" >/dev/null 2>&1 || M6_RC=$?
    if [ "$M6_RC" -ne 0 ] && [ ! -f "$M6_TMP/manifest.args" ]; then
      echo "PASS: expected-but-absent directive fails the phase (rc=$M6_RC)"
      PASS=$((PASS + 1))
    else
      echo "FAIL: expected-but-absent directive rc=$M6_RC, manifest still written"
      FAIL=$((FAIL + 1))
    fi

    # D: no directive requested → manifest written with an empty branch (correct).
    rm -f "$M6_TMP/manifest.args" "$M6_TMP/state.log"
    M6_RC=0
    _m6_run "$M6_PLUGIN_ROOT" false "# Epic with no directive" >/dev/null 2>&1 || M6_RC=$?
    if [ "$M6_RC" -eq 0 ] && [ -f "$M6_TMP/manifest.args" ] && [ -z "$(sed -n 2p "$M6_TMP/manifest.args")" ]; then
      echo "PASS: skipped directive still writes a branch-less manifest"
      PASS=$((PASS + 1))
    else
      echo "FAIL: skipped directive rc=$M6_RC"
      FAIL=$((FAIL + 1))
    fi

    # E: no directive requested and checker unresolvable → still a branch-less
    # manifest; the checker is only required when a directive is expected.
    rm -f "$M6_TMP/manifest.args" "$M6_TMP/state.log"
    M6_RC=0
    _m6_run "$M6_TMP/root" false "# Epic with no directive" >/dev/null 2>&1 || M6_RC=$?
    if [ "$M6_RC" -eq 0 ] && [ -f "$M6_TMP/manifest.args" ] && [ -z "$(sed -n 2p "$M6_TMP/manifest.args")" ]; then
      echo "PASS: skipped directive does not require the checker"
      PASS=$((PASS + 1))
    else
      echo "FAIL: skipped directive with missing checker rc=$M6_RC"
      FAIL=$((FAIL + 1))
    fi
  fi

  # Behavioural, step 5c: a failed or empty live read must never reach the
  # update helper — otherwise the epic body is overwritten with only the
  # directive. Runs the rendered 5c fence verbatim with Linear calls stubbed.
  # Here-string, not `echo | awk`: awk exits early at the closing fence, and
  # under pipefail an unread echo would take SIGPIPE (GitHub #894).
  awk '/^### 5c\./{s=1} s&&/^```bash$/{f=1; next} f&&/^```$/{exit} f{print}' <<<"$M6_RENDERED" >"$M6_TMP/5c.sh"

  # $1 = get_issue mode (fail|null|empty|ok)
  _m6_run_5c() {
    (
      cd "$M6_TMP" || exit 99
      M6_GET_MODE="$1" M6_DIR="$M6_TMP" M6_LIB="$LIB_DIR" M6_PTC="$M6_PTC" \
        HOME="$M6_TMP/home" bash -c '
          source "$M6_LIB/branch-directive-gen.sh"
          [ -f "$M6_PTC" ] && source "$M6_PTC"
          planner_manifest_source_helpers() { return 1; }
          planner_state_write() { echo "STATE $*" >>"$M6_DIR/state5c.log"; }
          planner_linear_get_issue() {
            case "$M6_GET_MODE" in
            fail) echo "{\"errors\":[{\"message\":\"boom\"}]}"; return 1 ;;
            null) echo "{\"errors\":[{\"message\":\"boom\"}],\"data\":null}" ;;
            empty) echo "{\"data\":{\"issue\":{\"description\":\"\"}}}" ;;
            ok) echo "{\"data\":{\"issue\":{\"description\":\"# Epic body\"}}}" ;;
            esac
          }
          planner_linear_update_issue_description() {
            echo "$2" >"$M6_DIR/updated"
            echo "{\"data\":{\"issueUpdate\":{\"success\":true}}}"
          }
          EMIT_DIRECTIVE=true CREATED_EPIC_ID=CRE-1 OVERRIDE_REASON="" REASON=test
          source ./5c.sh
        '
    )
  }

  if [ ! -s "$M6_TMP/5c.sh" ] || [ ! -f "$M6_PTC" ]; then
    echo "SKIP: step 5c fence or planned-ticket-check.sh not available"
  else
    for M6_MODE in fail null empty; do
      rm -f "$M6_TMP/updated" "$M6_TMP/state5c.log"
      M6_RC=0
      _m6_run_5c "$M6_MODE" >/dev/null 2>&1 || M6_RC=$?
      if [ "$M6_RC" -ne 0 ] && [ ! -f "$M6_TMP/updated" ] &&
        grep -q 'branch-directive fail' "$M6_TMP/state5c.log" 2>/dev/null; then
        echo "PASS: live read '$M6_MODE' stops 5c before any update (rc=$M6_RC)"
        PASS=$((PASS + 1))
      else
        echo "FAIL: live read '$M6_MODE' rc=$M6_RC updated=$([ -f "$M6_TMP/updated" ] && echo yes || echo no)"
        FAIL=$((FAIL + 1))
      fi
    done

    # Positive control: a good read appends the directive to the existing body.
    rm -f "$M6_TMP/updated" "$M6_TMP/state5c.log"
    M6_RC=0
    _m6_run_5c ok >/dev/null 2>&1 || M6_RC=$?
    if [ "$M6_RC" -eq 0 ] && grep -q '^# Epic body$' "$M6_TMP/updated" 2>/dev/null &&
      grep -q '^## Branch Directive$' "$M6_TMP/updated"; then
      echo "PASS: good live read appends the directive to the existing body"
      PASS=$((PASS + 1))
    else
      echo "FAIL: good live read rc=$M6_RC updated=$(cat "$M6_TMP/updated" 2>/dev/null | head -c 80)"
      FAIL=$((FAIL + 1))
    fi
  fi
  rm -rf "$M6_TMP"
else
  echo "SKIP: planner_prompt_epicgen not available"
fi

# ── Summary ───────────────────────────────────────────────────────────────────

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ] && echo "All generator tests passed." || echo "Some tests FAILED."
exit "$FAIL"
