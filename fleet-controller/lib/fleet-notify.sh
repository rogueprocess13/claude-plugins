#!/usr/bin/env bash
# fleet-notify.sh — deterministic outbound Slack notifier for worker-reap-recovery.
# Sourceable bash library. Does NOT set -euo pipefail (caller controls error
# handling).
#
# Uses chat.postMessage (never an incoming webhook) — webhooks do not return
# the message `ts`, and without a thread_ts there is no thread to post
# follow-ups into. The returned ts is persisted per-ticket so later calls for
# the same tid reply into the same thread instead of opening a new one.
#
# Fail-soft everywhere: a missing/misconfigured channel or a transport
# failure degrades to a log-only line on stdout and returns 0. Never allowed
# to fail reaping, reconciliation, or the daemon loop that calls it.
#
# Dependencies: curl, python3 (JSON parse of the API response).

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

_NOTIFY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# fleet_log_refused: this file is also sourced alone (fleetd's notice call),
# and without it the worker-event notice read a linked pipeline log.
if ! declare -f fleet_log_refused >/dev/null 2>&1 && [ -f "$_NOTIFY_DIR/fleet-log-dir.sh" ]; then
  source "$_NOTIFY_DIR/fleet-log-dir.sh"
fi

# manifest-read.sh (dor-quality-score task 7.2) — read-only, for
# fleet_notify_readiness's score/gaps lookup below. Same two-candidate
# guard-source convention as every other cross-plugin dependency in this
# plugin (see fleet-dispatch.sh). Absence degrades to no score/gaps in the
# message, never a failure.
if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _NOTIFY_TAP_LIB=$(fleet_script_root_lib manifest-read.sh); then source "$_NOTIFY_TAP_LIB/manifest-read.sh"; fi
  else
    for _NOTIFY_TAP_LIB in "$_NOTIFY_DIR/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
      [ -f "$_NOTIFY_TAP_LIB/manifest-read.sh" ] && source "$_NOTIFY_TAP_LIB/manifest-read.sh" && break
    done
  fi
fi

