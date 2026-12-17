#!/usr/bin/env bash
# Shared heartbeat log helpers. Source this file from skill scripts.
# All functions return 0 silently if HB_LOG_FILE is unset.
# Shell flags intentionally NOT set here — this is a sourceable library.
# Setting -e, -u, or -o pipefail would poison every consumer that sources
# this file (fleet-monitor.sh, fleet-detect.sh, fleet-intervene.sh,
# spawn-helper.sh). Callers that want strict mode (flow.sh, spawn-helper.sh)
# set it themselves.
#
# -u (nounset) is especially problematic: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.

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
    wz_put() { _wz_absent "$1" && printf '%s\n' "$2" >"$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"; }
    wz_stop() { _wz_absent "$1" && touch "$1"; }
    wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }
    wz_rm() { _wz_absent "$1" && rm -f "$@"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
    wz_managed() { ! _wz_absent 2>/dev/null; }
    wz_spawner() { return 127; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# Valid category enum values
_HB_CATEGORIES="decision fallback heartbeat api gate retry source"
# Valid status enum values
_HB_STATUSES="ok warn fail info fired skip"
# Schema version
_HB_SCHEMA_VERSION="2"

# ISO-8601 UTC timestamp. Single canonical source — use everywhere instead of
# inlining `date -u +%Y-%m-%dT%H:%M:%SZ`.
_iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Ensure the parent directory of a file exists.
_ensure_dir_for() { wz_mkdir "$(dirname "$1")" 2>/dev/null || true; }

# Source a file only if a function is not already defined.
# Usage: _source_if_missing <func_name> <path>
# Returns 0 if the function is defined (already or via sourcing), non-zero if
# the source file doesn't exist and the function is still missing.
_source_if_missing() { declare -f "$1" >/dev/null 2>&1 || source "$2"; }

# Canonical pipe-delimited pipeline log entry: ISO|PHASE|STEP|STATUS|MSG.
# Automatically ensures the log file's parent directory exists.
# Usage: _plog <file> <phase> <step> <status> <msg>
# No-op when file is empty/unset.
_plog() {
  local file="$1"
  [ -z "$file" ] && return 0

  # Sanitise MSG (field 5): `|` would forge extra fields and CR/LF a whole
  # extra line. Replace each with a space (planner_state_write's rule) rather
  # than dropping the entry — a dropped line was silent wherever the caller
  # discarded stderr. Always exactly one 5-field line per call.
  local msg="${5:-}"
  msg=${msg//|/ }
  msg=${msg//$'\r'/ }
  msg=${msg//$'\n'/ }
  # PHASE/STEP/STATUS get the same treatment, with `_` (GitHub #610): a `|`
  # or newline there would forge a field or a line, e.g. an operator marker.
  # Sanitised, not rejected, so an internal caller never loses a line.
  local f2="${2:-}" f3="${3:-}" f4="${4:-}"
  f2=${f2//[|$'\r'$'\n']/_}
  f3=${f3//[|$'\r'$'\n']/_}
  f4=${f4//[|$'\r'$'\n']/_}

  _ensure_dir_for "$file"
  wz_append "$file" "$(_iso_now)|${f2}|${f3}|${f4}|${msg}"
}

# Write a heartbeat log entry.
# Args: category event status msg [detail]
# detail defaults to empty ({}). Must be flat JSON or empty.
hb_write() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0

  local category="$1"
  local event="$2"
  local status="$3"
  local msg="$4"
  local detail="${5:-}"

  # Reject 'HB' explicitly — the two-letter uppercase form is a known
  # corruption pattern from sub-agents echoing raw pipe-delimited lines.
  if [ "$category" = "HB" ]; then
    echo "hb_write: category 'HB' is not valid — use one of: $_HB_CATEGORIES" >&2
    return 1
  fi

  # Validate category enum
  local found=0
  for c in $_HB_CATEGORIES; do
    [ "$c" = "$category" ] && found=1 && break
  done
  if [ "$found" -eq 0 ]; then
    echo "hb_write: bad category '$category' (valid: $_HB_CATEGORIES)" >&2
    return 1
  fi

  # Validate status enum
  found=0
  for s in $_HB_STATUSES; do
    [ "$s" = "$status" ] && found=1 && break
  done
  if [ "$found" -eq 0 ]; then
    echo "hb_write: bad status '$status' (valid: $_HB_STATUSES)" >&2
    return 1
  fi

  # Validate event is kebab-case (non-empty, only lowercase, digits, hyphens)
  if ! [[ "$event" =~ ^[a-z][a-z0-9-]*$ ]]; then
    echo "hb_write: bad event name '$event' (must be kebab-case)" >&2
    return 1
  fi

  # Validate and normalize detail
  if [ -n "$detail" ] && [ "$detail" != "{}" ]; then
    local validated
    if ! validated=$(echo "$detail" | jq -c '.' 2>&1); then
      echo "hb_write: invalid JSON in DETAIL field '$detail' — entry skipped" >&2
      return 1
    fi
    # Reject if not a flat object (nested objects/arrays)
    local depth
    depth=$(echo "$validated" | jq '[.. | select(type=="object" or type=="array")] | length' 2>/dev/null || echo "0")
    if [ "$depth" -gt 1 ] 2>/dev/null; then
      echo "hb_write: DETAIL must be a flat JSON object (no nesting) — entry skipped" >&2
      return 1
    fi
    detail="$validated"
  elif [ -z "$detail" ] || [ "$detail" = "{}" ]; then
    detail="{}"
  fi

  # Reject pipe characters in free-text fields (would corrupt pipe-delimited format)
  if [[ "$msg" == *"|"* ]]; then
    echo "hb_write: MSG field contains pipe character — entry skipped" >&2
    return 1
  fi

  # Warn if caller is not heartbeat.sh (sub-agents legitimately call hb_*
  # after sourcing, but direct writes from unknown callers may indicate
  # raw-echo corruption). Warning only — does not reject the entry.
  if [ -n "${BASH_SOURCE[0]:-}" ] && [[ ! "${BASH_SOURCE[0]}" == *heartbeat.sh* ]]; then
    echo "hb_write: WARNING — called from outside heartbeat.sh (${BASH_SOURCE[0]}). Ensure this is a legitimate hb_* function call, not a raw echo to HB_LOG_FILE." >&2
  fi

  _ensure_dir_for "$HB_LOG_FILE"

  wz_append "$HB_LOG_FILE" "$(_iso_now)|$category|$event|$status|$msg|$detail"
}

# Semantic helpers — each delegates to hb_write with a fixed category
hb_decision() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  hb_write "decision" "$@"
}

hb_fallback() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  hb_write "fallback" "$@"
}

hb_heartbeat() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  local event="$1"
  local msg="$2"
  hb_write "heartbeat" "$event" "ok" "$msg"
}

hb_api() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  hb_write "api" "$@"
}

hb_retry() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  hb_write "retry" "$@"
}

hb_gate() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  hb_write "gate" "$@"
}

# Fleet controller action heartbeat. Wraps hb_write with category=heartbeat.
# Usage: hb_fleet_action <event> <status> <msg> [detail]
hb_fleet_action() {
  hb_write "heartbeat" "$@"
}

# Fleet controller scan/lifecycle heartbeat. Wraps hb_write with category=heartbeat.
# Usage: hb_fleet_scan <event> <status> <msg> [detail]
hb_fleet_scan() {
  hb_write "heartbeat" "$@"
}

hb_source() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  hb_write "source" "$@"
}

