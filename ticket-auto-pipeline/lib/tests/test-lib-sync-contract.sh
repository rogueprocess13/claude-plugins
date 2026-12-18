#!/usr/bin/env bash
# test-lib-sync-contract.sh — the sync contract of the SessionStart sync hooks
# (hooks/sync-contract.sh, used by hooks/lib-sync.sh): the stamp file
# ~/.claude/skills/lib/.sync-<plugin>.json and the removal of files a version
# dropped.
#
# These hooks delete files under a person's ~/.claude/skills, so most cases
# here are about what must stay: a person's own file, a .bak, a file another
# plugin's stamp lists, anything a stamp names that is not a plain file inside
# the folder, and everything on a first run.
#
# Every case runs the real hooks in a temp HOME with a fake plugin cache; the
# real ~/.claude is never read or written.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-lib-sync-contract.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PLUGIN_ROOT}/.." && pwd)"
FLEET_ROOT="$REPO_ROOT/fleet-controller"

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
present() { # <name> <path>
  if [ -e "$2" ] || [ -L "$2" ]; then pass "$1"; else fail "$1" "missing: $2"; fi
}
absent() { # <name> <path>
  if [ ! -e "$2" ] && [ ! -L "$2" ]; then pass "$1"; else fail "$1" "still there: $2"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset TICKET_LIB_SYNC_FORCE FLEET_LIB_SYNC_FORCE CLAUDE_PLUGIN_ROOT

MKT=willard-pro-claude-plugins

# A fake installed version of a plugin: the real hook and contract file, a
# plugin.json, and the lib files named. Prints the root.
_mk_root() { # <home> <plugin> <version> <lib file>...
  local h="$1" plugin="$2" v="$3" root f src
  shift 3
  root="$h/.claude/plugins/cache/$MKT/$plugin/$v"
  mkdir -p "$root/hooks" "$root/lib" "$root/.claude-plugin"
  src="$REPO_ROOT/$plugin"
  cp "$src/hooks/lib-sync.sh" "$src/hooks/sync-contract.sh" "$root/hooks/"
  printf '{"name":"%s","version":"%s"}\n' "$plugin" "$v" >"$root/.claude-plugin/plugin.json"
  for f in "$@"; do echo "echo $plugin $v" >"$root/lib/$f"; done
  echo "$root"
}
_record() { # <home> <plugin> <version>
  printf '{"version":2,"plugins":{"%s@%s":[{"scope":"user","installPath":"%s","version":"%s","lastUpdated":"2026-01-01T00:00:00.000Z"}]}}\n' \
    "$2" "$MKT" "$1/.claude/plugins/cache/$MKT/$2/$3" "$3" >"$1/.claude/plugins/installed_plugins.json"
}
_sync() { # <home> <root> [VAR=value...] -> hook output
  local h="$1" root="$2" hook
  shift 2
  hook="$root/hooks/lib-sync.sh"
  env "$@" HOME="$h" CLAUDE_PLUGIN_ROOT="$root" bash "$hook" 2>&1
}
_stamp() { echo "$1/.claude/skills/lib/.sync-$2.json"; }
_files() { jq -r '.files[]' "$(_stamp "$1" "$2")" 2>/dev/null | tr '\n' ' '; }
_home() { mktemp -d "$TMP/home.XXXXXX"; }
# A hand-written previous stamp in the contract's layout.
_write_stamp() { # <home> <plugin> <entry>...
  local h="$1" plugin="$2" e first=1
  shift 2
  mkdir -p "$h/.claude/skills/lib"
  {
    printf '{\n  "plugin": "%s",\n  "version": "0.0.1",\n  "root": "%s",\n  "files": [\n' \
      "$plugin" "$h/.claude/plugins/cache/$MKT/$plugin/0.0.1"
    for e in "$@"; do
      if [ -z "$first" ]; then printf ',\n'; fi
      first=""
      printf '    "%s"' "$e"
    done
    printf '\n  ],\n  "at": "2026-01-01T00:00:00Z"\n}\n'
  } >"$(_stamp "$h" "$plugin")"
}

echo "stamp"

# 1. The stamp names the plugin, version, root, every file written and a time.
H=$(_home)
R1=$(_mk_root "$H" ticket-auto-pipeline 0.1.0 a.sh old-helper.sh)
echo "# doc" >"$R1/pipeline-log-format.md"
mkdir -p "$R1/skills/ticket-flow"
echo '{}' >"$R1/skills/ticket-flow/workflow.json"
echo '{}' >"$R1/skills/ticket-flow/old-table.json"
_record "$H" ticket-auto-pipeline 0.1.0
out=$(_sync "$H" "$R1")
S=$(_stamp "$H" ticket-auto-pipeline)
expect "stamp: hook is silent" "" "$out"
expect "stamp: plugin" "ticket-auto-pipeline" "$(jq -r .plugin "$S")"
expect "stamp: version" "0.1.0" "$(jq -r .version "$S")"
expect "stamp: root" "$R1" "$(jq -r .root "$S")"
expect "stamp: files, relative to ~/.claude/skills, sorted" \
  "lib/a.sh lib/old-helper.sh pipeline-log-format.md ticket-flow/old-table.json ticket-flow/workflow.json " \
  "$(_files "$H" ticket-auto-pipeline)"
if grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' <<<"$(jq -r .at "$S")"; then
  pass "stamp: time is UTC ISO"
else
  fail "stamp: time is UTC ISO" "$(jq -r .at "$S")"
fi
expect "stamp: no temp file left" "" "$(find "$H/.claude/skills/lib" -name '.sync-*.tmp.*')"
expect "stamp: .plugin-root still written" "$R1" "$(cat "$H/.claude/skills/lib/.plugin-root")"
present "stamp: files were copied" "$H/.claude/skills/lib/a.sh"

# 1b. A template beside the scripts (lib/*.tmpl, workspace-claude-md) is
#     copied and listed, and the real one reaches a copied lib/.
HT=$(_home)
RT=$(_mk_root "$HT" ticket-auto-pipeline 0.1.0 a.sh workspace-claude-md.tmpl)
_record "$HT" ticket-auto-pipeline 0.1.0
out=$(_sync "$HT" "$RT")
expect "template: hook is silent" "" "$out"
expect "template: the stamp lists lib/*.tmpl" "lib/a.sh lib/workspace-claude-md.tmpl " \
  "$(_files "$HT" ticket-auto-pipeline)"
present "template: copied into lib/" "$HT/.claude/skills/lib/workspace-claude-md.tmpl"
if grep -qxF '_put lib "$_root/lib/"*.tmpl' "$PLUGIN_ROOT/hooks/lib-sync.sh" && [ -f "$LIB_DIR/workspace-claude-md.tmpl" ]; then
  pass "template: the real hook copies lib/*.tmpl and the template is there"
else
  fail "template: the real hook copies lib/*.tmpl and the template is there" "missing _put line or template"
fi

echo ""
echo "removal"

# 2. A version drops files: they are removed and the new stamp does not list
#    them. A person's own files and .bak files stay.
echo "mine" >"$H/.claude/skills/lib/my-notes.sh"
echo "mine" >"$H/.claude/skills/lib/gate-check.sh.bak-mine"
echo "mine" >"$H/.claude/skills/lib/old-helper.sh.bak"
echo "mine" >"$H/.claude/skills/ticket-flow/old-table.json.bak"
mkdir -p "$H/.claude/skills/my-skill"
echo "mine" >"$H/.claude/skills/my-skill/SKILL.md"
R2=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh new.sh)
mkdir -p "$R2/skills/ticket-flow"
echo '{}' >"$R2/skills/ticket-flow/workflow.json"
_record "$H" ticket-auto-pipeline 0.2.0
out=$(_sync "$H" "$R2")
expect "dropped: hook is silent" "" "$out"
absent "dropped: lib file removed" "$H/.claude/skills/lib/old-helper.sh"
absent "dropped: file outside lib/ removed" "$H/.claude/skills/ticket-flow/old-table.json"
absent "dropped: top-level file removed" "$H/.claude/skills/pipeline-log-format.md"
expect "dropped: new stamp lists the new version's files only" \
  "lib/a.sh lib/new.sh ticket-flow/workflow.json " "$(_files "$H" ticket-auto-pipeline)"
