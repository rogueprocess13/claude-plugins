#!/usr/bin/env bash
# test-planner-crosscheck.sh — Tests for planner-crosscheck.sh (issue #178
# wiring) and the phase-sequence / gate changes it depends on.
#
# Run: bash ticket-planner/lib/tests/test-planner-crosscheck.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-router.sh"
source "${LIB_DIR}/planner-crosscheck.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

export REPOS_ROOT="${TMPDIR}/repos"
mkdir -p "$REPOS_ROOT"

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

echo "=== planner-crosscheck tests ==="

# ── Phase sequence and gate wiring ──────────────────────────────────────────

echo "--- phase sequence ---"

seq=()
planner_phase_sequence seq
joined="${seq[*]}"
case "$joined" in
*"Consensus Crosscheck EpicGen"*) pass "Crosscheck sits between Consensus and EpicGen" ;;
*) fail "Crosscheck sits between Consensus and EpicGen" "sequence: $joined" ;;
esac

if [ "${#seq[@]}" -eq "$(planner_phase_count)" ]; then
  pass "phase sequence length matches planner_phase_count"
else
  fail "phase sequence length matches planner_phase_count" "got ${#seq[@]}: $joined"
fi

if [ "$PLANNER_DRY_RUN_PHASE" = "Crosscheck" ]; then
  pass "PLANNER_DRY_RUN_PHASE is Crosscheck"
else
  fail "PLANNER_DRY_RUN_PHASE is Crosscheck" "got '$PLANNER_DRY_RUN_PHASE'"
fi

if [ "$PLANNER_CREATE_GATE_PHASE" = "Crosscheck" ]; then
  pass "PLANNER_CREATE_GATE_PHASE is Crosscheck"
else
  fail "PLANNER_CREATE_GATE_PHASE is Crosscheck" "got '$PLANNER_CREATE_GATE_PHASE'"
fi

# ── Fixture initiative ───────────────────────────────────────────────────────

INIT_ID="INIT-1700000000-1234"
STATE_DIR="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT_ID}"
mkdir -p "${STATE_DIR}/artifacts/specs"

planner_state_init "$INIT_ID" "test idea for crosscheck wiring"
planner_state_write "$INIT_ID" "Appraisal" "scope" "done" "ok"
planner_state_write "$INIT_ID" "Discovery" "explore" "done" "ok"
planner_state_write "$INIT_ID" "Architecture" "decide" "done" "ok"
planner_state_write "$INIT_ID" "Specify" "synthesize" "start" "writing specs for 1 tickets"
planner_state_write "$INIT_ID" "Specify" "synthesize" "done" "ok"
planner_state_write "$INIT_ID" "Review" "critique" "done" "ok"
planner_state_write "$INIT_ID" "Consensus" "resolve" "done" "ok"

cat >"${STATE_DIR}/artifacts/consensus.md" <<'EOF'
# Consensus

Nothing to resolve here — single-ticket initiative.
EOF

cat >"${STATE_DIR}/artifacts/specs/vs-a.md" <<'EOF'
# vs-a

## Description

A clean spec with no citations and no precedent claims.

## Signals

```json
{"TargetSymbols": ""}
```
EOF

# ── Clean run ────────────────────────────────────────────────────────────────

echo "--- clean run ---"

# Specify end: bash records the spec list carve scope compares (seam-bash-derives).
planner_specify_result_write "$INIT_ID" >/dev/null
if planner_crosscheck_run "$INIT_ID"; then
  pass "clean artifacts: planner_crosscheck_run returns 0"
else
  fail "clean artifacts: planner_crosscheck_run returns 0" "returned nonzero"
fi

log_file=$(planner_state_log "$INIT_ID")

if grep -q "|Crosscheck|check|start|" "$log_file"; then
  pass "clean run: Crosscheck|check|start written"
else
  fail "clean run: Crosscheck|check|start written" "missing from log"
fi

if grep -q "|Crosscheck|check|done|" "$log_file"; then
  pass "clean run: Crosscheck|check|done written"
else
  fail "clean run: Crosscheck|check|done written" "missing from log"
fi

if grep -q "|META|crosscheck|fail|" "$log_file"; then
  fail "clean run: no META|crosscheck|fail entries" "found one unexpectedly"
else
  pass "clean run: no META|crosscheck|fail entries"
fi

