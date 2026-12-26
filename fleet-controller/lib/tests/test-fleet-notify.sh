#!/usr/bin/env bash
# test-fleet-notify.sh — unit tests for fleet-notify.sh, the deterministic
# Slack notifier (worker-reap-recovery task 7.7). Uses a stub `curl` on PATH
# so no real network call is ever made.
# Usage: bash test-fleet-notify.sh [test_name_filter]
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

_TEST_TMPDIRS=()
_mktemp_test_dir() {
  local d
  d=$(mktemp -d)
  _TEST_TMPDIRS+=("$d")
  echo "$d"
}
_cleanup_test_tmpdirs() {
  local d
  for d in "${_TEST_TMPDIRS[@]}"; do
    rm -rf "$d" 2>/dev/null || true
  done
}
trap _cleanup_test_tmpdirs EXIT

source "$LIB_DIR/fleet-notify.sh"
# manifest-write.sh (dor-quality-score task 8.8) — write capability for
# seeding a cached ready.score/ready.gaps in the score/gaps tests below.
# fleet-notify.sh itself only ever reads (manifest-read.sh).
if ! declare -f write_ticket_manifest >/dev/null 2>&1; then
  for _TFN_TAP_LIB in "$LIB_DIR/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
    [ -f "$_TFN_TAP_LIB/manifest-write.sh" ] && source "$_TFN_TAP_LIB/manifest-write.sh" && break
  done
fi

# ── stub curl ────────────────────────────────────────────────────────────────
# Installs a fake `curl` ahead of the real one on PATH. Reads FAKE_CURL_MODE
# ("success" | "fail") and, on success, writes the -d payload it received to
# FAKE_CURL_CAPTURE so tests can assert on the constructed body.
_install_stub_curl() {
  local bindir="$1"
  cat >"$bindir/curl" <<'STUB'
#!/usr/bin/env bash
payload=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-d" ]; then
    payload="$arg"
  fi
  prev="$arg"
done
if [ -n "${FAKE_CURL_CAPTURE:-}" ]; then
  printf '%s' "$payload" >"$FAKE_CURL_CAPTURE"
fi
# Always read stdin exactly once, as real curl does with -H @-: a stub that
# exits without reading leaves a writer to die of SIGPIPE (GitHub #894).
if [ -n "${FAKE_CURL_ARGV:-}" ]; then
  printf '%s\n' "$*" >"$FAKE_CURL_ARGV"
  cat >"${FAKE_CURL_ARGV}.stdin" 2>/dev/null || true
else
  cat >/dev/null 2>&1 || true
fi
if [ "${FAKE_CURL_MODE:-success}" = "fail" ]; then
  exit 7
fi
ts="${FAKE_CURL_TS:-1700000000.000100}"
printf '{"ok": true, "ts": "%s"}' "$ts"
STUB
  chmod +x "$bindir/curl"
}

_with_stub_path() {
  local bindir
  bindir=$(_mktemp_test_dir)
  _install_stub_curl "$bindir"
  echo "$bindir"
}

# ── fleet_slack_post ─────────────────────────────────────────────────────────

test_missing_config_degrades_to_log_only() {
  local state_dir out
  state_dir=$(_mktemp_test_dir)
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  out=$(fleet_slack_post "TST-1" "$state_dir" "hello" 2>&1)
  [[ "$out" == *"log-only"* ]] && [ ! -f "$state_dir/TST-1-slack-thread.json" ]
}

test_success_persists_thread_ts() {
  local state_dir bindir
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_TS="1700000000.000100" \
    PATH="$bindir:$PATH" fleet_slack_post "TST-2" "$state_dir" "hello" >/dev/null 2>&1
  [ -f "$state_dir/TST-2-slack-thread.json" ] &&
    grep -q "1700000000.000100" "$state_dir/TST-2-slack-thread.json"
}

test_follow_up_reuses_stored_thread_ts() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  printf '{"ts": "1700000000.000100"}' >"$state_dir/TST-3-slack-thread.json"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_slack_post "TST-3" "$state_dir" "follow up" >/dev/null 2>&1
  grep -q "1700000000.000100" "$capture"
}

# The bot token must never be on curl's argv (visible in ps), only on stdin.
test_token_reaches_curl_on_stdin_not_argv() {
  local state_dir bindir argv
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  argv="$state_dir/.argv"
  SLACK_BOT_TOKEN="xoxb-argvcheck4242" SLACK_CHANNEL="#alerts" FAKE_CURL_ARGV="$argv" \
    PATH="$bindir:$PATH" fleet_slack_post "TST-ARGV" "$state_dir" "hello" >/dev/null 2>&1
  [ -s "$argv" ] || return 1
  ! grep -q 'xoxb-argvcheck4242' "$argv" || return 1
  grep -q '^Authorization: Bearer xoxb-argvcheck4242$' "${argv}.stdin"
}

# GitHub #894: a curl that exits without reading stdin, racing a writer that
# writes late, must not turn a successful send into a transport failure under
# pipefail. The late writer is forced by delaying every printf in a subshell,
# which is what made the old `printf | curl` pipeline take SIGPIPE every time.
test_send_succeeds_when_curl_ignores_stdin_under_pipefail() {
  local state_dir bindir
  state_dir=$(_mktemp_test_dir)
  bindir=$(_mktemp_test_dir)
  cat >"$bindir/curl" <<'STUB'
#!/usr/bin/env bash
printf '{"ok": true, "ts": "1700000000.000894"}'
STUB
  chmod +x "$bindir/curl"
  (
    set -o pipefail
    printf() {
      sleep 0.05
      builtin printf "$@"
    }
    SLACK_BOT_TOKEN="xoxb-sigpipe" SLACK_CHANNEL="#alerts" \
      PATH="$bindir:$PATH" fleet_slack_post "TST-894" "$state_dir" "hello" >/dev/null 2>&1
  )
  grep -q '1700000000.000894' "$state_dir/TST-894-slack-thread.json" 2>/dev/null
}

test_transport_failure_degrades_to_log_only_and_returns_zero() {
  local state_dir bindir out rc
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  out=$(SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_slack_post "TST-4" "$state_dir" "hello" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] && [[ "$out" == *"log-only"* ]] && [ ! -f "$state_dir/TST-4-slack-thread.json" ]
}

test_transport_failure_message_never_leaks_bare_token() {
  local state_dir bindir out
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  out=$(SLACK_BOT_TOKEN="xoxb-supersecret9999" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_slack_post "TST-5" "$state_dir" "hello" 2>&1)
  [[ "$out" != *"xoxb-supersecret9999"* ]]
}

# ── fleet_notify_worker_event ────────────────────────────────────────────────

test_worker_event_includes_ticket_and_exit_fields() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  printf '2026-08-29T00:00:00Z|IMPLEMENT|code|start|working\n' >"$state_dir/TST-6-pipeline.log"
  printf '{"tid": "TST-6", "generation": 1, "pid": 123, "exit_code": 1, "exit_type": "exit", "killed_by_fleet": false, "terminal": false, "action": null, "last_assistant_message": null}' \
    >"$state_dir/TST-6-gen1-exit.json"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_worker_event "TST-6" "$state_dir" "non-terminal-exit" >/dev/null 2>&1
  grep -q "TST-6" "$capture" && grep -q "IMPLEMENT" "$capture" && grep -q "exit" "$capture"
}

