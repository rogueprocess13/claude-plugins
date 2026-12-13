#!/usr/bin/env bash
# test-manifest-write.sh — unit tests for lib/manifest-write.sh
# Usage: bash test-manifest-write.sh
set -eo pipefail

# These tests write approvals the way a person's approval is recorded
# (provenance human), in-process. The writer refuses that in an agent or
# fleetd-worker session, so the suite drops those variables: the environment
# of a person, the same seam test-regression-risk.sh uses.
unset CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$LIB_DIR/manifest-write.sh"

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

TMP_ROOT=$(mktemp -d)
export REPOS_ROOT="$TMP_ROOT"
trap 'rm -rf "$TMP_ROOT"' EXIT

# ── write_ticket_manifest + initiative index ────────────────────────────────

write_ticket_manifest "TEST-1" "INIT-1" "bug" '["TEST-0"]'
[ "$(get_ticket_manifest_field TEST-1 type)" = "bug" ] && _pass "write_ticket_manifest: type field" ||
  _fail "write_ticket_manifest: type field"
[ "$(get_ticket_manifest_field TEST-1 initiative)" = "INIT-1" ] && _pass "write_ticket_manifest: initiative field" ||
  _fail "write_ticket_manifest: initiative field"
[ "$(get_ticket_manifest_field TEST-1 blocked_by)" = '["TEST-0"]' ] && _pass "write_ticket_manifest: blocked_by field" ||
  _fail "write_ticket_manifest: blocked_by field"
[ "$(get_ticket_manifest_field TEST-1 dispatch)" = "false" ] && _pass "write_ticket_manifest: dispatch starts false" ||
  _fail "write_ticket_manifest: dispatch should start false"
[ -f "$REPOS_ROOT/.ticket-auto/initiatives/_index/TEST-1.initiative" ] && _pass "write_ticket_manifest: initiative index written" ||
  _fail "write_ticket_manifest: initiative index should be written"
[ "$(cat "$REPOS_ROOT/.ticket-auto/initiatives/_index/TEST-1.initiative")" = "INIT-1" ] && _pass "write_ticket_manifest: initiative index content" ||
  _fail "write_ticket_manifest: initiative index content"

rc=0
write_ticket_manifest "TEST-2" "INIT-1" "bug" 'not-an-array' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "write_ticket_manifest: rejects non-array blocked_by" ||
  _fail "write_ticket_manifest: should reject non-array blocked_by (got $rc)"

# ── write_epic_manifest ─────────────────────────────────────────────────────

write_epic_manifest "INIT-1" "epic/init-1" "epic" "manual" '[]'
[ "$(get_epic_manifest_field INIT-1 branch)" = "epic/init-1" ] && _pass "write_epic_manifest: branch field" ||
  _fail "write_epic_manifest: branch field"
[ "$(get_epic_manifest_field INIT-1 uat_policy)" = "epic" ] && _pass "write_epic_manifest: uat_policy field" ||
  _fail "write_epic_manifest: uat_policy field"
[ "$(get_epic_manifest_field INIT-1 merge_policy)" = "manual" ] && _pass "write_epic_manifest: merge_policy field" ||
  _fail "write_epic_manifest: merge_policy field"

# Refresh without children arg preserves existing children (drift-refresh use case)
add_epic_manifest_child "INIT-1" "TEST-1"
write_epic_manifest "INIT-1" "epic/init-1-renamed" "per-ticket" "on-all-children-done"
children=$(get_epic_manifest_field INIT-1 children)
[ "$(echo "$children" | jq 'length')" = "1" ] && _pass "write_epic_manifest: refresh preserves children when omitted" ||
  _fail "write_epic_manifest: refresh should preserve children (got '$children')"
[ "$(get_epic_manifest_field INIT-1 branch)" = "epic/init-1-renamed" ] && _pass "write_epic_manifest: refresh updates branch" ||
  _fail "write_epic_manifest: refresh should update branch"

# ── add_epic_manifest_child idempotency ─────────────────────────────────────

add_epic_manifest_child "INIT-1" "TEST-1"
add_epic_manifest_child "INIT-1" "TEST-2"
children=$(get_epic_manifest_field INIT-1 children)
[ "$(echo "$children" | jq 'length')" = "2" ] && _pass "add_epic_manifest_child: dedups repeats, adds new" ||
  _fail "add_epic_manifest_child: expected 2 unique children (got '$children')"

rc=0
add_epic_manifest_child "NOPE-EPIC" "TEST-1" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "add_epic_manifest_child: no-op on missing epic manifest" ||
  _fail "add_epic_manifest_child: should exit 1 on missing manifest (got $rc)"

# ── stamp_ticket_dispatch: one-way ──────────────────────────────────────────

stamp_ticket_dispatch "TEST-1"
[ "$(get_ticket_manifest_field TEST-1 dispatch)" = "true" ] && _pass "stamp_ticket_dispatch: sets true" ||
  _fail "stamp_ticket_dispatch: should set true"

# Directly attempting to revert must not be possible via the public API —
# calling stamp again is idempotent and stays true (there is no "unstamp").
stamp_ticket_dispatch "TEST-1"
[ "$(get_ticket_manifest_field TEST-1 dispatch)" = "true" ] && _pass "stamp_ticket_dispatch: repeat call stays true" ||
  _fail "stamp_ticket_dispatch: repeat call should stay true"

rc=0
stamp_ticket_dispatch "NOPE-1" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "stamp_ticket_dispatch: no-op on missing manifest" ||
  _fail "stamp_ticket_dispatch: should exit 1 on missing manifest (got $rc)"

# ── stamp_epic_dispatch ──────────────────────────────────────────────────────

stamp_epic_dispatch "INIT-1"
[ "$(get_epic_manifest_field INIT-1 dispatch)" = "true" ] && _pass "stamp_epic_dispatch: sets true" ||
  _fail "stamp_epic_dispatch: should set true"

# ── write_ticket_outcome_label ───────────────────────────────────────────────

write_ticket_outcome_label "TEST-1" "Smooth"
[ "$(get_ticket_manifest_field TEST-1 outcome_label)" = "Smooth" ] && _pass "write_ticket_outcome_label: writes value" ||
  _fail "write_ticket_outcome_label: should write value"

rc=0
write_ticket_outcome_label "TEST-1" "Bogus" 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "write_ticket_outcome_label: rejects invalid value" ||
  _fail "write_ticket_outcome_label: should reject invalid value (got $rc)"

rc=0
write_ticket_outcome_label "NOPE-1" "Smooth" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "write_ticket_outcome_label: no-op on missing manifest" ||
  _fail "write_ticket_outcome_label: should exit 1 on missing manifest (got $rc)"

# ── set_ticket_approval (tracker-inbound-approval) ───────────────────────────

