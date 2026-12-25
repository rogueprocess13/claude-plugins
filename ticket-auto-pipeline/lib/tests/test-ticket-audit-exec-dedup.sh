#!/usr/bin/env bash
# test-ticket-audit-exec-dedup.sh — unit tests for dedup guard integration.
# Tests: guard exit 0 → skip, guard exit 1 → proceed, double-invocation after crash.
# Mocks audit-comment-guard.sh behavior via a test double.
# Requires: bash, jq, ticket-audit-exec.sh (sourced)
# Usage: bash test-ticket-audit-exec-dedup.sh [test_name_filter]
set -eo pipefail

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

# ── Global test state (set by setup, read by tests) ───────────────────────────

_TEST_TMPDIR=""
_TEST_GUARD_RESPONSE=""
_TEST_GUARD_LOG=""

# ── Setup helpers ──────────────────────────────────────────────────────────────

# setup_mock_env — creates temp dir, mock guard, sources lib.
# Sets _TEST_TMPDIR, _TEST_GUARD_RESPONSE, _TEST_GUARD_LOG as globals.
# Must NOT be called via $(...) — sets globals, not stdout.
setup_mock_env() {
  _TEST_TMPDIR=$(mktemp -d)
  mkdir -p "$_TEST_TMPDIR/recommendations" "$_TEST_TMPDIR/archive" "$_TEST_TMPDIR/lib"
  export AUDIT_DIR="$_TEST_TMPDIR"

  # Create a mock audit-comment-guard.sh that we control
  cat >"$_TEST_TMPDIR/lib/audit-comment-guard.sh" <<'MOCK'
#!/usr/bin/env bash
resp_file="${_TEST_GUARD_RESPONSE:-/tmp/guard-response}"
if [ -f "$resp_file" ]; then
  resp=$(cat "$resp_file")
  case "$resp" in
    found*) exit 0 ;;
    error*) exit 2 ;;
    *) exit 1 ;;
  esac
fi
exit 1
MOCK
  chmod +x "$_TEST_TMPDIR/lib/audit-comment-guard.sh"
  _TEST_GUARD_LOG="$_TEST_TMPDIR/guard.log"
  _TEST_GUARD_RESPONSE="$_TEST_TMPDIR/guard-response"
  export _TEST_GUARD_RESPONSE _TEST_GUARD_LOG
}

# setup_test_recfile <tmpdir>
# Creates a test recommendation file in tmpdir/recommendations/.
# Echoes the file path (safe for $(...) capture).
setup_test_recfile() {
  local tmpdir="$1"
  local recfile="$tmpdir/recommendations/test-dedup-$(date +%s).md"
  cat >"$recfile" <<'EOF'
# Audit Recommendations: dedup-test
Source: dedup-test-source
Generated: 2026-06-07T12:00:00Z
Phase: needs-info

## Audit Summary
Dedup test.

## Goal Context
**Milestone:** Test

## Ticket Inventory
| ID | Title | State |
|---|---|---|
| WIL-1 | Test | Todo |

## Needs Info
- [ ] WIL-1 — needs-info: missing repro steps
- [ ] WIL-2 — needs-info: scope unclear

## Structural
- [ ] WIL-10 — merge candidate: duplicate of WIL-11
- [ ] WIL-12 — split candidate: too large
EOF
  echo "$recfile"
}

# cleanup — removes temp dir if set
cleanup() {
  if [ -n "${_TEST_TMPDIR:-}" ] && [ -d "$_TEST_TMPDIR" ]; then
    rm -rf "$_TEST_TMPDIR"
  fi
}

# Source the real lib (functions don't depend on AUDIT_DIR for mark/done/failed)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_LIB="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$PLUGIN_LIB/ticket-audit-exec.sh"

# ── Dedup guard: existing comment found (exit 0) ──────────────────────────────

test_guard_exit_0_item_marked_done() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  # Set guard to return "found" (exit 0)
  echo "found" >"$_TEST_GUARD_RESPONSE"

  # Simulate: guard exits 0 → should mark item [x], skip delegation
  GUARD_SOURCE="dedup-test-source:WIL-1:needs-info"
  if bash "$_TEST_TMPDIR/lib/audit-comment-guard.sh" "WIL-1" "$GUARD_SOURCE"; then
    mark_item_done "$recfile" "WIL-1"
  fi

  # Verify WIL-1 is now [x]
  if grep -q "\- \[x\] WIL-1 " "$recfile"; then
    cleanup
    return 0
  else
    echo "WIL-1 should be [x] after dedup match"
    cleanup
    return 1
  fi
}

