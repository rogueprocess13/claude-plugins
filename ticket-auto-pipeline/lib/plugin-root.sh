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
# Two Linux users (two-user-split P7). On a host that has the deployment file
# /etc/fleet-controller/deployment.json (present at all: a bad file counts, and
# so does one that says one user), steps 2 and 3 read a file only when it and
# its folder belong to the caller's own user or to root, and answer with a
# folder only when its plugin.json does. So control never takes a plugin
# folder from a record or a pointer that the worker user wrote, also when its
# HOME names the worker's home, and a worker still reads its own. A refused
# file is one stderr line that names it. With no deployment file nothing is
# looked at and nothing changes. The file's path and the caller's user id are
# the two shell variables assigned below, never read from the environment; a
# test sets them after it sources this file.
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
#   plugin-root.sh requires [plugin...]     one REQUIRES|... line per minimum
#                                           version a plugin's requires.tsv
#                                           names (plugin_requires_report)
#   plugin-root.sh warnings [plugin...]     one text line per minimum that is
#                                           not met; exit 0 always

_PLUGIN_ROOT_SELF_FILE="${BASH_SOURCE[0]:-$0}"
_PLUGIN_ROOT_DEPLOYMENT_FILE="/etc/fleet-controller/deployment.json"
_PLUGIN_ROOT_UID=""

# rc 0 on a host with a deployment file (two Linux users).
_plugin_root_two_user() {
  [ -e "$_PLUGIN_ROOT_DEPLOYMENT_FILE" ] || [ -L "$_PLUGIN_ROOT_DEPLOYMENT_FILE" ]
}

# rc 0 when the file or folder $1 may be used: there is no deployment file, or
# $1 (a link followed) belongs to the caller's own user or to root. Otherwise
# one stderr line that names $1, and rc 1.
_plugin_root_trusted() {
  local owner me
  _plugin_root_two_user || return 0
  owner=$(stat -L -c %u "$1" 2>/dev/null || stat -L -f %u "$1" 2>/dev/null) || owner=""
  me="$_PLUGIN_ROOT_UID"
  if [ -z "$me" ]; then me=$(id -u 2>/dev/null) || me=""; fi
  if [ -n "$owner" ] && [ -n "$me" ]; then
    if [ "$owner" = "$me" ] || [ "$owner" = "0" ]; then return 0; fi
  fi
  echo "plugin-root: ${1} does not belong to this user or to root; not used (two-user deployment)" >&2
  return 1
}

