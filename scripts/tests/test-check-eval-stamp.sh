#!/usr/bin/env bash
# Tests for scripts/check-eval-stamp.sh (the model-free stamp gate,
# `make check-evals`) and scripts/eval-accept.sh (`make eval-accept`)
# (reviewer-eval-harness). The stamp under test is written by eval-run.sh over
# a stub `claude`: no model call.
# Usage: bash scripts/tests/test-check-eval-stamp.sh
set -uo pipefail
# shellcheck source=scripts/tests/eval-test-lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/eval-test-lib.sh"
# shellcheck source=scripts/eval-stamp-lib.sh
source "$ROOT/scripts/eval-stamp-lib.sh"
GATE="$ROOT/scripts/check-eval-stamp.sh"
ACCEPT="$ROOT/scripts/eval-accept.sh"
STAMPF="$GD/stamp.tsv"
AGENT_REL=ticket-auto-pipeline/agents/dor-semantic-agent.md
AGENT="$R/$AGENT_REL"
TMPL="$GD/$C27/spawn-prompt.tmpl"
RUNCMD="make eval GROUP=$GRP"
person() { env -u CI -u GITHUB_ACTIONS -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION -u EVAL_AGENT_BUDGET_USD -u EVAL_MODEL "$@"; }
gate() { person bash "$GATE" --root "$R" 2>&1; }
accept() { person bash "$ACCEPT" --root "$R" --group "$GRP" "$@" 2>&1; }
# real_run — a passing sensitivity run, then a passing regression run that stamps.
real_run() {
  local s
  for s in sensitivity regression; do
    person env EVAL_CLAUDE_BIN="$STUB" EVAL_TMPDIR="$CACHE" bash "$ROOT/scripts/eval-run.sh" --root "$R" --group "$GRP" --suite "$s" >/dev/null 2>&1 || return 1
  done
}
# The copy is a git repository, so eval-accept.sh can read an evaluated blob.
git -C "$R" init -q
keep() { git -C "$R" hash-object -w "$@" >/dev/null; }
# snapshot / restore — the plugin copy as it was right after the stamping run.
SNAP="$TMP/snap"
snapshot() {
  mkdir -p "$SNAP"
  rsync -a --delete "$R/ticket-auto-pipeline/" "$SNAP/"
}
restore() { rsync -a --delete "$SNAP/" "$R/ticket-auto-pipeline/"; }
drop() { rm -r "${1:?}"; }

echo "=== this repository ==="
out=$(person bash "$GATE" 2>&1)
rc=$?
if [ "$rc" -le 1 ] && grep -qE '^OWNED [0-9]+/[0-9]+ agents' <<<"$out" && ! grep -qE '^FAIL (UNOWNED|CASE-SHAPE|OWNS-DEAD|STAMP-DIGEST|EVAL-DEBT|ACCEPT-REASON) ' <<<"$out"; then
  ok "every agent is owned or listed, and no group is malformed"
else
  bad "the repository's own gate: rc $rc: $(grep '^FAIL' <<<"$out" | head -3 | tr '\n' ' ')"
fi

echo "=== a stamped group passes ==="
out=$(gate)
check "an unstamped group fails with UNSTAMPED" 1 $? "$out" "FAIL UNSTAMPED $GRP"
grep -qF "Refresh (real model, on your own Claude login, local only): $RUNCMD SUITE=sensitivity && $RUNCMD" <<<"$out" &&
  ok "and names the sensitivity run, then the regression run" || bad "refresh line: $(grep Refresh <<<"$out")"
