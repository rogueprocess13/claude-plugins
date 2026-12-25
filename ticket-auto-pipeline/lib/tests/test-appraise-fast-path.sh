#!/usr/bin/env bash
# test-appraise-fast-path.sh — unit tests for lib/appraise-fast-path.sh
# Usage: bash test-appraise-fast-path.sh [test_name_filter]
# -u intentionally omitted: Claude Code shell snapshots inject ZSH_VERSION
# references that trigger false-positive "unbound variable" errors.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── CI-safe declare guards ─────────────────────────────────────────────────
if ! declare -f get_issue >/dev/null 2>&1; then
  get_issue() {
    echo "get_issue: CI stub — override in test setup" >&2
    echo '{"description":"","labels":{"nodes":[]}}'
  }
fi
if ! declare -f _plog >/dev/null 2>&1; then
  _plog() { :; }
fi
if ! declare -f hb_gate >/dev/null 2>&1; then
  hb_gate() { :; }
fi

# Export threshold constants so tests are explicit about their values
# rather than relying on defaults that could silently change.
export FAST_PATH_CONFIDENCE_THRESHOLD="${FAST_PATH_CONFIDENCE_THRESHOLD:-0.85}"
export PLANNED_TICKET_MIN_CONFIDENCE="${PLANNED_TICKET_MIN_CONFIDENCE:-0.50}"

source "$LIB_DIR/planned-ticket-check.sh"
source "$LIB_DIR/appraise-fast-path.sh"
source "$LIB_DIR/manifest-write.sh"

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

_run_exit_code() {
  local name="$1"
  local expected="$2"
  shift 2
  local actual=0
  # The command's own exit code, never the FAST_PATH_EXIT_CODE global: a
  # caller branches on the code, and a code that disagrees with the global
  # must show here.
  "$@" 2>/dev/null || actual=$?
  if [ "$actual" -eq "$expected" ]; then
    echo "PASS: $name (exit $actual)"
    ((PASS++)) || true
  else
    echo "FAIL: $name (expected exit $expected, got $actual)"
    ((FAIL++)) || true
  fi
}

_run_fast_path() {
  local name="$1"
  local expected_eligible="$2"
  shift 2
  check_fast_path_eligible "TEST-1" "$1" "true" 2>/dev/null || true
  if [ "$FAST_PATH_ELIGIBLE" = "$expected_eligible" ]; then
    echo "PASS: $name (eligible=$FAST_PATH_ELIGIBLE, reason=$FAST_PATH_REASON)"
    ((PASS++)) || true
  else
    echo "FAIL: $name (expected eligible=$expected_eligible, got $FAST_PATH_ELIGIBLE, reason=$FAST_PATH_REASON)"
    ((FAIL++)) || true
  fi
}

# ── Test helper: build a Planner Context block ─────────────────────────────

_build_planner_block() {
  local confidence="${1:-0.92}"
  local pre_approved="${2:-true}"
  local strategy="${3:-Balanced}"
  local regenerate="${4:-false}"
  local schema_version="${5:-1}"

  cat <<BLOCK
## Planner Context
**Schema-Version:** ${schema_version}
**Initiative:** INIT-42
**Epic:** CRE-100
**Confidence:** ${confidence}
**Strategy:** ${strategy}
**Decision:** Extend DebtCollector with new payment method enum
**Affected Services:** debt-collection, payment-gateway
**Target Symbols:** DebtCollector.collect:src/collector.ts:42;PaymentMethod.parse:src/payment.ts:88
**Pre-approved:** ${pre_approved}
**Generated:** 2026-07-07T18:00:00Z
**Regenerate:** ${regenerate}
BLOCK
}

_build_ticket_description() {
  local confidence="${1:-0.92}"
  local pre_approved="${2:-true}"
  local strategy="${3:-Balanced}"
  local regenerate="${4:-false}"
  local schema_version="${5:-1}"

  cat <<DESC
This is a ticket description about fixing the payment collection flow.

$(_build_planner_block "$confidence" "$pre_approved" "$strategy" "$regenerate" "$schema_version")

## Acceptance Criteria
- [ ] Payments can be collected with new method
- [ ] Backward compatible with existing methods
DESC
}

# ── Eligibility tests ──────────────────────────────────────────────────────

