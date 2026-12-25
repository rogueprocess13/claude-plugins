#!/usr/bin/env bash
# test-reconcile-decide.sh — lib/reconcile-decide.sh (GitHub #599): an
# answer-only reconcile cycle must not hold the ticket for another approval.
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SKILL="$LIB_DIR/../skills/ticket-gate-reconcile/SKILL.md"
DECIDE="$LIB_DIR/reconcile-decide.sh"

PASS=0
FAIL=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

_check() {
  local name="$1" want="$2" got="$3"
  if [ "$got" = "$want" ]; then
    echo "PASS: $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $name — want [$want] got [$got]"
    FAIL=$((FAIL + 1))
  fi
}

_decide() { bash "$DECIDE" "$@" 2>/dev/null | tr '\n' ' ' | sed 's/ $//'; }

# notes.md after Step 6 struck every answered question (the #599 cycle 2).
cat >"$TMP/answered.md" <<'EOF'
## Open Questions
- ~~[needs-human] Keep the wider cancel rule? — RESOLVED: keep it~~
- [agent-resolvable] Which table? — `x.sql:3`

## Session Log
- [needs-human] not in the Open Questions section
EOF

cat >"$TMP/open.md" <<'EOF'
## Open Questions
- ~~[needs-human] Old one~~
- [needs-human] New question raised by the amendment
EOF

_check "answer-only comment, all questions struck -> clean-recorded" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=clean-recorded HOLD_REASON=" \
  "$(_decide --notes "$TMP/answered.md" --comments 1 --new-input 0)"

_check "new-input comment -> hold unprocessed_comments" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=unprocessed_comments" \
  "$(_decide --notes "$TMP/answered.md" --comments 2 --new-input 1)"

_check "new question after amendment -> hold unanswered_questions" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" \
  "$(_decide --notes "$TMP/open.md" --comments 1 --new-input 0)"

# The reapprove gate counts open questions with get_open_needs_human_count
# (notes-parse.sh). Reconcile must see the same lines: a question it does not
# count is never shown to the agent, and the gate then holds on it for good.
cat >"$TMP/loose.md" <<'EOF'
## Open Questions (4)
- **Q1:** [needs-human] Which tenant?
1. [needs-human] Which table?
* [needs-human] Which region?
  - [needs-human] Which currency?
- ~~[needs-human] Answered~~ yes
```
- [needs-human] inside a fence
```

## Session Log
- [needs-human] not in the section
EOF
_check "loose bullet shapes and a counted heading -> all four hold" \
  "OPEN_QUESTIONS=4 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" \
  "$(_decide --notes "$TMP/loose.md" --comments 0)"
_check "--list prints the same four lines" \
  "- **Q1:** [needs-human] Which tenant?|1. [needs-human] Which table?|* [needs-human] Which region?|  - [needs-human] Which currency?" \
  "$(bash "$DECIDE" --list "$TMP/loose.md" 2>/dev/null | paste -sd'|' -)"

# Parity over the shared table: for every row the tolerant counter, the
# reconcile count and the listed lines agree. A row with a code fence is the
# one exception: reconcile still counts a fenced `- [needs-human]` bullet
# under the exact heading, as it always did, so there it may count more and
# never fewer.
_parity_bad="" _parity_n=0
while IFS=$'\t' read -r _p_notes _; do
  _parity_n=$((_parity_n + 1))
  [ "$_parity_n" -gt 1 ] && [ -n "$_p_notes" ] || continue
  mkdir -p "$TMP/parity"
  printf '%b' "$_p_notes" >"$TMP/parity/notes.md"
  _p_want=$(bash -c 'source "$1" >/dev/null 2>&1; get_open_needs_human_count "$2"' _ "$LIB_DIR/notes-parse.sh" "$TMP/parity")
  _p_got=$(bash "$DECIDE" --notes "$TMP/parity/notes.md" --comments 0 2>/dev/null | sed -n 's/^OPEN_QUESTIONS=//p')
  _p_list=$(bash "$DECIDE" --list "$TMP/parity/notes.md" 2>/dev/null | grep -c '' || true)
  case "$_p_notes" in
  *'```'* | *'~~~'*) [ "$_p_got" = "$_p_list" ] && [ "$_p_got" -ge "$_p_want" ] && continue ;;
  esac
  [ "$_p_want" = "$_p_got" ] && [ "$_p_want" = "$_p_list" ] ||
    _parity_bad="${_parity_bad} line${_parity_n}:counter=${_p_want},decide=${_p_got},list=${_p_list}"
