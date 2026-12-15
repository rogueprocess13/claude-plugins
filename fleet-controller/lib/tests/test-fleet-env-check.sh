#!/usr/bin/env bash
# test-fleet-env-check.sh — unit tests for lib/fleet-env-check.sh
# Usage: bash test-fleet-env-check.sh [test_name_filter]
# -u (nounset) intentionally omitted — see ticket-auto-pipeline's
# test-env-check.sh for the harness shell-snapshot rationale.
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

_mk_project_dir() {
  local dir="$1"
  mkdir -p "$dir/child-a/.git" "$dir/child-b/.git"
  cat >"$dir/CLAUDE.md" <<EOF
REPOS_ROOT=$dir
EOF
}

# A temp HOME for every run: the LIB_SYNC rows read ~/.claude, and no test may
# read the real one.
_FEC_TEST_HOME=$(mktemp -d)
trap 'rm -rf "$_FEC_TEST_HOME"' EXIT

_env_vars() {
  HOME="${FEC_HOME:-$_FEC_TEST_HOME}" bash "$LIB_DIR/fleet-env-check.sh" "$@" 2>/dev/null
}

# ── LIB_SYNC rows (installed-root-resolution, A4.5) ───────────────────────────

# A fake HOME with fleet-controller and ticket-auto-pipeline installed; the
# hooks only need to name the sync contract for the check to compare stamps.
_mk_lib_sync_home() { # <home> <fleet stamp version> <pipeline stamp version>
  local h="$1" p v c
  mkdir -p "$h/.claude/skills/lib"
  for p in fleet-controller ticket-auto-pipeline; do
    c="$h/.claude/plugins/cache/mkt/$p"
    for v in 0.1.0 0.2.0; do
      mkdir -p "$c/$v/hooks"
      echo 'exit 0 # sync_contract_finish' >"$c/$v/hooks/lib-sync.sh"
    done
  done
  printf '{"version":2,"plugins":{"fleet-controller@mkt":[{"installPath":"%s","version":"0.2.0"}],"ticket-auto-pipeline@mkt":[{"installPath":"%s","version":"0.2.0"}]}}\n' \
    "$h/.claude/plugins/cache/mkt/fleet-controller/0.2.0" "$h/.claude/plugins/cache/mkt/ticket-auto-pipeline/0.2.0" \
    >"$h/.claude/plugins/installed_plugins.json"
  printf '{"plugin":"fleet-controller","version":"%s","root":"%s","files":[]}\n' "$2" \
    "$h/.claude/plugins/cache/mkt/fleet-controller/$2" >"$h/.claude/skills/lib/.sync-fleet-controller.json"
  printf '{"plugin":"ticket-auto-pipeline","version":"%s","root":"%s","files":[]}\n' "$3" \
    "$h/.claude/plugins/cache/mkt/ticket-auto-pipeline/$3" >"$h/.claude/skills/lib/.sync-ticket-auto-pipeline.json"
}

test_lib_sync_no_rows_without_install() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  ! grep -q '^LIB_SYNC|' <<<"$out"
}

test_lib_sync_one_ok_row_per_installed_plugin() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _mk_lib_sync_home "$tmpdir/home" 0.2.0 0.2.0
  out=$(FEC_HOME="$tmpdir/home" LINEAR_API_KEY=x _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  grep -q '^LIB_SYNC|ok|fleet-controller 0.2.0|~/.claude/skills/lib|' <<<"$out" &&
    grep -q '^LIB_SYNC|ok|ticket-auto-pipeline 0.2.0|' <<<"$out" &&
    [ "$(grep -c '^LIB_SYNC|' <<<"$out")" = "2" ]
}

test_lib_sync_stale_is_a_warning_never_an_issue() {
  local tmpdir out rc=0 base
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  LINEAR_API_KEY=x _env_vars "$tmpdir" >/dev/null || rc=$?
  base=$rc
  rc=0
  _mk_lib_sync_home "$tmpdir/home" 0.1.0 0.2.0
  out=$(FEC_HOME="$tmpdir/home" LINEAR_API_KEY=x _env_vars "$tmpdir") || rc=$?
  rm -rf "$tmpdir"
  grep -q '^LIB_SYNC|warn|fleet-controller 0.1.0|~/.claude/skills/lib|stale: 0.2.0 is installed' <<<"$out" &&
    grep -q '^LIB_SYNC|ok|ticket-auto-pipeline 0.2.0|' <<<"$out" &&
    [ "$rc" -eq "$base" ]
}

_row() {
  # _row OUTPUT NAME — prints the pipe-delimited row for NAME
  echo "$1" | grep "^$2|"
}

# ── LINEAR_API_KEY ────────────────────────────────────────────────────────────

test_linear_key_present_masks_value() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=abcd1234EFGH _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  local row
  row=$(_row "$out" "LINEAR_API_KEY")
  [[ "$row" == "LINEAR_API_KEY|ok|"*"|"* ]] && [[ "$row" == *"****EFGH"* ]] && [[ "$row" != *"abcd1234EFGH"* ]]
}

test_linear_key_missing_is_issue() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(
    unset LINEAR_API_KEY
    bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null
  ) || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "LINEAR_API_KEY")" == *"|missing|"* ]] && [ "$exit_code" -gt 0 ]
}

# ── GITHUB_PERSONAL_ACCESS_TOKEN (conditional on FLEET_EPIC_AUTO_PR) ─────────

