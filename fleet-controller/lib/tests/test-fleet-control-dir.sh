#!/usr/bin/env bash
# test-fleet-control-dir.sh — the control and exchange directory helpers of
# lib/fleet-config.sh (control-state-split), and the notifier's own state
# directory helper in lib/fleet-notify.sh.
#
# 1. FLEET_CONTROL_STATE_DIR unset: every helper prints today's state
#    directory and every per-kind path is the old one. (The gate is on since
#    the start-up refusals exist; _off redefines it to hold the branch
#    before the flip, which the case table's live=0 rows still name.)
# 2. The shared case table (fleetd/tests/fixtures/state-files/root-cases.tsv),
#    which fleetd/tests/test_control_state.py runs against the Python resolver.
# 3. Laptop use: `set -u`, no fleetd, no state directory.
# Each case runs in a subshell with its own temporary directory.
# Usage: bash test-fleet-control-dir.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CASES="$LIB_DIR/../fleetd/tests/fixtures/state-files/root-cases.tsv"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if ("$@") 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# _sandbox — sets R (the temporary root, with the directories the case table
# names) and cds into it. Subshell only.
_sandbox() {
  R=$(cd "$(mktemp -d)" && pwd -P)
  mkdir -p "$R/state" "$R/ws" "$R/ctl" "$R/xch" "$R/logs" "$R/other" "$R/repos/.ticket-auto"
  ln -s "$R/ctl" "$R/ctl-link"
  ln -s "$R/xch" "$R/xch-link"
  unset FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR FLEET_WORKER_EXCHANGE_DIR
  unset FLEET_PIPELINE_LOG_DIR STATE_ROOT_STRICT FLEETD_WORKSPACE
  export REPOS_ROOT="$R/repos"
  cd "$R"
  trap 'rm -rf "$R"' EXIT
}

_load() {
  # shellcheck source=/dev/null
  source "$LIB_DIR/fleet-config.sh"
}

# _eq GOT WANT — ends the case's subshell on a difference. (`_run` calls a
# case inside `if`, where `set -e` is off, so a bare failing line would not.)
_eq() {
  [ "$1" = "$2" ] || {
    echo "want [$2] got [$1]" >&2
    exit 1
  }
}

# The branch before the flip, for comparison.
_off() {
  _fleet_control_state_live() { return 1; }
}

# ── The gate, and the branch before it ───────────────────────────────────────

test_live_is_on() {
  _sandbox
  _load
  _fleet_control_state_live
}

test_exchange_setting_alone_is_today() {
  _sandbox
  _load
  export FLEET_STATE_DIR="$R/state" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  _eq "$(_fleet_state_dir "$R/ws")" "$R/state"
  _eq "$(_fleet_control_dir "$R/ws")" "$R/state"
  _eq "$(_fleet_exchange_dir T-1 "$R/ws")" "$R/state"
  _eq "$(_fleet_stop_file T-1 pinger "$R/ws")" "$R/state/ticket-auto-T-1-pinger-stop"
}

test_state_dir_is_the_control_dir_when_set() {
  _sandbox
  _load
  export FLEET_STATE_DIR="$R/state" FLEET_CONTROL_STATE_DIR="$R/ctl/"
  _eq "$(_fleet_state_dir "$R/ws")" "$R/ctl"
  _eq "$(_fleet_state_dir_before "$R/ws")" "$R/state"
  _eq "$(_fleet_fence_file T-1 "$R/ws")" "$R/ctl/T-1-fence"
  _eq "$(_fleet_run_file T-1 "$R/ws")" "$R/ctl/T-1-run.json"
  # A value that is not absolute is not used: the directory used before.
  export FLEET_CONTROL_STATE_DIR="relative"
  _eq "$(_fleet_state_dir "$R/ws")" "$R/state"
}

