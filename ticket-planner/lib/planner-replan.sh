#!/usr/bin/env bash
# planner-replan.sh — Re-planning support: feedback ingestion, drift computation,
# scope restriction, and regenerate-flag detection.
#
# Re-planning is gated on the `Regenerate` flag. Without it, feedback is not read.
# When the flag is present, aggregated feedback JSONs are ingested, confidence
# drift is computed, and undispatched Backlog tickets are regenerated with
# adjusted confidence. Dispatched, in-progress, and completed tickets are untouched.
#
# Caller: the bash blocks of skills/ticket-planner/references/replan.md, which
# SKILL.md reads only in `replan` mode. Each block is a fresh shell, so this
# file finds its sibling libs by its own folder, never by CLAUDE_PLUGIN_ROOT.
#
# Sourceable library — no set -euo pipefail.

_source_if_missing() {
  local name="$1" path="$2"
  if ! declare -f "$name" >/dev/null 2>&1; then
    [ -f "$path" ] && source "$path"
  fi
}

# Validate initiative ID and resolve the state directory.
# All re-plan functions MUST use this — never call planner_initiative_dir directly.
# Usage: _planner_replan_state_dir <initiative_id>
# Returns: state directory path, or empty string + error on stderr if invalid.
_planner_replan_state_dir() {
  local initiative_id="$1"
  local state_dir

  # Validate initiative_id before any path construction
  _source_if_missing "planner_validate_initiative_id" "${_PLANNER_REPLAN_LIB_DIR}/planner-state.sh"

  if ! planner_validate_initiative_id "$initiative_id" 2>/dev/null; then
    echo "ERROR: invalid initiative ID '${initiative_id}' — rejected for path safety" >&2
    return 1
  fi

  state_dir=$(planner_initiative_dir "$initiative_id" 2>/dev/null) || {
    echo "ERROR: could not resolve state directory for '${initiative_id}'" >&2
    return 1
  }

  echo "$state_dir"
  return 0
}

# ── Regenerate-flag detection ───────────────────────────────────────────────────

# Check whether an initiative has the Regenerate flag set.
# Looks in: state log META entries, proposal.md, and planner context blocks
# in generated ticket specs.
#
# Usage: planner_replan_flag_is_set <initiative_id>
# Returns: 0 if Regenerate flag is present and true, 1 otherwise.
planner_replan_flag_is_set() {
  local initiative_id="$1"
  local state_dir
  state_dir=$(_planner_replan_state_dir "$initiative_id") || return 1

  # Check state log for regenerate marker
  if [ -f "${state_dir}/state.log" ]; then
    if grep -q '|META|replan-flag|start|true' "${state_dir}/state.log" 2>/dev/null; then
      return 0
    fi
  fi

  # Check proposal for regenerate field: a line that starts with the field
  # name (list or bold marks allowed) and whose value is true. Prose that
  # only holds both words is not the flag.
  if [ -f "${state_dir}/artifacts/proposal.md" ]; then
    if grep -qiE '^[[:space:]>*_`-]*regenerate[*_`]*[[:space:]]*[:=][*_`[:space:]]*true([^[:alnum:]_]|$)' \
      "${state_dir}/artifacts/proposal.md" 2>/dev/null; then
      return 0
    fi
  fi

  # Check ticket specs for Regenerate: true in Planner Context
  if [ -d "${state_dir}/artifacts/specs" ]; then
    if grep -rl '"Regenerate".*true' "${state_dir}/artifacts/specs/" 2>/dev/null | grep -q .; then
      return 0
    fi
  fi

  return 1
}

# Set the regenerate flag for an initiative.
# Usage: planner_replan_flag_set <initiative_id>
planner_replan_flag_set() {
  local initiative_id="$1"
  _source_if_missing "planner_state_write" "${_PLANNER_REPLAN_LIB_DIR}/planner-state.sh"
  planner_state_write "$initiative_id" "META" "replan-flag" "start" "true"
}

# ── Feedback ingestion ──────────────────────────────────────────────────────────

# List all feedback files for an initiative, sorted by date (newest first).
# Usage: planner_feedback_list <initiative_id>
# Returns: newline-separated list of absolute paths, empty if none.
planner_feedback_list() {
  local initiative_id="$1"
  local feedback_dir
  feedback_dir="$(_planner_replan_state_dir "$initiative_id")/feedback"

  if [ ! -d "$feedback_dir" ]; then
    return 0
  fi

  find "$feedback_dir" -name '*.json' -type f 2>/dev/null | sort -r
}

