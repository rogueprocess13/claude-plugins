#!/usr/bin/env bash
# test-board-cursor-control.sh — the board cursor and the outbox drain with
# FLEET_CONTROL_STATE_DIR (control-state-split, slice 7).
#
# Unset: everything is where it was. Set: the cursor and its lock are in the
# control directory, a cursor left beside the outbox is the start point of a
# board with no control cursor, and the drain does nothing inside a fleetd
# worker.
#
# Usage: bash test-board-cursor-control.sh [test_name_filter]
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
DRAIN="$LIB_DIR/../skills/ticket-flow/outbox-drain.sh"
FASTFORWARD="$LIB_DIR/../skills/ticket-flow/board-cursor-fastforward.sh"
EV="$LIB_DIR/events.sh"
BC="$LIB_DIR/board-cursor.sh"
FIXTURE_DRIVERS="$TEST_DIR/fixtures/board-drivers"
# A driver that records every apply call (not one line per seq), so a
# replay shows as a repeated seq.
BOARD="apply-log"
FILTER="${1:-}"

source "$DRAIN"
source "$EV"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]]; then
    return 0
  fi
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

_ws="" _logs="" _ctl="" _xch=""

_clean_env() {
  unset FLEET_PIPELINE_LOG_DIR FLEET_BOARD_DRIVERS FLEET_GENERATION \
    FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR \
    FLEET_WORKER_PID OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE REPOS_ROOT \
    STATE_ROOT_STRICT APPLY_LOG_FAIL FLEET_BOARD_MAX_ATTEMPTS
}

# _setup [split] — a sandbox; with `split` the control and exchange settings
# are set as fleetd sets them.
_setup() {
  _clean_env
  _ws=$(mktemp -d)
  _logs="$_ws/logs" _ctl="$_ws/ctl" _xch="$_ws/xch"
  mkdir -p "$_logs"
  export FLEET_PIPELINE_LOG_DIR="$_logs"
  export FLEET_BOARD_DRIVERS="$BOARD"
  export OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE="$FIXTURE_DRIVERS"
  if [ "${1:-}" = split ]; then
    mkdir -m 700 "$_ctl" "$_xch"
    export FLEET_CONTROL_STATE_DIR="$_ctl"
    export FLEET_WORKER_EXCHANGE_DIR="$_xch"
  fi
}

_teardown() {
  rm -rf "$_ws" 2>/dev/null || true
  _clean_env
}

_three_events() {
  local tid="$1"
  emit_event "$tid" gate-held '{"reason":"a"}' >/dev/null
  emit_event "$tid" gate-released '{"provenance":"human"}' >/dev/null
  emit_event "$tid" human-hold-requested '{"question":"x"}' >/dev/null
}

_write_cursor() {
  local dir="$1" tid="$2" seq="$3" attempts="${4:-0}"
  jq -nc --arg tid "$tid" --arg b "$BOARD" --argjson seq "$seq" \
    --argjson attempts "$attempts" \
    '{tid: $tid, board_id: $b, seq: $seq, attempts: $attempts, updated_at: "2026-01-01T00:00:00Z"}' \
    >"$dir/.${tid}-cursor-${BOARD}.json"
}

_cursor_seq() {
  jq -r '.seq' "$1/.${2}-cursor-${BOARD}.json" 2>/dev/null
}

# The seq of every driver call, in call order, as "1,2,3". A seq that was
# sent twice is there twice.
_projected() {
  local file="$_logs/${1}-board-calls-${BOARD}.jsonl"
  [ -f "$file" ] || {
    echo ""
    return 0
  }
  jq -r '.seq' "$file" | paste -sd, -
}

# Every file under the sandbox, sorted, one per line.
_listing() {
  (cd "$_ws" && find . -type f -o -type l | LC_ALL=C sort)
}

# ── Unset: today exactly ────────────────────────────────────────────────────

test_unset_cursor_and_lock_are_beside_the_outbox() {
  _setup
  _three_events U-1
  outbox_drain_ticket U-1 >/dev/null 2>&1 || return 1
  local listing projected
  listing=$(_listing)
  projected=$(_projected U-1)
  _teardown
  [ "$projected" = "1,2,3" ] || return 1
  local expected="./logs/.U-1-cursor-${BOARD}.json
./logs/.U-1-cursor-${BOARD}.lock
./logs/.U-1-outbox-origin.json
./logs/.U-1-outbox.lock
./logs/U-1-board-calls-${BOARD}.jsonl
./logs/U-1-outbox.jsonl"
  [ "$listing" = "$expected" ] || {
    echo "  listing: $listing" >&2
    return 1
  }
}

