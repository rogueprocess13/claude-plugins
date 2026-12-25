#!/usr/bin/env bash
# test-fleet-dashboard.sh — unit tests for lib/fleet-dashboard.sh
# Usage: bash test-fleet-dashboard.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# ── mocks ──────────────────────────────────────────────────────────────────────

_iso_now() { echo "2026-06-05T12:00:00Z"; }
_plog() { return 0; }
_source_if_missing() { return 0; }
fleet_detect_all() { echo '{"summary":{"total":0,"healthy":0,"warn":0,"kill":0,"restart":0},"pipelines":[]}'; }
extract_diagnostics() { echo "diagnostics for $1"; }

# ── Source fleet-dashboard.sh ──────────────────────────────────────────────────

source "$LIB_DIR/fleet-dashboard.sh"

# ═══════════════════════════════════════════════════════════════════════════════
# _severity_info tests (4)
# ═══════════════════════════════════════════════════════════════════════════════

test_severity_0_ok() {
  local icon label
  IFS='|' read -r icon label <<<"$(_severity_info 0)"
  [ "$icon" = "🟢" ] && [ "$label" = "OK" ]
}

test_severity_1_warn() {
  local icon label
  IFS='|' read -r icon label <<<"$(_severity_info 1)"
  [ "$icon" = "🟡" ] && [ "$label" = "WARN" ]
}

test_severity_2_kill() {
  local icon label
  IFS='|' read -r icon label <<<"$(_severity_info 2)"
  [ "$icon" = "🔴" ] && [ "$label" = "KILL" ]
}

test_severity_3_restart() {
  # With FLEET_AUTO_RESTART=true, severity 3 shows RESTART.
  # Run in subshell so the export doesn't leak to other tests.
  (
    export FLEET_AUTO_RESTART=true
    icon="" label=""
    IFS='|' read -r icon label <<<"$(_severity_info 3)"
    [ "$icon" = "💀" ] && [ "$label" = "RESTART" ]
  )
}

test_severity_3_capped_to_kill_when_restart_off() {
  # Default: FLEET_AUTO_RESTART unset → defaults to false → capped to KILL
  local icon label
  IFS='|' read -r icon label <<<"$(_severity_info 3)"
  [ "$icon" = "🔴" ] && grep -q "KILL" <<<"$label"
}

# ═══════════════════════════════════════════════════════════════════════════════
# fleet_render_dashboard_from_data tests (6)
# ═══════════════════════════════════════════════════════════════════════════════

test_render_no_pipelines() {
  local data='{"summary":{"total":0,"healthy":0,"warn":0,"kill":0,"restart":0},"pipelines":[]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  grep -q "No active pipelines" <<<"$output"
}

test_render_header_present() {
  local data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"IMPLEMENT","hb_age_secs":30,"severity":0,"anomalies":"none"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  grep -q "TICKET" <<<"$output" && grep -q "PHASE" <<<"$output" && grep -q "SEV" <<<"$output"
}

test_render_shows_ticket_row() {
  local data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"IMPLEMENT","hb_age_secs":30,"severity":0,"anomalies":"none"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  grep -q "WIL-1" <<<"$output" && grep -q "IMPLEMENT" <<<"$output"
}

test_render_shows_summary() {
  local data='{"summary":{"total":3,"healthy":1,"warn":1,"kill":1,"restart":0},"pipelines":[]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  grep -q "3 active" <<<"$output" && grep -q "1 healthy" <<<"$output"
}

test_render_formats_stall_over_1h() {
  local data='{"summary":{"total":1,"healthy":0,"warn":1,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-99","phase":"VERIFY","hb_age_secs":3723,"severity":1,"anomalies":"stall"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  # 3723 seconds = 1h2m3s → should show "1h2m"
  grep -q "1h2m" <<<"$output"
}

test_render_formats_stall_under_1m() {
  local data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"APPRAISE","hb_age_secs":45,"severity":0,"anomalies":"none"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  # 45 seconds → should show "45s"
  grep -q "45s" <<<"$output"
}

# ═══════════════════════════════════════════════════════════════════════════════
# _observer_findings_summary / FINDINGS column tests (agent-observer Inc 4)
# ═══════════════════════════════════════════════════════════════════════════════

_write_finding() {
  local ws="$1" tid="$2" phase="$3" severity="$4" fp="$5"
  mkdir -p "$ws"
  cat <<EOF >>"${ws}/${tid}-${phase}-findings.jsonl"
{"type":"UNEXPECTED_TOOL","severity":"${severity}","tid":"${tid}","phase":"${phase}","gen":1,"fingerprint":"${fp}","count":1,"first_seen":"2026-09-06T10:00:00Z","last_seen":"2026-09-06T10:00:00Z","evidence":{}}
EOF
}

