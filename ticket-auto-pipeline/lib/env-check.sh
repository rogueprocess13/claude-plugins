#!/usr/bin/env bash
# ticket-env-check — validates env vars and config required by ticket-auto-pipeline.
#
# Output: pipe-delimited rows between ---BEGIN_VARS--- / ---END_VARS---
# Format: NAME|STATUS|VALUE|LOCATION|NOTE
#   STATUS  ok=present  missing=required+absent  auto=derivable  warn=optional+absent
#   LOCATION  settings.local.json | CLAUDE.md | either
#
# Usage: env-check.sh [PROJECT_DIR] [--mode full|validate] [--summary-file PATH] [--show]
#   --mode full|validate  Output mode: full=pipe-delimited (default), validate=colored pass/fail
#   --summary-file PATH   Write delimited block to PATH; print only "Written to PATH"
#   --show                Also print a human-readable table to stdout
#   --anchor-log-dir PATH Write the log-dir anchor ($REPOS_ROOT/.ticket-auto/log-dir,
#                         state-root-anchor) with PATH's absolute form, print
#                         "LOG_DIR_ANCHOR: <value now anchored>" and exit: 0 when
#                         the anchor holds PATH, 1 when it already names another
#                         dir (never replaced), 2 when REPOS_ROOT is unknown.
#   --create-labels       Create any board-projected Linear label (needs-info,
#                         needs-adr, rejected, reviewed) the team lacks.
# Full mode checks those labels whenever LINEAR_API_KEY is loaded (rows
# LINEAR_TEAM and label:<name>; ENV_CHECK_SKIP_LINEAR=1 skips the check).
# Full mode reports the anchor as the LOG_DIR_ANCHOR row; when it is absent and
# stdin is a terminal (or ENV_CHECK_INTERACTIVE=1) it asks before anchoring
# PROJECT_DIR/logs.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared scripts freshness (lib/lib-sync-check.sh): a plugin updated inside a
# running session fires no SessionStart, so this entry point brings
# ~/.claude/skills to the installed version itself. Acts only for an installed
# copy (under ~/.claude/skills or the plugin cache); a checkout does nothing.
# After a sync this file may have been rewritten under bash, so it runs itself
# again once (LIB_SYNC_REEXEC stops a second time). One `if`, which bash reads
# in full before it runs any of it. Fail-open; TICKET_LIB_SYNC_CHECK=off.
if [ -z "${LIB_SYNC_REEXEC:-}" ]; then
  _ls_f="$SCRIPT_DIR/lib-sync-check.sh"
  if [ -f "$_ls_f" ]; then
    # shellcheck source=/dev/null
    source "$_ls_f" 2>/dev/null || true
  fi
  if declare -f lib_sync_entry >/dev/null 2>&1 && lib_sync_entry "${BASH_SOURCE[0]}"; then
    export LIB_SYNC_REEXEC=1
    exec bash "$0" "$@"
  fi
fi
[ -f "$SCRIPT_DIR/error-handler.sh" ] && source "$SCRIPT_DIR/error-handler.sh"
# resolve_uat_url lives in linear-api.sh (function definitions only — safe to
# source here). Both UAT_URL sites below delegate to it so there is one
# resolution order, not three.
[ -f "$SCRIPT_DIR/linear-api.sh" ] && source "$SCRIPT_DIR/linear-api.sh"
# claude_md_field — the single CLAUDE.md field grammar shared with
# resolve_uat_url and ticket-preamble.sh. Every CLAUDE.md read below goes
# through it, so validate mode and report mode cannot drift apart (#417).
source "$SCRIPT_DIR/claude-md-field.sh"

SUMMARY_FILE=""
SHOW=""
PROJECT_DIR=""
_MODE="full"
_EXPECTING_SUMMARY_PATH=false
ANCHOR_PATH=""
CREATE_LABELS=false
_ANCHOR_FLAG=false
_EXPECTING_ANCHOR_PATH=false
for arg in "${@}"; do
  if $_EXPECTING_ANCHOR_PATH; then
    ANCHOR_PATH="$arg"
    _EXPECTING_ANCHOR_PATH=false
    continue
  fi
  if $_EXPECTING_SUMMARY_PATH; then
    if [[ "$arg" == --* ]]; then
      echo "env-check: --summary-file requires a path argument (got flag: $arg)" >&2
      error_exit 12 "env-check: required configuration missing"
    fi
    SUMMARY_FILE="$arg"
    _EXPECTING_SUMMARY_PATH=false
    continue
  fi
  case "$arg" in
  --mode) _MODE="" ;;
  --mode=*) _MODE="${arg#*=}" ;;
  --summary-file) _EXPECTING_SUMMARY_PATH=true ;;
  --summary-file=*) SUMMARY_FILE="${arg#*=}" ;;
  --show) SHOW="1" ;;
  --create-labels) CREATE_LABELS=true ;;
  --anchor-log-dir)
    _ANCHOR_FLAG=true
    _EXPECTING_ANCHOR_PATH=true
    ;;
  --anchor-log-dir=*)
    _ANCHOR_FLAG=true
    ANCHOR_PATH="${arg#*=}"
    ;;
  *)
    if [ "$_MODE" = "" ]; then
      _MODE="$arg"
    elif [ -z "$PROJECT_DIR" ]; then
      PROJECT_DIR="$arg"
    else
      echo "env-check: unexpected argument: $arg" >&2
      error_exit 12 "env-check: required configuration missing"
    fi
    ;;
  esac
done

if $_EXPECTING_SUMMARY_PATH; then
  echo "env-check: --summary-file requires a path argument" >&2
  error_exit 12 "env-check: required configuration missing"
fi
if $_ANCHOR_FLAG && [ -z "$ANCHOR_PATH" ]; then
  echo "env-check: --anchor-log-dir requires a path argument" >&2
  exit 2
fi
PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"

source "$SCRIPT_DIR/log-dir.sh"
# skill_shadow_list / _skill_shadow_default_root: user-level SKILL.md files that
# shadow this plugin's skills (SKILL_SHADOW row).
source "$SCRIPT_DIR/skill-shadow.sh"
_EC_PLUGIN_ROOT=$(_skill_shadow_default_root 2>/dev/null || true)

# The plugin registers the token-tracker hooks itself (plugin.json SubagentStart
# and SubagentStop), so an installed plugin needs no settings.json entry. Only
# a host without the plugin manifest falls back to the settings.json check.
_EC_PLUGIN_HOOKS=false
if [ -n "$_EC_PLUGIN_ROOT" ] && [ -f "$_EC_PLUGIN_ROOT/.claude-plugin/plugin.json" ] &&
  jq -e '(.hooks.SubagentStart // [] | [.[].hooks[]?.command | select(test("token-tracker-start"))] | length > 0)
     and (.hooks.SubagentStop // [] | [.[].hooks[]?.command | select(test("token-tracker\\.sh"))] | length > 0)' \
    "$_EC_PLUGIN_ROOT/.claude-plugin/plugin.json" >/dev/null 2>&1; then
  _EC_PLUGIN_HOOKS=true
fi

# Prints "name|path" per shadowing SKILL.md, user level then project level.
_ec_skill_shadows() {
  [ -n "$_EC_PLUGIN_ROOT" ] || return 0
  local d
  for d in "${ENV_CHECK_USER_SKILLS_DIR:-$HOME/.claude/skills}" "$PROJECT_DIR/.claude/skills"; do
    skill_shadow_list "$_EC_PLUGIN_ROOT" "$d" 2>/dev/null | tr '\t' '|'
  done
}

# Shared scripts against the installed plugin versions (lib/lib-sync-check.sh):
# one "status|plugin version|note" line per plugin of this marketplace that
# has an install record and a sync hook with a stamp (ok or stale); nothing
# for a plugin that is not installed. Reads only: the check at the top of
# this script, the preamble and the other entry points do the re-sync.
_ec_lib_sync_rows() {
  [ -f "$SCRIPT_DIR/lib-sync-check.sh" ] || return 0
  local out plugin state rec inst
  out=$(bash "$SCRIPT_DIR/lib-sync-check.sh" check 2>/dev/null) || return 0
  while IFS='|' read -r _ plugin state rec inst; do
    case "$state" in
    ok) printf 'ok|%s %s|\n' "$plugin" "${rec:-unknown}" ;;
    stale) printf 'warn|%s %s|stale: %s is installed — start a new session, or run the pipeline once: it re-syncs itself (in a two-user deployment only a session or run of the worker user does that)\n' "$plugin" "${rec:-unknown}" "$inst" ;;
    esac
  done < <(sed -n '/^LIB_SYNC|/p' <<<"$out")
  return 0
}

