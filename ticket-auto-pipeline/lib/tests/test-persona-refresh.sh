#!/usr/bin/env bash
# test-persona-refresh.sh — persona-refresh.sh `list` target enumeration
# (DET-SU-20: the skill's inline `find` was malformed and enumerated nothing).
# Usage: bash test-persona-refresh.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
PR="$LIB_DIR/persona-refresh.sh"

PASS=0
FAIL=0
ok() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
nok() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

mk() { # mk <relpath> <last-reviewed|"">
  mkdir -p "$(dirname "$TMP/personas/$1")"
  {
    echo "---"
    echo "name: x"
    echo "version: 1"
    [ -n "$2" ] && echo "last-reviewed: $2"
    echo "---"
    echo "body"
  } >"$TMP/personas/$1"
}
mk base/analyzer.md 2026-10-15
mk base/architect.md 2026-01-01
mk base/README.md 2026-01-01
mk specializers/backend/python.md 2026-10-20
mk specializers/frontend/react.md ""
mk specializers/README.md ""
echo "# changelog" >"$TMP/personas/CHANGELOG.md"

export PERSONA_REFRESH_TODAY=2026-10-23
run() { CLAUDE_PLUGIN_ROOT="$TMP" bash "$PR" "$@"; }

# 1. `list all` enumerates base + specializers, excluding README/CHANGELOG
out=$(run list all 2>&1)
rc=$?
n=$(printf '%s\n' "$out" | grep -c '\.md' || true)
if [ "$rc" -eq 0 ] && [ "$n" -eq 4 ] && ! grep -q README <<<"$out"; then
  ok "list all enumerates 4 persona files, no README"
else
  nok "list all enumerates 4 persona files, no README (rc=$rc n=$n): $out"
fi

# 2. default target is all
out2=$(run list 2>&1)
if [ "$out2" = "$out" ]; then ok "list defaults to all"; else nok "list defaults to all"; fi

# 3. staleness: reviewed 8 days ago → skip; 3 days ago → skip; Jan → refresh;
#    missing last-reviewed → refresh
act() { printf '%s\n' "$out" | awk -F'\t' -v p="$1" 'index($1,p){print $3}'; }
if [ "$(act base/analyzer.md)" = skip ] && [ "$(act backend/python.md)" = skip ] &&
  [ "$(act base/architect.md)" = refresh ] && [ "$(act frontend/react.md)" = refresh ]; then
  ok "30-day staleness skip; missing last-reviewed refreshes"
else
  nok "30-day staleness skip; missing last-reviewed refreshes: $out"
fi

# 4. --stale-days 5 → the 8-day-old file refreshes
out3=$(run list all --stale-days 5 2>&1)
a=$(printf '%s\n' "$out3" | awk -F'\t' 'index($1,"base/analyzer.md"){print $3}')
if [ "$a" = refresh ]; then ok "--stale-days overrides threshold"; else nok "--stale-days overrides threshold: $out3"; fi

# 5. explicit name always refreshes (specializer and base)
o=$(run list backend/python 2>&1)
o2=$(run list analyzer 2>&1)
if [[ "$o" == *"specializers/backend/python.md"*"refresh" ]] && [[ "$o2" == *"base/analyzer.md"*"refresh" ]]; then
  ok "explicit name resolves and always refreshes"
else
  nok "explicit name resolves and always refreshes: $o | $o2"
fi

# 6. unknown persona → exit 1
if run list backend/cobol >/dev/null 2>&1; then nok "unknown persona exits 1"; else ok "unknown persona exits 1"; fi

# 7. real personas dir: list all finds every shipped persona file
real=$(CLAUDE_PLUGIN_ROOT="$PLUGIN_DIR" bash "$PR" list all 2>/dev/null | wc -l)
expect=$(find "$PLUGIN_DIR/personas/base" "$PLUGIN_DIR/personas/specializers" -type f -name '*.md' -not -name README.md | wc -l)
if [ "$real" -gt 0 ] && [ "$real" -eq "$expect" ]; then
  ok "list all over shipped personas ($real files)"
else
  nok "list all over shipped personas (got $real, expected $expect)"
fi

