#!/usr/bin/env bash
# pr-set-merge.sh — merge every pull request of a multi-repo ticket
# (GitHub #1075). Called by pr-merge-gate.sh (ticket-pr-review Step 6b) and
# auto-merge.sh after they have applied the merge rule; it decides nothing
# about who may merge.
#
# Usage: pr-set-merge.sh --log-file L --pr OWNER/REPO:N [--head BRANCH]
#                        [--integration BRANCH] [--dry-run]
#                        [--control OWNER/REPO:N,... [--base BRANCH]]
#                        [--env ENV] [--source SOURCE] <TICKET-ID>
#
# The base a pull request must have is its repo's branch for the ticket:
# repo_branch_for_ticket (lib/env-branches.sh) over the recorded base, the
# record's source= and env= (--source and --env win over the record), so an
# environment repo of REPO_ENV_BRANCHES goes into its own branch. With no
# environment repo that is the recorded base for every pull request.
#
# Two repositories cannot be merged in one step, so this can be repeated:
#   1. read every pull request of the set from GitHub (pr-set.sh list).
#      Merged: skipped. Closed: nothing is merged.
#   2. check every open one. One that fails: nothing is merged.
#        - --pr is in the set
#        - head is the ticket branch the log records (else --head) and never
#          the integration branch; base is the base the log records
#        - its head commit and base are those the last review read
#          (META|pr-reviewed, written by pr-set.sh diff --record; only a
#          record of the latest review run counts, reviewed_commit in
#          branch-resolve.sh). Not: exit 6, nothing merged
#        - FLEET_CONTROL_FACTS on: in fleetd's verified set
#        - every check is in bucket pass or skipping, or there are none
#        - GitHub says it can be merged now (mergeStateStatus CLEAN,
#          HAS_HOOKS or UNSTABLE)
#        - no conflict markers in the diffs (conflict-marker-scan.sh)
#   3. merge in the order recorded, squash, with the head commit that was
#      checked: a push in between is refused by GitHub. GitHub takes no base
#      there, so commit and base are read once more just before. After each merge
#      META|pr-merged|info|<owner/repo>#<n> is written. The first merge that
#      fails ends the run; the next call starts at 1 and does the rest.
#
# --control: fleetd calls (orchestration._merge_set). The script then only
# checks and merges nothing: fleetd makes each merge call itself, so that it
# can ask before every one whether the ticket was stopped or held. fleetd has
# judged each pull request by its own record, so the set must be exactly this
# list, no facts file is read, and --head and --base win over the log. No
# worktree is read: the diffs for the marker scan come from GitHub, and one
# that cannot be read blocks. Prints one line per pull request to merge:
#   SET_PR=<owner/repo> <n> <head commit> <base>
#
# Stdout: SET_RESULT=none|merged|already|blocked|failed and SET_REASON=<one
# line: fixed words and owner/repo#N only>.
#   none     the ticket has no set: the caller goes on with its one PR
#   already  every one was merged before this call
#   failed   a merge call failed; the reason names what is in and what is not
# Exit codes: 0 merged, already (or would merge, with --dry-run); 3 blocked;
# 4 failed; 5 none; 6 a pull request is not at the commit and base its
# review recorded (merge-at-reviewed-commit, design D4): SET_REASON starts
# with REVIEWED_HEAD_MOVED, REVIEWED_BASE_MOVED or REVIEWED_COMMIT_UNRECORDED,
# and the callers send the ticket back to review; 2 usage.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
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

_PSM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=manifest-read.sh
source "$_PSM_DIR/manifest-read.sh"

_psm_usage() {
  echo "Usage: pr-set-merge.sh --log-file L --pr OWNER/REPO:N [--head B] [--integration B] [--dry-run] [--control LIST [--base B]] [--env E] [--source S] <TICKET-ID>" >&2
  exit 2
}
# _psm_out <result> <reason> <rc>
_psm_out() {
  printf 'SET_RESULT=%s\nSET_REASON=%s\n' "$1" "$2"
  exit "$3"
}
_psm_gh() { GH_PROMPT_DISABLED=1 GH_PAGER=cat gh "$@" </dev/null; }

