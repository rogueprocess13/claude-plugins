#!/usr/bin/env bash
# test-notes-parse.sh — unit tests for lib/notes-parse.sh
# get_complexity takes a ticket directory, reads $dir/notes.md.
# Correct fixture format: "## Complexity\n\n**Score:** simple"
# Usage: bash test-notes-parse.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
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

# ── tests ──────────────────────────────────────────────────────────────────────

test_extracts_simple() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Complexity\n\n**Score:** simple\n' >"$tmpdir/notes.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_complexity '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "simple" ]
}

test_extracts_complex() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Complexity\n\n**Score:** complex\n' >"$tmpdir/notes.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_complexity '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "complex" ]
}

test_missing_notes_file() {
  local tmpdir
  tmpdir=$(mktemp -d)
  # No notes.md created
  local exit_code=0
  bash -c "source $LIB_DIR/notes-parse.sh; get_complexity '$tmpdir'" 2>/dev/null || exit_code=$?
  rm -rf "$tmpdir"
  # Migration to error-handler.sh: E_ENV=12 for file-not-found
  [ "$exit_code" -eq 12 ]
}

test_missing_score_section() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Complexity\n\nNo score line here.\n' >"$tmpdir/notes.md"
  local exit_code=0
  bash -c "source $LIB_DIR/notes-parse.sh; get_complexity '$tmpdir'" 2>/dev/null || exit_code=$?
  rm -rf "$tmpdir"
  [ "$exit_code" -eq 2 ]
}

test_windows_line_endings() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Complexity\r\n\r\n**Score:** simple\r\n' >"$tmpdir/notes.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_complexity '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "simple" ]
}

test_critique_single_section_score() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Readiness Critique\n\n**Status:** CLEAR\n**Score:** 90\n' >"$tmpdir/notes.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_score '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "90" ]
}

# The score label is read in the forms the status label is read in.
_critique_score_of() { # <the Score line> → the score read
  local tmpdir result
  tmpdir=$(mktemp -d)
  printf '## Readiness Critique\n\n**Status**: CLEAR\n%s\n\n## Next\n**Score:** 5\n' "$1" >"$tmpdir/notes.md"
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_score '$tmpdir'" 2>/dev/null) || true
  rm -rf "$tmpdir"
  echo "$result"
}
test_critique_score_colon_outside_bold() { [ "$(_critique_score_of '**Score**: 72')" = "72" ]; }
test_critique_score_label_case() { [ "$(_critique_score_of '**score:** 72')" = "72" ]; }
test_critique_score_bold_value() { [ "$(_critique_score_of '**Score**: **72**/100')" = "72" ]; }
test_critique_score_backticked_value() { [ "$(_critique_score_of '**Score:** `72`')" = "72" ]; }
test_critique_score_no_number_is_empty() { [ -z "$(_critique_score_of '**Score**: high')" ]; }
test_critique_score_plain_label_is_empty() { [ -z "$(_critique_score_of 'Score: 72')" ]; }

test_critique_single_section_status() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Readiness Critique\n\n**Status:** CLEAR\n**Score:** 90\n' >"$tmpdir/notes.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_status '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "CLEAR" ]
}

# Reproduces #292: a re-run appends a second "## Readiness Critique (re-run
# <date>)" heading rather than replacing the first. Both headings contain
# "## Readiness Critique", so a naive sed range anchored on the first match
# would return the stale BLOCKED/20 values instead of the superseding
# re-run's CLEAR/80.
test_critique_rerun_score_takes_latest() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Readiness Critique\n\n**Status:** BLOCKED\n**Score:** 20\n\n## Readiness Critique (re-run 2026-09-03)\n\n**Status:** CLEAR\n**Score:** 80\n' >"$tmpdir/notes.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_score '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "80" ]
}

test_critique_rerun_status_takes_latest() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Readiness Critique\n\n**Status:** BLOCKED\n**Score:** 20\n\n## Readiness Critique (re-run 2026-09-03)\n\n**Status:** CLEAR\n**Score:** 80\n' >"$tmpdir/notes.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_status '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "CLEAR" ]
}

test_critique_rerun_stops_at_next_heading() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Readiness Critique\n\n**Status:** BLOCKED\n**Score:** 20\n\n## Readiness Critique (re-run 2026-09-03)\n\n**Status:** CLEAR\n**Score:** 80\n\n## Some Later Section\n\n**Status:** IGNORED\n**Score:** 5\n' >"$tmpdir/notes.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_score '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "80" ]
}

# get_ac_count fallback (no "## Acceptance Criteria" heading) tests.
# Regression for #345: the old '^#*\s*(...)' boundary regex matched a
# keyword preceded by ANY leading whitespace, not just the single space
# after a markdown '#'. An indented prose continuation line satisfied it
# purely by vocabulary and truncated the scan before the real AC section.

