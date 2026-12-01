#!/usr/bin/env bash
# test-planner-decisions-owner-display.sh — the owner display of the decision
# counts (planner-decisions-report, slice B6, design D8).
#
# Pinned here:
#   1. Under decisions-section-v1, the create-gate halt report (dispatch and
#      stop forms) has one `Decisions: …` line directly before its last line.
#   2. Without the marker the report and the describer block are byte for
#      byte what they were before this slice (the describer block was
#      captured on main into fixtures/decisions-owner-display/).
#   3. The describer's CREATE_GATE question carries the same counts sentence;
#      at three-digit counts in every status it stays within the describer's
#      600-character cut and Slack's 3,000-character section limit, and the
#      block parses with human-hold-parse.sh (parse_status ok).
#   4. A headless `--answers` run writes the same state-log lines over a
#      marked initiative as over its unmarked copy: the line is display only.
#
# The halt goldens of the two marked fixtures (create-decisions,
# create-decisions-stop) are checked by test-planner-stop-describe.sh.
#
# Run: bash ticket-planner/lib/tests/test-planner-decisions-owner-display.sh

set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
GOLD="${SCRIPT_DIR}/fixtures/decisions-owner-display"
HALT_GOLD="${SCRIPT_DIR}/fixtures/halt-goldens"
HOLD_PARSER="${LIB_DIR}/../../ticket-auto-pipeline/lib/human-hold-parse.sh"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="${WORK}/home"
mkdir -p "$HOME"
export CLAUDE_PLUGIN_ROOT
CLAUDE_PLUGIN_ROOT="$(cd "$LIB_DIR/.." && pwd)"

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-router.sh"
source "${LIB_DIR}/planner-stop-describe.sh"
source "${SCRIPT_DIR}/halt-fixtures.sh"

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
check() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "got [$2] want [$3]"; fi
}

INIT="INIT-1700000000-4242"
WANT_LINE="Decisions: 1 confirmed, 1 sourced, 2 defaulted, 1 assumed, 0 deferred, 1 open — bash lib/planner-decisions-report.sh ${INIT} --md"
STALE_SENTENCE=" The specs changed since the last draft readiness run, so it runs again first on resume."

# fresh <name> <fixture> [unmarked] — a scratch REPOS_ROOT holding the fixture;
# with `unmarked`, the decisions-section-v1 line is dropped from the log.
fresh() {
  local log
  export REPOS_ROOT="${WORK}/repos-$1"
  rm -rf "$REPOS_ROOT"
  mkdir -p "$REPOS_ROOT"
  halt_fixture_init "$2" "$INIT" >/dev/null
  if [ "${3:-}" = unmarked ]; then
    log=$(planner_state_log "$INIT")
    grep -v '|META|contract|start|decisions-section-v1$' "$log" >"${log}.tmp"
    mv "${log}.tmp" "$log"
  fi
}

describe_text() {
  planner_stop_describe_json "$INIT" | jq -r '.questions[0].text'
}

parses_ok() {
  local parsed
  parsed=$(bash "$HOLD_PARSER" --phase PLANNER --return-file "$1" 2>&1)
  [ "$(jq -r '.parse_status' <<<"$parsed" 2>/dev/null)" = "ok" ] &&
    [ "$(jq -r '.schema_version' <<<"$parsed")" = "2" ] &&
    [ "$(jq -r '.reason' <<<"$parsed")" = "CREATE_GATE" ]
}

echo "=== planner decisions owner display tests ==="

# ── 1. halt report line ───────────────────────────────────────────────────────

echo "--- create-gate halt report ---"

