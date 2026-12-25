#!/usr/bin/env bash
# worker-zone.sh — how a script that control runs writes, locks and opens a
# file in a worker's folder (two-user-split, slice P3b).
#
# bash opens a file by its path and follows a link at every component. In a
# two-user deployment a worker owns the folder, so a link it plants there
# would choose which of control's files a script changes. These functions
# then go through fleetd's hardened reader and writer
# (fleet-controller/fleetd/zone_io.py, one process per call).
#
# With no deployment file each function is the plain command it replaces:
# same bytes, same exit code, no process added.
#
#   wz_on                  0 in a two-user deployment, for control's process
#   wz_append FILE TEXT    TEXT and a newline to the end of FILE
#   wz_append_own FILE TEXT  the same, for a file only control writes
#   wz_put FILE TEXT       TEXT and a newline replace FILE, by rename
#   wz_new FILE TEXT       TEXT and a newline to FILE when nothing is there
#   wz_stop FILE           `touch FILE`, for a stop file
#   wz_ensure FILE         `touch FILE`
#   wz_mkdir DIR           `mkdir -p DIR`
#   wz_rm FILE...          `rm -f FILE...`
#   wz_copy SOURCE FILE    `cp -f SOURCE FILE`
#   wz_open read|lock FILE set _WZ_PATH to a name that opens FILE itself:
#                          FILE, or the checked file. `wz_close` after use
#   wz_view FILE           the same for reading, with no close: _WZ_PATH is a
#                          name to read FILE by. rc 1 when FILE is refused
#                          (see below)
#   wz_view_scan FILE...   open many files in one process; `wz_view` answers
#                          from that until `wz_view_end`
#   wz_spawner ARGUMENT... fleet-controller's bin/spawner-run, found beside
#                          the tool; 127 when it is not found, as from a
#                          shell. In a two-user deployment only
#   wz_managed             0 when only fleetd's ledger holds a person's
#                          decisions: the file says `managed`, or it is there
#                          and cannot be trusted or is not valid as a whole
#   wz_control_uid         prints control's user id from a trusted file; rc 1
#                          when there is none
#
# Who asks. The deployment file says which user the worker is. The worker's
# own process (its user id is `worker_uid`) uses the plain commands: the
# files are its own. That is taken only from a file that root owns, that
# nobody else can write, and that holds the name `worker_uid` once. Every
# other process in a two-user deployment is control's. It is refused, never
# served plainly, when the tool cannot be found or the file cannot be read.
#
# fleetd names the tool to its helpers (FLEET_ZONE_TOOL). A script a person
# starts finds it beside this file or through the install record.
#
# Edit the pipeline's copy, then copy it to fleet-controller/lib
# (scripts/tests/test-shared-copies.sh). Sourceable; sets no shell option.

