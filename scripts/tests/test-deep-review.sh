#!/usr/bin/env bash
# test-deep-review.sh — self-test for scripts/deep-review/ (the monthly deep
# review). A stub `claude` (DEEP_REVIEW_CLAUDE_BIN) answers per run from a map
# file, so no real model is ever called. The runs use a throwaway git repo and
# a fixture units.tsv (DEEP_REVIEW_KIT); one case checks the real units.tsv
# against this repository.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUT="$SCRIPT_DIR/../deep-review/deep-review.sh"
DRLIB="$SCRIPT_DIR/../deep-review/drlib.py"
MUTATE="$SCRIPT_DIR/../deep-review/mutate.py"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

PASS=0
FAIL=0
_ok() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
_ko() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}
_assert() { # desc, command...
  local desc="$1"
  shift
  if "$@"; then _ok "$desc"; else _ko "$desc"; fi
}
_has() { grep -qF -- "$2" "$1"; }
_hasnt() { ! grep -qF -- "$2" "$1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unset CI DEEP_REVIEW_KIT ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX

# ── Case 1: the real units.tsv covers every code file of this repository ────
python3 "$DRLIB" --root "$REPO_ROOT" units --check >/dev/null 2>"$WORK/err"
_assert "real units.tsv: every tracked code file is in a unit, no unit is empty ($(head -3 "$WORK/err" | tr '\n' ' '))" [ $? -eq 0 ]
runs="$(python3 "$DRLIB" --root "$REPO_ROOT" select --state "$WORK/none" --full | wc -l)"
_assert "real kit: a full review lists more than 40 runs" [ "$runs" -gt 40 ]
_assert "real kit: every lens named in units.tsv and cross.tsv has a prompt" bash -c '
  cd "$1/../deep-review" || exit 1
  for l in $({ grep -v "^#" units.tsv | cut -f3 | tr "," "\n"; grep -v "^#" cross.tsv | cut -f2; } | sort -u) verify _common; do
    [ -s "prompts/$l.md" ] || { echo "no prompt for $l"; exit 1; }
  done' _ "$SCRIPT_DIR"

# ── Fixture: a small repository and a small kit ─────────────────────────────
R="$WORK/repo"
mkdir -p "$R/lib" "$R/tests" "$R/docs" "$WORK/kit"
cat >"$R/lib/a.sh" <<'A'
#!/usr/bin/env bash
is_one() {
  [ "$1" -eq 1 ] && echo one
  return 0
}
is_one "$@"
# 7
# 8
# 9
# 10
# 11
# 12
# 13
# 14
echo "the end of a.sh" >/dev/null
A
cat >"$R/lib/b.sh" <<'B'
#!/usr/bin/env bash
is_two() {
  if [ "$1" -eq 2 ]; then echo two; fi
  return 0
}
is_two "$@"
B
cat >"$R/lib/long.sh" <<'L'
#!/usr/bin/env bash
first_half() { echo a; }
x=1
y=2
second_half() { echo b; }
z=3
L
# A real test for a.sh and a hollow one for b.sh (it never looks at the output).
cat >"$R/tests/test-a.sh" <<'T'
#!/usr/bin/env bash
[ "$(bash lib/a.sh 1)" = "one" ] || exit 1
[ -z "$(bash lib/a.sh 2)" ] || exit 1
echo PASS
T
cat >"$R/tests/test-b.sh" <<'T'
#!/usr/bin/env bash
bash lib/b.sh 2 >/dev/null
echo ran
T
echo "notes" >"$R/docs/readme.md"
(cd "$R" && git init -q && git add -A && git -c user.name=t -c user.email=t@t commit -qm init)
printf 'ua\tunit a\tanalyzer,qa\tlib/a.sh lib/long.sh#1/2\n' >"$WORK/kit/units.tsv"
printf 'ub\tunit b\tanalyzer\tlib/* docs/*\n' >>"$WORK/kit/units.tsv"
printf 'x1\tarchitect\t*\tthe whole thing\tlib/\n' >"$WORK/kit/cross.tsv"
export DEEP_REVIEW_KIT="$WORK/kit"

# Stub claude: finds "RUN: <id>" in the prompt, looks the mode up in $STUB_MAP
# (<run>.<stage><TAB>mode) and answers. Every call is appended to $STUB_LOG.
STUB="$WORK/claude-stub"
cat >"$STUB" <<'STUBEOF'
#!/usr/bin/env bash
prompt="$(cat)"
run="$(printf '%s\n' "$prompt" | sed -n 's/^RUN: //p' | head -1)"
stage=review
case "$prompt" in *"VERIFY_RESULT v2"*) stage=verify ;; esac
echo "$run.$stage ARGS: $*" >>"$STUB_LOG"
mode="$(awk -F'\t' -v k="$run.$stage" '$1 == k {print $2}' "$STUB_MAP")"
_env() { jq -n --arg r "$1" '{type:"result",is_error:false,total_cost_usd:0.5,result:$r}'; }
case "$mode" in
clean) _env "Looked.
REVIEW_RESULT v1
RUN: $run
COVERAGE: 2/2; nothing left out
END" ;;
two)
  jq -cn --arg f "$PWD/lib/a.sh" '{type:"assistant",message:{content:[{type:"tool_use",name:"Read",input:{file_path:$f}}]}}'
  _env "REVIEW_RESULT v1
