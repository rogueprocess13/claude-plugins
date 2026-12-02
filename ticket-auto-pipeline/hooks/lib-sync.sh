#!/usr/bin/env bash
# lib-sync.sh — SessionStart hook: copies this plugin's shared scripts into
# ~/.claude/skills/ (lib/, ticket-flow/, the operator scripts) and records the
# plugin root in ~/.claude/skills/lib/.plugin-root.
#
# Installed-version guard (GitHub #915)
# ─────────────────────────────────────
# The copy used to run unconditionally from whatever CLAUDE_PLUGIN_ROOT the
# session started with. Claude Code keeps older versions in the marketplace
# cache, and a session started from one of them (a long-lived or resumed
# session, an older worker) overwrote the newer installed libs, rewrote
# .plugin-root to the old version and deleted the newer version's .in_use
# marker. The next pipeline step then ran stale scripts (a stale
# manifest-write.sh, a skill path under the old version).
#
# Now, when CLAUDE_PLUGIN_ROOT is a marketplace cache copy and is none of the
# installs installed_plugins.json records for this plugin, the hook
# copies nothing, touches no marker, and prints a systemMessage instead. A root
# outside the cache (a --plugin-dir checkout) or no recorded install (a fresh
# machine, a test HOME) syncs as before. TICKET_LIB_SYNC_FORCE=1 syncs anyway.
#
# Fail-open: exits 0 on every path.

_root="${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)}"
_root="${_root%/}"
[ -d "$_root/lib" ] || exit 0

_skills="$HOME/.claude/skills"
_cache="$HOME/.claude/plugins/cache"
_plugin=ticket-auto-pipeline

# Echo every existing installPath installed_plugins.json records for this
# plugin (one per scope), one per line. Parsed here with sed, the way
# lib/plugin-cache.sh's tap_installed_find does, and deliberately not by
# sourcing that file from $_root: an older root's copy may predate the helper,
# and the guard must not depend on the version it is guarding against.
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

# Resolve symlinks so the comparison is on real directories.
_real() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"; }

if [ "${TICKET_LIB_SYNC_FORCE:-}" != "1" ]; then
  case "$_root/" in
  "$_cache"/*)
    _inst="" _match=""
    while IFS= read -r _p; do
      _inst="$_p"
      [ "$(_real "$_p")" = "$(_real "$_root")" ] && _match=1
    done < <(_installed_roots)
    if [ -n "$_inst" ] && [ -z "$_match" ]; then
      _msg="ticket-auto-pipeline: this session runs ${_root##*/} but ${_inst##*/} is installed, so its scripts were not copied into ~/.claude/skills (they would overwrite the newer ones). Start a new session to use ${_inst##*/}."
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

for _d in lib lib/record-assets ticket-flow ticket-setup ticket-detect-resume ticket-retro \
  ticket-overseer ticket-auto ticket-approve ticket-reject ticket-cancel ticket-create \
  ticket-create/templates; do
  mkdir -p "$_skills/$_d" 2>/dev/null || exit 0
done

# Copy <src glob...> into <dst dir>; missing sources are ignored.
_cp() {
  local dst="${!#}" n=$(($# - 1))
  cp -p "${@:1:n}" "$dst/" 2>/dev/null || true
}

_cp "$_root/lib/"*.sh "$_skills/lib"
_cp "$_root/lib/"*.md "$_skills/lib"
_cp "$_root/lib/record-assets/"*.png "$_skills/lib/record-assets"
_cp "$_root/pipeline-log-format.md" "$_skills"
_cp "$_root/skills/ticket-flow/"*.sh "$_root/skills/ticket-flow/"*.json "$_skills/ticket-flow"
_cp "$_root/skills/ticket-setup/setup.sh" "$_skills/ticket-setup"
_cp "$_root/skills/ticket-detect-resume/detect-resume.sh" "$_skills/ticket-detect-resume"
_cp "$_root/skills/ticket-retro/retro.sh" "$_skills/ticket-retro"
_cp "$_root/skills/ticket-overseer/"*.py "$_skills/ticket-overseer"
_cp "$_root/skills/ticket-auto/dashboard.py" "$_skills/ticket-auto"
_cp "$_root/skills/ticket-approve/approve.sh" "$_skills/ticket-approve"
_cp "$_root/skills/ticket-reject/reject.sh" "$_skills/ticket-reject"
_cp "$_root/skills/ticket-cancel/cancel.sh" "$_skills/ticket-cancel"
_cp "$_root/skills/ticket-create/create.sh" "$_skills/ticket-create"
_cp "$_root/templates/"*.md "$_skills/ticket-create/templates"

# This root is now the one in use: drop the in-use marker of every other
# cached version. Only a plain-file marker (older Claude Code); a directory
# marker holds per-session pid files Claude Code manages, and is left alone.
while IFS= read -r _marker; do
  [ "$(dirname "$_marker")" != "$_root" ] && rm -f "$_marker" 2>/dev/null
done < <(find "$_cache/willard-pro-claude-plugins/$_plugin" -maxdepth 2 -name .in_use -type f 2>/dev/null)

printf '%s\n' "$_root" >"$_skills/lib/.plugin-root" 2>/dev/null || true
exit 0
