#!/usr/bin/env bash
# test-planner-replan.sh — Tests for planner re-planning: flag detection,
# feedback ingestion, drift computation, scope restriction (task 8.7).
#
# Covers:
#   1. Unflagged run reads no feedback
#   2. Regeneration does not modify an in-flight ticket
#   3. Systematic overconfidence lowers regenerated confidence
#   4. Absent vs unreadable feedback distinction
#   5. Flag detection across state log, proposal, and ticket specs
#   7. Post-replan dependency graph reads Specify's blocked-by:<ref> grammar
#
# Run: bash ticket-planner/lib/tests/test-planner-replan.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."
PLUGIN_ROOT="${SCRIPT_DIR}/../.."

# Source the state library (needed by replan for planner_state_write, planner_initiative_dir)
source "${LIB_DIR}/planner-state.sh"

# Source the replan library (the code under test)
source "${LIB_DIR}/planner-replan.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

REPOS_ROOT="$TMPDIR"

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

echo "=== planner re-planning tests ==="

# ═══════════════════════════════════════════════════════════════════════════════
# 1. Unflagged run reads no feedback
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- 1a: no regenerate flag → flag detection returns false ---"
planner_state_init "INIT-NOFLAG" "test no regenerate"
if ! planner_replan_flag_is_set "INIT-NOFLAG"; then
  pass "initiative without Regenerate flag → flag_is_set returns false"
else
  fail "initiative without Regenerate flag" "flag_is_set returned true"
fi

echo "--- 1b: no feedback directory → status absent ---"
status=$(planner_feedback_status "INIT-NOFLAG")
if echo "$status" | jq -e '.status == "absent"' >/dev/null 2>&1; then
  pass "no feedback dir → status absent"
else
  fail "no feedback dir → status absent" "got $status"
fi

echo "--- 1c: no feedback → read_all returns empty ---"
all=$(planner_feedback_read_all "INIT-NOFLAG")
if [ "$all" = "[]" ]; then
  pass "no feedback → read_all returns empty array"
else
  fail "no feedback → read_all empty" "got $all"
fi

echo "--- 1d: no feedback → drift compute returns zeros ---"
drift=$(planner_drift_compute "[]")
if echo "$drift" | jq -e '.aggregate.avg_drift == 0 and .aggregate.drift_count == 0' >/dev/null 2>&1; then
  pass "empty feedback → drift compute returns zero aggregates"
else
  fail "empty feedback → drift compute zeros" "got $drift"
fi

echo "--- 1e: set flag → detection returns true ---"
planner_replan_flag_set "INIT-NOFLAG"
if planner_replan_flag_is_set "INIT-NOFLAG"; then
  pass "after flag set → flag_is_set returns true"
else
  fail "after flag set → flag_is_set returns true" "returned false"
fi

# ── Flag detection across sources ──────────────────────────────────────────────

echo "--- 1f: flag detected in state log ---"
# Already tested via 1a/1e — state log is primary source
planner_state_init "INIT-FLAG2" "test proposal flag"
# Write a proposal.md with Regenerate: true
init_dir="${TMPDIR}/.ticket-auto/initiatives/INIT-FLAG2"
mkdir -p "${init_dir}/artifacts"
echo "# Proposal" >"${init_dir}/artifacts/proposal.md"
echo "Regenerate: true" >>"${init_dir}/artifacts/proposal.md"

if planner_replan_flag_is_set "INIT-FLAG2"; then
  pass "Regenerate: true in proposal.md → flag detected"
else
  fail "Regenerate: true in proposal.md" "flag not detected"
fi

echo "--- 1g: flag detected in ticket specs ---"
planner_state_init "INIT-FLAG3" "test spec flag"
init_dir="${TMPDIR}/.ticket-auto/initiatives/INIT-FLAG3"
mkdir -p "${init_dir}/artifacts/specs"
echo '{"Regenerate": true, "ticket": "CRE-1"}' >"${init_dir}/artifacts/specs/ticket-1.json"

if planner_replan_flag_is_set "INIT-FLAG3"; then
  pass "Regenerate: true in spec file → flag detected"
else
  fail "Regenerate: true in spec file" "flag not detected"
fi

echo "--- 1h: flag absent in all sources → false ---"
planner_state_init "INIT-FLAG4" "test no flag anywhere"
init_dir="${TMPDIR}/.ticket-auto/initiatives/INIT-FLAG4"
mkdir -p "${init_dir}/artifacts/specs"
echo '{"Regenerate": false}' >"${init_dir}/artifacts/specs/ticket-1.json"

if ! planner_replan_flag_is_set "INIT-FLAG4"; then
  pass "Regenerate: false everywhere → flag not detected"
else
  fail "Regenerate: false everywhere" "flag incorrectly detected"
fi

echo "--- 1i: proposal.md prose is not the flag; only a Regenerate field line is ---"
_proposal_flag() { # <init> <proposal line>: prints set|unset
  planner_state_init "$1" "test proposal prose" >/dev/null
  mkdir -p "${TMPDIR}/.ticket-auto/initiatives/$1/artifacts"
  printf '# Proposal\n\n%s\n' "$2" >"${TMPDIR}/.ticket-auto/initiatives/$1/artifacts/proposal.md"
  if planner_replan_flag_is_set "$1"; then echo set; else echo unset; fi
}
_n=0
while IFS='|' read -r _want _line; do
  _n=$((_n + 1))
  _got=$(_proposal_flag "INIT-PROSE${_n}" "$_line")
  [ "$_got" = "$_want" ] && pass "proposal line '${_line}' → ${_want}" ||
    fail "proposal line '${_line}'" "flag is ${_got}, want ${_want}"
