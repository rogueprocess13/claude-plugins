#!/usr/bin/env bash
# run-summary.sh — builds the `run` event object appended to runs.jsonl
# (Branch B of the Commercial Evidence MVP, next.md Step 1 / design.md).
#
# Per-run counters are computed from the run's own window (last META|run-id
# line to EOF), using detect-resume.sh's exact grep patterns copied verbatim
# rather than sourcing that script — detect-resume.sh has zombie-synthesis
# side effects that must never fire from a post-outcome summarizer.
#
# -u (nounset) intentionally omitted, matching run-identity.sh: Claude Code
# shell snapshots inject ZSH_VERSION references that trip it.
set -eo pipefail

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
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
    wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }
    wz_open() { _WZ_PATH="$2" && _wz_absent "$2" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_close() { _WZ_PATH=""; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_RS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! declare -f _plog >/dev/null 2>&1; then
  [ -f "$_RS_LIB_DIR/heartbeat.sh" ] && source "$_RS_LIB_DIR/heartbeat.sh"
fi
if ! declare -f run_identity_current >/dev/null 2>&1; then
  [ -f "$_RS_LIB_DIR/run-identity.sh" ] && source "$_RS_LIB_DIR/run-identity.sh"
fi
if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
  [ -f "$_RS_LIB_DIR/manifest-read.sh" ] && source "$_RS_LIB_DIR/manifest-read.sh"
fi
if ! declare -f autonomy_effective >/dev/null 2>&1; then
  [ -f "$_RS_LIB_DIR/autonomy.sh" ] && source "$_RS_LIB_DIR/autonomy.sh"
fi

# ── run_summary_window ───────────────────────────────────────────────────────
# Prints the lines from the last META|run-id line (inclusive) to EOF. Falls
# back to the whole log when no run-id line exists (pre-Branch-A log).
# Nothing and rc 1 when control is refused the log (two-user deployment).
run_summary_window() {
  local log_file="$1" log_view
  wz_view "$log_file" || return 1
  log_view="$_WZ_PATH"
  [ -f "$log_file" ] || return 0

  local start_line
  start_line=$(grep -n '|META|run-id|info|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1) || true

  if [ -z "$start_line" ]; then
    cat "$log_view" 2>/dev/null
  else
    tail -n "+${start_line}" "$log_view" 2>/dev/null
  fi
}

# ── Field-5+ join helper (JSON payloads contain `|`, never cut -f5) ─────────
_rs_field5() {
  awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}'
}

# ── run_summary_json ──────────────────────────────────────────────────────────
# Usage: run_summary_json TID LOG_FILE EXIT_CODE
# Prints a single-line JSON `run` event object on stdout. Never fails —
# every extraction degrades to null/0 on missing data. The one exception: a
# log control is refused (two-user deployment) has no record, rc 1.
run_summary_json() {
  local tid="$1" log_file="$2" exit_code="${3:-0}"
  [ -n "$tid" ] && [ -n "$log_file" ] || {
    echo "run_summary_json: TID and LOG_FILE required" >&2
    return 0
  }
  local log_view
  wz_view "$log_file" || return 1
  log_view="$_WZ_PATH"

  local window
  window=$(run_summary_window "$log_file" 2>/dev/null) || window=""

  # ── Per-run counters (detect-resume.sh's exact patterns, not sourced) ──────
  local verify_attempts review_iterations fix_rounds reconcile_cycles
  verify_attempts=$(grep -cE '^[^|]*\|VERIFY\|verify\|fail\|' <<<"$window" 2>/dev/null || true)
  review_iterations=$(grep -c '|PR-REVIEW|pr-review|done|WARN' <<<"$window" 2>/dev/null || true)
  fix_rounds=$(grep -c '|PR-REVIEW|pr-reconcile|done|cycle#' <<<"$window" 2>/dev/null || true)
  # Distinct cycle numbers — the router echoes cycle#N in a second done line.
  reconcile_cycles=$(grep -o '^[^|]*|GATE|reconcile|done|cycle#[0-9]*' <<<"$window" 2>/dev/null |
    sed 's/.*cycle#//' | sort -u | wc -l | tr -d ' ' || true)
  verify_attempts=${verify_attempts:-0}
  review_iterations=${review_iterations:-0}
  fix_rounds=${fix_rounds:-0}
  reconcile_cycles=${reconcile_cycles:-0}

  # review_notes / review_rule — the last META|pr-review-severity line of the
  # run (review-finding-rule; written by `pr-review-comment.sh verdict
  # --log-file`). Evidence only. No line, or JSON that does not parse: 0 and
  # null.
  local review_notes review_rule _review_sev_json
  _review_sev_json=$(grep -E '^[^|]*\|META\|pr-review-severity\|info\|' <<<"$window" 2>/dev/null |
    tail -1 | cut -d'|' -f5- || true)
  review_notes=$(jq -r '.notes // 0' <<<"$_review_sev_json" 2>/dev/null || true)
  review_rule=$(jq -r '.rule // "null"' <<<"$_review_sev_json" 2>/dev/null || true)
  [[ "$review_notes" =~ ^[0-9]{1,9}$ ]] || review_notes=0
  [[ "$review_rule" =~ ^[0-9]{1,9}$ ]] || review_rule=null

  # readiness_stops — same two-part match as exit-path.sh's `readiness`
  # class (readiness-as-evidence, dor-readiness-gate-foundation §9): a
  # gate-stop code naming a DoR failure, or a plan-missing entry-gate hold
  # line. The plan-missing case is matched from the log line itself, never
  # from `$outcome` — see exit-path.sh's comment for why.
  local readiness_stops_code readiness_stops_gate readiness_stops
  readiness_stops_code=$(grep -cE '\|META\|gate-stop\|fail\|(TICKET_NOT_READY|PLANNED_BODY_INCOMPLETE|CRITIQUE_BLOCKED)' <<<"$window" 2>/dev/null || true)
  readiness_stops_gate=$(grep -c '|GATE|gate|fail|held: plan missing' <<<"$window" 2>/dev/null || true)
  readiness_stops_code=${readiness_stops_code:-0}
  readiness_stops_gate=${readiness_stops_gate:-0}
  readiness_stops=$((readiness_stops_code + readiness_stops_gate))

  # ── gate_stops[] ────────────────────────────────────────────────────────────
  local gate_stops_json
  gate_stops_json=$(grep '|META|gate-stop|fail|' <<<"$window" 2>/dev/null | _rs_field5 |
    jq -Rrs 'split("\n") | map(select(length > 0))' 2>/dev/null) || gate_stops_json="[]"
  [ -n "$gate_stops_json" ] || gate_stops_json="[]"

  # ── models[] ─────────────────────────────────────────────────────────────────
  local models_json
  models_json=$(grep '|META|model|info|' <<<"$window" 2>/dev/null | _rs_field5 |
    jq -sc 'map(.model // empty) | map(select(length > 0)) | unique' 2>/dev/null) || models_json="[]"
  [ -n "$models_json" ] || models_json="[]"

  # ── run-id line: run_id, gen, trigger, started_at ───────────────────────────
  local run_id_line run_id_json started_at gen trigger
  run_id_line=$(grep '|META|run-id|info|' <<<"$window" 2>/dev/null | tail -1) || true
  started_at=$(cut -d'|' -f1 <<<"$run_id_line" 2>/dev/null) || true
  run_id_json=$(_rs_field5 <<<"$run_id_line" 2>/dev/null) || true
  gen=$(jq -r '.gen // empty' <<<"$run_id_json" 2>/dev/null) || true
  trigger=$(jq -r '.trigger // empty' <<<"$run_id_json" 2>/dev/null) || true

  # ── version line (this run's own META|version) ──────────────────────────────
  local versions_json
  versions_json=$(grep '|META|version|info|' <<<"$window" 2>/dev/null | tail -1 | _rs_field5) || true
  [ -n "$versions_json" ] || versions_json="null"
  echo "$versions_json" | jq -es '.[]' >/dev/null 2>&1 || versions_json="null"

  # ── outcome (within the window, i.e. this run's own outcome) ────────────────
  local outcome_line outcome ended_at
  outcome_line=$(grep '|META|outcome|info|' <<<"$window" 2>/dev/null | tail -1) || true
  outcome=$(_rs_field5 <<<"$outcome_line" 2>/dev/null) || true
  ended_at=$(cut -d'|' -f1 <<<"$outcome_line" 2>/dev/null) || true

  # ── gate_held_at / resumed_after_hold_ms — bridge from the PREVIOUS run ─────
  # The previous run's outcome (if "held: ...") sits immediately before this
  # run's own META|run-id line in the whole log, not in the window.
  local gate_held_at="null" resumed_after_hold_ms="null"
  if [ -n "$run_id_line" ]; then
    local prev_outcome_line
    prev_outcome_line=$(grep -B 1000000 -F "$run_id_line" "$log_view" 2>/dev/null |
      grep '|META|outcome|info|' | tail -1) || true
    if [ -n "$prev_outcome_line" ] && grep -qF "held:" <<<"$(_rs_field5 <<<"$prev_outcome_line")"; then
      local t1 t2 e1 e2
      t1=$(cut -d'|' -f1 <<<"$prev_outcome_line")
      t2="$started_at"
      gate_held_at=$(jq -Rn --arg t "$t1" '$t')
      e1=$(date -d "$t1" +%s 2>/dev/null || echo "")
      e2=$(date -d "$t2" +%s 2>/dev/null || echo "")
      if [ -n "$e1" ] && [ -n "$e2" ]; then
        resumed_after_hold_ms=$(((e2 - e1) * 1000))
      fi
    fi
  fi

  # ── pr — prefer META|pr-created over PR-REVIEW|checkout-pr ─────────────────
  local pr_json
  # A real record beats a backfilled one (lib/pr-evidence.sh, GitHub #525).
  pr_json=$(grep '|META|pr-created|info|' <<<"$window" 2>/dev/null | grep -v '"backfill":true' | tail -1 | _rs_field5) || true
  [ -n "$pr_json" ] || pr_json=$(grep '|META|pr-created|info|' <<<"$window" 2>/dev/null | tail -1 | _rs_field5) || true
  if [ -z "$pr_json" ] || ! echo "$pr_json" | jq -es '.[]' >/dev/null 2>&1; then
    local checkout_pr_num
    checkout_pr_num=$(grep '|PR-REVIEW|checkout-pr|done|' <<<"$window" 2>/dev/null | tail -1 | _rs_field5) || true
    if [ -n "$checkout_pr_num" ]; then
      pr_json=$(jq -nc --arg n "$checkout_pr_num" '{pr: ($n | tonumber? // null), url: null, repo: null}' 2>/dev/null) || pr_json="null"
      # A resumed run that re-entered PR-REVIEW without re-running VERIFY
      # only has checkout-pr in its window. Borrow url/repo from an earlier
      # pr-created line for the same PR, so merge-poll.sh can poll it rather
      # than recording `unknown-repo` once and never looking again — a
      # blocked-by dependent waits on that merge truth (GitHub #412).
      local _rs_earlier
      _rs_earlier=$(grep '|META|pr-created|info|' "$log_view" 2>/dev/null | _rs_field5 |
        jq -cR --arg n "$checkout_pr_num" 'fromjson? | objects | select(((.pr // "") | tostring) == $n and .repo != null)' 2>/dev/null |
        tail -1) || _rs_earlier=""
      [ -n "$_rs_earlier" ] && pr_json="$_rs_earlier"
    else
      pr_json="null"
      # The run's window names no PR, but an earlier, never-completed run of
      # this ticket opened one (e.g. it crashed after PR-REVIEW and this run
      # resumed at MAINTENANCE). That PR is still this run's PR: without it
      # the run event carries pr:null, merge-poll never polls it, and a
      # dependent waiting on its merge stays blocked forever (GitHub #412).
      # A PR that already belongs to an earlier COMPLETED run is not
      # re-attributed.
      if declare -f ticket_pipeline_pr_ref >/dev/null 2>&1; then
        local _rs_ref _rs_ref_ln _rs_start _rs_done_between
        # Fails only when the log was refused: no record without its PR.
        _rs_ref=$(ticket_pipeline_pr_ref "$log_file" 2>/dev/null) || return 1
        if [ -n "$_rs_ref" ]; then
          _rs_ref_ln=$(printf '%s\n' "$_rs_ref" | cut -f1)
          _rs_start=$(grep -n '|META|run-id|info|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1) || _rs_start=""
          _rs_done_between=$(awk -v a="$_rs_ref_ln" -v b="${_rs_start:-0}" \
            'NR > a && NR < b && /\|META\|outcome\|info\|completed:/ {c++} END {print c+0}' "$log_view" 2>/dev/null) || _rs_done_between=1
          if [ -n "$_rs_start" ] && [ "$_rs_done_between" = "0" ]; then
            local _rs_num _rs_repo
            _rs_num=$(printf '%s\n' "$_rs_ref" | cut -f2)
            _rs_repo=$(printf '%s\n' "$_rs_ref" | cut -f3)
            pr_json=$(grep '|META|pr-created|info|' "$log_view" 2>/dev/null | _rs_field5 |
              jq -cR --arg n "$_rs_num" 'fromjson? | objects | select(((.pr // "") | tostring) == $n)' 2>/dev/null | tail -1) || pr_json=""
            if [ -z "$pr_json" ]; then
              pr_json=$(jq -nc --arg n "$_rs_num" --arg repo "$_rs_repo" \
                '{pr: ($n | tonumber? // null), url: null, repo: (if $repo == "" then null else $repo end)}' 2>/dev/null) || pr_json="null"
            fi
          fi
        fi
      fi
    fi
  fi
  [ -n "$pr_json" ] || pr_json="null"

  # ── merge_decision ───────────────────────────────────────────────────────────
  local merge_decision
  merge_decision=$(grep '|PR-REVIEW|merge-decision|' <<<"$window" 2>/dev/null | tail -1 | _rs_field5) || true

  # ── tokens {in,out,cache,cache_read,cache_write} + phase_elapsed_ms ─────────
  local tok_in=0 tok_out=0 tok_cache=0 cache_read=0 cache_write=0
  local phase_elapsed_json="{}"
  if [ -n "$window" ]; then
    local _tok_line _phase _rest _nums _in _out _cache _elapsed
    while IFS= read -r _tok_line; do
      [ -z "$_tok_line" ] && continue
      _rest=$(_rs_field5 <<<"$_tok_line")
      _phase="${_rest%%:*}"
      _nums="${_rest#*:}"
      _elapsed="${_nums##*elapsed_ms=}"
      case "$_nums" in *elapsed_ms=*) _nums="${_nums%%|elapsed_ms=*}" ;; *) _elapsed="" ;; esac
      _in=$(cut -d/ -f1 <<<"$_nums")
      _out=$(cut -d/ -f2 <<<"$_nums")
      _cache=$(cut -d/ -f3 <<<"$_nums")
      [[ "$_in" =~ ^[0-9]+$ ]] && tok_in=$((tok_in + _in))
      [[ "$_out" =~ ^[0-9]+$ ]] && tok_out=$((tok_out + _out))
      [[ "$_cache" =~ ^[0-9]+$ ]] && tok_cache=$((tok_cache + _cache))
      if [[ "$_elapsed" =~ ^[0-9]+$ ]] && [ -n "$_phase" ]; then
        phase_elapsed_json=$(jq -c --arg p "$_phase" --argjson ms "$_elapsed" '.[$p] = ((.[$p] // 0) + $ms)' <<<"$phase_elapsed_json" 2>/dev/null) || phase_elapsed_json="{}"
      fi
    done < <(grep '|META|tokens|info|' <<<"$window" 2>/dev/null || true)

    while IFS= read -r _tok_line; do
      [ -z "$_tok_line" ] && continue
      _rest=$(_rs_field5 <<<"$_tok_line")
      _nums="${_rest#*:}"
      _in=$(cut -d/ -f1 <<<"$_nums")
      _out=$(cut -d/ -f2 <<<"$_nums")
      [[ "$_in" =~ ^[0-9]+$ ]] && cache_read=$((cache_read + _in))
      [[ "$_out" =~ ^[0-9]+$ ]] && cache_write=$((cache_write + _out))
    done < <(grep '|META|cache-tokens|info|' <<<"$window" 2>/dev/null || true)
  fi
  [ -n "$phase_elapsed_json" ] || phase_elapsed_json="{}"

  # ── Whole-log, ticket-scoped fields (not run-scoped) ────────────────────────
  local ticket_meta_json ticket_created_at ticket_type ticket_planned ticket_estimate
  ticket_meta_json=$(grep '|META|ticket-meta|info|' "$log_view" 2>/dev/null | tail -1 | _rs_field5) || true
  ticket_created_at=$(jq -r '.createdAt // empty' <<<"$ticket_meta_json" 2>/dev/null) || true
  ticket_type=$(jq -r '.type // empty' <<<"$ticket_meta_json" 2>/dev/null) || true
  ticket_planned=$(jq -r '.planned // empty' <<<"$ticket_meta_json" 2>/dev/null) || true
  ticket_estimate=$(jq -r '.estimate // empty' <<<"$ticket_meta_json" 2>/dev/null) || true

  local complexity autonomy
  complexity=$(grep '|META|complexity|info|' "$log_view" 2>/dev/null | tail -1 | _rs_field5) || true
  # The effective mode (lib/autonomy.sh): the strictest META|autonomy line,
  # the one the gates used. A log with no such line reports null, as before:
  # an evidence record does not invent a mode.
  autonomy=""
  if declare -f autonomy_effective >/dev/null 2>&1 && autonomy_recorded "$log_file"; then
    autonomy=$(autonomy_effective "$log_file") || autonomy=""
  fi

  # ── dor_quality_score (dor-quality-score, task 7.3) — read from the
  # ticket manifest's ready.score, when a manifest and manifest-read.sh are
  # both addressable. Never derived from the log; a ticket with no cached
  # score reports null, not 0. Fail-soft: any missing dependency (no
  # REPOS_ROOT, no manifest-read.sh, no manifest, no ready object) leaves it
  # null.
  local dor_quality_score="null"
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    local _dqs_raw
    _dqs_raw=$(get_ticket_manifest_field "$tid" ready 2>/dev/null | jq -r '.score // empty' 2>/dev/null) || _dqs_raw=""
    if [[ "$_dqs_raw" =~ ^-?[0-9]+$ ]]; then
      dor_quality_score="$_dqs_raw"
    fi
  fi

  # ── human_hold_requested / human_hold_parse_status (human-hold-protocol
  # task 8.1) ────────────────────────────────────────────────────────────
  # Whether THIS run's own window carries a META|human-hold record at all,
  # and the parse_status of the latest one. The whole point is to measure
  # whether the preamble instruction is ever followed — task 8.2 reads this
  # field across real runs, not this script's own logic — so the field must
  # reflect exactly what's in the log, never a synthesized default.
  local human_hold_line human_hold_requested human_hold_parse_status
  human_hold_line=$(grep '|META|human-hold|waiting|' <<<"$window" 2>/dev/null | tail -1) || true
  if [ -n "$human_hold_line" ]; then
    human_hold_requested="true"
    human_hold_parse_status=$(_rs_field5 <<<"$human_hold_line" | jq -r '.parse_status // empty' 2>/dev/null) || true
  else
    human_hold_requested="false"
    human_hold_parse_status=""
  fi

  jq -nc \
    --arg tid "$tid" \
    --arg run_id "$(jq -r '.run_id // empty' <<<"$run_id_json" 2>/dev/null)" \
    --argjson gen "${gen:-null}" \
    --arg trigger "${trigger:-}" \
    --argjson versions "$versions_json" \
    --argjson models "$models_json" \
    --arg complexity "${complexity:-}" \
    --arg type "${ticket_type:-}" \
    --arg planned "${ticket_planned:-}" \
    --arg estimate "${ticket_estimate:-}" \
    --arg autonomy "${autonomy:-}" \
    --arg ticket_created_at "${ticket_created_at:-}" \
    --arg started_at "${started_at:-}" \
    --arg ended_at "${ended_at:-}" \
    --arg outcome "${outcome:-}" \
    --argjson exit_code "${exit_code:-0}" \
    --argjson gate_held_at "${gate_held_at:-null}" \
    --argjson resumed_after_hold_ms "${resumed_after_hold_ms:-null}" \
    --argjson verify_attempts "$verify_attempts" \
    --argjson review_iterations "$review_iterations" \
    --argjson review_notes "$review_notes" \
    --argjson review_rule "$review_rule" \
    --argjson fix_rounds "$fix_rounds" \
    --argjson reconcile_cycles "$reconcile_cycles" \
    --argjson readiness_stops "$readiness_stops" \
    --argjson gate_stops "$gate_stops_json" \
    --argjson pr "$pr_json" \
    --arg merge_decision "${merge_decision:-}" \
    --argjson tok_in "$tok_in" --argjson tok_out "$tok_out" --argjson tok_cache "$tok_cache" \
    --argjson cache_read "$cache_read" --argjson cache_write "$cache_write" \
    --argjson phase_elapsed_ms "$phase_elapsed_json" \
    --argjson human_hold_requested "$human_hold_requested" \
    --arg human_hold_parse_status "${human_hold_parse_status:-}" \
    --argjson dor_quality_score "$dor_quality_score" \
    '{
      kind: "run",
      tid: $tid,
      run_id: (if $run_id == "" then null else $run_id end),
      gen: $gen,
      trigger: (if $trigger == "" then null else $trigger end),
      versions: $versions,
      models: $models,
      complexity: (if $complexity == "" then null else $complexity end),
      type: (if $type == "" then null else $type end),
      planned: (if $planned == "" then null elif $planned == "true" then true elif $planned == "false" then false else null end),
      estimate: (if $estimate == "" then null else ($estimate | tonumber? // null) end),
      autonomy: (if $autonomy == "" then null else $autonomy end),
      ticket_created_at: (if $ticket_created_at == "" then null else $ticket_created_at end),
      started_at: (if $started_at == "" then null else $started_at end),
      ended_at: (if $ended_at == "" then null else $ended_at end),
      outcome: (if $outcome == "" then null else $outcome end),
      exit_code: $exit_code,
      gate_held_at: $gate_held_at,
      resumed_after_hold_ms: $resumed_after_hold_ms,
      verify_attempts: $verify_attempts,
      review_iterations: $review_iterations,
      review_notes: $review_notes,
      review_rule: $review_rule,
      fix_rounds: $fix_rounds,
      reconcile_cycles: $reconcile_cycles,
      readiness_stops: $readiness_stops,
      gate_stops: $gate_stops,
      pr: $pr,
      merge_decision: (if $merge_decision == "" then null else $merge_decision end),
      tokens: {in: $tok_in, out: $tok_out, cache: $tok_cache, cache_read: $cache_read, cache_write: $cache_write},
      phase_elapsed_ms: $phase_elapsed_ms,
      human_hold_requested: $human_hold_requested,
      human_hold_parse_status: (if $human_hold_parse_status == "" then null else $human_hold_parse_status end),
      dor_quality_score: $dor_quality_score,
      observed_at: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))
    }' 2>/dev/null
}

