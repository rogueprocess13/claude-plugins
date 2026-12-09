#!/usr/bin/env bash
# fleet-log-dir.sh — fleet-controller's bridge to ticket-auto-pipeline's
# per-ticket log-dir resolver (state-root-anchor, review ARCH-5).
#
# The one resolver is ticket-auto-pipeline/lib/log-dir.sh (`ticket_log_dir`:
# absolute FLEET_PIPELINE_LOG_DIR, then the $REPOS_ROOT/.ticket-auto/log-dir
# anchor). It is sourced here from the plugin layout, else from
# ~/.claude/skills/lib (synced by ticket-auto-pipeline's SessionStart hook),
# never copied — the same bridge fleet-config.sh uses for manifest-read.sh.
#
# Sourced API:
#   fleet_log_dir_or FALLBACK   the resolved dir, else FALLBACK (default
#                               ./logs). Always rc 0, never warns, never
#                               refuses under STATE_ROOT_STRICT: these are
#                               readers, and a reader passes today's default
#                               (usually ${FLEET_PIPELINE_LOG_DIR:-./logs}) so a
#                               host with no anchor behaves exactly as before.
#                               With log-dir.sh missing, prints FALLBACK.
#
# Sourceable library — no set flags.

if ! declare -f ticket_log_dir >/dev/null 2>&1; then
  _FLD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  for _fld_lib in "$_FLD_DIR/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
    if [ -f "$_fld_lib/log-dir.sh" ]; then
      # shellcheck source=/dev/null
      source "$_fld_lib/log-dir.sh"
      break
    fi
  done
  unset _fld_lib
fi

fleet_log_dir_or() {
  local fallback="${1:-./logs}"
  if declare -f ticket_log_dir >/dev/null 2>&1; then
    ticket_log_dir 2>/dev/null || printf '%s\n' "$fallback"
  else
    printf '%s\n' "$fallback"
  fi
}

# fleet_log_refused <path>: 0 when the path is a log this side does not read:
# a symbolic link (a dangling one too) or anything that is not a regular file
# (wz_guard, ticket-auto-pipeline's lib/log-dir.sh). 1 for a regular file, a
# missing path and an empty argument. Prints nothing: the caller says what it
# skipped. A refused log is "no decision": the caller neither acts on it nor
# reads it as a ticket with no history.
#
# With no wz_guard loaded (a synced log-dir.sh older than ticket-auto-pipeline
# 0.199.0, the normal state between two plugin updates) the same check is made
# here, so this file needs nothing of the pipeline lib: an ordinary file reads
# as before, a link, FIFO or directory is still refused, and
# fleet_log_guard_note says once which lib is old.
fleet_log_refused() {
  local path="${1:-}"
  [ -n "$path" ] || return 1
  if declare -f wz_guard >/dev/null 2>&1; then
    wz_guard "$path" 2>/dev/null && return 1
    return 0
  fi
  fleet_log_guard_note
  if [ -L "$path" ]; then
    return 0
  fi
  if [ -e "$path" ] && [ ! -f "$path" ]; then
    return 0
  fi
  return 1
}

# One stderr line per scan (per shell, when called outside a scan) when
# wz_guard is not loaded. fleet_detect_all calls it with "reset" first, so the
# detectors it runs in subshells stay silent.
fleet_log_guard_note() {
  [ "${1:-}" = "reset" ] && _FLEET_WZ_GUARD_NOTED=""
  declare -f wz_guard >/dev/null 2>&1 && return 0
  [ -n "${_FLEET_WZ_GUARD_NOTED:-}" ] && return 0
  _FLEET_WZ_GUARD_NOTED=1
  echo "fleet: wz_guard not found (ticket-auto-pipeline's lib/log-dir.sh is older than 0.199.0 or not synced): fleet-controller checks pipeline logs itself; manifest reads and plog.sh of that older lib have no link check. Update ticket-auto-pipeline and start a new session." >&2
  return 0
}

# fleet_log_refused_reason <path>: one word for a refused path.
fleet_log_refused_reason() {
  if [ -L "${1:-}" ]; then
    echo "symlink"
  else
    echo "not-regular"
  fi
}
