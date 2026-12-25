#!/usr/bin/env bash
# test-branch-resolve.sh — unit tests for lib/branch-resolve.sh
# Usage: bash test-branch-resolve.sh [test_name_filter]
set -eo pipefail
# The flag-off cases must not see a caller's control-facts names (slice 5).
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── CI-safe declare guards ─────────────────────────────────────────────────
if ! declare -f get_issue >/dev/null 2>&1; then
  get_issue() {
    echo "get_issue: CI stub — override in test setup" >&2
    echo '{"data":{"issue":{"title":"Test ticket","parent":null}}}'
  }
fi
if ! declare -f _plog >/dev/null 2>&1; then
  _plog() { :; }
fi
if ! declare -f hb_gate >/dev/null 2>&1; then
  hb_gate() { :; }
fi
if ! declare -f check_branch_directive_description >/dev/null 2>&1; then
  check_branch_directive_description() {
    # Stub: no directive present
    CHECK_EXIT_CODE=1
    CHECK_RESULT="absent"
    return 1
  }
fi

source "$LIB_DIR/config.sh"
source "$LIB_DIR/planned-ticket-check.sh"
source "$LIB_DIR/branch-directive-check.sh"
source "$LIB_DIR/branch-resolve.sh"
# manifest-write.sh, for seeding epic manifests directly — the only way left
# to exercise a directive now that _epic_branch_directive has no live
# fallback (tracker-planner-and-fallback-cutover, 3.5).
source "$LIB_DIR/manifest-write.sh"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  # Subshell isolation: tests eval parsed output into global variables
  # (BASE_BRANCH, BRANCH_SOURCE, ...); without isolation one test's values
  # leak into the next test's resolve_branch_context default fallback.
  if ("$@") 2>/dev/null; then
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
  "$@" 2>/dev/null || actual=$?
  if [ "$actual" -eq "$expected" ]; then
    echo "PASS: $name (exit $actual)"
    ((PASS++)) || true
  else
    echo "FAIL: $name (expected exit $expected, got $actual)"
    ((FAIL++)) || true
  fi
}

# ── Helpers ──────────────────────────────────────────────────────────────────

# Parse a BRANCH_CONTEXT_RESULT block from stdin, emit shell variables
_parse_result() {
  local block
  block=$(cat)
  echo "$block" | while IFS= read -r line; do
    case "$line" in
    "BRANCH_CONTEXT_RESULT") ;;
    "END_BRANCH_CONTEXT_RESULT") ;;
    *)
      local key
      key=$(echo "$line" | sed -n 's/^[[:space:]]*\([A-Z_]*\):[[:space:]]*\(.*\)$/\1/p')
      local val
      val=$(echo "$line" | sed -n 's/^[[:space:]]*\([A-Z_]*\):[[:space:]]*\(.*\)$/\2/p')
      [ -n "$key" ] && echo "${key}='${val}'"
      ;;
    esac
  done
}

# ── Fixtures ────────────────────────────────────────────────────────────────

VALID_DIRECTIVE_PARENT='{
  "id": "CRE-100",
  "description": "## Branch Directive\n**Schema-Version:** 1\n**Branch:** epic/debt-collection-v2\n**Base:** develop\n**Merge Policy:** manual\n**Sync Policy:** rebase-on-base-change\n**Created:** 2026-07-25T10:00:00Z"
}'

EPIC_UAT_PARENT='{
  "id": "CRE-100",
  "description": "## Branch Directive\n**Schema-Version:** 2\n**Branch:** epic/debt-collection-v2\n**Base:** develop\n**Merge Policy:** manual\n**Sync Policy:** rebase-on-base-change\n**UAT Policy:** epic\n**Created:** 2026-07-25T10:00:00Z"
}'

NO_DIRECTIVE_PARENT='{
  "id": "CRE-200",
  "description": "Just a regular epic description."
}'

echo "=== Precedence tests ==="
echo ""

# ── 5.7: Precedence chain ───────────────────────────────────────────────────

# Flag beats directive
test_flag_beats_directive() {
  local output
  output=$(resolve_branch_context "CRE-123" \
    --branch "epic/override-x" \
    --title "Fix auth bug" \
    --parent-json "$VALID_DIRECTIVE_PARENT" 2>/dev/null) || return 1

  local parsed
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "flag" ] || {
    echo "  expected BRANCH_SOURCE=flag, got $BRANCH_SOURCE" >&2
    return 1
  }
  [ "$BASE_BRANCH" = "epic/override-x" ] || {
    echo "  expected BASE_BRANCH=epic/override-x, got $BASE_BRANCH" >&2
    return 1
  }
  [ "$INTEGRATION_BRANCH" = "epic/override-x" ] || {
    echo "  expected INTEGRATION_BRANCH=epic/override-x, got $INTEGRATION_BRANCH" >&2
    return 1
  }
  return 0
}
_run "flag beats directive" test_flag_beats_directive

# Directive beats default. Seeded epic manifest (3.5) — VALID_DIRECTIVE_
# PARENT's description is unused, only its .id keys the manifest lookup.
test_directive_beats_default() {
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-100" "epic/debt-collection-v2" "per-ticket" "manual" '[]' >/dev/null

  local output
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-123" \
    --title "Fix auth bug" \
    --parent-json "$VALID_DIRECTIVE_PARENT" 2>/dev/null) || {
    rm -rf "$tmp"
    return 1
  }
  rm -rf "$tmp"

  local parsed
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "epic-directive" ] || {
    echo "  expected BRANCH_SOURCE=epic-directive, got $BRANCH_SOURCE" >&2
    return 1
  }
  [ "$BASE_BRANCH" = "epic/debt-collection-v2" ] || {
    echo "  expected BASE_BRANCH=epic/debt-collection-v2 (directive Branch, not Base), got $BASE_BRANCH" >&2
    return 1
  }
  [ "$INTEGRATION_BRANCH" = "epic/debt-collection-v2" ] || {
    echo "  expected INTEGRATION_BRANCH=epic/debt-collection-v2, got $INTEGRATION_BRANCH" >&2
    return 1
  }
  [ "$EPIC_ID" = "CRE-100" ] || {
    echo "  expected EPIC_ID=CRE-100, got $EPIC_ID" >&2
    return 1
  }
  return 0
}
_run "directive beats default" test_directive_beats_default

# No parent → default
test_no_parent_default() {
  local output
  output=$(resolve_branch_context "CRE-123" \
    --title "Fix auth bug" 2>/dev/null) || return 1

  local parsed
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "default" ] || {
    echo "  expected BRANCH_SOURCE=default, got $BRANCH_SOURCE" >&2
    return 1
  }
  [ "$BASE_BRANCH" = "develop" ] || {
    echo "  expected BASE_BRANCH=develop, got $BASE_BRANCH" >&2
    return 1
  }
  [ -z "$INTEGRATION_BRANCH" ] || {
    echo "  expected empty INTEGRATION_BRANCH, got $INTEGRATION_BRANCH" >&2
    return 1
  }
  [ -z "$EPIC_ID" ] || {
    echo "  expected empty EPIC_ID, got $EPIC_ID" >&2
    return 1
  }
  return 0
}
_run "no parent → default" test_no_parent_default

