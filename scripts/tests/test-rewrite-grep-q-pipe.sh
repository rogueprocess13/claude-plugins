#!/usr/bin/env bash
# test-rewrite-grep-q-pipe.sh — tests for scripts/rewrite-grep-q-pipe.py, the
# tool that rewrites a writer piped into a quiet grep as a here-string. It
# edits other scripts in place, so each case asserts the exact text it leaves,
# what it prints, that scripts/check-grep-q-pipe.sh then passes on the file,
# and that a rewritten script still answers the same.
#
# The gate scans this file too, so no fixture line here holds a real pipe
# between the writer and the grep: `@@` stands for it, and fixture() puts the
# pipe in when it writes the file.
# Usage: bash scripts/tests/test-rewrite-grep-q-pipe.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TOOL="$ROOT/scripts/rewrite-grep-q-pipe.py"
GATE="$ROOT/scripts/check-grep-q-pipe.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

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
# fixture <file> — stdin to the file, with `@@` made a pipe.
fixture() {
  mkdir -p "$(dirname "$1")"
  sed 's/@@/|/g' >"$1"
}
# text <name> <file> — the file must be exactly stdin (`@@` made a pipe).
text() {
  local want
  want=$(sed 's/@@/|/g')
  if [ "$(cat "$2")" = "$want" ]; then ok "$1"; else bad "$1: $(diff <(printf '%s\n' "$want") "$2" | tr '\n' '~')"; fi
}
tool() { python3 "$TOOL" "$@" 2>&1 </dev/null; }
gate() { bash "$GATE" --root "$1" 2>&1 </dev/null; }

echo "=== every simple form is rewritten ==="
D="$TMP/simple"
fixture "$D/a.sh" <<'EOF2'
#!/usr/bin/env bash
if echo "$X" @@ grep -q foo; then :; fi
printf '%s\n' "$X" @@ grep -qiE 'foo|bar' && echo hit
printf '%s' "$X" @@ grep -qF -- "$y" || exit 1
r=$(! echo "$(cmd a "$b" (c))" @@ grep -q foo 2>/dev/null && echo yes)
echo "${X}" @@ grep -E -q 'a+'
echo "$X" @@ grep --quiet foo
echo "text $1 and ${v:-x}" @@ grep -qx -- $'a\tb' || { echo no; }
echo "$A" @@ grep -q a && echo "$B" @@ grep -qw "$(pat)"
EOF2
out=$(tool "$D/a.sh")
rc=$?
[ "$rc" = 0 ] && [ "$out" = "converted 8" ] && ok "it prints the number of lines it changed and nothing left" || bad "rc $rc, output: $out"
text "each line is the here-string form, with the rest of the line as it was" "$D/a.sh" <<'EOF2'
#!/usr/bin/env bash
if grep -q foo <<<"$X"; then :; fi
grep -qiE 'foo|bar' <<<"$X" && echo hit
grep -qF -- "$y" <<<"$X" || exit 1
r=$(! grep -q foo <<<"$(cmd a "$b" (c))" 2>/dev/null && echo yes)
grep -E -q 'a+' <<<"${X}"
grep --quiet foo <<<"$X"
grep -qx -- $'a\tb' <<<"text $1 and ${v:-x}" || { echo no; }
grep -q a <<<"$A" && grep -qw "$(pat)" <<<"$B"
EOF2
out=$(gate "$D")
[ $? = 0 ] && ok "the gate passes on the rewritten file" || bad "the gate fails on the rewritten file: $out"
cp "$D/a.sh" "$TMP/once"
out=$(tool "$D/a.sh")
[ "$out" = "converted 0" ] && cmp -s "$TMP/once" "$D/a.sh" && ok "a second run changes nothing" || bad "second run: $out"

echo "=== lines it must leave alone ==="
D="$TMP/left"
fixture "$D/b.sh" <<'EOF2'
# echo "$X" @@ grep -q foo
  # printf '%s\n' "$X" @@ grep -q foo
n=$(echo "$X" @@ grep -c foo)
echo "$X" @@ grep -o foo
grep -q foo <<<"$X"
echo -n "$X" @@ grep -q foo
echo $X @@ grep -q foo
printf '%d\n' "$n" @@ grep -q 1
echo "-e" @@ grep -q e
echo "$X" "$Y" @@ grep -q foo
EOF2
cp "$D/b.sh" "$TMP/b.before"
out=$(tool "$D/b.sh")
rc=$?
cmp -s "$TMP/b.before" "$D/b.sh" && ok "a comment, a grep that is not quiet and every form it does not know stay as they were" ||
  bad "a line it must leave alone changed: $(diff "$TMP/b.before" "$D/b.sh" | tr '\n' '~')"
