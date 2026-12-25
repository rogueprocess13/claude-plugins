#!/usr/bin/env bash
# run-identity.sh — single writer for META|run-id, META|version and
# META|ticket-meta pipeline log lines (Branch A of the Commercial Evidence
# MVP, next.md Step 1 / design.md).
#
# Both entry points that establish a ticket's operating environment — the
# fleetd-driven preamble (lib/ticket-preamble.sh) and the manual router
# (skills/ticket-auto/SKILL.md) — call into this file rather than each
# maintaining their own run-identity logic, so there is exactly one writer of
# these three log-line grammars, following the same one-writer-per-grammar
# rule as spawn-helper.sh's phase_bracket_open/phase_terminal_write.
#
# An open run exists iff the last META|run-id line in the log is later (by
# line position — the log is append-only) than the last META|outcome line.
# This is a log-based guard, not an env-based one, because ticket-preamble.sh
# is re-invoked once per phase under fleetd and env.sh is rewritten on every
# entry — an env var cannot distinguish "still the same run" from "new phase,
# new process".
#
# -u (nounset) intentionally omitted, matching ticket-preamble.sh: Claude Code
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
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_RI_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_RI_PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT:-$_RI_LIB_DIR/..}"

# heartbeat.sh provides _plog, _iso_now. Guarded so a test harness can
# pre-load mocks (same pattern as ticket-preamble.sh).
if ! declare -f _plog >/dev/null 2>&1; then
  [ -f "$_RI_LIB_DIR/heartbeat.sh" ] && source "$_RI_LIB_DIR/heartbeat.sh"
fi

# skill-version.sh provides skill_fingerprints_all — the per-skill prompt
# fingerprints written by hooks/skill-fingerprint.sh at session start. Same
# declare -f guard as heartbeat.sh above. Both of its functions are pure,
# fail-open reads, so a missing or malformed artifact costs one JSON field
# rather than the run's identity stamp.
if ! declare -f skill_fingerprints_all >/dev/null 2>&1; then
  [ -f "$_RI_LIB_DIR/skill-version.sh" ] && source "$_RI_LIB_DIR/skill-version.sh"
fi

# linear-api.sh provides tracker_read — used only for run_identity_ticket_meta's
# uniform failure logging below. The actual get_issue call still runs inside a
# fresh child bash (see that function) so a sandboxed test stubbing
# lib/linear-api.sh by path is still picked up exactly as every other caller.
if ! declare -f tracker_read >/dev/null 2>&1; then
  [ -f "$_RI_LIB_DIR/linear-api.sh" ] && source "$_RI_LIB_DIR/linear-api.sh"
fi

# ── Open-run guard ────────────────────────────────────────────────────────────

# run_identity_current LOG_FILE
# Prints the open run's run_id on stdout, or nothing if no run is open.
run_identity_current() {
  local log_file="$1" log_view
  wz_view "$log_file" || return 0
  log_view="$_WZ_PATH"
  [ -f "$log_file" ] || return 0

  local run_line
  run_line=$(grep -n '|META|run-id|info|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1) || true
  [ -n "$run_line" ] || return 0

  local outcome_line
  outcome_line=$(grep -n '|META|outcome|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1) || true

  # An outcome at or after the last run-id line closes that run.
  if [ -n "$outcome_line" ] && [ "$outcome_line" -ge "$run_line" ]; then
    return 0
  fi

  grep '|META|run-id|info|' "$log_view" 2>/dev/null | tail -1 |
    awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i==NF?"":"|")}' |
    jq -r '.run_id // empty' 2>/dev/null
}

# ── Version resolution ────────────────────────────────────────────────────────
# Each source degrades independently to empty (→ null in the emitted JSON)
# rather than failing the whole META|version line — matching the existing
# META|model precedent (model-identity-recording spec) of treating
# unknown/null as first-class, not an error.

_run_identity_ticket_auto_version() {
  local plugin_json="$_RI_PLUGIN_ROOT/.claude-plugin/plugin.json" root
  # The flat synced copy (~/.claude/skills/lib) has no plugin.json above it:
  # ask the one resolver beside this file which folder holds the plugin.
  if [ ! -f "$plugin_json" ] && [ -f "$_RI_LIB_DIR/plugin-root.sh" ]; then
    root=$(bash "$_RI_LIB_DIR/plugin-root.sh" root ticket-auto-pipeline 2>/dev/null) || root=""
    [ -z "$root" ] || plugin_json="$root/.claude-plugin/plugin.json"
  fi
  [ -f "$plugin_json" ] || return 0
  jq -r '.version // empty' "$plugin_json" 2>/dev/null || true
}