test_worker_event_includes_last_assistant_message_when_present() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  printf '{"tid": "TST-7", "generation": 1, "exit_code": 0, "exit_type": "SIGINT", "killed_by_fleet": false, "terminal": false, "last_assistant_message": "need clarification"}' \
    >"$state_dir/TST-7-gen1-exit.json"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_worker_event "TST-7" "$state_dir" "non-terminal-exit" >/dev/null 2>&1
  grep -q "need clarification" "$capture"
}

test_worker_event_renders_elapsed_from_started_at_run_file() {
  # Regression for #199: the run file writes 'started_at' (supervisor.py),
  # so the reader must read that key, not the nonexistent 'timestamp'.
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  printf '{"tid": "TST-9", "pid": 123, "generation": 1, "started_at": "2000-01-01T00:00:00Z", "reason": "dispatch"}' \
    >"$state_dir/TST-9-run.json"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_worker_event "TST-9" "$state_dir" "dead-letter" "orphaned-after-max-restarts" >/dev/null 2>&1
  ! grep -q "elapsed: unknown" "$capture" && grep -Eq 'elapsed: [0-9]+s' "$capture"
}

test_dead_letter_event_includes_reason() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_worker_event "TST-8" "$state_dir" "dead-letter" "orphaned-after-max-restarts" >/dev/null 2>&1
  grep -q "orphaned-after-max-restarts" "$capture"
}

test_notify_call_site_is_scoped_to_dead_letter_branch() {
  # fleet-reconcile.sh must call fleet_notify_worker_event exactly once —
  # inside the dead-letter branch, never on the "done"/clean-completion
  # classification path. GitHub #331: the reason passed is `$dl_reason`,
  # not a hardcoded literal any more — this checks the call passes that
  # variable, and that the variable is itself assigned from
  # `_fleet_dead_letter_reason` just above the call — proof this is still
  # the restart-cap dead-letter branch, not some other call site.
  local reconcile="$LIB_DIR/fleet-reconcile.sh"
  local call_count
  call_count=$(grep -c 'fleet_notify_worker_event "\$tid"' "$reconcile")
  [ "$call_count" -eq 1 ] &&
    grep -B10 'fleet_notify_worker_event "\$tid"' "$reconcile" | grep -q '"\$dl_reason"' &&
    grep -B10 'fleet_notify_worker_event "\$tid"' "$reconcile" | grep -q 'dl_reason=\$(_fleet_dead_letter_reason'
}

# ── fleet_notify_hold (human-hold-protocol) ─────────────────────────────────

_hold_payload() {
  printf '{"schema_version":1,"phase":"APPRAISE","reason":"SCOPE_UNDEFINED","blocks":"notes.md#AC-2","supersedes":"","questions":[{"id":1,"text":"which archive?"},{"id":2,"text":"csv or xlsx?"}],"parse_status":"ok","parse_error":""}'
}

_write_hold_log() {
  local state_dir="$1" tid="$2" held_at="${3:-2026-08-01T00:00:00Z}"
  printf '%s|META|human-hold|waiting|%s\n' "$held_at" "$(_hold_payload)" \
    >"$state_dir/${tid}-pipeline.log"
}

test_hold_created_sends_and_includes_questions() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  _write_hold_log "$state_dir" "TST-10"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-10" "$state_dir" "created" >/dev/null 2>&1
  grep -q "TST-10" "$capture" && grep -q "which archive" "$capture" && grep -q "csv or xlsx" "$capture"
}

test_hold_created_writes_sent_sidecar() {
  local state_dir bindir
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  _write_hold_log "$state_dir" "TST-11"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-11" "$state_dir" "created" >/dev/null 2>&1
  grep -q '"notify_state": "sent"' "$state_dir/TST-11-hold-notify.json"
}

test_hold_created_twice_sends_once() {
  local state_dir bindir capture n
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  _write_hold_log "$state_dir" "TST-12"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-12" "$state_dir" "created" >/dev/null 2>&1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-12" "$state_dir" "created" >/dev/null 2>&1
  [ ! -f "$capture" ]
}

test_hold_restart_does_not_resend() {
  # A fresh sourcing of this library (simulating a daemon restart) reads the
  # same sidecar off disk and must still send nothing for an already-sent hold.
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  _write_hold_log "$state_dir" "TST-13"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-13" "$state_dir" "created" >/dev/null 2>&1
  (
    unset -f fleet_notify_hold fleet_slack_post fleet_notify_worker_event 2>/dev/null
    source "$LIB_DIR/fleet-notify.sh"
    SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
      PATH="$bindir:$PATH" fleet_notify_hold "TST-13" "$state_dir" "created" >/dev/null 2>&1
  )
  [ ! -f "$capture" ]
}

test_hold_transport_failure_marks_failed_and_completes() {
  local state_dir bindir
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  _write_hold_log "$state_dir" "TST-14"
  local rc
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-14" "$state_dir" "created" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && grep -q '"notify_state": "failed"' "$state_dir/TST-14-hold-notify.json"
}

test_hold_failed_send_is_retried_on_a_later_pass() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  _write_hold_log "$state_dir" "TST-15"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-15" "$state_dir" "created" >/dev/null 2>&1
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-15" "$state_dir" "created" >/dev/null 2>&1
  [ -f "$capture" ] && grep -q '"notify_state": "sent"' "$state_dir/TST-15-hold-notify.json"
}

test_hold_no_slack_config_degrades_to_log_line_and_succeeds() {
  local state_dir rc out
  state_dir=$(_mktemp_test_dir)
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  _write_hold_log "$state_dir" "TST-16"
  out=$(fleet_notify_hold "TST-16" "$state_dir" "created" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] && [[ "$out" == *"log-only"* ]]
}

test_hold_escalation_fires_once_at_threshold() {
  local state_dir bindir capture old_held_at
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  old_held_at=$(date -u -d '30 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _write_hold_log "$state_dir" "TST-17" "$old_held_at"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-17" "$state_dir" "escalate" >/dev/null 2>&1
  [ -f "$capture" ] && grep -q '"escalated_at"' "$state_dir/TST-17-hold-notify.json" &&
    ! grep -q '"escalated_at": ""' "$state_dir/TST-17-hold-notify.json"
}

test_hold_escalation_does_not_repeat() {
  local state_dir bindir capture old_held_at
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  old_held_at=$(date -u -d '30 hours ago' +%Y-%m-%dT%H:%M:%SZ)
  _write_hold_log "$state_dir" "TST-18" "$old_held_at"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-18" "$state_dir" "escalate" >/dev/null 2>&1
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-18" "$state_dir" "escalate" >/dev/null 2>&1
  [ ! -f "$capture" ]
}

test_hold_escalation_below_threshold_sends_nothing() {
  local state_dir bindir capture recent_held_at
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  recent_held_at=$(date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%SZ)
  _write_hold_log "$state_dir" "TST-19" "$recent_held_at"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-19" "$state_dir" "escalate" >/dev/null 2>&1
  [ ! -f "$capture" ]
}

test_hold_no_record_is_a_silent_no_op() {
  local state_dir rc
  state_dir=$(_mktemp_test_dir)
  rc=0
  fleet_notify_hold "TST-20" "$state_dir" "created" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ]
}

