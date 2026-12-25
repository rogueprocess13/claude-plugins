#!/usr/bin/env bash
# ── planner-intent-gate.sh ────────────────────────────────────────────────────
# Pre-flight gate for ticket-planner that validates grill-me intent documents
# before any initiative state is created.
#
# Resolves grill-seal.sh from the grill-me plugin through a three-level
# fallback. No bundled copy — a drifting duplicate would silently pass
# invalid seals (design D7).
#
# Exports:
#   _resolve_grill_seal       → path to grill-seal.sh or empty string
#   planner_intent_gate  <path>  → exit 0 (proceed) | non-zero (hard stop)
#   planner_intent_record <initiative_id> → writes META|intent|done, refuses
#                                           empty fields
#   planner_intent_brief <path>  → the sealed `## Original Brief`, verbatim
#                                  (grill-me 0.4.0+); exit 1 when absent
#   planner_intent_idea <path>   → the state log idea line (## Objective,
#                                  joined; the path when absent)
#   planner_intent_capture_brief <path> <state_dir>
#                                → writes the brief to artifacts/idea.txt;
#                                  prints PLANNER_INTENT_BRIEF=captured|absent
#   planner_intent_open_gaps <path> → `<dimension>\t<status>\t<gap>` per
#                                  `## Open Gaps` row (planner-open-gap-overlap)
#   planner_intent_verified_copy <initiative_id>
#                                → rc 0 artifacts/intent.md verifies and matches
#                                  META|intent|done; 2 no intent; 1 + reason
#
# Exit codes:
#   0 — gate passed, proceed
#   1 — intent file is blocked (NO_SEAL, MISMATCH, do-not-proceed)
#   2 — intent file not found or unreadable
#   3 — grill-seal.sh could not be resolved (install grill-me plugin)
#   4 — seal verification failed with unexpected error
#
# Environment:
#   PLANNER_REQUIRE_INTENT  — if "true", raw idea strings are refused
# ───────────────────────────────────────────────────────────────────────────────

# Sourceable library — no set -euo pipefail.

# Version-aware plugin-cache lookup (planner_cache_find) — issue #454.
# shellcheck source=planner-plugin-cache.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/planner-plugin-cache.sh"

# ── _resolve_grill_seal ───────────────────────────────────────────────────────
# Three-level fallback to locate grill-seal.sh from the grill-me plugin.
# Mirrors _resolve_branch_directive_checker in branch-directive-gen.sh exactly:
#   1. Plugin cache:  ~/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/{version}/lib/
#      (installed_plugins.json installPath, else newest by version — planner_cache_find)
#   2. Skills lib:    ~/.claude/skills/lib/
#   3. Relative path: ../grill-me/lib/ (from ticket-planner/lib/)
#
# Returns: path on stdout, or empty string if not found.
# ──────────────────────────────────────────────────────────────────────────────
_resolve_grill_seal() {
  local resolved script_dir

  # Level 1: Plugin cache (versioned — e.g. .../grill-me/0.1.0/lib/grill-seal.sh)
  resolved=$(planner_cache_find grill-me "lib/grill-seal.sh")
  if [ -n "$resolved" ] && [ -f "$resolved" ]; then
    echo "$resolved"
    return 0
  fi

  # Level 2: Skills lib (SessionStart hook copies lib/*.sh here)
  resolved="${HOME}/.claude/skills/lib/grill-seal.sh"
  if [ -f "$resolved" ]; then
    echo "$resolved"
    return 0
  fi

  # Level 3: Relative path from ticket-planner/lib/ to grill-me/lib/
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  resolved="${script_dir}/../../grill-me/lib/grill-seal.sh"
  if [ -f "$resolved" ]; then
    echo "$resolved"
    return 0
  fi

  echo ""
  return 1
}

