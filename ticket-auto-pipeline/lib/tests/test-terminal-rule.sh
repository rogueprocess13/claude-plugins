#!/usr/bin/env bash
# test-terminal-rule.sh — lines written after a ticket's `completed:` outcome:
# one table (fixtures/terminal-rule/table.tsv) for the bash readers.
#
# Covers:
#   1. ticket_pipeline_merge_state (lib/manifest-read.sh): the completed
#      outcome counts (`no-pr`, rc 0, for a log with no pull request) or does
#      not (`not-complete`, rc 1), per the table's `merge` column. The
#      in-flight reader ticket_pipeline_pr_merge_state never asks for an
#      outcome, so it answers `no-pr` on every row.
#   2. fleet-controller's _terminal_decision_line (lib/fleet-detect.sh): the
#      decision line is the last outcome line or is not, per the `fleet`
#      column. fleetd's Python copy runs the same table in
#      fleet-controller/fleetd/tests/test_terminal_rule_table.py.
#   3. The rows where the two readers differ are there, so a change to
#      either rule has to restate the difference.
#   4. A new run of a merged ticket: not done while it runs, done again when
#      it completes (ticket_pipeline_terminal_done).
#
# Run: bash ticket-auto-pipeline/lib/tests/test-terminal-rule.sh

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/.."
FLEET_LIB="$SCRIPT_DIR/../../../fleet-controller/lib"
TABLE="$SCRIPT_DIR/fixtures/terminal-rule/table.tsv"

PASS=0
FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "PASS: $1"
}
_no() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1"
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export REPOS_ROOT="$WORK/repos"
mkdir -p "$REPOS_ROOT" "$WORK/ws"
unset FLEET_PIPELINE_LOG_DIR FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR

# shellcheck source=/dev/null
source "$LIB_DIR/manifest-read.sh"

# _write_log <file> <lines joined by " ;; ">
_write_log() {
  local rest="$2" line n=0
  : >"$1"
  while [ -n "$rest" ]; do
    case "$rest" in
    *" ;; "*)
      line="${rest%%" ;; "*}"
      rest="${rest#*" ;; "}"
      ;;
    *)
      line="$rest"
      rest=""
      ;;
    esac
    n=$((n + 1))
    printf '2026-12-01T10:%02d:00Z|%s\n' "$n" "$line" >>"$1"
  done
}

_fleet_decision() { # file → the decision line
  (
    # shellcheck source=/dev/null
    source "$FLEET_LIB/fleet-detect.sh" >/dev/null 2>&1
    _terminal_decision_line "$1"
  ) 2>/dev/null
}

n=0
differ=0
while IFS=$'\t' read -r name fleet merge lines; do
  case "$name" in '' | '#'*) continue ;; esac
  n=$((n + 1))
  tid="TR-$n"
  log="$WORK/ws/$tid-pipeline.log"
  _write_log "$log" "$lines"
  [ "$fleet" = "$merge" ] || differ=$((differ + 1))

  rc=0
  got=$(ticket_pipeline_merge_state "$tid" "$WORK/ws") || rc=$?
  case "$merge" in
  stands) want="no-pr|0" ;;
  *) want="not-complete|1" ;;
  esac
  if [ "$got|$rc" = "$want" ]; then _ok "merge state: $name ($got)"; else _no "merge state: $name (got $got|$rc, want $want)"; fi

  rc=0
  got=$(ticket_pipeline_pr_merge_state "$tid" "$WORK/ws") || rc=$?
  if [ "$got|$rc" = "no-pr|0" ]; then _ok "in flight: $name"; else _no "in flight: $name (got $got|$rc, want no-pr|0)"; fi

  last_outcome=$(grep '|META|outcome|' "$log" | tail -1)
  got=$(_fleet_decision "$log")
  if [ "$got" = "$last_outcome" ]; then state=stands; else state=void; fi
  if [ "$state" = "$fleet" ]; then _ok "fleet: $name ($state)"; else _no "fleet: $name (got $state, want $fleet; line: $got)"; fi
done <"$TABLE"
[ "$n" -ge 12 ] && _ok "the table has rows ($n)" || _no "the table has rows (read $n)"
[ "$differ" -ge 5 ] && _ok "the rows where the two readers differ are pinned ($differ)" ||
  _no "the rows where the two readers differ are pinned (found $differ)"

# ── 4. a merged ticket that is started again ─────────────────────────────────
_pr='META|pr-created|info|{"pr":7,"url":"https://example.invalid/o/r/pull/7","repo":"o/r"}'
_done='META|outcome|info|completed: STEP_6'
_run='META|run-id|info|{"run_id":"r2"}'
printf '{"kind":"merge","tid":"TR-M","pr":7,"state":"merged"}\n' >"$WORK/ws/runs.jsonl"
log="$WORK/ws/TR-M-pipeline.log"

_write_log "$log" "$_pr ;; $_done"
rc=0
ticket_pipeline_terminal_done TR-M "$WORK/ws" >/dev/null 2>&1 || rc=$?
[ "$rc" -eq 0 ] && _ok "merged and completed: done" || _no "merged and completed: done (rc $rc)"

_write_log "$log" "$_pr ;; $_done ;; $_run ;; IMPLEMENT|implement|start|rework"
rc=0
got=$(ticket_pipeline_merge_state TR-M "$WORK/ws") || rc=$?
[ "$got|$rc" = "not-complete|1" ] && _ok "started again: not complete while the new run is open" ||
  _no "started again: not complete while the new run is open (got $got|$rc)"
rc=0
ticket_pipeline_terminal_done TR-M "$WORK/ws" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && _ok "started again: releases nothing" || _no "started again: releases nothing"
rc=0
got=$(ticket_pipeline_pr_merge_state TR-M "$WORK/ws") || rc=$?
[ "$got|$rc" = "merged|0" ] && _ok "started again: the pull request itself still reads merged" ||
  _no "started again: the pull request itself still reads merged (got $got|$rc)"

_write_log "$log" "$_pr ;; $_done ;; $_run ;; IMPLEMENT|implement|done|ok ;; $_done"
rc=0
got=$(ticket_pipeline_merge_state TR-M "$WORK/ws") || rc=$?
[ "$got|$rc" = "merged|0" ] && _ok "the new run completed: merged again" ||
  _no "the new run completed: merged again (got $got|$rc)"

_write_log "$log" "$_pr ;; $_done ;; VERIFY|verify|start|uat ;; META|gate-stop|fail|VERDICT_GATE_BLOCKED uat-pass"
rc=0
got=$(ticket_pipeline_merge_state TR-M "$WORK/ws") || rc=$?
[ "$got|$rc" = "merged|0" ] && _ok "a person's UAT check on a merged ticket: still merged" ||
  _no "a person's UAT check on a merged ticket: still merged (got $got|$rc)"

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