done <<'LINES'
unset|Regenerate the session token when refresh returns true
unset|We do not regenerate existing tickets unless the feedback flag is true
unset|Regenerate: false (true only after feedback)
unset|Regenerate: truely
set|**Regenerate:** true
set|- regenerate: TRUE
set|Regenerate = true (after the first feedback round)
LINES

# ═══════════════════════════════════════════════════════════════════════════════
# 2. Regeneration does not modify in-flight tickets
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- 2a: no intent files → eligible is empty ---"
planner_state_init "INIT-SCOPE" "test scope restriction"
eligible=$(planner_replan_eligible_tickets "INIT-SCOPE")
if [ "$eligible" = "[]" ]; then
  pass "no intent files → eligible tickets empty"
else
  fail "no intent files → eligible empty" "got $eligible"
fi

# The fixtures below are written by the real writers: the planner's
# write_ticket_manifest at ticket creation, fleet's stamp_ticket_dispatch at
# dispatch and flow.sh's set_ticket_stage at a transition (all in
# ticket-auto-pipeline/lib/manifest-write.sh). After `--create` a ticket's
# manifest is under its epic's folder, here CRE-900.
source "${LIB_DIR}/planner-plugin-cache.sh"
# shellcheck source=/dev/null
source "$(planner_pipeline_lib_path manifest-write.sh)"
export REPOS_ROOT

# _created_ticket <INIT> <TID> [no-manifest]: the intent file of a created
# ticket and, unless told otherwise, its manifest as the planner writes it.
_created_ticket() {
  local dir="${TMPDIR}/.ticket-auto/initiatives/${1}/.intents"
  mkdir -p "$dir"
  printf '{"entity_key":"ticket-%s","entity_type":"ticket","phase":"TicketGen","status":"created","linear_id":"%s"}\n' \
    "$2" "$2" >"${dir}/ticket-${2}.json"
  [ "${3:-}" = "no-manifest" ] || write_ticket_manifest "$2" "CRE-900" "feature" '[]' >/dev/null
}

echo "--- 2b: undispatched backlog tickets are eligible ---"
init_dir="${TMPDIR}/.ticket-auto/initiatives/INIT-SCOPE"
_created_ticket "INIT-SCOPE" "CRE-10"

eligible=$(planner_replan_eligible_tickets "INIT-SCOPE")
if echo "$eligible" | jq -e 'length == 1' >/dev/null 2>&1; then
  pass "undispatched created ticket → eligible"
else
  fail "undispatched created ticket → eligible" "got $eligible"
fi

echo "--- 2c: dispatched ticket (dispatch stamp in its manifest) is excluded ---"
_created_ticket "INIT-SCOPE" "CRE-11"
stamp_ticket_dispatch "CRE-11"

eligible=$(planner_replan_eligible_tickets "INIT-SCOPE")
# CRE-11 should be excluded (dispatched), only CRE-10 remains
if echo "$eligible" | jq -e 'length == 1' >/dev/null 2>&1; then
  if echo "$eligible" | jq -e '.[0] == "ticket-CRE-10"' >/dev/null 2>&1; then
    pass "dispatched ticket CRE-11 excluded → only CRE-10 eligible"
  else
    fail "dispatched ticket CRE-11 excluded" "unexpected: $eligible"
  fi
else
  fail "dispatched ticket excluded → 1 remaining" "got count=$(echo "$eligible" | jq length)"
fi

echo "--- 2d: in-progress ticket (manifest stage past Backlog) is excluded ---"
# A ticket a person started by hand: never dispatched, stage moved on.
_created_ticket "INIT-SCOPE" "CRE-12"
set_ticket_stage "CRE-12" "In Progress"

eligible=$(planner_replan_eligible_tickets "INIT-SCOPE")
# CRE-11 (dispatched) and CRE-12 (in progress) excluded, only CRE-10 remains
if echo "$eligible" | jq -e 'length == 1' >/dev/null 2>&1; then
  if echo "$eligible" | jq -e '.[0] == "ticket-CRE-10"' >/dev/null 2>&1; then
    pass "in-progress ticket CRE-12 excluded → only CRE-10 eligible"
  else
    fail "in-progress ticket CRE-12 excluded" "unexpected: $eligible"
  fi
else
  fail "in-progress ticket excluded → 1 remaining" "got count=$(echo "$eligible" | jq length)"
fi

echo "--- 2e: ticket with 'intent' status (not yet created) is excluded ---"
cat >"${init_dir}/.intents/ticket-CRE-13.json" <<'EOF'
{"entity_key":"ticket-CRE-13","entity_type":"ticket","phase":"TicketGen","status":"intent","linear_id":""}
EOF

eligible=$(planner_replan_eligible_tickets "INIT-SCOPE")
# CRE-13 still at "intent" status, no linear_id — should be excluded
if echo "$eligible" | jq -e 'length == 1' >/dev/null 2>&1; then
  pass "intent-only ticket CRE-13 excluded"
