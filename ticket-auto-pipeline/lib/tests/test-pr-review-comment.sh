#!/usr/bin/env bash
# test-pr-review-comment.sh — unit tests for lib/pr-review-comment.sh, the
# findings comment ticket-pr-review writes (Step 6) and ticket-pr-iterate
# reads (Step 2c) (skill-deterministic-extraction 2).
#
# fixtures/pr-review/comment-gaps.md and comment-pass.md are the Step 6
# heredoc template from the pre-extraction SKILL.md, filled in by hand. Since
# review-finding-rule they are the old-format parse fixtures: render no longer
# writes that table, parse still reads it (every ⚠️/❌ row a gap).
# comment-gaps-v2.md, comment-pass-v2.md, comment-severities.md and
# comment-notes.md are the expected comments in the current format (Severity
# column, fix threshold line). render must reproduce them byte for byte; parse
# must recover every field render wrote.
# Usage: bash test-pr-review-comment.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
PRC="$LIB_DIR/pr-review-comment.sh"
FX="$SCRIPT_DIR/fixtures/pr-review"
URL="https://linear.app/acme/issue/TEST-7"
DETECT_SH="$PLUGIN_DIR/skills/ticket-detect-resume/detect-resume.sh"

exec </dev/null

# The fix threshold must come only from what each case sets.
unset PR_REVIEW_FIX_SEVERITY REPOS_ROOT LOG_FILE TAP_LOG TICKET_ID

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

_render_gaps() {
  bash "$PRC" render --ticket TEST-7 --url "$URL" --rows "$FX/comment-gaps.rows" \
    --impact "$FX/comment-gaps.impact" --next-steps "$FX/comment-gaps.steps"
}

# _render <rows fixture name> — render with only the rows file.
_render() {
  bash "$PRC" render --ticket TEST-7 --url "$URL" --rows "$FX/$1.rows"
}

# _rows <name> <printf format> — a rows file. Prints its path.
_rows() {
  # shellcheck disable=SC2059
  printf "$2" >"$T/$1.rows"
  printf '%s\n' "$T/$1.rows"
}

test_render_gaps_matches_fixture() {
  diff <(_render_gaps) "$FX/comment-gaps-v2.md" >/dev/null
}

test_render_pass_matches_fixture() {
  diff <(_render comment-pass) "$FX/comment-pass-v2.md" >/dev/null
}

test_render_severities_matches_fixture() {
  diff <(_render comment-severities) "$FX/comment-severities.md" >/dev/null
}

test_render_notes_only_matches_fixture() {
  diff <(_render comment-notes) "$FX/comment-notes.md" >/dev/null
}

test_round_trip_recovers_every_field() {
  local parsed
  parsed=$(_render_gaps | bash "$PRC" parse) || return 1
  grep -qx 'TICKET=TEST-7' <<<"$parsed" && grep -qx "URL=$URL" <<<"$parsed" &&
    grep -qx 'VERDICT=gaps' <<<"$parsed" && grep -qx 'GAPS=2' <<<"$parsed" &&
    grep -qx 'NOTES=0' <<<"$parsed" && grep -qx 'THRESHOLD=major' <<<"$parsed" &&
    diff <(grep '^ROW' <<<"$parsed" | cut -f2-4) \
      <(awk -F'\t' '{print $1 "\t" $3 "\t" $2}' "$FX/comment-gaps.rows") >/dev/null &&
    diff <(grep '^IMPACT' <<<"$parsed" | cut -f2-) "$FX/comment-gaps.impact" >/dev/null &&
    diff <(grep '^NEXT_STEP' <<<"$parsed" | cut -f2-) "$FX/comment-gaps.steps" >/dev/null
}

test_pass_verdict_parses_with_no_gaps() {
  local parsed f
  for f in comment-pass.md comment-pass-v2.md; do
    parsed=$(bash "$PRC" parse "$FX/$f") || return 1
    grep -qx 'VERDICT=pass' <<<"$parsed" && grep -qx 'GAPS=0' <<<"$parsed" &&
      grep -qx 'NOTES=0' <<<"$parsed" || return 1
  done
}