test_hold_invalid_record_is_a_silent_no_op() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  printf '2026-08-01T00:00:00Z|META|human-hold|waiting|{"schema_version":1,"phase":"APPRAISE","reason":"","blocks":"","supersedes":"","questions":[],"parse_status":"invalid","parse_error":"x"}\n' \
    >"$state_dir/TST-21-pipeline.log"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_hold "TST-21" "$state_dir" "created" >/dev/null 2>&1
  [ ! -f "$capture" ]
}

# ── fleet_notify_gate_stop (terminal-gate-stop-notify) ──────────────────────

test_gate_stop_sends_code_and_detail() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-30" "$state_dir" \
    "ADVERSARIAL_BLOCKED" "3rd consecutive block, iteration cap hit" >/dev/null 2>&1
  grep -q "TST-30" "$capture" && grep -q "ADVERSARIAL_BLOCKED" "$capture" &&
    grep -q "iteration cap hit" "$capture"
}

test_gate_stop_writes_sent_sidecar() {
  local state_dir bindir
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-31" "$state_dir" \
    "EXEC_NO_ARTIFACT" >/dev/null 2>&1
  grep -q '"notify_state": "sent"' "$state_dir/TST-31-gate-stop-notify.json"
}

test_gate_stop_identical_repeat_sends_once() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-32" "$state_dir" \
    "ADVERSARIAL_BLOCKED" "1st consecutive block" >/dev/null 2>&1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-32" "$state_dir" \
    "ADVERSARIAL_BLOCKED" "1st consecutive block" >/dev/null 2>&1
  [ ! -f "$capture" ]
}

test_gate_stop_new_detail_notifies_again() {
  # A later round's gate-stop for the same ticket (same code, new detail —
  # the iteration-cap round hit) is a genuinely new event, not a duplicate.
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-33" "$state_dir" \
    "ADVERSARIAL_BLOCKED" "1st consecutive block" >/dev/null 2>&1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-33" "$state_dir" \
    "ADVERSARIAL_BLOCKED" "3rd consecutive block, iteration cap hit" >/dev/null 2>&1
  [ -f "$capture" ] && grep -q "iteration cap hit" "$capture"
}

test_gate_stop_transport_failure_marks_failed_and_completes() {
  local state_dir bindir rc
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-34" "$state_dir" \
    "EXEC_NO_ARTIFACT" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && grep -q '"notify_state": "failed"' "$state_dir/TST-34-gate-stop-notify.json"
}

test_gate_stop_failed_send_is_retried_on_a_later_pass() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-35" "$state_dir" \
    "EXEC_NO_ARTIFACT" >/dev/null 2>&1
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-35" "$state_dir" \
    "EXEC_NO_ARTIFACT" >/dev/null 2>&1
  [ -f "$capture" ] && grep -q '"notify_state": "sent"' "$state_dir/TST-35-gate-stop-notify.json"
}

test_gate_stop_no_slack_config_degrades_to_log_line_and_succeeds() {
  local rc out state_dir
  state_dir=$(_mktemp_test_dir)
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  out=$(fleet_notify_gate_stop "TST-36" "$state_dir" "EXEC_NO_ARTIFACT" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] && [[ "$out" == *"log-only"* ]]
}

test_gate_stop_empty_code_is_a_silent_no_op() {
  local state_dir rc
  state_dir=$(_mktemp_test_dir)
  rc=0
  fleet_notify_gate_stop "TST-37" "$state_dir" "" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && [ ! -f "$state_dir/TST-37-gate-stop-notify.json" ]
}

test_gate_stop_regression_risk_names_ack_script() (
  _stub_save_comment /dev/null
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-38" "$state_dir" \
    "REGRESSION_RISK_UNACKNOWLEDGED" "reason=unacknowledged; risk=abc123" >/dev/null 2>&1
  # The acknowledgement comes first; the resume line alone would stop again.
  grep -q "bash ~/.claude/skills/lib/regression-ack.sh TST-38" "$capture" &&
    grep -q "own terminal" "$capture" &&
    grep -q "acknowledge the regression risk" "$capture" &&
    ! grep -q "fix the manifest file first" "$capture" &&
    ! grep -q "once the underlying condition is fixed" "$capture"
)

test_gate_stop_regression_record_failed_says_fix_manifest() (
  _stub_save_comment /dev/null
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-39" "$state_dir" \
    "REGRESSION_RISK_UNACKNOWLEDGED" "reason=record-failed; risk=abc123" >/dev/null 2>&1
  grep -q "fix the manifest file first" "$capture" &&
    grep -q "regression-ack.sh TST-39" "$capture"
)

test_gate_stop_other_codes_keep_generic_resume() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-41" "$state_dir" \
    "EXEC_NO_ARTIFACT" >/dev/null 2>&1
  grep -q "once the underlying condition is fixed" "$capture" &&
    ! grep -q "regression-ack" "$capture"
}

# Stub linear-api.sh's save_comment: appends "<tid>\x1f<body>" records to $1,
# or fails when FAKE_SAVE_COMMENT_FAIL=1. Tests using it run in a subshell.
_stub_save_comment() {
  _SAVE_COMMENT_CAPTURE="$1"
  save_comment() {
    [ "${FAKE_SAVE_COMMENT_FAIL:-0}" = "1" ] && return 1
    printf '%s\x1f%s\n---\n' "$1" "$2" >>"$_SAVE_COMMENT_CAPTURE"
  }
}

test_gate_stop_regression_posts_tracker_comment() (
  local state_dir comments
  state_dir=$(_mktemp_test_dir)
  comments="$state_dir/.comments"
  _stub_save_comment "$comments"
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  fleet_notify_gate_stop "TST-42" "$state_dir" \
    "REGRESSION_RISK_UNACKNOWLEDGED" "reason=risk-changed; risk=deadbeef01" >/dev/null 2>&1
  # Posted on the ticket even with no Slack configured; names the script and
  # the reason sentence, never the raw log detail.
  grep -q "^TST-42" "$comments" &&
    grep -q "bash ~/.claude/skills/lib/regression-ack.sh TST-42" "$comments" &&
    grep -q "changed after it was acknowledged" "$comments" &&
    ! grep -q "deadbeef01" "$comments" &&
    grep -q '"comment_state": "posted"' "$state_dir/TST-42-gate-stop-comment.json"
)

