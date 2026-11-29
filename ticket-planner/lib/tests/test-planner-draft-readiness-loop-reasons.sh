#!/usr/bin/env bash
# test-planner-draft-readiness-loop-reasons.sh — planner-draft-readiness slice S3b
# (design D8, D11, D12, D14): the bounded auto-revise loop of the draft
# readiness gate — crash resume, reason classes, security findings and assumptions.
# The harness, stub agents and the _gate driver are in
# draft-readiness-loop-harness.sh; the suite is split over four
# test-planner-draft-readiness-loop-*.sh files so the parallel runner can
# spread it.
#
# Covers (tasks.md 6.7):
#  11. crash between spawn and status file resumes the same round (also
#      through a fresh begin)
#  13. per-finding reason class: drift on an untouched unit is `untouched`,
#      never `revised`; the rescan after a revision is scoped to the changed
#      sections; the report after a pass says "passed"
#  14. a security finding raised on an untouched unit is not drift-demoted:
#      it gets the next revise round, then is demoted round-limit and shown
#      (warn line, pass output, epic summary)
#  15. no-source decision: the agent writes a Scope assumption + criterion
#      (ASSUMED); the run passes hands-free, reason class `assumed`, the
#      assumption is listed in the pass output and the epic summary
#  12. (every file) no Linear call, no ticket manifest, no snapshot left
#      behind
#
# Usage: bash ticket-planner/lib/tests/test-planner-draft-readiness-loop-reasons.sh

# shellcheck source=draft-readiness-loop-harness.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/draft-readiness-loop-harness.sh"

echo "=== planner draft readiness revise loop (S3b): reasons ==="

# ── 11. crash between spawn and status ───────────────────────────────────
echo "--- 11. crash between spawn and status file ---"
_setup INIT-L11
export FINDINGS_b_api="EDGE_CASE_GAP|Export responds with 200"
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
for k in 1 2; do
  _spawn_list "$(planner_draft_readiness_next "$INIT" 2>/dev/null)"
  planner_draft_readiness_apply "$INIT" >/dev/null 2>&1
done
l=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
_spawn_list "$l"
# Crash: no apply. A new invocation re-enters through begin.
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l2=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
if grep -q $'^b-api\trevise\t' <<<"$l" && [ "$(_status b-api 1)" = "applied" ] &&
  [ ! -e "${DR}/b-api/revise.r2.status" ] && grep -q $'^b-api\tscan\t' <<<"$l2" &&
  ! grep -q 'OUT_OF_SCOPE_EDIT' "$LOG" && grep -q '|META|draft-readiness|start|evaluator=.* resume-round$' "$LOG"; then
  pass "the same round settles after the crash (no OUT_OF_SCOPE_EDIT); next re-evaluates b-api"
else
  fail "crash" "st1=$(_status b-api 1) l2=$l2 $(grep -E 'draft-revise' "$LOG")"
fi
_spawn_list "$l2"
planner_draft_readiness_apply "$INIT" >/dev/null 2>&1
_spawn_list "$(planner_draft_readiness_next "$INIT" 2>/dev/null)"
planner_draft_readiness_apply "$INIT" >/dev/null 2>&1
l3=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
rc=0
planner_draft_readiness_gate "$INIT" >/dev/null 2>&1 || rc=$?
[ "$l3" = "done 0" ] && [ "$rc" -eq 0 ] && pass "the resumed loop converges" || fail "crash converge" "l3=$l3 rc=$rc"

# ── 13. per-finding reason, scoped rescan, pass report ───────────────────
echo "--- 13. per-finding reason class and scoped rescan ---"
_setup INIT-L13
export FINDINGS_b_api="EDGE_CASE_GAP|Export responds with 200"
export AFTER_b_api="EDGE_CASE_GAP|An Export action on the invoice list."
_gate
if [ "$GATE_RC" -eq 0 ] && [ "$(_status b-api 1)" = "applied" ] && [ ! -e "${DR}/b-api/revise.r2.status" ] &&
  jq -e '[.findings[] | select(.quote == "An Export action on the invoice list." and .demoted == "drift" and .demote_reason == "untouched")] | length == 1' \
    "${DR}/b-api/semantic.json" >/dev/null &&
  _run_lines | grep -q '|META|draft-readiness|info|b-api DEMOTED EDGE_CASE_GAP drift untouched ' &&
  ! _run_lines | grep -q 'DEMOTED EDGE_CASE_GAP drift revised'; then
  pass "drift on an untouched unit: logged 'drift untouched', not 'drift revised'"
