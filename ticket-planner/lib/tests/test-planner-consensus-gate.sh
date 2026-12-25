#!/usr/bin/env bash
# test-planner-consensus-gate.sh — Tests for planner-consensus-gate.sh
# (DET-PL-11: Consensus `Readiness: blocked` was never read, so a blocked
# plan went on to Crosscheck and, with --create, into Linear).
#
# Pinned here:
#   1. The Readiness parse: label and heading forms, bold/backticks/case,
#      fenced lines ignored, the closed value set, missing → rc 1, no file → rc 2.
#   2. The gate: rc 3 only for `blocked`; everything else proceeds (rc 0).
#   3. The describer names CONSENSUS_BLOCKED at position Crosscheck and the
#      block parses as a valid v2 human-hold; after the edit it no longer does.
#   4. planner-consensus-questions-stop: the marker, the sync and line state,
#      the stop, and (D6) the Consensus prompt rule — unmarked prompt pinned
#      to main's sha, marked prompt = unmarked + the block once, every other
#      phase prompt unchanged.
#
# Every case is guarded on the function it needs, so on a checkout without
# the lib this file prints FAIL lines and a non-zero summary.
#
# Run: bash ticket-planner/lib/tests/test-planner-consensus-gate.sh

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
CG_LIB="${LIB_DIR}/planner-consensus-gate.sh"
HOLD_PARSER="${LIB_DIR}/../../ticket-auto-pipeline/lib/human-hold-parse.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export REPOS_ROOT="${WORK}/repos"
mkdir -p "$REPOS_ROOT"
export CLAUDE_PLUGIN_ROOT
CLAUDE_PLUGIN_ROOT="$(cd "$LIB_DIR/.." && pwd)"

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-router.sh"
[ -f "$CG_LIB" ] && source "$CG_LIB"
source "${LIB_DIR}/planner-stop-describe.sh"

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

N=0
fresh() {
  N=$((N + 1))
  INIT="INIT-1700000000-$((5000 + N))"
  planner_state_init "$INIT" "classify client documents" >/dev/null
  IDIR=$(planner_initiative_dir "$INIT")
  CONS="${IDIR}/artifacts/consensus.md"
}

# readiness_case <name> <expected value|rc:N> — consensus.md from stdin
readiness_case() {
  local name="$1" want="$2" got rc=0
  fresh
  cat >"$CONS"
  need "$name" planner_consensus_readiness || return 0
  got=$(planner_consensus_readiness "$INIT") || rc=$?
  if [ "${want#rc:}" != "$want" ]; then
    [ "$rc" = "${want#rc:}" ] && pass "$name" || fail "$name" "rc=$rc got='$got'"
  else
    [ "$rc" = 0 ] && [ "$got" = "$want" ] && pass "$name" || fail "$name" "rc=$rc got='$got'"
  fi
}

echo "=== planner-consensus-gate tests ==="
echo "--- readiness parse ---"

readiness_case "bold label: **Readiness:** blocked" blocked <<'EOF'
# Consensus
**Readiness:** blocked — R1 unresolved
EOF
readiness_case "list label with em dash: - **Readiness** — blocked" blocked <<'EOF'
- **Findings Addressed** — 3 accepted
- **Readiness** — blocked: needs a data-owner decision
EOF
readiness_case "heading form, next non-blank line" blocked <<'EOF'
## Readiness

Blocked. The tenant-scoping finding has no safe resolution.
EOF
readiness_case "backticked, mixed case" blocked <<'EOF'
Readiness: `BLOCKED`
EOF
readiness_case "ready-for-spec" ready-for-spec <<'EOF'
## Readiness
**ready-for-spec** — all findings resolved
EOF
readiness_case "ready for spec (spaces)" ready-for-spec <<'EOF'
**Readiness:** Ready for spec
EOF
readiness_case "needs-further-discovery" needs-further-discovery <<'EOF'
**Readiness:** needs-further-discovery
EOF
readiness_case "fenced example ignored" ready-for-spec <<'EOF'
```
**Readiness:** blocked
```
**Readiness:** ready-for-spec
EOF
readiness_case "field missing → rc 1" rc:1 <<'EOF'
# Consensus
## Findings Addressed
- R1 accepted; nothing about readiness here, not even blocked.
EOF
readiness_case "value outside the set → rc 1" rc:1 <<'EOF'
**Readiness:** mostly fine
EOF
readiness_case "'blockedness' is not blocked" rc:1 <<'EOF'
**Readiness:** blockedness unclear
EOF
readiness_case "value on the heading line: ## Readiness: blocked" blocked <<'EOF'
# Consensus
## Readiness: blocked
R1 has no safe resolution.
EOF
readiness_case "value on the heading line, dash form" ready-for-spec <<'EOF'
### **Readiness** — ready-for-spec
EOF
readiness_case "a label line with an unknown value does not end the scan" blocked <<'EOF'
- Readiness-check passed for the three specs
**Readiness:** blocked — R1 unresolved
EOF
readiness_case "heading whose first line is the label line" blocked <<'EOF'
## Readiness

**Readiness:** blocked
EOF
readiness_case "the first line with a known value wins" ready-for-spec <<'EOF'
**Readiness:** mostly fine
**Readiness:** ready-for-spec
**Readiness:** blocked
EOF
readiness_case "a heading line whose value is outside the set is no field" rc:1 <<'EOF'
## Readiness: see below
Nothing here names one of the three values first.
EOF