test_api_error() {
  # Simulate get_issue failure by calling with only ticket ID (no inline desc).
  # The CI stub for get_issue returns empty description/labels, which causes
  # check_planned_ticket_description to see no planned label → not_planned.
  # For a true api_error test, we override get_issue to fail:
  local orig_get_issue
  orig_get_issue=$(declare -f get_issue 2>/dev/null || true)
  get_issue() { return 1; }
  check_fast_path_eligible "TEST-1" "" "" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "false" ] && [ "$FAST_PATH_REASON" = "api_error" ]
  # Restore
  if [ -n "$orig_get_issue" ]; then
    eval "$orig_get_issue"
  fi
}

test_no_planned_label() {
  check_fast_path_eligible "TEST-1" "Just a normal ticket" "false" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "false" ] && [ "$FAST_PATH_REASON" = "not_planned" ]
}

test_manifest_only_no_live_planned_label() {
  # tracker-local-facts-read-migration (task 5.2): a local ticket manifest
  # alone must let a ticket past the "has planned label" gate, even when
  # the fetched issue's labels carry no "planned" entry at all.
  local desc
  desc=$(_build_ticket_description "0.92" "true")
  local escaped_desc
  escaped_desc=$(echo "$desc" | jq -Rs .)

  local orig_get_issue
  orig_get_issue=$(declare -f get_issue 2>/dev/null || true)
  get_issue() {
    echo "{\"description\":${escaped_desc},\"labels\":{\"nodes\":[{\"name\":\"feature\"}]}}"
  }

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "MANIFEST-1" "INIT-1" "feature" '[]' >/dev/null

  REPOS_ROOT="$repos_root" check_fast_path_eligible "MANIFEST-1" 2>/dev/null || true
  local result="$FAST_PATH_ELIGIBLE" reason="$FAST_PATH_REASON"

  rm -rf "$repos_root"
  if [ -n "$orig_get_issue" ]; then
    eval "$orig_get_issue"
  fi

  [ "$result" = "true" ] && [ "$reason" = "pre_approved" ] || {
    echo "expected eligible=true reason=pre_approved from manifest alone, got eligible=$result reason=$reason" >&2
    return 1
  }
}

test_manifest_absent_not_planned_regardless_of_live_label() {
  # tracker-planner-and-fallback-cutover (5.1): manifest-only ELIGIBILITY
  # decision — no manifest means not_planned even when the still-live-
  # fetched description (out of scope for this migration; see 3.2's own
  # comment above) carries a live "feature" label. The label content is
  # never consulted for eligibility any more, only manifest presence.
  local orig_get_issue
  orig_get_issue=$(declare -f get_issue 2>/dev/null || true)
  get_issue() {
    echo '{"description":"Just a normal ticket","labels":{"nodes":[{"name":"feature"}]}}'
  }

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" check_fast_path_eligible "NO-MANIFEST-1" 2>/dev/null || true
  local result="$FAST_PATH_ELIGIBLE" reason="$FAST_PATH_REASON"

  rm -rf "$repos_root"
  if [ -n "$orig_get_issue" ]; then
    eval "$orig_get_issue"
  fi

  [ "$result" = "false" ] && [ "$reason" = "not_planned" ] || {
    echo "expected eligible=false reason=not_planned with no manifest, got eligible=$result reason=$reason" >&2
    return 1
  }
}

test_pre_approved_true() {
  local desc
  desc=$(_build_ticket_description "0.92" "true")
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "true" ] && [ "$FAST_PATH_REASON" = "pre_approved" ]
}

test_high_confidence_not_pre_approved() {
  local desc
  desc=$(_build_ticket_description "0.90" "false")
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "true" ] && [ "$FAST_PATH_REASON" = "confidence_met" ]
}

test_low_confidence_not_pre_approved() {
  local desc
  desc=$(_build_ticket_description "0.35" "false")
  local rc=0
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || rc=$?
  # Gets caught by validator (PLANNED_TICKET_MIN_CONFIDENCE=0.5), not the
  # fast-path confidence check (FAST_PATH_CONFIDENCE_THRESHOLD=0.85).
  if [ "$FAST_PATH_ELIGIBLE" != "false" ] || [ "$FAST_PATH_REASON" != "low_confidence_not_preapproved" ]; then
    return 99
  fi
  # The function's own exit code is the result (_run_exit_code expects 2).
  return "$rc"
}

test_low_confidence_but_pre_approved() {
  local desc
  desc=$(_build_ticket_description "0.35" "true")
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "true" ] && [ "$FAST_PATH_REASON" = "pre_approved" ]
}

