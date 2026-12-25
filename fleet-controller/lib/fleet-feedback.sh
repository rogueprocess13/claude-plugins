#!/usr/bin/env bash
# Fleet feedback aggregation — collects META|planner-feedback entries from pipeline
# logs, groups by initiative-id, computes confidence drift, and writes structured
# JSON to REPOS_ROOT/.ticket-auto/initiatives/{ID}/feedback/{rundate}.json.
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
    wz_put() { _wz_absent "$1" && printf '%s\n' "$2" >"$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"; }
    wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_view_end() { :; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_FEEDBACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Per-ticket log-dir resolver (state-root-anchor): fleet_log_dir_or.
if ! declare -f fleet_log_dir_or >/dev/null 2>&1; then
  if [ -f "$_FEEDBACK_DIR/fleet-log-dir.sh" ]; then
    source "$_FEEDBACK_DIR/fleet-log-dir.sh"
  else
    fleet_log_dir_or() { printf '%s\n' "${1:-./logs}"; }
  fi
fi

# manifest-read.sh backs the initiative lookup below (tracker-planner-and-
# fallback-cutover, 4.6) — no live Linear read for this any more.
if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _lp=$(fleet_script_root_lib manifest-read.sh); then source "$_lp/manifest-read.sh"; fi
  else
    for _lp in "$HOME/.claude/skills/lib/manifest-read.sh" "$_FEEDBACK_DIR/../../ticket-auto-pipeline/lib/manifest-read.sh"; do
      [ -f "$_lp" ] && source "$_lp" && break
    done
  fi
fi

# planner-context-extract.sh is the shared Planner Context block reader
# (GitHub #513) — bridged from ticket-auto-pipeline the same way, never copied.
if ! declare -f planner_context_field >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _lp=$(fleet_script_root_lib planner-context-extract.sh); then source "$_lp/planner-context-extract.sh"; fi
  else
    for _lp in "$HOME/.claude/skills/lib/planner-context-extract.sh" "$_FEEDBACK_DIR/../../ticket-auto-pipeline/lib/planner-context-extract.sh"; do
      [ -f "$_lp" ] && source "$_lp" && break
    done
  fi
fi

# ── Helpers ──────────────────────────────────────────────────────────────────────

# The ticket's initiative, read from its local manifest (tracker-planner-
# and-fallback-cutover, 4.6 — renamed from _get_initiative_labels, which
# read a live INIT-* label). A ticket with a manifest but no initiative
# field is ungrouped (empty return, caller skips it same as before); a
# ticket with no manifest at all is reported distinctly by the caller,
# which checks ticket_manifest_exists itself before calling this.
# Args: tid
# Returns: the initiative id on stdout, or nothing.
_get_ticket_initiative() {
  local tid="$1"
  declare -f get_ticket_manifest_field >/dev/null 2>&1 || return 1
  get_ticket_manifest_field "$tid" initiative 2>/dev/null
}

# Parse the planner feedback JSON payload from a pipeline log line.
# The line format is: ISO|META|planner-feedback|info|{json_payload}
# Args: line
# Returns: JSON payload string (or empty if parse fails)
_parse_feedback_payload() {
  local line="$1"
  local payload
  # Join fields 5+ (MSG field may contain pipes in the JSON)
  payload=$(echo "$line" | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i<NF?"|":"")}')
  if echo "$payload" | jq -es '.[]' >/dev/null 2>&1; then
    echo "$payload"
  else
    return 1
  fi
}

# Check bc availability once on first use. Emits warning to stderr if missing.
# Without bc, drift computation degrades to 0 and labels to "none".
_BC_WARNED=false
_check_bc() {
  if ! command -v bc >/dev/null 2>&1; then
    if [ "$_BC_WARNED" = "false" ]; then
      echo "WARNING: bc not installed — drift computation degraded to 0" >&2
      _BC_WARNED=true
    fi
    return 1
  fi
  return 0
}

# Compute confidence drift between predicted and actual.
# Args: predicted (float), actual (float)
# Returns: drift value (negative = overestimated, positive = underestimated)
_compute_drift() {
  local predicted="${1:-0}"
  local actual="${2:-0}"
  if _check_bc; then
    echo "$actual - $predicted" | bc -l 2>/dev/null || echo "0"
  else
    echo "0"
  fi
}