if [ -z "$(planner_position_derive "$INIT_ID")" ] || [ "$(planner_position_derive "$INIT_ID")" != "Crosscheck" ]; then
  pass "clean run: position derive advances past Crosscheck"
else
  fail "clean run: position derive advances past Crosscheck" "still at Crosscheck"
fi

summary=$(planner_crosscheck_findings_summary "$INIT_ID")
if [ -z "$summary" ]; then
  pass "clean run: findings summary is empty"
else
  fail "clean run: findings summary is empty" "got: $summary"
fi

# ── Dirty run (fresh initiative, bad citation) ──────────────────────────────

echo "--- dirty run ---"

INIT_ID2="INIT-1700000001-5678"
STATE_DIR2="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT_ID2}"
mkdir -p "${STATE_DIR2}/artifacts/specs"

planner_state_init "$INIT_ID2" "test idea for dirty crosscheck"
for p in Appraisal Discovery Architecture Specify Review Consensus; do
  planner_state_write "$INIT_ID2" "$p" "step" "done" "ok"
done

cat >"${STATE_DIR2}/artifacts/consensus.md" <<'EOF'
# Consensus
EOF

cat >"${STATE_DIR2}/artifacts/specs/vs-b.md" <<'EOF'
# vs-b

## Description

Cites a file that does not exist under REPOS_ROOT: lib/nonexistent-helper.ts:42.
EOF

# Specify end: bash records the spec list carve scope compares (seam-bash-derives).
planner_specify_result_write "$INIT_ID2" >/dev/null
if planner_crosscheck_run "$INIT_ID2"; then
  fail "dirty artifacts: planner_crosscheck_run returns 1" "returned 0"
else
  pass "dirty artifacts: planner_crosscheck_run returns 1"
fi

log_file2=$(planner_state_log "$INIT_ID2")

if grep -q "|META|crosscheck|fail|CITATION_UNRESOLVED " "$log_file2"; then
  pass "dirty run: CITATION_UNRESOLVED emitted as META|crosscheck|fail"
else
  fail "dirty run: CITATION_UNRESOLVED emitted as META|crosscheck|fail" "$(grep 'crosscheck' "$log_file2")"
fi

if grep -q "|Crosscheck|check|fail|" "$log_file2"; then
  pass "dirty run: Crosscheck|check|fail written"
else
  fail "dirty run: Crosscheck|check|fail written" "missing"
fi

if [ "$(planner_position_derive "$INIT_ID2")" = "Crosscheck" ]; then
  pass "dirty run: position derive stays at Crosscheck for retry"
else
  fail "dirty run: position derive stays at Crosscheck for retry" "got $(planner_position_derive "$INIT_ID2")"
fi

summary2=$(planner_crosscheck_findings_summary "$INIT_ID2")
case "$summary2" in
*"blocking CITATION_UNRESOLVED"*) pass "dirty run: findings summary lists CITATION_UNRESOLVED as blocking" ;;
*) fail "dirty run: findings summary lists CITATION_UNRESOLVED as blocking" "got: $summary2" ;;
esac
case "$summary2" in
*"TOTAL: 1 blocking, 0 warn, 0 accepted"*) pass "dirty run: findings summary TOTAL line is correct" ;;
*) fail "dirty run: findings summary TOTAL line is correct" "got: $summary2" ;;
esac

# Fix the artifact and re-run — resume should succeed and advance.
cat >"${STATE_DIR2}/artifacts/specs/vs-b.md" <<'EOF'
# vs-b

## Description

Citation removed after the operator fixed the spec.
EOF

if planner_crosscheck_run "$INIT_ID2"; then
  pass "resume after fix: planner_crosscheck_run returns 0"
else
  fail "resume after fix: planner_crosscheck_run returns 0" "still nonzero"
fi

if grep -q "|Crosscheck|check|done|" "$log_file2"; then
  pass "resume after fix: Crosscheck|check|done written (fail→done retry allowed)"
else
  fail "resume after fix: Crosscheck|check|done written (fail→done retry allowed)" "missing"
fi

pos=$(planner_position_derive "$INIT_ID2")
if [ "$pos" = "EpicGen" ]; then
  pass "resume after fix: position derive advances to EpicGen"
else
  fail "resume after fix: position derive advances to EpicGen" "got '$pos'"
fi