# Rows with all four severities and both non-✅ statuses, threshold major.
test_round_trip_with_severities() {
  local parsed
  parsed=$(_render comment-severities | bash "$PRC" parse) || return 1
  diff <(grep '^ROW' <<<"$parsed") - >/dev/null <<'EOF' || return 1
ROW	1	✅	Login button is shown on the home page	OK	-
ROW	2	⚠️	Session token is rotated on login	GAP	blocker
ROW	3	❌	Audit row is written	GAP	major
ROW	4	⚠️	Error text names the field	GAP	major
ROW	5	⚠️	Spinner is shown while saving	NOTE	minor
ROW	6	⚠️	Help text uses sentence case	NOTE	nit
ROW	7	❌	Locked account is refused	GAP	blocker
EOF
  grep -qx 'THRESHOLD=major' <<<"$parsed" && grep -qx 'GAPS=4' <<<"$parsed" &&
    grep -qx 'NOTES=2' <<<"$parsed" && grep -qx 'VERDICT=gaps' <<<"$parsed"
}

# The effective severity comes back, not the word the agent wrote.
test_floor_is_what_comes_back() {
  local parsed
  parsed=$(bash "$PRC" render --ticket T-1 --url u --rows "$(_rows floor '1\tx\t❌\tnit\n')" |
    bash "$PRC" parse) || return 1
  grep -qx $'ROW\t1\t❌\tx\tGAP\tmajor' <<<"$parsed"
}

test_requirement_text_with_pipe_and_the_word_note() {
  local parsed
  parsed=$(bash "$PRC" render --ticket T-1 --url u --rows "$(_rows pipe '1\ta | b (note)\t⚠️\tmajor\n')" |
    bash "$PRC" parse) || return 1
  grep -qx $'ROW\t1\t⚠️\ta | b (note)\tGAP\tmajor' <<<"$parsed" && grep -qx 'NOTES=0' <<<"$parsed"
}

# A comment from before the Severity column: every ⚠️/❌ row is a gap and the
# first four fields of each ROW line are what they always were.
test_old_format_comment_is_all_gaps() {
  local parsed
  parsed=$(bash "$PRC" parse "$FX/comment-gaps.md") || return 1
  diff <(grep '^ROW' <<<"$parsed") - >/dev/null <<'EOF' || return 1
ROW	1	✅	Login button is shown on the home page	OK	-
ROW	2	⚠️	Error text reads "Bad | input"	GAP	-
ROW	3	❌	Audit row is written	GAP	-
EOF
  grep -qx 'GAPS=2' <<<"$parsed" && grep -qx 'NOTES=0' <<<"$parsed" &&
    grep -qx 'THRESHOLD=' <<<"$parsed" && grep -qx 'VERDICT=gaps' <<<"$parsed" &&
    diff <(grep '^IMPACT' <<<"$parsed" | cut -f2-) "$FX/comment-gaps.impact" >/dev/null &&
    diff <(grep '^NEXT_STEP' <<<"$parsed" | cut -f2-) "$FX/comment-gaps.steps" >/dev/null
}

# parse never reads the environment or a CLAUDE.md.
test_threshold_changed_between_review_and_iterate() {
  local d="$T/proj"
  mkdir -p "$d"
  printf 'PR_REVIEW_FIX_SEVERITY = nit\n' >"$d/CLAUDE.md"
  PR_REVIEW_FIX_SEVERITY=major _render comment-severities >"$T/sev.md" || return 1
  bash "$PRC" parse "$T/sev.md" >"$T/parse-unset.out" || return 1
  PR_REVIEW_FIX_SEVERITY=nit REPOS_ROOT="$d" bash "$PRC" parse "$T/sev.md" >"$T/parse-nit.out" || return 1
  cmp -s "$T/parse-unset.out" "$T/parse-nit.out" && grep -q $'\tNOTE\tnit$' "$T/parse-unset.out"
}

test_passing_review_with_notes() {
  local comment parsed
  comment=$(_render comment-notes) || return 1
  grep -qx '\*\*Verdict:\*\* ✅ No gaps to fix — 2 notes recorded' <<<"$comment" &&
    ! grep -q 'All requirements addressed' <<<"$comment" || return 1
  parsed=$(bash "$PRC" parse <<<"$comment") || return 1
  grep -qx 'VERDICT=pass' <<<"$parsed" && grep -qx 'GAPS=0' <<<"$parsed" && grep -qx 'NOTES=2' <<<"$parsed"
}