# Minimum versions between plugins (requires.tsv, read by lib/plugin-root.sh):
# one "status|<plugin> needs <other> >= <minimum>|<other> <found>|note" line
# per requirement. ok, or warn when the other plugin is older than the minimum
# or not installed. Reads only; never an issue.
_ec_requires_rows() {
  [ -f "$SCRIPT_DIR/plugin-root.sh" ] || return 0
  local out plugin own needs minimum have state
  out=$(bash "$SCRIPT_DIR/plugin-root.sh" requires 2>/dev/null) || return 0
  while IFS='|' read -r _ plugin own needs minimum have state; do
    case "$state" in
    ok) printf 'ok|%s needs %s >= %s|%s %s|\n' "$plugin" "$needs" "$minimum" "$needs" "$have" ;;
    below) printf 'warn|%s needs %s >= %s|%s %s|%s %s is older than the minimum — update %s (claude plugin update), then start a new session and restart fleetd\n' "$plugin" "$needs" "$minimum" "$needs" "$have" "$needs" "$have" "$needs" ;;
    missing) printf 'warn|%s needs %s >= %s|%s not installed|%s is not installed — install it (claude plugin install), then start a new session\n' "$plugin" "$needs" "$minimum" "$needs" "$needs" ;;
    esac
  done < <(sed -n '/^REQUIRES|/p' <<<"$out")
  return 0
}

# REPOS_ROOT for the anchor: env first, then the project's CLAUDE.md (the same
# order ticket-preamble.sh uses).
_env_check_repos_root() {
  if [ -n "${REPOS_ROOT:-}" ]; then
    printf '%s\n' "$REPOS_ROOT"
    return 0
  fi
  claude_md_field "$PROJECT_DIR/CLAUDE.md" REPOS_ROOT 2>/dev/null || true
}

# The folder the settings readers take at run time (workspace-claude-md): the
# real REPOS_ROOT (env, then this project's CLAUDE.md), else the project
# folder, as the rows read before. The DESIGN_ROOT, RECORD_*,
# FAST_PATH_CONFIDENCE_THRESHOLD and PR_REVIEW_FIX_SEVERITY rows read through
# claude_md_setting with it, so they show the value a run uses.
_ec_settings_root() {
  local rr
  rr=$(_env_check_repos_root)
  printf '%s\n' "${rr:-$PROJECT_DIR}"
}

# CLAUDE_MD_SPLIT rows: a key of the settings readers that this project's
# CLAUDE.md declares with another value than the one a run uses, or that a
# run does not read at all. Names the key and both files, never a value. A
# warning: never added to $issues, never a failure.
_EC_SPLIT_KEYS="DESIGN_ROOT RECORD_ALLOWED RECORD_UAT_SYNTHETIC RECORD_BOARD_URL PR_REVIEW_FIX_SEVERITY FAST_PATH_CONFIDENCE_THRESHOLD"
_ec_split_rows() { # <tickets CLAUDE.md> <settings root>
  local file="$1" root="$2" key mine used src note
  [ -f "$file" ] || return 0
  for key in $_EC_SPLIT_KEYS; do
    mine=$(claude_md_field "$file" "$key" 2>/dev/null) || continue
    used=$(claude_md_setting "$key" "$root" 2>/dev/null) || used=""
    [ "$used" != "$mine" ] || continue
    if [ -n "$used" ]; then
      src=$(claude_md_setting_source "$key" "$root" 2>/dev/null) || src=""
      [ "$src" != env ] || src="the environment"
      note="a run uses another value, from ${src}"
    else
      note="a run does not read this key here: it reads ${root%/}/CLAUDE.md and a generated file's generated part only"
    fi
    printf 'CLAUDE_MD_SPLIT|warn|%s|%s|%s\n' "$key" "${file//|/ }" "${note//|/ }"
  done
  return 0
}

# WORKSPACE_CLAUDE_MD row (workspace-claude-md, design 6): printed only when
# the wiki has core/workspace.json, so a workspace without core/ sees nothing
# new. ok when the generator's preview says current; warn for every other
# state, for an unknown template, for a setting in the tail (not approved) and
# for core/ changes not committed in the wiki. Never missing, never added to
# $issues. The state and hashes come from `workspace-claude-md.sh preview`
# only: nothing here computes a hash. REPOS_ROOT: env, then this CLAUDE.md,
# else the generator's default (the parent of the tickets folder). WIKI_ROOT:
# claude_md_setting, the run's own rule (env, the generated part of a
# generated tickets file, $REPOS_ROOT/CLAUDE.md), never the tail; when that
# gives no absolute path, REPOS_ROOT/wiki as the generator takes it. In a
# managed deployment (preview's `approved` is null) the note names the
# dashboard instead of the terminal render.
_ec_workspace_row() { # <tickets folder>
  local tickets repos wiki json state note="" code detail settings rc=0
  tickets=$(cd -- "$1" 2>/dev/null && pwd) || return 0
  repos=$(_env_check_repos_root)
  [ -n "$repos" ] || repos="${tickets%/*}"
  wiki=$(claude_md_setting WIKI_ROOT "$repos" 2>/dev/null) || wiki=""
  case "$wiki" in /*) ;; *) wiki="${repos%/}/wiki" ;; esac
  wiki="${wiki%/}"
  [ -e "$wiki/core/workspace.json" ] || [ -L "$wiki/core/workspace.json" ] || return 0
  if ! command -v jq >/dev/null 2>&1; then
    printf 'WORKSPACE_CLAUDE_MD|warn|unknown|CLAUDE.md|jq is not installed: the state was not read\n'
    return 0
  fi
  json=$(REPOS_ROOT="$repos" WIKI_ROOT="$wiki" bash "$SCRIPT_DIR/workspace-claude-md.sh" preview --tickets "$tickets" 2>/dev/null) || rc=$?
  state=$(jq -r '.state // empty' <<<"$json" 2>/dev/null) || state=""
  case "$state" in
  unmanaged) return 0 ;;
  "")
    printf 'WORKSPACE_CLAUDE_MD|warn|unknown|CLAUDE.md|the generator gave no state (exit %s)\n' "$rc"
    return 0
    ;;
  refused)
    code=$(jq -r '.code // ""' <<<"$json" | LC_ALL=C tr -cd 'A-Z_')
    detail=$(jq -j '.detail // ""' <<<"$json" | LC_ALL=C tr -c ' -~' '?' | tr '|' ' ')
    printf 'WORKSPACE_CLAUDE_MD|warn|refused|CLAUDE.md|%s: %s — fix core/ in the wiki\n' "$code" "$detail"
    return 0
    ;;
  current) ;;
  approval-pending | stale)
    if [ "$(jq -r '.approved' <<<"$json")" = null ]; then
      note="managed: a person approves the render in the dashboard (Decisions)"
    else
      note="a person runs: bash ~/.claude/skills/lib/workspace-claude-md.sh render (in the tickets folder)"
    fi
    [ "$state" != stale ] || note="CLAUDE.md is not the text core/ gives; $note"
    ;;
  hand-edited) note="the generated part was edited by hand; move the change to core/ in the wiki" ;;
  *) state=$(LC_ALL=C tr -cd 'a-z-' <<<"$state") ;;
  esac
  [ "$(jq -r '.template_known' <<<"$json")" != false ] ||
    note="${note:+$note; }the template is not one this plugin shipped"
  settings=$(jq -r '(.tail_settings // []) | join(" ")' <<<"$json" | LC_ALL=C tr -cd 'A-Z0-9_ ')
  [ -z "$settings" ] || note="${note:+$note; }settings after the marker are not approved: $settings"
  # Through control_git (lib/control-git.sh): no hook, file-monitor program,
  # pager or external diff runs, and a repository whose own settings name a
  # clean or process filter is not read (exit 125). Only the wiki's own
  # repository: without $wiki/.git, git would walk up to a parent one. Any
  # failure is "could not check", never clean.
  if [ -e "$wiki/.git" ]; then
    local st rc_g=0
    st=$(source "$SCRIPT_DIR/control-git.sh" && control_git "$wiki" status --porcelain -- core/ 2>/dev/null) || rc_g=$?
    if [ "$rc_g" -ne 0 ]; then
      note="${note:+$note; }could not check core/ for changes not committed in the wiki"
    elif [ -n "$st" ]; then
      note="${note:+$note; }core/ has changes not committed in the wiki"
    fi
  fi
  if [ "$state" = current ] && [ -z "$note" ]; then
    printf 'WORKSPACE_CLAUDE_MD|ok|current|CLAUDE.md|generated from core/ and approved\n'
  else
    printf 'WORKSPACE_CLAUDE_MD|warn|%s|CLAUDE.md|%s\n' "$state" "${note:-not current}"
  fi
  return 0
}

if [ -n "$ANCHOR_PATH" ]; then
  _rr=$(_env_check_repos_root)
  if [ -z "$_rr" ]; then
    echo "env-check: --anchor-log-dir needs REPOS_ROOT (env or CLAUDE.md in ${PROJECT_DIR})" >&2
    exit 2
  fi
  _want=$(realpath -m -- "$ANCHOR_PATH")
  _rc=0
  _have=$(REPOS_ROOT="$_rr" ticket_log_dir_anchor_write "$_want") || _rc=$?
  if [ "$_rc" -ne 0 ]; then
    echo "env-check: could not write the anchor under ${_rr}/.ticket-auto" >&2
    exit 1
  fi
  echo "LOG_DIR_ANCHOR: ${_have}"
  if [ "$(realpath -m -- "$_have")" != "$_want" ]; then
    echo "env-check: already anchored at ${_have}; the anchor is never replaced. To move: stop the fleet, mv the dir, rewrite ${_rr}/.ticket-auto/log-dir, start the fleet" >&2
    exit 1
  fi
  exit 0
fi

# Reject unknown --mode values
case "${_MODE:-full}" in
full | validate) ;;
*)
  echo "ERROR: unknown --mode '${_MODE:-}'. Valid modes: full, validate" >&2
  error_exit 12 "env-check: required configuration missing"
  ;;
esac
# ── Color helpers (used by validate mode) ─────────────────────────────────────
RED=$(tput setaf 1 2>/dev/null || echo "")
GREEN=$(tput setaf 2 2>/dev/null || echo "")
YELLOW=$(tput setaf 3 2>/dev/null || echo "")
BLUE=$(tput setaf 4 2>/dev/null || echo "")
BOLD=$(tput bold 2>/dev/null || echo "")
RESET=$(tput sgr0 2>/dev/null || echo "")

say() { echo "${BOLD}${1}${RESET}: ${2}"; }
pass() { echo "  ${GREEN}ok${RESET}  ${1}"; }
fail() { echo "  ${RED}MISS${RESET} ${1} — ${2}"; }
warn() { echo "  ${YELLOW}warn${RESET} ${1} — ${2}"; }
info() { echo "  ${BLUE}info${RESET} ${1} — ${2}"; }

# Walk ancestors from start_dir; emit the first dir with ≥2 child repos on stdout.
# Returns empty string (exit 0) when no qualifying ancestor is found.
_derive_repos_root() {
  local walk_dir="$1"
  while [ "$walk_dir" != "/" ] && [ "$walk_dir" != "." ]; do
    local count=0
    for child in "$walk_dir"/*/; do
      [ -d "$child" ] || continue
      if [ -d "$child/.git" ] || [ -f "$child/CLAUDE.md" ]; then
        count=$((count + 1))
      fi
    done
    if [ "$count" -ge 2 ]; then
      echo "$walk_dir"
      return 0
    fi
    walk_dir="$(dirname "$walk_dir")"
  done
}