set_ticket_approval "TEST-1" "true" "human"
[ "$(get_ticket_manifest_field TEST-1 approved)" = "true" ] && _pass "set_ticket_approval: writes approved=true" ||
  _fail "set_ticket_approval: should write approved=true"
[ "$(get_ticket_manifest_field TEST-1 approval_provenance)" = "human" ] && _pass "set_ticket_approval: writes provenance" ||
  _fail "set_ticket_approval: should write approval_provenance"

set_ticket_approval "TEST-1" "true" "policy"
[ "$(get_ticket_manifest_field TEST-1 approval_provenance)" = "policy" ] && _pass "set_ticket_approval: overwrites provenance in place" ||
  _fail "set_ticket_approval: should overwrite provenance"

set_ticket_approval "TEST-1" "false"
cleared=$(get_ticket_manifest_field TEST-1 approved)
prov_after_clear=$(get_ticket_manifest_field TEST-1 approval_provenance)
[ -z "$cleared" ] && _pass "set_ticket_approval: clearing removes approved" ||
  _fail "set_ticket_approval: approved should be absent after clear (got '$cleared')"
[ -z "$prov_after_clear" ] && _pass "set_ticket_approval: clearing removes provenance" ||
  _fail "set_ticket_approval: approval_provenance should be absent after clear (got '$prov_after_clear')"

rc=0
set_ticket_approval "TEST-1" "true" "bogus" 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_approval: rejects invalid provenance" ||
  _fail "set_ticket_approval: should reject invalid provenance (got $rc)"

rc=0
set_ticket_approval "NOPE-1" "true" "human" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_ticket_approval: no-op on missing manifest" ||
  _fail "set_ticket_approval: should exit 1 on missing manifest (got $rc)"

# ── set_ticket_approved_plan: by (human-cost-evidence D3) ───────────────────

_ap_rec='{"type":"simple-fix","id":"'"$(printf 'a%.0s' {1..64})"'","files":[{"path":"simple-fix.md","size":1,"sha256":"'"$(printf 'b%.0s' {1..64})"'"}]}'
set_ticket_approval "TEST-1" "true" "human"
rc=0
set_ticket_approved_plan "TEST-1" "$_ap_rec" "Pat Example" || rc=$?
_ap=$(jq -c '.approved_plan | [.by, .type, (.recorded_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$"))]' \
  "$(get_ticket_manifest_path TEST-1)" 2>/dev/null)
{ [ "$rc" = "0" ] && [ "$_ap" = '["Pat Example","simple-fix",true]' ]; } &&
  _pass "set_ticket_approved_plan: stores an explicit by with recorded_at" ||
  _fail "set_ticket_approved_plan: explicit by (rc=$rc got $_ap)"

rc=0
USER=pat-default set_ticket_approved_plan "TEST-1" "$_ap_rec" || rc=$?
_ap=$(jq -r '.approved_plan.by' "$(get_ticket_manifest_path TEST-1)" 2>/dev/null)
{ [ "$rc" = "0" ] && [ "$_ap" = "pat-default" ]; } && _pass "set_ticket_approved_plan: by defaults to \$USER" ||
  _fail "set_ticket_approved_plan: default by (rc=$rc got $_ap)"

rc=0
(
  unset USER
  set_ticket_approved_plan "TEST-1" "$_ap_rec"
) || rc=$?
_ap=$(jq -r '.approved_plan.by' "$(get_ticket_manifest_path TEST-1)" 2>/dev/null)
{ [ "$rc" = "0" ] && [ "$_ap" = "unknown" ]; } && _pass "set_ticket_approved_plan: by is unknown with no \$USER" ||
  _fail "set_ticket_approved_plan: by with no USER (rc=$rc got $_ap)"

# last_approval (human-cost-evidence D6): evidence of the most recent
# approval. It outlives the clear, which still removes every approval field.
set_ticket_approved_plan "TEST-1" "$_ap_rec" "Pat Example"
_la_at=$(jq -r '.approved_plan.recorded_at' "$(get_ticket_manifest_path TEST-1)")
set_ticket_approval "TEST-1" "false"
[ -z "$(get_ticket_manifest_field TEST-1 approved_plan)" ] && _pass "set_ticket_approval: clearing removes approved_plan and its by" ||
  _fail "set_ticket_approval: approved_plan should be cleared"
_la=$(jq -c '[.approved, .approval_provenance, .approved_plan, .last_approval]' "$(get_ticket_manifest_path TEST-1)")
[ "$_la" = "[null,null,null,{\"provenance\":\"human\",\"at\":\"$_la_at\",\"by\":\"Pat Example\",\"plan\":\"aaaaaaaaaaaa\"}]" ] &&
  _pass "last_approval: keeps provenance, time, approver and plan id after the approval is cleared" ||
  _fail "last_approval: after clear got $_la"
set_ticket_approval "TEST-1" "true" "policy"
_la=$(jq -c '.last_approval | [.provenance, (.at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")), has("by"), has("plan")]' "$(get_ticket_manifest_path TEST-1)")
[ "$_la" = '["policy",true,false,false]' ] &&
  _pass "last_approval: a new approval replaces it (policy: a time, no approver)" ||
  _fail "last_approval: after a policy approval got $_la"
set_ticket_approval "TEST-1" "false"

# ── set_ticket_stage / set_epic_stage (tracker-approval-by-script) ──────────

set_ticket_stage "TEST-1" "Ready"
[ "$(get_ticket_manifest_field TEST-1 stage)" = "Ready" ] && _pass "set_ticket_stage: writes stage" ||
  _fail "set_ticket_stage: should write stage"

set_ticket_stage "TEST-1" "Review"
[ "$(get_ticket_manifest_field TEST-1 stage)" = "Review" ] && _pass "set_ticket_stage: overwrites stage in place" ||
  _fail "set_ticket_stage: should overwrite stage"

rc=0
set_ticket_stage "NOPE-1" "Ready" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_ticket_stage: no-op on missing manifest" ||
  _fail "set_ticket_stage: should exit 1 on missing manifest (got $rc)"

set_epic_stage "INIT-1" "Review"
[ "$(get_epic_manifest_field INIT-1 stage)" = "Review" ] && _pass "set_epic_stage: writes stage" ||
  _fail "set_epic_stage: should write stage"

rc=0
set_epic_stage "NOPE-1" "Review" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_epic_stage: no-op on missing manifest" ||
  _fail "set_epic_stage: should exit 1 on missing manifest (got $rc)"

# ── ensure_ticket_manifest (tracker-approval-by-script) ──────────────────────

ensure_ticket_manifest "TEST-1"
[ "$(get_ticket_manifest_field TEST-1 stage)" = "Review" ] && _pass "ensure_ticket_manifest: no-op on an existing manifest" ||
  _fail "ensure_ticket_manifest: should not touch an existing manifest"

