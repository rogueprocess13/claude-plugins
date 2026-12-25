#!/usr/bin/env bash
# test-verifier-result.sh — unit tests for lib/verifier-result.sh
# Usage: bash test-verifier-result.sh [test_name_filter]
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

# ── Setup / teardown ───────────────────────────────────────────────────────────

_ws=""
_log=""

_setup() {
  _ws=$(mktemp -d)
  _log="${_ws}/pipeline.log"
  LOG_FILE="$_log"
  export LOG_FILE
}

_teardown() {
  rm -rf "$_ws" 2>/dev/null || true
  LOG_FILE=""
}

# Source the library once
# shellcheck source=../verifier-result.sh
source "$LIB_DIR/verifier-result.sh"

# ── Helper: count lines and extract last line's MSG ────────────────────────────

_last_msg() {
  # Join fields 5+ with awk (never cut -f5 — JSON contains pipes)
  awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}' "$_log" | tail -1
}

_last_json_field() {
  local field="$1"
  _last_msg | jq -r ".${field}" 2>/dev/null || echo "PARSE_ERROR"
}

# ── Basic write ────────────────────────────────────────────────────────────────

test_basic_pass() {
  _setup
  write_verifier_result verifier=unit_tests verdict=PASS criteria_met=5 criteria_total=5 attempt=1 phase=IMPLEMENT
  [ -f "$_log" ] || {
    _teardown
    return 1
  }
  local verdict
  verdict=$(_last_json_field "verdict")
  [ "$verdict" = "PASS" ] || {
    _teardown
    return 1
  }
  _teardown
}

test_score_pass_is_one() {
  _setup
  write_verifier_result verifier=uat verdict=PASS criteria_met=3 criteria_total=3 phase=VERIFY
  local score
  score=$(_last_json_field "score")
  [ "$score" = "1.0" ] || {
    _teardown
    return 1
  }
  _teardown
}

test_score_fail_ratio() {
  _setup
  write_verifier_result verifier=unit_tests verdict=FAIL criteria_met=3 criteria_total=8 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  # 3/8 = 0.375
  [ "$score" = "0.375" ] || {
    _teardown
    return 1
  }
  _teardown
}

test_score_fail_zero_criteria() {
  _setup
  write_verifier_result verifier=unit_tests verdict=FAIL criteria_met=0 criteria_total=0 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  [ "$score" = "0.0" ] || {
    _teardown
    return 1
  }
  _teardown
}

test_score_warn_is_07() {
  _setup
  write_verifier_result verifier=pr_review verdict=WARN criteria_met=2 criteria_total=5 phase=PR-REVIEW
  local score
  score=$(_last_json_field "score")
  [ "$score" = "0.7" ] || {
    _teardown
    return 1
  }
  _teardown
}

test_score_block_is_zero() {
  _setup
  write_verifier_result verifier=pr_review verdict=BLOCK criteria_met=0 criteria_total=5 phase=PR-REVIEW
  local score
  score=$(_last_json_field "score")
  [ "$score" = "0.0" ] || {
    _teardown
    return 1
  }
  _teardown
}

# ── Outcome-based scoring ──────────────────────────────────────────────────────

test_outcome_smooth() {
  _setup
  write_verifier_result verifier=implement_tests verdict=FAIL outcome=Smooth phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  [ "$score" = "0.90" ] || {
    _teardown
    return 1
  }
  _teardown
}

test_outcome_rough_with_corrections() {
  _setup
  write_verifier_result verifier=implement_tests verdict=FAIL outcome=Rough corrections=2 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  # 0.65 - 0.10 = 0.55
  [ "$score" = "0.55" ] || {
    _teardown
    return 1
  }
  _teardown
}

test_outcome_hard_floor() {
  _setup
  write_verifier_result verifier=implement_tests verdict=FAIL outcome=Hard corrections=10 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  # 0.40 - 0.50 = -0.10 → floor 0.10
  [ "$score" = "0.10" ] || {
    _teardown
    return 1
  }
  _teardown
}

# ── Embedded pipe in MSG (round-trip test via trajectory-style awk join) ───────

