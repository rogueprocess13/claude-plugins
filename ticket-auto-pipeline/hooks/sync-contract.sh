#!/usr/bin/env bash
# sync-contract.sh — the stamp and removal half of a SessionStart sync hook.
#
# Sourced by this plugin's sync hook (hooks/lib-sync.sh, or
# hooks/planner-lib-sync.sh in ticket-planner). The same file ships in
# ticket-auto-pipeline, fleet-controller, ticket-planner and grill-me, byte for
# byte; scripts/tests/test-shared-copies.sh fails when one copy differs. It
# lives in hooks/, which no sync copies, so the copies never meet in
# ~/.claude/skills/lib.
#
# The contract
#   stamp    After its copy a hook writes ~/.claude/skills/lib/.sync-<plugin>.json:
#              {plugin, version, root, files: [...], at}
#            `files` are the paths this version ships, relative to
#            ~/.claude/skills, one per line. Written to a temp file in the same
#            folder, then renamed. Always this layout: the reader below is a
#            line reader, so no jq is needed at session start.
#   removal  A file is removed only when all of these hold:
#              - this plugin's own previous stamp lists it,
#              - this version does not ship it,
#              - no other plugin's current stamp lists it,
#              - the entry is a plain relative path (not absolute, no component
#                that starts with a dot, so no `..`, no quote, backslash or
#                control character),
#              - it is a regular file, not a symlink and not a directory,
#              - its folder resolves inside ~/.claude/skills.
#            No previous stamp: nothing is removed. A stamp that cannot be
#            written, an empty copy list, or another plugin's stamp that cannot
#            be read: nothing is removed.
#   complete The source folder must look whole, or the run writes no stamp and
#            removes nothing, so the previous stamp stays in force and
#            lib-sync-check.sh reads the plugin as stale and tries again:
#              - <root>/.claude-plugin/plugin.json names this plugin (a folder
#                still being extracted, or a wiped cache, has none),
#              - the copy list is not empty.
#   shrunk   A whole folder whose copy list is smaller than half of the
#            previous stamp's list is in doubt: a version may really ship that
#            little. The run writes the new stamp (new version and root) with
#            the union of the previous and the new list, removes nothing, and
#            says so in one stderr line. The stamp then matches the installed
#            version, so nothing retries. A later sync whose list is at least
#            half of that union removes what it dropped, as usual. Until then
#            a person may delete the leftover files by hand.
#
# Use
#   sync_contract_begin <plugin> [<skills dir>]   reads the previous stamp
#   sync_contract_add <relative dir> <source file>...
#   sync_contract_finish <version> <root>         writes the stamp, then removes
#   sync_contract_version <root>                  version of a plugin folder
#
# Sourceable library: no `set -e`, safe under `set -u`. Every function returns
# 0 and never exits, so a hook stays fail-open.

_SC_PLUGIN=""
_SC_SKILLS=""
_SC_PREV=""
_SC_LIST=""

# rc 0 when $1 is a path this contract may list and remove.
_sc_rel_ok() {
  case "${1:-}" in
  "" | /* | .* | */.* | */ | *//* | *\"* | *\\* | *[[:cntrl:]]*) return 1 ;;
  esac
  return 0
}

# Print the `files` entries of a stamp, one per line. rc 1 when the file has no
# `files` list in the layout this contract writes.
_sc_stamp_files() {
  awk '
    /^[[:space:]]*"files"[[:space:]]*:[[:space:]]*\[[[:space:]]*$/ { inlist = 1; seen = 1; next }
    inlist && /^[[:space:]]*\][[:space:]]*,?[[:space:]]*$/ { inlist = 0; next }
    inlist {
      line = $0
      sub(/^[[:space:]]*"/, "", line)
      sub(/",?[[:space:]]*$/, "", line)
      print line
    }
    END { exit(seen ? 0 : 1) }
  ' "$1" 2>/dev/null
}

# A value as JSON string content. A value with a control character becomes "".
_sc_json_str() {
  local s="${1:-}"
  case "$s" in *[[:cntrl:]]*) s="" ;; esac
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

# The version of the plugin folder $1: plugin.json first, else the folder name
# when the folder is in the plugin cache (cache/<marketplace>/<plugin>/<version>).
sync_contract_version() {
  local root="${1:-}" v=""
  root="${root%/}"
  if [ -f "$root/.claude-plugin/plugin.json" ]; then
    v=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
      "$root/.claude-plugin/plugin.json" 2>/dev/null | head -1) || v=""
  fi
  if [ -z "$v" ]; then
    case "$root/" in "${HOME:-/nonexistent}/.claude/plugins/cache"/*) v="${root##*/}" ;; esac
  fi
  printf '%s\n' "$v"
  return 0
}

# rc 0 when the folder $1 holds .claude-plugin/plugin.json naming this plugin.
_sc_root_complete() {
  local root="${1%/}"
  [ -n "$root" ] && [ -f "$root/.claude-plugin/plugin.json" ] || return 1
  grep -q "\"name\"[[:space:]]*:[[:space:]]*\"$_SC_PLUGIN\"" \
    "$root/.claude-plugin/plugin.json" 2>/dev/null || return 1
  return 0
}

