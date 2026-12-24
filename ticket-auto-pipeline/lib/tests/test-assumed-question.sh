#!/usr/bin/env bash
# test-assumed-question.sh — lib/assumed-question.sh (agent-assumed-questions
# D2, slice A): the check of every `[agent-assumed]` Open Questions item, and
# the question counter that still counts every such item as open.
#
# One row of fixtures/assumed/cases.tsv per reading rule: one item alone in
# notes.md, run against fixtures/assumed/context.md (and body.md as the
# planner's body), with or without an IMPLEMENT line and an
# `assumption-recorded` event for its key. The fixture text is invented.
# Usage: bash test-assumed-question.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
AQ="$LIB_DIR/assumed-question.sh"
FIX="$SCRIPT_DIR/fixtures/assumed"
TID="T-1"

PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  local _err _rc=0
  _err=$(mktemp)
  "$@" 2>"$_err" || _rc=$?
  if [ "$_rc" -eq 0 ]; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name (exit $_rc)"
    [ -s "$_err" ] && sed 's/^/    /' "$_err"
    ((FAIL++)) || true
  fi
  rm -f "$_err"
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
unset REPOS_ROOT FLEET_PIPELINE_LOG_DIR ASSUMED_QUESTIONS_MAX

# _mk — a tickets root: $T/repos (REPOS_ROOT, with the planner's body.md and
# its index entry), $T/repos/$TID--lantern (the ticket dir) and $T/logs.
_mk() {
  T=$(mktemp -d -p "$WORK")
  TD="$T/repos/$TID--lantern"
  LOG="$T/logs/$TID-pipeline.log"
  OUTBOX="$T/logs/$TID-outbox.jsonl"
  mkdir -p "$TD" "$T/logs" "$T/repos/.ticket-auto/initiatives/_index" \
    "$T/repos/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner"
  echo "INIT-1" >"$T/repos/.ticket-auto/initiatives/_index/$TID.initiative"
  cp "$FIX/body.md" "$T/repos/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner/body.md"
  cp "$FIX/context.md" "$TD/context.md"
  : >"$LOG"
}

# _notes <item>... — notes.md with these items under ## Open Questions.
_notes() {
  {
    printf '# Working Notes — %s\n\n## Status\n\nAppraised.\n\n## Open Questions\n' "$TID"
    printf '%s\n' "$@"
    printf '\n## Session Log\n\n- appraised\n'
  } >"$TD/notes.md"
}

# _grep — grep that reads all of its input first, so a `grep -q` that stops
# early never sends SIGPIPE to the writer (pipefail would fail the test).
_grep() {
  local in
  in=$(cat)
  grep "$@" <<<"$in"
}

_key() { printf '%s' "$1" | sha256sum | cut -c1-12; }

_record() {
  printf '{"seq":1,"tid":"%s","ts":"2026-01-01T00:00:00Z","gen":null,"event":"assumption-recorded","data":{"key":"%s","ac":"-","source":"Scope"},"from_hint":null,"idem":"%s:assumption:%s"}\n' \
    "$TID" "$1" "$TID" "$1" >>"$OUTBOX"
}

_implemented() { echo "2026-01-01T00:00:00Z|IMPLEMENT|branch|start|x" >>"$LOG"; }

_check() { REPOS_ROOT="$T/repos" bash "$AQ" check "$TD" --log-file "$LOG" "$@"; }

_count() { bash -c 'source "$1" >/dev/null 2>&1; get_open_needs_human_count "$2"' _ "$LIB_DIR/notes-parse.sh" "$TD"; }

_ITEM_A='- [agent-assumed] Which footer file? **Decision:** change the footer component only. **Basis:** "The lantern panel footer component and its test." (Scope). **AC change:** none'
_ITEM_B='- [agent-assumed] How short? **Decision:** one line. **Basis:** "keeps every panel message short and visible" (Planner Context). **AC change:** none'
_ITEM_C='- [agent-assumed] One line or two? **Decision:** one line. **Basis:** "tell the keeper that a save worked, in one short line" (Description). **AC change:** none'
_ITEM_D='- [agent-assumed] Is the counter touched? **Decision:** no. **Basis:** "Nothing in the wick counter." (Scope). **AC change:** AC 3 reads: "The wick counter and its label do not change."'
_ITEM_AC='- [agent-assumed] AC 1 asks for exactly one status element and the panel has three. **Decision:** keep the save line'"'"'s own region and leave the other two alone. **Basis:** "keeping one role="status" region for the save message" (Technical Context). **AC change:** AC 1 reads: "The save line keeps exactly one status region after a save."'

