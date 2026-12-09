#!/usr/bin/env bash
# test-fleet-log-refused-sites.sh — every place outside the detectors that
# asks fleet_log_refused before it reads a pipeline log (control-trust-audit,
# PR 5, second review S7). One case per site, each in three modes:
#
#   real  the code as shipped
#   open  a fleet_log_refused that refuses nothing: the read path before the
#         guard. Each case first shows that the planted log WOULD change the
#         answer here, so a guard that is removed fails the case.
#   none  no wz_guard loaded (an older synced pipeline lib): as real
#
# The planted log is a symbolic link to a log full of lines the site reads.
#
# Sites: fleet_restart_pipeline, the dashboard's hold reason and post-mortem
# count, the score export's failure class, the worker-event notice's phase,
# the feedback scan, the blocked-by scan, the monitor's two log lines, the
# ticket-id shape check of the scan, and the missing-guard note (once per
# command, also across subshells and child processes).
#
# Run: bash fleet-controller/lib/tests/test-fleet-log-refused-sites.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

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
has() {
  case "$3" in
  *"$2"*) pass "$1" ;;
  *) fail "$1" "no '$2' in: $(head -c 400 <<<"$3")" ;;
  esac
}
hasnot() {
  case "$3" in
  *"$2"*) fail "$1" "'$2' in: $(head -c 400 <<<"$3")" ;;
  *) pass "$1" ;;
  esac
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME" "$TMP/repos"
unset FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR LINEAR_API_KEY SLACK_BOT_TOKEN
export REPOS_ROOT="$TMP/repos"

WS="$TMP/ws"
mkdir -p "$WS" "$TMP/elsewhere"
cat >"$TMP/elsewhere/real.log" <<'EOF'
2026-01-01T00:00:00Z|META|schema|info|1
2026-01-01T00:00:01Z|META|run-id|info|{"run_id":"R1","gen":1}
2026-01-01T00:00:02Z|META|human-hold|waiting|{"REASON":"need a key"}
2026-01-01T00:00:03Z|META|postmortem|info|{"filed":3}
2026-01-01T00:00:04Z|META|planner-feedback|info|{"x":1}
2026-01-01T00:00:05Z|IMPLEMENT|build|fail|tests failed
EOF
ln -s "$TMP/elsewhere/real.log" "$WS/LNK-1-pipeline.log"
cat >"$WS/OK-1-pipeline.log" <<'EOF'
2026-01-01T00:00:00Z|META|schema|info|1
2026-01-01T00:00:05Z|APPRAISE|appraise|done|ok
EOF

# call <mode> <lib file> <script> — the script's stdout and stderr.
call() {
  local mode="$1" lib="$2" script="$3"
  FLEET_STORE_ENABLE=false FLEET_PIPELINE_LOG_DIR="$WS" FLEET_STATE_DIR="$WS" WS="$WS" TMP="$TMP" \
    timeout 60 bash -c '
    source "$1" >/dev/null 2>&1
    case "$2" in
    open) fleet_log_refused() { return 1; } ;;
    none) unset -f wz_guard ;;
    esac
    eval "$3"' _ "$LIB_DIR/$lib" "$mode" "$script" 2>&1 || true
}

echo "1. fleet_restart_pipeline"
s='FLEET_DRY_RUN=true fleet_restart_pipeline LNK-1 test "$WS"; echo "rc=$?"'
has "1: (open) the restart would go on" "[DRY-RUN]" "$(call open fleet-intervene.sh "$s")"
for m in real none; do
  out=$(call "$m" fleet-intervene.sh "$s")
  hasnot "1: ($m) not restarted" "[DRY-RUN]" "$out"
  has "1: ($m) exit 1" "rc=1" "$out"
  has "1: ($m) says why" "log unreadable, not restarted" "$out"
done

echo "2. dashboard: hold reason and post-mortem count"
expect "2: (open) hold reason read through the link" "need a key" "$(call open fleet-dashboard.sh '_fleet_dashboard_hold_reason LNK-1 "$WS"')"
expect "2: (open) post-mortem count read through the link" "3" "$(call open fleet-dashboard.sh '_postmortem_issue_count LNK-1 "$WS"')"
for m in real none; do
  expect "2: ($m) hold reason" "-" "$(call "$m" fleet-dashboard.sh '_fleet_dashboard_hold_reason LNK-1 "$WS" 2>/dev/null')"
  expect "2: ($m) post-mortem count" "0" "$(call "$m" fleet-dashboard.sh '_postmortem_issue_count LNK-1 "$WS" 2>/dev/null')"
done

echo "3. score export: failure class"
s='derive_failure_class() { echo boom; }; derive_failure_phase() { echo IMPLEMENT; }; _score_export_classify "$WS" LNK-1 R1 2>/dev/null'
expect "3: (open) classified from the linked log" "boom IMPLEMENT" "$(call open run-score-export.sh "$s")"
for m in real none; do
  expect "3: ($m) not classified" "none none" "$(call "$m" run-score-export.sh "$s")"
