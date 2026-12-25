#!/usr/bin/env bash
# prescan-docs.sh — deterministic graph-to-markdown distiller.
# Reads gitnexus MCP resource JSON (pre-fetched by the skill layer) and assembles
# the .ticket-auto/docs/ tree using jq. Zero LLM tokens — pure formatting.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

if ! command -v jq &>/dev/null; then
  echo "ERROR: jq is required but not installed. Install jq and retry." >&2
  exit 3
fi

_PD_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_PD_LIB_DIR="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"
if [ -f "$_PD_LIB_DIR/heartbeat.sh" ]; then
  source "$_PD_LIB_DIR/heartbeat.sh"
fi

# ── Usage ─────────────────────────────────────────────────────────────────────

usage() {
  cat >&2 <<'EOF'
Usage: prescan-docs.sh --repos-root <path> --repo-slug <slug> [options]

Assembles .ticket-auto/<slug>/docs/ from gitnexus JSON inputs.

Input options (at least one required):
  --clusters <file>     JSON file with gitnexus cluster/community data
  --routes <file>       JSON file with gitnexus route_map data
  --processes <file>    JSON file with gitnexus process data
  --tools <file>        JSON file with gitnexus tool_map data

Output options:
  --repos-root <path>   Path to REPOS_ROOT (required)
  --repo-slug <slug>    Repo slug for subdirectory (required)
  --update-meta          Update meta.json gitnexus stats after writing

UI route map (prescan-ui-routes.sh, no model call):
  --repo-path <path>    The repo itself. Also writes docs/ui-routes.md from its
                         frontend route files (removed when it has none) and
                         prints PRESCAN_DOCS_UI_ROUTES=written|none|unsupported
                         and PRESCAN_DOCS_UI_FRAMEWORK. `unsupported` (a
                         frontend whose routes are not read) also prints a
                         PRESCAN_DOCS_NOTE line naming it; `none` is silent.
  --ui-routes-only      With --repo-path: write only ui-routes.md and add or
                         drop its INDEX.md row in place; no other doc and no
                         other INDEX.md change. No gitnexus input needed.

INDEX.md: written new when there is none (or none with a Lookup by Topic
table). One that is there is kept: a row whose File cell names only docs that
are gone is dropped, a new doc gets a row at the end of its table, every
other line stays.

Flags:
  --help, -h            Show this help
EOF
  exit 1
}

# ── Helpers ────────────────────────────────────────────────────────────────────

_hb_fallback() {
  local section="$1" reason="${2:-unavailable}"
  if command -v hb_fallback &>/dev/null; then
    hb_fallback "prescan-docs" "fired" "$section: $reason" "{\"section\":\"$section\"}"
  fi
}

# Ensure a directory exists
_ensure_dir() {
  local dir="$1"
  mkdir -p "$dir"
}

# Write a file idempotently — only overwrite if content differs
_write_if_changed() {
  local path="$1" content="$2"
  local tmp="${path}.tmp.$$"
  echo "$content" >"$tmp"
  if [ -f "$path" ] && cmp -s "$tmp" "$path" 2>/dev/null; then
    rm -f "$tmp"
    return 0
  fi
  mv "$tmp" "$path"
  return 0
}

# ── Section writers ────────────────────────────────────────────────────────────