# ── The table ────────────────────────────────────────────────────────────────

test_table() {
  local name item impl rec expect out key got bad=0 n=0
  while IFS=$'\t' read -r name item impl rec expect; do
    [ "$name" != name ] || continue
    n=$((n + 1))
    _mk
    _notes "$item"
    [ "$impl" = 0 ] || _implemented
    key=$(_key "$item")
    [ "$rec" = 0 ] || _record "$key"
    out=$(_check) || {
      echo "row '$name': exit $?" >&2
      bad=1
      continue
    }
    case "$expect" in
    valid:*) got="ASSUMED|$key|valid|${expect#valid:}" ;;
    demoted:*) got="ASSUMED|$key|demoted|${expect#demoted:}" ;;
    esac
    if ! grep -qxF "$got" <<<"$out" || ! grep -qx 'ASSUMED_TAGGED=1' <<<"$out"; then
      echo "row '$name': want $got, got:" >&2
      sed 's/^/      /' <<<"$out" >&2
      bad=1
    fi
  done <"$FIX/cases.tsv"
  [ "$n" -ge 25 ] || {
    echo "only $n rows" >&2
    return 1
  }
  return "$bad"
}

# ── Counts and the counter ──────────────────────────────────────────────────

test_counts_demoted_is_tagged_minus_valid() {
  _mk
  _notes "$_ITEM_A" '- [agent-assumed] no fields at all' '- [needs-human] A real business question?' "$_ITEM_C"
  local out
  out=$(_check)
  grep -qx 'ASSUMED_TAGGED=3' <<<"$out" && grep -qx 'ASSUMED_VALID=2' <<<"$out" &&
    grep -qx 'ASSUMED_DEMOTED=1' <<<"$out"
}

test_counter_counts_every_assumed_item_open() {
  _mk
  _notes "$_ITEM_A" "$_ITEM_C" '- [needs-human] A real business question?' \
    '- ~~[agent-assumed] An answered one~~ yes' '- [x] [agent-assumed] A ticked one'
  [ "$(_count)" = 3 ]
}

test_struck_and_ticked_items_are_not_seen() {
  _mk
  _notes '- ~~[agent-assumed] An answered one~~ yes' '- [x] [agent-assumed] A ticked one'
  _check | _grep -qx 'ASSUMED_TAGGED=0'
}

test_item_outside_open_questions_not_seen() {
  _mk
  printf '# Notes\n\n## Session Log\n%s\n\n## Open Questions\n```\n%s\n```\n' "$_ITEM_A" "$_ITEM_A" >"$TD/notes.md"
  _check | _grep -qx 'ASSUMED_TAGGED=0'
}

test_needs_human_first_is_not_tagged() {
  # The counter tags the first tag only: this item is a [needs-human] one.
  _mk
  _notes '- [needs-human] [agent-assumed] Which file? **Decision:** x. **Basis:** "The lantern panel footer component and its test." (Scope). **AC change:** none'
  _check | _grep -qx 'ASSUMED_TAGGED=0' && [ "$(_count)" = 1 ]
}

test_crlf_notes() {
  _mk
  _notes "$_ITEM_A"
  sed -i 's/$/\r/' "$TD/notes.md"
  _check | _grep -qx "ASSUMED|$(_key "$_ITEM_A")|valid|-"
}

# ── The cap ─────────────────────────────────────────────────────────────────

test_cap_default_three() {
  _mk
  _notes "$_ITEM_A" "$_ITEM_B" "$_ITEM_C" "$_ITEM_D"
  local out
  out=$(_check)
  grep -qx 'ASSUMED_VALID=3' <<<"$out" &&
    grep -qx "ASSUMED|$(_key "$_ITEM_D")|demoted|over-cap" <<<"$out" &&
    grep -qx "ASSUMED|$(_key "$_ITEM_A")|valid|-" <<<"$out"
}