# Findings summary is scoped to the latest attempt only — the earlier
# CITATION_UNRESOLVED finding must not still report as outstanding once the
# artifact was fixed and Crosscheck re-ran clean (#176 AC5).
summary2_after_fix=$(planner_crosscheck_findings_summary "$INIT_ID2")
if [ -z "$summary2_after_fix" ]; then
  pass "resume after fix: findings summary is empty (scoped to latest attempt)"
else
  fail "resume after fix: findings summary is empty (scoped to latest attempt)" "got: $summary2_after_fix"
fi

# ── --accept override (#222) ────────────────────────────────────────────────

echo "--- accept override ---"

INIT_ID3="INIT-1700000002-9012"
STATE_DIR3="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT_ID3}"
mkdir -p "${STATE_DIR3}/artifacts/specs"

planner_state_init "$INIT_ID3" "test idea for accept override"
for p in Appraisal Discovery Architecture Specify Review Consensus; do
  planner_state_write "$INIT_ID3" "$p" "step" "done" "ok"
done

cat >"${STATE_DIR3}/artifacts/consensus.md" <<'EOF'
# Consensus
EOF

cat >"${STATE_DIR3}/artifacts/specs/vs-c.md" <<'EOF'
# vs-c

## Description

Cites a file that does not exist under REPOS_ROOT: lib/still-missing.ts:1.
EOF

log_file3=$(planner_state_log "$INIT_ID3")

# Unaccepted: the finding blocks, same as the dirty run above.
# Specify end: bash records the spec list carve scope compares (seam-bash-derives).
planner_specify_result_write "$INIT_ID3" >/dev/null
if planner_crosscheck_run "$INIT_ID3"; then
  fail "accept: unaccepted CITATION_UNRESOLVED still blocks" "returned 0"
else
  pass "accept: unaccepted CITATION_UNRESOLVED still blocks"
fi

# Operator accepts the code — this is what `resume <ID> --accept CODE:"reason"`
# persists in SKILL.md step 2b, before the dispatch loop reaches Crosscheck again.
planner_crosscheck_accept_set "$INIT_ID3" "CITATION_UNRESOLVED" "documented in consensus.md, not a real citation"

if grep -q '|META|crosscheck|accepted|CITATION_UNRESOLVED documented in consensus.md, not a real citation' "$log_file3"; then
  pass "accept: planner_crosscheck_accept_set writes META|crosscheck|accepted"
else
  fail "accept: planner_crosscheck_accept_set writes META|crosscheck|accepted" "$(grep 'crosscheck' "$log_file3")"
fi

# Re-run: the same finding recurs (artifact unchanged) but is now non-blocking.
if planner_crosscheck_run "$INIT_ID3"; then
  pass "accept: accepted CITATION_UNRESOLVED is non-blocking on the next run"
else
  fail "accept: accepted CITATION_UNRESOLVED is non-blocking on the next run" "returned nonzero"
fi

if [ "$(planner_position_derive "$INIT_ID3")" = "EpicGen" ]; then
  pass "accept: position derive advances past Crosscheck once accepted"
else
  fail "accept: position derive advances past Crosscheck once accepted" "got $(planner_position_derive "$INIT_ID3")"
fi

accept_summary=$(planner_crosscheck_findings_summary "$INIT_ID3")
case "$accept_summary" in
*"accepted CITATION_UNRESOLVED"*) pass "accept: findings summary lists CITATION_UNRESOLVED as accepted" ;;
*) fail "accept: findings summary lists CITATION_UNRESOLVED as accepted" "got: $accept_summary" ;;
esac
case "$accept_summary" in
*"TOTAL: 0 blocking, 0 warn, 1 accepted"*) pass "accept: findings summary TOTAL line counts the accepted finding" ;;
*) fail "accept: findings summary TOTAL line counts the accepted finding" "got: $accept_summary" ;;
esac

# ── Grouped findings report (#233) ──────────────────────────────────────────

echo "--- findings report ---"

# Clean initiative: the report is empty, same as the summary.
if [ -z "$(planner_crosscheck_findings_report "$INIT_ID")" ]; then
  pass "report: clean run produces no output"
else
  fail "report: clean run produces no output" "got: $(planner_crosscheck_findings_report "$INIT_ID")"
fi

# Fresh initiative with one hand-written finding of every message shape the
# check families emit — the report is pure presentation over the state log, so
# writing the log directly is the honest way to cover shapes the fixtures above
# cannot all produce.
INIT_ID4="INIT-1700000003-3456"
STATE_DIR4="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT_ID4}"
mkdir -p "${STATE_DIR4}/artifacts/specs"

