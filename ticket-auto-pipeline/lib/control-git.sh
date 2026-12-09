#!/usr/bin/env bash
# control-git.sh — the two names control-run scripts use for git
# (control-trust-audit, slice S8).
#
#   control_git <repo> <command> [args...]
#     A read-only git call on a fixed list of commands. Runs
#       git -C <repo> <command> ...
#     with no hook, no file-monitor program, no pager, no external diff
#     program, no textconv filter and no replace refs. Any command that is
#     not on the list is refused: one stderr line, exit 126, git is not run.
#     There is no setting that turns this off.
#
#   control_git_legacy [git args...]
#     `git "$@"` and nothing else: same arguments, environment and hooks as a
#     plain call. It exists so that every control-side write or network git
#     call (epic branch create, sync and push, a fetch, a plan commit) is
#     found by name. lib/tests/test-control-git-static.sh counts the calls per
#     file against a baseline that may only shrink.
#
# What control_git covers: a hook (core.hooksPath), a file-monitor program
# (core.fsmonitor), a pager, an external diff program (diff.external,
# GIT_EXTERNAL_DIFF), a textconv filter and refs/replace/* do not run or
# change the answer on a wrapped read, whatever the repository's own settings
# say.
#
# What it does NOT cover. This is not "safe git":
#   - The repository's own settings file is still read. Whoever writes it
#     chooses what `remote get-url` prints (the URL and any url.*.insteadOf
#     rewrite), which refs exist and what the objects say.
#   - The user's global git settings are kept on purpose, so
#     `remote get-url` prints what it printed before.
#   - No safe.directory is granted: a repository owned by another user is
#     refused by git exactly as with a plain call.
#   - No credential is passed and no network command is on the list. In a
#     partial clone a read does not fetch a missing object (GIT_NO_LAZY_FETCH,
#     git 2.45 and newer; an older git does not know the name): the read
#     fails where a plain call would have gone to the network.
#
# The list (from a census of what control-run scripts call):
#   rev-parse    any arguments
#   rev-list     any arguments
#   merge-base   any arguments
#   cat-file     only -e or -t
#   diff         needs --name-only or --quiet; never --output, --ext-diff,
#                --textconv
#   remote       only `remote get-url`
#   status       needs --porcelain
#   ls-files     any arguments
#   check-ref-format  any arguments (a name check; it reads no repository)
#   config       only `config --get <name>` (one value read)
#
# Sourceable library; sets no shell options. Safe under `set -eu`.

# Exit status of a refused call. git is not run.
CONTROL_GIT_REFUSED=126

# Also the mark of the real file: a caller that must tell the wrapper from a
# fail-closed stand-in of the same name asks for this function
# (fleet-dispatch.sh). A function, not a variable, so the environment cannot
# set it.
_control_git_refuse() {
  echo "control_git: refused: $1 (read-only commands only: rev-parse, rev-list, merge-base, cat-file -e|-t, diff --name-only|--quiet, remote get-url, status --porcelain, ls-files, check-ref-format, config --get)" >&2
  return "$CONTROL_GIT_REFUSED"
}

control_git() {
  if [ "$#" -lt 2 ]; then
    echo "control_git: usage: control_git <repo> <command> [args...]" >&2
    return 2
  fi
  local _cg_repo="$1" _cg_cmd="$2" _cg_a _cg_ok=0
  shift 2
  local -a _cg_extra=()
  case "$_cg_cmd" in
  rev-parse | rev-list | merge-base | ls-files | check-ref-format) ;;
  config)
    # Only `config --get <name>`: one value read, nothing else.
    if [ "$#" -ne 2 ] || [ "$1" != "--get" ]; then
      _control_git_refuse "config (only: config --get <name>)"
      return $?
    fi
    case "$2" in
    '' | -* | *[!A-Za-z0-9._-]*)
      _control_git_refuse "config --get with a name that is not a plain setting name"
      return $?
      ;;
    esac
    ;;
  cat-file)
    for _cg_a in "$@"; do
      case "$_cg_a" in
      -e | -t) _cg_ok=1 ;;
      -*)
        _control_git_refuse "cat-file $_cg_a"
        return $?
        ;;
      esac
    done
    if [ "$_cg_ok" -ne 1 ]; then
      _control_git_refuse "cat-file without -e or -t"
      return $?
    fi
    ;;
  diff)
    for _cg_a in "$@"; do
      case "$_cg_a" in
      --) break ;;
      --name-only | --quiet) _cg_ok=1 ;;
      --output | --output=* | --ext-diff | --textconv | --no-index)
        _control_git_refuse "diff $_cg_a"
        return $?
        ;;
      esac
    done
    if [ "$_cg_ok" -ne 1 ]; then
      _control_git_refuse "diff without --name-only or --quiet"
      return $?
    fi
    _cg_extra=(--no-ext-diff --no-textconv)
    ;;
  remote)
    if [ "${1:-}" != "get-url" ]; then
      _control_git_refuse "remote ${1:-}"
      return $?
    fi
    ;;
  status)
    for _cg_a in "$@"; do
      case "$_cg_a" in
      --) break ;;
      --porcelain | --porcelain=*) _cg_ok=1 ;;
      esac
    done
    if [ "$_cg_ok" -ne 1 ]; then
      _control_git_refuse "status without --porcelain"
      return $?
    fi
    ;;
  *)
    _control_git_refuse "'$_cg_cmd'"
    return $?
    ;;
  esac
  (
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_EXTERNAL_DIFF \
      GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND
    export GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 \
      GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat GIT_NO_LAZY_FETCH=1
    git -c core.hooksPath=/dev/null -c core.fsmonitor=false \
      -c core.pager=cat -c "pager.${_cg_cmd}=false" --no-pager \
      -C "$_cg_repo" "$_cg_cmd" ${_cg_extra[@]+"${_cg_extra[@]}"} "$@"
  )
}

control_git_legacy() {
  git "$@"
}
