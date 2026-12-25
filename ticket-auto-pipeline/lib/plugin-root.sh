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
#                   Limit: a project-scope install of one of these plugins is
#                   not supported together with ~/.claude/skills. That folder
#                   is one per user, and this step answers with a project's
#                   entry only inside the project: a caller inside it and one
#                   outside (fleetd) then get two folders for one plugin, and
#                   each one's freshness check (lib-sync-check.sh) finds the
#                   other's sync stale and syncs in turn. Install at user
#                   scope only.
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
# so does one that says one user), steps 2 and 3 use a file or a folder under
# one of two rules. Step 1 is not judged. With no deployment file nothing is
# looked at and nothing changes.
#   the worker   the process whose user id is the file's `worker_uid`. It
#                reads a pointer or the record only when the file and its
#                folder belong to its own user or to root, and answers with a
#                folder only when its plugin.json does.
#   control      every other process. A pointer, the record and an answered
#                folder's plugin.json are used only when nobody but this user
#                and root can change them or put something else in their
#                place: the file is a regular file and no link, and every
#                folder from / down to it ($HOME, $HOME/.claude, skills,
#                skills/lib, plugins, the plugin folder, .claude-plugin) is a
#                real folder and no link; each belongs to this user or to
#                root and has no write bit for its group or for others (with
#                an access control list the group bit is the list's mask, so
#                the user's own group is refused too). So control never takes
#                a plugin folder through the worker's home, a link in it or a
#                folder the worker can rename; it then has its own tree
#                (step 1) or nothing.
# A refused file is one stderr line that names it. Who the worker is: the
# deployment file must hold the name "worker_uid" exactly once, with a plain
# whole number as its value, and no NUL byte; anything else gives control's
# rule. /etc/fleet-controller must be searchable by both users (0755): a user
# who cannot see the file there acts as on a host with one user. The three
# shell variables assigned below (the file's path, the caller's user id, the
# folder the walk starts at) are never read from the environment; a test sets
# them after it sources this file.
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
_PLUGIN_ROOT_TOP="/"
_PLUGIN_ROOT_ROLE=""
_PLUGIN_ROOT_ROLE_KEY=""

# rc 0 on a host with a deployment file (two Linux users).
_plugin_root_two_user() {
  [ -e "$_PLUGIN_ROOT_DEPLOYMENT_FILE" ] || [ -L "$_PLUGIN_ROOT_DEPLOYMENT_FILE" ]
}

# Sets _PLUGIN_ROOT_ROLE: `none` with no deployment file, `worker` when the
# file names this user's id as "worker_uid", else `control`. The stricter
# rule, control's, also holds for a file that cannot be read, holds a NUL
# byte, has the name "worker_uid" not exactly once, or gives it a value that
# is not a plain whole number (digits, no leading zero, then `,` or `}`).
_plugin_root_role() {
  local key="${_PLUGIN_ROOT_DEPLOYMENT_FILE}|${_PLUGIN_ROOT_UID}" hit="" me all="" clean="" names=""
  if [ -n "$_PLUGIN_ROOT_ROLE" ] && [ "$key" = "$_PLUGIN_ROOT_ROLE_KEY" ]; then return 0; fi
  _PLUGIN_ROOT_ROLE_KEY="$key"
  if ! _plugin_root_two_user; then
    _PLUGIN_ROOT_ROLE=none
    return 0
  fi
  _PLUGIN_ROOT_ROLE=control
  all=$({ LC_ALL=C wc -c <"$_PLUGIN_ROOT_DEPLOYMENT_FILE"; } 2>/dev/null) || all=""
  clean=$({ LC_ALL=C tr -d '\000' <"$_PLUGIN_ROOT_DEPLOYMENT_FILE" | LC_ALL=C wc -c; } 2>/dev/null) || clean=""
  all="${all//[!0-9]/}"
  clean="${clean//[!0-9]/}"
  if [ -z "$all" ] || [ "$all" != "$clean" ]; then return 0; fi
  names=$({ LC_ALL=C tr '\n\r\t' '   ' <"$_PLUGIN_ROOT_DEPLOYMENT_FILE" |
    LC_ALL=C grep -a -o '"worker_uid"' | LC_ALL=C wc -l; } 2>/dev/null) || names=""
  names="${names//[!0-9]/}"
  if [ "$names" != 1 ]; then return 0; fi
  hit=$({ LC_ALL=C tr '\n\r\t' '   ' <"$_PLUGIN_ROOT_DEPLOYMENT_FILE" |
    LC_ALL=C grep -a -o '"worker_uid" *: *[0-9][0-9]* *[,}]'; } 2>/dev/null) || hit=""
  hit="${hit#*:}"
  hit="${hit//[!0-9]/}"
  case "$hit" in "" | 0?*) return 0 ;; esac
  me="$_PLUGIN_ROOT_UID"
  if [ -z "$me" ]; then me=$(id -u 2>/dev/null) || me=""; fi
  if [ "$hit" = "$me" ]; then _PLUGIN_ROOT_ROLE=worker; fi
  return 0
}

