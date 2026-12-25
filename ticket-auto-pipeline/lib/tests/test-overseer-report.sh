#!/usr/bin/env bash
# test-overseer-report.sh — ticket-overseer's report.py reads the outcome line
# the pipeline really writes.
#
# pipeline-finalize.sh writes `META|outcome|info|completed: STEP_6`,
# `held: gate`, `held: human` and `stopped: <reason>`. The report must list a
# completed ticket under Completed, a held one under Stopped / Held, and a
# ticket that runs again after an outcome under Active.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-overseer-report.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPORT="$(cd "${SCRIPT_DIR}/../../skills/ticket-overseer" && pwd)/report.py"

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}

WS="$(mktemp -d)"
trap 'rm -rf "$WS"' EXIT
mkdir -p "$WS/logs"

REF="2026-03-10"
YDAY="2026-03-09"
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# section <report> <heading>: the lines of one heading, up to the next one.
section() {
  awk -v h="$2" '
    /^#/ { on = ($0 == h) ; next }
    on { print }
  ' <<<"$1"
}

# T-1: completed yesterday, the line pipeline-finalize.sh writes.
cat >"$WS/logs/T-1-pipeline.log" <<EOF
${YDAY}T10:00:00Z|META|schema|info|1
${YDAY}T10:00:00Z|META|run-id|info|T-1-${YDAY}T10:00:00Z-1
${YDAY}T10:00:01Z|META|title|info|First ticket
${YDAY}T10:00:02Z|APPRAISE|appraise|start|x
${YDAY}T10:05:00Z|APPRAISE|appraise|done|x
${YDAY}T10:06:00Z|IMPLEMENT|implement|start|x
${YDAY}T10:30:00Z|IMPLEMENT|implement|done|x
${YDAY}T10:40:00Z|META|outcome|info|completed: STEP_6
EOF

# T-2: held at the gate yesterday.
cat >"$WS/logs/T-2-pipeline.log" <<EOF
${YDAY}T11:00:00Z|META|schema|info|1
${YDAY}T11:00:00Z|META|run-id|info|T-2-${YDAY}T11:00:00Z-1
${YDAY}T11:00:01Z|META|title|info|Second ticket
${YDAY}T11:00:02Z|APPRAISE|appraise|start|x
${YDAY}T11:05:00Z|APPRAISE|appraise|done|x
${YDAY}T11:06:00Z|META|outcome|info|held: gate
EOF

# T-3: held, then a later run that is in IMPLEMENT now.
cat >"$WS/logs/T-3-pipeline.log" <<EOF
${YDAY}T12:00:00Z|META|schema|info|1
${YDAY}T12:00:00Z|META|run-id|info|T-3-${YDAY}T12:00:00Z-1
${YDAY}T12:00:01Z|META|title|info|Third ticket
${YDAY}T12:00:02Z|APPRAISE|appraise|start|x
${YDAY}T12:05:00Z|APPRAISE|appraise|done|x
${YDAY}T12:06:00Z|META|outcome|info|held: gate
${NOW}|META|run-id|info|T-3-${NOW}-2
${NOW}|IMPLEMENT|implement|start|x
EOF

# T-4 / T-5 / T-6: the implement outcome. The line outcome-label-check.sh
# records wins over words in the implement agent's own text; with no such
# line the text is still read.
_outcome_log() { # <id> <hh> <implement done text> [recorded label]
  {
    echo "${YDAY}T$2:00:00Z|META|schema|info|1"
    echo "${YDAY}T$2:00:00Z|META|run-id|info|$1-${YDAY}T$2:00:00Z-1"
    echo "${YDAY}T$2:06:00Z|IMPLEMENT|implement|start|x"
    echo "${YDAY}T$2:30:00Z|IMPLEMENT|implement|done|$3"
    [ -z "${4:-}" ] || echo "${YDAY}T$2:31:00Z|META|outcome-label|info|$4"
    echo "${YDAY}T$2:40:00Z|META|outcome|info|completed: STEP_6"
  } >"$WS/logs/$1-pipeline.log"
}
_outcome_log T-4 13 "went fine, not Rough" Smooth
_outcome_log T-5 14 "outcome: Smooth" Hard
_outcome_log T-6 15 "outcome: Rough"

echo "=== standup ==="
out="$(python3 "$REPORT" standup --date "$REF" --workspace "$WS")"

done_sec="$(section "$out" "### Completed")"
if grep -q '\*\*T-1\*\*' <<<"$done_sec"; then
  pass "completed: STEP_6 is listed under Completed"
else
  fail "completed: STEP_6 is listed under Completed" "$(head -3 <<<"$done_sec")"
fi
if grep -q '\*\*T-2\*\*' <<<"$done_sec"; then
  fail "a held ticket is not under Completed" "T-2 listed"