_run_identity_cc_version() {
  if [ -n "${CLAUDE_CODE_VERSION:-}" ]; then
    printf '%s' "$CLAUDE_CODE_VERSION"
    return 0
  fi
  # FLEET_HELPER_CLAUDE: an absolute path fleetd sets only when it starts this
  # script with the narrowed helper environment, whose PATH may lack claude.
  timeout 5 "${FLEET_HELPER_CLAUDE:-claude}" --version 2>/dev/null | head -1
  return 0
}

# ── Inherited run-id handoff (RI1/RI2, langfuse-evidence-layer) ────────────────
# fleetd mints (or reuses an open run's) run_id *before* the spawn — see
# fleetd/supervisor.py's `_open_run_id` — and hands it down as TICKET_RUN_ID,
# because every telemetry value derived from run identity has to exist at
# spawn time, before this file's own stamp would otherwise mint one. This is
# identity only: TICKET_RUN_ID carries no endpoint, no credential, and no
# notion that a telemetry backend exists, so the pipeline behaves identically
# with telemetry enabled or absent.

# _run_identity_valid_run_id TID VALUE
# A conforming id is TID-ISO8601-PID — the exact shape both this file's own
# minting and fleetd's `_open_run_id` produce. Anything else is refused rather
# than propagated (RI2): telemetry may degrade, run identity may not.
_run_identity_valid_run_id() {
  local tid="$1" value="$2"
  [ -n "$value" ] || return 1
  [[ "$value" =~ ^${tid}-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z-[0-9]+$ ]]
}

# ── run_identity_stamp ────────────────────────────────────────────────────────

# run_identity_stamp TID LOG_FILE [--new]
# Appends META|run-id and META|version, unless an open run already exists and
# --new was not passed (a no-op, not an error — the second and later preamble
# call within one open run is expected to skip).
run_identity_stamp() {
  local tid="$1" log_file="$2" force_new="false"
  [ "${3:-}" = "--new" ] && force_new="true"

  [ -n "$tid" ] && [ -n "$log_file" ] || {
    echo "run_identity_stamp: TID and LOG_FILE required" >&2
    return 1
  }

  if [ "$force_new" != "true" ]; then
    local _open
    _open="$(run_identity_current "$log_file")"
    [ -z "$_open" ] || return 0
  fi

  local trigger="manual"
  if [ -n "${FLEET_WORKER_PID:-}" ] || [ "${TICKET_RUN_TRIGGER:-}" = "fleetd" ]; then
    trigger="fleetd"
  fi

  local run_id
  if [ -n "${TICKET_RUN_ID:-}" ] && _run_identity_valid_run_id "$tid" "$TICKET_RUN_ID"; then
    run_id="$TICKET_RUN_ID"
  else
    run_id="${tid}-$(_iso_now)-$$"
  fi

  local run_id_json
  if [ -n "${FLEET_GENERATION:-}" ]; then
    run_id_json=$(jq -nc --arg run_id "$run_id" --argjson gen "${FLEET_GENERATION}" \
      --arg trigger "$trigger" --argjson pid "$$" \
      '{run_id: $run_id, gen: $gen, trigger: $trigger, pid: $pid}' 2>/dev/null) || return 0
  else
    run_id_json=$(jq -nc --arg run_id "$run_id" \
      --arg trigger "$trigger" --argjson pid "$$" \
      '{run_id: $run_id, gen: null, trigger: $trigger, pid: $pid}' 2>/dev/null) || return 0
  fi
  _plog "$log_file" "META" "run-id" "info" "$run_id_json"

  local _ticket_auto _cc
  _ticket_auto="$(_run_identity_ticket_auto_version)" || true
  _cc="$(_run_identity_cc_version)" || true

  # The prompt fingerprints ride on this existing line rather than a line of
  # their own: the fingerprint set is session-scoped, so a per-phase repeat
  # would carry no information a per-run stamp does not. run-summary.sh already
  # copies this whole object into the runs.jsonl `run` record, so the field
  # reaches runs.jsonl with no change there.
  #
  # Both values are validated before they reach --argjson: invalid JSON there
  # would fail the whole jq and cost the line itself, which is exactly the
  # degradation this field is not allowed to cause.
  local _skills="{}" _skills_unresolved=0
  if declare -f skill_fingerprints_all >/dev/null 2>&1; then
    _skills="$(skill_fingerprints_all 2>/dev/null)" || _skills="{}"
  fi
  [ -n "$_skills" ] && echo "$_skills" | jq -e 'type == "object"' >/dev/null 2>&1 || _skills="{}"

  _skills_unresolved=$(echo "$_skills" |
    jq '[to_entries[] | select(.value.sha256? == "unresolved")] | length' 2>/dev/null) || _skills_unresolved=0
  case "$_skills_unresolved" in
  '' | *[!0-9]*) _skills_unresolved=0 ;;
  esac

  local version_json
  version_json=$(jq -nc \
    --arg ticket_auto "${_ticket_auto:-}" \
    --arg fleet "${FLEET_VERSION:-}" \
    --arg cc "${_cc:-}" \
    --arg model_default "${ANTHROPIC_MODEL:-}" \
    --argjson skills "$_skills" \
    --argjson skills_unresolved "$_skills_unresolved" \
    '{
      ticket_auto: (if $ticket_auto == "" then null else $ticket_auto end),
      fleet: (if $fleet == "" then null else $fleet end),
      cc: (if $cc == "" then null else $cc end),
      model_default: (if $model_default == "" then null else $model_default end),
      skills: $skills,
      skills_unresolved: $skills_unresolved
    }' 2>/dev/null) || return 0
  _plog "$log_file" "META" "version" "info" "$version_json"

  return 0
}

