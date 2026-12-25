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
#     In a two-user deployment control starts no git here: see below.
#
# What control_git covers: a hook (core.hooksPath), a file-monitor program
# (core.fsmonitor), a pager, an external diff program (diff.external,
# GIT_EXTERNAL_DIFF), a textconv filter and refs/replace/* do not run or
# change the answer on a wrapped read, whatever the repository's own settings
# say.
#
# Inherited environment. A wrapped call does not see these names from its
# caller: GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, GIT_COMMON_DIR,
# GIT_OBJECT_DIRECTORY, GIT_ALTERNATE_OBJECT_DIRECTORIES, GIT_NAMESPACE,
# GIT_ATTR_SOURCE, GIT_CONFIG, GIT_CONFIG_PARAMETERS, GIT_CONFIG_COUNT,
# GIT_CONFIG_KEY_<n>, GIT_CONFIG_VALUE_<n>, GIT_EXTERNAL_DIFF, GIT_SSH,
# GIT_SSH_COMMAND, GIT_PROXY_COMMAND. No control-run caller sets one of
# them. Kept, as the operator's own: GIT_CONFIG_GLOBAL, GIT_CONFIG_SYSTEM,
# GIT_CONFIG_NOSYSTEM and the GIT_TRACE names.
#
# What it does NOT cover. This is not "safe git":
#   - The repository's own settings file is still read. Whoever writes it
#     chooses what `remote get-url` prints (the URL and any url.*.insteadOf
#     rewrite), which refs exist and what the objects say.
#   - The user's global git settings are kept on purpose, so
#     `remote get-url` prints what it printed before.
#   - No safe.directory is granted with one Linux user: a repository owned
#     by another user is refused by git exactly as with a plain call.
#   - No credential is passed and no network command is on the list. In a
#     partial clone a read does not fetch a missing object (GIT_NO_LAZY_FETCH,
#     git 2.45 and newer; an older git does not know the name): the read
#     fails where a plain call would have gone to the network.
#
# The list. Each command is held to the exact forms a census of the
# control-run scripts found: the command, the options named here, and words
# that do not start with `-`. Every other option is refused: an option that
# writes a file, one that starts a program, one a later git adds. An option
# word is compared whole with the list (never as part of a longer word). A
# word that comes from data and starts with `-` is refused as an unknown
# option; after `--` only paths follow.
#   rev-parse    [--verify] [-q|--quiet] [--abbrev-ref] [--git-dir]
#                [--git-common-dir] [--show-toplevel] [--is-bare-repository]
#                [--is-inside-work-tree] <name>...
#   rev-list     --count <range>            (exactly this)
#   merge-base   [--is-ancestor] <a> <b>    (exactly two names)
#   cat-file     -e <object> | -t <object>
#   check-ref-format  --branch <name>       (a name check; reads no repository)
#   remote       get-url <remote>
#   config       --get <plain setting name> (one value read)
#   ls-files     [--others] [--ignored] [--exclude-standard] [-- <path>...]
#   diff         --name-only|--quiet [--cached] [--no-renames]
#                [<a> <b> | <a>..<b> | <a>...<b>] [-- <path>...]
#   status       --porcelain [--ignored] [--untracked-files=no] [-- <path>...]
#
# Commands that read the working tree, and the repository's own programs.
#   `status`, and a `diff` that is not of the index (`--cached`) and not
#   between two commits followed by `--`, hash working files. Two things
#   follow from that.
#   1. A filter. git runs a clean or process filter
#      (filter.<name>.clean|process) to hash a file, and the repository's own
#      settings name the program. No option switches filters off without
#      changing the answer. So before such a call the wrapper reads the
#      settings, and when the repository's own configuration (scope local or
#      worktree, included files too) defines a clean or process filter, the
#      call is refused: one stderr line, exit 125, git is not run on the
#      tree. No allowed form runs a smudge filter, a textconv or diff
#      program or a merge driver, so those settings do not refuse
#      (lib/tests/test-control-git.sh plants each one). A filter defined
#      only in the user's global or the system configuration (git-lfs
#      installed for the user) is the operator's own and is allowed. A
#      settings read that fails is a refusal too (git older than 2.26 has no
#      --show-scope). The check and the call are two processes: a writer of
#      the settings file between them is not stopped (same Linux user today).
#   2. The index. To answer exactly, git compares each tracked file's
#      timestamp with the index and re-hashes a file whose timestamp moved;
#      a plain call then stores the new timestamps in the repository's index
#      file. The wrapper never writes there: a working-tree read runs against
#      a private copy of the index (mode 0600, in a new 0700 folder under
#      ${TMPDIR:-/tmp}, GIT_INDEX_FILE for that one call, removed after it,
#      also when the call fails). The answer is the one plain git gives; the
#      repository's index stays as it was, so a file whose timestamp moved
#      is hashed again on every wrapped read. A copy that cannot be made,
#      or is not done at the time limit below, is a refusal (exit 125). A
#      split index is read through its shared file
#      in the repository and is never written (core.splitIndex=false for the
#      call).
#   `status` and a working-tree `diff` also get --ignore-submodules=dirty,
#   because git starts a second git inside each submodule, under settings
#   this check does not read: a submodule at another commit is still
#   reported, changed or new files inside a submodule are not.
#
# Time limit. Each wrapped call runs under `timeout` (when the host has it)
# with a fixed limit of 120 seconds; a call that is still running then is
# stopped and reads as "not read": one stderr line, exit 125. A settings
# file can name an included file that never answers, and without a limit a
# read of such a repository would wait for ever.
#
# Exit 125 therefore means "not read" for one of: the repository's own clean
# or process filter, settings that cannot be read, an index copy that cannot
# be made, the time limit. A caller never takes it as "clean".
#
# Two Linux users (two-user-split, slice P6). With the root-owned deployment
# file present, and for control's process only (`wz_on`; the worker's own
# process keeps everything above and below as it is):
#   - control_git_legacy has the spawner run the call as the worker, through
#     lib/worker-job.sh, which holds each call to the exact forms control
#     uses. Control starts no git. Exit code and output are the git's own.
#   - control_git for a working-tree read does the same. The check for a
#     filter and the read are two processes: as control, a worker that
#     writes the settings between them would have its program run as control.
#   - every other read runs as control with `-c safe.directory=` for that one
#     call: the folder itself and the top of its repository, never a pattern.
#     No transport is allowed, so a missing object starts no program named as
#     a remote, whatever the version of git. GIT_ALLOW_PROTOCOL is a list of
#     names that the repository's `protocol.*.allow` cannot widen, and git
#     has no word for "none": a fixed name is a name a remote can have
#     (`none::x` starts the repository's alias `remote-none`), and so is the
#     empty one (`::x`). The one name allowed is therefore random, made for
#     each call.
#   - Exit 125 then also means: the spawner did not run the job, its answer
#     was cut (32 KiB; a cut read is never a whole one), or what a write did
#     is not known. Such a write is not repeated. Its effect is looked up
#     (`ls-remote` for a push, the ref for the others), and when that shows
#     it done the call is a success.
#
# Sourceable library; sets no shell options. Safe under `set -eu`.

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
    wz_on() { ! _wz_absent 2>/dev/null; }
    wz_spawner() { return 127; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# Exit status of a refused call. git is not run.
CONTROL_GIT_REFUSED=126

# Exit status of a call that was not read: a working-tree read of a
# repository that names its own clean or process filter, settings or an index
# copy that could not be read, or the time limit. The caller takes its
# "cannot read" branch.
CONTROL_GIT_TREE_REFUSED=125

# Seconds a wrapped call may run. Set here on every source, so the
# environment cannot change it; only this file's own test assigns another
# value after sourcing.
CONTROL_GIT_TIME_LIMIT=120

# Seconds a job of the worker may run: a write or network call, the look-up
# of a push that is not known, and a read (its own limit is the one above).
# The first two together stay well below the 300 seconds that fleetd gives
# fleet-dispatch.sh: a helper stopped in between reports nothing. That holds
# for one call and its look-up only. A caller that runs several jobs in one
# helper (ensure_epic_branch: a fetch, a branch and a push, per repository)
# can pass the 300 seconds, so it must not rely on its own clean-up running.
CONTROL_GIT_JOB_LIMIT=180
_CONTROL_GIT_LOOKUP_LIMIT=30
_CONTROL_GIT_READ_JOB_LIMIT=150

# zsh has no BASH_SOURCE; there `$0` is the file being sourced.
_CONTROL_GIT_LIB="${BASH_SOURCE[0]:-$0}"
case "$_CONTROL_GIT_LIB" in */*) _CONTROL_GIT_LIB="${_CONTROL_GIT_LIB%/*}" ;; *) _CONTROL_GIT_LIB=. ;; esac
_CONTROL_GIT_LIB=$(CDPATH='' cd -P -- "$_CONTROL_GIT_LIB" 2>/dev/null && pwd -P) || _CONTROL_GIT_LIB=""

# Also the mark of the real file: a caller that must tell the wrapper from a
# fail-closed stand-in of the same name asks for this function
# (fleet-dispatch.sh). A function, not a variable, so the environment cannot
# set it.
_control_git_refuse() {
  # The text may hold a word that came from data: plain characters only.
  local _cgf_what
  _cgf_what=$(LC_ALL=C tr -c 'A-Za-z0-9 ._,:=()|<>/-' '?' <<<"${1:0:160}")
  echo "control_git: refused: ${_cgf_what%\?} is not on the read-only list (lib/control-git.sh); nothing was run" >&2
  return "$CONTROL_GIT_REFUSED"
}

# _control_git_safe <folder> — add to _cgr_pre the folders git may compare
# with safe.directory: the folder itself (a git folder: `.git`, one in
# `.git/modules` or `.git/worktrees`, a bare repository) and the nearest one
# upward that holds a `.git`. A folder that cannot be entered adds nothing;
# git then gives its own answer.
_control_git_safe() {
  local _cgo_start _cgo_dir
  _cgo_start=$(CDPATH='' cd -P -- "${1:-.}" 2>/dev/null && pwd -P) || return 0
  _cgr_pre+=(-c "safe.directory=$_cgo_start")
  _cgo_dir="$_cgo_start"
  while [ -n "$_cgo_dir" ] && [ ! -e "$_cgo_dir/.git" ]; do
    case "$_cgo_dir" in */*) _cgo_dir="${_cgo_dir%/*}" ;; *) _cgo_dir="" ;; esac
  done
  if [ -n "$_cgo_dir" ] && [ "$_cgo_dir" != "$_cgo_start" ]; then
    _cgr_pre+=(-c "safe.directory=$_cgo_dir")
  fi
}

