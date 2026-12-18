#!/usr/bin/env bash
# test-fleet-detect-queued.sh — a ticket that waits in fleetd's spawn queue
# with no worker is waiting, not stalled or abandoned (fleet 0.139.11). Its
# log is old and nothing writes a heartbeat until it starts, so before, the
# detectors escalated it to KILL / KILL+RESTART. Now: no stall, and
# detect_abandoned gives one WARN after FLEET_ABANDON_WARN_HOURS of waiting,
# counted from the entry's timestamp; never a kill or a restart. A ticket
# that is not queued, whose queue cannot be read, or whose worker may run,
# is judged as before. The store is off throughout (FLEET_STORE_ENABLE=false).
# Usage: bash test-fleet-detect-queued.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_want() {
  [ "$2" = "$3" ] || {
    echo "$1: want '$2', got '$3'" >&2
    return 1
  }
}

_ago() { date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ; }

# A workspace where QT-7 stopped writing five hours ago, mid-phase, with a
# heartbeat as old: a dead pipeline to every detector.
_ws() {
  local ws old
  ws=$(mktemp -d)
  old=$(_ago '5 hours ago')
  echo "${old}|IMPLEMENT|implement|waiting|agent launched" >"$ws/QT-7-pipeline.log"
  echo "${old}|IMPLEMENT|watchdog|alive|x" >"$ws/QT-7-heartbeat.log"
  echo "$ws"
}

_queue() { echo "$1/fleet-default-spawn-queue.jsonl"; }

_entry() {
  local tid="$1" ts="${2:-}"
  if [ -n "$ts" ]; then
    printf '{"tid":"%s","reason":"dispatched","timestamp":"%s"}\n' "$tid" "$ts"
  else
    printf '{"tid":"%s","reason":"dispatched"}\n' "$tid"
  fi
}

# _detect <ws> <bash text>: the detectors with the store off; `ws` is set.
_detect() {
  local ws="$1" text="$2"
  env -u FLEET_CONTROL_STATE_DIR -u FLEET_WORKER_EXCHANGE_DIR \
    FLEET_STATE_DIR="$ws" FLEET_STORE_ENABLE=false FLEET_PIPELINE_LOG_DIR="$ws" \
    FLEET_INSTANCE_ID=default bash -c "
    source '$LIB_DIR/fleet-detect.sh' 2>/dev/null
    _FLEET_DEPLOYMENT_FILE=/nowhere/deployment.json
    ws='$ws'
    $text" 2>/dev/null
}

_ALL='fleet_detect_all "$ws" | jq -r ".pipelines[] | select(.tid==\"QT-7\") | \"\(.severity) \(.anomalies)\""'
_ONE='echo "$(detect_stalls QT-7 "$ws") $(detect_abandoned QT-7 "$ws")"'

test_queued_just_now_is_waiting() {
  local ws got rc=0
  ws=$(_ws)
  _entry QT-7 "$(_ago '5 minutes ago')" >"$(_queue "$ws")"
  got=$(_detect "$ws" "$_ONE")
  _want "stall abandoned" "0 0" "$got" || rc=1
  got=$(_detect "$ws" "$_ALL")
  _want "detect_all" "0 none" "$got" || rc=1
  rm -rf "$ws"
  return "$rc"
}

test_a_long_wait_is_one_warn_never_a_kill() {
  local ws got rc=0
  ws=$(_ws)
  _entry QT-7 "$(_ago '2 hours ago')" >"$(_queue "$ws")"
  got=$(_detect "$ws" "$_ONE")
  _want "stall abandoned" "0 1" "$got" || rc=1
  got=$(_detect "$ws" "$_ALL")
  _want "detect_all" "1 queued-wait(S1)" "$got" || rc=1
  # Even after days, and with every other process threshold passed.
  _entry QT-7 "$(_ago '3 days ago')" >"$(_queue "$ws")"
  got=$(_detect "$ws" "$_ALL")
  _want "detect_all, 3 days" "1 queued-wait(S1)" "$got" || rc=1
  # An entry with no timestamp: the wait is the log's age (5 hours).
  _entry QT-7 >"$(_queue "$ws")"
  got=$(_detect "$ws" "$_ONE")
  _want "no timestamp" "0 1" "$got" || rc=1
  rm -rf "$ws"
  return "$rc"
}

