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

echo ""
echo "=== Results: ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
