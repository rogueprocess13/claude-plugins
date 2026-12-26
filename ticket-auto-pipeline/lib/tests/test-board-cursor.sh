#!/usr/bin/env bash
# test-board-cursor.sh — unit tests for lib/board-cursor.sh
# (tracker-event-board-pusher, Phase B2 Section 1)
# Usage: bash test-board-cursor.sh [test_name_filter]
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
BC="$LIB_DIR/board-cursor.sh"

source "$BC"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  set +e
  "$@"
  local rc=$?
  set -e
  if [ $rc -eq 0 ]; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name  (exit $rc)"
    ((FAIL++)) || true
  fi
}

_ws=""

_setup() {
  _ws=$(mktemp -d)
  export FLEET_PIPELINE_LOG_DIR="$_ws"
}

_teardown() {
  board_cursor_unlock 2>/dev/null || true
  rm -rf "$_ws" 2>/dev/null || true
  unset FLEET_PIPELINE_LOG_DIR
}

# ── 1.3 sequential single-writer advancement persists correctly ────────────
test_sequential_advancement_persists() {
  _setup
  board_cursor_lock T-1 linear
  board_cursor_advance T-1 linear 1
  board_cursor_unlock
  board_cursor_lock T-1 linear
  board_cursor_advance T-1 linear 2
  board_cursor_unlock
  local got
  got=$(board_cursor_get T-1 linear)
  _teardown
  [ "$got" = "2" ]
}

# ── 1.4 concurrent same-(tid,board) advancement serializes, no lost update ──
test_concurrent_same_pair_serializes() {
  _setup
  local i pids=()
  for i in $(seq 1 10); do
    (
      source "$BC"
      board_cursor_lock T-2 linear
      local cur
      cur=$(board_cursor_get T-2 linear)
      # A small window to make a real race likely if locking is broken.
      sleep 0.02
      board_cursor_advance T-2 linear "$((cur + 1))"
      board_cursor_unlock
    ) &
    pids+=($!)
  done
  for p in "${pids[@]}"; do wait "$p"; done
  local final
  final=$(board_cursor_get T-2 linear)
  _teardown
  [ "$final" -eq 10 ]
}

# ── 1.5 concurrent different-board advancement does not block/interfere ────
test_concurrent_different_boards_independent() {
  _setup
  board_cursor_lock T-3 linear
  board_cursor_advance T-3 linear 5
  # A separate board for the same ticket must be independently lockable
  # while the linear lock above is still held — proves the lock is scoped
  # per (tid, board_id), not per ticket.
  (
    source "$BC"
    board_cursor_lock T-3 jsonl-audit
    board_cursor_advance T-3 jsonl-audit 7
    board_cursor_unlock
  )
  board_cursor_unlock
  local a b
  a=$(board_cursor_get T-3 linear)
  b=$(board_cursor_get T-3 jsonl-audit)
  _teardown
  [ "$a" -eq 5 ] && [ "$b" -eq 7 ]
}

# ── 1.6 reading a never-written cursor returns seq 0 ────────────────────────
test_unwritten_cursor_returns_zero() {
  _setup
  local got
  got=$(board_cursor_get T-4 linear)
  _teardown
  [ "$got" = "0" ]
}

# ── 1.7 crash mid-write (kill between tmp write and mv) leaves the previous
# cursor value intact and readable — the tmp file is never mistaken for the
# live cursor. ────────────────────────────────────────────────────────────
test_crash_mid_write_leaves_previous_value() {
  _setup
  board_cursor_lock T-5 linear
  board_cursor_advance T-5 linear 3
  board_cursor_unlock

  # Simulate a crash mid-write: write a tmp file directly (as
  # board_cursor_advance would, just before its `mv`) and never move it
  # into place.
  local cursor_file="$_ws/.T-5-cursor-linear.json"
  local tmp="${cursor_file}.tmp.99999"
  echo '{"tid":"T-5","board_id":"linear","seq":999,"updated_at":"bogus"}' >"$tmp"

  local got
  got=$(board_cursor_get T-5 linear)
  local tmp_survives=false
  [ -f "$tmp" ] && tmp_survives=true
  rm -f "$tmp"
  _teardown
  [ "$got" = "3" ] && $tmp_survives
}

# ── tracker-flow-projection-cutover: attempts counter ───────────────────────
test_unwritten_cursor_attempts_is_zero() {
  _setup
  local got
  got=$(board_cursor_get_attempts T-6 linear)
  _teardown
  [ "$got" = "0" ]
}

test_note_failure_increments_attempts_leaves_seq() {
  _setup
  board_cursor_advance T-6 linear 5
  board_cursor_note_failure T-6 linear
  board_cursor_note_failure T-6 linear
  local attempts seq
  attempts=$(board_cursor_get_attempts T-6 linear)
  seq=$(board_cursor_get T-6 linear)
  _teardown
  [ "$attempts" = "2" ] && [ "$seq" = "5" ]
}