for fx in create-decisions create-decisions-stop; do
  fresh "$fx" "$fx"
  halt_fixture_run "$fx" "$INIT" "${WORK}/run"
  out="${WORK}/run/${fx}.out"
  check "${fx}: halts with rc 0" "$(cat "${WORK}/run/${fx}.rc")" "0"
  check "${fx}: one Decisions line" "$(grep -c '^Decisions: ' "$out")" "1"
  check "${fx}: the line names every status count and the report command" \
    "$(grep '^Decisions: ' "$out")" "$WANT_LINE"
  n=$(wc -l <"$out" | tr -d ' ')
  check "${fx}: the line sits directly before the last line" \
    "$(sed -n "$((n - 1))p" "$out")" "$WANT_LINE"
  check "${fx}: the last line is still the create command" \
    "$(tail -1 "$out")" "To create:  /ticket-planner resume ${INIT} --create"
done

# ── 2. unmarked: byte-identical ───────────────────────────────────────────────

echo "--- unmarked copy ---"

fresh unmarked-dispatch create-decisions unmarked
halt_fixture_run create-decisions "$INIT" "${WORK}/unm"
if cmp -s "${WORK}/unm/create-decisions.out" "${HALT_GOLD}/create-gate-dispatch.out" &&
  cmp -s "${WORK}/unm/create-decisions.rc" "${HALT_GOLD}/create-gate-dispatch.rc"; then
  pass "unmarked dispatch report matches the create-gate-dispatch golden"
else
  fail "unmarked dispatch report matches the create-gate-dispatch golden" \
    "$(diff "${HALT_GOLD}/create-gate-dispatch.out" "${WORK}/unm/create-decisions.out" | head -4)"
fi
planner_stop_describe "$INIT" | sed "s|${REPOS_ROOT}|<REPOS_ROOT>|g" >"${WORK}/unm.hold"
if cmp -s "${WORK}/unm.hold" "${GOLD}/create-gate-unmarked.hold"; then
  pass "unmarked describer block matches the block captured on main"
else
  fail "unmarked describer block matches the block captured on main" "$(diff "${GOLD}/create-gate-unmarked.hold" "${WORK}/unm.hold" | head -4)"
fi

fresh unmarked-stop create-decisions-stop unmarked
halt_fixture_run create-decisions-stop "$INIT" "${WORK}/unm"
if cmp -s "${WORK}/unm/create-decisions-stop.out" "${HALT_GOLD}/create-gate-stop.out"; then
  pass "unmarked stop report matches the create-gate-stop golden"
else
  fail "unmarked stop report matches the create-gate-stop golden" \
    "$(diff "${HALT_GOLD}/create-gate-stop.out" "${WORK}/unm/create-decisions-stop.out" | head -4)"
fi

fresh plain create-gate-dispatch
planner_stop_describe "$INIT" | sed "s|${REPOS_ROOT}|<REPOS_ROOT>|g" >"${WORK}/plain.hold"
if cmp -s "${WORK}/plain.hold" "${GOLD}/create-gate-unmarked.hold"; then
  pass "plain create-gate describer block unchanged"
else
  fail "plain create-gate describer block unchanged" "$(diff "${GOLD}/create-gate-unmarked.hold" "${WORK}/plain.hold" | head -4)"
fi

# ── 3. describer question ─────────────────────────────────────────────────────

echo "--- CREATE_GATE question ---"

fresh desc create-decisions
text=$(describe_text)
case "$text" in
*"Create the epic and its tickets in Linear? ${WANT_LINE}") pass "question ends with the counts sentence" ;;
*) fail "question ends with the counts sentence" "$text" ;;
esac
m=$(planner_stop_describe_json "$INIT")
check "still one approval question bound to flag:create, yes|no, default no" \
  "$(jq -r '.kind + " " + (.questions | length | tostring) + " " + .questions[0].id + " " + .questions[0].binding + " " + (.questions[0].options | join("|")) + " " + .questions[0].default' <<<"$m")" \
  "approval 1 create flag:create yes|no no"
planner_stop_describe "$INIT" >"${WORK}/desc.hold"
if parses_ok "${WORK}/desc.hold"; then
  pass "marked block parses as a valid v2 human-hold"
else
  fail "marked block parses as a valid v2 human-hold" "$(bash "$HOLD_PARSER" --phase PLANNER --return-file "${WORK}/desc.hold" 2>&1)"
fi

