#!/usr/bin/env bash
# Fleet controller configuration — env-var defaults with `${VAR:-default}` pattern.
# Sourceable library — no set flags. Intended to be sourced by fleet-*.sh scripts.

# ── Durable state directory ─────────────────────────────────────────────────────
# All fleet-controller persistent state (spawn queue, stop files, run registry,
# fence markers) lives under this directory rather than /tmp so a host reboot
# does not silently drop queued dispatches or in-flight decisions.
# Default: {workspace} as resolved by each script's caller.
FLEET_STATE_DIR="${FLEET_STATE_DIR:-}"

# ── Script root (FLEET_SCRIPT_ROOT, control-trust-audit) ────────────────────────
# fleet_script_root_lib [FILE...] — prints the lib folder of the script root,
# `<FLEET_SCRIPT_ROOT>/lib`. With FILE arguments (names inside that folder;
# `../ticket-flow/flow.sh` for a file beside it) it prints the folder only
# when every one is a regular file there; for each that is not, one stderr
# line names the file and the setting, and it returns 1 with nothing printed.
#
# The one rule for every lookup of a pipeline file by a fleet-controller
# script: the caller tests `[ -n "${FLEET_SCRIPT_ROOT:-}" ]` itself. Set: it
# calls this function and reads the root only; a missing file is that error
# and the caller's own "not found" branch, never the sibling checkout, the
# home folder or the plugin cache. Unset or empty: the caller runs the lookup
# list it always had and does not call this function (called anyway, it
# returns 2 and prints nothing). The value is used as given: fleetd refuses
# to start on a root that is relative, missing or reached through a link.
# A layout step, not a protection: fleetd and its workers are one Linux user.
fleet_script_root_lib() {
  [ -n "${FLEET_SCRIPT_ROOT:-}" ] || return 2
  local _fsr_dir="${FLEET_SCRIPT_ROOT%/}/lib" _fsr_f _fsr_bad=0
  for _fsr_f in "$@"; do
    if [ ! -f "$_fsr_dir/$_fsr_f" ]; then
      case "$_fsr_f" in
      ../*) _fsr_f="${_fsr_f#../}" ;;
      *) _fsr_f="lib/$_fsr_f" ;;
      esac
      echo "fleet: $_fsr_f is not in the script root (FLEET_SCRIPT_ROOT is set, so no other folder is looked at)" >&2
      _fsr_bad=1
    fi
  done
  [ "$_fsr_bad" -eq 0 ] || return 1
  printf '%s\n' "$_fsr_dir"
}

# ── Per-ticket log dir resolver (state-root-anchor) ─────────────────────────────
# fleet_log_dir_or FALLBACK: the anchored/absolute per-ticket log dir, else the
# caller's own pre-anchor default. Bridged from ticket-auto-pipeline's
# lib/log-dir.sh; see fleet-log-dir.sh.
if ! declare -f fleet_log_dir_or >/dev/null 2>&1; then
  _FC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [ -f "$_FC_DIR/fleet-log-dir.sh" ]; then
    source "$_FC_DIR/fleet-log-dir.sh"
  else
    fleet_log_dir_or() { printf '%s\n' "${1:-./logs}"; }
  fi
fi

# ── Workers of another Linux user (two-user-split P2b) ──────────────────────────
# With two users a worker runs as another user than these scripts: `kill -0`
# fails for a live one, and no signal reaches it. The spawner is asked
# instead, by handle, through bin/spawner-run (its commands, exit codes and
# the rule "gone only on exit 3" are in fleetd/spawner_run.py).
#
# A constant, never read from the environment.
_FLEET_DEPLOYMENT_FILE=/etc/fleet-controller/deployment.json
_FLEET_SPAWNER_RUN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bin/spawner-run"
_FLEET_TWO_USER=""
_FLEET_MANAGED=""
_FLEET_WORKERS=""

# The one call point, so that a test can put its own in place.
_fleet_spawner_run() { "$_FLEET_SPAWNER_RUN" "$@"; }

# fleet_two_user — 0 when control and workers are two Linux users. No
# deployment file (the test here is the one of fleetd/assurance.py): 1, and
# nothing is started. With a file, `spawner-run mode` judges it, once per
# shell. No answer counts as two users: the pid way must not run then.
fleet_two_user() {
  [ -e "$_FLEET_DEPLOYMENT_FILE" ] || [ -L "$_FLEET_DEPLOYMENT_FILE" ] || return 1
  if [ -z "$_FLEET_TWO_USER" ]; then
    case "$(_fleet_spawner_run mode 2>/dev/null || true)" in
    two_user=0*) _FLEET_TWO_USER=0 ;;
    *) _FLEET_TWO_USER=1 ;;
    esac
  fi
  [ "$_FLEET_TWO_USER" = 1 ]
}

# fleet_managed — 0 in a managed deployment: only a person's start from the
# dashboard begins a run (control-enforcement). Asked as `fleet_two_user`
# asks. No answer counts as managed: what it refuses is then refused.
fleet_managed() {
  [ -e "$_FLEET_DEPLOYMENT_FILE" ] || [ -L "$_FLEET_DEPLOYMENT_FILE" ] || return 1
  if [ -z "$_FLEET_MANAGED" ]; then
    case "$(_fleet_spawner_run mode 2>/dev/null || true)" in
    *managed=0*) _FLEET_MANAGED=0 ;;
    *) _FLEET_MANAGED=1 ;;
    esac
  fi
  [ "$_FLEET_MANAGED" = 1 ]
}

# fleet_worker_alive <tid> — two users only: 1 when the spawner says that no
# worker of the ticket runs, else 0. No answer is 0: unknown is alive.
# A caller that asks for many tickets sets _FLEET_WORKERS first, from
# fleet_workers_snapshot.
fleet_worker_alive() {
  local tid="$1" workers
  workers="${_FLEET_WORKERS:-$(fleet_workers_snapshot)}"
  case "$workers" in
  unknown | *"|${tid}|"*) return 0 ;;
  esac
  return 1
}

# fleet_workers_snapshot — `|T-1|T-2|`, the tickets with a running worker,
# `|` when there is none, `unknown` when there is no answer. Why there is
# none goes to stderr: spawner-run's own line, or the shell's when it could
# not be started.
fleet_workers_snapshot() {
  local rows tid _rest out="|"
  if ! rows=$(_fleet_spawner_run workers); then
    echo "fleet: which workers run is not known (no answer through $_FLEET_SPAWNER_RUN); every ticket counts as running" >&2
    echo unknown
    return 0
  fi
  while read -r tid _rest; do
    [ -z "$tid" ] || out="${out}${tid}|"
  done <<<"$rows"
  echo "$out"
}

# ── Kill escalation thresholds ──────────────────────────────────────────────────
# How long to wait for cooperative shutdown (after touching stop-files) before
# sending SIGTERM, and again after SIGTERM before sending SIGKILL.
FLEET_KILL_GRACE_SECS="${FLEET_KILL_GRACE_SECS:-10}"

# When true, fleet_kill_pipeline verifies PID termination before finalizing.
# Set to false to fall back to stop-file-only behaviour (pre-verified-escalation).
FLEET_KILL_VERIFY="${FLEET_KILL_VERIFY:-true}"

# ── Generation fencing ──────────────────────────────────────────────────────────
# When true, flow.sh refuses Linear mutations from a superseded (fenced) generation.
# Set to false for emergency rollback — unfenced tickets are always unrestricted.
FLEET_FENCE_ENFORCE="${FLEET_FENCE_ENFORCE:-true}"

# ── Spawn queue lock timeout ────────────────────────────────────────────────────
# Seconds to wait for the spawn queue flock per attempt.
FLEET_QUEUE_LOCK_TIMEOUT="${FLEET_QUEUE_LOCK_TIMEOUT:-5}"

# Maximum retry attempts for contended queue appends. After exhausting retries,
# the entry is dead-lettered rather than silently dropped.
FLEET_QUEUE_MAX_RETRIES="${FLEET_QUEUE_MAX_RETRIES:-3}"

# Base backoff seconds between queue append retries. Doubles on each attempt.
FLEET_QUEUE_RETRY_BACKOFF_SECS="${FLEET_QUEUE_RETRY_BACKOFF_SECS:-2}"

# ── Epic branch lifecycle ────────────────────────────────────────────────────────
# When true, sync base changes into the epic branch on each dispatch cycle.
# Sync is the safety mechanism that prevents long-lived branch rot — disabling it
# means choosing to accept accumulating merge conflicts.
FLEET_EPIC_BRANCH_SYNC="${FLEET_EPIC_BRANCH_SYNC:-true}"

# When true, automatically open integration PRs from epic branches when all
# children are Done. Off by default — detection reports, actuation is opt-in.
# The integration PR is NEVER auto-merged regardless of this setting.
FLEET_EPIC_AUTO_PR="${FLEET_EPIC_AUTO_PR:-false}"

# ── OTel exporter ───────────────────────────────────────────────────────────────
# fleetd supervises an OpenTelemetry exporter (fleetd/otel.py) that derives
# GenAI-convention spans by tailing the pipeline and agent-activity logs and
# ships them to an OTLP collector. Off by default: a telemetry exporter that
# started unasked would have every install opening connections to a collector
# nobody configured.
#
# The exporter is strictly downstream. Nothing in the pipeline reads its output
# or waits on it — stopping it, or an unreachable collector, costs traces and
# nothing else. It is also the only component that needs the opentelemetry
# Python packages; without them it starts, says so once, and emits nothing.
FLEET_OTEL_ENABLE="${FLEET_OTEL_ENABLE:-false}"

# OTLP collector base URL. `/v1/traces` is appended for the HTTP exporter.
FLEET_OTEL_ENDPOINT="${FLEET_OTEL_ENDPOINT:-http://localhost:4318}"

# service.name resource attribute on every emitted span.
FLEET_OTEL_SERVICE_NAME="${FLEET_OTEL_SERVICE_NAME:-ticket-auto-pipeline}"

# Seconds between tail passes over the log directory.
FLEET_OTEL_POLL_SECS="${FLEET_OTEL_POLL_SECS:-5}"

# How long a completed span waits before emission so late enrichment can still
# attach to it. `META|tokens|info|` is written by the SubagentStop hook a moment
# *after* the router writes the phase terminal, so a span emitted the instant
# its bracket closes always loses its token counts. A ticket reaching its
# outcome flushes its spans immediately regardless — nothing more can arrive.
FLEET_OTEL_SPAN_GRACE_SECS="${FLEET_OTEL_SPAN_GRACE_SECS:-30}"

# Cap on per-span tool-call events derived from the agent-activity log. The
# count is always recorded as an attribute; only the individual events are
# capped, with pipeline.tool_calls_truncated set when the cap bites.
FLEET_OTEL_MAX_TOOL_EVENTS="${FLEET_OTEL_MAX_TOOL_EVENTS:-100}"

# Extra headers on the exporter's OTLP HTTP requests, `key1=val1,key2=val2`
# (e.g. an ingestion auth header). Also forwarded, unchanged, as
# OTEL_EXPORTER_OTLP_HEADERS on every worker spawn (worker-telemetry-env) so
# the agent runtime's own OTLP export authenticates against the same
# collector with no separate configuration. Empty by default — no headers.
FLEET_OTEL_HEADERS="${FLEET_OTEL_HEADERS:-}"

# ── Worker telemetry env (worker-telemetry-env, WE1-WE5) ─────────────────────────
# fleetd stamps `OTEL_RESOURCE_ATTRIBUTES` onto every spawned worker's
# environment — separate from, and unconditional on, FLEET_OTEL_ENABLE above:
# this feeds the agent runtime's *own* OTel stream, not fleetd's log-derived
# exporter. A runtime with its own telemetry disabled never reads these vars;
# one with it enabled joins the run's session with no trace propagation
# required (WE2, design.md Gate verdicts).

# The `deployment.environment` value stamped on every worker — separates
# autonomous pipeline execution from interactive use on the same backend.
FLEET_OTEL_WORKER_ENVIRONMENT="${FLEET_OTEL_WORKER_ENVIRONMENT:-pipeline}"

# `OTEL_BSP_SCHEDULE_DELAY` (milliseconds) stamped on every worker — shortens
# the runtime's own batch-export interval below its SDK default so a worker
# terminated by intervention or fleet-kill has less unexported telemetry
# buffered at the moment it dies (WE5). Never affects fleetd's own exporter.
FLEET_OTEL_WORKER_EXPORT_MS="${FLEET_OTEL_WORKER_EXPORT_MS:-2000}"

# ── Trace-context propagation (trace-context-propagation, TP3) ──────────────────
# Off by default and never load-bearing: deriving, recording and exporting a
# parent trace context are each best-effort, and no spawn is validated
# against, delayed by, or failed by any of it. When enabled, fleetd exports a
# derived TRACEPARENT into each phase worker's environment so the agent
# runtime's own observations nest beneath the derived phase span instead of
# only joining its session (WE2) — a strictly additive refinement, not a
# replacement for the session-level join, which already answers every
# question this programme exists to answer on its own.
FLEET_TRACE_PROPAGATE_ENABLE="${FLEET_TRACE_PROPAGATE_ENABLE:-false}"

# ── Agent Observer ───────────────────────────────────────────────────────────────
# When false (the default), fleetd is byte-identical to today: phase-level workers
# still spawn with --output-format json, and no fleetd/observer.py sidecar runs.
# When true, phase-level workers (Supervisor.spawn_phase only — never ticket-level
# /ticket-auto workers) spawn with --output-format stream-json --verbose instead,
# and fleetd supervises an observer.py sidecar that tails the resulting NDJSON,
# producing a normalized event record and deterministic findings. The observer is
# non-authoritative under any configuration: it can never gate, fail, or delay a
# ticket, and a crashed or misbehaving observer costs only its own findings.
FLEET_OBSERVER_ENABLE="${FLEET_OBSERVER_ENABLE:-false}"

# Seconds between the observer's poll passes over each phase's NDJSON file.
FLEET_OBSERVER_POLL_SECS="${FLEET_OBSERVER_POLL_SECS:-5}"

# Seconds a logical observer keeps draining after it sees the terminal `result`
# frame (or the worker's exit-record file) before releasing — late-arriving lines
# (a trailing hook_response, design.md E5) still get consumed.
FLEET_OBSERVER_GRACE_SECS="${FLEET_OBSERVER_GRACE_SECS:-30}"

# Byte cap on any single field written into events.jsonl/findings.jsonl. Stream
# volume on a real phase is unmeasured beyond a toy run (design.md Risk) — a Read
# result embedding a whole file could be orders of magnitude larger than probed.
FLEET_OBSERVER_MAX_FIELD="${FLEET_OBSERVER_MAX_FIELD:-512}"

# Generations of the phase-slugged {tid}-{phase}-gen{N}.json/.ndjson/.stderr
# worker-stdio files kept per ticket, swept the same way FLEET_WORKER_LOG_RETENTION
# already sweeps the ticket-level files — a separate knob because a .ndjson
# capture can be far larger than the .json it replaces (design.md D8), so an
# operator may want it aged out faster. {tid}-{phase}-events.jsonl and
# -findings.jsonl are NOT generation-scoped (one file accumulates across a
# phase's generations) and are unaffected by this var.
FLEET_OBSERVER_LOG_RETENTION="${FLEET_OBSERVER_LOG_RETENTION:-3}"

# Cumulative assistant-frame `usage`-derived cost (USD) within one phase
# generation above which the RUNAWAY_COST finding fires. WARN-only — never
# gates a ticket, same as every other observer finding.
FLEET_OBSERVER_COST_WARN_USD="${FLEET_OBSERVER_COST_WARN_USD:-2.00}"

# Seconds between a tool_call and its matching tool_result above which the
# LONG_TOOL_CALL finding fires. A single slow tool (a long test run, a large
# clone) is normal; this exists to catch a tool that never seems to return
# relative to the phase's other calls, not to police individual tool latency.
FLEET_OBSERVER_LONG_TOOL_SECS="${FLEET_OBSERVER_LONG_TOOL_SECS:-120}"

# ── Phase Dispatch Rollout ───────────────────────────────────────────────────────
# When false (the default), fleetd's live queue dispatches every ticket the
# existing way: one ticket-level `claude -p '/ticket-auto {tid} --auto'` process
# that sequences its own phases. When true, this fleetd instance instead spawns
# each phase as its own short-lived process (Supervisor.spawn_phase) and sequences
# them itself via phase_dispatch.next_step (openspec/changes/fleetd-phase-supervisor,
# task 10.1) — the mechanism FLEET_OBSERVER_ENABLE's stream-json tailing actually
# needs to see real phase-worker traffic. Per-instance, same scoping as every other
# FLEET_OBSERVER_*/FLEET_OTEL_* flag here: set it in one fleetd deployment's own env
# to opt that project in while every other instance keeps the ticket-level default.
FLEET_PHASE_DISPATCH_ENABLE="${FLEET_PHASE_DISPATCH_ENABLE:-false}"

# ── Dispatch ─────────────────────────────────────────────────────────────────────
# When false (the default), fleetd sits idle — detection runs and health/status
# are served, but no epic is auto-enqueued; dispatch happens only when explicitly
# triggered (the /fleet-controller dispatch skill or the fleetd HTTP POST /dispatch
# endpoint). When true, the global sweep behaviour is unchanged: every
# state:execution-labelled epic found in the workspace is dispatched automatically.
FLEET_AUTO_DISPATCH="${FLEET_AUTO_DISPATCH:-false}"

# Seconds to wait for the epic-scoped dispatch flock per attempt. Serializes
# fleet_dispatch_initiative / fleet_stop_initiative per epic across processes
# (skill session vs. fleetd HTTP handler vs. auto-sweep).
FLEET_DISPATCH_LOCK_TIMEOUT="${FLEET_DISPATCH_LOCK_TIMEOUT:-5}"

# ── Instance namespace ──────────────────────────────────────────────────────────
# Namespace for spawn queue, stop files, run registry, and fence markers.
# Prevents collisions between multiple fleet controller instances on the same host.
FLEET_INSTANCE_ID="${FLEET_INSTANCE_ID:-default}"

# ── Run score export (run-score-export, langfuse-evidence-layer Phase 5) ────────
# fleetd's periodic sweeper turns finished runs in runs.jsonl into per-run
# Langfuse scores plus a ticket-level rollup on the merged run. Off by default
# and credential-gated: absent configuration, absent credentials, an
# unreachable backend, or a malformed record each warn and continue — the
# sweeper never blocks fleetd's loop and never touches a ticket.
FLEET_SCORE_EXPORT_ENABLE="${FLEET_SCORE_EXPORT_ENABLE:-false}"

# Langfuse project credentials and host. All optional — the sweeper no-ops
# without every one of them set (in addition to the enable flag above).
LANGFUSE_HOST="${LANGFUSE_HOST:-}"
LANGFUSE_PUBLIC_KEY="${LANGFUSE_PUBLIC_KEY:-}"
LANGFUSE_SECRET_KEY="${LANGFUSE_SECRET_KEY:-}"

# ── State directory resolver ────────────────────────────────────────────────────
# Resolves the durable-state directory from FLEET_STATE_DIR env var, falling back
# to the provided workspace path. Callers pass their workspace as $1.
#
# With FLEET_CONTROL_STATE_DIR set to an absolute path (control-state-split)
# that directory is the state directory: the queue, the fence, the run
# registry, the notifier's marks and every other control file live there, for
# fleetd and for a fleet script a person runs with the same setting. A value
# that is not absolute is not used here (fleetd refuses to start on it and
# fleet-env-check.sh reports it); the directory used before is printed.
# Usage: _fleet_state_dir <workspace>
_fleet_state_dir() {
  local workspace="${1:-./logs}" dir
  if _fleet_control_state_live; then
    case "${FLEET_CONTROL_STATE_DIR:-}" in
    /*)
      dir="$FLEET_CONTROL_STATE_DIR"
      while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
      echo "$dir"
      return 0
      ;;
    esac
  fi
  if [ -n "${FLEET_STATE_DIR:-}" ]; then
    echo "$FLEET_STATE_DIR"
  else
    echo "$workspace"
  fi
}

# The state directory used without FLEET_CONTROL_STATE_DIR: FLEET_STATE_DIR,
# else the workspace. Only for a check that compares the two.
# Usage: _fleet_state_dir_before <workspace>
_fleet_state_dir_before() {
  if [ -n "${FLEET_STATE_DIR:-}" ]; then
    echo "$FLEET_STATE_DIR"
  else
    echo "${1:-./logs}"
  fi
}

# ── Control and exchange directories (control-state-split) ──────────────────────
# Bash twin of fleetd/control_state.py; fleetd/tests/fixtures/state-files/
# root-cases.tsv holds both to the same rows.
#
# Nothing moves unless FLEET_CONTROL_STATE_DIR is set: unset, both helpers
# print today's state directory. Set, fleetd refuses to start on a half-set
# configuration (control_state.refusals; fleet-env-check.sh shows each reason
# as an error row). This is a layout, not a protection: fleetd and its
# workers are one Linux user.

# Whether FLEET_CONTROL_STATE_DIR and FLEET_WORKER_EXCHANGE_DIR are read.
# Always, since the start-up checks exist; a test redefines it to compare
# with the layout before.
_fleet_control_state_live() {
  return 0
}

# The control directory, or the caller's own directory when the layout is not
# split. For a caller that already holds its state directory as a value.
# Usage: _fleet_control_dir_or <fallback>
# rc 1 and a stderr line, with nothing on stdout, when the setting is set and
# not an absolute path.
_fleet_control_dir_or() {
  local fallback="$1" dir
  if _fleet_control_state_live && [ -n "${FLEET_CONTROL_STATE_DIR:-}" ]; then
    case "$FLEET_CONTROL_STATE_DIR" in
    /*) ;;
    *)
      echo "fleet-config: FLEET_CONTROL_STATE_DIR is not an absolute path" >&2
      return 1
      ;;
    esac
    dir="$FLEET_CONTROL_STATE_DIR"
    while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
    printf '%s\n' "$dir"
    return 0
  fi
  printf '%s\n' "$fallback"
}

# The first stage of every ticket: `initial_state` of the pipeline's
# skills/ticket-flow/workflow.json (a test holds the two equal).
_FLEET_INITIAL_STAGE=Backlog

# _fleet_child_finished <tid> <log_dir>: 0 when the child's work is finished,
# whatever its manifest `dispatch` flag says (GitHub #1090): its manifest
# stage is Done, or its pipeline log classifies `done`
# (fleet_ticket_terminal_state, when loaded). Prints why on stdout. A child
# run by hand with /ticket-auto keeps `dispatch:false` for ever, so the flag
# alone would queue a finished ticket again. A refused manifest or log, and
# any other state, is 1 (not known to be finished: the caller's own rules
# decide). Read only: no tracker read, no manifest write.
_fleet_child_finished() {
  local tid="$1" log_dir="$2" stage="" rc=0 log state
  stage=$(get_ticket_manifest_field "$tid" stage 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && [ "$stage" = "Done" ]; then
    echo "manifest stage Done"
    return 0
  fi
  declare -f fleet_ticket_terminal_state >/dev/null 2>&1 || return 1
  log="${log_dir}/${tid}-pipeline.log"
  [ -f "$log" ] && [ ! -L "$log" ] || return 1
  state=$(fleet_ticket_terminal_state "$tid" "$log" 2>/dev/null) || return 1
  if [ "$state" = "done" ]; then
    echo "pipeline log done"
    return 0
  fi
  return 1
}

# _fleet_child_lost <tid> <workspace> <queue_file>: 0 when a child that was
# dispatched (`dispatch: true`) never started and nothing will start it: its
# stamp carries `dispatched_at` (a strict ISO time: written by
# stamp_ticket_dispatch from ticket-auto-pipeline 0.223.19 on, so a child
# stamped before that, which may have run before manifests had a stage, is
# never lost), its manifest stage is still the first stage (or none), it has
# no outbox, no pipeline log and no run file (`{tid}-run.json` or a phase
# worker's `{tid}-<phase>-run.json`) in the log or state directory, no queue
# entry and no live worker (design 6.3). Its entry went with a stop, a lost queue
# file or a dead letter. Anything that may mean the ticket ran is a no: a
# ticket that ever left the first stage (Done, Canceled, in review) is never
# lost, even with its log gone. The caller checks that the ticket is not
# cancelled and its epic is not stopped. Shared by fleet_dispatch_initiative
# (fleet-dispatch.sh) and the initiative detector (fleet-detect.sh).
_fleet_child_lost() {
  local tid="$1" workspace="$2" queue_file="$3" stage="" rc=0 dir dirs logdir f run_file at=""
  at=$(get_ticket_manifest_field "$tid" dispatched_at 2>/dev/null) || return 1
  [[ "$at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
  stage=$(get_ticket_manifest_field "$tid" stage 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return 1
  [ -z "$stage" ] || [ "$stage" = "$_FLEET_INITIAL_STAGE" ] || return 1
  logdir=$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-$workspace}" 2>/dev/null) || logdir=""
  dirs="$workspace"
  [ -n "$logdir" ] && [ "$logdir" != "$workspace" ] && dirs="$dirs"$'\n'"$logdir"
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    for f in "$dir/${tid}-pipeline.log" "$dir/${tid}-outbox.jsonl" "$dir/.${tid}-outbox-origin.json"; do
      { [ -e "$f" ] || [ -L "$f" ]; } && return 1
    done
  done <<<"$dirs"
  run_file=$(_fleet_run_file "$tid" "$workspace")
  for f in "$run_file" "${run_file%-run.json}"-*-run.json; do
    { [ -e "$f" ] || [ -L "$f" ]; } && return 1
  done
  # An entry of the ticket (valid JSON lines only, as _queue_has_ticket); a
  # queue file that is there and cannot be read is a no.
  if [ -e "$queue_file" ]; then
    [ -f "$queue_file" ] && [ -r "$queue_file" ] || return 1
    [ -n "$(jq -R -r --arg t "$tid" 'fromjson? | objects | select(.tid == $t) | .tid' "$queue_file" 2>/dev/null)" ] &&
      return 1
  fi
  # A worker that runs: a whole-ticket worker (`ticket-auto <TID>`, the
  # pattern of _fleet_tid_live) or a phase worker, whose prompt is
  # `<skill> <TID> ...` (`ticket-appraise <TID>`, phase_dispatch.py).
  if command -v pgrep >/dev/null 2>&1 &&
    pgrep -f "ticket-[a-z-]+ ${tid}([^0-9A-Za-z_-]|$)" >/dev/null 2>&1; then
    return 1
  fi
  if fleet_two_user && fleet_worker_alive "$tid"; then return 1; fi
  return 0
}

# The directory for files only fleetd and its own scripts write.
# Usage: _fleet_control_dir [workspace]
_fleet_control_dir() {
  local state
  state=$(_fleet_state_dir_before "$@")
  _fleet_control_dir_or "$state"
}

# 0 when <rc>, of a manifest field read, means control was refused the
# manifest in a two-user deployment (manifest_refused, the pipeline's
# manifest-read.sh). The field is then unknown, not absent. A pipeline from
# before that function never refuses.
# Usage: _fleet_manifest_refused <rc>
_fleet_manifest_refused() {
  [ "${1:-0}" -eq 2 ] && declare -f manifest_refused >/dev/null 2>&1 && manifest_refused "$1"
}

# The directory a ticket's worker and fleetd hand files through: today's
# state directory, or <exchange root>/<tid> when the layout is split.
# Usage: _fleet_exchange_dir <tid> [workspace]
# rc 1 and a stderr line, with nothing on stdout, when the layout is split and
# a setting is missing or not absolute.
_fleet_exchange_dir() {
  local tid="$1" workspace="${2:-./logs}" dir
  if _fleet_control_state_live && [ -n "${FLEET_CONTROL_STATE_DIR:-}" ]; then
    _fleet_control_dir_or "" >/dev/null || return 1
    case "${FLEET_WORKER_EXCHANGE_DIR:-}" in
    /*) ;;
    "")
      echo "fleet-config: FLEET_WORKER_EXCHANGE_DIR is not set; it is required when FLEET_CONTROL_STATE_DIR is set" >&2
      return 1
      ;;
    *)
      echo "fleet-config: FLEET_WORKER_EXCHANGE_DIR is not an absolute path" >&2
      return 1
      ;;
    esac
    dir="$FLEET_WORKER_EXCHANGE_DIR"
    while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
    case "$tid" in
    "" | . | .. | */*)
      echo "fleet-config: not a ticket id for an exchange directory" >&2
      return 1
      ;;
    esac
    printf '%s/%s\n' "$dir" "$tid"
    return 0
  fi
  _fleet_state_dir_before "$workspace"
}

