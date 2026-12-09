#!/usr/bin/env bash
# test-fleet-detect-log-refused.sh — a pipeline log this side does not read
# (a symbolic link, a dangling link, a FIFO, a directory) is "no decision" in
# the bash detectors and the monitor (control-trust-audit, PR 5 review M1).
#
# Three guard modes, each a fresh shell that sources the real library:
#   real  the guard as shipped (wz_guard from ticket-auto-pipeline's log-dir.sh)
#   open  a fleet_log_refused that refuses nothing: the read path before the guard
#   none  no wz_guard at all: this fleet-controller beside an older pipeline
#         lib, the normal state between two plugin updates
#
# Covers:
#   1. Ordinary files: fleet_detect_all prints the same JSON in all three
#      modes, store off and store on.
#   2. Refused logs, store off: in no count, no row in `pipelines`, listed
#      under `log_unreadable`; the ordinary rows do not change. In mode open
#      the linked log is a KILL row, which is what the guard must not become.
#   3. Mode none with the same files: the output of mode open, and one stderr
#      line per scan.
#   4. Every per-ticket detector answers 0 for a refused log.
#   5. The monitor calls neither the kill nor the restart function for a
#      refused log, also when a row for it says severity 2 or 3.
#   6. fleet_ticket_terminal_state answers "unreadable"; reconcile leaves it.
#   7. Store on, log replaced by a link after ingest: still no decision.
#
# Run: bash fleet-controller/lib/tests/test-fleet-detect-log-refused.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FLEET_DIR="$(cd "$LIB_DIR/.." && pwd)"

PASS=0
FAIL=0
pass() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "FAIL: $1: $2"
  FAIL=$((FAIL + 1))
}
expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME"
unset REPOS_ROOT FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR LINEAR_API_KEY

_iso() { date -u -d "@$(($(date -u +%s) - $1))" +%Y-%m-%dT%H:%M:%SZ; }

# A log with a failed step and no outcome, last entry <age> seconds ago.
_stale_log() { # file age
  {
    echo "$(_iso $(($2 + 30)))|META|schema|info|1"
    echo "$(_iso $(($2 + 20)))|IMPLEMENT|implement|waiting|spawned"
    echo "$(_iso "$2")|IMPLEMENT|build|fail|tests failed"
  } >"$1"
}
_fresh_log() { # file
  {
    echo "$(_iso 30)|META|schema|info|1"
    echo "$(_iso 20)|APPRAISE|appraise|waiting|spawned"
    echo "$(_iso 10)|APPRAISE|appraise|done|ok"
  } >"$1"
}

# _ws <dir> — two ordinary tickets.
_ws() {
  mkdir -p "$1"
  _stale_log "$1/OLD-1-pipeline.log" 360000
  _fresh_log "$1/OK-1-pipeline.log"
}
# _plant <dir> — the four refused shapes.
_plant() {
  mkdir -p "$TMP/elsewhere"
  _stale_log "$TMP/elsewhere/real.log" 360000
  ln -s "$TMP/elsewhere/real.log" "$1/LNK-1-pipeline.log"
  ln -s "$TMP/elsewhere/absent.log" "$1/DNG-1-pipeline.log"
  mkfifo "$1/FIF-1-pipeline.log"
  mkdir "$1/DIR-1-pipeline.log"
  # Side files that make three engines fire for LNK-1 when its log is read:
  # an exhaustion gate (detect_loops 3), three tool errors
  # (detect_tool_errors 2), an old outbox entry (detect_outbox_staleness 1).
  echo "$(_iso 50)|gate|verify-exhausted|fired|cap" >"$1/LNK-1-heartbeat.log"
  {
    echo "$(_iso 3000)|Bash|timeout|IMPLEMENT|a"
    echo "$(_iso 2000)|Edit|denied|IMPLEMENT|b"
    echo "$(_iso 1000)|Read|missing|IMPLEMENT|c"
  } >"$1/LNK-1-tool-errors.log"
  echo '{"seq":1,"tid":"LNK-1","ts":"2020-01-01T00:00:00Z","event":"x"}' >"$1/LNK-1-outbox.jsonl"
}
# _plant_m2 <dir> — a file with no read permission (not as root) and a file
# over the read limit (FLEET_LOG_READ_LIMIT_MB=1 in the run), plus one of
# exactly the limit, which is read.
NOT_ROOT=true
[ "$(id -u)" = "0" ] && NOT_ROOT=false
_plant_m2() {
  _stale_log "$1/BIG-1-pipeline.log" 360000
  head -c 1048576 /dev/zero | tr '\0' 'x' >>"$1/BIG-1-pipeline.log"
  echo >>"$1/BIG-1-pipeline.log"
  _stale_log "$1/LIM-1-pipeline.log" 360000
  local have pad
  have=$(wc -c <"$1/LIM-1-pipeline.log")
  pad=$((1048576 - have - 1))
  head -c "$pad" /dev/zero | tr '\0' 'x' >>"$1/LIM-1-pipeline.log"
  echo >>"$1/LIM-1-pipeline.log"
  if [ "$NOT_ROOT" = true ]; then
    _stale_log "$1/NOR-1-pipeline.log" 360000
    chmod 000 "$1/NOR-1-pipeline.log"
  fi
}

