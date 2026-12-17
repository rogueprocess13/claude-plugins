#!/usr/bin/env bash
# log-route.sh — keep a ticket's pipeline-log lines in its own log (GitHub #904).
#
# Two tickets run in one Claude session share the router's context, and the
# router fills {TICKET_ID} and {LOG_FILE} into each command by hand. Once it
# paired ticket A's id with ticket B's log: A's MAINTENANCE lines landed in
# B's log, and detect-resume.sh sent B to STEP_6 right after appraise.
#
# log_route_for_ticket <TID> <LOG_FILE>
#   Prints the log the line belongs in. When LOG_FILE is named
#   `<OTHER>-pipeline.log` for another ticket and `<TID>-pipeline.log` already
#   exists in the same directory, prints that one instead and appends one
#   `META|log-misroute|warn|` line to it naming the log it was addressed to.
#   Otherwise prints LOG_FILE unchanged: an id or a name that is not a
#   ticket's cannot be judged, and a ticket whose own log does not exist yet
#   is not redirected (nothing proves which of the two is wrong).
#   Always returns 0.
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
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

log_route_for_ticket() {
  local tid="${1:-}" file="${2:-}" base dir own
  if [ -z "$file" ] || ! [[ "$tid" =~ ^[A-Za-z0-9_-]+$ ]]; then
    printf '%s\n' "$file"
    return 0
  fi
  base="${file##*/}"
  if ! [[ "$base" =~ ^[A-Za-z0-9_-]+-pipeline\.log$ ]] || [ "$base" = "${tid}-pipeline.log" ]; then
    printf '%s\n' "$file"
    return 0
  fi
  if [ "$base" = "$file" ]; then dir="."; else dir="${file%/*}"; fi
  own="$dir/${tid}-pipeline.log"
  if [ ! -f "$own" ] || [ -L "$own" ]; then
    printf '%s\n' "$file"
    return 0
  fi
  echo "log-route: a line for ${tid} was addressed to ${base}; writing it to ${tid}-pipeline.log" >&2
  wz_append "$own" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|log-misroute|warn|line for ${tid} addressed to ${base}; written here instead" 2>/dev/null || true
  printf '%s\n' "$own"
  return 0
}