test_findings_summary_no_files_returns_dash() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local out
  out=$(_observer_findings_summary "WIL-1" "$tmpdir")
  rm -rf "$tmpdir"
  [ "$out" = "-" ]
}

test_findings_summary_counts_high_and_warn_separately() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _write_finding "$tmpdir" "WIL-1" "appraise" "HIGH" "fp1"
  _write_finding "$tmpdir" "WIL-1" "appraise" "HIGH" "fp2"
  _write_finding "$tmpdir" "WIL-1" "implement" "WARN" "fp3"
  local out
  out=$(_observer_findings_summary "WIL-1" "$tmpdir")
  rm -rf "$tmpdir"
  [ "$out" = "2H/1W" ]
}

test_findings_summary_ignores_other_tickets() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _write_finding "$tmpdir" "WIL-2" "appraise" "HIGH" "fp1"
  local out
  out=$(_observer_findings_summary "WIL-1" "$tmpdir")
  rm -rf "$tmpdir"
  [ "$out" = "-" ]
}

test_render_includes_findings_column_header() {
  # The header (and thus the FINDINGS column) is only printed with at least
  # one active pipeline — an empty fleet takes the early "No active
  # pipelines" return before the header line.
  local data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"IMPLEMENT","hb_age_secs":30,"severity":0,"anomalies":"none"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  grep -q "FINDINGS" <<<"$output"
}

test_render_shows_findings_for_a_ticket() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _write_finding "$tmpdir" "WIL-1" "appraise" "HIGH" "fp1"
  local data='{"summary":{"total":1,"healthy":0,"warn":1,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"APPRAISE","hb_age_secs":30,"severity":1,"anomalies":"none"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "$tmpdir")
  rm -rf "$tmpdir"
  grep -q "1H/0W" <<<"$output"
}

test_write_report_includes_findings_column() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"IMPLEMENT","hb_age_secs":30,"severity":0,"anomalies":"none"}]}'
  fleet_write_report_from_data "$data" "$tmpdir" 2>/dev/null
  local report_file="$tmpdir/reports/fleet-dashboard.md"
  local ok=1
  grep -q "Findings" "$report_file" && ok=0
  rm -rf "$tmpdir"
  return $ok
}

# ═══════════════════════════════════════════════════════════════════════════════
# fleet_write_report_from_data tests (3)
# ═══════════════════════════════════════════════════════════════════════════════

test_write_report_creates_file() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local data='{"summary":{"total":0,"healthy":0,"warn":0,"kill":0,"restart":0},"pipelines":[]}'
  fleet_write_report_from_data "$data" "$tmpdir" 2>/dev/null
  local rc=$?
  local report_file="$tmpdir/reports/fleet-dashboard.md"
  local ok=1
  [ "$rc" -eq 0 ] && [ -f "$report_file" ] && grep -q "No active pipelines" "$report_file" && ok=0
  rm -rf "$tmpdir"
  return "$ok"
}

test_write_report_includes_alerts_section() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local data='{"summary":{"total":1,"healthy":0,"warn":0,"kill":1,"restart":0},"pipelines":[{"tid":"WIL-5","phase":"VERIFY","hb_age_secs":900,"severity":2,"anomalies":"stall,zombie"}]}'
  fleet_write_report_from_data "$data" "$tmpdir" 2>/dev/null
  local report_file="$tmpdir/reports/fleet-dashboard.md"
  local ok=1
  grep -q "## Alerts" "$report_file" && grep -q "WIL-5" "$report_file" && grep -q "stall,zombie" "$report_file" && ok=0
  rm -rf "$tmpdir"
  return "$ok"
}

test_write_report_skips_alerts_when_all_healthy() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"IMPLEMENT","hb_age_secs":30,"severity":0,"anomalies":"none"}]}'
  fleet_write_report_from_data "$data" "$tmpdir" 2>/dev/null
  local report_file="$tmpdir/reports/fleet-dashboard.md"
  # Should NOT have alerts section when all healthy — but the report itself
  # must exist, or a missing file would satisfy the negative grep.
  local ok=1
  [ -f "$report_file" ] && grep -q "WIL-1" "$report_file" && ! grep -q "## Alerts" "$report_file" && ok=0
  rm -rf "$tmpdir"
  return "$ok"
}

# ═══════════════════════════════════════════════════════════════════════════════
# fleet_wide rendering tests (4) — Gap 1 from architect audit
# ═══════════════════════════════════════════════════════════════════════════════