# Parent without directive → default
test_parent_no_directive() {
  local output
  output=$(resolve_branch_context "CRE-123" \
    --title "Fix auth bug" \
    --parent-json "$NO_DIRECTIVE_PARENT" 2>/dev/null) || return 1

  local parsed
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "default" ] || {
    echo "  expected BRANCH_SOURCE=default, got $BRANCH_SOURCE" >&2
    return 1
  }
  [ "$EPIC_ID" = "CRE-200" ] || {
    echo "  expected EPIC_ID=CRE-200, got $EPIC_ID" >&2
    return 1
  }
  return 0
}
_run "parent without directive → default" test_parent_no_directive

# tracker-planner-and-fallback-cutover (3.5): _epic_branch_directive no
# longer parses (or validates) a live description — a cached manifest value
# was already validated once when written, so BRANCH_DIRECTIVE_INVALID is
# currently unreachable from this function (kept as a defensive backstop in
# the code; see the comment at its call site). The malformed-directive test
# that lived here asserted the retired live-validation path and is removed
# rather than adapted, per the audit's rule.

# Invalid --branch flag → failure
test_invalid_flag() {
  local actual=0
  resolve_branch_context "CRE-123" \
    --branch "../escape" \
    --title "Fix auth" 2>/dev/null || actual=$?

  [ "$actual" -ne 0 ] || {
    echo "  expected non-zero exit" >&2
    return 1
  }
  return 0
}
_run "invalid --branch flag → failure" test_invalid_flag

# --branch with valid branch name works
test_valid_flag() {
  local output
  output=$(resolve_branch_context "CRE-123" \
    --branch "epic/test-x" \
    --title "Fix auth" 2>/dev/null) || return 1

  local parsed
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "flag" ] || return 1
  [ "$BASE_BRANCH" = "epic/test-x" ] || return 1
  [ "$INTEGRATION_BRANCH" = "epic/test-x" ] || return 1
  return 0
}
_run "--branch with valid name works" test_valid_flag

echo ""
echo "=== Output format tests ==="
echo ""

# BRANCH_CONTEXT_RESULT block structure
test_result_block_structure() {
  local output
  output=$(resolve_branch_context "CRE-123" \
    --title "Fix auth bug" 2>/dev/null) || return 1

  grep -q "BRANCH_CONTEXT_RESULT" <<<"$output" || return 1
  grep -q "END_BRANCH_CONTEXT_RESULT" <<<"$output" || return 1
  grep -q "TICKET_BRANCH:" <<<"$output" || return 1
  grep -q "BASE_BRANCH:" <<<"$output" || return 1
  grep -q "INTEGRATION_BRANCH:" <<<"$output" || return 1
  grep -q "EPIC_ID:" <<<"$output" || return 1
  grep -q "BRANCH_SOURCE:" <<<"$output" || return 1
  return 0
}
_run "result block has all required fields" test_result_block_structure

# TICKET_BRANCH follows naming convention
test_ticket_branch_format() {
  local output
  output=$(resolve_branch_context "CRE-123" \
    --title "Fix auth bug" 2>/dev/null) || return 1

  local tb
  tb=$(echo "$output" | sed -n 's/^[[:space:]]*TICKET_BRANCH:[[:space:]]*\(.*\)$/\1/p')
  # Should start with the prefix and contain the ticket ID
  grep -q "CRE-123" <<<"$tb" || {
    echo "  TICKET_BRANCH missing ticket ID: $tb" >&2
    return 1
  }
  [ ${#tb} -le 60 ] || {
    echo "  TICKET_BRANCH exceeds 60 chars: ${#tb}" >&2
    return 1
  }
  return 0
}
_run "TICKET_BRANCH follows naming convention" test_ticket_branch_format

echo ""
echo "=== Determinism tests ==="
echo ""

# ── 5.8: Determinism ────────────────────────────────────────────────────────

test_determinism() {
  local a b
  a=$(resolve_branch_context "CRE-123" \
    --title "Fix auth bug" \
    --parent-json "$VALID_DIRECTIVE_PARENT" 2>/dev/null)
  b=$(resolve_branch_context "CRE-123" \
    --title "Fix auth bug" \
    --parent-json "$VALID_DIRECTIVE_PARENT" 2>/dev/null)

  [ "$a" = "$b" ] || {
    echo "  outputs differ" >&2
    return 1
  }
  return 0
}
_run "determinism: repeated resolution yields identical output" test_determinism

# Determinism with different inputs should differ
test_different_inputs_differ() {
  local a b
  a=$(resolve_branch_context "CRE-123" --title "Fix auth" 2>/dev/null)
  b=$(resolve_branch_context "CRE-456" --title "Fix auth" 2>/dev/null)

  [ "$a" != "$b" ] || {
    echo "  different tickets should produce different output" >&2
    return 1
  }
  return 0
}
_run "different tickets produce different branches" test_different_inputs_differ

echo ""
echo "=== Edge case tests ==="
echo ""

# Ticket with special chars in title
test_special_title_chars() {
  local output
  output=$(resolve_branch_context "CRE-123" \
    --title "Fix: OAuth & JWT tokens (urgent!!!)" 2>/dev/null) || return 1

  local tb
  tb=$(echo "$output" | sed -n 's/^[[:space:]]*TICKET_BRANCH:[[:space:]]*\(.*\)$/\1/p')
  # Should not contain metacharacters
  grep -qv '[;&|()!$`<>]' <<<"$tb" || {
    echo "  TICKET_BRANCH has metacharacters: $tb" >&2
    return 1
  }
  return 0
}
_run "special title chars are slugified" test_special_title_chars

# Very long title is capped
test_long_title_capped() {
  local output
  output=$(resolve_branch_context "CRE-123" \
    --title "Implement comprehensive two-factor authentication with SMS and email fallback for enterprise customers" 2>/dev/null) || return 1

  local tb
  tb=$(echo "$output" | sed -n 's/^[[:space:]]*TICKET_BRANCH:[[:space:]]*\(.*\)$/\1/p')
  [ ${#tb} -le 60 ] || {
    echo "  TICKET_BRANCH too long: ${#tb} chars" >&2
    return 1
  }
  return 0
}
_run "very long title is capped at 60 chars" test_long_title_capped

# Directive declares a base different from its branch: the directive's Branch
# still wins for BASE_BRANCH (per branch-resolution spec), not the declared Base.
# tracker-planner-and-fallback-cutover (3.5): the directive comes from a
# seeded epic manifest, not from --parent-json's description — that field
# is no longer parsed at all, only .id (to key the manifest lookup).
test_directive_different_base() {
  local parent='{"id": "CRE-300"}'
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-300" "epic/hotfix" "per-ticket" "manual" '[]' >/dev/null

  local output
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-789" \
    --title "Hotfix login" \
    --parent-json "$parent" 2>/dev/null) || {
    rm -rf "$tmp"
    return 1
  }
  rm -rf "$tmp"

  local parsed
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BASE_BRANCH" = "epic/hotfix" ] || {
    echo "  expected BASE_BRANCH=epic/hotfix (directive Branch), got $BASE_BRANCH" >&2
    return 1
  }
  [ "$INTEGRATION_BRANCH" = "epic/hotfix" ] || {
    echo "  expected INTEGRATION_BRANCH=epic/hotfix, got $INTEGRATION_BRANCH" >&2
    return 1
  }
  return 0
}
_run "directive Branch beats declared Base" test_directive_different_base

