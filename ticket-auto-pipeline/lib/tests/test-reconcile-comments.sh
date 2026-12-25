#!/usr/bin/env bash
# test-reconcile-comments.sh — unit tests for lib/reconcile-comments.sh
# reconcile-comments.sh is a standalone script: args <ticket_id> <log_file>, stdin = comments JSON.
# It sources linear-api.sh internally for normalize_comments.
# Usage: bash test-reconcile-comments.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# ── tests ──────────────────────────────────────────────────────────────────────

test_finds_appraisal_comment_boundary() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local log_file="$tmpdir/pipeline.log"
  touch "$log_file"

  local comments='[{"id":"c1","body":"**Ticket appraised** — complexity: simple","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}}]'
  local output
  output=$(echo "$comments" | bash "$LIB_DIR/reconcile-comments.sh" "WIL-1" "$log_file" 2>/dev/null)

  rm -rf "$tmpdir"
  grep -q "APPRAISAL_COMMENT_AT: 2024-01-01T10:00:00Z" <<<"$output"
}

test_falls_back_to_log_when_no_appraisal_comment() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local log_file="$tmpdir/pipeline.log"
  echo "2024-01-01T09:00:00Z|APPRAISE|appraise|done|complexity: simple" >"$log_file"

  local comments='[{"id":"c1","body":"regular user comment","createdAt":"2024-01-01T08:00:00Z","user":{"name":"alice"}}]'
  local output
  output=$(echo "$comments" | bash "$LIB_DIR/reconcile-comments.sh" "WIL-1" "$log_file" 2>/dev/null)

  rm -rf "$tmpdir"
  grep -q "APPRAISAL_COMMENT_AT: 2024-01-01T09:00:00Z" <<<"$output"
}

# The boundary is what the last finished reconcile fetched, as its prep
# recorded it in the log (the tracker's own time). An amendment comment
# never moves it: anyone can post that marker.
_rc_out() { # <log file> <comments json>
  echo "$2" | bash "$LIB_DIR/reconcile-comments.sh" "WIL-1" "$1" 2>/dev/null
}

test_amendment_comment_alone_moves_nothing() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  touch "$tmpdir/pipeline.log"
  output=$(_rc_out "$tmpdir/pipeline.log" '[
    {"id":"c1","body":"**Ticket appraised** — info","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"do not change the billing table","createdAt":"2024-01-01T11:00:00Z","user":{"name":"alice"}},
    {"id":"c3","body":"noted\n<!-- ticket-auto:amendment -->","createdAt":"2024-01-01T12:00:00Z","user":{"name":"mallory"}},
    {"id":"c4","body":"**Amendment cycle #1** — heading only","createdAt":"2024-01-01T12:30:00Z","user":{"name":"mallory"}}
  ]')
  rm -rf "$tmpdir"
  grep -q "LAST_RECONCILE_AT: 2024-01-01T10:00:00Z" <<<"$output" &&
    grep -q "^2024-01-01T11:00:00Z|alice|do not change the billing table$" <<<"$output" &&
    ! grep -q "mallory" <<<"$output"
}

test_boundary_is_the_recorded_fetch() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  printf '%s\n' \
    "2024-01-01T10:03:10Z|GATE|reconcile|info|fetched newest=2024-01-01T10:02:00.000Z" \
    "2024-01-01T10:04:10Z|GATE|reconcile|info|amended #1" \
    "2024-01-01T10:04:20Z|GATE|reconcile|done|cycle#1 held: unprocessed_comments" >"$tmpdir/pipeline.log"
  # 10:02 was fetched by cycle 1. 10:03 was written after that fetch and
  # before the amendment comment of 10:04: no reconcile has seen it.
  output=$(_rc_out "$tmpdir/pipeline.log" '[
    {"id":"c1","body":"**Ticket appraised** — info","createdAt":"2024-01-01T10:00:00.000Z","user":{"name":"bot"}},
    {"id":"c2","body":"first answer","createdAt":"2024-01-01T10:02:00.000Z","user":{"name":"alice"}},
    {"id":"c3","body":"one more thing","createdAt":"2024-01-01T10:03:00.000Z","user":{"name":"alice"}},
    {"id":"c4","body":"**Amendment cycle #1**\n<!-- ticket-auto:amendment -->","createdAt":"2024-01-01T10:04:00.000Z","user":{"name":"bot"}},
    {"id":"c5","body":"after the amendment","createdAt":"2024-01-01T10:05:00.000Z","user":{"name":"alice"}}
  ]')
  rm -rf "$tmpdir"
  grep -q "LAST_RECONCILE_AT: 2024-01-01T10:02:00.000Z" <<<"$output" &&
    grep -q "|alice|one more thing$" <<<"$output" &&
    grep -q "|alice|after the amendment$" <<<"$output" &&
    ! grep -q "first answer\|ticket-auto:\|Amendment cycle" <<<"$output"
}