test_gate_stop_regression_comment_posted_once() (
  local state_dir comments
  state_dir=$(_mktemp_test_dir)
  comments="$state_dir/.comments"
  _stub_save_comment "$comments"
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  fleet_notify_gate_stop "TST-43" "$state_dir" "REGRESSION_RISK_UNACKNOWLEDGED" "reason=unacknowledged; risk=a1" >/dev/null 2>&1
  fleet_notify_gate_stop "TST-43" "$state_dir" "REGRESSION_RISK_UNACKNOWLEDGED" "reason=unacknowledged; risk=a1" >/dev/null 2>&1
  [ "$(grep -c '^TST-43' "$comments")" -eq 1 ] || return 1
  # A new risk is a new stop: one more comment.
  fleet_notify_gate_stop "TST-43" "$state_dir" "REGRESSION_RISK_UNACKNOWLEDGED" "reason=risk-changed; risk=b2" >/dev/null 2>&1
  [ "$(grep -c '^TST-43' "$comments")" -eq 2 ]
)

test_gate_stop_regression_comment_failure_retries_and_keeps_slack() (
  local state_dir bindir capture comments rc
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  comments="$state_dir/.comments"
  _stub_save_comment "$comments"
  rc=0
  FAKE_SAVE_COMMENT_FAIL=1 SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-44" "$state_dir" \
    "REGRESSION_RISK_UNACKNOWLEDGED" "reason=unacknowledged; risk=c3" >/dev/null 2>&1 || rc=$?
  # A failed comment changes nothing else: Slack still sent, no comment sidecar.
  [ "$rc" -eq 0 ] && [ -f "$capture" ] && [ ! -f "$state_dir/TST-44-gate-stop-comment.json" ] || return 1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-44" "$state_dir" \
    "REGRESSION_RISK_UNACKNOWLEDGED" "reason=unacknowledged; risk=c3" >/dev/null 2>&1
  # The next pass posts the comment and does not resend Slack.
  grep -q "^TST-44" "$comments" && [ ! -f "$capture" ]
)

# control-enforcement E3: in a managed deployment each reason names what ends
# the stop, in the words the script itself prints; no command, and "approve it
# again" only where that is what follows.
test_gate_stop_regression_managed_names_the_repair() (
  local state_dir bindir comments capture reason says lib
  lib="$SCRIPT_DIR/../../../ticket-auto-pipeline/lib"
  bindir=$(_with_stub_path)
  fleet_managed() { return 0; }
  for reason in unacknowledged risk-changed earlier-risk section-removed hand-edit provenance record-failed; do
    state_dir=$(_mktemp_test_dir)
    comments="$state_dir/.comments"
    capture="$state_dir/.capture"
    _stub_save_comment "$comments"
    SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
      PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-46" "$state_dir" \
      "REGRESSION_RISK_UNACKNOWLEDGED" "reason=${reason}; risk=a1" >/dev/null 2>&1
    says=$(source "$lib/regression-risk.sh" && regression_risk_repair TST-46 "$reason")
    [ -n "$says" ] && [ "$says" = "$(_fleet_risk_repair TST-46 "$reason")" ] || return 1
    grep -qF -- "$says" "$comments" || return 1
    # JSON in the capture: up to the first quote or backslash.
    grep -qF -- "${says%%\"*}" "$capture" || return 1
    ! grep -q 'regression-ack.sh\|fleet-dispatch.sh\|then Decisions' "$comments" "$capture" || return 1
  done
  [[ "$(_fleet_risk_reason 'reason=do-this-now; risk=x')" == "" ]]
)

# control-enforcement E3: the person answered already; the text says so and
# names no command.
test_gate_stop_reconcile_not_finished() (
  local state_dir bindir capture
  bindir=$(_with_stub_path)
  state_dir=$(_mktemp_test_dir)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_stop "TST-47" "$state_dir" \
    "RECONCILE_NOT_FINISHED" "x" >/dev/null 2>&1
  grep -qF "Start TST-47 again in the dashboard. You do not have to answer again." "$capture" || return 1
  ! grep -q 'fleet-dispatch.sh' "$capture"
)

test_gate_stop_other_codes_post_no_comment() (
  local state_dir comments
  state_dir=$(_mktemp_test_dir)
  comments="$state_dir/.comments"
  _stub_save_comment "$comments"
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  fleet_notify_gate_stop "TST-45" "$state_dir" "EXEC_NO_ARTIFACT" >/dev/null 2>&1
  [ ! -f "$comments" ] && [ ! -f "$state_dir/TST-45-gate-stop-comment.json" ]
)

# control-state-split, slice 8: with the control directory set, the "already
# sent" marks are there, whatever state directory the caller names. A hold
# notified from one caller gets no second notice from another, and a stop
# gets no second tracker comment; nothing is written in either caller's
# own directory.
test_split_hold_notified_once_whatever_the_callers_directory() (
  local ctl dir_a dir_b bindir capture comments
  ctl=$(_mktemp_test_dir)
  dir_a=$(_mktemp_test_dir)
  dir_b=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$ctl/.capture"
  comments="$ctl/.comments"
  _stub_save_comment "$comments"
  export FLEET_CONTROL_STATE_DIR="$ctl"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-90" "$dir_a" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  [ -f "$capture" ] || return 1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-90" "$dir_b" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  [ ! -f "$capture" ] || return 1
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  fleet_notify_gate_stop "TST-90" "$dir_a" "REGRESSION_RISK_UNACKNOWLEDGED" "reason=unacknowledged; risk=a1" >/dev/null 2>&1
  fleet_notify_gate_stop "TST-90" "$dir_b" "REGRESSION_RISK_UNACKNOWLEDGED" "reason=unacknowledged; risk=a1" >/dev/null 2>&1
  [ "$(grep -c '^TST-90' "$comments")" -eq 1 ] || return 1
  [ -f "$ctl/TST-90-gate-held-notify.json" ] &&
    [ -f "$ctl/TST-90-gate-stop-comment.json" ] &&
    [ -z "$(find "$dir_a" "$dir_b" -mindepth 1 -name 'TST-90-*' 2>/dev/null)" ]
)

test_gate_held_sends_approval_prompt() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-40" "$state_dir" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  # The prompt names the command a person runs in a terminal, not the
  # /ticket-approve skill (which only prints that command).
  grep -q "TST-40" "$capture" &&
    grep -q "bash ~/.claude/skills/ticket-approve/approve.sh TST-40" "$capture" &&
    grep -q "own terminal" "$capture" &&
    ! grep -q "/ticket-approve TST-40" "$capture"
}

# The no-browser switch (VERIFY_NO_BROWSER): no approval ends that hold, so
# the message names no approve command. fleetd passes the hold's sentence;
# fleet-reconcile.sh passes the log, whose last hold line decides.
test_gate_held_no_browser_by_sentence_names_no_approval() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-45" "$state_dir" \
    "2026-09-11T07:35:16Z" "$_FLEET_NO_BROWSER_WHY" "hold:TST-45:g0:a0" >/dev/null 2>&1
  grep -q "TST-45" "$capture" &&
    grep -q "is held and waits for a person" "$capture" &&
    grep -q "VERIFY_NO_BROWSER=true" "$capture" &&
    grep -q "nothing to approve" "$capture" &&
    ! grep -q "approve.sh" "$capture" &&
    ! grep -q "needs your approval" "$capture"
}