# Set here and nowhere else, on every load: never taken from the environment.
_WZ_DEPLOYMENT=/etc/fleet-controller/deployment.json
_WZ_ROOT_UID=0
_WZ_TOP=/ # the last folder above it that is looked at
_WZ_MODE=""
_WZ_TOOL=""
_WZ_PATH=""
_WZ_FD=""
_WZ_GOT=""
_WZ_SCAN_FD=""
unset _WZ_VIEWS
declare -gA _WZ_VIEWS
_WZ_VIEWS=()
# What an open scan put into _WZ_VIEWS, and the descriptors it opened.
_WZ_SCAN_KEYS=()
_WZ_SCAN_OWN=()
_WZ_SCAN_REST=()
_WZ_ROOM=""
# zsh has no BASH_SOURCE; there `$0` is the file being sourced.
_WZ_LIB="${BASH_SOURCE[0]:-$0}"
case "$_WZ_LIB" in */*) _WZ_LIB="${_WZ_LIB%/*}" ;; *) _WZ_LIB=. ;; esac

# _wz_judge — set _WZ_MODE to `plain` or `zone`. Runs with a file present.
_wz_judge() {
  local text="" uid="" rest=""
  _WZ_MODE=zone
  # Either answer `plain` is the word of a file only root can write.
  [[ "$(stat -c '%u %A' -- "$_WZ_DEPLOYMENT" 2>/dev/null)" =~ ^${_WZ_ROOT_UID}\ -....-..-.$ ]] || return 0
  # Not `$(<file)`: with errexit that ends the shell for an unreadable file.
  { IFS= read -r -d '' text <"$_WZ_DEPLOYMENT"; } 2>/dev/null || :
  if [[ "$text" =~ \"worker_uid\"[[:space:]]*:[[:space:]]*([0-9]+) ]]; then
    # zsh puts the group in `match`, counted from 1.
    uid="${BASH_REMATCH[1]:-${match[1]:-}}"
    # The name twice: no one value is the file's.
    rest="${text#*\"worker_uid\"}"
    [[ "$rest" != *\"worker_uid\"* ]] || uid=""
  fi
  if [ -n "$uid" ] && [ "$uid" = "$EUID" ]; then
    _WZ_MODE=plain
  elif [[ "$text" =~ \"two_user\"[[:space:]]*:[[:space:]]*false ]]; then
    # One user.
    _WZ_MODE=plain
  fi
  return 0
}

wz_on() {
  if [ -z "$_WZ_MODE" ]; then
    if [ -e "$_WZ_DEPLOYMENT" ] || [ -L "$_WZ_DEPLOYMENT" ]; then
      _wz_judge
    else
      _WZ_MODE=plain
    fi
  fi
  [ "$_WZ_MODE" = zone ]
}

# _wz_deployment — the deployment file by the same rule as
# `fleetd/assurance.py`, which fleetd itself starts by: prints `<managed>
# <control's user id, or ->`. rc 1 when that rule would call the file bad, or
# when it cannot be judged here (no jq): a regular file that only root can
# write, in folders that only root can write, with the whole text valid.
# fleetd/tests/test_assurance.py runs one table of files through both.
_wz_deployment() {
  local at="${_WZ_DEPLOYMENT%/*}"
  [[ "$(stat -c '%u %A' -- "$_WZ_DEPLOYMENT" 2>/dev/null)" =~ ^${_WZ_ROOT_UID}\ -....-..-.$ ]] || return 1
  while :; do
    [[ "$(stat -c '%u %A' -- "${at:-/}" 2>/dev/null)" =~ ^${_WZ_ROOT_UID}\ d....-..-.$ ]] || return 1
    [ "${at:-/}" != "$_WZ_TOP" ] || break
    at="${at%/*}"
  done
  # `$bare` is the text without its strings: jq takes number forms, names and
  # control characters that Python refuses, so those are looked for there.
  jq -Rsr '
    def int: type == "number" and . <= 2147483648;
    def path: type == "string" and startswith("/") and length <= 4096
      and (explode | index(0)) == null;
    def list(check): type == "array" and length <= 256 and all(.[]; check);
    . as $raw
    | gsub("\"([^\"\\\\\u0000-\u001f]|\\\\.)*\""; "\"") as $bare
    | if ($raw | utf8bytelength) <= 65536
        and ($raw | contains("�") | not)
        and ($bare | test("\\A([]\\[{}:,\" \\t\\r\\n]|true|false|0|[1-9][0-9]*)*\\z"))
        and ($bare | test("[0-9][0-9]*[ \\t\\r\\n]+[0-9]|(^|[^0-9])0[0-9]") | not)
      then $raw | fromjson else empty end
    | select(type == "object"
        and all(to_entries[]; .key as $k | .value |
          if ["version", "worker_uid", "control_uid", "workspace_gid"] | index($k) then int
          elif ["two_user", "managed"] | index($k) then type == "boolean"
          elif ["spawner_socket", "probe", "capture_dir"] | index($k) then path
          elif ["control_paths", "secret_paths", "sockets"] | index($k) then list(path)
          elif $k == "control_path" then list(path and (contains(":") | not))
          elif $k == "worker_gids" then list(int)
          elif $k == "control_ports" then list(int and . != 0 and . < 65536)
          elif $k == "dashboard_auth" then . == "required"
          else false end)
        and .version == 1 and has("two_user") and has("managed")
        and (.two_user or (.managed | not))
        and ((.two_user | not) or (has("worker_uid") and has("control_uid"))))
    | "\(.managed) \(.control_uid // "-")"
  ' -- "$_WZ_DEPLOYMENT" 2>/dev/null | grep .
}

# Not managed only when the whole file is valid and says so. No environment
# variable is asked: a worker can set those. Not kept between calls, so
# nothing a caller's shell holds can stand in for the answer.
wz_managed() {
  local said
  [ -e "$_WZ_DEPLOYMENT" ] || [ -L "$_WZ_DEPLOYMENT" ] || return 1
  said="$(_wz_deployment)" || return 0
  [ "${said%% *}" != false ]
}

wz_control_uid() {
  local said
  said="$(_wz_deployment)" && [ "${said#* }" != - ] || return 1
  printf '%s\n' "${said#* }"
}

# _wz_tool — set _WZ_TOOL; rc 1 and one line when there is none.
_wz_tool() {
  local try root
  [ -z "$_WZ_TOOL" ] || return 0
  for try in "${FLEET_ZONE_TOOL:-}" "$_WZ_LIB/../fleetd/zone_io.py" \
    "$_WZ_LIB/../../fleet-controller/fleetd/zone_io.py"; do
    if [ -n "$try" ] && [ -f "$try" ]; then
      _WZ_TOOL="$try"
      return 0
    fi
  done
  if [ -f "$_WZ_LIB/plugin-root.sh" ]; then
    # shellcheck source=plugin-root.sh
    root=$(source "$_WZ_LIB/plugin-root.sh" && plugin_root fleet-controller) 2>/dev/null || root=""
    if [ -n "$root" ] && [ -f "$root/fleetd/zone_io.py" ]; then
      _WZ_TOOL="$root/fleetd/zone_io.py"
      return 0
    fi
  fi
  echo "worker-zone: two-user deployment and fleetd/zone_io.py not found; nothing is written" >&2
  return 1
}

_wz_run() {
  _wz_tool || return 1
  python3 -I "$_WZ_TOOL" "$@"
}

wz_spawner() {
  local run
  _wz_tool || return 127
  run="${_WZ_TOOL%/*}/../bin/spawner-run"
  if [ ! -f "$run" ]; then
    echo "worker-zone: two-user deployment and fleet-controller's bin/spawner-run not found; nothing was run" >&2
    return 127
  fi
  python3 -I "$run" "$@"
}

wz_append() {
  if wz_on; then
    printf '%s\n' "$2" | _wz_run append "$1"
  else
    printf '%s\n' "$2" >>"$1"
  fi
}

wz_append_own() {
  if wz_on; then
    printf '%s\n' "$2" | _wz_run append-own "$1"
  else
    printf '%s\n' "$2" >>"$1"
  fi
}

wz_put() {
  local tmp rc=0
  if wz_on; then
    printf '%s\n' "$2" | _wz_run put "$1"
    return
  fi
  tmp="$1.tmp.$$"
  { printf '%s\n' "$2" >"$tmp" && mv -f "$tmp" "$1"; } || rc=$?
  [ "$rc" -eq 0 ] || rm -f "$tmp"
  return "$rc"
}

wz_new() {
  if wz_on; then
    printf '%s\n' "$2" | _wz_run new "$1"
  else
    (set -o noclobber && printf '%s\n' "$2" >"$1")
  fi
}

# zone form only: the callers keep their own plain form.
wz_put_stdin() { _wz_run put "$@"; }

# A stop file says one thing by being there. In a two-user deployment it is
# only created, never in a folder that is not there (no worker has started).
wz_stop() {
  if wz_on; then
    if [ -d "${1%/*}" ]; then
      wz_new "$1" "" || true
    fi
  else
    touch "$1"
  fi
}

wz_ensure() {
  if wz_on; then _wz_run ensure "$1"; else touch "$1"; fi
}

wz_mkdir() {
  if wz_on; then
    # What is there is checked by the write that follows.
    [ -d "$1" ] || _wz_run mkdir "$1"
  else
    mkdir -p "$1"
  fi
}

wz_rm() {
  if wz_on; then _wz_run remove "$@" </dev/null; else rm -f "$@"; fi
}

wz_copy() {
  if wz_on; then _wz_run copy "$1" "$2"; else cp -f "$1" "$2"; fi
}

# _wz_take read|lock FILE — _WZ_GOT is a new descriptor of this shell that
# has the checked file; "" and rc 1 when it is refused, 2 when the tool says
# that a FILE to read is not there.
_wz_take() {
  local line="" pipe="" fd=""
  _WZ_GOT=""
  _wz_tool || return 1
  exec {pipe}< <(exec python3 -I "$_WZ_TOOL" hold "$1" "$2")
  IFS= read -r line <&"$pipe" || line=""
  case "$line" in
  /proc/[0-9]*/fd/[0-9]*)
    if [ "$1" = lock ]; then
      { exec {fd}>>"$line"; } 2>/dev/null || fd=""
    else
      { exec {fd}<"$line"; } 2>/dev/null || fd=""
    fi
    ;;
  esac
  exec {pipe}<&-
  _WZ_GOT="$fd"
  [ "$line" != absent ] || return 2
  if [ -z "$fd" ]; then
    case "$line" in
    /proc/*) echo "worker-zone: no descriptor left for a checked file (ulimit -n $(ulimit -n)): $2" >&2 ;;
    esac
    return 1
  fi
  # The files of `wz_view` stay open, and a name is never given to a second
  # file. A shell that keeps many raises its own limit once, to the hard one.
  if [ -z "$_WZ_ROOM" ] && [ "$fd" -ge 64 ]; then
    _WZ_ROOM=raised
    ulimit -Sn "$(ulimit -Hn)" 2>/dev/null || :
  fi
}

# _wz_gone FILE — 0 when this shell can prove, with no process, that nothing
# is at FILE: every folder above it that is there is a real one this user may
# read and search. `-e` alone proves nothing: it is also false below a folder
# without permission, a dangling folder link and a loop of links.
_wz_gone() {
  local dir="$1" found=""
  if [ -e "$dir" ] || [ -L "$dir" ]; then return 1; fi
  case "/$dir/" in */../*) return 1 ;; esac
  case "$dir" in /*) ;; *) dir="./$dir" ;; esac
  while :; do
    case "$dir" in */*) dir="${dir%/*}" ;; *) break ;; esac
    [ -n "$dir" ] || return 0
    [ ! -L "$dir" ] || return 1
    if [ -z "$found" ] && [ ! -e "$dir" ]; then continue; fi
    found=1
    [ -d "$dir" ] && [ -r "$dir" ] && [ -x "$dir" ] || return 1
  done
  [ -n "$found" ]
}

