#!/usr/bin/env bash
# planner-completed.sh — deterministic renderer for the Completed phase's
# artifacts/COMPLETED.md (DET-PL-4). Everything in the summary is a fact the
# state log, the intent files, the epic manifest or fleet-features.sh already
# holds, so no agent writes it by hand.
#
# The epic id and the ticket ids and count come from the intent files
# (.intents/epic-<INIT>.json, .intents/ticket-*.json) and the epic manifest,
# never from a status line's message (seam-bash-derives slice 2): the
# META|ticketgen Created/done lines are free text for people.
#
# Warnings also lists the UI_FOUNDATION_* warn lines of the latest Crosscheck
# run (planner-ui-foundation-and-design-map): a Crosscheck warn otherwise
# reaches only the state log.
#
# `## Design map` (after Tickets Created, left out with no UI spec) holds the
# rows of planner-design-map.sh; the same call refreshes the block of
# specs/INDEX.md with the ticket ids.
#
# Sourceable (planner_completed_render) or runnable:
#   planner-completed.sh <INIT>
# Exit 0: file written (tmp + mv); prints COMPLETED_EPIC= and COMPLETED_TICKETS=.
# Exit 1: no created epic intent, or the log is unreadable — nothing written.
#
# FLEET_AUTO_DISPATCH is read through fleet-features.sh --json --no-env
# --workspace $REPOS_ROOT (the workspace files fleetd itself starts from), never
# from this process's environment. Script: FLEET_FEATURES_SH, else the sibling
# checkout's fleet-controller, else the installed plugin cache.

_PLANNER_COMPLETED_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
declare -f planner_state_log >/dev/null 2>&1 ||
  source "${_PLANNER_COMPLETED_DIR}/planner-state.sh"

# _planner_completed_dispatch → "<value>\t<source>", or "unknown\tfleet-features.sh not found".
_planner_completed_dispatch() {
  local ff="${FLEET_FEATURES_SH:-${_PLANNER_COMPLETED_DIR}/../../fleet-controller/lib/fleet-features.sh}"
  local out
  if [ ! -f "$ff" ] && [ -z "${FLEET_FEATURES_SH:-}" ]; then
    declare -f planner_cache_find >/dev/null 2>&1 ||
      source "${_PLANNER_COMPLETED_DIR}/planner-plugin-cache.sh" 2>/dev/null
    ff=$(planner_cache_find fleet-controller lib/fleet-features.sh 2>/dev/null) || ff=""
  fi
  if [ -f "$ff" ] && out=$(bash "$ff" --json --no-env --workspace "$REPOS_ROOT" 2>/dev/null) &&
    out=$(jq -r '.flags[] | select(.name == "FLEET_AUTO_DISPATCH") | "\(.value)\t\(.source)"' <<<"$out" 2>/dev/null) &&
    [ -n "$out" ]; then
    printf '%s\n' "$out"
  else
    printf 'unknown\tfleet-features.sh not found\n'
  fi
}

# The id an intent file recorded once its entity was created, or nothing.
_planner_completed_intent_id() {
  jq -r 'select(.status == "created") | .linear_id // empty' "$1" 2>/dev/null
}

# _planner_completed_unevaluated <INIT> — "<n>\t<TID,...>" for the children
# Refinement left unevaluated, nothing when none or no epic, "unknown" when
# the manifests cannot be read. Subshell: its sourcing stays out of the caller.
_planner_completed_unevaluated() {
  (
    declare -f planner_refinement_unevaluated >/dev/null 2>&1 ||
      source "${_PLANNER_COMPLETED_DIR}/planner-refinement.sh" 2>/dev/null || {
      echo unknown
      exit 0
    }
    planner_epic_id "$1" >/dev/null 2>&1 || exit 0
    _planner_refinement_source_deps >/dev/null 2>&1 || {
      echo unknown
      exit 0
    }
    local tids
    tids=$(planner_refinement_unevaluated "$1" 2>/dev/null | cut -f1 | paste -sd, -)
    [ -z "$tids" ] || printf '%s\t%s\n' "$(awk -F, '{print NF}' <<<"$tids")" "$tids"
  )
}

