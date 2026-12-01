#!/usr/bin/env bash
# test-planner-decisions-e2e.sh — the Decisions section end to end
# (planner-decisions-report, slice B5).
#
# The marker is written the way a run writes it: `planner_dispatch_gate pre …
# Crosscheck` in a fresh process with PLANNER_DECISIONS_SECTION=true, before
# the Crosscheck lines exist. Then, on that initiative and on an unmarked twin
# (same `pre`, flag unset):
#   1. Marker: once on the marked initiative, never on the twin.
#   2. Draft and TicketGen bodies: the section directly before
#      `## Verification Plan` in both; planner_draft_readiness_equivalent
#      holds; the marked body minus the section is the twin's body; the
#      untyped Open Question is in no body.
#   3. body_baseline_hash: a recompose gives the same hash, and a
#      Linear-style re-rendering of the section compares equal after
#      planner_draft_render_normalise (equivalence and equiv hash).
#   4. Same verdict with and without the section: check_ticket_ready
#      (default and Refinement's strict prefixes) and check_planned_body.
#   5. Epic Gen: the rendered prompt's bash appends `## Initiative decisions`
#      after the draft readiness summary for the marked initiative, and
#      leaves the twin's description byte-identical.
#   6. Status drift (design D10): a TESTDATA_CONFIRM answer after the drafts
#      are `ready` makes the equivalence return 1, and the carry-over logs
#      `refinement-draft-import|skip|<tid> not-equivalent draft-passed`
#      with no halt; an unchanged spec still imports.
#   7. A Parameters row rewritten while the draft gate is `blocked` makes
#      planner_draft_readiness_state `stale`, and the next refresh writes the
#      draft with the new status.
#
# Run: bash ticket-planner/lib/tests/test-planner-decisions-e2e.sh

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
TAP_LIB="$(cd "${LIB_DIR}/../../ticket-auto-pipeline/lib" && pwd)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"
export TMPDIR="${WORK}/tmp"
mkdir -p "$TMPDIR"
unset PLANNER_DRAFT_VERDICT_IMPORT PLANNER_REFINEMENT_SEMANTIC DOR_SEMANTIC_BLOCKER_CONTEXT PLANNER_DECISIONS_SECTION
export PLANNER_REFINEMENT_DRIFT_CHECK=false

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-ticket-validate.sh"
source "${LIB_DIR}/planner-draft-readiness.sh"
source "${LIB_DIR}/planner-draft-readiness-gate.sh"
source "${LIB_DIR}/planner-draft-carryover.sh"
source "${LIB_DIR}/planner-decisions-report.sh"
_planner_refinement_source_deps || exit 1
# shellcheck source=decisions-section-fixture.sh
source "${SCRIPT_DIR}/decisions-section-fixture.sh"
PARSE="${TAP_LIB}/dor-semantic-parse.sh"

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
check() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "got [$2] want [$3]"; fi
}

# strip_section <file> — the body without its `## Decisions` section (heading
# to the next `## ` heading), blank-line runs squeezed.
strip_section() {
  awk '/^## Decisions$/ { skip = 1; next } skip && /^## / { skip = 0 } !skip' "$1" | cat -s
}
# before_vplan <file> — the `## ` heading directly before `## Verification Plan`.
before_vplan() {
  awk '/^## Verification Plan$/ { print prev; exit } /^## / { prev = $0 }' "$1"
}