test_embedded_pipe_in_json() {
  _setup
  # Write a verifier-result with a pipe character in the verifier name
  write_verifier_result verifier="unit_tests" verdict=PASS criteria_met=5 criteria_total=5 phase=IMPLEMENT
  # Now write a raw META line with a pipe in the JSON and verify awk join recovers it
  echo "2026-08-08T10:00:00Z|META|verifier-result|info|{\"verifier\":\"test|pipe\",\"verdict\":\"PASS\",\"score\":1.0}" >>"$_log"
  # Read back with awk join (fields 5+)
  local recovered
  recovered=$(awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}' "$_log" | tail -1)
  # The recovered JSON should contain the full "test|pipe" string
  grep -q 'test|pipe' <<<"$recovered" || {
    _teardown
    return 1
  }
  # And it should parse with jq
  echo "$recovered" | jq -e . >/dev/null 2>&1 || {
    _teardown
    return 1
  }
  _teardown
}

# ── Quote/backslash-safe JSON construction (jq --arg binding) ──────────────────

test_quote_in_verifier_name() {
  _setup
  write_verifier_result verifier='weird "quoted" verifier' verdict=PASS phase=IMPLEMENT
  local json
  json=$(_last_msg)
  echo "$json" | jq -e . >/dev/null 2>&1 || {
    echo "quote-bearing verifier name produced invalid JSON: $json" >&2
    _teardown
    return 1
  }
  local verifier
  verifier=$(echo "$json" | jq -r '.verifier')
  [ "$verifier" = 'weird "quoted" verifier' ] || {
    echo "expected verifier field to round-trip, got: $verifier" >&2
    _teardown
    return 1
  }
  _teardown
}

test_backslash_in_phase() {
  _setup
  write_verifier_result verifier=test verdict=PASS phase='IMPLEMENT\WEIRD'
  local json
  json=$(_last_msg)
  echo "$json" | jq -e . >/dev/null 2>&1 || {
    echo "backslash-bearing phase produced invalid JSON: $json" >&2
    _teardown
    return 1
  }
  local phase
  phase=$(echo "$json" | jq -r '.phase')
  [ "$phase" = 'IMPLEMENT\WEIRD' ] || {
    echo "expected phase field to round-trip, got: $phase" >&2
    _teardown
    return 1
  }
  _teardown
}

# ── Skip-on-failure ────────────────────────────────────────────────────────────

test_skip_missing_verifier() {
  _setup
  write_verifier_result verifier="" verdict=PASS phase=IMPLEMENT 2>/dev/null
  local rc=$?
  [ "$rc" -eq 0 ] || {
    _teardown
    return 1
  }
  # No log line should have been written
  [ ! -f "$_log" ] || [ "$(wc -l <"$_log")" -eq 0 ] || {
    _teardown
    return 1
  }
  _teardown
}

test_skip_invalid_verdict() {
  _setup
  write_verifier_result verifier=test verdict=INVALID phase=IMPLEMENT 2>/dev/null
  local rc=$?
  [ "$rc" -eq 0 ] || {
    _teardown
    return 1
  }
  [ ! -f "$_log" ] || [ "$(wc -l <"$_log")" -eq 0 ] || {
    _teardown
    return 1
  }
  _teardown
}

test_skip_missing_verdict() {
  _setup
  write_verifier_result verifier=test verdict="" phase=IMPLEMENT 2>/dev/null
  local rc=$?
  [ "$rc" -eq 0 ] || {
    _teardown
    return 1
  }
  _teardown
}

test_skip_no_log_file() {
  _setup
  LOG_FILE=""
  write_verifier_result verifier=test verdict=PASS 2>/dev/null
  local rc=$?
  [ "$rc" -eq 0 ] || {
    _teardown
    return 1
  }
  _teardown
}

# ── Non-integer fallback ───────────────────────────────────────────────────────

test_non_integer_criteria_fallback() {
  _setup
  write_verifier_result verifier=test verdict=FAIL criteria_met=abc criteria_total=xyz phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  # criteria_total=0 default → score 0.0
  [ "$score" = "0.0" ] || {
    _teardown
    return 1
  }
  _teardown
}

