#!/usr/bin/env bash
# test-worker-hooks.sh — unit tests for hooks/stop-capture.sh and
# hooks/stop-failure.sh (worker-reap-recovery task 6.6)
# Usage: bash test-worker-hooks.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$(cd "$SCRIPT_DIR/../../hooks" && pwd)"
FLEET_SCHEMA_SQL="$SCRIPT_DIR/../../../fleet-controller/fleetd/schema.sql"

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

_write_run_file() {
  # _write_run_file <state_dir> <tid> <session_id> <generation> [filename]
  # filename defaults to "<tid>-run.json"; pass an explicit filename when tid
  # itself isn't filesystem-safe (path-traversal test).
  local state_dir="$1" tid="$2" session_id="$3" generation="$4"
  local filename="${5:-$tid-run.json}"
  cat >"$state_dir/$filename" <<EOF
{"tid": "$tid", "session_id": "$session_id", "generation": $generation}
EOF
}

_store_insert_worker() {
  # _store_insert_worker <state_dir> <tid> <session_id> <generation>
  local state_dir="$1" tid="$2" session_id="$3" generation="$4"
  command -v sqlite3 >/dev/null 2>&1 || return 1
  sqlite3 -batch "$state_dir/fleet-state.db" <"$FLEET_SCHEMA_SQL" >/dev/null 2>&1 || true
  sqlite3 -batch "$state_dir/fleet-state.db" "
INSERT INTO tickets (tid) VALUES ('$tid');
INSERT INTO workers (tid, phase, pid, generation, session_id, status)
  VALUES ('$tid', 'implement', 1, $generation, '$session_id', 'running');
" >/dev/null 2>&1
}

FILTER="${1:-}"

# ── stop-capture.sh ────────────────────────────────────────────────────────

test_capture_writes_last_assistant_message() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-1" "sess-abc" 1
  echo '{"session_id":"sess-abc","last_assistant_message":"need input to proceed"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "need input to proceed" "$state_dir/TST-1-gen1-hook.json"
}

# The record appears whole: a temporary name, then a rename. Nothing but the
# record and the run file is left in the directory.
test_capture_leaves_no_temporary_file() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-1" "sess-abc" 1
  echo '{"session_id":"sess-abc","last_assistant_message":"first"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  echo '{"session_id":"sess-abc","last_assistant_message":"second"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  [ "$(find "$state_dir" -mindepth 1 | wc -l)" = 2 ] || return 1
  python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["last_assistant_message"] == "second"' \
    "$state_dir/TST-1-gen1-hook.json"
}

# The record has the mode a plain create gives, and keeps the mode it has.
test_capture_record_mode_follows_the_umask_and_is_kept() {
  local state_dir f
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-1" "sess-abc" 1
  f="$state_dir/TST-1-gen1-hook.json"
  (
    umask 022
    echo '{"session_id":"sess-abc","last_assistant_message":"first"}' |
      FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  )
  [ "$(stat -c %a "$f")" = 644 ] || return 1
  chmod 640 "$f"
  (
    umask 077
    echo '{"session_id":"sess-abc","last_assistant_message":"second"}' |
      FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  )
  [ "$(stat -c %a "$f")" = 640 ]
}

test_capture_noop_when_session_not_found() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-1" "sess-abc" 1
  echo '{"session_id":"sess-does-not-match","last_assistant_message":"hello"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  ! ls "$state_dir"/*-hook.json >/dev/null 2>&1
}

test_capture_noop_when_message_empty() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-1" "sess-abc" 1
  echo '{"session_id":"sess-abc","last_assistant_message":""}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  ! ls "$state_dir"/*-hook.json >/dev/null 2>&1
}

test_capture_noop_when_state_dir_unset() {
  local out rc
  out=$(echo '{"session_id":"sess-abc","last_assistant_message":"hi"}' |
    FLEET_STATE_DIR="" "$HOOKS_DIR/stop-capture.sh" 2>&1)
  rc=$?
  [ "$rc" -eq 0 ]
}