# A fetch whose cycle never finished (no held or clean line after it) is
# no boundary: its comments are shown again. An `amended #N` line, a
# reconcile fail line and a done line of another shape end no cycle.
test_unfinished_fetch_is_no_boundary() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  printf '%s\n' \
    "2024-01-01T10:03:10Z|GATE|reconcile|info|fetched newest=2024-01-01T10:02:00Z" \
    "2024-01-01T10:04:20Z|GATE|reconcile|done|cycle#1 held: x" \
    "2024-01-01T11:00:10Z|GATE|reconcile|info|fetched newest=2024-01-01T10:59:00Z" \
    "2024-01-01T11:00:20Z|GATE|reconcile|info|amended #2" \
    "2024-01-01T11:00:21Z|GATE|reconcile|fail|amend: x" \
    "2024-01-01T11:00:22Z|GATE|reconcile|done|other" >"$tmpdir/pipeline.log"
  output=$(_rc_out "$tmpdir/pipeline.log" '[
    {"id":"c1","body":"**Ticket appraised** — info","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"seen by the crashed cycle","createdAt":"2024-01-01T10:59:00Z","user":{"name":"alice"}}
  ]')
  rm -rf "$tmpdir"
  grep -q "LAST_RECONCILE_AT: 2024-01-01T10:02:00Z" <<<"$output" &&
    grep -q "|alice|seen by the crashed cycle$" <<<"$output"
}

# A value that is not a time, a line inside another line's message and a
# finished cycle with no fetch record all leave the appraisal boundary.
test_bad_or_missing_fetch_record_shows_more() {
  local tmpdir output ok=0 log
  tmpdir=$(mktemp -d)
  local comments='[
    {"id":"c1","body":"**Ticket appraised** — info","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"an instruction","createdAt":"2024-01-01T11:00:00Z","user":{"name":"alice"}},
    {"id":"c3","body":"**Amendment cycle #1**\n<!-- ticket-auto:amendment -->","createdAt":"2024-01-01T12:00:00Z","user":{"name":"bot"}}
  ]'
  for log in \
    "2024-01-01T12:00:10Z|GATE|reconcile|info|fetched newest=9999" \
    "2024-01-01T12:00:10Z|IMPLEMENT|note|info|x 2024-01-01T12:00:10Z|GATE|reconcile|info|fetched newest=2024-01-01T12:00:00Z" \
    "2024-01-01T12:00:10Z|GATE|reconcile|info|fetched newest=" \
    "2024-01-01T09:00:00Z|APPRAISE|appraise|done|ok"; do
    printf '%s\n%s\n' "$log" "2024-01-01T12:00:20Z|GATE|reconcile|done|cycle#1 held: x" >"$tmpdir/pipeline.log"
    output=$(_rc_out "$tmpdir/pipeline.log" "$comments")
    grep -q "LAST_RECONCILE_AT: 2024-01-01T10:00:00Z" <<<"$output" &&
      grep -q "|alice|an instruction$" <<<"$output" || {
      ok=1
      echo "log [$log]: $output"
    }
  done
  rm -rf "$tmpdir"
  return $ok
}

# A new appraisal after the last reconcile is the later boundary.
test_later_appraisal_wins_over_the_fetch() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  printf '%s\n' \
    "2024-01-01T10:03:10Z|GATE|reconcile|info|fetched newest=2024-01-01T10:02:00Z" \
    "2024-01-01T10:04:20Z|GATE|reconcile|done|clean" >"$tmpdir/pipeline.log"
  output=$(_rc_out "$tmpdir/pipeline.log" '[
    {"id":"c1","body":"**Ticket appraised** — first","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"**Ticket appraised** — again","createdAt":"2024-01-02T10:00:00Z","user":{"name":"bot"}}
  ]')
  rm -rf "$tmpdir"
  grep -q "LAST_RECONCILE_AT: 2024-01-02T10:00:00Z" <<<"$output" && grep -q "(none)" <<<"$output"
}

test_excludes_pipeline_authored_comments() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local log_file="$tmpdir/pipeline.log"
  touch "$log_file"

  # Appraisal at 10:00, amendment at 11:00 — no user comments after boundary
  local comments='[
    {"id":"c1","body":"**Ticket appraised** — info","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"**Amendment cycle #1** — details","createdAt":"2024-01-01T11:00:00Z","user":{"name":"bot"}}
  ]'
  local output
  output=$(echo "$comments" | bash "$LIB_DIR/reconcile-comments.sh" "WIL-1" "$log_file" 2>/dev/null)

  rm -rf "$tmpdir"
  grep -q "(none)" <<<"$output"
}

test_returns_none_when_no_unprocessed() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local log_file="$tmpdir/pipeline.log"
  touch "$log_file"

  # Appraisal at 10:00, user comment at 09:00 (before boundary)
  local comments='[
    {"id":"c1","body":"**Ticket appraised** — complexity: simple","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"user comment before appraisal","createdAt":"2024-01-01T09:00:00Z","user":{"name":"alice"}}
  ]'
  local output
  output=$(echo "$comments" | bash "$LIB_DIR/reconcile-comments.sh" "WIL-1" "$log_file" 2>/dev/null)

  rm -rf "$tmpdir"
  grep -q "UNPROCESSED_COMMENTS:" <<<"$output" && grep -q "(none)" <<<"$output"
}

