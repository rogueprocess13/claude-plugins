#!/usr/bin/env bash
# start-point.sh — where a person last started this ticket, as fleetd told
# its worker (dispatch-faults-everywhere, slice R3). The router's loop
# counters (detect-resume.sh) and the verify attempt count
# (verify-checkpoint.sh) count only the log lines after that point.
#
# fleetd sets FLEET_START_POINT=<tid>:<generation>:<line>:<epoch> per spawn
# when it took a person's queue entry: <line> is the number of whole lines
# the ticket's log had at that moment, <epoch> the start's number, and
# fleetd wrote the audit line `META|ticket-start|info|by=person epoch=<epoch>
# from-line=<line>` into the log right after. Until fleetd sets the name,
# nothing here changes a count.
#
# Functions (sourceable; no set -e leak; never fail a caller):
#   start_point_line <tid> <log>   prints <line> when every rule below holds,
#       else 0.
#   start_point_verify_reset <log> <ctl> <line>   the VERIFY_ATTEMPTS reset
#       point once a start point is honoured: prints the reset line, or -1
#       for "no reset point counts". <ctl> is the name to read
#       <log>.verify-ctl by (/dev/null when there is none).
#
# The rule. fleetd mirrors it as fleetd/start_book.py `row_ok`, and both run
# over one case table, lib/tests/fixtures/start-point/rows.tsv (R1's parity
# test reads it too). A value counts only when all of these hold, in order:
#
#   1  FLEET_START_POINT is set.
#   2  FLEET_WORKER_PID is set: this is a fleetd worker. A hand run gets 0.
#   3  No deployment file says managed (`wz_managed`; a file that cannot be
#      judged counts as managed). A managed fleetd keeps starts in its ledger
#      and never sets the name.
#   4  The value has the form <tid>:<generation>:<line>:<epoch>, with
#      nothing before or after it (a trailing CR or blank refuses it).
#      <tid> has no colon. <generation> is `0` or a plain positive integer
#      of at most 18 digits; <line> and <epoch> are plain positive integers
#      of at most 9 digits. Plain: digits only, no sign, no leading zero.
#   5  <tid> is the ticket being counted.
#   6  <generation> equals FLEET_GENERATION, the worker's own.
#   7  <line> is not more than the log's whole lines (lines that end in a
#      newline; blank lines count, a torn last line does not). A shorter log
#      was replaced: then all of it counts.
#   8  <epoch> is not more than the cap, VERIFY_RESET_MAX (default 2; not
#      digits only: 2; more than 9 digits: 999999999, which no epoch or count
#      reaches).
#   9  The first `META|ticket-start` line after <line> (a whole line, any
#      status) has status `info` and a message whose space-separated words
#      include `from-line=<line>` and `epoch=<epoch>`. A trailing CR is
#      ignored.
#  10  The whole lines 1..<line> hold fewer `META|ticket-start` lines than
#      the cap: this start is at most the cap-th. The count comes from the
#      log, not from fleetd's file.
#
# Rules 1 to 6 are the bash side's own (the environment); rules 7 to 10 are
# the row rule both sides share.
#
# Lines, in both rules here. A line is a whole line: the text before a
# newline. Blank lines count; a torn last line (no newline) is not read at
# all. One trailing CR of a log line is removed before the line is split on
# `|`, so CRLF and LF logs read the same. Line numbers count from 1.
#
# The shared reset budget (VERIFY_ATTEMPTS only). Once a start point is
# honoured, the reset points are: each `reset|<n>` line of <log>.verify-ctl
# (point <n>; <n> is `0` or a plain positive integer of at most 9 digits,
# and the line is taken as it is, CR included, as verify-checkpoint.sh takes
# it; any other line is no point), the start point itself (point <line>), and every other
# `META|ticket-start` line of the log (point: its own line number minus 1).
# They are taken in order of point, a `reset|` line first on a tie, and only
# the first VERIFY_RESET_MAX of them count. The reset line is the largest
# point among those that count, of a `reset|` line or the start point (an
# audit line only uses up the budget: it is not a reset by itself). With no
# start point verify-checkpoint.sh keeps its rule from before (at most
# VERIFY_RESET_MAX `reset|` lines, in file order, and its looser grammar:
# `reset|<digits>`, leading zeros allowed, compared as an awk number), so
# nothing changes while the name is unset.
#
# Trust. The value is worker-settable (a worker can export it in its own
# commands), and so is the cap: VERIFY_RESET_MAX is read from the worker's
# own environment, as verify-checkpoint.sh reads it today. fleetd's own
# counters ignore both. Rules 5, 6, 9 and 10 bind the value to an audit line
# in the log, so a forgery needs a log write as well:
#   - VERIFY_ATTEMPTS: at most the cap of reset points count, the same bound
#     the `.verify-ctl` resets have today, so a worker gets no more resets;
#   - ITERATION, PR_FEEDBACK_CYCLE, RECONCILE_CYCLE: a worker can reset them
#     by appending one audit line to its log and setting the two names.
#     Nothing reset them before, but a worker can already delete its own
#     log lines, which resets them too: no worse than today.
# Forged audit lines can use up the budget: that fails closed and hurts only
# the worker's own ticket.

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
    wz_managed() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# _sp_cap — VERIFY_RESET_MAX as verify-checkpoint.sh reads it.
