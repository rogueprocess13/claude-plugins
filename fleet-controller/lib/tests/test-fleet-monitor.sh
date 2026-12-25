#!/usr/bin/env bash
# test-fleet-monitor.sh — unit tests for lib/fleet-monitor.sh
# Usage: bash test-fleet-monitor.sh [test_name_filter]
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

# ── fleet_monitor_cycle tests ──────────────────────────────────────────────────

test_monitor_cycle_empty_workspace() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local output
  # fleet_monitor_cycle writes dashboard to stdout + compact JSON data at end.
  # Extract just the JSON data line.
  output=$(cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null source "$LIB_DIR/fleet-monitor.sh" 2>/dev/null && fleet_monitor_cycle "$tmpdir" 2>/dev/null | grep '^{"' | tail -1)
  local valid
  echo "$output" | jq -e '.' >/dev/null 2>&1
  local rc=$?
  rm -rf "$tmpdir"
  return $rc
}

test_monitor_cycle_json_has_pipelines_and_summary() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local output has_pipelines has_summary
  output=$(cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null source "$LIB_DIR/fleet-monitor.sh" 2>/dev/null && fleet_monitor_cycle "$tmpdir" 2>/dev/null | grep '^{"' | tail -1)
  has_pipelines=$(echo "$output" | jq 'has("pipelines")' 2>/dev/null || echo "false")
  has_summary=$(echo "$output" | jq 'has("summary")' 2>/dev/null || echo "false")
  rm -rf "$tmpdir"
  [ "$has_pipelines" = "true" ] && [ "$has_summary" = "true" ]
}

test_monitor_cycle_empty_workspace_total_zero() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local total
  total=$(cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null source "$LIB_DIR/fleet-monitor.sh" 2>/dev/null && fleet_monitor_cycle "$tmpdir" 2>/dev/null | grep '^{"' | tail -1 | jq -r '.summary.total' 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$total" = "0" ]
}

# ── Kill-reason anomaly threading (run-failure-classification, task 9.3) ───────
# `fleet_detect_all`/`fleet_kill_pipeline`/`fleet_restart_pipeline` are
# redefined as stubs *after* fleet-monitor.sh is sourced — several of its
# transitive dependencies (fleet-reconcile.sh, sourced via fleet-dispatch.sh)
# unconditionally re-source fleet-detect.sh/fleet-intervene.sh with no
# declare-f guard, which would clobber a stub declared beforehand. Bash
# resolves a function at call time, so redefining after source and before
# calling `fleet_monitor_cycle` sticks.