test_guard_exit_0_skips_delegation() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  # Set guard to "found" (exit 0) for WIL-2
  echo "found" >"$_TEST_GUARD_RESPONSE"

  GUARD_SOURCE="dedup-test-source:WIL-2:needs-info"
  if bash "$_TEST_TMPDIR/lib/audit-comment-guard.sh" "WIL-2" "$GUARD_SOURCE"; then
    mark_item_done "$recfile" "WIL-2"
    # In real flow, delegation would be skipped here
  fi

  # WIL-2 should be [x], WIL-1 should still be [ ]
  if grep -q "\- \[x\] WIL-2 " "$recfile" && grep -q "\- \[ \] WIL-1 " "$recfile"; then
    cleanup
    return 0
  else
    echo "WIL-2 should be [x], WIL-1 should still be [ ]"
    cleanup
    return 1
  fi
}

# ── Dedup guard: no existing comment (exit 1) ──────────────────────────────────

test_guard_exit_1_proceeds() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  # No response file → guard exits 1
  rm -f "$_TEST_GUARD_RESPONSE"

  GUARD_SOURCE="dedup-test-source:WIL-1:needs-info"
  if ! bash "$_TEST_TMPDIR/lib/audit-comment-guard.sh" "WIL-1" "$GUARD_SOURCE"; then
    # Guard didn't find existing → proceed with delegation
    write_ahead_mark "$recfile" "WIL-1"
    # (in real flow, ticket-critique would be called here)
    # Simulate success:
    mark_item_done "$recfile" "WIL-1"
  fi

  # WIL-1 should be [x]
  if grep -q "\- \[x\] WIL-1 " "$recfile"; then
    cleanup
    return 0
  else
    echo "WIL-1 should be [x] after processing"
    cleanup
    return 1
  fi
}

# ── Double invocation after crash (resume dedup) ──────────────────────────────

test_crash_resume_deduplicates() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  # Simulate first invocation: guard says not found → post comment → crash before marking [x]
  rm -f "$_TEST_GUARD_RESPONSE"
  GUARD_SOURCE="dedup-test-source:WIL-10:structural"
  if ! bash "$_TEST_TMPDIR/lib/audit-comment-guard.sh" "WIL-10" "$GUARD_SOURCE"; then
    write_ahead_mark "$recfile" "WIL-10"
    # Comment posted successfully (simulated)
    # CRASH happens here — before mark_item_done
  fi

  # Verify WIL-10 is [>] (crashed in-progress)
  if ! grep -q "\- \[>\] WIL-10 " "$recfile"; then
    echo "WIL-10 should be [>] after crash"
    cleanup
    return 1
  fi

  # Second invocation: guard now finds the comment posted before crash
  echo "found" >"$_TEST_GUARD_RESPONSE"

  # parse_checklist sees [>] as resumed (treated as pending)
  local checklist
  checklist=$(parse_checklist "$recfile")
  local state10
  state10=$(echo "$checklist" | jq -r '.structural_items[] | select(.ticket_id == "WIL-10") | .state')
  if [ "$state10" != "resumed" ]; then
    echo "WIL-10 should be resumed, got $state10"
    cleanup
    return 1
  fi

  # Re-process: guard matches → mark [x], no second comment
  if bash "$_TEST_TMPDIR/lib/audit-comment-guard.sh" "WIL-10" "$GUARD_SOURCE"; then
    mark_item_done "$recfile" "WIL-10"
  fi

  # WIL-10 should now be [x]
  if grep -q "\- \[x\] WIL-10 " "$recfile"; then
    cleanup
    return 0
  else
    echo "WIL-10 should be [x] after dedup"
    cleanup
    return 1
  fi
}

