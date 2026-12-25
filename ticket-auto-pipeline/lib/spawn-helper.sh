#!/usr/bin/env bash
# Shared agent spawn helpers. Source this file from the ticket-auto orchestrator.
# These functions handle the repeatable boilerplate around agent spawns —
# logging, heartbeat pinger, phase context file, and result capture.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
    wz_append_own() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
    wz_put_stdin() { _wz_absent "$1" && return 1; }
    wz_stop() { _wz_absent "$1" && touch "$1"; }
    wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }
    wz_rm() { _wz_absent "$1" && rm -f "$@"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# Private per-user scratch directory for env/spawn-meta/ctx/progress files
# (GitHub #619) — ticket_tmp_dir / ticket_tmp_path.
if ! declare -f ticket_tmp_path >/dev/null 2>&1; then
  # shellcheck source=ticket-tmp.sh
  source "$(dirname "${BASH_SOURCE[0]}")/ticket-tmp.sh"
fi

# Source heartbeat library (provides _plog, _iso_now, hb_* and cl_write)
# unless already loaded (e.g. test mocks)
if ! declare -f _plog >/dev/null 2>&1; then
  _HB_LIB="$(dirname "${BASH_SOURCE[0]}")/heartbeat.sh"
  [ -f "$_HB_LIB" ] && source "$_HB_LIB"
fi

# ── State-directory resolution ──────────────────────────────────────────────────
# Resolve stop-file and progress-file paths consistently with
# fleet-controller/lib/fleet-config.sh (renamed from config.sh to avoid the
# SessionStart lib-sync collision) so the worker watches the same directory
# the fleet controller writes to. Without this, the worker watches /tmp while
# fleet-intervene.sh writes to the workspace — cooperative kill never reaches
# the worker.
#
# Discovery order:
#   1. FLEET_STATE_DIR env var — explicit override, always wins
#   2. fleet-config.sh constructors — when fleet-controller is co-installed
#   3. ticket_tmp_dir — the private per-user scratch dir (GitHub #619; was a
#      predictable path in shared /tmp)
#
# Usage: _worker_stop_file <type>
#   type: pinger | watchdog

# Discover and source fleet-config.sh for _fleet_stop_file constructor.
# Look relative to this script (monorepo), then beside it (both plugins'
# hooks copy their lib files flat into one folder), then installed plugin paths.
# The old config.sh name is kept as a fallback for installed pre-rename
# fleet-controller versions.
#
# Run from the script root (FLEET_SCRIPT_ROOT is set and this file's own
# folder is <root>/lib, by physical path): no file is looked for and none is
# sourced, not beside the root and not in the home folder. _worker_state_dir
# then applies the rule of _fleet_state_dir itself. A copy run from any other
# folder (the home copy a worker runs), and the setting unset or empty: the
# list below.
_worker_config_sh=""
_worker_script_root=""
if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
  _worker_script_root=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/lib" 2>/dev/null && pwd -P) || _worker_script_root=""
  [ -z "$_worker_script_root" ] || [ "$_worker_script_root" = "$(CDPATH="" cd -P -- "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)" ] || _worker_script_root=""
fi
if [ -z "$_worker_script_root" ]; then
  for _w_cand in \
    "$(dirname "${BASH_SOURCE[0]}")/../../fleet-controller/lib/fleet-config.sh" \
    "$(dirname "${BASH_SOURCE[0]}")/fleet-config.sh" \
    "$HOME/.claude/skills/fleet-controller/lib/fleet-config.sh" \
    "$HOME/.claude/plugins/fleet-controller/lib/fleet-config.sh" \
    "$(dirname "${BASH_SOURCE[0]}")/../../fleet-controller/lib/config.sh" \
    "$HOME/.claude/skills/fleet-controller/lib/config.sh" \
    "$HOME/.claude/plugins/fleet-controller/lib/config.sh"; do
    [ -f "$_w_cand" ] && {
      source "$_w_cand"
      _worker_config_sh="$_w_cand"
      break
    }
  done
fi

# log-dir.sh — the per-ticket state dir resolver (state-root-anchor).
declare -f ticket_log_dir_or >/dev/null 2>&1 ||
  source "$(dirname "${BASH_SOURCE[0]}")/log-dir.sh" 2>/dev/null || true

# log-route.sh — a ticket's lines go to its own log only (GitHub #904).
declare -f log_route_for_ticket >/dev/null 2>&1 ||
  source "$(dirname "${BASH_SOURCE[0]}")/log-route.sh" 2>/dev/null || true

# The workspace handed to the fleet-config.sh constructors: the anchored
# per-ticket state dir (state-root-anchor), else today's
# ${FLEET_PIPELINE_LOG_DIR:-./logs}.
_worker_workspace() {
  if declare -f ticket_log_dir_or >/dev/null 2>&1; then
    ticket_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}"
  else
    echo "${FLEET_PIPELINE_LOG_DIR:-./logs}"
  fi
}

_worker_state_dir() {
  # Delegate to config.sh resolver when available — ensures the worker and
  # fleet controller agree on the state directory regardless of whether
  # FLEET_STATE_DIR is set. The resolver handles both explicit and default
  # cases, so FLEET_STATE_DIR unset resolves to the workspace, matching
  # what fleet-intervene.sh writes to.
  if [ -n "$_worker_config_sh" ] && declare -f _fleet_state_dir >/dev/null 2>&1; then
    _fleet_state_dir "$(_worker_workspace)"
  elif [ -n "$_worker_script_root" ]; then
    # Run from the script root: the rule of _fleet_state_dir, in line.
    # FLEET_CONTROL_STATE_DIR when it is an absolute path, else
    # FLEET_STATE_DIR, else the workspace.
    local _w_dir
    case "${FLEET_CONTROL_STATE_DIR:-}" in
    /*)
      _w_dir="$FLEET_CONTROL_STATE_DIR"
      while [ "$_w_dir" != "/" ] && [ "${_w_dir%/}" != "$_w_dir" ]; do _w_dir="${_w_dir%/}"; done
      echo "$_w_dir"
      return 0
      ;;
    esac
    if [ -n "${FLEET_STATE_DIR:-}" ]; then
      echo "$FLEET_STATE_DIR"
    else
      _worker_workspace
    fi
  elif [ -n "${FLEET_STATE_DIR:-}" ]; then
    echo "$FLEET_STATE_DIR"
  else
    ticket_tmp_dir
  fi
}
# The ticket's exchange directory (control-state-split): the files this
# worker and fleetd hand to each other, under short names. fleetd sets
# FLEET_WORKER_EXCHANGE_DIR, absolute, for a worker only when its control
# directory is set; without it nothing is printed (rc 1) and every caller
# uses the state directory and the long names, as before. The directory is
# made when absent (fleetd makes it before the worker starts).
# Usage: _worker_exchange_dir [tid]
_worker_exchange_dir() {
  local tid="${1:-${TICKET_ID:-}}" root="${FLEET_WORKER_EXCHANGE_DIR:-}"
  # Never the exchange setting alone: fleetd reads the exchange directory
  # only when its control directory is set, and sets both for a worker.
  case "${FLEET_CONTROL_STATE_DIR:-}" in /*) ;; *) return 1 ;; esac
  case "$root" in /*) ;; *) return 1 ;; esac
  case "$tid" in "" | . | .. | */*) return 1 ;; esac
  while [ "$root" != "/" ] && [ "${root%/}" != "$root" ]; do root="${root%/}"; done
  mkdir -p "$root/$tid" 2>/dev/null || true
  printf '%s/%s\n' "$root" "$tid"
}
# Never prints an empty path: a watcher of "" would never see a stop.
_worker_stop_file() {
  local type="$1" xdir path=""
  if xdir=$(_worker_exchange_dir); then
    echo "${xdir}/${type}-stop"
    return 0
  fi
  # Always use the canonical constructor when config.sh is available — the
  # constructor handles FLEET_STATE_DIR set and unset cases identically to
  # fleet-intervene.sh. The prior guard required FLEET_STATE_DIR to be set,
  # which meant the worker watched /tmp while the fleet controller wrote to
  # the workspace under the default config — cooperative kill never reached
  # the worker.
  if [ -n "$_worker_config_sh" ] && declare -f _fleet_stop_file >/dev/null 2>&1; then
    path=$(_fleet_stop_file "$TICKET_ID" "$type" "$(_worker_workspace)" 2>/dev/null) || path=""
  fi
  if [ -z "$path" ]; then
    path="$(_worker_state_dir)/ticket-auto-${TICKET_ID}-${type}-stop"
  fi
  echo "$path"
}
# The progress file is agent scratch, not fleet state: agents write it from
# skill prose that knows only the ticket id, so it lives in the private
# scratch dir whatever FLEET_STATE_DIR says (GitHub #619 — agents used to
# write /tmp while the watchdog read the state dir).
_worker_progress_file() {
  local tid="${1:-${TICKET_ID:-}}"
  ticket_tmp_path "$tid" progress.txt
}

# ── Background-process ledger ────────────────────────────────────────────────────
# spawn_agent_pre disowns its pinger and watchdog so they survive the Bash tool
# call that started them. That also means a router which dies mid-bracket — a
# crashed session, a SIGKILL, a closed terminal — leaves them re-parented to init
# and running, with no stop file ever arriving. The watchdog's max_iterations cap
# (worker-reap-recovery) eventually stops them, but that is up to 12 hours of a
# dead router reporting `alive` to detect_stalls.
#
# The ledger closes that window: every backgrounded PID is recorded with the
# /proc start-time ticks of the process that held it, so a later run can tell an
# orphan from an unrelated process the kernel recycled the pid to.
_worker_bg_ledger() {
  local tid="${1:-${TICKET_ID:-}}" xdir
  if xdir=$(_worker_exchange_dir "$tid"); then
    echo "${xdir}/bgpids.txt"
    return 0
  fi
  echo "$(_worker_state_dir)/ticket-auto-${tid}-bgpids.txt"
}

# Start-time ticks (field 22 of /proc/PID/stat) for a live pid, empty otherwise.
# Field-22 indexing matches the PID-reuse guard in spawn_watchdog_start.
_proc_start_ticks() {
  local pid="$1"
  [ -n "$pid" ] || return 0
  [ -r "/proc/$pid/stat" ] || return 0
  awk '{print $22}' "/proc/$pid/stat" 2>/dev/null || true
}

# Record a backgrounded helper PID against a ticket.
# Usage: _worker_bg_record <ticket_id> <type> <pid>
_worker_bg_record() {
  local tid="$1" type="$2" pid="$3"
  [ -n "$tid" ] || return 0
  [ -n "$pid" ] || return 0
  local ticks
  ticks=$(_proc_start_ticks "$pid")
  local ledger
  ledger=$(_worker_bg_ledger "$tid")
  wz_mkdir "$(dirname "$ledger")" 2>/dev/null || true
  wz_append "$ledger" "${pid}:${ticks}:${type}" 2>/dev/null || true
}