# ── Validate mode ─────────────────────────────────────────────────────────────
if [ "${_MODE:-full}" = "validate" ]; then
  # Resolve CLAUDE.md path: if PROJECT_DIR points to a file, it IS the CLAUDE.md
  if [ -f "$PROJECT_DIR" ]; then
    CLAUDE_MD="$PROJECT_DIR"
    PROJECT_DIR="$(dirname "$PROJECT_DIR")"
  else
    CLAUDE_MD="$PROJECT_DIR/CLAUDE.md"
  fi
  cd "$PROJECT_DIR"

  failures=0

  echo ""
  say "check" "pre-flight infrastructure"

  # GitHub token check (never fatal). One HEAD request to the user endpoint:
  # its status says whether the token is accepted, and its X-OAuth-Scopes
  # header lists a classic token's scopes. No organisation or repository is
  # named, so the result is the same for every user. A fine-grained token
  # sends no such header: its rights are per repository and cannot be read
  # here.
  # Pipe the Authorization header via stdin to avoid exposing the token in
  # /proc/*/cmdline (curl -H would leak it in process listings).
  if [ -n "${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]; then
    _pat_headers=$(printf 'Authorization: token %s\r\n' "$GITHUB_PERSONAL_ACCESS_TOKEN" | curl -s -I --max-time 10 -H @- https://api.github.com/user 2>/dev/null | tr -d '\r' || true)
    _pat_status=$(printf '%s\n' "$_pat_headers" | awk 'NR == 1 { print $2 }')
    if [ "$_pat_status" = "200" ]; then
      if printf '%s\n' "$_pat_headers" | grep -qi '^x-oauth-scopes:'; then
        _pat_scopes=$(printf '%s\n' "$_pat_headers" | grep -i '^x-oauth-scopes:' | head -1 | cut -d: -f2- | tr -d ' ')
        case ",$_pat_scopes," in
          *,repo,*) pass "GitHub PAT (authenticated, repo scope confirmed)" ;;
          *) warn "GitHub PAT (authenticated, but the token has no 'repo' scope — PR creation may fail; scopes: ${_pat_scopes:-none})" ;;
        esac
      else
        warn "GitHub PAT (authenticated; a fine-grained token's rights cannot be read here — it needs Contents and Pull requests read/write on each repository)"
      fi
    elif [ "$_pat_status" = "401" ]; then
      warn "GitHub PAT (GitHub refused the token: HTTP 401 — it is expired or wrong)"
    else
      # No answer, or an answer that says nothing about the token.
      warn "GitHub PAT (scope validation unavailable — GitHub API unreachable)"
    fi
  else
    fail "GITHUB_PERSONAL_ACCESS_TOKEN not set" "add to .claude/settings.local.json"
    failures=$((failures + 1))
  fi

  echo ""
  say "check" "shell environment variables"

  # LINEAR_API_KEY
  if [ -n "${LINEAR_API_KEY:-}" ]; then
    pass "LINEAR_API_KEY"
  elif [ -f "$PROJECT_DIR/.env" ] && grep -q '^LINEAR_API_KEY=' "$PROJECT_DIR/.env" 2>/dev/null; then
    pass "LINEAR_API_KEY (in .env)"
  else
    fail "LINEAR_API_KEY" "add to .claude/settings.local.json env block — required by lib/linear-api.sh"
    failures=$((failures + 1))
  fi

  # LINEAR_API_URL (optional, has default)
  if [ -n "${LINEAR_API_URL:-}" ]; then
    pass "LINEAR_API_URL (override)"
  else
    pass "LINEAR_API_URL (default: https://api.linear.app/graphql)"
  fi

  # GITHUB_PERSONAL_ACCESS_TOKEN
  if [ -n "${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]; then
    pass "GITHUB_PERSONAL_ACCESS_TOKEN"
  else
    fail "GITHUB_PERSONAL_ACCESS_TOKEN" "add to ~/.claude/settings.json env block — required by GitHub MCP"
    failures=$((failures + 1))
  fi

  echo ""
  say "check" "CLAUDE.md values ($CLAUDE_MD)"

  if [ ! -f "$CLAUDE_MD" ]; then
    fail "CLAUDE.md not found at $CLAUDE_MD" "ticket-auto guard should have already verified working directory"
    echo ""
    echo "${RED}${BOLD}Validation failed: ${failures} missing${RESET}"
    error_exit 12 "env-check: required configuration missing"
  fi

  # REPOS_ROOT
  if val=$(claude_md_field "$CLAUDE_MD" REPOS_ROOT); then
    pass "REPOS_ROOT ($val)"
  else
    DERIVED="$(_derive_repos_root "$(dirname "$CLAUDE_MD")")"
    if [ -n "$DERIVED" ]; then
      fail "REPOS_ROOT" "not in CLAUDE.md — propose: REPOS_ROOT = $DERIVED"
    else
      fail "REPOS_ROOT" "CLAUDE.md missing REPOS_ROOT = /path/to/repos — skills can't resolve repo paths"
    fi
    failures=$((failures + 1))
  fi

  # Tickets-root layout (issue #763): never a failure.
  IFS='|' read -r _tl_s _tl_v _tl_n < <(bash "$SCRIPT_DIR/ticket-dir.sh" layout "$(dirname "$CLAUDE_MD")" --row) || true
  if [ "${_tl_s:-}" = ok ]; then pass "tickets root: $_tl_v ($_tl_n)"; else warn "tickets root: ${_tl_v:-unknown}" "${_tl_n:-}"; fi

  # LOCAL_URL
  if [ -n "${LOCAL_URL:-}" ]; then
    pass "LOCAL_URL ($LOCAL_URL via env)"
  elif val=$(claude_md_field "$CLAUDE_MD" LOCAL_URL) && [[ "$val" =~ ^https?:// ]]; then
    pass "LOCAL_URL ($val)"
  else
    fail "LOCAL_URL" "required by ticket-verify — add to env or CLAUDE.md"
    failures=$((failures + 1))
  fi

  # UAT_URL — resolution delegated to resolve_uat_url (lib/linear-api.sh)
  if val=$(resolve_uat_url "$(dirname "$CLAUDE_MD")" 2>/dev/null); then
    if [ -n "${UAT_URL:-}" ]; then
      pass "UAT_URL ($val via env)"
    else
      pass "UAT_URL ($val)"
    fi
  else
    fail "UAT_URL" "required by ticket-verify — add to env or CLAUDE.md"
    failures=$((failures + 1))
  fi

  # BE_TEST_CMD (optional)
  if grep -q 'BE_TEST_CMD' "$CLAUDE_MD" 2>/dev/null; then
    pass "BE_TEST_CMD (present)"
  else
    warn "BE_TEST_CMD" "missing — ticket-implement will skip BE tests"
  fi

  # BE_TEST_RUNNER (optional) — exact test invocation for pyenv/pipenv environments
  if grep -q 'BE_TEST_RUNNER' "$CLAUDE_MD" 2>/dev/null; then
    pass "BE_TEST_RUNNER (present)"
  else
    info "BE_TEST_RUNNER" "not set — will use BE_TEST_CMD directly"
  fi

  # SLACK_CHANNEL (optional)
  if grep -q 'SLACK_CHANNEL' "$CLAUDE_MD" 2>/dev/null; then
    pass "SLACK_CHANNEL (present)"
  else
    warn "SLACK_CHANNEL" "missing — ticket-overseer will print to stdout only"
  fi

  # WIKI_ROOT (optional)
  if grep -q 'WIKI_ROOT\|wiki/' "$CLAUDE_MD" 2>/dev/null; then
    pass "WIKI_ROOT (wiki path present)"
  else
    warn "WIKI_ROOT" "missing — appraise will skip wiki bootstrapping"
  fi

  # RECORD_ALLOWED (optional, ticket-auto-record) — environments `--record`
  # may capture: `local` and/or `uat`, comma-separated. They must hold
  # synthetic data only; `uat` also needs RECORD_UAT_SYNTHETIC=true.
  # RECORD_BOARD_URL (optional) is the Linear project/view the board
  # recorder opens. Silent when RECORD_ALLOWED is not set.
  _ec_root=$(_ec_settings_root)
  val=$(claude_md_setting RECORD_ALLOWED "$_ec_root" 2>/dev/null) || val=""
  if [ -n "$val" ]; then
    _syn=$(claude_md_setting RECORD_UAT_SYNTHETIC "$_ec_root" 2>/dev/null) || _syn=
    _rec=$(source "$SCRIPT_DIR/record.sh" && record_allowed_parse "$val" "$_syn" 2>/dev/null | tr '\n' ' ')
    if [ -n "$_rec" ]; then
      pass "RECORD_ALLOWED (${_rec% }) — synthetic data only"
    else
      warn "RECORD_ALLOWED" "'$val' allows nothing — use local and/or uat (uat needs RECORD_UAT_SYNTHETIC=true); --record will be refused"
    fi
  fi

  # FAST_PATH_CONFIDENCE_THRESHOLD (optional, #774) — silent when unset. A
  # value below the default, or an invalid one, is a warning, never a failure.
  if [ -f "$SCRIPT_DIR/fast-path-threshold.sh" ]; then
    source "$SCRIPT_DIR/fast-path-threshold.sh"
    while IFS='|' read -r _fp_name _fp_status _fp_value _fp_loc _fp_note; do
      case "$_fp_status" in
      ok) pass "$_fp_name ($_fp_value via $_fp_loc) — $_fp_note" ;;
      warn) warn "$_fp_name ($_fp_value via $_fp_loc)" "$_fp_note" ;;
      *) [ -z "$_fp_name" ] || info "$_fp_name ($_fp_value via $_fp_loc)" "$_fp_note" ;;
      esac
    done < <(fast_path_threshold_env_check_row "$_ec_root" 2>/dev/null || true)
  fi

  # PR_REVIEW_FIX_SEVERITY (optional, review-finding-rule) — silent when
  # unset. An invalid value is a warning, never a failure.
  if [ -f "$SCRIPT_DIR/pr-review-severity.sh" ]; then
    source "$SCRIPT_DIR/pr-review-severity.sh"
    while IFS='|' read -r _ps_name _ps_status _ps_value _ps_loc _ps_note; do
      case "$_ps_status" in
      warn) warn "$_ps_name ($_ps_value via $_ps_loc)" "$_ps_note" ;;
      *) [ -z "$_ps_name" ] || info "$_ps_name ($_ps_value via $_ps_loc)" "$_ps_note" ;;
      esac
    done < <(pr_review_severity_env_check_row "$_ec_root" 2>/dev/null || true)
  fi

  # DESIGN_ROOT (optional, #858) — silent when unset. Set, it makes
  # DESIGN_REF_MISSING blocking, so a folder that does not exist warns.
  if [ -f "$SCRIPT_DIR/design-ref.sh" ]; then
    _dr=$(source "$SCRIPT_DIR/design-ref.sh" && design_ref_root "$_ec_root" 2>/dev/null) || _dr=""
    if [ -n "$_dr" ] && [ -d "$_dr" ]; then
      pass "DESIGN_ROOT ($_dr) — UI tickets need a ## Design reference"
    elif [ -n "$_dr" ]; then
      warn "DESIGN_ROOT ($_dr)" "not a directory — design files will not be found, and DESIGN_REF_MISSING still blocks UI tickets"
    fi
  fi

  # CLAUDE_MD_SPLIT (workspace-claude-md): a warning, never a failure.
  while IFS='|' read -r _sp_name _sp_status _sp_key _sp_file _sp_note; do
    [ -z "$_sp_name" ] || warn "$_sp_name ($_sp_key in $_sp_file)" "$_sp_note"
  done < <(_ec_split_rows "$CLAUDE_MD" "$_ec_root" 2>/dev/null || true)

  # WORKSPACE_CLAUDE_MD (workspace-claude-md): only with core/workspace.json
  # in the wiki; a warning, never a failure.
  while IFS='|' read -r _wc_name _wc_status _wc_state _wc_loc _wc_note; do
    case "$_wc_status" in
    ok) pass "$_wc_name ($_wc_state) — $_wc_note" ;;
    warn) warn "$_wc_name ($_wc_state)" "$_wc_note" ;;
    esac
  done < <(_ec_workspace_row "$(dirname "$CLAUDE_MD")" 2>/dev/null || true)

  # Run readiness (#772, lib/readiness-env-check.sh): env-start.sh (with the
  # #419 VERIFY_REPO_PATH_* wiring), the Playwright MCP server and browser,
  # the GitNexus index and the prescan docs. Warnings only, never a failure.
  if [ -f "$SCRIPT_DIR/readiness-env-check.sh" ]; then
    source "$SCRIPT_DIR/readiness-env-check.sh"
    while IFS='|' read -r _rd_name _rd_status _rd_value _rd_loc _rd_note; do
      case "$_rd_status" in
      ok) pass "$_rd_name: ${_rd_value:-ok} — $_rd_note" ;;
      warn) warn "$_rd_name${_rd_value:+ ($_rd_value)}" "$_rd_note" ;;
      *) [ -z "$_rd_name" ] || info "$_rd_name" "$_rd_note" ;;
      esac
    done < <(readiness_env_check_rows "$PROJECT_DIR" 2>/dev/null || true)
  fi

  # VERIFY_SERVED_PORTS (optional) — extra ports whose listener must also serve
  # the ticket's code, besides LOCAL_URL's port.
  if val=$(claude_md_field "$CLAUDE_MD" VERIFY_SERVED_PORTS); then
    _bad_ports=""
    for _item in $(printf '%s' "$val" | tr ',' ' '); do
      [[ "$_item" =~ ^[0-9]+$ || "$_item" =~ ^https?://[^/:]+(:[0-9]+)?(/.*)?$ ]] || _bad_ports="$_bad_ports $_item"
    done
    if [ -z "$_bad_ports" ]; then
      pass "VERIFY_SERVED_PORTS ($val)"
    else
      warn "VERIFY_SERVED_PORTS" "unparseable item(s):$_bad_ports — use ports or http(s) URLs, comma or space separated"
    fi
  fi

  # VERIFY_ALWAYS_RESTART (optional, no default) — the one service that
  # ticket-verify adds to every `env-start.sh --restart <services>` call.
  if val=$(claude_md_field "$CLAUDE_MD" VERIFY_ALWAYS_RESTART); then
    if [[ "$val" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      pass "VERIFY_ALWAYS_RESTART ($val)"
    else
      warn "VERIFY_ALWAYS_RESTART" "'$val' is not one service name (letters, digits, . _ -) — ticket-verify ignores it"
    fi
  else
    info "VERIFY_ALWAYS_RESTART" "not set — ticket-verify restarts only the services a ticket names (set it to the service that must restart on every run, for example the front end)"
  fi

  echo ""
  say "check" "plugin skills not shadowed"
  _shadows=$(_ec_skill_shadows)
  if [ -z "$_EC_PLUGIN_ROOT" ]; then
    warn "skill shadowing" "plugin root not found — not checked"
  elif [ -z "$_shadows" ]; then
    pass "no user- or project-level SKILL.md shadows a plugin skill"
  else
    while IFS='|' read -r _sn _sp; do
      fail "SKILL.md shadows plugin skill '$_sn'" "$_sp runs instead of the plugin's — run: bash $SCRIPT_DIR/skill-shadow.sh fix (user level; the SessionStart hook does this too)"
      failures=$((failures + 1))
    done <<<"$_shadows"
  fi

  # Shared scripts against the installed plugin version: never a failure.
  while IFS='|' read -r _ls_status _ls_value _ls_note; do
    case "${_ls_status:-}" in
    ok) pass "shared scripts in ~/.claude/skills/lib match the installed plugin ($_ls_value)" ;;
    warn) warn "shared scripts in ~/.claude/skills/lib ($_ls_value)" "$_ls_note" ;;
    esac
  done < <(_ec_lib_sync_rows)

  # Minimum versions between plugins: never a failure.
  while IFS='|' read -r _rq_status _rq_value _rq_found _rq_note; do
    case "${_rq_status:-}" in
    ok) pass "$_rq_value ($_rq_found)" ;;
    warn) warn "$_rq_value ($_rq_found)" "$_rq_note" ;;
    esac
  done < <(_ec_requires_rows)

  echo ""
  say "check" "token tracker hooks"

  # Check project-level settings first (preferred — scoped to this repo), then user-level
  HOOKS_FOUND=false
  HOOKS_LEVEL=""
  $_EC_PLUGIN_HOOKS && HOOKS_FOUND=true && HOOKS_LEVEL="plugin"
  for SETTINGS_FILE in "$PROJECT_DIR/.claude/settings.json" "$HOME/.claude/settings.json"; do
    $HOOKS_FOUND && break
    [ -f "$SETTINGS_FILE" ] || continue
    START_OK=false
    STOP_OK=false
    jq -es '.[] | .hooks.SubagentStart // [] | [.[].hooks[]? | select(.command | test("token-tracker-start"))] | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && START_OK=true
    jq -es '.[] | .hooks.SubagentStop // [] | [.[].hooks[]? | select(.command | test("token-tracker\\.sh"))] | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && STOP_OK=true
    if $START_OK && $STOP_OK; then
      HOOKS_FOUND=true
      HOOKS_LEVEL="$SETTINGS_FILE"
      break
    fi
  done

  if $HOOKS_FOUND; then
    if [ "$HOOKS_LEVEL" = "plugin" ]; then
      pass "SubagentStart → token-tracker-start.sh + SubagentStop → token-tracker.sh (registered by the plugin)"
    elif [[ "$HOOKS_LEVEL" == "$PROJECT_DIR/.claude/settings.json" ]]; then
      pass "SubagentStart → token-tracker-start.sh + SubagentStop → token-tracker.sh (project-level — scoped to this repo)"
    else
      warn "SubagentStart → token-tracker-start.sh + SubagentStop → token-tracker.sh (user-level — fires globally, consider moving to project .claude/settings.json)"
    fi
  else
    fail "token tracker hooks not wired" "add SubagentStart→token-tracker-start.sh + SubagentStop→token-tracker.sh to project .claude/settings.json"
    failures=$((failures + 1))
  fi

  echo ""
  say "check" "spawn permissions"

  # Check project-level settings first (preferred — scoped to this repo), then user-level
  PERMS_FOUND=false
  PERMS_LEVEL=""
  for SETTINGS_FILE in "$PROJECT_DIR/.claude/settings.json" "$HOME/.claude/settings.json"; do
    [ -f "$SETTINGS_FILE" ] || continue
    SPAWN_OK=false
    HB_OK=false
    LOGS_OK=false
    jq -es '.[] | .permissions.allow // [] | map(select(. | test("spawn-helper\\.sh"))) | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && SPAWN_OK=true
    jq -es '.[] | .permissions.allow // [] | map(select(. | test("heartbeat\\.sh"))) | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && HB_OK=true
    jq -es '.[] | .permissions.allow // [] | map(select(. | test("Write.*logs/\\*\\*"))) | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && LOGS_OK=true
    if $SPAWN_OK && $HB_OK && $LOGS_OK; then
      PERMS_FOUND=true
      PERMS_LEVEL="$SETTINGS_FILE"
      break
    fi
  done

  if $PERMS_FOUND; then
    if [[ "$PERMS_LEVEL" == "$PROJECT_DIR/.claude/settings.json" ]]; then
      pass "Bash(spawn-helper.sh) + Bash(heartbeat.sh) + Write(logs/**) (project-level)"
    else
      warn "Bash(spawn-helper.sh) + Bash(heartbeat.sh) + Write(logs/**) (user-level — consider moving to project .claude/settings.json)"
    fi
  else
    fail "spawn permissions not configured" "add Bash(spawn-helper.sh), Bash(heartbeat.sh), Write(logs/**) to project .claude/settings.json"
    failures=$((failures + 1))
  fi

  echo ""
  if [ "$failures" -eq 0 ]; then
    echo "${GREEN}${BOLD}All required values present.${RESET}"
    exit 0
  else
    echo "${RED}${BOLD}${failures} required value(s) missing. Fix above and re-run.${RESET}"
    error_exit 12 "env-check: required configuration missing"
  fi