# ── JSON validity ──────────────────────────────────────────────────────────────

test_json_validity() {
  _setup
  write_verifier_result verifier=gate_check verdict=PASS criteria_met=1 criteria_total=1 attempt=1 phase=GATE
  local json
  json=$(_last_msg)
  echo "$json" | jq -e . >/dev/null 2>&1 || {
    _teardown
    return 1
  }
  # Verify all fields present
  [ "$(echo "$json" | jq -r '.verifier')" = "gate_check" ] || {
    _teardown
    return 1
  }
  [ "$(echo "$json" | jq -r '.verdict')" = "PASS" ] || {
    _teardown
    return 1
  }
  [ "$(echo "$json" | jq -r '.criteria_met')" = "1" ] || {
    _teardown
    return 1
  }
  [ "$(echo "$json" | jq -r '.criteria_total')" = "1" ] || {
    _teardown
    return 1
  }
  [ "$(echo "$json" | jq -r '.attempt')" = "1" ] || {
    _teardown
    return 1
  }
  [ "$(echo "$json" | jq -r '.phase')" = "GATE" ] || {
    _teardown
    return 1
  }
  _teardown
}

# ── set -e exit-code parity ────────────────────────────────────────────────────

test_set_e_exit_code_parity() {
  _setup
  # Simulate set -e context: write_verifier_result should never cause non-zero exit
  (
    set -e
    write_verifier_result verifier=test verdict=PASS phase=TEST 2>/dev/null
    # If we reach here, set -e didn't trip
    true
  )
  local rc=$?
  [ "$rc" -eq 0 ] || {
    _teardown
    return 1
  }
  _teardown
}

# ── T5: Score clamping when criteria_met > criteria_total ────────────────────────

test_score_clamped_above_one() {
  _setup
  write_verifier_result verifier=test verdict=FAIL criteria_met=5 criteria_total=3 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  # 5/3 = 1.667 would be > 1.0, must be clamped to 1.0
  [ "$score" = "1.0" ] || {
    echo "expected clamped score 1.0, got $score" >&2
    _teardown
    return 1
  }
  _teardown
}

test_score_clamped_below_zero() {
  _setup
  write_verifier_result verifier=test verdict=FAIL criteria_met=-5 criteria_total=3 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  # Negative criteria_met would produce score < 0, must be clamped to 0.0
  # (criteria_met=-5 is non-integer so fallback to 0 → 0/3 = 0.0; this tests
  # that even if awk produces negative, it's clamped)
  case "$score" in
  0.0 | 0.000) ;;
  *)
    echo "expected clamped score 0.0, got $score" >&2
    _teardown
    return 1
    ;;
  esac
  _teardown
}

# ── F8: Clamped score on PASS with default criteria ──────────────────────────────

test_pass_score_clamped() {
  _setup
  write_verifier_result verifier=test verdict=PASS criteria_met=0 criteria_total=1 phase=GATE
  local score
  score=$(_last_json_field "score")
  # PASS always scores 1.0 regardless of criteria
  [ "$score" = "1.0" ] || {
    echo "expected 1.0, got $score" >&2
    _teardown
    return 1
  }
  _teardown
}

# ── T3: LOG_FILE write-failure is fail-open ──────────────────────────────────────

test_write_failure_fail_open() {
  _setup
  # Make LOG_FILE directory unwritable
  chmod 500 "$_ws"
  write_verifier_result verifier=test verdict=PASS phase=IMPLEMENT 2>/dev/null
  local rc=$?
  chmod 755 "$_ws" 2>/dev/null || true
  [ "$rc" -eq 0 ] || {
    echo "write_verifier_result should return 0 even on write failure, got $rc" >&2
    _teardown
    return 1
  }
  _teardown
}

# ── F4: Guarded log append — write_verifier_result survives disk-full scenario ──