# ── UAT policy on the branch-context rail ────────────────────────────────────

test_uat_policy_from_directive() {
  # tracker-planner-and-fallback-cutover (3.5): seeded epic manifest, not
  # EPIC_UAT_PARENT's description — that field is no longer parsed.
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-100" "epic/debt-collection-v2" "epic" "manual" '[]' >/dev/null

  local output parsed
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-123" \
    --title "Fix auth bug" \
    --parent-json "$EPIC_UAT_PARENT" 2>/dev/null) || {
    rm -rf "$tmp"
    return 1
  }
  rm -rf "$tmp"
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$UAT_POLICY" = "epic" ] || {
    echo "  expected UAT_POLICY=epic, got '$UAT_POLICY'" >&2
    return 1
  }
  return 0
}
_run "UAT_POLICY resolved from parent directive" test_uat_policy_from_directive

test_uat_policy_default_materialised() {
  # Directive present but declaring no UAT Policy — the normalised default must
  # be emitted so no consumer re-derives it.
  local output parsed
  output=$(resolve_branch_context "CRE-123" \
    --title "Fix auth bug" \
    --parent-json "$VALID_DIRECTIVE_PARENT" 2>/dev/null) || return 1
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$UAT_POLICY" = "per-ticket" ] || {
    echo "  expected UAT_POLICY=per-ticket, got '$UAT_POLICY'" >&2
    return 1
  }
  return 0
}
_run "UAT_POLICY defaults to per-ticket when directive omits it" test_uat_policy_default_materialised

test_uat_policy_no_parent_is_per_ticket() {
  local output parsed
  output=$(resolve_branch_context "CRE-123" --title "Fix auth bug" 2>/dev/null) || return 1
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$UAT_POLICY" = "per-ticket" ] || {
    echo "  expected UAT_POLICY=per-ticket for a ticket with no parent, got '$UAT_POLICY'" >&2
    return 1
  }
  return 0
}
_run "ticket outside a shared-branch epic resolves per-ticket" test_uat_policy_no_parent_is_per_ticket

test_uat_policy_survives_branch_override() {
  # --branch retargets the branch; it does not detach the ticket from its
  # epic's acceptance model. Regressing this silently re-stalls the chain.
  # Seeded epic manifest (3.5) — EPIC_UAT_PARENT's description is unused.
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-100" "epic/debt-collection-v2" "epic" "manual" '[]' >/dev/null

  local output parsed
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-123" \
    --branch "epic/override-x" \
    --title "Fix auth bug" \
    --parent-json "$EPIC_UAT_PARENT" 2>/dev/null) || {
    rm -rf "$tmp"
    return 1
  }
  rm -rf "$tmp"
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "flag" ] || {
    echo "  expected BRANCH_SOURCE=flag, got '$BRANCH_SOURCE'" >&2
    return 1
  }
  [ "$UAT_POLICY" = "epic" ] || {
    echo "  --branch override dropped the epic UAT policy, got '$UAT_POLICY'" >&2
    return 1
  }
  return 0
}
_run "UAT_POLICY survives an explicit --branch override" test_uat_policy_survives_branch_override

test_result_block_has_uat_policy() {
  local output
  output=$(resolve_branch_context "CRE-123" --title "Fix auth" 2>/dev/null) || return 1
  grep -q "UAT_POLICY:" <<<"$output" || {
    echo "  result block is missing the UAT_POLICY field" >&2
    return 1
  }
  return 0
}
_run "result block carries UAT_POLICY" test_result_block_has_uat_policy

# ── Merge policy on the branch-context rail ──────────────────────────────────

test_merge_policy_from_directive() {
  # Seeded epic manifest (3.5) — VALID_DIRECTIVE_PARENT's description is
  # unused.
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-100" "epic/debt-collection-v2" "per-ticket" "manual" '[]' >/dev/null

  local output parsed
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-123" \
    --title "Fix auth bug" \
    --parent-json "$VALID_DIRECTIVE_PARENT" 2>/dev/null) || {
    rm -rf "$tmp"
    return 1
  }
  rm -rf "$tmp"
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$MERGE_POLICY" = "manual" ] || {
    echo "  expected MERGE_POLICY=manual, got '$MERGE_POLICY'" >&2
    return 1
  }
  return 0
}
_run "MERGE_POLICY resolved from parent directive" test_merge_policy_from_directive

test_merge_policy_no_parent_is_empty() {
  # Unlike UAT_POLICY, absence must stay empty — a ticket with no epic
  # directive has no merge-policy opinion at all, not an implicit "manual".
  local output parsed
  output=$(resolve_branch_context "CRE-123" --title "Fix auth bug" 2>/dev/null) || return 1
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ -z "${MERGE_POLICY:-}" ] || {
    echo "  expected empty MERGE_POLICY for a ticket with no parent, got '$MERGE_POLICY'" >&2
    return 1
  }
  return 0
}
_run "ticket outside a directive-bearing epic resolves empty MERGE_POLICY" test_merge_policy_no_parent_is_empty

test_merge_policy_parent_without_directive_is_empty() {
  local output parsed
  output=$(resolve_branch_context "CRE-123" \
    --title "Fix auth bug" \
    --parent-json "$NO_DIRECTIVE_PARENT" 2>/dev/null) || return 1
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ -z "${MERGE_POLICY:-}" ] || {
    echo "  expected empty MERGE_POLICY, got '$MERGE_POLICY'" >&2
    return 1
  }
  return 0
}
_run "parent without directive resolves empty MERGE_POLICY" test_merge_policy_parent_without_directive_is_empty

test_merge_policy_survives_branch_override() {
  # --branch retargets the branch; it does not detach the ticket from its
  # epic's Merge Policy any more than it does for UAT policy. Seeded epic
  # manifest (3.5) — VALID_DIRECTIVE_PARENT's description is unused.
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-100" "epic/debt-collection-v2" "per-ticket" "manual" '[]' >/dev/null

  local output parsed
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-123" \
    --branch "epic/override-x" \
    --title "Fix auth bug" \
    --parent-json "$VALID_DIRECTIVE_PARENT" 2>/dev/null) || {
    rm -rf "$tmp"
    return 1
  }
  rm -rf "$tmp"
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "flag" ] || {
    echo "  expected BRANCH_SOURCE=flag, got '$BRANCH_SOURCE'" >&2
    return 1
  }
  [ "$MERGE_POLICY" = "manual" ] || {
    echo "  --branch override dropped the epic Merge Policy, got '$MERGE_POLICY'" >&2
    return 1
  }
  return 0
}
_run "MERGE_POLICY survives an explicit --branch override" test_merge_policy_survives_branch_override