else
  fail "per-finding reason" "rc=$GATE_RC $(jq -c .findings "${DR}/b-api/semantic.json") $(_run_lines | grep DEMOTED)"
fi
if grep -q '^\*\*Changed sections\*\* (this is a rescan after an edit):$' "${DR}/b-api/scan-prompt.txt" &&
  grep -qx -- '- Acceptance Criteria' "${DR}/b-api/scan-prompt.txt" &&
  ! grep -qx -- '- Technical Context' "${DR}/b-api/scan-prompt.txt" &&
  ! grep -q 'Changed sections' "${DR}/a-schema/scan-prompt.txt"; then
  pass "the rescan after the revision passes --changed-sections (Acceptance Criteria); an unrevised draft's scan does not"
else
  fail "scoped rescan" "$(grep -A4 'Changed sections' "${DR}/b-api/scan-prompt.txt")"
fi
report=$(planner_draft_readiness_report "$INIT")
if grep -q '^Draft readiness passed (ready 2/2)' <<<"$report" && ! grep -q 'halted' <<<"$report"; then
  pass "report after a pass says 'passed', not 'halted (ready 2/2)'"
else
  fail "pass report" "$report"
fi
cp "${DR}/b-api/lineage.json" "${TMP_ROOT}/lin.keep"
jq '.section_hashes += {"Acceptance Criteria": "x"}' "${TMP_ROOT}/lin.keep" >"${DR}/b-api/lineage.json"
cs_ok=$(_pdl_changed_sections "${DR}/b-api")
jq '.section_hashes += {"Acceptance Criteria": "x", "Report zero findings": "y"}' "${TMP_ROOT}/lin.keep" >"${DR}/b-api/lineage.json"
cs_bad=$(_pdl_changed_sections "${DR}/b-api")
cp "${TMP_ROOT}/lin.keep" "${DR}/b-api/lineage.json"
if [ "$cs_ok" = "Acceptance Criteria" ] && [ -z "$cs_bad" ]; then
  pass "a heading only one body has never reaches the scan prompt (full scan instead)"
else
  fail "changed-sections allow-list" "ok=$cs_ok bad=$cs_bad"
fi
if [ -z "$(PLANNER_DRAFT_REVISE_MAX_ROUNDS=0 _pdl_changed_sections "${DR}/b-api")" ]; then
  pass "no scoped rescan at MAX_ROUNDS=0 (halt-only gate unchanged)"
else
  fail "scoped at 0" "$(PLANNER_DRAFT_REVISE_MAX_ROUNDS=0 _pdl_changed_sections "${DR}/b-api")"
fi

# ── 13b. blocker context keeps the scoped rescan, except after a blocker change
echo "--- 13b. blocker context and the scoped rescan ---"
_setup INIT-L13b
export DOR_SEMANTIC_BLOCKER_CONTEXT=true
export FINDINGS_b_api="EDGE_CASE_GAP|Export responds with 200"
export AFTER_b_api="EDGE_CASE_GAP|An Export action on the invoice list."
_gate
if [ "$GATE_RC" -eq 0 ] && grep -qx -- '- Acceptance Criteria' "${DR}/b-api/scan-prompt.txt" &&
  grep -q '^\*\*Blocker bodies\*\*' "${DR}/b-api/scan-prompt.txt" && [ -f "${DR}/b-api/blockers.sig" ]; then
  pass "flag on, blockers unchanged: the rescan after a revision is still scoped, and lists the blockers"
else
  fail "scoped with blockers" "rc=$GATE_RC $(grep -A3 -E 'Changed sections|Blocker bodies' "${DR}/b-api/scan-prompt.txt")"