_psm_log="" _psm_pr="" _psm_head="" _psm_int="" _psm_dry=0 _psm_tid="" _psm_control="" _psm_bind=""
_psm_env_arg="" _psm_src_arg="" _psm_env_set=0 _psm_src_set=0
while [ $# -gt 0 ]; do
  case "$1" in
  --dry-run)
    _psm_dry=1
    shift
    ;;
  --log-file | --pr | --head | --integration | --control | --base | --env | --source)
    [ $# -ge 2 ] || _psm_usage
    case "$1" in
    --log-file) _psm_log="$2" ;;
    --pr) _psm_pr="$2" ;;
    --head) _psm_head="$2" ;;
    --integration) _psm_int="$2" ;;
    --base) _psm_bind="$2" ;;
    --env) _psm_env_arg="$2" _psm_env_set=1 ;;
    --source) _psm_src_arg="$2" _psm_src_set=1 ;;
    --control)
      [ -n "$2" ] || _psm_usage
      _psm_control="${2,,}"
      ;;
    esac
    shift 2
    ;;
  -*) _psm_usage ;;
  *)
    [ -z "$_psm_tid" ] || _psm_usage
    _psm_tid="$1"
    shift
    ;;
  esac
done
[ -n "$_psm_tid" ] && [ -n "$_psm_log" ] && [[ "$_psm_pr" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+:[0-9]+$ ]] || _psm_usage

_psm_refs=$(ticket_pipeline_pr_refs "$_psm_log") || _psm_out blocked "the pipeline log cannot be read" 3
[ -n "$_psm_refs" ] || _psm_out none "" 5

# _psm_read — the lines of `pr-set.sh list` without a worktree.
_psm_read() {
  local n r j v
  while IFS=$'\t' read -r _ n r; do
    [[ "$r" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 1
    j=$(_psm_gh pr view "$n" --repo "$r" --json state,baseRefName,headRefName,isCrossRepository 2>/dev/null) || return 1
    v=$(jq -r 'select(.isCrossRepository == false) | [.state, .baseRefName, .headRefName] | @tsv' <<<"$j" 2>/dev/null) || return 1
    [ -n "$v" ] || return 1
    printf '%s\t%s\t%s\n' "$r" "$n" "$v"
  done < <(sort -n <<<"$_psm_refs")
}

# 1. Every pull request, from GitHub. pr-set.sh says on stderr why it refuses.
if [ -n "$_psm_control" ]; then
  _psm_have=$(awk -F'\t' '{ print tolower($3) ":" $2 }' <<<"$_psm_refs" | sort)
  [ "$_psm_have" = "$(tr ',' '\n' <<<"$_psm_control" | sort)" ] ||
    _psm_out blocked "the recorded pull requests are not the ones fleetd judged" 3
  _psm_set=$(_psm_read) || _psm_set=""
else
  _psm_set=$(bash "$_PSM_DIR/pr-set.sh" list "$_psm_tid" --log-file "$_psm_log") || _psm_set=""
fi
[ -n "$_psm_set" ] || _psm_out blocked "the ticket's pull requests could not be read" 3

wz_view "$_psm_log" || _psm_out blocked "the pipeline log cannot be read" 3
_psm_ctx=$(grep '^[^|]*|META|branch-context|info|' "$_WZ_PATH" 2>/dev/null | tail -1 | _mr_field5 | tr ';' '\n') || _psm_ctx=""
_psm_base=$(sed -n 's/^base=//p' <<<"$_psm_ctx" | head -1)
_psm_want=$(sed -n 's/^ticket=//p' <<<"$_psm_ctx" | head -1)
[ -n "$_psm_int" ] || _psm_int=$(sed -n 's/^integration=//p' <<<"$_psm_ctx" | head -1)
if [ -n "$_psm_control" ]; then
  _psm_want="${_psm_head:-$_psm_want}"
  _psm_base="${_psm_bind:-$_psm_base}"
fi
_psm_want="${_psm_want:-$_psm_head}"
[ -n "$_psm_want" ] || _psm_out blocked "no ticket branch recorded" 3
[ -n "$_psm_base" ] || _psm_out blocked "no base branch recorded" 3
_psm_src=$(sed -n 's/^source=//p' <<<"$_psm_ctx" | head -1)
_psm_env=$(sed -n 's/^env=//p' <<<"$_psm_ctx" | head -1)
[ "$_psm_src_set" = 0 ] || _psm_src="$_psm_src_arg"
[ "$_psm_env_set" = 0 ] || _psm_env="$_psm_env_arg"
# shellcheck source=env-branches.sh
declare -f repo_branch_for_ticket >/dev/null 2>&1 || source "$_PSM_DIR/env-branches.sh"
env_branches_parse
# _psm_expected <owner/repo> — the base this repo's pull request must have.
_psm_expected() {
  repo_branch_for_ticket "$1" --base "$_psm_base" --source "$_psm_src" --env "$_psm_env" ||
    printf '%s\n' "$_psm_base"
}

# shellcheck source=branch-resolve.sh
source "$_PSM_DIR/branch-resolve.sh"
_MERGE_CF=off
[ -n "$_psm_control" ] || _merge_cf_load "$_psm_tid" "$_psm_log"

_psm_merged="" _psm_open="" _psm_all="" _psm_closed=""
while IFS=$'\t' read -r _psm_r _psm_n _psm_st _; do
  _psm_all+=" ${_psm_r,,}:$_psm_n "
  case "$_psm_st" in
  MERGED) _psm_merged+="${_psm_merged:+, }$_psm_r#$_psm_n" ;;
  OPEN) _psm_open+="${_psm_open:+, }$_psm_r#$_psm_n" ;;
  *) _psm_closed+="${_psm_closed:+, }$_psm_r#$_psm_n" ;;
  esac
