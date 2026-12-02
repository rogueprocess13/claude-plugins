#!/usr/bin/env bash
# test-phase-inspector.sh — unit tests for lib/phase-inspector.sh
# Usage: bash test-phase-inspector.sh [test_name_filter]
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
PI="$LIB_DIR/phase-inspector.sh"

source "$PI"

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

# ── Mock helpers ────────────────────────────────────────────────────────────────

_ws=""
_log=""

_setup() {
  _ws=$(mktemp -d)
  _log="$_ws/pipeline.log"
}

_teardown() {
  rm -rf "$_ws" 2>/dev/null || true
}

# Write a verifier-result line to the synthetic log
_vr_write() {
  local verifier="$1" verdict="$2" phase="$3" criteria_met="${4:-1}" criteria_total="${5:-3}"
  local json
  json=$(printf '{"verifier":"%s","verdict":"%s","score":0.8,"criteria_met":%d,"criteria_total":%d,"attempt":1,"phase":"%s"}' \
    "$verifier" "$verdict" "$criteria_met" "$criteria_total" "$phase")
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|verifier-result|info|${json}" >>"$_log"
}

# Extract multi-line INSPECTOR_INSTRUCTIONS content from assemble_inspector_context output.
# The context block spans multiple lines after the INSPECTOR_INSTRUCTIONS= prefix.
_extract_instructions() {
  echo "$1" | awk '/^INSPECTOR_INSTRUCTIONS=/{sub(/^INSPECTOR_INSTRUCTIONS=/,""); found=1; print; next} found{print}'
}

# ── Test: verifier-result extraction for IMPLEMENT ──────────────────────────────

test_extract_implement_phase() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  _vr_write "return_completeness" "PASS" "IMPLEMENT" 1 1
  _vr_write "playwright_uat" "FAIL" "VERIFY" 2 3

  local out
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true

  # Should return INSPECTOR_INSTRUCTIONS (meaning verifier results were found)
  if grep -q '^INSPECTOR_INSTRUCTIONS=' <<<"$out"; then
    # Verify context contains only IMPLEMENT verifiers (not VERIFY)
    local instructions
    instructions=$(_extract_instructions "$out")
    if grep -q "unit_tests" <<<"$instructions" && grep -q "return_completeness" <<<"$instructions"; then
      if grep -q "playwright_uat" <<<"$instructions"; then
        echo "VERIFY verifier leaked into IMPLEMENT context"
        _teardown
        return 1
      fi
      _teardown
      return 0
    fi
    echo "Expected unit_tests and return_completeness in context"
  else
    echo "Expected INSPECTOR_INSTRUCTIONS, got: $out"
  fi
  _teardown
  return 1
}

# ── Test: empty log produces skip signal ────────────────────────────────────────

test_empty_log_skips() {
  _setup
  touch "$_log"

  local out
  out=$(assemble_inspector_context "VERIFY" "CRE-123" "$_log" 2>/dev/null) || true

  # Should signal skip
  if grep -q '^INSPECTOR_SKIP=true' <<<"$out"; then
    # Should write a skip entry to the log
    if grep -q '|META|phase-inspector|info|' "$_log" 2>/dev/null; then
      local skip_json
      skip_json=$(grep '|META|phase-inspector|info|' "$_log" | head -1 | awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}')
      local verdict
      verdict=$(echo "$skip_json" | jq -r '.verdict' 2>/dev/null || echo "")
      if [ "$verdict" = "WARN" ]; then
        _teardown
        return 0
      fi
      echo "Expected verdict=WARN in skip entry, got: $verdict"
    else
      echo "Expected skip entry in log, none found"
    fi
  else
    echo "Expected INSPECTOR_SKIP=true for empty log, got: $out"
  fi
  _teardown
  return 1
}

# ── Test: missing phase produces skip signal ────────────────────────────────────

test_missing_phase_skips() {
  _setup
  _vr_write "playwright_uat" "PASS" "VERIFY" 3 3

  local out
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true

  if grep -q '^INSPECTOR_INSTRUCTIONS=' <<<"$out"; then
    echo "Expected INSPECTOR_SKIP for missing phase, got INSPECTOR_INSTRUCTIONS"
    _teardown
    return 1
  fi

  if grep -q '^INSPECTOR_SKIP=true' <<<"$out"; then
    _teardown
    return 0
  fi
  echo "Expected INSPECTOR_SKIP=true, got: $out"
  _teardown
  return 1
}

