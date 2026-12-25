#!/usr/bin/env bash
# Fleet detection engine — parses pipeline and heartbeat logs to detect
# anomalies across all active pipelines. Each detector returns a severity code:
#   0 = ok (OBSERVE, log only)
#   1 = WARN (alert, no destructive action)
#   2 = KILL (stop background processes)
#   3 = KILL+RESTART (kill + respawn fresh pipeline)
#   4 = KILL severity but degraded to WARN (e.g., gate-stop non-retryable)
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
    wz_view_end() { :; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# Source config for threshold defaults (but allow override via env)
_CONFIG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$_CONFIG_DIR/fleet-config.sh" ]; then
  source "$_CONFIG_DIR/fleet-config.sh"
fi

# Read-only access to the fleet state store. Every engine below prefers store
# rows to re-parsing the pipeline log, and falls back to the file when there is
# no store — which is the normal state on a host running the pipeline manually.
if [ -f "$_CONFIG_DIR/fleet-store.sh" ]; then
  source "$_CONFIG_DIR/fleet-store.sh"
fi

# ── Helpers ──────────────────────────────────────────────────────────────────────

# Trailing pipeline-log META subtypes that never count as a new pipeline
# state when found at the tail — pure bookkeeping/observability annotations
# written after a run has already finished, with no routing meaning of
# their own. GitHub #314: fleet-controller's own orphan-reconciliation
# appends `META|fleet-restart|...` to a completed ticket's log (e.g. after a
# week of no heartbeat, misread as an orphan signal on an already-shipped
# run); `_last_effective_line` previously
# skipped only `worker-exit`, so that restart marker became the new
# "effective last line" and `fleet_ticket_terminal_state` re-classified a
# fully-completed ticket as `incomplete` — restart-eligible forever after.
# Deliberately conservative: anything NOT on this list (a genuine new
# phase/gate line, or a fresh run's own preamble writes such as
# autonomy/branch-context/title/run-id/version) still counts, because those
# mean a real new run happened. Keep in sync with
# ticket-auto-pipeline/skills/ticket-detect-resume/detect-resume.sh's
# `_DONE_TRAILING_META_ALLOWLIST` and fleetd/supervisor.py's
# `_HARMLESS_TRAILING_META_STEPS` — three independent implementations of the
# same rule that must not drift apart.
_HARMLESS_TRAILING_META_STEPS='^(worker-exit|fleet-restart|fleet-intervention|manual-merge|pr-merged|schema|migration|tokens|cache-tokens)$'

# ── Pipeline-log input source ────────────────────────────────────────────────────
# The one seam through which every pipeline-log-driven engine reads. When the
# fleet state store is available the lines come from `log_events`, parsed once at
# ingest; otherwise they come from the file, exactly as before.
#
# Deliberately a single seam rather than a store-backed variant of each engine:
# two code paths per detector would double the surface that has to be kept in
# agreement, and the parity requirement — same findings, same severities — is
# only cheap to assert when the filtering logic is literally the same code.

# True when the ticket's pipeline log is one this side does not read: a
# symbolic link (a dangling one too) or anything that is not a regular file
# (fleet_log_refused, fleet-log-dir.sh). Such a log is "no decision": every
# detector answers 0 for it, fleet_detect_all lists it under `log_unreadable`
# and nothing is killed or restarted because of it. With no wz_guard loaded
# fleet_log_refused makes the same check itself, so the answer is the same.
# Usage: _pipeline_log_refused <tid> [workspace]
_pipeline_log_refused() {
  declare -f fleet_log_refused >/dev/null 2>&1 || return 1
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  fleet_log_refused "${workspace}/${tid}-pipeline.log"
}

# Emits `lineno:line`, the shape `grep -n` produces.
# Usage: _pipeline_rows <tid> [workspace]
_pipeline_rows() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"

  # A refused log gives no rows from either source: the store's rows of it
  # are not a decision input either.
  _pipeline_log_refused "$tid" "$workspace" && return 1

  if declare -f fleet_store_pipeline_rows >/dev/null 2>&1 &&
    declare -f fleet_store_ready >/dev/null 2>&1 &&
    fleet_store_ready "$workspace"; then
    local rows
    rows=$(fleet_store_pipeline_rows "$tid" "$workspace" 2>/dev/null || true)
    if [ -n "$rows" ]; then
      printf '%s\n' "$rows"
      return 0
    fi
  fi

  local log_file="${workspace}/${tid}-pipeline.log"
  wz_view "$log_file" && [ -f "$log_file" ] || return 1
  command grep -n '' "$_WZ_PATH" 2>/dev/null || true
}

# Emits the lines without their numbers.
# Usage: _pipeline_lines <tid> [workspace]
_pipeline_lines() {
  _pipeline_rows "$1" "${2:-}" | command sed 's/^[0-9]*://'
}

# True when this ticket has any pipeline history at all — the store-aware
# replacement for `[ -f "$log_file" ]`.
# Usage: _pipeline_has_history <tid> [workspace]
_pipeline_has_history() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  _pipeline_log_refused "$tid" "$workspace" && return 1
  [ -f "${workspace}/${tid}-pipeline.log" ] && return 0
  local first
  first=$(_pipeline_rows "$tid" "$workspace" | head -1)
  [ -n "$first" ]
}

# Age in seconds of the ticket's last pipeline entry; 999999 when there is none,
# matching _last_entry_age_secs.
# Usage: _pipeline_last_age_secs <tid> [workspace]
_pipeline_last_age_secs() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local last_iso
  last_iso=$(_pipeline_lines "$tid" "$workspace" | tail -1 | awk -F'|' '{print $1}')
  if [ -z "$last_iso" ]; then
    echo "999999"
    return
  fi
  local last_epoch now_epoch
  last_epoch=$(date -d "$last_iso" +%s 2>/dev/null || echo "0")
  now_epoch=$(date -u +%s)
  echo $((now_epoch - last_epoch))
}

# Get the age of the last log entry in seconds. Returns 999999 if no entries
# (also for a file control was refused; a detector asks wz_view first).
# Arg: log_file
_last_entry_age_secs() {
  local file="$1"
  if ! wz_view "$file" || [ ! -f "$file" ] || [ ! -s "$file" ]; then
    echo "999999"
    return
  fi
  local last_iso
  last_iso=$(tail -1 "$_WZ_PATH" | awk -F'|' '{print $1}')
  local last_epoch now_epoch
  last_epoch=$(date -d "$last_iso" +%s 2>/dev/null || echo "0")
  now_epoch=$(date -u +%s)
  echo $((now_epoch - last_epoch))
}

# Count occurrences of a pattern in a file. Returns 0 if file missing.
# Arg: file, grep_pattern
_count_in_file() {
  local file="$1"
  local pattern="$2"
  if ! wz_view "$file" || [ ! -f "$file" ]; then
    echo "0"
    return
  fi
  command grep -c "$pattern" "$_WZ_PATH" 2>/dev/null || true
}

# Extract a field from the last line of a file using awk -F'|'.
# Use awk (not cut -f5) to avoid truncation of pipe-containing message fields.
# Arg: file, field_index (must be 1-4; fields 5+ contain embedded pipes)
_last_field() {
  local file="$1"
  local idx="$2"
  if ! wz_view "$file" || [ ! -f "$file" ] || [ ! -s "$file" ]; then
    echo ""
    return
  fi
  # Safety assertion: fields 5+ may contain pipe characters.
  # Use _last_msg to join fields 5 through NF instead.
  if [ "$idx" -ge 5 ]; then
    echo "_last_field: idx=${idx} would truncate pipe-containing fields; use _last_msg for field 5+" >&2
    return 1
  fi
  tail -1 "$_WZ_PATH" | awk -F'|' -v n="$idx" '{print $n}'
}

# Extract message field (field 5+) from the last line of a file.
# Unlike cut -f5 (which silently truncates at the first pipe in the message),
# this joins fields 5 through NF with pipe delimiters, preserving full message
# content even when the MSG field contains pipe characters.
# Arg: file
_last_msg() {
  local file="$1"
  if ! wz_view "$file" || [ ! -f "$file" ] || [ ! -s "$file" ]; then
    echo ""
    return
  fi
  tail -1 "$_WZ_PATH" | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i<NF?"|":"")}'
}

# Emits the log's last line, skipping any trailing run of harmless
# bookkeeping-only META entries (see `_HARMLESS_TRAILING_META_STEPS` above —
# worker-exit, fleet-restart, fleet-intervention, manual-merge, pr-merged, schema/migration,
# tokens/cache-tokens). fleetd's reap path appends `META|worker-exit|...`
# after a worker's own generation exits (fleet-controller/CLAUDE.md "Worker
# exit records"), and fleet-controller's own orphan-reconciliation appends
# `META|fleet-restart|...` (GitHub #314) — both are annotations of the exit
# or of a restart decision, not a new pipeline state — so a genuinely
# completed pipeline's log can end with one of these as its literal last
# line long after it actually finished. Any classifier that took the raw
# last line here would misclassify an already-terminal pipeline as
# incomplete on the very next call (e.g. a stale queue-consume check would
# stop skipping re-spawn of a finished ticket, or orphan-reconciliation
# would restart a shipped ticket every time it re-scans). Arg: file
_last_effective_line() {
  local file="$1"
  # rc 1: the log is refused, which is not "no line".
  wz_view "$file" || return 1
  local file_view="$_WZ_PATH"
  if [ ! -f "$file_view" ] || [ ! -s "$file_view" ]; then
    echo ""
    return
  fi
  # awk stops at the first line it wants, so with pipefail a large log ends
  # `tac` with SIGPIPE (141). That is an answer, not a refusal: rc 0.
  tac "$file_view" | awk -F'|' -v allow="$_HARMLESS_TRAILING_META_STEPS" '$3 !~ allow {print; exit}' || true
}

# Lines that, written after an outcome line, mean that outcome no longer
# decides (GitHub #1089): a new run (`META|run-id`, written by
# run-identity.sh at every run start, or a line of a pipeline phase), or a
# later marker the terminal classifier already reads (gate-held, gate-stop,
# dead-letter). Any other line after an outcome — tokens, model,
# verifier-result, trigger-def, log notes, MAINTENANCE steps — is
# bookkeeping of a finished run and leaves the outcome in force. Mirrored
# by fleetd/supervisor.py's `_POST_OUTCOME_RUN_PHASES` /
# `_POST_OUTCOME_DECISIVE_META`; change both together.
_POST_OUTCOME_RUN_PHASES='^(APPRAISE|EXEC|GATE|IMPLEMENT|VERIFY|PR-REVIEW)$'
_POST_OUTCOME_DECISIVE_META='^(run-id|gate-held|gate-stop|dead-letter)$'

# A ticket opened again after a `completed` outcome, before its new run wrote
# `META|run-id`: a person's start that fleetd took (ticket-start), a reset of
# the verify attempts, a new question to a person (human-hold), or the
# `trigger-def` line of any trigger but the two that close a finished ticket
# (uat-pass, merge-observed), for example uat-fail or re-claim. The same
# shapes end "done" in the pipeline's detect-resume.sh
# (`_DONE_TRAILING_ALLOWED`). They count after a `completed` outcome only: a
# `needs-info` trigger and a human-hold record follow every `held: human`
# outcome and leave that hold in force. Read by the terminal classifier
# (_terminal_decision_line) only; the detectors (_pipeline_decision_line)
# pass no `reopen` and read such a ticket as before. fleetd/supervisor.py's
# `_TerminalDecisionScan` does not have this rule yet.
_POST_COMPLETED_REOPEN_META='^(ticket-start|verify-attempts-reset|human-hold)$'
_POST_COMPLETED_CLOSING_TRIGGERS='^(uat-pass|merge-observed)(:|$)'

# The one awk program of that rule, for a file (_terminal_decision_line) and
# for the detectors' row source (_pipeline_decision_line).
# shellcheck disable=SC2016
_TERMINAL_DECISION_AWK='
    $0 == "" { next }
    $3 !~ allow { eff = $0 }
    $3 == "outcome" { out = $0; cancelled = 0; fin = ($5 ~ /^completed/); next }
    out != "" && ($2 ~ runph || ($2 == "META" && $3 ~ dec)) { cancelled = 1 }
    out != "" && fin && reopen != "" && $2 == "META" && ($3 ~ reopen || ($3 == "trigger-def" && $5 !~ closing)) { cancelled = 1 }
    END { if (out != "" && !cancelled) print out; else print eff }
  '

# _terminal_decision_line <file>
# The line the terminal classifier (fleet_ticket_terminal_state) decides on:
# the log's last outcome line when nothing in `_POST_OUTCOME_*` follows it,
# else the effective last line (_last_effective_line's rule). One pass over
# the file. rc 1: the log is refused. Empty output: missing or empty log.
_terminal_decision_line() {
  local file="$1"
  wz_view "$file" || return 1
  local file_view="$_WZ_PATH"
  if [ ! -f "$file_view" ] || [ ! -s "$file_view" ]; then
    echo ""
    return
  fi
  awk -F'|' -v allow="$_HARMLESS_TRAILING_META_STEPS" \
    -v runph="$_POST_OUTCOME_RUN_PHASES" -v dec="$_POST_OUTCOME_DECISIVE_META" \
    -v reopen="$_POST_COMPLETED_REOPEN_META" -v closing="$_POST_COMPLETED_CLOSING_TRIGGERS" \
    "$_TERMINAL_DECISION_AWK" "$file_view"
}

# ── Outcome classification ──────────────────────────────────────────────────
# Pipeline-finalize.sh's tail-check guarantee means only the log's LAST line
# needs inspecting — a stale "held:"/"stopped:" outcome earlier in a
# crash-resumed log must never override a later, real resolution. "Last
# line" skips any trailing harmless bookkeeping-only META entries for the
# same reason _last_effective_line does — fleetd/fleet-controller append
# those after reap or restart decisions, and they are annotations, not a
# new pipeline state.
#
# The finished, held and needs-attention checks decide on
# _pipeline_decision_line: the last outcome line unless a new run or a later
# gate-held, gate-stop or dead-letter marker follows it, the rule of
# fleet_ticket_terminal_state (GitHub #1089). A finished or held run writes
# bookkeeping after its outcome (model, verifier-result, trigger-def,
# MAINTENANCE steps); read by the raw last line it counted as a running
# pipeline, and detect_abandoned asked for a kill of a finished ticket.

# Emits the line the outcome checks decide on (_terminal_decision_line's
# rule over the detectors' row source), or nothing with no history.
# Usage: _pipeline_decision_line <tid> [workspace]
_pipeline_decision_line() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  _pipeline_lines "$tid" "$workspace" |
    awk -F'|' -v allow="$_HARMLESS_TRAILING_META_STEPS" \
      -v runph="$_POST_OUTCOME_RUN_PHASES" -v dec="$_POST_OUTCOME_DECISIVE_META" \
      "$_TERMINAL_DECISION_AWK"
}

# Emits the message of the outcome that decides, or nothing when the
# decision line is not an outcome entry (including "no history at all").
# Usage: _pipeline_last_outcome_msg <tid> [workspace]
_pipeline_last_outcome_msg() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local last
  last=$(_pipeline_decision_line "$tid" "$workspace")
  [ -z "$last" ] && return
  local step
  step=$(echo "$last" | awk -F'|' '{print $3}')
  [ "$step" = "outcome" ] || return
  echo "$last" | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i<NF?"|":"")}'
}

# True only for a genuinely finished pipeline — completed, stopped
# (gate-stop/exhausted/exit/fleet-kill), or dead-lettered. False for a held
# ticket, which is waiting on a human, not the pipeline, and must stay
# visible to the sweep. A raw `META|outcome|` grep treated "held: gate" the
# same as "completed: STEP_6" and exempted every held ticket from all 11
# detectors — one sat unanswered for 160h with no alert.
# Usage: _pipeline_genuinely_terminal <tid> [workspace]
_pipeline_genuinely_terminal() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local last_step
  last_step=$(_pipeline_decision_line "$tid" "$workspace" | awk -F'|' '{print $3}')
  [ "$last_step" = "dead-letter" ] && return 0
  local msg
  msg=$(_pipeline_last_outcome_msg "$tid" "$workspace")
  [ -z "$msg" ] && return 1
  case "$msg" in
  "held: "*) return 1 ;;
  *) return 0 ;;
  esac
}

# PO-5: a genuinely terminal pipeline that did NOT complete — gate-stopped,
# exhausted, exited non-zero, fleet-killed, or dead-lettered — needs a
# person, yet fleet_detect_all skips it like a finished one. This emits one
# compact JSON object describing it (kind, reason, age, next step) so the
# dashboard and report can list it under "Needs attention". Emits nothing
# for a completed pipeline, a held one, or one still running.
# Usage: _pipeline_attention_entry <tid> [workspace]
_pipeline_attention_entry() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local last
  last=$(_pipeline_decision_line "$tid" "$workspace")
  [ -z "$last" ] && return 0
  local ts step msg kind reason hint
  ts=$(echo "$last" | awk -F'|' '{print $1}')
  step=$(echo "$last" | awk -F'|' '{print $3}')
  msg=$(echo "$last" | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i<NF?"|":"")}')
  if [ "$step" = "dead-letter" ]; then
    kind="dead-letter"
    reason="${msg#reason=}"
    hint="inspect the log, then requeue with fleet_requeue_dead_letter ${tid}"
  elif [ "$step" = "outcome" ]; then
    case "$msg" in
    "stopped: "*)
      kind="stopped"
      reason="${msg#stopped: }"
      hint="fix the cause, then re-run /ticket-auto ${tid} or /fleet-controller dispatch <epic>"
      ;;
    *) return 0 ;;
    esac
  else
    return 0
  fi
  local age_secs=0 last_epoch
  last_epoch=$(date -d "$ts" +%s 2>/dev/null || echo "")
  [ -n "$last_epoch" ] && age_secs=$(($(date -u +%s) - last_epoch))
  jq -nc \
    --arg tid "$tid" \
    --arg kind "$kind" \
    --arg reason "${reason:-unknown}" \
    --arg since "$ts" \
    --argjson age_secs "$age_secs" \
    --arg hint "$hint" \
    '{tid: $tid, kind: $kind, reason: $reason, since: $since, age_secs: $age_secs, hint: $hint}'
}

# _fleet_holds_in_store: 0 when fleetd's store is where a hold may be seen
# and the reader is loaded: a managed deployment, or phase dispatch on.
_fleet_holds_in_store() {
  declare -f fleet_held_snapshot >/dev/null 2>&1 || return 1
  [ "${FLEET_PHASE_DISPATCH_ENABLE:-false}" = "true" ] && return 0
  declare -f fleet_managed >/dev/null 2>&1 && fleet_managed
}

# True when the ticket's last outcome is a hold — waiting on a human, not
# terminal, but not "active" in the ordinary sense either: the router has
# already exited cleanly, so the 10 process-liveness detectors (stalls,
# zombies, loops, ...) would false-positive against it within minutes (no
# heartbeat, no open bracket — that IS what a clean hold looks like). Only
# detect_abandoned's held-aware branch should run for these.
#
# Managed deployments: fleetd holds a ticket in its store and writes no log
# line for a hold of the kind `decision`, so the store is asked as well. Under
# phase dispatch (FLEET_PHASE_DISPATCH_ENABLE=true), managed or not, fleetd
# parks a gate hold in its store and no router writes a `held:` outcome line,
# so the store is asked there too. Nowhere else: the default reads no store.
# One that gives no answer holds nothing.
# Usage: _pipeline_is_held <tid> [workspace]
_pipeline_is_held() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local msg
  msg=$(_pipeline_last_outcome_msg "$tid" "$workspace")
  case "$msg" in
  "held: "*) return 0 ;;
  esac
  _fleet_holds_in_store || return 1
  case "${_FLEET_HELD:-$(fleet_held_snapshot "$workspace")}" in
  *"|${tid}|"*) return 0 ;;
  esac
  return 1
}