# run <real|open|none> <store:true|false> <workspace> <function> [args...]
# stdout of the call; stderr goes to $TMP/err.
run() {
  local mode="$1" store="$2" ws="$3"
  shift 3
  FLEET_STORE_ENABLE="$store" FLEET_PIPELINE_LOG_DIR="$ws" FLEET_STATE_DIR="$ws" timeout 120 bash -c '
    source "$1"
    case "$2" in
    open) fleet_log_refused() { return 1; } ;;
    none) unset -f wz_guard ;;
    esac
    shift 2
    "$@"' _ "$LIB_DIR/fleet-detect.sh" "$mode" "$@" 2>"$TMP/err" || true
}
_norm() { jq -cS 'del(.pipelines[]?.hb_age_secs) | del(.attention[]?.age_secs)'; }
_row() { jq -r --arg t "$2" '[.pipelines[] | select(.tid == $t) | "\(.severity)|\(.anomalies)"] | join(",")' <<<"$1"; }

_build_store() {
  python3 - "$FLEET_DIR" "$1" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from fleetd import store
st = store.open_store(sys.argv[2])
st.ingest_workspace(sys.argv[2])
st.close()
PY
}

echo "1. ordinary files: the same output in every mode"
A="$TMP/a"
_ws "$A"
base=$(run open false "$A" fleet_detect_all "$A" | _norm)
expect "1: two pipelines in the baseline" "2" "$(jq '.pipelines | length' <<<"$base")"
expect "1: store off, real = open" "$base" "$(run real false "$A" fleet_detect_all "$A" | _norm)"
expect "1: store off, none = open" "$base" "$(run none false "$A" fleet_detect_all "$A" | _norm)"
expect "1: no log_unreadable key" "false" "$(run real false "$A" fleet_detect_all "$A" | jq 'has("log_unreadable")')"
old_row=$(_row "$base" OLD-1)
case "$old_row" in
[23]\|*) pass "1: the stale ordinary log is still a kill row ($old_row)" ;;
*) fail "1: the stale ordinary log is still a kill row" "$old_row" ;;
esac

HAVE_STORE=false
if command -v sqlite3 >/dev/null 2>&1 && _build_store "$A" 2>/dev/null; then
  HAVE_STORE=true
  sbase=$(run open true "$A" fleet_detect_all "$A" | _norm)
  expect "1: store on, real = open" "$sbase" "$(run real true "$A" fleet_detect_all "$A" | _norm)"
  expect "1: store on, none = open" "$sbase" "$(run none true "$A" fleet_detect_all "$A" | _norm)"
else
  echo "SKIP: 2 store cases not run here, 5 more below (no sqlite3 command, or the store could not be built)"
fi

echo "2. refused logs, store off"
B="$TMP/b"
_ws "$B"
_plant "$B"
real=$(run real false "$B" fleet_detect_all "$B")
real_err=$(cat "$TMP/err")
open=$(run open false "$B" fleet_detect_all "$B")
case "$(_row "$open" LNK-1)" in
[23]\|*) pass "2: before the guard the linked log was a kill row" ;;
*) fail "2: before the guard the linked log was a kill row" "$(_row "$open" LNK-1)" ;;
esac
for t in LNK-1 DNG-1 FIF-1 DIR-1; do
  expect "2: $t has no row in pipelines" "" "$(_row "$real" "$t")"
done
expect "2: all four are listed" "DIR-1 DNG-1 FIF-1 LNK-1" \
  "$(jq -r '[.log_unreadable[].tid] | sort | join(" ")' <<<"$real")"
expect "2: reasons" "not-regular symlink not-regular symlink" \
  "$(jq -r '[.log_unreadable | sort_by(.tid)[] | .reason] | join(" ")' <<<"$real")"