# ── spawn_sweep_orphans ──────────────────────────────────────────────────────────
# Kill any ledgered pinger/watchdog still alive, then clear the ledger. Called
# from spawn_agent_pre (proactively, before starting this bracket's OWN pinger
# and watchdog) and from spawn_agent_post (once the current bracket's helpers
# have been stopped cooperatively) — so the only survivors it ever finds are
# orphans from a bracket whose router never got to run its own cleanup.
#
# GitHub #364: the spawn_agent_post-only call site reaped reactively — only
# once *this* run completed a bracket of its own, which never happens if the
# same run crashes again before reaching spawn_agent_post. Orphans from
# consecutive crashed attempts piled up unreaped across restarts, burning
# heartbeat-log volume and restart budget on a ticket whose actual phase work
# never got a fair shot. Sweeping at spawn_agent_pre too closes that window:
# a fresh bracket now reaps whatever a prior crashed attempt left behind
# before it starts a new pinger/watchdog pair of its own, instead of after.
#
# A ledger entry is only acted on when the pid is alive AND its current start
# ticks match the ticks recorded at spawn. A recycled pid fails that comparison
# and is skipped, so this can never signal an unrelated process.
#
# Usage: spawn_sweep_orphans <ticket_id> [log_file]
# Prints one "spawn_sweep_orphans: killed ..." line per orphan to stderr, and
# — when log_file is given — appends a matching META|orphan-reaped|warn| line
# to the ticket's own pipeline log, so the reap leaves durable, greppable
# evidence a dead-letter classifier (or a human) can find without depending on
# stderr having been captured incidentally by an unrelated hook.
spawn_sweep_orphans() {
  local tid="${1:-${TICKET_ID:-}}"
  local log_file="${2:-${LOG_FILE:-}}"
  [ -n "$tid" ] || return 0

  local ledger
  ledger=$(_worker_bg_ledger "$tid")
  [ -f "$ledger" ] || return 0

  local self_pid=$$
  local pid ticks type current
  while IFS=: read -r pid ticks type; do
    [ -n "$pid" ] || continue
    case "$pid" in
    '' | *[!0-9]*) continue ;;
    esac
    [ "$pid" -le 1 ] && continue
    [ "$pid" = "$self_pid" ] && continue
    kill -0 "$pid" 2>/dev/null || continue

    # PID-reuse guard: only signal the process that was actually recorded.
    current=$(_proc_start_ticks "$pid")
    if [ -n "$ticks" ] && [ -n "$current" ] && [ "$ticks" != "$current" ]; then
      continue
    fi

    kill -TERM "$pid" 2>/dev/null || true
    # The helpers spend their lives in sleep, so TERM lands promptly; KILL is
    # the backstop for one wedged in an uninterruptible call.
    sleep 0.05 2>/dev/null || true
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
    echo "spawn_sweep_orphans: killed orphaned ${type:-helper} pid ${pid} for ${tid}" >&2
    if [ -n "$log_file" ] && declare -f _plog >/dev/null 2>&1; then
      _plog "$log_file" "META" "orphan-reaped" "warn" "type=${type:-helper} pid=${pid}"
    fi
  done <"$ledger"

  if wz_on; then
    wz_rm "$ledger" 2>/dev/null || true
    return 0
  fi
  : >"$ledger" 2>/dev/null || true
  return 0
}

# _proc_alive <pid> — 0 when pid is a live, non-zombie process. kill -0
# succeeds on a zombie, and a helper this shell started and disowned stays one
# until the shell exits.
_proc_alive() {
  kill -0 "$1" 2>/dev/null || return 1
  local _st=""
  [ ! -r "/proc/$1/stat" ] || _st=$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null || true)
  [ "$_st" != "Z" ]
}

# _spawn_stop_own_helpers <ticket_id> <pid>... — stop the pinger/watchdog a
# bracket's own spawn_agent_pre started, and drop them from the ledger
# (GitHub #910). The stop files alone do not end them promptly: each helper
# sleeps 60-90s between checks, so it was still alive when spawn_sweep_orphans
# ran, and every bracket logged its own helpers as META|orphan-reaped.
#
# Only a pid the ledger holds, with matching start ticks, is signalled — a
# spawn-meta PID field this shell did not ledger (fleetd's, or a recycled pid)
# is never touched. The helper's sleep child goes too, so nothing it started
# outlives it. Silent: this is normal teardown, not an orphan.
_spawn_stop_own_helpers() {
  local tid="$1"
  shift
  [ -n "$tid" ] || return 0
  local ledger
  ledger=$(_worker_bg_ledger "$tid")
  [ -f "$ledger" ] || return 0
  local pid lpid lticks rest ticks found current kids n stopped=""
  for pid in "$@"; do
    case "$pid" in '' | *[!0-9]*) continue ;; esac
    [ "$pid" -le 1 ] && continue
    [ "$pid" = "$$" ] && continue
    found="" ticks=""
    while IFS=: read -r lpid lticks rest; do
      if [ "$lpid" = "$pid" ]; then
        found=1 ticks="$lticks"
      fi
    done <"$ledger"
    [ -n "$found" ] || continue
    stopped="$stopped $pid"
    _proc_alive "$pid" || continue
    current=$(_proc_start_ticks "$pid")
    if [ -n "$ticks" ] && [ -n "$current" ] && [ "$ticks" != "$current" ]; then
      continue
    fi
    kids=""
    if command -v pgrep >/dev/null 2>&1; then
      kids=$(pgrep -P "$pid" 2>/dev/null | tr '\n' ' ' || true)
    fi
    kill -TERM "$pid" 2>/dev/null || true
    # shellcheck disable=SC2086
    [ -z "$kids" ] || kill -TERM $kids 2>/dev/null || true
    n=0
    while _proc_alive "$pid" && [ "$n" -lt 20 ]; do
      sleep 0.05 2>/dev/null || true
      n=$((n + 1))
    done
    if _proc_alive "$pid"; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  [ -n "$stopped" ] || return 0
  if wz_on; then
    # The helpers stopped above are the ones this bracket recorded.
    wz_rm "$ledger" 2>/dev/null || true
    return 0
  fi
  local tmp="${ledger}.tmp.$$"
  if awk -F: -v drop="$stopped" '
    BEGIN { n = split(drop, d, " "); for (i = 1; i <= n; i++) skip[d[i]] = 1 }
    !($1 in skip)
  ' "$ledger" >"$tmp" 2>/dev/null; then
    mv -f "$tmp" "$ledger" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
  else
    rm -f "$tmp" 2>/dev/null || true
  fi
  return 0
}

# ── Diagnostic ERR trap ────────────────────────────────────────────────────────────
# Logs crash location before exiting. Opt-in via SPAWN_DIAGNOSTICS=true to avoid
# log noise in normal operation. When a pipeline crashes at an agent-spawn boundary,
# enable this to capture the exact line and command that triggered the exit.
_spawn_err_trap() {
  local _rc=$?
  echo "SPAWN_CRASH: rc=${_rc} func=${FUNCNAME[1]:-toplevel} line=${BASH_LINENO[0]:-?} cmd=${BASH_COMMAND:-?}" >&2
  # Write crash marker to pipeline log when LOG_FILE is available
  if [ -n "${LOG_FILE:-}" ]; then
    _plog "$LOG_FILE" "META" "spawn-crash" "fail" "rc=${_rc} func=${FUNCNAME[1]:-toplevel} line=${BASH_LINENO[0]:-?}"
  fi
  exit "$_rc"
}
if [ "${SPAWN_DIAGNOSTICS:-false}" = "true" ]; then
  trap '_spawn_err_trap' ERR
fi

