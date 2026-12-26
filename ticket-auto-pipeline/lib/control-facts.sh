#!/usr/bin/env bash
# control-facts.sh — read the facts file fleetd keeps for a ticket
# (control-recorded-facts, slice 3, design D7).
#
# With FLEET_CONTROL_FACTS=true fleetd records what it saw itself (the mode,
# the class, the approvals, its own position) and writes one file per active
# ticket: <facts dir>/<TID>.facts, `NAME=value` lines. It tells its helpers
# and workers where with FLEET_CONTROL_FACTS_DIR, and nothing else sets that
# name. The bash readers (autonomy.sh, gate-check.sh, detect-resume.sh) take
# the stricter of a control fact and today's input, so a fact can only make a
# decision stricter, never looser.
#
#   control_facts_load <TID>   rc 0 when the file was read and says
#                              CONTROL_FACTS_STATE=ok; then every CONTROL_*
#                              name below is set (an empty value means "no
#                              control value yet"). rc 1 otherwise, with
#                              every name empty: the caller uses today's
#                              inputs.
#                              Slice 4b: CONTROL_OPEN_UNRELEASED is kept
#                              only as a plain non-negative integer (fleetd's
#                              count of open [needs-human] questions no
#                              person has released; above 0 holds every gate
#                              for a person) and CONTROL_OPEN_KEYS only as
#                              comma-separated 12-hex key prefixes (what
#                              approve.sh lists through terminal_decision.py
#                              questions); any other value reads as empty.
#                              Slice 6b: the epic's directive values are
#                              checked: CONTROL_DIRECTIVE_STATE is verified,
#                              unverified or none; CONTROL_MERGE_POLICY is
#                              empty, manual or on-all-children-done;
#                              CONTROL_UAT_POLICY is empty, per-ticket or
#                              epic; CONTROL_INTEGRATION_BRANCH is empty or
#                              a name the directive's branch rule accepts;
#                              CONTROL_DIRECTIVE_CONFIRMED is 0 or 1;
#                              CONTROL_DIRECTIVE_EPIC is a ticket id when
#                              the state is verified. One
#                              bad value empties all six and makes the
#                              state `none`, and a state other than
#                              `verified` carries no values: the reader then
#                              uses today's values. Never a refusal (the
#                              same file is read by approve.sh, the gates
#                              and detect-resume.sh).
#                              CONTROL_ENFORCED is 1 only in a managed
#                              deployment, from a file that control owns
#                              (control-enforcement E3): fleetd's ledger
#                              decides who must approve, and a gate checks
#                              the content only. Empty otherwise.
#   control_plan_copy <TID>    prints the folder of the approved plan's copy,
#                              which control places beside the facts file
#                              before the implementer starts:
#                              `<facts dir>/<TID>.plan`. rc 1 when there is
#                              none, or it is not control's own. Managed only.
#   control_answers_file <TID> the same for `<facts dir>/answers.json`, what
#                              persons answered.
#   control_facts_control_root <repos-root>
#                              prints fleetd's control directory as a
#                              person's shell finds it (design D5):
#                              FLEET_CONTROL_STATE_DIR when absolute, else
#                              FLEET_STATE_DIR, else FLEETD_WORKSPACE, else
#                              <repos-root> (fleetd started from the tickets
#                              root). rc 1 and nothing printed when none
#                              applies. Pure: reads no file. The twin of
#                              fleetd's _resolve_state_dir + control_state
#                              and of terminal_decision.state_dir; a parity
#                              test holds the three together.
#   control_facts_switch_live <file>
#                              rc 0 when <file> (control-facts.on) names a
#                              live fleetd: FLEETD_PID is a running process
#                              whose command line holds fleetd/__main__.py
#                              and whose start time is FLEETD_START. A stale
#                              file (a crash) names a dead or other process
#                              and is ignored. Linux /proc only.
#                              CONTROL_REVIEWED (merge-at-reviewed-commit,
#                              D7): comma-separated
#                              `<owner/repo>#<n>:<commit>:<base>` (fleetd's
#                              own read at the review's end equalled the
#                              log's record) or `<owner/repo>#<n>:stale`;
#                              one bad item empties it.
#                              CONTROL_TICKET_ENV: the environment of
#                              fleetd's own branch record, empty for a
#                              ticket with none or one not known. Not
#                              checked: any value blocks a merge.
#   control_facts_pr_listed <owner/repo> <number>
#                              rc 0 when `<owner/repo>:<number>` is one of
#                              CONTROL_PRS (after control_facts_load): the
#                              pull requests fleetd verified itself
#                              (slice 4a). rc 1 for anything else.
#   control_facts_outcome_bad  prints the first CONTROL_OUTCOMES label that
#                              is not `Smooth` (after control_facts_load),
#                              or nothing (slice 5: the merge rule uses
#                              every label control recorded).
#   control_facts_past_gate <position>
#                              rc 0 when the position (fleetd's stored form,
#                              `STEP_5#1` for a sequence sub-step) is past
#                              the entry gate: STEP_4*, STEP_5*, STEP_6,
#                              PR_ITERATE.
#
# The rules of a missing file (design D5, D7):
#   - FLEET_CONTROL_FACTS_DIR unset or empty: rc 1, silent, no file touched
#     (the flag is off; nothing changes).
#   - Set, and the file is missing, not a regular file, a link, unreadable,
#     of another version, or says `unavailable`: rc 1 with one stderr line
#     per ticket and process. fleetd notes a missing file at its next
#     boundary and writes it again. Nothing holds on it.
# The file is read as text with kv_read (lib/ticket-tmp.sh): only the names
# listed below are set and nothing in the file runs.
#
# A worker in a managed deployment reads a copy in its own exchange folder,
# as it was when the worker started. It can point the variable elsewhere or
# ignore the copy: what it then reads must still be control's own file, and
# fleetd's judge asks none of this.
#
# Not a security boundary: fleetd and its workers are one Linux user. A
# worker that deletes or rewrites the file, or unsets the variable, gets
# today's behaviour or a looser file, and that is not detected.
#
# Sourceable: defines functions and CONTROL_FACTS_NAMES only, sets no shell
# options. Safe under `set -u`.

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
    wz_control_uid() { return 1; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

CONTROL_FACTS_NAMES="CONTROL_FACTS_V CONTROL_FACTS_STATE CONTROL_FACTS_REV
CONTROL_FACTS_GEN CONTROL_MODE CONTROL_CLASS CONTROL_OPEN_UNRELEASED
CONTROL_OPEN_KEYS CONTROL_POSITION CONTROL_WORKER_RUNNING CONTROL_APPROVAL
CONTROL_APPROVAL_CONTENT_ID CONTROL_OUTCOMES CONTROL_PRS
CONTROL_DIRECTIVE_STATE CONTROL_MERGE_POLICY CONTROL_UAT_POLICY
CONTROL_INTEGRATION_BRANCH CONTROL_DIRECTIVE_CONFIRMED CONTROL_DIRECTIVE_EPIC
CONTROL_REVIEWED CONTROL_TICKET_ENV"

# CONTROL_ENFORCED is not in the list above, which is the facts file of every
# deployment: fleetd writes that line in a managed one only.

# The tickets this process already said something about (one line each).
_CONTROL_FACTS_TOLD=""

_control_facts_lib_dir() {
  local d
  d="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || d=""
  printf '%s' "$d"
}

_control_facts_clear() {
  local _cf_n
  for _cf_n in $CONTROL_FACTS_NAMES; do
    printf -v "$_cf_n" '%s' ""
  done
  CONTROL_ENFORCED=""
}

# _control_owns f|d <path> — a real file or folder (no link) of control's
# user that no other user can write.
_control_owns() {
  local uid
  uid=$(wz_control_uid) || return 1
  [ ! -L "$2" ] || return 1
  if [ "$1" = d ]; then [ -d "$2" ]; else [ -f "$2" ]; fi || return 1
  [[ "$(stat -c '%u %A' -- "$2" 2>/dev/null)" =~ ^${uid}\ .....-..-.$ ]]
}

# _control_placed f|d <TID> <name> — prints <facts dir>/<name> when control
# put it there.
_control_placed() {
  local dir="${FLEET_CONTROL_FACTS_DIR:-}"
  [ -n "$dir" ] || return 1
  [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || return 1
  wz_managed && _control_owns "$1" "${dir%/}/$3" || return 1
  printf '%s\n' "${dir%/}/$3"
}

control_plan_copy() { _control_placed d "${1:-}" "${1:-}.plan"; }

control_answers_file() { _control_placed f "${1:-}" answers.json; }

_control_facts_say() {
  local tid="$1" why="$2"
  case " $_CONTROL_FACTS_TOLD " in
  *" $tid "*) return 0 ;;
  esac
  _CONTROL_FACTS_TOLD="$_CONTROL_FACTS_TOLD $tid"
  echo "control-facts: $why for $tid; no control value is used (today's inputs) and no pull request counts as verified" >&2
}

control_facts_load() {
  local tid="${1:-}" dir="${FLEET_CONTROL_FACTS_DIR:-}" file lib _cf_n
  _control_facts_clear
  [ -n "$dir" ] || return 1
  [[ "$tid" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || return 1
  if ! declare -f kv_read >/dev/null 2>&1; then
    lib="$(_control_facts_lib_dir)"
    if [ -n "$lib" ] && [ -f "$lib/ticket-tmp.sh" ]; then
      # shellcheck source=ticket-tmp.sh
      source "$lib/ticket-tmp.sh" >/dev/null 2>&1 || true
    fi
    if ! declare -f kv_read >/dev/null 2>&1; then
      _control_facts_say "$tid" "lib/ticket-tmp.sh not found, the facts file is not read"
      return 1
    fi
  fi
  file="${dir%/}/$tid.facts"
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    _control_facts_say "$tid" "no readable facts file in FLEET_CONTROL_FACTS_DIR"
    return 1
  fi
  # shellcheck disable=SC2086 # the list of names, split on purpose
  kv_read $CONTROL_FACTS_NAMES CONTROL_ENFORCED <"$file" 2>/dev/null || true
  case " ${KV_READ_SEEN:-} " in
  *" CONTROL_FACTS_V "*) ;;
  *)
    _control_facts_clear
    _control_facts_say "$tid" "the facts file has no version line"
    return 1
    ;;
  esac
  if [ "${CONTROL_FACTS_V:-}" != "1" ]; then
    _control_facts_clear
    _control_facts_say "$tid" "the facts file is of another version"
    return 1
  fi
  if [ "${CONTROL_FACTS_STATE:-}" != "ok" ]; then
    _control_facts_clear
    _control_facts_say "$tid" "fleetd's facts are not available (ledger not read)"
    return 1
  fi
  # Only the words a reader acts on; anything else is "no control value".
  case "${CONTROL_MODE:-}" in auto | semi-auto | manual) ;; *) CONTROL_MODE="" ;; esac
  case "${CONTROL_CLASS:-}" in simple | complex) ;; *) CONTROL_CLASS="" ;; esac
  case "${CONTROL_APPROVAL:-}" in policy | human | human-observed | none) ;; *) CONTROL_APPROVAL="" ;; esac
  [[ "${CONTROL_POSITION:-}" =~ ^[A-Za-z0-9_#]{1,64}$ ]] || CONTROL_POSITION=""
  case "${CONTROL_WORKER_RUNNING:-}" in 1) ;; *) CONTROL_WORKER_RUNNING="0" ;; esac
  # Slice 4b: the open, unreleased question count (a plain non-negative
  # integer) and the 12-hex prefixes of those keys (comma-separated). Any
  # other shape is "no control value".
  [[ "${CONTROL_OPEN_UNRELEASED:-}" =~ ^[0-9]{1,9}$ ]] || CONTROL_OPEN_UNRELEASED=""
  [ -z "$CONTROL_OPEN_UNRELEASED" ] || CONTROL_OPEN_UNRELEASED=$((10#$CONTROL_OPEN_UNRELEASED))
  [[ "${CONTROL_OPEN_KEYS:-}" =~ ^([0-9a-f]{12}(,[0-9a-f]{12})*)?$ ]] || CONTROL_OPEN_KEYS=""
  # merge-at-reviewed-commit (D7): what fleetd read at the end of each
  # review, comma-separated `<owner/repo>#<n>:<commit>:<base>` or
  # `<owner/repo>#<n>:stale`. One bad item empties the value (no fact: the
  # merge goes back to review, never looser).
  local _cf_rv='[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*#[1-9][0-9]{0,8}:([0-9a-f]{40}:[A-Za-z0-9][A-Za-z0-9._/-]*|stale)'
  [[ "${CONTROL_REVIEWED:-}" =~ ^(${_cf_rv}(,${_cf_rv})*)?$ ]] || CONTROL_REVIEWED=""
  _control_facts_directive_check
  if [ "${CONTROL_ENFORCED:-}" != 1 ] || ! wz_managed ||
    ! _control_owns f "$file"; then
    CONTROL_ENFORCED=""
  fi
  return 0
}

# _control_facts_directive_check — slice 6b (decision 3.11, P16): keep the
# six directive values only as fleetd writes them (facts.directive_values).
# A bad value is "no control directive": all six empty, the state `none`.
_control_facts_directive_check() {
  local ok=1 b="${CONTROL_INTEGRATION_BRANCH:-}"
  case "${CONTROL_DIRECTIVE_STATE:-}" in verified | unverified | none) ;; *) ok=0 ;; esac
  case "${CONTROL_MERGE_POLICY:-}" in "" | manual | on-all-children-done) ;; *) ok=0 ;; esac
  case "${CONTROL_UAT_POLICY:-}" in "" | per-ticket | epic) ;; *) ok=0 ;; esac
  case "${CONTROL_DIRECTIVE_CONFIRMED:-}" in 0 | 1) ;; *) ok=0 ;; esac
  # Review of 6b-D (D-S1 branch): the epic the record is of
  # (facts._TICKET); a verified record names one.
  if [ "${CONTROL_DIRECTIVE_STATE:-}" = verified ]; then
    [[ "${CONTROL_DIRECTIVE_EPIC:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || ok=0
  fi
  # The directive's branch rule (branch-directive-check.sh BRANCH_NAME_RE,
  # facts._directive_branch_ok): no `..`, no trailing `/`.
  if [ -n "$b" ]; then
    [[ "$b" =~ ^[a-z0-9][a-z0-9._/-]{0,98}$ ]] || ok=0
    case "$b" in *..* | */) ok=0 ;; esac
  fi
  if [ "$ok" = 1 ] && [ "$CONTROL_DIRECTIVE_STATE" = verified ]; then
    return 0
  fi
  [ "$ok" = 1 ] || CONTROL_DIRECTIVE_STATE="none"
  CONTROL_MERGE_POLICY="" CONTROL_UAT_POLICY="" CONTROL_INTEGRATION_BRANCH=""
  CONTROL_DIRECTIVE_CONFIRMED="0" CONTROL_DIRECTIVE_EPIC=""
  return 0
}

