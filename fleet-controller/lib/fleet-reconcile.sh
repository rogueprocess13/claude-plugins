#!/usr/bin/env bash
# fleet-reconcile.sh — fleetd startup orphan reconciliation.
# Sourceable bash library. Does NOT set -euo pipefail (caller controls error
# handling).
#
# When fleetd itself was down while a worker died, the worker's run-registry
# entry is deleted as stale on the next startup scan and nothing re-queues
# it. This library closes that gap: it classifies every ticket with a
# pipeline log using only that log (cheap, read-only, no Linear/gh calls)
# and re-enqueues the genuinely-orphaned ones onto the spawn queue. The
# consume-and-spawn path then re-invokes ticket-auto, which self-resumes
# from its own pipeline log exactly as for any other re-invocation.
#
# Dependencies: fleet-detect.sh (_last_field/_last_msg), fleet-intervene.sh
# (_count_restarts/fleet_can_restart/_log_pipeline), fleet-dispatch.sh
# (_fleet_queue_append/_queue_has_ticket), fleet-config.sh, jq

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

_RECONCILE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ -f "$_RECONCILE_DIR/fleet-config.sh" ]; then
  source "$_RECONCILE_DIR/fleet-config.sh"
fi

if ! declare -f _last_msg >/dev/null 2>&1; then
  [ -f "$_RECONCILE_DIR/fleet-detect.sh" ] && source "$_RECONCILE_DIR/fleet-detect.sh"
fi
if ! declare -f fleet_can_restart >/dev/null 2>&1; then
  [ -f "$_RECONCILE_DIR/fleet-intervene.sh" ] && source "$_RECONCILE_DIR/fleet-intervene.sh"
fi
if ! declare -f _fleet_queue_append >/dev/null 2>&1; then
  [ -f "$_RECONCILE_DIR/fleet-dispatch.sh" ] && source "$_RECONCILE_DIR/fleet-dispatch.sh"
fi
if ! declare -f fleet_notify_worker_event >/dev/null 2>&1; then
  [ -f "$_RECONCILE_DIR/fleet-notify.sh" ] && source "$_RECONCILE_DIR/fleet-notify.sh"
fi

# _fleet_tid_live <tid>
# Returns 0 if a worker process for the ticket appears to be running — its
# command line contains the /ticket-auto invocation. Best-effort, cheap:
# covers the fork→registry-write crash window and PID=0 sentinel registry
# entries (monitor-spawned workers are invisible to scan_registry adoption)
# so a ticket that is actually running is never re-enqueued. Two claude
# processes appending one pipeline log is worse than a missed re-enqueue.
#
# The pattern is ANCHORED at the tid's right edge (`[^0-9]|$`): pgrep -f is
# an ERE substring match, so an unanchored `ticket-auto CRE-7` would also
# match a live CRE-70/CRE-700 worker and count the dead CRE-7 pipeline as
# live — permanently consuming a capacity slot and suppressing its resume.
_fleet_tid_live() {
  local tid="$1"
  command -v pgrep >/dev/null 2>&1 || return 1
  pgrep -f "ticket-auto ${tid}([^0-9]|$)" >/dev/null 2>&1
}

