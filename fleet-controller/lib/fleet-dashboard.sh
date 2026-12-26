#!/usr/bin/env bash
# Fleet dashboard renderer — health table (terminal) and markdown report (file).
#
# NOTE: Does NOT set -euo pipefail — this is a sourceable library.
# Callers are responsible for shell flags.

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_DASH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared scripts freshness (lib/lib-sync-check.sh): a plugin updated inside a
# running session fires no SessionStart, so loading the dashboard brings
# ~/.claude/skills to the installed version first. Acts only for an installed
# copy (under ~/.claude/skills or the plugin cache), once per shell. This file
# is a sourced library: it syncs and never runs itself again. Fail-open.
if [ -z "${LIB_SYNC_REEXEC:-}" ] && [ -f "$_DASH_DIR/lib-sync-check.sh" ]; then
  # shellcheck source=/dev/null
  source "$_DASH_DIR/lib-sync-check.sh" 2>/dev/null || true
  if declare -f lib_sync_entry >/dev/null 2>&1; then
    lib_sync_entry "${BASH_SOURCE[0]}" || true
  fi
fi

# Per-ticket log-dir resolver (state-root-anchor): fleet_log_dir_or.
if ! declare -f fleet_log_dir_or >/dev/null 2>&1; then
  if [ -f "$_DASH_DIR/fleet-log-dir.sh" ]; then
    source "$_DASH_DIR/fleet-log-dir.sh"
  else
    fleet_log_dir_or() { printf '%s\n' "${1:-./logs}"; }
  fi
fi

# Source heartbeat from canonical path (synced by ticket-auto-pipeline SessionStart hook)
if ! declare -f _plog >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _hp=$(fleet_script_root_lib heartbeat.sh); then source "$_hp/heartbeat.sh"; fi
  else
    for _hp in "$_DASH_DIR/heartbeat.sh" "$HOME/.claude/skills/lib/heartbeat.sh"; do
      [ -f "$_hp" ] && source "$_hp" && break
    done
  fi
fi
# _source_if_missing is defined by heartbeat.sh — a stripped environment
# without the canonical heartbeat source (CI runners, hosts where the
# ticket-auto-pipeline SessionStart hook never ran) must still get the
# helper, or the dependency below silently fails to source.
if ! declare -f _source_if_missing >/dev/null 2>&1; then
  _source_if_missing() { declare -f "$1" >/dev/null 2>&1 || source "$2"; }
fi
# Source fleet-detect.sh for fleet_detect_all if not already loaded
_source_if_missing fleet_detect_all "$_DASH_DIR/fleet-detect.sh"

# manifest-read.sh backs the blocked-by/dispatch columns below
# (tracker-local-facts-read-migration, task 7.2).
if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _mp=$(fleet_script_root_lib manifest-read.sh); then source "$_mp/manifest-read.sh"; fi
  else
    for _mp in "$_DASH_DIR/../../ticket-auto-pipeline/lib/manifest-read.sh" "$HOME/.claude/skills/lib/manifest-read.sh"; do
      [ -f "$_mp" ] && source "$_mp" && break
    done
  fi
fi

# ── Manifest-backed dashboard fields (tracker-local-facts-read-migration) ────
# blocked_by / dispatch status read from the ticket's local manifest — never a
# live tracker fetch. A ticket with no manifest (predates this migration)
# renders "-" in both columns rather than a fetch or an error.

# _fleet_dashboard_blocked_by <tid> — comma-separated blocked_by list, or "-".
_fleet_dashboard_blocked_by() {
  local tid="$1"
  if ! declare -f ticket_manifest_exists >/dev/null 2>&1 || ! ticket_manifest_exists "$tid" 2>/dev/null; then
    echo "-"
    return
  fi
  local blocked_by
  blocked_by=$(get_ticket_manifest_field "$tid" blocked_by 2>/dev/null)
  if [ -z "$blocked_by" ] || [ "$blocked_by" = "[]" ]; then
    echo "-"
    return
  fi
  echo "$blocked_by" | jq -r 'join(",")' 2>/dev/null || echo "-"
}

# _fleet_dashboard_dispatch_status <tid> — "yes"/"pending"/"-" (no manifest).
_fleet_dashboard_dispatch_status() {
  local tid="$1"
  if ! declare -f ticket_manifest_exists >/dev/null 2>&1 || ! ticket_manifest_exists "$tid" 2>/dev/null; then
    echo "-"
    return
  fi
  local dispatch
  dispatch=$(get_ticket_manifest_field "$tid" dispatch 2>/dev/null)
  if [ "$dispatch" = "true" ]; then
    echo "yes"
  else
    echo "pending"
  fi
}

# _fleet_dashboard_hold_reason <tid> <workspace> — renders an already-emitted
# pipeline-log fact (META|human-hold, or gate-check.sh's held: message),
# never a new read. "-" when the ticket carries no hold. "log refused"
# in a two-user deployment when the log is not read: a hold may be in it.
_fleet_dashboard_hold_reason() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or ./logs)}"
  local log_file="${workspace}/${tid}-pipeline.log"
  if declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file"; then
    wz_on && echo "log refused" || echo "-"
    return
  fi
  if ! wz_view "$log_file"; then
    echo "log refused"
    return
  fi
  [ -f "$log_file" ] || {
    echo "-"
    return
  }
  local log_view="$_WZ_PATH"

  local hh_line
  hh_line=$(grep '|META|human-hold|waiting|' "$log_view" 2>/dev/null | tail -1 |
    awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i<NF?"|":"")}')
  if [ -n "$hh_line" ]; then
    local reason
    reason=$(echo "$hh_line" | jq -r '.REASON // empty' 2>/dev/null)
    if [ -n "$reason" ]; then
      echo "$reason"
      return
    fi
  fi

  local gate_line
  gate_line=$(grep '|GATE|gate|fail|held:' "$log_view" 2>/dev/null | tail -1 |
    awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i<NF?"|":"")}')
  if [ -n "$gate_line" ]; then
    echo "$gate_line"
    return
  fi

  echo "-"
}