test_exchange_dir_refuses_a_name_that_is_not_a_ticket_id() {
  _sandbox
  _load
  export FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  local bad out rc
  for bad in ".." "a/b" "."; do
    rc=0
    out=$(_fleet_exchange_dir "$bad" "$R/ws" 2>/dev/null) || rc=$?
    { [ "$rc" -eq 1 ] && [ -z "$out" ]; } || exit 1
  done
}

test_settings_change_nothing() {
  _sandbox
  _load
  _off
  export FLEET_STATE_DIR="$R/state"
  export FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  _eq "$(_fleet_control_dir "$R/ws")" "$R/state"
  _eq "$(_fleet_control_dir_or "$R/ws")" "$R/ws"
  _eq "$(_fleet_exchange_dir T-1 "$R/ws")" "$R/state"
  _eq "$(_fleet_stop_file T-1 pinger "$R/ws")" "$R/state/ticket-auto-T-1-pinger-stop"
  _eq "$(_fleet_stop_file T-1 watchdog "$R/ws")" "$R/state/ticket-auto-T-1-watchdog-stop"
}

test_a_broken_setting_is_not_looked_at() {
  _sandbox
  _load
  _off
  export FLEET_CONTROL_STATE_DIR="relative/ctl"
  _eq "$(_fleet_control_dir "$R/ws")" "$R/ws"
  _eq "$(_fleet_exchange_dir T-1 "$R/ws")" "$R/ws"
  _eq "$(_fleet_stop_file T-1 pinger "$R/ws")" "$R/ws/ticket-auto-T-1-pinger-stop"
}

test_every_per_kind_path_is_the_old_one() {
  _sandbox
  _load
  _off
  export FLEET_INSTANCE_ID=inst
  export FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  _eq "$(_fleet_stop_file T-1 pinger)" "./logs/ticket-auto-T-1-pinger-stop"
  _eq "$(_fleet_queue_file "$R/ws")" "$R/ws/fleet-inst-spawn-queue.jsonl"
  _eq "$(_fleet_queue_lock "$R/ws")" "$R/ws/fleet-inst-spawn-queue.jsonl.lock"
  _eq "$(_fleet_run_file T-1 "$R/ws")" "$R/ws/T-1-run.json"
  _eq "$(_fleet_epic_stop_file "$R/ws" E-1)" "$R/ws/stop-E-1.json"
  _eq "$(_fleet_fence_file T-1 "$R/ws")" "$R/ws/T-1-fence"
}

test_laptop_use_under_set_u() {
  _sandbox
  # No fleetd, no state directory, no setting, nounset on.
  (
    set -u
    _load
    _eq "$(_fleet_control_dir)" "./logs"
    _eq "$(_fleet_exchange_dir T-1)" "./logs"
    _eq "$(_fleet_stop_file T-1 pinger)" "./logs/ticket-auto-T-1-pinger-stop"
    _eq "$(_fleet_control_dir_or "some/dir")" "some/dir"
  ) || exit 1
  # And with the other branch switched on, still with nothing set.
  (
    set -u
    _load
    _fleet_control_state_live() { return 0; }
    _eq "$(_fleet_control_dir)" "./logs"
    _eq "$(_fleet_exchange_dir T-1)" "./logs"
    _eq "$(_fleet_stop_file T-1 watchdog)" "./logs/ticket-auto-T-1-watchdog-stop"
  ) || exit 1
  [ ! -e "$R/logs/ticket-auto-T-1-pinger-stop" ]
}

test_resolving_creates_nothing() {
  _sandbox
  _load
  _fleet_control_state_live() { return 0; }
  export FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  _fleet_exchange_dir T-9 "$R/ws" >/dev/null || exit 1
  _fleet_stop_file T-9 pinger "$R/ws" >/dev/null || exit 1
  [ -z "$(ls -A "$R/xch")" ] && [ -z "$(ls -A "$R/ctl")" ]
}

# ── The other branch ─────────────────────────────────────────────────────────