done <"$SCRIPT_DIR/fixtures/questions/cases.tsv"
_check "parity with get_open_needs_human_count over fixtures/questions/cases.tsv ($_parity_n lines)" "" "$_parity_bad"

cat >"$TMP/assumed.md" <<'EOF'
## Open Questions
- ~~[agent-assumed] Answered by a person~~ yes
- [agent-assumed] Which file? **Decision:** the footer. **Basis:** "a b c d e" (Scope). **AC change:** none
EOF

_check "open [agent-assumed] bullet -> hold unanswered_questions (slice A: strict)" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" \
  "$(_decide --notes "$TMP/assumed.md" --comments 1 --new-input 0)"

# Slice B: a ticket dir and its log. In effective mode `auto` a valid item
# does not hold; a demoted one does; any other mode holds on every item.
_rd_ticket() { # <autonomy line value or ""> <item>...
  local mode="$1"
  shift
  rm -rf "$TMP/t"
  mkdir -p "$TMP/t/T-1--lantern" "$TMP/t/logs"
  cp "$SCRIPT_DIR/fixtures/assumed/context.md" "$TMP/t/T-1--lantern/context.md"
  {
    printf '## Open Questions\n'
    printf '%s\n' "$@"
  } >"$TMP/t/T-1--lantern/notes.md"
  : >"$TMP/t/logs/T-1-pipeline.log"
  [ -z "$mode" ] || echo "2026-01-01T00:00:00Z|META|autonomy|info|$mode" >"$TMP/t/logs/T-1-pipeline.log"
}
_rd() { _decide --notes "$TMP/t/T-1--lantern/notes.md" --comments 1 --new-input 0 \
  --ticket-dir "$TMP/t/T-1--lantern" --log-file "$TMP/t/logs/T-1-pipeline.log" "$@"; }
_RD_VALID='- [agent-assumed] Which footer file? **Decision:** change the footer component only. **Basis:** "The lantern panel footer component and its test." (Scope). **AC change:** none'
_RD_BAD='- [agent-assumed] Who may save? **Decision:** relax the permission check on save. **Basis:** "The lantern panel footer component and its test." (Scope). **AC change:** none'

_rd_ticket auto "$_RD_VALID"
_check "auto, valid [agent-assumed] bullet -> clean-recorded" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=clean-recorded HOLD_REASON=" "$(_rd)"
_check "auto, --mode auto agrees -> clean-recorded" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=clean-recorded HOLD_REASON=" "$(_rd --mode auto)"
_check "auto log, --mode semi-auto -> hold" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd --mode semi-auto)"
_rd_ticket auto "$_RD_VALID" "$_RD_BAD" '- [needs-human] Which colour?'
_check "auto, a demoted bullet and a [needs-human] one hold" \
  "OPEN_QUESTIONS=2 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd)"
_rd_ticket auto "$_RD_VALID" "- ~~${_RD_BAD#- }~~"
_check "auto, the demoted bullet struck by a person's answer -> clean-recorded" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=clean-recorded HOLD_REASON=" "$(_rd)"
# Security review of slice B: the checker's own item list is the only
# source in auto mode. A tagged line the checker did not report (here a
# copy inside a fence it skips) keeps the strict count; a demoted item with
# another bullet marker holds next to a valid one.
_rd_ticket auto "$_RD_VALID" '```' "$_RD_VALID" '```'
_check "auto, a tagged line the checker did not report -> strict count" \
  "OPEN_QUESTIONS=2 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd)"