test_github_token_optional_when_auto_pr_off() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(
    unset GITHUB_PERSONAL_ACCESS_TOKEN
    LINEAR_API_KEY=x FLEET_EPIC_AUTO_PR=false bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null
  ) || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "GITHUB_PERSONAL_ACCESS_TOKEN")" == *"|warn|"* ]]
}

test_github_token_required_when_auto_pr_on() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(
    unset GITHUB_PERSONAL_ACCESS_TOKEN
    LINEAR_API_KEY=x FLEET_EPIC_AUTO_PR=true bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null
  ) || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "GITHUB_PERSONAL_ACCESS_TOKEN")" == *"|missing|"* ]] && [ "$exit_code" -gt 0 ]
}

test_github_token_masks_value() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x GITHUB_PERSONAL_ACCESS_TOKEN=ghp_wxyz9999 _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "GITHUB_PERSONAL_ACCESS_TOKEN")" == *"****9999"* ]] && [[ "$out" != *"ghp_wxyz9999"* ]]
}

test_slack_bot_token_warn_when_absent() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "SLACK_BOT_TOKEN")" == *"|warn|"* ]]
}

test_slack_bot_token_masks_value() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x SLACK_BOT_TOKEN=xoxb-1234-abcd9999 _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "SLACK_BOT_TOKEN")" == *"****9999"* ]] && [[ "$out" != *"xoxb-1234-abcd9999"* ]]
}

# ── REPOS_ROOT ────────────────────────────────────────────────────────────────

test_repos_root_ok_when_declared() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "REPOS_ROOT")" == "REPOS_ROOT|ok|$tmpdir|"* ]]
}

test_repos_root_missing_when_no_claude_md() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  out=$(LINEAR_API_KEY=x bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null) || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "CLAUDE.md")" == *"|missing|"* ]] && [ "$exit_code" -gt 0 ]
}

test_repos_root_auto_derived_does_not_count_as_issue() {
  # CLAUDE.md present but without a REPOS_ROOT field, and >=2 child repos to
  # derive from — REPOS_ROOT should come back "auto" (successfully derived,
  # nothing broken) and must NOT contribute to the exit-code issue count.
  # Regression for a bug where the issues++ sat outside the auto/missing
  # if/else and fired on both branches.
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/child-a/.git" "$tmpdir/child-b/.git"
  echo "# no REPOS_ROOT declared here" >"$tmpdir/CLAUDE.md"
  out=$(LINEAR_API_KEY=x CLAUDE_CMD="bash --dangerously-skip-permissions" bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null) || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "REPOS_ROOT")" == *"|auto|"* ]] && [ "$exit_code" -eq 0 ]
}

# ── CLAUDE_BIN / CLAUDE_CMD ───────────────────────────────────────────────────

test_claude_bin_default_ok_when_resolvable() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(
    unset CLAUDE_CMD CLAUDE_BIN
    LINEAR_API_KEY=x bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null | sed -n '/CLAUDE_BIN|/p'
  ) || true
  rm -rf "$tmpdir"
  # 'claude' won't be on PATH in CI — accept either ok or missing, just confirm the row exists.
  [[ -n "$out" ]]
}

test_claude_cmd_overrides_and_resolves() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x CLAUDE_CMD="bash 2 --bypass" _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "CLAUDE_CMD")" == "CLAUDE_CMD|ok|bash 2 --bypass|"* ]]
}

test_claude_cmd_missing_binary_is_issue() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x CLAUDE_CMD="totally-not-a-real-binary --flag" bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null) || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "CLAUDE_CMD")" == *"|missing|"* ]] && [ "$exit_code" -gt 0 ]
}

# ── CLI tools ─────────────────────────────────────────────────────────────────

test_jq_ok_when_present() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "jq")" == *"|ok|"* ]]
}

test_gh_required_only_when_auto_pr_on() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x FLEET_EPIC_AUTO_PR=true _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "gh")" == *"required — FLEET_EPIC_AUTO_PR=true"* ]]
}

# ── Output contract ───────────────────────────────────────────────────────────

test_rowcount_matches_emitted_rows() {
  local tmpdir out declared actual
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  declared=$(echo "$out" | grep -oP 'ROWCOUNT=\K[0-9]+')
  actual=$(echo "$out" | sed -n '/^---BEGIN_VARS---$/,/^---END_VARS---$/p' | grep -c '|')
  # actual includes the header row (ROWCOUNT= has no '|' so it isn't counted); subtract 1.
  actual=$((actual - 1))
  [ "$declared" -eq "$actual" ]
}

test_summary_file_written() {
  local tmpdir summary
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  summary="$tmpdir/summary.txt"
  LINEAR_API_KEY=x bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" --summary-file "$summary" >/dev/null 2>&1 || true
  local ok=1
  [ -f "$summary" ] && grep -q '^---BEGIN_VARS---$' "$summary" && ok=0
  rm -rf "$tmpdir"
  [ "$ok" -eq 0 ]
}

# ── Worker permission mode (worker-reap-recovery, task 2.7) ─────────────────

test_permission_mode_auto_when_not_configured_and_not_an_issue() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(
    unset CLAUDE_CMD
    # CLAUDE_BIN pinned to a binary guaranteed resolvable in CI (unlike the
    # real 'claude' binary) so this test's exit-code assertion isolates the
    # permission-mode default and isn't entangled with that unrelated row.
    LINEAR_API_KEY=x CLAUDE_BIN=bash bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null
  ) || exit_code=$?
  rm -rf "$tmpdir"
  # fleetd's own documented zero-config default (bypassPermissions) must
  # never be the reason fleetd's startup env-check gate refuses to boot.
  [[ "$(_row "$out" "FLEET_WORKER_PERMISSION_MODE")" == *"|auto|"* ]] && [ "$exit_code" -eq 0 ]
}