# wz_open read|lock FILE — _WZ_PATH is then a name to open, for this shell
# and the programs it starts, until `wz_close`. In a two-user deployment
# this shell holds the checked file on a descriptor of its own and the name
# is that descriptor, so a later swap of the path changes nothing. rc 1 and
# _WZ_PATH a name nothing can open when the file is refused or absent.
wz_open() {
  wz_close
  if ! wz_on; then
    _WZ_PATH="$2"
    return 0
  fi
  _WZ_PATH=/dev/null/refused
  _wz_take "$1" "$2" || return 1
  _WZ_FD="$_WZ_GOT"
  _WZ_PATH="/proc/self/fd/$_WZ_FD"
}

wz_close() {
  if [ -n "$_WZ_FD" ]; then
    exec {_WZ_FD}>&-
    _WZ_FD=""
  fi
  _WZ_PATH=""
}

# wz_view FILE — _WZ_PATH is then a name to read FILE by. Copy it: the next
# call sets it again. The name stays good for the life of this shell and its
# subshells, so one call at the start serves every read of a script; the
# process is started once per shell and file. The exception is a name taken
# while a `wz_view_scan` is open: it is dead after `wz_view_end`. Ask for the
# file again then.
#
#   rc 0  read it. Also for a FILE that is not there: the read fails then,
#         as it does with the plain name
#   rc 1  refused, two-user deployment only: a link at the name or above it,
#         a FIFO, a folder, a file this process may not read, a folder above
#         it that it may not search. _WZ_PATH is a name nothing can open.
#         This is "cannot read", never "empty" and never "not there"
#
# Before a held file is used again, the path must still lead to it (a shell
# test, no process). When it does not, the path is opened anew. A name this
# function gave can be given to it again: a function that takes a file calls
# it whether its caller did or not.
wz_view() {
  local held="" rc=0
  if ! wz_on; then
    _WZ_PATH="$1"
    return 0
  fi
  # Two names nothing can open: given here again, each keeps its answer.
  _WZ_PATH=/dev/null/absent
  case "$1" in '' | /dev/null/absent) return 0 ;; esac
  held="${_WZ_VIEWS[$1]:-}"
  if [ "$held" = refused ] || [ "$1" = /dev/null/refused ]; then
    _WZ_PATH=/dev/null/refused
    return 1
  fi
  if [ -n "$held" ] && [ "$1" -ef "$held" ]; then
    _WZ_PATH="$held"
    return 0
  fi
  ! _wz_gone "$1" || return 0
  _wz_take read "$1" || rc=$?
  [ "$rc" -ne 2 ] || return 0
  if [ "$rc" -ne 0 ]; then
    _WZ_PATH=/dev/null/refused
    return 1
  fi
  held="/proc/self/fd/$_WZ_GOT"
  if [ -n "$_WZ_SCAN_FD" ]; then
    _WZ_SCAN_KEYS+=("$1" "$held")
    _WZ_SCAN_OWN+=("$_WZ_GOT")
  fi
  _WZ_VIEWS[$1]="$held"
  _WZ_VIEWS[$held]="$held"
  _WZ_PATH="$held"
}

