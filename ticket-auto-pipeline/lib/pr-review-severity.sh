#!/usr/bin/env bash
# pr-review-severity.sh — the one place that decides what a PR review round
# fixes (review-finding-rule).
#
# A row of the review coverage table that is not ✅ carries a severity:
# blocker > major > minor > nit. The review agent writes it as an optional
# fourth tab field of the rows file. This lib applies the floors, resolves
# the fix threshold, and sorts each row into a gap (fixed in this ticket) or
# a note (written down and left). `pr-review-comment.sh render` and `verdict`
# both read rows through pr_review_severity_rows, so the comment and the
# verdict cannot disagree.
#
# Fix threshold:
#   PR_REVIEW_FIX_SEVERITY   environment first, then the
#                            `PR_REVIEW_FIX_SEVERITY = minor` field of the
#                            project CLAUDE.md, then `major`
# Allowed: blocker, major, minor, nit (read trimmed and lowercased). `nit`
# fixes everything, which was the rule before severities existed. A value
# that is set but not allowed is ignored with one warning on stderr and the
# next source is NOT consulted: the default applies.
#
# Floors, in this order:
#   1. a ✅ row has no severity; a fourth field on it is ignored
#   2. no value, or a word that is not on the scale, is `major`
#   3. a ❌ row is at least `major`
#   4. a row whose requirement text starts with `Design: '` (what
#      design-ref.sh review writes) is at least `major`
# A non-✅ row at or above the threshold is a gap; one below it is a note.
#
# Function definitions only — safe to source. Sets no shell options.

_PRS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f claude_md_setting >/dev/null 2>&1 ||
  source "$_PRS_LIB_DIR/claude-md-field.sh"

PR_REVIEW_FIX_SEVERITY_DEFAULT="major"

# Prefix of the stderr messages of pr_review_severity_rows. A caller sets it
# to its own script name.
PR_REVIEW_ROWS_ERR_PREFIX="${PR_REVIEW_ROWS_ERR_PREFIX:-pr-review-severity}"

# pr_review_severity_normalize <raw>
# Prints <raw> without CR, without leading and trailing blanks, lowercased.
pr_review_severity_normalize() {
  local v="${1:-}"
  v="${v//$'\r'/}"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "${v,,}"
}

# pr_review_severity_valid <word>
# 0 when <word> is exactly one of the four severity words.
pr_review_severity_valid() {
  case "${1:-}" in
  blocker | major | minor | nit) return 0 ;;
  esac
  return 1
}

# pr_review_severity_rank <word>
# Prints 4 (blocker), 3 (major), 2 (minor) or 1 (nit); 0 for anything else.
pr_review_severity_rank() {
  case "${1:-}" in
  blocker) printf '4' ;;
  major) printf '3' ;;
  minor) printf '2' ;;
  nit) printf '1' ;;
  *) printf '0' ;;
  esac
}

# pr_review_severity_resolve [project_dir]
# Sets, and never fails:
#   PR_REVIEW_FIX_THRESHOLD          the effective threshold
#   PR_REVIEW_FIX_THRESHOLD_SOURCE   default | env | CLAUDE.md
#   PR_REVIEW_FIX_THRESHOLD_REJECTED the set-but-invalid value that was
#                                    ignored, else empty
#   PR_REVIEW_FIX_THRESHOLD_REJECTED_SOURCE  env | CLAUDE.md, else empty
# project_dir defaults to $REPOS_ROOT; with neither, only the environment is
# read. The file step is claude_md_setting: a generated tickets file's
# generated part first, then <project_dir>/CLAUDE.md (workspace-claude-md).
# An invalid value is reported once on stderr.
pr_review_severity_resolve() {
  local dir="${1:-${REPOS_ROOT:-}}" raw="" src="" norm=""
  PR_REVIEW_FIX_THRESHOLD="$PR_REVIEW_FIX_SEVERITY_DEFAULT"
  PR_REVIEW_FIX_THRESHOLD_SOURCE="default"
  PR_REVIEW_FIX_THRESHOLD_REJECTED=""
  PR_REVIEW_FIX_THRESHOLD_REJECTED_SOURCE=""

  if [ -n "${PR_REVIEW_FIX_SEVERITY:-}" ]; then
    raw="$PR_REVIEW_FIX_SEVERITY"
    src="env"
  elif [ -n "$dir" ] && raw=$(claude_md_setting PR_REVIEW_FIX_SEVERITY "$dir"); then
    src="CLAUDE.md"
  else
    return 0
  fi

  norm=$(pr_review_severity_normalize "$raw")
  if pr_review_severity_valid "$norm"; then
    PR_REVIEW_FIX_THRESHOLD="$norm"
    PR_REVIEW_FIX_THRESHOLD_SOURCE="$src"
  else
    PR_REVIEW_FIX_THRESHOLD_REJECTED="$raw"
    PR_REVIEW_FIX_THRESHOLD_REJECTED_SOURCE="$src"
    echo "pr-review-severity: PR_REVIEW_FIX_SEVERITY='$raw' ($src) is not one of blocker, major, minor, nit — ignored, using the default $PR_REVIEW_FIX_SEVERITY_DEFAULT" >&2
  fi
  return 0
}