test_capture_rejects_path_traversal_tid() {
  local state_dir parent
  state_dir=$(_mktemp_test_dir)
  parent="$(dirname "$state_dir")"
  _write_run_file "$state_dir" '../evil' "sess-abc" 1 "evil-run.json"
  echo '{"session_id":"sess-abc","last_assistant_message":"hi"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  [ ! -e "$parent/evil-gen1-hook.json" ] && ! ls "$state_dir"/*-hook.json >/dev/null 2>&1
}

test_capture_preserves_existing_hook_file_keys() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-1" "sess-abc" 1
  echo '{"some_other_field": "keep-me"}' >"$state_dir/TST-1-gen1-hook.json"
  echo '{"session_id":"sess-abc","last_assistant_message":"final answer"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "keep-me" "$state_dir/TST-1-gen1-hook.json" &&
    grep -q "final answer" "$state_dir/TST-1-gen1-hook.json"
}

test_capture_resolves_via_store_when_no_run_file() {
  command -v sqlite3 >/dev/null 2>&1 || return 0
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _store_insert_worker "$state_dir" "TST-3" "sess-store" 2
  echo '{"session_id":"sess-store","last_assistant_message":"resolved via store"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "resolved via store" "$state_dir/TST-3-gen2-hook.json"
}

test_capture_falls_back_to_file_when_store_has_no_match() {
  command -v sqlite3 >/dev/null 2>&1 || return 0
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _store_insert_worker "$state_dir" "TST-OTHER" "sess-unrelated" 1
  _write_run_file "$state_dir" "TST-4" "sess-file-only" 1
  echo '{"session_id":"sess-file-only","last_assistant_message":"from file registry"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "from file registry" "$state_dir/TST-4-gen1-hook.json"
}

# ── stop-failure.sh ────────────────────────────────────────────────────────

test_failure_appends_worker_api_error_line() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-2" "sess-xyz" 1
  : >"$state_dir/TST-2-pipeline.log"
  echo '{"session_id":"sess-xyz"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  grep -q "META|worker-api-error|warn" "$state_dir/TST-2-pipeline.log"
}

test_failure_noop_when_pipeline_log_missing() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-2" "sess-xyz" 1
  echo '{"session_id":"sess-xyz"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  [ ! -e "$state_dir/TST-2-pipeline.log" ]
}

test_failure_noop_when_session_not_found() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-2" "sess-xyz" 1
  : >"$state_dir/TST-2-pipeline.log"
  echo '{"session_id":"sess-unmatched"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  ! grep -q "worker-api-error" "$state_dir/TST-2-pipeline.log"
}

test_failure_resolves_via_store_when_no_run_file() {
  command -v sqlite3 >/dev/null 2>&1 || return 0
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _store_insert_worker "$state_dir" "TST-5" "sess-store-fail" 1
  : >"$state_dir/TST-5-pipeline.log"
  echo '{"session_id":"sess-store-fail"}' |
    FLEET_STATE_DIR="$state_dir" "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  grep -q "META|worker-api-error|warn" "$state_dir/TST-5-pipeline.log"
}

# ── With FLEET_WORKER_EXCHANGE_DIR (control-state-split) ──────────────────

test_capture_with_exchange_dir_writes_the_short_name_there() {
  local state_dir xch
  state_dir=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-7" "sess-x7" 3
  echo '{"session_id":"sess-x7","last_assistant_message":"a question"}' |
    FLEET_STATE_DIR="$state_dir" FLEET_CONTROL_STATE_DIR="$state_dir" FLEET_WORKER_EXCHANGE_DIR="$xch/" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "a question" "$xch/TST-7/gen3-hook.json" || return 1
  [ ! -e "$state_dir/TST-7-gen3-hook.json" ]
}

