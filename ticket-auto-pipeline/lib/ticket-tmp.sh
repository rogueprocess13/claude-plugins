#!/usr/bin/env bash
# ticket-tmp.sh — the pipeline's private per-user scratch directory (GitHub #619).
#
# Every per-ticket scratch file (env.sh, spawn-meta, ctx, start stamps, agent
# progress, the bash fallback for stop files and the background-PID ledger)
# lives here instead of under a predictable name in shared /tmp, where another
# local user could pre-create the file or a symlink and steer our writes.
#
# Resolution (one rule, mirrored by fleetd's phase_dispatch.ticket_tmp_dir):
#   $TICKET_TMP_DIR                 when set and non-empty (tests, operators)
#   /tmp/ticket-auto-$EUID          otherwise
#
# The default deliberately depends on nothing but the effective uid (fleetd:
# os.geteuid()). XDG_RUNTIME_DIR and TMPDIR differ between a terminal, cron, nohup, a container and a Claude Code
# sandbox, and the router, its phase agents, the hooks and fleetd must all
# land on the same directory without being told.
#
# The directory is created 0700 if missing and REFUSED (non-zero return, a
# stderr warning, nothing printed) when it exists as a symlink, is not a
# directory, is owned by someone else, or has any group/other permission bit.
# Refusing fails closed: a planted directory costs a run, never a redirected
# write.
#
# Named owner and group (control-state-split; two-user-split P4: the layout
# for a deployment whose control process and workers are two Linux users).
# fleetd sets TICKET_TMP_DIR, TICKET_TMP_OWNER_UID (the control user) and
# TICKET_TMP_GROUP_GID (the group control and the workers share) from its
# deployment file for every process it starts; this file never reads that
# file. With both set (numbers), the rule above is replaced:
#   - TICKET_TMP_DIR must be set: the uid default differs per user;
#   - the directory is never created here (fleetd creates it);
#   - it is accepted only when it is a real directory, not a symlink, owned
#     by exactly that uid, with exactly that group, and mode exactly 3770:
#     the group writes, new files take the group, and the sticky bit keeps
#     one user from removing or renaming the other's files.
# One of the two set without the other, a value that is not a number, or no
# explicit TICKET_TMP_DIR: refused. ticket_tmp_trusted then accepts a file
# owned by the named owner or by the caller; a file must still be regular,
# not a symlink, and not group/other writable. Both unset: nothing changes.
# A scratch file one user writes for the other is then made 0640
# (ticket_tmp_file_mode) instead of 0600: the group reads it, nobody else
# writes it.
# With one Linux user this is a layout, not a protection.
#
# Sourced:  ticket_tmp_dir            print the directory
#           ticket_tmp_peek           no-fork, no-create lookup for hot-path
#                                     hooks: sets TICKET_TMP_RESOLVED when the
#                                     dir exists, is not a symlink and is ours
#                                     (no mode check - that needs stat)
#           ticket_tmp_path TID NAME  print <dir>/ticket-auto-<TID>-<NAME>,
#                                     refusing a TID outside ^[A-Za-z0-9_-]+$
#           ticket_tmp_valid_id TID   0 when TID is safe in a path
#           ticket_tmp_trusted FILE   0 when FILE is a regular file, not a
#                                     symlink, ours, not group/other writable
#           ticket_tmp_file_mode      print the mode of a scratch file the
#                                     caller writes: 600, or 640 with the
#                                     named owner and group
#           ticket_tmp_control_log FILE  0 when FILE is the pipeline log
#                                     the named owner created for a ticket
#                                     (named owner and group only)
#           kv_read [-x] NAME...      read `NAME=value` lines from stdin as
#                                     text into the listed names only
#           ticket_env_read FILE NAME...  read `export NAME="value"` lines
#                                     of an env file as text and export them
# Executed: bash ticket-tmp.sh               print the directory
#           bash ticket-tmp.sh TID NAME      print the file path
#
# Exit/return: 0 ok, 1 refused or invalid.