# wz_view_scan FILE... — for a scan that reads the files of many tickets: one
# process opens all of them and stays until `wz_view_end` (or the end of this
# shell). A refused file is told once and stays refused for the scan. Does
# nothing without a deployment file, and nothing inside another scan.
# `wz_view_end` closes what the scan opened, also a file `wz_view` opened
# meanwhile: no name taken during the scan may be used after it.
#
# One process holds what the limit of open files lets it hold. The names it
# gave back go to one more process each time, so this shell keeps one
# descriptor per process, not one per file.
wz_view_scan() {
  local left="$#"
  wz_on && [ -z "$_WZ_SCAN_FD" ] && [ "$left" -gt 0 ] || return 0
  _wz_tool || return 0
  _wz_scan_open "$@"
  while [ "${#_WZ_SCAN_REST[@]}" -gt 0 ] && [ "${#_WZ_SCAN_REST[@]}" -lt "$left" ]; do
    left="${#_WZ_SCAN_REST[@]}"
    _WZ_SCAN_OWN+=("$_WZ_SCAN_FD")
    _wz_scan_open "${_WZ_SCAN_REST[@]}"
  done
}

_wz_scan_open() {
  local file="" line=""
  _WZ_SCAN_REST=()
  exec {_WZ_SCAN_FD}< <(printf '%s\0' "$@" | python3 -I "$_WZ_TOOL" hold-all)
  for file in "$@"; do
    IFS= read -r line <&"$_WZ_SCAN_FD" || break
    case "$line" in
    later) _WZ_SCAN_REST+=("$file") ;;
    /proc/[0-9]*/fd/[0-9]*)
      _WZ_VIEWS[$file]="$line"
      _WZ_VIEWS[$line]="$line"
      _WZ_SCAN_KEYS+=("$file" "$line")
      ;;
    refused)
      _WZ_VIEWS[$file]=refused
      _WZ_SCAN_KEYS+=("$file")
      ;;
    esac
  done
}

wz_view_end() {
  local item=""
  [ -n "$_WZ_SCAN_FD" ] || return 0
  # Not `unset`: the two shells read a subscript there differently.
  for item in "${_WZ_SCAN_KEYS[@]}"; do _WZ_VIEWS[$item]=""; done
  for item in "${_WZ_SCAN_OWN[@]}"; do exec {item}<&-; done
  _WZ_SCAN_KEYS=()
  _WZ_SCAN_OWN=()
  exec {_WZ_SCAN_FD}<&-
  _WZ_SCAN_FD=""
}