# _fleet_gate_stop_in_current_run <log view>
# Whether a `META|gate-stop|fail` line is in the current run: at or after the
# last `META|run-id` line, or anywhere in a log with no such line (the same
# boundary as detect_phase_failures; run-identity.sh writes a run-id line
# when a run starts after a closed one). A gate-stop of an earlier run that
# a person resumed is history. Python twin: `_log_parked_for_person`
# (fleetd/supervisor.py); fleetd/tests/test_terminal_trailing_lines.py asks
# both. `grep -a`: a log with a byte that is not text (a torn write) is
# still read line by line; without it grep prints no line number at all.
_fleet_gate_stop_in_current_run() {
  local log_view="$1" last_stop last_run
  last_stop=$(command grep -an '|META|gate-stop|fail|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  [ -n "$last_stop" ] || return 1
  last_run=$(command grep -an '|META|run-id|info|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  [ -z "$last_run" ] || [ "$last_stop" -gt "$last_run" ]
}

# fleet_ticket_terminal_state <TICKET_ID> <pipeline_log_path>
# Classifies a ticket's state from its pipeline log alone. Cheap and
# read-only: no Linear, no gh, no log mutation.
#
# Emits exactly one of:
#   done         — genuine completion, or a dead-letter (retries exhausted).
#                  Never reconsidered by any caller, in any scope.
#   gate-held    — held for human approval with no later resolving event
#   gate-stopped — halted by a structural gate whose underlying condition
#                  (acceptance criteria, Linear labels/state, a missing
#                  template, ...) may since have been fixed by a human.
#                  Distinct from done precisely so the caller can offer it
#                  another chance; whether it actually gets one is the
#                  caller's decision (see fleet_reconcile_orphans, which
#                  retries it only under an explicit epic scope).
#   incomplete   — none of the above: the pipeline was interrupted mid-flight
#
# A fourth outcome is gate-stopped too: "stopped: exit <n>", which
# pipeline-finalize.sh writes for a run that ended on a non-zero exit code
# with no gate-stop of its own (a flow.sh error, a failed step). That run did
# not finish, so it is never `done`; and nothing says its cause is gone, so it
# is not resumed freely as `incomplete` is: only an explicit epic scope or a
# person's dispatch starts it again.
#
# Three independent routes reach gate-stopped, and they must agree:
#   1. An outcome message containing "stopped: gate-stop" — pipeline-finalize.sh
#      writes this as the log's last line on essentially every gate-stop exit,
#      so this is the PRIMARY real-world trigger, not the grep in route 3.
#   2. A "stopped: fleet-kill" outcome over a log whose current run also
#      carries a gate-stop marker (gate-stopped first, killed after).
#   3. A bare |META|gate-stop|fail| marker anywhere in the current run, when
#      no outcome line decides — i.e. the process died before
#      pipeline-finalize.sh ran. Narrower than it looks: only crashed/killed
#      runs land here.
# In routes 2 and 3 only the current run counts
# (_fleet_gate_stop_in_current_run): a run that crashed or was killed after
# a person resumed an earlier gate-stop is `incomplete`.
#
# Exit code is always 0 (classification is a value, not a failure signal);
# a missing/empty log classifies as incomplete so the caller decides.
#
# "Last line" is the effective last line (_last_effective_line), skipping
# any trailing `META|worker-exit` entries fleetd appends at reap time —
# those are an annotation of the exit, not a new pipeline state, and taking
# the raw last line would misclassify an already-completed pipeline as
# incomplete the moment fleetd reaps it.
#
# The Python mirror _log_reached_terminal (fleetd/supervisor.py) must agree
# with this function; it has the same three routes plus the same
# worker-exit skip. Change both together.
#
# This function stays a PURE classifier — it takes no queue entry and knows
# nothing about override_terminal (GitHub #332), the deliberate operator
# bypass a human-requeue helper (fleet_requeue_dead_letter, this file's
# sibling fleet-dispatch.sh) stamps on a queue entry to force a dead-lettered
# ticket back through the pipeline. The bypass is applied at each consume
# call site instead — fleet-monitor.sh's _spawn_queue_consume on the bash
# side, _consume_queue_locked's call to _log_reached_terminal on the Python
# side — so this classifier's dead-letter-is-terminal rule (below) is never
# weakened for the entries that do NOT carry the override.
fleet_ticket_terminal_state() {
  local tid="$1"
  local log_file="$2"

  # A log this side does not read (a link, a FIFO, a directory) is no
  # decision: "unreadable" is neither done nor incomplete, so no caller
  # drops a queue entry, restarts or resumes because of it.
  if declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file"; then
    echo "unreadable"
    return 0
  fi

  # In a two-user deployment each line below comes from the one file opened
  # here, whatever the name leads to meanwhile.
  local log_view
  if ! wz_view "$log_file"; then
    echo "unreadable"
    return 0
  fi
  log_view="$_WZ_PATH"

  if [ ! -f "$log_view" ] || [ ! -s "$log_view" ]; then
    echo "incomplete"
    return 0
  fi

  # _last_effective_line, not a raw tail -1: fleetd appends
  # `META|worker-exit|...` after a worker's own generation exits, which
  # would otherwise become the log's literal last line and misclassify an
  # already-completed pipeline as `incomplete` on the very next call (e.g.
  # a stale queue entry would stop being recognized as already-done).
  # _terminal_decision_line, not _last_effective_line alone (GitHub
  # #1089): a finished run keeps writing after its outcome line (tokens,
  # model, verifier-result, trigger-def, MAINTENANCE steps), so the last
  # outcome line decides unless a new run or a later hold, gate-stop or
  # dead-letter marker follows it.
  local last_line last_step last_status last_msg
  if ! last_line=$(_terminal_decision_line "$log_file"); then
    echo "unreadable"
    return 0
  fi
  last_step=$(echo "$last_line" | awk -F'|' '{print $3}')
  last_status=$(echo "$last_line" | awk -F'|' '{print $4}')
  last_msg=$(echo "$last_line" | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i<NF?"|":"")}')

  # A run that finalized writes META|outcome as its last substantive line
  # (pipeline-finalize.sh tail-check guarantee). A held run's outcome
  # summary is "held: <kind>" (today only "held: gate" exists, but a
  # matched exact string here would silently misclassify any future hold
  # kind — e.g. an external-wait hold from the human-hold-external-wait
  # plan — as `done` via the catch-all arm below) — still waiting on the
  # human, not terminal.
  if [ "$last_step" = "outcome" ]; then
    case "$last_msg" in
    "held: "*)
      echo "gate-held"
      return 0
      ;;
    *"stopped: fleet-kill"*)
      # fleet_kill_pipeline (fleet-intervene.sh) writes this outcome after a
      # verified kill. A plain kill is a pause — kill is the pause, the
      # stop-file pin is the stop — so it classifies incomplete and resumes
      # freely. A kill over a log that ALSO carries a gate-stop is a
      # different animal: the gate is real and an unscoped resume would walk
      # straight back into it, so it classifies gate-stopped instead —
      # retriable, but only under an explicit epic scope.
      # The grep must live inside this arm: the one below runs after the
      # whole outcome branch, so a gate-stopped-then-killed pipeline (log
      # ends with the kill outcome) would otherwise never reach it and would
      # resume as if nothing structural had happened.
      if _fleet_gate_stop_in_current_run "$log_view"; then
        echo "gate-stopped"
        return 0
      fi
      echo "incomplete"
      return 0
      ;;
    *"stopped: gate-stop"*)
      # The normal, clean exit from any of the 14 gate-stop codes:
      # pipeline-finalize.sh derives this message from the gate-stop marker
      # and writes it as the log's last line. This arm — not the marker grep
      # below — is what fires for essentially all real gate-stop traffic,
      # because this outcome branch returns before that grep is reached.
      # The condition behind the code may since have been fixed, so this is
      # gate-stopped, not done.
      echo "gate-stopped"
      return 0
      ;;
    *"stopped: exit "*)
      # A non-zero exit with no gate-stop of the run's own: not finished.
      # See the header.
      echo "gate-stopped"
      return 0
      ;;
    *)
      echo "done"
      return 0
      ;;
    esac
  fi

  # Crash between gate-held write and finalize: the held marker itself is
  # the last line. Still gate-held — the human gate stands.
  if [ "$last_step" = "gate-held" ]; then
    echo "gate-held"
    return 0
  fi

  # A dead-letter marker as the last line is terminal: the ticket was
  # surfaced for a human rather than lost. Classifying it done keeps
  # reconciliation idempotent across restarts (no duplicate dead-letter
  # entries, no re-enqueue of a permanently-stuck ticket). This never
  # expires on its own — an operator requeuing a dead-lettered ticket via
  # fleet_requeue_dead_letter bypasses it at the consume call site, not by
  # changing the classification here (see the docstring above and GitHub
  # #332).
  #
  # This MUST be checked before the gate-stop marker grep below. A ticket
  # that gate-stopped, was retried to the restart cap and then dead-lettered
  # carries BOTH markers; if the grep won, it would classify gate-stopped,
  # become retry-eligible again under scope, and loop past its own cap —
  # re-dead-lettering on every scoped resume. Dead-letter is the later,
  # stronger fact: retries are already exhausted.
  if [ "$last_step" = "dead-letter" ]; then
    echo "done"
    return 0
  fi

  # A gate-stop marker with no outcome line above it: the process died
  # before pipeline-finalize.sh could finalize (killed/crashed mid-run).
  # The gate is structural, but its condition may since have been fixed —
  # gate-stopped, not done, so an explicitly-scoped resume can retry it.
  if _fleet_gate_stop_in_current_run "$log_view"; then
    echo "gate-stopped"
    return 0
  fi

  echo "incomplete"
  return 0
}

