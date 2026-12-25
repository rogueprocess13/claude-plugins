#!/usr/bin/env bash
# linear.sh — the one production board driver (tracker-event-board-pusher,
# Phase B2 of the tracker-decoupling programme, Track B).
#
# ── Driver CLI contract (shared by every board driver script) ──────────────
# Usage: <driver>.sh apply <TID> <EVENT> <SEQ> <JSON_DATA>
#
# Exit codes:
#   0  handled — including an explicit no-op. A driver with no column or
#      mapping for the given event treats it as a no-op, not an error.
#   nonzero  retryable failure. The caller (pusher.py / outbox-drain.sh)
#      does NOT advance the cursor past this entry and retries it next
#      cycle.
#
# SEQ is passed as its own argument, not only embedded in JSON_DATA, so a
# driver that needs to dedup a replayed dispatch (idempotent-dispatch
# requirement — see tracker-board-driver-contract's spec) always has it
# available without parsing the event's own payload shape.
#
# Every driver resolves its own file paths via BASH_SOURCE, NEVER the
# invoker's $PWD: fleetd's `subprocess.run` inherits the daemon's own cwd,
# while outbox-drain.sh runs from the router's cwd — a driver that located
# workflow.json relative to $PWD would silently behave differently
# depending on which runner called it (design.md Decision 3).
#
# Every driver's `apply` must be safe to invoke twice for the same
# (TID, EVENT, SEQ, JSON_DATA) without a second distinct external effect —
# required because the cursor mechanism can re-dispatch an entry after a
# crash between dispatch and cursor persistence.
# ─────────────────────────────────────────────────────────────────────────
#
# This driver's mapping is sourced from workflow.json's
# board_drivers.linear.events object, not hardcoded here, so it is
# inspectable and versioned alongside the event vocabulary it maps
# (tracker-board-driver-contract spec). Real mappings landed in
# tracker-flow-projection-cutover (Change 2 of the tracker-decoupling
# authority-flip programme) — see linear-board-projection spec.
#
# Failure classification (D6): a transport failure (get_issue/get_team
# unreachable, update_issue non-JSON/retry-exhausted) is transient — exit
# non-zero, the caller holds the cursor and retries. An identifier this
# driver cannot resolve against the team's own states/labels — the only
# permanent-failure case this driver can actually distinguish, since
# update_issue's own return shape does not surface GraphQL-level errors to
# its callers — is recorded via META|board-projection|fail and exits 0, so
# one unprojectable event cannot block every later event for this ticket.
#
# -u intentionally omitted — see events.sh's identical note.
set -eo pipefail

_LD_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$_LD_LIB_DIR/heartbeat.sh"
source "$_LD_LIB_DIR/linear-api.sh"

# Same monorepo -> installed skill -> plugin-cache fallback chain events.sh
# uses for workflow.json resolution — anchored at this script's own
# location via BASH_SOURCE, never $PWD.
_linear_driver_resolve_workflow_json() {
  local _cand
  # Script root (FLEET_SCRIPT_ROOT, fleet-controller): only the copies beside
  # this file's own lib folder are read. No home copy, no installed plugin.
  # "In the script root" means: this file's own folder is
  # <FLEET_SCRIPT_ROOT>/lib, by physical path. A copy run from any other
  # folder (the home folder, an installed plugin, a checkout) ignores the
  # setting, so a fleetd worker that inherits it reads what it read before.
  local _sr=""
  [ -z "${FLEET_SCRIPT_ROOT:-}" ] || _sr=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/lib" 2>/dev/null && pwd -P) || _sr=""
  [ -z "$_sr" ] || [ "$_sr" = "$(CDPATH="" cd -P -- "$_LD_LIB_DIR" 2>/dev/null && pwd -P)" ] || _sr=""
  if [ -n "$_sr" ]; then
    for _cand in \
      "$_LD_LIB_DIR/../skills/ticket-flow/workflow.json" \
      "$_LD_LIB_DIR/../ticket-flow/workflow.json"; do
      [ -f "$_cand" ] && {
        echo "$_cand"
        return 0
      }
    done
    echo "linear.sh: ticket-flow/workflow.json not found beside $_LD_LIB_DIR; this script runs from the script root (FLEET_SCRIPT_ROOT), so the home folder and the installed plugin are not read" >&2
    return 1
  fi
  # The second candidate is the file beside this lib folder in the synced
  # layout (<folder>/lib + <folder>/ticket-flow), whichever folder that is.
  for _cand in \
    "$_LD_LIB_DIR/../skills/ticket-flow/workflow.json" \
    "$_LD_LIB_DIR/../ticket-flow/workflow.json" \
    "$HOME/.claude/skills/ticket-flow/workflow.json"; do
    [ -f "$_cand" ] && {
      echo "$_cand"
      return 0
    }
  done
  local _found
  declare -f tap_cache_find >/dev/null 2>&1 ||
    source "$_LD_LIB_DIR/plugin-cache.sh" 2>/dev/null || true
  _found=$(tap_cache_find ticket-auto-pipeline skills/ticket-flow/workflow.json 2>/dev/null || true)
  if [ -n "$_found" ] && [ -f "$_found" ]; then
    echo "$_found"
    return 0
  fi
  return 1
}

