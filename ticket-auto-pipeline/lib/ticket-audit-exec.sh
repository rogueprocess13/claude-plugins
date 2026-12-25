#!/usr/bin/env bash
# ticket-audit-exec.sh — Deterministic operations for ticket-audit-exec skill.
# Sourced from SKILL.md; each function is a self-contained operation.
# Reads recommendation checklist files, parses phase/items, manages file state.
#
# Usage (sourced):
#   source lib/ticket-audit-exec.sh
#   resolve_file ""           # => prints TARGET_FILE=...
#   parse_checklist "$file"   # => prints JSON with phase, items, counts
#
# Usage (CLI, skill-deterministic-extraction 6a — what SKILL.md runs; each
# fence is a fresh shell, so it never relies on functions sourced earlier):
#   ticket-audit-exec.sh run [--file F] [--dry-run]
#       Steps 0-2: resolve the file, parse it, print DRY_RUN, AUDIT_DIR,
#       TARGET_FILE, PHASE, SOURCE_ID, PENDING_NEEDS_INFO, PENDING_STRUCTURAL,
#       then one `ITEM=<needs-info|structural>|<state>|<id>|<detail>|
#       <detail_clean>|<all_ticket_ids>|<key>` line per pending/resumed item.
#       <key> is 8 hex of the sha256 of <detail>: it tells two items of one
#       ticket in one section apart. Exit 1 when no file resolves.
#   ticket-audit-exec.sh start <file> <ticket-id> <source-id> <needs-info|structural> [key]
#       Write-ahead `[>]`, then the dedup guard for <source-id>:<ticket-id>:<kind>
#       (with a key: `...:<kind>:<key>`, and only the item with that key is
#       marked). Last line PROCEED, or DEDUP (an audit comment already exists:
#       the item is marked done). Exit 0 either way.
#   ticket-audit-exec.sh done|failed <file> <ticket-id> [key]
#       `done` marks the ticket's item of the current phase only (Phase
#       needs-info: the Needs Info section; later: Structural and Drift);
#       with a key only the item with that key.
#       A key that is not 8 hex, or that no item of the ticket in that
#       section has, is exit 2 with nothing written.
#   ticket-audit-exec.sh advance <file> <needs-info-done|structural-done>
#   ticket-audit-exec.sh archive <file>
#       Archives when no item is pending (prints ARCHIVE_PATH), else prints
#       `PENDING — skipping archive`; reports an already-archived file.

set -eo pipefail

# ── File resolution ──────────────────────────────────────────────────────────────