else
  fail "intent-only ticket CRE-13 excluded" "got $eligible"
fi

echo "--- 2f: all tickets in-flight → eligible is empty ---"
planner_state_init "INIT-ALL-FLIGHT" "all in flight"
for i in 20 21 22; do
  _created_ticket "INIT-ALL-FLIGHT" "CRE-${i}"
done
# CRE-20: merged and Done, dispatched long ago
stamp_ticket_dispatch "CRE-20"
set_ticket_stage "CRE-20" "Done"
# CRE-21: dispatched, not started yet
stamp_ticket_dispatch "CRE-21"
# CRE-22: in review
set_ticket_stage "CRE-22" "Review"

eligible=$(planner_replan_eligible_tickets "INIT-ALL-FLIGHT")
if [ "$eligible" = "[]" ]; then
  pass "all tickets in-flight → eligible is empty"
else
  fail "all tickets in-flight → eligible empty" "got $eligible"
fi

echo "--- 2g: a ticket id that is the start of a dispatched one stays eligible ---"
planner_state_init "INIT-PREFIX" "id prefix"
_created_ticket "INIT-PREFIX" "CRE-1"
set_ticket_stage "CRE-1" "Backlog"
_created_ticket "INIT-PREFIX" "CRE-19"
stamp_ticket_dispatch "CRE-19"

eligible=$(planner_replan_eligible_tickets "INIT-PREFIX")
if [ "$(echo "$eligible" | jq -c .)" = '["ticket-CRE-1"]' ]; then
  pass "CRE-19 dispatched, CRE-1 in Backlog → only CRE-1 eligible"
else
  fail "CRE-19 dispatched, CRE-1 in Backlog" "got $eligible"
fi

echo "--- 2h: a created ticket with no readable manifest is not eligible ---"
# Nothing shows that it is still in Backlog and not dispatched.
planner_state_init "INIT-NOMANIFEST" "no manifest"
_created_ticket "INIT-NOMANIFEST" "CRE-40" no-manifest
_created_ticket "INIT-NOMANIFEST" "CRE-41"
printf '{not json' >"$(get_ticket_manifest_path "CRE-41")"

eligible=$(planner_replan_eligible_tickets "INIT-NOMANIFEST" 2>/dev/null)
if [ "$eligible" = "[]" ]; then
  pass "no manifest and a malformed manifest → not eligible"
else
  fail "no manifest and a malformed manifest → not eligible" "got $eligible"
fi

echo "--- 2i: the manifest reader is loaded by the function itself ---"
# A caller that sourced planner-replan.sh alone, as the header allows.
eligible=$(
  unset -f get_ticket_manifest_field planner_pipeline_lib_path
  planner_replan_eligible_tickets "INIT-PREFIX"
)
if [ "$(echo "$eligible" | jq -c .)" = '["ticket-CRE-1"]' ]; then
  pass "reader not loaded yet → loaded, same answer"
else
  fail "reader not loaded yet → loaded, same answer" "got $eligible"
fi

echo "--- 2j: no manifest reader installed → nothing is eligible, exit 1 ---"
rc=0
eligible=$(
  unset -f get_ticket_manifest_field
  planner_pipeline_lib_path() { return 1; }
  planner_replan_eligible_tickets "INIT-PREFIX" 2>/dev/null
) || rc=$?
if [ "$eligible" = "[]" ] && [ "$rc" -eq 1 ]; then
  pass "no reader → [] and exit 1"
else
  fail "no reader → [] and exit 1" "got rc=$rc $eligible"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# 3. Systematic overconfidence lowers regenerated confidence
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- 3a: systematic overconfidence detected ---"
# Simulate feedback where planner consistently over-estimated by >0.15
feedback_json='[
  {"ticket_id":"CRE-1","confidence_predicted":0.90,"confidence_actual":0.40,"outcome":"rough","corrections_count":3,"decision_drift":"significant"},
  {"ticket_id":"CRE-2","confidence_predicted":0.85,"confidence_actual":0.35,"outcome":"rough","corrections_count":2,"decision_drift":"moderate"},
  {"ticket_id":"CRE-3","confidence_predicted":0.92,"confidence_actual":0.45,"outcome":"rough","corrections_count":4,"decision_drift":"significant"},
  {"ticket_id":"CRE-4","confidence_predicted":0.88,"confidence_actual":0.50,"outcome":"smooth","corrections_count":1,"decision_drift":"minor"}
]'

drift=$(planner_drift_compute "$feedback_json")

# Check systematic_overconfidence flag
if echo "$drift" | jq -e '.aggregate.systematic_overconfidence == true' >/dev/null 2>&1; then
  pass "consistent over-prediction → systematic_overconfidence = true"
else
  fail "consistent over-prediction → systematic_overconfidence" "got $(echo "$drift" | jq '.aggregate')"
fi

echo "--- 3b: drift values correct per ticket ---"
# CRE-1: 0.40 - 0.90 = -0.50
drift1=$(echo "$drift" | jq -r '.per_ticket[] | select(.ticket_id=="CRE-1") | .drift')
if [ "$drift1" = "-0.5" ] || [ "$drift1" = "-0.50" ]; then
  pass "CRE-1 drift = -0.50 (actual 0.40 - predicted 0.90)"