# _spawn_env_quote <value> — escape a value for a double-quoted shell context:
# backslash, double quote, dollar and backtick are backslashed; everything
# else (including `&`, `'`, `|` and newlines) is literal inside "...".
_spawn_env_quote() {
  local v="$1"
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  v=${v//\$/\\\$}
  v=${v//\`/\\\`}
  printf '%s' "$v"
}

# _spawn_env_line <NAME> <value> — one `export NAME="<escaped value>"` line.
_spawn_env_line() {
  printf 'export %s="%s"\n' "$1" "$(_spawn_env_quote "$2")"
}

# ── spawn-meta pairing helpers (GitHub #579) ─────────────────────────────────────
# spawn_agent_pre writes CLOSED=0 into the spawn-meta file; spawn_agent_post
# appends CLOSED=1 after its terminal write. The last CLOSED= value wins, so
# no in-place edit is ever needed. A meta file with no CLOSED key at all
# (written by fleetd's phase dispatch, or by a version before this check)
# counts as closed: only an explicit CLOSED=0 is an open bracket.

# _spawn_meta_get <meta_file> <key> — last value of KEY= in the meta file.
_spawn_meta_get() {
  [ -f "$1" ] || return 0
  grep "^${2}=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# _spawn_meta_is_open <meta_file> — 0 when the last CLOSED= value is 0.
_spawn_meta_is_open() {
  [ "$(_spawn_meta_get "$1" CLOSED)" = "0" ]
}

# _spawn_unpaired_warn <log_file> <msg> — stderr + META|spawn-unpaired|warn.
# Warn only: nothing here ever blocks a bracket write.
_spawn_unpaired_warn() {
  echo "spawn-helper: WARNING: $2" >&2
  if [ -n "$1" ]; then
    _plog "$1" "META" "spawn-unpaired" "warn" "$2" || true
  fi
  return 0
}

# ── spawn_write_env ──────────────────────────────────────────────────────────────
# Write extracted CLAUDE.md fields to $(ticket_tmp_dir)/ticket-auto-{TICKET_ID}-env.sh as
# `export NAME="<escaped>"` lines (see _spawn_env_quote). Sub-agents source this
# file to get project context without reading CLAUDE.md independently.
#
# Usage: spawn_write_env TICKET_ID=<id> \
#          REPOS_ROOT=<path> ISSUE_PREFIX=<prefix> BE_SERVICES=<services> \
#          [WIKI_ROOT=<path>] [BE_TEST_CMD=<cmd>] [BE_TEST_RUNNER=<cmd>] [FE_TEST_CMD=<cmd>] \
#          [LOCAL_URL=<url>] [UAT_URL=<url>] [SLACK_CHANNEL=<channel>]
#          [RECORD_ALLOWED=<local,uat>] [RECORD_UAT_SYNTHETIC=<true>] [RECORD_BOARD_URL=<url>]
#            (these three default to the caller's environment when not passed)
#          [BASE_BRANCH=<branch>] [INTEGRATION_BRANCH=<branch>] [TICKET_BRANCH=<branch>]
#          [UAT_POLICY=<per-ticket|epic>] [AUTONOMY=<manual|semi-auto|auto>]
#          [MERGE_POLICY=<manual|on-all-children-done>]
#          [WORKTREE_ROOT=<path>] [TAP_LOG=<pipeline log path>]
#
# Values are escaped for a double-quoted context — sourcing the file
# reproduces each value exactly and never expands or executes it.
spawn_write_env() {
  local TICKET_ID=""
  local REPOS_ROOT=""
  local ISSUE_PREFIX=""
  local BE_SERVICES=""
  local WIKI_ROOT=""
  local BE_TEST_CMD=""
  local BE_TEST_RUNNER=""
  local FE_TEST_CMD=""
  local LOCAL_URL=""
  local UAT_URL=""
  local SLACK_CHANNEL=""
  # Recording settings (ticket-auto-record D2) default to the caller's own
  # environment rather than empty: the router's resume block sources the env
  # file and rewrites it without naming them, and must not drop them.
  local RECORD_ALLOWED="${RECORD_ALLOWED:-}"
  local RECORD_UAT_SYNTHETIC="${RECORD_UAT_SYNTHETIC:-}"
  local RECORD_BOARD_URL="${RECORD_BOARD_URL:-}"
  local BASE_BRANCH=""
  local INTEGRATION_BRANCH=""
  local TICKET_BRANCH=""
  local BRANCH_SOURCE=""
  local TICKET_ENV=""
  local UAT_POLICY=""
  local AUTONOMY=""
  local MERGE_POLICY=""
  local WORKTREE_ROOT=""
  local FROM_PLANNED=""
  local TAP_LOG=""

  # Parse named parameters
  for arg in "$@"; do
    case "$arg" in
    TICKET_ID=*) TICKET_ID="${arg#TICKET_ID=}" ;;
    REPOS_ROOT=*) REPOS_ROOT="${arg#REPOS_ROOT=}" ;;
    ISSUE_PREFIX=*) ISSUE_PREFIX="${arg#ISSUE_PREFIX=}" ;;
    BE_SERVICES=*) BE_SERVICES="${arg#BE_SERVICES=}" ;;
    WIKI_ROOT=*) WIKI_ROOT="${arg#WIKI_ROOT=}" ;;
    BE_TEST_CMD=*) BE_TEST_CMD="${arg#BE_TEST_CMD=}" ;;
    BE_TEST_RUNNER=*) BE_TEST_RUNNER="${arg#BE_TEST_RUNNER=}" ;;
    FE_TEST_CMD=*) FE_TEST_CMD="${arg#FE_TEST_CMD=}" ;;
    LOCAL_URL=*) LOCAL_URL="${arg#LOCAL_URL=}" ;;
    UAT_URL=*) UAT_URL="${arg#UAT_URL=}" ;;
    SLACK_CHANNEL=*) SLACK_CHANNEL="${arg#SLACK_CHANNEL=}" ;;
    RECORD_ALLOWED=*) RECORD_ALLOWED="${arg#RECORD_ALLOWED=}" ;;
    RECORD_UAT_SYNTHETIC=*) RECORD_UAT_SYNTHETIC="${arg#RECORD_UAT_SYNTHETIC=}" ;;
    RECORD_BOARD_URL=*) RECORD_BOARD_URL="${arg#RECORD_BOARD_URL=}" ;;
    BASE_BRANCH=*) BASE_BRANCH="${arg#BASE_BRANCH=}" ;;
    INTEGRATION_BRANCH=*) INTEGRATION_BRANCH="${arg#INTEGRATION_BRANCH=}" ;;
    TICKET_BRANCH=*) TICKET_BRANCH="${arg#TICKET_BRANCH=}" ;;
    BRANCH_SOURCE=*) BRANCH_SOURCE="${arg#BRANCH_SOURCE=}" ;;
    TICKET_ENV=*) TICKET_ENV="${arg#TICKET_ENV=}" ;;
    UAT_POLICY=*) UAT_POLICY="${arg#UAT_POLICY=}" ;;
    AUTONOMY=*) AUTONOMY="${arg#AUTONOMY=}" ;;
    MERGE_POLICY=*) MERGE_POLICY="${arg#MERGE_POLICY=}" ;;
    WORKTREE_ROOT=*) WORKTREE_ROOT="${arg#WORKTREE_ROOT=}" ;;
    FROM_PLANNED=*) FROM_PLANNED="${arg#FROM_PLANNED=}" ;;
    TAP_LOG=*) TAP_LOG="${arg#TAP_LOG=}" ;;
    *)
      echo "spawn_write_env: unknown parameter '$arg'" >&2
      return 1
      ;;
    esac
  done

  if [ -z "$TICKET_ID" ]; then
    echo "spawn_write_env: TICKET_ID is required" >&2
    return 1
  fi

  local env_file _tmp_dir
  env_file=$(ticket_tmp_path "$TICKET_ID" env.sh) || {
    echo "spawn_write_env: no usable scratch dir for ${TICKET_ID}" >&2
    return 1
  }
  _tmp_dir=$(dirname "$env_file")

  # Plugin root (two levels up from this file's own lib/ dir), so
  # persona-select.sh's `${CLAUDE_PLUGIN_ROOT:-$SCRIPT_DIR/..}/personas`
  # resolves correctly regardless of which installed copy of this plugin a
  # headless fleet worker actually runs from — a headless worker has
  # CLAUDE_PLUGIN_ROOT unset otherwise, and both of persona-select.sh's own
  # fallback branches then resolve under the wrong tree (2026-09-10 retro:
  # every APPRAISE/PR-REVIEW agent that run had zero persona injection).
  #
  # The one resolver decides (lib/plugin-root.sh, installed-root-resolution
  # PR B): this file's own tree when it is a checkout, the development root in
  # .plugin-root, else the recorded install. This file usually runs from the
  # shared ~/.claude/skills/lib, whose parent holds no personas/ or config/,
  # so the parent of this file's directory is only the last resort.
  local _plugin_root
  _plugin_root=$(_spawn_env_plugin_root) || _plugin_root=""
  if [ -z "$_plugin_root" ]; then
    _plugin_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
  fi

  # Every value is written as `export NAME="<escaped>"`, escaped for a
  # double-quoted context by _spawn_env_quote (\ " $ ` are backslashed), so
  # sourcing the file reproduces the value byte-for-byte and never expands or
  # executes anything in it (BE-4: the old sed templating corrupted `&` and
  # left `"`/`$(...)` live inside the quotes). The `export NAME="..."` line
  # shape is kept because two readers parse it without sourcing
  # (verify-worktree.sh's REPOS_ROOT lookup, fleetd phase_dispatch.py's
  # _parse_env_file); both unescape the same four characters. A value with a
  # newline still round-trips through `source`, but those line readers will
  # not see it — no field written here is multi-line in practice.
  #
  # The file is built in a mktemp file (mode 0600 from creation, BE-9 — it
  # carries project paths and branch names; it no longer carries
  # LINEAR_API_KEY, #578) and renamed over the target, so it is never
  # world-readable and a pre-planted path is replaced, not written through.
  local _tmp_env
  _tmp_env=$(
    # Two-user deployment: built in control's own temporary folder.
    if wz_on; then mktemp; else mktemp "${_tmp_dir}/.ticket-auto-${TICKET_ID}-env.XXXXXX"; fi
  ) || {
    echo "spawn_write_env: cannot create temp file" >&2
    return 1
  }
  # 0640 with the scratch directory's named owner and group (two users:
  # the other user of the pair reads this file), else 0600 as before.
  chmod "$(ticket_tmp_file_mode 2>/dev/null || echo 600)" "$_tmp_env"

  {
    printf '%s\n' \
      '#!/usr/bin/env bash' \
      '# Auto-generated by spawn-helper.sh — do not edit by hand.' \
      '# Sourced by --from-auto sub-agents to get project context without reading CLAUDE.md.' \
      '# Regenerated fresh each pipeline run by ticket-preamble.sh.'
    _spawn_env_line TICKET_ID "$TICKET_ID"
    _spawn_env_line REPOS_ROOT "$REPOS_ROOT"
    _spawn_env_line ISSUE_PREFIX "$ISSUE_PREFIX"
    _spawn_env_line BE_SERVICES "$BE_SERVICES"
    _spawn_env_line WIKI_ROOT "$WIKI_ROOT"
    _spawn_env_line BE_TEST_CMD "$BE_TEST_CMD"
    _spawn_env_line BE_TEST_RUNNER "$BE_TEST_RUNNER"
    _spawn_env_line FE_TEST_CMD "$FE_TEST_CMD"
    _spawn_env_line LOCAL_URL "$LOCAL_URL"
    _spawn_env_line UAT_URL "$UAT_URL"
    _spawn_env_line SLACK_CHANNEL "$SLACK_CHANNEL"
    _spawn_env_line RECORD_ALLOWED "$RECORD_ALLOWED"
    _spawn_env_line RECORD_UAT_SYNTHETIC "$RECORD_UAT_SYNTHETIC"
    _spawn_env_line RECORD_BOARD_URL "$RECORD_BOARD_URL"
    _spawn_env_line BASE_BRANCH "$BASE_BRANCH"
    # git-ok-begin: comment text written into the env file, not a command
    printf '%s\n' \
      '# Diffs must resolve the base against the remote, never the local ref. On a' \
      '# per-epic branch strategy the local epic ref only advances when someone' \
      '# explicitly fetches, which no pipeline phase does — so `git diff' \
      '# $BASE_BRANCH...` silently attributes a previous ticket'"'"'s commits to this' \
      '# one (WIL-78, 2026-09-10). Consumers computing a diff/merge-base should' \
      '# prefer BASE_REF (after `git fetch origin $BASE_BRANCH`); BASE_BRANCH' \
      '# remains the bare name for push/PR targeting.'
    # git-ok-end
    _spawn_env_line BASE_REF "origin/$BASE_BRANCH"
    _spawn_env_line INTEGRATION_BRANCH "$INTEGRATION_BRANCH"
    _spawn_env_line TICKET_BRANCH "$TICKET_BRANCH"
    # How the base was chosen and the ticket's environment
    # (environment-branches): repo_branch_for_ticket reads both, so an
    # environment repo gets its own branch. REPO_ENV_BRANCHES itself is not
    # written here: every reader takes it from its own environment.
    _spawn_env_line BRANCH_SOURCE "$BRANCH_SOURCE"
    _spawn_env_line TICKET_ENV "$TICKET_ENV"
    _spawn_env_line UAT_POLICY "${UAT_POLICY:-per-ticket}"
    _spawn_env_line AUTONOMY "$AUTONOMY"
    _spawn_env_line MERGE_POLICY "$MERGE_POLICY"
    _spawn_env_line WORKTREE_ROOT "$WORKTREE_ROOT"
    _spawn_env_line FROM_PLANNED "$FROM_PLANNED"
    _spawn_env_line CLAUDE_PLUGIN_ROOT "$_plugin_root"
    # The pipeline log, under its namespaced name (GitHub #575 — never
    # LOG_FILE, which Spring Boot reads as its own log file). Every phase
    # sources this file, so a phase gets the path even from an orchestrator
    # that still passes it some other way.
    if [ -n "$TAP_LOG" ]; then
      _spawn_env_line TAP_LOG "$TAP_LOG"
    fi
    # LINEAR_API_KEY is deliberately NOT written here (GitHub #578). This file
    # lives on disk for up to TICKET_TMP_TTL_MIN, so a secret in it
    # leaks through backups, snapshots and any `cat` of the file. Every
    # consumer already has the key another way: router-spawned subagents
    # inherit the router's process environment (settings.local.json `env`),
    # fleetd workers get it from fleetd's own environment, and linear-api.sh's
    # check_api_key falls back to a project `.env`.
  } >"$_tmp_env" || {
    rm -f "$_tmp_env"
    echo "spawn_write_env: failed writing $env_file" >&2
    return 1
  }

  if wz_on; then
    if ! wz_put_stdin "$env_file" 640 <"$_tmp_env"; then
      rm -f "$_tmp_env"
      echo "spawn_write_env: failed to install $env_file" >&2
      return 1
    fi
    rm -f "$_tmp_env"
  elif ! mv -f "$_tmp_env" "$env_file"; then
    rm -f "$_tmp_env"
    echo "spawn_write_env: failed to install $env_file" >&2
    return 1
  fi

  echo "spawn_write_env: wrote $env_file"

  return 0
}

# ── spawn_agent_pre ──────────────────────────────────────────────────────────────
# Pre-spawn boilerplate: writes the waiting log entry, starts the heartbeat pinger,
# and writes the phase context file. The orchestrator reads the printed "AGENT_PROMPT"
# line and spawns the agent with that prompt.
#
# Usage: spawn_agent_pre PHASE=<phase> STEP=<step> LOG_FILE=<path> \
#          HB_LOG_FILE=<path> CLAUDE_LOG_FILE=<path> TICKET_ID=<id> \
#          SKILL=<skill> [FLAGS=<flags>] [AGENT_TYPE=<subagent_type>] \
#          [INSTRUCTIONS=<instructions>] \
#          [DESCRIPTION=<desc>] [FROM_STEP=<step>] [ATTEMPT=<int>]
#
# Prints to stdout:
#   AGENT_PROMPT=<the full agent spawn prompt>
#   AGENT_TYPE=<the subagent_type to pass to the Agent tool>
# The orchestrator reads both and passes them to the Agent tool. AGENT_TYPE
# defaults to "general-purpose" when the caller omits it — every dispatch
# site SHOULD pass the value from SKILL.md's generated "Agent types" table
# so a phase's tool allowlist and system prompt (agents/*.md) actually bind.
# Every skill this plugin ships (skills/*/). Kept literal because this file is
# also sourced from the synced ~/.claude/skills/lib, which has no skills/
# sibling to list; lib/tests/test-spawn-skill-qualified.sh fails if it drifts.
SPAWN_PLUGIN_SKILLS="adr-gate app-knowledge guidance-extractor nav-hints skill-docs ticket-appraise ticket-appraise-exec ticket-approve ticket-audit ticket-audit-exec ticket-auto ticket-batch-appraise ticket-batch-verify ticket-cancel ticket-create ticket-critique ticket-detect-resume ticket-document ticket-env-check ticket-flow ticket-gate-reconcile ticket-implement ticket-overseer ticket-persona-refresh ticket-plan-review ticket-prescan ticket-pr-iterate ticket-pr-review ticket-qa ticket-record-stitch ticket-reject ticket-reproduce ticket-retro ticket-setup ticket-verify wiki-maintenance wiki-note"