# _control_git_run_with <private index or ""> <repo> <command> [args...] —
# the one hardened call.
_control_git_run_with() {
  local _cgr_index="$1" _cgr_repo="$2" _cgr_cmd="$3"
  shift 3
  (
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY \
      GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE GIT_ATTR_SOURCE \
      GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT \
      GIT_EXTERNAL_DIFF GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND
    # GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n> may stay: without
    # GIT_CONFIG_COUNT git reads none of them.
    export GIT_NO_REPLACE_OBJECTS=1 GIT_OPTIONAL_LOCKS=0 \
      GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat GIT_NO_LAZY_FETCH=1
    _cgr_pre=()
    if [ -n "$_cgr_index" ]; then
      export GIT_INDEX_FILE="$_cgr_index"
      _cgr_pre=(-c core.splitIndex=false)
    fi
    if wz_on; then
      GIT_ALLOW_PROTOCOL=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || :
      if [ "${#GIT_ALLOW_PROTOCOL}" -ne 32 ]; then
        echo "control_git: not read: ${_cgr_cmd}: no random name could be made (/dev/urandom)" >&2
        exit "$CONTROL_GIT_TREE_REFUSED"
      fi
      export GIT_ALLOW_PROTOCOL
      _control_git_safe "$_cgr_repo"
    fi
    _cgr_limit=()
    if command -v timeout >/dev/null 2>&1; then
      _cgr_limit=(timeout -k 5 "$CONTROL_GIT_TIME_LIMIT")
    fi
    _cgr_rc=0
    ${_cgr_limit[@]+"${_cgr_limit[@]}"} git -c core.hooksPath=/dev/null -c core.fsmonitor=false \
      ${_cgr_pre[@]+"${_cgr_pre[@]}"} \
      -c core.pager=cat -c "pager.${_cgr_cmd}=false" --no-pager \
      -C "$_cgr_repo" "$_cgr_cmd" "$@" || _cgr_rc=$?
    if [ "${#_cgr_limit[@]}" -gt 0 ] && { [ "$_cgr_rc" -eq 124 ] || [ "$_cgr_rc" -eq 137 ]; }; then
      echo "control_git: not read: ${_cgr_cmd} was stopped at the time limit of ${CONTROL_GIT_TIME_LIMIT} seconds" >&2
      exit "$CONTROL_GIT_TREE_REFUSED"
    fi
    exit "$_cgr_rc"
  )
}