# Three-digit counts in every status: the row collector is replaced in a
# subshell by one that yields 999 rows per status.
big=$(
  source "${LIB_DIR}/planner-decisions-report.sh"
  _pdr_collect() {
    local st i
    for st in $PLANNER_DECISIONS_STATUSES; do
      for ((i = 1; i <= 999; i++)); do
        _PDR_ROWS+=("x:${st}${i}"$'\t'"parameter"$'\t'"${st}"$'\t'"-"$'\t'"-"$'\t'"l"$'\t'"v"$'\t'"f")
      done
    done
  }
  planner_stop_describe "$INIT" >"${WORK}/big.hold"
  planner_stop_describe_json "$INIT" | jq -r '.questions[0].text'
)
case "$big" in
*"Decisions: 999 confirmed, 999 sourced, 999 defaulted, 999 assumed, 999 deferred, 999 open — bash lib/planner-decisions-report.sh ${INIT} --md") pass "three-digit counts render in every status" ;;
*) fail "three-digit counts render in every status" "$big" ;;
esac
len=$((${#big} + ${#STALE_SENTENCE}))
if [ "$len" -le 600 ]; then
  pass "question with three-digit counts and the stale sentence fits the 600-character cut (${len})"
else
  fail "question fits the 600-character cut" "${len} characters"
fi
if [ "$len" -le 3000 ]; then
  pass "question stays under Slack's 3,000-character section limit"
else
  fail "question stays under Slack's 3,000-character section limit" "${len} characters"
fi
if parses_ok "${WORK}/big.hold"; then
  pass "three-digit block parses as a valid v2 human-hold"
else
  fail "three-digit block parses as a valid v2 human-hold" "$(bash "$HOLD_PARSER" --phase PLANNER --return-file "${WORK}/big.hold" 2>&1)"
fi

# ── 4. headless --answers ignores the line ────────────────────────────────────

echo "--- headless --answers ---"

jq -n --arg init "$INIT" '{schema_version: 1, round: 1,
  answers: [{id: "create", value: "yes", answered_by: "U123", role: "operator", ts: "2026-12-01T10:00:00Z"}]}' \
  >"${WORK}/answers.json"

# applied_lines <name> <unmarked?> — the state-log lines the intake appends,
# timestamps dropped, plus the intake's stdout and rc.
applied_lines() {
  local log before rc
  fresh "$1" create-decisions "${2:-}"
  log=$(planner_state_log "$INIT")
  before=$(wc -l <"$log" | tr -d ' ')
  rc=0
  bash "${LIB_DIR}/planner-answers.sh" "$INIT" "${WORK}/answers.json" >"${WORK}/$1.stdout" 2>"${WORK}/$1.stderr" || rc=$?
  echo "rc=${rc}"
  tail -n "+$((before + 1))" "$log" | cut -d'|' -f2-
  sed "s|${REPOS_ROOT}|<REPOS_ROOT>|g" "${WORK}/$1.stdout"
  cat "$(planner_initiative_dir "$INIT")/artifacts/answers/round-1.json"
}
applied_lines ans-marked >"${WORK}/ans-marked.txt"
applied_lines ans-unmarked unmarked >"${WORK}/ans-unmarked.txt"
if cmp -s "${WORK}/ans-marked.txt" "${WORK}/ans-unmarked.txt"; then
  pass "marked and unmarked initiatives get the same state-log lines from --answers"
else
  fail "marked and unmarked initiatives get the same state-log lines from --answers" \
    "$(diff "${WORK}/ans-unmarked.txt" "${WORK}/ans-marked.txt" | head -6)"
fi
check "the intake applied the create answer" "$(head -1 "${WORK}/ans-marked.txt")" "rc=0"
if grep -q '|META|create-authorized|done' "$(planner_state_log "$INIT")" ||
  grep -q '^META|create-authorized|' "${WORK}/ans-marked.txt"; then
  pass "create authorization recorded"
else
  fail "create authorization recorded" "$(cat "${WORK}/ans-marked.txt")"
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