test_fail_open_guarded_append() {
  _setup
  # Simulate unwritable LOG_FILE by setting it to a directory
  LOG_FILE="$_ws"
  write_verifier_result verifier=test verdict=PASS phase=IMPLEMENT 2>/dev/null
  local rc=$?
  [ "$rc" -eq 0 ] || {
    echo "write_verifier_result should return 0 when LOG_FILE is a directory, got $rc" >&2
    _teardown
    return 1
  }
  _teardown
}

# ── F8: Score never exceeds 1.0 when computed from ratio ────────────────────────

test_score_never_above_one() {
  _setup
  write_verifier_result verifier=test verdict=FAIL criteria_met=10 criteria_total=3 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  # 10/3 = 3.333 → must be clamped to 1.0
  [ "$score" = "1.0" ] || {
    echo "F8: score $score exceeds 1.0 (should be clamped)" >&2
    _teardown
    return 1
  }
  _teardown
}

test_fail_zero_total_div_by_zero() {
  _setup
  # criteria_total=0 with FAIL verdict — score should be 0.0
  write_verifier_result verifier=test verdict=FAIL criteria_met=0 criteria_total=0 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  [ "$score" = "0.0" ] || {
    echo "expected 0.0, got $score" >&2
    _teardown
    return 1
  }
  _teardown
}

# ── F9: Confidence score parity — same inputs, same output ──────────────────────
# (confidence.sh is sourced by verifier-result.sh via F9 extraction)

test_confidence_parity_smooth() {
  _setup
  write_verifier_result verifier=test verdict=FAIL outcome=Smooth corrections=0 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  [ "$score" = "0.90" ] || {
    echo "expected 0.90, got $score" >&2
    _teardown
    return 1
  }
  _teardown
}

test_confidence_unknown_outcome() {
  _setup
  write_verifier_result verifier=test verdict=FAIL outcome=Bogus corrections=0 phase=IMPLEMENT
  local score
  score=$(_last_json_field "score")
  # Unknown outcome → base 70 → 0.70
  [ "$score" = "0.70" ] || {
    echo "expected 0.70 for unknown outcome, got $score" >&2
    _teardown
    return 1
  }
  _teardown
}

# ── verifier_latest_verdict (VERDICT_FAIL_NOT_ENFORCED, issue #368) ────────────

test_latest_verdict_empty_log_returns_nothing() {
  _setup
  local out
  out=$(verifier_latest_verdict "$_log")
  local rc=$?
  _teardown
  [ -z "$out" ] && [ "$rc" -eq 0 ]
}

test_latest_verdict_missing_file_returns_nothing() {
  local out rc
  out=$(verifier_latest_verdict "/no/such/pipeline.log")
  rc=$?
  [ -z "$out" ] && [ "$rc" -eq 0 ]
}

test_latest_verdict_reports_trailing_fail() {
  _setup
  write_verifier_result verifier=live_backend verdict=FAIL criteria_met=3 criteria_total=6 phase=VERIFY
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "live_backend|VERIFY|FAIL" ] || {
    echo "expected 'live_backend|VERIFY|FAIL', got '$out'" >&2
    return 1
  }
}

test_latest_verdict_reports_trailing_block() {
  _setup
  write_verifier_result verifier=gate_check verdict=BLOCK phase=GATE
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "gate_check|GATE|BLOCK" ] || {
    echo "expected 'gate_check|GATE|BLOCK', got '$out'" >&2
    return 1
  }
}

# A record that is no JSON object (a line cut short by a crash, a list, a
# field of the wrong type) is left out; the other records are judged as if it
# were not there.
test_latest_verdict_torn_record_keeps_a_fail() {
  _setup
  write_verifier_result verifier=live_backend verdict=FAIL criteria_met=3 criteria_total=6 phase=VERIFY
  echo '2026-01-01T00:00:00Z|META|verifier-result|info|{"verifier":"pr_review","phase":"PR-REVIEW","verd' >>"$_log"
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "live_backend|VERIFY|FAIL" ] || {
    echo "expected 'live_backend|VERIFY|FAIL', got '$out'" >&2
    return 1
  }
}

