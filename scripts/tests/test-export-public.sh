#!/usr/bin/env bash
# test-export-public.sh — tests for scripts/export-public.sh and its two
# checks, scripts/export-public/public-check.sh and standalone-check.sh
# (openspec change plugin-repo-split, tasks 5.1 to 5.7).
#
# The export and the public check run against a small made-up repository
# built in a scratch folder, with this repository's own allow list and
# templates, so a template that would fail the public check fails here. The
# name list is a made-up one: no real private name is written in this file.
# The standalone check runs against this checkout's ticket-auto-pipeline/,
# because "the pipeline runs with no other plugin" is a fact about the real
# plugin. No network, no model, no push: every git repository here is local.
#
# Usage: bash scripts/tests/test-export-public.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
EXPORT="$ROOT/scripts/export-public.sh"
LISTS="$ROOT/scripts/export-public"
CHECK="$LISTS/public-check.sh"
STANDALONE="$LISTS/standalone-check.sh"

PASS=0
FAIL=0
ok() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
ko() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}
expect() { # <name> <want> <got>
  if [ "$2" = "$3" ]; then ok "$1"; else ko "$1 (want '$2', got '$3')"; fi
}
has() { # <name> <file> <fixed text>
  if grep -qF -e "$3" "$2" 2>/dev/null; then ok "$1"; else ko "$1 (no '$3' in $2)"; fi
}
hasnt() { # <name> <file> <fixed text>
  if grep -qF -e "$3" "$2" 2>/dev/null; then ko "$1 ('$3' in $2)"; else ok "$1"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export EXPORT_TMPDIR="$TMP/stage"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

# Made-up private names and a made-up ticket prefix, in the list's format.
NAMES="$TMP/lists"
mkdir -p "$NAMES"
cp -r "$LISTS/templates" "$NAMES/"
cp "$LISTS/allow-list.txt" "$LISTS/private-links.txt" "$LISTS/public-check.sh" "$LISTS/standalone-check.sh" "$NAMES/"
printf '%s\n' '# test names' 'acme-bank' 'cs:(^|[^A-Za-z0-9])ZZZ-[0-9]' >"$NAMES/private-names.txt"
printf '%s\n' '# test rows' >"$NAMES/allow-lines.tsv"

# Token-shaped text, built in two parts so that this file holds none.
T_GHP="gh""p_abcdefghijklmnopqrstuvwx0123"
T_GHO="gh""o_abcdefghijklmnopqrstuvwx0123"
T_HOOK="https://hooks.slack"".com/services/T000/B000/XXXX"
T_URL="https://deploy"":s3cretpw@host.example/x"

# src <dir> — a made-up development repository with one commit.
src() {
  local d="$1" i
  mkdir -p "$d/ticket-auto-pipeline/.claude-plugin" "$d/ticket-auto-pipeline/lib/tests" \
    "$d/ticket-auto-pipeline/docs" "$d/ticket-auto-pipeline/evals/g" "$d/fleet-controller/lib/tests" "$d/scripts"
  cat >"$d/ticket-auto-pipeline/.claude-plugin/plugin.json" <<'EOF'
{
  "name": "ticket-auto-pipeline",
  "version": "1.2.3",
  "description": "A test pipeline.",
  "author": {
    "name": "Test Owner"
  },
  "repository": "https://github.com/example/dev-repo",
  "license": "UNLICENSED"
}
EOF
  printf '# pipeline\n\nSee [the guide](docs/guide.md) and [notes](../CHANGELOG.md).\n\n```\n[an example](no/such/file.md)\n```\n' >"$d/ticket-auto-pipeline/README.md"
  printf '# guide\n\nBack to [the readme](../README.md#top).\n' >"$d/ticket-auto-pipeline/docs/guide.md"
  printf '#!/usr/bin/env bash\nREPO="${GITHUB_ISSUE_REPO:-willard-pro/claude-plugins}" # export-public:issue-repo\necho "$REPO"\n' >"$d/ticket-auto-pipeline/lib/a.sh"
  printf '#!/usr/bin/env bash\necho ok\n' >"$d/ticket-auto-pipeline/lib/tests/test-a.sh"
  printf 'eval case\n' >"$d/ticket-auto-pipeline/evals/g/case.txt"
  printf '#!/usr/bin/env bash\necho paid\n' >"$d/fleet-controller/lib/fleet.sh"
  printf '#!/usr/bin/env bash\necho paid test\n' >"$d/fleet-controller/lib/tests/test-fleet.sh"
  printf 'disable=SC1090\n' >"$d/.shellcheckrc"
  {
    printf '# Changelog\n\nIntro text.\n\n'
    printf '## fleet-controller 9.9.9 (2026-01-02) — paid only\n\nPaid plugin text.\n\n'
    for i in $(seq 25 -1 1); do
      printf '## 1.2.%s (2026-01-01) — release %s\n\nFirst paragraph of %s.\nSecond line of it.\n\n- **Detail of %s.** Not in the notes.\n\n' "$i" "$i" "$i" "$i"
    done
  } >"$d/CHANGELOG.md"
  cat >"$d/Makefile" <<'EOF'
TEST_TARGETS := test-lib test-fleet
print-test-targets:
	@echo $(TEST_TARGETS)
test-lib:
	@echo "=== lib ==="
	bash ticket-auto-pipeline/lib/tests/test-a.sh
	CLAUDE_SKILLS_LIB="$(CURDIR)/ticket-auto-pipeline/lib" bash ticket-auto-pipeline/lib/tests/test-a.sh
	bash ticket-auto-pipeline/lib/tests/test-gone.sh
	FLEET="$(CURDIR)/fleet-controller/lib" bash ticket-auto-pipeline/lib/tests/test-a.sh
test-fleet:
	bash fleet-controller/lib/tests/test-fleet.sh
EOF
  git -C "$d" init -q -b main
  git -C "$d" add -A
  git -C "$d" commit -q -m "fixture"
  # Not tracked: never exported, whatever it is.
  printf 'left by accident\n' >"$d/ticket-auto-pipeline/lib/untracked.sh"
}

# x <out> <args...> — run the export; RC, and its output in $TMP/x.out / x.err.
x() {
  RC=0
  bash "$EXPORT" --lists "$NAMES" --no-standalone "$@" >"$TMP/x.out" 2>"$TMP/x.err" || RC=$?
}
# c <args...> — run the public check; RC, hits in $TMP/c.out, notes in c.err.
c() {
  RC=0
  bash "$CHECK" --lists "$NAMES" "$@" >"$TMP/c.out" 2>"$TMP/c.err" || RC=$?
}

# ── 5.1: a clean export into a plain folder ──────────────────────────────────
src "$TMP/src"
x --source "$TMP/src" "$TMP/out"
expect "clean export: exit 0" 0 "$RC"
O="$TMP/out"
has "LICENSE is the Apache-2.0 text" "$O/LICENSE" "Apache License"
has "LICENSE is version 2.0" "$O/LICENSE" "Version 2.0, January 2004"
has "NOTICE names the licence" "$O/NOTICE" "Apache License, Version 2.0"
has "README carries the released version" "$O/README.md" "release 1.2.3"
has "README gives the public install command" "$O/README.md" "claude plugin install ticket-auto-pipeline@willard-pro"
hasnt "README does not tell a reader to run an eval" "$O/README.md" "make eval"
expect "marketplace: named willard-pro" "willard-pro" "$(jq -r .name "$O/.claude-plugin/marketplace.json")"
expect "marketplace: one plugin" "1 ticket-auto-pipeline 1.2.3 ./ticket-auto-pipeline" \
  "$(jq -r '"\(.plugins | length) \(.plugins[0].name) \(.plugins[0].version) \(.plugins[0].source)"' "$O/.claude-plugin/marketplace.json")"
expect "exported plugin.json: Apache-2.0" "Apache-2.0" "$(jq -r .license "$O/ticket-auto-pipeline/.claude-plugin/plugin.json")"
expect "exported plugin.json: the public repository" "https://github.com/willard-pro/ticket-auto-pipeline" \
  "$(jq -r .repository "$O/ticket-auto-pipeline/.claude-plugin/plugin.json")"
expect "this repository's plugin.json is not changed (4.2)" "UNLICENSED" \
  "$(jq -r .license "$TMP/src/ticket-auto-pipeline/.claude-plugin/plugin.json")"
expect "source work tree is untouched" "?? ticket-auto-pipeline/lib/untracked.sh" "$(git -C "$TMP/src" status --porcelain)"
[ -f "$O/ticket-auto-pipeline/lib/a.sh" ] && ok "the plugin keeps its folder (D13)" || ko "the plugin keeps its folder (D13)"
[ ! -e "$O/ticket-auto-pipeline/evals" ] && ok "evals/ is not exported" || ko "evals/ is not exported"
[ ! -e "$O/fleet-controller" ] && ok "no private plugin folder" || ko "no private plugin folder"
[ ! -e "$O/ticket-auto-pipeline/lib/untracked.sh" ] && ok "an untracked file is not exported" || ko "an untracked file is not exported"
[ -f "$O/.shellcheckrc" ] && ok ".shellcheckrc is copied" || ko ".shellcheckrc is copied"
for f in Makefile scripts/run-tests.sh .github/workflows/test.yml .github/ISSUE_TEMPLATE/config.yml .github/ISSUE_TEMPLATE/agent-handoff-issue.yml; do
  [ -s "$O/$f" ] && ok "written: $f" || ko "written: $f"
done
has "issue template config points at the public repository" "$O/.github/ISSUE_TEMPLATE/config.yml" "github.com/willard-pro/ticket-auto-pipeline"
hasnt "the public Makefile calls no eval target" "$O/Makefile" "eval"
hasnt "the public workflow calls no eval target" "$O/.github/workflows/test.yml" "eval"
has "the public workflow uses shfmt 3.10.0" "$O/.github/workflows/test.yml" "SHFMT_VER: 3.10.0"
has "issue repo: a marked line gets the public repository" "$O/ticket-auto-pipeline/lib/a.sh" 'GITHUB_ISSUE_REPO:-willard-pro/ticket-auto-pipeline}'
hasnt "no warning when the mark is there" "$TMP/x.err" "GITHUB_ISSUE_REPO was not changed"
has "the skipped standalone check is said" "$TMP/x.err" "standalone check was skipped"

# test commands (5.6)
expect "test commands: the pipeline's, with the root as \${ROOT}" \
  'bash ticket-auto-pipeline/lib/tests/test-a.sh|CLAUDE_SKILLS_LIB="${ROOT}/ticket-auto-pipeline/lib" bash ticket-auto-pipeline/lib/tests/test-a.sh' \
  "$(grep -vE '^(#|$)' "$O/scripts/test-commands.txt" | paste -sd'|')"
RC=0
(cd "$O" && TEST_JOBS=2 bash scripts/run-tests.sh) >"$TMP/rt.out" 2>&1 || RC=$?
expect "the exported runner runs the exported commands" 0 "$RC"
has "the runner reports the count" "$TMP/rt.out" "2 passed, 0 failed"
expect "the runner's --shard 2/2 picks the second command" 1 "$(cd "$O" && bash scripts/run-tests.sh --list --shard 2/2 | grep -c CLAUDE_SKILLS_LIB)"
printf 'false ticket-auto-pipeline/lib/tests/test-a.sh\n' >>"$O/scripts/test-commands.txt"
RC=0
(cd "$O" && bash scripts/run-tests.sh) >"$TMP/rt.out" 2>&1 || RC=$?
expect "the runner exits 1 when a command fails" 1 "$RC"

# release notes (5.7)
expect "notes: the latest 20 pipeline entries" 20 "$(grep -c '^## ' "$O/CHANGELOG.md")"
has "notes: newest entry" "$O/CHANGELOG.md" "## 1.2.25 (2026-01-01) — release 25"
has "notes: first paragraph, both lines" "$O/CHANGELOG.md" "Second line of it."
hasnt "notes: nothing after the first paragraph" "$O/CHANGELOG.md" "Detail of"
hasnt "notes: entry 21 is not there" "$O/CHANGELOG.md" "## 1.2.5 "
hasnt "notes: another plugin's entry is not there" "$O/CHANGELOG.md" "fleet-controller 9.9.9"
hasnt "notes: the paid entry's text is not there" "$O/CHANGELOG.md" "Paid plugin text"
expect "notes: older history is one line" "Older releases are not published here." "$(tail -n 1 "$O/CHANGELOG.md")"

# The result passes the public check with the real allow list and templates.
c --report "$O"
expect "the clean export passes the public check" 0 "$RC"

# ── 5.1: a git repository gets one commit and the version tag ────────────────
git init -q -b main "$TMP/pub"
printf 'old\n' >"$TMP/pub/stale.txt"
git -C "$TMP/pub" add -A
git -C "$TMP/pub" commit -q -m "before"
x --source "$TMP/src" "$TMP/pub"
expect "git export: exit 0" 0 "$RC"
expect "git export: one new commit named for the version" "ticket-auto-pipeline 1.2.3" "$(git -C "$TMP/pub" log -1 --format=%s)"
expect "git export: tagged v1.2.3 at that commit" "$(git -C "$TMP/pub" rev-parse HEAD)" "$(git -C "$TMP/pub" rev-parse 'v1.2.3^{commit}' 2>/dev/null)"
expect "git export: a file the release does not hold is gone" "" "$(git -C "$TMP/pub" ls-files stale.txt)"
expect "git export: the work tree is clean" "" "$(git -C "$TMP/pub" status --porcelain)"
expect "git export: no remote was added" "" "$(git -C "$TMP/pub" remote)"
has "git export: says nothing was pushed" "$TMP/x.err" "Nothing was pushed"
x --source "$TMP/src" "$TMP/pub"
expect "the same version twice is refused" 1 "$RC"
has "the refusal names the tag" "$TMP/x.err" "already has the tag v1.2.3"

# Refusals about <out-dir>.
mkdir -p "$TMP/full" && printf 'x\n' >"$TMP/full/x"
x --source "$TMP/src" "$TMP/full"
expect "a folder that is not empty and no git repository is refused" 1 "$RC"
git init -q -b main "$TMP/dirty" && printf 'x\n' >"$TMP/dirty/x"
x --source "$TMP/src" "$TMP/dirty"
expect "a git repository with a dirty work tree is refused" 1 "$RC"
x --source "$TMP/src" "$TMP/src/inside"
expect "an <out-dir> inside the exported repository is refused" 1 "$RC"
[ ! -e "$TMP/src/inside" ] && ok "and is not made" || ko "and is not made"
RC=0
bash "$EXPORT" >/dev/null 2>&1 || RC=$?
expect "no <out-dir>: usage, exit 2" 2 "$RC"

# A new file under the pipeline that the allow list does not know stops it.
src "$TMP/src2"
printf 'new\n' >"$TMP/src2/ticket-auto-pipeline/NEWFILE.txt"
git -C "$TMP/src2" add -A && git -C "$TMP/src2" commit -q -m "new top-level file"
x --source "$TMP/src2" "$TMP/out2"
expect "a pipeline file on no export or omit line stops the export" 1 "$RC"
has "the unlisted file is named" "$TMP/x.err" "ticket-auto-pipeline/NEWFILE.txt"
[ ! -e "$TMP/out2" ] && ok "nothing was written" || ko "nothing was written"

# Without the mark the issue repository step does nothing, with a warning.
src "$TMP/src3"
sed -i 's/ # export-public:issue-repo//' "$TMP/src3/ticket-auto-pipeline/lib/a.sh"
git -C "$TMP/src3" commit -q -am "no mark"
x --source "$TMP/src3" "$TMP/out3"
has "no mark: a warning" "$TMP/x.err" "GITHUB_ISSUE_REPO was not changed"
expect "no mark: the old name is then a hit, and the export stops" 1 "$RC"

# ── 5.2 / 5.4: the public check, with plants ─────────────────────────────────
# plant <name> — a fresh copy of the clean export in $P.
plant() {
  P="$TMP/plant-$1"
  rm -rf "$P"
  cp -a "$TMP/out" "$P"
  sed -i '$d' "$P/scripts/test-commands.txt"
}
# hit <name> <kind> <path[:line]> — c.out has that hit.
hit() {
  if awk -F'\t' -v k="$2" -v p="$3" '$1 == k && $2 == p { f = 1 } END { exit !f }' "$TMP/c.out"; then ok "$1"; else ko "$1 (no $2 hit at $3: $(tr '\n' ';' <"$TMP/c.out" | cut -c1-300))"; fi
}

plant file
mkdir -p "$P/fleet-controller/lib" "$P/ticket-auto-pipeline/evals"
printf 'paid\n' >"$P/fleet-controller/lib/fleet.sh"
printf 'case\n' >"$P/ticket-auto-pipeline/evals/case.txt"
printf 'stray\n' >"$P/notes.txt"
c --report "$P"
expect "planted files: exit 1" 1 "$RC"
hit "a private plugin's file is a hit" file fleet-controller/lib/fleet.sh
hit "an omitted folder's file is a hit" file ticket-auto-pipeline/evals/case.txt
hit "a file outside the allow list is a hit" file notes.txt
expect "planted files: three hits, no other" 3 "$(wc -l <"$TMP/c.out")"
c "$P"
expect "without --report: exit 1" 1 "$RC"
expect "without --report: the first hit only" 1 "$(wc -l <"$TMP/c.out")"
has "without --report: the total is said" "$TMP/c.err" "3 hit(s)"

plant name
printf 'line one\nthe host of Acme-Bank is here\n' >"$P/ticket-auto-pipeline/docs/host.md"
printf '# see ZZZ-41 for why\nx=1 # buzzZZZ-9 is no ticket id\n' >"$P/ticket-auto-pipeline/lib/b.sh"
c --report "$P"
expect "planted names: exit 1" 1 "$RC"
hit "a private name is a hit, with file and line, whatever its case" name ticket-auto-pipeline/docs/host.md:2
hit "a real ticket id prefix is a hit" name ticket-auto-pipeline/lib/b.sh:1
expect "a prefix inside a longer word is no hit" 2 "$(wc -l <"$TMP/c.out")"

plant token
printf 'a\nb\ntoken = %s\n' "$T_GHP" >"$P/ticket-auto-pipeline/lib/c.sh"
printf 'oauth %s\n' "$T_GHO" >"$P/ticket-auto-pipeline/docs/t1.md"
printf 'hook %s\n' "$T_HOOK" >"$P/ticket-auto-pipeline/docs/t2.md"
printf 'clone %s\n' "$T_URL" >"$P/ticket-auto-pipeline/docs/t3.md"
printf 'key AI''zaSyA1234567890abcdefg\n' >"$P/ticket-auto-pipeline/docs/t4.md"
printf 'jwt ey''JhbGciOiJIUzI1NiJ9.ey''JzdWIiOiIxIn0.sig\n' >"$P/ticket-auto-pipeline/docs/t5.md"
printf '  redact  "%s"  \n' "$T_GHP" >"$P/ticket-auto-pipeline/lib/tests/test-a.sh"
printf 'token\tticket-auto-pipeline/lib/tests/test-a.sh\tredact  "%s"\n' "$T_GHP" >>"$NAMES/allow-lines.tsv"
printf 'token\tticket-auto-pipeline/lib/gone.sh\tno such line\n' >>"$NAMES/allow-lines.tsv"
c --report "$P"
expect "planted tokens: exit 1" 1 "$RC"
hit "a token shape is a hit, with file and line" token ticket-auto-pipeline/lib/c.sh:3
hit "new shape: another GitHub prefix" token ticket-auto-pipeline/docs/t1.md:1
hit "new shape: a Slack webhook" token ticket-auto-pipeline/docs/t2.md:1
hit "new shape: user and password in a URL" token ticket-auto-pipeline/docs/t3.md:1
hit "new shape: a Google API key" token ticket-auto-pipeline/docs/t4.md:1
hit "new shape: a JWT" token ticket-auto-pipeline/docs/t5.md:1
expect "a reviewed line is let through, re-indented or not" 6 "$(wc -l <"$TMP/c.out")"
has "an allow row that matches nothing is named" "$TMP/c.err" "rows that match nothing"
printf '%s\n' '# test rows' >"$NAMES/allow-lines.tsv"

plant link
printf 'See [gone](../../fleet-controller/README.md) and [ok](guide.md) and [web](https://example.com/x).\n\n```\n[fenced](nope.md)\n```\n[dead](nope.md "title")\n[abs](/etc/x.md)\n' >"$P/ticket-auto-pipeline/docs/links.md"
printf 'see openspec/changes/some-change/design.md\nand https://github.com/willard-pro/claude-plugins/issues/1\n' >"$P/ticket-auto-pipeline/lib/d.sh"
c --report "$P"
expect "planted links: exit 1" 1 "$RC"
hit "a link to a file outside the export is a hit" link ticket-auto-pipeline/docs/links.md:1
hit "a link to a file that does not exist is a hit" link ticket-auto-pipeline/docs/links.md:6
hit "an absolute path is a hit" link ticket-auto-pipeline/docs/links.md:7
hit "a change folder cited in text is a hit" link ticket-auto-pipeline/lib/d.sh:1
hit "the development repository's address is a hit" link ticket-auto-pipeline/lib/d.sh:2
expect "a good link, a web link and a fenced example are no hit" 5 "$(wc -l <"$TMP/c.out")"

# A file that looks binary is read too, and a symbolic link is always a hit.
plant binary
printf 'PNG\000\001\002 header\nacme-bank inside a binary-looking file\n\000\377' >"$P/ticket-auto-pipeline/docs/shot.png"
printf 'a\000c\000m\000e\000-\000b\000a\000n\000k\000\n\000' >"$P/ticket-auto-pipeline/docs/wide.txt"
ln -s /etc/hostname "$P/ticket-auto-pipeline/docs/link.md"
ln -s ../lib "$P/ticket-auto-pipeline/docs/libdir"
c --report "$P"
expect "binary and link plants: exit 1" 1 "$RC"
hit "a name in a file with NUL bytes is a hit" name ticket-auto-pipeline/docs/shot.png:2
hit "a name in a two-byte encoding is a hit" name ticket-auto-pipeline/docs/wide.txt:1
hit "a symbolic link to a file is a hit" file ticket-auto-pipeline/docs/link.md
hit "a symbolic link to a folder is a hit" file ticket-auto-pipeline/docs/libdir

# Names of files and folders are read too, not only what the files hold.
plant path
mkdir -p "$P/ticket-auto-pipeline/docs/acme-bank-notes" "$P/ticket-auto-pipeline/docs/plain"
printf 'nothing private in here\n' >"$P/ticket-auto-pipeline/docs/acme-bank-notes/a.md"
printf 'nothing private in here\n' >"$P/ticket-auto-pipeline/docs/acme-bank-notes/b.md"
printf 'nothing private in here\n' >"$P/ticket-auto-pipeline/docs/plain/Acme-Bank.md"
printf 'nothing private in here\n' >"$P/ticket-auto-pipeline/docs/plain/fix-ZZZ-12.md"
printf 'nothing private in here\n' >"$P/ticket-auto-pipeline/docs/plain/$T_GHP.txt"
ln -s plain "$P/ticket-auto-pipeline/docs/acme-bank-link"
c --report "$P"
expect "planted paths: exit 1" 1 "$RC"
hit "a private name only in a folder name is a hit" name ticket-auto-pipeline/docs/acme-bank-notes
hit "a private name only in a file name is a hit" name ticket-auto-pipeline/docs/plain/Acme-Bank.md
hit "a ticket id in a file name is a hit" name ticket-auto-pipeline/docs/plain/fix-ZZZ-12.md
hit "a token shape in a file name is a hit" token "ticket-auto-pipeline/docs/plain/$T_GHP.txt"
hit "a private name in a symbolic link's name is a hit" name ticket-auto-pipeline/docs/acme-bank-link
expect "files under a folder that is a hit are not listed again" 0 "$(grep -c 'acme-bank-notes/' "$TMP/c.out")"
has "a path hit says so" "$TMP/c.out" "(in the path)"
printf 'bad[pattern\n' >>"$NAMES/private-names.txt"
rm -rf "$P/ticket-auto-pipeline" "$P/scripts" "$P/.github"
c --report "$P"
expect "a bad pattern stops the path scan with exit 2 as well" 2 "$RC"
printf '%s\n' '# test names' 'acme-bank' 'cs:(^|[^A-Za-z0-9])ZZZ-[0-9]' >"$NAMES/private-names.txt"

# The public check finds every class of secret that the pipeline's own
# pattern (lib/secret-patterns.sh, SECRET_VALUE_PATTERN) finds. One sample
# per class of that pattern, in its order; a class added there with no
# sample here, or a sample the public check lets through, fails.
plant classes
# shellcheck source=/dev/null
source "$ROOT/ticket-auto-pipeline/lib/secret-patterns.sh"
SAMPLES="$TMP/samples.txt"
{
  printf '%s\n' "gh""s_abcdefghijklmnopqrstuvwx"
  printf '%s\n' "github""_pat_abcdefghijklmnopqrstuvwx"
  printf '%s\n' "lin""_oauth_abcdefghijklmnopqrstuv"
  printf '%s\n' "key sk""-abcdefghijklmnopqrstuvwx"
  printf '%s\n' "id AS""IAABCDEFGHIJKLMNOP end"
  printf '%s\n' "AI""zaSyA1234567890abcdefghijklmnopqrstu"
  printf '%s\n' "xo""xr-1234567890-abcdef"
  printf '%s\n' "https://hooks.slack"".com/services/T0/B0/x"
  printf '%s\n' "ey""JhbGciOiJIUzI1NiJ9.ey""JzdWIiOiIxIn0"
  printf '%s\n' "-----END RSA PRIVATE"" KEY-----"
  printf '%s\n' "hash \$2b""\$12\$abcdefghijklmnopqrstuv"
  printf '%s\n' "postgres://app"":pw12@db:5432/app"
  printf '%s\n' "Api-Key"": abcdef123"
} >"$SAMPLES"
cat >"$TMP/classes.py" <<'PYEOF'
import re, sys
pattern, samples = sys.argv[1], open(sys.argv[2]).read().splitlines()
parts, depth, cur, i = [], 0, '', 0
while i < len(pattern):
    ch = pattern[i]
    if ch == '\\':
        cur += pattern[i:i + 2]
        i += 2
        continue
    if ch == '[':
        j = pattern.index(']', i + 2)
        cur += pattern[i:j + 1]
        i = j + 1
        continue
    if ch == '(':
        depth += 1
    if ch == ')':
        depth -= 1
    if ch == '|' and depth == 0:
        parts.append(cur)
        cur = ''
    else:
        cur += ch
    i += 1
parts.append(cur)
bad = [str(n + 1) for n, part in enumerate(parts) if n >= len(samples) or not re.search(part, samples[n])]
print(f"{len(parts)} {len(samples)} {','.join(bad) or 'none'}")
PYEOF
expect "one sample for each class of SECRET_VALUE_PATTERN, each matched by its class" "13 13 none" \
  "$(python3 "$TMP/classes.py" "$SECRET_VALUE_PATTERN" "$SAMPLES")"
cp "$SAMPLES" "$P/ticket-auto-pipeline/docs/samples.txt"
c --report "$P"
expect "every class of SECRET_VALUE_PATTERN is a token hit of the public check" "$(seq 1 13 | paste -sd' ')" \
  "$(awk -F'\t' '$1 == "token" && $2 ~ /docs\/samples.txt:/ { sub(/.*:/, "", $2); print $2 }' "$TMP/c.out" | sort -un | paste -sd' ')"
printf 'DB_PASSWORD=hunter2hunter2\n' >"$P/ticket-auto-pipeline/docs/samples.txt"
c --report "$P"
hit "a value given to a secret's key is a hit, whatever the key's case" token ticket-auto-pipeline/docs/samples.txt:1

# A scan that cannot be made is never "no hit".
plant greperr
cp "$NAMES/private-names.txt" "$TMP/names.keep"
printf 'bad[pattern\n' >>"$NAMES/private-names.txt"
c --report "$P"
expect "a pattern grep cannot read: exit 2, not 0" 2 "$RC"
has "the pattern is printed" "$TMP/c.err" "bad[pattern"
has "grep's own message is printed" "$TMP/c.err" "grep:"
x --source "$TMP/src" "$TMP/out-err"
expect "the export stops with exit 2 when the scan cannot be made" 2 "$RC"
[ ! -e "$TMP/out-err" ] && ok "and writes nothing" || ko "and writes nothing"
x --report --source "$TMP/src" "$TMP/out-err"
expect "--report stops with exit 2 too" 2 "$RC"
cp "$TMP/names.keep" "$NAMES/private-names.txt"
rm -f "$NAMES/private-links.txt"
c "$P"
expect "a missing list: exit 2" 2 "$RC"
cp "$LISTS/private-links.txt" "$NAMES/"

# A plant in the source stops the export itself; --report lists and writes nothing.
src "$TMP/src4"
printf 'our customer acme-bank\n' >"$TMP/src4/ticket-auto-pipeline/docs/customer.md"
printf 'k=%s\n' "$T_GHP" >"$TMP/src4/ticket-auto-pipeline/lib/k.sh"
git -C "$TMP/src4" add -A && git -C "$TMP/src4" commit -q -m "plants"
x --source "$TMP/src4" "$TMP/out4"
expect "a planted name in the source stops the export" 1 "$RC"
[ ! -e "$TMP/out4" ] && ok "a stopped export writes nothing" || ko "a stopped export writes nothing"
expect "a stopped export prints the first hit with file and line" 1 "$(grep -c . "$TMP/x.out")"
x --report --source "$TMP/src4" "$TMP/out4"
expect "--report: exit 1 with hits" 1 "$RC"
expect "--report: every hit" "name token" "$(cut -f1 "$TMP/x.out" | sort -u | paste -sd' ')"
[ ! -e "$TMP/out4" ] && ok "--report writes nothing" || ko "--report writes nothing"
x --report --source "$TMP/src" "$TMP/out5"
expect "--report on a clean source: exit 0" 0 "$RC"
[ ! -e "$TMP/out5" ] && ok "--report on a clean source writes nothing" || ko "--report on a clean source writes nothing"
expect "no scratch copy is left behind" "" "$(find "$EXPORT_TMPDIR" -mindepth 1 -maxdepth 1 2>/dev/null | head -1)"

# The lists that ship: the private names file has the two real ticket prefixes
# and is itself on no export line.
has "private-names.txt lists a real ticket prefix" "$LISTS/private-names.txt" "CRE-[0-9]"
has "private-names.txt lists the other real ticket prefix" "$LISTS/private-names.txt" "WIL-[0-9]"
hasnt "the allow list exports nothing of scripts/export-public/" "$LISTS/allow-list.txt" "export scripts/"
hasnt "the allow list has no evals export line" "$LISTS/allow-list.txt" "export ticket-auto-pipeline/evals"

# ── 5.3: the standalone check, on this checkout's pipeline ───────────────────
SA="$TMP/sa"
mkdir -p "$SA/scripts"
cp -a "$ROOT/ticket-auto-pipeline" "$SA/"
rm -rf "$SA/ticket-auto-pipeline/evals"
cp "$LISTS/templates/scripts/run-tests.sh" "$SA/scripts/"
printf 'bash ticket-auto-pipeline/lib/tests/test-ticket-dir.sh\nbash ticket-auto-pipeline/lib/tests/test-not-in-the-fast-list.sh\n' >"$SA/scripts/test-commands.txt"
SA_FILES="$(cd "$SA" && find . -type f | LC_ALL=C sort | cksum)"
RC=0
bash "$STANDALONE" "$SA" >"$TMP/sa.out" 2>&1 || RC=$?
expect "standalone: the pipeline alone passes every step" 0 "$RC"
[ "$RC" -eq 0 ] || sed 's/^/    /' "$TMP/sa.out"
for s in "hook SessionStart lib-sync.sh" "ticket-env-check" "ticket-create" "router preamble" "entry gate wrote a verdict" \
  "post-spawn IMPLEMENT" "flow implement-complete" "finalize" "hook Stop stop-capture.sh" "tests (fast)"; do
  has "standalone: step passed: $s" "$TMP/sa.out" "PASS  $s"
done
has "standalone: only the fast tests ran" "$TMP/sa.out" "1 passed, 0 failed"
expect "standalone: no file is added to the checked folder" "$SA_FILES" "$(cd "$SA" && find . -type f | LC_ALL=C sort | cksum)"

# A script that needs a private plugin fails the check and is named.
printf '#!/usr/bin/env bash\necho "%s/lib/fleet-config.sh: No such file or directory" >&2\nexit 0\n' "fleet-controller" >"$SA/ticket-auto-pipeline/hooks/tmp-sweep.sh"
printf 'false ticket-auto-pipeline/lib/tests/test-ticket-dir.sh\n' >"$SA/scripts/test-commands.txt"
RC=0
bash "$STANDALONE" "$SA" >"$TMP/sa.out" 2>&1 || RC=$?
expect "standalone: a step that names a missing plugin fails the check" 1 "$RC"
has "standalone: the step is named" "$TMP/sa.out" "FAIL  hook SessionStart tmp-sweep.sh: names a plugin that is not installed"
has "standalone: a failed test fails the check" "$TMP/sa.out" "FAIL  tests (fast)"
RC=0
bash "$STANDALONE" --tests none "$TMP/out" >/dev/null 2>&1 || RC=$?
expect "standalone: a folder with no real plugin fails" 1 "$RC"
RC=0
bash "$STANDALONE" "$TMP/nothing" >/dev/null 2>&1 || RC=$?
expect "standalone: no plugin.json: usage, exit 2" 2 "$RC"

# ── 4.3: the three private plugins stay UNLICENSED ───────────────────────────
for p in fleet-controller ticket-planner grill-me; do
  expect "$p is UNLICENSED" "UNLICENSED" "$(jq -r .license "$ROOT/$p/.claude-plugin/plugin.json")"
done

echo
echo "test-export-public: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