fresh
if need "no consensus.md → rc 2" planner_consensus_readiness; then
  rc=0
  planner_consensus_readiness "$INIT" >/dev/null || rc=$?
  [ "$rc" = 2 ] && pass "no consensus.md → rc 2" || fail "no consensus.md → rc 2" "rc=$rc"
fi

echo "--- gate ---"
gate_case() {
  local name="$1" want="$2" rc=0
  fresh
  cat >"$CONS"
  need "$name" planner_consensus_gate || return 0
  planner_consensus_gate "$INIT" || rc=$?
  [ "$rc" = "$want" ] && pass "$name" || fail "$name" "rc=$rc"
}
gate_case "blocked → rc 3" 3 <<<'**Readiness:** blocked'
gate_case "ready-for-spec → rc 0" 0 <<<'**Readiness:** ready-for-spec'
gate_case "needs-further-discovery → rc 0 (proceeds as before)" 0 <<<'**Readiness:** needs-further-discovery'
gate_case "missing field → rc 0 (proceeds as before)" 0 <<<'# Consensus'
fresh
if need "gate: no consensus.md → rc 0" planner_consensus_gate; then
  rc=0
  planner_consensus_gate "$INIT" || rc=$?
  [ "$rc" = 0 ] && pass "gate: no consensus.md → rc 0" || fail "gate: no consensus.md → rc 0" "rc=$rc"
fi
# set -euo pipefail caller survives rc 3 when it captures it the SKILL way
fresh
echo '**Readiness:** blocked' >"$CONS"
out=$(bash -c 'set -euo pipefail; source "$1"; _cg_rc=0; planner_consensus_gate "$2" || _cg_rc=$?; echo "rc=$_cg_rc"' _ "$CG_LIB" "$INIT" 2>&1)
[ "$out" = "rc=3" ] && pass "strict-mode caller captures rc 3" || fail "strict-mode caller captures rc 3" "$out"

echo "--- describer ---"
fresh
for p in Appraisal Discovery Architecture Specify Review Consensus; do
  planner_state_write "$INIT" "$p" "run" "start" "fixture"
  planner_state_write "$INIT" "$p" "run" "done" "fixture"
done
printf '## Readiness\nblocked — R1 needs a decision\n' >"$CONS"
got=$(planner_stop_describe_json "$INIT" | jq -r '.reason')
[ "$got" = CONSENSUS_BLOCKED ] && pass "describer names CONSENSUS_BLOCKED at Crosscheck" ||
  fail "describer names CONSENSUS_BLOCKED at Crosscheck" "got '$got'"
planner_stop_describe "$INIT" >"${WORK}/cb.hold"
parsed=$(bash "$HOLD_PARSER" --phase PLANNER --return-file "${WORK}/cb.hold" 2>&1)
if [ "$(printf '%s' "$parsed" | jq -r '.parse_status' 2>/dev/null)" = ok ] &&
  [ "$(printf '%s' "$parsed" | jq -r '.reason')" = CONSENSUS_BLOCKED ] &&
  [ "$(printf '%s' "$parsed" | jq -r '.questions[0].binding')" = note ]; then
  pass "CONSENSUS_BLOCKED block parses as a valid v2 human-hold"
else
  fail "CONSENSUS_BLOCKED block parses as a valid v2 human-hold" "$parsed"
fi
printf -- '- Readiness-check passed\n## Readiness: blocked — R1 needs a decision\n' >"$CONS"
got=$(planner_consensus_halt_report "$INIT" "$IDIR" | sed -n '4p')
[ "$got" = "  blocked — r1 needs a decision" ] && pass "halt report quotes the line that holds the value" ||
  fail "halt report quotes the line that holds the value" "got '$got'"
printf '## Readiness\nready-for-spec\n' >"$CONS"
got=$(planner_stop_describe_json "$INIT" | jq -r '.reason')
[ "$got" != CONSENSUS_BLOCKED ] && pass "after the edit the describer no longer holds ($got)" ||
  fail "after the edit the describer no longer holds" "got '$got'"

echo "--- open questions: contract marker ---"
fresh
if need "consensus-questions marker" planner_consensus_questions_contract_mark planner_consensus_questions_contract_initiative; then
  rc=0
  planner_consensus_questions_contract_initiative "$INIT" || rc=$?
  [ "$rc" != 0 ] && pass "unmarked initiative → rc $rc" || fail "unmarked initiative" "rc=0"
  planner_consensus_questions_contract_mark "$INIT"
  planner_consensus_questions_contract_mark "$INIT"
  n=$(grep -c '|META|contract|start|consensus-questions-v1$' "$(planner_state_log "$INIT")")
  [ "$n" = 1 ] && pass "marker written once across two marks" || fail "marker written once" "n=$n"
  planner_consensus_questions_contract_initiative "$INIT" && pass "marked initiative → rc 0" ||
    fail "marked initiative → rc 0" "rc=$?"
fi

echo "--- open questions: typing (sync) ---"
# marked_case <name> — fresh marked initiative, consensus.md from stdin
marked() {
  fresh
  cat >"$CONS"
  planner_consensus_questions_contract_mark "$INIT"
}
# sync_case <name> <expected file> — consensus.md from stdin, synced, compared
sync_case() {
  local name="$1" want="$2" rc=0
  marked
  need "$name" planner_consensus_questions_sync || return 0
  planner_consensus_questions_sync "$INIT" || rc=$?
  if [ "$rc" = 0 ] && cmp -s "$CONS" "$want"; then
    pass "$name"
  else
    fail "$name" "rc=$rc; diff: $(diff "$want" "$CONS" | head -8 | tr '\n' ' ')"
  fi
}
SYNCW="${WORK}/sync-want"
mkdir -p "$SYNCW"