spawn_qualify_skill() {
  # Plugin-qualify a bare name of one of this plugin's skills
  # (/ticket-implement → /ticket-auto-pipeline:ticket-implement). A bare name
  # resolves to a personal ~/.claude/skills/<name> copy first, so a stale copy
  # there would silently shadow the plugin's phase skill (GitHub #569).
  # Qualified names and names this plugin does not ship pass through as-is.
  local s="$1" name
  case "$s" in
  /*:* | /) ;;
  /*)
    name="${s#/}"
    case " $SPAWN_PLUGIN_SKILLS " in *" $name "*) s="/ticket-auto-pipeline:$name" ;; esac
    ;;
  esac
  printf '%s\n' "$s"
}

# _spawn_plugin_root_file — the recorded-root file: SPAWN_PLUGIN_ROOT_FILE,
# else .plugin-root beside this file.
_spawn_plugin_root_file() {
  printf '%s\n' "${SPAWN_PLUGIN_ROOT_FILE:-$(dirname "${BASH_SOURCE[0]}")/.plugin-root}"
}

# _spawn_plugin_root — the root the SessionStart sync recorded in that file,
# or nothing. A symlinked record is ignored. This is where the shared libs
# were synced from, not where the plugin is: only the skill-drift warning
# reads it. Every lookup goes through plugin_root.
_spawn_plugin_root() {
  local _rf _root=""
  _rf=$(_spawn_plugin_root_file)
  if [ -f "$_rf" ] && [ ! -L "$_rf" ]; then
    IFS= read -r _root <"$_rf" 2>/dev/null || true
  fi
  case "$_root" in /*) printf '%s\n' "${_root%/}" ;; esac
  return 0
}

# Load plugin_root from the plugin-root.sh beside this file; rc 1 without it.
_spawn_load_plugin_root() {
  if declare -f plugin_root_file >/dev/null 2>&1; then return 0; fi
  local _pr
  _pr="$(dirname "${BASH_SOURCE[0]}")/plugin-root.sh"
  [ -f "$_pr" ] || return 1
  # shellcheck source=plugin-root.sh
  source "$_pr"
}

# _spawn_env_plugin_root — the plugin folder spawn_write_env hands to a worker
# as CLAUDE_PLUGIN_ROOT: plugin_root's answer, or nothing when the plugin does
# not resolve (the call site then uses this file's own parent). Always
# returns 0.
_spawn_env_plugin_root() {
  _spawn_load_plugin_root || return 0
  plugin_root ticket-auto-pipeline "$(_spawn_plugin_root_file)" || true
  return 0
}

spawn_skill_file() {
  # Absolute path of the plugin's SKILL.md for a /ticket-auto-pipeline:<name>
  # skill, or nothing (GitHub #602). Phase agent types have no Skill tool, so
  # they find a skill's SKILL.md on disk — and a search by name can land on a
  # stale personal ~/.claude/skills/<name>/ copy even when the prompt names
  # the qualified skill. Naming the exact file the plugin ships removes the
  # search.
  #
  # The folder is plugin_root's (lib/plugin-root.sh): this checkout, the
  # development root in .plugin-root, else the recorded install. A .plugin-root
  # that names a cached version is never used (GitHub #915: any session start
  # rewrites it, so a 0.140.0 skill was pinned while 0.142.0 was installed),
  # and neither is a cached folder the install record does not list.
  # skill-ref.sh resolves through the same function, so a skill and its
  # references are one version. CLAUDE_PLUGIN_ROOT itself is unset in
  # Bash-tool context.
  local s="$1" name
  case "$s" in
  /ticket-auto-pipeline:*) name="${s#/ticket-auto-pipeline:}" ;;
  *) return 0 ;;
  esac
  case "$name" in "" | */* | *..*) return 0 ;; esac
  _spawn_load_plugin_root || return 0
  plugin_root_file ticket-auto-pipeline "skills/${name}/SKILL.md" "$(_spawn_plugin_root_file)" || true
  return 0
}

spawn_agent_pre() {
  local PHASE=""
  local STEP=""
  local LOG_FILE=""
  local HB_LOG_FILE=""
  local CLAUDE_LOG_FILE=""
  local TICKET_ID=""
  local SKILL=""
  local FLAGS="--from-auto"
  # The subagent_type the caller must use for the Agent tool spawn — looked
  # up from SKILL.md's generated "Agent types" table (dispatch-table.json's
  # per-step `agent` field is the source of truth). Defaults to
  # general-purpose for any dispatch site that has not been updated to pass
  # it, rather than failing the spawn outright.
  local AGENT_TYPE="general-purpose"
  local INSTRUCTIONS="Follow the skill exactly. Report only the final handoff output."
  local DESCRIPTION=""
  local FROM_STEP=""
  # F10: Router-supplied attempt number for RL episode integrity.
  # The router owns counters (VERIFY_ATTEMPTS, ITERATION, etc.) and
  # injects the current attempt via this param. Agents read it from
  # spawn-meta instead of guessing.
  local ATTEMPT=""

  for arg in "$@"; do
    case "$arg" in
    PHASE=*) PHASE="${arg#PHASE=}" ;;
    STEP=*) STEP="${arg#STEP=}" ;;
    LOG_FILE=*) LOG_FILE="${arg#LOG_FILE=}" ;;
    HB_LOG_FILE=*) HB_LOG_FILE="${arg#HB_LOG_FILE=}" ;;
    CLAUDE_LOG_FILE=*) CLAUDE_LOG_FILE="${arg#CLAUDE_LOG_FILE=}" ;;
    TICKET_ID=*) TICKET_ID="${arg#TICKET_ID=}" ;;
    SKILL=*) SKILL="${arg#SKILL=}" ;;
    FLAGS=*) FLAGS="${arg#FLAGS=}" ;;
    AGENT_TYPE=*) AGENT_TYPE="${arg#AGENT_TYPE=}" ;;
    INSTRUCTIONS=*) INSTRUCTIONS="${arg#INSTRUCTIONS=}" ;;
    DESCRIPTION=*) DESCRIPTION="${arg#DESCRIPTION=}" ;;
    FROM_STEP=*) FROM_STEP="${arg#FROM_STEP=}" ;;
    ATTEMPT=*) ATTEMPT="${arg#ATTEMPT=}" ;;
    *)
      echo "spawn_agent_pre: unknown parameter '$arg'" >&2
      return 1
      ;;
    esac
  done

  # Validate required params
  local missing=""
  [ -z "$PHASE" ] && missing="$missing PHASE"
  [ -z "$STEP" ] && missing="$missing STEP"
  [ -z "$TICKET_ID" ] && missing="$missing TICKET_ID"
  [ -z "$SKILL" ] && missing="$missing SKILL"
  if [ -n "$missing" ]; then
    echo "spawn_agent_pre: missing required parameters:$missing" >&2
    return 1
  fi

  SKILL=$(spawn_qualify_skill "$SKILL")
  ! declare -f log_route_for_ticket >/dev/null 2>&1 || LOG_FILE=$(log_route_for_ticket "$TICKET_ID" "$LOG_FILE")

  # If FROM_STEP is set, append to FLAGS
  if [ -n "$FROM_STEP" ]; then
    FLAGS="$FLAGS --from-step $FROM_STEP"
  fi

  # F10 race-window guard: clear stale stop files from prior phases, then
  # check for external kill signals from the fleet controller.
  # spawn_agent_post() creates pinger and watchdog stop files during normal
  # cleanup (hb_pinger_stop, spawn_watchdog_stop). On the next phase, those
  # stale files would cause a false abort. Remove them first so only files
  # created AFTER this point (genuine fleet kills) trigger the guard.
  local _pinger_stop _watchdog_stop
  _pinger_stop=$(_worker_stop_file "pinger")
  _watchdog_stop=$(_worker_stop_file "watchdog")
  rm -f "$_pinger_stop" "$_watchdog_stop"
  # Yield to widen the race-window guard enough for fleet controller signals
  # to land. The fleet controller polls every 30s — 1ms is invisible to
  # pipeline throughput but makes the window testable.
  sleep 0.01 2>/dev/null || true
  if [ -f "$_pinger_stop" ]; then
    echo "spawn_agent_pre: spawn aborted — external kill detected for ${TICKET_ID}" >&2
    return 1
  fi

  # Stale return guard (GitHub #764). The router hands each agent's return
  # over in ./logs/<TID>-agent-return.txt, one file shared by every phase
  # and attempt. Remove the previous spawn's copy now, so any file
  # router-step.sh post-spawn reads was written after this spawn began. A
  # return the router never wrote then reads as "no result", never as an
  # earlier phase's verdict.
  case "$TICKET_ID" in
  *[!A-Za-z0-9_-]*) ;;
  *) rm -f "./logs/${TICKET_ID}-agent-return.txt" 2>/dev/null || true ;;
  esac

  local phase_lower phase_upper
  phase_lower=$(echo "$STEP" | tr '[:upper:]' '[:lower:]')
  # Normalize phase to uppercase for detect-resume.sh compatibility
  phase_upper=$(echo "$PHASE" | tr '[:lower:]' '[:upper:]')

  # 0. Unpaired-bracket guard (GitHub #579). A still-open spawn-meta for a
  # DIFFERENT phase/step means the previous spawn never reached
  # spawn_agent_post, so its |waiting| line will later be reported as a
  # zombie. Say so now, while the cause is known. A re-run of the same
  # phase/step is a retry of the same bracket, not a break, and stays silent.
  local _pair_meta
  _pair_meta=$(ticket_tmp_path "$TICKET_ID" spawn-meta.txt) || {
    echo "spawn_agent_pre: no usable scratch dir for ${TICKET_ID}" >&2
    return 1
  }
  if [ -f "$_pair_meta" ] && _spawn_meta_is_open "$_pair_meta"; then
    local _prev_phase _prev_step
    _prev_phase=$(_spawn_meta_get "$_pair_meta" PHASE)
    _prev_step=$(_spawn_meta_get "$_pair_meta" STEP)
    if [ "$(echo "$_prev_phase" | tr '[:lower:]' '[:upper:]')" != "$phase_upper" ] ||
      [ "$(echo "$_prev_step" | tr '[:upper:]' '[:lower:]')" != "$phase_lower" ]; then
      _spawn_unpaired_warn "$LOG_FILE" \
        "spawn_agent_pre ${phase_upper}/${phase_lower}: previous ${_prev_phase}/${_prev_step} has no spawn_agent_post"
    fi
  fi

  # 1. Open the bracket: the |waiting| line and the META|model entry.
  # Delegated to phase_bracket_open so the grammar has one writer and two
  # callers, exactly as phase_terminal_write does for the closing half.
  local _model
  _model=$(phase_bracket_open \
    PHASE="$PHASE" STEP="$STEP" TICKET_ID="$TICKET_ID" \
    DESCRIPTION="$DESCRIPTION" LOG_FILE="$LOG_FILE")

  # 1b. Reap any pinger/watchdog left behind by a prior crashed attempt for
  # this ticket BEFORE starting this bracket's own — see spawn_sweep_orphans'
  # docstring (GitHub #364). Runs unconditionally, same as the
  # spawn_agent_post call site: an orphan from a crashed run is exactly the
  # case where this run's own HB_LOG_FILE gate below may still be unset.
  spawn_sweep_orphans "$TICKET_ID" "$LOG_FILE"

  # 2. Start heartbeat pinger and watchdog
  local PINGER_PID=""
  local WATCHDOG_PID=""
  if [ -n "${HB_LOG_FILE:-}" ]; then
    local pinger_stop watchdog_stop
    pinger_stop=$(_worker_stop_file "pinger")
    watchdog_stop=$(_worker_stop_file "watchdog")
    export HB_LOG_FILE="$HB_LOG_FILE"
    hb_heartbeat "orchestrator-waiting" "agent ${phase_lower} launched"
    hb_pinger_start "$pinger_stop"
    PINGER_PID=$!
    spawn_watchdog_start "$watchdog_stop" "$PHASE" 60 "$TICKET_ID"
    WATCHDOG_PID=$!
    # Ledger the disowned helpers so a later run can sweep them if this
    # router never reaches spawn_agent_post.
    _worker_bg_record "$TICKET_ID" "pinger" "$PINGER_PID"
    _worker_bg_record "$TICKET_ID" "watchdog" "$WATCHDOG_PID"
  fi

  # 3. Write phase context file
  if [ -n "$LOG_FILE" ]; then
    echo "${PHASE}|${LOG_FILE}" >"$(dirname "$_pair_meta")/ticket-auto-${TICKET_ID}-ctx.txt"

    # 3b. Create empty agent progress file — agents write single-line status
    # updates here. The watchdog reads it each cycle for agent-progress heartbeats.
    local _prog_file
    _prog_file="$(_worker_progress_file)" || _prog_file=""
    [ -z "$_prog_file" ] || : >"$_prog_file"
  fi

  # 4. Write cl_write handoff
  if [ -n "${CLAUDE_LOG_FILE:-}" ]; then
    local from_info="${FROM_STEP:-fresh}"
    cl_write "$PHASE" "handoff" "info" "ticket=${TICKET_ID} from_step=${from_info}"
  fi

  # 5. Print the agent spawn prompt for the orchestrator to forward
  # Build the env-sourcing prefix. printf '%q' escapes shell metacharacters
  # in path values, preventing command injection if a path contains ";", $(), etc.
  local _q
  _q() { printf '%q' "$1"; }
  # The pipeline log is exported as TAP_LOG, never as LOG_FILE (GitHub
  # #575): Spring Boot maps a LOG_FILE env var to logging.file.name, so any
  # `mvn test` the agent ran appended its application log to the pipeline
  # log. LOG_FILE is still set, unexported (`unset` first drops an inherited
  # export attribute; works in bash and zsh), for prose written before the
  # rename — child processes never see it.
  local env_prefix="export TAP_LOG=$(_q "${LOG_FILE}"); unset LOG_FILE; LOG_FILE=\"\$TAP_LOG\"; export HB_LOG_FILE=$(_q "${HB_LOG_FILE}"); export CLAUDE_LOG_FILE=$(_q "${CLAUDE_LOG_FILE}"); export HUSKY=0; source ~/.claude/skills/lib/heartbeat.sh; export TICKET_TMP_DIR=$(_q "$(dirname "$_pair_meta")"); source ~/.claude/skills/lib/ticket-env.sh $(_q "${TICKET_ID}")"

  # Pin the skill file (GitHub #602) when the installed copy resolves; when it
  # does not, the prompt is unchanged and the agent resolves the name as before.
  local _skill_file _skill_pin="" _sync_root
  _skill_file=$(spawn_skill_file "$SKILL") || _skill_file=""
  # Version drift (GitHub #915): the skill resolved outside the root the libs
  # were synced from, so this session's libs are another version's. Say so.
  _sync_root=$(_spawn_plugin_root)
  if [ -n "$_skill_file" ] && [ -n "$_sync_root" ] && [ -n "$LOG_FILE" ] &&
    [ "${_skill_file#"${_sync_root}"/}" = "$_skill_file" ]; then
    _plog "$LOG_FILE" "META" "skill-drift" "warn" \
      "${SKILL} resolved to ${_skill_file}; synced libs are from ${_sync_root} — restart the session to resync"
  fi
  if [ -n "$_skill_file" ]; then
    _skill_pin=" The skill's instructions are the file ${_skill_file}: read that exact file and follow it, and resolve its relative references/ paths from its directory. Do not use any other copy of this skill, such as ~/.claude/skills/${SKILL#/ticket-auto-pipeline:}/SKILL.md, which may be stale."
  fi

  echo "AGENT_PROMPT=Run ${SKILL} ${TICKET_ID} ${FLAGS}.${_skill_pin} Before starting, run: ${env_prefix}. ${INSTRUCTIONS}"
  echo "AGENT_TYPE=${AGENT_TYPE}"

  # 6. Store spawn metadata for spawn_agent_post
  # SESSION_ID stamps the orchestrator's own session (CLAUDE_CODE_SESSION_ID,
  # present in the env of every running Claude Code session) so the
  # SubagentStart/SubagentStop hooks (token-tracker-start.sh, token-tracker.sh)
  # can match a firing subagent back to THIS spawn by session identity instead
  # of guessing via ls -t across all of /tmp.
  # Mode 0600 (GitHub #619): plog.sh refuses a group/other-writable meta
  # file, and a umask of 002 would otherwise make it group-writable.
  local meta_file="$_pair_meta"
  (umask 077 && : >>"$meta_file") 2>/dev/null || true
  chmod "$(ticket_tmp_file_mode 2>/dev/null || echo 600)" "$meta_file" 2>/dev/null || true
  cat >"$meta_file" <<EOF
