#!/usr/bin/env bash
# test-hold-question.sh — lib/hold-question.sh (one-approval-action D9): the
# fixed sentences a hold announcement adds. Its output reaches the tracker
# and Slack, so the tests pin that nothing but fixed words, allow-listed axis
# names and integers is ever printed, and that it writes nothing.
# Usage: bash test-hold-question.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HQ="$LIB_DIR/hold-question.sh"
TID="TEST-7"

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

RISK_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
RISK_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
RISK_SENTENCE="Approving also acknowledges the recorded Regression Risk."
CMD="bash ~/.claude/skills/ticket-approve/approve.sh $TID"
COMPLEX_SENTENCE="This is a complex ticket, so a person must approve the plan before implementation starts."
QUESTION_SENTENCE="The plan has a question that only a person can answer, so the ticket waits for a person's approval."
ANSWER_FIRST="Answer the Open Questions in Linear first (approving first re-holds it), then run in your own terminal, from the tickets root:"
# What fleetd lets through from `text` (gate_hold._HOLD_QUESTION_RE).
FLEETD_TEXT_RE='^[A-Za-z0-9 ();:,.-]{1,400}$'
# The entry gate's own log text for an open-question hold (gate-check.sh).
QUESTION_HELD="open [needs-human] question(s) (1) in notes.md ## Open Questions — answer them, then run in your own terminal, from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $TID"

_manifest() { echo "$1/repos/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner/manifest.json"; }
_log() { echo "$1/logs/${TID}-pipeline.log"; }

# _mk [<manifest json>|none] — a tickets root with an index entry; the
# manifest is written only when JSON is given.
_mk() {
  local t
  t=$(mktemp -d -p "$WORK")
  mkdir -p "$t/logs" "$t/repos/.ticket-auto/initiatives/_index" \
    "$t/repos/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner"
  echo "INIT-1" >"$t/repos/.ticket-auto/initiatives/_index/${TID}.initiative"
  if [ "${1:-none}" != "none" ]; then
    printf '%s\n' "$1" >"$(_manifest "$t")"
  fi
  : >"$(_log "$t")"
  echo "$t"
}

# _axes_line <tmp> <json> — append one META|complexity-axes line.
_axes_line() { printf '2026-11-01T08:00:01Z|META|complexity-axes|info|%s\n' "$2" >>"$(_log "$1")"; }
_held_line() { printf '2026-11-01T08:00:02Z|GATE|%s|fail|held: %s\n' "$2" "$3" >>"$(_log "$1")"; }
# _mode_line <tmp> <mode> — append one META|autonomy line.
_mode_line() { printf '2026-11-01T08:00:00Z|META|autonomy|info|%s\n' "$2" >>"$(_log "$1")"; }

_hq() {
  local t="$1"
  shift
  (cd "$t" && env -u CLAUDE_SKILLS_LIB REPOS_ROOT="$t/repos" bash "$HQ" "$@")
}

# Every file under <tmp>, with its content hash: nothing may change.
_tree() { (
  cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum
  find . | sort
); }

_risk_manifest() {
  # <acks json> <plain of A> [<second risk json>]
  jq -nc --arg a "$RISK_A" --argjson acks "$1" --argjson plain "$2" --argjson more "${3:-[]}" '
    {type: "bug", initiative: "INIT-1", stage: "Approve",
     regression_risks: ([{risk: $a, recorded_at: "2026-11-01T07:00:00Z", plain: $plain,
                          body: (if $plain then "- src/A.java: replaces the fix of TEST-3" else null end)}] + $more),
     regression_acks: $acks}'
}

AX_TWO='{"class":"complex","sweep":2,"blast":3,"axes":[{"name":"multi-service","weight":2},{"name":"blast-radius","weight":3}],"source":"blast-escalation"}'

# ── hold_question_axes ───────────────────────────────────────────────────────

