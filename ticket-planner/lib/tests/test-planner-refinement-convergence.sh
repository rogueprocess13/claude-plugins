#!/usr/bin/env bash
# test-planner-refinement-convergence.sh — Refinement rounds, the trend line,
# converge, the scoped rescan, the v2 migration call, the audit kill switch
# and Refinement after Completed (planner-refinement-convergence, group 6:
# planner-refinement.sh planner_refinement_apply / _unavailable / _scan /
# _prompt / _converge / _report / _advisory_summary).
#
# Every semantic result is a canned DOR_SEMANTIC_SCAN/AUDIT block rendered
# against the child's current body hash — no agent is spawned.
#
# Run: bash ticket-planner/lib/tests/test-planner-refinement-convergence.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."
FIXTURES_DIR="${LIB_DIR}/../../ticket-auto-pipeline/lib/tests/fixtures/dor"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

# Empty HOME: every cross-plugin dependency resolves to the sibling
# ticket-auto-pipeline/lib under test, as in CI.
export HOME="${TMPDIR}/home"
mkdir -p "$HOME"

unset DOR_SEMANTIC_MAX_ROUNDS DOR_SEMANTIC_DRIFT_DEMOTE DOR_SEMANTIC_ROUND_RESET_SHARE \
  DOR_SEMANTIC_STRUCTURAL_CODES DOR_SEMANTIC_ADVISORY_CODES DOR_SEMANTIC_INERT_SECTIONS \
  DOR_AUDIT_DEMOTABLE_CODES DOR_AUDIT_DEMOTE_MAX \
  PLANNER_REFINEMENT_MAX_ROUNDS PLANNER_REFINEMENT_AUDIT_DEMOTE

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-refinement.sh"
_planner_refinement_source_deps

export REPOS_ROOT="${TMPDIR}/repos"
mkdir -p "$REPOS_ROOT"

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

echo "=== planner-refinement-convergence tests ==="

# ── helpers ────────────────────────────────────────────────────────────────

_pdir() { echo "${REPOS_ROOT}/.ticket-auto/initiatives/${1}/tickets/${2}/planner"; }

# _setup <INIT> <EPIC>
_setup() {
  planner_state_init "$1" "refinement convergence idea" >/dev/null
  planner_state_write "$1" "EpicGen" "create" "done" "EPIC_ID=${2}"
  planner_state_write "$1" "TicketGen" "verify" "done" "ok"
  write_epic_manifest "$2" "" "per-ticket" "" '[]' >/dev/null
}

# _child <INIT> <EPIC> <TID> [<fixture>]
_child() {
  local pdir
  write_ticket_manifest "$3" "$1" "feature" '[]' >/dev/null
  add_epic_manifest_child "$2" "$3" >/dev/null
  pdir=$(_pdir "$1" "$3")
  mkdir -p "$pdir"
  cp "${FIXTURES_DIR}/${4:-22-sourced-contract}.md" "${pdir}/body.md"
}

_hash() { _dor_body_hash "$(cat "$(_pdir "$1" "$2")/body.md")"; }
_hash8() { _hash "$1" "$2" | sed 's/^sha256://' | cut -c1-8; }

# _edit <INIT> <TID> <from> <to> — replace one literal string in body.md.
_edit() {
  local f
  f="$(_pdir "$1" "$2")/body.md"
  FROM="$3" TO="$4" perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/' "$f"
}

# _scan <INIT> <TID> [<CODE>|<quote>|<detail> ...] — canned scan result.
# A gap is marked "finding" when a finding falls in its dimension. Like a
# real spawn, the prompt is built first: it writes the spawn request the
# result is bound to (seam-bash-derives slice 3).
_scan() {
  local init="$1" tid="$2"
  shift 2
  planner_refinement_prompt "$init" "$tid" scan >/dev/null || return 1
  local hash out n=0 spec code quote detail dims=""
  hash=$(_hash "$init" "$tid")
  out="=== DOR_SEMANTIC_SCAN ===
SCHEMA_VERSION: 1
TICKET: ${tid}
BODY_HASH: ${hash}
PARAPHRASE: The ticket makes one change, described consistently."
  for spec in "$@"; do
    n=$((n + 1))
    code="${spec%%|*}"
    quote="${spec#*|}"
    detail="${quote#*|}"
    quote="${quote%%|*}"
    dims="$dims ${DOR_SEMANTIC_CODES[$code]}"
    out="${out}
FINDING_${n}_CODE: ${code}
FINDING_${n}_QUOTE: ${quote}
FINDING_${n}_DETAIL: ${detail}"
  done
  local gap dim verdict
  for gap in REQUIREMENT_COMPLETENESS:requirement_completeness CONTRADICTORY_REQUIREMENTS:acceptance_criteria \
    DEEP_SCOPE_AMBIGUITY:scope EDGE_CASE_SUFFICIENCY:edge_cases; do
    dim="${gap#*:}"
    verdict="clear"
    case " $dims " in *" $dim "*) verdict="finding" ;; esac
    out="${out}
GAP_${gap%%:*}: ${verdict}
GAP_${gap%%:*}_REASON: canned"
  done
  printf '%s\n=== END DOR_SEMANTIC_SCAN ===\n' "$out" >"$(_pdir "$init" "$tid")/semantic-scan-result.txt"
}

# _audit <INIT> <TID> [<extra lines>] — canned audit result.
_audit() {
  local hash
  planner_refinement_prompt "$1" "$2" audit >/dev/null || return 1
  hash=$(_hash "$1" "$2")
  {
    printf '=== DOR_SEMANTIC_AUDIT ===\nSCHEMA_VERSION: 1\nTICKET: %s\nBODY_HASH: %s\n' "$2" "$hash"
    [ -n "${3:-}" ] && printf '%s\n' "$3"
    printf 'SCORE_PLAUSIBLE: yes\nSCORE_REASON: matches\n=== END DOR_SEMANTIC_AUDIT ===\n'
  } >"$(_pdir "$1" "$2")/semantic-audit-result.txt"
}

_ready() { get_ticket_manifest_field "$1" ready 2>/dev/null; }
_status() { _ready "$1" | jq -r '.status // "none"'; }
_round() { _ready "$1" | jq -r '.lineage.round // "none"'; }
_blocking() { _ready "$1" | jq '[(.semantic.findings // [])[] | select(.severity == "blocking")] | length'; }
_dem() { _ready "$1" | jq -r --arg c "$2" '[(.semantic.findings // [])[] | select(.code == $c)][0].demoted // "none"'; }
_has_missing() { _ready "$1" | jq -e --arg c "$2" '(.missing // []) | index($c) != null' >/dev/null 2>&1; }
_trend() { grep -F '|META|refinement-round|done|' "$(planner_state_log "$1")" 2>/dev/null | grep -F "|${2} " || true; }
_trend_count() { _trend "$1" "$2" | grep -c . || true; }

