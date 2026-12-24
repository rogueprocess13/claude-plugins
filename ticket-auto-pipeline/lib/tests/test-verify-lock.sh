#!/usr/bin/env bash
# test-verify-lock.sh — unit tests for lib/verify-lock.sh
# Exercises the flock-based single-flight mutex: acquire/release,
# concurrent-acquirer serialization, queued-waiter handoff, the
# crash/max-hold backstop, and status reporting.
# Usage: bash test-verify-lock.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# ── CI-safe declare guards ─────────────────────────────────────────────────
if ! declare -f _plog >/dev/null 2>&1; then
  _plog() { :; }
fi
if ! declare -f hb_gate >/dev/null 2>&1; then
  hb_gate() { :; }
fi

source "$LIB_DIR/config.sh"
source "$LIB_DIR/verify-lock.sh"

PASS=0
FAIL=0

# Holder pids seen by the same-ticket tests (#626). The EXIT trap kills any
# survivor so a failing test never leaks a detached holder; the last test
# asserts none are left alive.
# _track_holder is often called inside $( ), so pids go to a file, not an
# array a subshell would lose.
_LEAK_FILE=$(mktemp)
_track_holder() {
  local p
  p=$(cat "${VERIFY_LOCK_FILE}.holder" 2>/dev/null || true)
  [ -n "$p" ] && echo "$p" >>"$_LEAK_FILE"
  echo "$p"
}
_kill_tracked() {
  local p
  while read -r p; do kill "$p" 2>/dev/null || true; done <"$_LEAK_FILE"
  rm -f "$_LEAK_FILE"
}
trap _kill_tracked EXIT

# Owner pids for the takeover rule. A dead owner is a reaped child's pid;
# a live owner is a tracked background sleep. Both are set explicitly so
# the result never depends on whether a `claude` process happens to be an
# ancestor of the test run.
_dead_pid() {
  sleep 0 &
  local p=$!
  wait "$p" 2>/dev/null || true
  echo "$p"
}
_live_owner() {
  # Detached from stdout, or the $( ) calling this waits for it to exit.
  sleep 30 >/dev/null 2>&1 &
  local p=$!
  echo "$p" >>"$_LEAK_FILE"
  echo "$p"
}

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

_setup_fixture() {
  FIXTURE_DIR=$(mktemp -d)
  export VERIFY_LOCK_FILE="$FIXTURE_DIR/ticket-verify.lock"
  export VERIFY_LOCK_TIMEOUT_SECS=3
  # Small on purpose: bounds how long any straggler holder process from
  # this test can outlive a teardown that (e.g. under scheduler
  # contention) doesn't reach it within the release() grace window —
  # good test hygiene, not something a real verify run needs (config.sh's
  # own default is 3600s).
  export VERIFY_LOCK_MAX_HOLD_SECS=8
  rm -f "$VERIFY_LOCK_FILE" "$VERIFY_LOCK_FILE.holder" "$VERIFY_LOCK_FILE.info" "$VERIFY_LOCK_FILE.stop"
}

_teardown_fixture() {
  verify_lock_release >/dev/null 2>&1 || true
  rm -rf "$FIXTURE_DIR" 2>/dev/null || true
  unset VERIFY_LOCK_FILE VERIFY_LOCK_TIMEOUT_SECS VERIFY_LOCK_MAX_HOLD_SECS
}

echo "=== Core acquire/release ==="
echo ""