fi

cd "$PROJECT_DIR"

issues=0
declare -a VAR_LINES
_var() { VAR_LINES+=("$1|$2|$3|$4|$5"); }

# Masks a secret to presence + last 4 chars (e.g. "****yw3D") so the report
# never carries a full credential into a transcript (same rule as
# fleet-controller's fleet-env-check.sh).
_mask() {
  local val="$1"
  if [ "${#val}" -le 4 ]; then
    printf '****'
  else
    printf '****%s' "${val: -4}"
  fi
}

# Returns "filepath:value" if varname found in env block of either settings.local.json.
# Checks project-local first, then global ~/.claude.
find_in_settings() {
  local varname="$1"
  local files=(
    "$PROJECT_DIR/.claude/settings.local.json"
    "$HOME/.claude/settings.local.json"
  )
  for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    local val=""
    if command -v jq &>/dev/null; then
      val=$(jq -r --arg k "$varname" '.env[$k] // empty' "$f" 2>/dev/null || true)
    else
      val=$(grep -oP "\"$varname\"\s*:\s*\"\K[^\"]+" "$f" 2>/dev/null | head -1 || true)
    fi
    [ -n "$val" ] && echo "${f}:${val}" && return 0
  done
  return 1
}

GIT_NAME="$(git config user.name 2>/dev/null || true)"
GIT_EMAIL="$(git config user.email 2>/dev/null || true)"

