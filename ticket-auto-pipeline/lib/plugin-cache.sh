#!/usr/bin/env bash
# plugin-cache.sh — Version-aware lookup of a file inside an installed
# plugin's marketplace cache (issue #468; same contract as ticket-planner's
# planner-plugin-cache.sh from #454).
#
# Why this exists
# ───────────────
# Resolvers in this plugin used to pick the "newest" cached install with
#
#   find ~/.claude/plugins/cache -name flow.sh -path "*/ticket-flow/*" | sort | tail -1
#
# That is a *text* sort, so 0.9.4 sorts after 0.62.7 and a cache holding both
# resolved to the stale 0.9.4 copy of the script — silently, even though
# installed_plugins.json recorded 0.62.7.
#
# Since installed-root-resolution (PR B) both functions are thin wrappers over
# the one resolver, lib/plugin-root.sh (plugin_root): this file's own tree when
# it is a checkout, the recorded development root, else the install
# installed_plugins.json records with the newest `lastUpdated`. The cache scan
# is gone: a cached folder the record does not list is never returned, and
# neither is an older recorded install when the newest one lacks the file.
#
# Both only return a path whose <relpath> file exists.
#
# SKILL.md / skill-preamble bootstrap blocks cannot source this file before
# they have found the plugin, so they carry an inline lookup of their own.
#
# Sourceable library — no set -euo pipefail. No jq dependency.

# Load plugin_root from the plugin-root.sh beside this file. rc 1 when it is
# not there (an older synced lib): the lookups then find nothing.
_tap_load_plugin_root() {
  if declare -f plugin_root_file >/dev/null 2>&1; then return 0; fi
  local _pr="${BASH_SOURCE[0]%/*}/plugin-root.sh"
  [ -f "$_pr" ] || return 1
  # shellcheck source=plugin-root.sh
  source "$_pr"
}

# Find <relpath> inside the folder plugin_root names for <plugin>.
# Usage: tap_installed_find <plugin> <relpath>
#   e.g. tap_installed_find ticket-auto-pipeline skills/ticket-flow/flow.sh
# Output: absolute file path on stdout, or nothing when the plugin does not
# resolve or the file is not in it.
# Returns: always 0 — callers test the output, and a non-zero status would
# abort a `var=$(...)` under set -e.
tap_installed_find() {
  _tap_load_plugin_root || return 0
  plugin_root_file "${1:-}" "${2:-}" || true
  return 0
}

# The same lookup. Kept as a name of its own because most callers use it; it
# used to add a scan of the plugin cache, which could pick a folder the
# install record does not list.
# Usage: tap_cache_find <plugin> <relpath>
tap_cache_find() {
  tap_installed_find "$@"
  return 0
}