else
  fail "CRE-1 drift = -0.50" "got $drift1"
fi

echo "--- 3c: avg_drift reflects consistent overconfidence ---"
avg=$(echo "$drift" | jq -r '.aggregate.avg_drift')
# (-0.50 + -0.50 + -0.47 + -0.38) / 4 ≈ -0.4625
avg_abs=$(echo "$avg" | awk '{if($1<0) print -$1; else print $1}')
if echo "$avg_abs" | awk '{exit ($1 > 0.15 ? 0 : 1)}'; then
  pass "avg_drift magnitude > 0.15 ($avg) → systematic_overconfidence triggers"
else
  fail "avg_drift magnitude > 0.15" "got avg=$avg"
fi

echo "--- 3d: balanced outcomes → no systematic overconfidence ---"
balanced_json='[
  {"ticket_id":"CRE-10","confidence_predicted":0.70,"confidence_actual":0.65,"outcome":"smooth","corrections_count":0,"decision_drift":"none"},
  {"ticket_id":"CRE-11","confidence_predicted":0.60,"confidence_actual":0.70,"outcome":"smooth","corrections_count":0,"decision_drift":"none"},
  {"ticket_id":"CRE-12","confidence_predicted":0.80,"confidence_actual":0.75,"outcome":"smooth","corrections_count":1,"decision_drift":"minor"}
]'

drift=$(planner_drift_compute "$balanced_json")
if echo "$drift" | jq -e '.aggregate.systematic_overconfidence == false' >/dev/null 2>&1; then
  pass "balanced predictions → systematic_overconfidence = false"
else
  fail "balanced predictions → systematic_overconfidence false" "got $(echo "$drift" | jq '.aggregate')"
fi

echo "--- 3e: drift count matches input ---"
count=$(echo "$drift" | jq -r '.aggregate.drift_count')
if [ "$count" = "3" ]; then
  pass "drift_count = 3 matches input"
else
  fail "drift_count = 3" "got $count"
fi

echo "--- 3f: per-ticket drift direction is correct (negative = over-predicted) ---"
# Single ticket: predicted 0.9, actual 0.5 → drift = -0.4 (planner was too confident)
single='[{"ticket_id":"CRE-99","confidence_predicted":0.90,"confidence_actual":0.50,"outcome":"rough","corrections_count":2,"decision_drift":"significant"}]'
drift=$(planner_drift_compute "$single")
drift_val=$(echo "$drift" | jq -r '.per_ticket[0].drift')
if echo "$drift_val" | awk '{exit ($1 < 0 ? 0 : 1)}'; then
  pass "over-prediction → negative drift ($drift_val)"
else
  fail "over-prediction → negative drift" "got $drift_val"
fi

echo "--- 3g: null confidence values handled gracefully ---"
null_json='[
  {"ticket_id":"CRE-50","outcome":"rough"},
  {"ticket_id":"CRE-51","confidence_predicted":0.80,"confidence_actual":0.70,"outcome":"smooth"}
]'
drift=$(planner_drift_compute "$null_json")
# Only CRE-51 should be in per_ticket (has confidence_predicted)
per_ticket_count=$(echo "$drift" | jq '.per_ticket | length')
if [ "$per_ticket_count" = "1" ]; then
  pass "tickets without confidence_predicted filtered out (count=$per_ticket_count)"
else
  fail "tickets without confidence_predicted filtered" "got count=$per_ticket_count"
fi

echo "--- 3h: feedback files as fleet-feedback.sh writes them ---"
# One object per file: {initiative_id, rundate, tickets: [...], summary}. Each
# tickets entry is the pipeline's planner-feedback payload plus source_tid and
# source_iso; it has no ticket_id field.
planner_state_init "INIT-FLEETFB" "fleet feedback shape"
init_dir="${TMPDIR}/.ticket-auto/initiatives/INIT-FLEETFB"
mkdir -p "${init_dir}/feedback"
_fleet_feedback_file() {
  jq -n --arg rundate "$1" --argjson tickets "$2" '{
    initiative_id: "INIT-FLEETFB", rundate: $rundate, tickets: $tickets,
    summary: {total_tickets: ($tickets | length), avg_confidence_actual: 0.4, drift_count: ($tickets | length),
      services_touched: [], readiness_gaps: {gate_stop_count: 0, gate_stop_codes: {}, verify_no_test_user_count: 0, affected_tickets: []}}
  }'
}
_fleet_feedback_file "2026-01-01" '[
  {"confidence_predicted":0.9,"confidence_actual":0.4,"outcome":"Rough","corrections_count":3,"files_changed":4,"services_touched":["api"],"decision_drift":"significant","source_tid":"CRE-31","source_iso":"2026-01-01T10:00:00Z"},
  {"confidence_predicted":0.9,"confidence_actual":0.4,"outcome":"Hard","corrections_count":2,"files_changed":2,"services_touched":[],"decision_drift":"significant","source_tid":"CRE-32","source_iso":"2026-01-01T11:00:00Z"}
]' >"${init_dir}/feedback/2026-01-01.json"
_fleet_feedback_file "2026-01-02" '[
  {"confidence_predicted":0.9,"confidence_actual":0.4,"outcome":"Rough","corrections_count":1,"files_changed":1,"services_touched":[],"decision_drift":"significant","source_tid":"CRE-33","source_iso":"2026-01-02T10:00:00Z"}
]' >"${init_dir}/feedback/2026-01-02.json"