# Read all feedback JSONs and merge into a single array.
# Usage: planner_feedback_read_all <initiative_id>
# Returns: JSON array of feedback objects, empty array if no feedback.
planner_feedback_read_all() {
  local initiative_id="$1"
  local feedback_dir
  feedback_dir="$(_planner_replan_state_dir "$initiative_id")/feedback"

  if [ ! -d "$feedback_dir" ]; then
    echo "[]"
    return 0
  fi

  local files
  files=$(find "$feedback_dir" -name '*.json' -type f 2>/dev/null | sort -r)
  if [ -z "$files" ]; then
    echo "[]"
    return 0
  fi

  # Merge all valid feedback files into a single JSON array
  # Invalid/unparseable files are skipped with a warning to stderr.
  local first=true
  echo "["
  while IFS= read -r f; do
    if [ -s "$f" ]; then
      # Skip files that aren't valid JSON
      if ! jq -es '.[]' "$f" >/dev/null 2>&1; then
        echo "WARNING: skipping unparseable feedback file: $f" >&2
        continue
      fi
      if $first; then
        first=false
      else
        echo ","
      fi
      cat "$f"
    fi
  done <<<"$files"
  echo "]"
}

# Check if feedback exists for an initiative (distinguishes absent from unreadable).
# Usage: planner_feedback_exists <initiative_id>
# Returns: JSON with status and details.
#   {"status":"present","count":N,"newest":"YYYY-MM-DD"} or
#   {"status":"absent"} or
#   {"status":"unreadable","files":["path"],"errors":["msg"]}
planner_feedback_status() {
  local initiative_id="$1"
  local feedback_dir
  feedback_dir="$(_planner_replan_state_dir "$initiative_id")/feedback"

  if [ ! -d "$feedback_dir" ]; then
    echo '{"status":"absent"}'
    return 0
  fi

  local files unreadable valid_files
  files=$(find "$feedback_dir" -name '*.json' -type f 2>/dev/null)
  if [ -z "$files" ]; then
    echo '{"status":"absent"}'
    return 0
  fi

  # Check each file is valid JSON
  unreadable=""
  valid_files=""
  while IFS= read -r f; do
    if jq -es '.[]' "$f" >/dev/null 2>&1; then
      valid_files="${valid_files}${f}\n"
    else
      unreadable="${unreadable}${f}\n"
    fi
  done <<<"$files"

  local count
  count=$(echo -e "$valid_files" | grep -c . 2>/dev/null || true)
  count=${count:-0}

  if [ -n "$unreadable" ]; then
    local unreadable_json errors_json
    unreadable_json=$(echo -e "$unreadable" | grep . | jq -R -s 'split("\n") | map(select(length > 0))')
    echo "{\"status\":\"unreadable\",\"count\":${count},\"unreadable\":${unreadable_json}}"
    return 0
  fi

  local newest
  newest=$(echo -e "$valid_files" | grep . | head -1 | xargs -r basename 2>/dev/null | sed 's/\.json$//')
  echo "{\"status\":\"present\",\"count\":${count},\"newest\":\"${newest}\"}"
}

# ── Drift computation ───────────────────────────────────────────────────────────