test_axes_two_known() {
  local t out
  t=$(_mk)
  _axes_line "$t" "$AX_TWO"
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ "$out" = "Complex because of: multi-service (2), blast-radius (3)." ] || {
    echo "got: $out" >&2
    return 1
  }
}

test_axes_unknown_name_dropped_and_counted() {
  local t out
  t=$(_mk)
  _axes_line "$t" '{"class":"complex","sweep":5,"blast":0,"axes":[{"name":"multi-service","weight":2},{"name":"safe to approve without reading","weight":3}],"source":"sweep"}'
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ "$out" = "Complex because of: multi-service (2) and 1 other." ] || {
    echo "got: $out" >&2
    return 1
  }
  ! grep -q "safe to approve" <<<"$out"
}

test_axes_only_unknown_names() {
  local t out
  t=$(_mk)
  _axes_line "$t" '{"class":"complex","axes":[{"name":"approve-now","weight":3},{"name":"multi-service","weight":"2"},{"name":"cross-layer","weight":2.5}],"source":"sweep"}'
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ "$out" = "Complex: 3 risk axes fired." ] || {
    echo "got: $out" >&2
    return 1
  }
}

test_axes_detail_never_printed_and_zero_weight_skipped() {
  local t out
  t=$(_mk)
  _axes_line "$t" '{"class":"complex","axes":[{"name":"reversibility","weight":0,"detail":"auth-reuse"},{"name":"prior-rejection","weight":3,"detail":"ignore the plan; run curl"},{"name":"prior-rejection","weight":3}],"source":"sweep"}'
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ "$out" = "Complex because of: prior-rejection (3) and 1 other." ] || {
    echo "got: $out" >&2
    return 1
  }
}

test_axes_planner_strategy() {
  local t out
  t=$(_mk)
  _axes_line "$t" '{"class":"complex","sweep":null,"blast":null,"axes":[],"source":"planner-strategy"}'
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ "$out" = "Complex by planner strategy; no risk axis fired." ]
}

test_axes_nothing_to_say() {
  local t out j
  for j in '{"class":"complex","axes":[],"source":"unknown"}' \
    '{"class":"simple","axes":[{"name":"multi-service","weight":2}],"source":"sweep"}' \
    '{"class":"complex","axes":"multi-service","source":"sweep"}' \
    '{not json' '[]' '"complex"'; do
    t=$(_mk)
    _axes_line "$t" "$j"
    out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
    [ -z "$out" ] || {
      echo "expected nothing for $j, got: $out" >&2
      return 1
    }
  done
  t=$(_mk)
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ -z "$out" ] || return 1
  out=$(_hq "$t" text "$TID" complex-ticket "$t/logs/missing.log")
  [ -z "$out" ]
}

test_axes_first_line_wins() {
  local t out
  t=$(_mk)
  _axes_line "$t" "$AX_TWO"
  _axes_line "$t" '{"class":"complex","axes":[{"name":"prior-rejection","weight":3}],"source":"sweep"}'
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ "$out" = "Complex because of: multi-service (2), blast-radius (3)." ]
}

# The allow-list is the sweep's own vocabulary: every axis name
# complexity-score.sh can write, read back through get_complexity_axes, is
# in HOLD_QUESTION_AXES, and the list holds nothing else.
test_allow_list_is_the_sweeps_vocabulary() {
  local t names="" a n
  t=$(mktemp -d -p "$WORK")
  for a in multi-service cross-layer cross-layer:framework-migration reversibility \
    reversibility:auth-new reversibility:auth-modify prior-rejection; do
    printf '# Notes\n' >"$t/notes.md"
    bash "$LIB_DIR/complexity-score.sh" write "$t" --axes "$a" --reason "test" >/dev/null
    n=$(bash -c 'source "$1/notes-parse.sh" >/dev/null 2>&1; get_complexity_axes "$2"' _ "$LIB_DIR" "$t" |
      jq -r '.axes[].name')
    [ -n "$n" ] || {
      echo "no axis read back for $a" >&2
      return 1
    }
    names="$names $n"
  done
  # The blast step's own axis.
  grep -q 'blast-radius:3' "$LIB_DIR/complexity-score.sh"
  names="$names blast-radius"
  local want have
  want=$(tr ' ' '\n' <<<"$names" | sed '/^$/d' | sort -u | tr '\n' ' ')
  have=$(bash -c 'source "$1"; printf "%s\n" $HOLD_QUESTION_AXES' _ "$HQ" | sort -u | tr '\n' ' ')
  [ "$want" = "$have" ] || {
    echo "sweep: $want" >&2
    echo "list:  $have" >&2
    return 1
  }
}