test_cap_after_demoted_counts_valid_only() {
  _mk
  _notes '- [agent-assumed] nothing' "$_ITEM_A" "$_ITEM_B" "$_ITEM_C"
  _check | _grep -qx 'ASSUMED_VALID=3'
}

test_cap_from_claude_md() {
  _mk
  printf '# Tickets\n\n`ASSUMED_QUESTIONS_MAX`: `1`\n' >"$T/repos/CLAUDE.md"
  _notes "$_ITEM_A" "$_ITEM_B"
  local out
  out=$(_check)
  grep -qx 'ASSUMED_VALID=1' <<<"$out" && grep -qx "ASSUMED|$(_key "$_ITEM_B")|demoted|over-cap" <<<"$out"
}

test_cap_zero_turns_it_off() {
  _mk
  printf 'ASSUMED_QUESTIONS_MAX: 0\n' >"$T/repos/CLAUDE.md"
  _notes "$_ITEM_A" "$_ITEM_B"
  local out
  out=$(_check)
  grep -qx 'ASSUMED_VALID=0' <<<"$out" && [ "$(grep -c '|demoted|over-cap$' <<<"$out")" = 2 ]
}

test_cap_bad_value_is_three_with_one_warning() {
  _mk
  printf 'ASSUMED_QUESTIONS_MAX: 9\n' >"$T/repos/CLAUDE.md"
  _notes "$_ITEM_A" "$_ITEM_B" "$_ITEM_C" "$_ITEM_D"
  local out err
  err="$T/err"
  out=$(_check 2>"$err")
  grep -qx 'ASSUMED_VALID=3' <<<"$out" && [ "$(grep -c 'ASSUMED_QUESTIONS_MAX' "$err")" = 1 ]
}

test_cap_never_from_environment() {
  _mk
  _notes "$_ITEM_A" "$_ITEM_B"
  ASSUMED_QUESTIONS_MAX=0 _check | _grep -qx 'ASSUMED_VALID=2'
}

# ── Unreadable inputs ───────────────────────────────────────────────────────

test_notes_missing_exits_2() {
  _mk
  local rc=0
  _check >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ]
}

test_no_context_md_is_unreadable() {
  _mk
  rm -f "$TD/context.md"
  _notes "$_ITEM_A"
  _check | _grep -qx "ASSUMED|$(_key "$_ITEM_A")|demoted|unreadable"
}

test_no_log_dir_is_unreadable() {
  _mk
  _notes "$_ITEM_A"
  (cd "$T" && REPOS_ROOT="$T/repos" bash "$AQ" check "$TD") |
    _grep -qx "ASSUMED|$(_key "$_ITEM_A")|demoted|unreadable"
}

test_log_dir_from_the_anchor() {
  _mk
  mkdir -p "$T/repos/.ticket-auto"
  echo "$T/logs" >"$T/repos/.ticket-auto/log-dir"
  _notes "$_ITEM_A"
  _implemented
  REPOS_ROOT="$T/repos" bash "$AQ" check "$TD" | _grep -qx "ASSUMED|$(_key "$_ITEM_A")|demoted|late"
}

test_missing_log_and_outbox_mean_nothing_yet() {
  _mk
  rm -f "$LOG"
  _notes "$_ITEM_A"
  _check | _grep -qx "ASSUMED|$(_key "$_ITEM_A")|valid|-"
}

test_shape_wins_over_unreadable() {
  _mk
  rm -f "$TD/context.md"
  _notes '- [agent-assumed] no fields'
  _check | _grep -q '|demoted|shape$'
}

test_without_planner_body_its_section_is_not_found() {
  _mk
  rm -rf "$T/repos/.ticket-auto/initiatives/INIT-1"
  _notes "$_ITEM_B"
  _check | _grep -qx "ASSUMED|$(_key "$_ITEM_B")|demoted|quote-not-found"
}