# 8. the skill no longer carries the malformed inline find
SKILL="$PLUGIN_DIR/skills/ticket-persona-refresh/SKILL.md"
if grep -q 'find personas/base .*personas/specializers' "$SKILL"; then
  nok "SKILL.md Step 1 has no malformed find"
elif grep -q 'persona-refresh.sh list' "$SKILL"; then
  ok "SKILL.md Step 1 has no malformed find"
else
  nok "SKILL.md Step 1 uses persona-refresh.sh list"
fi

# ── apply, bump, changelog, and the refusals of list and the CLI ─────────────
# Every case runs the real script on the scratch personas dir. TMPDIR is in
# the scratch dir too, so a temp file a refused call leaves is removed with it.
mkdir -p "$TMP/t"
run2() { TMPDIR="$TMP/t" CLAUDE_PLUGIN_ROOT="$TMP" bash "$PR" "$@"; }
TODAY=$(date -u +%Y-%m-%d)
P="$TMP/personas/base/subject.md"
persona() { # persona <version line> — a persona file with a body
  printf -- '---\nname: Subject\n%s\nlast-reviewed: 2026-01-01\n---\n\n# Subject\n\nbody text\n' "$1" >"$P"
  cp "$P" "$TMP/before.md"
}
unchanged() { cmp -s "$P" "$TMP/before.md"; }
# refused <name> <stderr text> <command...>: exit 1, the text on stderr.
refused() {
  local name="$1" want="$2" rc=0
  shift 2
  "$@" >/dev/null 2>"$TMP/err" </dev/null || rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "$want" "$TMP/err"; then ok "$name"; else
    nok "$name (rc=$rc stderr='$(cat "$TMP/err")')"
  fi
}

# 9. apply replaces the file with stdin, byte for byte
persona "version: 1"
printf -- '---\nname: Subject\nversion: 1\nlast-reviewed: 2026-01-01\n---\n\nnew body\n' >"$TMP/new.md"
rc=0
run2 apply "$P" <"$TMP/new.md" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && cmp -s "$P" "$TMP/new.md"; then ok "apply replaces the file with stdin"; else nok "apply replaces the file with stdin (rc=$rc)"; fi

# 10. apply refuses empty content, a file outside the personas dir and a
#     file that does not exist; the target is left as it was
persona "version: 1"
refused "apply refuses empty content" "refusing to write empty content" run2 apply "$P"
if unchanged; then ok "apply: empty content leaves the file unchanged"; else nok "apply: empty content changed the file"; fi
echo "outside" >"$TMP/outside.md"
rc=0
run2 apply "$TMP/outside.md" <"$TMP/new.md" >/dev/null 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 1 ] && grep -q 'not in personas dir' "$TMP/err" && [ "$(cat "$TMP/outside.md")" = outside ]; then
  ok "apply refuses a file outside the personas dir"
else
  nok "apply refuses a file outside the personas dir (rc=$rc)"
fi
rc=0
run2 apply "$TMP/personas/base/absent.md" <"$TMP/new.md" >/dev/null 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 1 ] && grep -q 'not a file' "$TMP/err" && [ ! -e "$TMP/personas/base/absent.md" ]; then
  ok "apply refuses a file that does not exist"
else
  nok "apply refuses a file that does not exist (rc=$rc)"
fi

# 11. bump: version + 1 exactly, last-reviewed today, every other line kept
persona "version: 1"
out=$(run2 bump "$P" 2>&1 </dev/null)
rc=$?
printf -- '---\nname: Subject\nversion: 2\nlast-reviewed: %s\n---\n\n# Subject\n\nbody text\n' "$TODAY" >"$TMP/want.md"
if [ "$rc" -eq 0 ] && cmp -s "$P" "$TMP/want.md" && [[ "$out" == *"v1 → v2 (reviewed $TODAY)"* ]]; then
  ok "bump: version 1 → 2, last-reviewed today, other lines kept"
else
  nok "bump: version 1 → 2 (rc=$rc out=$out): $(cat "$P")"