test_missing_planner_block() {
  local desc="Just a regular ticket with planned label but no block"
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "false" ] && [ "$FAST_PATH_REASON" = "malformed_block" ]
}

test_malformed_block_missing_fields() {
  local desc="## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-42"
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "false" ] && [ "$FAST_PATH_REASON" = "malformed_block" ]
}

test_future_schema_version_accepted() {
  local desc
  desc=$(_build_ticket_description "0.92" "true" "Balanced" "false" "3")
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  # Future schema versions are tolerated — should still be eligible
  [ "$FAST_PATH_ELIGIBLE" = "true" ]
}

# ── Field extraction tests ─────────────────────────────────────────────────

test_field_extraction_after_eligible() {
  local desc
  desc=$(_build_ticket_description "0.88" "true" "Innovative" "true")
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "true" ] || return 1
  [ "$FAST_PATH_INITIATIVE" = "INIT-42" ] || {
    echo "  expected INIT-42, got $FAST_PATH_INITIATIVE"
    return 1
  }
  [ "$FAST_PATH_EPIC" = "CRE-100" ] || {
    echo "  expected CRE-100, got $FAST_PATH_EPIC"
    return 1
  }
  [ "$FAST_PATH_CONFIDENCE" = "0.88" ] || {
    echo "  expected 0.88, got $FAST_PATH_CONFIDENCE"
    return 1
  }
  [ "$FAST_PATH_STRATEGY" = "Innovative" ] || {
    echo "  expected Innovative, got $FAST_PATH_STRATEGY"
    return 1
  }
  [ "$FAST_PATH_DECISION" = "Extend DebtCollector with new payment method enum" ] || {
    echo "  decision mismatch"
    return 1
  }
  [ "$FAST_PATH_AFFECTED_SERVICES" = "debt-collection, payment-gateway" ] || {
    echo "  services mismatch"
    return 1
  }
  [ "$FAST_PATH_TARGET_SYMBOLS" = "DebtCollector.collect:src/collector.ts:42;PaymentMethod.parse:src/payment.ts:88" ] || {
    echo "  symbols mismatch"
    return 1
  }
  [ "$FAST_PATH_PRE_APPROVED" = "true" ] || {
    echo "  pre-approved mismatch"
    return 1
  }
  [ "$FAST_PATH_GENERATED" = "2026-07-07T18:00:00Z" ] || {
    echo "  generated mismatch"
    return 1
  }
  [ "$FAST_PATH_REGENERATE" = "true" ] || {
    echo "  regenerate mismatch"
    return 1
  }
  [ "$FAST_PATH_SCHEMA_VERSION" = "1" ] || {
    echo "  schema-version mismatch"
    return 1
  }
}

# ── Strategy → complexity mapping tests ────────────────────────────────────

test_conservative_is_simple() {
  [ "$(map_strategy_to_complexity "Conservative")" = "simple" ]
}

test_balanced_is_complex() {
  [ "$(map_strategy_to_complexity "Balanced")" = "complex" ]
}

test_innovative_is_complex() {
  [ "$(map_strategy_to_complexity "Innovative")" = "complex" ]
}

test_unknown_strategy_defaults_to_complex() {
  [ "$(map_strategy_to_complexity "chaos")" = "complex" ]
}

# ── Notes generation tests ─────────────────────────────────────────────────

test_generate_fast_path_notes() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local desc
  desc=$(_build_ticket_description "0.92" "true" "Conservative" "false")

  # Run eligibility check to populate FAST_PATH_* variables
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "true" ] || {
    rm -rf "$tmpdir"
    return 1
  }

  generate_fast_path_notes "$tmpdir" "CRE-200"

  # Verify key sections exist
  grep -q "^# Working Notes — CRE-200" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing title"
    return 1
  }
  # The shared fixture is payment-themed, so Reversibility escalates its
  # Conservative strategy (complexity-classifier-calibration). The neutral
  # Conservative → simple case is test_fast_path_conservative_no_trigger_stays_simple.
  grep -q "^\*\*Score:\*\* complex" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing complexity"
    return 1
  }
  grep -q "fast-path" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing fast-path marker"
    return 1
  }
  grep -q "Planner Decision:" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing decision"
    return 1
  }
  grep -q "INIT-42" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing initiative"
    return 1
  }
  grep -q "debt-collection" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing affected services"
    return 1
  }
  grep -q "DebtCollector.collect" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing target symbols"
    return 1
  }
  grep -q "readiness critique" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing still-required note"
    return 1
  }

  rm -rf "$tmpdir"
  return 0
}