test_double_invocation_no_double_comment() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  # First run: no existing comment → post → mark [x]
  rm -f "$_TEST_GUARD_RESPONSE"
  GUARD_SOURCE="dedup-test-source:WIL-12:structural"
  if ! bash "$_TEST_TMPDIR/lib/audit-comment-guard.sh" "WIL-12" "$GUARD_SOURCE"; then
    write_ahead_mark "$recfile" "WIL-12"
    # Comment posted
    mark_item_done "$recfile" "WIL-12"
  fi

  # Second run: re-parse — WIL-12 is now [x] (complete), should be skipped
  local checklist
  checklist=$(parse_checklist "$recfile")
  local state12
  state12=$(echo "$checklist" | jq -r '.structural_items[] | select(.ticket_id == "WIL-12") | .state')
  if [ "$state12" != "complete" ]; then
    echo "WIL-12 should be complete, got $state12"
    cleanup
    return 1
  fi

  # Verify only one WIL-12 line exists (not double-marked)
  local count
  count=$(grep -c "WIL-12" "$recfile" || true)
  if [ "$count" -ne 1 ]; then
    echo "WIL-12 should appear exactly once, got $count"
    cleanup
    return 1
  fi

  cleanup
  return 0
}

# ── Multi-ticket extraction tests ──────────────────────────────────────────────

test_multi_ticket_extraction_merge_candidate() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  # Parse the test file — WIL-10 is "merge candidate: duplicate of WIL-11"
  local checklist
  checklist=$(parse_checklist "$recfile")
  local all_tids10
  all_tids10=$(echo "$checklist" | jq -r '.structural_items[] | select(.ticket_id == "WIL-10") | .all_ticket_ids')

  # Should include BOTH WIL-10 and WIL-11
  if grep -q "WIL-10" <<<"$all_tids10" && grep -q "WIL-11" <<<"$all_tids10"; then
    cleanup
    return 0
  else
    echo "expected all_ticket_ids to contain WIL-10 and WIL-11, got: $all_tids10"
    cleanup
    return 1
  fi
}

test_detail_clean_strips_finding_type_prefix() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  local checklist
  checklist=$(parse_checklist "$recfile")

  # WIL-1 detail: "needs-info: missing repro steps" → detail_clean: "missing repro steps"
  local detail_clean_1
  detail_clean_1=$(echo "$checklist" | jq -r '.needs_info_items[] | select(.ticket_id == "WIL-1") | .detail_clean')
  if [ "$detail_clean_1" = "missing repro steps" ]; then
    cleanup
    return 0
  else
    echo "expected 'missing repro steps', got '$detail_clean_1'"
    cleanup
    return 1
  fi
}

test_comment_body_no_redundancy() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  local checklist
  checklist=$(parse_checklist "$recfile")

  # WIL-10: "merge candidate: duplicate of WIL-11 (Jaccard: 88%)"
  local detail
  detail=$(echo "$checklist" | jq -r '.structural_items[] | select(.ticket_id == "WIL-10") | .detail')
  local detail_clean
  detail_clean=$(echo "$checklist" | jq -r '.structural_items[] | select(.ticket_id == "WIL-10") | .detail_clean')

  # detail_clean should NOT contain the finding type prefix from detail
  if grep -q "^merge candidate: " <<<"$detail" && grep -qv "^merge candidate: " <<<"$detail_clean"; then
    cleanup
    return 0
  else
    echo "detail_clean should strip 'merge candidate: ' prefix"
    cleanup
    return 1
  fi
}

test_single_ticket_has_only_itself_in_all_tids() {
  setup_mock_env
  local recfile
  recfile=$(setup_test_recfile "$_TEST_TMPDIR")

  local checklist
  checklist=$(parse_checklist "$recfile")

  # WIL-1 is a simple needs-info item, not a merge/duplicate
  local all_tids1
  all_tids1=$(echo "$checklist" | jq -r '.needs_info_items[] | select(.ticket_id == "WIL-1") | .all_ticket_ids')

  # Should be exactly "WIL-1" (or contain only WIL-1)
  if [ "$all_tids1" = "WIL-1" ]; then
    cleanup
    return 0
  else
    echo "expected 'WIL-1', got '$all_tids1'"
    cleanup
    return 1
  fi
}

# ── One ticket id in both sections ────────────────────────────────────────────

# setup_two_section_recfile <tmpdir> — the same ticket under Needs Info and
# under Structural and Drift. Echoes the file path.
setup_two_section_recfile() {
  local recfile="$1/recommendations/test-two-sections.md"
  cat >"$recfile" <<'EOF'
# Audit Recommendations: two-sections
Source: two-src
Generated: 2026-06-07T12:00:00Z
Phase: needs-info

## Needs Info
- [ ] WIL-78 — needs-info: missing repro steps
- [ ] WIL-79 — needs-info: scope unclear

## Structural
- [ ] WIL-78 — split candidate: too large

## Drift
- [ ] WIL-79 — drift: references payment flow
EOF
  echo "$recfile"
}

