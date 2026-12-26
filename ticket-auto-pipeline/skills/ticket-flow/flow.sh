#!/usr/bin/env bash
# ticket-flow: deterministic LOCAL state-machine executor
# (tracker-flow-projection-cutover, Change 2 of the tracker-decoupling
# authority-flip programme).
#
# flow.sh performs NO tracker I/O. Its inputs are workflow.json and the
# ticket's local manifest; its outputs are the manifest and exactly one
# outbox event per invocation (flow-local-transitions spec). The tracker
# receives its column/label projection later, asynchronously, from
# lib/board-drivers/linear.sh via the outbox — never from this script.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"
source "$LIB_DIR/heartbeat.sh"
# linear-api.sh is deliberately NOT sourced — flow.sh no longer fetches or
# mutates the issue, fetches the team, or resolves label/state ids.
source "$LIB_DIR/planned-ticket-check.sh" 2>/dev/null || true
source "$LIB_DIR/branch-directive-check.sh" 2>/dev/null || true
source "$LIB_DIR/epic-precondition.sh"
# verifier_latest_verdict backs the verdict gate below (issue #368).
if [ -f "$LIB_DIR/verifier-result.sh" ]; then
  source "$LIB_DIR/verifier-result.sh"
elif [ -f "$SCRIPT_DIR/../../lib/verifier-result.sh" ]; then
  source "$SCRIPT_DIR/../../lib/verifier-result.sh"
fi
# fence-check.sh backs the generation fence guard below.
if [ -f "$LIB_DIR/fence-check.sh" ]; then
  source "$LIB_DIR/fence-check.sh"
elif [ -f "$SCRIPT_DIR/../../lib/fence-check.sh" ]; then
  source "$SCRIPT_DIR/../../lib/fence-check.sh"
fi
# events.sh: the sole way a transition's fact reaches the outbox. No longer
# an optional dual-write side channel — every transition emits through it.
if [ -f "$LIB_DIR/events.sh" ]; then
  source "$LIB_DIR/events.sh"
elif [ -f "$SCRIPT_DIR/../../lib/events.sh" ]; then
  source "$SCRIPT_DIR/../../lib/events.sh"
fi
# human-terminal.sh backs the person-only trigger check below. When it cannot
# be found, those triggers are refused (never allowed).
if [ -f "$LIB_DIR/human-terminal.sh" ]; then
  source "$LIB_DIR/human-terminal.sh"
elif [ -f "$SCRIPT_DIR/../../lib/human-terminal.sh" ]; then
  source "$SCRIPT_DIR/../../lib/human-terminal.sh"
fi
# manifest-write.sh: the manifest is now the only state flow.sh reads and
# writes. No longer optional — every transition depends on it.
if [ -f "$LIB_DIR/manifest-write.sh" ]; then
  source "$LIB_DIR/manifest-write.sh"
elif [ -f "$SCRIPT_DIR/../../lib/manifest-write.sh" ]; then
  source "$SCRIPT_DIR/../../lib/manifest-write.sh"
fi

SM="$SCRIPT_DIR/workflow.json"

usage() {
  echo "Usage: $0 <TICKET-ID> <TRIGGER> [--generation N] [--state-dir DIR] [--data key=value ...] [--reason TEXT] [--dry-run] [--override REASON] [--provenance human|policy]" >&2
  echo "" >&2
  echo "  --reason TEXT   Same as --data reason=TEXT (required by the cancel trigger)" >&2
  echo "      cancel is a person's command: refused (exit 15) for a fleetd worker (FLEET_WORKER_PID set)." >&2
  echo "      needs-info-resolved is refused the same way (a generation counts too)." >&2
  echo "  --generation N   Caller's generation token (default: \$FLEET_GENERATION, which fleetd sets for every worker)" >&2
  echo "  --state-dir DIR   Fleet state directory for fence marker lookup" >&2
  echo "  --override REASON   Force a verdict-gated trigger past a trailing FAIL/BLOCK verifier-result" >&2
  echo "      A person's call: refused (exit 15) for a fleetd worker" >&2
  echo "      (FLEET_WORKER_PID set, or a generation from FLEET_GENERATION/--generation)." >&2
  echo "  --provenance human|policy   Who approved (human-approve/pr-iterate only; default human)" >&2
  echo "      Provenance human, and the human-reject trigger, need a person at an" >&2
  echo "      interactive terminal: refused (exit 15) in an agent or fleetd-worker" >&2
  echo "      session and with no controlling terminal. A person runs, from the" >&2
  echo "      tickets root: bash ~/.claude/skills/ticket-approve/approve.sh <ID>" >&2
  echo "      (or bash ~/.claude/skills/ticket-reject/reject.sh <ID>)." >&2
  echo "" >&2
  echo "Exit codes: 0 ok, 1 usage, 3 unknown trigger, 8 precondition, 9/10 generation fence," >&2
  echo "  11 verdict gate, or uat-pass with a pull request that is not merged," >&2
  echo "  12 an earlier pending event could not be emitted," >&2
  echo "  13 REPOS_ROOT unset or log dir unresolvable (STATE_ROOT_STRICT=true)," >&2
  echo "  14 ticket is cancelled (no trigger applies any more)," >&2
  echo "  15 a person-only trigger without a person at a terminal, or --override from a" >&2
  echo "  fleetd worker, 42 ticket in flight" >&2
  echo "" >&2
  echo "Valid triggers (from workflow.json):" >&2
  jq -r '.triggers | keys[]' "$SM" 2>/dev/null | sed 's/^/  /' >&2
  exit 1
}

TICKET_ID="${1:-}"
TRIGGER="${2:-}"
shift 2 2>/dev/null || true

[ -z "$TICKET_ID" ] && usage
[ -z "$TRIGGER" ] && usage
[[ "$TICKET_ID" =~ ^[A-Z]+-[0-9]+$ ]] || {
  echo "Invalid TICKET_ID: $TICKET_ID" >&2
  exit 1
}

# ── Parse optional flags ────────────────────────────────────────────────────

DRY_RUN=false
CALLER_GENERATION=""
FLEET_STATE_DIR="${FLEET_STATE_DIR:-}"
OVERRIDE_REASON=""
PROVENANCE="human"
NO_DRAIN=false
declare -A DATA=()
# A flag that takes a value must have one. Without this check `--data` as the
# last argument crashed on an empty array subscript, and the other value
# flags tripped set -e on the final shift (review QA-5).
_need_value() {
  if [ "$2" -lt 2 ]; then
    echo "flow.sh: $1 requires a value" >&2
    usage
  fi
}
while [ $# -gt 0 ]; do
  case "$1" in
  --dry-run) DRY_RUN=true ;;
  # fleetd, for a trigger it fires while it holds its lock: no board is
  # called here, its pusher pass projects the event. Not in the usage text:
  # nobody else has a pass that comes after.
  --no-drain) NO_DRAIN=true ;;
  --generation)
    _need_value "$1" $#
    CALLER_GENERATION="$2"
    shift
    ;;
  --state-dir)
    _need_value "$1" $#
    FLEET_STATE_DIR="$2"
    shift
    ;;
  --override)
    _need_value "$1" $#
    OVERRIDE_REASON="$2"
    shift
    ;;
  --provenance)
    _need_value "$1" $#
    PROVENANCE="$2"
    shift
    ;;
  --data)
    _need_value "$1" $#
    key="${2%%=*}"
    val="${2#*=}"
    if [ -z "$key" ] || [ "$key" = "$2" ]; then
      echo "flow.sh: --data expects key=value, got '$2'" >&2
      usage
    fi
    DATA["$key"]="$val"
    shift
    ;;
  --reason)
    # Shorthand for --data reason=<text> (the cancel trigger, GitHub #770).
    _need_value "$1" $#
    DATA["reason"]="$2"
    shift
    ;;
  *)
    # Unknown arguments used to be ignored, so a typo such as `--dryrun`
    # silently ran a real transition (review QA-5).
    echo "flow.sh: unknown argument: $1" >&2
    usage
    ;;
  esac
  shift
