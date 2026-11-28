#!/usr/bin/env bash
# test-dor-semantic-parse.sh — unit tests for lib/dor-semantic-parse.sh
# Usage: bash test-dor-semantic-parse.sh [test_name_filter]
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
PARSER="$LIB_DIR/dor-semantic-parse.sh"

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

_ws=""
_setup() {
  _ws=$(mktemp -d)
}
_teardown() {
  [ -n "$_ws" ] && rm -rf "$_ws"
  _ws=""
}

_OUT=""
_RC=0
_parse() {
  local kind="$1" file="$2" det="${3:-}"
  set +e
  if [ -n "$det" ]; then
    _OUT=$(bash "$PARSER" --kind "$kind" --result-file "$file" --det-result "$det" 2>&1)
  else
    _OUT=$(bash "$PARSER" --kind "$kind" --result-file "$file" 2>&1)
  fi
  _RC=$?
  set -e
}

_canonical_scan() {
  cat >"$_ws/scan.txt" <<'EOF'
=== DOR_SEMANTIC_SCAN ===
SCHEMA_VERSION: 1
TICKET: WIL-123
BODY_HASH: sha256:abc123
PARAPHRASE: Export the report as CSV from the reports screen.
FINDING_1_CODE: MISSING_CORE_AC
FINDING_1_QUOTE: the export should work correctly
FINDING_1_DETAIL: no AC states what correctly means
GAP_REQUIREMENT_COMPLETENESS: finding
GAP_REQUIREMENT_COMPLETENESS_REASON: see FINDING_1
GAP_CONTRADICTORY_REQUIREMENTS: clear
GAP_CONTRADICTORY_REQUIREMENTS_REASON: only one AC exists
GAP_DEEP_SCOPE_AMBIGUITY: clear
GAP_DEEP_SCOPE_AMBIGUITY_REASON: scope table names exactly two screens
GAP_EDGE_CASE_SUFFICIENCY: not-applicable
GAP_EDGE_CASE_SUFFICIENCY_REASON: no branching behaviour
=== END DOR_SEMANTIC_SCAN ===
EOF
}

_canonical_audit() {
  cat >"$_ws/audit.txt" <<'EOF'
=== DOR_SEMANTIC_AUDIT ===
SCHEMA_VERSION: 1
TICKET: WIL-123
BODY_HASH: sha256:abc123
AUDIT_1_CODE: AC_VAGUE
AUDIT_1_VERDICT: agree
AUDIT_1_REASON: matches the vague-term pattern
SCORE_PLAUSIBLE: yes
SCORE_REASON: matches a ticket with AC present but no vplan
=== END DOR_SEMANTIC_AUDIT ===
EOF
}

# ── 3.1: transport / extraction ─────────────────────────────────────────────