test_render_fleet_wide_warn_detector() {
  local data
  data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"IMPLEMENT","hb_age_secs":30,"severity":0,"anomalies":"none","type":"pipeline"}],"fleet_wide":[{"name":"detect_blocked_by","severity":1,"findings":"2 unblocked: CRE-101 CRE-102","type":"fleet-wide"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  # Should show fleet-wide section with detector name and findings
  grep -q "Fleet-Wide Detectors" <<<"$output" &&
    grep -q "detect_blocked_by" <<<"$output" &&
    grep -q "CRE-101" <<<"$output"
}

test_render_fleet_wide_clear_detector() {
  local data
  data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"IMPLEMENT","hb_age_secs":30,"severity":0,"anomalies":"none","type":"pipeline"}],"fleet_wide":[{"name":"detect_initiative_dispatch","severity":0,"findings":"","type":"fleet-wide"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  grep -q "detect_initiative_dispatch" <<<"$output" &&
    grep -q "clear" <<<"$output"
}

test_write_report_includes_fleet_wide_section() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local data
  data='{"summary":{"total":0,"healthy":0,"warn":0,"kill":0,"restart":0},"pipelines":[],"fleet_wide":[{"name":"detect_planner_feedback","severity":1,"findings":"3 uncollected","type":"fleet-wide"}]}'
  fleet_write_report_from_data "$data" "$tmpdir" 2>/dev/null
  local report_file="$tmpdir/reports/fleet-dashboard.md"
  local ok=1
  grep -q "Fleet-Wide Detectors" "$report_file" &&
    grep -q "detect_planner_feedback" "$report_file" &&
    grep -q "3 uncollected" "$report_file" && ok=0
  rm -rf "$tmpdir"
  return "$ok"
}

test_write_report_fleet_wide_table_has_detector_row() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local data
  data='{"summary":{"total":0,"healthy":0,"warn":0,"kill":0,"restart":0},"pipelines":[],"fleet_wide":[{"name":"detect_blocked_by","severity":0,"findings":"clear","type":"fleet-wide"},{"name":"detect_initiative_dispatch","severity":1,"findings":"5 undispatched","type":"fleet-wide"}]}'
  fleet_write_report_from_data "$data" "$tmpdir" 2>/dev/null
  local report_file="$tmpdir/reports/fleet-dashboard.md"
  local ok=1
  # Table header present
  grep -q "| Detector | Severity | Findings |" "$report_file" &&
    grep -q "detect_blocked_by" "$report_file" &&
    grep -q "detect_initiative_dispatch" "$report_file" &&
    grep -q "5 undispatched" "$report_file" && ok=0
  rm -rf "$tmpdir"
  return "$ok"
}

# ── Bug B regression (issue #313): fleet-wide detectors must survive the
# 0-active-pipelines early return, in BOTH the markdown report writer and the
# terminal renderer. Before the fix, `total -eq 0` returned before the
# Fleet-Wide Detectors section was ever reached — the two tests above passed
# even on the buggy code because their final statement was `rm -rf`, whose
# own exit status (not the preceding grep chain's) was implicitly returned.
# These tests assert explicitly and also cover fleet_render_dashboard_from_data
# (the terminal path used by `/fleet-controller monitor`/`status`, the exact
# repro path in the issue), which the two tests above never exercised.

test_write_report_fleet_wide_section_survives_zero_active_pipelines() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local data
  data='{"summary":{"total":0,"healthy":0,"warn":0,"kill":0,"restart":0},"pipelines":[],"fleet_wide":[{"name":"detect_initiative_dispatch","severity":1,"findings":"1 undispatched: WIL-74(1)","type":"fleet-wide"}]}'
  fleet_write_report_from_data "$data" "$tmpdir" 2>/dev/null
  local report_file="$tmpdir/reports/fleet-dashboard.md"
  local ok=1
  grep -q "No active pipelines" "$report_file" &&
    grep -q "## Fleet-Wide Detectors" "$report_file" &&
    grep -q "detect_initiative_dispatch" "$report_file" &&
    grep -q "WIL-74" "$report_file" && ok=0
  rm -rf "$tmpdir"
  return "$ok"
}

test_render_fleet_wide_section_survives_zero_active_pipelines() {
  local data
  data='{"summary":{"total":0,"healthy":0,"warn":0,"kill":0,"restart":0},"pipelines":[],"fleet_wide":[{"name":"detect_initiative_dispatch","severity":1,"findings":"1 undispatched: WIL-74(1)","type":"fleet-wide"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  grep -q "No active pipelines" <<<"$output" &&
    grep -q "Fleet-Wide Detectors" <<<"$output" &&
    grep -q "detect_initiative_dispatch" <<<"$output" &&
    grep -q "WIL-74" <<<"$output"
}