# The same log with no entry for it is still a dead pipeline. An entry of
# QT-70 is not one of QT-7.
test_not_queued_is_still_caught() {
  local ws got rc=0
  ws=$(_ws)
  got=$(_detect "$ws" "$_ONE")
  _want "no queue" "3 3" "$got" || rc=1
  { _entry QT-70 "$(_ago '5 minutes ago')" && _entry QT-77; } >"$(_queue "$ws")"
  got=$(_detect "$ws" "$_ONE")
  _want "other tickets queued" "3 3" "$got" || rc=1
  got=$(_detect "$ws" "$_ALL")
  case "$got" in 2*stall*abandoned*) ;; *) echo "detect_all: $got" >&2 && rc=1 ;; esac
  # A timestamp cannot add a ticket to the list.
  _entry QT-9 'x|QT-7@' >"$(_queue "$ws")"
  got=$(_detect "$ws" "$_ONE")
  _want "a timestamp naming another ticket" "3 3" "$got" || rc=1
  rm -rf "$ws"
  return "$rc"
}

# An entry for a ticket whose worker runs (fleetd keeps it while the worker
# lives) says nothing: a hung worker is still caught.
test_a_running_worker_is_judged_as_before() {
  local ws got rc=0 pid
  ws=$(_ws)
  _entry QT-7 "$(_ago '5 minutes ago')" >"$(_queue "$ws")"
  sleep 60 &
  pid=$!
  printf '{"tid":"QT-7","pid":%s}\n' "$pid" >"$ws/QT-7-run.json"
  got=$(_detect "$ws" "$_ONE")
  _want "run record alive" "3 3" "$got" || rc=1
  rm -f "$ws/QT-7-run.json"
  printf '{"tid":"QT-7","pid":%s}\n' "$pid" >"$ws/QT-7-implement-run.json"
  got=$(_detect "$ws" "$_ONE")
  _want "phase run record alive" "3 3" "$got" || rc=1
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  got=$(_detect "$ws" "$_ONE")
  _want "run record dead" "0 0" "$got" || rc=1
  rm -rf "$ws"
  return "$rc"
}

# Two users: the spawner says which workers run; no answer is running.
test_two_users_ask_the_spawner() {
  local ws got rc=0 dep
  ws=$(_ws)
  dep="$ws/deployment.json"
  echo '{}' >"$dep"
  _entry QT-7 "$(_ago '5 minutes ago')" >"$(_queue "$ws")"
  local head="_FLEET_DEPLOYMENT_FILE='$dep'; _FLEET_TWO_USER=''"
  got=$(_detect "$ws" "$head
    _fleet_spawner_run() { case \$1 in mode) echo 'two_user=1 managed=0 code=-' ;; workers) echo 'QT-9 x' ;; esac; }
    $_ONE")
  _want "spawner: not running" "0 0" "$got" || rc=1
  got=$(_detect "$ws" "$head
    _fleet_spawner_run() { case \$1 in mode) echo 'two_user=1 managed=0 code=-' ;; workers) echo 'QT-7 x' ;; esac; }
    $_ONE")
  _want "spawner: running" "3 3" "$got" || rc=1
  got=$(_detect "$ws" "$head
    _fleet_spawner_run() { case \$1 in mode) echo 'two_user=1 managed=0 code=-' ;; *) return 1 ;; esac; }
    $_ALL")
  case "$got" in 2*stall*) ;; *) echo "spawner: no answer: $got" >&2 && rc=1 ;; esac
  rm -rf "$ws"
  return "$rc"
}

# A queue this side does not read is "nothing queued": the ticket is judged
# as before, never hidden. Lines that are not JSON objects are skipped.
test_a_refused_queue_is_not_queued() {
  local ws got rc=0 q real
  ws=$(_ws)
  q=$(_queue "$ws")
  real="$ws/real.jsonl"
  _entry QT-7 "$(_ago '5 minutes ago')" >"$real"
  ln -s "$real" "$q"
  got=$(_detect "$ws" "$_ONE")
  _want "queue is a link" "3 3" "$got" || rc=1
  rm -f "$q"
  mkdir "$q"
  got=$(_detect "$ws" "$_ONE")
  _want "queue is a directory" "3 3" "$got" || rc=1
  rmdir "$q"
  cp "$real" "$q"
  mkfifo "$q.lock"
  got=$(_detect "$ws" "$_ONE")
  _want "lock is a FIFO" "3 3" "$got" || rc=1
  rm -f "$q.lock"
  ln -s "$real" "$q.lock"
  got=$(_detect "$ws" "$_ONE")
  _want "lock is a link" "3 3" "$got" || rc=1
  rm -f "$q.lock"
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$q"
    got=$(_detect "$ws" "$_ONE")
    _want "queue not readable" "3 3" "$got" || rc=1
    chmod 600 "$q"
  fi
  { head -c 1100000 /dev/zero | tr '\0' '\n' && cat "$real"; } >"$q"
  got=$(_detect "$ws" "$_ONE")
  _want "queue within the read limit" "0 0" "$got" || rc=1
  got=$(FLEET_LOG_READ_LIMIT_MB=1 _detect "$ws" "$_ONE")
  _want "queue over the read limit" "3 3" "$got" || rc=1
  { echo 'not json' && echo '["QT-7"]' && echo '{"tid":7}' && cat "$real"; } >"$q"
  got=$(_detect "$ws" "$_ONE")
  _want "malformed lines skipped" "0 0" "$got" || rc=1
  rm -rf "$ws"
  return "$rc"
}

