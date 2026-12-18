#!/usr/bin/env bash
# fleet-start.sh — a person starts one ticket with fresh loop limits
# (dispatch-faults-everywhere R2).
#
# Usage: bash fleet-start.sh <TID>
#
# Queues the ticket for fleetd with the person mark: an entry
#   {tid, reason: "person-start", by: "person", timestamp, restarts: 0,
#    dispatch_type: "initial", generation}
# or, when the ticket already has a queued entry, the same entry with a new
# `by` and `timestamp` and `wait_for_blockers: false` (only the keys fleetd's
# QUEUE_CLAIM_KEYS name change; every other field stays). Both under the
# spawn queue's lock. Dropping `wait_for_blockers` is the way out of a wait
# (dispatch-faults-everywhere B2): an entry that waited for its blockers
# starts at fleetd's next queue pass, as slots allow, blockers done or not. When fleetd
# takes the entry, a fleetd that is not managed keeps a start record and the
# ticket's loop counters count from there, at most VERIFY_RESET_MAX times in
# the ticket's life (start_book.py).
#
# Exit codes: 0 queued or re-stamped, 1 not written (the queue lock or the
# append failed), 2 usage or a bad ticket id, 3 the ticket is Canceled,
# 4 not a person at a terminal (an agent session, a fleetd worker, no
# terminal) or a managed deployment ("Start it in the dashboard.").
#
# It guards against accidents, not a determined process: with one Linux
# user a worker can write the queue file itself.

set -u

_fs_self="${BASH_SOURCE[0]:-$0}"
_fs_dir="$(cd "$(dirname "$_fs_self")" 2>/dev/null && pwd)" || _fs_dir=""
if [ -z "$_fs_dir" ] || [ ! -f "$_fs_dir/../lib/fleet-dispatch.sh" ]; then
  echo "fleet-start: lib/fleet-dispatch.sh not found beside this script" >&2
  exit 1
fi

case "${1:-}" in
'' | -h | --help)
  echo "usage: bash fleet-start.sh <TID>" >&2
  exit 2
  ;;
esac
_fs_tid="$1"
if [ "$#" -ne 1 ] || ! [[ "$_fs_tid" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
  echo "fleet-start: not a ticket id: the one argument is the ticket's issue id" >&2
  exit 2
fi

# shellcheck source=../lib/fleet-dispatch.sh
source "$_fs_dir/../lib/fleet-dispatch.sh"

if ! declare -f fleet_not_agent >/dev/null 2>&1 ||
  ! declare -f human_terminal_require >/dev/null 2>&1; then
  echo "fleet-start: human-terminal.sh of ticket-auto-pipeline not found; nobody counts as a person" >&2
  exit 4
fi
if declare -f fleet_managed >/dev/null 2>&1 && fleet_managed; then
  echo "Start it in the dashboard." >&2
  exit 4
fi
human_terminal_require fleet-start "start a ticket with fresh limits" || exit 4
fleet_not_agent || exit 4

if ! declare -f ticket_manifest_exists >/dev/null 2>&1 ||
  ! ticket_manifest_exists "$_fs_tid" 2>/dev/null; then
  echo "fleet-start: ${_fs_tid} has no ticket manifest under REPOS_ROOT" >&2
  exit 2
fi
if declare -f ticket_is_cancelled >/dev/null 2>&1 && ticket_is_cancelled "$_fs_tid"; then
  echo "fleet-start: ${_fs_tid} is Canceled; a cancelled ticket is never started again" >&2
  exit 3
fi

_fs_ws="$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")"
_fs_queue=$(_fleet_queue_file "$_fs_ws")
_fs_state=$(_fleet_state_dir "$_fs_ws")
_fs_now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
_fs_entry=$(_reconcile_entry "$_fs_tid" person-start "$_fs_state" |
  jq -c --arg ts "$_fs_now" '. + {by: "person", timestamp: $ts}') || _fs_entry=""
if [ -z "$_fs_entry" ]; then
  echo "fleet-start: the queue entry could not be built" >&2
  exit 1
fi

# Under the queue's lock (the writers' sidecar lock, as _fleet_queue_append
# and fleetd's rewrite take it): re-stamp the ticket's queued entry, else
# append one. Lines of other tickets, and lines that are not JSON, stay as
# they are.
_fs_rc=0
_fs_out=$(
  exec 9>"${_fs_queue}.lock"
  command flock -w "${FLEET_QUEUE_LOCK_TIMEOUT:-5}" 9 || exit 1
  if [ -f "$_fs_queue" ] && _queue_has_ticket "$_fs_tid" "$_fs_queue"; then
    _fs_tmp="${_fs_queue}.tmp.$$"
    while IFS= read -r _fs_line || [ -n "$_fs_line" ]; do
      if jq -e --arg t "$_fs_tid" 'type == "object" and .tid == $t' <<<"$_fs_line" >/dev/null 2>&1; then
        jq -c --arg ts "$_fs_now" '. + {by: "person", timestamp: $ts, wait_for_blockers: false}' <<<"$_fs_line" || {
          rm -f "$_fs_tmp"
          exit 1
        }
      else
        printf '%s\n' "$_fs_line"
      fi
    done <"$_fs_queue" >"$_fs_tmp" || {
      rm -f "$_fs_tmp"
      exit 1
    }
    mv -f "$_fs_tmp" "$_fs_queue" || exit 1
    echo re-stamped
  else
    printf '%s\n' "$_fs_entry" >>"$_fs_queue" || exit 1
    echo queued
  fi
) || _fs_rc=$?
if [ "$_fs_rc" -ne 0 ]; then
  echo "fleet-start: ${_fs_tid} was not queued (the queue lock or the write failed)" >&2
  exit 1
fi
if [ "$_fs_out" = re-stamped ]; then
  echo "fleet-start: ${_fs_tid}: its queued entry now carries a person's start (${_fs_now}); it no longer waits for other tickets"
else
  echo "fleet-start: ${_fs_tid} queued as a person's start (${_fs_now})"
fi
echo "fleet-start: fleetd gives the ticket fresh loop limits when it starts it, within VERIFY_RESET_MAX over the ticket's life"
exit 0
