#!/usr/bin/env bash
# Tests for scripts/eval-recall-report.sh — recall and false-alarm numbers for
# a group's recall set, and the frozen holdout (reviewer-eval-harness). No
# model call: the results come from a stub `claude` that "writes" stored
# sample results chosen per case and per run.
# Usage: bash scripts/tests/test-eval-recall-report.sh
set -uo pipefail
# shellcheck source=scripts/tests/eval-test-lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/eval-test-lib.sh"
REPORT="$ROOT/scripts/eval-recall-report.sh"
LABELS="$GD/recall-labels.tsv"
DIGEST="$GD/recall-holdout.sha256"
SAMPLES="$TMP/samples"
mkdir -p "$SAMPLES"
report() { bash "$REPORT" --root "$R" --group "$GRP" "$@" 2>&1; }
locus_of() { awk -F'\t' -v c="$1" '$1 == c { print $4 }' "$LABELS"; }
# hit <case> [<run>] — a stored result that raises TEST_DATA_GAP on the
# planted line of that case, for every run or for one.
hit() {
  sed "s|^FINDING_1_QUOTE: .*|FINDING_1_QUOTE: - [ ] $(locus_of "$1")|" "$GD/$C27/expected/scan-result.txt" >"$SAMPLES/$1${2:+.$2}.txt"
}
# alarm <case> <run> — raises TEST_DATA_GAP on the first criterion of a control.
alarm() {
  local line
  line=$(grep -m1 '^- \[ \] ' "$GD/$1/fixtures/body.md")
  sed "s|^FINDING_1_QUOTE: .*|FINDING_1_QUOTE: ${line}|" "$GD/$C27/expected/scan-result.txt" >"$SAMPLES/$1.$2.txt"
}
# stub_recall <runs> — a stub recall run over the stored samples; prints the result path.
stub_recall() {
  local out="$TMP/recall-$RANDOM.json"
  STUB_RESULT_DIR="$SAMPLES" TMPDIR="$CACHE" bash "$STUB" plugin eval "$R/ticket-auto-pipeline" \
    --eval-dir evals/dor-semantic --tag recall --runs "$1" --json "$out" >/dev/null 2>&1
  echo "$out"
}

echo "=== the recall set of this repository ==="
n_seed=$(awk -F'\t' '$0 !~ /^#/ && $2 == "present"' "$ROOT/ticket-auto-pipeline/evals/dor-semantic/recall-labels.tsv" | wc -l)
n_ctrl=$(awk -F'\t' '$0 !~ /^#/ && $2 == "absent"' "$ROOT/ticket-auto-pipeline/evals/dor-semantic/recall-labels.tsv" | wc -l)
n_base=$(awk -F'\t' '$0 !~ /^#/ { print $6 }' "$ROOT/ticket-auto-pipeline/evals/dor-semantic/recall-labels.tsv" | sort -u | wc -l)
[ "$n_seed" -ge 30 ] && [ "$n_ctrl" -ge 10 ] && [ "$n_base" -ge 6 ] && ok "at least 30 seeds, 10 controls and 6 bases ($n_seed, $n_ctrl, $n_base)" ||
  bad "recall set too small: $n_seed seeds, $n_ctrl controls, $n_base bases"
awk -F'\t' '$0 !~ /^#/ && $2 == "present" && ($4 == "" || $8 == "")  { f = 1 } END { exit f }' "$ROOT/ticket-auto-pipeline/evals/dor-semantic/recall-labels.tsv" &&
  ok "every seed has a locus line and a description" || bad "a seed lacks a locus or a description"
hold=$(awk -F'\t' '$0 !~ /^#/ && $2 == "present" && $5 == "holdout"' "$ROOT/ticket-auto-pipeline/evals/dor-semantic/recall-labels.tsv" | wc -l)
[ $((hold * 4)) -ge "$n_seed" ] && [ $((hold * 2)) -le "$n_seed" ] && ok "about a third of the seeds are holdout ($hold of $n_seed)" || bad "holdout share: $hold of $n_seed"
both=$(awk -F'\t' '$0 !~ /^#/ { s[$6] = s[$6] " " $5 } END { for (b in s) if (s[b] ~ /dev/ && s[b] ~ /holdout/) print b }' "$ROOT/ticket-auto-pipeline/evals/dor-semantic/recall-labels.tsv")
[ -z "$both" ] && ok "a base is wholly development or wholly holdout" || bad "bases in both splits: $both"
miss=0
while IFS=$'\t' read -r c _ _ locus _; do
  grep -qxF -e "- [ ] $locus" "$ROOT/ticket-auto-pipeline/evals/dor-semantic/$c/fixtures/body.md" || miss=$((miss + 1))
