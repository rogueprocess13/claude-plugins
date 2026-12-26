#!/usr/bin/env bash
# Centralized configuration for ticket-auto-pipeline.
# Source from any script that needs pipeline constants.
# All values have env var overrides — defaults match historical hardcoded values.

# control_git / control_git_legacy: the two names this file uses for git
# (lib/control-git.sh, control-trust-audit S8). With that file missing both
# names fail closed (exit 127): git is never run in its place, with the one
# exception below (FLEET_INSTANCE_ID).
_CONFIG_CONTROL_GIT_MISSING=0
if ! declare -f control_git >/dev/null 2>&1; then
  if [ -f "$(dirname "${BASH_SOURCE[0]}")/control-git.sh" ]; then
    # shellcheck source=control-git.sh
    source "$(dirname "${BASH_SOURCE[0]}")/control-git.sh"
  fi
fi
if ! declare -f control_git >/dev/null 2>&1; then
  _CONFIG_CONTROL_GIT_MISSING=1
  control_git() {
    echo "control_git: lib/control-git.sh is missing beside ${BASH_SOURCE[0]}: nothing was run in its place" >&2
    return 127
  }
  control_git_legacy() { control_git; }
fi

# ── Linear API ────────────────────────────────────────────────────────────────

# Retry delays in seconds (space-separated). One retry per value.
LINEAR_RETRY_DELAYS="${LINEAR_RETRY_DELAYS:-1 2 4}"
# Maximum retry attempts (derived from delay count, but can be overridden).
LINEAR_MAX_RETRIES="${LINEAR_MAX_RETRIES:-3}"

# ── Pipeline limits ───────────────────────────────────────────────────────────

MAX_VERIFY_ATTEMPTS="${MAX_VERIFY_ATTEMPTS:-3}"
MAX_BATCH_TICKETS="${MAX_BATCH_TICKETS:-10}"
MAX_PR_ITERATIONS="${MAX_PR_ITERATIONS:-3}"

# ── Test credentials ──────────────────────────────────────────────────────────
# Password ticket-verify uses for UAT logins when --password is not passed.
# No built-in default: a shipped default password is one app's credential
# leaking into every project. Set it in the session env (e.g. the `env`
# block of .claude/settings.local.json) or as a `UAT_TEST_PASSWORD` field in
# the project CLAUDE.md. Never log or echo it.

UAT_TEST_PASSWORD="${UAT_TEST_PASSWORD:-}"

# ── Paths ─────────────────────────────────────────────────────────────────────

# Matches validate-linear-config.sh's default (tracker-client-consolidation
# D/R5) — a cross-run sentinel must not be working-directory dependent.
# config.sh is sourced transitively by linear-api.sh before
# validate-linear-config.sh sets its own default, so this was the value
# actually in effect in production; reconciling here fixes both the
# declared inconsistency and the live behaviour in one edit.
SENTINEL_DIR="${SENTINEL_DIR:-$HOME/.claude/state/ticket-flow}"

# Per-ticket log directory (pipeline logs, outbox, cursors) — scanned by the
# fleet controller. Resolved by lib/log-dir.sh (state-root-anchor, review
# ARCH-5): an absolute FLEET_PIPELINE_LOG_DIR, else the anchor at
# $REPOS_ROOT/.ticket-auto/log-dir. The resolved absolute value is exported;
# when nothing resolves, the variable is left exactly as it came (usually
# unset), and every reader keeps its own ./logs fallback. It used to be set
# to a relative ./logs here, so "set" never meant "absolute".
_cfg_log_dir_lib="$(dirname "${BASH_SOURCE[0]}")/log-dir.sh"
if ! declare -f ticket_log_dir >/dev/null 2>&1 && [ -f "$_cfg_log_dir_lib" ]; then
  source "$_cfg_log_dir_lib"
fi
if declare -f ticket_log_dir >/dev/null 2>&1 && _cfg_log_dir=$(ticket_log_dir 2>/dev/null); then
  FLEET_PIPELINE_LOG_DIR="$_cfg_log_dir"
  export FLEET_PIPELINE_LOG_DIR
fi
unset _cfg_log_dir _cfg_log_dir_lib

# ── Git defaults ──────────────────────────────────────────────────────────────
# Consumed by: branch-resolve.sh, ticket-implement, ticket-verify, ticket-document.
# Override via env: BASE_BRANCH=main BRANCH_PREFIX=fix/ /ticket-auto CRE-123.

BASE_BRANCH="${BASE_BRANCH:-develop}"
BRANCH_PREFIX="${BRANCH_PREFIX:-feat/}"

# Repositories whose branches are environments (REPO_ENV_BRANCHES,
# environment-branches): repo_branch_for_ticket <repo> gives each repo's
# branch for the ticket. Empty or unset: BASE_BRANCH for every repo.
if ! declare -f repo_branch_for_ticket >/dev/null 2>&1 &&
  [ -f "$(dirname "${BASH_SOURCE[0]}")/env-branches.sh" ]; then
  # shellcheck source=env-branches.sh
  source "$(dirname "${BASH_SOURCE[0]}")/env-branches.sh"