test_single_note_is_singular_and_next_steps_need_a_gap() {
  local comment
  comment=$(bash "$PRC" render --ticket T-1 --url u --next-steps "$FX/comment-gaps.steps" \
    --rows "$(_rows one '1\tx\t⚠️\tnit\n')") || return 1
  grep -qx '\*\*Verdict:\*\* ✅ No gaps to fix — 1 note recorded' <<<"$comment" &&
    ! grep -q 'Suggested next steps' <<<"$comment"
}

test_threshold_line_and_notes_sentence() {
  local comment
  comment=$(PR_REVIEW_FIX_SEVERITY=nit _render comment-notes) || return 1
  grep -qx '\*\*Fix threshold:\*\* nit' <<<"$comment" && ! grep -q '(note)' <<<"$comment" || return 1
  comment=$(_render comment-notes) || return 1
  [ "$(grep -c '^Rows marked `(note)` are recorded in the ticket notes and are not fixed in this ticket\.$' <<<"$comment")" = 1 ]
}

# An old-format comment followed by a new-format one, and the reverse.
test_last_comment_wins_across_formats() {
  local parsed
  parsed=$(cat "$FX/comment-gaps.md" "$FX/comment-notes.md" | bash "$PRC" parse) || return 1
  grep -qx 'VERDICT=pass' <<<"$parsed" && grep -qx 'NOTES=2' <<<"$parsed" &&
    grep -qx 'THRESHOLD=major' <<<"$parsed" && ! grep -q '^ROW.*Audit row is written.*GAP' <<<"$parsed" &&
    [ "$(grep -c '^ROW' <<<"$parsed")" = 5 ] || return 1
  parsed=$(cat "$FX/comment-notes.md" "$FX/comment-gaps.md" | bash "$PRC" parse) || return 1
  grep -qx 'THRESHOLD=' <<<"$parsed" && grep -qx 'NOTES=0' <<<"$parsed" && grep -qx 'GAPS=2' <<<"$parsed"
}

# ── META|pr-review-severity (verdict --log-file only) ───────────────────────

_sev_json() { grep '|META|pr-review-severity|info|' "$1" | cut -d'|' -f5-; }

test_severity_line_for_a_mixed_review() {
  local log="$T/mixed-pipeline.log" rows json
  rows=$(_rows mixed '1\ta\t✅\n2\tb\t✅\n3\tc\t✅\n4\td\t⚠️\tmajor\n5\te\t⚠️\tminor\n')
  bash "$PRC" verdict --rows "$rows" --log-file "$log" >/dev/null || return 1
  [ "$(wc -l <"$log")" = 1 ] && grep -Eq '^[0-9T:Z-]+\|META\|pr-review-severity\|info\|\{' "$log" || return 1
  json=$(_sev_json "$log")
  [ "$(jq -c '[.rule, .threshold, .met, .total, .gaps, .notes, (.rows | length)]' <<<"$json")" = '[2,"major",3,5,1,1,2]' ] &&
    [ "$(jq -c '.rows' <<<"$json")" = '[{"n":4,"status":"partial","agent":"major","effective":"major"},{"n":5,"status":"partial","agent":"minor","effective":"minor"}]' ] &&
    [ "$(jq -r 'keys_unsorted | join(",")' <<<"$json")" = 'rule,threshold,met,total,gaps,notes,rows' ]
}

test_severity_line_agent_word_not_on_the_scale() {
  local log="$T/invalid-pipeline.log" rows
  rows=$(_rows invalid '1\ta\t⚠️\ttrivial <script>\n2\tb\t❌\n')
  bash "$PRC" verdict --rows "$rows" --log-file "$log" >/dev/null || return 1
  [ "$(_sev_json "$log" | jq -c '.rows')" = '[{"n":1,"status":"partial","agent":"invalid","effective":"major"},{"n":2,"status":"missing","agent":"none","effective":"major"}]' ] &&
    ! grep -q 'trivial' "$log" && ! grep -q 'script' "$log"
}