PHASE=$PHASE
STEP=$STEP
TICKET_ID=$TICKET_ID
LOG_FILE=$LOG_FILE
HB_LOG_FILE=$HB_LOG_FILE
CLAUDE_LOG_FILE=$CLAUDE_LOG_FILE
PINGER_PID=$PINGER_PID
WATCHDOG_PID=$WATCHDOG_PID
SESSION_ID=${CLAUDE_CODE_SESSION_ID:-}
CLOSED=0
EOF

  # F10: Append ATTEMPT to spawn-meta when router supplies it.
  # The router owns per-phase attempt counters (VERIFY_ATTEMPTS, ITERATION, etc.)
  # and injects the current attempt so agents don't guess.
  if [ -n "$ATTEMPT" ]; then
    echo "ATTEMPT=${ATTEMPT}" >>"$meta_file" || true
  fi

  # 6a. Append MODEL to spawn-meta file (Phase 0 RLVR — model identity recording).
  # The value is the one phase_bracket_open already recorded in the log, so the
  # spawn-meta file and META|model can never name two different models.
  # F6: guard against unwritable /tmp or full disk — must not abort router spawn
  echo "MODEL=${_model}" >>"$meta_file" || true

  return 0
}

# ── phase_bracket_open ───────────────────────────────────────────────────────────
# Opens a phase's bracket: the `{PHASE}|{step}|waiting|` pipeline-log line, and
# the `META|model|info|` entry naming the model that phase will run on.
#
# The mirror of phase_terminal_write, and extracted for the same reason
# (design.md D13, task 4.12): one writer of the line grammar, two callers. The
# router reaches it through spawn_agent_pre; fleetd calls it directly, because
# it forks phases itself and would otherwise leave every bracket unopened —
# which detect-resume.sh, the zombie detector and the OTel exporter all read as
# "this phase never started".
#
# What is deliberately NOT here, because it belongs to the manual path only:
# the heartbeat pinger and watchdog (they exist to prove a *router* is still
# looping while it waits; fleetd knows whether its own child is alive and says
# so from a fact it verified), the spawn-meta write (fleetd's is different —
# it carries SPAWNED_BY and a session id generated before exec, per D15), the
# progress file (read only by that watchdog) and the ctx file (which, since
# tool-error-capture.sh moved to session-id resolution, now has no reader at
# all — it is written and swept and nothing consumes it).
#
# Echoes the resolved model name on stdout so a caller that also records model
# identity elsewhere uses the same value rather than re-reading the env.
#
# Usage: phase_bracket_open PHASE=<phase> STEP=<step> TICKET_ID=<id> \
#          [DESCRIPTION=<text>] [LOG_FILE=<path>] [MODEL=<name>]
phase_bracket_open() {
  local PHASE="" STEP="" TICKET_ID="" DESCRIPTION="" LOG_FILE="" MODEL=""

  local arg
  for arg in "$@"; do
    case "$arg" in
    PHASE=*) PHASE="${arg#PHASE=}" ;;
    STEP=*) STEP="${arg#STEP=}" ;;
    TICKET_ID=*) TICKET_ID="${arg#TICKET_ID=}" ;;
    DESCRIPTION=*) DESCRIPTION="${arg#DESCRIPTION=}" ;;
    LOG_FILE=*) LOG_FILE="${arg#LOG_FILE=}" ;;
    MODEL=*) MODEL="${arg#MODEL=}" ;;
    *)
      echo "phase_bracket_open: unknown parameter '$arg'" >&2
      return 1
      ;;
    esac
  done

  local phase_lower="" phase_upper=""
  [ -n "$STEP" ] && phase_lower=$(echo "$STEP" | tr '[:upper:]' '[:lower:]')
  [ -n "$PHASE" ] && phase_upper=$(echo "$PHASE" | tr '[:lower:]' '[:upper:]')
  phase_upper="${phase_upper:-UNKNOWN}"

  local model="${MODEL:-${ANTHROPIC_MODEL:-unknown}}"

  # No log file: still resolve and echo the model, so a caller can record it.
  if [ -z "$LOG_FILE" ]; then
    printf '%s' "$model"
    return 0
  fi

  # Idempotent on the waiting line: tail-2 check, which allows a retry after a
  # fail but suppresses a back-to-back duplicate. The window is 2 rather than 1
  # because the model line lands immediately after the waiting line, and rather
  # than 3 because a 3-line window reaches back into the previous bracket's
  # terminal and would suppress a legitimate retry.
  local last_lines
  wz_view "$LOG_FILE" || true
  last_lines=$(tail -2 "$_WZ_PATH" 2>/dev/null || true)
  if ! echo "$last_lines" | command grep -q "|${phase_upper}|${phase_lower}|waiting|"; then
    local desc="${DESCRIPTION:-agent for ${TICKET_ID}}"
    _plog "$LOG_FILE" "$phase_upper" "$phase_lower" "waiting" "Agent launched — ${desc}"
  fi

  # META|model. Validate the JSON before appending: an unescaped quote or
  # newline in the model name would otherwise forge a log line, and the log is
  # what every consumer routes on.
  local model_json
  model_json=$(printf '{"phase":"%s","model":"%s"}' "$phase_upper" "$model")
  if ! echo "$model_json" | jq -e . >/dev/null 2>&1; then
    local safe_model
    safe_model=$(printf '%s' "$model" | jq -Rs 'rtrimstr("\n")' 2>/dev/null || echo '"unknown"')
    model_json=$(printf '{"phase":"%s","model":%s}' "$phase_upper" "$safe_model")
  fi
  wz_append "$LOG_FILE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|model|info|${model_json}" || true

  printf '%s' "$model"
  return 0
}

# ── phase_terminal_write ─────────────────────────────────────────────────────────
# Writes a phase's terminal pipeline-log marker — the `{PHASE}|{step}|done|` /
# `|fail|` line that resolves an open bracket — plus the matching heartbeat and
# claude-log entries.
#
# Extracted from spawn_agent_post so that the line grammar has exactly ONE
# writer with two callers (design.md D13). On the manual path the router calls
# spawn_agent_post, which calls this. On the automated path fleetd classifies a
# finished phase itself (D12) and calls this directly, because it bypasses the
# router entirely and the marker would otherwise have no writer at all.
#
# The writer must be a process that OUTLIVES the agent: a crashed, timed-out or
# SIGKILLed agent never writes anything, and those are precisely the cases the
# marker exists to record. That is why this is not the phase skill's job.
#
# Everything spawn_agent_post does around this — stopping the pinger and
# watchdog, reaping helpers, sweeping orphans, reading the spawn-meta file — is
# deliberately NOT here. Those are the manual path's bracket teardown; fleetd
# owns its own worker lifecycle and must not inherit them.
#
# Usage: phase_terminal_write PHASE=<phase> STEP=<step> RESULT=<done|fail> \
#          [MSG=<message>] [VERDICT=<PASS|FAIL|OK|WARN|BLOCK>] \
#          [NEXT_PHASE=<phase>] [FAIL_ACTION=<stop|warn-continue>] \
#          [LOG_FILE=<path>] [HB_LOG_FILE=<path>] [CLAUDE_LOG_FILE=<path>] \
#          [TICKET_ID=<id>] [TICKET_DIR=<path>]
#
# An APPRAISE|appraise|done line carries the complexity score, and the caller's
# MSG is free text an LLM composed, so it is replaced by `complexity-score.sh
# summary <ticket-dir> final` whenever notes.md has a score (issue #769).
# TICKET_DIR, else TICKET_ID (else the id in the log's file name) names the
# ticket. No ticket dir or no score keeps MSG.
#
# PHASE and STEP are normalized here (phase uppercased, step lowercased) rather
# than by the caller, so both callers produce byte-identical lines.