# _control_git_run <repo> <command> [args...]
_control_git_run() {
  _control_git_run_with "" "$@"
}

# _control_git_tree_guard <repo> <what> — 0 when a working-tree read may run.
_control_git_tree_guard() {
  local _cgt_out _cgt_rc=0 _cgt_hit
  _cgt_out=$(_control_git_run "$1" config --show-scope --get-regexp \
    '^filter\..*\.(clean|process)$' 2>/dev/null) || _cgt_rc=$?
  if [ "$_cgt_rc" -eq "$CONTROL_GIT_TREE_REFUSED" ]; then
    echo "control_git: not read: $2 reads the working tree and the read of the repository's settings was stopped at the time limit of ${CONTROL_GIT_TIME_LIMIT} seconds" >&2
    return "$CONTROL_GIT_TREE_REFUSED"
  fi
  if [ "$_cgt_rc" -ne 0 ] && [ "$_cgt_rc" -ne 1 ]; then
    # Not a repository at all: nothing of a repository can run, and the
    # command itself gives the caller git's own answer.
    _control_git_run "$1" rev-parse --git-dir >/dev/null 2>&1 || return 0
    echo "control_git: refused: $2 reads the working tree and the repository's settings could not be read (exit ${_cgt_rc}); the working tree was not read" >&2
    return "$CONTROL_GIT_TREE_REFUSED"
  fi
  _cgt_hit=$(awk -F'\t' '$1 == "local" || $1 == "worktree" { split($2, k, " "); print k[1]; exit }' <<<"$_cgt_out")
  if [ -n "$_cgt_hit" ]; then
    # The setting's name only, cut to plain characters; never its value.
    _cgt_hit=$(LC_ALL=C tr -c 'A-Za-z0-9._-' '?' <<<"${_cgt_hit:0:80}")
    echo "control_git: refused: $2 reads the working tree and this repository's own configuration defines a clean or process filter (${_cgt_hit%\?}); the working tree was not read" >&2
    return "$CONTROL_GIT_TREE_REFUSED"
  fi
  return 0
}