# Quotes, each verbatim from dor fixture 22 and each in its own unit.
Q_AC1='Uploading a valid 1,000-row file imports all 1,000 rows'
Q_PROP='rejects the file with a per-row error list when any row is invalid'
Q_BG='the errors only surface at month-end reconciliation'
Q_SCOPE_AMB='The upload page validates every row before import'

# ── 1. Rounds over four canned verdicts ────────────────────────────────────

echo "--- rounds: blocking count drops, round 3 passes, structural halts at 4 ---"

R_INIT="INIT-1700000100-0001"
R_EPIC="PRO-200"
_setup "$R_INIT" "$R_EPIC"
_child "$R_INIT" "$R_EPIC" "PRO-201"

# Round 1: three blocking findings.
planner_refinement_scan "$R_INIT" >/dev/null
_scan "$R_INIT" "PRO-201" "MISSING_CORE_AC|${Q_AC1}|no criterion for a partial import" \
  "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered" \
  "UNSTATED_DEPENDENCY|${Q_BG}|the reconciliation job is not named"
_audit "$R_INIT" "PRO-201"
planner_refinement_apply "$R_INIT" "PRO-201" >/dev/null 2>&1
b1=$(_blocking "PRO-201")
r1_hash8=$(_hash8 "$R_INIT" "PRO-201")
if [ "$(_round "PRO-201")" = "1" ] && [ "$b1" = "3" ] && [ "$(_status "PRO-201")" = "not-ready" ]; then
  pass "round 1: three blocking findings, not ready"
else
  fail "round 1: three blocking findings, not ready" "round=$(_round "PRO-201") blocking=$b1"
fi
if _trend "$R_INIT" "PRO-201" | grep -qF "PRO-201 round=1 new=3 carried=0 drift=0 resolved=0 unverified=0 reset=0 [${r1_hash8}]"; then
  pass "round 1: trend line written"
else
  fail "round 1: trend line written" "got: $(_trend "$R_INIT" "PRO-201")"
fi

# Same body, same results: no second trend line (retry / resume).
planner_refinement_apply "$R_INIT" "PRO-201" >/dev/null 2>&1
if [ "$(_trend_count "$R_INIT" "PRO-201")" = "1" ]; then
  pass "trend line is deduped per ticket and hash8"
else
  fail "trend line is deduped per ticket and hash8" "count=$(_trend_count "$R_INIT" "PRO-201")"
fi

# Round 2: Summary edited, MISSING_CORE_AC fixed, two carried.
_edit "$R_INIT" "PRO-201" "Validate bulk client uploads before import." "Validate bulk client uploads before any import."
planner_refinement_scan "$R_INIT" >/dev/null
scan_prompt2=$(planner_refinement_prompt "$R_INIT" "PRO-201" scan)
if grep -qF "**Changed sections**" <<<"$scan_prompt2" && grep -qF "Summary" <<<"$scan_prompt2"; then
  pass "scan prompt after an edit names the changed sections (--changed-sections)"
else
  fail "scan prompt after an edit names the changed sections (--changed-sections)" "no Changed sections block"
fi
_scan "$R_INIT" "PRO-201" "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered" \
  "UNSTATED_DEPENDENCY|${Q_BG}|the reconciliation job is not named"
_audit "$R_INIT" "PRO-201"
planner_refinement_apply "$R_INIT" "PRO-201" >/dev/null 2>&1
b2=$(_blocking "PRO-201")
if [ "$(_round "PRO-201")" = "2" ] && [ "$b2" -lt "$b1" ]; then
  pass "round 2: the blocking count drops ($b1 → $b2)"
else
  fail "round 2: the blocking count drops" "round=$(_round "PRO-201") blocking=$b2"
fi
if _trend "$R_INIT" "PRO-201" | grep -qF "PRO-201 round=2 new=0 carried=2 drift=0 resolved=1 unverified=0 reset=0"; then
  pass "round 2: trend line counts carried and resolved"
else
  fail "round 2: trend line counts carried and resolved" "got: $(_trend "$R_INIT" "PRO-201")"
fi

report2=$(planner_refinement_report "$R_INIT")
if grep -q "^Round: 2" <<<"$report2" && grep -qF "Blocking (carried since round 1) EDGE_CASE_GAP" <<<"$report2"; then
  pass "report: shows the round and carried blocking findings"
else
  fail "report: shows the round and carried blocking findings" "got: $report2"
fi

# Round 3: only the non-structural EDGE_CASE_GAP is left → demoted, ready.
_edit "$R_INIT" "PRO-201" "before any import." "before any import starts."
planner_refinement_scan "$R_INIT" >/dev/null
_scan "$R_INIT" "PRO-201" "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered"
_audit "$R_INIT" "PRO-201"
planner_refinement_apply "$R_INIT" "PRO-201" >/dev/null 2>&1
if [ "$(_round "PRO-201")" = "3" ] && [ "$(_dem "PRO-201" EDGE_CASE_GAP)" = "round-limit" ] &&
  [ "$(_status "PRO-201")" = "ready" ]; then
  pass "round 3: a non-structural leftover is demoted (round-limit) and the ticket is ready"
else
  fail "round 3: a non-structural leftover is demoted (round-limit) and the ticket is ready" \
    "round=$(_round "PRO-201") demoted=$(_dem "PRO-201" EDGE_CASE_GAP) status=$(_status "PRO-201")"
fi
if planner_refinement_gate "$R_INIT" >/dev/null 2>&1; then
  pass "round 3: the gate passes"
else
  fail "round 3: the gate passes" "gate returned nonzero"
fi
summary3=$(planner_refinement_advisory_summary "$R_INIT")
if grep -qF "Advisory (does not block) PRO-201 EDGE_CASE_GAP (demoted: round-limit)" <<<"$summary3"; then
  pass "advisory summary names the demoted finding with round-limit"
else
  fail "advisory summary names the demoted finding with round-limit" "got: $summary3"
fi

# Round 4: the dependency gap comes back on unchanged text — structural, so
# it still blocks (and is labelled drift).
_edit "$R_INIT" "PRO-201" "before any import starts." "before any import starts at all."
planner_refinement_scan "$R_INIT" >/dev/null
_scan "$R_INIT" "PRO-201" "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered" \
  "UNSTATED_DEPENDENCY|${Q_BG}|the reconciliation job is not named"
_audit "$R_INIT" "PRO-201"
planner_refinement_apply "$R_INIT" "PRO-201" >/dev/null 2>&1
if [ "$(_round "PRO-201")" = "4" ] && _has_missing "PRO-201" "SEMANTIC_DEPENDENCIES" &&
  [ "$(_status "PRO-201")" = "not-ready" ]; then
  pass "round 4: UNSTATED_DEPENDENCY still halts after the limit"