printf '## Open Questions\n\n- OPEN_QUESTION: May an article be published under the last sign-in? Plan default: yes. — Answer: PENDING\n' >"$SYNCW/1"
sync_case "untyped bullet becomes a question" "$SYNCW/1" <<'EOF'
## Open Questions

- May an article be published under the last sign-in? Plan default: yes.
EOF

cat >"$SYNCW/2" <<'EOF'
## Open Questions

None for the operator. Both decisions are answered.

- None.
- No open questions.
- n/a

## Readiness
ready-for-spec
EOF
sync_case "nothing to ask: prose, - None., - No open questions., - n/a untouched" "$SYNCW/2" <"$SYNCW/2"
fresh
cp "$SYNCW/2" "$CONS"
planner_consensus_questions_contract_mark "$INIT"
got=$(planner_consensus_questions_lines "$CONS" | grep -c .)
[ "$got" = 0 ] && pass "nothing to ask: no question open" || fail "nothing to ask: no question open" "got $got"
got=$(_planner_cq_awk filtered "$CONS" | grep -c .)
[ "$got" = 3 ] && pass "nothing to ask: three bullets filtered" || fail "nothing to ask: three bullets filtered" "got $got"

cat >"$SYNCW/3" <<'EOF'
## Open Questions

- CITED_ARTIFACT: `openapi.yml` — cited but not retrievable. Provide it, or confirm it should be synthesised. Answer: PENDING
- TESTDATA_CONFIRM: `article-api` a8c1d2e3 — every row says none. Answer: none
- Should we trust the line that quotes CITED_ARTIFACT: in passing?
EOF
sync_case "bash-owned and colliding lines untouched" "$SYNCW/3" <"$SYNCW/3"

printf '## Open Questions\r\n\r\n```\r\n- fenced bullet\r\n```\r\n- OPEN_QUESTION: Which store? continued here; Postgres — Answer: PENDING\r\n\r\n## Readiness\r\nready-for-spec\r\n' >"$SYNCW/4"
printf '## Open Questions\r\n\r\n```\r\n- fenced bullet\r\n```\r\n1. Which store?\r\n   continued here\r\n   - Postgres\r\n\r\n## Readiness\r\nready-for-spec\r\n' >"${WORK}/in4"
sync_case "fenced, nested and numbered items, CRLF kept" "$SYNCW/4" <"${WORK}/in4"

# Idempotent: the second run on its own output writes nothing (same inode, same bytes).
cat >"${WORK}/in5" <<'EOF'
# Consensus

## Open Questions

Preface prose stays.

- First | question with Answer: inside?
  wrapped line
* Second, hyphen form - Answer: keep
- OPEN_QUESTION: Already typed. Plan default: no. - Answer: keep

## Readiness
**Readiness:** ready-for-spec
EOF
marked <"${WORK}/in5"
if need "idempotent" planner_consensus_questions_sync; then
  planner_consensus_questions_sync "$INIT"
  first=$(cat "$CONS")
  ino1=$(ls -i "$CONS" | awk '{print $1}')
  planner_consensus_questions_sync "$INIT"
  ino2=$(ls -i "$CONS" | awk '{print $1}')
  [ "$first" = "$(cat "$CONS")" ] && [ "$ino1" = "$ino2" ] && pass "idempotent: second run writes nothing" ||
    fail "idempotent: second run writes nothing" "inode $ino1→$ino2"
  grep -qx -- '- OPEN_QUESTION: First question with inside? wrapped line — Answer: PENDING' "$CONS" &&
    pass "pipe and Answer: removed, continuation joined" || fail "pipe and Answer: removed" "$(cat "$CONS")"
  grep -qx -- '- OPEN_QUESTION: Already typed. Plan default: no. — Answer: keep' "$CONS" &&
    pass "typed line keeps its answer, delimiter normalised" || fail "typed line keeps its answer" "$(cat "$CONS")"
  grep -qx 'Preface prose stays.' "$CONS" && pass "prose line untouched" || fail "prose line untouched" "$(cat "$CONS")"
fi

fresh
cp "${WORK}/in5" "$CONS"
sha_before=$(sha256sum "$CONS" | cut -c1-64)
planner_consensus_questions_sync "$INIT"
[ "$(sha256sum "$CONS" | cut -c1-64)" = "$sha_before" ] && pass "unmarked initiative: sync changes nothing" ||
  fail "unmarked initiative: sync changes nothing" "file changed"

