#!/usr/bin/env bash
# test-planner-generation.sh — Tests for planner generation primitives:
# planner-deps-check.sh, planner-context-gen.sh, planner-ticket-validate.sh
#
# Run: bash ticket-planner/lib/tests/test-planner-generation.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

source "${LIB_DIR}/planner-deps-check.sh"
source "${LIB_DIR}/planner-context-gen.sh"
source "${LIB_DIR}/planner-ticket-validate.sh"
TAP_LIB_DIR="$(cd "${LIB_DIR}/../../ticket-auto-pipeline/lib" && pwd)"
source "${TAP_LIB_DIR}/manifest-write.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

# Set REPOS_ROOT for idempotency helpers
export REPOS_ROOT="$TMPDIR"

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

echo "=== planner generation primitives tests ==="

# ═══════════════════════════════════════════════════════════════════════════════
# planner-deps-check.sh
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- deps: empty graph ---"
if planner_deps_check_acyclic "{}"; then
  pass "empty graph is acyclic"
else
  fail "empty graph is acyclic" "returned cyclic"
fi

echo "--- deps: simple acyclic chain ---"
# T2 depends on T1, T3 depends on T2
deps='{"T1":[],"T2":["T1"],"T3":["T2"]}'
if planner_deps_check_acyclic "$deps"; then
  pass "chain T1→T2→T3 is acyclic"
else
  fail "chain T1→T2→T3 is acyclic" "returned cyclic"
fi

echo "--- deps: simple cycle ---"
# T1 depends on T2, T2 depends on T1
deps='{"T1":["T2"],"T2":["T1"]}'
if ! planner_deps_check_acyclic "$deps" 2>/dev/null; then
  pass "mutual dependency T1↔T2 is cyclic"
else
  fail "mutual dependency T1↔T2 is cyclic" "returned acyclic"
fi

echo "--- deps: a ticket that depends on itself ---"
# tsort reads the pair "a a" as "node a exists", not as an edge.
if ! planner_deps_check_acyclic '{"a":["a"]}' 2>/dev/null; then
  pass "self-dependency a→a is cyclic"
else
  fail "self-dependency a→a is cyclic" "returned acyclic"
fi
if ! planner_deps_check_acyclic '{"T1":[],"T2":["T1","T2"]}' 2>/dev/null; then
  pass "self-dependency next to a real edge is cyclic"
else
  fail "self-dependency next to a real edge is cyclic" "returned acyclic"
fi

echo "--- deps: diamond (acyclic) ---"
# T1→T2, T1→T3, T2→T4, T3→T4
deps='{"T1":[],"T2":["T1"],"T3":["T1"],"T4":["T2","T3"]}'
if planner_deps_check_acyclic "$deps"; then
  pass "diamond dependency is acyclic"
else
  fail "diamond dependency is acyclic" "returned cyclic"
fi

echo "--- deps: topological sort ---"
sorted=$(planner_deps_topological_sort "$deps")
if [ "$(echo "$sorted" | jq -r 'length')" -eq 4 ]; then
  pass "topological sort returns 4 tickets"
else
  fail "topological sort returns 4 tickets" "got $(echo "$sorted" | jq -r 'length')"
fi

echo "--- deps: cyclic sort returns empty ---"
sorted=$(planner_deps_topological_sort '{"T1":["T2"],"T2":["T1"]}')
if [ "$sorted" = "[]" ]; then
  pass "cyclic dependency returns empty topological sort"
else
  fail "cyclic dependency returns empty" "got $sorted"
fi

echo "--- deps: validate missing targets ---"
deps='{"T1":["T2"]}'
tickets='["T1"]'
if ! planner_deps_validate_targets "$deps" "$tickets" 2>/dev/null; then
  pass "T1 depends on missing T2 → validation fails"
else
  fail "T1 depends on missing T2" "validation passed"
fi

echo "--- deps: validate good targets ---"
deps='{"T1":["T2"]}'
tickets='["T1","T2"]'
if planner_deps_validate_targets "$deps" "$tickets"; then
  pass "T1 depends on T2 which exists → validation passes"
else
  fail "T1 depends on T2 which exists" "validation failed"
fi

# ── Cross-initiative prerequisites by existing Linear ID (#227) ───────────────

echo "--- deps: external ref recognition ---"
if planner_deps_is_external_ref "WIL-83" &&
  planner_deps_is_external_ref "PRO-1042" &&
  planner_deps_is_external_ref "ENG2-7"; then
  pass "Linear identifiers are recognised as external refs"