# Indented prose line containing a boundary keyword ("context") must NOT
# be treated as a section boundary — the scan must continue past it to
# count the later plain-text "Acceptance criteria:" label's items.
test_ac_count_indented_prose_not_boundary() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf 'Some intro line.\n\n  context, so behavior parity with the existing call sites is an explicit requirement for this change.\n\nAcceptance criteria:\n1. First criterion\n2. Second criterion\n3. Third criterion\n' >"$tmpdir/context.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_ac_count '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "3" ]
}

# A plain-text "Acceptance criteria:" label (no "##" heading) with no
# interfering indented prose still counts the true number of items.
test_ac_count_plain_text_label_no_heading() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf 'Some background text.\n\nAcceptance criteria:\n1. One\n2. Two\n' >"$tmpdir/context.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_ac_count '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "2" ]
}

# Existing "## Acceptance Criteria" heading path (primary, non-fallback)
# still parses correctly — no regression from the fallback regex change.
test_ac_count_heading_section_still_works() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '## Acceptance Criteria\n\n1. First\n2. Second\n- [ ] Third\n' >"$tmpdir/context.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_ac_count '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "3" ]
}

# A real markdown heading boundary (e.g. "## Background") still stops the
# fallback scan as intended — only indentation-based false positives were
# the bug, not headings themselves.
test_ac_count_heading_boundary_still_stops_fallback() {
  local tmpdir
  tmpdir=$(mktemp -d)
  printf '1. Leading numbered line not actually an AC\n\n## Background\n\n1. Should not be counted\n2. Should not be counted\n' >"$tmpdir/context.md"
  local result
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_ac_count '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "1" ]
}

# ── dispatch ──────────────────────────────────────────────────────────────────

# Reproduces #403: warning/blocker counts and has_finding must read the latest
# critique section, not the superseded first one.
_rerun_notes() {
  printf '## Readiness Critique\n\n**Status:** BLOCKED\n**Score:** 60\n- [BLOCKER] a\n- [BLOCKER] b\n- [WARNING] w1\n- [WARNING] w2\n- [WARNING] w3\n- stale-only-finding\n\n## Readiness Critique (re-run 2026-09-24)\n\n**Status:** CLEAR\n**Score:** 100\n- [WARNING] w4\n\n## Later\n\n- [BLOCKER] ignored\n' >"$1/notes.md"
}

test_critique_rerun_blocker_count_takes_latest() {
  local tmpdir result
  tmpdir=$(mktemp -d)
  _rerun_notes "$tmpdir"
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_blocker_count '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "0" ]
}

test_critique_rerun_warning_count_takes_latest() {
  local tmpdir result
  tmpdir=$(mktemp -d)
  _rerun_notes "$tmpdir"
  result=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_warning_count '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$result" = "1" ]
}

test_critique_rerun_has_finding_takes_latest() {
  local tmpdir
  tmpdir=$(mktemp -d)
  _rerun_notes "$tmpdir"
  if bash -c "source $LIB_DIR/notes-parse.sh; get_critique_has_finding '$tmpdir' 'stale-only-finding'" >/dev/null 2>&1; then
    rm -rf "$tmpdir"
    return 1
  fi
  rm -rf "$tmpdir"
}

# ── get_blast_radius_override (issue #413) ────────────────────────────────────
# Step 2.8's complexity override used to fire on any target with 3+ d=1
# callers, even when the planned edit was purely additive (a new case arm
# before an unchanged default) and could not change any caller's behaviour.

# _blast <notes-body> — writes notes.md, evals the override result into the
# caller's scope (BLAST_OVERRIDE / BLAST_REASON / BLAST_ADDITIVE_SKIP), and
# returns the function's own exit code.
_blast() {
  local tmpdir out rc=0
  tmpdir=$(mktemp -d)
  printf '%b' "$1" >"$tmpdir/notes.md"
  out=$(bash -c "source $LIB_DIR/notes-parse.sh; get_blast_radius_override '$tmpdir'" 2>/dev/null) || rc=$?
  rm -rf "$tmpdir"
  BLAST_OVERRIDE="" BLAST_REASON="" BLAST_ADDITIVE_SKIP="" BLAST_VALUE_ONLY_SKIP=""
  eval "$out"
  return "$rc"
}

_BR_HDR='## Blast Radius\n\n| Target | Risk | d=1 (WILL BREAK) | d=2 (LIKELY AFFECTED) | Affected Flows | Edit |\n|--------|------|-------------------|------------------------|----------------|------|\n'

test_blast_additive_skips_caller_count() {
  _blast "${_BR_HDR}| \`can()\` | LOW | 23 callers | 4 indirect | none | additive |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ] && [ -z "$BLAST_REASON" ] &&
    [ "$BLAST_ADDITIVE_SKIP" = "can() (23 callers)" ]
}

test_blast_modifying_caller_count_overrides() {
  _blast "${_BR_HDR}| \`can()\` | LOW | 23 callers | 4 indirect | none | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "23 d=1 callers (can())" ] &&
    [ -z "$BLAST_ADDITIVE_SKIP" ]
}

