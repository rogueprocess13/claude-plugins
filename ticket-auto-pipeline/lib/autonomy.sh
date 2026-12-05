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
  [ -n "$log" ] && [ -f "$log" ] && [ -r "$log" ] || return 1
  grep -q '^[^|]*|META|autonomy|info|' "$log" 2>/dev/null
}

autonomy_effective() {
  local log="${1:-}" mode=""
  if [ -n "$log" ] && [ -f "$log" ] && [ -r "$log" ]; then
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
    ' "$log" 2>/dev/null) || mode=""
  fi
  case "$mode" in
  auto | semi-auto | manual) ;;
  *) mode="manual" ;;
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
