#!/usr/bin/env bash
# test-shared-copies.sh — files that ship as byte-identical copies in several
# plugins are still identical.
#
# A plugin cannot source another plugin's files at session start, and all of
# them write into one ~/.claude/skills/lib, so five files are shipped as copies:
#
#   lib/lib-sync-check.sh     ticket-auto-pipeline, fleet-controller, ticket-planner
#   lib/plugin-root.sh        ticket-auto-pipeline, fleet-controller, ticket-planner
#   lib/worker-zone.sh        ticket-auto-pipeline, fleet-controller
#   lib/env-branches.sh       ticket-auto-pipeline, ticket-planner
#   hooks/sync-contract.sh    ticket-auto-pipeline, fleet-controller, ticket-planner, grill-me
#
# The first copy of each line below is the one to edit; then copy it over the
# others (`cp -p`). This test fails and names the files when one differs.
#
# Run: bash scripts/tests/test-shared-copies.sh [--root DIR]

set -eo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ "${1:-}" = "--root" ] && [ -n "${2:-}" ]; then ROOT="$2"; fi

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

# <relative path> <plugin that holds the copy to edit> <other plugin>...
check_copies() {
  local rel="$1" first="$2" plugin
  shift 2
  if [ ! -f "$ROOT/$first/$rel" ]; then
    fail "$first/$rel" "missing"
    return 0
  fi
  for plugin in "$@"; do
    if [ ! -f "$ROOT/$plugin/$rel" ]; then
      fail "$plugin/$rel" "missing (copy $first/$rel)"
    elif cmp -s "$ROOT/$first/$rel" "$ROOT/$plugin/$rel"; then
      pass "$plugin/$rel equals $first/$rel"
    else
      fail "$plugin/$rel" "differs from $first/$rel — copy it over: cp -p $first/$rel $plugin/$rel"
    fi
  done
  return 0
}

echo "shared copies"
check_copies lib/lib-sync-check.sh ticket-auto-pipeline fleet-controller ticket-planner
check_copies lib/plugin-root.sh ticket-auto-pipeline fleet-controller ticket-planner
check_copies lib/worker-zone.sh ticket-auto-pipeline fleet-controller
check_copies lib/env-branches.sh ticket-auto-pipeline ticket-planner
check_copies hooks/sync-contract.sh ticket-auto-pipeline fleet-controller ticket-planner grill-me

# grill-me has no entry script, so it ships no lib-sync-check.sh: the other
# plugins' callers cover it.
if [ ! -e "$ROOT/grill-me/lib/lib-sync-check.sh" ]; then
  pass "grill-me ships no lib-sync-check.sh"
else
  fail "grill-me/lib/lib-sync-check.sh" "grill-me must not ship a copy"
fi

# The check's hook table names a file that exists in each plugin.
while read -r plugin hook; do
  if [ -f "$ROOT/$plugin/$hook" ] && [ -x "$ROOT/$plugin/$hook" ]; then
    pass "$plugin/$hook exists and is executable"
  else
    fail "$plugin/$hook" "missing or not executable"
  fi
  if grep -q "$plugin) echo $hook ;;" "$ROOT/ticket-auto-pipeline/lib/lib-sync-check.sh"; then
    pass "lib-sync-check.sh names $plugin's hook"
  else
    fail "lib-sync-check.sh hook table" "no line '$plugin) echo $hook ;;'"
  fi
  # The check runs a hook only when it follows the sync contract.
  if grep -q 'sync_contract_finish' "$ROOT/$plugin/$hook"; then
    pass "$plugin/$hook writes a stamp"
  else
    fail "$plugin/$hook" "does not call sync_contract_finish"
  fi
done <<'TABLE'
ticket-auto-pipeline hooks/lib-sync.sh
fleet-controller hooks/lib-sync.sh
ticket-planner hooks/planner-lib-sync.sh
grill-me hooks/lib-sync.sh
TABLE

# The test itself: a changed copy is caught and named.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
if [ "${SHARED_COPIES_SELF_TEST:-}" != "1" ]; then
  for plugin in ticket-auto-pipeline fleet-controller ticket-planner grill-me; do
    mkdir -p "$TMP/$plugin/lib" "$TMP/$plugin/hooks"
    cp -p "$ROOT/$plugin/hooks/"*.sh "$TMP/$plugin/hooks/"
    for f in lib-sync-check.sh plugin-root.sh env-branches.sh; do
      if [ -f "$ROOT/$plugin/lib/$f" ]; then cp -p "$ROOT/$plugin/lib/$f" "$TMP/$plugin/lib/"; fi
    done
  done
  echo "# edited" >>"$TMP/ticket-planner/lib/lib-sync-check.sh"
  rc=0
  out=$(SHARED_COPIES_SELF_TEST=1 bash "${BASH_SOURCE[0]}" --root "$TMP" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] && grep -q 'FAIL ticket-planner/lib/lib-sync-check.sh: differs from ticket-auto-pipeline/lib/lib-sync-check.sh' <<<"$out"; then
    pass "an edited copy fails the test and is named"
  else
    fail "an edited copy fails the test and is named" "rc=$rc"
  fi
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