_tae_cli_real() { bash "$PLUGIN_LIB/ticket-audit-exec.sh" "$@" </dev/null; }

test_done_in_needs_info_phase_keeps_structural_item() {
  setup_mock_env
  local recfile out
  recfile=$(setup_two_section_recfile "$_TEST_TMPDIR")

  _tae_cli_real done "$recfile" WIL-78 >/dev/null
  out=$(_tae_cli_real run --file "$recfile")
  cleanup
  [ "$(grep -c '^ITEM=structural|pending|WIL-78|' <<<"$out")" = 1 ] || {
    echo "structural WIL-78 must still be pending: $out"
    return 1
  }
  ! grep -q '^ITEM=needs-info|[a-z]*|WIL-78|' <<<"$out" || return 1
  grep -qx 'PENDING_NEEDS_INFO=1' <<<"$out" && grep -qx 'PENDING_STRUCTURAL=2' <<<"$out"
}

test_done_in_structural_phase_keeps_needs_info_item() {
  setup_mock_env
  local recfile
  recfile=$(setup_two_section_recfile "$_TEST_TMPDIR")

  # A needs-info item left failed by run 1 must not turn [x] in run 2.
  sed -i 's/^- \[ \] WIL-79 — needs-info/- [!] WIL-79 — needs-info/' "$recfile"
  _tae_cli_real advance "$recfile" needs-info-done >/dev/null
  _tae_cli_real done "$recfile" WIL-79 >/dev/null
  local ok=0
  grep -q '^- \[!\] WIL-79 — needs-info' "$recfile" && grep -q '^- \[x\] WIL-79 — drift' "$recfile" &&
    grep -q '^- \[ \] WIL-78 — split' "$recfile" || ok=1
  [ "$ok" = 0 ] || cat "$recfile"
  cleanup
  return "$ok"
}

test_start_marks_only_its_own_section() {
  setup_mock_env
  local recfile ok=0 lib out
  recfile=$(setup_two_section_recfile "$_TEST_TMPDIR")
  # A lib copy with the guard stub, as the CLI calls the guard beside itself.
  lib="$_TEST_TMPDIR/libcopy"
  mkdir -p "$lib"
  cp "$PLUGIN_LIB/ticket-audit-exec.sh" "$PLUGIN_LIB/config.sh" "$_TEST_TMPDIR/lib/audit-comment-guard.sh" "$lib/"

  out=$(bash "$lib/ticket-audit-exec.sh" start "$recfile" WIL-78 two-src structural </dev/null | tail -1)
  [ "$out" = PROCEED ] && grep -q '^- \[>\] WIL-78 — split' "$recfile" &&
    grep -q '^- \[ \] WIL-78 — needs-info' "$recfile" || ok=1
  # Dedup hit for the needs-info item: only that item is marked done.
  echo "found" >"$_TEST_GUARD_RESPONSE"
  out=$(bash "$lib/ticket-audit-exec.sh" start "$recfile" WIL-78 two-src needs-info </dev/null | tail -1)
  [ "$out" = DEDUP ] && grep -q '^- \[x\] WIL-78 — needs-info' "$recfile" &&
    grep -q '^- \[>\] WIL-78 — split' "$recfile" || ok=1
  [ "$ok" = 0 ] || cat "$recfile"
  cleanup
  return "$ok"
}

# ── Two structural items of one ticket in one section ─────────────────────────