test_gate_held_no_browser_by_log_names_no_approval() {
  local state_dir bindir capture log
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  log="$state_dir/TST-46-pipeline.log"
  {
    echo "2026-09-11T07:00:00Z|GATE|gate|fail|held: complex ticket"
    echo "2026-09-11T07:35:16Z|GATE|gate|fail|held: verify needs a browser (mode=browser, unplaced) — note"
  } >"$log"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-46" "$state_dir" \
    "2026-09-11T07:35:16Z" "" "" "$log" >/dev/null 2>&1
  grep -q "is held and waits for a person" "$capture" &&
    grep -q "host with a browser" "$capture" &&
    ! grep -q "approve.sh" "$capture"
}

test_gate_held_other_last_hold_keeps_the_approval_prompt() {
  local state_dir bindir capture log
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  log="$state_dir/TST-47-pipeline.log"
  {
    echo "2026-09-11T07:00:00Z|GATE|gate|fail|held: verify needs a browser (mode=browser, signal) — note"
    echo "2026-09-11T07:35:16Z|GATE|gate|fail|held: manual mode"
  } >"$log"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-47" "$state_dir" \
    "2026-09-11T07:35:16Z" "" "" "$log" >/dev/null 2>&1
  grep -q "needs your approval" "$capture" &&
    grep -q "approve.sh TST-47" "$capture"
}

test_gate_held_writes_sent_sidecar() {
  local state_dir bindir
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-41" "$state_dir" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  grep -q '"notify_state": "sent"' "$state_dir/TST-41-gate-held-notify.json"
}

test_gate_held_identical_repeat_sends_once() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-42" "$state_dir" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-42" "$state_dir" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  [ ! -f "$capture" ]
}

test_gate_held_new_generation_notifies_again() {
  # A fresh hold (re-approved, re-held on a later generation) carries a new
  # outcome-line timestamp — a genuinely new event, not a duplicate.
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-43" "$state_dir" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-43" "$state_dir" \
    "2026-09-12T09:00:00Z" >/dev/null 2>&1
  [ -f "$capture" ]
}

test_gate_held_transport_failure_marks_failed_and_completes() {
  local state_dir bindir rc
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-44" "$state_dir" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && grep -q '"notify_state": "failed"' "$state_dir/TST-44-gate-held-notify.json"
}

test_gate_held_failed_send_is_retried_on_a_later_pass() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-45" "$state_dir" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-45" "$state_dir" \
    "2026-09-11T07:35:16Z" >/dev/null 2>&1
  [ -f "$capture" ] && grep -q '"notify_state": "sent"' "$state_dir/TST-45-gate-held-notify.json"
}

test_gate_held_uses_given_reason_sentence() {
  # gate-hold-notify: fleetd passes a plain sentence for the hold reason.
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-47" "$state_dir" \
    "3@2026-09-11T07:35:16Z" "The pipeline runs in manual mode." >/dev/null 2>&1
  grep -q "The pipeline runs in manual mode." "$capture" &&
    ! grep -q "Complex ticket held" "$capture" &&
    grep -q "approve.sh TST-47" "$capture"
}

test_gate_held_key_is_latest_gate_held_record() {
  local state_dir outbox key
  state_dir=$(_mktemp_test_dir)
  outbox="$state_dir/TST-48-outbox.jsonl"
  {
    echo '{"seq":1,"ts":"2026-09-11T07:00:00Z","event":"gate-held","data":{}}'
    echo 'not json'
    echo '{"seq":2,"ts":"2026-09-11T07:05:00Z","event":"gate-released","data":{}}'
    echo '{"seq":3,"ts":"2026-09-11T07:10:00Z","event":"gate-held","data":{}}'
  } >"$outbox"
  key=$(_fleet_gate_held_key "$outbox")
  [ "$key" = "3@2026-09-11T07:10:00Z" ] &&
    [ -z "$(_fleet_gate_held_key "$state_dir/missing.jsonl")" ]
}

# A minimal fleetd store with one gate row (follow-up to #847).
_gate_held_seed_store() {
  python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE IF NOT EXISTS tickets (tid TEXT PRIMARY KEY, held INTEGER, hold_kind TEXT, hold_id TEXT)")
c.execute("INSERT OR REPLACE INTO tickets VALUES (?, ?, ?, ?)", (sys.argv[2], int(sys.argv[3]), "gate", sys.argv[4]))
c.commit()
' "$1/fleet-state.db" "$2" "$3" "$4"
}

test_gate_held_same_open_hold_new_key_sends_once() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  _gate_held_seed_store "$state_dir" TST-49 1 "hold:TST-49:g0:a0"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-49" "$state_dir" \
    "hold:hold:TST-49:g0:a0" "why" "hold:TST-49:g0:a0" >/dev/null 2>&1
  [ -f "$capture" ] || return 1
  grep -q '"hold_id": "hold:TST-49:g0:a0"' "$state_dir/TST-49-gate-held-notify.json" || return 1
  rm -f "$capture"
  # The reconcile path, later, under the outcome-line key: same open hold.
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-49" "$state_dir" \
    "2026-09-23T00:05:00Z" >/dev/null 2>&1
  [ ! -f "$capture" ] || return 1
  # Released: a new key is a new hold and is sent.
  _gate_held_seed_store "$state_dir" TST-49 0 ""
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-49" "$state_dir" \
    "2026-09-24T00:00:00Z" >/dev/null 2>&1
  [ -f "$capture" ]
}

test_gate_held_no_store_new_key_sends_again() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-50" "$state_dir" \
    "hold:hold:TST-50:g0:a0" "why" "hold:TST-50:g0:a0" >/dev/null 2>&1
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "TST-50" "$state_dir" \
    "2026-09-23T00:05:00Z" >/dev/null 2>&1
  [ -f "$capture" ]
}

# ── the question in the message (one-approval-action D10) ───────────────────

_AXES_LOG_LINE='2026-11-01T08:00:01Z|META|complexity-axes|info|{"class":"complex","sweep":2,"blast":3,"axes":[{"name":"multi-service","weight":2},{"name":"blast-radius","weight":3}],"source":"blast-escalation"}'

# _held_send <tid> <state_dir> <capture> [<why> [<hold> [<log>]]] — one send.
_held_send() {
  local tid="$1" state_dir="$2" capture="$3" bindir
  shift 3
  bindir=$(_with_stub_path)
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_gate_held "$tid" "$state_dir" \
    "2026-11-01T08:00:05Z" "$@" >/dev/null 2>&1
}

# No reason given: the hold is not always a complex ticket.
test_gate_held_no_reason_uses_generic_sentence() {
  local state_dir capture
  state_dir=$(_mktemp_test_dir)
  capture="$state_dir/.capture"
  _held_send "TST-60" "$state_dir" "$capture"
  grep -q "waiting for a person" "$capture" &&
    ! grep -q "Complex ticket held" "$capture"
}

