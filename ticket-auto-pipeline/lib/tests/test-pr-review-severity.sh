#!/usr/bin/env bash
# test-pr-review-severity.sh — the PR review severity rule
# (review-finding-rule): lib/pr-review-severity.sh (floors, fix threshold,
# gap or note) and `pr-review-comment.sh verdict`, which prints the verdict
# from the rows. One case per scenario of the pr-review-severity spec
# requirements "A coverage row that is not addressed carries a severity",
# "One fix threshold decides gap or note" (resolver cases) and "Bash prints
# the verdict from the rows".
# Usage: bash test-pr-review-severity.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PRC="$LIB_DIR/pr-review-comment.sh"
FX="$SCRIPT_DIR/fixtures/pr-review"

exec </dev/null

# The threshold must come only from what each case sets.
unset PR_REVIEW_FIX_SEVERITY REPOS_ROOT LOG_FILE TAP_LOG TICKET_ID

source "$LIB_DIR/pr-review-severity.sh"

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

PASS=0
FAIL=0
FILTER="${1:-}"

_run() {
  local name="$1"
  shift
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return 0
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# _class <status> <requirement> <raw severity> [threshold] — prints
# `tag severity agent`.
_class() {
  pr_review_severity_classify "$1" "$2" "$3" "${4:-major}"
  printf '%s %s %s' "$PR_REVIEW_ROW_TAG" "$PR_REVIEW_ROW_SEVERITY" "$PR_REVIEW_ROW_AGENT"
}

# _rows <name> <printf format> — a rows file. Prints its path.
_rows() {
  # shellcheck disable=SC2059
  printf "$2" >"$T/$1.rows"
  printf '%s\n' "$T/$1.rows"
}

# _project <name> [field line] — a project dir whose CLAUDE.md optionally
# declares the field. Prints the dir.
_project() {
  local d="$T/$1"
  mkdir -p "$d"
  printf 'REPOS_ROOT = %s\nLOCAL_URL = http://localhost:3000\n' "$d" >"$d/CLAUDE.md"
  [ -z "${2:-}" ] || printf '%s\n' "$2" >>"$d/CLAUDE.md"
  printf '%s\n' "$d"
}

_verdict() { bash "$PRC" verdict "$@"; }

# ── A coverage row that is not addressed carries a severity ─────────────────

test_floor_missing_requirement_marked_nit_is_major() {
  [ "$(_class ❌ 'Audit row is written' nit)" = "GAP major nit" ]
}

test_floor_partial_row_with_three_fields_is_major() {
  local f out
  f=$(_rows three '1\tx\t⚠️\n')
  out=$(pr_review_severity_rows "$f" major) || return 1
  [ "$out" = $'1\t1\t⚠️\tGAP\tmajor\tnone\tx' ]
}

test_floor_design_row_marked_minor_is_major() {
  [ "$(_class ⚠️ "Design: 'Footer' was not checked against the design (no verify result)" minor)" = "GAP major minor" ] &&
    [ "$(_class ⚠️ "Design: 'Footer' matches" blocker)" = "GAP blocker blocker" ] &&
    # Only a row that starts with the prefix is a design row.
    [ "$(_class ⚠️ "The page follows Design: 'Footer'" minor)" = "NOTE minor minor" ]
}

test_floor_unknown_word_is_major() {
  [ "$(_class ⚠️ x trivial)" = "GAP major invalid" ]
}

test_floor_case_and_spaces() {
  local f out
  [ "$(_class ⚠️ x ' Minor ')" = "NOTE minor minor" ] || return 1
  f=$(_rows spaces '4\tx\t⚠️\t Minor \r\n')
  out=$(pr_review_severity_rows "$f" major) || return 1
  [ "$out" = $'1\t4\t⚠️\tNOTE\tminor\tminor\tx' ]
}

test_floor_addressed_row_with_a_severity_has_none() {
  [ "$(_class ✅ x blocker)" = "OK - -" ] && [ "$(_class ✅ x blocker nit)" = "OK - -" ]
}

test_floor_missing_row_keeps_a_higher_word() {
  [ "$(_class ❌ x blocker)" = "GAP blocker blocker" ] && [ "$(_class ❌ x minor blocker)" = "NOTE major minor" ]
}

# ── One fix threshold decides gap or note ───────────────────────────────────

test_threshold_default_minor_is_a_note() {
  local out
  pr_review_severity_resolve "" 2>/dev/null
  [ "$PR_REVIEW_FIX_THRESHOLD" = "major" ] && [ "$PR_REVIEW_FIX_THRESHOLD_SOURCE" = "default" ] || return 1
  out=$(_verdict --rows "$(_rows dflt '1\tx\t⚠️\tminor\n')") || return 1
  grep -qx 'NOTES=1' <<<"$out" && grep -qx 'GAPS=0' <<<"$out" && grep -qx 'THRESHOLD=major' <<<"$out"
}

test_threshold_nit_fixes_everything() {
  local out
  out=$(PR_REVIEW_FIX_SEVERITY=nit _verdict --rows "$(_rows nit '1\tx\t⚠️\tnit\n')") || return 1
  grep -qx 'GAPS=1' <<<"$out" && grep -qx 'NOTES=0' <<<"$out" && grep -qx 'THRESHOLD=nit' <<<"$out"
}

test_threshold_blocker_makes_major_a_note() {
  local out
  out=$(PR_REVIEW_FIX_SEVERITY=blocker _verdict --rows "$(_rows blk '1\tx\t⚠️\tmajor\n2\ty\t❌\n')") || return 1
  grep -qx 'GAPS=0' <<<"$out" && grep -qx 'NOTES=2' <<<"$out" && grep -qx 'PHASE_VERDICT=PASS' <<<"$out"
}

test_threshold_environment_wins_over_the_field() {
  local d out
  d=$(_project envwins 'PR_REVIEW_FIX_SEVERITY = blocker')
  PR_REVIEW_FIX_SEVERITY=nit pr_review_severity_resolve "$d" 2>/dev/null
  [ "$PR_REVIEW_FIX_THRESHOLD" = "nit" ] && [ "$PR_REVIEW_FIX_THRESHOLD_SOURCE" = "env" ] || return 1
  out=$(REPOS_ROOT="$d" PR_REVIEW_FIX_SEVERITY=nit _verdict --rows "$FX/comment-notes.rows") || return 1
  grep -qx 'THRESHOLD=nit' <<<"$out"
}

test_threshold_field_is_read_from_claude_md() {
  local d out
  d=$(_project field '`PR_REVIEW_FIX_SEVERITY`: `Minor`')
  pr_review_severity_resolve "$d" 2>/dev/null
  [ "$PR_REVIEW_FIX_THRESHOLD" = "minor" ] && [ "$PR_REVIEW_FIX_THRESHOLD_SOURCE" = "CLAUDE.md" ] || return 1
  out=$(REPOS_ROOT="$d" _verdict --rows "$FX/comment-notes.rows") || return 1
  grep -qx 'THRESHOLD=minor' <<<"$out" && grep -qx 'GAPS=1' <<<"$out" && grep -qx 'NOTES=1' <<<"$out"
}

test_threshold_invalid_field_warns_once_and_gives_major() {
  local d err
  d=$(_project invalid 'PR_REVIEW_FIX_SEVERITY = high')
  err=$(pr_review_severity_resolve "$d" 2>&1 >/dev/null)
  pr_review_severity_resolve "$d" 2>/dev/null
  [ "$PR_REVIEW_FIX_THRESHOLD" = "major" ] && [ "$PR_REVIEW_FIX_THRESHOLD_REJECTED" = "high" ] &&
    [ "$PR_REVIEW_FIX_THRESHOLD_REJECTED_SOURCE" = "CLAUDE.md" ] &&
    [ "$(grep -c 'PR_REVIEW_FIX_SEVERITY' <<<"$err")" = 1 ] || return 1
  # One warning from the CLI as well, and the verdict still prints.
  err=$(REPOS_ROOT="$d" _verdict --rows "$FX/comment-notes.rows" 2>&1 >/dev/null)
  [ "$(grep -c 'PR_REVIEW_FIX_SEVERITY' <<<"$err")" = 1 ]
}

test_threshold_invalid_environment_does_not_fall_through() {
  local d
  d=$(_project nofall 'PR_REVIEW_FIX_SEVERITY = nit')
  PR_REVIEW_FIX_SEVERITY=high pr_review_severity_resolve "$d" 2>/dev/null
  [ "$PR_REVIEW_FIX_THRESHOLD" = "major" ] && [ "$PR_REVIEW_FIX_THRESHOLD_SOURCE" = "default" ] &&
    [ "$PR_REVIEW_FIX_THRESHOLD_REJECTED_SOURCE" = "env" ]
}

test_rank_order() {
  [ "$(pr_review_severity_rank blocker)" -gt "$(pr_review_severity_rank major)" ] &&
    [ "$(pr_review_severity_rank major)" -gt "$(pr_review_severity_rank minor)" ] &&
    [ "$(pr_review_severity_rank minor)" -gt "$(pr_review_severity_rank nit)" ] &&
    [ "$(pr_review_severity_rank other)" = 0 ]
}

# ── Bash prints the verdict from the rows ───────────────────────────────────

test_verdict_notes_only() {
  local out
  out=$(_verdict --rows "$FX/comment-notes.rows") || return 1
  [ "$out" = $'VERDICT=pass\nPHASE_VERDICT=PASS\nMET=3\nTOTAL=5\nGAPS=0\nNOTES=2\nTHRESHOLD=major' ]
}

test_verdict_one_partial_gap_among_notes() {
  local out
  out=$(_verdict --rows "$(_rows mixed '1\ta\t⚠️\tmajor\n2\tb\t⚠️\tminor\n3\tc\t⚠️\tnit\n')") || return 1
  grep -qx 'VERDICT=gaps' <<<"$out" && grep -qx 'PHASE_VERDICT=WARN' <<<"$out" &&
    grep -qx 'GAPS=1' <<<"$out" && grep -qx 'NOTES=2' <<<"$out" && grep -qx 'MET=0' <<<"$out"
}

test_verdict_missing_requirement_blocks() {
  local out
  out=$(PR_REVIEW_FIX_SEVERITY=major _verdict --rows "$(_rows miss '1\ta\t✅\n2\tb\t❌\tnit\n')") || return 1
  grep -qx 'VERDICT=gaps' <<<"$out" && grep -qx 'PHASE_VERDICT=BLOCK' <<<"$out"
}

test_verdict_adr_block_with_notes_only() {
  local out
  out=$(_verdict --adr-block --rows "$FX/comment-notes.rows") || return 1
  grep -qx 'VERDICT=pass' <<<"$out" && grep -qx 'PHASE_VERDICT=BLOCK' <<<"$out" && grep -qx 'GAPS=0' <<<"$out"
}

test_verdict_bad_input_exits_2_and_prints_nothing() {
  local f rc out
  : >"$T/empty.rows"
  for f in "$T/absent.rows" "$T/empty.rows" "$(_rows bad '1\ta\t✅\n2\tb\tOK\n')" "$(_rows sevinstatus '1\ta\tminor\n')"; do
    rc=0
    out=$(_verdict --rows "$f" 2>/dev/null) || rc=$?
    [ "$rc" = 2 ] && [ -z "$out" ] || return 1
  done
  rc=0
  out=$(_verdict 2>/dev/null) || rc=$?
  [ "$rc" = 2 ] && [ -z "$out" ] || return 1
  rc=0
  out=$(_verdict --rows "$FX/comment-notes.rows" --bogus 2>/dev/null) || rc=$?
  [ "$rc" = 2 ] && [ -z "$out" ]
}

test_render_agrees_with_verdict() {
  local rows thr v line
  for rows in comment-gaps comment-pass comment-notes comment-severities; do
    for thr in blocker major minor nit; do
      v=$(PR_REVIEW_FIX_SEVERITY=$thr _verdict --rows "$FX/$rows.rows" | sed -n 's/^VERDICT=//p')
      line=$(PR_REVIEW_FIX_SEVERITY=$thr bash "$PRC" render --ticket T-1 --url u --rows "$FX/$rows.rows" |
        grep '^\*\*Verdict:\*\* ')
      case "$v" in
      pass) [[ "$line" == '**Verdict:** ✅'* ]] || return 1 ;;
      gaps) [[ "$line" == '**Verdict:** ⚠️'* ]] || return 1 ;;
      *) return 1 ;;
      esac
    done
  done
}

