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
_spawn_list "$l1"
planner_draft_readiness_apply "$INIT"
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
[ "$(wc -l <"$CROSSCHECK_CALLS")" -eq 0 ] && pass "no blocked run before: Crosscheck not re-run" ||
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

_gate_finish 6
