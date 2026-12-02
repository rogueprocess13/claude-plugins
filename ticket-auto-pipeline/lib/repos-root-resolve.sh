#!/usr/bin/env bash
# repos-root-resolve.sh — REPOS_ROOT for a pipeline script called with it
# unset (GitHub #902).
#
# Every agent Bash call is a fresh shell, so a `source ticket-env.sh <ID>`
# in an earlier call does not carry over. flow.sh then refused with exit 13
# and detect-resume.sh could not read the manifest. Both now call
# repos_root_resolve first, which fills REPOS_ROOT the way
# ticket-create/create.sh and verify-worktree.sh already do:
#
#   1. An exported REPOS_ROOT is used as it is (nothing here changes it).
#   2. Else the REPOS_ROOT line of the ticket's env file
#      ($(ticket_tmp_dir)/ticket-auto-<TID>-env.sh, written by
#      spawn_write_env). The line is read, never sourced, so nothing else in
#      the file reaches the caller.
#   3. Else the REPOS_ROOT field of ./CLAUDE.md (claude_md_field).
#
# The #818 rules for a root found this way (lib/operator-root.sh): when
# both the env file and ./CLAUDE.md name a root, they must name the same
# directory, and a value that is not plain text (control characters, ANSI
# escapes, invalid UTF-8) is refused and never printed.
#
# Function definitions only — safe to source.

_REPOS_ROOT_RESOLVE_LIB="${BASH_SOURCE[0]%/*}"
[ "$_REPOS_ROOT_RESOLVE_LIB" != "${BASH_SOURCE[0]}" ] || _REPOS_ROOT_RESOLVE_LIB="."

# _repos_root_resolve_source <file> — source a sibling lib, else the synced one.
_repos_root_resolve_source() {
  # shellcheck source=/dev/null
  source "$_REPOS_ROOT_RESOLVE_LIB/$1" 2>/dev/null ||
    source "${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/$1" 2>/dev/null
}

# repos_root_resolve <who> <TICKET-ID> [<claude_md>]
# Sets and exports REPOS_ROOT and sets REPOS_ROOT_SOURCE (environment,
# ticket env file, ./CLAUDE.md). Returns:
#   0  REPOS_ROOT is set (it was already, or was resolved here)
#   1  nothing names a root
#   3  refused: the env file and ./CLAUDE.md disagree, or a value is not
#      plain text (message naming <who> on stderr)
repos_root_resolve() {
  local who="$1" tid="${2:-}" claude_md="${3:-./CLAUDE.md}"
  local env_root="" md_root="" env_file=""
  REPOS_ROOT_SOURCE=""
  if [ -n "${REPOS_ROOT:-}" ]; then
    REPOS_ROOT_SOURCE="environment"
    return 0
  fi

  if [ -n "$tid" ]; then
    declare -f ticket_tmp_path >/dev/null 2>&1 || _repos_root_resolve_source ticket-tmp.sh || true
    if declare -f ticket_tmp_path >/dev/null 2>&1 && ticket_tmp_valid_id "$tid"; then
      env_file=$(ticket_tmp_path "$tid" env.sh 2>/dev/null) || env_file=""
    fi
    if [ -n "$env_file" ] && ticket_tmp_trusted "$env_file"; then
      # spawn_write_env backslash-escapes \ " $ ` inside the quotes; undo
      # exactly that so the value matches what `source` would give.
      env_root=$(sed -n 's/^export REPOS_ROOT="\(.*\)"$/\1/p' "$env_file" 2>/dev/null | head -1 |
        sed 's/\\\([\\"$`]\)/\1/g')
      case "$env_root" in REPOS_ROOT_PLACEHOLDER) env_root="" ;; esac
    fi
  fi

  if [ -f "$claude_md" ]; then
    declare -f claude_md_field >/dev/null 2>&1 || _repos_root_resolve_source claude-md-field.sh || true
    if declare -f claude_md_field >/dev/null 2>&1; then
      md_root=$(claude_md_field "$claude_md" REPOS_ROOT 2>/dev/null) || md_root=""
      case "$md_root" in "~"/*) md_root="$HOME/${md_root#"~/"}" ;; esac
    fi
  fi

  [ -n "$env_root" ] || [ -n "$md_root" ] || return 1

  declare -f _operator_root_plain >/dev/null 2>&1 || _repos_root_resolve_source operator-root.sh || true
  if ! declare -f _operator_root_plain >/dev/null 2>&1 ||
    ! _operator_root_plain "$env_root" "$md_root"; then
    echo "$who: REPOS_ROOT (in the ticket env file or $claude_md) is not plain text, or the check for it could not load. It is not shown; nothing was resolved. Export REPOS_ROOT, then retry." >&2
    return 3
  fi
  if [ -n "$env_root" ] && [ -n "$md_root" ] &&
    [ "$(_operator_root_norm "$env_root")" != "$(_operator_root_norm "$md_root")" ]; then
    {
      echo "$who: the ticket env file and $claude_md name different REPOS_ROOT values. Nothing was resolved."
      echo "  REPOS_ROOT in the ticket env file: $env_root"
      echo "  REPOS_ROOT in $claude_md: $md_root"
      echo "Run this from the ticket's own tickets root, or export REPOS_ROOT, then retry."
    } >&2
    return 3
  fi

  if [ -n "$env_root" ]; then
    REPOS_ROOT="$env_root"
    REPOS_ROOT_SOURCE="ticket env file"
  else
    REPOS_ROOT="$md_root"
    REPOS_ROOT_SOURCE="./CLAUDE.md"
  fi
  export REPOS_ROOT
  return 0
}