test_gate_held_log_file_adds_the_question() {
  local state_dir capture log
  state_dir=$(_mktemp_test_dir)
  capture="$state_dir/.capture"
  log="$state_dir/TST-61-pipeline.log"
  {
    echo "$_AXES_LOG_LINE"
    echo '2026-11-01T08:00:02Z|GATE|gate|fail|held: complex ticket'
  } >"$log"
  (
    unset CLAUDE_SKILLS_LIB
    _held_send "TST-61" "$state_dir" "$capture" "" "" "$log"
  )
  grep -q "waiting for a person" "$capture" &&
    grep -q "Complex because of: multi-service (2), blast-radius (3)\." "$capture" &&
    [ "$(grep -o '[A-Za-z0-9_./~-]*\.sh' "$capture" | sort -u | wc -l)" -eq 1 ] &&
    grep -q "bash ~/.claude/skills/ticket-approve/approve.sh TST-61" "$capture"
}

# No axes line, a hold that is not an approval hold, no log file: the
# message is the one sent with no log at all.
test_gate_held_no_question_leaves_message_alone() {
  local state_dir base log c
  state_dir=$(_mktemp_test_dir)
  base="$state_dir/.base"
  _held_send "TST-62" "$state_dir" "$base"
  log="$state_dir/TST-62-pipeline.log"
  echo '2026-11-01T08:00:02Z|GATE|gate|fail|held: complex ticket' >"$log"
  for c in a b c; do
    rm -f "$state_dir/TST-62-gate-held-notify.json" "$state_dir/TST-62-slack-thread.json"
    case "$c" in
    a) : ;;
    b) printf '%s\n%s\n' "$_AXES_LOG_LINE" '2026-11-01T08:00:02Z|GATE|gate|fail|held: content quality score 20 < 40' >"$log" ;;
    c) log="$state_dir/missing.log" ;;
    esac
    (
      unset CLAUDE_SKILLS_LIB
      _held_send "TST-62" "$state_dir" "$state_dir/.cap-$c" "" "" "$log"
    )
    cmp -s "$base" "$state_dir/.cap-$c" || {
      echo "case $c differs from the message with no log" >&2
      return 1
    }
  done
}

# A script that exits non-zero, or prints text outside the fixed charset,
# adds nothing. (The 5 s timeout is not exercised here.)
test_gate_held_bad_script_leaves_message_alone() {
  local state_dir base log lib c
  state_dir=$(_mktemp_test_dir)
  base="$state_dir/.base"
  _held_send "TST-63" "$state_dir" "$base"
  log="$state_dir/TST-63-pipeline.log"
  printf '%s\n%s\n' "$_AXES_LOG_LINE" '2026-11-01T08:00:02Z|GATE|gate|fail|held: complex ticket' >"$log"
  lib=$(_mktemp_test_dir)
  for c in fail text; do
    rm -f "$state_dir/TST-63-gate-held-notify.json" "$state_dir/TST-63-slack-thread.json"
    if [ "$c" = "fail" ]; then
      printf '#!/usr/bin/env bash\necho "Complex because of: multi-service (2)."\nexit 1\n' >"$lib/hold-question.sh"
    else
      printf '#!/usr/bin/env bash\necho "Approve now <https://example.invalid|here> `x`"\n' >"$lib/hold-question.sh"
    fi
    CLAUDE_SKILLS_LIB="$lib" _held_send "TST-63" "$state_dir" "$state_dir/.cap-$c" "" "" "$log"
    cmp -s "$base" "$state_dir/.cap-$c" || {
      echo "case $c changed the message" >&2
      return 1
    }
  done
}

# The script gets no variable it could write through, and does not write.
test_gate_held_question_runs_with_a_clean_environment() {
  local state_dir log lib seen
  state_dir=$(_mktemp_test_dir)
  log="$state_dir/TST-64-pipeline.log"
  echo '2026-11-01T08:00:02Z|GATE|gate|fail|held: complex ticket' >"$log"
  lib=$(_mktemp_test_dir)
  seen="$lib/seen"
  # shellcheck disable=SC2016  # the stub's own variables
  printf '#!/usr/bin/env bash\nenv | cut -d= -f1 | sort >"%s"\necho "$*" >>"%s"\n' "$seen" "$seen" >"$lib/hold-question.sh"
  CLAUDE_SKILLS_LIB="$lib" LOG_FILE="$log" TAP_LOG="$log" HB_LOG_FILE="$log" \
    FLEET_GENERATION=3 FLEET_WORKER_PID=1 FLEET_PIPELINE_LOG_DIR="$state_dir" \
    _held_send "TST-64" "$state_dir" "$state_dir/.cap" "" "" "$log"
  [ -f "$seen" ] || return 1
  ! grep -qxE 'LOG_FILE|TAP_LOG|HB_LOG_FILE|FLEET_GENERATION|FLEET_WORKER_PID|FLEET_PIPELINE_LOG_DIR|SLACK_BOT_TOKEN|CLAUDE_SKILLS_LIB' "$seen" &&
    grep -qx "text TST-64 auto $log" "$seen"
}

test_gate_held_no_slack_config_degrades_to_log_line_and_succeeds() {
  local rc out state_dir
  state_dir=$(_mktemp_test_dir)
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  out=$(fleet_notify_gate_held "TST-46" "$state_dir" "2026-09-11T07:35:16Z" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] && [[ "$out" == *"log-only"* ]]
}

# ── fleet_notify_readiness (dor-readiness-gate-foundation task 7.10) ───────

test_readiness_stale_sends_one_notification() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-50" "$state_dir" "stale" >/dev/null 2>&1
  grep -q "TST-50" "$capture" && grep -q "not-ready" "$capture"
}

test_readiness_stale_writes_sent_sidecar() {
  local state_dir bindir
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-51" "$state_dir" "stale" >/dev/null 2>&1
  python3 -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get('stale')=='sent' else 1)" \
    "$state_dir/TST-51-readiness-notify.json"
}

test_readiness_stale_twice_sends_once() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-52" "$state_dir" "stale" >/dev/null 2>&1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-52" "$state_dir" "stale" >/dev/null 2>&1
  [ ! -f "$capture" ]
}

# A ticket can be BOTH stale and blocking a sibling — each reason's own
# "sent" state must survive the other reason's write, since both share one
# sidecar file keyed by reason.
test_readiness_both_reasons_independently_tracked() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-53" "$state_dir" "stale" >/dev/null 2>&1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-53" "$state_dir" "blocking-sibling" >/dev/null 2>&1
  [ -f "$capture" ] && grep -q "blocking a dependent" "$capture" &&
    python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d.get('stale') == 'sent' and d.get('blocking-sibling') == 'sent' else 1)
" "$state_dir/TST-53-readiness-notify.json"
}

test_readiness_transport_failure_marks_failed_and_completes() {
  local state_dir bindir
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  local rc
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-54" "$state_dir" "stale" >/dev/null 2>&1
  rc=$?
  [ "$rc" -eq 0 ] && python3 -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get('stale')=='failed' else 1)" \
    "$state_dir/TST-54-readiness-notify.json"
}

test_readiness_failed_send_is_retried_on_a_later_pass() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-55" "$state_dir" "stale" >/dev/null 2>&1
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-55" "$state_dir" "stale" >/dev/null 2>&1
  [ -f "$capture" ] && python3 -c "import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get('stale')=='sent' else 1)" \
    "$state_dir/TST-55-readiness-notify.json"
}

