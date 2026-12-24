#!/usr/bin/env bash
# Once-per-ticket preamble — everything ticket-auto establishes before the
# first phase agent runs (its Step 0.1 is one call to this file; fleetd calls
# it once per phase), as one deterministic entrypoint.
#
# Why this exists (design.md D17, task 4.10). fleetd dispatches *individual
# phases*. Every phase skill assumes an operating environment it never builds
# itself: an env file to source, a pipeline log with a schema line, a resolved
# branch decision, a validated Linear team. On the manual path the router's
# prose establishes all of it; on the automated path nothing did.
#
# It is bash and not Python for the reason D13 gave for the terminal marker:
# a second implementation is a second authority. The env-file grammar
# (spawn_write_env), the branch precedence chain (branch-resolve.sh), the
# gate-stop codes and the log line format already exist here. fleetd calls
# this; it does not restate it.
#
# Three decisions are embedded and are not mechanics:
#
#   * **Branch context is resolved once and thereafter rehydrated, never
#     re-resolved.** `META|branch-context` is the record. Re-running
#     resolve_branch_context on a restart re-reads the parent epic from
#     Linear, and an epic whose directive changed mid-ticket would silently
#     move the pipeline's target branch between two phases of one ticket —
#     half the work on one branch, half on another, with nothing in the log
#     saying so. A recorded decision is the decision.
#
#   * **Everything here is idempotent, because a fleetd restart mid-ticket
#     re-enters it.** The preamble is not "run at the start"; it is "run
#     before each dispatch, cheap and unchanging after the first". Every
#     write is either guarded by a grep for its own prior output or
#     regenerates a file byte-identically.
#
#   * **Preflight failure is fatal, prescan failure is not.** A rejected
#     Linear key means every flow.sh call in the ticket will fail one at a
#     time, deep inside phases; failing here costs one exit code instead.
#     Prescan is an optimisation and is deliberately not part of this file.
#
# -u (nounset) intentionally omitted, matching spawn-helper.sh: Claude Code
# shell snapshots inject ZSH_VERSION references that trip it.
set -eo pipefail

