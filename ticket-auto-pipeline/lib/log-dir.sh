#!/usr/bin/env bash
# log-dir.sh — the one resolver for a ticket's per-ticket state directory
# (state-root-anchor, review ARCH-5).
#
# The manifest resolves from $REPOS_ROOT. The outbox, its lock, the origin
# sidecar, the board cursors and the pipeline log used to resolve from
# ${FLEET_PIPELINE_LOG_DIR:-./logs}, that is from the caller's cwd, so a
# /ticket-approve run from a repo subdirectory wrote its event into a stray
# ./logs that no pusher reads. This file gives every writer one answer that
# depends on $REPOS_ROOT only.
#
# Resolution (ticket_log_dir; fleetd/log_dir.py resolve_log_dir mirrors it,
# and lib/tests/fixtures/log-dir-cases.tsv holds both to the same table):
#   1. FLEET_PIPELINE_LOG_DIR when it starts with "/"
#   2. the first line of $REPOS_ROOT/.ticket-auto/log-dir, when it starts
#      with "/" (the anchor)
#   3. unresolved: return 1
# A relative FLEET_PIPELINE_LOG_DIR is ignored at step 1: config.sh used to
# set ./logs for everyone, so its presence carries no intent.
# STATE_ROOT_LOG=1 prints the winning step on stderr, for debugging.
#
# The anchor records where state already is; nothing moves. It is written
# once (ticket_log_dir_anchor_write) by the router preamble, fleetd at boot
# or /ticket-env-check. flow.sh, emit_event and the drains never write it:
# their cwd is the input that may be wrong.
#
# Sourced API:
#   ticket_log_dir                    print the dir; return 1 when unresolved
#   ticket_log_dir_anchor_file        print the anchor path; 1 if no REPOS_ROOT
#   ticket_log_dir_anchor_write PATH  write-once; print the value now anchored
#                                     (the winner's on a race); 2 usage, 1 I/O
#   ticket_log_dir_or_legacy [LEGACY] print the dir; unresolved and
#                                     STATE_ROOT_STRICT=true -> message, 13;
#                                     unresolved otherwise -> warning, LEGACY
#                                     (default ${FLEET_PIPELINE_LOG_DIR:-./logs})
#   ticket_log_dir_or_legacy_set [LEGACY]
#                                     same, but sets TICKET_LOG_DIR_RESOLVED in
#                                     the current shell and warns once per shell
#   ticket_log_dir_or FALLBACK        print the dir, else FALLBACK; always rc 0,
#                                     never warns (sourced readers whose
#                                     caller already enforced strict mode)
#   ticket_log_dir_note_stray TID DIR one META|state-root-stray|warn line per
#                                     (TID, stray outbox) in DIR's pipeline log
#   wz_guard PATH                     0 when PATH is a regular file or is not
#                                     there; 1 and one stderr line when it is
#                                     a symbolic link or not a regular file
# Resolving creates nothing; the caller makes the directory.
#
# Sourceable library: no shell flags set here (see events.sh's note).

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
    wz_new() { _wz_absent "$1" && (set -o noclobber && printf '%s\n' "$2" >"$1"); }
    wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
    wz_managed() { ! _wz_absent 2>/dev/null; }
    wz_control_uid() { return 1; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

TICKET_LOG_DIR_STRICT_MSG="log dir unresolvable: set FLEET_PIPELINE_LOG_DIR (absolute) or run /ticket-env-check"

_tld_debug() {
  [ "${STATE_ROOT_LOG:-}" = "1" ] || return 0
  echo "ticket_log_dir: $*" >&2
}

ticket_log_dir_anchor_file() {
  [ -n "${REPOS_ROOT:-}" ] || return 1
  printf '%s/.ticket-auto/log-dir\n' "${REPOS_ROOT%/}"
}

# _tld_anchor_read <file> -> first line when it is absolute, else return 1.
# `read` returns 1 on a last line with no newline but still sets the line.
_tld_anchor_read() {
  local file="$1" line=""
  wz_view "$file" && [ -f "$file" ] || return 1
  IFS= read -r line <"$_WZ_PATH" || [ -n "$line" ] || return 1
  case "$line" in
  /*)
    printf '%s\n' "$line"
    return 0
    ;;
  esac
  return 1
}

ticket_log_dir() {
  case "${FLEET_PIPELINE_LOG_DIR:-}" in
  /*)
    _tld_debug "env FLEET_PIPELINE_LOG_DIR=${FLEET_PIPELINE_LOG_DIR}"
    printf '%s\n' "$FLEET_PIPELINE_LOG_DIR"
    return 0
    ;;
  esac
  local anchor value
  if anchor=$(ticket_log_dir_anchor_file) && value=$(_tld_anchor_read "$anchor"); then
    _tld_debug "anchor ${anchor} -> ${value}"
    printf '%s\n' "$value"
    return 0
  fi
  _tld_debug "unresolved"
  return 1
}

# ticket_log_dir_anchor_write <abs-path>
#
# Write-once: the value goes to a process-unique tmp file under noclobber,
# then is hard-linked into place (link(2) never replaces an existing file),
# with `mv -n` as the fallback for a filesystem without hard links. The loser
# of a race leaves the winner's value in place and prints it, so every
# writer ends up using the same directory.
ticket_log_dir_anchor_write() {
  local path="${1:-}" anchor dir tmp value
  case "$path" in
  /*) ;;
  *)
    echo "ticket_log_dir_anchor_write: an absolute path is required (got '${path}')" >&2
    return 2
    ;;
  esac
  if ! anchor=$(ticket_log_dir_anchor_file); then
    echo "ticket_log_dir_anchor_write: REPOS_ROOT is not set" >&2
    return 2
  fi
  if value=$(_tld_anchor_read "$anchor"); then
    printf '%s\n' "$value"
    return 0
  fi
  dir=$(dirname "$anchor")
  if ! wz_mkdir "$dir" 2>/dev/null; then
    echo "ticket_log_dir_anchor_write: cannot create ${dir}" >&2
    return 1
  fi
  # A present but unusable anchor (relative or empty line) is not replaced
  # here: the create refuses, and the read below reports it.
  if wz_on; then
    wz_new "$anchor" "$path" || true
  else
    tmp="${anchor}.tmp.$$.${RANDOM}"
    if ! (set -o noclobber && printf '%s\n' "$path" >"$tmp") 2>/dev/null; then
      echo "ticket_log_dir_anchor_write: cannot write ${tmp}" >&2
      return 1
    fi
    ln "$tmp" "$anchor" 2>/dev/null || mv -n "$tmp" "$anchor" 2>/dev/null || true
    rm -f "$tmp" 2>/dev/null || true
  fi
  if value=$(_tld_anchor_read "$anchor"); then
    printf '%s\n' "$value"
    return 0
  fi
  echo "ticket_log_dir_anchor_write: ${anchor} does not hold an absolute path" >&2
  return 1
}

# ticket_log_dir_or_legacy_set [LEGACY]
#
# Sets TICKET_LOG_DIR_RESOLVED in the calling shell (no subshell, so the
# legacy warning is printed once per shell, not once per lookup).
#   resolved                      -> the resolved dir, return 0
#   unresolved, STATE_ROOT_STRICT=true -> message on stderr, return 13
#   unresolved otherwise          -> warning on stderr, LEGACY, return 0
# LEGACY is the caller's own pre-anchor default; it defaults to today's
# ${FLEET_PIPELINE_LOG_DIR:-./logs}. A reader whose old default was something
# else (detect-resume.sh's $PWD/logs) passes it, so a host with no anchor
# behaves exactly as before this change.
ticket_log_dir_or_legacy_set() {
  TICKET_LOG_DIR_RESOLVED=""
  local dir legacy="${1:-${FLEET_PIPELINE_LOG_DIR:-./logs}}"
  if dir=$(ticket_log_dir); then
    TICKET_LOG_DIR_RESOLVED="$dir"
    return 0
  fi
  if [ "${STATE_ROOT_STRICT:-false}" = "true" ]; then
    echo "$TICKET_LOG_DIR_STRICT_MSG" >&2
    return 13
  fi
  TICKET_LOG_DIR_RESOLVED="$legacy"
  if [ -z "${_TLD_LEGACY_WARNED:-}" ]; then
    echo "log dir not anchored; using ${TICKET_LOG_DIR_RESOLVED} (legacy)" >&2
    _TLD_LEGACY_WARNED=1
  fi
  return 0
}

ticket_log_dir_or_legacy() {
  local _rc=0
  ticket_log_dir_or_legacy_set "$@" || _rc=$?
  [ "$_rc" -eq 0 ] || return "$_rc"
  printf '%s\n' "$TICKET_LOG_DIR_RESOLVED"
}

# ticket_log_dir_or <fallback>
#
# Quiet form for sourced readers (fence-check, spawn-helper, the board
# driver, manifest-read, seed-apply, trajectory): the resolved dir, else the
# caller's own pre-anchor default. No warning and no strict refusal, because
# these run inside a caller (flow.sh, a drain, a router step) that resolved
# or refused already, and a library must not exit its caller.
ticket_log_dir_or() {
  ticket_log_dir 2>/dev/null || printf '%s\n' "${1:-./logs}"
}

# ticket_log_dir_note_stray <tid> <resolved-dir>
#
# A writer that resolved <resolved-dir> but finds ./logs/<tid>-outbox.jsonl in
# a different directory appends META|state-root-stray|warn|path=<stray> to
# <resolved-dir>/<tid>-pipeline.log, once per (tid, stray path). The paths
# already noted are listed in <resolved-dir>/.<tid>-stray-noted. Strays are
# re-projected by hand (design Open Question 4); this never moves them.
# Best-effort: always returns 0. emit_event calls it under its outbox lock.
ticket_log_dir_note_stray() {
  local tid="${1:-}" dir="${2:-}"
  [ -n "$tid" ] && [ -n "$dir" ] || return 0
  [ -f "./logs/${tid}-outbox.jsonl" ] || return 0
  local here there stray marker log ts
  here=$(cd ./logs 2>/dev/null && pwd -P) || return 0
  there=$(cd "$dir" 2>/dev/null && pwd -P) || there="$dir"
  [ "$here" != "$there" ] || return 0
  stray="${here}/${tid}-outbox.jsonl"
  marker="${dir}/.${tid}-stray-noted"
  if [ -f "$marker" ] && grep -Fxq -- "$stray" "$marker" 2>/dev/null; then
    return 0
  fi
  wz_mkdir "$dir" 2>/dev/null || return 0
  log="${dir}/${tid}-pipeline.log"
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [ ! -s "$log" ]; then
    wz_append "$log" "$ts|META|schema|info|1" 2>/dev/null || return 0
  fi
  local msg="path=${stray}"
  msg=${msg//|/ }
  msg=${msg//$'\n'/ }
  wz_append "$log" "$ts|META|state-root-stray|warn|$msg" 2>/dev/null || return 0
  wz_append "$marker" "$stray" 2>/dev/null || true
  return 0
}

# wz_guard <path> — refuse a file in a worker-writable directory that is not
# an ordinary file (control-trust-audit). Returns 1, with one stderr line,
# when the path's last component is a symbolic link (also a dangling one) or
# exists and is not a regular file (a FIFO, a device, a socket, a
# directory). Returns 0 for a regular file and for a path that is not there:
# what a missing file means stays the caller's own rule. An empty path is 0.
#
# `wz_guard <path> read` also returns 1 for a regular file this process
# cannot read. Only a caller whose next step is a read asks for it (the
# fleet readers do); plog.sh's write and the manifest read do not, so a
# manifest that cannot be opened stays "cannot read" (exit 2), never "no
# manifest".
#
# Used at three seams only: manifest-read.sh's file read, plog.sh's log
# write and fleet-detect.sh's pipeline rows. On a refusal each takes the
# branch it already had for a file it cannot read.
#
# Its limits (fleet-controller/docs/control-trust-debt.md, section 11): only
# the last path component is checked; the owner is not; the grep, jq or awk
# that reads the file afterwards follows a link again, so a file swapped
# between this check and the read passes; a hard link passes. It stops an
# accident and a read that would block on a FIFO. It is not a protection.
#
# Safe under `set -e` and `set -u` when called as `wz_guard "$p" || ...`.
wz_guard() {
  local path="${1:-}"
  if [ -z "$path" ]; then
    return 0
  fi
  if [ -L "$path" ]; then
    echo "wz_guard: refused (symbolic link): $path" >&2
    return 1
  fi
  if [ -e "$path" ] && [ ! -f "$path" ]; then
    echo "wz_guard: refused (not a regular file): $path" >&2
    return 1
  fi
  if [ "${2:-}" = "read" ] && [ -f "$path" ] && [ ! -r "$path" ]; then
    echo "wz_guard: refused (not readable): $path" >&2
    return 1
  fi
  return 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
  resolve) ticket_log_dir ;;
  or-legacy) ticket_log_dir_or_legacy ;;
  anchor-write)
    shift
    ticket_log_dir_anchor_write "$@"
    ;;
  *)
    echo "Usage: log-dir.sh {resolve|or-legacy|anchor-write <abs-path>}" >&2
    exit 2
    ;;
  esac
fi
