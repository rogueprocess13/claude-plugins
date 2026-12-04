#!/usr/bin/env bash
# test-regression-ack-lib.sh — the shared acknowledgement functions of
# lib/regression-risk.sh (one-approval-action D1): regression_ack_collect,
# regression_ack_unchanged and regression_ack_record. Both actuators
# (lib/regression-ack.sh and skills/ticket-approve/approve.sh) call them;
# their own prompts and exit codes are tested in test-regression-risk.sh and
# test-ticket-approve.sh. These functions never ask and never check for a
# terminal, so the tests call them in-process, in a person's environment.
# Usage: bash test-regression-ack-lib.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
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

_manifest() { echo "$1/repos/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner/manifest.json"; }
_notes() { echo "$1/tickets/${TID}--sample-fix/notes.md"; }
_outbox() { echo "$1/logs/${TID}-outbox.jsonl"; }

_mk() {
  local t
  t=$(mktemp -d -p "$WORK")
  mkdir -p "$t/logs" "$t/tickets/${TID}--sample-fix" \
    "$t/repos/.ticket-auto/initiatives/_index" \
    "$t/repos/.ticket-auto/initiatives/INIT-1/tickets/$TID/planner"
  echo "INIT-1" >"$t/repos/.ticket-auto/initiatives/_index/${TID}.initiative"
  echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"stage":"Approve"}' >"$(_manifest "$t")"
  : >"$t/logs/${TID}-pipeline.log"
  echo "$t"
}

# _write_notes <tmp> <detail|none>
_write_notes() {
  {
    echo "# Notes"
    if [ "$2" != "none" ]; then
      echo
      echo "## ⚠️ Regression Risk"
      echo
      echo "| \`src/a.ts\` | TEST-3 | CONFLICT | $2 |"
      echo
      echo "**Status:** UNACKNOWLEDGED"
    fi
    echo
    echo "## Session Log"
  } >"$(_notes "$1")"
}

# _in <tmp> <script> — runs the script with the library sourced, in a
# person's environment (no agent variables), with stdout and stderr kept.
_in() {
  local t="$1"
  shift
  env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION -u TAP_LOG -u TICKET_ID \
    FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none CLAUDE_SKILLS_LIB="$LIB_DIR" \
    REPOS_ROOT="$t/repos" FLEET_PIPELINE_LOG_DIR="$t/logs" LOG_FILE="$t/logs/${TID}-pipeline.log" HB_LOG_FILE= \
    TID="$TID" NOTES="$(_notes "$t")" LIB="$LIB_DIR" "${@:2}" \
    bash -c 'source "$LIB/manifest-write.sh"; source "$LIB/regression-risk.sh"; '"$1"
}
_check() { _in "$1" 'bash "$LIB/regression-risk.sh" check "$TID" "$NOTES"' >/dev/null 2>&1; }
_sha() { _in "$1" 'regression_risk_fingerprint "$NOTES"'; }
_digest() { find "$1/repos" "$1/logs" -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum; }
_acked() { jq -c '[(.regression_acks // [])[] | select(.provenance == "human") | .risk]' "$(_manifest "$1")"; }
_released() {
  [ -f "$(_outbox "$1")" ] || {
    echo 0
    return 0
  }
  jq -c 'select(.event == "gate-released")' "$(_outbox "$1")" | grep -c '' || true
}

# ── collect ──────────────────────────────────────────────────────────────────