else
  fail "round 4: UNSTATED_DEPENDENCY still halts after the limit" "round=$(_round "PRO-201") ready=$(_ready "PRO-201")"
fi
report4=$(planner_refinement_report "$R_INIT")
if grep -qF "Structural drift (blocks) UNSTATED_DEPENDENCY" <<<"$report4" &&
  grep -q "^Demoted (does not block):" <<<"$report4" &&
  grep -qF "  - EDGE_CASE_GAP (round-limit)" <<<"$report4"; then
  pass "report: structural drift and the Demoted (does not block) list"
else
  fail "report: structural drift and the Demoted (does not block) list" "got: $report4"
fi

# 6.2: an unavailable result keeps the lineage.
planner_refinement_unavailable "$R_INIT" "PRO-201" >/dev/null 2>&1
if _has_missing "PRO-201" "SEMANTIC_UNAVAILABLE" && [ "$(_round "PRO-201")" = "4" ]; then
  pass "planner_refinement_unavailable: SEMANTIC_UNAVAILABLE recorded and ready.lineage survives"
else
  fail "planner_refinement_unavailable: SEMANTIC_UNAVAILABLE recorded and ready.lineage survives" "ready=$(_ready "PRO-201")"
fi

# ── 2. Reset after a rewrite, unverified count ─────────────────────────────

echo "--- reset after a rewrite ---"

_child "$R_INIT" "$R_EPIC" "PRO-202"
planner_refinement_scan "$R_INIT" >/dev/null
_scan "$R_INIT" "PRO-202" "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered" \
  "SCOPE_AMBIGUOUS|this sentence is not in the body|unclear"
_audit "$R_INIT" "PRO-202"
planner_refinement_apply "$R_INIT" "PRO-202" >/dev/null 2>&1
if _trend "$R_INIT" "PRO-202" | grep -qF "PRO-202 round=1 new=1 carried=0 drift=0 resolved=0 unverified=1 reset=0"; then
  pass "trend line counts an unverified finding"
else
  fail "trend line counts an unverified finding" "got: $(_trend "$R_INIT" "PRO-202")"
fi
_edit "$R_INIT" "PRO-202" "Validate bulk client uploads before import." "Validate bulk uploads."
planner_refinement_scan "$R_INIT" >/dev/null
_scan "$R_INIT" "PRO-202" "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered"
_audit "$R_INIT" "PRO-202"
planner_refinement_apply "$R_INIT" "PRO-202" >/dev/null 2>&1
# Rewrite five of the nine non-inert sections.
_edit "$R_INIT" "PRO-202" "Validate bulk uploads." "Reject malformed client uploads early."
_edit "$R_INIT" "PRO-202" "Operators upload client files that silently import malformed rows" "Support staff upload client spreadsheets that quietly import broken rows"
_edit "$R_INIT" "PRO-202" "The upload page validates every row before import" "The upload screen checks each row before anything is stored"
_edit "$R_INIT" "PRO-202" '`ops-lead@example.com`' '`ops-admin@example.com`'
_edit "$R_INIT" "PRO-202" "- A 1,000-row valid upload file. Source" "- A valid upload file of 1,000 rows. Source"
planner_refinement_scan "$R_INIT" >/dev/null
_scan "$R_INIT" "PRO-202" "EDGE_CASE_GAP|rejects the file with a per-row error list|an empty file is not covered"
_audit "$R_INIT" "PRO-202"
planner_refinement_apply "$R_INIT" "PRO-202" >/dev/null 2>&1
if [ "$(_round "PRO-202")" = "1" ] && _trend "$R_INIT" "PRO-202" | tail -1 | grep -qF "round=1 " &&
  _trend "$R_INIT" "PRO-202" | tail -1 | grep -qF "reset=1"; then
  pass "a wholesale rewrite resets the round (reset=1)"
else
  fail "a wholesale rewrite resets the round (reset=1)" "round=$(_round "PRO-202") trend: $(_trend "$R_INIT" "PRO-202")"
fi

# ── 3. Policy override warn line ───────────────────────────────────────────

echo "--- policy override ---"

log_r=$(planner_state_log "$R_INIT")
if ! grep -qF '|META|refinement|warn|policy override' "$log_r"; then
  pass "default policy: no policy override line"
else
  fail "default policy: no policy override line" "found one"
fi
_child "$R_INIT" "$R_EPIC" "PRO-203"
planner_refinement_scan "$R_INIT" >/dev/null
_scan "$R_INIT" "PRO-203"
_audit "$R_INIT" "PRO-203"
DOR_SEMANTIC_STRUCTURAL_CODES="NEEDS_HUMAN_DECISION" planner_refinement_apply "$R_INIT" "PRO-203" >/dev/null 2>&1
if grep -F '|META|refinement|warn|policy override' "$log_r" | grep -qF "PRO-203"; then
  pass "an overridden structural list writes a policy override warn line"
else
  fail "an overridden structural list writes a policy override warn line" "line missing"
fi

# ── 4. v2 verdicts are migrated by the scan, not rescanned ─────────────────

echo "--- v2 migration ---"

_child "$R_INIT" "$R_EPIC" "PRO-204"
planner_refinement_scan "$R_INIT" >/dev/null
_scan "$R_INIT" "PRO-204"
_audit "$R_INIT" "PRO-204"
DOR_SEMANTIC_EVALUATOR="dor-semantic-v2" planner_refinement_apply "$R_INIT" "PRO-204" >/dev/null 2>&1
needs_mig=$(planner_refinement_scan "$R_INIT")
if ! grep -qx "PRO-204" <<<"$needs_mig" &&
  _ready "PRO-204" | jq -e '.semantic.evaluator == "dor-semantic-v4" and .semantic.migrated_from == "dor-semantic-v2"' >/dev/null; then
  pass "planner_refinement_scan migrates an unchanged v2 verdict instead of listing it"
else
  fail "planner_refinement_scan migrates an unchanged v2 verdict instead of listing it" "needs=$needs_mig sem=$(_ready "PRO-204" | jq -c '.semantic | {evaluator, migrated_from}')"
fi

# ── 5. Audit demotion kill switch ──────────────────────────────────────────

echo "--- audit demotion kill switch ---"

A_INIT="INIT-1700000100-0002"
A_EPIC="PRO-250"
_setup "$A_INIT" "$A_EPIC"
_child "$A_INIT" "$A_EPIC" "PRO-251" "29-vplan-row-gap-dispute"
_child "$A_INIT" "$A_EPIC" "PRO-252" "29-vplan-row-gap-dispute"
planner_refinement_scan "$A_INIT" >/dev/null
AUDIT_29=$(sed -n '/^AUDIT_1_/p' "${FIXTURES_DIR}/semantic/29-audit.txt")
for _t in PRO-251 PRO-252; do
  _scan "$A_INIT" "$_t"
  _audit "$A_INIT" "$_t" "$AUDIT_29"