test_blast_legacy_table_without_edit_column_overrides() {
  _blast '## Blast Radius\n\n| Target | Risk | d=1 (WILL BREAK) | d=2 (LIKELY AFFECTED) | Affected Flows |\n|---|---|---|---|---|\n| `can()` | LOW | 3 callers | 0 indirect | none |\n' || return 1
  [ "$BLAST_OVERRIDE" = "complex" ]
}

test_blast_additive_still_overrides_on_high_risk() {
  _blast "${_BR_HDR}| \`can()\` | HIGH | 23 callers | 4 indirect | none | additive |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "risk HIGH (can())" ] &&
    [ "$BLAST_ADDITIVE_SKIP" = "can() (23 callers)" ]
}

test_blast_additive_still_overrides_on_two_flows() {
  _blast "${_BR_HDR}| \`a\` | LOW | 5 callers | 0 indirect | Login, Checkout | additive |\n| \`b\` | LOW | 1 callers | 0 indirect | login | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "2 execution flows" ]
}

test_blast_below_thresholds_is_none() {
  _blast "${_BR_HDR}| \`a\` | MEDIUM | 2 callers | 9 indirect | Login | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ] && [ -z "$BLAST_REASON" ]
}

# A flow that lists its callers in parentheses is one flow, not one per caller.
test_blast_parenthesised_callers_are_one_flow() {
  _blast "${_BR_HDR}| \`render()\` | LOW | 2 callers | 0 indirect | Page render (home, article, header, editor) | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ] && [ -z "$BLAST_REASON" ]
}

test_blast_parenthesised_callers_still_count_real_flows() {
  _blast "${_BR_HDR}| \`a\` | LOW | 2 callers | 0 indirect | Login (form, api), Checkout | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "2 execution flows" ]
}

# ── value-only token/constant changes (issue #923) ────────────────────────────
# A changed CSS custom-property value, grep-counted across every page that
# uses it, escalated tickets as if each user were a breaking caller.

test_blast_value_only_scores_nothing() {
  _blast "${_BR_HDR}| \`--color-primary\` | HIGH | 14 callers | 30 indirect | Home render, Checkout render | value-only |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ] && [ -z "$BLAST_REASON" ] && [ -z "$BLAST_ADDITIVE_SKIP" ] &&
    [ "$BLAST_VALUE_ONLY_SKIP" = "--color-primary" ]
}

test_blast_value_only_leaves_other_rows_counted() {
  _blast "${_BR_HDR}| \`--gap\` | LOW | 9 callers | 0 indirect | Login | value-only |\n| \`layout()\` | LOW | 3 callers | 0 indirect | Checkout | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "3 d=1 callers (layout())" ] &&
    [ "$BLAST_VALUE_ONLY_SKIP" = "--gap" ]
}

test_blast_value_only_needs_exact_cell() {
  _blast "${_BR_HDR}| \`--gap\` | LOW | 9 callers | 0 indirect | none | value-only, renamed |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ -z "$BLAST_VALUE_ONLY_SKIP" ]
}

# ── test code is not production blast radius (issue #762) ─────────────────────
# Reduced from real appraisals: a test file listed as a second "flow", or as
# most of a caller list, held simple tickets at the complex gate.

test_blast_test_file_flow_not_counted() {
  _blast "${_BR_HDR}| \`buildApp\` | LOW | 2 callers | 0 indirect | server start (\`api/src/server.js:5\`), health check test (\`api/test/health.test.js:7\`) | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ] && [ -z "$BLAST_REASON" ]
}

test_blast_test_named_flows_not_counted() {
  _blast "${_BR_HDR}| \`buildApp\` | LOW | 1 callers | 0 indirect | server start, every supertest suite | additive |\n| \`save\` | LOW | 1 callers | 0 indirect | Test harness, store wiring tests, smoke test | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ] && [ -z "$BLAST_REASON" ]
}

test_blast_test_path_shapes_not_counted() {
  _blast "${_BR_HDR}| \`a\` | LOW | 1 callers | 0 indirect | Login, x (web/login.spec.ts), y (pkg/auth_test.go), z (tests/test_auth.py), w (src/test/java/AuthTest.java), v (src/__tests__/a.js) | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ] && [ -z "$BLAST_REASON" ]
}

# Guard: production flows that only look like tests keep counting.
test_blast_production_flows_with_test_like_names_count() {
  _blast "${_BR_HDR}| \`a\` | LOW | 1 callers | 0 indirect | Fetch latest, A/B test | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "2 execution flows" ] || return 1
  _blast "${_BR_HDR}| \`a\` | LOW | 1 callers | 0 indirect | Contest entry (src/contest/enter.js), Attestation (src/attest/sign.js) | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "2 execution flows" ]
}

# Guard: a wide production flow set next to a test flow still escalates.
test_blast_production_flows_still_count_beside_tests() {
  _blast "${_BR_HDR}| \`a\` | LOW | 2 callers | 0 indirect | Register, Login (api/src/routes/login.js), smoke test (api/test/smoke.test.js) | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "2 execution flows" ]
}

