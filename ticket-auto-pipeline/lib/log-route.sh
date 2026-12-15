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

# Writes into a worker's folder (two-user-split P3b).
# shellcheck source=worker-zone.sh
declare -f wz_append >/dev/null 2>&1 || source "${BASH_SOURCE[0]%"${BASH_SOURCE[0]##*/}"}worker-zone.sh"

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