# Masks a secret to presence + last 4 chars, matching fleet-env-check.sh's
# convention — never echo a bare token into logs.
_notify_mask() {
  local val="$1"
  local len=${#val}
  if [ "$len" -le 4 ]; then
    printf '****'
  else
    printf '****%s' "${val: -4}"
  fi
}

# The directory of the notifier's own marks (thread ts, "already notified"
# sidecars): the state dir the caller passed, as given; or, with
# FLEET_CONTROL_STATE_DIR set (control-state-split), that directory, whatever
# the caller passed, so every process with the setting keeps one set of marks.
#
# rc 1, one stderr line and nothing on stdout when the setting is set and is
# not an absolute path. There is no fallback to the caller's directory then:
# two processes would keep their marks in two places and each send once. A
# caller that gets rc 1 sends nothing.
# Usage: _fleet_notify_state_dir <state_dir>
_fleet_notify_state_dir() {
  local dir
  if declare -f _fleet_control_dir_or >/dev/null 2>&1; then
    _fleet_control_dir_or "$1" 2>/dev/null && return 0
  else
    case "${FLEET_CONTROL_STATE_DIR:-}" in
    "")
      printf '%s\n' "$1"
      return 0
      ;;
    /*)
      dir="$FLEET_CONTROL_STATE_DIR"
      while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
      printf '%s\n' "$dir"
      return 0
      ;;
    esac
  fi
  echo "fleet-notify: FLEET_CONTROL_STATE_DIR is not an absolute path; no notification is sent" >&2
  return 1
}

# fleet_slack_post <tid> <state_dir> <text>
# Posts <text> to SLACK_CHANNEL via chat.postMessage, threading into the
# stored ts for <tid> if one exists. Always returns 0.
fleet_slack_post() {
  local tid="$1" state_dir="$2" text="$3"

  if [ -z "${SLACK_BOT_TOKEN:-}" ] || [ -z "${SLACK_CHANNEL:-}" ]; then
    echo "fleet-notify: SLACK_BOT_TOKEN/SLACK_CHANNEL not configured — log-only: [${tid}] ${text}"
    return 0
  fi

  local thread_file notify_dir
  notify_dir=$(_fleet_notify_state_dir "$state_dir") || return 0
  thread_file="${notify_dir}/${tid}-slack-thread.json"
  local thread_ts=""
  if [ -f "$thread_file" ]; then
    thread_ts=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('ts',''))" "$thread_file" 2>/dev/null || echo "")
  fi

  local payload
  payload=$(python3 -c "
import json, sys
channel, text, thread_ts = sys.argv[1], sys.argv[2], sys.argv[3]
body = {'channel': channel, 'text': text}
if thread_ts:
    body['thread_ts'] = thread_ts
print(json.dumps(body))
" "$SLACK_CHANNEL" "$text" "$thread_ts" 2>/dev/null) || {
    echo "fleet-notify: payload construction failed — log-only: [${tid}] ${text}"
    return 0
  }

  local response
  # The token reaches curl on stdin (-H @-), never argv: a command line is
  # readable by every local user through ps / /proc/<pid>/cmdline. A
  # here-string, not a `printf | curl` pipe: with no writer process there is
  # nothing to take SIGPIPE, so under pipefail the status is curl's alone
  # (GitHub #894).
  if ! response=$(curl -sS --max-time 10 \
    -H @- \
    -H "Content-Type: application/json; charset=utf-8" \
    -d "$payload" \
    https://slack.com/api/chat.postMessage 2>&1 <<<"Authorization: Bearer $SLACK_BOT_TOKEN"); then
    echo "fleet-notify: chat.postMessage transport failure (token=$(_notify_mask "$SLACK_BOT_TOKEN")) — log-only: [${tid}] ${text}"
    return 0
  fi

  local ok ts
  ok=$(python3 -c "import json,sys; print(json.loads(sys.argv[1]).get('ok', False))" "$response" 2>/dev/null || echo "False")
  if [ "$ok" != "True" ]; then
    echo "fleet-notify: chat.postMessage rejected — log-only: [${tid}] ${text}"
    return 0
  fi

  if [ -z "$thread_ts" ]; then
    ts=$(python3 -c "import json,sys; print(json.loads(sys.argv[1]).get('ts',''))" "$response" 2>/dev/null || echo "")
    if [ -n "$ts" ]; then
      printf '{"ts": "%s"}' "$ts" >"$thread_file" 2>/dev/null || true
    fi
  fi
  return 0
}

# fleet_notify_worker_event <tid> <state_dir> <event_type> [detail] [log_file]
# event_type: "non-terminal-exit" | "dead-letter". Builds the message body
# from the ticket's exit record (when present) and pipeline log — observed
# facts only (task 7.4): ticket, phase, generation, elapsed, exit
# classification, recovery decision, captured final assistant message.
# Never called for a clean completion or a fleet-initiated kill.
fleet_notify_worker_event() {
  local tid="$1" state_dir="$2" event_type="$3" detail="${4:-}"

  local log_file="${state_dir}/${tid}-pipeline.log"
  [ -z "${5:-}" ] || log_file="$5"
  local phase="unknown"
  if [ -f "$log_file" ] && ! { declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file"; } &&
    wz_view "$log_file"; then
    phase=$(awk -F'|' '{p=$2} END {print p}' "$_WZ_PATH" 2>/dev/null)
    [ -z "$phase" ] && phase="unknown"
  fi

  local generation="" pid="" exit_code="" exit_type="" action="" last_msg=""
  local exit_file
  exit_file=$(ls "${state_dir}/${tid}"-gen*-exit.json 2>/dev/null | sort -V | tail -1)
  if [ -n "$exit_file" ] && [ -f "$exit_file" ]; then
    generation=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('generation',''))" "$exit_file" 2>/dev/null || echo "")
    exit_code=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('exit_code',''))" "$exit_file" 2>/dev/null || echo "")
    exit_type=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('exit_type',''))" "$exit_file" 2>/dev/null || echo "")
    action=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('action',''))" "$exit_file" 2>/dev/null || echo "")
    last_msg=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('last_assistant_message') or '')" "$exit_file" 2>/dev/null || echo "")
  fi

  local run_file="${state_dir}/${tid}-run.json"
  local elapsed="unknown"
  if [ -f "$run_file" ]; then
    local dispatched_at
    dispatched_at=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('started_at',''))" "$run_file" 2>/dev/null || echo "")
    if [ -n "$dispatched_at" ]; then
      elapsed=$(python3 -c "
import sys
from datetime import datetime, timezone
try:
    started = datetime.fromisoformat(sys.argv[1].replace('Z', '+00:00'))
    delta = datetime.now(timezone.utc) - started
    print(f'{int(delta.total_seconds())}s')
except Exception:
    print('unknown')
" "$dispatched_at" 2>/dev/null || echo "unknown")
    fi
  fi

  local header
  case "$event_type" in
  non-terminal-exit) header=":warning: worker exited without completing" ;;
  dead-letter) header=":x: worker dead-lettered" ;;
  *) header=":grey_question: worker event ($event_type)" ;;
  esac

  local text
  text=$(
    printf '%s\nticket: %s\nphase: %s\ngeneration: %s\nelapsed: %s\nexit: code=%s type=%s\nrecovery: %s' \
      "$header" "$tid" "$phase" "$generation" "$elapsed" "$exit_code" "$exit_type" "${action:-$detail}"
  )
  if [ -n "$detail" ] && [ "$event_type" = "dead-letter" ]; then
    text="${text}
reason: ${detail}"
  fi
  if [ -n "$last_msg" ]; then
    text="${text}
last message: ${last_msg}"
  fi

  fleet_slack_post "$tid" "$state_dir" "$text"
}

# ── fleet_notify_hold (human-hold-protocol) ─────────────────────────────────
#
# fleet_notify_hold <tid> <state_dir> <transition>
# transition: "created" | "escalate"
#
# Built like fleet_notify_worker_event above: observed facts only — ticket,
# REASON, BLOCKS, and the numbered questions, read straight from the latest
# *valid* `META|human-hold` record in the pipeline log — never a
# classification of what the question means.
#
# Idempotency deliberately does NOT key off the fleet state store's
# `notify_state` column, even though design.md D7 names that column as the
# authoritative gate. Two things make that column unreachable from here: a
# bash library has no write access to the store (fleetd is its sole writer),
# and the store's `tickets` row carries no question/blocks text to put in
# the message anyway — this function needs the pipeline log regardless. It
# keeps its own per-ticket sidecar instead, `{tid}-hold-notify.json`,
# exactly the pattern `fleet_slack_post` above already uses for its own
# thread-ts bookkeeping. The observable guarantees the spec asks for are
# unaffected: one notification per hold, a daemon restart reads the same
# sidecar and sends nothing again, a failed send is retried on a later pass,
# and escalation fires once. The sidecar is keyed on a hash of the record's
# own payload (never a `hold_id` — neither this function nor the pipeline
# log ever carries one; the agent has none to give and fleetd mints it only
# on the row), so a genuinely new hold (a fresh `BLOCKS`/questions shape
# after a supersede) notifies again even though this function cannot see
# fleetd's minted id.
fleet_notify_hold() {
  local tid="$1" state_dir="$2" transition="$3"

  case "$transition" in
  created | escalate) ;;
  *)
    echo "fleet-notify: fleet_notify_hold: unknown transition '${transition}'" >&2
    return 1
    ;;
  esac

  local log_file="${state_dir}/${tid}-pipeline.log"
  local record_line
  if ! wz_view "$log_file"; then
    echo "fleet-notify: fleet_notify_hold: the pipeline log of ${tid} was refused — not notified" >&2
    return 1
  fi
  record_line=$(command grep '|META|human-hold|waiting|' "$_WZ_PATH" 2>/dev/null | tail -1)
  if [ -z "$record_line" ]; then
    echo "fleet-notify: fleet_notify_hold: no human-hold record for ${tid} — nothing to notify"
    return 0
  fi

  local held_at payload
  held_at=$(printf '%s' "$record_line" | cut -d'|' -f1)
  payload=$(printf '%s' "$record_line" | awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}')
  case "$payload" in
  *'"parse_status":"ok"'*) ;;
  *)
    echo "fleet-notify: fleet_notify_hold: latest human-hold record for ${tid} is not parse_status=ok — nothing to notify"
    return 0
    ;;
  esac

  local reason blocks questions_text
  reason=$(printf '%s' "$payload" | python3 -c "import json,sys; print(json.load(sys.stdin).get('reason',''))" 2>/dev/null) || reason=""
  blocks=$(printf '%s' "$payload" | python3 -c "import json,sys; print(json.load(sys.stdin).get('blocks',''))" 2>/dev/null) || blocks=""
  questions_text=$(printf '%s' "$payload" | python3 -c "
import json, sys
d = json.load(sys.stdin)
for q in d.get('questions', []):
    print('%s) %s' % (q.get('id'), q.get('text', '')))
" 2>/dev/null) || questions_text=""

  local hold_key
  if command -v sha256sum >/dev/null 2>&1; then
    hold_key=$(printf '%s' "$payload" | sha256sum | awk '{print $1}')
  else
    hold_key=$(printf '%s' "$payload" | shasum -a 256 | awk '{print $1}')
  fi

  local sidecar
  local notify_dir
  notify_dir=$(_fleet_notify_state_dir "$state_dir") || return 0
  sidecar="${notify_dir}/${tid}-hold-notify.json"
  local sidecar_key="" notify_state="" notified_at="" escalated_at=""
  if [ -f "$sidecar" ]; then
    sidecar_key=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('key',''))" "$sidecar" 2>/dev/null) || sidecar_key=""
    notify_state=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('notify_state',''))" "$sidecar" 2>/dev/null) || notify_state=""
    notified_at=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('notified_at') or '')" "$sidecar" 2>/dev/null) || notified_at=""
    escalated_at=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('escalated_at') or '')" "$sidecar" 2>/dev/null) || escalated_at=""
  fi
  # A different hold (superseded, or a fresh ask) resets bookkeeping — it is
  # a new thing to notify about even though no id distinguishes it here.
  if [ "$hold_key" != "$sidecar_key" ]; then
    notify_state=""
    notified_at=""
    escalated_at=""
  fi

  _notify_write_sidecar() {
    printf '{"key": "%s", "notify_state": "%s", "notified_at": "%s", "escalated_at": "%s"}' \
      "$hold_key" "$1" "$2" "$3" >"$sidecar" 2>/dev/null || true
  }

  local now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  if [ "$transition" = "created" ]; then
    if [ "$notify_state" = "sent" ]; then
      return 0
    fi
    local text
    text=$(printf ':lock: *%s* is waiting on you\nReason: %s\nBlocks: %s\nQuestions:\n%s\n\n%s' \
      "$tid" "$reason" "$blocks" "$questions_text" "$(_fleet_answer_where "$tid")")
    local out
    out=$(fleet_slack_post "$tid" "$state_dir" "$text" 2>&1)
    if [[ "$out" == *"log-only"* ]] || [[ "$out" == *"transport failure"* ]] || [[ "$out" == *"rejected"* ]] || [[ "$out" == *"construction failed"* ]]; then
      if [[ "$out" == *"not configured"* ]]; then
        # No Slack configuration at all degrades permanently — nothing will
        # ever succeed until an operator configures it, and retrying every
        # pass would just repeat the same log-only line forever.
        _notify_write_sidecar "sent" "$now" "$escalated_at"
      else
        _notify_write_sidecar "failed" "$notified_at" "$escalated_at"
      fi
    else
      _notify_write_sidecar "sent" "$now" "$escalated_at"
    fi
    echo "$out"
    return 0
  fi

  # transition = escalate
  if [ -n "$escalated_at" ]; then
    return 0
  fi
  local held_epoch now_epoch age_secs escalate_secs
  held_epoch=$(date -u -d "$held_at" +%s 2>/dev/null || echo "0")
  now_epoch=$(date -u +%s)
  age_secs=$((now_epoch - held_epoch))
  escalate_secs=$((${FLEET_HOLD_ESCALATE_HOURS:-24} * 3600))
  if [ "$age_secs" -lt "$escalate_secs" ]; then
    return 0
  fi
  local text
  text=$(printf ':rotating_light: *%s* has been waiting on you for %sh — still unanswered\nReason: %s\nBlocks: %s\nQuestions:\n%s\n\n%s' \
    "$tid" "$((age_secs / 3600))" "$reason" "$blocks" "$questions_text" "$(_fleet_answer_where "$tid")")
  local out
  out=$(fleet_slack_post "$tid" "$state_dir" "$text" 2>&1)
  _notify_write_sidecar "$notify_state" "$notified_at" "$now"
  echo "$out"
  return 0
}

# ── fleet_notify_gate_stop (terminal-gate-stop-notify) ──────────────────────
#
# fleet_notify_gate_stop <tid> <state_dir> <gate_stop_code> [detail]
#
# A ticket that reaches ANY terminal `META|gate-stop|fail|<CODE>` — EXEC_NO_
# ARTIFACT, ADVERSARIAL_BLOCKED, *_EXHAUSTED, BRANCH_DIRECTIVE_INVALID, and
# every other of the ~14 gate-stop codes alike — stops cleanly and waits for
# a human, exactly like a human-hold does. `fleet-detect.sh`'s
# `detect_phase_failures` classifies every one of them severity 1 but
# `PR_REVIEW_VERDICT_UNPARSEABLE`, which is retryable and severity 3 (see
# CLAUDE.md's severity table), and `fleet-monitor.sh`'s intervention loop
# only acts at severity >= 2 — so, unlike a hold (which gets an explicit
# notify carve-out despite its own severity being hard-capped at 1, see
# CLAUDE.md detector #15), a plain gate-stop reached no Slack channel at
# all before this. `fleet_notify_worker_event` doesn't apply either: its own
# docstring is explicit that it is "never called for a clean completion",
# and a gate-stop is exactly that from the worker's point of view — it did
# its job by stopping on purpose.
#
# Deliberately reuses `fleet_slack_post`'s transport and threading (same
# `{tid}-slack-thread.json`, so this reply lands in the same thread as any
# other notification for the ticket) but does NOT go through the human-hold
# store (`_store_set_hold`/hold rows) — a gate-stop already has its own,
# separate resume path (an explicit `fleet-dispatch.sh <EPIC> --resume`,
# per fleet-reconcile.sh's `gate-stopped | gate-held)` branch), so minting a
# hold row here would require this library to also drive that row's release
# on resume, which nothing does — this function's only job is to make sure
# a human doing something else finds out, not to model a new state machine.
#
# Idempotent per (tid, gate_stop_code, detail), same sidecar-with-a-content-
# key idiom as `fleet_notify_hold` just above: a different code or detail
# for the same tid (a later generation's fresh gate-stop, or the same code
# with the iteration-cap detail text a later round adds) resets bookkeeping
# and notifies again; an identical repeat (e.g. `finalize_terminal` running
# twice for one event on a reap retry) does not.
_FLEET_GATE_STOP_RESUME='Resume with `fleet-dispatch.sh <EPIC> --resume` once the underlying condition is fixed.'

# _fleet_dashboard_decides — 0 in a managed deployment: no script and no
# comment records a person's decision there (control-enforcement).
_fleet_dashboard_decides() {
  if declare -f fleet_managed >/dev/null 2>&1; then
    fleet_managed
    return $?
  fi
  # In a subshell: the settings that file fills in are not this caller's.
  (source "$_NOTIFY_DIR/fleet-config.sh" 2>/dev/null &&
    declare -f fleet_managed && fleet_managed) >/dev/null 2>&1
}

# _fleet_answer_where <tid> — where a person answers a question.
_fleet_answer_where() {
  if _fleet_dashboard_decides; then
    printf 'Open %s in the dashboard, then Decisions.' "$1"
  else
    printf 'Answer in a comment on the Linear ticket.'
  fi
}

# _fleet_risk_repair <tid> <reason> — managed: what ends a regression-risk
# stop. The words of regression_risk_repair (regression-risk.sh).
_fleet_risk_repair() {
  local again="Then start $1 again in the dashboard."
  case "$2" in
  section-removed) printf '%s\n' "Put the Regression Risk section back into the ticket's notes.md; its text is in the ticket's manifest, under regression_risks. $again It is a change of the plan, so the plan is approved again, with the risk in it." ;;
  hand-edit) printf '%s\n' "Delete the line \"**Status:** ACKNOWLEDGED\" from the ticket's notes.md: nobody acknowledged the risk there. $again It is a change of the plan, so the plan is approved again, with the risk in it." ;;
  provenance) printf '%s\n' "Delete the entries of regression_acks from the ticket's manifest: they are not a person's. $again" ;;
  record-failed) printf '%s\n' "Make the ticket's manifest file writable again (permissions, disk). $again" ;;
  *) printf '%s\n' "Start $1 in the dashboard: fleetd gives its worker the approved plan, and the risk is part of that plan." ;;
  esac
}

# _fleet_risk_reason <detail> — `reason=` of a regression-risk stop, when it
# is one that regression-risk.sh writes. Nothing else of the log's text.
_fleet_risk_reason() {
  [[ "${1:-}" =~ reason=([a-z-]+) ]] || return 0
  case "${BASH_REMATCH[1]}" in
  unacknowledged | record-failed | section-removed | earlier-risk | provenance | risk-changed | hand-edit)
    printf '%s\n' "${BASH_REMATCH[1]}"
    ;;
  esac
}

# _fleet_gate_stop_next_step <tid> <gate_stop_code> [detail]
#
# What a person does next, by gate-stop code. A code whose release is a
# person's own decision, recorded by a script in their terminal, names that
# script first: a resume alone stops on the same gate again. Any other code
# gets the generic resume line.
#
#   REGRESSION_RISK_UNACKNOWLEDGED — ticket-implement holds until a person
#     runs lib/regression-ack.sh (README "Human Decisions"). For
#     reason=record-failed the manifest write failed, so the file is fixed
#     first. `tid` comes from fleetd's own registry, never the log text.
#   RECONCILE_NOT_FINISHED — no reconcile worker finished with a person's
#     answer; a person starts the ticket again in the dashboard.
_fleet_gate_stop_next_step() {
  local tid="$1" code="$2" detail="${3:-}"
  case "$code" in
  REGRESSION_RISK_UNACKNOWLEDGED)
    if _fleet_dashboard_decides; then
      printf '%s\n' "The regression risk on record is not settled. $(_fleet_risk_repair "$tid" "$(_fleet_risk_reason "$detail")")"
      return 0
    fi
    if [[ "$detail" == *"reason=record-failed"* ]]; then
      printf '%s\n' "The regression risk could not be recorded in the ticket manifest: fix the manifest file first (permissions, disk)."
    fi
    printf '%s\n' "A person must acknowledge the regression risk before implementation can start. Review the \`## ⚠️ Regression Risk\` section of the ticket's notes.md, then in your own terminal, from the tickets root, run:" \
      "\`bash ~/.claude/skills/lib/regression-ack.sh ${tid}\`" \
      "and type back the risk id it asks for. Then resume with \`fleet-dispatch.sh <EPIC> --resume\`."
    ;;
  RECONCILE_NOT_FINISHED)
    # Managed only. Answered already: a new start gives the answer again.
    printf '%s\n' "Start ${tid} again in the dashboard. You do not have to answer again."
    ;;
  *)
    printf '%s\n' "$_FLEET_GATE_STOP_RESUME"
    ;;
  esac
}

# _fleet_gate_stop_comment <tid> <state_dir> <gate_stop_code> <detail> <content_key>
#
# One tracker comment for a gate-stop whose release is a person's own
# decision recorded in their terminal, so the ticket itself says what to do,
# not only the Slack channel (approval holds get theirs from
# gate_hold.post_gate_hold_comment). Today that is REGRESSION_RISK_
# UNACKNOWLEDGED alone; any other code returns at once.
#
# The body is built from the ticket id, fixed sentences and the `reason=`
# value only when it is one regression-risk.sh writes; the rest of the log
# detail (the risk hash, free text) never reaches the tracker.
#
# Idempotent per (tid, code, detail) through its own sidecar,
# `{tid}-gate-stop-comment.json`, kept apart from the Slack one so a Slack
# retry never posts a second comment and a failed comment is retried on the
# next pass even after Slack succeeded. Transport: linear-api.sh
# `save_comment` (an already-defined `save_comment` is used as is), run in a
# subshell. Fail-soft: never changes the caller's result.
_fleet_gate_stop_comment() {
  local tid="$1" state_dir="$2" code="$3" detail="${4:-}" content_key="$5"
  [ "$code" = "REGRESSION_RISK_UNACKNOWLEDGED" ] || return 0

  local sidecar sidecar_key=""
  local notify_dir
  notify_dir=$(_fleet_notify_state_dir "$state_dir") || return 0
  sidecar="${notify_dir}/${tid}-gate-stop-comment.json"
  if [ -f "$sidecar" ]; then
    sidecar_key=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('key',''))" "$sidecar" 2>/dev/null) || sidecar_key=""
  fi
  [ "$sidecar_key" = "$content_key" ] && return 0

  local reason why
  reason=$(_fleet_risk_reason "$detail")
  case "$reason" in
  record-failed) why="The regression risk could not be recorded in the ticket manifest. Fix the manifest file first (permissions, disk)." ;;
  risk-changed) why="The Regression Risk section changed after it was acknowledged." ;;
  earlier-risk) why="An earlier recorded version of the Regression Risk section was never acknowledged." ;;
  section-removed) why="The Regression Risk section was removed from notes.md after it was recorded; removing it does not acknowledge it." ;;
  hand-edit) why="The Regression Risk section was only edited by hand; editing notes.md acknowledges nothing." ;;
  *) why="The plan touches code an earlier fix touched, and no person has acknowledged that regression risk." ;;
  esac

  local body
  if _fleet_dashboard_decides; then
    case "$reason" in
    record-failed) why="The regression risk could not be recorded in the ticket manifest." ;;
    section-removed) why="The plan was approved without the Regression Risk section that is on record, so nobody was shown the risk." ;;
    hand-edit) why="The approved notes.md says that the risk was acknowledged. Nobody did that." ;;
    provenance) why="The ticket manifest holds an acknowledgement that is not a person's." ;;
    *) why="The worker that reached the implement step had no approved plan from fleetd." ;;
    esac
    body=$(printf '%s\n' \
      '⚠️ **Pipeline stopped — the regression risk is not settled**' \
      '' \
      "**Why:** ${why}" \
      '' \
      "$(_fleet_risk_repair "$tid" "$reason")")
  else
    body=$(printf '%s\n' \
      '⚠️ **Pipeline stopped — regression risk needs a person'"'"'s acknowledgement**' \
      '' \
      "**Why:** ${why}" \
      '' \
      'Review the `## ⚠️ Regression Risk` section of the ticket'"'"'s notes.md. Then, in your own terminal, from the tickets root, run:' \
      '' \
      '```' \
      "bash ~/.claude/skills/lib/regression-ack.sh ${tid}" \
      '```' \
      '' \
      'and type back the risk id it asks for. Then resume the ticket with `fleet-dispatch.sh <EPIC> --resume`.')
  fi

  local rc=1
  if declare -f save_comment >/dev/null 2>&1; then
    save_comment "$tid" "$body" >/dev/null 2>&1 && rc=0
  else
    local api="" cand
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if cand=$(fleet_script_root_lib linear-api.sh); then api="$cand/linear-api.sh"; fi
    else
      for cand in "$_NOTIFY_DIR/../../ticket-auto-pipeline/lib/linear-api.sh" "$HOME/.claude/skills/lib/linear-api.sh"; do
        if [ -f "$cand" ]; then
          api="$cand"
          break
        fi
      done
    fi
    if [ -z "$api" ]; then
      echo "fleet-notify: linear-api.sh not found; regression-risk comment for ${tid} not posted"
      return 0
    fi
    (
      # shellcheck source=/dev/null
      source "$api" >/dev/null 2>&1 || exit 1
      save_comment "$tid" "$body" >/dev/null 2>&1
    ) && rc=0
  fi

  if [ "$rc" -eq 0 ]; then
    printf '{"key": "%s", "comment_state": "posted"}' "$content_key" >"$sidecar" 2>/dev/null || true
  else
    echo "fleet-notify: regression-risk comment for ${tid} failed; retried on the next pass"
  fi
  return 0
}

fleet_notify_gate_stop() {
  local tid="$1" state_dir="$2" gate_stop_code="$3" detail="${4:-}"

  if [ -z "$gate_stop_code" ]; then
    echo "fleet-notify: fleet_notify_gate_stop: no gate_stop_code for ${tid} — nothing to notify"
    return 0
  fi

  local content_key
  if command -v sha256sum >/dev/null 2>&1; then
    content_key=$(printf '%s\x1f%s' "$gate_stop_code" "$detail" | sha256sum | awk '{print $1}')
  else
    content_key=$(printf '%s\x1f%s' "$gate_stop_code" "$detail" | shasum -a 256 | awk '{print $1}')
  fi

  _fleet_gate_stop_comment "$tid" "$state_dir" "$gate_stop_code" "$detail" "$content_key"

  local sidecar
  local notify_dir
  notify_dir=$(_fleet_notify_state_dir "$state_dir") || return 0
  sidecar="${notify_dir}/${tid}-gate-stop-notify.json"
  local sidecar_key="" notify_state=""
  if [ -f "$sidecar" ]; then
    sidecar_key=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('key',''))" "$sidecar" 2>/dev/null) || sidecar_key=""
    notify_state=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('notify_state',''))" "$sidecar" 2>/dev/null) || notify_state=""
  fi
  if [ "$content_key" != "$sidecar_key" ]; then
    notify_state=""
  fi
  if [ "$notify_state" = "sent" ]; then
    return 0
  fi

  local text
  text=$(printf ':octagonal_sign: *%s* gate-stopped — needs a human\nCode: %s' "$tid" "$gate_stop_code")
  if [ -n "$detail" ]; then
    text="${text}
Detail: ${detail}"
  fi
  text="${text}

$(_fleet_gate_stop_next_step "$tid" "$gate_stop_code" "$detail")"

  local out
  out=$(fleet_slack_post "$tid" "$state_dir" "$text" 2>&1)
  if [[ "$out" == *"log-only"* ]] || [[ "$out" == *"transport failure"* ]] || [[ "$out" == *"rejected"* ]] || [[ "$out" == *"construction failed"* ]]; then
    if [[ "$out" == *"not configured"* ]]; then
      printf '{"key": "%s", "notify_state": "sent"}' "$content_key" >"$sidecar" 2>/dev/null || true
    else
      printf '{"key": "%s", "notify_state": "failed"}' "$content_key" >"$sidecar" 2>/dev/null || true
    fi
  else
    printf '{"key": "%s", "notify_state": "sent"}' "$content_key" >"$sidecar" 2>/dev/null || true
  fi
  echo "$out"
  return 0
}

# ── fleet_notify_readiness (dor-readiness-gate-foundation, Decision 10) ─────
#
# fleet_notify_readiness <tid> <state_dir> <reason>
# reason: "stale" | "blocking-sibling"
#
# Every other severity-capped-at-1 detector in this codebase
# (`detect_human_hold`, `detect_observer_findings`, `detect_worker_api_errors`,
# `detect_outbox_staleness`) pairs its cap with an active `fleet_notify_*`
# push — a WARN nobody actively reads is the same failure shape as the
# 40-day/160h invisible-hold incidents `fleet_notify_hold` (PR #326) already
# fixed once. `detect_stalled_approved_children`'s stale/blocking-sibling
# readiness findings (task 7.5) are no exception.
#
# Built on `fleet_notify_gate_stop`'s exact sidecar-with-a-content-key
# idiom, one JSON object per ticket keyed by reason rather than one sidecar
# file per reason — a ticket can be BOTH stale and blocking a sibling at
# once, and each reason's own "sent" state must survive the other reason's
# write. Fires at most once per (tid, reason); never touches severity, and
# degrades to a log-only line (via `fleet_slack_post`) when Slack is not
# configured, exactly like every other notifier here.
fleet_notify_readiness() {
  local tid="$1" state_dir="$2" reason="$3"

  case "$reason" in
  stale | blocking-sibling) ;;
  *)
    echo "fleet-notify: fleet_notify_readiness: unknown reason '${reason}'" >&2
    return 1
    ;;
  esac

  local sidecar
  local notify_dir
  notify_dir=$(_fleet_notify_state_dir "$state_dir") || return 0
  sidecar="${notify_dir}/${tid}-readiness-notify.json"
  local notify_state=""
  if [ -f "$sidecar" ]; then
    notify_state=$(python3 -c "
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
print(d.get(sys.argv[2], ''))
" "$sidecar" "$reason" 2>/dev/null) || notify_state=""
  fi
  if [ "$notify_state" = "sent" ]; then
    return 0
  fi

  # dor-quality-score task 7.2: score/gaps are reported only — this
  # notifier never decides anything from them, it just reads whatever is
  # already cached on the manifest (never a live computation) and appends
  # it to the message when present.
  local _fnr_extra=""
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    local _fnr_ready _fnr_score _fnr_gaps
    _fnr_ready=$(get_ticket_manifest_field "$tid" ready 2>/dev/null)
    _fnr_score=$(echo "$_fnr_ready" | jq -r '.score // empty' 2>/dev/null) || _fnr_score=""
    _fnr_gaps=$(echo "$_fnr_ready" | jq -r '(.gaps // []) | join(",")' 2>/dev/null) || _fnr_gaps=""
    if [ -n "$_fnr_score" ]; then
      _fnr_extra="
score: ${_fnr_score}"
      [ -n "$_fnr_gaps" ] && _fnr_extra="${_fnr_extra} | gaps: ${_fnr_gaps}"
    fi

    # dor-semantic-evaluator task 7.3: SEMANTIC_* codes and disputed
    # deterministic codes, report-only exactly like score/gaps above — this
    # notifier never branches on them, it just reads the cached manifest.
    # planner-refinement-convergence 5.1: a disputed code the audit demoted
    # (a key of ready.demoted) no longer blocks, so it gets no waive hint.
    local _fnr_semantic_codes
    _fnr_semantic_codes=$(echo "$_fnr_ready" | jq -r '[(.missing // [])[] | select(startswith("SEMANTIC_"))] | join(",")' 2>/dev/null) || _fnr_semantic_codes=""
    if [ -n "$_fnr_semantic_codes" ]; then
      _fnr_extra="${_fnr_extra}
semantic: ${_fnr_semantic_codes}"
    fi
    local _fnr_disputed
    _fnr_disputed=$(echo "$_fnr_ready" | jq -r \
      --arg tid "$tid" \
      '((.demoted // {}) | if type == "object" then keys else [] end) as $demoted
       | [(.semantic.audit // [])[] | select(.verdict == "disputed")
        | select(.code as $c | ($demoted | index($c)) == null)
        | "\(.code) (\(.reason)) — waive: dor-check.sh --waive \($tid) \(.code) \"\(.reason)\""]
       | join("; ")' 2>/dev/null) || _fnr_disputed=""
    if [ -n "$_fnr_disputed" ]; then
      _fnr_extra="${_fnr_extra}
disputed: ${_fnr_disputed}"
    fi
  fi

  local text
  case "$reason" in
  stale)
    text=$(printf ':hourglass_flowing_sand: *%s* has been not-ready for over %sh%s\n\nCheck what it is missing with `dor-check.sh %s`, or waive a code with `dor-check.sh --waive %s <CODE> <reason>`.' \
      "$tid" "${FLEET_READY_STALE_HOURS:-48}" "$_fnr_extra" "$tid" "$tid")
    ;;
  blocking-sibling)
    text=$(printf ':link: *%s* is not-ready and is blocking a dependent ticket%s\n\nResolve its readiness (or waive the blocking code) to unblock downstream work.' "$tid" "$_fnr_extra")
    ;;
  esac

  local out
  out=$(fleet_slack_post "$tid" "$state_dir" "$text" 2>&1)
  local write_state="sent"
  if [[ "$out" == *"log-only"* ]] || [[ "$out" == *"transport failure"* ]] || [[ "$out" == *"rejected"* ]] || [[ "$out" == *"construction failed"* ]]; then
    if [[ "$out" != *"not configured"* ]]; then
      write_state="failed"
    fi
  fi
  python3 -c "
import json, sys
path, reason, state = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(path) as f:
        d = json.load(f)
except Exception:
    d = {}
d[reason] = state
with open(path, 'w') as f:
    json.dump(d, f)
" "$sidecar" "$reason" "$write_state" 2>/dev/null || true
  echo "$out"
  return 0
}

# ── fleet_notify_gate_held (routine-approve-gate-notify) ────────────────────
#
# fleet_notify_gate_held <tid> <state_dir> <held_at>
#
# The ordinary "complex ticket, awaiting the `approved` label" hold —
# pipeline-finalize.sh's `held: gate` outcome, written at STEP_2_5 of every
# complex ticket that isn't pre-approved. This is NOT `fleet_notify_hold`
# (that fires only for `held: human`, the agent-raised-a-question hold) and
# NOT `fleet_notify_gate_stop` (that fires only for a genuine structural
# `META|gate-stop|fail|<CODE>`). Before this function, `held: gate` reached
# no Slack channel at all: `detect_human_hold` explicitly excludes it, and
# `detect_abandoned`'s held-branch only ever surfaces it as a dashboard WARN
# after `FLEET_ABANDON_WARN_HOURS` — never a push. Since every complex ticket
# passes through this state, it was the single most common "needs a human"
# moment with zero visibility.
#
# `held_at` is the timestamp field of the `META|outcome|info|held: gate` log
# line (its content-key input) — a fresh hold (re-approved, re-held on a
# later generation) carries a new timestamp and notifies again; the same
# hold instance re-observed on a later reconcile pass does not.
#
# Two callers since gate-hold-notify: fleet-reconcile.sh (above) and
# fleetd (`supervisor._announce_gate_hold_created`, called once when either
# the gate-hold intake or phase dispatch creates the `hold_kind='gate'`
# row). Both derive the key with `fleet_gate_held_key` below, the one
# derivation, so the shared sidecar sends one message per hold, whichever
# caller is first. `why` (optional, 4th arg) is fleetd's plain sentence for
# the hold reason; without it the generic approval sentence is used (the
# hold is not always a complex ticket).
#
# `log_file` (optional, 6th arg; one-approval-action D10) is the ticket's
# pipeline log. With it, the message also carries what the person is being
# asked: `_fleet_gate_held_question`, one line of fixed words from
# ticket-auto-pipeline's read-only `hold-question.sh text <tid> auto <log>`.
# fleet-reconcile.sh passes it. fleetd does not: it asked once already and
# sends the line inside `why`. No script, a failure or no line leaves the
# message as it was.
#
# One hold, one message, whatever the key (follow-up to #847): the key of
# one hold can change after it was sent. fleetd announces a phase-dispatch
# hold with no outbox record and no outcome line under `hold:{hold_id}`;
# a later manual router run on that ticket writes a `held: gate` line (and
# a `gate-held` record), and the key moves. So the sidecar also records the
# hold the message was sent for (`hold_id`, the 5th arg, else the ticket's
# open `hold_kind='gate'` row in fleetd's store). A send under a different
# key is skipped while that same hold is still the open gate row. Once
# fleetd releases it (or a new hold replaces it), the key decides again.
# With no store (no fleetd, no row), only the key decides, as before.
_fleet_gate_held_key() {
  # _fleet_gate_held_key <outbox_file> — `{seq}@{ts}` of the latest
  # `gate-held` record, or nothing. A malformed line is skipped.
  local outbox="$1"
  wz_view "$outbox" && [ -f "$outbox" ] || return 0
  jq -rR 'fromjson? | select(.event == "gate-held") | "\(.seq)@\(.ts)"' \
    "$_WZ_PATH" 2>/dev/null | tail -1
}

# fleet_gate_held_key <tid> <log_file> [outbox_file]
#
# The sidecar key of a ticket's current gate hold: the one derivation both
# fleet-reconcile.sh and fleetd use.
#   1. `{seq}@{ts}` of the latest `gate-held` outbox record;
#   2. else the timestamp of the latest `META|outcome|info|held: gate` log
#      line (no outbox file, or an outbox with no `gate-held` record);
#   3. else nothing. The caller picks its own fallback then. Reconcile
#      sends nothing in that case, because it notifies only for a
#      `held: gate` line, so fleetd's `hold:{hold_id}` cannot collide.
# `outbox_file` defaults to `{tid}-outbox.jsonl` in FLEET_PIPELINE_LOG_DIR
# (the resolved dir fleetd hands reconcile), else beside the log file.
fleet_gate_held_key() {
  local tid="$1" log_file="$2" outbox="${3:-}"
  if [ -z "$outbox" ]; then
    outbox="${FLEET_PIPELINE_LOG_DIR:-$(dirname "$log_file")}/${tid}-outbox.jsonl"
  fi
  local key
  key=$(_fleet_gate_held_key "$outbox")
  if [ -z "$key" ] && wz_view "$log_file" && [ -f "$log_file" ]; then
    key=$(command grep -E '\|META\|outcome\|info\|held: gate' "$_WZ_PATH" 2>/dev/null |
      tail -1 | cut -d'|' -f1)
  fi
  printf '%s' "$key"
  return 0
}

# _fleet_open_gate_hold_id <tid> <state_dir> — hold_id of the ticket's open
# `hold_kind='gate'` row in fleetd's store (`{state_dir}/fleet-state.db`),
# or nothing. Read-only (sqlite `mode=ro`, parameterised query); prints
# nothing when the store is off, absent or unreadable.
_fleet_open_gate_hold_id() {
  local tid="$1" state_dir="$2"
  [ "${FLEET_STORE_ENABLE:-true}" = "true" ] || return 0
  local db="${state_dir}/${FLEET_STORE_DB_NAME:-fleet-state.db}"
  [ -s "$db" ] || return 0
  python3 -c '
import sqlite3, sys, urllib.request
try:
    conn = sqlite3.connect(
        "file:" + urllib.request.pathname2url(sys.argv[1]) + "?mode=ro",
        uri=True, timeout=2)
    row = conn.execute(
        "SELECT hold_id FROM tickets WHERE tid = ? AND held = 1 "
        "AND hold_kind = ?", (sys.argv[2], "gate")).fetchone()
    print(row[0] if row and row[0] else "", end="")
except Exception:
    pass
' "$db" "$tid" 2>/dev/null || true
  return 0
}

# _fleet_gate_held_question <tid> <log_file> — the question line, or nothing.
# Runs with a short timeout and only PATH, HOME and REPOS_ROOT, so nothing
# the script sources can be steered into writing. The output is checked
# again here: fixed words, allow-listed axis names and integers only.
_fleet_gate_held_question() {
  local tid="$1" log_file="$2" dir script="" out=""
  local -a zone=()
  [ -n "$log_file" ] && [ -f "$log_file" ] || return 0
  # Two-user deployment: what the script opens the log with.
  ! wz_on || zone=(FLEET_ZONE_TOOL="${FLEET_ZONE_TOOL:-}" FLEET_CONTROL_STATE_DIR="${FLEET_CONTROL_STATE_DIR:-}")
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    # The script root only, whatever CLAUDE_SKILLS_LIB says. The cleared
    # environment gets the setting, and the root's lib folder under the name
    # the pipeline's scripts find their siblings by.
    dir=$(fleet_script_root_lib hold-question.sh) || return 0
    out=$(env -i PYTHONSAFEPATH=1 PATH="$PATH" HOME="${HOME:-}" REPOS_ROOT="${REPOS_ROOT:-}" \
      FLEET_SCRIPT_ROOT="$FLEET_SCRIPT_ROOT" CLAUDE_SKILLS_LIB="$dir" "${zone[@]}" \
      timeout 5 bash "$dir/hold-question.sh" text "$tid" auto "$log_file" </dev/null 2>/dev/null) || return 0
  else
    for dir in "${CLAUDE_SKILLS_LIB:-}" "$_NOTIFY_DIR/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
      [ -n "$dir" ] && [ -f "$dir/hold-question.sh" ] || continue
      script="$dir/hold-question.sh"
      break
    done
    [ -n "$script" ] || return 0
    out=$(env -i PYTHONSAFEPATH=1 PATH="$PATH" HOME="${HOME:-}" REPOS_ROOT="${REPOS_ROOT:-}" "${zone[@]}" \
      timeout 5 bash "$script" text "$tid" auto "$log_file" </dev/null 2>/dev/null) || return 0
  fi
  [[ "$out" =~ ^[A-Za-z0-9\ \(\)\;:,.-]+$ ]] && [ "${#out}" -le 400 ] || return 0
  printf '%s' "$out"
  return 0
}

# _fleet_gate_held_no_browser <log_file> — rc 0 when the log's last entry-gate
# hold line is the no-browser switch's (`held: verify needs a browser`,
# VERIFY_NO_BROWSER=true in the pipeline's gate-check.sh). No approval ends
# that hold, so its message names no approve command.
_fleet_gate_held_no_browser() {
  local log_file="${1:-}" line
  [ -n "$log_file" ] && wz_view "$log_file" && [ -f "$log_file" ] || return 1
  line=$(command grep -a -E '^[^|]*\|GATE\|gate\|fail\|held: ' "$_WZ_PATH" 2>/dev/null | tail -1) || line=""
  case "$line" in *'|GATE|gate|fail|held: verify needs a browser'*) return 0 ;; esac
  return 1
}

# The sentence of the no-browser hold: the same as the pipeline's
# verify_no_browser_reason (lib/verify-mode.sh) and fleetd's
# gate_hold.GATE_HOLD_REASON_TEXT (held equal by fleetd/tests/test_gate_hold.py).
_FLEET_NO_BROWSER_WHY="This ticket is checked in a browser, and this host forbids the browser (VERIFY_NO_BROWSER=true). Run the ticket on a host with a browser, or state another verify mode: put the line Verify mode: api-only (or build-only, diff-only, live-backend) at the top of the ticket's plan (simple-fix.md, or notes.md for an openspec ticket). A ticket that states no mode and that nothing places counts as browser."

# fleet_notify_gate_held <tid> <state_dir> <held_at> [why] [hold_id] [log_file]
# A hold no approval ends (the no-browser switch) is known by its sentence
# (fleetd passes it as `why`) or, with a log file, by the log's last hold
# line (fleet-reconcile.sh). Its message names no approve command.
fleet_notify_gate_held() {
  local tid="$1" state_dir="$2" held_at="${3:-}" why="${4:-}" hold_id="${5:-}" log_file="${6:-}" kind=""

  local content_key
  if command -v sha256sum >/dev/null 2>&1; then
    content_key=$(printf '%s' "$held_at" | sha256sum | awk '{print $1}')
  else
    content_key=$(printf '%s' "$held_at" | shasum -a 256 | awk '{print $1}')
  fi

  local sidecar
  local notify_dir
  notify_dir=$(_fleet_notify_state_dir "$state_dir") || return 0
  sidecar="${notify_dir}/${tid}-gate-held-notify.json"
  local sidecar_key="" notify_state="" sidecar_hold=""
  if [ -f "$sidecar" ]; then
    sidecar_key=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('key',''))" "$sidecar" 2>/dev/null) || sidecar_key=""
    notify_state=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('notify_state',''))" "$sidecar" 2>/dev/null) || notify_state=""
    sidecar_hold=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('hold_id',''))" "$sidecar" 2>/dev/null) || sidecar_hold=""
  fi
  # The hold this send is for: the caller's, else the open gate row's.
  local open_hold
  open_hold=$(_fleet_open_gate_hold_id "$tid" "$state_dir")
  [ -n "$hold_id" ] || hold_id="$open_hold"
  case "$hold_id" in *[!A-Za-z0-9:_.-]*) hold_id="" ;; esac
  # Already sent for this hold under another key, and it is still the
  # ticket's open gate row: the same hold, so nothing more is sent.
  if [ "$notify_state" = "sent" ] && [ -n "$sidecar_hold" ] &&
    [ "$sidecar_hold" = "$open_hold" ]; then
    return 0
  fi
  if [ "$content_key" != "$sidecar_key" ]; then
    notify_state=""
  fi
  if [ "$notify_state" = "sent" ]; then
    # Same key, already sent. A send made before the hold had a row (the
    # reconcile path, first) learns its hold now, so a later key change
    # for this same hold is still recognised.
    if [ -z "$sidecar_hold" ] && [ -n "$hold_id" ]; then
      printf '{"key": "%s", "notify_state": "sent", "hold_id": "%s"}' "$content_key" "$hold_id" >"$sidecar" 2>/dev/null || true
    fi
    return 0
  fi

  if [ "$why" = "$_FLEET_NO_BROWSER_WHY" ]; then
    kind="no-approval"
  elif [ -z "$why" ] && _fleet_gate_held_no_browser "$log_file"; then
    kind="no-approval"
    why="$_FLEET_NO_BROWSER_WHY"
  fi
  [ -n "$why" ] || why="The ticket is waiting for a person's approval."
  local question=""
  [ "$kind" = "no-approval" ] || question=$(_fleet_gate_held_question "$tid" "$log_file") || question=""
  [ -z "$question" ] || why="$why $question"
  local text
  text=$(printf ':raised_hand: *%s* needs your approval\n%s\n\nApprove in your own terminal, from the tickets root:\n`bash ~/.claude/skills/ticket-approve/approve.sh %s`\nThen re-dispatch the epic.' \
    "$tid" "$why" "$tid")
  ! _fleet_dashboard_decides ||
    text=$(printf ':raised_hand: *%s* is held before its implementation\n%s\n\n%s' \
      "$tid" "$why" "$(_fleet_answer_where "$tid")")
  [ "$kind" != "no-approval" ] ||
    text=$(printf ':raised_hand: *%s* is held and waits for a person\n%s\n\nThere is nothing to approve. fleetd runs the check again every few minutes.' \
      "$tid" "$why")

  local out
  out=$(fleet_slack_post "$tid" "$state_dir" "$text" 2>&1)
  if [[ "$out" == *"log-only"* ]] || [[ "$out" == *"transport failure"* ]] || [[ "$out" == *"rejected"* ]] || [[ "$out" == *"construction failed"* ]]; then
    if [[ "$out" == *"not configured"* ]]; then
      printf '{"key": "%s", "notify_state": "sent", "hold_id": "%s"}' "$content_key" "$hold_id" >"$sidecar" 2>/dev/null || true
    else
      printf '{"key": "%s", "notify_state": "failed", "hold_id": "%s"}' "$content_key" "$hold_id" >"$sidecar" 2>/dev/null || true
    fi
  else
    printf '{"key": "%s", "notify_state": "sent", "hold_id": "%s"}' "$content_key" "$hold_id" >"$sidecar" 2>/dev/null || true
  fi
  echo "$out"
  return 0
}

# ── Epic walkthrough (epic-walkthrough) ──────────────────────────────────────
# One Slack message per epic, the first time a fleet scan finds every child
# Done and at least one recordings manifest. The caller
# (_fleet_epic_walkthrough_check, fleet-detect.sh) decides when; this file
# owns the mark and the text.

# fleet_epic_walkthrough_sidecar <epic> <state_dir> — path of the epic's mark.
# rc 1 and nothing printed when the notifier's directory cannot be used.
fleet_epic_walkthrough_sidecar() {
  local notify_dir
  notify_dir=$(_fleet_notify_state_dir "$2") || return 1
  printf '%s/%s-walkthrough-notify.json' "$notify_dir" "$1"
}

# fleet_epic_walkthrough_text <epic> — the message. Fixed text plus the epic
# id: no ticket title, no frame, no path of a frame.
fleet_epic_walkthrough_text() {
  printf 'Every ticket of %s is Done. To watch the epic as one film, run from the tickets root: `bash ~/.claude/skills/lib/record-stitch.sh video --epic %s`. It builds the video when usable frames exist.' "$1" "$1"
}

# fleet_epic_walkthrough_claim <epic> <state_dir> [child_count]
# Writes the mark with noclobber, so the write fails when the file exists:
# of two scans at the same moment exactly one returns 0. Returns 1 when the
# mark exists, the epic id is not an id, or the state dir is not writable.
fleet_epic_walkthrough_claim() {
  local epic="${1:-}" state_dir="${2:-}" children="${3:-0}"
  [ -n "$epic" ] && [ -n "$state_dir" ] || return 1
  case "$epic" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  case "$children" in '' | *[!0-9]*) children=0 ;; esac
  local sidecar now
  sidecar=$(fleet_epic_walkthrough_sidecar "$epic" "$state_dir") || return 1
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || now=""
  (
    set -o noclobber
    printf '{"claimed_at": "%s", "children": %s}\n' "$now" "$children" >"$sidecar"
  ) 2>/dev/null || return 1
  return 0
}

# fleet_notify_epic_walkthrough <epic> <state_dir> [child_count]
# Claims the mark, then posts. Only the claimant posts. The mark is written
# before the post on purpose: a Slack failure after it loses the message
# (fleet_slack_post returns 0 in every case), which is accepted for a hint.
# With Slack not configured the message is the log-only line and the epic is
# still marked. Always returns 0.
fleet_notify_epic_walkthrough() {
  local epic="${1:-}" state_dir="${2:-}" children="${3:-0}"
  fleet_epic_walkthrough_claim "$epic" "$state_dir" "$children" || return 0
  fleet_slack_post "$epic" "$state_dir" "$(fleet_epic_walkthrough_text "$epic")" || true
  return 0
}