test_readiness_no_slack_config_degrades_to_log_line_and_succeeds() {
  local rc out state_dir
  state_dir=$(_mktemp_test_dir)
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  out=$(fleet_notify_readiness "TST-56" "$state_dir" "stale" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] && [[ "$out" == *"log-only"* ]]
}

test_readiness_blocking_sibling_sends_notification() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-57" "$state_dir" "blocking-sibling" >/dev/null 2>&1
  grep -q "TST-57" "$capture" && grep -q "blocking a dependent" "$capture"
}

test_readiness_unknown_reason_rejected() {
  local state_dir out rc
  state_dir=$(_mktemp_test_dir)
  out=$(fleet_notify_readiness "TST-58" "$state_dir" "bogus" 2>&1)
  rc=$?
  [ "$rc" -eq 1 ] && [[ "$out" == *"unknown reason"* ]]
}

# ── score/gaps reporting (dor-quality-score task 8.8) — reported only ──────

test_readiness_message_includes_score_and_gaps_when_cached() {
  local state_dir bindir capture repos_root
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  repos_root=$(_mktemp_test_dir)
  REPOS_ROOT="$repos_root" write_ticket_manifest "TST-59" "INIT-1" "feature" '[]'
  REPOS_ROOT="$repos_root" set_ticket_readiness "TST-59" "not-ready" '["AC_VAGUE"]' '[]' \
    '{"score": 41, "gaps": ["requirement_completeness", "deep_scope_ambiguity"]}'
  REPOS_ROOT="$repos_root" SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-59" "$state_dir" "stale" >/dev/null 2>&1
  grep -q "score: 41" "$capture" && grep -q "requirement_completeness,deep_scope_ambiguity" "$capture"
}

test_readiness_message_includes_semantic_and_disputed_when_cached() {
  local state_dir bindir capture repos_root
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  repos_root=$(_mktemp_test_dir)
  REPOS_ROOT="$repos_root" write_ticket_manifest "TST-61" "INIT-1" "feature" '[]'
  REPOS_ROOT="$repos_root" set_ticket_readiness "TST-61" "not-ready" '["AC_VAGUE"]' '[]'
  local sem
  sem=$(jq -nc '{evaluator:"dor-semantic-v1",
    findings:[{code:"SCOPE_AMBIGUOUS", dimension:"scope", severity:"blocking",
               quote:"q", detail:"d", verified:true}],
    audit:[{code:"AC_VAGUE", verdict:"disputed", reason:"AC-4 already qualifies this"}]}')
  REPOS_ROOT="$repos_root" set_ticket_semantic "TST-61" "$sem"
  REPOS_ROOT="$repos_root" SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-61" "$state_dir" "stale" >/dev/null 2>&1
  grep -q "semantic: SEMANTIC_SCOPE" "$capture" &&
    grep -q "AC_VAGUE (AC-4 already qualifies this)" "$capture" &&
    grep -q 'waive: dor-check.sh --waive TST-61 AC_VAGUE' "$capture"
}

# planner-refinement-convergence task 5.2: a disputed code that the audit
# demoted (a key of ready.demoted) gets no waive hint; an undemoted dispute
# keeps its hint.
test_readiness_message_drops_waive_hint_for_demoted_code() {
  local state_dir bindir capture repos_root
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  repos_root=$(_mktemp_test_dir)
  REPOS_ROOT="$repos_root" write_ticket_manifest "TST-62" "INIT-1" "feature" '[]'
  REPOS_ROOT="$repos_root" set_ticket_readiness "TST-62" "not-ready" '["AC_VAGUE", "NAV_PATH_MISSING"]' '[]' \
    '{"body_hash": "sha256:x"}'
  local sem
  sem=$(jq -nc '{evaluator:"dor-semantic-v1",
    audit:[{code:"AC_VAGUE", verdict:"disputed", reason:"AC-4 already qualifies this"},
           {code:"NAV_PATH_MISSING", verdict:"disputed", reason:"nav is in the intro"}]}')
  REPOS_ROOT="$repos_root" set_ticket_semantic "TST-62" "$sem"
  REPOS_ROOT="$repos_root" set_ticket_demotions "TST-62" \
    '{"AC_VAGUE":{"by":"dor-semantic-audit","reason":"AC-4 already qualifies this","quote":"q","body_hash":"sha256:x","evaluator":"dor-semantic-v1"}}' || return 1
  REPOS_ROOT="$repos_root" SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-62" "$state_dir" "stale" >/dev/null 2>&1
  ! grep -q 'waive TST-62 AC_VAGUE' "$capture" &&
    grep -q 'waive: dor-check.sh --waive TST-62 NAV_PATH_MISSING' "$capture"
}

test_readiness_message_has_no_score_when_uncached() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_readiness "TST-60" "$state_dir" "stale" >/dev/null 2>&1
  ! grep -q "score:" "$capture"
}

# ── fleet_notify_epic_walkthrough (epic-walkthrough) ────────────────────────

test_walkthrough_text_is_fixed_text_plus_epic_id() {
  local out expected
  out=$(fleet_epic_walkthrough_text "TST-900")
  expected='Every ticket of TST-900 is Done. To watch the epic as one film, run from the tickets root: `bash ~/.claude/skills/lib/record-stitch.sh video --epic TST-900`. It builds the video when usable frames exist.'
  [ "$out" = "$expected" ] || return 1
  [[ "$out" == *"record-stitch.sh video --epic TST-900"* ]] &&
    [[ "$out" == *"when usable frames exist"* ]] &&
    [[ "$out" != *"artifacts/recordings"* ]] && [[ "$out" != *".png"* ]] &&
    [[ "$out" != *"manifest.jsonl"* ]]
}

test_walkthrough_sends_the_text_and_marks() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_epic_walkthrough "TST-900" "$state_dir" 3 >/dev/null 2>&1
  [ "$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['text'])" "$capture")" = \
    "$(fleet_epic_walkthrough_text "TST-900")" ] || return 1
  python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
assert d['children'] == 3 and d['claimed_at'], d
" "$state_dir/TST-900-walkthrough-notify.json"
}

test_walkthrough_twice_sends_once() {
  local state_dir bindir capture
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  capture="$state_dir/.capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_epic_walkthrough "TST-901" "$state_dir" 2 >/dev/null 2>&1
  [ -f "$capture" ] || return 1
  rm -f "$capture"
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_CAPTURE="$capture" \
    PATH="$bindir:$PATH" fleet_notify_epic_walkthrough "TST-901" "$state_dir" 2 >/dev/null 2>&1
  [ ! -f "$capture" ]
}

# The claim is a noclobber write: a second write is refused and the first
# mark is left as it was.
test_walkthrough_claim_refuses_second_write() {
  local state_dir before rc=0
  state_dir=$(_mktemp_test_dir)
  fleet_epic_walkthrough_claim "TST-902" "$state_dir" 2 || return 1
  before=$(cat "$state_dir/TST-902-walkthrough-notify.json")
  fleet_epic_walkthrough_claim "TST-902" "$state_dir" 5 || rc=$?
  [ "$rc" -eq 1 ] && [ "$(cat "$state_dir/TST-902-walkthrough-notify.json")" = "$before" ]
}