# A fleetd worker with no control setting drains its own outbox, as before.
test_unset_a_worker_still_drains() {
  _setup
  _three_events U-2
  FLEET_WORKER_PID=4242 bash "$DRAIN" U-2 >/dev/null 2>&1 || return 1
  local projected seq
  projected=$(_projected U-2)
  seq=$(_cursor_seq "$_logs" U-2)
  _teardown
  [ "$projected" = "1,2,3" ] && [ "$seq" = 3 ]
}

# The exchange setting alone is read by nothing, also inside a worker.
test_exchange_setting_alone_changes_nothing() {
  _setup
  mkdir "$_ws/xch"
  _three_events U-3
  FLEET_WORKER_PID=4242 FLEET_WORKER_EXCHANGE_DIR="$_ws/xch" \
    bash "$DRAIN" U-3 >/dev/null 2>&1 || return 1
  local seq leftovers
  seq=$(_cursor_seq "$_logs" U-3)
  leftovers=$(find "$_ws/xch" -mindepth 1 | wc -l)
  _teardown
  [ "$seq" = 3 ] && [ "$leftovers" -eq 0 ]
}

# The library and the drain load and run under `set -u` with every one of
# the new settings unset.
test_unset_is_safe_under_nounset() {
  _setup
  _three_events U-4
  local out rc=0
  out=$(env -u FLEET_CONTROL_STATE_DIR -u FLEET_WORKER_EXCHANGE_DIR \
    -u FLEET_WORKER_PID bash -uc '
      source "$1"
      _outbox_drain_is_worker_noop && exit 9
      _board_cursor_resolve || exit 8
      [ "$_BC_SPLIT" = 0 ] || exit 7
      _board_cursor_legacy U-4 "$2" seq && exit 6
      outbox_drain_ticket U-4 >/dev/null 2>&1 || exit 5
      board_cursor_get U-4 "$2"
      board_cursor_get_attempts U-4 "$2"
    ' _ "$DRAIN" "$BOARD" 2>&1) || rc=$?
  _teardown
  [ "$rc" -eq 0 ] && [ "$out" = "3
0" ] || {
    echo "  rc=$rc out=$out" >&2
    return 1
  }
}

# ── Set: the control directory ──────────────────────────────────────────────

test_split_cursor_and_lock_are_in_the_control_directory() {
  _setup split
  _three_events S-1
  outbox_drain_ticket S-1 >/dev/null 2>&1 || return 1
  local listing
  listing=$(_listing)
  _teardown
  local expected="./ctl/.S-1-cursor-${BOARD}.json
./ctl/.S-1-cursor-${BOARD}.lock
./logs/.S-1-outbox-origin.json
./logs/.S-1-outbox.lock
./logs/S-1-board-calls-${BOARD}.jsonl
./logs/S-1-outbox.jsonl"
  [ "$listing" = "$expected" ] || {
    echo "  listing: $listing" >&2
    return 1
  }
}

test_split_cli_reads_and_writes_the_control_cursor() {
  _setup split
  _three_events S-2
  bash "$BC" advance S-2 "$BOARD" 2 || return 1
  bash "$BC" note-failure S-2 "$BOARD" || return 1
  local seq attempts in_logs
  seq=$(bash "$BC" get S-2 "$BOARD")
  attempts=$(bash "$BC" get-attempts S-2 "$BOARD")
  in_logs=$(find "$_logs" -name '.S-2-cursor-*' | wc -l)
  local ctl_seq
  ctl_seq=$(_cursor_seq "$_ctl" S-2)
  _teardown
  [ "$seq" = 2 ] && [ "$attempts" = 1 ] && [ "$ctl_seq" = 2 ] && [ "$in_logs" -eq 0 ]
}

# A trailing slash on the setting names the same directory.
test_split_trailing_slash_is_the_same_directory() {
  _setup split
  export FLEET_CONTROL_STATE_DIR="$_ctl//"
  _three_events S-3
  bash "$BC" advance S-3 "$BOARD" 1 || return 1
  local seq
  seq=$(_cursor_seq "$_ctl" S-3)
  _teardown
  [ "$seq" = 1 ]
}

# A control setting that is not absolute: nothing is read or written, in
# either directory, and the message names the setting and not its value.
test_control_setting_not_absolute_is_refused() {
  _setup
  export FLEET_CONTROL_STATE_DIR="relative/secret-name"
  _three_events S-4
  local rc_get=0 rc_adv=0 rc_drain=0 err
  err=$(bash "$BC" get S-4 "$BOARD" 2>&1 >/dev/null) || rc_get=$?
  bash "$BC" advance S-4 "$BOARD" 1 >/dev/null 2>&1 || rc_adv=$?
  (cd "$_ws" && bash "$DRAIN" S-4 >/dev/null 2>&1) || rc_drain=$?
  local cursors projected
  cursors=$(find "$_ws" -name '.S-4-cursor-*' | wc -l)
  projected=$(_projected S-4)
  _teardown
  [ "$rc_get" -eq 13 ] && [ "$rc_adv" -eq 13 ] && [ "$rc_drain" -eq 13 ] &&
    [ "$cursors" -eq 0 ] && [ -z "$projected" ] &&
    [[ "$err" == *FLEET_CONTROL_STATE_DIR* ]] && [[ "$err" != *secret-name* ]]
}

# The control directory is fleetd's to make; a drain never makes it.
test_split_missing_control_directory_is_not_made() {
  _setup split
  rmdir "$_ctl"
  _three_events S-5
  local rc=0
  outbox_drain_ticket S-5 >/dev/null 2>&1 || rc=$?
  local exists=0 projected
  [ -e "$_ctl" ] && exists=1
  projected=$(_projected S-5)
  _teardown
  [ "$rc" -ne 0 ] && [ "$exists" -eq 0 ] && [ -z "$projected" ]
}

# ── Set: the legacy cursor ──────────────────────────────────────────────────

# Three events, the first already projected by an earlier version: exactly
# the other two are projected, and the control cursor is written.
test_legacy_cursor_first_then_split_projects_exactly_two() {
  _setup split
  _three_events L-1
  _write_cursor "$_logs" L-1 1
  local before
  before=$(cat "$_logs/.L-1-cursor-${BOARD}.json")
  outbox_drain_ticket L-1 >/dev/null 2>&1 || return 1
  local projected ctl_seq after
  projected=$(_projected L-1)
  ctl_seq=$(_cursor_seq "$_ctl" L-1)
  after=$(cat "$_logs/.L-1-cursor-${BOARD}.json")
  _teardown
  [ "$projected" = "2,3" ] && [ "$ctl_seq" = 3 ] && [ "$before" = "$after" ]
}

# The other order: the control cursor exists, and a command without the
# setting then writes a cursor beside the outbox. The control cursor is the
# position, whether the legacy one is behind or ahead.
test_split_first_then_legacy_cursor_is_never_read() {
  _setup split
  _three_events L-2
  bash "$BC" advance L-2 "$BOARD" 2 || return 1
  _write_cursor "$_logs" L-2 0
  local behind ahead
  behind=$(bash "$BC" get L-2 "$BOARD")
  _write_cursor "$_logs" L-2 3 4
  ahead=$(bash "$BC" get L-2 "$BOARD")
  local attempts
  attempts=$(bash "$BC" get-attempts L-2 "$BOARD")
  outbox_drain_ticket L-2 >/dev/null 2>&1 || return 1
  local projected
  projected=$(_projected L-2)
  _teardown
  [ "$behind" = 2 ] && [ "$ahead" = 2 ] && [ "$attempts" = 0 ] && [ "$projected" = "3" ]
}

# The marker fleetd writes in the split layout. With it, a drain run without
# the setting does nothing.
_marker() {
  export REPOS_ROOT="$_ws/repos"
  mkdir -p "$REPOS_ROOT/.ticket-auto"
  : >"$REPOS_ROOT/.ticket-auto/projection-by-fleetd"
}

# An upgrade in place: a drain before the split, then fleetd starts the
# split layout (marker), then a person's command without the setting, then
# fleetd's drain. Each event reaches the driver exactly once.
test_mixed_drains_send_each_event_once() {
  _setup
  emit_event L-3 gate-held '{"reason":"a"}' >/dev/null
  outbox_drain_ticket L-3 >/dev/null 2>&1 || return 1 # old layout: seq 1
  mkdir -m 700 "$_ctl" "$_xch"
  _marker
  export FLEET_CONTROL_STATE_DIR="$_ctl" FLEET_WORKER_EXCHANGE_DIR="$_xch"
  emit_event L-3 gate-released '{"provenance":"human"}' >/dev/null
  outbox_drain_ticket L-3 >/dev/null 2>&1 || return 1 # split: seq 2
  local ctl_after_split
  ctl_after_split=$(_cursor_seq "$_ctl" L-3)
  unset FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR
  emit_event L-3 human-hold-requested '{"question":"x"}' >/dev/null
  local err rc=0
  err=$(outbox_drain_ticket L-3 2>&1 >/dev/null) || rc=$? # no setting: nothing
  local legacy_seq calls_mid
  legacy_seq=$(_cursor_seq "$_logs" L-3)
  calls_mid=$(_projected L-3)
  export FLEET_CONTROL_STATE_DIR="$_ctl" FLEET_WORKER_EXCHANGE_DIR="$_xch"
  outbox_drain_ticket L-3 >/dev/null 2>&1 || return 1
  local projected final
  projected=$(_projected L-3)
  final=$(_cursor_seq "$_ctl" L-3)
  _teardown
  [ "$ctl_after_split" = 2 ] && [ "$rc" -eq 0 ] && [ "$legacy_seq" = 1 ] &&
    [ "$calls_mid" = "1,2" ] && [ "$final" = 3 ] && [ "$projected" = "1,2,3" ] &&
    [[ "$err" == *"fleetd projects"* ]] && [[ "$err" == *FLEET_CONTROL_STATE_DIR* ]] || {
    echo "  ctl=$ctl_after_split rc=$rc legacy=$legacy_seq mid=$calls_mid final=$final calls=$projected" >&2
    return 1
  }
}

# A ticket born under the split layout has no cursor beside the outbox. A
# command without the setting would start at the origin and send the whole
# history again; with the marker it makes no driver call at all.
test_born_split_then_a_command_without_the_setting_sends_nothing() {
  _setup split
  _marker
  _three_events M-1
  outbox_drain_ticket M-1 >/dev/null 2>&1 || return 1
  unset FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR
  local rc=0 out
  out=$(bash "$DRAIN" M-1 2>/dev/null) || rc=$?
  local projected made
  projected=$(_projected M-1)
  made=$(find "$_logs" -name '.M-1-cursor-*' | wc -l)
  _teardown
  [ "$rc" -eq 0 ] && [ -z "$out" ] && [ "$projected" = "1,2,3" ] && [ "$made" -eq 0 ]
}

# The marker is read by its existence only: a dangling link counts, and it
# is not read without REPOS_ROOT or with the setting set.
test_marker_is_existence_only() {
  _setup
  export REPOS_ROOT="$_ws/repos"
  mkdir -p "$REPOS_ROOT/.ticket-auto"
  ln -s "$_ws/nowhere" "$REPOS_ROOT/.ticket-auto/projection-by-fleetd"
  local with_link=1 no_root=1 with_setting=1
  _outbox_drain_fleetd_projects && with_link=0
  (unset REPOS_ROOT && _outbox_drain_fleetd_projects) && no_root=0
  (export FLEET_CONTROL_STATE_DIR=/ctl && _outbox_drain_fleetd_projects) && with_setting=0
  _teardown
  [ "$with_link" -eq 0 ] && [ "$no_root" -eq 1 ] && [ "$with_setting" -eq 1 ]
}

# Known and documented: with the marker removed, a command without the
# setting replays the history of a ticket born under the split layout.
test_without_the_marker_the_history_is_replayed() {
  _setup split
  _three_events M-2
  outbox_drain_ticket M-2 >/dev/null 2>&1 || return 1
  unset FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR
  export REPOS_ROOT="$_ws/repos"
  mkdir -p "$REPOS_ROOT/.ticket-auto"
  bash "$DRAIN" M-2 >/dev/null 2>&1 || return 1
  local projected
  projected=$(_projected M-2)
  _teardown
  [ "$projected" = "1,2,3,1,2,3" ]
}

# No marker and no setting: a deployment that never used the split layout.
# The drain is the one from before, whatever REPOS_ROOT is.
test_unset_deployment_has_no_marker_and_drains() {
  _setup
  export REPOS_ROOT="$_ws/repos"
  mkdir -p "$REPOS_ROOT/.ticket-auto"
  echo "$_logs" >"$REPOS_ROOT/.ticket-auto/log-dir"
  _three_events U-5
  local err
  err=$(bash "$DRAIN" U-5 2>&1 >/dev/null) || return 1
  local projected seq
  projected=$(_projected U-5)
  seq=$(_cursor_seq "$_logs" U-5)
  _teardown
  [ "$projected" = "1,2,3" ] && [ "$seq" = 3 ] && [ -z "$err" ]
}

# ── Set: one counted attempt per 300 seconds ────────────────────────────────

# Six failed drains in a row (a 45 second pusher and a worker exit, say)
# count one attempt, so the cap is not reached and nothing is dead-lettered.
test_split_failed_drains_in_a_row_count_one_attempt() {
  _setup split
  export FLEET_BOARD_MAX_ATTEMPTS=3 APPLY_LOG_FAIL=1
  emit_event A-1 gate-held '{"reason":"a"}' >/dev/null
  local i
  for i in 1 2 3 4 5 6; do outbox_drain_ticket A-1 >/dev/null 2>&1 || true; done
  local attempts seq calls dead=0
  attempts=$(jq -r '.attempts' "$_ctl/.A-1-cursor-${BOARD}.json")
  seq=$(_cursor_seq "$_ctl" A-1)
  calls=$(_projected A-1)
  grep -q 'board-dead-letter' "$_logs/A-1-pipeline.log" 2>/dev/null && dead=1
  _teardown
  [ "$attempts" = 1 ] && [ "$seq" = 0 ] && [ "$calls" = "1,1,1,1,1,1" ] && [ "$dead" -eq 0 ]
}

# An attempt older than 300 seconds lets the next failure count; at the cap
# the entry is dead-lettered, as before.
test_split_an_old_attempt_lets_the_next_one_count() {
  _setup split
  export FLEET_BOARD_MAX_ATTEMPTS=3 APPLY_LOG_FAIL=1
  emit_event A-2 gate-held '{"reason":"a"}' >/dev/null
  local file="$_ctl/.A-2-cursor-${BOARD}.json" old
  outbox_drain_ticket A-2 >/dev/null 2>&1 || true
  old=$(($(date -u +%s) - 301))
  jq -c --argjson t "$old" '.failed_at = $t' "$file" >"$file.new" && mv "$file.new" "$file"
  outbox_drain_ticket A-2 >/dev/null 2>&1 || true
  local second
  second=$(jq -r '.attempts' "$file")
  # A stamp in the future (a clock set back) counts too.
  jq -c --argjson t "$(($(date -u +%s) + 9999))" '.failed_at = $t' "$file" >"$file.new" && mv "$file.new" "$file"
  outbox_drain_ticket A-2 >/dev/null 2>&1 || true
  local seq dead=0
  seq=$(_cursor_seq "$_ctl" A-2)
  grep -q 'board-dead-letter' "$_logs/A-2-pipeline.log" 2>/dev/null && dead=1
  _teardown
  [ "$second" = 2 ] && [ "$seq" = 1 ] && [ "$dead" -eq 1 ]
}

# Without the setting every failed drain counts, and the cursor has no
# stamp: the file is the one from before.
test_unset_every_failed_drain_counts() {
  _setup
  export FLEET_BOARD_MAX_ATTEMPTS=9 APPLY_LOG_FAIL=1
  emit_event A-3 gate-held '{"reason":"a"}' >/dev/null
  local i
  for i in 1 2 3; do outbox_drain_ticket A-3 >/dev/null 2>&1 || true; done
  local keys
  keys=$(jq -r 'keys | join(",")' "$_logs/.A-3-cursor-${BOARD}.json")
  local attempts
  attempts=$(jq -r '.attempts' "$_logs/.A-3-cursor-${BOARD}.json")
  _teardown
  [ "$attempts" = 3 ] && [ "$keys" = "attempts,board_id,seq,tid,updated_at" ]
}

# With a legacy cursor the origin sidecar (0 here) and the outbox tail (3)
# are never the start point.
test_legacy_cursor_wins_over_origin_and_tail() {
  _setup split
  _three_events L-4
  _write_cursor "$_logs" L-4 2
  local with_origin without_origin
  with_origin=$(bash "$BC" get L-4 "$BOARD")
  rm -f "$_logs/.L-4-outbox-origin.json"
  _write_cursor "$_logs" L-4 1
  without_origin=$(bash "$BC" get L-4 "$BOARD")
  local written
  written=$(find "$_ctl" -name '.L-4-cursor-*.json' | wc -l)
  _teardown
  # `get` writes nothing; the first advance does.
  [ "$with_origin" = 2 ] && [ "$without_origin" = 1 ] && [ "$written" -eq 0 ]
}

# No legacy cursor: the start point is the one from before (the origin).
test_split_without_legacy_starts_at_the_origin() {
  _setup split
  _three_events L-5
  local seq
  seq=$(bash "$BC" get L-5 "$BOARD")
  _teardown
  [ "$seq" = 0 ]
}

# A failure on the entry after a legacy cursor keeps its position and its
# attempt count in the control cursor.
test_legacy_attempts_are_carried_by_the_first_failure() {
  _setup split
  _three_events L-6
  _write_cursor "$_logs" L-6 1 3
  local attempts_before
  attempts_before=$(bash "$BC" get-attempts L-6 "$BOARD")
  bash "$BC" note-failure L-6 "$BOARD" || return 1
  local seq attempts
  seq=$(_cursor_seq "$_ctl" L-6)
  attempts=$(jq -r '.attempts' "$_ctl/.L-6-cursor-${BOARD}.json")
  _teardown
  [ "$attempts_before" = 3 ] && [ "$seq" = 1 ] && [ "$attempts" = 4 ]
}

# A legacy seq above the outbox tail cannot be right; it is cut to the tail,
# so a later event is still projected.
test_legacy_seq_above_the_tail_is_cut_to_the_tail() {
  _setup split
  _three_events L-7
  _write_cursor "$_logs" L-7 999999
  local seq
  seq=$(bash "$BC" get L-7 "$BOARD")
  outbox_drain_ticket L-7 >/dev/null 2>&1 || return 1
  emit_event L-7 gate-held '{"reason":"b"}' >/dev/null
  outbox_drain_ticket L-7 >/dev/null 2>&1 || return 1
  local projected
  projected=$(_projected L-7)
  _teardown
  [ "$seq" = 3 ] && [ "$projected" = "4" ]
}

# Text that is not a cursor reads as 0, as the same file did in place.
test_legacy_cursor_that_is_not_json_reads_as_zero() {
  _setup split
  _three_events L-8
  echo "not json" >"$_logs/.L-8-cursor-${BOARD}.json"
  local seq
  seq=$(bash "$BC" get L-8 "$BOARD")
  _teardown
  [ "$seq" = 0 ]
}

# A link, a FIFO, a directory or an oversize file at the legacy name is
# refused: the read fails, nothing is projected, no control cursor is made,
# and what the link names is not touched.
_refused_legacy_case() {
  local tid="$1" plant="$2"
  _setup split
  _three_events "$tid"
  local name="$_logs/.${tid}-cursor-${BOARD}.json" target="$_ws/target.json"
  jq -nc '{seq: 3}' >"$target"
  case "$plant" in
  link) ln -s "$target" "$name" ;;
  dangling) ln -s "$_ws/nowhere" "$name" ;;
  fifo) mkfifo "$name" ;;
  dir) mkdir "$name" ;;
  big) head -c 5000 /dev/zero | tr '\0' ' ' >"$name" ;;
  esac
  local rc_get=0 out rc_drain=0 rc_fail=0
  out=$(timeout 10 bash "$BC" get "$tid" "$BOARD" 2>/dev/null) || rc_get=$?
  timeout 10 bash "$BC" note-failure "$tid" "$BOARD" >/dev/null 2>&1 || rc_fail=$?
  timeout 20 bash "$DRAIN" "$tid" >/dev/null 2>&1 || rc_drain=$?
  local projected made target_after
  projected=$(_projected "$tid")
  made=$(find "$_ctl" -name ".${tid}-cursor-*.json" | wc -l)
  target_after=$(cat "$target")
  _teardown
  [ "$rc_get" -eq 1 ] && [ -z "$out" ] && [ "$rc_fail" -ne 0 ] &&
    [ "$rc_drain" -eq 1 ] && [ -z "$projected" ] && [ "$made" -eq 0 ] &&
    [ "$target_after" = '{"seq":3}' ] || {
    echo "  $plant: rc_get=$rc_get out=$out rc_fail=$rc_fail rc_drain=$rc_drain projected=$projected made=$made" >&2
    return 1
  }
}