# ── Post-mortem issue count ──────────────────────────────────────────────────────
# Reads the pipeline log for the latest META|postmortem summary and returns the
# count of filed issues. Returns 0 if no postmortem data found.
# Usage: _postmortem_issue_count <tid> <workspace>
_postmortem_issue_count() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or ./logs)}"
  local log_file="${workspace}/${tid}-pipeline.log"

  if [ ! -f "$log_file" ] || { declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file"; } ||
    ! wz_view "$log_file"; then
    echo "0"
    return 0
  fi

  local _filed
  _filed=$(grep '|META|postmortem|info|' "$_WZ_PATH" 2>/dev/null | tail -1 |
    awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i==NF?"":"|")}' |
    jq -r '.filed // 0' 2>/dev/null || echo "0")
  echo "${_filed:-0}"
}

# ── Observer findings summary (agent-observer Inc 4) ─────────────────────────
# Reads {tid}-*-findings.jsonl directly (bash, zero LLM) rather than the
# SQLite store — the dashboard has never depended on the store being present
# (fleet_detect_all's own detectors read pipeline/activity logs directly),
# and findings.jsonl is the same durable file the store itself ingests from.
# Usage: _observer_findings_summary <tid> <workspace>
_observer_findings_summary() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or ./logs)}"
  local high=0 warn=0 f h w refused=""
  for f in "${workspace}/${tid}"-*-findings.jsonl; do
    if ! wz_view "$f"; then
      refused=1
      continue
    fi
    [ -f "$f" ] || continue
    h=$(jq -s '[.[] | select(.severity=="HIGH")] | length' "$_WZ_PATH" 2>/dev/null || echo 0)
    w=$(jq -s '[.[] | select(.severity=="WARN")] | length' "$_WZ_PATH" 2>/dev/null || echo 0)
    high=$((high + ${h:-0}))
    warn=$((warn + ${w:-0}))
  done
  if [ "$high" -eq 0 ] && [ "$warn" -eq 0 ]; then
    [ -n "$refused" ] && echo "refused" || echo "-"
  else
    echo "${high}H/${warn}W${refused:+ (more refused)}"
  fi
}

# ── Severity info helper ─────────────────────────────────────────────────────────
# Combined icon + label for a severity level.
# When FLEET_AUTO_RESTART=false, severity 3 (RESTART) is capped to 2 (KILL).
# The label reflects the effective action so dashboard shows what WILL happen,
# not what was detected (which already appears in the anomalies field).
# Output: "icon|label" — callers use IFS='|' read -r icon label.
# Usage: IFS='|' read -r icon label <<<"$(_severity_info "$sev")"
_severity_info() {
  case "${1:-0}" in
  0) echo "🟢|OK" ;;
  1) echo "🟡|WARN" ;;
  2) echo "🔴|KILL" ;;
  3) [ "${FLEET_AUTO_RESTART:-false}" != "true" ] && echo "🔴|KILL (auto-restart off)" || echo "💀|RESTART" ;;
  *) echo "❓|??" ;;
  esac
}

# ── fleet_render_dashboard ──────────────────────────────────────────────────────
# Render a formatted health table to stdout.
# Thin wrapper — runs detection then delegates to _from_data variant.
# Usage: fleet_render_dashboard [workspace]
fleet_render_dashboard() {
  local workspace="${1:-$(fleet_log_dir_or ./logs)}"
  local data

  if ! data=$(fleet_detect_all "$workspace" 2>/dev/null); then
    echo "=== Fleet Controller Dashboard ==="
    echo "Time: $(_iso_now)"
    echo "Workspace: ${workspace}"
    echo ""
    echo "Error: fleet_detect_all failed"
    return 1
  fi

  fleet_render_dashboard_from_data "$data" "$workspace"
}