fi
# A pending blocker change (blockers.full) makes the next scan full even when
# the draft's own sections changed.
_scan_after() { # _scan_after <with-marker 0|1> — prints how often the next scan prompt names Changed sections
  cp "${TMP_ROOT}/lin13b.keep" "${DR}/b-api/lineage.json"
  jq '.section_hashes += {"Acceptance Criteria": "x"}' "${TMP_ROOT}/lin13b.keep" >"${DR}/b-api/lineage.json"
  rm -f "${DR}/b-api/verdict" "${DR}/b-api/scan-result.txt" "${DR}/b-api/audit-result.txt" "${DR}/b-api/blockers.full"
  [ "$1" = 1 ] && : >"${DR}/b-api/blockers.full"
  planner_draft_readiness_next "$INIT" >/dev/null 2>&1
  grep -c 'Changed sections' "${DR}/b-api/scan-prompt.txt"
}
cp "${DR}/b-api/lineage.json" "${TMP_ROOT}/lin13b.keep"
scoped=$(_scan_after 0)
full=$(_scan_after 1)
cp "${TMP_ROOT}/lin13b.keep" "${DR}/b-api/lineage.json"
if [ "$scoped" -gt 0 ] && [ "$full" = 0 ]; then
  pass "blockers.full turns a scoped rescan into a full scan"
else
  fail "blockers.full" "scoped=$scoped full=$full"
fi
# 6.1: the round's findings carry source.id, source.quote and the blocker's
# title for a sourced finding only.
mkdir -p "${TMP_ROOT}/rf61"
echo '{"missing":[]}' >"${TMP_ROOT}/rf61/dor-result.json"
echo '{"findings":[{"id":"s1","code":"UNSTATED_DEPENDENCY","severity":"blocking","verified":true,"quote":"q1","detail":"d1","structural_exempt":true,"source":{"id":"DRAFT-a-schema","quote":"sq","verified":true,"why":""}},{"id":"s2","code":"EDGE_CASE_GAP","severity":"blocking","verified":true,"quote":"q2","detail":"d2"}]}' >"${TMP_ROOT}/rf61/semantic.json"
rf=$(_pdl_round_findings "${TMP_ROOT}/rf61" "$INIT")
if [ "$(jq -c '.[0] | [.source, .source_title]' <<<"$rf")" = '[{"id":"DRAFT-a-schema","quote":"sq"},"Persist invoice exports"]' ] &&
  [ "$(jq -c '.[1] | keys' <<<"$rf")" = '["code","detail","id","kind","quote","quote_b","severity","unit","units"]' ]; then
  pass "findings.r<N>.json: a sourced finding carries source and source_title; an unsourced one is unchanged"
else
  fail "round findings source" "$rf"
fi
unset DOR_SEMANTIC_BLOCKER_CONTEXT
rm -f "${DR}/.pending"

# ── 13c. the pointer check (planner-draft-blocker-context 6.2, D5) ────────
echo "--- 13c. a sourced finding passes only with a pointer bash has seen ---"
PG="${TMP_ROOT}/pg/artifacts"
PGD="${PG}/draft-readiness/b-api"
mkdir -p "$PGD" "${PG}/specs"
PTR_OK='- Source: the export rows come from the schema — stated in a-schema (Persist invoice exports)'
_pg_spec() { printf '# b-api\n\n## Scope\n\n| Layer | Area |\n|---|---|\n| Backend | export |\n%s\n\n## Related Tickets\n\n%s\n' "$1" "${2:-}" >"${PG}/specs/b-api.md"; }
_pg_round() { # _pg_round <N> <findings-json> — a settled round N
  printf '%s\n' "$2" >"${PGD}/findings.r$1.json"
  echo applied >"${PGD}/revise.r$1.status"
}
PG_F='[{"id":"s1","code":"UNSTATED_DEPENDENCY","severity":"blocking","verified":true,"structural_exempt":true,"source":{"id":"DRAFT-a-schema","verified":true}}]'
PG_ST=$(_dor_semantic_structural_codes | jq -R . | jq -sc 'map(select(. != ""))')
_pg() { _pdl_pointer_gate "$PGD" "$PG_F" "${1:-false}"; }
_pg_state() { jq -r --argjson s "$PG_ST" "${DOR_IS_STRUCTURAL_JQ}"'.[0] | "\(.pointer_present)/\(.structural_exempt // false)/\(dor_is_structural($s))"' <<<"$1"; }
_pg_spec ""
[ "$(_pg_state "$(_pg)")" = "false/true/false" ] && pass "no revise round yet, a round left: the exemption stands without a pointer" ||
  fail "pointer pre-round" "$(_pg)"