# ═══════════════════════════════════════════════════════════════════════════════
# tracker-local-facts-read-migration (task 7.2): manifest-backed columns
# ═══════════════════════════════════════════════════════════════════════════════

TAP_LIB_DIR="$(cd "$LIB_DIR/../../ticket-auto-pipeline/lib" && pwd)"
source "$TAP_LIB_DIR/manifest-write.sh"

test_render_includes_blocked_by_dispatch_hold_headers() {
  local data='{"summary":{"total":1,"healthy":1,"warn":0,"kill":0,"restart":0},"pipelines":[{"tid":"WIL-1","phase":"IMPLEMENT","hb_age_secs":30,"severity":0,"anomalies":"none"}]}'
  local output
  output=$(fleet_render_dashboard_from_data "$data" "/tmp/test-ws")
  grep -q "BLOCKED-BY" <<<"$output" && grep -q "DISPATCH" <<<"$output" && grep -q "HOLD" <<<"$output"
}

test_blocked_by_helper_reads_manifest() {
  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "WIL-100" "INIT-1" "bug" '["WIL-99"]' >/dev/null

  local result
  result=$(REPOS_ROOT="$repos_root" _fleet_dashboard_blocked_by "WIL-100")
  rm -rf "$repos_root"
  [ "$result" = "WIL-99" ]
}

test_blocked_by_helper_no_manifest_is_dash() {
  local repos_root
  repos_root=$(mktemp -d)
  local result
  result=$(REPOS_ROOT="$repos_root" _fleet_dashboard_blocked_by "WIL-101")
  rm -rf "$repos_root"
  [ "$result" = "-" ]
}

test_dispatch_status_helper_reads_manifest() {
  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "WIL-102" "INIT-1" "bug" '[]' >/dev/null
  REPOS_ROOT="$repos_root" stamp_ticket_dispatch "WIL-102" >/dev/null

  local result
  result=$(REPOS_ROOT="$repos_root" _fleet_dashboard_dispatch_status "WIL-102")
  rm -rf "$repos_root"
  [ "$result" = "yes" ]
}

test_dispatch_status_helper_pending() {
  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "WIL-103" "INIT-1" "bug" '[]' >/dev/null

  local result
  result=$(REPOS_ROOT="$repos_root" _fleet_dashboard_dispatch_status "WIL-103")
  rm -rf "$repos_root"
  [ "$result" = "pending" ]
}

test_hold_reason_helper_from_human_hold() {
  local ws
  ws=$(mktemp -d)
  echo '2026-06-05T12:00:00Z|META|human-hold|waiting|{"REASON": "needs-clarification"}' >"$ws/WIL-104-pipeline.log"

  local result
  result=$(_fleet_dashboard_hold_reason "WIL-104" "$ws")
  rm -rf "$ws"
  [ "$result" = "needs-clarification" ]
}

test_hold_reason_helper_from_gate_fail() {
  local ws
  ws=$(mktemp -d)
  echo '2026-06-05T12:00:00Z|GATE|gate|fail|held: complex ticket' >"$ws/WIL-105-pipeline.log"

  local result
  result=$(_fleet_dashboard_hold_reason "WIL-105" "$ws")
  rm -rf "$ws"
  [ "$result" = "held: complex ticket" ]
}

test_hold_reason_helper_no_hold_is_dash() {
  local ws
  ws=$(mktemp -d)
  echo '2026-06-05T12:00:00Z|IMPLEMENT|implement|waiting|Agent launched' >"$ws/WIL-106-pipeline.log"

  local result
  result=$(_fleet_dashboard_hold_reason "WIL-106" "$ws")
  rm -rf "$ws"
  [ "$result" = "-" ]
}

# ═══════════════════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════════════════