test_generate_fast_path_notes_regenerate_warning() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local desc
  desc=$(_build_ticket_description "0.92" "true" "Balanced" "true")

  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  generate_fast_path_notes "$tmpdir" "CRE-201"

  grep -q "Planner recommends regenerating" "$tmpdir/notes.md" || {
    rm -rf "$tmpdir"
    echo "  missing regenerate warning"
    return 1
  }

  rm -rf "$tmpdir"
  return 0
}

# ── Reversibility escalation tests (complexity-classifier-calibration) ─────

# _build_neutral_description <strategy> [body]
# A planned ticket whose block and body carry no Reversibility trigger.
_build_neutral_description() {
  local strategy="$1"
  local body="${2:-Fix the column alignment in the monthly report export.}"
  cat <<DESC
${body}

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-42
**Epic:** CRE-100
**Confidence:** 0.92
**Strategy:** ${strategy}
**Decision:** Adjust the export column widths
**Affected Services:** reporting
**Target Symbols:** ReportExporter.render:src/export.ts:12
**Pre-approved:** true
**Generated:** 2026-07-07T18:00:00Z
**Regenerate:** false
DESC
}

# _fast_path_notes_for <description> — prints the generated notes.md
_fast_path_notes_for() {
  local tmpdir
  tmpdir=$(mktemp -d)
  check_fast_path_eligible "TEST-1" "$1" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "true" ] || {
    rm -rf "$tmpdir"
    return 1
  }
  generate_fast_path_notes "$tmpdir" "CRE-300"
  cat "$tmpdir/notes.md"
  rm -rf "$tmpdir"
}

test_fast_path_conservative_migration_escalates() {
  local notes
  notes=$(_fast_path_notes_for "$(_build_neutral_description "Conservative" \
    "Add a nullable archived_at column: ALTER TABLE report ADD COLUMN archived_at.")") || return 1
  grep -q '^\*\*Score:\*\* complex$' <<<"$notes" &&
    grep -q '^\*\*Weighted score:\*\* 3 (threshold 3)$' <<<"$notes" &&
    grep -q '^\*\*Axes fired:\*\* reversibility:3 (fast-path keyword — schema-migration: ' <<<"$notes" &&
    grep -q 'Escalated to complex: Reversibility fired' <<<"$notes"
}

test_fast_path_conservative_no_trigger_stays_simple() {
  local notes
  notes=$(_fast_path_notes_for "$(_build_neutral_description "Conservative")") || return 1
  grep -q '^\*\*Score:\*\* simple$' <<<"$notes" &&
    grep -q '^\*\*Weighted score:\*\* n/a (fast-path' <<<"$notes" &&
    grep -q 'reversibility keyword scan: no match' <<<"$notes"
}

test_fast_path_innovative_no_trigger_stays_complex() {
  local notes
  notes=$(_fast_path_notes_for "$(_build_neutral_description "Innovative")") || return 1
  grep -q '^\*\*Score:\*\* complex$' <<<"$notes" &&
    grep -q 'reversibility keyword scan: no match' <<<"$notes"
}

test_fast_path_unknown_strategy_stays_complex() {
  # An unknown Strategy fails block validation upstream, so set it after
  # eligibility to exercise generate_fast_path_notes' own default.
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  check_fast_path_eligible "TEST-1" "$(_build_neutral_description "Conservative")" "true" 2>/dev/null || true
  FAST_PATH_STRATEGY="Experimental"
  generate_fast_path_notes "$tmpdir" "CRE-301"
  grep -q '^\*\*Score:\*\* complex$' "$tmpdir/notes.md" || rc=1
  rm -rf "$tmpdir"
  return "$rc"
}

test_fast_path_payment_fixture_escalates() {
  local notes
  notes=$(_fast_path_notes_for "$(_build_ticket_description "0.92" "true" "Conservative" "false")") || return 1
  grep -q '^\*\*Axes fired:\*\* reversibility:3 (fast-path keyword — payment-path: ' <<<"$notes"
}