done
planner_refinement_apply "$A_INIT" "PRO-251" >/dev/null 2>&1
log_a=$(planner_state_log "$A_INIT")
if ! grep -qF '|META|refinement-dispute|' "$log_a" && ! _ready "PRO-251" | jq -e '.demoted' >/dev/null 2>&1 &&
  _has_missing "PRO-251" "VPLAN_ROW_GAP"; then
  pass "audit demotion is off by default (no dispute line, code still blocks)"
else
  fail "audit demotion is off by default (no dispute line, code still blocks)" "ready=$(_ready "PRO-251")"
fi
PLANNER_REFINEMENT_AUDIT_DEMOTE=true planner_refinement_apply "$A_INIT" "PRO-252" >/dev/null 2>&1
if grep -F '|META|refinement-dispute|' "$log_a" | grep -qF "PRO-252 VPLAN_ROW_GAP" &&
  _ready "PRO-252" | jq -e '.demoted.VPLAN_ROW_GAP' >/dev/null 2>&1 && [ "$(_status "PRO-252")" = "ready" ]; then
  pass "PLANNER_REFINEMENT_AUDIT_DEMOTE=true demotes and logs refinement-dispute"
else
  fail "PLANNER_REFINEMENT_AUDIT_DEMOTE=true demotes and logs refinement-dispute" "ready=$(_ready "PRO-252") log=$(grep refinement-dispute "$log_a")"
fi
summary_a=$(planner_refinement_advisory_summary "$A_INIT")
if grep -qF "Advisory (does not block) PRO-252 VPLAN_ROW_GAP (demoted: audit dispute)" <<<"$summary_a"; then
  pass "advisory summary names an audit demotion"
else
  fail "advisory summary names an audit demotion" "got: $summary_a"
fi
report_a=$(planner_refinement_report "$A_INIT")
if grep -q "^## PRO-251" <<<"$report_a" && grep -qF "dor-check.sh --waive PRO-251 VPLAN_ROW_GAP" <<<"$report_a"; then
  pass "report: a non-demoted dispute still offers the waive"
else
  fail "report: a non-demoted dispute still offers the waive" "got: $report_a"
fi

# ── 6. Converge ────────────────────────────────────────────────────────────

echo "--- converge ---"

C_INIT="INIT-1700000100-0003"
C_EPIC="PRO-300"
_setup "$C_INIT" "$C_EPIC"
for _t in PRO-301 PRO-302 PRO-303 PRO-304; do _child "$C_INIT" "$C_EPIC" "$_t"; done
planner_refinement_scan "$C_INIT" >/dev/null
_scan "$C_INIT" "PRO-301" "SCOPE_AMBIGUOUS|${Q_SCOPE_AMB}|which rows count as invalid"
_scan "$C_INIT" "PRO-302" "NEEDS_HUMAN_DECISION|${Q_BG}|who owns reconciliation" \
  "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered"
_scan "$C_INIT" "PRO-303" "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered"
_scan "$C_INIT" "PRO-304" "EDGE_CASE_GAP|${Q_PROP}|an empty file is not covered"
for _t in PRO-301 PRO-302 PRO-303 PRO-304; do
  _audit "$C_INIT" "$_t"
  planner_refinement_apply "$C_INIT" "$_t" >/dev/null 2>&1
done
# PRO-303's body is edited after its verdict → stale.
_edit "$C_INIT" "PRO-303" "Validate bulk client uploads before import." "Validate client uploads."
planner_refinement_scan "$C_INIT" >/dev/null
sem303_before=$(_ready "PRO-303" | jq -c '.semantic')
p304_before=$(_ready "PRO-304" | jq -c '.semantic')

SPAWN_MARK="${TMPDIR}/spawned"
_saved_prompt=$(declare -f dor_semantic_prompt)
eval 'dor_semantic_prompt() { echo spawn >>"'"$SPAWN_MARK"'"; }'
conv_out=$(planner_refinement_converge "$C_INIT" "PRO-301,PRO-302,PRO-303" "alice" 2>&1)
conv_rc=$?
eval "$_saved_prompt"
log_c=$(planner_state_log "$C_INIT")

if [ "$conv_rc" = "0" ] && [ ! -e "$SPAWN_MARK" ]; then
  pass "converge returns 0 and builds no agent prompt"
else
  fail "converge returns 0 and builds no agent prompt" "rc=$conv_rc spawned=$([ -e "$SPAWN_MARK" ] && echo yes)"
fi
if [ "$(_dem "PRO-301" SCOPE_AMBIGUOUS)" = "converge" ] && [ "$(_status "PRO-301")" = "ready" ] &&
  _ready "PRO-301" | jq -e '.semantic.findings[0].converged_by == "alice"' >/dev/null &&
  grep -qF '|META|refinement-converge|done|PRO-301 demoted=1 by=alice' "$log_c"; then
  pass "converge releases a ticket held only by a non-structural finding"
else
  fail "converge releases a ticket held only by a non-structural finding" "ready=$(_ready "PRO-301")"
fi
if [ "$(_dem "PRO-302" EDGE_CASE_GAP)" = "converge" ] && [ "$(_dem "PRO-302" NEEDS_HUMAN_DECISION)" = "none" ] &&
  _has_missing "PRO-302" "SEMANTIC_REQUIREMENT_COMPLETENESS" && [ "$(_status "PRO-302")" = "not-ready" ] &&
  grep -qF '|META|refinement-converge|done|PRO-302 demoted=1 by=alice' "$log_c"; then
  pass "a structural code survives converge"
else
  fail "a structural code survives converge" "ready=$(_ready "PRO-302")"
fi
if [ "$(_ready "PRO-303" | jq -c '.semantic')" = "$sem303_before" ] && grep -q "PRO-303.*scan" <<<"$conv_out" &&
  ! grep -qF '|META|refinement-converge|done|PRO-303' "$log_c"; then
  pass "a stale ticket is refused, unchanged, and named as needing a scan"
else
  fail "a stale ticket is refused, unchanged, and named as needing a scan" "out=$conv_out"
fi
if [ "$(_ready "PRO-304" | jq -c '.semantic')" = "$p304_before" ]; then
  pass "converge touches only the named tickets"
else
  fail "converge touches only the named tickets" "PRO-304 changed"
fi
needs_after=$(planner_refinement_scan "$C_INIT")
if ! grep -qx "PRO-301" <<<"$needs_after" && [ "$(_status "PRO-301")" = "ready" ]; then
  pass "a later deterministic scan keeps the converged verdict"
