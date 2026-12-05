#!/usr/bin/env bash
# lib-sync-check.sh — are the shared scripts in ~/.claude/skills the installed
# plugin version's, and if not, sync them.
#
# Why this exists
# ───────────────
# hooks/lib-sync.sh copies this plugin's shared scripts into ~/.claude/skills
# and records its root in ~/.claude/skills/lib/.plugin-root. It is a
# SessionStart hook. A plugin updated and reloaded inside a running session
# fires no SessionStart: the session's skills come from the new version while
# ~/.claude/skills/lib still holds the old version's scripts, and a ticket
# runs on them. ticket-preamble.sh calls lib_sync_ensure first, so the run
# itself closes the gap.
#
# Rules
#   installed root  the newest install installed_plugins.json records for this
#                   plugin (tap_installed_find). None recorded: `unknown`,
#                   nothing is done.
#   recorded root   first line of ~/.claude/skills/lib/.plugin-root. Outside
#                   the plugin cache (a --plugin-dir checkout): `ok`, never
#                   touched. No record with an install present: `stale`.
#   comparison      on resolved real directories. A recorded root with a
#                   higher version than every recorded install is left alone
#                   (`ok`): this never syncs toward an older version.
#   sync            the installed version's own hooks/lib-sync.sh, the one
#                   sync implementation. This file holds no copy list.
#
# Fail-open: every function returns 0 and an error changes nothing.
# TICKET_LIB_SYNC_CHECK=off disables the check. Paths are HOME-relative.
#
# Sourceable library — no set -euo pipefail.
#
# CLI:
#   lib-sync-check.sh check    LIB_SYNC=ok|stale|unknown, RECORDED=, INSTALLED=
#   lib-sync-check.sh ensure   same, after a sync when stale
#                              (LIB_SYNC=ok|synced|failed|unknown|off)

_LSC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
_LSC_PLUGIN=ticket-auto-pipeline

# Resolved real directory, or the text itself when it does not resolve.
_lsc_real() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "${1%/}"; }

