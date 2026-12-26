#!/usr/bin/env bash
# pr-set.sh — the pull requests of a ticket that changed several repositories
# (GitHub #1075), for ticket-pr-review and ticket-pr-iterate.
#
# Usage: pr-set.sh list       <TICKET-ID> --log-file L
#        pr-set.sh diff       <TICKET-ID> --log-file L [--record]
#                             [--pr <owner/repo>:<n> [--worktree <path>]]
#        pr-set.sh comment    <TICKET-ID> --log-file L --body FILE
#        pr-set.sh check-rows <TICKET-ID> --log-file L --rows FILE
#
# The set is ticket_pipeline_pr_refs (lib/manifest-read.sh): the latest
# recorded pull request of each repository. An ordinary ticket has no set:
# every command then prints nothing and exits 0, and the caller goes on with
# its one pull request.
#
# list        one line per pull request, in the order recorded, tab-separated:
#               <owner/repo> <number> <state> <base> <head> <worktree|-> <primary|->
#             state, base and head are read from GitHub. `primary` is the one
#             for the steps that take a single pull request: the ticket's
#             latest one, or the last open one when that is not open.
# diff        `=== <owner/repo>#<n> (<worktree|->) ===` and the diff, for each.
#             From the worktree after a fetch; from `gh pr diff` when there is
#             no worktree or the branches cannot be fetched (a merged branch).
#             --record (the review): logs the head commit and the base of each
#             diff as META|pr-reviewed|info|<owner/repo>#<n> <commit> <base>.
#             pr-set-merge.sh merges no other commit and into no other base.
#             --pr (merge-at-reviewed-commit, design D2): a ticket with no
#             set has the one pull request named. GitHub must call it OPEN,
#             not a fork, with plain base and head names, a 40-hex head, and
#             the head must be the log's branch-context `ticket=`. With
#             --worktree, after a fetch the local ref of the head must equal
#             GitHub's head commit (read once more on a difference), and the
#             diff is `origin/<base>...<commit>`: the diff of that commit,
#             not of the moving ref. Without a worktree, `gh pr diff` with
#             the head read before and after. The first line printed is
#             `=== <owner/repo>#<n> <commit> <base> ===`. --record appends
#             the same META|pr-reviewed line as for a set. A set ignores
#             --pr and --worktree.
# comment     posts FILE as a comment on every open pull request, and logs
#             the number GitHub gave each comment as META|pr-review-comment|
#             info|{"repo","pr","id"}: `pr-review-comment.sh fetch` takes
#             the review by that number. A number that cannot be read or
#             logged is one stderr line; the comment stands.
# check-rows  every row of pr-review-rows.tsv that is not ✅ must start its
#             requirement with `[<owner/repo>]`, one of the set. Exit 3 when
#             a gap (lib/pr-review-severity.sh) names a repository whose pull
#             request is merged: new commits there would reach no one.
#
# Exit codes: 0 ok; 1 refused, with the reason on stderr — a pull request
# cannot be read, comes from a fork, a diff or a comment failed, a row names
# no repository, or a worktree of the ticket has commits and its repository
# has no recorded pull request (also for a ticket with one recorded
# repository); 2 usage;
# 3 a gap in a merged repository (check-rows).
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

_PS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=manifest-read.sh
source "$_PS_DIR/manifest-read.sh"
# shellcheck source=pr-evidence.sh
source "$_PS_DIR/pr-evidence.sh"

_ps_usage() {
  sed -n '5,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}
_ps_die() {
  echo "pr-set: $*" >&2
  exit 1
}
_ps_gh() { GH_PROMPT_DISABLED=1 GH_PAGER=cat gh "$@"; }
# _ps_head_base <repo> <n> — "<head commit> <base>", from GitHub.
_ps_head_base() { _ps_gh pr view "$2" --repo "$1" --json headRefOid,baseRefName --jq '.headRefOid + " " + .baseRefName' </dev/null 2>/dev/null; }

_ps_cmd="${1:-}" _ps_tid="${2:-}" _ps_log="${LOG_FILE:-${TAP_LOG:-}}" _ps_file="" _ps_one="" _ps_one_wt=""
case "$_ps_cmd" in list | diff | comment | check-rows) ;; *) _ps_usage ;; esac
[[ "$_ps_tid" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || _ps_usage
shift 2
_ps_record=0
while [ $# -gt 0 ]; do
  if [ "$_ps_cmd $1" = "diff --record" ]; then
    _ps_record=1
    shift
    continue
  fi
  [ $# -ge 2 ] || _ps_usage
  case "$_ps_cmd $1" in
  *" --log-file") case "$2" in "" | "{"*"}") ;; *) _ps_log="$2" ;; esac ;;
  "comment --body" | "check-rows --rows") _ps_file="$2" ;;
  "diff --pr") _ps_one="$2" ;;
  "diff --worktree") _ps_one_wt="$2" ;;
  *) _ps_usage ;;
  esac
  shift 2