# rc 0 when one `stat -c '%u %f'` answer (owner $1, raw mode $2 in hex) is
# of kind $3 (4 a folder, 8 a regular file), belongs to user $4 or to root,
# and has no write bit for its group or for others.
_plugin_root_mode_ok() {
  case "$2" in "" | *[!0-9a-fA-F]*) return 1 ;; esac
  [ -n "$4" ] || return 1
  [ $((16#$2 >> 12)) -eq "$3" ] || return 1
  [ "$1" = "$4" ] || [ "$1" = "0" ] || return 1
  [ $((16#$2 & 18)) -eq 0 ] || return 1
  return 0
}

# rc 0 when the regular file $1 is one that nobody but this user and root can
# change or replace (the rule for control in the header). Otherwise one
# stderr line that names $1, and rc 1.
_plugin_root_fixed() {
  local f="$1" top="${_PLUGIN_ROOT_TOP%/}" rest part cur out="" o x me n=0 bad=0
  local -a list
  me="$_PLUGIN_ROOT_UID"
  if [ -z "$me" ]; then me=$(id -u 2>/dev/null) || me=""; fi
  case "$f" in /*) ;; *) bad=1 ;; esac
  case "$f" in "$top"/*) ;; *) top="" ;; esac
  cur="$top"
  list=("${top:-/}")
  rest="${f#"$top"}"
  while [ -n "$rest" ] && [ "$bad" = 0 ]; do
    rest="${rest#/}"
    part="${rest%%/*}"
    case "$rest" in */*) rest="/${rest#*/}" ;; *) rest="" ;; esac
    case "$part" in
    "") continue ;;
    . | ..) bad=1 ;;
    esac
    cur="$cur/$part"
    list+=("$cur")
  done
  if [ "$bad" = 0 ]; then
    out=$(LC_ALL=C stat -c '%u %f' -- "${list[@]}" 2>/dev/null) || bad=1
  fi
  if [ "$bad" = 0 ]; then
    while read -r o x; do
      n=$((n + 1))
      if [ "$n" -eq "${#list[@]}" ]; then
        _plugin_root_mode_ok "$o" "$x" 8 "$me" || bad=1
      else
        _plugin_root_mode_ok "$o" "$x" 4 "$me" || bad=1
      fi
    done <<<"$out"
    [ "$n" -eq "${#list[@]}" ] && [ "$n" -ge 2 ] || bad=1
  fi
  [ "$bad" = 0 ] && return 0
  echo "plugin-root: ${f}: it or a folder above it is a link, belongs to another user, or has a write bit for its group or for others (chmod g-w,o-w); not used (two-user deployment)" >&2
  return 1
}

# The worker's rule. rc 0 when the file or folder $1 may be used: there is no
# deployment file, or $1 (a link followed) belongs to the caller's own user
# or to root. Otherwise one stderr line that names $1, and rc 1.
_plugin_root_trusted() {
  local owner me
  _plugin_root_two_user || return 0
  owner=$(LC_ALL=C stat -L -c %u "$1" 2>/dev/null || stat -L -f %u "$1" 2>/dev/null) || owner=""
  me="$_PLUGIN_ROOT_UID"
  if [ -z "$me" ]; then me=$(id -u 2>/dev/null) || me=""; fi
  if [ -n "$owner" ] && [ -n "$me" ]; then
    if [ "$owner" = "$me" ] || [ "$owner" = "0" ]; then return 0; fi
  fi
  echo "plugin-root: ${1} does not belong to this user or to root; not used (two-user deployment)" >&2
  return 1
}

# rc 0 when the pointer or record file $1 may be read (the header's rules).
_plugin_root_use() {
  _plugin_root_role
  case "$_PLUGIN_ROOT_ROLE" in
  none) return 0 ;;
  worker)
    case "$1" in */*) _plugin_root_trusted "${1%/*}" || return 1 ;; esac
    _plugin_root_trusted "$1" || return 1
    return 0
    ;;
  esac
  _plugin_root_fixed "$1"
}

# rc 0 when the plugin folder $1 may be the answer of step 2 or 3.
_plugin_root_answer() {
  _plugin_root_role
  case "$_PLUGIN_ROOT_ROLE" in
  none) return 0 ;;
  worker)
    _plugin_root_trusted "${1%/}/.claude-plugin/plugin.json" || return 1
    return 0
    ;;
  esac
  _plugin_root_fixed "${1%/}/.claude-plugin/plugin.json"
}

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
  _plugin_root_use "$f" || return 1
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
  _plugin_root_use "$f" || return 1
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
  local plugin="${1:-}" marker="${2:-}" self dev recs p v folder cache found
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
  folder=""
  while IFS=$'\037' read -r p v folder; do
    if [ "$p" = "$plugin" ]; then break; fi
    folder=""
  done <<<"$recs"
  [ -n "$folder" ] || return 1
  [ -d "$folder" ] && [ -f "$folder/.claude-plugin/plugin.json" ] || return 1
  _plugin_root_under "$folder" "$HOME/.claude/plugins" || return 1
  _plugin_root_answer "$folder" || return 1
  printf '%s\n' "$folder"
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
  local cmd="${1:-}" p v folder recs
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
    while IFS=$'\037' read -r p v folder; do
      if [ -n "$p" ]; then printf '%s\t%s\t%s\n' "$p" "$v" "$folder"; fi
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
