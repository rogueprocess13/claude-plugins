#!/usr/bin/env bash
# test-lib-sync-check.sh — the shared scripts in ~/.claude/skills follow the
# installed version of every plugin when no SessionStart fired (a plugin
# updated and reloaded inside a running session).
#
# Covers lib/lib-sync-check.sh (lib_sync_state, lib_sync_ensure, the CLI) and
# the block at the top of lib/ticket-preamble.sh that calls it. The check
# compares each plugin's stamp (~/.claude/skills/lib/.sync-<plugin>.json) with
# the install record. Every case runs in a temp HOME with a fake plugin cache
# whose versions carry the real sync hooks; the real ~/.claude is never read
# or written.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-lib-sync-check.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${PLUGIN_ROOT}/.." && pwd)"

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
expect() {
  # expect <name> <expected> <got>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset TICKET_LIB_SYNC_CHECK TICKET_LIB_SYNC_FORCE _TP_LIB_SYNC_REEXEC _TP_LIB_SYNC_NOTE CLAUDE_PLUGIN_ROOT
unset FLEET_LIB_SYNC_FORCE PLANNER_LIB_SYNC_FORCE GRILL_LIB_SYNC_FORCE PLANNER_DEV_ROOT
# The planner's hook overlays a source checkout it finds above the project
# dir. This suite runs inside one, so the overlay is switched off.
export PLANNER_DEV_SYNC=0
export CLAUDE_PROJECT_DIR="$TMP"

PIPE=ticket-auto-pipeline

# The preamble's own block, cut from the real file (from its first line to the
# line before the first lib it sources), with a body that says which version
# ran and how. So the tests run the shipped block, not a copy of it.
_preamble_stub() { # <version> -> stub text on stdout
  awk '/^# heartbeat.sh provides/ { exit } { print }' "$LIB_DIR/ticket-preamble.sh"
  cat <<EOF
if [ "\${BASH_SOURCE[0]}" = "\${0}" ]; then _how=executed; else _how=sourced; fi
echo "body $1 \$_how reexec=\${_TP_LIB_SYNC_REEXEC:-} note=\${_TP_LIB_SYNC_NOTE:-} args=\$*"
echo "$1" >>"\$HOME/body-runs"
EOF
}

_hook_rel() {
  case "$1" in ticket-planner) echo hooks/planner-lib-sync.sh ;; *) echo hooks/lib-sync.sh ;; esac
}
_cache() { echo "$1/.claude/plugins/cache/mkt/${2:-$PIPE}"; }

# One cached version of a plugin, with the real sync hook and contract file
# and one lib file that names the version. Prints the root.
_mk_version() { # <home> <plugin> <version> [<extra lib file>...]
  local h="$1" plugin="$2" v="$3" root f
  shift 3
  root="$(_cache "$h" "$plugin")/$v"
  mkdir -p "$root/hooks" "$root/lib" "$root/.claude-plugin"
  cp "$REPO_ROOT/$plugin/$(_hook_rel "$plugin")" "$REPO_ROOT/$plugin/hooks/sync-contract.sh" "$root/hooks/"
  printf '{"name":"%s","version":"%s"}\n' "$plugin" "$v" >"$root/.claude-plugin/plugin.json"
  echo "echo $v" >"$root/lib/$plugin-marker.sh"
  for f in "$@"; do echo "echo $v" >"$root/lib/$f"; done
  if [ "$plugin" = "$PIPE" ]; then
    cp "$LIB_DIR/lib-sync-check.sh" "$LIB_DIR/plugin-root.sh" "$root/lib/"
    _preamble_stub "$v" >"$root/lib/ticket-preamble.sh"
  fi
  echo "$root"
}

# Run a version's own hook in the fake HOME, as a session start would.
_session_start() { # <home> <plugin> <version>
  local root
  root="$(_cache "$1" "$2")/$3"
  HOME="$1" CLAUDE_PLUGIN_ROOT="$root" TICKET_LIB_SYNC_FORCE=1 FLEET_LIB_SYNC_FORCE=1 \
    PLANNER_LIB_SYNC_FORCE=1 GRILL_LIB_SYNC_FORCE=1 bash "$root/$(_hook_rel "$2")" >/dev/null 2>&1
}