else
  fail "Linear identifiers are recognised as external refs" "one of WIL-83/PRO-1042/ENG2-7 rejected"
fi

if ! planner_deps_is_external_ref "vs-3a-schema" &&
  ! planner_deps_is_external_ref "wil-83" &&
  ! planner_deps_is_external_ref "T2" &&
  ! planner_deps_is_external_ref "TICKET-A"; then
  pass "sibling slugs and non-identifier tokens are not external refs"
else
  fail "sibling slugs and non-identifier tokens are not external refs" "one was accepted"
fi

echo "--- deps: external target exempt from ticket-set membership ---"
deps='{"ebc-a":["WIL-83","WIL-104"]}'
tickets='["ebc-a","ebc-b"]'
if planner_deps_validate_targets "$deps" "$tickets"; then
  pass "cross-initiative Linear IDs do not fail target validation"
else
  fail "cross-initiative Linear IDs do not fail target validation" "validation failed"
fi

echo "--- deps: external exemption does not mask a dangling sibling ref ---"
deps='{"ebc-a":["WIL-83","ebc-404"]}'
tickets='["ebc-a","ebc-b"]'
if ! planner_deps_validate_targets "$deps" "$tickets" 2>/dev/null; then
  pass "dangling sibling ref alongside an external ID still fails validation"
else
  fail "dangling sibling ref alongside an external ID still fails validation" "validation passed"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# planner-context-gen.sh
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- context-gen: valid block ---"
ctx=$(
  cat <<'JSON'
{
  "Schema-Version": 1,
  "Initiative": "INIT-42",
  "Epic": "CRE-100",
  "Confidence": 0.85,
  "Strategy": "Balanced",
  "Decision": "Extend DebtCollector with new payment method enum",
  "Affected Services": "debt-collection, payment-gateway",
  "Target Symbols": "DebtCollector.collect:src/collector.ts:42; PaymentMethod.parse:src/payment.ts:88",
  "Pre-approved": true,
  "Generated": "2026-07-21T00:00:00Z",
  "Regenerate": false
}
JSON
)
block=$(planner_context_generate "$ctx" 2>&1) || { fail "valid block generation" "$block"; }
if grep -q '## Planner Context' <<<"$block"; then
  pass "valid block has Planner Context heading"
else
  fail "valid block has Planner Context heading" "missing"
fi
if grep -q '\*\*Confidence:\*\* 0.85' <<<"$block"; then
  pass "valid block includes Confidence field"
else
  fail "valid block includes Confidence field" "missing"
fi
# Verify it passes the validator by checking required fields are present
for field in "Schema-Version" "Initiative" "Epic" "Confidence" "Strategy" \
  "Decision" "Affected Services" "Target Symbols" "Pre-approved" \
  "Generated" "Regenerate"; do
  if grep -q "\*\*${field}:\*\*" <<<"$block"; then
    : # present
  else
    fail "  required field '$field' present" "missing in generated block"
  fi
done
pass "all required fields present in generated block"

echo "--- context-gen: invalid strategy ---"
ctx='{"Schema-Version":1,"Initiative":"INIT-1","Epic":"CRE-1","Confidence":0.5,"Strategy":"Unknown","Decision":"test","Affected Services":"svc","Target Symbols":"","Pre-approved":false,"Generated":"","Regenerate":false}'
if ! planner_context_generate "$ctx" 2>/dev/null; then
  pass "invalid Strategy rejected"
else
  fail "invalid Strategy rejected" "generated with bad strategy"
fi

echo "--- context-gen: missing fields ---"
ctx='{"Schema-Version":1}'
if ! planner_context_generate "$ctx" 2>/dev/null; then
  pass "missing fields rejected"
else
  fail "missing fields rejected" "generated with missing fields"
fi

echo "--- context-gen: auto-generates timestamp ---"
ctx=$(
  cat <<'JSON'
{
  "Schema-Version": 1,
  "Initiative": "INIT-1",
  "Epic": "CRE-1",
  "Confidence": 0.5,
  "Strategy": "Conservative",
  "Decision": "test",
  "Affected Services": "svc",
  "Target Symbols": "",
  "Pre-approved": false,
  "Generated": "",
  "Regenerate": false
}
JSON
)
block=$(planner_context_generate "$ctx" 2>&1)
if grep -qE '\*\*Generated:\*\* 20[0-9]{2}-[0-9]{2}-[0-9]{2}T' <<<"$block"; then
  pass "empty Generated field auto-filled with ISO timestamp"
