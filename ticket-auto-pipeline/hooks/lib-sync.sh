#!/usr/bin/env bash
# lib-sync.sh — SessionStart hook: copies this plugin's shared scripts into
# ~/.claude/skills/ (lib/, ticket-flow/, the operator scripts) and records the
# plugin root in ~/.claude/skills/lib/.plugin-root.
#
# Sync contract (hooks/sync-contract.sh, the same in all four plugins)
# ────────────────────────────────────────────────────────────────────
# After the copy it writes ~/.claude/skills/lib/.sync-ticket-auto-pipeline.json
# (plugin, version, root, the files this version ships, time). A file the
# previous stamp of this plugin listed and this version no longer ships is
# removed, unless another plugin's stamp lists it. Never a directory, never a
# file no stamp of this plugin listed; a first run with no stamp removes
# nothing. lib/lib-sync-check.sh compares the stamp with the install record.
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

# Sync contract (hooks/sync-contract.sh): a stamp of what this version ships,
# and removal of files this plugin's previous stamp listed and this version
# dropped. Without the file the copy below still runs; no stamp, no removal.
_hook_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
if [ -n "$_hook_dir" ] && [ -f "$_hook_dir/sync-contract.sh" ]; then
  # shellcheck source=/dev/null
  source "$_hook_dir/sync-contract.sh" 2>/dev/null || true
fi
if ! declare -f sync_contract_finish >/dev/null 2>&1; then
  sync_contract_begin() { return 0; }
  sync_contract_add() { return 0; }
  sync_contract_finish() { return 0; }
  sync_contract_version() { return 0; }
fi
sync_contract_begin "$_plugin" "$_skills"

# Copy <src glob...> into <dir under ~/.claude/skills, "" for the top> and
# list them for the stamp; missing sources are ignored.
_put() {
  local rel="$1"
  shift
  cp -p "$@" "$_skills/${rel}${rel:+/}" 2>/dev/null || true
  sync_contract_add "$rel" "$@"
}

_put lib "$_root/lib/"*.sh
_put lib "$_root/lib/"*.md
_put lib "$_root/lib/"*.tmpl
_put lib/record-assets "$_root/lib/record-assets/"*.png
_put "" "$_root/pipeline-log-format.md"
_put ticket-flow "$_root/skills/ticket-flow/"*.sh "$_root/skills/ticket-flow/"*.json
_put ticket-setup "$_root/skills/ticket-setup/setup.sh"
_put ticket-detect-resume "$_root/skills/ticket-detect-resume/detect-resume.sh"
_put ticket-retro "$_root/skills/ticket-retro/retro.sh"
_put ticket-overseer "$_root/skills/ticket-overseer/"*.py
_put ticket-auto "$_root/skills/ticket-auto/dashboard.py"
_put ticket-approve "$_root/skills/ticket-approve/approve.sh"
_put ticket-reject "$_root/skills/ticket-reject/reject.sh"
_put ticket-cancel "$_root/skills/ticket-cancel/cancel.sh"
_put ticket-create "$_root/skills/ticket-create/create.sh"
_put ticket-create/templates "$_root/templates/"*.md

sync_contract_finish "$(sync_contract_version "$_root")" "$_root"

# This root is now the one in use: drop the in-use marker of every other
# cached version. Only a plain-file marker (older Claude Code); a directory
# marker holds per-session pid files Claude Code manages, and is left alone.
# The cache is <cache>/<marketplace>/<plugin>/<version>: every marketplace
# folder is searched, since the plugin can be installed from any of them.
for _mkt in "$_cache"/*/; do
  [ -d "$_mkt$_plugin" ] || continue
  while IFS= read -r _marker; do
    [ "$(dirname "$_marker")" != "$_root" ] && rm -f "$_marker" 2>/dev/null
  done < <(find "$_mkt$_plugin" -maxdepth 2 -name .in_use -type f 2>/dev/null)
done

printf '%s\n' "$_root" >"$_skills/lib/.plugin-root" 2>/dev/null || true
exit 0