done

# ── Generation token: one source for both fence checks ──────────────────────
# fleetd exports FLEET_GENERATION into every worker it spawns
# (fleetd/supervisor.py spawn_worker), and no caller passes --generation. So
# the flag defaults to the environment; without this every transition after a
# fleet kill exited 9, because the fence marker is never cleared (review
# ARCH-1). The resolved value is exported back as FLEET_GENERATION so
# emit_event (lib/events.sh), which runs its own fence check from that
# variable, judges the same token flow.sh did. Before, `--generation` alone
# passed flow.sh's fence while emit_event refused and the event was lost.
CALLER_GENERATION="${CALLER_GENERATION:-${FLEET_GENERATION:-}}"
if [ -n "$CALLER_GENERATION" ]; then
  if ! [[ "$CALLER_GENERATION" =~ ^[0-9]+$ ]]; then
    echo "flow.sh: invalid generation token '${CALLER_GENERATION}' — must be a non-negative integer" >&2
    exit 1
  fi
  export FLEET_GENERATION="$CALLER_GENERATION"
fi

# ── Pipeline log helper ─────────────────────────────────────────────────────

# The pipeline log path arrives as LOG_FILE (flow-run.sh, older callers) or
# as TAP_LOG, the name phase agents export since GitHub #575 — a bare
# LOG_FILE in an agent's environment is read by Spring Boot as its own log
# file, so the exported name is namespaced. Shell-local from here on.
LOG_FILE="${LOG_FILE:-${TAP_LOG:-}}"
# GitHub #904: this ticket's lines never land in another ticket's log
# (lib/log-route.sh). Not in a dry run, which writes nothing.
if [ -n "$LOG_FILE" ] && ! $DRY_RUN; then
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/../../lib/log-route.sh" 2>/dev/null ||
    source "$LIB_DIR/log-route.sh" 2>/dev/null || true
  ! declare -f log_route_for_ticket >/dev/null 2>&1 || LOG_FILE=$(log_route_for_ticket "$TICKET_ID" "$LOG_FILE")
fi
# Whether the log was there before this run wrote to it: the schema header
# below creates a missing one, and the verdict gate must not take that new
# file for a log with no verdict in it.
_LOG_WAS_THERE=false
[ -z "$LOG_FILE" ] || [ ! -f "$LOG_FILE" ] || _LOG_WAS_THERE=true

# --dry-run is side-effect free (review QA-4): no log lines, no heartbeat,
# no manifest bootstrap, no pending-event replay. Every writer below checks
# DRY_RUN itself, so a refusal path (exit 8/9/10/11) still reports on
# stderr in a dry run but leaves nothing on disk.
_log() {
  ! $DRY_RUN || return 0
  [ -n "${LOG_FILE:-}" ] || return 0
  IFS='|' read -r _ph _st _status _msg <<<"$1"
  _plog "$LOG_FILE" "$_ph" "$_st" "$_status" "$_msg"
}

# ── Heartbeat helpers (GitHub #530) ─────────────────────────────────────────
# hb_write rejects a malformed or nested DETAIL with rc 1. Every heartbeat in
# this script is advisory, so a rejected entry must never change flow.sh's
# outcome: under `set -e` a bare hb_gate failure would abort the transition
# (the warn-only ILLEGAL_TRANSITION case) or turn a deliberate exit 8/9/10/11
# into exit 1. _hb_gate swallows the failure; hb_write already reported it
# on stderr.
_hb_gate() {
  ! $DRY_RUN || return 0
  hb_gate "$@" || true
}

# _hb_detail key value [key value ...] -> compact flat JSON object with string
# values, built by jq so quotes, newlines and control characters in a value
# can never produce invalid JSON.
_hb_detail() {
  jq -nc '$ARGS.positional as $a
    | reduce range(0; $a | length; 2) as $i ({}; . + {($a[$i]): ($a[$i + 1] // "")})' \
    --args "$@" 2>/dev/null || echo '{}'
}

_emit_schema_header() {
  ! $DRY_RUN || return 0
  [ -n "${LOG_FILE:-}" ] || return 0
  if [ ! -s "$LOG_FILE" ]; then
    _log "META|schema|info|1"
  fi
}

# ── Manifest bootstrap ───────────────────────────────────────────────────────
# Makes the ticket manifest-addressable before any manifest write. Epics
# always have a manifest from ticket-planner's write_epic_manifest — this is
# ticket-only. Fail-soft: a manifest-write failure must never silently
# corrupt flow.sh's own exit code beyond the manifest write's own failure
# path below.
_ensure_manifest() {
  ! $DRY_RUN || return 0
  declare -f ensure_ticket_manifest >/dev/null 2>&1 || return 0
  $IS_EPIC && return 0
  ensure_ticket_manifest "$TICKET_ID" 2>/dev/null || true
}

# ── Approval manifest writes ────────────────────────────────────────────────
# Two rules, one per direction. A ticket never carries an approval nobody
# gave for the work ahead of it, and a write that failed is never hidden.
#
# _clear_approval_first — re-claim, implement-complete and cancel remove the
# approval BEFORE the transition is written, and a clear that fails refuses
# the trigger: exit 1, `META|flow-refused|fail|APPROVAL_CLEAR_FAILED`, the
# stage, flags, rev and outbox untouched. A caller reads exit 1 as "nothing
# applied" and may retry. When the clear works and the transition write
# then fails (exit 1, MANIFEST_WRITE_FAILED), the approval stays cleared and
# `META|flow-warn|warn|APPROVAL_CLEARED_NOT_APPLIED` says it must be given
# again. Cleared first, a crash between the two writes
# leaves a ticket with no approval, which the gates hold; cleared second, it
# left a moved ticket that still read approved.
#   cancel (GitHub #770): a retired ticket carries no approval.
#   implement-complete (Ready -> Review): what makes uat-fail's Review ->
#   Ready path safe. Nothing re-approves a ticket that loops back to Ready
#   before it is dispatched again.
# An epic has no approval and is skipped.
_clear_approval_first() {
  case "$TRIGGER" in
  re-claim | implement-complete | cancel) ;;
  *) return 0 ;;
  esac
  ! $IS_EPIC || return 0
  declare -f set_ticket_approval >/dev/null 2>&1 || return 0
  # Was there an approval to lose? Read before the clear, for the log line
  # of a transition write that fails after it (below).
  if declare -f get_ticket_manifest_field >/dev/null 2>&1 &&
    [ "$(get_ticket_manifest_field "$TICKET_ID" approved 2>/dev/null || true)" = "true" ]; then
    _APPROVAL_WAS_CLEARED=true
  fi
  local _rc=0
  set_ticket_approval "$TICKET_ID" false 2>/dev/null || _rc=$?
  [ "$_rc" -ne 0 ] || return 0
  _APPROVAL_WAS_CLEARED=false
  echo "flow.sh: the approval of ${TICKET_ID} could not be cleared (rc ${_rc}); '${TRIGGER}' not applied" >&2
  _log "META|flow-refused|fail|APPROVAL_CLEAR_FAILED trigger=${TRIGGER} rc=${_rc} — the approval is cleared before the transition, nothing applied"
  exit 1
}

# _write_approval_manifest — human-approve and pr-iterate record the approval
# after the transition. A failed write leaves the ticket unapproved, which
# the gates hold, so the transition stands and the exit code is unchanged;
# the failure is logged (`META|flow-warn|warn|APPROVAL_WRITE_FAILED`) and
# printed on stderr.
_write_approval_manifest() {
  declare -f set_ticket_approval >/dev/null 2>&1 || return 0
  case "$TRIGGER" in
  human-approve | pr-iterate)
    local _rc=0
    set_ticket_approval "$TICKET_ID" true "$PROVENANCE" 2>/dev/null || _rc=$?
    if [ "$_rc" -ne 0 ]; then
      echo "flow.sh: the approval of ${TICKET_ID} was not recorded (rc ${_rc}); '${TRIGGER}' applied, the ticket reads unapproved" >&2
      _log "META|flow-warn|warn|APPROVAL_WRITE_FAILED trigger=${TRIGGER} rc=${_rc} — the ticket reads unapproved"
    fi
    ;;
  esac
}