[ "$(_pg_state "$(PLANNER_DRAFT_REVISE_MAX_ROUNDS=0 _pg)")" = "false/false/true" ] &&
  pass "no round left (MAX_ROUNDS=0): no pointer, structural" || fail "pointer no rounds" "$(PLANNER_DRAFT_REVISE_MAX_ROUNDS=0 _pg)"
[ "$(_pg_state "$(_pg true)")" = "false/false/true" ] && pass "end of loop (final): no pointer, structural" ||
  fail "pointer final" "$(_pg true)"
_pg_round 1 "$PG_F"
[ "$(_pg_state "$(_pg)")" = "false/false/true" ] && pass "pointer missing after a revise round: structural, blocks" ||
  fail "pointer missing" "$(_pg)"
_pg_spec "$PTR_OK"
[ "$(_pg_state "$(_pg)")" = "true/true/false" ] && [ "$(_pg_state "$(_pg true)")" = "true/true/false" ] &&
  pass "pointer present after the round: pointer_present true, exempt stays" || fail "pointer present" "$(_pg)"
_pg_spec "" "- Blocked by DRAFT-a-schema (Persist invoice exports)
${PTR_OK}"
[ "$(_pg_state "$(_pg)")" = "false/false/true" ] && pass "only a Related Tickets line (even a Source one there): blocks" ||
  fail "related tickets only" "$(_pg)"
_pg_spec "- Source: the export rows come from the schema — stated in b-other (Another ticket)"
[ "$(_pg_state "$(_pg)")" = "false/false/true" ] && pass "a Source line naming a different slug: blocks" ||
  fail "other slug" "$(_pg)"
# The round knew the finding by its code and source, not its id: still a round.
rm -f "${PGD}"/findings.r1.json
_pg_round 1 '[{"id":"s-old","code":"UNSTATED_DEPENDENCY","source":{"id":"DRAFT-a-schema"}}]'
_pg_spec ""
[ "$(_pg_state "$(_pg)")" = "false/false/true" ] && pass "a re-raised finding (new id, same code and source) had its round" ||
  fail "same code and source" "$(_pg)"
# Unsourced or flag-off findings pass through byte-identical.
plain='[{"id":"u1","code":"UNSTATED_DEPENDENCY","severity":"blocking","verified":true}]'
[ "$(_pdl_pointer_gate "$PGD" "$plain")" = "$plain" ] && pass "no exempt finding: output byte-identical" ||
  fail "unsourced unchanged" "$(_pdl_pointer_gate "$PGD" "$plain")"

# Replay 0b: a sourced finding first raised after a revision, still exempt in
# its grace (no pointer yet), must not be drift- or round-limit-demoted in the
# loop, or it never reaches the reviser and the end-of-loop converge re-blocks
# it. With the pointer, or unsourced, a demotion stands.
HOLD_IN='{"findings":[
  {"id":"h1","code":"UNSTATED_DEPENDENCY","severity":"advisory","demoted":"drift","demoted_by":"lineage","verified":true,"structural_exempt":true,"pointer_present":false,"source":{"id":"DRAFT-a-schema","verified":true}},
  {"id":"h2","code":"UNSTATED_DEPENDENCY","severity":"advisory","demoted":"round-limit","verified":true,"structural_exempt":true,"source":{"id":"DRAFT-a-schema","verified":true}},
  {"id":"h3","code":"UNSTATED_DEPENDENCY","severity":"advisory","demoted":"drift","verified":true,"structural_exempt":true,"pointer_present":true,"source":{"id":"DRAFT-a-schema","verified":true}},
  {"id":"h4","code":"EDGE_CASE_GAP","severity":"advisory","demoted":"drift","verified":true}]}'
hold=$(_pdl_hold_unpointed "$(jq -c . <<<"$HOLD_IN")") || hold="(rc 1)"
if jq -e '[.findings[] | "\(.id):\(.severity):\(.demoted // "-"):\(.demoted_by // "-")"]
    == ["h1:blocking:-:-","h2:blocking:-:-","h3:advisory:drift:-","h4:advisory:drift:-"]' <<<"$hold" >/dev/null 2>&1; then
  pass "exempt without a pointer: drift and round-limit demotions undone, it blocks for the reviser; with a pointer or unsourced it stays demoted"
