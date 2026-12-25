#!/usr/bin/env bash
# outbox-drain.sh — standalone per-ticket event-outbox drain
# (tracker-event-board-pusher, Phase B2 of the tracker-decoupling programme,
# Track B).
#
# Usage: outbox-drain.sh <TID>
#
# Reads FLEET_BOARD_DRIVERS (comma-separated, default "linear") and, for
# each configured driver, drains that ticket's outbox from its persisted
# cursor forward: every unconsumed entry, in seq order, is dispatched to
# the driver and the cursor advances after each successful dispatch. Shares
# cursor state and idempotency with fleetd/pusher.py via
# lib/board-cursor.sh and lib/board-drivers/*.sh — one implementation of
# the read-apply-write sequence, two callers — so a ticket's board state
# after a drain does not depend on which of the two drained it
# (tracker-board-pusher spec's "fleetd-down parity" requirement).
#
# Called at the router's normal exit path (pipeline-finalize.sh, every
# call site — success and gate-held/human-hold alike) so a fleetd-down run
# still drains its own ticket before the process ends.
#
# The lock for a (tid, board_id) pair is held across that board's whole
# pending backlog for this invocation, not re-acquired per entry — the
# concern design.md's "one outbox entry at a time, not for the whole
# drain" guards against is a *different* ticket being blocked by a slow
# driver, which per-(tid, board_id) lock scoping already prevents on its
# own (a different ticket's lock file is a different file). A crash
# between one entry's successful driver apply and its cursor write still
# only costs re-dispatching that one entry next time — the driver contract
# requires idempotent replay for exactly this reason.
#
# Exit codes:
#   0  drained cleanly (including "nothing to drain")
#   1  a driver failed on some entry, or a cursor could not be read or
#      written — the cursor is left at the last successful entry to retry
#      next drain; never fatal to the caller
#   2  usage error
#   13 per-ticket log dir unresolvable under STATE_ROOT_STRICT=true
#
# Inside a fleetd worker in the split layout (control-state-split) this
# script does nothing: see _outbox_drain_is_worker_noop.
#
# -u intentionally omitted — see events.sh's identical note.
set -eo pipefail