# D1: collect writes nothing. The section here was never recorded, which is
# the case where regression-ack.sh used to write before it asked.
test_collect_writes_nothing() {
  local t before out
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  before=$(_digest "$t")
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"; echo "rc=$RR_ACK_RC n=${#RR_ACK_OUTSTANDING[@]} cur=$RR_ACK_CUR last=$RR_ACK_LAST"') || return 1
  [ "$out" = "rc=0 n=1 cur=$(_sha "$t") last=$(_sha "$t")" ] || {
    echo "collect said: $out" >&2
    return 1
  }
  [ "$(_digest "$t")" = "$before" ] || {
    echo "collect changed a file under repos/ or logs/" >&2
    return 1
  }
  [ ! -e "$(_outbox "$t")" ] && [ ! -s "$t/logs/${TID}-pipeline.log" ]
}

test_collect_writes_nothing_with_recorded_versions() {
  local t before
  t=$(_mk)
  _write_notes "$t" "first version"
  _check "$t" || true
  _write_notes "$t" "second version"
  before=$(_digest "$t")
  _in "$t" 'regression_ack_collect "$TID" "$NOTES"; regression_ack_unchanged "$TID"' >/dev/null || return 1
  [ "$(_digest "$t")" = "$before" ]
}

# A missing manifest is "not usable": rc 3, and none is created.
test_collect_never_creates_a_manifest() {
  local t out
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  rm -rf "$t/repos/.ticket-auto"
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES" 2>/dev/null; echo "rc=$RR_ACK_RC"')
  [ "$out" = "rc=3" ] || return 1
  [ ! -e "$t/repos/.ticket-auto" ]
}

test_collect_lists_versions_oldest_first_with_display() {
  local t a b out
  t=$(_mk)
  _write_notes "$t" "first version"
  a=$(_sha "$t")
  _check "$t" || true
  _write_notes "$t" "second version"
  b=$(_sha "$t")
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"
    echo "rc=$RR_ACK_RC withheld=$RR_ACK_WITHHELD"
    printf "id=%s\n" "${RR_ACK_OUTSTANDING[@]}"
    printf "D:%s\n" "${RR_ACK_DISPLAY[@]}"
    echo "warn=[$RR_ACK_WARN_REMOVED][$RR_ACK_WARN_STALE]"') || return 1
  grep -qx 'rc=0 withheld=0' <<<"$out" || return 1
  [ "$(grep '^id=' <<<"$out" | tr '\n' ' ')" = "id=$a id=$b " ] || return 1
  grep -qx "D:--- risk ${a:0:12}: recorded earlier; notes.md no longer says this ---" <<<"$out" || return 1
  grep -qx "D:--- risk ${b:0:12}: the section as notes.md has it now ---" <<<"$out" || return 1
  grep -q '^D:  .*first version' <<<"$out" || return 1
  grep -q '^D:  .*second version' <<<"$out" || return 1
  grep -qx 'warn=\[\]\[\]' <<<"$out"
}

test_collect_codes_and_warnings() {
  local t out
  # Nothing on record and no section: 5.
  t=$(_mk)
  _write_notes "$t" none
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"; echo "rc=$RR_ACK_RC"')
  [ "$out" = "rc=5" ] || return 1
  # A section that is not plain: 7, nothing to display.
  _write_notes "$t" $'removes the guard\e[2Khidden'
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"; echo "rc=$RR_ACK_RC n=${#RR_ACK_DISPLAY[@]}"; echo "$RR_ACK_MSG"')
  grep -qx 'rc=7 n=0' <<<"$out" || return 1
  ! grep -q $'\e' <<<"$out" || return 1
  # A version recorded as not plain is counted as withheld.
  _check "$t" || true
  _write_notes "$t" "stated plainly"
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"; echo "rc=$RR_ACK_RC n=${#RR_ACK_OUTSTANDING[@]} withheld=$RR_ACK_WITHHELD"')
  [ "$out" = "rc=0 n=2 withheld=1" ] || return 1
  # The section was removed after it was recorded: the warning line is set.
  t=$(_mk)
  _write_notes "$t" "first version"
  _check "$t" || true
  _write_notes "$t" none
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"; echo "rc=$RR_ACK_RC n=${#RR_ACK_OUTSTANDING[@]} cur=[$RR_ACK_CUR]"; echo "$RR_ACK_WARN_REMOVED"')
  grep -qx 'rc=0 n=1 cur=\[\]' <<<"$out" || return 1
  grep -q 'no longer has a Regression Risk section' <<<"$out"
}

# ── record ───────────────────────────────────────────────────────────────────

test_record_acknowledges_and_emits() {
  local t a out
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  a=$(_sha "$t")
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"
    regression_ack_record "$TID" "Pat|Example;x" "" approve "${RR_ACK_OUTSTANDING[@]}"
    echo "rc=$RR_ACK_RC acked=$RR_ACK_ACKED event=$RR_ACK_EVENT failed=$RR_ACK_EVENTS_FAILED"') || return 1
  [ "$out" = "rc=0 acked=1 event=written failed=0" ] || {
    echo "record said: $out" >&2
    return 1
  }
  [ "$(_acked "$t")" = "[\"$a\"]" ] || return 1
  [ "$(jq -r '.regression_acks[0].by' "$(_manifest "$t")")" = "Pat Example x" ] || return 1
  # The section as it stood is recorded by the record step.
  [ "$(jq -r '.regression_risks[0].risk' "$(_manifest "$t")")" = "$a" ] || return 1
  [ "$(jq -c 'select(.event == "gate-released") | [.data, .idem]' "$(_outbox "$t")")" = \
    "[{\"provenance\":\"human\",\"gate\":\"regression-risk\",\"risk\":\"$a\",\"via\":\"approve\"},\"$TID:regression-ack:${a:0:12}\"]" ] || return 1
  # The gate passes on it, as on one regression-ack.sh wrote.
  _check "$t"
}

# No via: the event is the one regression-ack.sh has always written.
test_record_without_via_keeps_the_event_shape() {
  local t a
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  a=$(_sha "$t")
  _in "$t" 'regression_ack_collect "$TID" "$NOTES"; regression_ack_record "$TID" someone "" "" "${RR_ACK_OUTSTANDING[@]}"' || return 1
  [ "$(jq -c 'select(.event == "gate-released") | .data' "$(_outbox "$t")")" = \
    "{\"provenance\":\"human\",\"gate\":\"regression-risk\",\"risk\":\"$a\"}" ]
}

# Only the ids passed in are acknowledged; with another one left it is a
# failure, and no event is written.
test_record_ignores_an_id_not_passed_in() {
  local t a b out
  t=$(_mk)
  _write_notes "$t" "first version"
  a=$(_sha "$t")
  _check "$t" || true
  _write_notes "$t" "second version"
  b=$(_sha "$t")
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"
    regression_ack_record "$TID" someone "" approve "${RR_ACK_OUTSTANDING[0]}"
    echo "rc=$RR_ACK_RC event=[$RR_ACK_EVENT]"; echo "$RR_ACK_MSG"')
  grep -qx 'rc=1 event=\[\]' <<<"$out" || {
    echo "record said: $out" >&2
    return 1
  }
  grep -q 'still shows an unacknowledged risk' <<<"$out" || return 1
  [ "$(_acked "$t")" = "[\"$a\"]" ] || return 1
  [ "$(_released "$t")" = "0" ] || return 1
  [ "$b" != "$a" ] && ! _check "$t"
}

# A version recorded after collect was not shown: it is not acknowledged and
# the record step reports failure.
test_record_fails_when_another_version_is_outstanding() {
  local t a new out
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  a=$(_sha "$t")
  new=$(printf 'c%.0s' {1..64})
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"
    set_ticket_regression_risk "$TID" "$NEW" "recorded meanwhile" true
    regression_ack_unchanged "$TID"; echo "unchanged=$RR_ACK_RC"
    regression_ack_record "$TID" someone "" approve "${RR_ACK_OUTSTANDING[@]}"
    echo "rc=$RR_ACK_RC event=[$RR_ACK_EVENT]"' NEW="$new")
  grep -qx 'unchanged=6' <<<"$out" || return 1
  grep -qx 'rc=1 event=\[\]' <<<"$out" || {
    echo "record said: $out" >&2
    return 1
  }
  [ "$(_acked "$t")" = "[\"$a\"]" ] || return 1
  [ "$(_released "$t")" = "0" ]
}

# An id collect did not list is refused before any write.
test_record_refuses_an_id_that_was_not_shown() {
  local t before out other
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  other=$(printf 'd%.0s' {1..64})
  jq -c --arg r "$other" '.regression_risks = [{risk: $r, recorded_at: "2026-01-01T00:00:00Z", plain: false, body: null}]' \
    "$(_manifest "$t")" >"$t/m" && mv "$t/m" "$(_manifest "$t")"
  before=$(_digest "$t")
  # Collected, then the caller passes one id that was listed and one that was not.
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"
    regression_ack_record "$TID" someone "" approve "${RR_ACK_OUTSTANDING[0]}" "$BAD"; echo "rc=$RR_ACK_RC"
    regression_ack_record "$TID" someone "" approve not-a-sha; echo "rc=$RR_ACK_RC"
    regression_ack_record "$TID" someone "" approve; echo "rc=$RR_ACK_RC"' BAD="$(printf 'e%.0s' {1..64})")
  [ "$(tr '\n' ' ' <<<"$out")" = "rc=1 rc=1 rc=1 " ] || {
    echo "record said: $out" >&2
    return 1
  }
  [ "$(_digest "$t")" = "$before" ]
}

test_record_without_collect_is_refused() {
  local t before out
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  before=$(_digest "$t")
  out=$(_in "$t" 'regression_ack_record "$TID" someone "" approve "$SHA"; echo "rc=$RR_ACK_RC"' SHA="$(_sha "$t")")
  [ "$out" = "rc=1" ] && [ "$(_digest "$t")" = "$before" ]
}

# The section changed between collect and record: 6, nothing written.
test_record_refuses_a_changed_section() {
  local t before out
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  before=$(_digest "$t")
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"
    sed -i "s/guards the null case/is removed/" "$NOTES"
    regression_ack_unchanged "$TID"; echo "unchanged=$RR_ACK_RC"
    regression_ack_record "$TID" someone "" approve "${RR_ACK_OUTSTANDING[@]}"; echo "rc=$RR_ACK_RC"')
  [ "$(tr '\n' ' ' <<<"$out")" = "unchanged=6 rc=6 " ] || {
    echo "said: $out" >&2
    return 1
  }
  [ "$(_digest "$t")" = "$before" ]
}

# A person-only write: every agent or fleetd-worker variable refuses, before
# anything is read or written.
test_record_refuses_agent_and_worker_contexts() {
  local t before out var
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  before=$(_digest "$t")
  for var in CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION; do
    out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"
      export '"$var"'=1
      regression_ack_record "$TID" someone "" approve "${RR_ACK_OUTSTANDING[@]}"; echo "rc=$RR_ACK_RC"')
    [ "$out" = "rc=4" ] || {
      echo "$var: $out" >&2
      return 1
    }
    [ "$(_digest "$t")" = "$before" ] || return 1
  done
}

test_record_cleans_by_and_refuses_a_bad_note_or_via() {
  local t out
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  out=$(_in "$t" 'regression_ack_collect "$TID" "$NOTES"
    regression_ack_record "$TID" someone "$(printf "a\033[2Kb")" "" "${RR_ACK_OUTSTANDING[@]}"; echo "rc=$RR_ACK_RC"
    regression_ack_record "$TID" someone "" "Approve now" "${RR_ACK_OUTSTANDING[@]}"; echo "rc=$RR_ACK_RC"')
  [ "$(tr '\n' ' ' <<<"$out")" = "rc=1 rc=1 " ] || return 1
  [ "$(_acked "$t")" = "[]" ] || return 1
  _in "$t" 'regression_ack_collect "$TID" "$NOTES"
    regression_ack_record "$TID" "$(printf "x\033[2Ky")" "" "" "${RR_ACK_OUTSTANDING[@]}"' || return 1
  [ "$(jq -r '.regression_acks[0].by' "$(_manifest "$t")")" = "unknown" ]
}

# A second record for the same risk adds no acknowledgement and no event.
test_record_twice_is_one_fact() {
  local t
  t=$(_mk)
  _write_notes "$t" "prior fix guards the null case"
  _in "$t" 'regression_ack_collect "$TID" "$NOTES"
    ids=("${RR_ACK_OUTSTANDING[@]}")
    regression_ack_record "$TID" one "" approve "${ids[@]}"
    regression_ack_record "$TID" two "" "" "${ids[@]}"' || return 1
  [ "$(jq '.regression_acks | length' "$(_manifest "$t")")" = "1" ] || return 1
  [ "$(jq -r '.regression_acks[0].by' "$(_manifest "$t")")" = "one" ] || return 1
  [ "$(_released "$t")" = "1" ]
}

_run "collect writes nothing, even for a section that is not on record yet" test_collect_writes_nothing
_run "collect and the unchanged check write nothing with recorded versions" test_collect_writes_nothing_with_recorded_versions
_run "collect never creates a manifest (rc 3)" test_collect_never_creates_a_manifest
_run "collect lists the versions oldest first, with a display block each" test_collect_lists_versions_oldest_first_with_display
_run "collect: nothing on record is 5, a non-plain section is 7, withheld versions are counted, a removed section is flagged" test_collect_codes_and_warnings
_run "record writes the risk, one human acknowledgement and one gate-released event with via" test_record_acknowledges_and_emits
_run "record with no via writes the event regression-ack.sh always wrote" test_record_without_via_keeps_the_event_shape
_run "record acknowledges only the ids passed in, and fails while another is outstanding" test_record_ignores_an_id_not_passed_in
_run "record fails when a version recorded meanwhile is outstanding; it is not acknowledged" test_record_fails_when_another_version_is_outstanding
_run "record refuses an id that collect did not list, before any write" test_record_refuses_an_id_that_was_not_shown
_run "record without a collect in the same shell is refused" test_record_without_collect_is_refused
_run "record refuses a section that changed after collect (6), nothing written" test_record_refuses_a_changed_section
_run "record refuses every agent and fleetd-worker context (4), nothing written" test_record_refuses_agent_and_worker_contexts
_run "record cleans by; a non-plain note or a bad via is refused" test_record_cleans_by_and_refuses_a_bad_note_or_via
_run "a second record for the same risk adds no acknowledgement and no event" test_record_twice_is_one_fact

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
