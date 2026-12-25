#!/usr/bin/env bash
# flow-run.sh — the one shell entry point skills and agents use to fire a
# ticket-flow trigger (review finding DET-IP-1 / DET-RV-20).
#
# Why this exists
# ───────────────
# Skills used to carry ~12 hand-copied blocks of the form
#
#   /ticket-flow {TICKET-ID} <trigger>
#   _rc=$?
#   if [ "$_rc" -ne 0 ]; then hb-wrap.sh retry ...; echo "...|META|flow-error|..." >> LOG; fi
#
# `/ticket-flow` is a slash command, not a shell command: run in Bash it is
# "command not found" (rc 127), and invoked as a Skill there is no `$?` to
# read. Phase agents (appraise, implement, verify, pr-review) have no Skill
# tool at all. So the rc branching — including the exit-11 verdict-gate
# branch, which only 2 of the copies had — was whatever the model made of it.
# The other copies pasted the flow.sh path resolver inline even though
# lib/plugin-cache.sh's tap_cache_find already implements it (#468).
#
# This script resolves flow.sh, runs it, records any failure in the pipeline
# log and heartbeat the same way at every call site, and exits with flow.sh's
# own exit code so the caller can branch on it with a real `$?`.
#
# Usage
# ─────
#   bash ~/.claude/skills/lib/flow-run.sh [--log-file FILE] <TICKET-ID> <TRIGGER> [flow.sh args...]
#
#   --log-file FILE   Pipeline log to record failures in. May appear anywhere in
#                     the argument list; it is consumed here and never passed to
#                     flow.sh. An empty value, or an unsubstituted
#                     placeholder like "{LOG_FILE}", falls back to $LOG_FILE, then
#                     $TAP_LOG (the name phase agents export, #575). The
#                     resolved path is exported to flow.sh as LOG_FILE, so the
#                     verdict gate and flow.sh's own log lines see the same log.
#   Every other argument (--data k=v, --provenance X, --override "reason",
#   --generation N, --state-dir D, --dry-run) is passed to flow.sh verbatim,
#   one argv element each — spaces and quotes inside a value are preserved.
#
# flow.sh resolution
# ──────────────────
#   1. $FLOW_RUN_FLOW_SH (explicit override; tests, dev checkouts)
#   2. ~/.claude/skills/ticket-flow/flow.sh (dev-mode synced copy)
#   3. tap_cache_find ticket-auto-pipeline skills/ticket-flow/flow.sh
#      (installed version, then newest cached version by version order)
#
# Exit-code contract (flow.sh's own codes are passed through unchanged)
# ────────────────────────────────────────────────────────────────────
#   0    transition applied (or a warn-only no-op such as ILLEGAL_TRANSITION)
#   1    usage / invalid ticket id / unreadable workflow.json / manifest write
#        failed / other flow.sh error
#   3    unknown trigger
#   8    precondition rejected
#   9    fence guard — missing generation token for a fenced ticket
#   10   fence guard — caller's generation is superseded
#   11   VERDICT GATE BLOCKED — a verdict-gated trigger (uat-pass,
#        pr-review-pass-done, pr-review-pass-uat,
#        pr-review-pass-merge-pending) was refused because a trailing
#        FAIL/BLOCK verifier-result is still on record. Not a transient error:
#        do not retry, do not report the step as passed. A human resolves it or
#        re-runs with --override "<reason>".
#        Also uat-pass (`merge_gate`) while the ticket's recorded pull request
#        is not known to be merged: a person merges it and the UAT step runs
#        again; --override does not pass that check.
#   12   an earlier pending event could not be replayed; nothing applied, retry
#   13   REPOS_ROOT unset — the ticket manifest cannot be resolved; nothing
#        applied. Source the ticket env file (or export REPOS_ROOT) and retry
#   14   the ticket is cancelled — no trigger applies any more (GitHub #770).
#        Not transient: do not retry. Nothing is written to the pipeline
#        log, which already ends with the ticket's outcome line.
#   15   a person-only trigger (human-reject, or human-approve / pr-iterate
#        with provenance human) without a person at an interactive terminal.
#        Also `cancel` from a fleetd worker (FLEET_WORKER_PID set).
#        Not transient: an agent never retries it; a person runs
#        ticket-approve/approve.sh or ticket-reject/reject.sh.
#        Also --override from a fleetd worker (FLEET_WORKER_PID or a
#        generation set): the override is a person's, never retried.
#   42   another flow.sh run for this ticket holds the lock
#   127  flow.sh could not be resolved (nothing was run)
#   any other non-zero code is flow.sh's and is passed through as-is
#
# Side effects on failure (none on exit 0)
#   11:      LOG  <ts>|META|gate-stop|fail|VERDICT_GATE_BLOCKED — <trigger> refused, see flow.sh stderr
#            HB   gate verdict-gate fail
#            (a merge_gate refusal: "… refused: its pull request is not
#            merged, see flow.sh stderr", HB gate merge-gate fail)
#   14:      no log line (the cancelled ticket's log stays closed)
#            HB   gate ticket-cancelled fail
#   127:     LOG  <ts>|META|flow-error|fail|flow.sh not found: <trigger>
#            HB   retry flow-sh fail (error_type=not_found)
#   other:   LOG  <ts>|META|flow-error|fail|exit <rc>: <trigger>[ — <flow.sh stderr snippet>]
#            HB   retry flow-sh fail (error_type=<usage|unknown_trigger|precondition|fence|emit_replay|env|lock|flow_error>,
#                 error_snippet=<the stderr lines before "Usage:", else the last ones; sanitised, max 240 bytes>)
#            Exit 1 is error_type=usage only when flow.sh's stderr is one of
#            its usage messages; otherwise flow_error.
# Log lines are skipped when no log file is known; heartbeats are a no-op when
# HB_LOG_FILE is unset (hb-wrap.sh contract).
#
# Stdout: flow.sh's own output, then three machine-readable lines:
#   FLOW_TRIGGER=<trigger>
#   FLOW_RC=<rc>
#   FLOW_GATE_BLOCKED=true|false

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
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