fi
run2 bump "$P" >/dev/null 2>&1 </dev/null
if [ "$(grep -c '^version: 3$' "$P")" -eq 1 ]; then ok "bump twice: version 3"; else nok "bump twice: $(grep '^version' "$P")"; fi
persona "version: 19"
run2 bump "$P" >/dev/null 2>&1 </dev/null
if [ "$(grep '^version' "$P")" = "version: 20" ]; then ok "bump: 19 → 20"; else nok "bump: 19 → 20: $(grep '^version' "$P")"; fi

# 11b. bump changes the frontmatter only: a body line that starts like a field stays
printf -- '---\nname: Subject\nversion: 1\nlast-reviewed: 2026-01-01\n---\n\nbody\nlast-reviewed: never\nversion: 1\n---\nversion: 1\n' >"$P"
run2 bump "$P" >/dev/null 2>&1 </dev/null
printf -- '---\nname: Subject\nversion: 2\nlast-reviewed: %s\n---\n\nbody\nlast-reviewed: never\nversion: 1\n---\nversion: 1\n' "$TODAY" >"$TMP/want.md"
if cmp -s "$P" "$TMP/want.md"; then ok "bump changes the frontmatter only"; else nok "bump changed a body line: $(cat "$P")"; fi
# A version line outside a frontmatter is no version field.
printf -- 'name: Subject\nversion: 1\nlast-reviewed: 2026-01-01\n\nbody\n' >"$P"
cp "$P" "$TMP/before.md"
refused "bump refuses a file with no frontmatter" "no version field" run2 bump "$P"
if unchanged; then ok "bump: no frontmatter leaves the file unchanged"; else nok "bump: no frontmatter changed the file"; fi
printf -- '---\nname: Subject\nversion: 1\nlast-reviewed: 2026-01-01\n\nbody\n' >"$P"
cp "$P" "$TMP/before.md"
refused "bump refuses a frontmatter that is never closed" "no version field" run2 bump "$P"
if unchanged; then ok "bump: open frontmatter leaves the file unchanged"; else nok "bump: open frontmatter changed the file"; fi

# 12. bump refuses a version it cannot read, and changes nothing
persona "version: 1 " # trailing space
refused "bump refuses a version line with a trailing space" "invalid version" run2 bump "$P"
if unchanged; then ok "bump: trailing space leaves the file unchanged"; else nok "bump: trailing space changed the file"; fi
persona "version: 1.2"
refused "bump refuses a version that is not a whole number" "invalid version" run2 bump "$P"
if unchanged; then ok "bump: bad version leaves the file unchanged"; else nok "bump: bad version changed the file"; fi
persona "role: none"
refused "bump refuses a file with no version" "no version field" run2 bump "$P"
if unchanged; then ok "bump: no version leaves the file unchanged"; else nok "bump: no version changed the file"; fi
refused "bump refuses a file outside the personas dir" "not in personas dir" run2 bump "$TMP/outside.md"

# 13. changelog
CL="$TMP/personas/CHANGELOG.md"
OLD_PART=$'## 2026-01-01 — old\n\n### Changed\n- old entry'
today_block() { sed -n "/^## $TODAY/,/^## 2026-01-01/p" "$CL" | sed '$d'; }
old_part() { sed -n '/^## 2026-01-01/,$p' "$CL"; }

#     no section for today: one is added under the title, the rest is kept
printf '# Personas Changelog\n\n%s\n' "$OLD_PART" >"$CL"
out=$(run2 changelog Changed 'first a/b & c\d *x*' 2>&1 </dev/null)
rc=$?
printf '# Personas Changelog\n\n## %s\n\n### Changed\n- %s\n\n%s\n' "$TODAY" 'first a/b & c\d *x*' "$OLD_PART" >"$TMP/want.md"
if [ "$rc" -eq 0 ] && cmp -s "$CL" "$TMP/want.md" && [[ "$out" == *"Appended to CHANGELOG: [Changed]"* ]]; then
  ok "changelog: new date section under the title, entry text literal"
else
  nok "changelog: new date section (rc=$rc): $(cat "$CL")"
fi