else
  fail "a later deterministic scan keeps the converged verdict" "needs=$needs_after status=$(_status "PRO-301")"
fi
conv_report=$(planner_refinement_report "$C_INIT")
if grep -q "^## PRO-302" <<<"$conv_report" && grep -qF "  - EDGE_CASE_GAP (converge, by alice)" <<<"$conv_report"; then
  pass "report: a converged finding is listed under Demoted with its operator"
else
  fail "report: a converged finding is listed under Demoted with its operator" "got: $conv_report"
fi

# Argument validation (SKILL.md step 2a calls it).
if ! planner_refinement_converge_args_validate "true" "" "alice" >/dev/null 2>&1; then
  pass "--converge without --only is rejected"
else
  fail "--converge without --only is rejected" "accepted"
fi
if ! planner_refinement_converge_args_validate "" "PRO-1" "" >/dev/null 2>&1; then
  pass "--only without --converge is rejected"
else
  fail "--only without --converge is rejected" "accepted"
fi
if ! planner_refinement_converge_args_validate "true" "PRO-1,not a tid" "alice" >/dev/null 2>&1; then
  pass "--only with a malformed ticket id is rejected"
else
  fail "--only with a malformed ticket id is rejected" "accepted"
fi
if planner_refinement_converge_args_validate "true" "PRO-1,PRO-22" "alice" >/dev/null 2>&1 &&
  planner_refinement_converge_args_validate "" "" "" >/dev/null 2>&1; then
  pass "well-formed --converge --only, and no flags at all, are accepted"
else
  fail "well-formed --converge --only, and no flags at all, are accepted" "rejected"
fi

# One-shot config key, consumed and cleared.
if planner_config_set "$C_INIT" "converge" "PRO-304 bob" 2>/dev/null; then
  pass "converge is a known config key"
else
  fail "converge is a known config key" "planner_config_set refused it"
fi
planner_refinement_converge_consume "$C_INIT" >/dev/null 2>&1
if [ "$(_dem "PRO-304" EDGE_CASE_GAP)" = "converge" ] && [ -z "$(planner_config_get "$C_INIT" converge)" ] &&
  grep -qF '|META|refinement-converge|done|PRO-304 demoted=1 by=bob' "$log_c"; then
  pass "converge_consume runs the persisted converge and clears the key"
else
  fail "converge_consume runs the persisted converge and clears the key" "config=$(planner_config_get "$C_INIT" converge)"
fi
n_before=$(grep -c . "$log_c")
planner_refinement_converge_consume "$C_INIT" >/dev/null 2>&1
if [ "$(grep -c . "$log_c")" = "$n_before" ]; then
  pass "converge_consume with no key set writes nothing"
else
  fail "converge_consume with no key set writes nothing" "log grew"
fi

# ── 7. After Completed ─────────────────────────────────────────────────────

echo "--- after Completed ---"

D_INIT="INIT-1700000100-0004"
D_EPIC="PRO-400"
_setup "$D_INIT" "$D_EPIC"
_child "$D_INIT" "$D_EPIC" "PRO-401"
_child "$D_INIT" "$D_EPIC" "PRO-402"
planner_refinement_scan "$D_INIT" >/dev/null
_scan "$D_INIT" "PRO-401" "SCOPE_AMBIGUOUS|${Q_SCOPE_AMB}|which rows count as invalid"
_scan "$D_INIT" "PRO-402"
for _t in PRO-401 PRO-402; do
  _audit "$D_INIT" "$_t"
  planner_refinement_apply "$D_INIT" "$_t" >/dev/null 2>&1
done
# Operator waived it to finish the run; Completed done.
planner_state_write "$D_INIT" "Refinement" "gate" "done" "forced for the fixture"
planner_state_write "$D_INIT" "Completed" "summary" "done" "fixture"
log_d=$(planner_state_log "$D_INIT")

if [ -z "$(planner_position_derive "$D_INIT")" ] && ! planner_refinement_after_completed_pending "$D_INIT"; then
  pass "a Completed initiative with no refresh/converge has nothing pending"
else
  fail "a Completed initiative with no refresh/converge has nothing pending" "pending"
fi
planner_config_set "$D_INIT" "converge" "PRO-401 carol"
if planner_refinement_after_completed_pending "$D_INIT"; then
  pass "a Completed initiative with converge set is pending"
else
  fail "a Completed initiative with converge set is pending" "not pending"
fi
planner_config_set "$D_INIT" "converge" "none"
planner_config_set "$D_INIT" "refresh-bodies" "true"
if planner_refinement_after_completed_pending "$D_INIT"; then
  pass "a Completed initiative with refresh-bodies set is pending"
else
  fail "a Completed initiative with refresh-bodies set is pending" "not pending"
fi
planner_config_set "$D_INIT" "refresh-bodies" "none"
if ! planner_refinement_after_completed_pending "$R_INIT"; then
  pass "an initiative that is not Completed is never pending"
else
  fail "an initiative that is not Completed is never pending" "pending"
fi

planner_config_set "$D_INIT" "converge" "PRO-401 carol"
phase_lines_before=$(grep -vc '|META|' "$log_d")
planner_refinement_converge_consume "$D_INIT" >/dev/null 2>&1
planner_refinement_after_completed_finish "$D_INIT" >/dev/null 2>&1
if [ "$(_status "PRO-401")" = "ready" ] && [ "$(_dem "PRO-401" SCOPE_AMBIGUOUS)" = "converge" ]; then
  pass "converge works after Completed"
else
  fail "converge works after Completed" "ready=$(_ready "PRO-401")"
fi
if [ "$(grep -vc '|META|' "$log_d")" = "$phase_lines_before" ] && [ -z "$(planner_position_derive "$D_INIT")" ] &&
  grep -qF '|META|refinement-after-completed|done|' "$log_d"; then
  pass "after Completed: only META lines written, position still finished"
else
  fail "after Completed: only META lines written, position still finished" "position=$(planner_position_derive "$D_INIT")"
fi

# Scan restricted to named children (the affected set after Completed).
_edit "$D_INIT" "PRO-402" "Validate bulk client uploads before import." "Validate client uploads."
_edit "$D_INIT" "PRO-401" "Validate bulk client uploads before import." "Validate client uploads."
only_needs=$(planner_refinement_scan "$D_INIT" --only "PRO-402")
if [ "$only_needs" = "PRO-402" ] && ! _has_missing "PRO-401" "SEMANTIC_STALE"; then
  pass "planner_refinement_scan --only touches only the named children"
else
  fail "planner_refinement_scan --only touches only the named children" "needs=$only_needs"
fi