_TP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Shared scripts re-sync (lib/lib-sync-check.sh), before any other lib is
# sourced. A plugin updated and reloaded inside a running session fires no
# SessionStart, so ~/.claude/skills/lib can still hold the old version's
# scripts. Only for a preamble that runs from the synced dir or the plugin
# cache: a checkout (a developer, the test suite) never syncs anything.
# Executed: after a sync attempt this file may have been rewritten under bash,
# so it re-execs itself once (_TP_LIB_SYNC_REEXEC stops a second time) and the
# run goes on with the fresh scripts. Sourced: sync only, never exec. The whole
# block is one `if`, which bash reads in full before it runs any of it.
# Fail-open; TICKET_LIB_SYNC_CHECK=off disables it.
if [ "${TICKET_LIB_SYNC_CHECK:-}" != "off" ] && [ -z "${_TP_LIB_SYNC_REEXEC:-}" ] &&
  [ -f "$_TP_LIB_DIR/lib-sync-check.sh" ]; then
  _tp_ls_here="$(cd "$_TP_LIB_DIR" 2>/dev/null && pwd -P || true)"
  _tp_ls_synced="$(cd "$HOME/.claude/skills/lib" 2>/dev/null && pwd -P || true)"
  _tp_ls_cache="$(cd "$HOME/.claude/plugins/cache" 2>/dev/null && pwd -P || true)"
  _tp_ls_run=""
  if [ -n "$_tp_ls_here" ] && [ "$_tp_ls_here" = "$_tp_ls_synced" ]; then _tp_ls_run=1; fi
  if [ -n "$_tp_ls_cache" ]; then
    case "$_tp_ls_here/" in "$_tp_ls_cache"/*) _tp_ls_run=1 ;; esac
  fi
  if [ -n "$_tp_ls_run" ]; then
    # shellcheck source=/dev/null
    source "$_TP_LIB_DIR/lib-sync-check.sh" 2>/dev/null || true
    if declare -f lib_sync_ensure >/dev/null 2>&1; then
      lib_sync_ensure || true
      if [ "${LIB_SYNC_RESULT:-}" = "synced" ]; then
        export _TP_LIB_SYNC_NOTE="re-synced shared scripts ${LIB_SYNC_FROM} -> ${LIB_SYNC_TO}"
      fi
      if [ -n "${LIB_SYNC_ATTEMPTED:-}" ] && [ "${BASH_SOURCE[0]}" = "${0}" ]; then
        export _TP_LIB_SYNC_REEXEC=1
        exec bash "$0" "$@"
      fi
    fi
  fi
fi

# heartbeat.sh provides _plog, _iso_now, hb_* and cl_init. Guarded so a test
# harness can pre-load mocks.
if ! declare -f _plog >/dev/null 2>&1; then
  [ -f "$_TP_LIB_DIR/heartbeat.sh" ] && source "$_TP_LIB_DIR/heartbeat.sh"
fi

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
    wz_ensure() { _wz_absent "$1" && touch "$1"; }
    wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# claude_md_field — the one CLAUDE.md field grammar (see _tp_context_field).
source "$_TP_LIB_DIR/claude-md-field.sh"

# record_enabled / record_allowed_parse — the recording flag's one reader and
# the RECORD_ALLOWED grammar (ticket-auto-record D1/D2).
source "$_TP_LIB_DIR/record.sh"

# session_single_flight_claim — one ticket run per Claude Code session (#904).
source "$_TP_LIB_DIR/session-single-flight.sh"
# autonomy.sh: the one mode reader (the 0.6 tail compares against it).
source "$_TP_LIB_DIR/autonomy.sh"

# ── Exit codes ────────────────────────────────────────────────────────────────
# Distinct per failure so fleetd routes on the code rather than on stderr text.
#
# 1 is deliberately left as the generic "called wrong" code that bash hands out
# for free, and it is deliberately NOT the gate-stop. Overloading 1 would make a
# caller's typo indistinguishable from a malformed branch directive — and the
# gate-stop is the one outcome here that writes a durable verdict onto a real
# ticket. The code that does that has to mean only that.
TP_USAGE=1 # bad arguments — a bug in the caller, not the ticket
TP_OK=0
TP_BRANCH_DIRECTIVE_INVALID=2 # gate-stop already written to the pipeline log
TP_BRANCH_RESOLVE_FAILED=3    # API error or malformed result — not a gate-stop
TP_LINEAR_CONFIG_INVALID=4    # team states/labels do not match the state machine
TP_LINEAR_AUTH_FAILED=5       # key unset or rejected
TP_ENV_WRITE_FAILED=6         # the env file could not be written — never spawn
TP_SESSION_BUSY=7             # manual router: this session already runs another ticket (#904)

# The project-context fields spawn_write_env carries and every phase reads.
# Order is the order they are emitted in; it has no other meaning.
_TP_CONTEXT_FIELDS="REPOS_ROOT ISSUE_PREFIX BE_SERVICES WIKI_ROOT BE_TEST_CMD BE_TEST_RUNNER FE_TEST_CMD LOCAL_URL UAT_URL SLACK_CHANNEL RECORD_ALLOWED RECORD_UAT_SYNTHETIC RECORD_BOARD_URL"

# ── Project context ───────────────────────────────────────────────────────────

# Read one project-context field. Precedence: process env → CLAUDE.md.
#
# Env first because fleetd's own configuration is the more specific statement:
# an operator who exported REPOS_ROOT for the daemon meant it for the tickets
# the daemon runs. The CLAUDE.md grammar (`KEY = value`, `KEY: value`, either
# side optionally backticked) is lib/claude-md-field.sh's claude_md_field —
# the same function env-check.sh and resolve_uat_url call, so /ticket-env-check
# and the preamble cannot disagree about what a project declares.
# _tp_last_version_field <log> — the ticket_auto value of the log's last
# META|version line, or nothing (no log, no such line, null, not JSON).
_tp_last_version_field() {
  local _line=""
  wz_view "${1:-}" && [ -f "${1:-}" ] || return 0
  _line=$(grep '^[^|]*|META|version|info|' "$_WZ_PATH" 2>/dev/null | tail -1) || _line=""
  [ -n "$_line" ] || return 0
  printf '%s\n' "${_line#*|META|version|info|}" | jq -r '.ticket_auto // empty' 2>/dev/null || true
  return 0
}

_tp_context_field() {
  local varname="$1" project_dir="${2:-$PWD}"

  local from_env="${!varname:-}"
  if [ -n "$from_env" ]; then
    printf '%s' "$from_env"
    return 0
  fi

  claude_md_field "$project_dir/CLAUDE.md" "$varname" || true
}

# _tp_open_blockers <TID> <logs dir> <repos root>
# Prints the ticket's `blocked_by` ids that are not done by
# ticket_pipeline_merge_state (the rule fleet dispatch uses), comma-separated,
# or nothing. Nothing also when the manifest cannot be read: a warning is
# never a guess. Runs in a subshell, so manifest-read.sh and REPOS_ROOT stay
# out of the caller. Ids that are not plain ticket ids are skipped.
_tp_open_blockers() {
  local tid="$1" logs_dir="$2" repos_root="$3"
  [ -n "$repos_root" ] && [ -f "$_TP_LIB_DIR/manifest-read.sh" ] || return 0
  (
    export REPOS_ROOT="$repos_root"
    # shellcheck source=manifest-read.sh
    source "$_TP_LIB_DIR/manifest-read.sh" 2>/dev/null || exit 0
    _json=$(get_ticket_manifest_field "$tid" blocked_by 2>/dev/null) || exit 0
    [ -n "$_json" ] || exit 0
    _open=""
    while IFS= read -r _b; do
      [[ "$_b" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]] || continue
      ticket_pipeline_merge_state "$_b" "$logs_dir" >/dev/null 2>&1 && continue
      _open="${_open:+${_open},}${_b}"
    done < <(printf '%s\n' "$_json" | jq -r '.[]? | strings' 2>/dev/null)
    printf '%s' "$_open"
  )
}

# Emit `KEY=value` lines for every project-context field.
# Usage: ticket_preamble_project_context [PROJECT_DIR]
ticket_preamble_project_context() {
  local project_dir="${1:-$PWD}" field value
  for field in $_TP_CONTEXT_FIELDS; do
    value="$(_tp_context_field "$field" "$project_dir")"
    printf '%s=%s\n' "$field" "$value"
  done
}

# ── Preflight ─────────────────────────────────────────────────────────────────

# Locate workflow.json (formerly state-machine.json — see
# tracker-event-vocabulary-and-emitter Section 4): monorepo layout first,
# then the installed skill, then the plugin cache. Same cascade
# validate-linear-config.sh is found by.
_tp_state_machine() {
  local cand
  # Script root (FLEET_SCRIPT_ROOT, fleet-controller): only the copies beside
  # this file's own lib folder are read. No home copy, no installed plugin.
  # "In the script root" means: this file's own folder is
  # <FLEET_SCRIPT_ROOT>/lib, by physical path. A copy run from any other
  # folder (the home folder, an installed plugin, a checkout) ignores the
  # setting, so a fleetd worker that inherits it reads what it read before.
  local _sr=""
  [ -z "${FLEET_SCRIPT_ROOT:-}" ] || _sr=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/lib" 2>/dev/null && pwd -P) || _sr=""
  [ -z "$_sr" ] || [ "$_sr" = "$(CDPATH="" cd -P -- "$_TP_LIB_DIR" 2>/dev/null && pwd -P)" ] || _sr=""
  if [ -n "$_sr" ]; then
    for cand in \
      "$_TP_LIB_DIR/../skills/ticket-flow/workflow.json" \
      "$_TP_LIB_DIR/../ticket-flow/workflow.json"; do
      [ -f "$cand" ] && {
        printf '%s' "$cand"
        return 0
      }
    done
    echo "preamble: ticket-flow/workflow.json not found beside $_TP_LIB_DIR; this script runs from the script root (FLEET_SCRIPT_ROOT), so the home folder and the installed plugin are not read" >&2
    return 0
  fi
  for cand in \
    "$_TP_LIB_DIR/../skills/ticket-flow/workflow.json" \
    "$_TP_LIB_DIR/../ticket-flow/workflow.json" \
    "$HOME/.claude/skills/ticket-flow/workflow.json"; do
    [ -f "$cand" ] && {
      printf '%s' "$cand"
      return 0
    }
  done
  declare -f tap_cache_find >/dev/null 2>&1 ||
    source "$_TP_LIB_DIR/plugin-cache.sh" 2>/dev/null || true
  tap_cache_find ticket-auto-pipeline skills/ticket-flow/workflow.json 2>/dev/null || true
}

_tp_validate_script() {
  local cand
  # In the script root (see _tp_state_machine): the root's copy, or nothing.
  local _sr=""
  [ -z "${FLEET_SCRIPT_ROOT:-}" ] || _sr=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/lib" 2>/dev/null && pwd -P) || _sr=""
  [ -z "$_sr" ] || [ "$_sr" = "$(CDPATH="" cd -P -- "$_TP_LIB_DIR" 2>/dev/null && pwd -P)" ] || _sr=""
  if [ -n "$_sr" ]; then
    cand="${_sr%/lib}/ticket-flow/validate-linear-config.sh"
    if [ -f "$cand" ]; then
      printf '%s' "$cand"
    else
      echo "preamble: $cand not found; this script runs from the script root (FLEET_SCRIPT_ROOT), so the home folder and the installed plugin are not read" >&2
    fi
    return 0
  fi
  for cand in \
    "$_TP_LIB_DIR/../skills/ticket-flow/validate-linear-config.sh" \
    "$HOME/.claude/skills/ticket-flow/validate-linear-config.sh"; do
    [ -f "$cand" ] && {
      printf '%s' "$cand"
      return 0
    }
  done
  declare -f tap_cache_find >/dev/null 2>&1 ||
    source "$_TP_LIB_DIR/plugin-cache.sh" 2>/dev/null || true
  tap_cache_find ticket-auto-pipeline skills/ticket-flow/validate-linear-config.sh 2>/dev/null || true
}

# Validate the Linear team config and the API key.
#
# The config check is sentinel-cached on the state machine's hash: it is a
# dozen API calls that can only change when workflow.json does. The key
# check is not cached — a revoked token is exactly the kind of thing that
# changes between two runs, and it is one call.
#
# Usage: ticket_preamble_preflight
# Prints the resolved team id on stdout when it resolved one.
ticket_preamble_preflight() {
  local sentinel_dir="${TICKET_FLOW_STATE_DIR:-$HOME/.claude/state/ticket-flow}"
  local sm sm_hash team_id sentinel teams team_count me

  sm="$(_tp_state_machine)"
  [ -n "$sm" ] || {
    echo "preamble: workflow.json not found" >&2
    return $TP_LINEAR_CONFIG_INVALID
  }
  sm_hash="$(sha256sum "$sm" | cut -d' ' -f1)"

  team_id="${LINEAR_TEAM_ID:-}"
  if [ -z "$team_id" ]; then
    teams="$(bash -c 'source "$1"; linear_graphql "$2"' bash "$_TP_LIB_DIR/linear-api.sh" '{"query":"query{teams{nodes{id name}}}"}' 2>/dev/null || true)"
    team_count="$(echo "$teams" | jq '.data.teams.nodes | length' 2>/dev/null || true)"
    if ! [[ "$team_count" =~ ^[0-9]+$ ]]; then
      echo "preamble: Linear teams query failed — check LINEAR_API_KEY and connectivity" >&2
      return $TP_LINEAR_AUTH_FAILED
    fi
    if [ "$team_count" -ne 1 ]; then
      echo "preamble: $team_count Linear teams visible — set LINEAR_TEAM_ID" >&2
      return $TP_LINEAR_CONFIG_INVALID
    fi
    team_id="$(echo "$teams" | jq -r '.data.teams.nodes[0].id')"
  fi

  sentinel="$sentinel_dir/validated-${team_id}"
  if [ -f "$sentinel" ] && grep -q "^sm_hash=${sm_hash}$" "$sentinel" 2>/dev/null; then
    hb_gate "preflight" "ok" "sentinel valid, skipping config check" 2>/dev/null || true
  else
    local validate_sh
    validate_sh="$(_tp_validate_script)"
    [ -n "$validate_sh" ] || {
      echo "preamble: validate-linear-config.sh not found" >&2
      return $TP_LINEAR_CONFIG_INVALID
    }
    if ! bash "$validate_sh" "$team_id" >&2; then
      hb_gate "preflight" "fail" "Linear config validation failed" "{\"team_id\":\"$team_id\"}" 2>/dev/null || true
      return $TP_LINEAR_CONFIG_INVALID
    fi
    hb_gate "preflight" "ok" "Linear config validated" "{\"team_id\":\"$team_id\"}" 2>/dev/null || true
  fi

  if ! me="$(bash -c 'source "$1"; get_me' bash "$_TP_LIB_DIR/linear-api.sh" 2>&1)"; then
    echo "preamble: Linear API key unset or rejected" >&2
    hb_gate "preflight" "fail" "Linear API key rejected" '{"exit_code":"4"}' 2>/dev/null || true
    return $TP_LINEAR_AUTH_FAILED
  fi
  hb_source "linear-auth" "ok" \
    "authenticated as $(echo "$me" | jq -r '.name // "unknown"' 2>/dev/null || echo unknown)" \
    2>/dev/null || true

  printf '%s' "$team_id"
}

# ── Branch context ────────────────────────────────────────────────────────────

# Read a field out of the recorded `META|branch-context` line.
#
# The grammar is append-only by construction — `base=…;integration=…;source=…;
# ticket=…;uat-policy=…;merge-policy=…;env=…`, each field added at the end — so a log
# written before a field existed still parses and simply yields empty for it.
# That is why this reads by key and never by position.
_tp_branch_field() {
  local log_file="$1" key="$2" line
  wz_view "$log_file" && [ -f "$log_file" ] || return 0
  line="$(grep '^[^|]*|META|branch-context|info|' "$_WZ_PATH" 2>/dev/null | tail -1 || true)"
  [ -n "$line" ] || return 0
  echo "${line#*|META|branch-context|info|}" | tr ';' '\n' |
    sed -n "s/^${key}=//p" | head -1
}

# ── The preamble itself ───────────────────────────────────────────────────────

# Parse the router's raw argument string (`/ticket-auto CRE-12 --auto
# --branch epic/x`) into the values ticket-auto's SKILL.md used to derive
# in prose (skill-glue-collapse moved the parsing here). Prints `KEY=value`
# lines for TICKET_ID, AUTONOMY, FROM_PLANNED, BRANCH_FLAG and RECORD;
# AUTONOMY is empty when no autonomy flag is present, so the caller's env →
# manual fallback still applies, and RECORD is `true` only for `--record`
# (empty otherwise, so TICKET_RECORD can still apply).
#
# Autonomy precedence is --semi-auto, then --auto, then --manual, whatever the
# order they appear in — the order the router's grep cascade checked them.
# What is left once the flags are removed is the ticket id; anything other
# than one token is a usage error, because a stray token would otherwise
# become part of every path derived from the id.
#
# Usage: ticket_preamble_parse_arg "<raw argument string>"
ticket_preamble_parse_arg() {
  local raw="$1" tok autonomy="" semi="" auto="" manual="" planned="false" record=""
  local branch="" want_branch="" id="" extra=""
  local -a toks=()
  read -r -a toks <<<"$raw" || true
  for tok in "${toks[@]}"; do
    if [ -n "$want_branch" ]; then
      branch="$tok"
      want_branch=""
      continue
    fi
    case "$tok" in
    --semi-auto) semi="true" ;;
    --auto) auto="true" ;;
    --manual) manual="true" ;;
    --from-planned) planned="true" ;;
    --record) record="true" ;;
    --branch) want_branch="true" ;;
    *)
      if [ -z "$id" ]; then
        id="$tok"
      else
        extra="$extra $tok"
      fi
      ;;
    esac
  done
  if [ -n "$want_branch" ]; then
    echo "ticket_preamble_run: --branch needs a branch name" >&2
    return $TP_USAGE
  fi
  if [ -n "$extra" ]; then
    echo "ticket_preamble_run: unrecognised token(s) in TICKET_ARG:${extra}" >&2
    return $TP_USAGE
  fi
  if [ -n "$semi" ]; then
    autonomy="semi-auto"
  elif [ -n "$auto" ]; then
    autonomy="auto"
  elif [ -n "$manual" ]; then
    autonomy="manual"
  fi
  printf 'TICKET_ID=%s\nAUTONOMY=%s\nFROM_PLANNED=%s\nBRANCH_FLAG=%s\nRECORD=%s\n' \
    "$id" "$autonomy" "$planned" "$branch" "$record"
}

# ── Log-dir anchor (state-root-anchor, design D3/D4) ─────────────────────────
#
# _tp_log_dir_anchor PROJECT_DIR LOGS_DIR
#
# Runs before anything is written. Writes $REPOS_ROOT/.ticket-auto/log-dir
# with the physical path of LOGS_DIR when it is absent, and refuses (rc 1,
# the caller returns TP_USAGE) when LOGS_DIR is not the dir every other
# writer resolves to:
#   * an absolute FLEET_PIPELINE_LOG_DIR naming another dir (emit_event would
#     write there while this run's pipeline log lands here);
#   * an anchor naming another dir. The router's ./logs/{TID}-agent-return.txt
#     and capture/router-step files are cwd-relative, so a router in the wrong
#     cwd would split them even with the resolver.
# Paths are compared after `realpath -m`, so a symlinked spelling of the same
# dir passes. REPOS_ROOT comes from the project context (env, then
# CLAUDE.md); when that is empty (a wrong cwd usually has no CLAUDE.md) the
# anchor is looked for in the cwd's ancestors, for the check only. No
# REPOS_ROOT and no anchor: nothing to check, today's behaviour. A present
# but unusable anchor (not an absolute path) warns and is never replaced.
_tp_log_dir_anchor() {
  local project_dir="$1" logs_dir="$2" repos_root here other anchor_file value walk
  if ! declare -f ticket_log_dir_anchor_write >/dev/null 2>&1; then
    source "$_TP_LIB_DIR/log-dir.sh"
  fi
  here=$(realpath -m -- "$logs_dir")

  case "${FLEET_PIPELINE_LOG_DIR:-}" in
  /*)
    other=$(realpath -m -- "$FLEET_PIPELINE_LOG_DIR")
    if [ "$other" != "$here" ]; then
      echo "ticket_preamble_run: log dir is FLEET_PIPELINE_LOG_DIR=${FLEET_PIPELINE_LOG_DIR}, not ${here}; run /ticket-auto from $(dirname "$other")" >&2
      return 1
    fi
    ;;
  esac

  repos_root="$(_tp_context_field REPOS_ROOT "$project_dir")"
  if [ -n "$repos_root" ]; then
    anchor_file="${repos_root%/}/.ticket-auto/log-dir"
  else
    walk=$(realpath -m -- "$PWD")
    anchor_file=""
    while :; do
      if [ -f "$walk/.ticket-auto/log-dir" ]; then
        anchor_file="$walk/.ticket-auto/log-dir"
        break
      fi
      [ "$walk" != "/" ] || break
      walk=$(dirname "$walk")
    done
    [ -n "$anchor_file" ] || return 0
  fi

  if value=$(_tld_anchor_read "$anchor_file"); then
    :
  elif [ -e "$anchor_file" ]; then
    echo "ticket_preamble_run: warning: ${anchor_file} does not hold an absolute path; fix or remove it" >&2
    return 0
  elif [ -n "$repos_root" ]; then
    if ! value=$(REPOS_ROOT="$repos_root" ticket_log_dir_anchor_write "$here"); then
      echo "ticket_preamble_run: warning: could not write ${anchor_file}" >&2
      return 0
    fi
  else
    return 0
  fi

  other=$(realpath -m -- "$value")
  if [ "$other" != "$here" ]; then
    echo "ticket_preamble_run: log dir anchored at ${value}; run /ticket-auto from $(dirname "$value")" >&2
    return 1
  fi
  return 0
}

# Usage:
#   ticket_preamble_run TICKET_ID=CRE-123 \
#     [AUTONOMY=auto] [FROM_PLANNED=true] [BRANCH_FLAG=epic/x] [RECORD=true] \
#     [PROJECT_DIR=/path] [LOGS_DIR=/path/logs] [SKIP_PREFLIGHT=true]
#
# Manual-router mode (ticket-auto SKILL.md Step 0), all optional:
#   TICKET_ARG="CRE-123 --auto --branch epic/x"  parse the raw router argument
#       string; an explicit TICKET_ID=/AUTONOMY=/FROM_PLANNED=/BRANCH_FLAG=/
#       RECORD= wins over the parsed value.
#   NEW_RUN=true         open a new run identity (run_identity_stamp --new) and
#       append DASHBOARD_CMD_LOG / DASHBOARD_CMD_FLEET to the result block. A
#       /ticket-auto invocation is one process spanning every phase, so each
#       one is a new run; fleetd never passes this (see the 0.55 comment).
#       Outside a fleetd worker (no FLEET_WORKER_PID, FLEET_GENERATION or
#       TICKET_RUN_TRIGGER=fleetd) it also checks the ticket's `blocked_by`:
#       with a blocker not done, one stderr warning that says how to stop and
#       `META|blockers|warn|open: <ids>`. It never stops the run.
#   ANNOUNCE_START=true  record the `START → APPRAISE` phase-transition gate
#       heartbeat, at most once per heartbeat log.
# With none of them the fleetd path is byte-identical to before they existed.
#
# Emits a TICKET_PREAMBLE_RESULT block on stdout. Every value fleetd needs for
# build_phase_spawn is in it, so the caller parses one block rather than
# re-deriving paths that this file already decided.
ticket_preamble_run() {
  local TICKET_ID="" AUTONOMY="" FROM_PLANNED="" BRANCH_FLAG="" RECORD=""
  local PROJECT_DIR="$PWD" LOGS_DIR="" SKIP_PREFLIGHT=""
  local TICKET_ARG="" NEW_RUN="" ANNOUNCE_START="" _have_arg=""

  local arg
  for arg in "$@"; do
    case "$arg" in
    TICKET_ID=*) TICKET_ID="${arg#TICKET_ID=}" ;;
    AUTONOMY=*) AUTONOMY="${arg#AUTONOMY=}" ;;
    FROM_PLANNED=*) FROM_PLANNED="${arg#FROM_PLANNED=}" ;;
    BRANCH_FLAG=*) BRANCH_FLAG="${arg#BRANCH_FLAG=}" ;;
    RECORD=*) RECORD="${arg#RECORD=}" ;;
    PROJECT_DIR=*) PROJECT_DIR="${arg#PROJECT_DIR=}" ;;
    LOGS_DIR=*) LOGS_DIR="${arg#LOGS_DIR=}" ;;
    SKIP_PREFLIGHT=*) SKIP_PREFLIGHT="${arg#SKIP_PREFLIGHT=}" ;;
    TICKET_ARG=*)
      TICKET_ARG="${arg#TICKET_ARG=}"
      _have_arg="true"
      ;;
    NEW_RUN=*) NEW_RUN="${arg#NEW_RUN=}" ;;
    ANNOUNCE_START=*) ANNOUNCE_START="${arg#ANNOUNCE_START=}" ;;
    *)
      echo "ticket_preamble_run: unknown parameter '$arg'" >&2
      return $TP_USAGE
      ;;
    esac
  done

  # TICKET_ARG fills only what no explicit key=value argument already set.
  if [ -n "$_have_arg" ]; then
    local _parsed _pl _pv
    _parsed="$(ticket_preamble_parse_arg "$TICKET_ARG")" || return $TP_USAGE
    while IFS= read -r _pl; do
      _pv="${_pl#*=}"
      case "$_pl" in
      TICKET_ID=*) [ -n "$TICKET_ID" ] || TICKET_ID="$_pv" ;;
      AUTONOMY=*) [ -n "$AUTONOMY" ] || AUTONOMY="$_pv" ;;
      FROM_PLANNED=*) [ -n "$FROM_PLANNED" ] || FROM_PLANNED="$_pv" ;;
      BRANCH_FLAG=*) [ -n "$BRANCH_FLAG" ] || BRANCH_FLAG="$_pv" ;;
      RECORD=*) [ -n "$RECORD" ] || RECORD="$_pv" ;;
      esac
    done <<<"$_parsed"
  fi

  [ -n "$TICKET_ID" ] || {
    echo "ticket_preamble_run: TICKET_ID is required" >&2
    return $TP_USAGE
  }

  # Three-tier precedence (the old router prose's) — caller → env → manual.
  # An unrecognised TICKET_AUTONOMY falls back rather than failing, because
  # `manual` is the safe reading of an ambiguous autonomy setting.
  if [ -z "$AUTONOMY" ]; then
    case "${TICKET_AUTONOMY:-}" in
    manual | auto | semi-auto) AUTONOMY="$TICKET_AUTONOMY" ;;
    *) AUTONOMY="manual" ;;
    esac
  fi
  case "$AUTONOMY" in
  manual | auto | semi-auto) ;;
  *)
    echo "ticket_preamble_run: unrecognised AUTONOMY '$AUTONOMY', using manual" >&2
    AUTONOMY="manual"
    ;;
  esac
  [ -n "$FROM_PLANNED" ] || FROM_PLANNED="false"

  # Recording (ticket-auto-record D1). Decided before anything is written: an
  # explicit --record / RECORD=true that RECORD_ALLOWED does not permit is a
  # usage error with nothing written. TICKET_RECORD=true is a fleet- or
  # project-wide default, so the same problem there only warns — a usage exit
  # would put every ticket into fleetd's retry-later loop.
  local _rec_on="false" _rec_src=""
  if [ -n "$RECORD" ]; then
    _rec_src="flag"
    if [ "$RECORD" = "true" ]; then _rec_on="true"; fi
  elif [ "${TICKET_RECORD:-false}" = "true" ]; then
    _rec_src="env"
    _rec_on="true"
  fi
  if [ "$_rec_on" = "true" ]; then
    local _rec_allowed
    _rec_allowed="$(record_allowed_parse \
      "$(_tp_context_field RECORD_ALLOWED "$PROJECT_DIR")" \
      "$(_tp_context_field RECORD_UAT_SYNTHETIC "$PROJECT_DIR")")"
    if [ -z "$_rec_allowed" ]; then
      if [ "$_rec_src" = "flag" ]; then
        echo "ticket_preamble_run: --record needs RECORD_ALLOWED (local and/or uat, synthetic data only) in CLAUDE.md or the environment" >&2
        return $TP_USAGE
      fi
      echo "ticket_preamble_run: warning: TICKET_RECORD=true but RECORD_ALLOWED is unset or invalid; not recording" >&2
      _rec_on="false"
    fi
  fi

  # The logs dir defaults to $PROJECT_DIR/logs, which the anchor check below
  # requires to be the anchored dir, so the router's cwd-relative
  # ./logs/{TID}-* files and the resolver's answer are the same directory.
  LOGS_DIR="${LOGS_DIR:-$PROJECT_DIR/logs}"
  _tp_log_dir_anchor "$PROJECT_DIR" "$LOGS_DIR" || return $TP_USAGE
  wz_mkdir "$LOGS_DIR"
  local LOG_FILE="$LOGS_DIR/${TICKET_ID}-pipeline.log"
  local HB_LOG_FILE="$LOGS_DIR/${TICKET_ID}-heartbeat.log"
  local CLAUDE_LOG_FILE="$LOGS_DIR/${TICKET_ID}-claude.log"
  export HB_LOG_FILE CLAUDE_LOG_FILE

  # GitHub #904: the manual router (NEW_RUN=true) refuses a second ticket in
  # a Claude Code session whose first ticket's run is unfinished, before
  # anything of this ticket is written. fleetd phase dispatch (no NEW_RUN) is
  # unaffected, and a fleetd worker session only ever runs one ticket.
  if [ "$NEW_RUN" = "true" ]; then
    session_single_flight_claim "$TICKET_ID" "$LOG_FILE" || return $TP_SESSION_BUSY
  fi

  # 0.1 — heartbeat first, so a preflight failure below leaves a trace.
  hb_init 2>/dev/null || true
  cl_init 2>/dev/null || true
  local HB_VIEW LOG_VIEW
  wz_view "$HB_LOG_FILE" || true # refused: so are the two lines below
  HB_VIEW="$_WZ_PATH"
  if ! grep -q '|heartbeat|pipeline-start|' "$HB_VIEW" 2>/dev/null; then
    hb_heartbeat "pipeline-start" \
      "pipeline starting — autonomy=${AUTONOMY}, from-planned=${FROM_PLANNED}, ticket=${TICKET_ID}" \
      2>/dev/null || true
  fi
  if ! grep -q '|decision|autonomy-resolution|' "$HB_VIEW" 2>/dev/null; then
    hb_decision "autonomy-resolution" "fired" "autonomy set to ${AUTONOMY}" \
      "{\"mode\":\"${AUTONOMY}\"}" 2>/dev/null || true
  fi

  # 0.4 — preflight.
  if [ "$SKIP_PREFLIGHT" != "true" ]; then
    local _pf_rc=0
    ticket_preamble_preflight >/dev/null || _pf_rc=$?
    [ "$_pf_rc" -eq 0 ] || return "$_pf_rc"
  fi

  # 0.6 (moved ahead of 0.5) — the log must exist and carry its schema line
  # before branch resolution, because a BRANCH_DIRECTIVE_INVALID gate-stop is
  # written *into* it. SKILL.md orders these the other way round and gets away
  # with it only because `>>` creates the file; a log whose first line is a
  # gate-stop reads to detect-resume.sh as a v0 log needing grace.
  wz_ensure "$LOG_FILE"
  # A log control is refused (two-user deployment): nothing it records (mode,
  # branches) is known, so the run stops here.
  if ! wz_view "$LOG_FILE"; then
    echo "ticket_preamble_run: the pipeline log was refused: $LOG_FILE" >&2
    return $TP_USAGE
  fi
  LOG_VIEW="$_WZ_PATH"
  if ! grep -q '^[^|]*|META|schema|info|' "$LOG_VIEW" 2>/dev/null; then
    _plog "$LOG_FILE" "META" "schema" "info" "1"
  fi

  # A re-sync at the top of this file happened before the log was known.
  if [ -n "${_TP_LIB_SYNC_NOTE:-}" ]; then
    _plog "$LOG_FILE" "META" "lib-sync" "info" "$_TP_LIB_SYNC_NOTE"
    unset _TP_LIB_SYNC_NOTE
  fi

  # Recording: the line is the record, written once and never removed; every
  # later reader asks record_enabled (RECORD_DISABLE=true turns it off).
  if [ "$_rec_on" = "true" ] && ! grep -q '^[^|]*|META|record|info|on$' "$LOG_VIEW" 2>/dev/null; then
    _plog "$LOG_FILE" "META" "record" "info" "on"
  fi
  local RECORD_STATE="false"
  if record_enabled "$LOG_FILE"; then
    RECORD_STATE="true"
    # Board frames come from the recorder driver, which only works listed
    # after linear (it waits for linear's cursor). Warn, never refuse.
    local _drivers=",${FLEET_BOARD_DRIVERS:-linear},"
    _drivers="${_drivers// /}"
    case "$_drivers" in
    *,linear,*recorder,*) ;;
    *) echo "ticket_preamble_run: warning: recording is on but FLEET_BOARD_DRIVERS does not list recorder after linear; no board frames will be captured" >&2 ;;
    esac
  fi

  # Independent plan review (GitHub #667, lib/plan-review.sh). The line is the
  # per-ticket decision, written once: `router` when the caller runs
  # STEP_2_2, `inline …` when it does not, so ticket-appraise-exec keeps its
  # inline Step 3.6. The manual router (NEW_RUN=true, which is also a
  # ticket-level fleetd worker) runs it. fleetd's phase dispatch runs it when
  # it says so with TICKET_PLAN_REVIEW_DISPATCH=fleetd in the environment (an
  # environment value, so an older fleetd that does not run the step never
  # sets it and an older preamble ignores it). TICKET_ROUTER_PLAN_REVIEW:
  # `complex` (the default) reviews
  # complex tickets (`router`; plan-review.sh prepare skips a simple one),
  # `true` every ticket (`router — every ticket`), `false` none (no line). Any
  # other value warns and counts as `complex`.
  local _tp_prv="${TICKET_ROUTER_PLAN_REVIEW:-complex}" _tp_prv_mark="router"
  case "$_tp_prv" in
  complex | false) ;;
  true) _tp_prv_mark="router — every ticket" ;;
  *)
    echo "ticket_preamble_run: warning: TICKET_ROUTER_PLAN_REVIEW must be complex, true or false; using complex" >&2
    _tp_prv="complex"
    ;;
  esac
  if [ "$_tp_prv" != "false" ] &&
    ! grep -q '^[^|]*|META|plan-review|info|' "$LOG_VIEW" 2>/dev/null; then
    if [ "$NEW_RUN" = "true" ] || [ "${TICKET_PLAN_REVIEW_DISPATCH:-}" = "fleetd" ]; then
      _plog "$LOG_FILE" "META" "plan-review" "info" "$_tp_prv_mark"
    else
      _plog "$LOG_FILE" "META" "plan-review" "info" "inline — this caller does not run STEP_2_2; the review stays in ticket-appraise-exec Step 3.6"
    fi
  fi

  # 0.55 — run identity. No --new by default: the manual router (NEW_RUN=true,
  # below) is what opens a new run once per process; this call site is the
  # fleetd re-entry path, invoked once per phase, so it must only rehydrate the open run
  # (run_identity_stamp's own guard makes every call but the first a no-op).
  # NEW_RUN=true is that router, and the one caller allowed to open a run.
  source "$_TP_LIB_DIR/run-identity.sh"
  # A plugin update between two phases of one ticket (installed-root-resolution
  # A5.2): the last META|version line of this ticket is read before the stamp
  # below can write a new one. Evidence only, nothing is blocked.
  local _tp_vc_prev="" _tp_vc_now="" _tp_vc_msg=""
  _tp_vc_prev=$(_tp_last_version_field "$LOG_FILE") || _tp_vc_prev=""
  if [ "$NEW_RUN" = "true" ]; then
    run_identity_stamp "$TICKET_ID" "$LOG_FILE" --new || true
  else
    run_identity_stamp "$TICKET_ID" "$LOG_FILE" || true
  fi
  _tp_vc_now=$(_run_identity_ticket_auto_version 2>/dev/null) || _tp_vc_now=""
  if [ -n "$_tp_vc_prev" ] && [ -n "$_tp_vc_now" ] && [ "$_tp_vc_prev" != "$_tp_vc_now" ]; then
    _tp_vc_msg="$_tp_vc_prev -> $_tp_vc_now"
    # Once per change: a re-entry into an open run writes no new META|version
    # line, so the same pair would otherwise be logged at every phase.
    if ! grep -qF "|META|version-change|warn|$_tp_vc_msg" "$LOG_VIEW" 2>/dev/null; then
      _plog "$LOG_FILE" "META" "version-change" "warn" "$_tp_vc_msg"
    fi
  fi
  # Minimum versions between plugins (requires.tsv, installed-root-resolution
  # B5): one META|plugin-requires|warn line per requirement that is not met,
  # once per message per log. A warning only: nothing is blocked.
  local _tp_rq_line=""
  if [ -f "$_TP_LIB_DIR/plugin-root.sh" ]; then
    while IFS= read -r _tp_rq_line; do
      _tp_rq_line="${_tp_rq_line//|/ }"
      if [ -n "$_tp_rq_line" ] && ! grep -qF "|META|plugin-requires|warn|$_tp_rq_line" "$LOG_VIEW" 2>/dev/null; then
        _plog "$LOG_FILE" "META" "plugin-requires" "warn" "$_tp_rq_line"
      fi
    done < <(bash "$_TP_LIB_DIR/plugin-root.sh" warnings 2>/dev/null || true)
  fi
  if [ "$SKIP_PREFLIGHT" != "true" ]; then
    run_identity_ticket_meta "$TICKET_ID" "$LOG_FILE" || true
  fi

  # 0.5a — branch context: rehydrate a recorded decision, resolve only once.
  # Save the caller's BASE_BRANCH before the local below hides it (#817):
  # branch-resolve.sh sources config.sh, whose ${BASE_BRANCH:-develop} would
  # otherwise see the empty local and fall back to develop.
  local _tp_env_base_branch="${BASE_BRANCH:-}"
  local BASE_BRANCH INTEGRATION_BRANCH TICKET_BRANCH BRANCH_SOURCE
  local UAT_POLICY MERGE_POLICY BRANCH_ORIGIN TICKET_ENV
  BASE_BRANCH="$(_tp_branch_field "$LOG_FILE" base)"
  INTEGRATION_BRANCH="$(_tp_branch_field "$LOG_FILE" integration)"
  TICKET_BRANCH="$(_tp_branch_field "$LOG_FILE" ticket)"
  BRANCH_SOURCE="$(_tp_branch_field "$LOG_FILE" source)"
  UAT_POLICY="$(_tp_branch_field "$LOG_FILE" uat-policy)"
  MERGE_POLICY="$(_tp_branch_field "$LOG_FILE" merge-policy)"
  # The ticket's environment (environment-branches); an older line has no
  # env= and reads as empty.
  TICKET_ENV="$(_tp_branch_field "$LOG_FILE" env)"

  if [ -n "$BASE_BRANCH" ] || [ -n "$TICKET_BRANCH" ]; then
    BRANCH_ORIGIN="rehydrated"
  else
    BRANCH_ORIGIN="resolved"
    # The caller's value is only the default (precedence 3); --branch and an
    # epic directive still win inside resolve_branch_context.
    BASE_BRANCH="$_tp_env_base_branch"
    source "$_TP_LIB_DIR/branch-resolve.sh"

    local _br_out _br_rc=0
    if [ -n "$BRANCH_FLAG" ]; then
      _br_out="$(resolve_branch_context "$TICKET_ID" --branch "$BRANCH_FLAG" 2>&1)" || _br_rc=$?
    else
      _br_out="$(resolve_branch_context "$TICKET_ID" 2>&1)" || _br_rc=$?
    fi

    if [ "$_br_rc" -ne 0 ]; then
      if grep -q 'BRANCH_DIRECTIVE_INVALID' <<<"$_br_out"; then
        _plog "$LOG_FILE" "META" "gate-stop" "fail" "BRANCH_DIRECTIVE_INVALID"
        hb_gate "branch-context" "fail" "BRANCH_DIRECTIVE_INVALID" \
          "{\"ticket\":\"$TICKET_ID\"}" 2>/dev/null || true
        return $TP_BRANCH_DIRECTIVE_INVALID
      fi
      echo "$_br_out" >&2
      return $TP_BRANCH_RESOLVE_FAILED
    fi

    local _f
    for _f in TICKET_BRANCH BASE_BRANCH INTEGRATION_BRANCH BRANCH_SOURCE UAT_POLICY MERGE_POLICY TICKET_ENV; do
      printf -v "$_f" '%s' \
        "$(echo "$_br_out" | sed -n "s/^[[:space:]]*${_f}:[[:space:]]*//p" | head -1)"
    done

    # 0.5b — record the decision. This line is what every later re-entry reads
    # instead of asking Linear again.
    _plog "$LOG_FILE" "META" "branch-context" "info" \
      "base=${BASE_BRANCH};integration=${INTEGRATION_BRANCH};source=${BRANCH_SOURCE};ticket=${TICKET_BRANCH};uat-policy=${UAT_POLICY};merge-policy=${MERGE_POLICY};env=${TICKET_ENV}"
    hb_gate "branch-context" "ok" "branch decision recorded" \
      "{\"base\":\"${BASE_BRANCH}\",\"ticket\":\"${TICKET_BRANCH}\",\"source\":\"${BRANCH_SOURCE}\"}" \
      2>/dev/null || true
  fi

  # 0.5c — project context + env file. Rewritten on every entry, including
  # rehydrated ones: spawn_write_env is deterministic in its inputs, so a
  # re-run either produces the same file or repairs one a tmp sweep removed.
  local _ctx_line _k _v
  local -A _ctx=()
  while IFS= read -r _ctx_line; do
    _k="${_ctx_line%%=*}"
    _v="${_ctx_line#*=}"
    _ctx["$_k"]="$_v"
  done < <(ticket_preamble_project_context "$PROJECT_DIR")

  # A phase that starts without this file runs with no REPOS_ROOT and says
  # nothing about it — the skill preamble sources it with `|| true`. (The
  # file no longer carries LINEAR_API_KEY, #578: phases inherit the key from
  # the process environment, which the preflight above has already proved
  # usable.) So the write is checked, and a failure returns a code that
  # means "do not spawn" rather than letting `set -e` collapse it into 1.
  source "$_TP_LIB_DIR/spawn-helper.sh"
  spawn_write_env \
    TICKET_ID="$TICKET_ID" \
    REPOS_ROOT="${_ctx[REPOS_ROOT]}" \
    ISSUE_PREFIX="${_ctx[ISSUE_PREFIX]}" \
    BE_SERVICES="${_ctx[BE_SERVICES]}" \
    WIKI_ROOT="${_ctx[WIKI_ROOT]}" \
    BE_TEST_CMD="${_ctx[BE_TEST_CMD]}" \
    BE_TEST_RUNNER="${_ctx[BE_TEST_RUNNER]}" \
    FE_TEST_CMD="${_ctx[FE_TEST_CMD]}" \
    LOCAL_URL="${_ctx[LOCAL_URL]}" \
    UAT_URL="${_ctx[UAT_URL]}" \
    SLACK_CHANNEL="${_ctx[SLACK_CHANNEL]}" \
    RECORD_ALLOWED="${_ctx[RECORD_ALLOWED]}" \
    RECORD_UAT_SYNTHETIC="${_ctx[RECORD_UAT_SYNTHETIC]}" \
    RECORD_BOARD_URL="${_ctx[RECORD_BOARD_URL]}" \
    FROM_PLANNED="$FROM_PLANNED" \
    BASE_BRANCH="$BASE_BRANCH" \
    INTEGRATION_BRANCH="$INTEGRATION_BRANCH" \
    TICKET_BRANCH="$TICKET_BRANCH" \
    BRANCH_SOURCE="$BRANCH_SOURCE" \
    TICKET_ENV="$TICKET_ENV" \
    UAT_POLICY="$UAT_POLICY" \
    AUTONOMY="$AUTONOMY" \
    MERGE_POLICY="$MERGE_POLICY" \
    TAP_LOG="$LOG_FILE" >/dev/null || return $TP_ENV_WRITE_FAILED
  local _env_file
  _env_file=$(ticket_tmp_path "$TICKET_ID" env.sh) || return $TP_ENV_WRITE_FAILED
  [ -s "$_env_file" ] || return $TP_ENV_WRITE_FAILED

  # 0.6 tail — autonomy and provenance. A mode that differs from the recorded
  # one is logged as a change rather than overwritten: gate decisions already
  # taken under the old mode stay explicable.
  #
  # The mode the gates use is the strictest META|autonomy line in the log
  # (lib/autonomy.sh, auto-mode-no-complexity-hold D1). So a run in a
  # stricter mode also appends its own META|autonomy line, which tightens the
  # ticket from here on; a run in a looser mode writes the mode-change line
  # only and loosens nothing. A ticket is never loosened after it starts.
  local _recorded
  if ! autonomy_recorded "$LOG_FILE"; then
    _plog "$LOG_FILE" "META" "autonomy" "info" "$AUTONOMY"
  else
    _recorded="$(autonomy_effective "$LOG_FILE")"
    if [ "$_recorded" != "$AUTONOMY" ]; then
      _plog "$LOG_FILE" "META" "mode-change" "warn" "$AUTONOMY (was $_recorded)"
      if autonomy_stricter "$AUTONOMY" "$_recorded"; then
        _plog "$LOG_FILE" "META" "autonomy" "info" "$AUTONOMY"
      fi
    fi
  fi
  if ! grep -q '^[^|]*|META|from-planned|' "$LOG_VIEW" 2>/dev/null; then
    _plog "$LOG_FILE" "META" "from-planned" "info" "$FROM_PLANNED"
  fi

  # A hand run of a blocked ticket (dispatch-faults-everywhere 6.1): warn,
  # never stop. Only the manual router outside a fleetd worker; fleetd holds
  # a waiting queue entry itself, and its path stays byte-identical.
  if [ "$NEW_RUN" = "true" ] && [ -z "${FLEET_WORKER_PID:-}" ] &&
    [ -z "${FLEET_GENERATION:-}" ] && [ "${TICKET_RUN_TRIGGER:-}" != "fleetd" ]; then
    local _tp_open=""
    _tp_open=$(_tp_open_blockers "$TICKET_ID" "$LOGS_DIR" "${_ctx[REPOS_ROOT]}") || _tp_open=""
    if [ -n "$_tp_open" ]; then
      echo "ticket_preamble_run: warning: ${TICKET_ID} is blocked by ${_tp_open}, which are not done. This run goes on. To stop it, press Ctrl-C, or retire the ticket with /ticket-cancel ${TICKET_ID}." >&2
      _plog "$LOG_FILE" "META" "blockers" "warn" "open: ${_tp_open}"
    fi
  fi

  if [ "$ANNOUNCE_START" = "true" ] &&
    ! grep -q '|gate|phase-transition|ok|START → APPRAISE' "$HB_VIEW" 2>/dev/null; then
    hb_gate "phase-transition" "ok" "START → APPRAISE" 2>/dev/null || true
  fi

  cat <<EOF