# rc 0 when version $1 is higher than version $2. Numeric per dot-separated
# segment; a suffix on a segment (1.2.3-rc1) is ignored.
_lsc_version_gt() {
  local -a a=() b=()
  local i x y
  IFS=. read -r -a a <<<"$1" || true
  IFS=. read -r -a b <<<"$2" || true
  for i in 0 1 2 3; do
    x="${a[i]:-0}" y="${b[i]:-0}"
    x="${x%%[!0-9]*}" y="${y%%[!0-9]*}"
    x=$((10#${x:-0})) y=$((10#${y:-0}))
    if [ "$x" -gt "$y" ]; then return 0; fi
    if [ "$x" -lt "$y" ]; then return 1; fi
  done
  return 1
}

# Sets LIB_SYNC_STATE (ok|stale|unknown), LIB_SYNC_RECORDED, LIB_SYNC_INSTALLED.
# Reads only. Always returns 0.
lib_sync_state() {
  LIB_SYNC_STATE=unknown LIB_SYNC_RECORDED="" LIB_SYNC_INSTALLED=""
  local cache="$HOME/.claude/plugins/cache" hook rec_real inst_real cache_real
  [ -n "${HOME:-}" ] || return 0

  if ! declare -f tap_installed_find >/dev/null 2>&1; then
    [ -f "$_LSC_DIR/plugin-cache.sh" ] || return 0
    # shellcheck source=/dev/null
    source "$_LSC_DIR/plugin-cache.sh" 2>/dev/null || return 0
  fi
  hook=$(tap_installed_find "$_LSC_PLUGIN" hooks/lib-sync.sh 2>/dev/null) || hook=""
  [ -n "$hook" ] || return 0
  LIB_SYNC_INSTALLED="${hook%/hooks/lib-sync.sh}"

  if [ -f "$HOME/.claude/skills/lib/.plugin-root" ]; then
    IFS= read -r LIB_SYNC_RECORDED <"$HOME/.claude/skills/lib/.plugin-root" 2>/dev/null || true
    LIB_SYNC_RECORDED="${LIB_SYNC_RECORDED%/}"
  fi
  if [ -z "$LIB_SYNC_RECORDED" ]; then
    LIB_SYNC_STATE=stale
    return 0
  fi

  rec_real=$(_lsc_real "$LIB_SYNC_RECORDED")
  inst_real=$(_lsc_real "$LIB_SYNC_INSTALLED")
  cache_real=$(_lsc_real "$cache")
  case "$LIB_SYNC_RECORDED/" in
  "$cache"/*) ;;
  *)
    case "$rec_real/" in
    "$cache_real"/*) ;;
    *)
      # A --plugin-dir checkout: the person chose it.
      LIB_SYNC_STATE=ok
      return 0
      ;;
    esac
    ;;
  esac

  if [ "$rec_real" = "$inst_real" ] ||
    _lsc_version_gt "${LIB_SYNC_RECORDED##*/}" "${LIB_SYNC_INSTALLED##*/}"; then
    LIB_SYNC_STATE=ok
  else
    LIB_SYNC_STATE=stale
  fi
  return 0
}

# Sync when stale. Sets LIB_SYNC_RESULT (off|unknown|ok|synced|failed),
# LIB_SYNC_ATTEMPTED (1 when the installed hook was run, whatever came of it:
# files under ~/.claude/skills may have changed), LIB_SYNC_FROM and
# LIB_SYNC_TO (versions). Prints one stderr line after a sync. Always returns 0.
lib_sync_ensure() {
  LIB_SYNC_RESULT=off LIB_SYNC_ATTEMPTED="" LIB_SYNC_FROM="" LIB_SYNC_TO=""
  if [ "${TICKET_LIB_SYNC_CHECK:-}" = "off" ]; then return 0; fi

  lib_sync_state || true
  LIB_SYNC_RESULT="${LIB_SYNC_STATE:-unknown}"
  if [ "$LIB_SYNC_RESULT" != "stale" ]; then return 0; fi

  local hook="$LIB_SYNC_INSTALLED/hooks/lib-sync.sh" now=""
  LIB_SYNC_FROM="${LIB_SYNC_RECORDED##*/}"
  LIB_SYNC_FROM="${LIB_SYNC_FROM:-unknown}"
  LIB_SYNC_TO="${LIB_SYNC_INSTALLED##*/}"
  LIB_SYNC_RESULT=failed
  [ -f "$hook" ] || return 0

  LIB_SYNC_ATTEMPTED=1
  if command -v timeout >/dev/null 2>&1; then
    CLAUDE_PLUGIN_ROOT="$LIB_SYNC_INSTALLED" timeout 60 bash "$hook" >/dev/null 2>&1 || true
  else
    CLAUDE_PLUGIN_ROOT="$LIB_SYNC_INSTALLED" bash "$hook" >/dev/null 2>&1 || true
  fi

  if [ -f "$HOME/.claude/skills/lib/.plugin-root" ]; then
    IFS= read -r now <"$HOME/.claude/skills/lib/.plugin-root" 2>/dev/null || true
  fi
  if [ -n "$now" ] && [ "$(_lsc_real "$now")" = "$(_lsc_real "$LIB_SYNC_INSTALLED")" ]; then
    LIB_SYNC_RESULT=synced
    echo "lib-sync: re-synced shared scripts ${LIB_SYNC_FROM} -> ${LIB_SYNC_TO}" >&2
  else
    echo "lib-sync: shared scripts are ${LIB_SYNC_FROM}, ${LIB_SYNC_TO} is installed, and the re-sync failed; start a new session" >&2
  fi
  return 0
}

# One function, called and left on one line, so bash has read all of it before
# a sync rewrites this file under it.
_lsc_main() {
  case "${1:-}" in
  check)
    lib_sync_state || true
    printf 'LIB_SYNC=%s\nRECORDED=%s\nINSTALLED=%s\n' \
      "$LIB_SYNC_STATE" "$LIB_SYNC_RECORDED" "$LIB_SYNC_INSTALLED"
    ;;
  ensure)
    lib_sync_ensure || true
    printf 'LIB_SYNC=%s\nRECORDED=%s\nINSTALLED=%s\n' \
      "$LIB_SYNC_RESULT" "${LIB_SYNC_RECORDED:-}" "${LIB_SYNC_INSTALLED:-}"
    ;;
  *)
    echo "usage: lib-sync-check.sh check|ensure" >&2
    return 2
    ;;
  esac
  return 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  _lsc_main "$@"
  exit $?
fi
