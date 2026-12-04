#!/usr/bin/env bash
# planner-crosscheck-ui-foundation.sh — the Crosscheck UI foundation family
# (planner-ui-foundation-and-design-map).
#
# Specify is told that an initiative with two or more UI specs gives exactly
# one answer about the theme, the shared components and the layout shell:
#
#   - one foundation spec, marked with the bare token `ui-foundation` on its
#     `## Labels` line, that every UI spec is directly blocked by; or
#   - the token `ui-foundation:existing` on the Labels line of one UI spec,
#     when the repository already has these parts.
#
# This family checks that answer, and only warns
# (PLANNER_CROSSCHECK_WARN_CODES):
#
#   UI_FOUNDATION_MISSING       once: two or more UI specs, neither token
#   UI_FOUNDATION_DUPLICATE     once, naming every spec involved: more than
#                               one `ui-foundation` spec, or one of them plus
#                               an `existing` statement
#   UI_FOUNDATION_NOT_BLOCKING  one per UI spec whose resolved direct
#                               dependencies do not include the one foundation
#                               spec (never with a duplicate or an `existing`
#                               statement)
#
# A UI spec does not carry `ui-foundation`, has a `## Navigation Path`
# heading outside a fenced block, and has a `## Scope` table that is not
# backend-only by the pipeline's `_scope_is_backend_only`. A Navigation Path
# with no `## Scope` section is a UI spec. `INDEX.md` and synthesized
# test-data specs are skipped, tokens on them included.
#
# Tokens are whole tokens of the Labels line, split as the type reader
# splits it (commas and backticks are separators): `ui-foundation:existing`
# is never read as `ui-foundation`.
#
# Direct dependencies come from planner_ticketgen_spec_deps, so a prefix
# resolves as TicketGen will resolve it (an ambiguous prefix names nothing)
# and an edge reached only through another spec does not count.
#
# Silent when fewer than two specs could be UI specs, and when any spec of the
# initiative has a created ticket (`.intents/ticket-<slug>.json`): a Labels
# line changed after that never reaches the ticket.
#
# `_scope_is_backend_only` lives in ticket-auto-pipeline's
# planned-ticket-body-check.sh, found through planner_pipeline_lib_path.
# Sourcing it sets the global SCRIPT_DIR; the caller's value is saved and
# restored. When no copy is found the family reports nothing and writes one
# `META|ui-foundation|warn` line that names the file.
#
# Usage:
#   planner_crosscheck_ui_foundation <initiative_id>
#     stdout: `planner-crosscheck-ui-foundation: <CODE> <message>` lines, or
#     nothing. Always returns 0.
#
# Sourceable library — no set -euo pipefail.

_PLANNER_XUF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f planner_state_write >/dev/null 2>&1 ||
  source "${_PLANNER_XUF_DIR}/planner-state.sh"
# Guard on the helper itself: an older planner-plugin-cache.sh has only
# planner_cache_find.
declare -f planner_pipeline_lib_path >/dev/null 2>&1 ||
  source "${_PLANNER_XUF_DIR}/planner-plugin-cache.sh"
declare -f planner_body_spec_checked >/dev/null 2>&1 ||
  source "${_PLANNER_XUF_DIR}/planner-body-template.sh"
declare -f planner_ticketgen_spec_deps >/dev/null 2>&1 ||
  source "${_PLANNER_XUF_DIR}/planner-ticket-body.sh"
declare -f planner_entity_exists >/dev/null 2>&1 ||
  source "${_PLANNER_XUF_DIR}/planner-ticket-validate.sh"

_PLANNER_XUF_PREFIX="planner-crosscheck-ui-foundation:"
_PLANNER_XUF_LIB="planned-ticket-body-check.sh"

# _planner_xuf_has_token <spec> <token> — the first non-blank line under
# `## Labels` holds <token> as a whole token.
_planner_xuf_has_token() {
  local spec="$1" want="$2" line tok
  line=$(tr -d '\r' <"$spec" 2>/dev/null | awk '/^## Labels/{f=1;next} f && NF{print; exit}')
  for tok in $(printf '%s' "$line" | tr ',`' '  '); do
    if [ "$tok" = "$want" ]; then
      return 0
    fi
  done
  return 1
}