test_permission_mode_ok_when_claude_cmd_specifies_one() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x CLAUDE_CMD="bash --dangerously-skip-permissions" _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "FLEET_WORKER_PERMISSION_MODE")" == *"|ok|"* ]]
}

test_not_root_ok_for_normal_user() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x _env_vars "$tmpdir")
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "FLEETD_NOT_ROOT")" == *"|ok|"* ]]
}

test_claude_code_simple_ok_when_unset() {
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(
    unset CLAUDE_CODE_SIMPLE
    LINEAR_API_KEY=x _env_vars "$tmpdir"
  )
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "CLAUDE_CODE_SIMPLE")" == *"|ok|"* ]]
}

test_claude_code_simple_missing_when_bare_active() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x CLAUDE_CODE_SIMPLE=1 bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null) || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "CLAUDE_CODE_SIMPLE")" == *"|missing|"* ]] && [ "$exit_code" -gt 0 ]
}

test_restricted_missing_when_active() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(LINEAR_API_KEY=x CLAUDE_CODE_RESTRICTED=true bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null) || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "CLAUDE_CODE_RESTRICTED")" == *"|missing|"* ]] && [ "$exit_code" -gt 0 ]
}

test_permission_probe_skipped_by_default() {
  # The live probe must never run unless explicitly opted in — it would
  # otherwise execute CLAUDE_CMD's real argv on every env-check invocation,
  # including inside make test where CLAUDE_CMD is often a test stub.
  local tmpdir out
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(
    unset FLEET_ENV_CHECK_LIVE_PROBE
    LINEAR_API_KEY=x CLAUDE_CMD="bash 2 --bypass" _env_vars "$tmpdir"
  )
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "FLEET_WORKER_PERMISSION_PROBE")" == *"|info|"* ]]
}

test_permission_probe_skipped_in_a_narrowed_environment() {
  # fleetd's narrowed helper environment has no model login, so a live turn
  # would report a warning about a worker that is fine. Without the mark the
  # probe runs, as before.
  local tmpdir out ok=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  printf '#!/bin/sh\n: >"%s/asked"\n' "$tmpdir" >"$tmpdir/worker"
  chmod +x "$tmpdir/worker"
  out=$(LINEAR_API_KEY=x CLAUDE_CMD="$tmpdir/worker" FLEET_ENV_CHECK_LIVE_PROBE=true \
    FLEET_HELPER_NARROWED=1 bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" 2>/dev/null) || true
  [[ "$(_row "$out" "FLEET_WORKER_PERMISSION_PROBE")" == *"|info|"*"skipped: "*"narrowed"* ]] || ok=1
  [ ! -e "$tmpdir/asked" ] || ok=1
  (
    unset FLEET_HELPER_NARROWED
    LINEAR_API_KEY=x CLAUDE_CMD="$tmpdir/worker" FLEET_ENV_CHECK_LIVE_PROBE=true \
      bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" >/dev/null 2>&1
  ) || true
  [ -e "$tmpdir/asked" ] || ok=1
  rm -rf "$tmpdir"
  return $ok
}

# ── Worker autonomy (FLEET_WORKER_AUTONOMY, review finding PO-9) ────────────

_autonomy_env_check() {
  # _autonomy_env_check TMPDIR [VALUE] — runs env-check with every other row
  # pinned to a passing value, so the exit code isolates the autonomy row.
  local dir="$1"
  if [ "$#" -ge 2 ]; then
    LINEAR_API_KEY=x CLAUDE_BIN=bash FLEET_WORKER_AUTONOMY="$2" bash "$LIB_DIR/fleet-env-check.sh" "$dir" 2>/dev/null
  else
    (
      unset FLEET_WORKER_AUTONOMY
      LINEAR_API_KEY=x CLAUDE_BIN=bash bash "$LIB_DIR/fleet-env-check.sh" "$dir" 2>/dev/null
    )
  fi
}

# ── Worker environment rows (FLEET_WORKER_ENV_MODE, FLEET_WORKER_ENV_ALLOW) ──

# _worker_env_check TMPDIR [NAME=value ...] — env-check with stub git, gh and
# claude first on PATH. The git stub fails unless MADE_UP_NEEDED is set, so a
# test can make the preflight fail and pass without a network call.
_worker_env_check() {
  local dir="$1" stubs="$1/stubs"
  shift
  mkdir -p "$stubs"
  printf '#!/bin/sh\n[ -n "${MADE_UP_NEEDED:-}" ] || exit 1\n' >"$stubs/git"
  printf '#!/bin/sh\nexit 0\n' >"$stubs/gh"
  printf '#!/bin/sh\nexit 0\n' >"$stubs/made-up-claude"
  chmod +x "$stubs/git" "$stubs/gh" "$stubs/made-up-claude"
  (
    unset CLAUDE_CMD FLEET_WORKER_ENV_MODE FLEET_WORKER_ENV_ALLOW MADE_UP_NEEDED
    env PATH="$stubs:$PATH" LINEAR_API_KEY=x CLAUDE_BIN=made-up-claude "$@" \
      bash "$LIB_DIR/fleet-env-check.sh" "$dir" 2>&1
  )
}

test_worker_env_mode_default_is_inherit_and_no_preflight() {
  local tmpdir out rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(_worker_env_check "$tmpdir") || rc=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "WORKER_ENV_MODE")" == "WORKER_ENV_MODE|ok|inherit|"* ]] &&
    [ -z "$(_row "$out" "WORKER_ENV_PREFLIGHT")" ] && [ "$rc" -eq 0 ]
}