# fleet_queued_snapshot [workspace]: `|T-1@<timestamp>|T-2@|`, every ticket
# with an entry in fleetd's spawn queue and the entry's `timestamp` (empty
# when it has none), `|` for none. An entry with `wait_for_blockers: true`
# has `@wait` after its timestamp (`|T-3@<timestamp>@wait|`): fleetd holds it
# until the tickets it waits for are done (dispatch-faults-everywhere B1). Read only: the queue file is never
# written and its lock file is never created. The read waits for the
# writers' sidecar lock (`{queue}.lock`, taken by fleet-dispatch.sh, the
# dashboard and fleetd's queue rewrite) as a shared lock, at most 2 seconds.
# A queue this side does not read is `|`, "nothing queued", so the detectors
# judge the ticket as before: a queue file or lock file that is a link or
# not a regular file, one this process cannot read, a queue file over
# FLEET_LOG_READ_LIMIT_MB. A queue that may hold entries but was not read
# this time, a lock not had in time or a jq failure, is `unknown`: the
# detectors then give no ticket more than a WARN for this scan
# (_pipeline_queue_unknown), so a busy lock never brings back the kill of a
# ticket that only waits. With no `flock` the file is read without the lock,
# as fleetd's own `_read_queue_entries` reads it. Lines
# that are not JSON objects, and ids that are not ticket ids, are skipped,
# as fleetd's own parse skips them (`_parse_queue_with_malformed`). A caller
# that asks for many tickets puts it in _FLEET_QUEUED first.
fleet_queued_snapshot() {
  local workspace="${1:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local queue lock rows
  declare -f _fleet_queue_file >/dev/null 2>&1 || {
    echo "|"
    return 0
  }
  queue=$(_fleet_queue_file "$workspace" 2>/dev/null) || queue=""
  lock="${queue}.lock"
  if [ -z "$queue" ] || [ -L "$queue" ] || [ ! -f "$queue" ] || [ ! -r "$queue" ] ||
    [ -L "$lock" ] || { [ -e "$lock" ] && { [ ! -f "$lock" ] || [ ! -r "$lock" ]; }; }; then
    echo "|"
    return 0
  fi
  if declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$queue"; then
    echo "|"
    return 0
  fi
  if [ -e "$lock" ] && command -v flock >/dev/null 2>&1; then
    rows=$( (flock -s -w 2 9 || exit 3 && _fleet_queue_rows "$queue") 9<"$lock" 2>/dev/null) || rows=unknown
  else
    rows=$(_fleet_queue_rows "$queue" 2>/dev/null) || rows=unknown
  fi
  if [ "$rows" = unknown ]; then
    echo unknown
    return 0
  fi
  local out="|" row tid ts waits
  while IFS= read -r row; do
    tid="${row%%@*}"
    [[ "$tid" =~ ^[A-Za-z0-9_-]+$ ]] || continue
    # Only the characters of an ISO time: a `|` in it would split the list.
    ts="${row#*@}"
    waits="${ts##*@}"
    ts="${ts%@*}"
    [[ "$ts" =~ ^[0-9TZ:.+-]*$ ]] || ts=""
    out="${out}${tid}@${ts}${waits:+@wait}|"
  done <<<"$rows"
  echo "$out"
}

# _fleet_queue_rows <queue file>: `<tid>@<timestamp>@<w>` per entry, JSON
# objects with a text `tid` only; `<w>` is `w` for an entry with
# `wait_for_blockers: true`, else empty.
_fleet_queue_rows() {
  jq -R -r 'fromjson? | objects | select((.tid | type) == "string")
    | "\(.tid)@\(.timestamp // "" | tostring)@\(if .wait_for_blockers == true then "w" else "" end)"' "$1"
}

# _pipeline_worker_may_run <tid> [workspace]: 0 when a worker of the ticket
# runs or may run, so a queue entry says nothing about it. Two users: the
# spawner's answer, where no answer counts as running (fleet_worker_alive).
# One user: a /ticket-auto process for the ticket (the pgrep pattern of
# fleet-reconcile.sh's _fleet_tid_live), or a run record of fleetd's whose
# pid is alive (`<tid>-run.json`, `<tid>-<phase>-run.json`). A reused pid
# counts as running: doubt keeps the ordinary detectors.
_pipeline_worker_may_run() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if declare -f fleet_two_user >/dev/null 2>&1 && fleet_two_user; then
    declare -f fleet_worker_alive >/dev/null 2>&1 || return 0
    fleet_worker_alive "$tid"
    return
  fi
  if command -v pgrep >/dev/null 2>&1 &&
    pgrep -f "ticket-auto ${tid}([^0-9]|$)" >/dev/null 2>&1; then
    return 0
  fi
  local dir file pid
  if declare -f _fleet_state_dir >/dev/null 2>&1; then
    dir=$(_fleet_state_dir "$workspace" 2>/dev/null) || dir="$workspace"
  else
    dir="${FLEET_STATE_DIR:-$workspace}"
  fi
  for file in "$dir/$tid"-run.json "$dir/$tid"-*-run.json; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    pid=$(jq -r '.pid // empty' "$file" 2>/dev/null) || continue
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
    kill -0 "$pid" 2>/dev/null && return 0
  done
  return 1
}

# _pipeline_queued_since <tid> [workspace]: 0 when the ticket waits in
# fleetd's spawn queue and no worker of it runs or may run; prints the
# entry's timestamp (empty when it has none), followed by `@wait` for an
# entry with `wait_for_blockers: true`. Such a ticket is waiting for a
# slot, not stalled and not abandoned: its log is old and nothing writes a
# heartbeat until it starts. A ticket that is not queued, whose queue is
# refused, or whose worker may run, is 1 and judged as before. 2 when the
# queue was not read this time (`unknown`: its lock was busy, or the read
# failed) and no worker of the ticket runs or may run: the caller gives the
# ticket at most a WARN for this scan. A ticket whose worker runs or may run
# gets its ordinary judgment even then, so whoever holds the lock (with one
# user, a worker can) cannot hide a hung worker.
_pipeline_queued_since() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local queued="${_FLEET_QUEUED:-$(fleet_queued_snapshot "$workspace")}"
  case "$queued" in
  unknown | *"|${tid}@"*) ;;
  *) return 1 ;;
  esac
  _pipeline_worker_may_run "$tid" "$workspace" && return 1
  [ "$queued" != unknown ] || return 2
  local rest="${queued#*"|${tid}@"}"
  echo "${rest%%|*}"
  return 0
}

# ── Detection functions ─────────────────────────────────────────────────────────
# Each takes (tid, workspace_dir) and prints severity to stdout.
# workspace_dir is optional — defaults to FLEET_PIPELINE_LOG_DIR, then ./logs.

# 1. Phase failure detection
detect_phase_failures() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  if ! _pipeline_has_history "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local severity=0
  local lines
  lines=$(_pipeline_lines "$tid" "$workspace")

  # Only the current run counts: the lines from the last `META|run-id` on
  # (run-identity.sh writes one when a run starts after a closed one). A
  # gate-stop or a fail line of an earlier run that a person resumed is
  # history, not a failure of this run. A log with no run-id line is read
  # whole.
  local run_start
  run_start=$(printf '%s\n' "$lines" | command grep -n '|META|run-id|info|' 2>/dev/null | tail -1 | cut -d: -f1 || true)
  if [ -n "$run_start" ]; then
    lines=$(printf '%s\n' "$lines" | tail -n +"$run_start")
  fi

  # Check for gate-stop codes first (separate classification)
  local gate_stop
  gate_stop=$(printf '%s\n' "$lines" | command grep '|META|gate-stop|fail|' 2>/dev/null | tail -1 || true)

  if [ -n "$gate_stop" ]; then
    local code
    code=$(echo "$gate_stop" | awk -F'|' '{print $5}')
    case "$code" in
    PR_REVIEW_VERDICT_UNPARSEABLE)
      echo "3" # agent flaked, retryable
      return
      ;;
    *)
      echo "1" # human must resolve
      return
      ;;
    esac
  fi

  # Check for general phase failures (non-MAINTENANCE, non-META)
  local phase_failures
  phase_failures=$(printf '%s\n' "$lines" | command grep -v '|MAINTENANCE|' | command grep -v '|META|' | command grep -c '|fail|' 2>/dev/null || true)

  if [ "$phase_failures" -gt 0 ]; then
    # First occurrence → WARN
    severity=1
  fi

  echo "$severity"
}

# ── Spawn-bracket state ──────────────────────────────────────────────────────────
# A bracket is "open" when the last |waiting| line in the pipeline log has no
# done/fail/skip terminal after it — i.e. the router has launched an agent and
# has not yet recorded its return. Scoped to lines *after* the waiting entry so
# a terminal from an earlier cycle of the same phase/step cannot mask it (the
# same position-scoping detect_zombies uses).
# Returns 0 (true) when a bracket is open.
# Prints `lineno|iso|phase|step` for the currently open spawn bracket and
# returns 0; returns 1 when no bracket is open. _spawn_bracket_open is the
# boolean form. Both callers need the same scan, and the runaway-call counter
# additionally needs the bracket's start timestamp to scope its count — one
# function so the two can never disagree about which bracket is open.
_spawn_bracket_info() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local rows
  rows=$(_pipeline_rows "$tid" "$workspace") || return 1
  [ -n "$rows" ] || return 1

  local last_waiting
  last_waiting=$(printf '%s\n' "$rows" | command grep '|waiting|' | tail -1 || true)
  [ -z "$last_waiting" ] && return 1

  local lineno="${last_waiting%%:*}"
  local line="${last_waiting#*:}"
  local iso phase step
  iso=$(echo "$line" | awk -F'|' '{print $1}')
  phase=$(echo "$line" | awk -F'|' '{print $2}')
  step=$(echo "$line" | awk -F'|' '{print $3}')

  # Scoped to rows *after* the waiting entry by line number rather than by
  # `tail -n +N`: with the store the row set can be a suffix of the file (old
  # projection rows pruned), and only the recorded line number is stable.
  local has_terminal
  has_terminal=$(printf '%s\n' "$rows" | awk -F: -v n="$lineno" '$1 > n' | command sed 's/^[0-9]*://' | command grep -E -c "\|${phase}\|${step}\|(done|fail|skip)\|" 2>/dev/null || true)
  has_terminal="${has_terminal:-0}"

  [ "$has_terminal" -eq 0 ] || return 1
  echo "${lineno}|${iso}|${phase}|${step}"
}

_spawn_bracket_open() {
  _spawn_bracket_info "$@" >/dev/null
}

# ── fleetd ownership ─────────────────────────────────────────────────────────────
# True when a fleetd run-registry entry exists for this ticket. run_all_detectors
# globs every *-pipeline.log in the workspace with no ownership gate, so a human
# running /ticket-auto by hand is measured by the same engines that drive
# fleet-intervene.sh's kills. The agent-activity signals are the ones most likely
# to fire on a human (reading output, thinking, exploring), so they are capped at
# WARN for tickets fleetd does not own. This is the file-based interim of the
# store-backed ownership scoping the fleet-state-store capability specifies.
# Returns 0 (true) when fleetd owns the ticket.
_fleet_owns_ticket() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local run_file=""

  # The store is the durable form of this question: it records ownership at
  # dispatch rather than inferring it from a file's existence.
  if declare -f fleet_store_ready >/dev/null 2>&1 && fleet_store_ready "$workspace"; then
    fleet_store_is_owned "$tid" "$workspace"
    return $?
  fi

  if declare -f _fleet_run_file >/dev/null 2>&1; then
    run_file=$(_fleet_run_file "$tid" "$workspace" 2>/dev/null || true)
  elif [ -n "${FLEET_STATE_DIR:-}" ]; then
    run_file="${FLEET_STATE_DIR}/${tid}-run.json"
  else
    run_file="${workspace}/${tid}-run.json"
  fi

  [ -n "$run_file" ] && [ -f "$run_file" ]
}

# ── Agent-activity liveness ──────────────────────────────────────────────────────
# Second, independent input to detect_stalls. The orchestrator watchdog's `alive`
# line proves the *router* is running; it says nothing about the agent the router
# is blocked on. The activity log (hooks/agent-activity.sh, one line per tool
# call) is the agent's own pulse — a fresh watchdog with a cold activity log is
# exactly the hung-agent case the heartbeat dimension cannot see.
#
# Only meaningful while a spawn bracket is open: between brackets the router is
# doing its own deterministic work and no agent is expected to be calling tools.
# Prints a severity (0-2).
_detect_activity_stall() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local act_log="${workspace}/${tid}-activity.log"

  # No activity log at all — the hook never resolved this ticket (an older
  # pipeline run, or a phase that made no tool calls yet). Contribute nothing
  # rather than guessing; the heartbeat dimension still applies.
  # Refused (two-user deployment): a WARN, so that a person looks. Never the 0
  # of a quiet ticket, and never a kill.
  if ! wz_view "$act_log"; then
    echo "1"
    return
  fi
  if [ ! -f "$act_log" ] || [ ! -s "$act_log" ]; then
    echo "0"
    return
  fi

  if ! _spawn_bracket_open "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local warn_secs="${FLEET_ACTIVITY_WARN_SECS:-240}"
  local stale_secs="${FLEET_ACTIVITY_STALE_SECS:-900}"
  local age
  age=$(_last_entry_age_secs "$act_log")

  local severity=0
  if [ "$age" -ge "$stale_secs" ]; then
    severity=2
  elif [ "$age" -ge "$warn_secs" ]; then
    severity=1
  fi

  # Cap at WARN for work fleetd does not own — see _fleet_owns_ticket.
  if [ "$severity" -ge 2 ] && ! _fleet_owns_ticket "$tid" "$workspace"; then
    severity=1
  fi

  echo "$severity"
}

# ── Runaway tool-call rate ───────────────────────────────────────────────────────
# The mirror image of the activity-stall signal. A stalled agent stops calling
# tools; a runaway agent never stops — a retry loop, a search that keeps widening,
# an agent re-reading the same file. Both look identical to the orchestrator
# heartbeat, which only proves the router is alive.
#
# Counted per spawn bracket, not per log: the activity log spans the whole run, so
# a raw line count would flag any long ticket. The bracket's own `|waiting|`
# timestamp scopes the count to the current phase. Activity timestamps are
# fixed-width ISO-8601 UTC, so a lexicographic compare is a correct chronological
# compare and no date parsing is needed per line.
#
# Note the ceiling: hooks/agent-activity.sh ring-caps the activity log at
# FLEET_ACTIVITY_LOG_MAX_LINES (500). The count therefore saturates there, which
# is why the default threshold (300) sits below the cap — above it the signal
# would be unreachable.
#
# Prints a severity (0-1). WARN only, by design: a high call count is evidence of
# a possible problem, never proof of one, and severity >=2 drives real kills.
detect_runaway_calls() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi
  local act_log="${workspace}/${tid}-activity.log" act_view

  # Refused (two-user deployment): a WARN, so that a person looks. Never the 0
  # of a quiet ticket, and never a kill.
  if ! wz_view "$act_log"; then
    echo "1"
    return
  fi
  act_view="$_WZ_PATH"
  if [ ! -f "$act_log" ] || [ ! -s "$act_log" ]; then
    echo "0"
    return
  fi

  local info
  info=$(_spawn_bracket_info "$tid" "$workspace") || {
    echo "0"
    return
  }

  local start_iso
  start_iso=$(echo "$info" | awk -F'|' '{print $2}')
  if [ -z "$start_iso" ]; then
    echo "0"
    return
  fi

  local threshold="${FLEET_RUNAWAY_CALL_THRESHOLD:-300}"
  local count
  count=$(awk -F'|' -v s="$start_iso" '$1 >= s' "$act_view" 2>/dev/null | wc -l)
  count="${count:-0}"

  local severity=0
  [ "$count" -gt "$threshold" ] && severity=1

  # Ownership gate (task 9.5). Redundant while the ceiling is WARN, and kept
  # deliberately: if this signal is ever escalated to a kill severity, the gate
  # is already in place rather than being remembered at that moment. A human
  # exploring by hand trips a call-count threshold as naturally as an agent does.
  if [ "$severity" -ge 2 ] && ! _fleet_owns_ticket "$tid" "$workspace"; then
    severity=1
  fi

  echo "$severity"
}

# 2. Stall detection via stale heartbeats and stale agent activity
detect_stalls() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi
  local hb_file="${workspace}/${tid}-heartbeat.log"

  # A ticket that waits in fleetd's spawn queue with no worker is not
  # stalled: nothing runs to write a heartbeat until it starts.
  # detect_abandoned says when it has waited too long.
  local q_rc=0
  _pipeline_queued_since "$tid" "$workspace" >/dev/null || q_rc=$?
  if [ "$q_rc" -eq 0 ]; then
    echo "0"
    return
  elif [ "$q_rc" -eq 2 ]; then
    # Queue not read this time and no worker: judged as not queued, at
    # most a WARN.
    local q_sev
    q_sev=$(_FLEET_QUEUED="|" detect_stalls "$tid" "$workspace")
    [ "${q_sev:-0}" -gt 1 ] 2>/dev/null && q_sev=1
    echo "${q_sev:-0}"
    return
  fi

  # Activity dimension is independent of the heartbeat dimension: it is
  # computed even when there is no heartbeat log or no heartbeat entry, and the
  # final severity is the max of the two.
  local act_sev
  act_sev=$(_detect_activity_stall "$tid" "$workspace")

  # Refused (two-user deployment): at least a WARN.
  if ! wz_view "$hb_file"; then
    [ "$act_sev" -ge 1 ] 2>/dev/null || act_sev=1
    echo "$act_sev"
    return
  fi
  local hb_view="$_WZ_PATH"
  if [ ! -f "$hb_file" ]; then
    echo "$act_sev"
    return
  fi

  # Find last orchestrator-waiting or watchdog|alive entry
  local last_hb
  last_hb=$(command grep -E '\|orchestrator-waiting\||\|watchdog\|alive\|' "$hb_view" 2>/dev/null | tail -1 || true)

  if [ -z "$last_hb" ]; then
    echo "$act_sev"
    return
  fi

  local last_iso
  last_iso=$(echo "$last_hb" | awk -F'|' '{print $1}')
  local last_epoch now_epoch
  last_epoch=$(date -d "$last_iso" +%s 2>/dev/null || echo "0")
  now_epoch=$(date -u +%s)
  local age=$((now_epoch - last_epoch))

  # Get pinger iteration count from last pinger entry
  local pinger_iter
  pinger_iter=$(command grep '|orchestrator-waiting|.*pinger ' "$hb_view" 2>/dev/null | tail -1 | awk -F'|' '{print $5}' | command grep -oP '\d+(?=/)' || echo "0")
  pinger_iter="${pinger_iter:-0}"

  # Default warn threshold is 600s, not 300s: background subagents are
  # waited for up to 10 minutes at exit (CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS),
  # so 300s false-positived on a worker that was legitimately still exiting
  # (worker-reap-recovery task 5.1). kill_secs/restart_secs must stay
  # strictly greater than warn_secs (task 5.3) — 900/1800 already hold.
  local severity=0
  local warn_secs="${FLEET_STALL_WARN_SECS:-600}"
  local kill_secs="${FLEET_STALL_KILL_SECS:-900}"
  local restart_secs="${FLEET_STALL_RESTART_SECS:-1800}"

  if [ "$age" -ge "$restart_secs" ]; then
    severity=3
  elif [ "$age" -ge "$kill_secs" ]; then
    severity=2
  elif [ "$age" -ge "$warn_secs" ]; then
    severity=1
  fi

  # Pinger exhaustion escalates one level
  if [ "$severity" -ge 1 ] && [ "${pinger_iter:-0}" -ge 80 ]; then
    severity=$((severity + 1))
    [ "$severity" -gt 3 ] && severity=3
  fi

  # A hung agent under a healthy router shows up here and nowhere else.
  [ "$act_sev" -gt "$severity" ] && severity="$act_sev"

  echo "$severity"
}

