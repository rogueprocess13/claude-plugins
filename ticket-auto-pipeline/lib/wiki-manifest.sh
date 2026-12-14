#!/usr/bin/env bash
# wiki-manifest.sh — the manifest that marks a folder as this plugin's wiki
# (app-knowledge-in-wiki, design D10 to D12; contract: docs/wiki-manifest.md).
#
# The manifest is WIKI_ROOT/.wiki-manifest.json: one JSON object with exactly
# four keys, one per line, so the plugin's own scripts read it without jq:
#
#   {
#     "format": "ticket-auto-wiki",
#     "schema_version": 1,
#     "generator": "ticket-auto-pipeline",
#     "generator_version": "<plugin version>"
#   }
#
# It holds nothing that differs between two wikis of the same layout (no
# date, project name or path), so the same plugin version writes the same
# bytes for every wiki. `write` never changes a manifest that exists: only a
# change to the wiki layout raises schema_version, and only the code that
# makes that change rewrites the file.
#
# Usage:
#   wiki-manifest.sh write [--wiki-root PATH]
#       Writes the manifest when it is missing. WIKI_ROOT is the default.
#       Output: WIKI_MANIFEST_WRITE=written|exists|failed and, on failure,
#       WIKI_MANIFEST_WRITE_REASON=no-wiki-root|no-version|write-error.
#       Exit: 0 written or exists, 1 failed, 2 usage.
#   wiki-manifest.sh read [--wiki-root PATH]
#       Output (eval-safe, printf %q):
#         WIKI_MANIFEST_STATUS=ok|missing|invalid|newer
#         WIKI_FORMAT=<format, empty when missing or unparsable>
#         WIKI_SCHEMA_VERSION=<integer, empty when missing or unparsable>
#         WIKI_GENERATOR_VERSION=<generator_version, empty likewise>
#       invalid: not the JSON shape above, or a format other than
#       ticket-auto-wiki. newer: a schema_version above
#       WIKI_MANIFEST_KNOWN_SCHEMA. The status never comes from the folder's
#       name or the files it holds. Exit: 0 always (2 on a usage error).
#
# Sourceable (wiki_manifest_write, wiki_manifest_read, wiki_manifest_content)
# and a CLI. Writes nothing to the pipeline log.
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).
set -eo pipefail

_WM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

WIKI_MANIFEST_NAME=".wiki-manifest.json"
WIKI_MANIFEST_FORMAT="ticket-auto-wiki"
WIKI_MANIFEST_GENERATOR="ticket-auto-pipeline"
# The highest layout version this plugin knows (docs/wiki-manifest.md).
WIKI_MANIFEST_KNOWN_SCHEMA=1

# The running plugin's version: this file's own plugin folder when it has
# one, else the folder plugin_root resolves (the synced copy under
# ~/.claude/skills/lib has no plugin.json beside it). Empty when unreadable.
_wm_plugin_version() {
  local root="" v=""
  if [ -f "$_WM_DIR/../.claude-plugin/plugin.json" ]; then
    root="$_WM_DIR/.."
  elif [ -f "$_WM_DIR/plugin-root.sh" ]; then
    # shellcheck source=./plugin-root.sh
    source "$_WM_DIR/plugin-root.sh" >/dev/null 2>&1 || true
    if declare -F plugin_root >/dev/null 2>&1; then
      root=$(plugin_root "$WIKI_MANIFEST_GENERATOR" 2>/dev/null) || root=""
    fi
  fi
  [ -n "$root" ] && [ -f "$root/.claude-plugin/plugin.json" ] || return 0
  v=$(sed -n '/"version"[[:space:]]*:/{
s/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p
q
}' "$root/.claude-plugin/plugin.json" 2>/dev/null) || v=""
  # A version is digits and dots (plus a pre-release tail); anything with a
  # quote or a backslash would break the JSON, so it counts as unreadable.
  case "$v" in *[!A-Za-z0-9.+-]*) v="" ;; esac
  printf '%s' "$v"
  return 0
}

# wiki_manifest_content <generator_version> [<schema_version>]
# The exact bytes of a manifest. The default layout version is the known one.
wiki_manifest_content() {
  local ver="$1" schema="${2:-$WIKI_MANIFEST_KNOWN_SCHEMA}"
  printf '{\n  "format": "%s",\n  "schema_version": %s,\n  "generator": "%s",\n  "generator_version": "%s"\n}\n' \
    "$WIKI_MANIFEST_FORMAT" "$schema" "$WIKI_MANIFEST_GENERATOR" "$ver"
}

# wiki_manifest_write [<wiki-root>]
# Prints WIKI_MANIFEST_WRITE=written|exists|failed (+ _REASON on failure).
# rc 0 written or exists, 1 failed. Never overwrites.
wiki_manifest_write() {
  local wiki_root="${1:-${WIKI_ROOT:-}}" ver f
  if [ -z "$wiki_root" ] || [ ! -d "$wiki_root" ]; then
    echo "WIKI_MANIFEST_WRITE=failed"
    echo "WIKI_MANIFEST_WRITE_REASON=no-wiki-root"
    return 1
  fi
  f="$wiki_root/$WIKI_MANIFEST_NAME"
  if [ -e "$f" ] || [ -L "$f" ]; then
    echo "WIKI_MANIFEST_WRITE=exists"
    return 0
  fi
  ver=$(_wm_plugin_version)
  if [ -z "$ver" ]; then
    echo "WIKI_MANIFEST_WRITE=failed"
    echo "WIKI_MANIFEST_WRITE_REASON=no-version"
    return 1
  fi
  if wiki_manifest_content "$ver" >"$f.tmp.$$" 2>/dev/null && mv "$f.tmp.$$" "$f" 2>/dev/null; then
    echo "WIKI_MANIFEST_WRITE=written"
    return 0
  fi
  rm -f "$f.tmp.$$" 2>/dev/null || true
  echo "WIKI_MANIFEST_WRITE=failed"
  echo "WIKI_MANIFEST_WRITE_REASON=write-error"
  return 1
}