# ── Validate workflow.json ─────────────────────────────────────────────

if ! jq '.' "$SM" >/dev/null 2>&1; then
  echo "workflow.json is not valid JSON: $SM" >&2
  exit 1
fi

# ── Dispatch trigger via JSON ────────────────────────────────────────────────

def=$(jq --arg t "$TRIGGER" '.triggers[$t] // empty' "$SM")
if [ -z "$def" ]; then
  echo "Unknown trigger: $TRIGGER" >&2
  echo "Valid triggers:" >&2
  jq -r '.triggers | keys[]' "$SM" | sed 's/^/  /' >&2
  exit 3
fi

# ── cancel is not a worker's trigger ────────────────────────────────────────
# Retiring a ticket is a person's command (/ticket-cancel, cancel.sh), and no
# pipeline phase fires it. A fleetd worker (FLEET_WORKER_PID set) is refused
# with exit 15, whatever its generation: before the lock and any write, in a
# dry run too, with no log line. Cancelling an epic's cleanup ticket releases
# the epic, so a worker's cancel would be a release nobody gave. An accident
# guard while fleetd and its workers are one Linux user.
if [ "$TRIGGER" = "cancel" ] && [ -n "${FLEET_WORKER_PID:-}" ]; then
  echo "flow.sh: 'cancel' not applied for ${TICKET_ID} — retiring a ticket is a person's decision and is refused in a fleetd-worker context (FLEET_WORKER_PID set). A person runs /ticket-cancel ${TICKET_ID} --reason \"<why>\"." >&2
  exit 15
fi

# ── needs-info-resolved is not a worker's trigger ───────────────────────────
# `needs-info` holds a ticket until a person has answered. The flag is cleared
# by a person (approve.sh, or /ticket-flow in their own session) or by fleetd
# when it releases the hold; no pipeline phase fires this. A fleetd worker
# (FLEET_WORKER_PID or FLEET_GENERATION set) is refused with exit 15: before
# the lock and any write, in a dry run too, with no log line. An accident
# guard, as for cancel above.
if [ "$TRIGGER" = "needs-info-resolved" ] &&
  { [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; }; then
  echo "flow.sh: 'needs-info-resolved' not applied for ${TICKET_ID} — the hold waits for a person's answer and is not released in a fleetd-worker context (FLEET_WORKER_PID/FLEET_GENERATION set). A person runs /ticket-flow ${TICKET_ID} needs-info-resolved in their own session." >&2
  exit 15
fi

# ── Required --data keys (GitHub #770) ──────────────────────────────────────
# A trigger's `requires_data` names the --data keys it cannot run without
# (cancel needs a reason: the outbox event and the log record carry it).
# Checked before the lock and any write. A value of only whitespace is empty.
while IFS= read -r _req_key; do
  [ -n "$_req_key" ] || continue
  if [ -z "${DATA[$_req_key]//[[:space:]]/}" ]; then
    echo "flow.sh: '${TRIGGER}' requires --data ${_req_key}=<value> (or --${_req_key} <value>)" >&2
    exit 1
  fi
done < <(echo "$def" | jq -r '.requires_data[]? // empty')

# ── Person-only triggers ────────────────────────────────────────────────────
# An approval or a rejection recorded as a person's must come from a person.
# human-approve and pr-iterate write the manifest's approval fact with the
# given provenance; `human` (also the default, so that a caller who names no
# provenance is never trusted more than one who does) and the human-reject
# trigger are refused with exit 15 unless lib/human-terminal.sh finds no
# agent or fleetd-worker session and a controlling terminal. The pipeline's
# own approvals (gate-check.sh's auto-approve of a simple ticket,
# ticket-pr-iterate) pass `--provenance policy` and are not affected; the
# entry gate does not accept a policy approval for a complex or manual-mode
# ticket. Checked before the lock and any write, in a dry run too. Nothing
# is logged: the ticket's log may already end with its outcome.
case "$TRIGGER" in
human-approve | pr-iterate)
  # `ledger`: fleetd names a person's decision from its ledger, for the stage
  # and the reports (managed deployment). A label: nothing trusts it.
  _prov="$PROVENANCE"
  if [ "$_prov" = ledger ] && [ "$TRIGGER" = human-approve ] &&
    declare -f managed_here >/dev/null 2>&1 && managed_here; then
    _prov=policy
  fi
  case "$_prov" in
  human | policy) ;;
  *)
    echo "flow.sh: invalid --provenance '${PROVENANCE}' (expected human|policy)" >&2
    exit 1
    ;;
  esac
  ;;
esac
_person_only=false
case "$TRIGGER" in
human-reject) _person_only=true ;;
human-approve | pr-iterate)
  if [ "$PROVENANCE" = "human" ]; then _person_only=true; fi
  ;;
esac
if $_person_only; then
  if ! declare -f human_terminal_require >/dev/null 2>&1; then
    echo "flow.sh: '${TRIGGER}' not applied for ${TICKET_ID} — lib/human-terminal.sh not found, so a person cannot be confirmed. Reinstall the plugin." >&2
    exit 15
  fi
  ! declare -f managed_refuse >/dev/null 2>&1 || managed_refuse "$TICKET_ID" || exit 15
  human_terminal_require "flow.sh" "record a person's decision ('${TRIGGER}' for ${TICKET_ID})" || exit 15
fi