# A fresh HOME: the pipeline cached at 0.9.0 (which also ships only-old.sh)
# and 0.10.0 (text order would pick 0.9.0), ~/.claude/skills synced from
# 0.9.0. Prints the HOME path.
_mk_home() {
  local h
  h=$(mktemp -d "$TMP/home.XXXXXX")
  _mk_version "$h" "$PIPE" 0.9.0 only-old.sh >/dev/null
  _mk_version "$h" "$PIPE" 0.10.0 >/dev/null
  _session_start "$h" "$PIPE" 0.9.0
  echo "$h"
}

# Write the install record. Each argument is plugin=version[=lastUpdated[=key]];
# entries of one plugin are listed in the order given.
_install() { # <home> <entry>...
  local h="$1" e plugin v ts key json
  shift
  json='{"version":2,"plugins":{}}'
  for e in "$@"; do
    IFS='=' read -r plugin v ts key <<<"$e"
    json=$(jq -c --arg k "${key:-$plugin@mkt}" --arg p "$(_cache "$h" "$plugin")/$v" --arg v "$v" \
      --arg ts "${ts:-2026-01-01T00:00:00.000Z}" \
      '.plugins[$k] += [{scope: "user", installPath: $p, version: $v, lastUpdated: $ts}]' <<<"$json")
  done
  # Pretty-printed over several lines, as Claude Code writes it.
  jq . <<<"$json" >"$h/.claude/plugins/installed_plugins.json"
}
_marker() { sed 's/^echo //' "$1/.claude/skills/lib/${2:-$PIPE}-marker.sh" 2>/dev/null || true; }
_stamp() { echo "$1/.claude/skills/lib/.sync-${2:-$PIPE}.json"; }
_stamp_version() { jq -r .version "$(_stamp "$1" "${2:-$PIPE}")" 2>/dev/null || true; }
_recorded() { head -1 "$1/.claude/skills/lib/.plugin-root" 2>/dev/null || true; }
# One plugin's line: field 3 state, 4 stamp version, 5 installed version.
_line() { sed -n "/^LIB_SYNC|${2:-$PIPE}|/p" <<<"$1"; }
_state() { _line "$1" "${2:-$PIPE}" | cut -d'|' -f3; }
_check() { HOME="$1" bash "$LIB_DIR/lib-sync-check.sh" check 2>/dev/null; }
_ensure() { HOME="$1" bash "$LIB_DIR/lib-sync-check.sh" ensure 2>"$1/stderr"; }

echo "lib-sync-check.sh"

# 1. In sync: no hook runs, nothing is copied.
H=$(_mk_home)
_install "$H" "$PIPE=0.9.0"
echo "echo local-edit" >"$H/.claude/skills/lib/$PIPE-marker.sh"
before=$(cat "$(_stamp "$H")")
out=$(_ensure "$H")
expect "in sync: line" "LIB_SYNC|$PIPE|ok|0.9.0|0.9.0" "$(_line "$out")"
expect "in sync: no copy" "local-edit" "$(_marker "$H")"
expect "in sync: stamp untouched" "$before" "$(cat "$(_stamp "$H")")"
expect "in sync: no stderr" "" "$(cat "$H/stderr")"
expect "in sync: one line per plugin" "4" "$(grep -c '^LIB_SYNC|' <<<"$out")"
expect "in sync: a plugin with no record is unknown" "LIB_SYNC|fleet-controller|unknown||" "$(_line "$out" fleet-controller)"

# 2. Stale: the installed version's files land, the file it dropped is gone,
#    the stamp and .plugin-root are updated.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
out=$(_check "$H")
expect "stale: check line" "LIB_SYNC|$PIPE|stale|0.9.0|0.10.0" "$(_line "$out")"
expect "stale: check copies nothing" "0.9.0" "$(_marker "$H")"
out=$(_ensure "$H")
expect "stale: ensure line" "LIB_SYNC|$PIPE|synced|0.10.0|0.10.0" "$(_line "$out")"
expect "stale: files are the installed version's" "0.10.0" "$(_marker "$H")"
if [ ! -e "$H/.claude/skills/lib/only-old.sh" ]; then
  pass "stale: the file 0.10.0 dropped is gone"
else
  fail "stale: the file 0.10.0 dropped is gone" "only-old.sh is still there"
fi
expect "stale: stamp says the installed version" "0.10.0" "$(_stamp_version "$H")"
expect "stale: .plugin-root updated" "$(_cache "$H")/0.10.0" "$(_recorded "$H")"
expect "stale: one stderr line" "lib-sync: $PIPE re-synced 0.9.0 -> 0.10.0" "$(cat "$H/stderr")"
expect "stale: second check is ok" "ok" "$(_state "$(_check "$H")")"