drift=$(planner_drift_compute "$(planner_feedback_read_all "INIT-FLEETFB")")
if echo "$drift" | jq -e '.aggregate.drift_count == 3 and .aggregate.systematic_overconfidence == true' >/dev/null 2>&1; then
  pass "fleet feedback files → every tickets entry counted, systematic_overconfidence = true"
else
  fail "fleet feedback files → drift counted" "got $(echo "$drift" | jq -c '.aggregate')"
fi

echo "--- 3i: a fleet tickets entry is named by its source_tid ---"
ids=$(echo "$drift" | jq -c '[.per_ticket[].ticket_id] | sort')
if [ "$ids" = '["CRE-31","CRE-32","CRE-33"]' ]; then
  pass "per_ticket ids come from source_tid"
else
  fail "per_ticket ids come from source_tid" "got $ids"
fi

echo "--- 3j: a fleet feedback file with no tickets → a zero aggregate, not empty output ---"
# fleet-feedback.sh writes such a file for an initiative that has readiness
# gaps and no planner-feedback entry.
drift=$(planner_drift_compute "[$(_fleet_feedback_file "2026-01-03" '[]')]")
if echo "$drift" | jq -e '.per_ticket == [] and .aggregate.drift_count == 0 and .aggregate.systematic_overconfidence == false' >/dev/null 2>&1; then
  pass "no tickets entries → per_ticket [] and drift_count 0"
else
  fail "no tickets entries → zero aggregate" "got '${drift}'"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# 4. Absent vs unreadable feedback distinction
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- 4a: empty feedback directory → status absent ---"
planner_state_init "INIT-ABSENT" "test absent feedback"
init_dir="${TMPDIR}/.ticket-auto/initiatives/INIT-ABSENT"
mkdir -p "${init_dir}/feedback"

status=$(planner_feedback_status "INIT-ABSENT")
if echo "$status" | jq -e '.status == "absent"' >/dev/null 2>&1; then
  pass "empty feedback dir → status absent"
else
  fail "empty feedback dir → status absent" "got $status"
fi

echo "--- 4b: valid feedback files → status present ---"
echo '{"ticket_id":"CRE-1","confidence_predicted":0.8,"confidence_actual":0.6}' \
  >"${init_dir}/feedback/2026-07-01.json"
echo '{"ticket_id":"CRE-2","confidence_predicted":0.7,"confidence_actual":0.65}' \
  >"${init_dir}/feedback/2026-07-05.json"

status=$(planner_feedback_status "INIT-ABSENT")
if echo "$status" | jq -e '.status == "present"' >/dev/null 2>&1; then
  count=$(echo "$status" | jq -r '.count')
  if [ "$count" = "2" ]; then
    pass "2 valid feedback files → status present, count=2"
  else
    fail "2 valid feedback files → count=2" "got count=$count"
  fi
else
  fail "valid feedback files → status present" "got $status"
fi

echo "--- 4c: unreadable feedback files distinguished ---"
# Add a corrupted file
echo 'not valid json {{{' >"${init_dir}/feedback/2026-07-10-corrupt.json"

status=$(planner_feedback_status "INIT-ABSENT")
if echo "$status" | jq -e '.status == "unreadable"' >/dev/null 2>&1; then
  unreadable_count=$(echo "$status" | jq '.unreadable | length')
  if [ "$unreadable_count" -ge 1 ]; then
    pass "corrupt file detected → status unreadable with unreadable count $unreadable_count"
  else
    fail "corrupt file detected → unreadable list populated" "got $status"
  fi
else
  fail "corrupt file → status unreadable" "got $status"
fi

echo "--- 4d: read_all skips corrupt files, returns only valid JSON ---"
all=$(planner_feedback_read_all "INIT-ABSENT" 2>/dev/null)
# Should only include the 2 valid files, skipping the corrupt one
# The merge wraps each valid file; the output must itself be parseable JSON
if echo "$all" | jq -e '. ' >/dev/null 2>&1; then
  obj_count=$(echo "$all" | jq 'flatten | length' 2>/dev/null)
  if [ "$obj_count" = "2" ]; then
    pass "read_all returns valid JSON with 2 entries (corrupt skipped)"
  else
    fail "read_all returns 2 valid entries" "got count=$obj_count, json=$all"
  fi
else
  fail "read_all returns valid JSON (corrupt skipped)" "unparseable output: $all"
fi

echo "--- 4e: non-existent directory → status absent (not error) ---"
status=$(planner_feedback_status "INIT-NEVEREXISTED")
if echo "$status" | jq -e '.status == "absent"' >/dev/null 2>&1; then
  pass "non-existent feedback dir → status absent"
else
  fail "non-existent feedback dir → status absent" "got $status"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# 5. Re-plan state log recording
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- 5a: replan_record writes to state log ---"
planner_state_init "INIT-REPLOG" "test replan recording"
planner_replan_record "INIT-REPLOG" "manual" "3" "2" "1" "0" \
  '{"avg_drift":0.3,"systematic_overconfidence":true}'