planner_state_init "$INIT_ID4" "test idea for findings report"
planner_state_write "$INIT_ID4" "Crosscheck" "check" "start" "running checks"

ART4="${STATE_DIR4}/artifacts"
planner_state_write "$INIT_ID4" "META" "crosscheck" "fail" \
  "CITATION_UNRESOLVED ${ART4}/specs/vs-1.md:12 → lib/nope.ts:42 (no file under REPOS_ROOT matches 'lib/nope.ts')"
planner_state_write "$INIT_ID4" "META" "crosscheck" "fail" \
  "CITATION_UNRESOLVED ${ART4}/specs/vs-1.md:31 → lib/gone.ts:9 (no file under REPOS_ROOT matches 'lib/gone.ts')"
planner_state_write "$INIT_ID4" "META" "crosscheck" "fail" \
  "PRECEDENT_NOT_FOUND ${ART4}/specs/vs-1.md:44 → identifier 'fooBar' has zero matches under REPOS_ROOT"
planner_state_write "$INIT_ID4" "META" "crosscheck" "fail" \
  "DANGLING_BLOCKED_BY vs-2.md references blocked-by:vs-9 which does not resolve to any sibling spec in this initiative"
planner_state_write "$INIT_ID4" "META" "crosscheck" "fail" \
  'CONTRACT_MISMATCH `Invoice` borrowed by INIT-x/vs-3.md from INIT-y/vs-7.md — field sets differ | INIT-x: "a" | INIT-y: "b"'
planner_state_write "$INIT_ID4" "META" "crosscheck" "fail" \
  "SIGNALS_UNIFORM 3 specs share byte-identical Signals JSON: vs-1.md vs-2.md vs-3.md — {}"
planner_state_write "$INIT_ID4" "META" "crosscheck" "warn" \
  "info DISCOVERY_GAP_UNRESOLVED ${ART4}/discovery.md:8 → \"unknown auth model\" not recorded in proposal.md Out of Scope"

report=$(planner_crosscheck_findings_report "$INIT_ID4")

case "$report" in
*"specs/vs-1.md"*) pass "report: spec path is shown relative to artifacts/" ;;
*) fail "report: spec path is shown relative to artifacts/" "got: $report" ;;
esac

case "$report" in
*"$ART4"*) fail "report: absolute artifact paths are not printed" "got: $report" ;;
*) pass "report: absolute artifact paths are not printed" ;;
esac

case "$report" in
*"CITATION_UNRESOLVED — 2 blocking"*) pass "report: same-file findings of one code are grouped with a count" ;;
*) fail "report: same-file findings of one code are grouped with a count" "got: $report" ;;
esac

case "$report" in
*"L12  lib/nope.ts:42"*) pass "report: offending token is quoted inline against its spec line" ;;
*) fail "report: offending token is quoted inline against its spec line" "got: $report" ;;
esac

case "$report" in
*"fix: path does not resolve under REPOS_ROOT"*) pass "report: canned fix hint is rendered per code" ;;
*) fail "report: canned fix hint is rendered per code" "got: $report" ;;
esac

# A file named mid-message (no leading `file:line` locus) still groups.
case "$report" in
*"vs-2.md"*"DANGLING_BLOCKED_BY"*) pass "report: mid-message .md filename groups the finding" ;;
*) fail "report: mid-message .md filename groups the finding" "got: $report" ;;
esac

# CONTRACT_MISMATCH messages contain " | " — the detail must survive whole.
case "$report" in
*'INIT-y: "b"'*) pass "report: pipes inside a finding message are not truncated" ;;
*) fail "report: pipes inside a finding message are not truncated" "got: $report" ;;
esac

case "$report" in
*"(cross-file)"*"SIGNALS_UNIFORM"*) pass "report: set-wide codes group under (cross-file)" ;;
*) fail "report: set-wide codes group under (cross-file)" "got: $report" ;;
esac

# A finding with a file but no line number must not render an empty "L".
if grep -q '^    vs-2\.md references' <<<"$report"; then
  pass "report: file-only finding renders without an L prefix"
else
  fail "report: file-only finding renders without an L prefix" "got: $report"
fi

case "$report" in
*"DISCOVERY_GAP_UNRESOLVED — 1 warn"*) pass "report: warn findings are labelled warn, not blocking" ;;
*) fail "report: warn findings are labelled warn, not blocking" "got: $report" ;;
esac