# ── --override is a person's call ───────────────────────────────────────────
# The skills give `--override <reason>` to a person, as a slash command in
# their own session. A fleetd worker (FLEET_WORKER_PID, or a generation from
# FLEET_GENERATION or --generation) is refused with exit 15, whatever the
# trigger: before the lock and any write, in a dry run too, with no log line.
# Not a protection while fleetd and its workers are one Linux user: a worker
# that unsets both names is not stopped.
if [ -n "$OVERRIDE_REASON" ]; then
  _worker_ctx=false
  if declare -f human_terminal_worker_context >/dev/null 2>&1; then
    ! human_terminal_worker_context || _worker_ctx=true
  elif [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; then
    _worker_ctx=true
  fi
  if $_worker_ctx; then
    echo "flow.sh: '${TRIGGER}' not applied for ${TICKET_ID} — --override is a person's decision and is refused in a fleetd-worker context (FLEET_WORKER_PID/FLEET_GENERATION set). A person runs it in their own session." >&2
    exit 15
  fi
fi

# ── Manifest root (GitHub #608) ─────────────────────────────────────────────
# Every manifest read and write resolves REPOS_ROOT. Unset, the readers below
# return rc 3, which the `|| true` guards cannot tell apart from rc 1 ("no
# manifest yet"): the from-check then logged a misleading ILLEGAL_TRANSITION
# "from <none>" and the manifest write died under set -e with no message.
# Refuse up front, before the from-check and before any manifest write. A dry
# run refuses too: its "current" stage would be just as wrong. The key is
# flow-refused, not flow-error: flow-run.sh writes its own flow-error line
# for the same exit, and pipeline-postmortem.sh counts each flow-error line.
#
# GitHub #902: an agent's Bash call is a fresh shell, so the env it sourced
# in an earlier call is gone. Before refusing, resolve the root the way
# ticket-create/create.sh does: the ticket env file, then ./CLAUDE.md
# (lib/repos-root-resolve.sh; an exported REPOS_ROOT is never changed). The
# two must agree and be plain text (#818), else this is a refusal too.
if [ -z "${REPOS_ROOT:-}" ]; then
  if ! declare -f repos_root_resolve >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/../../lib/repos-root-resolve.sh" 2>/dev/null ||
      source "$LIB_DIR/repos-root-resolve.sh" 2>/dev/null || true
  fi
  _rr_rc=1
  if declare -f repos_root_resolve >/dev/null 2>&1; then
    _rr_rc=0
    repos_root_resolve "flow.sh" "$TICKET_ID" || _rr_rc=$?
  fi
  if [ "$_rr_rc" -eq 0 ]; then
    _emit_schema_header
    _log "META|flow-env|info|REPOS_ROOT resolved from the ${REPOS_ROOT_SOURCE} (unset in the caller's shell)"
  elif [ "$_rr_rc" -eq 3 ]; then
    _emit_schema_header
    _log "META|flow-refused|fail|REPOS_ROOT_AMBIGUOUS trigger=${TRIGGER} — ticket env file and ./CLAUDE.md disagree or are not plain text, nothing applied"
    exit 13
  fi
fi
if [ -z "${REPOS_ROOT:-}" ]; then
  _emit_schema_header
  echo "flow.sh: REPOS_ROOT is not set — cannot read or write the ticket manifest for ${TICKET_ID}; '${TRIGGER}' not applied. Run 'source ~/.claude/skills/lib/ticket-env.sh ${TICKET_ID}' or export REPOS_ROOT, then retry." >&2
  _log "META|flow-refused|fail|REPOS_ROOT_UNSET trigger=${TRIGGER} — manifest root unresolvable, nothing applied"
  exit 13
fi

# ── Per-ticket log dir (state-root-anchor, review ARCH-5) ───────────────────
# The outbox, its lock, the origin sidecar and the board cursors live in the
# dir lib/log-dir.sh resolves from FLEET_PIPELINE_LOG_DIR (absolute) or the
# $REPOS_ROOT/.ticket-auto/log-dir anchor — never from this process's cwd.
# Resolved here, before the flow lock and any manifest write, so that under
# STATE_ROOT_STRICT=true an unresolvable dir refuses with exit 13 and writes
# nothing at all (not even the lock). In legacy mode it warns once and the
# writers keep today's ./logs. A resolved dir is exported, so emit_event and
# the exit-time drain name the same directory.
if ! declare -f ticket_log_dir_or_legacy_set >/dev/null 2>&1; then
  if [ -f "$LIB_DIR/log-dir.sh" ]; then
    source "$LIB_DIR/log-dir.sh"
  elif [ -f "$SCRIPT_DIR/../../lib/log-dir.sh" ]; then
    source "$SCRIPT_DIR/../../lib/log-dir.sh"
  fi
fi
if declare -f ticket_log_dir_or_legacy_set >/dev/null 2>&1; then
  _ld_rc=0
  ticket_log_dir_or_legacy_set || _ld_rc=$?
  if [ "$_ld_rc" -ne 0 ]; then
    echo "flow.sh: '${TRIGGER}' not applied for ${TICKET_ID} — set FLEET_PIPELINE_LOG_DIR to an absolute path or run /ticket-env-check to anchor the log dir, then retry." >&2
    exit 13
  fi
  if _ld_abs=$(ticket_log_dir 2>/dev/null); then
    export FLEET_PIPELINE_LOG_DIR="$_ld_abs"
  fi
fi

# ── Concurrent-execution lock (flock FD 9) ──────────────────────────────────
# One resolver for every caller (review ARCH-3): lib/flow-lock.sh anchors the
# lock at $REPOS_ROOT/.ticket-auto/locks (TICKET_FLOW_LOCK_DIR overrides), so
# every flow.sh copy — plugin cache, ~/.claude/skills sync, a checkout — and
# fleet-intervene.sh's _flow_mutex_held open the same file. It used to sit
# beside the running script, so two copies never excluded each other. Taken
# after the REPOS_ROOT refusal above, which is what makes the anchor
# resolvable; nothing before this point writes ticket state.
if ! declare -f flow_lock_path >/dev/null 2>&1; then
  if [ -f "$LIB_DIR/flow-lock.sh" ]; then
    source "$LIB_DIR/flow-lock.sh"
  elif [ -f "$SCRIPT_DIR/../../lib/flow-lock.sh" ]; then
    source "$SCRIPT_DIR/../../lib/flow-lock.sh"
  fi
fi
if ! declare -f flow_lock_path >/dev/null 2>&1 ||
  ! FLOW_LOCK_FILE=$(flow_lock_path "$TICKET_ID"); then
  echo "flow.sh: cannot resolve the flow lock for ${TICKET_ID} (lib/flow-lock.sh missing or TICKET_FLOW_LOCK_DIR/REPOS_ROOT unusable)" >&2
  exit 1
fi
wz_mkdir "$(dirname "$FLOW_LOCK_FILE")"
wz_open lock "$FLOW_LOCK_FILE" || {
  echo "flow.sh: the flow lock for ${TICKET_ID} is refused" >&2
  exit 1
}
exec 9>"$_WZ_PATH"
wz_close
if ! flock -n -E 42 9; then
  echo "ticket already in flight: $TICKET_ID" >&2
  exit 42
fi

# ── Derive state machine variables from trigger def ─────────────────────────

NEW_STATE_NAME=$(echo "$def" | jq -r '.to // empty')

ADD_LABEL_NAMES=()
while IFS= read -r label; do
  [ -z "$label" ] && continue
  ADD_LABEL_NAMES+=("$label")
done < <(echo "$def" | jq -r '.adds[]? // empty')

REMOVE_LABEL_NAMES=()
while IFS= read -r label; do
  [ -z "$label" ] && continue
  REMOVE_LABEL_NAMES+=("$label")
done < <(echo "$def" | jq -r '.removes[]? // empty')

# ── Epic discriminator (resolved from the manifest only — flow-local-
# transitions spec: "SHALL NOT require an issue payload fetched from the
# tracker"). The synthetic payload carries only the identifier, so
# is_epic_issue's manifest-existence check is the operative arm — every
# epic already has a manifest from write_epic_manifest before any flow.sh
# trigger fires against it, so the label/description fallback arms (which
# need real issue data this script no longer fetches) are never reached in
# practice.
EPIC_PAYLOAD=$(jq -nc --arg id "$TICKET_ID" '{identifier: $id}')
IS_EPIC=false
_EPIC_RC=0
is_epic_issue "$EPIC_PAYLOAD" || _EPIC_RC=$?
[ "$_EPIC_RC" -ne 0 ] || IS_EPIC=true

_manifest_get() {
  if $IS_EPIC; then
    get_epic_manifest_field "$TICKET_ID" "$1" 2>/dev/null
  else
    get_ticket_manifest_field "$TICKET_ID" "$1" 2>/dev/null
  fi
}

_manifest_set_transition() {
  if $IS_EPIC; then
    set_epic_transition "$TICKET_ID" "$1" "$2" "$3"
  else
    set_ticket_transition "$TICKET_ID" "$1" "$2" "$3"
  fi
}

# _manifest_clear_pending <EXPECTED_REV> — clears pending_event only while the
# manifest's rev is still the one the event was written with (review ARCH-4).
_manifest_clear_pending() {
  if $IS_EPIC; then
    clear_epic_pending_event "$TICKET_ID" "$1"
  else
    clear_pending_event "$TICKET_ID" "$1"
  fi
}

# _manifest_pending_snapshot — prints `{pending_event, rev}` read from the
# manifest in one jq call, so the replayed event's idem key comes from the
# rev written in the same atomic write as the event itself.
_manifest_pending_snapshot() {
  local _p
  if $IS_EPIC; then
    _p=$(get_epic_manifest_path "$TICKET_ID" 2>/dev/null) || return 1
  else
    _p=$(get_ticket_manifest_path "$TICKET_ID" 2>/dev/null) || return 1
  fi
  [ -f "$_p" ] || return 1
  _manifest_jq -c '{pending: (.pending_event // null), rev: ((.rev // 0) | tostring)}' "$_p" 2>/dev/null
}

# Guarded with `|| true` — get_ticket_manifest_field/get_epic_manifest_field
# return 1 for "no manifest yet" (a brand-new ticket, before _ensure_manifest
# has run below), and a bare `var=$(failing_cmd)` under `set -e` aborts the
# whole script silently on that exit code (set-e-bare-and-guard-gotcha).
#
# A read that control was refused (two-user deployment) is not "no manifest":
# the ticket may be Canceled, and the checks below could not see it.
# Older copies of the two libraries (a half sync) have neither name; they also
# give no such answer, so only wz_on is asked then.
declare -f manifest_refused >/dev/null 2>&1 ||
  manifest_refused() { [ "${1:-0}" -eq 2 ] && declare -f wz_on >/dev/null 2>&1 && wz_on; }
declare -f _manifest_refused >/dev/null 2>&1 || _manifest_refused() { return 1; }
_stop_if_refused() {
  manifest_refused "$1" || _manifest_refused "$1" || return 0
  echo "flow.sh: the manifest of ${TICKET_ID} could not be read; '${TRIGGER}' not applied" >&2
  exit 13
}
_stop_if_refused "$_EPIC_RC" # a refused epic manifest: this may be an epic
CURRENT_STAGE=$(_manifest_get stage) || _stop_if_refused $?
CURRENT_FLAGS_JSON=$(_manifest_get flags) || _stop_if_refused $?
# -s: on empty input (no manifest, or no flags in it) `jq -e` exits 0 on jq 1.6.
echo "$CURRENT_FLAGS_JSON" | jq -es '.[] | type == "array"' >/dev/null 2>&1 || CURRENT_FLAGS_JSON='[]'
CURRENT_REV=$(_manifest_get rev) || _stop_if_refused $?
[[ "$CURRENT_REV" =~ ^[0-9]+$ ]] || CURRENT_REV=0

# ── Enforced stage refusals (GitHub #770) ───────────────────────────────────
# Unlike the warn-only `from` check below, these two refuse the trigger.
#
# Tombstone: a stage listed in workflow.json's `tombstone_stages` (Canceled)
# is final. Every trigger is refused there with exit 14 unless it declares
# `allow_from_tombstone` (only cancel does, so a repeat is harmless). This is
# what keeps a worker that was still running when its ticket was cancelled
# from moving it back to Ready or Review: its generation is still current, so
# the fence alone would let it through.
#
# refuse_from: stages a trigger may never leave (cancel names Done — finished
# work is not retired).
#
# Both write nothing — no log line, no heartbeat, no manifest change, no
# event. The ticket's run is over and its log already ends with its outcome
# line (pipeline-log-format.md rule 6), so the refusal goes to stderr only.
# flow-run.sh does not log exit 14 either.
if [ -n "$CURRENT_STAGE" ]; then
  if jq -e --arg s "$CURRENT_STAGE" '(.tombstone_stages // []) | index($s) != null' "$SM" >/dev/null 2>&1 &&
    [ "$(echo "$def" | jq -r '.allow_from_tombstone // false')" != "true" ]; then
    echo "flow.sh: ${TICKET_ID} is ${CURRENT_STAGE} — '${TRIGGER}' not applied. A cancelled ticket takes no further transition; file a new ticket to redo the work." >&2
    exit 14
  fi
  if echo "$def" | jq -e --arg s "$CURRENT_STAGE" '(.refuse_from // []) | index($s) != null' >/dev/null 2>&1; then
    echo "flow.sh: '${TRIGGER}' is refused from ${CURRENT_STAGE} on ${TICKET_ID} — nothing applied" >&2
    exit 8
  fi
fi

_emit_schema_header

_log "META|trigger-def|info|${TRIGGER}:$(echo "$def" | jq -c '.')"
_hb_gate "trigger-dispatch" "fired" "trigger ${TRIGGER} dispatched" "$(_hb_detail trigger "$TRIGGER")"

# ── Warn-only from-precondition check (D-2) ─────────────────────────────────
# Compares the trigger's declared origin against the manifest's stage —
# never a live tracker state. Still does not block the mutation.
#
# A manifest with no `stage` (every new one: write_ticket_manifest and
# ensure_ticket_manifest never write the field) or no manifest at all is a
# ticket nothing has moved yet, so it is judged as workflow.json's
# `initial_state` (GitHub #766). Before, the first appraise-start of every
# ticket logged "ILLEGAL_TRANSITION ... from <none>". Only this check reads
# the stand-in: CURRENT_STAGE and the manifest keep "no stage" as it is. A
# manifest with a real stage is compared as before.
EXPECTED_FROM=$(echo "$def" | jq -r '.from // empty')
_FROM_STAGE="$CURRENT_STAGE"
_from_stage_note=""
if [ -z "$_FROM_STAGE" ]; then
  _FROM_STAGE=$(jq -r '.initial_state // empty' "$SM" 2>/dev/null) || _FROM_STAGE=""
  [ -z "$_FROM_STAGE" ] || _from_stage_note=" (no stage recorded)"
fi
if [ -n "$EXPECTED_FROM" ] && [ "$EXPECTED_FROM" != "null" ]; then
  _from_match=false
  if echo "$def" | jq -e '.from | type == "array"' >/dev/null 2>&1; then
    if echo "$def" | jq -e --arg state "$_FROM_STAGE" '.from | index($state) != null' >/dev/null 2>&1; then
      _from_match=true
    fi
  else
    if [ "$_FROM_STAGE" = "$EXPECTED_FROM" ]; then
      _from_match=true
    fi
  fi
  if ! $_from_match; then
    # .from may be an array, which `jq -r` pretty-prints over several lines —
    # flatten it to "A,B" for both the log line and the flat heartbeat DETAIL.
    _expected_from_flat=$(echo "$def" | jq -r '.from | if type == "array" then join(",") else tostring end')
    _log "META|flow-warn|info|ILLEGAL_TRANSITION — ${TICKET_ID} attempted ${TRIGGER} from ${_FROM_STAGE:-<none>}${_from_stage_note}, expected from ${_expected_from_flat}"
    _hb_gate "flow-warn" "warn" "ILLEGAL_TRANSITION" \
      "$(_hb_detail ticket "$TICKET_ID" trigger "$TRIGGER" actual "$_FROM_STAGE" expected_from "$_expected_from_flat")"
  fi
fi

# ── Preconditions ────────────────────────────────────────────────────────────
# The discriminator and evaluator live in lib/epic-precondition.sh so that
# tests exercise this exact code path instead of re-implementing the
# condition. Resolved entirely from EPIC_PAYLOAD (manifest-backed) above —
# no tracker fetch.
_precondition_reject() {
  local _subject="$1"
  local _rc="$2"
  if [ "$_rc" -eq 9 ]; then
    echo "flow.sh: refusing to proceed — unknown precondition declared for '${_subject}'" >&2
    _log "META|precondition|fail|unknown precondition for ${_subject}"
  else
    echo "flow.sh: precondition failed for '${_subject}' on ${TICKET_ID}" >&2
    _log "META|precondition|fail|${_subject} rejected on ${TICKET_ID}"
    _hb_gate "precondition" "fail" "${_subject} precondition rejected" "$(_hb_detail ticket "$TICKET_ID" subject "$_subject")"
  fi
  exit 8
}

_trigger_precondition=$(echo "$def" | jq -r '.precondition // empty')
_pre_rc=0
check_precondition "$_trigger_precondition" "$TRIGGER" "$EPIC_PAYLOAD" || _pre_rc=$?
[ "$_pre_rc" -eq 0 ] || _precondition_reject "$TRIGGER" "$_pre_rc"

# ── Generation fence guard ────────────────────────────────────────────────────
_fence_rc=0
check_generation_fence "$TICKET_ID" "$CALLER_GENERATION" "${FLEET_STATE_DIR:-}" || _fence_rc=$?
case "$_fence_rc" in
0)
  if [ "$FENCE_CHECK_STATUS" = "current" ]; then
    _log "META|fence-guard|info|generation ${CALLER_GENERATION} > fenced ${FENCE_CHECK_FENCED_GEN}, allowed"
  fi
  ;;