# ── planner_intent_gate ───────────────────────────────────────────────────────
# Usage: planner_intent_gate <path-to-intent-file>
#
# Validates the intent file's seal and recommendation. Hard stops on:
#   - Missing or unreadable file (exit 2)
#   - NO_SEAL — file has no Intent Seal block (exit 1)
#   - MISMATCH — file was edited since sealing (exit 1)
#   - do-not-proceed — under-specified, user must re-grill (exit 1)
#   - Verifier not found — grill-me plugin missing (exit 3)
#
# Proceeds on:
#   - ready — silent proceed (exit 0)
#   - proceed-with-warnings — proceed with warning message (exit 0)
#
# On success, sets AND exports in the caller's shell:
#   PLANNER_INTENT_READINESS, PLANNER_INTENT_RECOMMENDATION,
#   PLANNER_INTENT_HASH, PLANNER_INTENT_PROFILE
# and also prints them as KEY=value lines on stdout. Call it directly (not in
# a `$(...)` command substitution, which runs in a subshell and discards the
# exported values) — or `eval "$(planner_intent_gate "$path")"`. The variables
# are cleared on entry, so a failed gate never leaves a previous run's values
# behind (#456).
# ──────────────────────────────────────────────────────────────────────────────
planner_intent_gate() {
  local intent_path="$1"

  # Clear any values from a previous call so a hard stop cannot leave stale
  # provenance behind for planner_intent_record to log.
  unset PLANNER_INTENT_READINESS PLANNER_INTENT_RECOMMENDATION \
    PLANNER_INTENT_HASH PLANNER_INTENT_PROFILE

  # File must exist
  if [ ! -f "$intent_path" ]; then
    echo "planner-intent-gate: intent file not found: ${intent_path}" >&2
    return 2
  fi

  # Resolve seal verifier
  local seal_script
  seal_script=$(_resolve_grill_seal)
  if [ -z "$seal_script" ]; then
    cat >&2 <<'MSG'
planner-intent-gate: grill-seal.sh could not be resolved.

The planner requires the grill-me plugin to verify intent documents.
Install it from the marketplace:

  claude plugins install grill-me

Or clone the repository and ensure grill-me/ is present alongside ticket-planner/.
MSG
    return 3
  fi

  # Verify the seal. Save/restore errexit rather than unconditionally
  # re-enabling it — this function is called from callers with and without
  # set -e, and must not change the caller's shell options either way.
  local verify_out verify_exit errexit_was_set=0
  case $- in *e*) errexit_was_set=1 ;; esac
  set +e
  verify_out=$(bash "$seal_script" verify "$intent_path" 2>&1)
  verify_exit=$?
  [ "$errexit_was_set" -eq 1 ] && set -e

  local seal_status
  seal_status=$(echo "$verify_out" | grep "^GRILL_SEAL_STATUS=" | cut -d= -f2)

  case "$verify_exit" in
  0) ;; # VALID — continue to recommendation check
  2)
    echo "planner-intent-gate: intent file not found or unreadable: ${intent_path}" >&2
    return 2
    ;;
  3)
    echo "planner-intent-gate: file is not a grill-me intent document (no seal found)." >&2
    echo "Run /grill-me first to validate and seal your idea." >&2
    return 1
    ;;
  4)
    echo "planner-intent-gate: intent file was edited since validation (seal mismatch)." >&2
    echo "Re-run /grill-me to re-validate and re-seal the file." >&2
    return 1
    ;;
  *)
    echo "planner-intent-gate: seal verification failed with unexpected exit code ${verify_exit}" >&2
    return 4
    ;;
  esac

  # Extract metadata
  local readiness recommendation profile generated
  readiness=$(echo "$verify_out" | grep "^GRILL_READINESS=" | cut -d= -f2)
  recommendation=$(echo "$verify_out" | grep "^GRILL_RECOMMENDATION=" | cut -d= -f2)
  profile=$(echo "$verify_out" | grep "^GRILL_PROFILE=" | cut -d= -f2)

  # Extract content hash from the seal: the LAST line in the exact form
  # grill-seal.sh verify validates (the same pattern), which is the line
  # _planner_intent_copy_check reads
  local content_hash
  content_hash=$(grep '^\*\*Content-Hash:\*\* sha256:[a-f0-9]\{64\}$' "$intent_path" | tail -1 | sed 's/.*sha256://')

  # Check recommendation
  case "$recommendation" in
  ready)
    # Proceed silently
    ;;
  proceed-with-warnings)
    echo "planner-intent-gate: intent document carries warnings (readiness=${readiness})." >&2
    echo "Planning will proceed, but review the open gaps in the intent document." >&2
    ;;
  do-not-proceed)
    echo "planner-intent-gate: intent document is blocked (readiness=${readiness}, recommendation=${recommendation})." >&2
    echo "The idea is under-specified. Re-run /grill-me to close the critical gaps." >&2
    return 1
    ;;
  *)
    echo "planner-intent-gate: unknown recommendation '${recommendation}'" >&2
    return 4
    ;;
  esac

  # Set and export metadata in the caller's shell (#456) — printing alone left
  # the caller with nothing to read unless it eval'd the output.
  export PLANNER_INTENT_READINESS="$readiness"
  export PLANNER_INTENT_RECOMMENDATION="$recommendation"
  export PLANNER_INTENT_HASH="$content_hash"
  export PLANNER_INTENT_PROFILE="$profile"

  # Also emit metadata on stdout for callers that capture/eval it
  echo "PLANNER_INTENT_READINESS=${readiness}"
  echo "PLANNER_INTENT_RECOMMENDATION=${recommendation}"
  echo "PLANNER_INTENT_HASH=${content_hash}"
  echo "PLANNER_INTENT_PROFILE=${profile}"

  return 0
}

