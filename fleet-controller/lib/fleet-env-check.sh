#!/usr/bin/env bash
# fleet-env-check — validates env vars, CLAUDE.md fields, and CLI tools required
# by fleet-controller (fleetd + fleet-detect/dispatch/intervene/feedback).
#
# Deliberately smaller than ticket-auto-pipeline/lib/env-check.sh — fleetd and
# the fleet scripts use no model, so hooks/spawn-permission/UAT_URL/LOCAL_URL
# checks (ticket-auto concerns) do not apply here. The one skill that starts
# Claude agents, ticket-batch-verify, runs the pipeline's ticket-verify: what
# it needs is checked by the pipeline's own /ticket-env-check.
#
# Output: pipe-delimited rows between ---BEGIN_VARS--- / ---END_VARS---
# Format: NAME|STATUS|VALUE|LOCATION|NOTE
#   STATUS  ok=present  missing=required+absent  auto=derivable  warn=optional+absent  info=fyi
#           fail=present but wrong (LOG_DIR_ANCHOR log-dir-anchor-mismatch)
#
# Usage: fleet-env-check.sh [PROJECT_DIR] [--summary-file PATH] [--show] [--log-dir PATH]
#   --summary-file PATH   Write delimited block to PATH; print only "Written to PATH"
#   --show                Also print a human-readable table to stdout
#   --log-dir PATH        fleetd's own per-ticket log dir, compared with the
#                         log-dir anchor (default: FLEET_ENV_CHECK_LOG_DIR, which
#                         fleetd sets for its boot gate, else FLEET_PIPELINE_LOG_DIR,
#                         else FLEET_STATE_DIR; none of them -> not compared)
# -u (nounset) intentionally omitted — see ticket-auto-pipeline/lib/env-check.sh
# for the harness shell-snapshot rationale.
set -eo pipefail

_FEC_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || _FEC_SELF_DIR=""
# Shared scripts freshness (lib/lib-sync-check.sh): a plugin updated inside a
# running session fires no SessionStart, so this entry point brings
# ~/.claude/skills to the installed version itself. Acts only for an installed
# copy (under ~/.claude/skills or the plugin cache); a checkout does nothing.
# After a sync this file may have been rewritten under bash, so it runs itself
# again once (LIB_SYNC_REEXEC stops a second time). One `if`, which bash reads
# in full before it runs any of it. Fail-open; TICKET_LIB_SYNC_CHECK=off.
if [ -z "${LIB_SYNC_REEXEC:-}" ]; then
  _ls_f="$_FEC_SELF_DIR/lib-sync-check.sh"
  if [ -f "$_ls_f" ]; then
    # shellcheck source=/dev/null
    source "$_ls_f" 2>/dev/null || true
  fi
  if declare -f lib_sync_entry >/dev/null 2>&1 && lib_sync_entry "${BASH_SOURCE[0]}"; then
    export LIB_SYNC_REEXEC=1
    exec bash "$0" "$@"
  fi
fi

SUMMARY_FILE=""
SHOW=""
PROJECT_DIR=""
_EXPECTING_SUMMARY_PATH=false
_EXPECTING_LOG_DIR=false
LOG_DIR_ARG=""
for arg in "${@}"; do
  if $_EXPECTING_LOG_DIR; then
    if [[ "$arg" == --* ]]; then
      echo "fleet-env-check: --log-dir requires a path argument (got flag: $arg)" >&2
      exit 12
    fi
    LOG_DIR_ARG="$arg"
    _EXPECTING_LOG_DIR=false
    continue
  fi
  if $_EXPECTING_SUMMARY_PATH; then
    if [[ "$arg" == --* ]]; then
      echo "fleet-env-check: --summary-file requires a path argument (got flag: $arg)" >&2
      exit 12
    fi
    SUMMARY_FILE="$arg"
    _EXPECTING_SUMMARY_PATH=false
    continue
  fi
  case "$arg" in
  --summary-file) _EXPECTING_SUMMARY_PATH=true ;;
  --summary-file=*) SUMMARY_FILE="${arg#*=}" ;;
  --show) SHOW="1" ;;
  --log-dir) _EXPECTING_LOG_DIR=true ;;
  --log-dir=*) LOG_DIR_ARG="${arg#*=}" ;;
  *)
    if [ -z "$PROJECT_DIR" ]; then
      PROJECT_DIR="$arg"
    else
      echo "fleet-env-check: unexpected argument: $arg" >&2
      exit 12
    fi
    ;;
  esac
done

if $_EXPECTING_SUMMARY_PATH; then
  echo "fleet-env-check: --summary-file requires a path argument" >&2
  exit 12
fi
if $_EXPECTING_LOG_DIR; then
  echo "fleet-env-check: --log-dir requires a path argument" >&2
  exit 12
fi
PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"
[ -f "$PROJECT_DIR" ] && PROJECT_DIR="$(dirname "$PROJECT_DIR")"
cd "$PROJECT_DIR"

issues=0
declare -a VAR_LINES
_var() { VAR_LINES+=("$1|$2|$3|$4|$5"); }

# Walk ancestors from start_dir; emit the first dir with ≥2 child repos on stdout.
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