# _planner_xuf_has_nav <spec> — a `## Navigation Path` heading outside a fence.
_planner_xuf_has_nav() {
  tr -d '\r' <"$1" 2>/dev/null | awk '
    /^(```|~~~)/ { fence = !fence; next }
    fence { next }
    /^## / {
      h = tolower($0); sub(/^## +/, "", h); sub(/[ \t]+$/, "", h)
      if (h == "navigation path") { found = 1; exit }
    }
    END { exit(found ? 0 : 1) }'
}

# _planner_xuf_load — makes _scope_is_backend_only available. rc 1 when the
# pipeline library is not found or does not define it. The caller's
# SCRIPT_DIR is the same afterwards.
_planner_xuf_load() {
  declare -f _scope_is_backend_only >/dev/null 2>&1 && return 0
  local path
  path=$(planner_pipeline_lib_path "$_PLANNER_XUF_LIB") || path=""
  [ -n "$path" ] || return 1

  local had_script_dir=0 saved_script_dir=""
  if [ "${SCRIPT_DIR+set}" = "set" ]; then
    had_script_dir=1
    saved_script_dir="$SCRIPT_DIR"
  fi
  # shellcheck source=/dev/null
  source "$path" 2>/dev/null
  if [ "$had_script_dir" -eq 1 ]; then
    SCRIPT_DIR="$saved_script_dir"
  else
    unset SCRIPT_DIR
  fi
  declare -f _scope_is_backend_only >/dev/null 2>&1
}

# _planner_xuf_backend_only <spec> — the spec has a `## Scope` section and the
# pipeline rule calls it backend-only. Only that section is handed over: with
# no Scope heading the pipeline reader falls back to every table of the body.
_planner_xuf_backend_only() {
  local scope
  scope=$(planner_body_section "$1" "scope")
  [ -n "$scope" ] || return 1
  _scope_is_backend_only "## Scope
${scope}"
}

# planner_ui_spec_candidates <specs_dir> — the slugs of the specs that could
# be UI specs, one per line in glob order: checked by planner_body_spec_checked
# (not `INDEX.md`, not a synthesized test-data spec), no `ui-foundation` token,
# a `## Navigation Path` heading. Needs no pipeline library. Always rc 0.
planner_ui_spec_candidates() {
  local specs_dir="$1" spec slug
  for spec in "$specs_dir"/*.md; do
    [ -f "$spec" ] || continue
    slug=$(basename "$spec" .md)
    [ "$slug" = "INDEX" ] && continue
    planner_body_spec_checked "$spec" || continue
    if _planner_xuf_has_token "$spec" "ui-foundation"; then
      continue
    fi
    if _planner_xuf_has_nav "$spec"; then
      printf '%s\n' "$slug"
    fi
  done
  return 0
}

# planner_ui_spec_slugs <specs_dir> [min] — the slugs of the UI specs, one per
# line in glob order: the candidates above whose `## Scope` section is not
# backend-only. This is the one definition of a UI spec; the design map
# (planner-design-map.sh) reads it too.
#   rc 0  the list. Nothing when fewer than <min> (default 1) candidates
#         exist; the pipeline library is not loaded then.
#   rc 2  planned-ticket-body-check.sh was not found; nothing printed.
# _planner_xuf_ui_specs is the same with the list in the array
# _PLANNER_XUF_UI, for a caller that must not run it in a subshell.
_PLANNER_XUF_UI=()
_planner_xuf_ui_specs() {
  local specs_dir="$1" min="${2:-1}" slug
  local -a candidates=()
  _PLANNER_XUF_UI=()
  while IFS= read -r slug; do
    [ -n "$slug" ] && candidates+=("$slug")
  done < <(planner_ui_spec_candidates "$specs_dir")
  [ "${#candidates[@]}" -ge "$min" ] || return 0
  [ "${#candidates[@]}" -gt 0 ] || return 0
  _planner_xuf_load || return 2
  for slug in "${candidates[@]}"; do
    if ! _planner_xuf_backend_only "${specs_dir}/${slug}.md"; then
      _PLANNER_XUF_UI+=("$slug")
    fi
  done
  return 0
}

planner_ui_spec_slugs() {
  _planner_xuf_ui_specs "$@" || return $?
  [ "${#_PLANNER_XUF_UI[@]}" -eq 0 ] || printf '%s\n' "${_PLANNER_XUF_UI[@]}"
  return 0
}

_planner_xuf_join() {
  local out="" s
  for s in "$@"; do
    out="${out:+${out}, }${s}"
  done
  printf '%s' "$out" | tr -d '|\r\n'
}

planner_crosscheck_ui_foundation() {
  local init="$1"
  local repos_root="${REPOS_ROOT:-}"
  [ -n "$repos_root" ] || return 0
  local specs_dir="${repos_root}/.ticket-auto/initiatives/${init}/artifacts/specs"
  [ -d "$specs_dir" ] || return 0

  local spec slug
  local -a specs=() marked=() existing=() ui=()

  for spec in "$specs_dir"/*.md; do
    [ -f "$spec" ] || continue
    slug=$(basename "$spec" .md)
    [ "$slug" = "INDEX" ] && continue
    # A created ticket anywhere in the initiative, a synthesized spec's
    # included: nothing is reported (design D7).
    if planner_entity_exists "$init" "ticket-${slug}" 2>/dev/null; then
      return 0
    fi
    planner_body_spec_checked "$spec" || continue
    specs+=("$slug")
  done

  for slug in "${specs[@]}"; do
    spec="${specs_dir}/${slug}.md"
    if _planner_xuf_has_token "$spec" "ui-foundation:existing"; then
      existing+=("$slug")
    fi
    if _planner_xuf_has_token "$spec" "ui-foundation"; then
      marked+=("$slug")
    fi
  done

  # Fewer than two specs with a Navigation Path: no code can apply, and the
  # pipeline library is not needed (planner_ui_spec_slugs returns nothing).
  local ui_rc=0
  _planner_xuf_ui_specs "$specs_dir" 2 || ui_rc=$?
  if [ "$ui_rc" -eq 2 ]; then
    planner_state_write "$init" META ui-foundation warn \
      "${_PLANNER_XUF_LIB} not found (install ticket-auto-pipeline) — the UI foundation check did not run" >/dev/null 2>&1
    return 0
  fi
  ui=("${_PLANNER_XUF_UI[@]}")
  [ "${#ui[@]}" -ge 2 ] || return 0

  if [ "${#marked[@]}" -eq 0 ] && [ "${#existing[@]}" -eq 0 ]; then
    printf '%s UI_FOUNDATION_MISSING %s UI specs (%s) and no foundation answer — add one spec marked ui-foundation that each of them is blocked by, or write ui-foundation:existing on the Labels line of one UI spec\n' \
      "$_PLANNER_XUF_PREFIX" "${#ui[@]}" "$(_planner_xuf_join "${ui[@]}")"
    return 0
  fi

  if [ "${#marked[@]}" -gt 1 ] || { [ "${#marked[@]}" -ge 1 ] && [ "${#existing[@]}" -ge 1 ]; }; then
    local detail
    detail="ui-foundation on $(_planner_xuf_join "${marked[@]}")"
    if [ "${#existing[@]}" -ge 1 ]; then
      detail+="; ui-foundation:existing on $(_planner_xuf_join "${existing[@]}")"
    fi
    printf '%s UI_FOUNDATION_DUPLICATE more than one foundation answer — %s — keep one\n' \
      "$_PLANNER_XUF_PREFIX" "$detail"
    return 0
  fi

  # An `existing` statement and no marked spec: there is no ticket to wait for.
  [ "${#marked[@]}" -eq 1 ] || return 0

  local foundation="${marked[0]}"
  for slug in "${ui[@]}"; do
    if ! planner_ticketgen_spec_deps "${specs_dir}/${slug}.md" "$specs_dir" 2>/dev/null |
      grep -qxF -- "$foundation"; then
      printf '%s UI_FOUNDATION_NOT_BLOCKING %s has no direct blocked-by:%s on its Labels line — an edge through another spec does not count\n' \
        "$_PLANNER_XUF_PREFIX" "$(_planner_xuf_join "$slug")" "$(_planner_xuf_join "$foundation")"
    fi
  done
  return 0
}