test_worker_env_mode_unknown_value_warns_and_is_not_shown() {
  local tmpdir out rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(_worker_env_check "$tmpdir" FLEET_WORKER_ENV_MODE=made-up-marker-7731) || rc=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "WORKER_ENV_MODE")" == "WORKER_ENV_MODE|warn|inherit|"* ]] &&
    [[ "$out" != *made-up-marker-7731* ]] &&
    [ -z "$(_row "$out" "WORKER_ENV_PREFLIGHT")" ] && [ "$rc" -eq 0 ]
}

test_worker_env_operator_refused_name_warns_by_name_only() {
  local tmpdir out rc=0 row
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(_worker_env_check "$tmpdir" FLEET_WORKER_ENV_ALLOW="PYTHONPATH 9made-up-marker-7731" \
    PYTHONPATH=/made-up-marker-7732) || rc=$?
  rm -rf "$tmpdir"
  row=$(_row "$out" "WORKER_ENV_MODE")
  [[ "$row" == "WORKER_ENV_MODE|warn|inherit|"*"PYTHONPATH"*"): 1" ]] &&
    [[ "$out" != *made-up-marker-773* ]] && [ "$rc" -eq 0 ]
}

test_worker_env_operator_list_with_an_equals_sign_is_not_used() {
  local tmpdir out rc=0 row
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  # A pasted NAME=value: nothing of the setting is used, named or shown, so
  # MADE_UP_NEEDED is not passed and the preflight's git stub fails.
  out=$(_worker_env_check "$tmpdir" FLEET_WORKER_ENV_MODE=allowlist \
    FLEET_WORKER_ENV_ALLOW="MADE_UP_NEEDED PYTHONPATH MADE_UP_TOKEN=made-up-marker-7731" \
    MADE_UP_NEEDED=made-up-marker-7732) || rc=$?
  rm -rf "$tmpdir"
  row=$(_row "$out" "WORKER_ENV_MODE")
  [[ "$row" == "WORKER_ENV_MODE|warn|allowlist|"*"): 1" ]] &&
    [[ "$row" != *PYTHONPATH* ]] && [[ "$out" != *MADE_UP_TOKEN* ]] &&
    [[ "$(_row "$out" "WORKER_ENV_PREFLIGHT")" == "WORKER_ENV_PREFLIGHT|warn|failed|"*"git --version"* ]] &&
    [[ "$out" != *made-up-marker-773* ]] && [ "$rc" -eq 0 ]
}

test_worker_env_preflight_missing_binary_is_not_found_and_a_path_with_a_space_runs() {
  local tmpdir out rc=0 row
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  mkdir -p "$tmpdir/with space"
  printf '#!/bin/sh\nexit 0\n' >"$tmpdir/with space/made-up-claude"
  chmod +x "$tmpdir/with space/made-up-claude"
  out=$(_worker_env_check "$tmpdir" FLEET_WORKER_ENV_MODE=allowlist \
    FLEET_WORKER_ENV_ALLOW=MADE_UP_NEEDED MADE_UP_NEEDED=1 \
    CLAUDE_BIN="$tmpdir/with space/made-up-claude") || rc=$?
  row=$(_row "$out" "WORKER_ENV_PREFLIGHT")
  [[ "$row" == "WORKER_ENV_PREFLIGHT|ok|passed|"*"passed: git --version, gh auth status, made-up-claude --version" ]] || rc=1
  out=$(_worker_env_check "$tmpdir" FLEET_WORKER_ENV_MODE=allowlist \
    FLEET_WORKER_ENV_ALLOW=MADE_UP_NEEDED MADE_UP_NEEDED=1 \
    CLAUDE_BIN=made-up-absent-binary) || true
  rm -rf "$tmpdir"
  row=$(_row "$out" "WORKER_ENV_PREFLIGHT")
  [[ "$row" == "WORKER_ENV_PREFLIGHT|ok|passed|"*"not found, so not run: made-up-absent-binary --version" ]] || rc=1
  [ "$rc" -eq 0 ]
}

test_worker_env_preflight_names_the_failed_command_and_is_not_an_issue() {
  local tmpdir out rc=0 row
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  # MADE_UP_NEEDED is on no list, so the worker environment does not hold it.
  out=$(_worker_env_check "$tmpdir" FLEET_WORKER_ENV_MODE=allowlist \
    MADE_UP_NEEDED=made-up-marker-7731) || rc=$?
  rm -rf "$tmpdir"
  row=$(_row "$out" "WORKER_ENV_PREFLIGHT")
  [[ "$(_row "$out" "WORKER_ENV_MODE")" == "WORKER_ENV_MODE|ok|allowlist|"* ]] &&
    [[ "$row" == "WORKER_ENV_PREFLIGHT|warn|failed|"*"would get: git --version. "*"(passed: gh auth status, made-up-claude --version)" ]] &&
    [[ "$out" != *made-up-marker-7731* ]] && [ "$rc" -eq 0 ]
}