test_result_block_has_merge_policy() {
  local output
  output=$(resolve_branch_context "CRE-123" --title "Fix auth" 2>/dev/null) || return 1
  grep -q "MERGE_POLICY:" <<<"$output" || {
    echo "  result block is missing the MERGE_POLICY field" >&2
    return 1
  }
  return 0
}
_run "result block carries MERGE_POLICY" test_result_block_has_merge_policy

# ── resolve_merge_policy (standalone) ───────────────────────────────────────

test_resolve_merge_policy_standalone() {
  # tracker-planner-and-fallback-cutover (3.5): manifest-only — a ticket
  # manifest naming its initiative, plus that epic's own manifest, replaces
  # the deleted get_issue-fetch-then-parse-description fallback.
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_ticket_manifest "CRE-999" "CRE-100" "bug" '[]' >/dev/null
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-100" "epic/x" "per-ticket" "manual" '[]' >/dev/null

  get_issue() {
    echo "get_issue: should not be called on the manifest-only path" >&2
    return 1
  }
  local got
  got=$(REPOS_ROOT="$tmp" resolve_merge_policy "CRE-999" 2>/dev/null)
  rm -rf "$tmp"
  unset -f get_issue
  [ "$got" = "manual" ] || {
    echo "  expected manual, got '$got'" >&2
    return 1
  }
  return 0
}
_run "resolve_merge_policy: standalone resolution from a directive" test_resolve_merge_policy_standalone

test_resolve_merge_policy_standalone_no_parent() {
  get_issue() {
    echo '{"id":"CRE-999","title":"Test ticket","parent":null}'
  }
  local got
  got=$(resolve_merge_policy "CRE-999" 2>/dev/null)
  [ -z "$got" ] || {
    echo "  expected empty policy for a ticket with no parent, got '$got'" >&2
    return 1
  }
  return 0
}
_run "resolve_merge_policy: standalone resolution with no parent stays empty" test_resolve_merge_policy_standalone_no_parent

# ── uat_decide_trigger ───────────────────────────────────────────────────────

test_trigger_epic_policy_goes_done() {
  local got
  got=$(uat_decide_trigger --policy epic --uat-url "https://uat.example.com")
  [ "$got" = "pr-review-pass-done" ] || {
    echo "  expected pr-review-pass-done under epic policy, got '$got'" >&2
    return 1
  }
  return 0
}
_run "uat_decide_trigger: epic policy routes to Done even with a UAT target" test_trigger_epic_policy_goes_done

test_trigger_per_ticket_with_url_goes_uat() {
  local got
  got=$(uat_decide_trigger --policy per-ticket --uat-url "https://uat.example.com")
  [ "$got" = "pr-review-pass-uat" ] || {
    echo "  expected pr-review-pass-uat, got '$got'" >&2
    return 1
  }
  return 0
}
_run "uat_decide_trigger: per-ticket with UAT target routes to UAT" test_trigger_per_ticket_with_url_goes_uat

test_trigger_per_ticket_without_url_goes_done() {
  local got
  got=$(uat_decide_trigger --policy per-ticket --uat-url "")
  [ "$got" = "pr-review-pass-done" ] || {
    echo "  expected pr-review-pass-done with no UAT target, got '$got'" >&2
    return 1
  }
  return 0
}
_run "uat_decide_trigger: per-ticket without UAT target routes to Done" test_trigger_per_ticket_without_url_goes_done

test_trigger_reads_policy_from_environment() {
  # This is how a phase agent gets it — exported by the agent env file.
  local got
  got=$(UAT_POLICY=epic uat_decide_trigger --uat-url "https://uat.example.com")
  [ "$got" = "pr-review-pass-done" ] || {
    echo "  expected env UAT_POLICY to be honoured, got '$got'" >&2
    return 1
  }
  return 0
}
_run "uat_decide_trigger: reads UAT_POLICY from the environment" test_trigger_reads_policy_from_environment

test_trigger_is_deterministic() {
  local a b
  a=$(uat_decide_trigger --policy per-ticket --uat-url "https://uat.example.com")
  b=$(uat_decide_trigger --policy per-ticket --uat-url "https://uat.example.com")
  [ "$a" = "$b" ] || {
    echo "  same inputs produced '$a' then '$b'" >&2
    return 1
  }
  return 0
}
_run "uat_decide_trigger: same inputs yield the same transition" test_trigger_is_deterministic

# ── uat_decide_trigger --merge-pending (GitHub #412) ─────────────────────────
# A PR left open for a human merge must not close a per-ticket ticket to Done:
# Done would claim the ticket finished while its code is still in an open PR.

test_trigger_merge_pending_per_ticket_goes_uat() {
  local got
  got=$(uat_decide_trigger --policy per-ticket --uat-url "" --merge-pending)
  [ "$got" = "pr-review-pass-uat" ] || {
    echo "  expected pr-review-pass-uat with a pending human merge, got '$got'" >&2
    return 1
  }
  return 0
}
_run "uat_decide_trigger: per-ticket, no UAT target, merge pending routes to UAT" test_trigger_merge_pending_per_ticket_goes_uat

test_trigger_merge_pending_with_url_still_uat() {
  local got
  got=$(uat_decide_trigger --policy per-ticket --uat-url "https://uat.example.com" --merge-pending)
  [ "$got" = "pr-review-pass-uat" ] || {
    echo "  expected pr-review-pass-uat, got '$got'" >&2
    return 1
  }
  return 0
}
_run "uat_decide_trigger: per-ticket with UAT target and merge pending routes to UAT" test_trigger_merge_pending_with_url_still_uat

test_trigger_merge_pending_epic_stays_in_review() {
  # GitHub #765. UAT Policy: epic children never park in UAT (the deadlock
  # that policy exists to avoid), but a child whose PR waits for a human merge
  # must not show Done either: it stays in Review, with or without a UAT
  # target, until merge-poll.sh fires merge-observed.
  local got url
  for url in "" "https://uat.example.com"; do
    got=$(uat_decide_trigger --policy epic --uat-url "$url" --merge-pending)
    [ "$got" = "pr-review-pass-merge-pending" ] || {
      echo "  expected pr-review-pass-merge-pending under epic policy (uat-url='$url'), got '$got'" >&2
      return 1
    }
  done
  return 0
}
_run "uat_decide_trigger: epic policy with --merge-pending stays in Review" test_trigger_merge_pending_epic_stays_in_review

test_trigger_epic_no_merge_pending_still_done() {
  # Auto-merge path: this run may merge the PR, so the child closes at once.
  local got
  got=$(uat_decide_trigger --policy epic --uat-url "")
  [ "$got" = "pr-review-pass-done" ] || {
    echo "  expected pr-review-pass-done without --merge-pending, got '$got'" >&2
    return 1
  }
  return 0
}
_run "uat_decide_trigger: epic policy without --merge-pending goes to Done" test_trigger_epic_no_merge_pending_still_done