ensure_ticket_manifest "ADHOC-1"
[ "$(cat "$REPOS_ROOT/.ticket-auto/initiatives/_index/ADHOC-1.initiative")" = "_adhoc" ] && _pass "ensure_ticket_manifest: reserves _adhoc initiative" ||
  _fail "ensure_ticket_manifest: should reserve _adhoc initiative for a ticket with no index entry"
[ -f "$REPOS_ROOT/.ticket-auto/initiatives/_adhoc/tickets/ADHOC-1/planner/manifest.json" ] && _pass "ensure_ticket_manifest: creates a minimal manifest" ||
  _fail "ensure_ticket_manifest: should create a manifest file"
[ "$(get_ticket_manifest_field ADHOC-1 dispatch)" = "false" ] && _pass "ensure_ticket_manifest: minimal manifest has dispatch=false" ||
  _fail "ensure_ticket_manifest: minimal manifest should have dispatch=false"
[ "$(get_ticket_manifest_field ADHOC-1 type)" = "null" ] && _pass "ensure_ticket_manifest: minimal manifest has type=null" ||
  _fail "ensure_ticket_manifest: minimal manifest should have type=null"

set_ticket_approval "ADHOC-1" "true" "human"
ensure_ticket_manifest "ADHOC-1"
[ "$(get_ticket_manifest_field ADHOC-1 approved)" = "true" ] && _pass "ensure_ticket_manifest: second call on ad-hoc ticket is idempotent" ||
  _fail "ensure_ticket_manifest: second call should not clobber existing fields"

rc=0
ensure_ticket_manifest "" 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "ensure_ticket_manifest: rejects invalid ticket ID" ||
  _fail "ensure_ticket_manifest: should reject invalid ticket ID (got $rc)"

# ── set_ticket_transition / clear_pending_event (tracker-flow-projection-cutover) ──

write_ticket_manifest "TRANS-1" "INIT-1" "bug" '[]'
set_ticket_transition "TRANS-1" "Todo" '["needs-info","needs-adr"]' '{"event":"appraise-start","data":{}}'
[ "$(get_ticket_manifest_field TRANS-1 stage)" = "Todo" ] && _pass "set_ticket_transition: stage written" ||
  _fail "set_ticket_transition: stage should be written"
[ "$(get_ticket_manifest_field TRANS-1 flags)" = '["needs-adr","needs-info"]' ] && _pass "set_ticket_transition: flags sorted on write" ||
  _fail "set_ticket_transition: flags should be sorted"
[ "$(get_ticket_manifest_field TRANS-1 rev)" = "1" ] && _pass "set_ticket_transition: rev starts at 1" ||
  _fail "set_ticket_transition: rev should start at 1"
[ "$(get_ticket_manifest_field TRANS-1 pending_event)" = '{"event":"appraise-start","data":{}}' ] && _pass "set_ticket_transition: pending_event set" ||
  _fail "set_ticket_transition: pending_event should be set"

# all four fields land in one write — assert via a single snapshot read
snapshot=$(cat "$(get_ticket_manifest_path TRANS-1)")
echo "$snapshot" | jq -e '.stage == "Todo" and .flags == ["needs-adr","needs-info"] and .rev == 1 and (.pending_event != null)' >/dev/null 2>&1 &&
  _pass "set_ticket_transition: all four fields land in one snapshot" ||
  _fail "set_ticket_transition: fields should all be visible in one snapshot"

set_ticket_transition "TRANS-1" "Approve" '["needs-info"]'
[ "$(get_ticket_manifest_field TRANS-1 rev)" = "2" ] && _pass "set_ticket_transition: rev increments by exactly one" ||
  _fail "set_ticket_transition: rev should increment by exactly one"
[ -z "$(get_ticket_manifest_field TRANS-1 pending_event)" ] && _pass "set_ticket_transition: empty pending clears the field" ||
  _fail "set_ticket_transition: empty pending_event should clear the field"

clear_pending_event "TRANS-1"
set_ticket_transition "TRANS-1" "Ready" '[]' '{"event":"human-approve","data":{}}'
clear_pending_event "TRANS-1"
[ -z "$(get_ticket_manifest_field TRANS-1 pending_event)" ] && _pass "clear_pending_event: field removed" ||
  _fail "clear_pending_event: pending_event should be removed"

rc=0
set_ticket_transition "NOPE-1" "Todo" '[]' '' 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_ticket_transition: no-op on missing manifest" ||
  _fail "set_ticket_transition: should exit 1 on missing manifest (got $rc)"

rc=0
set_ticket_transition "TRANS-1" "Todo" 'not-an-array' '' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_transition: rejects non-array flags" ||
  _fail "set_ticket_transition: should reject non-array flags (got $rc)"

# An empty stage means "leave stage as it currently is" — a to:null
# trigger on a ticket with no stage yet (or an already-staged ticket) must
# not be forced to invent or clear one.
write_ticket_manifest "TRANS-2" "INIT-1" "bug" '[]'
set_ticket_transition "TRANS-2" "" '[]' ''
[ "$(get_ticket_manifest_field TRANS-2 rev)" = "1" ] && _pass "set_ticket_transition: empty stage still advances rev" ||
  _fail "set_ticket_transition: empty stage should still advance rev"
[ -z "$(get_ticket_manifest_field TRANS-2 stage)" ] && _pass "set_ticket_transition: empty stage leaves stage absent" ||
  _fail "set_ticket_transition: empty stage should leave stage absent when never set"

set_ticket_transition "TRANS-2" "Todo" '[]' ''
set_ticket_transition "TRANS-2" "" '[]' ''
[ "$(get_ticket_manifest_field TRANS-2 stage)" = "Todo" ] && _pass "set_ticket_transition: empty stage preserves an existing value" ||
  _fail "set_ticket_transition: empty stage should preserve an existing value"

# ── epic variants ────────────────────────────────────────────────────────────

write_epic_manifest "TRANS-EPIC" "epic/trans" "epic" "manual" '[]'
set_epic_transition "TRANS-EPIC" "Review" '["reviewed"]' '{"event":"epic-integration-open","data":{}}'
[ "$(get_epic_manifest_field TRANS-EPIC stage)" = "Review" ] && _pass "set_epic_transition: stage written" ||
  _fail "set_epic_transition: stage should be written"
[ "$(get_epic_manifest_field TRANS-EPIC rev)" = "1" ] && _pass "set_epic_transition: rev starts at 1" ||
  _fail "set_epic_transition: rev should start at 1"
[ "$(get_epic_manifest_field TRANS-EPIC pending_event)" = '{"event":"epic-integration-open","data":{}}' ] && _pass "set_epic_transition: pending_event set" ||
  _fail "set_epic_transition: pending_event should be set"

clear_epic_pending_event "TRANS-EPIC"
[ -z "$(get_epic_manifest_field TRANS-EPIC pending_event)" ] && _pass "clear_epic_pending_event: field removed" ||
  _fail "clear_epic_pending_event: pending_event should be removed"

