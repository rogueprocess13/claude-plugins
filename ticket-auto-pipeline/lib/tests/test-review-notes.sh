#!/usr/bin/env bash
# test-review-notes.sh — lib/review-notes.sh (review-finding-rule): the notes
# of a PR review, written into the ticket's notes.md as one block per pull
# request. One case per scenario of the pr-review-severity spec requirement
# "Notes are recorded in the ticket's notes file", plus the write-error,
# bad-input and CLI paths.
# Usage: bash test-review-notes.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RN="$LIB_DIR/review-notes.sh"
CP="$LIB_DIR/corrections-parse.sh"

exec </dev/null

# The threshold must come only from what each case sets.
unset PR_REVIEW_FIX_SEVERITY REPOS_ROOT LOG_FILE TAP_LOG TICKET_ID

source "$RN"
# A short wait keeps the lock-timeout case quick. The lib sets the variable
# on every source, so it is changed here, after the source.
REVIEW_NOTES_LOCK_WAIT=1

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

# _dir <name> — a fresh ticket dir. Prints its path.
_dir() {
  mkdir -p "$T/$1"
  printf '%s\n' "$T/$1"
}

# Rows files. At the default threshold (major): one-note has 1 note,
# two-notes has 2 other notes and 1 gap, no-notes has a gap and no note.
_rows_one_note() {
  printf '1\tLogin form validates email\t✅\n2\tError text is translated\t⚠️\tminor\n' >"$1"
}
_rows_two_notes() {
  printf '1\tLogin form validates email\t✅\n3\tButton label casing\t⚠️\tnit\n4\tRetry | backoff is documented\t⚠️\tminor\n5\tAudit entry is written\t❌\tnit\n' >"$1"
}
_rows_no_notes() {
  printf '1\tLogin form validates email\t✅\n5\tAudit entry is written\t❌\n' >"$1"
}

_blocks() { grep -c '^<!-- REVIEW-NOTES pr=' "$1" || true; }
_entries() { grep -c '^- #' "$1" || true; }

# ── First note ───────────────────────────────────────────────────────────────