# 3. Zombie step detection — unresolved |waiting| entries
detect_zombies() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  if ! _pipeline_has_history "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local rows
  rows=$(_pipeline_rows "$tid" "$workspace" || true)

  # Find all |waiting| lines, with line numbers so the terminal search below
  # can be scoped to lines *after* each waiting entry.
  local lines
  lines=$(printf '%s\n' "$rows" | command grep '|waiting|' 2>/dev/null || true)

  if [ -z "$lines" ]; then
    echo "0"
    return
  fi

  local severity=0
  local now_epoch
  now_epoch=$(date -u +%s)
  local zombie_threshold="${FLEET_ZOMBIE_SECS:-900}"

  while IFS= read -r raw; do
    [ -z "$raw" ] && continue
    local lineno="${raw%%:*}"
    local line="${raw#*:}"
    local iso
    iso=$(echo "$line" | awk -F'|' '{print $1}')
    local phase
    phase=$(echo "$line" | awk -F'|' '{print $2}')
    local step
    step=$(echo "$line" | awk -F'|' '{print $3}')

    local line_epoch
    line_epoch=$(date -d "$iso" +%s 2>/dev/null || echo "0")
    local age=$((now_epoch - line_epoch))

    # Check if this waiting entry has a matching done/fail/skip *after* its
    # own line — a terminal line from an earlier cycle must not mask a
    # currently-stalled waiting entry for the same phase/step.
    local has_terminal
    has_terminal=$(printf '%s\n' "$rows" | awk -F: -v n="$lineno" '$1 > n' | command sed 's/^[0-9]*://' | command grep -E -c "\|${phase}\|${step}\|(done|fail|skip)\|" 2>/dev/null || true)
    has_terminal="${has_terminal:-0}"

    if [ "$has_terminal" -eq 0 ] && [ "$age" -ge "$zombie_threshold" ]; then
      severity=2 # KILL
      break
    elif [ "$has_terminal" -eq 0 ] && [ "$age" -ge "$((zombie_threshold / 2))" ]; then
      severity=1 # WARN
    fi
  done <<<"$lines"

  echo "$severity"
}

# 4. Loop detection via excessive retries
detect_loops() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi
  local hb_file="${workspace}/${tid}-heartbeat.log"

  # Refused (two-user deployment): a WARN, so that a person looks. Never the 0
  # of a quiet ticket, and never a kill.
  if ! wz_view "$hb_file"; then
    echo "1"
    return
  fi
  local hb_view="$_WZ_PATH"
  if [ ! -f "$hb_file" ]; then
    echo "0"
    return
  fi

  local severity=0

  # Check for terminal exhaustion gates first (these are KILL+RESTART)
  local exhaustion
  exhaustion=$(command grep -E '\|gate\|(verify-exhausted|iteration-exhausted|reverify-exhausted|combined-cap)\|' "$hb_view" 2>/dev/null | tail -1 || true)
  if [ -n "$exhaustion" ]; then
    echo "3"
    return
  fi

  # Count loop-back events by type
  local verify_loops
  verify_loops=$(command grep -c "decision|loop-back|fired|verify fail" "$hb_view" 2>/dev/null || true)
  local pr_loops
  pr_loops=$(command grep -c "decision|loop-back|fired|PR review" "$hb_view" 2>/dev/null || true)

  local max_verify="${MAX_VERIFY_ATTEMPTS:-3}"
  local max_pr="${MAX_PR_ITERATIONS:-3}"

  # Rogue loop: orchestrator exceeded its own caps without emitting exhaustion gate
  if [ "$verify_loops" -gt "$max_verify" ] || [ "$pr_loops" -gt "$max_pr" ]; then
    severity=3
  fi

  echo "$severity"
}

# 5. Abandonment detection — pipeline log exists but no genuine resolution
detect_abandoned() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  if ! _pipeline_has_history "$tid" "$workspace"; then
    echo "0"
    return
  fi

  # Genuinely finished (completed/stopped/dead-lettered) — nothing left to
  # watch.
  if _pipeline_genuinely_terminal "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local age
  age=$(_pipeline_last_age_secs "$tid" "$workspace")
  local warn_secs=$((${FLEET_ABANDON_WARN_HOURS:-1} * 3600))

  # A held ticket is waiting on a human, not abandoned by the pipeline — but
  # it can still go stale if nobody ever answers. Capped at WARN: unlike a
  # genuinely dead pipeline there is no process to kill, and restarting
  # would only spawn a duplicate worker while the same open question sits
  # unanswered.
  if _pipeline_is_held "$tid" "$workspace"; then
    if [ "$age" -ge "$warn_secs" ]; then
      echo "1"
    else
      echo "0"
    fi
    return
  fi

  # A ticket that waits in fleetd's spawn queue with no worker is waiting
  # for a slot, not abandoned. Capped at WARN, as a hold: there is no process
  # to kill, and a restart would queue it a second time. The wait is counted
  # from the entry's own timestamp (the log's last line when the entry has
  # none or an unreadable one), so a ticket queued again after an old crash
  # is not flagged at once.
  local queued_at q_rc=0
  queued_at=$(_pipeline_queued_since "$tid" "$workspace") || q_rc=$?
  if [ "$q_rc" -eq 2 ]; then
    # Queue not read this time (a busy lock) and no worker: the ticket may
    # only wait for a slot. Judged as not queued, at most a WARN, never a
    # kill.
    local q_sev
    q_sev=$(_FLEET_QUEUED="|" detect_abandoned "$tid" "$workspace")
    [ "${q_sev:-0}" -gt 1 ] 2>/dev/null && q_sev=1
    echo "${q_sev:-0}"
    return
  fi
  if [ "$q_rc" -eq 0 ]; then
    # An entry with `wait_for_blockers: true` waits on purpose until the
    # tickets before it are done, which can take days: no `queued-wait`
    # row. fleetd lists it on `GET /health` (`blocked`, with its age) and
    # tells a person once after 24 times FLEET_ABANDON_WARN_HOURS.
    if [ "${queued_at%@wait}" != "$queued_at" ]; then
      echo "0"
      return
    fi
    local queued_epoch
    queued_epoch=$(date -d "$queued_at" +%s 2>/dev/null) || queued_epoch=""
    if [ -n "$queued_at" ] && [ -n "$queued_epoch" ]; then
      age=$(($(date -u +%s) - queued_epoch))
    fi
    if [ "$age" -ge "$warn_secs" ]; then
      echo "1"
    else
      echo "0"
    fi
    return
  fi

  local kill_secs=$((${FLEET_ABANDON_KILL_HOURS:-4} * 3600))

  if [ "$age" -ge "$kill_secs" ]; then
    echo "3"
  elif [ "$age" -ge "$warn_secs" ]; then
    echo "1"
  else
    echo "0"
  fi
}

# 5b. Human-hold visibility (human-hold-protocol) — a ticket parked waiting
# on a person. Log-only, one code path (the file's own rule against a
# detector that behaves differently depending on its caller): whether the
# invalid-record branch or the age branch fires depends entirely on what the
# log itself carries, not on who called this function or whether the ticket
# is currently classified held.
#
# Severity is capped at 1 — NEVER 2/3/4, for any hold age. In this codebase
# severity 2 is already an intervention (KILL: touch stop files, finalize the
# pipeline log). Applied to a held ticket that has no process to kill — the
# router exited cleanly when the agent asked — finalizing would write a
# terminal outcome *over* the `held:` outcome that is the hold's own audit
# record and the exact line both terminal classifiers key on, making the
# waiting ticket look finished to the very machinery that was just taught to
# recognise it. See human-hold-protocol design.md D6. Escalation for a
# long-unanswered hold lives in `fleet_notify_hold` instead, not here.
detect_human_hold() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  if ! _pipeline_has_history "$tid" "$workspace"; then
    echo "0"
    return
  fi

  # An invalid (unparseable) human-hold request is visible regardless of
  # whether the ticket is currently held — a swallowed ask is the exact
  # defect this channel exists to fix, and a human resolves it directly. The
  # `parse_status` marker comes straight from the canonical JSON
  # `human-hold-parse.sh` already wrote; no re-parsing of agent prose here.
  local latest_hold_line
  latest_hold_line=$(_pipeline_lines "$tid" "$workspace" |
    command grep '|META|human-hold|waiting|' | tail -1)
  if [ -n "$latest_hold_line" ]; then
    case "$latest_hold_line" in
    *'"parse_status":"invalid"'*)
      echo "1"
      return
      ;;
    esac
  fi

  # Otherwise, a human hold is a log fact exactly like a gate hold: the
  # `held: human` outcome pipeline-finalize.sh writes for an unreleased
  # valid request.
  if ! _pipeline_is_held "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local msg
  msg=$(_pipeline_last_outcome_msg "$tid" "$workspace")
  if [ "$msg" != "held: human" ]; then
    # Held for a different kind (e.g. `held: gate`) — not this detector's
    # concern; detect_abandoned's held-aware branch already covers it.
    echo "0"
    return
  fi

  local age warn_secs
  age=$(_pipeline_last_age_secs "$tid" "$workspace")
  warn_secs=$((${FLEET_HOLD_WARN_HOURS:-2} * 3600))

  if [ "$age" -ge "$warn_secs" ]; then
    echo "1"
  else
    echo "0"
  fi
}

