#!/usr/bin/env bash
# lib-sync-check.sh — are the shared scripts in ~/.claude/skills the installed
# version's, for every plugin of this marketplace, and if not, sync them.
#
# Why this exists
# ───────────────
# Each plugin's SessionStart sync hook copies its scripts into ~/.claude/skills
# and writes a stamp, ~/.claude/skills/lib/.sync-<plugin>.json (plugin, version,
# root, files, time). A plugin updated and reloaded inside a running session
# fires no SessionStart, so the shared folder still holds the old version's
# scripts. Entry points call lib_sync_ensure first, so the run itself closes
# the gap.
#
# This file ships byte for byte in ticket-auto-pipeline, fleet-controller and
# ticket-planner (scripts/tests/test-shared-copies.sh fails when a copy
# differs), so whichever plugin synced last leaves the same file in
# ~/.claude/skills/lib. Limit: that holds for plugins of one release. Nothing
# compares the copies of two installed plugins, so with plugins of different
# releases the folder holds the copy of whichever hook ran last. It sources
# one file, the plugin-root.sh beside it (the one reader of the install
# record; the same three plugins ship it).
#
# Rules, per plugin
#   install record  ~/.claude/plugins/installed_plugins.json, the entry with the
#                   newest `lastUpdated` under a key `<plugin>@<marketplace>`
#                   (matched on the key, never on a path). The newest record is
#                   the truth, a higher or a lower version: a deliberate
#                   downgrade is followed. No record, a recorded folder that is
#                   gone, or a hook that writes no stamp: `unknown`, nothing is
#                   done.
#   torn record     a file that does not parse is read again, 3 reads over
#                   about 300 ms. Still unreadable (or no jq): `unknown`.
#   stamp           root outside the plugin cache (a development checkout
#                   synced last): `ok`, never touched. Version equal to the
#                   record's, or the same folder: `ok`. Anything else, also no
#                   stamp: `stale`.
#   sync            the installed version's own hook (table below), run with
#                   CLAUDE_PLUGIN_ROOT set to the recorded folder. This file
#                   holds no copy list. The stamp is then read again.
#   two users       on a host with the deployment file of a two-user image,
#                   control (every process that is not the worker the file
#                   names; the role is plugin-root.sh's own reading) runs no
#                   sync hook: a stale plugin is reported as `stale`, with one
#                   stderr line for the run. The synced folder is then brought
#                   up to date by the image or by a session start as that
#                   user. The worker's own process syncs as on any host, and
#                   with no deployment file nothing changes.
#
# Fail-open: every function returns 0, prints nothing on stdout, and an error
# changes nothing. TICKET_LIB_SYNC_CHECK=off disables the check.
#
# Sourceable library — no set -euo pipefail.
#
# CLI (one line per plugin on stdout, exit 0; exit 2 on a usage error):
#   lib-sync-check.sh check  [plugin...]   LIB_SYNC|<plugin>|ok|stale|unknown|<stamp version>|<installed version>
#   lib-sync-check.sh ensure [plugin...]   same after a sync when stale; the
#                                          state is ok|synced|failed|unknown|off,
#                                          or stale where no hook may run
#   lib-sync-check.sh entry <caller file> [plugin...]
#                                          `ensure` when <caller file> is an
#                                          installed copy, else no output
#
# Entry points (bash) source this file and call lib_sync_entry; see below.

_LSC_SELF_FILE="${BASH_SOURCE[0]:-$0}"
_LSC_PLUGINS="ticket-auto-pipeline fleet-controller ticket-planner grill-me"

# The sync hook of each plugin, relative to its folder.
_lsc_hook_rel() {
  case "${1:-}" in
  ticket-auto-pipeline) echo hooks/lib-sync.sh ;;
  fleet-controller) echo hooks/lib-sync.sh ;;
  ticket-planner) echo hooks/planner-lib-sync.sh ;;
  grill-me) echo hooks/lib-sync.sh ;;
  *) return 1 ;;
  esac
  return 0
}