# _fleet_dead_letter_reason <tid> <pipeline_log_path>
# GitHub #331 mitigation. Every restart-cap dead-letter written below used a
# single hardcoded reason (`orphaned-after-max-restarts`) regardless of why
# the pipeline kept dying — a real crash loop and a harness-level silent
# exit right after a clean `Task`-tool sub-agent return looked identical in
# the log. This gives the latter a distinct, greppable reason so an operator
# does not have to open the log to tell them apart, WITHOUT changing when a
# ticket gets dead-lettered or how the restart cap is counted — this is
# read-only classification of an outcome that has already been decided.
#
# Signature, checked over the tail of the log since the LAST
# `META|fleet-restart` marker (or the whole log, if this is the ticket's
# first-ever restart) — scoping to the most recent attempt only, so a
# signature left over from an earlier, already-superseded attempt can never
# mislabel a later, differently-caused exhaustion:
#   1. The last `|EXEC|<step>|start|` line in that window has no matching
#      `|EXEC|<step>|done|` or `|fail|` anywhere after it — the phase's own
#      skill-level step markers (SKILL.md's inline `start`/`done` echoes,
#      not the router's `waiting`/`done` bracket grammar) show a step that
#      began and never closed.
#   2. No `META|gate-stop|fail|` line follows that open step — a real
#      structural gate-stop is a distinct, already-named cause and must
#      never be relabeled.
#   3. A `META|worker-exit|done|...code=0 type=exit...` line follows it —
#      fleetd's reaper (fleetd/supervisor.py) recorded a genuine, voluntary
#      zero-exit for that generation, not a crash/OOM/signal/fleet-kill
#      (see the worker-exit line's own `type=`/`killed_by_fleet=` fields).
#
# All three must hold. Read-only, best-effort: a missing log, an empty
# match, or an awk failure all fall through to the generic reason rather
# than guessing — this must never block or alter the dead-letter write
# itself, only its label.
_fleet_dead_letter_reason() {
  local tid="$1"
  local log_file="$2"
  local default_reason="orphaned-after-max-restarts"

  wz_view "$log_file" && [ -f "$log_file" ] || {
    echo "$default_reason"
    return 0
  }
  local log_view="$_WZ_PATH"

  local since_line
  since_line=$(awk -F'|' '$2=="META" && $3=="fleet-restart" { n=NR } END { print n+0 }' "$log_view" 2>/dev/null)
  since_line="${since_line:-0}"

  local open_line
  open_line=$(awk -F'|' -v since="$since_line" '
    NR>since && $2=="EXEC" && $4=="start" { open=NR; step=$3 }
    NR>since && $2=="EXEC" && $3==step && ($4=="done" || $4=="fail") { open=0 }
    END { print open+0 }
  ' "$log_view" 2>/dev/null)
  open_line="${open_line:-0}"

  case "$open_line" in
  '' | *[!0-9]*)
    echo "$default_reason"
    return 0
    ;;
  esac
  [ "$open_line" -gt 0 ] || {
    echo "$default_reason"
    return 0
  }

  if awk -F'|' -v from="$open_line" \
    'NR>from && $2=="META" && $3=="gate-stop" && $4=="fail" { f=1 } END { exit !f }' \
    "$log_view" 2>/dev/null; then
    echo "$default_reason"
    return 0
  fi

  if awk -F'|' -v from="$open_line" \
    'NR>from && $2=="META" && $3=="worker-exit" && $4=="done" && $0 ~ /code=0 type=exit/ { f=1 } END { exit !f }' \
    "$log_view" 2>/dev/null; then
    echo "exec-silent-exit-after-subagent-return"
    return 0
  fi

  echo "$default_reason"
}

