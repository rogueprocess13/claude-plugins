#!/usr/bin/env bash
# test-coverage-map.sh: the coverage map of the deep review
# (scripts/deep-review/coverage-map.sh, covmap.py, trace-env.sh) and its use
# by the mutation sample (mutate.py --map). Runs on a throwaway repository
# with three small tests; no model, no network, not the real suite.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KITDIR="$(cd "$HERE/../deep-review" && pwd)"
SUT="$KITDIR/coverage-map.sh"
COVMAP="$KITDIR/covmap.py"
MUTATE="$KITDIR/mutate.py"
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
_lines() { # rows file, test, path: the line numbers of that row, one per line
  python3 - "$COVMAP" "$1" "$2" "$3" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("covmap", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
for row in open(sys.argv[2]):
    t, p, r = row.rstrip("\n").split("\t")
    if t == sys.argv[3] and p == sys.argv[4]:
        print("\n".join(str(n) for n in m.expand(r)))
PY
}
_covers() { _lines "$1" "$2" "$3" | grep -qx "$4"; }
_not() { ! "$@"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unset CI BASH_ENV COVMAP_TRACE COVERAGE_PROCESS_START

# ── The fixture: one script, one Python module, four tests ──────────────────
R="$WORK/repo"
mkdir -p "$R/lib" "$R/tests" "$WORK/kit"
cat >"$R/lib/a.sh" <<'A'
#!/usr/bin/env bash
classify() {
  if [ "$1" -eq 1 ]; then
    echo one
    return 0
  fi
  if [ "$1" -eq 2 ]; then
    echo two
    return 0
  fi
  return 1
}
classify "$@"
A
cat >"$R/lib/m.py" <<'M'
import sys


def sign(n):
    if n < 0:
        return "minus"
    return "plus"


if __name__ == "__main__":
    print(sign(int(sys.argv[1])))
M
# Runs a.sh with 1 only, and fails on anything on its own stderr.
cat >"$R/tests/test-a.sh" <<'T'
#!/usr/bin/env bash
out="$(bash lib/a.sh 1 2>"${TMPDIR:-/tmp}/a.err.$$")" || exit 1
[ "$out" = "one" ] || exit 1
[ ! -s "${TMPDIR:-/tmp}/a.err.$$" ] || exit 1
rm -f "${TMPDIR:-/tmp}/a.err.$$"
echo PASS
T
# Runs a copy of a.sh from a scratch folder, with 2.
cat >"$R/tests/test-copy.sh" <<'T'
#!/usr/bin/env bash
d="$(mktemp -d)"
mkdir -p "$d/lib" && cp lib/a.sh "$d/lib/a.sh"
[ "$(bash "$d/lib/a.sh" 2)" = "two" ] || exit 1
rm -rf "$d"
T
# Names a.sh and never runs it: a pick by file name would choose this test.
cat >"$R/tests/test-other.sh" <<'T'
#!/usr/bin/env bash
# a.sh is covered elsewhere
true
T
cat >"$R/tests/test-m.sh" <<'T'
#!/usr/bin/env bash
[ "$(python3 lib/m.py 3)" = "plus" ] || exit 1
T
(cd "$R" && git init -q && git add -A && git -c user.name=t -c user.email=t@t commit -qm init)
printf 'ua\tunit a\tanalyzer\tlib/*\n' >"$WORK/kit/units.tsv"
: >"$WORK/kit/cross.tsv"
printf 'bash tests/test-a.sh\nbash tests/test-copy.sh\nbash tests/test-other.sh\nbash tests/test-m.sh\n' >"$WORK/cmds.txt"

# ── Case 1: a traced run writes rows and leaves the tests as they are ───────
bash "$SUT" --root "$R" --out "$WORK/out" --cmds "$WORK/cmds.txt" --jobs 2 >"$WORK/stdout" 2>"$WORK/stderr"
_assert "the run exits 0" [ $? -eq 0 ]
ROWS="$WORK/out/rows-1.tsv"
_assert "every test passed under tracing (stdout and stderr are untouched)" [ "$(awk -F'\t' '$1 == 0' "$WORK/out/results-1.tsv" | wc -l)" -eq 4 ]
_assert "test-a.sh runs the 'one' branch of a.sh" _covers "$ROWS" tests/test-a.sh lib/a.sh 4
_assert "…and not the 'two' branch" _not _covers "$ROWS" tests/test-a.sh lib/a.sh 8
_assert "a copy run from a scratch folder is mapped to the tracked file" _covers "$ROWS" tests/test-copy.sh lib/a.sh 8
_assert "a test that only names the file has no row for it" bash -c '! grep -q "^tests/test-other.sh	lib/a.sh	" "$1"' _ "$ROWS"
_assert "no pipe or coverage data is left behind" bash -c '! find "$1/work" \( -type p -o -name ".coverage*" \) | grep -q .' _ "$WORK/out"
HAVE_COV=false
python3 -c 'import coverage' 2>/dev/null && HAVE_COV=true
if [ "$HAVE_COV" = true ]; then
  _assert "Python: test-m.sh runs the 'plus' line of m.py" _covers "$ROWS" tests/test-m.sh lib/m.py 7
  _assert "Python: …and not the 'minus' line" _not _covers "$ROWS" tests/test-m.sh lib/m.py 6
else
  _assert "without the coverage package the run says the map has no Python rows" grep -q "no Python rows" "$WORK/stderr"
fi

# ── Case 2: merge, header, lookup ───────────────────────────────────────────
MAP="$WORK/coverage-map.tsv.gz"
if [ "$HAVE_COV" = true ]; then
  bash "$SUT" --root "$R" --merge "$MAP" "$WORK/out" >/dev/null 2>&1
  _assert "merge: exit 0 with bash and Python rows" [ $? -eq 0 ]
else
  bash "$SUT" --root "$R" --merge "$MAP" "$WORK/out" >/dev/null 2>&1
  _assert "merge: a map with no Python rows is refused" [ $? -ne 0 ]
fi
_assert "merge: the map names the commit it was built from" bash -c 'zcat "$1" | head -1 | grep -q "commit $(git -C "$2" rev-parse HEAD)"' _ "$MAP" "$R"
python3 "$COVMAP" show "$MAP" lib/a.sh 4 >"$WORK/show"
_assert "show: line 4 of a.sh is run by test-a.sh only" [ "$(tail -n +2 "$WORK/show")" = "tests/test-a.sh" ]
_assert "check: the map is well formed and of that commit" python3 "$COVMAP" check "$MAP" "$(git -C "$R" rev-parse HEAD)"
_assert "check: another commit id is refused" _not python3 "$COVMAP" check "$MAP" 0000000000000000000000000000000000000000
{ zcat "$MAP" && printf 'tests/x.sh\tlib/a.sh\t1-99999999999\n'; } | gzip >"$WORK/big.gz"
_assert "a line range past any real file is ignored, not expanded" [ "$(python3 "$COVMAP" show "$WORK/big.gz" lib/a.sh 500 | wc -l)" -eq 1 ]
{ zcat "$MAP" && printf 'tests/x.sh\tlib/$(id).sh\t1\n'; } | gzip >"$WORK/odd.gz"
_assert "check: a row with other characters is refused" _not python3 "$COVMAP" check "$WORK/odd.gz" "$(git -C "$R" rev-parse HEAD)"
bash "$SUT" --merge "$WORK/x.gz" "$WORK/nowhere" >/dev/null 2>&1
_assert "merge: no rows at all is a usage error" [ $? -eq 2 ]

# ── Case 3: the mutation sample runs the tests the map names ────────────────
BOX="$WORK/box"
git -C "$R" worktree add -q --detach "$BOX" HEAD
DEEP_REVIEW_KIT="$WORK/kit" DEEP_REVIEW_NO_BWRAP=1 python3 "$MUTATE" --root "$R" --sandbox "$BOX" --unit ua \
  --out "$WORK/mut.tsv" --map "$MAP" --files 1 --per-file 6 --budget 120 >/dev/null 2>"$WORK/mut.err"
_assert "a change on a line a test runs is killed" grep -q "$(printf '^ua\tlib/a.sh\t.*\tkilled\t')" "$WORK/mut.tsv"
_assert "the line no test runs is recorded as uncovered, with no test run" grep -q "$(printf '^ua\tlib/a.sh\t11\t.*\t\tuncovered\t0$')" "$WORK/mut.tsv"
_assert "the test that only names the file is never run" bash -c '! cut -f7 "$1" | grep -q test-other' _ "$WORK/mut.tsv"
_assert "a change in the 'two' branch meets test-copy.sh, not test-a.sh" bash -c 'awk -F"\t" "\$3 == 7 || \$3 == 9" "$1" | cut -f7 | grep -qx test-copy.sh' _ "$WORK/mut.tsv"

# ── Case 4: a file changed since the map was built does not use the map ─────
echo "# changed" >>"$R/lib/a.sh"
(cd "$R" && git -c user.name=t -c user.email=t@t commit -qam change)
git -C "$BOX" checkout -q --detach "$(git -C "$R" rev-parse HEAD)"
DEEP_REVIEW_KIT="$WORK/kit" DEEP_REVIEW_NO_BWRAP=1 python3 "$MUTATE" --root "$R" --sandbox "$BOX" --unit ua \
  --out "$WORK/mut2.tsv" --map "$MAP" --files 1 --per-file 6 --budget 120 >/dev/null 2>&1
_assert "changed file: rows are written" [ -s "$WORK/mut2.tsv" ]
_assert "changed file: the stale map is not used (nothing is called uncovered)" bash -c '! grep -q "	uncovered	" "$1"' _ "$WORK/mut2.tsv"
DEEP_REVIEW_KIT="$WORK/kit" DEEP_REVIEW_NO_BWRAP=1 python3 "$MUTATE" --root "$R" --sandbox "$BOX" --unit ua \
  --out "$WORK/mut3.tsv" --map "$WORK/none.gz" --files 1 --per-file 1 --budget 60 >/dev/null 2>"$WORK/mut3.err"
_assert "a missing map is said, and the sample still runs" bash -c 'grep -q "no usable coverage map" "$1" && [ -s "$2" ]' _ "$WORK/mut3.err" "$WORK/mut3.tsv"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