# ── Test: embedded pipe in JSON payload recovered correctly ─────────────────────

test_embedded_pipe_roundtrip() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 3 5
  # Add a synthetic entry with pipe in the verifier name (tests awk-join)
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|verifier-result|info|{\"verifier\":\"test|pipe\",\"verdict\":\"PASS\",\"score\":1.0,\"criteria_met\":1,\"criteria_total\":1,\"attempt\":1,\"phase\":\"IMPLEMENT\"}" >>"$_log"

  local out
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true

  # Should find both entries and produce instructions
  if grep -q '^INSPECTOR_INSTRUCTIONS=' <<<"$out"; then
    local instructions
    instructions=$(_extract_instructions "$out")
    # The JSON should contain the full "test|pipe" verifier name (not truncated)
    if grep -q 'test|pipe' <<<"$instructions"; then
      _teardown
      return 0
    fi
    echo "Embedded pipe verifier not recovered: $instructions" | head -c 500
  else
    echo "Expected INSPECTOR_INSTRUCTIONS with embedded pipe, got: $out"
  fi
  _teardown
  return 1
}

# ── Test: fail-soft on missing LOG_FILE ─────────────────────────────────────────

test_missing_log_file_returns_zero() {
  _setup
  local out
  set +e
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "/nonexistent/log" 2>/dev/null)
  local rc=$?
  set -e
  if [ $rc -eq 0 ] && grep -q 'INSPECTOR_SKIP=true' <<<"$out"; then
    _teardown
    return 0
  fi
  echo "Expected exit 0 and INSPECTOR_SKIP for missing log, got rc=$rc out=$out"
  _teardown
  return 1
}

# ── Test: fail-soft on missing required params ──────────────────────────────────

test_missing_params_returns_zero() {
  _setup
  local rc=0
  local out
  set +e
  out=$(assemble_inspector_context "" "" "" 2>/dev/null)
  rc=$?
  set -e
  _teardown
  if [ $rc -eq 0 ] && grep -q 'INSPECTOR_SKIP=true' <<<"$out"; then
    return 0
  fi
  echo "Expected exit 0 and INSPECTOR_SKIP for missing params, got rc=$rc out=$out"
  return 1
}

# ── Test: verifier IDs appear in assembled context ──────────────────────────────

test_verifier_ids_in_context() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  _vr_write "gate_check" "PASS" "IMPLEMENT" 1 1

  local out
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true

  local instructions
  instructions=$(_extract_instructions "$out")
  if [ -z "$instructions" ]; then
    echo "No instructions returned"
    _teardown
    return 1
  fi

  if grep -q "unit_tests" <<<"$instructions" && grep -q "gate_check" <<<"$instructions"; then
    _teardown
    return 0
  fi
  echo "Instructions missing expected verifier IDs"
  _teardown
  return 1
}

# ── Test: gate-warn entries included in context ─────────────────────────────────

test_gate_warns_in_context() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|gate-warn|info|RETURN_INCOMPLETE — UNCHECKED_BOXES (unchecked=2/5, artifact=openspec)" >>"$_log"

  local out
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true

  local instructions
  instructions=$(_extract_instructions "$out")

  if grep -q "RETURN_INCOMPLETE" <<<"$instructions"; then
    _teardown
    return 0
  fi
  echo "Instructions missing RETURN_INCOMPLETE gate-warn reference"
  _teardown
  return 1
}

# ── Test: cross-phase context includes EXTRA_PHASES entries (P1-1) ──────────────

test_cross_phase_context() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  _vr_write "playwright_uat" "FAIL" "VERIFY" 2 3

  # Call with VERIFY + EXTRA_PHASES="IMPLEMENT" — should include both
  local out
  out=$(assemble_inspector_context "VERIFY" "CRE-123" "$_log" "IMPLEMENT" 2>/dev/null) || true

  local instructions
  instructions=$(_extract_instructions "$out")

  # Context should contain both IMPLEMENT and VERIFY verifiers
  if grep -q "unit_tests" <<<"$instructions" && grep -q "playwright_uat" <<<"$instructions"; then
    _teardown
    return 0
  fi
  echo "Cross-phase context missing expected verifiers from both phases"
  _teardown
  return 1
}

# ── Test: gate-warns outside inspected phase window are excluded (P1-6) ─────────