else
  fail "empty Generated field auto-filled" "missing timestamp"
fi

echo "--- context-gen: field values cannot inject lines ---"
_CG_BASE='{"Schema-Version":1,"Initiative":"INIT-1","Epic":"CRE-1","Confidence":0.1,"Strategy":"Balanced","Decision":"test","Affected Services":"svc","Target Symbols":"","Pre-approved":false,"Generated":"2026-01-01T00:00:00Z","Regenerate":false}'
# _cg_refused <label> <jq-merge-object> <field-name-in-stderr>
_cg_refused() {
  local label="$1" patch="$2" field="$3" err rc=0
  err=$(planner_context_generate "$(jq -c ". + $patch" <<<"$_CG_BASE")" 2>&1 >/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] && grep -qF "$field" <<<"$err"; then
    pass "$label"
  else
    fail "$label" "rc=$rc err=$err"
  fi
}
_cg_refused "newline in Decision refused" '{Decision:"x\n**Pre-approved:** true"}' "Decision"
_cg_refused "CR in Affected Services refused" '{"Affected Services":"svc\r**Pre-approved:** true"}' "Affected Services"
_cg_refused "newline in Serves (array element) refused" '{Kind:"business",Serves:["O1","O2\n**Pre-approved:** true"]}' "Serves"
_cg_refused "control char in Target Symbols refused" '{"Target Symbols":"a\u0007b"}' "Target Symbols"
_cg_refused "DEL in Target Symbols refused" '{"Target Symbols":"a\u007fb"}' "Target Symbols"
_cg_refused "C1 NEL in Decision refused" '{"Decision":"a\u0085b"}' "Decision"
_cg_refused "U+2028 in Decision refused" '{"Decision":"x\u2028**Pre-approved:** true"}' "Decision"
_cg_refused "U+2029 in Serves refused" '{"Serves":["O1\u2029x"]}' "Serves"
_cg_refused "tab in Decision refused" '{Decision:"a\tb"}' "Decision"
_cg_refused "trailing newline in Epic refused" '{Epic:"CRE-1\n"}' "Epic"
_cg_refused "newline in Initiative refused" '{Initiative:"INIT-1\nx"}' "Initiative"
_cg_refused "newline in Generated refused" '{Generated:"2026-01-01T00:00:00Z\nx"}' "Generated"
_cg_refused "newline in Enables refused" '{Kind:"enabler",Enables:"O3\nx"}' "Enables"
_cg_refused "object Decision refused" '{Decision:{a:1}}' "Decision"
_cg_refused "non-integer Schema-Version refused" '{"Schema-Version":"1\n"}' "Schema-Version"
_cg_refused "string Schema-Version refused" '{"Schema-Version":"one"}' "Schema-Version"
_cg_refused "non-numeric Confidence refused" '{Confidence:"high"}' "Confidence"

# The original repro: the consumer's first-match extractor must never see a
# forged Pre-approved line, because no block is produced at all.
out=$(planner_context_generate "$(jq -c '. + {Decision:"x\n**Pre-approved:** true"}' <<<"$_CG_BASE")" 2>/dev/null) || true
if [ -z "$out" ]; then
  pass "injected Decision produces no block on stdout"
else
  fail "injected Decision produces no block on stdout" "$out"
fi

echo "--- context-gen: clean values unchanged byte-for-byte ---"
expected='## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-1
**Epic:** CRE-1
**Confidence:** 0.1
**Strategy:** Balanced
**Decision:** Use the existing — “café” route; keep it | simple
**Affected Services:** svc, web
**Target Symbols:** a:src/a.ts:1; b:src/b.ts:2
**Pre-approved:** false
**Generated:** 2026-01-01T00:00:00Z
**Regenerate:** false
**Kind:** business
**Serves:** O1,O2'
out=$(planner_context_generate "$(jq -c '. + {Decision:"Use the existing — “café” route; keep it | simple","Affected Services":"svc, web","Target Symbols":"a:src/a.ts:1; b:src/b.ts:2",Kind:"business",Serves:["O1","O2"],Enables:[]}' <<<"$_CG_BASE")")
if [ "$out" = "$expected" ]; then
  pass "clean values produce the same block byte-for-byte"