log_content=$(planner_state_read "INIT-REPLOG")
if grep -q '|META|replan-start|start|' <<<"$log_content"; then
  pass "replan_record writes replan-start to state log"
else
  fail "replan_record writes replan-start" "not found in log"
fi

if grep -q '|META|replan-drift|start|' <<<"$log_content"; then
  pass "replan_record writes replan-drift to state log"
else
  fail "replan_record writes replan-drift" "not found in log"
fi

if grep -q '|META|replan-result|start|' <<<"$log_content"; then
  pass "replan_record writes replan-result to state log"
else
  fail "replan_record writes replan-result" "not found in log"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# 6. readiness-gaps aggregation (readiness-feedback-loop)
# ═══════════════════════════════════════════════════════════════════════════════

echo "--- 6a: readiness_gaps_compute sums per-key across feedback files ---"
rg_feedback='[
  {"summary":{"readiness_gaps":{"gate_stop_count":2,"gate_stop_codes":{"SCOPE_MISSING":2},"verify_no_test_user_count":0,"affected_tickets":["CRE-1","CRE-2"]}}},
  {"summary":{"readiness_gaps":{"gate_stop_count":1,"gate_stop_codes":{"SCOPE_MISSING":1,"TEST_USER_MISSING":1},"verify_no_test_user_count":1,"affected_tickets":["CRE-2","CRE-3"]}}}
]'
rg_computed=$(planner_readiness_gaps_compute "$rg_feedback")
if echo "$rg_computed" | jq -e '
    .gate_stop_count == 3
    and .gate_stop_codes.SCOPE_MISSING == 3
    and .gate_stop_codes.TEST_USER_MISSING == 1
    and .verify_no_test_user_count == 1
    and (.affected_tickets | sort) == ["CRE-1","CRE-2","CRE-3"]
  ' >/dev/null 2>&1; then
  pass "readiness_gaps_compute: per-key addition, not a shallow merge"
else
  fail "readiness_gaps_compute per-key addition" "got $rg_computed"
fi

echo "--- 6b: replan_record writes populated readiness-gaps line ---"
planner_state_init "INIT-REPLOG-RG" "test replan readiness gaps populated"
planner_replan_record "INIT-REPLOG-RG" "manual" "1" "1" "0" "0" \
  '{"avg_drift":0,"systematic_overconfidence":false}' "$rg_computed"

log_content=$(planner_state_read "INIT-REPLOG-RG")
rg_line=$(echo "$log_content" | grep '|META|replan-readiness-gaps|start|' || true)
if [ -n "$rg_line" ] && grep -q 'gate_stop_count":3' <<<"$rg_line"; then
  pass "replan_record writes populated replan-readiness-gaps line"
else
  fail "replan_record writes populated replan-readiness-gaps line" "got: $rg_line"
fi

echo "--- 6c: replan_record writes literal 'none' when readiness gaps are empty ---"
planner_state_init "INIT-REPLOG-RG-NONE" "test replan readiness gaps empty"
empty_rg=$(planner_readiness_gaps_compute "[]")
planner_replan_record "INIT-REPLOG-RG-NONE" "manual" "1" "1" "0" "0" \
  '{"avg_drift":0,"systematic_overconfidence":false}' "$empty_rg"

log_content=$(planner_state_read "INIT-REPLOG-RG-NONE")
if grep -q '|META|replan-readiness-gaps|start|none$' <<<"$log_content"; then
  pass "replan_record writes literal 'none' when readiness gaps are empty"
else
  fail "replan_record writes literal 'none' when empty" "got: $(echo "$log_content" | grep 'replan-readiness-gaps' || echo '(no line)')"
fi

echo "--- 6d: replan_record with no readiness_gaps_json arg (backward compat) writes 'none' ---"
planner_state_init "INIT-REPLOG-RG-OMITTED" "test replan readiness gaps omitted"
planner_replan_record "INIT-REPLOG-RG-OMITTED" "manual" "1" "1" "0" "0" \
  '{"avg_drift":0,"systematic_overconfidence":false}'

log_content=$(planner_state_read "INIT-REPLOG-RG-OMITTED")
if grep -q '|META|replan-readiness-gaps|start|none$' <<<"$log_content"; then
  pass "replan_record with omitted 8th arg → 'none' (backward compatible)"
else
  fail "replan_record omitted 8th arg → 'none'" "got: $(echo "$log_content" | grep 'replan-readiness-gaps' || echo '(no line)')"
fi

echo "--- 6e: regeneration eligibility is unaffected by readiness-gaps value ---"
# Re-run the same scope-restriction scenario from section 2 — readiness gaps
# never entered that computation, so this just reconfirms nothing in section 6
# touched planner_replan_eligible_tickets' inputs or outputs.
eligible_after_rg=$(planner_replan_eligible_tickets "INIT-SCOPE")
if echo "$eligible_after_rg" | jq -e 'length == 1 and .[0] == "ticket-CRE-10"' >/dev/null 2>&1; then
  pass "readiness-gaps computation does not affect regeneration eligibility"
else
  fail "readiness-gaps computation does not affect regeneration eligibility" "got $eligible_after_rg"
