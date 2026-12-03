#!/usr/bin/env bash
# Tests for scripts/eval-grade.sh — reviewer eval results are graded by the
# production parser and the group's labels (reviewer-eval-harness). No model
# call: results come from each case's committed expected/ file or from a stub
# `claude` that writes the same result JSON and traces a real run does.
# Usage: bash scripts/tests/test-eval-grade.sh
set -uo pipefail
# shellcheck source=scripts/tests/eval-test-lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/eval-test-lib.sh"
GRADE="$ROOT/scripts/eval-grade.sh"
g() { bash "$GRADE" --root "$R" --group "$GRP" "$@" 2>&1; }
# stub <scenario> <tag> <runs> — a stub run of the copied group; prints the result path.
stub() {
  local out="$TMP/res-$RANDOM.json"
  STUB_SCENARIO="$1" TMPDIR="$CACHE" STUB_RESULT_DIR="${STUB_RESULT_DIR:-}" bash "$STUB" plugin eval "$R/ticket-auto-pipeline" \
    --eval-dir evals/dor-semantic --tag "$2" --runs "$3" --json "$out" >/dev/null 2>&1
  echo "$out"
}

echo "=== this repository: the committed reference results pass their labels ==="
for gdir in "$ROOT"/*/evals/*/; do
  [ -f "$gdir/labels.tsv" ] || continue
  id="$(basename "$(dirname "$(dirname "$gdir")")")/$(basename "$gdir")"
  out=$(bash "$GRADE" --group "$id" --expected 2>&1)
  check "$id: --expected passes" 0 $? "$out" 'eval-grade: PASS'
done

echo "=== --expected: a wrong reference result fails ==="
E27="$GD/$C27/expected/scan-result.txt"
E25="$GD/$C25/expected/scan-result.txt"
E28="$GD/$C28/expected/scan-result.txt"
ES="$GD/$S27/expected/scan-result.txt"
cp "$E27" "$TMP/e27" && cp "$E25" "$TMP/e25" && cp "$E28" "$TMP/e28" && cp "$ES" "$TMP/es"
restore() { cp "$TMP/e27" "$E27" && cp "$TMP/e25" "$E25" && cp "$TMP/e28" "$E28" && cp "$TMP/es" "$ES"; }
out=$(g --expected)
check "the copied group passes" 0 $? "$out"
sed -i 's/^FINDING_1_CODE: TEST_DATA_GAP/FINDING_1_CODE: EDGE_CASE_GAP/' "$E27"
out=$(g --expected)
check "the labelled code missing fails, and says what was expected" 1 $? "$out" 'expected TEST_DATA_GAP on .*got \[EDGE_CASE_GAP on "- \[ \] Duplicating'
restore
# A locus the finding does not quote fails, and the message shows what was quoted.
cp "$GD/labels.tsv" "$TMP/labels"
awk -F'\t' -v OFS='\t' -v c="$C27" '$1 == c && $2 == "present" { $4 = "Archiving a handover from its detail page" } { print }' "$TMP/labels" >"$GD/labels.tsv"
out=$(g --expected)
check "the right code on another line fails, and shows the quote it got" 1 $? "$out" 'expected TEST_DATA_GAP on "Archiving.*got \[TEST_DATA_GAP on "- \[ \] Duplicating'
cp "$TMP/labels" "$GD/labels.tsv"
sed -i 's/^FINDING_1_QUOTE: .*/FINDING_1_QUOTE: - [ ] Users without the supervisor role do not see the Duplicate action/' "$E27"
out=$(g --expected)
if grep -qF 'Users without the supervisor role do not see the Duplicate action' "$GD/$C27/fixtures/body.md"; then
  check "the right code on another criterion is not a hit" 1 $? "$out" 'expected TEST_DATA_GAP on'
else
  check "a quote that is not in the body fails" 1 $? "$out" 'a quote is not in the body'
fi
restore
sed -i 's/^FINDING_1_QUOTE: .*/FINDING_1_QUOTE: this sentence is nowhere in the ticket body/' "$E27"
out=$(g --expected)
check "a quote that is not in the body fails" 1 $? "$out" 'a quote is not in the body'
restore
sed -i '/^=== END DOR_SEMANTIC_SCAN ===/d' "$E27"
out=$(g --expected)
check "a block the production parser rejects fails" 1 $? "$out" 'parser rejected the block'
restore
cp "$TMP/e28" "$E25"
out=$(g --expected)
check "a finding on the clean control fails (quote not in its body, or a finding at all)" 1 $? "$out" 'dor-semantic-scan-25 .* NO '
restore
cp "$TMP/e27" "$E28"
sed -i 's/^FINDING_1_QUOTE: .*/FINDING_1_QUOTE: - [ ] The account locks after 5 failed sign-in attempts/' "$E28"
out=$(g --expected)
check "a code labelled absent fails when raised" 1 $? "$out" 'expected no TEST_DATA_GAP'
restore
cp "$TMP/e27" "$ES"
out=$(g --expected)
check "a broken prompt whose result still meets the base case is NOT detected" 1 $? "$out" 'not detected'
restore
rm "$E25"
out=$(g --expected)
check "a case with no reference result fails" 1 $? "$out" 'no expected/scan-result.txt'
restore