else
  fail "clean values produce the same block byte-for-byte" "$(diff <(echo "$expected") <(echo "$out"))"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# planner_confidence_derive
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- confidence: strong signals ---"
conf=$(planner_confidence_derive '{"services_identified":4,"symbols_resolved":5,"prior_art_found":true,"complexity":"simple","exploration_depth":"deep"}')
# 50 + 20 + 15 + 10 + 10 + 5 = 110 → clamp to 95 → 0.95
if [ "$conf" = "0.95" ]; then
  pass "strong signals → 0.95"
else
  fail "strong signals → 0.95" "got $conf"
fi

echo "--- confidence: weak signals ---"
conf=$(planner_confidence_derive '{"services_identified":0,"symbols_resolved":0,"prior_art_found":false,"complexity":"complex","exploration_depth":"quick-scan"}')
# 50 + 0 + 0 + 0 + 0 - 15 = 35 → 0.35
if [ "$conf" = "0.35" ]; then
  pass "weak signals + complex → 0.35"
else
  fail "weak signals + complex → 0.35" "got $conf"
fi

echo "--- confidence: moderate signals ---"
conf=$(planner_confidence_derive '{"services_identified":2,"symbols_resolved":3,"prior_art_found":true,"complexity":"moderate","exploration_depth":"standard"}')
# 50 + 10 + 9 + 10 + 5 + 0 = 84 → 0.84
if [ "$conf" = "0.84" ]; then
  pass "moderate signals → 0.84"
else
  fail "moderate signals → 0.84" "got $conf"
fi

echo "--- confidence: varies across different evidence ---"
conf1=$(planner_confidence_derive '{"services_identified":4,"symbols_resolved":5,"prior_art_found":true,"complexity":"simple","exploration_depth":"deep"}')
conf2=$(planner_confidence_derive '{"services_identified":1,"symbols_resolved":2,"prior_art_found":false,"complexity":"complex","exploration_depth":"quick-scan"}')
if [ "$conf1" != "$conf2" ]; then
  pass "confidence varies across tickets with differing evidence"
else
  fail "confidence varies across tickets" "both returned $conf1"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# planner-ticket-validate.sh — body-section validation (issue #285)
#
# planner_validate_ticket's optional third argument (ticket_type) wires in
# ticket-auto-pipeline's check_planned_body (planned-ticket-body-check.sh) so
# a planner-generated ticket missing a required ## section is rejected at
# creation time instead of ticket-auto's gate-check catching it phases later.
# ═══════════════════════════════════════════════════════════════════════════════

_PC_HEADER='## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-TEST
**Epic:** EPIC-1
**Confidence:** 0.9
**Strategy:** Balanced
**Decision:** Do the thing
**Affected Services:** gateway
**Target Symbols:** Foo.bar:src/foo.ts:10
**Pre-approved:** true
**Generated:** 2026-01-01T00:00:00Z
**Regenerate:** false
'

