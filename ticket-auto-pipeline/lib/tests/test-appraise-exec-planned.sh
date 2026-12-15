#!/usr/bin/env bash
# test-appraise-exec-planned.sh — unit tests for lib/appraise-exec-planned.sh
# Usage: bash test-appraise-exec-planned.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── CI-safe declare guards ───────────────────────────────────────────────────
if ! declare -f get_issue >/dev/null 2>&1; then
  get_issue() { echo '{"description":"","labels":{"nodes":[]}}'; }
fi
if ! declare -f _plog >/dev/null 2>&1; then
  _plog() { :; }
fi

# Own scratch root: never an inherited REPOS_ROOT (this test rm -rf's its
# .ticket-auto) and never a fixed path a parallel test also writes.
REPOS_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-repos-root.XXXXXX")
export REPOS_ROOT
trap 'rm -rf "$REPOS_ROOT"' EXIT

source "$LIB_DIR/planned-ticket-check.sh"
source "$LIB_DIR/planner-artifacts.sh"
source "$LIB_DIR/appraise-exec-planned.sh"

PASS=0
FAIL=0

# _run_in_dir <work-dir> <func> <args...>
# Runs a function inside a temp directory, capturing its exit code.
# Works around set -e by using set +e inside the subshell.
_run_in_dir() {
  local dir="$1" func="$2"
  shift 2
  (
    set +e
    cd "$dir"
    "$func" "$@" 2>/dev/null
  )
}

# ── Setup test plane ─────────────────────────────────────────────────────────

PLANE_DIR="$REPOS_ROOT/.ticket-auto/initiatives/INIT-42/tickets/TEST-1/planner"
rm -rf "$PLANE_DIR"
mkdir -p "$PLANE_DIR"
echo "# Planner Proposal for TEST-1" >"$PLANE_DIR/proposal.md"

# Stub planner-artifacts functions to use the test plane directly (bypasses
# get_issue → description → Planner Context block chain that can't resolve
# in CI with the empty-description get_issue stub).
has_planner_proposal() {
  [ -f "$PLANE_DIR/proposal.md" ]
}
resolve_planner_dir() {
  if [ -d "$PLANE_DIR" ]; then
    echo "$PLANE_DIR"
    return 0
  fi
  return 1
}

# ── Tests ─────────────────────────────────────────────────────────────────────

# Test 1: Successful proposal adoption
WORK_DIR=$(mktemp -d)
rc=0
_run_in_dir "$WORK_DIR" adopt_planner_proposal "TEST-1" "test-1-fix-bug" "$WORK_DIR/TEST-1-pipeline.log" || rc=$?
if [ "$rc" = "0" ] && [ -f "$WORK_DIR/openspec/changes/test-1-fix-bug/proposal.md" ]; then
  echo "PASS: successful proposal adoption (exit=0, file created)"
  ((PASS++)) || true
else
  echo "FAIL: successful proposal adoption (exit=$rc, file=$(ls "$WORK_DIR/openspec/changes/test-1-fix-bug/proposal.md" 2>/dev/null || echo 'missing'))"
  ((FAIL++)) || true
fi
rm -rf "$WORK_DIR"

# Test 2: No proposal → exit 1
rm -f "$PLANE_DIR/proposal.md"
WORK_DIR=$(mktemp -d)
rc=0
_run_in_dir "$WORK_DIR" adopt_planner_proposal "TEST-1" "test-1-fix" "" || rc=$?
[ "$rc" = "1" ] && echo "PASS: no proposal → exit 1" && ((PASS++)) || true
[ "$rc" != "1" ] && echo "FAIL: no proposal → exit $rc (expected 1)" && ((FAIL++)) || true
rm -rf "$WORK_DIR"

# Test 3: Missing args → exit 1
rc=0
adopt_planner_proposal "" "name" 2>/dev/null || rc=$?
[ "$rc" = "1" ] && echo "PASS: missing ticket-id → exit 1" && ((PASS++)) || true
[ "$rc" != "1" ] && echo "FAIL: missing ticket-id → exit $rc (expected 1)" && ((FAIL++)) || true

