#!/usr/bin/env bash
# test-planner-ticketgen-manifest.sh — Tests for
# planner_ticketgen_manifest_ensure (branch-directive-gen.sh) and its two call
# sites in the Ticket Gen prompt.
#
# The ticket manifest is what dispatch reads. Ticket Gen wrote it only in the
# branch that creates the ticket, so a run that stopped between the create
# and the manifest write left a ticket no later run could finish:
# planner_verify_tickets fails on the missing manifest on every re-entry.
#
# Pinned here:
#   1. With no manifest the function writes one and adds the child to the
#      epic manifest once; a second call changes nothing.
#   2. A manifest that exists is never rewritten (the pipeline owns its other
#      fields); the child is still added.
#   3. With no epic manifest it warns and returns 1, and the ticket manifest
#      is still written.
#   4. After it ran, planner_verify_tickets passes for a ticket whose
#      manifest was missing.
#   5. The Ticket Gen prompt calls it in the branch that skips an existing
#      ticket and in the branch that creates one, and writes the manifest
#      nowhere else.
#
# Run: bash ticket-planner/lib/tests/test-planner-ticketgen-manifest.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"
export CLAUDE_PLUGIN_ROOT
CLAUDE_PLUGIN_ROOT="$(cd "$LIB_DIR/.." && pwd)"

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-router.sh"
source "${LIB_DIR}/planner-ticket-validate.sh"
source "${LIB_DIR}/branch-directive-gen.sh"
source "${LIB_DIR}/planner-phase-prompts.sh"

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

INIT="INIT-1700000000-8101"
EPIC="CRE-800"
planner_state_init "$INIT" "an idea" >/dev/null
planner_manifest_source_helpers || {
  echo "FATAL: manifest-write.sh not found beside this checkout" >&2
  exit 1
}
write_epic_manifest "$EPIC" "epic/cre-800" "per-ticket" "auto" >/dev/null
tm() { echo "${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}/tickets/$1/planner/manifest.json"; }
em="${REPOS_ROOT}/.ticket-auto/initiatives/${EPIC}/epic/manifest.json"
children() { jq -c '.children' "$em"; }

echo "=== planner ticketgen manifest tests ==="

if ! declare -f planner_ticketgen_manifest_ensure >/dev/null; then
  fail "planner_ticketgen_manifest_ensure is defined" "missing"