test_never_edits_notes() {
  _mk
  _notes "$_ITEM_A" '- [agent-assumed] nothing'
  local before
  before=$(sha256sum <"$TD/notes.md")
  _check --log-demoted >/dev/null
  [ "$(sha256sum <"$TD/notes.md")" = "$before" ]
}

# ── --log-demoted ───────────────────────────────────────────────────────────

test_log_demoted_once_per_key_and_reason() {
  _mk
  _notes "$_ITEM_A" '- [agent-assumed] nothing here'
  local key
  key=$(_key '- [agent-assumed] nothing here')
  _check --log-demoted >/dev/null
  _check --log-demoted >/dev/null
  [ "$(grep -c "|META|assumption|warn|demoted $key: shape$" "$LOG")" = 1 ] &&
    [ "$(grep -c '|META|assumption|' "$LOG")" = 1 ]
}

test_check_writes_no_log_line_by_itself() {
  _mk
  _notes '- [agent-assumed] nothing here'
  _check >/dev/null
  [ ! -s "$LOG" ]
}

# ── list ────────────────────────────────────────────────────────────────────

test_list_prints_recorded_keys_only() {
  _mk
  _notes "$_ITEM_A" "$_ITEM_AC"
  _record "$(_key "$_ITEM_A")"
  local out
  out=$(REPOS_ROOT="$T/repos" bash "$AQ" list --markdown "$TD" --log-file "$LOG")
  [ "$(grep -c '^- ' <<<"$out")" = 1 ] && grep -q "assumption \`$(_key "$_ITEM_A")\`" <<<"$out"
}

test_list_pending_prints_valid_unrecorded() {
  _mk
  _notes "$_ITEM_A" "$_ITEM_AC" '- [agent-assumed] nothing'
  local out
  out=$(REPOS_ROOT="$T/repos" bash "$AQ" list --markdown "$TD" --log-file "$LOG" --pending)
  [ "$(grep -c '^- ' <<<"$out")" = 2 ] &&
    grep -qF "  - AC 1 changed by assumption \`$(_key "$_ITEM_AC")\`. Original: \"The page has exactly one element with \`role=\"status\"\` after a save.\" Now: \"The save line keeps exactly one status region after a save.\"" <<<"$out"
}

test_list_ac() {
  _mk
  _notes "$_ITEM_A" "$_ITEM_AC" "$_ITEM_D"
  _record "$(_key "$_ITEM_AC")"
  _record "$(_key "$_ITEM_A")"
  local out
  out=$(REPOS_ROOT="$T/repos" bash "$AQ" list --ac "$TD" --log-file "$LOG")
  [ "$out" = "$(printf '1\tThe save line keeps exactly one status region after a save.\tThe page has exactly one element with `role="status"` after a save.\t%s' "$(_key "$_ITEM_AC")")" ]
}

test_list_skips_a_recorded_key_that_is_now_demoted() {
  _mk
  printf 'ASSUMED_QUESTIONS_MAX: 0\n' >"$T/repos/CLAUDE.md"
  _notes "$_ITEM_A"
  _record "$(_key "$_ITEM_A")"
  [ -z "$(REPOS_ROOT="$T/repos" bash "$AQ" list --markdown "$TD" --log-file "$LOG")" ]
}

# ── slice B: two items on one criterion, list --valid, merge-check, the
#    mode-aware counter ─────────────────────────────────────────────────────

_ITEM_AC2='- [agent-assumed] Which region? **Decision:** keep one region. **Basis:** "keeping one role="status" region for the save message" (Technical Context). **AC change:** AC 1 reads: "One status region stays after a save."'

test_two_items_on_one_criterion_are_both_demoted() {
  _mk
  _notes "$_ITEM_AC" "$_ITEM_AC2" "$_ITEM_A"
  local out
  out=$(_check)
  grep -qxF "ASSUMED|$(_key "$_ITEM_AC")|demoted|ac-twice" <<<"$out" &&
    grep -qxF "ASSUMED|$(_key "$_ITEM_AC2")|demoted|ac-twice" <<<"$out" &&
    grep -qxF "ASSUMED|$(_key "$_ITEM_A")|valid|-" <<<"$out" &&
    grep -qx 'ASSUMED_DEMOTED=2' <<<"$out" || return 1
  # A person strikes one of them: the other is the only reading left.
  _notes "$_ITEM_AC" "- ~~${_ITEM_AC2#- }~~"
  out=$(_check)
  grep -qxF "ASSUMED|$(_key "$_ITEM_AC")|valid|1" <<<"$out"
}