expect "dropped: stamp version" "0.2.0" "$(jq -r .version "$S")"
expect "dropped: kept file has the new content" "echo ticket-auto-pipeline 0.2.0" "$(cat "$H/.claude/skills/lib/a.sh")"
present "person's file kept" "$H/.claude/skills/lib/my-notes.sh"
present "person's .bak-mine kept" "$H/.claude/skills/lib/gate-check.sh.bak-mine"
present ".bak of a dropped file kept" "$H/.claude/skills/lib/old-helper.sh.bak"
present ".bak outside lib/ kept" "$H/.claude/skills/ticket-flow/old-table.json.bak"
present "person's own skill kept" "$H/.claude/skills/my-skill/SKILL.md"
present "the folder of a dropped file is kept" "$H/.claude/skills/ticket-flow"

# 3. First run with no previous stamp removes nothing, whatever is there.
H=$(_home)
mkdir -p "$H/.claude/skills/lib" "$H/.claude/skills/ticket-flow"
echo "old" >"$H/.claude/skills/lib/old-helper.sh"
echo "old" >"$H/.claude/skills/lib/state-machine.sh"
echo "old" >"$H/.claude/skills/ticket-flow/state-machine.json"
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
_sync "$H" "$R" >/dev/null
present "first run: leftover lib file kept" "$H/.claude/skills/lib/old-helper.sh"
present "first run: second leftover kept" "$H/.claude/skills/lib/state-machine.sh"
present "first run: leftover outside lib/ kept" "$H/.claude/skills/ticket-flow/state-machine.json"
expect "first run: stamp written" "lib/a.sh " "$(_files "$H" ticket-auto-pipeline)"