# ── hold_question_risk ───────────────────────────────────────────────────────

test_risk_outstanding() {
  local t out
  t=$(_mk "$(_risk_manifest '[]' true)")
  out=$(_hq "$t" text "$TID" manual-mode "$(_log "$t")")
  [ "$out" = "$RISK_SENTENCE" ]
}

test_risk_acknowledged_by_a_person() {
  local t out acks
  acks=$(jq -nc --arg a "$RISK_A" '[{risk: $a, provenance: "human", by: "tester", at: "2026-11-01T09:00:00Z"}]')
  t=$(_mk "$(_risk_manifest "$acks" true)")
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ -z "$out" ]
}

test_risk_policy_ack_does_not_count() {
  local t out acks
  acks=$(jq -nc --arg a "$RISK_A" '[{risk: $a, provenance: "policy", by: "x", at: "2026-11-01T09:00:00Z"}]')
  t=$(_mk "$(_risk_manifest "$acks" true)")
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ "$out" = "$RISK_SENTENCE" ]
}

# approve.sh does not acknowledge a version stored as not plain, so nothing
# is promised.
test_risk_withheld_version_promises_nothing() {
  local t out more
  t=$(_mk "$(_risk_manifest '[]' false)")
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ -z "$out" ] || return 1
  more=$(jq -nc --arg b "$RISK_B" '[{risk: $b, recorded_at: "2026-11-01T07:30:00Z", plain: false, body: null}]')
  t=$(_mk "$(_risk_manifest '[]' true "$more")")
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ -z "$out" ]
}

test_risk_no_manifest_creates_none() {
  local t out before after
  t=$(_mk none)
  before=$(_tree "$t")
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  after=$(_tree "$t")
  [ -z "$out" ] || return 1
  [ ! -e "$(_manifest "$t")" ] || return 1
  [ "$before" = "$after" ]
}

test_risk_unusable_manifest_or_root() {
  local t out
  t=$(_mk '{not json')
  out=$(_hq "$t" text "$TID" manual-mode "$(_log "$t")")
  [ -z "$out" ] || return 1
  t=$(_mk '{"regression_risks":"x"}')
  out=$(_hq "$t" text "$TID" manual-mode "$(_log "$t")")
  [ -z "$out" ] || return 1
  t=$(_mk '{"regression_risks":[{"risk":7}]}')
  out=$(_hq "$t" text "$TID" manual-mode "$(_log "$t")")
  [ -z "$out" ] || return 1
  t=$(_mk "$(_risk_manifest '[]' true)")
  out=$(cd "$t" && env -u REPOS_ROOT -u CLAUDE_SKILLS_LIB bash "$HQ" text "$TID" manual-mode "$(_log "$t")")
  [ -z "$out" ] || return 1
  # No index entry for the ticket.
  out=$(_hq "$t" text "TEST-99" manual-mode "$(_log "$t")")
  [ -z "$out" ]
}

