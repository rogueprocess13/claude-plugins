#!/usr/bin/env bash
# Shared agent transcript persistence helpers. Source this file from skill scripts.
# All functions return 0 silently if ticket_id is empty.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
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
    wz_rm() { _wz_absent "$1" && rm -f "$@"; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# Persist raw agent output to disk for deep-dive debugging.
#
# Args:
#   ticket_id  — ticket identifier (e.g. CRE-47). No-op if empty.
#   phase      — phase name in kebab-case (e.g. appraise, exec, implement, verify,
#                maintenance, pr-review)
#   result     — raw agent output string to persist
#   attempt    — (optional) attempt number for retry phases (e.g. verify). When
#                provided, appends with an "--- Attempt N ---" separator instead of
#                overwriting. Omit for single-attempt phases.
#
# Output path: ./logs/{ticket_id}-{phase}-agent.log
# Single-attempt phases: overwrite mode
# Multi-attempt phases:  append mode with separator
capture_agent_result() {
  local ticket_id="${1:-}"
  local phase="${2:-}"
  local result="${3:-}"
  local attempt="${4:-}"

  [ -z "$ticket_id" ] && return 0
  [ -z "$phase" ] && return 0
  if ! [[ "$phase" =~ ^[a-z][a-z0-9-]*$ ]]; then
    echo "capture_agent_result: invalid phase '$phase' (must be kebab-case)" >&2
    return 1
  fi

  wz_mkdir "./logs"

  local log_path="./logs/${ticket_id}-${phase}-agent.log"

  if [ -n "$attempt" ]; then
    wz_append "$log_path" "--- Attempt ${attempt} ---
${result}"
  elif wz_on; then
    wz_rm "$log_path" && wz_append "$log_path" "$result"
  else
    printf "%s\n" "$result" >"$log_path"
  fi
}