RUN: $run
COVERAGE: 1/2; long.sh not read
FINDING F1
SEVERITY: P1
KIND: bug
REF: lib/a.sh:3
QUOTE: [ \"\$1\" -eq 1 ] && echo one
LIVENESS: live, called at line 6
CLAIM: a non-number makes the test print an error
SCENARIO: is_one x prints an error to stderr and returns 0
TEST: tests/test-a.sh: call with x, assert exit 2
END_FINDING
FINDING F2
SEVERITY: P2
KIND: fail-open
REF: lib/a.sh:2
QUOTE: echo \"the end of a.sh\"
LIVENESS: live
CLAIM: the function always returns 0
SCENARIO: any input, exit 0
TEST: -
END_FINDING
END" ;;
badquote) _env "REVIEW_RESULT v1
RUN: $run
COVERAGE: 1/1; -
FINDING F1
SEVERITY: P3
KIND: hollow-test
REF: lib/b.sh:3
QUOTE: this text is not in the file
LIVENESS: live
CLAIM: made up
SCENARIO: none
TEST: -
END_FINDING
END" ;;
badkind) _env "REVIEW_RESULT v1
RUN: $run
COVERAGE: 1/1; -
FINDING F1
SEVERITY: P1
KIND: style
REF: lib/b.sh:3
QUOTE: if [ \"\$1\" -eq 2 ]
LIVENESS: live
CLAIM: x
SCENARIO: y
TEST: -
END_FINDING
END" ;;
noblock) _env "I found nothing worth a block." ;;
crash) exit 3 ;;
verdicts) _env "VERIFY_RESULT v2
RUN: $run
VERDICT|F1|CONFIRMED|P2|setting-off:SOME_FLAG|lib/a.sh:3 has no number check
VERDICT|F2|REFUTED|-|default|lib/a.sh:4 is the intended contract
END" ;;
known) _env "VERIFY_RESULT v2
RUN: $run
VERDICT|F1|KNOWN-LIMIT|-|default|docs/readme.md states it
END" ;;
*) exit 9 ;;
esac
STUBEOF
chmod +x "$STUB"
export DEEP_REVIEW_CLAUDE_BIN="$STUB" STUB_LOG="$WORK/stub.log" STUB_MAP="$WORK/stub.map"
_calls() { grep -c "$1" "$STUB_LOG" 2>/dev/null || true; }
_run() { bash "$SUT" --root "$R" --state "$WORK/state" --out "$WORK/out" --no-mutate "$@" >"$WORK/stdout" 2>"$WORK/stderr"; }

