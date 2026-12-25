#!/usr/bin/env bash
# rereview.sh — the route back to review after a merge found the pull
# request off its reviewed commit (merge-at-reviewed-commit, design D6).
#
# Usage:
#   rereview.sh mark  <TID> --log-file <log>
#   rereview.sh check <TID> --log-file <log>
#
# The router runs `mark` when auto-merge.sh exits 5. It reads the log: the
# latest `META|pr-auto-merge|skip|<code>: …` line after the last passing PR
# review terminal (`PR-REVIEW|pr-review|done|OK`), where <code> is one of
# REVIEWED_HEAD_MOVED, REVIEWED_BASE_MOVED, REVIEWED_COMMIT_UNRECORDED.
#
#   - No such skip: `REREVIEW=none`, exit 1. Nothing is written.
#   - A `META|rereview` line after that terminal already (a run that stopped
#     before the spawn): `REREVIEW=spawn`, exit 0. Nothing is written.
#   - Else cycle <k> is one more than the `META|rereview|info|` lines after
#     the start point (lib/start-point.sh, as detect-resume.sh counts).
#     <k> above PR_REREVIEW_MAX (default 2; a value that is not digits
#     only is 2): `META|gate-stop|fail|REVIEW_HEAD_UNSTABLE: …` is written,
#     `REREVIEW=stop`, exit 2. Else `META|rereview|info|<owner/repo>#<n>
#     reason=<code> cycle=<k>` is written, `REREVIEW=spawn`, exit 0.
#
# `check` reads only: `REREVIEW=due` (the review is to run again),
# `exhausted` (the cap is reached) or `none`. detect-resume.sh holds its
# own copy of the rule for the resume.
#
# Every run also prints CODE=, PR= and CYCLE=. Exit 64 on a usage error, 1
# when the log cannot be read or a line cannot be written.
#
# -u (nounset) intentionally omitted, as in the other lib scripts.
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
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_RR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$_RR_DIR/start-point.sh" ]; then
  # shellcheck source=start-point.sh
  source "$_RR_DIR/start-point.sh" 2>/dev/null || true
fi

_rr_usage() {
  echo "usage: rereview.sh mark|check <TID> --log-file <log>" >&2
  exit 64
}

mode="${1:-}"
case "$mode" in mark | check) ;; *) _rr_usage ;; esac
tid="${2:-}"
[ -n "$tid" ] || _rr_usage
shift 2
log_file=""
while [ $# -gt 0 ]; do
  case "$1" in
  --log-file)
    [ $# -ge 2 ] || _rr_usage
    log_file="$2"
    shift 2
    ;;
  *) _rr_usage ;;
  esac
done
[ -n "$log_file" ] || _rr_usage

if ! wz_view "$log_file" || [ ! -r "$_WZ_PATH" ]; then
  echo "rereview.sh: cannot read the log: $log_file" >&2
  exit 1
fi
view="$_WZ_PATH"

max="${PR_REREVIEW_MAX:-2}"
[[ "$max" =~ ^[0-9]{1,4}$ ]] || max=2

start=0
if [ -n "${FLEET_START_POINT:-}" ] && declare -f start_point_line >/dev/null 2>&1; then
  start=$(start_point_line "$tid" "$log_file") || start=0
  [[ "$start" =~ ^[0-9]+$ ]] || start=0
fi

# One pass: the code and message of the latest merge skip after the last
# passing review terminal, whether a marker follows that terminal, and the
# markers after the start point.
# The fields are split on US (\037): a tab is white space to `read`, and an
# empty first field would shift the others.
IFS=$'\037' read -r code msg marked count < <(awk -F'|' -v start="$start" '
  { sub(/\r$/, "") }
  $2 == "PR-REVIEW" && $3 == "pr-review" && $4 == "done" {
    if (substr($5, 1, 2) == "OK") { code = ""; msg = ""; marked = 0; ok = 1 }
    else { ok = 0; code = ""; msg = ""; marked = 0 }
  }
  $2 == "META" && $3 == "pr-auto-merge" && $4 == "skip" && ok {
    text = $5
    for (i = 6; i <= NF; i++) text = text "/" $i
    c = text; sub(/:.*/, "", c)
    if (c == "REVIEWED_HEAD_MOVED" || c == "REVIEWED_BASE_MOVED" ||
        c == "REVIEWED_COMMIT_UNRECORDED") { code = c; msg = text }
    else { code = ""; msg = "" }
  }
  $2 == "META" && $3 == "rereview" && $4 == "info" {
    if (ok) marked = 1
    if (NR > start) count++
  }
  END { printf "%s\037%s\037%d\037%d\n", code, msg, marked, count + 0 }
' "$view")

# The pull request the skip names: `<owner/repo>: PR <n> …` for one of a
# set, `PR <n> …` for one alone, whose repository is the review's record.
pr=""
rest="${msg#*: }"
if [[ "$rest" =~ ^([A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+):\ PR\ ([1-9][0-9]{0,8})\  ]]; then
  pr="${BASH_REMATCH[1]}#${BASH_REMATCH[2]}"
elif [[ "$rest" =~ ^PR\ ([1-9][0-9]{0,8})\  ]] || [[ "$rest" =~ ^PR\ ([1-9][0-9]{0,8})$ ]]; then
  n="${BASH_REMATCH[1]}"
  repo=$(awk -F'|' -v n="$n" '
    { sub(/\r$/, "") }
    $2 == "META" && $3 == "pr-reviewed" && $4 == "info" {
      split($5, w, " "); k = index(w[1], "#")
      if (k > 1 && substr(w[1], k + 1) == n) r = substr(w[1], 1, k - 1)
    }
    END { print r }
  ' "$view")
  [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._-]+$ ]] || repo=unknown
  pr="${repo}#${n}"
fi
[ -n "$pr" ] || pr="unknown"

_rr_out() {
  echo "REREVIEW=$1"
  echo "CODE=$code"
  echo "PR=$pr"
  echo "CYCLE=$2"
}

if [ -z "$code" ]; then
  _rr_out none "$count"
  exit 1
fi

if [ "$mode" = check ]; then
  if [ "$marked" = 1 ]; then
    _rr_out due "$count"
  elif [ "$((count + 1))" -le "$max" ]; then
    _rr_out due "$((count + 1))"
  else
    _rr_out exhausted "$count"
  fi
  exit 0
fi

if [ "$marked" = 1 ]; then
  _rr_out spawn "$count"
  exit 0
fi

now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cycle=$((count + 1))
if [ "$cycle" -gt "$max" ]; then
  if ! wz_append "$log_file" "${now}|META|gate-stop|fail|REVIEW_HEAD_UNSTABLE: ${pr} moved off its reviewed commit after ${max} re-reviews (${code})"; then
    echo "rereview.sh: cannot write the log: $log_file" >&2
    exit 1
  fi
  _rr_out stop "$count"
  exit 2
fi
if ! wz_append "$log_file" "${now}|META|rereview|info|${pr} reason=${code} cycle=${cycle}"; then
  echo "rereview.sh: cannot write the log: $log_file" >&2
  exit 1
fi
_rr_out spawn "$cycle"
exit 0