else
  pass "a held ticket is not under Completed"
fi

held_sec="$(section "$out" "### Stopped / Held")"
if grep -q '\*\*T-2\*\*' <<<"$held_sec"; then
  pass "held: gate is listed under Stopped / Held"
else
  fail "held: gate is listed under Stopped / Held" "$(head -3 <<<"$held_sec")"
fi
if grep -q '\*\*T-1\*\*' <<<"$held_sec"; then
  fail "a completed ticket is not under Stopped / Held" "T-1 listed"
else
  pass "a completed ticket is not under Stopped / Held"
fi

for want in "T-4 Smooth" "T-5 Hard" "T-6 Rough"; do
  got="$(grep -A3 "^- \*\*${want% *}\*\*" <<<"$done_sec" | grep 'Implementation:' || true)"
  if [ "$got" = "  - Implementation: ${want#* }" ]; then
    pass "${want% *}: implementation outcome is ${want#* }"
  else
    fail "${want% *}: implementation outcome is ${want#* }" "$got"
  fi
done

echo "=== status ==="
out="$(python3 "$REPORT" status --workspace "$WS")"

active_sec="$(awk '/^## /{on=($0=="## Active"); next} on' <<<"$out")"
if grep -q '^### T-3 ' <<<"$active_sec" && grep -q 'Phase: IMPLEMENT' <<<"$active_sec"; then
  pass "a ticket that runs again after held: is Active"
else
  fail "a ticket that runs again after held: is Active" "$(head -3 <<<"$active_sec")"
fi
if grep -q '^### T-1 \|^### T-2 ' <<<"$active_sec"; then
  fail "a finished or held ticket is not Active" "$(grep '^### ' <<<"$active_sec" | tr '\n' ' ')"
else
  pass "a finished or held ticket is not Active"
fi

echo "=== the log's outcome and the session trace's ==="
# auto-session.md has its own Outcome line. The log's outcome wins; the
# trace's is used only when the log has none.
_session() { # <id> [outcome]
  mkdir -p "$WS/tickets/$1--some-slug"
  {
    echo "# auto session — $1"
    echo ""
    echo "**Date:** ${YDAY}"
    [ -z "${2:-}" ] || echo "**Outcome:** $2"
    echo ""
    echo "- [x] Step 1: Appraise — simple"
  } >"$WS/tickets/$1--some-slug/auto-session.md"
}
_run_log() { # <id> <hh> [outcome] — one run yesterday, with or without an outcome line
  {
    echo "${YDAY}T$2:00:00Z|META|schema|info|1"
    echo "${YDAY}T$2:00:00Z|META|run-id|info|$1-${YDAY}T$2:00:00Z-1"
    echo "${YDAY}T$2:00:02Z|APPRAISE|appraise|start|x"
    echo "${YDAY}T$2:05:00Z|APPRAISE|appraise|done|x"
    [ -z "${3:-}" ] || echo "${YDAY}T$2:06:00Z|META|outcome|info|$3"
  } >"$WS/logs/$1-pipeline.log"
}
# T-7: the log says held, the trace says complete.
_run_log T-7 16 "held: gate"
_session T-7 "complete"
# T-8: the log says completed, the trace has no Outcome line.
_run_log T-8 17 "completed: STEP_6"
_session T-8
# T-9: the log has no outcome, the trace has one.
_run_log T-9 18
_session T-9 "stopped: VERIFY_EXHAUSTED"
# T-10: an empty log file, the trace has an outcome.
: >"$WS/logs/T-10-pipeline.log"
_session T-10 "stopped: exit 3"
# T-11: no log file at all, the trace says complete.
_session T-11 "complete"

out="$(python3 "$REPORT" standup --date "$REF" --workspace "$WS")"
done_sec="$(section "$out" "### Completed")"
held_sec="$(section "$out" "### Stopped / Held")"
block_sec="$(section "$out" "## Blockers")"

got="$(grep -A1 '^- \*\*T-7\*\*' <<<"$held_sec" | grep 'Reason:' || true)"
if [ "$got" = "  - Reason: held: gate" ] && ! grep -q '\*\*T-7\*\*' <<<"$done_sec"; then
  pass "T-7: the log's outcome wins over the trace's"
else
  fail "T-7: the log's outcome wins over the trace's" "held: '$got'; completed: $(grep -c 'T-7' <<<"$done_sec")"
fi
if grep -q '\*\*T-8\*\*' <<<"$done_sec" && ! grep -q '\*\*T-8\*\*' <<<"$held_sec$block_sec"; then
  pass "T-8: a trace with no outcome leaves the log's outcome"
else
  fail "T-8: a trace with no outcome leaves the log's outcome" "$(grep 'T-8' <<<"$out" | head -3)"
