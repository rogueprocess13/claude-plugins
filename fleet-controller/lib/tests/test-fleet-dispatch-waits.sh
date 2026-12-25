#!/usr/bin/env bash
# test-fleet-dispatch-waits.sh — dispatch queues a blocked child to wait
# (dispatch-faults-everywhere B2):
#   - a blocked child is queued with `wait_for_blockers: true` only when the
#     running fleetd holds such entries (`--queue-waits`, GET /health
#     `capabilities`, or a live `fleetd-queue-waits.on` when fleetd does not
#     answer); otherwise it is skipped as before, with a line that says why;
#   - waiting entries take no slot of the epic;
#   - a lost child (dispatched, never started, no entry) is queued again,
#     never with the person mark; a ticket past the first stage never is;
#   - the initiative detector says `waiting` and `lost`, never for a stopped
#     epic; detect_blocked_by says "unblocked" only when every blocker is done.
#
# fleetd's HTTP answer is played by a `fleetd_http` function: fleet-dispatch.sh
# sources fleetd-http.sh only when none is defined. No fleetd runs, nothing
# leaves the machine.
#
# Usage: bash test-fleet-dispatch-waits.sh

set -u

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$DIR/lib"
TAP_LIB="$(cd "$DIR/../ticket-auto-pipeline/lib" && pwd)"
# shellcheck source=../../../ticket-auto-pipeline/lib/manifest-write.sh
source "$TAP_LIB/manifest-write.sh"

PASS=0
FAIL=0
ok() {
  echo "PASS: $*"
  PASS=$((PASS + 1))
}
fail() {
  echo "FAIL: $*"
  FAIL=$((FAIL + 1))
}

WORK=$(mktemp -d)
SLEEPERS=()
cleanup() {
  local p
  for p in "${SLEEPERS[@]}"; do kill "$p" 2>/dev/null; done
  rm -rf "$WORK"
}
trap cleanup EXIT

# fresh: a new REPOS_ROOT ($R) and log/state directory ($WS).
N=0
fresh() {
  N=$((N + 1))
  R="$WORK/r$N"
  WS="$WORK/ws$N"
  mkdir -p "$R" "$WS"
  Q="$WS/fleet-t-spawn-queue.jsonl"
}

epic() { # <epic> <child...>
  local e="$1"
  shift
  REPOS_ROOT="$R" write_epic_manifest "$e" "epic/x" "per-ticket" "manual" \
    "$(printf '%s\n' "$@" | jq -R -s -c 'split("\n") | map(select(length > 0))')" >/dev/null
  REPOS_ROOT="$R" stamp_epic_dispatch "$e" >/dev/null
}

child() { # <tid> <epic> [blocker...]
  local tid="$1" e="$2" p
  shift 2
  REPOS_ROOT="$R" write_ticket_manifest "$tid" "$e" bug \
    "$(printf '%s\n' "$@" | jq -R -s -c 'split("\n") | map(select(length > 0))')" >/dev/null
  p=$(REPOS_ROOT="$R" get_ticket_manifest_path "$tid")
  jq -c '.ready = {status: "ready", checked_at: "2026-01-01T00:00:00Z", missing: [], advisory: [], waived: {}}' \
    "$p" >"$p.tmp" && mv "$p.tmp" "$p"
}

field() { # <tid> <field>
  REPOS_ROOT="$R" get_ticket_manifest_field "$1" "$2" 2>/dev/null
}

set_field() { # <tid> <jq assignment>
  local p
  p=$(REPOS_ROOT="$R" get_ticket_manifest_path "$1")
  jq -c "$2" "$p" >"$p.tmp" && mv "$p.tmp" "$p"
}

done_log() { # <tid>: a finished run with no pull request (done)
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >>"$WS/$1-pipeline.log"
}

# fleetd's answer to GET /health, by name:
#   new      capabilities holds queue-waits
#   old      an answer without it (an older fleetd)
#   silent   no answer (curl 7: nobody listens; a busy fleetd is curl 28)
HEALTH_NEW='fleetd_http() { [ "$2" = /health ] && echo "{\"status\":\"ok\",\"capabilities\":[\"queue-waits\"]}"; }'
HEALTH_OLD='fleetd_http() { [ "$2" = /health ] && echo "{\"status\":\"ok\"}"; }'
HEALTH_SILENT='fleetd_http() { return 28; }'

