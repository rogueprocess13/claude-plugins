#!/usr/bin/env bash
# test-config.sh — unit tests for lib/config.sh
# Usage: bash test-config.sh [test_name_filter]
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

# ── FLEET_INSTANCE_ID tests ────────────────────────────────────────────────────

test_fleet_instance_id_from_env_var() {
  (
    export FLEET_INSTANCE_ID="my-custom-project"
    source "$LIB_DIR/config.sh"
    [ "$FLEET_INSTANCE_ID" = "my-custom-project" ]
  )
}

test_fleet_instance_id_from_git() {
  (
    unset FLEET_INSTANCE_ID
    cd "$LIB_DIR/.."
    source "$LIB_DIR/config.sh"
    # Should be something like "willard.pro-claude-plugins"
    grep -q '-' <<<"$FLEET_INSTANCE_ID"
  )
}

test_fleet_instance_id_stable_from_subdirectory() {
  local id_root id_lib
  id_root=$(cd "$LIB_DIR/.." && unset FLEET_INSTANCE_ID && source "$LIB_DIR/config.sh" && echo "$FLEET_INSTANCE_ID")
  id_lib=$(cd "$LIB_DIR" && unset FLEET_INSTANCE_ID && source "$LIB_DIR/config.sh" && echo "$FLEET_INSTANCE_ID")
  [ "$id_root" = "$id_lib" ]
}

# A lib folder with no control-git.sh: the id is still the one from the
# remote (it names the spawn-queue file), never the folder name, and one
# stderr line says the wrapper is missing.
test_fleet_instance_id_same_without_control_git() {
  local tmpdir rc=0 want got err
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/lib" "$tmpdir/repo"
  cp "$LIB_DIR/config.sh" "$tmpdir/lib/"
  git init -q "$tmpdir/repo"
  git -C "$tmpdir/repo" remote add origin "https://example.invalid/acme/widget.git"
  want=$(cd "$tmpdir/repo" && unset FLEET_INSTANCE_ID && source "$LIB_DIR/config.sh" && echo "$FLEET_INSTANCE_ID")
  got=$(cd "$tmpdir/repo" && unset FLEET_INSTANCE_ID && unset -f control_git control_git_legacy _control_git_refuse && source "$tmpdir/lib/config.sh" 2>"$tmpdir/err" && echo "$FLEET_INSTANCE_ID")
  err=$(cat "$tmpdir/err")
  [ "$want" = "acme-widget" ] && [ "$got" = "acme-widget" ] || rc=1
  grep -q 'control-git.sh is missing' <<<"$err" || rc=1
  [ "$(wc -l <<<"$err")" -eq 1 ] || rc=1
  rm -rf "$tmpdir"
  return $rc
}

test_fleet_instance_id_fallback_to_pwd_basename() {
  local tmpdir
  tmpdir=$(mktemp -d)
  (
    unset FLEET_INSTANCE_ID
    cd "$tmpdir"
    # Not a git repo, should fall back to basename
    source "$LIB_DIR/config.sh" 2>/dev/null || true
    grep -q "$(basename "$tmpdir")" <<<"$FLEET_INSTANCE_ID"
  )
  rm -rf "$tmpdir"
}

test_fleet_instance_id_no_slash() {
  (
    source "$LIB_DIR/config.sh"
    [[ ! "$FLEET_INSTANCE_ID" =~ / ]]
  )
}

# ── FLEET_DEBUG default test ──────────────────────────────────────────────────

test_fleet_debug_default_false() {
  (
    unset FLEET_DEBUG
    source "$LIB_DIR/config.sh"
    [ "$FLEET_DEBUG" = "false" ]
  )
}

# ── Log file path defaults ────────────────────────────────────────────────────

test_fleet_hb_log_file_default() {
  (
    unset FLEET_HB_LOG_FILE
    source "$LIB_DIR/config.sh"
    [ "$FLEET_HB_LOG_FILE" = "./logs/fleet-controller-heartbeat.log" ]
  )
}

test_fleet_log_file_default() {
  (
    unset FLEET_LOG_FILE
    source "$LIB_DIR/config.sh"
    [ "$FLEET_LOG_FILE" = "./logs/fleet-controller.log" ]
  )
}

test_fleet_summary_interval_default() {
  (
    unset FLEET_SUMMARY_INTERVAL_CYCLES
    source "$LIB_DIR/config.sh"
    [ "$FLEET_SUMMARY_INTERVAL_CYCLES" = "10" ]
  )
}

# tracker-client-consolidation D/R5: config.sh's SENTINEL_DIR must match
# validate-linear-config.sh's — a cross-run sentinel must not be
# working-directory dependent (the old "./logs" default was).
test_sentinel_dir_matches_validate_linear_config_default() {
  (
    unset SENTINEL_DIR
    source "$LIB_DIR/config.sh"
    [ "$SENTINEL_DIR" = "$HOME/.claude/state/ticket-flow" ]
  )
}

# ── dispatch ──────────────────────────────────────────────────────────────────

FILTER="${1:-}"

for fn in \
  test_fleet_instance_id_from_env_var \
  test_fleet_instance_id_from_git \
  test_fleet_instance_id_stable_from_subdirectory \
  test_fleet_instance_id_fallback_to_pwd_basename \
  test_fleet_instance_id_same_without_control_git \
  test_fleet_instance_id_no_slash \
  test_fleet_debug_default_false \
  test_fleet_hb_log_file_default \
  test_fleet_log_file_default \
  test_fleet_summary_interval_default \
  test_sentinel_dir_matches_validate_linear_config_default; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