fi
got="$(grep -A1 '^- \*\*T-9\*\*' <<<"$held_sec" | grep 'Reason:' || true)"
if [ "$got" = "  - Reason: stopped: VERIFY_EXHAUSTED" ]; then
  pass "T-9: a log with no outcome takes the trace's"
else
  fail "T-9: a log with no outcome takes the trace's" "'$got'"
fi
got="$(grep -A1 '^- \*\*T-10\*\*' <<<"$block_sec" | grep 'Status:' || true)"
if [ "$got" = "  - Status: stopped: exit 3" ]; then
  pass "T-10: an empty log file, the ticket is known from its trace"
else
  fail "T-10: an empty log file, the ticket is known from its trace" "'$got'"
fi
# A ticket known only from its trace has no start time, so it is in no dated
# section; it must not stop the report or show as active.
if grep -q '^## Blockers$' <<<"$out" && ! grep -q 'T-11' <<<"$out"; then
  pass "T-11: a trace with no log is in no dated section"
else
  fail "T-11: a trace with no log is in no dated section" "$(grep 'T-11' <<<"$out" | head -3)"
fi

echo "=== status: Recent is what ended in the last 24 hours ==="
# The heading says "last 24h": a ticket is listed by the time of its outcome
# line, not by the day it started.
_ago() { date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ; }
_span_log() { # <id> <start> <end> [outcome]
  {
    echo "$2|META|schema|info|1"
    echo "$2|META|run-id|info|$1-$2-1"
    echo "$2|APPRAISE|appraise|start|x"
    echo "$3|APPRAISE|appraise|done|x"
    [ -z "${4:-}" ] || echo "$3|META|outcome|info|$4"
  } >"$WS/logs/$1-pipeline.log"
}
# T-20: started 3 days ago, completed 2 hours ago. T-21: the same start,
# held 1 hour ago. T-22: completed 2 days ago. T-23: held 2 hours ago, in a
# new run now. T-24: started 5 minutes ago, outcome only in its trace.
_span_log T-20 "$(_ago '3 days ago')" "$(_ago '2 hours ago')" "completed: STEP_6"
_span_log T-21 "$(_ago '3 days ago')" "$(_ago '1 hour ago')" "held: gate"
_span_log T-22 "$(_ago '3 days ago')" "$(_ago '2 days ago')" "completed: STEP_6"
_span_log T-23 "$(_ago '3 days ago')" "$(_ago '2 hours ago')" "held: gate"
echo "${NOW}|META|run-id|info|T-23-${NOW}-2" >>"$WS/logs/T-23-pipeline.log"
echo "${NOW}|IMPLEMENT|implement|start|x" >>"$WS/logs/T-23-pipeline.log"
_span_log T-24 "$(_ago '5 minutes ago')" "$(_ago '4 minutes ago')"
# T-25: a log whose times carry no zone, completed 3 hours ago.
_span_log T-25 "$(date -u -d '4 hours ago' +%Y-%m-%dT%H:%M:%S)" "$(date -u -d '3 hours ago' +%Y-%m-%dT%H:%M:%S)" "completed: STEP_6"
_session T-24 "stopped: exit 3"

rc=0
out="$(python3 "$REPORT" status --workspace "$WS" 2>&1)" || rc=$?
recent_sec="$(awk '/^## /{on=($0=="## Recent (last 24h)"); next} on' <<<"$out")"
if [ "$rc" = 0 ] && grep -q '^## Alerts' <<<"$out"; then
  pass "status runs with timed and untimed rows in Recent"
else
  fail "status runs with timed and untimed rows in Recent" "rc=$rc $(tail -1 <<<"$out")"
fi
if grep -q '^- ✓ \*\*T-20\*\*' <<<"$recent_sec" && grep -q '^- ⏸ \*\*T-21\*\*' <<<"$recent_sec"; then
  pass "a ticket started days ago that ended in the last 24h is Recent"
else
  fail "a ticket started days ago that ended in the last 24h is Recent" "$(grep -c 'T-2[01]' <<<"$recent_sec") of 2 rows"
fi
if grep -q 'T-22\|T-23' <<<"$recent_sec"; then
  fail "ended 2 days ago, or running again, is not Recent" "$(grep -o 'T-2[23]' <<<"$recent_sec" | tr '\n' ' ')"
else
  pass "ended 2 days ago, or running again, is not Recent"
fi
order="$(grep -o '\*\*T-2[0-9]\*\*' <<<"$recent_sec" | tr -d '*' | tr '\n' ' ')"
if [ "$order" = "T-21 T-20 T-25 T-24 " ]; then
  pass "Recent is newest first, a row with no end time last"
else
  fail "Recent is newest first, a row with no end time last" "$order"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
