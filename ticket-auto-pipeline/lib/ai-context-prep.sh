#!/usr/bin/env bash
# ai-context-prep.sh — ticket-document Steps 0-2 in one call
# (skill-deterministic-extraction 6a): the corrections count, the
# `document start` log line, the worktree/branch, and the branch's diff and
# log against the base's remote ref.
#
# Usage:
#   ai-context-prep.sh <TICKET-ID> --ticket-dir D [--worktree W] [--branch B]
#
# Sources the ticket's env file (ticket-env.sh) for BASE_BRANCH/BASE_REF and
# the pipeline log. An empty --worktree/--branch counts as not given; both
# then come from the last `Branch: … | Worktree: …` line of D/notes.md (the
# ticket-implement pre-implementation checkpoint), and the branch, if still
# missing, from `git -C W branch --show-current`. W may be a comma-separated
# list, as in the checkpoint of a multi-repo ticket (GitHub #1007).
#
# Writes MAINTENANCE|document|start|Reading notes.md for context, then prints:
#   CORRECTION_COUNT=<n>  WORKTREE_PATH=<w>  BRANCH=<b>  BASE_REF=<ref>
#   DESIGN_PATH=<file>  only for an openspec plan with a design.md (found as
#                       ticket-dir.sh `plan` finds the plan, from the tickets
#                       root)
#   CORRECTION_<i>_FACT/_SOURCE/_CORRECTED lines (corrections-parse.sh)
#   === GIT LOG ===   `git log BASE_REF..B --oneline`
#   === GIT DIFF ===  `git diff BASE_REF...B`
#
# With more than one worktree, WORKTREE_PATH/BRANCH are those of the first
# usable one, and after the correction lines come:
#   WORKTREE_COUNT=<n>  WORKTREE_<i>_PATH=<w>  WORKTREE_<i>_BRANCH=<b>
#   WORKTREE_<i>_BASE_REF=<ref>  (an environment repo has its own base,
#   REPO_ENV_BRANCHES; BASE_REF above is the first worktree's)
#   WORKTREE_UNRESOLVED=<w>  one per listed worktree that is missing or does
#                            not have the branch (also a line on stderr)
#   === REPO <i>/<n>: <w> ===  then GIT LOG and GIT DIFF, for each usable one
#
# The diff is against the remote ref after a fetch: on a per-epic branch the
# local epic ref only moves when someone fetches, so a stale local ref would
# attribute a previous ticket's commits to this one. A branch that a merge
# commit already put into the base has no commit of its own left there: its
# log and diff are then taken against the base as it was before that merge
# (a squash or rebase merge needs nothing, its commits are new ones).
#
# Exit codes: 0 ok (at least one worktree usable), 3 worktree or branch
# unresolved (nothing fetched; pass them from the spawn instruction), 2 usage.

_AP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_ap_usage() {
  sed -n '7,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

_tid="${1:-}"
[ -n "$_tid" ] && [ "${_tid#-}" = "$_tid" ] || _ap_usage
shift
_td="" _wt="" _br=""
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || _ap_usage
  case "$1" in
  --ticket-dir) _td="$2" ;;
  --worktree) _wt="$2" ;;
  --branch) _br="$2" ;;
  *) _ap_usage ;;
  esac
  shift 2
done
[ -n "$_td" ] || _ap_usage

# shellcheck source=ticket-env.sh
source "$_AP_DIR/ticket-env.sh" "$_tid"
# shellcheck source=corrections-parse.sh
source "$_AP_DIR/corrections-parse.sh"
# shellcheck source=notes-field.sh
source "$_AP_DIR/notes-field.sh"
set +eo pipefail # corrections-parse.sh sets them at file scope

_corr=$(get_corrections "$_td/notes.md" 2>/dev/null) || _corr="CORRECTION_COUNT=0"
eval "$_corr"
bash "$_AP_DIR/plog.sh" MAINTENANCE document start "Reading notes.md for context"

if [ -z "$_wt" ] || [ -z "$_br" ]; then
  _ck=$(grep -E 'Branch: .*\| *Worktree: ' "$_td/notes.md" 2>/dev/null | tail -1)
  if [ -n "$_ck" ]; then
    [ -n "$_br" ] || _br=$(sed -E 's/.*Branch: *([^ |]+).*/\1/' <<<"$_ck")
    [ -n "$_wt" ] || _wt=$(sed -E 's/.*Worktree: *([^|]+).*/\1/' <<<"$_ck")
  fi
fi

mapfile -t _wts < <(worktree_list "$_wt")
_wt="${_wts[0]:-}"

# Several worktrees: keep the usable ones, name the others.
_ok_wt=() _ok_br=() _bad=()
if [ "${#_wts[@]}" -gt 1 ]; then
  for _w in "${_wts[@]}"; do
    _b="$_br"
    [ -n "$_b" ] || _b=$(git -C "$_w" branch --show-current 2>/dev/null) || _b=""
    if [ -d "$_w" ] && [ -n "$_b" ] &&
      git -C "$_w" rev-parse --verify --quiet "$_b^{commit}" >/dev/null 2>&1; then
      _ok_wt+=("$_w")
      _ok_br+=("$_b")
    else
      _bad+=("$_w")
      echo "ai-context-prep: worktree '$_w' is missing or has no branch '$_b' — its changes are not shown" >&2
    fi
  done
  _wt="${_ok_wt[0]:-}"
  _br="${_ok_br[0]:-$_br}"