# 4. Entries a stamp must never be able to remove: a path with `..`, an
#    absolute path, a dotfile, a directory, a symlink, a file reached through a
#    folder that resolves outside ~/.claude/skills, a path with a quote.
H=$(_home)
SK="$H/.claude/skills"
mkdir -p "$SK/lib" "$SK/old-dir/sub" "$H/outside" "$H/elsewhere"
echo "keep" >"$H/outside/secret.txt"
echo "keep" >"$H/.claude/outside.txt"
echo "keep" >"$SK/old-dir/sub/file.sh"
echo "keep" >"$SK/lib/.plugin-root"
echo "keep" >"$SK/lib/.hidden.sh"
echo "keep" >"$H/elsewhere/linked-target.sh"
echo "keep" >"$H/elsewhere/in-linked-dir.sh"
ln -s "$H/elsewhere/linked-target.sh" "$SK/lib/link.sh"
ln -s "$H/elsewhere" "$SK/linked-dir"
echo "keep" >"$SK/lib/has\"quote.sh"
echo "plain" >"$SK/lib/plain-dropped.sh"
_write_stamp "$H" ticket-auto-pipeline \
  "../outside.txt" \
  "lib/../../outside.txt" \
  "lib/../../../outside/secret.txt" \
  "$H/outside/secret.txt" \
  "/etc/hostname" \
  "old-dir" \
  "old-dir/sub" \
  "old-dir/" \
  "lib" \
  "lib/.plugin-root" \
  "lib/.hidden.sh" \
  ".sync-other.json" \
  "lib/link.sh" \
  "linked-dir/in-linked-dir.sh" \
  'lib/has\"quote.sh' \
  "lib//plain-dropped.sh" \
  "" \
  "lib/not-there.sh" \
  "lib/plain-dropped.sh"