test_two_items_on_different_criteria_stay_valid() {
  _mk
  _notes "$_ITEM_AC" "$_ITEM_D"
  _check | _grep -qx 'ASSUMED_VALID=2'
}

test_list_valid() {
  _mk
  _notes "$_ITEM_A" "$_ITEM_AC" '- [agent-assumed] nothing'
  local out
  out=$(REPOS_ROOT="$T/repos" bash "$AQ" list --valid "$TD" --log-file "$LOG")
  [ "$out" = "$(printf '%s\t-\tScope\n%s\t1\tTechnical Context' "$(_key "$_ITEM_A")" "$(_key "$_ITEM_AC")")" ]
}

_merge() { (cd "$T" && REPOS_ROOT="$T/repos" bash "$AQ" merge-check "$@"); }

test_merge_check_nothing_to_read() {
  _mk
  rm -rf "$TD"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=" ]
}

test_merge_check_reads_the_outbox() {
  _mk
  _notes "$_ITEM_A"
  printf '{"event":"assumption-recorded","data":{"key":"aaaaaaaaaaaa","ac":"2","source":"Scope"}}\n' >>"$OUTBOX"
  _record "$(_key "$_ITEM_A")"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=2" ] || return 1
  # An event whose ac is not a criterion number or `-`: `?`.
  printf '{"event":"assumption-recorded","data":{"key":"bbbbbbbbbbbb"}}\n' >>"$OUTBOX"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=2,?" ] || return 1
  # The order is fixed whatever the locale: numbers ascending, then `?`.
  printf '{"event":"assumption-recorded","data":{"key":"cccccccccccc","ac":"10"}}\n' >>"$OUTBOX"
  [ "$(LC_ALL=C _merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=2,10,?" ] || return 1
  [ "$(LC_ALL=C.UTF-8 _merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=2,10,?" ] || return 1
  [ "$(LC_ALL=en_US.UTF-8 _merge --log-file "$LOG" "$TID" 2>/dev/null)" = "ASSUMED_AC_CHANGED=2,10,?" ]
}

test_merge_check_reads_open_items_recorded_or_not() {
  _mk
  _notes "$_ITEM_AC" "$_ITEM_D" "$_ITEM_A"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=1,3" ] || return 1
  # The ticket folder named outright.
  [ "$(_merge --log-file "$LOG" --ticket-dir "$TD" "$TID")" = "ASSUMED_AC_CHANGED=1,3" ] || return 1
  # A struck or ticked item is answered.
  _notes "- ~~${_ITEM_AC#- }~~" "- [x] ${_ITEM_D#- }"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=" ] || return 1
  # An item whose fields cannot be read: `?`.
  _notes '- [agent-assumed] Should AC 2 change?'
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=?" ]
}

test_merge_check_unreadable_exits_2() {
  local rc=0
  _mk
  _notes "$_ITEM_A"
  mkdir "$OUTBOX"
  _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  rm -rf "$OUTBOX"
  # A notes.md that is there and is no file it can read: refused.
  rm -f "$TD/notes.md"
  mkdir "$TD/notes.md"
  rc=0
  _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  # No notes.md at all: no item to read.
  rmdir "$TD/notes.md"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=" ] || return 1
  rc=0
  bash "$AQ" merge-check --log-file "$LOG" 'T-1;x' >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ]
}