test_two_structural_items_of_one_ticket_each_get_a_marker() {
  setup_mock_env
  local recfile="$_TEST_TMPDIR/recommendations/two-items.md" lib="$_TEST_TMPDIR/libcopy" out k1 k2 ok=0 rc=0
  printf '%s\n' '# Audit Recommendations: two-items' 'Source: two-src' 'Phase: needs-info-done' '' \
    '## Structural' \
    '- [ ] WIL-78 — split candidate: too large' \
    '- [ ] WIL-78 — merge candidate: duplicate of WIL-79' \
    '- [ ] WIL-80 — split candidate: too large' >"$recfile"
  mkdir -p "$lib"
  cp "$PLUGIN_LIB/ticket-audit-exec.sh" "$PLUGIN_LIB/config.sh" "$lib/"
  # Guard stub: logs each marker, "found" for a marker listed in posted.txt.
  printf '#!/usr/bin/env bash\necho "$2" >>"%s/markers.log"\ngrep -qxF -- "$2" "%s/posted.txt" 2>/dev/null\n' \
    "$_TEST_TMPDIR" "$_TEST_TMPDIR" >"$lib/audit-comment-guard.sh"
  _t() { bash "$lib/ticket-audit-exec.sh" "$@" </dev/null; }

  out=$(_t run --file "$recfile")
  k1=$(sed -n 's/^ITEM=structural|pending|WIL-78|split candidate.*|//p' <<<"$out")
  k2=$(sed -n 's/^ITEM=structural|pending|WIL-78|merge candidate.*|//p' <<<"$out")
  [[ "$k1" =~ ^[0-9a-f]{8}$ ]] && [[ "$k2" =~ ^[0-9a-f]{8}$ ]] && [ "$k1" != "$k2" ] || {
    echo "run must print one key per item: '$k1' '$k2'"
    cleanup
    return 1
  }
  # First item: its own line only, its own marker.
  [ "$(_t start "$recfile" WIL-78 two-src structural "$k1" | tail -1)" = PROCEED ] || ok=1
  grep -qx -- '- \[>\] WIL-78 — split candidate: too large' "$recfile" &&
    grep -qx -- '- \[ \] WIL-78 — merge candidate: duplicate of WIL-79' "$recfile" || ok=1
  [ "$(tail -1 "$_TEST_TMPDIR/markers.log")" = "two-src:WIL-78:structural:$k1" ] || ok=1
  echo "two-src:WIL-78:structural:$k1" >>"$_TEST_TMPDIR/posted.txt"
  _t done "$recfile" WIL-78 "$k1" >/dev/null
  grep -qx -- '- \[x\] WIL-78 — split candidate: too large' "$recfile" &&
    grep -qx -- '- \[ \] WIL-78 — merge candidate: duplicate of WIL-79' "$recfile" || ok=1
  # Second item: the first item's comment is not its comment.
  [ "$(_t start "$recfile" WIL-78 two-src structural "$k2" | tail -1)" = PROCEED ] || ok=1
  _t failed "$recfile" WIL-78 "$k2" >/dev/null
  grep -qx -- '- \[x\] WIL-78 — split candidate: too large' "$recfile" &&
    grep -qx -- '- \[!\] WIL-78 — merge candidate: duplicate of WIL-79' "$recfile" || ok=1
  # A resumed first item still finds its own comment.
  sed -i 's/^- \[x\] WIL-78 — split/- [>] WIL-78 — split/' "$recfile"
  [ "$(_t start "$recfile" WIL-78 two-src structural "$k1" | tail -1)" = DEDUP ] || ok=1
  grep -qx -- '- \[x\] WIL-78 — split candidate: too large' "$recfile" &&
    grep -qx -- '- \[!\] WIL-78 — merge candidate: duplicate of WIL-79' "$recfile" || ok=1
  # A key that names no item of the ticket, or is not a key, is refused.
  _t start "$recfile" WIL-80 two-src structural "$k2" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] && grep -qx -- '- \[ \] WIL-80 — split candidate: too large' "$recfile" || ok=1
  rc=0
  _t done "$recfile" WIL-80 'zz' >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] && grep -qx -- '- \[ \] WIL-80 — split candidate: too large' "$recfile" || ok=1
  # No key: as before, every item of the ticket in the section.
  _t done "$recfile" WIL-80 >/dev/null
  grep -qx -- '- \[x\] WIL-80 — split candidate: too large' "$recfile" || ok=1
  [ "$ok" = 0 ] || {
    cat "$recfile"
    cat "$_TEST_TMPDIR/markers.log"
  }
  cleanup
  return "$ok"
}

# ── dispatch ──────────────────────────────────────────────────────────────────

FILTER="${1:-}"

for fn in \
  test_guard_exit_0_item_marked_done \
  test_guard_exit_0_skips_delegation \
  test_guard_exit_1_proceeds \
  test_crash_resume_deduplicates \
  test_double_invocation_no_double_comment \
  test_multi_ticket_extraction_merge_candidate \
  test_detail_clean_strips_finding_type_prefix \
  test_comment_body_no_redundancy \
  test_single_ticket_has_only_itself_in_all_tids \
  test_done_in_needs_info_phase_keeps_structural_item \
  test_done_in_structural_phase_keeps_needs_info_item \
  test_start_marks_only_its_own_section \
  test_two_structural_items_of_one_ticket_each_get_a_marker; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