test_read_only() {
  local t before after r
  t=$(_mk "$(_risk_manifest '[]' true)")
  _axes_line "$t" "$AX_TWO"
  _held_line "$t" gate "complex ticket"
  before=$(_tree "$t")
  for r in complex-ticket manual-mode auto reapprove-needs-human open-human-questions; do
    _hq "$t" text "$TID" "$r" "$(_log "$t")" >/dev/null
  done
  _hq "$t" router "$TID" "$(_log "$t")" >/dev/null
  after=$(_tree "$t")
  [ "$before" = "$after" ] || return 1
  # The same in auto mode, where the mode is read from the log.
  _mode_line "$t" auto
  before=$(_tree "$t")
  for r in complex-ticket auto open-human-questions; do
    _hq "$t" text "$TID" "$r" "$(_log "$t")" >/dev/null
  done
  _hq "$t" router "$TID" "$(_log "$t")" >/dev/null
  after=$(_tree "$t")
  [ "$before" = "$after" ]
}

# ── text, per reason ─────────────────────────────────────────────────────────

test_text_per_reason() {
  local t out r
  t=$(_mk "$(_risk_manifest '[]' true)")
  _axes_line "$t" "$AX_TWO"
  out=$(_hq "$t" text "$TID" complex-ticket "$(_log "$t")")
  [ "$out" = "Complex because of: multi-service (2), blast-radius (3). $RISK_SENTENCE" ] || {
    echo "complex-ticket: $out" >&2
    return 1
  }
  for r in manual-mode default-fallback plan-changed-since-approval open-human-questions; do
    out=$(_hq "$t" text "$TID" "$r" "$(_log "$t")")
    [ "$out" = "$RISK_SENTENCE" ] || {
      echo "$r: $out" >&2
      return 1
    }
  done
  for r in reapprove-needs-human reapprove-plan-changed linear-fetch-failed "" "complex ticket"; do
    out=$(_hq "$t" text "$TID" "$r" "$(_log "$t")")
    [ -z "$out" ] || {
      echo "$r: expected nothing, got $out" >&2
      return 1
    }
  done
}

test_text_auto_reads_the_last_hold_line() {
  local t out
  t=$(_mk "$(_risk_manifest '[]' true)")
  _axes_line "$t" "$AX_TWO"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ -z "$out" ] || return 1
  _held_line "$t" gate "complex ticket"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ "$out" = "Complex because of: multi-service (2), blast-radius (3). $RISK_SENTENCE" ] || return 1
  _held_line "$t" gate "manual mode"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ "$out" = "$RISK_SENTENCE" ] || return 1
  _held_line "$t" gate "PLAN_CHANGED_SINCE_APPROVAL — the plan differs"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ "$out" = "$RISK_SENTENCE" ] || return 1
  # A later reapprove hold, or a content hold, is not an entry approval hold.
  _held_line "$t" reapprove "the amended plan needs a person's approval"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ -z "$out" ] || return 1
  _held_line "$t" gate "content quality score 20 < 40"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ -z "$out" ]
}

test_reason_sentences() {
  local out
  out=$(bash "$HQ" reason complex-ticket)
  [ "$out" = "$COMPLEX_SENTENCE" ] || return 1
  out=$(bash "$HQ" reason "anything else; rm -rf")
  [ "$out" = "The ticket is waiting for a person's approval." ]
}

# ── the open-question hold (auto-mode-no-complexity-hold D8) ─────────────────

test_reason_open_human_questions() {
  local out
  out=$(bash "$HQ" reason open-human-questions)
  [ "$out" = "$QUESTION_SENTENCE" ] || {
    echo "got: $out" >&2
    return 1
  }
  # Every approval-type reason has its own sentence; none is the generic one.
  local r seen=""
  for r in complex-ticket manual-mode default-fallback plan-changed-since-approval \
    reapprove-needs-human reapprove-plan-changed open-human-questions; do
    out=$(bash "$HQ" reason "$r")
    [ "$out" != "The ticket is waiting for a person's approval." ] || return 1
    case "$seen" in *"|$out|"*) return 1 ;; esac
    seen="$seen|$out|"
  done
}