# _reconcile_entry <tid> <reason> [state_dir]
# Builds a spawn-queue entry identical in shape to a normal initial-dispatch
# entry — no branch, base, integration, or epic fields; the re-spawned worker
# resolves or rehydrates its own branch context.
#
# Generation continuity: the entry's generation must exceed any fenced
# predecessor. fleetd re-derives generations itself, but the bash
# monitor/consume path trusts the entry — a re-queued ticket whose old
# generation was fenced would spawn at generation 1 and be rejected by
# flow.sh's fence guard as a superseded zombie. Read the fence marker and
# the preserved last-generation side record and continue from there.
_reconcile_entry() {
  local tid="$1"
  local reason="$2"
  local state_dir="${3:-}"
  local generation=1

  if [ -n "$state_dir" ] && declare -f fence_read >/dev/null 2>&1; then
    local fenced last_gen base=0
    fenced=$(fence_read "$tid" "$state_dir" 2>/dev/null || echo "0")
    last_gen=$(cat "${state_dir}/${tid}-last-generation" 2>/dev/null || echo "0")
    [ "$fenced" -gt "$base" ] 2>/dev/null && base=$fenced
    [ "$last_gen" -gt "$base" ] 2>/dev/null && base=$last_gen
    generation=$((base + 1))
  fi

  jq -nc \
    --arg tid "$tid" \
    --arg reason "$reason" \
    --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson restarts 0 \
    --argjson generation "$generation" \
    --arg dispatch_type "initial" \
    '{tid: $tid, reason: $reason, timestamp: $timestamp, restarts: $restarts, dispatch_type: $dispatch_type, generation: $generation}'
}