# ── set_ticket_readiness / waive_ticket_readiness_code / add_ticket_blocked_by ──

write_ticket_manifest "READY-1" "INIT-1" "bug" '[]'
set_ticket_readiness "READY-1" "not-ready" '["AC_VAGUE","FLAG_NEEDS_INFO"]' '["VPLAN_MISSING"]'
[ "$(get_ticket_manifest_field READY-1 ready | jq -r '.status')" = "not-ready" ] &&
  _pass "set_ticket_readiness: status not-ready" ||
  _fail "set_ticket_readiness: status should be not-ready"
[ "$(get_ticket_manifest_field READY-1 ready | jq -c '.missing')" = '["AC_VAGUE","FLAG_NEEDS_INFO"]' ] &&
  _pass "set_ticket_readiness: missing recorded" ||
  _fail "set_ticket_readiness: missing should be recorded"
[ -n "$(get_ticket_manifest_field READY-1 ready | jq -r '.checked_at')" ] &&
  _pass "set_ticket_readiness: checked_at stamped" ||
  _fail "set_ticket_readiness: checked_at should be stamped"

# Waiving one of two failing codes leaves the other failing.
waive_ticket_readiness_code "READY-1" "AC_VAGUE" "operator" "false positive"
[ "$(get_ticket_manifest_field READY-1 ready | jq -r '.status')" = "not-ready" ] &&
  _pass "waive_ticket_readiness_code: other code still failing" ||
  _fail "waive_ticket_readiness_code: status should remain not-ready"
[ "$(get_ticket_manifest_field READY-1 ready | jq -r '.waived.AC_VAGUE.by')" = "operator" ] &&
  _pass "waive_ticket_readiness_code: waiver recorded" ||
  _fail "waive_ticket_readiness_code: waiver should be recorded"

# Waiving the last failing code flips status to ready.
waive_ticket_readiness_code "READY-1" "FLAG_NEEDS_INFO" "operator" "resolved"
[ "$(get_ticket_manifest_field READY-1 ready | jq -r '.status')" = "ready" ] &&
  _pass "waive_ticket_readiness_code: last code waived flips to ready" ||
  _fail "waive_ticket_readiness_code: status should flip to ready"

# A re-scan preserves an existing waiver rather than clobbering it.
set_ticket_readiness "READY-1" "not-ready" '["AC_VAGUE","FLAG_NEEDS_INFO"]' '[]'
[ "$(get_ticket_manifest_field READY-1 ready | jq -r '.status')" = "ready" ] &&
  _pass "set_ticket_readiness: re-scan preserves existing waivers" ||
  _fail "set_ticket_readiness: re-scan should preserve existing waivers"
[ "$(get_ticket_manifest_field READY-1 ready | jq -r '.waived.AC_VAGUE.by')" = "operator" ] &&
  _pass "set_ticket_readiness: re-scan does not clobber waiver content" ||
  _fail "set_ticket_readiness: re-scan should not clobber waiver content"

# The ready object is overwritten, not appended — exactly one object.
ready_field_count=$(jq '[.ready] | length' \
  "$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/READY-1/planner/manifest.json")
[ "$ready_field_count" = "1" ] && _pass "set_ticket_readiness: exactly one ready object" ||
  _fail "set_ticket_readiness: should carry exactly one ready object"

# A waive call and a re-scan issued back-to-back both land — neither is lost.
write_ticket_manifest "READY-2" "INIT-1" "bug" '[]'
set_ticket_readiness "READY-2" "not-ready" '["AC_VAGUE","VPLAN_MISSING"]' '[]'
waive_ticket_readiness_code "READY-2" "AC_VAGUE" "operator" "seq-1"
set_ticket_readiness "READY-2" "not-ready" '["AC_VAGUE","VPLAN_MISSING"]' '[]'
[ "$(get_ticket_manifest_field READY-2 ready | jq -r '.waived.AC_VAGUE.reason')" = "seq-1" ] &&
  _pass "readiness writers: sequential waive+re-scan both land" ||
  _fail "readiness writers: sequential waive+re-scan should both land"
[ "$(get_ticket_manifest_field READY-2 ready | jq -r '.missing | length')" = "2" ] &&
  _pass "readiness writers: re-scan's fresh missing list lands too" ||
  _fail "readiness writers: re-scan's fresh missing list should land too"

rc=0
set_ticket_readiness "READY-1" "bogus" '[]' '[]' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_readiness: rejects invalid status" ||
  _fail "set_ticket_readiness: should reject invalid status (got $rc)"

rc=0
set_ticket_readiness "NOPE-READY" "ready" '[]' '[]' 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_ticket_readiness: no-op when no manifest" ||
  _fail "set_ticket_readiness: should no-op when no manifest (got $rc)"

# ── set_ticket_readiness extras (dor-quality-score, task 8.6) ──────────────

write_ticket_manifest "EXTRAS-1" "INIT-1" "bug" '[]'
set_ticket_readiness "EXTRAS-1" "ready" '[]' '[]' \
  '{"score": 81, "gaps": ["requirement_completeness"], "body_hash": "sha256:ab12"}'
extras_json=$(get_ticket_manifest_field "EXTRAS-1" ready)
[ "$(echo "$extras_json" | jq -r '.score')" = "81" ] && _pass "set_ticket_readiness: extras score recorded" ||
  _fail "set_ticket_readiness: extras score should be recorded (got $extras_json)"
[ "$(echo "$extras_json" | jq -c '.gaps')" = '["requirement_completeness"]' ] &&
  _pass "set_ticket_readiness: extras gaps recorded" ||
  _fail "set_ticket_readiness: extras gaps should be recorded (got $extras_json)"
[ "$(echo "$extras_json" | jq -r '.body_hash')" = "sha256:ab12" ] &&
  _pass "set_ticket_readiness: extras body_hash recorded" ||
  _fail "set_ticket_readiness: extras body_hash should be recorded (got $extras_json)"
[ "$(echo "$extras_json" | jq -r 'has("dimensions")')" = "false" ] &&
  _pass "set_ticket_readiness: an omitted extras key is absent, not null" ||
  _fail "set_ticket_readiness: an omitted extras key should be absent (got $extras_json)"

rc=0
set_ticket_readiness "EXTRAS-1" "ready" '[]' '[]' '{"status": "ready"}' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_readiness: unknown extras key rejected with exit 3" ||
  _fail "set_ticket_readiness: unknown extras key should exit 3 (got $rc)"
still_has_score=$(get_ticket_manifest_field "EXTRAS-1" ready | jq -r '.score')
[ "$still_has_score" = "81" ] && _pass "set_ticket_readiness: rejected extras call left the manifest untouched" ||
  _fail "set_ticket_readiness: manifest should be untouched after a rejected extras call (got score=$still_has_score)"

