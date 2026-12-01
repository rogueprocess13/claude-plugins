#!/usr/bin/env bash
# test-planner-decisions-section.sh — the `## Decisions` body section and the
# epic `## Initiative decisions` section (planner-decisions-report, slice B4).
#
# Nothing reaches the section yet: no marker is written by the router (B5).
# Pinned here:
#   1. Contract marker pair: decisions-section-v1, written once.
#   2. Byte identity without the marker: planner_ticket_body_compose over
#      every corpus spec and business-framing fixture, and planner_ticketgen_body
#      / planner_draft_readiness_compose over the unmarked fixture initiative,
#      match the sha256 baseline captured from main before this slice
#      (fixtures/decisions-section/compose-baseline.tsv); compose_with an empty
#      block prints the same bytes as compose.
#   3. Section rendering (D5): order, statuses, `None` bullet, neutralised
#      text, 300-character cut, no table / checkbox / `Source:` token.
#   4. Placement: directly before `## Verification Plan` (also for a legacy
#      table-less spec), Planner Context last; goldens for 0, 1 and 5
#      decisions and the legacy spec.
#   5. Marker-only guard: a spec's own `## Decisions` (or a lookalike) is
#      refused only when a block is passed.
#   6. Epic section: unattributed decisions only, absent when none, no
#      Branch Directive / UAT Policy text.
#   7. Draft and TicketGen bodies agree (planner_draft_readiness_equivalent).
#
# Capture (only when a golden must change on purpose):
#   DECISIONS_SECTION_CAPTURE=baseline  rewrites compose-baseline.tsv (run on
#                                       main, before the composer changes)
#   DECISIONS_SECTION_CAPTURE=goldens   rewrites the marked body goldens
#
# Run: bash ticket-planner/lib/tests/test-planner-decisions-section.sh

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
GOLD="${SCRIPT_DIR}/fixtures/decisions-section"
CAPTURE="${DECISIONS_SECTION_CAPTURE:-}"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"
export TMPDIR="${WORK}/tmp"
mkdir -p "$TMPDIR"

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-draft-readiness.sh"
[ -f "${LIB_DIR}/planner-decisions-report.sh" ] && source "${LIB_DIR}/planner-decisions-report.sh"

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
need() {
  local name="$1" fn
  shift
  for fn in "$@"; do
    if ! declare -f "$fn" >/dev/null; then
      fail "$name" "$fn missing"
      return 1
    fi
  done
  return 0
}
sha() { sha256sum | cut -c1-64; }

CTX=$'## Planner Context\n\n**Initiative:** INIT-FIXED\n**Generated:** 2026-12-01T00:00:00Z'

# ── Fixture initiative ────────────────────────────────────────────────────────

