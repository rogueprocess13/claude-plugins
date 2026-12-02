#!/usr/bin/env bash
# test-inspect-verifiers.sh — unit tests for lib/inspect-verifiers.sh
# Usage: bash test-inspect-verifiers.sh
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
IV="$LIB_DIR/inspect-verifiers.sh"

source "$IV"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  set +e
  "$@"
  local rc=$?
  set -e
  if [ $rc -eq 0 ]; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name  (exit $rc)"
    ((FAIL++)) || true
  fi
}

# ── Tests ──────────────────────────────────────────────────────────────────────

test_clean_verifiers_pass() {
  local result
  result=$(inspect_verifiers '[
    {"verifier":"unit_tests","verdict":"PASS","score":1.0,"criteria_met":5,"criteria_total":5,"attempt":1,"phase":"IMPLEMENT"},
    {"verifier":"gate_check","verdict":"PASS","score":1.0,"criteria_met":1,"criteria_total":1,"attempt":1,"phase":"IMPLEMENT"}
  ]' "false" "IMPLEMENT")
  local verdict signals
  verdict=$(echo "$result" | jq -r '.verdict')
  signals=$(echo "$result" | jq -r '.signals')
  [ "$verdict" = "PASS" ] && [ "$signals" = "0" ]
}

test_flaky_tests_detected() {
  # #914: flaky means the same verifier both FAILed and PASSed in one phase.
  local result
  result=$(inspect_verifiers '[
    {"verifier":"unit_tests","verdict":"FAIL","score":0.6,"criteria_met":3,"criteria_total":5,"attempt":1,"phase":"IMPLEMENT"},
    {"verifier":"unit_tests","verdict":"PASS","score":1.0,"criteria_met":5,"criteria_total":5,"attempt":2,"phase":"IMPLEMENT"}
  ]' "false" "IMPLEMENT")
  local verdict patterns
  verdict=$(echo "$result" | jq -r '.verdict')
  patterns=$(echo "$result" | jq -r '.patterns | [.[].pattern] | join(",")')
  [ "$verdict" = "WARN" ] && [ "$patterns" = "flaky_tests" ]
}

# #914: a PASS from one verifier and a FAIL from another is not a flaky
# test; it is reported as verdict_disagreement.
test_flaky_tests_not_for_different_verifiers() {
  local result patterns
  result=$(inspect_verifiers '[
    {"verifier":"unit_tests","verdict":"PASS","score":1.0,"criteria_met":5,"criteria_total":5,"attempt":1,"phase":"IMPLEMENT"},
    {"verifier":"playwright_uat","verdict":"FAIL","score":0.4,"criteria_met":2,"criteria_total":5,"attempt":1,"phase":"VERIFY"}
  ]' "false" "VERIFY")
  patterns=$(echo "$result" | jq -r '.patterns | [.[].pattern] | join(",")')
  [ "$patterns" = "verdict_disagreement" ]
}

# #914: the same verifier FAIL in one phase and PASS in another is not
# flaky within a phase either.
test_flaky_tests_not_across_phases() {
  local result patterns
  result=$(inspect_verifiers '[
    {"verifier":"unit_tests","verdict":"FAIL","score":0.6,"criteria_met":3,"criteria_total":5,"attempt":1,"phase":"IMPLEMENT"},
    {"verifier":"unit_tests","verdict":"PASS","score":1.0,"criteria_met":5,"criteria_total":5,"attempt":1,"phase":"VERIFY"}
  ]' "false" "VERIFY")
  patterns=$(echo "$result" | jq -r '.patterns | [.[].pattern] | join(",")')
  [ "$patterns" = "verdict_disagreement" ]
}