case "$report" in
*"TOTAL: 6 blocking, 1 warn, 0 accepted across 5 artifact group(s), 6 code(s)"*)
  pass "report: TOTAL line counts findings, groups and codes"
  ;;
*) fail "report: TOTAL line counts findings, groups and codes" "got: $report" ;;
esac

# Scoping: a second attempt supersedes the first, exactly like the summary.
planner_state_write "$INIT_ID4" "Crosscheck" "check" "fail" "6 blocking finding(s), 1 warn, 0 accepted"
planner_state_write "$INIT_ID4" "Crosscheck" "check" "start" "re-running after fixes"
planner_state_write "$INIT_ID4" "META" "crosscheck" "fail" \
  "CONTRACT_UNDEFINED ${ART4}/specs/vs-5.md \`Ledger\` declares new fields without canonical names: \"totals\""

report2=$(planner_crosscheck_findings_report "$INIT_ID4")
case "$report2" in
*"CITATION_UNRESOLVED"*) fail "report: scoped to the most recent attempt" "stale finding still listed: $report2" ;;
*"specs/vs-5.md"*) pass "report: scoped to the most recent attempt" ;;
*) fail "report: scoped to the most recent attempt" "got: $report2" ;;
esac

# An unknown code still renders — with the fallback hint, not a crash.
planner_state_write "$INIT_ID4" "META" "crosscheck" "fail" "SOME_NEW_CODE vs-6.md has a problem"
case "$(planner_crosscheck_findings_report "$INIT_ID4")" in
*"SOME_NEW_CODE"*"no canned hint for this code"*) pass "report: unknown code falls back to a generic hint" ;;
*) fail "report: unknown code falls back to a generic hint" "got: $(planner_crosscheck_findings_report "$INIT_ID4")" ;;
esac

# Long details are truncated rather than swamping the report.
PLANNER_CROSSCHECK_REPORT_WIDTH=40
long_report=$(planner_crosscheck_findings_report "$INIT_ID4")
unset PLANNER_CROSSCHECK_REPORT_WIDTH
case "$long_report" in
*"..."*) pass "report: PLANNER_CROSSCHECK_REPORT_WIDTH truncates long detail lines" ;;
*) fail "report: PLANNER_CROSSCHECK_REPORT_WIDTH truncates long detail lines" "got: $long_report" ;;
esac

# ── Per-instance accept table (planner-crosscheck-ownership D10) ────────────
#
# A test-only code, FAKE_INSTANCE, registered with its own instance and parse
# functions: the table, not a PARAM_LITERAL special case, decides how it is
# accepted.

echo "--- per-instance accept table ---"

_fake_instance() {
  [[ "$1" =~ --accept\ FAKE_INSTANCE@([a-z0-9-]+): ]] || return 0
  printf 'FAKE_INSTANCE@%s\n' "${BASH_REMATCH[1]}"
}
_fake_parse() {
  case "$1" in
  FAKE_INSTANCE@?*:?*) ;;
  *)
    echo "ERROR: --accept FAKE_INSTANCE is per instance (got '$1')" >&2
    return 1
    ;;
  esac
  local rest="${1#FAKE_INSTANCE@}"
  printf 'FAKE_INSTANCE@%s\t%s\n' "${rest%%:*}" "${rest#*:}"
}

for fn in planner_crosscheck_instance_field planner_crosscheck_is_instance_code; do
  declare -f "$fn" >/dev/null || fail "$fn missing" "not defined"