# ── fleet_render_dashboard_from_data ─────────────────────────────────────────────
# Render dashboard from pre-computed fleet_detect_all JSON. Avoids duplicate detection.
# Usage: fleet_render_dashboard_from_data <data_json> <workspace>
fleet_render_dashboard_from_data() {
  local data="$1"
  local workspace="${2:-$(fleet_log_dir_or ./logs)}"

  local total healthy warn kill restart
  total=$(echo "$data" | jq -r '.summary.total // 0')
  healthy=$(echo "$data" | jq -r '.summary.healthy // 0')
  warn=$(echo "$data" | jq -r '.summary.warn // 0')
  kill=$(echo "$data" | jq -r '.summary.kill // 0')
  restart=$(echo "$data" | jq -r '.summary.restart // 0')

  echo "=== Fleet Controller Dashboard ==="
  echo "Time: $(_iso_now)"
  echo "Workspace: ${workspace}"
  local version_line
  version_line=$(fleet_version_drift_line "$workspace" 2>/dev/null) || version_line=""
  if [ -n "$version_line" ]; then
    echo "Version: ${version_line}"
  fi
  local marketplace_line
  marketplace_line=$(fleet_marketplace_mix_line "$workspace" 2>/dev/null) || marketplace_line=""
  if [ -n "$marketplace_line" ]; then
    echo "Marketplace: ${marketplace_line}"
  fi
  local self_check_line
  self_check_line=$(fleet_self_check_line "$workspace" 2>/dev/null) || self_check_line=""
  if [ -n "$self_check_line" ]; then
    echo "Self-check: ${self_check_line}"
  fi
  local spawn_line
  spawn_line=$(fleet_spawn_hold_line "$workspace" 2>/dev/null) || spawn_line=""
  if [ -n "$spawn_line" ]; then
    echo "Worker start refused: ${spawn_line}"
  fi
  local unreadable_line
  unreadable_line=$(fleet_log_unreadable_line "$workspace" "$data" 2>/dev/null) || unreadable_line=""
  if [ -n "$unreadable_line" ]; then
    echo "Log unreadable: ${unreadable_line}"
  fi
  local facts_line
  facts_line=$(fleet_control_facts_line "$workspace" 2>/dev/null) || facts_line=""
  if [ -n "$facts_line" ]; then
    echo "Control facts: ${facts_line}"
  fi
  if [ "$(echo "$data" | jq -r '.summary.queue_unread // false' 2>/dev/null)" = true ]; then
    echo "Spawn queue: not read this scan (lock busy or read failed); stale tickets with no worker are capped at WARN"
  fi
  local hold_line
  hold_line=$(fleet_control_hold_line "$workspace" 2>/dev/null) || hold_line=""
  if [ -n "$hold_line" ]; then
    echo "Control hold: ${hold_line}"
  fi
  echo ""

  if [ "$total" -eq 0 ]; then
    echo "No active pipelines"
  else
    # Header
    printf "%-12s %-12s %-6s %-8s %-9s %-9s %-10s %-10s %-8s %s\n" "TICKET" "PHASE" "STALL" "SEV" "AUTO-RETRO" "FINDINGS" "BLOCKED-BY" "DISPATCH" "HOLD" "ANOMALIES"
    printf "%-12s %-12s %-6s %-8s %-9s %-9s %-10s %-10s %-8s %s\n" "------" "------" "----" "--" "----------" "--------" "----------" "--------" "----" "--------"

    # Sort by severity descending, then by ticket ID
    echo "$data" | jq -r '.pipelines | sort_by([-.severity, .tid]) | .[] | "\(.tid)|\(.phase)|\(.hb_age_secs)|\(.severity)|\(.anomalies)"' | while IFS='|' read -r tid phase hb_age sev anomalies; do
      local icon label
      IFS='|' read -r icon label <<<"$(_severity_info "${sev:-0}")"

      # Format stall as human-readable
      local stall_str="${hb_age}s"
      if [ "${hb_age:-0}" -ge 3600 ]; then
        stall_str="$((hb_age / 3600))h$(((hb_age % 3600) / 60))m"
      elif [ "${hb_age:-0}" -ge 60 ]; then
        stall_str="$((hb_age / 60))m$((hb_age % 60))s"
      fi

      # Post-mortem auto-retro open issue count
      local pm_count
      pm_count=$(_postmortem_issue_count "$tid" "$workspace")
      local pm_str="${pm_count} open"

      local findings_str
      findings_str=$(_observer_findings_summary "$tid" "$workspace")

      # tracker-local-facts-read-migration (task 7.2): local-manifest fields.
      local blocked_by_str dispatch_str hold_str
      blocked_by_str=$(_fleet_dashboard_blocked_by "$tid")
      dispatch_str=$(_fleet_dashboard_dispatch_status "$tid")
      hold_str=$(_fleet_dashboard_hold_reason "$tid" "$workspace")

      printf "%-12s %-12s %-6s %s %-9s %-9s %-10s %-10s %-8s %s\n" "${tid}" "${phase}" "${stall_str}" "${icon}${label}" "${pm_str}" "${findings_str}" "${blocked_by_str}" "${dispatch_str}" "${hold_str}" "${anomalies}"
    done

    echo ""
    echo "Summary: ${total} active — ${healthy} healthy, ${warn} warn, ${kill} kill, ${restart} restart"
  fi

  # Fleet-wide detectors — must run regardless of active-pipeline count: an
  # idle workspace (0 active pipelines) is exactly when an operator most
  # needs to see a fleet-wide finding (e.g. D-11 "epic ready to dispatch").
  local fw_count
  fw_count=$(echo "$data" | jq -r '.fleet_wide | length // 0' 2>/dev/null || echo "0")
  if [ "${fw_count:-0}" -gt 0 ]; then
    echo ""
    echo "--- Fleet-Wide Detectors ---"
    echo "$data" | jq -r '.fleet_wide[] | "\(.name)|\(.severity)|\(.findings)"' 2>/dev/null | while IFS='|' read -r dname dsev dfindings; do
      local icon label
      IFS='|' read -r icon label <<<"$(_severity_info "${dsev:-0}")"
      [ -n "$dfindings" ] && echo "  ${icon} ${dname}: ${dfindings}" || echo "  ${icon} ${dname}: clear"
    done
  fi

  # PO-5: stopped and dead-lettered pipelines are excluded from the health
  # table (no detector runs on them) but are waiting on a person.
  local att_count
  att_count=$(echo "$data" | jq -r '(.attention // []) | length' 2>/dev/null || echo "0")
  if [ "${att_count:-0}" -gt 0 ]; then
    echo ""
    echo "--- Needs Attention (${att_count} stopped or dead-lettered) ---"
    echo "$data" | jq -r '.attention | sort_by(.tid) | .[] | [.tid, .kind, .reason, (.age_secs | tostring), .hint] | join("\u001f")' 2>/dev/null |
      while IFS=$'\x1f' read -r atid akind areason aage ahint; do
        echo "  ${atid}  ${akind}: ${areason}  ($(_fleet_dashboard_age "$aage") ago) — ${ahint}"
      done
  fi
}

# fleet_version_drift_line <workspace> — one line when a live fleetd runs
# another fleet-controller version than the installed one, else nothing
# (installed-root-resolution). fleetd writes <state_dir>/fleetd-version.json
# while the drift is confirmed; a file whose pid is gone is a stopped fleetd
# and prints nothing. Always returns 0.
fleet_version_drift_line() {
  local workspace="${1:-.}" dir file fields running installed action pid
  command -v jq >/dev/null 2>&1 || return 0
  for dir in "${FLEET_STATE_DIR:-}" "$workspace"; do
    if [ -n "$dir" ] && [ -f "$dir/fleetd-version.json" ]; then
      file="$dir/fleetd-version.json"
      break
    fi
  done
  if [ -z "${file:-}" ]; then
    return 0
  fi
  fields=$(jq -r '[.running // "", .installed // "", .action // "", (.pid // "" | tostring)] | join("\u001f")' "$file" 2>/dev/null) || return 0
  IFS=$'\x1f' read -r running installed action pid <<<"$fields"
  case "$pid" in '' | *[!0-9]*) return 0 ;; esac
  case "${running}${installed}" in '' | *[!A-Za-z0-9._+-]*) return 0 ;; esac
  if [ -z "$running" ] || [ -z "$installed" ] || [ "$running" = "$installed" ]; then
    return 0
  fi
  if [ ! -d "/proc/$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  if [ "$action" = "exit" ]; then
    echo "fleetd runs fleet-controller ${running}, ${installed} is installed: fleetd exits for a restart once its workers are done"
  else
    echo "fleetd runs fleet-controller ${running}, ${installed} is installed: restart fleetd to run it"
  fi
  return 0
}

