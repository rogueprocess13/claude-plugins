#!/usr/bin/env bash
# lib-sync.sh — SessionStart hook: copies fleet-controller's lib/*.sh into the
# shared ~/.claude/skills/lib/.
#
# Installed-version guard (same rule as ticket-auto-pipeline's hooks/lib-sync.sh,
# follow-up to GitHub #915): Claude Code keeps older versions in the marketplace
# cache, and a session started from one of them used to overwrite the newer
# installed scripts. When CLAUDE_PLUGIN_ROOT is a marketplace cache copy and is
# none of the installs installed_plugins.json records for this plugin, nothing
# is copied and a systemMessage says why. A root outside the cache (a
# --plugin-dir checkout) or no recorded install syncs as before.
# FLEET_LIB_SYNC_FORCE=1 syncs anyway.
#
# installed_plugins.json is parsed here with sed, never through a library from
# $CLAUDE_PLUGIN_ROOT: the guard must not depend on the version it judges.
#
# Fail-open: exits 0 on every path.

_root="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)}"
_root="${_root%/}"
[ -d "$_root/lib" ] || exit 0

_plugin=fleet-controller
_cache="$HOME/.claude/plugins/cache"

_installed_roots() {
  local f="$HOME/.claude/plugins/installed_plugins.json" p
  [ -f "$f" ] || return 0
  sed -n 's/.*"installPath"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" 2>/dev/null |
    while IFS= read -r p; do
      p="${p%/}"
      case "$p" in */"$_plugin"/*) [ -d "$p" ] && printf '%s\n' "$p" ;; esac
    done
  return 0
}

_real() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"; }

if [ "${FLEET_LIB_SYNC_FORCE:-}" != "1" ]; then
  case "$_root/" in
  "$_cache"/*)
    _inst="" _match=""
    while IFS= read -r _p; do
      _inst="$_p"
      [ "$(_real "$_p")" = "$(_real "$_root")" ] && _match=1
    done < <(_installed_roots)
    if [ -n "$_inst" ] && [ -z "$_match" ]; then
      _msg="fleet-controller: this session runs ${_root##*/} but ${_inst##*/} is installed, so its scripts were not copied into ~/.claude/skills/lib (they would overwrite the newer ones). Start a new session to use ${_inst##*/}."
      if command -v jq >/dev/null 2>&1; then
        jq -cn --arg m "$_msg" '{systemMessage: $m}'
      else
        printf '%s\n' "$_msg" >&2
      fi
      exit 0
    fi
    ;;
  esac
fi

mkdir -p "$HOME/.claude/skills/lib" 2>/dev/null || exit 0
cp "$_root/lib/"*.sh "$HOME/.claude/skills/lib/" 2>/dev/null || true
exit 0