fi

# ── ticket-verify isolated worktrees + single-flight lock ──────────────────
# Consumed by: lib/verify-worktree.sh, lib/verify-lock.sh.

# TTL (hours) before an idle REPOS_ROOT/.verify-worktrees/{repo}/{TICKET_ID}
# worktree is swept by verify_worktree_gc. Matches the pipeline's other
# scratch-file TTL default (TICKET_TMP_TTL_MIN=1440min=24h).
VERIFY_WORKTREE_TTL_HOURS="${VERIFY_WORKTREE_TTL_HOURS:-24}"

# Lockfile serializing ticket-verify's local app stack — only one verify
# run's stack is ever up at a time (hardcoded ports collide otherwise). Empty
# means <ticket_tmp_dir>/ticket-verify.lock: per user, see lib/verify-lock.sh.
VERIFY_LOCK_FILE="${VERIFY_LOCK_FILE:-}"
# How long a waiter blocks for the lock before giving up (seconds).
# Comfortably over the documented 30-minute verify phase timeout.
VERIFY_LOCK_TIMEOUT_SECS="${VERIFY_LOCK_TIMEOUT_SECS:-2400}"
# Crash backstop: the lock's holder process self-terminates (and so
# releases the flock) after this many seconds even if verify_lock_release
# is never called — e.g. the calling agent itself gets killed.
VERIFY_LOCK_MAX_HOLD_SECS="${VERIFY_LOCK_MAX_HOLD_SECS:-3600}"
# After env-start.sh, ticket-verify checks which checkout the process listening
# on LOCAL_URL's port is actually serving (verify_served_worktree_check). When
# it is a different checkout of a repo under test on a different commit, the
# run gate-stops (VERIFY_SERVED_WRONG_WORKTREE) instead of producing a silent
# false pass/fail. Set to false to downgrade that to a warning.
VERIFY_SERVED_WORKTREE_ENFORCE="${VERIFY_SERVED_WORKTREE_ENFORCE:-true}"
# By default a served-checkout check that cannot decide (no visible listener,
# container-served port, no verify worktree to compare against) is logged and
# verify proceeds. Set to true to gate-stop (VERIFY_SERVED_UNVERIFIED) instead:
# for a host where every served port is a local process, "could not tell" is
# itself a sign the stack is not running this ticket's code.
VERIFY_SERVED_WORKTREE_STRICT="${VERIFY_SERVED_WORKTREE_STRICT:-false}"
# Extra ports (or URLs) whose listener must also serve this ticket's code,
# besides LOCAL_URL's port — comma or space separated. Usually declared as a
# VERIFY_SERVED_PORTS field in the project CLAUDE.md (verify_env_init reads it);
# this env var overrides that field. Left unset here on purpose.
# The no-browser switch (lib/verify-mode.sh), for a host that runs no browser.
# With true, a ticket whose verify would run in a browser is held at the entry
# gate with a note (gate-check.sh Check 2.6b, reason verify-browser-forbidden);
# build-only and live-backend checks run as before, and ticket-reproduce and
# ticket-qa refuse. Any other value: nothing changes. Under fleetd, set it in
# fleetd's environment, so that its gate check and the worker's agree.
VERIFY_NO_BROWSER="${VERIFY_NO_BROWSER:-false}"

# ── Ticket audit ────────────────────────────────────────────────────────────

AUDIT_DIR="${AUDIT_DIR:-./logs/audit}"
TICKET_AUDIT_SIMILARITY_THRESHOLD="${TICKET_AUDIT_SIMILARITY_THRESHOLD:-80}"
TICKET_AUDIT_STALE_DAYS="${TICKET_AUDIT_STALE_DAYS:-30}"
TICKET_AUDIT_MAX_TICKETS="${TICKET_AUDIT_MAX_TICKETS:-30}"

# ── Fleet controller ────────────────────────────────────────────────────────────

