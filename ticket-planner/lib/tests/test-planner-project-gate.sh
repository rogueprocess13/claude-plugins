#!/usr/bin/env bash
# test-planner-project-gate.sh — Tests for Epic Gen's Linear-project gate (#256).
#
# An unset --project used to be indistinguishable from a deliberate one: no
# derivation, no confirmation, no log entry. Four initiatives and 24 child tickets
# went to Linear with project: null before a human noticed. These tests pin the
# three outcomes — stop on a single plausible candidate, proceed loudly on zero or
# several, proceed silently on an explicit opt-out — and that the gate never picks
# a project by itself.
#
# No network: planner_linear_list_team_projects is stubbed after sourcing.
#
# Run: bash ticket-planner/lib/tests/test-planner-project-gate.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-router.sh"
source "${LIB_DIR}/planner-project-gate.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT
REPOS_ROOT="$TMPDIR"

TEAM_ID="c33944ff-9aee-408e-b98e-00dbaa98ae02"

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

# The stub stands in for the one function that would reach the network. Defined
# after the source above, so it replaces the real implementation.
PROJECTS_JSON='[{"id":"p1","name":"Ledgerly"},{"id":"p2","name":"Atlas"}]'
planner_linear_list_team_projects() { echo "$PROJECTS_JSON"; }

# Seed an initiative with the artifacts the gate matches project names against.
seed() {
  local id="$1" affected="$2"
  planner_state_init "$id" "a billing idea" >/dev/null
  cat >"$(planner_initiative_dir "$id")/artifacts/appraisal.md" <<APPRAISAL
# Appraisal

## Summary
Some work.

## Affected Services
- ${affected} — where the change lands

## Type
feature
APPRAISAL
}

log_of() { cat "$(planner_state_log "$1")"; }

echo "=== planner project gate tests ==="

# ── Test 1: exactly one plausible candidate stops the phase ────────────────────

echo "--- Test 1: single candidate ---"

seed "INIT-ONE" "ledgerly-api"

if planner_project_gate_check "INIT-ONE" "$TEAM_ID" 2>/dev/null; then
  fail "a single matching project stops Epic Gen" "the gate allowed the run"
else
  pass "a single matching project stops Epic Gen"
fi

if log_of INIT-ONE | grep -q '|META|project-gate|warn|.*Ledgerly'; then
  pass "the stop is recorded in the state log, naming the candidate"
else
  fail "stop names the candidate in the log" "$(log_of INIT-ONE | grep 'project' || echo 'no project entry')"
fi

# The stop is the gate's answer, the same on every try: it is not a failed
# attempt of the phase and takes nothing from the retry budget.
if ! log_of INIT-ONE | grep -q '|EpicGen|[^|]*|fail|' && [ "$(planner_phase_fail_count INIT-ONE EpicGen)" = 0 ]; then
  pass "the stop is not a failed Epic Gen attempt"
else
  fail "the stop is not a failed Epic Gen attempt" "$(log_of INIT-ONE | grep '|EpicGen|')"
fi

err=$(planner_project_gate_check "INIT-ONE" "$TEAM_ID" 2>&1 || true)
if grep -q -- "--project 'Ledgerly'" <<<"$err" && grep -q -- "--no-project" <<<"$err"; then
  pass "the refusal names both the confirm and the opt-out command"
else
  fail "refusal names both commands" "$err"
fi

# The whole point: a candidate is offered, never applied. Nothing may write the
# project config on the operator's behalf.
if [ -z "$(planner_config_get INIT-ONE linear-project)" ]; then
  pass "the candidate is never auto-applied as configuration"
else
  fail "candidate is not auto-applied" "linear-project was set to '$(planner_config_get INIT-ONE linear-project)'"
fi

# ── Test 1b: the dispatch loop halts on the stop, and only while it stands ─────

echo "--- Test 1b: the post-agent gate ---"

SD_ONE=$(planner_initiative_dir INIT-ONE)
held=$(planner_project_gate_held INIT-ONE) && held_rc=0 || held_rc=$?
if [ "$held_rc" = 0 ] && [ "$held" = "Ledgerly" ]; then
  pass "the gate reads its stop back, with the candidate"
else
  fail "the gate reads its stop back, with the candidate" "rc=$held_rc '$held'"
fi

out=$(planner_dispatch_gate post INIT-ONE EpicGen "$SD_ONE") && rc=0 || rc=$?
if [ "$rc" = 3 ] && grep -q -- "--project 'Ledgerly'" <<<"$out" && grep -q -- "--no-project" <<<"$out" &&
  grep -q "project gate" <<<"$out"; then
  pass "the post-agent gate halts with rc 3 and both commands"