_rd_ticket auto "$_RD_VALID" "* ${_RD_BAD#- }"
_check "auto, a valid - item and a demoted * item -> hold" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd)"
_rd_ticket auto "$_RD_VALID" "  + ${_RD_VALID#- }"
_check "auto, valid items with any marker and indent -> clean-recorded" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=clean-recorded HOLD_REASON=" "$(_rd)"
# An item tagged outside the section is not the checker's: strict.
_rd_ticket auto "$_RD_VALID" '## Notes' "$_RD_VALID"
_check "auto, a tagged line outside Open Questions -> strict count" \
  "OPEN_QUESTIONS=2 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd)"
_rd_ticket auto "$_RD_VALID" '```'
_check "auto, an unclosed fence -> strict count" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd)"
_rd_ticket semi-auto "$_RD_VALID"
_check "semi-auto, valid bullet -> hold" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd)"
_rd_ticket "" "$_RD_VALID"
_check "no mode in the log (manual), valid bullet -> hold" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd)"
_rd_ticket auto "$_RD_VALID"
_check "auto, no --log-file -> hold" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" \
  "$(_decide --notes "$TMP/t/T-1--lantern/notes.md" --comments 1 --new-input 0 --ticket-dir "$TMP/t/T-1--lantern")"
rm -f "$TMP/t/T-1--lantern/context.md"
_check "auto, the check cannot read the ticket text -> hold" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" "$(_rd)"

# gate-reconcile-prep.sh lists the bullets for the agent: in auto mode a
# valid [agent-assumed] bullet is left out and a demoted one carries its
# reason; in semi-auto every bullet is listed as it is.
_rd_prep() { # <mode>
  local ws="$TMP/prep"
  rm -rf "$ws"
  mkdir -p "$ws/logs" "$ws/T-1--lantern" -m 700 "$ws/.scratch"
  cp "$SCRIPT_DIR/fixtures/assumed/context.md" "$ws/T-1--lantern/context.md"
  printf '## Complexity\n**Score:** simple\n\n## Open Questions\n%s\n%s\n- [needs-human] Which colour?\n' \
    "$_RD_VALID" "$_RD_BAD" >"$ws/T-1--lantern/notes.md"
  printf '1|META|schema|info|1\n1|META|autonomy|info|%s\n1|EXEC|create-artifact|done|simple-fix\n' "$1" >"$ws/logs/T-1-pipeline.log"
  echo '- [ ] fix' >"$ws/T-1--lantern/simple-fix.md"
  echo '[]' >"$ws/.comments.json"
  (cd "$ws" && env -u LINEAR_API_KEY -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR HOME="$ws" TICKET_TMP_DIR="$ws/.scratch" \
    bash "$LIB_DIR/gate-reconcile-prep.sh" T-1 --comments-file .comments.json 2>/dev/null) | sed -n '/^=== OPEN_QUESTIONS ===$/,$p'
}
_check "prep, auto: valid left out, demoted with its reason" \
  "$(printf '=== OPEN_QUESTIONS ===\n%s\n  (demoted: denied-topic)\n- [needs-human] Which colour?' "$_RD_BAD")" "$(_rd_prep auto)"
_check "prep, semi-auto: every bullet" \
  "$(printf '=== OPEN_QUESTIONS ===\n%s\n%s\n- [needs-human] Which colour?' "$_RD_VALID" "$_RD_BAD")" "$(_rd_prep semi-auto)"

_check "both -> combined reason" \
  "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions+unprocessed_comments" \
  "$(_decide --notes "$TMP/open.md" --comments 1 --new-input 1)"

_check "no comments, nothing open -> clean" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=clean HOLD_REASON=" \
  "$(_decide --notes "$TMP/answered.md" --comments 0)"

_check "--new-input omitted -> every comment counts as new input (safe default)" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=unprocessed_comments" \
  "$(_decide --notes "$TMP/answered.md" --comments 1)"

_check "new-input above the total raises the total, never lowers new-input -> hold" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=unprocessed_comments" \
  "$(_decide --notes "$TMP/answered.md" --comments 0 --new-input 1)"

_check "empty --new-input (unset NEW_INPUT_N) -> every comment is new input" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=unprocessed_comments" \
  "$(_decide --notes "$TMP/answered.md" --comments 1 --new-input "")"