real_run || bad "the stub run did not stamp"
keep "$AGENT" "$GD"/*/spawn-prompt.tmpl
snapshot
out=$(gate)
check "after a passing run the gate is clean" 0 $? "$out" 'check-eval-stamp: OK'
grep -qE '^OWNED 1/[0-9]+ agents, 1 eval group' <<<"$out" && ok "it prints how many agents are owned" || bad "OWNED line: $out"
grep -q 'Refresh\|ACCEPTED' <<<"$out" && bad "a clean gate printed a refresh or accept list" || ok "no refresh command and no accept list when clean"
out=$(person env EVAL_MODEL=claude-opus-5-5 bash "$GATE" --root "$R" 2>&1)
check "a stamp from another model warns MODEL-DRIFT and still passes" 0 $? "$out" "WARN MODEL-DRIFT $GRP: stamped with claude-sonnet-5-5"

echo "=== STALE ==="
stale() { # stale <name> <pattern>
  local out rc
  out=$(gate)
  rc=$?
  if [ "$rc" = 1 ] && grep -qE -e "^FAIL STALE $GRP: $2" <<<"$out" && grep -qF "Refresh (real model, on your own Claude login, local only): $RUNCMD" <<<"$out" &&
    ! grep -q 'SUITE=sensitivity' <<<"$out"; then
    ok "$1"
  else
    bad "$1: rc $rc: $out"
  fi
  restore
}
echo "one more line" >>"$AGENT"
stale "an edited agent file" "$AGENT_REL changed"
sed -i '1s/$/ x/' "$TMPL"
stale "an edited rendered prompt" ".*$C27/spawn-prompt.tmpl changed"
echo "- [ ] one more criterion" >>"$GD/$C25/fixtures/body.md"
stale "an edited fixture" 'the case set changed'
printf '%s\tabsent\tEDGE_CASE_GAP\t\n' "$C25" >>"$GD/labels.tsv"
stale "an edited labels.tsv" 'the case set changed'
sed -i 's/max_turns: 20/max_turns: 30/' "$GD/$C28/case.yaml"
stale "an edited case.yaml" 'the case set changed'
echo "# note" >>"$GD/parse.sh"
stale "an edited parse.sh" 'the case set changed'
cp -r "$GD/$C28" "$GD/scan-29-new" && sed -i 's/^name: .*/name: dor-semantic-scan-29/' "$GD/scan-29-new/case.yaml" && printf 'scan-29-new\tabsent\tTEST_DATA_GAP\t\n' >>"$GD/labels.tsv"
stale "a new case" '(the case set changed|.*scan-29-new/spawn-prompt.tmpl is owned but not in the stamp)'
echo "agents/ticket-verify-agent.md" >>"$GD/owns.txt"
stale "a newly owned file" '(the case set changed|.*ticket-verify-agent.md is owned but not in the stamp)'
echo "# a comment" >>"$GD/render.sh"
out=$(gate)
check "an edited render.sh alone is not stale (the drift test covers it)" 0 $? "$out"
restore
echo "one more line" >>"$R/ticket-auto-pipeline/agents/ticket-verify-agent.md"
echo "x" >>"$R/ticket-auto-pipeline/lib/dor-semantic.sh"
out=$(gate)
check "an edit to a file no group owns makes nothing stale" 0 $? "$out"
restore

echo "=== STAMP-DIGEST ==="
sed -i -E $'s/^(file\t[^\t]*dor-semantic-agent.md\t[^\t]*\t)accepted=.*/\\1accepted=0000000000000000000000000000000000000000/' "$STAMPF"
out=$(gate)
check "a hand-edited accepted value" 1 $? "$out" "FAIL STAMP-DIGEST $GRP: the digest does not match"
restore
echo "one more line" >>"$AGENT"
new=$(git hash-object "$AGENT")
sed -i -E $'s/^(file\t[^\t]*dor-semantic-agent.md\t[^\t]*\t)accepted=.*/\\1accepted='"$new"'/' "$STAMPF"
out=$(gate)
check "hand-setting accepted to the new blob does not clear a stale file" 1 $? "$out" 'FAIL STAMP-DIGEST'
restore
sed -i $'s/\tmodel=claude-sonnet-5-5\t/\tmodel=claude-opus-5-5\t/' "$STAMPF"
out=$(gate)
check "a hand-edited model" 1 $? "$out" 'FAIL STAMP-DIGEST'
restore
{
  head -2 "$STAMPF"
  echo '<<<<<<< HEAD'
  sed -n '3,$p' "$STAMPF"
  echo '======='
  sed -n '3,$p' "$STAMPF"
  echo '>>>>>>> other'
} >"$TMP/conflict" && cp "$TMP/conflict" "$STAMPF"
out=$(gate)
check "merge conflict markers" 1 $? "$out" "FAIL STAMP-DIGEST $GRP: stamp.tsv is malformed"
restore
sed -i '/^cases\t/d' "$STAMPF"
out=$(gate)
check "a missing cases row" 1 $? "$out" 'malformed: it needs exactly one cases row'
restore
sed -i '1d' "$STAMPF"
out=$(gate)
check "a missing header" 1 $? "$out" 'malformed'
restore
sed -i $'s/\tdate=[0-9-]*\t/\tdate=2020-01-01\t/; s/\tcost_usd=[0-9.]*\t/\tcost_usd=9\t/' "$STAMPF"
out=$(gate)
check "date and cost are outside the digest, so two re-runs differ on the meta line only" 0 $? "$out"
restore