# dispatch <health stub> [args...]: fleet_dispatch_initiative E-1 in a new
# shell with no agent names. OUT: its stdout and stderr.
dispatch() {
  local stub="$1"
  shift
  OUT=$(env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
    REPOS_ROOT="$R" FLEET_INSTANCE_ID=t FLEET_PIPELINE_LOG_DIR="$WS" \
    TICKET_LIB_SYNC_CHECK=off FLEET_DRY_RUN="${DRY:-false}" \
    FLEET_MAX_CONCURRENT="${MAXC:-3}" FLEET_EPIC_BRANCH_SYNC=false \
    bash -c "
      source '$LIB/fleet-dispatch.sh' >/dev/null 2>&1
      get_issue() { return 1; }
      $stub
      fleet_dispatch_initiative E-1 '$WS' $*
    " 2>&1)
}

entry() { # <tid>: the ticket's queue entry, compact JSON
  [ -f "$Q" ] && jq -c --arg t "$1" 'select(.tid == $t)' "$Q" 2>/dev/null
}

qlen() { # entries in the queue; 0 when there is no queue file
  if [ -f "$Q" ]; then jq -s 'length' "$Q"; else echo 0; fi
}

count_entries() { # <tid>
  if [ -f "$Q" ]; then jq -s --arg t "$1" '[.[] | select(.tid == $t)] | length' "$Q"; else echo 0; fi
}

# A live process whose command line holds fleetd/__main__.py, and the
# switch file that names it (with its start time, or another).
sleeper() {
  mkdir -p "$WORK/fake/fleetd"
  [ -f "$WORK/fake/fleetd/__main__.py" ] || echo 'import time; time.sleep(120)' >"$WORK/fake/fleetd/__main__.py"
  python3 "$WORK/fake/fleetd/__main__.py" &
  SLEEPERS+=($!)
  SLEEPER=$!
  local n=0
  while [ ! -r "/proc/$SLEEPER/cmdline" ] || ! tr '\0' ' ' <"/proc/$SLEEPER/cmdline" | grep -q 'fleetd/__main__.py'; do
    n=$((n + 1))
    [ "$n" -gt 50 ] && break
    sleep 0.1
  done
}
start_of() {
  local stat
  stat=$(cat "/proc/$1/stat")
  printf '%s\n' "${stat##*) }" | awk '{print $20}'
}
switch() { # <dir> <pid> <start>
  printf 'FLEETD_PID=%s\nFLEETD_START=%s\n' "$2" "$3" >"$1/fleetd-queue-waits.on"
}

# ── 1. The fault: a blocked child is queued to wait, and stays ──────────────
fresh
epic E-1 T-1 T-2
child T-1 E-1
child T-2 E-1 T-0
dispatch "$HEALTH_NEW"
e2=$(entry T-2)
if jq -e '.wait_for_blockers == true and .reason == "planned-dispatch from E-1" and (has("by") | not)' <<<"$e2" >/dev/null 2>&1 &&
  [ "$(field T-2 dispatch)" = true ] &&
  grep -q '^  waiting T-2 (queued; waits for T-0: not yet Done)$' <<<"$OUT" &&
  grep -q '^  enqueued T-1 ' <<<"$OUT" &&
  tail -1 <<<"$OUT" | grep -q '^fleet_dispatch: resumed 0 | dead-lettered 0 | blocked 0 | not_ready 0 | waiting 1 | enqueued 1 ticket(s) for E-1$'; then
  ok "a blocked child is queued with wait_for_blockers, stamped, and named"
else
  fail "queued to wait: $e2 | $OUT"
fi
before=$(cat "$Q")
dispatch "$HEALTH_NEW"
if [ "$(cat "$Q")" = "$before" ] && ! grep -q 'waiting T-2\|requeued' <<<"$OUT"; then
  ok "a repeat dispatch changes nothing"
else
  fail "repeat: $OUT | $(cat "$Q")"
fi
dispatch "$HEALTH_NEW" --auto
if [ "$(cat "$Q")" = "$before" ]; then ok "the auto sweep finds the child queued"; else fail "auto: $OUT"; fi

# ── 2. The capability, in its order ─────────────────────────────────────────
# --queue-waits: fleetd's own call; nothing is asked.
fresh
epic E-1 T-2
child T-2 E-1 T-0
dispatch 'fleetd_http() { echo asked >"'"$WS"'/asked"; return 7; }' --queue-waits
if [ ! -e "$WS/asked" ] && jq -e '.wait_for_blockers == true' <<<"$(entry T-2)" >/dev/null 2>&1; then
  ok "--queue-waits: queued to wait, fleetd not asked"
else
  fail "--queue-waits: $OUT"
fi

# An older fleetd answers without the capability: today's skip, even with a
# live switch file (an answer is never overridden by a file).
sleeper
fresh
epic E-1 T-2
child T-2 E-1 T-0
switch "$WS" "$SLEEPER" "$(start_of "$SLEEPER")"
dispatch "$HEALTH_OLD"
if [ ! -f "$Q" ] && [ "$(field T-2 dispatch)" != true ] &&
  grep -q '^  not queued T-2 (blocked; the running fleetd does not hold waiting entries)$' <<<"$OUT" &&
  grep -q '^  blocked T-2$' <<<"$OUT" && grep -q 'without the queue-waits capability' <<<"$OUT" &&
  grep -q 'blocked by T-0 (not yet Done) — skipping' <<<"$OUT" &&
  tail -1 <<<"$OUT" | grep -q '^fleet_dispatch: resumed 0 | dead-lettered 0 | blocked 1 | not_ready 0 | enqueued 0 ticket(s) for E-1$'; then
  ok "an older fleetd that answers: skipped as before"
else
  fail "old fleetd: $OUT"
fi

# No answer, and the switch file names the live fleetd: queued, with a line
# that says fleetd was busy or not answering.
rm -f "$Q"
set_field T-2 '.dispatch = false'
dispatch "$HEALTH_SILENT"
if jq -e '.wait_for_blockers == true' <<<"$(entry T-2)" >/dev/null 2>&1 &&
  grep -q 'fleetd was busy or not answering GET /health within 3s; fleetd-queue-waits.on names the running fleetd' <<<"$OUT"; then
  ok "no answer, a live switch file: queued to wait, and said so"
else
  fail "busy fleetd: $OUT"
fi

# No answer and a stale switch file (another start time, then a dead pid,
# then none): today's skip.
for how in other-start dead-pid none; do
  rm -f "$Q"
  set_field T-2 '.dispatch = false'
  case "$how" in
  other-start) switch "$WS" "$SLEEPER" 1 ;;
  dead-pid)
    sh -c 'exit 0' &
    dead=$!
    wait "$dead"
    switch "$WS" "$dead" 1
    ;;
  none) rm -f "$WS/fleetd-queue-waits.on" ;;
  esac
  dispatch "$HEALTH_SILENT"
  if [ ! -f "$Q" ] && grep -q '^  not queued T-2 (blocked; the running fleetd does not hold waiting entries)$' <<<"$OUT" &&
    grep -q 'fleetd was busy or not answering GET /health within 3s, and fleetd-queue-waits.on names no running fleetd' <<<"$OUT"; then
    ok "no answer, switch file $how: skipped as before"
  else
    fail "switch $how: $OUT"
  fi