# 3. No stamp with an install present is stale. With no previous stamp the
#    sync removes nothing.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
rm -f "$(_stamp "$H")"
expect "no stamp: stale" "LIB_SYNC|$PIPE|stale||0.10.0" "$(_line "$(_check "$H")")"
_ensure "$H" >/dev/null
expect "no stamp: synced" "0.10.0" "$(_marker "$H")"
expect "no stamp: stderr names unknown" "lib-sync: $PIPE re-synced unknown -> 0.10.0" "$(cat "$H/stderr")"
if [ -e "$H/.claude/skills/lib/only-old.sh" ]; then
  pass "no stamp: nothing is removed without a previous stamp"
else
  fail "no stamp: nothing is removed without a previous stamp" "only-old.sh was removed"
fi

# 4. Several records (scopes): the newest lastUpdated wins, whatever the order
#    in the file.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0=2026-03-01T00:00:00.000Z" "$PIPE=0.9.0=2026-02-01T00:00:00.000Z"
expect "two scopes: newest lastUpdated, listed first" "0.10.0" "$(_line "$(_check "$H")" | cut -d'|' -f5)"
_install "$H" "$PIPE=0.9.0=2026-02-01T00:00:00.000Z" "$PIPE=0.10.0=2026-03-01T00:00:00.000Z"
expect "two scopes: newest lastUpdated, listed last" "0.10.0" "$(_line "$(_check "$H")" | cut -d'|' -f5)"

# 5. The record is matched on its key, never on a path: another plugin whose
#    key or folder contains this plugin's name is not this plugin.
H=$(_mk_home)
_install "$H" "$PIPE=0.9.0=2026-01-01T00:00:00.000Z" \
  "$PIPE=9.9.9=2026-09-09T00:00:00.000Z=my-$PIPE@mkt" "$PIPE=9.9.8=2026-09-09T00:00:00.000Z=other@mkt"
expect "key match: another key is not chosen" "LIB_SYNC|$PIPE|ok|0.9.0|0.9.0" "$(_line "$(_check "$H")")"

# 6. Stamp root outside the cache (a development checkout synced last): ok,
#    never touched.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
mkdir -p "$TMP/checkout/$PIPE"
jq --arg r "$TMP/checkout/$PIPE" '.root = $r | .version = "0.11.0"' "$(_stamp "$H")" >"$H/stamp.new"
cat "$H/stamp.new" >"$(_stamp "$H")"
before=$(cat "$(_stamp "$H")")
out=$(_ensure "$H")
expect "checkout: ok" "LIB_SYNC|$PIPE|ok|0.11.0|0.10.0" "$(_line "$out")"
expect "checkout: no copy" "0.9.0" "$(_marker "$H")"
expect "checkout: stamp kept" "$before" "$(cat "$(_stamp "$H")")"

# 7. No install record: unknown, untouched.
H=$(_mk_home)
out=$(_ensure "$H")
expect "no record file: unknown" "unknown" "$(_state "$out")"
expect "no record file: no copy" "0.9.0" "$(_marker "$H")"
H=$(_mk_home)
echo '{"version":2,"plugins":{"other@mkt":[{"installPath": "/nowhere/other/1.0.0"}]}}' \
  >"$H/.claude/plugins/installed_plugins.json"
expect "other plugin only: unknown" "unknown" "$(_state "$(_ensure "$H")")"
H=$(_mk_home)
_install "$H" "$PIPE=0.11.0"
expect "recorded folder is gone: unknown" "unknown" "$(_state "$(_ensure "$H")")"
expect "recorded folder is gone: no copy" "0.9.0" "$(_marker "$H")"

# 8. A deliberate downgrade: the newest record names the lower version, so its
#    hook runs and the file only the higher version shipped is removed.
H=$(_mk_home)
echo "echo 0.10.0" >"$(_cache "$H")/0.10.0/lib/only-new.sh"
_install "$H" "$PIPE=0.10.0"
_ensure "$H" >/dev/null
expect "downgrade: starts at 0.10.0" "0.10.0" "$(_stamp_version "$H")"
_install "$H" "$PIPE=0.10.0=2026-02-01T00:00:00.000Z" "$PIPE=0.9.0=2026-03-01T00:00:00.000Z"
out=$(_ensure "$H")
expect "downgrade: synced to the older version" "LIB_SYNC|$PIPE|synced|0.9.0|0.9.0" "$(_line "$out")"
expect "downgrade: files are 0.9.0's" "0.9.0" "$(_marker "$H")"
expect "downgrade: stamp says 0.9.0" "0.9.0" "$(_stamp_version "$H")"
expect "downgrade: stderr line" "lib-sync: $PIPE re-synced 0.10.0 -> 0.9.0" "$(cat "$H/stderr")"
if [ ! -e "$H/.claude/skills/lib/only-new.sh" ] && [ -e "$H/.claude/skills/lib/only-old.sh" ]; then
  pass "downgrade: the shared folder holds 0.9.0's files"