test_worker_env_preflight_passes_with_the_operator_name() {
  local tmpdir out rc=0 row
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(_worker_env_check "$tmpdir" FLEET_WORKER_ENV_MODE=allowlist \
    FLEET_WORKER_ENV_ALLOW=MADE_UP_NEEDED MADE_UP_NEEDED=made-up-marker-7731) || rc=$?
  rm -rf "$tmpdir"
  row=$(_row "$out" "WORKER_ENV_PREFLIGHT")
  [[ "$row" == "WORKER_ENV_PREFLIGHT|ok|passed|"*"passed: git --version, gh auth status, made-up-claude --version" ]] &&
    [[ "$out" != *made-up-marker-7731* ]] && [ "$rc" -eq 0 ]
}

test_worker_autonomy_default_is_auto_and_not_an_issue() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(unset CLAUDE_CMD && _autonomy_env_check "$tmpdir") || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "FLEET_WORKER_AUTONOMY")" == "FLEET_WORKER_AUTONOMY|info|auto|"* ]] && [ "$exit_code" -eq 0 ]
}

test_worker_autonomy_valid_values_ok() {
  local tmpdir out v rc=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  for v in auto semi-auto manual; do
    out=$(unset CLAUDE_CMD && _autonomy_env_check "$tmpdir" "$v") || rc=1
    [[ "$(_row "$out" "FLEET_WORKER_AUTONOMY")" == "FLEET_WORKER_AUTONOMY|ok|$v|"* ]] || rc=1
  done
  rm -rf "$tmpdir"
  [ "$rc" -eq 0 ]
}

test_worker_autonomy_invalid_value_refuses() {
  local tmpdir out exit_code=0
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(unset CLAUDE_CMD && _autonomy_env_check "$tmpdir" "--auto") || exit_code=$?
  rm -rf "$tmpdir"
  [[ "$(_row "$out" "FLEET_WORKER_AUTONOMY")" == *"|missing|"* ]] && [ "$exit_code" -gt 0 ]
}

# ── Log-dir anchor (state-root-anchor, PR B) ─────────────────────────────────
# fleetd passes its own log dir as FLEET_ENV_CHECK_LOG_DIR; the check compares
# it with $REPOS_ROOT/.ticket-auto/log-dir (realpath both sides). A mismatch is
# the two-roots bug and must fail fleetd's boot gate (any nonzero exit).

_anchor() {
  # _anchor REPOS_ROOT VALUE
  mkdir -p "$1/.ticket-auto"
  printf '%s\n' "$2" >"$1/.ticket-auto/log-dir"
}

# _anchor_rc PROJECT ENV... — run the check with a clean log-dir env, print rc.
_anchor_rc() {
  local dir="$1" rc=0
  shift
  env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u FLEET_STATE_DIR -u FLEET_ENV_CHECK_LOG_DIR \
    "$@" bash "$LIB_DIR/fleet-env-check.sh" "$dir" >/dev/null 2>&1 || rc=$?
  echo "$rc"
}

_anchor_out() {
  local dir="$1"
  shift
  env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u FLEET_STATE_DIR -u FLEET_ENV_CHECK_LOG_DIR \
    "$@" bash "$LIB_DIR/fleet-env-check.sh" "$dir" 2>/dev/null || true
}

# ── Control state directory (control-state-split) ───────────────────────────
# Unset: an info row and the same exit code. Set and usable: ok. Set and not
# usable: one fail row per reason fleetd refuses to start on, each an issue.

_cs_env() {
  # _cs_env PROJECT ENV... — a clean control-state environment.
  local dir="$1"
  shift
  env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u FLEET_STATE_DIR -u FLEET_ENV_CHECK_LOG_DIR \
    -u FLEET_CONTROL_STATE_DIR -u FLEET_WORKER_EXCHANGE_DIR -u FLEET_BOARD_PUSHER_ENABLE \
    "$@" bash "$LIB_DIR/fleet-env-check.sh" "$dir" 2>/dev/null
}

# A private directory outside the project (which is REPOS_ROOT and the
# workspace here): the control directory must be outside both.
_cs_side() { mktemp -d "$_FEC_TEST_HOME/side.XXXXXX"; }

# REPOS_ROOT is only in the project's CLAUDE.md here, not the environment.
# With the control setting set that file is not read for it
# (control-trust-audit; it was before, and the row was ROOTS_NESTED): the row
# says REPOS_ROOT must be in the environment. With REPOS_ROOT in the
# environment the nested control directory is refused as before.
test_control_state_repos_root_only_in_claude_md_is_a_fail_row() {
  local tmpdir out rows
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(_cs_env "$tmpdir" FLEET_CONTROL_STATE_DIR="$tmpdir/ctl" \
    FLEET_WORKER_EXCHANGE_DIR="$tmpdir/xch" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    FLEET_STATE_DIR="$tmpdir/state") || true
  rows=$(grep '^CONTROL_STATE|' <<<"$out")
  grep -q '^CONTROL_STATE|fail|REPOS_ROOT_NOT_IN_ENV|REPOS_ROOT|.*CLAUDE.md' <<<"$rows" || {
    rm -rf "$tmpdir"
    return 1
  }
  # (The control directory is also inside the workspace here; only a row
  # that names REPOS_ROOT would show the file was read.)
  if grep -q 'ROOTS_NESTED.*REPOS_ROOT' <<<"$rows"; then
    rm -rf "$tmpdir"
    return 1
  fi
  out=$(_cs_env "$tmpdir" REPOS_ROOT="$tmpdir" FLEET_CONTROL_STATE_DIR="$tmpdir/ctl" \
    FLEET_WORKER_EXCHANGE_DIR="$tmpdir/xch" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    FLEET_STATE_DIR="$tmpdir/state") || true
  rows=$(grep '^CONTROL_STATE|' <<<"$out")
  rm -rf "$tmpdir"
  grep -q '^CONTROL_STATE|fail|ROOTS_NESTED|FLEET_CONTROL_STATE_DIR|.*REPOS_ROOT' <<<"$rows"
}