# via_router <id> <yes|no> — the fixture initiative, with the marker (or not)
# written by `planner_dispatch_gate pre … Crosscheck` in a fresh process,
# before the Crosscheck, EpicGen lines the fixture carries. Sets PRE_RC.
via_router() {
  local id="$1" log flag=()
  build_init "$id" no
  log=$(planner_state_log "$id")
  awk '/\|Crosscheck\|check\|start\|/ { tail = 1 } !tail' "$log" >"${WORK}/head"
  awk '/\|Crosscheck\|check\|start\|/ { tail = 1 } tail' "$log" >"${WORK}/tail"
  cat "${WORK}/head" >"$log"
  [ "$2" = yes ] && flag=(PLANNER_DECISIONS_SECTION=true)
  PRE_RC=0
  env -i HOME="$HOME" PATH="$PATH" REPOS_ROOT="$REPOS_ROOT" LIB_DIR="$LIB_DIR" "${flag[@]}" \
    bash -c 'source "${LIB_DIR}/planner-state.sh"; source "${LIB_DIR}/planner-router.sh"
      planner_dispatch_gate pre "$1" Crosscheck "$(planner_initiative_dir "$1")"' _ "$id" \
    >"${WORK}/pre.out" 2>&1 </dev/null || PRE_RC=$?
  cat "${WORK}/tail" >>"$log"
}

MARKED=INIT-1700000000-0501
TWIN=INIT-1700000000-0502
SLUGS="five legacy one zero"

# ── 1. Marker ─────────────────────────────────────────────────────────────────

echo "=== marker written by the router ==="

via_router "$MARKED" yes
m_rc=$PRE_RC
via_router "$TWIN" no
check "pre Crosscheck: same rc with and without the flag" "$m_rc" "$PRE_RC"
check "marked: one decisions-section-v1 line" \
  "$(grep -c '|META|contract|start|decisions-section-v1$' "$(planner_state_log "$MARKED")")" "1"
check "marker precedes the first Crosscheck line" \
  "$(awk -F'|' '$2 == "Crosscheck" { print "crosscheck"; exit } $5 == "decisions-section-v1" { print "marker"; exit }' \
    "$(planner_state_log "$MARKED")")" "marker"
check "twin: no marker" "$(grep -c 'decisions-section-v1' "$(planner_state_log "$TWIN")")" "0"

# ── 2. Draft and TicketGen bodies ─────────────────────────────────────────────

echo "=== draft and TicketGen bodies ==="

MAP="${WORK}/map.tsv"
planner_draft_readiness_token_map "$MARKED" >"$MAP"
B="${WORK}/bodies"
mkdir -p "$B"
for s in $SLUGS; do
  planner_draft_readiness_compose "$MARKED" "$s" >"${B}/${s}.draft" 2>/dev/null
  planner_ticketgen_body "$MARKED" CRE-10 "$s" >"${B}/${s}.tg" 2>/dev/null
  planner_ticketgen_body "$TWIN" CRE-10 "$s" 2>/dev/null | sed "s/${TWIN}/${MARKED}/" >"${B}/${s}.twin"
  for k in draft tg; do
    check "${s} ${k}: one ## Decisions" "$(grep -c '^## Decisions$' "${B}/${s}.${k}")" "1"
    check "${s} ${k}: directly before Verification Plan" "$(before_vplan "${B}/${s}.${k}")" "## Decisions"
  done
  if planner_draft_readiness_equivalent "$MAP" "${B}/${s}.tg" "${B}/${s}.draft"; then
    pass "${s}: draft and TicketGen bodies are equivalent"
  else
    fail "${s}: equivalence" "not equivalent"
  fi
  check "${s}: twin has no section" "$(grep -c '^## Decisions$' "${B}/${s}.twin")" "0"
  check "${s}: marked body minus the section is the twin's body" \
    "$(strip_section "${B}/${s}.tg")" "$(cat -s "${B}/${s}.twin")"
done
check "confirmed parameter reaches the five body" \
  "$(grep -c '^- confirmed — Idle session timeout (`auth.session_idle_minutes`)' "${B}/five.tg")" "1"
