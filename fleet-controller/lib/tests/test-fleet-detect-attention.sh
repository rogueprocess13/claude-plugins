#!/usr/bin/env bash
# test-fleet-detect-attention.sh — PO-5: gate-stopped, exhausted and
# dead-lettered pipelines must stay visible in fleet_detect_all output and on
# the dashboard/report ("Needs attention"), with their reason. Completed and
# held pipelines must not be listed there.
# Usage: bash test-fleet-detect-attention.sh
# -u (nounset) intentionally omitted, same as test-fleet-detect.sh.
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

_line() {
  local dir="$1" tid="$2" phase="$3" step="$4" status="$5" msg="$6"
  local iso="${7:-2026-06-02T10:00:00Z}"
  echo "${iso}|${phase}|${step}|${status}|${msg}" >>"${dir}/${tid}-pipeline.log"
}

# A workspace with one ticket per terminal shape. FLEET_STORE_ENABLE=false
# and an isolated FLEET_STATE_DIR keep the detectors on the log files.
_build_workspace() {
  local ws="$1"
  _line "$ws" "CRE-1" "EXEC" "exec" "fail" "no artifact"
  _line "$ws" "CRE-1" "META" "gate-stop" "fail" "EXEC_NO_ARTIFACT"
  _line "$ws" "CRE-1" "META" "outcome" "info" "stopped: gate-stop EXEC_NO_ARTIFACT"

  _line "$ws" "CRE-2" "VERIFY" "verify" "fail" "VERIFY_EXHAUSTED"
  _line "$ws" "CRE-2" "META" "outcome" "info" "stopped: VERIFY_EXHAUSTED"

  _line "$ws" "CRE-3" "IMPLEMENT" "implement" "waiting" "agent launched"
  _line "$ws" "CRE-3" "META" "dead-letter" "warn" "reason=orphaned-after-max-restarts"

  _line "$ws" "CRE-4" "META" "outcome" "info" "completed: STEP_6"

  _line "$ws" "CRE-5" "GATE" "gate" "fail" "held: complex ticket"
  _line "$ws" "CRE-5" "META" "outcome" "info" "held: gate"
}

_detect_json() {
  local ws="$1"
  (
    export FLEET_STATE_DIR="$ws" FLEET_STORE_ENABLE=false
    source "$LIB_DIR/fleet-detect.sh" 2>/dev/null
    fleet_detect_all "$ws" 2>/dev/null
  )
}

# _held_by_store <answer of `spawner-run mode`> <kind> <db: good|bad|none>
# <bash text>: CRE-7 waits since five hours with no `held:` line; fleetd's
# store has it as held.
_held_by_store() {
  local mode="$1" kind="$2" db="$3" text="$4" ws old
  ws=$(mktemp -d)
  old=$(date -u -d '5 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _line "$ws" CRE-7 IMPLEMENT implement waiting "agent launched" "$old"
  echo "${old}|IMPLEMENT|watchdog|alive|x" >"$ws/CRE-7-heartbeat.log"
  case "$db" in
  good)
    PYTHONPATH="$LIB_DIR/.." python3 -c '
import sys
from fleetd import store
with store.FleetStore(store.store_path(sys.argv[1])) as st:
    for tid, kind in (("CRE-7", sys.argv[2]), ("CRE-77", "")):
        st.record_position(tid, "STEP_4")
        if kind:
            st.set_hold(tid, kind, "h")
' "$ws" "$kind"
    ;;
  bad) echo "no database" >"$ws/fleet-state.db" ;;
  esac
  FLEET_STATE_DIR="$ws" FLEET_STORE_ENABLE=true bash -c "
    source '$LIB_DIR/fleet-detect.sh' 2>/dev/null
    _FLEET_DEPLOYMENT_FILE=/dev/null
    _fleet_spawner_run() { echo '$mode'; }
    ws='$ws'
    $text"
  rm -rf "$ws"
}

_MANAGED='two_user=1 managed=1 code=-'

_want() {
  [ "$2" = "$3" ] || {
    echo "$1: want $2, got $3" >&2
    return 1
  }
}

# Managed: a ticket held in fleetd's store waits for a person. No detector
# takes it for a dead pipeline, whatever the kind of the hold.
test_a_hold_in_the_store_is_no_dead_pipeline() {
  local kind got all
  all='fleet_detect_all "$ws" 2>/dev/null |
    jq -r ".pipelines[0] | \"\(.severity) \(.anomalies // .anomaly_types // \"\")\""'
  for kind in decision gate human; do
    got=$(_held_by_store "$_MANAGED" "$kind" good 'detect_abandoned CRE-7 "$ws"')
    _want "abandoned, $kind" 1 "$got" || return 1
    got=$(_held_by_store "$_MANAGED" "$kind" good "$all")
    case "$got" in 1*stall* | [!1]*) echo "all, $kind: $got" >&2 && return 1 ;; esac
  done
  # With no hold the same log is an abandoned and a stalled pipeline.
  got=$(_held_by_store "$_MANAGED" "" good "$all")
  case "$got" in [23]*stall*abandoned*) ;; *) echo "not held: $got" >&2 && return 1 ;; esac
}

# No answer of the store is no hold, and only a managed host asks it.
test_the_store_is_asked_when_managed_only() {
  local got db
  for db in bad none; do
    got=$(_held_by_store "$_MANAGED" decision "$db" 'detect_abandoned CRE-7 "$ws"')
    _want "store $db" 3 "$got" || return 1
  done
  got=$(_held_by_store 'two_user=1 managed=0 code=-' decision good \
    'fleet_held_snapshot() { echo asked >&2; }; detect_abandoned CRE-7 "$ws" 2>&1')
  _want "not managed" 3 "$got"
}

