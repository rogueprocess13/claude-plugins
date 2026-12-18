#!/usr/bin/env bash
# test-gate-release-idem.sh — the entry gate's release key names the latest
# hold (bug round B2). A second hold on the same approval used to get the
# same idempotency key as the first release, so its release was never
# written and fleetd's `_find_unreleased_gate_hold` saw the hold open for
# ever. Now the key ends in `:h<seq>` of the latest `gate-held` record: a
# gate evaluated again with no new hold still writes no second release.
set -eo pipefail

unset CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION
unset FLEET_CONTROL_FACTS_DIR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
export CLAUDE_SKILLS_LIB="$LIB_DIR"

PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_ws=$(mktemp -d)
trap 'rm -rf "$_ws"' EXIT
export FLEET_PIPELINE_LOG_DIR="$_ws/logs"
mkdir -p "$FLEET_PIPELINE_LOG_DIR"
export REPOS_ROOT="$_ws/repos"
mkdir -p "$REPOS_ROOT"

source "$LIB_DIR/gate-check.sh"
source "$LIB_DIR/events.sh"

TICKET_ID="IDEM-1"
_MANIFEST="$_ws/manifest.json"
get_ticket_manifest_path() { printf '%s\n' "$_MANIFEST"; }
printf '{"rev":3,"approved_plan":{"id":"abcdef0123456789","recorded_at":"2026-12-18T10:00:00Z"}}\n' >"$_MANIFEST"

_outbox() { printf '%s\n' "$FLEET_PIPELINE_LOG_DIR/${TICKET_ID}-outbox.jsonl"; }
_held() { emit_event "$TICKET_ID" gate-held '{"reason":"complex-ticket"}' >/dev/null 2>&1; }
_releases() {
  [ -f "$(_outbox)" ] || {
    echo 0
    return 0
  }
  grep -c '"event":"gate-released"' "$(_outbox)" || true
}

test_no_outbox_keeps_the_old_key() {
  local key
  key=$(_gate_release_idem_key)
  [ "$key" = "IDEM-1:gate-released:abcdef012345:2026-12-18T10:00:00Z" ] || {
    echo "  got: $key"
    return 1
  }
}

test_a_second_hold_on_the_same_approval_is_released() {
  rm -f "$(_outbox)"
  _held
  _gate_emit_released human approval
  _gate_emit_released human approval # the gate again: no second release
  [ "$(_releases)" = "1" ] || {
    echo "  expected 1 release, got $(_releases)"
    return 1
  }
  _held
  _gate_emit_released human approval
  [ "$(_releases)" = "2" ] || {
    echo "  expected the second hold's release, got $(_releases)"
    return 1
  }
  _gate_emit_released human approval
  [ "$(_releases)" = "2" ] || {
    echo "  a re-run wrote another release: $(_releases)"
    return 1
  }
}

test_a_torn_line_is_skipped() {
  rm -f "$(_outbox)"
  _held
  printf '{"seq": 9, "event": "gate-he\n' >>"$(_outbox)"
  local key
  key=$(_gate_release_idem_key)
  [[ "$key" == *":h1" ]] || {
    echo "  got: $key"
    return 1
  }
}

test_another_gate_hold_keeps_the_entry_key() {
  rm -f "$(_outbox)"
  _held
  _gate_emit_released human approval
  emit_event "$TICKET_ID" gate-held '{"reason":"regression-risk-unacknowledged","gate":"regression-risk"}' >/dev/null 2>&1
  emit_event "$TICKET_ID" gate-released '{"provenance":"human","gate":"regression-risk"}' >/dev/null 2>&1
  _gate_emit_released human approval # the entry gate passes again: no second entry release
  local n
  n=$(grep '"event":"gate-released"' "$(_outbox)" | grep -vc '"gate":"regression-risk"' || true)
  [ "$n" = "1" ] || {
    echo "  expected 1 entry release, got $n"
    return 1
  }
}

# GitHub #947: the policy pass (Check 5) and the reapprove pass call
# _gate_emit_released with no `approval`. A release is written only while an
# entry-gate hold is open, keyed on it.
test_policy_pass_with_no_hold_writes_no_release() {
  rm -f "$(_outbox)"
  _gate_emit_released policy
  _gate_emit_released policy
  [ "$(_releases)" = "0" ] || {
    echo "  expected no release, got $(_releases)"
    return 1
  }
}

test_policy_pass_releases_an_open_hold_once() {
  rm -f "$(_outbox)"
  _held
  _gate_emit_released policy
  _gate_emit_released policy
  _gate_emit_released human # the reapprove pass after it: the hold is closed
  [ "$(_releases)" = "1" ] &&
    grep -q '"event":"gate-released".*"idem":"IDEM-1:gate-released:h1"' "$(_outbox)" || {
    echo "  expected 1 keyed release, got: $(cat "$(_outbox)")"
    return 1
  }
  _held
  _gate_emit_released human
  [ "$(_releases)" = "2" ] || {
    echo "  expected the second hold's release, got $(_releases)"
    return 1
  }
}

test_policy_pass_ignores_another_gate_hold() {
  rm -f "$(_outbox)"
  emit_event "$TICKET_ID" gate-held '{"reason":"regression-risk-unacknowledged","gate":"regression-risk"}' >/dev/null 2>&1
  _gate_emit_released policy
  [ "$(_releases)" = "0" ] || {
    echo "  a regression-risk hold got an entry release: $(cat "$(_outbox)")"
    return 1
  }
}

test_policy_pass_after_an_approval_release_writes_none() {
  rm -f "$(_outbox)"
  _held
  _gate_emit_released human approval
  _gate_emit_released policy
  [ "$(_releases)" = "1" ] || {
    echo "  expected 1 release, got $(_releases)"
    return 1
  }
}

test_unreadable_outbox_fails_open() {
  rm -f "$(_outbox)"
  local rc=0
  (
    wz_view() { return 1; }
    _gate_open_held_seq
  ) >/dev/null || rc=$?
  [ "$rc" = "2" ] || {
    echo "  expected rc 2 for a refused outbox, got $rc"
    return 1
  }
  (
    _gate_open_held_seq() { return 2; }
    _gate_emit_released policy
  )
  [ "$(_releases)" = "1" ] && ! grep -q '"idem":"IDEM-1:gate-released' "$(_outbox)" || {
    echo "  expected one release with no key, got: $(cat "$(_outbox)")"
    return 1
  }
}

_run "no outbox: the key is as before" test_no_outbox_keeps_the_old_key
_run "policy pass with no hold writes no release" test_policy_pass_with_no_hold_writes_no_release
_run "policy pass releases an open hold once" test_policy_pass_releases_an_open_hold_once
_run "policy pass ignores another gate's hold" test_policy_pass_ignores_another_gate_hold
_run "policy pass after an approval release writes none" test_policy_pass_after_an_approval_release_writes_none
_run "an unreadable outbox fails open" test_unreadable_outbox_fails_open
_run "a second hold on the same approval gets its release" test_a_second_hold_on_the_same_approval_is_released
_run "a torn outbox line is skipped" test_a_torn_line_is_skipped
_run "a hold of another gate does not change the entry key" test_another_gate_hold_keeps_the_entry_key

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