# R2-1 (control-recorded-facts slice 5): --merge-deferred (fleetd will merge
# once it has verified the PR) stays in Review under epic policy and under
# per-ticket with no UAT target; per-ticket with a UAT target is UAT, as
# without the flag; --merge-pending wins over it.
test_trigger_merge_deferred() {
  local got want pol url extra
  while read -r pol url extra want; do
    [ "$url" != - ] || url=""
    [ "$extra" != - ] || extra=""
    # shellcheck disable=SC2086 # the optional flag, split on purpose
    got=$(uat_decide_trigger --policy "$pol" --uat-url "$url" --merge-deferred $extra)
    [ "$got" = "$want" ] || {
      echo "  --merge-deferred $pol url='$url' $extra: expected $want, got '$got'" >&2
      return 1
    }
  done <<'ROWS'
epic - - pr-review-pass-merge-pending
epic https://uat.example.com - pr-review-pass-merge-pending
per-ticket - - pr-review-pass-merge-pending
per-ticket https://uat.example.com - pr-review-pass-uat
per-ticket - --merge-pending pr-review-pass-uat
ROWS
  return 0
}
_run "uat_decide_trigger: --merge-deferred stays in Review unless per-ticket has a UAT target" test_trigger_merge_deferred

# ── merge_blocked_reason (GitHub #412) ───────────────────────────────────────

# _mbr_log [<mode>] [<outcome>] [extra line...] — a scratch pipeline log in
# $_MBR_LOG: one META|autonomy line (unless mode is empty), one
# META|outcome-label line (unless outcome is empty), then the extra lines.
_MBR_LOG=""
_mbr_log() {
  local mode="${1:-}" outcome="${2:-}"
  [ $# -le 2 ] || shift 2
  [ -n "$_MBR_LOG" ] && [ -f "$_MBR_LOG" ] || _MBR_LOG=$(mktemp)
  : >"$_MBR_LOG"
  [ -z "$mode" ] || echo "2026-10-01T00:00:00Z|META|autonomy|info|$mode" >>"$_MBR_LOG"
  [ -z "$outcome" ] || echo "2026-10-01T00:00:01Z|META|outcome-label|info|$outcome" >>"$_MBR_LOG"
  if [ $# -gt 0 ] && [ "$1" != "$mode" ]; then
    printf '%s\n' "$@" >>"$_MBR_LOG"
  fi
  return 0
}
_MBR_COMPLEX="complex ticket (no merge policy) requires human merge"

test_merge_blocked_reason_manual_autonomy() {
  local got
  got=$(AUTONOMY=manual MERGE_POLICY="" merge_blocked_reason T-601)
  [ "$got" = "pipeline autonomy=manual requires human merge" ] || {
    echo "  got '$got'" >&2
    return 1
  }
}
_run "merge_blocked_reason: autonomy=manual blocks the merge" test_merge_blocked_reason_manual_autonomy

test_merge_blocked_reason_merge_policy() {
  local got
  got=$(AUTONOMY=auto MERGE_POLICY=manual merge_blocked_reason T-602)
  [ "$got" = "epic Branch Directive Merge Policy: manual requires human merge" ] || {
    echo "  got '$got'" >&2
    return 1
  }
}
_run "merge_blocked_reason: an epic Merge Policy blocks the merge" test_merge_blocked_reason_merge_policy

test_merge_blocked_reason_auto_no_policy_empty() {
  # A simple ticket: both modes may merge, with no log and with a log that
  # records the same mode (and any outcome — the outcome rule is the
  # callers', not this function's, for a simple ticket).
  local got a b c d
  a=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=simple TAP_LOG="" merge_blocked_reason T-603)
  b=$(AUTONOMY=semi-auto MERGE_POLICY="" COMPLEXITY=simple TAP_LOG="" merge_blocked_reason T-603)
  _mbr_log auto Rough
  c=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=simple merge_blocked_reason --log-file "$_MBR_LOG" T-603)
  _mbr_log semi-auto Smooth
  d=$(AUTONOMY=semi-auto MERGE_POLICY="" COMPLEXITY=simple merge_blocked_reason --log-file "$_MBR_LOG" T-603)
  rm -f "$_MBR_LOG"
  [ -z "$a" ] && [ -z "$b" ] && [ -z "$c" ] && [ -z "$d" ] || {
    echo "  expected empty reason, got '$a' / '$b' / '$c' / '$d'" >&2
    return 1
  }
}
_run "merge_blocked_reason: auto/semi-auto with no Merge Policy may merge" test_merge_blocked_reason_auto_no_policy_empty