FLOW_RUN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_fr_usage() {
  echo "Usage: flow-run.sh [--log-file FILE] <TICKET-ID> <TRIGGER> [flow.sh args...]" >&2
}

_fr_log_file="${LOG_FILE:-${TAP_LOG:-}}"
_fr_pos=()
_fr_pass=()
# A --log-file value is used only when it is non-empty and not an
# unsubstituted skill placeholder such as "{LOG_FILE}" — writing to a file
# literally named that would hide the failure record.
_fr_set_log() {
  case "$1" in
  "" | "{"*"}") ;;
  *) _fr_log_file="$1" ;;
  esac
}
while [ $# -gt 0 ]; do
  case "$1" in
  --log-file)
    _fr_set_log "${2:-}"
    shift 2 || shift $#
    continue
    ;;
  --log-file=*)
    _fr_set_log "${1#--log-file=}"
    ;;
  *)
    if [ "${#_fr_pos[@]}" -lt 2 ]; then
      _fr_pos+=("$1")
    else
      _fr_pass+=("$1")
    fi
    ;;
  esac
  shift
done

if [ "${#_fr_pos[@]}" -lt 2 ]; then
  _fr_usage
  exit 1
fi
_fr_tid="${_fr_pos[0]}"
_fr_trigger="${_fr_pos[1]}"
# The trigger lands in a pipe-delimited log line and a JSON detail field.
_fr_trigger_safe="${_fr_trigger//|/ }"
_fr_trigger_safe="${_fr_trigger_safe//\"/}"
_fr_trigger_safe="${_fr_trigger_safe//\\/}"

_fr_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# GitHub #904: a log named for another ticket is swapped for this ticket's own
# log (lib/log-route.sh), as flow.sh does for its own lines. Done once: before
# flow.sh runs, so both write to one log with one misroute line, or, in a dry
# run (flow.sh writes nothing then), only when a failure line is written.
_fr_routed=false
_fr_route() {
  ! $_fr_routed || return 0
  _fr_routed=true
  [ -n "$_fr_log_file" ] || return 0
  if ! declare -f log_route_for_ticket >/dev/null 2>&1 && [ -f "${FLOW_RUN_DIR}/log-route.sh" ]; then
    # shellcheck source=log-route.sh
    source "${FLOW_RUN_DIR}/log-route.sh" 2>/dev/null || true
  fi
  ! declare -f log_route_for_ticket >/dev/null 2>&1 ||
    _fr_log_file=$(log_route_for_ticket "$_fr_tid" "$_fr_log_file")
}

_fr_log() {
  _fr_route
  [ -n "$_fr_log_file" ] || return 0
  wz_append "$_fr_log_file" "$(_fr_ts)|$1" 2>/dev/null || true
}

_fr_hb() {
  [ -f "${FLOW_RUN_DIR}/hb-wrap.sh" ] || return 0
  bash "${FLOW_RUN_DIR}/hb-wrap.sh" "$@" >/dev/null 2>&1 || true
}

