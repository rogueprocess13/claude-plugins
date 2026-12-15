#!/usr/bin/env bash
# appraise-exec-planned.sh — adopt planner proposal for planned tickets.
# Sourceable bash library. Does NOT set -euo pipefail (caller controls error
# handling). Replaces a 22-line inline bash block previously embedded in
# ticket-appraise-exec SKILL.md Step 3-Complex.
#
# Exit codes:
#   0 — proposal adopted (caller skips /opsx:propose)
#   1 — no planner proposal exists (caller runs /opsx:propose)
#   2 — proposal exists but copy failed (caller should abort)
#
# Dependencies: planner-artifacts.sh (for has_planner_proposal, resolve_planner_dir)
#
# Usage:
#   source lib/appraise-exec-planned.sh
#   adopt_planner_proposal "CRE-123" "cre-123-fix-bug" "$LOG_FILE"
#   case $? in
#     0) echo "Proposal adopted — skip /opsx:propose" ;;
#     1) echo "No planner proposal — run /opsx:propose" ;;
#     2) echo "Copy failed — abort" ;;
#   esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source planner-artifacts.sh for has_planner_proposal / resolve_planner_dir
# — declare-guard so re-sourcing by a caller that already loaded it is harmless.
if ! declare -f has_planner_proposal >/dev/null 2>&1; then
  source "$SCRIPT_DIR/planner-artifacts.sh"
fi

# ── Public API ────────────────────────────────────────────────────────────────