# Determine drift severity label.
# Args: drift_value
_drift_label() {
  local drift="${1:-0}"
  drift=$(printf "%.3f" "$drift" 2>/dev/null || echo "0")
  if _check_bc; then
    if (($(echo "$drift < -0.20" | bc -l 2>/dev/null))); then
      echo "major"
    elif (($(echo "$drift < -0.10" | bc -l 2>/dev/null))); then
      echo "minor"
    else
      echo "none"
    fi
  else
    echo "none"
  fi
}

# ── fleet_aggregate_feedback ────────────────────────────────────────────────────
# Main entry point: aggregate planner feedback across all active pipeline logs.
# Usage: fleet_aggregate_feedback [workspace] [--initiative ID]
fleet_aggregate_feedback() {
  local workspace="$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")"
  local filter_initiative=""
  local dry_run="${FLEET_DRY_RUN:-false}"

  # Parse optional flags. First positional arg (if not a flag) is workspace.
  while [ $# -gt 0 ]; do
    case "$1" in
    --initiative)
      filter_initiative="$2"
      shift 2
      ;;
    --dry-run)
      dry_run="true"
      shift
      ;;
    --*) shift ;; # skip unknown flags
    *)
      workspace="$1"
      shift
      ;;
    esac
  done

  local repos_root="${REPOS_ROOT:-}"
  if [ -z "$repos_root" ]; then
    echo "WARNING: REPOS_ROOT not set — feedback output path may be incorrect" >&2
    repos_root="${HOME}/.ticket-auto"
  fi

  local rundate
  rundate=$(date +%Y-%m-%d)

  echo "fleet_feedback: scanning pipeline logs in ${workspace}..."

  if [ ! -d "$workspace" ]; then
    echo "no pipeline logs found (workspace ${workspace} does not exist)"
    return 0
  fi

  # Collect feedback entries by initiative
  declare -A FEEDBACK_SOURCES       # initiative_id → JSON array of feedback entries
  declare -A READINESS_GAPS_BY_INIT # initiative_id → aggregated readiness_gaps JSON object
  local total_entries=0
  local readiness_gap_total=0 # readiness-feedback-loop — sum of gate-stop + no-test-user occurrences

  declare -f fleet_view_scan >/dev/null 2>&1 && fleet_view_scan "$workspace"
  for log_file in "$workspace"/*-pipeline.log; do
    declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file" && continue
    [ -f "$log_file" ] || continue

    local tid
    tid=$(basename "$log_file" | sed 's/-pipeline.log$//')
    [ -z "$tid" ] && continue

    # Find META|planner-feedback entries in this pipeline log
    local fb_lines log_view
    wz_view "$log_file" || continue
    log_view="$_WZ_PATH"
    fb_lines=$(command grep '|META|planner-feedback|' "$log_view" 2>/dev/null || true)

    # readiness-feedback-loop: scan for the two readiness-gap signals
    # independently of whether this ticket ever wrote a planner-feedback
    # entry — a gate-stopped ticket never reaches implement, so it never
    # writes one, and is the exact case this scan exists to surface.
    local gate_stop_lines gate_stop_n verify_notuser_n
    gate_stop_lines=$(command grep -a '|META|gate-stop|fail|TICKET_NOT_READY' "$log_view" 2>/dev/null || true)
    gate_stop_n=$(printf '%s\n' "$gate_stop_lines" | grep -c . 2>/dev/null || true)
    [ -z "$gate_stop_n" ] && gate_stop_n=0
    verify_notuser_n=$(command grep -c '|VERIFY|pre-flight|fail|No test user found' "$log_view" 2>/dev/null || true)
    [ -z "$verify_notuser_n" ] && verify_notuser_n=0

    # Nothing of interest in this log at all — skip before any manifest
    # lookup, preserving the original lazy-skip behavior for the common case.
    if [ -z "$fb_lines" ] && [ "$gate_stop_n" -eq 0 ] && [ "$verify_notuser_n" -eq 0 ]; then
      continue
    fi

    # Get this ticket's initiative from its local manifest — no manifest at
    # all and manifest-with-no-initiative are reported distinctly (4.6).
    if ! declare -f ticket_manifest_exists >/dev/null 2>&1 || ! ticket_manifest_exists "$tid"; then
      echo "  tid=${tid}: skipping (no ticket manifest)" >&2
      continue
    fi
    local initiatives
    initiatives=$(_get_ticket_initiative "$tid" 2>/dev/null || true)
    [ -z "$initiatives" ] && echo "  tid=${tid}: skipping (manifest has no initiative)" >&2 && continue

    # ── Readiness-gap accumulation (readiness-feedback-loop) ─────────────
    if [ "$gate_stop_n" -gt 0 ] || [ "$verify_notuser_n" -gt 0 ]; then
      readiness_gap_total=$((readiness_gap_total + gate_stop_n + verify_notuser_n))

      # Per-code counts across every TICKET_NOT_READY occurrence on this
      # ticket — a recurring gate-stop (multiple resume attempts) adds to
      # gate_stop_count each time but contributes only one affected_tickets
      # entry (deduplicated below).
      local codes_json="{}"
      if [ "$gate_stop_n" -gt 0 ]; then
        local all_codes
        # A line with no " — " (no script writes it) has no code list: it
        # counts under `unknown`, the writer's own word for a stop with no
        # codes, never with the log line as its key. LC_ALL=C: `.*` then
        # also takes a byte that is not text.
        all_codes=$(printf '%s\n' "$gate_stop_lines" | LC_ALL=C sed '/TICKET_NOT_READY — /!s/.*/unknown/; s/.*TICKET_NOT_READY — //' | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; /^$/d')
        codes_json=$(printf '%s\n' "$all_codes" | jq -Rsc '
          split("\n") | map(select(length > 0))
          | reduce .[] as $c ({}; .[$c] = ((.[$c] // 0) + 1))
        ' 2>/dev/null) || codes_json="{}"
      fi

      for init_id in $initiatives; do
        [ -n "$filter_initiative" ] && [ "$init_id" != "$filter_initiative" ] && continue
        local rkey="rg_${init_id}"
        local existing="${READINESS_GAPS_BY_INIT[$rkey]:-}"
        [ -z "$existing" ] && existing='{"gate_stop_count":0,"gate_stop_codes":{},"verify_no_test_user_count":0,"affected_tickets":[]}'
        READINESS_GAPS_BY_INIT[$rkey]=$(echo "$existing" | jq -c \
          --argjson gsc "$gate_stop_n" --argjson vnu "$verify_notuser_n" \
          --argjson codes "$codes_json" --arg tid "$tid" \
          '.gate_stop_count += $gsc
           | .verify_no_test_user_count += $vnu
           | .gate_stop_codes = (
               reduce ($codes | to_entries[]) as $e (
                 .gate_stop_codes; .[$e.key] = ((.[$e.key] // 0) + $e.value)
               )
             )
           | .affected_tickets = ((.affected_tickets + [$tid]) | unique)' 2>/dev/null) || true
      done
    fi

    # ── planner-feedback accumulation (existing) ──────────────────────────
    [ -z "$fb_lines" ] && continue

    # Process each feedback entry
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      local payload
      if ! payload=$(_parse_feedback_payload "$line" 2>/dev/null); then
        echo "  tid=${tid}: warning — malformed JSON in planner-feedback entry, skipping" >&2
        continue
      fi

      total_entries=$((total_entries + 1))

      # Attach source ticket and timestamp to payload
      local iso
      iso=$(echo "$line" | awk -F'|' '{print $1}')
      local enriched
      enriched=$(echo "$payload" | jq -c \
        --arg tid "$tid" \
        --arg iso "$iso" \
        '. + {source_tid: $tid, source_iso: $iso}' 2>/dev/null)

      # Add to each initiative this ticket belongs to
      for init_id in $initiatives; do
        [ -n "$filter_initiative" ] && [ "$init_id" != "$filter_initiative" ] && continue
        local key="feedback_${init_id}"
        if [ -z "${FEEDBACK_SOURCES[$key]:-}" ]; then
          FEEDBACK_SOURCES[$key]="$enriched"
        else
          FEEDBACK_SOURCES[$key]="${FEEDBACK_SOURCES[$key]}"$'\n'"$enriched"
        fi
      done
    done <<<"$fb_lines"
  done
  wz_view_end

  if [ "$total_entries" -eq 0 ] && [ "$readiness_gap_total" -eq 0 ]; then
    echo "no feedback to aggregate"
    return 0
  fi

  echo "fleet_feedback: found ${total_entries} feedback entries across pipelines (${readiness_gap_total} readiness-gap occurrences)"

  # Write feedback per initiative — the union of both maps' initiative keys
  # (readiness-feedback-loop): an initiative present in only one still gets a
  # file written, with the other half's fields at their empty/zero default.
  declare -A ALL_INIT_IDS
  for key in "${!FEEDBACK_SOURCES[@]}"; do
    ALL_INIT_IDS["${key#feedback_}"]=1
  done
  for key in "${!READINESS_GAPS_BY_INIT[@]}"; do
    ALL_INIT_IDS["${key#rg_}"]=1
  done

  local written=0
  for init_id in "${!ALL_INIT_IDS[@]}"; do
    local key="feedback_${init_id}"
    local entries="${FEEDBACK_SOURCES[$key]:-}"

    # Build tickets array from entries. An initiative present only in
    # READINESS_GAPS_BY_INIT has no planner-feedback entries at all — the
    # common-case jq/arithmetic below assumes at least one, so this is
    # guarded explicitly rather than trusting `jq -s`/`add / length` to
    # degrade cleanly on empty input (readiness-feedback-loop).
    local tickets_json ticket_count avg_confidence
    if [ -n "$entries" ]; then
      tickets_json=$(echo "$entries" | jq -s '.' 2>/dev/null)
      ticket_count=$(echo "$tickets_json" | jq -r 'length' 2>/dev/null)
      avg_confidence=$(echo "$tickets_json" | jq -r '[.[].confidence_actual // 0] | add / length' 2>/dev/null)
      [ -z "$avg_confidence" ] && avg_confidence=0
    else
      tickets_json='[]'
      ticket_count=0
      avg_confidence=0
    fi

    # Count tickets with drift
    drift_count=0
    while IFS= read -r entry; do
      [ -z "$entry" ] && continue
      local predicted actual drift
      predicted=$(echo "$entry" | jq -r '.confidence_predicted // 0' 2>/dev/null)
      actual=$(echo "$entry" | jq -r '.confidence_actual // 0' 2>/dev/null)
      drift=$(_compute_drift "$predicted" "$actual")
      local label
      label=$(_drift_label "$drift")
      [ "$label" != "none" ] && drift_count=$((drift_count + 1))
    done <<<"$entries"

    # Collect services touched
    local services_json
    services_json=$(echo "$tickets_json" | jq -r '[.[].services_touched // []] | flatten | unique' 2>/dev/null)

    # ── Exploration accuracy aggregation ──────────────────────────────────────
    local exploration_insufficient_count=0 missed_symbols_total=0 false_traces_total=0
    while IFS= read -r entry; do
      [ -z "$entry" ] && continue
      local depth_actual
      depth_actual=$(echo "$entry" | jq -r '.exploration_depth_actual // ""' 2>/dev/null)
      [ "$depth_actual" = "insufficient" ] && exploration_insufficient_count=$((exploration_insufficient_count + 1))

      local missed
      missed=$(echo "$entry" | jq -r '.missed_symbols | length' 2>/dev/null || echo 0)
      [ -n "$missed" ] && [ "$missed" != "null" ] && missed_symbols_total=$((missed_symbols_total + missed))

      local false_t
      false_t=$(echo "$entry" | jq -r '.false_traces | length' 2>/dev/null || echo 0)
      [ -n "$false_t" ] && [ "$false_t" != "null" ] && false_traces_total=$((false_traces_total + false_t))
    done <<<"$entries"

    local exploration_insufficient_ratio=0
    [ "$ticket_count" -gt 0 ] 2>/dev/null && exploration_insufficient_ratio=$(echo "scale=2; $exploration_insufficient_count / $ticket_count" | bc 2>/dev/null || echo "0")
    # bc prints a value below 1 as ".50", which is not a JSON number.
    case "$exploration_insufficient_ratio" in .*) exploration_insufficient_ratio="0${exploration_insufficient_ratio}" ;; esac

    # readiness-feedback-loop: present on every written file, empty object
    # (not an absent key) when this initiative has no readiness-gap signal.
    local readiness_gaps_json="${READINESS_GAPS_BY_INIT[rg_${init_id}]:-}"
    [ -z "$readiness_gaps_json" ] && readiness_gaps_json='{"gate_stop_count":0,"gate_stop_codes":{},"verify_no_test_user_count":0,"affected_tickets":[]}'

    local output_dir="${repos_root}/.ticket-auto/initiatives/${init_id}/feedback"
    local output_file="${output_dir}/${rundate}.json"

    if [ "$dry_run" = "true" ]; then
      echo "[DRY-RUN] would write ${init_id} feedback (${ticket_count} tickets) → ${output_file}"
      continue
    fi

    wz_mkdir "$output_dir"

    local output_json
    output_json=$(jq -nc \
      --arg initiative_id "$init_id" \
      --arg rundate "$rundate" \
      --argjson tickets "$tickets_json" \
      --argjson total_tickets "$ticket_count" \
      --argjson avg_confidence_actual "$avg_confidence" \
      --argjson drift_count "$drift_count" \
      --argjson services_touched "$services_json" \
      --argjson exploration_insufficient_count "$exploration_insufficient_count" \
      --argjson exploration_insufficient_ratio "$exploration_insufficient_ratio" \
      --argjson missed_symbols_total "$missed_symbols_total" \
      --argjson false_traces_total "$false_traces_total" \
      --argjson readiness_gaps "$readiness_gaps_json" \
      '{
        initiative_id: $initiative_id,
        rundate: $rundate,
        tickets: $tickets,
        summary: {
          total_tickets: $total_tickets,
          avg_confidence_actual: $avg_confidence_actual,
          drift_count: $drift_count,
          services_touched: $services_touched,
          exploration_accuracy: {
            insufficient_count: $exploration_insufficient_count,
            insufficient_ratio: $exploration_insufficient_ratio,
            missed_symbols_total: $missed_symbols_total,
            false_traces_total: $false_traces_total
          },
          readiness_gaps: $readiness_gaps
        }
      }')

    if wz_on; then
      output_json=$(echo "$output_json" | jq .) || continue
      wz_put "$output_file" "$output_json" || continue
    else
      echo "$output_json" | jq . >"$output_file"
    fi
    echo "  wrote ${init_id} feedback → ${output_file} (${ticket_count} tickets, drift: ${drift_count})"
    written=$((written + 1))
  done

  echo "fleet_feedback: aggregated ${total_entries} entries into ${written} initiative report(s)"
  return 0
}

# ── _fleet_confidence_predicted ──────────────────────────────────────────────────
# Read the predicted confidence for a ticket from its Linear description's
# Planner Context block (`**Confidence:**` field, as planner_context_generate
# writes it). fleetd's GET /workers/<tid> shells out here rather than
# re-implementing the block format in Python. The block and field are read
# through ticket-auto-pipeline's planner-context-extract.sh (GitHub #513) —
# the same anchored, fence-aware extractor planned-feedback-write.sh uses when
# it emits META|planner-feedback entries, so the two cannot disagree.
#
# Args: tid
# Stdout: the numeric value, or the literal "null" when unavailable
#   (no get_issue, fetch failure, or no Confidence field).
# Exit: always 0 — a missing value is a normal state, not an error.
_fleet_confidence_predicted() {
  local tid="$1"
  local description=""
  if declare -f get_issue >/dev/null 2>&1; then
    description=$(tracker_read informational "" -- get_issue "$tid" | jq -r '.description // empty' 2>/dev/null || true)
  fi
  if [ -z "$description" ] || [ "$description" = "null" ]; then
    echo "null"
    return 0
  fi

  if ! declare -f planner_context_field >/dev/null 2>&1; then
    echo "null"
    return 0
  fi

  local val
  val=$(printf '%s\n' "$description" | planner_context_extract | planner_context_field "Confidence")
  # Only a plain non-negative JSON number (no leading zeros) is a confidence —
  # the HTTP API embeds this value as a JSON number.
  if ! [[ "$val" =~ ^(0|[1-9][0-9]*)(\.[0-9]+)?$ ]]; then
    echo "null"
    return 0
  fi
  echo "$val"
  return 0
}

# ── Sourceable/executable guard ──────────────────────────────────────────────────
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  fleet_aggregate_feedback "$@"
fi