# _control_git_tree_run <repo> <command> [args...] — a working-tree read
# against a private copy of the index. Nothing is written in the repository.
_control_git_tree_run() {
  local _cgx_repo="$1" _cgx_cmd="$2" _cgx_idx _cgx_irc=0
  shift 2
  # Where this working tree keeps its index (a linked worktree has its own).
  # Not a repository: git's own answer, there is no index to protect.
  _cgx_idx=$(_control_git_run "$_cgx_repo" rev-parse --git-path index 2>/dev/null) || _cgx_irc=$?
  if [ "$_cgx_irc" -eq "$CONTROL_GIT_TREE_REFUSED" ]; then
    echo "control_git: not read: ${_cgx_cmd} reads the working tree and the lookup of the index was stopped at the time limit of ${CONTROL_GIT_TIME_LIMIT} seconds" >&2
    return "$CONTROL_GIT_TREE_REFUSED"
  fi
  if [ "$_cgx_irc" -ne 0 ] || [ -z "$_cgx_idx" ]; then
    _control_git_run "$_cgx_repo" "$_cgx_cmd" "$@"
    return $?
  fi
  case "$_cgx_idx" in
  /*) ;;
  *) [ -z "$_cgx_repo" ] || _cgx_idx="${_cgx_repo%/}/$_cgx_idx" ;;
  esac
  (
    _cgx_dir=$(mktemp -d "${TMPDIR:-/tmp}/control-git.XXXXXXXX" 2>/dev/null) || _cgx_dir=""
    if [ -z "$_cgx_dir" ]; then
      echo "control_git: not read: ${_cgx_cmd} reads the working tree and no private folder for a copy of the index could be made" >&2
      exit "$CONTROL_GIT_TREE_REFUSED"
    fi
    trap 'rm -rf "$_cgx_dir"' EXIT
    trap 'exit 143' HUP INT TERM
    # No index yet (a new repository): the private path stays absent, which
    # git reads as an empty index.
    if [ -e "$_cgx_idx" ]; then
      # The copy has the time limit of a wrapped call: what is at the
      # index's place may never answer a read.
      _cgx_limit=()
      if command -v timeout >/dev/null 2>&1; then
        _cgx_limit=(timeout -k 5 "$CONTROL_GIT_TIME_LIMIT")
      fi
      _cgx_crc=0
      (umask 077 && ${_cgx_limit[@]+"${_cgx_limit[@]}"} cp -- "$_cgx_idx" "$_cgx_dir/index") 2>/dev/null || _cgx_crc=$?
      if [ "$_cgx_crc" -eq 124 ] || [ "$_cgx_crc" -eq 137 ]; then
        echo "control_git: not read: ${_cgx_cmd} reads the working tree and the copy of the index was stopped at the time limit of ${CONTROL_GIT_TIME_LIMIT} seconds" >&2
        exit "$CONTROL_GIT_TREE_REFUSED"
      fi
      if [ "$_cgx_crc" -ne 0 ]; then
        echo "control_git: not read: ${_cgx_cmd} reads the working tree and the index could not be copied" >&2
        exit "$CONTROL_GIT_TREE_REFUSED"
      fi
    fi
    _cgx_rc=0
    _control_git_run_with "$_cgx_dir/index" "$_cgx_repo" "$_cgx_cmd" "$@" || _cgx_rc=$?
    exit "$_cgx_rc"
  )
}

control_git() {
  if [ "$#" -lt 2 ]; then
    echo "control_git: usage: control_git <repo> <command> [args...]" >&2
    return 2
  fi
  local _cg_repo="$1" _cg_cmd="$2" _cg_a _cg_o _cg_ok _cg_tree=0 _cg_words=0 _cg_revs=0 _cg_sep=0
  local _cg_mode=0 _cg_cached=0
  shift 2
  local -a _cg_extra=() _cg_opts=()
  # The options each command may carry. Nothing else passes.
  case "$_cg_cmd" in
  rev-parse) _cg_opts=(--verify -q --quiet --abbrev-ref --git-dir --git-common-dir --show-toplevel --is-bare-repository --is-inside-work-tree) ;;
  rev-list) _cg_opts=(--count) ;;
  merge-base) _cg_opts=(--is-ancestor) ;;
  cat-file) _cg_opts=(-e -t) ;;
  check-ref-format) _cg_opts=(--branch) ;;
  remote | config) _cg_opts=() ;;
  ls-files) _cg_opts=(--others --ignored --exclude-standard) ;;
  diff) _cg_opts=(--name-only --quiet --cached --no-renames) ;;
  status) _cg_opts=(--porcelain --ignored --untracked-files=no) ;;
  *)
    _control_git_refuse "'$_cg_cmd'"
    return $?
    ;;
  esac
  if [ "$_cg_cmd" = config ]; then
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
  else
    for _cg_a in "$@"; do
      case "$_cg_a" in
      --)
        _cg_sep=1
        break
        ;;
      -*)
        # The whole word must be one of the listed options.
        _cg_ok=0
        for _cg_o in ${_cg_opts[@]+"${_cg_opts[@]}"}; do
          if [ "$_cg_o" = "$_cg_a" ]; then
            _cg_ok=1
            break
          fi
        done
        if [ "$_cg_ok" -ne 1 ]; then
          _control_git_refuse "$_cg_cmd $_cg_a"
          return $?
        fi
        case "$_cg_a" in
        --name-only | --quiet | --porcelain) _cg_mode=1 ;;
        --cached) _cg_cached=1 ;;
        esac
        ;;
      *..*)
        _cg_words=$((_cg_words + 1))
        _cg_revs=$((_cg_revs + 2))
        ;;
      *)
        _cg_words=$((_cg_words + 1))
        _cg_revs=$((_cg_revs + 1))
        ;;
      esac
    done
  fi
  # The shape each command must have.
  case "$_cg_cmd" in
  rev-list)
    if [ "$#" -ne 2 ] || [ "$1" != "--count" ] || [ "$_cg_words" -ne 1 ]; then
      _control_git_refuse "rev-list (only: rev-list --count <range>)"
      return $?
    fi
    ;;
  merge-base)
    if [ "$_cg_words" -ne 2 ] || [ "$_cg_sep" -ne 0 ]; then
      _control_git_refuse "merge-base (only: merge-base [--is-ancestor] <a> <b>)"
      return $?
    fi
    ;;
  cat-file)
    if [ "$#" -ne 2 ] || [ "$_cg_words" -ne 1 ] || { [ "$1" != "-e" ] && [ "$1" != "-t" ]; }; then
      _control_git_refuse "cat-file (only: cat-file -e <object> or cat-file -t <object>)"
      return $?
    fi
    ;;
  check-ref-format)
    if [ "$#" -ne 2 ] || [ "$1" != "--branch" ] || [ "$_cg_words" -ne 1 ]; then
      _control_git_refuse "check-ref-format (only: check-ref-format --branch <name>)"
      return $?
    fi
    ;;
  remote)
    if [ "$#" -ne 2 ] || [ "$1" != "get-url" ] || [ "$_cg_words" -ne 2 ]; then
      _control_git_refuse "remote (only: remote get-url <remote>)"
      return $?
    fi
    ;;
  ls-files)
    if [ "$_cg_words" -ne 0 ]; then
      _control_git_refuse "ls-files with a path before -- (only: ls-files [options] -- <path>...)"
      return $?
    fi
    ;;
  diff)
    if [ "$_cg_mode" -ne 1 ]; then
      _control_git_refuse "diff without --name-only or --quiet"
      return $?
    fi
    # Does it read the working tree? Not with --cached. Not with a `--`
    # after `A B`, `A..B` or `A...B`: the words before `--` are then
    # commits, never a path. Without the `--` a word may be a file name, so
    # everything else is a working-tree read.
    _cg_tree=1
    if [ "$_cg_cached" -eq 1 ]; then
      _cg_tree=0
    fi
    if [ "$_cg_sep" -eq 1 ] && [ "$_cg_revs" -eq 2 ]; then
      _cg_tree=0
    fi
    _cg_extra=(--no-ext-diff --no-textconv)
    # A working-tree diff starts a second git inside each submodule, under
    # the submodule's own settings. `dirty` keeps "the submodule is at
    # another commit" and drops only "files inside it changed".
    if [ "$_cg_tree" -eq 1 ]; then
      _cg_extra+=(--ignore-submodules=dirty)
    fi
    ;;
  status)
    if [ "$_cg_mode" -ne 1 ]; then
      _control_git_refuse "status without --porcelain"
      return $?
    fi
    if [ "$_cg_words" -ne 0 ]; then
      _control_git_refuse "status with a path before -- (only: status [options] -- <path>...)"
      return $?
    fi
    _cg_tree=1
    # See diff: no second git inside a submodule.
    _cg_extra=(--ignore-submodules=dirty)
    ;;
  esac
  if [ "$_cg_tree" -eq 1 ] && wz_on; then
    # The job makes the same checks and adds the same options.
    control_worker_job "$_CONTROL_GIT_READ_JOB_LIMIT" "$_cg_repo" read "$_cg_cmd" "$@"
    return $?
  fi
  if [ "$_cg_tree" -eq 1 ]; then
    _control_git_tree_guard "$_cg_repo" "$_cg_cmd" || return $?
    _control_git_tree_run "$_cg_repo" "$_cg_cmd" ${_cg_extra[@]+"${_cg_extra[@]}"} "$@"
    return $?
  fi
  _control_git_run "$_cg_repo" "$_cg_cmd" ${_cg_extra[@]+"${_cg_extra[@]}"} "$@"
}

# ── Two Linux users: the worker's jobs ──────────────────────────────────────

# control_git_two_user — 0 when control's git runs as the worker.
control_git_two_user() { wz_on; }

# _control_job_run <seconds> <folder> <job> [argument...] — one job of
# worker-job.sh. Prints its output. Exit: the job's own code, 125 when it
# did not run or its answer cannot be used, 124 when what a write did is not
# known (no job ends with 124).
_control_job_run() (
  _cj_secs="$1" _cj_dir="$2"
  shift 2
  _cj_what=$(LC_ALL=C tr -c 'A-Za-z0-9 ._/-' '?' <<<"${1:-} ${2:-}")
  _cj_what="${_cj_what%\?}"
  _cj_say() { echo "control_git: ${_cj_what% }: $1" >&2; }
  if ! _cj_dir=$(CDPATH='' cd -P -- "${_cj_dir:-.}" 2>/dev/null && pwd -P); then
    _cj_say "not run: the folder cannot be entered"
    exit 125
  fi
  if ! _cj_tmp=$(mktemp -d "${TMPDIR:-/tmp}/control-job.XXXXXXXX" 2>/dev/null); then
    _cj_say "not run: no private folder for its output could be made"
    exit 125
  fi
  trap 'rm -rf "$_cj_tmp"' EXIT
  trap 'exit 143' HUP INT TERM
  _cj_env=()
  # The scrubber looks for the test password in what the worker wrote.
  [ "$1" != scrub ] || _cj_env=(--env UAT_TEST_PASSWORD --env REPOS_ROOT)
  _cj_start=0
  wz_spawner job --status-fd 9 --cwd "$_cj_dir" --timeout "$_cj_secs" \
    ${_cj_env[@]+"${_cj_env[@]}"} -- /bin/bash "$_CONTROL_GIT_LIB/worker-job.sh" "$@" \
    </dev/null >"$_cj_tmp/out" 2>"$_cj_tmp/err" 9>"$_cj_tmp/status" || _cj_start=$?
  if { [ "$_cj_start" -eq 126 ] || [ "$_cj_start" -eq 127 ]; } && [ ! -s "$_cj_tmp/status" ]; then
    # spawner-run itself did not start: nothing was asked of the spawner.
    cat "$_cj_tmp/err" >&2
    _cj_say "not run: bin/spawner-run of fleet-controller (0.130.0 or newer) could not be started"
    exit 125
  fi
  _cj_result=unknown _cj_late=0 _cj_type="" _cj_code="" _cj_cut=0 _cj_end=0
  while IFS= read -r _cj_line; do
    case "$_cj_line" in
    SPAWNER_RESULT=*) _cj_result="${_cj_line#*=}" ;;
    SPAWNER_EXIT_TYPE=*) _cj_type="${_cj_line#*=}" ;;
    SPAWNER_EXIT_CODE=*) _cj_code="${_cj_line#*=}" ;;
    SPAWNER_TIMED_OUT=1) _cj_late=1 ;;
    SPAWNER_STDOUT_TRUNCATED=1) _cj_cut=1 ;;
    SPAWNER_STATUS=end) _cj_end=1 ;;
    esac
  done 2>/dev/null <"$_cj_tmp/status"
  if [ "$_cj_end" != 1 ] || [ "$_cj_late" = 1 ]; then _cj_result=unknown; fi
  _cj_reads=0
  case "$1:${2:-}" in read:* | check:* | git:ls-remote) _cj_reads=1 ;; esac
  case "$_cj_result" in
  exited | output-lost)
    if [ "$_cj_reads" = 1 ] && { [ "$_cj_cut" = 1 ] || [ "$_cj_result" = output-lost ]; }; then
      _cj_say "not read: the answer is too long, or was not stored whole"
      exit 125
    fi
    cat "$_cj_tmp/out"
    cat "$_cj_tmp/err" >&2
    [ "$_cj_type" = exit ] || _cj_code=$((128 + ${_cj_code:-0}))
    exit "$_cj_code"
    ;;
  not-run)
    cat "$_cj_tmp/err" >&2
    _cj_say "not run"
    exit 125
    ;;
  esac
  cat "$_cj_tmp/err" >&2
  if [ "$_cj_reads" = 1 ]; then
    _cj_say "not read: no whole answer, or the time limit of ${_cj_secs} seconds"
    exit 125
  fi
  _cj_say "not known whether it was done (no whole answer, or the time limit of ${_cj_secs} seconds); it is not repeated"
  exit 124
)

# control_worker_job <seconds> <folder> <job> [argument...] — the same, for
# callers: 125 for "not known" too.
control_worker_job() {
  local _cw_rc=0
  _control_job_run "$@" || _cw_rc=$?
  [ "$_cw_rc" -ne 124 ] || _cw_rc=125
  return "$_cw_rc"
}

# _control_git_done <folder> <git arguments> — 0 only when the repository
# shows what the call was to do. A read that fails shows nothing.
_control_git_done() {
  local _cd_dir="$1" _cd_want="" _cd_have="" _cd_rc=0 _cd_last
  shift
  for _cd_last in "$@"; do :; done
  case "$1 $2" in
  "branch -D")
    control_git "$_cd_dir" rev-parse --verify --quiet "refs/heads/$3" >/dev/null 2>&1 || _cd_rc=$?
    [ "$_cd_rc" -eq 1 ]
    return
    ;;
  "merge --abort") return 1 ;;
  "merge "*)
    control_git "$_cd_dir" merge-base --is-ancestor "$2" HEAD >/dev/null 2>&1
    return
    ;;
  "commit "*)
    control_git "$_cd_dir" diff --cached --quiet -- "$_cd_last" >/dev/null 2>&1
    return
    ;;
  "checkout "*)
    _cd_want="$2"
    _cd_have=$(control_git "$_cd_dir" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 1
    ;;
  "branch "*)
    _cd_want=$(control_git "$_cd_dir" rev-parse --verify --quiet "refs/remotes/$3" 2>/dev/null) || return 1
    _cd_have=$(control_git "$_cd_dir" rev-parse --verify --quiet "refs/heads/$2" 2>/dev/null) || return 1
    ;;
  "push "*)
    _cd_want=$(control_git "$_cd_dir" rev-parse --verify --quiet "refs/heads/$_cd_last" 2>/dev/null) || return 1
    _cd_have=$(control_worker_job "$_CONTROL_GIT_LOOKUP_LIMIT" "$_cd_dir" git ls-remote origin "refs/heads/$_cd_last" 2>/dev/null) || return 1
    _cd_have="${_cd_have%%[[:space:]]*}"
    ;;
  esac
  [ -n "$_cd_want" ] && [ "$_cd_want" = "$_cd_have" ]
}

control_git_legacy() {
  if ! wz_on; then
    git "$@"
    return
  fi
  local _cgl_dir=. _cgl_rc=0
  if [ "${1:-}" = -C ] && [ "$#" -ge 2 ]; then
    _cgl_dir="$2"
    shift 2
  fi
  _control_job_run "$CONTROL_GIT_JOB_LIMIT" "$_cgl_dir" git "$@" || _cgl_rc=$?
  if [ "$_cgl_rc" -eq 124 ]; then
    _cgl_rc=125
    if [ "$#" -ge 2 ] && _control_git_done "$_cgl_dir" "$@"; then
      echo "control_git: the repository shows that it was done" >&2
      _cgl_rc=0
    fi
  fi
  return "$_cgl_rc"
}