echo "=== CASE-SHAPE and OWNS-DEAD come before the stamp ==="
shape() { # shape <name> <pattern>
  local out rc
  out=$(gate)
  rc=$?
  if [ "$rc" = 1 ] && grep -qE -e "^FAIL CASE-SHAPE $GRP: $2" <<<"$out" && ! grep -q 'FAIL STALE' <<<"$out"; then
    ok "$1"
  else
    bad "$1: rc $rc: $out"
  fi
  restore
}
drop "$GD/$C25/prompt.md"
shape "a case with no prompt.md" "$C25 has no prompt.md"
drop "$GD/$C25/spawn-prompt.tmpl"
shape "a case with no rendered prompt" "$C25 has no spawn-prompt.tmpl"
drop "$GD/$C27/expected/scan-result.txt"
shape "a case with no reference output" "$C27 has no reference output expected/scan-result.txt"
drop "$GD/$C27/graders/agent-dispatched.md"
shape "a case with no liveness grader" "$C27 has no liveness grader"
sed -i '/^RESULT=/d' "$GD/$C28/case.env"
shape "a case with no RESULT=" "$C28 has no RESULT="
sed -i 's/^tags: .*/tags: [dor-semantic]/' "$GD/$C28/case.yaml"
shape "a case with no suite tag" "$C28 needs exactly one suite tag"
sed -i "/^$C28\t/d" "$GD/labels.tsv"
shape "a case with no label" "$C28 has no labels.tsv row"
sed -i "s/^$C25\tnone\t.*/$C25\tabsent\tTEST_DATA_GAP\t/" "$GD/labels.tsv"
shape "a group with no clean control" 'the group has no clean control'
drop "$GD/$S27" && sed -i "/^$S27\t/d" "$GD/labels.tsv"
shape "a group with no sensitivity case" 'the group has no sensitivity case'
drop "$GD/parse.sh"
shape "a group with no parse.sh" 'the group has no parse.sh'
echo "agents/no-such-agent.md" >>"$GD/owns.txt"
out=$(gate)
check "a path in owns.txt that does not exist" 1 $? "$out" "FAIL OWNS-DEAD $GRP: owns.txt names ticket-auto-pipeline/agents/no-such-agent.md"
restore