9)
  echo "flow.sh: fence guard — missing generation token for fenced ticket ${TICKET_ID} (fenced at generation ${FENCE_CHECK_FENCED_GEN})" >&2
  _log "META|fence-guard|fail|missing generation token for fenced ticket ${TICKET_ID}"
  _hb_gate "fence-guard" "fail" "missing generation token" "$(_hb_detail ticket "$TICKET_ID" fenced_gen "$FENCE_CHECK_FENCED_GEN")"
  exit 9
  ;;
10)
  echo "flow.sh: fence guard — generation ${CALLER_GENERATION} is superseded by fenced generation ${FENCE_CHECK_FENCED_GEN} for ${TICKET_ID}" >&2
  _log "META|fence-guard|fail|generation ${CALLER_GENERATION} <= fenced ${FENCE_CHECK_FENCED_GEN}"
  _hb_gate "fence-guard" "fail" "superseded generation" \
    "$(_hb_detail ticket "$TICKET_ID" caller_gen "$CALLER_GENERATION" fenced_gen "$FENCE_CHECK_FENCED_GEN")"
  exit 10
  ;;
esac

# ── Verdict gate (VERDICT_FAIL_NOT_ENFORCED, issue #368) ────────────────────
_verdict_gate=$(echo "$def" | jq -r '.verdict_gate // false')
# Unarmed is loud, never silent (GitHub #598 B): with no pipeline log, or a
# verifier-result.sh predating the reader, the gate cannot see any verdict.
# The transition still goes through (absence of evidence is not failure),
# but stderr and the heartbeat say the gate did not run.
if [ "$_verdict_gate" = "true" ] && { ! $_LOG_WAS_THERE || ! declare -f verifier_latest_verdict >/dev/null 2>&1; }; then
  _unarmed_why="no pipeline log (LOG_FILE/TAP_LOG unset)"
  if [ -n "${LOG_FILE:-}" ]; then
    _unarmed_why="verifier_latest_verdict not loaded"
    $_LOG_WAS_THERE || _unarmed_why="the pipeline log did not exist before this run (${LOG_FILE//|/ })"
  fi
  echo "flow.sh: WARNING — verdict gate UNARMED for '${TRIGGER}' on ${TICKET_ID}: ${_unarmed_why}; no verifier-result was checked" >&2
  _log "META|verdict-gate|warn|UNARMED trigger=${TRIGGER} — ${_unarmed_why}"
  _hb_gate "verdict-gate" "warn" "verdict gate unarmed: ${_unarmed_why}" "$(_hb_detail ticket "$TICKET_ID" trigger "$TRIGGER")"