# Outbox staleness (tracker-event-board-pusher, Phase B2; real projections
# landed in tracker-flow-projection-cutover, Change 2). Compares a ticket's
# event outbox latest seq against each configured board's own cursor
# position (the flat `.{tid}-cursor-{board_id}.json` file
# lib/board-cursor.sh and fleetd/pusher.py both read/write — read directly
# here via jq rather than bridging that whole library, since detection only
# ever needs a read, never the locked read-apply-write sequence the cursor
# library exists to protect). WARN-only, by design — never escalates past
# severity 1 regardless of staleness age or dead-letter status, same
# rationale as detect_human_hold/detect_observer_findings/
# detect_worker_api_errors: there is no process to kill.
#
# CORRECTED (tracker-flow-projection-cutover task 6.7): the earlier claim
# here — "no board mutation has been lost, only delayed" — was true only
# while the shipped `linear` driver was a no-op for every event
# (design.md Decision 1 of the B2 phase). Real projections mean a
# permanently-failing entry is now dead-lettered (board-cursor.sh's
# `attempts` field, `META|board-dead-letter` on the ticket's pipeline log)
# rather than held forever, and a dead-lettered entry IS a lost mutation,
# not a pending one. This detector now checks for that marker and reports
# accordingly — a dead-lettered ticket's board never received the
# projection, and nothing will retry it.
#
# Detection only — never drains, dispatches, or mutates any outbox or
# cursor. Runs regardless of held/not-held, since staleness is a property
# of the outbox and cursor files, not of a live process.
#
# With FLEET_CONTROL_STATE_DIR set a fleetd worker's events wait for the
# pusher (45 seconds by default, and one pass when the worker exits). That
# wait is by design and far below the threshold (default 3600 seconds), so
# it is never reported; a threshold set below the pusher interval would
# report it.
detect_outbox_staleness() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local outbox="${workspace}/${tid}-outbox.jsonl"
  wz_view "$outbox" || {
    echo "detect_outbox_staleness: ${tid}: the outbox was refused; its events do not reach the tracker" >&2
    echo "1"
    return
  }
  local outbox_view="$_WZ_PATH"
  [ -f "$outbox" ] || {
    echo "0"
    return
  }

  local drivers="${FLEET_BOARD_DRIVERS:-linear}"
  local threshold="${FLEET_OUTBOX_STALE_THRESHOLD_SECS:-3600}"
  local now_epoch
  now_epoch=$(date -u +%s)

  local max_sev=0
  local board_id
  local _boards=()
  IFS=',' read -ra _boards <<<"$drivers"
  for board_id in "${_boards[@]}"; do
    [ -z "$board_id" ] && continue

    # The cursor is in the control directory when FLEET_CONTROL_STATE_DIR is
    # set (control-state-split), else beside the outbox. A board with no
    # control cursor yet starts at a cursor left beside the outbox, as
    # board-cursor.sh reads it, so that one is the position then.
    local cursor_file="${workspace}/.${tid}-cursor-${board_id}.json"
    local _cursor_dir
    if _cursor_dir=$(_fleet_control_dir_or "$workspace" 2>/dev/null) &&
      [ -f "${_cursor_dir}/.${tid}-cursor-${board_id}.json" ]; then
      cursor_file="${_cursor_dir}/.${tid}-cursor-${board_id}.json"
    fi
    local cursor=0
    if [ -f "$cursor_file" ]; then
      # The one beside the outbox is in a folder a worker can write.
      case "$cursor_file" in
      "$workspace"/*) wz_view "$cursor_file" || true ;;
      *) _WZ_PATH="$cursor_file" ;;
      esac
      cursor=$(jq -r '.seq // 0' "$_WZ_PATH" 2>/dev/null) || cursor=0
      [[ "$cursor" =~ ^[0-9]+$ ]] || cursor=0
    fi

    local log_file="${workspace}/${tid}-pipeline.log"
    if wz_view "$log_file" && [ -f "$log_file" ] &&
      grep -q '|META|board-dead-letter|warn|' "$_WZ_PATH" 2>/dev/null; then
      max_sev=1
      echo "detect_outbox_staleness: ${tid}/${board_id} has a dead-lettered entry — a board mutation was lost, not merely delayed" >&2
      continue
    fi

    # Oldest unconsumed entry for this board: the first outbox line (in
    # file order, which is seq order — emit_event only ever appends) with
    # seq greater than the cursor.
    local oldest_ts
    oldest_ts=$(jq -r --argjson c "$cursor" 'select(.seq > $c) | .ts' "$outbox_view" 2>/dev/null | head -1)
    [ -z "$oldest_ts" ] && continue

    local oldest_epoch age
    oldest_epoch=$(date -d "$oldest_ts" +%s 2>/dev/null || echo "0")
    age=$((now_epoch - oldest_epoch))

    if [ "$age" -ge "$threshold" ]; then
      max_sev=1
      echo "detect_outbox_staleness: ${tid}/${board_id} has an unconsumed entry ${age}s old (threshold ${threshold}s)" >&2
    fi
  done

  echo "$max_sev"
}

# Observer findings (agent-observer Inc 4). WARN-only, by design — never
# escalates beyond severity 1, whatever a finding's own `sev=` says: the
# observer is non-authoritative under any configuration, and letting one of
# its findings drive a KILL/RESTART would make an advisory sidecar able to
# act on a ticket, exactly what design.md's Goals rule out. Scoped to the
# current open spawn bracket only — same `_spawn_bracket_info` convention
# `detect_runaway_calls` uses — so a finding from an earlier, already-closed
# phase is not repeatedly re-flagged on every later cycle.
detect_observer_findings() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  if ! _pipeline_has_history "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local info
  info=$(_spawn_bracket_info "$tid" "$workspace") || {
    echo "0"
    return
  }

  local start_iso
  start_iso=$(echo "$info" | awk -F'|' '{print $2}')
  if [ -z "$start_iso" ]; then
    echo "0"
    return
  fi

  local high_count
  high_count=$(_pipeline_lines "$tid" "$workspace" |
    awk -F'|' -v s="$start_iso" '$1 >= s' |
    command grep -c '|META|observer-finding|.*sev=HIGH' 2>/dev/null || true)
  high_count="${high_count:-0}"

  if [ "$high_count" -gt 0 ]; then
    echo "1"
  else
    echo "0"
  fi
}

# Worker API-error detection (issue #341 finding 5). `hooks/stop-failure.sh`
# appends `META|worker-api-error|warn|` to the ticket's own pipeline log when
# a turn ends on an API error — previously write-only, read back only by
# `exit-path.sh`'s post-hoc retro classification, never surfaced while the
# ticket is still live (`detect_phase_failures` explicitly `grep -v
# '|META|'`s its own count). WARN-only by design, same rationale as
# `detect_observer_findings`/`detect_human_hold`: an API error ending a turn
# is not necessarily this pipeline's fault (a transient provider-side outage
# reads identically to a real stuck worker from here), so this must never
# drive a KILL/RESTART on its own — it exists to make sure a human sees the
# pattern, not to act on it. Scoped to the current open spawn bracket only,
# same `_spawn_bracket_info` convention as `detect_runaway_calls`/
# `detect_observer_findings` — the hook fires as the worker's own process
# turn ends, before the phase has a chance to write its own terminal line,
# so the bracket is still open at write time; scoping still matters once a
# retried generation opens a fresh bracket, so a resolved prior attempt's
# line is never re-flagged forever (the same staleness class GitHub #327
# fixed for detect_tool_errors).
detect_worker_api_errors() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  if ! _pipeline_has_history "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local info
  info=$(_spawn_bracket_info "$tid" "$workspace") || {
    echo "0"
    return
  }

  local start_iso
  start_iso=$(echo "$info" | awk -F'|' '{print $2}')
  if [ -z "$start_iso" ]; then
    echo "0"
    return
  fi

  local error_count
  error_count=$(_pipeline_lines "$tid" "$workspace" |
    awk -F'|' -v s="$start_iso" '$1 >= s' |
    command grep -c '|META|worker-api-error|warn|' 2>/dev/null || true)
  error_count="${error_count:-0}"

  if [ "$error_count" -gt 0 ]; then
    echo "1"
  else
    echo "0"
  fi
}

# 6. Flow failure detection — scan heartbeat log for retry|flow-sh|fail entries
# tracker-flow-projection-cutover task 6.7/8.8: this detector's sole signal
# was `retry|flow-sh|fail`, written by flow.sh's old non-JSON-response
# handler at the (now-deleted) exit-5 branch. flow.sh performs no tracker
# I/O any more, so nothing writes that heartbeat line and never will again
# — the match is retired rather than left to silently rot as dead pattern
# matching against a signal source that no longer exists. Kept as an
# always-0 stub (not deleted outright) so `fleet_detect_all` and the
# detector-engine table/docs need no renumbering.
detect_flow_failures() {
  echo "0"
}

# 7. Auto-mode block detection — scans pipeline log for check-approval|fail
#    entries and agent output logs for denial patterns.
#    Severity: 0 = none, 1 = WARN (1 block), 2 = KILL (2+ blocks).
detect_auto_mode_blocks() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  if ! _pipeline_has_history "$tid" "$workspace"; then
    echo "0"
    return
  fi

  local block_count=0 refused=0

  # Source 1: check-approval|fail entries in pipeline log
  local pipeline_blocks
  pipeline_blocks=$(_pipeline_lines "$tid" "$workspace" | command grep -c '|check-approval|fail|' 2>/dev/null || true)
  pipeline_blocks=$((pipeline_blocks + 0))
  block_count=$((block_count + pipeline_blocks))

  # Source 2: agent output logs for auto-mode denial patterns
  for agent_log in "${workspace}/${tid}"-*-agent.log; do
    if ! wz_view "$agent_log"; then
      refused=1
      continue
    fi
    [ -f "$agent_log" ] || continue
    local agent_blocks
    agent_blocks=$(command grep -c "Permission for this action was denied" "$_WZ_PATH" 2>/dev/null || true)
    agent_blocks=$((agent_blocks + 0))
    block_count=$((block_count + agent_blocks))
  done

  if [ "$block_count" -ge 2 ]; then
    echo "2"
  elif [ "$block_count" -ge 1 ] || [ "$refused" -eq 1 ]; then
    echo "1"
  else
    echo "0"
  fi
}

# 8. Tool error detection — scans {tid}-tool-errors.log for agent tool-call failures.
#    Deduplicates by TOOL_NAME+ERROR_TYPE within FLEET_TOOL_ERROR_WINDOW seconds.
#    Severity scales with distinct error count.
#
# GitHub #327: {tid}-tool-errors.log is never rotated or truncated at a
# fleet-restart/campaign-resume boundary — other consumers read it for full
# history, so this function must not mutate it. Left unscoped, a resumed
# worker's brand-new generation gets 3+ unique_errors carried over from a
# prior generation's original attempt (hours earlier), false-KILLing a
# generation that has produced zero real errors of its own (WIL-75, WIL-76).
# Fix: resolve the live generation's spawn timestamp from the run registry
# (same state_dir resolution _fleet_owns_ticket uses) and drop any log line
# older than it BEFORE the dedup loop below sees it — the loop's own
# key/window semantics are otherwise unchanged. No run-registry entry (or an
# unreadable started_at) falls back to whole-file scanning, same as before
# this fix — the normal case for a human running the pipeline by hand.
detect_tool_errors() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi
  local err_file="${workspace}/${tid}-tool-errors.log"

  # Refused (two-user deployment): a WARN, so that a person looks. Never the 0
  # of a quiet ticket, and never a kill.
  if ! wz_view "$err_file"; then
    echo "1"
    return
  fi
  local err_view="$_WZ_PATH"
  if [ ! -f "$err_file" ] || [ ! -s "$err_file" ]; then
    echo "0"
    return
  fi

  local run_file=""
  if declare -f _fleet_run_file >/dev/null 2>&1; then
    run_file=$(_fleet_run_file "$tid" "$workspace" 2>/dev/null || true)
  elif [ -n "${FLEET_STATE_DIR:-}" ]; then
    run_file="${FLEET_STATE_DIR}/${tid}-run.json"
  else
    run_file="${workspace}/${tid}-run.json"
  fi

  local started_epoch=""
  if [ -n "$run_file" ] && [ -f "$run_file" ]; then
    local started_at
    started_at=$(jq -r '.started_at // empty' "$run_file" 2>/dev/null || true)
    if [ -n "$started_at" ]; then
      started_epoch=$(date -d "$started_at" +%s 2>/dev/null || true)
    fi
  fi

  local unique_errors=0
  local prev_key="" prev_epoch=0
  local window="${FLEET_TOOL_ERROR_WINDOW:-300}"

  while IFS='|' read -r iso tool type phase msg; do
    [ -z "$iso" ] && continue
    # Skip corrupt lines: empty tool/type or unparseable date
    [ -z "$tool" ] || [ -z "$type" ] && continue
    local key="${tool}|${type}"
    local epoch
    epoch=$(date -d "$iso" +%s 2>/dev/null || echo "0")
    [ "$epoch" = "0" ] && continue

    # Generation-boundary filter (#327): a line older than the current
    # generation's own spawn time belongs to a prior attempt — never enters
    # the dedup state below, so it cannot count toward this generation's
    # unique_errors or seed prev_key/prev_epoch for it.
    if [ -n "$started_epoch" ] && [ "$epoch" -lt "$started_epoch" ]; then
      continue
    fi

    if [ "$key" != "$prev_key" ] || [ $((epoch - prev_epoch)) -ge "$window" ]; then
      unique_errors=$((unique_errors + 1))
    fi
    prev_key="$key"
    prev_epoch="$epoch"
  done <"$err_view"

  if [ "$unique_errors" -ge 3 ]; then
    echo "2" # KILL — persistent failure pattern
  elif [ "$unique_errors" -ge 1 ]; then
    echo "1" # WARN — transient errors seen
  else
    echo "0"
  fi
}

# 9. Planner feedback detection — scan pipeline logs for META|planner-feedback
#    entries and check whether corresponding feedback files exist.
#    Severity: 0 = OBSERVE (none), 1 = WARN (uncollected feedback found).
detect_planner_feedback() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  if ! _pipeline_has_history "$tid" "$workspace"; then
    echo "0"
    return
  fi

  # Find META|planner-feedback entries
  local fb_entries
  fb_entries=$(_pipeline_lines "$tid" "$workspace" | command grep '|META|planner-feedback|' 2>/dev/null || true)
  [ -z "$fb_entries" ] && echo "0" && return

  # Has this ticket's feedback already been collected? fleet-feedback.sh
  # writes REPOS_ROOT/.ticket-auto/initiatives/*/feedback/*.json through
  # `jq .`, one `.tickets[]` entry per collected line, each carrying
  # `source_tid`. Read the files as JSON (Track 0.4): the old grep for
  # `"source_tid":"<tid>"` assumed compact JSON and never matched the
  # pretty-printed `"source_tid": "<tid>"`, so every planned ticket stayed WARN.
  # A file jq cannot parse is no proof of collection.
  local repos_root="${REPOS_ROOT:-}"
  local uncollected=0
  local fb_found=0 fb_file
  if [ -n "$repos_root" ] && [ -d "$repos_root/.ticket-auto/initiatives" ]; then
    for fb_file in "$repos_root/.ticket-auto/initiatives"/*/feedback/*.json; do
      wz_view "$fb_file" && [ -f "$fb_file" ] || continue
      if jq -es --arg t "$tid" '.[] | any(.tickets[]?; .source_tid == $t)' \
        "$_WZ_PATH" >/dev/null 2>&1; then
        fb_found=1
        break
      fi
    done
  fi

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    local fb_payload
    fb_payload=$(echo "$line" | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i<NF?"|":"")}')
    [ -z "$fb_payload" ] && continue
    if [ "$fb_found" -eq 0 ]; then
      uncollected=$((uncollected + 1))
    fi
  done <<<"$fb_entries"

  if [ "$uncollected" -gt 0 ]; then
    echo "1"
  else
    echo "0"
  fi
}

# 10. Blocked-by resolution detection — find tickets with blocked-by:{ID}
#     labels where the blocking ticket has reached Done state.
#     Fleet-wide detector: uses linear-api.sh to query ticket labels.
#     Severity: 0 = OBSERVE, 1 = WARN (unblocked tickets found).
detect_blocked_by() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi
  local log_file="${workspace}/${tid}-pipeline.log"

  # This is primarily a fleet-wide detector — per-ticket invocation
  # checks whether THIS ticket has a blocked-by entry and whether its
  # blocker is Done. The fleet-wide scan aggregates all.
  if [ ! -f "$log_file" ]; then
    echo "0"
    return
  fi

  # tracker-local-facts-read-migration (task 3.3): read blocked_by from the
  # ticket's own manifest and each blocker's terminal state from ITS OWN
  # pipeline log — no live tracker query at all when a manifest exists.
  if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    local _tap_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _tap_lib=$(fleet_script_root_lib manifest-read.sh); then source "$_tap_lib/manifest-read.sh"; fi
    else
      for _tap_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        [ -f "$_tap_lib/manifest-read.sh" ] && source "$_tap_lib/manifest-read.sh" && break
      done
    fi
  fi

  # tracker-planner-and-fallback-cutover (3.8): manifest-only — the
  # pre-migration live Linear fallback is deleted. A ticket with no
  # manifest reports OBSERVE (0), same as one with an empty blocked_by,
  # never a live label query.
  if ! declare -f ticket_manifest_exists >/dev/null 2>&1 || ! ticket_manifest_exists "$tid" 2>/dev/null; then
    echo "0"
    return
  fi

  local blocked_by_json done_count=0 blocker_count=0 blocker_id
  blocked_by_json=$(get_ticket_manifest_field "$tid" blocked_by 2>/dev/null)
  [ -z "$blocked_by_json" ] && blocked_by_json='[]'

  # Merge-aware (GitHub #412): a blocker whose PR is still open, closed
  # unmerged, or of unknown merge state does not count as Done. Unblocked
  # only when every blocker is done, not any one of them
  # (dispatch-faults-everywhere B2).
  while IFS= read -r blocker_id; do
    [ -z "$blocker_id" ] && continue
    blocker_count=$((blocker_count + 1))
    ticket_pipeline_terminal_done "$blocker_id" "$workspace" && done_count=$((done_count + 1))
  done < <(echo "$blocked_by_json" | jq -r '.[]?' 2>/dev/null)

  if [ "$blocker_count" -gt 0 ] && [ "$done_count" -eq "$blocker_count" ]; then
    echo "1"
  else
    echo "0"
  fi
}

# 11. Initiative dispatch detection — find epics with state:execution
#     label that have undispatched planned child tickets in Backlog.
#     Fleet-wide detector: uses linear-api.sh to query epics and children.
#     Severity: 0 = OBSERVE, 1 = WARN (undispatched tickets found).
detect_initiative_dispatch() {
  local tid="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  if _pipeline_log_refused "$tid" "$workspace"; then
    echo "0"
    return
  fi

  # This is a fleet-wide detector. Per-ticket invocation is a no-op —
  # the fleet-wide scan in fleet_detect_all runs it once separately.
  # However, for compatibility with the per-ticket loop, return 0.
  echo "0"
}

_FLEET_AUTO_DISPATCH_REFUSED="FLEET_AUTO_DISPATCH is refused with two users: a person dispatches the epic (/fleet-controller dispatch or POST /dispatch)"

# _fleet_initiative_dispatch_auto_dispatch <workspace> <initiative_ids>
# Shared actuation for _fleet_scan_initiative_dispatch's manifest and
# fallback paths: when FLEET_AUTO_DISPATCH=true, call fleet_dispatch_initiative
# for each initiative_ids entry ("INIT-42(3)" — strip the count suffix). The
# human approval gate still stops every ticket — this automates dispatch,
# not approval. Refused with two users: `dispatch=true` and `children[]` are
# in manifests a worker can write, so a person dispatches.
_fleet_initiative_dispatch_auto_dispatch() {
  local workspace="$1" initiative_ids="$2"

  [ "${FLEET_AUTO_DISPATCH}" = "true" ] || return 0
  if fleet_two_user; then
    echo "[FLEET_AUTO_DISPATCH] ${_FLEET_AUTO_DISPATCH_REFUSED}; nothing was dispatched" >&2
    return 0
  fi

  if ! declare -f fleet_dispatch_initiative >/dev/null 2>&1; then
    local _dispatch_lib="${_CONFIG_DIR}/fleet-dispatch.sh"
    [ -f "$_dispatch_lib" ] && source "$_dispatch_lib"
  fi

  if ! declare -f fleet_dispatch_initiative >/dev/null 2>&1; then
    echo "[FLEET_AUTO_DISPATCH] WARNING: fleet_dispatch_initiative not available — cannot auto-dispatch" >&2
    return 0
  fi

  local epic_id
  for epic_id in $initiative_ids; do
    # Strip the count suffix: "INIT-42(3)" → "INIT-42"
    local clean_id="${epic_id%(*}"
    if [ "${FLEET_DRY_RUN:-false}" = "true" ]; then
      echo "[FLEET_AUTO_DISPATCH] would dispatch initiative: ${clean_id}" >&2
    else
      fleet_dispatch_initiative "$clean_id" "${workspace:-}" --auto 2>&1 | while IFS= read -r dispatch_msg; do
        echo "[FLEET_AUTO_DISPATCH] ${clean_id}: ${dispatch_msg}" >&2
      done
    fi
  done
}

# Fleet-wide initiative dispatch scan. Runs once per fleet_detect_all call.
# Usage: _fleet_scan_initiative_dispatch [workspace]
# The workspace is threaded through to fleet_dispatch_initiative so the spawn
# queue resolves to the same durable path the daemon consumes
# ({state_dir}/fleet-{instance}-spawn-queue.jsonl) instead of a ./logs-relative
# path under the caller's CWD — auto-dispatched entries were otherwise written
# somewhere fleetd never reads.
_fleet_scan_initiative_dispatch() {
  local workspace="${1:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"

  # tracker-planner-and-fallback-cutover (1.2, 3.11): population comes from
  # the shared fleet_local_epics helper (fleet-config.sh, D2) — no inline
  # scan and no live Linear fallback. No local epic manifests at all reads
  # as a genuinely idle fleet, not a reason to fall back to a live query.
  local _epic_ids
  _epic_ids=$(fleet_local_epics) || {
    echo '{"severity":0,"findings":""}'
    return
  }

  # dor-check.sh backs the readiness split below (dor-readiness-gate-
  # foundation task 7.3) — same two-candidate guard-source convention as
  # manifest-read.sh's own sourcing elsewhere in this file.
  if ! declare -f ensure_ticket_readiness >/dev/null 2>&1; then
    local _id_tap_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _id_tap_lib=$(fleet_script_root_lib dor-check.sh); then source "$_id_tap_lib/dor-check.sh"; fi
    else
      for _id_tap_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        [ -f "$_id_tap_lib/dor-check.sh" ] && source "$_id_tap_lib/dor-check.sh" && break
      done
    fi
  fi

  local undispatched=0 not_ready_total=0 initiative_ids="" not_ready_ids=""
  local epic_id
  # dispatch-faults-everywhere B2: a dispatched child that waits in the queue
  # for its blockers is `waiting` (told, nothing to do), and one that lost its
  # entry before it ever started (_fleet_child_lost) is `lost`, a WARN that
  # the next dispatch of its epic fixes (FLEET_AUTO_DISPATCH does so). A
  # stopped epic is neither: a stop purges its entries on purpose.
  local lost_total=0 waiting_total=0 lost_ids="" waiting_ids="" queue_snap="" queue_file=""
  queue_file=$(_fleet_queue_file "$workspace")
  queue_snap=$(fleet_queued_snapshot "$workspace" 2>/dev/null) || queue_snap=""

  while IFS= read -r epic_id; do
    [ -z "$epic_id" ] && continue

    local children_json epic_undispatched=0 epic_not_ready=0 child_id
    local epic_lost=0 epic_waiting=0 epic_stopped=false queued_field
    [ -f "$(_fleet_epic_stop_file "$workspace" "$epic_id")" ] && epic_stopped=true
    children_json=$(get_epic_manifest_field "$epic_id" children 2>/dev/null)
    [ -z "$children_json" ] && children_json='[]'

    while IFS= read -r child_id; do
      [ -z "$child_id" ] && continue
      if [ "$(get_ticket_manifest_field "$child_id" dispatch 2>/dev/null)" = "true" ]; then
        [ "$epic_stopped" = true ] && continue
        case "$queue_snap" in
        *"|${child_id}@"*)
          queued_field="${queue_snap#*|"${child_id}"@}"
          queued_field="${queued_field%%|*}"
          [ "${queued_field%@wait}" != "$queued_field" ] && epic_waiting=$((epic_waiting + 1))
          ;;
        *)
          if [ "$queue_snap" != unknown ] && declare -f _fleet_child_lost >/dev/null 2>&1 &&
            _fleet_child_lost "$child_id" "$workspace" "$queue_file"; then
            epic_lost=$((epic_lost + 1))
          fi
          ;;
        esac
        continue
      fi

      # A finished or cancelled child is not waiting for dispatch (GitHub
      # #1090): dispatch never queues it, so it must not make the epic an
      # auto-dispatch candidate. An epic whose children are all finished is
      # then not swept at all. Without the log classifier loaded (this file
      # does not source fleet-reconcile.sh) only the manifest stage counts;
      # dispatch itself always has the classifier.
      if declare -f _fleet_child_finished >/dev/null 2>&1 &&
        _fleet_child_finished "$child_id" "$workspace" >/dev/null; then
        continue
      fi
      if declare -f ticket_is_cancelled >/dev/null 2>&1 && ticket_is_cancelled "$child_id"; then
        continue
      fi

      # ensure_ticket_readiness self-heals a never-scanned child (computes
      # and caches a verdict on first touch) — never a bare read of a
      # possibly-absent `ready` field. A not-ready child is reported under
      # its own count, not as a ticket awaiting dispatch, because nothing
      # will spawn it until its readiness is resolved. A child with no
      # ticket manifest at all (predates this migration, or a data-integrity
      # gap) has no readiness object to resolve — counted undispatched, same
      # as before this change, rather than folded into the not-ready bucket.
      if declare -f ticket_manifest_exists >/dev/null 2>&1 && ! ticket_manifest_exists "$child_id" 2>/dev/null; then
        epic_undispatched=$((epic_undispatched + 1))
      elif declare -f ensure_ticket_readiness >/dev/null 2>&1 &&
        ! ensure_ticket_readiness "$child_id" >/dev/null 2>&1; then
        epic_not_ready=$((epic_not_ready + 1))
      else
        epic_undispatched=$((epic_undispatched + 1))
      fi
    done < <(echo "$children_json" | jq -r '.[]?' 2>/dev/null)

    if [ "$epic_undispatched" -gt 0 ]; then
      undispatched=$((undispatched + epic_undispatched))
      local stop_note=""
      if [ -f "$(_fleet_epic_stop_file "$workspace" "$epic_id")" ]; then
        stop_note=" (stopped: stop-${epic_id}.json present)"
      fi
      initiative_ids="${initiative_ids} ${epic_id}(${epic_undispatched})${stop_note}"
    fi
    if [ "$epic_not_ready" -gt 0 ]; then
      not_ready_total=$((not_ready_total + epic_not_ready))
      not_ready_ids="${not_ready_ids} ${epic_id}(${epic_not_ready})"
    fi
    if [ "$epic_lost" -gt 0 ]; then
      lost_total=$((lost_total + epic_lost))
      lost_ids="${lost_ids} ${epic_id}(${epic_lost})"
    fi
    if [ "$epic_waiting" -gt 0 ]; then
      waiting_total=$((waiting_total + epic_waiting))
      waiting_ids="${waiting_ids} ${epic_id}(${epic_waiting})"
    fi
  done <<<"$_epic_ids"

  local findings
  findings=$(echo "$initiative_ids" | sed 's/^ //')
  local not_ready_findings
  not_ready_findings=$(echo "$not_ready_ids" | sed 's/^ //')

  # The B2 counts, each only when it is not 0.
  local b2=""
  [ "$lost_total" -gt 0 ] && b2="${b2} | ${lost_total} lost: ${lost_ids# }"
  [ "$waiting_total" -gt 0 ] && b2="${b2} | ${waiting_total} waiting: ${waiting_ids# }"

  if [ "$undispatched" -gt 0 ] || [ "$lost_total" -gt 0 ]; then
    local msg=""
    [ "$undispatched" -gt 0 ] && msg="${undispatched} undispatched: ${findings}"
    [ "$not_ready_total" -gt 0 ] && msg="${msg:+${msg} | }${not_ready_total} not-ready: ${not_ready_findings}"
    msg="${msg}${b2}"
    msg="${msg# | }"
    # fleetd drops the scan's stderr, so the finding says it too.
    if [ "${FLEET_AUTO_DISPATCH:-}" = "true" ] && fleet_two_user; then
      msg="${msg} | ${_FLEET_AUTO_DISPATCH_REFUSED}"
    fi
    echo "{\"severity\":1,\"findings\":\"${msg}\"}"
    # A lost child is queued again by the same dispatch: an epic with lost
    # children is swept too, once.
    local sweep_ids="$initiative_ids" lost_one
    for lost_one in $lost_ids; do
      case " ${sweep_ids} " in *" ${lost_one%(*}("*) ;; *) sweep_ids="${sweep_ids} ${lost_one}" ;; esac
    done
    _fleet_initiative_dispatch_auto_dispatch "$workspace" "$sweep_ids"
  elif [ "$not_ready_total" -gt 0 ]; then
    echo "{\"severity\":0,\"findings\":\"${not_ready_total} not-ready: ${not_ready_findings}${b2}\"}"
  elif [ "$waiting_total" -gt 0 ]; then
    echo "{\"severity\":0,\"findings\":\"${b2# | }\"}"
  else
    echo '{"severity":0,"findings":""}'
  fi
}

# ── D-12: Epic branch readiness ────────────────────────────────────────────────────
# Per-ticket stub — fleet-wide scan in fleet_detect_all runs it once separately.
detect_epic_branch_ready() {
  echo "0"
}

# _fleet_advance_epic_state <EPIC_ID> [children_json]
# Fires epic-integration-open once for the epic, moving it to Review.
#
# Called only when at least one integration PR has been observed open. Readiness
# is re-confirmed first: the readiness that admitted this epic was computed from
# a snapshot taken before a repo loop that may run for a long time, during which
# a child must be assumed capable of regressing out of Done.
#
# All output is redirected. This runs inside the detector, whose stdout is
# captured by command substitution to build its JSON result.
_fleet_advance_epic_state() {
  local epic_id="$1"
  local children_json="${2:-}"

  # 1. Re-confirm readiness against fresh data (no cached children here — the
  #    whole point is to catch a child that regressed during the loop).
  if declare -f epic_branch_children_done >/dev/null 2>&1; then
    if ! epic_branch_children_done "$epic_id" >/dev/null 2>&1; then
      return 0
    fi
  fi

  # 2. Locate the flow executor — monorepo checkout first, then the installed
  #    plugin layout.
  local _flow_sh=""
  local _cand
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _cand=$(fleet_script_root_lib ../ticket-flow/flow.sh); then _flow_sh="${_cand%/lib}/ticket-flow/flow.sh"; fi
  else
    for _cand in \
      "${_CONFIG_DIR}/../../ticket-auto-pipeline/skills/ticket-flow/flow.sh" \
      "$HOME/.claude/skills/ticket-flow/flow.sh"; do
      if [ -f "$_cand" ]; then
        _flow_sh="$_cand"
        break
      fi
    done
  fi
  [ -n "$_flow_sh" ] || return 0

  # 3. Fire once. Exit 42 is flow.sh's in-flight lock: an operator or another
  #    process is mid-mutation on this same epic. That is contention, not
  #    failure — treat it as benign and let the next cycle settle it.
  local _rc=0
  bash "$_flow_sh" "$epic_id" epic-integration-open >/dev/null 2>&1 || _rc=$?
  case "$_rc" in
  0 | 42) return 0 ;;
  *) return 0 ;;
  esac
}

# _fleet_epic_walkthrough_check <EPIC_ID> [workspace]  (epic-walkthrough)
# Posts one Slack message, once per epic, when every child is Done by the
# pipeline's own record and at least one child has a non-empty recordings
# manifest. Checks run cheapest first; the mark is claimed before the post
# (fleet_notify_epic_walkthrough, fleet-notify.sh).
#
# Called from _fleet_scan_epic_branch_ready, whose stdout is parsed as the
# detector's JSON result: this function prints nothing on stdout and always
# returns 0. It never changes the scan's result.
_fleet_epic_walkthrough_check() {
  local epic_id="${1:-}" workspace="${2:-}"
  [ -n "$epic_id" ] || return 0

  # 1. The flag.
  if [ "${FLEET_EPIC_WALKTHROUGH_NOTIFY:-true}" = "false" ]; then
    return 0
  fi

  # 2. An epic already Done gets no message.
  local _ew_stage=""
  _ew_stage=$(get_epic_manifest_field "$epic_id" stage 2>/dev/null) || {
    ! _fleet_manifest_refused $? || return 0
    _ew_stage=""
  }
  if [ "$_ew_stage" = "Done" ]; then
    return 0
  fi

  # 3. Already marked.
  if ! declare -f fleet_notify_epic_walkthrough >/dev/null 2>&1; then
    if [ -f "${_CONFIG_DIR}/fleet-notify.sh" ]; then
      source "${_CONFIG_DIR}/fleet-notify.sh" >/dev/null 2>&1 || true
    fi
  fi
  declare -f fleet_notify_epic_walkthrough >/dev/null 2>&1 || return 0
  [ -n "$workspace" ] || workspace=$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}" 2>/dev/null) || workspace=""
  local _ew_state_dir=""
  _ew_state_dir=$(_fleet_state_dir "$workspace" 2>/dev/null) || _ew_state_dir=""
  [ -n "$_ew_state_dir" ] || return 0
  if [ -e "$(fleet_epic_walkthrough_sidecar "$epic_id" "$_ew_state_dir")" ]; then
    return 0
  fi

  # 4. Every child Done (ticket_pipeline_terminal_done per child).
  declare -f epic_branch_children_done >/dev/null 2>&1 || return 0
  epic_branch_children_done "$epic_id" >/dev/null 2>&1 || return 0

  # 5. At least one child has a non-empty recordings manifest.
  if ! declare -f resolve_ticket_dir >/dev/null 2>&1; then
    local _ew_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _ew_lib=$(fleet_script_root_lib ticket-dir.sh); then
        source "$_ew_lib/ticket-dir.sh" >/dev/null 2>&1 || true
      fi
    else
      for _ew_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        if [ -f "$_ew_lib/ticket-dir.sh" ]; then
          source "$_ew_lib/ticket-dir.sh" >/dev/null 2>&1 || true
          break
        fi
      done
    fi
  fi
  declare -f resolve_ticket_dir >/dev/null 2>&1 || return 0

  local _ew_children="" _ew_child _ew_root _ew_dir _ew_count=0 _ew_recorded=false
  _ew_children=$(get_epic_manifest_field "$epic_id" children 2>/dev/null | jq -r '.[]?' 2>/dev/null) || _ew_children=""
  while IFS= read -r _ew_child; do
    [ -n "$_ew_child" ] || continue
    _ew_count=$((_ew_count + 1))
    $_ew_recorded && continue
    # The id goes into a find pattern: ticket ids only.
    [[ "$_ew_child" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || continue
    for _ew_root in "." "${REPOS_ROOT:-}"; do
      [ -n "$_ew_root" ] || continue
      _ew_dir=$(resolve_ticket_dir "$_ew_child" "$_ew_root" 2>/dev/null) || _ew_dir=""
      if [ -n "$_ew_dir" ] && [ -s "$_ew_dir/artifacts/recordings/manifest.jsonl" ]; then
        _ew_recorded=true
        break
      fi
    done
  done <<<"$_ew_children"
  $_ew_recorded || return 0

  # 6. Claim, then post. Only the claimant posts.
  fleet_notify_epic_walkthrough "$epic_id" "$_ew_state_dir" "$_ew_count" >&2 || true
  return 0
}

# ── Epic cleanup sweep (epic-cleanup-sweep) ────────────────────────────────────
# Fleet decides when an epic's review notes are swept into one cleanup ticket.
# The work itself is ticket-auto-pipeline's lib/epic-cleanup-sweep.sh. Fleet
# owns the flag, the guards, the per-epic lock, the one call and the notice.
#
# Files, all in the fleet state dir:
#   <EPIC>-cleanup-sweep.json      the sweep's state (written by the sweep;
#                                  fleet writes only `baseline` and `none`)
#   <EPIC>-cleanup-sweep.lock      flock target, one per epic
#   <EPIC>-cleanup-sweep-notified  the "gave up" notice was sent
#   cleanup-sweep-enabled-at       the first scan with the flag on has run
#   cleanup-sweep.log              one line per warning (the scan's stderr is
#                                  hidden by fleet_detect_all)

# _fleet_pipeline_file <path in the plugin> <path under ~/.claude/skills>
# Prints the first that exists: the monorepo sibling checkout, then the synced
# install. Returns 1 when neither does. With FLEET_SCRIPT_ROOT set: the file
# at the second path inside the script root (the root has the synced layout),
# or one stderr line and 1; no other folder is looked at.
_fleet_pipeline_file() {
  local _pf_cand
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    _pf_cand=$(fleet_script_root_lib "../${2:-}") || return 1
    printf '%s\n' "${_pf_cand%/lib}/${2:-}"
    return 0
  fi
  for _pf_cand in \
    "${_CONFIG_DIR}/../../ticket-auto-pipeline/${1:-}" \
    "$HOME/.claude/skills/${2:-}"; do
    if [ -f "$_pf_cand" ]; then
      printf '%s\n' "$_pf_cand"
      return 0
    fi
  done
  return 1
}

_fleet_epic_cleanup_sweep_script() {
  _fleet_pipeline_file "lib/epic-cleanup-sweep.sh" "lib/epic-cleanup-sweep.sh"
}

# The real create.sh. Fleet resolves it and hands it to the sweep, and does
# not call the sweep without it: the sweep would record a final failure for
# what is an install problem.
_fleet_epic_cleanup_sweep_create_sh() {
  _fleet_pipeline_file "skills/ticket-create/create.sh" "ticket-create/create.sh"
}

_fleet_epic_cleanup_sweep_notes_script() {
  _fleet_pipeline_file "lib/epic-review-notes.sh" "lib/epic-review-notes.sh"
}

_fleet_ecs_state_file() {
  printf '%s/%s-cleanup-sweep.json\n' "$2" "$1"
}

# Prints the state name. Empty and return 1 when the file is not readable.
_fleet_ecs_state_read() {
  local _sr_state=""
  _sr_state=$(jq -r '.state // empty' "$1" 2>/dev/null) || _sr_state=""
  [ -n "$_sr_state" ] || return 1
  printf '%s\n' "$_sr_state"
}

# _fleet_ecs_state_write <file> <state>
# For the two states fleet writes itself (`baseline`, `none`). Same six
# fields as the sweep writes, through a temp file and a move.
_fleet_ecs_state_write() {
  local _sw_file="$1" _sw_state="$2" _sw_tmp="" _sw_at=""
  _sw_tmp="$(dirname "$_sw_file")/.$(basename "$_sw_file").tmp.$$"
  _sw_at=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || _sw_at=""
  if ! jq -n --arg state "$_sw_state" --arg at "$_sw_at" \
    '{state: $state, tid: "", attempts: 0, next_try_at: 0, last_error: "", at: $at}' \
    >"$_sw_tmp" 2>/dev/null; then
    rm -f "$_sw_tmp"
    return 1
  fi
  if ! mv -f "$_sw_tmp" "$_sw_file" 2>/dev/null; then
    rm -f "$_sw_tmp"
    return 1
  fi
  return 0
}

# _fleet_ecs_log <state_dir> <message>
# One warn line in <state_dir>/cleanup-sweep.log and a copy on stderr.
_fleet_ecs_log() {
  local _el_ts=""
  _el_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || _el_ts=""
  printf '%s|META|cleanup-sweep|warn|%s\n' "$_el_ts" "$2" >>"$1/cleanup-sweep.log" 2>/dev/null || true
  echo "fleet: epic cleanup sweep: $2" >&2
  return 0
}

# True when this process may run the sweep: the flag, the fleetd marker and
# the environment create.sh needs. Silent.
_fleet_ecs_may_actuate() {
  [ "${FLEET_EPIC_CLEANUP_SWEEP:-false}" = "true" ] || return 1
  [ "${FLEETD_SCAN:-}" = "1" ] || return 1
  [ -n "${LINEAR_API_KEY:-}" ] && [ -n "${REPOS_ROOT:-}" ]
}

# _fleet_epic_cleanup_sweep_scan_begin <workspace>
# _fleet_epic_cleanup_sweep_scan_end <workspace>
# First enable (design D8). The first fleetd scan with the flag on is the
# baseline scan: every epic that is already complete gets the state
# `baseline` and is never swept. The marker is written when that scan has
# seen every epic, so a scan that dies half way is a baseline scan again.
# Before the marker, the end of that scan also gives `baseline` to complete
# epics the scan does not list (dispatch is not true), whatever their flag.
_fleet_epic_cleanup_sweep_scan_begin() {
  _FLEET_ECS_BASELINE_SCAN=0
  _fleet_ecs_may_actuate || return 0
  local _sb_dir=""
  _sb_dir=$(_fleet_state_dir "${1:-}" 2>/dev/null) || _sb_dir=""
  if [ -n "$_sb_dir" ] && [ -d "$_sb_dir" ] && [ ! -e "$_sb_dir/cleanup-sweep-enabled-at" ]; then
    _FLEET_ECS_BASELINE_SCAN=1
  fi
  return 0
}

# _fleet_ecs_baseline_all <state_dir>
# The baseline scan covers every local epic, not only the ones the scan
# lists (dispatch=true): an epic that is complete today and gets
# dispatch=true later must not be swept either. Each epic is handled under
# its own lock; one with a state file is left alone.
_fleet_ecs_baseline_all() {
  local _ba_dir="$1" _ba_manifest="" _ba_epic="" _ba_file=""
  [ -n "${REPOS_ROOT:-}" ] && [ -d "$REPOS_ROOT/.ticket-auto/initiatives" ] || return 0
  declare -f epic_branch_children_done >/dev/null 2>&1 || return 0
  command -v flock >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || return 0
  while IFS= read -r _ba_manifest; do
    [ -n "$_ba_manifest" ] || continue
    _ba_epic=$(basename "$(dirname "$(dirname "$_ba_manifest")")")
    case "$_ba_epic" in '' | _* | *[!A-Za-z0-9_-]*) continue ;; esac
    _ba_file=$(_fleet_ecs_state_file "$_ba_epic" "$_ba_dir")
    (
      flock -n 9 || exit 0
      [ ! -e "$_ba_file" ] || exit 0
      if epic_branch_children_done "$_ba_epic" >/dev/null 2>&1; then
        _fleet_ecs_state_write "$_ba_file" baseline || true
      fi
    ) 9>"$_ba_dir/${_ba_epic}-cleanup-sweep.lock" >/dev/null 2>&1 || true
  done < <(find "$REPOS_ROOT/.ticket-auto/initiatives" -mindepth 3 -maxdepth 3 \
    -path '*/epic/manifest.json' 2>/dev/null)
  return 0
}