# GitHub #903: with no Merge Policy, only a simple ticket may be merged by
# an agent — the rule auto-merge.sh applies in its step 2. Re-scoped to
# semi-auto (auto-mode-no-complexity-hold): the assertion is unchanged, and
# it holds whatever the outcome.
test_merge_blocked_reason_complex_no_policy() {
  local got o
  for o in Smooth Rough ""; do
    _mbr_log semi-auto "$o"
    got=$(AUTONOMY=semi-auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
    [ "$got" = "$_MBR_COMPLEX" ] || {
      echo "  outcome '$o': got '$got'" >&2
      return 1
    }
  done
  rm -f "$_MBR_LOG"
}
_run "merge_blocked_reason: a complex ticket in semi-auto blocks the merge (#903)" test_merge_blocked_reason_complex_no_policy

# auto-mode-no-complexity-hold D6: the one exception.
test_merge_blocked_reason_complex_auto_smooth_empty() {
  local got
  _mbr_log auto Smooth
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  [ -z "$got" ] || {
    echo "  --log-file: got '$got'" >&2
    return 1
  }
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" TAP_LOG="$_MBR_LOG" merge_blocked_reason T-605)
  rm -f "$_MBR_LOG"
  [ -z "$got" ] || {
    echo "  TAP_LOG: got '$got'" >&2
    return 1
  }
}
_run "merge_blocked_reason: complex + auto + Smooth may merge (log from --log-file or TAP_LOG)" test_merge_blocked_reason_complex_auto_smooth_empty

test_merge_blocked_reason_complex_auto_not_smooth() {
  local got o
  for o in Rough Hard "" smooth "Smooth " "Smooth|x"; do
    _mbr_log auto "$o"
    got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
    [ "$got" = "$_MBR_COMPLEX" ] || {
      echo "  outcome '$o': got '$got'" >&2
      return 1
    }
  done
  # The WORST label decides: Smooth then Rough blocks, and so does Rough then
  # Smooth (a line appended to the log must not allow the merge).
  _mbr_log auto Smooth '2026-10-01T00:00:05Z|META|outcome-label|info|Rough'
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  [ "$got" = "$_MBR_COMPLEX" ] || return 1
  _mbr_log auto Rough '2026-10-01T00:00:05Z|META|outcome-label|info|Smooth'
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  rm -f "$_MBR_LOG"
  [ "$got" = "$_MBR_COMPLEX" ]
}
_run "merge_blocked_reason: complex + auto + Rough, Hard or no label blocks the merge" test_merge_blocked_reason_complex_auto_not_smooth

test_merge_blocked_reason_complex_no_log_blocks() {
  # An env value alone never skips the rule: no log, a missing file, a directory.
  local got tmp
  tmp=$(mktemp -d)
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" TAP_LOG="" merge_blocked_reason T-605)
  [ "$got" = "$_MBR_COMPLEX" ] || return 1
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$tmp/none.log" T-605)
  [ "$got" = "$_MBR_COMPLEX" ] || return 1
  # A directory at the log's name is a log that is there and cannot be
  # read: the environment-ticket block (environment-branches Q2) stops it
  # first, before the complexity rule.
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$tmp" T-605)
  rm -rf "$tmp"
  [ "$got" = "environment ticket (env=unreadable) requires human merge" ]
}
_run "merge_blocked_reason: complex + auto with no readable log blocks the merge" test_merge_blocked_reason_complex_no_log_blocks

test_merge_blocked_reason_complex_mode_not_auto() {
  local got
  # The log records no mode: effective mode is manual, the rule stands.
  _mbr_log "" Smooth
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  [ "$got" = "$_MBR_COMPLEX" ] || {
    echo "  no mode line: got '$got'" >&2
    return 1
  }
  # An unknown value in the log.
  _mbr_log AUTO Smooth
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  [ -n "$got" ] || {
    echo "  unknown log mode merged" >&2
    return 1
  }
  # An empty AUTONOMY (standalone review): the log alone is not enough.
  _mbr_log auto Smooth
  got=$(AUTONOMY="" MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  [ "$got" = "$_MBR_COMPLEX" ] || {
    echo "  empty AUTONOMY: got '$got'" >&2
    return 1
  }
  # semi-auto in the variable, auto in the log.
  got=$(AUTONOMY=semi-auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  rm -f "$_MBR_LOG"
  [ "$got" = "$_MBR_COMPLEX" ] || {
    echo "  semi-auto variable: got '$got'" >&2
    return 1
  }
}
_run "merge_blocked_reason: complex + Smooth with an empty, unknown or semi-auto mode blocks the merge" test_merge_blocked_reason_complex_mode_not_auto

test_merge_blocked_reason_forged_auto_line_does_not_loosen() {
  # The ticket runs in semi-auto (or manual); an agent appends an `auto` line
  # and the run is restarted with AUTONOMY=auto. The strictest line wins.
  local got
  _mbr_log semi-auto Smooth '2026-10-01T00:00:09Z|META|autonomy|info|auto'
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  [ "$got" = "$_MBR_COMPLEX" ] || {
    echo "  semi-auto + forged auto: got '$got'" >&2
    return 1
  }
  _mbr_log manual Smooth '2026-10-01T00:00:09Z|META|autonomy|info|auto'
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TICKET_DIR="" REPOS_ROOT="" merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  [ "$got" = "pipeline autonomy=manual requires human merge" ] || {
    echo "  manual + forged auto: got '$got'" >&2
    return 1
  }
  # The same log blocks a simple ticket too: the recorded mode is manual.
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=simple merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  rm -f "$_MBR_LOG"
  [ "$got" = "pipeline autonomy=manual requires human merge" ] || {
    echo "  simple, manual log: got '$got'" >&2
    return 1
  }
}
_run "merge_blocked_reason: a looser mode line in the log does not loosen the merge rule" test_merge_blocked_reason_forged_auto_line_does_not_loosen

test_merge_blocked_reason_simple_log_without_mode_unchanged() {
  # A log that records no mode leaves a simple ticket exactly as before.
  local a b
  _mbr_log "" Smooth
  a=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=simple merge_blocked_reason --log-file "$_MBR_LOG" T-603)
  b=$(AUTONOMY="" MERGE_POLICY="" COMPLEXITY=simple merge_blocked_reason --log-file "$_MBR_LOG" T-603)
  rm -f "$_MBR_LOG"
  [ -z "$a" ] && [ -z "$b" ]
}
_run "merge_blocked_reason: a simple ticket is unchanged by a log with no mode line" test_merge_blocked_reason_simple_log_without_mode_unchanged

test_merge_blocked_reason_merge_policy_beats_auto_smooth() {
  local got
  _mbr_log auto Smooth
  got=$(AUTONOMY=auto MERGE_POLICY=manual COMPLEXITY=complex merge_blocked_reason --log-file "$_MBR_LOG" T-605)
  rm -f "$_MBR_LOG"
  [ "$got" = "epic Branch Directive Merge Policy: manual requires human merge" ]
}
_run "merge_blocked_reason: an epic Merge Policy still blocks complex + auto + Smooth" test_merge_blocked_reason_merge_policy_beats_auto_smooth

test_merge_blocked_reason_unknown_complexity() {
  local got tmp
  tmp=$(mktemp -d)
  got=$(cd "$tmp" && AUTONOMY=auto MERGE_POLICY="" COMPLEXITY="" TICKET_DIR="" REPOS_ROOT="$tmp" merge_blocked_reason T-606)
  [ "$got" = "ticket complexity unknown requires human merge" ] || {
    echo "  got '$got'" >&2
    rm -rf "$tmp"
    return 1
  }
  # auto + Smooth does not help a ticket whose complexity cannot be read.
  _mbr_log auto Smooth
  got=$(cd "$tmp" && AUTONOMY=auto MERGE_POLICY="" COMPLEXITY="" TICKET_DIR="" REPOS_ROOT="$tmp" merge_blocked_reason --log-file "$_MBR_LOG" T-606)
  rm -rf "$tmp" "$_MBR_LOG"
  [ "$got" = "ticket complexity unknown requires human merge" ] || {
    echo "  auto + Smooth: got '$got'" >&2
    return 1
  }
}
_run "merge_blocked_reason: unknown complexity blocks the merge (#903)" test_merge_blocked_reason_unknown_complexity

test_merge_blocked_reason_reads_notes() {
  local tmp a b
  tmp=$(mktemp -d)
  mkdir -p "$tmp/T-607--x"
  printf '## Complexity\n**Score:** complex\n' >"$tmp/T-607--x/notes.md"
  a=$(cd "$tmp" && AUTONOMY=auto MERGE_POLICY="" COMPLEXITY="" TICKET_DIR="" REPOS_ROOT="$tmp" merge_blocked_reason T-607)
  printf '## Complexity\n**Score:** simple\n' >"$tmp/T-607--x/notes.md"
  # From another folder (not `/`: the assumption check refuses a working
  # folder it cannot search to two levels, and `/` has unreadable ones).
  mkdir -p "$tmp.elsewhere"
  b=$(cd "$tmp.elsewhere" && AUTONOMY=auto MERGE_POLICY="" COMPLEXITY="" TICKET_DIR="" REPOS_ROOT="$tmp" merge_blocked_reason T-607)
  rm -rf "$tmp" "$tmp.elsewhere"
  [ "$a" = "complex ticket (no merge policy) requires human merge" ] && [ -z "$b" ] || {
    echo "  got '$a' / '$b'" >&2
    return 1
  }
}
_run "merge_blocked_reason: complexity read from the ticket's notes.md (#903)" test_merge_blocked_reason_reads_notes

test_merge_blocked_reason_skip_complexity() {
  local got
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex TAP_LOG="" merge_blocked_reason --skip-complexity T-608)
  [ -z "$got" ] || {
    echo "  got '$got'" >&2
    return 1
  }
  # Flags in either order; the mode rule still reads the log.
  _mbr_log semi-auto Rough
  got=$(AUTONOMY=semi-auto MERGE_POLICY="" COMPLEXITY=complex merge_blocked_reason --skip-complexity --log-file "$_MBR_LOG" T-608)
  [ -z "$got" ] || {
    echo "  semi-auto: got '$got'" >&2
    return 1
  }
  _mbr_log manual Smooth
  got=$(AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex merge_blocked_reason --log-file "$_MBR_LOG" --skip-complexity T-608)
  rm -f "$_MBR_LOG"
  [ "$got" = "pipeline autonomy=manual requires human merge" ] || {
    echo "  manual log: got '$got'" >&2
    return 1
  }
}
_run "merge_blocked_reason: --skip-complexity leaves complexity to the caller" test_merge_blocked_reason_skip_complexity

test_merge_blocked_reason_standalone_resolves_policy() {
  # Standalone (no env file): MERGE_POLICY comes from the epic directive.
  local got
  got=$(
    unset AUTONOMY MERGE_POLICY
    resolve_merge_policy() { echo "on-all-children-done"; }
    merge_blocked_reason T-604
  )
  [ "$got" = "epic Branch Directive Merge Policy: on-all-children-done requires human merge" ] || {
    echo "  got '$got'" >&2
    return 1
  }
}
_run "merge_blocked_reason: standalone run resolves the epic Merge Policy" test_merge_blocked_reason_standalone_resolves_policy

# ── uat_decide_trigger emits nothing (tracker-flow-projection-cutover D5) ──
# pr-review-passed moved onto flow.sh's own emits declaration, fired after
# the verdict gate has allowed the transition — uat_decide_trigger is a
# pure decision helper now, resolving which destination applies and
# nothing else.

test_trigger_uat_policy_emits_nothing() {
  local ws
  ws=$(mktemp -d)
  FLEET_PIPELINE_LOG_DIR="$ws" uat_decide_trigger --policy per-ticket \
    --uat-url "https://uat.example.com" --ticket T-501 >/dev/null
  local no_files
  no_files=$(find "$ws" -name '*-outbox.jsonl' | wc -l)
  rm -rf "$ws"
  [ "$no_files" -eq 0 ]
}
_run "uat_decide_trigger: UAT policy with --ticket emits nothing" test_trigger_uat_policy_emits_nothing

test_trigger_epic_policy_emits_nothing() {
  local ws
  ws=$(mktemp -d)
  FLEET_PIPELINE_LOG_DIR="$ws" uat_decide_trigger --policy epic \
    --uat-url "https://uat.example.com" --ticket T-502 >/dev/null
  local no_files
  no_files=$(find "$ws" -name '*-outbox.jsonl' | wc -l)
  rm -rf "$ws"
  [ "$no_files" -eq 0 ]
}
_run "uat_decide_trigger: epic policy with --ticket emits nothing" test_trigger_epic_policy_emits_nothing

test_trigger_no_ticket_emits_nothing() {
  local ws
  ws=$(mktemp -d)
  FLEET_PIPELINE_LOG_DIR="$ws" uat_decide_trigger --policy per-ticket \
    --uat-url "https://uat.example.com" >/dev/null
  local no_files
  no_files=$(find "$ws" -name '*-outbox.jsonl' | wc -l)
  rm -rf "$ws"
  [ "$no_files" -eq 0 ]
}
_run "uat_decide_trigger: no --ticket means no outbox emission" test_trigger_no_ticket_emits_nothing

echo ""
echo "=== Epic manifest tests (tracker-local-facts-read-migration) ==="
echo ""

# manifest-read.sh is not sourced by the CI-safe guard block above (this
# suite predates it) — source it directly so ticket_manifest_exists/
# get_epic_manifest_field etc. are available for these tests, matching what
# branch-resolve.sh itself now sources.
source "$LIB_DIR/manifest-read.sh"
source "$LIB_DIR/manifest-write.sh"

test_manifest_branch_context() {
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-100" "epic/from-manifest" "epic" "manual" '[]' >/dev/null

  # NO_DIRECTIVE_PARENT's id is CRE-200, not CRE-100 — swap it so the
  # manifest lookup (keyed by parent id) actually hits.
  local swapped output
  swapped=$(echo "$NO_DIRECTIVE_PARENT" | sed 's/CRE-200/CRE-100/')
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-123" \
    --title "Fix auth bug" --parent-json "$swapped" 2>/dev/null) || {
    rm -rf "$tmp"
    return 1
  }
  rm -rf "$tmp"

  local parsed
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "epic-directive" ] || {
    echo "  expected BRANCH_SOURCE=epic-directive, got $BRANCH_SOURCE" >&2
    return 1
  }
  [ "$BASE_BRANCH" = "epic/from-manifest" ] || {
    echo "  expected BASE_BRANCH=epic/from-manifest, got $BASE_BRANCH" >&2
    return 1
  }
  [ "$UAT_POLICY" = "epic" ] || {
    echo "  expected UAT_POLICY=epic, got $UAT_POLICY" >&2
    return 1
  }
  [ "$MERGE_POLICY" = "manual" ] || {
    echo "  expected MERGE_POLICY=manual, got $MERGE_POLICY" >&2
    return 1
  }
  return 0
}
_run "resolve_branch_context: reads epic manifest when present, no description parse" test_manifest_branch_context