# _phase_gate_stopped_in_bracket <log> <PHASE> — rc 0 when a META|gate-stop|fail
# line follows the phase's last |PHASE|<step>|waiting| line (GitHub #611).
# rc 1 otherwise, including no log or no open bracket.
_phase_gate_stopped_in_bracket() {
  local log="$1" phase="$2"
  [ -n "$log" ] && wz_view "$log" && [ -f "$log" ] || return 1
  awk -F'|' -v p="$phase" '
    $2 == p && $4 == "waiting" { opened = 1; stopped = 0; next }
    opened && $2 == "META" && $3 == "gate-stop" && $4 == "fail" { stopped = 1 }
    END { exit (stopped ? 0 : 1) }
  ' "$_WZ_PATH" 2>/dev/null
}

# _appraise_score_msg <ticket-dir> <ticket-id> <log>: the deterministic
# `final:` score line for the ticket, or nothing (rc 1).
_appraise_score_msg() {
  local dir="$1" tid="$2" log="$3" root matches
  if [ -z "$dir" ]; then
    if [ -z "$tid" ] && [[ "${log##*/}" == *-pipeline.log ]]; then
      tid="${log##*/}"
      tid="${tid%-pipeline.log}"
    fi
    [[ "$tid" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    # Same rule as resolve_ticket_dir (ticket-dir.sh): one `{ID}--slug` dir.
    for root in . "${REPOS_ROOT:-}"; do
      [ -n "$root" ] && [ -d "$root" ] || continue
      matches=$(find "$root" -maxdepth 2 -type d -iregex ".*/${tid}--[a-z0-9-]+$" 2>/dev/null || true)
      [ "$(grep -c . <<<"$matches" || true)" -eq 1 ] || continue
      dir="$matches"
      break
    done
  fi
  [ -n "$dir" ] && [ -f "$dir/notes.md" ] || return 1
  bash "$(dirname "${BASH_SOURCE[0]}")/complexity-score.sh" summary "$dir" final 2>/dev/null
}

phase_terminal_write() {
  local PHASE="" STEP="" RESULT="" MSG="" VERDICT="" NEXT_PHASE=""
  local FAIL_ACTION="" LOG_FILE="" HB_LOG_FILE="" CLAUDE_LOG_FILE=""
  local TICKET_ID="" TICKET_DIR=""

  local arg
  for arg in "$@"; do
    case "$arg" in
    PHASE=*) PHASE="${arg#PHASE=}" ;;
    STEP=*) STEP="${arg#STEP=}" ;;
    RESULT=*) RESULT="${arg#RESULT=}" ;;
    MSG=*) MSG="${arg#MSG=}" ;;
    VERDICT=*) VERDICT="${arg#VERDICT=}" ;;
    NEXT_PHASE=*) NEXT_PHASE="${arg#NEXT_PHASE=}" ;;
    FAIL_ACTION=*) FAIL_ACTION="${arg#FAIL_ACTION=}" ;;
    LOG_FILE=*) LOG_FILE="${arg#LOG_FILE=}" ;;
    HB_LOG_FILE=*) HB_LOG_FILE="${arg#HB_LOG_FILE=}" ;;
    CLAUDE_LOG_FILE=*) CLAUDE_LOG_FILE="${arg#CLAUDE_LOG_FILE=}" ;;
    TICKET_ID=*) TICKET_ID="${arg#TICKET_ID=}" ;;
    TICKET_DIR=*) TICKET_DIR="${arg#TICKET_DIR=}" ;;
    *)
      echo "phase_terminal_write: unknown parameter '$arg'" >&2
      return 1
      ;;
    esac
  done

  case "$VERDICT" in
  "" | PASS | FAIL | OK | WARN | BLOCK) ;;
  *)
    echo "phase_terminal_write: VERDICT must be one of PASS|FAIL|OK|WARN|BLOCK, got '$VERDICT'" >&2
    return 1
    ;;
  esac

  local phase_lower="" phase_upper=""
  [ -n "$STEP" ] && phase_lower=$(echo "$STEP" | tr '[:upper:]' '[:lower:]')
  # Normalize phase to uppercase for detect-resume.sh compatibility
  [ -n "$PHASE" ] && phase_upper=$(echo "$PHASE" | tr '[:lower:]' '[:upper:]')
  phase_upper="${phase_upper:-UNKNOWN}"

  case "$RESULT" in
  done)
    local done_msg="${MSG:-agent done}" score_msg=""
    if [ "$phase_upper" = APPRAISE ] && [ "$phase_lower" = appraise ]; then
      score_msg=$(_appraise_score_msg "$TICKET_DIR" "$TICKET_ID" "$LOG_FILE") || score_msg=""
      [ -z "$score_msg" ] || done_msg="$score_msg"
    fi
    [ -n "$VERDICT" ] && done_msg="${VERDICT} — ${done_msg}"
    if [ -n "${LOG_FILE:-}" ]; then
      # Tail-scoped (not whole-file): a whole-file grep would suppress every
      # done line after the first for loop phases (pr-review iterate, verify
      # retry), where the same PHASE|STEP recurs across brackets. Matches the
      # pre-guard's tail-check semantics (see spawn_agent_pre above).
      local last_line
      wz_view "$LOG_FILE" || true
      last_line=$(tail -1 "$_WZ_PATH" 2>/dev/null || true)
      if grep -q "|$phase_upper|${phase_lower:-unknown}|done|" <<<"$last_line"; then
        : # already written, skip (back-to-back duplicate)
      else
        _plog "$LOG_FILE" "$phase_upper" "${phase_lower:-unknown}" "done" "${done_msg}"
      fi
    fi
    if [ -n "${HB_LOG_FILE:-}" ]; then
      hb_heartbeat "agent-returned" "${phase_lower:-agent} done — ${done_msg}"
      if [ -n "$NEXT_PHASE" ]; then
        hb_heartbeat "phase-transition" "${PHASE:-} → ${NEXT_PHASE}"
      fi
    fi
    if [ -n "${CLAUDE_LOG_FILE:-}" ]; then
      cl_write "$phase_upper" "${phase_lower:-unknown}" "done" "${done_msg}"
    fi
    ;;

  fail)
    local fail_msg="${MSG:-Agent failed}"
    [ -n "$VERDICT" ] && fail_msg="${VERDICT} — ${fail_msg}"
    local fail_action="${FAIL_ACTION:-stop}"
    local suffix=""
    [ "$fail_action" = "warn-continue" ] && suffix=" — continuing"

    if [ -n "${LOG_FILE:-}" ]; then
      local last_line
      wz_view "$LOG_FILE" || true
      last_line=$(tail -1 "$_WZ_PATH" 2>/dev/null || true)
      if grep -q "|$phase_upper|${phase_lower:-unknown}|fail|" <<<"$last_line"; then
        : # already written, skip (back-to-back duplicate)
      else
        _plog "$LOG_FILE" "$phase_upper" "${phase_lower:-unknown}" "fail" "${fail_msg}${suffix}"
      fi
    fi
    if [ -n "${HB_LOG_FILE:-}" ]; then
      hb_heartbeat "agent-returned" "${phase_lower:-agent} failed${suffix}"
    fi
    if [ -n "${CLAUDE_LOG_FILE:-}" ]; then
      local last_hb="unknown"
      [ -n "${HB_LOG_FILE:-}" ] && wz_view "$HB_LOG_FILE" && [ -f "$HB_LOG_FILE" ] &&
        last_hb=$(tail -1 "$_WZ_PATH" 2>/dev/null | cut -d'|' -f2-4 || echo "unknown")
      cl_write "$phase_upper" "context" "fail" "${phase_lower:-agent} agent failed (${fail_action}) — last_hb: ${last_hb}"
      # A META|gate-stop written inside this phase's bracket (after its last
      # |waiting| line) means the agent returned and the stop was a designed
      # gate (e.g. ADVERSARIAL_BLOCKED), not a spawn failure — no hint then,
      # or retro goes hunting for a spawn bug that does not exist (#611).
      if [ "$fail_action" = "stop" ] && ! _phase_gate_stopped_in_bracket "${LOG_FILE:-}" "$phase_upper"; then
        cl_write RETRO hint info "sub-agent spawn failure in $phase_upper phase — check agent isolation, tool availability, and CLAUDE_LOG_FILE export for diagnostics"
      fi
    fi
    ;;

  *)
    echo "phase_terminal_write: RESULT must be 'done' or 'fail', got '$RESULT'" >&2
    return 1
    ;;
  esac

  return 0
}

# _spawn_route_rank <PHASE> <RESULT> <VERDICT> — how far from "advance" a
# claim is: VERIFY done/PASS 0, done with any other verdict 1 (it is still
# written as a `done` line, which no retry counter counts), a result other
# than done 2; PR-REVIEW OK 0, WARN 1, BLOCK (or anything unknown) 2.
_spawn_route_rank() {
  if [ "$1" = "VERIFY" ]; then
    if [ "$2" != "done" ]; then
      echo 2
    elif [ "$3" = "PASS" ]; then
      echo 0
    else
      echo 1
    fi
    return 0
  fi
  case "$3" in
  OK) echo 0 ;;
  WARN) echo 1 ;;
  *) echo 2 ;;
  esac
}

# _spawn_route_enforce — called by spawn_agent_post with its own locals in
# scope (dynamic scoping): reads PHASE/STEP/LOG_FILE and may rewrite
# RESULT/VERDICT. Only the verdict steps route (VERIFY/verify and
# PR-REVIEW/pr-review); pr-iterate, reconcile and every other step pass
# through untouched.
_spawn_route_enforce() {
  local _rp _rs
  _rp=$(echo "${PHASE:-}" | tr '[:lower:]' '[:upper:]')
  _rs=$(echo "${STEP:-}" | tr '[:upper:]' '[:lower:]')
  case "$_rp/$_rs" in
  VERIFY/verify | PR-REVIEW/pr-review) ;;
  *) return 0 ;;
  esac

  local _route="" _r_result="" _r_verdict="" _r_source=""
  if ! declare -f phase_route >/dev/null 2>&1; then
    # shellcheck source=phase-route.sh
    source "$(dirname "${BASH_SOURCE[0]}")/phase-route.sh" 2>/dev/null || true
  fi
  if declare -f phase_route >/dev/null 2>&1; then
    _route=$(phase_route "$_rp" "$LOG_FILE" 2>/dev/null) || _route=""
  fi
  _r_result=$(sed -n 's/^ROUTE_RESULT=//p' <<<"$_route")
  _r_verdict=$(sed -n 's/^ROUTE_VERDICT=//p' <<<"$_route")
  _r_source=$(sed -n 's/^ROUTE_SOURCE=//p' <<<"$_route")
  if [ -z "$_r_result" ] || [ -z "$_r_verdict" ]; then
    # phase-route.sh unavailable: fail closed, never pass.
    if [ "$_rp" = "VERIFY" ]; then
      _r_result=fail _r_verdict=FAIL
    else
      _r_result=done _r_verdict=BLOCK
    fi
    _r_source="route-unavailable"
  fi

  local _claimed _routed
  _claimed=$(_spawn_route_rank "$_rp" "$RESULT" "$VERDICT")
  _routed=$(_spawn_route_rank "$_rp" "$_r_result" "$_r_verdict")
  if [ "$_routed" -gt "$_claimed" ]; then
    _plog "$LOG_FILE" "META" "route-override" "warn" \
      "${_rp}: router claimed ${RESULT}/${VERDICT:-none}, PHASE_RESULT routes ${_r_result}/${_r_verdict} (${_r_source})"
    echo "spawn_agent_post: ${_rp} verdict ${RESULT}/${VERDICT:-none} overridden to ${_r_result}/${_r_verdict} (${_r_source}) — the parsed PHASE_RESULT decides" >&2
    RESULT="$_r_result"
    VERDICT="$_r_verdict"
  fi
  return 0
}

