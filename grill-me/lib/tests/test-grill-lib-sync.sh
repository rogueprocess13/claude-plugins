#!/usr/bin/env bash
# test-grill-lib-sync.sh — grill-me's SessionStart sync hook (hooks/lib-sync.sh).
#
# It replaced an inline `bash -c 'cp ...'` in plugin.json that had no
# installed-version guard. Covers: registration, the guard, the stamp file
# ~/.claude/skills/lib/.sync-grill-me.json, and removal of files a version
# dropped (its own previous stamp only; see hooks/sync-contract.sh).
#
# Every case runs in a temp HOME with a fake plugin cache; the real ~/.claude
# is never read or written.
#
# Run: bash grill-me/lib/tests/test-grill-lib-sync.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
HOOK="$PLUGIN_DIR/hooks/lib-sync.sh"

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}
expect() { # <name> <expected> <got>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}
present() {
  if [ -e "$2" ]; then pass "$1"; else fail "$1" "missing: $2"; fi
}
absent() {
  if [ ! -e "$2" ]; then pass "$1"; else fail "$1" "still there: $2"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset GRILL_LIB_SYNC_FORCE CLAUDE_PLUGIN_ROOT

_home() { mktemp -d "$TMP/home.XXXXXX"; }
_cache() { echo "$1/.claude/plugins/cache/willard-pro-claude-plugins/grill-me"; }
_mk_root() { # <home> <version> <lib file>... -> root
  local h="$1" v="$2" root f
  shift 2
  root="$(_cache "$h")/$v"
  mkdir -p "$root/lib" "$root/hooks" "$root/.claude-plugin"
  cp "$HOOK" "$PLUGIN_DIR/hooks/sync-contract.sh" "$root/hooks/"
  printf '{"name":"grill-me","version":"%s"}\n' "$v" >"$root/.claude-plugin/plugin.json"
  for f in "$@"; do echo "echo $v" >"$root/lib/$f"; done
  echo "$root"
}
_record() { # <home> <version>
  printf '{"version":2,"plugins":{"grill-me@willard-pro-claude-plugins":[{"scope":"user","installPath":"%s","version":"%s"}]}}\n' \
    "$(_cache "$1")/$2" "$2" >"$1/.claude/plugins/installed_plugins.json"
}
_sync() { # <home> <root> [VAR=value...]
  local h="$1" root="$2"
  shift 2
  env "$@" HOME="$h" CLAUDE_PLUGIN_ROOT="$root" bash "$root/hooks/lib-sync.sh" 2>&1
}
_stamp() { echo "$1/.claude/skills/lib/.sync-grill-me.json"; }
_files() { jq -r '.files[]' "$(_stamp "$1")" 2>/dev/null | tr '\n' ' '; }

echo "registration"

# 1. plugin.json runs the hook script, not an inline copy, and the script is
#    executable.
cmd=$(jq -r '.hooks.SessionStart[].hooks[].command' "$PLUGIN_DIR/.claude-plugin/plugin.json")
# shellcheck disable=SC2016
expect "plugin.json calls hooks/lib-sync.sh" '${CLAUDE_PLUGIN_ROOT}/hooks/lib-sync.sh' "$cmd"
if [ -x "$HOOK" ]; then pass "hook is executable"; else fail "hook is executable" "mode"; fi
if [ -f "$PLUGIN_DIR/hooks/sync-contract.sh" ]; then
  pass "hooks/sync-contract.sh ships"
else
  fail "hooks/sync-contract.sh ships" "missing"
fi

echo ""
echo "guard"

# 2. A cached version that is not the recorded install copies nothing.
H=$(_home)
OLD=$(_mk_root "$H" 0.1.0 grill.sh only-old.sh)
NEW=$(_mk_root "$H" 0.2.0 grill.sh)
_record "$H" 0.2.0
out=$(_sync "$H" "$OLD")
absent "stale root: nothing copied" "$H/.claude/skills/lib/only-old.sh"
absent "stale root: no stamp" "$(_stamp "$H")"
if grep -q 'runs 0.1.0 but 0.2.0 is installed' <<<"$out"; then
  pass "stale root: one message says why"
else
  fail "stale root: one message says why" "$out"
fi

# 3. The recorded install copies silently and writes the stamp.
out=$(_sync "$H" "$NEW")
expect "installed root: silent" "" "$out"
expect "installed root: copied" "echo 0.2.0" "$(cat "$H/.claude/skills/lib/grill.sh")"
expect "stamp: plugin" "grill-me" "$(jq -r .plugin "$(_stamp "$H")")"
expect "stamp: version" "0.2.0" "$(jq -r .version "$(_stamp "$H")")"
expect "stamp: root" "$NEW" "$(jq -r .root "$(_stamp "$H")")"
expect "stamp: files" "lib/grill.sh " "$(_files "$H")"
expect "stamp: no temp file left" "" "$(find "$H/.claude/skills/lib" -name '.sync-*.tmp.*')"

# 4. A stale session after that changes neither the files nor the stamp.
before=$(cat "$(_stamp "$H")")
_sync "$H" "$OLD" >/dev/null
expect "stale root later: stamp unchanged" "$before" "$(cat "$(_stamp "$H")")"
expect "stale root later: files unchanged" "echo 0.2.0" "$(cat "$H/.claude/skills/lib/grill.sh")"

# 5. GRILL_LIB_SYNC_FORCE=1 and a root outside the cache sync.
_sync "$H" "$OLD" GRILL_LIB_SYNC_FORCE=1 >/dev/null
present "force: copied" "$H/.claude/skills/lib/only-old.sh"
H=$(_home)
_sync "$H" "$PLUGIN_DIR" >/dev/null
present "checkout: copied" "$H/.claude/skills/lib/grill.sh"
expect "checkout: stamp root" "$PLUGIN_DIR" "$(jq -r .root "$(_stamp "$H")")"

echo ""
echo "removal"

# 6. First run with no previous stamp removes nothing.
H=$(_home)
mkdir -p "$H/.claude/skills/lib"
echo x >"$H/.claude/skills/lib/grill-leftover.sh"
R1=$(_mk_root "$H" 0.1.0 grill.sh grill-old.sh)
_sync "$H" "$R1" >/dev/null
present "first run: leftover kept" "$H/.claude/skills/lib/grill-leftover.sh"

# 7. A version drops a file: removed. A person's file and a .bak stay.
echo x >"$H/.claude/skills/lib/my-notes.sh"
echo x >"$H/.claude/skills/lib/grill-old.sh.bak"
R2=$(_mk_root "$H" 0.2.0 grill.sh)
_sync "$H" "$R2" >/dev/null
absent "dropped file removed" "$H/.claude/skills/lib/grill-old.sh"
expect "new stamp does not list it" "lib/grill.sh " "$(_files "$H")"
present "person's file kept" "$H/.claude/skills/lib/my-notes.sh"
present ".bak kept" "$H/.claude/skills/lib/grill-old.sh.bak"
present "leftover from before any stamp kept" "$H/.claude/skills/lib/grill-leftover.sh"

# 8. A dropped file that another plugin's stamp lists stays; unsafe entries
#    (`..`, absolute, a directory) remove nothing.
H=$(_home)
mkdir -p "$H/.claude/skills/lib" "$H/.claude/skills/old-dir" "$H/outside"
echo x >"$H/.claude/skills/lib/shared-name.sh"
echo x >"$H/.claude/skills/old-dir/file.sh"
echo x >"$H/.claude/outside.txt"
echo x >"$H/outside/file.txt"
cat >"$(_stamp "$H")" <<JSON
{
  "plugin": "grill-me",
  "version": "0.1.0",
  "root": "/nowhere",
  "files": [
    "lib/shared-name.sh",
    "../outside.txt",
    "lib/../../outside.txt",
    "$H/outside/file.txt",
    "old-dir",
    "lib"
  ],
  "at": ""
}
JSON
cat >"$H/.claude/skills/lib/.sync-ticket-planner.json" <<JSON
{
  "plugin": "ticket-planner",
  "version": "1.0.0",
  "root": "/nowhere",
  "files": [
    "lib/shared-name.sh"
  ],
  "at": ""
}
JSON
R=$(_mk_root "$H" 0.2.0 grill.sh)
rc=0
_sync "$H" "$R" >/dev/null || rc=$?
expect "unsafe entries: exit 0" "0" "$rc"
present "file in another plugin's stamp kept" "$H/.claude/skills/lib/shared-name.sh"
present "entry with ..: kept" "$H/.claude/outside.txt"
present "absolute entry: kept" "$H/outside/file.txt"
present "directory entry: kept" "$H/.claude/skills/old-dir/file.sh"
present "lib/ entry: kept" "$H/.claude/skills/lib/grill.sh"

# 9. No lib/ under the root: exit 0, nothing done.
H=$(_home)
mkdir -p "$TMP/empty-root"
rc=0
HOME="$H" CLAUDE_PLUGIN_ROOT="$TMP/empty-root" bash "$HOOK" >/dev/null 2>&1 || rc=$?
expect "no lib/: exit 0" "0" "$rc"
absent "no lib/: nothing created" "$H/.claude/skills/lib"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