_fr_report() {
  echo "FLOW_TRIGGER=${_fr_trigger}"
  echo "FLOW_RC=$1"
  echo "FLOW_GATE_BLOCKED=$2"
}

case " ${_fr_pass[*]} " in
*" --dry-run "*) ;;
*) _fr_route ;;
esac

# ── Resolve flow.sh ──────────────────────────────────────────────────────────
# "In the script root": this file's own folder is <FLEET_SCRIPT_ROOT>/lib, by
# physical path. A copy run from any other folder ignores the setting.
_fr_sr=""
[ -z "${FLEET_SCRIPT_ROOT:-}" ] || _fr_sr=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/lib" 2>/dev/null && pwd -P) || _fr_sr=""
[ -z "$_fr_sr" ] || [ "$_fr_sr" = "$(CDPATH="" cd -P -- "$FLOW_RUN_DIR" 2>/dev/null && pwd -P)" ] || _fr_sr=""
_fr_flow_sh="${FLOW_RUN_FLOW_SH:-}"
_fr_looked="~/.claude/skills/ticket-flow and the plugin cache"
if [ -n "$_fr_flow_sh" ] && [ -f "$_fr_flow_sh" ]; then
  :
elif [ -n "$_fr_sr" ]; then
  # In the script root: the root's own copy, or exit 127. Never the home
  # copy or the installed plugin. FLOW_RUN_FLOW_SH above still wins.
  _fr_flow_sh="${_fr_sr%/lib}/ticket-flow/flow.sh"
  _fr_looked="${_fr_flow_sh} only: this script runs from the script root (FLEET_SCRIPT_ROOT), so the home folder and the installed plugin are not read"
else
  _fr_flow_sh="${HOME}/.claude/skills/ticket-flow/flow.sh"
  if [ ! -f "$_fr_flow_sh" ]; then
    _fr_flow_sh=""
    if [ -f "${FLOW_RUN_DIR}/plugin-cache.sh" ]; then
      # shellcheck source=plugin-cache.sh
      source "${FLOW_RUN_DIR}/plugin-cache.sh"
      _fr_flow_sh=$(tap_cache_find ticket-auto-pipeline skills/ticket-flow/flow.sh)
    fi
  fi
fi

if [ -z "$_fr_flow_sh" ] || [ ! -f "$_fr_flow_sh" ]; then
  echo "flow-run.sh: flow.sh not found (looked in ${_fr_looked})" >&2
  _fr_log "META|flow-error|fail|flow.sh not found: ${_fr_trigger_safe}"
  _fr_hb retry "flow-sh" "fail" "flow.sh not found for ${_fr_trigger_safe}" \
    "{\"trigger\":\"${_fr_trigger_safe}\",\"exit_code\":\"127\",\"ticket\":\"${_fr_tid}\",\"error_type\":\"not_found\"}"
  _fr_report 127 false
  exit 127
fi

# ── Run it ───────────────────────────────────────────────────────────────────
# flow.sh's stderr still streams to our own stderr, and a copy is kept so the
# failure record can carry its message: without it every exit 1 looked the
# same in the log and the heartbeat (GitHub #606). No temp file means no
# copy, but stderr is never swallowed.
_fr_rc=0
_fr_err=$(mktemp "${TMPDIR:-/tmp}/flow-run-err.XXXXXX" 2>/dev/null) || _fr_err=""
[ -z "$_fr_err" ] || trap 'rm -f "$_fr_err"' EXIT
_fr_run() {
  if [ -n "$_fr_log_file" ]; then
    LOG_FILE="$_fr_log_file" bash "$_fr_flow_sh" "$_fr_tid" "$_fr_trigger" "${_fr_pass[@]}"
  else
    bash "$_fr_flow_sh" "$_fr_tid" "$_fr_trigger" "${_fr_pass[@]}"
  fi
}
if [ -n "$_fr_err" ]; then
  _fr_run 2> >(tee "$_fr_err" >&2) || _fr_rc=$?
  wait $! 2>/dev/null || true # let tee finish writing the copy
else
  _fr_run || _fr_rc=$?
fi