_fleet_epic_cleanup_sweep_scan_end() {
  if [ "${_FLEET_ECS_BASELINE_SCAN:-0}" != "1" ]; then
    return 0
  fi
  _FLEET_ECS_BASELINE_SCAN=0
  local _se_dir=""
  _se_dir=$(_fleet_state_dir "${1:-}" 2>/dev/null) || _se_dir=""
  [ -n "$_se_dir" ] || return 0
  _fleet_ecs_baseline_all "$_se_dir"
  (
    set -o noclobber
    date -u +%Y-%m-%dT%H:%M:%SZ >"$_se_dir/cleanup-sweep-enabled-at"
  ) 2>/dev/null || true
  return 0
}

# _fleet_epic_cleanup_sweep_holds <EPIC_ID> [workspace]
# True while the epic's sweep is not settled: the state file says `creating`,
# `created` or `failed`. The scan then skips the integration PR and the epic
# state advance (design D6), because the cleanup ticket is not attached yet
# and readiness alone does not show it. Decided from the state file only, for
# every caller of the scan. With the flag off nothing holds: the sweep would
# never settle the state.
_fleet_epic_cleanup_sweep_holds() {
  local epic_id="${1:-}" workspace="${2:-}"
  [ "${FLEET_EPIC_CLEANUP_SWEEP:-false}" = "true" ] || return 1
  [ -n "$epic_id" ] || return 1
  case "$epic_id" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  [ -n "$workspace" ] || workspace=$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}" 2>/dev/null) || workspace=""
  local _eh_dir="" _eh_file="" _eh_state=""
  _eh_dir=$(_fleet_state_dir "$workspace" 2>/dev/null) || _eh_dir=""
  [ -n "$_eh_dir" ] || return 1
  _eh_file=$(_fleet_ecs_state_file "$epic_id" "$_eh_dir")
  [ -f "$_eh_file" ] || return 1
  _eh_state=$(_fleet_ecs_state_read "$_eh_file") || return 1
  case "$_eh_state" in
  creating | created | failed) return 0 ;;
  esac
  return 1
}

# _fleet_ecs_notify_final <EPIC_ID> <state_dir> <state_file>
# The sweep gave up. One Slack message and one log line, once per epic: the
# mark is claimed first, as the walkthrough message does. The epic is not
# held by this state, so nothing waits for a person.
_fleet_ecs_notify_final() {
  local epic_id="$1" state_dir="$2" file="$3"
  local _nf_mark="$state_dir/${epic_id}-cleanup-sweep-notified"
  [ ! -e "$_nf_mark" ] || return 0
  (
    set -o noclobber
    date -u +%Y-%m-%dT%H:%M:%SZ >"$_nf_mark"
  ) 2>/dev/null || return 0

  local _nf_err=""
  _nf_err=$(jq -r '.last_error // ""' "$file" 2>/dev/null) || _nf_err=""
  # The error text is data from another program: no pipes in the log line,
  # no markup in the message.
  _nf_err="${_nf_err//|/ }"
  _nf_err="${_nf_err//</ }"
  _nf_err="${_nf_err//>/ }"
  [ -n "$_nf_err" ] || _nf_err="not recorded"
  local _nf_text="The cleanup ticket for ${epic_id} could not be created. ${epic_id} goes on without one, and nobody has to act. Last error: ${_nf_err}"
  _fleet_ecs_log "$state_dir" "failed-final ${epic_id}: no cleanup ticket was created, the epic is released. Last error: ${_nf_err}"
  if ! declare -f fleet_slack_post >/dev/null 2>&1; then
    if [ -f "${_CONFIG_DIR}/fleet-notify.sh" ]; then
      source "${_CONFIG_DIR}/fleet-notify.sh" >/dev/null 2>&1 || true
    fi
  fi
  if declare -f fleet_slack_post >/dev/null 2>&1; then
    fleet_slack_post "$epic_id" "$state_dir" "$_nf_text" >&2 || true
  fi
  return 0
}

# Number of review notes of the epic, from the collector's status line.
# Return 1 when it cannot be read.
_fleet_ecs_note_count() {
  local _nc_script="" _nc_out="" _nc_last="" _nc_n=""
  _nc_script=$(_fleet_epic_cleanup_sweep_notes_script) || return 1
  _nc_out=$(bash "$_nc_script" collect "$1" 2>/dev/null) || return 1
  _nc_last="${_nc_out##*$'\n'}"
  case "$_nc_last" in
  NOTES=*) ;;
  *) return 1 ;;
  esac
  _nc_n="${_nc_last#NOTES=}"
  _nc_n="${_nc_n%% *}"
  case "$_nc_n" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$_nc_n"
}