else
  fail "downgrade: the shared folder holds 0.9.0's files" "only-new.sh or only-old.sh is wrong"
fi

# 9. A stamp whose root is the installed folder under another spelling is ok.
H=$(_mk_home)
_install "$H" "$PIPE=0.9.0"
ln -s 0.9.0 "$(_cache "$H")/current"
jq --arg r "$(_cache "$H")/current" '.root = $r | .version = "current"' "$(_stamp "$H")" >"$H/stamp.new"
cat "$H/stamp.new" >"$(_stamp "$H")"
expect "symlinked stamp root: ok" "ok" "$(_state "$(_check "$H")")"

# 10. TICKET_LIB_SYNC_CHECK=off: untouched.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
out=$(TICKET_LIB_SYNC_CHECK=off _ensure "$H")
expect "off: says off" "LIB_SYNC|$PIPE|off||" "$(_line "$out")"
expect "off: no copy" "0.9.0" "$(_marker "$H")"

# 11. A broken hook: fail open, rc 0, nothing changed.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
echo 'echo boom >&2; exit 3 # sync_contract_finish' >"$(_cache "$H")/0.10.0/hooks/lib-sync.sh"
rc=0
out=$(_ensure "$H") || rc=$?
expect "broken hook: rc 0" "0" "$rc"
expect "broken hook: says failed" "LIB_SYNC|$PIPE|failed|0.9.0|0.10.0" "$(_line "$out")"
expect "broken hook: no copy" "0.9.0" "$(_marker "$H")"
expect "broken hook: stamp kept" "0.9.0" "$(_stamp_version "$H")"
expect "broken hook: stderr line" \
  "lib-sync: $PIPE shared scripts are 0.9.0, 0.10.0 is installed, and the re-sync failed; start a new session" "$(cat "$H/stderr")"

# 12. An installed hook from before the sync contract writes no stamp: it is
#     not run (it would run again at every entry point); the state is unknown.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
# shellcheck disable=SC2016
echo 'touch "$HOME/old-hook-ran"; exit 0' >"$(_cache "$H")/0.10.0/hooks/lib-sync.sh"
out=$(_ensure "$H")
expect "hook without the contract: unknown" "unknown" "$(_state "$out")"
if [ ! -e "$H/old-hook-ran" ]; then
  pass "hook without the contract: not run"
else
  fail "hook without the contract: not run" "it ran"
fi

# 13. An unreadable installed_plugins.json: read three times, then unknown,
#     rc 0, nothing changed. (A jq wrapper counts the reads of the record.)
H=$(_mk_home)
echo '{"version":2,"plugins":{"ticket-auto-pipeline@mkt":[{"installPa' >"$H/.claude/plugins/installed_plugins.json"
mkdir -p "$H/bin"
REAL_JQ=$(command -v jq)
cat >"$H/bin/jq" <<EOF
#!/usr/bin/env bash
case "\$*" in *installed_plugins.json*) echo read >>"$H/record-reads" ;; esac
exec "$REAL_JQ" "\$@"
EOF
chmod +x "$H/bin/jq"
rc=0
out=$(PATH="$H/bin:$PATH" _ensure "$H") || rc=$?
expect "torn record: rc 0" "0" "$rc"
expect "torn record: unknown" "unknown" "$(_state "$out")"
expect "torn record: read three times" "3" "$(wc -l <"$H/record-reads" | tr -d ' ')"
expect "torn record: no copy" "0.9.0" "$(_marker "$H")"
# The record is whole again at the third read: the check goes on.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
mkdir -p "$H/bin"
cat >"$H/bin/jq" <<EOF
#!/usr/bin/env bash
case "\$*" in
*installed_plugins.json*)
  echo read >>"$H/record-reads"
  if [ "\$(wc -l <"$H/record-reads")" -lt 3 ]; then exit 2; fi
  ;;