else
  fail "the post-agent gate halts with rc 3 and both commands" "rc=$rc $out"
fi

out=$(planner_dispatch_gate post INIT-ONE TicketGen "$SD_ONE") && rc=0 || rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && pass "the post-agent gate of another phase does not halt" ||
  fail "the post-agent gate of another phase does not halt" "rc=$rc $out"

# A later pass of the gate (the team's projects changed) ends the stop.
PROJECTS_JSON='[{"id":"p2","name":"Atlas"}]'
planner_project_gate_check "INIT-ONE" "$TEAM_ID" 2>/dev/null
PROJECTS_JSON='[{"id":"p1","name":"Ledgerly"},{"id":"p2","name":"Atlas"}]'
out=$(planner_dispatch_gate post INIT-ONE EpicGen "$SD_ONE") && rc=0 || rc=$?
[ "$rc" = 0 ] && pass "a later gate pass ends the stop" || fail "a later gate pass ends the stop" "rc=$rc $out"

for answer in "linear-project Ledgerly" "no-project true"; do
  seed "INIT-ANS${answer%% *}" "ledgerly-api"
  id="INIT-ANS${answer%% *}"
  planner_project_gate_check "$id" "$TEAM_ID" 2>/dev/null || true
  # shellcheck disable=SC2086
  planner_config_set "$id" $answer
  out=$(planner_dispatch_gate post "$id" EpicGen "$(planner_initiative_dir "$id")") && rc=0 || rc=$?
  if [ "$rc" = 0 ] && ! planner_project_gate_held "$id" >/dev/null; then
    pass "the stop ends once ${answer%% *} is set"
  else
    fail "the stop ends once ${answer%% *} is set" "rc=$rc $out"
  fi
done

# ── Test 2: zero or several candidates proceed, but visibly ────────────────────

echo "--- Test 2: zero or several candidates ---"

seed "INIT-NONE" "billing-service"

if planner_project_gate_check "INIT-NONE" "$TEAM_ID" 2>/dev/null; then
  pass "no matching project proceeds with no project"
else
  fail "no match proceeds" "the gate stopped the run"
fi

if log_of INIT-NONE | grep -q '|EpicGen|project|skip|no project configured — 2 project(s) on team, 0 matched'; then
  pass "the omission is recorded as a skip entry naming the counts"
else
  fail "skip entry naming counts" "$(log_of INIT-NONE | grep '|EpicGen|' || echo 'no EpicGen entry')"
fi

if log_of INIT-NONE | grep -q 'pass --project or --no-project'; then
  pass "the skip entry says how to silence it"
else
  fail "skip entry names the flags" "$(log_of INIT-NONE | grep '|EpicGen|' || echo 'none')"
fi

seed "INIT-MANY" "ledgerly-api and atlas-gateway"

if planner_project_gate_check "INIT-MANY" "$TEAM_ID" 2>/dev/null; then
  pass "several matching projects proceed rather than guessing between them"
else
  fail "several matches proceed" "the gate stopped the run"
fi

if log_of INIT-MANY | grep -q '|EpicGen|project|skip|no project configured — 2 project(s) on team, 2 matched'; then
  pass "an ambiguous match is recorded with its candidate count"
else
  fail "ambiguous match recorded" "$(log_of INIT-MANY | grep '|EpicGen|' || echo 'no EpicGen entry')"
fi

# ── Test 3: the explicit opt-out is silent ─────────────────────────────────────

echo "--- Test 3: --no-project ---"

seed "INIT-OPTOUT" "ledgerly-api"
planner_config_set INIT-OPTOUT "no-project" "true"

if planner_project_gate_check "INIT-OPTOUT" "$TEAM_ID" 2>/dev/null; then
  pass "--no-project proceeds even with an exact-name candidate present"
else
  fail "--no-project proceeds" "the gate stopped the run"
fi

if ! log_of INIT-OPTOUT | grep -q '|EpicGen|project|'; then
  pass "--no-project writes no project entry at all — the decision is already made"
else
  fail "--no-project is silent" "$(log_of INIT-OPTOUT | grep '|EpicGen|')"
fi

# ── Test 4: a configured project bypasses the gate entirely ────────────────────

echo "--- Test 4: --project set ---"

seed "INIT-SET" "ledgerly-api"
planner_config_set INIT-SET "linear-project" "Atlas"

