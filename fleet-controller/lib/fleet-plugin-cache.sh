#!/usr/bin/env bash
# fleet-plugin-cache.sh — Version-aware lookup of a file inside an installed
# plugin's marketplace cache (issue #468).
#
# Same contract as ticket-auto-pipeline's lib/plugin-cache.sh and
# ticket-planner's lib/planner-plugin-cache.sh (#454). fleet-controller keeps
# its own copy because it must find ticket-auto-pipeline's files *through*
# this lookup — it cannot source that plugin's helper before finding it.
#
# A plain `find ... | sort | tail -1` is a text sort: 0.9.4 sorts after 0.62.7,
# so a cache holding both resolves to the stale 0.9.4 copy.
#
# Since installed-root-resolution (PR B) fleet_cache_find is a thin wrapper
# over the one resolver, lib/plugin-root.sh (plugin_root; fleet-controller
# ships a byte-identical copy): this checkout's sibling when it is a checkout,
# the recorded development root, else the install installed_plugins.json
# records with the newest `lastUpdated`. The cache scan is gone: a cached
# folder the record does not list is never returned.
#
# It only returns a path whose <relpath> file exists.
#
# Sourceable library — no set -euo pipefail.
#
# CLI (skill-deterministic-extraction 6c), when run rather than sourced:
#   fleet-plugin-cache.sh run [--summary-file] <relpath> [args...]
# The shared locator for the fleet-env-check and fleet-features skills. It
# finds fleet-controller's <relpath> (fleet_cache_find, else
# $CLAUDE_PLUGIN_ROOT/<relpath>), runs it with bash and prints its output
# from a private mktemp file, or OUTPUT_FILE_MISSING when that file is empty.
# With --summary-file the script writes that file itself (`--summary-file F`
# is passed first, its stdout passes through, and a non-zero exit is ignored);
# otherwise its stdout goes to the file and a non-zero exit prints
# "<name> failed (exit N)". Not found prints
# "<name> not found — reinstall the fleet-controller plugin". Exit 0, 2 usage.

# Find <relpath> inside the folder plugin_root names for <plugin>.
# Usage: fleet_cache_find <plugin> <relpath>
#   e.g. fleet_cache_find ticket-auto-pipeline lib/pipeline-postmortem.sh
# Output: absolute file path on stdout, or nothing when the plugin does not
# resolve or the file is not in it.
# Returns: always 0 — callers test the output, and a non-zero status would
# abort a `var=$(...)` under set -e.
fleet_cache_find() {
  if ! declare -f plugin_root_file >/dev/null 2>&1; then
    local _pr="${BASH_SOURCE[0]%/*}/plugin-root.sh"
    [ -f "$_pr" ] || return 0
    # shellcheck source=plugin-root.sh
    source "$_pr"
  fi
  plugin_root_file "${1:-}" "${2:-}" || true
  return 0
}

_fleet_cache_run() {
  local summary=false rel s out rc name
  if [ "${1:-}" = "--summary-file" ]; then
    summary=true
    shift
  fi
  rel="${1:-}"
  [ -n "$rel" ] || {
    echo "usage: fleet-plugin-cache.sh run [--summary-file] <relpath> [args...]" >&2
    return 2
  }
  shift
  name=$(basename "$rel")
  s=$(fleet_cache_find fleet-controller "$rel")
  if [ -z "$s" ] && [ -n "${CLAUDE_PLUGIN_ROOT:-}" ] && [ -f "$CLAUDE_PLUGIN_ROOT/$rel" ]; then
    s="$CLAUDE_PLUGIN_ROOT/$rel"
  fi
  out=$(mktemp) || return 1 # private 0600 file, never a fixed /tmp name
  if [ -z "$s" ]; then
    echo "$name not found — reinstall the fleet-controller plugin"
  elif [ "$summary" = true ]; then
    bash "$s" --summary-file "$out" "$@" || true
  else
    bash "$s" "$@" >"$out" || {
      rc=$?
      echo "$name failed (exit $rc)"
    }
  fi
  if [ -s "$out" ]; then cat "$out"; else echo "OUTPUT_FILE_MISSING"; fi
  rm -f "$out"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
  run)
    shift
    _fleet_cache_run "$@"
    exit $?
    ;;
  *)
    echo "usage: fleet-plugin-cache.sh run [--summary-file] <relpath> [args...]" >&2
    exit 2
    ;;
  esac
fi