# _spec <dir> <slug> <tc-text> <scope-extra> <notes:table|numbered>
_spec() {
  local d="$1" slug="$2" tc="$3" scope="$4" mode="$5" notes
  if [ "$mode" = table ]; then
    notes="## Verification Notes

| Criterion | Role | Test data | Navigation path | Expected | Verifiable |
|---|---|---|---|---|---|
| The export finishes | finance user | none | | done | yes |"
  else
    notes="## Test Data Prerequisites

Five invoices exist for the finance account.

## Verification Notes

1. Role: finance user. Test data: five invoices."
  fi
  cat >"${d}/${slug}.md" <<SPEC
# ${slug}

## Title

Export step ${slug}

## Description

## Summary

Export step ${slug}, in plain language.

## Outcome

**Serves:** O1

**Outcome:** Invoices can be exported.

## Technical Context

${tc}

## Acceptance Criteria

- [ ] The export finishes

## Scope

| Layer | Service | Area |
|---|---|---|
| FE | web | invoices |
${scope}

## Related Tickets

None

## Labels

planned, feature

## Signals

\`\`\`json
{"services_identified": 1, "symbols_resolved": 1, "prior_art_found": true, "Strategy": "Balanced", "Decision": "Export", "AffectedServices": "web", "TargetSymbols": "x:web/x.ts:1", "Kind": "business", "Serves": ["O1"], "Enables": []}
\`\`\`

${notes}
SPEC
}

# build_init <id> <marked:yes|no>
build_init() {
  local id="$1" d s
  planner_state_init "$id" "decisions section test" >/dev/null 2>&1
  d="$(planner_initiative_dir "$id")/artifacts"
  s="${d}/specs"
  mkdir -p "$s" "${d}/answers"
  {
    printf '2026-12-01T00:00:00Z|META|contract|start|specify-parameters-v1\n'
    [ "$2" = yes ] && printf '2026-12-01T00:00:00Z|META|contract|start|decisions-section-v1\n'
    printf '2026-12-01T00:00:01Z|Crosscheck|check|start|\n'
    printf '2026-12-01T00:00:02Z|Crosscheck|check|done|clean\n'
    printf '2026-12-01T00:00:05Z|EpicGen|create|done|EPIC_ID=CRE-10\n'
  } >>"$(planner_state_log "$id")"
  cat >"${d}/proposal.md" <<'EOF'
# Proposal

## Business Outcomes

### O1 — Totals
**Outcome:** Accountants see the totals.

### O2 — Sign-off
**Outcome:** Deferred decision: should the Branch Directive name a UAT Policy for exports?

## Parameters

| Name | Key | Kind | Default | Value | Source |
|---|---|---|---|---|---|
| Idle session timeout | `auth.session_idle_minutes` | duration | 30 minutes | 30 minutes | human:r2:client |
| Payment retries | `payments.retry_attempts` | failure | — | 3 attempts | architecture:"retries 3 attempts with backoff" |
| Export row limit | `export.max_rows` | limit | 500 | 500 | default |
| Refund policy | `billing.refund_policy` | policy | — | NEEDS_HUMAN_DECISION — which refund policy? | — |
| Cache lifetime | `cache.ttl_minutes` | duration | 10 minutes | 10 minutes | default |

## Risks

None.
EOF
  printf '# Architecture\n\nThe payment client retries 3 attempts with backoff before giving up.\n' >"${d}/architecture.md"
  printf '{"round": 2, "answers": [{"binding": "specify-param:auth.session_idle_minutes", "role": "client", "value": "30 minutes"}]}\n' \
    >"${d}/answers/round-2.json"
  printf '# Consensus\n\n## Open Questions\n\n- Who approves refunds over the limit?\n\n## Readiness\n\nready-for-spec\n' \
    >"${d}/consensus.md"
  _spec "$s" zero "- Route \`GET /api/export\`." "" table
  _spec "$s" one "- Route \`GET /api/export/one\`." \
    "
- Assumption: The export keeps the current column order." table
  _spec "$s" five "- Uses \`auth.session_idle_minutes\`, \`payments.retry_attempts\`, \`export.max_rows\` and \`billing.refund_policy\`." \
    "
- Assumption: Exports run in the browser time zone." table
  _spec "$s" legacy "- Reads \`export.max_rows\`." "" numbered
  printf '# Spec Index\n' >"${s}/INDEX.md"
}

UNMARKED=INIT-1700000000-0400
MARKED=INIT-1700000000-0401
build_init "$UNMARKED" no
build_init "$MARKED" yes
SLUGS="five legacy one zero"

# ── 2. Byte identity without the marker ───────────────────────────────────────

echo "=== byte identity without the marker ==="

# baseline_lines — "<name>\t<rc>\t<sha256>" for every composed body.
baseline_lines() {
  local f rel out rc s
  while IFS= read -r f; do
    rel="${f#"${PLUGIN_ROOT}/"}"
    rc=0
    out=$(planner_ticket_body_compose "$f" "$CTX" 2>"${WORK}/compose.err") || rc=$?
    printf 'compose:%s\t%s\t%s\t%s\n' "$rel" "$rc" "$(printf '%s' "$out" | sha)" "$(sha <"${WORK}/compose.err")"
  done < <(find "${SCRIPT_DIR}/corpus" "${SCRIPT_DIR}/fixtures/business-framing" -name '*.md' ! -name INDEX.md \
    -path '*/specs/*' -o -path '*/business-framing/*.md' | LC_ALL=C sort -u)
  for s in $SLUGS; do
    rc=0
    out=$(planner_ticketgen_body "$UNMARKED" CRE-10 "$s" 2>/dev/null) || rc=$?
    printf 'ticketgen:%s\t%s\t%s\n' "$s" "$rc" "$(printf '%s' "$out" | sha)"
    rc=0
    out=$(planner_draft_readiness_compose "$UNMARKED" "$s" 2>/dev/null) || rc=$?
    printf 'draft:%s\t%s\t%s\n' "$s" "$rc" "$(printf '%s' "$out" | sha)"
  done
}

if [ "$CAPTURE" = baseline ]; then
  mkdir -p "$GOLD"
  baseline_lines >"${GOLD}/compose-baseline.tsv"
  echo "captured ${GOLD}/compose-baseline.tsv ($(wc -l <"${GOLD}/compose-baseline.tsv") lines)"
  exit 0
fi

baseline_lines >"${WORK}/baseline.now"
n=$(wc -l <"${GOLD}/compose-baseline.tsv" | tr -d ' ')
if cmp -s "${WORK}/baseline.now" "${GOLD}/compose-baseline.tsv"; then
  pass "every unmarked body matches the main baseline (${n} bodies)"
else
  fail "unmarked bodies match the main baseline" "$(diff "${GOLD}/compose-baseline.tsv" "${WORK}/baseline.now" | head -6)"
fi
check "the baseline composes real bodies (rc 0 rows)" \
  "$(awk -F'\t' '$2 == 0' "${GOLD}/compose-baseline.tsv" | wc -l | awk '{ print ($1 >= 20) }')" "1"

name="compose_with an empty block prints compose's bytes"
if need "$name" planner_ticket_body_compose_with; then
  diffs=0
  while IFS= read -r f; do
    a=$(planner_ticket_body_compose "$f" "$CTX" 2>/dev/null)
    b=$(planner_ticket_body_compose_with "$f" "$CTX" "" 2>/dev/null)
    [ "$a" = "$b" ] || diffs=$((diffs + 1))
  done < <(find "$(planner_initiative_dir "$UNMARKED")/artifacts/specs" "${SCRIPT_DIR}/corpus/s12-final" \
    -path '*/specs/*.md' ! -name INDEX.md | LC_ALL=C sort)
  check "$name" "$diffs" "0"
fi

# ── 1. Contract marker pair ───────────────────────────────────────────────────

echo "=== contract marker ==="

name="contract: unmarked initiative is not a contract initiative"
if need "$name" planner_decisions_contract_initiative planner_decisions_contract_mark; then
  if planner_decisions_contract_initiative "$UNMARKED"; then fail "$name" "rc 0"; else pass "$name"; fi
  planner_decisions_contract_initiative "$MARKED" && pass "contract: marked initiative is one" ||
    fail "contract: marked initiative is one" "rc 1"
  C=INIT-1700000000-0402
  planner_state_init "$C" "mark test" >/dev/null 2>&1
  planner_decisions_contract_mark "$C"
  planner_decisions_contract_mark "$C"
  check "contract: mark writes exactly one line" \
    "$(grep -c '|META|contract|start|decisions-section-v1$' "$(planner_state_log "$C")")" "1"
fi

# ── 3. Section rendering ──────────────────────────────────────────────────────

echo "=== section rendering ==="

name="section: zero decisions is the None bullet"
if need "$name" planner_decisions_section; then
  check "$name" "$(planner_decisions_section "$MARKED" zero)" \
    "$(printf '## Decisions\n\n- None — no recorded decision applies to this ticket.')"
fi

name="section: five decisions in status order"
if need "$name" planner_decisions_section; then
  sec=$(planner_decisions_section "$MARKED" five)
  check "$name" "$(sed -n 's/^- \([a-z]*\) — .*/\1/p' <<<"$sec" | paste -sd' ' -)" \
    "open assumed defaulted sourced confirmed"
  check "section: heading then a blank line" "$(sed -n '1,2p' <<<"$sec")" "$(printf '## Decisions\n')"
  check "section: confirmed bullet names the key and the owner" \
    "$(grep '^- confirmed' <<<"$sec")" \
    '- confirmed — Idle session timeout (`auth.session_idle_minutes`): 30 minutes, owner answer, round 2.'
  check "section: sourced bullet names the artifact" "$(grep '^- sourced' <<<"$sec")" \
    '- sourced — Payment retries (`payments.retry_attempts`): 3 attempts, quoted from architecture.md.'
  check "section: defaulted bullet" "$(grep '^- defaulted' <<<"$sec")" \
    "- defaulted — Export row limit (\`export.max_rows\`): 500, the planner's default."
  check "section: assumed bullet" "$(grep '^- assumed' <<<"$sec")" \
    '- assumed — "Exports run in the browser time zone.", chosen by the planner in review; not confirmed.'
  case "$(grep '^- open' <<<"$sec")" in
  '- open — Refund policy (`billing.refund_policy`): no decision yet'*) pass "section: open bullet" ;;
  *) fail "section: open bullet" "$(grep '^- open' <<<"$sec")" ;;
  esac
  if grep -qE '\| *[A-Za-z]+ *\||- \[[ xX]\]|Source:' <<<"$sec"; then
    fail "section: no table, checkbox or Source: token" "$sec"
  else
    pass "section: no table, checkbox or Source: token"
  fi
fi

name="section: unattributed decisions are in no ticket"
if need "$name" planner_decisions_section; then
  all=""
  for s in $SLUGS; do all+="$(planner_decisions_section "$MARKED" "$s")"$'\n'; done
  if grep -qE 'cache.ttl_minutes|Who approves refunds|Sign-off|exports\?' <<<"$all"; then fail "$name" "$all"; else pass "$name"; fi
fi

name="section: text is neutralised and cut at 300 characters"
if need "$name" planner_decisions_section; then
  N=INIT-1700000000-0403
  build_init "$N" yes
  nd="$(planner_initiative_dir "$N")/artifacts"
  long=$(printf 'word%.0s ' $(seq 1 90))
  printf -- '- Assumption: Keep <!-- hidden --> rows ```fenced``` with Source: none and %s\n' "$long" >"${WORK}/extra"
  awk -v f="${WORK}/extra" '{ print } /^- Assumption: The export keeps/ { while ((getline l < f) > 0) print l }' \
    "${nd}/specs/one.md" >"${WORK}/one.md" && mv "${WORK}/one.md" "${nd}/specs/one.md"
  sec=$(planner_decisions_section "$N" one)
  b=$(grep '^- assumed — "Keep' <<<"$sec")
  [ -n "$b" ] || fail "$name: bullet present" "$sec"
  bytes=$(printf '%s' "$b" | LC_ALL=C wc -c | tr -d ' ')
  [ "$bytes" -le 300 ] && pass "$name: at most 300 bytes ($bytes)" || fail "$name: length" "$bytes"
  case "$b" in *…) pass "$name: ends with …" ;; *) fail "$name: ends with …" "$b" ;; esac
  if grep -qE '<!--|-->|```|Source:' <<<"$b"; then fail "$name: neutralised" "$b"; else pass "$name: neutralised"; fi
  if iconv -f UTF-8 -t UTF-8 <<<"$b" >/dev/null 2>&1; then pass "$name: still valid UTF-8"; else
    fail "$name: still valid UTF-8" "$b"
  fi
fi

# ── 4. Placement and goldens ──────────────────────────────────────────────────

echo "=== placement and goldens ==="

# prev_heading <body> <heading> — the `## ` heading before <heading>, and the
# last non-blank line before it.
prev_heading() {
  awk -v h="$2" '
    /^(```|~~~)/ { fence = !fence }
    !fence && $0 == h { print last_h; print last_l; exit }
    !fence && /^## / { last_h = $0 }
    $0 !~ /^[[:space:]]*$/ { last_l = $0 }' <<<"$1"
}

name="marked TicketGen bodies"
if need "$name" planner_ticket_body_compose_with; then
  for s in $SLUGS; do
    body=$(planner_ticketgen_body "$MARKED" CRE-10 "$s" 2>"${WORK}/err") || {
      fail "$name: $s composes" "$(cat "${WORK}/err")"
      continue
    }
    if [ "$CAPTURE" = goldens ]; then
      printf '%s\n' "$body" >"${GOLD}/${s}.body.md"
      continue
    fi
    if cmp -s <(printf '%s\n' "$body") "${GOLD}/${s}.body.md"; then pass "$name: ${s} matches its golden"; else
      fail "$name: ${s} matches its golden" "$(diff "${GOLD}/${s}.body.md" <(printf '%s\n' "$body") | head -8)"
    fi
    check "$name: ${s} has one Decisions section" "$(grep -c '^## Decisions$' <<<"$body")" "1"
    check "$name: ${s} Decisions directly before Verification Plan" \
      "$(prev_heading "$body" '## Verification Plan' | head -1)" "## Decisions"
    check "$name: ${s} Planner Context last" "$(grep '^## ' <<<"$body" | tail -1)" "## Planner Context"
    unb=$(planner_ticketgen_body "$UNMARKED" CRE-10 "$s" 2>/dev/null | sed "s/${UNMARKED}/${MARKED}/")
    # Removing the section (heading to the blank line before Verification
    # Plan) gives the unmarked body back.
    stripped=$(awk '/^## Decisions$/ { skip = 1; next } skip && /^## / { skip = 0 } !skip' <<<"$body" | cat -s)
    check "$name: ${s} minus the section is the unmarked body" "$stripped" "$(cat -s <<<"$unb")"
  done
  legacy=$(planner_ticketgen_body "$MARKED" CRE-10 legacy 2>/dev/null)
  check "legacy table-less spec keeps its own Test Data Prerequisites" \
    "$(grep -c '^Five invoices exist for the finance account.$' <<<"$legacy")" "1"
fi

name="marked draft bodies carry the section too"
if need "$name" planner_ticket_body_compose_with; then
  for s in $SLUGS; do
    d=$(planner_draft_readiness_compose "$MARKED" "$s" 2>/dev/null)
    check "$name: ${s}" "$(grep -c '^## Decisions$' <<<"$d")" "1"
  done
fi

# ── 5. Marker-only guard ──────────────────────────────────────────────────────

echo "=== guard ==="

name="guard: a spec's own Decisions heading"
if need "$name" planner_ticket_body_compose_with; then
  G="${WORK}/guard"
  mkdir -p "$G"
  base="$(planner_initiative_dir "$MARKED")/artifacts/specs/zero.md"
  awk '{ print } /^Scheduled|^- Route/ && !done { print ""; print "## Decisions"; print ""; print "- ours"; done = 1 }' \
    "$base" >"${G}/own.md"
  awk '{ print } /^- Route/ && !done { print ""; print "### Decisions"; print ""; print "- ours"; done = 1 }' \
    "$base" >"${G}/h3.md"
  awk '{ print } /^- Route/ && !done { print ""; print "```"; print "## Decisions"; print "```"; done = 1 }' \
    "$base" >"${G}/fenced.md"
  blk=$'## Decisions\n\n- None — no recorded decision applies to this ticket.'
  for v in own h3 fenced; do
    rc=0
    planner_ticket_body_compose_with "${G}/${v}.md" "$CTX" "$blk" >/dev/null 2>"${WORK}/err" || rc=$?
    if [ "$rc" -ne 0 ] && grep -q "decisions" "${WORK}/err"; then pass "$name: ${v} refused with a block"; else
      fail "$name: ${v} refused with a block" "rc=$rc $(cat "${WORK}/err")"
    fi
  done
  rc=0
  out=$(planner_ticket_body_compose "${G}/own.md" "$CTX" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && grep -qx -- '- ours' <<<"$out"; then pass "$name: no block, the spec's section is kept as before"; else
    fail "$name: no block" "rc=$rc"
  fi
fi

# ── 6. Epic section ───────────────────────────────────────────────────────────

echo "=== epic section ==="

name="epic: unattributed decisions"
if need "$name" planner_decisions_epic_section; then
  ep=$(planner_decisions_epic_section "$MARKED")
  if [ "$CAPTURE" = goldens ]; then
    printf '%s\n' "$ep" >"${GOLD}/epic.md"
  else
    if cmp -s <(printf '%s\n' "$ep") "${GOLD}/epic.md"; then pass "$name: matches its golden"; else
      fail "$name: matches its golden" "$(diff "${GOLD}/epic.md" <(printf '%s\n' "$ep"))"
    fi
  fi
  check "$name: heading" "$(head -1 <<<"$ep")" "## Initiative decisions"
  check "$name: one ## line" "$(grep -c '^## ' <<<"$ep")" "1"
  check "$name: order" "$(sed -n 's/^- \([a-z]*\) — .*/\1/p' <<<"$ep" | paste -sd' ' -)" "open defaulted deferred"
  if grep -qiE 'branch directive|uat policy' <<<"$ep"; then fail "$name: no directive text" "$ep"; else
    pass "$name: no Branch Directive / UAT Policy text"
  fi
  E=INIT-1700000000-0404
  planner_state_init "$E" "empty" >/dev/null 2>&1
  printf '2026-12-01T00:00:00Z|META|contract|start|decisions-section-v1\n' >>"$(planner_state_log "$E")"
  rc=0
  out=$(planner_decisions_epic_section "$E") || rc=$?
  check "$name: absent when none, rc 0" "${rc}:${out}" "0:"
fi

# ── 7. Draft and TicketGen agree ──────────────────────────────────────────────

echo "=== draft / TicketGen equivalence ==="

name="equivalence under the marker"
if need "$name" planner_ticket_body_compose_with; then
  MAP="${WORK}/map.tsv"
  planner_draft_readiness_token_map "$MARKED" >"$MAP"
  for s in $SLUGS; do
    planner_ticketgen_body "$MARKED" CRE-10 "$s" >"${WORK}/tg.md" 2>/dev/null
    planner_draft_readiness_compose "$MARKED" "$s" >"${WORK}/dr.md" 2>/dev/null
    if planner_draft_readiness_equivalent "$MAP" "${WORK}/tg.md" "${WORK}/dr.md"; then
      pass "$name: ${s}"
    else
      fail "$name: ${s}" "not equivalent"
    fi
  done
fi

[ -n "$CAPTURE" ] && echo "captured goldens into ${GOLD}"
echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