# The exchange setting with no control setting is not read by either hook.
test_hooks_ignore_the_exchange_setting_alone() {
  local state_dir xch
  state_dir=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-12" "sess-x12" 2
  : >"$state_dir/TST-12-pipeline.log"
  echo '{"session_id":"sess-x12","last_assistant_message":"alone"}' |
    env -u FLEET_CONTROL_STATE_DIR FLEET_STATE_DIR="$state_dir" FLEET_WORKER_EXCHANGE_DIR="$xch" \
      "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "alone" "$state_dir/TST-12-gen2-hook.json" || return 1
  echo '{"session_id":"sess-x12"}' |
    env -u FLEET_CONTROL_STATE_DIR -u FLEET_PIPELINE_LOG_DIR FLEET_STATE_DIR="$state_dir" \
      FLEET_WORKER_EXCHANGE_DIR="$xch" "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  grep -q "META|worker-api-error|warn" "$state_dir/TST-12-pipeline.log" || return 1
  [ -z "$(ls -A "$xch")" ]
}

test_capture_with_relative_exchange_dir_is_the_old_path() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-8" "sess-x8" 1
  echo '{"session_id":"sess-x8","last_assistant_message":"old path"}' |
    FLEET_STATE_DIR="$state_dir" FLEET_WORKER_EXCHANGE_DIR="relative" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "old path" "$state_dir/TST-8-gen1-hook.json"
}

test_capture_with_exchange_dir_rejects_a_generation_that_is_not_a_number() {
  local state_dir xch
  state_dir=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  cat >"$state_dir/TST-9-run.json" <<'EOJ'
{"tid": "TST-9", "session_id": "sess-x9", "generation": "1/../../x"}
EOJ
  echo '{"session_id":"sess-x9","last_assistant_message":"nope"}' |
    FLEET_STATE_DIR="$state_dir" FLEET_CONTROL_STATE_DIR="$state_dir" FLEET_WORKER_EXCHANGE_DIR="$xch" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  [ -z "$(ls -A "$xch")" ]
}

test_failure_with_exchange_dir_appends_in_the_log_dir() {
  local state_dir xch logs
  state_dir=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  logs=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-10" "sess-x10" 1
  : >"$logs/TST-10-pipeline.log"
  : >"$state_dir/TST-10-pipeline.log"
  echo '{"session_id":"sess-x10"}' |
    FLEET_STATE_DIR="$state_dir" FLEET_CONTROL_STATE_DIR="$state_dir" FLEET_WORKER_EXCHANGE_DIR="$xch" FLEET_PIPELINE_LOG_DIR="$logs" \
      "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  grep -q "META|worker-api-error|warn" "$logs/TST-10-pipeline.log" || return 1
  [ ! -s "$state_dir/TST-10-pipeline.log" ]
}

# ── With FLEET_WORKER_SESSION_ID (two-user-split P4) ──────────────────────
# fleetd sets it for a worker in a two-user deployment. The hooks then take
# the ticket and the generation from the spawn environment and never look
# at the state directory: it is control's, and a worker cannot read it.

# A state directory the hook cannot use at all (it does not exist), and a
# run file and a store elsewhere that name another ticket for the session.
test_capture_takes_the_ticket_from_the_spawn_environment() {
  local decoy xch
  decoy=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  _write_run_file "$decoy" "TST-DECOY" "sess-e1" 9
  echo '{"session_id":"sess-e1","last_assistant_message":"from the environment"}' |
    FLEET_WORKER_SESSION_ID="sess-e1" FLEET_TICKET_ID="TST-20" FLEET_GENERATION="4" \
      FLEET_STATE_DIR="$decoy/no-such-directory" FLEET_CONTROL_STATE_DIR="$decoy/no-such-directory" \
      FLEET_WORKER_EXCHANGE_DIR="$xch" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "from the environment" "$xch/TST-20/gen4-hook.json" || return 1
  [ "$(find "$xch" -type f | wc -l)" = 1 ] || return 1
  [ "$(find "$decoy" -type f | wc -l)" = 1 ]
}