# _planner_completed_design_map <INIT> <specs_dir> — refreshes the design-map
# block of specs/INDEX.md (now with ticket ids) and prints the same rows, or
# nothing when there is no UI spec or the map cannot be built
# (planner-ui-foundation-and-design-map D9). Subshell: its sourcing stays out
# of the caller.
_planner_completed_design_map() {
  (
    declare -f planner_design_map_update >/dev/null 2>&1 ||
      source "${_PLANNER_COMPLETED_DIR}/planner-design-map.sh" 2>/dev/null || exit 0
    planner_design_map_update "$1" "$2" >/dev/null 2>&1
    planner_design_map_rows "$1" "$2" 2>/dev/null
    exit 0
  )
}

planner_completed_render() {
  local init="$1" log dir epic
  log=$(planner_state_log "$init" 2>/dev/null) || return 1
  [ -f "$log" ] || {
    echo "planner-completed: no state log for ${init}" >&2
    return 1
  }
  dir=$(dirname "$log")
  # The epic id from Epic Gen's intent file (seam-bash-derives slice 2), never
  # from a status line's message.
  epic=""
  [ -f "${dir}/.intents/epic-${init}.json" ] &&
    epic=$(_planner_completed_intent_id "${dir}/.intents/epic-${init}.json")
  [ -n "$epic" ] || {
    echo "planner-completed: no created epic in ${dir}/.intents/epic-${init}.json — cannot summarize" >&2
    return 1
  }

  local idea tickets manifest f slug id total missing=""
  idea=$(grep '^[^|]*|META|idea|start|' "$log" | head -1 | cut -d'|' -f5-)
  # Ticket ids: every created ticket intent, in creation order (created_at,
  # then entity key), then any epic manifest child they miss. Specs with no
  # created ticket are listed under Warnings.
  tickets=$(for f in "${dir}"/.intents/ticket-*.json; do
    [ -f "$f" ] || continue
    jq -r 'select(.status == "created" and (.linear_id // "") != "")
      | [(.created_at // ""), (.entity_key // ""), .linear_id] | @tsv' "$f" 2>/dev/null
  done | LC_ALL=C sort | cut -f3)
  manifest="${REPOS_ROOT}/.ticket-auto/initiatives/${epic}/epic/manifest.json"
  if [ -f "$manifest" ]; then
    tickets=$(printf '%s\n%s\n' "$tickets" "$(jq -r '.children[]? // empty' "$manifest" 2>/dev/null)" |
      awk 'NF && !seen[$0]++')
  fi
  total=$(grep -c . <<<"$tickets" || true)
  for f in "${dir}"/artifacts/specs/*.md; do
    [ -f "$f" ] || continue
    slug=$(basename "$f" .md)
    [ "$slug" = "INDEX" ] && continue
    id=""
    [ -f "${dir}/.intents/ticket-${slug}.json" ] && id=$(_planner_completed_intent_id "${dir}/.intents/ticket-${slug}.json")
    [ -n "$id" ] || missing="${missing:+${missing}, }${slug}"
  done

  local dispatch dval dsrc dwarn=""
  dispatch=$(_planner_completed_dispatch)
  dval=${dispatch%%$'\t'*}
  dsrc=${dispatch#*$'\t'}
  [ "$dval" = "true" ] ||
    dwarn="WARNING: FLEET_AUTO_DISPATCH is not true — initiative will NOT be auto-dispatched. Set FLEET_AUTO_DISPATCH=true or manually dispatch tickets."

  local dmap
  dmap=$(_planner_completed_design_map "$init" "${dir}/artifacts/specs") || dmap=""

  local tmp="${dir}/artifacts/COMPLETED.md.tmp.$$"
  mkdir -p "${dir}/artifacts"
  {
    printf '# Completion summary — %s\n\n## Initiative\n- **ID:** %s\n- **Idea:** %s\n\n' "$init" "$init" "$idea"
    printf '## Tickets Created\n%s tickets\n' "$total"
    [ -z "$tickets" ] || sed 's/^/- /' <<<"$tickets"
    # Design map: screen, design files, spec and ticket of every UI spec.
    # Left out when there is none.
    [ -z "$dmap" ] || printf '\n## Design map\n%s\n' "$dmap"
    printf '\n## Epic\n- **Linear ID:** %s\n\n## Execution Status\n' "$epic"
    printf -- '- **FLEET_AUTO_DISPATCH:** %s (source: %s)\n' "$dval" "$dsrc"
    [ -z "$dwarn" ] || printf -- '- %s\n' "$dwarn"
    printf '\n## Phase Timeline\n| Phase | Start | End |\n|---|---|---|\n'
    local -a seq
    planner_phase_sequence seq
    awk -F'|' -v phases="${seq[*]}" '
      { if ($4 == "start" && !($2 in s)) s[$2] = $1
        if ($4 == "done" || $4 == "skip") e[$2] = $1 }
      END { n = split(phases, p, " ")
        for (i = 1; i <= n; i++) if ((p[i] in s) || (p[i] in e))
          printf "| %s | %s | %s |\n", p[i], (p[i] in s ? s[p[i]] : "-"), (p[i] in e ? e[p[i]] : "-") }' "$log"
    printf '\n## Warnings\n'
    {
      [ -z "$missing" ] || printf -- '- Specs with no created ticket: %s\n' "$missing"
      [ -z "$dwarn" ] || printf -- '- %s\n' "$dwarn"
      # Tickets the semantic evaluator could not judge (seam-gate-safety D4):
      # never dispatched until a resume re-judges them; not a clean run.
      local unev
      unev=$(_planner_completed_unevaluated "$init")
      case "$unev" in
      "") ;;
      unknown) printf -- '- Unevaluated tickets: unknown — the ticket manifests could not be read; not a clean run\n' ;;
      *) printf -- '- Not evaluated by the semantic evaluator (harness error, stay not ready until a resume re-judges them): %s — %s; not a clean run\n' "${unev%%$'\t'*}" "${unev#*$'\t'}" ;;
      esac
      # UI foundation warns (planner-ui-foundation-and-design-map D8): only
      # those of the latest Crosscheck run, the lines after the last
      # `Crosscheck|check|start` marker, so a warn a later run no longer
      # reports is not shown. Every other warn code stays in the log only.
      local xstart
      xstart=$(awk -F'|' '$2 == "Crosscheck" && $3 == "check" && $4 == "start" { n = NR } END { print n + 0 }' "$log")
      awk -F'|' -v xstart="$xstart" '$2 == "META" {
        m = $5; for (i = 6; i <= NF; i++) m = m "|" $i
        if ($3 == "crosscheck" && $4 == "warn") {
          if (xstart > 0 && NR > xstart && m ~ /^info UI_FOUNDATION_[A-Z_]+ /) {
            sub(/^info /, "", m); print "- Crosscheck warning (did not block): " m
          }
          next
        }
        if ($3 == "crosscheck" && $4 == "accepted") print "- Crosscheck accepted by operator: " m
        else if ($3 == "refinement-testdata" && $4 == "warn") print "- Refinement test-data advisory (did not block): " m
        else if ($3 == "ticketgen" && $4 == "warn") print "- TicketGen: " m }' "$log"
    } >"${tmp}.w"
    if [ -s "${tmp}.w" ]; then cat "${tmp}.w"; else echo "None."; fi
    rm -f "${tmp}.w"
    printf '\nState log: %s\n' "$log"
  } >"$tmp" && mv -f "$tmp" "${dir}/artifacts/COMPLETED.md" || {
    rm -f "$tmp" "${tmp}.w"
    return 1
  }
  echo "COMPLETED_EPIC=${epic}"
  echo "COMPLETED_TICKETS=${total}"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  [ $# -eq 1 ] || {
    echo "Usage: planner-completed.sh <INIT>" >&2
    exit 2
  }
  planner_completed_render "$1"
fi