# adopt_planner_proposal <ticket-id> <change-name> [log-file]
# Copies planner/proposal.md into openspec/changes/<change-name>/proposal.md.
# Returns 0 if adopted, 1 if no proposal exists (caller should run /opsx:propose),
# 2 if the copy operation fails.
adopt_planner_proposal() {
  local ticket_id="$1"
  local change_name="$2"
  local log_file="${3:-}"

  # Guard: required args
  if [ -z "$ticket_id" ] || [ -z "$change_name" ]; then
    echo "adopt_planner_proposal: missing required arguments (ticket-id and change-name)" >&2
    return 1
  fi

  # Check for planner proposal
  if ! has_planner_proposal "$ticket_id" 2>/dev/null; then
    return 1
  fi

  local planner_dir
  planner_dir=$(resolve_planner_dir "$ticket_id" 2>/dev/null) || {
    echo "adopt_planner_proposal: failed to resolve planner dir for $ticket_id" >&2
    return 2
  }

  # Validate change_name: lowercase alphanumeric + hyphens, no traversal.
  # Same pattern as planner-artifacts.sh path validation.
  if ! [[ "$change_name" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    echo "adopt_planner_proposal: invalid change_name '$change_name'" >&2
    return 2
  fi

  local src="$planner_dir/proposal.md"
  local dest_dir="openspec/changes/$change_name"
  local dest="$dest_dir/proposal.md"

  # Verify source exists (has_planner_proposal already checked, but be defensive)
  if [ ! -f "$src" ]; then
    echo "adopt_planner_proposal: proposal not found at $src" >&2
    return 1
  fi

  mkdir -p "$dest_dir" || {
    echo "adopt_planner_proposal: failed to create $dest_dir" >&2
    return 2
  }

  # Defense-in-depth: verify destination stays within expected prefix
  local resolved_dest expected_prefix
  resolved_dest=$(realpath "$dest" 2>/dev/null) || true
  expected_prefix=$(realpath "openspec/changes/" 2>/dev/null) || true
  if [ -n "$expected_prefix" ] && [ -n "$resolved_dest" ]; then
    if [[ "$resolved_dest" != "$expected_prefix"/* ]]; then
      echo "adopt_planner_proposal: path traversal rejected — '$dest' resolves outside '$expected_prefix'" >&2
      return 2
    fi
    dest="$resolved_dest"
  fi

  cp "$src" "$dest" || {
    echo "adopt_planner_proposal: failed to copy $src → $dest" >&2
    return 2
  }

  # Log adoption. The log is the ticket's pipeline log (the skill passes
  # $TAP_LOG, which lives in the workspace ./logs). The old rule required a
  # path under shared /tmp, which refused every real pipeline log and steered
  # the write toward a directory any local user can plant in (GitHub #624).
  # Same rule as plog.sh (#619): a *-pipeline.log name, never through a
  # symlink, and an existing file must be ours and not group/other writable.
  # One more shape is taken, and only it: in a two-user deployment fleetd
  # names the control user and the shared group for every process it starts
  # (TICKET_TMP_OWNER_UID, TICKET_TMP_GROUP_GID), and the log is the file
  # control created for the ticket: that owner, that group, one link, group
  # write, no other-write, set-id or execute bit (ticket_tmp_control_log).
  # And, with the same two names set, the worker's own log as its umask 002
  # makes it: its own file in that group, group write allowed
  # (ticket_tmp_own_shared_log). With neither name set: the old rule alone.
  if [ -n "$log_file" ]; then
    local _log_mode="" _log_control=0
    [ -e "$log_file" ] && _log_mode=$(stat -c %a "$log_file" 2>/dev/null || stat -f %Lp "$log_file" 2>/dev/null)
    if [ -n "${TICKET_TMP_OWNER_UID:-}${TICKET_TMP_GROUP_GID:-}" ]; then
      # ticket-tmp.sh beside this file; BASH_SOURCE is empty when an agent
      # sources this from zsh, so fall back to the synced lib dir (the
      # convention of lib/ticket-env.sh).
      declare -f ticket_tmp_own_shared_log >/dev/null 2>&1 ||
        source "$SCRIPT_DIR/ticket-tmp.sh" 2>/dev/null ||
        source "${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/ticket-tmp.sh" 2>/dev/null || true
      if declare -f ticket_tmp_own_shared_log >/dev/null 2>&1 &&
        { ticket_tmp_control_log "$log_file" || ticket_tmp_own_shared_log "$log_file"; }; then
        _log_control=1
      fi
    fi
    if [[ "$log_file" != *-pipeline.log ]] || [ -L "$log_file" ] ||
      { [ -e "$log_file" ] && [ "$_log_control" != 1 ] && { [ ! -f "$log_file" ] || [ ! -O "$log_file" ] ||
        [[ ! "$_log_mode" =~ ^[0-7]+$ ]] || (((8#$_log_mode & 8#022) != 0)); }; }; then
      echo "adopt_planner_proposal: log_file path rejected '$log_file'" >&2
      return 2
    fi
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|EXEC|create-artifact|done|openspec (planner proposal reused)" >>"$log_file"
  fi

  return 0
}

# ── Self-test mode ────────────────────────────────────────────────────────────

if [ "${1:-}" = "--self-test" ]; then
  echo "Running self-tests..."
  tmpdir=$(mktemp -d)
  trap 'rm -rf "$tmpdir"' EXIT

  # Set up fake planner plane
  PLANE_DIR="$tmpdir/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner"
  mkdir -p "$PLANE_DIR"
  echo "# Test Proposal" >"$PLANE_DIR/proposal.md"

  # Override REPOS_ROOT for testing
  export REPOS_ROOT="$tmpdir"

  # Override planner-artifacts functions to use test plane
  has_planner_proposal() { true; }
  resolve_planner_dir() { echo "$PLANE_DIR"; }

  # Test 1: Successful adoption
  cd "$tmpdir"
  if adopt_planner_proposal "TEST-1" "test-1-fix" "$tmpdir/TEST-1-pipeline.log"; then
    if [ -f "openspec/changes/test-1-fix/proposal.md" ]; then
      echo "✓ successful adoption"
    else
      echo "✗ adoption returned 0 but file missing"
    fi
  else
    echo "✗ adoption failed (exit $?)"
  fi

  # Test 2: No proposal → exit 1
  has_planner_proposal() { false; }
  rc=0
  adopt_planner_proposal "TEST-2" "test-2-fix" 2>/dev/null || rc=$?
  [ "$rc" = "1" ] && echo "✓ no proposal → exit 1" || echo "✗ no proposal → exit $rc (expected 1)"

  # Test 3: Missing args → exit 1
  rc=0
  adopt_planner_proposal "" "name" 2>/dev/null || rc=$?
  [ "$rc" = "1" ] && echo "✓ missing ticket-id → exit 1" || echo "✗ missing ticket-id → exit $rc"

  echo "Self-tests complete — run test-appraise-exec-planned.sh for full coverage."
  exit 0
fi