# ── API keys ────────────────────────────────────────────────────────────────

if [ -n "${LINEAR_API_KEY:-}" ]; then
  _var "LINEAR_API_KEY" "ok" "$(_mask "${LINEAR_API_KEY}")" "settings.local.json" ""
elif DOTENV_LINEAR_KEY=$(grep -oP '^LINEAR_API_KEY=\K.*' "$PROJECT_DIR/.env" 2>/dev/null || true) && [ -n "$DOTENV_LINEAR_KEY" ]; then
  _var "LINEAR_API_KEY" "auto" "(in .env)" ".env" "key found in project .env"
elif result=$(find_in_settings "LINEAR_API_KEY"); then
  _var "LINEAR_API_KEY" "warn" "(in ${result%%:*} — restart session)" "settings.local.json" "found in file but not loaded"
else
  _var "LINEAR_API_KEY" "missing" "" "settings.local.json" "Linear API key (Linear → Settings → API)"
  issues=$((issues + 1))
fi

# ── Linear board labels ─────────────────────────────────────────────────────
# The board driver projects needs-info/needs-adr/rejected/reviewed but never
# creates them; a missing one fails that event's projection permanently.
# Checked once the key is loaded; created only with --create-labels.
if [ -n "${LINEAR_API_KEY:-}" ] && [ "${ENV_CHECK_SKIP_LINEAR:-}" != "1" ] &&
  [ -f "$SCRIPT_DIR/linear-labels.sh" ]; then
  source "$SCRIPT_DIR/linear-labels.sh"
  _ll_rc=0
  _ll_team=$(linear_labels_resolve_team 2>/dev/null) || _ll_rc=$?
  if [ "$_ll_rc" -eq 4 ]; then
    _var "LINEAR_TEAM" "warn" "" "Linear" "teams query failed — check LINEAR_API_KEY; labels not checked"
  elif [ "$_ll_rc" -ne 0 ]; then
    _var "LINEAR_TEAM" "warn" "${LINEAR_TEAM_ID:-}" "settings.local.json" "team not resolved — set LINEAR_TEAM_ID (key, name or id); labels not checked"
  else
    _var "LINEAR_TEAM" "ok" "$_ll_team" "$([ -n "${LINEAR_TEAM_ID:-}" ] && echo settings.local.json || echo "Linear (only team)")" ""
    _ll_rc=0
    _ll_rows=$(linear_labels_status "$_ll_team") || _ll_rc=$?
    if [ "$_ll_rc" -ne 0 ]; then
      _var "LINEAR_LABELS" "warn" "" "Linear" "team label fetch failed; labels not checked"
    else
      _ll_made=false
      while IFS=$'\t' read -r _ll_name _ll_id; do
        [ -z "$_ll_name" ] && continue
        if [ -n "$_ll_id" ]; then
          _var "label:${_ll_name}" "ok" "$_ll_id" "Linear" ""
        elif $CREATE_LABELS && _ll_id=$(linear_labels_create "$_ll_team" "$_ll_name" 2>/dev/null); then
          _var "label:${_ll_name}" "ok" "$_ll_id" "Linear" "created by --create-labels"
          _ll_made=true
        elif $CREATE_LABELS; then
          _var "label:${_ll_name}" "missing" "" "Linear" "absent — --create-labels could not create it"
          issues=$((issues + 1))
        else
          _var "label:${_ll_name}" "missing" "" "Linear" "absent — board projection fails; re-run with --create-labels"
          issues=$((issues + 1))
        fi
      done <<<"$_ll_rows"
      $_ll_made && linear_labels_drop_driver_cache "$_ll_team"
    fi
  fi