test_blast_enumerated_test_callers_not_counted() {
  _blast "${_BR_HDR}| \`buildApp\` | LOW | 5 callers (src/server.js:5, test/users.test.js, test/items.test.js, test/store.test.js, test/smoke.test.js) | 0 indirect | none | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ] && [ -z "$BLAST_REASON" ] && [ -z "$BLAST_ADDITIVE_SKIP" ]
}

# Guard: production callers still escalate, whatever tests sit beside them.
test_blast_enumerated_production_callers_still_override() {
  _blast "${_BR_HDR}| \`render\` | LOW | 5 callers (src/router.js:76, src/nav.js:10, src/boot.js:3, test/router.test.js, test/nav.test.js) | 0 indirect | none | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "3 d=1 callers (render)" ]
}

# Guard: a bare count, or a list that does not enumerate every caller, is
# taken as stated — no test discount without the evidence.
test_blast_unenumerated_caller_count_stays() {
  _blast "${_BR_HDR}| \`a\` | LOW | 3 callers | 0 indirect | none | modifying |\n" || return 1
  [ "$BLAST_REASON" = "3 d=1 callers (a)" ] || return 1
  _blast "${_BR_HDR}| \`a\` | LOW | 4 callers (src/a.js; plus test/a.test.js) | 0 indirect | none | modifying |\n" || return 1
  [ "$BLAST_REASON" = "4 d=1 callers (a)" ] || return 1
  _blast "${_BR_HDR}| \`a\` | LOW | 3 callers (test/a.test.js, test/b.test.js) | 0 indirect | none | modifying |\n" || return 1
  [ "$BLAST_REASON" = "3 d=1 callers (a)" ]
}

# Guard: the risk trigger ignores test discounts entirely.
test_blast_high_risk_overrides_with_only_test_callers() {
  _blast "${_BR_HDR}| \`a\` | HIGH | 1 callers (test/a.test.js) | 0 indirect | smoke test | additive |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] && [ "$BLAST_REASON" = "risk HIGH (a)" ]
}

test_blast_reason_is_eval_safe() {
  _blast "${_BR_HDR}| \`it's; \$(touch /nonexistent-413)\` | CRITICAL | 0 callers | 0 indirect | none | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "complex" ] &&
    [ "$BLAST_REASON" = "risk CRITICAL (it's; \$(touch /nonexistent-413))" ]
}

test_blast_takes_last_section() {
  _blast "${_BR_HDR}| \`a\` | LOW | 9 callers | 0 indirect | none | modifying |\n\n${_BR_HDR}| \`a\` | LOW | 9 callers | 0 indirect | none | additive |\n\n## Later\n\n| x | HIGH | 9 | 0 | none | modifying |\n" || return 1
  [ "$BLAST_OVERRIDE" = "none" ]
}

test_blast_section_absent_exit_2() {
  local rc=0
  _blast '## Complexity\n\n**Score:** simple\n' || rc=$?
  [ "$rc" -eq 2 ]
}

# ── get_blast_radius_targets (one-approval-action D7) ─────────────────────────
# The rows mode of the same awk program: what approve.sh shows a person.

# _targets <notes-body|--none> — the function's output in _T_OUT (stderr
# included), its rc in _T_RC.
_targets() {
  local tmpdir
  tmpdir=$(mktemp -d)
  [ "$1" = "--none" ] || printf '%b' "$1" >"$tmpdir/notes.md"
  _T_RC=0
  _T_OUT=$(bash -c "source $LIB_DIR/notes-parse.sh; get_blast_radius_targets '$tmpdir'" 2>&1) || _T_RC=$?
  rm -rf "$tmpdir"
}

test_targets_lists_each_row() {
  _targets "${_BR_HDR}| \`can()\` | low | 23 callers | 4 indirect (a, b) | Login | additive |\n| \`--color-primary\` | HIGH | 14 callers | 30 indirect | Home | value-only |\n| \`plain\` | MEDIUM | none | - | none | modifying |\n\n## Later\n\n| x | HIGH | 9 | 0 | none | modifying |\n"
  [ "$_T_RC" -eq 0 ] || return 1
  [ "$_T_OUT" = "can()"$'\t'"LOW"$'\t'"23"$'\t'"4 indirect (a, b)"$'\n'"--color-primary"$'\t'"HIGH"$'\t'"14"$'\t'"30 indirect"$'\n'"plain"$'\t'"MEDIUM"$'\t'"0"$'\t'"-" ]
}

# The d=1 number is the one the override compares: test files of a fully
# enumerated caller list are left out.
test_targets_d1_is_the_scored_count() {
  _targets "${_BR_HDR}| \`a\` | LOW | 3 callers (a.test.js, b.spec.ts, src/c.js) | 0 | none | modifying |\n"
  [ "$_T_OUT" = "a"$'\t'"LOW"$'\t'"1"$'\t'"0" ]
}

