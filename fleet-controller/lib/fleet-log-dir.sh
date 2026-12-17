#!/usr/bin/env bash
# fleet-log-dir.sh — fleet-controller's bridge to ticket-auto-pipeline's
# per-ticket log-dir resolver (state-root-anchor, review ARCH-5).
#
# The one resolver is ticket-auto-pipeline/lib/log-dir.sh (`ticket_log_dir`:
# absolute FLEET_PIPELINE_LOG_DIR, then the $REPOS_ROOT/.ticket-auto/log-dir
# anchor). It is sourced here from the plugin layout, else from
# ~/.claude/skills/lib (synced by ticket-auto-pipeline's SessionStart hook),
# never copied — the same bridge fleet-config.sh uses for manifest-read.sh.
#
# Sourced API:
#   fleet_log_dir_or FALLBACK   the resolved dir, else FALLBACK (default
#                               ./logs). Always rc 0, never warns, never
#                               refuses under STATE_ROOT_STRICT: these are
#                               readers, and a reader passes today's default
#                               (usually ${FLEET_PIPELINE_LOG_DIR:-./logs}) so a
#                               host with no anchor behaves exactly as before.
#                               With log-dir.sh missing, prints FALLBACK.
#
#   fleet_view_scan WORKSPACE   open the files a scan of all tickets reads in
#                               one process (two-user deployment only; see
#                               wz_view_scan in worker-zone.sh). `wz_view_end`
#                               after the scan
#
# Sourceable library — no set flags.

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
    wz_view_scan() { :; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# FLEET_SCRIPT_ROOT set: fleet_script_root_lib (fleet-config.sh) says where the
# pipeline's files are. This file is also loaded alone (fleet-notify.sh,
# fleet-feedback.sh, fleet-dashboard.sh, fleet-store.sh), so it loads
# fleet-config.sh itself then; fleet-config.sh defines the function before it
# sources this file back. _FLD_LOADING_CONFIG stops a second entry: a
# fleet-config.sh from before 0.100.0 has no such function and sources this
# file back, which would load it again without end. Unset or empty: nothing
# here runs.
if [ -n "${FLEET_SCRIPT_ROOT:-}" ] && [ -z "${_FLD_LOADING_CONFIG:-}" ] &&
  ! declare -F fleet_script_root_lib >/dev/null 2>&1; then
  _FLD_SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [ -f "$_FLD_SELF/fleet-config.sh" ]; then
    _FLD_LOADING_CONFIG=1
    source "$_FLD_SELF/fleet-config.sh"
    unset _FLD_LOADING_CONFIG
  fi
  unset _FLD_SELF
fi

if ! declare -f ticket_log_dir >/dev/null 2>&1; then
  _FLD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if ! declare -F fleet_script_root_lib >/dev/null 2>&1; then
      # Said by the outer load only, so once.
      [ -n "${_FLD_LOADING_CONFIG:-}" ] ||
        echo "fleet: the fleet-config.sh beside fleet-log-dir.sh has no fleet_script_root_lib, so lib/log-dir.sh is not read (FLEET_SCRIPT_ROOT is set, so no other folder is looked at)" >&2
    elif _fld_lib=$(fleet_script_root_lib log-dir.sh); then
      # shellcheck source=/dev/null
      source "$_fld_lib/log-dir.sh"
    fi
  else
    for _fld_lib in "$_FLD_DIR/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
      if [ -f "$_fld_lib/log-dir.sh" ]; then
        # shellcheck source=/dev/null
        source "$_fld_lib/log-dir.sh"
        break
      fi
    done
  fi
  unset _fld_lib
fi

fleet_log_dir_or() {
  local fallback="${1:-./logs}"
  if declare -f ticket_log_dir >/dev/null 2>&1; then
    ticket_log_dir 2>/dev/null || printf '%s\n' "$fallback"
  else
    printf '%s\n' "$fallback"
  fi
}

# fleet_log_refused <path>: 0 when the path is a log this side does not read:
#   symlink      a symbolic link (a dangling one too)
#   not-regular  a FIFO, a directory, a device, a socket
#   error        a regular file this process cannot read
#   oversize     a regular file over FLEET_LOG_READ_LIMIT_MB (64 by default;
#                the size is asked of stat, the file is not read; a file of
#                exactly the limit is read)
# These are fleetd's refusals (fleetd/worker_file.py), so the bash scan and
# fleetd agree on every kind. 1 for a readable regular file within the limit,
# a missing path and an empty argument. Prints nothing: the caller says what
# it skipped. A refused log is "no decision": the caller neither acts on it
# nor reads it as a ticket with no history.
#
# The check is made here and needs nothing of the pipeline lib; wz_guard
# (ticket-auto-pipeline's lib/log-dir.sh) is asked as well when it is loaded.
# With no wz_guard (a synced log-dir.sh older than ticket-auto-pipeline
# 0.199.0, the normal state between two plugin updates) the answers are the
# same, and fleet_log_guard_note says once which lib is old.
fleet_log_refused() {
  local path="${1:-}"
  [ -n "$path" ] || return 1
  # Only a refusal is kept for the scan: it is the answer that reads
  # nothing. "Readable" is asked again before every read, so a log that is
  # replaced by a link, a FIFO or a directory in the middle of a scan is
  # refused by the next reader, and the gap between check and read stays one
  # call wide. What is kept of a readable answer is that its size was within
  # the limit: the later checks of the scan ask the kind and the read
  # permission again (shell tests, no process) and not the size (a stat
  # process per call). A log that grows past the limit inside one scan is
  # read by that scan and refused by the next.
  if [ -n "${_FLEET_LOG_SCAN:-}" ]; then
    case "${_FLEET_LOG_SCAN_SEEN[$path]:-}" in
    '') ;;
    size-ok)
      # The common case, with shell tests only and no function call: a
      # regular file that is not a link and may be read is readable. THIS
      # MUST STAY THE SAME RULE as wz_guard's read check
      # (ticket-auto-pipeline lib/log-dir.sh) and as `_fleet_log_refusal
      # <path> kind` below; test-fleet-log-refused-rule.sh drives the three
      # over every kind of file and fails when they differ. Anything else
      # takes the full kind check.
      if [[ ! -L $path && -f $path && -r $path ]]; then
        _FLEET_LOG_REFUSAL=""
        return 1
      fi
      _fleet_log_refusal "$path" kind
      [ -n "$_FLEET_LOG_REFUSAL" ] || return 1
      _FLEET_LOG_SCAN_SEEN[$path]="$_FLEET_LOG_REFUSAL"
      return 0
      ;;
    *)
      _FLEET_LOG_REFUSAL="${_FLEET_LOG_SCAN_SEEN[$path]}"
      return 0
      ;;
    esac
  fi
  _fleet_log_refusal "$path"
  if [ -n "${_FLEET_LOG_SCAN:-}" ] && { [ -n "$_FLEET_LOG_REFUSAL" ] || [ -f "$path" ]; }; then
    _FLEET_LOG_SCAN_SEEN[$path]="${_FLEET_LOG_REFUSAL:-size-ok}"
  fi
  [ -n "$_FLEET_LOG_REFUSAL" ]
}