# The per-ticket dir: the anchored state dir (lib/log-dir.sh,
# state-root-anchor), else today's ${FLEET_PIPELINE_LOG_DIR:-./logs}. Quiet:
# the drain that runs this driver already resolved (and refused in strict).
declare -f ticket_log_dir_or >/dev/null 2>&1 ||
  source "$_LD_LIB_DIR/log-dir.sh" 2>/dev/null || true
_linear_driver_log_dir() {
  if declare -f ticket_log_dir_or >/dev/null 2>&1; then
    ticket_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}"
  else
    echo "${FLEET_PIPELINE_LOG_DIR:-./logs}"
  fi
}

_linear_driver_pipeline_log() {
  echo "$(_linear_driver_log_dir)/${1}-pipeline.log"
}

# Records a permanent (non-retryable) projection failure and returns —
# callers still `return 0` afterward, since a permanent failure advances the
# cursor rather than holding it.
_linear_driver_permanent_fail() {
  local tid="$1" event="$2" seq="$3" reason="$4"
  local safe_reason="${reason//|/ }"
  _plog "$(_linear_driver_pipeline_log "$tid")" "META" "board-projection" "fail" \
    "event=${event} seq=${seq} reason=${safe_reason}" 2>/dev/null || true
  echo "linear.sh apply: permanent failure — ${tid}/${event} (seq ${seq}): ${reason}" >&2
}

_linear_driver_team_cache_file() {
  echo "$(_linear_driver_log_dir)/.linear-team-${1}.json"
}

# Fetches (or reuses a fresh cached copy of) a team's states+labels
# (linear-board-projection spec: "Board metadata is cached rather than
# refetched per event"). TTL default 900s (15min), overridable via
# LINEAR_DRIVER_TEAM_CACHE_TTL_SECS.
_linear_driver_team_json() {
  local team_id="$1"
  local cache_file
  cache_file=$(_linear_driver_team_cache_file "$team_id")
  local ttl="${LINEAR_DRIVER_TEAM_CACHE_TTL_SECS:-900}"

  # Two users: the cache is in a folder the worker owns, and its ids go into
  # a write made with control's tracker key. Nothing about a file there says
  # who chose its text (a file control wrote can be moved to this name), so
  # control never reads the cache: it asks the tracker for every event.
  if ! wz_on && [ -f "$cache_file" ]; then
    local mtime now
    mtime=$(stat -c %Y "$cache_file" 2>/dev/null || stat -f %m "$cache_file" 2>/dev/null || echo 0)
    now=$(date +%s)
    if [ -n "$mtime" ] && [ $((now - mtime)) -lt "$ttl" ]; then
      local cached
      cached=$(cat "$cache_file" 2>/dev/null)
      if echo "$cached" | jq -es '.[]' >/dev/null 2>&1; then
        echo "$cached"
        return 0
      fi
    fi
  fi

  local fresh rc=0
  fresh=$(get_team "$team_id") || rc=$?
  [ "$rc" -eq 0 ] && [ -n "$fresh" ] || return 1

  local dir tmp
  dir=$(dirname "$cache_file")
  wz_mkdir "$dir" 2>/dev/null || true
  if wz_on; then
    wz_put "$cache_file" "$fresh" 2>/dev/null
    echo "$fresh"
    return
  fi
  tmp="${cache_file}.tmp.$$"
  printf '%s' "$fresh" >"$tmp" 2>/dev/null && mv -f "$tmp" "$cache_file" 2>/dev/null
  echo "$fresh"
}

