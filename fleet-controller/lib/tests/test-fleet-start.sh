#!/usr/bin/env bash
# test-fleet-start.sh — bin/fleet-start.sh, a person's start of one ticket
# (dispatch-faults-everywhere R2, task 3.4): the guards and their exit codes,
# the new entry, the re-stamp of a queued entry under the queue lock.
#
# A person at a terminal is played with `script` (a pseudo-terminal); an
# agent session, a fleetd worker and no terminal are each refused with 4.

set -u

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
START="$DIR/bin/fleet-start.sh"
PASS=0
FAIL=0
fail() {
  echo "FAIL: $*"
  FAIL=$((FAIL + 1))
}
ok() {
  echo "PASS: $*"
  PASS=$((PASS + 1))
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
R="$WORK/repos"
LOGS="$WORK/logs"
mkdir -p "$R" "$LOGS"
QUEUE="$LOGS/fleet-t-spawn-queue.jsonl"

# Seed two ticket manifests: T-1 and T-2 (Canceled).
seed() {
  env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
    REPOS_ROOT="$R" bash -c "
    source '$DIR/lib/fleet-dispatch.sh'
    write_ticket_manifest T-1 E-1 bug '[]' >/dev/null
    write_ticket_manifest T-2 E-1 bug '[]' >/dev/null
  " >/dev/null 2>&1
  local m
  m=$(find "$R" -name manifest.json -path '*T-2*' | head -1)
  [ -n "$m" ] && jq '.stage = "Canceled"' "$m" >"$m.tmp" && mv "$m.tmp" "$m"
}
seed

# run <env assignments...> -- <args...>: without a terminal (a new session,
# stdin from /dev/null). Sets RC, OUT (stdout and stderr).
run() {
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    envs+=("$1")
    shift
  done
  shift
  OUT=$(env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
    REPOS_ROOT="$R" FLEET_PIPELINE_LOG_DIR="$LOGS" FLEET_INSTANCE_ID=t \
    TICKET_LIB_SYNC_CHECK=off "${envs[@]}" \
    setsid bash "$START" "$@" </dev/null 2>&1)
  RC=$?
}

# person <args...>: at a pseudo-terminal, no agent names.
person() {
  local cmd
  cmd=$(printf '%q ' env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
    REPOS_ROOT="$R" FLEET_PIPELINE_LOG_DIR="$LOGS" FLEET_INSTANCE_ID=t \
    TICKET_LIB_SYNC_CHECK=off bash "$START" "$@")
  OUT=$(script -qec "$cmd" /dev/null </dev/null 2>&1)
  RC=$?
  OUT=${OUT//$'\r'/}
}

# ── usage and bad ids: 2, nothing written ────────────────────────────────────
for args in '' '../x' '-x' 'T 1' 'T-1 T-2'; do
  # shellcheck disable=SC2086
  person $args
  if [ "$RC" = 2 ] && [ ! -e "$QUEUE" ]; then ok "usage '$args' -> 2"; else fail "usage '$args': rc=$RC $OUT"; fi
done
person T-9
if [ "$RC" = 2 ] && grep -q 'no ticket manifest' <<<"$OUT"; then ok "an unknown ticket -> 2"; else fail "unknown: rc=$RC $OUT"; fi

# ── an agent, a fleetd worker, no terminal: 4, nothing written ───────────────
for var in CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION; do
  cmd=$(printf '%q ' env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
    "$var=1" REPOS_ROOT="$R" FLEET_PIPELINE_LOG_DIR="$LOGS" FLEET_INSTANCE_ID=t \
    TICKET_LIB_SYNC_CHECK=off bash "$START" T-1)
  OUT=$(script -qec "$cmd" /dev/null </dev/null 2>&1)
  RC=$?
  if [ "$RC" = 4 ] && grep -q "$var" <<<"$OUT" && [ ! -e "$QUEUE" ]; then
    ok "$var at a terminal -> 4"
  else
    fail "$var: rc=$RC $OUT"
  fi
done
run -- T-1
if [ "$RC" = 4 ] && grep -q 'no terminal' <<<"$OUT" && [ ! -e "$QUEUE" ]; then
  ok "no terminal -> 4"
else
  fail "no terminal: rc=$RC $OUT"
fi

# ── Canceled: 3 ──────────────────────────────────────────────────────────────
person T-2
if [ "$RC" = 3 ] && [ ! -e "$QUEUE" ]; then ok "Canceled -> 3"; else fail "Canceled: rc=$RC $OUT"; fi

# ── a person: a new entry with the mark ──────────────────────────────────────
person T-1
if [ "$RC" = 0 ] && jq -se 'length == 1 and (.[0] | .tid == "T-1" and .reason == "person-start"
    and .by == "person" and .restarts == 0 and .dispatch_type == "initial"
    and .generation == 1 and ((.timestamp | fromdateiso8601) > (now - 120)))' "$QUEUE" >/dev/null; then
  ok "a person's start queues a marked entry"
else
  fail "new entry: rc=$RC $OUT $(cat "$QUEUE" 2>/dev/null)"
fi

# ── a queued entry: re-stamped, only by, timestamp and wait_for_blockers ─────
# change; a waiting entry no longer waits (dispatch-faults-everywhere B2).
printf '%s\n' \
  '{"tid":"T-0","reason":"x","timestamp":"2026-01-01T00:00:00Z"}' \
  'not json' \
  '{"tid":"T-1","reason":"planned-dispatch from E-1","timestamp":"2026-01-01T00:00:00Z","restarts":0,"dispatch_type":"initial","generation":3,"wait_for_blockers":true}' \
  >"$QUEUE"
before=$(cat "$QUEUE")
person T-1
want='{"tid":"T-1","reason":"planned-dispatch from E-1","restarts":0,"dispatch_type":"initial","generation":3,"wait_for_blockers":false}'
got=$(sed -n 3p "$QUEUE" | jq -c 'del(.by, .timestamp)')
if [ "$RC" = 0 ] && [ "$(sed -n 1,2p "$QUEUE")" = "$(sed -n 1,2p <<<"$before")" ] &&
  [ "$got" = "$want" ] && [ "$(wc -l <"$QUEUE")" = 3 ] &&
  sed -n 3p "$QUEUE" | jq -e '.by == "person" and .timestamp != "2026-01-01T00:00:00Z"' >/dev/null &&
  grep -q 're-stamp\|now carries' <<<"$OUT"; then
  ok "a queued entry is re-stamped; the other lines stay"
else
  fail "re-stamp: rc=$RC $OUT $(cat "$QUEUE")"
fi

# ── the lock is the writers' lock: held, nothing is written, 1 ───────────────
printf '%s\n' "$before" >"$QUEUE"
(
  exec 8>"$QUEUE.lock"
  flock 8
  sleep 4
) &
holder=$!
sleep 0.5
cmd=$(printf '%q ' env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
  REPOS_ROOT="$R" FLEET_PIPELINE_LOG_DIR="$LOGS" FLEET_INSTANCE_ID=t \
  FLEET_QUEUE_LOCK_TIMEOUT=1 TICKET_LIB_SYNC_CHECK=off bash "$START" T-1)
OUT=$(script -qec "$cmd" /dev/null </dev/null 2>&1)
RC=$?
wait "$holder"
if [ "$RC" = 1 ] && [ "$(cat "$QUEUE")" = "$before" ]; then ok "a held queue lock -> 1, nothing written"; else fail "lock: rc=$RC $OUT"; fi

# ── managed: 4, "Start it in the dashboard.", before any other check ────────
# A copy of the plugin's bin/ and lib/ whose deployment file is a scratch
# file and whose launcher answers managed.
T="$WORK/tree"
mkdir -p "$T/fleet-controller"
cp -R "$DIR/bin" "$DIR/lib" "$T/fleet-controller/"
ln -s "$(cd "$DIR/../ticket-auto-pipeline" && pwd)" "$T/ticket-auto-pipeline"
: >"$WORK/deployment.json"
sed -i "s|^_FLEET_DEPLOYMENT_FILE=.*|_FLEET_DEPLOYMENT_FILE='$WORK/deployment.json'|" \
  "$T/fleet-controller/lib/fleet-config.sh"
printf '#!/bin/sh\necho "two_user=1 managed=1 code=-"\n' >"$T/fleet-controller/bin/spawner-run"
rm -f "$QUEUE"
for how in person run; do
  START="$T/fleet-controller/bin/fleet-start.sh"
  if [ "$how" = person ]; then person T-1; else run -- T-1; fi
  if [ "$RC" = 4 ] && [ "$OUT" = "Start it in the dashboard." ] && [ ! -e "$QUEUE" ]; then
    ok "managed ($how) -> 4, in the dashboard"
  else
    fail "managed ($how): rc=$RC $OUT"
  fi
done
START="$DIR/bin/fleet-start.sh"

echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
