#!/usr/bin/env bash
# test-planner-draft-readiness-gate-flow.sh — planner-draft-readiness slice
# S2b, scenarios 1–3 of the halt-only draft readiness gate. Split from
# test-planner-draft-readiness-gate.sh with the scenario bodies unchanged;
# shared setup and stubs live in draft-readiness-gate-harness.sh.
#
# Covers:
#   1. A first run lists a scan per draft, then an audit, then `done 0`;
#      every draft gets a verdict and the gate passes. No ticket manifest, no
#      _index entry and no Linear call.
#   2. A second run on unchanged specs spawns nothing; both runs write their
#      own `draft-readiness|done` line.
#   3. Editing one spec re-evaluates only that spec.
#   4. Blocker context (planner-draft-blocker-context): flag off needs no
#      sidecar; enabling makes every draft stale once; the scan lists the
#      sibling blocker; blockers.sig; a blocker edit rescans its dependent in
#      full; flag off ignores a sidecar.
#   5. Initiative review (planner-initiative-review S3): flag off leaves the
#      spawn list, apply output and pass report byte-identical (goldens in
#      scenario 1) and writes no _initiative/; shadow adds the two review
#      spawns to round 0's list only, counted in the spawn budget (a halt when
#      they tip it); a high-severity finding changes no verdict and opens no
#      revise round; a resume on unchanged specs spawns nothing.
#
# Usage: bash ticket-planner/lib/tests/test-planner-draft-readiness-gate-flow.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/draft-readiness-gate-harness.sh"

echo "=== planner draft readiness gate (S2b): flow ==="

# ── 1. first run ─────────────────────────────────────────────────────────
echo "--- 1. first run: scan, audit, verdicts ---"
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l1=$(planner_draft_readiness_next "$INIT")
if [ "$(printf '%s\n' "$l1" | cut -f1,2 | tr '\t\n' ': ')" = "a-schema:scan b-api:scan " ]; then
  pass "first list: one scan per draft"
else
  fail "first list" "$l1"
fi
# Goldens (planner-draft-blocker-context 1.2): with DOR_SEMANTIC_BLOCKER_CONTEXT
# unset, the prompts and the refresh output are byte-identical to before.
for s in a-schema b-api; do
  _golden_check "golden: ${s} scan prompt unchanged" "draft-${s}-scan-prompt.txt" "${DR}/${s}/scan-prompt.txt"
  _golden_check "golden: ${s} scan request unchanged" "draft-${s}-scan-request.json" "${DR}/${s}/scan-result.request.json"
done
# Flag-off goldens (planner-initiative-review S3): with PLANNER_INITIATIVE_REVIEW
# unset, the spawn list, apply's output and the pass report are byte-identical.
printf '%s\n' "$l1" >"${TMP_ROOT}/next-r0.txt"
_golden_check "golden: round 0 spawn list unchanged (initiative review off)" "draft-next-r0.txt" "${TMP_ROOT}/next-r0.txt"
_spawn_list "$l1"
planner_draft_readiness_apply "$INIT" >"${TMP_ROOT}/apply-out.txt" 2>&1
_golden_check "golden: apply output unchanged (initiative review off)" "draft-apply-out.txt" "${TMP_ROOT}/apply-out.txt"
l2=$(planner_draft_readiness_next "$INIT")
if [ "$(printf '%s\n' "$l2" | cut -f2 | sort -u)" = "audit" ] && [ "$(printf '%s\n' "$l2" | grep -c .)" = 2 ]; then
  pass "second list: the audits, built after the scans returned"
else
  fail "second list" "$l2"
fi
for s in a-schema b-api; do
  _golden_check "golden: ${s} audit prompt unchanged" "draft-${s}-audit-prompt.txt" "${DR}/${s}/audit-prompt.txt"
  _golden_check "golden: ${s} audit request unchanged" "draft-${s}-audit-request.json" "${DR}/${s}/audit-result.request.json"
done
_spawn_list "$l2"
planner_draft_readiness_apply "$INIT"
l3=$(planner_draft_readiness_next "$INIT")
rc=0
planner_draft_readiness_gate "$INIT" >/dev/null 2>&1 || rc=$?
if [ "$l3" = "done 0" ] && [ "$rc" -eq 0 ] &&
  grep -q '|META|draft-readiness|done|ready 2/2$' "$LOG" &&
  [ "$(cut -d' ' -f3 "${DR}/a-schema/verdict")" = "ready" ] && [ -s "${DR}/b-api/semantic.json" ]; then
  pass "done 0, verdicts ready, gate passes with ready 2/2"