fi

echo "--- 6f: readiness_gaps_summarize treats a null/empty arg as 'none' ---"
if [ "$(planner_readiness_gaps_summarize "")" = "none" ]; then
  pass "readiness_gaps_summarize('') → none"
else
  fail "readiness_gaps_summarize('') → none" "got $(planner_readiness_gaps_summarize "")"
fi

# ═══════════════════════════════════════════════════════════════════════════════
# 7. planner_replan_validate_deps reads the Specify grammar (blocked-by:<ref>)
# ═══════════════════════════════════════════════════════════════════════════════
# Specify writes `blocked-by:<slug>` on the `## Labels` line — no braces,
# optionally backticked, space- or comma-separated. The old parser expected
# `blocked-by:{X}`, matched nothing, and the cycle check could never fire.

# Load the cycle checker up front so these cases test the parser, not the
# lib's own sourcing.
source "${LIB_DIR}/planner-deps-check.sh"

# _rv_spec <init> <slug> <labels line>
_rv_spec() {
  local d="${TMPDIR}/.ticket-auto/initiatives/$1/artifacts/specs"
  mkdir -p "$d"
  printf '# %s\n\n## Labels\n%s\n\n## Acceptance Criteria\n- [ ] it works\n' "$2" "$3" >"${d}/$2.md"
}

echo "--- 7a: Labels cycle (backticked + comma forms) → validate_deps returns 1 ---"
planner_state_init "INIT-RVCYC" "replan deps cycle"
_rv_spec INIT-RVCYC alpha-schema '`feature` `blocked-by:beta-api`'
_rv_spec INIT-RVCYC beta-api 'planned, feature, blocked-by:alpha-schema'
if planner_replan_validate_deps "INIT-RVCYC" 2>/dev/null; then
  fail "Labels cycle detected" "validate_deps returned 0 on alpha-schema <-> beta-api"
else
  pass "Labels cycle (blocked-by:<slug>, no braces) → validate_deps returns 1"
fi

echo "--- 7b: prefix ref cycle → validate_deps returns 1 ---"
planner_state_init "INIT-RVPFX" "replan deps prefix"
_rv_spec INIT-RVPFX exc-1-ingest 'feature blocked-by:exc-2'
_rv_spec INIT-RVPFX exc-2-report 'feature blocked-by:exc-1'
if planner_replan_validate_deps "INIT-RVPFX" 2>/dev/null; then
  fail "prefix-ref cycle detected" "validate_deps returned 0"
else
  pass "prefix refs resolve to sibling slugs → cycle detected"
fi

echo "--- 7c: acyclic chain + external ref → validate_deps returns 0 ---"
planner_state_init "INIT-RVOK" "replan deps ok"
_rv_spec INIT-RVOK a-model 'feature blocked-by:WIL-83'
_rv_spec INIT-RVOK b-service '`feature` `blocked-by:a-model`'
_rv_spec INIT-RVOK c-ui 'planned, feature, blocked-by:b-service, blocked-by:a-model'
if planner_replan_validate_deps "INIT-RVOK" 2>/dev/null; then
  pass "acyclic chain with external ref → validate_deps returns 0"
else
  fail "acyclic chain with external ref" "validate_deps returned non-zero"
fi

echo "--- 7c2: edge set equals the TicketGen reader's (sibling + external) ---"
got=$(planner_replan_deps_json "INIT-RVOK" 2>/dev/null || echo "ERR")
want='{"a-model":["WIL-83"],"b-service":["a-model"],"c-ui":["b-service","a-model"]}'
if [ "$(jq -cS . <<<"$got" 2>/dev/null)" = "$(jq -cS . <<<"$want")" ]; then
  pass "replan deps graph = $want"
else
  fail "replan deps graph" "got $got"
fi

echo "--- 7d: no specs dir → validate_deps returns 0 ---"
planner_state_init "INIT-RVNONE" "replan deps none"
if planner_replan_validate_deps "INIT-RVNONE" 2>/dev/null; then
  pass "no specs → validate_deps returns 0"
else
  fail "no specs → validate_deps returns 0" "returned non-zero"
fi

# ── 8. Replan mode is wired: SKILL.md reads references/replan.md, whose
# steps call this file's functions ────────────────────────────────────────
echo "--- 8a: SKILL.md reads the replan reference behind the mode condition ---"
SKILL_MD="${PLUGIN_ROOT}/skills/ticket-planner/SKILL.md"
REPLAN_REF="${PLUGIN_ROOT}/skills/ticket-planner/references/replan.md"
cond=$(grep -nF 'references/replan.md' "$SKILL_MD" | grep -F 'planner-skill-ref.sh" ticket-planner references/replan.md' | head -1 || true)
stub=$(grep -n '^### 6\. Replan mode' "$SKILL_MD" | head -1 | cut -d: -f1 || true)
if [ -f "$REPLAN_REF" ] && [[ "$cond" == *'`replan`'* ]] && [[ "$cond" == *'Read the printed path in full'* ]] &&
  [[ "$cond" == *'exits non-zero'* ]] && [ -n "$stub" ] && [ "${cond%%:*}" -lt "$stub" ] &&
  sed -n "$((stub + 1)),$((stub + 3))p" "$SKILL_MD" | grep -q '^Moved to `references/replan.md`'; then
  pass "condition, resolver call, full read and hard stop come before the step 6 stub"