# A notifier token with no channel in the environment is a fail row; the
# token's value is never shown in it.
test_control_state_notify_channel_not_in_env_is_a_fail_row() {
  local tmpdir out rows
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(_cs_env "$tmpdir" -u SLACK_CHANNEL REPOS_ROOT="$tmpdir" SLACK_BOT_TOKEN="zz-marker-value" \
    FLEET_CONTROL_STATE_DIR="$(_cs_side)/ctl" \
    FLEET_WORKER_EXCHANGE_DIR="$tmpdir/xch" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    FLEET_STATE_DIR="$tmpdir/state") || true
  rows=$(grep '^CONTROL_STATE|' <<<"$out")
  rm -rf "$tmpdir"
  [ "$(grep -c '^CONTROL_STATE|fail|' <<<"$rows")" -eq 1 ] || return 1
  grep -q '^CONTROL_STATE|fail|NOTIFY_CHANNEL_NOT_IN_ENV|SLACK_CHANNEL|' <<<"$rows" || return 1
  if grep -q 'zz-marker-value' <<<"$rows"; then return 1; fi
}

test_control_state_unset_is_info() {
  local tmpdir out rc=0 rc2=0 row
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(_cs_env "$tmpdir") || rc=$?
  row=$(_row "$out" "CONTROL_STATE")
  [[ "$row" == "CONTROL_STATE|info|unset|"* ]] || {
    rm -rf "$tmpdir"
    return 1
  }
  out=$(_cs_env "$tmpdir" FLEET_WORKER_EXCHANGE_DIR="$tmpdir/xch") || rc2=$?
  row=$(_row "$out" "CONTROL_STATE")
  rm -rf "$tmpdir"
  [[ "$row" == "CONTROL_STATE|warn|unset|"* ]] && [ "$rc" -eq "$rc2" ]
}

test_control_state_usable_is_ok() {
  local tmpdir out rc=0 rc_base=0 row
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _cs_env "$tmpdir" >/dev/null || rc_base=$?
  out=$(_cs_env "$tmpdir" REPOS_ROOT="$tmpdir" FLEET_CONTROL_STATE_DIR="$(_cs_side)/ctl" \
    FLEET_WORKER_EXCHANGE_DIR="$tmpdir/xch" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    FLEET_STATE_DIR="$tmpdir/state") || rc=$?
  row=$(_row "$out" "CONTROL_STATE")
  rm -rf "$tmpdir"
  [[ "$row" == "CONTROL_STATE|ok|set|"* ]] && [ "$rc" -eq "$rc_base" ]
}

test_control_state_refusals_are_fail_rows_and_issues() {
  local tmpdir out rc=0 rc_base=0 rows
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _cs_env "$tmpdir" >/dev/null || rc_base=$?
  # Relative log dir and no exchange directory: two reasons.
  out=$(_cs_env "$tmpdir" REPOS_ROOT="$tmpdir" FLEET_CONTROL_STATE_DIR="$(_cs_side)/ctl" \
    FLEET_PIPELINE_LOG_DIR="zz-marker-value" FLEET_STATE_DIR="$tmpdir/state") || rc=$?
  rows=$(grep '^CONTROL_STATE|' <<<"$out")
  rm -rf "$tmpdir"
  [ "$(grep -c '^CONTROL_STATE|fail|' <<<"$rows")" -eq 2 ] || return 1
  grep -q '^CONTROL_STATE|fail|LOG_DIR_NOT_ABSOLUTE|FLEET_PIPELINE_LOG_DIR|' <<<"$rows" || return 1
  grep -q '^CONTROL_STATE|fail|EXCHANGE_DIR_NOT_ABSOLUTE|FLEET_WORKER_EXCHANGE_DIR|' <<<"$rows" || return 1
  if grep -q 'zz-marker-value' <<<"$rows"; then return 1; fi
  [ "$rc" -eq $((rc_base + 2)) ]
}

test_control_state_not_migrated_is_a_fail_row() {
  local tmpdir out row
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  mkdir -p "$tmpdir/state"
  : >"$tmpdir/state/fleet-state.db"
  out=$(_cs_env "$tmpdir" REPOS_ROOT="$tmpdir" FLEET_CONTROL_STATE_DIR="$(_cs_side)/ctl" \
    FLEET_WORKER_EXCHANGE_DIR="$tmpdir/xch" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    FLEET_STATE_DIR="$tmpdir/state") || true
  row=$(grep '^CONTROL_STATE|' <<<"$out")
  rm -rf "$tmpdir"
  [[ "$row" == "CONTROL_STATE|fail|NOT_MIGRATED|FLEET_CONTROL_STATE_DIR|"* ]]
}