# ── Case 2: files, slices and coverage on the fixture ───────────────────────
python3 "$DRLIB" --root "$R" units --check >/dev/null 2>&1
_assert "fixture kit: units --check passes" [ $? -eq 0 ]
python3 "$DRLIB" --root "$R" files --unit ua >"$WORK/files"
_assert "a '#1/2' glob gives the unit the first half of the file" _has "$WORK/files" "$(printf 'lib/long.sh\t1\t3')"
python3 "$DRLIB" --root "$R" files --unit ub >"$WORK/files"
_assert "a plain glob does not take a file that is shared out in parts" _hasnt "$WORK/files" "lib/long.sh"
printf 'ua\tunit a\tanalyzer\tlib/a.sh\n' >"$WORK/kit2-units.tsv"
mkdir -p "$WORK/kit2" && cp "$WORK/kit2-units.tsv" "$WORK/kit2/units.tsv" && cp "$WORK/kit/cross.tsv" "$WORK/kit2/"
DEEP_REVIEW_KIT="$WORK/kit2" python3 "$DRLIB" --root "$R" units --check >/dev/null 2>"$WORK/err"
_assert "a code file outside every unit fails the check" [ $? -eq 1 ]
_assert "…and is named" _has "$WORK/err" "UNASSIGNED	lib/b.sh"

# ── Case 3: --list starts nothing; CI is refused ────────────────────────────
: >"$STUB_LOG"
: >"$STUB_MAP"
bash "$SUT" --root "$R" --state "$WORK/state" --full --list >"$WORK/stdout" 2>/dev/null
_assert "--list --full prints 4 runs (ua.analyzer, ua.qa, ub.analyzer, x1.architect)" [ "$(wc -l <"$WORK/stdout")" -eq 4 ]
_assert "--list starts no agent" [ ! -s "$STUB_LOG" ]
CI=true bash "$SUT" --root "$R" --state "$WORK/state" --full >/dev/null 2>"$WORK/stderr"
_assert "CI set: exit 2" [ $? -eq 2 ]
_assert "CI set: no agent started" [ ! -s "$STUB_LOG" ]