# pr_review_severity_env_check_row [project_dir]
# One `NAME|STATUS|VALUE|LOCATION|NOTE` row for /ticket-env-check, or nothing
# when PR_REVIEW_FIX_SEVERITY is not set anywhere. Never an issue:
#   warn  the value is not on the scale and is ignored
#   info  any valid value
pr_review_severity_env_check_row() {
  local dir="${1:-$PWD}" note
  pr_review_severity_resolve "$dir" 2>/dev/null
  if [ -n "$PR_REVIEW_FIX_THRESHOLD_REJECTED" ]; then
    printf 'PR_REVIEW_FIX_SEVERITY|warn|%s|%s|%s\n' \
      "${PR_REVIEW_FIX_THRESHOLD_REJECTED//|/ }" "$PR_REVIEW_FIX_THRESHOLD_REJECTED_SOURCE" \
      "invalid: not one of blocker, major, minor, nit; ignored, the default $PR_REVIEW_FIX_SEVERITY_DEFAULT applies"
    return 0
  fi
  if [ "$PR_REVIEW_FIX_THRESHOLD_SOURCE" = "default" ]; then
    return 0
  fi
  case "$PR_REVIEW_FIX_THRESHOLD" in
  nit) note="a PR review round fixes every row that is not addressed" ;;
  minor) note="a PR review round fixes rows of severity minor and above; nit rows are recorded as notes" ;;
  major) note="same as the default: minor and nit rows are recorded as notes" ;;
  *) note="a PR review round fixes blocker rows only; major, minor and nit rows are recorded as notes" ;;
  esac
  printf 'PR_REVIEW_FIX_SEVERITY|info|%s|%s|%s\n' \
    "$PR_REVIEW_FIX_THRESHOLD" "$PR_REVIEW_FIX_THRESHOLD_SOURCE" "$note"
  return 0
}

# pr_review_severity_status <raw>
# Prints the canonical status (✅, ⚠️ or ❌); returns 1 for anything else.
# ⚠ without the variation selector (U+FE0F) is the same status as ⚠️.
pr_review_severity_status() {
  case "${1:-}" in
  ✅) printf '✅' ;;
  ⚠️ | ⚠) printf '⚠️' ;;
  ❌) printf '❌' ;;
  *) return 1 ;;
  esac
}

# pr_review_severity_classify <status> <requirement> <raw-severity> [threshold]
# <status> is canonical (pr_review_severity_status). Sets, and never fails:
#   PR_REVIEW_ROW_AGENT     what the agent wrote: blocker | major | minor |
#                           nit | none (nothing) | invalid (any other text);
#                           `-` for a ✅ row
#   PR_REVIEW_ROW_SEVERITY  the effective severity after the floors; `-` for
#                           a ✅ row
#   PR_REVIEW_ROW_TAG       OK (✅) | GAP | NOTE
# threshold defaults to $PR_REVIEW_FIX_THRESHOLD, else the default.
pr_review_severity_classify() {
  local st="${1:-}" req="${2:-}" word thr
  thr="${4:-${PR_REVIEW_FIX_THRESHOLD:-$PR_REVIEW_FIX_SEVERITY_DEFAULT}}"
  PR_REVIEW_ROW_AGENT="-"
  PR_REVIEW_ROW_SEVERITY="-"
  PR_REVIEW_ROW_TAG="OK"
  if [ "$st" = "✅" ]; then
    return 0
  fi

  word=$(pr_review_severity_normalize "${3:-}")
  if [ -z "$word" ]; then
    PR_REVIEW_ROW_AGENT="none"
    word="major"
  elif pr_review_severity_valid "$word"; then
    PR_REVIEW_ROW_AGENT="$word"
  else
    PR_REVIEW_ROW_AGENT="invalid"
    word="major"
  fi
  if [ "$(pr_review_severity_rank "$word")" -lt 3 ]; then
    if [ "$st" = "❌" ]; then
      word="major"
    else
      case "$req" in "Design: '"*) word="major" ;; esac
    fi
  fi
  PR_REVIEW_ROW_SEVERITY="$word"

  if [ "$(pr_review_severity_rank "$word")" -ge "$(pr_review_severity_rank "$thr")" ]; then
    PR_REVIEW_ROW_TAG="GAP"
  else
    PR_REVIEW_ROW_TAG="NOTE"
  fi
  return 0
}

# pr_review_severity_rows <rows-file> [threshold]
# Reads a rows file (N<TAB>requirement<TAB>status[<TAB>severity], blank lines
# ignored) and prints one line per row, in file order:
#   POS<TAB>N<TAB>status<TAB>tag<TAB>effective<TAB>agent<TAB>requirement
# POS is the 1-based position of the row; the other fields are as
# pr_review_severity_classify sets them. The requirement is last and is
# copied as it is. threshold defaults as in pr_review_severity_classify:
# call pr_review_severity_resolve first.
# Returns 2, with one message on stderr, when the file is unreadable, holds no
# row, or a row has a status that is not ✅, ⚠️ or ❌. Rows before the bad one
# are already printed: capture the output and drop it on a non-zero return.
pr_review_severity_rows() {
  local file="${1:-}" thr="${2:-}" n req st sev canon pos=0
  if [ -z "$file" ] || [ ! -r "$file" ] || [ -d "$file" ]; then
    echo "$PR_REVIEW_ROWS_ERR_PREFIX: cannot read $file" >&2
    return 2
  fi
  while IFS=$'\t' read -r n req st sev || [ -n "$n" ]; do
    [ -n "${n//[[:space:]]/}" ] || continue
    if ! canon=$(pr_review_severity_status "${st//[[:space:]]/}"); then
      echo "$PR_REVIEW_ROWS_ERR_PREFIX: row $n has status '$st' (want ✅, ⚠️ or ❌)" >&2
      return 2
    fi
    pos=$((pos + 1))
    pr_review_severity_classify "$canon" "$req" "$sev" "$thr"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$pos" "$n" "$canon" \
      "$PR_REVIEW_ROW_TAG" "$PR_REVIEW_ROW_SEVERITY" "$PR_REVIEW_ROW_AGENT" "$req"
  done <"$file"
  if [ "$pos" -eq 0 ]; then
    echo "$PR_REVIEW_ROWS_ERR_PREFIX: no requirement rows in $file" >&2
    return 2
  fi
  return 0
}