done <<<"$_psm_set"
_psm_in="${_psm_merged:+ (already merged: $_psm_merged)}"
[ -z "$_psm_closed" ] || _psm_out blocked "$_psm_closed is closed and not merged$_psm_in" 3
case "$_psm_all" in
*" ${_psm_pr,,} "*) ;;
*) _psm_out blocked "${_psm_pr/:/#} is not one of the ticket's recorded pull requests" 3 ;;
esac
[ -n "$_psm_open" ] || _psm_out already "$_psm_merged" 0

# 2. Every open one, before any merge.
# _psm_state <repo> <n> — "<mergeStateStatus>\t<head commit>\t<base>". GitHub answers
# UNKNOWN while it computes the first answer.
_psm_state() {
  local i out=""
  for i in 1 2 3; do
    out=$(_psm_gh pr view "$2" --repo "$1" --json mergeStateStatus,headRefOid,baseRefName 2>/dev/null |
      jq -r '[.mergeStateStatus, .headRefOid, .baseRefName] | @tsv' 2>/dev/null) || out=""
    case "$out" in
    UNKNOWN* | "") [ "$i" = 3 ] || sleep "${_PSM_RETRY_SLEEP:-2}" ;;
    *) break ;;
    esac
  done
  printf '%s\n' "$out"
}
# _psm_checks <repo> <n> — prints what stops the merge, or nothing.
_psm_checks() {
  local out bad
  # gh exits 8 while checks run, and 1 when one failed: the JSON still says.
  out=$(_psm_gh pr checks "$2" --repo "$1" --json name,state,bucket 2>/dev/null) || true
  # No checks is gh's own message on stderr, never text of the JSON: whoever
  # writes a workflow chooses the names in it.
  if [ -z "$out" ]; then
    out=$(_psm_gh pr checks "$2" --repo "$1" --json name,state,bucket 2>&1 >/dev/null) || true
    [[ ! "$out" =~ ^no\ checks\ reported\ on\ the\ \'[^\']*\'\ branch$ ]] || return 0
    out=""
  fi
  if ! jq -es 'length == 1 and (.[0] | type == "array")' >/dev/null 2>&1 <<<"$out"; then
    echo "its checks could not be read"
    return 0
  fi
  bad=$(jq -r '[.[] | (.bucket // "") | select(IN("pass", "skipping") | not)]
    | if length == 0 then "" elif all(. == "pending") then "its checks are still running"
      else "its checks did not pass" end' <<<"$out" 2>/dev/null) || bad="its checks could not be read"
  printf '%s' "$bad"
}
_psm_todo=""
while IFS=$'\t' read -r _psm_r _psm_n _psm_st _psm_b _psm_h _; do
  [ "$_psm_st" = OPEN ] || continue
  _psm_why=""
  _psm_exp=$(_psm_expected "$_psm_r")
  if [ -n "$_psm_int" ] && [ "$_psm_h" = "$_psm_int" ]; then
    _psm_why="it is an integration pull request"
  elif [ "$_psm_h" != "$_psm_want" ]; then
    _psm_why="its head is not the ticket branch"
  elif [ "$_psm_b" != "$_psm_exp" ]; then
    _psm_why="its base is not the base recorded for the ticket"
  elif [ "$_MERGE_CF" != off ] && { [ "$_MERGE_CF" != ok ] || ! _merge_cf_pr_listed "$_psm_r" "$_psm_n"; }; then
    _psm_why="it is not in fleetd's verified set (PR_UNVERIFIED)"
  fi
  if [ -z "$_psm_why" ]; then
    # The commit is read before its checks and diff. A push after this line is
    # refused at the merge, which names this commit.
    IFS=$'\t' read -r _psm_ms _psm_sha _psm_b <<<"$(_psm_state "$_psm_r" "$_psm_n")"
    # The record of the latest review run, through the one check every
    # merge path uses (merge_reviewed_check, branch-resolve.sh), so the
    # control fact is required here too when control facts are on.
    # `warn-merge` (an old log with no record, D1 option A) does not apply:
    # a set always recorded a commit per pull request before this change.
    # In --control mode fleetd asked its own fact for each pull request
    # before the call (orchestration.reviewed_check), as for the facts
    # file's other names: the file is not asked here.
    if [ -n "$_psm_control" ]; then
      _psm_rv=$(FLEET_CONTROL_FACTS_DIR="" merge_reviewed_check "$_psm_log" "$_psm_r" "$_psm_n" "$_psm_sha" "$_psm_b" "$_psm_tid") ||
        _psm_rv=REVIEWED_COMMIT_UNRECORDED
    else
      _psm_rv=$(merge_reviewed_check "$_psm_log" "$_psm_r" "$_psm_n" "$_psm_sha" "$_psm_b" "$_psm_tid") ||
        _psm_rv=REVIEWED_COMMIT_UNRECORDED
    fi
    [ "$_psm_rv" != warn-merge ] || _psm_rv=REVIEWED_COMMIT_UNRECORDED
    case "$_psm_ms" in
    CLEAN | HAS_HOOKS | UNSTABLE)
      if [ "$_psm_rv" = REVIEWED_HEAD_UNREADABLE ]; then
        _psm_why="its head commit could not be read"
      elif [ "$_psm_rv" = REVIEWED_COMMIT_UNRECORDED ]; then
        _psm_out blocked "REVIEWED_COMMIT_UNRECORDED: $_psm_r#$_psm_n: the review recorded no commit for it; review it again$_psm_in" 6
      elif [ "$_psm_rv" = REVIEWED_BASE_MOVED ]; then
        _psm_out blocked "REVIEWED_BASE_MOVED: $_psm_r#$_psm_n: its base is not the one that was reviewed; review it again$_psm_in" 6
      elif [ "$_psm_rv" != ok ]; then
        _psm_out blocked "REVIEWED_HEAD_MOVED: $_psm_r#$_psm_n: its head commit is not the one that was reviewed; review it again$_psm_in" 6
      elif [ "$_psm_b" != "$_psm_exp" ]; then
        _psm_why="its base is not the base recorded for the ticket"
      else
        _psm_why=$(_psm_checks "$_psm_r" "$_psm_n")
      fi
      ;;
    DIRTY) _psm_why="it has conflicts with its base" ;;
    BEHIND) _psm_why="it is behind its base" ;;
    BLOCKED) _psm_why="a rule of the repository blocks the merge" ;;
    DRAFT) _psm_why="it is a draft" ;;
    *) _psm_why="GitHub does not say whether it can be merged" ;;
    esac
  fi
  [ -z "$_psm_why" ] || _psm_out blocked "$_psm_r#$_psm_n: $_psm_why$_psm_in" 3
  _psm_todo+="$_psm_r"$'\t'"$_psm_n"$'\t'"$_psm_sha"$'\t'"$_psm_exp"$'\n'