test_canonical_scan_valid() {
  _setup
  _canonical_scan
  _parse scan "$_ws/scan.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"parse_status":"ok"' <<<"$_OUT" || ok=0
  grep -q '"code":"MISSING_CORE_AC"' <<<"$_OUT" || ok=0
  grep -q '"requirement_completeness":{"verdict":"finding"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_canonical_audit_valid() {
  _setup
  _canonical_audit
  _parse audit "$_ws/audit.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"parse_status":"ok"' <<<"$_OUT" || ok=0
  grep -q '"code":"AC_VAGUE","verdict":"agree"' <<<"$_OUT" || ok=0
  grep -q '"score_plausible":true' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_block_after_prose() {
  _setup
  {
    echo "Some reasoning prose about the ticket first."
    echo ""
    _canonical_scan >/dev/null
    cat "$_ws/scan.txt"
  } >"$_ws/prosed.txt"
  _parse scan "$_ws/prosed.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"parse_status":"ok"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_reordered_fields_accepted() {
  _setup
  cat >"$_ws/scan.txt" <<'EOF'
=== DOR_SEMANTIC_SCAN ===
TICKET: WIL-123
GAP_EDGE_CASE_SUFFICIENCY: clear
GAP_EDGE_CASE_SUFFICIENCY_REASON: covered
GAP_DEEP_SCOPE_AMBIGUITY: clear
GAP_DEEP_SCOPE_AMBIGUITY_REASON: covered
GAP_CONTRADICTORY_REQUIREMENTS: clear
GAP_CONTRADICTORY_REQUIREMENTS_REASON: covered
GAP_REQUIREMENT_COMPLETENESS: clear
GAP_REQUIREMENT_COMPLETENESS_REASON: covered
BODY_HASH: sha256:abc123
PARAPHRASE: Export the report as CSV from the reports screen.
SCHEMA_VERSION: 1
=== END DOR_SEMANTIC_SCAN ===
EOF
  _parse scan "$_ws/scan.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"findings":\[\]' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_crlf_accepted() {
  _setup
  _canonical_scan
  sed 's/$/\r/' "$_ws/scan.txt" >"$_ws/scan-crlf.txt"
  _parse scan "$_ws/scan-crlf.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"parse_status":"ok"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_indented_markers_accepted() {
  _setup
  _canonical_scan
  sed '1s/^/  /; $s/^/  /' "$_ws/scan.txt" >"$_ws/scan-indent.txt"
  _parse scan "$_ws/scan-indent.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_last_block_wins() {
  _setup
  {
    echo "=== DOR_SEMANTIC_SCAN ==="
    echo "SCHEMA_VERSION: 1"
    echo "TICKET: WIL-000-FIRST"
    echo "BODY_HASH: sha256:first"
    echo "PARAPHRASE: Export the report as CSV from the reports screen."
    echo "GAP_REQUIREMENT_COMPLETENESS: clear"
    echo "GAP_REQUIREMENT_COMPLETENESS_REASON: r"
    echo "GAP_CONTRADICTORY_REQUIREMENTS: clear"
    echo "GAP_CONTRADICTORY_REQUIREMENTS_REASON: r"
    echo "GAP_DEEP_SCOPE_AMBIGUITY: clear"
    echo "GAP_DEEP_SCOPE_AMBIGUITY_REASON: r"
    echo "GAP_EDGE_CASE_SUFFICIENCY: clear"
    echo "GAP_EDGE_CASE_SUFFICIENCY_REASON: r"
    echo "=== END DOR_SEMANTIC_SCAN ==="
    echo ""
    cat "$_ws"/../nonexistent 2>/dev/null || true
  } >"$_ws/two.txt"
  _canonical_scan
  cat "$_ws/scan.txt" >>"$_ws/two.txt"
  _parse scan "$_ws/two.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"ticket":"WIL-123"' <<<"$_OUT" || ok=0
  grep -qv 'WIL-000-FIRST' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_truncated_last_block_uses_prior_complete() {
  _setup
  _canonical_scan
  {
    cat "$_ws/scan.txt"
    echo ""
    echo "=== DOR_SEMANTIC_SCAN ==="
    echo "SCHEMA_VERSION: 1"
    echo "TICKET: WIL-999-TRUNCATED"
  } >"$_ws/trunc.txt"
  _parse scan "$_ws/trunc.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"ticket":"WIL-123"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_lowercase_key_rejected() {
  _setup
  _canonical_scan
  sed 's/^TICKET:/ticket:/' "$_ws/scan.txt" >"$_ws/scan-lc.txt"
  _parse scan "$_ws/scan-lc.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q '"parse_status":"invalid"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_dashed_key_rejected() {
  _setup
  _canonical_scan
  sed 's/^TICKET:/TICK-ET:/' "$_ws/scan.txt" >"$_ws/scan-dash.txt"
  _parse scan "$_ws/scan-dash.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_duplicate_key_rejected() {
  _setup
  _canonical_scan
  echo "TICKET: WIL-DUP" >>"$_ws/scan.txt.tmp"
  sed '/^=== END/i TICKET: WIL-DUP' "$_ws/scan.txt" >"$_ws/scan-dup.txt"
  _parse scan "$_ws/scan-dup.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q 'duplicate' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_json_envelope_accepted() {
  _setup
  _canonical_scan
  local body
  body=$(cat "$_ws/scan.txt")
  jq -n --arg result "$body" '{result: $result, type: "result"}' >"$_ws/scan-json.txt"
  _parse scan "$_ws/scan-json.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"parse_status":"ok"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_stream_json_envelope_accepted() {
  _setup
  _canonical_scan
  local body
  body=$(cat "$_ws/scan.txt")
  {
    jq -nc '{type: "system", subtype: "init"}'
    jq -nc --arg result "$body" '{type: "result", result: $result}'
  } >"$_ws/scan-stream.txt"
  _parse scan "$_ws/scan-stream.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_unknown_code_rejected() {
  _setup
  _canonical_scan
  sed 's/FINDING_1_CODE: MISSING_CORE_AC/FINDING_1_CODE: LOOKS_WEIRD/' "$_ws/scan.txt" >"$_ws/scan-unk.txt"
  _parse scan "$_ws/scan-unk.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q 'not a known code' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_gap_enum_violation_rejected() {
  _setup
  _canonical_scan
  sed 's/GAP_EDGE_CASE_SUFFICIENCY: not-applicable/GAP_EDGE_CASE_SUFFICIENCY: nonsense/' "$_ws/scan.txt" >"$_ws/scan-badgap.txt"
  _parse scan "$_ws/scan-badgap.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_wrong_schema_version_rejected() {
  _setup
  _canonical_scan
  sed 's/SCHEMA_VERSION: 1/SCHEMA_VERSION: 2/' "$_ws/scan.txt" >"$_ws/scan-v2.txt"
  _parse scan "$_ws/scan-v2.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q 'SCHEMA_VERSION' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_absent_block_is_exit_1() {
  _setup
  echo "No block here, just prose." >"$_ws/none.txt"
  _parse scan "$_ws/none.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q '"parse_status":"invalid"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_missing_file_is_parser_error() {
  _setup
  _parse scan "$_ws/does-not-exist.txt"
  local ok=1
  [ "$_RC" -eq 2 ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_shell_metachars_inert() {
  _setup
  _canonical_scan
  sed 's/no AC states what correctly means/$(touch \/tmp\/dor-semantic-pwned)/' "$_ws/scan.txt" >"$_ws/scan-inj.txt"
  rm -f /tmp/dor-semantic-pwned
  _parse scan "$_ws/scan-inj.txt"
  local ok=1
  [ ! -f /tmp/dor-semantic-pwned ] || ok=0
  grep -qF '$(touch /tmp/dor-semantic-pwned)' <<<"$_OUT" || ok=0
  rm -f /tmp/dor-semantic-pwned
  _teardown
  [ "$ok" = "1" ]
}

test_unicode_values_preserved() {
  _setup
  _canonical_scan
  sed 's/no AC states what correctly means/no AC states 正しく means — 日本語 café/' "$_ws/scan.txt" >"$_ws/scan-uni.txt"
  _parse scan "$_ws/scan-uni.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '日本語' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── 3.2: contract cases ──────────────────────────────────────────────────

test_missing_gap_verdict_rejected() {
  _setup
  _canonical_scan
  grep -v '^GAP_EDGE_CASE_SUFFICIENCY' "$_ws/scan.txt" >"$_ws/scan-nogap.txt"
  # re-close block
  sed -i '/=== END/d' "$_ws/scan-nogap.txt"
  echo "=== END DOR_SEMANTIC_SCAN ===" >>"$_ws/scan-nogap.txt"
  _parse scan "$_ws/scan-nogap.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q 'GAP_EDGE_CASE_SUFFICIENCY' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_contradiction_without_quote_b_rejected() {
  _setup
  cat >"$_ws/scan.txt" <<'EOF'
=== DOR_SEMANTIC_SCAN ===
SCHEMA_VERSION: 1
TICKET: WIL-123
BODY_HASH: sha256:abc123
PARAPHRASE: Export the report as CSV from the reports screen.
FINDING_1_CODE: CONTRADICTORY_REQUIREMENTS
FINDING_1_QUOTE: all fields are optional
GAP_REQUIREMENT_COMPLETENESS: clear
GAP_REQUIREMENT_COMPLETENESS_REASON: r
GAP_CONTRADICTORY_REQUIREMENTS: finding
GAP_CONTRADICTORY_REQUIREMENTS_REASON: see FINDING_1
GAP_DEEP_SCOPE_AMBIGUITY: clear
GAP_DEEP_SCOPE_AMBIGUITY_REASON: r
GAP_EDGE_CASE_SUFFICIENCY: clear
GAP_EDGE_CASE_SUFFICIENCY_REASON: r
=== END DOR_SEMANTIC_SCAN ===
EOF
  _parse scan "$_ws/scan.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q 'QUOTE_B' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_hard_code_not_audited_rejected() {
  _setup
  echo '{"missing": ["SCOPE_MISSING"], "advisory": []}' >"$_ws/det.json"
  _canonical_audit
  _parse audit "$_ws/audit.txt" "$_ws/det.json"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q 'not audited\|AUDIT_n entry' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_advisory_code_not_audited_accepted() {
  _setup
  echo '{"missing": ["AC_VAGUE"], "advisory": ["VPLAN_MISSING"]}' >"$_ws/det.json"
  _canonical_audit
  _parse audit "$_ws/audit.txt" "$_ws/det.json"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_disputed_without_reason_rejected() {
  _setup
  cat >"$_ws/audit.txt" <<'EOF'
=== DOR_SEMANTIC_AUDIT ===
SCHEMA_VERSION: 1
TICKET: WIL-123
BODY_HASH: sha256:abc123
AUDIT_1_CODE: AC_VAGUE
AUDIT_1_VERDICT: disputed
AUDIT_1_REASON:
SCORE_PLAUSIBLE: yes
SCORE_REASON: ok
=== END DOR_SEMANTIC_AUDIT ===
EOF
  _parse audit "$_ws/audit.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q 'disputed' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_secret_shaped_value_redacted() {
  _setup
  cat >"$_ws/audit.txt" <<'EOF'
=== DOR_SEMANTIC_AUDIT ===
SCHEMA_VERSION: 1
TICKET: WIL-123
BODY_HASH: sha256:abc123
AUDIT_1_CODE: AC_VAGUE
AUDIT_1_VERDICT: agree
AUDIT_1_REASON: leaked token ghp_1234567890abcdefghij1234567890 in the reason
SCORE_PLAUSIBLE: yes
SCORE_REASON: ok
=== END DOR_SEMANTIC_AUDIT ===
EOF
  _parse audit "$_ws/audit.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -qv 'ghp_1234567890abcdefghij1234567890' <<<"$_OUT" || ok=0
  grep -q 'REDACTED' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── planner-refinement-convergence D5: AUDIT_n_QUOTE ──────────────────────

test_audit_quote_parsed() {
  _setup
  cat >"$_ws/audit.txt" <<'EOF'
=== DOR_SEMANTIC_AUDIT ===
SCHEMA_VERSION: 1
TICKET: WIL-123
BODY_HASH: sha256:abc123
AUDIT_1_CODE: VPLAN_ROW_GAP
AUDIT_1_VERDICT: disputed
AUDIT_1_REASON: one row covers two criteria
AUDIT_1_QUOTE: - [ ] UAT
AUDIT_2_CODE: AC_VAGUE
AUDIT_2_VERDICT: agree
AUDIT_2_REASON: matches the vague-term pattern
SCORE_PLAUSIBLE: yes
SCORE_REASON: r
=== END DOR_SEMANTIC_AUDIT ===
EOF
  _parse audit "$_ws/audit.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  echo "$_OUT" | jq -e '.audit[0].quote == "- [ ] UAT"' >/dev/null 2>&1 || ok=0
  # No AUDIT_2_QUOTE: that entry carries no quote key at all.
  echo "$_OUT" | jq -e '.audit[1] | has("quote") | not' >/dev/null 2>&1 || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_audit_quote_fixture_pair() {
  _setup
  local fx="$TEST_DIR/fixtures/dor/semantic"
  sed -e 's|@TICKET@|WIL-29|' -e 's|@BODY_HASH@|sha256:abc|' "$fx/29-audit.txt" >"$_ws/audit.txt"
  sed -e 's|@TICKET@|WIL-29|' -e 's|@BODY_HASH@|sha256:abc|' "$fx/29-scan.txt" >"$_ws/scan.txt"
  local ok=1
  _parse audit "$_ws/audit.txt"
  [ "$_RC" -eq 0 ] || ok=0
  echo "$_OUT" | jq -e '.audit[0] | .code == "VPLAN_ROW_GAP" and .verdict == "disputed"
    and .quote == "- [ ] Criteria 2 and 3 are verified together in Verification Plan row 2"' >/dev/null 2>&1 || ok=0
  _parse scan "$_ws/scan.txt"
  [ "$_RC" -eq 0 ] || ok=0
  echo "$_OUT" | jq -e '.findings == []' >/dev/null 2>&1 || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── 3.3: sourcing / drift guards ─────────────────────────────────────────

test_sourcing_does_not_enable_errexit() {
  local out
  out=$(bash -c '
    set +e
    source "'"$PARSER"'"
    case "$-" in *e*) echo LEAKED ;; *) echo CLEAN ;; esac
  ')
  [ "$out" = "CLEAN" ]
}

test_schema_doc_enums_match_parser() {
  local schema_doc="$LIB_DIR/../docs/dor-semantic-schema.md"
  [ -f "$schema_doc" ] || return 1
  local ok=1
  local c
  for c in MISSING_CORE_AC NEEDS_HUMAN_DECISION INTENT_AC_MISMATCH \
    CONTRADICTORY_REQUIREMENTS SCOPE_AMBIGUOUS EDGE_CASE_GAP \
    UNSTATED_DEPENDENCY AC_NOT_TESTABLE INCOHERENT_CHANGE PARAPHRASE; do
    grep -q "$c" "$schema_doc" || {
      echo "code $c not in schema doc" >&2
      ok=0
    }
  done
  for v in agree disputed uncertain; do
    grep -q "$v" "$schema_doc" || {
      echo "verdict $v not in schema doc" >&2
      ok=0
    }
  done
  for v in clear finding not-applicable; do
    grep -q "$v" "$schema_doc" || {
      echo "gap verdict $v not in schema doc" >&2
      ok=0
    }
  done
  [ "$ok" = "1" ]
}

# ── dor-semantic-paraphrase: PARAPHRASE line ─────────────────────────────

test_paraphrase_in_output() {
  _setup
  _canonical_scan
  _parse scan "$_ws/scan.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"paraphrase":"Export the report as CSV from the reports screen."' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_paraphrase_missing_rejected() {
  _setup
  _canonical_scan
  grep -v '^PARAPHRASE:' "$_ws/scan.txt" >"$_ws/scan-np.txt"
  _parse scan "$_ws/scan-np.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q '"parse_status":"invalid"' <<<"$_OUT" || ok=0
  grep -q 'PARAPHRASE' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_paraphrase_empty_rejected() {
  _setup
  _canonical_scan
  sed 's/^PARAPHRASE:.*/PARAPHRASE:   /' "$_ws/scan.txt" >"$_ws/scan-pe.txt"
  _parse scan "$_ws/scan-pe.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q 'PARAPHRASE' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_paraphrase_multiline_rejected() {
  _setup
  _canonical_scan
  sed 's/^PARAPHRASE:.*/PARAPHRASE: export the report\nand also email it to the owner/' "$_ws/scan.txt" >"$_ws/scan-pm.txt"
  _parse scan "$_ws/scan-pm.txt"
  local ok=1
  [ "$_RC" -eq 1 ] || ok=0
  grep -q '"parse_status":"invalid"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

# Rehearsal F49: an over-long paraphrase is cut to 400 characters, not
# rejected; the rest of the scan (findings, gaps) is kept.
test_paraphrase_too_long_cut() {
  _setup
  _canonical_scan
  local long p
  long=$(printf 'x%.0s' $(seq 1 403))
  sed "s/^PARAPHRASE:.*/PARAPHRASE: ${long}/" "$_ws/scan.txt" >"$_ws/scan-pl.txt"
  _parse scan "$_ws/scan-pl.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"parse_status":"ok"' <<<"$_OUT" || ok=0
  grep -q 'WARN: PARAPHRASE cut from 403 to 400' <<<"$_OUT" || ok=0
  p=$(grep '^{' <<<"$_OUT" | jq -r '.paraphrase')
  [ "${#p}" -eq 400 ] || ok=0
  [ "${p: -3}" = "..." ] || ok=0
  [ "$(grep '^{' <<<"$_OUT" | jq '.findings | length')" -ge 1 ] || ok=0
  # exactly 400 characters is kept as written
  long=$(printf 'y%.0s' $(seq 1 400))
  sed "s/^PARAPHRASE:.*/PARAPHRASE: ${long}/" "$_ws/scan.txt" >"$_ws/scan-p4.txt"
  _parse scan "$_ws/scan-p4.txt"
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(grep '^{' <<<"$_OUT" | jq -r '.paraphrase')" = "$long" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_incoherent_change_parsed() {
  _setup
  _canonical_scan
  sed -e 's/^FINDING_1_CODE:.*/FINDING_1_CODE: INCOHERENT_CHANGE/' \
    "$_ws/scan.txt" >"$_ws/scan-ic.txt"
  _parse scan "$_ws/scan-ic.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"code":"INCOHERENT_CHANGE","dimension":"intent"' <<<"$_OUT" || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_audit_needs_no_paraphrase() {
  _setup
  _canonical_audit
  _parse audit "$_ws/audit.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  grep -q '"paraphrase"' <<<"$_OUT" && ok=0
  _teardown
  [ "$ok" = "1" ]
}

# ── run ──────────────────────────────────────────────────────────────────

# ── sourced UNSTATED_DEPENDENCY (planner-draft-blocker-context D3) ──────────

# _sourced_scan <code> <source-lines> — the canonical scan with FINDING_2 of
# <code> and the given SOURCE lines.
_sourced_scan() {
  _canonical_scan
  sed -i '/^GAP_REQUIREMENT_COMPLETENESS: /i\
FINDING_2_CODE: '"$1"'\
FINDING_2_QUOTE: the export uses the shared report query\
FINDING_2_DETAIL: the query module is assumed' "$_ws/scan.txt"
  if [ -n "$2" ]; then
    printf '%s\n' "$2" >"$_ws/src.lines"
    sed -i "/^FINDING_2_DETAIL: /r $_ws/src.lines" "$_ws/scan.txt"
  fi
}

test_source_fields_parsed() {
  _setup
  _sourced_scan UNSTATED_DEPENDENCY $'FINDING_2_SOURCE: DRAFT-report-query\nFINDING_2_SOURCE_QUOTE: The shared report query lives in `reports/query.ts`, exported as `runReport`.'
  _parse scan "$_ws/scan.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(jq -r '.findings[1].source' <<<"$_OUT")" = "DRAFT-report-query" ] || ok=0
  [ "$(jq -r '.findings[1].source_quote' <<<"$_OUT")" = 'The shared report query lives in `reports/query.ts`, exported as `runReport`.' ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_source_dropped_on_other_code() {
  _setup
  _sourced_scan EDGE_CASE_GAP $'FINDING_2_SOURCE: DRAFT-report-query\nFINDING_2_SOURCE_QUOTE: The shared report query lives in reports/query.ts.'
  _parse scan "$_ws/scan.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(jq -c '.findings[1] | keys' <<<"$_OUT")" = '["code","detail","dimension","quote","quote_b"]' ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_source_quote_without_source_dropped() {
  _setup
  _sourced_scan UNSTATED_DEPENDENCY 'FINDING_2_SOURCE_QUOTE: The shared report query lives in reports/query.ts.'
  _parse scan "$_ws/scan.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(jq -c '.findings[1] | has("source") or has("source_quote")' <<<"$_OUT")" = "false" ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

test_unsourced_finding_has_no_source_keys() {
  _setup
  _sourced_scan UNSTATED_DEPENDENCY ""
  _parse scan "$_ws/scan.txt"
  local ok=1
  [ "$_RC" -eq 0 ] || ok=0
  [ "$(jq -c '[.findings[] | keys]' <<<"$_OUT")" = '[["code","detail","dimension","quote","quote_b"],["code","detail","dimension","quote","quote_b"]]' ] || ok=0
  _teardown
  [ "$ok" = "1" ]
}

FILTER="${1:-}"
for t in test_canonical_scan_valid test_canonical_audit_valid \
  test_block_after_prose test_reordered_fields_accepted test_crlf_accepted \
  test_indented_markers_accepted test_last_block_wins \
  test_truncated_last_block_uses_prior_complete test_lowercase_key_rejected \
  test_dashed_key_rejected test_duplicate_key_rejected \
  test_json_envelope_accepted test_stream_json_envelope_accepted \
  test_unknown_code_rejected test_gap_enum_violation_rejected \
  test_wrong_schema_version_rejected test_absent_block_is_exit_1 \
  test_missing_file_is_parser_error test_shell_metachars_inert \
  test_unicode_values_preserved test_missing_gap_verdict_rejected \
  test_contradiction_without_quote_b_rejected test_hard_code_not_audited_rejected \
  test_advisory_code_not_audited_accepted test_disputed_without_reason_rejected \
  test_secret_shaped_value_redacted test_sourcing_does_not_enable_errexit \
  test_schema_doc_enums_match_parser test_audit_quote_parsed \
  test_audit_quote_fixture_pair test_paraphrase_in_output \
  test_paraphrase_missing_rejected test_paraphrase_empty_rejected \
  test_paraphrase_multiline_rejected test_paraphrase_too_long_cut \
  test_incoherent_change_parsed test_audit_needs_no_paraphrase \
  test_source_fields_parsed test_source_dropped_on_other_code \
  test_source_quote_without_source_dropped test_unsourced_finding_has_no_source_keys; do
  if [ -n "$FILTER" ] && [[ "$t" != *"$FILTER"* ]]; then continue; fi
  _run "$t" "$t"
done

echo "---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