# ── 7b. Blocker context (planner-draft-blocker-context slice 5) ─────────────
# PRO-501 is blocked by PRO-502 (body), PRO-504 (a child with no body) and
# EXT-9 (not a child: external); PRO-502 is blocked by PRO-503 and, back, by
# PRO-501 (a cycle). Flag on, PRO-501's scan lists PRO-502 and PRO-504 direct,
# then PRO-503 via PRO-502, never EXT-9 or itself.

echo "--- blocker context ---"

B_INIT="INIT-1700000100-0007"
B_EPIC="PRO-500"
_setup "$B_INIT" "$B_EPIC"
_child "$B_INIT" "$B_EPIC" "PRO-501"
_child "$B_INIT" "$B_EPIC" "PRO-502"
_child "$B_INIT" "$B_EPIC" "PRO-503"
_child "$B_INIT" "$B_EPIC" "PRO-505"
_child "$B_INIT" "$B_EPIC" "PRO-507"
# PRO-501's body carries the Scope pointer the draft revise wrote (D5);
# PRO-507 is the same ticket without it.
B_PTR='- Source: the reconciliation job reads the imported rows — stated in PRO-502 (Reconcile imported rows)'
PTR="$B_PTR" perl -0pi -e 's/\n## Test User/\n$ENV{PTR}\n\n## Test User/' "$(_pdir "$B_INIT" "PRO-501")/body.md"
write_ticket_manifest "PRO-504" "$B_INIT" "feature" '[]' >/dev/null
add_epic_manifest_child "$B_EPIC" "PRO-504" >/dev/null
write_ticket_manifest "PRO-501" "$B_INIT" "feature" '["PRO-502","PRO-504","EXT-9"]' >/dev/null
write_ticket_manifest "PRO-502" "$B_INIT" "feature" '["PRO-503","PRO-501"]' >/dev/null
write_ticket_manifest "PRO-507" "$B_INIT" "feature" '["PRO-502"]' >/dev/null
B_SRC='The nightly `reconciliation_job` reads every imported row and flags each mismatch for review.'
printf '\n%s\n' "$B_SRC" >>"$(_pdir "$B_INIT" "PRO-502")/body.md"
B_TICKETS="${REPOS_ROOT}/.ticket-auto/initiatives/${B_INIT}/tickets"
B_DIR=$(_pdir "$B_INIT" "PRO-501")
B_REQ="${B_DIR}/semantic-scan-result.request.json"
B_SIG="${B_DIR}/semantic-blockers.sig"

# _bscan <TID> <spec...> then a SOURCE for finding 1: <id>|<quote> in $B_SOURCE.
_bscan() {
  local tid="$1" f
  shift
  _scan "$B_INIT" "$tid" "$@" || return 1
  [ -n "${B_SOURCE:-}" ] || return 0
  f="$(_pdir "$B_INIT" "$tid")/semantic-scan-result.txt"
  SID="${B_SOURCE%%|*}" SQ="${B_SOURCE#*|}" perl -0pi -e \
    's/^(FINDING_1_DETAIL: .*)$/$1\nFINDING_1_SOURCE: $ENV{SID}\nFINDING_1_SOURCE_QUOTE: $ENV{SQ}/m' "$f"
}
B_DETAIL='the `reconciliation_job` that reads the imported rows is never named'

# Flag off: the prompt and request carry no blocker list (goldens: test-planner-refinement.sh).
planner_refinement_scan "$B_INIT" >/dev/null
bp_off=$(planner_refinement_prompt "$B_INIT" "PRO-501" scan)
if ! grep -qF "Blocker bodies" <<<"$bp_off" && ! jq -e 'has("blockers")' "$B_REQ" >/dev/null 2>&1 &&
  [ ! -e "${B_DIR}/semantic-blockers.txt" ]; then
  pass "flag off: no blocker list in the prompt or request, no blockers file"
else
  fail "flag off: no blocker list in the prompt or request, no blockers file" "$(cat "$B_REQ")"
fi

export DOR_SEMANTIC_BLOCKER_CONTEXT=true
bp_on=$(planner_refinement_prompt "$B_INIT" "PRO-501" scan)
bl_direct=$(grep -nF -- "- PRO-502 (direct): ${B_TICKETS}/PRO-502/planner/body.md" <<<"$bp_on" | cut -d: -f1)
bl_via=$(grep -nF -- "- PRO-503 (via PRO-502): ${B_TICKETS}/PRO-503/planner/body.md" <<<"$bp_on" | cut -d: -f1)
if [ -n "$bl_direct" ] && [ -n "$bl_via" ] && [ "$bl_direct" -lt "$bl_via" ]; then
  pass "flag on: the scan prompt lists PRO-502 (direct) before PRO-503 (via PRO-502)"
else
  fail "flag on: the scan prompt lists the direct blocker before the two-hop one" "$(grep -F -- '- PRO-50' <<<"$bp_on")"
fi
if grep -qF -- "- PRO-504 (direct): (missing)" <<<"$bp_on" && ! grep -qF -- "- EXT-9" <<<"$bp_on" &&
  ! grep -qF -- "- PRO-501 (" <<<"$bp_on"; then
  pass "flag on: a child with no body is (missing); an external ref and the ticket itself are not listed"
else
  fail "flag on: missing / external / self" "$(grep -F -- '- ' <<<"$bp_on" | grep -F PRO-50)"
fi
if [ "$(jq -c '[.blockers[] | {id, rel, h: (.body_hash | startswith("sha256:"))}]' "$B_REQ" 2>/dev/null)" = \
  '[{"id":"PRO-502","rel":"PRO-502/planner/body.md","h":true},{"id":"PRO-504","rel":"","h":false},{"id":"PRO-503","rel":"PRO-503/planner/body.md","h":true}]' ] &&
  [ "$(jq -r '.blockers[0].body_hash' "$B_REQ")" = "$(_hash "$B_INIT" "PRO-502")" ]; then
  pass "flag on: the request records both blockers with their body hashes (relative paths)"
else
  fail "flag on: the request records both blockers with hashes" "$(jq -c '.blockers' "$B_REQ" 2>&1)"
fi

# Sourced UNSTATED_DEPENDENCY on PRO-501: verified, exempt; PRO-505 has the
# same finding with no source and no blockers.
B_SOURCE="PRO-502|${B_SRC}" _bscan "PRO-501" "UNSTATED_DEPENDENCY|${Q_BG}|${B_DETAIL}"
_audit "$B_INIT" "PRO-501"
planner_refinement_apply "$B_INIT" "PRO-501" >/dev/null 2>&1
B_SOURCE="" _bscan "PRO-505" "UNSTATED_DEPENDENCY|${Q_BG}|${B_DETAIL}"
_audit "$B_INIT" "PRO-505"
planner_refinement_apply "$B_INIT" "PRO-505" >/dev/null 2>&1
if _ready "PRO-501" | jq -e '.semantic.findings[0] | .structural_exempt == true and .source.verified == true and .severity == "blocking"' >/dev/null &&
  [ "$(_status "PRO-501")" = "not-ready" ]; then
  pass "a sourced UNSTATED_DEPENDENCY is verified, exempt, and still blocks in its round"