test_targets_takes_last_section_and_legacy_columns() {
  _targets "${_BR_HDR}| \`old\` | LOW | 9 callers | 0 | none | modifying |\n\n## Blast Radius\n\n| Target | Risk | d=1 (WILL BREAK) |\n|---|---|---|\n| \`new\` | LOW | 2 callers |\n"
  [ "$_T_OUT" = "new"$'\t'"LOW"$'\t'"2"$'\t' ]
}

# The row count is the override's: every row it scores or skips is listed.
test_targets_row_count_matches_override_rows() {
  local body n
  body="${_BR_HDR}| \`a\` | LOW | 5 callers | 0 | none | additive |\n| \`b\` | LOW | 4 callers | 0 | none | modifying |\n| \`c\` | LOW | 1 callers | 0 | none | value-only |\n"
  _targets "$body"
  n=$(grep -c . <<<"$_T_OUT")
  _blast "$body" || return 1
  # One additive skip, one caller-count reason, one value-only skip: 3 rows.
  [ "$n" = "3" ] && [ "$BLAST_ADDITIVE_SKIP" = "a (5 callers)" ] &&
    [ "$BLAST_REASON" = "4 d=1 callers (b)" ] && [ "$BLAST_VALUE_ONLY_SKIP" = "c" ]
}

test_targets_nothing_to_show_is_empty_rc_0() {
  # No notes.md.
  _targets --none
  [ "$_T_RC" -eq 0 ] && [ -z "$_T_OUT" ] || return 1
  # No section.
  _targets '## Complexity\n\n**Score:** simple\n'
  [ "$_T_RC" -eq 0 ] && [ -z "$_T_OUT" ] || return 1
  # A section with no table, and a header with no data row.
  _targets '## Blast Radius\n\nNothing was traced.\n'
  [ "$_T_RC" -eq 0 ] && [ -z "$_T_OUT" ] || return 1
  _targets "${_BR_HDR}"
  [ "$_T_RC" -eq 0 ] && [ -z "$_T_OUT" ] || return 1
  # Malformed: no Target column, and a row with an empty target cell.
  _targets '## Blast Radius\n\n| Symbol | Risk |\n|---|---|\n| a | HIGH |\n'
  [ "$_T_RC" -eq 0 ] && [ -z "$_T_OUT" ] || return 1
  _targets "${_BR_HDR}|  | LOW | 2 | 0 | none | modifying |\n"
  [ "$_T_RC" -eq 0 ] && [ -z "$_T_OUT" ]
}

# A tab inside a cell cannot add a field.
test_targets_tab_in_cell_stays_one_field() {
  _targets "${_BR_HDR}| \`a\` | LOW | 2 callers | one\ttwo | none | modifying |\n"
  [ "$_T_OUT" = "a"$'\t'"LOW"$'\t'"2"$'\t'"one two" ]
}

# Seam audit Track 0.3 follow-up: markup around the status value.
_np_status() { # notes-body → status
  local d out
  d=$(mktemp -d)
  printf '%s' "$1" >"$d/notes.md"
  out=$(bash -c "source $LIB_DIR/notes-parse.sh; get_critique_status '$d'" 2>/dev/null || true)
  rm -rf "$d"
  echo "$out"
}
test_critique_status_bold_value() {
  [ "$(_np_status $'## Readiness Critique\n**Status:** **CLEAR**\n**Score:** 90\n')" = "CLEAR" ]
}
test_critique_status_backticked_value() {
  [ "$(_np_status $'## Readiness Critique\n**Status:** `WARNINGS`\n**Score:** 60\n')" = "WARNINGS" ]
}
test_critique_status_unknown_value_empty() {
  [ -z "$(_np_status $'## Readiness Critique\n**Status:** **PASS**\n**Score:** 90\n')" ]
}

# get_open_needs_human_count — the shapes agents write.
_np_open() { # notes-body → count
  local d out
  d=$(mktemp -d)
  printf '%s' "$1" >"$d/notes.md"
  out=$(bash -c "source $LIB_DIR/notes-parse.sh; get_open_needs_human_count '$d'" 2>/dev/null || true)
  rm -rf "$d"
  echo "$out"
}
test_open_questions_variants_counted() {
  local body
  body=$'## Open Questions (3)\n- [needs-human] plain\n1. [needs-human] numbered\n2) [needs-human] numbered paren\n- **Q1:** [needs-human] bold label\n* **[needs-human]** bold tag\n- [ ] [needs-human] unticked box\n### Sub\n+ [needs-human] in subsection\n'
  [ "$(_np_open "$body")" = "7" ]
}
test_open_questions_answered_and_fenced_not_counted() {
  local body
  body=$'## Open questions:\n- ~~[needs-human] struck~~ answered\n- [x] [needs-human] ticked\n1. ~~[needs-human] struck numbered~~\n- **Q2:** ~~[needs-human] struck after label~~\n- [agent-resolvable] not human\n```\n- [needs-human] fenced example\n```\n## Other\n- [needs-human] other section\n'
  [ "$(_np_open "$body")" = "0" ]
}
test_open_questions_heading_suffix_must_be_separate_word() {
  [ "$(_np_open $'## Open Questionsx\n- [needs-human] q\n')" = "0" ]
}