# ── spawn_agent_post ─────────────────────────────────────────────────────────────
# Post-spawn boilerplate: stops the heartbeat pinger and writes the done or fail
# log entry. Call this after the agent returns.
#
# Usage: spawn_agent_post TICKET_ID=<id> RESULT=<done|fail> [MSG=<message>] \
#          [VERDICT=<PASS|FAIL|OK|WARN|BLOCK>] \
#          [NEXT_PHASE=<phase>] [PHASE=<phase>] [STEP=<step>] \
#          [LOOP_BEARING=true]
#
# Or, after calling spawn_agent_pre, the metadata file is auto-read:
# Usage: spawn_agent_post TICKET_ID=<id> RESULT=<done|fail> [MSG=<message>] \
#          [NEXT_PHASE=<phase>]
#
# VERDICT is optional for non-loop phases. When set, it is prepended to MSG as
# a canonical token ("${VERDICT} — ${MSG}") so downstream consumers
# (detect-resume.sh) can grep the token instead of coupling to router free-text
# prose or emoji bytes.
#
# LOOP_BEARING=true marks this phase as participating in a router-managed retry
# loop (VERIFY, PR-REVIEW iterate/reconcile). When set, either VERDICT= must be
# supplied OR MSG= must contain "cycle#" — failing loudly if neither is present.
# This prevents the silent loop-counter freeze that occurs when the router LLM
# omits the free-text token.
spawn_agent_post() {
  local TICKET_ID=""
  local RESULT=""
  local MSG=""
  local VERDICT=""
  local NEXT_PHASE=""
  local LOOP_BEARING="false"
  local PHASE=""
  local STEP=""
  local LOG_FILE=""
  local HB_LOG_FILE=""
  local CLAUDE_LOG_FILE=""

  for arg in "$@"; do
    case "$arg" in
    TICKET_ID=*) TICKET_ID="${arg#TICKET_ID=}" ;;
    RESULT=*) RESULT="${arg#RESULT=}" ;;
    MSG=*) MSG="${arg#MSG=}" ;;
    VERDICT=*) VERDICT="${arg#VERDICT=}" ;;
    NEXT_PHASE=*) NEXT_PHASE="${arg#NEXT_PHASE=}" ;;
    PHASE=*) PHASE="${arg#PHASE=}" ;;
    STEP=*) STEP="${arg#STEP=}" ;;
    LOG_FILE=*) LOG_FILE="${arg#LOG_FILE=}" ;;
    HB_LOG_FILE=*) HB_LOG_FILE="${arg#HB_LOG_FILE=}" ;;
    CLAUDE_LOG_FILE=*) CLAUDE_LOG_FILE="${arg#CLAUDE_LOG_FILE=}" ;;
    LOOP_BEARING=*) LOOP_BEARING="${arg#LOOP_BEARING=}" ;;
    *)
      echo "spawn_agent_post: unknown parameter '$arg'" >&2
      return 1
      ;;
    esac
  done

  # Hard-require VERDICT= or cycle#N in MSG for loop-bearing phases.
  # The router's retry counters (VERIFY_ATTEMPTS, ITERATION, etc.) depend
  # on these tokens to advance. If the router LLM omits the token, the
  # counter silently freezes — defeating the 3-attempt safety cap.
  if [ "$LOOP_BEARING" = "true" ]; then
    if [ -z "$VERDICT" ] && ! grep -q 'cycle#' <<<"$MSG"; then
      echo "spawn_agent_post: LOOP_BEARING=true requires VERDICT=<token> or MSG containing 'cycle#'" >&2
      echo "  Phase: ${PHASE:-unknown}, Step: ${STEP:-unknown}" >&2
      echo "  This prevents silent loop-counter freeze from an omitted verdict token." >&2
      return 1
    fi
  fi

  case "$VERDICT" in
  "" | PASS | FAIL | OK | WARN | BLOCK) ;;
  *)
    echo "spawn_agent_post: VERDICT must be one of PASS|FAIL|OK|WARN|BLOCK, got '$VERDICT'" >&2
    return 1
    ;;
  esac

  # If metadata file exists and explicit params not given, read from it
  local meta_file
  meta_file=$(ticket_tmp_path "$TICKET_ID" spawn-meta.txt) || meta_file=""
  local PINGER_PID=""
  local WATCHDOG_PID=""
  # Pairing state, captured before PHASE is filled from the meta (GitHub #579).
  local _meta_open="" _meta_phase="" _meta_step="" _phase_explicit="${PHASE:+1}"
  local _meta_same="" _own_bracket=""
  if [ -f "$meta_file" ]; then
    _spawn_meta_is_open "$meta_file" && _meta_open=1
    _meta_phase=$(_spawn_meta_get "$meta_file" PHASE)
    _meta_step=$(_spawn_meta_get "$meta_file" STEP)
    # Does the meta describe the bracket an explicit PHASE=/STEP= names?
    if [ -n "$_phase_explicit" ] &&
      [ "$(echo "$_meta_phase" | tr '[:lower:]' '[:upper:]')" = "$(echo "$PHASE" | tr '[:lower:]' '[:upper:]')" ] &&
      { [ -z "$STEP" ] || [ -z "$_meta_step" ] ||
        [ "$(echo "$_meta_step" | tr '[:upper:]' '[:lower:]')" = "$(echo "$STEP" | tr '[:upper:]' '[:lower:]')" ]; }; then
      _meta_same=1
    fi
    # The open meta is this post's own bracket: its helpers are ours to stop
    # (GitHub #910) whether or not the caller named PHASE= explicitly, as
    # router-step.sh inspector-done does.
    if [ -n "$_meta_open" ] && { [ -z "$_phase_explicit" ] || [ -n "$_meta_same" ]; }; then
      _own_bracket=1
    fi
  fi
  if [ -f "$meta_file" ] && { [ -z "$PHASE" ] || [ -n "$_own_bracket" ]; }; then
    while IFS='=' read -r key val; do
      case "$key" in
      PHASE) [ -z "$PHASE" ] && PHASE="$val" ;;
      STEP) [ -z "$STEP" ] && STEP="$val" ;;
      LOG_FILE) [ -z "$LOG_FILE" ] && LOG_FILE="$val" ;;
      HB_LOG_FILE) [ -z "$HB_LOG_FILE" ] && HB_LOG_FILE="$val" ;;
      CLAUDE_LOG_FILE) [ -z "$CLAUDE_LOG_FILE" ] && CLAUDE_LOG_FILE="$val" ;;
      PINGER_PID) [ -z "$PINGER_PID" ] && PINGER_PID="$val" ;;
      WATCHDOG_PID) [ -z "$WATCHDOG_PID" ] && WATCHDOG_PID="$val" ;;
      esac
    done <"$meta_file"
  fi

  if [ -z "$TICKET_ID" ] || [ -z "$RESULT" ]; then
    echo "spawn_agent_post: TICKET_ID and RESULT are required" >&2
    return 1
  fi
  ! declare -f log_route_for_ticket >/dev/null 2>&1 || LOG_FILE=$(log_route_for_ticket "$TICKET_ID" "$LOG_FILE")

  # Pairing checks (GitHub #579). Warn only — nothing here blocks the terminal
  # write, so a duplicate post stays idempotent.
  local _late_warned=""
  if [ -f "$meta_file" ]; then
    local _pu _pl _tail
    _pu=$(echo "$PHASE" | tr '[:lower:]' '[:upper:]')
    _pl=$(echo "$STEP" | tr '[:upper:]' '[:lower:]')
    if [ -z "$_phase_explicit" ] && [ -z "$_meta_open" ]; then
      # PHASE came from a meta whose bracket is already closed. A duplicate
      # post (a retry of the same post) finds that bracket's own terminal
      # followed only by META lines (tokens, phase-result, inspectors...) —
      # silent. A post with no spawn_agent_pre finds another phase's lines
      # after that terminal (the unbracketed agent's own progress), or no
      # terminal at all, and is about to attribute its terminal to the
      # previous phase. Best effort: an unbracketed agent that logged nothing
      # is indistinguishable from a duplicate.
      local _after
      _after=$(awk -F'|' -v p="$_pu" -v s="${_pl:-unknown}" '
        $2 == p && $3 == s && ($4 == "done" || $4 == "fail") { seen = 1; other = 0; next }
        seen && $2 != "META" { other = 1 }
        END { if (!seen) print "none"; else if (other) print "other"; else print "meta" }
      ' "${LOG_FILE:-/dev/null}" 2>/dev/null || true)
      if [ "$_after" != "meta" ]; then
        _spawn_unpaired_warn "${LOG_FILE:-}" \
          "spawn_agent_post read closed spawn-meta ${_pu}/${_pl} — spawn_agent_pre not run for this spawn?"
      fi
    elif [ -n "$_phase_explicit" ] && [ -n "$_meta_open" ] && [ -n "$_meta_phase" ] &&
      [ "$(echo "$_meta_phase" | tr '[:lower:]' '[:upper:]')" != "$_pu" ]; then
      _spawn_unpaired_warn "${LOG_FILE:-}" \
        "spawn_agent_post PHASE=${_pu} but open spawn-meta is ${_meta_phase} — mismatched pre/post"
      _late_warned=1
    fi
  fi

  # Late bracket (GitHub #916). An explicit PHASE= whose spawn-meta is another
  # bracket (or absent) means spawn_agent_pre never ran for this spawn, so the
  # log has no |waiting| line for the terminal about to be written, and
  # phase-route / detect-resume find no bracket. Open it now, flagged —
  # unless the log already has the bracket open, or this is a duplicate post
  # (its terminal followed only by META lines), so a retry never leaves a
  # dangling |waiting| line.
  if [ -n "$_phase_explicit" ] && [ -z "$_meta_same" ] && [ -n "${LOG_FILE:-}" ]; then
    local _lu _ll _dup
    _lu=$(echo "$PHASE" | tr '[:lower:]' '[:upper:]')
    _ll=$(echo "${STEP:-}" | tr '[:upper:]' '[:lower:]')
    # open: the log already holds this bracket's |waiting| line; dup: its
    # terminal followed only by META lines; late: neither.
    _dup=$(awk -F'|' -v p="$_lu" -v s="${_ll:-unknown}" '
      $2 == p && $3 == s && $4 == "waiting" { st = "open"; next }
      $2 == p && $3 == s && ($4 == "done" || $4 == "fail") { st = "dup"; next }
      st == "dup" && $2 != "META" { st = "late" }
      END { print (st == "" ? "late" : st) }
    ' "$LOG_FILE" 2>/dev/null || true)
    if [ "$_dup" = "late" ]; then
      phase_bracket_open PHASE="$PHASE" STEP="${STEP:-}" TICKET_ID="$TICKET_ID" \
        DESCRIPTION="opened late by spawn_agent_post" LOG_FILE="$LOG_FILE" >/dev/null || true
      [ -n "$_late_warned" ] ||
        _spawn_unpaired_warn "$LOG_FILE" \
          "spawn_agent_post ${_lu}/${_ll}: no spawn_agent_pre for this spawn — bracket opened late"
    fi
  fi

  # PHASE/STEP normalization deliberately lives in phase_terminal_write, not
  # here: both callers of that helper must produce byte-identical log lines,
  # so the rule has one home.

  # Stop watchdog and heartbeat pinger
  if [ -n "${HB_LOG_FILE:-}" ]; then
    local watchdog_stop pinger_stop
    watchdog_stop=$(_worker_stop_file "watchdog")
    pinger_stop=$(_worker_stop_file "pinger")
    spawn_watchdog_stop "$watchdog_stop"
    hb_pinger_stop "$pinger_stop"

    # Truncate agent progress file — agent has returned
    local _prog_file_post
    _prog_file_post="$(_worker_progress_file)" || _prog_file_post=""
    if [ -n "$_prog_file_post" ] && wz_on; then
      # The agent's file: control removes it and never writes in it.
      wz_rm "$_prog_file_post" || true
    else
      [ -z "$_prog_file_post" ] || : >"$_prog_file_post"
    fi
  fi

  # Stop this bracket's own pinger and watchdog now (GitHub #910). The stop
  # files above only end them at their next wake-up, 60-90s away, which left
  # them for spawn_sweep_orphans below (or the next pre's) to reap as
  # "orphans" on every bracket. Ledger-gated: only helpers spawn_agent_pre
  # recorded are signalled.
  if [ -n "$_own_bracket" ]; then
    _spawn_stop_own_helpers "$TICKET_ID" "$PINGER_PID" "$WATCHDOG_PID"
  fi

  # Sweep helpers left running by any earlier bracket for this ticket whose
  # router died before reaching this point. Runs unconditionally — an orphan
  # from a crashed run is exactly the case where HB_LOG_FILE may be unset here.
  spawn_sweep_orphans "$TICKET_ID" "$LOG_FILE"

  # Seam audit Track 0.2: a VERIFY / PR-REVIEW verdict step routes on the
  # parsed PHASE_RESULT (lib/phase-route.sh), never on the router model's
  # reading of the agent's prose. The router's own claim may only be the more
  # conservative one: bash downgrades it (logging META|route-override), never
  # upgrades it. A missing or invalid PHASE_RESULT routes VERIFY to FAIL and
  # PR-REVIEW to BLOCK. Keyed on PHASE/STEP alone — never on a flag the
  # router passes, so the router cannot opt out. Manual-router path only —
  # fleetd calls phase_terminal_write directly with its own classify_phase
  # outcome.
  if [ -n "${LOG_FILE:-}" ]; then
    _spawn_route_enforce
  fi

  phase_terminal_write \
    PHASE="$PHASE" \
    STEP="$STEP" \
    RESULT="$RESULT" \
    MSG="$MSG" \
    VERDICT="$VERDICT" \
    NEXT_PHASE="$NEXT_PHASE" \
    FAIL_ACTION="${FAIL_ACTION:-stop}" \
    LOG_FILE="${LOG_FILE:-}" \
    HB_LOG_FILE="${HB_LOG_FILE:-}" \
    CLAUDE_LOG_FILE="${CLAUDE_LOG_FILE:-}" \
    TICKET_ID="$TICKET_ID" || return 1

  # Meta file persists until next spawn_agent_pre overwrites it.
  # This allows duplicate spawn_agent_post calls to read PHASE/STEP
  # for idempotency guard tail-checks.
  # CLOSED=1 (appended; last value wins) lets the next pre/post tell a
  # finished bracket from an open one (GitHub #579). Only the bracket this
  # post actually closed is marked: an explicit PHASE= for a different phase
  # than the open meta leaves that meta open.
  if [ -f "$meta_file" ] && [ -n "$_meta_open" ] &&
    { [ -z "$_phase_explicit" ] ||
      [ "$(echo "$_meta_phase" | tr '[:lower:]' '[:upper:]')" = "$(echo "$PHASE" | tr '[:lower:]' '[:upper:]')" ]; }; then
    wz_append_own "$meta_file" "CLOSED=1" 2>/dev/null || true
  fi

  return 0
}

# ── spawn_capture ────────────────────────────────────────────────────────────────
# Wrapper around capture_agent_result that reads metadata if available.
#
# Usage (preferred — injection-safe):
#   spawn_capture TICKET_ID=<id> PHASE=<phase> RESULT_FILE=<path> [ATTEMPT=<n>]
# Usage (legacy — inline string):
#   spawn_capture TICKET_ID=<id> PHASE=<phase> RESULT="<agent output>" [ATTEMPT=<n>]
#
# RESULT_FILE is preferred because the router's model composes this command line:
# an agent return containing `"`, `$`, backticks or `$(...)` interpolated into a
# double-quoted RESULT= argument is truncated at best and evaluated at worst.
# Call sites write the return through a quoted heredoc first, then pass the path.
# RESULT_FILE wins if both are supplied.
spawn_capture() {
  # Source capture-transcript.sh if capture_agent_result is not already loaded.
  # spawn-helper.sh is sourced from multiple contexts; capture-transcript.sh may
  # not be in the calling chain. The guard prevents 22 exit-127 errors per run.
  if ! command -v capture_agent_result >/dev/null 2>&1; then
    source "${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/capture-transcript.sh" 2>/dev/null || true
  fi
  # Fall back to this lib's own copy (a checkout with no synced skills lib,
  # e.g. CI): without it nothing is captured and VERIFY/PR-REVIEW route on no
  # verdict.
  if ! command -v capture_agent_result >/dev/null 2>&1; then
    source "$(dirname "${BASH_SOURCE[0]}")/capture-transcript.sh" 2>/dev/null || true
  fi

  local TICKET_ID=""
  local PHASE=""
  local RESULT=""
  local RESULT_FILE=""
  local ATTEMPT=""

  for arg in "$@"; do
    case "$arg" in
    TICKET_ID=*) TICKET_ID="${arg#TICKET_ID=}" ;;
    PHASE=*) PHASE="${arg#PHASE=}" ;;
    RESULT_FILE=*) RESULT_FILE="${arg#RESULT_FILE=}" ;;
    RESULT=*) RESULT="${arg#RESULT=}" ;;
    ATTEMPT=*) ATTEMPT="${arg#ATTEMPT=}" ;;
    *)
      echo "spawn_capture: unknown parameter '$arg'" >&2
      return 1
      ;;
    esac
  done

  if [ -z "$TICKET_ID" ] || [ -z "$PHASE" ]; then
    echo "spawn_capture: TICKET_ID and PHASE are required" >&2
    return 1
  fi

  # File hand-off: read the return as data. Never eval, never re-quote.
  if [ -n "$RESULT_FILE" ]; then
    if ! wz_view "$RESULT_FILE" || [ ! -f "$RESULT_FILE" ]; then
      echo "spawn_capture: RESULT_FILE '$RESULT_FILE' does not exist" >&2
      return 1
    fi
    RESULT=$(cat -- "$_WZ_PATH")
  fi

  # capture_agent_result requires kebab-case; call sites pass the uppercase
  # PHASE used elsewhere in the router (e.g. IMPLEMENT, PR-REVIEW).
  local phase_lower
  phase_lower=$(echo "$PHASE" | tr '[:upper:]' '[:lower:]')

  if [ -n "${ATTEMPT:-}" ]; then
    capture_agent_result "$TICKET_ID" "$phase_lower" "${RESULT:-}" "$ATTEMPT"
  else
    capture_agent_result "$TICKET_ID" "$phase_lower" "${RESULT:-}"
  fi
}

