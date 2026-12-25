#!/usr/bin/env bash
# env-branches.sh — repositories whose branches are environments
# (environment-branches, design D3; interface contract section 1).
#
# REPO_ENV_BRANCHES lists the repositories whose branches are environments,
# not a release flow: `repo=work:env2[:env3…][,repo=…]`, 2 to 8 branches per
# repo. The first branch is the repo's work branch: a ticket works there, and
# the other branches get the change later, by cherry-pick, in their own
# tickets. Empty or unset means "no environment repos": every answer below is
# then today's single base.
#
# One lookup answers "which branch does this ticket use in this repo":
#   repo_branch_for_ticket <repo> [--base B] [--source S] [--env E]
# in this order, first match wins:
#   1. S=flag: the flag's branch (B).
#   2. The repo is listed, E is set and E is in the repo's list: E.
#   3. The repo is listed: its work branch.
#   4. Otherwise: B (the epic directive's branch or the project default).
#
# Sourceable, no `set -e`, no git, no jq, no other file sourced, so that
# ticket-planner ships a byte-identical copy (scripts/tests/test-shared-copies.sh).
# fleetd's Python twin is fleet-controller/fleetd/env_branches.py; both run
# every row of lib/tests/fixtures/env-branches/{table,parse}.tsv.
#
# Functions:
#   env_branches_parse [<value>]        parse (default $REPO_ENV_BRANCHES),
#                                       memoised per value; sets ENV_BRANCHES_REPOS
#   env_repo_slug <path|owner/name|name>
#   env_repo_listed <repo>              rc 0 listed, else 1
#   env_repo_branches <repo>            one per line, work branch first; rc 1 not listed
#   env_repo_work_branch <repo>         rc 1 not listed
#   env_repo_other_branches <repo>      rc 1 not listed
#   env_branch_known <branch>           rc 0 when in any repo's list
#   repo_branch_for_ticket <repo> [--base B] [--source S] [--env E]
#                                       rc 2 (nothing printed): not listed, empty B
#   repo_base_ref_for_worktree <worktree path>
#   env_branch_context_load <log file>  BASE_BRANCH, INTEGRATION_BRANCH,
#                                       BRANCH_SOURCE, TICKET_ENV from the log's
#                                       last META|branch-context line; rc 1 none

# Parse state. -g: the file may be sourced inside a function.
declare -gA _ENV_BR_TABLE 2>/dev/null || true
declare -g _ENV_BR_PARSED="${_ENV_BR_PARSED:-}"
declare -g _ENV_BR_PARSED_VALUE="${_ENV_BR_PARSED_VALUE:-}"
declare -g _ENV_BR_WARNED="${_ENV_BR_WARNED:-}"
declare -g ENV_BRANCHES_REPOS="${ENV_BRANCHES_REPOS:-}"
declare -g _ENV_BR_ROW=""

# Branch-name rules of branch-directive-check.sh's _validate_branch_name,
# copied here so this file sources nothing.
_env_br_branch_ok() {
  local b="$1"
  [ -n "$b" ] || return 1
  [[ "$b" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || return 1
  case "$b" in
  *..* | *//* | */ | *.lock | *@\{*) return 1 ;;
  esac
  return 0
}

# _env_br_lower <text>: lower case, ASCII only (LC_ALL=C safe).
_env_br_lower() {
  printf '%s' "$1" | tr 'A-Z' 'a-z'
}

_env_br_warn() {
  local entry="$1" reason="$2"
  printf 'env-branches: REPO_ENV_BRANCHES entry '\''%s'\'' ignored: %s\n' \
    "${entry:0:80}" "$reason" >&2
}

env_branches_parse() {
  local value
  if [ "$#" -ge 1 ]; then value="$1"; else value="${REPO_ENV_BRANCHES:-}"; fi
  if [ "$_ENV_BR_PARSED" = 1 ] && [ "$_ENV_BR_PARSED_VALUE" = "$value" ]; then
    return 0
  fi
  _ENV_BR_TABLE=()
  ENV_BRANCHES_REPOS=""
  _ENV_BR_PARSED=1
  _ENV_BR_PARSED_VALUE="$value"
  # Warn once per process and value.
  local warn=1 marker
  marker="$(printf '%s' "$value" | cksum)"
  case " $_ENV_BR_WARNED " in *" $marker "*) warn=0 ;; esac
  _ENV_BR_WARNED="$_ENV_BR_WARNED $marker"

  local -a entries=() branches=()
  local entry repo key rest b reason seen n
  local IFS=','
  read -r -a entries <<<"$value"
  IFS=$' \t\n'
  for entry in "${entries[@]}"; do
    # Surrounding blanks removed; an empty entry is skipped silently.
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%"${entry##*[![:space:]]}"}"
    [ -n "$entry" ] || continue
    reason=""
    if [[ "$entry" != *=* ]]; then
      reason="no '='"
    else
      repo="${entry%%=*}"
      rest="${entry#*=}"
      if [ -z "$repo" ]; then
        reason="empty repo name"
      elif ! [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
        reason="bad repo name"
      else
        branches=()
        IFS=':'
        read -r -a branches <<<"$rest"
        IFS=$' \t\n'
        # A trailing ':' leaves an empty last field that read drops; count it.
        [[ "$rest" == *: ]] && branches+=("")
        n="${#branches[@]}"
        if [ "$n" -lt 2 ]; then
          reason="fewer than 2 branches"
        elif [ "$n" -gt 8 ]; then
          reason="more than 8 branches"
        else
          seen=" "
          for b in "${branches[@]}"; do
            if ! _env_br_branch_ok "$b"; then
              reason="bad branch name '$b'"
              break
            fi
            case "$seen" in *" $b "*)
              reason="duplicate branch '$b'"
              break
              ;;
            esac
            seen="$seen$b "
          done
        fi
        if [ -z "$reason" ]; then
          key="$(_env_br_lower "$repo")"
          if [ -n "${_ENV_BR_TABLE[$key]+x}" ]; then
            reason="repo listed twice"
          else
            _ENV_BR_TABLE["$key"]="${branches[*]}"
          fi
        fi
      fi
    fi
    if [ -n "$reason" ] && [ "$warn" = 1 ]; then
      _env_br_warn "$entry" "$reason"
    fi
  done
  if [ "${#_ENV_BR_TABLE[@]}" -gt 0 ]; then
    ENV_BRANCHES_REPOS="$(printf '%s\n' "${!_ENV_BR_TABLE[@]}" | LC_ALL=C sort | tr '\n' ' ')"
    ENV_BRANCHES_REPOS="${ENV_BRANCHES_REPOS% }"
  fi
  return 0
}