want=$(
  sed 's/@@/|/g' <<EOF2
converted 0
LEFT $D/b.sh:6: echo -n "\$X" @@ grep -q foo
LEFT $D/b.sh:7: echo \$X @@ grep -q foo
LEFT $D/b.sh:8: printf '%d\\n' "\$n" @@ grep -q 1
LEFT $D/b.sh:9: echo "-e" @@ grep -q e
LEFT $D/b.sh:10: echo "\$X" "\$Y" @@ grep -q foo
EOF2
)
[ "$rc" = 0 ] && [ "$out" = "$want" ] && ok "it lists each quiet-grep line it left, by path and line, and exits 0" ||
  bad "rc $rc: $(diff <(printf '%s\n' "$want") <(printf '%s\n' "$out") | tr '\n' '~')"
out=$(gate "$D")
[ $? = 1 ] && ok "the gate still fails on a file with lines left" || bad "the gate passed a file with lines left: $out"

echo "=== --dry-run, a list file, several files ==="
D="$TMP/dry"
fixture "$D/c.sh" <<'EOF2'
echo "$X" @@ grep -q foo
echo -n "$X" @@ grep -q foo
EOF2
fixture "$D/d.sh" <<'EOF2'
printf '%s\n' "$Y" @@ grep -qE '^a' && :
EOF2
cp "$D/c.sh" "$TMP/c.before"
cp "$D/d.sh" "$TMP/d.before"
want=$(
  sed 's/@@/|/g' <<EOF2
converted 2
LEFT $D/c.sh:2: echo -n "\$X" @@ grep -q foo
EOF2
)
out=$(tool --dry-run "$D/c.sh" "$D/d.sh")
[ "$out" = "$want" ] && ok "--dry-run prints what a run would do" || bad "--dry-run output: $out"
cmp -s "$TMP/c.before" "$D/c.sh" && cmp -s "$TMP/d.before" "$D/d.sh" && ok "--dry-run writes no file" || bad "--dry-run changed a file"
printf '%s\n\n  %s  \n' "$D/c.sh" "$D/d.sh" >"$TMP/list"
out=$(tool "@$TMP/list")
[ "$out" = "$want" ] && ok "a list file names the files, one per line" || bad "list file output: $out"
text "the first listed file is rewritten, its unknown line kept" "$D/c.sh" <<'EOF2'
grep -q foo <<<"$X"
echo -n "$X" @@ grep -q foo
EOF2
text "the second listed file is rewritten" "$D/d.sh" <<'EOF2'
grep -qE '^a' <<<"$Y" && :
EOF2

echo "=== a rewritten script answers the same ==="
D="$TMP/run"
fixture "$D/e.sh" <<'EOF2'
set -o pipefail
X="$1"
if echo "$X" @@ grep -q foo; then echo "echo: hit"; else echo "echo: miss"; fi
printf '%s\n' "$X" @@ grep -qx 'a foo' && echo "printf-n: whole line"
printf '%s' "$X" @@ grep -qF -- "-foo" || echo "printf: no -foo"
if ! echo "$(printf '%s\n' "$X" second)" @@ grep -q '^second$'; then echo "cmd: no second line"; fi
echo "$X" @@ grep -qi FOO
echo "last: $?"
EOF2
answers() { for a in "a foo" "bar" "x-foo" "" "f*o"; do bash "$1" "$a" 2>&1; done; }
before=$(answers "$D/e.sh")
out=$(tool "$D/e.sh")
[ "$out" = "converted 5" ] && ok "all five pipes of the script are rewritten" || bad "output: $out"
after=$(answers "$D/e.sh")
[ -n "$before" ] && [ "$before" = "$after" ] && ok "a match, a miss and an empty value give the same lines and exit status as before" ||
  bad "the rewritten script answers differently: $(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tr '\n' '~')"
grep -q 'echo: hit' <<<"$before" && grep -q 'echo: miss' <<<"$before" && grep -q 'last: 1' <<<"$before" && grep -q 'last: 0' <<<"$before" &&
  ok "and the script was run with both a match and a miss" || bad "the script under test did not take both branches: $before"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
