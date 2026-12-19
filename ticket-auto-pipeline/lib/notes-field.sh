#!/usr/bin/env bash
# notes-field.sh — read one field of ticket-implement's pre-implementation
# checkpoint line in a ticket's notes.md (GitHub #822).
#
# The checkpoint is one line of pipe-separated fields:
#   - Repos: {list} | Branch: {branch} | Worktree: {path} | Mode: {mode}
# A reader that takes everything after "Worktree: " keeps " | Mode: ..." and
# gets a path that does not exist. This is the one reader: the value stops at
# the next "|", trailing whitespace and surrounding backticks are removed, and
# the last checkpoint line wins (a re-implementation writes a new one).
#
# Usage: notes-field.sh worktree|branch|repos|mode <ticket-dir | notes.md>
#        notes-field.sh worktree <ticket-dir | notes.md> <repo-slug>
# Output: the value on stdout. Exit 0 found, 1 no such field, 2 usage.
#
# The checkpoint of a multi-repo ticket lists its worktrees comma-separated.
# With <repo-slug> the one path whose last folder is that repo is printed, and
# exit 1 with a line on stderr when the list has none. A checkpoint with one
# worktree gives that one, whatever the slug.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.

# notes_field <Field> <notes.md> — print the last value of "<Field>: ..."
notes_field() {
  local field="$1" notes="$2" val
  [ -n "$field" ] && [ -f "$notes" ] || return 1
  val=$(grep -E "(^|[[:space:]|])${field}: " "$notes" 2>/dev/null | tail -1 |
    sed -n "s/.*${field}: \([^|]*\).*/\1/p" |
    sed 's/[[:space:]]*$//; s/^`//; s/`$//')
  [ -n "$val" ] || return 1
  printf '%s\n' "$val"
}

# worktree_list <value> — the worktrees of a comma-separated list, one per
# line, without repeats. A value that is a directory is taken whole. Of an item
# that is not one, only the first word counts (`<path> (gateway)`).
worktree_list() {
  local value="$1" w seen=$'\n'
  local -a items=()
  if [ -d "$value" ]; then
    printf '%s\n' "$value"
    return 0
  fi
  IFS=',' read -r -a items <<<"$value"
  for w in "${items[@]}"; do
    w="${w//\`/}"
    w="${w#"${w%%[![:space:]]*}"}"
    w="${w%"${w##*[![:space:]]}"}"
    [ -d "$w" ] || w="${w%%[[:space:]]*}"
    [ -n "$w" ] || continue
    case "$seen" in *$'\n'"$w"$'\n'*) continue ;; esac
    seen="$seen$w"$'\n'
    printf '%s\n' "$w"
  done
}

# notes_worktree_for <notes.md> <repo-slug> — the worktree of one repo.
notes_worktree_for() {
  local value list w slug="${2%/}"
  slug="${slug##*/}"
  value=$(notes_field Worktree "$1") || return 1
  list=$(worktree_list "$value")
  case "$list" in
  '') return 1 ;;
  *$'\n'*) ;;
  *)
    printf '%s\n' "$value"
    return 0
    ;;
  esac
  while IFS= read -r w; do
    w="${w%/}"
    if [ "${w##*/}" = "$slug" ]; then
      printf '%s\n' "$w"
      return 0
    fi
  done <<<"$list"
  echo "notes-field: no worktree for repo '$slug' in the checkpoint: $value" >&2
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
  worktree) _nf_field=Worktree ;;
  branch) _nf_field=Branch ;;
  repos) _nf_field=Repos ;;
  mode) _nf_field=Mode ;;
  *)
    echo "usage: notes-field.sh worktree|branch|repos|mode <ticket-dir|notes.md>" >&2
    exit 2
    ;;
  esac
  [ -n "${2:-}" ] || {
    echo "usage: notes-field.sh $1 <ticket-dir|notes.md>" >&2
    exit 2
  }
  _nf_notes="$2"
  [ -d "$_nf_notes" ] && _nf_notes="$_nf_notes/notes.md"
  if [ "$_nf_field" = Worktree ] && [ -n "${3:-}" ]; then
    notes_worktree_for "$_nf_notes" "$3"
  else
    notes_field "$_nf_field" "$_nf_notes"
  fi
  exit $?
fi