# ── Pinger functions ──────────────────────────────────────────────────────────

# Start a background heartbeat pinger that writes periodic "orchestrator-waiting"
# entries while the orchestrator waits for a sub-agent. Uses a stop-file
# mechanism to survive between separate bash invocations.
#
# Liveness binding (GitHub #364 — orphaned pinger/watchdog loops
# dead-lettering otherwise-healthy tickets): mirrors
# spawn_watchdog_start's FLEET_WORKER_PID guard
# (ticket-auto-pipeline/lib/spawn-helper.sh), which the pinger never had.
# The watchdog and pinger are started together in the same
# spawn_agent_pre call from the same worker environment, so the same
# FLEET_WORKER_PID/FLEET_WORKER_START_TICKS pair identifies "the phase
# that spawned it" for both. Without this, a router that dies mid-bracket
# (crash, SIGKILL, closed terminal) leaves the pinger heartbeating for up
# to max_iter*sleep_secs (2h at the defaults) with no idea its parent is
# gone — the exact leak that produced WIL-77's 378KB/5,835-line heartbeat
# log. See spawn_watchdog_start's docstring for the same-PID-namespace
# requirement and the PID-reuse guard rationale.
#
# Args: stop_file [sleep_secs=90] [max_iter=80]
hb_pinger_start() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0

  local stop_file="$1"
  local sleep_secs="${2:-90}"
  local max_iter="${3:-80}"
  local stop_dir
  stop_dir=$(dirname "$stop_file")
  # Captured once at start — inherited from the worker's own environment,
  # constant for the life of this pinger. Empty for a non-fleetd
  # (interactive/manual) invocation, in which case only the stop-file,
  # stop-dir-gone, and iteration-cap conditions apply — same fallback
  # spawn_watchdog_start uses.
  local worker_pid="${FLEET_WORKER_PID:-}"
  local worker_start_ticks="${FLEET_WORKER_START_TICKS:-}"

  wz_rm "$stop_file"

  (
    set +e
    local i=0
    while [ "$i" -lt "$max_iter" ]; do
      sleep "$sleep_secs"
      [ -f "$stop_file" ] && break
      # The stop file's directory is gone (workspace torn down) — nothing
      # left to watch and no stop file will ever appear here again.
      [ -d "$stop_dir" ] || break
      if [ -n "$worker_pid" ]; then
        if ! kill -0 "$worker_pid" 2>/dev/null; then
          break
        fi
        # PID-reuse guard: compare the /proc start-time ticks stamped at
        # spawn against the current occupant's — kill -0 alone succeeds
        # for any live process holding this pid, including one the
        # kernel recycled it to after the original worker exited.
        if [ -n "$worker_start_ticks" ] && [ -r "/proc/$worker_pid/stat" ]; then
          local _current_ticks
          _current_ticks=$(awk '{print $22}' "/proc/$worker_pid/stat" 2>/dev/null)
          if [ -n "$_current_ticks" ] && [ "$_current_ticks" != "$worker_start_ticks" ]; then
            break
          fi
        fi
      fi
      hb_heartbeat "orchestrator-waiting" "pinger ${i}/${max_iter}" || true
      i=$((i + 1))
    done
  ) >/dev/null 2>&1 &
  disown
}