# The read waits for the writers' lock (shared), at most 2 seconds; a lock
# not had in time is "nothing queued". The queue and its lock are never
# written or created.
test_the_read_takes_the_lock_and_writes_nothing() {
  local ws got rc=0 q before pid
  ws=$(_ws)
  q=$(_queue "$ws")
  _entry QT-7 "$(_ago '5 minutes ago')" >"$q"
  before=$(sha256sum "$q")
  got=$(_detect "$ws" "$_ONE")
  _want "no lock file" "0 0" "$got" || rc=1
  [ ! -e "$q.lock" ] || {
    echo "the lock file was created" >&2
    rc=1
  }
  : >"$q.lock"
  got=$(_detect "$ws" "$_ONE")
  _want "lock free" "0 0" "$got" || rc=1
  flock -x "$q.lock" sleep 8 &
  pid=$!
  sleep 0.5
  got=$(_detect "$ws" 'fleet_queued_snapshot "$ws"')
  _want "lock held by a writer" "unknown" "$got" || rc=1
  pkill -P "$pid" 2>/dev/null || true
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$(sha256sum "$q")" = "$before" ] || {
    echo "the queue file changed" >&2
    rc=1
  }
  rm -rf "$ws"
  return "$rc"
}

# A queue whose lock a writer holds past the wait is not read this scan.
# The ticket may only wait for a slot, so no detector gives it, or any other
# ticket of that scan, more than a WARN: the old kill does not come back.
test_a_busy_lock_is_at_most_a_warn() {
  local ws got rc=0 q pid
  ws=$(_ws)
  q=$(_queue "$ws")
  _entry QT-7 "$(_ago '5 minutes ago')" >"$q"
  : >"$q.lock"
  flock -x "$q.lock" sleep 60 &
  pid=$!
  sleep 0.5
  got=$(_detect "$ws" "$_ONE")
  _want "stall abandoned, lock busy" "1 1" "$got" || rc=1
  got=$(_detect "$ws" "$_ALL")
  case "$got" in "1 "*"capped at warn"*) ;; *) echo "detect_all, lock busy: $got" >&2 && rc=1 ;; esac
  got=$(_detect "$ws" 'fleet_detect_all "$ws" | jq -r ".summary.queue_unread"')
  _want "summary queue_unread" "true" "$got" || rc=1
  got=$(_detect "$ws" "source '$LIB_DIR/fleet-dashboard.sh' 2>/dev/null
    fleet_render_dashboard_from_data '{\"summary\":{\"queue_unread\":true},\"pipelines\":[]}' \"\$ws\" | grep -c '^Spawn queue: not read'")
  _want "dashboard line" "1" "$got" || rc=1
  # Whoever holds the lock (with one user, a worker can) does not hide a
  # ticket whose worker runs: a stale QT-8 with a live run record gets its
  # ordinary severity; QT-7, with no worker, stays capped.
  local old live
  old=$(_ago '5 hours ago')
  echo "${old}|IMPLEMENT|implement|waiting|agent launched" >"$ws/QT-8-pipeline.log"
  echo "${old}|IMPLEMENT|watchdog|alive|x" >"$ws/QT-8-heartbeat.log"
  sleep 60 &
  live=$!
  printf '{"tid":"QT-8","pid":%s}\n' "$live" >"$ws/QT-8-run.json"
  got=$(_detect "$ws" 'echo "$(detect_stalls QT-8 "$ws") $(detect_abandoned QT-8 "$ws")"')
  _want "live worker, lock busy" "3 3" "$got" || rc=1
  got=$(_detect "$ws" 'fleet_detect_all "$ws" | jq -r "[.pipelines[] | \"\(.tid)=\(.severity)\"] | sort | join(\" \")"')
  _want "detect_all, lock busy, live and not" "QT-7=1 QT-8=2" "$got" || rc=1
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  rm -f "$ws/QT-8-pipeline.log" "$ws/QT-8-heartbeat.log" "$ws/QT-8-run.json"
  pkill -P "$pid" 2>/dev/null || true
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  # The lock free again: the scan reads the queue and the ticket waits.
  got=$(_detect "$ws" "$_ONE")
  _want "lock free again" "0 0" "$got" || rc=1
  got=$(_detect "$ws" 'fleet_detect_all "$ws" | jq -r ".summary.queue_unread // \"absent\""')
  _want "summary, queue read" "absent" "$got" || rc=1
  rm -rf "$ws"
  return "$rc"
}