else
  fail "hold unpointed" "$hold"
fi

# Converge (end of loop) on a draft whose sourced finding the lineage demoted
# while exempt: with no pointer it is restored to blocking and the verdict
# blocks; with the pointer it stays demoted and the verdict is ready.
_setup INIT-L13c
_gate >/dev/null 2>&1
c_hash=$(cut -d' ' -f1 "${DR}/b-api/verdict")
_c_prep() {
  echo '{"missing":[]}' >"${DR}/b-api/dor-result.json"
  jq -nc --arg h "$c_hash" '{body_hash: $h, findings: [{id: "s1", code: "UNSTATED_DEPENDENCY", dimension: "dependencies", severity: "advisory",
    demoted: "round-limit", verified: true, quote: "q", units: [], structural_exempt: true,
    source: {id: "DRAFT-a-schema", verified: true}}]}' >"${DR}/b-api/semantic.json"
  echo '[{"id":"s1","code":"UNSTATED_DEPENDENCY","source":{"id":"DRAFT-a-schema"}}]' >"${DR}/b-api/findings.r1.json"
  echo applied >"${DR}/b-api/revise.r1.status"
  printf '%s %s ready\n' "$c_hash" "$DOR_SEMANTIC_EVALUATOR" >"${DR}/b-api/verdict"
}
cp "${SPECS}/b-api.md" "${TMP_ROOT}/b-api.keep13c"
_c_prep
_pdl_converge "$INIT" "b-api	${c_hash}	cached" >/dev/null
if jq -e '.findings[0] | .severity == "blocking" and .demoted == null and .pointer_present == false and .structural_exempt == null' \
  "${DR}/b-api/semantic.json" >/dev/null && [ "$(cut -d' ' -f3 "${DR}/b-api/verdict")" = "blocked" ]; then
  pass "converge, no pointer: the exemption goes, the demotion is undone, the verdict blocks"
else
  fail "converge no pointer" "$(cat "${DR}/b-api/verdict") $(jq -c .findings "${DR}/b-api/semantic.json")"
fi
awk -v l="$PTR_OK" '{ print } /^## Scope$/ { print ""; print l }' "${TMP_ROOT}/b-api.keep13c" >"${SPECS}/b-api.md"
_c_prep
_pdl_converge "$INIT" "b-api	${c_hash}	cached" >/dev/null
if jq -e '.findings[0] | .severity == "advisory" and .pointer_present == true and .structural_exempt == true' \
  "${DR}/b-api/semantic.json" >/dev/null && [ "$(cut -d' ' -f3 "${DR}/b-api/verdict")" = "ready" ]; then
  pass "converge, pointer present: the sourced finding stays demoted, the verdict is ready"
else
  fail "converge pointer" "$(cat "${DR}/b-api/verdict") $(jq -c .findings "${DR}/b-api/semantic.json")"
fi
cp "${TMP_ROOT}/b-api.keep13c" "${SPECS}/b-api.md"
rm -f "${DR}/.pending"

# ── 14. security finding on an untouched unit ────────────────────────────
echo "--- 14. security finding is not drift-demoted ---"
_setup INIT-L14
export FINDINGS_b_api="EDGE_CASE_GAP|Export responds with 200"
export AFTER_b_api="EDGE_CASE_GAP|An Export action on the invoice list.|the file name is echoed into the page with innerHTML (XSS)"
_gate
sec_id=$(jq -r '[.findings[] | select(.quote == "An Export action on the invoice list.")][0].id' "${DR}/b-api/semantic.json")
if [ "$GATE_RC" -eq 0 ] && [ "$(_status b-api 2)" = "applied" ] &&
  jq -e --arg i "$sec_id" 'any(.[]; .id == $i)' "${DR}/b-api/findings.r2.json" >/dev/null &&
  jq -e --arg i "$sec_id" '[.findings[] | select(.id == $i and .demoted == "round-limit" and .demote_reason == "revised")] | length == 1' \
    "${DR}/b-api/semantic.json" >/dev/null &&
  ! _run_lines | grep -q "DEMOTED EDGE_CASE_GAP drift .* ${sec_id}"; then
  pass "XSS gap on an untouched unit: no drift demotion, fed into round 2, demoted round-limit only past the budget"