# Stop a running heartbeat pinger by creating its stop file.
# Args: stop_file
hb_pinger_stop() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0
  wz_stop "$1"
}

# Validate a single heartbeat log line. Returns 0 if valid, non-zero otherwise.
# Handles both the schema header line (META) and regular entries.
hb_validate_line() {
  local line="$1"

  # Schema header line
  if echo "$line" | command grep -q '|META|schema|'; then
    local fields
    fields=$(echo "$line" | awk -F'|' '{print NF}')
    if [ "$fields" -lt 5 ]; then
      echo "hb_validate_line: expected 5-6 fields, got $fields" >&2
      return 1
    fi
    return 0
  fi

  # Check field count (5 or 6)
  local fields
  fields=$(echo "$line" | awk -F'|' '{print NF}')
  if [ "$fields" -lt 5 ] || [ "$fields" -gt 6 ]; then
    echo "hb_validate_line: expected 5-6 fields, got $fields" >&2
    return 1
  fi

  local iso category event status
  iso=$(echo "$line" | cut -d'|' -f1)
  category=$(echo "$line" | cut -d'|' -f2)
  event=$(echo "$line" | cut -d'|' -f3)
  status=$(echo "$line" | cut -d'|' -f4)

  # Validate ISO timestamp
  if ! [[ "$iso" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    echo "hb_validate_line: bad ISO timestamp '$iso'" >&2
    return 1
  fi

  # Validate category enum (META is valid for schema header only)
  local found=0
  for c in $_HB_CATEGORIES META; do
    [ "$c" = "$category" ] && found=1 && break
  done
  if [ "$found" -eq 0 ]; then
    echo "hb_validate_line: bad category '$category'" >&2
    return 1
  fi

  # Validate event is kebab-case
  if ! [[ "$event" =~ ^[a-z][a-z0-9-]*$ ]]; then
    echo "hb_validate_line: bad event name '$event'" >&2
    return 1
  fi

  # Validate status enum
  found=0
  for s in $_HB_STATUSES; do
    [ "$s" = "$status" ] && found=1 && break
  done
  if [ "$found" -eq 0 ]; then
    echo "hb_validate_line: bad status '$status'" >&2
    return 1
  fi

  return 0
}

# Validate an entire heartbeat log file. Returns 0 if valid, non-zero error count.
# Validates: file exists, schema header is first line, all lines pass validation.
hb_validate_file() {
  local file="$1" file_view

  if ! wz_view "$file" || [ ! -f "$file" ]; then
    echo "hb_validate_file: file not found: $file" >&2
    return 1
  fi

  if [ ! -s "$file" ]; then
    echo "hb_validate_file: file is empty: $file" >&2
    return 1
  fi

  file_view="$_WZ_PATH"
  local first_line
  first_line=$(head -1 "$file_view")

  # Check schema header
  if ! echo "$first_line" | command grep -q '|META|schema|'; then
    echo "hb_validate_file: missing schema header" >&2
    return 1
  fi

  local errors=0
  local line_num=0

  while IFS= read -r line; do
    ((line_num++)) || true
    if ! hb_validate_line "$line" 2>/dev/null; then
      echo "hb_validate_file: line $line_num invalid: $line" >&2
      ((errors++)) || true
    fi
  done <"$file_view"

  if [ "$errors" -gt 0 ]; then
    echo "hb_validate_file: $errors validation error(s)" >&2
    return "$errors"
  fi

  return 0
}

# Initialize a heartbeat log file. Idempotent — only writes schema header if
# the file is empty or doesn't exist.
hb_init() {
  [ -z "${HB_LOG_FILE:-}" ] && return 0

  local dir
  dir=$(dirname "$HB_LOG_FILE")
  wz_mkdir "$dir"

  if [ ! -f "$HB_LOG_FILE" ] || [ ! -s "$HB_LOG_FILE" ]; then
    _ensure_dir_for "$HB_LOG_FILE"
    if wz_on; then
      # Added, never truncated: the file may have a worker's line by now. Two
      # starts at once can leave two schema lines; each is a whole record.
      wz_append "$HB_LOG_FILE" "$(_iso_now)|META|schema|info|$_HB_SCHEMA_VERSION|{}"
    else
      echo "$(_iso_now)|META|schema|info|$_HB_SCHEMA_VERSION|{}" >"$HB_LOG_FILE"
    fi
  fi
}

# Write a verbose entry to CLAUDE_LOG_FILE (ISO|PHASE|STEP|STATUS|MSG).
# Same format as the pipeline log but no MSG length restriction.
# No-op if CLAUDE_LOG_FILE is unset.
#
# RETRO|hint convention: Agents may call cl_write with phase=RETRO,
# step=hint, status=info to explicitly flag improvement observations
# for the ticket-retro skill. The retro Claude log scan extracts these
# lines verbatim and surfaces them as "Agent Improvement Hints."
#
#   cl_write RETRO hint info "<observation>"
#
# Example:
#   cl_write RETRO hint info "EXEC artifact path hardcoded — breaks if WORKSPACE_ROOT changes"
cl_write() {
  [ -z "${CLAUDE_LOG_FILE:-}" ] && return 0
  _plog "$CLAUDE_LOG_FILE" "$@"
}

# Initialize the claude log file. Idempotent — only writes schema header if
# the file is empty or doesn't exist.
cl_init() {
  [ -z "${CLAUDE_LOG_FILE:-}" ] && return 0
  _ensure_dir_for "$CLAUDE_LOG_FILE"
  if [ ! -f "$CLAUDE_LOG_FILE" ] || [ ! -s "$CLAUDE_LOG_FILE" ]; then
    if wz_on; then
      wz_append "$CLAUDE_LOG_FILE" "$(_iso_now)|META|schema|info|1"
    else
      echo "$(_iso_now)|META|schema|info|1" >"$CLAUDE_LOG_FILE"
    fi
  fi
}