# A 4-arg call (no extras) carries no score/dimensions/gaps/body_hash.
write_ticket_manifest "EXTRAS-2" "INIT-1" "bug" '[]'
set_ticket_readiness "EXTRAS-2" "ready" '[]' '[]'
no_extras_json=$(get_ticket_manifest_field "EXTRAS-2" ready)
echo "$no_extras_json" | jq -e '(has("score") | not) and (has("dimensions") | not) and (has("gaps") | not) and (has("body_hash") | not)' >/dev/null &&
  _pass "set_ticket_readiness: 4-arg call carries no extras fields" ||
  _fail "set_ticket_readiness: 4-arg call should carry no extras fields (got $no_extras_json)"

# A fresh verdict never carries a stale score from a prior write.
set_ticket_readiness "EXTRAS-2" "ready" '[]' '[]' '{"score": 50}'
set_ticket_readiness "EXTRAS-2" "ready" '[]' '[]'
stale_check=$(get_ticket_manifest_field "EXTRAS-2" ready | jq -r 'has("score")')
[ "$stale_check" = "false" ] && _pass "set_ticket_readiness: a fresh verdict with no extras drops a prior score" ||
  _fail "set_ticket_readiness: extras omitted from a call should not survive from a prior write (got has(score)=$stale_check)"

# A waiver on an extras-carrying ticket keeps the score untouched.
write_ticket_manifest "EXTRAS-3" "INIT-1" "bug" '[]'
set_ticket_readiness "EXTRAS-3" "not-ready" '["AC_VAGUE"]' '[]' '{"score": 64}'
waive_ticket_readiness_code "EXTRAS-3" "AC_VAGUE" "operator" "false positive"
[ "$(get_ticket_manifest_field "EXTRAS-3" ready | jq -r '.score')" = "64" ] &&
  _pass "waive_ticket_readiness_code: leaves score untouched" ||
  _fail "waive_ticket_readiness_code: score should be untouched by a waiver (got $(get_ticket_manifest_field "EXTRAS-3" ready))"

add_ticket_blocked_by "READY-1" "BLOCKER-1"
add_ticket_blocked_by "READY-1" "BLOCKER-1"
blocked_count=$(get_ticket_manifest_field READY-1 blocked_by | jq 'length')
[ "$blocked_count" = "1" ] && _pass "add_ticket_blocked_by: idempotent" ||
  _fail "add_ticket_blocked_by: should be idempotent (got $blocked_count)"

# ── set_ticket_semantic (dor-semantic-evaluator, task 4.1) ────────────────

rc=0
write_ticket_manifest "SEM-NOREADY" "INIT-1" "bug" '[]'
set_ticket_semantic "SEM-NOREADY" '{"evaluator":"dor-semantic-v1","findings":[]}' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_semantic: exits 3 with no ready object" ||
  _fail "set_ticket_semantic: should exit 3 with no ready object (got $rc)"

write_ticket_manifest "SEM-1" "INIT-1" "bug" '[]'
set_ticket_readiness "SEM-1" "ready" '[]' '[]' '{"score": 70, "body_hash": "sha256:body1"}'
sem_blocking=$(jq -nc '{
  evaluator: "dor-semantic-v1", checked_at: "2026-09-30T00:00:00Z",
  body_hash: "sha256:body1",
  findings: [{code:"MISSING_CORE_AC", dimension:"requirement_completeness",
              severity:"blocking", quote:"q", detail:"d", verified:true}],
  gaps: {}, audit: [], missed: [], score_plausible: true, score_reason: "ok"
}')
set_ticket_semantic "SEM-1" "$sem_blocking"
[ "$(get_ticket_manifest_field SEM-1 ready | jq -r '.status')" = "not-ready" ] &&
  _pass "set_ticket_semantic: blocking finding flips a ready ticket to not-ready" ||
  _fail "set_ticket_semantic: should flip to not-ready"
[ "$(get_ticket_manifest_field SEM-1 ready | jq -c '.missing')" = '["SEMANTIC_REQUIREMENT_COMPLETENESS"]' ] &&
  _pass "set_ticket_semantic: SEMANTIC_<DIM> code added" ||
  _fail "set_ticket_semantic: should add SEMANTIC_REQUIREMENT_COMPLETENESS (got $(get_ticket_manifest_field SEM-1 ready | jq -c '.missing'))"
[ "$(get_ticket_manifest_field SEM-1 ready | jq -r '.score')" = "70" ] &&
  _pass "set_ticket_semantic: score untouched" ||
  _fail "set_ticket_semantic: score should be untouched"
checked_before=$(get_ticket_manifest_field SEM-1 ready | jq -r '.checked_at')

# Merge order: a second call removes the first result's SEMANTIC_* codes
# and appends the new one's, never accumulating.
sem_blocking2=$(jq -nc '{
  evaluator: "dor-semantic-v1", checked_at: "2026-09-30T00:05:00Z",
  body_hash: "sha256:body1",
  findings: [{code:"EDGE_CASE_GAP", dimension:"edge_cases",
              severity:"blocking", quote:"q2", detail:"d2", verified:true}],
  gaps: {}, audit: [], missed: [], score_plausible: true, score_reason: "ok"
}')
set_ticket_semantic "SEM-1" "$sem_blocking2"
[ "$(get_ticket_manifest_field SEM-1 ready | jq -c '.missing')" = '["SEMANTIC_EDGE_CASES"]' ] &&
  _pass "set_ticket_semantic: merge order replaces old SEMANTIC_* codes, appends new" ||
  _fail "set_ticket_semantic: should replace old codes (got $(get_ticket_manifest_field SEM-1 ready | jq -c '.missing'))"
[ "$(get_ticket_manifest_field SEM-1 ready | jq -r '.checked_at')" = "$checked_before" ] &&
  _pass "set_ticket_semantic: checked_at (readiness clock) untouched" ||
  _fail "set_ticket_semantic: checked_at should be untouched"

# unavailable: true adds SEMANTIC_UNAVAILABLE
write_ticket_manifest "SEM-2" "INIT-1" "bug" '[]'
set_ticket_readiness "SEM-2" "ready" '[]' '[]'
set_ticket_semantic "SEM-2" '{"evaluator":"dor-semantic-v1","unavailable":true,"findings":[]}'
[ "$(get_ticket_manifest_field SEM-2 ready | jq -r '.status')" = "not-ready" ] &&
  _pass "set_ticket_semantic: unavailable flips to not-ready" ||
  _fail "set_ticket_semantic: unavailable should flip to not-ready"
[ "$(get_ticket_manifest_field SEM-2 ready | jq -c '.missing')" = '["SEMANTIC_UNAVAILABLE"]' ] &&
  _pass "set_ticket_semantic: SEMANTIC_UNAVAILABLE added" ||
  _fail "set_ticket_semantic: should add SEMANTIC_UNAVAILABLE"

