#!/usr/bin/env bash
# plog.sh — CLI over `_plog` (heartbeat.sh) for writing one pipeline-log line.
#
# Usage:
#   bash ~/.claude/skills/lib/plog.sh [--log-file PATH] PHASE STEP STATUS [MSG]
#   (--log-file may also come after the other arguments)
#
# Appends `ISO|PHASE|STEP|STATUS|MSG` to "$LOG_FILE" (or PATH). This is a
# wrapper, never a second writer: the line is whatever `_plog` writes, so the
# grammar stays defined in one place (pipeline-log-format.md). `_plog`
# replaces `|`, CR and LF in MSG with spaces, so one call is always exactly
# one 5-field line, and creates the log's parent directory.
#
# Why a script and not a sourced function: skills run each fence in a fresh
# Bash call, so a function would need a `source` line pasted into every fence.
# The inline `echo "$(date -u ...)|..." >> "$LOG_FILE"` it replaces had no
# sanitisation, and its usual `[ -n "$LOG_FILE" ] && echo ...` guard aborts a
# `set -e` caller when LOG_FILE is empty.
#
# Exit codes:
#   0  line written, or no log file configured (LOG_FILE/TAP_LOG empty and no
#      spawn-meta LOG_FILE for $TICKET_ID: the line is dropped with a stderr
#      warning, #605), or the spawn-meta file or the path it names is not
#      trusted (#619, also dropped with a warning) — safe as the last
#      statement under `set -e`
#   1  heartbeat.sh not found next to this script, or the log is not writable
#      (also: the log path is a symbolic link or not a regular file, which
#      wz_guard in log-dir.sh refuses; or wz_guard itself is not found)
#   2  usage: fewer than PHASE STEP STATUS, or --log-file without a value
#   2  also: PHASE, STEP or STATUS outside [A-Za-z0-9_-]+ (a `|`, CR or LF
#      there would forge extra fields or a whole extra line; GitHub #610)
#   3  refused: META|adversarial-override or META|verify-attempts-reset is an
#      operator marker, written only by its own operator script
#      (adversarial-override.sh, verify-attempts-reset.sh), never through
#      this agent-facing writer (GitHub #610)

_PLOG_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_plog_usage() {
  echo "usage: plog.sh [--log-file PATH] PHASE STEP STATUS [MSG]" >&2
  exit 2
}

# --log-file PATH is accepted in any position. Agents often append it after
# MSG (SUN-54); a trailing flag used to be ignored and the line dropped.
_plog_args=()
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--log-file" ]; then
    [ "$#" -ge 2 ] || _plog_usage
    LOG_FILE="$2"
    shift 2
    continue
  fi
  _plog_args+=("$1")
  shift
done
set -- "${_plog_args[@]+"${_plog_args[@]}"}"
if [ "$#" -gt 4 ]; then
  echo "plog.sh: more than PHASE STEP STATUS MSG given (quote MSG); extra arguments ignored" >&2
fi

[ "$#" -ge 3 ] || _plog_usage

# GitHub #610: PHASE/STEP/STATUS are bare tokens. A `|`, CR or LF in one
# would let a caller forge extra fields or a whole extra line (e.g.
# `plog.sh "META|adversarial-override" info ...`), so reject anything else
# before the operator-marker check below. MSG is sanitised by _plog.
for _plog_f in "$1" "$2" "$3"; do
  if ! [[ "$_plog_f" =~ ^[A-Za-z0-9_-]+$ ]]; then
    printf 'plog.sh: invalid PHASE/STEP/STATUS %q - must match [A-Za-z0-9_-]+\n' "$_plog_f" >&2
    exit 2
  fi
done

# GitHub #610: operator markers clear gates (the adversarial override counts
# as a WARN in flow.sh's verdict gate). They have their own operator-only
# scripts, so the agent-facing writer refuses them. This closes the one-call
# path, not every path: a direct `>>` append is still possible (accepted
# residual risk, see lib/verifier-result.sh).
if [ "$1" = "META" ]; then
  case "$2" in
  adversarial-override | verify-attempts-reset)
    echo "plog.sh: refusing META|$2 - operator marker; run lib/$2.sh from a terminal" >&2
    exit 3
    ;;
  esac
fi

# A test harness may pre-load a mock _plog; otherwise use the real one.
if ! declare -f _plog >/dev/null 2>&1; then
  if [ ! -f "$_PLOG_LIB_DIR/heartbeat.sh" ]; then
    echo "plog.sh: heartbeat.sh not found in $_PLOG_LIB_DIR" >&2
    exit 1
  fi
  # shellcheck source=heartbeat.sh
  source "$_PLOG_LIB_DIR/heartbeat.sh"
