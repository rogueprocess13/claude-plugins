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
#   $FLEET_PLAYWRIGHT_MCP_CONFIG                (fleetd passed it with --mcp-config)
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
# A fleetd worker exports FLEET_WORKER_SETTING_SOURCES. Without "user" in it
# (the default, `project,local`), a server found only at user scope
# (~/.claude.json user, ~/.claude/settings.json) is not loaded: that is a fail.
# A `done` line carries `— WARN: …` for two config-only reasons the server will
# fail every browser call although it connects (verify_preflight_static_warnings).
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
_VP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_vp_has_server() {
  local file="$1" path="$2"
  [ -f "$file" ] || return 1
  jq -es --arg d "${3:-}" ".[] | ${path} | objects | has(\"playwright\")" "$file" >/dev/null 2>&1 || return 1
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
  # fleetd passed its own definition with --mcp-config (and exported the path):
  # that server is the one this worker session has.
  if [ -n "${FLEET_PLAYWRIGHT_MCP_CONFIG:-}" ] &&
    _vp_has_server "$FLEET_PLAYWRIGHT_MCP_CONFIG" '.mcpServers'; then
    echo "$FLEET_PLAYWRIGHT_MCP_CONFIG (fleetd --mcp-config)"
    return 0
  fi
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
    jq -es '.[] | (.mcpServers // .) | objects | has("playwright")' "$file" >/dev/null 2>&1 || return 1
    echo "$file"
    return 0
  fi
  if jq -es '.[] | .mcpServers | objects | (.mcpServers // .) | has("playwright")' "$file" >/dev/null 2>&1; then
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

# _vp_fix_hint — the one setup recipe, built from the pipeline's pinned
# definition (lib/playwright-setup.sh), so no hint repeats or drifts the pin.
_vp_fix_hint() {
  local add=""
  if [ -f "$_VP_DIR/playwright-setup.sh" ]; then
    add=$(bash "$_VP_DIR/playwright-setup.sh" add-command 2>/dev/null) || add=""
  fi
  [ -n "$add" ] || add="claude mcp add -s user playwright -- npx -y @playwright/mcp@<X.Y.Z> --headless --isolated --browser chromium"
  printf '%s' "$add"
}

# verify_preflight_static_warnings <server_json> — config-only reasons a
# server that connects will still fail every browser call (follow-up to #913).
# Prints one line, or nothing:
#   - no --browser / --executable-path / --config / PLAYWRIGHT_MCP_BROWSER, so
#     @playwright/mcp launches the Chrome channel, and no Chrome is installed
#     at its default path (VERIFY_PREFLIGHT_CHROME_PATHS replaces the list)
#   - not pinned to an exact @playwright/mcp@X.Y.Z (bare or @latest): a new
#     release expects a newer browser build than the one installed
verify_preflight_static_warnings() {
  local s="$1" out="" remote named pkg p found=""
  jq -es '.[] | objects' <<<"$s" >/dev/null 2>&1 || return 0
  remote=$(jq -r 'if (.url // "") != "" or ((.type // "stdio") | test("^(http|sse)$"))
      or ((.args // []) | map(strings) | any(test("^--(cdp-endpoint|extension)(=|$)")))
    then "yes" else "no" end' <<<"$s" 2>/dev/null)
  [ "$remote" = yes ] && return 0
  named=$(jq -r 'if ((.args // []) | map(strings) | any(test("^--(browser|executable-path|config)(=|$)")))
      or ((.env.PLAYWRIGHT_MCP_BROWSER // "") != "") then "yes" else "no" end' <<<"$s" 2>/dev/null)
  if [ "$named" = no ]; then
    local IFS=:
    for p in ${VERIFY_PREFLIGHT_CHROME_PATHS-/opt/google/chrome/chrome:/Applications/Google Chrome.app}; do
      [ -n "$p" ] && [ -e "$p" ] && found="$p" && break
    done
    unset IFS
    [ -n "$found" ] ||
      out="the server has no --browser, so it launches the Chrome channel, and no Chrome is installed at its default path: every browser call fails (add --browser chromium and install it)"
  fi
  pkg=$(jq -r '[(.command // "")] + (.args // []) | map(strings) | map(select(test("@playwright/mcp(@|$)"))) | first // empty' <<<"$s" 2>/dev/null)
  if [ -n "$pkg" ] && ! [[ "$pkg" =~ @playwright/mcp@[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    out="${out:+$out; }$pkg is not pinned: a new release expects a newer browser build than the installed one and verify fails 'Browser is not installed' (pin an exact version)"
  fi
  [ -z "$out" ] || printf '%s\n' "$out"
}

verify_preflight_main() {
  local log_file="${1:-}" dir="${2:-$PWD}" ts src line plugin pname server warns isolated=no
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  # fleetd exports the --setting-sources it started this worker with; without
  # "user" there, a user-scope MCP server is not in the session.
  if [ -n "${FLEET_WORKER_SETTING_SOURCES:-}" ]; then
    case ",${FLEET_WORKER_SETTING_SOURCES}," in *,user,*) ;; *) isolated=yes ;; esac
  fi
  if ! command -v jq >/dev/null 2>&1; then
    line="${ts}|META|preflight|skip|jq not installed — Playwright MCP config not checked"
  elif src=$(verify_preflight_playwright_source "$dir") && [ "$isolated" = yes ] &&
    case "$src" in *"(user)" | */.claude/settings.json) true ;; *) false ;; esac then
    line="${ts}|META|preflight|fail|VERIFY_PREFLIGHT_FAILED — the only MCP server named 'playwright' is at user scope (${src}), which this fleetd worker does not load (--setting-sources ${FLEET_WORKER_SETTING_SOURCES}), so its mcp__playwright__* tools will not exist. Leave FLEET_WORKER_PLAYWRIGHT_MCP on so fleetd passes the pipeline's pinned server, or define 'playwright' in the tickets root .mcp.json"
  elif [ -n "$src" ]; then
    line="${ts}|META|preflight|done|playwright MCP server configured in ${src} (config check only; reachability is tested by the verify agent)"
    server=$(verify_preflight_playwright_server "$dir" 2>/dev/null) || server=""
    warns=$(verify_preflight_static_warnings "$server")
    [ -z "$warns" ] || line="${line} — WARN: ${warns}"
  elif plugin=$(verify_preflight_playwright_plugin "$dir"); then
    # Only a plugin provides it: its tools are mcp__plugin_<name>_playwright__*,
    # which the verify agent's allowlist does not grant (#913).
    pname="${plugin%% *}"
    line="${ts}|META|preflight|fail|VERIFY_PREFLIGHT_FAILED — the only MCP server named 'playwright' comes from plugin ${pname} (${plugin#* }); a plugin server's tools are named mcp__plugin_${pname%%@*}_playwright__*, which the verify agent is not granted, so its mcp__playwright__* tools will not exist. Add a server named 'playwright' at user or project scope, e.g. $(_vp_fix_hint)"
  else
    line="${ts}|META|preflight|fail|VERIFY_PREFLIGHT_FAILED — no MCP server named 'playwright' in .mcp.json, ~/.claude.json, ~/.claude/settings.json or an enabled plugin; the verify agent's mcp__playwright__* tools will not exist. Add one, e.g. $(_vp_fix_hint)"
  fi
  line="${line//$'\n'/ }"
  [ -n "$log_file" ] && echo "$line" >>"$log_file"
  echo "$line"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  verify_preflight_main "$@"
fi