test_refused_legacy_link() { _refused_legacy_case R-1 link; }
test_refused_legacy_dangling_link() { _refused_legacy_case R-2 dangling; }
test_refused_legacy_fifo() { _refused_legacy_case R-3 fifo; }
test_refused_legacy_directory() { _refused_legacy_case R-4 dir; }
test_refused_legacy_oversize() { _refused_legacy_case R-5 big; }

# The fast-forward tool skips a board whose cursor cannot be read; it never
# moves it to the tail.
test_fastforward_skips_a_refused_legacy_cursor() {
  _setup split
  _three_events R-6
  ln -s "$_ws/nowhere" "$_logs/.R-6-cursor-${BOARD}.json"
  bash "$FASTFORWARD" >/dev/null 2>&1 || true
  local made
  made=$(find "$_ctl" -name '.R-6-cursor-*.json' | wc -l)
  _teardown
  [ "$made" -eq 0 ]
}

# ── Set: the drain inside a fleetd worker ───────────────────────────────────

test_worker_drain_does_nothing() {
  _setup split
  _three_events W-1
  local before rc=0 after out
  before=$(_listing)
  out=$(FLEET_WORKER_PID=4242 bash "$DRAIN" W-1 2>&1) || rc=$?
  after=$(_listing)
  _teardown
  [ "$rc" -eq 0 ] && [ -z "$out" ] && [ "$before" = "$after" ]
}