# rc 0 when the plugin folder $1 may be the answer of step 2 or 3.
_plugin_root_answer() { _plugin_root_trusted "${1%/}/.claude-plugin/plugin.json"; }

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
  if _plugin_root_two_user; then
    case "$f" in */*) _plugin_root_trusted "${f%/*}" || return 1 ;; esac
    _plugin_root_trusted "$f" || return 1
  fi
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
  if _plugin_root_two_user; then
    _plugin_root_trusted "${f%/*}" || return 1
    _plugin_root_trusted "$f" || return 1
  fi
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
  local plugin="${1:-}" marker="${2:-}" self dev recs p v path cache found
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
        if found=$(_plugin_root_tree "$dev" "$plugin") && _plugin_root_answer "$found"; then
          printf '%s\n' "$found"
          return 0
        fi
        if _plugin_root_name_is "$dev/$plugin" "$plugin" && _plugin_root_answer "$dev/$plugin"; then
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
      if found=$(_plugin_root_tree "$dev" "$plugin") && _plugin_root_answer "$found"; then
        printf '%s\n' "$found"
        return 0
      fi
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
  _plugin_root_answer "$path" || return 1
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

# ── Minimum versions between plugins (requires.tsv) ─────────────────────────
#
# Each plugin ships <folder>/requires.tsv: one line per other plugin it calls,
# `plugin<TAB>minimum version`. Lines that start with `#` and blank lines are
# ignored; a plugin that calls no other ships a file with no data line. A
# requirement that is not met is a warning, never a failure and never a stop:
# during an update two plugins change seconds apart.

# The `version` of folder $1's plugin.json; prints nothing when unreadable.
_plugin_root_folder_version() {
  local f="${1%/}/.claude-plugin/plugin.json"
  [ -f "$f" ] || return 0
  sed -n '/"version"[[:space:]]*:/{
s/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p
q
}' "$f" 2>/dev/null || true
  return 0
}

# rc 0 when version $1 is $2 or newer. Compared field by field as numbers
# (0.9.4 is older than 0.62.7); a field's text after its leading digits is
# ignored, a field with no digit counts as 0.
_plugin_root_version_ge() {
  local a="$1." b="$2." i x y
  for i in 1 2 3 4; do
    x="${a%%.*}"
    y="${b%%.*}"
    a="${a#*.}"
    b="${b#*.}"
    x="${x%%[!0-9]*}"
    y="${y%%[!0-9]*}"
    x=$((10#${x:-0}))
    y=$((10#${y:-0}))
    if [ "$x" -gt "$y" ]; then return 0; fi
    if [ "$x" -lt "$y" ]; then return 1; fi
  done
  return 0
}

# plugin_requires_report [plugin...]
# One line per requirement of each plugin (default: all four) whose folder
# resolves and holds requires.tsv:
#   REQUIRES|<plugin>|<its version>|<needs>|<minimum>|<found version>|<state>
# state: ok, below (found is older than the minimum), missing (the needed
# plugin resolves to no folder; found is empty), unknown (its version could
# not be read). Always returns 0.
plugin_requires_report() {
  local plugin root own needs minimum other have state
  if [ $# -eq 0 ]; then
    set -- ticket-auto-pipeline fleet-controller ticket-planner grill-me
  fi
  for plugin in "$@"; do
    root=$(plugin_root "$plugin" 2>/dev/null) || continue
    [ -f "$root/requires.tsv" ] || continue
    own=$(_plugin_root_folder_version "$root")
    while IFS=$'\t' read -r needs minimum _ || [ -n "$needs" ]; do
      needs="${needs%$'\r'}"
      minimum="${minimum%$'\r'}"
      case "$needs" in "" | \#* | *[!a-z0-9-]*) continue ;; esac
      case "$minimum" in "" | *[!0-9A-Za-z.+-]*) continue ;; esac
      have=""
      if other=$(plugin_root "$needs" 2>/dev/null); then
        have=$(_plugin_root_folder_version "$other")
        if [ -z "$have" ]; then
          state="unknown"
        elif _plugin_root_version_ge "$have" "$minimum"; then
          state="ok"
        else
          state="below"
        fi
      else
        state="missing"
      fi
      printf 'REQUIRES|%s|%s|%s|%s|%s|%s\n' "$plugin" "$own" "$needs" "$minimum" "$have" "$state"
    done <"$root/requires.tsv"
  done
  return 0
}

# plugin_requires_warnings [plugin...]
# One line of plain text per requirement that is not met (below or missing);
# nothing when every requirement is met. Always returns 0.
plugin_requires_warnings() {
  local plugin own needs minimum have state
  while IFS='|' read -r _ plugin own needs minimum have state; do
    case "$state" in
    below)
      printf '%s %s needs %s %s or newer, but %s %s is installed; update %s\n' \
        "$plugin" "${own:-?}" "$needs" "$minimum" "$needs" "$have" "$needs"
      ;;
    missing)
      printf '%s %s needs %s %s or newer, but %s is not installed; install %s\n' \
        "$plugin" "${own:-?}" "$needs" "$minimum" "$needs" "$needs"
      ;;
    esac
  done < <(plugin_requires_report "$@")
  return 0
}

_plugin_root_main() {
  local cmd="${1:-}" p v path recs
  case "$cmd" in
  "" | -h | --help)
    echo "usage: plugin-root.sh <plugin> | root <plugin> | file <plugin> <relpath> | records | requires [plugin...] | warnings [plugin...]" >&2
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
  requires)
    shift
    plugin_requires_report "$@"
    ;;
  warnings)
    shift
    plugin_requires_warnings "$@"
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
      echo "usage: plugin-root.sh <plugin> | root <plugin> | file <plugin> <relpath> | records | requires [plugin...] | warnings [plugin...]" >&2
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
