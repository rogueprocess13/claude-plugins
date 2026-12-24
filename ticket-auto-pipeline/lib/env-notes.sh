#!/usr/bin/env bash
# env-notes.sh — environment notes of a ticket (environment-branches, design
# D5; interface contract section 5).
#
# A ticket that changes an environment repo (REPO_ENV_BRANCHES,
# lib/env-branches.sh) writes, during implement, one note per other branch of
# that repo:
#   <ticket-dir>/env-notes/<repo>/<branch>.md
# The first line is exactly `Applies: yes` or `Applies: no`; the rest is free
# Markdown, at most 8 KiB in all. The text is data: the environment ticket
# that carries the change to <branch> quotes it.
#
# Functions (sourced), each rc 0 except where named:
#   env_notes_expected <TID>
#       `repo<TAB>branch` per listed repo with a worktree of the ticket whose
#       branch has commits not on origin/<repo's branch for the ticket>, times
#       each other branch of that repo. Nothing when TICKET_ENV is set (an
#       environment ticket writes no notes).
#   env_notes_check <TID>
#       ENV_NOTES_STATUS=complete|missing|none, then one
#       ENV_NOTE_MISSING=<repo>/<branch> or ENV_NOTE_BAD=<repo>/<branch> per
#       problem. `missing` covers both kinds.
#   env_note_read <TID> <repo> <branch>
#       APPLIES=yes|no|unknown and NOTE_FILE=<path> (empty: no note).
#
# CLI: env-notes.sh expected|check <TID> [--log-file L]
#      env-notes.sh read <TID> <repo> <branch> [--log-file L]
# --log-file loads BASE_BRANCH, INTEGRATION_BRANCH, BRANCH_SOURCE and
# TICKET_ENV from the log's META|branch-context line first (a script with no
# env file, such as router-step.sh post-spawn).
#
# The ticket's worktrees are $REPOS_ROOT/.ticket-auto/worktrees/<TID>/<repo>;
# its folder is resolve_ticket_dir <TID> under $REPOS_ROOT, else the current
# directory. git runs through control_git (lib/control-git.sh): read only.
#
# -u (nounset) intentionally omitted (repo convention).

_EN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=env-branches.sh
declare -f repo_branch_for_ticket >/dev/null 2>&1 || source "$_EN_DIR/env-branches.sh"
# shellcheck source=control-git.sh
declare -f control_git >/dev/null 2>&1 || source "$_EN_DIR/control-git.sh"
# shellcheck source=ticket-dir.sh
declare -f resolve_ticket_dir >/dev/null 2>&1 || source "$_EN_DIR/ticket-dir.sh" 2>/dev/null || true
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
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

ENV_NOTE_MAX_BYTES=8192

# _en_ticket_dir <TID> — the ticket's folder, or nothing.
_en_ticket_dir() {
  local d=""
  declare -f resolve_ticket_dir >/dev/null 2>&1 || return 0
  if [ -n "${REPOS_ROOT:-}" ]; then
    d=$(resolve_ticket_dir "$1" "$REPOS_ROOT" 2>/dev/null) || d=""
  fi
  [ -n "$d" ] || d=$(resolve_ticket_dir "$1" . 2>/dev/null) || d=""
  printf '%s' "$d"
}