# The sourced function too (pipeline-finalize and tests call it that way).
test_worker_drain_function_does_nothing() {
  _setup split
  _three_events W-2
  local rc=0 projected
  FLEET_WORKER_PID=4242 outbox_drain_ticket W-2 >/dev/null 2>&1 || rc=$?
  projected=$(_projected W-2)
  local cursors
  cursors=$(find "$_ws" -name '.W-2-cursor-*' | wc -l)
  _teardown
  [ "$rc" -eq 0 ] && [ -z "$projected" ] && [ "$cursors" -eq 0 ]
}

# The worker check comes before the lib lookup: a worker whose synced copy
# has no complete lib is still silent and exit 0.
test_worker_drain_exits_before_the_lib_lookup() {
  _setup split
  local h="$_ws/home"
  mkdir -p "$h/.claude/skills/ticket-flow"
  cp "$DRAIN" "$h/.claude/skills/ticket-flow/outbox-drain.sh"
  local rc=0 out
  out=$(HOME="$h" CLAUDE_SKILLS_LIB="" FLEET_WORKER_PID=4242 \
    bash "$h/.claude/skills/ticket-flow/outbox-drain.sh" W-3 2>&1) || rc=$?
  _teardown
  [ "$rc" -eq 0 ] && [ -z "$out" ]
}

