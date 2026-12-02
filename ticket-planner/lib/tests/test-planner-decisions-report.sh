#!/usr/bin/env bash
# test-planner-decisions-report.sh — Tests for planner-decisions-report.sh and
# planner_specify_decisions_all (planner-decisions-report, slice B1a).
#
# Pinned here, one block per spec requirement:
#   1. planner_specify_decisions_all: the marker, answered and deferred forms,
#      same section and fence rules as the scan; the scan's output unchanged.
#   2. Read-only union: every record kind listed; the sha256 of every file of
#      the initiative (state.log included) unchanged; untyped Open Questions
#      typed only in a scratch copy; plain outcomes not listed; an unreadable
#      proposal.md is a warning plus `incomplete`, exit 0.
#   3. Decision statuses for every origin.
#   4. Attribution: specs csv, acs, `-` for no spec, synth specs never named,
#      and the stop describer's `used by` text still `a, b`.
#   5. Legacy initiatives: no `param:` rows, one note per format.
#   6. Output formats: TSV fields, --md, --json, exit codes, determinism.
#   7. mawk runs it, and gawk (when installed) prints the same bytes.
#
# Run: bash ticket-planner/lib/tests/test-planner-decisions-report.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DR_LIB="${LIB_DIR}/planner-decisions-report.sh"

WORK=$(mktemp -d)
trap 'chmod -R u+rwx "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"
export TMPDIR="${WORK}/tmp"
mkdir -p "$TMPDIR"

source "${LIB_DIR}/planner-state.sh"
[ -f "$DR_LIB" ] && source "$DR_LIB"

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

# new_init <id> [contract] — a fresh initiative; prints its artifacts dir.
new_init() {
  planner_state_init "$1" "decisions report test" >/dev/null 2>&1
  local d
  d="$(planner_initiative_dir "$1")/artifacts"
  mkdir -p "${d}/specs"
  if [ "${2:-}" = contract ]; then
    printf '%s|META|contract|start|specify-parameters-v1\n' "2026-12-01T00:00:00Z" >>"$(planner_state_log "$1")"
  fi
  printf '%s' "$d"
}

sha8() { printf '%s' "$1" | sha256sum | cut -c1-8; }
row() { printf '%s\n' "$OUT" | awk -F'\t' -v id="$1" '$1 == id'; }
field() { row "$1" | cut -f"$2"; }
tree_sha() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum); }

# ── 1. planner_specify_decisions_all ──────────────────────────────────────────

echo "=== planner_specify_decisions_all ==="

A=$(new_init INIT-1700000000-0001)
cat >"${A}/proposal.md" <<'EOF'
# Proposal

## Business Outcomes

### O1 — Accountants
**Outcome:** Accountants see the totals.

### O2 — Refunds
**Outcome:** Human decision (verbatim, round 2, client): "refund within 14 days"

### O3
**Outcome:** Deferred decision: who signs off on exports?

```
### O9
**Outcome:** Human decision (verbatim, round 1, client): "fenced"
```

### O4 — Approvals
**Outcome:** NEEDS_HUMAN_DECISION — which role approves?

### O5
**Outcome:** Human decision (verbatim, round 1, operator): "first"
**Outcome:** NEEDS_HUMAN_DECISION — second thoughts?

## Out of Scope

**Outcome:** Deferred decision: outside the section
EOF

name="all: forms, order, titles, fences and section"
if need "$name" planner_specify_decisions_all; then
  got=$(planner_specify_decisions_all INIT-1700000000-0001)
  want=$(printf '%s\n' \
    "$(printf 'O2\tanswered\t9\tHuman decision (verbatim, round 2, client): "refund within 14 days"\tRefunds')" \
    "$(printf 'O3\tdeferred\t12\twho signs off on exports?\t')" \
    "$(printf 'O4\tmarker\t20\twhich role approves?\tApprovals')" \
    "$(printf 'O5\tmarker\t24\tsecond thoughts?\t')")
  check "$name" "$got" "$want"
fi

name="all: the scan output is unchanged by the new records"
if need "$name" planner_specify_decisions_scan; then
  got=$(planner_specify_decisions_scan INIT-1700000000-0001 | cut -f1,3,4)
  check "$name" "$got" "$(printf 'O4\t20\twhich role approves?\nO5\t24\tsecond thoughts?')"
fi

name="all: the tripwire output is unchanged by the new records"
if need "$name" planner_specify_decisions_stray; then
  check "$name" "$(planner_specify_decisions_stray INIT-1700000000-0001)" ""
fi

name="all: no proposal prints nothing, rc 0"
if need "$name" planner_specify_decisions_all; then
  new_init INIT-1700000000-0002 >/dev/null
  rc=0
  got=$(planner_specify_decisions_all INIT-1700000000-0002) || rc=$?
  check "$name" "${rc}:${got}" "0:"
fi

# ── Fixture: one contract initiative with every record kind ───────────────────

FULL=INIT-1700000000-0100
F=$(new_init "$FULL" contract)
HDR='| Name | Key | Kind | Default | Value | Source |'
cat >"${F}/proposal.md" <<EOF
# Proposal