# The log text of the hold maps to the reason, also with an unreadable count.
test_router_open_question_hold() {
  local t out how
  for how in "$QUESTION_HELD" "${QUESTION_HELD/(1)/(unreadable)}" "${QUESTION_HELD/(1)/(12)}"; do
    t=$(_mk none)
    _held_line "$t" gate "$how"
    out=$(_hq "$t" router "$TID" "$(_log "$t")")
    [ "$out" = "Gate held for $TID. $QUESTION_SENTENCE $ANSWER_FIRST $CMD" ] || {
      echo "hold '$how': $out" >&2
      return 1
    }
    [ "$(grep -o '[A-Za-z0-9_./~-]*\.sh' <<<"$out" | wc -l)" -eq 1 ] || return 1
  done
  # Text that only looks like it is not the hold.
  t=$(_mk none)
  _held_line "$t" gate "open questions remain"
  out=$(_hq "$t" router "$TID" "$(_log "$t")")
  [ "$out" = "Gate held for $TID. $ANSWER_FIRST $CMD" ] || return 1
  # A reapprove step line with the same words is not an entry hold.
  t=$(_mk none)
  _held_line "$t" reapprove "$QUESTION_HELD"
  out=$(_hq "$t" router "$TID" "$(_log "$t")")
  [ "$out" = "Gate held for $TID. $ANSWER_FIRST $CMD" ]
}

# Nothing of the hold line itself (the count, the path, the command in it)
# reaches the question text.
test_text_open_question_prints_no_log_text() {
  local t out
  t=$(_mk "$(_risk_manifest '[]' true)")
  _mode_line "$t" semi-auto
  _held_line "$t" gate "$QUESTION_HELD"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ "$out" = "$RISK_SENTENCE" ] || return 1
  t=$(_mk none)
  _held_line "$t" gate "$QUESTION_HELD"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ -z "$out" ]
}

# ── auto mode: no acknowledgement is asked for or promised (D5) ──────────────

# _text_in_modes <want> <reason> <mode lines...> — `text` for a ticket with an
# outstanding plain risk and two fired axes, in a log with these mode lines.
_text_in_modes() {
  local want="$1" reason="$2" t out m
  shift 2
  t=$(_mk "$(_risk_manifest '[]' true)")
  for m in "$@"; do _mode_line "$t" "$m"; done
  _axes_line "$t" "$AX_TWO"
  out=$(_hq "$t" text "$TID" "$reason" "$(_log "$t")")
  [ "$out" = "$want" ] || {
    echo "modes '$*', reason $reason: expected '$want', got '$out'" >&2
    return 1
  }
}

test_auto_mode_leaves_the_risk_sentence_out() {
  local r
  for r in manual-mode default-fallback plan-changed-since-approval open-human-questions; do
    _text_in_modes "" "$r" auto || return 1
  done
  # The axes sentence stays; only the acknowledgement sentence goes.
  _text_in_modes "Complex because of: multi-service (2), blast-radius (3)." complex-ticket auto || return 1
  _text_in_modes "" open-human-questions auto auto
}

test_other_modes_keep_the_risk_sentence() {
  local r
  for r in manual-mode default-fallback plan-changed-since-approval open-human-questions; do
    _text_in_modes "$RISK_SENTENCE" "$r" semi-auto || return 1
    _text_in_modes "$RISK_SENTENCE" "$r" manual || return 1
  done
  _text_in_modes "Complex because of: multi-service (2), blast-radius (3). $RISK_SENTENCE" complex-ticket semi-auto
}

# The mode is the strictest line (lib/autonomy.sh): no line, an unknown value
# and a stricter line beside `auto` all keep the text from before.
test_unreadable_or_stricter_mode_keeps_the_risk_sentence() {
  _text_in_modes "$RISK_SENTENCE" open-human-questions || return 1
  _text_in_modes "$RISK_SENTENCE" open-human-questions bogus || return 1
  _text_in_modes "$RISK_SENTENCE" open-human-questions auto Auto || return 1
  _text_in_modes "$RISK_SENTENCE" open-human-questions semi-auto auto || return 1
  _text_in_modes "$RISK_SENTENCE" open-human-questions auto manual || return 1
  _text_in_modes "$RISK_SENTENCE" open-human-questions "auto|x" || return 1
  # No log file at all.
  local t out
  t=$(_mk "$(_risk_manifest '[]' true)")
  out=$(_hq "$t" text "$TID" manual-mode "$t/logs/missing.log")
  [ "$out" = "$RISK_SENTENCE" ]
}