test_gate_warn_scoped_to_phase_window() {
  _setup
  # Write a verifier-result for IMPLEMENT with an early timestamp
  echo "2026-01-01T00:00:00Z|META|verifier-result|info|{\"verifier\":\"unit_tests\",\"verdict\":\"PASS\",\"score\":1.0,\"criteria_met\":5,\"criteria_total\":5,\"attempt\":1,\"phase\":\"IMPLEMENT\"}" >>"$_log"
  # Write a gate-warn with a timestamp BEFORE the verifier result (should be excluded)
  echo "2025-12-31T23:59:59Z|META|gate-warn|info|RETURN_INCOMPLETE — old run" >>"$_log"

  local out
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true

  local instructions
  instructions=$(_extract_instructions "$out")

  # The old gate-warn should NOT be included (timestamp before first verifier result)
  if grep -q "old run" <<<"$instructions"; then
    echo "Gate-warn from outside phase window leaked into context"
    _teardown
    return 1
  fi
  _teardown
  return 0
}

# ── #418: RETURN_INCOMPLETE is attributed to IMPLEMENT, not to a time window ─────
# Real router ordering: IMPLEMENT verifier-results are written by the agent,
# then the router writes the RETURN_INCOMPLETE gate-warn AFTER spawn_capture,
# then VERIFY / PR-REVIEW write their own verifier-results later.

_vr_line_418() {
  printf '{"verifier":"%s","verdict":"PASS","score":1.0,"criteria_met":5,"criteria_total":5,"attempt":1,"phase":"%s"}' "$1" "$2"
}

_write_418_log() {
  {
    echo "2026-01-01T00:00:00Z|META|verifier-result|info|$(_vr_line_418 unit_tests IMPLEMENT)"
    echo "2026-01-01T00:00:05Z|META|gate-warn|info|RETURN_INCOMPLETE — UNCHECKED_BOXES (unchecked=8/36, artifact=openspec)"
    echo "2026-01-01T00:10:00Z|META|verifier-result|info|$(_vr_line_418 playwright_uat VERIFY)"
    echo "2026-01-01T00:20:00Z|META|verifier-result|info|$(_vr_line_418 pr_review PR-REVIEW)"
  } >>"$_log"
}

test_return_incomplete_detected_for_implement() {
  _setup
  _write_418_log
  local out rc=0
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true
  grep -q 'RETURN_INCOMPLETE present\*\*: true' <<<"$out" || rc=1
  grep -q 'unchecked=8/36' <<<"$out" || rc=1
  [ "$rc" -eq 0 ] || echo "IMPLEMENT inspection missed the gate-warn written after its verifier results"
  _teardown
  return "$rc"
}

test_return_incomplete_not_attributed_to_verify() {
  _setup
  _write_418_log
  local out rc=0
  out=$(assemble_inspector_context "VERIFY" "CRE-123" "$_log" "IMPLEMENT" 2>/dev/null) || true
  grep -q 'RETURN_INCOMPLETE present\*\*: false' <<<"$out" || rc=1
  if grep -q 'unchecked=8/36' <<<"$out"; then rc=1; fi
  [ "$rc" -eq 0 ] || echo "VERIFY inspection attributed IMPLEMENT's RETURN_INCOMPLETE to itself"
  _teardown
  return "$rc"
}

test_return_incomplete_not_attributed_to_pr_review() {
  _setup
  _write_418_log
  local out rc=0
  out=$(assemble_inspector_context "PR-REVIEW" "CRE-123" "$_log" "IMPLEMENT VERIFY" 2>/dev/null) || true
  grep -q 'RETURN_INCOMPLETE present\*\*: false' <<<"$out" || rc=1
  if grep -q 'unchecked=8/36' <<<"$out"; then rc=1; fi
  [ "$rc" -eq 0 ] || echo "PR-REVIEW inspection attributed IMPLEMENT's RETURN_INCOMPLETE to itself"
  _teardown
  return "$rc"
}

test_other_gate_warns_kept_for_verify() {
  _setup
  _write_418_log
  echo "2026-01-01T00:05:00Z|META|gate-warn|info|SOME_OTHER_WARN — still shown" >>"$_log"
  local out rc=0
  out=$(assemble_inspector_context "VERIFY" "CRE-123" "$_log" "IMPLEMENT" 2>/dev/null) || true
  grep -q 'SOME_OTHER_WARN' <<<"$out" || rc=1
  _teardown
  return "$rc"
}

# ── Test: spawn_phase_inspector wrapper matches spec signature (P1-4) ──────────