_sp_cap() {
  local m="${VERIFY_RESET_MAX:-2}"
  case "$m" in '' | *[!0-9]*) m=2 ;; esac
  # No error text for a huge number; no epoch or count reaches this.
  [ "${#m}" -le 9 ] || m=999999999
  printf '%s' "$m"
}

# The row rule (7 to 10) over a log view: prints `ok` or `no`.
# shellcheck disable=SC2016
_SP_ROW_AWK='
  FNR > whole { exit }
  { sub(/\r$/, "") }
  $2 == "META" && $3 == "ticket-start" {
    if (FNR <= at) { prior++; next }
    if (!seen) { seen = 1; good = ($4 == "info" && names_point()) }
  }
  function names_point(   msg, i, n, w, fl, fe) {
    msg = $5
    for (i = 6; i <= NF; i++) msg = msg "|" $i
    n = split(msg, w, " ")
    for (i = 1; i <= n; i++) {
      if (w[i] == "from-line=" at) fl = 1
      if (w[i] == "epoch=" ep) fe = 1
    }
    return fl && fe
  }
  END { print ((seen && good && prior + 0 < cap + 0) ? "ok" : "no") }
'

start_point_line() {
  local tid="${1:-}" log="${2:-}" v="${FLEET_START_POINT:-}" cap whole ok
  local re='^([^:]+):(0|[1-9][0-9]{0,17}):([1-9][0-9]{0,8}):([1-9][0-9]{0,8})$'
  if [ -z "$v" ] || [ -z "${FLEET_WORKER_PID:-}" ] || wz_managed ||
    ! [[ "$v" =~ $re ]] || [ -z "$tid" ] || [ "${BASH_REMATCH[1]}" != "$tid" ] ||
    [ "${BASH_REMATCH[2]}" != "${FLEET_GENERATION:-}" ]; then
    echo 0
    return 0
  fi
  local line="${BASH_REMATCH[3]}" epoch="${BASH_REMATCH[4]}"
  cap=$(_sp_cap)
  if [ "$epoch" -gt "$cap" ] || [ -z "$log" ] || ! wz_view "$log" ||
    ! [ -f "$_WZ_PATH" ]; then
    echo 0
    return 0
  fi
  whole=$(wc -l <"$_WZ_PATH" 2>/dev/null | tr -d ' ') || whole=0
  [[ "$whole" =~ ^[0-9]+$ ]] || whole=0
  if [ "$line" -gt "$whole" ]; then
    echo 0
    return 0
  fi
  ok=$(awk -F'|' -v at="$line" -v ep="$epoch" -v cap="$cap" -v whole="$whole" \
    "$_SP_ROW_AWK" "$_WZ_PATH" 2>/dev/null) || ok=no
  if [ "$ok" = ok ]; then echo "$line"; else echo 0; fi
  return 0
}

start_point_verify_reset() {
  local log="${1:-}" ctl="${2:-/dev/null}" sp="${3:-0}" cap whole
  case "$sp" in '' | *[!0-9]* | 0)
    echo -1
    return 0
    ;;
  esac
  if [ -z "$log" ] || ! wz_view "$log" || ! [ -f "$_WZ_PATH" ]; then
    echo -1
    return 0
  fi
  cap=$(_sp_cap)
  whole=$(wc -l <"$_WZ_PATH" 2>/dev/null | tr -d ' ') || whole=0
  [[ "$whole" =~ ^[0-9]+$ ]] || whole=0
  awk -F'|' -v ctlf="$ctl" -v sp="$sp" -v cap="$cap" -v whole="$whole" '
    FILENAME == ctlf {
      if ($1 == "reset" && $2 ~ /^(0|[1-9][0-9]*)$/ && length($2) <= 9) { n++; pos[n] = $2 + 0; kind[n] = 0 }
      next
    }
    FNR > whole { exit }
    { sub(/\r$/, "") }
    $2 == "META" && $3 == "ticket-start" {
      if (FNR > sp + 0 && !own) { own = 1; next }
      n++; pos[n] = FNR - 1; kind[n] = 1
    }
    END {
      n++; pos[n] = sp + 0; kind[n] = 2
      best = -1
      for (k = 0; k < cap + 0; k++) {
        pick = 0
        for (i = 1; i <= n; i++) {
          if (i in used) continue
          if (!pick || pos[i] < pos[pick] || (pos[i] == pos[pick] && kind[i] == 0 && kind[pick] != 0)) pick = i
        }
        if (!pick) break
        used[pick] = 1
        if (kind[pick] != 1 && pos[pick] > best) best = pos[pick]
      }
      print best
    }
  ' "$ctl" "$_WZ_PATH" 2>/dev/null || echo -1
  return 0
}