test_latest_verdict_torn_pass_clears_nothing() {
  _setup
  write_verifier_result verifier=gate_check verdict=BLOCK phase=GATE
  echo '2026-01-01T00:00:00Z|META|verifier-result|info|{"verifier":"gate_check","phase":"GATE","verdict":"PASS"' >>"$_log"
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "gate_check|GATE|BLOCK" ] || {
    echo "expected 'gate_check|GATE|BLOCK', got '$out'" >&2
    return 1
  }
}

test_latest_verdict_non_object_records_are_left_out() {
  _setup
  write_verifier_result verifier=live_backend verdict=FAIL criteria_met=3 criteria_total=6 phase=VERIFY
  {
    echo '2026-01-01T00:00:00Z|META|verifier-result|info|[1]'
    echo '2026-01-01T00:00:00Z|META|verifier-result|info|7'
    echo '2026-01-01T00:00:00Z|META|verifier-result|info|{"verifier":{"a":1},"phase":"VERIFY","verdict":"PASS"}'
    echo '2026-01-01T00:00:00Z|META|verifier-result|info|{"verifier":"live_backend","phase":"VERIFY","verdict":["PASS"]}'
    echo '2026-01-01T00:00:00Z|META|verifier-result|info|'
  } >>"$_log"
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "live_backend|VERIFY|FAIL" ] || {
    echo "expected 'live_backend|VERIFY|FAIL', got '$out'" >&2
    return 1
  }
}

test_latest_verdict_torn_record_then_pass_clears() {
  _setup
  write_verifier_result verifier=live_backend verdict=FAIL criteria_met=3 criteria_total=6 phase=VERIFY
  echo '2026-01-01T00:00:00Z|META|verifier-result|info|{bad' >>"$_log"
  write_verifier_result verifier=live_backend verdict=PASS criteria_met=6 criteria_total=6 phase=VERIFY
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ -z "$out" ] || {
    echo "expected nothing, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_pass_clears_no_findings() {
  _setup
  write_verifier_result verifier=live_backend verdict=PASS criteria_met=6 criteria_total=6 phase=VERIFY
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ -z "$out" ]
}

