#!/usr/bin/env bash
# planner-spec-validate.sh — Deterministic spec file validation gate.
#
# Called between Specify and Epic Gen — the last checkpoint before irreversible
# Linear API calls. Validates that every spec file has required sections and
# parseable Signals JSON. Structural only — does NOT validate semantic correctness
# (that's what Review phase is for).
#
# Usage:
#   planner_spec_validate_all <initiative_id>
#     Returns: 0 if all spec files pass, 1 if any fail (reports each failure)
#     or the directory holds no spec file.
#
#   planner_spec_validate_one <spec_file>
#     Returns: 0 if spec passes, 1 if it fails.
#
#   planner_spec_has_section <spec_file> <name>
#     Returns: 0 when the spec holds a `## <name>` section, else 1.
#
# Sourceable library — no set -euo pipefail.

if ! declare -f planner_signals_block >/dev/null 2>&1; then
  # shellcheck source=planner-signals-block.sh
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/planner-signals-block.sh"
fi

# ── Required sections per spec ─────────────────────────────────────────────────

PLANNER_SPEC_REQUIRED_SECTIONS=(
  "## Title"
  "## Description"
  "## Labels"
  "## Signals"
)

# ── Section check ──────────────────────────────────────────────────────────────

# Does <spec_file> hold the section <name> (given without its `## `)? The
# heading rule of _planner_testdata_section (planner-crosscheck-testdata.sh),
# at level 2 only: a `## ` line outside a code fence (``` or ~~~) whose text
# starts with <name>, compared in lower case with `*` and `_` dropped. So
# `## Title: X` and `## **Labels**` count; `### Titles`, a fenced `## Labels`
# line and the words in a sentence do not.
# Usage: planner_spec_has_section <spec_file> <name>
planner_spec_has_section() {
  local spec_file="$1" name="$2"
  [ -r "$spec_file" ] || return 1
  # shellcheck disable=SC2016  # awk program, not shell
  LC_ALL=C _PSV_NAME="$name" awk '
    BEGIN { h = tolower(ENVIRON["_PSV_NAME"]) }
    { sub(/\r$/, "") }
    /^[ \t]*(```|~~~)/ { fence = !fence; next }
    fence { next }
    /^##[ \t]/ {
      line = tolower($0)
      sub(/^##[ \t]+/, "", line)
      gsub(/[*_]/, "", line)
      if (index(line, h) == 1) { found = 1; exit }
    }
    END { exit !found }
  ' "$spec_file"
}

# ── Validation ─────────────────────────────────────────────────────────────────

# Validate a single spec file has all required sections and valid Signals JSON.
# Usage: planner_spec_validate_one <spec_file>
# Returns: 0 if valid, 1 if invalid (reports each missing section to stderr).
planner_spec_validate_one() {
  local spec_file="$1"
  local failures=0

  if [ ! -f "$spec_file" ]; then
    echo "planner-spec-validate: spec file not found: $spec_file" >&2
    return 1
  fi

  # 1. Check required sections
  local section
  for section in "${PLANNER_SPEC_REQUIRED_SECTIONS[@]}"; do
    if ! planner_spec_has_section "$spec_file" "${section#\#\# }"; then
      echo "planner-spec-validate: $spec_file — missing section: $section" >&2
      failures=$((failures + 1))
    fi
  done

  # 2. Extract and validate Signals JSON block
  local signals_json
  signals_json=$(planner_signals_block "$spec_file" 2>/dev/null)

  if [ -z "$signals_json" ]; then
    echo "planner-spec-validate: $spec_file — missing or empty Signals JSON block" >&2
    failures=$((failures + 1))
  elif ! echo "$signals_json" | jq -es '.[]' >/dev/null 2>&1; then
    echo "planner-spec-validate: $spec_file — Signals JSON is not parseable" >&2
    failures=$((failures + 1))
  elif ! echo "$signals_json" | jq -es 'all(.[]; type == "object")' >/dev/null 2>&1; then
    echo "planner-spec-validate: $spec_file — Signals JSON is not an object" >&2
    failures=$((failures + 1))
  else
    # Validate required signal fields
    local missing_signal
    missing_signal=$(echo "$signals_json" | jq -r '
      ["services_identified","symbols_resolved","prior_art_found","complexity","exploration_depth"][] as $field |
      if has($field) | not then $field else empty end
    ' 2>/dev/null)
    if [ -n "$missing_signal" ]; then
      echo "planner-spec-validate: $spec_file — Signals JSON missing fields: $missing_signal" >&2
      failures=$((failures + 1))
    fi
  fi

  return $((failures > 0 ? 1 : 0))
}

# Validate all spec files in an initiative's artifacts/specs/ directory.
# Usage: planner_spec_validate_all <initiative_id>
# Returns: 0 if all pass, 1 if any fail or there is none.
planner_spec_validate_all() {
  local initiative_id="$1"
  local repos_root="${REPOS_ROOT:-}"
  [ -n "$repos_root" ] || {
    echo "ERROR: REPOS_ROOT is not set — refusing to guess (#459)" >&2
    return 1
  }
  local specs_dir="${repos_root}/.ticket-auto/initiatives/${initiative_id}/artifacts/specs"

  if [ ! -d "$specs_dir" ]; then
    echo "planner-spec-validate: specs directory not found: $specs_dir" >&2
    return 1
  fi

  local total=0 passed=0 failed=0
  local spec_file

  for spec_file in "$specs_dir"/*.md; do
    [ -f "$spec_file" ] || continue
    # Skip INDEX.md
    [ "$(basename "$spec_file")" = "INDEX.md" ] && continue

    total=$((total + 1))
    if planner_spec_validate_one "$spec_file"; then
      passed=$((passed + 1))
    else
      failed=$((failed + 1))
    fi
  done

  if [ "$total" -eq 0 ]; then
    echo "planner-spec-validate: no spec files in $specs_dir" >&2
    return 1
  fi

  echo "planner-spec-validate: $passed passed, $failed failed out of $total spec files"
  return $((failed > 0 ? 1 : 0))
}