echo "=== UNOWNED ==="
cp "$SNAP/agents/ticket-verify-agent.md" "$R/ticket-auto-pipeline/agents/brand-new-agent.md"
out=$(gate)
check "a new agent with no group and no line" 1 $? "$out" 'FAIL UNOWNED ticket-auto-pipeline/agents/brand-new-agent.md: no eval group owns this agent'
cp "$R/scripts/eval-unowned.tsv" "$TMP/unowned"
printf 'ticket-auto-pipeline/agents/brand-new-agent.md\t\n' >>"$R/scripts/eval-unowned.tsv"
out=$(gate)
check "a line with no reason" 1 $? "$out" 'brand-new-agent.md: its line in scripts/eval-unowned.tsv has no reason'
cp "$TMP/unowned" "$R/scripts/eval-unowned.tsv"
printf 'ticket-auto-pipeline/agents/brand-new-agent.md\tno group yet\n' >>"$R/scripts/eval-unowned.tsv"
out=$(gate)
check "a line with a reason clears it" 0 $? "$out"
restore
out=$(gate)
check "a line for a file that is gone" 1 $? "$out" 'brand-new-agent.md: listed in scripts/eval-unowned.tsv but the file is gone'
cp "$TMP/unowned" "$R/scripts/eval-unowned.tsv"
printf '%s\twhy not\n' "$AGENT_REL" >>"$R/scripts/eval-unowned.tsv"
out=$(gate)
check "a line for an agent a group owns" 1 $? "$out" 'dor-semantic-agent.md: listed in scripts/eval-unowned.tsv but an eval group owns it'
cp "$TMP/unowned" "$R/scripts/eval-unowned.tsv"
mv "$R/scripts/eval-unowned.tsv" "$TMP/moved"
out=$(gate)
check "with no eval-unowned.tsv every unowned agent fails" 1 $? "$out" 'FAIL UNOWNED ticket-auto-pipeline/agents/ticket-verify-agent.md'
mv "$TMP/moved" "$R/scripts/eval-unowned.tsv"

echo "=== make eval-accept ==="
out=$(accept --reason "nothing changed")
check "nothing to accept is refused" 3 $? "$out" 'nothing to accept'
sed -i '$s/$/ (typo fixed)/' "$AGENT"
out=$(gate)
check "a one-line edit is stale" 1 $? "$out" 'FAIL STALE'
out=$(CLAUDE_CODE_SESSION_ID=abc EVAL_AGENT_BUDGET_USD=50 bash "$ACCEPT" --root "$R" --group "$GRP" --reason "typo" 2>&1)
check "an agent session is refused, whatever its budget" 3 $? "$out" "a person.s decision"
out=$(FLEET_WORKER_PID=1 bash "$ACCEPT" --root "$R" --group "$GRP" --reason "typo" 2>&1)
check "a fleetd worker is refused" 3 $? "$out"
out=$(accept --reason "   ")
check "an empty reason is refused" 3 $? "$out" 'REASON is empty'
ev=$(eval_stamp_file_field "$STAMPF" "$AGENT_REL" evaluated)
out=$(accept --reason "typo fix in the last line")
check "a one-line edit with a reason is accepted" 0 $? "$out" 'accepted 1 changed line\(s\).*accept 1 of 2'
[ "$(eval_stamp_file_field "$STAMPF" "$AGENT_REL" evaluated)" = "$ev" ] &&
  [ "$(eval_stamp_file_field "$STAMPF" "$AGENT_REL" accepted)" = "$(git hash-object "$AGENT")" ] &&
  ok "evaluated is kept, accepted is the current blob" || bad "file row: $(grep dor-semantic-agent "$STAMPF")"
out=$(gate)
check "the gate passes and lists the accept" 0 $? "$out" "^  $GRP  $(date -u +%Y-%m-%d)  1 line\(s\)  typo fix in the last line"
grep -q '^ACCEPTED:' <<<"$out" && ok "under ACCEPTED:" || bad "no ACCEPTED: heading: $out"
cp "$STAMPF" "$TMP/accepted1"
cp "$AGENT" "$TMP/agent1"
sed -i '1s/$/ (second small edit)/' "$TMPL"
out=$(accept --reason "second small edit, to a rendered prompt")
check "a second accept, on a rendered prompt" 0 $? "$out" 'accepted 2 changed line\(s\).*accept 2 of 2'
out=$(gate)
check "the gate still passes with two accepts" 0 $? "$out"
sed -i '2s/$/ (third)/' "$AGENT"
out=$(accept --reason "third")
check "a third accept is refused and names the real run" 3 $? "$out" "already has 2 accepts.*$RUNCMD"
restore
for i in 1 2 3 4 5 6; do sed -i "${i}s/\$/ (edit)/" "$AGENT"; done
out=$(accept --reason "six lines")
check "more than 5 changed lines is refused" 3 $? "$out" "6 lines changed.*$RUNCMD"
restore