test_latest_verdict_later_pass_supersedes_earlier_fail() {
  _setup
  write_verifier_result verifier=live_backend verdict=FAIL criteria_met=3 criteria_total=6 phase=VERIFY attempt=1
  write_verifier_result verifier=live_backend verdict=PASS criteria_met=6 criteria_total=6 phase=VERIFY attempt=2
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ -z "$out" ] || {
    echo "expected no findings once PASS supersedes FAIL, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_return_completeness_fail_cleared_by_verify_and_review() {
  # Unticked boxes owned by later phases (wiki docs, PR description, verify)
  # must not block once VERIFY and a later PR-REVIEW both PASS.
  _setup
  write_verifier_result verifier=return_completeness verdict=FAIL criteria_met=36 criteria_total=42 phase=IMPLEMENT attempt=1
  write_verifier_result verifier=playwright_uat verdict=PASS criteria_met=10 criteria_total=10 phase=VERIFY attempt=1
  write_verifier_result verifier=pr_review verdict=PASS criteria_met=10 criteria_total=10 phase=PR-REVIEW attempt=1
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ -z "$out" ] || {
    echo "expected no findings once VERIFY and PR-REVIEW pass, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_return_completeness_fail_cleared_by_live_backend_verify() {
  # SUN-57: an API-only ticket verifies as live_backend, not playwright_uat.
  _setup
  write_verifier_result verifier=return_completeness verdict=FAIL criteria_met=17 criteria_total=20 phase=IMPLEMENT attempt=1
  write_verifier_result verifier=live_backend verdict=PASS criteria_met=9 criteria_total=9 phase=VERIFY attempt=1
  write_verifier_result verifier=return_completeness verdict=FAIL criteria_met=17 criteria_total=20 phase=IMPLEMENT attempt=2
  write_verifier_result verifier=pr_review verdict=PASS criteria_met=9 criteria_total=9 phase=PR-REVIEW attempt=1
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ -z "$out" ] || {
    echo "expected a live_backend VERIFY PASS to clear it, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_return_completeness_fail_cleared_by_build_only_verify() {
  _setup
  write_verifier_result verifier=return_completeness verdict=FAIL criteria_met=5 criteria_total=7 phase=IMPLEMENT attempt=1
  write_verifier_result verifier=build_only verdict=PASS criteria_met=4 criteria_total=4 phase=VERIFY attempt=1
  write_verifier_result verifier=pr_review verdict=PASS criteria_met=4 criteria_total=4 phase=PR-REVIEW attempt=1
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ -z "$out" ] || {
    echo "expected a build_only VERIFY PASS to clear it, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_return_completeness_fail_not_cleared_when_a_verify_fails() {
  # One VERIFY verifier PASS does not clear it while another's latest is FAIL.
  _setup
  write_verifier_result verifier=return_completeness verdict=FAIL criteria_met=17 criteria_total=20 phase=IMPLEMENT attempt=1
  write_verifier_result verifier=live_backend verdict=PASS criteria_met=9 criteria_total=9 phase=VERIFY attempt=1
  write_verifier_result verifier=playwright_uat verdict=FAIL criteria_met=3 criteria_total=4 phase=VERIFY attempt=1
  write_verifier_result verifier=pr_review verdict=PASS criteria_met=9 criteria_total=9 phase=PR-REVIEW attempt=1
  local out
  out=$(verifier_latest_verdict "$_log" | sort | tr '\n' ' ')
  _teardown
  [ "$out" = "playwright_uat|VERIFY|FAIL return_completeness|IMPLEMENT|FAIL " ] || {
    echo "expected both FAILs to block, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_return_completeness_fail_after_review_still_blocks() {
  _setup
  write_verifier_result verifier=playwright_uat verdict=PASS criteria_met=10 criteria_total=10 phase=VERIFY attempt=1
  write_verifier_result verifier=pr_review verdict=PASS criteria_met=10 criteria_total=10 phase=PR-REVIEW attempt=1
  write_verifier_result verifier=return_completeness verdict=FAIL criteria_met=36 criteria_total=42 phase=IMPLEMENT attempt=2
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "return_completeness|IMPLEMENT|FAIL" ] || {
    echo "expected a FAIL written after the review to block, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_return_completeness_fail_without_verify_pass_blocks() {
  _setup
  write_verifier_result verifier=return_completeness verdict=FAIL criteria_met=36 criteria_total=42 phase=IMPLEMENT attempt=1
  write_verifier_result verifier=pr_review verdict=PASS criteria_met=10 criteria_total=10 phase=PR-REVIEW attempt=1
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "return_completeness|IMPLEMENT|FAIL" ] || {
    echo "expected FAIL to block without a VERIFY PASS, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_return_completeness_block_never_cleared() {
  _setup
  write_verifier_result verifier=return_completeness verdict=BLOCK criteria_met=0 criteria_total=0 phase=IMPLEMENT attempt=1
  write_verifier_result verifier=playwright_uat verdict=PASS criteria_met=10 criteria_total=10 phase=VERIFY attempt=1
  write_verifier_result verifier=pr_review verdict=PASS criteria_met=10 criteria_total=10 phase=PR-REVIEW attempt=1
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "return_completeness|IMPLEMENT|BLOCK" ] || {
    echo "expected BLOCK to stay blocking, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_tracks_per_verifier_phase_pair() {
  # A FAIL for one verifier/phase must not be cleared by a PASS recorded
  # under a different verifier or phase.
  _setup
  write_verifier_result verifier=live_backend verdict=FAIL criteria_met=3 criteria_total=6 phase=VERIFY
  write_verifier_result verifier=return_completeness verdict=FAIL criteria_met=60 criteria_total=66 phase=IMPLEMENT
  write_verifier_result verifier=live_backend verdict=PASS criteria_met=6 criteria_total=6 phase=IMPLEMENT
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  grep -qx "live_backend|VERIFY|FAIL" <<<"$out" || {
    echo "expected live_backend|VERIFY|FAIL to survive, got: $out" >&2
    return 1
  }
  grep -qx "return_completeness|IMPLEMENT|FAIL" <<<"$out" || {
    echo "expected return_completeness|IMPLEMENT|FAIL to survive, got: $out" >&2
    return 1
  }
  [ "$(echo "$out" | wc -l)" -eq 2 ] || {
    echo "expected exactly 2 lines, got: $out" >&2
    return 1
  }
}

test_latest_verdict_ignores_non_verifier_result_lines() {
  _setup
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$_log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|start|start|beginning implementation" >>"$_log"
  write_verifier_result verifier=live_backend verdict=FAIL criteria_met=3 criteria_total=6 phase=VERIFY
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "live_backend|VERIFY|FAIL" ] || {
    echo "expected 'live_backend|VERIFY|FAIL', got '$out'" >&2
    return 1
  }
}