# Ten files: the stamp above has 18 entries, and a copy list under half of the
# previous one removes nothing (case 17).
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh b.sh c.sh d.sh e.sh f.sh g.sh h.sh i.sh j.sh)
rc=0
_sync "$H" "$R" >/dev/null || rc=$?
expect "unsafe entries: hook exits 0" "0" "$rc"
present "entry with ..: file above the folder kept" "$H/.claude/outside.txt"
present "entry with ..: file outside kept" "$H/outside/secret.txt"
present "directory entry: directory kept" "$SK/old-dir"
present "directory entry: its content kept" "$SK/old-dir/sub/file.sh"
present "directory entry: lib/ itself kept" "$SK/lib/a.sh"
present "dotfile entry: .plugin-root kept" "$SK/lib/.plugin-root"
present "dotfile entry: hidden file kept" "$SK/lib/.hidden.sh"
present "symlink entry: link kept" "$SK/lib/link.sh"
present "symlink entry: target kept" "$H/elsewhere/linked-target.sh"
present "folder resolving outside: file kept" "$H/elsewhere/in-linked-dir.sh"
present "entry with a quote: file kept" "$SK/lib/has\"quote.sh"
absent "the one plain entry is removed" "$SK/lib/plain-dropped.sh"

# 5. Another plugin's current stamp lists the file: it stays.
H=$(_home)
SK="$H/.claude/skills"
mkdir -p "$SK/lib"
echo "shared" >"$SK/lib/shared-name.sh"
echo "own" >"$SK/lib/own-dropped.sh"
_write_stamp "$H" ticket-auto-pipeline "lib/shared-name.sh" "lib/own-dropped.sh"
_write_stamp "$H" grill-me "lib/shared-name.sh"
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
_sync "$H" "$R" >/dev/null
present "listed by another plugin's stamp: kept" "$SK/lib/shared-name.sh"
absent "listed by no other stamp: removed" "$SK/lib/own-dropped.sh"
expect "another plugin's stamp is not rewritten" "lib/shared-name.sh " "$(_files "$H" grill-me)"

# 6. Another plugin's stamp cannot be read: its files are unknown, nothing is
#    removed in this run. The copy and the new stamp still happen.
H=$(_home)
SK="$H/.claude/skills"
mkdir -p "$SK/lib"
echo "own" >"$SK/lib/own-dropped.sh"
_write_stamp "$H" ticket-auto-pipeline "lib/own-dropped.sh"
echo 'not a stamp' >"$SK/lib/.sync-fleet-controller.json"
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
_sync "$H" "$R" >/dev/null
present "unreadable other stamp: nothing removed" "$SK/lib/own-dropped.sh"
expect "unreadable other stamp: own stamp written" "0.2.0" "$(jq -r .version "$(_stamp "$H" ticket-auto-pipeline)")"

# 7. The stamp cannot be written: the copy stays, nothing is removed, the old
#    stamp is unchanged, exit 0. (`mv` onto the stamp is made to fail.)
H=$(_home)
SK="$H/.claude/skills"
mkdir -p "$SK/lib" "$H/bin"
echo "own" >"$SK/lib/own-dropped.sh"
_write_stamp "$H" ticket-auto-pipeline "lib/own-dropped.sh"
before=$(cat "$(_stamp "$H" ticket-auto-pipeline)")
REAL_MV=$(command -v mv)
cat >"$H/bin/mv" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in *.sync-*) exit 1 ;; esac; done
exec "$REAL_MV" "\$@"
EOF
chmod +x "$H/bin/mv"
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
rc=0
_sync "$H" "$R" PATH="$H/bin:$PATH" >/dev/null || rc=$?
expect "stamp write fails: exit 0" "0" "$rc"
present "stamp write fails: copy in place" "$SK/lib/a.sh"
present "stamp write fails: nothing removed" "$SK/lib/own-dropped.sh"
expect "stamp write fails: old stamp unchanged" "$before" "$(cat "$(_stamp "$H" ticket-auto-pipeline)")"
expect "stamp write fails: no temp file left" "" "$(find "$SK/lib" -name '.sync-*.tmp.*')"