# ── planner_intent_record ─────────────────────────────────────────────────────
# Usage: planner_intent_record <initiative_id>
#
# Writes the sealed-intent provenance entry
#   META|intent|done|<readiness>,<recommendation>,<hash>
# to the initiative's state log, from the PLANNER_INTENT_* variables set by a
# successful planner_intent_gate call. Requires planner-state.sh to be sourced.
#
# Fails loudly (return 1, nothing written) when readiness, recommendation or
# hash is empty — an empty provenance record (`,,`) is worse than none (#456).
#
# Fails the same way when the initiative's artifacts/intent.md is not the
# file the gate accepted: missing, not a valid sealed intent any more, or
# sealed with another hash than PLANNER_INTENT_HASH (_planner_intent_copy_check,
# the rule planner_intent_verified_copy uses). The file can change between
# the gate and the copy; the copy is what every phase agent reads, so it gets
# a provenance line only when it is the gated intent. Copy first, then record.
# ──────────────────────────────────────────────────────────────────────────────
planner_intent_record() {
  local initiative_id="$1"
  local readiness="${PLANNER_INTENT_READINESS:-}"
  local recommendation="${PLANNER_INTENT_RECOMMENDATION:-}"
  local hash="${PLANNER_INTENT_HASH:-}"

  if [ -z "$initiative_id" ]; then
    echo "planner-intent-gate: planner_intent_record requires an initiative id." >&2
    return 1
  fi

  local missing=""
  [ -z "$readiness" ] && missing="${missing} PLANNER_INTENT_READINESS"
  [ -z "$recommendation" ] && missing="${missing} PLANNER_INTENT_RECOMMENDATION"
  [ -z "$hash" ] && missing="${missing} PLANNER_INTENT_HASH"
  if [ -n "$missing" ]; then
    echo "planner-intent-gate: refusing to write META|intent|done — empty:${missing}." >&2
    echo "Run planner_intent_gate directly (not inside \$(...)) before recording." >&2
    return 1
  fi

  if ! declare -f planner_state_write >/dev/null 2>&1; then
    echo "planner-intent-gate: planner_state_write not defined — source planner-state.sh first." >&2
    return 1
  fi

  local dir reason
  if ! dir=$(planner_initiative_dir "$initiative_id" 2>/dev/null); then
    echo "planner-intent-gate: refusing to write META|intent|done — the initiative directory of '${initiative_id}' does not resolve." >&2
    return 1
  fi
  if ! reason=$(_planner_intent_copy_check "${dir}/artifacts/intent.md" "$hash"); then
    echo "planner-intent-gate: refusing to write META|intent|done — artifacts/intent.md is not the intent the gate accepted (${reason})." >&2
    echo "Copy the gated file there unchanged before recording, or run the gate again on the file as it is now." >&2
    return 1
  fi

  planner_state_write "$initiative_id" META intent done \
    "${readiness},${recommendation},${hash}"
}