esac
exec "$REAL_JQ" "\$@"
EOF
chmod +x "$H/bin/jq"
out=$(PATH="$H/bin:$PATH" _ensure "$H")
expect "torn record, whole at the third read: synced" "synced" "$(_state "$out")"
echo 'not json at all' >"$H/.claude/plugins/installed_plugins.json"
expect "garbage record: unknown" "unknown" "$(_state "$(_ensure "$H")")"
rc=0
out=$(HOME="$TMP/no-such-home" bash "$LIB_DIR/lib-sync-check.sh" ensure 2>/dev/null) || rc=$?
expect "no HOME dir: rc 0" "0" "$rc"
expect "no HOME dir: unknown" "unknown" "$(_state "$out")"

# 14. The sourced function returns 0 under set -e, sets its results and prints
#     nothing on stdout.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
# shellcheck disable=SC2016
out=$(HOME="$H" bash -c 'set -eo pipefail; source "$1"; lib_sync_ensure; echo "$LIB_SYNC_RESULT/$LIB_SYNC_ATTEMPTED/$LIB_SYNC_FROM/$LIB_SYNC_TO/$LIB_SYNC_NOTE"' _ \
  "$LIB_DIR/lib-sync-check.sh" 2>/dev/null)
expect "sourced under set -e, nothing else on stdout" "synced/1/0.9.0/0.10.0/$PIPE 0.9.0 -> 0.10.0" "$out"
# shellcheck disable=SC2016
out=$(HOME="$H" bash -c 'set -eo pipefail; source "$1"; lib_sync_ensure; lib_sync_state; echo "$LIB_SYNC_RESULT/$LIB_SYNC_ATTEMPTED/$LIB_SYNC_STATE"' _ \
  "$LIB_DIR/lib-sync-check.sh" 2>&1)
expect "sourced, in sync: ok and no output at all" "ok//ok" "$out"

# 15. Usage error.
rc=0
bash "$LIB_DIR/lib-sync-check.sh" nonsense >/dev/null 2>&1 || rc=$?
expect "unknown command: exit 2" "2" "$rc"

echo ""
echo "all four plugins"

# A HOME with every plugin cached at 1.0.0 and 2.0.0 and synced from 1.0.0;
# each 1.0.0 ships one file 2.0.0 does not.
_mk_home4() {
  local h plugin
  h=$(mktemp -d "$TMP/home4.XXXXXX")
  for plugin in ticket-auto-pipeline fleet-controller ticket-planner grill-me; do
    _mk_version "$h" "$plugin" 1.0.0 "$plugin-only-old.sh" >/dev/null
    _mk_version "$h" "$plugin" 2.0.0 >/dev/null
    _session_start "$h" "$plugin" 1.0.0
  done
  echo "$h"
}

# 16. One plugin updated: only its hook runs, only its files change.
H=$(_mk_home4)
_install "$H" ticket-auto-pipeline=1.0.0 fleet-controller=2.0.0 ticket-planner=1.0.0 grill-me=1.0.0
out=$(_ensure "$H")
expect "fleet updated: fleet synced" "LIB_SYNC|fleet-controller|synced|2.0.0|2.0.0" "$(_line "$out" fleet-controller)"
expect "fleet updated: pipeline ok" "LIB_SYNC|$PIPE|ok|1.0.0|1.0.0" "$(_line "$out")"
expect "fleet updated: planner ok" "ok" "$(_state "$out" ticket-planner)"
expect "fleet updated: grill-me ok" "ok" "$(_state "$out" grill-me)"
expect "fleet updated: fleet files are 2.0.0's" "2.0.0" "$(_marker "$H" fleet-controller)"
expect "fleet updated: pipeline files untouched" "1.0.0" "$(_marker "$H")"
if [ ! -e "$H/.claude/skills/lib/fleet-controller-only-old.sh" ] && [ -e "$H/.claude/skills/lib/$PIPE-only-old.sh" ]; then
  pass "fleet updated: only fleet's dropped file is gone"
else
  fail "fleet updated: only fleet's dropped file is gone" "wrong files removed or kept"
fi
expect "fleet updated: one stderr line" "lib-sync: fleet-controller re-synced 1.0.0 -> 2.0.0" "$(cat "$H/stderr")"