# The part of the check that runs under the epic's lock (guards 5 to 9 of
# design D2, then the one call).
_fleet_ecs_locked() {
  local epic_id="$1" state_dir="$2"
  local _lk_file="" _lk_state=""
  _lk_file=$(_fleet_ecs_state_file "$epic_id" "$state_dir")
  if [ -e "$_lk_file" ]; then
    _lk_state=$(_fleet_ecs_state_read "$_lk_file") || _lk_state=""
    if [ -z "$_lk_state" ]; then
      # Never read as "no state": that could create a second ticket.
      echo "fleet: epic cleanup sweep: the state file of ${epic_id} is not readable, nothing done" >&2
      return 0
    fi
  fi

  # 5. First enable: an epic complete before the flag was on is never swept.
  if [ -z "$_lk_state" ]; then
    if [ "${_FLEET_ECS_BASELINE_SCAN:-0}" = "1" ] || [ ! -e "$state_dir/cleanup-sweep-enabled-at" ]; then
      if declare -f epic_branch_children_done >/dev/null 2>&1 &&
        epic_branch_children_done "$epic_id" >/dev/null 2>&1; then
        _fleet_ecs_state_write "$_lk_file" baseline || true
      fi
      return 0
    fi
  fi

  # 6. A final state. `creating`, `created` and `failed` resume, and skip
  #    guards 7 to 9.
  case "$_lk_state" in
  baseline | none | done) return 0 ;;
  failed-final)
    _fleet_ecs_notify_final "$epic_id" "$state_dir" "$_lk_file"
    return 0
    ;;
  creating | created | failed) ;;
  "")
    # 7. The epic is dispatching.
    if [ "$(get_epic_manifest_field "$epic_id" dispatch 2>/dev/null)" != "true" ]; then
      return 0
    fi
    # 9a. An epic at Done gets nothing (read here because it is cheap).
    local _lk_stage=""
    _lk_stage=$(get_epic_manifest_field "$epic_id" stage 2>/dev/null) || {
      ! _fleet_manifest_refused $? || return 0
      _lk_stage=""
    }
    if [ "$_lk_stage" = "Done" ]; then
      return 0
    fi
    # 8. Every child is done.
    declare -f epic_branch_children_done >/dev/null 2>&1 || return 0
    epic_branch_children_done "$epic_id" >/dev/null 2>&1 || return 0
    # 9b. Already in acceptance: a person moved the epic on before the sweep.
    case "$_lk_stage" in
    Review | UAT)
      local _lk_notes=""
      _lk_notes=$(_fleet_ecs_note_count "$epic_id") || return 0
      if [ "$_lk_notes" -gt 0 ]; then
        _fleet_ecs_log "$state_dir" "skipped ${epic_id}: stage ${_lk_stage}, ${_lk_notes} review note(s), no cleanup ticket was created"
      fi
      _fleet_ecs_state_write "$_lk_file" none || true
      return 0
      ;;
    esac
    ;;
  *)
    echo "fleet: epic cleanup sweep: unknown state '${_lk_state}' for ${epic_id}, nothing done" >&2
    return 0
    ;;
  esac

  # A failed create waits until next_try_at (epoch seconds).
  if [ "$_lk_state" = "failed" ]; then
    local _lk_next="" _lk_now=""
    _lk_next=$(jq -r '.next_try_at // 0' "$_lk_file" 2>/dev/null) || _lk_next=0
    case "$_lk_next" in '' | *[!0-9]*) _lk_next=0 ;; esac
    _lk_now="${EPIC_CLEANUP_SWEEP_NOW:-}"
    case "$_lk_now" in '' | *[!0-9]*) _lk_now=$(date +%s) ;; esac
    if [ "$_lk_now" -lt "$_lk_next" ]; then
      return 0
    fi
  fi

  local _lk_sweep="" _lk_create=""
  _lk_sweep=$(_fleet_epic_cleanup_sweep_script) || _lk_sweep=""
  _lk_create=$(_fleet_epic_cleanup_sweep_create_sh) || _lk_create=""
  if [ -z "$_lk_sweep" ] || [ -z "$_lk_create" ]; then
    echo "fleet: epic cleanup sweep: epic-cleanup-sweep.sh or create.sh not found, nothing done for ${epic_id}" >&2
    return 0
  fi

  # The one call. Ticket dirs are looked up from the scanner's directory and
  # then REPOS_ROOT, as the walkthrough check does. Stdout is captured: the
  # scan's own stdout is the detector's JSON.
  local _lk_out="" _lk_rc=0
  _lk_out=$(EPIC_CLEANUP_SWEEP_CREATE_SH="${EPIC_CLEANUP_SWEEP_CREATE_SH:-$_lk_create}" \
    bash "$_lk_sweep" "$epic_id" --state-file "$_lk_file" --tickets-root "$PWD") || _lk_rc=$?
  if [ "$_lk_rc" -ne 0 ] || ! grep -q '^SWEEP=' <<<"$_lk_out"; then
    echo "fleet: epic cleanup sweep: the sweep for ${epic_id} gave no result (exit ${_lk_rc}), the next scan tries again" >&2
    return 0
  fi

  # The state file is the authority, not the SWEEP= line.
  _lk_state=$(_fleet_ecs_state_read "$_lk_file") || _lk_state=""
  if [ "$_lk_state" = "failed-final" ]; then
    _fleet_ecs_notify_final "$epic_id" "$state_dir" "$_lk_file"
  fi
  return 0
}

# _fleet_epic_cleanup_sweep_check <EPIC_ID> [workspace]  (epic-cleanup-sweep)
# Runs the cleanup sweep for one epic when it is due. Guards, in order
# (design D2): 1 the flag; 2 the caller is fleetd; 3 the epic id; 4 the
# environment; then, under the epic's lock: 5 first-enable baseline; 6 a
# final state; 7 dispatch=true; 8 every child done; 9 the stage.
#
# Called from _fleet_scan_epic_branch_ready right after the walkthrough
# check. Like it, this function prints nothing on stdout, always returns 0
# and never changes the scan's result.
_fleet_epic_cleanup_sweep_check() {
  local epic_id="${1:-}" workspace="${2:-}"
  [ -n "$epic_id" ] || return 0

  # 1. The flag.
  if [ "${FLEET_EPIC_CLEANUP_SWEEP:-false}" != "true" ]; then
    return 0
  fi
  # 2. Only fleetd's own scan creates a ticket or writes sweep state.
  if [ "${FLEETD_SCAN:-}" != "1" ]; then
    return 0
  fi
  # 3. The id goes into file names.
  case "$epic_id" in *[!A-Za-z0-9_-]*) return 0 ;; esac
  # 4. What create.sh needs. No state written, no attempt counted.
  if [ -z "${LINEAR_API_KEY:-}" ] || [ -z "${REPOS_ROOT:-}" ]; then
    echo "fleet: epic cleanup sweep: skipped for ${epic_id}, LINEAR_API_KEY and REPOS_ROOT must be set" >&2
    return 0
  fi

  [ -n "$workspace" ] || workspace=$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}" 2>/dev/null) || workspace=""
  local _ec_state_dir=""
  _ec_state_dir=$(_fleet_state_dir "$workspace" 2>/dev/null) || _ec_state_dir=""
  if [ -z "$_ec_state_dir" ] || [ ! -d "$_ec_state_dir" ]; then
    return 0
  fi
  command -v flock >/dev/null 2>&1 || return 0
  command -v jq >/dev/null 2>&1 || return 0

  # The lock covers everything from guard 5 on. A scan that cannot take it
  # skips the epic; the sweep script takes no lock of its own.
  (
    flock -n 9 || exit 0
    _fleet_ecs_locked "$epic_id" "$_ec_state_dir"
  ) 9>"$_ec_state_dir/${epic_id}-cleanup-sweep.lock" >&2 || true
  return 0
}

# Fleet-wide epic branch readiness scan. Runs once per fleet_detect_all call.
# Checks state:execution epics with Branch Directives: are all children Done?
# Usage: _fleet_scan_epic_branch_ready <workspace>
_fleet_scan_epic_branch_ready() {
  local workspace="${1:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"

  # Ensure linear-api.sh and epic-branch deps are available
  if ! declare -f get_issue >/dev/null 2>&1; then
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _lp=$(fleet_script_root_lib linear-api.sh); then source "$_lp/linear-api.sh"; fi
    else
      local _la_paths=("$HOME/.claude/skills/lib/linear-api.sh" "${_CONFIG_DIR}/../linear-api.sh")
      for _lp in "${_la_paths[@]}"; do
        [ -f "$_lp" ] && source "$_lp" && break
      done
    fi
  fi

  if ! declare -f get_issue >/dev/null 2>&1; then
    echo '{"severity":0,"findings":""}'
    return
  fi

  # Source epic branch deps if available. Two candidate locations — the
  # monorepo checkout (../../) and the installed plugin layout where the
  # ticket-auto-pipeline SessionStart hook syncs libs to ~/.claude/skills/lib.
  # Without the second, D-12 silently never fires in installed deployments.
  local _tap_lib
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if ! declare -f _parse_directive >/dev/null 2>&1; then
      if _tap_lib=$(fleet_script_root_lib planned-ticket-check.sh branch-directive-check.sh); then
        source "$_tap_lib/planned-ticket-check.sh"
        source "$_tap_lib/branch-directive-check.sh"
      fi
    fi
    if ! declare -f epic_branch_children_done >/dev/null 2>&1; then
      if _tap_lib=$(fleet_script_root_lib epic-branch.sh); then source "$_tap_lib/epic-branch.sh"; fi
    fi
  else
    for _tap_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
      if ! declare -f _parse_directive >/dev/null 2>&1; then
        [ -f "$_tap_lib/planned-ticket-check.sh" ] && source "$_tap_lib/planned-ticket-check.sh"
        [ -f "$_tap_lib/branch-directive-check.sh" ] && source "$_tap_lib/branch-directive-check.sh"
      fi
      if ! declare -f epic_branch_children_done >/dev/null 2>&1; then
        [ -f "$_tap_lib/epic-branch.sh" ] && source "$_tap_lib/epic-branch.sh"
      fi
      if declare -f epic_branch_children_done >/dev/null 2>&1; then
        break
      fi
    done
  fi
  # Fail loud, not silently: an un-sourceable helper must not degrade to
  # "never ready" (which reads as healthy-but-idle).
  if ! declare -f epic_branch_children_done >/dev/null 2>&1; then
    echo '{"severity":0,"findings":"epic-branch.sh not sourceable"}' >&2
    return
  fi
  # Repo enumeration must match dispatch's — source the shared helper.
  if ! declare -f _fleet_repos_under_root >/dev/null 2>&1; then
    local _dispatch_lib="${_CONFIG_DIR}/fleet-dispatch.sh"
    [ -f "$_dispatch_lib" ] && source "$_dispatch_lib"
  fi
  # One line per run of this detector when the read-only wrapper is missing
  # (an older pipeline lib): no repository is found then, and no integration
  # pull request is opened. Said once, not once per epic, and never silent.
  local _ebr_cg_said=0

  # tracker-planner-and-fallback-cutover (1.3, 3.11): manifest-only. No epic
  # manifests at all reads as a genuinely idle fleet, not a reason to fall
  # back to a live query.
  _fleet_epic_cleanup_sweep_scan_begin "$workspace"

  local _epic_ids
  _epic_ids=$(fleet_local_epics) || {
    _fleet_epic_cleanup_sweep_scan_end "$workspace"
    echo '{"severity":0,"findings":""}'
    return
  }

  local ready_count=0 ready_ids=""
  local epic_id

  while IFS= read -r epic_id; do
    [ -z "$epic_id" ] && continue

    # epic-walkthrough: before the stage and branch skips below, so it also
    # covers an epic at Review or UAT and an epic with no Branch Directive.
    _fleet_epic_walkthrough_check "$epic_id" "$workspace" >/dev/null || true

    # epic-cleanup-sweep: same place, so it also runs for an epic with no
    # Branch Directive. It may attach a cleanup ticket, which makes the
    # readiness check below false until that ticket is done.
    _fleet_epic_cleanup_sweep_check "$epic_id" "$workspace" >/dev/null || true

    # Never-regress short-circuit — manifest `stage` (tracker-approval-by-
    # script). An epic already past integration is never rescanned,
    # including its whole repo loop.
    local epic_stage
    epic_stage=$(get_epic_manifest_field "$epic_id" stage 2>/dev/null) || {
      ! _fleet_manifest_refused $? || continue
    }
    case "$epic_stage" in
    Review | UAT | Done) continue ;;
    esac

    # Branch Directive check — a non-empty `branch` field on the epic
    # manifest IS the directive (branch-resolve.sh already reads it
    # manifest-first the same way, :51-58); no description grep needed.
    local epic_branch
    epic_branch=$(get_epic_manifest_field "$epic_id" branch 2>/dev/null)
    [ -n "$epic_branch" ] || continue

    local children_json
    children_json=$(get_epic_manifest_field "$epic_id" children 2>/dev/null)
    [ -z "$children_json" ] && children_json='[]'

    # Readiness is delegated to the single canonical children-done helper
    # (epic-branch.sh) — called with EPIC_ID only, deliberately: its
    # 2-arg override form expects live Linear-shaped child objects
    # (.state.name/.labels.nodes[]), not the manifest's flat ID array, so
    # passing children_json here would silently break the readiness
    # check. With no second argument the helper reads the manifest
    # (children[] + each child's own pipeline-log terminal state) itself
    # — see 1.5's finding that this manifest-only path already exists.
    if epic_branch_children_done "$epic_id"; then
      ready_count=$((ready_count + 1))
      ready_ids="${ready_ids} ${epic_id}"

      # An unsettled cleanup sweep (state creating, created or failed) holds
      # the integration PR and the epic state advance: its ticket is not
      # attached yet, so readiness does not show it.
      if _fleet_epic_cleanup_sweep_holds "$epic_id" "$workspace"; then
        :
      elif [ "${FLEET_EPIC_AUTO_PR:-false}" = "true" ] && declare -f epic_branch_open_pr >/dev/null 2>&1; then
        local _ebr_repo
        local _ebr_pr_open=false
        if [ "${_FLEET_CONTROL_GIT_MISSING:-0}" = "1" ] && [ "$_ebr_cg_said" = 0 ]; then
          _ebr_cg_said=1
          echo "fleet-detect: CONTROL_GIT_UNAVAILABLE — lib/control-git.sh was not found (ticket-auto-pipeline 0.202.0 or newer is needed): no repository was read, so no integration pull request is opened and no epic state is advanced this cycle" >&2
        fi
        while IFS= read -r _ebr_repo; do
          [ -z "$_ebr_repo" ] && continue
          # Deliberately no cached children/description here — same
          # shape mismatch as above applies to epic_branch_open_pr's own
          # internal re-check. It live-fetches both itself when omitted.
          epic_branch_open_pr "$epic_id" "$_ebr_repo" "" "" >/dev/null 2>&1 || true
          if [ "${EPIC_BRANCH_PR_STATE:-none}" = "open" ]; then
            _ebr_pr_open=true
          fi
        done < <(_fleet_repos_under_root)

        if $_ebr_pr_open; then
          _fleet_advance_epic_state "$epic_id" "$children_json"
        fi
      fi
    fi
  done <<<"$_epic_ids"

  _fleet_epic_cleanup_sweep_scan_end "$workspace"

  local findings
  findings=$(echo "$ready_ids" | sed 's/^ //')

  if [ "$ready_count" -gt 0 ]; then
    echo "{\"severity\":1,\"findings\":\"${ready_count} epic(s) ready for integration PR: ${findings}\"}"
  else
    echo '{"severity":0,"findings":""}'
  fi
}

# D-18 (GitHub #342): per-ticket no-op wrapper, same convention as
# detect_initiative_dispatch/detect_epic_branch_ready — this is a fleet-wide
# detector; the real scan is _fleet_scan_stalled_approved_children, run once
# per fleet_detect_all call, not per ticket.
detect_stalled_approved_children() {
  echo "0"
}

# Linear states meaning "a human/automation just said this child should
# actively be moving" — not Backlog (fleet_dispatch_initiative's own Step 2
# population: undispatched, not yet started) and not Done (finished).
_FLEET_STALLED_APPROVED_STATES=" Ready Approve Review UAT "

# Fleet-wide stalled-approved-children scan. Runs once per fleet_detect_all
# call. GitHub #342: fleet_dispatch_initiative has exactly two ways a child
# gets scheduled — Step 2 enqueues `planned`+`Backlog` children (new tickets
# only), and Step 1.75 (fleet_reconcile_orphans) resumes a mid-flight child
# only when ITS PIPELINE LOG shows a crash/orphan/stall signature (a clean,
# deliberate gate-stop is correctly left alone). Neither path notices a
# child whose Linear state/labels were changed OUTSIDE the pipeline — e.g. a
# human amending acceptance criteria and re-approving directly via
# ticket-flow/the Linear API after a gate-stop — because that child's
# pipeline log never gains a resumable signature. Such a child sits at
# Ready/Approve/Review/UAT with the `approved` label, fully unblocked, with
# no worker and no queue entry, forever — and every ticket that names it in
# a `blocked-by:` label stays blocked right alongside it.
#
# This scan closes that gap as a THIRD, independent detector rather than
# folding the behavior into `/dispatch`'s default (see the GitHub issue's
# "why not" section): flagging is unconditional (severity 1, WARN), matching
# every other detector in this file; auto-resuming is opt-in via
# FLEET_AUTO_RESUME_STALLED, mirroring FLEET_EPIC_AUTO_PR's exact
# detect-then-optionally-actuate shape (see _fleet_scan_epic_branch_ready
# above) so a diagnostic `/dispatch` call never gains an unconditional side
# effect of starting new implementation work on a ticket nobody just decided
# to move forward.
# Usage: _fleet_scan_stalled_approved_children [workspace]
# Per-child readiness + liveness + queue check + opt-in actuation, shared by
# both the manifest-population loop and the live-population loop below (D-18,
# tracker-planner-and-fallback-cutover 1.4) so the two paths differ only in
# how they learn a child's id/state, never in what happens once they have it.
#
# Relies on bash's dynamic (call-stack) local scoping: called only from
# inside _fleet_scan_stalled_approved_children, it reads/writes that
# function's own locals (stalled_count, stalled_ids, resumed_ids,
# queue_file, store_ready, in_flight_tids, auto_resume, workspace) rather
# than redeclaring them — there is exactly one copy of each, in the caller.
#
# Usage: _fleet_sa_process_child <child_id> <child_state> <epic_id>
_fleet_sa_process_child() {
  local child_id="$1" child_state="$2" epic_id="$3"

  # State must be one that means "actively supposed to be moving" — not
  # Backlog (Step 2's own population), not Done (finished), not some other
  # custom state a workspace might define.
  case "$_FLEET_STALLED_APPROVED_STATES" in
  *" $child_state "*) ;;
  *) return 0 ;;
  esac

  # tracker-approval-by-script: the manifest's approved+stage fields are
  # what the state machine actually requires to reach Ready via the real
  # Approve->Ready trigger (workflow.json) — no tracker label read, no
  # fallback. Same two-factor shape as gate-check.sh's checks: a child
  # never approved (Approve state, or a hand-moved ticket outside the
  # automated flow entirely) fails this and is correctly left unflagged as
  # an AUTOMATION concern. implement-complete clears `approved` on the way
  # to Review, so this is naturally dormant for Review/UAT states — parity
  # with the label it replaces, which the same trigger also stripped.
  local _sa_approved _sa_approved_rc=0 _sa_stage=""
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    _sa_approved=$(get_ticket_manifest_field "$child_id" approved 2>/dev/null) || _sa_approved_rc=$?
  else
    _sa_approved_rc=1
  fi
  if [ "$_sa_approved_rc" -eq 0 ] && [ "$_sa_approved" = "true" ]; then
    _sa_stage=$(get_ticket_manifest_field "$child_id" stage 2>/dev/null) || true
  fi
  if [ "$_sa_approved_rc" -ne 0 ] || [ "$_sa_approved" != "true" ] || [ "$_sa_stage" != "Ready" ]; then
    return 0
  fi

  # Readiness gate (dor-readiness-gate-foundation, task 7.4): a not-ready
  # child has a deterministic reason for not running — reporting it as
  # stalled, or auto-resuming it, would be wrong. ensure_ticket_readiness
  # self-heals a never-scanned child (computes and caches a verdict on first
  # touch), never a bare read of a possibly-absent `ready` field. Stale/
  # blocking-sibling reporting (task 7.5) is evaluated only for a child that
  # fails this check — a ready child is reported exactly as today.
  local _sa_readiness_rc=0
  if declare -f ensure_ticket_readiness >/dev/null 2>&1; then
    ensure_ticket_readiness "$child_id" >/dev/null 2>&1 || _sa_readiness_rc=$?
  fi
  if [ "$_sa_readiness_rc" != "0" ]; then
    _fleet_sa_report_not_ready "$child_id" "$epic_id" "$workspace"
    return 0
  fi

  # Live worker, preferring the fleet state store (authoritative — fleetd
  # is its sole writer) and falling back to the same file-based liveness
  # checks dispatch itself uses when no store is available, so this
  # detector still functions on a host with no fleetd/sqlite3.
  if [ "$store_ready" -eq 0 ]; then
    if grep -qx "$child_id" <<<"$in_flight_tids"; then
      return 0
    fi
  else
    if declare -f _fleet_tid_live >/dev/null 2>&1 && _fleet_tid_live "$child_id"; then
      return 0
    fi
    if declare -f _registry_pid_alive >/dev/null 2>&1 && _registry_pid_alive "$child_id" "$workspace"; then
      return 0
    fi
  fi

  # Pending spawn-queue entry — a worker is about to pick this ticket up.
  if declare -f _queue_has_ticket >/dev/null 2>&1 && _queue_has_ticket "$child_id" "$queue_file"; then
    return 0
  fi

  stalled_count=$((stalled_count + 1))
  stalled_ids="${stalled_ids} ${child_id}"

  # Actuation: opt-in, mirrors FLEET_EPIC_AUTO_PR's shape exactly (see
  # _fleet_scan_epic_branch_ready above). Reuses _reconcile_entry
  # (fleet-reconcile.sh) — the SAME entry-building function the existing
  # manual-requeue/campaign-resume workaround already uses — so an
  # auto-resumed stalled child gets identical fence-aware generation
  # continuity instead of a hand-rolled duplicate that could drift from it.
  # dispatch_type stays "initial", matching every other entry this
  # codebase writes (there is no "resume" dispatch_type anywhere in this
  # codebase — resume vs. fresh dispatch is distinguished by the `reason`
  # string only, never by dispatch_type).
  #
  # With two users the manifest above is a worker's word, so only a ticket
  # fleetd started before is resumed; the finding names the others.
  if [ "$auto_resume" = "true" ] && fleet_two_user; then
    local _sa_record=0
    fleet_started_before "$child_id" || _sa_record=$?
    if [ "$_sa_record" -eq 1 ]; then
      never_started_ids="${never_started_ids} ${child_id}"
      return 0
    elif [ "$_sa_record" -ne 0 ]; then
      no_record_ids="${no_record_ids} ${child_id}"
      return 0
    fi
  fi
  if [ "$auto_resume" = "true" ] && declare -f _reconcile_entry >/dev/null 2>&1 && declare -f _fleet_queue_append >/dev/null 2>&1; then
    local _sa_entry
    _sa_entry=$(_reconcile_entry "$child_id" "stalled-approved-resume from ${epic_id}" "$(_fleet_state_dir "$workspace")")
    if _fleet_queue_append "$_sa_entry" "$queue_file" >/dev/null 2>&1; then
      resumed_ids="${resumed_ids} ${child_id}"
    fi
  fi
}