FILTER="${1:-}"
for fn in \
  test_severity_0_ok \
  test_severity_1_warn \
  test_severity_2_kill \
  test_severity_3_restart \
  test_severity_3_capped_to_kill_when_restart_off \
  test_render_no_pipelines \
  test_render_header_present \
  test_render_shows_ticket_row \
  test_render_shows_summary \
  test_render_formats_stall_over_1h \
  test_render_formats_stall_under_1m \
  test_write_report_creates_file \
  test_write_report_includes_alerts_section \
  test_write_report_skips_alerts_when_all_healthy \
  test_render_fleet_wide_warn_detector \
  test_render_fleet_wide_clear_detector \
  test_write_report_includes_fleet_wide_section \
  test_write_report_fleet_wide_table_has_detector_row \
  test_write_report_fleet_wide_section_survives_zero_active_pipelines \
  test_render_fleet_wide_section_survives_zero_active_pipelines \
  test_findings_summary_no_files_returns_dash \
  test_findings_summary_counts_high_and_warn_separately \
  test_findings_summary_ignores_other_tickets \
  test_render_includes_findings_column_header \
  test_render_shows_findings_for_a_ticket \
  test_write_report_includes_findings_column \
  test_render_includes_blocked_by_dispatch_hold_headers \
  test_blocked_by_helper_reads_manifest \
  test_blocked_by_helper_no_manifest_is_dash \
  test_dispatch_status_helper_reads_manifest \
  test_dispatch_status_helper_pending \
  test_hold_reason_helper_from_human_hold \
  test_hold_reason_helper_from_gate_fail \
  test_hold_reason_helper_no_hold_is_dash; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

# ── The stand-in for a missing or too old worker-zone.sh ───────────────────────
# fleet-dashboard.sh defines `_wz_absent` and `wz_view` itself when no worker-zone.sh
# with `_wz_deployment` is beside it: "the plain commands stand in; with a
# deployment file they refuse". The file is sourced through a link in a
# folder that holds nothing else (or an older worker-zone.sh): every fleet
# script carries the same generated loader and the last one sourced wins, so
# only alone is it this file's copy that answers. The stand-in reads
# the fixed path /etc/fleet-controller/deployment.json, so the probe's own
# `[` sends a test of that one path to a scratch file; every other test is
# the builtin. Nothing under /etc is read or written. HOME is a scratch folder
# with no synced scripts, and no ticket-auto-pipeline checkout is beside the
# link, so no later `source` finds a whole worker-zone.sh either.
_wz_fallback_probe() { # <old|none>: prints one line per case
  local d rc=0
  d=$(mktemp -d)
  mkdir "$d/lib" "$d/home"
  ln -s "$LIB_DIR/fleet-dashboard.sh" "$d/lib/"
  if [ "$1" = old ]; then
    printf '%s\n' 'wz_view() { _WZ_PATH="old:$1"; }' >"$d/lib/worker-zone.sh"
  fi
  cat >"$d/probe.sh" <<'PROBE'
dep="$1/deployment.json"
function [ {
  if builtin [ "${2:-}" = /etc/fleet-controller/deployment.json ]; then
    builtin [ "$1" "$dep" ]
  else
    builtin [ "$@"
  fi
}
source "$1/lib/$2" >/dev/null 2>&1
set +e
if declare -f _wz_deployment >/dev/null 2>&1; then echo "loaded=real"; else echo "loaded=stand-in"; fi
one() {
  local rc=0
  _WZ_PATH=unset
  wz_view /some/X 2>"$1/err" || rc=$?
  echo "$2: rc=$rc path=$_WZ_PATH err=$(cat "$1/err")"
}
one "$1" absent
wz_on; echo "on: rc=$?"
: >"$dep"
one "$1" file
wz_on; echo "on: rc=$?"
rm -f "$dep"
ln -s /nonexistent/deployment.json "$dep"
one "$1" link
PROBE
  env -u CLAUDE_SKILLS_LIB -u FLEET_SCRIPT_ROOT HOME="$d/home" TICKET_LIB_SYNC_CHECK=off \
    bash "$d/probe.sh" "$d" fleet-dashboard.sh 2>&1 || rc=$?
  echo "probe rc=$rc"
  rm -rf "$d"
}

_wz_fallback_expect() {
  cat <<'WANT'
loaded=stand-in
absent: rc=0 path=/some/X err=
on: rc=1
file: rc=1 path=/dev/null/refused err=worker-zone.sh is missing or too old in a two-user deployment; refused: /some/X
on: rc=0
link: rc=1 path=/dev/null/refused err=worker-zone.sh is missing or too old in a two-user deployment; refused: /some/X
probe rc=0
WANT
}

test_wz_fallback_refuses_only_with_a_deployment_file() {
  local got
  got=$(_wz_fallback_probe none)
  [ "$got" = "$(_wz_fallback_expect)" ] || {
    echo "no worker-zone.sh: $got" >&2
    return 1
  }
}

test_wz_fallback_replaces_an_older_worker_zone() {
  local got
  got=$(_wz_fallback_probe old)
  [ "$got" = "$(_wz_fallback_expect)" ] || {
    echo "older worker-zone.sh: $got" >&2
    return 1
  }
}
for fn in test_wz_fallback_refuses_only_with_a_deployment_file \
  test_wz_fallback_replaces_an_older_worker_zone; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