# 17. Every plugin updated: every hook runs (the planner's by its own name),
#     every stamp matches the record, every dropped file is gone.
H=$(_mk_home4)
_install "$H" ticket-auto-pipeline=2.0.0 fleet-controller=2.0.0 ticket-planner=2.0.0 grill-me=2.0.0
out=$(_ensure "$H")
bad=""
for plugin in ticket-auto-pipeline fleet-controller ticket-planner grill-me; do
  [ "$(_state "$out" "$plugin")" = "synced" ] || bad="$bad $plugin:state"
  [ "$(_stamp_version "$H" "$plugin")" = "2.0.0" ] || bad="$bad $plugin:stamp"
  [ "$(_marker "$H" "$plugin")" = "2.0.0" ] || bad="$bad $plugin:files"
  [ ! -e "$H/.claude/skills/lib/$plugin-only-old.sh" ] || bad="$bad $plugin:dropped-file"
done
expect "all updated: all four synced, stamped and cleaned" "" "$bad"
expect "all updated: four stderr lines" "4" "$(wc -l <"$H/stderr" | tr -d ' ')"
out=$(_ensure "$H")
expect "all updated: a second run does nothing" "" "$(cat "$H/stderr")"
expect "all updated: a second run says ok four times" "4" "$(grep -c '|ok|2.0.0|2.0.0$' <<<"$out")"

# 18. Plugins named on the command line: only those are checked.
H=$(_mk_home4)
_install "$H" ticket-auto-pipeline=2.0.0 fleet-controller=2.0.0 ticket-planner=2.0.0 grill-me=2.0.0
out=$(HOME="$H" bash "$LIB_DIR/lib-sync-check.sh" ensure grill-me ticket-planner 2>/dev/null)
expect "named plugins: two lines" "LIB_SYNC|grill-me|synced|2.0.0|2.0.0
LIB_SYNC|ticket-planner|synced|2.0.0|2.0.0" "$out"
expect "named plugins: the others are left alone" "1.0.0/1.0.0" "$(_marker "$H")/$(_marker "$H" fleet-controller)"
out=$(HOME="$H" bash "$LIB_DIR/lib-sync-check.sh" check no-such-plugin 2>/dev/null)
expect "a plugin outside the table: unknown" "LIB_SYNC|no-such-plugin|unknown||" "$out"

# 19. A failure and a sync in one run: the result is `synced`, and the note
#     names only what was synced.
H=$(_mk_home4)
_install "$H" ticket-auto-pipeline=2.0.0 fleet-controller=2.0.0 ticket-planner=1.0.0 grill-me=1.0.0
echo 'exit 3 # sync_contract_finish' >"$(_cache "$H" "$PIPE")/2.0.0/hooks/lib-sync.sh"
# shellcheck disable=SC2016
out=$(HOME="$H" bash -c 'source "$1"; lib_sync_ensure; echo "$LIB_SYNC_RESULT/$LIB_SYNC_ATTEMPTED/$LIB_SYNC_FROM/$LIB_SYNC_TO/$LIB_SYNC_NOTE"' _ \
  "$LIB_DIR/lib-sync-check.sh" 2>/dev/null)
expect "one failed, one synced" "synced/1/1.0.0/2.0.0/fleet-controller 1.0.0 -> 2.0.0" "$out"

echo ""
echo "ticket-preamble.sh block"

# 20. Executed with stale libs: syncs, re-execs once, runs the new version.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
out=$(HOME="$H" bash "$H/.claude/skills/lib/ticket-preamble.sh" TICKET_ID=TST-1 A=b 2>"$H/stderr")
expect "executed: the new version ran, once, with its arguments" \
  "body 0.10.0 executed reexec=1 note=re-synced shared scripts 0.9.0 -> 0.10.0 args=TICKET_ID=TST-1 A=b" "$out"
expect "executed: body ran once" "0.10.0" "$(cat "$H/body-runs")"
expect "executed: stderr line" "lib-sync: $PIPE re-synced 0.9.0 -> 0.10.0" "$(cat "$H/stderr")"
expect "executed: .plugin-root updated" "$(_cache "$H")/0.10.0" "$(_recorded "$H")"
expect "executed: stamp updated" "0.10.0" "$(_stamp_version "$H")"
# A second run is in sync: no exec, no note.
out=$(HOME="$H" bash "$H/.claude/skills/lib/ticket-preamble.sh" TICKET_ID=TST-1 2>/dev/null)
expect "executed again: no re-exec" "body 0.10.0 executed reexec= note= args=TICKET_ID=TST-1" "$out"