# 8. A root that ships nothing readable (an empty lib/) is not "a version that
#    dropped everything": the stamp and every file stay.
H=$(_home)
SK="$H/.claude/skills"
mkdir -p "$SK/lib"
echo "own" >"$SK/lib/own.sh"
_write_stamp "$H" ticket-auto-pipeline "lib/own.sh"
before=$(cat "$(_stamp "$H" ticket-auto-pipeline)")
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0)
_sync "$H" "$R" >/dev/null
present "empty copy list: file kept" "$SK/lib/own.sh"
expect "empty copy list: stamp unchanged" "$before" "$(cat "$(_stamp "$H" ticket-auto-pipeline)")"

# 9. A previous stamp that is not in the contract's layout lists nothing.
H=$(_home)
SK="$H/.claude/skills"
mkdir -p "$SK/lib"
echo "own" >"$SK/lib/own.sh"
echo '{"plugin":"ticket-auto-pipeline","files":["lib/own.sh"]}' >"$(_stamp "$H" ticket-auto-pipeline)"
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
_sync "$H" "$R" >/dev/null
present "one-line previous stamp: nothing removed" "$SK/lib/own.sh"
expect "one-line previous stamp: replaced by a new one" "lib/a.sh " "$(_files "$H" ticket-auto-pipeline)"

echo ""
echo "guard and fail-open"

# 10. A cached version that is not the recorded install copies nothing, writes
#     no stamp, removes nothing, and says why.
H=$(_home)
OLD=$(_mk_root "$H" ticket-auto-pipeline 0.1.0 a.sh)
NEW=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh only-new.sh)
_record "$H" ticket-auto-pipeline 0.2.0
_sync "$H" "$NEW" >/dev/null
before=$(cat "$(_stamp "$H" ticket-auto-pipeline)")
out=$(_sync "$H" "$OLD")
if grep -q 'runs 0.1.0 but 0.2.0 is installed' <<<"$out"; then
  pass "guard: one message says why"
else
  fail "guard: one message says why" "$out"
fi
expect "guard: stamp unchanged" "$before" "$(cat "$(_stamp "$H" ticket-auto-pipeline)")"
present "guard: the installed version's file is not removed" "$H/.claude/skills/lib/only-new.sh"
expect "guard: nothing copied" "echo ticket-auto-pipeline 0.2.0" "$(cat "$H/.claude/skills/lib/a.sh")"

# 11. Without hooks/sync-contract.sh the hook still copies; no stamp, no removal.
H=$(_home)
SK="$H/.claude/skills"
mkdir -p "$SK/lib"
echo "own" >"$SK/lib/own-dropped.sh"
_write_stamp "$H" ticket-auto-pipeline "lib/own-dropped.sh"
before=$(cat "$(_stamp "$H" ticket-auto-pipeline)")
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
rm -f "$R/hooks/sync-contract.sh"
rc=0
_sync "$H" "$R" >/dev/null || rc=$?
expect "no contract file: exit 0" "0" "$rc"
present "no contract file: copy in place" "$SK/lib/a.sh"
present "no contract file: nothing removed" "$SK/lib/own-dropped.sh"
expect "no contract file: stamp unchanged" "$before" "$(cat "$(_stamp "$H" ticket-auto-pipeline)")"

# 12. A checkout (a root outside the cache) syncs and stamps its own root.
H=$(_home)
out=$(_sync "$H" "$PLUGIN_ROOT")
expect "checkout: hook is silent" "" "$out"
expect "checkout: stamp root is the checkout" "$PLUGIN_ROOT" "$(jq -r .root "$(_stamp "$H" ticket-auto-pipeline)")"
expect "checkout: stamp version is plugin.json's" \
  "$(jq -r .version "$PLUGIN_ROOT/.claude-plugin/plugin.json")" "$(jq -r .version "$(_stamp "$H" ticket-auto-pipeline)")"
missing=""
while IFS= read -r rel; do
  [ -f "$H/.claude/skills/$rel" ] || missing="$missing $rel"
done < <(jq -r '.files[]' "$(_stamp "$H" ticket-auto-pipeline)")
expect "checkout: every listed file exists" "" "$missing"
unlisted=$(cd "$H/.claude/skills" && find . -type f ! -name '.*' | sed 's|^\./||' | LC_ALL=C sort |
  LC_ALL=C comm -23 - <(jq -r '.files[]' "$(_stamp "$H" ticket-auto-pipeline)" | LC_ALL=C sort) | tr '\n' ' ')