# A person's own command (no fleetd worker) drains at once, into the
# control directory.
test_a_persons_command_drains_at_once() {
  _setup split
  _three_events W-4
  bash "$DRAIN" W-4 >/dev/null 2>&1 || return 1
  local projected seq
  projected=$(_projected W-4)
  seq=$(_cursor_seq "$_ctl" W-4)
  _teardown
  [ "$projected" = "1,2,3" ] && [ "$seq" = 3 ]
}

# A worker with one of the two settings missing or not absolute is not in
# the split layout fleetd sets up: its drain runs.
test_worker_with_half_the_settings_is_not_a_noop() {
  local rc_a=0 rc_b=0 rc_c=0
  (
    _clean_env
    export FLEET_WORKER_PID=4242 FLEET_CONTROL_STATE_DIR=/ctl
    _outbox_drain_is_worker_noop
  ) && rc_a=1
  (
    _clean_env
    export FLEET_WORKER_PID=4242 FLEET_CONTROL_STATE_DIR=/ctl FLEET_WORKER_EXCHANGE_DIR=rel
    _outbox_drain_is_worker_noop
  ) && rc_b=1
  (
    _clean_env
    export FLEET_CONTROL_STATE_DIR=/ctl FLEET_WORKER_EXCHANGE_DIR=/xch
    _outbox_drain_is_worker_noop
  ) && rc_c=1
  local rc_yes=1
  (
    _clean_env
    export FLEET_WORKER_PID=4242 FLEET_CONTROL_STATE_DIR=/ctl FLEET_WORKER_EXCHANGE_DIR=/xch
    _outbox_drain_is_worker_noop
  ) && rc_yes=0
  [ "$rc_a" -eq 0 ] && [ "$rc_b" -eq 0 ] && [ "$rc_c" -eq 0 ] && [ "$rc_yes" -eq 0 ]
}