# Masks a secret value to presence + last 4 chars (e.g. "****yw3D") so a
# terminal/CI transcript never carries the full credential.
_mask() {
  local val="$1"
  local len=${#val}
  if [ "$len" -le 4 ]; then
    printf '****'
  else
    printf '****%s' "${val: -4}"
  fi
}

# Returns "filepath:value" if varname found in env block of either settings.local.json.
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

# ── API keys ────────────────────────────────────────────────────────────────

if [ -n "${LINEAR_API_KEY:-}" ]; then
  _var "LINEAR_API_KEY" "ok" "$(_mask "${LINEAR_API_KEY}")" "settings.local.json" "used by fleet-detect.sh + fleet-dispatch.sh"
elif DOTENV_LINEAR_KEY=$(grep -oP '^LINEAR_API_KEY=\K.*' "$PROJECT_DIR/.env" 2>/dev/null || true) && [ -n "$DOTENV_LINEAR_KEY" ]; then
  _var "LINEAR_API_KEY" "auto" "(in .env)" ".env" "key found in project .env"
elif result=$(find_in_settings "LINEAR_API_KEY"); then
  _var "LINEAR_API_KEY" "warn" "(in ${result%%:*} — restart session)" "settings.local.json" "found in file but not loaded"
  issues=$((issues + 1))
else
  _var "LINEAR_API_KEY" "missing" "" "settings.local.json" "required — Linear → Settings → API"
  issues=$((issues + 1))
fi

# GITHUB_PERSONAL_ACCESS_TOKEN / GH_TOKEN — only required when FLEET_EPIC_AUTO_PR=true
# (epic_branch_open_pr shells out to `gh pr create`); otherwise fleet-controller
# never touches GitHub.
_epic_auto_pr="${FLEET_EPIC_AUTO_PR:-false}"
if [ -n "${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]; then
  _var "GITHUB_PERSONAL_ACCESS_TOKEN" "ok" "$(_mask "${GITHUB_PERSONAL_ACCESS_TOKEN}")" "settings.local.json" ""
  if [ -z "${GH_TOKEN:-}" ]; then
    _var "GH_TOKEN" "auto" "(copy of GITHUB_PERSONAL_ACCESS_TOKEN)" "settings.local.json" "set same as GITHUB_PERSONAL_ACCESS_TOKEN"
  else
    _var "GH_TOKEN" "ok" "$(_mask "${GH_TOKEN}")" "settings.local.json" ""
  fi
elif [ "$_epic_auto_pr" = "true" ]; then
  _var "GITHUB_PERSONAL_ACCESS_TOKEN" "missing" "" "settings.local.json" "FLEET_EPIC_AUTO_PR=true — required for epic_branch_open_pr"
  issues=$((issues + 1))
else
  _var "GITHUB_PERSONAL_ACCESS_TOKEN" "warn" "" "settings.local.json" "only needed when FLEET_EPIC_AUTO_PR=true"
fi

# SLACK_BOT_TOKEN — optional. Powers fleet-notify.sh's chat.postMessage calls
# (worker-reap-recovery task 7). Without it, and without SLACK_CHANNEL,
# fleet_slack_post degrades to a log-only line — never a hard failure.
if [ -n "${SLACK_BOT_TOKEN:-}" ]; then
  _var "SLACK_BOT_TOKEN" "ok" "$(_mask "${SLACK_BOT_TOKEN}")" "settings.local.json" "used by fleet-notify.sh"
else
  _var "SLACK_BOT_TOKEN" "warn" "" "settings.local.json" "optional — worker-exit/dead-letter Slack alerts degrade to log-only without it"
fi

# ── CLAUDE.md fields ────────────────────────────────────────────────────────

if [ ! -f "$PROJECT_DIR/CLAUDE.md" ]; then
  _var "CLAUDE.md" "missing" "" "CLAUDE.md" "file not found at $PROJECT_DIR/CLAUDE.md"
  issues=$((issues + 1))
else
  if grep -qE '^`?REPOS_ROOT`?\s*[=:]\s*.' "$PROJECT_DIR/CLAUDE.md" 2>/dev/null; then
    VAL=$(grep -oP '^`?REPOS_ROOT`?\s*[=:]\s*`?\K[^`\s]+' "$PROJECT_DIR/CLAUDE.md" | head -1 | tr -d ' ' || true)
    _CLAUDE_MD_REPOS_ROOT="$VAL"
    _var "REPOS_ROOT" "ok" "$VAL" "CLAUDE.md" "used by fleet-dispatch.sh + fleet-feedback.sh"
  else
    DERIVED="$(_derive_repos_root "$PROJECT_DIR")"
    if [ -n "$DERIVED" ]; then
      _var "REPOS_ROOT" "auto" "$DERIVED" "CLAUDE.md" "add REPOS_ROOT = $DERIVED to CLAUDE.md"
    else
      _var "REPOS_ROOT" "missing" "" "CLAUDE.md" "parent directory of all project repos"
      issues=$((issues + 1))
    fi
  fi
fi

# ── Log-dir anchor (state-root-anchor) ──────────────────────────────────────
# $REPOS_ROOT/.ticket-auto/log-dir records the one per-ticket log dir every
# process resolves (ticket-auto-pipeline/lib/log-dir.sh). The router preamble
# anchors its $PWD/logs; fleetd anchors its own log dir at boot when absent.
# When the anchor exists and names another dir than fleetd's own, fleetd and
# the router write two state roots: FAIL log-dir-anchor-mismatch, which fails
# fleetd's startup gate. Absent (or fleetd's dir unknown here) is not an issue.

_abs_real() {
  realpath -m -- "$1" 2>/dev/null || printf '%s\n' "$1"
}

_ld_repos_root="${REPOS_ROOT:-${_CLAUDE_MD_REPOS_ROOT:-}}"
_ld_own="" _ld_own_src=""
if [ -n "$LOG_DIR_ARG" ]; then
  _ld_own="$LOG_DIR_ARG" _ld_own_src="--log-dir"
elif [ -n "${FLEET_ENV_CHECK_LOG_DIR:-}" ]; then
  _ld_own="$FLEET_ENV_CHECK_LOG_DIR" _ld_own_src="fleetd"
elif [ -n "${FLEET_PIPELINE_LOG_DIR:-}" ]; then
  _ld_own="$FLEET_PIPELINE_LOG_DIR" _ld_own_src="FLEET_PIPELINE_LOG_DIR"
elif [ -n "${FLEET_STATE_DIR:-}" ]; then
  _ld_own="$FLEET_STATE_DIR" _ld_own_src="FLEET_STATE_DIR"
fi

if [ -z "$_ld_repos_root" ]; then
  _var "LOG_DIR_ANCHOR" "info" "" "REPOS_ROOT/.ticket-auto/log-dir" "REPOS_ROOT unknown — anchor not checked"
else
  _ld_file="${_ld_repos_root%/}/.ticket-auto/log-dir"
  _ld_anchor=""
  if [ -f "$_ld_file" ]; then
    IFS= read -r _ld_anchor <"$_ld_file" || true
  fi
  if [ ! -f "$_ld_file" ]; then
    _var "LOG_DIR_ANCHOR" "info" "(none)" "$_ld_file" "absent — the router preamble or fleetd writes it on first start"
  elif [[ "$_ld_anchor" != /* ]]; then
    _var "LOG_DIR_ANCHOR" "warn" "$_ld_anchor" "$_ld_file" "not an absolute path — ignored by every resolver; fix it by hand (state-root-doctor.sh)"
  elif [ -z "$_ld_own" ]; then
    _var "LOG_DIR_ANCHOR" "info" "$_ld_anchor" "$_ld_file" "fleetd log dir unknown here (set --log-dir); fleetd compares it at boot"
  elif [ "$(_abs_real "$_ld_anchor")" = "$(_abs_real "$_ld_own")" ]; then
    _var "LOG_DIR_ANCHOR" "ok" "$_ld_anchor" "$_ld_file" "matches fleetd log dir (${_ld_own_src})"
  else
    _var "LOG_DIR_ANCHOR" "fail" "$_ld_anchor" "$_ld_file" "FAIL log-dir-anchor-mismatch: fleetd log dir is $(_abs_real "$_ld_own") (${_ld_own_src}); run fleetd so its log dir is the anchored one, or stop the fleet and fix the anchor (state-root-doctor.sh)"
    issues=$((issues + 1))
  fi
fi

# ── Control state directory (FLEET_CONTROL_STATE_DIR, control-state-split) ───
# Unset: one `info` row, nothing checked, today's layout. Set: every reason
# fleetd would refuse to start on (fleetd/control_state.py `refusals`) is a
# `fail` row and an issue here too, so the check and the daemon cannot
# disagree. A row shows the code and the setting's name, never a value. This
# is a layout, not a protection: fleetd and its workers are one Linux user.
_cs_py=""
if [ -n "$_FEC_SELF_DIR" ] && [ -f "$_FEC_SELF_DIR/../fleetd/control_state.py" ]; then
  _cs_py="$_FEC_SELF_DIR/../fleetd/control_state.py"
fi
if [ -z "${FLEET_CONTROL_STATE_DIR:-}" ]; then
  if [ -n "${FLEET_WORKER_EXCHANGE_DIR:-}" ]; then
    _var "CONTROL_STATE" "warn" "unset" "env" "FLEET_WORKER_EXCHANGE_DIR is set without FLEET_CONTROL_STATE_DIR — it is not read; set both or neither"
  else
    _var "CONTROL_STATE" "info" "unset" "env" "control files are in the state directory (set FLEET_CONTROL_STATE_DIR, FLEET_WORKER_EXCHANGE_DIR and an absolute FLEET_PIPELINE_LOG_DIR together to separate them)"
  fi
elif [ -z "$_cs_py" ] || ! command -v python3 &>/dev/null; then
  _var "CONTROL_STATE" "warn" "set" "env" "the check did not run (fleetd/control_state.py or python3 not found); fleetd checks the setting itself at start"
else
  _cs_out=$(python3 "$_cs_py" refusals --project-dir "$PROJECT_DIR" 2>/dev/null) || true
  if [ -z "$_cs_out" ]; then
    _var "CONTROL_STATE" "ok" "set" "env" "control directory, exchange directory and log dir are usable; a layout, not a protection (one Linux user)"
  else
    while IFS=$'\t' read -r _cs_code _cs_setting _cs_msg; do
      [ -n "$_cs_code" ] || continue
      # The notifier (fleet-notify.sh) has no fallback directory for a
      # control setting it cannot use: it sends nothing. Say so in the row.
      _cs_tail="fleetd refuses to start"
      [ "$_cs_code" = "CONTROL_DIR_NOT_ABSOLUTE" ] && _cs_tail="fleetd refuses to start and the notifier sends nothing"
      _var "CONTROL_STATE" "fail" "$_cs_code" "$_cs_setting" "FAIL control-state: $_cs_msg — $_cs_tail"
      issues=$((issues + 1))
    done <<<"$_cs_out"
  fi
fi

# ── fleetd's listener (FLEETD_LISTEN, two-user-split P8) ────────────────────
# Unset: no row, fleetd listens on TCP as before. Set: the value is judged by
# the same helper every caller uses (fleetd-http.sh `fleetd_http_target`); a
# value fleetd would refuse to start on is a `fail` row and an issue.
if [ -n "${FLEETD_LISTEN:-}" ]; then
  if [ -n "$_FEC_SELF_DIR" ] && [ -f "$_FEC_SELF_DIR/fleetd-http.sh" ]; then
    source "$_FEC_SELF_DIR/fleetd-http.sh"
  fi
  if ! declare -F fleetd_http_target >/dev/null 2>&1; then
    _var "FLEETD_LISTEN" "warn" "set" "env" "the check did not run (fleetd-http.sh not found); fleetd checks the setting itself at start"
  elif _fl_target=$(fleetd_http_target 2>/dev/null); then
    case "$_fl_target" in
    unix*) _var "FLEETD_LISTEN" "ok" "unix" "env" "fleetd's HTTP API is on a Unix socket and answers only its own user; callers use fleetd-http.sh" ;;
    *) _var "FLEETD_LISTEN" "ok" "tcp" "env" "fleetd's HTTP API is on TCP (FLEETD_BIND, FLEETD_PORT)" ;;
    esac
  else
    _var "FLEETD_LISTEN" "fail" "invalid" "env" "FAIL fleetd-listen: the value must be 'tcp' or 'unix:<absolute path of at most 107 bytes>' — fleetd refuses to start"
    issues=$((issues + 1))
  fi
fi

# ── Control-recorded facts (FLEET_CONTROL_FACTS, control-recorded-facts) ────
# Off (the default): one `info` row, nothing read. On: every reason fleetd
# would refuse to start on (fleetd/control_facts_flag.py `refusals`: phase
# dispatch off, a pipeline below the flag's own minimum in
# requires-flags.tsv or no such minimum, a stale script root; not fleetd's
# own command line, which only fleetd's start can check) is a `fail`
# row and an issue, and the home copy of lib/control-facts.sh is compared
# with the pipeline's (CONTROL_FACTS_HOME_LIB: `warn` when it differs or is
# missing, never an issue; the shared-scripts sync repairs it). Not a
# security boundary: fleetd and its workers are one Linux user.
_cf_py=""
if [ -n "$_FEC_SELF_DIR" ] && [ -f "$_FEC_SELF_DIR/../fleetd/control_facts_flag.py" ]; then
  _cf_py="$_FEC_SELF_DIR/../fleetd/control_facts_flag.py"
fi
if [ "${FLEET_CONTROL_FACTS:-false}" != "true" ]; then
  _var "CONTROL_FACTS" "info" "off" "env" "fleetd records no control facts (FLEET_CONTROL_FACTS=true turns it on; observe only in this version)"
elif [ -z "$_cf_py" ] || ! command -v python3 &>/dev/null; then
  _var "CONTROL_FACTS" "warn" "on" "env" "the check did not run (fleetd/control_facts_flag.py or python3 not found); fleetd checks the flag itself at start"
else
  _cf_rc=0
  _cf_out=$(python3 "$_cf_py" refusals 2>/dev/null) || _cf_rc=$?
  if [ -z "$_cf_out" ] && [ "$_cf_rc" -ne 0 ]; then
    _var "CONTROL_FACTS" "warn" "on" "env" "the check did not run (exit $_cf_rc with no answer); fleetd checks the flag itself at start"
  elif [ -z "$_cf_out" ]; then
    _var "CONTROL_FACTS" "ok" "on" "env" "phase dispatch on, pipeline at or above the flag's minimum (requires-flags.tsv); not a security boundary (one Linux user)"
  else
    while IFS=$'\t' read -r _cf_code _cf_setting _cf_msg; do
      [ -n "$_cf_code" ] || continue
      _var "CONTROL_FACTS" "fail" "$_cf_code" "$_cf_setting" "FAIL control-facts: $_cf_msg — fleetd refuses to start"
      issues=$((issues + 1))
    done <<<"$_cf_out"
  fi
  _cf_home=$(python3 "$_cf_py" home-lib 2>/dev/null) || _cf_home=""
  _cf_state="${_cf_home%%$'\t'*}"
  _cf_detail="${_cf_home#*$'\t'}"
  case "$_cf_state" in
  ok) _var "CONTROL_FACTS_HOME_LIB" "ok" "ok" "home-copy" "the home copy of lib/control-facts.sh is the pipeline's" ;;
  not-shipped) _var "CONTROL_FACTS_HOME_LIB" "info" "not-shipped" "home-copy" "$_cf_detail" ;;
  missing | different) _var "CONTROL_FACTS_HOME_LIB" "warn" "$_cf_state" "home-copy" "$_cf_detail" ;;
  *) _var "CONTROL_FACTS_HOME_LIB" "warn" "unknown" "home-copy" "${_cf_detail:-the check did not run}" ;;
  esac
  # Where a person's approve.sh finds fleetd's control directory (slice 3,
  # design D5): `warn` when a shell that holds only REPOS_ROOT finds another
  # one (a service unit sets FLEET_STATE_DIR or FLEET_CONTROL_STATE_DIR).
  # Never an issue: the approval itself is unchanged.
  _cf_lp=$(python3 "$_cf_py" ledger-path 2>/dev/null) || _cf_lp=""
  _cf_lp_state="${_cf_lp%%$'\t'*}"
  _cf_lp_detail="${_cf_lp#*$'\t'}"
  case "$_cf_lp_state" in
  ok) _var "CONTROL_FACTS_LEDGER_PATH" "ok" "ok" "env" "$_cf_lp_detail" ;;
  *) _var "CONTROL_FACTS_LEDGER_PATH" "warn" "${_cf_lp_state:-unknown}" "env" "${_cf_lp_detail:-the check did not run}" ;;
  esac
fi

# ── Script root (FLEET_SCRIPT_ROOT, control-trust-audit) ─────────────────────
# Unset: one `info` row, nothing changes. Set, usable and complete: an `ok`
# row, or a `warn` row when a worker could change the folder by its layout
# (fleetd/script_root.py `trust_warning`; fleetd prints the same line at start
# and goes on). Set and not usable, or a pipeline file control reads is not in
# the folder: the reason fleetd would refuse to start on (fleetd/helper.py
# `script_root_refusal`, fleetd/script_root.py `incomplete_refusal`) is a
# `fail` row here too. A row shows the code and the setting's name, never a
# value. A layout step, not a protection: fleetd and its workers are one Linux
# user. On a host with a two-user deployment file a folder the worker user
# could change is a `fail` row too (SCRIPT_ROOT_NOT_TRUSTED, two-user-split
# P7): helper.py reads that file from its fixed path and prints the refusal.
_sr_py=""
if [ -n "$_FEC_SELF_DIR" ] && [ -f "$_FEC_SELF_DIR/../fleetd/helper.py" ]; then
  _sr_py="$_FEC_SELF_DIR/../fleetd/helper.py"
fi
if [ -z "${FLEET_SCRIPT_ROOT:-}" ]; then
  _var "SCRIPT_ROOT" "info" "unset" "env" "fleetd finds the scripts it runs as before (CLAUDE_SKILLS_LIB, the synced skills folder, the installed plugin)"
elif [ -z "$_sr_py" ] || ! command -v python3 &>/dev/null; then
  _var "SCRIPT_ROOT" "warn" "set" "env" "the check did not run (fleetd/helper.py or python3 not found); fleetd checks the setting itself at start"
else
  _sr_rc=0
  _sr_out=$(python3 "$_sr_py" script-root 2>/dev/null) || _sr_rc=$?
  if [ -z "$_sr_out" ] && [ "$_sr_rc" -ne 0 ]; then
    _var "SCRIPT_ROOT" "warn" "set" "env" "the check did not run (exit $_sr_rc with no answer); fleetd checks the setting itself at start"
  elif [ -z "$_sr_out" ]; then
    _sr_trust=$(python3 "$_sr_py" script-root-trust 2>/dev/null) || true
    if [ -n "$_sr_trust" ]; then
      _var "SCRIPT_ROOT" "warn" "set" "env" "$_sr_trust"
    else
      _var "SCRIPT_ROOT" "ok" "set" "env" "control (fleetd, its helpers, fleet-controller's own scripts) reads the pipeline's files from this folder only, and it holds every file control looks up by name; workers run the home copy and fleetd still keeps that copy in step; build the folder again after each pipeline update; a layout step, not a protection (one Linux user)"
    fi
  else
    IFS=$'\t' read -r _sr_code _sr_setting _sr_msg <<<"$_sr_out"
    _var "SCRIPT_ROOT" "fail" "$_sr_code" "$_sr_setting" "FAIL script-root: $_sr_msg — fleetd refuses to start"
    issues=$((issues + 1))
  fi
fi

# ── fleetd worker spawn command ──────────────────────────────────────────────
# CLAUDE_CMD (if set) takes precedence over CLAUDE_BIN — see supervisor.py
# _build_worker_cmd. Validate whichever one is actually in effect resolves to
# a real binary, so a typo surfaces here instead of as a silent per-spawn
# OSError deep in fleetd's queue consumer.

if [ -n "${CLAUDE_CMD:-}" ]; then
  # shellcheck disable=SC2206 # intentional word-splitting to mirror shlex.split
  _cmd_words=(${CLAUDE_CMD})
  _cmd_bin="${_cmd_words[0]}"
  if command -v "$_cmd_bin" &>/dev/null; then
    _var "CLAUDE_CMD" "ok" "$CLAUDE_CMD" "env" "overrides CLAUDE_BIN — worker spawn command"
  else
    _var "CLAUDE_CMD" "missing" "$CLAUDE_CMD" "env" "'$_cmd_bin' not found in PATH — fleetd spawns will fail"
    issues=$((issues + 1))
  fi
else
  _bin="${CLAUDE_BIN:-claude}"
  if command -v "$_bin" &>/dev/null; then
    _var "CLAUDE_BIN" "ok" "$_bin" "env (default: claude)" ""
  else
    _var "CLAUDE_BIN" "missing" "$_bin" "env" "not found in PATH — fleetd worker spawns will fail"
    issues=$((issues + 1))
  fi
fi

# ── fleetd state + spawn gating (informational — no default is wrong) ───────

if [ -n "${FLEET_STATE_DIR:-}" ]; then
  if [ -d "${FLEET_STATE_DIR}" ] && [ -w "${FLEET_STATE_DIR}" ]; then
    _var "FLEET_STATE_DIR" "ok" "$FLEET_STATE_DIR" "env" ""
  else
    _var "FLEET_STATE_DIR" "warn" "$FLEET_STATE_DIR" "env" "not an existing writable directory"
  fi
else
  _var "FLEET_STATE_DIR" "info" "" "env" "unset — fleetd falls back to FLEETD_WORKSPACE or ."
fi

_var "FLEETD_SPAWN_ENABLED" "info" "${FLEETD_SPAWN_ENABLED:-0}" "env" "must be 1 to enable worker spawning (default: observe-only)"
_var "FLEET_EPIC_AUTO_PR" "info" "$_epic_auto_pr" "env" "gh + GITHUB_PERSONAL_ACCESS_TOKEN only required when true"

# ── Worker autonomy (review finding PO-9) ───────────────────────────────────
# Autonomy every fleetd-dispatched ticket runs under (supervisor.py
# FLEET_WORKER_AUTONOMY). Unset means fleetd's own default `auto`, which must
# not stop fleetd from starting zero-config, so it is `info`. An unknown value
# is an issue: fleetd would otherwise fall back to `auto`, which is the most
# permissive mode, for an operator who clearly meant to pick something else.
_worker_autonomy="${FLEET_WORKER_AUTONOMY:-auto}"
if [ -z "${FLEET_WORKER_AUTONOMY:-}" ]; then
  _var "FLEET_WORKER_AUTONOMY" "info" "$_worker_autonomy" "env" "unset — whole-ticket workers get --auto (simple and complex tickets are approved by policy; a Smooth pull request is merged by the pipeline; semi-auto keeps a person's approval and merge for complex tickets); phase dispatch keeps TICKET_AUTONOMY, else manual"
else
  case "$_worker_autonomy" in
  auto | semi-auto | manual)
    _var "FLEET_WORKER_AUTONOMY" "ok" "$_worker_autonomy" "env" "fleetd dispatches workers with --${_worker_autonomy}"
    ;;
  *)
    _var "FLEET_WORKER_AUTONOMY" "missing" "$_worker_autonomy" "env" "must be auto, semi-auto or manual"
    issues=$((issues + 1))
    ;;
  esac
fi

# ── Worker permission mode (worker-reap-recovery) ────────────────────────────
# fleetd itself always emits an explicit --permission-mode unless CLAUDE_CMD
# already supplies one (see supervisor.py _cmd_already_sets_permission_mode) —
# so the default branch below is a working, intended configuration (fleetd
# falls back to bypassPermissions on its own), not a gap the operator must
# close. It must NOT increment `issues`: this script is also fleetd's
# startup gate (__main__.py._run_startup_env_check refuses to boot on any
# nonzero exit), and fleetd's own documented zero-config default cannot be
# the thing that stops fleetd from starting zero-config. "ok" means
# CLAUDE_CMD has explicitly taken over the decision. Either way,
# `--restricted` and root both silently defeat bypassPermissions, so both
# are checked regardless.

_cmd_for_mode_check="${CLAUDE_CMD:-}"
if [ -n "$_cmd_for_mode_check" ] && { [[ "$_cmd_for_mode_check" == *"--permission-mode"* ]] || [[ "$_cmd_for_mode_check" == *"--dangerously-skip-permissions"* ]] || [[ "$_cmd_for_mode_check" == *"--bypass"* ]]; }; then
  _var "FLEET_WORKER_PERMISSION_MODE" "ok" "(from CLAUDE_CMD)" "env" "CLAUDE_CMD already specifies a permission mode — fleetd will not double-specify"
else
  _var "FLEET_WORKER_PERMISSION_MODE" "auto" "${FLEET_WORKER_PERMISSION_MODE:-bypassPermissions}" "env" "no explicit mode configured — fleetd defaults to bypassPermissions; run the preflight probe below to confirm"
fi

if [ "$(id -u)" = "0" ]; then
  _var "FLEETD_NOT_ROOT" "missing" "uid=0" "process" "--dangerously-skip-permissions (bypassPermissions) refuses to run as root — fleetd worker spawns will fail"
  issues=$((issues + 1))
else
  _var "FLEETD_NOT_ROOT" "ok" "uid=$(id -u)" "process" ""
fi

if [ "${CLAUDE_CODE_SIMPLE:-}" = "1" ] || [ "${CLAUDE_CODE_SIMPLE:-}" = "true" ]; then
  _var "CLAUDE_CODE_SIMPLE" "missing" "$CLAUDE_CODE_SIMPLE" "env" "--bare mode is active — drops the entire plugin, all skills, MCP, CLAUDE.md and OAuth credentials; fleetd would lose the whole pipeline"
  issues=$((issues + 1))
else
  _var "CLAUDE_CODE_SIMPLE" "ok" "(unset)" "env" "--bare mode not active"
fi

if [ "${CLAUDE_CODE_RESTRICTED:-}" = "1" ] || [ "${CLAUDE_CODE_RESTRICTED:-}" = "true" ]; then
  _var "CLAUDE_CODE_RESTRICTED" "missing" "$CLAUDE_CODE_RESTRICTED" "env" "--restricted refuses bypassPermissions — worker spawns will silently downgrade to Manual mode"
  issues=$((issues + 1))
else
  _var "CLAUDE_CODE_RESTRICTED" "ok" "(unset)" "env" "--restricted not active"
fi

# Preflight probe: run a trivial worker turn and assert permission_denials
# is empty — a Manual-mode (or otherwise misconfigured) run exits 0 with
# subtype "success" and is_error false having written nothing, so the
# denial array is the only reliable tell. Opt-in (costs one real worker
# turn — a network call and, on a paid plan, tokens) rather than run on
# every check invocation, matching the FLEET_POSTMORTEM_ON_KILL opt-in
# convention elsewhere in this file's sibling libs. Also what keeps
# fleet-env-check safe to run inside `make test`, where CLAUDE_CMD is
# frequently set to an arbitrary test stub whose argv this probe must not
# execute unasked.
if [ "${FLEET_ENV_CHECK_LIVE_PROBE:-false}" = "true" ] && [ -n "${FLEET_HELPER_NARROWED:-}" ]; then
  # fleetd started this check with the narrowed helper environment, which has
  # no model login: a worker turn from here says nothing about a real worker.
  _var "FLEET_WORKER_PERMISSION_PROBE" "info" "" "probe" "skipped: this check runs with the narrowed helper environment (no model login); run fleet-env-check.sh in a terminal for the live probe"
elif [ "${FLEET_ENV_CHECK_LIVE_PROBE:-false}" = "true" ]; then
  _probe_bin="${CLAUDE_CMD:-${CLAUDE_BIN:-claude}}"
  # shellcheck disable=SC2206
  _probe_words=(${_probe_bin})
  if command -v "${_probe_words[0]}" &>/dev/null; then
    _probe_dir=$(mktemp -d 2>/dev/null || echo "")
    if [ -n "$_probe_dir" ]; then
      _probe_out=$(cd "$_probe_dir" && timeout 60 "${_probe_words[@]}" -p \
        "Write a file named probe.txt containing the word ok, then stop." \
        --output-format json --permission-mode bypassPermissions 2>/dev/null || true)
      _denials="null"
      if [ -n "$_probe_out" ] && command -v jq &>/dev/null; then
        _denials=$(echo "$_probe_out" | jq -c '.result.permission_denials // .permission_denials // null' 2>/dev/null || echo "null")
      fi
      if [ "$_denials" = "[]" ]; then
        _var "FLEET_WORKER_PERMISSION_PROBE" "ok" "permission_denials=[]" "probe" "bypassPermissions confirmed by a live trivial-write run"
      elif [ -n "$_probe_out" ]; then
        _var "FLEET_WORKER_PERMISSION_PROBE" "warn" "$_denials" "probe" "worker ran but did not report an empty permission_denials array — inspect manually"
      else
        _var "FLEET_WORKER_PERMISSION_PROBE" "warn" "(no output)" "probe" "probe run produced no output within 60s — could not verify permission mode live"
      fi
      rm -rf "$_probe_dir" 2>/dev/null || true
    fi
  else
    _var "FLEET_WORKER_PERMISSION_PROBE" "warn" "" "probe" "worker binary not resolvable — skipped live probe"
  fi
else
  _var "FLEET_WORKER_PERMISSION_PROBE" "info" "" "probe" "set FLEET_ENV_CHECK_LIVE_PROBE=true to run a live trivial-write probe (costs one worker turn)"
fi

# ── CLI tools ────────────────────────────────────────────────────────────────

for _tool in jq git python3 sqlite3; do
  if command -v "$_tool" &>/dev/null; then
    _var "$_tool" "ok" "$(command -v "$_tool")" "PATH" ""
  else
    _var "$_tool" "missing" "" "PATH" "required — jq: detection engines, git: worktree/epic-branch ops, python3: fleetd, sqlite3: read-only bash access to the fleet state store"
    issues=$((issues + 1))
  fi
done

if [ "$_epic_auto_pr" = "true" ]; then
  if command -v gh &>/dev/null; then
    _var "gh" "ok" "$(command -v gh)" "PATH" "required — FLEET_EPIC_AUTO_PR=true"
  else
    _var "gh" "missing" "" "PATH" "FLEET_EPIC_AUTO_PR=true — required for epic_branch_open_pr"
    issues=$((issues + 1))
  fi
elif command -v gh &>/dev/null; then
  _var "gh" "ok" "$(command -v gh)" "PATH" "only needed when FLEET_EPIC_AUTO_PR=true"
else
  _var "gh" "warn" "" "PATH" "only needed when FLEET_EPIC_AUTO_PR=true"
fi

# ── Shared scripts (lib/lib-sync-check.sh) ───────────────────────────────────
# One LIB_SYNC row per plugin of this marketplace that has an install record
# and a sync hook with a stamp: ok, or warn when ~/.claude/skills holds another
# version than the installed one. Never an issue, so never a reason for fleetd
# to refuse to start: fleetd re-syncs each cycle. Reads only.
if [ -n "$_FEC_SELF_DIR" ] && [ -f "$_FEC_SELF_DIR/lib-sync-check.sh" ]; then
  _ls_out=$(bash "$_FEC_SELF_DIR/lib-sync-check.sh" check 2>/dev/null) || _ls_out=""
  while IFS='|' read -r _ _ls_plugin _ls_state _ls_rec _ls_inst; do
    case "$_ls_state" in
    ok) _var "LIB_SYNC" "ok" "$_ls_plugin ${_ls_rec:-unknown}" "~/.claude/skills/lib" "" ;;
    stale) _var "LIB_SYNC" "warn" "$_ls_plugin ${_ls_rec:-unknown}" "~/.claude/skills/lib" "stale: $_ls_inst is installed — start a new session, or let fleetd run one cycle: it re-syncs itself (not in a two-user deployment: there fleetd syncs nothing, and the worker's next session or run does)" ;;
    esac
  done < <(sed -n '/^LIB_SYNC|/p' <<<"$_ls_out")
fi

# ── Worker environment (FLEET_WORKER_ENV_MODE, FLEET_WORKER_ENV_ALLOW) ───────
# fleetd/worker_env.py decides which of fleetd's environment names a worker
# gets. Its `check` prints names and rules only; this section prints no value
# either. Every row here is ok, info or warn, never an issue: a typing error
# in the mode reads as `inherit` (today's environment), and a failed preflight
# is a reason to stay on `inherit`, not a reason for fleetd to refuse to start.
# WORKER_ENV_PREFLIGHT runs only in `allowlist` mode: the three commands every
# worker needs, started by worker_env.py with exactly the environment an
# allowlist worker would get from this one. It is not a security boundary (fleet-controller
# CLAUDE.md, "Worker environment").
_we_py=""
if [ -n "$_FEC_SELF_DIR" ] && [ -f "$_FEC_SELF_DIR/plugin-root.sh" ]; then
  _we_py=$(bash "$_FEC_SELF_DIR/plugin-root.sh" file fleet-controller fleetd/worker_env.py 2>/dev/null) || _we_py=""
fi
if [ -n "$_we_py" ] && [ -f "$_we_py" ] && command -v python3 &>/dev/null; then
  _we_out=$(python3 "$_we_py" check 2>/dev/null) || _we_out=""
  _we_mode="" _we_valid="1" _we_refused="" _we_invalid="0"
  _we_keep=()
  while IFS='|' read -r _we_kind _we_a _we_b; do
    case "$_we_kind" in
    MODE) _we_mode="$_we_a" _we_valid="$_we_b" ;;
    REFUSED) _we_refused="${_we_refused:+$_we_refused }$_we_a" ;;
    INVALID) _we_invalid="$_we_a" ;;
    KEEP) _we_keep+=("$_we_a") ;;
    esac
  done <<<"$_we_out"
  if [ -z "$_we_mode" ]; then
    _var "WORKER_ENV_MODE" "warn" "unknown" "fleetd/worker_env.py" "the check did not run; fleetd reads the setting itself at start"
  else
    _we_note=""
    [ "$_we_valid" = "1" ] || _we_note="FLEET_WORKER_ENV_MODE is not 'inherit' or 'allowlist'; fleetd reads it as 'inherit'"
    [ -z "$_we_refused" ] || _we_note="${_we_note:+$_we_note; }FLEET_WORKER_ENV_ALLOW names never passed to a worker: $_we_refused"
    [ "$_we_invalid" = "0" ] || _we_note="${_we_note:+$_we_note; }FLEET_WORKER_ENV_ALLOW entries that are not a setting name (not shown; a setting that holds '=' is not used at all): $_we_invalid"
    if [ -n "$_we_note" ]; then
      _var "WORKER_ENV_MODE" "warn" "$_we_mode" "env" "$_we_note"
    elif [ "$_we_mode" = "allowlist" ]; then
      _var "WORKER_ENV_MODE" "ok" "$_we_mode" "env" "a worker gets the listed names only (${#_we_keep[@]} of this environment); not a security boundary"
    else
      _var "WORKER_ENV_MODE" "ok" "$_we_mode" "env (default: inherit)" "a worker gets fleetd's whole environment; <state dir>/worker-env-report.json lists what allowlist would drop"
    fi
  fi
  if [ "$_we_mode" = "allowlist" ] && [ "$_we_valid" = "1" ]; then
    # worker_env.py starts each command itself and gives it the worker's
    # environment as its environment: no value is ever on a command line.
    _we_failed="" _we_ran="" _we_missing="" _we_not_run=""
    while IFS='|' read -r _we_kind _we_cmd _we_res; do
      [ "$_we_kind" = "PREFLIGHT" ] || continue
      case "$_we_res" in
      ok) _we_ran="${_we_ran:+$_we_ran, }$_we_cmd" ;;
      failed) _we_failed="${_we_failed:+$_we_failed, }$_we_cmd" ;;
      not-run) _we_not_run="${_we_not_run:+$_we_not_run, }$_we_cmd" ;;
      *) _we_missing="${_we_missing:+$_we_missing, }$_we_cmd" ;;
      esac
    done < <(python3 "$_we_py" preflight 2>/dev/null)
    _we_note="${_we_ran:+passed: $_we_ran}"
    [ -z "$_we_missing" ] || _we_note="${_we_note:+$_we_note; }not found, so not run: $_we_missing"
    [ -z "$_we_not_run" ] || _we_note="${_we_note:+$_we_note; }found, not run with two users (it is the worker's program): $_we_not_run"
    if [ -n "$_we_failed" ]; then
      _var "WORKER_ENV_PREFLIGHT" "warn" "failed" "allowlist environment" "failed with the names a worker would get: $_we_failed. Stay on inherit, or add the missing name to FLEET_WORKER_ENV_ALLOW${_we_note:+ ($_we_note)}"
    else
      _var "WORKER_ENV_PREFLIGHT" "ok" "passed" "allowlist environment" "${_we_note:-no command was run}"
    fi
  fi
fi

# ── Minimum versions between plugins (requires.tsv, lib/plugin-root.sh) ──────
# One PLUGIN_REQUIRES row per minimum version a plugin's requires.tsv names:
# ok, or warn when the needed plugin is older than the minimum or not
# installed. Never an issue, so never a reason for fleetd to refuse to start:
# an update changes two plugins seconds apart. Reads only.
if [ -n "$_FEC_SELF_DIR" ] && [ -f "$_FEC_SELF_DIR/plugin-root.sh" ]; then
  _rq_out=$(bash "$_FEC_SELF_DIR/plugin-root.sh" requires 2>/dev/null) || _rq_out=""
  while IFS='|' read -r _ _rq_plugin _rq_own _rq_needs _rq_min _rq_have _rq_state; do
    case "$_rq_state" in
    ok) _var "PLUGIN_REQUIRES" "ok" "$_rq_plugin needs $_rq_needs >= $_rq_min" "$_rq_needs $_rq_have" "" ;;
    below) _var "PLUGIN_REQUIRES" "warn" "$_rq_plugin needs $_rq_needs >= $_rq_min" "$_rq_needs $_rq_have" "$_rq_needs $_rq_have is older than the minimum — update $_rq_needs (claude plugin update), then start a new session and restart fleetd" ;;
    missing) _var "PLUGIN_REQUIRES" "warn" "$_rq_plugin needs $_rq_needs >= $_rq_min" "$_rq_needs not installed" "$_rq_needs is not installed — install it (claude plugin install), then start a new session" ;;
    esac
  done < <(sed -n '/^REQUIRES|/p' <<<"$_rq_out")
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
  printf '%-30s %-8s %-40s %-22s %s\n' "NAME" "STATUS" "VALUE" "LOCATION" "NOTE"
  printf '%-30s %-8s %-40s %-22s %s\n' "----" "------" "-----" "--------" "----"
  for line in "${VAR_LINES[@]}"; do
    IFS='|' read -r name status value location note <<<"$line"
    [ -z "$value" ] && value="-"
    printf '%-30s %-8s %-40s %-22s %s\n' "$name" "$status" "$value" "$location" "$note"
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