else
  echo "--- no manifest yet ---"
  rc=0
  planner_ticketgen_manifest_ensure "$INIT" "$EPIC" "CRE-801" "feature" CRE-700 CRE-701 2>"${WORK}/err" || rc=$?
  if [ "$rc" = 0 ] && [ "$(jq -c '[.type, .initiative, .blocked_by, .dispatch]' "$(tm CRE-801)" 2>/dev/null)" = "[\"feature\",\"${INIT}\",[\"CRE-700\",\"CRE-701\"],false]" ]; then
    pass "the manifest is written with type, initiative and blocked_by"
  else
    fail "the manifest is written with type, initiative and blocked_by" "rc=$rc $(cat "$(tm CRE-801)" 2>&1) $(cat "${WORK}/err")"
  fi
  [ "$(children)" = '["CRE-801"]' ] && pass "the child is added to the epic manifest" ||
    fail "the child is added to the epic manifest" "$(children)"

  cp "$(tm CRE-801)" "${WORK}/before.json"
  planner_ticketgen_manifest_ensure "$INIT" "$EPIC" "CRE-801" "feature" CRE-700 CRE-701 2>/dev/null
  if cmp -s "$(tm CRE-801)" "${WORK}/before.json" && [ "$(children)" = '["CRE-801"]' ]; then
    pass "a second call changes nothing and adds no second child"
  else
    fail "a second call changes nothing and adds no second child" "$(children)"
  fi

  rc=0
  planner_ticketgen_manifest_ensure "$INIT" "$EPIC" "CRE-802" "chore" 2>/dev/null || rc=$?
  [ "$rc" = 0 ] && [ "$(jq -c '.blocked_by' "$(tm CRE-802)" 2>/dev/null)" = "[]" ] &&
    pass "no dependency gives an empty blocked_by" || fail "no dependency gives an empty blocked_by" "rc=$rc"

  echo "--- a manifest that exists ---"
  write_ticket_manifest "CRE-803" "$INIT" "bug" '["CRE-1"]' >/dev/null
  jq -c '. + {stage: "Review", rev: 7}' "$(tm CRE-803)" >"${WORK}/m.json" && cp "${WORK}/m.json" "$(tm CRE-803)"
  cp "$(tm CRE-803)" "${WORK}/before.json"
  rc=0
  planner_ticketgen_manifest_ensure "$INIT" "$EPIC" "CRE-803" "feature" CRE-2 2>/dev/null || rc=$?
  if [ "$rc" = 0 ] && cmp -s "$(tm CRE-803)" "${WORK}/before.json"; then
    pass "an existing manifest is not rewritten"
  else
    fail "an existing manifest is not rewritten" "rc=$rc $(cat "$(tm CRE-803)")"
  fi
  [ "$(children)" = '["CRE-801","CRE-802","CRE-803"]' ] && pass "its child is still added" ||
    fail "its child is still added" "$(children)"

  echo "--- no epic manifest ---"
  rc=0
  planner_ticketgen_manifest_ensure "$INIT" "CRE-899" "CRE-804" "feature" 2>"${WORK}/err" || rc=$?
  if [ "$rc" = 1 ] && grep -q "WARNING" "${WORK}/err" && [ -f "$(tm CRE-804)" ]; then
    pass "rc 1 and a warning; the ticket manifest is still written"
  else
    fail "rc 1 and a warning; the ticket manifest is still written" "rc=$rc $(cat "${WORK}/err")"
  fi

  echo "--- the interrupted run ---"
  planner_record_intent "$INIT" "TicketGen" "ticket" "ticket-late"
  planner_entity_mark_created "$INIT" "ticket-late" "CRE-805"
  if planner_verify_tickets "$INIT" '["CRE-805"]' >/dev/null 2>&1; then
    fail "before: a created ticket with no manifest does not verify" "verified"
  else
    pass "before: a created ticket with no manifest does not verify"
  fi
  planner_ticketgen_manifest_ensure "$INIT" "$EPIC" "CRE-805" "feature" 2>/dev/null
  if planner_verify_tickets "$INIT" '["CRE-805"]' >/dev/null 2>&1; then
    pass "after: it verifies"
  else
    fail "after: it verifies" "$(planner_verify_tickets "$INIT" '["CRE-805"]' 2>&1)"
  fi
fi

echo "--- the Ticket Gen prompt ---"
PROMPT=$(planner_prompt_ticketgen "$INIT" "an idea" "${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}")
skip_branch=$(sed -n '/Ticket already exists:/,/^    continue$/p' <<<"$PROMPT")
if grep -qF 'planner_ticketgen_manifest_ensure "'"$INIT"'" "$EPIC_ID" "$existing_ticket" "$TYPE_LABEL" ${TICKET_DEPS}' <<<"$skip_branch"; then
  pass "the branch that skips an existing ticket ensures its manifest"
else
  fail "the branch that skips an existing ticket ensures its manifest" "$(grep -n 'manifest' <<<"$skip_branch")"
fi
if grep -qF 'planner_ticketgen_manifest_ensure "'"$INIT"'" "$EPIC_ID" "$CREATED_TICKET_ID" "$TYPE_LABEL" ${TICKET_DEPS}' <<<"$PROMPT"; then
  pass "the branch that creates a ticket ensures its manifest"
else
  fail "the branch that creates a ticket ensures its manifest" "no call"
fi
if ! grep -qE '^[[:space:]]*(write_ticket_manifest|add_epic_manifest_child) ' <<<"$PROMPT"; then
  pass "the prompt writes the ticket manifest nowhere else"
else
  fail "the prompt writes the ticket manifest nowhere else" "$(grep -nE '^[[:space:]]*(write_ticket_manifest|add_epic_manifest_child) ' <<<"$PROMPT")"
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
