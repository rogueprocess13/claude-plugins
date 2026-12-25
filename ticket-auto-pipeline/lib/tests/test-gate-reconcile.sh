#!/usr/bin/env bash
# test-gate-reconcile.sh — lib/gate-reconcile-prep.sh and
# lib/gate-reconcile-finish.sh (ticket-gate-reconcile Steps 1-4 and 7-8,
# skill-deterministic-extraction 6a).
#
# Parity oracle: the pre-extraction fences (main @ 267c17f) embedded below,
# placeholders filled, run in an identical workspace. The old fences never
# shared shell state with each other, so the oracle runs them in one shell
# (what the prose meant). Their bare `hb-wrap.sh` / `hb_init` calls resolved
# to nothing in a real agent shell (not on PATH, heartbeat.sh not sourced);
# the oracle puts lib/ on PATH and sources heartbeat.sh so the heartbeats
# the prose asked for are what the scripts are compared with. Comments come
# from a file on both sides (the old LINEAR_API_KEY / MCP fetch is network).
#
# Usage: bash test-gate-reconcile.sh
set -eo pipefail

GR_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GR_LIB_DIR="$(cd "$GR_TEST_DIR/.." && pwd)"
TID="T-3"

unset LOG_FILE TAP_LOG HB_LOG_FILE CLAUDE_LOG_FILE REPOS_ROOT FLEET_WORKER_PID FLEET_GENERATION LINEAR_API_KEY COMPLEXITY

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_same() {
  if [ "$2" = "$3" ]; then _ok "$1"; else
    _ko "$1"
    diff <(echo "$2") <(echo "$3") | sed 's/^/    /' || true
  fi
}

COMMENTS='[{"id":"a","body":"Plan\n<!-- ticket-auto:appraisal -->","createdAt":"2026-11-01T10:00:00Z","user":{"name":"bot"}},{"id":"b","body":"Use the v2 API","createdAt":"2026-11-02T10:00:00Z","user":{"name":"alice"}}]'

# $WS = tickets repo root. $1 = simple|openspec|missing-openspec.
_ws_new() {
  WS=$(mktemp -d)
  WS=$(cd "$WS" && pwd -P)
  mkdir -p "$WS/home/.claude/skills" "$WS/logs" "$WS/$TID--fix/artifacts" "$WS/bin"
  mkdir -m 700 "$WS/scratch"
  ln -s "$GR_LIB_DIR" "$WS/home/.claude/skills/lib"
  export HOME="$WS/home" TICKET_TMP_DIR="$WS/scratch"
  printf '#!/usr/bin/env bash\necho "flow.sh $*" >>"%s/flow-calls"\n' "$WS" >"$WS/bin/flow.sh"
  chmod +x "$WS/bin/flow.sh"
  export FLOW_RUN_FLOW_SH="$WS/bin/flow.sh"
  cat >"$WS/$TID--fix/notes.md" <<'EOF'
# Notes

## Complexity
**Score:** simple

## Open Questions
- [needs-human] Which API version?
- ~~[needs-human] Old one~~
- [agent-resolvable] path?

## Session Log
EOF
  echo "2026-11-01T09:00:00Z|APPRAISE|appraise|done|ok" >"$WS/logs/$TID-pipeline.log"
  case "${1:-simple}" in
  simple)
    echo "2026-11-01T09:01:00Z|EXEC|create-artifact|done|simple-fix" >>"$WS/logs/$TID-pipeline.log"
    touch "$WS/$TID--fix/simple-fix.md"
    ;;
  openspec)
    echo "2026-11-01T09:01:00Z|EXEC|create-artifact|done|openspec" >>"$WS/logs/$TID-pipeline.log"
    mkdir -p "$WS/openspec/changes/t-3-fix"
    echo "- [ ] task" >"$WS/openspec/changes/t-3-fix/tasks.md"
    ;;
  missing-openspec)
    echo "2026-11-01T09:01:00Z|EXEC|create-artifact|done|openspec" >>"$WS/logs/$TID-pipeline.log"
    mkdir -p "$WS/openspec/changes/t-33-other"
    echo "- [ ] other" >"$WS/openspec/changes/t-33-other/tasks.md"
    ;;
  esac
  echo "2026-10-30T00:00:00Z|GATE|reconcile|done|cycle#1 held: x" >>"$WS/logs/$TID-pipeline.log"
  echo "2026-10-30T00:00:01Z|GATE|reconcile|done|cycle#1 router echo" >>"$WS/logs/$TID-pipeline.log"
  printf '%s\n' "$COMMENTS" >"$WS/comments.json"
  printf 'desc\n## Acceptance Criteria\n1. works\n' >"$WS/$TID--fix/artifacts/tracker-description.md"
}
_ws_rm() { [ -n "${WS:-}" ] && rm -rf "$WS" 2>/dev/null || true; }
# The scripts warn once on stderr when no log-dir anchor exists
# (state-root-anchor legacy mode); the pre-extraction oracle never did.
_mask() { sed -e '/^log dir not anchored; using .* (legacy)$/d' -e "s|$WS|\$WS|g" -e 's/[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z/TS/g'; }
_logs() {
  _mask <"$WS/logs/$TID-pipeline.log"
  echo "--- hb"
  { _mask <"$WS/logs/$TID-heartbeat.log"; } 2>/dev/null || true
}
_reset_logs() { cp "$WS/logs/$TID-pipeline.log" "$WS/base.log"; }
_restore_logs() {
  cp "$WS/base.log" "$WS/logs/$TID-pipeline.log"
  rm -f "$WS/logs/$TID-heartbeat.log" "$WS/flow-calls"
}