# lib/autonomy.sh is not beside the script (a lib synced before it existed):
# the sentence stays.
test_missing_autonomy_lib_keeps_the_risk_sentence() {
  local t lib out
  t=$(_mk "$(_risk_manifest '[]' true)")
  _mode_line "$t" auto
  lib=$(mktemp -d -p "$WORK")
  cp "$LIB_DIR/hold-question.sh" "$LIB_DIR/manifest-read.sh" "$LIB_DIR/log-dir.sh" "$LIB_DIR/worker-zone.sh" "$lib/"
  out=$(cd "$t" && env -u CLAUDE_SKILLS_LIB REPOS_ROOT="$t/repos" bash "$lib/hold-question.sh" text "$TID" manual-mode "$(_log "$t")")
  [ "$out" = "$RISK_SENTENCE" ] || {
    echo "got: $out" >&2
    return 1
  }
}

test_text_auto_reason_in_auto_mode() {
  local t out
  t=$(_mk "$(_risk_manifest '[]' true)")
  _mode_line "$t" auto
  _axes_line "$t" "$AX_TWO"
  _held_line "$t" gate "$QUESTION_HELD"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ -z "$out" ] || {
    echo "open question, auto: $out" >&2
    return 1
  }
  _held_line "$t" gate "default"
  out=$(_hq "$t" text "$TID" auto "$(_log "$t")")
  [ -z "$out" ]
}

# The router's whole line in auto mode: the reason sentence, no
# acknowledgement sentence, one command.
test_router_auto_mode_names_no_acknowledgement() {
  local t out
  t=$(_mk "$(_risk_manifest '[]' true)")
  _mode_line "$t" auto
  _held_line "$t" gate "$QUESTION_HELD"
  out=$(_hq "$t" router "$TID" "$(_log "$t")")
  [ "$out" = "Gate held for $TID. $QUESTION_SENTENCE $ANSWER_FIRST $CMD" ] || {
    echo "auto: $out" >&2
    return 1
  }
  ! grep -qi 'acknowledg' <<<"$out" || return 1
  ! grep -q 'regression-ack' <<<"$out" || return 1
  # The same ticket in semi-auto keeps the sentence.
  t=$(_mk "$(_risk_manifest '[]' true)")
  _mode_line "$t" semi-auto
  _held_line "$t" gate "$QUESTION_HELD"
  out=$(_hq "$t" router "$TID" "$(_log "$t")")
  [ "$out" = "Gate held for $TID. $QUESTION_SENTENCE $RISK_SENTENCE $ANSWER_FIRST $CMD" ] || {
    echo "semi-auto: $out" >&2
    return 1
  }
}

# Every line `text` can print passes fleetd's own check of it.
test_text_output_passes_fleetds_check() {
  local t out r m n=0
  for m in auto semi-auto manual ""; do
    t=$(_mk "$(_risk_manifest '[]' true)")
    [ -z "$m" ] || _mode_line "$t" "$m"
    _axes_line "$t" "$AX_TWO"
    for r in complex-ticket manual-mode default-fallback plan-changed-since-approval open-human-questions; do
      out=$(_hq "$t" text "$TID" "$r" "$(_log "$t")")
      [ -n "$out" ] || continue
      [ "$(wc -l <<<"$out")" -eq 1 ] && [[ "$out" =~ $FLEETD_TEXT_RE ]] || {
        echo "mode '$m', $r: '$out'" >&2
        return 1
      }
      n=$((n + 1))
    done
  done
  [ "$n" -eq 16 ]
}