done
if declare -f planner_crosscheck_instance_field >/dev/null; then
  PLANNER_CROSSCHECK_INSTANCE_CODES="${PLANNER_CROSSCHECK_INSTANCE_CODES} FAKE_INSTANCE:_fake_instance:_fake_parse::"

  if [ "$(planner_crosscheck_instance_field PARAM_LITERAL instance)" = "planner_crosscheck_params_instance" ] &&
    [ "$(planner_crosscheck_instance_field PARAM_LITERAL parse)" = "planner_crosscheck_params_accept_parse" ] &&
    [ "$(planner_crosscheck_instance_field FAKE_INSTANCE parse)" = "_fake_parse" ] &&
    planner_crosscheck_is_instance_code FAKE_INSTANCE && ! planner_crosscheck_is_instance_code CITATION_UNRESOLVED; then
    pass "instance table: PARAM_LITERAL and a registered test code are listed, other codes are not"
  else
    fail "instance table: lookup" "$(planner_crosscheck_instance_field FAKE_INSTANCE parse)"
  fi

  INIT_ID5="INIT-1700000000-5555"
  planner_state_init "$INIT_ID5" "test idea for the instance table" >/dev/null
  log_file5=$(planner_state_log "$INIT_ID5")
  fake_a="planner-crosscheck-fake: FAKE_INSTANCE alpha is wrong — resume ${INIT_ID5} --accept FAKE_INSTANCE@alpha:\"<reason>\""
  fake_b="planner-crosscheck-fake: FAKE_INSTANCE beta is wrong — resume ${INIT_ID5} --accept FAKE_INSTANCE@beta:\"<reason>\""

  rc=0
  _planner_crosscheck_emit_finding "$INIT_ID5" "$fake_a" || rc=$?
  if [ "$rc" -eq 0 ] && grep -qF "|META|crosscheck|fail|FAKE_INSTANCE alpha is wrong" "$log_file5"; then
    pass "instance table: an unaccepted instance fails"
  else
    fail "instance table: an unaccepted instance fails" "rc=$rc $(grep crosscheck "$log_file5")"
  fi

  planner_crosscheck_accept_set "$INIT_ID5" FAKE_INSTANCE "accepted code-wide by hand"
  rc=0
  _planner_crosscheck_emit_finding "$INIT_ID5" "$fake_a" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(grep -c '|META|crosscheck|fail|FAKE_INSTANCE alpha' "$log_file5")" -eq 2 ]; then
    pass "instance table: a code-wide accept record is ignored"
  else
    fail "instance table: a code-wide accept record is ignored" "rc=$rc"
  fi

  planner_crosscheck_accept_set "$INIT_ID5" FAKE_INSTANCE@alpha "genuine"
  rc_a=0 rc_b=0
  _planner_crosscheck_emit_finding "$INIT_ID5" "$fake_a" || rc_a=$?
  _planner_crosscheck_emit_finding "$INIT_ID5" "$fake_b" || rc_b=$?
  if [ "$rc_a" -eq 3 ] && [ "$rc_b" -eq 0 ] &&
    grep -qF "|META|crosscheck|accepted|FAKE_INSTANCE@alpha alpha is wrong" "$log_file5" &&
    grep -qF "|META|crosscheck|fail|FAKE_INSTANCE beta is wrong" "$log_file5"; then
    pass "instance table: an accepted instance is accepted under its token, another instance still fails"
  else
    fail "instance table: per-instance accept" "rc_a=$rc_a rc_b=$rc_b $(grep crosscheck "$log_file5")"
  fi
  PLANNER_CROSSCHECK_INSTANCE_CODES="${PLANNER_CROSSCHECK_INSTANCE_CODES% FAKE_INSTANCE:*}"
fi

# ── A family that is not defined (an install that is not whole) ─────────────

echo "--- a check family that is not defined ---"

_clean_init() {
  local id="$1" dir="${REPOS_ROOT}/.ticket-auto/initiatives/$1"
  mkdir -p "${dir}/artifacts/specs"
  planner_state_init "$id" "an idea" >/dev/null
  planner_state_write "$id" "Specify" "synthesize" "start" "writing specs for 1 tickets" >/dev/null
  planner_state_write "$id" "Specify" "synthesize" "done" "ok" >/dev/null
  cp "${STATE_DIR}/artifacts/consensus.md" "${dir}/artifacts/consensus.md"
  cp "${STATE_DIR}/artifacts/specs/vs-a.md" "${dir}/artifacts/specs/vs-a.md"
  planner_specify_result_write "$id" >/dev/null
}

INIT_ID6="INIT-1700000006-0006"
_clean_init "$INIT_ID6"
log_file6=$(planner_state_log "$INIT_ID6")
rc=0
(
  unset -f planner_crosscheck_signals planner_crosscheck_ac_precondition planner_crosscheck_panel
  planner_crosscheck_run "$INIT_ID6"
) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 1 ]; then
  pass "missing families: planner_crosscheck_run returns 1"
else
  fail "missing families: planner_crosscheck_run returns 1" "rc=$rc"
fi
for fam in planner_crosscheck_signals planner_crosscheck_ac_precondition planner_crosscheck_panel; do
  if grep -qF "|META|crosscheck|fail|CROSSCHECK_FAMILY_MISSING ${fam} " "$log_file6"; then
    pass "missing families: ${fam} is one blocking finding"
  else
    fail "missing families: ${fam} is one blocking finding" "$(grep -F '|crosscheck|' "$log_file6")"
  fi
