#!/usr/bin/env bash
# env-carry.sh — the run of an environment ticket (environment-branches,
# design D7). Worker side: ticket-implement runs it, and it runs git.
#
# Usage:
#   env-carry.sh repo-check <TID> <repo path>    rc 0 ok; rc 3 refused
#   env-carry.sh apply <TID> --worktree W         rc 0 done; rc 4 conflict;
#                                                 rc 5 no env_carry or unreadable
#
# The ticket's environment is TICKET_ENV (the env file), else the ticket
# manifest's `env` field. The carry is the manifest's `env_carry` (written by
# lib/env-tickets.sh through set_ticket_env_carry): {source, repo, work, pr,
# commits: [{sha, subject}]}.
#
# repo-check: an environment ticket changes only a repo listed in
# REPO_ENV_BRANCHES whose list holds its environment. Any other repo, and
# one that is not the carry's own repo, is refused before a worktree is made:
#   stderr  an environment ticket changes only environment repos (<repo>)
#   log     IMPLEMENT|env-carry|fail|ENV_REPO_REFUSED <repo>
#           META|gate-stop|fail|ENV_REPO_REFUSED — an environment ticket changes only environment repos (<repo>)
# With no environment (not an environment ticket) it prints
# ENV_CARRY=none and returns 0: nothing to refuse.
#
# apply: in the worktree (branched from origin/<env> by the lookup), each
# commit of the carry, in order, with `git cherry-pick -x`. A commit already
# on the branch with a `(cherry picked from commit <sha>)` line is skipped,
# so a resume is safe; one that is empty on this branch (the change is there
# already) is skipped too. Any conflict stops (design D-E5): the cherry-pick
# is aborted and
#   log     IMPLEMENT|env-carry|fail|CHERRY_PICK_CONFLICT <sha12> files=<n>
#           META|gate-stop|fail|ENV_CHERRY_PICK_CONFLICT — <sha12> files=<n>
# A person resolves it; the agent never does. Done:
#   log     IMPLEMENT|env-carry|done|<repo> picked=<n> skipped=<m>
#   stdout  ENV_CARRY=done, ENV_CARRY_PICKED=<n>, ENV_CARRY_SKIPPED=<m>
# No or an unreadable env_carry, or a carry for another repo:
#   log     META|gate-stop|fail|ENV_CARRY_UNREADABLE — <why>
#
# Log lines go through plog.sh (LOG_FILE / TAP_LOG, as every worker step).
# Exit 2: usage.
#
# -e intentionally omitted: every failing command is handled where it runs.
set -o pipefail

_EC_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_EC_REFUSED="an environment ticket changes only environment repos"

source "$_EC_LIB/manifest-read.sh" >/dev/null 2>&1 || true
if ! declare -f repo_branch_for_ticket >/dev/null 2>&1 && [ -f "$_EC_LIB/env-branches.sh" ]; then
  source "$_EC_LIB/env-branches.sh" >/dev/null 2>&1 || true
fi

_ec_usage() {
  echo "Usage: env-carry.sh repo-check <TID> <repo path>" >&2
  echo "       env-carry.sh apply <TID> --worktree W" >&2
  exit 2
}

_ec_plog() { bash "$_EC_LIB/plog.sh" "$@" >/dev/null 2>&1 || true; }

# _ec_env <TID> — the ticket's environment, or nothing.
_ec_env() {
  local env="${TICKET_ENV:-}"
  if [ -z "$env" ] && declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    env=$(get_ticket_manifest_field "$1" env 2>/dev/null) || env=""
    [ "$env" != null ] || env=""
  fi
  printf '%s\n' "$env"
}

_ec_refuse() {
  echo "$_EC_REFUSED ($1)" >&2
  _ec_plog IMPLEMENT env-carry fail "ENV_REPO_REFUSED $1"
  _ec_plog META gate-stop fail "ENV_REPO_REFUSED — $_EC_REFUSED ($1)"
  return 3
}

_ec_unreadable() {
  echo "env-carry: $1" >&2
  _ec_plog META gate-stop fail "ENV_CARRY_UNREADABLE — $1"
  return 5
}

# _ec_carry <TID> — the env_carry object, or rc 1.
_ec_carry() {
  local carry
  declare -f get_ticket_manifest_field >/dev/null 2>&1 || return 1
  carry=$(get_ticket_manifest_field "$1" env_carry 2>/dev/null) || return 1
  jq -e 'type == "object" and (.repo | type == "string") and (.commits | type == "array" and length > 0)
    and all(.commits[]; (.sha | type == "string" and test("^[0-9a-f]{40}$")))' <<<"$carry" >/dev/null 2>&1 ||
    return 1
  printf '%s\n' "$carry"
}

