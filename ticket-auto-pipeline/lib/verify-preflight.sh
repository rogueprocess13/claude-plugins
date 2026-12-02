#!/usr/bin/env bash
# verify-preflight.sh — deterministic pre-spawn check for the VERIFY phase.
#
# The verify agent drives the browser through `mcp__playwright__*` tools. Those
# tool names only exist when an MCP server keyed exactly `playwright` is
# configured (a plugin-provided server gets a different prefix,
# `mcp__plugin_<plugin>_<server>__*`, which the agent's allowlist does not
# grant). MCP tools are not shell commands, so reachability cannot be probed
# from bash — and reachability is a property of the agent's own session anyway.
# What bash *can* answer honestly is "is a `playwright` server configured at
# all?", which is the common real failure (fresh host, project moved, config
# lost). That is what this script checks, and its log line says exactly that.
#
# Linear is not checked here: the verify agent reaches Linear through
# lib/linear-api.sh (LINEAR_API_KEY), which the pipeline preamble already
# validates; it never uses a Linear MCP server.
#
# Config sources searched (first hit wins):
#   <project_dir>/.mcp.json                     (project scope)
#   <git toplevel of project_dir>/.mcp.json     (project scope, from a subdir)
#   $HOME/.claude.json  .projects[<dir>].mcpServers  (local scope)
#   $HOME/.claude.json  .mcpServers                  (user scope)
#   $HOME/.claude/settings.json .mcpServers
#
# An enabled plugin that ships a `playwright` server (plugin .mcp.json, or the
# manifest's mcpServers) does not count: its tools are named
# mcp__plugin_<plugin>_playwright__*, never mcp__playwright__*, so the verify
# agent still has no browser tools. It is detected anyway (#913) so the fail
# line can say so and name the fix, instead of claiming nothing was found.
# Plugin sources: enabledPlugins from ~/.claude/settings.json, then the
# project's .claude/settings.json and .claude/settings.local.json (later wins,
# false disables), each resolved through ~/.claude/plugins/installed_plugins.json.
#
# Usage:
#   bash verify-preflight.sh <LOG_FILE> [project_dir]
#     Appends exactly one META|preflight line to LOG_FILE and prints it.
#     Always exits 0 — the check is advisory: the router proceeds either way,
#     and a real outage still surfaces as a counted verify attempt.
#   source verify-preflight.sh; verify_preflight_playwright_source [project_dir]
#     Prints the config file that declares the server; exits 1 if none does.
#   verify_preflight_playwright_server [project_dir]
#     Prints that server's JSON object instead (lib/readiness-env-check.sh).
#   verify_preflight_playwright_plugin [project_dir]
#     Prints "<plugin@marketplace> <file>" for the first enabled plugin that
#     provides a server keyed `playwright`; exits 1 if none does.

# _vp_has_server <json_file> <jq_path_to_mcpServers>
_vp_has_server() {
  local file="$1" path="$2"
  [ -f "$file" ] || return 1
  jq -e --arg d "${3:-}" "${path} | objects | has(\"playwright\")" "$file" >/dev/null 2>&1 || return 1
  _VP_HIT=("$file" "$path" "${3:-}")
}

# verify_preflight_playwright_server [project_dir] — the configured server's
# own JSON object (command, args, env, type, url), from the same source
# verify_preflight_playwright_source names; exits 1 if none declares it.
verify_preflight_playwright_server() {
  _VP_HIT=()
  verify_preflight_playwright_source "${1:-$PWD}" >/dev/null || return 1
  jq -c --arg d "${_VP_HIT[2]}" "${_VP_HIT[1]} | .playwright" "${_VP_HIT[0]}" 2>/dev/null
}

verify_preflight_playwright_source() {
  local dir="${1:-$PWD}" top="" d
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)
  for d in "$dir" "$top"; do
    [ -n "$d" ] || continue
    if _vp_has_server "$d/.mcp.json" '.mcpServers'; then
      echo "$d/.mcp.json"
      return 0
    fi
  done
  for d in "$dir" "$top"; do
    [ -n "$d" ] || continue
    if _vp_has_server "$HOME/.claude.json" '.projects[$d].mcpServers' "$d"; then
      echo "$HOME/.claude.json (project $d)"
      return 0
    fi
  done
  if _vp_has_server "$HOME/.claude.json" '.mcpServers'; then
    echo "$HOME/.claude.json (user)"
    return 0
  fi
  if _vp_has_server "$HOME/.claude/settings.json" '.mcpServers'; then
    echo "$HOME/.claude/settings.json"
    return 0
  fi
  return 1
}