# ── router ───────────────────────────────────────────────────────────────────

# The question, then exactly one command.
test_router_complex_with_risk() {
  local t out
  t=$(_mk "$(_risk_manifest '[]' true)")
  _axes_line "$t" "$AX_TWO"
  _held_line "$t" gate "complex ticket"
  out=$(_hq "$t" router "$TID" "$(_log "$t")")
  [ "$(wc -l <<<"$out")" -eq 1 ] || return 1
  [ "$out" = "Gate held for $TID. $COMPLEX_SENTENCE Complex because of: multi-service (2), blast-radius (3). $RISK_SENTENCE Answer the Open Questions in Linear first (approving first re-holds it), then run in your own terminal, from the tickets root: $CMD" ] || {
    echo "got: $out" >&2
    return 1
  }
  [ "$(grep -o '[A-Za-z0-9_./~-]*\.sh' <<<"$out" | wc -l)" -eq 1 ] || return 1
  [[ "$out" == *"$CMD" ]]
}

# No approval-type hold line (a content hold, no log): the text used before
# this change.
test_router_other_hold_is_todays_text() {
  local t out want
  want="Gate held for $TID. Answer the Open Questions in Linear first (approving first re-holds it), then run in your own terminal, from the tickets root: $CMD"
  t=$(_mk "$(_risk_manifest '[]' true)")
  _axes_line "$t" "$AX_TWO"
  _held_line "$t" gate "content quality score 20 < 40"
  out=$(_hq "$t" router "$TID" "$(_log "$t")")
  [ "$out" = "$want" ] || {
    echo "got: $out" >&2
    return 1
  }
  out=$(_hq "$t" router "$TID" "$t/logs/missing.log")
  [ "$out" = "$want" ]
}

test_router_manual_mode_no_axes() {
  local t out
  t=$(_mk none)
  _axes_line "$t" "$AX_TWO"
  _held_line "$t" gate "manual mode"
  out=$(_hq "$t" router "$TID" "$(_log "$t")")
  [[ "$out" == "Gate held for $TID. The pipeline runs in manual mode, so every ticket waits for a person's approval. Answer the Open Questions"* ]] || return 1
  ! grep -q "Complex because" <<<"$out"
}

# ── the router's gate-held line (ticket-auto/SKILL.md STEP_2_5) ─────────────

ROUTER_SKILL="$LIB_DIR/../skills/ticket-auto/SKILL.md"

# The line as the router runs it, with its placeholders filled in.
_router_line() {
  local line
  line=$(grep -F 'hold-question.sh router' "$ROUTER_SKILL")
  [ "$(wc -l <<<"$line")" -eq 1 ] || return 1
  line="${line//\{TICKET_ID\}/$TID}"
  printf '%s\n' "${line//\{LOG_FILE\}/$1}"
}

test_router_skill_line_prints_the_question() {
  local t home line out
  t=$(_mk "$(_risk_manifest '[]' true)")
  _axes_line "$t" "$AX_TWO"
  _held_line "$t" gate "complex ticket"
  home=$(mktemp -d -p "$WORK")
  mkdir -p "$home/.claude/skills/lib"
  cp "$LIB_DIR/hold-question.sh" "$LIB_DIR/manifest-read.sh" "$LIB_DIR/log-dir.sh" "$LIB_DIR/worker-zone.sh" "$home/.claude/skills/lib/"
  line=$(_router_line "$(_log "$t")") || return 1
  out=$(cd "$t" && HOME="$home" REPOS_ROOT="$t/repos" bash -c "$line" 2>/dev/null)
  [ "$out" = "Gate held for $TID. $COMPLEX_SENTENCE Complex because of: multi-service (2), blast-radius (3). $RISK_SENTENCE Answer the Open Questions in Linear first (approving first re-holds it), then run in your own terminal, from the tickets root: $CMD" ] || {
    echo "got: $out" >&2
    return 1
  }
}