fi

if [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ]; then
  _var "ANTHROPIC_AUTH_TOKEN" "ok" "$(_mask "${ANTHROPIC_AUTH_TOKEN}")" "settings.local.json" ""
elif result=$(find_in_settings "ANTHROPIC_AUTH_TOKEN"); then
  _var "ANTHROPIC_AUTH_TOKEN" "warn" "(in ${result%%:*} — restart session)" "settings.local.json" "found in file but not loaded"
else
  _var "ANTHROPIC_AUTH_TOKEN" "missing" "" "settings.local.json" "Anthropic API key"
  issues=$((issues + 1))
fi

if [ -n "${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]; then
  _var "GITHUB_PERSONAL_ACCESS_TOKEN" "ok" "$(_mask "${GITHUB_PERSONAL_ACCESS_TOKEN}")" "settings.local.json" ""
  if [ -z "${GH_TOKEN:-}" ]; then
    _var "GH_TOKEN" "auto" "(copy of GITHUB_PERSONAL_ACCESS_TOKEN)" "settings.local.json" "set same as GITHUB_PERSONAL_ACCESS_TOKEN"
  else
    _var "GH_TOKEN" "ok" "$(_mask "${GH_TOKEN}")" "settings.local.json" ""
  fi
elif result=$(find_in_settings "GITHUB_PERSONAL_ACCESS_TOKEN"); then
  _var "GITHUB_PERSONAL_ACCESS_TOKEN" "warn" "(in ${result%%:*} — restart session)" "settings.local.json" "found in file but not loaded"
  issues=$((issues + 1))
else
  _var "GITHUB_PERSONAL_ACCESS_TOKEN" "missing" "" "settings.local.json" "GitHub personal access token"
  issues=$((issues + 1))
  if [ -z "${GH_TOKEN:-}" ]; then
    _var "GH_TOKEN" "missing" "" "settings.local.json" "set same as GITHUB_PERSONAL_ACCESS_TOKEN"
    issues=$((issues + 1))
  fi
fi

# ── Optional env ────────────────────────────────────────────────────────────

if [ -n "${ANTHROPIC_BASE_URL:-}" ]; then
  _var "ANTHROPIC_BASE_URL" "ok" "${ANTHROPIC_BASE_URL}" "settings.local.json" ""
elif result=$(find_in_settings "ANTHROPIC_BASE_URL"); then
  _var "ANTHROPIC_BASE_URL" "warn" "(in ${result%%:*} — restart session)" "settings.local.json" "found in file but not loaded"
else
  _var "ANTHROPIC_BASE_URL" "warn" "" "settings.local.json" "override Anthropic API base URL"
fi

if [ -n "${ANTHROPIC_MODEL:-}" ]; then
  _var "ANTHROPIC_MODEL" "ok" "${ANTHROPIC_MODEL}" "settings.local.json" ""
elif result=$(find_in_settings "ANTHROPIC_MODEL"); then
  _var "ANTHROPIC_MODEL" "warn" "(in ${result%%:*} — restart session)" "settings.local.json" "found in file but not loaded"
else
  _var "ANTHROPIC_MODEL" "warn" "" "settings.local.json" "override default model"
fi

if [ -n "${GIT_AUTHOR_NAME:-}" ]; then
  _var "GIT_AUTHOR_NAME" "ok" "${GIT_AUTHOR_NAME}" "settings.local.json" ""
elif [ -n "$GIT_NAME" ]; then
  _var "GIT_AUTHOR_NAME" "auto" "$GIT_NAME" "settings.local.json" "from git config user.name"
else
  _var "GIT_AUTHOR_NAME" "warn" "" "settings.local.json" "run: git config user.name"
fi

if [ -n "${GIT_AUTHOR_EMAIL:-}" ]; then
  _var "GIT_AUTHOR_EMAIL" "ok" "${GIT_AUTHOR_EMAIL}" "settings.local.json" ""
elif [ -n "$GIT_EMAIL" ]; then
  _var "GIT_AUTHOR_EMAIL" "auto" "$GIT_EMAIL" "settings.local.json" "from git config user.email"
else
  _var "GIT_AUTHOR_EMAIL" "warn" "" "settings.local.json" "run: git config user.email"
fi

if [ -n "${TICKET_AUTONOMY:-}" ]; then
  _var "TICKET_AUTONOMY" "ok" "${TICKET_AUTONOMY}" "settings.local.json" ""
else
  DOTENV_VAL=$(grep -oP '^TICKET_AUTONOMY=\K.*' "$PROJECT_DIR/.env" 2>/dev/null || true)
  if [ -n "$DOTENV_VAL" ]; then
    _var "TICKET_AUTONOMY" "auto" "$DOTENV_VAL" "settings.local.json" "found in .env — copy to settings.local.json"
  elif result=$(find_in_settings "TICKET_AUTONOMY"); then
    _var "TICKET_AUTONOMY" "warn" "(in ${result%%:*} — restart session)" "settings.local.json" "found in file but not loaded"
  else
    _var "TICKET_AUTONOMY" "warn" "manual" "settings.local.json" "auto | semi-auto | manual (default)"
  fi
fi

if UAT_CLAUDE=$(resolve_uat_url "$PROJECT_DIR" 2>/dev/null); then
  _var "UAT_URL" "ok" "$UAT_CLAUDE" "CLAUDE.md" ""
else
  _var "UAT_URL" "missing" "" "CLAUDE.md" "UAT environment URL (e.g. https://uat.example.com)"
  issues=$((issues + 1))
fi

# ── CLAUDE.md fields ────────────────────────────────────────────────────────

if [ ! -f "$PROJECT_DIR/CLAUDE.md" ]; then
  _var "CLAUDE.md" "missing" "" "CLAUDE.md" "file not found at $PROJECT_DIR/CLAUDE.md"
  issues=$((issues + 1))
else
  if VAL=$(claude_md_field "$PROJECT_DIR/CLAUDE.md" REPOS_ROOT); then
    _var "REPOS_ROOT" "ok" "$VAL" "CLAUDE.md" ""
  else
    DERIVED="$(_derive_repos_root "$PROJECT_DIR")"
    if [ -n "$DERIVED" ]; then
      _var "REPOS_ROOT" "auto" "$DERIVED" "CLAUDE.md" "add REPOS_ROOT = $DERIVED to CLAUDE.md"
    else
      _var "REPOS_ROOT" "missing" "" "CLAUDE.md" "parent directory of all project repos"
    fi
    issues=$((issues + 1))
  fi

  # TICKETS_LAYOUT (issue #763): which tickets-root layout this is, and
  # whether it is a supported one. Informational, never an issue.
  IFS='|' read -r _tl_s _tl_v _tl_n < <(bash "$SCRIPT_DIR/ticket-dir.sh" layout "$PROJECT_DIR" --row) || true
  _var "TICKETS_LAYOUT" "${_tl_s:-warn}" "${_tl_v:-}" "$PROJECT_DIR" "${_tl_n:-}"

  # LOG_DIR_ANCHOR (state-root-anchor): informational, never an issue.
  _rr=$(_env_check_repos_root)
  if [ -n "$_rr" ]; then
    _af="${_rr%/}/.ticket-auto/log-dir"
    if _av=$(_tld_anchor_read "$_af"); then
      _var "LOG_DIR_ANCHOR" "ok" "$_av" "$_af" ""
    elif [ -e "$_af" ]; then
      _var "LOG_DIR_ANCHOR" "warn" "" "$_af" "first line is not an absolute path — fix it by hand"
    else
      _want=$(realpath -m -- "$PROJECT_DIR/logs")
      _reply=""
      if [ "${ENV_CHECK_INTERACTIVE:-}" = "1" ] || [ -t 0 ]; then
        printf 'Anchor the pipeline log dir at %s? [y/N] ' "$_want" >&2
        IFS= read -r _reply || true
      fi
      case "$_reply" in
      y | Y | yes | YES)
        if _av=$(REPOS_ROOT="$_rr" ticket_log_dir_anchor_write "$_want"); then
          _var "LOG_DIR_ANCHOR" "ok" "$_av" "$_af" ""
        else
          _var "LOG_DIR_ANCHOR" "warn" "" "$_af" "could not write the anchor"
        fi
        ;;
      *)
        _var "LOG_DIR_ANCHOR" "warn" "" "$_af" "not anchored — run env-check.sh --anchor-log-dir $_want, or one /ticket-auto from the project dir"
        ;;
      esac
    fi
  fi

  if [ -n "${LOCAL_URL:-}" ]; then
    _var "LOCAL_URL" "ok" "$LOCAL_URL" "settings.local.json" ""
  elif VAL=$(claude_md_field "$PROJECT_DIR/CLAUDE.md" LOCAL_URL) && [[ "$VAL" =~ ^https?:// ]]; then
    _var "LOCAL_URL" "ok" "$VAL" "CLAUDE.md" ""
  elif result=$(find_in_settings "LOCAL_URL"); then
    _var "LOCAL_URL" "warn" "(in ${result%%:*} — restart session)" "settings.local.json" "found in file but not loaded"
  else
    _var "LOCAL_URL" "missing" "" "settings.local.json or CLAUDE.md" "local dev server URL (e.g. http://localhost:3000)"
    issues=$((issues + 1))
  fi

  if grep -q 'BE_TEST_CMD' "$PROJECT_DIR/CLAUDE.md" 2>/dev/null; then
    _var "BE_TEST_CMD" "ok" "present" "CLAUDE.md" ""
  else
    _var "BE_TEST_CMD" "warn" "" "CLAUDE.md" "backend test command — ticket-implement skips BE tests if absent"
  fi

  if grep -q 'BE_TEST_RUNNER' "$PROJECT_DIR/CLAUDE.md" 2>/dev/null; then
    _var "BE_TEST_RUNNER" "ok" "present" "CLAUDE.md" "exact test runner path (e.g., ~/.pyenv/versions/3.13.12/bin/pytest)"
  else
    _var "BE_TEST_RUNNER" "info" "" "CLAUDE.md" "optional — falls back to BE_TEST_CMD when not set"
  fi

  if grep -q 'SLACK_CHANNEL' "$PROJECT_DIR/CLAUDE.md" 2>/dev/null; then
    _var "SLACK_CHANNEL" "ok" "present" "CLAUDE.md" ""
  else
    _var "SLACK_CHANNEL" "warn" "" "CLAUDE.md" "Slack channel — ticket-overseer prints to stdout only if absent"
  fi

  if grep -qi 'WIKI_ROOT\|wiki/' "$PROJECT_DIR/CLAUDE.md" 2>/dev/null; then
    _var "WIKI_ROOT" "ok" "present" "CLAUDE.md" ""
  else
    _var "WIKI_ROOT" "warn" "" "CLAUDE.md" "wiki directory path — appraise skips wiki bootstrapping if absent"
  fi
fi

# The settings rows below read with the real REPOS_ROOT (workspace-claude-md).
_ec_root=$(_ec_settings_root)

# ── Fast-path confidence threshold ──────────────────────────────────────────
# Printed only when FAST_PATH_CONFIDENCE_THRESHOLD is set (environment, else
# CLAUDE.md): warn when it lowers the bar or is invalid, never an issue
# (lib/fast-path-threshold.sh, #774).
if [ -f "$SCRIPT_DIR/fast-path-threshold.sh" ]; then
  source "$SCRIPT_DIR/fast-path-threshold.sh"
  while IFS='|' read -r _fp_name _fp_status _fp_value _fp_loc _fp_note; do
    [ -z "$_fp_name" ] || _var "$_fp_name" "$_fp_status" "$_fp_value" "$_fp_loc" "$_fp_note"
  done < <(fast_path_threshold_env_check_row "$_ec_root" 2>/dev/null || true)
fi

# ── PR review fix threshold ─────────────────────────────────────────────────
# Printed only when PR_REVIEW_FIX_SEVERITY is set (environment, else
# CLAUDE.md): warn when it is invalid, info otherwise, never an issue
# (lib/pr-review-severity.sh, review-finding-rule).
if [ -f "$SCRIPT_DIR/pr-review-severity.sh" ]; then
  source "$SCRIPT_DIR/pr-review-severity.sh"
  while IFS='|' read -r _ps_name _ps_status _ps_value _ps_loc _ps_note; do
    [ -z "$_ps_name" ] || _var "$_ps_name" "$_ps_status" "$_ps_value" "$_ps_loc" "$_ps_note"
  done < <(pr_review_severity_env_check_row "$_ec_root" 2>/dev/null || true)
fi

# ── Design sources ──────────────────────────────────────────────────────────
# Printed only when DESIGN_ROOT is set (environment, else CLAUDE.md, #858).
if [ -f "$SCRIPT_DIR/design-ref.sh" ]; then
  _dr=$(source "$SCRIPT_DIR/design-ref.sh" && design_ref_root "$_ec_root" 2>/dev/null) || _dr=""
  if [ -n "$_dr" ] && [ -d "$_dr" ]; then
    _var "DESIGN_ROOT" "ok" "$_dr" "env/CLAUDE.md" "UI tickets need a ## Design reference (DESIGN_REF_MISSING blocks)"
  elif [ -n "$_dr" ]; then
    _var "DESIGN_ROOT" "warn" "$_dr" "env/CLAUDE.md" "not a directory — design files will not be found"
  fi
fi

# ── Settings split ──────────────────────────────────────────────────────────
# CLAUDE_MD_SPLIT: this project's CLAUDE.md declares a setting a run takes
# with another value, or does not read (workspace-claude-md). warn only:
# never added to $issues.
while IFS='|' read -r _sp_name _sp_status _sp_key _sp_file _sp_note; do
  [ -z "$_sp_name" ] || _var "$_sp_name" "$_sp_status" "$_sp_key" "$_sp_file" "$_sp_note"
done < <(_ec_split_rows "$PROJECT_DIR/CLAUDE.md" "$_ec_root" 2>/dev/null || true)

# ── Workspace CLAUDE.md ─────────────────────────────────────────────────────
# WORKSPACE_CLAUDE_MD: printed only when the wiki has core/workspace.json
# (workspace-claude-md). ok or warn, never an issue.
while IFS='|' read -r _wc_name _wc_status _wc_state _wc_loc _wc_note; do
  [ -z "$_wc_name" ] || _var "$_wc_name" "$_wc_status" "$_wc_state" "$_wc_loc" "$_wc_note"
done < <(_ec_workspace_row "$PROJECT_DIR" 2>/dev/null || true)

# ── Recording ───────────────────────────────────────────────────────────────
# Printed only when RECORD_ALLOWED is set; every row is ok or warn, never an
# issue (lib/record-env-check.sh).
if [ -f "$SCRIPT_DIR/record-env-check.sh" ]; then
  source "$SCRIPT_DIR/record-env-check.sh"
  while IFS='|' read -r _rc_name _rc_status _rc_value _rc_loc _rc_note; do
    [ -n "$_rc_name" ] && _var "$_rc_name" "$_rc_status" "$_rc_value" "$_rc_loc" "$_rc_note"
  done < <(record_env_check_rows "$_ec_root" 2>/dev/null || true)
fi

# ── Run readiness ───────────────────────────────────────────────────────────
# env-start.sh, Playwright MCP server and browser, GitNexus index, prescan
# docs (#772). Every row is ok, warn or info, never an issue
# (lib/readiness-env-check.sh).
if [ -f "$SCRIPT_DIR/readiness-env-check.sh" ]; then
  source "$SCRIPT_DIR/readiness-env-check.sh"
  while IFS='|' read -r _rd_name _rd_status _rd_value _rd_loc _rd_note; do
    [ -n "$_rd_name" ] && _var "$_rd_name" "$_rd_status" "$_rd_value" "$_rd_loc" "$_rd_note"
  done < <(readiness_env_check_rows "$PROJECT_DIR" 2>/dev/null || true)
fi

# ── Skill shadowing ─────────────────────────────────────────────────────────
# A user- or project-level SKILL.md named like a plugin skill runs instead of
# the plugin's, silently (lib/skill-shadow.sh).

if [ -z "$_EC_PLUGIN_ROOT" ]; then
  _var "SKILL_SHADOW" "warn" "" "~/.claude/skills" "plugin root not found — not checked"
else
  _shadows=$(_ec_skill_shadows)
  if [ -z "$_shadows" ]; then
    _var "SKILL_SHADOW" "ok" "none" "~/.claude/skills" ""
  else
    while IFS='|' read -r _sn _sp; do
      _var "SKILL_SHADOW:${_sn}" "missing" "$_sp" "$(dirname "$(dirname "$_sp")")" "shadows the plugin skill — run: bash $SCRIPT_DIR/skill-shadow.sh fix (user level; the SessionStart hook does this too)"
      issues=$((issues + 1))
    done <<<"$_shadows"
  fi
fi

# ── Shared scripts ──────────────────────────────────────────────────────────
# One LIB_SYNC row per installed plugin. Never an issue: the next entry point
# re-syncs by itself.
while IFS='|' read -r _ls_status _ls_value _ls_note; do
  if [ -n "${_ls_status:-}" ]; then
    _var "LIB_SYNC" "$_ls_status" "$_ls_value" "~/.claude/skills/lib" "$_ls_note"
  fi
done < <(_ec_lib_sync_rows)

# One PLUGIN_REQUIRES row per minimum version a plugin's requires.tsv names.
# Never an issue: an update changes two plugins seconds apart.
while IFS='|' read -r _rq_status _rq_value _rq_found _rq_note; do
  if [ -n "${_rq_status:-}" ]; then
    _var "PLUGIN_REQUIRES" "$_rq_status" "$_rq_value" "$_rq_found" "$_rq_note"
  fi
done < <(_ec_requires_rows)

# ── Hooks ───────────────────────────────────────────────────────────────────

START_OK=false
STOP_OK=false
HOOKS_LEVEL=""
if $_EC_PLUGIN_HOOKS; then
  START_OK=true
  STOP_OK=true
  HOOKS_LEVEL="plugin"
fi
for SETTINGS_FILE in "$PROJECT_DIR/.claude/settings.json" "$HOME/.claude/settings.json"; do
  [ "$HOOKS_LEVEL" = "plugin" ] && break
  [ -f "$SETTINGS_FILE" ] || continue
  jq -es '.[] | .hooks.SubagentStart // [] | [.[].hooks[]? | select(.command | test("token-tracker-start"))] | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && START_OK=true
  jq -es '.[] | .hooks.SubagentStop // [] | [.[].hooks[]? | select(.command | test("token-tracker\\.sh"))] | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && STOP_OK=true
  if $START_OK && $STOP_OK; then
    HOOKS_LEVEL="$SETTINGS_FILE"
    break
  fi
done

if $START_OK && $STOP_OK; then
  if [ "$HOOKS_LEVEL" = "plugin" ]; then
    _var "HOOKS_CONFIGURED" "ok" "SubagentStart + SubagentStop" "plugin.json" "registered by the plugin"
  elif [[ "$HOOKS_LEVEL" == "$PROJECT_DIR/.claude/settings.json" ]]; then
    _var "HOOKS_CONFIGURED" "ok" "SubagentStart + SubagentStop" "project .claude/settings.json" "token tracker hooks scoped to this repo"
  else
    _var "HOOKS_CONFIGURED" "warn" "SubagentStart + SubagentStop" "~/.claude/settings.json" "hooks fire globally — consider moving to project .claude/settings.json"
  fi
elif $START_OK && ! $STOP_OK; then
  _var "HOOKS_CONFIGURED" "warn" "SubagentStart only" "settings.json" "missing SubagentStop → token-tracker.sh"
  issues=$((issues + 1))
elif ! $START_OK && $STOP_OK; then
  _var "HOOKS_CONFIGURED" "warn" "SubagentStop only" "settings.json" "missing SubagentStart → token-tracker-start.sh"
  issues=$((issues + 1))
else
  _var "HOOKS_CONFIGURED" "missing" "" "project .claude/settings.json" "add SubagentStart→token-tracker-start.sh + SubagentStop→token-tracker.sh"
  issues=$((issues + 1))
fi

# ── Spawn permissions ────────────────────────────────────────────────────────

SPAWN_OK=false
HB_OK=false
LOGS_OK=false
PERMS_LEVEL=""
for SETTINGS_FILE in "$PROJECT_DIR/.claude/settings.json" "$HOME/.claude/settings.json"; do
  [ -f "$SETTINGS_FILE" ] || continue
  jq -es '.[] | .permissions.allow // [] | map(select(. | test("spawn-helper\\.sh"))) | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && SPAWN_OK=true
  jq -es '.[] | .permissions.allow // [] | map(select(. | test("heartbeat\\.sh"))) | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && HB_OK=true
  jq -es '.[] | .permissions.allow // [] | map(select(. | test("Write.*logs/\\*\\*"))) | length > 0' "$SETTINGS_FILE" >/dev/null 2>&1 && LOGS_OK=true
  if $SPAWN_OK && $HB_OK && $LOGS_OK; then
    PERMS_LEVEL="$SETTINGS_FILE"
    break
  fi
done

if $SPAWN_OK && $HB_OK && $LOGS_OK; then
  if [[ "$PERMS_LEVEL" == "$PROJECT_DIR/.claude/settings.json" ]]; then
    _var "SPAWN_PERMISSIONS" "ok" "spawn-helper + heartbeat + logs/**" "project .claude/settings.json" ""
  else
    _var "SPAWN_PERMISSIONS" "warn" "spawn-helper + heartbeat + logs/**" "~/.claude/settings.json" "permissions fire globally — consider moving to project .claude/settings.json"
  fi
else
  _var "SPAWN_PERMISSIONS" "missing" "" "project .claude/settings.json" "add Bash(spawn-helper.sh), Bash(heartbeat.sh), Write(logs/**)"
  issues=$((issues + 1))
fi

# ── Emit ────────────────────────────────────────────────────────────────────

emit_vars() {
  echo "---BEGIN_VARS---"
  printf 'NAME|STATUS|VALUE|LOCATION|NOTE\n'
  for line in "${VAR_LINES[@]}"; do echo "$line"; done
  echo "ROWCOUNT=${#VAR_LINES[@]}"
  echo "---END_VARS---"
}

show_table() {
  printf '%-35s %-8s %-45s %-22s %s\n' "NAME" "STATUS" "VALUE" "LOCATION" "NOTE"
  printf '%-35s %-8s %-45s %-22s %s\n' "----" "------" "-----" "--------" "----"
  for line in "${VAR_LINES[@]}"; do
    IFS='|' read -r name status value location note <<<"$line"
    [ -z "$value" ] && value="-"
    printf '%-35s %-8s %-45s %-22s %s\n' "$name" "$status" "$value" "$location" "$note"
  done
}

if [ -n "${SUMMARY_FILE:-}" ]; then
  emit_vars >"$SUMMARY_FILE"
  echo "Summary written to ${SUMMARY_FILE}"
  [ -n "${SHOW:-}" ] && show_table
else
  emit_vars
  [ -n "${SHOW:-}" ] && echo "" && show_table
fi

exit $issues