# ── State path constructors ─────────────────────────────────────────────────────
# Every consumer that reads or writes fleet state (stop-files, queue, registry,
# fence markers) MUST derive paths through these functions. Independent path
# derivation duplicates the resolution rule — that is how the same bug recurs.
#
# All constructors accept an optional workspace argument forwarded to
# _fleet_state_dir. The caller's responsibility is to pass a consistent workspace;
# the resolver's responsibility is to derive a consistent directory from it.

# Stop-file paths — written by fleet-intervene.sh (kill), watched by spawn-helper.sh (worker).
# Usage: _fleet_stop_file <tid> <type> [workspace]
#   type: pinger | watchdog
_fleet_stop_file() {
  local tid="$1" type="$2" workspace="${3:-./logs}" dir
  dir=$(_fleet_exchange_dir "$tid" "$workspace") || return 1
  if _fleet_control_state_live && [ -n "${FLEET_CONTROL_STATE_DIR:-}" ]; then
    echo "${dir}/${type}-stop"
  else
    echo "${dir}/ticket-auto-${tid}-${type}-stop"
  fi
}

# Spawn queue path — written by fleet-dispatch.sh, consumed by fleet-monitor.sh.
# Usage: _fleet_queue_file [workspace]
_fleet_queue_file() {
  local workspace="${1:-./logs}"
  local instance_id="${FLEET_INSTANCE_ID:-default}"
  echo "$(_fleet_state_dir "$workspace")/fleet-${instance_id}-spawn-queue.jsonl"
}