echo "=== eval-accept: the changed-line count at its limit ==="
# The limit is 5 lines since the evaluated version, over all owned files; per
# file the larger of lines added and lines removed (eval-accept.sh header).
# refused <name> <pattern> — exit 3 with the pattern, and the stamp untouched.
refused() {
  local name="$1" pat="$2" out rc
  cp "$STAMPF" "$TMP/stamp-before"
  out=$(accept --reason "$name")
  rc=$?
  check "$name" 3 "$rc" "$out" "$pat"
  cmp -s "$TMP/stamp-before" "$STAMPF" && ok "$name: the stamp is not changed" || bad "$name: a refused accept changed the stamp"
  restore
}
# accepted <name> <lines> — exit 0, the count in the message and in the stamp.
accepted() {
  local name="$1" n="$2" out rc
  out=$(accept --reason "$name")
  rc=$?
  check "$name" 0 "$rc" "$out" "accepted $n changed line\(s\).*accept 1 of 2"
  [ "$(grep -c $'^accept\t' "$STAMPF")" = 1 ] && grep -qE $'^accept\t[0-9-]+\tlines='"$n"$'\t' "$STAMPF" &&
    ok "$name: one accept row with lines=$n" || bad "$name: accept rows: $(grep $'^accept\t' "$STAMPF")"
  out=$(gate)
  check "$name: the gate takes it" 0 $? "$out" "$n line\(s\)"
  restore
}
for i in 1 2 3 4 5; do sed -i "${i}s/\$/ (edit)/" "$AGENT"; done
accepted "exactly 5 replaced lines are accepted, each counted once" 5
for i in 1 2 3 4 5; do echo "added line $i" >>"$AGENT"; done
accepted "exactly 5 added lines are accepted" 5
for i in 1 2 3 4 5 6; do echo "added line $i" >>"$AGENT"; done
refused "6 added lines are refused" "6 lines changed.*at most 5.*$RUNCMD"
sed -i '$d' "$AGENT" && sed -i '$d' "$AGENT" && sed -i '$d' "$AGENT" && sed -i '$d' "$AGENT" && sed -i '$d' "$AGENT"
accepted "exactly 5 removed lines are accepted" 5
for i in 1 2 3 4 5 6; do sed -i '$d' "$AGENT"; done
refused "6 removed lines are refused" "6 lines changed.*at most 5.*$RUNCMD"
# 3 lines replaced by 1: 1 added, 3 removed, counted as 3 (the larger), not 4.
sed -i -e '2s/.*/one line where three were/' -e '3,4d' "$AGENT"
accepted "3 lines replaced by 1 count as 3" 3
# 1 line replaced by 6: 6 added, 1 removed, counted as 6.
sed -i '2s/.*/a\nb\nc\nd\ne\nf/' "$AGENT"
refused "1 line replaced by 6 counts as 6 and is refused" "6 lines changed"
for i in 1 2 3; do sed -i "${i}s/\$/ (edit)/" "$AGENT"; done
for i in 1 2; do sed -i "${i}s/\$/ (edit)/" "$TMPL"; done
accepted "3 lines in one owned file and 2 in another are accepted as 5" 5
for i in 1 2 3; do sed -i "${i}s/\$/ (edit)/" "$AGENT"; done
for i in 1 2 3; do sed -i "${i}s/\$/ (edit)/" "$TMPL"; done
refused "3 lines in one owned file and 3 in another are refused as 6" "6 lines changed"
# The count is against the evaluated version, not the last accepted one: 3
# lines accepted, then 3 more, is 6.
for i in 1 2 3; do sed -i "${i}s/\$/ (edit)/" "$AGENT"; done
out=$(accept --reason "first three")
check "3 lines are accepted" 0 $? "$out" 'accepted 3 changed line\(s\)'
for i in 4 5 6; do sed -i "${i}s/\$/ (edit)/" "$AGENT"; done
refused "3 more lines after an accept of 3 are refused as 6" "6 lines changed"
drop "$AGENT"
refused "an owned file that is gone is refused" "$RUNCMD"
sed -i '$s/$/ (typo fixed)/' "$AGENT"
echo "- [ ] one more criterion" >>"$GD/$C25/fixtures/body.md"
out=$(accept --reason "typo")
check "a changed case set is refused" 3 $? "$out" "the case set changed.*$RUNCMD"
restore
sed -i '$s/$/ (typo fixed)/' "$AGENT"
sed -i -E $'s/^(file\t[^\t]*dor-semantic-agent.md\t)evaluated=[0-9a-f]*/\\1evaluated=1111111111111111111111111111111111111111/' "$STAMPF"
eval_stamp_seal "$STAMPF"
out=$(accept --reason "typo")
check "an evaluated version that is not in the clone is refused" 3 $? "$out" 'not in this clone'
restore
sed -i '$s/$/ (typo fixed)/' "$AGENT"
sed -i $'s/\tmodel=claude-sonnet-5-5\t/\tmodel=other\t/' "$STAMPF"
out=$(accept --reason "typo")
check "a stamp with a bad digest is refused" 3 $? "$out" 'malformed or its digest'
restore
drop "$STAMPF"
out=$(accept --reason "typo")
check "a group with no stamp is refused" 3 $? "$out" 'has no stamp'
restore
out=$(person bash "$ACCEPT" --root "$R" --reason x 2>&1)
check "no --group is a usage error" 2 $? "$out"
out=$(person bash "$ACCEPT" --root "$R" --group ticket-auto-pipeline/nope --reason x 2>&1)
check "an unknown group is a usage error" 2 $? "$out"