# Test 4: resolve_planner_dir fails → exit 2
# Restore proposal so has_planner_proposal returns true
echo "# Restored" >"$PLANE_DIR/proposal.md"
WORK_DIR=$(mktemp -d)
rc=0
# Override resolve_planner_dir to simulate failure
resolve_planner_dir() {
  echo "mock failure" >&2
  return 2
}
_run_in_dir "$WORK_DIR" adopt_planner_proposal "TEST-FAIL" "test-fail" "" || rc=$?
[ "$rc" = "2" ] && echo "PASS: resolve failure → exit 2" && ((PASS++)) || true
[ "$rc" != "2" ] && echo "FAIL: resolve failure → exit $rc (expected 2)" && ((FAIL++)) || true
rm -rf "$WORK_DIR"

# Restore stubs for Test 5
has_planner_proposal() {
  [ -f "$PLANE_DIR/proposal.md" ]
}
resolve_planner_dir() {
  if [ -d "$PLANE_DIR" ]; then
    echo "$PLANE_DIR"
    return 0
  fi
  return 1
}

# Test 5: Log file written on successful adoption
WORK_DIR=$(mktemp -d)
LOG_DIR=$(mktemp -d)
LOG_FILE="$LOG_DIR/TEST-1-pipeline.log"
rc=0
_run_in_dir "$WORK_DIR" adopt_planner_proposal "TEST-1" "test-1-log" "$LOG_FILE" || rc=$?
if [ "$rc" = "0" ] && [ -f "$LOG_FILE" ] && grep -q "planner proposal reused" "$LOG_FILE"; then
  echo "PASS: log file written with adoption marker"
  ((PASS++)) || true
else
  echo "FAIL: log file missing or missing adoption marker (rc=$rc)"
  ((FAIL++)) || true
fi
rm -rf "$WORK_DIR"

# Test 6 (GitHub #624): the log path must be a *-pipeline.log that is not a
# symlink, and an existing file must be ours and not group/other writable.
# Each case must refuse with exit 2 and leave the target untouched.
VICTIM="$LOG_DIR/victim.txt"
echo "keep" >"$VICTIM"
ln -s "$VICTIM" "$LOG_DIR/LINK-pipeline.log"
echo "x" >"$LOG_DIR/LOOSE-pipeline.log"
chmod 666 "$LOG_DIR/LOOSE-pipeline.log"
for bad in "$LOG_DIR/not-a-log.txt" "$LOG_DIR/LINK-pipeline.log" "$LOG_DIR/LOOSE-pipeline.log"; do
  WORK_DIR=$(mktemp -d)
  rc=0
  _run_in_dir "$WORK_DIR" adopt_planner_proposal "TEST-1" "test-1-bad" "$bad" 2>/dev/null || rc=$?
  if [ "$rc" = "2" ] && [ "$(cat "$VICTIM")" = "keep" ] && ! grep -q "planner proposal reused" "$bad" 2>/dev/null; then
    echo "PASS: log path refused: $(basename "$bad")"
    ((PASS++)) || true
  else
    echo "FAIL: log path not refused: $(basename "$bad") (rc=$rc)"
    ((FAIL++)) || true
  fi
  rm -rf "$WORK_DIR"
done
# A foreign-owned log cannot be created without root; the -O test sits in the
# same refusal branch as the loose-mode case above.