else
  fail "first gate" "l3=$l3 rc=$rc $(tail -3 "$LOG")"
fi
planner_draft_readiness_report "$INIT" >"${TMP_ROOT}/report-pass.txt" 2>&1
_golden_check "golden: pass report unchanged (initiative review off)" "draft-report-pass.txt" "${TMP_ROOT}/report-pass.txt"
planner_draft_readiness_refresh "$INIT" >"${TMP_ROOT}/refresh-out.txt" 2>/dev/null
_golden_check "golden: refresh output unchanged" "draft-refresh.txt" "${TMP_ROOT}/refresh-out.txt"
if [ ! -e "${REPOS_ROOT}/.ticket-auto/initiatives/_index" ] && [ ! -e "${IDIR}/tickets" ] &&
  [ ! -s "$LINEAR_CALLS" ] && [ -z "$(ls -A "$TMPDIR")" ]; then
  pass "no ticket manifest, no _index entry, no Linear call, sandbox removed"
else
  fail "side effects" "$(find "$REPOS_ROOT" -name manifest.json) $(ls -A "$TMPDIR")"
fi

# ── 2. cache ─────────────────────────────────────────────────────────────
echo "--- 2. unchanged specs: cache hit ---"
_gate
if [ "$GATE_RC" -eq 0 ] && [ "$SPAWNS" -eq 0 ] && [ "$(_done_count)" -eq 2 ]; then
  pass "second run spawns nothing; both runs wrote their own done line"
else
  fail "cache" "rc=$GATE_RC spawns=$SPAWNS done=$(_done_count)"
fi

# ── 3. one spec edited ───────────────────────────────────────────────────
echo "--- 3. one edited spec ---"
sed -i 's/The Export button appears on the invoice list/The Export button appears on the invoice list toolbar/' "${SPECS}/a-schema.md"
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l=$(planner_draft_readiness_next "$INIT")
if [ "$(printf '%s\n' "$l" | cut -f1,2)" = "$(printf 'a-schema\tscan')" ]; then
  pass "only the edited spec is re-evaluated"
else
  fail "edit" "$l"
fi
_spawn_list "$l"
planner_draft_readiness_apply "$INIT"
_spawn_list "$(planner_draft_readiness_next "$INIT")"
planner_draft_readiness_apply "$INIT"
planner_draft_readiness_gate "$INIT" >/dev/null 2>&1
# Scenario 1 passed, then a spec changed: Crosscheck runs again, once.
[ "$(wc -l <"$CROSSCHECK_CALLS")" -eq 1 ] && pass "a spec edited after a passed run: Crosscheck re-run once" ||
  fail "crosscheck rerun" "$(wc -l <"$CROSSCHECK_CALLS")"

# A spawn list from a crashed run is dropped by begin (no failed attempt),
# and every list is strictly spawn rows or `done N`.
sed -i 's/invoice list toolbar/invoice list toolbar menu/' "${SPECS}/a-schema.md"
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
planner_draft_readiness_next "$INIT" >/dev/null 2>&1 # crash: no agent ran
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
if [ ! -e "${DR}/a-schema/attempts" ] && grep -q $'^a-schema\tscan\t' <<<"$l" &&
  printf '%s\n' "$l" | awk -F'\t' 'NF != 5 { bad = 1 } END { exit bad }'; then
  pass "begin drops a stale spawn list; list rows have 5 fields"
else
  fail "stale pending" "attempts=$(cat "${DR}/a-schema/attempts" 2>/dev/null) l=$l"
fi
_spawn_list "$l"
planner_draft_readiness_apply "$INIT"
_spawn_list "$(planner_draft_readiness_next "$INIT")"
planner_draft_readiness_apply "$INIT"
planner_draft_readiness_gate "$INIT" >/dev/null 2>&1

# ── 4. blocker context (planner-draft-blocker-context 4.2, 4.3, 4.5) ─────
echo "--- 4. blocker context ---"
# Flag off: verdicts carry no blockers.sig, and none is needed.
r=$(planner_draft_readiness_refresh "$INIT" 2>/dev/null)
if [ -z "$(find "$DR" -name blockers.sig -o -name blockers.txt)" ] && ! grep -q $'\tstale$' <<<"$r"; then
  pass "flag off: no sidecar written, and no sidecar does not make a draft stale"
