#!/usr/bin/env bash
# test-plugin-structure.sh — plugin-structure invariants for fleet-controller.
# Usage: bash test-plugin-structure.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO_DIR="$(cd "$PLUGIN_DIR/.." && pwd)"
TAP_PLUGIN_DIR="$REPO_DIR/ticket-auto-pipeline"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# ── Tests ───────────────────────────────────────────────────────────────────────

# List the .sh files a plugin's SessionStart hook would copy: parse the hook
# command's cp glob relative to ${CLAUDE_PLUGIN_ROOT}/lib.
_sessionstart_copied_filenames() {
  local plugin_dir="$1"
  local manifest="${plugin_dir}/.claude-plugin/plugin.json"
  [ -f "$manifest" ] || {
    echo "manifest missing: $manifest" >&2
    return 1
  }
  # Extract every SessionStart command line, then every source pattern it cp's.
  # A command that runs a plugin hook script (${CLAUDE_PLUGIN_ROOT}/hooks/*.sh)
  # is searched through that script's own text.
  local patterns cmds script
  cmds=$(jq -r '.hooks.SessionStart[]?.hooks[]?.command // empty' "$manifest" 2>/dev/null)
  patterns=$({
    printf '%s\n' "$cmds"
    for script in $(grep -o 'hooks/[A-Za-z0-9_.-]*\.sh' <<<"$cmds"); do
      cat "${plugin_dir}/${script}" 2>/dev/null
    done
  } | grep -o '/lib/"\?\*\.sh\|/lib/\*\.sh' | sort -u)
  [ -n "$patterns" ] || {
    echo "no lib/*.sh copy pattern found in SessionStart hooks of $plugin_dir" >&2
    return 1
  }
  # The hook copies every *.sh in lib/ — enumerate the actual files.
  ls "$plugin_dir"/lib/*.sh 2>/dev/null | xargs -n1 basename | sort -u
}

test_sessionstart_hook_exists() {
  local manifest="${PLUGIN_DIR}/.claude-plugin/plugin.json"
  [ -f "$manifest" ] || {
    echo "manifest missing" >&2
    return 1
  }
  jq -e '.hooks.SessionStart | length > 0' "$manifest" >/dev/null 2>&1 || {
    echo "no SessionStart hook registered" >&2
    return 1
  }
  jq -e '.hooks.SessionStart[].hooks[].command | contains(".sh")' "$manifest" >/dev/null 2>&1 || {
    echo "SessionStart hook does not copy .sh files" >&2
    return 1
  }
  return 0
}

test_no_lib_filename_collides_with_ticket_auto_pipeline() {
  # fleet-controller and ticket-auto-pipeline both copy lib/*.sh into the
  # shared ~/.claude/skills/lib/ on SessionStart. Filename collisions mean
  # whichever hook runs last silently clobbers the other plugin's file.
  local fleet_files tap_files collisions
  fleet_files=$(_sessionstart_copied_filenames "$PLUGIN_DIR") || return 1
  tap_files=$(_sessionstart_copied_filenames "$TAP_PLUGIN_DIR") || return 1

  # A file that is byte-identical in both plugins is not a collision: either
  # copy leaves the same content (lib-sync-check.sh ships this way on purpose).
  local name
  collisions=$(comm -12 <(echo "$fleet_files") <(echo "$tap_files") |
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      cmp -s "$PLUGIN_DIR/lib/$name" "$TAP_PLUGIN_DIR/lib/$name" || echo "$name"
    done)
  [ -z "$collisions" ] || {
    echo "colliding lib filenames between fleet-controller and ticket-auto-pipeline SessionStart hooks: $collisions" >&2
    return 1
  }
  return 0
}

test_fleet_config_is_namespaced() {
  # The old generic config.sh must not exist under fleet-controller — the
  # renamed fleet-config.sh is the namespaced replacement.
  [ ! -f "${PLUGIN_DIR}/lib/config.sh" ] || {
    echo "fleet-controller/lib/config.sh still exists — rename incomplete" >&2
    return 1
  }
  [ -f "${PLUGIN_DIR}/lib/fleet-config.sh" ] || {
    echo "fleet-controller/lib/fleet-config.sh missing" >&2
    return 1
  }
  return 0
}

# ── SessionStart lib-sync installed-version guard (#915 follow-up) ───────────────

_SYNC_TMP=$(mktemp -d)
trap 'rm -rf "$_SYNC_TMP"' EXIT

# Fake HOME: cached 0.1.0 and installed 0.2.0, each lib/ holding one
# version-named file and nothing else. Echoes the cache dir.
_sync_home() {
  local h="$1" v c
  c="$h/.claude/plugins/cache/willard-pro-claude-plugins/fleet-controller"
  for v in 0.1.0 0.2.0; do
    mkdir -p "$c/$v/lib" "$c/$v/.claude-plugin"
    : >"$c/$v/lib/only-$v.sh"
    printf '{"name":"fleet-controller","version":"%s"}\n' "$v" >"$c/$v/.claude-plugin/plugin.json"
  done
  printf '{"version":2,"plugins":{"fleet-controller@willard-pro-claude-plugins":[{"scope":"user","installPath":"%s","version":"0.2.0"}]}}\n' \
    "$c/0.2.0" >"$h/.claude/plugins/installed_plugins.json"
  echo "$c"
}

_run_sync() {
  local h="$1" root="$2"
  shift 2
  env "$@" HOME="$h" CLAUDE_PLUGIN_ROOT="$root" bash "$PLUGIN_DIR/hooks/lib-sync.sh" 2>&1
}

test_lib_sync_skips_stale_cached_root() {
  local h="$_SYNC_TMP/stale" c out
  mkdir -p "$h"
  c=$(_sync_home "$h")
  out=$(_run_sync "$h" "$c/0.1.0")
  [ ! -e "$h/.claude/skills/lib/only-0.1.0.sh" ] &&
    grep -q '"systemMessage".*runs 0.1.0 but 0.2.0 is installed' <<<"$out"
}

test_lib_sync_installed_root_copies() {
  local h="$_SYNC_TMP/inst" c out
  mkdir -p "$h"
  c=$(_sync_home "$h")
  out=$(_run_sync "$h" "$c/0.2.0")
  [ -z "$out" ] && [ -f "$h/.claude/skills/lib/only-0.2.0.sh" ]
}

test_lib_sync_checkout_and_force_copy() {
  local h="$_SYNC_TMP/other" c
  mkdir -p "$h"
  c=$(_sync_home "$h")
  # A root outside the marketplace cache (a --plugin-dir checkout) syncs.
  _run_sync "$h" "$PLUGIN_DIR" >/dev/null
  [ -f "$h/.claude/skills/lib/fleet-config.sh" ] || return 1
  _run_sync "$h" "$c/0.1.0" FLEET_LIB_SYNC_FORCE=1 >/dev/null
  [ -f "$h/.claude/skills/lib/only-0.1.0.sh" ]
}

# ── Sync contract: stamp and removal (hooks/sync-contract.sh) ────────────────────

_stamp_files() { jq -r '.files[]' "$1/.claude/skills/lib/.sync-fleet-controller.json" 2>/dev/null | tr '\n' ' '; }

# A fake installed fleet-controller version with the real hook and contract
# file. Echoes its root.
_contract_root() { # <home> <version> <lib file>...
  local h="$1" v="$2" root f
  shift 2
  root="$h/.claude/plugins/cache/willard-pro-claude-plugins/fleet-controller/$v"
  mkdir -p "$root/lib" "$root/hooks" "$root/.claude-plugin"
  cp "$PLUGIN_DIR/hooks/lib-sync.sh" "$PLUGIN_DIR/hooks/sync-contract.sh" "$root/hooks/"
  printf '{"name":"fleet-controller","version":"%s"}\n' "$v" >"$root/.claude-plugin/plugin.json"
  for f in "$@"; do echo "echo $v" >"$root/lib/$f"; done
  echo "$root"
}

test_lib_sync_writes_stamp() {
  local h="$_SYNC_TMP/stamp" root stamp
  mkdir -p "$h"
  root=$(_contract_root "$h" 0.2.0 fleet-a.sh fleet-b.sh)
  HOME="$h" CLAUDE_PLUGIN_ROOT="$root" bash "$root/hooks/lib-sync.sh" >/dev/null 2>&1 || return 1
  stamp="$h/.claude/skills/lib/.sync-fleet-controller.json"
  [ "$(jq -r .plugin "$stamp")" = "fleet-controller" ] &&
    [ "$(jq -r .version "$stamp")" = "0.2.0" ] &&
    [ "$(jq -r .root "$stamp")" = "$root" ] &&
    [ "$(_stamp_files "$h")" = "lib/fleet-a.sh lib/fleet-b.sh " ] &&
    [ -n "$(jq -r .at "$stamp")" ] &&
    [ -z "$(find "$h/.claude/skills/lib" -name '.sync-*.tmp.*')" ]
}

test_lib_sync_removes_only_its_own_dropped_files() {
  local h="$_SYNC_TMP/drop" r1 r2 lib
  mkdir -p "$h"
  lib="$h/.claude/skills/lib"
  mkdir -p "$lib"
  # Already there before any stamp: a leftover and a person's files.
  echo x >"$lib/leftover-before-stamp.sh"
  echo x >"$lib/my-notes.sh"
  echo x >"$lib/fleet-old.sh.bak"
  r1=$(_contract_root "$h" 0.1.0 fleet-a.sh fleet-old.sh)
  HOME="$h" CLAUDE_PLUGIN_ROOT="$r1" bash "$r1/hooks/lib-sync.sh" >/dev/null 2>&1
  # First run, no previous stamp: nothing removed.
  [ -f "$lib/leftover-before-stamp.sh" ] || return 1
  r2=$(_contract_root "$h" 0.2.0 fleet-a.sh)
  HOME="$h" CLAUDE_PLUGIN_ROOT="$r2" bash "$r2/hooks/lib-sync.sh" >/dev/null 2>&1
  [ ! -e "$lib/fleet-old.sh" ] &&
    [ -f "$lib/fleet-a.sh" ] &&
    [ -f "$lib/leftover-before-stamp.sh" ] &&
    [ -f "$lib/my-notes.sh" ] &&
    [ -f "$lib/fleet-old.sh.bak" ] &&
    [ "$(_stamp_files "$h")" = "lib/fleet-a.sh " ]
}

test_lib_sync_keeps_file_in_another_plugins_stamp() {
  local h="$_SYNC_TMP/other-stamp" r1 r2 lib
  mkdir -p "$h"
  lib="$h/.claude/skills/lib"
  r1=$(_contract_root "$h" 0.1.0 fleet-a.sh config.sh)
  HOME="$h" CLAUDE_PLUGIN_ROOT="$r1" bash "$r1/hooks/lib-sync.sh" >/dev/null 2>&1
  printf '{\n  "plugin": "ticket-auto-pipeline",\n  "version": "1.0.0",\n  "root": "/nowhere",\n  "files": [\n    "lib/config.sh"\n  ],\n  "at": ""\n}\n' \
    >"$lib/.sync-ticket-auto-pipeline.json"
  r2=$(_contract_root "$h" 0.2.0 fleet-a.sh)
  HOME="$h" CLAUDE_PLUGIN_ROOT="$r2" bash "$r2/hooks/lib-sync.sh" >/dev/null 2>&1
  [ -f "$lib/config.sh" ] && [ "$(_stamp_files "$h")" = "lib/fleet-a.sh " ]
}

test_lib_sync_ignores_unsafe_stamp_entries() {
  local h="$_SYNC_TMP/unsafe" root lib
  mkdir -p "$h/.claude/skills/lib" "$h/.claude/skills/old-dir" "$h/outside"
  lib="$h/.claude/skills/lib"
  echo x >"$h/outside/file.txt"
  echo x >"$h/.claude/outside.txt"
  echo x >"$h/.claude/skills/old-dir/file.sh"
  printf '{\n  "plugin": "fleet-controller",\n  "version": "0.1.0",\n  "root": "/nowhere",\n  "files": [\n    "../outside.txt",\n    "lib/../../outside.txt",\n    "%s",\n    "old-dir",\n    "lib"\n  ],\n  "at": ""\n}\n' \
    "$h/outside/file.txt" >"$lib/.sync-fleet-controller.json"
  root=$(_contract_root "$h" 0.2.0 fleet-a.sh)
  HOME="$h" CLAUDE_PLUGIN_ROOT="$root" bash "$root/hooks/lib-sync.sh" >/dev/null 2>&1 || return 1
  [ -f "$h/outside/file.txt" ] && [ -f "$h/.claude/outside.txt" ] &&
    [ -f "$h/.claude/skills/old-dir/file.sh" ] && [ -f "$lib/fleet-a.sh" ]
}

test_lib_sync_stale_root_leaves_stamp_alone() {
  local h="$_SYNC_TMP/stale-stamp" old new before
  mkdir -p "$h"
  old=$(_contract_root "$h" 0.1.0 fleet-a.sh)
  new=$(_contract_root "$h" 0.2.0 fleet-a.sh fleet-new.sh)
  printf '{"version":2,"plugins":{"fleet-controller@willard-pro-claude-plugins":[{"scope":"user","installPath":"%s","version":"0.2.0"}]}}\n' \
    "$new" >"$h/.claude/plugins/installed_plugins.json"
  HOME="$h" CLAUDE_PLUGIN_ROOT="$new" bash "$new/hooks/lib-sync.sh" >/dev/null 2>&1
  before=$(cat "$h/.claude/skills/lib/.sync-fleet-controller.json")
  HOME="$h" CLAUDE_PLUGIN_ROOT="$old" bash "$old/hooks/lib-sync.sh" >/dev/null 2>&1 || return 1
  [ "$before" = "$(cat "$h/.claude/skills/lib/.sync-fleet-controller.json")" ] &&
    [ -f "$h/.claude/skills/lib/fleet-new.sh" ]
}

# ── Run all tests ────────────────────────────────────────────────────────────────

_run "sessionstart_hook_exists" test_sessionstart_hook_exists
_run "no_lib_filename_collides_with_tap" test_no_lib_filename_collides_with_ticket_auto_pipeline
_run "fleet_config_is_namespaced" test_fleet_config_is_namespaced
_run "lib_sync_skips_stale_cached_root" test_lib_sync_skips_stale_cached_root
_run "lib_sync_installed_root_copies" test_lib_sync_installed_root_copies
_run "lib_sync_checkout_and_force_copy" test_lib_sync_checkout_and_force_copy
_run "lib_sync_writes_stamp" test_lib_sync_writes_stamp
_run "lib_sync_removes_only_its_own_dropped_files" test_lib_sync_removes_only_its_own_dropped_files
_run "lib_sync_keeps_file_in_another_plugins_stamp" test_lib_sync_keeps_file_in_another_plugins_stamp
_run "lib_sync_ignores_unsafe_stamp_entries" test_lib_sync_ignores_unsafe_stamp_entries
_run "lib_sync_stale_root_leaves_stamp_alone" test_lib_sync_stale_root_leaves_stamp_alone

echo ""
echo "=== Results ==="
echo "PASS: $PASS | FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