test_acquire_then_release() {
  _setup_fixture
  verify_lock_acquire "CRE-1" || {
    _teardown_fixture
    return 1
  }
  [ -f "${VERIFY_LOCK_FILE}.holder" ] || {
    echo "  no token file after acquire" >&2
    _teardown_fixture
    return 1
  }
  verify_lock_release
  [ ! -f "${VERIFY_LOCK_FILE}.holder" ] || {
    echo "  token file survived release" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "acquire creates token, release clears it" test_acquire_then_release

test_release_idempotent_when_never_acquired() {
  _setup_fixture
  local rc=0
  verify_lock_release || rc=$?
  [ "$rc" -eq 0 ] || {
    echo "  release without a prior acquire should exit 0, got $rc" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "release with no prior acquire exits 0" test_release_idempotent_when_never_acquired

test_reacquire_after_release() {
  _setup_fixture
  verify_lock_acquire "CRE-1" >/dev/null || {
    _teardown_fixture
    return 1
  }
  verify_lock_release
  verify_lock_acquire "CRE-2" >/dev/null || {
    echo "  second acquire after release failed" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "lock is reusable — acquire, release, acquire again" test_reacquire_after_release

echo ""
echo "=== Mutual exclusion ==="
echo ""

test_second_acquirer_blocks_and_times_out() {
  _setup_fixture
  verify_lock_acquire "HOLDER" >/dev/null || {
    _teardown_fixture
    return 1
  }

  local start end elapsed rc=0
  start=$(date +%s)
  verify_lock_acquire "WAITER" >/dev/null 2>&1 || rc=$?
  end=$(date +%s)
  elapsed=$((end - start))

  [ "$rc" -ne 0 ] || {
    echo "  second acquirer should have failed while the first still holds the lock" >&2
    _teardown_fixture
    return 1
  }
  # Should time out at ~VERIFY_LOCK_TIMEOUT_SECS (3s), not instantly and
  # not indefinitely.
  [ "$elapsed" -ge 2 ] || {
    echo "  second acquirer failed too fast ($elapsed s) — did it even wait?" >&2
    _teardown_fixture
    return 1
  }
  [ "$elapsed" -le 10 ] || {
    echo "  second acquirer took $elapsed s — should give up near the ${VERIFY_LOCK_TIMEOUT_SECS}s timeout" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "concurrent acquirer blocks then times out with the lock still held" test_second_acquirer_blocks_and_times_out

test_timeout_message_names_holder() {
  _setup_fixture
  verify_lock_acquire "HOLDER-X" >/dev/null || {
    _teardown_fixture
    return 1
  }
  local err
  err=$(verify_lock_acquire "WAITER" 2>&1 >/dev/null) || true
  grep -q "HOLDER-X" <<<"$err" || {
    echo "  timeout message did not name the current holder: $err" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "timeout diagnostic names the current holder" test_timeout_message_names_holder

test_release_does_not_disturb_unrelated_live_holder() {
  # Regression: an acquire attempt must never delete another *live*
  # holder's bookkeeping files just because it lost the race — only a
  # dead holder's leftovers are stale.
  _setup_fixture
  verify_lock_acquire "HOLDER" >/dev/null || {
    _teardown_fixture
    return 1
  }
  local holder_pid
  holder_pid=$(cat "${VERIFY_LOCK_FILE}.holder")

  verify_lock_acquire "COMPETITOR" >/dev/null 2>&1 || true

  [ -f "${VERIFY_LOCK_FILE}.holder" ] || {
    echo "  a losing acquirer erased the live holder's token file" >&2
    _teardown_fixture
    return 1
  }
  [ "$(cat "${VERIFY_LOCK_FILE}.holder")" = "$holder_pid" ] || {
    echo "  token file now names a different pid than the original live holder" >&2
    _teardown_fixture
    return 1
  }
  kill -0 "$holder_pid" 2>/dev/null || {
    echo "  original holder process is unexpectedly dead" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "a losing acquirer never touches a live holder's bookkeeping" test_release_does_not_disturb_unrelated_live_holder

test_release_never_deletes_a_new_holders_bookkeeping_mid_wait() {
  # Regression (Finding 1, adversarial review of PR #338): deterministically
  # reproduces the exact race — a verify_lock_release() call still mid-wait
  # for an OLD holder's token to disappear, while a NEW holder has already
  # won the lock and overwritten token_file/info_file with its own
  # identity. Manufactures the "OLD-HOLDER" bookkeeping directly (bypassing
  # verify_lock_acquire) so there's no real competing background process to
  # race against — this isolates release()'s own identity-check logic from
  # actual `flock` timing, which is what makes the race reproducible on
  # every run rather than only occasionally.
  _setup_fixture
  echo "111111" >"${VERIFY_LOCK_FILE}.holder"
  printf 'ticket=OLD-HOLDER\npid=111111\n' >"${VERIFY_LOCK_FILE}.info"

  verify_lock_release &
  local release_pid=$!

  # Let release() snapshot "111111" (its intended identity), touch
  # stop_file, and enter its poll loop before we pull the rug.
  sleep 0.2

  # Simulate the race: a brand-new holder wins the lock and overwrites the
  # bookkeeping while the backgrounded release() call — still bound to the
  # OLD token by its snapshot — is mid-wait.
  echo "222222" >"${VERIFY_LOCK_FILE}.holder"
  printf 'ticket=NEW-HOLDER\npid=222222\n' >"${VERIFY_LOCK_FILE}.info"

  wait "$release_pid" 2>/dev/null || true

  [ "$(cat "${VERIFY_LOCK_FILE}.holder" 2>/dev/null)" = "222222" ] || {
    echo "  release() deleted or overwrote the NEW holder's token file" >&2
    rm -f "${VERIFY_LOCK_FILE}.holder" "${VERIFY_LOCK_FILE}.info" "${VERIFY_LOCK_FILE}.stop"
    _teardown_fixture
    return 1
  }
  grep -q "NEW-HOLDER" "${VERIFY_LOCK_FILE}.info" 2>/dev/null || {
    echo "  release() deleted or overwrote the NEW holder's info file" >&2
    rm -f "${VERIFY_LOCK_FILE}.holder" "${VERIFY_LOCK_FILE}.info" "${VERIFY_LOCK_FILE}.stop"
    _teardown_fixture
    return 1
  }

  rm -f "${VERIFY_LOCK_FILE}.holder" "${VERIFY_LOCK_FILE}.info" "${VERIFY_LOCK_FILE}.stop"
  _teardown_fixture
  return 0
}
_run "release() never deletes a new holder's bookkeeping mid-wait" test_release_never_deletes_a_new_holders_bookkeeping_mid_wait

echo ""
echo "=== Queued waiter handoff ==="
echo ""

test_waiter_succeeds_once_released() {
  _setup_fixture
  VERIFY_LOCK_TIMEOUT_SECS=20 verify_lock_acquire "HOLDER" >/dev/null || {
    _teardown_fixture
    return 1
  }
  local holder_pid
  holder_pid=$(cat "${VERIFY_LOCK_FILE}.holder" 2>/dev/null)

  (
    sleep 2
    verify_lock_release
  ) &
  local releaser_pid=$!

  local start end elapsed rc=0
  start=$(date +%s)
  VERIFY_LOCK_TIMEOUT_SECS=20 verify_lock_acquire "WAITER" >/dev/null 2>&1 || rc=$?
  end=$(date +%s)
  elapsed=$((end - start))
  wait "$releaser_pid" 2>/dev/null || true

  [ "$rc" -eq 0 ] || {
    echo "  waiter never acquired the lock after it was released" >&2
    _teardown_fixture
    return 1
  }
  [ "$elapsed" -lt 20 ] || {
    echo "  waiter took the full timeout instead of picking up the release" >&2
    _teardown_fixture
    return 1
  }

  # Regression (Finding 1): the OLD holder's verify_lock_release call
  # (backgrounded above, releasing HOLDER) can still be mid-wait at the
  # moment WAITER wins — its release loop must recognize the token no
  # longer names HOLDER and back off, never deleting WAITER's live
  # bookkeeping. Assert WAITER's own token/info are intact well after that
  # backgrounded release call has fully returned (`wait` above already
  # guarantees it has).
  local waiter_pid
  waiter_pid=$(cat "${VERIFY_LOCK_FILE}.holder" 2>/dev/null)
  [ -n "$waiter_pid" ] || {
    echo "  WAITER's token file is missing after HOLDER's release() returned — corrupted by the old release call" >&2
    _teardown_fixture
    return 1
  }
  [ "$waiter_pid" != "$holder_pid" ] || {
    echo "  token file still names HOLDER's pid ($holder_pid) — WAITER never actually became the holder of record" >&2
    _teardown_fixture
    return 1
  }
  kill -0 "$waiter_pid" 2>/dev/null || {
    echo "  WAITER's own holder process is unexpectedly dead" >&2
    _teardown_fixture
    return 1
  }
  grep -q "ticket=WAITER" "${VERIFY_LOCK_FILE}.info" 2>/dev/null || {
    echo "  WAITER's info file is missing or was overwritten/deleted" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "a queued waiter acquires promptly once the holder releases" test_waiter_succeeds_once_released

echo ""
echo "=== Crash / max-hold backstop ==="
echo ""

test_max_hold_self_expires() {
  _setup_fixture
  VERIFY_LOCK_MAX_HOLD_SECS=2 VERIFY_LOCK_TIMEOUT_SECS=1 verify_lock_acquire "LEAKED" >/dev/null || {
    _teardown_fixture
    return 1
  }
  # Deliberately never call verify_lock_release — simulates a killed agent.
  sleep 4

  local rc=0
  VERIFY_LOCK_TIMEOUT_SECS=5 verify_lock_acquire "AFTER-LEAK" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || {
    echo "  lock did not self-expire past VERIFY_LOCK_MAX_HOLD_SECS" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "an unreleased lock self-expires past VERIFY_LOCK_MAX_HOLD_SECS" test_max_hold_self_expires

echo ""
echo "=== Status ==="
echo ""

test_status_free() {
  _setup_fixture
  local rc=0
  verify_lock_status >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "  status should report free (exit 1) when never acquired, got $rc" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "status reports free when not held" test_status_free

test_status_held() {
  _setup_fixture
  verify_lock_acquire "CRE-9" >/dev/null || {
    _teardown_fixture
    return 1
  }
  local rc=0
  local out
  out=$(verify_lock_status) || rc=$?
  [ "$rc" -eq 0 ] || {
    echo "  status should report held (exit 0), got $rc" >&2
    _teardown_fixture
    return 1
  }
  grep -q "CRE-9" <<<"$out" || {
    echo "  status output did not name the holding ticket: $out" >&2
    _teardown_fixture
    return 1
  }
  _teardown_fixture
  return 0
}
_run "status reports the holding ticket when held" test_status_held

echo ""
echo "=== Same-ticket takeover (#626) ==="
echo ""

test_held_by_reports_ticket() {
  _setup_fixture
  verify_lock_held_by "T-1" && {
    echo "  held_by true on a free lock" >&2
    _teardown_fixture
    return 1
  }
  verify_lock_acquire "T-1" >/dev/null 2>&1 || {
    _teardown_fixture
    return 1
  }
  _track_holder >/dev/null
  local rc=0
  verify_lock_held_by "T-1" || rc=1
  verify_lock_held_by "T-2" && rc=1
  verify_lock_held_by "" && rc=1
  _teardown_fixture
  return "$rc"
}
_run "verify_lock_held_by names only the live holder's ticket" test_held_by_reports_ticket

test_same_ticket_orphan_adopted_quickly() {
  _setup_fixture
  # Long timeout: a wait on the orphan would show up as a slow return.
  export VERIFY_LOCK_TIMEOUT_SECS=20
  # The invocation that took the lock is gone (crashed agent/worker).
  VERIFY_LOCK_OWNER_PID=$(_dead_pid) verify_lock_acquire "T-1" >/dev/null 2>&1 || {
    _teardown_fixture
    return 1
  }
  local old new start elapsed rc=0
  old=$(_track_holder)
  kill -0 "$old" 2>/dev/null || {
    echo "  first holder not alive" >&2
    _teardown_fixture
    return 1
  }
  # The "crashed agent" never released; a resumed run acquires again.
  start=$(date +%s)
  verify_lock_acquire "T-1" >/dev/null 2>&1 || rc=$?
  elapsed=$(($(date +%s) - start))
  new=$(_track_holder)
  [ "$rc" -eq 0 ] || echo "  same-ticket re-acquire failed (rc=$rc)" >&2
  [ "$elapsed" -le 4 ] || {
    echo "  same-ticket re-acquire took ${elapsed}s — it waited on itself" >&2
    rc=1
  }
  [ -n "$new" ] && [ "$new" != "$old" ] || {
    echo "  token not re-issued to a fresh holder (old=$old new=$new)" >&2
    rc=1
  }
  sleep 1
  kill -0 "$old" 2>/dev/null && {
    echo "  orphaned holder $old still alive after takeover" >&2
    rc=1
  }
  verify_lock_held_by "T-1" || {
    echo "  lock not held for T-1 after takeover" >&2
    rc=1
  }
  _teardown_fixture
  return "$rc"
}
_run "same-ticket orphan with a dead owner is taken over without waiting" test_same_ticket_orphan_adopted_quickly

test_different_ticket_still_blocks() {
  _setup_fixture
  verify_lock_acquire "T-1" >/dev/null 2>&1 || {
    _teardown_fixture
    return 1
  }
  local holder start elapsed rc=0 waiter_rc=0
  holder=$(_track_holder)
  start=$(date +%s)
  verify_lock_acquire "T-2" >/dev/null 2>&1 || waiter_rc=$?
  elapsed=$(($(date +%s) - start))
  [ "$waiter_rc" -ne 0 ] || {
    echo "  T-2 acquired while T-1 held the lock" >&2
    rc=1
  }
  [ "$elapsed" -ge 2 ] || {
    echo "  T-2 gave up after ${elapsed}s — it did not wait" >&2
    rc=1
  }
  kill -0 "$holder" 2>/dev/null || {
    echo "  T-1's holder was stopped by a different ticket" >&2
    rc=1
  }
  [ ! -f "${VERIFY_LOCK_FILE}.stop" ] || {
    echo "  a different ticket touched T-1's stop file" >&2
    rc=1
  }
  verify_lock_held_by "T-1" || rc=1
  _teardown_fixture
  return "$rc"
}
_run "a different-ticket holder still blocks until timeout" test_different_ticket_still_blocks

# A same-ticket holder whose owner is still alive (a zombie VERIFY that
# may be serving the worktree) or unknown is never taken over: the
# re-acquire waits like any other, logs a self-wait line, and leaves the
# holder and its stop file alone.
_assert_same_ticket_blocks() {
  local holder="$1" label="$2" rc=0 err waiter_rc=0
  err=$(verify_lock_acquire "T-1" 2>&1 >/dev/null) || waiter_rc=$?
  [ "$waiter_rc" -ne 0 ] || {
    echo "  ${label}: same-ticket re-acquire succeeded — it took the lock over" >&2
    rc=1
  }
  kill -0 "$holder" 2>/dev/null || {
    echo "  ${label}: original holder was stopped" >&2
    rc=1
  }
  [ ! -f "${VERIFY_LOCK_FILE}.stop" ] || {
    echo "  ${label}: holder's stop file was touched" >&2
    rc=1
  }
  grep -q "live same-ticket holder exists" <<<"$err" || {
    echo "  ${label}: no self-wait diagnostic: $err" >&2
    rc=1
  }
  verify_lock_held_by "T-1" || rc=1
  return "$rc"
}

test_live_owner_not_taken_over() {
  _setup_fixture
  local holder owner rc=0
  export TAP_LOG="$FIXTURE_DIR/T-1-pipeline.log"
  : >"$TAP_LOG"
  owner=$(_live_owner)
  VERIFY_LOCK_OWNER_PID=$owner verify_lock_acquire "T-1" >/dev/null 2>&1 || {
    kill "$owner" 2>/dev/null || true
    unset TAP_LOG
    _teardown_fixture
    return 1
  }
  holder=$(_track_holder)
  VERIFY_LOCK_OWNER_PID=$(_dead_pid) _assert_same_ticket_blocks "$holder" "live owner" || rc=1
  grep -q '|META|verify-lock-self-wait|warn|' "$TAP_LOG" || {
    echo "  no META|verify-lock-self-wait line in TAP_LOG" >&2
    rc=1
  }
  kill "$owner" 2>/dev/null || true
  unset TAP_LOG
  _teardown_fixture
  return "$rc"
}
_run "same-ticket holder with a live owner is not taken over" test_live_owner_not_taken_over

test_unknown_owner_not_taken_over() {
  _setup_fixture
  local holder rc=0
  VERIFY_LOCK_OWNER_PID=$(_dead_pid) verify_lock_acquire "T-1" >/dev/null 2>&1 || {
    _teardown_fixture
    return 1
  }
  holder=$(_track_holder)
  # Rewrite the info file in the pre-owner format.
  sed -i '/^owner_/d' "${VERIFY_LOCK_FILE}.info"
  VERIFY_LOCK_OWNER_PID=$(_dead_pid) _assert_same_ticket_blocks "$holder" "no owner" || rc=1
  _teardown_fixture
  return "$rc"
}
_run "old-format info with no owner is not taken over" test_unknown_owner_not_taken_over

# ticket-verify Step 5 calls verify_lock_release in every run, also one that
# never took the lock (build-only, --env uat). With its ticket id, another
# ticket's live lock must stay. Nothing else is a no-op: the same ticket, no
# id, and a caller whose owner process differs from the recorded one (a
# second session, VERIFY_LOCK_OWNER_PID set in one call only) still release.
test_release_for_another_ticket_is_a_noop() {
  _setup_fixture
  local owner_a owner_b holder rc=0
  owner_a=$(_live_owner)
  owner_b=$(_live_owner)
  VERIFY_LOCK_OWNER_PID=$owner_a verify_lock_acquire "T-A" >/dev/null 2>&1 || {
    kill "$owner_a" "$owner_b" 2>/dev/null || true
    _teardown_fixture
    return 1
  }
  holder=$(_track_holder)
  VERIFY_LOCK_OWNER_PID=$owner_b verify_lock_release "T-B" >/dev/null 2>&1
  sleep 1.2
  verify_lock_held_by "T-A" && kill -0 "$holder" 2>/dev/null || {
    echo "  ticket B's Step 5 release ended ticket A's holder" >&2
    rc=1
  }
  [ ! -e "${VERIFY_LOCK_FILE}.stop" ] || {
    echo "  ticket B's release left a stop file for ticket A's holder" >&2
    rc=1
  }
  # The same ticket from another live owner process: released.
  VERIFY_LOCK_OWNER_PID=$owner_b verify_lock_release "T-A" >/dev/null 2>&1
  verify_lock_held_by "T-A" && {
    echo "  the ticket's own release from another owner process did nothing" >&2
    rc=1
  }
  kill "$owner_a" "$owner_b" 2>/dev/null || true
  _teardown_fixture
  return "$rc"
}
_run "release for another ticket is a no-op, for the same ticket it releases" test_release_for_another_ticket_is_a_noop

test_release_without_an_id_releases_under_any_owner() {
  _setup_fixture
  local owner_a owner_b rc=0
  owner_a=$(_live_owner)
  owner_b=$(_live_owner)
  VERIFY_LOCK_OWNER_PID=$owner_a verify_lock_acquire "T-A" >/dev/null 2>&1 || {
    kill "$owner_a" "$owner_b" 2>/dev/null || true
    _teardown_fixture
    return 1
  }
  _track_holder >/dev/null
  VERIFY_LOCK_OWNER_PID=$owner_b verify_lock_release >/dev/null 2>&1
  verify_lock_held_by "T-A" && {
    echo "  a release with no ticket id, from another live owner, did nothing" >&2
    rc=1
  }
  kill "$owner_a" "$owner_b" 2>/dev/null || true
  _teardown_fixture
  return "$rc"
}
_run "release with no ticket id still releases, whatever the owner" test_release_without_an_id_releases_under_any_owner

# The SKILL.md side: Step 5's release names the ticket.
test_skill_step5_release_names_the_ticket() {
  local skill="$LIB_DIR/../skills/ticket-verify/SKILL.md"
  sed -n '/^## Step 5 /,/^### Pass/p' "$skill" | grep -q '^verify_lock_release "{TICKET-ID}"' || {
    echo "  Step 5 does not pass the ticket id to verify_lock_release" >&2
    return 1
  }
}
_run "ticket-verify Step 5 releases with its ticket id" test_skill_step5_release_names_the_ticket

test_owner_pid_resolution() {
  local got rc=0
  got=$(VERIFY_LOCK_OWNER_PID=4242 FLEET_WORKER_PID=99 _verify_lock_owner_pid)
  [ "$got" = "4242" ] || {
    echo "  explicit override not preferred: $got" >&2
    rc=1
  }
  got=$(
    unset VERIFY_LOCK_OWNER_PID
    FLEET_WORKER_PID=99 _verify_lock_owner_pid
  )
  [ "$got" = "99" ] || {
    echo "  FLEET_WORKER_PID not used: $got" >&2
    rc=1
  }
  return "$rc"
}
_run "owner pid: override first, then FLEET_WORKER_PID" test_owner_pid_resolution

# A build-plan resume runs the Step 1.6a3 lock block before the criterion
# loop. Both crash shapes must end with the lock held for the ticket: the
# old holder killed with the agent (lock free), or left alive (takeover).
test_build_plan_resume_holds_lock() {
  _setup_fixture
  local rc=0 old dead
  dead=$(_dead_pid)
  VERIFY_LOCK_OWNER_PID=$dead verify_lock_acquire "T-1" >/dev/null 2>&1 || rc=1
  old=$(_track_holder)
  kill -9 "$old" 2>/dev/null || true
  sleep 0.5
  VERIFY_LOCK_OWNER_PID=$dead verify_lock_acquire "T-1" >/dev/null 2>&1 || rc=1
  _track_holder >/dev/null
  verify_lock_held_by "T-1" || {
    echo "  resume after a dead holder does not hold the lock" >&2
    rc=1
  }
  VERIFY_LOCK_OWNER_PID=$(_dead_pid) verify_lock_acquire "T-1" >/dev/null 2>&1 || rc=1
  _track_holder >/dev/null
  verify_lock_held_by "T-1" || {
    echo "  resume over a dead-owner same-ticket holder does not hold the lock" >&2
    rc=1
  }
  _teardown_fixture
  return "$rc"
}
_run "a build-plan resume ends up holding the lock" test_build_plan_resume_holds_lock

# The SKILL.md side of the same contract: the build-plan resume row runs
# the 1.6a3 lock block, and Step 7 (reached from Steps 3b/4 without
# passing Step 5) releases it.
test_skill_resume_reacquires_lock() {
  local skill="$LIB_DIR/../skills/ticket-verify/SKILL.md"
  grep -qE '^\| `build-plan` \|.*1\.6a3' "$skill" || {
    echo "  build-plan resume row does not re-run the 1.6a3 lock block" >&2
    return 1
  }
  awk '/^## Step 7 /{f=1} /^### 7b /{f=0} f' "$skill" | grep -q 'verify_lock_release' || {
    echo "  Step 7 does not release the lock" >&2
    return 1
  }
}
_run "ticket-verify re-acquires on build-plan resume, releases at Step 7" test_skill_resume_reacquires_lock

# Children of this test shell, minus the command-substitution subshell
# that runs the check itself (pgrep excludes only its own pid).
_children_of() {
  local x
  for x in $(pgrep -P "$1" 2>/dev/null); do
    [ "$x" = "$BASHPID" ] || echo "$x"
  done
}

test_no_leaked_holders() {
  local p deadline alive kids
  deadline=$(($(date +%s) + 5))
  while :; do
    alive=""
    while read -r p; do
      kill -0 "$p" 2>/dev/null && alive="$alive $p"
    done <"$_LEAK_FILE"
    kids=$(_children_of $$)
    [ -z "$alive" ] && [ -z "$kids" ] && return 0
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep 0.5
  done
  echo "  leaked holders:${alive} children: $(echo "$kids" | tr '\n' ' ')" >&2
  return 1
}
_run "no holder processes leak from the takeover tests" test_no_leaked_holders

echo ""
echo "=== Missing dependency ==="
echo ""

test_missing_flock_binary() {
  _setup_fixture
  local scratch_bin
  scratch_bin=$(mktemp -d)
  local rc=0
  PATH="$scratch_bin" verify_lock_acquire "CRE-1" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || {
    echo "  acquire should fail cleanly when flock is unavailable" >&2
    rm -rf "$scratch_bin"
    _teardown_fixture
    return 1
  }
  rm -rf "$scratch_bin"
  _teardown_fixture
  return 0
}
_run "acquire fails cleanly when 'flock' is not on PATH" test_missing_flock_binary

echo ""
echo "=== Two users: the lock in the named scratch folder (two-user-split P4) ==="
echo ""

# fleetd names the scratch folder's owner and group for a worker of a
# two-user deployment; the folder is control's, mode 3770, group-writable.
# The default lock place is that folder, so the worker must be able to take
# the lock there, and nowhere else that is group-writable. One user runs
# this test, so the named owner is the caller; the rule reads the folder.
_named_lock() { # folder-mode -> rc of acquire with the default lock place
  local d rc=0
  d=$(mktemp -d)
  chmod "$1" "$d"
  (
    umask 002
    unset VERIFY_LOCK_FILE
    export TICKET_TMP_DIR="$d" TICKET_TMP_OWNER_UID="$(id -u)" TICKET_TMP_GROUP_GID="$(id -g)"
    export VERIFY_LOCK_TIMEOUT_SECS=3 VERIFY_LOCK_MAX_HOLD_SECS=8
    verify_lock_acquire "CRE-1" || exit 1
    [ "$(stat -c %a "$d/ticket-verify.lock")" = "600" ] || exit 3
    [ "$(stat -c %a "$d/ticket-verify.lock.info")" = "600" ] || exit 3
    verify_lock_held_by "CRE-1" || exit 4
    verify_lock_release
    [ ! -f "$d/ticket-verify.lock.holder" ] || exit 5
  ) || rc=$?
  chmod 700 "$d"
  rm -rf "$d"
  return "$rc"
}
test_named_folder_takes_the_lock() { _named_lock 3770; }
_run "the named 3770 scratch folder holds the lock, files 0600 under umask 002" test_named_folder_takes_the_lock

test_named_folder_other_modes_refused() {
  local m
  for m in 2770 1770 770 3775 777; do
    _named_lock "$m" && return 1
  done
  return 0
}
_run "a folder with another mode is refused with the names set" test_named_folder_other_modes_refused

# An override that is not the named scratch folder keeps the old rule: a
# group-writable folder is refused, with the names set too.
test_named_rule_does_not_loosen_an_override() {
  local d s rc=0
  d=$(mktemp -d)
  s=$(mktemp -d)
  chmod 3770 "$d" "$s"
  (
    export VERIFY_LOCK_FILE="$d/ticket-verify.lock" VERIFY_LOCK_TIMEOUT_SECS=2 VERIFY_LOCK_MAX_HOLD_SECS=8
    export TICKET_TMP_DIR="$s" TICKET_TMP_OWNER_UID="$(id -u)" TICKET_TMP_GROUP_GID="$(id -g)"
    verify_lock_acquire "CRE-1"
  ) && rc=1
  chmod 700 "$d" "$s"
  rm -rf "$d" "$s"
  return "$rc"
}
_run "an override outside the named folder keeps the old rule" test_named_rule_does_not_loosen_an_override

# Without the names a 3770 folder is refused, as before.
test_3770_without_the_names_refused() {
  local d rc=0
  d=$(mktemp -d)
  chmod 3770 "$d"
  (
    unset TICKET_TMP_OWNER_UID TICKET_TMP_GROUP_GID
    export VERIFY_LOCK_FILE="$d/ticket-verify.lock" VERIFY_LOCK_TIMEOUT_SECS=2 VERIFY_LOCK_MAX_HOLD_SECS=8
    verify_lock_acquire "CRE-1"
  ) && rc=1
  chmod 700 "$d"
  rm -rf "$d"
  return "$rc"
}
_run "a 3770 folder without the names is refused, as before" test_3770_without_the_names_refused

echo ""
echo "=== Results: $((PASS + FAIL)) tests, $PASS passed, $FAIL failed ==="

if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
exit 0
