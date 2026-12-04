#!/usr/bin/env bash
# planner-design-map.sh — the design map (planner-ui-foundation-and-design-map
# D9): one bash-written table that shows, for every UI spec of an initiative,
# the screen, the design files it is built from, the spec and the ticket.
#
#   | Screen | Design | Spec | Ticket |
#
# - One row per UI spec, sorted by slug (C locale). A UI spec is what the
#   Crosscheck UI foundation family calls one (planner_ui_spec_slugs in
#   planner-crosscheck-ui-foundation.sh): no `ui-foundation` token, a
#   `## Navigation Path`, a Scope that is not backend-only.
# - Screen: the last numbered step of `## Navigation Path` (the last
#   non-blank line when no step is numbered), cut at 80 characters, `|`
#   written as `\|`.
# - Design: the files of `## Design reference` as the pipeline's
#   design_ref_parse reads them; `none — <reason>` when the spec says so;
#   `missing` when the section is absent or not valid, and when a file is
#   written as an absolute path (the table never shows one). A file named by
#   two or more rows gets ` (also: <the other slugs, sorted>)`.
# - Ticket: the id in `.intents/ticket-<slug>.json` once the ticket is
#   created (planner_entity_get_id), else `-`.
#
# The table is written twice, both times by bash: at Crosscheck, right after
# test-data synthesis, into a marked block of `specs/INDEX.md` (Epic Gen reads
# that file), and at the Completed phase, where the block is refreshed with
# the ticket ids and the same rows go into COMPLETED.md.
#
# design_ref_parse lives in ticket-auto-pipeline's design-ref.sh and the
# Scope rule in planned-ticket-body-check.sh, both found through
# planner_pipeline_lib_path. When a needed file is not found nothing is
# written and one `META|design-map|warn` line names it. An initiative with no
# spec that has a Navigation Path needs neither file.
#
# Usage:
#   planner_design_map_rows <initiative_id> <specs_dir>
#     stdout: the table (header, separator, one row per UI spec), or nothing
#     when there is no UI spec.
#     rc 0; rc 2 design-ref.sh not found; rc 3 planned-ticket-body-check.sh
#     not found (nothing printed for 2 and 3).
#     It sources the pipeline libraries into the calling shell: call it in a
#     subshell or a command substitution.
#   planner_design_map_update <initiative_id> <specs_dir>
#     Writes the block of <specs_dir>/INDEX.md. Always returns 0.
#
# Sourceable library — no set -euo pipefail.

_PLANNER_DMAP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

declare -f planner_state_write >/dev/null 2>&1 ||
  source "${_PLANNER_DMAP_DIR}/planner-state.sh"
declare -f planner_pipeline_lib_path >/dev/null 2>&1 ||
  source "${_PLANNER_DMAP_DIR}/planner-plugin-cache.sh"
declare -f _planner_body_section_prose >/dev/null 2>&1 ||
  source "${_PLANNER_DMAP_DIR}/planner-body-template.sh"
declare -f planner_ui_spec_slugs >/dev/null 2>&1 ||
  source "${_PLANNER_DMAP_DIR}/planner-crosscheck-ui-foundation.sh"
declare -f planner_entity_get_id >/dev/null 2>&1 ||
  source "${_PLANNER_DMAP_DIR}/planner-ticket-validate.sh"

PLANNER_DESIGN_MAP_BEGIN='<!-- planner:design-map begin -->'
PLANNER_DESIGN_MAP_END='<!-- planner:design-map end -->'
PLANNER_DESIGN_MAP_HEADING='## Design map (written by the planner, rewritten on each run)'
_PLANNER_DMAP_LABEL_MAX=80

# _planner_dmap_cell — stdin as one table cell: one line, `|` escaped.
_planner_dmap_cell() {
  tr -d '\r' | tr '\n\t' '  ' | sed -e 's/^ *//' -e 's/ *$//' -e 's/|/\\|/g'
}

# _planner_dmap_label <spec> — the screen label, not yet escaped.
_planner_dmap_label() {
  local label
  label=$(_planner_body_section_prose "$1" "navigation path" | awk '
    /^[ \t]*[0-9]+[.)][ \t]+/ {
      s = $0; sub(/^[ \t]*[0-9]+[.)][ \t]+/, "", s); numbered = s; next
    }
    NF { s = $0; sub(/^[ \t]*([-*+][ \t]+)?/, "", s); plain = s }
    END { print (numbered != "" ? numbered : plain) }' | sed -e 's/[[:space:]]*$//')
  label="${label:0:${_PLANNER_DMAP_LABEL_MAX}}"
  printf '%s' "${label:--}"
}

# _planner_dmap_load — makes design_ref_parse available. rc 1 when design-ref.sh
# is not found.
_planner_dmap_load() {
  declare -f design_ref_parse >/dev/null 2>&1 && return 0
  local path
  path=$(planner_pipeline_lib_path design-ref.sh) || path=""
  [ -n "$path" ] || return 1
  # shellcheck source=/dev/null
  source "$path" 2>/dev/null
  declare -f design_ref_parse >/dev/null 2>&1
}