else
  fail "flag off sidecar" "$r $(find "$DR" -name 'blockers.*')"
fi
export DOR_SEMANTIC_BLOCKER_CONTEXT=true
r=$(planner_draft_readiness_refresh "$INIT" 2>/dev/null)
if [ "$(cut -f3 <<<"$r" | sort -u)" = "stale" ] && [ ! -e "${DR}/b-api/verdict" ]; then
  pass "first run after enabling: every draft stale once"
else
  fail "first run after enabling" "$r"
fi
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
if grep -qxF -- "- DRAFT-a-schema (direct): ${DR}/a-schema/body.md" "${DR}/b-api/scan-prompt.txt" &&
  [ "$(cat "${DR}/b-api/blockers.txt")" = "$(printf 'DRAFT-a-schema\tdirect\ta-schema/body.md')" ] &&
  grep -qxF -- '- none' "${DR}/a-schema/scan-prompt.txt" &&
  jq -e '.blockers[0].id == "DRAFT-a-schema" and .blockers[0].rel == "a-schema/body.md"' "${DR}/b-api/scan-result.request.json" >/dev/null; then
  pass "flag on: the scan prompt lists the sibling blocker; blockers.txt next to scan-prompt.txt; request records it"
else
  fail "flag on prompt" "$(grep -A2 'Blocker bodies' "${DR}/b-api/scan-prompt.txt")"
fi
_spawn_list "$l"
planner_draft_readiness_apply "$INIT"
_spawn_list "$(planner_draft_readiness_next "$INIT")"
planner_draft_readiness_apply "$INIT"
rc=0
[ "$(planner_draft_readiness_next "$INIT")" = "done 0" ] && planner_draft_readiness_gate "$INIT" >/dev/null 2>&1 || rc=$?
ha=$(_hash_of a-schema)
if [ "$rc" -eq 0 ] && [ "$(cat "${DR}/b-api/blockers.sig")" = "$(printf 'DRAFT-a-schema\t%s' "$ha")" ] &&
  [ -f "${DR}/a-schema/blockers.sig" ] && [ ! -s "${DR}/a-schema/blockers.sig" ] &&
  [ "$(head -c 7 "${DR}/b-api/verdict")" = "sha256:" ] && [ ! -e "${DR}/b-api/blockers.full" ]; then
  pass "blockers.sig next to verdict: the (id, hash) list the scan saw; verdict format unchanged"
else
  fail "sidecar" "rc=$rc sig=$(cat "${DR}/b-api/blockers.sig" 2>/dev/null) $(tail -2 "$LOG")"
fi
_gate
[ "$GATE_RC" -eq 0 ] && [ "$SPAWNS" -eq 0 ] && pass "flag on, nothing changed: cache hit" ||
  fail "flag on cache" "rc=$GATE_RC spawns=$SPAWNS"
# A blocker edit that cannot change b-api's verdict (b-api holds no finding
# a blocker could source or unsource) keeps it: cached, the sig moves on to
# the new body, no full-scan marker (the run b replay's rescan cascade).
bh=$(_hash_of b-api)
sed -i 's/invoice list toolbar menu/invoice list toolbar menu row/' "${SPECS}/a-schema.md"
r=$(planner_draft_readiness_refresh "$INIT" 2>/dev/null)
if grep -qxF "$(printf 'b-api\t%s\tcached' "$bh")" <<<"$r" && grep -q $'^a-schema\t.*\tstale$' <<<"$r" &&
  [ "$(cat "${DR}/b-api/blockers.sig")" = "$(printf 'DRAFT-a-schema\t%s' "$(_hash_of a-schema)")" ] &&
  [ ! -e "${DR}/b-api/blockers.full" ]; then
  pass "blocker edit that cannot change the verdict: the dependent stays cached, its sig moves on"
else
  fail "irrelevant blocker edit" "$r"
fi
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
[ "$(cut -f1,2 <<<"$l" | tr '\t\n' ': ')" = "a-schema:scan " ] && pass "only the edited blocker is rescanned" ||
  fail "irrelevant edit spawns" "$l"