fi

# TAP_LOG is the name phase agents export (GitHub #575). An
# unsubstituted "{LOG_FILE}" placeholder falls back the same way flow-run.sh's
# --log-file does, instead of creating a file literally named that.
case "${LOG_FILE:-}" in "{"*"}") LOG_FILE="" ;; esac
LOG_FILE="${LOG_FILE:-${TAP_LOG:-}}"
# GitHub #605: an agent's Bash calls do not keep env vars between calls, so a
# call that did not re-source the env file has no log path. Recover it from
# the router's spawn-meta file when TICKET_ID is known; otherwise say on
# stderr that the line was dropped instead of losing it silently. Still
# exit 0: a missing log must not abort a `set -e` caller.
# GitHub #619: the meta file is trusted only when it sits in the private
# scratch dir (ticket-tmp.sh refuses a planted or loose one), is a regular
# file, not a symlink, ours, and not group/other writable; and the path it
# names must be a pipeline log. Anything else is warned about and the line
# dropped - never written somewhere a file we do not control told us to.
_plog_line="$1|$2|$3"
_plog_untrusted() {
  echo "plog.sh: WARNING $1 - line dropped: $_plog_line" >&2
  exit 0
}
if [ -z "${LOG_FILE:-}" ] && [ -n "${TICKET_ID:-}" ]; then
  # shellcheck source=ticket-tmp.sh
  source "$_PLOG_LIB_DIR/ticket-tmp.sh" 2>/dev/null ||
    _plog_untrusted "ticket-tmp.sh not found in $_PLOG_LIB_DIR"
  ticket_tmp_valid_id "$TICKET_ID" || _plog_untrusted "invalid TICKET_ID '$TICKET_ID'"
  # Same path spawn_agent_pre writes (lib/spawn-helper.sh).
  _plog_meta=$(ticket_tmp_path "$TICKET_ID" spawn-meta.txt) ||
    _plog_untrusted "no usable scratch dir"
  if [ -e "$_plog_meta" ] || [ -L "$_plog_meta" ]; then
    ticket_tmp_trusted "$_plog_meta" ||
      _plog_untrusted "untrusted spawn-meta $_plog_meta (symlink, not a regular file, not owned by this user, or group/other writable)"
    LOG_FILE=$(sed -n 's/^LOG_FILE=//p' "$_plog_meta" 2>/dev/null | head -1)
    case "$LOG_FILE" in "{"*"}") LOG_FILE="" ;; esac
    case "$LOG_FILE" in
    '' | *-pipeline.log) ;;
    *) _plog_untrusted "spawn-meta LOG_FILE '$LOG_FILE' is not a *-pipeline.log" ;;
    esac
  fi
fi
if [ -z "${LOG_FILE:-}" ]; then
  echo "plog.sh: WARNING no pipeline log (TAP_LOG/LOG_FILE unset; source ~/.claude/skills/lib/ticket-env.sh <ID> or pass --log-file) - line dropped: $1|$2|$3" >&2
  exit 0
fi

# GitHub #904: a line for one ticket never lands in another ticket's log
# (lib/log-route.sh). Only judged when TICKET_ID is known.
if [ -n "${TICKET_ID:-}" ] && source "$_PLOG_LIB_DIR/log-route.sh" 2>/dev/null; then
  LOG_FILE=$(log_route_for_ticket "$TICKET_ID" "$LOG_FILE")
fi

# A log path that is a symbolic link or not a regular file is not written
# to (wz_guard, log-dir.sh): the line would land in another file, or the
# write would block on a FIFO. It is the "not writable" exit.
if ! declare -f wz_guard >/dev/null 2>&1; then
  # shellcheck source=log-dir.sh
  source "$_PLOG_LIB_DIR/log-dir.sh" 2>/dev/null || true
fi
if ! declare -f wz_guard >/dev/null 2>&1; then
  echo "plog.sh: wz_guard not found (log-dir.sh in $_PLOG_LIB_DIR is missing or older than this file) - line not written: $1|$2|$3" >&2
  exit 1
fi
if ! wz_guard "$LOG_FILE"; then
  echo "plog.sh: could not append to $LOG_FILE" >&2
  exit 1
fi

if ! _plog "$LOG_FILE" "$1" "$2" "$3" "${4:-}" 2>/dev/null; then
  echo "plog.sh: could not append to $LOG_FILE" >&2
  exit 1
fi
exit 0