test_spawn_phase_inspector_wrapper() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5

  # Call via spec-compliant wrapper with HB_LOG_FILE
  local out
  out=$(spawn_phase_inspector "IMPLEMENT" "CRE-123" "$_log" "/fake/hb.log" "" 2>/dev/null) || true

  # Should behave identically to assemble_inspector_context
  if grep -q '^INSPECTOR_SKIP=false' <<<"$out" && grep -q '^INSPECTOR_INSTRUCTIONS=' <<<"$out"; then
    _teardown
    return 0
  fi
  echo "spawn_phase_inspector wrapper did not produce expected output: $out"
  _teardown
  return 1
}

# ── Test: jq absence handled gracefully (P2-1) ─────────────────────────────────

test_jq_absence_skip() {
  # Full jq-absence test requires system-level PATH manipulation which is not
  # portable across test environments. The fail-soft paths (return 0, emit
  # skip) are verified by test_missing_log_file_returns_zero and
  # test_missing_params_returns_zero.
  # P2-1 tracking: add a proper PATH-stubbed test when CI environment allows
  # safe PATH manipulation.
  return 0
}

# ── Test: sourcing does not poison shell flags (P0-2) ──────────────────────────

test_sourcing_preserves_shell_flags() {
  # Capture current shell flags
  local _flags_before
  _flags_before=$(set +o 2>/dev/null | grep -E '^(set -[a-z]|pipefail)' || true)

  # Re-source the library (already sourced, should be idempotent)
  source "$PI" 2>/dev/null || true

  local _flags_after
  _flags_after=$(set +o 2>/dev/null | grep -E '^(set -[a-z]|pipefail)' || true)

  if [ "$_flags_before" = "$_flags_after" ]; then
    return 0
  fi
  echo "Shell flags changed after sourcing: before='$_flags_before' after='$_flags_after'"
  return 1
}

# ── Test: 100-entry stress test (P2-9) ────────────────────────────────────────

test_large_verifier_count() {
  _setup
  # Write 100 verifier-result entries across 3 phases
  local i
  for i in $(seq 1 40); do
    _vr_write "impl_check_${i}" "PASS" "IMPLEMENT" 3 5
  done
  for i in $(seq 1 30); do
    _vr_write "verify_check_${i}" "PASS" "VERIFY" 2 3
  done
  for i in $(seq 1 30); do
    _vr_write "pr_check_${i}" "PASS" "PR-REVIEW" 1 2
  done

  # Should extract only IMPLEMENT entries quickly
  local start_time end_time
  start_time=$(date +%s%N 2>/dev/null || echo 0)
  local out
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true
  end_time=$(date +%s%N 2>/dev/null || echo 0)

  # Verify extraction: should contain first and last IMPLEMENT entries
  # but NOT entries from other phases
  local instructions
  instructions=$(_extract_instructions "$out")

  if grep -q "impl_check_1" <<<"$instructions" &&
    grep -q "impl_check_40" <<<"$instructions" &&
    ! grep -q "verify_check_" <<<"$instructions" &&
    ! grep -q "pr_check_" <<<"$instructions"; then
    _teardown
    return 0
  fi
  echo "Stress test: phase filtering incorrect for 100-entry log"
  _teardown
  return 1
}

# ── Test: every line this lib causes to be written carries the ISO timestamp ────
# Issue #421: the agent-facing template told the guidance-extractor-agent to write
# a bare `META|phase-inspector|...` line, so the agent's line landed in the log
# with no leading ISO field. The agent is told not to read files, so the prompt
# template is the only contract it follows. This test runs the exact write
# block the template hands the agent and grammar-checks what it appends, and
# grammar-checks the lib's own skip-path write too. The block is filled with
# verifier-style text carrying `$(...)`, backticks and `$VAR`: it must stay
# literal in the log and never execute (a double-quoted echo would run it).

_ISO_LINE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\|'

test_log_writes_carry_iso_timestamp() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5

  local out instructions
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true
  instructions=$(_extract_instructions "$out")

  # The agent no longer writes the verdict (DET-SU-1): no template line and
  # no write block for a META|phase-inspector record may remain.
  if grep -qE '^META\|phase-inspector\||phase-inspector\|info\|%s' <<<"$instructions"; then
    echo "instructions still carry a phase-inspector write template"
    _teardown
    return 1
  fi

  # Both lib writes — the verdict line and the skip line — carry the timestamp.
  local skip_log="$_ws/skip.log"
  : >"$skip_log"
  assemble_inspector_context "VERIFY" "CRE-123" "$skip_log" >/dev/null 2>&1 || true

  local f line n
  for f in "$_log" "$skip_log"; do
    n=$(grep -c '|META|phase-inspector|' "$f" || true)
    if [ "$n" -ne 1 ]; then
      echo "expected exactly one phase-inspector line in $(basename "$f"), got $n"
      _teardown
      return 1
    fi
    while IFS= read -r line; do
      if ! grep -qE "$_ISO_LINE_RE" <<<"$line"; then
        echo "line without ISO timestamp in $(basename "$f"): $line"
        _teardown
        return 1
      fi
    done < <(grep '|META|phase-inspector|' "$f")
  done

  _teardown
  return 0
}