# ── Case 4: a full run with every kind of answer ────────────────────────────
cat >"$STUB_MAP" <<'M'
ua.analyzer.review	two
ua.analyzer.verify	verdicts
ua.qa.review	clean
ub.analyzer.review	badquote
ub.analyzer.verify	known
x1.architect.review	noblock
M
_run --full
_assert "one malformed run: exit 1" [ $? -eq 1 ]
_assert "the facts file of a unit is written" [ -s "$WORK/out/facts/ua.md" ]
_assert "facts: a.sh has a test that names it" _has "$WORK/out/facts/ua.md" "tests/test-a.sh"
_assert "review agents get read-only tools" _has "$STUB_LOG" "--tools Read,Grep,Glob"
_assert "qa runs on the fast model" grep -q '^ua.qa.review ARGS:.*--model sonnet' "$STUB_LOG"
_assert "analyzer runs on the deep model" grep -q '^ua.analyzer.review ARGS:.*--model opus' "$STUB_LOG"
_assert "a clean run needs no verify agent" [ "$(_calls '^ua.qa.verify')" -eq 0 ]
_assert "a clean run's verify is ok with 0" _has "$WORK/out/results.tsv" "$(printf 'ua.qa\tverify\tok\t0')"
_assert "no result block: not run, never clean" _has "$WORK/out/results.tsv" "$(printf 'x1.architect\treview\tnot_run:malformed')"
_assert "…and its verify is not run either" _has "$WORK/out/results.tsv" "$(printf 'x1.architect\tverify\tnot_run:no-review')"
_assert "ref check: quote at the cited line is ok" grep -q "$(printf 'F1\tP1\tbug\tlib/a.sh:3\tok')" "$WORK/out/res/ua.analyzer.findings.tsv"
_assert "ref check: quote on another line is moved, with the true line" grep -q "$(printf 'F2\tP2\tfail-open\tlib/a.sh:15\tmoved')" "$WORK/out/res/ua.analyzer.findings.tsv"
_assert "ref check: text that is not in the file is quote-missing" grep -q "$(printf 'lib/b.sh:3\tquote-missing')" "$WORK/out/res/ub.analyzer.findings.tsv"
_assert "report: the confirmed finding is ranked" grep -q '| 1 | P2 (reviewer P1, verifier P2) | CONFIRMED | analyzer | `lib/a.sh:3`' "$WORK/out/README.md"
_assert "report: the refuted finding is not ranked" bash -c '! sed -n "/^## Ranked/,/^## Detail/p" "$1" | grep -q "always returns 0"' _ "$WORK/out/README.md"
_assert "report: the refuted finding is listed as refuted" bash -c 'sed -n "/^## Refuted/,/^## Known/p" "$1" | grep -q "always returns 0"' _ "$WORK/out/README.md"
_assert "report: the known limit is listed apart" bash -c 'sed -n "/^## Known limits/,/^## Not run/p" "$1" | grep -q "made up"' _ "$WORK/out/README.md"
_assert "report: the run that did not run is named" _has "$WORK/out/README.md" "- x1.architect (review): malformed"
_assert "ledger: the confirmed finding is open, at the lower of the two ratings" grep -q "$(printf '\topen\tP2\tua\tbug\tlib/a.sh:3')" "$WORK/state/ledger.tsv"
_assert "report: the verifier's own liveness is shown" _has "$WORK/out/README.md" "setting-off:SOME_FLAG"
_assert "report: files opened, counted by script from the agent's Read calls" _has "$WORK/out/README.md" "Opened with the Read tool, by script: 1 of"
_assert "report: the file nobody opened is named" grep -q '^- ua (1): `lib/long.sh`' "$WORK/out/README.md"
_assert "report: files read against files in scope" _has "$WORK/out/README.md" "Reviewers say they read"
_assert "the verifier is not given the reviewer's scenario" _hasnt "$WORK/out/raw/ua.analyzer.claims.txt" "prints an error to stderr"
_assert "…nor the reviewer's severity" _hasnt "$WORK/out/raw/ua.analyzer.claims.txt" "P1"
_assert "a function and its caller are one defect; far-apart lines of another function are not" python3 - "$DRLIB" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("drlib", sys.argv[1]); d = importlib.util.module_from_spec(spec); spec.loader.exec_module(d)
import os, tempfile
root = tempfile.mkdtemp()
body = ["update_phase() {", "  :", "}"] + ["# %d" % i for i in range(100)] + ["run_cycle() {", "  update_phase x", "}"] + ["# %d" % i for i in range(100)] + ["other_thing() {", "  true", "}"]
open(os.path.join(root, "f.sh"), "w").write("\n".join(body) + "\n")
mk = lambda line, quote: {"ref": "f.sh:%d" % line, "quote": quote, "claim": "c"}
g = d.cluster([mk(2, "  : the body of it"), mk(105, "  self.update_phase(x)"), mk(206, "  true and nothing else")], root)
sys.exit(0 if sorted(len(x["items"]) for x in g) == [1, 2] else 1)
PY
_assert "ledger: the refuted finding is refuted" grep -q "$(printf '\trefuted\tP2\tua')" "$WORK/state/ledger.tsv"
_assert "baseline: a unit whose runs all ran is recorded" grep -q '^ua	' "$WORK/state/baseline.tsv"
_assert "baseline: unit ub ran too" grep -q '^ub	' "$WORK/state/baseline.tsv"
_assert "a claim with & in it reaches the verifier as it is" _has "$WORK/out/raw/ua.analyzer.verify.prompt" '[ "$1" -eq 1 ] && echo one'
_assert "no placeholder is left in a prompt" bash -c '! grep -qE "\{(RUN|SCOPE|FILES|FACTS|SPECS|CLAIMS)\}" "$1"/raw/*.prompt' _ "$WORK/out"
_assert "the spend is summed from the agents' answers" _has "$WORK/stderr" 'usage $3 at API prices'

# ── Case 5: --resume runs only what did not run ─────────────────────────────
: >"$STUB_LOG"
sed -i 's/^x1.architect.review\tnoblock/x1.architect.review\tclean/' "$STUB_MAP"
_run --full --resume
_assert "resume: exit 0 once every run ran" [ $? -eq 0 ]
_assert "resume: only the failed review ran again" [ "$(_calls 'review ARGS')" -eq 1 ]
_assert "resume: no verify agent for runs that were verified" [ "$(_calls 'verify ARGS')" -eq 0 ]

