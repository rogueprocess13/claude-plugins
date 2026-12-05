#!/usr/bin/env bash
# plugin-root.sh — the one answer to "which folder holds plugin <name>?"
# (installed-root-resolution, PR B).
#
# Why this exists
# ───────────────
# Every part used to choose "the current version" its own way: the install
# record, the newest folder in the plugin cache, the root a session recorded,
# or the session's own root. Two lookups in one run could pick two versions.
# Every lookup is now a wrapper over plugin_root.
#
# This file ships byte for byte in ticket-auto-pipeline (edit this one),
# fleet-controller and ticket-planner (scripts/tests/test-shared-copies.sh
# fails when a copy differs). It sources nothing. fleetd has the same rules in
# Python (fleet-controller/fleetd/plugin_root.py), held equal by
# fleetd/tests/test_plugin_root_parity.py.
#
# Order
#   1. own tree     this file is NOT under ~/.claude/plugins/cache, and its own
#                   plugin folder, or a folder named <plugin> beside that one,
#                   holds .claude-plugin/plugin.json with "name": "<plugin>".
#                   A checkout, CI and a test run their own code, also on a
#                   host that has the plugin installed. Never looked for from
#                   the cache, where the layout is <plugin>/<version>/.
#   2. dev root     the root a session recorded in
#                   ~/.claude/skills/lib/.plugin-root, when it is outside the
#                   plugin cache (a --plugin-dir checkout): that folder, or
#                   the folder named <plugin> beside it, with the same
#                   plugin.json check. For ticket-planner the planner's own
#                   pointer ~/.claude/skills/lib/.ticket-planner-dev-root is
#                   read first.
#   3. the record   ~/.claude/plugins/installed_plugins.json: the entry with
#                   the newest `lastUpdated` under a key `<plugin>@<marketplace>`
#                   (matched on the key, never on a path). Its folder must
#                   exist, hold .claude-plugin/plugin.json and be under
#                   ~/.claude/plugins. An entry with a `projectPath` counts only
#                   when the current directory is inside that project. A file
#                   that does not parse is read again (3 reads, about 300 ms),
#                   then counts as no record. A top-level `version` other than
#                   2 is one stderr line and no root.
#   4. nothing      return 1, print nothing. Never a cache folder the record
#                   does not list, and never an older entry when the newest
#                   one's folder is gone.
#
# Test seams, both ignored in a fleet worker (FLEET_WORKER_PID or
# FLEET_GENERATION set):
#   PLUGIN_ROOT_SELF   this file's own plugin folder (step 1)
#   PLUGIN_ROOT_FILE   the .plugin-root file to read (step 2)
#
# Sourceable library — no set -euo pipefail; safe under a caller's set -e and
# usable when sourced by zsh. Needs jq for step 3 only.
#
# CLI (exit 0 found, 1 not found, 2 usage):
#   plugin-root.sh <plugin>                 the folder
#   plugin-root.sh root <plugin>            the same
#   plugin-root.sh file <plugin> <relpath>  a file inside it, when it exists
#   plugin-root.sh records                  <plugin><TAB><version><TAB><folder>
#                                           for every plugin with a record

_PLUGIN_ROOT_SELF_FILE="${BASH_SOURCE[0]:-$0}"

# rc 0 inside a fleet worker: override variables are not read there.
_plugin_root_worker() {
  if [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; then return 0; fi
  return 1
}

# Resolved real directory, or the text itself when it does not resolve.
_plugin_root_real() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "${1%/}"; }

# rc 0 when folder $1 is $2 or inside it, by its text or resolved.
_plugin_root_under() {
  local dir="${1%/}" parent="${2%/}"
  [ -n "$dir" ] && [ -n "$parent" ] || return 1
  case "$dir/" in "$parent"/*) return 0 ;; esac
  case "$(_plugin_root_real "$dir")/" in "$(_plugin_root_real "$parent")"/*) return 0 ;; esac
  return 1
}

# rc 0 when folder $1 holds .claude-plugin/plugin.json naming plugin $2.
_plugin_root_name_is() {
  local f="${1%/}/.claude-plugin/plugin.json" name
  [ -f "$f" ] || return 1
  name=$(sed -n '/"name"[[:space:]]*:/{
s/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p
q
}' "$f" 2>/dev/null) || name=""
  [ -n "$name" ] && [ "$name" = "$2" ]
}

# Folder $1, or the folder named <plugin> beside it, when its plugin.json
# names plugin $2. Prints the folder; rc 1 when neither does.
_plugin_root_tree() {
  local dir="${1%/}" plugin="$2" parent
  [ -n "$dir" ] || return 1
  if _plugin_root_name_is "$dir" "$plugin"; then
    printf '%s\n' "$dir"
    return 0
  fi
  case "$dir" in */*) parent="${dir%/*}" ;; *) return 1 ;; esac
  if _plugin_root_name_is "$parent/$plugin" "$plugin"; then
    printf '%s\n' "$parent/$plugin"
    return 0
  fi
  return 1
}