# _vp_plugin_file_has_server <file> [mcpServers|manifest] — a plugin's .mcp.json
# (servers at the top level or under .mcpServers) or its manifest's
# .mcpServers (an object of servers, or a path / list of paths relative to the
# plugin root). Prints the file that declares `playwright`.
_vp_plugin_file_has_server() {
  local file="$1" kind="${2:-mcp}" root ref
  [ -f "$file" ] || return 1
  if [ "$kind" = mcp ]; then
    jq -e '(.mcpServers // .) | objects | has("playwright")' "$file" >/dev/null 2>&1 || return 1
    echo "$file"
    return 0
  fi
  if jq -e '.mcpServers | objects | (.mcpServers // .) | has("playwright")' "$file" >/dev/null 2>&1; then
    echo "$file"
    return 0
  fi
  root=$(dirname "$(dirname "$file")")
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    case "$ref" in
    /*) ;;
    *) ref="$root/${ref#./}" ;;
    esac
    _vp_plugin_file_has_server "$ref" mcp && return 0
  done < <(jq -r '.mcpServers | if type == "string" then . elif type == "array" then .[] | strings else empty end' "$file" 2>/dev/null)
  return 1
}

verify_preflight_playwright_plugin() {
  local dir="${1:-$PWD}" top="" installed="$HOME/.claude/plugins/installed_plugins.json"
  local -a settings=("$HOME/.claude/settings.json")
  local d key path hit
  [ -f "$installed" ] || return 1
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)
  for d in "$top" "$dir"; do
    [ -n "$d" ] && settings+=("$d/.claude/settings.json")
  done
  for d in "$top" "$dir"; do
    [ -n "$d" ] && settings+=("$d/.claude/settings.local.json")
  done
  local -a present=()
  for d in "${settings[@]}"; do
    [ -f "$d" ] && present+=("$d")
  done
  [ "${#present[@]}" -gt 0 ] || return 1
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    while IFS= read -r path; do
      [ -n "$path" ] && [ -d "$path" ] || continue
      if hit=$(_vp_plugin_file_has_server "$path/.mcp.json" mcp) ||
        hit=$(_vp_plugin_file_has_server "$path/.claude-plugin/plugin.json" manifest); then
        echo "$key $hit"
        return 0
      fi
    done < <(jq -r --arg k "$key" '.plugins[$k] // empty | if type == "array" then .[] else . end | objects | .installPath // empty | strings' "$installed" 2>/dev/null)
  done < <(jq -rs 'map(.enabledPlugins // {} | objects) | add // {} | to_entries[] | select(.value == true) | .key' "${present[@]}" 2>/dev/null)
  return 1
}

verify_preflight_main() {
  local log_file="${1:-}" dir="${2:-$PWD}" ts src line plugin pname
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if ! command -v jq >/dev/null 2>&1; then
    line="${ts}|META|preflight|skip|jq not installed — Playwright MCP config not checked"
  elif src=$(verify_preflight_playwright_source "$dir"); then
    line="${ts}|META|preflight|done|playwright MCP server configured in ${src} (config check only; reachability is tested by the verify agent)"
  elif plugin=$(verify_preflight_playwright_plugin "$dir"); then
    # Only a plugin provides it: its tools are mcp__plugin_<name>_playwright__*,
    # which the verify agent's allowlist does not grant (#913).
    pname="${plugin%% *}"
    line="${ts}|META|preflight|fail|VERIFY_PREFLIGHT_FAILED — the only MCP server named 'playwright' comes from plugin ${pname} (${plugin#* }); a plugin server's tools are named mcp__plugin_${pname%%@*}_playwright__*, which the verify agent is not granted, so its mcp__playwright__* tools will not exist. Add a server named 'playwright' at user or project scope, e.g. claude mcp add -s user playwright -- npx -y @playwright/mcp@latest"
  else
    line="${ts}|META|preflight|fail|VERIFY_PREFLIGHT_FAILED — no MCP server named 'playwright' in .mcp.json, ~/.claude.json, ~/.claude/settings.json or an enabled plugin; the verify agent's mcp__playwright__* tools will not exist"
  fi
  [ -n "$log_file" ] && echo "$line" >>"$log_file"
  echo "$line"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  verify_preflight_main "$@"
fi