# Security review of slice B: a leading zero or a non-ASCII digit does not
# dodge ac-twice, and every output carries the canonical number.
test_ac_number_is_canonical() {
  _mk
  local zero arabic out
  zero="${_ITEM_AC2/AC 1 reads/AC 01 reads}"
  _notes "$_ITEM_AC" "$zero"
  out=$(_check)
  grep -qxF "ASSUMED|$(_key "$_ITEM_AC")|demoted|ac-twice" <<<"$out" &&
    grep -qxF "ASSUMED|$(_key "$zero")|demoted|ac-twice" <<<"$out" || return 1
  # Alone, `AC 01` is criterion 1 in every output.
  _notes "$zero"
  out=$(_check)
  grep -qxF "ASSUMED|$(_key "$zero")|valid|1" <<<"$out" || return 1
  [ "$(REPOS_ROOT="$T/repos" bash "$AQ" list --valid "$TD" --log-file "$LOG" | cut -f2)" = 1 ] || return 1
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=1" ] || return 1
  # A non-ASCII digit (ARABIC-INDIC DIGIT ONE) is not a criterion number.
  arabic="${_ITEM_AC2/AC 1 reads/AC $'\u0661' reads}"
  _notes "$_ITEM_AC" "$arabic"
  out=$(_check)
  grep -qxF "ASSUMED|$(_key "$_ITEM_AC")|valid|1" <<<"$out" &&
    grep -qxF "ASSUMED|$(_key "$arabic")|demoted|shape" <<<"$out" || return 1
  # The outbox's `01` is criterion 1, once.
  _notes "$_ITEM_AC"
  printf '{"event":"assumption-recorded","data":{"key":"aaaaaaaaaaaa","ac":"01","source":"Scope"}}\n' >>"$OUTBOX"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=1" ]
}

# Security review of slice B: a folder that is ambiguous, a link or has
# another slug is refused (exit 2), never read as "no folder".
test_merge_check_refuses_ambiguous_folders() {
  local rc
  _mk
  _notes "$_ITEM_AC"
  mkdir -p "$T/repos/sub/$TID--other"
  rc=0 && _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  rm -rf "$T/repos/sub"
  # A link as the only name.
  mv "$TD" "$T/elsewhere" && ln -s "$T/elsewhere" "$TD"
  rc=0 && _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  rm "$TD" && mv "$T/elsewhere" "$TD"
  # Another slug.
  mv "$TD" "$T/repos/$TID--Lantern_x"
  rc=0 && _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  mv "$T/repos/$TID--Lantern_x" "$TD"
  # One real folder found from both roots (cwd and REPOS_ROOT) is one.
  [ "$(cd "$T/repos" && REPOS_ROOT="$T/repos" bash "$AQ" merge-check --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=1" ]
}

# Security review of slice B: a configured root that is missing or under
# a folder nobody may search is refused (exit 2), never "no folder".
test_merge_check_refuses_a_bad_root() {
  local rc
  _mk
  _notes "$_ITEM_AC"
  rc=0
  (cd "$T" && REPOS_ROOT="$T/missing" bash "$AQ" merge-check --log-file "$LOG" "$TID") >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  mkdir -p "$T/locked/repos"
  chmod 000 "$T/locked"
  rc=0
  (cd "$T" && REPOS_ROOT="$T/locked/repos" bash "$AQ" merge-check --log-file "$LOG" "$TID") >/dev/null 2>&1 || rc=$?
  chmod 755 "$T/locked"
  [ "$rc" = 2 ] || return 1
  # An unset REPOS_ROOT is not configured: only the current folder counts.
  [ "$(cd "$T/repos" && env -u REPOS_ROOT bash "$AQ" merge-check --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=1" ]
}

# No ticket folder at all: "nothing to read" only with a clean log and no
# recorded assumption.
test_merge_check_no_folder_needs_proof() {
  local rc
  _mk
  rm -rf "$TD"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=" ] || return 1
  echo "2026-01-01T00:00:00Z|APPRAISE|appraise|done|ok" >>"$LOG"
  rc=0
  _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  sed -i '/|APPRAISE|/d' "$LOG"
  printf '{"event":"assumption-recorded","data":{"key":"aaaaaaaaaaaa","ac":"-","source":"Scope"}}\n' >>"$OUTBOX"
  rc=0
  _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ]
}