test_severity_line_holds_no_row_text() {
  local log="$T/text-pipeline.log" rows
  rows=$(_rows text 'R-zebra7\tThe quokkamarker field is saved\t⚠️\tminor\n1\tok\t✅\n')
  bash "$PRC" verdict --rows "$rows" --log-file "$log" >/dev/null || return 1
  ! grep -q 'quokkamarker' "$log" && ! grep -q 'zebra7' "$log" &&
    # A row number that is not digits is replaced by the row's position.
    [ "$(_sev_json "$log" | jq -c '.rows[0].n')" = 1 ]
}

test_render_and_verdict_without_log_file_write_nothing() {
  local d="$T/quiet" out
  mkdir -p "$d/logs"
  (
    cd "$d" && export LOG_FILE="$d/logs/TEST-7-pipeline.log" TAP_LOG="$d/logs/TEST-7-pipeline.log" &&
      bash "$PRC" render --ticket TEST-7 --url "$URL" --rows "$FX/comment-severities.rows" >/dev/null &&
      bash "$PRC" verdict --rows "$FX/comment-severities.rows" >/dev/null &&
      bash "$PRC" parse "$FX/comment-severities.md" >/dev/null
  ) || return 1
  [ -z "$(find "$d" -type f)" ] || return 1
  # An unwritable log file never changes the verdict or the exit code.
  out=$(bash "$PRC" verdict --rows "$FX/comment-notes.rows" --log-file "$T/quiet/logs" 2>/dev/null) || return 1
  grep -qx 'VERDICT=pass' <<<"$out"
}

# detect-resume.sh gives the same routing variables with and without the line.
_detect() {
  local d="$T/$1"
  shift
  mkdir -p "$d/logs"
  printf '%s\n' "$@" >"$d/logs/TEST-7-pipeline.log"
  (cd "$d" && CLAUDE_SKILLS_LIB="$LIB_DIR" bash "$DETECT_SH" TEST-7 2>/dev/null)
}

test_detect_resume_ignores_the_severity_line() {
  local sev='2026-07-05T10:00:05Z|META|pr-review-severity|info|{"rule":2,"threshold":"major","met":3,"total":5,"gaps":1,"notes":1,"rows":[{"n":4,"status":"partial","agent":"major","effective":"major"},{"n":5,"status":"partial","agent":"minor","effective":"minor"}]}'
  local a b
  a=$(_detect dr-without \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|implemented" \
    "2026-07-05T10:00:02Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:03Z|PR-REVIEW|pr-review|waiting|Agent launched" \
    "2026-07-05T10:00:06Z|PR-REVIEW|post-findings|done|Verdict: ⚠️" \
    "2026-07-05T10:00:07Z|PR-REVIEW|pr-review|done|WARN") || true
  b=$(_detect dr-with \
    "2026-07-05T10:00:00Z|META|schema|info|1" \
    "2026-07-05T10:00:01Z|IMPLEMENT|implement|done|implemented" \
    "2026-07-05T10:00:02Z|VERIFY|verify|done|PASS" \
    "2026-07-05T10:00:03Z|PR-REVIEW|pr-review|waiting|Agent launched" \
    "$sev" \
    "2026-07-05T10:00:06Z|PR-REVIEW|post-findings|done|Verdict: ⚠️" \
    "2026-07-05T10:00:07Z|PR-REVIEW|pr-review|done|WARN") || true
  grep -q '^  RESUME_STEP:' <<<"$a" && grep -q '^  ITERATION:' <<<"$a" && [ "$a" = "$b" ]
}

# A re-reviewed PR carries several review comments; the last one wins.
test_parse_uses_last_review_comment() {
  local parsed
  parsed=$(cat "$FX/comment-gaps.md" "$FX/comment-pass.md" | bash "$PRC" parse) || return 1
  grep -qx 'VERDICT=pass' <<<"$parsed" && ! grep -q '^ROW.*Audit row' <<<"$parsed" || return 1
  parsed=$(cat "$FX/comment-gaps-v2.md" "$FX/comment-pass-v2.md" | bash "$PRC" parse) || return 1
  grep -qx 'VERDICT=pass' <<<"$parsed" && ! grep -q '^ROW.*Audit row' <<<"$parsed"
}

test_parse_without_review_comment_fails() {
  local rc=0
  printf 'LGTM\n' | bash "$PRC" parse >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || return 1
  rc=0
  sed '/^\*\*Verdict/d' "$FX/comment-pass.md" | bash "$PRC" parse >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ]
}