# Phase dispatch, not managed: fleetd parks a gate hold in its store and no
# router writes a `held:` line. The store is asked, and only with phase
# dispatch on.
test_phase_dispatch_holds_are_seen_unmanaged() {
  local got all unmanaged='two_user=1 managed=0 code=-'
  local on='FLEET_PHASE_DISPATCH_ENABLE=true'
  all='fleet_detect_all "$ws" 2>/dev/null |
    jq -r ".pipelines[0] | \"\(.severity) \(.anomalies // .anomaly_types // \"\")\""'
  got=$(_held_by_store "$unmanaged" gate good "$on; detect_abandoned CRE-7 \"\$ws\"")
  _want "abandoned, phase dispatch" 1 "$got" || return 1
  got=$(_held_by_store "$unmanaged" gate good "$on; $all")
  case "$got" in 1*stall* | [!1]*) echo "all, phase dispatch: $got" >&2 && return 1 ;; esac
  got=$(_held_by_store "$unmanaged" gate good \
    'FLEET_PHASE_DISPATCH_ENABLE=false; fleet_held_snapshot() { echo asked >&2; }; detect_abandoned CRE-7 "$ws" 2>&1')
  _want "phase dispatch off" 3 "$got"
}

test_detect_all_lists_stopped_and_dead_lettered() {
  local ws json rc=0
  ws=$(mktemp -d)
  _build_workspace "$ws"
  json=$(_detect_json "$ws")
  rm -rf "$ws"
  echo "$json" | jq -e '(.attention | map(.tid) | sort) == ["CRE-1","CRE-2","CRE-3"]' >/dev/null || {
    echo "attention tids wrong: $(echo "$json" | jq -c '.attention')" >&2
    rc=1
  }
  echo "$json" | jq -e '.attention[] | select(.tid=="CRE-1") | .kind=="stopped" and (.reason | contains("EXEC_NO_ARTIFACT"))' >/dev/null || {
    echo "gate-stop reason missing" >&2
    rc=1
  }
  echo "$json" | jq -e '.attention[] | select(.tid=="CRE-2") | .reason=="VERIFY_EXHAUSTED"' >/dev/null || {
    echo "exhausted reason missing" >&2
    rc=1
  }
  echo "$json" | jq -e '.attention[] | select(.tid=="CRE-3") | .kind=="dead-letter" and .reason=="orphaned-after-max-restarts" and (.age_secs > 0)' >/dev/null || {
    echo "dead-letter entry wrong" >&2
    rc=1
  }
  # Stopped pipelines still stay out of the health table and counts.
  echo "$json" | jq -e '[.pipelines[].tid] | index("CRE-1") == null' >/dev/null || rc=1
  return "$rc"
}

test_detect_all_missing_workspace_has_empty_attention() {
  local json
  json=$(_detect_json "/nonexistent/fleet-attention-$$")
  echo "$json" | jq -e '.attention == []' >/dev/null
}

test_dashboard_and_report_show_needs_attention() {
  local ws json out rc=0
  ws=$(mktemp -d)
  _build_workspace "$ws"
  json=$(_detect_json "$ws")
  out=$(
    export FLEET_STATE_DIR="$ws" FLEET_STORE_ENABLE=false
    source "$LIB_DIR/fleet-dashboard.sh" 2>/dev/null
    fleet_render_dashboard_from_data "$json" "$ws" 2>/dev/null
    fleet_write_report_from_data "$json" "$ws" 2>/dev/null
  )
  grep -q "Needs Attention" <<<"$out" || {
    echo "dashboard has no Needs Attention section: $out" >&2
    rc=1
  }
  grep -q "CRE-1  stopped: gate-stop EXEC_NO_ARTIFACT" <<<"$out" || {
    echo "dashboard missing gate-stop line: $out" >&2
    rc=1
  }
  grep -q "CRE-3  dead-letter: orphaned-after-max-restarts" <<<"$out" || {
    echo "dashboard missing dead-letter line" >&2
    rc=1
  }
  if grep -qE "^  CRE-(4|5) " <<<"$out"; then
    echo "completed/held ticket listed under Needs Attention" >&2
    rc=1
  fi
  local report="$ws/reports/fleet-dashboard.md"
  grep -q "## Needs Attention" "$report" 2>/dev/null || {
    echo "report has no Needs Attention section" >&2
    rc=1
  }
  grep -q "| CRE-2 | stopped | VERIFY_EXHAUSTED |" "$report" 2>/dev/null || {
    echo "report missing exhausted row: $(cat "$report" 2>/dev/null)" >&2
    rc=1
  }
  rm -rf "$ws"
  return "$rc"
}

_run "a hold in fleetd's store is no dead pipeline" test_a_hold_in_the_store_is_no_dead_pipeline
_run "the store is asked when managed only" test_the_store_is_asked_when_managed_only
_run "phase-dispatch holds are seen unmanaged" test_phase_dispatch_holds_are_seen_unmanaged
_run "detect_all_lists_stopped_and_dead_lettered" test_detect_all_lists_stopped_and_dead_lettered
_run "detect_all_missing_workspace_has_empty_attention" test_detect_all_missing_workspace_has_empty_attention
_run "dashboard_and_report_show_needs_attention" test_dashboard_and_report_show_needs_attention

echo ""
echo "=== Results ==="
echo "PASS: $PASS | FAIL: $FAIL"
[ "$FAIL" -eq 0 ]