# fleet_reconcile_orphans <state_dir> <queue_file> [live_tids] [pinned_tids] [person] [mark]
# Startup reconciliation: glob {state_dir}/*-pipeline.log, skip tickets that
# are adopted-live (space-separated TID list in $3) or already queued,
# classify the rest, and re-enqueue `incomplete` tickets via the shared
# queue-append function.
#
# Environment controls (all optional — unset = the startup path's behavior):
#   FLEET_RECONCILE_TIDS     space-separated tid scope; non-empty limits the
#                            scan to exactly these tids (dispatch sets it to an
#                            epic's children), empty scans every pipeline log
#   FLEET_RECONCILE_EPIC     epic id for reason naming — entry reason becomes
#                            `campaign-resume from {epic}` instead of
#                            `orphan-reconciliation`
#   FLEET_RECONCILE_DRY_RUN  non-empty (and not "0"/"false") = dry run: print
#                            would-resume/would-dead-letter lines, write
#                            nothing (no queue append, no restart marker, no
#                            dead-letter entry)
#
# The restart cap uses the EXISTING fleet_can_restart/_count_restarts/
# FLEET_MAX_RESTARTS mechanism — orphan restarts and live-reap restarts share
# one counter and one cap. At the cap, the ticket is dead-lettered with
# reason `orphaned-after-max-restarts` and not re-enqueued. A ticket
# ineligible for another reason (auto-restart disabled, flow.sh mutex held)
# is skipped without dead-lettering — it is not exhausted, just not
# restartable right now. A ticket at the cap with auto-restart disabled is
# still dead-lettered; one whose flow.sh mutex is held is not, at the cap or
# below it, and is judged again at the next reconcile.
#
# `person` (fifth argument, with FLEET_RECONCILE_EPIC only): a person's own
# dispatch or resume of the epic, passed by fleet_dispatch_initiative when its
# caller said --by-person. It goes to fleet_can_restart, so the auto-restart
# switch does not refuse it (one user or two). fleetd's own scans never pass it.
# `mark` (sixth argument, with `person` only): the caller also holds the
# person mark where the entries are written (fleet_not_agent), so each resume
# entry says `by: person` (dispatch-faults-everywhere R2).
#
# Emits one `reconciled <tid> <state>` line per classified ticket for
# greppability. Never exits non-zero for classification outcomes.
fleet_reconcile_orphans() {
  local state_dir="$1"
  local queue_file="$2"
  local live_tids="${3:-}"
  local pinned_tids="${4:-}"
  local person="" person_mark="${6:-}"
  if [ "${5:-}" = "person" ] && [ -n "${FLEET_RECONCILE_EPIC:-}" ]; then
    person=person
  fi

  # Where the pipeline logs are. With two users fleetd's directory and the
  # log directory are always two: the logs are scanned, counted and marked in
  # the second, and every record stays in the first. One user: $1 is both, as
  # before (with a split layout that finds no log: control-trust-debt.md 13c).
  local log_dir="$state_dir"
  if fleet_two_user; then
    log_dir=$(fleet_log_dir_or "$state_dir")
    state_dir=$(_fleet_state_dir "$state_dir")
  fi

  [ -d "$log_dir" ] || return 0

  # Campaign-scope controls — see the header comment. Read once, up front, so
  # per-ticket evaluation never re-reads the environment. Newlines are
  # normalized to spaces: dispatch passes jq -r output (newline-separated),
  # and the word-boundary match below is space-delimited. The trim is
  # load-bearing: an empty env must stay empty (`echo "" | tr` would turn
  # the echo's own newline into a space and enable the scope filter with a
  # blank list, silently filtering everything).
  local reconcile_tids="${FLEET_RECONCILE_TIDS:-}"
  reconcile_tids=$(echo "$reconcile_tids" | tr '\n' ' ' | sed 's/^ *//;s/ *$//')
  local reconcile_epic="${FLEET_RECONCILE_EPIC:-}"
  local dry_run=0
  if [ -n "${FLEET_RECONCILE_DRY_RUN:-}" ] && [ "$FLEET_RECONCILE_DRY_RUN" != "0" ] && [ "$FLEET_RECONCILE_DRY_RUN" != "false" ]; then
    dry_run=1
  fi
  local reason="orphan-reconciliation"
  [ -n "$reconcile_epic" ] && reason="campaign-resume from ${reconcile_epic}"

  # Two users, and no person behind the call (no epic scope): only a ticket
  # fleetd started before is queued (fleet_started_before). One question to
  # the store for the whole scan.
  local need_record=0 record_rc _FLEET_STARTED=""
  if [ -z "$reconcile_epic" ] && fleet_two_user; then
    need_record=1
    _FLEET_STARTED=$(fleet_started_snapshot)
  fi

  local log_file tid state
  declare -f fleet_view_scan >/dev/null 2>&1 && fleet_view_scan "$log_dir"
  for log_file in "$log_dir"/*-pipeline.log; do
    if declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file"; then
      echo "fleet_reconcile: $(basename "$log_file") — log unreadable, left alone" >&2
      continue
    fi
    [ -f "$log_file" ] || continue
    tid=$(basename "$log_file" | sed 's/-pipeline.log$//')
    [ -z "$tid" ] && continue

    # Campaign-scope filter: when a tid list is given, only those tids are
    # considered (word-boundary match against the space-padded string). An
    # empty list keeps the startup path's global scan.
    if [ -n "$reconcile_tids" ]; then
      case " $reconcile_tids " in
      *" $tid "*) ;;
      *) continue ;;
      esac
    fi

    # Skip tickets whose worker was adopted live by scan_workers.
    case " $live_tids " in
    *" $tid "*) continue ;;
    esac

    # Skip tickets pinned by any stop-file — reconciliation has no epic
    # context of its own, so the pinned tid list is what makes a stop
    # survive a fleetd restart.
    case " $pinned_tids " in
    *" $tid "*)
      echo "fleet_reconcile: ${tid} — pinned by stop-file, left alone"
      continue
      ;;
    esac

    # Skip tickets whose worker process is still alive — see _fleet_tid_live.
    if _fleet_tid_live "$tid"; then
      echo "fleet_reconcile: ${tid} — worker live, left alone"
      continue
    fi

    # Skip tickets with an unconsumed queue entry — no double-enqueue.
    if _queue_has_ticket "$tid" "$queue_file"; then
      continue
    fi

    state=$(fleet_ticket_terminal_state "$tid" "$log_file")
    # Retry eligibility. `incomplete` (crashed/interrupted mid-flight) is
    # always eligible. `gate-stopped` and `gate-held` are eligible only
    # under an explicit epic scope — i.e. a human ran
    # `fleet-dispatch.sh <EPIC> --resume` — because their conditions are
    # fixed OUTSIDE the pipeline (acceptance criteria edited, /ticket-approve
    # run) and only a human knows when that has happened. The
    # passive startup scan must never spend restart credits or kick off
    # implementation on its own initiative, so it keeps leaving both alone.
    #
    # `done` is never eligible in either scope: it means genuine completion
    # or an already-exhausted dead-letter. Both are permanent.
    #
    # No live re-verification happens here by design — a re-enqueued ticket
    # runs `ticket-auto`, whose own gate-check/detect-resume re-reads the
    # live condition. Fleet only decides whether to grant another attempt.
    case "$state" in
    incomplete) ;;
    gate-stopped | gate-held)
      if [ -z "$reconcile_epic" ]; then
        # `held: human` already gets its own notify at hold-creation time
        # (supervisor.py's human-hold-intake pass, fleet_notify_hold) —
        # only `held: gate` (the ordinary "complex ticket, needs
        # /ticket-approve" hold) had no notify path anywhere: it is not a
        # human-hold (detect_human_hold explicitly excludes it) and not a
        # gate-stop (no META|gate-stop|fail line exists for it). Both
        # outcomes classify identically as `gate-held` by
        # fleet_ticket_terminal_state, so the actual outcome message must
        # be re-read here to tell them apart. fleet_notify_gate_held is
        # idempotent per (tid, held-at-timestamp) — safe to call again on
        # every future reconcile pass over this same ticket.
        if [ "$state" = "gate-stopped" ] && declare -f fleet_notify_gate_stop >/dev/null 2>&1; then
          local gate_line gate_field gate_code gate_detail
          wz_view "$log_file" || continue
          gate_line=$(command grep '|META|gate-stop|fail|' "$_WZ_PATH" 2>/dev/null | tail -1)
          gate_field=$(printf '%s' "$gate_line" | awk -F'|' '{print $5}')
          case "$gate_field" in
          *" — "*)
            gate_code="${gate_field%% — *}"
            gate_detail="${gate_field#* — }"
            ;;
          *)
            gate_code="$gate_field"
            gate_detail=""
            ;;
          esac
          fleet_notify_gate_stop "$tid" "$state_dir" "$gate_code" "$gate_detail" || true
        elif [ "$state" = "gate-held" ] && declare -f fleet_notify_gate_held >/dev/null 2>&1; then
          local held_line held_at held_msg
          wz_view "$log_file" || continue
          held_line=$(command grep -E '\|META\|outcome\|info\|held: ' "$_WZ_PATH" 2>/dev/null | tail -1)
          held_msg=$(printf '%s' "$held_line" | awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}')
          held_at=$(printf '%s' "$held_line" | cut -d'|' -f1)
          # Key with fleet_gate_held_key, the derivation fleetd uses too
          # (the outbox record, else this outcome line's timestamp), read
          # from the same resolved log dir, so the shared sidecar sends one
          # message per hold whichever caller is first.
          local held_key
          held_key=$(fleet_gate_held_key "$tid" "$log_file")
          if [ -n "$held_key" ]; then held_at="$held_key"; fi
          case "$held_msg" in
          "held: gate"*)
            fleet_notify_gate_held "$tid" "$state_dir" "$held_at" "" "" "$log_file" || true
            ;;
          esac
        fi
        echo "fleet_reconcile: ${tid} — ${state}, left alone (no epic scope)"
        continue
      fi
      ;;
    *)
      echo "fleet_reconcile: ${tid} — ${state}, left alone"
      continue
      ;;
    esac

    # Before the restart cap: a ticket fleetd never started is neither
    # queued nor dead-lettered on the word of its log. fleetd reads the
    # "no answer" line and asks again (_reconcile_again_pass).
    if [ "$need_record" = 1 ]; then
      record_rc=0
      fleet_started_before "$tid" || record_rc=$?
      case "$record_rc" in
      0) ;;
      1)
        echo "fleet_reconcile: ${tid} — never started by fleetd, left alone; a person dispatches its epic"
        continue
        ;;
      *)
        echo "fleet_reconcile: ${tid} — no answer from fleetd's own record, left alone this time"
        continue
        ;;
      esac
    fi

    # Cap via the existing restart mechanism — no second counting scheme.
    # The reason string is captured and surfaced: a silent skip is how a
    # disabled auto-restart gate goes unnoticed in production.
    local not_restartable_reason
    if ! not_restartable_reason=$(fleet_can_restart "$tid" "$log_dir" "$person" 2>&1); then
      local restarts max_restarts
      restarts=$(_count_restarts "$log_file") || restarts=0
      max_restarts="${FLEET_MAX_RESTARTS:-2}"
      # A held flow.sh lock means a process is working on the ticket: no
      # dead-letter now, the ticket is judged again at the next reconcile.
      local flow_busy=0
      if [[ "$not_restartable_reason" == *"mutex held"* ]]; then
        flow_busy=1
      elif declare -f _flow_mutex_held >/dev/null 2>&1 && _flow_mutex_held "$tid" 2>/dev/null; then
        flow_busy=1
        not_restartable_reason="${not_restartable_reason}; flow.sh mutex held for ${tid}"
      fi
      if [ "$flow_busy" = 0 ] && [ "${restarts:-0}" -ge "$max_restarts" ]; then
        if [ "$dry_run" = "1" ]; then
          echo "[DRY-RUN] would dead-letter ${tid} (restart cap)"
          continue
        fi
        local dead_letter_file entry dl_reason
        dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
        # GitHub #331: distinguishes the EXEC-silent-exit-after-subagent-
        # return signature from a generic crash loop. Falls back to the
        # original hardcoded reason whenever the signature isn't present —
        # see _fleet_dead_letter_reason's docstring above.
        dl_reason=$(_fleet_dead_letter_reason "$tid" "$log_file")
        entry=$(_reconcile_entry "$tid" "$dl_reason" "$state_dir")
        echo "$entry" >>"$dead_letter_file"
        # Terminal marker on the ticket's own log (also keeps classification
        # idempotent) + structured notification line.
        _log_pipeline "$log_file" "META" "dead-letter" "warn" "reason=${dl_reason}"
        if declare -f fleet_notify_worker_event >/dev/null 2>&1; then
          fleet_notify_worker_event "$tid" "$state_dir" "dead-letter" "$dl_reason" "$log_file" || true
        fi
        echo "fleet-dead-letter|tid=${tid}|reason=${dl_reason}"
        echo "fleet_reconcile: ${tid} — restart cap reached (${restarts}/${max_restarts}), dead-lettered as ${dl_reason}"
        continue
      fi
      echo "fleet_reconcile: ${tid} — not restartable now (${not_restartable_reason}), left alone"
      continue
    fi

    # Dry run: report the intent, write nothing — no queue append, no
    # restart marker, no dead-letter entry. The queue and the restart cap
    # must be byte-identical after a dry-run pass.
    if [ "$dry_run" = "1" ]; then
      echo "[DRY-RUN] would resume ${tid}"
      continue
    fi

    # Append first, THEN write the restart marker. A crash between the two
    # leaves the entry queued with the marker missing — the restart count
    # under-counts by one (a bounded extra attempt) instead of the old
    # order's over-count: a marker with no entry burned a restart credit on
    # a ticket that was never actually restarted.
    local entry
    entry=$(_reconcile_entry "$tid" "$reason" "$state_dir")
    # A person's dispatch of the epic (sixth argument `mark`, passed by
    # fleet_dispatch_initiative only with --by-person and fleet_not_agent):
    # the resume entry says `by: person`, so fleetd gives the ticket fresh
    # loop limits (dispatch-faults-everywhere R2). Checked again here.
    if [ "$person_mark" = mark ] && [ "$person" = person ] &&
      declare -f fleet_not_agent >/dev/null 2>&1 && fleet_not_agent; then
      entry=$(jq -c '. + {by: "person"}' <<<"$entry")
    fi
    if _fleet_queue_append "$entry" "$queue_file"; then
      # Restart marker on the ticket's own pipeline log — same marker the
      # live-reap path writes, so both count toward the same cap.
      _log_pipeline "$log_file" "META" "fleet-restart" "info" "restart ${reason}"
      echo "  resumed ${tid}"
    else
      echo "fleet_reconcile: ${tid} — re-enqueue failed, dead-lettered by queue append"
    fi
  done

  wz_view_end
  return 0
}