test_first_note_creates_section_and_block() {
  local d out
  d=$(_dir first)
  printf '# Notes\n\n## Complexity\nScore: simple\n' >"$d/notes.md"
  _rows_one_note "$d/rows.tsv"
  out=$(review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv") || return 1
  [ "$out" = $'REVIEW_NOTES=written\nNOTES=1' ] || {
    echo "unexpected output: $out"
    return 1
  }
  diff - "$d/notes.md" <<'EOF' || return 1
# Notes

## Complexity
Score: simple

## Review Notes

<!-- REVIEW-NOTES pr=12 -->
### PR #12 — 2026-01-15 (fix threshold: major)
- #2 ⚠️ minor — Error text is translated
<!-- /REVIEW-NOTES pr=12 -->
EOF
}

test_first_note_when_notes_md_is_absent() {
  local d
  d=$(_dir absent)
  _rows_one_note "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  [ "$(head -1 "$d/notes.md")" = "## Review Notes" ] && [ "$(_blocks "$d/notes.md")" -eq 1 ]
}

test_no_notes_and_no_block_leaves_the_file_alone() {
  local d out
  d=$(_dir untouched)
  printf '# Notes\nlast line without a newline' >"$d/notes.md"
  cp "$d/notes.md" "$d/before"
  _rows_no_notes "$d/rows.tsv"
  out=$(review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv") || return 1
  [ "$out" = $'REVIEW_NOTES=none\nNOTES=0' ] || return 1
  cmp -s "$d/before" "$d/notes.md" || return 1
  # ... and a notes.md that does not exist is not created.
  review_notes_write "$d/missing.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  [ ! -e "$d/missing.md" ]
}

test_file_without_trailing_newline_gets_a_section() {
  local d
  d=$(_dir nonl)
  printf '# Notes\nlast line without a newline' >"$d/notes.md"
  _rows_one_note "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  [ "$(sed -n 2p "$d/notes.md")" = "last line without a newline" ] &&
    [ -z "$(sed -n 3p "$d/notes.md")" ] &&
    [ "$(sed -n 4p "$d/notes.md")" = "## Review Notes" ] &&
    [ "$(_blocks "$d/notes.md")" -eq 1 ]
}

# ── Review repeated ──────────────────────────────────────────────────────────

test_repeat_with_other_notes_replaces_the_block() {
  local d
  d=$(_dir repeat)
  printf '# Notes\n' >"$d/notes.md"
  _rows_one_note "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  _rows_two_notes "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-16 "$d/rows.tsv" >/dev/null || return 1
  [ "$(_blocks "$d/notes.md")" -eq 1 ] && [ "$(_entries "$d/notes.md")" -eq 2 ] || return 1
  grep -qxF -- '- #3 ⚠️ nit — Button label casing' "$d/notes.md" || return 1
  # A pipe in the row text is copied as it is.
  grep -qxF -- '- #4 ⚠️ minor — Retry | backoff is documented' "$d/notes.md" || return 1
  grep -qxF '### PR #12 — 2026-01-16 (fix threshold: major)' "$d/notes.md" || return 1
  # The gap row (❌, floored to major) and the old note are not there.
  ! grep -q 'Audit entry\|Error text' "$d/notes.md"
}

test_repeat_with_no_notes_removes_the_block() {
  local d out
  d=$(_dir remove)
  printf '# Notes\n\n## Review Notes\n\n## Session Log\n- started\n' >"$d/notes.md"
  cp "$d/notes.md" "$d/before"
  _rows_one_note "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  [ "$(_blocks "$d/notes.md")" -eq 1 ] || return 1
  _rows_no_notes "$d/rows.tsv"
  out=$(review_notes_write "$d/notes.md" 12 2026-01-16 "$d/rows.tsv") || return 1
  [ "$out" = $'REVIEW_NOTES=removed\nNOTES=0' ] || return 1
  [ "$(_blocks "$d/notes.md")" -eq 0 ] || return 1
  # The heading stays, and the file is byte for byte what it was before.
  cmp -s "$d/before" "$d/notes.md"
}

# ── Two pull requests ────────────────────────────────────────────────────────

test_two_pull_requests_keep_one_block_each() {
  local d before12
  d=$(_dir two)
  printf '# Notes\n' >"$d/notes.md"
  _rows_one_note "$d/rows12.tsv"
  _rows_two_notes "$d/rows15.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows12.tsv" >/dev/null || return 1
  before12=$(sed -n '/^<!-- REVIEW-NOTES pr=12 -->$/,/^<!-- \/REVIEW-NOTES pr=12 -->$/p' "$d/notes.md")
  review_notes_write "$d/notes.md" 15 2026-01-17 "$d/rows15.tsv" >/dev/null || return 1
  [ "$(_blocks "$d/notes.md")" -eq 2 ] || return 1
  [ "$(grep -c '^## Review Notes$' "$d/notes.md")" -eq 1 ] || return 1
  [ "$before12" = "$(sed -n '/^<!-- REVIEW-NOTES pr=12 -->$/,/^<!-- \/REVIEW-NOTES pr=12 -->$/p' "$d/notes.md")" ] || return 1
  # PR 1 is not PR 12 or PR 15: its write and its removal touch neither.
  review_notes_write "$d/notes.md" 1 2026-01-18 "$d/rows12.tsv" >/dev/null || return 1
  [ "$(_blocks "$d/notes.md")" -eq 3 ] || return 1
  _rows_no_notes "$d/rows1.tsv"
  review_notes_write "$d/notes.md" 1 2026-01-18 "$d/rows1.tsv" >/dev/null || return 1
  [ "$(_blocks "$d/notes.md")" -eq 2 ] &&
    grep -q '^<!-- REVIEW-NOTES pr=12 -->$' "$d/notes.md" &&
    grep -q '^<!-- REVIEW-NOTES pr=15 -->$' "$d/notes.md"
}

test_threshold_decides_what_is_a_note() {
  local d
  d=$(_dir threshold)
  printf '# Notes\n' >"$d/notes.md"
  _rows_two_notes "$d/rows.tsv"
  PR_REVIEW_FIX_SEVERITY=blocker review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  # At `blocker` the ❌ row (effective major) is a note too.
  [ "$(_entries "$d/notes.md")" -eq 3 ] || return 1
  grep -qxF '### PR #12 — 2026-01-15 (fix threshold: blocker)' "$d/notes.md" || return 1
  grep -qxF -- '- #5 ❌ major — Audit entry is written' "$d/notes.md" || return 1
  PR_REVIEW_FIX_SEVERITY=nit review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  [ "$(_blocks "$d/notes.md")" -eq 0 ]
}

# ── Corrections blocks are kept ──────────────────────────────────────────────

test_corrections_blocks_and_other_sections_are_kept() {
  local d before after
  d=$(_dir corrections)
  cat >"$d/notes.md" <<'EOF'
# Notes

## Complexity
Score: simple

<!-- CORRECTIONS -->
- fact: the service reads the flag at start
- source: appraise
- corrected: it reads the flag on every request
<!-- /CORRECTIONS -->

## Review Notes

## Session Log
- started
<!-- CORRECTIONS -->
- fact: the table has a unique index
- source: exec
- corrected: the index is not unique
<!-- /CORRECTIONS -->
EOF
  cp "$d/notes.md" "$d/before"
  # corrections-parse.sh sets shell options when sourced: read it in a subshell.
  before=$(bash "$CP" get "$d/notes.md") || return 1
  grep -q '^CORRECTION_COUNT=2$' <<<"$before" || return 1
  _rows_one_note "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  _rows_two_notes "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-16 "$d/rows.tsv" >/dev/null || return 1
  after=$(bash "$CP" get "$d/notes.md") || return 1
  [ "$before" = "$after" ] || {
    echo "get_corrections changed"
    return 1
  }
  # The block sits in its section, and nothing else moved: without the
  # block and the blank line above it the file is the original.
  [ "$(_blocks "$d/notes.md")" -eq 1 ] || return 1
  [ "$(grep -n '^<!-- REVIEW-NOTES pr=12 -->$' "$d/notes.md" | cut -d: -f1)" -eq 14 ] || return 1
  _rows_no_notes "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-17 "$d/rows.tsv" >/dev/null || return 1
  cmp -s "$d/before" "$d/notes.md" || return 1
  # A correction appended after a block is written is still read, and a
  # later notes write keeps it.
  _rows_one_note "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-18 "$d/rows.tsv" >/dev/null || return 1
  bash "$CP" append "$d/notes.md" "the job runs hourly" wiki "it runs daily" || return 1
  review_notes_write "$d/notes.md" 15 2026-01-18 "$d/rows.tsv" >/dev/null || return 1
  after=$(bash "$CP" get "$d/notes.md") || return 1
  grep -q '^CORRECTION_COUNT=3$' <<<"$after" && [ "$(_blocks "$d/notes.md")" -eq 2 ]
}

# ── Lock ─────────────────────────────────────────────────────────────────────

# _hold_lock <lockfile> <seconds> — holds the notes lock in the background
# and returns once it is held. Prints the holder's pid.
_hold_lock() {
  local lock="$1" secs="$2" pid i
  flock "$lock" sleep "$secs" >/dev/null 2>&1 &
  pid=$!
  for i in $(seq 1 50); do
    if ! flock -n "$lock" true 2>/dev/null; then
      break
    fi
    sleep 0.1
  done
  printf '%s\n' "$pid"
}

test_locked_by_another_writer_times_out_unchanged() {
  local d rc=0 pid err
  d=$(_dir locked)
  printf '# Notes\n\n## Review Notes\n' >"$d/notes.md"
  cp "$d/notes.md" "$d/before"
  _rows_one_note "$d/rows.tsv"
  pid=$(_hold_lock "$d/notes.md.lock" 4)
  err=$(review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" 2>&1 >/dev/null) || rc=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$rc" -eq 3 ] || {
    echo "expected rc 3, got $rc"
    return 1
  }
  grep -q 'was not free within 1s' <<<"$err" || return 1
  cmp -s "$d/before" "$d/notes.md" || return 1
  # No temp file is left behind.
  [ -z "$(find "$d" -name '*.review-notes.tmp.*')" ]
}

test_waits_for_a_writer_that_releases_in_time() {
  local d pid
  d=$(_dir waits)
  printf '# Notes\n' >"$d/notes.md"
  _rows_one_note "$d/rows.tsv"
  pid=$(_hold_lock "$d/notes.md.lock" 0.4)
  REVIEW_NOTES_LOCK_WAIT=5
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || {
    REVIEW_NOTES_LOCK_WAIT=1
    return 1
  }
  REVIEW_NOTES_LOCK_WAIT=1
  wait "$pid" 2>/dev/null || true
  [ "$(_blocks "$d/notes.md")" -eq 1 ]
}

test_lock_is_released_when_the_function_returns() {
  local d
  d=$(_dir released)
  printf '# Notes\n' >"$d/notes.md"
  _rows_one_note "$d/rows.tsv"
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null || return 1
  # Another process takes the lock without waiting ...
  flock -n "$d/notes.md.lock" true || return 1
  # ... and so does a second call from this shell.
  REVIEW_NOTES_LOCK_WAIT=0
  review_notes_write "$d/notes.md" 15 2026-01-15 "$d/rows.tsv" >/dev/null || {
    REVIEW_NOTES_LOCK_WAIT=1
    return 1
  }
  REVIEW_NOTES_LOCK_WAIT=1
  [ "$(_blocks "$d/notes.md")" -eq 2 ]
}

test_concurrent_locked_writers_lose_nothing() {
  local d i pids=() count
  d=$(_dir concurrent)
  printf '# Notes\n\n## Review Notes\n\n## Session Log\n' >"$d/notes.md"
  _rows_one_note "$d/rows.tsv"
  REVIEW_NOTES_LOCK_WAIT=20
  for i in 1 2 3 4 5 6; do
    bash "$CP" append "$d/notes.md" "fact number $i" appraise "corrected $i" &
    pids+=($!)
    review_notes_write "$d/notes.md" "$((20 + i))" 2026-01-15 "$d/rows.tsv" >/dev/null &
    pids+=($!)
  done
  local ok=1
  for i in "${pids[@]}"; do
    wait "$i" || ok=0
  done
  REVIEW_NOTES_LOCK_WAIT=1
  [ "$ok" -eq 1 ] || return 1
  count=$(bash "$CP" get "$d/notes.md" | grep -c '^CORRECTION_[0-9]*_FACT=') || true
  [ "$count" -eq 6 ] && [ "$(_blocks "$d/notes.md")" -eq 6 ] &&
    [ "$(grep -c '^## Session Log$' "$d/notes.md")" -eq 1 ]
}

# ── Errors ───────────────────────────────────────────────────────────────────

test_write_error_returns_1() {
  local d rc=0
  d=$(_dir writeerr)
  _rows_one_note "$d/rows.tsv"
  review_notes_write "$d/no-such-dir/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || return 1
  # notes.md is a directory: nothing can be written there either.
  mkdir -p "$d/notes.md"
  rc=0
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
}

test_bad_input_returns_2_and_writes_nothing() {
  local d rc
  d=$(_dir badinput)
  printf '# Notes\n' >"$d/notes.md"
  cp "$d/notes.md" "$d/before"
  _rows_one_note "$d/rows.tsv"
  printf '1\tSomething\tmaybe\n' >"$d/bad.tsv"
  : >"$d/empty.tsv"
  rc=0
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/bad.tsv" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/empty.tsv" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  review_notes_write "$d/notes.md" 12 2026-01-15 "$d/missing.tsv" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  review_notes_write "$d/notes.md" "12 -->" 2026-01-15 "$d/rows.tsv" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  review_notes_write "$d/notes.md" 12 "" "$d/rows.tsv" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  cmp -s "$d/before" "$d/notes.md" && [ ! -e "$d/notes.md.lock" ]
}

test_failure_does_not_stop_a_set_e_caller() {
  local d out
  d=$(_dir sete)
  _rows_one_note "$d/rows.tsv"
  out=$(
    set -e
    source "$RN"
    review_notes_write "$d/no-such-dir/notes.md" 12 2026-01-15 "$d/rows.tsv" 2>/dev/null ||
      echo "warned rc=$?"
    echo "went on"
  ) || return 1
  [ "$out" = $'warned rc=1\nwent on' ]
}

# ── CLI ──────────────────────────────────────────────────────────────────────

test_cli_write_and_usage() {
  local d rc=0 out
  d=$(_dir cli)
  printf '# Notes\n' >"$d/notes.md"
  _rows_one_note "$d/rows.tsv"
  out=$(bash "$RN" write "$d/notes.md" '#12' 2026-01-15 "$d/rows.tsv") || return 1
  [ "$out" = $'REVIEW_NOTES=written\nNOTES=1' ] || return 1
  grep -q '^<!-- REVIEW-NOTES pr=12 -->$' "$d/notes.md" || return 1
  bash "$RN" write "$d/notes.md" 12 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  bash "$RN" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
}

test_cli_reads_the_threshold_field_with_repos_root() {
  local d
  d=$(_dir clifield)
  printf 'PR_REVIEW_FIX_SEVERITY = nit\n' >"$d/CLAUDE.md"
  printf '# Notes\n' >"$d/notes.md"
  _rows_one_note "$d/rows.tsv"
  # With REPOS_ROOT the field counts: at `nit` nothing is a note.
  [ "$(REPOS_ROOT="$d" bash "$RN" write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" | head -1)" = "REVIEW_NOTES=none" ] || return 1
  # Without it the default applies.
  [ "$(bash "$RN" write "$d/notes.md" 12 2026-01-15 "$d/rows.tsv" | head -1)" = "REVIEW_NOTES=written" ]
}

for fn in \
  test_first_note_creates_section_and_block \
  test_first_note_when_notes_md_is_absent \
  test_no_notes_and_no_block_leaves_the_file_alone \
  test_file_without_trailing_newline_gets_a_section \
  test_repeat_with_other_notes_replaces_the_block \
  test_repeat_with_no_notes_removes_the_block \
  test_two_pull_requests_keep_one_block_each \
  test_threshold_decides_what_is_a_note \
  test_corrections_blocks_and_other_sections_are_kept \
  test_locked_by_another_writer_times_out_unchanged \
  test_waits_for_a_writer_that_releases_in_time \
  test_lock_is_released_when_the_function_returns \
  test_concurrent_locked_writers_lose_nothing \
  test_write_error_returns_1 \
  test_bad_input_returns_2_and_writes_nothing \
  test_failure_does_not_stop_a_set_e_caller \
  test_cli_write_and_usage \
  test_cli_reads_the_threshold_field_with_repos_root; do
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