expect "2: pipelines and summary are those of the ordinary files" \
  "$(jq -cS '{pipelines, summary}' <<<"$base")" "$(_norm <<<"$real" | jq -cS '{pipelines, summary}')"
expect "2: one stderr line per refused log" "4" "$(grep -c 'log unreadable' <<<"$real_err" || true)"

echo "3. no wz_guard (older pipeline lib): the same refusals, one note per scan"
none=$(run none false "$B" fleet_detect_all "$B")
none_err=$(cat "$TMP/err")
expect "3: none = real" "$(_norm <<<"$real")" "$(_norm <<<"$none")"
expect "3: one stderr note" "1" "$(grep -c 'wz_guard not found' <<<"$none_err" || true)"
expect "3: one stderr line per refused log" "4" "$(grep -c 'log unreadable' <<<"$none_err" || true)"
for t in LNK-1 DNG-1 FIF-1 DIR-1; do
  expect "3: $t has no row in pipelines" "" "$(_row "$none" "$t")"
done
for d in detect_phase_failures detect_stalls detect_zombies detect_loops detect_abandoned \
  detect_auto_mode_blocks detect_tool_errors detect_planner_feedback detect_runaway_calls \
  detect_human_hold detect_observer_findings detect_worker_api_errors detect_outbox_staleness; do
  for t in LNK-1 DNG-1 FIF-1 DIR-1; do
    expect "3: none $d $t" "0" "$(run none false "$B" "$d" "$t" "$B")"
  done
done

echo "4. every per-ticket detector answers 0"
for d in detect_phase_failures detect_stalls detect_zombies detect_loops detect_abandoned \
  detect_flow_failures detect_auto_mode_blocks detect_tool_errors detect_planner_feedback \
  detect_blocked_by detect_runaway_calls detect_human_hold detect_observer_findings \
  detect_worker_api_errors detect_outbox_staleness detect_epic_branch_ready; do
  for t in LNK-1 FIF-1; do
    expect "4: $d $t" "0" "$(run real false "$B" "$d" "$t" "$B")"
  done
done
expect "4: (open) detect_loops on the link is 3" "3" "$(run open false "$B" detect_loops LNK-1 "$B")"
expect "4: (open) detect_tool_errors on the link is 2" "2" "$(run open false "$B" detect_tool_errors LNK-1 "$B")"
expect "4: (open) detect_outbox_staleness on the link is 1" "1" "$(run open false "$B" detect_outbox_staleness LNK-1 "$B")"
expect "4: (open) detect_abandoned on the link is not 0" "true" \
  "$([ "$(run open false "$B" detect_abandoned LNK-1 "$B")" != "0" ] && echo true || echo false)"
expect "4: no history" "1" "$(
  FLEET_STORE_ENABLE=false bash -c 'source "$1" 2>/dev/null; _pipeline_has_history LNK-1 "$2"; echo $?' _ "$LIB_DIR/fleet-detect.sh" "$B" 2>/dev/null
)"

echo "5. the monitor never kills or restarts for a refused log"
# monitor <mode> <workspace> [fake-detect-json] — the tickets the kill and
# restart functions were called for, sorted.
monitor() {
  local mode="$1" ws="$2" fake="${3:-}"
  : >"$TMP/calls"
  FLEET_STORE_ENABLE=false FLEET_PIPELINE_LOG_DIR="$ws" FLEET_STATE_DIR="$ws" FLEET_AUTO_RESTART=true \
    CALLS="$TMP/calls" FAKE="$fake" timeout 120 bash -c '
    source "$1" >/dev/null 2>&1
    case "$2" in
    open) fleet_log_refused() { return 1; } ;;
    none) unset -f wz_guard ;;
    esac
    fleet_kill_pipeline() { echo "kill $1" >>"$CALLS"; }
    fleet_restart_pipeline() { echo "restart $1" >>"$CALLS"; return 1; }
    _spawn_restart() { echo "spawn $1" >>"$CALLS"; }
    fleet_render_dashboard_from_data() { :; }
    fleet_write_report_from_data() { :; }
    hb_fleet_action() { :; }
    fl_write() { :; }
    if [ -n "$FAKE" ]; then fleet_detect_all() { printf "%s\n" "$FAKE"; }; fi
    fleet_monitor_cycle "$3" >/dev/null 2>&1' _ "$LIB_DIR/fleet-monitor.sh" "$mode" "$ws" || true
  sort -u "$TMP/calls" | tr '\n' ' ' | sed 's/ $//'
}
calls_open=$(monitor open "$B")
case " $calls_open " in
*" LNK-1 "*) pass "5: before the guard the monitor acted on the linked log ($calls_open)" ;;
*) fail "5: before the guard the monitor acted on the linked log" "$calls_open" ;;
esac
calls_real=$(monitor real "$B")
case " $calls_real " in
*LNK-1* | *DNG-1* | *FIF-1* | *DIR-1*) fail "5: no call for a refused log" "$calls_real" ;;
*) pass "5: no call for a refused log" ;;
esac
case " $calls_real " in
*" OLD-1 "*) pass "5: the ordinary stale log is still acted on ($calls_real)" ;;
*) fail "5: the ordinary stale log is still acted on" "$calls_real" ;;
esac
fake='{"pipelines":[{"tid":"LNK-1","phase":"x","severity":2,"anomalies":"abandoned(S2)","hb_age_secs":1,"type":"pipeline"},{"tid":"FIF-1","phase":"x","severity":3,"anomalies":"stall(S3)","hb_age_secs":1,"type":"pipeline"}],"fleet_wide":[],"summary":{"total":2,"healthy":0,"warn":0,"kill":1,"restart":1},"attention":[]}'
expect "5: a severity 2 or 3 row for a refused log is not acted on" "" "$(monitor real "$B" "$fake")"

