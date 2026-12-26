#!/usr/bin/env bash
# human-terminal.sh — "is a person driving this?" for the actuators that
# record a person's decision: ticket-approve/approve.sh,
# ticket-reject/reject.sh, and flow.sh for the triggers those two fire
# (human-approve / pr-iterate with provenance human, human-reject).
# lib/regression-ack.sh applies the same two checks inline.
#
# Sourced:
#   human_terminal_agent_context     0 when CLAUDE_CODE_SESSION_ID,
#                                    FLEET_WORKER_PID or FLEET_GENERATION is
#                                    set (an agent session or a fleetd worker)
#   human_terminal_worker_context    0 when FLEET_WORKER_PID or
#                                    FLEET_GENERATION is set (a fleetd worker;
#                                    a person's own Claude Code session is
#                                    not one). flow.sh refuses --override
#                                    there
#   human_terminal_present           0 when /dev/tty opens for reading and
#                                    writing and is a terminal
#   human_terminal_require <who> <what>
#                                    both checks; on a miss prints why on
#                                    stderr and returns 4
#   human_terminal_confirm <expected> <prompt...>
#                                    writes the prompt lines and
#                                    "Type <expected> to <last word> ..." to
#                                    the controlling terminal, reads one line
#                                    from it (never stdin), and returns 0 only
#                                    when the answer equals <expected>
#                                    (blanks at its two ends aside); 4 with
#                                    no terminal, 6 on any other answer
#   managed_refuse <id> [more]       call it first. In a managed deployment a
#                                    person decides in the dashboard and the
#                                    ledger alone counts: prints that on
#                                    stderr and returns 4. 0 elsewhere. The
#                                    root-owned deployment file says which; a
#                                    file that cannot be trusted, or no
#                                    worker-zone.sh to read it, refuses
#   managed_here                     0 in such a deployment, says nothing
#   managed_where <id>               prints the sentence that names the place
#
# There is no flag and no variable that skips a check. A Claude Code Bash
# call and a fleetd worker have no controlling terminal, so an unattended
# agent is refused even when it unsets the variables.
#
# What this does not stop: a process that allocates its own pseudo-terminal
# and types the answer, and anything that writes the manifest file directly.
# The check raises the bar and makes a bypass a deliberate act; it is not a
# sandbox.
#
# No `set -e` here: this file is sourced by scripts with their own options.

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
    wz_managed() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

human_terminal_agent_context() {
  [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]
}

human_terminal_worker_context() {
  [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]
}

human_terminal_present() {
  # A subshell, so no file descriptor of the caller is touched (flow.sh
  # holds its lock on FD 9).
  (exec 7<>/dev/tty && [ -t 7 ]) 2>/dev/null
}

human_terminal_require() {
  local who="$1" what="$2"
  if human_terminal_agent_context; then
    echo "$who: refusing to $what in an agent or fleetd-worker context (CLAUDE_CODE_SESSION_ID/FLEET_WORKER_PID/FLEET_GENERATION set). This is a person's decision; run it in your own terminal." >&2
    return 4
  fi
  if ! human_terminal_present; then
    echo "$who: no terminal. A person must $what from an interactive terminal." >&2
    return 4
  fi
  return 0
}

human_terminal_confirm() {
  local expected="$1" answer="" line
  shift
  human_terminal_present || return 4
  {
    echo >&7
    for line in "$@"; do
      printf '%s\n' "$line" >&7
    done
    printf 'Type %s to confirm (anything else aborts): ' "$expected" >&7
    IFS= read -r answer <&7 || answer=""
  } 7<>/dev/tty || return 4
  # Blanks at the two ends are dropped; a blank inside is another answer.
  answer="${answer#"${answer%%[![:space:]]*}"}"
  answer="${answer%"${answer##*[![:space:]]}"}"
  [ -n "$expected" ] && [ "$answer" = "$expected" ] || return 6
  return 0
}

managed_where() {
  printf 'This deployment records decisions in its dashboard. Open %s there, then Decisions.' "${1:-the ticket}"
}

# managed_here — 0 in a managed deployment, or when that cannot be told.
managed_here() {
  wz_managed
}

managed_refuse() {
  managed_here || return 0
  echo "$(managed_where "${1:-}") Nothing was recorded.${2:+ $2}" >&2
  return 4
}