# ── Case 6: the next month ──────────────────────────────────────────────────
_assert "nothing changed, rotate 0: nothing is selected" [ -z "$(python3 "$DRLIB" --root "$R" select --state "$WORK/state" --rotate 0)" ]
_assert "nothing changed, rotate 1: one unit and the cross run" [ "$(python3 "$DRLIB" --root "$R" select --state "$WORK/state" --rotate 1 | cut -f1 | sort -u | wc -l)" -eq 2 ]
echo "# changed" >>"$R/lib/b.sh"
(cd "$R" && git -c user.name=t -c user.email=t@t commit -qam change)
python3 "$DRLIB" --root "$R" select --state "$WORK/state" --rotate 0 >"$WORK/sel"
_assert "a changed file selects its unit" _has "$WORK/sel" "ub	analyzer"
_assert "…and not the unchanged unit" _hasnt "$WORK/sel" "ua	"
: >"$STUB_LOG"
cat >"$STUB_MAP" <<'M'
ua.analyzer.review	two
ua.analyzer.verify	verdicts
M
DEEP_REVIEW_DATE=2099-01-01 bash "$SUT" --root "$R" --state "$WORK/state" --out "$WORK/out2" --no-mutate --only ua --lens analyzer >/dev/null 2>&1
_assert "second run: the same finding is 'still open since'" _has "$WORK/out2/README.md" "still open since"
bash "$SUT" --root "$R" --state "$WORK/state" --out "$WORK/out" --resume --stage synth >/dev/null 2>&1
_assert "a second report of the same day keeps 'new'" _hasnt "$WORK/out/README.md" "still open since"
_assert "a resumed run keeps the commit it started on" grep -q "^Commit \`$(cut -c1-10 "$WORK/out/sha")\`" "$WORK/out/README.md"
_assert "…which is not the newer HEAD" [ "$(head -1 "$WORK/out/sha")" != "$(git -C "$R" rev-parse HEAD)" ]
_assert "a finding in a file that is not code does not break the report" python3 -c 'import importlib.util,sys;s=importlib.util.spec_from_file_location("d",sys.argv[1]);d=importlib.util.module_from_spec(s);s.loader.exec_module(d);sys.exit(0 if len(d.cluster([{"ref":"docs/readme.md:1","quote":"notes","claim":"c"}],sys.argv[2]))==1 else 1)' "$DRLIB" "$R"
_assert "second run: the facts file names the file the last review did not open" grep -A4 '^## Not opened in the last review' "$WORK/out2/facts/ua.md" | grep -qF 'lib/long.sh'
_assert "second run: the facts file lists what is already known" _has "$WORK/out2/facts/ua.md" "[open, P2]"
_assert "ledger: one row per finding, not two" [ "$(grep -c 'lib/a.sh:3' "$WORK/state/ledger.tsv")" -eq 1 ]
# A row a verifier called a documented limit is not under "Already known": it
# is listed apart, with the date of that verdict, and may be reported again.
python3 "$DRLIB" --root "$R" facts --unit ub --state "$WORK/state" --out "$WORK/facts-ub.md"
kl_date="$(awk -F'\t' '$4 == "known-limit" && $6 == "ub" { print $3 }' "$WORK/state/ledger.tsv" | head -1)"
_assert "ledger: unit ub has a known-limit row with a date" [ -n "$kl_date" ]
_assert "facts: a known-limit row is not under 'Already known'" bash -c '! sed -n "/^## Already known/,/^## Called a documented limit/p" "$1" | grep -q "lib/b.sh"' _ "$WORK/facts-ub.md"
_assert "facts: it is listed apart, with the date of the verdict" bash -c 'sed -n "/^## Called a documented limit/,\$p" "$1" | grep -qF -- "- [$2, " && sed -n "/^## Called a documented limit/,\$p" "$1" | grep -q "lib/b.sh"' _ "$WORK/facts-ub.md" "$kl_date"
_assert "facts: the reviewer may report it again when no document states it" _has "$WORK/facts-ub.md" "Report one again if you cannot find the document that states it"
_assert "facts: a unit with no such row says so" bash -c 'sed -n "/^## Called a documented limit/,\$p" "$1" | grep -qx "None."' _ "$WORK/out2/facts/ua.md"
_assert "report: a person is asked to confirm each known limit" bash -c 'sed -n "/^## Known limits/,/^## Not run/p" "$1" | grep -q "Confirm each"' _ "$WORK/out/README.md"

