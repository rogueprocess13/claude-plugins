#!/usr/bin/env bash
# session-single-flight.sh — one ticket run per Claude Code session (GitHub #904).
#
# Two /ticket-auto runs in one session share the router's context and the
# session id every pipeline hook matches on. Twice that put one ticket's phase
# lines into the other ticket's log, and detect-resume.sh mis-routed the
# second ticket. So the manual router (ticket-preamble.sh with NEW_RUN=true)
# claims the session for its ticket, and a second ticket is refused while the
# first ticket's run is unfinished.
#
# The claim is $(ticket_tmp_dir)/ticket-auto-session-<session id>-ctx.txt
# (TICKET_ID= and LOG_FILE= lines, mode 0600). The name puts it in the
# tmp-sweep hook's per-ticket groups, so it ages out with TICKET_TMP_TTL_MIN.
#
# A claim held by another ticket blocks only while all of these hold:
#   - the claim was written within TICKET_TMP_TTL_MIN minutes (default 1440);
#   - that ticket's log exists and its last `META|run-id` line has no
#     `META|outcome` line after it (the run has not finished: completed,
#     held and stopped all write an outcome).
# Otherwise the claim passes to the new ticket. A run of the same ticket
# (a resume) always passes. With no CLAUDE_CODE_SESSION_ID (fleetd, a plain
# terminal) there is no session to share and nothing is checked.
#
# Function definitions only — safe to source.

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_SSF_LIB="${BASH_SOURCE[0]%/*}"
[ "$_SSF_LIB" != "${BASH_SOURCE[0]}" ] || _SSF_LIB="."

# _ssf_run_open <log> — 0 when the log's last run has no outcome yet.
_ssf_run_open() {
  local log="$1" last_run last_out log_view
  wz_view "$log" || return 0 # refused: not known to have finished
  log_view="$_WZ_PATH"
  [ -f "$log" ] || return 1
  last_run=$(grep -n '^[^|]*|META|run-id|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1)
  [ -n "$last_run" ] || return 1
  last_out=$(grep -n '^[^|]*|META|outcome|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1)
  [ -z "$last_out" ] || [ "$last_out" -lt "$last_run" ]
}

# session_single_flight_claim <TID> <LOG_FILE>
# 0: claimed (or nothing to check). 7: refused, another ticket's run is live
# in this session (message on stderr). Never writes the pipeline log.
session_single_flight_claim() {
  local tid="$1" log="$2" sid="${CLAUDE_CODE_SESSION_ID:-}" dir claim
  [[ "$sid" =~ ^[A-Za-z0-9_-]+$ ]] || return 0
  [[ "$tid" =~ ^[A-Za-z0-9_-]+$ ]] || return 0
  declare -f ticket_tmp_dir >/dev/null 2>&1 ||
    source "$_SSF_LIB/ticket-tmp.sh" 2>/dev/null || return 0
  dir=$(ticket_tmp_dir 2>/dev/null) || return 0
  claim="$dir/ticket-auto-session-${sid}-ctx.txt"

  if [ -e "$claim" ] && ticket_tmp_trusted "$claim"; then
    local other other_log mtime ttl now
    other=$(sed -n 's/^TICKET_ID=//p' "$claim" 2>/dev/null | head -1)
    other_log=$(sed -n 's/^LOG_FILE=//p' "$claim" 2>/dev/null | head -1)
    mtime=$(stat -c %Y "$claim" 2>/dev/null || stat -f %m "$claim" 2>/dev/null || echo 0)
    ttl="${TICKET_TMP_TTL_MIN:-1440}"
    [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=1440
    now=$(date +%s)
    if [ -n "$other" ] && [ "$other" != "$tid" ] &&
      [ $((now - mtime)) -lt $((ttl * 60)) ] && _ssf_run_open "$other_log"; then
      {
        echo "ticket-auto: refused — this Claude Code session is already running ${other}, and its run has not finished."
        echo "Two tickets in one session write into each other's pipeline logs (GitHub #904)."
        echo "Let ${other} finish (or resume it here with /ticket-auto ${other}), or start ${tid} in a new Claude Code session."
      } >&2
      return 7
    fi
  fi

  local tmp
  tmp=$(mktemp "$dir/.ticket-auto-session-claim.XXXXXX" 2>/dev/null) || return 0
  chmod 600 "$tmp" 2>/dev/null || true
  printf 'TICKET_ID=%s\nLOG_FILE=%s\n' "$tid" "$log" >"$tmp" && mv -f "$tmp" "$claim" 2>/dev/null ||
    rm -f "$tmp" 2>/dev/null
  return 0
}