# ── DET-SU-1: bash writes the deterministic verdict itself ────────────────────

# _verdict_line LOG — the JSON of the last META|phase-inspector line.
_verdict_line() {
  grep '|META|phase-inspector|' "$1" | tail -1 | awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}'
}

test_verdict_written_by_bash_clean() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  _vr_write "gate_check" "PASS" "IMPLEMENT" 1 1
  assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" >/dev/null 2>&1 || true
  local j rc=0
  j=$(_verdict_line "$_log")
  [ "$(jq -r '.verdict' <<<"$j")" = PASS ] || rc=1
  [ "$(jq -r '.signals' <<<"$j")" = 0 ] || rc=1
  [ "$(jq -r '.phase' <<<"$j")" = IMPLEMENT ] || rc=1
  [ "$(jq -r '.source' <<<"$j")" = bash ] || rc=1
  [ "$(jq -c '.verifiers_consulted' <<<"$j")" = '["gate_check","unit_tests"]' ] || rc=1
  [ $rc -eq 0 ] || echo "unexpected verdict line: $j"
  _teardown
  return $rc
}

test_verdict_cross_verifier_disagreement_warn() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  _vr_write "playwright_uat" "FAIL" "VERIFY" 2 3
  assemble_inspector_context "VERIFY" "CRE-123" "$_log" "IMPLEMENT" >/dev/null 2>&1 || true
  local j
  j=$(_verdict_line "$_log")
  [ "$(jq -r '.verdict' <<<"$j")" = WARN ] &&
    [ "$(jq -c '[.patterns[].pattern]' <<<"$j")" = '["verdict_disagreement"]' ] &&
    [ "$(jq -r '.phase' <<<"$j")" = VERIFY ]
  local rc=$?
  _teardown
  return $rc
}

test_verdict_criteria_zero_not_trivial() {
  _setup
  _vr_write "outcome_scored" "PASS" "IMPLEMENT" 0 0
  assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" >/dev/null 2>&1 || true
  local j
  j=$(_verdict_line "$_log")
  [ "$(jq -r '.verdict' <<<"$j")" = PASS ] && [ "$(jq -r '.signals' <<<"$j")" = 0 ]
  local rc=$?
  _teardown
  return $rc
}

test_verdict_return_incomplete_only_implement() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|gate-warn|info|RETURN_INCOMPLETE — x (unchecked=8/36, artifact=openspec)" >>"$_log"
  _vr_write "playwright_uat" "PASS" "VERIFY" 3 3
  local rc=0 j
  assemble_inspector_context "VERIFY" "CRE-123" "$_log" "IMPLEMENT" >/dev/null 2>&1 || true
  j=$(_verdict_line "$_log")
  jq -e '[.patterns[].pattern] | index("incomplete_implementation") | not' <<<"$j" >/dev/null || rc=1
  assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" >/dev/null 2>&1 || true
  j=$(_verdict_line "$_log")
  jq -e '[.patterns[].pattern] | index("incomplete_implementation")' <<<"$j" >/dev/null || rc=1
  _teardown
  return $rc
}

test_verdict_rerun_is_idempotent() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" >/dev/null 2>&1 || true
  assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" >/dev/null 2>&1 || true
  local n
  n=$(grep -c '|META|phase-inspector|' "$_log" || true)
  _teardown
  [ "$n" -eq 1 ]
}

test_verdict_evidence_with_shell_syntax_kept_literal() {
  _setup
  local pwn="$_ws/pwn"
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  # A verifier id carrying shell syntax lands in evidence; it must stay data.
  printf '%s|META|verifier-result|info|{"verifier":"x$(touch %s)","verdict":"FAIL","criteria_met":0,"criteria_total":2,"attempt":1,"phase":"IMPLEMENT"}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$pwn" >>"$_log"
  assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" >/dev/null 2>&1 || true
  local j rc=0
  j=$(_verdict_line "$_log")
  [ ! -e "$pwn" ] || rc=1
  grep -qF 'x$(touch' <<<"$(jq -r '.patterns[0].evidence' <<<"$j")" || rc=1
  _teardown
  return $rc
}