echo "=== eval-accept: two accepts at the same time ==="
# The script calls `date` once, when it writes the accept row, which is after
# it has read the stamp. A stub `date` on PATH holds a run there until a go
# file exists, so the first run is held between its read and its write.
mkdir -p "$TMP/bin" "$TMP/hold"
cat >"$TMP/bin/date" <<STUB
#!/usr/bin/env bash
if [ -n "\${ACCEPT_HOLD:-}" ]; then
  : >"\$ACCEPT_HOLD/arrived.\$\$"
  for _ in \$(seq 1 200); do [ -e "\$ACCEPT_HOLD/go" ] && break; sleep 0.05; done
fi
exec "$(command -v date)" "\$@"
STUB
chmod +x "$TMP/bin/date"
sed -i '$s/$/ (typo fixed)/' "$AGENT"
(
  PATH="$TMP/bin:$PATH" ACCEPT_HOLD="$TMP/hold" accept --reason "first of two" >"$TMP/par1.out"
  echo $? >"$TMP/par1.rc"
) &
(
  PATH="$TMP/bin:$PATH" ACCEPT_HOLD="$TMP/hold" accept --reason "second of two" >"$TMP/par2.out"
  echo $? >"$TMP/par2.rc"
) &
# Time for both to start; the second must not get as far as the first did.
for _ in $(seq 1 60); do
  [ "$(find "$TMP/hold" -name 'arrived.*' | wc -l)" -ge 2 ] && break
  sleep 0.05
done
arrived=$(find "$TMP/hold" -name 'arrived.*' | wc -l)
[ "$arrived" = 1 ] && ok "while one accept is between its read and its write, the other has not read the stamp" ||
  bad "$arrived accept(s) were between the read and the write at the same time, want 1"
: >"$TMP/hold/go"
wait
done_n=$(cat "$TMP/par1.rc" "$TMP/par2.rc" | grep -c '^0$')
rows=$(grep -c $'^accept\t' "$STAMPF")
[ "$rows" = "$done_n" ] && ok "every accept that reported success has its row in the stamp" ||
  bad "$done_n accepts reported success, the stamp holds $rows accept row(s): $(cat "$TMP/par1.out" "$TMP/par2.out" | grep accepted | tr '\n' ' ')"