# _planner_dmap_none_reason <body> — the text after `none` on the
# `**Design:**` line (design_ref_parse checks it is there, it does not keep it).
_planner_dmap_none_reason() {
  declare -f _design_ref_section >/dev/null 2>&1 || return 0
  _design_ref_section "$1" |
    grep -m1 -iE '^[[:space:]]*\*\*design:?\*\*:?' |
    sed -E 's/^[[:space:]]*\*\*[Dd][Ee][Ss][Ii][Gg][Nn]:?\*\*:?[[:space:]]*//; s/^`?[Nn][Oo][Nn][Ee]`?//; s/^[[:space:]]*[-—–:,]*[[:space:]]*//; s/[[:space:]]*$//'
}

# _planner_dmap_design <spec> — one line: `F<TAB>file<TAB>file…` for a valid
# reference, `N<TAB>reason` for a stated none, `M` for everything else.
_planner_dmap_design() {
  local body f files=""
  body=$(cat "$1" 2>/dev/null)
  design_ref_parse "$body"
  case "${DESIGN_REF:-absent}" in
  present)
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      case "$f" in
      /* | '~'* | [A-Za-z]:[/\\]*)
        printf 'M\n'
        return 0
        ;;
      esac
      files+=$'\t'"$(printf '%s' "$f" | _planner_dmap_cell)"
    done <<<"$DESIGN_REF_FILES"
    if [ -n "$files" ]; then
      printf 'F%s\n' "$files"
    else
      printf 'M\n'
    fi
    ;;
  none)
    printf 'N\t%s\n' "$(_planner_dmap_none_reason "$body" | _planner_dmap_cell)"
    ;;
  *) printf 'M\n' ;;
  esac
}

planner_design_map_rows() {
  local init="$1" specs_dir="$2"
  [ -d "$specs_dir" ] || return 0
  # No spec with a Navigation Path: no row, and no pipeline library needed.
  [ -n "$(planner_ui_spec_candidates "$specs_dir")" ] || return 0
  _planner_dmap_load || return 2

  local ui rc=0
  ui=$(planner_ui_spec_slugs "$specs_dir") || rc=$?
  [ "$rc" -eq 0 ] || return 3
  ui=$(printf '%s\n' "$ui" | grep . | LC_ALL=C sort)
  [ -n "$ui" ] || return 0

  local slug spec id tmp
  tmp=$(mktemp) || return 1
  # One record per UI spec: slug \x1f label \x1f ticket \x1f design line.
  while IFS= read -r slug; do
    spec="${specs_dir}/${slug}.md"
    id=""
    # Only a created ticket has an id to show (status `created`).
    if declare -f planner_entity_get_id >/dev/null 2>&1 &&
      planner_entity_exists "$init" "ticket-${slug}" 2>/dev/null; then
      id=$(planner_entity_get_id "$init" "ticket-${slug}" 2>/dev/null | head -1) || id=""
    fi
    id=$(printf '%s' "$id" | _planner_dmap_cell)
    printf '%s\037%s\037%s\037%s\n' "$slug" \
      "$(_planner_dmap_label "$spec" | _planner_dmap_cell)" "${id:--}" "$(_planner_dmap_design "$spec")"
  done <<<"$ui" >"$tmp"

  # Two passes over the records: who names each file, then the rows.
  awk -F'\037' '
    FNR == NR {
      n = split($4, d, "\t")
      if (d[1] == "F") for (i = 2; i <= n; i++) if (!((d[i], $1) in seen)) {
        seen[d[i], $1] = 1
        users[d[i]] = (d[i] in users) ? users[d[i]] SUBSEP $1 : $1
      }
      next
    }
    FNR == 1 { print "| Screen | Design | Spec | Ticket |"; print "|---|---|---|---|" }
    {
      n = split($4, d, "\t")
      cell = "missing"
      if (d[1] == "N") cell = (d[2] != "") ? "none — " d[2] : "none"
      else if (d[1] == "F") {
        cell = ""
        for (i = 2; i <= n; i++) {
          also = ""
          m = split(users[d[i]], u, SUBSEP)
          # Records arrive sorted by slug, so the other slugs are sorted too.
          for (j = 1; j <= m; j++) if (u[j] != $1) also = also (also == "" ? "" : ", ") u[j]
          cell = cell (cell == "" ? "" : ", ") d[i] (also == "" ? "" : " (also: " also ")")
        }
      }
      printf "| %s | %s | %s | %s |\n", $2, cell, $1, $3
    }' "$tmp" "$tmp"
  rm -f "$tmp"
  return 0
}

# _planner_dmap_warn <init> <message> — the one warn line of a run that wrote
# nothing. Its own META step: no reader counts it as a Crosscheck finding.
_planner_dmap_warn() {
  planner_state_write "$1" META design-map warn "$2" >/dev/null 2>&1
  return 0
}

planner_design_map_update() {
  local init="$1" specs_dir="$2"
  local index="${specs_dir}/INDEX.md" rows rc=0 tmp blockf
  [ -d "$specs_dir" ] || return 0

  rows=$(planner_design_map_rows "$init" "$specs_dir" 2>/dev/null) || rc=$?
  case "$rc" in
  0) ;;
  2)
    _planner_dmap_warn "$init" "design-ref.sh not found (install ticket-auto-pipeline) — the design map was not written"
    return 0
    ;;
  3)
    _planner_dmap_warn "$init" "planned-ticket-body-check.sh not found (install ticket-auto-pipeline) — the design map was not written"
    return 0
    ;;
  *)
    _planner_dmap_warn "$init" "the design map rows could not be built (rc ${rc}) — INDEX.md was not changed"
    return 0
    ;;
  esac

  if [ ! -f "$index" ]; then
    [ -n "$rows" ] || return 0
  else
    if [ -z "$rows" ] && ! grep -qxF -- "$PLANNER_DESIGN_MAP_BEGIN" "$index"; then
      return 0
    fi
    # A begin marker with no end marker after it: replacing "the block" would
    # drop the rest of the file. Leave it to a person.
    if ! awk -v b="$PLANNER_DESIGN_MAP_BEGIN" -v e="$PLANNER_DESIGN_MAP_END" '
      $0 == b { if (open) bad = 1; open = 1; next }
      $0 == e { open = 0 }
      END { exit((bad || open) ? 1 : 0) }' "$index"; then
      _planner_dmap_warn "$init" "INDEX.md has a design-map begin marker with no end marker — the design map was not written"
      return 0
    fi
  fi

  blockf=$(mktemp) || {
    _planner_dmap_warn "$init" "no temp file — the design map was not written"
    return 0
  }
  tmp=$(mktemp "${index}.XXXXXX") || {
    rm -f "$blockf"
    _planner_dmap_warn "$init" "no temp file beside INDEX.md — the design map was not written"
    return 0
  }
  if [ -n "$rows" ]; then
    printf '%s\n%s\n\n%s\n%s\n' "$PLANNER_DESIGN_MAP_BEGIN" "$PLANNER_DESIGN_MAP_HEADING" \
      "$rows" "$PLANNER_DESIGN_MAP_END" >"$blockf"
  fi

  # The block is replaced where it stands. A first block goes in front of
  # the first block of another planner writer (the test-data writer always
  # moves its own block to the end, so this is the one order both writers
  # leave alone), else to the end after one blank line. Removing the block
  # also removes the one blank line written before it. Every other line is
  # kept; blank lines are held back only to decide that.
  awk -v b="$PLANNER_DESIGN_MAP_BEGIN" -v e="$PLANNER_DESIGN_MAP_END" -v blockf="$blockf" '
    function flush() { while (held > 0) { print ""; held-- } }
    BEGIN { while ((getline ln < blockf) > 0) blk[++nb] = ln }
    skip { if ($0 == e) skip = 0; next }
    $0 == b {
      skip = 1
      if (nb > 0 && !placed) {
        flush()
        for (i = 1; i <= nb; i++) print blk[i]
        placed = 1; body = 1
      } else {
        if (held > 0) held--
        flush()
      }
      next
    }
    nb > 0 && !placed && $0 ~ /^<!-- planner:.* begin -->$/ {
      flush()
      for (i = 1; i <= nb; i++) print blk[i]
      print ""
      placed = 1; body = 1
      print; next
    }
    $0 == "" { held++; next }
    { flush(); print; body = 1 }
    END {
      if (nb > 0 && !placed) {
        held = 0
        if (body) print ""
        for (i = 1; i <= nb; i++) print blk[i]
      } else flush()
    }' "$([ -f "$index" ] && printf '%s' "$index" || printf '%s' /dev/null)" >"$tmp" 2>/dev/null || {
    rm -f "$tmp" "$blockf"
    _planner_dmap_warn "$init" "INDEX.md could not be rewritten — the design map was not written"
    return 0
  }
  rm -f "$blockf"

  if [ -f "$index" ] && cmp -s "$tmp" "$index"; then
    rm -f "$tmp"
    return 0
  fi
  # mktemp files are 0600: keep the mode the index had, else the mode a plain
  # redirect would give under the current umask.
  if [ -f "$index" ]; then
    chmod --reference="$index" "$tmp" 2>/dev/null
  else
    chmod "$(printf '%o' $((0666 & ~$(umask))))" "$tmp" 2>/dev/null
  fi
  if ! mv -f "$tmp" "$index" 2>/dev/null; then
    rm -f "$tmp"
    _planner_dmap_warn "$init" "INDEX.md could not be replaced — the design map was not written"
  fi
  return 0
}
