#!/usr/bin/env bash
# Fleet intervention library — executes kill/restart actions based on
# detection severity. All destructive actions are gated behind FLEET_DRY_RUN
# (when set, interventions are logged but not executed).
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
    wz_stop() { _wz_absent "$1" && touch "$1"; }
    wz_open() { _WZ_PATH="$2" && _wz_absent "$2" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_close() { _WZ_PATH=""; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# Source config for threshold defaults
_INTERVENE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$_INTERVENE_DIR/fleet-config.sh" ]; then
  source "$_INTERVENE_DIR/fleet-config.sh"
fi
# Source registry/fence helpers if available
if [ -f "$_INTERVENE_DIR/fleet-registry.sh" ]; then
  source "$_INTERVENE_DIR/fleet-registry.sh"
fi
# Version-aware plugin-cache lookup (issue #468)
if [ -f "$_INTERVENE_DIR/fleet-plugin-cache.sh" ]; then
  source "$_INTERVENE_DIR/fleet-plugin-cache.sh"
fi

# Source heartbeat library from canonical path (synced by ticket-auto-pipeline SessionStart hook)
if ! declare -f _plog >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _hp=$(fleet_script_root_lib heartbeat.sh); then source "$_hp/heartbeat.sh"; fi
  else
    for _hp in "$_INTERVENE_DIR/heartbeat.sh" "$HOME/.claude/skills/lib/heartbeat.sh"; do
      [ -f "$_hp" ] && source "$_hp" && break
    done
  fi
fi

# Source events.sh from canonical path (same bridge as heartbeat.sh above) —
# backs the ticket-killed dual-write emission below
# (tracker-event-vocabulary-and-emitter).
if ! declare -f emit_event >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _ep=$(fleet_script_root_lib events.sh); then source "$_ep/events.sh"; fi
  else
    for _ep in "$_INTERVENE_DIR/events.sh" "$HOME/.claude/skills/lib/events.sh"; do
      [ -f "$_ep" ] && source "$_ep" && break
    done
  fi
fi

# flow-lock.sh: the one resolver for flow.sh's per-ticket lock (review
# ARCH-3) — monorepo sibling first, then the SessionStart-synced copy.
if ! declare -f flow_lock_path >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _fl=$(fleet_script_root_lib flow-lock.sh); then source "$_fl/flow-lock.sh"; fi
  else
    for _fl in "$_INTERVENE_DIR/../../ticket-auto-pipeline/lib/flow-lock.sh" "$HOME/.claude/skills/lib/flow-lock.sh"; do
      [ -f "$_fl" ] && source "$_fl" && break
    done
  fi
fi

# human-terminal.sh: the repo's one "agent or fleetd worker?" rule
# (human_terminal_agent_context), asked before a caller counts as a person
# (fleet_can_restart, fleet-dispatch.sh's entry point). Not found: nobody
# counts as a person.
if ! declare -f human_terminal_agent_context >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _ht=$(fleet_script_root_lib human-terminal.sh); then source "$_ht/human-terminal.sh"; fi
  else
    for _ht in "$_INTERVENE_DIR/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
      if [ -f "$_ht/human-terminal.sh" ]; then
        # shellcheck source=../../ticket-auto-pipeline/lib/human-terminal.sh
        source "$_ht/human-terminal.sh"
        break
      fi
    done
  fi
fi

# fleet_not_agent — 0 when human_terminal_agent_context is known and says
# this is neither an agent session nor a fleetd worker; 1 otherwise.
fleet_not_agent() {
  declare -f human_terminal_agent_context >/dev/null 2>&1 || return 1
  ! human_terminal_agent_context
}

# fleet-intervene.sh is the fence WRITER for a kill, not a fenced
# participant — it does not have its own FLEET_GENERATION to be fenced
# against, so ticket-killed is emitted with FLEET_GENERATION overridden to
# this call's own registry_gen (bash's temporary-environment assignment,
# scoped to this one call — see design.md "Generation is read from
# FLEET_GENERATION").
_fleet_emit_ticket_killed() {
  local tid="$1" reason="$2" gen="${3:-0}"
  declare -f emit_event >/dev/null 2>&1 || return 0
  FLEET_GENERATION="$gen" emit_event "$tid" ticket-killed \
    "$(jq -nc --arg r "$reason" '{reason: $r}')" 2>/dev/null || true
}

# Reuse fleet-detect.sh's _HARMLESS_TRAILING_META_STEPS allowlist (GitHub
# #364) rather than deriving a fourth copy — worker-exit/fleet-restart/
# fleet-intervention/schema/migration/tokens/cache-tokens never count as a
# real phase terminal anywhere else in this codebase (detect-resume.sh's
# _DONE_TRAILING_META_ALLOWLIST and supervisor.py's own
# _HARMLESS_TRAILING_META_STEPS are the other two — see fleet-detect.sh's
# docstring for the full rationale). Guarded the same way every other
# source in this file is: skip if already defined (fleet-reconcile.sh
# sources both this file and fleet-detect.sh, in either order), and fall
# back to a literal copy of the same regex if fleet-detect.sh isn't on
# disk — fail-soft, matching this file's own posture everywhere else.
if [ -z "${_HARMLESS_TRAILING_META_STEPS:-}" ] && [ -f "$_INTERVENE_DIR/fleet-detect.sh" ]; then
  source "$_INTERVENE_DIR/fleet-detect.sh"
fi
: "${_HARMLESS_TRAILING_META_STEPS:='^(worker-exit|fleet-restart|fleet-intervention|manual-merge|pr-merged|schema|migration|tokens|cache-tokens)$'}"

# ── Helpers ──────────────────────────────────────────────────────────────────────

# Write a timestamped entry to the pipeline log. Creates directory if needed.
# Args: log_file, phase, step, status, message
_log_pipeline() {
  _plog "$@" # file phase step status msg → delegates to shared log writer
}

# Check if a flock mutex is held by flow.sh for a given ticket ID.
# Returns 0 if mutex is held (should defer), 1 otherwise.
_flow_mutex_held() {
  local tid="$1" lockfile="" lf
  # Lock path comes from the same resolver flow.sh uses (review ARCH-3):
  # TICKET_FLOW_LOCK_DIR, else $REPOS_ROOT/.ticket-auto/locks. The legacy
  # $HOME/.claude/skills/ticket-flow/locks file is checked too, because an
  # un-upgraded flow.sh copy still locks there during the upgrade window
  # (remove that check one release after 0.114.2). Held at either path
  # means defer. An unresolvable new path warns once and falls back to the
  # legacy check alone — never a silent "not held".
  if declare -f flow_lock_path >/dev/null 2>&1; then
    lockfile=$(flow_lock_path "$tid") || lockfile=""
  fi
  if [ -z "$lockfile" ]; then
    echo "fleet-intervene: cannot resolve the flow lock for ${tid} (flow-lock.sh missing or TICKET_FLOW_LOCK_DIR/REPOS_ROOT unset) — checking the legacy lock path only" >&2
  fi
  # Try to acquire the same lock flow.sh holds. If we can't get it
  # (exit 42 = EWOULDBLOCK), flow.sh is mid-mutation.
  for lf in "$lockfile" "$HOME/.claude/skills/ticket-flow/locks/.ticket-flow-${tid}.lock"; do
    [ -n "$lf" ] && [ -f "$lf" ] || continue
    if wz_on; then
      # A lock file that is refused (a planted link) holds nothing.
      wz_open lock "$lf" 2>/dev/null || continue
      lf="$_WZ_PATH"
    fi
    flock -n -E 42 "$lf" -c 'true' 2>/dev/null
    [ $? -eq 42 ] && {
      wz_close
      return 0 # mutex held
    }
    wz_close
  done
  return 1 # mutex not held
}

# Count fleet-restart markers in pipeline log, excluding restarts caused
# solely by reaping an orphaned pinger/watchdog (GitHub #364).
#
# CORRECTNESS NOTE (superseding the first cut of this exemption): a restart's
# own bracket-open (`|waiting|`, spawn_agent_pre's phase_bracket_open) is
# ALWAYS written before that same attempt's own proactive orphan sweep
# (spawn_agent_pre's spawn_sweep_orphans call, which runs right after) — the
# two are adjacent lines in one function. That means "no |waiting| line in
# the window" can never be true for any restart that reaches spawn_agent_pre
# at all, which is effectively every restart — the original predicate below
# (has_orphan && !has_waiting) was checking for a log shape that real code
# never produces, and never exempted anything. Reordering the writes doesn't
# fix this either: the two lines are still adjacent regardless of which goes
# first, so "no waiting line" stays unreachable in practice.
#
# The pipeline log alone also can't distinguish "opened a bracket, then hung
# for hours" from "opened a bracket, then crashed instantly" by CONTENT —
# a hang writes nothing else to the pipeline log while it hangs (heartbeats
# go to the separate heartbeat log). The only content-independent signal
# left is TIME: how long elapsed between this restart's own bracket-open and
# whatever ends its window (the next restart marker, or EOF). This mirrors
# the existing deterministic-failure circuit breaker's fast-exit concept
# (FLEET_DETERMINISTIC_FAILURE_SECS) at the per-ticket restart-cap layer.
#
# A restart marker is exempt from the cap when ALL of:
#   1. the window (from just after this marker to the next marker, or EOF)
#      contains a `META|orphan-reaped|` line (spawn_sweep_orphans found and
#      killed a genuine leftover from an earlier attempt) — concrete,
#      external evidence an orphan was actually involved, not a guess;
#   2. the window contains NO phase terminal — a `|done|`/`|fail|` status
#      line whose STEP (field 3) is a real phase step, not one of
#      `_HARMLESS_TRAILING_META_STEPS`' bookkeeping-only names (`worker-exit`,
#      `fleet-restart`, `fleet-intervention`, `manual-merge`, `pr-merged`, `schema`, `migration`,
#      `tokens`, `cache-tokens`). fleetd's own reap bookkeeping —
#      `META|worker-exit|fail|...` — lands in this exact window on BOTH its
#      restart paths: `_record_fleet_kill_exit`'s verified-kill line, and the
#      ordinary crash-reap path's line in `_reap_children_locked` (which
#      fires before `reconcile_orphaned_tickets` ever writes the next
#      restart marker). Treating that annotation as a real phase terminal —
#      the very thing `_HARMLESS_TRAILING_META_STEPS` exists to prevent
#      everywhere else in this codebase (fleet-detect.sh, detect-resume.sh,
#      supervisor.py's own Python copy) — would make this predicate inert
#      against every fleetd-reaped restart, which is the exact path that
#      produced WIL-77/78/79/80. Verified directly: a real
#      fleet-restart→orphan-reaped→worker-exit|fail→fleet-restart window
#      must still exempt;
#   3. wall-clock time from this restart marker to the NEXT restart marker
#      (or, for the most recent restart, to now) is
#      <= FLEET_ORPHAN_RESTART_GRACE_SECS (default 60, two orders of
#      magnitude below FLEET_STALL_WARN_SECS/900/1800) — this attempt's
#      whole life, start to next restart, was short, consistent with
#      "crashed again right after startup," not "ran for a while and then
#      got killed."
#
# Elapsed time is measured to the NEXT marker's own timestamp (or now), not
# to the last line this window happens to have logged — a real hang writes
# NOTHING else to the pipeline log while it hangs (heartbeats go to the
# separate heartbeat log), so anchoring elapsed to "last line in the window"
# would understate a silent hang's true duration whenever nothing else
# happened to get logged in between. The next-marker/now anchor is
# meaningful in both restart paths this codebase has: a stall-triggered
# KILL+RESTART writes `META|fleet-intervention`/`META|outcome` (with a
# genuinely late timestamp) into THIS window before the NEXT restart marker,
# and fleetd's natural-exit reap path writes its own `META|worker-exit` line
# (harmless per condition 2 above, but still real content) — either way, the
# NEXT marker's timestamp (or now, for the open-ended final window) is the
# one fact always available and always correct.
#
# Any restart whose window shows a terminal, or whose life ran past the
# grace period, always counts — orphan evidence or not. That is what keeps
# "must not mask genuine stalls" true: a real hang runs for the many
# minutes/hours FLEET_STALL_WARN_SECS/FLEET_STALL_RESTART_SECS require
# before fleet intervenes, dwarfing the grace period, and a real hang never
# has orphan-reaped evidence in the first place, because fleet_kill_pipeline
# stops a hung phase's pinger/watchdog cooperatively (stop-file) rather than
# leaving them to be found as orphans. Restarts predating this change (no
# orphan-reaped evidence at all) are unaffected — every one of them still
# counts, exactly as before.
#
# Args: log_file
# Always emits exactly one integer line. `grep -c` prints "0" AND exits 1 on
# zero matches, so `|| echo "0"` used to emit a second line ("0\n0") — which
# then broke the `[ "$restarts" -ge "$cap" ]` integer comparison. This
# function always echoes exactly one integer by construction, so that old
# double-line failure mode cannot recur here.
_count_restarts() {
  local file="$1"
  # rc 1 with the number: the log is refused and its restarts are not known.
  if ! wz_view "$file"; then
    echo "0"
    return 1
  fi
  local file_view="$_WZ_PATH"
  if [ ! -f "$file_view" ]; then
    echo "0"
    return
  fi
  local grace="${FLEET_ORPHAN_RESTART_GRACE_SECS:-60}"

  # One awk pass emits one tab-separated row per fleet-restart marker, in
  # log order: <restart_ts> <has_orphan:0|1> <has_terminal:0|1> — CONTENT
  # flags for the window that starts right after this marker and ends at
  # the next one (or EOF). Timing is computed in the bash loop below, from
  # each row's timestamp against the NEXT row's (or now) — not from
  # anything awk saw inside the window.
  #
  # has_terminal excludes any done/fail line whose STEP (field 3) is on the
  # harmless-bookkeeping allowlist (condition 2 in the docstring above) — a
  # bare `$4=="done"||$4=="fail"` scan, unscoped by step name, would treat
  # fleetd's own `META|worker-exit|fail|...` reap-bookkeeping line as a real
  # phase terminal and block the exemption on every fleetd-reaped restart,
  # which is the exact path WIL-77/78/79/80 took.
  local rows
  rows=$(awk -F'|' -v allow="$_HARMLESS_TRAILING_META_STEPS" '
    $2 == "META" && $3 == "fleet-restart" {
      if (in_window) printf "%s\t%d\t%d\n", restart_ts, has_orphan, has_terminal
      in_window = 1
      restart_ts = $1
      has_orphan = 0
      has_terminal = 0
      next
    }
    in_window {
      if ($2 == "META" && $3 == "orphan-reaped") has_orphan = 1
      if (($4 == "done" || $4 == "fail") && $3 !~ allow) has_terminal = 1
    }
    END {
      if (in_window) printf "%s\t%d\t%d\n", restart_ts, has_orphan, has_terminal
    }
  ' "$file_view" 2>/dev/null)

  [ -z "$rows" ] && {
    echo "0"
    return
  }

  # Read every row into a parallel set of arrays first so each row can look
  # ahead to the NEXT row's timestamp — a plain sequential read can't peek
  # forward.
  local -a ts_arr orphan_arr terminal_arr
  local restart_ts has_orphan has_terminal
  while IFS=$'\t' read -r restart_ts has_orphan has_terminal; do
    [ -n "$restart_ts" ] || continue
    ts_arr+=("$restart_ts")
    orphan_arr+=("$has_orphan")
    terminal_arr+=("$has_terminal")
  done <<<"$rows"

  local total="${#ts_arr[@]}"
  local exempt=0
  local now_epoch
  now_epoch=$(date -u +%s)
  local i
  for ((i = 0; i < total; i++)); do
    [ "${orphan_arr[$i]}" = "1" ] || continue
    [ "${terminal_arr[$i]}" = "0" ] || continue
    local r_epoch end_epoch
    r_epoch=$(date -d "${ts_arr[$i]}" +%s 2>/dev/null || true)
    [ -n "$r_epoch" ] || continue
    if [ "$((i + 1))" -lt "$total" ]; then
      end_epoch=$(date -d "${ts_arr[$((i + 1))]}" +%s 2>/dev/null || true)
    else
      end_epoch="$now_epoch"
    fi
    [ -n "$end_epoch" ] || continue
    local elapsed=$((end_epoch - r_epoch))
    [ "$elapsed" -lt 0 ] && elapsed=0
    [ "$elapsed" -le "$grace" ] && exempt=$((exempt + 1))
  done

  echo "$((total - exempt))"
}

# ── fleet_stop_background ────────────────────────────────────────────────────────
# Touch both stop files to signal background pinger/watchdog to shut down.
# Idempotent — touching files that already exist succeeds.
# Usage: fleet_stop_background <tid> [workspace]
fleet_stop_background() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local stop_type stop_file stop_dir control_dir="${FLEET_CONTROL_STATE_DIR:-}"
  for stop_type in pinger watchdog; do
    # No path, no touch: _fleet_stop_file prints nothing and returns 1 when
    # FLEET_CONTROL_STATE_DIR is set and the exchange setting cannot be used.
    stop_file=$(_fleet_stop_file "$tid" "$stop_type" "$workspace") || stop_file=""
    if [ -z "$stop_file" ]; then
      echo "fleet-intervene: no ${stop_type} stop file for ${tid}: the exchange directory is not usable" >&2
      continue
    fi
    # With the setting set the file is in the ticket's exchange directory,
    # which may not exist yet when no worker of this fleetd has started.
    # The rule is fleetd/exchange.py write_stop_files': a ticket directory
    # that is a link is refused, and nothing is written through a link at
    # the file's name. (Same user today: a check, not a protection.)
    stop_dir=$(dirname "$stop_file")
    if wz_on; then
      # Two-user deployment: no link is followed, and the ticket's folder is
      # fleetd's to make. Without it no worker has started: nothing to stop.
      # A refusal leaves one line.
      wz_stop "$stop_file" || true
      continue
    fi
    if _fleet_control_state_live && [ "$control_dir" != "${control_dir#/}" ]; then
      if [ -L "$stop_dir" ]; then
        echo "fleet-intervene: no ${stop_type} stop file for ${tid}: the ticket's exchange directory is a link" >&2
        continue
      fi
      [ -d "$stop_dir" ] || mkdir -p -m 700 "$stop_dir" 2>/dev/null || true
      [ -L "$stop_file" ] && continue
      [ -e "$stop_file" ] && continue
      # noclobber: the create fails when a name appeared meanwhile, link or not.
      (
        set -o noclobber
        : >"$stop_file"
      ) 2>/dev/null || true
      continue
    fi
    # Without the setting: as before. A missing directory is not created.
    # A link at the name is left alone: touch would follow it.
    [ -L "$stop_file" ] && continue
    touch "$stop_file" 2>/dev/null || true
  done
}

# ── fleet_postmortem ────────────────────────────────────────────────────────────
# Run pipeline post-mortem analysis after fleet-kill (RLVR Phase 3).
# Fail-soft: failures are logged but never block the kill path.
# Gated behind FLEET_POSTMORTEM_ON_KILL (default false).
# F05: passes LOG_FILE and HB_FILE so postmortem finds the correct logs
# regardless of fleetd's cwd.
# Usage: _fleet_postmortem <tid> <log_file> <hb_file>
_fleet_postmortem() {
  local tid="$1"
  local log_file="$2"
  local hb_file="$3"

  if [ "${FLEET_POSTMORTEM_ON_KILL:-false}" != "true" ]; then
    return 0
  fi

  local _pm_script
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    _pm_script=$(fleet_script_root_lib pipeline-postmortem.sh) || return 0
    _pm_script="$_pm_script/pipeline-postmortem.sh"
  else
    _pm_script="$HOME/.claude/skills/lib/pipeline-postmortem.sh"
    if [ ! -f "$_pm_script" ]; then
      _pm_script=$(fleet_cache_find ticket-auto-pipeline lib/pipeline-postmortem.sh 2>/dev/null || true)
    fi
  fi

  if [ -n "$_pm_script" ] && [ -f "$_pm_script" ]; then
    LOG_FILE="${log_file}" HB_FILE="${hb_file}" \
      timeout 60 bash "$_pm_script" "$tid" --exit-code 1 2>&1 || true
  fi
}

# ── Kill with two users (two-user-split P2b) ─────────────────────────────────────

# _fleet_handles_gone <handle>... — 0 only when the spawner says of every
# handle that it is gone (exit 3). Anything else, no answer included, is 1.
_fleet_handles_gone() {
  local handle rc
  for handle in "$@"; do
    rc=0
    _fleet_spawner_run alive "$handle" 2>/dev/null || rc=$?
    [ "$rc" -eq 3 ] || return 1
  done
  return 0
}

# _fleet_kill_through_spawner <tid> <reason> <state_dir> <log> <hb_log> <grace> <rows>
# The rungs of fleet_kill_pipeline for a worker of another user. <rows> is
# what `spawner-run workers --ticket` printed before the stop files were
# written (a worker may end on them at once, and its generation is fenced
# all the same), or `unknown`. The workers are named by handle: no pid is
# signalled, and a worker that starts later is not touched. Returns 0 when every one is
# gone, 3 when one is not or the spawner gives no answer (kill-unverified).
_fleet_kill_through_spawner() {
  local tid="$1" reason="$2" state_dir="$3" log_file="$4" hb_file="$5" grace="$6" rows="$7"
  local handle gen top_gen=0 method="" rung _ why
  local -a handles=()
  if [ "$rows" != unknown ]; then
    while read -r _ handle _ gen; do
      [ -n "$handle" ] || continue
      handles+=("$handle")
      if [ "${gen:-0}" -gt "$top_gen" ] 2>/dev/null; then top_gen="$gen"; fi
    done <<<"$rows"
    if [ "${#handles[@]}" -eq 0 ]; then
      method="no running worker"
    else
      sleep "$grace" # the stop files first
      if _fleet_handles_gone "${handles[@]}"; then method="cooperative"; fi
      for rung in INT TERM KILL; do
        [ -z "$method" ] || break
        for handle in "${handles[@]}"; do
          _fleet_spawner_run signal "$handle" "$rung" >/dev/null 2>&1 || true
        done
        if [ "$rung" = KILL ]; then
          # A handle reads as running until the spawner has ended everything
          # the worker left behind.
          for _ in 1 2 3 4 5; do
            sleep 1
            if _fleet_handles_gone "${handles[@]}"; then break; fi
          done
        else
          sleep "$grace"
        fi
        if _fleet_handles_gone "${handles[@]}"; then method="SIG${rung}"; fi
      done
    fi
    why="a worker of ${tid} survived SIGKILL, or the spawner gives no answer"
  else
    why="the spawner gives no answer for ${tid}; no signal sent"
  fi

  export HB_LOG_FILE="$hb_file"
  if [ -z "$method" ]; then
    _log_pipeline "$log_file" "META" "kill-unverified" "warn" "${why}; NOT finalized"
    hb_decision "kill-unverified" "warn" "$why"
    echo "fleet_kill_pipeline: kill-unverified — ${why}" >&2
    return 3
  fi
  _log_pipeline "$log_file" "META" "outcome" "info" "stopped: fleet-kill (${method}); ${reason}"
  hb_decision "fleet-kill" "fired" "reason=${reason}"
  if [ "$top_gen" -gt 0 ]; then
    fence_write "$tid" "$top_gen" "$state_dir"
  fi
  _fleet_emit_ticket_killed "$tid" "$reason" "$top_gen"
  _fleet_postmortem "$tid" "$log_file" "$hb_file"
  echo "fleet_kill_pipeline: killed ${tid} (${method}) — ${reason}"
  return 0
}

# ── fleet_kill_pipeline ──────────────────────────────────────────────────────────
# Kill a pipeline with verified escalation:
#   stop-files → grace → kill -0 → SIGTERM → grace → kill -0 → SIGKILL → re-verify
# META|outcome is written ONLY after PID is confirmed gone.
# Writes a generation fence marker to prevent superseded zombie mutations.
# Usage: fleet_kill_pipeline <tid> [reason] [workspace]
fleet_kill_pipeline() {
  local tid="$1"
  local reason="${2:-fleet-kill}"
  local workspace="${3:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local state_dir
  state_dir=$(_fleet_state_dir "$workspace")
  local log_file="${workspace}/${tid}-pipeline.log"
  local hb_file="${workspace}/${tid}-heartbeat.log"
  local kill_grace="${FLEET_KILL_GRACE_SECS:-10}"
  local kill_verify="${FLEET_KILL_VERIFY:-true}"

  # Pre-kill existence check — prevent creating log directories for nonexistent tickets
  if [ ! -f "$log_file" ]; then
    echo "fleet_kill_pipeline: no pipeline log for ${tid}" >&2
    return 1
  fi

  if [ "${FLEET_DRY_RUN:-false}" = "true" ]; then
    echo "[DRY-RUN] would KILL ticket ${tid}: ${reason}"
    if fleet_two_user; then
      echo "[DRY-RUN]   would escalate through the spawner: stop-files → grace ${kill_grace}s → SIGINT → grace → SIGTERM → grace → SIGKILL"
      return 0
    fi
    local dry_registry_pid
    dry_registry_pid=$(registry_pid "$tid" "$state_dir" 2>/dev/null)
    if [ -n "$dry_registry_pid" ] && [ "$dry_registry_pid" != "0" ]; then
      echo "[DRY-RUN]   would escalate: stop-files → grace ${kill_grace}s → SIGTERM → grace → SIGKILL for PID ${dry_registry_pid}"
    else
      echo "[DRY-RUN]   stop-files only (no registry PID)"
    fi
    return 0
  fi

  # Check flow.sh mutex
  if _flow_mutex_held "$tid"; then
    echo "fleet_kill_pipeline: deferred — flow.sh mutex held for ${tid}"
    return 2
  fi

  # Write intervention log entry
  _log_pipeline "$log_file" "META" "fleet-intervention" "warn" "KILL; reason=${reason}"

  # Two users: which workers this kill is about, before any of them can end.
  local spawner_rows=""
  if fleet_two_user; then
    spawner_rows=$(_fleet_spawner_run workers --ticket "$tid" 2>/dev/null) || spawner_rows=unknown
  fi

  # Touch stop files (workspace-relative state dir)
  fleet_stop_background "$tid" "$state_dir"

  # ── Verified escalation ────────────────────────────────────────────────────────
  # If kill-verify is disabled, fall back to stop-file-only (pre-escalation compat).
  if [ "$kill_verify" != "true" ]; then
    _log_pipeline "$log_file" "META" "outcome" "info" "stopped: fleet-kill (stop-files only); ${reason}"
    export HB_LOG_FILE="${hb_file}"
    hb_decision "fleet-kill" "fired" "reason=${reason}"
    _fleet_emit_ticket_killed "$tid" "$reason" 0
    _fleet_postmortem "$tid" "$log_file" "$hb_file"
    echo "fleet_kill_pipeline: killed ${tid} (stop-files only) — ${reason}"
    return 0
  fi

  if fleet_two_user; then
    _fleet_kill_through_spawner "$tid" "$reason" "$state_dir" "$log_file" \
      "$hb_file" "$kill_grace" "$spawner_rows"
    return
  fi

  # ── Registry-aware escalation ──────────────────────────────────────────────────
  local registry_pid registry_gen
  registry_pid=$(registry_pid "$tid" "$state_dir" 2>/dev/null)
  registry_gen=$(registry_generation "$tid" "$state_dir" 2>/dev/null || echo "0")

  if [ -z "$registry_pid" ] || [ "$registry_pid" = "0" ]; then
    # No registry PID — fall back to stop-file-only (backward compatible)
    _log_pipeline "$log_file" "META" "outcome" "info" "stopped: fleet-kill (no registry PID); ${reason}"
    export HB_LOG_FILE="${hb_file}"
    hb_decision "fleet-kill" "fired" "reason=${reason}"
    _fleet_emit_ticket_killed "$tid" "$reason" 0
    _fleet_postmortem "$tid" "$log_file" "$hb_file"
    echo "fleet_kill_pipeline: killed ${tid} (no registry PID, stop-files only) — ${reason}"
    return 0
  fi

  # Wait for cooperative shutdown (stop-files signal the pinger/watchdog)
  sleep "$kill_grace"

  # Check if process exited cooperatively
  if ! kill -0 "$registry_pid" 2>/dev/null; then
    # PID already gone — cooperative shutdown succeeded
    _log_pipeline "$log_file" "META" "outcome" "info" "stopped: fleet-kill (cooperative); ${reason}"
    export HB_LOG_FILE="${hb_file}"
    hb_decision "fleet-kill" "fired" "reason=${reason}"

    # Write fence marker for the killed generation
    if [ "$registry_gen" -gt 0 ] 2>/dev/null; then
      fence_write "$tid" "$registry_gen" "$state_dir"
    fi

    _fleet_emit_ticket_killed "$tid" "$reason" "$registry_gen"
    _fleet_postmortem "$tid" "$log_file" "$hb_file"
    echo "fleet_kill_pipeline: killed ${tid} (cooperative exit) — ${reason}"
    return 0
  fi

  # ── PID-reuse guard ────────────────────────────────────────────────────────────
  # Before signalling, corroborate the PID is still our worker (not a reused PID).
  # Check: process start time newer than registry started_at, OR cmdline contains tid.
  local registry_started_at
  registry_started_at=$(registry_read "$tid" "$state_dir" 2>/dev/null | jq -r '.started_at // empty')
  local pid_verified=true
  if [ -n "$registry_started_at" ] && command -v ps >/dev/null 2>&1; then
    # Check if the PID's process start time is plausibly ours
    local pid_start
    pid_start=$(ps -o lstart= -p "$registry_pid" 2>/dev/null | head -1 || true)
    if [ -n "$pid_start" ]; then
      # If the process started before our registry entry, it's not ours
      local pid_start_epoch registry_start_epoch
      pid_start_epoch=$(date -d "$pid_start" +%s 2>/dev/null || echo "0")
      registry_start_epoch=$(date -d "$registry_started_at" +%s 2>/dev/null || echo "0")
      if [ "$pid_start_epoch" != "0" ] && [ "$registry_start_epoch" != "0" ] &&
        [ "$pid_start_epoch" -lt "$((registry_start_epoch - 5))" ] 2>/dev/null; then
        pid_verified=false
      fi
    fi
  fi

  if ! $pid_verified; then
    # PID reuse suspected — downgrade to kill-unverified, do NOT signal
    _log_pipeline "$log_file" "META" "kill-unverified" "warn" "PID ${registry_pid} ownership unverified for ${tid}; no signal sent"
    export HB_LOG_FILE="${hb_file}"
    hb_decision "kill-unverified" "warn" "PID reuse suspected for ${tid}"
    echo "fleet_kill_pipeline: kill-unverified — PID ${registry_pid} ownership unconfirmed for ${tid}"
    return 0
  fi

  # ── SIGINT escalation ──────────────────────────────────────────────────────────
  # Ends the worker's in-progress turn (a result line + finalized transcript)
  # rather than abandoning it mid-turn the way SIGTERM does — see
  # supervisor.py kill_worker()'s docstring for the full empirical picture
  # (no readable output on this rung, Stop hook does not fire). Mirrored here
  # so the bash and Python kill paths do not diverge (worker-reap-recovery
  # task 4.3).
  kill -INT "$registry_pid" 2>/dev/null || true
  sleep "$kill_grace"

  if ! kill -0 "$registry_pid" 2>/dev/null; then
    # SIGINT succeeded
    _log_pipeline "$log_file" "META" "outcome" "info" "stopped: fleet-kill (SIGINT); ${reason}"
    export HB_LOG_FILE="${hb_file}"
    hb_decision "fleet-kill" "fired" "reason=${reason}"

    if [ "$registry_gen" -gt 0 ] 2>/dev/null; then
      fence_write "$tid" "$registry_gen" "$state_dir"
    fi

    _fleet_emit_ticket_killed "$tid" "$reason" "$registry_gen"
    _fleet_postmortem "$tid" "$log_file" "$hb_file"
    echo "fleet_kill_pipeline: killed ${tid} (SIGINT) — ${reason}"
    return 0
  fi

  # ── SIGTERM escalation ─────────────────────────────────────────────────────────
  kill -TERM "$registry_pid" 2>/dev/null || true
  sleep "$kill_grace"

  if ! kill -0 "$registry_pid" 2>/dev/null; then
    # SIGTERM succeeded
    _log_pipeline "$log_file" "META" "outcome" "info" "stopped: fleet-kill (SIGTERM); ${reason}"
    export HB_LOG_FILE="${hb_file}"
    hb_decision "fleet-kill" "fired" "reason=${reason}"

    if [ "$registry_gen" -gt 0 ] 2>/dev/null; then
      fence_write "$tid" "$registry_gen" "$state_dir"
    fi

    _fleet_emit_ticket_killed "$tid" "$reason" "$registry_gen"
    _fleet_postmortem "$tid" "$log_file" "$hb_file"
    echo "fleet_kill_pipeline: killed ${tid} (SIGTERM) — ${reason}"
    return 0
  fi

  # ── SIGKILL escalation ─────────────────────────────────────────────────────────
  kill -KILL "$registry_pid" 2>/dev/null || true
  sleep 1 # Brief wait for kernel to reap

  if ! kill -0 "$registry_pid" 2>/dev/null; then
    # SIGKILL succeeded — PID confirmed gone, finalize
    _log_pipeline "$log_file" "META" "outcome" "info" "stopped: fleet-kill (SIGKILL); ${reason}"
    export HB_LOG_FILE="${hb_file}"
    hb_decision "fleet-kill" "fired" "reason=${reason}"

    if [ "$registry_gen" -gt 0 ] 2>/dev/null; then
      fence_write "$tid" "$registry_gen" "$state_dir"
    fi

    _fleet_emit_ticket_killed "$tid" "$reason" "$registry_gen"
    _fleet_postmortem "$tid" "$log_file" "$hb_file"
    echo "fleet_kill_pipeline: killed ${tid} (SIGKILL) — ${reason}"
    return 0
  fi

  # ── kill-unverified fallthrough ────────────────────────────────────────────────
  # PID still alive after SIGKILL — something is very wrong.
  # Emit kill-unverified WARN, do NOT finalize as stopped.
  _log_pipeline "$log_file" "META" "kill-unverified" "warn" "PID ${registry_pid} survived SIGKILL for ${tid}; NOT finalized"
  export HB_LOG_FILE="${hb_file}"
  hb_decision "kill-unverified" "warn" "PID ${registry_pid} survived SIGKILL for ${tid}"

  echo "fleet_kill_pipeline: kill-unverified — PID ${registry_pid} survived escalation for ${tid}" >&2
  return 3
}

# ── fleet_can_restart ────────────────────────────────────────────────────────────
# Check restart eligibility. Returns 0 if eligible, 1 with reason otherwise.
# Checks: FLEET_AUTO_RESTART != false (default-enabled — resume-on-failure is the
#         feature; a recovery mechanism that is off by default is not a recovery
#         mechanism), restart count < FLEET_MAX_RESTARTS, no flow.sh mutex held.
# Usage: fleet_can_restart <tid> [workspace] [person]
#
# `person` (third argument): the caller is a person's own act, a dispatch or
# resume of an epic from a terminal or from fleetd's POST /dispatch. Only
# those entry points pass it, as an argument, never read from a file or the
# environment. Such a call is not refused by the auto-restart switch, which
# limits fleetd's own restarts, with one user and with two (fleet 0.139.8:
# two users; 0.139.11: one user too, where the pipeline's config.sh sets the
# switch to false when it is unset); the flow.sh mutex and the restart cap
# still apply. An agent session or a fleetd worker
# (human_terminal_agent_context) never counts as a person.
fleet_can_restart() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local log_file="${workspace}/${tid}-pipeline.log"
  local by_person=0
  if [ "${3:-}" = "person" ] && fleet_not_agent; then
    by_person=1
  fi

  # Check auto-restart enabled. Default is enabled; set FLEET_AUTO_RESTART=false
  # to opt out. (config.sh of the pipeline sets it to false when it is unset,
  # so "enabled" holds only where that file was not sourced.) With two users
  # unset is off, whatever was sourced. A person's act is not asked, with
  # one user or two.
  local auto_restart="${FLEET_AUTO_RESTART:-true}"
  if [ "$by_person" = 1 ]; then
    auto_restart=true
  elif [ -z "${FLEET_AUTO_RESTART:-}" ] && fleet_two_user; then
    auto_restart=false
  fi
  if [ "$auto_restart" != "true" ]; then
    echo "fleet_can_restart: auto-restart disabled (set FLEET_AUTO_RESTART=false to disable)"
    return 1
  fi

  # Check flow.sh mutex
  if _flow_mutex_held "$tid"; then
    echo "fleet_can_restart: deferred — flow.sh mutex held for ${tid}"
    return 1
  fi

  # Check restart count against cap
  local restarts max_restarts
  if ! restarts=$(_count_restarts "$log_file"); then
    echo "fleet_can_restart: log unreadable for ${tid}, so its restarts cannot be counted"
    return 1
  fi
  max_restarts="${FLEET_MAX_RESTARTS:-2}"

  if [ "$restarts" -ge "$max_restarts" ]; then
    echo "fleet_can_restart: restart cap reached (${restarts}/${max_restarts})"
    return 1
  fi

  return 0
}

# ── fleet_restart_pipeline ──────────────────────────────────────────────────────
# Restart a pipeline: kill + check eligibility + write restart marker + spawn hint.
# The actual spawn is done by the skill layer (Claude Code agent spawn), not here.
# Usage: fleet_restart_pipeline <tid> [reason] [workspace]
# Prints "RESTART_ELIGIBLE=<tid>" on success for the skill layer to act on.
fleet_restart_pipeline() {
  local tid="$1"
  local reason="${2:-fleet-restart}"
  local workspace="${3:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local log_file="${workspace}/${tid}-pipeline.log"
  local hb_file="${workspace}/${tid}-heartbeat.log"

  if declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file"; then
    echo "fleet_restart_pipeline: ${tid} — log unreadable, not restarted" >&2
    return 1
  fi

  if [ "${FLEET_DRY_RUN:-false}" = "true" ]; then
    echo "[DRY-RUN] would RESTART ticket ${tid}: ${reason}"
    fleet_can_restart "$tid" "$workspace" || true
    return 0
  fi

  # Check eligibility
  local eligible
  if ! eligible=$(fleet_can_restart "$tid" "$workspace" 2>&1); then
    echo "fleet_restart_pipeline: not eligible — $eligible"
    return 1
  fi

  # Kill the existing pipeline first (finalizes the old pipeline)
  if fleet_two_user; then
    # A worker that may still run is not restarted beside itself, and the try
    # does not count against the restart cap.
    local kill_rc=0
    fleet_kill_pipeline "$tid" "restart: ${reason}" "$workspace" || kill_rc=$?
    if [ "$kill_rc" -ne 0 ]; then
      echo "fleet_restart_pipeline: ${tid} — the kill is not confirmed (exit ${kill_rc}), not restarted" >&2
      return "$kill_rc"
    fi
  else
    fleet_kill_pipeline "$tid" "restart: ${reason}" "$workspace"
  fi

  # Write restart marker to the OLD pipeline log (before restart count)
  _log_pipeline "$log_file" "META" "fleet-restart" "info" "restart ${reason}"

  # Write heartbeat audit entry
  export HB_LOG_FILE="${hb_file}"
  hb_decision "fleet-restart" "fired" "reason=${reason}"

  # Write restart marker so the skill layer can detect restart intent
  # from the pipeline log (replaces the old RESTART_ELIGIBLE stdout echo
  # that nobody captured — see decision 3 in design.md)
  _log_pipeline "$log_file" "META" "fleet-restart-marker" "info" "restart-intent ${reason}"

  return 0
}
