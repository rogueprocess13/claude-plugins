#!/usr/bin/env bash
# review-notes.sh — writes the notes of a PR review into the ticket's
# notes.md (review-finding-rule, design D8).
#
# A note is a row of the review coverage table that is not ✅ and is below
# the fix threshold (lib/pr-review-severity.sh). It is not fixed in this
# ticket, so it is written down here, under `## Review Notes`, as one block
# per pull request:
#
#   <!-- REVIEW-NOTES pr=<n> -->
#   ### PR #<n> — <date> (fix threshold: <value>)
#   - #<row> <status> <severity> — <requirement>
#   <!-- /REVIEW-NOTES pr=<n> -->
#
# Writing again for the same PR replaces that PR's block. Writing with no
# notes removes it. The section heading is created when absent and stays
# when the last block goes. Every byte outside the block is copied as it is,
# so CORRECTIONS blocks (lib/corrections-parse.sh) are not disturbed: every
# line this lib writes is a marker of its own, a `### ` heading, a `- ` list
# line or a blank line.
#
# Lock: `flock -w` on <notes.md>.lock, the file append_correction uses, taken
# inside a subshell so the descriptor closes when the function returns. The
# lock guards only writers that take the same lock: an agent that edits
# notes.md with an edit tool at the same moment is not stopped.
#
# Usage: review-notes.sh write <notes.md> <pr> <date> <rows-file>
# Exit:  0 written, removed or nothing to do; 1 write error; 2 usage or bad
#        rows file; 3 the lock was not free within the wait
#
# Function definitions only when sourced. Sets no shell options.

_RN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f pr_review_severity_rows >/dev/null 2>&1 ||
  source "$_RN_LIB_DIR/pr-review-severity.sh"

# Seconds to wait for the notes lock. A lib variable, set here on every
# source; it is not read from the environment. A caller (a test) changes it
# after sourcing.
REVIEW_NOTES_LOCK_WAIT=10

# _review_notes_ends_with_newline <file>
# 0 when the file is empty or its last byte is a newline.
_review_notes_ends_with_newline() {
  [ -z "$(tail -c1 "$1" 2>/dev/null)" ]
}