fi
if [ "$_verdict_gate" = "true" ] && declare -f verifier_latest_verdict >/dev/null 2>&1 && [ -n "${LOG_FILE:-}" ]; then
  _failing_verdicts=$(verifier_latest_verdict "$LOG_FILE")
  if [ -n "$_failing_verdicts" ]; then
    _failing_summary=$(printf '%s' "$_failing_verdicts" | tr '|' ':' | tr '\n' ';' | sed 's/;$//')
    if [ -n "$OVERRIDE_REASON" ]; then
      _override_reason_safe="${OVERRIDE_REASON//|/ }"
      _log "META|verdict-override|info|trigger=${TRIGGER} reason=${_override_reason_safe} superseded=${_failing_summary}"
      _hb_gate "verdict-override" "ok" "verdict gate overridden" "$(_hb_detail ticket "$TICKET_ID" trigger "$TRIGGER")"
    else
      echo "flow.sh: refusing '${TRIGGER}' for ${TICKET_ID} — trailing FAIL/BLOCK verifier-result(s): ${_failing_summary}. Pass --override <reason> to force past this." >&2
      _log "META|verdict-gate|fail|trigger=${TRIGGER} blocked by ${_failing_summary}"
      _hb_gate "verdict-gate" "fail" "trailing FAIL/BLOCK verifier-result blocks trigger" "$(_hb_detail ticket "$TICKET_ID" trigger "$TRIGGER")"
      exit 11
    fi
  fi
fi