## Business Outcomes

### O1 — Totals
**Outcome:** Accountants see the totals.

### O2 — Refund window
**Outcome:** Human decision (verbatim, round 1, client): "yes"

### O3
**Outcome:** Deferred decision: who signs off on exports?

### O4
**Outcome:** NEEDS_HUMAN_DECISION — which role approves refunds?

## Parameters

${HDR}
|---|---|---|---|---|---|
| Idle session timeout | \`auth.session_idle_minutes\` | duration | 30 minutes | 30 minutes | human:r2:client |
| Payment retries | \`payments.retry_attempts\` | failure | — | 3 attempts | architecture:"retries 3 attempts with backoff" |
| Cache lifetime | \`cache.ttl_minutes\` | duration | 10 minutes | 10 minutes | discovery:"cache entries live for ten minutes" |
| Refund policy | \`billing.refund_policy\` | policy | — | NEEDS_HUMAN_DECISION — which refund policy? | — |
| Export row limit | \`export.max_rows\` | limit | 500 | 500 | default |

## Risks

None.
EOF
cat >"${F}/architecture.md" <<'EOF'
# Architecture

The payment client retries 3 attempts with backoff before giving up.
EOF
cat >"${F}/discovery.md" <<'EOF'
# Discovery

## Test Data Inventory

| Entity | Load via |
|---|---|
| invoice | factories |
EOF
mkdir -p "${F}/answers"
cat >"${F}/answers/round-2.json" <<'EOF'
{"round": 2, "answers": [{"binding": "specify-param:auth.session_idle_minutes", "role": "client", "value": "30 minutes"}]}
EOF

spec() { # spec <slug> <serves-json> <body>
  printf '# %s\n\n%s\n\n## Signals\n\n```json\n{"Kind": "business", "Serves": %s}\n```\n' "$1" "$3" "$2" \
    >"${F}/specs/$1.md"
}
spec a '["O2"]' "$(printf '%s\n' '## Technical Context' '' 'Uses `auth.session_idle_minutes` and `sample.csv`.' '' \
  '## Scope' '' '- Assumption: Admins	see | all rows.' '' '## Acceptance Criteria' '' \
  '- [ ] The session ends after 30 min of inactivity.' '- [ ] The list shows 20 rows.')"
spec b '["O4"]' "$(printf '%s\n' '## Technical Context' '' 'Reads `auth.session_idle_minutes`.' '' \
  '## Acceptance Criteria' '' '- [ ] The page loads.')"
spec dash '[]' "$(printf '%s\n' '## Acceptance Criteria' '' '- [ ] The dashboard shows 5 overdue invoices' '' \
  '## Verification Notes' '' '| Criterion | Role | Test data | Source | Expected | Verifiable |' \
  '|---|---|---|---|---|---|' '| The dashboard shows 5 overdue invoices | finance user | none | — | ok | yes |')"
spec dash3 '[]' "$(printf '%s\n' '## Acceptance Criteria' '' '- [ ] The dashboard shows 7 overdue invoices' '' \
  '## Verification Notes' '' '| Criterion | Role | Test data | Source | Expected | Verifiable |' \
  '|---|---|---|---|---|---|' '| The dashboard shows 7 overdue invoices | finance user | none | — | ok | yes |')"
# A synth-marked test-data spec naming the key: never attributed.
printf '# td\n\n%s\n\nSeeds `auth.session_idle_minutes`.\n\n## Scope\n\n- Assumption: never listed.\n' \
  '<!-- planner:testdata-synth v1 -->' >"${F}/specs/a-test-data.md"
printf '# Index\n\n`auth.session_idle_minutes`\n' >"${F}/specs/INDEX.md"

H_DASH=""
declare -f planner_testdata_confirm_hash >/dev/null &&
  H_DASH=$(planner_testdata_confirm_hash dash 'The dashboard shows 5 overdue invoices')
cat >"${F}/consensus.md" <<EOF
# Consensus

## Open Questions

- OPEN_QUESTION: Should exports include \`b\` drafts? Plan default: no — Answer: keep (round 1, client)
- OPEN_QUESTION: Which currency do refunds use? — Answer: PENDING
- OPEN_QUESTION: Who audits refunds? — Answer: The finance lead (round 3, client) — Applied: proposal.md
- Who approves refunds over the limit?
- CITED_ARTIFACT: \`sample.csv\` — cited but not retrievable. Provide it, or confirm it should be synthesised. Answer: exists: shared drive
- CITED_ARTIFACT: \`missing.pdf\` — cited but not retrievable. Provide it, or confirm it should be synthesised. Answer: PENDING

## Test Data Confirmations

- TESTDATA_CONFIRM: \`dash\` [${H_DASH}] — Answer: generate: 5 overdue invoices
- TESTDATA_CONFIRM: \`dash3\` [aaaaaaaa] — Answer: none
EOF
LOGF=$(planner_state_log "$FULL")
{
  printf '2026-12-01T00:00:01Z|Crosscheck|check|start|\n'
  printf '2026-12-01T00:00:02Z|META|crosscheck|fail|TEST_DATA_IMPLIED dash2.md [0123abcd] match="x" (strong)\n'
} >>"$LOGF"

# ── 2. Read-only union ────────────────────────────────────────────────────────

echo "=== read-only union ==="

name="report runs over the full fixture"
OUT=""
if need "$name" planner_decisions_report; then
  before=$(tree_sha "$(planner_initiative_dir "$FULL")")
  rc=0
  OUT=$(planner_decisions_report "$FULL" 2>"${WORK}/err.full") || rc=$?
  check "$name" "$rc" "0"
  after=$(tree_sha "$(planner_initiative_dir "$FULL")")
  check "nothing is written (sha of every file, state.log included)" "$after" "$before"
  check "every origin is listed, in origin order" \
    "$(printf '%s\n' "$OUT" | cut -f2 | uniq | paste -sd' ' -)" \
    "parameter outcome assumption question testdata cited"
  check "no scratch directory is left behind" "$(find "$TMPDIR" -mindepth 1 | wc -l | tr -d ' ')" "0"
  rc=0
  OUT2=$(planner_decisions_report "$FULL" 2>/dev/null) || rc=$?
  check "two runs print the same bytes" "$OUT2" "$OUT"
fi

check "plain outcomes are not decisions (no outcome:O1)" "$(row outcome:O1)" ""
check "answered outcome is listed" "$(field outcome:O2 3)" "confirmed"

name="untyped Open Questions are read, not typed (unmarked consensus)"
if need "$name" planner_decisions_report; then
  U=$(new_init INIT-1700000000-0200)
  printf '# Consensus\n\n## Open Questions\n\n- Which currency?\n- Who audits `x`?\n- Is the limit per day?\n\n## Readiness\n\nready-for-spec\n' \
    >"${U}/consensus.md"
  cp "${U}/consensus.md" "${WORK}/cons.before"
  got=$(planner_decisions_report INIT-1700000000-0200 2>/dev/null | cut -f1,3,4)
  check "$name" "$got" "$(printf 'question:u1\topen\t-\nquestion:u2\topen\t-\nquestion:u3\topen\t-')"
  if cmp -s "${U}/consensus.md" "${WORK}/cons.before"; then pass "consensus.md is byte-identical afterwards"; else
    fail "consensus.md is byte-identical afterwards" "changed"
  fi
fi

name="an unreadable proposal.md is a warning, exit 0, incomplete in JSON"
if need "$name" planner_decisions_report; then
  P=$(new_init INIT-1700000000-0300 contract)
  printf '# P\n\n## Business Outcomes\n\n### O1\n**Outcome:** NEEDS_HUMAN_DECISION — x?\n' >"${P}/proposal.md"
  chmod 000 "${P}/proposal.md"
  if [ -r "${P}/proposal.md" ]; then
    pass "$name (skipped: running as root)"
  else
    rc=0
    out=$(planner_decisions_report INIT-1700000000-0300 2>"${WORK}/err") || rc=$?
    check "$name: rc" "$rc" "0"
    check "$name: no rows" "$out" ""
    if grep -q 'proposal.md' "${WORK}/err"; then pass "$name: stderr names proposal.md"; else
      fail "$name: stderr names proposal.md" "$(cat "${WORK}/err")"
    fi
    j=$(planner_decisions_report INIT-1700000000-0300 --json 2>/dev/null)
    check "$name: incomplete" "$(jq -c .incomplete <<<"$j")" '["proposal.md"]'
  fi
  chmod 644 "${P}/proposal.md"
fi

# ── 3. Decision statuses ──────────────────────────────────────────────────────

echo "=== statuses ==="

check "answered parameter is confirmed" "$(field param:auth.session_idle_minutes 3)" "confirmed"
check "answered parameter names the owner and round 2" "$(field param:auth.session_idle_minutes 8)" "owner, round 2"
check "architecture quote is sourced" "$(field param:payments.retry_attempts 3)" "sourced"
check "architecture quote from-text" "$(field param:payments.retry_attempts 8)" "architecture.md quote"
check "failing quote on a tuning row is defaulted" "$(field param:cache.ttl_minutes 3)" "defaulted"
check "open parameter row is open, value empty" "$(field param:billing.refund_policy 3)|$(field param:billing.refund_policy 7)" "open|"
check "default source is defaulted" "$(field param:export.max_rows 3)|$(field param:export.max_rows 8)" "defaulted|planner default"
check "answered outcome value and from" "$(field outcome:O2 7)|$(field outcome:O2 8)|$(field outcome:O2 6)" "yes|owner, round 1|Refund window"
check "deferred outcome" "$(field outcome:O3 3)|$(field outcome:O3 6)" "deferred|who signs off on exports?"
check "marker outcome is open" "$(field outcome:O4 3)|$(field outcome:O4 6)" "open|which role approves refunds?"

AID=$(printf '%s\n' "$OUT" | awk -F'\t' '$2 == "assumption" { print $1 }')
check "assumption row: id, status, spec" "$(printf '%s\n' "$OUT" | awk -F'\t' '$2 == "assumption" { print $3 "|" $4 }')" "assumed|a"
check "assumption id hashes the normalised row text" "$AID" "assumption:a:$(sha8 'Admins see | all rows.')"

Q1=$(printf '%s\n' "$OUT" | awk -F'\t' '$1 ~ /^question:1-/')
check "kept plan default is confirmed" "$(cut -f3 <<<"$Q1")" "confirmed"
check "kept plan default value" "$(cut -f7 <<<"$Q1")" "plan default kept: no"
check "kept from-text" "$(cut -f8 <<<"$Q1")" "owner, round 1"
Q2=$(printf '%s\n' "$OUT" | awk -F'\t' '$1 ~ /^question:2-/')
check "pending OPEN_QUESTION is open" "$(cut -f3 <<<"$Q2")|$(cut -f7 <<<"$Q2")" "open|"
Q3=$(printf '%s\n' "$OUT" | awk -F'\t' '$1 ~ /^question:3-/')
check "applied answer is confirmed with its value" "$(cut -f3 <<<"$Q3")|$(cut -f7 <<<"$Q3")|$(cut -f8 <<<"$Q3")" \
  "confirmed|The finance lead|owner, round 3"
check "question id carries M5a's hash" "$(cut -f1 <<<"$Q2")" "question:2-$(sha8 'Which currency do refunds use?')"
check "untyped item is question:u1, open" "$(field question:u1 3)|$(field question:u1 6)" "open|Who approves refunds over the limit?"

check "test-data answer with the current hash is confirmed" "$(field testdata:dash 3)|$(field testdata:dash 7)" \
  "confirmed|generate: 5 overdue invoices"
check "stale test-data answer is open" "$(field testdata:dash3 3)|$(field testdata:dash3 8)" "open|answer for an earlier criterion"
check "pending TEST_DATA_IMPLIED is open" "$(field testdata:dash2 3)|$(field testdata:dash2 4)|$(field testdata:dash2 8)" \
  "open|-|no answer"
check "cited exists answer is confirmed" "$(field cited:1 3)|$(field cited:1 7)" "confirmed|exists: shared drive"
check "cited pending is open" "$(field cited:2 3)" "open"

# ── 4. Attribution ────────────────────────────────────────────────────────────

echo "=== attribution ==="

check "parameter used by two specs (synth and INDEX never)" "$(field param:auth.session_idle_minutes 4)" "a,b"
check "acs counts criteria with the same canonical literal" "$(field param:auth.session_idle_minutes 5)" "1"
check "acs is - for a value without a unit literal" "$(field param:export.max_rows 5)" "-"
check "acs is 0 when no named spec states it" "$(field param:payments.retry_attempts 5)" "0"
check "outcome attributed by Signals Serves" "$(field outcome:O2 4)|$(field outcome:O4 4)|$(field outcome:O3 4)" "a|b|-"
check "non-parameter rows print - for acs" "$(field outcome:O2 5)|$(field question:u1 5)" "-|-"
check "question names a spec in backticks" "$(cut -f4 <<<"$Q1")" "b"
check "unattributed question prints -" "$(field question:u1 4)" "-"
check "cited attributed by backticked name" "$(field cited:1 4)|$(field cited:2 4)" "a|-"
check "synth spec assumptions are not listed" "$(printf '%s\n' "$OUT" | grep -c 'never listed' || true)" "0"

name="specs list format and the describer"
if need "$name" planner_decisions_param_specs; then
  check "$name: report form" "$(planner_decisions_param_specs "$FULL" auth.session_idle_minutes)" "a,b"
  (
    source "${LIB_DIR}/planner-stop-describe.sh"
    check "$name: describer form" "$(_planner_stop_param_used_by "$FULL" auth.session_idle_minutes)" "a, b"
    check "$name: describer, no spec" "$(_planner_stop_param_used_by "$FULL" no.such_key)" ""
    echo "SUB $PASS $FAIL"
  ) >"${WORK}/sub.out"
  cat "${WORK}/sub.out" | grep -v '^SUB '
  read -r _ sp sf < <(grep '^SUB ' "${WORK}/sub.out")
  PASS=$sp
  FAIL=$sf
fi

# ── 5. Legacy initiatives ─────────────────────────────────────────────────────

echo "=== legacy ==="

name="unmarked initiative with a Parameters table"
if need "$name" planner_decisions_report; then
  L=$(new_init INIT-1700000000-0400)
  cp "${F}/proposal.md" "${L}/proposal.md"
  rc=0
  out=$(planner_decisions_report INIT-1700000000-0400 2>"${WORK}/err") || rc=$?
  check "$name: rc 0" "$rc" "0"
  check "$name: no param rows" "$(printf '%s\n' "$out" | grep -c '^param:' || true)" "0"
  check "$name: one note on stderr" "$(grep -c 'no specify-parameters-v1 marker' "${WORK}/err")" "1"
  md=$(planner_decisions_report INIT-1700000000-0400 --md 2>/dev/null)
  check "$name: --md note under the counts" "$(printf '%s\n' "$md" | grep -A1 '^Counts:' | tail -1)" \
    "Note: no specify-parameters-v1 marker: parameter rows not classified"
  j=$(planner_decisions_report INIT-1700000000-0400 --json 2>/dev/null)
  check "$name: --json notes" "$(jq -c .notes <<<"$j")" '["no specify-parameters-v1 marker: parameter rows not classified"]'
fi

check "a contract initiative prints no note" "$(grep -c specify-parameters-v1 "${WORK}/err.full" || true)" "0"

# ── 6. Output formats ─────────────────────────────────────────────────────────

echo "=== output formats ==="

name="every TSV line has exactly eight fields and no pipe"
bad=$(printf '%s\n' "$OUT" | awk -F'\t' 'NF != 8 || /\|/' | head -3)
check "$name" "$bad" ""

name="no decisions: empty TSV, zero counts, exit 0"
if need "$name" planner_decisions_report; then
  new_init INIT-1700000000-0500 contract >/dev/null
  rc=0
  out=$(planner_decisions_report INIT-1700000000-0500 2>/dev/null) || rc=$?
  check "$name: tsv" "${rc}:${out}" "0:"
  j=$(planner_decisions_report INIT-1700000000-0500 --json 2>/dev/null)
  check "$name: json counts" "$(jq -c .counts <<<"$j")" \
    '{"confirmed":0,"sourced":0,"defaulted":0,"assumed":0,"deferred":0,"open":0}'
  check "$name: json decisions" "$(jq -c '[.version, .initiative, .decisions, .notes, .incomplete]' <<<"$j")" \
    '[1,"INIT-1700000000-0500",[],[],[]]'
fi

name="--json mirrors the TSV"
if need "$name" planner_decisions_report; then
  j=$(planner_decisions_report "$FULL" --json 2>/dev/null)
  check "$name: one decision per row" "$(jq '.decisions | length' <<<"$j")" "$(printf '%s\n' "$OUT" | grep -c .)"
  check "$name: counts" "$(jq -c .counts <<<"$j")" \
    "$(printf '%s\n' "$OUT" | awk -F'\t' '{ c[$3]++ } END { printf "{\"confirmed\":%d,\"sourced\":%d,\"defaulted\":%d,\"assumed\":%d,\"deferred\":%d,\"open\":%d}", c["confirmed"], c["sourced"], c["defaulted"], c["assumed"], c["deferred"], c["open"] }')"
  check "$name: specs array and acs number" \
    "$(jq -c '.decisions[] | select(.id == "param:auth.session_idle_minutes") | [.specs, .acs, .from]' <<<"$j")" \
    '[["a","b"],1,"owner, round 2"]'
  check "$name: acs null and empty specs" "$(jq -c '.decisions[] | select(.id == "question:u1") | [.specs, .acs, .value]' <<<"$j")" \
    '[[],null,""]'
fi

name="--md: a table per status, open first, then the counts"
if need "$name" planner_decisions_report; then
  md=$(planner_decisions_report "$FULL" --md 2>/dev/null)
  check "$name: status order" "$(printf '%s\n' "$md" | sed -n 's/^### //p' | paste -sd' ' -)" \
    "open assumed defaulted deferred sourced confirmed"
  check "$name: counts line" "$(printf '%s\n' "$md" | grep '^Counts:')" \
    "Counts: $(printf '%s\n' "$OUT" | awk -F'\t' '{ c[$3]++ } END { printf "%d confirmed, %d sourced, %d defaulted, %d assumed, %d deferred, %d open", c["confirmed"], c["sourced"], c["defaulted"], c["assumed"], c["deferred"], c["open"] }')"
  check "$name: one table row per decision" "$(printf '%s\n' "$md" | grep -c '^| [a-z]*:')" "$(printf '%s\n' "$OUT" | grep -c .)"
fi

echo "=== exit codes and CLI ==="
rc=0
bash "$DR_LIB" >/dev/null 2>&1 || rc=$?
check "CLI: no argument is usage (2)" "$rc" "2"
rc=0
bash "$DR_LIB" "$FULL" --yaml >/dev/null 2>&1 || rc=$?
check "CLI: unknown format is usage (2)" "$rc" "2"
rc=0
bash "$DR_LIB" INIT-1700000000-9999 >/dev/null 2>&1 || rc=$?
check "CLI: unknown initiative (1)" "$rc" "1"
rc=0
bash "$DR_LIB" '../etc' >/dev/null 2>&1 || rc=$?
check "CLI: invalid initiative id (1)" "$rc" "1"
rc=0
cli=$(bash "$DR_LIB" "$FULL" 2>/dev/null) || rc=$?
check "CLI: same TSV as the function" "${rc}:${cli}" "0:${OUT}"

# ── 8. Corpus pins (slice B1b, design D9.1) ───────────────────────────────────
#
# The report over a copy of every lib/tests/corpus/s* snapshot: state.log to
# the initiative root, specs/ to artifacts/specs, consensus.md / discovery.md
# / proposal.md to artifacts/. Pinned per snapshot: rows, rows with no spec
# (`-`), the acs total, the legacy note (1 or 0) and rows per origin/status.
# No snapshot keeps a proposal.md, so no parameter or outcome row appears; the
# -draft snapshots hold only gate result blocks, so they list nothing. A
# corpus change that moves a count fails here: re-pin from the printed line.

echo "=== corpus pins ==="

CORPUS="${SCRIPT_DIR}/corpus"
PINS="${WORK}/corpus-pins.tsv"
cat >"$PINS" <<'EOF'
s01-run	0	0	0	1	-
s02-cited	3	3	0	1	cited/open=2 question/open=1
s02-run	0	0	0	1	-
s03-run	0	0	0	1	-
s04-draft	0	0	0	1	-
s04-run	0	0	0	1	-
s05-draft	0	0	0	1	-
s05-run	0	0	0	0	-
s05b-draft	0	0	0	1	-
s05b-run	0	0	0	0	-
s06-draft	0	0	0	1	-
s06-run	0	0	0	0	-
s07-draft	0	0	0	1	-
s07-run	0	0	0	0	-
s08-draft	0	0	0	1	-
s08-run	0	0	0	0	-
s09-draft	0	0	0	1	-
s09-run	0	0	0	0	-
s10-crosscheck	0	0	0	0	-
s10-run	0	0	0	0	-
s11-final	3	1	0	1	assumption/assumed=1 question/open=1 testdata/open=1
s12-final	2	0	0	1	assumption/assumed=2
s13-final	1	1	0	1	question/open=1
s14-final	1	0	0	1	assumption/assumed=1
s15-final	5	4	0	1	assumption/assumed=1 question/open=4
EOF

# corpus_stage <snap> — a copy of the snapshot as initiative INIT-corpus-<snap>.
corpus_stage() {
  local src="${CORPUS}/$1" d f
  d="${REPOS_ROOT}/.ticket-auto/initiatives/INIT-corpus-$1"
  rm -rf "$d"
  mkdir -p "${d}/artifacts"
  [ -f "${src}/state.log" ] && cp "${src}/state.log" "${d}/state.log"
  [ -d "${src}/specs" ] && cp -r "${src}/specs" "${d}/artifacts/specs"
  for f in consensus.md discovery.md proposal.md; do
    [ -f "${src}/${f}" ] && cp "${src}/${f}" "${d}/artifacts/${f}"
  done
  return 0
}

# corpus_line <snap> — the pin line the report gives for a staged snapshot.
corpus_line() {
  local tsv="${WORK}/corpus-$1.tsv" err="${WORK}/corpus-$1.err" legacy=0 kinds
  planner_decisions_report "INIT-corpus-$1" >"$tsv" 2>"$err" || {
    printf '%s\trc=%s\n' "$1" "$?"
    return 0
  }
  grep -qF "$PLANNER_DECISIONS_LEGACY_NOTE" "$err" && legacy=1
  kinds=$(awk -F'\t' '{ print $2 "/" $3 }' "$tsv" | LC_ALL=C sort | uniq -c |
    awk '{ printf "%s%s=%s", (NR > 1 ? " " : ""), $2, $1 }')
  awk -F'\t' -v s="$1" -v l="$legacy" -v k="${kinds:--}" '
    { n++; if ($4 == "-") u++; if ($5 ~ /^[0-9]+$/) a += $5 }
    END { printf "%s\t%d\t%d\t%d\t%s\t%s\n", s, n, u, a, l, k }' "$tsv"
}

name="corpus: every snapshot pinned, report unchanged"
if need "$name" planner_decisions_report && [ -d "$CORPUS" ]; then
  corpus_sha_before=$(tree_sha "$CORPUS")
  snaps=$(cd "$CORPUS" && for d in s*; do [ -d "$d" ] && printf '%s\n' "$d"; done | LC_ALL=C sort)
  check "$name: pin list = snapshot dirs" "$(cut -f1 "$PINS" | LC_ALL=C sort)" "$snaps"
  while IFS= read -r snap; do
    corpus_stage "$snap"
    got=$(corpus_line "$snap")
    check "corpus pin ${snap}" "$got" "$(awk -F'\t' -v s="$snap" '$1 == s' "$PINS")"
  done <<<"$snaps"
  check "corpus: totals rows/unattributed" \
    "$(awk -F'\t' '{ n += $2; u += $3 } END { print n "/" u }' "$PINS")" "15/9"
  corpus_init_sha=$(tree_sha "${REPOS_ROOT}/.ticket-auto/initiatives/INIT-corpus-s15-final")
  planner_decisions_report INIT-corpus-s15-final --json >/dev/null 2>&1
  check "corpus: the staged copy unchanged by the report" \
    "$(tree_sha "${REPOS_ROOT}/.ticket-auto/initiatives/INIT-corpus-s15-final")" "$corpus_init_sha"
  check "corpus: the committed corpus unchanged" "$(tree_sha "$CORPUS")" "$corpus_sha_before"
fi

# ── 7. Open Gaps label (planner-open-gap-overlap D8) ──────────────────────────
#
# A row planner_params_gap_overlap lists is labelled with its gap, for an
# initiative with both decisions-section-v1 and open-gap-overlap-v1. The
# opened case runs the real reader on a sealed intent (og-fixture.sh); the
# cap case stubs the reader, as test-planner-specify-params.sh does, so seven
# rows can overlap.

echo "=== open gap label ==="

# shellcheck source=fixtures/open-gap-overlap/og-fixture.sh
source "${SCRIPT_DIR}/fixtures/open-gap-overlap/og-fixture.sh"
# shellcheck source=decisions-section-fixture.sh
source "${SCRIPT_DIR}/decisions-section-fixture.sh"

# og_init <id> <decisions:yes|no> <gap:yes|no> — the recall proposal, every
# anchor verifying, the sealed intent attached, one spec naming both
# overlapping keys.
og_init() {
  planner_state_init "$1" "decisions report open gap" >/dev/null 2>&1
  og_proposal "$1"
  og_arch "$1"
  og_attach "$1" "$OG_INTENT"
  planner_state_write "$1" META contract start specify-parameters-v1 >/dev/null
  [ "$3" = no ] || planner_state_write "$1" META contract start open-gap-overlap-v1 >/dev/null
  [ "$2" = no ] || planner_decisions_contract_mark "$1" >/dev/null
  mkdir -p "$(planner_initiative_dir "$1")/artifacts/specs"
  _spec "$(planner_initiative_dir "$1")/artifacts/specs" og-a \
    'Paging (`list-invalid-paging`) and slugs (`slug-empty-title`).' "" table
}
# all_formats <id> — TSV, --md and --json of one initiative, one document.
all_formats() {
  planner_decisions_report "$1" 2>&1
  planner_decisions_report "$1" --md 2>&1
  planner_decisions_report "$1" --json 2>&1
}
# no_label <id> — all_formats with the overlap reader silenced, i.e. the
# report as it was before the label existed.
no_label() { (
  planner_params_gap_overlap() { :; }
  all_formats "$1"
); }
OGF() { printf '%s\n' "$OUT" | awk -F'\t' -v id="param:$1" '$1 == id { print $3 "|" $8 }'; }

OG_INTENT="${WORK}/og-intent.md"
if ! need "open gap label" planner_params_gap_overlap og_seal _spec; then
  :
elif ! og_seal "$OG_INTENT"; then
  fail "open gap label" "the fixture intent could not be sealed (grill-me lib missing?)"
else
  og_init INIT-1700000000-0700 yes yes
  OUT=$(planner_decisions_report INIT-1700000000-0700 2>/dev/null)
  check "opened row: open, from-text names the gap" "$(OGF slug-empty-title)" \
    "open|no answer (open gap: edge_cases)"
  check "second opened row: open, same gap" "$(OGF list-invalid-paging)" \
    "open|no answer (open gap: edge_cases)"
  check "non-overlapping architecture row keeps its anchor" "$(OGF auth.bcrypt_cost)" "sourced|architecture.md quote"
  check "discovery row untouched" "$(OGF ui.profile_articles)" "sourced|discovery.md quote"
  check "counts: the opened rows count as open" \
    "$(planner_decisions_report INIT-1700000000-0700 --json 2>/dev/null | jq -c '.counts | [.open, .defaulted]')" "[2,0]"

  name="answered overlap row is confirmed, never labelled"
  P="$(planner_initiative_dir INIT-1700000000-0700)/artifacts"
  mkdir -p "${P}/answers"
  printf '%s\n' '{"round": 1, "answers": [{"binding": "specify-param:slug-empty-title", "role": "client", "value": "rejected with the blank-title error"}]}' \
    >"${P}/answers/round-1.json"
  sed -i 's/| architecture:"Title that slugifies to an empty string" |$/| human:r1:client |/' "${P}/proposal.md"
  OUT=$(planner_decisions_report INIT-1700000000-0700 2>/dev/null)
  check "$name" "$(OGF slug-empty-title)|$(OGF list-invalid-paging)" \
    "confirmed|owner, round 1|open|no answer (open gap: edge_cases)"

  # Cap: seven must-ask architecture rows overlap; five are asked (open), two
  # are held back by PLANNER_GAP_OVERLAP_MAX (sourced before this change).
  og_init INIT-1700000000-0701 yes yes
  P="$(planner_initiative_dir INIT-1700000000-0701)/artifacts"
  : >"${P}/architecture.md"
  {
    printf '# Proposal\n\n## Parameters\n\n| Name | Key | Kind | Default | Value | Source |\n|------|-----|------|---------|-------|--------|\n'
    for k in "a:Kilo lima" "b:Delta foxtrot" "c:Delta foxtrot golf" "d:Lima mike" "e:Foxtrot hotel" \
      "f:Golf hotel delta" "g:Kilo mike"; do
      printf '| %s | `cap.%s` | policy | as written %s | as written %s | architecture:"the stated choice for row %s" |\n' \
        "${k#*:}" "${k%%:*}" "${k%%:*}" "${k%%:*}" "${k%%:*}"
      printf 'the stated choice for row %s\n' "${k%%:*}" >>"${P}/architecture.md"
    done
  } >"${P}/proposal.md"
  _spec "${P}/specs" og-a 'Rows `cap.a` and `cap.e`.' "" table
  capov() { (
    planner_intent_verified_copy() { return 0; }
    planner_intent_open_gaps() { printf 'edge_cases\tpartial\tdelta foxtrot golf hotel; kilo lima mike\n'; }
    "$@"
  ); }
  OUT=$(capov planner_decisions_report INIT-1700000000-0701 2>/dev/null)
  check "cap: asked rows are open with the gap" "$(OGF cap.a)|$(OGF cap.c)" \
    "open|no answer (open gap: edge_cases)|open|no answer (open gap: edge_cases)"
  check "cap: held-back rows are defaulted (open gap: <dimension>)" "$(OGF cap.e)|$(OGF cap.g)" \
    "defaulted|planner default (open gap: edge_cases)|defaulted|planner default (open gap: edge_cases)"
  check "cap: held-back row keeps its value" \
    "$(printf '%s\n' "$OUT" | awk -F'\t' '$1 == "param:cap.e" { print $7 }')" "as written e"
  check "cap: the held-back bullet names the gap" \
    "$(capov planner_decisions_section INIT-1700000000-0701 og-a | grep 'cap.e')" \
    "- defaulted — Foxtrot hotel (\`cap.e\`): as written e, the planner's default (open gap: edge_cases)."
  check "cap: the --md table names the gap" \
    "$(capov planner_decisions_report INIT-1700000000-0701 --md | grep -c 'planner default (open gap: edge_cases)')" "2"

  # The fallback asks the first five in table order (cap.a–cap.e), so
  # cap.f and cap.g are held back.
  name="unverified copy: the dimension prints as given"
  OUT=$( (
    planner_intent_verified_copy() {
      echo edited
      return 1
    }
    planner_decisions_report INIT-1700000000-0701 2>/dev/null
  ))
  check "$name" "$(OGF cap.a)|$(OGF cap.g)" \
    "open|no answer (open gap: (unverified))|defaulted|planner default (open gap: (unverified))"

  # Byte identity: either marker missing, the report equals the report with
  # the overlap reader silenced — the label code path changes nothing.
  og_init INIT-1700000000-0702 no yes
  OUT=$(planner_decisions_report INIT-1700000000-0702 2>/dev/null)
  check "no decisions-section-v1: opened row from-text unchanged" "$(OGF slug-empty-title)" "open|no answer"
  check "no decisions-section-v1: byte-identical in every format" \
    "$(all_formats INIT-1700000000-0702 | sha256sum)" "$(no_label INIT-1700000000-0702 | sha256sum)"
  og_init INIT-1700000000-0703 yes no
  OUT=$(planner_decisions_report INIT-1700000000-0703 2>/dev/null)
  check "no open-gap-overlap-v1: architecture rows stay sourced" "$(OGF slug-empty-title)" "sourced|architecture.md quote"
  check "no open-gap-overlap-v1: byte-identical in every format" \
    "$(all_formats INIT-1700000000-0703 | sha256sum)" "$(no_label INIT-1700000000-0703 | sha256sum)"
  check "no open-gap-overlap-v1: section byte-identical" \
    "$(planner_decisions_section INIT-1700000000-0703 og-a | sha256sum)" \
    "$( (
      planner_params_gap_overlap() { :; }
      planner_decisions_section INIT-1700000000-0703 og-a
    ) | sha256sum)"
fi

# ── 8. mawk and gawk ──────────────────────────────────────────────────────────

echo "=== mawk / gawk ==="

# run_with <awk> — the full report in a fresh shell whose `awk` is <awk>.
run_with() {
  local bin="${WORK}/bin-$1"
  mkdir -p "$bin"
  ln -sf "$(command -v "$1")" "${bin}/awk"
  PATH="${bin}:${PATH}" bash "$DR_LIB" "$FULL" --json 2>&1
}
if command -v mawk >/dev/null 2>&1; then
  m=$(run_with mawk)
  if jq -e . >/dev/null 2>&1 <<<"$m" && ! grep -qi 'mawk:' <<<"$m"; then pass "mawk runs the report"; else
    fail "mawk runs the report" "$(head -3 <<<"$m")"
  fi
  check "mawk output equals the default awk's" "$m" "$(bash "$DR_LIB" "$FULL" --json 2>&1)"
  if command -v gawk >/dev/null 2>&1; then
    check "gawk output equals mawk output" "$(run_with gawk)" "$m"
  else
    pass "gawk equality (skipped: gawk not installed)"
  fi
else
  pass "mawk (skipped: mawk not installed)"
fi

echo ""
echo "decisions report: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