# ── get_complexity_axes (human-cost-evidence D4) ──────────────────────────────
# The block is written by complexity-score.sh (full path), by
# generate_fast_path_notes (fast path) and, for a judged reversibility
# escalation, by the appraise agent. The round-trip cases run the real writers.

# _axes <notes-body> — the function's one line for that notes.md.
_axes() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  printf '%b' "$1" >"$tmpdir/notes.md"
  out=$(bash -c "source $LIB_DIR/notes-parse.sh; get_complexity_axes '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  printf '%s\n' "$out"
}
# _axes_brief <json> — class, sweep, blast, source, axes as name:weight.
_axes_brief() { jq -c '[.class, .sweep, .blast, .source, (.axes | map("\(.name):\(.weight)") | join(","))]' <<<"$1"; }
_AX_FAST_NONE='none (fast-path — planner-provided; reversibility keyword scan: no match)'

test_axes_sweep_complex() {
  local j
  j=$(_axes '# Notes\n\n## Complexity\n**Score:** complex\n**Weighted score:** 5 (threshold 3)\n**Axes fired:** multi-service:2, reversibility:3 (auth-modify)\n**Reason:** Two services.\n\n## Prior Art\n**Axes fired:** prior-rejection:3\n')
  [ "$(_axes_brief "$j")" = '["complex",5,0,"sweep","multi-service:2,reversibility:3"]' ] &&
    [ "$(jq -r '.axes[1].detail' <<<"$j")" = "auth-modify" ] && [ "$(jq -r '.axes[0] | has("detail")' <<<"$j")" = "false" ]
}

test_axes_sweep_simple_with_recorded_zero_axis() {
  local j
  j=$(_axes '## Complexity\n**Score:** simple\n**Weighted score:** 2 (threshold 3)\n**Axes fired:** reversibility:0 (auth-reuse), cross-layer:2\n')
  [ "$(_axes_brief "$j")" = '["simple",2,0,"sweep","reversibility:0,cross-layer:2"]' ] || return 1
  j=$(_axes '## Complexity\n**Score:** simple\n**Weighted score:** 0 (threshold 3)\n**Axes fired:** none\n')
  [ "$(_axes_brief "$j")" = '["simple",0,0,"sweep",""]' ]
}

test_axes_qualifier_before_weight() {
  local j
  j=$(_axes '## Complexity\n**Score:** complex\n**Weighted score:** 3 (threshold 3)\n**Axes fired:** cross-layer (framework-migration):3\n')
  [ "$(_axes_brief "$j")" = '["complex",3,0,"sweep","cross-layer:3"]' ] &&
    [ "$(jq -r '.axes[0].detail' <<<"$j")" = "framework-migration" ]
}

test_axes_blast_escalation() {
  local j
  j=$(_axes '## Complexity\n**Score:** complex (escalated from simple — blast radius: 4 d=1 callers (render()); 2 execution flows)\n**Weighted score:** 5 (threshold 3)\n**Axes fired:** multi-service:2, blast-radius:3\n**Reason:** x Blast radius: 4 d=1 callers (render()).\n')
  [ "$(_axes_brief "$j")" = '["complex",2,3,"blast-escalation","multi-service:2,blast-radius:3"]' ]
}

# Complex by the sweep already: the blast axis is recorded, the source stays sweep.
test_axes_blast_on_top_of_complex_sweep_is_sweep() {
  local j
  j=$(_axes '## Complexity\n**Score:** complex\n**Weighted score:** 6 (threshold 3)\n**Axes fired:** reversibility:3 (migration), blast-radius:3\n')
  [ "$(_axes_brief "$j")" = '["complex",3,3,"sweep","reversibility:3,blast-radius:3"]' ]
}

test_axes_fast_path_keyword() {
  local j
  j=$(_axes '## Complexity\n**Score:** complex\n**Weighted score:** 3 (threshold 3)\n**Axes fired:** reversibility:3 (fast-path keyword — schema DDL: ALTER TABLE (orders), then more)\n')
  [ "$(_axes_brief "$j")" = '["complex",3,0,"fast-path-keyword","reversibility:3"]' ] &&
    [ "$(jq -r '.axes[0].detail' <<<"$j")" = "fast-path keyword — schema DDL: ALTER TABLE (orders), then more" ]
}

test_axes_planner_strategy() {
  local j
  j=$(_axes "## Complexity\n**Score:** complex\n**Weighted score:** n/a (fast-path — Strategy-derived)\n**Axes fired:** ${_AX_FAST_NONE}\n")
  [ "$(_axes_brief "$j")" = '["complex",null,0,"planner-strategy",""]' ] || return 1
  # A Conservative strategy: simple, still the planner's call.
  j=$(_axes "## Complexity\n**Score:** simple\n**Weighted score:** n/a (fast-path — Strategy-derived)\n**Axes fired:** ${_AX_FAST_NONE}\n")
  [ "$(_axes_brief "$j")" = '["simple",null,0,"planner-strategy",""]' ]
}