calls_none=$(monitor none "$B")
case " $calls_none " in
*LNK-1* | *DNG-1* | *FIF-1* | *DIR-1*) fail "5: no wz_guard: no call for a refused log" "$calls_none" ;;
*) pass "5: no wz_guard: no call for a refused log" ;;
esac
expect "5: no wz_guard: the same calls as with it" "$calls_real" "$calls_none"
expect "5: no wz_guard: a severity 2 or 3 row for a refused log is not acted on" "" "$(monitor none "$B" "$fake")"

echo "6. terminal state and reconcile"
state() {
  FLEET_STORE_ENABLE=false FLEET_PIPELINE_LOG_DIR="$B" bash -c '
    source "$1" >/dev/null 2>&1
    [ "$2" = open ] && fleet_log_refused() { return 1; }
    [ "$2" = none ] && unset -f wz_guard
    fleet_ticket_terminal_state "$3" "$4"' _ "$LIB_DIR/fleet-reconcile.sh" "$1" "$2" "$B/$2-pipeline.log" 2>/dev/null
}
expect "6: link" "unreadable" "$(state real LNK-1)"
expect "6: FIFO" "unreadable" "$(state real FIF-1)"
expect "6: ordinary, real = open" "$(state open OLD-1)" "$(state real OLD-1)"
expect "6: link, no wz_guard" "unreadable" "$(state none LNK-1)"
expect "6: FIFO, no wz_guard" "unreadable" "$(state none FIF-1)"
expect "6: ordinary, none = open" "$(state open OLD-1)" "$(state none OLD-1)"
rec=$(FLEET_STORE_ENABLE=false FLEET_PIPELINE_LOG_DIR="$B" FLEET_STATE_DIR="$B" FLEET_RECONCILE_DRY_RUN=true timeout 60 bash -c '
  source "$1" >/dev/null 2>&1
  fleet_reconcile_orphans "$2" 2>&1' _ "$LIB_DIR/fleet-reconcile.sh" "$B" 2>&1 || true)
case "$rec" in
*"LNK-1-pipeline.log — log unreadable, left alone"*) pass "6: reconcile leaves the linked log alone" ;;
*) fail "6: reconcile leaves the linked log alone" "$(head -5 <<<"$rec")" ;;
esac
case "$rec" in
*"LNK-1 —"* | *"tid=LNK-1"*) fail "6: reconcile makes no decision for it" "$(grep LNK-1 <<<"$rec" | head -3)" ;;
*) pass "6: reconcile makes no decision for it" ;;
esac