expect "checkout: every copied file is listed" "" "$unlisted"
for rel in lib/ticket-preamble.sh ticket-setup/setup.sh ticket-flow/workflow.json pipeline-log-format.md; do
  if jq -e --arg r "$rel" '.files | index($r)' "$(_stamp "$H" ticket-auto-pipeline)" >/dev/null; then
    pass "checkout: lists $rel"
  else
    fail "checkout: lists $rel" "not in the stamp"
  fi
done

echo ""
echo "two plugins, one folder"

# 13. The config.sh collision: fleet-controller once shipped lib/config.sh, as
#     the pipeline does. The new fleet version does not ship it; the pipeline's
#     current stamp lists it, so the fleet sync leaves it alone.
H=$(_home)
SK="$H/.claude/skills"
PR=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 config.sh a.sh)
_sync "$H" "$PR" >/dev/null
F1=$(_mk_root "$H" fleet-controller 0.1.0 config.sh fleet-old.sh fleet-a.sh)
_sync "$H" "$F1" >/dev/null
expect "collision: fleet's stamp listed config.sh" "lib/config.sh lib/fleet-a.sh lib/fleet-old.sh " "$(_files "$H" fleet-controller)"
_sync "$H" "$PR" >/dev/null
F2=$(_mk_root "$H" fleet-controller 0.2.0 fleet-config.sh fleet-a.sh)
_sync "$H" "$F2" >/dev/null
present "collision: config.sh kept (the pipeline's stamp lists it)" "$SK/lib/config.sh"
expect "collision: it is the pipeline's copy" "echo ticket-auto-pipeline 0.2.0" "$(cat "$SK/lib/config.sh")"
absent "collision: fleet's own dropped file removed" "$SK/lib/fleet-old.sh"
expect "collision: fleet's new stamp" "lib/fleet-a.sh lib/fleet-config.sh " "$(_files "$H" fleet-controller)"
expect "collision: the pipeline's stamp is untouched" "lib/a.sh lib/config.sh " "$(_files "$H" ticket-auto-pipeline)"
# The other way round: the pipeline drops a name fleet still ships.
P3=$(_mk_root "$H" ticket-auto-pipeline 0.3.0 config.sh b.sh)
_write_stamp "$H" ticket-auto-pipeline "lib/a.sh" "lib/config.sh" "lib/fleet-a.sh"
_sync "$H" "$P3" >/dev/null
present "collision: the pipeline leaves a file fleet's stamp lists" "$SK/lib/fleet-a.sh"
absent "collision: the pipeline's own dropped file removed" "$SK/lib/a.sh"

echo ""
echo "incomplete source folder"

# 16. A half-extracted root (no plugin.json): the copy runs, the previous
#     stamp stays as it was, and nothing is removed.
H=$(_home)
SK="$H/.claude/skills"
R1=$(_mk_root "$H" ticket-auto-pipeline 0.1.0 a.sh b.sh c.sh d.sh)
_sync "$H" "$R1" >/dev/null
before=$(cat "$(_stamp "$H" ticket-auto-pipeline)")
R2=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh b.sh c.sh)
rm -f "$R2/.claude-plugin/plugin.json"
rc=0
out=$(_sync "$H" "$R2") || rc=$?
expect "half-extracted: hook exits 0" "0" "$rc"
present "half-extracted: the file the new folder lacks is kept" "$SK/lib/d.sh"
expect "half-extracted: the previous stamp is unchanged" "$before" "$(cat "$(_stamp "$H" ticket-auto-pipeline)")"
expect "half-extracted: the files found were still copied" "echo ticket-auto-pipeline 0.2.0" "$(cat "$SK/lib/a.sh")"
expect "half-extracted: one stderr line" "1" "$(printf '%s\n' "$out" | grep -c 'sync-contract:')"
# A plugin.json that names another plugin is not this plugin's folder either.
printf '{"name":"fleet-controller","version":"0.2.0"}\n' >"$R2/.claude-plugin/plugin.json"
_sync "$H" "$R2" >/dev/null
present "wrong plugin name: nothing removed" "$SK/lib/d.sh"
expect "wrong plugin name: the previous stamp is unchanged" "$before" "$(cat "$(_stamp "$H" ticket-auto-pipeline)")"
# First run (no previous stamp) from a half-extracted root writes no stamp.
H=$(_home)
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
rm -f "$R/.claude-plugin/plugin.json"
_sync "$H" "$R" >/dev/null
absent "half-extracted first run: no stamp" "$(_stamp "$H" ticket-auto-pipeline)"
present "half-extracted first run: file copied" "$H/.claude/skills/lib/a.sh"