env_repo_slug() {
  local s="$1"
  while [[ "$s" == */ ]]; do s="${s%/}"; done
  s="${s##*/}"
  s="${s%.git}"
  _env_br_lower "$s"
  printf '\n'
}

# _env_br_row <repo>: sets _ENV_BR_ROW to the repo's branches, space-separated;
# rc 1 not listed. Runs in the caller's shell, so the parse is memoised there.
_env_br_row() {
  env_branches_parse
  _ENV_BR_ROW=""
  local key
  key="$(env_repo_slug "$1")"
  [ -n "$key" ] || return 1
  [ -n "${_ENV_BR_TABLE[$key]+x}" ] || return 1
  _ENV_BR_ROW="${_ENV_BR_TABLE[$key]}"
}

env_repo_listed() {
  _env_br_row "$1"
}

env_repo_branches() {
  local b
  _env_br_row "$1" || return 1
  for b in $_ENV_BR_ROW; do printf '%s\n' "$b"; done
}

env_repo_work_branch() {
  _env_br_row "$1" || return 1
  printf '%s\n' "${_ENV_BR_ROW%% *}"
}

env_repo_other_branches() {
  local b first=1
  _env_br_row "$1" || return 1
  for b in $_ENV_BR_ROW; do
    if [ "$first" = 1 ]; then
      first=0
      continue
    fi
    printf '%s\n' "$b"
  done
}

env_branch_known() {
  env_branches_parse
  local want="$1" key b
  [ -n "$want" ] || return 1
  for key in "${!_ENV_BR_TABLE[@]}"; do
    for b in ${_ENV_BR_TABLE[$key]}; do
      [ "$b" = "$want" ] && return 0
    done
  done
  return 1
}

repo_branch_for_ticket() {
  local repo="${1:-}"
  shift || true
  local base="${BASE_BRANCH:-}" source="${BRANCH_SOURCE:-}" env="${TICKET_ENV:-}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --base)
      base="${2:-}"
      shift 2 || shift
      ;;
    --source)
      source="${2:-}"
      shift 2 || shift
      ;;
    --env)
      env="${2:-}"
      shift 2 || shift
      ;;
    *) shift ;;
    esac
  done
  # 1. The flag's branch.
  if [ "$source" = flag ] && [ -n "$base" ]; then
    printf '%s\n' "$base"
    return 0
  fi
  local b
  if _env_br_row "$repo"; then
    # 2. The ticket's environment, when it is in this repo's list.
    if [ -n "$env" ]; then
      for b in $_ENV_BR_ROW; do
        if [ "$b" = "$env" ]; then
          printf '%s\n' "$b"
          return 0
        fi
      done
    fi
    # 3. The repo's work branch.
    printf '%s\n' "${_ENV_BR_ROW%% *}"
    return 0
  fi
  # 4. The ticket's base.
  [ -n "$base" ] || return 2
  printf '%s\n' "$base"
}

repo_base_ref_for_worktree() {
  local wt="${1:-}" b
  while [[ "$wt" == */ ]]; do wt="${wt%/}"; done
  env_branches_parse
  b="$(repo_branch_for_ticket "${wt##*/}")" || return 2
  printf 'origin/%s\n' "$b"
}

# env_branch_context_load <log file>: for a script with no env file. Reads the
# last META|branch-context line by key; a field the line lacks (an older log
# has no env=) is set empty.
env_branch_context_load() {
  local log_view="$1" line rec field k v
  [ -n "$log_view" ] && [ -f "$log_view" ] && [ -r "$log_view" ] || return 1
  # The caller gives a view: the name worker-zone.sh's wz_view gave it (this
  # file sources nothing). Without a deployment file that is the log's name.
  line="$(grep '^[^|]*|META|branch-context|info|' "$log_view" 2>/dev/null | tail -1)"
  [ -n "$line" ] || return 1
  rec="${line#*|META|branch-context|info|}"
  local _b="" _i="" _s="" _e=""
  local -a fields=()
  local IFS=';'
  read -r -a fields <<<"$rec"
  IFS=$' \t\n'
  for field in "${fields[@]}"; do
    k="${field%%=*}"
    v="${field#*=}"
    [ "$k" = "$field" ] && continue
    case "$k" in
    base) _b="$v" ;;
    integration) _i="$v" ;;
    source) _s="$v" ;;
    env) _e="$v" ;;
    esac
  done
  BASE_BRANCH="$_b"
  INTEGRATION_BRANCH="$_i"
  BRANCH_SOURCE="$_s"
  TICKET_ENV="$_e"
  return 0
}