ticket_tmp_valid_id() {
  [[ "${1:-}" =~ ^[A-Za-z0-9_-]+$ ]]
}

_ticket_tmp_mode() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

_ticket_tmp_owner_group() {
  stat -c '%u %g' "$1" 2>/dev/null || stat -f '%u %g' "$1" 2>/dev/null
}

# _ticket_tmp_named: 0 when the named owner and group are both set and are
# numbers, 1 when both are unset (today's rule), 2 when the pair cannot be
# used (one without the other, or not a number).
_ticket_tmp_named() {
  local o="${TICKET_TMP_OWNER_UID:-}" g="${TICKET_TMP_GROUP_GID:-}"
  [ -z "$o" ] && [ -z "$g" ] && return 1
  [[ "$o" =~ ^[0-9]+$ ]] && [[ "$g" =~ ^[0-9]+$ ]] || return 2
  return 0
}

# _ticket_tmp_named_dir: the named-owner rule for the directory. Prints the
# directory and returns 0, or one stderr line and 1. Setting names only.
_ticket_tmp_named_dir() {
  local d="${TICKET_TMP_DIR:-}" og m
  if [ -z "$d" ]; then
    echo "ticket-tmp: TICKET_TMP_DIR must be set when TICKET_TMP_OWNER_UID and TICKET_TMP_GROUP_GID are set" >&2
    return 1
  fi
  if [ -L "$d" ] || [ ! -d "$d" ]; then
    echo "ticket-tmp: refusing scratch dir $d (missing, a symlink or not a directory; it is not created when TICKET_TMP_OWNER_UID is set)" >&2
    return 1
  fi
  og=$(_ticket_tmp_owner_group "$d")
  m=$(_ticket_tmp_mode "$d")
  if [ "$og" != "$((10#$TICKET_TMP_OWNER_UID)) $((10#$TICKET_TMP_GROUP_GID))" ] || [ "$m" != "3770" ]; then
    echo "ticket-tmp: refusing scratch dir $d (must have the owner TICKET_TMP_OWNER_UID names, the group TICKET_TMP_GROUP_GID names and mode 3770)" >&2
    return 1
  fi
  printf '%s\n' "$d"
}

ticket_tmp_peek() {
  local d="${TICKET_TMP_DIR:-/tmp/ticket-auto-${EUID}}" rc=0
  TICKET_TMP_RESOLVED=""
  _ticket_tmp_named || rc=$?
  if [ "$rc" -ne 1 ]; then
    # Named owner and group: the full check (it forks stat; hooks in such a
    # deployment pay that once per call).
    [ "$rc" -eq 0 ] || return 1
    d=$(_ticket_tmp_named_dir 2>/dev/null) || return 1
    TICKET_TMP_RESOLVED="$d"
    return 0
  fi
  [ -d "$d" ] && [ ! -L "$d" ] && [ -O "$d" ] || return 1
  TICKET_TMP_RESOLVED="$d"
}