test_advance_resets_attempts() {
  _setup
  board_cursor_advance T-6 linear 5
  board_cursor_note_failure T-6 linear
  board_cursor_note_failure T-6 linear
  board_cursor_advance T-6 linear 6
  local attempts
  attempts=$(board_cursor_get_attempts T-6 linear)
  _teardown
  [ "$attempts" = "0" ]
}

_run "1.3 sequential single-writer advancement persists" test_sequential_advancement_persists
_run "1.4 concurrent same-pair advancement serializes, no lost update" test_concurrent_same_pair_serializes
_run "1.5 concurrent different-board advancement is independent" test_concurrent_different_boards_independent
_run "1.6 unwritten cursor returns seq 0" test_unwritten_cursor_returns_zero
_run "1.7 crash mid-write leaves previous cursor value intact" test_crash_mid_write_leaves_previous_value
_run "1.8 unwritten cursor attempts is 0" test_unwritten_cursor_attempts_is_zero
_run "1.9 note_failure increments attempts, leaves seq" test_note_failure_increments_attempts_leaves_seq
_run "1.10 advance resets attempts" test_advance_resets_attempts

# board_cursor_unlock must not redirect the caller shell's own stderr: a bare
# `exec 8>&- 2>/dev/null` sends every later stderr write to /dev/null.
test_unlock_keeps_caller_stderr() {
  local err
  err=$(bash -c 'source "$1"; board_cursor_unlock; echo stderr-alive >&2' _ "$BC" 2>&1 >/dev/null)
  [ "$err" = "stderr-alive" ]
}
_run "1.11 unlock keeps the caller's stderr" test_unlock_keeps_caller_stderr

# ── missing-cursor start point (board-cursor-first-drain, review ARCH-9) ────
_seed_outbox_n() {
  local tid="$1" n="$2" i
  for i in $(seq 1 "$n"); do
    printf '{"seq":%d,"tid":"%s","event":"gate-held","data":{}}\n' "$i" "$tid" \
      >>"$_ws/${tid}-outbox.jsonl"
  done
}
_seed_origin() {
  printf '{"tid":"%s","origin_seq":%d,"created_at":"x","kind":"%s"}' "$1" "$2" "$3" \
    >"$_ws/.${1}-outbox-origin.json"
}

test_start_no_outbox_is_zero() {
  _setup
  local got
  got=$(board_cursor_get T-S1 linear)
  _teardown
  [ "$got" = "0" ]
}

test_start_sidecar_wins_over_tail() {
  _setup
  _seed_outbox_n T-S2 5
  _seed_origin T-S2 3 legacy
  local got
  got=$(board_cursor_get T-S2 linear)
  _teardown
  [ "$got" = "3" ]
}

test_start_no_sidecar_is_tail() {
  _setup
  _seed_outbox_n T-S3 5
  printf '{"seq":9,"tid' >>"$_ws/T-S3-outbox.jsonl" # torn line ignored
  local got
  got=$(board_cursor_get T-S3 linear)
  _teardown
  [ "$got" = "5" ]
}

test_start_cursor_file_wins() {
  _setup
  _seed_outbox_n T-S4 5
  _seed_origin T-S4 4 legacy
  board_cursor_advance T-S4 linear 2
  local got
  got=$(board_cursor_get T-S4 linear)
  _teardown
  [ "$got" = "2" ]
}

test_start_get_writes_no_file() {
  _setup
  _seed_outbox_n T-S5 3
  board_cursor_get T-S5 linear >/dev/null
  local rc=0
  [ ! -e "$_ws/.T-S5-cursor-linear.json" ] || rc=1
  _teardown
  return $rc
}

test_start_note_failure_on_legacy_seeds_tail() {
  _setup
  _seed_outbox_n T-S6 4
  board_cursor_note_failure T-S6 linear
  local got
  got=$(jq -c '[.seq, .attempts]' "$_ws/.T-S6-cursor-linear.json")
  _teardown
  [ "$got" = "[4,1]" ]
}

# emit_event writes the sidecar, then appends. A get that runs between the
# two, or after both, must return a start below the new record's seq.
test_start_race_with_emit_never_skips_new_record() {
  local i got bad=0
  for i in $(seq 1 20); do
    _setup
    _seed_outbox_n T-R 5
    (
      source "$LIB_DIR/events.sh"
      EVENTS_TEST_PAUSE_AFTER_ORIGIN=0.2 emit_event T-R gate-held '{}' >/dev/null 2>&1
    ) &
    local pid=$!
    sleep "0.$((i % 3))"
    got=$(board_cursor_get T-R linear)
    [ "$got" -lt 6 ] 2>/dev/null || bad=1
    wait "$pid"
    got=$(board_cursor_get T-R linear)
    [ "$got" -lt 6 ] 2>/dev/null || bad=1
    _teardown
  done
  [ "$bad" -eq 0 ]
}

