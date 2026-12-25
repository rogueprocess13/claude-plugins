#!/usr/bin/env bash
# test-corpus-harvest.sh — tests for scripts/corpus-harvest.sh, which selects
# from a dispatch rehearsal folder only what the corpus replay tests read.
# Each case builds a small rehearsal tree in a scratch directory and runs the
# real script on it. No network, no model.
#
# Asserted, from the script's header: the usage errors (exit 2, nothing
# written), the exact set of files a run writes (exit 0), what a spec is cut
# to, what is left out, and exit 1 for a missing state log or diagnostic file.
# A missing spec or draft directory and a source that cannot be read are exit 1
# with a `missing <path>` line too. Not asserted: what the output folder holds
# after exit 1 (the header does not say).
# Usage: bash scripts/tests/test-corpus-harvest.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HARVEST="$ROOT/scripts/corpus-harvest.sh"
TMP="$(mktemp -d)"
trap 'chmod -R u+rwX "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
# check <name> <want-rc> <got-rc> <output> [<grep -E pattern the output must hold>]
check() {
  local name="$1" want="$2" got="$3" out="$4" pat="${5:-}"
  if [ "$got" != "$want" ]; then
    bad "$name: rc $got, want $want: $(tail -3 <<<"$out" | tr '\n' ' ')"
  elif [ -n "$pat" ] && ! grep -qE -e "$pat" <<<"$out"; then
    bad "$name: output lacks /$pat/: $(tail -3 <<<"$out" | tr '\n' ' ')"
  else
    ok "$name"
  fi
}

MARKER='<!-- planner:testdata-synth v1 -->'
SECRET='LEFT-OUT-TEXT'

# spec <file> <title> [marker] — a spec whose body must not reach the output.
spec() {
  mkdir -p "$(dirname "$1")"
  {
    printf '# heading of the source\n\n%s\n\n## Title\n\n%s\n%s second title line\n\n## Scope\n\n%s\n' "$SECRET" "$2" "$SECRET" "$SECRET"
    if [ -n "${3:-}" ]; then printf '\n%s\n' "$MARKER"; fi
  } >"$1"
}
# results <draft-dir> <file>... — evaluator result files of one draft.
results() {
  local d="$1" f
  shift
  mkdir -p "$d"
  for f in "$@"; do printf 'content of %s in %s\n' "$f" "$(basename "$d")" >"$d/$f"; done
}
# tree <dir> — a whole rehearsal folder: every source the script names, and
# files of the kinds it leaves out.
tree() {
  local r="$1" i
  mkdir -p "$r/iter-01/planner" "$r/iter-02/planner" "$r/iter-03" "$r/iter-04"
  echo "state 01" >"$r/iter-01/planner/state.log"
  spec "$r/iter-01/planner/artifacts/specs/alpha.md" "The alpha title" marker
  spec "$r/iter-01/planner/artifacts/specs/plain.md" "The plain title"
  printf '# no title section\n\n%s\n' "$SECRET" >"$r/iter-01/planner/artifacts/specs/untitled.md"
  printf '# with a carriage return\n\n## Title\n\nThe CR title\r\n' >"$r/iter-01/planner/artifacts/specs/cr.md"
  printf '%s\n' "$SECRET" >"$r/iter-01/planner/artifacts/specs/INDEX.md"
  printf '%s\n' "$SECRET" >"$r/iter-01/planner/prompt.txt"
  echo "state 02 at the first crosscheck" >"$r/iter-02/planner/state-at-crosscheck-1.log"
  echo "state 02 at the end $SECRET" >"$r/iter-02/planner/state.log"
  spec "$r/iter-02/planner/artifacts-at-crosscheck-1/specs/beta.md" "The beta title"
  spec "$r/iter-02/planner/artifacts/specs/later.md" "A later spec"
  echo "state 03" >"$r/iter-03/state.log"
  spec "$r/iter-03/specs-final/never.md" "Iteration 03 keeps no spec set"
  echo "state 04" >"$r/iter-04/state.log"
  results "$r/iter-04/draft-readiness/gamma" scan-result.txt audit-result.txt dor-result.json
  printf '%s\n' "$SECRET" >"$r/iter-04/draft-readiness/gamma/body.md"
  printf '%s\n' "$SECRET" >"$r/iter-04/draft-readiness/gamma/.hold"
  results "$r/iter-04/draft-readiness/scan-only" scan-result.txt
  mkdir -p "$r/iter-04/draft-readiness/body-only"
  printf '%s\n' "$SECRET" >"$r/iter-04/draft-readiness/body-only/body.md"
  results "$r/iter-04/draft-readiness/json-only" dor-result.json
  for i in 05 05b 06; do
    mkdir -p "$r/iter-$i"
    echo "state $i" >"$r/iter-$i/state.log"
    spec "$r/iter-$i/specs-final/spec-$i.md" "Title $i"
    results "$r/iter-$i/draft-readiness/draft-$i" scan-result.txt audit-result.txt dor-result.json
  done
  results "$r/iter-06/diag-scaffold" scan-result.txt audit-result.txt dor-result.json
  printf '%s\n' "$SECRET" >"$r/iter-06/diag-scaffold/body.md"
  for i in 07 08 09 10; do
    mkdir -p "$r/iter-$i"
    echo "state $i" >"$r/iter-$i/state.log"
    spec "$r/iter-$i/artifacts-at-crosscheck/specs/spec-$i.md" "Title $i"
    results "$r/iter-$i/draft-readiness/draft-$i" scan-result.txt audit-result.txt
  done
  mkdir -p "$r/negative-control"
  printf '%s\n' "$SECRET" >"$r/negative-control/state.log"
}
harvest() { bash "$HARVEST" "$@" 2>&1 </dev/null; }

