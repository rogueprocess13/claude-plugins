#!/usr/bin/env bash
# autonomy.sh — the one reader of a ticket's autonomy mode
# (auto-mode-no-complexity-hold, design D1).
#
# The pipeline log records the mode as `ISO|META|autonomy|info|<mode>`. The
# effective mode is the STRICTEST value any such line holds: `manual` is
# strictest, then `semi-auto`, then `auto`. So a later line can tighten a
# ticket and never loosen it: appending `META|autonomy|info|auto` to a log
# that already says `semi-auto` or `manual` changes nothing.
#
# Fail closed: no such line, no log, an unreadable log, a failing awk, or a
# line whose value is not exactly one of the three words (trailing blanks and
# a CR are ignored) all read as `manual`.
#
# Control facts (control-recorded-facts, slice 3): when fleetd runs with
# FLEET_CONTROL_FACTS=true it sets FLEET_CONTROL_FACTS_DIR for its helpers
# and workers, and the effective mode is the stricter of the log's and
# fleetd's own record (CONTROL_MODE, lib/control-facts.sh). The ticket is
# the one the log names (`<TID>-pipeline.log`). Another log name: nothing
# else is read, and the mode is the log's alone (D7's TICKET_ID fallback is
# not taken: auto-merge.sh sources this file, and reading TICKET_ID would
# add a name to its env-file read list). A missing facts file, or a lib synced before control-facts.sh
# existed: the log's alone, plus one stderr line. A control mode can only
# make the result stricter.
#
#   autonomy_effective <log-file>     prints auto|semi-auto|manual; always rc 0
#   autonomy_recorded <log-file>      rc 0 when the log holds at least one
#                                     META|autonomy|info| line, else rc 1
#   autonomy_rank <mode>              prints 0 (auto), 1 (semi-auto) or
#                                     2 (manual and anything else)
#   autonomy_stricter <a> <b>         rc 0 when mode a is stricter than mode b
#
# CLI (for fleetd and other non-bash callers):
#   autonomy.sh effective <log-file>  prints the effective mode; exit 0
#   exit 2 on a usage error
#
# Sourceable: defines functions only, sets no shell options.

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
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

autonomy_rank() {
  case "${1:-}" in
  auto) echo 0 ;;
  semi-auto) echo 1 ;;
  *) echo 2 ;;
  esac
}

autonomy_stricter() {
  [ "$(autonomy_rank "${1:-}")" -gt "$(autonomy_rank "${2:-}")" ]
}

autonomy_recorded() {
  local log="${1:-}"
  [ -n "$log" ] && wz_view "$log" && [ -f "$log" ] && [ -r "$log" ] || return 1
  grep -q '^[^|]*|META|autonomy|info|' "$_WZ_PATH" 2>/dev/null
}

# _autonomy_control_mode <log-file> — sets _AUTONOMY_CONTROL_MODE to
# fleetd's recorded mode for the ticket, or to nothing. Reads no file while
# FLEET_CONTROL_FACTS_DIR is unset. Called in the current shell (not in a
# command substitution), so the one-line notices below are said once per
# shell.
_AUTONOMY_CONTROL_MODE=""
_AUTONOMY_CF_TOLD=""
_autonomy_control_mode() {
  _AUTONOMY_CONTROL_MODE=""
  [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ] || return 0
  # The ticket is the one the log names (<tid>-pipeline.log): no other
  # input, so auto-merge.sh's env-file list needs no new name.
  local log="${1:-}" tid="" base lib
  base="${log##*/}"
  case "$base" in
  *-pipeline.log) tid="${base%-pipeline.log}" ;;
  esac
  [ -n "$tid" ] || return 0
  if ! declare -f control_facts_load >/dev/null 2>&1; then
    lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || lib=""
    if [ -z "$lib" ] || [ ! -f "$lib/control-facts.sh" ]; then
      # A lib synced before control-facts.sh existed: no control mode,
      # said once, so a host on an old copy is visible.
      if [ -z "$_AUTONOMY_CF_TOLD" ]; then
        _AUTONOMY_CF_TOLD=1
        echo "autonomy: FLEET_CONTROL_FACTS_DIR is set but lib/control-facts.sh is not next to autonomy.sh (an older synced lib?); using the log's mode alone" >&2
      fi
      return 0
    fi
    # shellcheck source=control-facts.sh
    source "$lib/control-facts.sh" 2>/dev/null || return 0
  fi
  # The names are local here, so a caller's own CONTROL_* values (gate-check
  # loads them once for its decision) are left as they were.
  # shellcheck disable=SC2086 # the list of names, split on purpose
  local $CONTROL_FACTS_NAMES KV_READ_SEEN
  control_facts_load "$tid" || return 0
  _AUTONOMY_CONTROL_MODE="${CONTROL_MODE:-}"
}

autonomy_effective() {
  local log="${1:-}" mode="" control=""
  if [ -n "$log" ] && wz_view "$log" && [ -f "$log" ] && [ -r "$log" ]; then
    mode=$(awk -F'|' '
      $2 == "META" && $3 == "autonomy" && $4 == "info" {
        seen = 1
        v = $5
        # A pipe in the value makes more fields: never one of the three words.
        for (i = 6; i <= NF; i++) v = v "|" $i
        sub(/[ \t\r]+$/, "", v)
        if (v == "auto") r = 0
        else if (v == "semi-auto") r = 1
        else r = 2
        if (r > worst) worst = r
      }
      END {
        if (!seen || worst == 2) print "manual"
        else if (worst == 1) print "semi-auto"
        else print "auto"
      }
    ' "$_WZ_PATH" 2>/dev/null) || mode=""
  fi
  case "$mode" in
  auto | semi-auto | manual) ;;
  *) mode="manual" ;;
  esac
  if [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ]; then
    _autonomy_control_mode "$log" || true
    control="$_AUTONOMY_CONTROL_MODE"
  fi
  case "$control" in
  auto | semi-auto | manual)
    if autonomy_stricter "$control" "$mode"; then mode="$control"; fi
    ;;
  esac
  printf '%s\n' "$mode"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
  effective)
    if [ $# -ne 2 ]; then
      echo "Usage: autonomy.sh effective <log-file>" >&2
      exit 2
    fi
    autonomy_effective "$2"
    ;;
  *)
    echo "Usage: autonomy.sh effective <log-file>" >&2
    exit 2
    ;;
  esac
fi