# ── Case 7: failures of the agent itself ────────────────────────────────────
: >"$STUB_LOG"
cat >"$STUB_MAP" <<'M'
ua.analyzer.review	crash
ua.qa.review	badkind
M
bash "$SUT" --root "$R" --state "$WORK/state3" --out "$WORK/out3" --no-mutate --only ua >/dev/null 2>&1
_assert "agent exits non-zero with no output: not run" _has "$WORK/out3/results.tsv" "$(printf 'ua.analyzer\treview\tnot_run:exit-3')"
_assert "a kind outside the list: malformed, not run" _has "$WORK/out3/results.tsv" "$(printf 'ua.qa\treview\tnot_run:malformed')"
_assert "baseline: a unit with a run that did not run is not recorded" bash -c '! grep -q "^ua	" "$1"' _ "$WORK/state3/baseline.tsv"
: >"$STUB_LOG"
cat >"$STUB_MAP" <<'M'
ua.qa.review	clean
M
bash "$SUT" --root "$R" --state "$WORK/state5" --out "$WORK/out5" --no-mutate --only ua --lens qa >/dev/null 2>&1
_assert "one lens of two ran: the unit is not recorded as reviewed" bash -c '! grep -q "^ua	" "$1"' _ "$WORK/state5/baseline.tsv"
printf 'x2\tarchitect\tub\tonly with ub\tlib/\n' >>"$WORK/kit/cross.tsv"
_assert "a cross run goes only with the units it names" [ "$(python3 "$DRLIB" --root "$R" select --state "$WORK/none" --only ua,x1 | grep -c x2)" -eq 0 ]
: >"$STUB_LOG"
DEEP_REVIEW_TOTAL_CAP_USD=0 bash "$SUT" --root "$R" --state "$WORK/state4" --out "$WORK/out4" --no-mutate --only ua >/dev/null 2>&1
_assert "total cap reached: not run" _has "$WORK/out4/results.tsv" "not_run:total-cap"
_assert "total cap reached: no agent started" [ ! -s "$STUB_LOG" ]

DEEP_REVIEW_CLAUDE_BIN="" ANTHROPIC_API_KEY=x bash "$SUT" --root "$R" --state "$WORK/state6" --out "$WORK/out6" --no-mutate --only ua >/dev/null 2>"$WORK/stderr"
_assert "an API key in the environment: refused, exit 2" [ $? -eq 2 ]
_assert "…with the reason" _has "$WORK/stderr" "billed per token"
# The refusal holds whichever binary is named: DEEP_REVIEW_CLAUDE_BIN (the stub
# here) chooses the binary and nothing else.
for name in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX; do
  : >"$STUB_LOG"
  rm -rf "$WORK/out6"
  env -u DEEP_REVIEW_ALLOW_API_BILLING "$name=1" bash "$SUT" --root "$R" --state "$WORK/state6" --out "$WORK/out6" --no-mutate --only ua >/dev/null 2>"$WORK/stderr"
  _assert "$name set and a binary named: refused, exit 2" [ $? -eq 2 ]
  _assert "…with the reason" _has "$WORK/stderr" "billed per token"
  _assert "…no agent started" [ ! -s "$STUB_LOG" ]
  _assert "…no output folder made" [ ! -e "$WORK/out6" ]
done

# ── Case 8: the mutation sample tells a real test from a hollow one ─────────
BOX="$WORK/box"
git -C "$R" worktree add -q --detach "$BOX" HEAD
python3 "$MUTATE" --root "$R" --sandbox "$BOX" --unit ua --out "$WORK/mut.tsv" --budget 60 >/dev/null 2>&1
python3 "$MUTATE" --root "$R" --sandbox "$BOX" --unit ub --out "$WORK/mut.tsv" --budget 60 >/dev/null 2>&1
_assert "a mutant of a.sh is killed by its test" grep -q "$(printf '^ua\tlib/a.sh\t.*\tkilled\t')" "$WORK/mut.tsv"
_assert "a mutant of b.sh survives its hollow test" grep -q "$(printf '^ub\tlib/b.sh\t.*\tsurvived\t')" "$WORK/mut.tsv"
_assert "the mutation checkout is left as it was" git -C "$BOX" diff --quiet
_assert "the repository itself is never changed" git -C "$R" diff --quiet
python3 "$MUTATE" --root "$R" --sandbox "$R" --unit ua --out "$WORK/mut2.tsv" >/dev/null 2>&1
_assert "the repository cannot be its own mutation checkout" [ $? -ne 0 ]