# GitHub #610: only the operator marker written by adversarial-override.sh
# supersedes an adversarial BLOCK; a plain done line does not.
_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

test_latest_verdict_override_marker_supersedes_block() {
  _setup
  write_verifier_result verifier=adversarial_review verdict=BLOCK criteria_met=2 criteria_total=7 attempt=4 phase=EXEC
  echo "$(_ts)|META|adversarial-override|info|reason=accepted by operator" >>"$_log"
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ -z "$out" ] || {
    echo "expected override marker to supersede BLOCK, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_block_after_override_rearms() {
  _setup
  write_verifier_result verifier=adversarial_review verdict=BLOCK attempt=1 phase=EXEC
  echo "$(_ts)|META|adversarial-override|info|reason=accepted" >>"$_log"
  write_verifier_result verifier=adversarial_review verdict=BLOCK attempt=2 phase=EXEC
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "adversarial_review|EXEC|BLOCK" ] || {
    echo "expected fresh BLOCK to re-arm, got '$out'" >&2
    return 1
  }
}

test_latest_verdict_bare_done_line_does_not_clear_block() {
  _setup
  write_verifier_result verifier=adversarial_review verdict=BLOCK attempt=1 phase=EXEC
  echo "$(_ts)|EXEC|adversarial-review|done|PASS" >>"$_log"
  echo "$(_ts)|EXEC|adversarial-review|done|WARNINGS — HUMAN OVERRIDE (no review run)" >>"$_log"
  echo "$(_ts)|META|adversarial-override|info|reason=" >>"$_log"
  local out
  out=$(verifier_latest_verdict "$_log")
  _teardown
  [ "$out" = "adversarial_review|EXEC|BLOCK" ] || {
    echo "expected forged done line / empty-reason marker to leave BLOCK live, got '$out'" >&2
    return 1
  }
}

# ── Run ────────────────────────────────────────────────────────────────────────