ticket_tmp_dir() {
  local d m uid="$EUID" rc=0
  _ticket_tmp_named || rc=$?
  if [ "$rc" -eq 2 ]; then
    echo "ticket-tmp: TICKET_TMP_OWNER_UID and TICKET_TMP_GROUP_GID must both be set, as numbers, or both unset" >&2
    return 1
  fi
  if [ "$rc" -eq 0 ]; then
    _ticket_tmp_named_dir
    return $?
  fi
  d="${TICKET_TMP_DIR:-/tmp/ticket-auto-${uid}}"
  if [ ! -e "$d" ] && [ ! -L "$d" ]; then
    # mkdir -m sets the mode exactly, whatever the umask. Losing a race to a
    # concurrent mkdir is fine: the checks below judge whoever won.
    mkdir -m 700 -- "$d" 2>/dev/null || true
  fi
  if [ -L "$d" ] || [ ! -d "$d" ] || [ ! -O "$d" ]; then
    echo "ticket-tmp: refusing scratch dir $d (symlink, not a directory, or not owned by uid $uid)" >&2
    return 1
  fi
  m=$(_ticket_tmp_mode "$d")
  case "$m" in
  '' | *[!0-7]*)
    echo "ticket-tmp: refusing scratch dir $d (cannot read its mode)" >&2
    return 1
    ;;
  esac
  if (((8#$m & 8#077) != 0)); then
    echo "ticket-tmp: refusing scratch dir $d (mode $m, must be 700)" >&2
    return 1
  fi
  printf '%s\n' "$d"
}

ticket_tmp_path() {
  local tid="${1:-}" name="${2:-}" d
  if ! ticket_tmp_valid_id "$tid"; then
    echo "ticket-tmp: invalid ticket id '$tid'" >&2
    return 1
  fi
  d=$(ticket_tmp_dir) || return 1
  printf '%s/ticket-auto-%s-%s\n' "$d" "$tid" "$name"
}

ticket_tmp_trusted() {
  local f="${1:-}" m og
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  if [ ! -O "$f" ]; then
    # Not the caller's: accepted only as the named owner's file.
    _ticket_tmp_named || return 1
    og=$(_ticket_tmp_owner_group "$f")
    [ "${og%% *}" = "$((10#$TICKET_TMP_OWNER_UID))" ] || return 1
  fi
  m=$(_ticket_tmp_mode "$f")
  case "$m" in '' | *[!0-7]*) return 1 ;; esac
  (((8#$m & 8#022) == 0))
}

# ticket_tmp_file_mode: the mode of a scratch file the caller writes for
# others to read. 600 as before; 640 with the named owner and group, where
# the reader is the other user of the pair.
ticket_tmp_file_mode() {
  if _ticket_tmp_named; then
    printf '640\n'
  else
    printf '600\n'
  fi
}

# ticket_tmp_control_log <file>: 0 when the file is the pipeline log that
# the named owner (control) created for a ticket, as a worker meets it in a
# two-user deployment: a regular file, not a symlink, owned by exactly the
# uid TICKET_TMP_OWNER_UID names, with exactly the group TICKET_TMP_GROUP_GID
# names, exactly one link, writable by the group, and with no other-write,
# set-user-id, set-group-id or execute bit. The rule of fleetd's own append
# (worker_file._control_log_reason). 1 for anything else, and always 1 when
# the two settings are not both set as numbers: nothing changes then.
# That the named owner owns the log says nothing about who wrote a line.
ticket_tmp_control_log() {
  local f="${1:-}" og m links
  _ticket_tmp_named || return 1
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  og=$(_ticket_tmp_owner_group "$f")
  [ "$og" = "$((10#$TICKET_TMP_OWNER_UID)) $((10#$TICKET_TMP_GROUP_GID))" ] || return 1
  links=$(stat -c %h "$f" 2>/dev/null || stat -f %l "$f" 2>/dev/null)
  [ "$links" = "1" ] || return 1
  m=$(_ticket_tmp_mode "$f")
  case "$m" in '' | *[!0-7]*) return 1 ;; esac
  (((8#$m & 8#020) != 0 && (8#$m & 8#6113) == 0))
}

# ticket_tmp_own_shared_log FILE: 0 only under the named rule, for a log the
# caller itself made in a two-user deployment, where every worker process
# runs with umask 002: the caller's own regular file, not a link, one link,
# in the named group, with no other-write, set-id or execute bit. Group
# write is allowed: the group is the pair of users of the deployment.
ticket_tmp_own_shared_log() {
  local f="${1:-}" og m links
  _ticket_tmp_named || return 1
  [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] || return 1
  og=$(_ticket_tmp_owner_group "$f")
  [ "${og##* }" = "$((10#$TICKET_TMP_GROUP_GID))" ] || return 1
  links=$(stat -c %h "$f" 2>/dev/null || stat -f %l "$f" 2>/dev/null)
  [ "$links" = "1" ] || return 1
  m=$(_ticket_tmp_mode "$f")
  case "$m" in '' | *[!0-7]*) return 1 ;; esac
  (((8#$m & 8#6113) == 0))
}

# ── Text readers (control-trust-audit, slices S4 and S5) ─────────────────────
# A script that fleetd runs as control must not `eval` a producer's output or
# `source` a file a worker can write: both run whatever text is there. These
# two readers take the same lines as data. Nothing they read is executed,
# expanded or globbed. That is "not executed", not "trusted": the values are
# still what the writer chose.

# _ticket_tmp_readonly <NAME> — 0 when the name is read-only. Writing to a
# read-only name ends a `set -e` shell even inside `if`, so the readers ask
# first and never try.
_ticket_tmp_readonly() {
  local _tr_name="$1"
  if [ -n "${!_tr_name+x}" ]; then
    [[ "${!_tr_name@a}" == *r* ]]
    return
  fi
  [[ "$(declare -p "$_tr_name" 2>/dev/null)" == "declare -"*r*" $_tr_name" ]]
}

# kv_read [-x] <NAME>... — read `NAME=value` lines from standard input.
#   - Sets only the names listed. Every other line is ignored.
#   - The value is the rest of the line after the first `=`, byte for byte
#     (no quoting rules, no escapes; an empty value is the empty string).
#   - A name that no line carries is left exactly as it was, so the caller
#     sets its own "not read" value first. KV_READ_SEEN is set to the names
#     that were read (each preceded by one space), so absent is not empty.
#   - A listed name that is not a plain shell name, that starts with `_kv_`,
#     or that is KV_READ_SEEN, is never set.
#   - The last line for a name wins, as with `eval`.
#   - -x also exports each name it sets (for a caller whose old `source`
#     exported).
#   - Lines are matched as bytes (the C locale, inside this function only),
#     so a value that is not valid in the caller's locale is read the same.
# Returns 0. The one exception: a listed name that is read-only cannot be
# set; it is left as it was, is not in KV_READ_SEEN, and the result is 1
# after every other line was read. No caller here lists a read-only name;
# one that does must test the result (under `set -e`: `kv_read ... || ...`).
# Safe under `set -u`.
kv_read() {
  local _kv_export=0 _kv_line="" _kv_name="" _kv_want="" _kv_rc=0
  local LC_ALL=C
  KV_READ_SEEN=""
  if [ "${1:-}" = "-x" ]; then
    _kv_export=1
    shift
  fi
  while IFS= read -r _kv_line || [ -n "$_kv_line" ]; do
    case "$_kv_line" in
    *=*) ;;
    *) continue ;;
    esac
    _kv_name="${_kv_line%%=*}"
    case "$_kv_name" in
    "" | _kv_* | KV_READ_SEEN | [0-9]* | *[!A-Za-z0-9_]*) continue ;;
    esac
    for _kv_want in "$@"; do
      if [ "$_kv_want" = "$_kv_name" ]; then
        if _ticket_tmp_readonly "$_kv_name"; then
          _kv_rc=1
          break
        fi
        printf -v "$_kv_name" '%s' "${_kv_line#*=}"
        if [ "$_kv_export" = 1 ]; then
          export "${_kv_name?}"
        fi
        case " $KV_READ_SEEN " in
        *" $_kv_name "*) ;;
        *) KV_READ_SEEN="$KV_READ_SEEN $_kv_name" ;;
        esac
        break
      fi
    done
  done
  return "$_kv_rc"
}

# _ticket_env_unquote <text> — undo spawn-helper.sh's _spawn_env_quote: a
# backslash before one of \ " $ ` is dropped, every other character stays.
# One pass, left to right: the rule of fleetd's phase_dispatch._parse_env_file.
# Sets _TICKET_ENV_VALUE.
_ticket_env_unquote() {
  local _v="$1" _out="" _rest=""
  while [[ "$_v" == *\\* ]]; do
    _out+="${_v%%\\*}"
    _rest="${_v#*\\}"
    case "${_rest:0:1}" in
    \\ | \" | \$ | \`)
      _out+="${_rest:0:1}"
      _v="${_rest:1}"
      ;;
    *)
      _out+="\\"
      _v="$_rest"
      ;;
    esac
  done
  _TICKET_ENV_VALUE="$_out$_v"
}

# ticket_env_read <file> <NAME>... — read a ticket env file as text.
#   - A line counts only in the one shape spawn_write_env writes:
#     `export NAME="value"` (blanks allowed after the closing quote). Every
#     other line (a comment, a bare assignment, a command) is ignored and
#     never run.
#   - Each listed name found is set and exported, as `source` did. An empty
#     value (`export NAME=""`) sets the name to empty; a name with no line is
#     left as the process had it. TICKET_ENV_SEEN holds the names read.
#   - The last line for a name wins, as with `source`.
#   - <file> is read only when it is a regular file; the caller decides
#     whether it is trusted (ticket_tmp_trusted) before it calls.
#   - Lines are matched as bytes (the C locale, inside this function only):
#     a value that is not valid UTF-8 is read the same in every locale, as
#     `source` read it.
#   - A line that assigns a listed name in any other shape (`NAME=value`
#     with no `export`, no quotes, single quotes, or a value that runs over
#     the line end), or a listed name that is read-only in this shell, is
#     not read and makes the result 2: the file says
#     something about that name which this reader does not take, so the
#     caller must not go on as if the name were absent.
# Returns 0 when the file was read (also when it held none of the names),
# 1 when it is not a readable regular file, 2 when a listed name is assigned
# in a shape that is not read (the well-formed lines are still set).
ticket_env_read() {
  local _te_file="${1:-}" _te_line="" _te_name="" _te_want="" _te_bad=0
  local LC_ALL=C
  local _te_re='^export[[:space:]]+([A-Za-z_][A-Za-z0-9_]*)="(.*)"[[:space:]]*$'
  local _te_loose='^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)='
  TICKET_ENV_SEEN=""
  [ "$#" -lt 1 ] || shift
  [ -n "$_te_file" ] && [ -f "$_te_file" ] && [ -r "$_te_file" ] || return 1
  while IFS= read -r _te_line || [ -n "$_te_line" ]; do
    if ! [[ "$_te_line" =~ $_te_re ]]; then
      if [[ "$_te_line" =~ $_te_loose ]]; then
        for _te_want in "$@"; do
          [ "$_te_want" != "${BASH_REMATCH[2]}" ] || _te_bad=1
        done
      fi
      continue
    fi
    _te_name="${BASH_REMATCH[1]}"
    case "$_te_name" in
    _te_* | _TICKET_ENV_VALUE | TICKET_ENV_SEEN | BASH_REMATCH) continue ;;
    esac
    for _te_want in "$@"; do
      if [ "$_te_want" = "$_te_name" ]; then
        _ticket_env_unquote "${BASH_REMATCH[2]}"
        if _ticket_tmp_readonly "$_te_name"; then
          _te_bad=1
          break
        fi
        printf -v "$_te_name" '%s' "$_TICKET_ENV_VALUE"
        export "${_te_name?}"
        case " $TICKET_ENV_SEEN " in
        *" $_te_name "*) ;;
        *) TICKET_ENV_SEEN="$TICKET_ENV_SEEN $_te_name" ;;
        esac
        break
      fi
    done
  done <"$_te_file"
  unset _TICKET_ENV_VALUE
  [ "$_te_bad" = 0 ] || return 2
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  if [ "$#" -ge 2 ]; then
    ticket_tmp_path "$1" "$2"
  else
    ticket_tmp_dir
  fi
  exit $?
fi