# Instance identity — derived from git remote when available, falls back to PWD basename.
# Env override: FLEET_INSTANCE_ID
if [ -z "${FLEET_INSTANCE_ID:-}" ]; then
  if [ "$_CONFIG_CONTROL_GIT_MISSING" = 1 ]; then
    # A lib folder with no control-git.sh (half copied). The id names the
    # spawn-queue file, so it must not change to the folder name in silence:
    # it is derived the way it was before the wrapper existed, and said so.
    echo "config.sh: lib/control-git.sh is missing beside ${BASH_SOURCE[0]}: FLEET_INSTANCE_ID is derived without the read-only wrapper; copy the lib folder again" >&2
    _fleet_git_root=$(git rev-parse --show-toplevel 2>/dev/null || true) # git-ok: fallback only when control-git.sh is absent; the id names the spawn-queue file
  else
    _fleet_git_root=$(control_git . rev-parse --show-toplevel 2>/dev/null || true)
  fi
  if [ -n "$_fleet_git_root" ]; then
    if [ "$_CONFIG_CONTROL_GIT_MISSING" = 1 ]; then
      _fleet_git_remote=$(git -C "$_fleet_git_root" remote get-url origin 2>/dev/null || true) # git-ok: fallback only when control-git.sh is absent; the id names the spawn-queue file
    else
      _fleet_git_remote=$(control_git "$_fleet_git_root" remote get-url origin 2>/dev/null || true)
    fi
    if [ -n "$_fleet_git_remote" ]; then
      # github.com:owner/repo.git → owner-repo
      FLEET_INSTANCE_ID=$(echo "$_fleet_git_remote" | sed 's|.*[:/]\([^/]*/[^/]*\)\.git.*|\1|' | tr '/' '-')
    fi
  fi
  FLEET_INSTANCE_ID="${FLEET_INSTANCE_ID:-$(basename "$PWD")}"
fi

# Debug flag — enables verbose logging when true.
FLEET_DEBUG="${FLEET_DEBUG:-false}"

# Log file paths for fleet controller output.
FLEET_HB_LOG_FILE="${FLEET_HB_LOG_FILE:-./logs/fleet-controller-heartbeat.log}"
FLEET_LOG_FILE="${FLEET_LOG_FILE:-./logs/fleet-controller.log}"

# Number of monitor cycles between full summary reports.
FLEET_SUMMARY_INTERVAL_CYCLES="${FLEET_SUMMARY_INTERVAL_CYCLES:-10}"

# Polling interval in seconds for monitor mode loop.
FLEET_POLL_INTERVAL="${FLEET_POLL_INTERVAL:-30}"

# Stall detection thresholds (seconds since last heartbeat).
# Escalation: WARN → KILL → KILL+RESTART
FLEET_STALL_WARN_SECS="${FLEET_STALL_WARN_SECS:-300}"
FLEET_STALL_KILL_SECS="${FLEET_STALL_KILL_SECS:-900}"
FLEET_STALL_RESTART_SECS="${FLEET_STALL_RESTART_SECS:-1800}"

# Abandonment detection thresholds (hours since last pipeline activity).
FLEET_ABANDON_WARN_HOURS="${FLEET_ABANDON_WARN_HOURS:-1}"
FLEET_ABANDON_KILL_HOURS="${FLEET_ABANDON_KILL_HOURS:-4}"

# Max automatic restarts before giving up. Restart loop circuit breaker.
FLEET_MAX_RESTARTS="${FLEET_MAX_RESTARTS:-2}"

# Auto-restart toggle — defaults to false (must opt in).
# When false, KILL+RESTART degrades to KILL with a logged reason.
FLEET_AUTO_RESTART="${FLEET_AUTO_RESTART:-false}"

# Maximum age of pipeline logs to scan (in hours). Logs whose mtime exceeds
# this threshold are skipped. Empty/unset = no filter (all logs scanned).
# Setting to 0 excludes ALL logs (age always > 0). Operators should leave
# empty to disable the filter, not set it to 0.
FLEET_MAX_LOG_AGE_HOURS="${FLEET_MAX_LOG_AGE_HOURS:-}"

# Tool error capture — dedup window in seconds. Same tool+error_type on the
# same ticket within this window produces at most one log entry.
TOOL_ERROR_DEDUP_WINDOW="${TOOL_ERROR_DEDUP_WINDOW:-300}"

# Tool error detector — dedup window in seconds. Errors with the same
# TOOL_NAME|ERROR_TYPE key separated by less than this window count as one.
FLEET_TOOL_ERROR_WINDOW="${FLEET_TOOL_ERROR_WINDOW:-300}"

# ── GitHub Issues (retro --post-to-github) ──────────────────────────────────────

# Target repository for auto-created GitHub issues.
GITHUB_ISSUE_REPO="${GITHUB_ISSUE_REPO:-willard-pro/claude-plugins}"
# Days before a tracked issue is considered stale (no new evidence).
# Reserved for v2 auto-close feature — not yet consumed by any code path.
GITHUB_ISSUE_STALE_DAYS="${GITHUB_ISSUE_STALE_DAYS:-30}"
# Maximum byte size for a single GitHub issue comment body.
GITHUB_ISSUE_MAX_COMMENT_SIZE="${GITHUB_ISSUE_MAX_COMMENT_SIZE:-60000}"

# ── Conventions for lib/ scripts ────────────────────────────────────────────────
# Temp files: always pair mktemp with trap cleanup:
#   TEMP_FILE=$(mktemp)
#   trap 'rm -f "$TEMP_FILE"' EXIT
# JSON construction: use jq -n --arg, never sed escaping or string concatenation.
# Pipe-delimited logs: validate free-text fields contain no | characters.