# The store is off (FLEET_STORE_ENABLE=false), so there is no store file to
# read: a spawn queue, a fence or a run record in the old state directory is
# what shows the deployment is in use.
test_control_state_not_migrated_without_a_store_is_a_fail_row() {
  local tmpdir out row name
  for name in fleet-default-spawn-queue.jsonl T-1-fence T-1-run.json; do
    tmpdir=$(mktemp -d)
    _mk_project_dir "$tmpdir"
    mkdir -p "$tmpdir/state"
    : >"$tmpdir/state/$name"
    out=$(_cs_env "$tmpdir" REPOS_ROOT="$tmpdir" FLEET_CONTROL_STATE_DIR="$(_cs_side)/ctl" FLEET_STORE_ENABLE=false \
      FLEET_WORKER_EXCHANGE_DIR="$tmpdir/xch" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
      FLEET_STATE_DIR="$tmpdir/state") || true
    row=$(grep '^CONTROL_STATE|' <<<"$out")
    rm -rf "$tmpdir"
    [[ "$row" == "CONTROL_STATE|fail|NOT_MIGRATED|FLEET_CONTROL_STATE_DIR|"* ]] || return 1
  done
}

# A control setting that is not an absolute path is the one the notifier
# refuses too (it sends nothing, with one stderr line): the row fails, counts
# as an issue, says so, and never shows the value.
test_control_state_relative_control_dir_is_a_fail_row() {
  local tmpdir out rc=0 rc_base=0 rows
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _cs_env "$tmpdir" >/dev/null || rc_base=$?
  out=$(_cs_env "$tmpdir" REPOS_ROOT="$tmpdir" FLEET_CONTROL_STATE_DIR="zz-marker-value" \
    FLEET_WORKER_EXCHANGE_DIR="$tmpdir/xch" FLEET_PIPELINE_LOG_DIR="$tmpdir/logs" \
    FLEET_STATE_DIR="$tmpdir/state") || rc=$?
  rows=$(grep '^CONTROL_STATE|' <<<"$out")
  rm -rf "$tmpdir"
  [ "$(grep -c '^CONTROL_STATE|fail|' <<<"$rows")" -eq 1 ] || return 1
  grep -q '^CONTROL_STATE|fail|CONTROL_DIR_NOT_ABSOLUTE|FLEET_CONTROL_STATE_DIR|.*the notifier sends nothing' <<<"$rows" || return 1
  if grep -q 'zz-marker-value' <<<"$out"; then return 1; fi
  [ "$rc" -eq $((rc_base + 1)) ]
}