echo "7. store on, the log replaced by a link after ingest"
if [ "$HAVE_STORE" = true ]; then
  C="$TMP/c"
  _ws "$C"
  _stale_log "$C/LNK-1-pipeline.log" 360000
  _build_store "$C"
  mkdir -p "$TMP/moved"
  mv "$C/LNK-1-pipeline.log" "$TMP/moved/real.log"
  ln -s "$TMP/moved/real.log" "$C/LNK-1-pipeline.log"
  sreal=$(run real true "$C" fleet_detect_all "$C")
  sopen=$(run open true "$C" fleet_detect_all "$C")
  case "$(_row "$sopen" LNK-1)" in
  [23]\|*) pass "7: before the guard it was a kill row" ;;
  *) fail "7: before the guard it was a kill row" "$(_row "$sopen" LNK-1)" ;;
  esac
  expect "7: no row" "" "$(_row "$sreal" LNK-1)"
  expect "7: listed" "LNK-1" "$(jq -r '[.log_unreadable[]?.tid] | join(" ")' <<<"$sreal")"
  expect "7: the ordinary rows are the same" \
    "$(_norm <<<"$sopen" | jq -cS '[.pipelines[] | select(.tid != "LNK-1")]')" \
    "$(_norm <<<"$sreal" | jq -cS '.pipelines')"
  expect "7: detect_abandoned from store rows is 0" "0" "$(run real true "$C" detect_abandoned LNK-1 "$C")"
else
  echo "SKIP: 5 store cases not run (no sqlite3 command, or the store could not be built)"
fi

echo "8. a file that cannot be opened, a file over the read limit"
D="$TMP/d"
_ws "$D"
_plant_m2 "$D"
export FLEET_LOG_READ_LIMIT_MB=1
expect "8: the size of the at-limit file is the limit" "1048576" "$(wc -c <"$D/LIM-1-pipeline.log" | tr -d ' ')"
m2_open=$(run open false "$D" fleet_detect_all "$D")
case "$(_row "$m2_open" BIG-1)" in
[23]\|*) pass "8: before the guard the oversize log was a kill row" ;;
*) fail "8: before the guard the oversize log was a kill row" "$(_row "$m2_open" BIG-1)" ;;
esac
want_tids="BIG-1"
want_reasons="oversize"
if [ "$NOT_ROOT" = true ]; then
  want_tids="BIG-1 NOR-1"
  want_reasons="oversize error"
  case "$(_row "$m2_open" NOR-1)" in
  [23]\|*) pass "8: before the guard the unopenable log was a kill row" ;;
  *) fail "8: before the guard the unopenable log was a kill row" "$(_row "$m2_open" NOR-1)" ;;
  esac
else
  echo "SKIP: 3 no-read-permission cases not run (root reads every file)"
fi
for m in real none; do
  m2=$(run "$m" false "$D" fleet_detect_all "$D")
  expect "8: ($m) listed" "$want_tids" "$(jq -r '[.log_unreadable[].tid] | sort | join(" ")' <<<"$m2")"
  expect "8: ($m) reasons" "$want_reasons" "$(jq -r '[.log_unreadable | sort_by(.tid)[] | .reason] | join(" ")' <<<"$m2")"
  expect "8: ($m) no row for the oversize log" "" "$(_row "$m2" BIG-1)"
  expect "8: ($m) no row for the unopenable log" "" "$(_row "$m2" NOR-1)"
  case "$(_row "$m2" LIM-1)" in
  [23]\|*) pass "8: ($m) a file exactly at the limit is read (a kill row, as before)" ;;
  *) fail "8: ($m) a file exactly at the limit is read" "$(_row "$m2" LIM-1)" ;;
  esac
  expect "8: ($m) the at-limit row is the row before the guard" "$(_row "$m2_open" LIM-1)" "$(_row "$m2" LIM-1)"
  expect "8: ($m) detect_abandoned, oversize" "0" "$(run "$m" false "$D" detect_abandoned BIG-1 "$D")"
  [ "$NOT_ROOT" = true ] && expect "8: ($m) detect_abandoned, unopenable" "0" "$(run "$m" false "$D" detect_abandoned NOR-1 "$D")"
  calls=$(monitor "$m" "$D")
  case " $calls " in
  *BIG-1* | *NOR-1*) fail "8: ($m) the monitor makes no call for either" "$calls" ;;
  *) pass "8: ($m) the monitor makes no call for either" ;;
  esac
  case " $calls " in
  *" LIM-1 "*) pass "8: ($m) the monitor still acts on the at-limit log" ;;
  *) fail "8: ($m) the monitor still acts on the at-limit log" "$calls" ;;
  esac
done
calls=$(monitor open "$D")
case " $calls " in
*" BIG-1 "*) pass "8: before the guard the monitor acted on the oversize log" ;;
*) fail "8: before the guard the monitor acted on the oversize log" "$calls" ;;
esac
unset FLEET_LOG_READ_LIMIT_MB
expect "8: default limit (64 MiB): the 1 MiB file is read" "" \
  "$(run real false "$D" fleet_detect_all "$D" | jq -r '[.log_unreadable[]? | select(.tid == "BIG-1") | .tid] | join(" ")')"