# waiving a SEMANTIC_* code flips status
waive_ticket_readiness_code "SEM-2" "SEMANTIC_UNAVAILABLE" "operator" "retry pending"
[ "$(get_ticket_manifest_field SEM-2 ready | jq -r '.status')" = "ready" ] &&
  _pass "set_ticket_semantic: waiving the SEMANTIC_* code flips status to ready" ||
  _fail "set_ticket_semantic: waiving should flip status to ready"

# a genuinely unavailable/unknown-JSON semantic_json is rejected, not merged
rc=0
set_ticket_semantic "SEM-2" 'not-json' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_semantic: rejects non-JSON-object input" ||
  _fail "set_ticket_semantic: should reject non-object input (got $rc)"

rc=0
set_ticket_semantic "NOPE-SEM" '{"findings":[]}' 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_ticket_semantic: no-op on missing manifest" ||
  _fail "set_ticket_semantic: should exit 1 on missing manifest (got $rc)"

# ── set_ticket_readiness preserve/stale (dor-semantic-evaluator, 4.2) ─────

write_ticket_manifest "STALE-1" "INIT-1" "bug" '[]'
set_ticket_readiness "STALE-1" "ready" '[]' '[]' '{"body_hash": "sha256:hA"}'
sem_a=$(jq -nc '{
  evaluator:"dor-semantic-v1", checked_at:"2026-09-30T00:00:00Z", body_hash:"sha256:hA",
  findings:[{code:"SCOPE_AMBIGUOUS", dimension:"scope", severity:"blocking",
             quote:"q", detail:"d", verified:true}],
  gaps:{}, audit:[], missed:[], score_plausible:true, score_reason:"ok"
}')
set_ticket_semantic "STALE-1" "$sem_a"
[ "$(get_ticket_manifest_field STALE-1 ready | jq -c '.missing')" = '["SEMANTIC_SCOPE"]' ] &&
  _pass "preserve/stale setup: SEMANTIC_SCOPE recorded" ||
  _fail "preserve/stale setup: expected SEMANTIC_SCOPE"

# Unchanged body: a rescan with the SAME body_hash keeps the verdict.
set_ticket_readiness "STALE-1" "ready" '[]' '[]' '{"body_hash": "sha256:hA"}'
[ "$(get_ticket_manifest_field STALE-1 ready | jq -c '.missing')" = '["SEMANTIC_SCOPE"]' ] &&
  _pass "set_ticket_readiness: unchanged body keeps SEMANTIC_* codes" ||
  _fail "set_ticket_readiness: unchanged body should keep SEMANTIC_SCOPE (got $(get_ticket_manifest_field STALE-1 ready | jq -c '.missing'))"
[ "$(get_ticket_manifest_field STALE-1 ready | jq -r '.semantic.evaluator')" = "dor-semantic-v1" ] &&
  _pass "set_ticket_readiness: unchanged body keeps ready.semantic" ||
  _fail "set_ticket_readiness: unchanged body should keep ready.semantic"

# Changed body: even with a fully-clean deterministic result, a changed hash
# cannot pass on the deterministic check alone.
set_ticket_readiness "STALE-1" "ready" '[]' '[]' '{"body_hash": "sha256:hB"}'
[ "$(get_ticket_manifest_field STALE-1 ready | jq -c '.missing')" = '["SEMANTIC_STALE"]' ] &&
  _pass "set_ticket_readiness: changed body yields SEMANTIC_STALE, drops old code" ||
  _fail "set_ticket_readiness: changed body should yield only SEMANTIC_STALE (got $(get_ticket_manifest_field STALE-1 ready | jq -c '.missing'))"
[ "$(get_ticket_manifest_field STALE-1 ready | jq -r '.status')" = "not-ready" ] &&
  _pass "set_ticket_readiness: changed body is not-ready even with clean deterministic result" ||
  _fail "set_ticket_readiness: changed body should be not-ready"
[ "$(get_ticket_manifest_field STALE-1 ready | jq -r '.semantic.stale')" = "true" ] &&
  _pass "set_ticket_readiness: semantic.stale stamped true" ||
  _fail "set_ticket_readiness: semantic.stale should be true"

# No semantic key at all: rescan behaves exactly as before this change.
write_ticket_manifest "NOSEM-1" "INIT-1" "bug" '[]'
set_ticket_readiness "NOSEM-1" "not-ready" '["AC_VAGUE"]' '[]'
set_ticket_readiness "NOSEM-1" "ready" '[]' '[]'
[ "$(get_ticket_manifest_field NOSEM-1 ready | jq -r 'has("semantic")')" = "false" ] &&
  _pass "set_ticket_readiness: no prior semantic key means no change in behaviour" ||
  _fail "set_ticket_readiness: should carry no semantic key when none existed"

# `semantic` in extras still exits 3 (not an allowed extras key)
rc=0
set_ticket_readiness "STALE-1" "ready" '[]' '[]' '{"semantic": {}}' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_readiness: semantic in extras still rejected" ||
  _fail "set_ticket_readiness: semantic extras key should exit 3 (got $rc)"

# ── planner-refinement-convergence: new extras keys and ready.lineage ───────

write_ticket_manifest "LIN-1" "INIT-1" "feature" '[]'
set_ticket_readiness "LIN-1" "ready" '[]' '[]' \
  '{"body_hash":"sha256:aa","section_hashes":{"Summary":"sha256:01"},"unit_hashes":{"Summary":"sha256:01"},"check_profile":"planner-strict"}'
lin_json=$(get_ticket_manifest_field "LIN-1" ready)
echo "$lin_json" | jq -e '.section_hashes.Summary == "sha256:01" and .unit_hashes.Summary == "sha256:01"
    and .check_profile == "planner-strict"' >/dev/null &&
  _pass "set_ticket_readiness: section_hashes/unit_hashes/check_profile extras accepted" ||
  _fail "set_ticket_readiness: new extras keys should be recorded (got $lin_json)"

rc=0
set_ticket_readiness "LIN-1" "ready" '[]' '[]' '{"section_hashes":{},"lineage":{}}' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_readiness: an unknown extras key (lineage) is still rejected" ||
  _fail "set_ticket_readiness: lineage in extras should exit 3 (got $rc)"
rc=0
set_ticket_readiness "LIN-1" "ready" '[]' '[]' '{"section_hashes":"nope"}' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_readiness: a non-object section_hashes is rejected" ||
  _fail "set_ticket_readiness: section_hashes must be an object (got $rc)"
rc=0
set_ticket_readiness "LIN-1" "ready" '[]' '[]' '{"check_profile":1}' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_readiness: a non-string check_profile is rejected" ||
  _fail "set_ticket_readiness: check_profile must be a string (got $rc)"

write_ticket_manifest "LIN-NOREADY" "INIT-1" "feature" '[]'
rc=0
set_ticket_lineage "LIN-NOREADY" '{"round":1}' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_lineage: exits 3 with no ready object" ||
  _fail "set_ticket_lineage: should exit 3 with no ready object (got $rc)"
