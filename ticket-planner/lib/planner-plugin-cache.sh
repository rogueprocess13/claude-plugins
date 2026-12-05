#!/usr/bin/env bash
# planner-plugin-cache.sh — Version-aware lookup of a file inside an installed
# plugin's marketplace cache (issue #454).
#
# Why this exists
# ───────────────
# Every resolver in this plugin used to pick the "newest" cached install with
#
#   find ~/.claude/plugins/cache -path "*/<plugin>/*/<file>" | sort | tail -1
#
# That is a *text* sort, so 0.9.0 sorts after 0.15.1 and a cache holding
# 0.9.0 0.14.0 0.15.0 0.15.1 resolved to the stale 0.9.0 — silently, for every
# phase of a run, even though installed_plugins.json recorded 0.15.1.
#
# Since installed-root-resolution (PR B) planner_cache_find is a thin wrapper
# over the one resolver, lib/plugin-root.sh (plugin_root; ticket-planner ships
# a byte-identical copy): this checkout (or its sibling plugin) when it is a
# checkout, the recorded development root, else the install
# installed_plugins.json records with the newest `lastUpdated`. The cache scan
# is gone: a cached folder the record does not list is never returned.
#
# It only returns a path whose <relpath> file exists.
#
# Sourceable library — no set -euo pipefail.

# Find <relpath> inside the folder plugin_root names for <plugin>.
# Usage: planner_cache_find <plugin> <relpath>
#   e.g. planner_cache_find ticket-auto-pipeline lib/manifest-write.sh
# Output: absolute file path on stdout, or nothing when the plugin does not
# resolve or the file is not in it.
# Returns: always 0 — callers test the output, and a non-zero status would
# abort a `var=$(...)` under set -e.
planner_cache_find() {
  if ! declare -f plugin_root_file >/dev/null 2>&1; then
    local _pr="${BASH_SOURCE[0]%/*}/plugin-root.sh"
    [ -f "$_pr" ] || return 0
    # shellcheck source=plugin-root.sh
    source "$_pr"
  fi
  plugin_root_file "${1:-}" "${2:-}" || true
  return 0
}

# The sibling checkout's ticket-auto-pipeline/lib, step 3 of
# planner_pipeline_lib_path. A variable so a test can point the lookup at a
# directory that does not exist; kept when already set.
: "${_PLANNER_PIPELINE_LIB_SIBLING_DIR:=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../ticket-auto-pipeline/lib}"

# Find one file of ticket-auto-pipeline's lib/ (planner-ui-foundation-and-
# design-map). Three steps, the same order as _planner_refinement_resolve:
# the folder plugin_root names (planner_cache_find), ~/.claude/skills/lib, the
# sibling checkout.
# Usage: planner_pipeline_lib_path <file>
#   e.g. planner_pipeline_lib_path design-ref.sh
# Output: the file's path on stdout. Returns 1 with no output when no copy
# exists, so write `p=$(planner_pipeline_lib_path x.sh) || p=""` under set -e.
# The caller sources the file itself. planned-ticket-body-check.sh sets the
# global SCRIPT_DIR when sourced: save and restore it around that source.
planner_pipeline_lib_path() {
  local name="${1#/}" found
  [ -n "$name" ] || return 1

  found=$(planner_cache_find ticket-auto-pipeline "lib/${name}")
  if [ -n "$found" ] && [ -f "$found" ]; then
    echo "$found"
    return 0
  fi

  found="${HOME}/.claude/skills/lib/${name}"
  if [ -f "$found" ]; then
    echo "$found"
    return 0
  fi

  found="${_PLANNER_PIPELINE_LIB_SIBLING_DIR}/${name}"
  if [ -f "$found" ]; then
    echo "$found"
    return 0
  fi
  return 1
}
