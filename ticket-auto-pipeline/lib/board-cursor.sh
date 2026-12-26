#!/usr/bin/env bash
# board-cursor.sh — shared, flock-guarded, atomic cursor read/advance helper
# for the tracker event-board pusher (tracker-event-board-pusher, Phase B2 of
# the tracker-decoupling programme, Track B).
#
# Cursor state is a flat file beside the outbox it tracks, not a database
# row (design.md Decision 2): fleetd's SQLite store is fleetd-process-only,
# and outbox-drain.sh must produce identical results with fleetd not running
# at all.
#
# File shape: {FLEET_PIPELINE_LOG_DIR}/.{TID}-cursor-{BOARD_ID}.json holding
# {"tid", "board_id", "seq", "updated_at"}, plus a matching
# .{TID}-cursor-{BOARD_ID}.lock flock file.
#
# With FLEET_CONTROL_STATE_DIR set to an absolute path (control-state-split)
# the cursor and its lock are in that directory, and the outbox and its
# origin sidecar stay in the log dir. Unset, nothing here changes. A cursor
# that an earlier version left beside the outbox (a "legacy" cursor) is the
# start point of a board that has no cursor in the control directory yet:
# see _board_cursor_legacy.
#
# Locking is deliberately explicit and separate from the read/write
# functions below: board_cursor_get/board_cursor_advance never lock
# internally. A caller sequencing "read cursor -> apply driver -> write
# cursor" for one outbox entry acquires board_cursor_lock first and holds it
# across the driver invocation too (design.md Decision 2's "held across the
# driver's own apply call, one outbox entry at a time"). Locking inside
# get/advance themselves would either not span the driver call (defeating
# the point) or self-deadlock a caller (pusher.py) that already holds its
# own flock on the same file and then shells out to this script's get/
# advance CLI subcommands.
#
# Locking style is **blocking** (flock -w "${EVENTS_LOCK_TIMEOUT_SECS:-30}"),
# matching lib/events.sh's convention exactly — explicitly NOT flow.sh's
# non-blocking `flock -n -E 42` style (design.md Decision 2, "Locking,
# disambiguated"): a racing pusher cycle or exit-time drain waits for the
# lock rather than erroring out, then proceeds from whatever cursor value
# the winner left behind — the only choice consistent with "exactly one
# advances the cursor past any given entry, neither double-dispatches".
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active. Repo convention (see
# events.sh's identical note).
#
# set -eo pipefail only when executed directly, never when sourced — this is
# a sourceable library, same convention as events.sh.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  set -eo pipefail
fi

_BC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The cursor dir is the outbox's dir, resolved by lib/log-dir.sh
# (state-root-anchor): an absolute FLEET_PIPELINE_LOG_DIR, else the
# $REPOS_ROOT/.ticket-auto/log-dir anchor, else (legacy, with a warning)
# ./logs, or rc 13 under STATE_ROOT_STRICT=true. A stale lib copy without
# log-dir.sh keeps the old ${FLEET_PIPELINE_LOG_DIR:-./logs}.
declare -f ticket_log_dir_or_legacy_set >/dev/null 2>&1 ||
  source "$_BC_LIB_DIR/log-dir.sh" 2>/dev/null || true

# _board_cursor_resolve — sets _BC_DIR in the calling shell (no subshell, so
# the legacy warning prints once per shell); rc 13 when the dir is
# unresolvable in strict mode. Every public function calls it first and
# returns 13 on failure, before it creates anything; the path helpers below
# read _BC_DIR and are only valid after that call.
#
# _BC_DIR is the outbox's directory. _BC_CURSOR_DIR is the directory of the
# cursor and its lock: the same one, unless FLEET_CONTROL_STATE_DIR is set
# (_BC_SPLIT=1). A control setting that is set and not absolute is refused
# (rc 13, one stderr line that names the setting and never its value): a
# fallback to the log dir would give the board two cursors.
_board_cursor_resolve() {
  _BC_DIR=""
  _BC_CURSOR_DIR=""
  _BC_SPLIT=0
  if declare -f ticket_log_dir_or_legacy_set >/dev/null 2>&1; then
    ticket_log_dir_or_legacy_set || return 13
    _BC_DIR="$TICKET_LOG_DIR_RESOLVED"
  else
    _BC_DIR="${FLEET_PIPELINE_LOG_DIR:-./logs}"
  fi
  _BC_CURSOR_DIR="$_BC_DIR"
  local control="${FLEET_CONTROL_STATE_DIR:-}"
  [ -n "$control" ] || return 0
  case "$control" in
  /*) ;;
  *)
    echo "board-cursor.sh: FLEET_CONTROL_STATE_DIR is not an absolute path; no cursor is read or written" >&2
    return 13
    ;;
  esac
  while [ "$control" != "/" ] && [ "${control%/}" != "$control" ]; do control="${control%/}"; done
  _BC_CURSOR_DIR="$control"
  _BC_SPLIT=1
  return 0
}

_board_cursor_dir() {
  printf '%s\n' "$_BC_DIR"
}

_board_cursor_file() {
  echo "${_BC_CURSOR_DIR}/.${1}-cursor-${2}.json"
}

_board_cursor_lock_file() {
  echo "${_BC_CURSOR_DIR}/.${1}-cursor-${2}.lock"
}

# The cursor directory is made when absent, but never the control directory:
# fleetd makes that one (mode 0700) and a missing one is a configuration
# error, not something a drain repairs.
_board_cursor_mkdir() {
  [ "${_BC_SPLIT:-0}" = 1 ] && return 0
  mkdir -p "$_BC_CURSOR_DIR" 2>/dev/null || true
}

# _board_cursor_outbox_tail <tid> — the highest seq in the outbox, 0 when
# there is none.
_board_cursor_outbox_tail() {
  local outbox="${_BC_DIR}/${1}-outbox.jsonl" tail=0
  if [ -f "$outbox" ]; then
    tail=$(jq -Rn '[inputs | fromjson? | objects | .seq | numbers] | max // 0' \
      "$outbox" 2>/dev/null) || tail=0
    [[ "$tail" =~ ^[0-9]+$ ]] || tail=0
  fi
  echo "$tail"
}

# _board_cursor_legacy <tid> <board_id> <seq|attempts>
#
# The value of a cursor an earlier version (or a command run without the
# control setting) left beside the outbox. Only read in the split layout, and
# only by a caller that found no cursor in the control directory: the board
# then starts where the legacy cursor stands, never at the origin sidecar or
# the outbox tail, so nothing already projected is projected again and
# nothing is skipped. board_cursor_adopt (which both drains call under the
# lock) writes that position as the control cursor; from then on the legacy
# file is never read again, whatever is written to it later. It is left
# where it is: a command run without the setting keeps its own position.
#
# The file is in a directory a worker can write, so it is read as data: a
# symbolic link, anything that is not a regular file, and a file over 4096
# bytes are refused (rc 2, one stderr line); a seq above the outbox tail is
# cut to the tail; text that is not a cursor reads as 0, which is what the
# same file gave before the move. Only the last path component is checked.
#
# rc 0 and the value on stdout; rc 1 no legacy cursor; rc 2 refused.
_board_cursor_legacy() {
  local tid="$1" board_id="$2" field="$3" file size value tail
  [ "${_BC_SPLIT:-0}" = 1 ] || return 1
  [ "$_BC_CURSOR_DIR" != "$_BC_DIR" ] || return 1
  file="${_BC_DIR}/.${tid}-cursor-${board_id}.json"
  if [ -L "$file" ]; then
    echo "board-cursor.sh: legacy cursor refused (symlink): ${file}" >&2
    return 2
  fi
  [ -e "$file" ] || return 1
  if [ ! -f "$file" ]; then
    echo "board-cursor.sh: legacy cursor refused (not a regular file): ${file}" >&2
    return 2
  fi
  size=$(wc -c <"$file" 2>/dev/null) || size=""
  size="${size//[[:space:]]/}"
  if ! [[ "$size" =~ ^[0-9]+$ ]] || [ "$size" -gt 4096 ]; then
    echo "board-cursor.sh: legacy cursor refused (oversize or unreadable): ${file}" >&2
    return 2
  fi
  case "$field" in
  seq)
    value=$(jq -r '.seq // 0' "$file" 2>/dev/null) || value=0
    [[ "$value" =~ ^[0-9]+$ ]] || value=0
    tail=$(_board_cursor_outbox_tail "$tid")
    [ "$value" -gt "$tail" ] && value="$tail"
    ;;
  *)
    value=$(jq -r '.attempts // 0' "$file" 2>/dev/null) || value=0
    [[ "$value" =~ ^[0-9]+$ ]] || value=0
    ;;
  esac
  echo "$value"
  return 0
}

# board_cursor_lock <tid> <board_id>
#
# Opens and blocking-flocks the lock file for (tid, board_id) on FD 8 in the
# CALLING shell — this only works because board-cursor.sh is sourced, not
# subshelled, so `exec 8>...` here persists in the caller's own shell after
# this function returns. FD 8 is fixed and distinct from events.sh's FD 7
# and flow.sh's FD 9, so a caller sourcing more than one of these libraries
# never collides. Must be paired with board_cursor_unlock.
#
# Exit codes: 0 locked, 1 failed to open the lock file or lock timeout, 2
# usage error.
board_cursor_lock() {
  local tid="$1" board_id="$2"
  if [ -z "$tid" ] || [ -z "$board_id" ]; then
    echo "board_cursor_lock: TID and BOARD_ID are required" >&2
    return 2
  fi
  _board_cursor_resolve || return 13
  local lock_file
  _board_cursor_mkdir
  lock_file=$(_board_cursor_lock_file "$tid" "$board_id")
  exec 8>"$lock_file" || {
    echo "board_cursor_lock: failed to open lock file ${lock_file}" >&2
    return 1
  }
  if ! flock -w "${EVENTS_LOCK_TIMEOUT_SECS:-30}" 8; then
    echo "board_cursor_lock: lock timeout acquiring cursor lock for ${tid}/${board_id}" >&2
    exec 8>&-
    return 1
  fi
  return 0
}

# board_cursor_unlock — releases the lock acquired by board_cursor_lock.
board_cursor_unlock() {
  # The group scopes 2>/dev/null to the close. A bare `exec 8>&- 2>/dev/null`
  # would also redirect the caller shell's own stderr to /dev/null for good.
  { exec 8>&-; } 2>/dev/null || true
  return 0
}

# _board_cursor_start <tid>
#
# Start point for a board with no cursor file yet (board-cursor-first-drain,
# review ARCH-9). "Never drained" and "brand new" look the same from the
# cursor, so the outbox's origin sidecar (written by events.sh's emit_event
# before a new outbox's first record) decides:
#   sidecar present -> its origin_seq (0 for a new outbox, so seq 1 projects)
#   no sidecar      -> the outbox tail: a legacy outbox no emit has touched
#                      since the upgrade; every record in it was already
#                      applied by the old direct Linear path.
# Read order is load-bearing: tail first, sidecar second. emit_event writes
# the sidecar before it appends, so if the tail read saw a new record, the
# sidecar read sees the sidecar, and the result is below that record.
_board_cursor_start() {
  local tid="$1" dir outbox origin tail=0 seq
  dir=$(_board_cursor_dir)
  outbox="${dir}/${tid}-outbox.jsonl"
  origin="${dir}/.${tid}-outbox-origin.json"
  if [ -f "$outbox" ]; then
    tail=$(jq -Rn '[inputs | fromjson? | objects | .seq | numbers] | max // 0' \
      "$outbox" 2>/dev/null) || tail=0
    [[ "$tail" =~ ^[0-9]+$ ]] || tail=0
  fi
  if [ -f "$origin" ]; then
    seq=$(jq -r '.origin_seq' "$origin" 2>/dev/null) || seq=""
    if [[ "$seq" =~ ^[0-9]+$ ]]; then
      echo "$seq"
      return 0
    fi
  fi
  echo "$tail"
}

# board_cursor_get <tid> <board_id>
#
# Echoes the persisted seq. With no cursor file, echoes _board_cursor_start
# (the origin sidecar, else the outbox tail) and writes nothing; the first
# board_cursor_advance or board_cursor_note_failure persists it. In the
# split layout a legacy cursor beside the outbox comes before that start
# point (_board_cursor_legacy); a legacy cursor that is refused is rc 1 with
# nothing on stdout, never a start from the origin or the tail. A cursor file
# that is there and holds no whole-number seq is rc 1 too. A cursor above an
# outbox tail of at least 1 (the outbox was started again) reads as that same
# start point, cut to the tail. Does
# NOT lock — a caller needing a consistent read-modify-write sequence must
# hold board_cursor_lock across this call and the matching
# board_cursor_advance (and, per design.md, across the driver invocation in
# between).
board_cursor_get() {
  local tid="$1" board_id="$2"
  if [ -z "$tid" ] || [ -z "$board_id" ]; then
    echo "board_cursor_get: TID and BOARD_ID are required" >&2
    return 2
  fi
  _board_cursor_resolve || return 13
  local file
  file=$(_board_cursor_file "$tid" "$board_id")
  [ -f "$file" ] || {
    local _legacy _legacy_rc=0
    _legacy=$(_board_cursor_legacy "$tid" "$board_id" seq) || _legacy_rc=$?
    case "$_legacy_rc" in
    0)
      echo "$_legacy"
      return 0
      ;;
    2) return 1 ;;
    esac
    _board_cursor_start "$tid"
    return 0
  }
  # A cursor file that holds no cursor (empty or cut short by a crash or a
  # full disk) is a failed read, never seq 0: 0 means "apply the whole
  # outbox again".
  local seq tail start
  seq=$(jq -r 'if type == "object" and (.seq | type) == "number" then .seq else empty end' \
    "$file" 2>/dev/null) || seq=""
  [[ "$seq" =~ ^[0-9]+$ ]] || {
    echo "board_cursor_get: ${file} holds no cursor; nothing is read from it (repair or remove the file)" >&2
    return 1
  }
  # A cursor above the outbox tail: the outbox was removed and started again
  # at seq 1, so nothing in it would ever be above the old cursor. The board
  # then starts as one with no cursor does, never above the tail. Only a
  # tail that was read and is at least 1 counts: no outbox, an empty one and
  # one that cannot be read keep the cursor.
  tail=$(_board_cursor_outbox_tail "$tid")
  if [ "$tail" -ge 1 ] && [ "$seq" -gt "$tail" ]; then
    start=$(_board_cursor_start "$tid")
    [[ "$start" =~ ^[0-9]+$ ]] || start="$tail"
    [ "$start" -gt "$tail" ] && start="$tail"
    seq="$start"
  fi
  echo "$seq"
}

# board_cursor_adopt <tid> <board_id>
#
# Split layout only, and a no-op (rc 0) everywhere else: when the board has
# no cursor in the control directory and a legacy cursor is beside the
# outbox, writes the legacy position (seq, cut to the outbox tail, and
# attempts) as the control cursor. The caller holds board_cursor_lock, as
# for board_cursor_advance; both drains call it right after they take the
# lock, so the position is fixed once and a later change of the legacy file
# or of the outbox tail cannot move it.
#
# rc 0 adopted or nothing to adopt, 1 the legacy cursor was refused or the
# write failed, 2 usage, 13 unresolvable.
board_cursor_adopt() {
  local tid="$1" board_id="$2"
  if [ -z "$tid" ] || [ -z "$board_id" ]; then
    echo "board_cursor_adopt: TID and BOARD_ID are required" >&2
    return 2
  fi
  _board_cursor_resolve || return 13
  [ "${_BC_SPLIT:-0}" = 1 ] || return 0
  local file tmp seq attempts rc=0
  file=$(_board_cursor_file "$tid" "$board_id")
  [ -f "$file" ] && return 0
  seq=$(_board_cursor_legacy "$tid" "$board_id" seq) || rc=$?
  case "$rc" in
  0) ;;
  1) return 0 ;;
  *) return 1 ;;
  esac
  attempts=$(_board_cursor_legacy "$tid" "$board_id" attempts 2>/dev/null) || attempts=0
  tmp="${file}.tmp.$$"
  jq -nc \
    --arg tid "$tid" \
    --arg board_id "$board_id" \
    --argjson seq "$seq" \
    --argjson attempts "$attempts" \
    --arg updated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{tid: $tid, board_id: $board_id, seq: $seq, attempts: $attempts, updated_at: $updated_at}' >"$tmp" 2>/dev/null || {
    echo "board_cursor_adopt: failed to write the control cursor for ${tid}/${board_id}" >&2
    rm -f "$tmp" 2>/dev/null || true
    return 1
  }
  mv "$tmp" "$file" || {
    echo "board_cursor_adopt: mv failed for ${file}" >&2
    rm -f "$tmp" 2>/dev/null || true
    return 1
  }
  echo "board-cursor.sh: ${tid}/${board_id} starts at the cursor left beside the outbox (seq ${seq})" >&2
  return 0
}

# board_cursor_get_attempts <tid> <board_id>
#
# Echoes the persisted consecutive-failure count for the entry the cursor
# is currently blocked on (0 if never written or the cursor has never
# failed) — tracker-flow-projection-cutover's dead-letter mechanism.
# Does NOT lock — same contract as board_cursor_get.
board_cursor_get_attempts() {
  local tid="$1" board_id="$2"
  if [ -z "$tid" ] || [ -z "$board_id" ]; then
    echo "board_cursor_get_attempts: TID and BOARD_ID are required" >&2
    return 2
  fi
  _board_cursor_resolve || return 13
  local file
  file=$(_board_cursor_file "$tid" "$board_id")
  [ -f "$file" ] || {
    local _legacy
    if _legacy=$(_board_cursor_legacy "$tid" "$board_id" attempts 2>/dev/null); then
      echo "$_legacy"
      return 0
    fi
    echo 0
    return 0
  }
  local attempts
  attempts=$(jq -r '.attempts // 0' "$file" 2>/dev/null) || attempts=0
  [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
  echo "$attempts"
}

# board_cursor_advance <tid> <board_id> <new_seq>
#
# Atomically persists new_seq as the cursor position, resetting `attempts`
# to 0 — a successful dispatch always clears the failure streak, whether it
# followed prior failures on this same entry or not. Write to a
# process-unique tmp file (never sharing the live cursor's name), then `mv`
# into place — same directory, same filesystem, atomic on every filesystem
# this pipeline runs on. A crash between the tmp write and the mv leaves the
# previous cursor value intact and readable; the tmp file is never mistaken
# for the live cursor.
#
# Does NOT lock — same contract as board_cursor_get.
board_cursor_advance() {
  local tid="$1" board_id="$2" new_seq="$3"
  if [ -z "$tid" ] || [ -z "$board_id" ] || [ -z "$new_seq" ]; then
    echo "board_cursor_advance: TID, BOARD_ID and NEW_SEQ are required" >&2
    return 2
  fi
  [[ "$new_seq" =~ ^[0-9]+$ ]] || {
    echo "board_cursor_advance: NEW_SEQ must be a non-negative integer: ${new_seq}" >&2
    return 2
  }
  _board_cursor_resolve || return 13
  local file tmp
  _board_cursor_mkdir
  file=$(_board_cursor_file "$tid" "$board_id")
  tmp="${file}.tmp.$$"
  jq -nc \
    --arg tid "$tid" \
    --arg board_id "$board_id" \
    --argjson seq "$new_seq" \
    --arg updated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{tid: $tid, board_id: $board_id, seq: $seq, attempts: 0, updated_at: $updated_at}' >"$tmp" || {
    echo "board_cursor_advance: failed to build cursor JSON for ${tid}/${board_id}" >&2
    rm -f "$tmp" 2>/dev/null || true
    return 1
  }
  mv "$tmp" "$file" || {
    echo "board_cursor_advance: mv failed for ${file}" >&2
    rm -f "$tmp" 2>/dev/null || true
    return 1
  }
  return 0
}

# board_cursor_note_failure <tid> <board_id>
#
# Increments `attempts` by one, leaving `seq` unchanged — the cursor stays
# blocked on the same entry, one more failed dispatch recorded against it.
# Same atomic tmp+mv write as board_cursor_advance. Does NOT lock — a
# caller sequencing "read cursor -> apply driver -> write cursor" holds
# board_cursor_lock across this call too, same contract as board_cursor_get.
# The shortest time between two counted attempts in the split layout. A
# constant, not a setting: FLEET_BOARD_MAX_ATTEMPTS is the one knob.
_BOARD_CURSOR_ATTEMPT_MIN_SECS=300

board_cursor_note_failure() {
  local tid="$1" board_id="$2"
  if [ -z "$tid" ] || [ -z "$board_id" ]; then
    echo "board_cursor_note_failure: TID and BOARD_ID are required" >&2
    return 2
  fi
  _board_cursor_resolve || return 13
  local current_seq current_attempts
  current_seq=$(board_cursor_get "$tid" "$board_id") || return 13
  current_attempts=$(board_cursor_get_attempts "$tid" "$board_id") || return 13
  local file tmp now last
  _board_cursor_mkdir
  file=$(_board_cursor_file "$tid" "$board_id")
  now=$(date -u +%s)
  # Split layout: at most one counted attempt per
  # _BOARD_CURSOR_ATTEMPT_MIN_SECS for a (ticket, board). The pusher runs
  # every 45 seconds there and once more at each worker exit, so counting
  # every failed pass would reach the dead-letter cap after a few minutes
  # of a tracker outage. With this the tolerated outage is what it is
  # without the setting (the cap times 300 seconds). A stamp in the future
  # (a clock set back) counts, so a bad stamp never stops the count.
  if [ "${_BC_SPLIT:-0}" = 1 ] && [ "$current_attempts" -ge 1 ] && [ -f "$file" ]; then
    last=$(jq -r '.failed_at // empty' "$file" 2>/dev/null) || last=""
    if [[ "$last" =~ ^[0-9]+$ ]] && [ "$last" -le "$now" ] &&
      [ $((now - last)) -lt "$_BOARD_CURSOR_ATTEMPT_MIN_SECS" ]; then
      return 0
    fi
  fi
  local stamp='{}'
  [ "${_BC_SPLIT:-0}" = 1 ] && stamp="{\"failed_at\": ${now}}"
  tmp="${file}.tmp.$$"
  jq -nc \
    --arg tid "$tid" \
    --arg board_id "$board_id" \
    --argjson seq "$current_seq" \
    --argjson attempts "$((current_attempts + 1))" \
    --arg updated_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson stamp "$stamp" \
    '{tid: $tid, board_id: $board_id, seq: $seq, attempts: $attempts, updated_at: $updated_at} + $stamp' >"$tmp" || {
    echo "board_cursor_note_failure: failed to build cursor JSON for ${tid}/${board_id}" >&2
    rm -f "$tmp" 2>/dev/null || true
    return 1
  }
  mv "$tmp" "$file" || {
    echo "board_cursor_note_failure: mv failed for ${file}" >&2
    rm -f "$tmp" 2>/dev/null || true
    return 1
  }
  return 0
}

# ── CLI entrypoint ────────────────────────────────────────────────────────
# Lets outbox-drain.sh and fleetd's Python pusher (via subprocess) call
# get/advance/adopt identically. lock/unlock are deliberately NOT exposed via the
# CLI — a lock acquired inside a subprocess is released the instant that
# subprocess exits, which cannot span the "read -> apply driver -> write"
# sequence this script exists to protect. A bash caller sources this file
# directly and calls board_cursor_lock in its own shell; pusher.py takes its
# own OS-level flock (fcntl.flock) on the identical lock-file path
# in-process, which correctly excludes bash callers too, because flock
# contention is per-inode, not per-process — see design.md Decision 2.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
  get)
    shift
    board_cursor_get "$@"
    ;;
  advance)
    shift
    board_cursor_advance "$@"
    ;;
  get-attempts)
    shift
    board_cursor_get_attempts "$@"
    ;;
  note-failure)
    shift
    board_cursor_note_failure "$@"
    ;;
  adopt)
    shift
    board_cursor_adopt "$@"
    ;;
  *)
    echo "Usage: board-cursor.sh {get|advance|get-attempts|note-failure|adopt} <TID> <BOARD_ID> [NEW_SEQ]" >&2
    exit 1
    ;;
  esac
fi