# ── run_identity_ticket_meta ──────────────────────────────────────────────────

# run_identity_ticket_meta TID LOG_FILE
# Fetches ticket-level metadata via get_issue and writes it once per ticket
# (guarded by a grep for its own prior output — ticket-level fields don't
# change run to run). Requires LINEAR_API_KEY; no-ops silently when unset.
# Fails soft throughout — a Linear error here must never abort the caller.
run_identity_ticket_meta() {
  local tid="$1" log_file="$2"
  [ -n "$tid" ] && [ -n "$log_file" ] || return 0
  [ -n "${LINEAR_API_KEY:-}" ] || return 0
  local log_view
  wz_view "$log_file" || return 0
  log_view="$_WZ_PATH"
  grep -q '|META|ticket-meta|' "$log_view" 2>/dev/null && return 0

  # get_issue is a shell function, not a binary `timeout` can exec directly,
  # so the timeout wraps a child bash that sources linear-api.sh fresh —
  # by path, the same resolution ticket-preamble.sh's preflight uses, so a
  # sandboxed test replacing lib/linear-api.sh with a stub is picked up here
  # exactly as it is by every other caller of it.
  local _linear_lib="$_RI_LIB_DIR/linear-api.sh"
  [ -f "$_linear_lib" ] || return 0

  local issue
  issue=$(tracker_read informational "" -- timeout 20 bash -c 'source "$1"; get_issue "$2"' bash "$_linear_lib" "$tid") || return 0
  [ -n "$issue" ] || return 0
  echo "$issue" | jq -e . >/dev/null 2>&1 || return 0

  # tracker-planner-and-fallback-cutover (3.6): manifest's type/presence
  # fields are the only source now — no live label derivation. This write
  # is purely informational telemetry (META|ticket-meta); the live fetch
  # still runs for createdAt/startedAt/estimate/priority/labels below, and
  # `labels` stays in the emitted JSON regardless (display only).
  if ! declare -f ticket_manifest_exists >/dev/null 2>&1; then
    [ -f "$_RI_LIB_DIR/manifest-read.sh" ] && source "$_RI_LIB_DIR/manifest-read.sh"
  fi

  local _type="" _labels _has_manifest=false
  _labels=$(echo "$issue" | jq -r '.labels.nodes[]?.name // empty' 2>/dev/null) || true

  if declare -f ticket_manifest_exists >/dev/null 2>&1 && ticket_manifest_exists "$tid" 2>/dev/null; then
    _has_manifest=true
    _type=$(get_ticket_manifest_field "$tid" type 2>/dev/null)
  fi

  local planned="false"
  [ "$_has_manifest" = "true" ] && planned="true"

  local meta_json
  meta_json=$(echo "$issue" | jq -c \
    --arg type "$_type" --argjson planned "$planned" \
    '{
      createdAt: (.createdAt // null),
      startedAt: (.startedAt // null),
      estimate: (.estimate // null),
      priority: (.priority // null),
      type: (if $type == "" then null else $type end),
      planned: $planned,
      labels: [.labels.nodes[]?.name // empty]
    }' 2>/dev/null) || return 0

  _plog "$log_file" "META" "ticket-meta" "info" "$meta_json"
  return 0
}

# ── CLI entrypoint ────────────────────────────────────────────────────────────

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
  stamp)
    shift
    run_identity_stamp "$@"
    ;;
  *)
    echo "Usage: run-identity.sh stamp TID LOG_FILE [--new]" >&2
    exit 1
    ;;
  esac
fi
