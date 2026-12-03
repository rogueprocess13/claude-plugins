#!/usr/bin/env bash
# Tests for scripts/eval-render.sh — reviewer eval case prompts are rendered by
# the production prompt builders, and a committed prompt that a builder no
# longer produces fails here (reviewer-eval-harness). No model call.
# Usage: bash scripts/tests/test-eval-render.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RENDER="$ROOT/scripts/eval-render.sh"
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

echo "=== this repository: every committed case prompt matches its builder ==="
out=$(bash "$RENDER" --check 2>&1)
rc=$?
[ "$rc" -eq 0 ] && ok "eval-render.sh --check passes" || bad "eval-render.sh --check rc=$rc: $out"
n=$(find "$ROOT" -mindepth 4 -maxdepth 4 -path '*/evals/*/render.sh' -not -path '*/evals/results/*' | wc -l)
[ "$n" -ge 1 ] && ok "at least one eval group has a render.sh ($n)" || bad "no eval group found under $ROOT"
if grep -rlE '/home/|/tmp/|/Users/' --include=spawn-prompt.tmpl "$ROOT"/*/evals 2>/dev/null | grep -q .; then
  bad "a committed spawn-prompt.tmpl holds a machine path"
else
  ok "no committed spawn-prompt.tmpl holds a machine path"
fi

echo "=== this repository: every case's scaffold builds its workspace ==="
while IFS= read -r sc; do
  cdir="$(dirname "$sc")"
  rel="${cdir#"$ROOT"/}"
  ws="$TMP/ws-$(basename "$cdir")"
  mkdir -p "$ws"
  if (cd "$ws" && env -i PATH="$PATH" HOME="$TMP" bash "$sc") >"$TMP/scaffold.out" 2>&1 &&
    [ -s "$ws/spawn-prompt.md" ] && ! grep -q '@DIR@' "$ws/spawn-prompt.md" &&
    grep -qF "$ws/" "$ws/spawn-prompt.md" &&
    [ "$(cd "$cdir/fixtures" && find . -type f | sort)" = "$(cd "$ws" && find . -type f ! -name spawn-prompt.md | sort)" ]; then
    ok "$rel: scaffold places the fixtures and a spawn prompt with real paths"
  else
    bad "$rel: scaffold failed: $(head -3 "$TMP/scaffold.out" | tr '\n' ' ')"
  fi
done < <(find "$ROOT" -mindepth 5 -maxdepth 5 -path '*/evals/*/*/scaffold.sh' -not -path '*/evals/results/*' | sort)

# ── a synthetic repository: one plugin, one group, two cases ────────────────
# The "builder" is a lib file the adapter sources, as in a real group.
R="$TMP/repo"
G="$R/plug/evals/grp"
mkdir -p "$R/plug/lib" "$G/case-a/fixtures" "$G/case-b/fixtures" "$G/notes"
cat >"$R/plug/lib/builder.sh" <<'B'
build_prompt() { printf 'Review %s\nRead: %s\nWrite: %s\nRule: quote verbatim.\n' "$1" "$2" "$3"; }
B
cat >"$G/render.sh" <<'B'
#!/usr/bin/env bash
set -eo pipefail
plugin="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$plugin/lib/builder.sh"
[ -f "$2/body.md" ] || { echo "render.sh: fixture not placed" >&2; exit 1; }
build_prompt "$(sed -n 's/^TICKET=//p' "$1/case.env")" "$2/body.md" "$2/result.txt"
B
echo "TICKET=TKT-1" >"$G/case-a/case.env"
echo "TICKET=TKT-2" >"$G/case-b/case.env"
echo "body a" >"$G/case-a/fixtures/body.md"
echo "body b" >"$G/case-b/fixtures/body.md"
echo "not a case" >"$G/notes/readme.md"
run() { bash "$RENDER" --root "$R" "$@" 2>&1; }

echo "=== render ==="
out=$(run plug/grp)
rc=$?
[ "$rc" -eq 0 ] && ok "render exits 0" || bad "render rc=$rc: $out"
want=$'Review TKT-1\nRead: @DIR@/body.md\nWrite: @DIR@/result.txt\nRule: quote verbatim.'
[ "$(cat "$G/case-a/spawn-prompt.tmpl" 2>/dev/null)" = "$want" ] &&
  ok "the template is the builder's output with the work directory as @DIR@" ||
  bad "case-a template: $(cat "$G/case-a/spawn-prompt.tmpl" 2>&1)"
grep -q 'TKT-2' "$G/case-b/spawn-prompt.tmpl" 2>/dev/null && ok "every case of the group is rendered" || bad "case-b not rendered"
[ ! -e "$G/notes/spawn-prompt.tmpl" ] && ok "a directory without fixtures/ is not a case" || bad "notes/ was rendered"
rm "$G/case-a/spawn-prompt.tmpl" "$G/case-b/spawn-prompt.tmpl"
out=$(run)
[ -f "$G/case-a/spawn-prompt.tmpl" ] && ok "with no group named, every group under the root is rendered" || bad "no-argument render: $out"

echo "=== --check ==="
out=$(run --check)
rc=$?
[ "$rc" -eq 0 ] && ok "--check passes right after a render" || bad "--check rc=$rc: $out"
before=$(cat "$G/case-a/spawn-prompt.tmpl")
sed -i 's/quote verbatim/quote loosely/' "$R/plug/lib/builder.sh"
out=$(run --check)
rc=$?
[ "$rc" -eq 1 ] && ok "a builder edit that changes the prompt fails --check (rc 1)" || bad "builder edit rc=$rc: $out"
grep -q 'DRIFT plug/evals/grp/case-a' <<<"$out" && grep -q 'DRIFT plug/evals/grp/case-b' <<<"$out" &&
  ok "the failure names each case" || bad "cases not named: $out"
grep -q 'make eval-render GROUP=plug/grp' <<<"$out" && ok "the failure names the command to run" || bad "command not named: $out"
[ "$(cat "$G/case-a/spawn-prompt.tmpl")" = "$before" ] && ok "--check writes nothing" || bad "--check rewrote a template"
run plug/grp >/dev/null
out=$(run --check)
rc=$?
[ "$rc" -eq 0 ] && grep -q 'quote loosely' "$G/case-a/spawn-prompt.tmpl" &&
  ok "re-rendering brings the templates back in step" || bad "after re-render rc=$rc: $out"
echo '# a comment only' >>"$R/plug/lib/builder.sh"
out=$(run --check)
rc=$?
[ "$rc" -eq 0 ] && ok "a builder edit that leaves the prompt unchanged passes" || bad "no-op builder edit rc=$rc: $out"
rm "$G/case-b/spawn-prompt.tmpl"
out=$(run --check)
rc=$?
[ "$rc" -eq 1 ] && grep -q 'case-b: spawn-prompt.tmpl is missing' <<<"$out" &&
  ok "a case with no committed template fails --check" || bad "missing template rc=$rc: $out"
run plug/grp >/dev/null

echo "=== the render does not depend on the caller ==="
a=$(cat "$G/case-a/spawn-prompt.tmpl")
(cd "$TMP" && HOME=/nonexistent TICKET=LEAK bash "$RENDER" --root "$R" plug/grp >/dev/null 2>&1)
[ "$(cat "$G/case-a/spawn-prompt.tmpl")" = "$a" ] && ok "another HOME, cwd and environment give the same template" ||
  bad "the template changed with the caller's environment"

echo "=== failures ==="
cp "$R/plug/lib/builder.sh" "$TMP/builder.keep"
printf 'build_prompt() { printf "Read: %%s\\nConfig: %s/plug/lib/x\\n" "$2"; }\n' "$R" >"$R/plug/lib/builder.sh"
out=$(run --check)
rc=$?
[ "$rc" -eq 1 ] && grep -q 'path outside the work directory' <<<"$out" &&
  ok "a prompt naming a path outside the work directory fails" || bad "outside path rc=$rc: $out"
echo 'build_prompt() { return 3; }' >"$R/plug/lib/builder.sh"
out=$(run --check)
rc=$?
[ "$rc" -eq 1 ] && grep -q 'render.sh failed' <<<"$out" && ok "a failing builder fails the render" || bad "failing builder rc=$rc: $out"
echo 'build_prompt() { :; }' >"$R/plug/lib/builder.sh"
out=$(run --check)
rc=$?
[ "$rc" -eq 1 ] && grep -q 'printed no prompt' <<<"$out" && ok "an empty prompt fails the render" || bad "empty prompt rc=$rc: $out"
cp "$TMP/builder.keep" "$R/plug/lib/builder.sh"
mkdir -p "$R/plug/evals/empty"
cp "$G/render.sh" "$R/plug/evals/empty/render.sh"
out=$(run --check plug/empty)
rc=$?
[ "$rc" -eq 1 ] && grep -q 'no case' <<<"$out" && ok "a group with no case fails" || bad "empty group rc=$rc: $out"
rm -rf "$R/plug/evals/empty"

echo "=== usage ==="
run --bogus >/dev/null
[ $? -eq 2 ] && ok "unknown option exits 2" || bad "unknown option did not exit 2"
run plug >/dev/null
[ $? -eq 2 ] && ok "a group without <plugin>/<group> shape exits 2" || bad "bad group shape did not exit 2"
run plug/nope >/dev/null
[ $? -eq 2 ] && ok "a group with no render.sh exits 2" || bad "missing group did not exit 2"
bash "$RENDER" --root "$TMP/no-such" >/dev/null 2>&1
[ $? -eq 2 ] && ok "a missing root exits 2" || bad "missing root did not exit 2"
mkdir -p "$TMP/bare"
out=$(bash "$RENDER" --root "$TMP/bare" --check 2>&1)
rc=$?
[ "$rc" -eq 0 ] && ok "a root with no eval group is not an error" || bad "bare root rc=$rc: $out"

echo "=== generated recall cases match their source ==="
while IFS= read -r b; do
  out=$(python3 "$b" --check 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ]; then ok "${b#"$ROOT"/} --check"; else bad "${b#"$ROOT"/} --check: $(tail -3 <<<"$out" | tr '\n' ' ')"; fi
done < <(find "$ROOT" -mindepth 5 -maxdepth 5 -path '*/evals/*/recall-src/build.py' -not -path '*/evals/results/*' | sort)

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