control_facts_pr_listed() {
  local repo="${1:-}" number="${2:-}" item
  [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
  [[ "$number" =~ ^[1-9][0-9]{0,8}$ ]] || return 1
  while IFS= read -r item; do
    [ "$item" = "$repo:$number" ] && return 0
  done < <(printf '%s\n' "${CONTROL_PRS:-}" | tr ',' '\n')
  return 1
}

control_facts_outcome_bad() {
  local item
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    if [ "$item" != "Smooth" ]; then
      printf '%s\n' "$item"
      return 0
    fi
  done < <(printf '%s\n' "${CONTROL_OUTCOMES:-}" | tr ',' '\n')
  return 0
}

control_facts_past_gate() {
  case "${1:-}" in
  STEP_4 | STEP_4_* | STEP_5 | STEP_5#* | STEP_5_* | STEP_6 | PR_ITERATE) return 0 ;;
  esac
  return 1
}

control_facts_control_root() {
  local repos="${1:-}" dir=""
  case "${FLEET_CONTROL_STATE_DIR:-}" in
  /*) dir="$FLEET_CONTROL_STATE_DIR" ;;
  "") ;;
  *) return 1 ;; # fleetd refuses to start on it
  esac
  if [ -z "$dir" ]; then
    if [ -n "${FLEET_STATE_DIR:-}" ]; then
      dir="$FLEET_STATE_DIR"
    elif [ -n "${FLEETD_WORKSPACE:-}" ]; then
      dir="$FLEETD_WORKSPACE"
    elif [ -n "$repos" ]; then
      dir="$repos"
    else
      return 1
    fi
  fi
  while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
  printf '%s\n' "$dir"
}

control_facts_switch_live() {
  local file="${1:-}" FLEETD_PID="" FLEETD_START="" cmd stat rest start
  [ -n "$file" ] && [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  if ! declare -f kv_read >/dev/null 2>&1; then
    local lib
    lib="$(_control_facts_lib_dir)"
    [ -n "$lib" ] && [ -f "$lib/ticket-tmp.sh" ] || return 1
    # shellcheck source=ticket-tmp.sh
    source "$lib/ticket-tmp.sh" >/dev/null 2>&1 || return 1
    declare -f kv_read >/dev/null 2>&1 || return 1
  fi
  kv_read FLEETD_PID FLEETD_START <"$file" 2>/dev/null || return 1
  [[ "$FLEETD_PID" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
  [[ "$FLEETD_START" =~ ^[0-9]{1,20}$ ]] || return 1
  [ -r "/proc/$FLEETD_PID/cmdline" ] || return 1
  cmd=$(tr '\0' ' ' <"/proc/$FLEETD_PID/cmdline" 2>/dev/null) || return 1
  case "$cmd" in
  *fleetd/__main__.py*) ;;
  *) return 1 ;;
  esac
  stat=$(cat "/proc/$FLEETD_PID/stat" 2>/dev/null) || return 1
  # Field 22 is the start time; the name (field 2) may hold spaces and
  # parentheses, so count from after its last ')'.
  rest="${stat##*) }"
  start=$(printf '%s\n' "$rest" | awk '{print $20}') || return 1
  [ "$start" = "$FLEETD_START" ]
}