# Fast path, then Step 2.8's blast write-back: the strategy made it complex
# unless the Score line says blast radius escalated a simple one.
test_axes_fast_path_with_blast() {
  local j
  j=$(_axes "## Complexity\n**Score:** complex\n**Weighted score:** 3 (threshold 3)\n**Axes fired:** ${_AX_FAST_NONE}, blast-radius:3\n")
  [ "$(_axes_brief "$j")" = '["complex",0,3,"planner-strategy","blast-radius:3"]' ] || return 1
  j=$(_axes "## Complexity\n**Score:** complex (escalated from simple — blast radius: 2 execution flows)\n**Weighted score:** 3 (threshold 3)\n**Axes fired:** ${_AX_FAST_NONE}, blast-radius:3\n")
  [ "$(_axes_brief "$j")" = '["complex",0,3,"blast-escalation","blast-radius:3"]' ]
}

# The agent's judged reversibility escalation on the fast path (SKILL.md Step
# 1.3c): an axis reached the threshold, so the source is sweep.
test_axes_fast_path_judged_axis_is_sweep() {
  local j
  j=$(_axes '## Complexity\r\n**Score:** complex (escalated from simple — reversibility: breaking API)\r\n**Weighted score:** 3 (threshold 3)\r\n**Axes fired:** reversibility:3 (judged — breaking | API, required field)\r\n')
  [ "$(_axes_brief "$j")" = '["complex",3,0,"sweep","reversibility:3"]' ] && [[ "$j" != *'|'* ]]
}

test_axes_unparseable_is_unknown() {
  local j none='{"class":null,"sweep":null,"blast":null,"axes":[],"source":"unknown"}' tmpdir rc=0
  # No Axes fired line.
  j=$(_axes '## Complexity\n\n**Score:** complex\n')
  [ "$j" = '{"class":"complex","sweep":null,"blast":null,"axes":[],"source":"unknown"}' ] || return 1
  # An axes line that is prose.
  j=$(_axes '## Complexity\n**Score:** complex\n**Weighted score:** 3 (threshold 3)\n**Axes fired:** several | "things", mostly auth\n')
  [ "$(jq -r '.source' <<<"$j")" = "unknown" ] && [[ "$j" != *'|'* ]] || return 1
  # One readable item beside one that is not: kept, but the source is not trusted.
  j=$(_axes '## Complexity\n**Score:** complex\n**Weighted score:** 5 (threshold 3)\n**Axes fired:** reversibility:3, cross-layer:2 maybe\n')
  [ "$(_axes_brief "$j")" = '["complex",5,0,"unknown","reversibility:3"]' ] || return 1
  # Prose after a readable item is part of that item, which is then unreadable.
  j=$(_axes '## Complexity\n**Score:** complex\n**Weighted score:** 3 (threshold 3)\n**Axes fired:** reversibility:3, and auth\n')
  [ "$(_axes_brief "$j")" = '["complex",3,0,"unknown",""]' ] || return 1
  # Complex with nothing that explains it.
  j=$(_axes '## Complexity\n**Score:** complex\n**Weighted score:** 0 (threshold 3)\n**Axes fired:** none\n')
  [ "$(jq -r '.source' <<<"$j")" = "unknown" ] || return 1
  # No readable class, no section, no file: one line, exit 0.
  [ "$(_axes '## Complexity\n**Score:** medium\n**Axes fired:** none\n' | jq -r '.source')" = "unknown" ] || return 1
  [ "$(_axes '## Status\nfine\n')" = "$none" ] || return 1
  tmpdir=$(mktemp -d)
  j=$(bash -c "set -e; source $LIB_DIR/notes-parse.sh; get_complexity_axes '$tmpdir'") || rc=$?
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$j" = "$none" ]
}

# Round trip through the full-path writer: write, then the blast write-back.
test_axes_round_trip_complexity_score() {
  local tmpdir j
  tmpdir=$(mktemp -d)
  printf '# Notes\n\n## Complexity\n\n## Initial Investigation\nx\n' >"$tmpdir/notes.md"
  bash "$LIB_DIR/complexity-score.sh" write "$tmpdir" --axes "multi-service, reversibility:auth-reuse" --reason "Two services." >/dev/null || return 1
  j=$(bash -c "source $LIB_DIR/notes-parse.sh; get_complexity_axes '$tmpdir'")
  [ "$(_axes_brief "$j")" = '["simple",2,0,"sweep","multi-service:2,reversibility:0"]' ] || {
    rm -rf "$tmpdir"
    return 1
  }
  printf '\n%b' "${_BR_HDR}| \`can()\` | LOW | 23 callers | 4 indirect | none | modifying |\n" >>"$tmpdir/notes.md"
  bash "$LIB_DIR/complexity-score.sh" blast "$tmpdir" >/dev/null || return 1
  j=$(bash -c "source $LIB_DIR/notes-parse.sh; get_complexity_axes '$tmpdir'")
  rm -rf "$tmpdir"
  [ "$(_axes_brief "$j")" = '["complex",2,3,"blast-escalation","multi-service:2,reversibility:0,blast-radius:3"]' ]
}