# _fleet_fleetd_pidfile_pid — the pid on line 1 of fleetd's pidfile when that
# process is alive, else nothing. The places a fleetd keeps its pidfile:
# FLEETD_PIDFILE, the control directory, the private scratch directory. A
# fleetd started with another --pidfile is not found. Regular files only, no
# link. Never fails.
_fleet_fleetd_pidfile_pid() {
  local cand first control=""
  if [ -n "${FLEET_CONTROL_STATE_DIR:-}" ]; then
    control="${FLEET_CONTROL_STATE_DIR}/fleetd.pid"
  fi
  for cand in "${FLEETD_PIDFILE:-}" "$control" \
    "${TICKET_TMP_DIR:-/tmp/ticket-auto-$(id -u)}/fleetd.pid"; do
    [ -n "$cand" ] || continue
    case "$cand" in /*) ;; *) continue ;; esac
    [ -f "$cand" ] && [ ! -L "$cand" ] || continue
    first=""
    IFS= read -r first <"$cand" 2>/dev/null || true
    case "$first" in '' | *[!0-9]*) continue ;; esac
    [ "${#first}" -le 10 ] || continue
    if [ -d "/proc/$first" ] || kill -0 "$first" 2>/dev/null; then
      echo "$first"
      return 0
    fi
  done
  return 0
}

# fleet_self_check_line <workspace> — one line when a live fleetd runs with
# a deployment file (two-user-split P1, fleetd/assurance.py) and its
# self-check has not passed, else nothing. fleetd writes
# fleetd-self-check.json in its control root only when a deployment file is
# present. The file is read only as a regular file of at most 64 KiB whose
# pid is the pid in fleetd's own pidfile; only item ids of a fixed shape are
# printed. Always returns 0.
fleet_self_check_line() {
  local workspace="${1:-.}" dir file="" fsize pid result ids id shown=""
  command -v jq >/dev/null 2>&1 || return 0
  for dir in "${FLEET_CONTROL_STATE_DIR:-}" "${FLEET_STATE_DIR:-}" "$workspace"; do
    if [ -n "$dir" ] && [ -f "$dir/fleetd-self-check.json" ] && [ ! -L "$dir/fleetd-self-check.json" ]; then
      file="$dir/fleetd-self-check.json"
      break
    fi
  done
  [ -n "$file" ] || return 0
  fsize=$(wc -c <"$file" 2>/dev/null | tr -d ' ') || fsize=""
  case "$fsize" in '' | *[!0-9]*) return 0 ;; esac
  [ "${#fsize}" -le 6 ] && [ "$fsize" -le 65536 ] || return 0
  pid=$(jq -r '.pid // "" | tostring' "$file" 2>/dev/null) || pid=""
  case "$pid" in '' | *[!0-9]*) return 0 ;; esac
  [ "$pid" = "$(_fleet_fleetd_pidfile_pid)" ] || return 0
  result=$(jq -r '.result // "" | tostring' "$file" 2>/dev/null) || result=""
  [ "$result" = "pass" ] && return 0
  ids=$(jq -r '(.failed // [])[] | tostring' "$file" 2>/dev/null) || ids=""
  while IFS= read -r id; do
    case "$id" in '' | *[!a-z0-9-]*) continue ;; esac
    [ "${#id}" -le 40 ] || continue
    shown="${shown:+$shown, }$id"
  done <<<"$ids"
  [ -n "$shown" ] || shown="unknown"
  echo "FAIL (${shown}): fleetd dispatches nothing until every item passes (fleet-controller docs/control-trust-debt.md section 13a)"
  return 0
}

# fleet_marketplace_mix_line <workspace> — one line when a live fleetd found
# at its start that ticket-auto-pipeline is installed from another
# marketplace than fleet-controller, or than the one isolated workers enable
# (plugin-repo-split D14, fleetd/marketplace_mix.py), else nothing. fleetd
# writes fleetd-marketplace.json in its control root while that holds. The
# file is read only as a regular file of at most 4 KiB whose pid is the pid
# in fleetd's own pidfile; a marketplace name is printed only when it has
# letters, digits, ".", "_" and "-" alone. Always returns 0.
fleet_marketplace_mix_line() {
  local workspace="${1:-.}" dir file="" fsize fields pid pipeline expected why
  command -v jq >/dev/null 2>&1 || return 0
  for dir in "${FLEET_CONTROL_STATE_DIR:-}" "${FLEET_STATE_DIR:-}" "$workspace"; do
    if [ -n "$dir" ] && [ -f "$dir/fleetd-marketplace.json" ] && [ ! -L "$dir/fleetd-marketplace.json" ]; then
      file="$dir/fleetd-marketplace.json"
      break
    fi
  done
  [ -n "$file" ] || return 0
  fsize=$(wc -c <"$file" 2>/dev/null | tr -d ' ') || fsize=""
  case "$fsize" in '' | *[!0-9]*) return 0 ;; esac
  [ "${#fsize}" -le 5 ] && [ "$fsize" -le 4096 ] || return 0
  fields=$(jq -r '[(.pid // "" | tostring), (.pipeline // "" | tostring), (.expected // "" | tostring), (.why // "" | tostring)] | join("\u001f")' "$file" 2>/dev/null) || return 0
  IFS=$'\x1f' read -r pid pipeline expected why <<<"$fields"
  case "$pid" in '' | *[!0-9]*) return 0 ;; esac
  [ "$pid" = "$(_fleet_fleetd_pidfile_pid)" ] || return 0
  case "$pipeline" in '' | *[!A-Za-z0-9._-]*) return 0 ;; esac
  case "$expected" in '' | *[!A-Za-z0-9._-]*) return 0 ;; esac
  [ "${#pipeline}" -le 100 ] && [ "${#expected}" -le 100 ] || return 0
  [ "$pipeline" != "$expected" ] || return 0
  if [ "$why" = "workers" ]; then
    echo "ticket-auto-pipeline is installed from ${pipeline}, workers enable it from ${expected}: set FLEET_WORKER_PLUGIN_MARKETPLACE=${pipeline}"
  else
    echo "ticket-auto-pipeline is installed from ${pipeline}, fleet-controller from ${expected}: install all four plugins from one marketplace"
  fi
  return 0
}

# fleet_spawn_hold_line <workspace> — one line when a live fleetd holds
# tickets whose worker the spawner does not start (two-user-split P2,
# fleetd/spawn_hold.py). Read from fleetd-spawn-hold.json in fleetd's control
# root by the rules of fleet_self_check_line. Only ticket ids and codes of a
# fixed shape are printed, at most five tickets. Always returns 0.
fleet_spawn_hold_line() {
  local workspace="${1:-.}" dir file="" fsize pid rows="" tid code n=0 shown=""
  command -v jq >/dev/null 2>&1 || return 0
  for dir in "${FLEET_CONTROL_STATE_DIR:-}" "${FLEET_STATE_DIR:-}" "$workspace"; do
    if [ -n "$dir" ] && [ -f "$dir/fleetd-spawn-hold.json" ] && [ ! -L "$dir/fleetd-spawn-hold.json" ]; then
      file="$dir/fleetd-spawn-hold.json"
      break
    fi
  done
  [ -n "$file" ] || return 0
  fsize=$(wc -c <"$file" 2>/dev/null | tr -d ' ') || fsize=""
  case "$fsize" in '' | *[!0-9]*) return 0 ;; esac
  [ "${#fsize}" -le 6 ] && [ "$fsize" -le 262144 ] || return 0
  pid=$(jq -r '.pid // "" | tostring' "$file" 2>/dev/null) || pid=""
  case "$pid" in '' | *[!0-9]*) return 0 ;; esac
  [ "$pid" = "$(_fleet_fleetd_pidfile_pid)" ] || return 0
  rows=$(jq -r '(.held // [])[] | select(.shown == true) | [(.tid // "" | tostring), (.code // "" | tostring)] | join("\u001f")' "$file" 2>/dev/null) || rows=""
  while IFS=$'\x1f' read -r tid code; do
    case "$tid" in '' | *[!A-Za-z0-9_-]*) continue ;; esac
    [ "${#tid}" -le 64 ] || continue
    case "$code" in '' | *[!A-Z0-9_]*) continue ;; esac
    [ "${#code}" -le 64 ] || continue
    n=$((n + 1))
    if [ "$n" -le 5 ]; then
      shown="${shown}${shown:+, }${tid} (${code})"
    fi
  done <<<"$rows"
  [ "$n" -gt 0 ] || return 0
  if [ "$n" -gt 5 ]; then
    shown="${shown} and $((n - 5)) more"
  fi
  echo "${n} ticket(s) held, the spawner starts no worker for them: ${shown}. Each keeps its step; fleetd tries again by itself, and the hold clears when a worker starts (fleet-controller docs/spawner-protocol.md, \"Error codes\")"
  return 0
}

# fleet_control_facts_line <workspace> — one line when a live fleetd with
# FLEET_CONTROL_FACTS on records control facts (control-recorded-facts,
# slice 2; fleetd writes control-facts-status.json in its control root). The
# file is read only as a regular file of at most 64 KiB, and only when its
# pid is the pid in fleetd's own pidfile; only numbers and fixed words are
# printed. Nothing with the flag off (fleetd never writes the file). Never
# fails.
# _fleet_control_facts_status_file <workspace> — the path of a live
# fleetd's control-facts-status.json: a regular file (not a link) of at most
# 64 KiB whose pid is the pid in fleetd's own pidfile. Prints nothing
# otherwise. Needs jq.
_fleet_control_facts_status_file() {
  local workspace="${1:-.}" dir file="" fsize pid
  for dir in "${FLEET_CONTROL_STATE_DIR:-}" "${FLEET_STATE_DIR:-}" "$workspace"; do
    if [ -n "$dir" ] && [ -f "$dir/control-facts-status.json" ] && [ ! -L "$dir/control-facts-status.json" ]; then
      file="$dir/control-facts-status.json"
      break
    fi
  done
  [ -n "$file" ] || return 0
  fsize=$(wc -c <"$file" 2>/dev/null | tr -d ' ') || fsize=""
  case "$fsize" in '' | *[!0-9]*) return 0 ;; esac
  [ "${#fsize}" -le 6 ] && [ "$fsize" -le 65536 ] || return 0
  pid=$(jq -r '.pid // "" | tostring' "$file" 2>/dev/null) || pid=""
  case "$pid" in '' | *[!0-9]*) return 0 ;; esac
  [ "$pid" = "$(_fleet_fleetd_pidfile_pid)" ] || return 0
  echo "$file"
}

fleet_control_facts_line() {
  local workspace="${1:-.}" file state pending gap tickets
  command -v jq >/dev/null 2>&1 || return 0
  file=$(_fleet_control_facts_status_file "$workspace") || file=""
  [ -n "$file" ] || return 0
  state=$(jq -r '.state // "" | tostring' "$file" 2>/dev/null) || state=""
  case "$state" in ok | opening | fault | closed) ;; *) state="unknown" ;; esac
  pending=$(jq -r '.pending // 0 | tostring' "$file" 2>/dev/null) || pending=0
  gap=$(jq -r '.gap // 0 | tostring' "$file" 2>/dev/null) || gap=0
  tickets=$(jq -r '.tickets // 0 | tostring' "$file" 2>/dev/null) || tickets=0
  case "$pending" in '' | *[!0-9]*) pending=0 ;; esac
  case "$gap" in '' | *[!0-9]*) gap=0 ;; esac
  case "$tickets" in '' | *[!0-9]*) tickets=0 ;; esac
  if [ "$state" = "fault" ]; then
    echo "recording to memory only: the ledger is not usable (${pending} record(s) waiting, ${gap} dropped). Check the ledger (fleet-controller docs/control-recorded-facts.md), repair it, restart fleetd."
  else
    echo "recording (ledger ${state}, ${tickets} ticket(s), ${pending} record(s) waiting, ${gap} dropped). Observe only: no decision reads them yet."
  fi
  return 0
}

# fleet_control_hold_line <workspace> — one line when a live fleetd with
# FLEET_CONTROL_FACTS on pauses tickets under a control hold (a
# contradiction between a worker's lines and fleetd's control facts;
# control-recorded-facts slice 4c, fleetd/control_hold.py). Read from the
# same status file as fleet_control_facts_line. Only ticket ids, codes of a
# fixed shape and seconds are printed, at most five tickets. A
# DIRECTIVE_CHANGED pause (slice 6b-B2, a person code) names the epic and
# the confirm command; with the ledger in fault it says to repair the ledger
# first (the confirm command refuses a faulted ledger). Never fails.
fleet_control_hold_line() {
  local workspace="${1:-.}" file rows="" total tid code secs epic n=0 shown="" more=0
  local state="" directive=0 other=0 confirm where="in their own terminal"
  command -v jq >/dev/null 2>&1 || return 0
  file=$(_fleet_control_facts_status_file "$workspace") || file=""
  [ -n "$file" ] || return 0
  rows=$(jq -r '(.control_holds // [])[] | [(.tid // "" | tostring), (.code // "" | tostring), (.remaining_secs // "" | tostring), (.epic // "" | tostring)] | join("\u001f")' "$file" 2>/dev/null) || rows=""
  total=$(jq -r '.control_holds_total // 0 | tostring' "$file" 2>/dev/null) || total=0
  state=$(jq -r '.state // "" | tostring' "$file" 2>/dev/null) || state=""
  case "$total" in '' | *[!0-9]*) total=0 ;; esac
  while IFS=$'\x1f' read -r tid code secs epic; do
    case "$tid" in '' | *[!A-Za-z0-9._-]* | [._-]*) continue ;; esac
    [ "${#tid}" -le 64 ] || continue
    case "$code" in '' | *[!A-Z_]*) continue ;; esac
    [ "${#code}" -le 32 ] || continue
    case "$secs" in *[!0-9]*) secs="" ;; esac
    [ "${#secs}" -le 6 ] || secs=""
    case "$epic" in *[!A-Za-z0-9._-]* | [._-]*) epic="" ;; esac
    [ "${#epic}" -le 64 ] || epic=""
    n=$((n + 1))
    if [ "$code" = "DIRECTIVE_CHANGED" ]; then
      directive=$((directive + 1))
    else
      other=$((other + 1))
    fi
    if [ "$n" -le 5 ]; then
      if [ "$code" = "DIRECTIVE_CHANGED" ]; then
        confirm="fleet-directive-confirm.sh ${epic:-<epic>}"
        declare -f fleet_managed >/dev/null 2>&1 ||
          source "$_DASH_DIR/fleet-config.sh" 2>/dev/null || true
        if declare -f fleet_managed >/dev/null 2>&1 && fleet_managed; then
          confirm="open ${epic:-the epic} in the dashboard, then Decisions"
          where="in the dashboard"
        fi
        if [ "$state" = "fault" ]; then
          shown="${shown}${shown:+, }${tid} (${code}, ledger fault: repair it, then confirm: ${confirm})"
        else
          shown="${shown}${shown:+, }${tid} (${code}, waits for a person: ${confirm})"
        fi
      elif [ -n "$secs" ]; then
        shown="${shown}${shown:+, }${tid} (${code}, ${secs}s left)"
      else
        shown="${shown}${shown:+, }${tid} (${code}, until a person releases it)"
      fi
    fi
  done <<<"$rows"
  [ "$n" -gt 0 ] || return 0
  [ "$total" -ge "$n" ] || total=$n
  more=$((total - (n < 5 ? n : 5)))
  if [ "$more" -gt 0 ]; then
    shown="${shown} and ${more} more"
  fi
  if [ "$directive" -gt 0 ] && [ "$other" -eq 0 ]; then
    echo "${total} ticket(s) paused by a control hold: ${shown}. Their epic's Branch Directive changed to a looser one: a person confirms it ${where}, or puts the directive back in the tracker. No step is dispatched and fleetd merges nothing for them until then. A running worker is not stopped."
  elif [ "$directive" -gt 0 ]; then
    echo "${total} ticket(s) paused by a control hold: ${shown}. A worker's lines contradict fleetd's control facts, or an epic's Branch Directive changed to a looser one (a person confirms it); no step is dispatched for them until the pause ends. A running worker is not stopped."
  else
    echo "${total} ticket(s) paused by a control hold: ${shown}. A worker's lines contradict fleetd's control facts; no step is dispatched for them until the pause ends. A running worker is not stopped."
  fi
  return 0
}

# fleet_log_unreadable_line <workspace> — one line when a live fleetd holds
# tickets because it cannot read one of their log files (LOG_UNREADABLE;
# fleetd/log_hold.py writes <state_dir>/fleetd-log-unreadable.json). Prints
# nothing when the file is absent, lists no ticket, or was left by a fleetd
# that no longer runs. Only ticket ids and reason codes of a fixed shape are
# printed, at most five tickets. Never fails.
fleet_log_unreadable_line() {
  local workspace="${1:-.}" data="${2:-}" dir file="" pid rows="" tid reason name n=0 shown="" more=0
  local seen=" " oversize=0 other=0 stuck_rows="" stuck="" stuck_n=0
  command -v jq >/dev/null 2>&1 || return 0
  # The state file is in a directory a worker can write: it is read only as
  # a regular file (a link, a FIFO or a file over 256 KiB is not read), and
  # only when its pid is the pid in fleetd's own pidfile.
  for dir in "${FLEET_STATE_DIR:-}" "$workspace"; do
    if [ -n "$dir" ] && [ -f "$dir/fleetd-log-unreadable.json" ] && [ ! -L "$dir/fleetd-log-unreadable.json" ]; then
      file="$dir/fleetd-log-unreadable.json"
      break
    fi
  done
  if [ -n "$file" ]; then
    local fsize
    fsize=$(wc -c <"$file" 2>/dev/null | tr -d ' ') || fsize=""
    case "$fsize" in '' | *[!0-9]*) fsize=999999999 ;; esac
    if [ "${#fsize}" -gt 6 ] || [ "$fsize" -gt 262144 ]; then
      file=""
    fi
  fi
  if [ -n "$file" ]; then
    pid=$(jq -r '.pid // "" | tostring' "$file" 2>/dev/null) || pid=""
    case "$pid" in
    '' | *[!0-9]*) ;;
    *)
      if [ "$pid" = "$(_fleet_fleetd_pidfile_pid)" ]; then
        rows=$(jq -r '(.held // [])[] | [(.tid // "" | tostring), (.reason // "" | tostring), (.file // "" | tostring)] | join("\u001f")' "$file" 2>/dev/null) || rows=""
        # Tickets whose log can be read again, where what the hold put off
        # keeps failing (fleetd tries again by itself).
        stuck_rows=$(jq -r '(.replay_failed // [])[] | tostring' "$file" 2>/dev/null) || stuck_rows=""
      fi
      ;;
    esac
  fi
  # The rows the bash scan itself refused (fleet_detect_all's log_unreadable).
  if [ -n "$data" ]; then
    local more_rows
    more_rows=$(jq -r '(.log_unreadable // [])[] | [(.tid // "" | tostring), (.reason // "" | tostring), (.file // "" | tostring)] | join("\u001f")' <<<"$data" 2>/dev/null) || more_rows=""
    if [ -n "$more_rows" ]; then
      rows="${rows}${rows:+$'\n'}${more_rows}"
    fi
  fi
  while IFS=$'\x1f' read -r tid reason name; do
    case "$tid" in '' | *[!A-Za-z0-9_-]*) continue ;; esac
    [ "${#tid}" -le 64 ] || continue
    case "$reason" in '' | *[!a-z-]*) continue ;; esac
    [ "${#reason}" -le 32 ] || continue
    case "$name" in *[!A-Za-z0-9._-]*) name="" ;; esac
    [ "${#name}" -le 160 ] || name=""
    case "$seen" in *" $tid "*) continue ;; esac
    seen="${seen}${tid} "
    n=$((n + 1))
    if [ "$reason" = "oversize" ]; then oversize=1; else other=1; fi
    if [ "$n" -le 5 ]; then
      shown="${shown}${shown:+, }${tid} ${name:+${name} }(${reason})"
    else
      more=$((more + 1))
    fi
  done <<<"$rows"
  while IFS= read -r tid; do
    case "$tid" in '' | *[!A-Za-z0-9_-]*) continue ;; esac
    [ "${#tid}" -le 64 ] || continue
    stuck_n=$((stuck_n + 1))
    if [ "$stuck_n" -le 5 ]; then
      stuck="${stuck}${stuck:+, }${tid}"
    fi
  done <<<"$stuck_rows"
  if [ "$stuck_n" -gt 5 ]; then
    stuck="${stuck} and $((stuck_n - 5)) more"
  fi
  if [ "$stuck_n" -gt 0 ]; then
    stuck="${stuck_n} ticket(s) whose log can be read again, but what the hold put off failed (replay-failed): ${stuck}. fleetd tries again every 10 minutes; a fleetd restart reconciles them."
  fi
  if [ "$n" -eq 0 ]; then
    if [ -n "$stuck" ]; then
      echo "$stuck"
    fi
    return 0
  fi
  if [ "$more" -gt 0 ]; then
    shown="${shown} and ${more} more"
  fi
  local fix=""
  if [ "$other" -eq 1 ]; then
    fix=" Put a regular file back at that name."
  fi
  if [ "$oversize" -eq 1 ]; then
    fix="${fix} oversize: the file is over the read limit; raise FLEET_LOG_READ_LIMIT_MB or archive the file."
  fi
  echo "${n} ticket(s) with a log file that is not read (LOG_UNREADABLE): ${shown}. No decision is made for them until the file can be read.${fix}${stuck:+ ${stuck}}"
  return 0
}

# _fleet_dashboard_age <secs> — compact human age: 45s, 12m, 3h4m, 2d5h.
_fleet_dashboard_age() {
  local s="${1:-0}"
  [[ "$s" =~ ^[0-9]+$ ]] || s=0
  if [ "$s" -ge 86400 ]; then
    echo "$((s / 86400))d$(((s % 86400) / 3600))h"
  elif [ "$s" -ge 3600 ]; then
    echo "$((s / 3600))h$(((s % 3600) / 60))m"
  elif [ "$s" -ge 60 ]; then
    echo "$((s / 60))m"
  else
    echo "${s}s"
  fi
}

# ── fleet_write_report_from_data ─────────────────────────────────────────────────
# Write markdown report from pre-computed fleet_detect_all JSON.
# Usage: fleet_write_report_from_data <data_json> <workspace>
fleet_write_report_from_data() {
  local data="$1"
  local workspace="${2:-$(fleet_log_dir_or ./logs)}"
  local report_dir="${workspace}/reports"
  local report_file="${report_dir}/fleet-dashboard.md"

  mkdir -p "$report_dir"

  local total healthy warn kill restart
  total=$(echo "$data" | jq -r '.summary.total // 0')
  healthy=$(echo "$data" | jq -r '.summary.healthy // 0')
  warn=$(echo "$data" | jq -r '.summary.warn // 0')
  kill=$(echo "$data" | jq -r '.summary.kill // 0')
  restart=$(echo "$data" | jq -r '.summary.restart // 0')

  # Build the report
  {
    echo "# Fleet Controller Report"
    echo ""
    echo "**Time:** $(_iso_now)"
    echo "**Workspace:** \`${workspace}\`"
    local version_line
    version_line=$(fleet_version_drift_line "$workspace" 2>/dev/null) || version_line=""
    if [ -n "$version_line" ]; then
      echo "**Version:** ${version_line}"
    fi
    local marketplace_line
    marketplace_line=$(fleet_marketplace_mix_line "$workspace" 2>/dev/null) || marketplace_line=""
    if [ -n "$marketplace_line" ]; then
      echo "**Marketplace:** ${marketplace_line}"
    fi
    local self_check_line
    self_check_line=$(fleet_self_check_line "$workspace" 2>/dev/null) || self_check_line=""
    if [ -n "$self_check_line" ]; then
      echo "**Self-check:** ${self_check_line}"
    fi
    local spawn_line
    spawn_line=$(fleet_spawn_hold_line "$workspace" 2>/dev/null) || spawn_line=""
    if [ -n "$spawn_line" ]; then
      echo "**Worker start refused:** ${spawn_line}"
    fi
    local unreadable_line
    unreadable_line=$(fleet_log_unreadable_line "$workspace" "$data" 2>/dev/null) || unreadable_line=""
    if [ -n "$unreadable_line" ]; then
      echo "**Log unreadable:** ${unreadable_line}"
    fi
    local facts_line
    facts_line=$(fleet_control_facts_line "$workspace" 2>/dev/null) || facts_line=""
    if [ -n "$facts_line" ]; then
      echo "**Control facts:** ${facts_line}"
    fi
    local hold_line
    hold_line=$(fleet_control_hold_line "$workspace" 2>/dev/null) || hold_line=""
    if [ -n "$hold_line" ]; then
      echo "**Control hold:** ${hold_line}"
    fi
    echo ""

    if [ "$total" -eq 0 ]; then
      echo "No active pipelines"
      echo ""
      echo "**Summary:** 0 active pipelines"
      echo ""
    else
      echo "## Health Table"
      echo ""
      echo "| Ticket | Phase | Stall | Severity | Findings | Blocked-by | Dispatch | Hold | Anomalies |"
      echo "|--------|-------|-------|----------|----------|------------|----------|------|-----------|"

      echo "$data" | jq -r '.pipelines | sort_by([-.severity, .tid]) | .[] | "\(.tid)|\(.phase)|\(.hb_age_secs)|\(.severity)|\(.anomalies)"' | while IFS='|' read -r tid phase hb_age sev anomalies; do
        local findings_str
        findings_str=$(_observer_findings_summary "$tid" "$workspace")
        # tracker-local-facts-read-migration (task 7.2): local-manifest fields.
        local blocked_by_str dispatch_str hold_str
        blocked_by_str=$(_fleet_dashboard_blocked_by "$tid")
        dispatch_str=$(_fleet_dashboard_dispatch_status "$tid")
        hold_str=$(_fleet_dashboard_hold_reason "$tid" "$workspace")
        echo "| ${tid} | ${phase} | ${hb_age}s | ${sev} | ${findings_str} | ${blocked_by_str} | ${dispatch_str} | ${hold_str} | ${anomalies} |"
      done

      echo ""
      echo "**Summary:** ${total} active — ${healthy} 🟢 healthy, ${warn} 🟡 warn, ${kill} 🔴 kill, ${restart} 💀 restart"
    fi

    # Fleet-wide detector section in markdown — must run regardless of
    # active-pipeline count: an idle workspace (0 active pipelines) is
    # exactly when an operator most needs to see a fleet-wide finding
    # (e.g. D-11 "epic ready to dispatch").
    local fw_count
    fw_count=$(echo "$data" | jq -r '.fleet_wide | length // 0' 2>/dev/null || echo "0")
    if [ "${fw_count:-0}" -gt 0 ]; then
      echo "## Fleet-Wide Detectors"
      echo ""
      echo "| Detector | Severity | Findings |"
      echo "|----------|----------|----------|"

      echo "$data" | jq -r '.fleet_wide[] | "\(.name)|\(.severity)|\(.findings // "clear")"' 2>/dev/null | while IFS='|' read -r dname dsev dfindings; do
        local icon label
        IFS='|' read -r icon label <<<"$(_severity_info "${dsev:-0}")"
        echo "| ${dname} | ${icon} ${label} (${dsev}) | ${dfindings:-clear} |"
      done
      echo ""
    fi

    # PO-5: stopped / dead-lettered pipelines, visible with their reason.
    local att_count
    att_count=$(echo "$data" | jq -r '(.attention // []) | length' 2>/dev/null || echo "0")
    if [ "${att_count:-0}" -gt 0 ]; then
      echo "## Needs Attention"
      echo ""
      echo "Stopped or dead-lettered pipelines. No detector watches these; each is waiting on a person."
      echo ""
      echo "| Ticket | Kind | Reason | Since | Next step |"
      echo "|--------|------|--------|-------|-----------|"
      echo "$data" | jq -r '.attention | sort_by(.tid) | .[] | [.tid, .kind, (.reason | gsub("\\|"; "\\\\|")), .since, .hint] | join("\u001f")' 2>/dev/null |
        while IFS=$'\x1f' read -r atid akind areason asince ahint; do
          echo "| ${atid} | ${akind} | ${areason} | ${asince} | ${ahint} |"
        done
      echo ""
    fi

    # Alert detail section — one subsection per pipeline with severity ≥ WARN
    local alerts
    alerts=$(echo "$data" | jq -r '[.pipelines[] | select(.severity >= 1)] | length')

    if [ "${alerts:-0}" -gt 0 ]; then
      echo ""
      echo "## Alerts"
      echo ""

      echo "$data" | jq -r '.pipelines[] | select(.severity >= 1) | "\(.tid)|\(.severity)|\(.anomalies)|\(.phase)"' | while IFS='|' read -r tid sev anomalies phase; do
        local icon label
        IFS='|' read -r icon label <<<"$(_severity_info "${sev:-1}")"

        echo "### ${icon} ${tid} — ${label}"
        echo ""
        echo "- **Phase:** ${phase}"
        echo "- **Severity:** ${label} (${sev})"
        echo "- **Anomalies:** ${anomalies}"
        echo ""

        # Collect diagnostic context
        echo "#### Diagnostic Context"
        echo ""
        echo '```'
        extract_diagnostics "$tid" "${phase}" "$workspace" 2>/dev/null || echo "  (diagnostics unavailable)"
        echo '```'
        echo ""
      done
    fi
  } >"$report_file"
}

# ── fleet_write_report ──────────────────────────────────────────────────────────
# Write health dashboard as markdown to logs/reports/fleet-dashboard.md.
# Thin wrapper — runs detection then delegates to _from_data variant.
# Usage: fleet_write_report [workspace]
fleet_write_report() {
  local workspace="${1:-$(fleet_log_dir_or ./logs)}"
  local report_dir="${workspace}/reports"
  local report_file="${report_dir}/fleet-dashboard.md"

  mkdir -p "$report_dir"

  local data
  if ! data=$(fleet_detect_all "$workspace" 2>/dev/null); then
    {
      echo "# Fleet Controller Report"
      echo ""
      echo "**Time:** $(_iso_now)"
      echo ""
      echo "⚠️  Error: fleet_detect_all failed"
    } >"$report_file"
    return 1
  fi

  fleet_write_report_from_data "$data" "$workspace"
  echo "fleet_write_report: wrote ${report_file}"
}