_spawn_list "$l"
planner_draft_readiness_apply "$INIT"
_spawn_list "$(planner_draft_readiness_next "$INIT")"
planner_draft_readiness_apply "$INIT"
planner_draft_readiness_gate "$INIT" >/dev/null 2>&1
# A blocker edit makes the dependent stale when it can change its verdict:
# here b-api holds a blocking UNSTATED_DEPENDENCY with no verified source,
# which the blocker's new text might state.
jq -c '.findings = [{id: "u1", code: "UNSTATED_DEPENDENCY", severity: "blocking", verified: true, quote: "q", detail: "d"}]' \
  "${DR}/b-api/semantic.json" >"${DR}/b-api/semantic.json.tmp" && mv -f "${DR}/b-api/semantic.json.tmp" "${DR}/b-api/semantic.json"
sed -i 's/invoice list toolbar menu row/invoice list toolbar menu bar/' "${SPECS}/a-schema.md"
r=$(planner_draft_readiness_refresh "$INIT" 2>/dev/null)
if grep -qxF "$(printf 'b-api\t%s\tstale' "$bh")" <<<"$r" && grep -q $'^a-schema\t.*\tstale$' <<<"$r" &&
  [ -e "${DR}/b-api/blockers.full" ]; then
  pass "blocker edit that can change the verdict: the dependent is stale though its own body is unchanged"
else
  fail "blocker edit" "$r"
fi
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
if [ "$(cut -f1,2 <<<"$l" | tr '\t\n' ': ')" = "a-schema:scan b-api:scan " ] &&
  jq -e 'has("changed_sections") | not' "${DR}/b-api/scan-result.request.json" >/dev/null; then
  pass "blocker-only rescan is a full scan (no changed sections)"
else
  fail "blocker rescan" "$l"
fi
_spawn_list "$l"
planner_draft_readiness_apply "$INIT"
_spawn_list "$(planner_draft_readiness_next "$INIT")"
planner_draft_readiness_apply "$INIT"
planner_draft_readiness_gate "$INIT" >/dev/null 2>&1
if [ "$(cat "${DR}/b-api/blockers.sig")" = "$(printf 'DRAFT-a-schema\t%s' "$(_hash_of a-schema)")" ] &&
  [ ! -e "${DR}/b-api/blockers.full" ] && ! grep -q $'\tstale$' <<<"$(planner_draft_readiness_refresh "$INIT" 2>/dev/null)"; then
  pass "after the rescan: sig names the new blocker body, nothing stale"
else
  fail "after rescan" "$(cat "${DR}/b-api/blockers.sig")"
fi
# Flag off again: the sidecars are ignored (a stale one included).
printf 'DRAFT-a-schema\tsha256:old\n' >"${DR}/b-api/blockers.sig"
unset DOR_SEMANTIC_BLOCKER_CONTEXT
r=$(planner_draft_readiness_refresh "$INIT" 2>/dev/null)
! grep -q $'\tstale$' <<<"$r" && pass "flag off: a differing sidecar is not read" || fail "flag off ignore" "$r"

# ── 5. initiative review, shadow (planner-initiative-review S3, D4) ──────
echo "--- 5. initiative review (shadow) ---"
[ ! -e "${DR}/_initiative" ] && pass "flag off: four scenarios wrote no _initiative/ dir" ||
  fail "flag off _initiative" "$(ls "${DR}/_initiative")"
cat >"${IDIR}/artifacts/intent.md" <<'INTENT'
# Validated Business Intent: invoice export

## Original Brief

> # Invoice export
>
> ## In scope
>
> - Export downloads a file named invoices.csv.
> - Finance can schedule a weekly export by email.

## Intent Seal

