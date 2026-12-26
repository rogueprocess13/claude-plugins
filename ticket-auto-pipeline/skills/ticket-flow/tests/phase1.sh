#!/usr/bin/env bash
# phase1.sh — unit tests for harden-ticket-auto-pipeline changes.
# Requires: bash, jq, socat, flock.
# Usage: bash phase1.sh [test_name]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILLS_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/../../.." && pwd)"
FLOW_SH="$SCRIPT_DIR/../flow.sh"
# human-approve with provenance human is a person's trigger: those cases run
# flow.sh under a pseudo-terminal (lib/tests/human-pty.sh).
# shellcheck source=/dev/null
source "$PLUGIN_DIR/lib/tests/human-pty.sh"
human_pty_init
DETECT_RESUME_SH="$SKILLS_DIR/ticket-detect-resume/detect-resume.sh"
VALIDATE_SH="$SCRIPT_DIR/../validate-linear-config.sh"
TICKET_DIR_SH="$PLUGIN_DIR/lib/ticket-dir.sh"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  local _stderr
  _stderr=$(mktemp)
  local _exit=0
  if "$@" 2>"$_stderr"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    _exit=$?
    echo "FAIL: $name (exit $_exit)"
    if [ -s "$_stderr" ]; then
      echo "  stderr:"
      sed 's/^/    /' "$_stderr"
    fi
    ((FAIL++)) || true
  fi
  rm -f "$_stderr"
}

# ── helpers ──────────────────────────────────────────────────────────────────