done

# The real fleetd-http.sh, nobody listening (an old fleetd that is not
# running): today's skip.
rm -f "$Q"
OUT=$(env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID REPOS_ROOT="$R" FLEET_INSTANCE_ID=t \
  FLEET_PIPELINE_LOG_DIR="$WS" TICKET_LIB_SYNC_CHECK=off FLEETD_BIND=127.0.0.1 FLEETD_PORT=9 \
  FLEETD_LISTEN= FLEET_EPIC_BRANCH_SYNC=false bash -c "
    source '$LIB/fleet-dispatch.sh' >/dev/null 2>&1
    get_issue() { return 1; }
    fleet_dispatch_initiative E-1 '$WS'
  " 2>&1)
if [ ! -f "$Q" ] && grep -q '^  not queued T-2 (blocked' <<<"$OUT"; then
  ok "no fleetd at all: skipped as before"
else
  fail "no fleetd: $OUT"
fi

# Split layout: the switch file is found in the control directory.
fresh
epic E-1 T-2
child T-2 E-1 T-0
mkdir -p "$WS/control"
switch "$WS/control" "$SLEEPER" "$(start_of "$SLEEPER")"
OUT=$(env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID REPOS_ROOT="$R" FLEET_INSTANCE_ID=t \
  FLEET_PIPELINE_LOG_DIR="$WS" FLEET_CONTROL_STATE_DIR="$WS/control" \
  FLEET_WORKER_EXCHANGE_DIR="$WS/exchange" TICKET_LIB_SYNC_CHECK=off FLEET_EPIC_BRANCH_SYNC=false bash -c "
    source '$LIB/fleet-dispatch.sh' >/dev/null 2>&1
    get_issue() { return 1; }
    $HEALTH_SILENT
    fleet_dispatch_initiative E-1 '$WS'
  " 2>&1)
if jq -e 'select(.tid == "T-2") | .wait_for_blockers == true' "$WS/control/fleet-t-spawn-queue.jsonl" >/dev/null 2>&1; then
  ok "split layout: the switch file in the control directory"
else
  fail "split: $OUT"
fi

# ── 3. Capacity: waiting entries take no slot ───────────────────────────────
fresh
epic E-1 T-1 T-2 T-3 T-4 T-5
child T-1 E-1
child T-2 E-1 T-1
child T-3 E-1 T-2
child T-4 E-1 T-3
child T-5 E-1 T-4
MAXC=1 dispatch "$HEALTH_NEW"
if [ "$(jq -s '[.[] | select(.wait_for_blockers == true)] | length' "$Q")" = 4 ] &&
  jq -e 'select(.tid == "T-1") | (.wait_for_blockers // false) == false' "$Q" >/dev/null &&
  [ "$(wc -l <"$Q")" = 5 ]; then
  ok "a chain of five, one slot: T-1 queued, four wait"
else
  fail "chain of five: $OUT | $(cat "$Q" 2>/dev/null)"
fi
# A later ready child of the epic still gets the one slot once T-1 is gone.
jq -c 'select(.tid != "T-1")' "$Q" >"$Q.tmp" && mv "$Q.tmp" "$Q"
set_field T-1 '.stage = "In Progress"'
REPOS_ROOT="$R" write_epic_manifest E-1 "epic/x" "per-ticket" "manual" '["T-1","T-2","T-3","T-4","T-5","T-6"]' >/dev/null
REPOS_ROOT="$R" stamp_epic_dispatch E-1 >/dev/null
child T-6 E-1
MAXC=1 dispatch "$HEALTH_NEW"
if [ "$(count_entries T-6)" = 1 ] && grep -q 'can enqueue up to 1' <<<"$OUT"; then
  ok "four waiting entries leave the epic's slot free"
else
  fail "slot: $OUT"
fi

# ── 4. Lost children ────────────────────────────────────────────────────────
# Stop, then resume: the chain of three is queued again, never with the
# person mark, even from a person's dispatch.
fresh
epic E-1 T-1 T-2 T-3
child T-1 E-1
child T-2 E-1 T-1
child T-3 E-1 T-2
dispatch "$HEALTH_NEW" --by-person
first=$(cat "$Q")
OUT=$(env -u CLAUDE_CODE_SESSION_ID REPOS_ROOT="$R" FLEET_INSTANCE_ID=t FLEET_PIPELINE_LOG_DIR="$WS" \
  TICKET_LIB_SYNC_CHECK=off bash -c "source '$LIB/fleet-dispatch.sh' >/dev/null 2>&1; fleet_stop_initiative E-1 test '$WS'" 2>&1)
if [ "$(qlen)" = 0 ] && [ -f "$WS/stop-E-1.json" ] &&
  [ "$(jq -s '[.[] | select(.by == "person")] | length' <<<"$first")" = 3 ]; then
  ok "a person's dispatch marks its three entries; the stop purges them"
else
  fail "stop: $OUT | $first"
fi
# Stopped: no lost finding.
det=$(REPOS_ROOT="$R" FLEET_INSTANCE_ID=t bash -c "source '$LIB/fleet-detect.sh' >/dev/null 2>&1; _fleet_scan_initiative_dispatch '$WS'" 2>/dev/null)
if jq -e '.severity == 0 and (.findings | test("lost") | not)' <<<"$det" >/dev/null; then
  ok "a stopped epic gives no lost finding"
else
  fail "stopped detector: $det"
fi
dispatch "$HEALTH_NEW" --resume --by-person
if [ "$(qlen)" = 3 ] &&
  [ "$(jq -s '[.[] | select(has("by"))] | length' "$Q")" = 0 ] &&
  jq -e 'select(.tid == "T-1") | (.wait_for_blockers // false) == false' "$Q" >/dev/null &&
  [ "$(jq -s '[.[] | select(.wait_for_blockers == true)] | length' "$Q")" = 2 ] &&
  [ "$(grep -c '^  requeued T-' <<<"$OUT")" = 3 ] &&
  tail -1 <<<"$OUT" | grep -q '| waiting 2 | requeued 3 | enqueued 0 ticket(s) for E-1$'; then
  ok "stop then --resume: all three queued again, none with the person mark"
else
  fail "resume: $OUT | $(cat "$Q")"
fi

# A deleted queue file: the detector says lost, the next dispatch queues
# them again.
rm -f "$Q"
det=$(REPOS_ROOT="$R" FLEET_INSTANCE_ID=t bash -c "source '$LIB/fleet-detect.sh' >/dev/null 2>&1; _fleet_scan_initiative_dispatch '$WS'" 2>/dev/null)
if jq -e '.severity == 1 and (.findings == "3 lost: E-1(3)")' <<<"$det" >/dev/null; then
  ok "a deleted queue file: the detector says 3 lost"
else
  fail "lost detector: $det"
fi
dispatch "$HEALTH_NEW"
if [ "$(qlen)" = 3 ]; then ok "the next dispatch queues the lost three again"; else fail "requeue: $OUT"; fi
det=$(REPOS_ROOT="$R" FLEET_INSTANCE_ID=t bash -c "source '$LIB/fleet-detect.sh' >/dev/null 2>&1; _fleet_scan_initiative_dispatch '$WS'" 2>/dev/null)
if jq -e '.severity == 0 and .findings == "2 waiting: E-1(2)"' <<<"$det" >/dev/null; then
  ok "the detector then says 2 waiting, at severity 0"
else
  fail "waiting detector: $det"
fi

# Never queued again: a ticket past the first stage (Done, in review,
# Canceled) with no log; one with an outbox, a log, a run file, or a live
# worker of its own.
fresh
epic E-1 T-1 T-2 T-3 T-4 T-5 T-6 T-7
for t in T-1 T-2 T-3 T-4 T-5 T-6 T-7; do
  child "$t" E-1
  REPOS_ROOT="$R" stamp_ticket_dispatch "$t" >/dev/null
done
set_field T-1 '.stage = "Done"'
set_field T-2 '.stage = "Review"'
set_field T-3 '.stage = "Canceled"'
echo '{"seq":1}' >"$WS/T-4-outbox.jsonl"
echo '{"seq":0}' >"$WS/.T-5-outbox-origin.json"
echo "2026-01-01T00:00:00Z|EXEC|exec|start|x" >"$WS/T-6-pipeline.log"
echo '{"pid":0}' >"$(REPOS_ROOT="$R" FLEET_INSTANCE_ID=t bash -c "source '$LIB/fleet-config.sh' >/dev/null 2>&1; _fleet_run_file T-7 '$WS'")"
dispatch "$HEALTH_NEW"
if [ ! -s "$Q" ] && ! grep -q 'requeued\|lost' <<<"$OUT"; then
  ok "Done, Review, Canceled, an outbox, an origin file, a log, a run file: never queued again"
else
  fail "never requeue: $OUT | $(cat "$Q" 2>/dev/null)"
fi
det=$(REPOS_ROOT="$R" FLEET_INSTANCE_ID=t bash -c "source '$LIB/fleet-detect.sh' >/dev/null 2>&1; _fleet_scan_initiative_dispatch '$WS'" 2>/dev/null)
if jq -e '.severity == 0 and (.findings | test("lost") | not)' <<<"$det" >/dev/null; then
  ok "none of them is lost to the detector"
else
  fail "detector never-lost: $det"
fi

# Only a stamp that says this version wrote it (`dispatched_at`, a strict ISO
# time) makes a child that never started lost. A stageless child stamped
# before (it may have finished before manifests had a stage, its log left in
# an old directory) is never queued again; with the field, a stage of
# `Backlog` is lost as no stage is. A phase worker's run file is a start.
fresh
epic E-1 T-1 T-2 T-3 T-4 T-5
for t in T-1 T-2 T-3 T-4 T-5; do child "$t" E-1; done
set_field T-1 '.dispatch = true'
mkdir -p "$WORK/old-logs"
echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >"$WORK/old-logs/T-1-pipeline.log"
set_field T-2 '.dispatch = true | .dispatched_at = "yesterday"'
REPOS_ROOT="$R" stamp_ticket_dispatch T-3 >/dev/null
set_field T-3 '.stage = "Backlog"'
REPOS_ROOT="$R" stamp_ticket_dispatch T-4 >/dev/null
REPOS_ROOT="$R" stamp_ticket_dispatch T-5 >/dev/null
echo '{"pid":0}' >"$WS/T-5-implement-run.json"
at=$(field T-4 dispatched_at)
dispatch "$HEALTH_NEW"
if [[ "$at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] &&
  [ "$(count_entries T-1)" = 0 ] && [ "$(count_entries T-2)" = 0 ] && [ "$(count_entries T-5)" = 0 ] &&
  [ "$(count_entries T-3)" = 1 ] && [ "$(count_entries T-4)" = 1 ] &&
  [ "$(grep -c '^  requeued T-' <<<"$OUT")" = 2 ]; then
  ok "lost only with dispatched_at: a stageless child stamped before (log elsewhere) and a phase run file are not"
else
  fail "dispatched_at: at=$at | $OUT | $(cat "$Q" 2>/dev/null)"
fi
rm -f "$Q"
det=$(REPOS_ROOT="$R" FLEET_INSTANCE_ID=t bash -c "source '$LIB/fleet-detect.sh' >/dev/null 2>&1; _fleet_scan_initiative_dispatch '$WS'" 2>/dev/null)
if jq -e '.findings == "2 lost: E-1(2)"' <<<"$det" >/dev/null; then
  ok "the detector counts the same two"
else
  fail "detector dispatched_at: $det"
fi

# A phase worker of the ticket runs: not lost.
fresh
child T-9 E-1
REPOS_ROOT="$R" stamp_ticket_dispatch T-9 >/dev/null
lost_rc() {
  REPOS_ROOT="$R" FLEET_INSTANCE_ID=t bash -c "source '$LIB/fleet-dispatch.sh' >/dev/null 2>&1; _fleet_child_lost T-9 '$WS' '$Q'"
  echo $?
}
before_rc=$(lost_rc)
bash -c 'exec -a "claude -p /ticket-auto-pipeline:ticket-appraise T-9 --auto" sleep 30' &
SLEEPERS+=($!)
sleep 0.3
if [ "$before_rc" = 0 ] && [ "$(lost_rc)" = 1 ]; then
  ok "a running phase worker of the ticket: not lost"
else
  fail "phase worker: before=$before_rc"
fi

# The first stage is workflow.json's initial_state.
init=$(jq -r '.initial_state' "$DIR/../ticket-auto-pipeline/skills/ticket-flow/workflow.json")
have=$(bash -c "source '$LIB/fleet-config.sh' >/dev/null 2>&1; echo \"\$_FLEET_INITIAL_STAGE\"")
if [ -n "$init" ] && [ "$init" = "$have" ]; then ok "the first stage is workflow.json's ($init)"; else fail "initial stage: '$init' '$have'"; fi

# ── 5. Dry run: the same lines with "would", nothing written ────────────────
fresh
epic E-1 T-1 T-2
child T-1 E-1
child T-2 E-1 T-0
DRY=true dispatch "$HEALTH_NEW"
if [ ! -e "$Q" ] && [ "$(field T-2 dispatch)" != true ] &&
  grep -q '^  would wait T-2 (would be queued; waits for T-0: not yet Done)$' <<<"$OUT" &&
  tail -1 <<<"$OUT" | grep -q '^\[DRY-RUN\] would resume 0 | blocked 0 | not_ready 0 | waiting 1 | would enqueue 1 ticket(s) for E-1$'; then
  ok "dry run: would wait, nothing written"
else
  fail "dry run: $OUT"
fi
REPOS_ROOT="$R" stamp_ticket_dispatch T-1 >/dev/null
DRY=true dispatch "$HEALTH_NEW"
if [ ! -e "$Q" ] && grep -q '^  would requeue T-1$' <<<"$OUT" &&
  grep -q '\[DRY-RUN\] would enqueue: .*"T-1"' <<<"$OUT"; then
  ok "dry run: would requeue a lost child"
else
  fail "dry run lost: $OUT"
fi

# ── 6. detect_blocked_by: unblocked only when every blocker is done ─────────
fresh
epic E-1 T-3
child T-3 E-1 T-1 T-2
echo "2026-01-01T00:00:00Z|EXEC|exec|start|x" >"$WS/T-3-pipeline.log"
done_log T-1
sev=$(REPOS_ROOT="$R" bash -c "source '$LIB/fleet-detect.sh' >/dev/null 2>&1; detect_blocked_by T-3 '$WS'" 2>/dev/null)
done_log T-2
sev2=$(REPOS_ROOT="$R" bash -c "source '$LIB/fleet-detect.sh' >/dev/null 2>&1; detect_blocked_by T-3 '$WS'" 2>/dev/null)
if [ "$sev" = 0 ] && [ "$sev2" = 1 ]; then
  ok "detect_blocked_by: one of two done is not unblocked; both are"
else
  fail "detect_blocked_by: $sev $sev2"
fi

# ── 7. fleetd answers GET /health with another HTTP status (rc 106) ──────────
# fleetd-http.sh: "106  fleetd answered with another HTTP status (the body is
# still printed)". This pins what the dispatch does with such an answer TODAY
# (whether an erroring fleetd should be read as "an older fleetd" is the
# owner's to decide): a JSON object is an answer like any other, so the
# switch file is not asked; a body that is no JSON object is no answer, so
# the switch file decides.
HEALTH_106_ERR='fleetd_http() { echo "{\"error\":\"x\"}"; return 106; }'
HEALTH_106_NEW='fleetd_http() { echo "{\"status\":\"error\",\"capabilities\":[\"queue-waits\"]}"; return 106; }'
HEALTH_106_TEXT='fleetd_http() { echo "<html>Internal Server Error</html>"; return 106; }'

# A JSON error body, with a live switch file: skipped as for an older fleetd.
sleeper
fresh
epic E-1 T-2
child T-2 E-1 T-0
switch "$WS" "$SLEEPER" "$(start_of "$SLEEPER")"
dispatch "$HEALTH_106_ERR"
if [ ! -f "$Q" ] && [ "$(field T-2 dispatch)" != true ] &&
  grep -q '^  not queued T-2 (blocked; the running fleetd does not hold waiting entries)$' <<<"$OUT" &&
  grep -q 'answered GET /health without the queue-waits capability' <<<"$OUT" &&
  ! grep -q 'fleetd-queue-waits.on' <<<"$OUT"; then
  ok "rc 106 with a JSON object and no capability: skipped, the switch file is not asked"
else
  fail "106 error body: $OUT | $(cat "$Q" 2>/dev/null)"
fi

# A JSON body that names the capability: queued to wait, no switch file needed.
fresh
epic E-1 T-2
child T-2 E-1 T-0
dispatch "$HEALTH_106_NEW"
if jq -e '.wait_for_blockers == true' <<<"$(entry T-2)" >/dev/null 2>&1 &&
  ! grep -q 'fleetd-queue-waits.on' <<<"$OUT"; then
  ok "rc 106 with the capability in the body: queued to wait"
else
  fail "106 capability body: $OUT"
fi

# A body that is no JSON: no answer. The live switch file says yes ...
fresh
epic E-1 T-2
child T-2 E-1 T-0
switch "$WS" "$SLEEPER" "$(start_of "$SLEEPER")"
dispatch "$HEALTH_106_TEXT"
if jq -e '.wait_for_blockers == true' <<<"$(entry T-2)" >/dev/null 2>&1 &&
  grep -q 'fleetd-queue-waits.on names the running fleetd' <<<"$OUT"; then
  ok "rc 106 with a body that is no JSON: the live switch file decides (queued)"
else
  fail "106 text body, live switch: $OUT"
fi

# ... and with no switch file the child is skipped, with the no-answer reason.
fresh
epic E-1 T-2
child T-2 E-1 T-0
dispatch "$HEALTH_106_TEXT"
if [ ! -f "$Q" ] && grep -q '^  not queued T-2 ' <<<"$OUT" &&
  grep -q 'fleetd-queue-waits.on names no running fleetd' <<<"$OUT" &&
  ! grep -q 'without the queue-waits capability' <<<"$OUT"; then
  ok "rc 106 with a body that is no JSON, no switch file: skipped as no answer"
else
  fail "106 text body, no switch: $OUT"
fi

echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