# Resolved real directory, or the text itself when it does not resolve.
_lsc_real() { (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "${1%/}"; }

# rc 0 when $1 is a folder under the plugin cache, by its text or resolved.
_lsc_in_cache() {
  local cache="$HOME/.claude/plugins/cache"
  case "${1%/}/" in "$cache"/*) return 0 ;; esac
  case "$(_lsc_real "$1")/" in "$(_lsc_real "$cache")"/*) return 0 ;; esac
  return 1
}

# Sets _LSC_RECORDS: one line per plugin with a record, fields separated by
# the unit separator: plugin, version, installPath. rc 1 when there is no
# readable record (no file, no jq, or not parseable after three reads).
_lsc_read_records() {
  _LSC_RECORDS=""
  if ! declare -f plugin_root_records >/dev/null 2>&1; then
    local pr="${_LSC_SELF_FILE%/*}/plugin-root.sh"
    [ -f "$pr" ] || return 1
    # shellcheck source=plugin-root.sh
    source "$pr" 2>/dev/null || return 1
  fi
  _LSC_RECORDS=$(plugin_root_records 2>/dev/null) || {
    _LSC_RECORDS=""
    return 1
  }
  return 0
}

# State of one plugin against _LSC_RECORDS. Sets _LSC_S (ok|stale|unknown),
# _LSC_SV (stamp version), _LSC_IV (installed version), _LSC_IROOT, _LSC_HOOK.
_lsc_plugin_state() {
  _LSC_S=unknown _LSC_SV="" _LSC_IV="" _LSC_IROOT="" _LSC_HOOK=""
  local plugin="$1" p v path rel stamp sroot="" fields=""
  while IFS=$'\037' read -r p v path; do
    if [ "$p" = "$plugin" ]; then
      _LSC_IV="$v" _LSC_IROOT="$path"
      break
    fi
  done <<<"$_LSC_RECORDS"
  [ -n "$_LSC_IROOT" ] || return 0
  rel=$(_lsc_hook_rel "$plugin") || return 0
  [ -d "$_LSC_IROOT" ] || return 0
  [ -f "$_LSC_IROOT/$rel" ] || return 0
  # A hook from before the sync contract writes no stamp: nothing to compare,
  # and running it at every entry point would never settle.
  grep -q 'sync_contract_finish' "$_LSC_IROOT/$rel" 2>/dev/null || return 0
  _LSC_HOOK="$_LSC_IROOT/$rel"

  stamp="$HOME/.claude/skills/lib/.sync-$plugin.json"
  if [ -f "$stamp" ]; then
    fields=$(jq -r '[(.version // "" | tostring), (.root // "" | tostring)] | join("\u001f")' \
      "$stamp" 2>/dev/null) || fields=""
    IFS=$'\037' read -r _LSC_SV sroot <<<"$fields" || true
  fi
  if [ -n "$sroot" ] && ! _lsc_in_cache "$sroot"; then
    # A development checkout synced last: the person chose it.
    _LSC_S=ok
    return 0
  fi
  if [ -n "$_LSC_SV" ] && [ "$_LSC_SV" = "$_LSC_IV" ]; then
    _LSC_S=ok
  elif [ -n "$sroot" ] && [ "$(_lsc_real "$sroot")" = "$(_lsc_real "$_LSC_IROOT")" ]; then
    _LSC_S=ok
  else
    _LSC_S=stale
  fi
  return 0
}

# Sets LIB_SYNC_STATE (stale when any plugin is stale, else ok when any is ok,
# else unknown) and LIB_SYNC_REPORT (one `plugin|state|stamp version|installed
# version` line per plugin asked for). Reads only. Always returns 0.
lib_sync_state() {
  LIB_SYNC_STATE=unknown LIB_SYNC_REPORT=""
  local plugin any_ok="" any_stale=""
  # shellcheck disable=SC2086
  if [ $# -eq 0 ]; then set -- $_LSC_PLUGINS; fi
  _LSC_RECORDS=""
  if [ -n "${HOME:-}" ]; then _lsc_read_records || true; fi
  for plugin in "$@"; do
    _lsc_plugin_state "$plugin" || true
    LIB_SYNC_REPORT="${LIB_SYNC_REPORT}${plugin}|${_LSC_S}|${_LSC_SV}|${_LSC_IV}"$'\n'
    case "$_LSC_S" in ok) any_ok=1 ;; stale) any_stale=1 ;; esac
  done
  if [ -n "$any_stale" ]; then
    LIB_SYNC_STATE=stale
  elif [ -n "$any_ok" ]; then
    LIB_SYNC_STATE=ok
  fi
  return 0
}

# rc 0 when this process is control in a two-user deployment, by the
# resolver's own role (plugin-root.sh, _plugin_root_role). rc 1 with no
# deployment file, for the worker, and when that function is not loaded.
_lsc_control() {
  declare -f _plugin_root_role >/dev/null 2>&1 || return 1
  _plugin_root_role || return 1
  [ "${_PLUGIN_ROOT_ROLE:-}" = "control" ] || return 1
  return 0
}

# Sync every stale plugin. Sets:
#   LIB_SYNC_RESULT     off | synced (any plugin was synced) | failed (none
#                       synced, one failed) | stale (control in a two-user
#                       deployment: no hook was run) | ok | unknown
#   LIB_SYNC_ATTEMPTED  1 when a hook was run, whatever came of it: files under
#                       ~/.claude/skills may have changed
#   LIB_SYNC_FROM/_TO   versions of the first plugin synced (else the first
#                       that failed)
#   LIB_SYNC_NOTE       `<plugin> <from> -> <to>` for each plugin synced, joined
#                       with `; `
#   LIB_SYNC_REPORT     one `plugin|state|stamp version|installed version` line
#                       per plugin asked for
# Prints one stderr line per plugin synced or failed. Always returns 0.
lib_sync_ensure() {
  LIB_SYNC_RESULT=off LIB_SYNC_ATTEMPTED="" LIB_SYNC_FROM="" LIB_SYNC_TO=""
  LIB_SYNC_NOTE="" LIB_SYNC_REPORT=""
  local plugin state from to any_ok="" any_synced="" any_failed="" fail_from="" fail_to="" held=""
  # shellcheck disable=SC2086
  if [ $# -eq 0 ]; then set -- $_LSC_PLUGINS; fi
  if [ "${TICKET_LIB_SYNC_CHECK:-}" = "off" ]; then
    for plugin in "$@"; do LIB_SYNC_REPORT="${LIB_SYNC_REPORT}${plugin}|off||"$'\n'; done
    return 0
  fi

  LIB_SYNC_RESULT=unknown
  _LSC_RECORDS=""
  if [ -n "${HOME:-}" ]; then _lsc_read_records || true; fi
  for plugin in "$@"; do
    _lsc_plugin_state "$plugin" || true
    state="$_LSC_S"
    if [ "$state" = "stale" ] && [ -n "$_LSC_HOOK" ] && _lsc_control; then
      # Two users: control neither runs a script from the synced folder's
      # source nor writes into that folder. The plugin is reported as it is.
      held="${held}${held:+; }${plugin} ${_LSC_SV:-unknown}, ${_LSC_IV} is installed"
    elif [ "$state" = "stale" ] && [ -n "$_LSC_HOOK" ]; then
      from="${_LSC_SV:-unknown}" to="$_LSC_IV"
      LIB_SYNC_ATTEMPTED=1
      if command -v timeout >/dev/null 2>&1; then
        CLAUDE_PLUGIN_ROOT="$_LSC_IROOT" timeout 30 bash "$_LSC_HOOK" >/dev/null 2>&1 || true
      else
        CLAUDE_PLUGIN_ROOT="$_LSC_IROOT" bash "$_LSC_HOOK" >/dev/null 2>&1 || true
      fi
      _lsc_plugin_state "$plugin" || true
      if [ "$_LSC_S" = "ok" ]; then
        state=synced
        if [ -z "$any_synced" ]; then LIB_SYNC_FROM="$from" LIB_SYNC_TO="$to"; fi
        any_synced=1
        LIB_SYNC_NOTE="${LIB_SYNC_NOTE}${LIB_SYNC_NOTE:+; }${plugin} ${from} -> ${to}"
        echo "lib-sync: ${plugin} re-synced ${from} -> ${to}" >&2
      else
        state=failed
        if [ -z "$any_failed" ]; then fail_from="$from" fail_to="$to"; fi
        any_failed=1
        echo "lib-sync: ${plugin} shared scripts are ${from}, ${to} is installed, and the re-sync failed; start a new session" >&2
      fi
    fi
    LIB_SYNC_REPORT="${LIB_SYNC_REPORT}${plugin}|${state}|${_LSC_SV}|${_LSC_IV}"$'\n'
    if [ "$state" = "ok" ]; then any_ok=1; fi
  done
  if [ -n "$any_synced" ]; then
    LIB_SYNC_RESULT=synced
  elif [ -n "$any_failed" ]; then
    LIB_SYNC_RESULT=failed LIB_SYNC_FROM="$fail_from" LIB_SYNC_TO="$fail_to"
  elif [ -n "$held" ]; then
    LIB_SYNC_RESULT=stale
  elif [ -n "$any_ok" ]; then
    LIB_SYNC_RESULT=ok
  fi
  if [ -n "$held" ]; then
    echo "lib-sync: two-user deployment: no sync hook is run as control; shared scripts stay as they are (${held}); a session start as this user syncs them" >&2
  fi
  return 0
}

# rc 0 when the file $1 lives under ~/.claude/skills or the plugin cache, by
# its resolved folder. A repository checkout or a test fixture is neither.
_lsc_caller_installed() {
  local file="${1:-}" dir skills
  [ -n "$file" ] && [ -n "${HOME:-}" ] || return 1
  case "$file" in */*) dir="${file%/*}" ;; *) dir="." ;; esac
  dir=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
  [ -n "$dir" ] || return 1
  skills=$(cd "$HOME/.claude/skills" 2>/dev/null && pwd -P) || skills=""
  if [ -n "$skills" ]; then
    case "$dir/" in "$skills"/*) return 0 ;; esac
  fi
  _lsc_in_cache "$dir" && return 0
  return 1
}

# The call of an entry point: lib_sync_entry "${BASH_SOURCE[0]}".
# Runs lib_sync_ensure only when that file is an installed copy (under
# ~/.claude/skills or the plugin cache); from a checkout or a test fixture it
# does nothing. rc 0 only when the caller must run itself again: a sync hook
# ran (its own file may have been rewritten), the caller was executed and not
# sourced, and LIB_SYNC_REEXEC is not set yet. The caller then does
#   export LIB_SYNC_REEXEC=1; exec bash "$0" "$@"
# inside the same compound command as this call, so bash has read it already.
# Sets and unsets no other variable of the environment. rc 1 otherwise.
lib_sync_entry() {
  local caller="${1:-}"
  if [ $# -gt 0 ]; then shift; fi
  [ -z "${LIB_SYNC_REEXEC:-}" ] || return 1
  [ "${TICKET_LIB_SYNC_CHECK:-}" != "off" ] || return 1
  _lsc_caller_installed "$caller" || return 1
  # The check itself runs once per shell: an entry point that sourced a
  # library which already checked (fleet-monitor.sh sources
  # fleet-dashboard.sh) reuses that answer. Not exported, so a child process
  # starts clean.
  if [ -z "${_LSC_ENTRY_DONE:-}" ]; then
    _LSC_ENTRY_DONE=1
    _LSC_ENTRY_ATTEMPTED=""
    lib_sync_ensure "$@" || true
    _LSC_ENTRY_ATTEMPTED="${LIB_SYNC_ATTEMPTED:-}"
  fi
  [ -n "${_LSC_ENTRY_ATTEMPTED:-}" ] || return 1
  [ "$caller" = "$0" ] || return 1
  return 0
}

# One function, called and left on one line, so bash has read all of it before
# a sync rewrites this file under it.
_lsc_main() {
  local cmd="${1:-}" line
  if [ $# -gt 0 ]; then shift; fi
  LIB_SYNC_REPORT=""
  case "$cmd" in
  check) lib_sync_state "$@" || true ;;
  ensure) lib_sync_ensure "$@" || true ;;
  entry)
    # entry <caller file> [plugin...]: `ensure`, but only for an installed
    # caller. Prints nothing for a checkout. For callers that are not bash
    # (fleetd).
    if [ $# -eq 0 ]; then
      echo "usage: lib-sync-check.sh entry <caller file> [plugin...]" >&2
      return 2
    fi
    if [ "${TICKET_LIB_SYNC_CHECK:-}" != "off" ] && _lsc_caller_installed "$1"; then
      shift
      lib_sync_ensure "$@" || true
    fi
    ;;
  *)
    echo "usage: lib-sync-check.sh check|ensure [plugin...] | entry <caller file> [plugin...]" >&2
    return 2
    ;;
  esac
  while IFS= read -r line; do
    if [ -n "$line" ]; then printf 'LIB_SYNC|%s\n' "$line"; fi
  done <<<"$LIB_SYNC_REPORT"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  _lsc_main "$@"
  exit $?
fi