rc=0
set_ticket_lineage "LIN-1" '[1]' 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_ticket_lineage: rejects a non-object" ||
  _fail "set_ticket_lineage: should reject a non-object (got $rc)"

before_status=$(get_ticket_manifest_field "LIN-1" ready | jq -c '{status, missing}')
set_ticket_lineage "LIN-1" '{"round":3,"evaluator":"dor-semantic-v3","body_hash":"sha256:aa","findings":[]}'
[ "$(get_ticket_manifest_field "LIN-1" ready | jq -r '.lineage.round')" = "3" ] &&
  [ "$(get_ticket_manifest_field "LIN-1" ready | jq -c '{status, missing}')" = "$before_status" ] &&
  _pass "set_ticket_lineage: writes ready.lineage and leaves status/missing alone" ||
  _fail "set_ticket_lineage: wrong write (got $(get_ticket_manifest_field "LIN-1" ready | jq -c .))"

set_ticket_semantic "LIN-1" '{"evaluator":"dor-semantic-v3","body_hash":"sha256:aa","unavailable":true,"findings":[]}'
[ "$(get_ticket_manifest_field "LIN-1" ready | jq -r '.lineage.round')" = "3" ] &&
  _pass "set_ticket_semantic: a fresh (unavailable) verdict never touches ready.lineage" ||
  _fail "set_ticket_semantic: lineage should survive (got $(get_ticket_manifest_field "LIN-1" ready | jq -c .lineage))"

set_ticket_readiness "LIN-1" "not-ready" '["AC_VAGUE"]' '[]' '{"body_hash":"sha256:aa"}'
[ "$(get_ticket_manifest_field "LIN-1" ready | jq -r '.lineage.round')" = "3" ] &&
  _pass "set_ticket_readiness: ready.lineage survives a same-hash rewrite" ||
  _fail "set_ticket_readiness: lineage should be copied forward (got $(get_ticket_manifest_field "LIN-1" ready | jq -c .))"
set_ticket_readiness "LIN-1" "not-ready" '["AC_VAGUE"]' '[]' '{"body_hash":"sha256:bb"}'
lin_after=$(get_ticket_manifest_field "LIN-1" ready)
echo "$lin_after" | jq -e '.lineage.round == 3 and .lineage.body_hash == "sha256:aa" and (.missing | index("SEMANTIC_STALE"))' >/dev/null &&
  _pass "set_ticket_readiness: a hash change stales the verdict but copies lineage verbatim" ||
  _fail "set_ticket_readiness: lineage should be untouched on stale (got $lin_after)"
set_ticket_readiness "LIN-1" "ready" '[]' '[]'
[ "$(get_ticket_manifest_field "LIN-1" ready | jq -r '.lineage.round')" = "3" ] &&
  _pass "set_ticket_readiness: ready.lineage survives a 4-arg rewrite" ||
  _fail "set_ticket_readiness: lineage should survive a 4-arg rewrite"

# ── set_epic_cleanup_ticket (epic-cleanup-sweep) ────────────────────────────

write_epic_manifest "TST-100" "epic/tst-100" "per-ticket" "manual" '["TST-1"]'
write_ticket_manifest "TST-1" "TST-100" "feature"
ensure_ticket_manifest "TST-9"

[ -z "$(get_epic_manifest_field TST-100 cleanup_ticket)" ] && [ "$(get_ticket_manifest_field TST-9 cleanup)" != "true" ] &&
  _pass "cleanup: manifests without the fields read as no cleanup ticket" ||
  _fail "cleanup: fields should be absent before the writer runs"

rc=0
set_epic_cleanup_ticket "TST-100" "TST-9" || rc=$?
[ "$rc" = "0" ] && [ "$(get_epic_manifest_field TST-100 cleanup_ticket)" = "TST-9" ] &&
  [ "$(get_ticket_manifest_field TST-9 cleanup)" = "true" ] &&
  _pass "set_epic_cleanup_ticket: sets cleanup_ticket and cleanup" ||
  _fail "set_epic_cleanup_ticket: should set both fields (rc $rc)"
[ "$(get_epic_manifest_field TST-100 children)" = '["TST-1"]' ] &&
  _pass "set_epic_cleanup_ticket: does not attach the child" ||
  _fail "set_epic_cleanup_ticket: children should be untouched (got $(get_epic_manifest_field TST-100 children))"

cu_epic_path=$(get_epic_manifest_path TST-100)
cu_ticket_path=$(get_ticket_manifest_path TST-9)
cu_epic_before=$(cat "$cu_epic_path")
cu_ticket_before=$(cat "$cu_ticket_path")
rc=0
set_epic_cleanup_ticket "TST-100" "TST-9" || rc=$?
[ "$rc" = "0" ] && [ "$(cat "$cu_epic_path")" = "$cu_epic_before" ] && [ "$(cat "$cu_ticket_path")" = "$cu_ticket_before" ] &&
  _pass "set_epic_cleanup_ticket: idempotent" ||
  _fail "set_epic_cleanup_ticket: a second call should change nothing (rc $rc)"

write_epic_manifest "TST-100" "epic/tst-100-renamed" "epic" "manual"
write_ticket_manifest "TST-9" "_adhoc" "chore"
add_epic_manifest_child "TST-100" "TST-9"
[ "$(get_epic_manifest_field TST-100 cleanup_ticket)" = "TST-9" ] && [ "$(get_ticket_manifest_field TST-9 cleanup)" = "true" ] &&
  _pass "cleanup: both fields survive a refresh by the existing writers" ||
  _fail "cleanup: fields should survive a refresh"

ensure_ticket_manifest "TST-8"
rc=0
set_epic_cleanup_ticket "TST-100" "TST-8" 2>/dev/null || rc=$?
[ "$rc" = "4" ] && [ "$(get_epic_manifest_field TST-100 cleanup_ticket)" = "TST-9" ] &&
  [ "$(get_ticket_manifest_field TST-8 cleanup)" != "true" ] &&
  _pass "set_epic_cleanup_ticket: refuses a second cleanup ticket for the epic" ||
  _fail "set_epic_cleanup_ticket: a second ticket should be refused with 4 (rc $rc)"

rc=0
set_epic_cleanup_ticket "TST-404" "TST-9" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_epic_cleanup_ticket: no epic manifest is exit 1" ||
  _fail "set_epic_cleanup_ticket: no epic manifest should be exit 1 (rc $rc)"

write_epic_manifest "TST-200" "epic/tst-200" "per-ticket" "manual" '[]'
rc=0
set_epic_cleanup_ticket "TST-200" "TST-77" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && [ -z "$(get_epic_manifest_field TST-200 cleanup_ticket)" ] &&
  _pass "set_epic_cleanup_ticket: no ticket manifest is exit 1 and writes nothing" ||
  _fail "set_epic_cleanup_ticket: no ticket manifest should be exit 1 with the epic untouched (rc $rc)"