# Sets _FLEET_LOG_REFUSAL to the reason word, or to nothing. With `kind` as
# the second argument the size is not asked (no process is started).
_fleet_log_refusal() {
  local path="$1" size limit
  _FLEET_LOG_REFUSAL=""
  # `declare -F` asks for the name only (no function body is printed).
  declare -F wz_guard >/dev/null 2>&1 || fleet_log_guard_note
  if [ -L "$path" ]; then
    _FLEET_LOG_REFUSAL="symlink"
    return 0
  fi
  [ -e "$path" ] || return 0
  if [ ! -f "$path" ]; then
    _FLEET_LOG_REFUSAL="not-regular"
    return 0
  fi
  if [ ! -r "$path" ]; then
    _FLEET_LOG_REFUSAL="error"
    return 0
  fi
  if [ "${2:-}" != "kind" ]; then
    size=$(stat -c %s -- "$path" 2>/dev/null || stat -f %z -- "$path" 2>/dev/null) || size=""
    case "$size" in
    '' | *[!0123456789]*)
      # No size to be had: the file went away or stat is not usable here.
      [ -f "$path" ] || return 0
      # The file is there and its size is not known. It is read: a host
      # whose stat cannot be used must not lose every honest log. The size
      # limit is then off, and one line per scan says so.
      _fleet_log_probe_note
      size=0
      ;;
    esac
    limit=$(fleet_log_read_limit)
    if [ "${#size}" -gt 18 ] || [ "$size" -gt "$limit" ]; then
      _FLEET_LOG_REFUSAL="oversize"
      return 0
    fi
  fi
  if declare -F wz_guard >/dev/null 2>&1 && ! wz_guard "$path" read 2>/dev/null; then
    _FLEET_LOG_REFUSAL="not-regular"
  fi
  # Two-user deployment: the hardened open, which also walks the folders.
  wz_view "$path" || _FLEET_LOG_REFUSAL="${_FLEET_LOG_REFUSAL:-error}"
  return 0
}