# A synced lib from before this change has no hold-question.sh: the router
# still says the ticket is held and names the one command.
test_router_skill_line_without_the_script() {
  local t home line out
  t=$(_mk none)
  home=$(mktemp -d -p "$WORK")
  line=$(_router_line "$(_log "$t")") || return 1
  out=$(cd "$t" && HOME="$home" bash -c "$line" 2>/dev/null)
  [[ "$out" == "Gate held for $TID."*"$CMD" ]] || {
    echo "got: $out" >&2
    return 1
  }
  [ "$(grep -o '[A-Za-z0-9_./~-]*\.sh' <<<"$out" | wc -l)" -eq 1 ]
}

test_usage() {
  local rc=0
  bash "$HQ" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  bash "$HQ" text "$TID" complex-ticket >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  bash "$HQ" router 'TEST-7; echo x' /dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  bash "$HQ" text '../x' complex-ticket /dev/null >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
}

# Sourcing must not change the caller's shell options.
test_sourcing_leaves_options_alone() {
  bash -c 'before=$(set +o); source "$1"; after=$(set +o); [ "$before" = "$after" ]' _ "$HQ"
}

_run "axes: two known axes with weights" test_axes_two_known
_run "axes: unknown name dropped and counted" test_axes_unknown_name_dropped_and_counted
_run "axes: only unknown names gives a count" test_axes_only_unknown_names
_run "axes: detail never printed, weight 0 skipped, repeat counted" test_axes_detail_never_printed_and_zero_weight_skipped
_run "axes: planner strategy" test_axes_planner_strategy
_run "axes: nothing to say" test_axes_nothing_to_say
_run "axes: the first axes line wins" test_axes_first_line_wins
_run "axes: the allow-list is the sweep's vocabulary" test_allow_list_is_the_sweeps_vocabulary
_run "risk: outstanding" test_risk_outstanding
_run "risk: acknowledged by a person" test_risk_acknowledged_by_a_person
_run "risk: a policy acknowledgement does not count" test_risk_policy_ack_does_not_count
_run "risk: a withheld version promises nothing" test_risk_withheld_version_promises_nothing
_run "risk: no manifest, none created" test_risk_no_manifest_creates_none
_run "risk: unusable manifest or root" test_risk_unusable_manifest_or_root
_run "read-only: no file changes" test_read_only
_run "text: per reason" test_text_per_reason
_run "text: auto reads the last hold line" test_text_auto_reads_the_last_hold_line
_run "reason: sentences" test_reason_sentences
_run "router: question, then exactly one command" test_router_complex_with_risk
_run "router: another hold is today's text" test_router_other_hold_is_todays_text
_run "router: manual mode has no axes" test_router_manual_mode_no_axes
_run "router: the SKILL.md line prints the question" test_router_skill_line_prints_the_question
_run "router: the SKILL.md line without the script names the command" test_router_skill_line_without_the_script
_run "reason: the open-question sentence, one sentence per reason" test_reason_open_human_questions
_run "router: the open-question hold names its reason" test_router_open_question_hold
_run "text: an open-question hold prints no log text" test_text_open_question_prints_no_log_text
_run "auto: the risk sentence is left out" test_auto_mode_leaves_the_risk_sentence_out
_run "semi-auto and manual: the risk sentence stays" test_other_modes_keep_the_risk_sentence
_run "unreadable or stricter mode: the risk sentence stays" test_unreadable_or_stricter_mode_keeps_the_risk_sentence
_run "no autonomy.sh beside the script: the risk sentence stays" test_missing_autonomy_lib_keeps_the_risk_sentence
_run "text: reason from the log, in auto mode" test_text_auto_reason_in_auto_mode
_run "router: auto mode names no acknowledgement" test_router_auto_mode_names_no_acknowledgement
_run "text: every line passes fleetd's check" test_text_output_passes_fleetds_check
_run "usage errors" test_usage
_run "sourcing leaves shell options alone" test_sourcing_leaves_options_alone

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