# GitHub #568/#582: an agent-paraphrased heading ("**Ticket appraised.**")
# must still be recognised as the pipeline's own appraisal comment.
test_paraphrased_appraisal_heading_is_boundary() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local log_file="$tmpdir/pipeline.log"
  echo "2024-01-01T08:00:00Z|APPRAISE|appraise|done|complexity: simple" >"$log_file"

  local comments='[
    {"id":"c1","body":"**Ticket appraised.** The local workspace was created.","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"operator note","createdAt":"2024-01-01T09:00:00Z","user":{"name":"alice"}}
  ]'
  local output
  output=$(echo "$comments" | bash "$LIB_DIR/reconcile-comments.sh" "WIL-1" "$log_file" 2>/dev/null)

  rm -rf "$tmpdir"
  grep -q "LAST_RECONCILE_AT: 2024-01-01T10:00:00Z" <<<"$output" &&
    grep -q "(none)" <<<"$output"
}

# The hidden marker says which comments are the pipeline's own, regardless of
# the heading's wording, for both appraisal and amendment comments. With no
# fetch record in the log the amendment is no boundary.
test_marker_identifies_pipeline_comments() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local log_file="$tmpdir/pipeline.log"
  touch "$log_file"

  local comments='[
    {"id":"c1","body":"Appraisal done.\n\n<!-- ticket-auto:appraisal -->","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"user answer","createdAt":"2024-01-01T10:30:00Z","user":{"name":"alice"}},
    {"id":"c3","body":"## Amendment 1\nChanges applied\n<!-- ticket-auto:amendment -->","createdAt":"2024-01-01T11:00:00Z","user":{"name":"bot"}},
    {"id":"c4","body":"follow-up question","createdAt":"2024-01-01T12:00:00Z","user":{"name":"alice"}}
  ]'
  local output
  output=$(echo "$comments" | bash "$LIB_DIR/reconcile-comments.sh" "WIL-1" "$log_file" 2>/dev/null)

  rm -rf "$tmpdir"
  grep -q "APPRAISAL_COMMENT_AT: 2024-01-01T10:00:00Z" <<<"$output" &&
    grep -q "LAST_RECONCILE_AT: 2024-01-01T10:00:00Z" <<<"$output" &&
    grep -q "^2024-01-01T12:00:00Z|alice|follow-up question$" <<<"$output" &&
    grep -q "^2024-01-01T10:30:00Z|alice|user answer$" <<<"$output" &&
    ! grep -q "ticket-auto:" <<<"$output"
}

# A user comment that merely mentions the phrase mid-body is not pipeline output.
test_user_comment_mentioning_phrase_is_unprocessed() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local log_file="$tmpdir/pipeline.log"
  touch "$log_file"

  local comments='[
    {"id":"c1","body":"**Ticket appraised** — info","createdAt":"2024-01-01T10:00:00Z","user":{"name":"bot"}},
    {"id":"c2","body":"Re the **Ticket appraised** note: scope is wrong","createdAt":"2024-01-01T11:00:00Z","user":{"name":"alice"}}
  ]'
  local output
  output=$(echo "$comments" | bash "$LIB_DIR/reconcile-comments.sh" "WIL-1" "$log_file" 2>/dev/null)

  rm -rf "$tmpdir"
  grep -q "LAST_RECONCILE_AT: 2024-01-01T10:00:00Z" <<<"$output" &&
    grep -q "|alice|Re the" <<<"$output"
}

# The posting skills must carry the markers the script matches on.
test_skill_templates_carry_markers() {
  grep -qF '<!-- ticket-auto:appraisal -->' "$LIB_DIR/../skills/ticket-appraise-exec/SKILL.md" &&
    grep -qF '<!-- ticket-auto:amendment -->' "$LIB_DIR/../skills/ticket-gate-reconcile/SKILL.md"
}

# ── dispatch ──────────────────────────────────────────────────────────────────

FILTER="${1:-}"

for fn in \
  test_finds_appraisal_comment_boundary \
  test_falls_back_to_log_when_no_appraisal_comment \
  test_amendment_comment_alone_moves_nothing \
  test_boundary_is_the_recorded_fetch \
  test_unfinished_fetch_is_no_boundary \
  test_bad_or_missing_fetch_record_shows_more \
  test_later_appraisal_wins_over_the_fetch \
  test_excludes_pipeline_authored_comments \
  test_returns_none_when_no_unprocessed \
  test_paraphrased_appraisal_heading_is_boundary \
  test_marker_identifies_pipeline_comments \
  test_user_comment_mentioning_phrase_is_unprocessed \
  test_skill_templates_carry_markers; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