# ── The rows file itself: a last row with no line end, and an empty cell ────

# A last row that does not end in a newline is a row like any other. Without
# it this file would read as "all met".
test_rows_last_row_without_a_newline_is_counted() {
  local f out rc=0
  f=$(_rows nonl '1\ta\t✅\n2\tb\t❌')
  out=$(pr_review_severity_rows "$f" major) || return 1
  [ "$out" = $'1\t1\t✅\tOK\t-\t-\ta\n2\t2\t❌\tGAP\tmajor\tnone\tb' ] || return 1
  out=$(_verdict --rows "$f") || return 1
  grep -qx 'VERDICT=gaps' <<<"$out" && grep -qx 'GAPS=1' <<<"$out" || return 1
  # The same with a severity cell, and for a file of one row.
  f=$(_rows nonl4 '1\ta\t✅\n2\tb\t⚠️\tminor')
  out=$(pr_review_severity_rows "$f" major) || return 1
  [ "$(tail -1 <<<"$out")" = $'2\t2\t⚠️\tNOTE\tminor\tminor\tb' ] || return 1
  f=$(_rows nonl1 '7\tonly\t⚠️')
  out=$(pr_review_severity_rows "$f" major) || rc=$?
  [ "$rc" = 0 ] && [ "$out" = $'1\t7\t⚠️\tGAP\tmajor\tnone\tonly' ]
}