rc=0
set_epic_cleanup_ticket "TST-200" "bad id" 2>/dev/null || rc=$?
[ "$rc" = "3" ] && _pass "set_epic_cleanup_ticket: rejects an invalid id" ||
  _fail "set_epic_cleanup_ticket: an invalid id should be exit 3 (rc $rc)"

cu_mark=""
cu_mark=$(get_ticket_manifest_field "TST-77" cleanup 2>/dev/null) || cu_mark=""
[ "$cu_mark" != "true" ] && _pass "cleanup: a ticket with no manifest reads as not a cleanup ticket" ||
  _fail "cleanup: a missing manifest should not read as a cleanup ticket"

# ── control-recorded-facts slice 4b: question and reject fields ─────────────

write_ticket_manifest "TST-QF" "INIT-1" "bug" '[]'
set_ticket_questions_unreleased TST-QF 2 &&
  [ "$(jq -r '.questions_unreleased' "$(get_ticket_manifest_path TST-QF)")" = "2" ] &&
  [ "$(jq -r '.questions_unreleased | type' "$(get_ticket_manifest_path TST-QF)")" = "number" ] &&
  _pass "set_ticket_questions_unreleased: writes an integer" ||
  _fail "set_ticket_questions_unreleased: should write 2 as a number"
set_ticket_questions_unreleased TST-QF 0 &&
  [ "$(jq -r 'has("questions_unreleased")' "$(get_ticket_manifest_path TST-QF)")" = "false" ] &&
  _pass "set_ticket_questions_unreleased: 0 removes the field" ||
  _fail "set_ticket_questions_unreleased: 0 should remove the field"
for bad in "" -1 x 1.5 "2 3"; do
  rc=0
  set_ticket_questions_unreleased TST-QF "$bad" 2>/dev/null || rc=$?
  [ "$rc" = "3" ] && _pass "set_ticket_questions_unreleased: '$bad' is exit 3" ||
    _fail "set_ticket_questions_unreleased: '$bad' should be exit 3 (rc $rc)"
done
rc=0
set_ticket_questions_unreleased TST-NOPE 1 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_ticket_questions_unreleased: no manifest is exit 1" ||
  _fail "set_ticket_questions_unreleased: no manifest should be exit 1 (rc $rc)"
rc=0
(FLEET_WORKER_PID=1 FLEET_GENERATION=g CLAUDE_CODE_SESSION_ID=s set_ticket_questions_unreleased TST-QF 3) 2>/dev/null || rc=$?
[ "$rc" = "0" ] && [ "$(get_ticket_manifest_field TST-QF questions_unreleased)" = "3" ] &&
  _pass "set_ticket_questions_unreleased: allowed inside a worker (the gate writes it)" ||
  _fail "set_ticket_questions_unreleased: should be allowed in a worker context (rc $rc)"

QF_MP=$(get_ticket_manifest_path TST-QF)
set_ticket_questions_ack TST-QF "0123456789ab,ba9876543210 0123456789ab" &&
  [ "$(jq -c '.questions_ack.keys' "$QF_MP")" = '["0123456789ab","ba9876543210"]' ] &&
  [[ "$(jq -r '.questions_ack.at' "$QF_MP")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] &&
  [ "$(jq -r 'has("questions_unreleased")' "$QF_MP")" = "false" ] &&
  _pass "set_ticket_questions_ack: keys and at written, questions_unreleased cleared in the same write" ||
  _fail "set_ticket_questions_ack: keys/at/clear ($(jq -c '{questions_ack, questions_unreleased}' "$QF_MP"))"
set_ticket_questions_unreleased TST-QF 1
set_ticket_questions_ack TST-QF "" &&
  [ "$(jq -c '.questions_ack.keys' "$QF_MP")" = '[]' ] &&
  [ "$(jq -r 'has("questions_unreleased")' "$QF_MP")" = "false" ] &&
  _pass "set_ticket_questions_ack: an empty list writes keys [] and clears the count" ||
  _fail "set_ticket_questions_ack: an empty list should write keys []"
before=$(cat "$QF_MP")
for bad in "0123456789AB" "0123456789a" "0123456789abc" "zzzzzzzzzzzz" "0123456789ab,*"; do
  rc=0
  set_ticket_questions_ack TST-QF "$bad" 2>/dev/null || rc=$?
  [ "$rc" = "3" ] && [ "$before" = "$(cat "$QF_MP")" ] &&
    _pass "set_ticket_questions_ack: '$bad' is exit 3, nothing written" ||
    _fail "set_ticket_questions_ack: '$bad' should be exit 3 with nothing written (rc $rc)"
done
for var in CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION; do
  rc=0
  (export "$var=x" && set_ticket_questions_ack TST-QF 0123456789ab) 2>/dev/null || rc=$?
  [ "$rc" = "4" ] && [ "$before" = "$(cat "$QF_MP")" ] &&
    _pass "set_ticket_questions_ack: refused with $var set" ||
    _fail "set_ticket_questions_ack: should be exit 4 with $var set (rc $rc)"
  rc=0
  (export "$var=x" && set_ticket_last_reject TST-QF) 2>/dev/null || rc=$?
  [ "$rc" = "4" ] && [ "$before" = "$(cat "$QF_MP")" ] &&
    _pass "set_ticket_last_reject: refused with $var set" ||
    _fail "set_ticket_last_reject: should be exit 4 with $var set (rc $rc)"
done
rc=0
set_ticket_questions_ack TST-NOPE 0123456789ab 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_ticket_questions_ack: no manifest is exit 1" ||
  _fail "set_ticket_questions_ack: no manifest should be exit 1 (rc $rc)"
set_ticket_last_reject TST-QF &&
  [[ "$(jq -r '.last_reject.at' "$QF_MP")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] &&
  [ "$(jq -c '.last_reject | keys' "$QF_MP")" = '["at"]' ] &&
  _pass "set_ticket_last_reject: writes last_reject {at}" ||
  _fail "set_ticket_last_reject: should write last_reject {at}"
rc=0
set_ticket_last_reject TST-NOPE 2>/dev/null || rc=$?
[ "$rc" = "1" ] && _pass "set_ticket_last_reject: no manifest is exit 1" ||
  _fail "set_ticket_last_reject: no manifest should be exit 1 (rc $rc)"

# ── atomic write leaves no .tmp artifacts ────────────────────────────────────

leftover=$(find "$REPOS_ROOT/.ticket-auto" -name '*.tmp.*' 2>/dev/null | wc -l | tr -d ' ')
[ "$leftover" = "0" ] && _pass "atomic write: no leftover .tmp files" ||
  _fail "atomic write: found $leftover leftover .tmp files"

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