[ "$(cat "$TMP/par1.rc" "$TMP/par2.rc" | sort | tr '\n' ' ')" = "0 3 " ] && cat "$TMP/par1.out" "$TMP/par2.out" | grep -q 'nothing to accept' &&
  ok "the accept that waited saw the first one's stamp and was refused: nothing to accept" ||
  bad "exit codes $(cat "$TMP/par1.rc" "$TMP/par2.rc" | tr '\n' ' '): $(cat "$TMP/par1.out" "$TMP/par2.out" | tr '\n' ' ')"
out=$(gate)
check "the gate passes on the stamp the two left" 0 $? "$out"
restore

echo "=== accept debt in the stamp ==="
# Each starts from the stamp and agent file as they were after the first accept.
debt_base() { cp "$TMP/accepted1" "$STAMPF" && cp "$TMP/agent1" "$AGENT"; }
debt_base
sed -i $'/^digest\t/d' "$STAMPF"
printf 'accept\t2026-01-01\tlines=1\tsecond\naccept\t2026-01-02\tlines=1\tthird\n' >>"$STAMPF"
eval_stamp_seal "$STAMPF"
out=$(gate)
check "three accepts fail with EVAL-DEBT" 1 $? "$out" "FAIL EVAL-DEBT $GRP: 3 accepts"
debt_base
sed -i $'s/^\\(accept\t[^\t]*\t\\)lines=1/\\1lines=9/' "$STAMPF"
eval_stamp_seal "$STAMPF"
out=$(gate)
check "more than 5 accepted lines fail with EVAL-DEBT" 1 $? "$out" "FAIL EVAL-DEBT $GRP: 9 changed lines"
debt_base
sed -i $'s/^\\(accept\t[^\t]*\t[^\t]*\t\\).*/\\1/' "$STAMPF"
eval_stamp_seal "$STAMPF"
out=$(gate)
check "an accept with no reason fails with ACCEPT-REASON" 1 $? "$out" "FAIL ACCEPT-REASON $GRP: an accept has no reason"
debt_base
sed -i $'/^accept\t/d' "$STAMPF"
eval_stamp_seal "$STAMPF"
out=$(gate)
check "an accepted file with no accept row fails with ACCEPT-REASON" 1 $? "$out" 'no accept is recorded'
debt_base
real_run || bad "the stub run did not stamp"
[ "$(grep -c $'^accept\t' "$STAMPF")" = 0 ] && awk -F'\t' '$1 == "file" && substr($3, 11) != substr($4, 10) { f = 1 } END { exit f }' "$STAMPF" &&
  ok "a real run resets the accepts: evaluated = accepted, no accept rows" || bad "after a real run: $(cat "$STAMPF")"
out=$(gate)
check "and the gate is clean with no ACCEPTED: list" 0 $? "$out"
grep -q ACCEPTED <<<"$out" && bad "ACCEPTED: still listed after a real run" || ok "nothing is listed under ACCEPTED: any more"
restore

echo "=== the recall set is outside the stamp ==="
RC1="$GD/recall-invoice-void-drop1"
echo "- [ ] one more criterion" >>"$RC1/fixtures/body.md"
sed -i '1s/$/ x/' "$RC1/spawn-prompt.tmpl"
printf 'recall-new\tabsent\tTEST_DATA_GAP\t\tdev\tnew\tcontrol\tnew\n' >>"$GD/recall-labels.tsv"
cp -r "$GD/recall-invoice-void-clean" "$GD/recall-new" && sed -i 's/^name: .*/name: dor-semantic-recall-new/' "$GD/recall-new/case.yaml"
echo "x" >>"$GD/recall-src/bases.json"
echo "x" >>"$GD/recall-holdout.sha256"
out=$(gate)
check "edited, added and relabelled recall cases leave the stamp fresh" 0 $? "$out"
restore
drop "$GD/recall-invoice-void-drop1/graders/agent-dispatched.md"
out=$(gate)
check "a recall case is still shape-checked (no liveness grader)" 1 $? "$out" 'FAIL CASE-SHAPE .*recall-invoice-void-drop1 has no liveness grader'
restore
sed -i '/^recall-invoice-void-drop1\t/d' "$GD/recall-labels.tsv"
out=$(gate)
check "a recall case with no recall-labels.tsv row" 1 $? "$out" 'recall-invoice-void-drop1 has no recall-labels.tsv row'
restore
sed -i 's/^tags: .*/tags: [recall, dor-semantic]/' "$GD/$C28/case.yaml"
out=$(gate)
check "a case tagged recall outside a recall-* directory (it would escape the stamp)" 1 $? "$out" "$C28 is tagged recall, so its directory must be named recall-\*"
restore
sed -i 's/^tags: .*/tags: [regression, dor-semantic]/' "$GD/recall-invoice-void-clean/case.yaml"
out=$(gate)
check "a regression case hidden in a recall-* directory" 1 $? "$out" 'recall-invoice-void-clean is named recall-\* but is not tagged recall'
restore