# _fr_snippet FILE: one log-safe line from flow.sh's stderr. flow.sh's usage()
# prints "Usage: ..." and then the whole trigger list, so the useful lines are
# the ones BEFORE "Usage:" (e.g. "flow.sh: unknown argument"); without a Usage
# line, the last non-blank lines. No | " \ or control characters (it lands in
# a pipe-delimited log line and a JSON string), at most 240 bytes, and
# invalid UTF-8 dropped so a cut multibyte character never reaches the log.
_fr_snippet() {
  local body
  [ -s "$1" ] || return 0
  if grep -q '^Usage: .*flow\.sh' "$1"; then
    body=$(sed -n '/^Usage: .*flow\.sh/q;p' "$1" | grep -v '^[[:space:]]*$' | tail -3)
  else
    body=$(grep -v '^[[:space:]]*$' "$1" | tail -3)
  fi
  body=$(printf '%s' "$body" | tr '\n\r\t|"\\' '      ' | tr -d '\000-\010\013\014\016-\037\177' | tr -s ' ')
  if command -v iconv >/dev/null 2>&1; then
    body=$(printf '%s' "$body" | iconv -f UTF-8 -t UTF-8 -c 2>/dev/null | cut -c1-240 |
      iconv -f UTF-8 -t UTF-8 -c 2>/dev/null)
  else
    body=$(printf '%s' "$body" | LC_ALL=C tr -cd '\040-\176' | cut -c1-240)
  fi
  body="${body# }"
  printf '%s' "${body% }"
}
_fr_snip=""
_fr_usage_err=false
_fr_merge_gate=false
if [ -n "$_fr_err" ]; then
  _fr_snip=$(_fr_snippet "$_fr_err") || true
  if grep -q "^flow\.sh: refusing '.*' for .* — pull request" "$_fr_err" 2>/dev/null; then _fr_merge_gate=true; fi
  grep -q '^Usage: .*flow\.sh' "$_fr_err" 2>/dev/null && _fr_usage_err=true
  rm -f "$_fr_err"
fi

# ── Record the outcome ───────────────────────────────────────────────────────
case "$_fr_rc" in
0)
  _fr_report 0 false
  ;;
11)
  if [ "$_fr_merge_gate" = true ]; then
    _fr_log "META|gate-stop|fail|VERDICT_GATE_BLOCKED — ${_fr_trigger_safe} refused: its pull request is not merged, see flow.sh stderr"
    _fr_hb gate "merge-gate" "fail" "${_fr_trigger_safe} blocked: pull request not merged" \
      "{\"trigger\":\"${_fr_trigger_safe}\",\"ticket\":\"${_fr_tid}\"}"
  else
    _fr_log "META|gate-stop|fail|VERDICT_GATE_BLOCKED — ${_fr_trigger_safe} refused, see flow.sh stderr"
    _fr_hb gate "verdict-gate" "fail" "${_fr_trigger_safe} blocked by trailing FAIL/BLOCK verifier-result" \
      "{\"trigger\":\"${_fr_trigger_safe}\",\"ticket\":\"${_fr_tid}\"}"
  fi
  _fr_report 11 true
  ;;
14)
  # Cancelled ticket (GitHub #770). No log line: the log already ends with
  # the cancel outcome, and a line after it would make fleet's terminal
  # classifiers read the ticket as an interrupted run and resume it.
  _fr_hb gate "ticket-cancelled" "fail" "${_fr_trigger_safe} refused: ticket is cancelled" \
    "{\"trigger\":\"${_fr_trigger_safe}\",\"ticket\":\"${_fr_tid}\"}"
  _fr_report 14 false
  ;;
*)
  case "$_fr_rc" in
  1)
    # flow.sh exits 1 for usage errors and for runtime failures alike
    # (unreadable workflow.json, manifest write failed). Only its own usage
    # messages (usage() prints a "Usage:" line) or its bad-input refusals make
    # it a usage error (GitHub #606).
    if $_fr_usage_err; then
      _fr_type=usage
    else
      case "$_fr_snip" in
      *"Invalid TICKET_ID"* | *"invalid generation token"*) _fr_type=usage ;;
      *) _fr_type=flow_error ;;
      esac
    fi
    ;;
  3) _fr_type=unknown_trigger ;;
  8) _fr_type=precondition ;;
  9 | 10) _fr_type=fence ;;
  12) _fr_type=emit_replay ;;
  13) _fr_type=env ;;
  42) _fr_type=lock ;;
  *) _fr_type=flow_error ;;
  esac
  _fr_log "META|flow-error|fail|exit ${_fr_rc}: ${_fr_trigger_safe}${_fr_snip:+ — ${_fr_snip}}"
  _fr_hb retry "flow-sh" "fail" "flow.sh ${_fr_trigger_safe} failed (exit ${_fr_rc})" \
    "{\"trigger\":\"${_fr_trigger_safe}\",\"exit_code\":\"${_fr_rc}\",\"ticket\":\"${_fr_tid}\",\"error_type\":\"${_fr_type}\",\"error_snippet\":\"${_fr_snip}\"}"
  _fr_report "$_fr_rc" false
  ;;
esac

exit "$_fr_rc"