# 17. A whole folder whose copy list shrank by more than half: the new stamp is
#     written with the new version and both lists, nothing is removed, and one
#     stderr line says so. A second run of the same version changes nothing,
#     so no entry point retries for ever.
H=$(_home)
SK="$H/.claude/skills"
R1=$(_mk_root "$H" ticket-auto-pipeline 0.1.0 a.sh b.sh c.sh d.sh e.sh)
_sync "$H" "$R1" >/dev/null
R2=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh b.sh)
echo "mine" >"$SK/lib/my-notes.sh"
rc=0
out=$(_sync "$H" "$R2") || rc=$?
S=$(_stamp "$H" ticket-auto-pipeline)
expect "shrunk list: hook exits 0" "0" "$rc"
for f in c.sh d.sh e.sh; do present "shrunk list: $f kept" "$SK/lib/$f"; done
expect "shrunk list: the stamp has the new version" "0.2.0" "$(jq -r .version "$S")"
expect "shrunk list: the stamp has the new root" "$R2" "$(jq -r .root "$S")"
expect "shrunk list: the stamp lists the old and the new files" \
  "lib/a.sh lib/b.sh lib/c.sh lib/d.sh lib/e.sh " "$(_files "$H" ticket-auto-pipeline)"
expect "shrunk list: the new files were copied" "echo ticket-auto-pipeline 0.2.0" "$(cat "$SK/lib/a.sh")"
expect "shrunk list: one stderr line" "1" "$(printf '%s\n' "$out" | grep -c .)"
case "$out" in
*"copy list fell from 5 to 2"*"nothing removed"*) pass "shrunk list: the line names both counts" ;;
*) fail "shrunk list: the line names both counts" "got: $out" ;;
esac
# The check reads the plugin as in step: stamp version equals the record's.
_record "$H" ticket-auto-pipeline 0.2.0
expect "shrunk list: the freshness check reads ok" "LIB_SYNC|ticket-auto-pipeline|ok|0.2.0|0.2.0" \
  "$(HOME="$H" bash "$LIB_DIR/lib-sync-check.sh" check ticket-auto-pipeline 2>/dev/null)"
_sync "$H" "$R2" >/dev/null 2>&1
for f in c.sh d.sh e.sh; do present "shrunk list, second run: $f kept" "$SK/lib/$f"; done
expect "shrunk list, second run: the stamp still lists both" \
  "lib/a.sh lib/b.sh lib/c.sh lib/d.sh lib/e.sh " "$(_files "$H" ticket-auto-pipeline)"
# A later normal sync (its list is at least half of the stamp's) removes what
# that stamp listed and the new version dropped, and nothing else.
R3=$(_mk_root "$H" ticket-auto-pipeline 0.3.0 a.sh c.sh f.sh)
_record "$H" ticket-auto-pipeline 0.3.0
out=$(_sync "$H" "$R3")
expect "after a shrunk run: the normal sync is silent" "" "$out"
for f in b.sh d.sh e.sh; do absent "after a shrunk run: dropped $f removed" "$SK/lib/$f"; done
for f in a.sh c.sh f.sh; do present "after a shrunk run: shipped $f kept" "$SK/lib/$f"; done
present "after a shrunk run: a person's file kept" "$SK/lib/my-notes.sh"
expect "after a shrunk run: the stamp lists only the new version's files" \
  "lib/a.sh lib/c.sh lib/f.sh " "$(_files "$H" ticket-auto-pipeline)"