test_split_stop_file_has_the_short_name() {
  _sandbox
  _load
  _fleet_control_state_live() { return 0; }
  export FLEET_CONTROL_STATE_DIR="$R/ctl" FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  _eq "$(_fleet_stop_file T-1 pinger "$R/ws")" "$R/xch/T-1/pinger-stop"
  _eq "$(_fleet_stop_file T-1 watchdog "$R/ws")" "$R/xch/T-1/watchdog-stop"
  # The control kinds are in the control directory, which is the state
  # directory then.
  _eq "$(_fleet_fence_file T-1 "$R/ws")" "$R/ctl/T-1-fence"
  _eq "$(_fleet_run_file T-1 "$R/ws")" "$R/ctl/T-1-run.json"
}

test_a_refusal_prints_no_path_and_no_value() {
  _sandbox
  _load
  _fleet_control_state_live() { return 0; }
  export FLEET_CONTROL_STATE_DIR="zz-marker-value"
  local out err rc=0
  out=$(_fleet_control_dir "$R/ws" 2>"$R/err") || rc=$?
  err=$(cat "$R/err")
  { [ "$rc" -eq 1 ] && [ -z "$out" ]; } || exit 1
  case "$err" in *zz-marker-value*) exit 1 ;; esac
  case "$err" in *FLEET_CONTROL_STATE_DIR*) ;; *) exit 1 ;; esac
  rc=0
  out=$(_fleet_stop_file T-1 pinger "$R/ws" 2>/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ]
}

# ── The shared case table ────────────────────────────────────────────────────

_case_value() {
  if [ "$1" = "-" ]; then
    printf ''
  else
    printf '%s' "${1//@R@/$R}"
  fi
}

_case_row() {
  local live="$2" state="$3" ws="$4" control="$5" exchange="$6" log="$7" anchor="$8"
  local want_control="$9" want_exchange="${10}" want_log="${11}" got v
  _sandbox
  _load
  # shellcheck source=/dev/null
  source "$LIB_DIR/fleet-log-dir.sh"
  if [ "$live" != "1" ]; then
    _off
  fi
  v=$(_case_value "$state") && [ -n "$v" ] && export FLEET_STATE_DIR="$v"
  v=$(_case_value "$control") && [ -n "$v" ] && export FLEET_CONTROL_STATE_DIR="$v"
  v=$(_case_value "$exchange") && [ -n "$v" ] && export FLEET_WORKER_EXCHANGE_DIR="$v"
  v=$(_case_value "$log") && [ -n "$v" ] && export FLEET_PIPELINE_LOG_DIR="$v"
  v=$(_case_value "$anchor") && [ -n "$v" ] && printf '%s\n' "$v" >"$R/repos/.ticket-auto/log-dir"
  ws=$(_case_value "$ws")

  got=$(_fleet_control_dir "$ws") || got='!refused'
  _eq "$got" "$(_case_value "$want_control")"
  got=$(_fleet_exchange_dir T-1 "$ws") || got='!refused'
  _eq "$got" "$(_case_value "$want_exchange")"
  got=$(fleet_log_dir_or "$(_fleet_state_dir_before "$ws")")
  _eq "$got" "$(_case_value "$want_log")"
}

_case_table() {
  local n=0 line
  local -a f
  while IFS= read -r line; do
    case "$line" in '' | '#'*) continue ;; esac
    IFS=$'\t' read -r -a f <<<"$line"
    [ "${#f[@]}" -eq 11 ] || {
      echo "FAIL: case row with ${#f[@]} fields: ${f[0]}"
      ((FAIL++)) || true
      continue
    }
    _run "case: ${f[0]}" _case_row "${f[@]}"
    ((n++)) || true
  done <"$CASES"
  if [ "$n" -ge 15 ]; then
    echo "PASS: case table has $n rows"
    ((PASS++)) || true
  else
    echo "FAIL: case table has only $n rows"
    ((FAIL++)) || true
  fi
}

# ── The notifier's own state directory ───────────────────────────────────────