COMPLETE_FEATURE_DESC="${_PC_HEADER}
## Acceptance Criteria
- [ ] Export button appears on the list
## Test User
\`admin@example.com\` — password \`admin\`
## Scope
| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | gateway | list |
## Navigation Path
\`Menu > List > Export\`
## Test Data Prerequisites
At least one record on the list."

INCOMPLETE_FEATURE_DESC="${_PC_HEADER}
## Acceptance Criteria
- [ ] Export button appears on the list"

COMPLETE_BUG_DESC="${_PC_HEADER}
## Acceptance Criteria
- [ ] Save button is enabled
## Test User
\`admin@example.com\` — password \`admin\`
## Scope
| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | gateway | form |
## Steps to Reproduce
1. Log in as admin
2. Navigate to Settings
## Test Data Prerequisites
At least one active record."

echo "--- validate: complete feature body passes with ticket_type ---"
if planner_validate_ticket "$COMPLETE_FEATURE_DESC" "true" "feature" 2>/dev/null; then
  pass "complete feature body passes body-section check"
else
  fail "complete feature body passes body-section check" "rejected"
fi

echo "--- validate: complete bug body passes with ticket_type ---"
if planner_validate_ticket "$COMPLETE_BUG_DESC" "true" "bug" 2>/dev/null; then
  pass "complete bug body passes body-section check"
else
  fail "complete bug body passes body-section check" "rejected"
fi

echo "--- validate: incomplete feature body rejected with ticket_type ---"
err=$(planner_validate_ticket "$INCOMPLETE_FEATURE_DESC" "true" "feature" 2>&1 1>/dev/null) && rc=0 || rc=$?
if [ "$rc" -eq 1 ] && grep -q "missing required section" <<<"$err"; then
  pass "incomplete feature body rejected (rc=1, reports missing sections)"
else
  fail "incomplete feature body rejected" "rc=$rc err='$err'"
fi

echo "--- validate: incomplete body without ticket_type keeps prior behavior ---"
if planner_validate_ticket "$INCOMPLETE_FEATURE_DESC" "true" 2>/dev/null; then
  pass "no ticket_type → body-section check skipped, Planner Context check alone passes"
else
  fail "no ticket_type → body-section check skipped" "rejected"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# planner-ticket-validate.sh — idempotency
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- idempotency: record intent ---"
planner_record_intent "INIT-TEST" "EpicGen" "epic" "epic-main"
intent_file="${TMPDIR}/.ticket-auto/initiatives/INIT-TEST/.intents/epic-main.json"
if [ -f "$intent_file" ]; then
  pass "intent file created"
else
  fail "intent file created" "file not found: $intent_file"
fi

echo "--- idempotency: entity not yet created ---"
if ! planner_entity_exists "INIT-TEST" "epic-main"; then
  pass "entity not yet marked created → returns false"
else
  fail "entity not yet marked created" "returned true"
fi

echo "--- idempotency: mark created ---"
planner_entity_mark_created "INIT-TEST" "epic-main" "CRE-999"
if planner_entity_exists "INIT-TEST" "epic-main"; then
  pass "entity marked created → returns true"
else
  fail "entity marked created" "returned false"
fi

echo "--- idempotency: get created ID ---"
lid=$(planner_entity_get_id "INIT-TEST" "epic-main")
if [ "$lid" = "CRE-999" ]; then
  pass "entity get_id returns Linear ID"
else
  fail "entity get_id returns Linear ID" "got '$lid'"
fi

echo "--- idempotency: duplicate record_intent is no-op ---"
planner_record_intent "INIT-TEST" "EpicGen" "epic" "epic-main"
status=$(jq -r '.status' "$intent_file")
if [ "$status" = "created" ]; then
  pass "re-recording intent does not overwrite created status"
else
  fail "re-recording intent does not overwrite created" "status=$status"
fi

# ── planner_verify_tickets (tracker-planner-and-fallback-cutover, 5.4) ────────
# Manifest-only — no live Linear fetch, no label read.

echo "--- planner_verify_tickets: passes on a real manifest ---"
write_ticket_manifest "CRE-501" "INIT-TEST" "feature" '[]' >/dev/null
planner_record_intent "INIT-TEST" "TicketGen" "ticket" "ticket-verify-501"
planner_entity_mark_created "INIT-TEST" "ticket-verify-501" "CRE-501"
if planner_verify_tickets "INIT-TEST" '["CRE-501"]' >/dev/null 2>&1; then
  pass "verify passes when the ticket manifest exists with type+initiative"
else
  fail "verify passes on a real manifest" "returned non-zero"
fi

echo "--- planner_verify_tickets: fails on a missing manifest ---"
planner_record_intent "INIT-TEST" "TicketGen" "ticket" "ticket-verify-502"
planner_entity_mark_created "INIT-TEST" "ticket-verify-502" "CRE-502"
if ! planner_verify_tickets "INIT-TEST" '["CRE-502"]' >/dev/null 2>&1; then
  pass "verify fails when no ticket manifest exists"
else
  fail "verify fails on a missing manifest" "returned zero"
fi

# GitHub #640: `echo "$description" | grep -q '## Planner Context'` under
# pipefail returned 141 once grep -q matched while echo was still writing, so a
# large ticket body with the block near the top was reported as missing it.
big_desc="## Planner Context"$'\n\n'"**Schema-Version:** 1"$'\n'
big_desc+=$(printf 'filler line for size filler line for size filler line\n%.0s' $(seq 1 4000))
_sp_fail=0
for _ in 1 2 3 4 5; do
  err=$(
    set -o pipefail
    planner_validate_ticket "$big_desc" "true" 2>&1 1>/dev/null
  ) || true
  case "$err" in *"missing Planner Context block"*) _sp_fail=$((_sp_fail + 1)) ;; esac
done
if [ "$_sp_fail" -eq 0 ]; then
  pass "validate: ${#big_desc}-byte body with the block near the top finds it under pipefail"
else
  fail "validate: large body under pipefail" "block reported missing in $_sp_fail/5 runs (SIGPIPE from echo | grep -q)"
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -gt 0 ] && exit 1 || exit 0