# #914: a clean run whose evidence text mentions attempts and retries gets
# no WARN.
test_no_warn_for_clean_run_mentioning_attempts() {
  local result
  result=$(inspect_verifiers '[
    {"verifier":"unit_tests","verdict":"PASS","score":1.0,"criteria_met":5,"criteria_total":5,"attempt":1,"phase":"IMPLEMENT","detail":"attempt 1 of 3; no retry needed, not flaky"},
    {"verifier":"playwright_uat","verdict":"PASS","score":1.0,"criteria_met":4,"criteria_total":4,"attempt":1,"phase":"VERIFY","detail":"retry budget unused (attempt 1)"}
  ]' "false" "VERIFY")
  jq -e '.verdict == "PASS" and .signals == 0 and .patterns == []' <<<"$result" >/dev/null
}

test_incomplete_implementation_detected() {
  local result
  result=$(inspect_verifiers '[
    {"verifier":"unit_tests","verdict":"PASS","score":1.0,"criteria_met":5,"criteria_total":5,"attempt":1,"phase":"IMPLEMENT"}
  ]' "true" "IMPLEMENT")
  local verdict patterns
  verdict=$(echo "$result" | jq -r '.verdict')
  patterns=$(echo "$result" | jq -r '.patterns | [.[].pattern] | join(",")')
  [ "$verdict" = "WARN" ] && grep -q "incomplete_implementation" <<<"$patterns"
}

# #418: RETURN_INCOMPLETE is an IMPLEMENT signal — never fires for later phases
test_incomplete_implementation_not_for_verify_or_pr_review() {
  local vr='[{"verifier":"playwright_uat","verdict":"PASS","score":1.0,"criteria_met":5,"criteria_total":5,"attempt":1,"phase":"VERIFY"}]'
  local p
  for p in VERIFY PR-REVIEW; do
    inspect_verifiers "$vr" "true" "$p" | jq -e '[.patterns[].pattern] | index("incomplete_implementation") == null' >/dev/null || return 1
  done
}

test_trivial_pass_detected() {
  local result
  result=$(inspect_verifiers '[
    {"verifier":"playwright_uat","verdict":"PASS","score":1.0,"criteria_met":1,"criteria_total":1,"attempt":1,"phase":"VERIFY"}
  ]' "false" "VERIFY")
  local patterns
  patterns=$(echo "$result" | jq -r '.patterns | [.[].pattern] | join(",")')
  grep -q "trivial_pass" <<<"$patterns"
}

test_trivial_pass_excludes_gates() {
  local result
  result=$(inspect_verifiers '[
    {"verifier":"gate_check","verdict":"PASS","score":1.0,"criteria_met":1,"criteria_total":1,"attempt":1,"phase":"GATE"},
    {"verifier":"return_completeness","verdict":"PASS","score":1.0,"criteria_met":1,"criteria_total":1,"attempt":1,"phase":"IMPLEMENT"}
  ]' "false" "IMPLEMENT")
  local verdict
  verdict=$(echo "$result" | jq -r '.verdict')
  [ "$verdict" = "PASS" ]
}

test_empty_input_returns_warn() {
  local result verdict
  result=$(inspect_verifiers "[]" "false" "IMPLEMENT")
  verdict=$(echo "$result" | jq -r '.verdict')
  [ "$verdict" = "WARN" ]
}

test_unparseable_json_returns_warn() {
  local result verdict
  result=$(inspect_verifiers "not json" "false" "IMPLEMENT")
  verdict=$(echo "$result" | jq -r '.verdict')
  [ "$verdict" = "WARN" ]
}

test_missing_requirement_detected() {
  local result
  result=$(inspect_verifiers '[
    {"verifier":"pr_review","verdict":"PASS","score":1.0,"criteria_met":3,"criteria_total":3,"attempt":1,"phase":"PR-REVIEW"},
    {"verifier":"critique","verdict":"WARN","score":0.7,"criteria_met":2,"criteria_total":3,"attempt":1,"phase":"APPRAISE"}
  ]' "false" "PR-REVIEW")
  local patterns
  patterns=$(echo "$result" | jq -r '.patterns | [.[].pattern] | join(",")')
  grep -q "missing_requirement" <<<"$patterns"
}