done < <(awk -F'\t' '$0 !~ /^#/ && $2 == "present"' "$ROOT/ticket-auto-pipeline/evals/dor-semantic/recall-labels.tsv")
[ "$miss" = 0 ] && ok "every seed's locus is an acceptance criterion of its body" || bad "$miss seed(s) whose locus is not in the body"
out=$(bash "$REPORT" --group ticket-auto-pipeline/dor-semantic --check-holdout 2>&1)
check "the committed holdout digest matches the committed labels" 0 $? "$out" 'holdout digest OK'

echo "=== the report over stored sample results ==="
for v in drop1 drop2 drop3 add1 add2; do hit "recall-invoice-void-$v"; done
hit recall-bin-transfer-drop1
hit recall-bin-transfer-drop2 1
hit recall-appointment-reschedule-add1
hit recall-appointment-reschedule-add2 2
echo "not a result block" >"$SAMPLES/recall-appointment-reschedule-add2.1.txt"
alarm recall-invoice-void-ctl 1
res=$(stub_recall 2)
out=$(report --result "$res" --model claude-test-model --out "$TMP/report.md")
check "the report is written (exit 0)" 0 $? "$out" '^# Recall report — ticket-auto-pipeline/dor-semantic — TEST_DATA_GAP'
dev=$(sed -n '/^## Development split/,/^## Holdout split/p' <<<"$out")
hold=$(sed -n '/^## Holdout split/,$p' <<<"$out")
grep -qE '^- \*\*Recall: 4[23]%\*\* \(20 of 20 seeds with a valid run; 90% interval [0-9]+% to [0-9]+% over 4 bases\)' <<<"$dev" &&
  ok "development recall is the mean seed hit rate (8.5 of 20), with an interval over 4 bases" || bad "dev recall line: $(grep Recall <<<"$dev")"
grep -qF '| invoice-void | 5 | 100% |' <<<"$dev" && grep -qF '| bin-transfer | 5 | 30% |' <<<"$dev" &&
  grep -qF '| appointment-reschedule | 5 | 40% |' <<<"$dev" && grep -qF '| waitlist-promote | 5 | 0% |' <<<"$dev" &&
  ok "recall per base" || bad "per-base rows: $(grep '^| ' <<<"$dev")"
grep -qF 'Stability: 8 seeds hit in every run, 1 in some runs, 11 in none' <<<"$dev" && ok "stability counts" || bad "stability: $(grep Stability <<<"$dev")"
grep -qF 'Runs: 40, of which 1 not valid (left out)' <<<"$dev" && ok "a run with a rejected result is not valid and left out of the rate" || bad "runs: $(grep 'Runs:' <<<"$dev")"
grep -qF '`recall-waitlist-promote-drop1` — prerequisite removed' <<<"$dev" && ! grep -qF '`recall-bin-transfer-drop2`' <<<"$dev" &&
  ok "seeds never hit are listed with their description; a seed hit once is not" || bad "never-hit list wrong"
grep -qF '**False alarms: 6%** (1 of 16 valid control runs raised TEST_DATA_GAP; 8 of 8 controls ran)' <<<"$dev" &&
  grep -qF '  - `recall-invoice-void-ctl`' <<<"$dev" && ok "false alarms, with the control that raised one" || bad "false alarms: $(grep -A2 'False alarms' <<<"$dev")"
grep -qE '^- \*\*Recall: 0%\*\* \(10 of 10 seeds' <<<"$hold" && grep -qF '0 of 8 valid control runs' <<<"$hold" &&
  ok "the holdout split is reported separately" || bad "holdout: $hold"
grep -qF 'Model: claude-test-model' <<<"$out" && grep -q 'Seeds are synthetic' <<<"$out" && ok "it names the model and says the seeds are synthetic" || bad "header/footer missing"
[ -s "$TMP/report.md" ] && grep -q '^## Holdout split' "$TMP/report.md" && ok "--out writes the same report to a file" || bad "--out wrote nothing"
res1=$(STUB_RESULT_DIR="$SAMPLES" TMPDIR="$CACHE" bash -c 'out="$1/one.json"; bash "$2" plugin eval "$3/ticket-auto-pipeline" --eval-dir evals/dor-semantic --tag recall --case "dor-semantic-recall-invoice-void-*" --runs 1 --json "$out" >/dev/null 2>&1; echo "$out"' _ "$TMP" "$STUB" "$R")
out=$(report --result "$res1")
check "a result holding one base only still reports" 0 $? "$out" 'no interval: one base only'
grep -q 'No seed of this split has a valid run' <<<"$out" && ok "a split with no run says so instead of printing 0%" || bad "empty split: $out"