_run "basic write appends to log" test_basic_pass
_run "PASS verdict scores 1.0" test_score_pass_is_one
_run "FAIL verdict scores criteria ratio (3/8=0.375)" test_score_fail_ratio
_run "FAIL verdict with zero criteria scores 0.0" test_score_fail_zero_criteria
_run "WARN verdict scores 0.7" test_score_warn_is_07
_run "BLOCK verdict scores 0.0" test_score_block_is_zero
_run "outcome Smooth → 0.90" test_outcome_smooth
_run "outcome Rough + 2 corrections → 0.55" test_outcome_rough_with_corrections
_run "outcome Hard + many corrections → floor 0.10" test_outcome_hard_floor
_run "embedded pipe in JSON round-trips via awk join" test_embedded_pipe_in_json
_run "quote in verifier name produces valid JSON (jq --arg binding)" test_quote_in_verifier_name
_run "backslash in phase produces valid JSON (jq --arg binding)" test_backslash_in_phase
_run "skip-on-failure: missing verifier returns 0" test_skip_missing_verifier
_run "skip-on-failure: invalid verdict returns 0" test_skip_invalid_verdict
_run "skip-on-failure: missing verdict returns 0" test_skip_missing_verdict
_run "skip-on-failure: unset LOG_FILE returns 0" test_skip_no_log_file
_run "non-integer criteria fallback to defaults" test_non_integer_criteria_fallback
_run "JSON payload has all required fields" test_json_validity
_run "set -e exit-code parity preserved" test_set_e_exit_code_parity
_run "T5: score clamped above 1.0 (5/3→1.0)" test_score_clamped_above_one
_run "T5: negative criteria score clamped" test_score_clamped_below_zero
_run "F8: PASS score always 1.0 regardless of criteria" test_pass_score_clamped
_run "T3: write failure is fail-open (unwritable dir)" test_write_failure_fail_open
_run "F4: guarded append survives directory LOG_FILE" test_fail_open_guarded_append
_run "F8: score never exceeds 1.0 (10/3→1.0)" test_score_never_above_one
_run "FAIL with zero total criteria scores 0.0" test_fail_zero_total_div_by_zero
_run "F9: confidence parity — Smooth=0.90" test_confidence_parity_smooth
_run "F9: confidence parity — unknown outcome=0.70" test_confidence_unknown_outcome
_run "verifier_latest_verdict: empty log returns nothing" test_latest_verdict_empty_log_returns_nothing
_run "verifier_latest_verdict: missing file returns nothing" test_latest_verdict_missing_file_returns_nothing
_run "verifier_latest_verdict: reports trailing FAIL" test_latest_verdict_reports_trailing_fail
_run "verifier_latest_verdict: reports trailing BLOCK" test_latest_verdict_reports_trailing_block
_run "verifier_latest_verdict: PASS clears no findings" test_latest_verdict_pass_clears_no_findings
_run "verifier_latest_verdict: a torn record does not hide a FAIL" test_latest_verdict_torn_record_keeps_a_fail
_run "verifier_latest_verdict: a torn PASS clears nothing" test_latest_verdict_torn_pass_clears_nothing
_run "verifier_latest_verdict: records that are no object are left out" test_latest_verdict_non_object_records_are_left_out
_run "verifier_latest_verdict: a whole PASS after a torn record still clears" test_latest_verdict_torn_record_then_pass_clears
_run "verifier_latest_verdict: later PASS supersedes earlier FAIL" test_latest_verdict_later_pass_supersedes_earlier_fail
_run "verifier_latest_verdict: return_completeness FAIL cleared by VERIFY PASS + later PR-REVIEW PASS" test_latest_verdict_return_completeness_fail_cleared_by_verify_and_review
_run "verifier_latest_verdict: return_completeness FAIL cleared by a live_backend VERIFY PASS (SUN-57)" test_latest_verdict_return_completeness_fail_cleared_by_live_backend_verify
_run "verifier_latest_verdict: return_completeness FAIL cleared by a build_only VERIFY PASS" test_latest_verdict_return_completeness_fail_cleared_by_build_only_verify
_run "verifier_latest_verdict: a failing VERIFY verifier keeps return_completeness FAIL blocking" test_latest_verdict_return_completeness_fail_not_cleared_when_a_verify_fails
_run "verifier_latest_verdict: return_completeness FAIL after review still blocks" test_latest_verdict_return_completeness_fail_after_review_still_blocks
_run "verifier_latest_verdict: return_completeness FAIL without VERIFY PASS blocks" test_latest_verdict_return_completeness_fail_without_verify_pass_blocks
_run "verifier_latest_verdict: return_completeness BLOCK never cleared" test_latest_verdict_return_completeness_block_never_cleared
_run "verifier_latest_verdict: tracks per (verifier, phase) pair independently" test_latest_verdict_tracks_per_verifier_phase_pair
_run "verifier_latest_verdict: ignores non verifier-result log lines" test_latest_verdict_ignores_non_verifier_result_lines
_run "verifier_latest_verdict: #610 override marker supersedes adversarial BLOCK" test_latest_verdict_override_marker_supersedes_block
_run "verifier_latest_verdict: #610 fresh BLOCK after override re-arms" test_latest_verdict_block_after_override_rearms
_run "verifier_latest_verdict: #610 bare done line does not clear BLOCK" test_latest_verdict_bare_done_line_does_not_clear_block

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ] || exit 1