# tracker-planner-and-fallback-cutover (3.5): _epic_branch_directive no
# longer parses a live description at all — a missing epic manifest is a
# reported condition (default branch, per-ticket UAT, empty merge policy),
# never a fallback to VALID_DIRECTIVE_PARENT's inline description. Replaces
# the deleted "falls back to live description parse" test, which asserted
# exactly the behavior this change removes.
test_manifest_missing_reports_default_no_live_parse() {
  local tmp
  tmp=$(mktemp -d)
  # No manifest written — REPOS_ROOT is set but epic_manifest_exists misses.
  local output
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-123" \
    --title "Fix auth bug" --parent-json "$VALID_DIRECTIVE_PARENT" 2>/dev/null)
  rm -rf "$tmp"

  local parsed
  parsed=$(echo "$output" | _parse_result)
  eval "$parsed"

  [ "$BRANCH_SOURCE" = "default" ] || {
    echo "  expected BRANCH_SOURCE=default (no manifest, no live parse), got $BRANCH_SOURCE" >&2
    return 1
  }
  [ "$UAT_POLICY" = "per-ticket" ] || {
    echo "  expected UAT_POLICY=per-ticket, got $UAT_POLICY" >&2
    return 1
  }
  [ -z "${MERGE_POLICY:-}" ] || {
    echo "  expected empty MERGE_POLICY, got $MERGE_POLICY" >&2
    return 1
  }
  return 0
}
_run "resolve_branch_context: missing epic manifest reports default, no live parse" test_manifest_missing_reports_default_no_live_parse