else
  fail "a sourced UNSTATED_DEPENDENCY is verified and exempt" "$(_ready "PRO-501" | jq -c '.semantic.findings')"
fi
if _ready "PRO-501" | jq -e '.semantic.findings[0].pointer_present == true' >/dev/null; then
  pass "6.2 Refinement: the body's Scope pointer is seen (pointer_present)"
else
  fail "6.2 Refinement pointer present" "$(_ready "PRO-501" | jq -c '.semantic.findings')"
fi
# No pointer in the created body: Refinement has no revise agent, so the
# finding is structural again (no exemption) and blocks.
B_SOURCE="PRO-502|${B_SRC}" _bscan "PRO-507" "UNSTATED_DEPENDENCY|${Q_BG}|${B_DETAIL}"
_audit "$B_INIT" "PRO-507"
planner_refinement_apply "$B_INIT" "PRO-507" >/dev/null 2>&1
if _ready "PRO-507" | jq -e '.semantic.findings[0] | .source.verified == true and .pointer_present == false and (has("structural_exempt") | not)' >/dev/null &&
  [ "$(_status "PRO-507")" = "not-ready" ]; then
  pass "6.2 Refinement: a verified source with no pointer in the body is structural and blocks"
else
  fail "6.2 Refinement no pointer" "$(_ready "PRO-507" | jq -c '.semantic.findings')"
fi
planner_refinement_converge "$B_INIT" "PRO-507" "carol" >/dev/null 2>&1
if [ "$(_dem "PRO-507" UNSTATED_DEPENDENCY)" = "none" ] && [ "$(_status "PRO-507")" = "not-ready" ]; then
  pass "6.2 Refinement: converge does not demote it without a pointer"
else
  fail "6.2 Refinement no-pointer converge" "$(_ready "PRO-507" | jq -c '.semantic.findings')"
fi
if [ "$(cat "$B_SIG" 2>/dev/null)" = "$(jq -r '.blockers[] | "\(.id)\t\(.body_hash)"' "$B_REQ" | LC_ALL=C sort)" ]; then
  pass "apply records the blocker sig the scan saw"
else
  fail "apply records the blocker sig the scan saw" "sig=$(cat "$B_SIG" 2>&1)"
fi

# The halt hint: an exempt finding is converge-demotable; an unsourced one is not.
b_report=$(planner_refinement_report "$B_INIT")
b_501=$(sed -n '/^## PRO-501/,/^## /p' <<<"$b_report")
b_505=$(sed -n '/^## PRO-505/,/^## /p' <<<"$b_report")
if grep -qF "Converge (no rescan): /ticket-planner resume ${B_INIT} --converge --only PRO-501" <<<"$b_501" &&
  ! grep -qF "Converge (no rescan)" <<<"$b_505"; then
  pass "halt hint: offered for the exempt finding, not for the unsourced structural one"
else
  fail "halt hint: exempt vs unsourced" "501=$b_501 505=$b_505"
fi

# Unchanged blockers: no rescan.
b_needs=$(planner_refinement_scan "$B_INIT")
if ! grep -qx "PRO-501" <<<"$b_needs"; then
  pass "flag on, blockers unchanged: no rescan"
else
  fail "flag on, blockers unchanged: no rescan" "needs=$b_needs"
fi

# Converge: the exempt finding is demoted, the unsourced one keeps blocking.
planner_refinement_converge "$B_INIT" "PRO-501,PRO-505" "carol" >/dev/null 2>&1
if [ "$(_dem "PRO-501" UNSTATED_DEPENDENCY)" = "converge" ] && [ "$(_status "PRO-501")" = "ready" ]; then
  pass "converge demotes a sourced, exempt UNSTATED_DEPENDENCY"
else
  fail "converge demotes a sourced, exempt UNSTATED_DEPENDENCY" "$(_ready "PRO-501" | jq -c '.semantic.findings')"
fi
if [ "$(_dem "PRO-505" UNSTATED_DEPENDENCY)" = "none" ] && [ "$(_status "PRO-505")" = "not-ready" ]; then
  pass "converge keeps an unsourced UNSTATED_DEPENDENCY blocking"
else
  fail "converge keeps an unsourced UNSTATED_DEPENDENCY blocking" "$(_ready "PRO-505" | jq -c '.semantic.findings')"
fi

# A two-hop blocker edit that cannot change the verdict (PRO-501's only
# finding cites PRO-502, whose quote is untouched) keeps it: not listed, and
# the sig moves on to the new body (the run b replay's rescan cascade).
printf '%s\n' "- a line added to the two-hop blocker" >>"$(_pdir "$B_INIT" "PRO-503")/body.md"
b_needs=$(planner_refinement_scan "$B_INIT")
if ! grep -qx "PRO-501" <<<"$b_needs" &&
  grep -qF "PRO-503"$'\t'"$(_dor_body_hash "$(cat "$(_pdir "$B_INIT" "PRO-503")/body.md")")" "$(_pdir "$B_INIT" "PRO-501")/semantic-blockers.sig"; then
  pass "a two-hop blocker edit that cannot change the verdict keeps it; the sig moves on"
else
  fail "irrelevant two-hop blocker edit" "needs=$b_needs sig=$(cat "$(_pdir "$B_INIT" "PRO-501")/semantic-blockers.sig" 2>&1)"
fi
# An edit of the cited blocker that removes the source quote makes the
# dependent stale: listed, converge refused.
B_502="$(_pdir "$B_INIT" "PRO-502")/body.md"
cp "$B_502" "${B_502}.keep"
grep -vF 'reconciliation_job` reads every imported row' "${B_502}.keep" >"$B_502"
b_needs=$(planner_refinement_scan "$B_INIT")
b_conv=$(planner_refinement_converge "$B_INIT" "PRO-501" "carol" 2>&1)
if grep -qx "PRO-501" <<<"$b_needs" && grep -qF "refused PRO-501: its blockers changed since the verdict" <<<"$b_conv"; then
  pass "a blocker edit that removes the cited source quote rescans the dependent and refuses converge"
else
  fail "a blocker edit that removes the source quote rescans the dependent" "needs=$b_needs conv=$b_conv"