# Write services/*.md from cluster data
_write_services() {
  local docs_dir="$1" clusters_file="$2"

  if [ ! -f "$clusters_file" ] || [ ! -s "$clusters_file" ]; then
    _hb_fallback "services" "no cluster data"
    local services_dir="$docs_dir/services"
    _ensure_dir "$services_dir"
    cat >"$services_dir/.placeholder.md" <<'MD'
# Services

No gitnexus cluster data available. Services documentation will be generated
when gitnexus indexing is complete. Run `npx gitnexus analyze` on this repo.
MD
    return 0
  fi

  local services_dir="$docs_dir/services"
  _ensure_dir "$services_dir"
  rm -f "$services_dir/.placeholder.md"

  # Extract clusters from JSON — expects array of {name, description, symbols, ...}
  # Write one .md per cluster
  jq -c '.[]' "$clusters_file" 2>/dev/null | while IFS= read -r cluster; do
    local name desc symbols
    name=$(echo "$cluster" | jq -r '.name // .heuristicLabel // "unknown"' 2>/dev/null || echo "unknown")
    desc=$(echo "$cluster" | jq -r '.description // ""' 2>/dev/null || echo "")
    symbols=$(echo "$cluster" | jq -r '.symbols // [] | map(.name) | join(", ")' 2>/dev/null || echo "")

    # Sanitize name for filename
    local safe_name
    safe_name=$(echo "$name" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g' | sed 's/--*/-/g')

    _write_if_changed "$services_dir/${safe_name}.md" "# $name

${desc:+

$desc}

## Entry Points

${symbols:+$symbols}

## Dependencies

<!-- Populated by prescan agent during fan-out -->
"
  done
}

# Write routes.md from route_map data
_write_routes() {
  local docs_dir="$1" routes_file="$2"

  if [ ! -f "$routes_file" ] || [ ! -s "$routes_file" ]; then
    _hb_fallback "routes" "no route_map data"
    cat >"$docs_dir/routes.md" <<'MD'
# API Routes

| Route | Method | Handler | Middleware |
|-------|--------|---------|------------|

No route data available. Routes will be populated when gitnexus indexing is complete.
MD
    return 0
  fi

  local content
  content=$(jq -r '
    "# API Routes\n\n",
    "| Route | Method | Handler | Middleware |\n",
    "|-------|--------|---------|------------|\n",
    (.[]? | "| \(.route // .path // "?") | \(.methods // .method // "?") | \(.handler // "?") | \(.middleware // [] | join(", ") // "") |\n")
  ' "$routes_file" 2>/dev/null || true)

  if [ -z "$content" ] || [ "$content" = "# API Routes

| Route | Method | Handler | Middleware |
|-------|--------|---------|------------|
" ]; then
    _hb_fallback "routes" "empty route data"
    content=$(
      cat <<'MD'
# API Routes

| Route | Method | Handler | Middleware |
|-------|--------|---------|------------|

No route data extracted from gitnexus.
MD
    )
  fi

  _write_if_changed "$docs_dir/routes.md" "$content"
}

# Write processes.md skeleton from process data
_write_processes() {
  local docs_dir="$1" processes_file="$2"

  if [ ! -f "$processes_file" ] || [ ! -s "$processes_file" ]; then
    _hb_fallback "processes" "no process data"
    cat >"$docs_dir/processes.md" <<'MD'
# Execution Processes

| Process | Steps | Entry Point |
|---------|-------|-------------|

No process data available. Processes will be populated during agent fan-out.
MD
    return 0
  fi

  local content
  content=$(jq -r '
    "# Execution Processes\n\n",
    "| Process | Steps | Entry Point |\n",
    "|---------|-------|-------------|\n",
    (.[]? | "| \(.name // .heuristicLabel // "?") | \(.symbols | length // 0) | \(.entryPoint // .symbols[0].name // "?") |\n")
  ' "$processes_file" 2>/dev/null || true)

  if [ -z "$content" ]; then
    _hb_fallback "processes" "empty process data"
    return 0
  fi

  _write_if_changed "$docs_dir/processes.md" "$content"
}

# The one INDEX.md row for the UI route map. prescan-route.sh matches any of
# the " / "-separated keywords, so a ticket about a screen, page or UI route
# routes to it.
_UI_ROUTES_ROW="| UI route / screen / page | ui-routes.md |"

# Writes docs/ui-routes.md from the repo's route files and prints the two
# PRESCAN_DOCS_UI_* lines (plus a NOTE line for a framework it cannot read).
_write_ui_routes() {
  local docs_dir="$1" repo_path="$2" out status framework
  out=$(bash "$_PD_SCRIPT_DIR/prescan-ui-routes.sh" --repo "$repo_path" --out "$docs_dir/ui-routes.md") || {
    _hb_fallback "ui-routes" "route map script failed"
    printf 'PRESCAN_DOCS_UI_ROUTES=%q\n' "none"
    printf 'PRESCAN_DOCS_UI_FRAMEWORK=%q\n' "none"
    return 0
  }
  status=$(sed -n 's/^UI_ROUTES_STATUS=//p' <<<"$out")
  framework=$(sed -n 's/^UI_ROUTES_FRAMEWORK=//p' <<<"$out")
  printf 'PRESCAN_DOCS_UI_ROUTES=%q\n' "${status:-none}"
  printf 'PRESCAN_DOCS_UI_FRAMEWORK=%q\n' "${framework:-none}"
  if [ "$status" = unsupported ]; then
    printf 'PRESCAN_DOCS_NOTE=%q\n' "ui-routes skipped: $framework routes are not read"
    _hb_fallback "ui-routes" "$framework routes are not read"
  fi
  return 0
}

# Adds the UI route map row to an existing INDEX.md's Lookup by Topic table,
# or drops it when ui-routes.md is gone. Idempotent; the rest of the file is
# left as it is (INDEX.md may be the technical-writer agent's own).
_sync_index_ui_routes_row() {
  local docs_dir="$1" index="$1/INDEX.md" want=0 tmp
  [ -f "$index" ] || return 0
  [ -f "$docs_dir/ui-routes.md" ] && want=1
  tmp="${index}.tmp.$$"
  awk -v row="$_UI_ROUTES_ROW" -v want="$want" '
    BEGIN { in_topic = 0; done = 0 }
    $0 == row { next }
    {
      print
      if ($0 == "## Lookup by Topic") in_topic = 1
      else if (in_topic && $0 ~ /^\|[- ]+\|[- ]+\|$/ && !done) {
        if (want == 1) print row
        done = 1
        in_topic = 0
      }
    }
  ' "$index" >"$tmp" || {
    rm -f "$tmp"
    return 0
  }
  if cmp -s "$tmp" "$index"; then rm -f "$tmp"; else mv "$tmp" "$index"; fi
  return 0
}

# Keeps an existing INDEX.md and brings its two lookup tables in step with
# the docs on disk, the way _sync_index_ui_routes_row keeps its one row: a
# row whose File cell names only docs that are gone is dropped, a generated
# row whose doc no kept row of that table names is added at the table's end,
# and every other line (the technical-writer agent's keyword rows, text
# around the tables, a row for a path outside docs/) stays as it is. A table
# left with no row gets the `(no entries yet)` row.
# Args: docs_dir, rows file (lines `T|S<TAB>doc<TAB>row`).
# Returns 1, with INDEX.md untouched, when the file has no Lookup by Topic
# table to keep: the caller then writes it new.
_sync_index_rows() {
  local docs_dir="$1" rows_file="$2" index="$1/INDEX.md" tmp docs_list rc=0
  [ -s "$index" ] || return 1
  tmp="${index}.tmp.$$"
  docs_list="${index}.docs.$$"
  (cd "$docs_dir" && find . -type f -name '*.md' | sed 's|^\./||') >"$docs_list" 2>/dev/null || {
    rm -f "$docs_list"
    return 1
  }
  awk -v docs_list="$docs_list" -v rows_file="$rows_file" '
    function flush(   i, any) {
      any = kept
      for (i = 1; i <= ng; i++)
        if (gsec[i] == sec && !((sec SUBSEP gdoc[i]) in named)) {
          print grow[i]
          named[sec SUBSEP gdoc[i]] = 1
          any = 1
        }
      if (!any) print (placeholder != "" ? placeholder : "| (no entries yet) | |")
      phase = 0
    }
    # Sets alive / judged for the docs the last cell of a table row names.
    function judge(line,   cell, n, parts, tok, j) {
      alive = 0; judged = 0; nn = 0
      n = split(line, parts, "|")
      cell = (n >= 3) ? parts[n - 1] : ""
      while (match(cell, /[A-Za-z0-9_.\/{}-]+[.]md/)) {
        tok = substr(cell, RSTART, RLENGTH)
        cell = substr(cell, RSTART + RLENGTH)
        while (substr(tok, 1, 2) == "./") tok = substr(tok, 3)
        if (substr(tok, 1, 1) == "/" || index(tok, "..") || index(tok, "{")) {
          alive = 1
          continue
        }
        judged = 1
        if (tok in docs) { alive = 1; names[++nn] = tok }
      }
    }
    BEGIN {
      while ((getline line < docs_list) > 0) docs[line] = 1
      close(docs_list)
      while ((getline line < rows_file) > 0) {
        t1 = index(line, "\t"); rest = substr(line, t1 + 1); t2 = index(rest, "\t")
        if (!t1 || !t2) continue
        ng++
        gsec[ng] = substr(line, 1, t1 - 1)
        gdoc[ng] = substr(rest, 1, t2 - 1)
        grow[ng] = substr(rest, t2 + 1)
      }
      close(rows_file)
      phase = 0; found = 0
    }
    {
      if (phase == 2) {
        if (substr($0, 1, 1) == "|") {
          if (index($0, "(no entries yet)")) { placeholder = $0; next }
          judge($0)
          if (judged && !alive) next
          for (j = 1; j <= nn; j++) named[sec SUBSEP names[j]] = 1
          kept = 1
          print
          next
        }
        flush()
      }
      if ($0 == "## Lookup by Topic" || $0 == "## Lookup by Service") {
        sec = ($0 == "## Lookup by Topic") ? "T" : "S"
        phase = 1; kept = 0; placeholder = ""
      } else if (phase == 1 && $0 ~ /^\|[-: ]+\|[-: ]+\|$/) {
        phase = 2
        if (sec == "T") found = 1
      } else if (substr($0, 1, 1) == "#") {
        phase = 0
      }
      print
    }
    END {
      if (phase == 2) flush()
      if (!found) exit 3
    }
  ' "$index" >"$tmp" || rc=$?
  rm -f "$docs_list"
  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp"
    return 1
  fi
  if cmp -s "$tmp" "$index"; then rm -f "$tmp"; else mv "$tmp" "$index"; fi
  return 0
}

# Write INDEX.md with lookup tables
# This is the critical file: appraise Step 3a reads it for Tier 1 routing.
# An INDEX.md that is already there is kept: its tables only gain the rows of
# new docs and lose the rows of docs that are gone (_sync_index_rows), so a
# refresh does not undo the keyword rows a full scan wrote. It is written new
# when there is none, or none with a Lookup by Topic table.
_write_index() {
  local docs_dir="$1"
  local meta_path
  meta_path="$(dirname "$docs_dir")/meta.json"

  # Load cached doc_titles from meta.json (canonical title source).
  # Falls back to {} if meta.json is absent or has no doc_titles key.
  local doc_titles_json="{}"
  if [ -f "$meta_path" ]; then
    doc_titles_json=$(jq -r '.doc_titles // {}' "$meta_path" 2>/dev/null || echo "{}")
  fi

  # Resolve a service title: meta.json cache → heading scrape → basename fallback.
  _resolve_title() {
    local rel_path="$1" doc_path="$2"
    local title
    title=$(echo "$doc_titles_json" | jq -r --arg k "$rel_path" '.[$k] // empty' 2>/dev/null || true)
    if [ -n "$title" ]; then
      echo "$title"
      return
    fi
    # Only accept heading scrape if first line is actually a markdown heading
    local first_line
    first_line=$(head -1 "$doc_path" 2>/dev/null || echo "")
    case "$first_line" in
    '# '*) title=$(echo "$first_line" | sed 's/^# //') ;;
    esac
    if [ -n "$title" ]; then
      echo "$title"
      return
    fi
    basename "$doc_path" .md
  }

  local services_dir="$docs_dir/services"
  local topic_entries=""
  local service_entries=""
  local new_titles="{}"
  # The same rows as `T|S<TAB>doc<TAB>row` lines, for _sync_index_rows.
  local gen_rows=""

  # Build Lookup by Topic from doc files
  if [ -d "$services_dir" ] && [ -n "$(ls -A "$services_dir" 2>/dev/null)" ]; then
    for f in "$services_dir"/*.md; do
      [ -f "$f" ] || continue
      local basename rel_path service_name
      basename=$(basename "$f" .md)
      rel_path="services/${basename}.md"
      service_name=$(_resolve_title "$rel_path" "$f")
      topic_entries="${topic_entries}| ${service_name} | services/${basename}.md |\n"
      service_entries="${service_entries}| ${service_name} | services/${basename}.md |\n"
      gen_rows="${gen_rows}T\tservices/${basename}.md\t| ${service_name//\\/\\\\} | services/${basename}.md |\n"
      gen_rows="${gen_rows}S\tservices/${basename}.md\t| ${service_name//\\/\\\\} | services/${basename}.md |\n"
      # Track resolved title for write-back to meta.json
      new_titles=$(echo "$new_titles" | jq --arg k "$rel_path" --arg v "$service_name" '. + {($k): $v}' 2>/dev/null || echo "$new_titles")
    done
  fi

  # Persist resolved titles to meta.json (atomic tmp→mv).
  # Only writes if meta.json exists and new_titles is non-empty.
  if [ -f "$meta_path" ] && [ "$new_titles" != "{}" ]; then
    local tmp_meta="${meta_path}.tmp.$$"
    jq --argjson titles "$new_titles" '. + {doc_titles: $titles}' "$meta_path" >"$tmp_meta" 2>/dev/null || true
    if [ -s "$tmp_meta" ]; then
      mv "$tmp_meta" "$meta_path"
    else
      rm -f "$tmp_meta"
    fi
  fi

  # Add processes
  if [ -f "$docs_dir/processes.md" ]; then
    topic_entries="${topic_entries}| Processes | processes.md |\n"
    service_entries="${service_entries}| Processes | processes.md |\n"
    gen_rows="${gen_rows}T\tprocesses.md\t| Processes | processes.md |\nS\tprocesses.md\t| Processes | processes.md |\n"
  fi

  # Add routes
  if [ -f "$docs_dir/routes.md" ]; then
    topic_entries="${topic_entries}| API Routes | routes.md |\n"
    service_entries="${service_entries}| API Routes | routes.md |\n"
    gen_rows="${gen_rows}T\troutes.md\t| API Routes | routes.md |\nS\troutes.md\t| API Routes | routes.md |\n"
  fi

  # Add the UI route map
  if [ -f "$docs_dir/ui-routes.md" ]; then
    topic_entries="${topic_entries}${_UI_ROUTES_ROW}\n"
    gen_rows="${gen_rows}T\tui-routes.md\t${_UI_ROUTES_ROW}\n"
  fi

  # Add overview
  if [ -f "$docs_dir/overview.md" ]; then
    topic_entries="${topic_entries}| Architecture Overview | overview.md |\n"
    gen_rows="${gen_rows}T\toverview.md\t| Architecture Overview | overview.md |\n"
  fi

  # Add security surfaces
  if [ -f "$docs_dir/security-surfaces.md" ]; then
    topic_entries="${topic_entries}| Security | security-surfaces.md |\n"
    gen_rows="${gen_rows}T\tsecurity-surfaces.md\t| Security | security-surfaces.md |\n"
  fi

  if [ -s "$docs_dir/INDEX.md" ]; then
    local rows_file="$docs_dir/INDEX.md.rows.$$" synced=1
    printf '%b' "$gen_rows" >"$rows_file"
    _sync_index_rows "$docs_dir" "$rows_file" || synced=0
    rm -f "$rows_file"
    [ "$synced" = 0 ] || return 0
  fi

  if [ -z "$topic_entries" ]; then
    topic_entries="| (no entries yet) | |\n"
  fi
  if [ -z "$service_entries" ]; then
    service_entries="| (no entries yet) | |\n"
  fi

  local content
  content=$(
    printf '%s\n' \
      "# Prescan Index — $(basename "$(dirname "$docs_dir")")" \
      "" \
      "## Lookup by Topic" \
      "" \
      "| Topic | File |" \
      "|-------|------|" \
      "$(printf '%b' "$topic_entries")" \
      "" \
      "## Lookup by Service" \
      "" \
      "| Service | File |" \
      "|---------|------|" \
      "$(printf '%b' "$service_entries")"
  )

  _write_if_changed "$docs_dir/INDEX.md" "$content"
}

# ── Meta update ────────────────────────────────────────────────────────────────

_update_meta() {
  local meta_path="$1"
  local symbol_count="${2:-0}"
  local indexed="${3:-false}"

  if [ ! -f "$meta_path" ]; then
    return 0
  fi

  local tmp="${meta_path}.tmp.$$"
  jq --argjson sc "$symbol_count" --argjson idx "$indexed" \
    '. + {gitnexus_indexed: $idx, gitnexus_symbol_count: $sc}' \
    "$meta_path" >"$tmp" 2>/dev/null || true

  if [ -s "$tmp" ]; then
    mv "$tmp" "$meta_path"
  else
    rm -f "$tmp"
  fi
}

# ── Main ───────────────────────────────────────────────────────────────────────

main() {
  local repos_root="" repo_slug="" clusters_file="" routes_file="" processes_file="" tools_file=""
  local update_meta="false" repo_path="" ui_only="false"

  while [[ $# -gt 0 ]]; do
    case "$1" in
    --repos-root)
      repos_root="${2:-}"
      shift 2
      ;;
    --repo-slug)
      repo_slug="${2:-}"
      shift 2
      ;;
    --clusters)
      clusters_file="${2:-}"
      shift 2
      ;;
    --routes)
      routes_file="${2:-}"
      shift 2
      ;;
    --processes)
      processes_file="${2:-}"
      shift 2
      ;;
    --tools)
      tools_file="${2:-}"
      shift 2
      ;;
    --update-meta)
      update_meta="true"
      shift
      ;;
    --repo-path)
      repo_path="${2:-}"
      shift 2
      ;;
    --ui-routes-only)
      ui_only="true"
      shift
      ;;
    --help | -h)
      usage
      ;;
    *)
      echo "Unknown flag: $1" >&2
      usage
      ;;
    esac
  done

  if [ -z "$repos_root" ] || [ -z "$repo_slug" ]; then
    echo "ERROR: --repos-root and --repo-slug are required" >&2
    usage
  fi

  if [ "$ui_only" = "true" ] && [ -z "$repo_path" ]; then
    echo "ERROR: --ui-routes-only needs --repo-path" >&2
    usage
  fi
  if [ -n "$repo_path" ] && [ ! -d "$repo_path" ]; then
    echo "ERROR: --repo-path not found: $repo_path" >&2
    exit 1
  fi

  local docs_dir="$repos_root/.ticket-auto/$repo_slug/docs"
  local meta_path="$repos_root/.ticket-auto/$repo_slug/meta.json"

  _ensure_dir "$docs_dir"

  if [ "$ui_only" = "true" ]; then
    _write_ui_routes "$docs_dir" "$repo_path"
    _sync_index_ui_routes_row "$docs_dir"
    printf 'PRESCAN_DOCS_STATUS=%q\n' "done"
    printf 'PRESCAN_DOCS_DIR=%q\n' "$docs_dir"
    return 0
  fi
  _ensure_dir "$docs_dir/services"

  # Write structural docs from available gitnexus data
  if [ -n "$clusters_file" ]; then
    _write_services "$docs_dir" "$clusters_file"
  fi

  if [ -n "$routes_file" ]; then
    _write_routes "$docs_dir" "$routes_file"
  fi

  if [ -n "$processes_file" ]; then
    _write_processes "$docs_dir" "$processes_file"
  fi

  # The UI route map goes before INDEX.md, which lists it.
  if [ -n "$repo_path" ]; then
    _write_ui_routes "$docs_dir" "$repo_path"
  fi

  # Write INDEX.md, or bring an existing one in step with the docs on disk
  _write_index "$docs_dir"

  # Update meta if requested
  if [ "$update_meta" = "true" ]; then
    local symbol_count=0
    if [ -n "$clusters_file" ] && [ -f "$clusters_file" ]; then
      symbol_count=$(jq '[.[]?.symbols? // [] | length] | add // 0' "$clusters_file" 2>/dev/null || echo "0")
    fi
    # gitnexus_indexed reflects whether any real gitnexus JSON was supplied — not an assumption.
    local indexed="false"
    for f in "$clusters_file" "$routes_file" "$processes_file" "$tools_file"; do
      if [ -n "$f" ] && [ -s "$f" ]; then
        indexed="true"
        break
      fi
    done
    _update_meta "$meta_path" "$symbol_count" "$indexed"
  fi

  printf 'PRESCAN_DOCS_STATUS=%q\n' "done"
  printf 'PRESCAN_DOCS_DIR=%q\n' "$docs_dir"
}

# ── Dispatch ───────────────────────────────────────────────────────────────────

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