done

echo "4. worker-event notice: phase"
s='fleet_slack_post() { printf "%s\n" "$3"; }; fleet_notify_worker_event LNK-1 "$WS" non-terminal-exit 2>/dev/null'
has "4: (open) phase read through the link" "phase: IMPLEMENT" "$(call open fleet-notify.sh "$s")"
for m in real none; do
  has "4: ($m) phase unknown" "phase: unknown" "$(call "$m" fleet-notify.sh "$s")"
done

echo "5. feedback scan"
s='fleet_aggregate_feedback "$WS" --dry-run'
has "5: (open) the linked log is read" "tid=LNK-1" "$(call open fleet-feedback.sh "$s")"
for m in real none; do
  hasnot "5: ($m) the linked log is skipped" "tid=LNK-1" "$(call "$m" fleet-feedback.sh "$s")"
done

echo "6. blocked-by scan"
s='detect_blocked_by() { echo 1; }; _pipeline_genuinely_terminal() { return 1; }; _fleet_scan_blocked_by "$WS" 2>/dev/null'
has "6: (open) the linked log is scanned" "LNK-1" "$(call open fleet-detect.sh "$s")"
for m in real none; do
  out=$(call "$m" fleet-detect.sh "$s")
  hasnot "6: ($m) the linked log is skipped" "LNK-1" "$out"
  has "6: ($m) the ordinary log is scanned" "OK-1" "$out"
done

echo "7. monitor: its two log lines"
fake='{"pipelines":[{"tid":"LNK-1","phase":"x","severity":2,"anomalies":"abandoned(S2)","hb_age_secs":1,"type":"pipeline"}],"fleet_wide":[],"summary":{"total":1,"healthy":0,"warn":0,"kill":1,"restart":0},"attention":[],"log_unreadable":[{"tid":"LNK-1","reason":"symlink","file":"LNK-1-pipeline.log"}]}'
s='fleet_kill_pipeline() { echo "KILL $1"; }
fleet_restart_pipeline() { echo "RESTART $1"; return 1; }
_spawn_restart() { :; }
fleet_render_dashboard_from_data() { :; }
fleet_write_report_from_data() { :; }
hb_fleet_action() { :; }
fl_write() { echo "FL $*"; }
fleet_detect_all() { printf "%s\n" "$FAKE"; }
fleet_monitor_cycle "$WS" 2>/dev/null'
for m in real none; do
  out=$(FAKE="$fake" call "$m" fleet-monitor.sh "$s")
  has "7: ($m) no intervention line" "FL WARN monitor log unreadable, no intervention: LNK-1" "$out"
  has "7: ($m) the dashboard's line" "FL WARN monitor Log unreadable: " "$out"
  has "7: ($m) it names the ticket" "LNK-1 LNK-1-pipeline.log (symlink)" "$out"
  hasnot "7: ($m) no kill" "KILL LNK-1" "$out"
done
has "7: (open) the row is acted on" "KILL LNK-1" "$(FAKE="$fake" call open fleet-monitor.sh "$s")"

echo "8. the scan lists only names that are ticket ids"
SH="$TMP/shape"
mkdir -p "$SH"
ln -s "$TMP/elsewhere/real.log" "$SH/bad id;x-pipeline.log"
ln -s "$TMP/elsewhere/real.log" "$SH/GOOD-1-pipeline.log"
out=$(WS="$SH" FLEET_PIPELINE_LOG_DIR="$SH" FLEET_STATE_DIR="$SH" FLEET_STORE_ENABLE=false timeout 60 bash -c '
  source "$1" >/dev/null 2>&1; fleet_detect_all "$2"' _ "$LIB_DIR/fleet-detect.sh" "$SH" 2>"$TMP/shape.err" || true)
expect "8: one row" "GOOD-1" "$(jq -r '[.log_unreadable[]?.tid] | join(",")' <<<"$out")"
hasnot "8: the other name is in no stderr line" "bad id" "$(cat "$TMP/shape.err")"

echo "9. the missing-guard note: once per command"
s='fleet_detect_all "$WS" >/dev/null
fleet_detect_all "$WS" >/dev/null
( fleet_log_refused "$WS/LNK-1-pipeline.log" )
x=$(detect_abandoned LNK-1 "$WS")
bash -c "source \"\$0\" >/dev/null 2>&1; unset -f wz_guard; fleet_log_refused \"\$1\"; true" "$LIB_SELF" "$WS/LNK-1-pipeline.log"'
err=$(LIB_SELF="$LIB_DIR/fleet-detect.sh" call none fleet-detect.sh "$s")
expect "9: two scans, a subshell, a detector and a child process: one note" "1" "$(grep -c 'wz_guard not found' <<<"$err" || true)"
expect "9: with wz_guard: no note" "0" "$(call real fleet-detect.sh 'fleet_detect_all "$WS" >/dev/null' | grep -c 'wz_guard not found' || true)"

echo ""
echo "fleet-log-refused-sites: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
