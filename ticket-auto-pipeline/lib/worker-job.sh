#!/usr/bin/env bash
# worker-job.sh — the one program control has the spawner run in a worker's
# repository (two-user-split, slice P6).
#
# In a two-user deployment control starts no git that writes, that uses the
# network or that reads a working tree: the repository's settings name
# programs (a hook, a filter, a credential helper), and those are the
# worker's. lib/control-git.sh asks the spawner for
#
#   /bin/bash <this file> <job> [argument...]
#
# as the worker, with no standard input, in the repository's own folder. The
# rows for the spawner's allow-list are in docs/worker-jobs.tsv of this
# plugin; lib/tests/test-worker-job.sh holds the two equal.
#
#   check                 prints `worker-job 1 UID`: fleetd's self-check
#   read COMMAND ...      control_git . COMMAND ... : the read-only list of
#                         control-git.sh, with its refusals (126, 125)
#   git ARGUMENTS         git, in one of these forms and no other:
#       fetch origin [BRANCH --quiet]
#       ls-remote origin refs/heads/BRANCH
#       branch BRANCH origin/BASE
#       branch -D BRANCH
#       push [--no-verify] origin BRANCH
#       checkout BRANCH                  run as `checkout BRANCH --`: the
#                                        name is never read as a file
#       merge origin/BASE
#       merge --abort
#       worktree remove PATH --force     PATH in a .ticket-auto/worktrees
#       worktree prune
#       add -f -- DIR                    DIR in an openspec/changes
#       commit -q -m TEXT -- DIR
#   rm-worktrees TICKET   removes ./TICKET, in a .ticket-auto/worktrees
#   scrub                 playwright-scrub.sh, in the tickets root
#
# A BRANCH is a plain name: no option, no refspec (`+`, `:`), no `..`. Exit
# 126: not one of these, nothing was run. Else the program's own exit code.
#
# The forms keep a mistake in control from becoming another command. They
# protect nothing from the worker, who can run any of this himself.

set -u

_wj_lib="$(cd -P -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=control-git.sh
source "$_wj_lib/control-git.sh"

_wj_refuse() {
  echo "worker-job: refused: $1; nothing was run" >&2
  exit 126
}

_wj_branch() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._/@#=,%+-]*$ && "$1" != *..* ]]
}

# _wj_below <path> <parent>: the path is inside a folder `parent`, named
# without a step up.
_wj_below() {
  [[ "/$1" == *"/$2/"?* && "/$1/" != */../* && "$1" != -* ]]
}

# _wj_git_form <git arguments>: 0 when they are one of the forms above.
_wj_git_form() {
  case "$#:$1 ${2:-}" in
  "2:fetch origin" | "2:merge --abort" | "2:worktree prune") return 0 ;;
  "4:fetch origin") _wj_branch "$3" && [ "$4" = --quiet ] ;;
  "3:ls-remote origin") [[ "$3" == refs/heads/* ]] && _wj_branch "${3#refs/heads/}" ;;
  "3:branch -D" | "3:push origin") _wj_branch "$3" ;;
  "3:branch "*) _wj_branch "$2" && [[ "$3" == origin/* ]] && _wj_branch "$3" ;;
  "4:push --no-verify") [ "$3" = origin ] && _wj_branch "$4" ;;
  "2:checkout "*) _wj_branch "$2" ;;
  "2:merge origin/"*) _wj_branch "$2" ;;
  "4:worktree remove") _wj_below "$3" .ticket-auto/worktrees && [ "$4" = --force ] ;;
  "4:add -f") [ "$3" = -- ] && _wj_below "$4" openspec/changes ;;
  "6:commit -q") [ "$3" = -m ] && [ "$5" = -- ] && _wj_below "$6" openspec/changes ;;
  *) return 1 ;;
  esac
}

# The process that answers for control must not be control's.
if control_git_two_user; then
  _wj_refuse "this user is not the worker of the deployment"
fi

_wj_job="${1:-}"
[ "$#" -eq 0 ] || shift
case "$_wj_job:$#" in
check:0)
  echo "worker-job 1 $EUID"
  ;;
read:0 | git:0)
  _wj_refuse "$_wj_job without a command"
  ;;
read:*)
  control_git . "$@"
  ;;
git:*)
  _wj_git_form "$@" || _wj_refuse "git $1 in this form"
  export GIT_TERMINAL_PROMPT=0
  # With `--` after it git reads the name as a branch only. Without, a name
  # that is a tracked file and no branch is restored from the index.
  [ "$1" != checkout ] || set -- "$@" --
  exec git "$@"
  ;;
rm-worktrees:1)
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ && "$(pwd -P)" == */.ticket-auto/worktrees ]] ||
    _wj_refuse "rm-worktrees outside a .ticket-auto/worktrees, or with no ticket id"
  exec rm -rf -- "./$1"
  ;;
scrub:0)
  exec bash "$_wj_lib/playwright-scrub.sh"
  ;;
*)
  _wj_refuse "no such job"
  ;;
esac