_OD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# _outbox_drain_is_worker_noop
#
# 0 when this process is a fleetd worker (FLEET_WORKER_PID, which only
# fleetd's spawn sets) and fleetd runs the split layout
# (FLEET_CONTROL_STATE_DIR and FLEET_WORKER_EXCHANGE_DIR both absolute paths,
# which fleetd passes to a worker only then). The board cursors are then in
# the control directory, which a worker is not meant to write, and fleetd's
# pusher is the one drain for the ticket: every 45 seconds by default, and
# once when the worker exits. Everything else drains as before: a person's
# own command, fleetd's own flow.sh call, and every run with the control
# setting unset.
_outbox_drain_is_worker_noop() {
  [ -n "${FLEET_WORKER_PID:-}" ] || return 1
  case "${FLEET_CONTROL_STATE_DIR:-}" in /*) ;; *) return 1 ;; esac
  case "${FLEET_WORKER_EXCHANGE_DIR:-}" in /*) ;; *) return 1 ;; esac
  return 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ] && _outbox_drain_is_worker_noop; then
  exit 0
fi

# _outbox_drain_fleetd_projects
#
# 0 when this drain runs WITHOUT the control setting on a deployment whose
# fleetd runs the split layout. fleetd says so with one file beside the
# log-dir anchor, $REPOS_ROOT/.ticket-auto/projection-by-fleetd, written at
# its start and removed by a fleetd that starts without the setting. The
# cursors are then in fleetd's control directory, which this shell does not
# know: a drain here would find no cursor beside the outbox, start at the
# origin and send the ticket's whole history to the board again. So it
# drains nothing and fleetd's pusher projects.
#
# Only the file's existence is read. It names no path, so a forged one can
# only stop this immediate drain (the pusher still projects), and a removed
# one gives back the drain as it was. No REPOS_ROOT: not checked.
_outbox_drain_fleetd_projects() {
  [ -z "${FLEET_CONTROL_STATE_DIR:-}" ] || return 1
  [ -n "${REPOS_ROOT:-}" ] || return 1
  [ -e "${REPOS_ROOT}/.ticket-auto/projection-by-fleetd" ] ||
    [ -L "${REPOS_ROOT}/.ticket-auto/projection-by-fleetd" ]
}

# _outbox_drain_resolve_lib_dir
#
# The sibling ../../lib only exists in the monorepo and plugin-cache layouts.
# The SessionStart-synced copy (~/.claude/skills/ticket-flow/outbox-drain.sh,
# the one flow.sh runs on a synced host) sits next to ~/.claude/skills/lib,
# and that sync copies only lib/*.sh — never lib/board-drivers/ — so neither
# its ../../lib nor the synced lib is usable there (#477). Take the first
# candidate that has everything a drain needs: sibling, the folder plugin_root
# names (lib/plugin-root.sh, run from the synced lib), the synced lib.
_outbox_drain_lib_complete() {
  [ -f "$1/board-cursor.sh" ] && [ -f "$1/heartbeat.sh" ] && [ -d "$1/board-drivers" ]
}

_outbox_drain_resolve_lib_dir() {
  local _cand _p _pr
  # In the script root (this file's own folder is
  # <FLEET_SCRIPT_ROOT>/ticket-flow, by physical path): the root's lib, which
  # must hold board-drivers/ (the synced home folder does not). Never the
  # folder plugin_root names, never the home lib. A copy run from any other
  # folder ignores the setting.
  local _sr=""
  [ -z "${FLEET_SCRIPT_ROOT:-}" ] || _sr=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/ticket-flow" 2>/dev/null && pwd -P) || _sr=""
  [ -z "$_sr" ] || [ "$_sr" = "$(CDPATH="" cd -P -- "$_OD_DIR" 2>/dev/null && pwd -P)" ] || _sr=""
  if [ -n "$_sr" ]; then
    _cand="${_sr%/ticket-flow}/lib"
    if _outbox_drain_lib_complete "$_cand"; then
      echo "$_cand"
      return 0
    fi
    echo "outbox-drain.sh: ${_cand} is not complete (board-cursor.sh, heartbeat.sh, board-drivers/); this script runs from the script root (FLEET_SCRIPT_ROOT), so the home folder and the installed plugin are not read" >&2
    return 1
  fi
  _cand="$_OD_DIR/../../lib"
  if _outbox_drain_lib_complete "$_cand"; then
    (cd "$_cand" && pwd)
    return 0
  fi
  # The one resolver (lib/plugin-root.sh), read from the synced lib: this
  # script's own tree has no lib here. Never a cached folder the install
  # record does not list.
  _pr="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/plugin-root.sh"
  if [ -f "$_pr" ]; then
    _p=$(bash "$_pr" ticket-auto-pipeline 2>/dev/null) || _p=""
    if [ -n "$_p" ] && _outbox_drain_lib_complete "$_p/lib"; then
      echo "$_p/lib"
      return 0
    fi
  fi
  _cand="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"
  if _outbox_drain_lib_complete "$_cand"; then
    echo "$_cand"
    return 0
  fi
  return 1
}

if ! _OD_LIB_DIR=$(_outbox_drain_resolve_lib_dir); then
  echo "outbox-drain.sh: no complete ticket-auto-pipeline lib dir (board-cursor.sh, heartbeat.sh, board-drivers/) found next to ${_OD_DIR}, in the installed plugin or ${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}" >&2
  # shellcheck disable=SC2317 # exit is reached when executed, return when sourced
  return 1 2>/dev/null || exit 1
fi

source "$_OD_LIB_DIR/board-cursor.sh"
source "$_OD_LIB_DIR/heartbeat.sh"

# Best-effort fleet-notify.sh resolution (tracker-flow-projection-cutover
# task 6.3) — same monorepo -> installed-plugin fallback chain events.sh
# uses for workflow.json, but reaching into the SIBLING fleet-controller
# plugin rather than ticket-auto-pipeline's own tree, since fleet_slack_post
# lives there. Absence is not an error: the dead-letter marker still lands
# in the pipeline log and the cursor still advances regardless of whether a
# notification could be raised.
#
# Run from the script root (this file's own folder is
# <FLEET_SCRIPT_ROOT>/ticket-flow, by physical path): fleet-notify.sh is
# fleet-controller's file and is not in the root, so it is looked for nowhere:
# not beside the root, not in the home plugin folder, not through the install
# record. One stderr line; the marker line in the pipeline log is the record.
# A copy run from any other folder ignores the setting.
_outbox_drain_resolve_fleet_notify() {
  local _cand _sr=""
  [ -z "${FLEET_SCRIPT_ROOT:-}" ] || _sr=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/ticket-flow" 2>/dev/null && pwd -P) || _sr=""
  [ -z "$_sr" ] || [ "$_sr" = "$(CDPATH="" cd -P -- "$_OD_DIR" 2>/dev/null && pwd -P)" ] || _sr=""
  if [ -n "$_sr" ]; then
    echo "outbox-drain.sh: no operator notice from this drain: it runs from the script root (FLEET_SCRIPT_ROOT), where fleet-controller's fleet-notify.sh is not looked for; the board-dead-letter line in the pipeline log is the record" >&2
    return 1
  fi
  for _cand in \
    "$_OD_LIB_DIR/../../fleet-controller/lib/fleet-notify.sh" \
    "$HOME/.claude/plugins/fleet-controller/lib/fleet-notify.sh"; do
    [ -f "$_cand" ] && {
      echo "$_cand"
      return 0
    }
  done
  local _found
  declare -f tap_cache_find >/dev/null 2>&1 ||
    source "$_OD_LIB_DIR/plugin-cache.sh" 2>/dev/null || true
  _found=$(tap_cache_find fleet-controller lib/fleet-notify.sh 2>/dev/null || true)
  if [ -n "$_found" ] && [ -f "$_found" ]; then
    echo "$_found"
    return 0
  fi
  return 1
}

# _outbox_drain_dead_letter <tid> <board_id> <seq>
#
# A repeatedly-failing entry is dead-lettered rather than stalling the
# board forever (tracker-board-pusher spec): records the marker on the
# ticket's own pipeline log, raises a best-effort operator notification,
# advances the cursor past the entry, and resets its attempts counter —
# so later events for this ticket keep projecting.
_outbox_drain_dead_letter() {
  local tid="$1" board_id="$2" seq="$3" max_attempts="${4:-5}"
  local log_file="$(_outbox_drain_dir)/${tid}-pipeline.log"
  _plog "$log_file" "META" "board-dead-letter" "warn" "seq=${seq}" 2>/dev/null || true

  local notify_lib
  if notify_lib=$(_outbox_drain_resolve_fleet_notify); then
    (
      source "$notify_lib"
      declare -f fleet_slack_post >/dev/null 2>&1 &&
        fleet_slack_post "$tid" "${FLEET_STATE_DIR:-$(_outbox_drain_dir)}" \
          "BOARD_PROJECTION_STALLED: ${tid}/${board_id} entry seq ${seq} dead-lettered after ${max_attempts} failed attempts"
    ) 2>/dev/null || true
  fi

  board_cursor_advance "$tid" "$board_id" "$seq" 2>/dev/null || true
}

# The ticket's per-ticket dir, resolved once by outbox_drain_ticket through
# board-cursor.sh's _board_cursor_resolve (lib/log-dir.sh, state-root-anchor),
# so the outbox read here and the cursors board-cursor.sh writes name the
# same directory whatever this process's cwd is.
# _outbox_drain_max_attempts — FLEET_BOARD_MAX_ATTEMPTS as a count: failed
# attempts on one entry before it is dead-lettered. Unset or empty: 5. Only
# digits (blanks around them left out) that make a number above 0 count; any
# other value reads as 5 with one stderr line that names the setting. The
# same rule as board_max_attempts in fleet-controller/fleetd/pusher.py.
_outbox_drain_max_attempts() {
  local raw="${FLEET_BOARD_MAX_ATTEMPTS:-}" text
  text="${raw#"${raw%%[![:blank:]]*}"}"
  text="${text%"${text##*[![:blank:]]}"}"
  if [ -z "$text" ]; then
    echo 5
    return 0
  fi
  case "$text" in
  *[!0-9]*) ;;
  *)
    if [ "${#text}" -le 9 ] && [ "$((10#$text))" -gt 0 ]; then
      echo "$((10#$text))"
      return 0
    fi
    ;;
  esac
  echo "outbox-drain.sh: FLEET_BOARD_MAX_ATTEMPTS='${raw}' is not a whole number above 0; using 5" >&2
  echo 5
}

_outbox_drain_dir() {
  printf '%s\n' "${_OD_LOG_DIR:-${FLEET_PIPELINE_LOG_DIR:-./logs}}"
}

_outbox_drain_file() {
  echo "$(_outbox_drain_dir)/${1}-outbox.jsonl"
}

# Resolves a configured driver name to its script path. OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE
# (tests only, never production config) is checked FIRST and, if it holds a
# script by that name, wins — this lets a test mix a real production driver
# (resolved from lib/board-drivers/, e.g. `linear`, whose own BASH_SOURCE-
# anchored path resolution only works from its real location) alongside a
# test-only fixture driver (e.g. jsonl-audit) named in the same override
# directory. Anything not found in the override falls back to the
# production directory (lib/board-drivers/).
_outbox_drain_driver_script() {
  local name="$1"
  if [ -n "${OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE:-}" ] && [ -f "${OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE}/${name}.sh" ]; then
    echo "${OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE}/${name}.sh"
    return 0
  fi
  echo "$_OD_LIB_DIR/board-drivers/${name}.sh"
}

# Drains one (tid, board_id) pair against one driver script, from that
# board's persisted cursor forward. Returns 0 if every entry unconsumed at
# the start of this call dispatched successfully, 1 if a driver failure
# stopped the drain early (the cursor is left at the last successful seq).
_outbox_drain_one_board() {
  local tid="$1" board_id="$2" driver_script="$3"
  local outbox
  outbox=$(_outbox_drain_file "$tid")
  if ! wz_view "$outbox"; then
    echo "outbox-drain.sh: the outbox was refused: ${outbox} — nothing drained for ${tid}/${board_id}" >&2
    return 1
  fi
  local outbox_view="$_WZ_PATH"
  [ -f "$outbox" ] || return 0

  board_cursor_lock "$tid" "$board_id" || return 1

  # A cursor that cannot be read (a refused legacy cursor in the split
  # layout) drains nothing for this board: never a guess at a start point.
  # board_cursor_adopt is a no-op outside the split layout.
  local cursor
  if ! board_cursor_adopt "$tid" "$board_id" ||
    ! cursor=$(board_cursor_get "$tid" "$board_id") || ! [[ "$cursor" =~ ^[0-9]+$ ]]; then
    echo "outbox-drain.sh: cursor read failed for ${tid}/${board_id} — nothing drained for this board" >&2
    board_cursor_unlock
    return 1
  fi

  local rc=0
  local line seq event data
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    seq=$(printf '%s' "$line" | jq -r '.seq // empty' 2>/dev/null) || seq=""
    [ -z "$seq" ] && continue
    [ "$seq" -le "$cursor" ] && continue

    event=$(printf '%s' "$line" | jq -r '.event // empty' 2>/dev/null) || event=""
    data=$(printf '%s' "$line" | jq -c '.data // {}' 2>/dev/null) || data="{}"
    [ -z "$event" ] && continue

    if bash "$driver_script" apply "$tid" "$event" "$seq" "$data"; then
      # A cursor that did not move stops the drain here: going on would
      # report success while every later drain applies these entries again.
      if ! board_cursor_advance "$tid" "$board_id" "$seq"; then
        echo "outbox-drain.sh: cursor write failed for ${tid}/${board_id} after seq ${seq} was applied — drain stopped; the entry is applied again at the next drain" >&2
        rc=1
        break
      fi
    else
      board_cursor_note_failure "$tid" "$board_id"
      local attempts
      attempts=$(board_cursor_get_attempts "$tid" "$board_id")
      local max_attempts
      max_attempts=$(_outbox_drain_max_attempts)
      if [ "$attempts" -ge "$max_attempts" ]; then
        echo "outbox-drain.sh: driver ${driver_script} failed ${attempts} times on ${tid}/${event} (seq ${seq}) — dead-lettering" >&2
        _outbox_drain_dead_letter "$tid" "$board_id" "$seq" "$max_attempts"
        cursor="$seq"
        continue
      fi
      echo "outbox-drain.sh: driver ${driver_script} failed on ${tid}/${event} (seq ${seq}), attempt ${attempts}/${max_attempts} — cursor left at last successful entry, will retry next drain" >&2
      rc=1
      break
    fi
  done <"$outbox_view"

  board_cursor_unlock
  return "$rc"
}

# outbox_drain_ticket <TID>
#
# Drains a ticket's outbox against every driver named in
# FLEET_BOARD_DRIVERS (default "linear"), independently — one driver's
# failure does not stop another configured driver from draining.
outbox_drain_ticket() {
  local tid="$1"
  if [ -z "$tid" ]; then
    echo "outbox-drain.sh: TID is required" >&2
    return 2
  fi
  _outbox_drain_is_worker_noop && return 0
  if _outbox_drain_fleetd_projects; then
    echo "outbox-drain.sh: fleetd projects this deployment's events to the board (\$REPOS_ROOT/.ticket-auto/projection-by-fleetd); nothing drained for ${tid}. For an immediate drain, set FLEET_CONTROL_STATE_DIR in this shell as fleetd has it." >&2
    return 0
  fi

  if ! _board_cursor_resolve; then
    echo "outbox-drain.sh: per-ticket log dir unresolvable for ${tid} — nothing drained" >&2
    return 13
  fi
  _OD_LOG_DIR="$_BC_DIR"

  local drivers="${FLEET_BOARD_DRIVERS:-linear}"
  local overall_rc=0
  local driver_name driver_script
  local _configured_drivers=()
  IFS=',' read -ra _configured_drivers <<<"$drivers"
  for driver_name in "${_configured_drivers[@]}"; do
    [ -z "$driver_name" ] && continue
    driver_script=$(_outbox_drain_driver_script "$driver_name")
    if [ ! -f "$driver_script" ]; then
      echo "outbox-drain.sh: configured driver '${driver_name}' has no script at ${driver_script} — skipping" >&2
      continue
    fi
    _outbox_drain_one_board "$tid" "$driver_name" "$driver_script" || overall_rc=1
  done

  return "$overall_rc"
}

# ── CLI entrypoint ───────────────────────────────────────────────────────
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  _od_rc=0
  outbox_drain_ticket "${1:-}" || _od_rc=$?
  exit "$_od_rc"
fi