# Security review of slice B: notes.md counts as absent only when that is
# proven. A ticket folder this process cannot search, a --ticket-dir that
# does not exist, and a missing notes.md on an appraised ticket (an
# APPRAISE done line, or a recorded assumption) are refused (exit 2).
test_merge_check_proves_notes_absent() {
  local rc
  _mk
  _notes "$_ITEM_AC"
  # Unsearchable at depth 2 (find lists it without entering it).
  mkdir -p "$T/repos/sub"
  mv "$TD" "$T/repos/sub/"
  chmod 000 "$T/repos/sub/$TID--lantern"
  rc=0
  _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  chmod 755 "$T/repos/sub/$TID--lantern"
  mv "$T/repos/sub/$TID--lantern" "$TD" && rmdir "$T/repos/sub"
  [ "$rc" = 2 ] || return 1
  # A --ticket-dir that does not exist.
  rc=0
  _merge --log-file "$LOG" --ticket-dir "$T/nowhere" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  # No notes.md, nothing appraised: no item.
  rm -f "$TD/notes.md"
  [ "$(_merge --log-file "$LOG" "$TID")" = "ASSUMED_AC_CHANGED=" ] || return 1
  # No notes.md after an APPRAISE done line.
  echo "2026-01-01T00:00:00Z|APPRAISE|appraise|done|ok" >>"$LOG"
  rc=0
  _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || return 1
  # No notes.md after a recorded assumption (no APPRAISE line).
  sed -i '/|APPRAISE|/d' "$LOG"
  printf '{"event":"assumption-recorded","data":{"key":"aaaaaaaaaaaa","ac":"-","source":"Scope"}}\n' >>"$OUTBOX"
  rc=0
  _merge --log-file "$LOG" "$TID" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ]
}

_qcount() {
  REPOS_ROOT="$T/repos" bash -c 'source "$1" >/dev/null 2>&1; get_open_question_count "$2" "$3" "$4"' _ \
    "$LIB_DIR/notes-parse.sh" "$TD" "$1" "${2-$LOG}"
}

test_question_count_auto_leaves_out_valid_items() {
  _mk
  _notes "$_ITEM_A" "$_ITEM_AC" '- [needs-human] Which colour?' '- [agent-assumed] no fields'
  [ "$(_qcount auto)" = 2 ] || return 1
  # Every other mode, and an unknown one: the strict count.
  [ "$(_qcount semi-auto)" = 4 ] && [ "$(_qcount manual)" = 4 ] && [ "$(_qcount '')" = 4 ] &&
    [ "$(_qcount AUTO)" = 4 ]
}

test_question_count_check_failure_is_strict() {
  _mk
  _notes "$_ITEM_A"
  # No log and no log dir: every item is unreadable, so demoted.
  [ "$(_qcount auto "")" = 1 ] || return 1
  # The check missing beside notes-parse.sh: the strict count.
  local lib="$WORK/lib-copy"
  rm -rf "$lib"
  cp -r "$LIB_DIR" "$lib"
  rm -f "$lib/assumed-question.sh"
  [ "$(REPOS_ROOT="$T/repos" bash -c 'source "$1" >/dev/null 2>&1; get_open_question_count "$2" auto "$3"' _ \
    "$lib/notes-parse.sh" "$TD" "$LOG")" = 1 ]
}

test_question_count_notes_missing_rc_1() {
  _mk
  local rc=0
  REPOS_ROOT="$T/repos" bash -c 'source "$1" >/dev/null 2>&1; get_open_question_count "$2" auto' _ \
    "$LIB_DIR/notes-parse.sh" "$TD" >/dev/null || rc=$?
  [ "$rc" = 1 ]
}

test_question_count_log_demoted() {
  _mk
  _notes '- [agent-assumed] no fields'
  REPOS_ROOT="$T/repos" bash -c 'source "$1" >/dev/null 2>&1; get_open_question_count "$2" auto "$3" --log-demoted' _ \
    "$LIB_DIR/notes-parse.sh" "$TD" "$LOG" >/dev/null
  grep -q "|META|assumption|warn|demoted $(_key '- [agent-assumed] no fields'): shape\$" "$LOG"
}