# ── runs_append ────────────────────────────────────────────────────────────────
# Usage: runs_append RUNS_FILE JSON
# flock-guarded, fail-soft append of one JSON line. Never blocks or fails the
# caller — a lock timeout or write error is swallowed after a stderr warning.
runs_append() {
  local runs_file="$1" json="$2"
  [ -n "$runs_file" ] && [ -n "$json" ] || return 0

  wz_mkdir "$(dirname "$runs_file")" 2>/dev/null || true

  local lockfile="${runs_file}.lock"
  # The group scopes 2>/dev/null to the open. A bare `exec 8>lock 2>/dev/null`
  # would send the caller's own stderr to /dev/null for the rest of its life.
  # wz_open fails only on a refusal in a two-user deployment.
  wz_open lock "$lockfile" 2>/dev/null || {
    echo "runs_append: lock refused for $runs_file" >&2
    return 0
  }
  if ! { exec 8>"$_WZ_PATH"; } 2>/dev/null; then
    wz_close
    return 0
  fi
  wz_close
  if ! flock -w 5 8 2>/dev/null; then
    echo "runs_append: lock timeout (5s) for $runs_file" >&2
    exec 8>&-
    return 0
  fi

  wz_append "$runs_file" "$json" 2>/dev/null || echo "runs_append: write failed for $runs_file" >&2

  exec 8>&-
  return 0
}

# ── CLI entrypoint ────────────────────────────────────────────────────────────

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
  window)
    shift
    run_summary_window "$@"
    ;;
  json)
    shift
    run_summary_json "$@"
    ;;
  *)
    echo "Usage: run-summary.sh window LOG_FILE | json TID LOG_FILE EXIT_CODE" >&2
    exit 1
    ;;
  esac
fi