test_manifest_resolve_uat_policy_zero_fetch() {
  local tmp
  tmp=$(mktemp -d)
  REPOS_ROOT="$tmp" write_ticket_manifest "CRE-500" "CRE-100" "bug" '[]' >/dev/null
  REPOS_ROOT="$tmp" write_epic_manifest "CRE-100" "epic/x" "epic" "manual" '[]' >/dev/null

  # get_issue must NOT be called on this path — override it to fail loudly
  # if it is, proving resolve_uat_policy took the zero-fetch manifest path.
  get_issue() {
    echo "get_issue: should not be called on the zero-fetch manifest path" >&2
    return 1
  }

  local result
  result=$(REPOS_ROOT="$tmp" resolve_uat_policy "CRE-500" 2>/dev/null)
  rm -rf "$tmp"
  unset -f get_issue
  [ "$result" = "epic" ]
}
_run "resolve_uat_policy: zero-fetch when both ticket and epic manifests exist" test_manifest_resolve_uat_policy_zero_fetch

# ── Planner layout (GitHub #524) ────────────────────────────────────────────
# ticket-planner's EpicGen writes the epic manifest under the epic's
# IDENTIFIER (initiatives/<EPIC>/epic/manifest.json) and lists each child in
# its children[]; TicketGen files children under initiatives/INIT-<n>/, and
# get_issue's .parent.id is the tracker UUID. None of those three ids is the
# epic manifest's directory name except the identifier, so every lookup that
# keyed on .parent.id or the ticket's `initiative` field missed.

_PL_UUID="0b49b633-0000-4000-8000-000000000001"

_pl_seed() {
  local root="$1"
  REPOS_ROOT="$root" write_ticket_manifest "CRE-501" "INIT-1700000000-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$root" write_epic_manifest "CRE-500" "epic/planner-layout" "epic" "manual" '["CRE-501"]' >/dev/null
}

test_planner_layout_parent_identifier() {
  local tmp
  tmp=$(mktemp -d)
  _pl_seed "$tmp"
  local parent="{\"id\":\"$_PL_UUID\",\"identifier\":\"CRE-500\",\"description\":\"## Branch Directive\"}"
  local output
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-501" \
    --title "Planner child" --parent-json "$parent" 2>/dev/null)
  rm -rf "$tmp"
  eval "$(echo "$output" | _parse_result)"
  [ "$BRANCH_SOURCE" = "epic-directive" ] || {
    echo "  expected epic-directive, got $BRANCH_SOURCE" >&2
    return 1
  }
  [ "$BASE_BRANCH" = "epic/planner-layout" ] && [ "$MERGE_POLICY" = "manual" ] &&
    [ "$UAT_POLICY" = "epic" ] && [ "$EPIC_ID" = "CRE-500" ]
}
_run "resolve_branch_context: planner epic found via parent identifier, not UUID (#524)" test_planner_layout_parent_identifier

test_planner_layout_uuid_only_children_scan() {
  local tmp
  tmp=$(mktemp -d)
  _pl_seed "$tmp"
  local output
  output=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-501" \
    --title "Planner child" --parent-json "{\"id\":\"$_PL_UUID\",\"description\":\"\"}" 2>/dev/null)
  rm -rf "$tmp"
  eval "$(echo "$output" | _parse_result)"
  [ "$BRANCH_SOURCE" = "epic-directive" ] && [ "$MERGE_POLICY" = "manual" ] && [ "$EPIC_ID" = "CRE-500" ]
}
_run "resolve_branch_context: UUID-only parent resolves via epic children[] (#524)" test_planner_layout_uuid_only_children_scan

test_planner_layout_merge_policy_standalone() {
  local tmp
  tmp=$(mktemp -d)
  _pl_seed "$tmp"
  get_issue() { return 1; }
  local merge uat
  merge=$(REPOS_ROOT="$tmp" resolve_merge_policy "CRE-501" 2>/dev/null)
  uat=$(REPOS_ROOT="$tmp" resolve_uat_policy "CRE-501" 2>/dev/null)
  rm -rf "$tmp"
  [ "$merge" = "manual" ] || {
    echo "  expected merge policy manual, got '$merge'" >&2
    return 1
  }
  [ "$uat" = "epic" ] || {
    echo "  expected uat policy epic, got '$uat'" >&2
    return 1
  }
}
_run "resolve_merge_policy/resolve_uat_policy: INIT-<n> child maps to its epic (#524)" test_planner_layout_merge_policy_standalone

test_planner_layout_warns_on_unresolved_directive() {
  local tmp err
  tmp=$(mktemp -d)
  err=$(REPOS_ROOT="$tmp" resolve_branch_context "CRE-777" --title "Orphan" \
    --parent-json "{\"id\":\"$_PL_UUID\",\"identifier\":\"CRE-776\",\"description\":\"## Branch Directive\\n**Branch:** epic/x\"}" 2>&1 >/dev/null)
  rm -rf "$tmp"
  grep -q "WARN" <<<"$err" || {
    echo "  expected a WARN on stderr, got '$err'" >&2
    return 1
  }
}
_run "resolve_branch_context: WARN when parent has a directive but no epic manifest (#524)" test_planner_layout_warns_on_unresolved_directive

# ── complex merge: the worst recorded outcome label decides ────────────────
# An agent can append to the log, so a trailing Smooth must not hide an
# earlier Rough or Hard (merge_outcome_all_smooth).
_mos_log() {
  local log="$1" label
  shift
  echo "2026-10-01T00:00:00Z|META|autonomy|info|auto" >"$log"
  for label in "$@"; do
    echo "2026-10-01T00:00:01Z|META|outcome-label|info|$label" >>"$log"
  done
}

test_complex_merge_judges_every_outcome_label() {
  declare -f autonomy_effective >/dev/null 2>&1 || source "$LIB_DIR/autonomy.sh"
  local tmp ok=1 log
  tmp=$(mktemp -d)
  log="$tmp/TEST-7-pipeline.log"
  _mos_log "$log" Smooth
  merge_complex_allowed auto "$log" || ok=0
  _mos_log "$log" Smooth Smooth
  merge_complex_allowed auto "$log" || ok=0
  _mos_log "$log" Rough Smooth
  ! merge_complex_allowed auto "$log" || ok=0
  [ "$(merge_outcome_label "$log")" = "Smooth" ] || ok=0
  _mos_log "$log" Hard Smooth
  ! merge_complex_allowed auto "$log" || ok=0
  _mos_log "$log" Smooth Rough
  ! merge_complex_allowed auto "$log" || ok=0
  _mos_log "$log" Smoothish Smooth
  ! merge_complex_allowed auto "$log" || ok=0
  _mos_log "$log" "" Smooth
  ! merge_complex_allowed auto "$log" || ok=0
  _mos_log "$log" "Smooth|x" Smooth
  ! merge_complex_allowed auto "$log" || ok=0
  _mos_log "$log"
  ! merge_complex_allowed auto "$log" || ok=0
  ! merge_outcome_all_smooth "$log" || ok=0
  ! merge_outcome_all_smooth "$tmp/missing.log" || ok=0
  ! merge_outcome_all_smooth "" || ok=0
  rm -rf "$tmp"
  [ "$ok" = 1 ]
}
_run "merge_complex_allowed: any Rough, Hard or unknown outcome label blocks, also before a later Smooth" test_complex_merge_judges_every_outcome_label

echo ""
echo "=== Results: $((PASS + FAIL)) tests, $PASS passed, $FAIL failed ==="

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