# ── Merge gate: Done means delivered ────────────────────────────────────────
# A trigger declaring `"merge_gate": true` (uat-pass) is refused with exit 11
# while the ticket's log records a pull request that is not known to be
# merged (ticket_pipeline_pr_merge_state: the merge poll's observations in
# runs.jsonl, else the log's own merge record). A log that names no pull
# request passes as before. --override is for the verdict gate and does not
# pass this one: a person merges, the merge is recorded, and the UAT step
# runs again. Local files only, no network.
# Which log: every ticket log that exists among the resolved log dir
# (lib/log-dir.sh: an absolute FLEET_PIPELINE_LOG_DIR, else the anchor), the
# folder of the caller's LOG_FILE, and the legacy ./logs when no dir
# resolves. Each is judged; one that records a pull request not known to be
# merged refuses, so neither a LOG_FILE elsewhere nor an empty resolved dir
# decides alone. No ticket log in any of them: the gate is unarmed and says
# so (stderr, META|merge-gate|warn|UNARMED, heartbeat), as the verdict gate
# does; the transition goes through.
_merge_gate=$(echo "$def" | jq -r '.merge_gate // false')
if [ "$_merge_gate" = "true" ]; then
  _mg_dirs=()
  _mg_anchor=""
  if declare -f ticket_log_dir >/dev/null 2>&1; then
    _mg_anchor=$(ticket_log_dir 2>/dev/null) || _mg_anchor=""
  fi
  [ -z "$_mg_anchor" ] || _mg_dirs+=("$_mg_anchor")
  [ -z "${LOG_FILE:-}" ] || _mg_dirs+=("$(dirname "$LOG_FILE")")
  [ -n "$_mg_anchor" ] || _mg_dirs+=("${FLEET_PIPELINE_LOG_DIR:-./logs}")
  _mg_seen=":"
  _mg_found=0
  _mg_unarmed=""
  for _mg_ws in "${_mg_dirs[@]}"; do
    _mg_real=$(cd "$_mg_ws" 2>/dev/null && pwd -P) || continue
    case "$_mg_seen" in *":$_mg_real:"*) continue ;; esac
    _mg_seen="$_mg_seen$_mg_real:"
    _mg_log="$_mg_ws/${TICKET_ID}-pipeline.log"
    [ -e "$_mg_log" ] || [ -L "$_mg_log" ] || continue
    _mg_found=1
    if ! declare -f ticket_pipeline_pr_merge_state >/dev/null 2>&1; then
      _mg_unarmed="ticket_pipeline_pr_merge_state not loaded"
      break
    fi
    _mg_state=$(ticket_pipeline_pr_merge_state "$TICKET_ID" "$_mg_ws" 2>/dev/null) || true
    case "$_mg_state" in
    merged | no-pr) ;;
    *)
      _mg_pr=$(ticket_pipeline_pr_ref "$_mg_log" 2>/dev/null | cut -f2) || _mg_pr=""
      case "$_mg_pr" in '' | *[!0-9]*) _mg_pr="" ;; esac
      case "$_mg_state" in
      open | closed) _mg_what="pull request${_mg_pr:+ $_mg_pr} is ${_mg_state}, not merged" ;;
      merged-other-base) _mg_what="pull request${_mg_pr:+ $_mg_pr} was merged into another branch than the ticket's base" ;;
      *) _mg_what="pull request${_mg_pr:+ $_mg_pr} is not known to be merged (${_mg_state:-unreadable})" ;;
      esac
      echo "flow.sh: refusing '${TRIGGER}' for ${TICKET_ID} — ${_mg_what} (log: ${_mg_log}). Merge it, then run the UAT step again once the merge is on record: fleetd's merge poll records it by itself; without fleetd a person runs 'bash ~/.claude/skills/lib/merge-poll.sh --observe ${TICKET_ID} <OWNER/REPO> ${_mg_pr:-<NUMBER>} ${_mg_ws}/runs.jsonl' from the tickets root. --override does not pass this check." >&2
      _log "META|merge-gate|fail|trigger=${TRIGGER} ${_mg_what}"
      _hb_gate "merge-gate" "fail" "pull request not merged blocks trigger" "$(_hb_detail ticket "$TICKET_ID" trigger "$TRIGGER")"
      exit 11
      ;;
    esac
  done
  [ "$_mg_found" = 1 ] || _mg_unarmed="no pipeline log for the ticket"
  if [ -n "$_mg_unarmed" ]; then
    echo "flow.sh: WARNING — merge gate UNARMED for '${TRIGGER}' on ${TICKET_ID}: ${_mg_unarmed}; the pull request was not checked" >&2
    _log "META|merge-gate|warn|UNARMED trigger=${TRIGGER} — ${_mg_unarmed}"
    _hb_gate "merge-gate" "warn" "merge gate unarmed: ${_mg_unarmed}" "$(_hb_detail ticket "$TICKET_ID" trigger "$TRIGGER")"
  fi
fi

# ── Manifest bootstrap ───────────────────────────────────────────────────────
_ensure_manifest

# ── Emit-and-clear any pending_event found on entry ─────────────────────────
# A pending_event present at this point means a prior invocation either
# crashed between writing the transition and the emission returning (or
# between the emission returning and clearing the marker — the idem key
# makes that re-emission a no-op), or ran emit_event and it failed (see
# "Write the transition" below). Its idem key is derived from the rev read
# in the same jq snapshot as the event — the revision it was written with.
#
# The marker is cleared only once the event is in the outbox. If the replay
# fails, flow.sh refuses this invocation with exit 12 and changes nothing:
# applying the new transition would overwrite pending_event with this
# trigger's event and lose the old one for good (review ARCH-2). The one
# exception is exit 3 (event not in workflow.json's vocabulary any more),
# which no retry can fix — that is logged as EMIT_DROPPED and cleared, so a
# vocabulary edit cannot wedge a ticket.
_PENDING_SNAPSHOT=$(_manifest_pending_snapshot) || _stop_if_refused $?
_PENDING_JSON=$(echo "${_PENDING_SNAPSHOT:-null}" | jq -c '.pending // empty' 2>/dev/null) || true
_PENDING_REV=$(echo "${_PENDING_SNAPSHOT:-null}" | jq -r '.rev // empty' 2>/dev/null) || true
[[ "$_PENDING_REV" =~ ^[0-9]+$ ]] || _PENDING_REV="$CURRENT_REV"
if ! $DRY_RUN && [ -n "$_PENDING_JSON" ] && [ "$_PENDING_JSON" != "null" ]; then
  _pending_event=$(echo "$_PENDING_JSON" | jq -r '.event // empty' 2>/dev/null)
  _pending_data=$(echo "$_PENDING_JSON" | jq -c '.data // {}' 2>/dev/null)
  _replay_rc=0
  if [ -n "$_pending_event" ]; then
    if declare -f emit_event >/dev/null 2>&1; then
      emit_event --idem "${TICKET_ID}:${_PENDING_REV}" "$TICKET_ID" "$_pending_event" "$_pending_data" || _replay_rc=$?
    else
      _replay_rc=127
    fi
  fi
  case "$_replay_rc" in
  0) ;;
  3)
    _log "META|flow-warn|warn|EMIT_DROPPED event=${_pending_event} rev=${_PENDING_REV} rc=3 (not in vocabulary)"
    _hb_gate "flow-warn" "warn" "EMIT_DROPPED" "$(_hb_detail ticket "$TICKET_ID" event "$_pending_event" rc 3)"
    ;;
  *)
    echo "flow.sh: pending event '${_pending_event}' (rev ${_PENDING_REV}) for ${TICKET_ID} could not be emitted (rc ${_replay_rc}); refusing '${TRIGGER}' so it is not overwritten — retry" >&2
    _log "META|flow-warn|warn|EMIT_FAILED replay event=${_pending_event} rev=${_PENDING_REV} rc=${_replay_rc}; ${TRIGGER} refused"
    _hb_gate "flow-warn" "warn" "EMIT_FAILED" \
      "$(_hb_detail ticket "$TICKET_ID" event "$_pending_event" rc "$_replay_rc" refused "$TRIGGER")"
    exit 12
    ;;
  esac
  _manifest_clear_pending "$_PENDING_REV" 2>/dev/null || true
fi

# ── Compute the new (stage, flags) from the manifest and the trigger ───────
# flags is confined to the four human-signal labels the board driver is
# permitted to project (ticket-local-manifest spec) — a trigger's adds/
# removes naming anything else (e.g. human-reject/re-claim removing
# pre-approved, still a planner/tracker-only label out of this change's
# scope) is filtered out here, never landing in the manifest's flags field.
_PROJECTED_FLAG_LABELS='["needs-info","needs-adr","rejected","reviewed"]'
NEW_STAGE="${NEW_STATE_NAME:-$CURRENT_STAGE}"
NEW_FLAGS_JSON=$(jq -cn \
  --argjson cur "$CURRENT_FLAGS_JSON" \
  --argjson adds "$(echo "$def" | jq -c '.adds // []')" \
  --argjson removes "$(echo "$def" | jq -c '.removes // []')" \
  --argjson allowed "$_PROJECTED_FLAG_LABELS" \
  '(($cur - $removes) + $adds | unique) as $u
   | [$u[] | select(. as $x | $allowed | index($x) != null)] | sort')

# ── Build this transition's event name/payload from the trigger's emits ────
_EVENT_NAME=$(echo "$def" | jq -r '.emits.event // empty')
_EVENT_DATA="{}"
if [ -n "$_EVENT_NAME" ]; then
  _EVENT_DATA_RAW=$(echo "$def" | jq -c '.emits.data // {}')
  _EVENT_DATA=$(printf '%s' "$_EVENT_DATA_RAW" | jq -c \
    --arg complexity "${DATA[complexity]:-simple}" \
    --arg outcome "${DATA[outcome]:-Smooth}" \
    --arg reason "${DATA[reason]:-}" \
    --arg provenance "$PROVENANCE" \
    'with_entries(.value |= (
       if . == "{reason}" then $reason
       elif . == "{provenance}" then $provenance
       elif type == "string"
       then gsub("\\{complexity\\}"; $complexity) | gsub("\\{outcome\\}"; $outcome)
       else . end))')