echo "--- open questions: line state ---"
# state_case <name> <n> <expected state> — consensus.md from stdin, read as is
state_case() {
  local name="$1" n="$2" want="$3" got
  fresh
  cat >"$CONS"
  need "$name" planner_consensus_questions_lines || return 0
  got=$(planner_consensus_questions_lines "$CONS" | awk -F'\t' -v n="$n" '$1 == n { print $3 }')
  [ "$got" = "$want" ] && pass "$name" || fail "$name" "got '$got'"
}
state_case "hand-typed hyphen: - Answer: keep → kept" 1 kept <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish under the last sign-in? Plan default: yes. - Answer: keep
EOF
state_case "invalid hand edit a | b → pending" 1 pending <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish under the last sign-in? Plan default: yes. — Answer: a | b
EOF
state_case "empty Answer: → pending" 1 pending <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish under the last sign-in? Plan default: yes. — Answer:
EOF
state_case "missing answer → pending" 1 pending <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish under the last sign-in? Plan default: yes.
EOF
state_case "keep with no plan default → pending" 1 pending <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish under the last sign-in? — Answer: keep
EOF
state_case "Keep. with round suffix → kept" 1 kept <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish under the last sign-in? Plan default: yes. — Answer: Keep. (round 2, client)
EOF
state_case "owner text → changed" 1 changed <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish under the last sign-in? Plan default: yes. — Answer: no, sign out the old tab (round 2, client)
EOF
state_case "owner text with Applied → applied" 1 applied <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish under the last sign-in? Plan default: yes. — Answer: no, sign out the old tab (round 2, client) — Applied: round 3, operator
EOF
long=$(printf 'x%.0s' $(seq 1 501))
state_case "answer over 500 characters → pending" 1 pending <<EOF
## Open Questions
- OPEN_QUESTION: Publish? Plan default: yes. — Answer: ${long}
EOF
state_case "answer of 500 characters (multibyte) → changed" 1 changed <<EOF
## Open Questions
- OPEN_QUESTION: Publish? Plan default: yes. — Answer: é${long:2}
EOF
state_case "answer holding Applied: → pending" 1 pending <<'EOF'
## Open Questions
- OPEN_QUESTION: Publish? Plan default: yes. — Answer: maybe Applied: later
EOF

fresh
cat >"$CONS" <<'EOF'
## Open Questions
- OPEN_QUESTION: First?  Plan default: yes. — Answer: PENDING
```
- OPEN_QUESTION: fenced, not counted — Answer: PENDING
```
- OPEN_QUESTION: Second? (**Plan default:** keep the draft) - Answer: keep
EOF
if need "lines format" planner_consensus_questions_lines; then
  out=$(planner_consensus_questions_lines "$CONS")
  h1=$(printf '%s' "First?" | sha256sum | cut -c1-8)
  [ "$(sed -n 1p <<<"$out")" = "$(printf '1\t%s\tpending\tyes.\tFirst?' "$h1")" ] &&
    pass "line 1: n, hash of text without default, state, default, text" || fail "lines format line 1" "$out"
  [ "$(sed -n 2p <<<"$out" | cut -f1,3,4,5)" = "$(printf '2\tkept\tkeep the draft\tSecond?')" ] &&
    pass "line 2: fenced line skipped, bold/parenthesised default read" || fail "lines format line 2" "$out"
  sed -i 's/Plan default: yes\./Plan default: yes, always./' "$CONS"
  [ "$(planner_consensus_questions_lines "$CONS" | sed -n 1p | cut -f2)" = "$h1" ] &&
    pass "rewording the default keeps the hash" || fail "rewording the default keeps the hash" "hash changed"
fi
rc=0
planner_consensus_questions_lines "${WORK}/no-such.md" >/dev/null || rc=$?
[ "$rc" = 2 ] && pass "lines: no file → rc 2" || fail "lines: no file → rc 2" "rc=$rc"