echo "=== usage ==="
tree "$TMP/r"
out=$(harvest)
check "no argument is a usage error" 2 $? "$out" '^usage: corpus-harvest.sh'
out=$(harvest "$TMP/r")
check "one argument is a usage error" 2 $? "$out" '^usage: corpus-harvest.sh'
out=$(harvest "$TMP/r" "$TMP/out-three" extra)
check "three arguments are a usage error" 2 $? "$out" '^usage: corpus-harvest.sh'
[ ! -e "$TMP/out-three" ] && ok "and nothing is written" || bad "a usage error wrote $TMP/out-three"
out=$(harvest "$TMP/no-such-folder" "$TMP/out-nodir")
check "a rehearsal folder that is not a directory is refused" 2 $? "$out" 'not a directory: .*no-such-folder'
[ ! -e "$TMP/out-nodir" ] && ok "and the output folder is not made" || bad "the output folder was made for a missing source"
mkdir "$TMP/out-there" && echo "mine" >"$TMP/out-there/keep.txt"
out=$(harvest "$TMP/r" "$TMP/out-there")
check "an output folder that exists is refused" 2 $? "$out" 'already exists: .*out-there'
[ "$(find "$TMP/out-there" -type f | wc -l)" = 1 ] && [ "$(cat "$TMP/out-there/keep.txt")" = mine ] &&
  ok "and what it holds is not touched" || bad "the existing output folder changed: $(find "$TMP/out-there" -type f | tr '\n' ' ')"
echo "a file" >"$TMP/out-file"
out=$(harvest "$TMP/r" "$TMP/out-file")
check "an output path that is a file is refused" 2 $? "$out" 'already exists'

echo "=== a whole rehearsal folder ==="
O="$TMP/out"
out=$(harvest "$TMP/r" "$O")
check "a whole folder is written with exit 0" 0 $? "$out" "^corpus-harvest: 47 file\(s\), [0-9]+ bytes in $O\$"
want="s01-run/specs/alpha.md
s01-run/specs/cr.md
s01-run/specs/plain.md
s01-run/specs/untitled.md
s01-run/state.log
s02-run/specs/beta.md
s02-run/state.log
s03-run/state.log
s04-draft/gamma/audit-result.txt
s04-draft/gamma/dor-result.json
s04-draft/gamma/scan-result.txt
s04-draft/scan-only/scan-result.txt
s04-run/specs/body-only.md
s04-run/specs/gamma.md
s04-run/state.log
s05-draft/draft-05/audit-result.txt
s05-draft/draft-05/dor-result.json
s05-draft/draft-05/scan-result.txt
s05-run/specs/spec-05.md
s05-run/state.log
s05b-draft/draft-05b/audit-result.txt
s05b-draft/draft-05b/dor-result.json
s05b-draft/draft-05b/scan-result.txt
s05b-run/specs/spec-05b.md
s05b-run/state.log
s06-draft/draft-06/audit-result.txt
s06-draft/draft-06/dor-result.json
s06-draft/draft-06/scan-result.txt
s06-draft/project-scaffold-diag/audit-result.txt
s06-draft/project-scaffold-diag/dor-result.json
s06-draft/project-scaffold-diag/scan-result.txt
s06-run/specs/spec-06.md
s06-run/state.log
s07-draft/draft-07/audit-result.txt
s07-draft/draft-07/scan-result.txt
s07-run/specs/spec-07.md
s07-run/state.log
s08-draft/draft-08/audit-result.txt
s08-draft/draft-08/scan-result.txt
s08-run/specs/spec-08.md
s08-run/state.log
s09-draft/draft-09/audit-result.txt
s09-draft/draft-09/scan-result.txt
s09-run/specs/spec-09.md
s09-run/state.log
s10-run/specs/spec-10.md
s10-run/state.log"
got=$(cd "$O" 2>/dev/null && find . -type f | sed 's|^\./||' | LC_ALL=C sort)
if [ "$got" = "$want" ]; then
  ok "exactly the listed files are written"