# Eight processes claim the same epic at once: exactly one wins.
test_walkthrough_concurrent_claims_one_winner() {
  local state_dir i wins
  state_dir=$(_mktemp_test_dir)
  for i in 1 2 3 4 5 6 7 8; do
    (fleet_epic_walkthrough_claim "TST-903" "$state_dir" 2 && echo win >"$state_dir/wins.$i") &
  done
  wait
  wins=$(cat "$state_dir"/wins.* 2>/dev/null | grep -c win || true)
  [ "$wins" = "1" ]
}

test_walkthrough_claim_refuses_a_bad_epic_id() {
  local state_dir rc=0
  state_dir=$(_mktemp_test_dir)
  fleet_epic_walkthrough_claim "../TST-904" "$state_dir" 1 || rc=$?
  [ "$rc" -eq 1 ] && [ -z "$(ls -A "$state_dir")" ]
}

test_walkthrough_no_slack_config_logs_and_still_marks() {
  local state_dir out rc
  state_dir=$(_mktemp_test_dir)
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  out=$(fleet_notify_epic_walkthrough "TST-905" "$state_dir" 2 2>&1)
  rc=$?
  [ "$rc" -eq 0 ] && [[ "$out" == *"log-only"* ]] &&
    [[ "$out" == *"record-stitch.sh video --epic TST-905"* ]] &&
    [ -s "$state_dir/TST-905-walkthrough-notify.json" ]
}

test_walkthrough_transport_failure_keeps_the_mark() {
  local state_dir bindir rc=0
  state_dir=$(_mktemp_test_dir)
  bindir=$(_with_stub_path)
  SLACK_BOT_TOKEN="xoxb-test" SLACK_CHANNEL="#alerts" FAKE_CURL_MODE="fail" \
    PATH="$bindir:$PATH" fleet_notify_epic_walkthrough "TST-906" "$state_dir" 2 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && [ -s "$state_dir/TST-906-walkthrough-notify.json" ]
}

# ── dispatch ─────────────────────────────────────────────────────────────

FILTER="${1:-}"
for fn in \
  test_missing_config_degrades_to_log_only \
  test_success_persists_thread_ts \
  test_follow_up_reuses_stored_thread_ts \
  test_transport_failure_degrades_to_log_only_and_returns_zero \
  test_token_reaches_curl_on_stdin_not_argv \
  test_send_succeeds_when_curl_ignores_stdin_under_pipefail \
  test_transport_failure_message_never_leaks_bare_token \
  test_worker_event_includes_ticket_and_exit_fields \
  test_worker_event_includes_last_assistant_message_when_present \
  test_worker_event_renders_elapsed_from_started_at_run_file \
  test_dead_letter_event_includes_reason \
  test_notify_call_site_is_scoped_to_dead_letter_branch \
  test_hold_created_sends_and_includes_questions \
  test_hold_created_writes_sent_sidecar \
  test_hold_created_twice_sends_once \
  test_hold_restart_does_not_resend \
  test_hold_transport_failure_marks_failed_and_completes \
  test_hold_failed_send_is_retried_on_a_later_pass \
  test_hold_no_slack_config_degrades_to_log_line_and_succeeds \
  test_hold_escalation_fires_once_at_threshold \
  test_hold_escalation_does_not_repeat \
  test_hold_escalation_below_threshold_sends_nothing \
  test_hold_no_record_is_a_silent_no_op \
  test_hold_invalid_record_is_a_silent_no_op \
  test_gate_stop_sends_code_and_detail \
  test_gate_stop_writes_sent_sidecar \
  test_gate_stop_identical_repeat_sends_once \
  test_gate_stop_new_detail_notifies_again \
  test_gate_stop_transport_failure_marks_failed_and_completes \
  test_gate_stop_failed_send_is_retried_on_a_later_pass \
  test_gate_stop_no_slack_config_degrades_to_log_line_and_succeeds \
  test_gate_stop_empty_code_is_a_silent_no_op \
  test_gate_stop_regression_risk_names_ack_script \
  test_gate_stop_regression_record_failed_says_fix_manifest \
  test_gate_stop_other_codes_keep_generic_resume \
  test_gate_stop_regression_posts_tracker_comment \
  test_gate_stop_regression_comment_posted_once \
  test_gate_stop_regression_managed_names_the_repair \
  test_gate_stop_reconcile_not_finished \
  test_gate_stop_regression_comment_failure_retries_and_keeps_slack \
  test_gate_stop_other_codes_post_no_comment \
  test_split_hold_notified_once_whatever_the_callers_directory \
  test_gate_held_sends_approval_prompt \
  test_gate_held_writes_sent_sidecar \
  test_gate_held_identical_repeat_sends_once \
  test_gate_held_new_generation_notifies_again \
  test_gate_held_transport_failure_marks_failed_and_completes \
  test_gate_held_failed_send_is_retried_on_a_later_pass \
  test_gate_held_no_slack_config_degrades_to_log_line_and_succeeds \
  test_gate_held_uses_given_reason_sentence \
  test_gate_held_key_is_latest_gate_held_record \
  test_gate_held_same_open_hold_new_key_sends_once \
  test_gate_held_no_store_new_key_sends_again \
  test_gate_held_no_reason_uses_generic_sentence \
  test_gate_held_log_file_adds_the_question \
  test_gate_held_no_question_leaves_message_alone \
  test_gate_held_no_browser_by_sentence_names_no_approval \
  test_gate_held_no_browser_by_log_names_no_approval \
  test_gate_held_other_last_hold_keeps_the_approval_prompt \
  test_gate_held_bad_script_leaves_message_alone \
  test_gate_held_question_runs_with_a_clean_environment \
  test_readiness_stale_sends_one_notification \
  test_readiness_stale_writes_sent_sidecar \
  test_readiness_stale_twice_sends_once \
  test_readiness_both_reasons_independently_tracked \
  test_readiness_transport_failure_marks_failed_and_completes \
  test_readiness_failed_send_is_retried_on_a_later_pass \
  test_readiness_no_slack_config_degrades_to_log_line_and_succeeds \
  test_readiness_blocking_sibling_sends_notification \
  test_readiness_message_includes_score_and_gaps_when_cached \
  test_readiness_message_includes_semantic_and_disputed_when_cached \
  test_readiness_message_drops_waive_hint_for_demoted_code \
  test_readiness_message_has_no_score_when_uncached \
  test_readiness_unknown_reason_rejected \
  test_walkthrough_text_is_fixed_text_plus_epic_id \
  test_walkthrough_sends_the_text_and_marks \
  test_walkthrough_twice_sends_once \
  test_walkthrough_claim_refuses_second_write \
  test_walkthrough_concurrent_claims_one_winner \
  test_walkthrough_claim_refuses_a_bad_epic_id \
  test_walkthrough_no_slack_config_logs_and_still_marks \
  test_walkthrough_transport_failure_keeps_the_mark; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