# resolve_file [specified_path]
# If specified_path is non-empty: verify it exists, print TARGET_FILE=<path>.
# If empty: select most-recent .md from $AUDIT_DIR/recommendations/.
# Exits 1 if no file found.
resolve_file() {
  local specified="$1"

  # Source config for AUDIT_DIR
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  source "$SCRIPT_DIR/config.sh"

  if [ -n "$specified" ]; then
    if [ ! -f "$specified" ]; then
      echo "resolve_file error: file not found: $specified" >&2
      return 1
    fi
    echo "TARGET_FILE=$specified"
    return 0
  fi

  local rec_dir="${AUDIT_DIR}/recommendations"

  if [ ! -d "$rec_dir" ]; then
    echo "resolve_file error: directory not found: $rec_dir" >&2
    return 1
  fi

  # Sort by mtime descending, alpha descending tie-break
  local target
  target=$(ls -1t "$rec_dir"/*.md 2>/dev/null | while read -r f; do
    mtime=$(stat -c %Y "$f" 2>/dev/null || echo 0)
    printf '%s %s\n' "$mtime" "$f"
  done | sort -k1,1nr -k2,2r | head -1 | awk '{print $2}')

  if [ -z "$target" ] || [ ! -f "$target" ]; then
    echo "resolve_file error: no .md files found in $rec_dir" >&2
    return 1
  fi

  echo "TARGET_FILE=$target"
}

# ── Checklist parsing ───────────────────────────────────────────────────────────

# parse_checklist <file>
# Outputs JSON with: phase, source_id, needs_info_items (array),
# structural_items (array), pending_needs_info (count), pending_structural (count).
parse_checklist() {
  local file="$1"

  if [ ! -f "$file" ]; then
    echo '{"error":"file not found"}' >&2
    return 1
  fi

  # Extract Phase header
  local phase
  phase=$(grep -m1 '^Phase:' "$file" 2>/dev/null | sed 's/^Phase: *//' | tr -d '\r')
  case "$phase" in
  "needs-info") phase="needs-info" ;;
  "needs-info-done") phase="needs-info-done" ;;
  "structural-done") phase="structural-done" ;;
  *)
    if [ -n "$phase" ]; then
      echo "parse_checklist warning: unrecognized Phase '$phase', treating as needs-info" >&2
    fi
    phase="needs-info"
    ;;
  esac

  # Extract Source header
  local source_id
  source_id=$(grep -m1 '^Source:' "$file" 2>/dev/null | sed 's/^Source: *//' | tr -d '\r')
  if [ -z "$source_id" ]; then
    source_id="ticket-audit-exec:$(basename "$file" .md)"
  fi

  # Parse items by section
  local needs_info_json="[]"
  local structural_json="[]"
  local in_section="none"
  local needs_info_count=0
  local structural_count=0
  local ni_pending=0
  local st_pending=0

  while IFS= read -r line; do
    # Section detection
    if [[ "$line" =~ ^##\ Needs\ Info ]]; then
      in_section="needs-info"
      continue
    elif [[ "$line" =~ ^##\ Structural ]] || [[ "$line" =~ ^##\ Drift ]]; then
      in_section="structural"
      continue
    elif [[ "$line" =~ ^##\ (Goal\ Context|Ticket\ Inventory|Audit\ Summary) ]]; then
      in_section="none"
      continue
    fi

    # Item detection within sections
    local re_checkbox='^- \[.\] '
    if [ "$in_section" != "none" ] && [[ "$line" =~ $re_checkbox ]]; then
      # Extract ticket IDs (first and all) and detail
      local tid state detail
      tid=$(echo "$line" | sed -n 's/^- \[.\] *\([A-Z][A-Z]*-[0-9][0-9]*\).*/\1/p')
      # Extract all ticket IDs from the line (for merge/duplicate findings)
      all_tids=$(echo "$line" | grep -oE '[A-Z]+-[0-9]+' | tr '\n' ' ' | xargs)
      detail=$(echo "$line" | sed -n 's/^[^—]*— *//p')
      # Strip finding type prefix from detail to avoid redundancy (e.g., "needs-info: rest" → "rest")
      detail_clean=$(echo "$detail" | sed 's/^[^:]*: *//')
      local key
      key=$(_tae_item_key "$line")

      # Classify state (use variables for regex to avoid bash >/< issues)
      local re_complete='^- \[x\] '
      local re_failed='^- \[!\] '
      local re_resumed='^- \[>\] '
      if [[ "$line" =~ $re_complete ]]; then
        state="complete"
      elif [[ "$line" =~ $re_failed ]]; then
        state="failed"
      elif [[ "$line" =~ $re_resumed ]]; then
        state="resumed"
      else
        state="pending"
      fi

      # Build JSON entry
      local entry
      entry=$(jq -n \
        --arg tid "$tid" \
        --arg all_tids "$all_tids" \
        --arg state "$state" \
        --arg detail "$detail" \
        --arg detail_clean "$detail_clean" \
        --arg raw "$line" \
        --arg key "$key" \
        '{ticket_id: $tid, all_ticket_ids: $all_tids, state: $state, detail: $detail, detail_clean: $detail_clean, raw: $raw, key: $key}')

      if [ "$in_section" = "needs-info" ]; then
        needs_info_json=$(echo "$needs_info_json" | jq --argjson e "$entry" '. + [$e]')
        needs_info_count=$((needs_info_count + 1))
        if [ "$state" = "pending" ] || [ "$state" = "resumed" ]; then
          ni_pending=$((ni_pending + 1))
        fi
      elif [ "$in_section" = "structural" ]; then
        structural_json=$(echo "$structural_json" | jq --argjson e "$entry" '. + [$e]')
        structural_count=$((structural_count + 1))
        if [ "$state" = "pending" ] || [ "$state" = "resumed" ]; then
          st_pending=$((st_pending + 1))
        fi
      fi
    fi
  done <"$file"

  # Output as JSON
  jq -n \
    --arg phase "$phase" \
    --arg source_id "$source_id" \
    --argjson needs_info_items "$needs_info_json" \
    --argjson structural_items "$structural_json" \
    --argjson pending_needs_info "$ni_pending" \
    --argjson pending_structural "$st_pending" \
    --argjson total_needs_info "$needs_info_count" \
    --argjson total_structural "$structural_count" \
    '{
      phase: $phase,
      source_id: $source_id,
      needs_info_items: $needs_info_items,
      structural_items: $structural_items,
      pending_needs_info: $pending_needs_info,
      pending_structural: $pending_structural,
      total_needs_info: $total_needs_info,
      total_structural: $total_structural
    }'
}

# ── File mutations ──────────────────────────────────────────────────────────────

# _tae_item_key <checklist line>
# 8 hex of the sha256 of the item's detail (the text after the first dash,
# as parse_checklist reads it). The state mark is no part of it.
_tae_item_key() {
  local detail
  detail=$(printf '%s\n' "$1" | sed -n 's/^[^—]*— *//p')
  printf '%s' "$detail" | sha256sum | cut -c1-8
}

# _tae_item_lines <file> <ticket_id> <needs-info|structural> [key]
# Prints the line number of each item of the ticket in the sections
# parse_checklist reads as that kind (the same section rules); with a key
# only the items with that key.
_tae_item_lines() {
  local file="$1" tid="$2" kind="$3" key="${4:-}" line n=0 in_section="none"
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    if [[ "$line" =~ ^##\ Needs\ Info ]]; then
      in_section="needs-info"
    elif [[ "$line" =~ ^##\ (Structural|Drift) ]]; then
      in_section="structural"
    elif [[ "$line" =~ ^##\ (Goal\ Context|Ticket\ Inventory|Audit\ Summary) ]]; then
      in_section="none"
    elif [ "$in_section" = "$kind" ] && [[ "$line" == "- ["?"] $tid "* ]]; then
      if [ -z "$key" ] || [ "$(_tae_item_key "$line")" = "$key" ]; then
        echo "$n"
      fi
    fi
  done <"$file"
}

# _tae_key_ok <file> <ticket_id> <kind> <key>
# 0 for no key, or for a well-formed key that an item of the ticket in
# that kind's sections has; else 1 with one stderr line.
_tae_key_ok() {
  [ -n "$4" ] || return 0
  if [[ "$4" =~ ^[0-9a-f]{8}$ ]] && [ -n "$(_tae_item_lines "$1" "$2" "$3" "$4")" ]; then
    return 0
  fi
  echo "ticket-audit-exec: no $3 item of $2 has the key '$4'" >&2
  return 1
}

# _tae_mark <file> <ticket_id> <kind> <from> <to> [key]
# Rewrites the state of the ticket's items from <from> (a sed bracket
# atom) to <to>: with a kind only in that kind's sections, so the same
# ticket's item in the other section keeps its state; with no kind on
# every line of the ticket (the callers from before the kind existed).
_tae_mark() {
  local file="$1" tid="$2" kind="$3" from="$4" to="$5" key="${6:-}" n
  if [ -z "$kind" ]; then
    sed -i "s/^- \[$from\] \($tid \)/- [$to] \1/" "$file"
    return
  fi
  for n in $(_tae_item_lines "$file" "$tid" "$kind" "$key"); do
    sed -i "${n}s/^- \[$from\] /- [$to] /" "$file"
  done
}

# _tae_phase_kind <file>
# The kind of item the file's Phase header says is being worked on.
_tae_phase_kind() {
  case "$(grep -m1 '^Phase:' "$1" 2>/dev/null | sed 's/^Phase: *//' | tr -d '\r')" in
  needs-info-done | structural-done) echo "structural" ;;
  *) echo "needs-info" ;;
  esac
}

# write_ahead_mark <file> <ticket_id> [needs-info|structural] [key]
# Marks item as in-progress: "- [ ] TICKET" or "- [>] TICKET" → "- [>] TICKET"
# Idempotent — no-op if already [>] or [x] or [!].
write_ahead_mark() {
  local file="$1"
  local tid="$2"

  if [ ! -f "$file" ]; then
    echo "write_ahead_mark: file not found: $file" >&2
    return 1
  fi

  # Only change [ ] → [>]; leave [x], [!], [>] alone
  _tae_mark "$file" "$tid" "${3:-}" " " ">" "${4:-}"
  echo "write_ahead_mark: $tid marked [>]"
}

# mark_item_done <file> <ticket_id> [needs-info|structural] [key]
# Marks an in-progress or pending item as complete.
mark_item_done() {
  local file="$1"
  local tid="$2"

  _tae_mark "$file" "$tid" "${3:-}" "." "x" "${4:-}"
  echo "mark_item_done: $tid marked [x]"
}

# mark_item_failed <file> <ticket_id> [needs-info|structural] [key]
# Marks an in-progress or pending item as failed. An item that is already
# [x] or [!] keeps its state.
mark_item_failed() {
  local file="$1"
  local tid="$2"

  _tae_mark "$file" "$tid" "${3:-}" "[ >]" "!" "${4:-}"
  echo "mark_item_failed: $tid marked [!]"
}

# advance_phase <file> <new_phase>
# Updates the Phase header. Valid values: needs-info, needs-info-done, structural-done.
advance_phase() {
  local file="$1"
  local new_phase="$2"

  case "$new_phase" in
  "needs-info" | "needs-info-done" | "structural-done") ;;
  *)
    echo "advance_phase: invalid phase '$new_phase'" >&2
    return 1
    ;;
  esac

  # Replace Phase: line (only first occurrence)
  sed -i "0,/^Phase:.*/s/^Phase:.*/Phase: $new_phase/" "$file"
  echo "advance_phase: set to $new_phase"
}

# archive_checklist <file>
# Moves file to $AUDIT_DIR/archive/, creating directory if needed.
# Prints ARCHIVE_PATH=<path>.
archive_checklist() {
  local file="$1"

  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  source "$SCRIPT_DIR/config.sh"

  local archive_dir="${AUDIT_DIR}/archive"
  mkdir -p "$archive_dir"

  local archive_name
  archive_name=$(basename "$file")
  mv "$file" "${archive_dir}/${archive_name}"
  echo "ARCHIVE_PATH=${archive_dir}/${archive_name}"
}

# ── Query helpers ────────────────────────────────────────────────────────────────

# has_pending_items <file>
# Exit 0 if any [ ] or [>] items remain, exit 1 otherwise.
has_pending_items() {
  local file="$1"
  if grep -q '^- \[[ >]\]' "$file" 2>/dev/null; then
    return 0
  else
    return 1
  fi
}

# get_item_state <file> <ticket_id>
# Prints the current state character: ' ' (pending), '>' (resumed), 'x' (complete), '!' (failed).
get_item_state() {
  local file="$1"
  local tid="$2"
  local line
  line=$(grep -m1 "^\- \[.\] $tid " "$file" 2>/dev/null || echo "")
  if [ -z "$line" ]; then
    echo "?"
  else
    echo "$line" | sed -n 's/^- \[\(.\)\].*/\1/p'
  fi
}

# ── CLI ─────────────────────────────────────────────────────────────────────────
_tae_cli() {
  local cmd="${1:-}" lib
  lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  shift || true
  case "$cmd" in
  run)
    local dry=false file="" checklist
    while [ $# -gt 0 ]; do
      case "$1" in
      --file)
        [ $# -ge 2 ] || return 2
        file="$2"
        shift 2
        ;;
      --dry-run)
        dry=true
        shift
        ;;
      *)
        echo "Unknown flag: $1" >&2
        return 2
        ;;
      esac
    done
    # shellcheck source=config.sh
    source "$lib/config.sh"
    echo "DRY_RUN=$dry"
    echo "AUDIT_DIR=$AUDIT_DIR"
    local out
    out=$(resolve_file "$file") || return 1
    eval "$out"
    echo "TARGET_FILE=$TARGET_FILE"
    checklist=$(parse_checklist "$TARGET_FILE")
    jq -r '"PHASE=\(.phase)", "SOURCE_ID=\(.source_id)",
      "PENDING_NEEDS_INFO=\(.pending_needs_info)", "PENDING_STRUCTURAL=\(.pending_structural)"' <<<"$checklist"
    jq -r '(.needs_info_items[] | select(.state == "pending" or .state == "resumed") | ["needs-info"] + [.]),
      (.structural_items[] | select(.state == "pending" or .state == "resumed") | ["structural"] + [.]) |
      "ITEM=\(.[0])|\(.[1].state)|\(.[1].ticket_id)|\(.[1].detail)|\(.[1].detail_clean)|\(.[1].all_ticket_ids)|\(.[1].key)"' <<<"$checklist"
    ;;
  start)
    [ $# -eq 4 ] || [ $# -eq 5 ] || return 2
    case "$4" in needs-info | structural) ;; *) return 2 ;; esac
    local key="${5:-}"
    _tae_key_ok "$1" "$2" "$4" "$key" || return 2
    write_ahead_mark "$1" "$2" "$4" "$key"
    if bash "$lib/audit-comment-guard.sh" "$2" "$3:$2:$4${key:+:$key}" >/dev/null 2>&1; then
      mark_item_done "$1" "$2" "$4" "$key"
      echo "DEDUP"
    else
      echo "PROCEED"
    fi
    ;;
  done)
    [ $# -eq 2 ] || [ $# -eq 3 ] || return 2
    _tae_key_ok "$1" "$2" "$(_tae_phase_kind "$1")" "${3:-}" || return 2
    mark_item_done "$1" "$2" "$(_tae_phase_kind "$1")" "${3:-}"
    ;;
  failed)
    [ $# -eq 2 ] || [ $# -eq 3 ] || return 2
    _tae_key_ok "$1" "$2" "$(_tae_phase_kind "$1")" "${3:-}" || return 2
    mark_item_failed "$1" "$2" "$(_tae_phase_kind "$1")" "${3:-}"
    ;;
  advance)
    [ $# -eq 2 ] || return 2
    advance_phase "$1" "$2"
    ;;
  archive)
    [ $# -eq 1 ] || return 2
    # shellcheck source=config.sh
    source "$lib/config.sh"
    local arch="${AUDIT_DIR}/archive/$(basename "$1")"
    if [ ! -f "$1" ] && [ -f "$arch" ]; then
      echo "Already archived: $arch"
    elif has_pending_items "$1"; then
      echo "PENDING — skipping archive"
    else
      local out
      out=$(archive_checklist "$1") || return 1
      eval "$out"
      echo "ARCHIVE_PATH=$ARCHIVE_PATH"
    fi
    ;;
  *)
    sed -n '/^# Usage (CLI/,/already-archived file\./p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    return 2
    ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  _tae_cli "$@"
  exit $?
fi