# 21. A hook that syncs nothing cannot make it loop: one re-exec, then the run.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
echo 'exit 0 # sync_contract_finish' >"$(_cache "$H")/0.10.0/hooks/lib-sync.sh"
rc=0
out=$(HOME="$H" timeout 30 bash "$H/.claude/skills/lib/ticket-preamble.sh" TICKET_ID=TST-1 2>/dev/null) || rc=$?
expect "no loop: rc 0" "0" "$rc"
expect "no loop: ran once on the old scripts" "body 0.9.0 executed reexec=1 note= args=TICKET_ID=TST-1" "$out"
expect "no loop: body ran once" "1" "$(wc -l <"$H/body-runs" | tr -d ' ')"

# 22. Sourced with stale libs: syncs, never execs.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
out=$(HOME="$H" bash -c 'source "$HOME/.claude/skills/lib/ticket-preamble.sh"; echo "after reexec=${_TP_LIB_SYNC_REEXEC:-}"' 2>/dev/null)
expect "sourced: body ran in the caller, no exec" \
  "body 0.9.0 sourced reexec= note=re-synced shared scripts 0.9.0 -> 0.10.0 args=
after reexec=" "$out"
expect "sourced: files synced" "0.10.0" "$(_marker "$H")"
expect "sourced: body ran once" "1" "$(wc -l <"$H/body-runs" | tr -d ' ')"

# 23. In sync, off, and no install: the preamble just runs.
H=$(_mk_home)
_install "$H" "$PIPE=0.9.0"
out=$(HOME="$H" bash "$H/.claude/skills/lib/ticket-preamble.sh" 2>/dev/null)
expect "preamble in sync: plain run" "body 0.9.0 executed reexec= note= args=" "$out"
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
out=$(HOME="$H" TICKET_LIB_SYNC_CHECK=off bash "$H/.claude/skills/lib/ticket-preamble.sh" 2>/dev/null)
expect "preamble off: plain run" "body 0.9.0 executed reexec= note= args=" "$out"
expect "preamble off: no copy" "0.9.0" "$(_marker "$H")"
H=$(_mk_home)
out=$(HOME="$H" bash "$H/.claude/skills/lib/ticket-preamble.sh" 2>/dev/null)
expect "preamble no install: plain run" "body 0.9.0 executed reexec= note= args=" "$out"

# 24. A preamble in a checkout (outside ~/.claude/skills and the cache) never
#     syncs, whatever HOME holds. This is what keeps the rest of the suite inert.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
mkdir -p "$TMP/co/lib"
cp "$LIB_DIR/lib-sync-check.sh" "$LIB_DIR/plugin-root.sh" "$TMP/co/lib/"
_preamble_stub checkout >"$TMP/co/lib/ticket-preamble.sh"
out=$(HOME="$H" bash "$TMP/co/lib/ticket-preamble.sh" 2>/dev/null)
expect "checkout preamble: plain run" "body checkout executed reexec= note= args=" "$out"
expect "checkout preamble: no copy" "0.9.0" "$(_marker "$H")"

# 25. A preamble in the plugin cache does check.
H=$(_mk_home)
_install "$H" "$PIPE=0.10.0"
out=$(HOME="$H" bash "$(_cache "$H")/0.10.0/lib/ticket-preamble.sh" 2>/dev/null)
expect "cache preamble: synced and ran" \
  "body 0.10.0 executed reexec=1 note=re-synced shared scripts 0.9.0 -> 0.10.0 args=" "$out"
expect "cache preamble: files synced" "0.10.0" "$(_marker "$H")"

# 28. Two Linux users (a deployment file). Control, every process that is not
#     the worker the file names, runs no sync hook and reports the plugin as
#     it is. The worker and a host with no deployment file sync as before.
#     The file's path, the caller's user id and the folder the walk starts at
#     are shell variables of plugin-root.sh, set after sourcing as its own
#     test does: no case reads or writes /etc.
ME=$(id -u)
_two_user_home() { # -> a HOME with a stale pipeline and a hook that leaves a mark
  local h
  h=$(_mk_home)
  _install "$h" "$PIPE=0.10.0"
  # shellcheck disable=SC2016
  sed -i '1a touch "$HOME/hook-ran"' "$(_cache "$h")/0.10.0/hooks/lib-sync.sh"
  chmod -R go-w "$h"
  echo "$h"
}
# _two_user_ensure <home> <deployment file> [<function>] — prints the result
# variables, then the report; stderr to <home>/stderr.
_two_user_ensure() {
  # shellcheck disable=SC2016
  HOME="$1" bash -c 'source "$1"; source "$2"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$3"; _PLUGIN_ROOT_TOP="$HOME"
    "$4" ticket-auto-pipeline; echo "$LIB_SYNC_RESULT/$LIB_SYNC_ATTEMPTED/$LIB_SYNC_NOTE"; printf "%s" "$LIB_SYNC_REPORT"' _ \
    "$LIB_DIR/plugin-root.sh" "$LIB_DIR/lib-sync-check.sh" "$2" "${3:-lib_sync_ensure}" 2>"$1/stderr"
}
_hook_ran() { if [ -e "$1/hook-ran" ]; then echo yes; else echo no; fi; }