test_reversibility_trigger_positives() {
  local text
  for text in "DROP TABLE legacy" "rename column foo" "schema migration for users" \
    "add a Flyway script" "TRUNCATE audit_log" "backfill the totals" \
    "refund flow" "billing cycle" "authorization rule for admins" \
    "fix unauthorized error" "add @PreAuthorize to the controller" \
    "breaking API change" "remove the endpoint" "cannot be rolled back"; do
    detect_reversibility_trigger "$text" >/dev/null || {
      echo "  no fire: $text"
      return 1
    }
  done
}

test_reversibility_trigger_negatives() {
  local text
  for text in "refactor the reporting module into pure functions" \
    "update the authorship footer" "prepayment estimate copy" \
    "migrate the button styles" "rollback-safe CSS tweak" ""; do
    if detect_reversibility_trigger "$text" >/dev/null; then
      echo "  fired: $text"
      return 1
    fi
  done
}

test_fast_path_description_does_not_leak() {
  check_fast_path_eligible "TEST-1" "$(_build_neutral_description "Conservative" "ALTER TABLE x")" "true" 2>/dev/null || true
  unset_fast_path_vars
  [ -z "${FAST_PATH_DESCRIPTION:-}" ]
}

# ── Edge case tests ────────────────────────────────────────────────────────

test_confidence_exactly_at_threshold() {
  local desc
  desc=$(_build_ticket_description "0.85" "false")
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "true" ] && [ "$FAST_PATH_REASON" = "confidence_met" ]
}

test_confidence_just_below_threshold() {
  local desc
  desc=$(_build_ticket_description "0.84" "false")
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "false" ] && [ "$FAST_PATH_REASON" = "confidence_below_threshold" ]
}

test_pre_approved_trumps_low_confidence() {
  # Even at 0.10 confidence, pre-approved=true should be eligible
  local desc
  desc=$(_build_ticket_description "0.10" "true")
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  [ "$FAST_PATH_ELIGIBLE" = "true" ] && [ "$FAST_PATH_REASON" = "pre_approved" ]
}

test_empty_target_symbols_rejected() {
  local desc
  desc=$(
    cat <<DESC
Ticket description.

## Planner Context
**Schema-Version:** 1
**Initiative:** INIT-42
**Epic:** CRE-100
**Confidence:** 0.92
**Strategy:** Conservative
**Decision:** Simple fix
**Affected Services:** debt-collection
**Target Symbols:**
**Pre-approved:** true
**Generated:** 2026-07-07T18:00:00Z
**Regenerate:** false
DESC
  )
  check_fast_path_eligible "TEST-1" "$desc" "true" 2>/dev/null || true
  # Empty Target Symbols is a required field — treated as missing, not valid
  [ "$FAST_PATH_ELIGIBLE" = "false" ] && [ "$FAST_PATH_REASON" = "malformed_block" ]
}

# ── Test runner ─────────────────────────────────────────────────────────────

FILTER="${1:-}"

echo "=== Eligibility tests ==="
_run "api_error (get_issue fails)" test_api_error
_run "no planned label" test_no_planned_label
_run "manifest only — no live planned label" test_manifest_only_no_live_planned_label
_run "manifest absent — not_planned regardless of live label" test_manifest_absent_not_planned_regardless_of_live_label
_run "pre-approved=true" test_pre_approved_true
_run "high confidence, not pre-approved" test_high_confidence_not_pre_approved
_run_exit_code "low confidence, not pre-approved (exit 2)" 2 test_low_confidence_not_pre_approved
_run "low confidence but pre-approved" test_low_confidence_but_pre_approved
_run "missing Planner Context block" test_missing_planner_block
_run "malformed block (missing fields)" test_malformed_block_missing_fields
_run "future schema version accepted" test_future_schema_version_accepted

echo ""
echo "=== Field extraction tests ==="
_run "all fields extracted" test_field_extraction_after_eligible

echo ""
echo "=== Strategy mapping tests ==="
_run "Conservative → simple" test_conservative_is_simple
_run "Balanced → complex" test_balanced_is_complex
_run "Innovative → complex" test_innovative_is_complex
_run "unknown → complex (safe default)" test_unknown_strategy_defaults_to_complex

echo ""
echo "=== Notes generation tests ==="
_run "generate fast-path notes.md" test_generate_fast_path_notes
_run "regenerate warning in notes" test_generate_fast_path_notes_regenerate_warning