_linear_driver_apply() {
  local tid="$1" event="$2" seq="$3" data="${4:-}"
  # Not "${4:-{}}" — bash's default-value parsing does not brace-match
  # arbitrary content, so a literal "{}" inside the ${VAR:-word} form leaks
  # a stray trailing "}" onto every caller-supplied value, not just the
  # fallback case (same bug class events.sh's emit_event documents and
  # works around). Assign the default separately instead.
  [ -z "$data" ] && data="{}"

  if [ -z "$tid" ] || [ -z "$event" ] || [ -z "$seq" ]; then
    echo "linear.sh apply: TID, EVENT and SEQ are required" >&2
    return 2
  fi

  local wf
  wf=$(_linear_driver_resolve_workflow_json) || {
    echo "linear.sh apply: workflow.json not found" >&2
    return 1
  }

  local mapping
  mapping=$(jq -c --arg e "$event" '.board_drivers.linear.events[$e] // null' "$wf" 2>/dev/null) || mapping="null"

  if [ "$mapping" = "null" ]; then
    echo "linear.sh apply: no-op — event '${event}' (seq ${seq}, tid ${tid}) has no board_drivers.linear.events mapping" >&2
    return 0
  fi

  check_api_key || {
    echo "linear.sh apply: no Linear API key configured — transient" >&2
    return 1
  }

  local issue_json rc=0
  issue_json=$(get_issue "$tid") || rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$issue_json" ]; then
    echo "linear.sh apply: get_issue failed for ${tid} — transient" >&2
    return 1
  fi

  local team_id
  team_id=$(echo "$issue_json" | jq -r '.team.id // empty')
  if [ -z "$team_id" ]; then
    echo "linear.sh apply: issue ${tid} has no team.id — transient" >&2
    return 1
  fi

  local team_json
  team_json=$(_linear_driver_team_json "$team_id") || {
    echo "linear.sh apply: get_team failed for ${tid}'s team ${team_id} — transient" >&2
    return 1
  }

  # ── Resolve the desired column ────────────────────────────────────────
  local column_spec column=""
  column_spec=$(echo "$mapping" | jq -c '.column // empty')
  if [ -n "$column_spec" ] && [ "$column_spec" != "null" ]; then
    if echo "$column_spec" | jq -e 'type == "object"' >/dev/null 2>&1; then
      local field_name field_val
      field_name=$(echo "$column_spec" | jq -r '.from_data')
      field_val=$(echo "$data" | jq -r --arg f "$field_name" '.[$f] // false')
      if [ "$field_val" = "true" ]; then
        column=$(echo "$column_spec" | jq -r '."true"')
      else
        column=$(echo "$column_spec" | jq -r '."false"')
      fi
    else
      column=$(echo "$column_spec" | jq -r '.')
    fi
  fi

  local new_state_id="" current_state_id
  current_state_id=$(echo "$issue_json" | jq -r '.state.id // empty')
  if [ -n "$column" ]; then
    new_state_id=$(echo "$team_json" | jq -r --arg n "$column" \
      '.states[] | select(.name == $n) | .id' | head -1)
    # column_type (GitHub #770): when no state carries the mapped name, take
    # the team's first state of that Linear state type. A board that spells
    # its cancelled column "Cancelled", or renamed it, still gets the card
    # moved; the name wins whenever it exists.
    if [ -z "$new_state_id" ]; then
      local column_type
      column_type=$(echo "$mapping" | jq -r '.column_type // empty')
      if [ -n "$column_type" ]; then
        new_state_id=$(echo "$team_json" | jq -r --arg t "$column_type" \
          '.states[] | select(.type == $t) | .id' | head -1)
      fi
    fi
    if [ -z "$new_state_id" ]; then
      _linear_driver_permanent_fail "$tid" "$event" "$seq" "unknown state '${column}' for team ${team_id}"
      return 0
    fi
  fi

  # ── Resolve the desired label set ───────────────────────────────────────
  # desired = (current - remove) + add (issue #489). A projected label changes
  # only when this event's entry names it: labels in `add` are added, labels
  # in `remove` are removed, and every other current label — projected or not
  # — is kept, so a column-only event never strips a live human signal such
  # as needs-info (linear-board-projection spec: "writes desired state and
  # preserves labels it does not own", case-insensitive matching). `remove`
  # is honoured only for names in projected_labels: the driver never removes
  # a label it does not own, even if a mapping were to name one.
  local projected_labels add_names remove_names
  projected_labels=$(jq -c '.board_drivers.linear.projected_labels // []' "$wf")
  add_names=$(echo "$mapping" | jq -c '.add // []')
  remove_names=$(echo "$mapping" | jq -c --argjson proj "$projected_labels" \
    '[(.remove // [])[] | ascii_downcase] as $r
      | [$proj[] | ascii_downcase | select(. as $p | $r | index($p))]')

  local kept_ids
  kept_ids=$(echo "$issue_json" | jq -c --argjson rm "$remove_names" \
    '[(.labels.nodes // [])[] | select(((.name | ascii_downcase) as $n
      | ($rm | index($n))) == null) | .id]')

  local add_ids="[]" missing_label=""
  while IFS= read -r name; do
    [ -z "$name" ] && continue
    local lid
    lid=$(echo "$team_json" | jq -r --arg n "$name" \
      '.labels[] | select(.name | ascii_downcase == ($n | ascii_downcase)) | .id' | head -1)
    if [ -z "$lid" ]; then
      missing_label="$name"
      break
    fi
    add_ids=$(echo "$add_ids" | jq -c --arg i "$lid" '. + [$i]')
  done < <(echo "$add_names" | jq -r '.[]? // empty')

  if [ -n "$missing_label" ]; then
    _linear_driver_permanent_fail "$tid" "$event" "$seq" "unknown label '${missing_label}' for team ${team_id}"
    return 0
  fi

  # ── Honour Linear label-group exclusivity (issue #423) ─────────────────
  # Applied after the remove/keep computation above, so it only ever narrows
  # the kept set further — it covers a kept projected label too (e.g. two
  # projected labels a team has put in one group).
  # Linear allows at most one child label per label group and rejects the
  # whole issueUpdate when labelIds carries two siblings. A ticket can still
  # carry a non-projected label this driver preserves — e.g. the retired
  # `claimed` label, left on tickets claimed before its removal — that shares
  # a group with a label this event adds (`claimed` and `needs-info` sit in
  # the same group on real boards). Preserving it verbatim made every such
  # needs-info projection fail, retry, and dead-letter. Adding a grouped
  # label therefore displaces any kept sibling from the same group, exactly
  # as Linear's own UI does. A label's group comes from the issue payload's
  # `parent.id`, falling back to the team's label list; an ungrouped label
  # (no parent) displaces nothing.
  if [ "$add_ids" != "[]" ]; then
    kept_ids=$(jq -cn --argjson k "$kept_ids" --argjson a "$add_ids" \
      --argjson issue "$issue_json" --argjson team "$team_json" '
      ( [ ($issue.labels.nodes // [])[], ($team.labels // [])[] ]
        | map(select(.parent.id? != null) | {key: .id, value: .parent.id})
        | reverse | from_entries ) as $grp
      | ([ $a[] | $grp[.] // empty ] | unique) as $groups
      | [ $k[] | select(. as $id | ($a | index($id)) != null
                  or (($grp[$id] // null) as $g | $g == null or ($groups | index($g)) == null)) ]')
  fi

  local desired_label_ids current_label_ids_sorted
  desired_label_ids=$(jq -cn --argjson k "$kept_ids" --argjson a "$add_ids" '($k + $a) | unique | sort')
  current_label_ids_sorted=$(echo "$issue_json" | jq -c '[.labels.nodes[].id] | sort')

  # ── Resolve the assignee projection ─────────────────────────────────────
  local assignee_id="" assignee_changed=false
  if [ "$(echo "$mapping" | jq -r '.assignee // empty')" = "me" ]; then
    local me_id
    me_id=$(get_me 2>/dev/null | jq -r '.id // empty') || true
    if [ -n "$me_id" ]; then
      assignee_id="$me_id"
      local current_assignee
      current_assignee=$(echo "$issue_json" | jq -r '.assignee.id // empty')
      [ "$me_id" != "$current_assignee" ] && assignee_changed=true
    fi
  fi

  # ── Decline to write when nothing would change ──────────────────────────
  local state_changed=false labels_changed=false
  [ -n "$new_state_id" ] && [ "$new_state_id" != "$current_state_id" ] && state_changed=true
  [ "$desired_label_ids" != "$current_label_ids_sorted" ] && labels_changed=true

  if ! $state_changed && ! $labels_changed && ! $assignee_changed; then
    echo "linear.sh apply: no-op — ${tid}/${event} (seq ${seq}) already matches desired state" >&2
    return 0
  fi

  local result update_rc=0
  result=$(update_issue "$tid" "${new_state_id:-}" "$desired_label_ids" "${assignee_id:-}" 2>&1) || update_rc=$?
  if ! echo "$result" | jq empty 2>/dev/null; then
    echo "linear.sh apply: non-JSON response from update_issue for ${tid}/${event} — transient" >&2
    return 1
  fi
  local success
  success=$(echo "$result" | jq -r '.success // false')
  if [ "$success" != "true" ] || [ "$update_rc" -ne 0 ]; then
    # update_issue's own return shape discards GraphQL-level errors (it
    # extracts only .data.issueUpdate), so a rejected-input failure is not
    # distinguishable here from a transport failure — the safe direction is
    # to treat it as transient (hold and retry) rather than silently
    # dropping a mutation this driver cannot actually classify as
    # permanent. FLEET_BOARD_MAX_ATTEMPTS's dead-letter is the backstop for
    # a failure that is genuinely permanent but misclassified here.
    echo "linear.sh apply: update_issue failed for ${tid}/${event} — transient" >&2
    return 1
  fi

  return 0
}

# ── CLI entrypoint ───────────────────────────────────────────────────────
case "${1:-}" in
apply)
  shift
  _linear_driver_apply "$@"
  ;;
*)
  echo "Usage: linear.sh apply <TID> <EVENT> <SEQ> <JSON_DATA>" >&2
  exit 1
  ;;
esac