# _ec_repo_check <TID> <path> [quiet] — rc 0 ok, 3 refused.
_ec_repo_check() {
  local tid="$1" path="$2" env slug carry carry_repo branches
  env=$(_ec_env "$tid")
  if [ -z "$env" ]; then
    echo "ENV_CARRY=none"
    return 0
  fi
  if ! declare -f env_repo_listed >/dev/null 2>&1; then
    echo "env-carry: env-branches.sh is not loaded; the repo cannot be judged" >&2
    _ec_refuse "$(basename "$path")"
    return 3
  fi
  slug=$(env_repo_slug "$(basename "${path%/}")")
  # No pipe into `grep -q` here: under pipefail a match on an earlier line
  # can end grep while the list is still being written, and the writer's
  # SIGPIPE would then read as "not listed".
  branches=$(env_repo_branches "$slug") || branches=""
  if ! env_repo_listed "$slug" || ! grep -qxF -- "$env" <<<"$branches"; then
    _ec_refuse "$slug"
    return 3
  fi
  # The carry names one repo (design D-E3): another listed repo is refused too.
  if carry=$(_ec_carry "$tid"); then
    carry_repo=$(jq -r '.repo' <<<"$carry")
    if [ "$(env_repo_slug "$carry_repo")" != "$slug" ]; then
      _ec_refuse "$slug"
      return 3
    fi
  fi
  echo "ENV_REPO_OK=$slug"
  echo "ENV_REPO_BASE=$env"
  return 0
}

_ec_apply() {
  local tid="$1" wt="$2" env carry slug work sha picked=0 skipped=0 files
  [ -d "$wt" ] || {
    echo "env-carry: no worktree at $wt" >&2
    return 5
  }
  env=$(_ec_env "$tid")
  [ -n "$env" ] || {
    _ec_unreadable "$tid has no environment (TICKET_ENV, manifest env)"
    return 5
  }
  _ec_repo_check "$tid" "$wt" >/dev/null || return 3
  carry=$(_ec_carry "$tid") || {
    _ec_unreadable "$tid has no readable env_carry"
    return 5
  }
  slug=$(env_repo_slug "$(basename "${wt%/}")")
  work=$(jq -r '.work // ""' <<<"$carry")
  # The commits are on the work branch: fetch it (best effort, the commits
  # may be here already).
  if [ -n "$work" ]; then
    GIT_TERMINAL_PROMPT=0 git -C "$wt" fetch -q origin "$work" >/dev/null 2>&1 || true
  fi
  while IFS= read -r sha; do
    [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || continue
    if [ -n "$(git -C "$wt" log -F --grep="(cherry picked from commit $sha)" --format=%H HEAD 2>/dev/null)" ]; then
      skipped=$((skipped + 1))
      continue
    fi
    if git -C "$wt" cherry-pick -x "$sha" >/dev/null 2>&1; then
      picked=$((picked + 1))
      continue
    fi
    files=$(git -C "$wt" diff --name-only --diff-filter=U 2>/dev/null | grep -c .)
    if [ "$files" -eq 0 ] && [ -z "$(git -C "$wt" status --porcelain --untracked-files=no 2>/dev/null)" ] &&
      git -C "$wt" cherry-pick --skip >/dev/null 2>&1; then
      # Empty here: the change is on this branch already.
      skipped=$((skipped + 1))
      continue
    fi
    git -C "$wt" cherry-pick --abort >/dev/null 2>&1 || true
    _ec_plog IMPLEMENT env-carry fail "CHERRY_PICK_CONFLICT ${sha:0:12} files=$files"
    _ec_plog META gate-stop fail "ENV_CHERRY_PICK_CONFLICT — ${sha:0:12} files=$files"
    echo "env-carry: $sha does not apply cleanly on $env ($files file(s) in conflict); aborted, a person resolves it" >&2
    return 4
  done < <(jq -r '.commits[].sha' <<<"$carry")
  _ec_plog IMPLEMENT env-carry done "$slug picked=$picked skipped=$skipped"
  echo "ENV_CARRY=done"
  echo "ENV_CARRY_PICKED=$picked"
  echo "ENV_CARRY_SKIPPED=$skipped"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  _ec_cmd="${1:-}"
  [ "$#" -eq 0 ] || shift
  case "$_ec_cmd" in
  repo-check)
    [ $# -eq 2 ] || _ec_usage
    _ec_repo_check "$1" "$2"
    exit $?
    ;;
  apply)
    [ $# -eq 3 ] && [ "$2" = --worktree ] || _ec_usage
    _ec_apply "$1" "$3"
    exit $?
    ;;
  *) _ec_usage ;;
  esac
fi