# ── _planner_intent_copy_check ────────────────────────────────────────────────
# Usage: _planner_intent_copy_check <intent_file> <hash>
#
# Is <intent_file> a valid sealed intent whose seal hash is <hash>? The one
# rule behind planner_intent_record and planner_intent_verified_copy.
#   rc 0 — grill-me's own `grill-seal.sh verify` exits 0 on the file, the
#          hash line it validated is the last line of the file that is not
#          blank, and that line's hash equals <hash> (a `sha256:` prefix and
#          surrounding spaces are dropped from <hash>); nothing printed
#   rc 1 — one reason on stdout: `missing` (no readable file), `unresolved`
#          (no grill-seal.sh), `edited` (verify failed, or a line that is not
#          blank follows the hash line), `mismatch` (another hash, or <hash>
#          is empty)
# The seal hash is never recomputed here: grill-seal.sh is the one verifier.
#
# Which line. The verifier validates the LAST line of the exact form
# `**Content-Hash:** sha256:<64 lower-case hex>` (nothing after it on the
# line) and hashes only the bytes before that line. So this check reads that
# same line with that same form, never a looser one: a second hash line
# written another way is not the seal. And since no byte after the line is
# covered by the hash, a file with any text after it is refused: such text
# would reach every phase agent unchecked. Lines of spaces, tabs and CR only
# may follow.
# ──────────────────────────────────────────────────────────────────────────────
_planner_intent_copy_check() {
  local intent="$1" want="$2" seal file_hash
  if [ ! -f "$intent" ] || [ ! -r "$intent" ]; then
    echo "missing"
    return 1
  fi
  seal=$(_resolve_grill_seal)
  if [ -z "$seal" ]; then
    echo "unresolved"
    return 1
  fi
  if ! bash "$seal" verify "$intent" >/dev/null 2>&1; then
    echo "edited"
    return 1
  fi
  want=$(printf '%s' "$want" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/.*sha256://')
  # shellcheck disable=SC2016  # awk program, not shell
  if ! file_hash=$(LC_ALL=C awk '
    length($0) == 89 && /^\*\*Content-Hash:\*\* sha256:[a-f0-9]+$/ { h = substr($0, 26); after = 0; next }
    /[^ \t\r]/ { after = 1 }
    END { if (h == "" || after) exit 1; print h }' "$intent"); then
    echo "edited"
    return 1
  fi
  if [ -z "$file_hash" ] || [ "$file_hash" != "$want" ]; then
    echo "mismatch"
    return 1
  fi
  return 0
}

# ── planner_intent_brief ──────────────────────────────────────────────────────
# Usage: planner_intent_brief <path-to-intent-file>
#
# Prints the brief grill-me sealed in the intent's `## Original Brief` section
# (grill-me-verbatim-brief), with the `> ` / `>` line prefix removed, so the
# output is the brief byte for byte. Only lines before the first
# `## Intent Seal` heading count — anything after the seal is outside the
# hashed bytes. grill-me renders the section last, so the LAST such heading is
# taken: an evidence string earlier in the body cannot stand in for it. The
# section ends at the next `## ` heading; only `>`-prefixed lines belong to it.
#
# Returns 0 with the brief on stdout, 1 (nothing printed) when the intent has
# no such section (sealed before grill-me 0.4.0) or the file is unreadable.
# Run it only on a file planner_intent_gate has passed.
# ──────────────────────────────────────────────────────────────────────────────
planner_intent_brief() {
  local intent_path="${1:-}"
  [ -r "$intent_path" ] || return 1
  awk '
    /^## Intent Seal$/ { exit }
    /^## Original Brief$/ { n = 0; inside = 1; found = 1; next }
    inside && /^## / { inside = 0 }
    inside && /^>( |$)/ { line[++n] = substr($0, ($0 == ">") ? 2 : 3) }
    END {
      if (!found || n == 0) exit 1
      for (i = 1; i <= n; i++) print line[i]
    }
  ' "$intent_path"
}

# ── planner_intent_capture_brief ──────────────────────────────────────────────
# Usage: planner_intent_capture_brief <path-to-intent-file> <state_dir>
#
# When the sealed intent carries an `## Original Brief`, writes it verbatim to
# ${state_dir}/artifacts/idea.txt — the brief is the initiative's original
# idea, and Discovery reads it from there for the literal detail (field sets,
# request/response shapes, seed rows) the intent sections summarise. An older
# intent leaves idea.txt as planner_state_init wrote it.
#
# Prints PLANNER_INTENT_BRIEF=captured or PLANNER_INTENT_BRIEF=absent and
# returns 0 either way; returns 1 only when idea.txt cannot be written.
# ──────────────────────────────────────────────────────────────────────────────
planner_intent_capture_brief() {
  local intent_path="${1:-}" state_dir="${2:-}"
  local brief
  if [ -z "$state_dir" ]; then
    echo "planner-intent-gate: planner_intent_capture_brief requires <intent> <state_dir>." >&2
    return 1
  fi
  if ! brief=$(planner_intent_brief "$intent_path"); then
    echo "PLANNER_INTENT_BRIEF=absent"
    return 0
  fi
  mkdir -p "${state_dir}/artifacts" || return 1
  printf '%s\n' "$brief" >"${state_dir}/artifacts/idea.txt" || return 1
  echo "PLANNER_INTENT_BRIEF=captured"
}

# ── planner_intent_gate_check_require ─────────────────────────────────────────
# The check plan mode runs on its argument before anything else (SKILL.md,
# plan mode step 2). An existing file passes: the gate runs on it next.
#
# An argument that is not a file is a raw idea. Two refusals:
#   - One word (no blank in it) that ends in `.md` or starts with `./`, `../`,
#     `/` or `~/`: a mistyped intent path, not an idea. Without this the path
#     itself would become the idea and a whole plan would be built on it.
#     An idea is more than one word, so the message says to write it so.
#   - PLANNER_REQUIRE_INTENT=true: no raw idea is accepted.
#
# Usage: planner_intent_gate_check_require <argument>
# Returns 0 if OK to proceed (a file, or an accepted raw idea), 1 if refused
# (the reason is on stderr).
# ──────────────────────────────────────────────────────────────────────────────
planner_intent_gate_check_require() {
  local arg="$1"

  # Is it an existing file?
  if [ -f "$arg" ]; then
    return 0 # It's a file — gate runs separately
  fi

  # A lone path-like word with no such file.
  case "$arg" in
  *[[:space:]]*) ;;
  *.md | ./* | ../* | /* | "~/"*)
    echo "planner-intent-gate: intent file not found: ${arg}" >&2
    echo "The argument looks like a file path and no such file exists. Check the path." >&2
    echo "If it is the idea itself, write the idea in more than one word." >&2
    return 1
    ;;
  esac

  # It's a raw string. Check PLANNER_REQUIRE_INTENT.
  if [ "${PLANNER_REQUIRE_INTENT:-false}" = "true" ]; then
    echo "planner-intent-gate: PLANNER_REQUIRE_INTENT=true — raw idea strings are not accepted." >&2
    echo "Run /grill-me \"${arg}\" first to produce a validated intent document, then pass the file:" >&2
    echo "  /ticket-planner plan ./path/to/intent.md" >&2
    return 1
  fi

  return 0
}

# If executed directly
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  if [ $# -lt 1 ]; then
    echo "Usage: planner-intent-gate.sh <path-to-intent-file>" >&2
    exit 1
  fi
  planner_intent_gate "$1"
fi

# ── planner_intent_idea ───────────────────────────────────────────────────────
# Usage: planner_intent_idea <path-to-intent-file>
#
# Prints the state log's idea line for an accepted intent (plan-mode step 3):
# every line between `## Objective` and the next `## ` heading, blank lines
# dropped, joined with spaces, truncated to PLANNER_IDEA_MAX_LENGTH (default
# 2000). The `_None specified_` placeholder or a missing section falls back to
# the path. Phase agents read the whole document (artifacts/intent.md); this is
# only the idea line. The fallback is an empty-string check, never a pipeline's
# exit status: awk/sed exit 0 even when they match nothing.
# ──────────────────────────────────────────────────────────────────────────────
planner_intent_idea() {
  local path="${1:-}" idea
  idea=$(awk '/^## Objective$/{f=1;next}/^## /{f=0}f' "$path" 2>/dev/null |
    sed '/^[[:space:]]*$/d' | tr '\n' ' ' | sed 's/[[:space:]]*$//')
  if [ "$idea" = "_None specified_" ]; then idea=""; fi
  idea="${idea:-$path}"
  printf '%s\n' "${idea:0:${PLANNER_IDEA_MAX_LENGTH:-2000}}"
}

# ── planner_intent_open_gaps ──────────────────────────────────────────────────
# Usage: planner_intent_open_gaps <path-to-intent-file>
#
# Prints one line `<dimension>\t<status>\t<gap>` per row of the sealed
# intent's `## Open Gaps` table (planner-open-gap-overlap, design D3), in file
# order, for rows whose status is `partial` or `missing` and whose dimension
# matches `[a-z][a-z0-9_]*`. The header, the separator and the
# `_No open gaps …_` line print nothing. `\|` in a gap becomes `|`,
# `_Not specified_` becomes an empty gap, CR is stripped and a tab becomes a
# space (the output is TSV). A row with an unescaped `|` in its gap is not a
# row grill-me renders and is skipped.
#
# Section: the LAST line exactly `## Open Gaps` before the first
# `## Intent Seal` line (or the end of the file), up to the next `## ` heading.
# grill-me renders the real section after every evidence section, so an
# evidence string that renders a `## Open Gaps` line loses to it; brief lines
# are `> `-prefixed and cannot forge the heading. The scan deliberately does
# not stop at an `## Original Brief` line: an evidence string can render one
# too, and stopping there would hide the real section behind it.
#
# Returns 0 (also with no rows), 1 when the file cannot be read or has no such
# section. Writes nothing. Run it on a copy planner_intent_verified_copy has
# passed. awk under LC_ALL=C, no regex intervals (mawk); the file is read on
# stdin, so no path reaches awk's operand parsing (no other value enters awk).
# ──────────────────────────────────────────────────────────────────────────────
planner_intent_open_gaps() {
  local intent_path="${1:-}"
  [ -n "$intent_path" ] && [ -f "$intent_path" ] && [ -r "$intent_path" ] || return 1
  LC_ALL=C awk '
    { sub(/\r$/, "") }
    /^## Intent Seal$/ { exit }
    /^## Open Gaps$/ { n = 0; inside = 1; found = 1; next }
    inside && /^## / { inside = 0; next }
    !inside { next }
    /^\| [a-z][a-z0-9_]* \| (partial|missing) \| .* \|$/ {
      line = $0
      gsub(/\\\|/, "\001", line)
      line = substr(line, 3)
      p = index(line, " | "); dim = substr(line, 1, p - 1); line = substr(line, p + 3)
      p = index(line, " | "); st = substr(line, 1, p - 1); gap = substr(line, p + 3)
      sub(/ *\|$/, "", gap)
      if (index(gap, "|") > 0) next
      gsub(/\001/, "|", gap)
      gsub(/\t/, " ", gap)
      sub(/^ +/, "", gap); sub(/ +$/, "", gap)
      if (gap == "_Not specified_") gap = ""
      row[++n] = dim "\t" st "\t" gap
    }
    END {
      if (!found) exit 1
      for (i = 1; i <= n; i++) print row[i]
    }
  ' <"$intent_path"
}

# ── planner_intent_verified_copy ──────────────────────────────────────────────
# Usage: planner_intent_verified_copy <initiative_id>
#
# Is the initiative's artifacts/intent.md still the sealed intent the plan
# gate accepted? (planner-open-gap-overlap, design D3.) Read-only.
#   rc 2 — no intent: neither artifacts/intent.md nor a META|intent|done line
#          (a raw-idea initiative); nothing printed
#   rc 0 — the copy exists, grill-me's own `grill-seal.sh verify` (resolved by
#          _resolve_grill_seal, the gate's three-level fallback) exits 0 on it,
#          and its `**Content-Hash:**` equals the hash field of the latest
#          META|intent|done line; nothing printed
#   rc 1 — one reason on stdout: `missing` (no copy, or the initiative id does
#          not resolve), `unresolved` (no grill-seal.sh), `edited` (verify
#          failed), `mismatch` (hash differs from the log, or the log has none)
#
# Hash forms: intent.md carries `sha256:<hex>`; planner_intent_gate strips the
# prefix before planner_intent_record logs it, so the log holds bare `<hex>`.
# Both sides are stripped of any `sha256:` prefix before comparing (a
# hand-written log field with the prefix compares equal too). The file's value
# is the hash line grill-seal.sh verify validated, which must be the last line
# that is not blank (_planner_intent_copy_check), so neither an earlier
# evidence line nor a later line written another way can stand in for it.
# The seal hash itself is never recomputed here: grill-seal.sh is the one
# verifier (a drifting copy would pass bad seals).
# ──────────────────────────────────────────────────────────────────────────────
planner_intent_verified_copy() {
  local initiative_id="${1:-}" dir log intent log_hash=""
  if ! declare -f planner_initiative_dir >/dev/null 2>&1; then
    # shellcheck source=planner-state.sh
    source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/planner-state.sh"
  fi
  if ! dir=$(planner_initiative_dir "$initiative_id" 2>/dev/null); then
    echo "missing"
    return 1
  fi
  log="${dir}/state.log"
  intent="${dir}/artifacts/intent.md"

  # "x" marks "a done line exists" even when its hash field is empty.
  if [ -f "$log" ]; then
    log_hash=$(LC_ALL=C awk -F'|' '
      { sub(/\r$/, "") }
      $2 == "META" && $3 == "intent" && $4 == "done" { seen = 1; msg = $5 }
      END { if (seen) { n = split(msg, f, ","); print "x" f[n] } }
    ' <"$log")
  fi
  if [ ! -e "$intent" ] && [ -z "$log_hash" ]; then
    return 2
  fi
  _planner_intent_copy_check "$intent" "${log_hash#x}"
}