# review_notes_write <notes.md> <pr> <date> <rows-file>
# Prints two lines on success:
#   REVIEW_NOTES=written|removed|none   (none: no notes and no block to remove)
#   NOTES=<n>
# Returns 0; 1 on a write error; 2 on a bad argument or a bad rows file
# (nothing is written); 3 when the lock was not free within
# REVIEW_NOTES_LOCK_WAIT seconds. notes.md is unchanged on every non-zero
# return. Safe to call under `set -e`.
review_notes_write() {
  local notes="${1:-}" pr="${2:-}" date="${3:-}" rows_file="${4:-}"
  local rows="" block="" count=0 wait rc=0
  local _pos n st tag eff _agent req

  if [ -z "$notes" ] || [ -z "$rows_file" ]; then
    echo "review-notes: usage: review_notes_write <notes.md> <pr> <date> <rows-file>" >&2
    return 2
  fi
  pr="${pr#\#}"
  case "$pr" in
  "" | *[!0-9]*)
    echo "review-notes: the PR number must be digits only" >&2
    return 2
    ;;
  esac
  date="${date//$'\r'/}"
  date="${date%%$'\n'*}"
  if [ -z "$date" ]; then
    echo "review-notes: a date is required" >&2
    return 2
  fi

  pr_review_severity_resolve
  rows=$(PR_REVIEW_ROWS_ERR_PREFIX=review-notes pr_review_severity_rows "$rows_file" "$PR_REVIEW_FIX_THRESHOLD") ||
    return 2

  while IFS=$'\t' read -r _pos n st tag eff _agent req; do
    if [ "$tag" = "NOTE" ]; then
      req="${req//$'\r'/}"
      block+="- #${n} ${st} ${eff} — ${req}"$'\n'
      count=$((count + 1))
    fi
  done <<<"$rows"

  local open_marker="<!-- REVIEW-NOTES pr=${pr} -->"
  local close_marker="<!-- /REVIEW-NOTES pr=${pr} -->"
  if [ "$count" -gt 0 ]; then
    block="${open_marker}"$'\n'"### PR #${pr} — ${date} (fix threshold: ${PR_REVIEW_FIX_THRESHOLD})"$'\n'"${block}${close_marker}"$'\n'
  fi

  wait="$REVIEW_NOTES_LOCK_WAIT"
  case "$wait" in
  "" | *[!0-9.]* | *.*.*) wait=10 ;;
  esac

  local lockfile="${notes}.lock" tmp="${notes}.review-notes.tmp.$$" result=""
  # The subshell is the left side of `||`, so `set -e` is off inside it:
  # every step checks its own result.
  result=$(
    exec 9>"$lockfile" || {
      echo "review-notes: cannot open the lock file $lockfile" >&2
      exit 1
    }
    flock -w "$wait" 9 || {
      echo "review-notes: $lockfile was not free within ${wait}s — $notes is unchanged" >&2
      exit 3
    }

    if [ ! -e "$notes" ]; then
      if [ "$count" -eq 0 ]; then
        echo "none"
        exit 0
      fi
      { printf '## Review Notes\n\n%s' "$block" >"$tmp" && mv "$tmp" "$notes"; } 2>/dev/null || {
        rm -f "$tmp"
        echo "review-notes: cannot write $notes" >&2
        exit 1
      }
      echo "written"
      exit 0
    fi
    if [ ! -f "$notes" ] || [ ! -r "$notes" ]; then
      echo "review-notes: cannot read $notes" >&2
      exit 1
    fi

    # One pass over notes.md: the line of the section heading (h), of the
    # last block close marker of any PR below it (l), of this PR's last
    # complete block (s to e), and whether the line above s is blank (pb).
    local h l s e pb total
    read -r h l s e pb total < <(awk -v om="$open_marker" -v cm="$close_marker" '
      !h && $0 ~ /^## Review Notes[ \t]*$/ { h = NR }
      $0 == om { ts = NR; te = 0; tpb = prevblank }
      $0 == cm && ts && !te { te = NR; s = ts; e = te; pb = tpb }
      h && index($0, "<!-- /REVIEW-NOTES pr=") == 1 { l = NR }
      { prevblank = ($0 == "") ? 1 : 0 }
      END { printf "%d %d %d %d %d %d\n", h, l, s, e, pb, NR }
    ' "$notes" 2>/dev/null)
    case "$h$l$s$e$pb$total" in
    "" | *[!0-9]*)
      echo "review-notes: cannot read $notes" >&2
      exit 1
      ;;
    esac

    local action="written"
    if [ "$count" -eq 0 ] && [ "$e" -eq 0 ]; then
      echo "none"
      exit 0
    fi

    {
      if [ "$e" -gt 0 ] && [ "$count" -gt 0 ]; then
        # Replace this PR's block where it stands.
        head -n "$((s - 1))" "$notes" &&
          printf '%s' "$block" &&
          tail -n "+$((e + 1))" "$notes"
      elif [ "$e" -gt 0 ]; then
        # Remove the block and the blank line this lib wrote above it.
        head -n "$((s - 1 - pb))" "$notes" &&
          tail -n "+$((e + 1))" "$notes"
      elif [ "$h" -gt 0 ]; then
        # Add the block below the last block of the section, else below the
        # heading.
        local after="$h"
        if [ "$l" -gt "$h" ]; then
          after="$l"
        fi
        head -n "$after" "$notes" && {
          if [ "$after" -ge "$total" ] && ! _review_notes_ends_with_newline "$notes"; then
            printf '\n'
          fi
        } &&
          printf '\n%s' "$block" &&
          tail -n "+$((after + 1))" "$notes"
      else
        # No section yet: add it at the end of the file.
        cat "$notes" && {
          if [ -s "$notes" ]; then
            if ! _review_notes_ends_with_newline "$notes"; then
              printf '\n'
            fi
            if [ -n "$(tail -n1 "$notes")" ]; then
              printf '\n'
            fi
          fi
        } &&
          printf '## Review Notes\n\n%s' "$block"
      fi
    } >"$tmp" 2>/dev/null || {
      rm -f "$tmp"
      echo "review-notes: cannot write $tmp" >&2
      exit 1
    }
    if [ "$count" -eq 0 ]; then
      action="removed"
    fi

    chmod --reference="$notes" "$tmp" 2>/dev/null || true
    mv "$tmp" "$notes" 2>/dev/null || {
      rm -f "$tmp"
      echo "review-notes: cannot replace $notes" >&2
      exit 1
    }
    echo "$action"
    exit 0
  ) || rc=$?

  if [ "$rc" -ne 0 ]; then
    return "$rc"
  fi
  printf 'REVIEW_NOTES=%s\nNOTES=%s\n' "$result" "$count"
  return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  _rn_cmd="${1:-}"
  shift || true
  case "$_rn_cmd" in
  write)
    if [ "$#" -ne 4 ]; then
      echo "Usage: review-notes.sh write <notes.md> <pr> <date> <rows-file>" >&2
      exit 2
    fi
    review_notes_write "$@"
    exit $?
    ;;
  *)
    echo "Usage: review-notes.sh write <notes.md> <pr> <date> <rows-file>" >&2
    exit 2
    ;;
  esac
fi