echo "=== --result: runs are read from their traces ==="
res=$(stub pass regression 3)
out=$(g --result "$res" --suite regression --json-out "$TMP/v.json")
check "three good runs of every regression case pass" 0 $? "$out" 'eval-grade: PASS'
[ "$(jq -r '.pass' "$TMP/v.json")" = true ] && [ "$(jq '.cases | length' "$TMP/v.json")" = 3 ] &&
  [ "$(jq -r '[.cases[].runs] | unique | join(",")' "$TMP/v.json")" = 3 ] &&
  ok "--json-out holds the verdict and the run counts" || bad "--json-out: $(cat "$TMP/v.json")"
mkdir -p "$TMP/over"
sed 's/^FINDING_1_CODE: TEST_DATA_GAP/FINDING_1_CODE: EDGE_CASE_GAP/' "$TMP/e27" >"$TMP/over/$C27.2.txt"
res=$(STUB_RESULT_DIR="$TMP/over" stub pass regression 3)
out=$(g --result "$res" --suite regression)
check "one bad run of three fails the case (every run must pass)" 1 $? "$out" '2 of 3 runs passed'
res=$(stub oneRun regression 3)
out=$(g --result "$res" --suite regression)
check "one run where three are needed fails" 1 $? "$out" '1 run\(s\), needs 3'
out=$(g --result "$res" --suite regression --min-runs 1)
check "--min-runs lowers the bar for an iteration run" 0 $? "$out"
res=$(stub reworded regression 3)
out=$(g --result "$res" --suite regression)
check "a spawn prompt that was not passed verbatim fails the run" 1 $? "$out" 'not sent the case.s spawn prompt verbatim'
res=$(stub outerwrite regression 3)
out=$(g --result "$res" --suite regression)
check "a result the outer session wrote itself fails the run" 1 $? "$out" 'the agent wrote no scan-result.txt'
res=$(stub apierror regression 3)
out=$(g --result "$res" --suite regression)
check "a run that ended with an error fails" 1 $? "$out" 'run error: ended on an API error'
res=$(stub skipped regression 3)
out=$(g --result "$res" --suite regression)
check "a run whose paid graders were skipped fails" 1 $? "$out" 'skipped this run.s paid graders'
res=$(stub pass regression 3)
jq '.cases[0].arms.with[0].tracePath = "/nonexistent/trace.jsonl"' "$res" >"$TMP/notrace.json"
out=$(g --result "$TMP/notrace.json" --suite regression)
check "a run with no readable trace fails" 1 $? "$out" 'no trace for the run'
res=$(stub dropcase regression 3)
out=$(g --result "$res" --suite regression)
check "a regression case the result does not hold fails" 1 $? "$out" 'does not hold this regression case'
out=$(g --result "$res" --suite regression --allow-missing)
check "--allow-missing accepts it (a --case run)" 0 $? "$out"

echo "=== sensitivity and recall ==="
res=$(stub pass sensitivity 3)
out=$(g --result "$res" --suite sensitivity)
check "a broken prompt whose result fails the base case is detected" 0 $? "$out" 'detected: expected TEST_DATA_GAP'
cp "$TMP/e27" "$TMP/over/$S27.txt"
res=$(STUB_RESULT_DIR="$TMP/over" stub pass sensitivity 3)
out=$(g --result "$res" --suite sensitivity)
check "a broken prompt that changes nothing is not detected" 1 $? "$out" 'was not detected in any of 3'
cp "$TMP/es" "$TMP/over/$S27.2.txt"
res=$(STUB_RESULT_DIR="$TMP/over" stub pass sensitivity 3)
out=$(g --result "$res" --suite sensitivity)
check "one detecting run is enough" 0 $? "$out"
rm -f "$TMP/over/$S27".*
cp -r "$GD/$C28" "$GD/recall-28"
sed -i -e 's/^name: .*/name: dor-semantic-recall-28/' -e 's/^tags: .*/tags: [recall, dor-semantic]/' "$GD/recall-28/case.yaml"
printf 'recall-28\tpresent\tTEST_DATA_GAP\t\n' >>"$GD/labels.tsv"
res=$(stub pass recall 3)
out=$(g --result "$res" --suite recall)
check "a recall case that misses is listed and does not fail" 0 $? "$out" 'dor-semantic-recall-28 .* NO '
out=$(g --expected)
check "with a recall case in the group, the group still passes" 0 $? "$out"
res=$(stub pass regression 3)
out=$(g --result "$res")
check "with no --suite, every case the result holds is graded" 0 $? "$out" 'all suites'

echo "=== inputs it refuses (exit 2) ==="
res=$(stub pass regression 3)
jq '.cases[0].name = "some-other-case"' "$res" >"$TMP/unknown.json"
out=$(g --result "$TMP/unknown.json")
check "a result holding a case of another group" 2 $? "$out" 'does not have: some-other-case'
out=$(g)
check "neither --result nor --expected" 2 $? "$out"
out=$(g --expected --result "$res")
check "both --result and --expected" 2 $? "$out"
out=$(g --result "$TMP/no-such.json")
check "a missing result file" 2 $? "$out"
echo '{}' >"$TMP/empty.json"
out=$(g --result "$TMP/empty.json")
check "a file that is not a plugin eval result" 2 $? "$out"
out=$(bash "$GRADE" --root "$R" --group nope --expected 2>&1)
check "a group without <plugin>/<group> shape" 2 $? "$out"
out=$(bash "$GRADE" --root "$R" --group ticket-auto-pipeline/nope --expected 2>&1)
check "a group that does not exist" 2 $? "$out"
out=$(g --expected --suite everything)
check "an unknown suite" 2 $? "$out"
sed -i 's/^tags: .*/tags: [dor-semantic]/' "$GD/$C25/case.yaml"
out=$(g --expected)
check "a case with no suite tag" 2 $? "$out" 'no suite tag'

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