# Test 7 (two-user-split P4): with the control user and the shared group
# named in the environment (fleetd sets TICKET_TMP_OWNER_UID and
# TICKET_TMP_GROUP_GID for a worker in a two-user deployment), the log that
# control created for the ticket is taken: that owner, that group, one link,
# group write, no other-write, set-id or execute bit. Nothing looser is.
# One user runs this test, so "control" is the caller here; what the rule
# reads is the file's owner and group, not who asks.
_p4_log() { # mode -> a fresh log path
  local f="$LOG_DIR/P4-$1-$RANDOM-pipeline.log"
  echo "x" >"$f"
  chmod "$1" "$f"
  echo "$f"
}
_p4_case() { # label want-rc owner-uid group-gid file
  local label="$1" want="$2" owner="$3" group="$4" file="$5" rc=0 wd
  wd=$(mktemp -d)
  (
    set +e
    cd "$wd"
    if [ -n "$owner" ]; then export TICKET_TMP_OWNER_UID="$owner"; else unset TICKET_TMP_OWNER_UID; fi
    if [ -n "$group" ]; then export TICKET_TMP_GROUP_GID="$group"; else unset TICKET_TMP_GROUP_GID; fi
    adopt_planner_proposal "TEST-1" "test-1-p4" "$file" 2>/dev/null
  ) || rc=$?
  rm -rf "$wd"
  local wrote=no
  grep -q "planner proposal reused" "$file" 2>/dev/null && wrote=yes
  if [ "$rc" = "$want" ] && { { [ "$want" = 0 ] && [ "$wrote" = yes ]; } || { [ "$want" = 2 ] && [ "$wrote" = no ]; }; }; then
    echo "PASS: two-user log: $label"
    ((PASS++)) || true
  else
    echo "FAIL: two-user log: $label (rc=$rc, wrote=$wrote, expected rc=$want)"
    ((FAIL++)) || true
  fi
}
P4_UID=$(id -u)
P4_GID=$(id -g)
_p4_case "control's group-writable log is taken (660)" 0 "$P4_UID" "$P4_GID" "$(_p4_log 660)"
_p4_case "others may read it (664)" 0 "$P4_UID" "$P4_GID" "$(_p4_log 664)"
_p4_case "the same log with neither name set is refused, as before" 2 "" "" "$(_p4_log 660)"
_p4_case "one name without the other is refused" 2 "$P4_UID" "" "$(_p4_log 660)"
_p4_case "a name that is not a number is refused" 2 "$P4_UID" "staff" "$(_p4_log 660)"
_p4_case "others may write (666) is refused" 2 "$P4_UID" "$P4_GID" "$(_p4_log 666)"
_p4_case "an execute bit (770) is refused" 2 "$P4_UID" "$P4_GID" "$(_p4_log 770)"
_p4_case "a set-group-id bit (2660) is refused" 2 "$P4_UID" "$P4_GID" "$(_p4_log 2660)"
_p4_case "a set-user-id bit (4660) is refused" 2 "$P4_UID" "$P4_GID" "$(_p4_log 4660)"
_p4_case "another group named is refused" 2 "$P4_UID" "$((P4_GID + 1))" "$(_p4_log 660)"
P4_LINKED=$(_p4_log 660)
ln "$P4_LINKED" "$LOG_DIR/second-name"
_p4_case "a log with a second link is refused" 2 "$P4_UID" "$P4_GID" "$P4_LINKED"
P4_REAL=$(_p4_log 660)
ln -s "$P4_REAL" "$LOG_DIR/P4-LINK-pipeline.log"
_p4_case "a symbolic link to such a log is refused" 2 "$P4_UID" "$P4_GID" "$LOG_DIR/P4-LINK-pipeline.log"
# The caller's own private log is still taken with the names set.
_p4_case "the caller's own log (600) with the names set" 0 "$P4_UID" "$P4_GID" "$(_p4_log 600)"
# The caller's own log that is group-writable and NOT in the named group
# shape (640 has no group write; 620 has) follows the old rule.
_p4_case "the caller's own log (640) with the names set" 0 "$P4_UID" "$P4_GID" "$(_p4_log 640)"
# The worker's own log as umask 002 makes it (664), two-user mode only. One
# user runs this, so the control-shaped cases above already took an own
# 660/664 file through the control rule; here the named owner is another
# user, so only the own-log rule can take it.
P4_OTHER=$((P4_UID + 1))
_p4_case "own log 664, another user named as control: taken" 0 "$P4_OTHER" "$P4_GID" "$(_p4_log 664)"
_p4_case "own log 660, another user named as control: taken" 0 "$P4_OTHER" "$P4_GID" "$(_p4_log 660)"
_p4_case "own log 664 with neither name: refused, as before" 2 "" "" "$(_p4_log 664)"
_p4_case "own log 666: refused" 2 "$P4_OTHER" "$P4_GID" "$(_p4_log 666)"
_p4_case "own log 674: refused" 2 "$P4_OTHER" "$P4_GID" "$(_p4_log 674)"
_p4_case "own log 2664: refused" 2 "$P4_OTHER" "$P4_GID" "$(_p4_log 2664)"
_p4_case "own log 664 in another group than the named one: refused" 2 "$P4_OTHER" "$((P4_GID + 1))" "$(_p4_log 664)"
P4_LINKED2=$(_p4_log 664)
ln "$P4_LINKED2" "$LOG_DIR/second-name-2"
_p4_case "own log 664 with a second link: refused" 2 "$P4_OTHER" "$P4_GID" "$P4_LINKED2"
rm -rf "$LOG_DIR"

# Cleanup
rm -rf "$REPOS_ROOT/.ticket-auto"

# ── Summary ───────────────────────────────────────────────────────────────────

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