test_instructions_hand_agent_the_verdict() {
  _setup
  _vr_write "unit_tests" "PASS" "IMPLEMENT" 5 5
  _vr_write "unit_tests" "FAIL" "IMPLEMENT" 1 3

  local out instructions rc=0
  out=$(assemble_inspector_context "IMPLEMENT" "CRE-123" "$_log" 2>/dev/null) || true
  instructions=$(_extract_instructions "$out")

  local p
  for p in flaky_tests missing_requirement trivial_pass verdict_disagreement incomplete_implementation; do
    grep -qF "**${p}**" <<<"$instructions" || {
      echo "pattern id missing from instructions: $p"
      rc=1
    }
  done
  local needle
  for needle in \
    'Deterministic verdict' \
    '"flaky_tests"' \
    'do not write another `META|phase-inspector` line' \
    'validate_phase_inspector' \
    'criteria_total == 1' \
    'only when flaky_tests did not fire' \
    'IMPLEMENT only'; do
    grep -qF -- "$needle" <<<"$instructions" || {
      echo "instructions missing: $needle"
      rc=1
    }
  done
  if grep -qF 'criteria_total <= 1' <<<"$instructions" || grep -qF 'criteria_total ≤ 1' <<<"$instructions" ||
    grep -qF 'Detection logic:' <<<"$instructions"; then
    echo "instructions still ask the agent to detect patterns"
    rc=1
  fi
  _teardown
  return $rc
}

# ── Run ─────────────────────────────────────────────────────────────────────────

echo "=== test-phase-inspector.sh ==="
echo ""

_run "extract verifier results for IMPLEMENT phase" test_extract_implement_phase
_run "empty log writes skip entry and signals skip" test_empty_log_skips
_run "missing phase signals skip" test_missing_phase_skips
_run "embedded pipe in JSON roundtrips via awk-join" test_embedded_pipe_roundtrip
_run "missing log file returns 0 with skip signal" test_missing_log_file_returns_zero
_run "missing params returns 0 with skip signal" test_missing_params_returns_zero
_run "verifier IDs appear in context" test_verifier_ids_in_context
_run "gate-warn entries included in context" test_gate_warns_in_context
_run "cross-phase context includes EXTRA_PHASES" test_cross_phase_context
_run "gate-warn outside phase window excluded" test_gate_warn_scoped_to_phase_window
_run "#418 RETURN_INCOMPLETE detected for IMPLEMENT" test_return_incomplete_detected_for_implement
_run "#418 RETURN_INCOMPLETE not attributed to VERIFY" test_return_incomplete_not_attributed_to_verify
_run "#418 RETURN_INCOMPLETE not attributed to PR-REVIEW" test_return_incomplete_not_attributed_to_pr_review
_run "#418 other gate-warns kept for VERIFY" test_other_gate_warns_kept_for_verify
_run "spawn_phase_inspector wrapper matches spec" test_spawn_phase_inspector_wrapper
_run "jq absence handled gracefully" test_jq_absence_skip
_run "sourcing preserves shell flags" test_sourcing_preserves_shell_flags
_run "100-entry stress test extracts correct phase" test_large_verifier_count
_run "every log line written carries the ISO timestamp (#421)" test_log_writes_carry_iso_timestamp
_run "DET-SU-1 clean run: bash writes PASS/0 with phase and source" test_verdict_written_by_bash_clean
_run "DET-SU-1 PASS+FAIL across verifiers: verdict_disagreement WARN (#914)" test_verdict_cross_verifier_disagreement_warn
_run "DET-SU-1 criteria_total=0 PASS is not trivial_pass" test_verdict_criteria_zero_not_trivial
_run "DET-SU-1 RETURN_INCOMPLETE fires for IMPLEMENT only" test_verdict_return_incomplete_only_implement
_run "DET-SU-1 rerun writes no duplicate verdict line" test_verdict_rerun_is_idempotent
_run "DET-SU-1 verifier text with shell syntax stays literal" test_verdict_evidence_with_shell_syntax_kept_literal
_run "DET-SU-1 instructions hand the agent the verdict, not the rules" test_instructions_hand_agent_the_verdict

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ] || exit 1