echo "=== the holdout is frozen ==="
cp "$LABELS" "$TMP/labels.keep"
cp "$DIGEST" "$TMP/digest.keep"
sed -i 's/^\(recall-invoice-void-drop1\tpresent\tTEST_DATA_GAP\t\).*\(\tdev\t.*\)$/\1A different line\2/' "$LABELS"
out=$(report --result "$res")
check "a changed development label is allowed" 0 $? "$out"
cp "$TMP/labels.keep" "$LABELS"
sed -i 's/^\(recall-case-merge-drop1\tpresent\tTEST_DATA_GAP\t\).*\(\tholdout\t.*\)$/\1A different line\2/' "$LABELS"
out=$(report --result "$res")
check "a changed holdout label refuses the report (exit 3)" 3 $? "$out" 'holdout labels in ticket-auto-pipeline/evals/dor-semantic/recall-labels.tsv no longer match'
cp "$TMP/labels.keep" "$LABELS"
sed -i '/^recall-vehicle-service-due-ctl\t/d' "$LABELS"
out=$(report --result "$res")
check "a removed holdout control refuses it too" 3 $? "$out"
cp "$TMP/labels.keep" "$LABELS"
sed -i 's/^\(recall-case-merge-drop1\t.*\tprerequisite removed: \).*/\1reworded description/' "$LABELS"
out=$(report --result "$res")
check "a reworded holdout description is allowed (only case, expectation, code and locus are frozen)" 0 $? "$out"
cp "$TMP/labels.keep" "$LABELS"
mv "$DIGEST" "$TMP/digest.moved"
out=$(report --result "$res")
check "no digest file refuses the report and names --freeze" 3 $? "$out" '\-\-freeze'
out=$(report --freeze)
check "--freeze records the digest" 0 $? "$out" 'froze 14 holdout rows'
cmp -s "$DIGEST" "$TMP/digest.keep" && ok "and it is the committed one for unchanged labels" || bad "refrozen digest differs: $(cat "$DIGEST")"
sed -i 's/^\(recall-case-merge-drop1\tpresent\tTEST_DATA_GAP\t\).*\(\tholdout\t.*\)$/\1A different line\2/' "$LABELS"
out=$(report --freeze)
check "refreezing over changed labels warns that earlier holdout numbers are void" 0 $? "$out" 'every earlier holdout number is void'
cp "$TMP/labels.keep" "$LABELS"
cp "$TMP/digest.keep" "$DIGEST"

echo "=== make eval SUITE=recall ==="
runner() {
  env -u CI -u GITHUB_ACTIONS -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION -u EVAL_AGENT_BUDGET_USD \
    EVAL_CLAUDE_BIN="$STUB" EVAL_TMPDIR="$CACHE" STUB_LOG="$TMP/stub.log" STUB_RESULT_DIR="$SAMPLES" "$@" \
    bash "$ROOT/scripts/eval-run.sh" --root "$R" --group "$GRP" --suite recall --runs 2 2>&1
}
: >"$TMP/stub.log"
out=$(runner)
check "over the daily cap by default: refused, and the message names EVAL_DAILY_CAP_USD" 3 $? "$out" 'may use \$20, over the daily cap of \$10 \(EVAL_DAILY_CAP_USD\)'
out=$(runner EVAL_DAILY_CAP_USD=30)
check "a recall run with low recall still exits 0 (measured, never gated)" 0 $? "$out" 'STAMPABLE: no \(a recall run does not stamp\)'
grep -A1 -xF 'ARG --max-cost-usd' "$TMP/stub.log" | grep -qxF 'ARG 20' && ok "the cap is recall_cap_usd from group.yaml" || bad "cap: $(grep -A1 max-cost "$TMP/stub.log")"
grep -q '^# Recall report' <<<"$out" && grep -q 'Model: claude-sonnet-5-5' <<<"$out" && ok "the run prints the recall report" || bad "no report in the run output"
rdir="$R/$(sed -n 's/^eval-run: cost .* results in //p' <<<"$out")"
[ -s "$rdir/recall-report.md" ] && ok "and keeps it as recall-report.md in the run directory" || bad "no recall-report.md in $rdir"
[ ! -f "$GD/stamp.tsv" ] && ok "a recall run writes no stamp" || bad "a recall run wrote a stamp"
sed -i 's/^\(recall-case-merge-drop1\tpresent\tTEST_DATA_GAP\t\).*\(\tholdout\t.*\)$/\1A different line\2/' "$LABELS"
: >"$TMP/stub.log"
out=$(runner EVAL_DAILY_CAP_USD=60)
check "with changed holdout labels the run is refused before the model call" 3 $? "$out" 'no longer match'
[ ! -s "$TMP/stub.log" ] && ok "no model call" || bad "the stub was called"
cp "$TMP/labels.keep" "$LABELS"

echo "=== usage ==="
out=$(report)
check "no --result, --freeze or --check-holdout" 2 $? "$out"
out=$(report --result "$TMP/no-such.json")
check "a missing result file" 2 $? "$out"
out=$(bash "$REPORT" --root "$R" --group nope --check-holdout 2>&1)
check "a group without <plugin>/<group> shape" 2 $? "$out"
mv "$LABELS" "$TMP/labels.moved"
out=$(report --check-holdout)
check "a group with no recall set" 2 $? "$out" 'has no recall set'
mv "$TMP/labels.moved" "$LABELS"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