sha256: 0000000000000000000000000000000000000000000000000000000000000000
INTENT
# The two review agents are stubbed here; draft rows go to _spawn_list.
# IR_MISSING=1 writes no review result.
_spawn_shadow() {
  local list="$1" drafts slug kind type pf rf
  drafts=$(grep -v $'^_initiative\t' <<<"$list" || true)
  while IFS=$'\t' read -r slug kind type pf rf; do
    [ "$slug" = "_initiative" ] || continue
    [ -s "$pf" ] || echo "empty prompt $pf" >&2
    [ "${IR_MISSING:-}" = "1" ] && continue
    if [ "$kind" = "initiative-review-a" ]; then
      cat >"$rf" <<'AJSON'
{"rows": [
 {"req": "R1", "section": "in-scope", "brief_quote": "Export downloads a file named invoices.csv.", "spanning": false, "status": "COVERED",
  "covered_by": [{"ticket": "DRAFT-b-api", "quote": "Export downloads a file named invoices.csv"}]},
 {"req": "R2", "section": "in-scope", "brief_quote": "Finance can schedule a weekly export by email.", "spanning": false, "status": "NONE",
  "covered_by": [], "reason": "No ticket schedules an export.", "proposed_owner": "DRAFT-b-api"}
]}
AJSON
    else
      cat >"$rf" <<'BJSON'
[{"id": "B1", "checklist": "B", "area": "error-handling", "kind": "gap", "severity": "high", "tickets": ["DRAFT-b-api"],
  "quotes": [{"source": "DRAFT-b-api", "text": "Export responds with 200"}],
  "problem": "No error case for an export with no invoices.", "proposed_owner": "DRAFT-b-api"}]
BJSON
    fi
  done <<<"$list"
  [ -z "$drafts" ] || _spawn_list "$drafts"
}
_ir_done() { grep -c '|META|initiative-review|done|' "$LOG"; }
export PLANNER_INITIATIVE_REVIEW=shadow
sed -i 's/invoice list toolbar menu bar/invoice list toolbar menu bar item/' "${SPECS}/a-schema.md"
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
read -r sp _ <"${DR}/spawns"
if [ "$(cut -f1,2,3 <<<"$l" | tr '\t\n' ': ')" = "a-schema:scan:ticket-auto-pipeline:dor-semantic-agent _initiative:initiative-review-a:ticket-planner:initiative-review-a-agent _initiative:initiative-review-b:ticket-planner:initiative-review-b-agent " ] &&
  [ "$sp" = "3" ] && grep -qxF -- "- Ticket DRAFT-b-api: ${DR}/b-api/body.md" "${DR}/_initiative/A-prompt.txt"; then
  pass "shadow: round 0's list gains the two review spawns, counted in spawns"
else
  fail "shadow list" "spawns=$sp l=$l"
fi
_spawn_shadow "$l"
planner_draft_readiness_apply "$INIT"
l=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
[ "$(cut -f1,2 <<<"$l" | tr '\t\n' ': ')" = "a-schema:audit " ] && pass "shadow: the review is in round 0's list only" ||
  fail "shadow second list" "$l"
_spawn_shadow "$l"
planner_draft_readiness_apply "$INIT"
rc=0
[ "$(planner_draft_readiness_next "$INIT")" = "done 0" ] && planner_draft_readiness_gate "$INIT" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(_ir_done)" -eq 1 ] &&
  grep -q '|META|initiative-review|done|[0-9a-f]\{12\} A=1 B=1 unverified=0 rows=2 demoted=0 unenumerated=0$' "$LOG" &&
  jq -e 'map(select(.checklist == "B" and .severity == "high")) | length == 1' "${DR}/_initiative/findings.json" >/dev/null &&
  [ "$(cut -d' ' -f3 "${DR}/a-schema/verdict")" = "ready" ] && [ "$(cut -d' ' -f3 "${DR}/b-api/verdict")" = "ready" ] &&
  [ -z "$(find "$DR" -name 'findings.r*.json' -o -name 'revise.r*')" ] && [ ! -e "${DR}/halt" ]; then
  pass "shadow: a high-severity B finding is recorded; verdicts ready, no revise round, gate passes"
else
  fail "shadow apply" "rc=$rc $(grep initiative-review "$LOG") $(find "$DR" -name 'findings.r*.json')"
fi
r=$(planner_draft_readiness_report "$INIT" 2>&1)
cp "${DR}/_initiative/findings.json" "${TMP_ROOT}/ir-findings.json"
if grep -qF '## Initiative review (shadow: advisory, nothing routed to revise)' <<<"$r" &&
  grep -q '^- B1 \[gap, high\] DRAFT-b-api' <<<"$r" && grep -q '^- A1 \[uncovered\]' <<<"$r"; then
  pass "shadow: the pass report lists the review findings as advisory"
else
  fail "shadow pass report" "$r"
fi
_gate
[ "$GATE_RC" -eq 0 ] && [ "$SPAWNS" -eq 0 ] && [ "$(_ir_done)" -eq 1 ] &&
  pass "shadow: a resume on unchanged specs spawns nothing (review done for this spec set)" ||
  fail "shadow resume" "rc=$GATE_RC spawns=$SPAWNS done=$(_ir_done)"