# This file's own plugin folder (the parent of its directory).
_plugin_root_self() {
  if [ -n "${PLUGIN_ROOT_SELF:-}" ] && ! _plugin_root_worker; then
    printf '%s\n' "${PLUGIN_ROOT_SELF%/}"
    return 0
  fi
  local d="$_PLUGIN_ROOT_SELF_FILE"
  case "$d" in */*) d="${d%/*}" ;; *) d="." ;; esac
  (cd "$d/.." 2>/dev/null && pwd) || return 1
  return 0
}

# First line of the file $1 when it is a plain file (not a symlink) holding an
# absolute path. Prints it without a trailing slash.
_plugin_root_marker() {
  local f="$1" line=""
  [ -n "$f" ] && [ -f "$f" ] && [ ! -L "$f" ] || return 1
  IFS= read -r line <"$f" 2>/dev/null || true
  line="${line%$'\r'}"
  case "$line" in /*) printf '%s\n' "${line%/}" ;; *) return 1 ;; esac
  return 0
}

# plugin_root_records — one line per plugin with an install record, fields
# separated by the unit separator: plugin, version, installPath (the entry
# with the newest `lastUpdated`; trailing slashes removed; the folder is not
# checked). rc 1 when there is no readable record: no HOME, no file, no jq,
# not parseable after three reads, or a `version` other than 2 (one stderr
# line). Prints nothing then.
plugin_root_records() {
  local f="${HOME:-}/.claude/plugins/installed_plugins.json" try out="" cwd cwdp
  [ -n "${HOME:-}" ] && [ -f "$f" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  cwd="${PWD:-}"
  cwdp=$(pwd -P 2>/dev/null) || cwdp="$cwd"
  for try in 1 2 3; do
    if out=$(jq -r --arg cwd "$cwd" --arg cwdp "$cwdp" '
        def inproject($pp):
          ($pp | sub("/+$"; "")) as $p
          | (($cwd + "/") | startswith($p + "/")) or (($cwdp + "/") | startswith($p + "/"));
        def usable:
          type == "object" and (.installPath | type) == "string" and .installPath != ""
          and ((.projectPath // "") as $pp
               | ($pp | type) == "string" and ($pp == "" or inproject($pp)));
        if has("version") and (.version | tostring) != "2" then
          "!format\u001f" + (.version | tostring)
        else
          (.plugins // {}) | to_entries
          | map(select((.key | contains("@")) and (.value | type) == "array")
                | {p: (.key | split("@")[0]), e: (.value | map(select(usable)))})
          | group_by(.p)[]
          | {p: .[0].p, e: (map(.e) | add | sort_by(.lastUpdated // "" | tostring) | last)}
          | select(.e != null)
          | (.e.installPath | sub("/+$"; "")) as $path
          | (.e.version // "" | tostring) as $v
          | [.p, (if $v == "" then ($path | split("/") | last) else $v end), $path]
          | join("\u001f")
        end
      ' "$f" 2>/dev/null); then
      case "$out" in
      '!format'*)
        echo "plugin-root: ${f} has version ${out#*$'\037'}, expected 2; no plugin folder resolved from it" >&2
        return 1
        ;;
      esac
      if [ -n "$out" ]; then printf '%s\n' "$out"; fi
      return 0
    fi
    if [ "$try" != 3 ]; then sleep 0.15 2>/dev/null || true; fi
  done
  return 1
}

# plugin_root <plugin> [<.plugin-root file>]
# Prints the folder of <plugin> and returns 0, or prints nothing and returns 1.
# The optional second argument is the recorded-root file to read in step 2
# (default ~/.claude/skills/lib/.plugin-root).
plugin_root() {
  local plugin="${1:-}" marker="${2:-}" self dev recs p v path cache
  case "$plugin" in "" | *[!a-z0-9-]*) return 1 ;; esac
  cache="${HOME:-}/.claude/plugins/cache"

  # 1. own tree
  self=$(_plugin_root_self) || self=""
  if [ -n "$self" ]; then
    if [ -z "${HOME:-}" ] || ! _plugin_root_under "$self" "$cache"; then
      if _plugin_root_tree "$self" "$plugin"; then return 0; fi
    fi
  fi

  # 2. persisted development root
  if [ -n "${HOME:-}" ]; then
    if [ "$plugin" = "ticket-planner" ]; then
      dev=$(_plugin_root_marker "$HOME/.claude/skills/lib/.ticket-planner-dev-root") || dev=""
      if [ -n "$dev" ] && [ -d "$dev" ] && ! _plugin_root_under "$dev" "$cache"; then
        if _plugin_root_tree "$dev" "$plugin"; then return 0; fi
        if _plugin_root_name_is "$dev/$plugin" "$plugin"; then
          printf '%s\n' "$dev/$plugin"
          return 0
        fi
      fi
    fi
    if [ -n "${PLUGIN_ROOT_FILE:-}" ] && ! _plugin_root_worker; then
      marker="$PLUGIN_ROOT_FILE"
    elif [ -z "$marker" ]; then
      marker="$HOME/.claude/skills/lib/.plugin-root"
    fi
    dev=$(_plugin_root_marker "$marker") || dev=""
    if [ -n "$dev" ] && [ -d "$dev" ] && ! _plugin_root_under "$dev" "$cache"; then
      if _plugin_root_tree "$dev" "$plugin"; then return 0; fi
    fi
  fi

  # 3. the install record
  recs=$(plugin_root_records) || return 1
  path=""
  while IFS=$'\037' read -r p v path; do
    if [ "$p" = "$plugin" ]; then break; fi
    path=""
  done <<<"$recs"
  [ -n "$path" ] || return 1
  [ -d "$path" ] && [ -f "$path/.claude-plugin/plugin.json" ] || return 1
  _plugin_root_under "$path" "$HOME/.claude/plugins" || return 1
  printf '%s\n' "$path"
  return 0
}

# plugin_root_file <plugin> <relpath> [<.plugin-root file>]
# Prints <folder>/<relpath> when that file exists; rc 1 and nothing otherwise.
plugin_root_file() {
  local rel="${2:-}" root
  rel="${rel#/}"
  [ -n "$rel" ] || return 1
  root=$(plugin_root "${1:-}" "${3:-}") || return 1
  [ -f "$root/$rel" ] || return 1
  printf '%s\n' "$root/$rel"
  return 0
}

_plugin_root_main() {
  local cmd="${1:-}" p v path recs
  case "$cmd" in
  "" | -h | --help)
    echo "usage: plugin-root.sh <plugin> | root <plugin> | file <plugin> <relpath> | records" >&2
    return 2
    ;;
  root)
    [ $# -eq 2 ] || {
      echo "usage: plugin-root.sh root <plugin>" >&2
      return 2
    }
    plugin_root "$2"
    ;;
  file)
    [ $# -eq 3 ] || {
      echo "usage: plugin-root.sh file <plugin> <relpath>" >&2
      return 2
    }
    plugin_root_file "$2" "$3"
    ;;
  records)
    recs=$(plugin_root_records) || return 1
    while IFS=$'\037' read -r p v path; do
      if [ -n "$p" ]; then printf '%s\t%s\t%s\n' "$p" "$v" "$path"; fi
    done <<<"$recs"
    return 0
    ;;
  *)
    [ $# -eq 1 ] || {
      echo "usage: plugin-root.sh <plugin> | root <plugin> | file <plugin> <relpath> | records" >&2
      return 2
    }
    case "$cmd" in *[!a-z0-9-]*)
      echo "plugin-root.sh: not a plugin name: $cmd" >&2
      return 2
      ;;
    esac
    plugin_root "$cmd"
    ;;
  esac
}

if [ "${BASH_SOURCE[0]:-}" = "${0}" ]; then
  _plugin_root_main "$@"
  exit $?
fi