echo "--- open questions: offline count over the corpus (D8.1) ---"
# Every corpus consensus.md, copied (never written in place), marked and
# synced. Pinned per file: typed questions, typed with a plan default, bullets
# filtered as "nothing to ask". A change here is a change in what the stop
# would ask on real Consensus output — update handoff.md's table with it.
CORPUS="${SCRIPT_DIR}/corpus"
declare -A CQ_WANT=(
  ["s02-cited"]="1 0 0" ["s10-crosscheck"]="0 0 0" ["s11-final"]="1 0 0" ["s12-final"]="0 0 0"
  ["s13-final"]="1 0 0" ["s14-final"]="0 0 0" ["s15-final"]="4 0 0"
)
seen=0
for src in "$CORPUS"/*/consensus.md; do
  [ -f "$src" ] || continue
  snap=$(basename "$(dirname "$src")")
  seen=$((seen + 1))
  name="corpus ${snap}: typed/default/filtered"
  sha_src=$(sha256sum "$src" | cut -c1-64)
  fresh
  cp "$src" "$CONS"
  chmod u+w "$CONS"
  planner_consensus_questions_contract_mark "$INIT"
  filtered=$(_planner_cq_awk filtered "$CONS" | grep -c .)
  planner_consensus_questions_sync "$INIT"
  lines=$(planner_consensus_questions_lines "$CONS")
  typed=$(grep -c . <<<"$lines")
  withdef=$(awk -F'\t' '$4 != ""' <<<"$lines" | grep -c .)
  got="$typed $withdef $filtered"
  [ "$got" = "${CQ_WANT[$snap]:-unpinned}" ] && pass "$name = $got" || fail "$name" "got '$got', want '${CQ_WANT[$snap]:-unpinned}'"
  first=$(sha256sum "$CONS" | cut -c1-64)
  planner_consensus_questions_sync "$INIT"
  [ "$(sha256sum "$CONS" | cut -c1-64)" = "$first" ] || fail "corpus ${snap}: idempotent" "second sync changed the file"
  [ "$(sha256sum "$src" | cut -c1-64)" = "$sha_src" ] || fail "corpus ${snap}: corpus untouched" "corpus file changed"
done
[ "$seen" = "${#CQ_WANT[@]}" ] && pass "corpus: all ${seen} consensus.md files counted" ||
  fail "corpus: every consensus.md counted" "seen $seen, pinned ${#CQ_WANT[@]}"

echo "--- open questions: Crosscheck propagation with an answered line (2.5) ---"
# Crosscheck's propagation family reads any blank-line paragraph saying
# "accepted" as an accepted-finding block. An owner answer that says
# "accepted" and names two slugs must not raise a finding the untyped
# bullet did not raise.
fresh
PSPECS="${IDIR}/artifacts/specs"
mkdir -p "$PSPECS"
printf '# Article API\n## Description\nThe article API refuses a blank title with status 422 and keeps the draft.\n' >"$PSPECS/article-api.md"
printf '# Editor page\n## Description\nThe editor page shows the form and the list of drafts.\n' >"$PSPECS/editor-page.md"
cat >"$CONS" <<'EOF'
## Open Questions

- Should article-api and editor-page both refuse a blank title? Plan default: yes.
EOF
source "${LIB_DIR}/planner-crosscheck-propagation.sh"
before=$(planner_crosscheck_consensus_propagation "$CONS" "$PSPECS" 2>&1)
planner_consensus_questions_contract_mark "$INIT"
planner_consensus_questions_sync "$INIT"
sed -i 's/— Answer: PENDING$/— Answer: accepted, article-api and editor-page both refuse a blank title (round 1, client)/' "$CONS"
grep -q 'Answer: accepted, article-api' "$CONS" || fail "propagation fixture" "answer not written: $(cat "$CONS")"
after=$(planner_crosscheck_consensus_propagation "$CONS" "$PSPECS" 2>&1)
[ -z "$before" ] && [ "$after" = "$before" ] && pass "answer with 'accepted' and two slugs: no new propagation finding" ||
  fail "answer with 'accepted' and two slugs: no new propagation finding" "before='$before' after='$after'"

echo "--- open questions: marker at the first Consensus dispatch (D1) ---"

# phases_done <phase...> — a start and done line per phase, in order.
phases_done() {
  local ph
  for ph in "$@"; do
    planner_state_write "$INIT" "$ph" run start fixture
    planner_state_write "$INIT" "$ph" run done fixture
  done
}
# cq_marks — the consensus-questions-v1 marker count in INIT's state log.
cq_marks() { grep -c '|META|contract|start|consensus-questions-v1$' "$(planner_state_log "$INIT")" || true; }
# pre_in_shell <phase> [VAR=value...] — planner_dispatch_gate pre in a fresh
# bash with only the given variables added (the dispatch loop runs every
# step in its own process). Sets RC, OUT.
pre_in_shell() {
  local phase="$1"
  shift
  RC=0
  OUT=$(env -u PLANNER_CONSENSUS_QUESTION_STOP "$@" bash -c 'set -euo pipefail
    source "$1/planner-state.sh"; source "$1/planner-router.sh"
    planner_dispatch_gate pre "$2" "$3" "$(planner_initiative_dir "$2")"' _ "$LIB_DIR" "$INIT" "$phase" 2>&1) || RC=$?
}

fresh
phases_done Appraisal Discovery Architecture Specify Review
pre_in_shell Consensus PLANNER_CONSENSUS_QUESTION_STOP=true
[ "$RC" = 0 ] && [ "$(cq_marks)" = 1 ] && [ -z "$OUT" ] && ! grep -q '|Consensus|' "$(planner_state_log "$INIT")" &&
  pass "flag on: pre Consensus writes the marker once, before any Consensus line" ||
  fail "flag on: marker" "rc=$RC marks=$(cq_marks) out='$OUT'"
planner_state_write "$INIT" Consensus run start fixture
pre_in_shell Consensus PLANNER_CONSENSUS_QUESTION_STOP=true
[ "$RC" = 0 ] && [ "$(cq_marks)" = 1 ] &&
  pass "flag on: a retry after a crashed Consensus writes no second marker" ||
  fail "flag on: retry" "rc=$RC marks=$(cq_marks)"

fresh
phases_done Appraisal Discovery Architecture Specify Review
pre_in_shell Consensus
[ "$RC" = 0 ] && [ "$(cq_marks)" = 0 ] && ! grep -v 'test-data-source-v1$' "$(planner_state_log "$INIT")" | grep -q '|META|contract|' &&
  pass "flag unset: pre Consensus writes no META|contract line" ||
  fail "flag unset" "rc=$RC marks=$(cq_marks)"
for v in false 1 TRUE yes; do
  pre_in_shell Consensus "PLANNER_CONSENSUS_QUESTION_STOP=$v"
done
[ "$(cq_marks)" = 0 ] && pass "only the value 'true' turns the flag on" || fail "flag values" "marks=$(cq_marks)"
pre_in_shell Review PLANNER_CONSENSUS_QUESTION_STOP=true
[ "$(cq_marks)" = 0 ] && pass "flag on: another phase writes no marker" || fail "other phase" "marks=$(cq_marks)"

# Flag turned on after Consensus finished: no marker, no typing, no stop.
fresh
phases_done Appraisal Discovery Architecture Specify Review Consensus
printf '# Consensus\n\n## Readiness\nready-for-spec\n\n## Open Questions\n\n- Should the export include drafts? Plan default: no.\n' >"$CONS"
sha0=$(sha256sum "$CONS" | cut -c1-64)
pre_in_shell Consensus PLANNER_CONSENSUS_QUESTION_STOP=true
rc1=$RC
pre_in_shell Crosscheck PLANNER_CONSENSUS_QUESTION_STOP=true
[ "$rc1" = 0 ] && [ "$RC" = 0 ] && [ "$(cq_marks)" = 0 ] && [ -z "$OUT" ] &&
  [ "$(sha256sum "$CONS" | cut -c1-64)" = "$sha0" ] &&
  pass "flag on after Consensus finished: no marker, consensus.md untouched, Crosscheck proceeds" ||
  fail "flag on mid-run" "rc=$rc1/$RC marks=$(cq_marks) out='$OUT'"

# A failed mark is the router's error, naming this contract.
fresh
phases_done Appraisal Discovery Architecture Specify Review
RC=0
ERR=$(
  export PLANNER_CONSENSUS_QUESTION_STOP=true
  planner_consensus_questions_contract_mark() { return 1; }
  planner_dispatch_gate pre "$INIT" Consensus "$IDIR" 2>&1 >/dev/null
) || RC=$?
[ "$RC" = 1 ] && grep -qF "consensus-questions contracts" <<<"$ERR" &&
  pass "a failed consensus-questions mark: rc 1, the error names the contract" ||
  fail "failed mark" "rc=$RC err='$ERR'"

echo "--- open questions: the stop before Crosscheck (D3) ---"

# cq_init <readiness> — a marked initiative, Consensus done, consensus.md
# with the given Readiness and the Open Questions lines on stdin.
cq_init() {
  fresh
  planner_consensus_questions_contract_mark "$INIT"
  phases_done Appraisal Discovery Architecture Specify Review Consensus
  {
    printf '# Consensus\n\n## Readiness\n%s\n\n## Open Questions\n\n' "$1"
    cat
  } >"$CONS"
}
# gate <gate> <phase> — planner_dispatch_gate in a subshell; sets RC OUT ERR.
gate() {
  RC=0
  (planner_dispatch_gate "$1" "$INIT" "$2" "$IDIR") >"${WORK}/cq.out" 2>"${WORK}/cq.err" || RC=$?
  OUT=$(cat "${WORK}/cq.out")
  ERR=$(cat "${WORK}/cq.err")
}
log_lines() { wc -l <"$(planner_state_log "$INIT")"; }

cq_init ready-for-spec <<'CQ'
- OPEN_QUESTION: May an article be published under the last sign-in? Plan default: yes. — Answer: PENDING
CQ
n0=$(log_lines)
gate pre Crosscheck
[ "$RC" = 3 ] && grep -qF "Consensus left 1 question(s) for the owner open" <<<"$OUT" &&
  grep -qF "Question 1: May an article be published under the last sign-in?" <<<"$OUT" &&
  grep -qF "Plan default:  yes." <<<"$OUT" && grep -qF "$CONS" <<<"$OUT" &&
  grep -qF '"— Answer: keep"' <<<"$OUT" && grep -qF '"— Answer: <your answer>"' <<<"$OUT" &&
  grep -qF -- "--answers" <<<"$OUT" && grep -qF "consensus-answer:question:1" <<<"$OUT" &&
  grep -qF "Nothing was created in Linear" <<<"$OUT" &&
  pass "one pending line: pre Crosscheck prints the questions report, rc 3" ||
  fail "pending halts" "rc=$RC out='$OUT' err='$ERR'"
[ "$(log_lines)" = "$n0" ] && ! grep -q '|Crosscheck|\||EpicGen|' "$(planner_state_log "$INIT")" &&
  pass "the questions halt writes no state-log line and nothing toward Linear" ||
  fail "halt side effects" "$(tail -3 "$(planner_state_log "$INIT")")"

cq_init ready-for-spec <<'CQ'
- Which role may download the export?
CQ
gate pre Crosscheck
[ "$RC" = 3 ] && grep -qF "Plan default:  no plan default stated" <<<"$OUT" &&
  ! grep -qF '"— Answer: keep"' <<<"$OUT" && grep -qF 'OPEN_QUESTION: Which role may download the export? — Answer: PENDING' "$CONS" &&
  pass "an untyped bullet is typed by pre and halts; no default: no 'keep' edit offered" ||
  fail "untyped bullet halts" "rc=$RC out='$OUT'"

cq_init "blocked — R1 needs a decision." <<'CQ'
- OPEN_QUESTION: May an article be published under the last sign-in? Plan default: yes. — Answer: PENDING
CQ
gate pre Crosscheck
[ "$RC" = 3 ] && grep -qF "Readiness: blocked" <<<"$OUT" && ! grep -qF "Question 1" <<<"$OUT" &&
  pass "Readiness blocked wins over a pending question" ||
  fail "readiness wins" "rc=$RC out='$OUT'"

cq_init ready-for-spec <<'CQ'
- OPEN_QUESTION: May an article be published under the last sign-in? Plan default: yes. — Answer: keep (round 1, client)
- OPEN_QUESTION: Which secret policy applies in production? — Answer: rotate every 30 days (round 1, client)
CQ
gate pre Crosscheck
[ "$RC" = 3 ] && grep -qF "The owner's answer to question 2 differs from the plan." <<<"$OUT" &&
  grep -qF "Applied: <what changed>" <<<"$OUT" && grep -qF '"applied" through --answers' <<<"$OUT" &&
  ! grep -qF "question 1 differs" <<<"$OUT" && ! grep -qF "question(s) for the owner open" <<<"$OUT" &&
  pass "question 2 changed: the unapplied report names question 2, rc 3" ||
  fail "changed halts" "rc=$RC out='$OUT'"

cq_init ready-for-spec <<'CQ'
- OPEN_QUESTION: May an article be published under the last sign-in? Plan default: yes. — Answer: PENDING
- OPEN_QUESTION: Which secret policy applies in production? — Answer: rotate every 30 days (round 1, client)
CQ
gate consensus Crosscheck
[ "$RC" = 3 ] && grep -qF "question(s) for the owner open" <<<"$OUT" && ! grep -qF "differs from the plan" <<<"$OUT" &&
  pass "pending and changed together: the questions report comes first" ||
  fail "pending before changed" "rc=$RC out='$OUT'"

cq_init ready-for-spec <<'CQ'
- OPEN_QUESTION: May an article be published under the last sign-in? Plan default: yes. — Answer: keep (round 1, client)
- OPEN_QUESTION: Which secret policy applies in production? — Answer: rotate every 30 days (round 1, client) — Applied: round 2, operator
CQ
n0=$(log_lines)
gate pre Crosscheck
[ "$RC" = 0 ] && [ -z "$OUT" ] && [ -z "$ERR" ] &&
  pass "every line kept or applied: pre Crosscheck proceeds silently" ||
  fail "all answered proceeds" "rc=$RC out='$OUT' err='$ERR'"
gate consensus Crosscheck
[ "$RC" = 0 ] && [ "$(log_lines)" = "$n0" ] && pass "the consensus gate itself writes no state-log line" ||
  fail "gate log lines" "rc=$RC lines $n0 -> $(log_lines)"

cq_init ready-for-spec <<'CQ'
- OPEN_QUESTION: May an article be published under the last sign-in? Plan default: yes. — Answer: PENDING
CQ
rm -f "$CONS"
gate consensus Crosscheck
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "marked, no consensus.md: proceeds" || fail "no consensus.md" "rc=$RC out='$OUT'"
cq_init ready-for-spec </dev/null
gate consensus Crosscheck
[ "$RC" = 0 ] && [ -z "$OUT" ] && pass "marked, no OPEN_QUESTION line: proceeds" || fail "no questions" "rc=$RC out='$OUT'"
other_ok=1
for ph in Review Consensus EpicGen; do
  cq_init ready-for-spec <<'CQ'
- OPEN_QUESTION: Which secret policy applies in production? — Answer: PENDING
CQ
  gate consensus "$ph"
  [ "$RC" = 0 ] || other_ok=0
done
[ "$other_ok" = 1 ] && pass "the stop runs only at Crosscheck" || fail "stop at other phases" "rc=$RC at $ph"

echo "--- open questions: an unmarked initiative is unchanged (D1) ---"

fresh
phases_done Appraisal Discovery Architecture Specify Review Consensus
cat >"$CONS" <<'CQ'
# Consensus

## Readiness
ready-for-spec

## Open Questions

- May an article be published under the last sign-in? Plan default: yes.
* Which secret policy applies in production?
1. Should the calculator guide text move to later work?
CQ
sha0=$(sha256sum "$CONS" | cut -c1-64)
gate post Consensus
rc_post=$RC
sha1=$(sha256sum "$CONS" | cut -c1-64)
gate pre Crosscheck
rc_pre=$RC
sha2=$(sha256sum "$CONS" | cut -c1-64)
[ "$rc_post" = 0 ] && [ "$rc_pre" = 0 ] && [ -z "$OUT" ] && [ "$sha1" = "$sha0" ] && [ "$sha2" = "$sha0" ] &&
  pass "unmarked: consensus.md sha unchanged after post and pre, Crosscheck proceeds" ||
  fail "unmarked unchanged" "rc=$rc_post/$rc_pre out='$OUT' post=$sha1 pre=$sha2 want=$sha0"
n0=$(log_lines)
gate consensus Crosscheck
[ "$RC" = 0 ] && [ "$(log_lines)" = "$n0" ] && [ "$(cq_marks)" = 0 ] &&
  pass "unmarked: the gate writes no state-log line" ||
  fail "unmarked gate log" "rc=$RC lines $n0 -> $(log_lines)"

echo "--- open questions: the Consensus prompt rule (D6) ---"
# The Consensus prompt of an unmarked initiative as rendered on origin/main
# 88f5bb10 before slice 6 (git archive into a scratch dir, rendered by
# planner_prompt_for_phase for INIT-1700000000-9001 with idea "an idea" in a
# fresh REPOS_ROOT, plugin root and REPOS_ROOT replaced by placeholders).
CQ_PROMPT_MAIN_SHA="d3c2c9d93df5041150149abd87eea97b2ed3141b27c3e0085959bf6c15e6fde9"
source "${LIB_DIR}/planner-phase-prompts.sh"
planner_prompt_lib_root >/dev/null 2>&1
# cq_prompt <phase> — the phase prompt of $INIT, paths as placeholders, kept
# byte for byte (trailing newlines included) between an `rc=<n>|` prefix and
# a `|` suffix (strip both before comparing to text).
cq_prompt() {
  local p rc=0
  p=$(planner_prompt_for_phase "$1" "$INIT" "an idea" "$SD" 2>/dev/null && printf x) || rc=$?
  p="${p%x}"
  p="${p//$CLAUDE_PLUGIN_ROOT/<PLUGIN_ROOT>}"
  p="${p//$REPOS_ROOT/<REPOS_ROOT>}"
  printf 'rc=%s|%s|' "$rc" "$p"
}
INIT="INIT-1700000000-9001"
planner_state_init "$INIT" "an idea" >/dev/null 2>&1
SD="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT}"
if need "Consensus prompt rule" planner_consensus_questions_prompt_apply planner_consensus_questions_prompt_rule; then
  CQ_PHASES="Appraisal Discovery Architecture Specify Review Consensus Crosscheck EpicGen TicketGen Completed"
  declare -A cq_before=()
  for ph in $CQ_PHASES; do cq_before[$ph]=$(cq_prompt "$ph"); done
  unmarked="${cq_before[Consensus]#rc=0|}"
  unmarked="${unmarked%|}"
  got=$(printf '%s' "$unmarked" | sha256sum | cut -c1-64)
  [ "${cq_before[Consensus]:0:5}" = "rc=0|" ] && [ "$got" = "$CQ_PROMPT_MAIN_SHA" ] &&
    pass "unmarked: the Consensus prompt equals main's (sha pinned)" ||
    fail "unmarked Consensus prompt" "sha ${got}"
  direct=$(planner_prompt_consensus "$INIT" "an idea" "$SD" 2>/dev/null && printf x)
  direct="${direct%x}"
  direct="${direct//$CLAUDE_PLUGIN_ROOT/<PLUGIN_ROOT>}"
  direct="${direct//$REPOS_ROOT/<REPOS_ROOT>}"
  [ "$direct" = "$unmarked" ] && pass "unmarked: planner_prompt_for_phase is the prompt function's own output" ||
    fail "unmarked direct" "differs"
  [[ "$unmarked" != *"consensus-questions-v1"* ]] && pass "unmarked: no rule block" ||
    fail "unmarked: no rule block" "block present"

  planner_consensus_questions_contract_mark "$INIT"
  marked=$(cq_prompt Consensus)
  marked="${marked#rc=0|}"
  marked="${marked%|}"
  block="$(planner_consensus_questions_prompt_rule)"$'\n\n'
  rest="${marked#*"$block"}"
  if [[ "$marked" == *"$block"* ]] && [[ "$rest" != *"$block"* ]] &&
    [ "$(grep -c '^## Open Questions are the owner' <<<"$marked")" = 1 ]; then
    pass "marked: the Consensus prompt holds the block exactly once"
  else fail "marked: block once" "found $(grep -c '^## Open Questions are the owner' <<<"$marked") headings"; fi
  stripped="${marked%%"$block"*}${rest}"
  [ "$stripped" = "$unmarked" ] && pass "marked: with the block removed, it is the unmarked prompt" ||
    fail "marked: block removed" "differs"
  [[ "$marked" == *"$block## Cited artifacts the operator must answer for"* ]] &&
    pass "marked: the block sits directly before the cited-artifacts section" ||
    fail "marked: block position" "not before ## Cited artifacts"
  missing=""
  for frag in 'Plan default: <what the plan does now>.' '`LOCAL_URL`' '`UAT_POLICY`' 'branch to merge' \
    'A plain statement or assumption is not a question' 'With nothing to ask, write no bullet' 'answer `keep`'; do
    [[ "$block" == *"$frag"* ]] || missing="${missing} [$frag]"
  done
  [ -z "${missing:-}" ] && pass "rule block names plan default, operator prerequisites, statements, nothing-to-ask" ||
    fail "rule block wording" "missing${missing}"
  other_ok=1 bad=""
  for ph in $CQ_PHASES; do
    [ "$ph" = Consensus ] && continue
    [ "$(cq_prompt "$ph")" = "${cq_before[$ph]}" ] || {
      other_ok=0
      bad="$bad $ph"
    }
  done
  [ "$other_ok" = 1 ] && pass "marked: every other phase prompt (Specify, Crosscheck's error, …) is unchanged" ||
    fail "marked: other phases" "changed:$bad"

  # The filter itself: byte for byte outside a marked Consensus.
  in=$'## Constraints\n- x\n\n\n'
  out=$(printf '%s' "$in" | planner_consensus_questions_prompt_apply Specify "$INIT" && printf x)
  [ "${out%x}" = "$in" ] && pass "filter: another phase passes through, trailing newlines kept" ||
    fail "filter: other phase" "differs"
  fresh
  out=$(printf '%s' "$in" | planner_consensus_questions_prompt_apply Consensus "$INIT" && printf x)
  [ "${out%x}" = "$in" ] && pass "filter: an unmarked Consensus prompt passes through" ||
    fail "filter: unmarked" "differs"
  planner_consensus_questions_contract_mark "$INIT"
  out=$(printf '%s' "$in" | planner_consensus_questions_prompt_apply Consensus "$INIT" && printf x)
  [ "${out%x}" = "${block}${in}" ] && pass "filter: no cited heading → before ## Constraints, trailing newlines kept" ||
    fail "filter: Constraints anchor" "got [${out%x}]"
  in=$'```\n## Constraints\n```\nbody'
  out=$(printf '%s' "$in" | planner_consensus_questions_prompt_apply Consensus "$INIT" && printf x)
  [ "${out%x}" = "${in}"$'\n\n'"$(planner_consensus_questions_prompt_rule)" ] &&
    pass "filter: a fenced heading is no anchor; no anchor → appended" || fail "filter: fence" "got [${out%x}]"

  # A bullet in the rule's own shape types with its plan default.
  cat >"$CONS" <<'CQ'
# Consensus

## Open Questions

- Should a blank title be refused on save as well as on publish? Plan default: refuse on publish only.

## Readiness
ready-for-spec
CQ
  planner_consensus_questions_sync "$INIT" >/dev/null 2>&1
  line=$(planner_consensus_questions_lines "$CONS")
  [ "$(cut -f3 <<<"$line")" = pending ] && [ "$(cut -f4 <<<"$line")" = "refuse on publish only." ] &&
    pass "a bullet in the rule's shape types with its plan default" || fail "rule-shaped bullet" "[$line]"
fi

echo ""
echo "=== Results: ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