# The state directory's run file is not read even when it is there and
# names the session: the environment is the only source.
test_capture_with_the_session_name_never_reads_the_run_file() {
  local state_dir xch
  state_dir=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-DECOY" "sess-e2" 9
  echo '{"session_id":"sess-e2","last_assistant_message":"mine"}' |
    FLEET_WORKER_SESSION_ID="sess-e2" FLEET_TICKET_ID="TST-21" FLEET_GENERATION="2" \
      FLEET_STATE_DIR="$state_dir" FLEET_CONTROL_STATE_DIR="$state_dir" \
      FLEET_WORKER_EXCHANGE_DIR="$xch" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  grep -q "mine" "$xch/TST-21/gen2-hook.json" || return 1
  [ ! -e "$xch/TST-DECOY" ] && ! ls "$state_dir"/*-hook.json >/dev/null 2>&1
}

# Another session in the worker's process tree is not the worker.
test_capture_with_the_session_name_ignores_another_session() {
  local state_dir xch
  state_dir=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-22" "sess-nested" 1
  echo '{"session_id":"sess-nested","last_assistant_message":"nested"}' |
    FLEET_WORKER_SESSION_ID="sess-e3" FLEET_TICKET_ID="TST-22" FLEET_GENERATION="1" \
      FLEET_STATE_DIR="$state_dir" FLEET_CONTROL_STATE_DIR="$state_dir" \
      FLEET_WORKER_EXCHANGE_DIR="$xch" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  [ -z "$(ls -A "$xch")" ] && ! ls "$state_dir"/*-hook.json >/dev/null 2>&1
}

test_capture_with_the_session_name_refuses_a_bad_ticket_or_generation() {
  local state_dir xch tid gen
  state_dir=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  while IFS='|' read -r tid gen; do
    echo '{"session_id":"sess-e4","last_assistant_message":"nope"}' |
      FLEET_WORKER_SESSION_ID="sess-e4" FLEET_TICKET_ID="$tid" FLEET_GENERATION="$gen" \
        FLEET_STATE_DIR="$state_dir" FLEET_CONTROL_STATE_DIR="$state_dir" \
        FLEET_WORKER_EXCHANGE_DIR="$xch" "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  done <<'EOT'
../evil|1
TST-23|
TST-23|1/../x
|1
a b|1
EOT
  [ -z "$(ls -A "$xch")" ] && [ -z "$(ls -A "$state_dir")" ]
}

test_failure_takes_the_ticket_from_the_spawn_environment() {
  local decoy logs xch
  decoy=$(_mktemp_test_dir)
  logs=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  _write_run_file "$decoy" "TST-DECOY" "sess-e5" 1
  : >"$logs/TST-24-pipeline.log"
  : >"$logs/TST-DECOY-pipeline.log"
  echo '{"session_id":"sess-e5"}' |
    FLEET_WORKER_SESSION_ID="sess-e5" FLEET_TICKET_ID="TST-24" FLEET_GENERATION="1" \
      FLEET_STATE_DIR="$decoy/no-such-directory" FLEET_CONTROL_STATE_DIR="$decoy/no-such-directory" \
      FLEET_WORKER_EXCHANGE_DIR="$xch" FLEET_PIPELINE_LOG_DIR="$logs" \
      "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  grep -q "META|worker-api-error|warn" "$logs/TST-24-pipeline.log" || return 1
  [ ! -s "$logs/TST-DECOY-pipeline.log" ]
}

test_failure_with_the_session_name_ignores_another_session() {
  local state_dir logs xch
  state_dir=$(_mktemp_test_dir)
  logs=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-25" "sess-nested" 1
  : >"$logs/TST-25-pipeline.log"
  echo '{"session_id":"sess-nested"}' |
    FLEET_WORKER_SESSION_ID="sess-e6" FLEET_TICKET_ID="TST-25" FLEET_GENERATION="1" \
      FLEET_STATE_DIR="$state_dir" FLEET_CONTROL_STATE_DIR="$state_dir" \
      FLEET_WORKER_EXCHANGE_DIR="$xch" FLEET_PIPELINE_LOG_DIR="$logs" \
      "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  [ ! -s "$logs/TST-25-pipeline.log" ]
}

# With the session name and no exchange directory nothing is written to the
# state directory: it is control's.
test_hooks_with_the_session_name_never_write_the_state_dir() {
  local state_dir
  state_dir=$(_mktemp_test_dir)
  : >"$state_dir/TST-27-pipeline.log"
  echo '{"session_id":"sess-e8","last_assistant_message":"nowhere"}' |
    env -u FLEET_CONTROL_STATE_DIR -u FLEET_WORKER_EXCHANGE_DIR FLEET_WORKER_SESSION_ID="sess-e8" \
      FLEET_TICKET_ID="TST-27" FLEET_GENERATION="1" FLEET_STATE_DIR="$state_dir" \
      "$HOOKS_DIR/stop-capture.sh" >/dev/null 2>&1
  echo '{"session_id":"sess-e8"}' |
    env -u FLEET_CONTROL_STATE_DIR -u FLEET_WORKER_EXCHANGE_DIR -u FLEET_PIPELINE_LOG_DIR FLEET_WORKER_SESSION_ID="sess-e8" \
      FLEET_TICKET_ID="TST-27" FLEET_GENERATION="1" FLEET_STATE_DIR="$state_dir" \
      "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  [ ! -s "$state_dir/TST-27-pipeline.log" ] && [ "$(find "$state_dir" -type f | wc -l)" = 1 ]
}

# The hooks do not load fleet-store.sh at all with the name set.
test_hooks_with_the_session_name_do_not_load_the_store() {
  local h
  for h in stop-capture.sh stop-failure.sh; do
    echo '{"session_id":"sess-e7"}' |
      FLEET_WORKER_SESSION_ID="sess-e7" FLEET_TICKET_ID="TST-26" FLEET_GENERATION="1" \
        bash -x "$HOOKS_DIR/$h" 2>&1 | grep -q 'fleet-store.sh' && return 1
  done
  return 0
}

test_failure_with_exchange_dir_and_no_absolute_log_dir_writes_nothing() {
  local state_dir xch
  state_dir=$(_mktemp_test_dir)
  xch=$(_mktemp_test_dir)
  _write_run_file "$state_dir" "TST-11" "sess-x11" 1
  : >"$state_dir/TST-11-pipeline.log"
  echo '{"session_id":"sess-x11"}' |
    env -u FLEET_PIPELINE_LOG_DIR FLEET_STATE_DIR="$state_dir" FLEET_CONTROL_STATE_DIR="$state_dir" FLEET_WORKER_EXCHANGE_DIR="$xch" \
      "$HOOKS_DIR/stop-failure.sh" >/dev/null 2>&1
  [ ! -s "$state_dir/TST-11-pipeline.log" ]
}

# ── dispatch ─────────────────────────────────────────────────────────────

# ── token-tracker.sh and a start file of another user (two-user-split P4) ──
# In a two-user deployment fleetd writes the start file into a sticky folder,
# so the worker's hook cannot remove it. One user runs this test, so `rm` is
# a stub that refuses start files, which is what the hook sees there.

_tt_fire() {
  # _tt_fire <scratch> <tid> <sid> <transcript> [path prefix]
  printf '{"session_id":"%s","hook_event_name":"Stop","transcript_path":"%s"}\n' "$3" "$4" |
    PATH="${5:+$5:}$PATH" TICKET_TMP_DIR="$1" bash "$HOOKS_DIR/token-tracker.sh"
}

_tt_setup() {
  # _tt_setup <dir> <tid> <sid>; prints nothing, makes scratch, log, transcript
  mkdir -p "$1/scratch" "$1/bin"
  chmod 700 "$1/scratch"
  : >"$1/$2-pipeline.log"
  printf 'PHASE=IMPLEMENT\nSTEP=implement\nTICKET_ID=%s\nLOG_FILE=%s\nSESSION_ID=%s\nSPAWNED_BY=fleetd\n' \
    "$2" "$1/$2-pipeline.log" "$3" >"$1/scratch/ticket-auto-$2-spawn-meta.txt"
  printf '%s\n' '{"type": "assistant", "message": {"id": "m1", "usage": {"input_tokens": 100, "output_tokens": 50, "cache_read_input_tokens": 10, "cache_creation_input_tokens": 4}}}' >"$1/transcript.jsonl"
  echo $(($(date +%s%N) - 2000000000)) >"$1/scratch/ticket-auto-$2-start-IMPLEMENT-1.ts"
  cat >"$1/bin/rm" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do case "$a" in *-start-*.ts) echo "rm: cannot remove '$a': Operation not permitted" >&2; exit 1 ;; esac; done
exec /bin/rm "$@"
STUB
  chmod +x "$1/bin/rm"
}

test_token_tracker_survives_a_start_file_it_cannot_remove() {
  local d tid="TTP4A" sid="sess-ttp4a" log start
  d=$(_mktemp_test_dir)
  _tt_setup "$d" "$tid" "$sid"
  log="$d/$tid-pipeline.log"
  start="$d/scratch/ticket-auto-$tid-start-IMPLEMENT-1.ts"
  _tt_fire "$d/scratch" "$tid" "$sid" "$d/transcript.jsonl" "$d/bin" || return 1
  # The token lines are written, with the elapsed time, though rm failed.
  [ "$(grep -c '|META|tokens|info|IMPLEMENT:100/50/14|elapsed_ms=' "$log")" = 1 ] || return 1
  [ "$(grep -c '|META|cache-tokens|info|IMPLEMENT:10/4' "$log")" = 1 ] || return 1
  [ -f "$start" ] && [ -f "$start.used" ] || return 1
  # A second run finds the start file marked: tokens, no second elapsed time.
  _tt_fire "$d/scratch" "$tid" "$sid" "$d/transcript.jsonl" "$d/bin" || return 1
  [ "$(grep -c '|META|tokens|info|IMPLEMENT:' "$log")" = 2 ] || return 1
  [ "$(grep -c 'elapsed_ms=' "$log")" = 1 ] || return 1
  # A start file written again (the next spawn) is newer than the mark.
  sleep 1.1
  echo $(($(date +%s%N) - 1000000000)) >"$start"
  _tt_fire "$d/scratch" "$tid" "$sid" "$d/transcript.jsonl" "$d/bin" || return 1
  [ "$(grep -c 'elapsed_ms=' "$log")" = 2 ] || return 1
  # A start file that is no number costs the elapsed time, not the tokens.
  sleep 1.1
  echo "not a number" >"$start"
  _tt_fire "$d/scratch" "$tid" "$sid" "$d/transcript.jsonl" "$d/bin" || return 1
  [ "$(grep -c '|META|tokens|info|IMPLEMENT:' "$log")" = 4 ] || return 1
  [ "$(grep -c 'elapsed_ms=' "$log")" = 2 ]
}

test_token_tracker_removes_its_own_start_file_as_before() {
  local d tid="TTP4B" sid="sess-ttp4b" start
  d=$(_mktemp_test_dir)
  _tt_setup "$d" "$tid" "$sid"
  start="$d/scratch/ticket-auto-$tid-start-IMPLEMENT-1.ts"
  _tt_fire "$d/scratch" "$tid" "$sid" "$d/transcript.jsonl" || return 1
  [ "$(grep -c '|META|tokens|info|IMPLEMENT:100/50/14|elapsed_ms=' "$d/$tid-pipeline.log")" = 1 ] || return 1
  [ ! -e "$start" ] && [ ! -e "$start.used" ]
}

# A router spawn's bracket is closed by spawn_agent_post (`CLOSED=1`, the last
# value wins). A subagent that stops in the same session after that belongs
# to no live spawn: the hook writes nothing. An open bracket is counted.
_tt_fire_subagent() {
  # _tt_fire_subagent <scratch> <sid> <transcript>
  printf '{"session_id":"%s","hook_event_name":"SubagentStop","agent_transcript_path":"%s"}\n' "$2" "$3" |
    TICKET_TMP_DIR="$1" bash "$HOOKS_DIR/token-tracker.sh"
}

test_token_tracker_counts_nothing_after_the_router_bracket_closed() {
  local d tid="TTCL" sid="sess-ttcl" log meta
  d=$(_mktemp_test_dir)
  _tt_setup "$d" "$tid" "$sid"
  log="$d/$tid-pipeline.log"
  meta="$d/scratch/ticket-auto-$tid-spawn-meta.txt"
  printf 'PHASE=MAINTENANCE\nSTEP=document\nTICKET_ID=%s\nLOG_FILE=%s\nSESSION_ID=%s\nCLOSED=0\n' \
    "$tid" "$log" "$sid" >"$meta"
  # Open bracket: the phase's own subagent is counted.
  _tt_fire_subagent "$d/scratch" "$sid" "$d/transcript.jsonl" 2>/dev/null || return 1
  [ "$(grep -c '|META|tokens|info|MAINTENANCE:100/50/14' "$log")" = 1 ] || return 1
  # Closed bracket, then the outcome: a later subagent adds no line.
  echo "CLOSED=1" >>"$meta"
  echo "2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6" >>"$log"
  cp "$log" "$d/before.log"
  _tt_fire_subagent "$d/scratch" "$sid" "$d/transcript.jsonl" 2>/dev/null || return 1
  cmp -s "$log" "$d/before.log" || return 1
  # The start hook resolves the same way: no start file for a closed spawn.
  printf '{"session_id":"%s"}\n' "$sid" |
    TICKET_TMP_DIR="$d/scratch" bash "$HOOKS_DIR/token-tracker-start.sh" || return 1
  [ -z "$(find "$d/scratch" -name "ticket-auto-$tid-start-MAINTENANCE-*.ts")" ]
}

for fn in \
  test_capture_writes_last_assistant_message \
  test_capture_leaves_no_temporary_file \
  test_capture_record_mode_follows_the_umask_and_is_kept \
  test_hooks_ignore_the_exchange_setting_alone \
  test_capture_noop_when_session_not_found \
  test_capture_noop_when_message_empty \
  test_capture_noop_when_state_dir_unset \
  test_capture_rejects_path_traversal_tid \
  test_capture_preserves_existing_hook_file_keys \
  test_capture_resolves_via_store_when_no_run_file \
  test_capture_falls_back_to_file_when_store_has_no_match \
  test_failure_appends_worker_api_error_line \
  test_failure_noop_when_pipeline_log_missing \
  test_failure_noop_when_session_not_found \
  test_failure_resolves_via_store_when_no_run_file \
  test_capture_with_exchange_dir_writes_the_short_name_there \
  test_capture_with_relative_exchange_dir_is_the_old_path \
  test_capture_with_exchange_dir_rejects_a_generation_that_is_not_a_number \
  test_failure_with_exchange_dir_appends_in_the_log_dir \
  test_capture_takes_the_ticket_from_the_spawn_environment \
  test_capture_with_the_session_name_never_reads_the_run_file \
  test_capture_with_the_session_name_ignores_another_session \
  test_capture_with_the_session_name_refuses_a_bad_ticket_or_generation \
  test_failure_takes_the_ticket_from_the_spawn_environment \
  test_failure_with_the_session_name_ignores_another_session \
  test_hooks_with_the_session_name_do_not_load_the_store \
  test_hooks_with_the_session_name_never_write_the_state_dir \
  test_failure_with_exchange_dir_and_no_absolute_log_dir_writes_nothing \
  test_token_tracker_survives_a_start_file_it_cannot_remove \
  test_token_tracker_removes_its_own_start_file_as_before \
  test_token_tracker_counts_nothing_after_the_router_bracket_closed; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