test_notify_dir_unset_is_the_callers_dir() {
  _sandbox
  # shellcheck source=/dev/null
  source "$LIB_DIR/fleet-notify.sh"
  if declare -f _fleet_control_dir_or >/dev/null; then exit 1; fi
  export FLEET_STATE_DIR="$R/state"
  _eq "$(_fleet_notify_state_dir "$R/ws")" "$R/ws"
  _eq "$(fleet_epic_walkthrough_sidecar E-1 "$R/ws")" "$R/ws/E-1-walkthrough-notify.json"
  _load
  # The caller's directory as given, not FLEET_STATE_DIR: unchanged.
  _eq "$(_fleet_notify_state_dir "$R/ws")" "$R/ws"
  _eq "$(_fleet_notify_state_dir "rel/dir")" "rel/dir"
  _eq "$(fleet_epic_walkthrough_sidecar E-1 "$R/ws")" "$R/ws/E-1-walkthrough-notify.json"
}

test_notify_marks_unset_are_written_in_the_callers_dir() {
  _sandbox
  _load
  # shellcheck source=/dev/null
  source "$LIB_DIR/fleet-notify.sh"
  export FLEET_WORKER_EXCHANGE_DIR="$R/xch"
  unset SLACK_BOT_TOKEN SLACK_CHANNEL
  fleet_epic_walkthrough_claim E-1 "$R/ws" 3 || exit 1
  [ -f "$R/ws/E-1-walkthrough-notify.json" ] && [ -z "$(ls -A "$R/ctl")" ]
}

# With the setting set the marks are in the control directory, whatever the
# caller passed and whether or not fleet-config.sh is loaded: one set of marks.
test_notify_dir_split_is_the_control_dir() {
  _sandbox
  # shellcheck source=/dev/null
  source "$LIB_DIR/fleet-notify.sh"
  export FLEET_CONTROL_STATE_DIR="$R/ctl/"
  _eq "$(_fleet_notify_state_dir "$R/ws")" "$R/ctl"
  _load
  _eq "$(_fleet_notify_state_dir "$R/ws")" "$R/ctl"
  _eq "$(_fleet_notify_state_dir "$R/other")" "$R/ctl"
  fleet_epic_walkthrough_claim E-1 "$R/ws" 3 || exit 1
  [ -f "$R/ctl/E-1-walkthrough-notify.json" ] && [ ! -e "$R/ws/E-1-walkthrough-notify.json" ]
}

# A setting that cannot be used: no directory, rc 1, one stderr line that
# names the setting and not its value, and no mark written anywhere. No
# fallback to the caller's directory (two processes would each send once).
test_notify_dir_unusable_setting_has_no_fallback() {
  _sandbox
  # shellcheck source=/dev/null
  source "$LIB_DIR/fleet-notify.sh"
  export FLEET_CONTROL_STATE_DIR="zz-marker-value"
  local out rc=0 with
  for with in without with; do
    [ "$with" = "with" ] && _load
    rc=0
    out=$(_fleet_notify_state_dir "$R/ws" 2>"$R/err") || rc=$?
    { [ "$rc" -eq 1 ] && [ -z "$out" ]; } || exit 1
    grep -q 'FLEET_CONTROL_STATE_DIR' "$R/err" || exit 1
    if grep -q 'zz-marker-value' "$R/err"; then exit 1; fi
  done
  if fleet_epic_walkthrough_claim E-1 "$R/ws" 3 2>/dev/null; then exit 1; fi
  [ -z "$(ls -A "$R/ws")" ] || exit 1
  # A sender returns 0 and writes nothing.
  export SLACK_BOT_TOKEN=x SLACK_CHANNEL=y
  curl() { echo '{"ok":true,"ts":"1.2"}'; }
  fleet_slack_post T-1 "$R/ws" "text" >/dev/null 2>&1 || exit 1
  [ -z "$(ls -A "$R/ws")" ]
}

FILTER="${1:-}"
for t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
  if [ -z "$FILTER" ] || [[ "$t" == *"$FILTER"* ]]; then
    _run "$t" "$t"
  fi
done
if [ -z "$FILTER" ] || [[ "case" == *"$FILTER"* ]]; then
  _case_table
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