# Round trip through the fast-path writer, with and without a keyword hit.
test_axes_round_trip_fast_path_writer() {
  local tmpdir j k
  tmpdir=$(mktemp -d)
  j=$(bash -c "source $LIB_DIR/appraise-fast-path.sh; source $LIB_DIR/notes-parse.sh
    FAST_PATH_STRATEGY=Balanced FAST_PATH_DESCRIPTION='Rename a label on the settings page.'
    generate_fast_path_notes '$tmpdir' TKT-1 >/dev/null; get_complexity_axes '$tmpdir'" 2>/dev/null)
  k=$(bash -c "source $LIB_DIR/appraise-fast-path.sh; source $LIB_DIR/notes-parse.sh
    FAST_PATH_STRATEGY=Conservative FAST_PATH_DESCRIPTION='Run ALTER TABLE orders ADD COLUMN note in a Flyway migration.'
    generate_fast_path_notes '$tmpdir' TKT-1 >/dev/null; get_complexity_axes '$tmpdir'" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$(_axes_brief "$j")" = '["complex",null,0,"planner-strategy",""]' ] &&
    [ "$(_axes_brief "$k")" = '["complex",3,0,"fast-path-keyword","reversibility:3"]' ]
}

FILTER="${1:-}"

for fn in \
  test_axes_sweep_complex \
  test_axes_sweep_simple_with_recorded_zero_axis \
  test_axes_qualifier_before_weight \
  test_axes_blast_escalation \
  test_axes_blast_on_top_of_complex_sweep_is_sweep \
  test_axes_fast_path_keyword \
  test_axes_planner_strategy \
  test_axes_fast_path_with_blast \
  test_axes_fast_path_judged_axis_is_sweep \
  test_axes_unparseable_is_unknown \
  test_axes_round_trip_complexity_score \
  test_axes_round_trip_fast_path_writer \
  test_critique_status_bold_value \
  test_critique_status_backticked_value \
  test_critique_status_unknown_value_empty \
  test_open_questions_variants_counted \
  test_open_questions_answered_and_fenced_not_counted \
  test_open_questions_heading_suffix_must_be_separate_word \
  test_extracts_simple \
  test_extracts_complex \
  test_missing_notes_file \
  test_missing_score_section \
  test_windows_line_endings \
  test_critique_single_section_score \
  test_critique_score_colon_outside_bold \
  test_critique_score_label_case \
  test_critique_score_bold_value \
  test_critique_score_backticked_value \
  test_critique_score_no_number_is_empty \
  test_critique_score_plain_label_is_empty \
  test_critique_single_section_status \
  test_critique_rerun_score_takes_latest \
  test_critique_rerun_status_takes_latest \
  test_critique_rerun_stops_at_next_heading \
  test_critique_rerun_blocker_count_takes_latest \
  test_critique_rerun_warning_count_takes_latest \
  test_critique_rerun_has_finding_takes_latest \
  test_ac_count_indented_prose_not_boundary \
  test_ac_count_plain_text_label_no_heading \
  test_ac_count_heading_section_still_works \
  test_ac_count_heading_boundary_still_stops_fallback \
  test_blast_additive_skips_caller_count \
  test_blast_value_only_scores_nothing \
  test_blast_value_only_leaves_other_rows_counted \
  test_blast_value_only_needs_exact_cell \
  test_blast_modifying_caller_count_overrides \
  test_blast_legacy_table_without_edit_column_overrides \
  test_blast_additive_still_overrides_on_high_risk \
  test_blast_additive_still_overrides_on_two_flows \
  test_blast_below_thresholds_is_none \
  test_blast_parenthesised_callers_are_one_flow \
  test_blast_parenthesised_callers_still_count_real_flows \
  test_blast_test_file_flow_not_counted \
  test_blast_test_named_flows_not_counted \
  test_blast_test_path_shapes_not_counted \
  test_blast_production_flows_with_test_like_names_count \
  test_blast_production_flows_still_count_beside_tests \
  test_blast_enumerated_test_callers_not_counted \
  test_blast_enumerated_production_callers_still_override \
  test_blast_unenumerated_caller_count_stays \
  test_blast_high_risk_overrides_with_only_test_callers \
  test_blast_reason_is_eval_safe \
  test_blast_takes_last_section \
  test_blast_section_absent_exit_2 \
  test_targets_lists_each_row \
  test_targets_d1_is_the_scored_count \
  test_targets_takes_last_section_and_legacy_columns \
  test_targets_row_count_matches_override_rows \
  test_targets_nothing_to_show_is_empty_rc_0 \
  test_targets_tab_in_cell_stays_one_field; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