H=$(_two_user_home)
printf '{"version": 1, "two_user": true, "worker_uid": %s, "control_uid": %s}\n' "$((ME + 1))" "$ME" >"$H/deployment.json"
before=$(cat "$(_stamp "$H")")
out=$(_two_user_ensure "$H" "$H/deployment.json")
expect "two users, control: stale is reported, nothing attempted" "stale//
$PIPE|stale|0.9.0|0.10.0" "$out"
expect "two users, control: the hook did not run" "no" "$(_hook_ran "$H")"
expect "two users, control: no copy" "0.9.0" "$(_marker "$H")"
expect "two users, control: stamp untouched" "$before" "$(cat "$(_stamp "$H")")"
expect "two users, control: one stderr line that names the plugin" \
  "lib-sync: two-user deployment: no sync hook is run as control; shared scripts stay as they are ($PIPE 0.9.0, 0.10.0 is installed); a session start as this user syncs them" \
  "$(cat "$H/stderr")"
out=$(_two_user_ensure "$H" "$H/deployment.json" lib_sync_state)
expect "two users, control: check still says stale" "$PIPE|stale|0.9.0|0.10.0" "$(sed -n 2p <<<"$out")"

# A deployment file that names no worker (empty) gives control's rule.
H=$(_two_user_home)
: >"$H/deployment.json"
out=$(_two_user_ensure "$H" "$H/deployment.json")
expect "two users, a file that names no worker: control's rule" "stale//|no" "$(sed -n 1p <<<"$out")|$(_hook_ran "$H")"

# Control with nothing stale: no line at all.
H=$(_two_user_home)
_install "$H" "$PIPE=0.9.0"
chmod -R go-w "$H"
printf '{"worker_uid": %s}\n' "$((ME + 1))" >"$H/deployment.json"
out=$(_two_user_ensure "$H" "$H/deployment.json")
expect "two users, control, in sync: ok and no stderr" "ok//|" "$(sed -n 1p <<<"$out")|$(cat "$H/stderr")"

# The worker's own process syncs as before.
H=$(_two_user_home)
printf '{"version": 1, "two_user": true, "worker_uid": %s, "control_uid": %s}\n' "$ME" "$((ME + 1))" >"$H/deployment.json"
out=$(_two_user_ensure "$H" "$H/deployment.json")
expect "two users, the worker: synced as before" "synced/1/$PIPE 0.9.0 -> 0.10.0|yes|0.10.0" \
  "$(sed -n 1p <<<"$out")|$(_hook_ran "$H")|$(_marker "$H")"

# No deployment file: nothing changes.
H=$(_two_user_home)
out=$(_two_user_ensure "$H" "$H/no-such-deployment.json")
expect "no deployment file: synced as before" "synced/1/$PIPE 0.9.0 -> 0.10.0|yes|0.10.0" \
  "$(sed -n 1p <<<"$out")|$(_hook_ran "$H")|$(_marker "$H")"
expect "no deployment file: the same stderr line as before" "lib-sync: $PIPE re-synced 0.9.0 -> 0.10.0" "$(cat "$H/stderr")"

# 26. The real preamble writes the note as one META|lib-sync line.
if grep -q '_plog "$LOG_FILE" "META" "lib-sync" "info" "$_TP_LIB_SYNC_NOTE"' "$LIB_DIR/ticket-preamble.sh"; then
  pass "preamble logs META|lib-sync"
else
  fail "preamble logs META|lib-sync" "line not found"
fi

# 27. lib-sync-check.sh holds no copy list: each plugin's hook is the one sync.
copies=$(awk '/^[[:space:]]*#/ { next } /(^|[^_[:alnum:]])(cp|rsync|mv)[[:space:]]/ { n++ } END { print n + 0 }' "$LIB_DIR/lib-sync-check.sh")
if [ "$copies" -ne 0 ]; then
  fail "no copy in lib-sync-check.sh" "found a copy command"
else
  pass "no copy in lib-sync-check.sh"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