# Unset COMMENTS_N reaches the script as an empty value: it must still print
# a decision Step 7 can route, and that decision must be hold.
_check "empty --comments (unset COMMENTS_N) -> hold reconcile_decide_error" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=reconcile_decide_error" \
  "$(_decide --notes "$TMP/answered.md" --comments "" --new-input "")"

_check "non-numeric count -> hold reconcile_decide_error" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=reconcile_decide_error" \
  "$(_decide --notes "$TMP/answered.md" --comments 1 --new-input x)"

_check "missing --comments -> hold reconcile_decide_error" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=reconcile_decide_error" \
  "$(_decide --notes "$TMP/answered.md")"

bash "$DECIDE" --notes "$TMP/answered.md" >/dev/null 2>&1
_check "missing --comments still exits 2" "2" "$?"

# A notes file that is not given, not there or not a file is a bad argument: the open questions are not known, so the decision is hold, never
# "0 open questions".
_check "notes file not there -> hold reconcile_decide_error" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=reconcile_decide_error" \
  "$(_decide --notes "$TMP/no-such-notes.md" --comments 0)"

bash "$DECIDE" --notes "$TMP/no-such-notes.md" --comments 0 >/dev/null 2>&1
_check "notes file not there exits 2" "2" "$?"

_check "no --notes -> hold reconcile_decide_error" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=reconcile_decide_error" \
  "$(_decide --comments 0)"

_check "notes file not there, answer-only comment -> hold, not clean-recorded" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=reconcile_decide_error" \
  "$(_decide --notes "$TMP/no-such-notes.md" --comments 1 --new-input 0)"

mkdir -p "$TMP/notes-dir.md"
_check "--notes names a folder -> hold reconcile_decide_error" \
  "OPEN_QUESTIONS=0 RECONCILE_DECISION=hold HOLD_REASON=reconcile_decide_error" \
  "$(_decide --notes "$TMP/notes-dir.md" --comments 0)"

if [ "$(id -u)" -ne 0 ]; then
  cp "$TMP/open.md" "$TMP/locked.md"
  chmod 000 "$TMP/locked.md"
  _check "notes file not readable -> hold (the count is never 0)" \
    "OPEN_QUESTIONS=1 RECONCILE_DECISION=hold HOLD_REASON=unanswered_questions" \
    "$(_decide --notes "$TMP/locked.md" --comments 0)"
  chmod 600 "$TMP/locked.md"
fi

if grep -q 'adds behaviour, a field, a role or an AC is new-input' "$SKILL"; then
  _check "SKILL.md: an answer that adds scope is new-input" ok ok
else
  _check "SKILL.md: an answer that adds scope is new-input" ok missing
fi

# The skill must route Step 7 through the script, not the old
# "any unprocessed comment holds" rule.
if grep -q 'reconcile-decide.sh' "$SKILL" && grep -q 'clean-recorded' "$SKILL" &&
  ! grep -q 'If `{UNPROCESSED_COMMENTS}` is non-empty → set `HOLD_REASON=unprocessed_comments`' "$SKILL"; then
  _check "SKILL.md decides the hold with reconcile-decide.sh" ok ok
else
  _check "SKILL.md decides the hold with reconcile-decide.sh" ok missing
fi

# #949: Step 8 passes Step 7's decision (clean or clean-recorded) to
# gate-reconcile-finish.sh, so a clean-recorded pass is logged as such even
# when its amend appended nothing.
_s8=$(awk '/^## Step 8 /{f=1} f' "$SKILL")
if grep -q 'gate-reconcile-finish.sh {TICKET-ID} {D}$' <<<"$_s8" && grep -q '`clean` or `clean-recorded`' <<<"$_s8" &&
  ! grep -q 'gate-reconcile-finish.sh {TICKET-ID} clean$' <<<"$_s8"; then
  _check "SKILL.md Step 8 passes the decision to finish" ok ok
else
  _check "SKILL.md Step 8 passes the decision to finish" ok missing
fi

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