fi

# A prediction, for --dry-run only. The real rev and idem key are the ones
# the manifest write below reports (MANIFEST_TRANSITION_REV, review ARCH-4).
NEXT_REV=$((CURRENT_REV + 1))
IDEM_KEY="${TICKET_ID}:${NEXT_REV}"

# ── Dry-run output ──────────────────────────────────────────────────────────
if $DRY_RUN; then
  jq -n \
    --arg trigger "$TRIGGER" \
    --arg current_stage "${CURRENT_STAGE:-}" \
    --argjson current_flags "$CURRENT_FLAGS_JSON" \
    --arg new_stage "$NEW_STAGE" \
    --argjson new_flags "$NEW_FLAGS_JSON" \
    --arg event "$_EVENT_NAME" \
    --argjson event_data "$_EVENT_DATA" \
    --arg idem "$IDEM_KEY" \
    --argjson is_epic "$IS_EPIC" \
    '{
      trigger: $trigger,
      dry_run: true,
      is_epic: $is_epic,
      current: {stage: $current_stage, flags: $current_flags},
      computed: {stage: $new_stage, flags: $new_flags},
      event: {name: $event, data: $event_data, idem: $idem}
    }'
  exit 0
fi

# ── Write the transition and emit its event ─────────────────────────────────
# The manifest write always runs, bumping rev unconditionally — a trigger
# whose computed (stage, flags) happen to match the current manifest still
# gets its own distinct rev/idem, because "no manifest state change" (the
# ticket-local-manifest spec's language) describes the observable stage/
# flags VALUES being unchanged, not that no write occurs. Writing every time
# is what guarantees a structurally-nil trigger (implement-outcome,
# re-claim: always to=null, always no label delta) still gets a fresh,
# distinct idempotency key on every invocation — the exact defect D3
# documents the old idempotent-skip path caused.
_PENDING_EVENT_JSON=""
if [ -n "$_EVENT_NAME" ]; then
  _PENDING_EVENT_JSON=$(jq -nc --arg e "$_EVENT_NAME" --argjson d "$_EVENT_DATA" '{event: $e, data: $d}')
fi

_APPROVAL_WAS_CLEARED=false
_clear_approval_first

# A failed write used to abort here under set -e with no message (GitHub
# #608). Same exit code (1), but now it says why.
_set_rc=0
_manifest_set_transition "$NEW_STAGE" "$NEW_FLAGS_JSON" "$_PENDING_EVENT_JSON" || _set_rc=$?
if [ "$_set_rc" -ne 0 ]; then
  echo "flow.sh: manifest write failed for ${TICKET_ID} (rc ${_set_rc}); '${TRIGGER}' not applied" >&2
  _log "META|flow-refused|fail|MANIFEST_WRITE_FAILED trigger=${TRIGGER} rc=${_set_rc}"
  if $_APPROVAL_WAS_CLEARED; then
    # The clear came first and stands: the ticket is where it was, without
    # its approval. Never the other way round.
    echo "flow.sh: the approval of ${TICKET_ID} was cleared before that write and is not restored; it must be given again" >&2
    _log "META|flow-warn|warn|APPROVAL_CLEARED_NOT_APPLIED trigger=${TRIGGER} — the approval was cleared, the transition was not written; the approval must be given again"
  fi
  exit 1
fi
# The rev set_*_transition computed and wrote under the manifest lock. Every
# later use (idem key, EMIT_FAILED line, the JSON result) names this rev, so
# the outbox event and the manifest always agree on it.
if [[ "${MANIFEST_TRANSITION_REV:-}" =~ ^[0-9]+$ ]]; then
  NEXT_REV="$MANIFEST_TRANSITION_REV"
  IDEM_KEY="${TICKET_ID}:${NEXT_REV}"
else
  # An older manifest-write.sh (a stale synced copy) does not report the rev.
  # Fall back to the pre-read prediction, but say so: under concurrency it
  # may not be the rev that was written.
  _log "META|flow-warn|warn|REV_UNREPORTED trigger=${TRIGGER} using predicted rev=${NEXT_REV}"
fi

if [ "$TRIGGER" = "implement-outcome" ] && [ -n "${DATA[outcome]:-}" ]; then
  _log "IMPLEMENT|implement-outcome|info|${DATA[outcome]}"
fi

_ensure_manifest
_write_approval_manifest

# pending_event is cleared only when emit_event succeeded (review ARCH-2).
# On failure the transition itself stands — the manifest write above is
# done, and exiting non-zero would make callers that retry on failure apply
# the trigger a second time — so flow.sh still exits 0, but it reports
# event_emitted:false, logs EMIT_FAILED, and leaves pending_event in place.
# The next flow.sh invocation for this ticket replays it under the same
# idem key ({tid}:{rev}) before doing anything else (see above).
_EMIT_RC=0
if [ -n "$_EVENT_NAME" ]; then
  if declare -f emit_event >/dev/null 2>&1; then
    emit_event --idem "$IDEM_KEY" "$TICKET_ID" "$_EVENT_NAME" "$_EVENT_DATA" || _EMIT_RC=$?
  else
    _EMIT_RC=127
  fi
fi
if [ "$_EMIT_RC" -eq 0 ]; then
  _manifest_clear_pending "$NEXT_REV" 2>/dev/null || true
else
  echo "flow.sh: event '${_EVENT_NAME}' for ${TICKET_ID} rev ${NEXT_REV} was not emitted (rc ${_EMIT_RC}); kept as pending_event for replay" >&2
  _log "META|flow-warn|warn|EMIT_FAILED event=${_EVENT_NAME} rev=${NEXT_REV} rc=${_EMIT_RC}; kept as pending_event"
  _hb_gate "flow-warn" "warn" "EMIT_FAILED" \
    "$(_hb_detail ticket "$TICKET_ID" event "$_EVENT_NAME" rev "$NEXT_REV" rc "$_EMIT_RC")"
fi

# ── Drain this ticket's outbox before exiting ───────────────────────────────
# But for `--no-drain`: unconditional and best-effort (flow-local-transitions spec: "A drain
# failure SHALL NOT fail the transition" / "not gated on any inferred
# daemon-liveness signal"). Correctness rests on the cursor lock shared
# with fleetd's own pusher pass, not on avoiding concurrency.
# The manifest write and the emit are done, so release the per-ticket flow
# lock first: the drain does board network I/O, and holding FD 9 through it
# (or letting the drain inherit it) makes every concurrent flow.sh for this
# ticket exit 42 until the board answers (review ARCH-8).
flock -u 9 2>/dev/null || true
exec 9>&-
$NO_DRAIN || bash "$SCRIPT_DIR/outbox-drain.sh" "$TICKET_ID" >/dev/null 2>&1 || true

jq -n \
  --arg trigger "$TRIGGER" \
  --arg stage "$NEW_STAGE" \
  --argjson flags "$NEW_FLAGS_JSON" \
  --argjson rev "$NEXT_REV" \
  --argjson emitted "$([ "$_EMIT_RC" -eq 0 ] && echo true || echo false)" \
  '{trigger: $trigger, stage: $stage, flags: $flags, rev: $rev, success: true, event_emitted: $emitted}'