# ── spawn_watchdog_start ─────────────────────────────────────────────────────────
# Backgrounds a watchdog heartbeat loop that emits hb_heartbeat entries every 60s
# while the orchestrator waits for a sub-agent. Uses a stop-file to signal shutdown.
#
# Exit conditions (checked each iteration, in order):
#   1. $stop_file exists — cooperative shutdown (spawn_agent_post ran normally).
#   2. $stop_file's directory is gone — workspace torn down; nothing left to
#      watch and no stop file will ever appear here again.
#   3. $FLEET_WORKER_PID is set and no longer alive (`kill -0` fails), or the
#      pid was recycled to an unrelated process (start-ticks mismatch) — the
#      worker crashed without ever touching $stop_file. This is the fix for
#      the watchdog outliving its worker and reporting a false pulse to
#      detect_stalls; see worker-reap-recovery.
#   4. The bounded iteration cap is reached — the fallback for runs where
#      $FLEET_WORKER_PID is unset, and the backstop for the zombie window
#      (`kill -0` succeeds for a reaped-but-not-yet-waited child).
#
# $$ is deliberately NOT used as the liveness check. This function runs
# inside a Bash *tool call* whose own shell exits within seconds of the call
# returning — a `kill -0 $$` guard would kill the watchdog almost
# immediately and remove heartbeats entirely. $FLEET_WORKER_PID (stamped by
# fleetd's spawn_worker into the worker's environment before exec) is the
# correct handle: it is inherited by this subshell and names the actual
# worker process, not the transient tool-call shell.
#
# Same-PID-namespace requirement: the pid comparison above only holds
# because fleetd fork()s the worker into its own pid namespace. If a worker
# were ever spawned into a new namespace (`unshare --pid`, a per-ticket
# container, a systemd unit with PIDMode), the child's own getpid() would
# be meaningless outside that namespace and this check would break INTO
# always-alive — today's exact bug — rather than simply failing safe.
#
# Usage: spawn_watchdog_start <stop_file> <phase_label> [sleep_secs=60] [ticket_id]
spawn_watchdog_start() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0

  local stop_file="$1"
  local phase_label="${2:-unknown}"
  local sleep_secs="${3:-60}"
  local ticket_id="${4:-}"
  local stop_dir
  stop_dir=$(dirname "$stop_file")
  # Captured once at start — inherited from the worker's own environment and
  # constant for the life of this watchdog.
  local worker_pid="${FLEET_WORKER_PID:-}"
  local worker_start_ticks="${FLEET_WORKER_START_TICKS:-}"
  local max_iterations="${FLEET_WATCHDOG_MAX_ITERATIONS:-720}"

  wz_rm "$stop_file"

  (
    set +e
    local iterations=0
    while true; do
      sleep "$sleep_secs"
      [ -f "$stop_file" ] && break
      # The stop file's directory is gone (workspace torn down) — nothing
      # left to watch, and no stop file will ever appear here again. Exit
      # rather than spin until the process table fills up.
      [ -d "$stop_dir" ] || break
      if [ -n "$worker_pid" ]; then
        if ! kill -0 "$worker_pid" 2>/dev/null; then
          break
        fi
        # PID-reuse guard: `kill -0` succeeds for any live process holding
        # this pid, including one the kernel recycled it to after the
        # original worker exited. Compare the /proc start-time ticks
        # stamped at spawn against the current occupant's.
        if [ -n "$worker_start_ticks" ] && [ -r "/proc/$worker_pid/stat" ]; then
          local _current_ticks
          _current_ticks=$(awk '{print $22}' "/proc/$worker_pid/stat" 2>/dev/null)
          if [ -n "$_current_ticks" ] && [ "$_current_ticks" != "$worker_start_ticks" ]; then
            break
          fi
        fi
      fi
      iterations=$((iterations + 1))
      [ "$iterations" -ge "$max_iterations" ] && break
      hb_heartbeat "watchdog" "alive" "waiting for ${phase_label} agent" || true
      # Read agent progress file — if non-empty, emit as agent-progress heartbeat
      if [ -n "$ticket_id" ]; then
        local prog_file
        prog_file=$(_worker_progress_file "$ticket_id" 2>/dev/null) || prog_file=""
        if [ -n "$prog_file" ] && [ -f "$prog_file" ] && [ -s "$prog_file" ]; then
          local prog_content
          prog_content=$(head -1 "$prog_file" 2>/dev/null || true)
          [ -n "$prog_content" ] && hb_heartbeat "agent-progress" "${prog_content}" || true
        fi
      fi
    done
  ) >/dev/null 2>&1 &
  disown
}

# ── spawn_watchdog_stop ──────────────────────────────────────────────────────────
# Stops the watchdog background process by creating its stop file.
# Args: stop_file
spawn_watchdog_stop() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  wz_stop "$1"
}