# flow.sh's own exit path calls the script by path: prove the line is still
# the one this test covers.
test_flow_sh_calls_the_drain_script() {
  grep -q 'bash "\$SCRIPT_DIR/outbox-drain.sh" "\$TICKET_ID"' \
    "$LIB_DIR/../skills/ticket-flow/flow.sh"
}

_run "unset: cursor and lock beside the outbox, nothing else made" test_unset_cursor_and_lock_are_beside_the_outbox
_run "unset: a fleetd worker still drains" test_unset_a_worker_still_drains
_run "unset: the exchange setting alone changes nothing" test_exchange_setting_alone_changes_nothing
_run "unset: safe under set -u" test_unset_is_safe_under_nounset
_run "split: cursor and lock in the control directory" test_split_cursor_and_lock_are_in_the_control_directory
_run "split: the CLI reads and writes the control cursor" test_split_cli_reads_and_writes_the_control_cursor
_run "split: a trailing slash is the same directory" test_split_trailing_slash_is_the_same_directory
_run "split: a control setting that is not absolute is refused" test_control_setting_not_absolute_is_refused
_run "split: a missing control directory is not made" test_split_missing_control_directory_is_not_made
_run "legacy: legacy cursor first, then split: exactly two projected" test_legacy_cursor_first_then_split_projects_exactly_two
_run "legacy: split first, then a legacy cursor: never read" test_split_first_then_legacy_cursor_is_never_read
_run "marker: mixed drains send each event once" test_mixed_drains_send_each_event_once
_run "marker: born split, a command without the setting sends nothing" test_born_split_then_a_command_without_the_setting_sends_nothing
_run "marker: read by its existence only" test_marker_is_existence_only
_run "marker: removed, the history is replayed (known)" test_without_the_marker_the_history_is_replayed
_run "marker: an unset deployment has none and drains" test_unset_deployment_has_no_marker_and_drains
_run "attempts: failed drains in a row count one" test_split_failed_drains_in_a_row_count_one_attempt
_run "attempts: an old attempt lets the next one count" test_split_an_old_attempt_lets_the_next_one_count
_run "attempts: unset, every failed drain counts" test_unset_every_failed_drain_counts
_run "legacy: wins over the origin sidecar and the tail" test_legacy_cursor_wins_over_origin_and_tail
_run "legacy: none, so the origin is the start" test_split_without_legacy_starts_at_the_origin
_run "legacy: attempts carried by the first failure" test_legacy_attempts_are_carried_by_the_first_failure
_run "legacy: a seq above the tail is cut to the tail" test_legacy_seq_above_the_tail_is_cut_to_the_tail
_run "legacy: text that is not a cursor reads as zero" test_legacy_cursor_that_is_not_json_reads_as_zero
_run "legacy refused: link" test_refused_legacy_link
_run "legacy refused: dangling link" test_refused_legacy_dangling_link
_run "legacy refused: fifo" test_refused_legacy_fifo
_run "legacy refused: directory" test_refused_legacy_directory
_run "legacy refused: oversize" test_refused_legacy_oversize
_run "legacy refused: fast-forward skips the board" test_fastforward_skips_a_refused_legacy_cursor
_run "worker: the drain script does nothing" test_worker_drain_does_nothing
_run "worker: the drain function does nothing" test_worker_drain_function_does_nothing
_run "worker: exits before the lib lookup" test_worker_drain_exits_before_the_lib_lookup
_run "worker: a person's command drains at once" test_a_persons_command_drains_at_once
_run "worker: half the settings is not a no-op" test_worker_with_half_the_settings_is_not_a_noop
_run "worker: flow.sh calls the drain script at exit" test_flow_sh_calls_the_drain_script

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