# The two review spawns tip the budget: the existing SPAWN_BUDGET halt.
sed -i 's/invoice list toolbar menu bar item/invoice list toolbar menu bar entry/' "${SPECS}/a-schema.md"
export PLANNER_DRAFT_SPAWN_BUDGET=2
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1
l=$(planner_draft_readiness_next "$INIT" 2>/dev/null)
rc=0
planner_draft_readiness_gate "$INIT" >/dev/null 2>&1 || rc=$?
# The handed-out review cleared the last findings; put them back to see the
# halt branch print them.
cp "${TMP_ROOT}/ir-findings.json" "${DR}/_initiative/findings.json"
r=$(planner_draft_readiness_report "$INIT" 2>&1)
if [ "$l" = "done 0" ] && [ "$rc" -ne 0 ] && grep -q '^SPAWN_BUDGET next spawn list needs 3, 0/2 spent' "${DR}/halt" &&
  grep -q '|META|draft-readiness|warn|SPAWN_BUDGET spawns=0/2 next=3$' "$LOG" &&
  grep -qF '## Initiative review (shadow' <<<"$r" && grep -q '^Draft readiness halted' <<<"$r"; then
  pass "shadow: the review spawns count toward the budget (halt), the halt report carries the review"
else
  fail "shadow budget" "l=$l rc=$rc $(cat "${DR}/halt" 2>/dev/null) $r"
fi
# Flag off again: the halted run's handed-out review settles as NOT_RUN
# (no retry), and the gate runs as before.
unset PLANNER_DRAFT_SPAWN_BUDGET PLANNER_INITIATIVE_REVIEW
_gate
if [ "$GATE_RC" -eq 0 ] && [ "$SPAWNS" -eq 2 ] && [ "$(grep -c '|META|initiative-review|fail|[0-9a-f]\{12\} [AB] NOT_RUN no-result$' "$LOG")" -eq 2 ] &&
  [ "$(_ir_done)" -eq 1 ] && [ ! -e "${DR}/_initiative/pending" ]; then
  pass "flag off after a halt: scan + audit only; the handed-out review is recorded NOT_RUN"
else
  fail "after budget halt" "rc=$GATE_RC spawns=$SPAWNS $(grep initiative-review "$LOG")"
fi

# ── 6. a spec edited after a passed run ──────────────────────────────────
echo "--- 6. spec edit after a passed run: Crosscheck first ---"
_gate
: >"$CROSSCHECK_CALLS"
_gate
if [ "$GATE_RC" -eq 0 ] && [ -s "${DR}/passed-specs" ] && [ ! -e "${DR}/blocked-specs" ] &&
  [ "$(wc -l <"$CROSSCHECK_CALLS")" -eq 0 ]; then
  pass "passed run records the spec hashes; unchanged specs do not re-run Crosscheck"
else
  fail "passed-specs" "rc=$GATE_RC xc=$(wc -l <"$CROSSCHECK_CALLS") $(ls "$DR")"
fi
sed -i 's/The Export button appears/The Export action appears/' "${SPECS}/a-schema.md"
CROSSCHECK_RC=1
rc=0
planner_draft_readiness_begin "$INIT" >/dev/null 2>&1 || rc=$?
CROSSCHECK_RC=0
r=$(planner_draft_readiness_report "$INIT" 2>&1)
if [ "$rc" -eq 3 ] && [ "$(wc -l <"$CROSSCHECK_CALLS")" -eq 1 ] &&
  grep -q '|META|draft-readiness|fail|CROSSCHECK_BLOCKED specs changed since the last draft readiness run and Crosscheck now blocks$' "$LOG" &&
  tail -1 "$LOG" | grep -q '|META|draft-readiness|done|blocked crosscheck$' &&
  grep -q '^Draft readiness halted — specs changed since the last draft readiness run, and Crosscheck now blocks\.$' <<<"$r"; then
  pass "a spec edited after a passed run halts on a blocking Crosscheck (rc 3)"
else
  fail "crosscheck after pass" "rc=$rc xc=$(wc -l <"$CROSSCHECK_CALLS") $(tail -2 "$LOG") $r"
fi
# Crosscheck clean again: the run goes on and judges the edited spec.
: >"$CROSSCHECK_CALLS"
_gate
if [ "$GATE_RC" -eq 0 ] && [ "$(wc -l <"$CROSSCHECK_CALLS")" -eq 1 ] && [ "$SPAWNS" -ge 1 ]; then
  pass "Crosscheck clean again: the gate runs and passes"
else
  fail "after crosscheck" "rc=$GATE_RC xc=$(wc -l <"$CROSSCHECK_CALLS") spawns=$SPAWNS"
fi

_gate_finish 6