done
case "$_ps_cmd" in comment | check-rows) [ -n "$_ps_file" ] && [ -r "$_ps_file" ] || _ps_usage ;; esac
[ -z "$_ps_one" ] || [[ "$_ps_one" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*:[0-9]+$ ]] || _ps_usage
# One pull request to record needs the log: there is nothing to record into.
if [ -n "$_ps_one" ] && [ "$_ps_record" = 1 ] && { [ -z "$_ps_log" ] || [ ! -f "$_ps_log" ]; }; then
  _ps_die "${_ps_one/:/#}: no pipeline log to record the reviewed commit in"
fi
[ -n "$_ps_log" ] && [ -f "$_ps_log" ] || exit 0

_ps_refs=$(ticket_pipeline_pr_refs "$_ps_log") || _ps_die "the log of $_ps_tid cannot be read"

# _ps_worktrees — "<owner/repo>\t<path>" per worktree of the ticket.
_ps_worktrees() {
  local wt slug
  [ -n "${REPOS_ROOT:-}" ] || return 0
  for wt in "$REPOS_ROOT/.ticket-auto/worktrees/$_ps_tid"/*/; do
    [ -d "$wt" ] || continue
    slug=$(_pe_origin_slug "${wt%/}") || {
      echo "pr-set: ${wt%/} has no GitHub origin; its changes are not checked" >&2
      continue
    }
    printf '%s\t%s\n' "$slug" "${wt%/}"
  done
}
_ps_wts=$(_ps_worktrees)

# A changed repository with no recorded pull request would go unreviewed.
# Needs one record at least: with none, the caller finds the pull request
# itself, as before.
wz_view "$_ps_log" || _ps_die "the log of $_ps_tid cannot be read"
_ps_view="$_WZ_PATH"
_ps_recorded=$(grep '|META|pr-created|info|' "$_ps_view" 2>/dev/null | _mr_field5 |
  jq -Rr 'fromjson? | objects | .repo // empty | strings | ascii_downcase' 2>/dev/null | sort -u) || _ps_recorded=""
if [ -n "$_ps_recorded" ] && [ -n "$_ps_wts" ]; then
  _ps_bctx=$(grep '|META|branch-context|info|' "$_ps_view" 2>/dev/null | tail -1 | _mr_field5 |
    tr ';' '\n') || _ps_bctx=""
  _ps_base=$(sed -n 's/^base=//p' <<<"$_ps_bctx" | head -1)
  _ps_base="${_ps_base:-${BASE_BRANCH:-develop}}"
  _ps_src=$(sed -n 's/^source=//p' <<<"$_ps_bctx" | head -1)
  _ps_env=$(sed -n 's/^env=//p' <<<"$_ps_bctx" | head -1)
  # Each repo against its own branch for the ticket (environment-branches).
  # shellcheck source=env-branches.sh
  declare -f repo_branch_for_ticket >/dev/null 2>&1 || source "$_PS_DIR/env-branches.sh"
  env_branches_parse
  while IFS=$'\t' read -r _ps_r _ps_w; do
    ! grep -qxF -- "${_ps_r,,}" <<<"$_ps_recorded" || continue
    _ps_rb=$(repo_branch_for_ticket "$_ps_w" --base "$_ps_base" --source "$_ps_src" --env "$_ps_env") ||
      _ps_rb="$_ps_base"
    _ps_n=$(git -C "$_ps_w" rev-list --count "refs/remotes/origin/$_ps_rb..HEAD" 2>/dev/null) || {
      echo "pr-set: $_ps_r: cannot compare with origin/$_ps_rb; its changes are not checked" >&2
      continue
    }
    [ "$_ps_n" -eq 0 ] || _ps_die "PR_NOT_RECORDED: $_ps_r has $_ps_n commit(s) for $_ps_tid and no recorded pull request. Open it and record it (pr-evidence.sh record), then review again."
  done <<<"$_ps_wts"
fi

# _ps_gh20 <args...> — _ps_gh with 20 s where timeout is.
_ps_gh20() {
  if command -v timeout >/dev/null 2>&1; then
    GH_PROMPT_DISABLED=1 GH_PAGER=cat timeout 20 gh "$@" </dev/null
  else
    _ps_gh "$@" </dev/null
  fi
}

# _ps_one_pr <owner/repo> <n> <worktree|""> — the diff of one pull request's
# head commit, and with --record its META|pr-reviewed line (design D2).
_ps_one_pr() {
  local r="$1" n="$2" w="$3" j v st b h oid x want sha i now
  j=$(_ps_gh20 pr view "$n" --repo "$r" --json state,baseRefName,headRefName,headRefOid,isCrossRepository 2>/dev/null) ||
    _ps_die "$r#$n cannot be read from GitHub"
  v=$(jq -r '[(.isCrossRepository | if . == false then "same" elif . == true then "fork" else "unknown" end),
    (.state // ""), (.baseRefName // ""), (.headRefName // ""), (.headRefOid // "")] | @tsv' <<<"$j" 2>/dev/null) || v=""
  IFS=$'\t' read -r x st b h oid <<<"$v"
  [ "$x" = same ] || _ps_die "$r#$n comes from a fork, or GitHub does not say where its head is"
  [ "$st" = OPEN ] || _ps_die "$r#$n is not open (${st:-unknown})"
  [[ "$b" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] && [[ "$h" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] &&
    [[ "$oid" =~ ^[0-9a-f]{40}$ ]] || _ps_die "$r#$n: GitHub's answer is not usable"
  want=$(grep '|META|branch-context|info|' "$_ps_view" 2>/dev/null | tail -1 | _mr_field5 |
    tr ';' '\n' | sed -n 's/^ticket=//p' | head -1) || want=""
  [ -n "$want" ] || _ps_die "$r#$n: the log records no ticket branch to compare its head with"
  [ "$h" = "$want" ] || _ps_die "$r#$n: its head $h is not the ticket branch $want"
  # A worktree whose branches cannot be fetched: GitHub's diff, as for a set.
  if [ -n "$w" ] && [ "$w" != - ] && [ -d "$w" ] &&
    git -C "$w" fetch -q origin "+refs/heads/$b:refs/remotes/origin/$b" "+refs/heads/$h:refs/remotes/origin/$h" </dev/null >/dev/null 2>&1; then
    sha=""
    for i in 1 2; do
      [ "$i" = 1 ] ||
        git -C "$w" fetch -q origin "+refs/heads/$b:refs/remotes/origin/$b" "+refs/heads/$h:refs/remotes/origin/$h" </dev/null >/dev/null 2>&1 ||
        _ps_die "$r#$n: the branches cannot be fetched in $w"
      sha=$(git -C "$w" rev-parse --verify -q "refs/remotes/origin/$h^{commit}") || sha=""
      [ "$sha" != "$oid" ] || break
      [ "$i" = 2 ] || {
        now=$(_ps_head_base "$r" "$n") || now=""
        [ "${now#* }" = "$b" ] || _ps_die "$r#$n: its base changed during the review; read the diff again"
        oid="${now%% *}"
      }
    done
    [ "$sha" = "$oid" ] || _ps_die "$r#$n: the head moved during the review; read the diff again"
    echo "=== $r#$n $sha $b ==="
    git -C "$w" diff "refs/remotes/origin/$b...$sha" -- || _ps_die "$r#$n: git diff failed"
  else
    echo "=== $r#$n $oid $b ==="
    _ps_gh pr diff "$n" --repo "$r" </dev/null || _ps_die "$r#$n: the diff cannot be read"
    now=$(_ps_head_base "$r" "$n") || now=""
    [ "$now" = "$oid $b" ] || _ps_die "$r#$n: the head moved during the review; read the diff again"
    sha="$oid"
  fi
  [ "$_ps_record" = 1 ] || return 0
  wz_append "$_ps_log" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|pr-reviewed|info|$r#$n $sha $b" ||
    _ps_die "$r#$n: the reviewed commit was not recorded"
}

if [ -z "$_ps_refs" ]; then
  # No set: the one pull request --pr names, else nothing (as before).
  [ "$_ps_cmd" = diff ] && [ -n "$_ps_one" ] || exit 0
  _ps_one_pr "${_ps_one%:*}" "${_ps_one##*:}" "$_ps_one_wt"
  exit 0
fi

# One read per pull request; any that cannot be read refuses the whole set.
_ps_set="" _ps_primary="" _ps_last_open=""
_ps_latest=$(ticket_pipeline_pr_ref "$_ps_log") || _ps_latest=""
_ps_latest=$(cut -f2,3 <<<"$_ps_latest")
while IFS=$'\t' read -r _ _ps_n _ps_r; do
  [[ "$_ps_r" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || _ps_die "a recorded repository is not a plain owner/repo"
  _ps_j=$(_ps_gh pr view "$_ps_n" --repo "$_ps_r" --json state,baseRefName,headRefName,isCrossRepository 2>/dev/null) ||
    _ps_die "$_ps_r#$_ps_n cannot be read from GitHub"
  _ps_v=$(jq -r 'select(.isCrossRepository == false) | [.state, .baseRefName, .headRefName] | @tsv' <<<"$_ps_j" 2>/dev/null) || _ps_v=""
  IFS=$'\t' read -r _ps_st _ps_b _ps_h <<<"$_ps_v"
  [[ "$_ps_st" =~ ^(OPEN|MERGED|CLOSED)$ ]] && [[ "$_ps_b" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] && [[ "$_ps_h" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] ||
    _ps_die "$_ps_r#$_ps_n comes from a fork, or GitHub's answer is not usable"
  _ps_w=$(awk -F'\t' -v r="${_ps_r,,}" 'tolower($1) == r { print $2; exit }' <<<"$_ps_wts")
  _ps_set+="$_ps_r"$'\t'"$_ps_n"$'\t'"$_ps_st"$'\t'"$_ps_b"$'\t'"$_ps_h"$'\t'"${_ps_w:--}"$'\n'
  [ "$_ps_st" != OPEN ] || _ps_last_open="$_ps_r#$_ps_n"
  if [ "$_ps_n"$'\t'"$_ps_r" = "$_ps_latest" ]; then
    _ps_primary="$_ps_r#$_ps_n"
    [ "$_ps_st" = OPEN ] || _ps_latest_done=1
  fi
done < <(sort -n <<<"$_ps_refs")
if [ -n "$_ps_last_open" ] && { [ -z "$_ps_primary" ] || [ -n "${_ps_latest_done:-}" ]; }; then
  _ps_primary="$_ps_last_open"
fi
[ -n "$_ps_primary" ] || _ps_primary=$(tail -1 <<<"${_ps_set%$'\n'}" | awk -F'\t' '{ print $1 "#" $2 }')

case "$_ps_cmd" in
list)
  while IFS= read -r _ps_l; do
    IFS=$'\t' read -r _ps_r _ps_n _ <<<"$_ps_l"
    [ "$_ps_r#$_ps_n" = "$_ps_primary" ] && _ps_m=primary || _ps_m=-
    printf '%s\t%s\n' "$_ps_l" "$_ps_m"
  done <<<"${_ps_set%$'\n'}"
  ;;
diff)
  while IFS=$'\t' read -r _ps_r _ps_n _ _ps_b _ps_h _ps_w; do
    echo "=== $_ps_r#$_ps_n ($_ps_w) ==="
    _ps_sha=""
    if [ "$_ps_w" != - ] &&
      git -C "$_ps_w" fetch -q origin "+refs/heads/$_ps_b:refs/remotes/origin/$_ps_b" "+refs/heads/$_ps_h:refs/remotes/origin/$_ps_h" </dev/null >/dev/null 2>&1; then
      _ps_sha=$(git -C "$_ps_w" rev-parse --verify -q "refs/remotes/origin/$_ps_h^{commit}") || _ps_sha=""
      git -C "$_ps_w" diff "refs/remotes/origin/$_ps_b...refs/remotes/origin/$_ps_h" -- || _ps_die "$_ps_r#$_ps_n: git diff failed"
    else
      [ "$_ps_record" = 0 ] || _ps_at=$(_ps_head_base "$_ps_r" "$_ps_n") || _ps_at=""
      _ps_gh pr diff "$_ps_n" --repo "$_ps_r" </dev/null || _ps_die "$_ps_r#$_ps_n: the diff cannot be read"
      # Nothing moved while the diff was read, and the base is the one listed.
      if [ "$_ps_record" = 1 ]; then
        _ps_now=$(_ps_head_base "$_ps_r" "$_ps_n") || _ps_now=""
        [ "$_ps_at" != "$_ps_now" ] || [ "${_ps_at#* }" != "$_ps_b" ] || _ps_sha="${_ps_at%% *}"
      fi
    fi
    if [ "$_ps_record" = 1 ]; then
      [[ "$_ps_sha" =~ ^[0-9a-f]{40}$ ]] || _ps_die "$_ps_r#$_ps_n: its head commit cannot be read, or it changed during the review; read the diffs again"
      wz_append "$_ps_log" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|pr-reviewed|info|$_ps_r#$_ps_n $_ps_sha $_ps_b" ||
        _ps_die "$_ps_r#$_ps_n: the reviewed commit was not recorded"
    fi
  done <<<"${_ps_set%$'\n'}"
  ;;
comment)
  _ps_bad=""
  while IFS=$'\t' read -r _ps_r _ps_n _ps_st _; do
    [ "$_ps_st" = OPEN ] || continue
    if _ps_resp=$(_ps_gh api "repos/$_ps_r/issues/$_ps_n/comments" -F body=@"$_ps_file" </dev/null 2>/dev/null); then
      echo "posted $_ps_r#$_ps_n"
      _ps_id=$(printf '%s' "$_ps_resp" | jq -r '(.id // empty) | tostring' 2>/dev/null | grep -E '^[0-9]+$' | head -1) || _ps_id=""
      if [ -z "$_ps_id" ] || ! wz_append "$_ps_log" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|pr-review-comment|info|$(jq -nc \
        --arg repo "$_ps_r" --arg pr "$_ps_n" --argjson id "$_ps_id" '{repo: $repo, pr: ($pr | tonumber), id: $id}')"; then
        echo "pr-set: the comment on $_ps_r#$_ps_n was posted, but its number is not recorded in the log" >&2
      fi
    else
      _ps_bad+=" $_ps_r#$_ps_n"
    fi
  done <<<"${_ps_set%$'\n'}"
  [ -z "$_ps_bad" ] || _ps_die "the comment was not posted on:$_ps_bad"
  ;;
check-rows)
  _ps_bad=$(awk -F'\t' '
    NR == FNR { known["[" tolower($1) "]"] = 1; next }
    NF < 3 || $3 ~ /✅/ { next }
    { r = $2; sub(/^ +/, "", r); p = substr(r, 1, index(r, "]")); if (!(tolower(p) in known)) print $1 }
  ' <(printf '%s' "$_ps_set") "$_ps_file" | paste -sd, -)
  [ -z "$_ps_bad" ] || _ps_die "row(s) $_ps_bad: start the requirement with [owner/repo], the repository to change"
  # shellcheck source=pr-review-severity.sh
  source "$_PS_DIR/pr-review-severity.sh"
  pr_review_severity_resolve
  _ps_rows=$(pr_review_severity_rows "$_ps_file" "$PR_REVIEW_FIX_THRESHOLD") || exit 1
  _ps_bad=$(awk -F'\t' '
    NR == FNR { if ($3 == "MERGED") merged["[" tolower($1) "]"] = 1; next }
    $4 != "GAP" { next }
    { r = $7; sub(/^ +/, "", r); if (tolower(substr(r, 1, index(r, "]"))) in merged) print $2 }
  ' <(printf '%s' "$_ps_set") <(printf '%s\n' "$_ps_rows") | paste -sd, -)
  [ -z "$_ps_bad" ] || {
    echo "pr-set: MERGED_REPO: row(s) $_ps_bad need a change in a repository whose pull request is already merged; a person decides" >&2
    exit 3
  }
  ;;
esac
exit 0