# ⚠ without the variation selector (U+FE0F) is the same status.
test_warning_sign_without_variation_selector() {
  local d rows out
  d=$(mktemp -d)
  printf '1\tx\t\xe2\x9a\xa0\n' >"$d/rows"
  out=$(bash "$PRC" render --ticket T-1 --url u --rows "$d/rows" | bash "$PRC" parse)
  rm -rf "$d"
  grep -qx $'ROW\t1\t⚠️\tx\tGAP\tmajor' <<<"$out" && grep -qx 'VERDICT=gaps' <<<"$out"
}

test_render_rejects_bad_status_and_no_rows() {
  local d rc=0 rc2=0
  d=$(mktemp -d)
  printf '1\tx\tOK\n' >"$d/bad"
  : >"$d/empty"
  # A fourth field is the severity now, never part of the status.
  printf '1\tx\t⚠️\tminor\n' >"$d/four"
  bash "$PRC" render --ticket T-1 --url u --rows "$d/four" >/dev/null 2>&1 || return 1
  bash "$PRC" render --ticket T-1 --url u --rows "$d/bad" >/dev/null 2>&1 || rc=$?
  bash "$PRC" render --ticket T-1 --url u --rows "$d/empty" >/dev/null 2>&1 || rc2=$?
  rm -rf "$d"
  [ "$rc" = 2 ] && [ "$rc2" = 2 ]
}

test_no_high_risk_no_warning_line() {
  local d
  d=$(mktemp -d)
  printf 'AuditWriter\tLOW\n' >"$d/impact"
  bash "$PRC" render --ticket T-1 --url u --rows "$FX/comment-pass.rows" --impact "$d/impact" >"$d/out"
  local ok=1
  grep -q '### Structural impact' "$d/out" && ! grep -q 'High structural impact' "$d/out" || ok=0
  rm -rf "$d"
  [ "$ok" = 1 ]
}

# review-finding-rule slice 3: the review skill runs `verdict` with the ticket
# env (REPOS_ROOT set), then hands the printed THRESHOLD to `render` and
# `review-notes.sh write` through PR_REVIEW_FIX_SEVERITY. Those two calls then
# agree with `verdict` even in a shell that has no REPOS_ROOT.
test_printed_threshold_carries_to_render_and_notes() {
  local d="$T/carry" v thr notes
  mkdir -p "$d/proj"
  printf 'PR_REVIEW_FIX_SEVERITY: blocker\n' >"$d/proj/CLAUDE.md"
  v=$(REPOS_ROOT="$d/proj" bash "$PRC" verdict --rows "$FX/comment-severities.rows") || return 1
  thr=$(sed -n 's/^THRESHOLD=//p' <<<"$v")
  notes=$(sed -n 's/^NOTES=//p' <<<"$v")
  [ "$thr" = blocker ] && [ "$notes" = 4 ] || return 1
  # Same shell shape as the skill's Step 6 fence: no REPOS_ROOT, the value exported.
  (
    export PR_REVIEW_FIX_SEVERITY="$thr"
    _render comment-severities >"$d/comment.md" &&
      bash "$LIB_DIR/review-notes.sh" write "$d/notes.md" 12 2026-01-01 "$FX/comment-severities.rows" >"$d/notes.out"
  ) || return 1
  grep -qx '\*\*Fix threshold:\*\* blocker' "$d/comment.md" &&
    [ "$(grep -c '(note) |' "$d/comment.md")" = "$notes" ] &&
    grep -qx "NOTES=$notes" "$d/notes.out" &&
    grep -q '(fix threshold: blocker)' "$d/notes.md" || return 1
  # Without the hand-over the two calls fall back to the default and disagree.
  _render comment-severities >"$d/default.md" || return 1
  [ "$(grep -c '(note) |' "$d/default.md")" != "$notes" ]
}

test_skills_use_the_script() {
  local review="$PLUGIN_DIR/skills/ticket-pr-review/SKILL.md"
  local iterate="$PLUGIN_DIR/skills/ticket-pr-iterate/SKILL.md"
  grep -q 'pr-review-comment.sh" render' "$review" &&
    grep -q 'pr-review-comment.sh" parse' "$iterate" &&
    ! grep -q '^## Ticket alignment review' "$review"
}

for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  _run "$t" "$t"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