fi
if [ -n "$_wt" ] && [ -z "$_br" ]; then
  _br=$(git -C "$_wt" branch --show-current 2>/dev/null) || _br=""
fi
_base_ref="${BASE_REF:-origin/${BASE_BRANCH:-develop}}"
# _ap_ref <worktree> — the worktree's base ref: an environment repo
# (REPO_ENV_BRANCHES, lib/env-branches.sh) has its own branch, every other
# repo the ticket's base ref above.
# shellcheck source=env-branches.sh
declare -f repo_base_ref_for_worktree >/dev/null 2>&1 || source "$_AP_DIR/env-branches.sh" 2>/dev/null || true
if declare -f env_branches_parse >/dev/null 2>&1; then env_branches_parse; fi
_ap_ref() {
  if declare -f env_repo_listed >/dev/null 2>&1 && env_repo_listed "$(basename "$1")"; then
    repo_base_ref_for_worktree "$1" && return 0
  fi
  echo "$_base_ref"
}
_base_ref_1="$_base_ref"
[ -z "$_wt" ] || _base_ref_1=$(_ap_ref "$_wt")

echo "CORRECTION_COUNT=${CORRECTION_COUNT:-0}"
printf 'WORKTREE_PATH=%q\n' "$_wt"
printf 'BRANCH=%q\n' "$_br"
printf 'BASE_REF=%q\n' "$_base_ref_1"
# The reasons behind an openspec plan are in its design.md only.
_plan=$(bash "$_AP_DIR/ticket-dir.sh" plan --plain "$_tid" --ticket-dir "$_td" \
  --log-file "${TAP_LOG:-${LOG_FILE:-}}" 2>/dev/null) || _plan=""
_change=$(sed -n 's/^CHANGE_DIR=//p' <<<"$_plan" | head -1)
if [ -n "$_change" ] && [ -s "${_change%/}/design.md" ]; then
  printf 'DESIGN_PATH=%q\n' "$(realpath "${_change%/}/design.md")"
fi
grep '^CORRECTION_[0-9]' <<<"$_corr" || true
if [ "${#_wts[@]}" -gt 1 ]; then
  echo "WORKTREE_COUNT=${#_ok_wt[@]}"
  for _i in "${!_ok_wt[@]}"; do
    printf 'WORKTREE_%d_PATH=%q\n' "$((_i + 1))" "${_ok_wt[$_i]}"
    printf 'WORKTREE_%d_BRANCH=%q\n' "$((_i + 1))" "${_ok_br[$_i]}"
    printf 'WORKTREE_%d_BASE_REF=%q\n' "$((_i + 1))" "$(_ap_ref "${_ok_wt[$_i]}")"
  done
  for _w in "${_bad[@]}"; do printf 'WORKTREE_UNRESOLVED=%q\n' "$_w"; done
fi

if [ -z "$_wt" ] || [ ! -d "$_wt" ] || [ -z "$_br" ]; then
  echo "ai-context-prep: worktree or branch unresolved (worktree='$_wt' branch='$_br') — pass --worktree/--branch" >&2
  exit 3
fi

# _ap_base <worktree> <branch> — the base ref, or the first parent of the
# merge commit that brought the branch into it.
_ap_base() {
  local m bref
  bref=$(_ap_ref "$1")
  if git -C "$1" merge-base --is-ancestor "$2" "$bref" 2>/dev/null; then
    while read -r m; do
      git -C "$1" merge-base --is-ancestor "$2" "$m" 2>/dev/null || continue
      # The oldest merge that holds the branch. When its first parent holds
      # it too, the branch was never merged by a merge commit.
      git -C "$1" merge-base --is-ancestor "$2" "$m^1" 2>/dev/null || {
        echo "$m^1"
        return 0
      }
      break
    done < <(git -C "$1" rev-list --first-parent --merges --reverse "$2..$bref" 2>/dev/null)
  fi
  echo "$bref"
}

# _ap_changes <worktree> <branch>
_ap_changes() {
  local base ref
  ref=$(_ap_ref "$1")
  git -C "$1" fetch origin "${ref#origin/}" --quiet 2>/dev/null || true
  base=$(_ap_base "$1" "$2")
  echo "=== GIT LOG ==="
  git -C "$1" log "$base..$2" --oneline
  echo "=== GIT DIFF ==="
  git -C "$1" diff "$base...$2"
}
if [ "${#_wts[@]}" -gt 1 ]; then
  for _i in "${!_ok_wt[@]}"; do
    echo "=== REPO $((_i + 1))/${#_ok_wt[@]}: ${_ok_wt[$_i]} ==="
    _ap_changes "${_ok_wt[$_i]}" "${_ok_br[$_i]}"
  done
else
  _ap_changes "$_wt" "$_br"
fi
exit 0