#     today's section and the given section exist: the entry joins it
run2 changelog Changed "second" >/dev/null 2>&1 </dev/null
blk=$(today_block)
if [ "$(grep -c "^## $TODAY" "$CL")" -eq 1 ] && [ "$(grep -c '^### Changed$' <<<"$blk")" -eq 1 ] &&
  grep -qx -- '- second' <<<"$blk" && grep -qxF -- '- first a/b & c\d *x*' <<<"$blk" &&
  [ "$(old_part)" = "$OLD_PART" ]; then
  ok "changelog: existing date and section, entry added to it"
else
  nok "changelog: existing date and section: $(cat "$CL")"
fi

#     today's section exists, the given section does not: it is added inside
#     today's section, before the older date
run2 changelog Added "third" >/dev/null 2>&1 </dev/null
blk=$(today_block)
if [ "$(grep -c "^## $TODAY" "$CL")" -eq 1 ] && [ "$(grep -A1 '^### Added$' <<<"$blk" | tail -1)" = "- third" ] &&
  grep -qx -- '- second' <<<"$blk" && [ "$(old_part)" = "$OLD_PART" ] && ! grep -q 'third' <<<"$(old_part)"; then
  ok "changelog: existing date, new section added inside it"
else
  nok "changelog: existing date, new section: $(cat "$CL")"
fi

#     today's section is the last one in the file, and its heading has a title
printf '# Personas Changelog\n\n## %s — a title\n\n### Changed\n- kept\n' "$TODAY" >"$CL"
run2 changelog Removed "fourth" >/dev/null 2>&1 </dev/null
if [ "$(grep -c "^## $TODAY" "$CL")" -eq 1 ] && [ "$(tail -2 "$CL")" = $'### Removed\n- fourth' ] && grep -qx -- '- kept' "$CL"; then
  ok "changelog: today's titled section at the end of the file"
else
  nok "changelog: today's titled section at the end of the file: $(cat "$CL")"
fi

#     refusals leave the file as it was
cp "$CL" "$TMP/cl-before.md"
refused "changelog refuses an unknown section" "invalid section 'Fixed'" run2 changelog Fixed "x"
refused "changelog needs a section and an entry" "changelog requires" run2 changelog Changed
if cmp -s "$CL" "$TMP/cl-before.md"; then ok "changelog: a refused call leaves the file unchanged"; else nok "changelog: a refused call changed the file"; fi
mv "$CL" "$TMP/cl-away.md"
refused "changelog refuses a missing CHANGELOG.md" "CHANGELOG.md not found" run2 changelog Changed "x"
if [ ! -e "$CL" ]; then ok "changelog: a missing file is not created"; else nok "changelog: a missing file was created"; fi
mv "$TMP/cl-away.md" "$CL"

# 14. list refuses a name that leaves the personas dir, and bad --stale-days
refused "list refuses ../x" "invalid persona name" run2 list ../x
refused "list refuses base/../../x" "invalid persona name" run2 list base/../../x
refused "list refuses an absolute path" "invalid persona name" run2 list /etc/hostname
refused "list refuses --stale-days with no value" "--stale-days requires a value" run2 list all --stale-days
refused "list refuses --stale-days that is not a number" "invalid --stale-days" run2 list all --stale-days soon

# 15. the CLI refuses a call it cannot run
refused "no command prints the usage" "Usage: persona-refresh.sh" run2
refused "unknown command" "unknown command: frob" run2 frob
refused "bump needs a file" "bump requires" run2 bump
refused "apply needs a file" "apply requires" run2 apply

# 16. apply refuses content with no opening frontmatter: no `---` line at
#     all, and a `---` line that is only a rule further down in the body
persona "version: 1"
rc=0
printf 'body\nmore\n' | run2 apply "$P" >/dev/null 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 1 ] && grep -q 'missing opening frontmatter' "$TMP/err" && unchanged; then
  ok "apply refuses content with no --- line"
else
  nok "apply refuses content with no --- line (rc=$rc)"
fi
rc=0
printf 'body\n---\nmore\n' | run2 apply "$P" >/dev/null 2>"$TMP/err" || rc=$?
if [ "$rc" -eq 1 ] && grep -q 'missing opening frontmatter' "$TMP/err" && unchanged; then
  ok "apply refuses content whose only --- line is a rule in the body"
else
  nok "apply refuses content whose only --- line is a rule in the body (rc=$rc): $(head -3 "$P" | tr '\n' '|')"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