# _wm_emit <status> <format> <schema> <generator_version>
_wm_emit() {
  printf 'WIKI_MANIFEST_STATUS=%q\n' "$1"
  printf 'WIKI_FORMAT=%q\n' "$2"
  printf 'WIKI_SCHEMA_VERSION=%q\n' "$3"
  printf 'WIKI_GENERATOR_VERSION=%q\n' "$4"
}

# wiki_manifest_read [<wiki-root>]
# Prints the four read keys; rc 0 always.
#
# Parsing, without jq: the whole file is one object `{ ... }` whose members,
# split on commas, are each `"key": value`, value a string with no quote or
# backslash in it or a non-negative integer. Exactly the four keys, each
# once. This accepts the one-key-per-line form `write` produces and the same
# object on one line, and nothing looser.
wiki_manifest_read() {
  local wiki_root="${1:-${WIKI_ROOT:-}}" f text body member key val
  local fmt="" schema="" gen="" genver="" seen=","
  f="$wiki_root/$WIKI_MANIFEST_NAME"
  if [ -z "$wiki_root" ] || { [ ! -e "$f" ] && [ ! -L "$f" ]; }; then
    _wm_emit missing "" "" ""
    return 0
  fi
  if [ ! -f "$f" ] || [ ! -r "$f" ]; then
    _wm_emit invalid "" "" ""
    return 0
  fi
  # A manifest is under 1 KB; a large file is not one.
  if [ "$(wc -c <"$f" 2>/dev/null || echo 99999)" -gt 4096 ]; then
    _wm_emit invalid "" "" ""
    return 0
  fi
  text=$(tr '\r\n\t' '   ' <"$f" 2>/dev/null) || text=""
  local re_obj='^[[:space:]]*\{(.*)\}[[:space:]]*$'
  if ! [[ "$text" =~ $re_obj ]]; then
    _wm_emit invalid "" "" ""
    return 0
  fi
  body="${BASH_REMATCH[1]}"
  local re_str='^[[:space:]]*"([a-z_]+)"[[:space:]]*:[[:space:]]*"([^"\\]*)"[[:space:]]*$'
  local re_int='^[[:space:]]*"([a-z_]+)"[[:space:]]*:[[:space:]]*([0-9]+)[[:space:]]*$'
  local bad=0 n=0
  local -a members=()
  IFS=',' read -r -a members <<<"$body,"
  # The trailing comma added above makes a trailing comma in the file show as
  # an empty member before the last one, which is refused below.
  local count=${#members[@]}
  for member in "${members[@]}"; do
    n=$((n + 1))
    if [[ "$member" =~ $re_str ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      case "$key" in
      format) fmt="$val" ;;
      generator) gen="$val" ;;
      generator_version) genver="$val" ;;
      *) bad=1 ;;
      esac
    elif [[ "$member" =~ $re_int ]]; then
      key="${BASH_REMATCH[1]}"
      val="${BASH_REMATCH[2]}"
      case "$key" in
      schema_version) schema="$val" ;;
      *) bad=1 ;;
      esac
    else
      bad=1
      key=""
    fi
    case "$seen" in *",$key,"*) bad=1 ;; esac
    seen="$seen$key,"
  done
  [ "$count" -eq 4 ] || bad=1
  case "$seen" in *",format,"*) ;; *) bad=1 ;; esac
  case "$seen" in *",schema_version,"*) ;; *) bad=1 ;; esac
  case "$seen" in *",generator,"*) ;; *) bad=1 ;; esac
  case "$seen" in *",generator_version,"*) ;; *) bad=1 ;; esac
  # A leading zero or 0 itself is not a layout version.
  case "$schema" in "" | 0*) bad=1 ;; esac
  [ -n "$gen" ] || bad=1
  if [ "$bad" -ne 0 ]; then
    _wm_emit invalid "$fmt" "$schema" "$genver"
    return 0
  fi
  if [ "$fmt" != "$WIKI_MANIFEST_FORMAT" ]; then
    _wm_emit invalid "$fmt" "$schema" "$genver"
    return 0
  fi
  # Compared as text length first, so a huge number cannot overflow $(( )).
  if [ "${#schema}" -gt "${#WIKI_MANIFEST_KNOWN_SCHEMA}" ] || [ "$schema" -gt "$WIKI_MANIFEST_KNOWN_SCHEMA" ]; then
    _wm_emit newer "$fmt" "$schema" "$genver"
    return 0
  fi
  _wm_emit ok "$fmt" "$schema" "$genver"
  return 0
}

_wm_usage() {
  sed -n '21,36p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  return 2
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  _wm_cmd="${1:-}"
  case "$_wm_cmd" in
  read | write) shift ;;
  *)
    _wm_usage || exit 2
    ;;
  esac
  _wm_root="${WIKI_ROOT:-}"
  while [ $# -gt 0 ]; do
    case "$1" in
    --wiki-root)
      [ $# -ge 2 ] || {
        _wm_usage || exit 2
      }
      _wm_root="$2"
      shift 2
      ;;
    *)
      echo "wiki-manifest.sh: unknown argument '$1'" >&2
      _wm_usage || exit 2
      ;;
    esac
  done
  if [ "$_wm_cmd" = read ]; then
    wiki_manifest_read "$_wm_root"
    exit 0
  fi
  wiki_manifest_write "$_wm_root" || exit 1
  exit 0
fi