# Steps 1-4 fences, main @ 267c17f ({TICKET-ID}=T-3), one shell. The comment
# fetch reads $WS/comments.json; Step 3 prints its reconcile output.
_old_prep() {
  (cd "$WS" && PATH="$GR_LIB_DIR:$PATH" bash -c '
set +eo pipefail
source ~/.claude/skills/lib/ticket-env.sh T-3
export TAP_LOG="$PWD/logs/T-3-pipeline.log"
export HB_LOG_FILE="$PWD/logs/T-3-heartbeat.log"
source ~/.claude/skills/lib/linear-api.sh
source ~/.claude/skills/lib/ticket-dir.sh
source ~/.claude/skills/lib/notes-parse.sh
set +eo pipefail
TICKET_DIR=$(resolve_ticket_dir "T-3" "." 2>/dev/null || echo ".")
NOTES_PATH="$TICKET_DIR/notes.md"
if [ -f "$NOTES_PATH" ]; then
  COMPLEXITY=$(get_complexity "$TICKET_DIR" 2>/dev/null || echo "$COMPLEXITY")
fi
ARTIFACT_TYPE=$(resolve_artifact_type "$TAP_LOG" "$NOTES_PATH")
ARTIFACT_TYPE="${ARTIFACT_TYPE:-simple-fix}"
PLAN_PATH=""
_plan_rc=0
_plan_out=$(resolve_plan_artifact "T-3" --root . --ticket-dir "$TICKET_DIR" --type "$ARTIFACT_TYPE") || _plan_rc=$?
[ "$_plan_rc" -eq 0 ] && eval "$_plan_out"
if [ "$ARTIFACT_TYPE" = "openspec" ]; then
  ARTIFACT_PATH="$PLAN_PATH"
  if [ "$_plan_rc" -ne 0 ] || [ ! -f "$ARTIFACT_PATH" ]; then
    bash ~/.claude/skills/lib/plog.sh GATE reconcile fail "openspec tasks.md for T-3 not found under $PWD/openspec/changes/ (resolver rc=$_plan_rc)"
    echo "ticket-gate-reconcile: no unique openspec change for T-3 under $PWD/openspec/changes/ — cannot amend the plan" >&2
    exit 1
  fi
else
  ARTIFACT_PATH="${PLAN_PATH:-$TICKET_DIR/simple-fix.md}"
fi
source ~/.claude/skills/lib/heartbeat.sh
set +eo pipefail
hb_init
hb-wrap.sh gate "reconcile" "info" "gate-reconcile agent starting" "{\"complexity\":\"$COMPLEXITY\"}"
RECONCILE_N=$(grep -o "^[^|]*|GATE|reconcile|done|cycle#[0-9]*" "$TAP_LOG" 2>/dev/null |
  sed "s/.*cycle#//" | sort -u | wc -l | tr -d " " || true)
RECONCILE_N=${RECONCILE_N:-0}
RECONCILE_N=$((RECONCILE_N + 1))
COMMENTS_JSON=$(cat comments.json)
COMMENTS_JSON=$(echo "$COMMENTS_JSON" | bash -c "source ~/.claude/skills/lib/linear-api.sh; normalize_comments")
RECONCILE_OUTPUT=$(echo "$COMMENTS_JSON" | bash ~/.claude/skills/lib/reconcile-comments.sh "T-3" "$TAP_LOG")
RAW_SECTION=$(sed -n "/^## Open Questions/,/^## /p" "$NOTES_PATH")
if echo "$RAW_SECTION" | grep "^## " >/dev/null; then
  RAW_SECTION=$(echo "$RAW_SECTION" | sed "/^## Open Questions$/!{/^## /q}")
fi
OPEN_QUESTIONS_LIST=$(echo "$RAW_SECTION" | grep "^\- \[needs-human\]" || true)
echo "TICKET_DIR=$TICKET_DIR"
echo "NOTES_PATH=$NOTES_PATH"
echo "ARTIFACT_TYPE=$ARTIFACT_TYPE"
echo "ARTIFACT_PATH=$ARTIFACT_PATH"
echo "COMPLEXITY=$COMPLEXITY"
echo "RECONCILE_N=$RECONCILE_N"
echo "TAP_LOG=$TAP_LOG"
echo "=== RECONCILE_OUTPUT ==="
echo "$RECONCILE_OUTPUT"
echo "=== OPEN_QUESTIONS ==="
echo "$OPEN_QUESTIONS_LIST"
')
}
_new_prep() { (cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-prep.sh" "$TID" --comments-file comments.json "$@"); }

echo "=== prep: parity with Steps 1-4 ==="
for c in simple openspec missing-openspec; do
  _ws_new "$c"
  _reset_logs
  orc=0
  old=$(_old_prep 2>/dev/null) || orc=$?
  OLD_LOGS=$(_logs)
  _restore_logs
  nrc=0
  new=$(_new_prep 2>/dev/null) || nrc=$?
  # The fetch record is new in the script (the next reconcile's boundary);
  # the pre-extraction steps wrote none.
  NEW_LOGS=$(_logs | sed '/|GATE|reconcile|info|fetched newest=/d')
  _same "$c: exit code" "$orc" "$nrc"
  _same "$c: printed values" "$(_mask <<<"$old" | sed '/^$/d')" "$(_mask <<<"$new" | sed '/^$/d')"
  _same "$c: pipeline + heartbeat logs" "$OLD_LOGS" "$NEW_LOGS"
  _ws_rm
done

_ws_new simple
out=$(_new_prep)
grep -qx 'RECONCILE_N=2' <<<"$out" && _ok "prep: cycle counts distinct numbers" || _ko "prep: cycle: $out"
grep -qx -- '- \[needs-human\] Which API version?' <<<"$out" && ! grep -q 'Old one\|agent-resolvable' <<<"$out" &&
  _ok "prep: only unstruck needs-human questions" || _ko "prep: questions: $out"
grep -q '^- 2026-11-02T10:00:00Z|alice|Use the v2 API\|alice' <<<"$out" && _ok "prep: unprocessed comment listed" || _ko "prep: comments: $out"
# Every fetch is recorded with the tracker's time of its newest comment, and
# the next reconcile starts after it only once this cycle has finished.
[ "$(grep -c '|GATE|reconcile|info|fetched newest=2026-11-02T10:00:00Z$' "$WS/logs/$TID-pipeline.log")" = 1 ] &&
  _ok "prep: the fetch is recorded with the newest comment's time" || _ko "prep: fetch record: $(cat "$WS/logs/$TID-pipeline.log")"
out3=$(_new_prep)
grep -q '|alice|' <<<"$out3" && _ok "prep: an unfinished cycle's comments are shown again" || _ko "prep: unfinished cycle: $out3"
# A run that died after its amend line and before its held or clean line:
# the comments are listed again and the cycle still ends in the hold.
echo "2026-11-02T10:30:00Z|GATE|reconcile|info|amended #1" >>"$WS/logs/$TID-pipeline.log"
out3=$(_new_prep)
_n3=$(grep -c '|alice|' <<<"$out3" || true)
_d3=$(bash "$GR_LIB_DIR/reconcile-decide.sh" --notes "$WS/$TID--fix/notes.md" --comments "$_n3" 2>/dev/null || true)
[ "$_n3" = 1 ] && grep -qx 'RECONCILE_DECISION=hold' <<<"$_d3" &&
  _ok "prep: a cycle that died after its amend line shows the comments again and holds" || _ko "prep: died after amend: n=$_n3 $_d3 / $out3"
sed -i '$d' "$WS/logs/$TID-pipeline.log"
echo "2026-11-02T11:00:00Z|GATE|reconcile|done|cycle#2 held: unprocessed_comments" >>"$WS/logs/$TID-pipeline.log"
out3=$(_new_prep)
grep -qx 'LAST_RECONCILE_AT: 2026-11-02T10:00:00Z' <<<"$out3" && ! grep -q '|alice|' <<<"$out3" &&
  _ok "prep: a finished cycle's fetch is the next boundary" || _ko "prep: finished cycle: $out3"
sed -i '$d' "$WS/logs/$TID-pipeline.log"
# The shapes the reapprove gate's counter reads are shown to the agent too.
sed -i 's/^## Open Questions$/## Open Questions (3)\n1. [needs-human] Which table?\n- **Q2:** [needs-human] Which tenant?/' "$WS/$TID--fix/notes.md"
out2=$(_new_prep)
grep -qx -- '1\. \[needs-human\] Which table?' <<<"$out2" && grep -qx -- '- \*\*Q2:\*\* \[needs-human\] Which tenant?' <<<"$out2" &&
  grep -qx -- '- \[needs-human\] Which API version?' <<<"$out2" && ! grep -q 'Old one\|agent-resolvable' <<<"$out2" &&
  _ok "prep: numbered and labelled needs-human questions are listed" || _ko "prep: loose shapes: $out2"
head -1 "$WS/logs/$TID-heartbeat.log" | grep -q '|META|schema|info|' && _ok "prep: heartbeat log initialised" || _ko "prep: hb_init"
rc=0
err=$(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-prep.sh" "$TID" 2>&1 >/dev/null) || rc=$?
_same "prep: no key and no --comments-file exits 4" 4 "$rc"
# #838 removed the Linear MCP fallback: the message must not point at it.
! grep -q 'mcp__linear-server' <<<"$err" && grep -q 'comments-file' <<<"$err" &&
  _ok "prep: exit-4 message names no MCP fallback" || _ko "prep: exit-4 message: $err"
rc=0
bash "$GR_LIB_DIR/gate-reconcile-prep.sh" >/dev/null 2>&1 || rc=$?
_same "prep: usage exits 2" 2 "$rc"
_ws_rm

# state-root-anchor: with a log-dir anchor, prep and finish read and write the
# anchored dir, not ./logs under the tickets repo root.
_ws_new simple
mkdir -p "$WS/root/.ticket-auto" "$WS/state"
mv "$WS/logs/$TID-pipeline.log" "$WS/state/"
printf '%s\n' "$WS/state" >"$WS/root/.ticket-auto/log-dir"
out=$(cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-prep.sh" "$TID" --comments-file comments.json 2>/dev/null) || true
grep -qx "TAP_LOG=$WS/state/$TID-pipeline.log" <<<"$out" && grep -qx 'RECONCILE_N=2' <<<"$out" &&
  [ -s "$WS/state/$TID-heartbeat.log" ] && [ ! -e "$WS/logs/$TID-heartbeat.log" ] &&
  _ok "prep: anchored log dir wins over ./logs" || _ko "prep: anchored: $out"
(cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" hold --reason open_questions >/dev/null 2>&1) || true
grep -q '|GATE|reconcile|done|cycle#2 held: open_questions' "$WS/state/$TID-pipeline.log" &&
  [ ! -e "$WS/logs/$TID-pipeline.log" ] &&
  _ok "finish: anchored log dir wins over ./logs" || _ko "finish: anchored"
_ws_rm

echo "=== finish: parity with Steps 7-8 ==="
# Step 7 held fences and Step 8 fences, main @ 267c17f, one shell.
_old_hold() {
  (cd "$WS" && PATH="$GR_LIB_DIR:$PATH" HB_LOG_FILE="$WS/logs/T-3-heartbeat.log" TAP_LOG="$WS/logs/T-3-pipeline.log" RECONCILE_N=2 HOLD_REASON=open_questions bash -c '
bash ~/.claude/skills/lib/flow-run.sh --log-file "$PWD/logs/T-3-pipeline.log" T-3 re-claim
bash ~/.claude/skills/lib/plog.sh GATE reconcile done "cycle#${RECONCILE_N} held: ${HOLD_REASON}"
hb-wrap.sh decision "reconcile-result" "fired" "held: ${HOLD_REASON}" "{\"cycle\":\"${RECONCILE_N}\",\"reason\":\"${HOLD_REASON}\"}"
') >/dev/null 2>&1
}
_old_clean() {
  (cd "$WS" && PATH="$GR_LIB_DIR:$PATH" HB_LOG_FILE="$WS/logs/T-3-heartbeat.log" TAP_LOG="$WS/logs/T-3-pipeline.log" TICKET_DIR="./T-3--fix" RECONCILE_N=2 bash -c '
bash ~/.claude/skills/lib/ac-drift.sh "$TICKET_DIR" --description-file "$TICKET_DIR/artifacts/tracker-description.md" --refresh --tag GATE --log-file "$TAP_LOG"
bash ~/.claude/skills/lib/plog.sh GATE reconcile done "clean"
hb-wrap.sh decision "reconcile-result" "fired" "clean pass — no open questions or new input" "{\"cycle\":\"${RECONCILE_N}\"}"
hb-wrap.sh gate "reconcile" "ok" "clean pass — proceeding to implement"
hb-wrap.sh gate "phase-transition" "ok" "GATE → IMPLEMENT"
')
}
_ws_new simple
printf '# Context\n\n## Acceptance Criteria\n1. works\n' >"$WS/$TID--fix/context.md"
_reset_logs
cp "$WS/$TID--fix/context.md" "$WS/ctx.bak"
_old_hold
OLD_LOGS=$(_logs)
OLD_FLOW=$(cat "$WS/flow-calls")
_restore_logs
(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" hold --reason open_questions >/dev/null 2>&1)
_same "hold: logs" "$OLD_LOGS" "$(_logs)"
_same "hold: re-claim fired" "$OLD_FLOW" "$(cat "$WS/flow-calls")"
_restore_logs
old=$(_old_clean 2>&1 || true)
OLD_LOGS=$(_logs)
OLD_CTX=$(cat "$WS/$TID--fix/context.md")
_restore_logs
cp "$WS/ctx.bak" "$WS/$TID--fix/context.md"
new=$(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" clean 2>&1)
_same "clean: logs" "$OLD_LOGS" "$(_logs)"
_same "clean: ac-drift output shown" "$(_mask <<<"$old")" "$(_mask <<<"$new")"
_same "clean: context.md refresh" "$OLD_CTX" "$(cat "$WS/$TID--fix/context.md")"

out=$(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" decide --comments 1 --new-input 0)
want=$(cd "$WS" && bash "$GR_LIB_DIR/reconcile-decide.sh" --notes "./$TID--fix/notes.md" --comments 1 --new-input 0)
_same "decide: reconcile-decide.sh output" "$want" "$(grep -v '^RECONCILE_N=' <<<"$out")"
grep -qx 'RECONCILE_N=2' <<<"$out" && _ok "decide: same cycle as prep" || _ko "decide: $out"
grep -q 'RECONCILE_DECISION=hold' <<<"$out" && _ok "decide: open question holds" || _ko "decide: $out"
_restore_logs
(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" decide --comments 1 --new-input 0 >/dev/null)
_same "decide: writes nothing" "$(_mask <"$WS/base.log")" "$(_mask <"$WS/logs/$TID-pipeline.log")"
rc=0
(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" hold >/dev/null 2>&1) || rc=$?
_same "finish: hold without --reason exits 2" 2 "$rc"
_ws_rm

# ── amend (#920): the approver's answers are recorded in the one shape the
# plan binding accepts, so a person's approval still holds; any other edit
# to the approved plan still needs a new approval.
_amend_ws() {
  _ws_new "$1"
  mkdir -p "$WS/root"
  (
    unset CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION
    cd "$WS" && export REPOS_ROOT="$WS/root" &&
      source "$GR_LIB_DIR/manifest-write.sh" && source "$GR_LIB_DIR/plan-binding.sh" &&
      ensure_ticket_manifest "$TID" >/dev/null &&
      set_ticket_approval "$TID" true human >/dev/null &&
      set_ticket_approved_plan "$TID" "$(plan_binding_compute "$TID")" >/dev/null
  )
}
# _gr_lines — the log's GATE|reconcile lines, timestamp dropped.
_gr_lines() { grep '^[^|]*|GATE|reconcile|' "$WS/logs/$TID-pipeline.log" 2>/dev/null | cut -d'|' -f2-; }
_amend() { (cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" amend --body-file "$@" 2>&1); }
_binding() { (cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/plan-binding.sh" check "$TID" 2>&1 | head -1); }

for kind in simple openspec; do
  _amend_ws "$kind"
  case "$kind" in
  simple) plan="$WS/$TID--fix/simple-fix.md" ;;
  openspec) plan="$WS/openspec/changes/t-3-fix/tasks.md" ;;
  esac
  [ "$(_binding)" = "PLAN_BINDING=match" ] && _ok "amend/$kind: approved plan binds" || _ko "amend/$kind: setup $(_binding)"
  # An answer pasted from a tracker comment, CRLF line endings included.
  printf 'Approver answers:\r\n- Which API version? v2\r\n' >"$WS/answers.md"
  out=$(_amend "$WS/answers.md")
  if grep -qx 'AMEND=appended' <<<"$out" && grep -qx 'PLAN_BINDING=appended' <<<"$out" &&
    grep -qx '## Amendment #2' "$plan" && ! grep -q $'\r' "$plan" &&
    [ "$(_binding)" = "PLAN_BINDING=appended" ]; then
    _ok "amend/$kind: recording the approver's answers keeps the approval"
  else
    _ko "amend/$kind: answers broke the binding: $out / $(_binding)"
  fi
  out=$(_amend "$WS/answers.md")
  [ "$(grep -c '^## Amendment #2' "$plan")" = 1 ] && grep -qx 'AMEND=already' <<<"$out" &&
    _ok "amend/$kind: a re-run appends nothing" || _ko "amend/$kind: re-run: $out"
  # human-cost-evidence D5: an append is logged once, a no-op re-run is not;
  # the clean pass of that cycle says answers were recorded, the next does not.
  _same "amend/$kind: one amended line for the append, none for the re-run" \
    "GATE|reconcile|info|amended #2" "$(_gr_lines | grep '|info|' || true)"
  (cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" clean >/dev/null 2>&1)
  _same "amend/$kind: the clean pass after an amendment says answers were recorded" \
    "GATE|reconcile|done|clean — answers recorded" "$(_gr_lines | tail -1)"
  (cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" clean >/dev/null 2>&1)
  _same "amend/$kind: a later clean pass with nothing recorded logs exactly clean" \
    "GATE|reconcile|done|clean" "$(_gr_lines | tail -1)"
  # Any other edit to the approved plan still needs a person.
  printf 'rewritten\n' >"$plan.new" && cat "$plan" >>"$plan.new" && mv "$plan.new" "$plan"
  out=$(_amend "$WS/answers.md")
  if grep -qx 'PLAN_BINDING=changed' <<<"$out" && [ "$(_binding)" = "PLAN_BINDING=changed" ] &&
    grep -q '|META|plan-binding|warn|RECONCILE_PLAN_EDITED — the plan changed after a person approved it' "$WS/logs/$TID-pipeline.log"; then
    _ok "amend/$kind: an in-place plan edit still needs re-approval"
  else
    _ko "amend/$kind: in-place edit not caught: $out / $(_binding)"
  fi
  _ws_rm
done

_amend_ws simple
printf 'hidden \xe2\x80\x8b mark\n' >"$WS/bad.md"
cp "$WS/$TID--fix/simple-fix.md" "$WS/before"
rc=0
(cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" amend --body-file "$WS/bad.md" >/dev/null 2>&1) || rc=$?
[ "$rc" = 3 ] && cmp -s "$WS/before" "$WS/$TID--fix/simple-fix.md" &&
  _ok "amend: text that is not plain is refused, plan untouched" || _ko "amend: not-plain rc=$rc"
_same "amend: a refused amendment logs no amended line" "" "$(_gr_lines | grep '|info|amended' || true)"
# clean-recorded says it outright (reconcile-decide.sh's decision), with no
# amendment in this cycle; routing readers match the `clean` prefix.
(cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" clean-recorded >/dev/null 2>&1)
_same "clean-recorded: logs clean — answers recorded" \
  "GATE|reconcile|done|clean — answers recorded" "$(_gr_lines | tail -1)"
grep -qE '\|GATE\|(gate\|done\||reconcile\|done\|clean)' "$WS/logs/$TID-pipeline.log" &&
  _ok "clean-recorded: matches the resume router's clean prefix" || _ko "clean-recorded: prefix"
_same "clean-recorded: same three heartbeats as clean" 3 \
  "$(grep -c 'clean pass\|GATE → IMPLEMENT' "$WS/logs/$TID-heartbeat.log" 2>/dev/null || true)"
rc=0
(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" clean-recorded extra >/dev/null 2>&1) || rc=$?
_same "clean-recorded with an argument exits 2" 2 "$rc"
rc=0
(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" amend >/dev/null 2>&1) || rc=$?
_same "amend without --body-file exits 2" 2 "$rc"
_ws_rm

# ── #946: a clean pass writes no cycle#N line, so the next cycle's answers
# must get a new amendment number, not AMEND=already. The workspace log has
# one held cycle (cycle#1), so this cycle is #2.
_amend_ws simple
plan="$WS/$TID--fix/simple-fix.md"
_clean() { (cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" clean >/dev/null 2>&1); }
printf 'First answers: v2\n' >"$WS/a1.md"
printf 'Second answers: use the batch endpoint\n' >"$WS/a2.md"
out1=$(_amend "$WS/a1.md")
_clean
out2=$(_amend "$WS/a2.md")
if grep -qx 'AMEND=appended' <<<"$out1" && grep -qx 'AMEND=appended' <<<"$out2" &&
  grep -qx '## Amendment #2' "$plan" && grep -qx '## Amendment #3' "$plan" &&
  grep -qx 'Second answers: use the batch endpoint' "$plan"; then
  _ok "#946: two clean cycles with answers leave Amendment #2 and #3"
else
  _ko "#946: second cycle not recorded: $out1 / $out2"
fi
_same "#946: the second cycle's append is logged under its own number" \
  "GATE|reconcile|info|amended #2
GATE|reconcile|info|amended #3" "$(_gr_lines | grep '|info|amended' || true)"
out=$(_amend "$WS/a2.md")
[ "$(grep -c '^## Amendment #' "$plan")" = 2 ] && grep -qx 'AMEND=already' <<<"$out" &&
  _ok "#946: amend twice in one cycle appends once" || _ko "#946: same-cycle re-run: $out"
out=$(_amend "$WS/a1.md")
[ "$(grep -c '^## Amendment #' "$plan")" = 2 ] && grep -qx 'AMEND=already' <<<"$out" &&
  _ok "#946: a second, different text in the same cycle appends nothing" || _ko "#946: same cycle, other text: $out"
[ "$(_binding)" = "PLAN_BINDING=appended" ] &&
  _ok "#946: the approval binding reads appended after the second amendment" || _ko "#946: binding $(_binding)"
_same "#946: the held-cycle count still counts only held cycles" "RECONCILE_N=2" \
  "$(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" decide --comments 0 2>/dev/null | grep '^RECONCILE_N=')"
# A log without the amended line (written before 0.181.0): the plan already
# ending with this exact text is the re-run signal.
_clean
grep -v '|info|amended' "$WS/logs/$TID-pipeline.log" >"$WS/l" && mv "$WS/l" "$WS/logs/$TID-pipeline.log"
out=$(_amend "$WS/a2.md")
[ "$(grep -c '^## Amendment #' "$plan")" = 2 ] && grep -qx 'AMEND=already' <<<"$out" &&
  _ok "#946: the same text again with no amended log line appends nothing" || _ko "#946: no-log re-run: $out"
_ws_rm

# ── decide without --new-input: reconcile-decide.sh reads an omitted count as
# "every comment is new input", so the wrapper must not turn it into 0.
_ws_new simple
printf '# Notes\n\n## Complexity\n**Score:** simple\n\n## Open Questions\nNone\n\n## Session Log\n' >"$WS/$TID--fix/notes.md"
out=$(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" decide --comments 2 2>/dev/null) || true
grep -qx 'RECONCILE_DECISION=hold' <<<"$out" && grep -qx 'HOLD_REASON=unprocessed_comments' <<<"$out" &&
  _ok "decide: no --new-input counts every comment as new input" || _ko "decide without --new-input: $out"
out=$(cd "$WS" && bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" decide --comments 2 --new-input 0 2>/dev/null) || true
grep -qx 'RECONCILE_DECISION=clean-recorded' <<<"$out" &&
  _ok "decide: an explicit --new-input 0 still records and passes" || _ko "decide --new-input 0: $out"
_ws_rm

# ── amend: a plan copy that could not be written whole never replaces the
# plan. A stub cat prints the start of the plan and fails.
_amend_ws simple
plan="$WS/$TID--fix/simple-fix.md"
printf 'First answers: v2\n' >"$WS/a1.md"
printf 'Second answers: use the batch endpoint\n' >"$WS/a2.md"
_amend "$WS/a1.md" >/dev/null
(cd "$WS" && REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" clean >/dev/null 2>&1)
cp "$plan" "$WS/before"
mkdir -p "$WS/stubbin"
printf '#!/usr/bin/env bash\ncase "${1:-}" in\n*/simple-fix.md)\n  head -c 5 "$1"\n  exit 1\n  ;;\nesac\nexec %q "$@"\n' "$(command -v cat)" >"$WS/stubbin/cat"
chmod +x "$WS/stubbin/cat"
rc=0
out=$(cd "$WS" && PATH="$WS/stubbin:$PATH" REPOS_ROOT="$WS/root" bash "$GR_LIB_DIR/gate-reconcile-finish.sh" "$TID" amend --body-file "$WS/a2.md" 2>&1) || rc=$?
if [ "$rc" != 0 ] && cmp -s "$WS/before" "$plan" && ! grep -qx 'AMEND=appended' <<<"$out" &&
  [ "$(_gr_lines | grep -c '|info|amended')" = 1 ] && [ -z "$(ls -A "$WS/$TID--fix" | grep '^\.amend\.' || true)" ]; then
  _ok "amend: a failed plan copy leaves the plan as it was and exits non-zero"
else
  _ko "amend: failed plan copy: rc=$rc out=$out plan=$(head -c 80 "$plan")"
fi
out=$(_amend "$WS/a2.md")
grep -qx 'AMEND=appended' <<<"$out" && grep -qx 'Second answers: use the batch endpoint' "$plan" &&
  _ok "amend: the same amendment is appended once the copy works" || _ko "amend after a failed copy: $out"
_ws_rm

# ── prep: a comment fetch that failed is not "no comments". linear-api.sh's
# getters exit non-zero with nothing on stdout when the tracker did not answer.
_ws_new simple
mkdir -p "$WS/lib2"
ln -s "$GR_LIB_DIR"/* "$WS/lib2/"
rm -f "$WS/lib2/linear-api.sh"
cat >"$WS/lib2/linear-api.sh" <<'EOF'
get_comments() { [ -n "${GR_STUB_COMMENTS:-}" ] || return 1; printf '%s\n' "$GR_STUB_COMMENTS"; }
normalize_comments() { cat; }
get_issue() { echo '{"description":"desc"}'; }
EOF
rc=0
out=$(cd "$WS" && LINEAR_API_KEY=stub bash "$WS/lib2/gate-reconcile-prep.sh" "$TID" 2>"$WS/err") || rc=$?
if [ "$rc" = 4 ] && ! grep -q '(none)' <<<"$out" && ! grep -q 'RECONCILE_OUTPUT' <<<"$out" && grep -q 'fetch' "$WS/err"; then
  _ok "prep: a failed comment fetch exits 4 and lists no comments"
else
  _ko "prep: failed fetch: rc=$rc out=$out err=$(cat "$WS/err")"
fi
rc=0
out=$(cd "$WS" && LINEAR_API_KEY=stub GR_STUB_COMMENTS='[]' bash "$WS/lib2/gate-reconcile-prep.sh" "$TID" 2>/dev/null) || rc=$?
[ "$rc" = 0 ] && grep -q '(none)' <<<"$out" &&
  _ok "prep: an answered fetch with no comments still reads (none)" || _ko "prep: empty answer: rc=$rc out=$out"
_ws_rm

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