echo ""
echo "=== Reversibility escalation tests ==="
_run "Conservative + migration → complex" test_fast_path_conservative_migration_escalates
_run "Conservative, no trigger → simple" test_fast_path_conservative_no_trigger_stays_simple
_run "Innovative, no trigger → complex (no de-escalation)" test_fast_path_innovative_no_trigger_stays_complex
_run "unknown strategy → complex" test_fast_path_unknown_strategy_stays_complex
_run "payment fixture → reversibility fires" test_fast_path_payment_fixture_escalates
_run "trigger keywords fire" test_reversibility_trigger_positives
_run "non-trigger text does not fire" test_reversibility_trigger_negatives
_run "FAST_PATH_DESCRIPTION cleared by unset" test_fast_path_description_does_not_leak

# Sourcing the lib in a clean shell must define get_issue: without
# linear-api.sh every check_fast_path_eligible call failed as api_error.
test_sourcing_loads_get_issue() {
  env -i HOME="$HOME" PATH="$PATH" bash -c \
    'source "$1/appraise-fast-path.sh" && declare -F get_issue >/dev/null' _ "$LIB_DIR"
}

echo ""
echo "=== Dependency tests ==="
_run "sourcing defines get_issue" test_sourcing_loads_get_issue

echo ""
echo "=== Edge case tests ==="
_run "confidence exactly at threshold" test_confidence_exactly_at_threshold
_run "confidence just below threshold" test_confidence_just_below_threshold
_run "pre-approved trumps low confidence" test_pre_approved_trumps_low_confidence
_run "empty target symbols rejected" test_empty_target_symbols_rejected

# ── Exit code tests ────────────────────────────────────────────────────────
# The header's contract: 0 eligible, 1 not eligible, 2 confidence gated. Each
# case runs the real function in a subshell and prints its exit code, the
# FAST_PATH_EXIT_CODE global and the reason, so a code that disagrees with the
# global or the reason fails. The log and scratch dir are private to the case.
RC_TMP=$(mktemp -d)
trap 'rm -rf "$RC_TMP"' EXIT

# _rc_case <name> <expected "rc global reason"> <get_issue: ok|fail|none> <args...>
_rc_case() {
  local name="$1" expected="$2" issue="$3" got
  shift 3
  got=$(
    export LOG_FILE="$RC_TMP/pipeline.log" TICKET_TMP_DIR="$RC_TMP/tmp" REPOS_ROOT="$RC_TMP/repos"
    case "$issue" in
    fail) get_issue() { return 1; } ;;
    ok) get_issue() { echo '{"description":"Just a normal ticket","labels":{"nodes":[]}}'; } ;;
    esac
    rc=0
    check_fast_path_eligible "$@" >/dev/null 2>&1 || rc=$?
    echo "$rc ${FAST_PATH_EXIT_CODE:-unset} ${FAST_PATH_REASON:-unset}"
  )
  if [ "$got" = "$expected" ]; then
    echo "PASS: $name ($got)"
    ((PASS++)) || true
  else
    echo "FAIL: $name (expected '$expected', got '$got')"
    ((FAIL++)) || true
  fi
}

echo ""
echo "=== Exit code tests ==="
mkdir -p "$RC_TMP/repos"
_rc_case "rc 1: get_issue fails" "1 1 api_error" fail "TEST-1" "" ""
_rc_case "rc 1: fetched, no manifest" "1 1 not_planned" ok "TEST-1"
_rc_case "rc 1: no planned label" "1 1 not_planned" none "TEST-1" "Just a normal ticket" "false"
_rc_case "rc 1: no Planner Context block" "1 1 malformed_block" none "TEST-1" "Just a normal ticket" "true"
_rc_case "rc 0: pre-approved" "0 0 pre_approved" none "TEST-1" "$(_build_ticket_description "0.92" "true")" "true"
_rc_case "rc 0: pre-approved at low confidence" "0 0 pre_approved" none "TEST-1" "$(_build_ticket_description "0.35" "true")" "true"
_rc_case "rc 0: confidence at the threshold" "0 0 confidence_met" none "TEST-1" "$(_build_ticket_description "0.85" "false")" "true"
_rc_case "rc 2: below the validation floor" "2 2 low_confidence_not_preapproved" none "TEST-1" "$(_build_ticket_description "0.35" "false")" "true"
_rc_case "rc 2: below the fast-path threshold" "2 2 confidence_below_threshold" none "TEST-1" "$(_build_ticket_description "0.84" "false")" "true"

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