# ── Case 9: the numbers table of the report, column by column ───────────────
# synth on a folder written by hand: three findings of unit ua (one P0, two
# P1, no verifier) and none of ub; four judged mutants of ua (2 survived, 1
# killed, plus rows that are not a verdict) and one of ub that is not a verdict.
_row() { # fields… → one TAB-separated line
  local IFS=$'\t'
  printf '%s\n' "$*"
}
S9="$WORK/out9"
mkdir -p "$S9/res"
{
  _row ua.analyzer review ok 3
  _row ua.analyzer verify not_run:no-result -
  _row ua.qa review ok 0
  _row ua.qa verify ok 0
  _row ub.analyzer review ok 0
  _row ub.analyzer verify ok 0
} >"$S9/results.tsv"
{
  _row ua.analyzer ua analyzer F1 P0 bug lib/a.sh:3 ok live '[ "$1" -eq 1 ] && echo one' 'claim one' 'scenario' '-'
  _row ua.analyzer ua analyzer F2 P1 bug lib/b.sh:3 ok live 'if [ "$1" -eq 2 ]; then echo two; fi' 'claim two' 'scenario' '-'
  _row ua.analyzer ua analyzer F3 P1 bug lib/long.sh:2 ok live 'first_half() { echo a; }' 'claim three' 'scenario' '-'
} >"$S9/res/ua.analyzer.findings.tsv"
{
  _row ua lib/a.sh 3 op before after tests survived 1
  _row ua lib/a.sh 4 op before after tests survived 1
  _row ua lib/a.sh 6 op before after tests killed 1
  _row ua lib/a.sh 7 op before after tests timeout 1
  _row ua lib/a.sh 8 op before after - uncovered 0
  _row ub lib/b.sh 3 op before after - no-test 0
} >"$S9/mutation.tsv"
python3 "$DRLIB" --root "$R" synth --out "$S9" --state "$WORK/state9" --sha "$(git -C "$R" rev-parse HEAD)" --date 2099-02-01 >/dev/null 2>"$WORK/err"
_assert "numbers: synth on a hand-written folder runs ($(head -2 "$WORK/err" | tr '\n' ' '))" [ $? -eq 0 ]
_assert "numbers: findings kept, P0, P1 and mutants survived / run of a unit, in that order" _has "$S9/README.md" '| ua | 3 | 1 | 2 | 2 / 3 |'
_assert "numbers: a unit with no finding and no judged mutant has zeros and a dash" _has "$S9/README.md" '| ub | 0 | 0 | 0 | - |'
_assert "numbers: one row per unit, in the order of the unit ids" [ "$(sed -n '/^## Numbers per unit/,/^## /p' "$S9/README.md" | grep -c '^| u[ab] |')" -eq 2 ]

# ── Case 10: only the review runs of this call name the units of a report ───
# ua: both reviews ran. ub: this call has only a verify row for it, and an
# earlier call's res/ file says its review ran. uc: its review did not run,
# its verify row says ok.
S10="$WORK/out10"
mkdir -p "$S10/res" "$WORK/kit10"
cp "$WORK/kit/units.tsv" "$WORK/kit10/units.tsv"
_row uc 'unit c' analyzer 'docs/*' >>"$WORK/kit10/units.tsv"
: >"$WORK/kit10/cross.tsv"
{
  _row ua.analyzer review ok 0
  _row ua.analyzer verify ok 0
  _row ua.qa review ok 0
  _row ua.qa verify ok 0
  _row ub.analyzer verify ok 0
  _row uc.analyzer review not_run:malformed -
  _row uc.analyzer verify ok 0
} >"$S10/results.tsv"
_row ub.analyzer review ok 0 >"$S10/res/ub.analyzer.review.tsv"
DEEP_REVIEW_KIT="$WORK/kit10" python3 "$DRLIB" --root "$R" synth --out "$S10" --state "$WORK/state10" --sha "$(git -C "$R" rev-parse HEAD)" --date 2099-03-01 >/dev/null 2>"$WORK/err"
_assert "review runs only: synth on a hand-written folder runs ($(head -2 "$WORK/err" | tr '\n' ' '))" [ $? -eq 0 ]
sed -n '/^## Numbers per unit/,/^## /p' "$S10/README.md" >"$WORK/numbers10"
_assert "review runs only: a unit whose reviews ran has a numbers row" _has "$WORK/numbers10" '| ua |'
_assert "review runs only: a unit whose review did not run has a numbers row too" _has "$WORK/numbers10" '| uc |'
_assert "review runs only: a verify row alone gives a unit no numbers row" _hasnt "$WORK/numbers10" '| ub |'
_assert "review runs only: the numbers table has those two rows and no other" [ "$(grep -c '^| u' "$WORK/numbers10")" -eq 2 ]
_assert "review runs only: the unit whose reviews ran is recorded as reviewed" grep -q '^ua	' "$WORK/state10/baseline.tsv"
_assert "review runs only: a verify row alone does not move a unit's baseline" bash -c '! grep -q "^ub	" "$1"' _ "$WORK/state10/baseline.tsv"
_assert "review runs only: a review that did not run does not move it either, whatever its verify row says" bash -c '! grep -q "^uc	" "$1"' _ "$WORK/state10/baseline.tsv"