done <<<"$_psm_set"

_psm_rc=0
_psm_args=("$_psm_tid" --log-file "$_psm_log")
# _psm_gh_diff <repo> <n> — the diff from GitHub; not 0 when a part of it could
# not be read. GitHub refuses a very large diff (HTTP 406): then file by file,
# and a file without a patch is read whole, every line as an added one.
_psm_gh_diff() {
  local d err files total f sha
  if d=$(_psm_gh pr diff "$2" --repo "$1" 2>/dev/null); then
    printf '%s\n' "$d"
    return 0
  fi
  err=$(_psm_gh pr diff "$2" --repo "$1" 2>&1 >/dev/null) || true
  [[ "$err" == *"HTTP 406"* ]] || return 1
  total=$(_psm_gh pr view "$2" --repo "$1" --json changedFiles --jq .changedFiles 2>/dev/null) || return 1
  files=$(_psm_gh api --paginate "repos/$1/pulls/$2/files?per_page=100" \
    --jq '.[] | {filename, status, sha, changes, patch} | @json' 2>/dev/null) || return 1
  [ -n "$files" ] && [ "$(wc -l <<<"$files")" = "$total" ] || return 1
  while IFS= read -r f; do
    jq -r '(.filename | @json) as $n | "diff --git \($n) \($n)\n+++ \($n)\n@@ @@\n\(.patch // "")"' <<<"$f" || return 1
    sha=$(jq -r 'if .patch != null or .status == "removed"
        or (.changes == 0 and (.status | IN("renamed", "copied", "unchanged"))) then ""
      else .sha // "none" end' <<<"$f") || return 1
    [ -n "$sha" ] || continue
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
    _psm_gh api "repos/$1/git/blobs/$sha" -H "Accept: application/vnd.github.raw" 2>/dev/null |
      LC_ALL=C sed 's/^/+/' || return 1
    echo
  done <<<"$files"
}
# _psm_diffs — every diff; with --control those of the open ones, from GitHub.
_psm_diffs() {
  local r n
  if [ -z "$_psm_control" ]; then
    bash "$_PSM_DIR/pr-set.sh" diff "${_psm_args[@]}"
    return
  fi
  while IFS=$'\t' read -r r n _; do
    [ -n "$r" ] || continue
    _psm_gh_diff "$r" "$n" || {
      echo "pr-set-merge: $r#$n: its diff could not be read" >&2
      return 1
    }
  done <<<"$_psm_todo"
}
_psm_diffs |
  bash "$_PSM_DIR/conflict-marker-scan.sh" >&2 || _psm_rc=$?
[ "$_psm_rc" = 0 ] || _psm_out blocked "a diff has conflict markers or could not be read$_psm_in" 3

if [ -n "$_psm_control" ]; then
  while IFS=$'\t' read -r _psm_r _psm_n _psm_sha _psm_exp; do
    [ -z "$_psm_r" ] || echo "SET_PR=$_psm_r $_psm_n $_psm_sha $_psm_exp"
  done <<<"$_psm_todo"
  _psm_dry=1
fi
[ "$_psm_dry" = 0 ] || _psm_out merged "dry-run: would merge $_psm_open$_psm_in" 0

# 3. Merge. What is in is named as it goes, so a failure can say it.
while IFS=$'\t' read -r _psm_r _psm_n _psm_sha _psm_exp; do
  [ -n "$_psm_r" ] || continue
  IFS=$'\t' read -r _ _psm_now _psm_b <<<"$(_psm_state "$_psm_r" "$_psm_n")"
  [ "$_psm_now $_psm_b" = "$_psm_sha $_psm_exp" ] ||
    _psm_out failed "$_psm_r#$_psm_n changed during the merge; merged: ${_psm_merged:-none}; not merged: $_psm_open" 4
  if ! _psm_gh api "repos/$_psm_r/pulls/$_psm_n/merge" -X PUT -f merge_method=squash -f sha="$_psm_sha" >/dev/null 2>&1; then
    _psm_out failed "the merge of $_psm_r#$_psm_n failed; merged: ${_psm_merged:-none}; not merged: $_psm_open" 4
  fi
  _psm_merged+="${_psm_merged:+, }$_psm_r#$_psm_n"
  _psm_open="${_psm_open#"$_psm_r#$_psm_n"}"
  _psm_open="${_psm_open#, }"
  wz_append "$_psm_log" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|pr-merged|info|$_psm_r#$_psm_n" ||
    echo "pr-set-merge: $_psm_r#$_psm_n is merged, but the log line was not written" >&2
done <<<"${_psm_todo%$'\n'}"
_psm_out merged "$_psm_merged" 0