env_notes_expected() {
  local tid="$1" wt repo branch n b
  [ -n "${TICKET_ENV:-}" ] && return 0
  [ -n "${REPOS_ROOT:-}" ] || return 0
  env_branches_parse
  [ -n "$ENV_BRANCHES_REPOS" ] || return 0
  for wt in "$REPOS_ROOT/.ticket-auto/worktrees/$tid"/*/; do
    [ -d "$wt" ] || continue
    wt="${wt%/}"
    repo=$(env_repo_slug "$wt")
    env_repo_listed "$repo" || continue
    branch=$(repo_branch_for_ticket "$repo") || continue
    n=$(control_git "$wt" rev-list --count "origin/$branch..HEAD" 2>/dev/null) || continue
    [ "${n:-0}" -gt 0 ] 2>/dev/null || continue
    while IFS= read -r b; do
      [ "$b" = "$branch" ] && continue
      printf '%s\t%s\n' "$repo" "$b"
    done < <(env_repo_branches "$repo")
  done | LC_ALL=C sort -u
  return 0
}

# _en_first_line <file> — the note's first line, or nothing; rc 1 when the
# file is unreadable, not a regular file or over the size limit.
_en_first_line() {
  local f="$1" size note_view
  [ -f "$f" ] && [ ! -L "$f" ] || return 1
  wz_view "$f" || return 1
  note_view="$_WZ_PATH"
  size=$(wc -c <"$note_view" 2>/dev/null) || return 1
  [ "${size:-0}" -le "$ENV_NOTE_MAX_BYTES" ] || return 1
  head -n 1 "$note_view" 2>/dev/null | tr -d '\r'
}

# _en_note_inside <ticket dir> <repo> <branch> — 0 when the note's resolved
# path is <ticket dir>/env-notes/<repo>/<branch>.md and no link stands at the
# note, at env-notes/ or at env-notes/<repo>/.
_en_note_inside() {
  local dir="$1" repo="$2" b="$3" f real want
  f="$dir/env-notes/$repo/$b.md"
  [ ! -L "$f" ] && [ -f "$f" ] || return 1
  [ ! -L "$dir/env-notes" ] && [ ! -L "$dir/env-notes/$repo" ] || return 1
  real=$(realpath -e -- "$f" 2>/dev/null) || return 1
  want=$(realpath -e -- "$dir" 2>/dev/null) || return 1
  [ "$real" = "$want/env-notes/$repo/$b.md" ]
}

env_note_read() {
  local tid="$1" repo branch dir f line applies=unknown
  repo=$(env_repo_slug "${2:-}")
  branch="${3:-}"
  dir=$(_en_ticket_dir "$tid")
  f=""
  if [ -n "$dir" ] && [ -n "$repo" ] && [ -n "$branch" ] && [ -f "$dir/env-notes/$repo/$branch.md" ]; then
    f="$dir/env-notes/$repo/$branch.md"
    # A note is read only when it is a regular file with no link at its
    # name, at env-notes/ or at env-notes/<repo>/, and its resolved path is
    # inside the ticket's env-notes/<repo>/. Refused: no note (NOTE_FILE
    # empty), so its text never reaches an environment ticket's body.
    if ! _en_note_inside "$dir" "$repo" "$branch"; then
      f=""
    elif line=$(_en_first_line "$f"); then
      case "$line" in
      "Applies: yes") applies=yes ;;
      "Applies: no") applies=no ;;
      esac
    else
      f=""
    fi
  fi
  printf 'APPLIES=%s\nNOTE_FILE=%s\n' "$applies" "$f"
  return 0
}

env_notes_check() {
  local tid="$1" expected dir repo b f line problems=""
  expected=$(env_notes_expected "$tid")
  if [ -z "$expected" ]; then
    echo "ENV_NOTES_STATUS=none"
    return 0
  fi
  dir=$(_en_ticket_dir "$tid")
  while IFS=$'\t' read -r repo b; do
    [ -n "$repo" ] || continue
    f="${dir:+$dir/}env-notes/$repo/$b.md"
    if [ -z "$dir" ] || [ ! -e "$f" ]; then
      problems+="ENV_NOTE_MISSING=$repo/$b"$'\n'
    elif ! line=$(_en_first_line "$f") || { [ "$line" != "Applies: yes" ] && [ "$line" != "Applies: no" ]; }; then
      problems+="ENV_NOTE_BAD=$repo/$b"$'\n'
    fi
  done <<<"$expected"
  if [ -n "$problems" ]; then
    echo "ENV_NOTES_STATUS=missing"
    printf '%s' "$problems"
  else
    echo "ENV_NOTES_STATUS=complete"
  fi
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  _en_cmd="${1:-}"
  shift || true
  _en_args=() _en_log=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --log-file)
      _en_log="${2:-}"
      shift 2 || shift
      ;;
    *)
      _en_args+=("$1")
      shift
      ;;
    esac
  done
  if [ -n "$_en_log" ]; then
    if wz_view "$_en_log"; then
      _en_log_view="$_WZ_PATH"
      env_branch_context_load "$_en_log_view" || true
    fi
  fi
  case "$_en_cmd" in
  expected) [ "${#_en_args[@]}" -eq 1 ] && env_notes_expected "${_en_args[0]}" ;;
  check) [ "${#_en_args[@]}" -eq 1 ] && env_notes_check "${_en_args[0]}" ;;
  read) [ "${#_en_args[@]}" -eq 3 ] && env_note_read "${_en_args[@]}" ;;
  *) false ;;
  esac || {
    echo "usage: env-notes.sh expected|check <TID> [--log-file L] | read <TID> <repo> <branch> [--log-file L]" >&2
    exit 2
  }
  exit 0
fi