if cat "${B}"/*.tg "${B}"/*.draft | grep -qE 'Who approves refunds|cache\.ttl_minutes'; then
  fail "unattributed decisions are in no body" "found"
else
  pass "unattributed decisions are in no body"
fi

# ── 3. Body baseline ──────────────────────────────────────────────────────────

echo "=== body baseline ==="

# linear_render <file> — what Linear hands back for a stored description, on
# the Decisions section: `* ` bullets, escaped underscores outside code, no
# blank line after the heading, trailing spaces, CRLF.
linear_render() {
  awk '
    /^## Decisions$/ { on = 1; print; getline; next }
    on && /^## / { on = 0 }
    on && /^- / {
      line = "* " substr($0, 3); out = ""; n = split(line, seg, "`")
      for (k = 1; k <= n; k++) {
        if (k % 2 == 1) gsub(/_/, "\\_", seg[k])
        out = out (k > 1 ? "`" : "") seg[k]
      }
      print out "  "; next
    }
    { print }' "$1" | sed 's/$/\r/'
}

for s in five one; do
  h1=$(body_baseline_hash "$(cat "${B}/${s}.tg")")
  h2=$(body_baseline_hash "$(planner_ticketgen_body "$MARKED" CRE-10 "$s" 2>/dev/null)")
  check "${s}: body_baseline_hash stable across recompose" "$h2" "$h1"
  linear_render "${B}/${s}.tg" >"${B}/${s}.linear"
  if cmp -s "${B}/${s}.linear" "${B}/${s}.tg"; then fail "${s}: re-render changed the body" "identical"; fi
  check "${s}: equiv hash equal after a Linear re-rendering" \
    "$(planner_draft_readiness_equiv_hash "$MAP" real "${B}/${s}.linear")" \
    "$(planner_draft_readiness_equiv_hash "$MAP" real "${B}/${s}.tg")"
  if planner_draft_readiness_equivalent "$MAP" "${B}/${s}.linear" "${B}/${s}.draft"; then
    pass "${s}: re-rendered body still equivalent to the draft"
  else
    fail "${s}: re-rendered equivalence" "not equivalent"
  fi
done

# ── 4. Same verdict with and without the section ──────────────────────────────

echo "=== DoR verdict with and without the section ==="

_dor_sig() { # <file> <type> <strict:0|1>
  (
    unset DOR_STRICT_TEST_DATA DOR_STRICT_VPLAN
    [ "$3" = 1 ] && export DOR_STRICT_TEST_DATA=true DOR_STRICT_VPLAN=true
    check_ticket_ready "DEC-1" --body "$1" --type "$2" --no-fetch >/dev/null 2>&1
    printf 'rc=%s status=%s score=%s missing=%s advisory=%s gaps=%s' "$?" \
      "$DOR_STATUS" "$DOR_SCORE" "$DOR_MISSING" "$DOR_ADVISORY" "$DOR_GAPS"
  )
}
_planned_sig() { # <file> <type>
  check_planned_body "DEC-1" "$2" "$(cat "$1")" "false" >/dev/null 2>&1
  echo "rc=$? missing=${BODY_CHECK_MISSING:-}"
}
specs_dir=$(planner_ticketgen_specs_dir "$MARKED")
for s in $SLUGS; do
  t=$(planner_ticketgen_spec_type "${specs_dir}/${s}.md")
  strip_section "${B}/${s}.tg" >"${B}/${s}.stripped"
  for strict in 0 1; do
    check "${s}: check_ticket_ready verdict equal (strict=${strict})" \
      "$(_dor_sig "${B}/${s}.tg" "$t" "$strict")" "$(_dor_sig "${B}/${s}.stripped" "$t" "$strict")"
  done
  check "${s}: check_planned_body equal" "$(_planned_sig "${B}/${s}.tg" "$t")" "$(_planned_sig "${B}/${s}.stripped" "$t")"
done

# ── 5. Epic Gen ───────────────────────────────────────────────────────────────

echo "=== Epic Gen description ==="

# epic_description <id> — runs the rendered Epic Gen prompt's summary and
# decisions bash on a fixed description, in a fresh process; prints the
# result between markers so trailing newlines count.
epic_description() {
  local id="$1" snippet
  snippet=$(env -i HOME="$HOME" PATH="$PATH" REPOS_ROOT="$REPOS_ROOT" LIB_DIR="$LIB_DIR" \
    bash -c 'source "${LIB_DIR}/planner-state.sh"; source "${LIB_DIR}/planner-router.sh"
      source "${LIB_DIR}/planner-phase-prompts.sh"
      planner_prompt_epicgen "$1" idea "$(planner_initiative_dir "$1")"' _ "$id" 2>/dev/null |
    awk '/^# Draft readiness summary/ { on = 1 } /^# Only create when/ { on = 0 } on')
  env -i HOME="$HOME" PATH="$PATH" REPOS_ROOT="$REPOS_ROOT" LIB_DIR="$LIB_DIR" CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" \
    bash -c 'source "${LIB_DIR}/planner-state.sh"
      EPIC_DESCRIPTION=$(printf "## Goal\n\nExport invoices.\n\n## Branch Directive\n\n**Branch:** epic/x")
      eval "$1"
      printf "<<%s>>" "$EPIC_DESCRIPTION"' _ "$snippet" 2>&1 </dev/null
}
base=$(printf '## Goal\n\nExport invoices.\n\n## Branch Directive\n\n**Branch:** epic/x')
check "twin: epic description byte-identical" "$(epic_description "$TWIN")" "<<${base}>>"
ep=$(planner_decisions_epic_section "$MARKED")
check "marked: Initiative decisions appended after the description" \
  "$(epic_description "$MARKED")" "<<${base}

${ep}>>"
check "marked: the untyped question is an open epic bullet" \
  "$(grep -c '^- open — .*Who approves refunds' <<<"$ep")" "1"

# Draft readiness summary present: the decisions section comes after it.
R="$(planner_draft_readiness_root "$MARKED")"
mkdir -p "${R}/five"
cp "${specs_dir}/five.md" "${R}/five/spec.r0.md"
awk '{ print } /^- \[ \] The export finishes$/ { print "- [ ] Exports are retried when the network drops" }' \
  "${specs_dir}/five.md" >"${specs_dir}/five.md.tmp" && mv "${specs_dir}/five.md.tmp" "${specs_dir}/five.md"
printf 'applied\n' >"${R}/five/revise.r1.status"
summary=$(planner_draft_readiness_epic_summary "$MARKED" 2>/dev/null)
out=$(epic_description "$MARKED")
if [ -n "$summary" ] && [ "$out" = "<<${base}

${summary}

${ep}>>" ]; then
  pass "marked: Initiative decisions come after the draft readiness summary"
else
  fail "order after the draft summary" "summary=[${summary:0:60}] out=[${out:0:200}]"
fi
cp "${R}/five/spec.r0.md" "${specs_dir}/five.md"
rm -rf "${R:?}/five"

# ── 6. Status drift after ready drafts (D10) ──────────────────────────────────

echo "=== status change after ready drafts ==="

D=INIT-1700000000-0503
via_router "$D" yes
DDIR=$(planner_initiative_dir "$D")
DSPECS="${DDIR}/artifacts/specs"
CRIT="Given five invoices exist for the finance account, the export lists five rows"
sed -e "s/^- \[ \] The export finishes\$/- [ ] ${CRIT}/" -e "s/^| The export finishes |/| ${CRIT} |/" \
  "${DSPECS}/zero.md" >"${WORK}/zero.md" && cp "${WORK}/zero.md" "${DSPECS}/zero.md"
TDH=$(planner_testdata_confirm_hash zero "$CRIT")
# The latest Crosscheck attempt asked for zero's test data (pending: open).
planner_state_write "$D" META crosscheck fail "TEST_DATA_IMPLIED zero.md [${TDH}] criterion implies data" >/dev/null
check "zero: the test-data decision is open in the draft" \
  "$(planner_draft_readiness_compose "$D" zero 2>/dev/null | grep -c '^- open — data that must exist before zero')" "1"

DROOT=$(planner_draft_readiness_root "$D")
planner_draft_readiness_refresh "$D" >/dev/null

_scan_result() { # <tid> <hash>
  cat <<EOF
=== DOR_SEMANTIC_SCAN ===
SCHEMA_VERSION: 1
TICKET: $1
BODY_HASH: $2
PARAPHRASE: The ticket makes one change, described consistently.
GAP_REQUIREMENT_COMPLETENESS: clear
GAP_REQUIREMENT_COMPLETENESS_REASON: covered
GAP_CONTRADICTORY_REQUIREMENTS: clear
GAP_CONTRADICTORY_REQUIREMENTS_REASON: covered
GAP_DEEP_SCOPE_AMBIGUITY: clear
GAP_DEEP_SCOPE_AMBIGUITY_REASON: covered
GAP_EDGE_CASE_SUFFICIENCY: clear
GAP_EDGE_CASE_SUFFICIENCY_REASON: covered
=== END DOR_SEMANTIC_SCAN ===
EOF
}
_audit_result() { # <tid> <hash>
  cat <<EOF
=== DOR_SEMANTIC_AUDIT ===
SCHEMA_VERSION: 1
TICKET: $1
BODY_HASH: $2
SCORE_PLAUSIBLE: yes
SCORE_REASON: matches
=== END DOR_SEMANTIC_AUDIT ===
EOF
}
# _draft_ready <slug> — a clean semantic verdict and a `ready` verdict file.
_draft_ready() {
  local slug="$1" dir tid body hash scan audit judged built sem
  dir="${DROOT}/${slug}"
  tid="DRAFT-${slug}"
  body=$(cat "${dir}/body.md")
  hash=$(_dor_body_hash "$body")
  echo '{"missing":[],"advisory":[],"status":"ready"}' >"${dir}/dor-result.json"
  _scan_result "$tid" "$hash" >"${dir}/scan-result.txt"
  _audit_result "$tid" "$hash" >"${dir}/audit-result.txt"
  scan=$(bash "$PARSE" --kind scan --result-file "${dir}/scan-result.txt") || return 1
  audit=$(bash "$PARSE" --kind audit --result-file "${dir}/audit-result.txt" --det-result "${dir}/dor-result.json") || return 1
  judged=$(dor_semantic_findings "$tid" "$body" "$scan" "$audit") || return 1
  built=$(dor_semantic_lineage_from null "$body" "$hash" "$(echo "$judged" | jq -c .findings)" '[]') || return 1
  sem=$(dor_semantic_assemble "$hash" "$(echo "$built" | jq -c .findings)" \
    "$(echo "$judged" | jq -c .unverified_gaps)" "$scan" "$audit") || return 1
  echo "$sem" >"${dir}/semantic.json"
  echo "$built" | jq -c .lineage >"${dir}/lineage.json"
  planner_draft_readiness_verdict_write "$D" "$slug" "$hash" "$DOR_SEMANTIC_EVALUATOR" ready
}
_draft_ready zero || fail "fixture" "zero judge"
_draft_ready one || fail "fixture" "one judge"
check "zero draft is ready" "$(planner_draft_carryover_status "$D" zero)" "ready"

# The owner answers the test-data question after the drafts are ready.
planner_testdata_answer_set "${DDIR}/artifacts/consensus.md" zero "$TDH" "exists:the finance demo account" ||
  fail "fixture" "answer_set"

# Epic Gen and TicketGen.
write_epic_manifest CRE-10 "" "per-ticket" "" '[]' >/dev/null
_ticket() { # <slug> <tid>
  planner_record_intent "$D" "TicketGen" "ticket" "ticket-$1" >/dev/null
  planner_entity_mark_created "$D" "ticket-$1" "$2" >/dev/null
  write_ticket_manifest "$2" "$D" "feature" '[]' >/dev/null
  add_epic_manifest_child CRE-10 "$2" >/dev/null
  mkdir -p "${DDIR}/tickets/$2/planner"
}
_ticket zero CRE-31
_ticket one CRE-32
planner_ticketgen_body "$D" CRE-10 zero >"${DDIR}/tickets/CRE-31/planner/body.md" 2>/dev/null
planner_ticketgen_body "$D" CRE-10 one >"${DDIR}/tickets/CRE-32/planner/body.md" 2>/dev/null
check "zero TicketGen body: the test-data decision is confirmed" \
  "$(grep -c '^- confirmed — data that must exist before zero' "${DDIR}/tickets/CRE-31/planner/body.md")" "1"
DMAP="${WORK}/dmap.tsv"
planner_draft_readiness_token_map "$D" >"$DMAP"
rc=0
planner_draft_readiness_equivalent "$DMAP" "${DDIR}/tickets/CRE-31/planner/body.md" "${DROOT}/zero/body.md" || rc=$?
check "zero: equivalence returns 1 after the status change" "$rc" "1"
# What the code does (pinned): the carry-over recomposes the draft in memory
# before it compares, so the new status makes the `ready` verdict `stale`
# before the equivalence check is reached. Nothing is imported or seeded and
# Refinement scans the real body from scratch: fail closed, no halt, no
# refinement-draft-import line. (Design D10 describes the not-equivalent
# draft-passed path; that path is for a real body that differs while the
# recomposed draft does not, which a decision status change cannot cause.)
check "zero: the ready draft reads stale after the answer" "$(planner_draft_carryover_status "$D" zero)" "stale"
rc=0
out=$(planner_draft_carryover_ticket "$D" CRE-31 "${DDIR}/tickets/CRE-31/planner" "$DMAP") || rc=$?
check "zero: carry-over imports nothing and does not halt" "${rc}:${out}" "0:none"
if [ ! -f "${DDIR}/tickets/CRE-31/planner/draft-passed" ] &&
  ! grep -q 'refinement-draft-import|[a-z]*|CRE-31 ' "$(planner_state_log "$D")"; then
  pass "zero: no draft-passed marker and no import line (full Refinement scan)"
else
  fail "zero: nothing carried" "$(grep refinement-draft-import "$(planner_state_log "$D")")"
fi
rc=0
out=$(planner_draft_carryover_ticket "$D" CRE-32 "${DDIR}/tickets/CRE-32/planner" "$DMAP") || rc=$?
check "one (no status change): the draft verdict is imported" "${rc}:${out}" "0:import"

# ── 7. A status change while the draft gate is blocked ────────────────────────

echo "=== status change while the draft gate is blocked ==="

G=INIT-1700000000-0504
via_router "$G" yes
GROOT=$(planner_draft_readiness_root "$G")
planner_state_write "$G" META draft-readiness start "4 specs" >/dev/null
planner_draft_readiness_refresh "$G" >/dev/null
for s in $SLUGS; do
  planner_draft_readiness_verdict_write "$G" "$s" "$(_dor_body_hash "$(cat "${GROOT}/${s}/body.md")")" \
    "$DOR_SEMANTIC_EVALUATOR" blocked
done
planner_state_write "$G" META draft-readiness done "blocked 4/4" >/dev/null
check "gate state is blocked before the rewrite" "$(planner_draft_readiness_state "$G")" "blocked"
# Consensus rewrites the export.max_rows row: no longer the planner's default.
GP="$(planner_initiative_dir "$G")/artifacts/proposal.md"
sed 's/^| Export row limit | `export.max_rows` | limit | 500 | 500 | default |$/| Export row limit | `export.max_rows` | limit | 500 | NEEDS_HUMAN_DECISION — how many rows may one export hold? | — |/' \
  "$GP" >"${WORK}/p.md" && cp "${WORK}/p.md" "$GP"
check "gate state is stale after the rewrite" "$(planner_draft_readiness_state "$G")" "stale"
refresh=$(planner_draft_readiness_refresh "$G")
check "refresh recomposes the five draft" "$(awk -F'\t' '$1 == "five" { print $3 }' <<<"$refresh")" "stale"
check "five draft now lists the row as open" \
  "$(grep -c '^- open — Export row limit (`export.max_rows`)' "${GROOT}/five/body.md")" "1"
check "five draft no longer lists it as defaulted" \
  "$(grep -c '^- defaulted — Export row limit' "${GROOT}/five/body.md")" "0"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
