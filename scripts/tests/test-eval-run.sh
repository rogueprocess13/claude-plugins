#!/usr/bin/env bash
# Tests for scripts/eval-run.sh — the runner behind `make eval`
# (reviewer-eval-harness): the flags it gives `claude plugin eval`, who may
# start a run, the cost caps and the ledger, and when a run counts as
# stampable. No model call: `claude` is fixtures/eval-stub-claude.sh.
# Usage: bash scripts/tests/test-eval-run.sh
set -uo pipefail
# shellcheck source=scripts/tests/eval-test-lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/eval-test-lib.sh"
RUN="$ROOT/scripts/eval-run.sh"
LOG="$TMP/stub.log"
LEDGER="$R/ticket-auto-pipeline/evals/results/ledger.tsv"
# run [VAR=value ...] -- [eval-run.sh arguments] — as a person at a terminal
# (no agent variables), with the stub and a scratch EVAL_TMPDIR.
run() {
  local envs=()
  while [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  shift
  : >"$LOG"
  env -u CI -u GITHUB_ACTIONS -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION -u EVAL_AGENT_BUDGET_USD -u EVAL_KEEP \
    -u EVAL_MODEL -u EVAL_JUDGE -u EVAL_JOBS -u EVAL_DAILY_CAP_USD \
    EVAL_CLAUDE_BIN="$STUB" EVAL_TMPDIR="$CACHE" STUB_LOG="$LOG" "${envs[@]}" \
    bash "$RUN" --root "$R" --group "$GRP" "$@" 2>&1
}
arg() { grep -qxF -e "ARG $1" "$LOG"; }
# flag <name> <value> — the stub was given `<name> <value>` as two arguments.
flag() { grep -A1 -xF -e "ARG $1" "$LOG" | grep -qxF -e "ARG $2"; }
# The run directory eval-run.sh last named on its output.
last_verdict() { echo "$R/$(sed -n 's/^eval-run: cost .* results in //p' <<<"$out" | tail -1)/"; }
vfield() { jq -r "$1" "$(last_verdict)verdict.json"; }
ledger_rows() { [ -f "$LEDGER" ] && wc -l <"$LEDGER" || echo 0; }
reset_results() { rm -rf "$R/ticket-auto-pipeline/evals/results"; }
eval_attempts() { sed -n 's/^meta\t.*\tattempts=\([0-9]*\)\t.*/\1/p' "$STAMPF"; }

STAMPF="$GD/stamp.tsv"
GATE="$ROOT/scripts/check-eval-stamp.sh"
stamp_sum() { cksum <"$STAMPF"; }

echo "=== a first stamp needs a recorded sensitivity run ==="
out=$(run --)
check "a regression run with no stamp and no sensitivity record is refused (exit 3)" 3 $? "$out" "make eval GROUP=$GRP SUITE=sensitivity"
[ ! -s "$LOG" ] && [ ! -f "$STAMPF" ] && ok "no model call and no stamp" || bad "refused run left: $(cat "$LOG")"
out=$(run -- --case 'dor-semantic-scan-27')
check "a --case run does not need one" 0 $? "$out"
out=$(run -- --suite sensitivity)
check "the sensitivity run detects the broken prompt" 0 $? "$out" 'detected'
[ ! -f "$STAMPF" ] && ok "a sensitivity run writes no stamp" || bad "sensitivity wrote a stamp"
reset_results
mkdir -p "$(dirname "$LEDGER")"
printf '%s\t%s\tsensitivity\tgroup\t0.1\t0\tfail\tfalse\tm\t\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$GRP" >"$LEDGER"
out=$(run --)
check "a sensitivity run that detected nothing does not count" 3 $? "$out"
reset_results
out=$(run -- --suite sensitivity)

echo "=== a passing regression run of the whole group ==="
out=$(run --)
check "exit 0 and stampable" 0 $? "$out" 'STAMPABLE: yes'
grep -q "STAMP written: ticket-auto-pipeline/evals/dor-semantic/stamp.tsv" <<<"$out" && [ -f "$STAMPF" ] && ok "the stamp is written" || bad "no stamp: $out"
today=$(date -u +%Y-%m-%d)
meta=$(grep $'^meta\t' "$STAMPF")
for kv in "date=$today" model=claude-sonnet-5-5 judge=claude-haiku-5-5 cli=0.0.0-stub runs=3 cases=3 attempts=1 cost_usd=0.39 "sensitivity=$today"; do
  grep -qF -e $'\t'"$kv" <<<"$meta" || bad "stamp meta lacks $kv: $meta"
done
grep -qE $'\tresult_sha256=[0-9a-f]{64}$' <<<"$meta" && ok "the meta row records date, models, CLI, runs, cases, attempts, cost, sensitivity and the result hash" || bad "meta: $meta"
[ "$(grep -c $'^file\t' "$STAMPF")" = 5 ] && grep -q $'^file\tticket-auto-pipeline/agents/dor-semantic-agent.md\t' "$STAMPF" &&
  [ "$(grep -c $'^file\t.*/spawn-prompt.tmpl\t' "$STAMPF")" = 4 ] && ok "a file row for the agent and for each rendered prompt" || bad "file rows: $(grep ^file "$STAMPF")"
awk -F'\t' '$1 == "file" && substr($3, 11) != substr($4, 10) { f = 1 } END { exit f }' "$STAMPF" && ok "evaluated equals accepted in every row" || bad "evaluated != accepted"
gout=$(bash "$GATE" --root "$R" 2>&1)
check "the stamp gate passes on the stamped group" 0 $? "$gout" 'OWNED 1/'
[ "$(vfield '.stampable')" = true ] && [ "$(vfield '.grade')" = pass ] && [ "$(vfield '.mode')" = group ] &&
  [ "$(vfield '.model')" = claude-sonnet-5-5 ] && [ "$(vfield '.who')" = person ] && [ "$(vfield '.fingerprint_sha256' | wc -c)" = 65 ] &&
  ok "verdict.json records the verdict, the model and a fingerprint" || bad "verdict.json: $(cat "$(last_verdict)verdict.json")"
row=$(tail -1 "$LEDGER")
[ "$(ledger_rows)" = 2 ] && [ "$(cut -f2-9 <<<"$row")" = "$GRP"$'\t'"regression"$'\t'"group"$'\t'"0.39"$'\t'"0"$'\t'"pass"$'\t'"true"$'\t'"claude-sonnet-5-5" ] &&
  ok "a ledger row: group, suite, mode, cost, exit, grade, stampable, model" || bad "ledger: $row"
[ -s "$(last_verdict)result.json" ] && [ -s "$(last_verdict)grade.txt" ] && ok "the run directory holds result.json and grade.txt" ||
  bad "run directory: $(ls "$(last_verdict)")"
arg ./ticket-auto-pipeline && ok "the plugin is given as a path in the checkout, not a name" || bad "target: $(cat "$LOG")"
ok_flags=1
for pair in "--eval-dir evals/dor-semantic" "--tag regression" "--ablation none" "--runs 3" "--threshold 1.0" \
  "--model claude-sonnet-5-5" "--judge-model claude-haiku-5-5" "--max-cost-usd 3" "-j 1" "--allow-tools Write"; do
  # shellcheck disable=SC2086
  flag $pair || {
    ok_flags=0
    bad "flag missing: $pair"
  }
done
for f in --scaffold --no-publish --trust-plugin --keep-temp --json --output-dir; do
  arg "$f" || {
    ok_flags=0
    bad "flag missing: $f"
  }
done
[ "$ok_flags" = 1 ] && ok "every pinned flag is passed"
arg --case && bad "--case passed on a whole-group run" || ok "no --case on a whole-group run"
grep -qxF "TMPDIR $CACHE" "$LOG" && ok "TMPDIR for the run is EVAL_TMPDIR" || bad "TMPDIR: $(grep TMPDIR "$LOG")"
[ -z "$(find "$CACHE" -maxdepth 1 -name 'claude-eval-*' 2>/dev/null)" ] && ok "the kept run workspaces are removed after grading" ||
  bad "workspaces left in $CACHE"
out=$(run EVAL_KEEP=1 --)
[ -n "$(find "$CACHE" -maxdepth 1 -name 'claude-eval-*')" ] && ok "EVAL_KEEP=1 keeps them" || bad "EVAL_KEEP=1 removed the workspaces"
rm -rf "$CACHE"/claude-eval-*
# A tracePath that leaves EVAL_TMPDIR through `..`: that folder is not this
# run's, and stays.
CLIMB="$CACHE.other"
mkdir -p "$CLIMB"
echo keep >"$CLIMB/sentinel"
out=$(run STUB_CLIMB="$CLIMB" STUB_COST=0 --)
[ -f "$CLIMB/sentinel" ] && [ -f "$CLIMB/out/trace.jsonl" ] && ok "a folder outside EVAL_TMPDIR that a tracePath reaches through .. is not removed" ||
  bad "the folder outside EVAL_TMPDIR was removed: $(ls -A "$CLIMB" 2>&1)"
rm -rf "$CLIMB" "$CACHE"/claude-eval-*
out=$(run EVAL_MODEL=claude-opus-5-5 EVAL_JUDGE=claude-sonnet-5-5 EVAL_JOBS=2 --)
flag --model claude-opus-5-5 && flag --judge-model claude-sonnet-5-5 && flag -j 2 && [ "$(vfield '.model')" = claude-opus-5-5 ] &&
  ok "EVAL_MODEL, EVAL_JUDGE and EVAL_JOBS are passed on and recorded" || bad "model overrides: $(cat "$LOG")"

echo "=== runs that are not a valid test: exit 1, not stampable, in the ledger, stamp untouched ==="
invalid() { # invalid <name> <scenario> <pattern> [env...]
  local name="$1" sc="$2" pat="$3" before out rc sum
  shift 3
  before=$(ledger_rows)
  sum=$(stamp_sum)
  out=$(run STUB_SCENARIO="$sc" "$@" --)
  rc=$?
  if [ "$rc" = 1 ] && grep -qE -e "$pat" <<<"$out" && grep -q 'STAMPABLE: no' <<<"$out" &&
    [ "$(vfield '.stampable')" = false ] && [ "$(ledger_rows)" = $((before + 1)) ] && [ "$(tail -1 "$LEDGER" | cut -f8)" = false ] &&
    [ "$(stamp_sum)" = "$sum" ]; then
    ok "$name"
  else
    bad "$name: rc $rc: $(tail -4 <<<"$out" | tr '\n' ' ')"
  fi
}
invalid "a partial run (cost cap)" partial 'the run is partial'
invalid "a run that ended on an API error" apierror 'run\(s\) ended with an error'
invalid "the plugin under test is not this checkout's" wrongroot 'not this checkout.s ticket-auto-pipeline'
# A checkout reached through a symlink: the CLI reports the resolved path.
ln -s "$R" "$R.lnk"
out=$(env -u CI -u GITHUB_ACTIONS -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION -u EVAL_AGENT_BUDGET_USD \
  -u EVAL_DAILY_CAP_USD EVAL_CLAUDE_BIN="$STUB" EVAL_TMPDIR="$CACHE" STUB_LOG="$LOG" STUB_SCENARIO=realroot \
  bash "$RUN" --root "$R.lnk" --group "$GRP" --suite sensitivity 2>&1)
rc=$?
if grep -q 'not this checkout' <<<"$out"; then bad "a checkout reached through a symlink is the plugin under test" "rc=$rc $out"; else ok "a checkout reached through a symlink is the plugin under test"; fi
unlink "$R.lnk"
invalid "fewer runs than asked for" oneRun 'has 1 run\(s\), needs 3'
invalid "a regression case that did not run" dropcase 'has 0 run\(s\), needs 3'
invalid "prompt material edited during the run" touch 'changed during the run' STUB_TOUCH="$R/ticket-auto-pipeline/agents/dor-semantic-agent.md"
invalid "a case file edited during the run" touch 'changed during the run' STUB_TOUCH="$GD/group.yaml"
before=$(ledger_rows)
out=$(run STUB_SCENARIO=crash --)
rc=$?
[ "$rc" = 1 ] && grep -q 'wrote no result' <<<"$out" && [ "$(ledger_rows)" = $((before + 1)) ] && [ "$(vfield '.grade')" = skipped ] &&
  ok "claude plugin eval failing with no result: exit 1, grade skipped, a ledger row" || bad "crash: rc $rc: $out"
mkdir -p "$TMP/bad"
sed 's/^FINDING_1_CODE: TEST_DATA_GAP/FINDING_1_CODE: EDGE_CASE_GAP/' "$GD/$C27/expected/scan-result.txt" >"$TMP/bad/$C27.txt"
out=$(run STUB_RESULT_DIR="$TMP/bad" --)
rc=$?
[ "$rc" = 1 ] && grep -q 'STAMPABLE: no (grade fail)' <<<"$out" && [ "$(tail -1 "$LEDGER" | cut -f7)" = fail ] &&
  ok "a run the grader fails: exit 1, not stampable" || bad "grade fail: rc $rc: $(tail -3 <<<"$out")"
out=$(run --)
check "the next passing run stamps again" 0 $? "$out" 'STAMP written'
[ "$(eval_attempts)" -gt 1 ] && ok "attempts counts the failed runs since the last stamp ($(eval_attempts))" || bad "attempts: $(grep ^meta "$STAMPF")"
out=$(bash "$GATE" --root "$R" 2>&1)
check "and the gate passes again (the edits made during the failed runs are now stamped)" 0 $? "$out"

echo "=== runs that pass but never stamp ==="
sum=$(stamp_sum)
out=$(run -- --case 'dor-semantic-scan-27')
check "a --case run passes on the cases it ran" 0 $? "$out" 'STAMPABLE: no \(a --case run does not stamp\)'
flag --case dor-semantic-scan-27 && [ "$(vfield '.mode')" = case ] && ok "--case is passed on and recorded as mode case" || bad "--case: $(cat "$LOG")"
out=$(run -- --runs 1)
check "a run with fewer than 3 runs per case" 0 $? "$out" 'STAMPABLE: no \(fewer than 3 runs per case\)'
out=$(run -- --suite sensitivity)
check "a sensitivity run" 0 $? "$out" 'STAMPABLE: no \(a sensitivity run does not stamp\)'
flag --tag sensitivity && ok "the suite is selected by tag" || bad "--tag: $(cat "$LOG")"
[ "$(stamp_sum)" = "$sum" ] && ok "none of them changed the stamp" || bad "a non-stamping run changed the stamp"
sed -i 's/^tags: .*/tags: [regression, dor-semantic]/' "$GD/$S27/case.yaml"
out=$(run -- --suite sensitivity)
check "a suite with no case in the group is a usage error" 2 $? "$out" 'no case tagged sensitivity'
sed -i 's/^tags: .*/tags: [sensitivity, dor-semantic]/' "$GD/$S27/case.yaml"

echo "=== who may spend ==="
reset_results
out=$(run CLAUDE_CODE_SESSION_ID=abc --)
check "an agent session with no budget is refused (exit 3)" 3 $? "$out" 'EVAL_AGENT_BUDGET_USD'
grep -q "make eval GROUP=$GRP" <<<"$out" && ok "the refusal names the command for the person" || bad "refusal: $out"
[ ! -s "$LOG" ] && [ "$(ledger_rows)" = 0 ] && ok "a refused run calls no model and writes no ledger row" || bad "refused run left: $(cat "$LOG") / $(ledger_rows) row(s)"
out=$(run FLEET_WORKER_PID=1 --)
check "a fleetd worker with no budget is refused" 3 $? "$out"
out=$(run CLAUDE_CODE_SESSION_ID=abc EVAL_AGENT_BUDGET_USD=1 --)
check "an agent session with a budget runs" 0 $? "$out"
flag --max-cost-usd 1 && [ "$(vfield '.who')" = agent ] && ok "the cap is the budget when it is below the group cap" || bad "agent cap: $(grep -A1 max-cost "$LOG")"
out=$(run CLAUDE_CODE_SESSION_ID=abc EVAL_AGENT_BUDGET_USD=50 --)
flag --max-cost-usd 3 && ok "a budget above the group cap does not raise the cap" || bad "agent cap: $(grep -A1 max-cost "$LOG")"
out=$(run CLAUDE_CODE_SESSION_ID=abc EVAL_AGENT_BUDGET_USD=lots --)
check "a budget that is not a number is a usage error" 2 $? "$out"
sed -i 's/^cap_usd:.*/cap_usd: 1.5/' "$GD/group.yaml"
out=$(run --)
flag --max-cost-usd 1.5 && ok "the group cap comes from group.yaml" || bad "group cap: $(grep -A1 max-cost "$LOG")"
sed -i 's/^cap_usd:.*/cap_usd: 3/' "$GD/group.yaml"

echo "=== never in CI ==="
before=$(ledger_rows)
out=$(run CI=true --)
check "CI=true is refused (exit 3)" 3 $? "$out" 'never run in CI'
out=$(run GITHUB_ACTIONS=true EVAL_AGENT_BUDGET_USD=5 --)
check "GITHUB_ACTIONS=true is refused, whatever budget is set" 3 $? "$out" 'make check-evals'
[ ! -s "$LOG" ] && [ "$(ledger_rows)" = "$before" ] && ok "no model call and no ledger row" || bad "CI refusal left: $(cat "$LOG")"

echo "=== the daily cap ==="
reset_results
mkdir -p "$(dirname "$LEDGER")"
today=$(date -u +%Y-%m-%d)
printf '%sT01:00:00Z\tx/y\tregression\tgroup\t4.5\t0\tpass\ttrue\tm\t\n%sT02:00:00Z\tx/y\tregression\tgroup\t3\t0\tpass\ttrue\tm\t\n' "$today" "$today" >"$LEDGER"
out=$(run --)
check "today's total plus this run's cap over the daily cap is refused" 3 $? "$out" 'daily cap of \$10'
[ ! -s "$LOG" ] && [ "$(ledger_rows)" = 2 ] && ok "no model call and no new ledger row" || bad "daily cap left: $(cat "$LOG")"
out=$(run EVAL_DAILY_CAP_USD=20 --)
check "a higher EVAL_DAILY_CAP_USD lets it run" 0 $? "$out"
printf '2020-01-01T01:00:00Z\tx/y\tregression\tgroup\t99\t0\tpass\ttrue\tm\t\n' >"$LEDGER"
out=$(run --)
check "rows from another day do not count" 0 $? "$out"

echo "=== where runs keep their workspaces ==="
out=$(run EVAL_TMPDIR=/tmp/eval-x --)
check "EVAL_TMPDIR under /tmp is refused" 2 $? "$out" 'outside /tmp'
out=$(run EVAL_TMPDIR="$R/scratch" --)
check "EVAL_TMPDIR inside the repository is refused" 2 $? "$out" 'outside this repository'
out=$(run EVAL_TMPDIR=relative/dir --)
check "a relative EVAL_TMPDIR is refused" 2 $? "$out"

echo "=== usage ==="
out=$(env -u CLAUDE_CODE_SESSION_ID bash "$RUN" --root "$R" 2>&1)
check "no --group" 2 $? "$out" 'make eval GROUP='
out=$(env -u CLAUDE_CODE_SESSION_ID bash "$RUN" --root "$R" --group ticket-auto-pipeline/nope 2>&1)
check "a group that does not exist" 2 $? "$out"
out=$(run -- --suite everything)
check "an unknown suite" 2 $? "$out"
out=$(run -- --runs 0)
check "--runs 0" 2 $? "$out"
out=$(run EVAL_JOBS=20 --)
check "EVAL_JOBS out of range" 2 $? "$out"
out=$(run EVAL_CLAUDE_BIN=/no/such/claude --)
check "a missing claude binary" 2 $? "$out" 'claude binary not found'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