if planner_project_gate_check "INIT-SET" "$TEAM_ID" 2>/dev/null; then
  pass "a configured project passes the gate untouched"
else
  fail "configured project passes" "the gate stopped the run"
fi

if ! log_of INIT-SET | grep -q '|EpicGen|project|'; then
  pass "a configured project produces no gate entry"
else
  fail "configured project is silent" "$(log_of INIT-SET | grep '|EpicGen|')"
fi

# ── Test 5: the match text is the idea and Affected Services, not everything ───
#
# Matching whole artifacts would turn any passing mention of a project name — a
# prior-art reference, a risk note — into a stop.

echo "--- Test 5: match text scope ---"

seed "INIT-SCOPE" "billing-service"
cat >"$(planner_initiative_dir INIT-SCOPE)/artifacts/proposal.md" <<'PROPOSAL'
# Proposal

## Summary
Unrelated prose that mentions Ledgerly only as prior art.

- **Affected Services** — billing-service, invoicing
- **Strategy** — Balanced
PROPOSAL

text=$(planner_project_match_text INIT-SCOPE)
if grep -q "billing-service" <<<"$text" && ! grep -q "prior art" <<<"$text"; then
  pass "match text carries Affected Services and excludes unrelated prose"
else
  fail "match text scope" "$text"
fi

if planner_project_gate_check "INIT-SCOPE" "$TEAM_ID" 2>/dev/null; then
  pass "a project named only in unrelated prose does not stop the run"
else
  fail "unrelated mention does not stop" "the gate stopped the run"
fi

# ── Test 5b: a sealed verbatim brief is not match text ─────────────────────────
#
# grill-me-verbatim-brief: plan mode replaces idea.txt with the whole brief when
# the intent carried one. The gate must keep matching the Objective (the state
# log's idea line), so a project named in passing in the brief does not stop
# the run. A raw-idea run (no intent) still matches idea.txt.

echo "--- Test 5b: sealed brief excluded from match text ---"

seed "INIT-BRIEF" "billing-service"
sd_brief=$(planner_initiative_dir INIT-BRIEF)
printf '# Billing\n\nWe looked at Ledgerly once, years ago.\n' >"${sd_brief}/artifacts/idea.txt"
cat >"${sd_brief}/artifacts/intent.md" <<'INTENT'
# Validated Business Intent

## Objective

a billing idea

## Original Brief

_The input exactly as assessed._

> # Billing
>
> We looked at Ledgerly once, years ago.

## Intent Seal

**Content-Hash:** sha256:0000000000000000000000000000000000000000000000000000000000000000
INTENT

text=$(planner_project_match_text INIT-BRIEF)
if grep -q "a billing idea" <<<"$text" && ! grep -q "Ledgerly" <<<"$text"; then
  pass "with a sealed brief the match text uses the Objective, not idea.txt"
else
  fail "sealed brief excluded from match text" "$text"
fi

if planner_project_gate_check "INIT-BRIEF" "$TEAM_ID" 2>/dev/null; then
  pass "a project named only in the sealed brief does not stop the run"
else
  fail "brief mention does not stop" "the gate stopped the run"
fi

seed "INIT-RAW" "billing-service"
printf 'Build it on Ledgerly\n' >"$(planner_initiative_dir INIT-RAW)/artifacts/idea.txt"
if planner_project_match_text INIT-RAW | grep -q "Ledgerly"; then
  pass "raw-idea run (no intent) still matches idea.txt"
else
  fail "raw-idea run still matches idea.txt" "$(planner_project_match_text INIT-RAW)"
fi

# ── Test 6: an unlistable project set never blocks creation ────────────────────
#
# The gate is a safety net, not a dependency. A failed listing degrades to the
# old behaviour — with a log entry, which is the part that was missing.

echo "--- Test 6: listing failure ---"

seed "INIT-APIFAIL" "ledgerly-api"
planner_linear_list_team_projects() { return 1; }

if planner_project_gate_check "INIT-APIFAIL" "$TEAM_ID" 2>/dev/null; then
  pass "a failed project listing proceeds rather than blocking the epic"
else
  fail "listing failure proceeds" "the gate stopped the run"
fi

if log_of INIT-APIFAIL | grep -q '|EpicGen|project|skip|.*could not be listed'; then
  pass "the failed listing is recorded"
else
  fail "failed listing recorded" "$(log_of INIT-APIFAIL | grep '|EpicGen|' || echo 'none')"
fi

planner_linear_list_team_projects() { echo "$PROJECTS_JSON"; }

echo ""
echo "=== planner project gate: ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
