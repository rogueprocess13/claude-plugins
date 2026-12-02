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

  collisions=$(comm -12 \
    <(echo "$fleet_files") \
    <(echo "$tap_files"))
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
    mkdir -p "$c/$v/lib"
    : >"$c/$v/lib/only-$v.sh"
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

# ── Run all tests ────────────────────────────────────────────────────────────────

_run "sessionstart_hook_exists" test_sessionstart_hook_exists
_run "no_lib_filename_collides_with_tap" test_no_lib_filename_collides_with_ticket_auto_pipeline
_run "fleet_config_is_namespaced" test_fleet_config_is_namespaced
_run "lib_sync_skips_stale_cached_root" test_lib_sync_skips_stale_cached_root
_run "lib_sync_installed_root_copies" test_lib_sync_installed_root_copies
_run "lib_sync_checkout_and_force_copy" test_lib_sync_checkout_and_force_copy

echo ""
echo "=== Results ==="
echo "PASS: $PASS | FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