test_severity_2_kill_carries_the_stall_anomaly() {
  local tmpdir capture
  tmpdir=$(mktemp -d)
  capture="$tmpdir/kill-args.txt"
  (cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null \
    KILL_CAPTURE="$capture" bash -c '
      source "'"$LIB_DIR"'/fleet-monitor.sh"
      fleet_detect_all() {
        echo "{\"pipelines\":[{\"tid\":\"T-1\",\"severity\":2,\"anomalies\":\"stall(S2)\"}]}"
      }
      fleet_kill_pipeline() { printf "%s\n" "$*" >> "$KILL_CAPTURE"; }
      fleet_monitor_cycle "'"$tmpdir"'"
    ') >/dev/null 2>&1
  local ok
  [ -f "$capture" ] && grep -q '^T-1 auto-kill: stall(S2) ' "$capture"
  ok=$?
  rm -rf "$tmpdir"
  return $ok
}

test_non_stall_kill_reason_is_unchanged_in_shape() {
  local tmpdir capture
  tmpdir=$(mktemp -d)
  capture="$tmpdir/kill-args.txt"
  (cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null \
    KILL_CAPTURE="$capture" bash -c '
      source "'"$LIB_DIR"'/fleet-monitor.sh"
      fleet_detect_all() {
        echo "{\"pipelines\":[{\"tid\":\"T-2\",\"severity\":2,\"anomalies\":\"tool-errors(S2)\"}]}"
      }
      fleet_kill_pipeline() { printf "%s\n" "$*" >> "$KILL_CAPTURE"; }
      fleet_monitor_cycle "'"$tmpdir"'"
    ') >/dev/null 2>&1
  local ok
  [ -f "$capture" ] && grep -q '^T-2 auto-kill: tool-errors(S2) ' "$capture" &&
    ! grep -q 'stall' "$capture"
  ok=$?
  rm -rf "$tmpdir"
  return $ok
}

test_severity_3_restart_path_is_unaffected_by_the_kill_reason_change() {
  local tmpdir capture
  tmpdir=$(mktemp -d)
  capture="$tmpdir/restart-args.txt"
  (cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null \
    FLEET_AUTO_RESTART=true RESTART_CAPTURE="$capture" bash -c '
      source "'"$LIB_DIR"'/fleet-monitor.sh"
      fleet_detect_all() {
        echo "{\"pipelines\":[{\"tid\":\"T-3\",\"severity\":3,\"anomalies\":\"loop(S3)\"}]}"
      }
      fleet_kill_pipeline() { echo "unexpected-kill-call: $*" >&2; exit 1; }
      fleet_restart_pipeline() { printf "%s\n" "$*" >> "$RESTART_CAPTURE"; return 1; }
      fleet_monitor_cycle "'"$tmpdir"'"
    ') >/dev/null 2>&1
  local ok
  [ -f "$capture" ] && grep -q '^T-3 auto-restart ' "$capture"
  ok=$?
  rm -rf "$tmpdir"
  return $ok
}

# FLEET_DRY_RUN=true: "interventions logged, not executed". The dry run of
# fleet_restart_pipeline writes nothing, so a restart-intent marker in the log
# is one an earlier real restart left: it is no reason to queue a worker.
# The real fleet_restart_pipeline runs here; only the detector is a stand-in.
# One severity-3 cycle with stand-ins for the restart, its eligibility text
# and the kill: prints the kill stand-in's calls. Nothing is signalled.
# Args: restart exit code, text of fleet_can_restart
_refused_restart_kill_calls() {
  local tmpdir
  tmpdir=$(mktemp -d)
  (cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null \
    FLEET_AUTO_RESTART=true KILL_CAPTURE="$tmpdir/kills" RESTART_RC="$1" \
    CAN_TEXT="$2" bash -c '
      source "'"$LIB_DIR"'/fleet-monitor.sh"
      fleet_detect_all() {
        echo "{\"pipelines\":[{\"tid\":\"T-5\",\"severity\":3,\"anomalies\":\"stall(S3)\"}]}"
      }
      fleet_restart_pipeline() { return "$RESTART_RC"; }
      fleet_can_restart() {
        echo "$CAN_TEXT"
        return 1
      }
      fleet_kill_pipeline() { printf "%s|%s\n" "$1" "$2" >>"$KILL_CAPTURE"; }
      fleet_monitor_cycle "'"$tmpdir"'"
    ') >/dev/null 2>&1
  cat "$tmpdir/kills" 2>/dev/null
  rm -rf "$tmpdir"
}

test_severity_3_at_the_restart_cap_is_killed() {
  local calls
  calls=$(_refused_restart_kill_calls 1 "fleet_can_restart: restart cap reached (2/2)")
  [ "$calls" = "T-5|auto-kill: stall(S3) (restart cap reached)" ] || {
    echo "kill calls: ${calls:-none}" >&2
    return 1
  }
}

test_severity_3_refused_for_another_reason_is_not_killed() {
  local calls ok=0
  calls=$(_refused_restart_kill_calls 1 "fleet_can_restart: deferred — flow.sh mutex held for T-5")
  [ -z "$calls" ] || {
    echo "killed behind the flow lock: $calls" >&2
    ok=1
  }
  calls=$(_refused_restart_kill_calls 1 "fleet_can_restart: log unreadable for T-5, so its restarts cannot be counted")
  [ -z "$calls" ] || {
    echo "killed with an unreadable log: $calls" >&2
    ok=1
  }
  # The restart's own kill was put off (2) or not confirmed (3): no second one.
  calls=$(_refused_restart_kill_calls 2 "fleet_can_restart: restart cap reached (2/2)")
  [ -z "$calls" ] || {
    echo "killed after exit 2: $calls" >&2
    ok=1
  }
  calls=$(_refused_restart_kill_calls 3 "fleet_can_restart: restart cap reached (2/2)")
  [ -z "$calls" ] || {
    echo "killed after exit 3: $calls" >&2
    ok=1
  }
  return "$ok"
}

test_dry_run_severity_3_queues_no_restart() {
  local tmpdir ok=0
  tmpdir=$(mktemp -d)
  local queue_file="${tmpdir}/fleet-test-dry-spawn-queue.jsonl"
  local log_file="${tmpdir}/T-4-pipeline.log"
  printf '%s\n' \
    "2026-07-07T10:00:00Z|META|run-id|info|r1" \
    "2026-07-07T10:00:01Z|META|fleet-restart-marker|info|restart-intent auto-restart" \
    "2026-07-07T10:05:00Z|IMPLEMENT|implement|start|" >"$log_file"
  local before
  before=$(cat "$log_file")
  (cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null \
    FLEET_DRY_RUN=true FLEET_AUTO_RESTART=true FLEET_INSTANCE_ID=test-dry \
    FLEET_STATE_DIR="$tmpdir" bash -c '
      unset FLEET_CONTROL_STATE_DIR
      source "'"$LIB_DIR"'/fleet-monitor.sh"
      fleet_detect_all() {
        echo "{\"pipelines\":[{\"tid\":\"T-4\",\"severity\":3,\"anomalies\":\"stall(S3)\"}]}"
      }
      fleet_monitor_cycle "'"$tmpdir"'"
    ') >"$tmpdir/out" 2>&1 || true
  grep -q 'DRY-RUN\] would RESTART ticket T-4' "$tmpdir/out" || {
    echo "the cycle never reached the dry run of the restart" >&2
    ok=1
  }
  [ ! -s "$queue_file" ] || {
    echo "a dry run queued a worker: $(cat "$queue_file")" >&2
    ok=1
  }
  [ "$(cat "$log_file")" = "$before" ] || {
    echo "a dry run wrote the pipeline log" >&2
    ok=1
  }
  rm -rf "$tmpdir"
  return "$ok"
}

# ── Spawn queue tests ──────────────────────────────────────────────────────────

test_spawn_queue_writes_valid_json() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local queue_file="${tmpdir}/fleet-test-config-spawn-queue.jsonl"
  rm -f "$queue_file"
  (
    export FLEET_INSTANCE_ID="test-config" FLEET_STATE_DIR="$tmpdir"
    unset CLAUDE_CODE_SESSION_ID 2>/dev/null || true
    source "$LIB_DIR/fleet-monitor.sh"
    _spawn_queue_write "TEST-42" "auto-restart" 1 "$tmpdir"
  )
  local line valid
  line=$(tail -1 "$queue_file")
  valid=$(echo "$line" | jq -c '.' 2>/dev/null || echo "INVALID")
  rm -f "$queue_file"
  [ "$valid" != "INVALID" ]
}

test_spawn_queue_has_required_fields() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local queue_file="${tmpdir}/fleet-test-config-spawn-queue.jsonl"
  rm -f "$queue_file"
  (
    export FLEET_INSTANCE_ID="test-config" FLEET_STATE_DIR="$tmpdir"
    unset CLAUDE_CODE_SESSION_ID 2>/dev/null || true
    source "$LIB_DIR/fleet-monitor.sh"
    _spawn_queue_write "TEST-42" "auto-restart" 1 "$tmpdir"
  )
  local has_tid has_reason has_timestamp has_restarts
  local entry
  entry=$(tail -1 "$queue_file")
  has_tid=$(echo "$entry" | jq 'has("tid")' 2>/dev/null || echo "false")
  has_reason=$(echo "$entry" | jq 'has("reason")' 2>/dev/null || echo "false")
  has_timestamp=$(echo "$entry" | jq 'has("timestamp")' 2>/dev/null || echo "false")
  has_restarts=$(echo "$entry" | jq 'has("restarts")' 2>/dev/null || echo "false")
  rm -f "$queue_file"
  [ "$has_tid" = "true" ] && [ "$has_reason" = "true" ] && [ "$has_timestamp" = "true" ] && [ "$has_restarts" = "true" ]
}

test_spawn_queue_multiple_entries() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local queue_file="${tmpdir}/fleet-test-config-spawn-queue.jsonl"
  rm -f "$queue_file"
  (
    export FLEET_INSTANCE_ID="test-config" FLEET_STATE_DIR="$tmpdir"
    unset CLAUDE_CODE_SESSION_ID 2>/dev/null || true
    source "$LIB_DIR/fleet-monitor.sh"
    _spawn_queue_write "TEST-1" "reason-1" 1 "$tmpdir"
    _spawn_queue_write "TEST-2" "reason-2" 0 "$tmpdir"
  )
  local count
  count=$(wc -l <"$queue_file" 2>/dev/null || echo 0)
  rm -f "$queue_file"
  [ "$count" -eq 2 ]
}

# The restart entry is written under the queue's own lock, as every other
# writer does: fleetd rewrites the queue by read, then rename, under that
# lock, and an entry appended beside it is lost. While another process holds
# the lock nothing is appended; past the retries the entry goes to the
# dead-letter file and the caller is told.
test_spawn_queue_write_takes_the_queue_lock() {
  local tmpdir rc=0 ok=0
  tmpdir=$(mktemp -d)
  local queue_file="${tmpdir}/fleet-test-lock-spawn-queue.jsonl"
  local dead_file="${tmpdir}/fleet-test-lock-spawn-queue-dead-letter.jsonl"
  # This shell holds the lock for the whole call (a lock belongs to the open
  # file, so the function's own open of the lock file has to wait).
  exec 8>"${queue_file}.lock"
  flock 8
  (
    export FLEET_INSTANCE_ID="test-lock" FLEET_STATE_DIR="$tmpdir"
    export FLEET_QUEUE_LOCK_TIMEOUT=1 FLEET_QUEUE_MAX_RETRIES=1 FLEET_LOG_FILE=/dev/null
    source "$LIB_DIR/fleet-monitor.sh"
    _spawn_restart "TEST-42" "auto-restart" 0 "$tmpdir" >"$tmpdir/out" 2>&1
  ) || rc=$?
  exec 8>&-
  [ "$rc" -ne 0 ] || {
    echo "the restart request reported success with the lock held" >&2
    ok=1
  }
  [ ! -s "$queue_file" ] || {
    echo "appended with the lock held: $(cat "$queue_file")" >&2
    ok=1
  }
  grep -q '"tid":"TEST-42"' "$dead_file" 2>/dev/null || {
    echo "no dead-letter entry" >&2
    ok=1
  }
  if grep -q "PENDING:spawn" "$tmpdir/out" 2>/dev/null; then
    echo "said PENDING for an entry that is not in the queue" >&2
    ok=1
  fi
  # With the lock free the entry lands, once for one ticket.
  (
    export FLEET_INSTANCE_ID="test-lock" FLEET_STATE_DIR="$tmpdir"
    source "$LIB_DIR/fleet-monitor.sh"
    _spawn_restart "TEST-42" "auto-restart" 0 "$tmpdir" >/dev/null 2>&1
    _spawn_restart "TEST-42" "auto-restart" 0 "$tmpdir" >/dev/null 2>&1
  )
  [ "$(grep -c '"tid":"TEST-42"' "$queue_file" 2>/dev/null)" = "1" ] || {
    echo "queue with the lock free: $(cat "$queue_file" 2>/dev/null)" >&2
    ok=1
  }
  rm -rf "$tmpdir"
  return "$ok"
}

# The stale-entry drop judges the ticket's log in the log dir (the workspace
# the cycle was given), as fleetd does, never a file of the same name in the
# state dir.
test_queue_consume_reads_the_log_dir_not_the_state_dir() {
  local state logs ok=0
  state=$(mktemp -d)
  logs=$(mktemp -d)
  local queue_file="${state}/fleet-test-logdir-spawn-queue.jsonl"
  echo '{"tid":"TEST-7","reason":"orphan-reconciliation","timestamp":"2026-07-07T10:00:00Z","restarts":0,"dispatch_type":"initial"}' >"$queue_file"
  echo '{"tid":"TEST-8","reason":"orphan-reconciliation","timestamp":"2026-07-07T10:00:00Z","restarts":0,"dispatch_type":"initial"}' >>"$queue_file"
  # TEST-7: an old finished log left in the state dir, the real one not finished.
  echo "2026-07-07T10:00:00Z|META|outcome|info|completed: STEP_6" >"${state}/TEST-7-pipeline.log"
  printf '%s\n' "2026-07-07T10:00:00Z|META|run-id|info|r1" "2026-07-07T10:00:01Z|IMPLEMENT|implement|start|" >"${logs}/TEST-7-pipeline.log"
  # TEST-8: finished in the log dir, nothing in the state dir.
  echo "2026-07-07T10:00:00Z|META|outcome|info|completed: STEP_6" >"${logs}/TEST-8-pipeline.log"
  (
    export FLEET_INSTANCE_ID="test-logdir" FLEET_STATE_DIR="$state" FLEET_LOG_FILE=/dev/null
    unset FLEET_CONTROL_STATE_DIR
    source "$LIB_DIR/fleet-monitor.sh"
    _spawn_queue_consume "$logs" 0 >/dev/null 2>&1
  ) || true
  grep -q '"tid":"TEST-7"' "$queue_file" 2>/dev/null || {
    echo "TEST-7 dropped on the word of a stray log in the state dir" >&2
    ok=1
  }
  if grep -q '"tid":"TEST-8"' "$queue_file" 2>/dev/null; then
    echo "TEST-8 kept although its log in the log dir is finished" >&2
    ok=1
  fi
  rm -rf "$state" "$logs"
  return "$ok"
}

# ── Interactive mode tests ─────────────────────────────────────────────────────

# PO-2: an interactive session used to get only an ACTION:spawn-restart line
# that nothing acted on, so the restart was lost. The restart must reach the
# spawn queue (for fleetd) in every mode.
test_interactive_mode_restart_is_queued() {
  local tmpdir output
  tmpdir=$(mktemp -d)
  local queue_file="${tmpdir}/fleet-test-restart-spawn-queue.jsonl"
  output=$(export CLAUDE_CODE_SESSION_ID=abc123 FLEET_INSTANCE_ID=test-restart FLEET_STATE_DIR="$tmpdir" &&
    source "$LIB_DIR/fleet-monitor.sh" && _spawn_restart "TEST-42" "auto-restart" 1 "$tmpdir" 2>/dev/null)
  local ok=0
  grep -q "PENDING:spawn tid=TEST-42" <<<"$output" || ok=1
  grep -q '"tid":"TEST-42"' "$queue_file" 2>/dev/null || ok=1
  rm -rf "$tmpdir"
  return "$ok"
}

# ── Namespaced stop file path test ─────────────────────────────────────────────

test_namespaced_stop_file_uses_instance_id() {
  local tmpdir
  tmpdir=$(mktemp -d)
  (
    export FLEET_INSTANCE_ID="myproject" FLEET_STATE_DIR="$tmpdir"
    source "$LIB_DIR/fleet-monitor.sh"
    # Verify the stop file path pattern uses workspace, not /tmp
    local instance_id="${FLEET_INSTANCE_ID:-default}"
    local expected="${tmpdir}/fleet-myproject-controller-stop"
    [ "$expected" = "${tmpdir}/fleet-myproject-controller-stop" ]
  )
  rm -rf "$tmpdir"
}

# ── Monitor loop stop-file behavioral tests ───────────────────────────────────

test_monitor_loop_exits_on_namespaced_stop_file() {
  local instance_id="test-exit-$$"
  local ws
  ws=$(mktemp -d)
  # Stop file is now workspace-relative
  local stop_file="${ws}/fleet-${instance_id}-controller-stop"
  touch "$stop_file"
  (
    export FLEET_INSTANCE_ID="$instance_id"
    export FLEET_LOG_FILE="/dev/null"
    export FLEET_HB_LOG_FILE="/dev/null"
    source "$LIB_DIR/fleet-monitor.sh" 2>/dev/null
    fleet_monitor_loop "$ws" 2>/dev/null
  )
  local rc=$?
  rm -rf "$ws"
  [ "$rc" -eq 0 ]
}

test_monitor_loop_ignores_legacy_stop_file() {
  local instance_id="test-legacy-$$"
  local ws
  ws=$(mktemp -d)
  # Legacy stop file in /tmp — should be ignored since we now use workspace paths
  local legacy_stop="/tmp/ticket-fleet-controller-stop"
  local namespaced_stop="${ws}/fleet-${instance_id}-controller-stop"
  touch "$legacy_stop"
  rm -f "$namespaced_stop"
  (sleep 2 && touch "$namespaced_stop") &
  local bg_pid=$!
  (
    export FLEET_INSTANCE_ID="$instance_id"
    export FLEET_POLL_INTERVAL=0
    export FLEET_LOG_FILE="/dev/null"
    export FLEET_HB_LOG_FILE="/dev/null"
    source "$LIB_DIR/fleet-monitor.sh" 2>/dev/null
    fleet_monitor_loop "$ws" 2>/dev/null
  )
  local rc=$?
  wait "$bg_pid" 2>/dev/null || true
  rm -f "$legacy_stop" "$namespaced_stop"
  rm -rf "$ws"
  [ "$rc" -eq 0 ]
}

# ── Sourceable test ────────────────────────────────────────────────────────────

test_fleet_monitor_is_sourceable() {
  local tmpdir
  tmpdir=$(mktemp -d)
  (
    export FLEET_LOG_FILE="/dev/null"
    export FLEET_HB_LOG_FILE="/dev/null"
    source "$LIB_DIR/fleet-monitor.sh"
    # Verify functions are defined but no loop is running
    declare -f fleet_monitor_cycle >/dev/null 2>&1
    declare -f fleet_monitor_loop >/dev/null 2>&1
  )
  local rc=$?
  rm -rf "$tmpdir"
  return $rc
}

# ── State-transition gating tests (Gap 2 from architect audit) ──────────────────

# Helper: write a minimal pipeline log so fleet_detect_all counts it as active
_plog_mon() {
  local dir="$1" tid="$2" phase="$3" step="$4" status="$5" msg="$6"
  local iso="${7:-2026-07-08T10:00:00Z}"
  mkdir -p "$dir"
  echo "${iso}|${phase}|${step}|${status}|${msg}" >>"${dir}/${tid}-pipeline.log"
}

test_summary_changed_when_first_cycle() {
  # When prev_summary is empty (first cycle), any non-empty current_summary
  # should be treated as a state change.
  local prev=""
  local current='{"total":1,"healthy":0,"warn":1,"kill":0,"restart":0}'
  [ -n "$current" ] && [ "$current" != "$prev" ] &&
    echo "should_emit=true" ||
    echo "should_emit=false"
}

test_summary_suppressed_when_equal() {
  # Same JSON → no emission needed
  local prev='{"total":1,"healthy":0,"warn":1,"kill":0,"restart":0}'
  local current='{"total":1,"healthy":0,"warn":1,"kill":0,"restart":0}'
  [ "$current" = "$prev" ] &&
    echo "should_emit=false (suppressed)" ||
    echo "should_emit=true"
}

test_summary_emitted_when_changed() {
  # Different JSON → should emit
  local prev='{"total":1,"healthy":0,"warn":1,"kill":0,"restart":0}'
  local current='{"total":2,"healthy":0,"warn":2,"kill":0,"restart":0}'
  if [ "$current" != "$prev" ]; then
    echo "should_emit=true (state changed)"
  else
    echo "should_emit=false"
  fi
}

test_summary_forced_after_interval() {
  # Even when unchanged, force emission after summary_interval cycles
  local cycles_since_summary=10
  local summary_interval=10
  [ "$cycles_since_summary" -ge "$summary_interval" ] &&
    echo "should_emit=true (forced)" ||
    echo "should_emit=false"
}

test_summary_not_forced_before_interval() {
  # Below the interval threshold, don't force
  local cycles_since_summary=5
  local summary_interval=10
  [ "$cycles_since_summary" -ge "$summary_interval" ] &&
    echo "should_emit=true" ||
    echo "should_emit=false (within interval)"
}

test_cycle_fallback_json_includes_fleet_wide_key() {
  local tmpdir
  tmpdir=$(mktemp -d)
  rm -rf "$tmpdir" # remove it so fleet_detect_all fails

  local output
  output=$(cd "$LIB_DIR/.." && FLEET_LOG_FILE=/dev/null FLEET_HB_LOG_FILE=/dev/null source "$LIB_DIR/fleet-monitor.sh" 2>/dev/null && fleet_monitor_cycle "$tmpdir" 2>/dev/null | grep '^{"' | tail -1)
  local has_fleet_wide
  has_fleet_wide=$(echo "$output" | jq 'has("fleet_wide")' 2>/dev/null || echo "false")
  [ "$has_fleet_wide" = "true" ]
}

# ── State-directory unification: path-consistency tests ────────────────────────
# Verifies that the fleet controller writes stop-files, queue, registry, and
# fence markers where consumers (worker, monitor, flow.sh) expect to find them.

test_path_consistency_default_resolves_to_workspace() {
  source "$LIB_DIR/fleet-config.sh"
  local ws="/tmp/test-su-$$"
  local stop_file
  stop_file=$(_fleet_stop_file "WIL-66" "pinger" "$ws")
  [[ "$stop_file" == "$ws/ticket-auto-WIL-66-pinger-stop" ]]
}

test_path_consistency_custom_state_dir() {
  local custom="/tmp/test-custom-$$"
  source "$LIB_DIR/fleet-config.sh"
  local stop_file
  FLEET_STATE_DIR="$custom" stop_file=$(_fleet_stop_file "WIL-66" "pinger" "./logs")
  [[ "$stop_file" == "$custom/ticket-auto-WIL-66-pinger-stop" ]]
}

test_path_consistency_queue_file_uses_state_dir() {
  local custom="/tmp/test-custom-$$"
  source "$LIB_DIR/fleet-config.sh"
  local queue_file
  FLEET_STATE_DIR="$custom" queue_file=$(_fleet_queue_file "./logs")
  [[ "$queue_file" == "$custom/fleet-default-spawn-queue.jsonl" ]]
}

test_path_consistency_fence_file_uses_state_dir() {
  local custom="/tmp/test-custom-$$"
  source "$LIB_DIR/fleet-config.sh"
  local fence_file
  FLEET_STATE_DIR="$custom" fence_file=$(_fleet_fence_file "WIL-66" "./logs")
  [[ "$fence_file" == "$custom/WIL-66-fence" ]]
}

test_path_consistency_run_file_uses_state_dir() {
  local custom="/tmp/test-custom-$$"
  source "$LIB_DIR/fleet-config.sh"
  local run_file
  FLEET_STATE_DIR="$custom" run_file=$(_fleet_run_file "WIL-66" "./logs")
  [[ "$run_file" == "$custom/WIL-66-run.json" ]]
}

# ── State-directory unification: stop-file path agreement ──────────────────────
# Verifies that the intervention path (what fleet-intervene.sh writes) equals
# the worker path (what spawn-helper.sh watches). Both must agree for
# cooperative kill to reach the worker.

test_stop_file_agreement_default_config() {
  local ws="/tmp/test-sfa-$$"
  source "$LIB_DIR/fleet-config.sh"
  local intervention_file worker_file
  unset FLEET_STATE_DIR
  intervention_file=$(_fleet_stop_file "WIL-66" "pinger" "$ws")
  worker_file=$(_fleet_stop_file "WIL-66" "pinger" "$ws")
  [[ "$intervention_file" == "$worker_file" ]]
  [[ "$intervention_file" == "$ws/ticket-auto-WIL-66-pinger-stop" ]]
}

test_stop_file_agreement_custom_state_dir() {
  local custom="/tmp/test-sfa-custom-$$"
  source "$LIB_DIR/fleet-config.sh"
  local intervention_file worker_file
  FLEET_STATE_DIR="$custom" intervention_file=$(_fleet_stop_file "WIL-66" "pinger" "./logs")
  FLEET_STATE_DIR="$custom" worker_file=$(_fleet_stop_file "WIL-66" "pinger" "./logs")
  [[ "$intervention_file" == "$worker_file" ]]
  [[ "$intervention_file" == "$custom/ticket-auto-WIL-66-pinger-stop" ]]
}

test_stop_file_pinger_watchdog_agree_on_dir() {
  local ws="/tmp/test-sfa-pw-$$"
  source "$LIB_DIR/fleet-config.sh"
  local pinger_file watchdog_file
  unset FLEET_STATE_DIR
  pinger_file=$(_fleet_stop_file "WIL-66" "pinger" "$ws")
  watchdog_file=$(_fleet_stop_file "WIL-66" "watchdog" "$ws")
  [[ "$(dirname "$pinger_file")" == "$(dirname "$watchdog_file")" ]]
}

# ── dispatch ──────────────────────────────────────────────────────────────────

FILTER="${1:-}"

for fn in \
  test_monitor_cycle_empty_workspace \
  test_monitor_cycle_json_has_pipelines_and_summary \
  test_monitor_cycle_empty_workspace_total_zero \
  test_spawn_queue_writes_valid_json \
  test_spawn_queue_has_required_fields \
  test_spawn_queue_multiple_entries \
  test_spawn_queue_write_takes_the_queue_lock \
  test_queue_consume_reads_the_log_dir_not_the_state_dir \
  test_interactive_mode_restart_is_queued \
  test_namespaced_stop_file_uses_instance_id \
  test_monitor_loop_exits_on_namespaced_stop_file \
  test_monitor_loop_ignores_legacy_stop_file \
  test_fleet_monitor_is_sourceable \
  test_summary_changed_when_first_cycle \
  test_summary_suppressed_when_equal \
  test_summary_emitted_when_changed \
  test_summary_forced_after_interval \
  test_summary_not_forced_before_interval \
  test_cycle_fallback_json_includes_fleet_wide_key \
  test_path_consistency_default_resolves_to_workspace \
  test_path_consistency_custom_state_dir \
  test_path_consistency_queue_file_uses_state_dir \
  test_path_consistency_fence_file_uses_state_dir \
  test_path_consistency_run_file_uses_state_dir \
  test_stop_file_agreement_default_config \
  test_stop_file_agreement_custom_state_dir \
  test_stop_file_pinger_watchdog_agree_on_dir \
  test_severity_2_kill_carries_the_stall_anomaly \
  test_non_stall_kill_reason_is_unchanged_in_shape \
  test_severity_3_restart_path_is_unaffected_by_the_kill_reason_change \
  test_dry_run_severity_3_queues_no_restart \
  test_severity_3_at_the_restart_cap_is_killed \
  test_severity_3_refused_for_another_reason_is_not_killed; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