sync_contract_begin() {
  _SC_PLUGIN="${1:-}"
  _SC_SKILLS="${2:-${HOME:-}/.claude/skills}"
  _SC_PREV=""
  _SC_LIST=""
  local stamp="$_SC_SKILLS/lib/.sync-$_SC_PLUGIN.json"
  if [ -n "$_SC_PLUGIN" ] && [ -f "$stamp" ] && [ ! -L "$stamp" ]; then
    _SC_PREV=$(_sc_stamp_files "$stamp") || _SC_PREV=""
  fi
  return 0
}

# sync_contract_add <dir relative to the skills dir, "" for the top> <source file>...
# Lists every source that exists as a regular file. Missing sources (an
# unmatched glob) are ignored.
sync_contract_add() {
  local rel="${1:-}" f name
  if [ $# -eq 0 ]; then return 0; fi
  shift
  for f in "$@"; do
    [ -f "$f" ] || continue
    name="${f##*/}"
    if [ -n "$rel" ]; then name="$rel/$name"; fi
    if _sc_rel_ok "$name"; then _SC_LIST="${_SC_LIST}${name}"$'\n'; fi
  done
  return 0
}

sync_contract_finish() {
  local version="${1:-}" root="${2:-}"
  if [ -z "$_SC_PLUGIN" ] || [ -z "$_SC_SKILLS" ]; then return 0; fi
  local stamp="$_SC_SKILLS/lib/.sync-$_SC_PLUGIN.json" tmp list at
  [ -d "$_SC_SKILLS/lib" ] || return 0

  list=$(printf '%s' "$_SC_LIST" | LC_ALL=C sort -u) || return 0
  # Nothing listed means nothing was found to copy: not a version that ships
  # nothing. Keep the previous stamp and remove nothing.
  [ -n "$list" ] || return 0

  # An incomplete source folder (an update being extracted, a wiped cache)
  # must not read as "this version dropped those files".
  if ! _sc_root_complete "$root"; then
    echo "sync-contract: $_SC_PLUGIN: ${root%/} has no .claude-plugin/plugin.json naming it; previous stamp kept, nothing removed" >&2
    return 0
  fi
  # A whole folder whose list shrank by more than half: the stamp is written
  # with both lists, so the version settles and no file is removed on doubt.
  local stamp_list="$list" shrunk="" n_new n_prev prev_ok="" rel
  if [ -n "$_SC_PREV" ]; then
    n_new=$(printf '%s\n' "$list" | awk 'length($0) { n++ } END { print n + 0 }') || n_new=0
    n_prev=$(printf '%s\n' "$_SC_PREV" | awk 'length($0) { n++ } END { print n + 0 }') || n_prev=0
    if [ $((n_new * 2)) -lt "$n_prev" ]; then
      shrunk=1
      while IFS= read -r rel; do
        if _sc_rel_ok "$rel"; then prev_ok="${prev_ok}${rel}"$'\n'; fi
      done <<<"$_SC_PREV"
      stamp_list=$(printf '%s\n%s' "$list" "$prev_ok" | LC_ALL=C sort -u) || return 0
      echo "sync-contract: $_SC_PLUGIN: copy list fell from $n_prev to $n_new files; stamp lists the old and new files, nothing removed" >&2
    fi
  fi

  at=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || at=""
  tmp="$stamp.tmp.$$"
  if ! {
    printf '{\n  "plugin": "%s",\n  "version": "%s",\n  "root": "%s",\n  "files": [\n' \
      "$(_sc_json_str "$_SC_PLUGIN")" "$(_sc_json_str "$version")" "$(_sc_json_str "${root%/}")"
    printf '%s\n' "$stamp_list" | awk 'length($0) { if (n++) printf ",\n"; printf "    \"%s\"", $0 } END { if (n) printf "\n" }'
    printf '  ],\n  "at": "%s"\n}\n' "$at"
  } >"$tmp" 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null
    return 0
  fi
  if ! mv -f -- "$tmp" "$stamp" 2>/dev/null; then
    rm -f -- "$tmp" 2>/dev/null
    return 0
  fi

  # Removal. Only with a previous stamp of this plugin, and never in a run
  # whose list shrank by more than half.
  [ -n "$_SC_PREV" ] || return 0
  [ -z "$shrunk" ] || return 0
  local keep s other target dir skills_real dir_real
  keep=$'\n'"$list"$'\n'
  for s in "$_SC_SKILLS"/lib/.sync-*.json; do
    [ -f "$s" ] || continue
    if [ "$s" = "$stamp" ]; then continue; fi
    # Another plugin's stamp that cannot be read: its files are unknown, so
    # nothing is removed in this run.
    other=$(_sc_stamp_files "$s") || return 0
    keep="${keep}${other}"$'\n'
  done
  skills_real=$(cd "$_SC_SKILLS" 2>/dev/null && pwd -P) || return 0
  [ -n "$skills_real" ] || return 0
  while IFS= read -r rel; do
    _sc_rel_ok "$rel" || continue
    case "$keep" in *$'\n'"$rel"$'\n'*) continue ;; esac
    target="$_SC_SKILLS/$rel"
    if [ -L "$target" ]; then continue; fi
    [ -f "$target" ] || continue
    dir="${target%/*}"
    dir_real=$(cd "$dir" 2>/dev/null && pwd -P) || continue
    case "$dir_real/" in "$skills_real"/*) ;; *) continue ;; esac
    rm -f -- "$target" 2>/dev/null
  done <<<"$_SC_PREV"
  return 0
}