for bad in 0 abc 1.5 -3 ""; do
  expect "8: FLEET_LOG_READ_LIMIT_MB='$bad' reads as the default" "67108864" \
    "$(FLEET_LOG_READ_LIMIT_MB="$bad" bash -c 'source "$1" 2>/dev/null; fleet_log_read_limit' _ "$LIB_DIR/fleet-detect.sh")"
done
expect "8: FLEET_LOG_READ_LIMIT_MB=2" "2097152" \
  "$(FLEET_LOG_READ_LIMIT_MB=2 bash -c 'source "$1" 2>/dev/null; fleet_log_read_limit' _ "$LIB_DIR/fleet-detect.sh")"
chmod 600 "$D/NOR-1-pipeline.log" 2>/dev/null || true

echo "9. a log replaced by a link in the middle of a scan is refused by the next reader"
S="$TMP/swap"
mkdir -p "$S"
printf '2026-07-07T10:00:00Z|META|schema|info|1\n2026-07-07T10:00:01Z|IMPLEMENT|implement|fail|first\n' >"$S/SWP-1-pipeline.log"
printf '2026-07-07T10:00:00Z|META|schema|info|1\n2026-07-07T10:00:01Z|IMPLEMENT|implement|fail|a\n2026-07-07T10:00:02Z|IMPLEMENT|implement|fail|b\n2026-07-07T10:00:03Z|IMPLEMENT|implement|fail|c\n' >"$S/elsewhere.txt"
swap=$(FLEET_STORE_ENABLE=false FLEET_PIPELINE_LOG_DIR="$S" FLEET_STATE_DIR="$S" timeout 120 bash -c '
  source "$1"
  ws="$2"
  fleet_log_scan begin
  # First engine: the file is an ordinary log and is read.
  if _pipeline_log_refused SWP-1 "$ws"; then echo "first=refused"; else echo "first=read"; fi
  echo "rows1=$(_pipeline_rows SWP-1 "$ws" | grep -c "|fail|")"
  echo "sev1=$(detect_phase_failures SWP-1 "$ws" | tail -1)"
  # A worker swaps the log for a link to a file with more failures.
  rm -f "$ws/SWP-1-pipeline.log"
  ln -s "$ws/elsewhere.txt" "$ws/SWP-1-pipeline.log"
  # Later engines of the same scan.
  if _pipeline_log_refused SWP-1 "$ws"; then echo "second=refused"; else echo "second=read"; fi
  echo "rows2=$(_pipeline_rows SWP-1 "$ws" | grep -c "|fail|")"
  echo "sev2=$(detect_phase_failures SWP-1 "$ws" | tail -1)"
  echo "sev3=$(detect_abandoned SWP-1 "$ws" | tail -1)"
  echo "reason=$(fleet_log_refused_reason "$ws/SWP-1-pipeline.log")"
  # A refusal is kept for the scan: putting a file back does not un-refuse.
  rm -f "$ws/SWP-1-pipeline.log"
  printf "2026-07-07T10:00:00Z|META|schema|info|1\n" >"$ws/SWP-1-pipeline.log"
  if _pipeline_log_refused SWP-1 "$ws"; then echo "third=refused"; else echo "third=read"; fi
  fleet_log_scan end
  if _pipeline_log_refused SWP-1 "$ws"; then echo "after=refused"; else echo "after=read"; fi
' _ "$LIB_DIR/fleet-detect.sh" "$S" 2>/dev/null || true)
_swap() { sed -n "s/^$1=//p" <<<"$swap"; }
expect "9: the first engine reads the ordinary log" "read" "$(_swap first)"
expect "9: and sees its one failure" "1" "$(_swap rows1)"
expect "9: after the swap the next reader refuses it" "refused" "$(_swap second)"
expect "9: no row is read through the link" "0" "$(_swap rows2)"
expect "9: phase failures: no decision" "0" "$(_swap sev2 | cut -d'|' -f1)"
expect "9: abandoned: no decision" "0" "$(_swap sev3 | cut -d'|' -f1)"
expect "9: the reason is the link" "symlink" "$(_swap reason)"
expect "9: a refusal stays for the scan" "refused" "$(_swap third)"
expect "9: and ends with it" "read" "$(_swap after)"

echo ""
echo "fleet-detect-log-refused: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