# One number from a cap file, or rc 1. The rule of ticket_cap.py's _read: a
# regular file, no link, at most 16 bytes, one whole number from 1 to 99.
# Usage: _fleet_cap_file_number <file>
_fleet_cap_file_number() {
  local file="$1" size text
  [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  size=$(wc -c <"$file" 2>/dev/null) || return 1
  [ "$size" -le 16 ] || return 1
  text=$(tr '\0' 'x' <"$file" 2>/dev/null) || return 1
  [[ "$text" =~ ^[1-9][0-9]?$ ]] || return 1
  printf '%s\n' "$text"
}

# How many tickets may be worked at once now, as fleetd answers it
# (fleetd/ticket_cap.py): the cap file, else the last good number fleetd
# kept, else FLEET_MAX_CONCURRENT.
# Usage: fleet_ticket_cap [workspace]
fleet_ticket_cap() {
  local dir
  dir=$(_fleet_state_dir "${1:-./logs}")
  _fleet_cap_file_number "$dir/fleetd-ticket-cap" ||
    _fleet_cap_file_number "$dir/fleetd-ticket-cap.last" ||
    printf '%s\n' "${FLEET_MAX_CONCURRENT:-3}"
}

# Queue lock file path — serializes queue read+write across dispatch and monitor.
# Usage: _fleet_queue_lock [workspace]
_fleet_queue_lock() {
  local workspace="${1:-./logs}"
  echo "$(_fleet_queue_file "$workspace").lock"
}

# Run registry path — written at spawn (monitor/daemon), read at kill/restart.
# Usage: _fleet_run_file <tid> [workspace]
_fleet_run_file() {
  local tid="$1" workspace="${2:-./logs}"
  echo "$(_fleet_state_dir "$workspace")/${tid}-run.json"
}

# Epic stop-file path — gates every dispatch trigger path for that epic until
# an explicit resume clears it (fleet-epic-stop). Distinct from the worker
# stop-file constructor above (that one is for pinger/watchdog stop files).
# Usage: _fleet_epic_stop_file <workspace> <epic_id>
_fleet_epic_stop_file() {
  local workspace="$1" epic_id="$2"
  echo "$(_fleet_state_dir "$workspace")/stop-${epic_id}.json"
}

# Fence marker path — written at kill, read by flow.sh pre-mutation guard.
# Usage: _fleet_fence_file <tid> [workspace]
_fleet_fence_file() {
  local tid="$1" workspace="${2:-./logs}"
  echo "$(_fleet_state_dir "$workspace")/${tid}-fence"
}

# ── Local epic enumeration (tracker-planner-and-fallback-cutover, D2) ───────────
# fleet_local_epics — the one implementation of "which epics does this fleet
# know about locally", extracted from _fleet_scan_initiative_dispatch's
# former inline scan so D-11, D-12 and D-18 all read the same population
# instead of each re-deriving it (three independent copies is how the
# _get_initiative_labels class of bug happens — see design.md D2).
#
# Reads $REPOS_ROOT/.ticket-auto/initiatives/{EPIC}/epic/manifest.json for
# every epic, filters to dispatch == true, and skips any initiative
# directory whose name begins with `_` (the `_adhoc` reservation from
# tracker-approval-by-script) — a reserved initiative is never a
# dispatchable epic regardless of its manifest content.
#
# Usage: fleet_local_epics
# Prints one dispatch-eligible epic id per line on stdout.
# Exit 0 — at least one epic manifest exists locally; zero printed lines is
#          a normal, valid outcome (every known epic has dispatch: false).
# Exit 1 — REPOS_ROOT resolves but no epic manifests exist under it at all.
#          Callers use this to distinguish "the manifest era has nothing to
#          say yet" (fall back to a live query) from "it said nothing for
#          this epic" (exit 0, no output — trust it).
# Exit 3 — REPOS_ROOT unset, or manifest-read.sh's get_epic_manifest_field
#          could not be sourced.
fleet_local_epics() {
  if ! declare -f get_epic_manifest_field >/dev/null 2>&1; then
    local _fle_dir
    _fle_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local _fle_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _fle_lib=$(fleet_script_root_lib manifest-read.sh); then source "$_fle_lib/manifest-read.sh"; fi
    else
      for _fle_lib in "${_fle_dir}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        [ -f "$_fle_lib/manifest-read.sh" ] && source "$_fle_lib/manifest-read.sh" && break
      done
    fi
  fi
  declare -f get_epic_manifest_field >/dev/null 2>&1 || return 3

  local _repos_root="${REPOS_ROOT:-}"
  [ -n "$_repos_root" ] || return 3
  [ -d "$_repos_root/.ticket-auto/initiatives" ] || return 1

  local _epic_manifests
  _epic_manifests=$(find "$_repos_root/.ticket-auto/initiatives" -mindepth 3 -maxdepth 3 \
    -path '*/epic/manifest.json' 2>/dev/null)
  [ -n "$_epic_manifests" ] || return 1

  local _manifest_path epic_id
  while IFS= read -r _manifest_path; do
    [ -z "$_manifest_path" ] && continue
    # .../.ticket-auto/initiatives/{EPIC}/epic/manifest.json
    epic_id=$(basename "$(dirname "$(dirname "$_manifest_path")")")
    [ -z "$epic_id" ] && continue
    case "$epic_id" in
    _*) continue ;;
    esac
    [ "$(get_epic_manifest_field "$epic_id" dispatch 2>/dev/null)" = "true" ] || continue
    echo "$epic_id"
  done <<<"$_epic_manifests"
  return 0
}