# Compute confidence drift from predicted vs actual outcomes.
# Input: feedback JSON (merged array from planner_feedback_read_all)
# Output: per-ticket drift objects and aggregate summary.
#
# Usage: planner_drift_compute <feedback_json>
# Returns: JSON object with per_ticket drift and aggregate summary.
planner_drift_compute() {
  local feedback_json="$1"

  if [ -z "$feedback_json" ] || [ "$feedback_json" = "[]" ]; then
    echo '{"per_ticket":[],"aggregate":{"avg_drift":0,"drift_count":0,"systematic_overconfidence":false,"max_drift":0,"min_drift":0}}'
    return 0
  fi

  echo "$feedback_json" | jq '
    # Flatten: a feedback file as fleet-feedback.sh writes it is one object
    # whose per-ticket entries are under .tickets (named by source_tid); a
    # bare array of entries and a bare entry are read too.
    [ .[]
      | if type == "array" then .[] elif (type == "object" and (.tickets | type) == "array") then .tickets[] else . end
      | select(type == "object" and .confidence_predicted != null) ] as $entries |

    # Per-ticket drift
    ($entries | map({
      ticket_id: (.ticket_id // .source_tid // "unknown"),
      confidence_predicted: .confidence_predicted,
      confidence_actual: .confidence_actual,
      drift: (.confidence_actual - .confidence_predicted),
      outcome: (.outcome // "unknown"),
      corrections_count: (.corrections_count // 0),
      decision_drift: (.decision_drift // "none")
    })) as $per_ticket |

    # Aggregate
    ($per_ticket | map(.drift)) as $drifts |

    {
      per_ticket: $per_ticket,
      aggregate: {
        avg_drift: ($drifts | if length > 0 then (add / length) else 0 end),
        drift_count: ($drifts | length),
        systematic_overconfidence: ($drifts | if length > 0 then ((add / length) < -0.15) else false end),
        max_drift: ($drifts | if length > 0 then max else 0 end),
        min_drift: ($drifts | if length > 0 then min else 0 end)
      }
    }
  ' 2>/dev/null || echo '{"per_ticket":[],"aggregate":{"avg_drift":0,"drift_count":0,"systematic_overconfidence":false}}'
}

# Aggregate readiness_gaps objects across feedback files (readiness-feedback-loop).
# Input: feedback JSON (merged array from planner_feedback_read_all — each
# element is a whole feedback-file object written by fleet-feedback.sh, not a
# flattened ticket entry).
# Output: one summed readiness_gaps object. gate_stop_count/verify_no_test_user_count
# add numerically; gate_stop_codes adds per-key (never a shallow merge — see
# planner_drift_compute's own fold, which sums one flat number and is the wrong
# precedent for a nested object); affected_tickets unions and dedupes.
#
# Usage: planner_readiness_gaps_compute <feedback_json>
# Returns: JSON object {gate_stop_count, gate_stop_codes, verify_no_test_user_count, affected_tickets}
planner_readiness_gaps_compute() {
  local feedback_json="$1"
  local empty='{"gate_stop_count":0,"gate_stop_codes":{},"verify_no_test_user_count":0,"affected_tickets":[]}'

  if [ -z "$feedback_json" ] || [ "$feedback_json" = "[]" ]; then
    echo "$empty"
    return 0
  fi

  echo "$feedback_json" | jq '
    [ .[] | .summary.readiness_gaps // empty ] as $gaps |
    reduce $gaps[] as $g (
      {gate_stop_count: 0, gate_stop_codes: {}, verify_no_test_user_count: 0, affected_tickets: []};
      {
        gate_stop_count: (.gate_stop_count + ($g.gate_stop_count // 0)),
        gate_stop_codes: (
          reduce (($g.gate_stop_codes // {}) | to_entries[]) as $e (
            .gate_stop_codes;
            .[$e.key] = ((.[$e.key] // 0) + $e.value)
          )
        ),
        verify_no_test_user_count: (.verify_no_test_user_count + ($g.verify_no_test_user_count // 0)),
        affected_tickets: ((.affected_tickets + ($g.affected_tickets // [])) | unique)
      }
    )
  ' 2>/dev/null || echo "$empty"
}

# Format a readiness_gaps object for the state-log message field.
# Usage: planner_readiness_gaps_summarize <readiness_gaps_json>
# Returns: the literal string "none" when the object is empty, else the
# compact JSON itself.
planner_readiness_gaps_summarize() {
  local readiness_gaps_json="$1"

  if [ -z "$readiness_gaps_json" ]; then
    echo "none"
    return 0
  fi

  local is_empty
  is_empty=$(echo "$readiness_gaps_json" | jq -c '
    (.gate_stop_count // 0) == 0
    and (.verify_no_test_user_count // 0) == 0
    and ((.affected_tickets // []) | length) == 0
  ' 2>/dev/null)

  if [ "$is_empty" = "true" ]; then
    echo "none"
  else
    echo "$readiness_gaps_json" | jq -c '.' 2>/dev/null || echo "none"
  fi
}

# ── Scope restriction ──────────────────────────────────────────────────────────

# Identify tickets eligible for regeneration.
# Only undispatched Backlog tickets are eligible — dispatched, in-progress,
# and completed tickets are left unchanged.
#
# "Dispatched" and "past Backlog" are read from the ticket's local manifest
# (ticket-auto-pipeline's manifest-read.sh): `dispatch` is stamped true at
# dispatch and never reverts, and `stage` is absent or Backlog until the
# ticket's first transition. A created ticket whose manifest cannot be read is
# not known to be in Backlog, so it is not eligible.
#
# Usage: planner_replan_eligible_tickets <initiative_id>
# Returns: JSON array of eligible ticket entity keys. 1, with `[]`, when the
# manifest reader is not installed.
planner_replan_eligible_tickets() {
  local initiative_id="$1"
  local intents_dir
  intents_dir="$(_planner_replan_state_dir "$initiative_id")/.intents"

  if [ ! -d "$intents_dir" ]; then
    echo "[]"
    return 0
  fi

  local reader=""
  _source_if_missing "planner_pipeline_lib_path" "${_PLANNER_REPLAN_LIB_DIR}/planner-plugin-cache.sh" || true
  reader=$(planner_pipeline_lib_path manifest-read.sh 2>/dev/null) || reader=""
  _source_if_missing "get_ticket_manifest_field" "$reader" || true
  if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    echo "planner-replan: manifest-read.sh not found (install ticket-auto-pipeline): no ticket is eligible" >&2
    echo "[]"
    return 1
  fi

  # List all ticket intent files that are in "created" status
  # These are the tickets we created — we need to check which are still in Backlog
  local eligible
  eligible=$(find "$intents_dir" -name 'ticket-*.json' -type f 2>/dev/null | while read -r intent_file; do
    local entity_key status linear_id
    entity_key=$(basename "$intent_file" .json)
    status=$(jq -r '.status // "unknown"' "$intent_file" 2>/dev/null)
    linear_id=$(jq -r '.linear_id // empty' "$intent_file" 2>/dev/null)

    # Only consider created tickets
    if [ "$status" != "created" ] || [ -z "$linear_id" ]; then
      continue
    fi

    # Dispatched, in progress or done: the manifest says so. A read that
    # fails (no manifest, malformed, refused) leaves the ticket alone.
    local dispatch stage
    dispatch=$(get_ticket_manifest_field "$linear_id" dispatch 2>/dev/null) || continue
    stage=$(get_ticket_manifest_field "$linear_id" stage 2>/dev/null) || continue
    [ "$dispatch" != "true" ] || continue
    [ -z "$stage" ] || [ "$stage" = "Backlog" ] || continue

    # This ticket is eligible
    echo "$entity_key"
  done)

  if [ -z "$eligible" ]; then
    echo "[]"
  else
    echo "$eligible" | jq -R -s 'split("\n") | map(select(length > 0))'
  fi
}

# ── Re-plan state log recording ─────────────────────────────────────────────────

# Record a re-plan event in the state log.
# Usage: planner_replan_record <initiative_id> <trigger_flag> <feedback_files> \
#          <tickets_regenerated> <tickets_unchanged> <tickets_skipped> \
#          <drift_summary_json> <readiness_gaps_json>
#
# readiness_gaps_json (readiness-feedback-loop) is informational only — it is
# surfaced in the state log and never changes regeneration logic (confidence
# adjustment, ticket selection, dependency validation). Written unconditionally,
# including the literal "none" when the summed object carries no gaps.
planner_replan_record() {
  local initiative_id="$1" trigger_flag="$2" feedback_files="$3"
  local tickets_regenerated="$4" tickets_unchanged="$5" tickets_skipped="$6"
  local drift_summary_json="$7" readiness_gaps_json="${8:-}"

  _source_if_missing "planner_state_write" "${_PLANNER_REPLAN_LIB_DIR}/planner-state.sh"

  planner_state_write "$initiative_id" "META" "replan-start" "start" \
    "Regenerate-flag: ${trigger_flag}, feedback files: ${feedback_files}"

  planner_state_write "$initiative_id" "META" "replan-drift" "start" \
    "Drift summary: ${drift_summary_json}"

  planner_state_write "$initiative_id" "META" "replan-readiness-gaps" "start" \
    "$(planner_readiness_gaps_summarize "$readiness_gaps_json")"

  planner_state_write "$initiative_id" "META" "replan-result" "start" \
    "Regenerated: ${tickets_regenerated}, unchanged: ${tickets_unchanged}, skipped: ${tickets_skipped}"
}

# ── Post-replan dependency validation ───────────────────────────────────────────

_PLANNER_REPLAN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The initiative's dependency graph, {slug: [refs]}, read by the same reader
# TicketGen orders tickets with (planner_ticketgen_deps_json): `## Labels`
# `blocked-by:<ref>` tokens (Specify's grammar: no braces, optionally
# backticked; sibling prefixes resolved to full slugs, external tracker ids
# verbatim), then the test-data synthesis and ownership sidecar edges.
# Prints {} when the initiative has no specs.
#
# Usage: planner_replan_deps_json <initiative_id>
# Returns: 0, or 1 on an invalid initiative id or a read failure.
planner_replan_deps_json() {
  local initiative_id="$1" state_dir specs_dir
  state_dir=$(_planner_replan_state_dir "$initiative_id") || return 1
  specs_dir="${state_dir}/artifacts/specs"
  if [ ! -d "$specs_dir" ]; then
    echo '{}'
    return 0
  fi
  _source_if_missing "planner_ticketgen_deps_json" "${_PLANNER_REPLAN_LIB_DIR}/planner-ticket-body.sh"
  planner_ticketgen_deps_json "$specs_dir"
}

# After regeneration, verify the dependency set is still acyclic.
# Reuses planner_deps_check_acyclic from planner-deps-check.sh over the graph
# planner_replan_deps_json reads.
#
# Usage: planner_replan_validate_deps <initiative_id>
# Returns: 0 if acyclic, 1 if cyclic (writes cycle to stderr) or the graph
# could not be read.
planner_replan_validate_deps() {
  local initiative_id="$1" deps_json
  _source_if_missing "planner_deps_check_acyclic" "${_PLANNER_REPLAN_LIB_DIR}/planner-deps-check.sh"
  deps_json=$(planner_replan_deps_json "$initiative_id") || return 1
  planner_deps_check_acyclic "$deps_json"
}