else
  extra=$(LC_ALL=C comm -13 <(printf '%s\n' "$want") <(printf '%s\n' "$got") | tr '\n' ' ')
  lost=$(LC_ALL=C comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$got") | tr '\n' ' ')
  bad "the files written differ: not expected [$extra] missing [$lost]"
fi
# same <name> <file> <expected text>
same() {
  if [ "$(cat "$2" 2>/dev/null)" = "$3" ] && [ -f "$2" ]; then ok "$1"; else bad "$1: $(cat -A "$2" 2>&1 | tr '\n' '|')"; fi
}
same "a spec is cut to its slug heading, the synth marker and the first title line" "$O/s01-run/specs/alpha.md" "# alpha

$MARKER

## Title

The alpha title"
same "a spec with no marker gets none" "$O/s01-run/specs/plain.md" "# plain

## Title

The plain title"
same "a spec with no title section is its slug heading only" "$O/s01-run/specs/untitled.md" "# untitled"
same "a carriage return is cut from the title" "$O/s01-run/specs/cr.md" "# cr

## Title

The CR title"
grep -q $'\r' "$O/s01-run/specs/cr.md" && bad "the cut spec still holds a carriage return" || ok "and the cut spec holds no carriage return"
same "iteration 02 takes the state log of its first Crosscheck" "$O/s02-run/state.log" "state 02 at the first crosscheck"
same "a state log is copied as it is" "$O/s07-run/state.log" "state 07"
[ ! -e "$O/s03-run/specs" ] && ok "iteration 03 has no spec set" || bad "iteration 03 got a spec set: $(ls "$O/s03-run/specs")"
same "iteration 04's specs are named by its draft directories that hold a body" "$O/s04-run/specs/gamma.md" "# gamma"
[ ! -e "$O/s04-run/specs/scan-only.md" ] && ok "a draft directory with no body names no spec" || bad "s04-run/specs/scan-only.md was written"
[ ! -e "$O/s04-draft/body-only" ] && [ ! -e "$O/s04-draft/json-only" ] &&
  ok "a draft with no scan or audit result is left out" || bad "a draft with no evaluator result was written: $(ls "$O/s04-draft")"
same "a draft result is copied as it is" "$O/s05b-draft/draft-05b/dor-result.json" "content of dor-result.json in draft-05b"
same "iteration 06's diagnostic rescan is the draft project-scaffold-diag" "$O/s06-draft/project-scaffold-diag/audit-result.txt" "content of audit-result.txt in diag-scaffold"
[ ! -e "$O/s10-draft" ] && ok "iteration 10 has no draft results" || bad "s10-draft was written"
hits=$(grep -rl -- "$SECRET" "$O" | tr '\n' ' ')
[ -z "$hits" ] && ok "no spec body, ticket body, prompt, hold file or other run reaches the output" || bad "left-out text is in: $hits"
[ -z "$(find "$O" -name INDEX.md -o -name body.md -o -name '.hold' -o -name 'prompt*')" ] &&
  ok "no INDEX.md, body.md, .hold or prompt file is written" || bad "a left-out file was written"
[ "$(sed -n 's/^corpus-harvest: \([0-9]*\) file.*/\1/p' <<<"$out")" = "$(find "$O" -type f | wc -l)" ] &&
  ok "the closing line counts the files written" || bad "closing line: $out"

echo "=== a missing source file ==="
# missing <name> <path under the rehearsal folder> <pattern>
missing() {
  local name="$1" r="$TMP/r-miss" o="$TMP/out-miss" out rc
  rm -rf "$r" "$o"
  tree "$r"
  rm "$r/$2"
  out=$(harvest "$r" "$o")
  rc=$?
  check "$name" 1 "$rc" "$out" "$3"
  if grep -q '^corpus-harvest: [0-9]* file' <<<"$out"; then bad "$name: it still printed the closing line"; else ok "$name: no closing line is printed"; fi
}
missing "a missing state log of the first iteration is exit 1" iter-01/planner/state.log 'corpus-harvest: missing .*iter-01/planner/state.log'
missing "iteration 02 needs its Crosscheck copy, not its last state log" iter-02/planner/state-at-crosscheck-1.log 'corpus-harvest: missing .*iter-02/planner/state-at-crosscheck-1.log'
missing "a missing state log of iteration 03 is exit 1" iter-03/state.log 'corpus-harvest: missing .*iter-03/state.log'
missing "a missing state log of a later iteration is exit 1" iter-07/state.log 'corpus-harvest: missing .*iter-07/state.log'
missing "a missing state log of the last iteration is exit 1" iter-10/state.log 'corpus-harvest: missing .*iter-10/state.log'
missing "a missing diagnostic scan result is exit 1" iter-06/diag-scaffold/scan-result.txt 'corpus-harvest: missing .*diag-scaffold/scan-result.txt'
missing "a missing diagnostic audit result is exit 1" iter-06/diag-scaffold/audit-result.txt 'corpus-harvest: missing .*diag-scaffold/audit-result.txt'
missing "a missing diagnostic deterministic result is exit 1" iter-06/diag-scaffold/dor-result.json 'corpus-harvest: missing .*diag-scaffold/dor-result.json'

echo "=== a source that is there but cannot be used ==="
no_specs() { rm -r "$1/iter-05/specs-final"; }
empty_specs() { rm "$1"/iter-05/specs-final/*.md; }
no_drafts() { rm -r "$1/iter-05/draft-readiness"; }
no_drafts_04() { rm -r "$1/iter-04/draft-readiness"; }
log_unreadable() { chmod 000 "$1/iter-05/state.log"; }
spec_unreadable() { chmod 000 "$1/iter-05/specs-final/spec-05.md"; }
result_unreadable() { chmod 000 "$1/iter-05/draft-readiness/draft-05/scan-result.txt"; }
drafts_unreadable() { chmod 000 "$1/iter-05/draft-readiness"; }
draft_unreadable() { chmod 000 "$1/iter-05/draft-readiness/draft-05"; }
drafts_04_unreadable() { chmod 000 "$1/iter-04/draft-readiness"; }
index_only() {
  rm "$1"/iter-05/specs-final/*.md
  echo index >"$1/iter-05/specs-final/INDEX.md"
}
no_bodies_04() { find "$1/iter-04/draft-readiness" -name body.md -delete; }
empty_drafts_04() {
  rm -r "$1/iter-04/draft-readiness"
  mkdir "$1/iter-04/draft-readiness"
}
# broken <name> <function that breaks the tree> <pattern>
broken() {
  local name="$1" r="$TMP/r-broken" o="$TMP/out-broken" out rc
  [ -d "$r" ] && chmod -R u+rwX "$r"
  rm -rf "$r" "$o"
  tree "$r"
  "$2" "$r"
  out=$(harvest "$r" "$o")
  rc=$?
  check "$name" 1 "$rc" "$out" "$3"
  if grep -q '^corpus-harvest: [0-9]* file' <<<"$out"; then bad "$name: it still printed the closing line"; else ok "$name: no closing line is printed"; fi
  [ -z "$(find "$o" -name '*[*]*' 2>/dev/null)" ] && ok "$name: no file is named after a pattern" || bad "$name: wrote $(find "$o" -name '*[*]*')"
}
broken "a missing spec directory is exit 1" no_specs 'corpus-harvest: missing .*iter-05/specs-final'
broken "a spec directory with no spec is exit 1" empty_specs 'corpus-harvest: missing .*iter-05/specs-final/\*\.md'
broken "a spec directory with only INDEX.md is exit 1" index_only 'corpus-harvest: missing .*iter-05/specs-final \(holds no spec\)'
broken "iteration 04 drafts with no body.md are exit 1" no_bodies_04 'corpus-harvest: missing .*iter-04/draft-readiness \(holds no draft'
broken "an empty draft-readiness directory of iteration 04 is exit 1" empty_drafts_04 'corpus-harvest: missing .*iter-04/draft-readiness \(holds no draft'
broken "a missing draft-readiness directory is exit 1" no_drafts 'corpus-harvest: missing .*iter-05/draft-readiness'
broken "a missing draft-readiness directory of iteration 04 is exit 1" no_drafts_04 'corpus-harvest: missing .*iter-04/draft-readiness'
if [ "$(id -u)" != 0 ]; then
  broken "a state log that cannot be read is exit 1" log_unreadable 'corpus-harvest: missing .*iter-05/state.log'
  broken "a spec that cannot be read is exit 1" spec_unreadable 'corpus-harvest: missing .*iter-05/specs-final/spec-05.md'
  broken "a draft result that cannot be read is exit 1" result_unreadable 'corpus-harvest: missing .*draft-05/scan-result.txt'
  broken "a draft-readiness directory that cannot be read is exit 1" drafts_unreadable 'corpus-harvest: missing .*iter-05/draft-readiness \(cannot be read\)'
  broken "a draft directory that cannot be read is exit 1" draft_unreadable 'corpus-harvest: missing .*iter-05/draft-readiness/draft-05 \(cannot be read\)'
  broken "a draft-readiness directory of iteration 04 that cannot be read is exit 1" drafts_04_unreadable 'corpus-harvest: missing .*iter-04/draft-readiness \(cannot be read\)'
  chmod -R u+rwX "$TMP/r-broken"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