# _fleet_sa_report_not_ready <child_id> <epic_id> <workspace>
# dor-readiness-gate-foundation task 7.5: distinct finding text for a
# not-ready child that has been not-ready for longer than
# FLEET_READY_STALE_HOURS (default 48), or that is named in a sibling's
# blocked_by array — a not-ready ticket with neither trait is silently
# skipped (task 7.4's "not reported as stalled" behavior, unchanged).
# Severity is never raised by this function; both callers of
# _fleet_scan_stalled_approved_children's aggregate treat a readiness finding
# the same WARN-capped way as a stalled-child finding (design.md Decision 10:
# "a not-ready ticket has no process to kill").
#
# `ready.checked_at` is the manifest's own timestamp for when the cached
# verdict was computed — ensure_ticket_readiness (Decision 3) only computes
# once and trusts the cache thereafter, so this timestamp is frozen at "first
# found not-ready" until something re-scans, making it a valid proxy for
# staleness age without a second piece of state to track.
#
# Relies on the same dynamic (call-stack) local scoping as
# _fleet_sa_process_child: reads/writes the caller's own
# ready_stale_ids/ready_blocking_ids locals.
_fleet_sa_report_not_ready() {
  local child_id="$1" epic_id="$2" workspace="$3"

  local stale_threshold_secs=$(((${FLEET_READY_STALE_HOURS:-48}) * 3600))
  local ready_json checked_at="" checked_epoch=0 now_epoch age_secs=0
  ready_json=$(get_ticket_manifest_field "$child_id" ready 2>/dev/null) || ready_json=""
  if [ -n "$ready_json" ]; then
    checked_at=$(echo "$ready_json" | jq -r '.checked_at // empty' 2>/dev/null)
  fi
  now_epoch=$(date -u +%s)
  if [ -n "$checked_at" ]; then
    checked_epoch=$(date -u -d "$checked_at" +%s 2>/dev/null || echo 0)
    [ "$checked_epoch" -gt 0 ] && age_secs=$((now_epoch - checked_epoch))
  fi
  local is_stale=false
  [ "$age_secs" -ge "$stale_threshold_secs" ] && is_stale=true

  # Blocking-sibling: is this not-ready child named in another child-of-the-
  # same-epic's blocked_by array? Scoped to the epic — the same population
  # this detector already enumerates — rather than a fleet-wide scan.
  local is_blocking=false
  local _sib_children _sib_id _sib_blocked
  _sib_children=$(get_epic_manifest_field "$epic_id" children 2>/dev/null)
  [ -z "$_sib_children" ] && _sib_children='[]'
  while IFS= read -r _sib_id; do
    [ -z "$_sib_id" ] && continue
    [ "$_sib_id" = "$child_id" ] && continue
    _sib_blocked=$(get_ticket_manifest_field "$_sib_id" blocked_by 2>/dev/null)
    [ -z "$_sib_blocked" ] && continue
    if echo "$_sib_blocked" | jq -e --arg c "$child_id" 'type == "array" and (index($c) != null)' >/dev/null 2>&1; then
      is_blocking=true
      break
    fi
  done < <(echo "$_sib_children" | jq -r '.[]?' 2>/dev/null)

  [ "$is_stale" = "true" ] || [ "$is_blocking" = "true" ] || return 0

  local _sa_state_dir
  _sa_state_dir=$(_fleet_state_dir "$workspace")

  if [ "$is_stale" = "true" ]; then
    ready_stale_ids="${ready_stale_ids} ${child_id}"
    if declare -f fleet_notify_readiness >/dev/null 2>&1; then
      fleet_notify_readiness "$child_id" "$_sa_state_dir" "stale" >/dev/null 2>&1 || true
    fi
  fi
  if [ "$is_blocking" = "true" ]; then
    ready_blocking_ids="${ready_blocking_ids} ${child_id}"
    if declare -f fleet_notify_readiness >/dev/null 2>&1; then
      fleet_notify_readiness "$child_id" "$_sa_state_dir" "blocking-sibling" >/dev/null 2>&1 || true
    fi
  fi
}

_fleet_scan_stalled_approved_children() {
  local workspace="${1:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"

  # Queue inspection (_queue_has_ticket/_fleet_queue_append), liveness
  # fallback (_fleet_tid_live/_registry_pid_alive) and the actuation entry
  # builder (_reconcile_entry, via fleet-dispatch.sh's own sourcing of
  # fleet-reconcile.sh) all live in fleet-dispatch.sh — same two-candidate
  # sourcing convention _fleet_scan_epic_branch_ready uses for
  # _fleet_repos_under_root above.
  if ! declare -f _fleet_queue_append >/dev/null 2>&1; then
    local _sa_dispatch_lib="${_CONFIG_DIR}/fleet-dispatch.sh"
    [ -f "$_sa_dispatch_lib" ] && source "$_sa_dispatch_lib"
  fi

  # manifest-read.sh backs both the population enumeration (fleet_local_epics)
  # and the approval decision read in _fleet_sa_process_child.
  if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    local _sa_tap_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _sa_tap_lib=$(fleet_script_root_lib manifest-read.sh); then source "$_sa_tap_lib/manifest-read.sh"; fi
    else
      for _sa_tap_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        [ -f "$_sa_tap_lib/manifest-read.sh" ] && source "$_sa_tap_lib/manifest-read.sh" && break
      done
    fi
  fi

  # dor-check.sh backs the readiness gate in _fleet_sa_process_child (task
  # 7.4) — same two-candidate guard-source convention as manifest-read.sh
  # just above.
  if ! declare -f ensure_ticket_readiness >/dev/null 2>&1; then
    local _sa_dor_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _sa_dor_lib=$(fleet_script_root_lib dor-check.sh); then source "$_sa_dor_lib/dor-check.sh"; fi
    else
      for _sa_dor_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        [ -f "$_sa_dor_lib/dor-check.sh" ] && source "$_sa_dor_lib/dor-check.sh" && break
      done
    fi
  fi

  # fleet-notify.sh backs the stale/blocking-sibling active push in
  # _fleet_sa_report_not_ready (task 7.9) — same guard-source pattern
  # fleet-reconcile.sh already uses for fleet_notify_worker_event.
  if ! declare -f fleet_notify_readiness >/dev/null 2>&1; then
    [ -f "${_CONFIG_DIR}/fleet-notify.sh" ] && source "${_CONFIG_DIR}/fleet-notify.sh"
  fi

  local auto_resume="${FLEET_AUTO_RESUME_STALLED:-false}"
  local stalled_count=0
  local stalled_ids=""
  local resumed_ids=""
  local never_started_ids="" no_record_ids="" _FLEET_STARTED=""
  if [ "$auto_resume" = "true" ] && fleet_two_user; then
    _FLEET_STARTED=$(fleet_started_snapshot)
  fi
  local ready_stale_ids=""
  local ready_blocking_ids=""
  local queue_file
  queue_file=$(_fleet_queue_file "$workspace")
  local store_ready=1
  if declare -f fleet_store_ready >/dev/null 2>&1 && fleet_store_ready "$workspace"; then
    store_ready=0
  fi
  local in_flight_tids=""
  if [ "$store_ready" -eq 0 ] && declare -f fleet_store_in_flight >/dev/null 2>&1; then
    in_flight_tids=$(fleet_store_in_flight "$workspace" 2>/dev/null)
  fi

  # tracker-planner-and-fallback-cutover (1.4, 3.11): manifest-only. No epic
  # manifests at all reads as a genuinely idle fleet, not a reason to fall
  # back to a live query — this engine ACTUATES (FLEET_AUTO_RESUME_STALLED
  # enqueues a resume) so its population must be trustworthy either way.
  local _epic_ids
  _epic_ids=$(fleet_local_epics) || {
    echo '{"severity":0,"findings":""}'
    return
  }

  local epic_id

  while IFS= read -r epic_id; do
    [ -z "$epic_id" ] && continue

    local children_json child_id child_state
    children_json=$(get_epic_manifest_field "$epic_id" children 2>/dev/null)
    [ -z "$children_json" ] && children_json='[]'

    while IFS= read -r child_id; do
      [ -z "$child_id" ] && continue
      child_state=$(get_ticket_manifest_field "$child_id" stage 2>/dev/null)
      _fleet_sa_process_child "$child_id" "$child_state" "$epic_id"
    done < <(echo "$children_json" | jq -r '.[]?' 2>/dev/null)
  done <<<"$_epic_ids"

  local stalled_text=""
  if [ "$stalled_count" -gt 0 ]; then
    local findings
    findings=$(echo "$stalled_ids" | sed 's/^ //')
    if [ "$auto_resume" = "true" ] && [ -n "$resumed_ids" ]; then
      local resumed_findings
      resumed_findings=$(echo "$resumed_ids" | sed 's/^ //')
      stalled_text="${stalled_count} stalled approved child(ren): ${findings} — auto-resumed: ${resumed_findings}"
    else
      stalled_text="${stalled_count} stalled approved child(ren): ${findings}"
    fi
    if [ -n "$never_started_ids" ]; then
      stalled_text="${stalled_text} — not resumed, never started by fleetd (a person dispatches the epic):${never_started_ids}"
    fi
    if [ -n "$no_record_ids" ]; then
      stalled_text="${stalled_text} — not resumed this scan, no answer from fleetd's own record:${no_record_ids}"
    fi
  fi

  # Stale/blocking-sibling readiness findings (task 7.5) — distinct text,
  # same WARN-capped severity, never folded into stalled_count (a not-ready
  # child is never reported as stalled).
  local readiness_text=""
  if [ -n "$ready_stale_ids" ]; then
    readiness_text="stale not-ready: $(echo "$ready_stale_ids" | sed 's/^ //')"
  fi
  if [ -n "$ready_blocking_ids" ]; then
    local blocking_text
    blocking_text="blocking-sibling not-ready: $(echo "$ready_blocking_ids" | sed 's/^ //')"
    readiness_text="${readiness_text}${readiness_text:+ | }${blocking_text}"
  fi

  local combined="${stalled_text}${stalled_text:+${readiness_text:+ | }}${readiness_text}"
  if [ -z "$combined" ]; then
    echo '{"severity":0,"findings":""}'
    return
  fi
  echo "{\"severity\":1,\"findings\":\"${combined}\"}"
}