echo "=== across groups, and no base ref ==="
cp -r "$GD" "$R/ticket-auto-pipeline/evals/dor-two"
echo "one more line" >>"$AGENT"
out=$(gate)
check "two stale groups" 1 $? "$out" "FAIL STALE ticket-auto-pipeline/dor-two"
grep -qF "local only): $RUNCMD && make eval GROUP=ticket-auto-pipeline/dor-two" <<<"$out" && [ "$(grep -c '^Refresh' <<<"$out")" = 1 ] &&
  ok "one command refreshes both" || bad "refresh: $(grep Refresh <<<"$out")"
git -C "$R" add -A >/dev/null 2>&1 && git -C "$R" -c user.name=t -c user.email=t@example.invalid commit -qm base
git -C "$R" update-ref refs/remotes/origin/main HEAD
with=$(gate)
rc_with=$?
git -C "$R" update-ref -d refs/remotes/origin/main
without=$(gate)
rc_without=$?
[ "$rc_with" = 1 ] && [ "$rc_without" = 1 ] && [ "$with" = "$without" ] &&
  ok "a stale stamp fails the same with HEAD equal to origin/main and with no origin/main" || bad "with: $with / without: $without"

echo "=== CI runs the gate and can never reach a real-model eval ==="
WF="$ROOT/.github/workflows"
grep -qE '^[[:space:]]*run: make check-evals$' "$WF/test.yml" && ok "the gates job runs make check-evals" || bad "test.yml has no make check-evals step"
awk '/^  gates:/ { g = 1; next } /^  [a-z-]+:/ { g = 0 } g && /make check-evals/ { f = 1 } END { exit !f }' "$WF/test.yml" &&
  ok "and it is in the gates job, not a test shard" || bad "make check-evals is not in the gates job"
hits=$(grep -rnE 'make eval([[:space:]]|$)|eval-run\.sh|eval-accept|claude plugin eval|ANTHROPIC_API_KEY|CLAUDE_CODE_OAUTH_TOKEN' "$WF" "$ROOT/.github/actions" 2>/dev/null | grep -vE ':[0-9]+:[[:space:]]*#' || true)
[ -z "$hits" ] && ok "no workflow or action runs make eval, eval-run.sh or eval-accept, or names a Claude credential" || bad "CI reaches a real eval: $hits"
grep -qE '^test: .*check-evals' "$ROOT/Makefile" && grep -qE '^test-serial: .*check-evals' "$ROOT/Makefile" &&
  ok "make test and make test-serial depend on check-evals" || bad "check-evals is not a dependency of make test / test-serial"
if sed -n '/^check-evals:/,/^$/p' "$ROOT/Makefile" | grep -qE 'eval-run|make eval'; then bad "make check-evals starts an eval"; else ok "make check-evals runs the gate only"; fi

out=$(person bash "$GATE" --root "$TMP/no-such" 2>&1)
check "a missing root is a usage error" 2 $? "$out"
out=$(person bash "$GATE" --nope 2>&1)
check "an unknown argument is a usage error" 2 $? "$out"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