fi
# Its own body changed too: the rescan is full, not scoped (D6).
_edit "$B_INIT" "PRO-501" "Validate bulk client uploads before import." "Validate bulk client uploads before any import."
planner_refinement_scan "$B_INIT" >/dev/null
if _ready "PRO-501" | jq -e '(.semantic.changed_sections // []) | length > 0' >/dev/null &&
  ! grep -qF "**Changed sections**" <<<"$(planner_refinement_prompt "$B_INIT" "PRO-501" scan)"; then
  pass "body and blockers both changed: a full scan, no --changed-sections"
else
  fail "body and blockers both changed: a full scan" "$(_ready "PRO-501" | jq -c '.semantic.changed_sections')"
fi
mv -f "${B_502}.keep" "$B_502"
B_SOURCE="PRO-502|${B_SRC}" _bscan "PRO-501" "UNSTATED_DEPENDENCY|${Q_BG}|${B_DETAIL}"
_audit "$B_INIT" "PRO-501"
planner_refinement_apply "$B_INIT" "PRO-501" >/dev/null 2>&1
b_needs=$(planner_refinement_scan "$B_INIT")
if ! grep -qx "PRO-501" <<<"$b_needs" && _ready "PRO-501" | jq -e '.semantic.findings[0].structural_exempt == true' >/dev/null; then
  pass "the rescan's verdict is current again"
else
  fail "the rescan's verdict is current again" "needs=$b_needs"
fi

# No sig (a verdict from before the flag): stale once; flag off ignores it.
rm -f "$B_SIG"
b_needs_off=$(DOR_SEMANTIC_BLOCKER_CONTEXT=false planner_refinement_scan "$B_INIT")
b_needs_on=$(planner_refinement_scan "$B_INIT")
if ! grep -qx "PRO-501" <<<"$b_needs_off" && grep -qx "PRO-501" <<<"$b_needs_on" && [ ! -e "$B_SIG" ]; then
  pass "no blocker sig: stale with the flag on, ignored with it off"
else
  fail "no blocker sig: stale with the flag on, ignored with it off" "off=$b_needs_off on=$b_needs_on"
fi

# An imported draft verdict gets the current sig at import (carry stubbed:
# the import is planner-draft-carryover.sh's), so it is not rescanned. Its
# list runs through PRO-502's own blockers, PRO-501 included.
_child "$B_INIT" "$B_EPIC" "PRO-506"
write_ticket_manifest "PRO-506" "$B_INIT" "feature" '["PRO-502"]' >/dev/null
cp "$(_pdir "$B_INIT" "PRO-501")/body.md" "$(_pdir "$B_INIT" "PRO-506")/body.md"
_saved_carry=$(declare -f _planner_refinement_draft_carry)
_planner_refinement_draft_carry() {
  [ "$2" = "PRO-506" ] && set_ticket_semantic "PRO-506" "$(_ready "PRO-501" | jq -c '.semantic')" >/dev/null
  echo none
}
b_needs=$(planner_refinement_scan "$B_INIT" --only PRO-506)
eval "$_saved_carry"
if ! grep -qx "PRO-506" <<<"$b_needs" &&
  [ "$(cut -f1 "$(_pdir "$B_INIT" "PRO-506")/semantic-blockers.sig" 2>/dev/null | tr '\n' ' ')" = "PRO-501 PRO-502 PRO-503 PRO-504 " ]; then
  pass "an imported verdict is given the current blocker sig and is not rescanned"
else
  fail "an imported verdict is given the current blocker sig" "needs=$b_needs sig=$(cat "$(_pdir "$B_INIT" "PRO-506")/semantic-blockers.sig" 2>&1)"
fi

# planner_semantic_demote as the draft loop's _pdl_converge calls it
# (round-limit, draft-revise, no ids, a reason map): exempt demoted, unsourced kept.
B_SEM='{"findings":[
  {"id":"f1","code":"UNSTATED_DEPENDENCY","severity":"blocking","verified":true,"structural_exempt":true,"source":{"id":"DRAFT-b","verified":true}},
  {"id":"f2","code":"UNSTATED_DEPENDENCY","severity":"blocking","verified":true},
  {"id":"f3","code":"EDGE_CASE_GAP","severity":"blocking","verified":true}]}'
b_dem=$(planner_semantic_demote "$B_SEM" round-limit draft-revise "" '{"f1":"revised","f2":"revised","f3":"revised"}')
if [ "$(jq -c '[.findings[] | "\(.id):\(.severity):\(.demoted // "-"):\(.demote_reason // "-")"]' <<<"$b_dem")" = \
  '["f1:advisory:round-limit:revised","f2:blocking:-:-","f3:advisory:round-limit:revised"]' ]; then
  pass "draft loop converge path: a sourced exempt finding is demoted round-limit, an unsourced one is not"
else
  fail "draft loop converge path: exempt vs unsourced" "$b_dem"
fi
# An override of the structural list still applies to unsourced findings.
b_ovr=$(DOR_SEMANTIC_STRUCTURAL_CODES="EDGE_CASE_GAP" planner_semantic_demote "$B_SEM" converge dave 2>/dev/null)
if [ "$(jq -c '[.findings[] | "\(.id):\(.severity)"]' <<<"$b_ovr")" = '["f1:advisory","f2:advisory","f3:blocking"]' ]; then
  pass "a DOR_SEMANTIC_STRUCTURAL_CODES override still decides unsourced findings"
else
  fail "a DOR_SEMANTIC_STRUCTURAL_CODES override still decides unsourced findings" "$b_ovr"
fi
unset DOR_SEMANTIC_BLOCKER_CONTEXT

# ── 8. No prefix variable leaks ────────────────────────────────────────────

echo "--- no prefix leak ---"

leak=""
for _v in DOR_SEMANTIC_MAX_ROUNDS DOR_SEMANTIC_DRIFT_DEMOTE DOR_SEMANTIC_ROUND_RESET_SHARE \
  DOR_SEMANTIC_STRUCTURAL_CODES DOR_STRICT_TEST_DATA DOR_STRICT_VPLAN; do
  [ -n "${!_v+x}" ] && leak="$leak $_v"
done
if [ -z "$leak" ]; then
  pass "no prefix variable leaks into the caller"
else
  fail "no prefix variable leaks into the caller" "set:$leak"
fi
(
  DOR_SEMANTIC_MAX_ROUNDS=7
  planner_refinement_apply "$R_INIT" "PRO-201" >/dev/null 2>&1
  [ "$DOR_SEMANTIC_MAX_ROUNDS" = "7" ] && echo KEPT
) >"${TMPDIR}/leak.txt" 2>&1
if grep -q KEPT "${TMPDIR}/leak.txt"; then
  pass "a caller's own DOR_SEMANTIC_MAX_ROUNDS is restored after the apply"
else
  fail "a caller's own DOR_SEMANTIC_MAX_ROUNDS is restored after the apply" "$(cat "${TMPDIR}/leak.txt")"
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