test_log_dir_anchor_absent_passes() {
  local tmpdir out row rc_base rc
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  out=$(_anchor_out "$tmpdir" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/logs")
  rc=$(_anchor_rc "$tmpdir" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/logs")
  rc_base=$(_anchor_rc "$tmpdir")
  row=$(_row "$out" "LOG_DIR_ANCHOR")
  rm -rf "$tmpdir"
  [[ "$row" == "LOG_DIR_ANCHOR|info|"* ]] && [ "$rc" = "$rc_base" ]
}

test_log_dir_anchor_equal_passes() {
  local tmpdir out row rc_mis rc_eq
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  mkdir -p "$tmpdir/logs"
  ln -s "$tmpdir/logs" "$tmpdir/logs-link"
  _anchor "$tmpdir" "$tmpdir/logs-link"
  out=$(_anchor_out "$tmpdir" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/logs")
  rc_eq=$(_anchor_rc "$tmpdir" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/logs")
  rc_mis=$(_anchor_rc "$tmpdir" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/other")
  row=$(_row "$out" "LOG_DIR_ANCHOR")
  rm -rf "$tmpdir"
  [[ "$row" == "LOG_DIR_ANCHOR|ok|"* ]] && [ "$rc_mis" -eq $((rc_eq + 1)) ]
}

test_log_dir_anchor_mismatch_fails() {
  local tmpdir out row rc
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _anchor "$tmpdir" "$tmpdir/router/logs"
  out=$(_anchor_out "$tmpdir" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/fleetd/logs")
  rc=$(_anchor_rc "$tmpdir" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/fleetd/logs")
  row=$(_row "$out" "LOG_DIR_ANCHOR")
  rm -rf "$tmpdir"
  [[ "$row" == "LOG_DIR_ANCHOR|fail|$tmpdir/router/logs|"* ]] &&
    [[ "$row" == *"log-dir-anchor-mismatch"* ]] &&
    [[ "$row" == *"$tmpdir/fleetd/logs"* ]] && [ "$rc" -ne 0 ]
}

test_log_dir_anchor_flag_and_state_dir_sources() {
  local tmpdir row1 row2 row3
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _anchor "$tmpdir" "$tmpdir/a/logs"
  row1=$(_row "$(_anchor_out "$tmpdir" FLEET_STATE_DIR="$tmpdir/b")" "LOG_DIR_ANCHOR")
  row2=$(_row "$(env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u FLEET_STATE_DIR -u FLEET_ENV_CHECK_LOG_DIR \
    bash "$LIB_DIR/fleet-env-check.sh" "$tmpdir" --log-dir "$tmpdir/a/logs" 2>/dev/null || true)" "LOG_DIR_ANCHOR")
  row3=$(_row "$(_anchor_out "$tmpdir" FLEET_PIPELINE_LOG_DIR="$tmpdir/a/logs" FLEET_STATE_DIR="$tmpdir/b")" "LOG_DIR_ANCHOR")
  rm -rf "$tmpdir"
  [[ "$row1" == "LOG_DIR_ANCHOR|fail|"* ]] && [[ "$row2" == "LOG_DIR_ANCHOR|ok|"* ]] &&
    [[ "$row3" == "LOG_DIR_ANCHOR|ok|"* ]]
}

test_log_dir_anchor_unknown_fleetd_dir_is_info() {
  local tmpdir row rc rc_base
  tmpdir=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _anchor "$tmpdir" "$tmpdir/a/logs"
  row=$(_row "$(_anchor_out "$tmpdir")" "LOG_DIR_ANCHOR")
  rc=$(_anchor_rc "$tmpdir")
  rc_base=$(_anchor_rc "$tmpdir" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/a/logs")
  rm -rf "$tmpdir"
  [[ "$row" == "LOG_DIR_ANCHOR|info|$tmpdir/a/logs|"* ]] && [ "$rc" = "$rc_base" ]
}

test_log_dir_anchor_env_repos_root_wins() {
  local tmpdir other row
  tmpdir=$(mktemp -d)
  other=$(mktemp -d)
  _mk_project_dir "$tmpdir"
  _anchor "$tmpdir" "$tmpdir/x/logs"
  _anchor "$other" "$tmpdir/y/logs"
  row=$(_row "$(_anchor_out "$tmpdir" REPOS_ROOT="$other" FLEET_ENV_CHECK_LOG_DIR="$tmpdir/y/logs")" "LOG_DIR_ANCHOR")
  rm -rf "$tmpdir" "$other"
  [[ "$row" == "LOG_DIR_ANCHOR|ok|"* ]]
}

# The tickets host: fleetd's cwd and FLEETD_WORKSPACE = the workspace,
# --state-dir <workspace>/logs, REPOS_ROOT exported, FLEET_PIPELINE_LOG_DIR
# unset; the router preamble anchored <workspace>/logs.
test_log_dir_anchor_tickets_host_layout_passes() {
  local root ws row
  root=$(mktemp -d)
  ws="$root/tickets"
  mkdir -p "$ws/logs"
  _mk_project_dir "$ws"
  _anchor "$root" "$ws/logs"
  row=$(_row "$(cd "$ws" && _anchor_out "$ws" REPOS_ROOT="$root" FLEETD_WORKSPACE="$ws" \
    FLEET_ENV_CHECK_LOG_DIR="$ws/logs")" "LOG_DIR_ANCHOR")
  rm -rf "$root"
  [[ "$row" == "LOG_DIR_ANCHOR|ok|$ws/logs|"* ]]
}

# ═══════════════════════════════════════════════════════════════════════════════
# Runner
# ═══════════════════════════════════════════════════════════════════════════════

FILTER="${1:-}"
for fn in \
  test_linear_key_present_masks_value \
  test_linear_key_missing_is_issue \
  test_github_token_optional_when_auto_pr_off \
  test_github_token_required_when_auto_pr_on \
  test_github_token_masks_value \
  test_slack_bot_token_warn_when_absent \
  test_slack_bot_token_masks_value \
  test_repos_root_ok_when_declared \
  test_repos_root_missing_when_no_claude_md \
  test_repos_root_auto_derived_does_not_count_as_issue \
  test_claude_bin_default_ok_when_resolvable \
  test_claude_cmd_overrides_and_resolves \
  test_claude_cmd_missing_binary_is_issue \
  test_jq_ok_when_present \
  test_gh_required_only_when_auto_pr_on \
  test_rowcount_matches_emitted_rows \
  test_summary_file_written \
  test_permission_mode_auto_when_not_configured_and_not_an_issue \
  test_permission_mode_ok_when_claude_cmd_specifies_one \
  test_not_root_ok_for_normal_user \
  test_claude_code_simple_ok_when_unset \
  test_claude_code_simple_missing_when_bare_active \
  test_restricted_missing_when_active \
  test_permission_probe_skipped_by_default \
  test_permission_probe_skipped_in_a_narrowed_environment \
  test_worker_autonomy_default_is_auto_and_not_an_issue \
  test_worker_autonomy_valid_values_ok \
  test_worker_autonomy_invalid_value_refuses \
  test_log_dir_anchor_absent_passes \
  test_control_state_repos_root_only_in_claude_md_is_a_fail_row \
  test_control_state_notify_channel_not_in_env_is_a_fail_row \
  test_control_state_unset_is_info \
  test_control_state_usable_is_ok \
  test_control_state_refusals_are_fail_rows_and_issues \
  test_control_state_not_migrated_is_a_fail_row \
  test_control_state_not_migrated_without_a_store_is_a_fail_row \
  test_control_state_relative_control_dir_is_a_fail_row \
  test_log_dir_anchor_equal_passes \
  test_log_dir_anchor_mismatch_fails \
  test_log_dir_anchor_flag_and_state_dir_sources \
  test_log_dir_anchor_unknown_fleetd_dir_is_info \
  test_log_dir_anchor_env_repos_root_wins \
  test_log_dir_anchor_tickets_host_layout_passes \
  test_lib_sync_no_rows_without_install \
  test_lib_sync_one_ok_row_per_installed_plugin \
  test_lib_sync_stale_is_a_warning_never_an_issue \
  test_worker_env_mode_default_is_inherit_and_no_preflight \
  test_worker_env_mode_unknown_value_warns_and_is_not_shown \
  test_worker_env_operator_refused_name_warns_by_name_only \
  test_worker_env_operator_list_with_an_equals_sign_is_not_used \
  test_worker_env_preflight_missing_binary_is_not_found_and_a_path_with_a_space_runs \
  test_worker_env_preflight_names_the_failed_command_and_is_not_an_issue \
  test_worker_env_preflight_passes_with_the_operator_name; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