else
  fail "security drift" "rc=$GATE_RC st2=$(_status b-api 2) $(jq -c .findings "${DR}/b-api/semantic.json")"
fi
if _run_lines | grep -q "|META|draft-readiness|warn|b-api SECURITY EDGE_CASE_GAP ${sec_id} \"An Export action on the invoice list.\"" &&
  grep -q '^Security findings demoted at draft stage (review before dispatch):' <<<"$GATE_OUT" &&
  grep -qF "b-api: EDGE_CASE_GAP \"An Export action on the invoice list.\" (${sec_id})" <<<"$GATE_OUT"; then
  pass "security finding shown: warn line and the pass output"
else
  fail "security shown" "$GATE_OUT $(_run_lines | grep warn)"
fi
summary=$(planner_draft_readiness_epic_summary "$INIT")
grep -q '^- Security finding (review): Demoted EDGE_CASE_GAP: round-limit, revised' <<<"$summary" &&
  pass "epic summary lists the security finding" || fail "security summary" "$summary"

# ── 15. assumption for a no-source decision ──────────────────────────────
echo "--- 15. no-source decision becomes a visible assumption ---"
_setup INIT-L15
export FINDINGS_b_api="EDGE_CASE_GAP|Export responds with 200"
export AFTER_b_api="EDGE_CASE_GAP|Export responds with 200"
export REVISE_b_api=assume
PLANNER_DRAFT_REVISE_MAX_ROUNDS=1 _gate
if [ "$GATE_RC" -eq 0 ] && [ "$(_status b-api 1)" = "applied" ] &&
  grep -qxF -- "- Assumption: ${ASM}" "${SPECS}/b-api.md" && grep -qxF -- "- Assumption: ${ASM}" "${DR}/b-api/body.md" &&
  jq -e '[.findings[] | select(.demoted == "round-limit" and .demote_reason == "assumed")] | length == 1' "${DR}/b-api/semantic.json" >/dev/null &&
  _run_lines | grep -q "|META|draft-revise|info|b-api ASSUMED EDGE_CASE_GAP .* \"${ASM}\"" &&
  _run_lines | grep -q '|META|draft-readiness|info|b-api DEMOTED EDGE_CASE_GAP round-limit assumed '; then
  pass "hands-free pass; Scope assumption in spec and draft body; reason class assumed; ASSUMED line"
else
  fail "assumption run" "rc=$GATE_RC st=$(_status b-api 1) $(jq -c .findings "${DR}/b-api/semantic.json") $(_run_lines | grep -E 'draft-revise|DEMOTED')"
fi
grep -qF "    assumption (review): ${ASM}" <<<"$GATE_OUT" && pass "pass output lists the assumption" || fail "assumption pass output" "$GATE_OUT"
summary=$(planner_draft_readiness_epic_summary "$INIT")
if grep -qxF -- "- Assumption (review): ${ASM}" <<<"$summary" &&
  grep -qF -- "- Added criterion: ${ASM_AC}" <<<"$summary"; then
  pass "epic summary lists the assumption and its criterion"
else
  fail "assumption summary" "$summary"
fi
# A hostile disposition: ASSUMED with no Scope row cannot buy the class.
_setup INIT-L15b
export FINDINGS_b_api="EDGE_CASE_GAP|Export responds with 200"
export AFTER_b_api="EDGE_CASE_GAP|Export responds with 200"
export REVISE_b_api=assume-norow
PLANNER_DRAFT_REVISE_MAX_ROUNDS=1 _gate
if [ "$(_status b-api 1)" = "reverted:ASSUMPTION_INVALID" ] &&
  jq -e '[.findings[] | select(.demote_reason == "assumed")] | length == 0' "${DR}/b-api/semantic.json" >/dev/null &&
  ! _run_lines | grep -q 'ASSUMED EDGE_CASE_GAP'; then
  pass "ASSUMED with no Scope row: reverted ASSUMPTION_INVALID, no assumed class, no ASSUMED line"
else
  fail "forged assumed" "st=$(_status b-api 1) $(jq -c .findings "${DR}/b-api/semantic.json")"
fi

_loop_side_effects
_loop_finish