# Blank lines are ignored and do not count as a position.
test_rows_blank_lines_are_not_rows() {
  local f out
  f=$(_rows blank '\n1\ta\t✅\n\n \n2\tb\t⚠️\tnit\n\n')
  out=$(pr_review_severity_rows "$f" major) || return 1
  [ "$out" = $'1\t1\t✅\tOK\t-\t-\ta\n2\t2\t⚠️\tNOTE\tnit\tnit\tb' ]
}

# An empty severity cell (a tab at the end of the row) is "no value": major.
test_rows_empty_severity_cell_is_major() {
  local f out
  f=$(_rows emptysev '1\tx\t⚠️\t\n2\ty\t⚠️\t\t\n')
  out=$(pr_review_severity_rows "$f" major) || return 1
  [ "$out" = $'1\t1\t⚠️\tGAP\tmajor\tnone\tx\n2\t2\t⚠️\tGAP\tmajor\tnone\ty' ]
}

# An empty requirement cell. `read` with a tab separator takes two tabs for
# one, so the cells after it move one place to the left. Today's rule: such a
# file is refused (exit 2, one stderr line that names the row), whatever the
# other rows say, and the verdict prints nothing. It is never read as a
# passed review. This pins what the code does today.
test_rows_empty_requirement_cell_is_refused_never_passed() {
  local row f rc out err
  for row in '3\t\t❌\tblocker\n' '3\t\t❌\n' '3\t\t⚠️\tminor\n' '3\t\t✅\n' '3\t\t⚠️\n'; do
    f=$(_rows emptyreq "1\\ta\\t✅\\n$row")
    rc=0
    out=$(pr_review_severity_rows "$f" major 2>"$T/emptyreq.err") || rc=$?
    err=$(cat "$T/emptyreq.err")
    [ "$rc" = 2 ] || return 1
    # Only the row before it was printed; the row itself never as a row.
    [ "$out" = $'1\t1\t✅\tOK\t-\t-\ta' ] || return 1
    [ "$(wc -l <<<"$err")" -eq 1 ] && [[ "$err" == "pr-review-severity: row 3 has status "* ]] || return 1
    rc=0
    out=$(_verdict --rows "$f" 2>/dev/null) || rc=$?
    [ "$rc" = 2 ] && [ -z "$out" ] || return 1
    rc=0
    out=$(bash "$PRC" render --ticket T-1 --url u --rows "$f" 2>/dev/null) || rc=$?
    [ "$rc" = 2 ] && ! grep -q 'Verdict' <<<"$out" || return 1
  done
}

for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  _run "$t" "$t"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