test_usage() {
  local rc=0
  bash "$AQ" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || return 1
  rc=0
  bash "$AQ" list "$WORK" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || return 1
  rc=0
  bash "$AQ" check "$WORK" --pending >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || return 1
  rc=0
  bash "$AQ" check "$WORK" --log-demoted >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ]
}

_run "table: one row per reading rule" test_table
_run "counts: DEMOTED is TAGGED minus VALID" test_counts_demoted_is_tagged_minus_valid
_run "counter: every open [agent-assumed] item counts as open" test_counter_counts_every_assumed_item_open
_run "struck and ticked items are not seen" test_struck_and_ticked_items_are_not_seen
_run "an item outside Open Questions or in a fence is not seen" test_item_outside_open_questions_not_seen
_run "[needs-human] first: a [needs-human] item, counted once" test_needs_human_first_is_not_tagged
_run "CRLF notes.md: the key is of the line without CR" test_crlf_notes
_run "cap: the default is 3" test_cap_default_three
_run "cap: only valid items count toward it" test_cap_after_demoted_counts_valid_only
_run "cap: read from the tickets root CLAUDE.md" test_cap_from_claude_md
_run "cap: 0 turns the feature off" test_cap_zero_turns_it_off
_run "cap: a bad value is 3, with one warning" test_cap_bad_value_is_three_with_one_warning
_run "cap: never read from the environment" test_cap_never_from_environment
_run "notes.md missing: exit 2" test_notes_missing_exits_2
_run "no context.md: unreadable" test_no_context_md_is_unreadable
_run "no --log-file and no log dir: unreadable" test_no_log_dir_is_unreadable
_run "no --log-file: the anchored log dir" test_log_dir_from_the_anchor
_run "no log and no outbox yet: valid" test_missing_log_and_outbox_mean_nothing_yet
_run "shape is told before unreadable" test_shape_wins_over_unreadable
_run "no planner body: its quote is not found" test_without_planner_body_its_section_is_not_found
_run "never edits notes.md" test_never_edits_notes
_run "--log-demoted: one line per key and reason" test_log_demoted_once_per_key_and_reason
_run "check alone writes no log line" test_check_writes_no_log_line_by_itself
_run "list --markdown: recorded keys only" test_list_prints_recorded_keys_only
_run "list --markdown --pending: valid items not yet recorded" test_list_pending_prints_valid_unrecorded
_run "list --ac: recorded changed criteria" test_list_ac
_run "list: a recorded key that is now demoted is left out" test_list_skips_a_recorded_key_that_is_now_demoted
_run "two items on one criterion: both demoted (ac-twice)" test_two_items_on_one_criterion_are_both_demoted
_run "two items on different criteria stay valid" test_two_items_on_different_criteria_stay_valid
_run "list --valid: key, criterion and source of each valid item" test_list_valid
_run "AC numbers: canonical, ASCII only, no ac-twice dodge" test_ac_number_is_canonical
_run "merge-check: an ambiguous, linked or odd folder is refused" test_merge_check_refuses_ambiguous_folders
_run "merge-check: a missing or unsearchable root is refused" test_merge_check_refuses_a_bad_root
_run "merge-check: notes.md is absent only when proven" test_merge_check_proves_notes_absent
_run "merge-check: no ticket folder is nothing only when not appraised" test_merge_check_no_folder_needs_proof
_run "merge-check: no outbox and no ticket folder, nothing changed" test_merge_check_nothing_to_read
_run "merge-check: every recorded criterion, ? for an unreadable one" test_merge_check_reads_the_outbox
_run "merge-check: open items, recorded or not; struck ones answered" test_merge_check_reads_open_items_recorded_or_not
_run "merge-check: an unreadable outbox or notes.md exits 2" test_merge_check_unreadable_exits_2
_run "get_open_question_count: auto leaves out the valid items only" test_question_count_auto_leaves_out_valid_items
_run "get_open_question_count: a failed check is the strict count" test_question_count_check_failure_is_strict
_run "get_open_question_count: notes.md missing, rc 1" test_question_count_notes_missing_rc_1
_run "get_open_question_count --log-demoted: one warn line" test_question_count_log_demoted
_run "usage errors" test_usage

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