# ── A cursor above a new outbox: the outbox was removed and started again
#    at seq 1 (emit_event resets the origin sidecar to 0 for that), so the
#    board starts again at the origin and the new records project. ──────────
test_cursor_above_a_new_outbox_restarts_at_the_origin() {
  _setup
  _seed_outbox_n T-R1 1
  _seed_origin T-R1 0 new
  board_cursor_advance T-R1 linear 12
  local got
  got=$(board_cursor_get T-R1 linear)
  _teardown
  [ "$got" = "0" ]
}

test_cursor_above_a_new_outbox_without_origin_is_the_tail() {
  _setup
  _seed_outbox_n T-R2 2
  board_cursor_advance T-R2 linear 12
  local got
  got=$(board_cursor_get T-R2 linear)
  _teardown
  [ "$got" = "2" ]
}

# A tail that cannot be read, an empty outbox and no outbox keep the cursor:
# a failed read never restarts a board.
test_cursor_is_kept_when_the_tail_is_not_known() {
  _setup
  local rc=0 got
  _seed_origin T-R3 0 new
  board_cursor_advance T-R3 linear 12
  got=$(board_cursor_get T-R3 linear)
  [ "$got" = "12" ] || rc=1
  : >"$_ws/T-R3-outbox.jsonl"
  got=$(board_cursor_get T-R3 linear)
  [ "$got" = "12" ] || rc=1
  printf 'not json\n{"seq":"x"}\n' >"$_ws/T-R3-outbox.jsonl"
  got=$(board_cursor_get T-R3 linear)
  [ "$got" = "12" ] || rc=1
  rm -f "$_ws/T-R3-outbox.jsonl"
  mkdir "$_ws/T-R3-outbox.jsonl"
  got=$(board_cursor_get T-R3 linear)
  [ "$got" = "12" ] || rc=1
  _teardown
  return $rc
}

test_cursor_at_or_below_the_tail_is_itself() {
  _setup
  local rc=0 got
  _seed_outbox_n T-R4 5
  _seed_origin T-R4 0 new
  board_cursor_advance T-R4 linear 5
  got=$(board_cursor_get T-R4 linear)
  [ "$got" = "5" ] || rc=1
  board_cursor_advance T-R4 linear 3
  got=$(board_cursor_get T-R4 linear)
  [ "$got" = "3" ] || rc=1
  _teardown
  return $rc
}

_run "start: no outbox, no cursor -> 0" test_start_no_outbox_is_zero
_run "start: sidecar origin 3 wins over outbox tail 5" test_start_sidecar_wins_over_tail
_run "start: no sidecar -> outbox tail (legacy, torn line ignored)" test_start_no_sidecar_is_tail
_run "start: an existing cursor file wins over the sidecar" test_start_cursor_file_wins
_run "start: get writes no cursor file" test_start_get_writes_no_file
_run "start: note_failure on a legacy ticket seeds seq = tail" test_start_note_failure_on_legacy_seeds_tail
_run "start: get racing an emit never skips the new record (20 runs)" test_start_race_with_emit_never_skips_new_record
_run "restart: a cursor above a new outbox starts again at the origin" test_cursor_above_a_new_outbox_restarts_at_the_origin
_run "restart: with no origin sidecar the start is the tail" test_cursor_above_a_new_outbox_without_origin_is_the_tail
_run "restart: a tail that is not known keeps the cursor" test_cursor_is_kept_when_the_tail_is_not_known
_run "restart: a cursor at or below the tail is itself" test_cursor_at_or_below_the_tail_is_itself

# A cursor file that is there and holds no cursor is a failed read, never
# seq 0: 0 means "apply the whole outbox again".
test_cursor_file_without_a_cursor_fails() {
  _setup
  _seed_outbox_n T-U1 5
  local text got rc bad=0 f="$_ws/.T-U1-cursor-linear.json"
  for text in '' 'not json' '[]' '{}' '{"seq":"x"}' '{"seq":null}'; do
    printf '%s' "$text" >"$f"
    rc=0
    got=$(board_cursor_get T-U1 linear 2>/dev/null) || rc=$?
    if [ "$rc" -eq 0 ] || [ -n "$got" ]; then
      bad=1
      echo "  cursor text '$text': rc=$rc stdout='$got'"
    fi
  done
  printf '{"tid":"T-U1","board_id":"linear","seq":0,"attempts":0}' >"$f"
  got=$(board_cursor_get T-U1 linear) || bad=1
  [ "$got" = "0" ] || bad=1
  _teardown
  [ "$bad" -eq 0 ]
}
_run "a cursor file that holds no cursor is a failed read, not seq 0" test_cursor_file_without_a_cursor_fails

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