_socat_stub() {
  # Start a socat HTTP stub on $1 that returns $2 (status code) for the first
  # $3 requests, then $4 for subsequent ones.
  # Returns the socat PID.
  # NOTE: socat must be detached from the subshell's job control (</dev/null,
  # >/dev/null, &) because command substitution $(...) waits for all children.
  local port="$1"
  local fail_code="$2"
  local fail_count="$3"
  local ok_body="$4"
  local count_file
  count_file=$(mktemp)
  echo 0 >"$count_file"

  socat TCP-LISTEN:"$port",reuseaddr,fork SYSTEM:"bash -c '
    n=\$(cat \"$count_file\"); n=\$((n+1)); echo \$n > \"$count_file\"
    if [ \$n -le $fail_count ]; then
      printf \"HTTP/1.1 $fail_code Service Unavailable\r\nContent-Length: 0\r\n\r\n\"
    else
      body=\$(echo $ok_body | base64 -d)
      len=\${#body}
      printf \"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \$len\r\n\r\n\$body\"
    fi
  '" </dev/null >/dev/null 2>&1 &
  echo $!
}

# ── test_validate_linear_config_dry_run ──────────────────────────────────────

# Stub linear-api.sh for validate-linear-config.sh, which sources
# "$CLAUDE_SKILLS_LIB/linear-api.sh". One team, TEST_TEAM_ID; get_team returns
# every state/label workflow.json expects, minus the label named in
# $STUB_DROP_LABEL — so a test can make validation pass or fail offline.
_write_validate_stub_lib() {
  local dir="$1"
  mkdir -p "$dir"
  cat >"$dir/linear-api.sh" <<'STUB'
check_api_key() { :; }
_plog() { :; }
_iso_now() { echo "2026-01-01T00:00:00Z"; }
linear_graphql() { echo '{"data":{"teams":{"nodes":[{"id":"TEST_TEAM_ID","name":"Test"}]}}}'; }
get_team() {
  jq -c --arg drop "${STUB_DROP_LABEL:-}" '{
    states: ([(.triggers | to_entries[] | .value | (.from, .to) | select(. != null)
               | if type == "array" then .[] else . end), (.well_known_states[]? // empty)]
             | unique | map({id: ("s-" + .), name: .})),
    labels: ([(.triggers | to_entries[] | .value | (.adds[]?, .removes[]?) | select(. != null)),
              (.well_known_labels[]? // empty)]
             | unique | map(select(. != $drop)) | map({id: ("l-" + .), name: .}))
  }' "$SM"
}
STUB
}

# The first label workflow.json expects — dropped from the stub team to force
# a validation miss.
_validate_some_label() {
  jq -r '[(.triggers[] | (.adds[]?, .removes[]?)), (.well_known_labels[]? // empty)] | first // empty' \
    "$SCRIPT_DIR/../workflow.json"
}

test_validate_linear_config_dry_run() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local sentinel_dir="$tmpdir/state/ticket-flow"
  local sentinel="$sentinel_dir/validated-TEST_TEAM_ID"
  local sm="$SCRIPT_DIR/../workflow.json"
  _write_validate_stub_lib "$tmpdir/lib"

  # First run: every item present → validates and caches a sentinel keyed to
  # the current workflow.json hash.
  local rc1=0 rc2=0 out
  CLAUDE_SKILLS_LIB="$tmpdir/lib" SENTINEL_DIR="$sentinel_dir" \
    bash "$VALIDATE_SH" --dry-run TEST_TEAM_ID >/dev/null 2>&1 || rc1=$?
  local cached=no
  grep -qx "sm_hash=$(sha256sum "$sm" | cut -d' ' -f1)" "$sentinel" 2>/dev/null && cached=yes

  # Second run: short-circuits on the sentinel. Drop a label from the stub so
  # a real re-validation would print NOT FOUND — proving it was skipped.
  out=$(STUB_DROP_LABEL="$(_validate_some_label)" CLAUDE_SKILLS_LIB="$tmpdir/lib" \
  SENTINEL_DIR="$sentinel_dir" bash "$VALIDATE_SH" --dry-run TEST_TEAM_ID 2>&1) || rc2=$?

  local ok=1
  [ "$rc1" -eq 0 ] && [ "$cached" = yes ] && [ "$rc2" -eq 0 ] &&
    grep -q "sentinel-valid" <<<"$out" && ! grep -q "NOT FOUND" <<<"$out" && ok=0
  [ "$ok" -eq 0 ] || echo "rc=$rc1/$rc2 cached=$cached out=$out" >&2
  rm -rf "$tmpdir"
  return "$ok"
}

# A --dry-run with a missing item exits 0 but must NOT cache a sentinel —
# otherwise every later preflight would skip validation of a broken team.
test_validate_linear_config_missing_item_writes_no_sentinel() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local sentinel_dir="$tmpdir/state/ticket-flow"
  _write_validate_stub_lib "$tmpdir/lib"
  local label rc=0 out
  label=$(_validate_some_label)
  out=$(STUB_DROP_LABEL="$label" CLAUDE_SKILLS_LIB="$tmpdir/lib" SENTINEL_DIR="$sentinel_dir" \
    bash "$VALIDATE_SH" --dry-run TEST_TEAM_ID 2>&1) || rc=$?
  local ok=1
  [ -n "$label" ] && [ "$rc" -eq 0 ] && [ ! -e "$sentinel_dir/validated-TEST_TEAM_ID" ] &&
    grep -q "NOT FOUND" <<<"$out" && grep -q -- "--dry-run: exiting 0" <<<"$out" && ok=0
  [ "$ok" -eq 0 ] || echo "rc=$rc label=$label out=$out" >&2
  rm -rf "$tmpdir"
  return "$ok"
}

# ── test_preflight_aborts_on_unset_key ───────────────────────────────────────

test_preflight_aborts_on_unset_key() {
  local tmpdir
  tmpdir=$(mktemp -d)
  local log="$tmpdir/test.log"
  local sentinel_dir="$tmpdir/state"
  local lib
  lib=$(cd "${CLAUDE_SKILLS_LIB:-$PLUGIN_DIR/lib}" && pwd)

  # Run from an empty dir so check_api_key's .env walk-up finds nothing, with
  # LOG_FILE/SENTINEL_DIR pointed at paths the script would write only if it
  # got past preflight. env -u keeps the unset local to the child.
  local rc=0 err
  err=$(cd "$tmpdir" && env -u LINEAR_API_KEY CLAUDE_SKILLS_LIB="$lib" LOG_FILE="$log" \
    SENTINEL_DIR="$sentinel_dir" bash "$VALIDATE_SH" --force TEST_TEAM_ID 2>&1 >/dev/null) || rc=$?

  local ok=1
  [ "$rc" -eq 4 ] && grep -q "LINEAR_API_KEY not set" <<<"$err" &&
    [ ! -e "$log" ] && [ ! -e "$sentinel_dir" ] && ok=0
  [ "$ok" -eq 0 ] || echo "rc=$rc err=$err" >&2
  rm -rf "$tmpdir"
  return "$ok"
}

# ── test_flow_concurrent_lock ─────────────────────────────────────────────────

test_flow_concurrent_lock() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"

  # Hold the lock in a background process
  (
    exec 9>"$tmpdir/logs/.ticket-flow-WIL-99.lock"
    if ! flock 9 2>/dev/null; then
      echo "flock failed (flock not installed?)" >&2
      exit 1
    fi
    sleep 5
  ) &
  local holder=$!
  sleep 0.2 # let the holder acquire the lock

  # Second invocation should exit 42. Point flow.sh at the same lock
  # directory the test holder is using so the mutex conflict is detected.
  local exit_code=0
  TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" \
    bash -c "cd \"$tmpdir\" && \"$FLOW_SH\" WIL-99 appraise-start" >/dev/null 2>&1 || exit_code=$?

  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  rm -rf "$tmpdir"
  [ "$exit_code" -eq 42 ]
}

# ── test_flow_lock_shared_across_copies (review ARCH-3) ──────────────────────
# Two flow.sh copies in different directories (plugin cache vs the
# ~/.claude/skills sync vs a checkout) must lock the same file. With no
# TICKET_FLOW_LOCK_DIR the lock is anchored at $REPOS_ROOT/.ticket-auto/locks,
# never beside the running script.

test_flow_lock_shared_across_copies() {
  local tmpdir ok=0 copy rc
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/repos/.ticket-auto/locks" "$tmpdir/a" "$tmpdir/b"
  for copy in a b; do
    cp -p "$SCRIPT_DIR"/../*.sh "$SCRIPT_DIR"/../*.json "$tmpdir/$copy/"
  done

  (
    exec 9>"$tmpdir/repos/.ticket-auto/locks/.ticket-flow-WIL-97.lock"
    flock 9 || exit 1
    sleep 5
  ) &
  local holder=$!
  sleep 0.2

  for copy in a b; do
    rc=0
    env -u TICKET_FLOW_LOCK_DIR REPOS_ROOT="$tmpdir/repos" \
      CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" FLEET_FENCE_ENFORCE=false \
      bash -c "cd \"$tmpdir\" && bash \"$tmpdir/$copy/flow.sh\" WIL-97 appraise-start" \
      >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 42 ]; then
      echo "  copy $copy -> rc=$rc (want 42)" >&2
      ok=1
    fi
    if [ -e "$tmpdir/$copy/locks" ]; then
      echo "  copy $copy created a script-relative locks dir" >&2
      ok=1
    fi
  done

  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  rm -rf "$tmpdir"
  return $ok
}

# ── test_flow_lock_unresolvable_refuses_13 (review ARCH-3) ───────────────────
# REPOS_ROOT unset and no TICKET_FLOW_LOCK_DIR: there is no anchor for the
# lock, so flow.sh must refuse with exit 13 and create no lock directory
# beside itself.

test_flow_lock_unresolvable_refuses_13() {
  local tmpdir rc=0 ok=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/a"
  cp -p "$SCRIPT_DIR"/../*.sh "$SCRIPT_DIR"/../*.json "$tmpdir/a/"
  env -u TICKET_FLOW_LOCK_DIR -u REPOS_ROOT CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" \
    bash -c "cd \"$tmpdir\" && bash \"$tmpdir/a/flow.sh\" WIL-96 appraise-start" \
    >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 13 ] || {
    echo "  rc=$rc (want 13)" >&2
    ok=1
  }
  [ -e "$tmpdir/a/locks" ] && {
    echo "  script-relative locks dir created" >&2
    ok=1
  }
  rm -rf "$tmpdir"
  return $ok
}

# ── test_flow_lock_resolver (review ARCH-3) ──────────────────────────────────

test_flow_lock_resolver() {
  local ok=0 out
  # shellcheck source=/dev/null
  source "$PLUGIN_DIR/lib/flow-lock.sh"
  out=$(TICKET_FLOW_LOCK_DIR="" REPOS_ROOT=/r/ flow_lock_path WIL-1)
  [ "$out" = "/r/.ticket-auto/locks/.ticket-flow-WIL-1.lock" ] || {
    echo "  anchored: $out" >&2
    ok=1
  }
  out=$(TICKET_FLOW_LOCK_DIR=/o REPOS_ROOT=/r flow_lock_path WIL-1)
  [ "$out" = "/o/.ticket-flow-WIL-1.lock" ] || {
    echo "  override: $out" >&2
    ok=1
  }
  (TICKET_FLOW_LOCK_DIR="" REPOS_ROOT="" flow_lock_dir >/dev/null) && {
    echo "  unresolvable dir returned 0" >&2
    ok=1
  }
  (REPOS_ROOT=/r flow_lock_path '../x' >/dev/null) && {
    echo "  bad TID accepted" >&2
    ok=1
  }
  return $ok
}

# ── test_flow_dispatcher_unknown_trigger ─────────────────────────────────────

test_flow_dispatcher_unknown_trigger() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local exit_code=0
  CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" \
    bash -c "cd \"$tmpdir\" && \"$FLOW_SH\" WIL-99 not-a-real-trigger" >/dev/null 2>&1 || exit_code=$?
  rm -rf "$tmpdir"
  [ "$exit_code" -eq 3 ]
}

# ── test_linear_api_retry_on_503 ─────────────────────────────────────────────

test_linear_api_retry_on_503() {
  if ! command -v socat &>/dev/null; then
    echo "SKIP: socat not available" >&2
    return 0
  fi

  # Use a random high port to avoid conflicts with parallel CI jobs
  local port=$((20000 + RANDOM % 10000))
  local ok_body
  ok_body=$(echo '{"data":{"viewer":{"id":"u1","name":"Test"}}}' | base64 -w0)

  local socat_pid
  socat_pid=$(_socat_stub "$port" 503 2 "$ok_body")
  sleep 0.3

  # Verify socat actually started before proceeding
  if ! kill -0 "$socat_pid" 2>/dev/null; then
    echo "SKIP: socat failed to start" >&2
    return 0
  fi

  local exit_code=0
  LINEAR_API_URL="http://127.0.0.1:$port" LINEAR_API_KEY="test" \
    timeout 15 bash -c "source $PLUGIN_DIR/lib/linear-api.sh; linear_graphql '{\"query\":\"query{viewer{id name}}\"} '" \
    >/dev/null 2>&1 || exit_code=$?

  kill "$socat_pid" 2>/dev/null || true
  wait "$socat_pid" 2>/dev/null || true
  [ "$exit_code" -eq 0 ]
}

# ── test_detect_resume_schema_mismatch ───────────────────────────────────────

test_detect_resume_schema_mismatch() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  # Write a non-empty log with NO schema header and content that fails v0-grace regex
  echo "corrupt log content without pipe format" >>"$log"

  local out
  out=$(cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  rm -rf "$tmpdir"
  grep -q "SCHEMA_MISMATCH" <<<"$out"
}

# ── test_detect_resume_maintenance_document_done ────────────────────────────

test_detect_resume_maintenance_document_done() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple, 5 files traced" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth, branch: wil-99--fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|document|done|ai-context.md (3 patterns, 2 decisions, non-trivial)" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local resume_step
  resume_step=$(echo "$out" | grep 'RESUME_STEP:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "$resume_step" = "STEP_5" ]
}

# ── test_detect_resume_maintenance_document_waiting ─────────────────────────

test_detect_resume_maintenance_document_waiting() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple, 5 files traced" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth, branch: wil-99--fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|document|waiting|Agent launched — generating ai-context.md" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local resume_step
  resume_step=$(echo "$out" | grep 'RESUME_STEP:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "$resume_step" = "STEP_5" ]
}

# ── test_detect_resume_maintenance_document_fail ────────────────────────────

test_detect_resume_maintenance_document_fail() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple, 5 files traced" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth, branch: wil-99--fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|document|fail|Agent failed — continuing" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local resume_step
  resume_step=$(echo "$out" | grep 'RESUME_STEP:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "$resume_step" = "STEP_5" ]
}

# ── test_detect_resume_maintenance_maintenance_done ─────────────────────────

test_detect_resume_maintenance_maintenance_done() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple, 5 files traced" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth, branch: wil-99--fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|document|done|ai-context.md" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|maintenance|done|2 errata incorporated, 1 ai-context findings promoted to wiki" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local resume_step
  resume_step=$(echo "$out" | grep 'RESUME_STEP:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "$resume_step" = "STEP_6" ]
}

# ── test_detect_resume_maintenance_maintenance_waiting ──────────────────────

test_detect_resume_maintenance_maintenance_waiting() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple, 5 files traced" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth, branch: wil-99--fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|document|done|ai-context.md" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|maintenance|waiting|Agent launched — wiki maintenance" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local resume_step
  resume_step=$(echo "$out" | grep 'RESUME_STEP:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "$resume_step" = "STEP_5" ]
}

# ── test_detect_resume_maintenance_maintenance_fail ─────────────────────────

test_detect_resume_maintenance_maintenance_fail() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple, 5 files traced" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth, branch: wil-99--fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|document|done|ai-context.md" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|maintenance|fail|Agent failed — continuing" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local resume_step
  resume_step=$(echo "$out" | grep 'RESUME_STEP:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "$resume_step" = "STEP_6" ]
}

# ── test_detect_resume_maintenance_fallback_document ────────────────────────

test_detect_resume_maintenance_fallback_document() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple, 5 files traced" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth, branch: wil-99--fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|MAINTENANCE|document|start|Generating ai-context.md" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local resume_step
  resume_step=$(echo "$out" | grep 'RESUME_STEP:' | awk '{print $2}')
  local doc_from
  doc_from=$(echo "$out" | grep 'DOCUMENT_FROM:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "$resume_step" = "STEP_5" ] && [ -z "$doc_from" ]
}

# ── test_ticket_dir_disambiguation ───────────────────────────────────────────

test_ticket_dir_disambiguation() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/WIL-4--foo"
  mkdir -p "$tmpdir/WIL-42--bar"

  source "$TICKET_DIR_SH"

  # WIL-4 should resolve to WIL-4--foo only
  local result
  result=$(resolve_ticket_dir WIL-4 "$tmpdir")
  [[ "$result" == *"WIL-4--foo"* ]] || {
    rm -rf "$tmpdir"
    return 1
  }

  # WIL-42 should resolve to WIL-42--bar
  result=$(resolve_ticket_dir WIL-42 "$tmpdir")
  [[ "$result" == *"WIL-42--bar"* ]] || {
    rm -rf "$tmpdir"
    return 1
  }

  # Adding a second WIL-4 dir should cause multi-match error (exit 2)
  mkdir -p "$tmpdir/WIL-4--baz"
  local exit_code=0
  resolve_ticket_dir WIL-4 "$tmpdir" 2>/dev/null || exit_code=$?
  rm -rf "$tmpdir"
  [ "$exit_code" -eq 2 ]
}

# ── test_gen_mermaid_roundtrip ────────────────────────────────────────────────

test_gen_mermaid_roundtrip() {
  # Use PLUGIN_DIR (set at script startup, never overwritten) rather than
  # SCRIPT_DIR which ticket-dir.sh clobbers when sourced by earlier tests.
  local gen="$PLUGIN_DIR/skills/ticket-flow/gen-mermaid.sh"
  local sm="$PLUGIN_DIR/skills/ticket-flow/workflow.json"
  [ -f "$gen" ] || {
    echo "gen-mermaid.sh missing" >&2
    return 1
  }
  [ -f "$sm" ] || {
    echo "workflow.json missing" >&2
    return 1
  }
  local readme="$PLUGIN_DIR/README.md"
  [ -f "$readme" ] || {
    echo "README.md not found" >&2
    return 1
  }

  local generated
  generated=$(bash "$gen")
  local committed
  committed=$(sed -n '/^```mermaid$/,/^```$/p' "$readme" | grep -v '^```')
  [ "$generated" = "$committed" ]
}

# ── test_detect_resume_verify_attempts_excludes_pass ───────────────────────

test_detect_resume_verify_attempts_excludes_pass() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth" >>"$log"
  # One PASS — should NOT count toward VERIFY_ATTEMPTS
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|VERIFY|verify|done|PASS" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local verify_attempts
  verify_attempts=$(echo "$out" | grep 'VERIFY_ATTEMPTS:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "${verify_attempts:-1}" -eq 0 ]
}

# ── test_detect_resume_verify_attempts_counts_fails ───────────────────────

test_detect_resume_verify_attempts_counts_fails() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth" >>"$log"
  # One FAIL — SHOULD count toward VERIFY_ATTEMPTS
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|VERIFY|verify|fail|timeout" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local verify_attempts
  verify_attempts=$(echo "$out" | grep 'VERIFY_ATTEMPTS:' | awk '{print $2}')
  rm -rf "$tmpdir"
  [ "${verify_attempts:-0}" -eq 1 ]
}

# ── test_detect_resume_no_step3 ───────────────────────────────────────────

test_detect_resume_no_step3() {
  # STEP_3 must never appear in detect-resume.sh output — it was deleted
  # from the dispatch table and is unreachable.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  # A log with EXEC done but no GATE — historically this could produce STEP_3
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"

  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  rm -rf "$tmpdir"
  # RESUME_STEP must not be STEP_3 (without _5 suffix)
  grep -q 'RESUME_STEP:.*STEP_3$' <<<"$out" && return 1
  return 0
}

# ── test_detect_resume_pr_number_from_checkout_only ───────────────────────

test_detect_resume_pr_number_from_checkout_only() {
  # PR number must be resolved from checkout-pr|done| line — the old
  # emoji-based fallback regex has been removed. This test verifies the
  # primary extraction still works.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|schema|info|1" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|appraise|done|simple" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|simple-fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|gate|done|auto-approved" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|IMPLEMENT|implement|done|Smooth, branch: wil-99--fix" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|VERIFY|verify|done|PASS" >>"$log"
  # checkout-pr|done|42 — the canonical PR number source
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|PR-REVIEW|checkout-pr|done|42" >>"$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|PR-REVIEW|pr-review|done|PASS" >>"$log"

  # Verify detect-resume.sh runs without error and resolves to STEP_5 (past PR-REVIEW)
  local out
  out=$(CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" cd "$tmpdir" && bash "$DETECT_RESUME_SH" WIL-99 2>/dev/null || true)
  local resume_step
  resume_step=$(echo "$out" | grep 'RESUME_STEP:' | awk '{print $2}')
  rm -rf "$tmpdir"
  # Should reach STEP_5 (past PR-REVIEW with PR done) since MAINTENANCE hasn't run yet.
  # Without the dead fallback, this must still work via checkout-pr extraction.
  [ "$resume_step" = "STEP_5" ]
}

# ── test_spawn_agent_post_loop_bearing_requires_verdict ───────────────────

test_spawn_agent_post_loop_bearing_requires_verdict() {
  # Source spawn-helper to get spawn_agent_post
  source "$PLUGIN_DIR/lib/spawn-helper.sh" 2>/dev/null || true

  # LOOP_BEARING=true without VERDICT or cycle# → must fail
  if spawn_agent_post TICKET_ID=TEST-1 RESULT=done MSG="done" LOOP_BEARING=true 2>/dev/null; then
    echo "FAIL: LOOP_BEARING=true with no VERDICT or cycle# should have failed"
    return 1
  fi

  # LOOP_BEARING=true with VERDICT → must succeed (log-writing may fail, that's OK)
  local rc=0
  spawn_agent_post TICKET_ID=TEST-1 RESULT=done VERDICT=PASS MSG="ok" LOOP_BEARING=true 2>/dev/null || rc=$?
  # rc may be non-zero from missing log files — that's fine, just not the VERDICT error
  [ "$rc" -ne 1 ] || {
    echo "FAIL: LOOP_BEARING=true with VERDICT should not fail on missing token"
    return 1
  }

  # LOOP_BEARING=true with cycle# in MSG → must not fail on verdict requirement
  rc=0
  spawn_agent_post TICKET_ID=TEST-1 RESULT=done MSG="cycle#3 reconciled" LOOP_BEARING=true 2>/dev/null || rc=$?
  [ "$rc" -ne 1 ] || {
    echo "FAIL: LOOP_BEARING=true with cycle# in MSG should satisfy the requirement"
    return 1
  }

  # LOOP_BEARING=false (default) without VERDICT → must succeed
  rc=0
  spawn_agent_post TICKET_ID=TEST-1 RESULT=done MSG="done" 2>/dev/null || rc=$?
  [ "$rc" -ne 1 ] || {
    echo "FAIL: non-loop phase without VERDICT should succeed"
    return 1
  }
}

# ── test_outcome_label_exact_match ─────────────────────────────────────────

test_outcome_label_exact_match() {
  # Verify that "Hard" does NOT match "Hard-blocked" via the jq exact-match
  # check (the old grep -qw falsely matched on hyphen boundaries).
  # NOTE: source of outcome-label-check.sh would overwrite SCRIPT_DIR,
  # so we inline the jq check directly.

  # "Hard" must NOT match when only "Hard-blocked" is present
  local issue_json='{"labels":{"nodes":[{"name":"Hard-blocked"},{"name":"bug"}]}}'
  if echo "$issue_json" | jq -e --arg ol "Hard" \
    '[.labels.nodes[]?.name? // empty] | index($ol) != null' >/dev/null 2>&1; then
    echo "FAIL: Hard falsely matched Hard-blocked"
    return 1
  fi

  # But "Hard" SHOULD match when actually present
  issue_json='{"labels":{"nodes":[{"name":"Hard"},{"name":"bug"}]}}'
  if ! echo "$issue_json" | jq -e --arg ol "Hard" \
    '[.labels.nodes[]?.name? // empty] | index($ol) != null' >/dev/null 2>&1; then
    echo "FAIL: Hard should match when actually present"
    return 1
  fi
}

# ── test_retry_classify_429_transient ─────────────────────────────────────

test_retry_classify_429_transient() {
  # Source linear-api.sh to get _retry_classify
  source "$PLUGIN_DIR/lib/linear-api.sh" 2>/dev/null || true
  # HTTP 429 must be classified as transient
  local result
  result=$(_retry_classify 0 429 "{}")
  [ "$result" = "transient" ] || {
    echo "expected transient for HTTP 429, got $result"
    return 1
  }
}

# ── test_retry_classify_rate_limit_regex ──────────────────────────────────

test_retry_classify_rate_limit_regex() {
  source "$PLUGIN_DIR/lib/linear-api.sh" 2>/dev/null || true
  # "rateXlimit" (with any char where dot was unescaped) must NOT match
  local result
  result=$(_retry_classify 0 200 '{"message":"rateXlimit exceeded"}')
  [ "$result" = "permanent" ] || {
    echo "expected permanent for rateXlimit (escaped dot), got $result"
    return 1
  }
  # "rate.limit" (with literal dot) must match
  result=$(_retry_classify 0 200 '{"message":"rate.limit exceeded"}')
  [ "$result" = "transient" ] || {
    echo "expected transient for rate.limit, got $result"
    return 1
  }
  # "429" in body must match
  result=$(_retry_classify 0 200 '{"errors":[{"message":"429 rate limit"}]}')
  [ "$result" = "transient" ] || {
    echo "expected transient for 429 in body, got $result"
    return 1
  }
}

# ── test_flow_from_precondition_logic ──────────────────────────────────────

test_flow_from_precondition_logic() {
  # Verify the from-precondition check: extract "from" field, compare against
  # current state. This test exercises the jq extraction and comparison logic
  # without needing a Linear API mock.
  local tmpdir
  tmpdir=$(mktemp -d)

  # Test 1: "from" present and matches → no warning
  local def='{"from":"Todo","to":"In Progress"}'
  local expected_from current_state
  expected_from=$(echo "$def" | jq -r '.from // empty')
  current_state="Todo"
  local should_warn="false"
  if [ -n "$expected_from" ] && [ "$expected_from" != "null" ]; then
    if [ "$current_state" != "$expected_from" ]; then
      should_warn="true"
    fi
  fi
  [ "$should_warn" = "false" ] || {
    rm -rf "$tmpdir"
    echo "legal transition incorrectly flagged"
    return 1
  }

  # Test 2: "from" present and mismatches → warn
  current_state="Backlog"
  should_warn="false"
  if [ -n "$expected_from" ] && [ "$expected_from" != "null" ]; then
    if [ "$current_state" != "$expected_from" ]; then
      should_warn="true"
    fi
  fi
  [ "$should_warn" = "true" ] || {
    rm -rf "$tmpdir"
    echo "illegal transition not flagged"
    return 1
  }

  # Test 3: "from" absent → skip check (no warn)
  def='{"to":"Done"}'
  expected_from=$(echo "$def" | jq -r '.from // empty')
  current_state="Backlog"
  should_warn="false"
  if [ -n "$expected_from" ] && [ "$expected_from" != "null" ]; then
    if [ "$current_state" != "$expected_from" ]; then
      should_warn="true"
    fi
  fi
  [ "$should_warn" = "false" ] || {
    rm -rf "$tmpdir"
    echo "absent from incorrectly flagged"
    return 1
  }

  # Test 4: "from": null → skip check (no warn)
  def='{"from":null,"to":"Done"}'
  expected_from=$(echo "$def" | jq -r '.from // empty')
  current_state="Backlog"
  should_warn="false"
  if [ -n "$expected_from" ] && [ "$expected_from" != "null" ]; then
    if [ "$current_state" != "$expected_from" ]; then
      should_warn="true"
    fi
  fi
  [ "$should_warn" = "false" ] || {
    rm -rf "$tmpdir"
    echo "null from incorrectly flagged"
    return 1
  }

  rm -rf "$tmpdir"
}

# ── flow.sh test helpers (tracker-flow-projection-cutover) ─────────────────
# flow.sh performs no tracker I/O, so these tests need no linear-api.sh
# stub at all — CLAUDE_SKILLS_LIB points straight at the real lib dir, and
# fixtures are plain manifest.json files under a scratch REPOS_ROOT.
# FLEET_BOARD_DRIVERS=none disables flow.sh's own exit-time outbox drain
# (task 6.1) for these tests — it would otherwise dispatch to the real
# linear driver, which needs live Linear credentials this suite must never
# depend on.

_flow_seed_manifest() {
  # _flow_seed_manifest <repos_root> <tid> [init]
  # stage defaults to "Todo" — every real ticket already has SOME stage by
  # the time a mid-pipeline trigger (implement-outcome, needs-info, ...)
  # fires, since appraise-start's "to":"Todo" is always the first-ever
  # transition. Tests that care about a different starting stage overwrite
  # it via _flow_set_manifest_field afterward.
  local repos_root="$1" tid="$2" init="${3:-INIT-1}"
  mkdir -p "$repos_root/.ticket-auto/initiatives/_index" \
    "$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner"
  echo "$init" >"$repos_root/.ticket-auto/initiatives/_index/${tid}.initiative"
  echo '{"type":"bug","initiative":"'"$init"'","blocked_by":[],"dispatch":false,"stage":"Todo"}' \
    >"$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner/manifest.json"
}

_flow_manifest_path() {
  local repos_root="$1" tid="$2" init="${3:-INIT-1}"
  echo "$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner/manifest.json"
}

_flow_set_manifest_field() {
  # _flow_set_manifest_field <manifest_path> <jq_filter>
  local manifest="$1" filter="$2"
  jq "$filter" "$manifest" >"$manifest.tmp" && mv "$manifest.tmp" "$manifest"
}

_flow_run() {
  # _flow_run <tmpdir> <tid> <trigger> [extra flow.sh args...]
  local tmpdir="$1" tid="$2" trigger="$3"
  shift 3
  FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="$tmpdir/logs/${tid}-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
    FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" "$tid" "$trigger" "$@"
}

_flow_run_person() {
  # _flow_run, as a person at a terminal (no agent variables, a pty).
  local tmpdir="$1" tid="$2" trigger="$3"
  shift 3
  FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="$tmpdir/logs/${tid}-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
    FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    human_pty x "$FLOW_SH" "$tid" "$trigger" "$@"
}

# ── test_flow_implement_outcome_logs_line ────────────────────────────────────
# flow.sh's implement-outcome trigger must write the dedicated
# IMPLEMENT|implement-outcome|info| line itself, so outcome-label-check.sh's
# guard can never drift from the actual mutation (issue #165) — the label
# it once guarded no longer exists (D10), but the log line is still the
# contract outcome-label-check.sh reads.

test_flow_implement_outcome_logs_line() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99

  _flow_run "$tmpdir" WIL-99 implement-outcome --data outcome=Hard >/dev/null 2>&1
  local rc=$?

  local log="$tmpdir/logs/WIL-99-pipeline.log"
  local found=1
  grep -q '^[^|]*|IMPLEMENT|implement-outcome|info|Hard$' "$log" 2>/dev/null && found=0
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$found" -eq 0 ]
}

# D3: implement-outcome always has to=null and no label delta (after the
# {outcome} placeholder strip) — a structurally nil-effect trigger every
# single time, not merely "idempotent this once". It must still emit (and
# log) on every invocation; the old idempotent-skip early-exit silently
# dropping this event is exactly the defect D3 documents.
test_flow_implement_outcome_logs_line_on_repeat() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99

  _flow_run "$tmpdir" WIL-99 implement-outcome --data outcome=Hard >/dev/null 2>&1
  _flow_run "$tmpdir" WIL-99 implement-outcome --data outcome=Hard >/dev/null 2>&1

  local log="$tmpdir/logs/WIL-99-pipeline.log"
  local count outbox_count
  count=$(grep -c '^[^|]*|IMPLEMENT|implement-outcome|info|Hard$' "$log" 2>/dev/null || echo 0)
  outbox_count=$(wc -l <"$tmpdir/logs/WIL-99-outbox.jsonl" 2>/dev/null || echo 0)
  rm -rf "$tmpdir"
  [ "$count" -eq 2 ] && [ "$outbox_count" -eq 2 ]
}

# ── crash-window cases (flow-local-transitions spec: "exactly one event
# per invocation, across every crash window") ───────────────────────────────

# A pending_event present on entry (simulating a crash between the
# transition's manifest write and emit_event returning) is emitted before
# any new transition is computed, then cleared.
test_flow_pending_event_on_entry_is_emitted_then_cleared() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" \
    '.rev = 3 | .pending_event = {"event":"appraise-started","data":{"complexity":"simple"}}'

  _flow_run "$tmpdir" WIL-99 appraise-complete >/dev/null 2>&1
  local rc=$?

  local outbox="$tmpdir/logs/WIL-99-outbox.jsonl"
  local pending_emitted=1
  grep -q '"event":"appraise-started"' "$outbox" 2>/dev/null && pending_emitted=0
  local pending_idem
  pending_idem=$(grep '"event":"appraise-started"' "$outbox" 2>/dev/null | jq -r '.idem')
  local pending_cleared
  pending_cleared=$(jq -r '.pending_event // "absent"' "$manifest" 2>/dev/null)
  local new_event_present=1
  grep -q '"event":"appraise-completed"' "$outbox" 2>/dev/null && new_event_present=0

  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$pending_emitted" -eq 0 ] && [ "$pending_idem" = "WIL-99:3" ] &&
    [ "$pending_cleared" = "absent" ] && [ "$new_event_present" -eq 0 ]
}

# A re-emission with a matching idem key (the pending_event was already
# fully emitted before the crash, only the clear step was interrupted)
# appends nothing — the outbox already has that record.
test_flow_pending_event_matching_idem_appends_nothing() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" \
    '.rev = 3 | .pending_event = {"event":"appraise-started","data":{"complexity":"simple"}}'
  local outbox="$tmpdir/logs/WIL-99-outbox.jsonl"
  mkdir -p "$tmpdir/logs"
  echo '{"seq":1,"tid":"WIL-99","ts":"2026-01-01T00:00:00Z","gen":0,"event":"appraise-started","data":{"complexity":"simple"},"from_hint":null,"idem":"WIL-99:3"}' >"$outbox"

  _flow_run "$tmpdir" WIL-99 appraise-complete >/dev/null 2>&1
  local rc=$?

  local pending_started_count
  pending_started_count=$(grep -c '"event":"appraise-started"' "$outbox" 2>/dev/null || echo 0)
  local total_count
  total_count=$(wc -l <"$outbox" 2>/dev/null || echo 0)

  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$pending_started_count" -eq 1 ] && [ "$total_count" -eq 2 ]
}

# Two distinct transitions produce two distinct outbox records with
# consecutive seqs and distinct idem keys.
test_flow_two_distinct_transitions_produce_two_records() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99

  _flow_run "$tmpdir" WIL-99 appraise-start >/dev/null 2>&1
  _flow_run "$tmpdir" WIL-99 appraise-complete >/dev/null 2>&1

  local outbox="$tmpdir/logs/WIL-99-outbox.jsonl"
  local seqs idems
  seqs=$(jq -r '.seq' "$outbox" 2>/dev/null | tr '\n' ',')
  idems=$(jq -r '.idem' "$outbox" 2>/dev/null | sort -u | wc -l)

  rm -rf "$tmpdir"
  [ "$seqs" = "1,2," ] && [ "$idems" -eq 2 ]
}

# ── human-approve/pr-iterate --provenance manifest write (tracker-inbound-
# approval Track B Phase B4; tracker-approval-by-script made this the
# authoritative decision fact, not an informational mirror) ────────────────

test_flow_human_approve_provenance_policy_writes_manifest() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "Approve"'

  _flow_run "$tmpdir" WIL-99 human-approve --provenance policy >/dev/null 2>&1
  local rc=$?

  local approved provenance stage
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  provenance=$(jq -r '.approval_provenance // empty' "$manifest" 2>/dev/null)
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  # human-cost-evidence D2: the event says which kind of approval it was.
  local ev_prov
  ev_prov=$(jq -r 'select(.event == "human-approved") | .data.provenance' "$tmpdir/logs/WIL-99-outbox.jsonl" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$approved" = "true" ] && [ "$provenance" = "policy" ] && [ "$stage" = "Ready" ] &&
    [ "$ev_prov" = "policy" ]
}

test_flow_human_approve_defaults_to_human_provenance() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "Approve"'

  _flow_run_person "$tmpdir" WIL-99 human-approve >/dev/null 2>&1
  local rc=$?

  local provenance
  provenance=$(jq -r '.approval_provenance // empty' "$manifest" 2>/dev/null)
  local ev_prov
  ev_prov=$(jq -r 'select(.event == "human-approved") | .data.provenance' "$tmpdir/logs/WIL-99-outbox.jsonl" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$provenance" = "human" ] && [ "$ev_prov" = "human" ]
}

test_flow_re_claim_clears_manifest_approval() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "Ready" | .approved = true | .approval_provenance = "human"'

  _flow_run "$tmpdir" WIL-99 re-claim >/dev/null 2>&1
  local rc=$?

  local approved provenance
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  provenance=$(jq -r '.approval_provenance // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ -z "$approved" ] && [ -z "$provenance" ]
}

# A lib folder whose set_ticket_approval always fails, every other script the
# real one (links). Printed: the folder.
_flow_lib_approval_write_fails() {
  local tmpdir="$1" f
  mkdir -p "$tmpdir/lib"
  ln -s "$PLUGIN_DIR/skills" "$tmpdir/skills"
  for f in "$PLUGIN_DIR"/lib/*; do
    ln -s "$f" "$tmpdir/lib/$(basename "$f")"
  done
  rm -f "$tmpdir/lib/manifest-write.sh"
  printf 'source "%s/lib/manifest-write.sh"\nset_ticket_approval() { return 1; }\n' "$PLUGIN_DIR" \
    >"$tmpdir/lib/manifest-write.sh"
  echo "$tmpdir/lib"
}

# A ticket must never keep an approval across re-claim, implement-complete or
# cancel. The clear comes first: when it fails, nothing is applied (exit 1,
# the manifest and the outbox untouched) and the log says why.
test_flow_approval_clear_failure_applies_nothing() {
  local trigger tmpdir lib manifest log rc before after ev bad=0
  for trigger in re-claim implement-complete cancel; do
    tmpdir=$(mktemp -d)
    mkdir -p "$tmpdir/logs"
    _flow_seed_manifest "$tmpdir/repos" WIL-99
    manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
    _flow_set_manifest_field "$manifest" '.stage = "Ready" | .approved = true | .approval_provenance = "human"'
    lib=$(_flow_lib_approval_write_fails "$tmpdir")
    log="$tmpdir/logs/WIL-99-pipeline.log"
    before=$(cksum <"$manifest")
    rc=0
    env -u FLEET_WORKER_PID -u FLEET_GENERATION FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
      CLAUDE_SKILLS_LIB="$lib" LOG_FILE="$log" TICKET_FLOW_LOCK_DIR="$tmpdir/logs" \
      REPOS_ROOT="$tmpdir/repos" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
      "$FLOW_SH" WIL-99 "$trigger" --reason "why" >/dev/null 2>&1 || rc=$?
    after=$(cksum <"$manifest")
    ev=0
    [ ! -s "$tmpdir/logs/WIL-99-outbox.jsonl" ] || ev=$(wc -l <"$tmpdir/logs/WIL-99-outbox.jsonl" | tr -d ' ')
    if [ "$rc" -ne 1 ] || [ "$before" != "$after" ] || [ "$ev" != "0" ] ||
      ! grep -q "|META|flow-refused|fail|APPROVAL_CLEAR_FAILED trigger=${trigger} " "$log" 2>/dev/null; then
      echo "$trigger: rc=$rc events=$ev manifest $([ "$before" = "$after" ] && echo kept || echo changed); log: $(grep -c APPROVAL_CLEAR_FAILED "$log" 2>/dev/null)"
      bad=1
    fi
    rm -rf "$tmpdir"
  done
  [ "$bad" -eq 0 ]
}

# The clear worked and the transition write then failed: the trigger is
# refused as before (exit 1), and the log says the approval is gone and must
# be given again. Without a cleared approval that second line is not written.
test_flow_transition_failure_after_clear_is_logged() {
  local tmpdir manifest log rc approved had n bad=0
  for had in yes no; do
    tmpdir=$(mktemp -d)
    mkdir -p "$tmpdir/logs" "$tmpdir/lib"
    _flow_seed_manifest "$tmpdir/repos" WIL-99
    manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
    _flow_set_manifest_field "$manifest" '.stage = "Ready"'
    [ "$had" = no ] || _flow_set_manifest_field "$manifest" '.approved = true | .approval_provenance = "human"'
    ln -s "$PLUGIN_DIR/skills" "$tmpdir/skills"
    local f
    for f in "$PLUGIN_DIR"/lib/*; do
      ln -s "$f" "$tmpdir/lib/$(basename "$f")"
    done
    rm -f "$tmpdir/lib/manifest-write.sh"
    printf 'source "%s/lib/manifest-write.sh"\nset_ticket_transition() { return 1; }\n' "$PLUGIN_DIR" \
      >"$tmpdir/lib/manifest-write.sh"
    log="$tmpdir/logs/WIL-99-pipeline.log"
    rc=0
    env -u FLEET_WORKER_PID -u FLEET_GENERATION FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
      CLAUDE_SKILLS_LIB="$tmpdir/lib" LOG_FILE="$log" TICKET_FLOW_LOCK_DIR="$tmpdir/logs" \
      REPOS_ROOT="$tmpdir/repos" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
      "$FLOW_SH" WIL-99 re-claim >/dev/null 2>&1 || rc=$?
    approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
    n=$(grep -c '|META|flow-warn|warn|APPROVAL_CLEARED_NOT_APPLIED trigger=re-claim ' "$log" 2>/dev/null) || n=0
    if [ "$rc" -ne 1 ] || [ -n "$approved" ] || ! grep -q 'MANIFEST_WRITE_FAILED' "$log" 2>/dev/null ||
      { [ "$had" = yes ] && [ "$n" != 1 ]; } || { [ "$had" = no ] && [ "$n" != 0 ]; }; then
      echo "approval=$had: rc=$rc approved=$approved cleared-lines=$n"
      bad=1
    fi
    rm -rf "$tmpdir"
  done
  [ "$bad" -eq 0 ]
}

# An approval that could not be written is no approval: the transition
# stands (the gates hold an unapproved ticket) and the log says so.
test_flow_approval_write_failure_is_logged() {
  local tmpdir lib manifest log rc=0 approved warned=1
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "Approve"'
  lib=$(_flow_lib_approval_write_fails "$tmpdir")
  log="$tmpdir/logs/WIL-99-pipeline.log"
  env -u FLEET_WORKER_PID -u FLEET_GENERATION FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$lib" LOG_FILE="$log" TICKET_FLOW_LOCK_DIR="$tmpdir/logs" \
    REPOS_ROOT="$tmpdir/repos" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" WIL-99 human-approve --provenance policy >/dev/null 2>&1 || rc=$?
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  grep -q '|META|flow-warn|warn|APPROVAL_WRITE_FAILED trigger=human-approve ' "$log" 2>/dev/null && warned=0
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ -z "$approved" ] && [ "$warned" -eq 0 ] || {
    echo "rc=$rc approved=$approved warned=$warned"
    return 1
  }
}

test_flow_re_claim_preserves_stage() {
  # re-claim declares to:null — the manifest's stage is still written as
  # part of the one atomic transition (set_ticket_transition always runs,
  # for the always-fresh-rev/idem reasoning flow.sh documents), but its
  # VALUE must be left unchanged rather than null/cleared.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "Ready" | .approved = true | .approval_provenance = "human"'

  _flow_run "$tmpdir" WIL-99 re-claim >/dev/null 2>&1
  local rc=$?

  local stage
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "Ready" ]
}

# ── stage manifest write (tracker-approval-by-script; now folded into the
# same set_ticket_transition write as flags/rev/pending_event) ─────────────

test_flow_implement_complete_writes_stage_and_clears_approval() {
  # implement-complete moving Ready -> Review is what makes uat-fail's
  # Review->Ready-without-reapproval path safe (design.md Risk: "uat-fail
  # returns a ticket to Ready without re-approval") — the approval fact
  # must be cleared in the same call that advances the stage.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "Ready" | .approved = true | .approval_provenance = "human"'

  _flow_run "$tmpdir" WIL-99 implement-complete >/dev/null 2>&1
  local rc=$?

  local stage approved provenance
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  provenance=$(jq -r '.approval_provenance // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "Review" ] && [ -z "$approved" ] && [ -z "$provenance" ]
}

# tracker-approval-by-script: the load-bearing invariant itself — a ticket
# that reaches uat-fail must never observe approved:true, because nothing
# re-approves it before it loops back to Ready. Seeds a manifest exactly as
# implement-complete would have already left it (no approved field).
test_uat_fail_never_observes_approved_true() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "UAT" | .flags = ["reviewed"]'

  _flow_run "$tmpdir" WIL-99 uat-fail >/dev/null 2>&1
  local rc=$?

  local approved stage
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ -z "$approved" ] && [ "$stage" = "Ready" ]
}

test_flow_uat_pass_writes_stage() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "UAT" | .flags = ["reviewed"]'

  _flow_run "$tmpdir" WIL-99 uat-pass >/dev/null 2>&1
  local rc=$?

  local stage
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "Done" ]
}

test_flow_adhoc_ticket_gets_manifest_via_flow() {
  # A ticket with no pre-existing manifest and no initiative index entry —
  # ensure_ticket_manifest, called from flow.sh, must make it addressable
  # before the approval/stage writes so a hand-created ticket isn't
  # silently no-op'd.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/repos"
  # Deliberately no manifest seeded — no index entry, no manifest.

  _flow_run_person "$tmpdir" WIL-99 human-approve >/dev/null 2>&1
  local rc=$?

  local init
  init=$(cat "$tmpdir/repos/.ticket-auto/initiatives/_index/WIL-99.initiative" 2>/dev/null)
  local manifest="$tmpdir/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-99/planner/manifest.json"
  local approved stage
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$init" = "_adhoc" ] && [ "$approved" = "true" ] && [ "$stage" = "Ready" ]
}

# ── ILLEGAL_TRANSITION warn must not abort flow.sh (GitHub #530) ────────────
# appraise-start declares an ARRAY `from` (["Backlog","Todo"]). When the
# warn-only from-check fires it used to interpolate the pretty-printed array
# into a JSON string, hb_write rejected the invalid DETAIL with rc 1, and
# `set -e` killed flow.sh before the transition ran — but only when
# HB_LOG_FILE was set. The ticket starts in Review so the warn fires: a fresh
# ticket no longer warns (GitHub #766, tests/test-initial-stage.sh).
test_flow_illegal_transition_warn_array_from_is_non_fatal() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/repos"
  local hb="$tmpdir/logs/WIL-99-heartbeat.log"
  _flow_seed_manifest "$tmpdir/repos" WIL-99 _adhoc
  _flow_set_manifest_field "$(_flow_manifest_path "$tmpdir/repos" WIL-99 _adhoc)" '.stage = "Review"'

  local rc=0
  HB_LOG_FILE="$hb" _flow_run "$tmpdir" WIL-99 appraise-start --data complexity=simple \
    >/dev/null 2>&1 || rc=$?

  local warn_line detail_ok=1 expected
  warn_line=$(grep '|gate|flow-warn|warn|ILLEGAL_TRANSITION|' "$hb" 2>/dev/null | tail -1)
  if [ -n "$warn_line" ]; then
    expected=$(printf '%s' "$warn_line" | cut -d'|' -f6- | jq -r '.expected_from' 2>/dev/null)
    [ "$expected" = "Backlog,Todo" ] && detail_ok=0
  fi
  local stage
  stage=$(jq -r '.stage // empty' \
    "$tmpdir/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-99/planner/manifest.json" 2>/dev/null)
  rm -rf "$tmpdir"
  if [ "$rc" -ne 0 ] || [ "$detail_ok" -ne 0 ] || [ "$stage" != "Todo" ]; then
    echo "rc=$rc detail_ok=$detail_ok stage=$stage warn_line=$warn_line" >&2
    return 1
  fi
}

# ── Unset REPOS_ROOT fails fast (GitHub #608) ───────────────────────────────
# Without REPOS_ROOT the manifest readers return rc 3, which the `|| true`
# guards treated as "no manifest yet": a misleading ILLEGAL_TRANSITION
# "from <none>" was logged and the write then died with a bare exit 1. Now:
# exit 13, a stderr message naming REPOS_ROOT, one META|flow-error line, no
# ILLEGAL_TRANSITION, no manifest change.
test_flow_repos_root_unset_fails_fast() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-98
  local manifest before after
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-98)
  _flow_set_manifest_field "$manifest" '.stage = "Ready" | .rev = 4'
  before=$(cat "$manifest")
  local log="$tmpdir/logs/WIL-98-pipeline.log"
  local rc=0 err
  err=$(cd "$tmpdir" && env -u REPOS_ROOT FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="$log" TICKET_TMP_DIR="$tmpdir/scratch" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" WIL-98 implement-complete 2>&1 >/dev/null) || rc=$?
  after=$(cat "$manifest")
  local illegal flow_err
  illegal=$(grep -c 'ILLEGAL_TRANSITION' "$log" 2>/dev/null || true)
  # flow-refused, not flow-error: flow-run.sh writes the flow-error line for
  # this exit, and pipeline-postmortem.sh would count both.
  flow_err=$(grep -c '|META|flow-refused|fail|REPOS_ROOT_UNSET trigger=implement-complete' "$log" 2>/dev/null || true)
  local dup_err first
  dup_err=$(grep -c '|META|flow-error|' "$log" 2>/dev/null || true)
  first=$(head -1 "$log" 2>/dev/null | cut -d'|' -f2-4)
  local outbox_lines
  outbox_lines=$(cat "$tmpdir/logs/"*outbox* 2>/dev/null | wc -l | tr -d ' ')
  rm -rf "$tmpdir"
  if [ "$rc" -ne 13 ] || [[ "$err" != *"REPOS_ROOT is not set"* ]] || [ "${illegal:-0}" -ne 0 ] ||
    [ "${flow_err:-0}" -ne 1 ] || [ "${dup_err:-0}" -ne 0 ] || [ "$first" != "META|schema|info" ] ||
    [ "$before" != "$after" ] || [ "$outbox_lines" -ne 0 ]; then
    echo "rc=$rc illegal=$illegal flow_refused=$flow_err flow_error=$dup_err first=$first outbox=$outbox_lines err=$err" >&2
    [ "$before" = "$after" ] || echo "manifest changed: $after" >&2
    return 1
  fi
}

# ── Unset REPOS_ROOT resolved by flow.sh itself (GitHub #902) ──────────────
# An agent's fresh Bash call has no REPOS_ROOT. flow.sh resolves it from the
# ticket env file, else ./CLAUDE.md, applies the trigger and logs one
# META|flow-env line. The two sources must agree (#818), else exit 13.
# _flow_run_unset_root <tmpdir> <tid> <trigger> — run from <tmpdir> with
# REPOS_ROOT unset and the scratch dir at <tmpdir>/scratch.
_flow_run_unset_root() {
  local tmpdir="$1" tid="$2" trigger="$3"
  (cd "$tmpdir" && env -u REPOS_ROOT FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="$tmpdir/logs/${tid}-pipeline.log" \
    TICKET_TMP_DIR="$tmpdir/scratch" TICKET_FLOW_LOCK_DIR="$tmpdir/logs" \
    FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" "$FLOW_SH" "$tid" "$trigger")
}

_flow_env_file() {
  # _flow_env_file <tmpdir> <tid> <root> — the env file spawn_write_env writes.
  mkdir -p -m 700 "$1/scratch"
  (umask 077 && printf 'export TICKET_ID="%s"\nexport REPOS_ROOT="%s"\n' "$2" "$3" \
    >"$1/scratch/ticket-auto-$2-env.sh")
}

test_flow_unset_root_resolved_from_claude_md() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-902
  printf '`REPOS_ROOT`: `%s`\n' "$tmpdir/repos" >"$tmpdir/CLAUDE.md"
  _flow_run_unset_root "$tmpdir" WIL-902 needs-info >/dev/null 2>&1 || rc=$?
  local flags envl
  flags=$(jq -c '.flags // []' "$(_flow_manifest_path "$tmpdir/repos" WIL-902)")
  envl=$(grep -c '|META|flow-env|info|REPOS_ROOT resolved from the ./CLAUDE.md' "$tmpdir/logs/WIL-902-pipeline.log" || true)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [[ "$flags" == *needs-info* ]] && [ "$envl" = "1" ] || {
    echo "rc=$rc flags=$flags flow-env=$envl" >&2
    return 1
  }
}

test_flow_unset_root_resolved_from_env_file() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-903
  _flow_env_file "$tmpdir" WIL-903 "$tmpdir/repos"
  _flow_run_unset_root "$tmpdir" WIL-903 needs-info >/dev/null 2>&1 || rc=$?
  local flags envl
  flags=$(jq -c '.flags // []' "$(_flow_manifest_path "$tmpdir/repos" WIL-903)")
  envl=$(grep -c '|META|flow-env|info|REPOS_ROOT resolved from the ticket env file' "$tmpdir/logs/WIL-903-pipeline.log" || true)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [[ "$flags" == *needs-info* ]] && [ "$envl" = "1" ] || {
    echo "rc=$rc flags=$flags flow-env=$envl" >&2
    return 1
  }
}

test_flow_unset_root_sources_disagree_refuses() {
  local tmpdir rc=0 err before after
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/other"
  _flow_seed_manifest "$tmpdir/repos" WIL-904
  _flow_env_file "$tmpdir" WIL-904 "$tmpdir/repos"
  printf 'REPOS_ROOT: %s\n' "$tmpdir/other" >"$tmpdir/CLAUDE.md"
  before=$(cat "$(_flow_manifest_path "$tmpdir/repos" WIL-904)")
  err=$(_flow_run_unset_root "$tmpdir" WIL-904 needs-info 2>&1 >/dev/null) || rc=$?
  after=$(cat "$(_flow_manifest_path "$tmpdir/repos" WIL-904)")
  local refused
  refused=$(grep -c '|META|flow-refused|fail|REPOS_ROOT_AMBIGUOUS' "$tmpdir/logs/WIL-904-pipeline.log" || true)
  rm -rf "$tmpdir"
  [ "$rc" -eq 13 ] && [ "$before" = "$after" ] && [ "$refused" = "1" ] &&
    [[ "$err" == *"different REPOS_ROOT values"* ]] || {
    echo "rc=$rc refused=$refused err=$err" >&2
    return 1
  }
}

# A value with an escape character is refused and never printed (#818).
test_flow_unset_root_not_plain_text_refuses() {
  local tmpdir rc=0 err
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-905
  printf 'REPOS_ROOT: %s\033[2J\n' "$tmpdir/repos" >"$tmpdir/CLAUDE.md"
  err=$(_flow_run_unset_root "$tmpdir" WIL-905 needs-info 2>&1 >/dev/null) || rc=$?
  rm -rf "$tmpdir"
  [ "$rc" -eq 13 ] && [[ "$err" == *"not plain text"* ]] && [[ "$err" != *$'\033'* ]] || {
    echo "rc=$rc err=$err" >&2
    return 1
  }
}

# With REPOS_ROOT set and no manifest yet, appraise-start still bootstraps
# the ticket (the rc 1 "no manifest yet" path is unchanged).
test_flow_repos_root_set_no_manifest_still_works() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/repos"
  local rc=0
  _flow_run "$tmpdir" WIL-97 appraise-start --data complexity=simple >/dev/null 2>&1 || rc=$?
  local stage
  stage=$(jq -r '.stage // empty' \
    "$tmpdir/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-97/planner/manifest.json" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "Todo" ]
}

# ── needs-info round-trip (human-hold-protocol task 7.4) ───────────────────
# human-hold-protocol reuses `needs-info` unchanged as the human-signal
# flag for a hold — set adds it to the manifest's flags, resolved removes
# it, neither touches stage.

_flow_dry_run() {
  # _flow_dry_run <tid> <trigger> <current_flags_json> [current_stage]
  # Echoes flow.sh's --dry-run JSON.
  local tid="$1" trigger="$2" flags_json="${3:-[]}" stage="${4:-Todo}"
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" "$tid"
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" "$tid")
  jq --arg s "$stage" --argjson f "$flags_json" '.stage = $s | .flags = $f' \
    "$manifest" >"$manifest.tmp" && mv "$manifest.tmp" "$manifest"
  local out
  out=$(_flow_run "$tmpdir" "$tid" "$trigger" --dry-run 2>/dev/null)
  rm -rf "$tmpdir"
  echo "$out"
}

test_needs_info_set_adds_the_flag() {
  local out
  out=$(_flow_dry_run WIL-99 needs-info '[]')
  echo "$out" | jq -e '.computed.flags | index("needs-info") != null' >/dev/null 2>&1
}

test_needs_info_resolved_removes_the_flag() {
  local out
  out=$(_flow_dry_run WIL-99 needs-info-resolved '["needs-info"]')
  ! echo "$out" | jq -e '.computed.flags | index("needs-info") != null' >/dev/null 2>&1
}

test_needs_info_does_not_change_stage() {
  local out current_stage computed_stage
  out=$(_flow_dry_run WIL-99 needs-info '[]' Todo)
  current_stage=$(echo "$out" | jq -r '.current.stage')
  computed_stage=$(echo "$out" | jq -r '.computed.stage')
  [ "$current_stage" = "$computed_stage" ] && [ "$computed_stage" = "Todo" ]
}

# ── needs-adr round-trip (adr-governance-gate task 10.12) ───────────────────
# Same shape as the needs-info round-trip above — a distinct label with its
# own trigger pair.

test_needs_adr_set_adds_the_flag() {
  local out
  out=$(_flow_dry_run WIL-99 needs-adr '[]')
  echo "$out" | jq -e '.computed.flags | index("needs-adr") != null' >/dev/null 2>&1
}

test_needs_adr_resolved_removes_the_flag() {
  local out
  out=$(_flow_dry_run WIL-99 needs-adr-resolved '["needs-adr"]')
  ! echo "$out" | jq -e '.computed.flags | index("needs-adr") != null' >/dev/null 2>&1
}

test_needs_adr_does_not_change_stage() {
  local out current_stage computed_stage
  out=$(_flow_dry_run WIL-99 needs-adr '[]' Todo)
  current_stage=$(echo "$out" | jq -r '.current.stage')
  computed_stage=$(echo "$out" | jq -r '.computed.stage')
  [ "$current_stage" = "$computed_stage" ] && [ "$computed_stage" = "Todo" ]
}

# ── test_state_machine_single_source ───────────────────────────────────────

test_state_machine_single_source() {
  # state-machine.json was renamed to workflow.json
  # (tracker-event-vocabulary-and-emitter, Section 4): no state-machine.json
  # should remain anywhere in the plugin tree, and exactly one workflow.json
  # must exist — the canonical copy at skills/ticket-flow/workflow.json.
  local stale_count
  stale_count=$(find "$PLUGIN_DIR" -name "state-machine.json" -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null | wc -l)
  [ "$stale_count" -eq 0 ] || {
    echo "expected 0 remaining state-machine.json files, found $stale_count"
    return 1
  }
  local count
  count=$(find "$PLUGIN_DIR" -name "workflow.json" -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null | wc -l)
  [ "$count" -eq 1 ] || {
    echo "expected exactly 1 workflow.json, found $count"
    return 1
  }
  # Verify the sole copy is at the expected path
  [ -f "$PLUGIN_DIR/skills/ticket-flow/workflow.json" ] || {
    echo "canonical workflow.json missing at skills/ticket-flow/"
    return 1
  }
}

# ── verdict gate (VERDICT_FAIL_NOT_ENFORCED, issue #368) ────────────────────
# A trailing FAIL/BLOCK verifier-result must block a verdict_gate-declared
# trigger (pr-review-pass-done, pr-review-pass-uat, uat-pass) from applying
# its transition, unless a later PASS/WARN for the same (verifier, phase)
# supersedes it or a human passes --override. Absence of any verifier-result
# must not block.

_flow_verdict_manifest() {
  # Seeds a manifest at stage=Review — pr-review-pass-done's "from" state.
  local repos_root="$1" tid="$2"
  _flow_seed_manifest "$repos_root" "$tid"
  local manifest
  manifest=$(_flow_manifest_path "$repos_root" "$tid")
  _flow_set_manifest_field "$manifest" '.stage = "Review"'
}

_write_fail_verdict_line() {
  # Appends one FAIL verifier-result line to $1, for verifier=$2 (default
  # live_backend) phase=$3 (default VERIFY).
  local log="$1" verifier="${2:-live_backend}" phase="${3:-VERIFY}"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|verifier-result|info|{\"verifier\":\"${verifier}\",\"verdict\":\"FAIL\",\"score\":0.5,\"criteria_met\":3,\"criteria_total\":6,\"attempt\":1,\"phase\":\"${phase}\"}" >>"$log"
}

# tracker-flow-projection-cutover task 7.3: a verdict-gate refusal (exit
# 11) leaves the outbox with no pr-review-passed record — the emission now
# lives on the transition path itself (flow.sh's emits declaration), after
# the verdict gate, so a refused transition never reaches it.
test_flow_verdict_gate_blocks_trailing_fail() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  _write_fail_verdict_line "$log"

  local rc=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-done >/dev/null 2>&1 || rc=$?

  local blocked_logged=1
  grep -q 'META|verdict-gate|fail' "$log" && blocked_logged=0
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  local stage
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  local outbox_has_pass_event=1
  [ -f "$tmpdir/logs/WIL-99-outbox.jsonl" ] &&
    grep -q '"event":"pr-review-passed"' "$tmpdir/logs/WIL-99-outbox.jsonl" &&
    outbox_has_pass_event=0

  rm -rf "$tmpdir"
  [ "$rc" -eq 11 ] && [ "$blocked_logged" -eq 0 ] && [ "$stage" = "Review" ] && [ "$outbox_has_pass_event" -eq 1 ] || {
    echo "rc=$rc blocked_logged=$blocked_logged stage=$stage outbox_has_pass_event=$outbox_has_pass_event"
    return 1
  }
}

test_flow_verdict_gate_override_bypasses() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  _write_fail_verdict_line "$log"

  local rc=0
  env -u FLEET_WORKER_PID -u FLEET_GENERATION bash -c "$(declare -f _flow_run); PLUGIN_DIR='$PLUGIN_DIR' FLOW_SH='$FLOW_SH' _flow_run '$tmpdir' WIL-99 pr-review-pass-done --override 'manually verified per WIL-79'" >/dev/null 2>&1 || rc=$?

  local override_logged=1
  grep -q 'META|verdict-override|info|.*reason=manually verified per WIL-79' "$log" && override_logged=0
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  local stage
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)

  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$override_logged" -eq 0 ] && [ "$stage" = "Done" ] || {
    echo "rc=$rc override_logged=$override_logged stage=$stage"
    return 1
  }
}

# needs-info-resolved releases a person's hold: a fleetd worker is refused with
# exit 15 and nothing changes; a session that is no worker still clears it.
test_flow_needs_info_resolved_refused_in_a_fleet_worker() {
  local tmpdir how rc manifest before
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" '.stage = "Ready" | .flags = ["needs-info"]'
  before=$(cksum <"$manifest")
  for how in pid env dry; do
    rc=0
    case "$how" in
    pid) FLEET_WORKER_PID=$$ _flow_run "$tmpdir" WIL-99 needs-info-resolved >/dev/null 2>&1 || rc=$? ;;
    env) FLEET_GENERATION=1 _flow_run "$tmpdir" WIL-99 needs-info-resolved >/dev/null 2>&1 || rc=$? ;;
    dry) FLEET_WORKER_PID=$$ _flow_run "$tmpdir" WIL-99 needs-info-resolved --dry-run >/dev/null 2>&1 || rc=$? ;;
    esac
    [ "$rc" -eq 15 ] || {
      echo "$how: expected exit 15, got $rc"
      rm -rf "$tmpdir"
      return 1
    }
    [ "$(cksum <"$manifest")" = "$before" ] || {
      echo "$how: the manifest changed"
      rm -rf "$tmpdir"
      return 1
    }
  done
  rc=0
  (
    unset FLEET_WORKER_PID FLEET_GENERATION
    export CLAUDE_CODE_SESSION_ID=a-persons-session
    _flow_run "$tmpdir" WIL-99 needs-info-resolved >/dev/null 2>&1
  ) || rc=$?
  [ "$rc" -eq 0 ] && [ "$(jq -c .flags "$manifest")" = '[]' ] || {
    echo "a person's session: rc $rc, flags $(jq -c .flags "$manifest")"
    rm -rf "$tmpdir"
    return 1
  }
  rm -rf "$tmpdir"
}

# --override is a person's call. A fleetd worker (its pid or a generation in
# the environment, or --generation) is refused with exit 15 before anything
# is written; the trailing FAIL stays in force.
test_flow_override_refused_in_a_fleet_worker() {
  local how tmpdir log manifest rc stage before after bad=0
  for how in pid generation flag; do
    tmpdir=$(mktemp -d)
    mkdir -p "$tmpdir/logs"
    _flow_verdict_manifest "$tmpdir/repos" WIL-99
    log="$tmpdir/logs/WIL-99-pipeline.log"
    _write_fail_verdict_line "$log"
    manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
    before=$(cat "$log" "$manifest" | cksum)
    rc=0
    case "$how" in
    pid) FLEET_WORKER_PID=$$ _flow_run "$tmpdir" WIL-99 pr-review-pass-done --override "forced" >/dev/null 2>&1 || rc=$? ;;
    generation) FLEET_GENERATION=4 _flow_run "$tmpdir" WIL-99 pr-review-pass-done --override "forced" >/dev/null 2>&1 || rc=$? ;;
    flag) _flow_run "$tmpdir" WIL-99 pr-review-pass-done --generation 4 --override "forced" >/dev/null 2>&1 || rc=$? ;;
    esac
    after=$(cat "$log" "$manifest" | cksum)
    stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
    rm -rf "$tmpdir"
    if [ "$rc" -ne 15 ] || [ "$stage" = "Done" ] || [ "$before" != "$after" ]; then
      echo "$how: rc=$rc stage=$stage (want 15, not Done, nothing written)"
      bad=1
    fi
  done
  [ "$bad" -eq 0 ]
}

test_flow_verdict_gate_pass_supersedes_fail() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  _write_fail_verdict_line "$log"
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|verifier-result|info|{\"verifier\":\"live_backend\",\"verdict\":\"PASS\",\"score\":1.0,\"criteria_met\":6,\"criteria_total\":6,\"attempt\":2,\"phase\":\"VERIFY\"}" >>"$log"

  local rc=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-done >/dev/null 2>&1 || rc=$?

  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  local stage
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "Done" ]
}

test_flow_verdict_gate_no_verifier_result_passes() {
  # Backward compatibility: a ticket with zero verifier-result entries
  # (every ticket predating this gate) must transition exactly as before.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  : >"$tmpdir/logs/WIL-99-pipeline.log"

  local rc=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-done >/dev/null 2>&1 || rc=$?

  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  local stage
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "Done" ]
}

test_flow_verdict_gate_skipped_when_not_declared() {
  # needs-info carries no verdict_gate — a trailing FAIL must not block a
  # trigger that never opted in.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  _write_fail_verdict_line "$log"

  local rc=0 out
  out=$(_flow_run "$tmpdir" WIL-99 needs-info 2>&1) || rc=$?
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] || {
    echo "rc=$rc output=$out"
    return 1
  }
}

test_flow_verdict_gate_fails_open_without_verifier_result_lib() {
  # Version-skew guard: a runtime lib dir carrying a verifier-result.sh
  # that predates verifier_latest_verdict (e.g. mid-rollout skew) must not
  # make the gate reference an undefined function — it degrades to a no-op
  # rather than erroring the transition out. heartbeat.sh/epic-
  # precondition.sh are the only two flow.sh sources unconditionally (no
  # fallback candidate) — everything else it needs (events.sh, manifest-
  # write.sh, fence-check.sh) falls back to the real
  # $SCRIPT_DIR/../../lib/ copy, so this partial lib dir only needs to
  # shadow verifier-result.sh with an empty stub.
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/lib"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  cp "$PLUGIN_DIR/lib/heartbeat.sh" "$PLUGIN_DIR/lib/epic-precondition.sh" "$PLUGIN_DIR/lib/worker-zone.sh" "$tmpdir/lib/"
  echo "#!/usr/bin/env bash" >"$tmpdir/lib/verifier-result.sh"
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  _write_fail_verdict_line "$log"

  local rc=0
  FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$tmpdir/lib" LOG_FILE="$log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
    FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" WIL-99 pr-review-pass-done >/dev/null 2>&1 || rc=$?

  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  local stage
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "Done" ]
}

# ── verdict gate: latest record wins (GitHub #598 / #610) ──────────────────

_flow_stage() {
  jq -r '.stage // empty' "$(_flow_manifest_path "$1/repos" "$2")" 2>/dev/null
}

# ── uat-pass and the ticket's pull request ───────────────────────────────────
# Done means delivered: uat-pass is refused (exit 11, nothing written to the
# manifest or the outbox) while the log records a pull request that is not
# known to be merged. No pull request on record, or a merged one, passes.

_uat_ws() {
  # _uat_ws <tmpdir>: a ticket at stage UAT whose log records pull request 7.
  mkdir -p "$1/logs"
  _flow_seed_manifest "$1/repos" WIL-99
  _flow_set_manifest_field "$(_flow_manifest_path "$1/repos" WIL-99)" '.stage = "UAT"'
  {
    echo '2026-10-01T10:00:00Z|META|pr-created|info|{"pr":7,"url":"https://example.invalid/o/r/pull/7","repo":"o/r"}'
    echo '2026-10-01T10:05:00Z|META|outcome|info|completed: STEP_6'
  } >"$1/logs/WIL-99-pipeline.log"
}
_uat_seen() { # <tmpdir> <state>: what merge-poll.sh recorded for the pull request
  printf '{"kind":"merge","tid":"WIL-99","pr":7,"state":"%s"}\n' "$2" >>"$1/logs/runs.jsonl"
}

test_flow_uat_pass_refused_while_pr_open() {
  local tmpdir rc=0 err stage
  tmpdir=$(mktemp -d)
  _uat_ws "$tmpdir"
  _uat_seen "$tmpdir" open
  err=$(_flow_run "$tmpdir" WIL-99 uat-pass 2>&1 >/dev/null) || rc=$?
  stage=$(_flow_stage "$tmpdir" WIL-99)
  local logged=1 emitted=0
  grep -q '|META|merge-gate|fail|trigger=uat-pass .*pull request 7 is open' "$tmpdir/logs/WIL-99-pipeline.log" && logged=0
  grep -q '"event":"uat-passed"' "$tmpdir/logs/WIL-99-outbox.jsonl" 2>/dev/null && emitted=1
  rm -rf "$tmpdir"
  [ "$rc" -eq 11 ] && [ "$stage" = "UAT" ] && [ "$logged" -eq 0 ] && [ "$emitted" -eq 0 ] &&
    grep -q 'Merge it' <<<"$err" && grep -q 'run the UAT step again' <<<"$err" || {
    echo "rc=$rc stage=$stage logged=$logged emitted=$emitted err=$err"
    return 1
  }
}

test_flow_uat_pass_refused_states() {
  # closed, and a pull request with no merge on record at all (after an
  # outcome or not): refused. --override is for the verdict gate only.
  local tmpdir rc stage out=""
  for case in closed unknown no-outcome override dry-run; do
    tmpdir=$(mktemp -d)
    _uat_ws "$tmpdir"
    rc=0
    case "$case" in
    closed)
      _uat_seen "$tmpdir" closed
      _flow_run "$tmpdir" WIL-99 uat-pass >/dev/null 2>&1 || rc=$?
      ;;
    unknown) _flow_run "$tmpdir" WIL-99 uat-pass >/dev/null 2>&1 || rc=$? ;;
    no-outcome)
      sed -i '/|META|outcome|/d' "$tmpdir/logs/WIL-99-pipeline.log"
      _uat_seen "$tmpdir" open
      _flow_run "$tmpdir" WIL-99 uat-pass >/dev/null 2>&1 || rc=$?
      ;;
    override)
      _uat_seen "$tmpdir" open
      _flow_run "$tmpdir" WIL-99 uat-pass --override "ship it" >/dev/null 2>&1 || rc=$?
      ;;
    dry-run)
      _uat_seen "$tmpdir" open
      _flow_run "$tmpdir" WIL-99 uat-pass --dry-run >/dev/null 2>&1 || rc=$?
      ;;
    esac
    stage=$(_flow_stage "$tmpdir" WIL-99)
    rm -rf "$tmpdir"
    [ "$rc" -eq 11 ] && [ "$stage" = "UAT" ] || out="$out $case(rc=$rc stage=$stage)"
  done
  [ -z "$out" ] || {
    echo "not refused:$out"
    return 1
  }
}

test_flow_uat_pass_allowed_when_merged_or_no_pr() {
  local tmpdir rc stage out=""
  for case in merged merged-after-open merged-in-log merged-no-outcome no-pr no-log; do
    tmpdir=$(mktemp -d)
    _uat_ws "$tmpdir"
    rc=0
    case "$case" in
    merged) _uat_seen "$tmpdir" merged ;;
    merged-after-open)
      _uat_seen "$tmpdir" open
      _uat_seen "$tmpdir" merged
      ;;
    merged-in-log) echo '2026-10-01T10:06:00Z|PR-REVIEW|merge-decision|done|merged' >>"$tmpdir/logs/WIL-99-pipeline.log" ;;
    merged-no-outcome)
      sed -i '/|META|outcome|/d' "$tmpdir/logs/WIL-99-pipeline.log"
      _uat_seen "$tmpdir" merged
      ;;
    no-pr) echo '2026-10-01T10:05:00Z|META|outcome|info|completed: STEP_6' >"$tmpdir/logs/WIL-99-pipeline.log" ;;
    no-log) rm -f "$tmpdir/logs/WIL-99-pipeline.log" ;;
    esac
    _flow_run "$tmpdir" WIL-99 uat-pass >/dev/null 2>&1 || rc=$?
    stage=$(_flow_stage "$tmpdir" WIL-99)
    rm -rf "$tmpdir"
    [ "$rc" -eq 0 ] && [ "$stage" = "Done" ] || out="$out $case(rc=$rc stage=$stage)"
  done
  [ -z "$out" ] || {
    echo "not allowed:$out"
    return 1
  }
}

test_flow_merge_gate_reads_the_tickets_own_log() {
  # A caller's LOG_FILE in another folder (a log that names no pull request)
  # does not decide: the gate reads the ticket's log in the resolved log dir.
  local tmpdir rc=0 stage
  tmpdir=$(mktemp -d)
  _uat_ws "$tmpdir"
  _uat_seen "$tmpdir" open
  mkdir -p "$tmpdir/else"
  echo '2026-10-01T10:05:00Z|META|outcome|info|completed: STEP_6' >"$tmpdir/else/WIL-99-pipeline.log"
  FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" \
    LOG_FILE="$tmpdir/else/WIL-99-pipeline.log" TICKET_FLOW_LOCK_DIR="$tmpdir/logs" \
    REPOS_ROOT="$tmpdir/repos" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" WIL-99 uat-pass >/dev/null 2>&1 || rc=$?
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc" -eq 11 ] && [ "$stage" = "UAT" ] || {
    echo "rc=$rc stage=$stage"
    return 1
  }
}

test_flow_merge_gate_reads_log_file_folder_when_resolved_dir_is_empty() {
  # The resolved log dir holds no log of the ticket; the caller's LOG_FILE
  # folder does, with an open pull request: refused, not unarmed.
  local tmpdir rc=0 stage
  tmpdir=$(mktemp -d)
  _uat_ws "$tmpdir"
  _uat_seen "$tmpdir" open
  mkdir -p "$tmpdir/anchored"
  FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" \
    LOG_FILE="$tmpdir/logs/WIL-99-pipeline.log" TICKET_FLOW_LOCK_DIR="$tmpdir/logs" \
    REPOS_ROOT="$tmpdir/repos" FLEET_PIPELINE_LOG_DIR="$tmpdir/anchored" \
    "$FLOW_SH" WIL-99 uat-pass >/dev/null 2>&1 || rc=$?
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc" -eq 11 ] && [ "$stage" = "UAT" ] || {
    echo "rc=$rc stage=$stage"
    return 1
  }
}

test_flow_merge_gate_no_anchor_uses_log_file_folder() {
  # No log dir resolves (legacy): the folder of LOG_FILE is read.
  local tmpdir rc=0 stage
  tmpdir=$(mktemp -d)
  _uat_ws "$tmpdir"
  _uat_seen "$tmpdir" open
  (cd "$tmpdir" && env -u FLEET_PIPELINE_LOG_DIR FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="$tmpdir/logs/WIL-99-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" STATE_ROOT_STRICT=false \
    "$FLOW_SH" WIL-99 uat-pass >/dev/null 2>&1) || rc=$?
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc" -eq 11 ] && [ "$stage" = "UAT" ] || {
    echo "rc=$rc stage=$stage"
    return 1
  }
}

test_flow_merge_gate_unarmed_is_loud() {
  # No ticket log at all (and no LOG_FILE, which flow.sh would create): the
  # transition goes through, and stderr says the pull request was not checked.
  local tmpdir rc=0 stage err
  tmpdir=$(mktemp -d)
  _uat_ws "$tmpdir"
  rm -f "$tmpdir/logs/WIL-99-pipeline.log"
  err=$(env -u LOG_FILE -u TAP_LOG FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" TICKET_FLOW_LOCK_DIR="$tmpdir/logs" \
    REPOS_ROOT="$tmpdir/repos" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" WIL-99 uat-pass 2>&1 >/dev/null) || rc=$?
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "Done" ] &&
    grep -q "merge gate UNARMED for 'uat-pass' on WIL-99: no pipeline log" <<<"$err" || {
    echo "rc=$rc stage=$stage err=$err"
    return 1
  }
}

test_flow_merge_gate_malformed_pr_record_is_refused() {
  # A pull request record that cannot be read is not "no pull request".
  local tmpdir rc stage out="" line
  for line in \
    '2026-10-01T10:00:00Z|META|pr-created|info|{"pr":7,"url":' \
    '2026-10-01T10:00:00Z|META|pr-created|info|{"pr":"seven","repo":"o/r"}' \
    '2026-10-01T10:00:00Z|META|pr-created|info|' \
    '2026-10-01T10:00:00Z|PR-REVIEW|checkout-pr|done|the pull request'; do
    tmpdir=$(mktemp -d)
    _uat_ws "$tmpdir"
    printf '%s\n' "$line" '2026-10-01T10:05:00Z|META|outcome|info|completed: STEP_6' >"$tmpdir/logs/WIL-99-pipeline.log"
    rc=0
    _flow_run "$tmpdir" WIL-99 uat-pass >/dev/null 2>&1 || rc=$?
    stage=$(_flow_stage "$tmpdir" WIL-99)
    rm -rf "$tmpdir"
    [ "$rc" -eq 11 ] && [ "$stage" = "UAT" ] || out="$out [${line#*|}](rc=$rc stage=$stage)"
  done
  [ -z "$out" ] || {
    echo "not refused:$out"
    return 1
  }
}

test_flow_merge_gate_only_on_uat_pass() {
  # An open pull request is the normal state at review time: the review
  # triggers are not held by it.
  local tmpdir rc=0 stage
  tmpdir=$(mktemp -d)
  _uat_ws "$tmpdir"
  _flow_set_manifest_field "$(_flow_manifest_path "$tmpdir/repos" WIL-99)" '.stage = "Review"'
  _uat_seen "$tmpdir" open
  _flow_run "$tmpdir" WIL-99 pr-review-pass-uat >/dev/null 2>&1 || rc=$?
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "UAT" ] || {
    echo "rc=$rc stage=$stage"
    return 1
  }
}

# #598 A: implement records FAIL (2 boxes left for verify), verify ticks them,
# the post-verify refresh records PASS → pr-review-pass-uat goes through.
test_flow_verdict_gate_stale_fail_then_refresh_pass_allowed() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log" tasks="$tmpdir/tasks.md"
  local rcc="$PLUGIN_DIR/lib/return-completeness-check.sh"
  printf -- '- [x] 1.1 a\n- [ ] 1.2 b\n- [ ] 1.3 c\n' >"$tasks"
  env -u LOG_FILE -u TAP_LOG CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" \
    bash "$rcc" WIL-99 --tasks-file "$tasks" --log-file "$log" >/dev/null 2>&1 || true
  local rc_before=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-uat --dry-run >/dev/null 2>&1 || rc_before=$?
  printf -- '- [x] 1.1 a\n- [x] 1.2 b\n- [x] 1.3 c\n' >"$tasks"
  env -u LOG_FILE -u TAP_LOG CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" \
    bash "$rcc" WIL-99 --tasks-file "$tasks" --log-file "$log" --refresh >/dev/null 2>&1 || true

  local rc=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-uat >/dev/null 2>&1 || rc=$?
  local stage
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc_before" -eq 11 ] && [ "$rc" -eq 0 ] && [ "$stage" = "UAT" ] || {
    echo "rc_before=$rc_before rc=$rc stage=$stage"
    return 1
  }
}

_adv_block_round() {
  local log="$1" n="$2" ts
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  {
    echo "${ts}|EXEC|adversarial-review|done|BLOCKED"
    echo "${ts}|META|verifier-result|info|{\"verifier\":\"adversarial_review\",\"verdict\":\"BLOCK\",\"score\":0.0,\"criteria_met\":2,\"criteria_total\":7,\"attempt\":${n},\"phase\":\"EXEC\"}"
    echo "${ts}|META|gate-stop|fail|ADVERSARIAL_BLOCKED — round ${n}"
  } >>"$log"
}

_adv_override() {
  # The operator script, run as a human at a terminal would run it.
  env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION HB_LOG_FILE= \
    bash "$PLUGIN_DIR/lib/adversarial-override.sh" --log-file "$1" WIL-99 \
    --reason "plan accepted after round 4" >/dev/null
}

# #610 forgery: a plain done|WARNINGS line (what an agent can write with
# plog.sh) after a BLOCK must not open the gate.
test_flow_verdict_gate_bare_done_line_still_refused() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  _adv_block_round "$log" 4
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|adversarial-review|done|WARNINGS — HUMAN OVERRIDE (no review run)" >>"$log"

  local rc=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-uat >/dev/null 2>&1 || rc=$?
  local stage
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc" -eq 11 ] && [ "$stage" = "Review" ] || {
    echo "rc=$rc stage=$stage"
    return 1
  }
}

# A record cut short by a crash does not hide the FAIL beside it: the gated
# trigger is still refused.
test_flow_verdict_gate_torn_record_still_refused() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log" ts
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  {
    echo "${ts}|META|verifier-result|info|{\"verifier\":\"live_backend\",\"verdict\":\"FAIL\",\"phase\":\"VERIFY\"}"
    echo "${ts}|META|verifier-result|info|{\"verifier\":\"pr_review\",\"verd"
  } >>"$log"
  local rc=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-uat >/dev/null 2>&1 || rc=$?
  local stage
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc" -eq 11 ] && [ "$stage" = "Review" ] || {
    echo "rc=$rc stage=$stage"
    return 1
  }
}

# #610: an operator override (adversarial-override.sh) supersedes the BLOCK.
test_flow_verdict_gate_override_then_no_block_allowed() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  _adv_block_round "$log" 3
  _adv_block_round "$log" 4
  _adv_override "$log"

  local rc=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-uat >/dev/null 2>&1 || rc=$?
  local stage
  stage=$(_flow_stage "$tmpdir" WIL-99)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$stage" = "UAT" ] || {
    echo "rc=$rc stage=$stage"
    return 1
  }
}

# #610: a fresh BLOCK after the override is not ignored.
test_flow_verdict_gate_override_then_fresh_block_refused() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  local log="$tmpdir/logs/WIL-99-pipeline.log"
  _adv_block_round "$log" 4
  _adv_override "$log"
  _adv_block_round "$log" 5

  local rc=0
  _flow_run "$tmpdir" WIL-99 pr-review-pass-uat >/dev/null 2>&1 || rc=$?
  local stage blocked=1
  stage=$(_flow_stage "$tmpdir" WIL-99)
  grep -q 'META|verdict-gate|fail|.*adversarial_review:EXEC:BLOCK' "$log" && blocked=0
  rm -rf "$tmpdir"
  [ "$rc" -eq 11 ] && [ "$blocked" -eq 0 ] && [ "$stage" = "Review" ] || {
    echo "rc=$rc blocked=$blocked stage=$stage"
    return 1
  }
}

# #598 B: no pipeline log → the gate cannot run; it must say so on stderr.
test_flow_verdict_gate_unarmed_is_loud() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99

  local rc=0 err
  err=$(env -u LOG_FILE -u TAP_LOG FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
    FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" WIL-99 pr-review-pass-uat 2>&1 >/dev/null) || rc=$?
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && grep -q 'verdict gate UNARMED' <<<"$err" || {
    echo "rc=$rc stderr=$err"
    return 1
  }
}

# A LOG_FILE that names no file (a relative path used from another folder, a
# mistyped --log-file) is "no pipeline log" too: flow.sh itself creates the
# file before the gate, so the gate read a log with no verdict and said
# nothing while the real log held a FAIL.
test_flow_verdict_gate_missing_log_is_unarmed_and_loud() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/elsewhere/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  _write_fail_verdict_line "$tmpdir/logs/WIL-99-pipeline.log"

  local rc=0 err wrong="$tmpdir/elsewhere/logs/WIL-99-pipeline.log"
  err=$(cd "$tmpdir/elsewhere" && env -u TAP_LOG FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="./logs/WIL-99-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
    FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" WIL-99 pr-review-pass-uat 2>&1 >/dev/null) || rc=$?
  local logged=1
  grep -q '|META|verdict-gate|warn|UNARMED trigger=pr-review-pass-uat — the pipeline log did not exist' "$wrong" && logged=0
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$logged" -eq 0 ] && grep -q 'verdict gate UNARMED' <<<"$err" || {
    echo "rc=$rc logged=$logged stderr=$err"
    return 1
  }
}

# An existing log with no verdict in it is armed and passes without a warning.
test_flow_verdict_gate_existing_log_is_not_unarmed() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_verdict_manifest "$tmpdir/repos" WIL-99
  : >"$tmpdir/logs/WIL-99-pipeline.log"
  local rc=0 err
  err=$(_flow_run "$tmpdir" WIL-99 pr-review-pass-uat 2>&1 >/dev/null) || rc=$?
  local logged=0
  grep -q 'UNARMED' "$tmpdir/logs/WIL-99-pipeline.log" || logged=1
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$logged" -eq 1 ] && ! grep -q 'UNARMED' <<<"$err" || {
    echo "rc=$rc logged=$logged stderr=$err"
    return 1
  }
}

# ── generation fence, end to end (review ARCH-1 / QA-1 / QA-12) ─────────────
# _flow_run hard-codes FLEET_FENCE_ENFORCE=false, so nothing exercised the
# fence through flow.sh. These run with enforcement ON and a real fence
# marker. Generation and worker identity come from the environment, exactly
# as fleetd hands them to a worker (FLEET_GENERATION, FLEET_WORKER_PID).

_flow_run_fenced() {
  # _flow_run_fenced <tmpdir> <tid> <trigger> [extra flow.sh args...]
  local tmpdir="$1" tid="$2" trigger="$3"
  shift 3
  FLEET_FENCE_ENFORCE=true FLEET_STATE_DIR="$tmpdir/state" FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="$tmpdir/logs/${tid}-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
    FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" "$tid" "$trigger" "$@"
}

_flow_fence_setup() {
  # _flow_fence_setup <tmpdir> <tid> <fenced_generation>
  local tmpdir="$1" tid="$2" gen="$3"
  mkdir -p "$tmpdir/logs" "$tmpdir/state"
  _flow_seed_manifest "$tmpdir/repos" "$tid"
  jq -n --argjson g "$gen" '{fenced_generation: $g}' >"$tmpdir/state/${tid}-fence"
}

# fleetd's respawned worker: FLEET_GENERATION above the fence, no
# --generation flag (no caller passes one). Used to exit 9 on every trigger.
test_flow_fence_env_generation_above_fence_allowed() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  _flow_fence_setup "$tmpdir" WIL-99 2
  FLEET_GENERATION=5 FLEET_WORKER_PID=$$ \
    _flow_run_fenced "$tmpdir" WIL-99 appraise-start >/dev/null 2>&1 || rc=$?
  local outbox="$tmpdir/logs/WIL-99-outbox.jsonl" gen
  gen=$(jq -r 'select(.event == "appraise-started") | .gen' "$outbox" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$gen" = "5" ]
}

test_flow_fence_env_generation_superseded_refused() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  _flow_fence_setup "$tmpdir" WIL-99 2
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  FLEET_GENERATION=2 FLEET_WORKER_PID=$$ \
    _flow_run_fenced "$tmpdir" WIL-99 appraise-start >/dev/null 2>&1 || rc=$?
  local rev outbox_exists=false
  rev=$(jq -r '.rev // "absent"' "$manifest")
  [ -e "$tmpdir/logs/WIL-99-outbox.jsonl" ] && outbox_exists=true
  rm -rf "$tmpdir"
  [ "$rc" -eq 10 ] && [ "$rev" = "absent" ] && ! $outbox_exists
}

test_flow_fence_worker_without_generation_refused() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  _flow_fence_setup "$tmpdir" WIL-99 2
  (
    unset FLEET_GENERATION
    FLEET_WORKER_PID=$$ _flow_run_fenced "$tmpdir" WIL-99 appraise-start >/dev/null 2>&1
  ) || rc=$?
  local outbox_exists=false
  [ -e "$tmpdir/logs/WIL-99-outbox.jsonl" ] && outbox_exists=true
  rm -rf "$tmpdir"
  [ "$rc" -eq 9 ] && ! $outbox_exists
}

# --generation passes flow.sh's own fence; emit_event used to read only
# FLEET_GENERATION (unset here), refuse with 9, and the event was lost while
# flow.sh reported success. One generation source for both checks now.
test_flow_fence_flag_generation_reaches_emit() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  _flow_fence_setup "$tmpdir" WIL-99 2
  (
    unset FLEET_GENERATION
    FLEET_WORKER_PID=$$ _flow_run_fenced "$tmpdir" WIL-99 appraise-start --generation 5 >/dev/null 2>&1
  ) || rc=$?
  local gen
  gen=$(jq -r 'select(.event == "appraise-started") | .gen' "$tmpdir/logs/WIL-99-outbox.jsonl" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$gen" = "5" ]
}

# A human at a terminal (/ticket-approve) or fleetd's own hold release: no
# generation and no FLEET_WORKER_PID. Not a fleetd generation, so not fenced.
test_flow_fence_non_participant_allowed() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  _flow_fence_setup "$tmpdir" WIL-99 2
  (
    unset FLEET_GENERATION FLEET_WORKER_PID
    FLEET_FENCE_ENFORCE=true FLEET_STATE_DIR="$tmpdir/state" FLEET_BOARD_DRIVERS=none \
      CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="$tmpdir/logs/WIL-99-pipeline.log" \
      TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
      FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
      human_pty x "$FLOW_SH" WIL-99 human-approve >/dev/null 2>&1
  ) || rc=$?
  local count
  count=$(grep -c '"event"' "$tmpdir/logs/WIL-99-outbox.jsonl" 2>/dev/null || echo 0)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$count" -eq 1 ]
}

# A malformed generation token is refused before anything is written, fenced
# or not (it used to pass flow.sh's fence and then break emit_event's
# --argjson, losing the event).
test_flow_malformed_generation_refused() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/state"
  FLEET_GENERATION=abc FLEET_WORKER_PID=$$ \
    _flow_run_fenced "$tmpdir" WIL-99 appraise-start >/dev/null 2>&1 || rc=$?
  local wrote=false
  [ -d "$tmpdir/repos" ] && wrote=true
  rm -rf "$tmpdir"
  [ "$rc" -ne 0 ] && ! $wrote
}

# ── emit failure must not lose the event (review ARCH-2 / QA-2 / BE-2) ──────

_flow_hold_outbox_lock() {
  # _flow_hold_outbox_lock <logs_dir> <tid> — holds emit_event's outbox lock
  # in a background `sleep` (exec'd, so killing $! releases the lock). Echoes
  # the holder pid once the lock is actually held.
  local lock="$1/.${2}-outbox.lock"
  (
    exec 8>"$lock"
    flock 8
    exec sleep 30
  ) </dev/null >/dev/null 2>&1 &
  local pid=$!
  local i
  for i in $(seq 1 50); do
    flock -n "$lock" true 2>/dev/null || break
    sleep 0.1
  done
  echo "$pid"
}

test_flow_emit_failure_keeps_pending_event() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest holder out
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  holder=$(_flow_hold_outbox_lock "$tmpdir/logs" WIL-99)
  out=$(EVENTS_LOCK_TIMEOUT_SECS=1 _flow_run "$tmpdir" WIL-99 appraise-start 2>/dev/null) || rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  local pending rev warned=1 emitted
  pending=$(jq -r '.pending_event.event // "absent"' "$manifest")
  rev=$(jq -r '.rev' "$manifest")
  grep -q '|META|flow-warn|warn|EMIT_FAILED' "$tmpdir/logs/WIL-99-pipeline.log" 2>/dev/null && warned=0
  emitted=$(printf '%s' "$out" | jq -r '.event_emitted' 2>/dev/null)

  # The next invocation replays it under its original idem key.
  local rc2=0
  _flow_run "$tmpdir" WIL-99 appraise-complete >/dev/null 2>&1 || rc2=$?
  local idems pending2
  idems=$(jq -r '.idem' "$tmpdir/logs/WIL-99-outbox.jsonl" 2>/dev/null | tr '\n' ',')
  pending2=$(jq -r '.pending_event // "absent"' "$manifest")
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$pending" = "appraise-started" ] && [ "$rev" = "1" ] &&
    [ "$warned" -eq 0 ] && [ "$emitted" = "false" ] && [ "$rc2" -eq 0 ] &&
    [ "$idems" = "WIL-99:1,WIL-99:2," ] && [ "$pending2" = "absent" ]
}

# A pending_event whose replay fails must not be overwritten by a new
# transition: flow.sh refuses (exit 12) and leaves the manifest untouched.
test_flow_pending_replay_failure_refuses_transition() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest holder
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" \
    '.rev = 3 | .pending_event = {"event":"appraise-started","data":{"complexity":"simple"}}'
  holder=$(_flow_hold_outbox_lock "$tmpdir/logs" WIL-99)
  EVENTS_LOCK_TIMEOUT_SECS=1 _flow_run "$tmpdir" WIL-99 appraise-complete >/dev/null 2>&1 || rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  local rev stage pending outbox_lines
  rev=$(jq -r '.rev' "$manifest")
  stage=$(jq -r '.stage' "$manifest")
  pending=$(jq -r '.pending_event.event // "absent"' "$manifest")
  outbox_lines=$({ wc -l <"$tmpdir/logs/WIL-99-outbox.jsonl"; } 2>/dev/null || echo 0)
  rm -rf "$tmpdir"
  [ "$rc" -eq 12 ] && [ "$rev" = "3" ] && [ "$stage" = "Todo" ] &&
    [ "$pending" = "appraise-started" ] && [ "$outbox_lines" -eq 0 ]
}

# ── test_flow_drain_runs_without_ticket_lock (review ARCH-8) ────────────────
# The exit-time outbox drain does board network I/O. It must run after
# flow.sh has released its per-ticket flock (FD 9), and must not inherit
# FD 9 — otherwise a concurrent flow.sh for the same ticket exits 42 for as
# long as the board call takes. A probe driver tries the flow lock with
# `flock -n` from inside apply and records whether it was free.

test_flow_drain_runs_without_ticket_lock() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/drivers"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  cat >"$tmpdir/drivers/probe.sh" <<'PROBE'
#!/usr/bin/env bash
if flock -n "$PROBE_LOCK" true; then echo free >>"$PROBE_OUT"; else echo held >>"$PROBE_OUT"; fi
[ -e /proc/self/fd/9 ] && echo fd9-inherited >>"$PROBE_OUT"
exit 0
PROBE
  FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=probe \
    OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE="$tmpdir/drivers" \
    PROBE_LOCK="$tmpdir/logs/.ticket-flow-WIL-99.lock" PROBE_OUT="$tmpdir/probe.out" \
    CLAUDE_SKILLS_LIB="$PLUGIN_DIR/lib" LOG_FILE="$tmpdir/logs/WIL-99-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" \
    FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    "$FLOW_SH" WIL-99 implement-outcome --data outcome=Hard >/dev/null 2>&1
  local rc=$? out
  out=$(cat "$tmpdir/probe.out" 2>/dev/null)
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] || {
    echo "flow.sh rc=$rc" >&2
    return 1
  }
  [ "$out" = "free" ] || {
    echo "probe saw: ${out:-<driver never ran>}" >&2
    return 1
  }
}

# ── argument parsing and --dry-run (review QA-4 / QA-5) ──────────────────────

# --dry-run on a ticket with no manifest and an empty log dir must write
# nothing but flow.sh's own lock file.
test_flow_dry_run_writes_nothing() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_run "$tmpdir" WIL-98 appraise-start --dry-run >/dev/null 2>&1 || rc=$?
  local files
  files=$(cd "$tmpdir" && find . -type f ! -name '.ticket-flow-WIL-98.lock' | sort | tr '\n' ' ')
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ -z "$files" ]
}

# --dry-run must not replay (emit) or clear a pending_event either.
test_flow_dry_run_leaves_pending_event() {
  local tmpdir rc=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  _flow_seed_manifest "$tmpdir/repos" WIL-99
  local manifest
  manifest=$(_flow_manifest_path "$tmpdir/repos" WIL-99)
  _flow_set_manifest_field "$manifest" \
    '.rev = 3 | .pending_event = {"event":"appraise-started","data":{"complexity":"simple"}}'
  _flow_run "$tmpdir" WIL-99 appraise-complete --dry-run >/dev/null 2>&1 || rc=$?
  local pending outbox_exists=false
  pending=$(jq -r '.pending_event.event // "absent"' "$manifest")
  [ -e "$tmpdir/logs/WIL-99-outbox.jsonl" ] && outbox_exists=true
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ] && [ "$pending" = "appraise-started" ] && ! $outbox_exists
}

# A typo'd flag used to be ignored, so `--dryrun` ran a real transition.
test_flow_unknown_flag_rejected() {
  local tmpdir rc=0 err
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  err=$(_flow_run "$tmpdir" WIL-98 appraise-start --dryrun 2>&1 >/dev/null) || rc=$?
  local wrote=false
  [ -d "$tmpdir/repos" ] && wrote=true
  rm -rf "$tmpdir"
  [ "$rc" -ne 0 ] && ! $wrote && grep -q 'unknown argument: --dryrun' <<<"$err"
}

# A value-taking flag with no value used to crash (bad array subscript) or
# trip set -e on the final shift. Now it is a usage error that writes nothing.
test_flow_flag_missing_value_rejected() {
  local tmpdir ok=0 flag rc err
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  for flag in --data --generation --override --provenance --state-dir; do
    rc=0
    err=$(_flow_run "$tmpdir" WIL-98 appraise-start "$flag" 2>&1 >/dev/null) || rc=$?
    if [ "$rc" -eq 0 ] || ! grep -q -- "$flag requires a value" <<<"$err"; then
      echo "  $flag -> rc=$rc" >&2
      ok=1
    fi
  done
  [ -d "$tmpdir/repos" ] && ok=1
  rm -rf "$tmpdir"
  return $ok
}

# ── dispatch ─────────────────────────────────────────────────────────────────

FILTER="${1:-}"

for fn in \
  test_validate_linear_config_dry_run \
  test_validate_linear_config_missing_item_writes_no_sentinel \
  test_preflight_aborts_on_unset_key \
  test_flow_concurrent_lock \
  test_flow_lock_shared_across_copies \
  test_flow_lock_unresolvable_refuses_13 \
  test_flow_lock_resolver \
  test_flow_dispatcher_unknown_trigger \
  test_linear_api_retry_on_503 \
  test_spawn_agent_post_loop_bearing_requires_verdict \
  test_outcome_label_exact_match \
  test_retry_classify_429_transient \
  test_retry_classify_rate_limit_regex \
  test_detect_resume_schema_mismatch \
  test_detect_resume_maintenance_document_done \
  test_detect_resume_maintenance_document_waiting \
  test_detect_resume_maintenance_document_fail \
  test_detect_resume_maintenance_maintenance_done \
  test_detect_resume_maintenance_maintenance_waiting \
  test_detect_resume_maintenance_maintenance_fail \
  test_detect_resume_maintenance_fallback_document \
  test_detect_resume_verify_attempts_excludes_pass \
  test_detect_resume_verify_attempts_counts_fails \
  test_detect_resume_no_step3 \
  test_detect_resume_pr_number_from_checkout_only \
  test_flow_from_precondition_logic \
  test_flow_implement_outcome_logs_line \
  test_flow_implement_outcome_logs_line_on_repeat \
  test_flow_pending_event_on_entry_is_emitted_then_cleared \
  test_flow_pending_event_matching_idem_appends_nothing \
  test_flow_two_distinct_transitions_produce_two_records \
  test_flow_human_approve_provenance_policy_writes_manifest \
  test_flow_human_approve_defaults_to_human_provenance \
  test_flow_re_claim_clears_manifest_approval \
  test_flow_re_claim_preserves_stage \
  test_flow_implement_complete_writes_stage_and_clears_approval \
  test_uat_fail_never_observes_approved_true \
  test_flow_uat_pass_writes_stage \
  test_flow_adhoc_ticket_gets_manifest_via_flow \
  test_flow_illegal_transition_warn_array_from_is_non_fatal \
  test_flow_repos_root_unset_fails_fast \
  test_flow_unset_root_resolved_from_claude_md \
  test_flow_unset_root_resolved_from_env_file \
  test_flow_unset_root_sources_disagree_refuses \
  test_flow_unset_root_not_plain_text_refuses \
  test_flow_repos_root_set_no_manifest_still_works \
  test_needs_info_set_adds_the_flag \
  test_needs_info_resolved_removes_the_flag \
  test_needs_info_does_not_change_stage \
  test_needs_adr_set_adds_the_flag \
  test_needs_adr_resolved_removes_the_flag \
  test_needs_adr_does_not_change_stage \
  test_state_machine_single_source \
  test_flow_verdict_gate_blocks_trailing_fail \
  test_flow_approval_clear_failure_applies_nothing \
  test_flow_transition_failure_after_clear_is_logged \
  test_flow_approval_write_failure_is_logged \
  test_flow_verdict_gate_override_bypasses \
  test_flow_override_refused_in_a_fleet_worker \
  test_flow_needs_info_resolved_refused_in_a_fleet_worker \
  test_flow_verdict_gate_pass_supersedes_fail \
  test_flow_verdict_gate_no_verifier_result_passes \
  test_flow_verdict_gate_skipped_when_not_declared \
  test_flow_verdict_gate_fails_open_without_verifier_result_lib \
  test_flow_verdict_gate_stale_fail_then_refresh_pass_allowed \
  test_flow_verdict_gate_bare_done_line_still_refused \
  test_flow_verdict_gate_torn_record_still_refused \
  test_flow_uat_pass_refused_while_pr_open \
  test_flow_uat_pass_refused_states \
  test_flow_uat_pass_allowed_when_merged_or_no_pr \
  test_flow_merge_gate_reads_the_tickets_own_log \
  test_flow_merge_gate_reads_log_file_folder_when_resolved_dir_is_empty \
  test_flow_merge_gate_no_anchor_uses_log_file_folder \
  test_flow_merge_gate_unarmed_is_loud \
  test_flow_merge_gate_malformed_pr_record_is_refused \
  test_flow_merge_gate_only_on_uat_pass \
  test_flow_verdict_gate_override_then_no_block_allowed \
  test_flow_verdict_gate_override_then_fresh_block_refused \
  test_flow_verdict_gate_unarmed_is_loud \
  test_flow_verdict_gate_missing_log_is_unarmed_and_loud \
  test_flow_verdict_gate_existing_log_is_not_unarmed \
  test_flow_fence_env_generation_above_fence_allowed \
  test_flow_fence_env_generation_superseded_refused \
  test_flow_fence_worker_without_generation_refused \
  test_flow_fence_flag_generation_reaches_emit \
  test_flow_fence_non_participant_allowed \
  test_flow_malformed_generation_refused \
  test_flow_emit_failure_keeps_pending_event \
  test_flow_pending_replay_failure_refuses_transition \
  test_flow_drain_runs_without_ticket_lock \
  test_flow_dry_run_writes_nothing \
  test_flow_dry_run_leaves_pending_event \
  test_flow_unknown_flag_rejected \
  test_flow_flag_missing_value_rejected \
  test_ticket_dir_disambiguation \
  test_gen_mermaid_roundtrip; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