expect "after a shrunk run: stamp version" "0.3.0" "$(jq -r .version "$(_stamp "$H" ticket-auto-pipeline)")"
# An unsafe entry of the previous stamp is not carried into the new one.
H=$(_home)
SK="$H/.claude/skills"
mkdir -p "$SK/lib"
_write_stamp "$H" ticket-auto-pipeline "lib/a.sh" "lib/b.sh" "lib/c.sh" "../outside.txt" "lib/.hidden.sh"
echo "keep" >"$H/.claude/outside.txt"
R=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
_sync "$H" "$R" >/dev/null 2>&1
expect "shrunk list: unsafe old entries are not written again" \
  "lib/a.sh lib/b.sh lib/c.sh " "$(_files "$H" ticket-auto-pipeline)"
present "shrunk list: file above the folder kept" "$H/.claude/outside.txt"
# An incomplete folder with a shrunk list is the incomplete case: no stamp.
H=$(_home)
SK="$H/.claude/skills"
R1=$(_mk_root "$H" ticket-auto-pipeline 0.1.0 a.sh b.sh c.sh d.sh e.sh)
_sync "$H" "$R1" >/dev/null
before=$(cat "$(_stamp "$H" ticket-auto-pipeline)")
R2=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh)
rm -f "$R2/.claude-plugin/plugin.json"
_sync "$H" "$R2" >/dev/null 2>&1
expect "incomplete and shrunk: the previous stamp is unchanged" "$before" "$(cat "$(_stamp "$H" ticket-auto-pipeline)")"
for f in b.sh c.sh d.sh e.sh; do present "incomplete and shrunk: $f kept" "$SK/lib/$f"; done

# 18. A normal update (the list is at least half of the previous one) still
#     removes the dropped file. Exactly half is allowed.
H=$(_home)
SK="$H/.claude/skills"
R1=$(_mk_root "$H" ticket-auto-pipeline 0.1.0 a.sh b.sh c.sh d.sh)
_sync "$H" "$R1" >/dev/null
R2=$(_mk_root "$H" ticket-auto-pipeline 0.2.0 a.sh b.sh)
out=$(_sync "$H" "$R2")
expect "normal update: hook is silent" "" "$out"
absent "normal update: dropped file removed" "$SK/lib/c.sh"
absent "normal update: second dropped file removed" "$SK/lib/d.sh"
expect "normal update: new stamp" "lib/a.sh lib/b.sh " "$(_files "$H" ticket-auto-pipeline)"
expect "normal update: stamp version" "0.2.0" "$(jq -r .version "$(_stamp "$H" ticket-auto-pipeline)")"

echo ""
echo "sync-contract.sh"

# 14. Path rule, case by case.
# shellcheck source=/dev/null
source "$PLUGIN_ROOT/hooks/sync-contract.sh"
for ok in "lib/a.sh" "pipeline-log-format.md" "ticket-create/templates/bug.md" "lib/a b.sh" "lib/a..b.sh"; do
  if _sc_rel_ok "$ok"; then pass "path accepted: $ok"; else fail "path accepted: $ok" "rejected"; fi
done
for bad in "" "/abs/x.sh" ".." "../x.sh" "lib/../x.sh" "lib/.." "lib/.x.sh" ".x" "./lib/a.sh" "lib/" "lib//a.sh" \
  'lib/a"b.sh' 'lib/a\b.sh' $'lib/a\tb.sh' $'lib/a\nb.sh'; do
  if _sc_rel_ok "$bad"; then fail "path rejected: $(printf '%q' "$bad")" "accepted"; else pass "path rejected: $(printf '%q' "$bad")"; fi
done

# 15. No wildcard removal and no directory removal in the contract file.
if grep -Eq 'rm -[a-zA-Z]*r|rmdir|rm [^|;]*\*' "$PLUGIN_ROOT/hooks/sync-contract.sh"; then
  fail "contract removes single files only" "found a recursive, directory or wildcard removal"
else
  pass "contract removes single files only"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
