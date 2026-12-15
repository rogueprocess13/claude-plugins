#!/usr/bin/env bash
# inspect-verifiers.sh — Deterministic verifier inspection for ticket-auto-pipeline.
# Phase 1 of the RLVR program.
#
# Provides bash-side pattern detection so verdict computation is deterministic,
# not LLM-dependent. The guidance-extractor-agent still writes the final
# META|phase-inspector line, but the router can validate/correct it using
# the output of this module.
#
# Usage: source this file, then call inspect_verifiers.
#
#   inspect_verifiers '<json-array>' '<has_return_incomplete>' ['<phase>']
#
# Prints JSON to stdout:
#   {"verdict":"PASS|WARN|FAIL","signals":N,"patterns":[...],"detail":"..."}
#
# All failure paths return 0 and print a valid JSON skip object.
# Shell flags intentionally NOT set — this is a sourceable library.

# ── Primary function ───────────────────────────────────────────────────────────

inspect_verifiers() {
  local _vr_json="$1"
  local _has_return_incomplete="${2:-false}"
  local _phase="${3:-unknown}"

  # Validate input
  if [ -z "$_vr_json" ] || [ "$_vr_json" = "[]" ]; then
    printf '{"verdict":"WARN","signals":0,"detail":"No verifier results to inspect","patterns":[]}\n'
    return 0
  fi

  # Validate JSON is parseable
  if ! command -v jq >/dev/null 2>&1; then
    printf '{"verdict":"WARN","signals":0,"detail":"jq not available — cannot inspect verifiers","patterns":[]}\n'
    return 0
  fi

  if ! echo "$_vr_json" | jq -e . >/dev/null 2>&1; then
    printf '{"verdict":"WARN","signals":0,"detail":"Unparseable verifier results","patterns":[]}\n'
    return 0
  fi

  # ── Pattern detection ──────────────────────────────────────────────────
  local _patterns_json="[]"
  local _signals=0
  local _max_severity=0 # 0=PASS, 1=WARN, 2=FAIL

  # Helper: extract all verdicts
  local _verdicts
  _verdicts=$(echo "$_vr_json" | jq -r '[.[].verdict] | unique | .[]' 2>/dev/null || true)

  # Helper: extract verifiers with criteria_total
  local _verifiers_with_criteria
  _verifiers_with_criteria=$(echo "$_vr_json" | jq -r '[.[] | {id: .verifier, verdict: .verdict, criteria_total: (.criteria_total // 0)}]' 2>/dev/null || true)

  # ── Pattern 1: flaky_tests (WARN) ─────────────────────────────────────
  # The same verifier both PASSed and FAILed within one phase (#914). A PASS
  # from one verifier beside a FAIL from another is a disagreement between
  # verifiers, not a flaky test: Pattern 4 reports that.
  local _has_pass _has_fail
  _has_pass=$(grep -q "PASS" <<<"$_verdicts" && echo "true" || echo "false")
  _has_fail=$(grep -q "FAIL" <<<"$_verdicts" && echo "true" || echo "false")

  local _flaky_evidence=""
  if [ "$_has_pass" = "true" ] && [ "$_has_fail" = "true" ]; then
    _flaky_evidence=$(echo "$_vr_json" | jq -r '
      [.[] | select(.verdict == "PASS" or .verdict == "FAIL")
        | {v: (.verifier | tostring), p: (.phase // "" | tostring), d: .verdict}]
      | group_by([.v, .p])[]
      | select((map(.d) | unique) == ["FAIL", "PASS"])
      | "\(.[0].v) both PASS and FAIL in \(.[0].p) — possible flaky test"
    ' 2>/dev/null | head -1 || true)
  fi
  if [ -n "$_flaky_evidence" ]; then
    _patterns_json=$(echo "$_patterns_json" | jq -c --arg evidence "$_flaky_evidence" \
      '. + [{"pattern":"flaky_tests","severity":"warn","evidence":$evidence}]' 2>/dev/null || echo "$_patterns_json")
    _signals=$((_signals + 1))
    [ "$_max_severity" -lt 1 ] && _max_severity=1
  fi

  # ── Pattern 2: missing_requirement (WARN) ─────────────────────────────
  # Review verifier PASS + critique/audit verifier WARN/FAIL
  local _has_review_pass _has_critique_warn
  _has_review_pass=$(echo "$_vr_json" | jq -r '
    [.[] | select((.verifier | test("review|pr_review")) and .verdict == "PASS")] | length
  ' 2>/dev/null || echo "0")
  _has_critique_warn=$(echo "$_vr_json" | jq -r '
    [.[] | select((.verifier | test("critique|audit")) and (.verdict == "WARN" or .verdict == "FAIL"))] | length
  ' 2>/dev/null || echo "0")

  if [ "$_has_review_pass" -gt 0 ] && [ "$_has_critique_warn" -gt 0 ]; then
    local _missing_evidence
    _missing_evidence=$(echo "$_vr_json" | jq -r '
      (.[] | select((.verifier | test("review|pr_review")) and .verdict == "PASS") | .verifier) as $rev |
      (.[] | select((.verifier | test("critique|audit")) and (.verdict == "WARN" or .verdict == "FAIL")) | "\(.verifier) \(.verdict)") as $crit |
      "\($rev) PASS but \($crit) — possible missed requirement"
    ' 2>/dev/null | head -1 || echo "Review/critique verdict mismatch detected")
    _patterns_json=$(echo "$_patterns_json" | jq -c --arg evidence "$_missing_evidence" \
      '. + [{"pattern":"missing_requirement","severity":"warn","evidence":$evidence}]' 2>/dev/null || echo "$_patterns_json")
    _signals=$((_signals + 1))
    [ "$_max_severity" -lt 1 ] && _max_severity=1
  fi

  # ── Pattern 3: trivial_pass (WARN) ────────────────────────────────────
  # Non-gate verifier PASS with criteria_total between 1 and 1 (single criterion).
  # Exclude criteria_total=0 (outcome-scored) and known gate verifiers.
  local _trivial_count
  _trivial_count=$(echo "$_vr_json" | jq -r '
    [.[] | select(
      .verdict == "PASS" and
      (.criteria_total // 0) == 1 and
      (.verifier | test("gate_check|return_completeness") | not)
    )] | length
  ' 2>/dev/null || echo "0")

  if [ "$_trivial_count" -gt 0 ]; then
    local _trivial_ids
    _trivial_ids=$(echo "$_vr_json" | jq -r '
      [.[] | select(
        .verdict == "PASS" and
        (.criteria_total // 0) == 1 and
        (.verifier | test("gate_check|return_completeness") | not)
      ) | .verifier] | join(", ")
    ' 2>/dev/null || echo "unknown")
    local _trivial_evidence="${_trivial_ids} PASS with criteria_total=1 — verification too shallow"
    _patterns_json=$(echo "$_patterns_json" | jq -c --arg evidence "$_trivial_evidence" \
      '. + [{"pattern":"trivial_pass","severity":"warn","evidence":$evidence}]' 2>/dev/null || echo "$_patterns_json")
    _signals=$((_signals + 1))
    [ "$_max_severity" -lt 1 ] && _max_severity=1
  fi

  # ── Pattern 4: verdict_disagreement (WARN) ────────────────────────────
  # At least one PASS AND at least one FAIL or BLOCK in the same set, unless
  # flaky_tests (same verifier PASS+FAIL in one phase) already fired.
  local _has_block
  _has_block=$(grep -q "BLOCK" <<<"$_verdicts" && echo "true" || echo "false")

  if [ "$_has_pass" = "true" ] && { [ "$_has_block" = "true" ] || [ "$_has_fail" = "true" ]; }; then
    if ! echo "$_patterns_json" | jq -e '.[] | select(.pattern == "flaky_tests")' >/dev/null 2>&1; then
      local _disagree_evidence
      _disagree_evidence=$(echo "$_vr_json" | jq -r '
        [.[] | "\(.verifier)=\(.verdict)"] | join(", ")
      ' 2>/dev/null || echo "verdicts diverge")
      _patterns_json=$(echo "$_patterns_json" | jq -c --arg evidence "$_disagree_evidence" \
        '. + [{"pattern":"verdict_disagreement","severity":"warn","evidence":$evidence}]' 2>/dev/null || echo "$_patterns_json")
      _signals=$((_signals + 1))
      [ "$_max_severity" -lt 1 ] && _max_severity=1
    fi
  fi

  # ── Pattern 5: incomplete_implementation (WARN) ───────────────────────
  # PASS verifier + RETURN_INCOMPLETE present. RETURN_INCOMPLETE is an
  # IMPLEMENT-phase signal (#418): at VERIFY / PR-REVIEW time the remaining
  # unchecked boxes are the ones those phases own, so the pattern never fires
  # for them even if a caller passes the flag through.
  local _ri_applies="true"
  case "$_phase" in
  VERIFY | PR-REVIEW) _ri_applies="false" ;;
  esac
  if [ "$_has_pass" = "true" ] && [ "$_has_return_incomplete" = "true" ] && [ "$_ri_applies" = "true" ]; then
    local _incomplete_evidence
    _incomplete_evidence=$(echo "$_vr_json" | jq -r '
      [.[] | select(.verdict == "PASS") | .verifier] | join(", ")
    ' 2>/dev/null || echo "unknown")
    _incomplete_evidence="${_incomplete_evidence} PASS but RETURN_INCOMPLETE gate-warn present — unchecked boxes remain"
    _patterns_json=$(echo "$_patterns_json" | jq -c --arg evidence "$_incomplete_evidence" \
      '. + [{"pattern":"incomplete_implementation","severity":"warn","evidence":$evidence}]' 2>/dev/null || echo "$_patterns_json")
    _signals=$((_signals + 1))
    [ "$_max_severity" -lt 1 ] && _max_severity=1
  fi

  # ── Verdict computation ────────────────────────────────────────────────
  local _verdict
  case "$_max_severity" in
  0) _verdict="PASS" ;;
  1) _verdict="WARN" ;;
  *) _verdict="FAIL" ;;
  esac

  # ── Build detail string ────────────────────────────────────────────────
  local _detail
  if [ "$_signals" -eq 0 ]; then
    _detail="All verifiers clean for ${_phase}"
  elif [ "$_signals" -eq 1 ]; then
    local _pattern_name
    _pattern_name=$(echo "$_patterns_json" | jq -r '.[0].pattern' 2>/dev/null || echo "unknown")
    _detail="1 pattern detected: ${_pattern_name}"
  else
    local _pattern_names
    _pattern_names=$(echo "$_patterns_json" | jq -r '[.[].pattern] | join(", ")' 2>/dev/null || echo "multiple")
    _detail="${_signals} patterns detected: ${_pattern_names}"
  fi
  # Enforce 200-char limit
  if [ "${#_detail}" -gt 200 ]; then
    _detail="${_detail:0:197}..."
  fi

  # ── Assemble and emit result ───────────────────────────────────────────
  local _result
  _result=$(jq -n \
    --arg verdict "$_verdict" \
    --argjson signals "$_signals" \
    --arg detail "$_detail" \
    --argjson patterns "$_patterns_json" \
    '{verdict: $verdict, signals: $signals, detail: $detail, patterns: $patterns}' 2>/dev/null)

  if [ -n "$_result" ]; then
    echo "$_result"
  else
    printf '{"verdict":"WARN","signals":0,"detail":"Verdict assembly failed","patterns":[]}\n'
  fi

  return 0
}

# ── Validation helper (P1-5: router-side agent output correction) ──────────────

# validate_phase_inspector takes the agent's claimed META|phase-inspector JSON
# and the deterministic inspect_verifiers output, and returns the corrected
# verdict line (or the original if valid). This closes the determinism boundary:
# the agent can write whatever it wants, but bash has the final word.
#
# Usage: validate_phase_inspector '<agent_json>' '<inspect_json>' '<phase>'
# Prints the final (possibly corrected) JSON for the META|phase-inspector line.

validate_phase_inspector() {
  local _agent_json="$1"
  local _inspect_json="$2"
  local _phase="${3:-unknown}"

  # Deterministic side must be a JSON object; otherwise emit a WARN skeleton.
  if ! jq -es '.[] | type == "object"' <<<"$_inspect_json" >/dev/null 2>&1; then
    jq -cn --arg phase "$_phase" \
      '{phase: $phase, verdict: "WARN", signals: 0, detail: "Deterministic verdict unavailable",
        verifiers_consulted: [], patterns: [], bash_validated: true}'
    return 0
  fi

  # If agent output is unparseable (or not an object), use the deterministic result
  if [ -z "$_agent_json" ] || ! jq -es '.[] | type == "object"' <<<"$_agent_json" >/dev/null 2>&1; then
    jq -c --arg phase "$_phase" \
      '. + {phase: $phase, verifiers_consulted: [], bash_validated: true, agent_overridden: "unparseable"}' \
      <<<"$_inspect_json"
    return 0
  fi

  # Both sides parsed: compare and build in one jq program over --argjson
  # values (typed comparison; no raw agent strings re-enter the JSON).
  # Agreement on verdict and signals keeps the agent's detail/patterns;
  # anything else re-asserts the deterministic result.
  jq -cn --argjson a "$_agent_json" --argjson d "$_inspect_json" --arg phase "$_phase" '
    if $a.verdict == $d.verdict and $a.signals == $d.signals then
      $a + {phase: $phase, bash_validated: true}
    else
      $d + {
        phase: $phase,
        verifiers_consulted: (if ($a.verifiers_consulted | type) == "array" then $a.verifiers_consulted else [] end),
        bash_validated: true,
        agent_overridden: true,
        agent_claim: {verdict: ($a.verdict // null), signals: ($a.signals // null), detail: ($a.detail // null)}
      }
    end'
  return 0
}