TICKET_PREAMBLE_RESULT:
  TICKET_ID: $TICKET_ID
  ENV_FILE: $_env_file
  LOG_FILE: $LOG_FILE
  HB_LOG_FILE: $HB_LOG_FILE
  CLAUDE_LOG_FILE: $CLAUDE_LOG_FILE
  AUTONOMY: $AUTONOMY
  FROM_PLANNED: $FROM_PLANNED
  BASE_BRANCH: $BASE_BRANCH
  INTEGRATION_BRANCH: $INTEGRATION_BRANCH
  TICKET_BRANCH: $TICKET_BRANCH
  BRANCH_SOURCE: $BRANCH_SOURCE
  BRANCH_ORIGIN: $BRANCH_ORIGIN
  UAT_POLICY: $UAT_POLICY
  MERGE_POLICY: $MERGE_POLICY
  REPOS_ROOT: ${_ctx[REPOS_ROOT]}
  RECORD: $RECORD_STATE
  TICKET_ENV: $TICKET_ENV
EOF
  # Appended after the fleetd fields, never interleaved: fleetd's parser
  # ignores fields it does not know, and fleetd never passes NEW_RUN anyway.
  if [ "$NEW_RUN" = "true" ]; then
    printf '  DASHBOARD_CMD_LOG: python3 ~/.claude/skills/ticket-auto/dashboard.py %s\n' \
      "$LOG_FILE"
    printf '  DASHBOARD_CMD_FLEET: python3 ~/.claude/skills/ticket-auto/dashboard.py --fleet %s\n' "$LOGS_DIR"
  fi
}

# Direct invocation: `bash ticket-preamble.sh TICKET_ID=CRE-123 …`.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  ticket_preamble_run "$@"
fi