else
  fail "SKILL.md conditional read of references/replan.md" "cond='${cond}' stub=${stub}"
fi
if grep -qiE 'spawn queue|Identify undispatched Backlog tickets' "$SKILL_MD" "$REPLAN_REF" 2>/dev/null; then
  fail "no prose replan steps and no spawn queue wording are left" "$(grep -niE 'spawn queue|Identify undispatched Backlog tickets' "$SKILL_MD" "$REPLAN_REF" | head -3)"
else
  pass "no prose replan steps and no spawn queue wording are left"
fi

echo "--- 8b: planner-skill-ref.sh resolves the reference and refuses to leave the skill ---"
got=$(bash "${LIB_DIR}/planner-skill-ref.sh" ticket-planner references/replan.md 2>/dev/null) && rc=0 || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$got" ] && cmp -s "$got" "$REPLAN_REF"; then
  pass "prints the path of this checkout's references/replan.md"
else
  fail "planner-skill-ref.sh resolves the reference" "rc=$rc got='$got'"
fi
got=$(bash "${LIB_DIR}/planner-skill-ref.sh" ticket-planner references/absent.md 2>/dev/null) && rc=0 || rc=$?
[ "$rc" -eq 1 ] && [ -z "$got" ] && pass "a file that does not exist: rc 1, nothing printed" || fail "absent reference" "rc=$rc got='$got'"
for bad in "../x.md" "/etc/passwd" ""; do
  got=$(bash "${LIB_DIR}/planner-skill-ref.sh" ticket-planner "$bad" 2>/dev/null) && rc=0 || rc=$?
  [ "$rc" -eq 2 ] && [ -z "$got" ] && pass "refuses file '${bad}' (rc 2)" || fail "refuses file '${bad}'" "rc=$rc got='$got'"
done

echo "--- 8c: the reference's first step runs this file's functions ---"
# _ref_block <n>: the n-th ```bash block of the reference.
_ref_block() {
  awk -v want="$1" '
    /^```bash$/ { n++; on = (n == want); next }
    /^```$/ { on = 0 }
    on { print }' "$REPLAN_REF" 2>/dev/null
}
step_a=$(_ref_block 1)
missing=""
for fn in planner_replan_flag_is_set planner_feedback_status planner_feedback_read_all planner_drift_compute \
  planner_readiness_gaps_compute planner_replan_eligible_tickets; do
  grep -qF "$fn" <<<"$step_a" || missing+=" $fn"
done
step_c=$(_ref_block 2)
for fn in planner_replan_validate_deps planner_replan_record; do
  grep -qF "$fn" <<<"$step_c" || missing+=" $fn"
done
if [ -z "$missing" ] && grep -qF 'source "${PLUGIN_ROOT}/lib/planner-replan.sh"' <<<"$step_a"; then
  pass "the reference sources planner-replan.sh and names every function it needs"
else
  fail "functions named in the reference" "missing:${missing:- none (no source line)}"
fi

_run_step_a() {
  printf '%s\n' "${step_a//<INIT_ID>/$1}" |
    REPOS_ROOT="$TMPDIR" PLUGIN_ROOT="$PLUGIN_ROOT" bash -s 2>/dev/null
}
planner_state_init "INIT-REFOFF" "replan reference, no flag"
out=$(_run_step_a "INIT-REFOFF") || true
if [ "$out" = "REPLAN=refused: INIT-REFOFF has no Regenerate flag" ]; then
  pass "no Regenerate flag: refused, no feedback read"
else
  fail "no Regenerate flag: refused" "$out"
fi

planner_state_init "INIT-REFON" "replan reference"
planner_replan_flag_set "INIT-REFON" >/dev/null
_created_ticket "INIT-REFON" "CRE-70"
_created_ticket "INIT-REFON" "CRE-71"
stamp_ticket_dispatch "CRE-71"
_created_ticket "INIT-REFON" "CRE-72" no-manifest
mkdir -p "${TMPDIR}/.ticket-auto/initiatives/INIT-REFON/feedback"
echo '[{"ticket_id":"CRE-70","confidence_predicted":0.9,"confidence_actual":0.5,"outcome":"Hard"}]' \
  >"${TMPDIR}/.ticket-auto/initiatives/INIT-REFON/feedback/2026-03-01.json"
out=$(_run_step_a "INIT-REFON") || true
if grep -qx 'ELIGIBLE=\["ticket-CRE-70"\]' <<<"$out" && grep -qx 'FEEDBACK_FILES=1' <<<"$out" &&
  [ "$(sed -n 's/^DRIFT=//p' <<<"$out" | jq -r '.aggregate.systematic_overconfidence')" = "true" ] &&
  [ "$(sed -n 's/^DRIFT=//p' <<<"$out" | jq -r '.per_ticket[0].ticket_id')" = "CRE-70" ] &&
  grep -q '^READINESS_GAPS={' <<<"$out" && grep -q '^FEEDBACK_STATUS={"status":"present"' <<<"$out"; then
  pass "flag set: drift, readiness gaps and the one undispatched Backlog ticket come from bash"
else
  fail "the reference's first step" "$out"
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