done
if grep -qF "|Crosscheck|check|fail|3 blocking finding(s)" "$log_file6" &&
  ! grep -qF "|Crosscheck|check|done|" "$log_file6"; then
  pass "missing families: the phase fails with three findings and no done line"
else
  fail "missing families: the phase fails with three findings and no done line" "$(grep -F '|Crosscheck|check|' "$log_file6")"
fi
if [ -n "$(planner_crosscheck_fix_hint CROSSCHECK_FAMILY_MISSING)" ] &&
  ! _planner_crosscheck_is_warn_code CROSSCHECK_FAMILY_MISSING; then
  pass "missing families: the code blocks and has a fix hint"
else
  fail "missing families: the code blocks and has a fix hint" "hint='$(planner_crosscheck_fix_hint CROSSCHECK_FAMILY_MISSING)'"
fi

# ── A family that fails without a finding ───────────────────────────────────

echo "--- a check family that exits non-zero with no finding ---"

INIT_ID7="INIT-1700000007-0007"
_clean_init "$INIT_ID7"
log_file7=$(planner_state_log "$INIT_ID7")
rc=0
(
  planner_crosscheck_codespan() {
    echo "" >&2
    echo "boom: cannot read | the specs" >&2
    echo "second line" >&2
    return 2
  }
  planner_crosscheck_ac_coverage() {
    echo "planner-crosscheck-ac-coverage: 0 passed, 1 failed out of 1 files"
    return 1
  }
  planner_crosscheck_run "$INIT_ID7"
) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 1 ] &&
  grep -qF "|META|crosscheck|fail|CROSSCHECK_FAMILY_ERROR planner_crosscheck_codespan exited 2 with no finding" "$log_file7" &&
  grep -F "CROSSCHECK_FAMILY_ERROR planner_crosscheck_codespan" "$log_file7" | grep -qF "boom: cannot read   the specs" &&
  ! grep -qF "second line" "$log_file7"; then
  pass "family error: exit 2 and no finding is one blocking finding with the first stderr line"
else
  fail "family error: exit 2 and no finding is one blocking finding with the first stderr line" "rc=$rc $(grep -F '|crosscheck|' "$log_file7")"
fi
if grep -qF "|META|crosscheck|fail|CROSSCHECK_FAMILY_ERROR planner_crosscheck_ac_coverage exited 1 with no finding" "$log_file7"; then
  pass "family error: a summary line is not a finding"
else
  fail "family error: a summary line is not a finding" "$(grep -F '|crosscheck|' "$log_file7")"
fi
if grep -qF "|Crosscheck|check|fail|2 blocking finding(s)" "$log_file7"; then
  pass "family error: the phase fails with exactly the two findings"
else
  fail "family error: the phase fails with exactly the two findings" "$(grep -F '|Crosscheck|check|' "$log_file7")"
fi

INIT_ID8="INIT-1700000008-0008"
_clean_init "$INIT_ID8"
log_file8=$(planner_state_log "$INIT_ID8")
rc=0
(
  planner_crosscheck_codespan() {
    echo "planner-crosscheck-codespan: CODE_SPAN_EDGE_SPACE vs-a.md:3 a warn-only finding"
    return 1
  }
  planner_crosscheck_goldfish() {
    echo "noise on stderr" >&2
    return 0
  }
  planner_crosscheck_run "$INIT_ID8"
) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && ! grep -qF "CROSSCHECK_FAMILY_ERROR" "$log_file8" &&
  grep -qF "|META|crosscheck|warn|info CODE_SPAN_EDGE_SPACE" "$log_file8"; then
  pass "family error: a non-zero exit with a finding, and stderr text with exit 0, are not errors"
else
  fail "family error: a non-zero exit with a finding, and stderr text with exit 0, are not errors" "rc=$rc $(grep -F '|crosscheck|' "$log_file8")"
fi
if [ -n "$(planner_crosscheck_fix_hint CROSSCHECK_FAMILY_ERROR)" ] &&
  ! _planner_crosscheck_is_warn_code CROSSCHECK_FAMILY_ERROR; then
  pass "family error: the code blocks and has a fix hint"
else
  fail "family error: the code blocks and has a fix hint" "hint='$(planner_crosscheck_fix_hint CROSSCHECK_FAMILY_ERROR)'"
fi

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