# ── Case 11: the ledger rows of a cross run are closed or listed too ────────
# x1 ran; x2 did not. Each has an open row whose quoted line is gone from the
# file and one whose quoted line is still there. ua has one whose line is gone.
S11="$WORK/out11"
mkdir -p "$S11/res" "$WORK/kit11" "$WORK/state11"
cp "$WORK/kit/units.tsv" "$WORK/kit11/units.tsv"
{
  _row x1 architect '*' 'the whole thing' lib/
  _row x2 architect '*' 'another one' lib/
} >"$WORK/kit11/cross.tsv"
{
  _row ua.analyzer review ok 0
  _row ua.analyzer verify ok 0
  _row ua.qa review ok 0
  _row ua.qa verify ok 0
  _row x1.architect review ok 0
  _row x1.architect verify ok 0
  _row x2.architect review not_run:malformed -
  _row x2.architect verify not_run:no-review -
} >"$S11/results.tsv"
{
  _row fpua 2098-01-01 2098-01-01 open P2 ua bug lib/a.sh:3 'unit row, line gone' 'a line that is no longer in the file'
  _row fpx1gone 2098-01-01 2098-01-01 open P2 x1 design lib/a.sh:3 'cross row, line gone' 'a line that is no longer in the file'
  _row fpx1here 2098-01-01 2098-01-01 open P2 x1 design lib/a.sh:15 'cross row, line still there' 'echo "the end of a.sh" >/dev/null'
  _row fpx2gone 2098-01-01 2098-01-01 open P2 x2 design lib/a.sh:3 'row of a cross run that did not run' 'a line that is no longer in the file'
} >"$WORK/state11/ledger.tsv"
DEEP_REVIEW_KIT="$WORK/kit11" python3 "$DRLIB" --root "$R" synth --out "$S11" --state "$WORK/state11" --sha "$(git -C "$R" rev-parse HEAD)" --date 2099-04-01 >/dev/null 2>"$WORK/err"
_assert "cross-run ledger: synth on a hand-written folder runs ($(head -2 "$WORK/err" | tr '\n' ' '))" [ $? -eq 0 ]
_led() { awk -F'\t' -v fp="$1" '$1 == fp { print $4 }' "$WORK/state11/ledger.tsv"; }
sed -n '/^## Against the ledger/,/^## /p' "$S11/README.md" >"$WORK/ledger11"
_assert "cross-run ledger: a unit's row whose line is gone is closed" [ "$(_led fpua)" = fixed ]
_assert "cross-run ledger: a cross run's row whose line is gone is closed" [ "$(_led fpx1gone)" = fixed ]
_assert "cross-run ledger: …and listed as closed" grep -q '^  - .*cross row, line gone' "$WORK/ledger11"
_assert "cross-run ledger: a cross run's row whose line is still there stays open" [ "$(_led fpx1here)" = open ]
_assert "cross-run ledger: …and is listed as not raised again" grep -q '^  - .*cross row, line still there' "$WORK/ledger11"
_assert "cross-run ledger: a cross run that did not run closes nothing" [ "$(_led fpx2gone)" = open ]
_assert "cross-run ledger: …and lists nothing" _hasnt "$WORK/ledger11" 'did not run'
_assert "cross-run ledger: the baseline holds unit ids only" bash -c '! grep -q "^x" "$1"' _ "$WORK/state11/baseline.tsv"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