# One python process per file read would make a scan of 20 tickets three
# times as long. The order is by need: what does not fit under the limit of
# open files is opened alone, when it is read.
fleet_view_scan() {
  local workspace="$1" plans="${REPOS_ROOT:-}/.ticket-auto/initiatives"
  wz_on || return 0
  wz_view_scan "$workspace"/*-pipeline.log "$workspace"/runs.jsonl \
    "$plans"/_index/*.initiative "$plans"/*/epic/manifest.json \
    "$plans"/*/tickets/*/planner/manifest.json "$plans"/*/feedback/*.json \
    "$workspace"/*-heartbeat.log "$workspace"/*-activity.log \
    "$workspace"/*-outbox.jsonl "$workspace"/.*-cursor-*.json \
    "$workspace"/*-tool-errors.log "$workspace"/*-agent.log
}

# fleet_log_read_limit: the byte limit, by fleetd's rule
# (worker_file.log_read_limit): FLEET_LOG_READ_LIMIT_MB as a whole number of
# MiB, 1 or more, at most 12 digits; anything else is the default 64.
# The digits are named one by one: in a UTF-8 locale `[0-9]` can match a
# digit of another script, which the arithmetic below cannot read.
fleet_log_read_limit() {
  local raw="${FLEET_LOG_READ_LIMIT_MB:-}"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  case "$raw" in
  '' | *[!0123456789]*) raw=64 ;;
  esac
  if [ "${#raw}" -gt 12 ] || [ "$((10#$raw))" -lt 1 ]; then
    raw=64
  fi
  echo "$((10#$raw * 1024 * 1024))"
}

# fleet_log_scan begin|end: between the two, a refusal is kept per path, so
# a log the scan refused once stays refused for the scan (one line, one
# row). A readable answer is not kept: every call asks the file's kind and
# read permission again; only "its size was within the limit" is kept.
# Outside a scan every call makes the whole check.
fleet_log_scan() {
  case "${1:-}" in
  begin)
    unset _FLEET_LOG_SCAN_SEEN _FLEET_LOG_PROBE_NOTED
    declare -gA _FLEET_LOG_SCAN_SEEN=()
    _FLEET_LOG_SCAN=1
    ;;
  *)
    _FLEET_LOG_SCAN=""
    unset _FLEET_LOG_SCAN_SEEN
    ;;
  esac
  return 0
}

# One stderr line per scan (outside a scan: per command) when the size of a
# log that is there cannot be found. The mark is exported for the subshells
# of the scan; `fleet_log_scan begin` takes it away.
_fleet_log_probe_note() {
  [ -n "${_FLEET_LOG_PROBE_NOTED:-}" ] && return 0
  export _FLEET_LOG_PROBE_NOTED=1
  echo "fleet: the size of a pipeline log could not be found (stat gave no number): logs are read without the FLEET_LOG_READ_LIMIT_MB check." >&2
  return 0
}

# One stderr line per command when wz_guard is not loaded: the mark is
# exported, so the subshells and the child processes of the command that
# printed it stay silent.
fleet_log_guard_note() {
  declare -F wz_guard >/dev/null 2>&1 && return 0
  [ -n "${_FLEET_WZ_GUARD_NOTED:-}" ] && return 0
  export _FLEET_WZ_GUARD_NOTED=1
  echo "fleet: wz_guard not found (ticket-auto-pipeline's lib/log-dir.sh is older than 0.199.0 or not synced): fleet-controller checks pipeline logs itself; manifest reads and plog.sh of that older lib have no link check. Update ticket-auto-pipeline and start a new session." >&2
  return 0
}

# Said when this file is loaded, in the shell that loads it: a note first
# printed inside a command substitution could not leave its mark for the
# shell around it, and would be printed once per subshell.
fleet_log_guard_note

# fleet_log_refused_reason <path>: one word for a refused path (see
# fleet_log_refused), nothing for a path that is read.
fleet_log_refused_reason() {
  fleet_log_refused "${1:-}" && echo "$_FLEET_LOG_REFUSAL"
  return 0
}