# An entry with `wait_for_blockers: true` waits on purpose for the tickets
# before it (dispatch-faults-everywhere B1): no `queued-wait` WARN however
# long, and still no stall or kill. A stuck entry that does not wait keeps
# its row.
test_a_waiting_entry_gives_no_queued_wait_row() {
  local ws got rc=0 q
  ws=$(_ws)
  q=$(_queue "$ws")
  printf '{"tid":"QT-7","reason":"planned-dispatch from E-1","timestamp":"%s","wait_for_blockers":true}\n' \
    "$(_ago '3 days ago')" >"$q"
  got=$(_detect "$ws" "$_ONE")
  _want "stall abandoned, waiting" "0 0" "$got" || rc=1
  got=$(_detect "$ws" "$_ALL")
  _want "detect_all, waiting" "0 none" "$got" || rc=1
  got=$(_detect "$ws" 'fleet_queued_snapshot "$ws"')
  [[ "$got" =~ ^\|QT-7@[0-9T:Z-]+@wait\|$ ]] || {
    echo "snapshot: $got" >&2
    rc=1
  }
  # An entry with no timestamp waits as well.
  printf '{"tid":"QT-7","reason":"x","wait_for_blockers":true}\n' >"$q"
  got=$(_detect "$ws" "$_ONE")
  _want "waiting, no timestamp" "0 0" "$got" || rc=1
  # `false`, or the text "true", is not a wait.
  for flag in false '"true"'; do
    printf '{"tid":"QT-7","reason":"x","timestamp":"%s","wait_for_blockers":%s}\n' \
      "$(_ago '3 days ago')" "$flag" >"$q"
    got=$(_detect "$ws" "$_ALL")
    _want "wait_for_blockers $flag" "1 queued-wait(S1)" "$got" || rc=1
  done
  # Another ticket's waiting entry says nothing of QT-7's own.
  { printf '{"tid":"QT-70","reason":"x","wait_for_blockers":true}\n' &&
    _entry QT-7 "$(_ago '2 hours ago')"; } >"$q"
  got=$(_detect "$ws" "$_ALL")
  _want "stuck entry beside a waiting one" "1 queued-wait(S1)" "$got" || rc=1
  rm -rf "$ws"
  return "$rc"
}

# A held ticket that is also queued stays on the hold's path.
test_a_hold_wins_over_the_queue() {
  local ws got rc=0
  ws=$(_ws)
  echo "$(_ago '5 hours ago')|META|outcome|info|held: gate" >>"$ws/QT-7-pipeline.log"
  _entry QT-7 "$(_ago '5 minutes ago')" >"$(_queue "$ws")"
  got=$(_detect "$ws" "$_ALL")
  case "$got" in "1 "*abandoned*) ;; *) echo "held and queued: $got" >&2 && rc=1 ;; esac
  rm -rf "$ws"
  return "$rc"
}

_run "queued just now: waiting, no stall, no abandon" test_queued_just_now_is_waiting
_run "a long wait is one WARN, never a kill" test_a_long_wait_is_one_warn_never_a_kill
_run "not queued: a dead pipeline is still caught" test_not_queued_is_still_caught
_run "a running worker is judged as before" test_a_running_worker_is_judged_as_before
_run "two users: the spawner says what runs" test_two_users_ask_the_spawner
_run "a refused queue is not queued" test_a_refused_queue_is_not_queued
_run "the read takes the lock and writes nothing" test_the_read_takes_the_lock_and_writes_nothing
_run "a busy lock is at most a WARN" test_a_busy_lock_is_at_most_a_warn
_run "a hold wins over the queue" test_a_hold_wins_over_the_queue
_run "a waiting entry gives no queued-wait row" test_a_waiting_entry_gives_no_queued_wait_row

echo ""
echo "=== Results ==="
echo "PASS: $PASS | FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
