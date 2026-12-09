#!/usr/bin/env bash
# test-fleet-detect-log-refused.sh — a pipeline log this side does not read
# (a symbolic link, a dangling link, a FIFO, a directory) is "no decision" in
# the bash detectors and the monitor (control-trust-audit, PR 5 review M1).
#
# Three guard modes, each a fresh shell that sources the real library:
#   real  the guard as shipped (wz_guard from ticket-auto-pipeline's log-dir.sh)
#   open  a wz_guard that allows everything: the read path before the guard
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
}

# run <real|open|none> <store:true|false> <workspace> <function> [args...]
# stdout of the call; stderr goes to $TMP/err.
run() {
  local mode="$1" store="$2" ws="$3"
  shift 3
  FLEET_STORE_ENABLE="$store" FLEET_PIPELINE_LOG_DIR="$ws" FLEET_STATE_DIR="$ws" timeout 60 bash -c '
    source "$1" 2>/dev/null
    case "$2" in
    open) wz_guard() { return 0; } ;;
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
  echo "SKIP: store cases (no sqlite3 or no store)"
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
    open) wz_guard() { return 0; } ;;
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
    [ "$2" = open ] && wz_guard() { return 0; }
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
  echo "SKIP: store cases"
fi

echo ""
echo "fleet-detect-log-refused: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