test_validate_corrects_mismatched_verdict() {
  local agent_json inspect_json result
  agent_json='{"verdict":"PASS","signals":0,"detail":"All good","verifiers_consulted":["unit_tests"],"patterns":[]}'
  inspect_json='{"verdict":"WARN","signals":2,"detail":"2 patterns detected","patterns":[{"pattern":"flaky_tests","severity":"warn","evidence":"x"}]}'
  result=$(validate_phase_inspector "$agent_json" "$inspect_json" "IMPLEMENT")
  local verdict overridden
  verdict=$(echo "$result" | jq -r '.verdict')
  overridden=$(echo "$result" | jq -r '.agent_overridden // false')
  [ "$verdict" = "WARN" ] && [ "$overridden" = "true" ]
}

test_validate_preserves_matching_verdict() {
  local agent_json inspect_json result
  agent_json='{"verdict":"PASS","signals":0,"detail":"All clean","verifiers_consulted":["unit_tests"],"patterns":[]}'
  inspect_json='{"verdict":"PASS","signals":0,"detail":"All verifiers clean","patterns":[]}'
  result=$(validate_phase_inspector "$agent_json" "$inspect_json" "IMPLEMENT")
  local verdict validated
  verdict=$(echo "$result" | jq -r '.verdict')
  validated=$(echo "$result" | jq -r '.bash_validated // false')
  [ "$verdict" = "PASS" ] && [ "$validated" = "true" ]
}

test_validate_type_mismatch_is_override() {
  local result
  result=$(validate_phase_inspector '{"verdict":"WARN","signals":"2","detail":"s"}' \
    '{"verdict":"WARN","signals":2,"detail":"d","patterns":[]}' "IMPLEMENT")
  jq -e '.agent_overridden == true and .signals == 2 and .agent_claim.signals == "2"' <<<"$result" >/dev/null
}

test_validate_non_numeric_signals_still_overrides() {
  local result
  result=$(validate_phase_inspector '{"verdict":"PASS","signals":"abc","detail":"x","verifiers_consulted":"nope"}' \
    '{"verdict":"WARN","signals":1,"detail":"d","patterns":[]}' "IMPLEMENT")
  jq -e '.agent_overridden == true and .verdict == "WARN" and .verifiers_consulted == []' <<<"$result" >/dev/null
}

test_validate_unparseable_phase_is_escaped() {
  local result
  result=$(validate_phase_inspector 'not json' 'also not json' 'X"Y')
  jq -e '.phase == "X\"Y" and .verdict == "WARN"' <<<"$result" >/dev/null
}

# ── Run ─────────────────────────────────────────────────────────────────────────

echo "=== test-inspect-verifiers.sh ==="
echo ""

_run "clean verifiers produce PASS" test_clean_verifiers_pass
_run "flaky_tests pattern detected" test_flaky_tests_detected
_run "#914 flaky_tests not raised for two different verifiers" test_flaky_tests_not_for_different_verifiers
_run "#914 flaky_tests not raised across phases" test_flaky_tests_not_across_phases
_run "#914 no WARN for a clean run that mentions attempts" test_no_warn_for_clean_run_mentioning_attempts
_run "incomplete_implementation detected" test_incomplete_implementation_detected
_run "#418 incomplete_implementation not raised for VERIFY/PR-REVIEW" test_incomplete_implementation_not_for_verify_or_pr_review
_run "trivial_pass detected for single-criterion" test_trivial_pass_detected
_run "trivial_pass excludes gate verifiers" test_trivial_pass_excludes_gates
_run "empty input returns WARN" test_empty_input_returns_warn
_run "unparseable JSON returns WARN" test_unparseable_json_returns_warn
_run "missing_requirement detected" test_missing_requirement_detected
_run "validate corrects mismatched verdict" test_validate_corrects_mismatched_verdict
_run "validate preserves matching verdict" test_validate_preserves_matching_verdict
_run "validate treats a signals type mismatch as override" test_validate_type_mismatch_is_override
_run "validate overrides with non-numeric agent signals" test_validate_non_numeric_signals_still_overrides
_run "validate escapes phase in the unparseable fallback" test_validate_unparseable_phase_is_escaped

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ] || exit 1