# Fleet-wide blocked-by scan. Runs once per fleet_detect_all call.
# Checks all active tickets for resolved blocked-by dependencies.
# Usage: _fleet_scan_blocked_by <workspace>
_fleet_scan_blocked_by() {
  local workspace="${1:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"

  # tracker-planner-and-fallback-cutover (3.8): detect_blocked_by is
  # manifest-only now — no linear-api.sh sourcing needed here at all. A
  # ticket with no manifest degrades to OBSERVE (per-ticket, in
  # detect_blocked_by itself), not a fleet-wide bail-out.
  if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    local _tap_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _tap_lib=$(fleet_script_root_lib manifest-read.sh); then source "$_tap_lib/manifest-read.sh"; fi
    else
      for _tap_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        [ -f "$_tap_lib/manifest-read.sh" ] && source "$_tap_lib/manifest-read.sh" && break
      done
    fi
  fi

  # Scan all active pipeline logs and check each ticket's blocked-by status
  local unblocked_tids=""
  local unblocked_count=0

  for log_file in "$workspace"/*-pipeline.log; do
    declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file" && continue
    [ -f "$log_file" ] || continue
    local tid
    tid=$(basename "$log_file" | sed 's/-pipeline.log$//')
    [ -z "$tid" ] && continue

    # Skip genuinely finished pipelines. A held ticket is not terminal — it
    # is waiting on a human — so it still has its blocked-by status checked;
    # this detector never auto-acts (WARN-only, fleet-wide finding), so
    # there is no kill/restart risk in scanning it.
    _pipeline_genuinely_terminal "$tid" "$workspace" && continue

    local sev
    sev=$(detect_blocked_by "$tid" "$workspace")
    if [ "$sev" -ge 1 ]; then
      unblocked_tids="${unblocked_tids} ${tid}"
      unblocked_count=$((unblocked_count + 1))
    fi
  done

  if [ "$unblocked_count" -gt 0 ]; then
    local findings
    findings="$(echo "$unblocked_tids" | sed 's/^ //')"
    echo "{\"severity\":1,\"findings\":\"${unblocked_count} unblocked: ${findings}\"}"
  else
    echo '{"severity":0,"findings":""}'
  fi
}

# ── Diagnostic context extraction ────────────────────────────────────────────────
# Reads: last 3 fail entries + last 5 RETRO hints from Claude log,
#        last 20 lines from agent output log if it exists.
# Usage: extract_diagnostics <tid> <phase> <workspace>
extract_diagnostics() {
  local tid="$1"
  local phase="${2:-}"
  local workspace="${3:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local claude_log="${workspace}/${tid}-claude.log"
  local agent_log=""

  # Agent output log — try to find matching phase
  if [ -n "$phase" ]; then
    agent_log="${workspace}/${tid}-${phase}-agent.log"
  fi

  echo "--- diagnostics for ${tid} ---"

  # Last 3 fail entries from Claude log
  local claude_view
  wz_view "$claude_log" || echo "  (${tid}-claude.log: refused, not read)"
  claude_view="$_WZ_PATH"
  if [ -f "$claude_view" ]; then
    echo "  last_fail_entries:"
    command grep '|fail|' "$claude_view" 2>/dev/null | tail -3 | while IFS= read -r l; do
      echo "    - $l"
    done || echo "    (none)"
  fi

  # Last 5 RETRO hints
  if [ -f "$claude_view" ]; then
    echo "  retro_hints:"
    command grep '|RETRO|hint|' "$claude_view" 2>/dev/null | tail -5 | while IFS= read -r l; do
      echo "    - $l"
    done || echo "    (none)"
  fi

  # Last 20 lines of agent output log
  if [ -n "$agent_log" ] && wz_view "$agent_log" && [ -f "$agent_log" ]; then
    echo "  agent_output (${tid}-${phase}-agent.log):"
    tail -20 "$_WZ_PATH" 2>/dev/null | while IFS= read -r l; do
      echo "    | $l"
    done
  fi

  echo "--- end diagnostics ---"
}

# ── Workspace guard ──────────────────────────────────────────────────────────────
# A misconfigured fleet and an idle fleet look identical from the aggregator's
# point of view: both produce zero pipeline rows. The difference is whether the
# directory is there at all. With no absolute FLEET_PIPELINE_LOG_DIR and no
# log-dir anchor ($REPOS_ROOT/.ticket-auto/log-dir, state-root-anchor) the
# default is the *relative* path ./logs, so a fleetd started from the wrong working directory silently
# monitors nothing and reports a clean bill of health forever — the worst
# possible failure mode for a health monitor.
#
# Emits {"severity":N,"findings":"..."} — WARN (1) when the directory cannot be
# read, silent (0) when it exists and is simply idle.
_fleet_workspace_guard() {
  local workspace="${1:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local configured="${FLEET_PIPELINE_LOG_DIR:-}"
  local origin _anchor_file=""
  if declare -f ticket_log_dir_anchor_file >/dev/null 2>&1; then
    _anchor_file=$(ticket_log_dir_anchor_file 2>/dev/null) || _anchor_file=""
  fi
  if [[ "$configured" == /* ]]; then
    origin="FLEET_PIPELINE_LOG_DIR=${configured}"
  elif [ -n "$_anchor_file" ] && [ "$(fleet_log_dir_or "")" = "$workspace" ]; then
    origin="anchored in ${_anchor_file}"
  elif [ -n "$configured" ]; then
    origin="FLEET_PIPELINE_LOG_DIR=${configured}"
  else
    origin="FLEET_PIPELINE_LOG_DIR unset — default ./logs resolved against $(pwd)"
  fi

  if [ ! -e "$workspace" ]; then
    echo "{\"severity\":1,\"findings\":\"pipeline log directory does not exist: ${workspace} (${origin}). The fleet is monitoring nothing.\"}"
    return
  fi

  if [ ! -d "$workspace" ]; then
    echo "{\"severity\":1,\"findings\":\"pipeline log path is not a directory: ${workspace} (${origin}).\"}"
    return
  fi

  if [ ! -r "$workspace" ] || [ ! -x "$workspace" ]; then
    echo "{\"severity\":1,\"findings\":\"pipeline log directory is not readable: ${workspace} (${origin}).\"}"
    return
  fi

  # Exists and is readable. Zero logs here is a genuinely idle fleet, which is a
  # normal state and stays silent — warning on it would train operators to
  # ignore this detector.
  echo '{"severity":0,"findings":""}'
}

# ── Aggregator ───────────────────────────────────────────────────────────────────
# Enumerates active pipeline logs and runs every registered detector: 8
# legacy per-ticket detectors + planner_feedback + blocked_by +
# initiative_dispatch + epic_branch_ready + runaway_calls + human_hold +
# workspace_config + stalled_approved_children. Detectors 9-10 run
# per-ticket; 10-13 and 18 have fleet-wide scans collected into the
# fleet_wide array; human_hold runs only inside the held-ticket branch (see
# fleet-controller/CLAUDE.md's detector table for the current count — this
# comment deliberately does not restate it).
# Outputs JSON results array.
# Usage: fleet_detect_all <workspace>
fleet_detect_all() {
  local workspace="${1:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"

  # The guard runs before the directory check, not after it: a missing workspace
  # is exactly the case it exists to report, and the old early return discarded
  # that fact silently.
  local ws_json ws_sev ws_findings
  ws_json=$(_fleet_workspace_guard "$workspace")
  ws_sev=$(echo "$ws_json" | jq -r '.severity // 0')
  ws_findings=$(echo "$ws_json" | jq -r '.findings // ""')

  if [ ! -d "$workspace" ]; then
    local ws_entry
    ws_entry=$(jq -nc \
      --arg name "detect_workspace_config" \
      --argjson severity "$ws_sev" \
      --arg findings "$ws_findings" \
      --arg type "fleet-wide" \
      '{name: $name, severity: $severity, findings: $findings, type: $type}')
    jq -nc \
      --argjson fleet_wide "[$ws_entry]" \
      --argjson warn "$ws_sev" \
      '{pipelines: [], fleet_wide: $fleet_wide, summary: {total: 0, healthy: 0, warn: $warn, kill: 0, restart: 0}, attention: []}'
    return
  fi

  local results="["
  local first=true
  local attention="["
  local att_first=true
  local total=0 healthy=0 warn=0 kill=0 restart=0
  local unreadable="["
  local unr_first=true

  # One look per log per scan: the engines below run in subshells of this
  # shell and take the answer from here (fleet-log-dir.sh).
  declare -f fleet_log_scan >/dev/null 2>&1 && fleet_log_scan begin
  declare -f fleet_view_scan >/dev/null 2>&1 && fleet_view_scan "$workspace"
  local _FLEET_HELD=""
  if _fleet_holds_in_store; then
    _FLEET_HELD=$(fleet_held_snapshot "$workspace")
  fi
  # One read of fleetd's spawn queue per scan, and with two users one
  # question to the spawner, asked only when something is queued.
  local _FLEET_QUEUED _FLEET_WORKERS="${_FLEET_WORKERS:-}"
  _FLEET_QUEUED=$(fleet_queued_snapshot "$workspace")
  if [ "$_FLEET_QUEUED" != "|" ] && [ -z "$_FLEET_WORKERS" ] &&
    declare -f fleet_two_user >/dev/null 2>&1 && fleet_two_user &&
    declare -f fleet_workers_snapshot >/dev/null 2>&1; then
    _FLEET_WORKERS=$(fleet_workers_snapshot)
  fi

  # Find all unique ticket IDs from pipeline logs (exclude completed ones)
  for log_file in "$workspace"/*-pipeline.log; do
    # A log this side does not read (a link, a FIFO, a directory, a file it
    # cannot open, a file over the read limit) is no
    # decision: no detector runs, it is in no count, and it is listed once
    # under `log_unreadable` so a person sees it.
    if declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file"; then
      local unr_tid unr_reason
      unr_tid=$(basename "$log_file" | sed 's/-pipeline.log$//')
      [[ "$unr_tid" =~ ^[A-Za-z0-9_-]+$ ]] || continue
      unr_reason=$(fleet_log_refused_reason "$log_file")
      echo "fleet_detect_all: log unreadable (${unr_reason}), no detector run: ${unr_tid}-pipeline.log" >&2
      [ "$unr_first" = "false" ] && unreadable="$unreadable,"
      unr_first=false
      unreadable="${unreadable}$(jq -nc --arg tid "$unr_tid" --arg reason "$unr_reason" \
        '{tid: $tid, reason: $reason, file: ($tid + "-pipeline.log")}')"
      continue
    fi
    [ -f "$log_file" ] || continue

    local tid
    tid=$(basename "$log_file" | sed 's/-pipeline.log$//')
    [ -z "$tid" ] && continue

    # Skip logs older than FLEET_MAX_LOG_AGE_HOURS when configured
    if [ -n "${FLEET_MAX_LOG_AGE_HOURS:-}" ]; then
      local log_mtime now_epoch max_age_secs
      log_mtime=$(stat -c %Y "$log_file" 2>/dev/null || echo "0")
      now_epoch=$(date -u +%s)
      max_age_secs=$((FLEET_MAX_LOG_AGE_HOURS * 3600))
      if [ "$((now_epoch - log_mtime))" -ge "$max_age_secs" ]; then
        continue
      fi
    fi

    # Skip pipelines that are genuinely finished (completed, stopped, or
    # dead-lettered) — nothing left to watch. A held ticket is NOT
    # genuinely terminal (it is waiting on a human, not the pipeline), so
    # it stays in the sweep below rather than being exempted from every
    # detector — a raw `META|outcome|` grep here previously treated
    # "held: gate" the same as "completed:" and exempted every held ticket
    # from all 11 detectors; one sat unanswered for 160h with no alert.
    if _pipeline_genuinely_terminal "$tid" "$workspace"; then
      # PO-5: no detector runs on it, but a stopped or dead-lettered
      # pipeline must stay visible — it is waiting on a person.
      local att_entry
      att_entry=$(_pipeline_attention_entry "$tid" "$workspace" 2>/dev/null || true)
      if [ -n "$att_entry" ]; then
        [ "$att_first" = "false" ] && attention="$attention,"
        att_first=false
        attention="$attention$att_entry"
      fi
      continue
    fi

    total=$((total + 1))

    # Run all per-ticket detectors, collect max severity
    local s1 s2 s3 s4 s5 s6 s7 s8 s9 s10 s11 s12 s13 s14 s15 max_sev anomaly_types
    local queued_wait=false
    if _pipeline_is_held "$tid" "$workspace"; then
      # The router has already exited cleanly for a held ticket — no live
      # process, no open bracket, no heartbeat. The other detectors
      # assume an actively running pipeline and would false-positive
      # (stalls/zombies/loops in particular) within minutes of a clean
      # hold. Only detect_abandoned's held-aware branch and
      # detect_human_hold (both WARN-capped, no kill/restart) are
      # meaningful here.
      s1=0
      s2=0
      s3=0
      s4=0
      s5=$(detect_abandoned "$tid" "$workspace")
      s6=0
      s7=0
      s8=0
      s9=0
      s10=0
      s11=0
      s12=$(detect_human_hold "$tid" "$workspace")
      # A held ticket has no live process and no open spawn bracket — the
      # router exited cleanly when the agent asked — so there is nothing
      # for the current-bracket scope to find here, same reasoning as
      # s1-s4/s6-s11 above.
      s13=0
      s14=0
      # Outbox staleness is a property of the outbox/cursor files, not of a
      # live process — meaningful for a held ticket exactly as for a
      # running one.
      s15=$(detect_outbox_staleness "$tid" "$workspace")
    elif _pipeline_queued_since "$tid" "$workspace" >/dev/null; then
      # Waiting in fleetd's spawn queue with no worker: no process to
      # watch, as for a hold. Only detect_abandoned's queued branch (WARN
      # after FLEET_ABANDON_WARN_HOURS of waiting, never a kill or a
      # restart) and the outbox check run.
      queued_wait=true
      s1=0
      s2=0
      s3=0
      s4=0
      s5=$(detect_abandoned "$tid" "$workspace")
      s6=0
      s7=0
      s8=0
      s9=0
      s10=0
      s11=0
      s12=0
      s13=0
      s14=0
      s15=$(detect_outbox_staleness "$tid" "$workspace")
    else
      s1=$(detect_phase_failures "$tid" "$workspace")
      s2=$(detect_stalls "$tid" "$workspace")
      s3=$(detect_zombies "$tid" "$workspace")
      s4=$(detect_loops "$tid" "$workspace")
      s5=$(detect_abandoned "$tid" "$workspace")
      s6=$(detect_flow_failures "$tid" "$workspace")
      s7=$(detect_auto_mode_blocks "$tid" "$workspace")
      s8=$(detect_tool_errors "$tid" "$workspace")
      s9=$(detect_planner_feedback "$tid" "$workspace")
      s10=$(detect_epic_branch_ready "$tid" "$workspace")
      s11=$(detect_runaway_calls "$tid" "$workspace")
      s12=0
      s13=$(detect_observer_findings "$tid" "$workspace")
      s14=$(detect_worker_api_errors "$tid" "$workspace")
      s15=$(detect_outbox_staleness "$tid" "$workspace")
    fi

    max_sev=0
    anomaly_types=""

    for s in "$s1" "$s2" "$s3" "$s4" "$s5" "$s6" "$s7" "$s8" "$s9" "$s10" "$s11" "$s12" "$s13" "$s14" "$s15"; do
      [ "$s" -gt "$max_sev" ] && max_sev="$s"
    done

    # Collect anomaly type labels
    [ "$s1" -ge 1 ] && anomaly_types="${anomaly_types} phase-failure(S${s1})"
    [ "$s2" -ge 1 ] && anomaly_types="${anomaly_types} stall(S${s2})"
    [ "$s3" -ge 1 ] && anomaly_types="${anomaly_types} zombie(S${s3})"
    [ "$s4" -ge 1 ] && anomaly_types="${anomaly_types} loop(S${s4})"
    # s5 of a ticket waiting in the spawn queue is its wait, not abandonment.
    local s5_label=abandoned
    if [ "$queued_wait" = true ]; then s5_label=queued-wait; fi
    [ "$s5" -ge 1 ] && anomaly_types="${anomaly_types} ${s5_label}(S${s5})"
    [ "$s6" -ge 1 ] && anomaly_types="${anomaly_types} flow-failure(S${s6})"
    [ "$s7" -ge 1 ] && anomaly_types="${anomaly_types} auto-block(S${s7})"
    [ "$s8" -ge 1 ] && anomaly_types="${anomaly_types} tool-errors(S${s8})"
    [ "$s9" -ge 1 ] && anomaly_types="${anomaly_types} planner-feedback(S${s9})"
    [ "$s10" -ge 1 ] && anomaly_types="${anomaly_types} epic-branch-ready(S${s10})"
    [ "$s11" -ge 1 ] && anomaly_types="${anomaly_types} runaway-calls(S${s11})"
    [ "$s12" -ge 1 ] && anomaly_types="${anomaly_types} human-hold(S${s12})"
    [ "$s13" -ge 1 ] && anomaly_types="${anomaly_types} observer-findings(S${s13})"
    [ "$s14" -ge 1 ] && anomaly_types="${anomaly_types} worker-api-error(S${s14})"
    [ "$s15" -ge 1 ] && anomaly_types="${anomaly_types} outbox-stale(S${s15})"
    anomaly_types=$(echo "$anomaly_types" | sed 's/^ //')

    # The spawn queue was not read this scan (a busy lock, a failed read):
    # a ticket with no worker may be one that only waits for a slot, so it
    # gets no more than a WARN until a scan reads the queue (no kill, no
    # finalize). A ticket whose worker runs or may run is judged as usual.
    local q_rc=0
    if [ "$_FLEET_QUEUED" = unknown ] && [ "$max_sev" -gt 1 ]; then
      _pipeline_queued_since "$tid" "$workspace" >/dev/null || q_rc=$?
    fi
    if [ "$q_rc" -eq 2 ]; then
      max_sev=1
      anomaly_types="${anomaly_types} capped at warn (spawn queue not read this scan)"
    fi

    # Cap severity at 2 (KILL) when auto-restart is disabled
    if [ "$max_sev" -eq 3 ] && [ "${FLEET_AUTO_RESTART:-false}" != "true" ]; then
      max_sev=2
      anomaly_types="${anomaly_types} restart degraded to kill (auto-restart disabled)"
    fi

    # Get current phase from last pipeline log line
    local phase
    phase=$(_last_field "$log_file" 2)

    # Get last heartbeat age
    local hb_file="${workspace}/${tid}-heartbeat.log"
    local hb_age
    hb_age=$(_last_entry_age_secs "$hb_file")

    # Build JSON entry
    [ "$first" = "false" ] && results="$results,"
    first=false

    local entry
    entry=$(jq -nc \
      --arg tid "$tid" \
      --arg phase "${phase:-unknown}" \
      --argjson severity "$max_sev" \
      --arg anomalies "${anomaly_types:-none}" \
      --argjson hb_age "$hb_age" \
      --arg type "pipeline" \
      '{tid: $tid, phase: $phase, severity: $severity, anomalies: $anomalies, hb_age_secs: $hb_age, type: $type}')

    results="$results$entry"

    # Tally severities
    case "$max_sev" in
    0) healthy=$((healthy + 1)) ;;
    1) warn=$((warn + 1)) ;;
    2) kill=$((kill + 1)) ;;
    3) restart=$((restart + 1)) ;;
    esac
  done

  results="$results]"

  # ── Fleet-wide detectors (scan once, not per-ticket) ────────────────────────
  local fleet_wide="["
  local fw_first=true

  # D-10: Blocked-by resolution scan
  local bb_json
  bb_json=$(_fleet_scan_blocked_by "$workspace" 2>/dev/null || echo '{"severity":0,"findings":""}')
  [ "$fw_first" = "false" ] && fleet_wide="$fleet_wide,"
  fw_first=false
  fleet_wide="${fleet_wide}$(jq -nc \
    --arg name "detect_blocked_by" \
    --argjson severity "$(echo "$bb_json" | jq -r '.severity // 0')" \
    --arg findings "$(echo "$bb_json" | jq -r '.findings // ""')" \
    --arg type "fleet-wide" \
    '{name: $name, severity: $severity, findings: $findings, type: $type}')"

  local bb_sev
  bb_sev=$(echo "$bb_json" | jq -r '.severity // 0')
  [ "$bb_sev" -ge 1 ] && warn=$((warn + 1))

  # D-11: Initiative dispatch scan
  local id_json
  id_json=$(_fleet_scan_initiative_dispatch "$workspace" 2>/dev/null || echo '{"severity":0,"findings":""}')
  [ "$fw_first" = "false" ] && fleet_wide="$fleet_wide,"
  fw_first=false
  fleet_wide="${fleet_wide}$(jq -nc \
    --arg name "detect_initiative_dispatch" \
    --argjson severity "$(echo "$id_json" | jq -r '.severity // 0')" \
    --arg findings "$(echo "$id_json" | jq -r '.findings // ""')" \
    --arg type "fleet-wide" \
    '{name: $name, severity: $severity, findings: $findings, type: $type}')"

  local id_sev
  id_sev=$(echo "$id_json" | jq -r '.severity // 0')
  [ "$id_sev" -ge 1 ] && warn=$((warn + 1))

  # D-12: Epic branch readiness scan
  local ebr_json
  ebr_json=$(_fleet_scan_epic_branch_ready "$workspace" 2>/dev/null || echo '{"severity":0,"findings":""}')
  [ "$fw_first" = "false" ] && fleet_wide="$fleet_wide,"
  fw_first=false
  fleet_wide="${fleet_wide}$(jq -nc \
    --arg name "detect_epic_branch_ready" \
    --argjson severity "$(echo "$ebr_json" | jq -r '.severity // 0')" \
    --arg findings "$(echo "$ebr_json" | jq -r '.findings // ""')" \
    --arg type "fleet-wide" \
    '{name: $name, severity: $severity, findings: $findings, type: $type}')"

  local ebr_sev
  ebr_sev=$(echo "$ebr_json" | jq -r '.severity // 0')
  [ "$ebr_sev" -ge 1 ] && warn=$((warn + 1))

  # D-18 (GitHub #342): Stalled approved children scan
  local sac_json
  sac_json=$(_fleet_scan_stalled_approved_children "$workspace" 2>/dev/null || echo '{"severity":0,"findings":""}')
  [ "$fw_first" = "false" ] && fleet_wide="$fleet_wide,"
  fw_first=false
  fleet_wide="${fleet_wide}$(jq -nc \
    --arg name "detect_stalled_approved_children" \
    --argjson severity "$(echo "$sac_json" | jq -r '.severity // 0')" \
    --arg findings "$(echo "$sac_json" | jq -r '.findings // ""')" \
    --arg type "fleet-wide" \
    '{name: $name, severity: $severity, findings: $findings, type: $type}')"

  local sac_sev
  sac_sev=$(echo "$sac_json" | jq -r '.severity // 0')
  [ "$sac_sev" -ge 1 ] && warn=$((warn + 1))

  # D-13: Workspace configuration guard (computed above, before the directory
  # check, so the same verdict is reported on both paths).
  [ "$fw_first" = "false" ] && fleet_wide="$fleet_wide,"
  fw_first=false
  fleet_wide="${fleet_wide}$(jq -nc \
    --arg name "detect_workspace_config" \
    --argjson severity "$ws_sev" \
    --arg findings "$ws_findings" \
    --arg type "fleet-wide" \
    '{name: $name, severity: $severity, findings: $findings, type: $type}')"

  [ "$ws_sev" -ge 1 ] && warn=$((warn + 1))

  fleet_wide="$fleet_wide]"

  # ── Summary ─────────────────────────────────────────────────────────────────
  local summary
  summary=$(jq -nc \
    --argjson total "$total" \
    --argjson healthy "$healthy" \
    --argjson warn "$warn" \
    --argjson kill "$kill" \
    --argjson restart "$restart" \
    '{total: $total, healthy: $healthy, warn: $warn, kill: $kill, restart: $restart}')
  # `queue_unread` (present only then): fleetd's spawn queue was not read
  # this scan, so stale tickets with no worker were capped at WARN. fleetd's
  # `GET /health` carries it in `last_summary`; the dashboard prints a line.
  if [ "${_FLEET_QUEUED:-}" = unknown ]; then
    summary=$(jq -c '. + {queue_unread: true}' <<<"$summary")
  fi

  attention="$attention]"
  unreadable="$unreadable]"
  declare -f fleet_log_scan >/dev/null 2>&1 && fleet_log_scan end
  wz_view_end

  # `attention` (PO-5) is additive: stopped/dead-lettered pipelines, which
  # are excluded from `pipelines` and from every summary count.
  # `log_unreadable` is additive too and present only when a log was refused,
  # so a scan of ordinary files prints what it printed before.
  jq -nc \
    --argjson pipelines "$results" \
    --argjson fleet_wide "$fleet_wide" \
    --argjson summary "$summary" \
    --argjson attention "$attention" \
    --argjson unreadable "$unreadable" \
    '{pipelines: $pipelines, fleet_wide: $fleet_wide, summary: $summary, attention: $attention}
     + (if ($unreadable | length) > 0 then {log_unreadable: $unreadable} else {} end)'
}
