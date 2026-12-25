#!/usr/bin/env bash
# retro.sh — pipeline log aggregator for /ticket-retro
# Reads pipeline logs in a time window, extracts |META| failure events,
# builds failure histograms and complexity calibration data,
# and emits structured JSON to stdout.
#
# Usage:
#   retro.sh --window <N>d [--force] [<single-log-path>]
#   retro.sh --claude-scan | --render-sections <json> [...] | --github-post <dir>
#     (subcommands, see "Subcommands" below)
#   retro.sh --window 7d
#   retro.sh --window 1 --force ./logs/CRE-47-pipeline.log
#
# Output field catalogue — error_diagnostics.errors_by_ticket[<ticket>] is an
# array of heartbeat error events, each with (ticket-retro SKILL.md Step 3a.5
# reads these as {ERROR_CONTEXT}):
#   event      error event name (e.g. get-issue, flow-sh, jq-parse)
#   message    human-readable failure description
#   detail     structured key-value pairs (command, ticket, exit_code,
#              error_snippet, ...)
#   timestamp  when the failure occurred
#   category   retry, api or gate

# Sourcing this file defines only the helpers and subcommand functions
# below (retro_calibration_notes is the sourceable one); the source guard
# after them returns before any shell option is set or the aggregation runs
# (GitHub #420). SKILL.md Step 1.5 now runs `retro.sh --claude-scan`.

# ══════════════════════════════════════════════════════════════════════════════
# Claude Log Scan Helpers (used by --claude-scan)
# ══════════════════════════════════════════════════════════════════════════════

# scan_claude_log_failures <claude-log> <output-file>
# Grep for high-signal failure keywords, capped at 200 lines.
# Returns 1 if log file missing; 0 otherwise (empty output is valid).
scan_claude_log_failures() {
  local claude_log="$1"
  local output="$2"
  [ ! -f "$claude_log" ] && return 1
  grep -i -n \
    -e "permission denied" \
    -e "command not found" \
    -e "no such file" \
    -e "exit code" \
    -e "exited with" \
    -e "timeout" \
    -e "rate limit" \
    -e "429" \
    -e "STATE_ASSERTION_FAILED" \
    -e "EXEC_NO_ARTIFACT" \
    -e "fatal:" \
    -e "could not" \
    -e "unable to" \
    -e "failed to" \
    -e "|META|error|fail|" \
    "$claude_log" 2>/dev/null |
    head -200 >"$output"
  return 0
}

# correlate_failures_with_phase <claude-log> <failures-file> <output-file>
# Takes grep -n failure output (line_num:text), finds the most recent
# phase boundary above each failure, and writes a phase-grouped report.
# Phase boundaries are pipe-delimited lines where field 2 matches a
# known pipeline phase.
correlate_failures_with_phase() {
  local claude_log="$1"
  local failures_file="$2"
  local output="$3"

  [ ! -f "$failures_file" ] && return 1
  [ ! -s "$failures_file" ] && return 1

  # Build a sorted list of phase boundary line numbers and their phase names
  local boundary_file
  boundary_file="$(mktemp)"
  grep -n -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[^|]+\|(APPRAISE|EXEC|GATE|IMPLEMENT|VERIFY|PR-REVIEW|MAINTENANCE)\|' \
    "$claude_log" 2>/dev/null |
    cut -d: -f1 |
    while read -r b_ln; do
      phase=$(sed -n "${b_ln}p" "$claude_log" | cut -d'|' -f2)
      echo "${b_ln} ${phase}"
    done >"$boundary_file"

  local tmp_result
  tmp_result="$(mktemp)"

  local has_boundaries=0
  [ -s "$boundary_file" ] && has_boundaries=1

  while IFS=: read -r line_num rest; do
    local phase="Unknown"
    if [ "$has_boundaries" -eq 1 ]; then
      # Find the largest boundary line number <= this failure line
      local prev
      prev=$(awk -v target="$line_num" '$1 <= target { last=$0 } END { print last }' "$boundary_file")
      if [ -n "$prev" ]; then
        phase=$(echo "$prev" | awk '{print $2}')
      fi
    fi
    echo "${phase}|${line_num}|${rest}" >>"$tmp_result"
  done <"$failures_file"

  # Write grouped output
  {
    if [ "$has_boundaries" -eq 0 ]; then
      echo "<!-- Phase correlation unavailable — no phase boundary entries found in Claude log -->"
    fi
    for p in APPRAISE EXEC GATE IMPLEMENT VERIFY PR-REVIEW MAINTENANCE Unknown; do
      local count
      count=$(grep -c "^${p}|" "$tmp_result" 2>/dev/null || true)
      count=${count:-0}
      if [ "$count" -gt 0 ]; then
        echo ""
        echo "### ${p} phase — ${count} failure(s)"
        grep "^${p}|" "$tmp_result" | while IFS='|' read -r _ph _ln _rst; do
          echo "- line ${_ln}: ${_rst}"
        done
      fi
    done
  } >"$output"

  rm -f "$boundary_file" "$tmp_result"
  return 0
}

# ══════════════════════════════════════════════════════════════════════════════
# Subcommands (skill-deterministic-extraction 6a). Each runs instead of the
# aggregation when it is the first argument; none sets shell options.
#   retro.sh --claude-scan
#   retro.sh --render-sections <retro-json> [--scan-dir D] [--tickets-root R]
#   retro.sh --github-post <scratch-dir>
# ══════════════════════════════════════════════════════════════════════════════

# _retro_libs_dir: lib/ beside the skills (synced) or at the plugin root.
_retro_libs_dir() {
  local d
  d="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
  if [ -f "$d/../../lib/notes-parse.sh" ]; then echo "$d/../../lib"; else echo "$d/../lib"; fi
}

# retro_claude_scan — ticket-retro Step 1.5. Scans $CLAUDE_LOG_FILE (when set
# and present) into the private scratch dir: claude-log-failures.txt,
# -insights.txt (★ Insight blocks, 5 lines of context, first 100 lines),
# -hints.txt (RETRO|hint entries, first 50) and -correlated.txt (phase-
# grouped failures). Writes claude-log-scan.status (done|skipped) for
# --render-sections and prints RETRO_TMP=<dir> plus the status line.
retro_claude_scan() {
  local tmp f i h c
  tmp=$(bash "$(_retro_libs_dir)/ticket-tmp.sh") || return 1
  echo "RETRO_TMP=$tmp"
  f="$tmp/claude-log-failures.txt" i="$tmp/claude-log-insights.txt"
  h="$tmp/claude-log-hints.txt" c="$tmp/claude-log-correlated.txt"
  rm -f "$f" "$i" "$h" "$c"
  if [ -n "${CLAUDE_LOG_FILE:-}" ] && [ -f "$CLAUDE_LOG_FILE" ]; then
    scan_claude_log_failures "$CLAUDE_LOG_FILE" "$f" || true
    grep -n -A5 "★ Insight" "$CLAUDE_LOG_FILE" 2>/dev/null | head -100 >"$i" || true
    grep -n "RETRO|hint" "$CLAUDE_LOG_FILE" 2>/dev/null | head -50 >"$h" || true
    if [ -s "$f" ]; then
      correlate_failures_with_phase "$CLAUDE_LOG_FILE" "$f" "$c" || true
    fi
    echo done >"$tmp/claude-log-scan.status"
    echo "claude-log-scan: done"
  else
    echo skipped >"$tmp/claude-log-scan.status"
    echo "claude-log-scan: skipped (CLAUDE_LOG_FILE not set or file missing)"
  fi
}

# retro_calibration_notes <ticket> [tickets-root] — ticket-retro Step 1.6.
# Prints one `<ticket>\t<source>\t<fact>\t<corrected>` line per
# source=appraise CORRECTIONS entry, then per source=exec entry, in the
# ticket's notes.md. An unresolvable ticket dir prints nothing (best effort,
# never a blocker). Always returns 0.
retro_calibration_notes() {
  local tid="$1" root="${2:-.}" libs td src out n k
  libs=$(_retro_libs_dir)
  td=$(
    source "$libs/ticket-dir.sh" 2>/dev/null
    resolve_ticket_dir "$tid" "$root" 2>/dev/null
  ) || td=""
  [ -n "$td" ] && [ -f "$td/notes.md" ] || return 0
  for src in appraise exec; do
    out=$(
      set +eo pipefail
      source "$libs/corrections-parse.sh" 2>/dev/null
      set +eo pipefail
      # The corrections are read as text, three lines per record (fact,
      # source, corrected), never evaluated. An older corrections-parse.sh
      # with no record form: nothing is listed.
      declare -f get_corrections_records >/dev/null 2>&1 || exit 0
      {
        IFS= read -r n || n=0
        [[ "$n" =~ ^[0-9]+$ ]] || n=0
        for ((k = 0; k < n; k++)); do
          IFS= read -r f && IFS= read -r _s && IFS= read -r c || break
          printf '%s\t%s\t%s\t%s\n' "$tid" "$src" "$f" "$c"
        done
      } < <(get_corrections_records "$td/notes.md" "$src" 2>/dev/null)
    ) || true
    [ -z "$out" ] || printf '%s\n' "$out"
  done
  return 0
}

# retro_render_sections <retro-json> [--scan-dir D] [--tickets-root R] —
# ticket-retro Step 4's deterministic sections, in proposal order: Failure
# Histogram, Complexity Calibration, Complexity Calibration Notes (omitted
# when empty), Claude Log Failures and Agent Improvement Hints (both omitted
# unless claude-log-scan.status in D says done). Markdown on stdout.
retro_render_sections() {
  local json="$1" scan="" root="." pl_s pl_k cal t first
  shift
  while [ $# -ge 2 ]; do
    case "$1" in
    --scan-dir) scan="$2" ;;
    --tickets-root) root="$2" ;;
    *) return 2 ;;
    esac
    shift 2
  done
  [ $# -eq 0 ] && [ -f "$json" ] && jq -es '.[]' "$json" >/dev/null 2>&1 || {
    echo "retro: --render-sections needs a readable retro.sh JSON file" >&2
    return 2
  }

  echo "## Failure Histogram"
  echo
  pl_s=$(jq -r '.logs_by_source.planner.scanned // 0' "$json")
  pl_k=$(jq -r '.logs_by_source.planner.skipped // 0' "$json")
  if [ "$pl_s" != 0 ] || [ "$pl_k" != 0 ]; then
    echo "Sources scanned: ticket-auto $(jq -r '.logs_by_source["ticket-auto"].scanned // 0' "$json") log(s), planner $pl_s log(s)."
    echo
  fi
  if [ "$(jq -r '.failure_histogram // {} | length' "$json")" = 0 ]; then
    echo "No failures in this window."
  else
    echo "| Code | Count |"
    echo "|------|-------|"
    jq -r '.failure_histogram | to_entries | sort_by(-.value, .key)[] | "| \(.key) | \(.value) |"' "$json"
  fi
  echo

  cal=$(jq -c '.complexity_calibration // {}' "$json")
  echo "## Complexity Calibration"
  echo
  echo '| Declared \ Outcome | Smooth | Rough | Hard |'
  echo "|--------------------|--------|-------|------|"
  jq -r '.matrix as $m | ["simple", "complex"][] as $r |
    [(if $r == "complex" then "complex ⚠ confounded" else $r end),
     ($m[$r].Smooth // 0), ($m[$r].Rough // 0), ($m[$r].Hard // 0)] | @tsv' <<<"$cal" |
    while IFS=$'\t' read -r l a b c; do
      printf '| %-18s | %-6s | %-5s | %-4s |\n' "$l" "$a" "$b" "$c"
    done
  echo
  if [ "$(jq -r '.suppressed' <<<"$cal")" = true ]; then
    jq -r '"**False-simple rate:** suppressed — only \(.simple_row_n) simple ticket(s) this window (floor: \(.min_n))"' <<<"$cal"
  else
    local rate fs n
    rate=$(jq -r '.false_simple_rate // 0' <<<"$cal")
    fs=$(jq -r '(.matrix.simple.Rough // 0) + (.matrix.simple.Hard // 0)' <<<"$cal")
    n=$(jq -r '.simple_row_n // 0' <<<"$cal")
    LC_ALL=C printf '**False-simple rate:** %.3f (%s of %s simple tickets went Rough/Hard; lower is better)\n' "$rate" "$fs" "$n"
  fi
  if [ "$(jq -r '.false_simple_tickets // [] | length' <<<"$cal")" != 0 ]; then
    jq -r '"**False-simples:** " + ([.false_simple_tickets[] | "\(.ticket) (\(.outcome))"] | join(", "))' <<<"$cal"
  fi
  jq -r 'select(((.unscoreable.missing_declared // 0) + (.unscoreable.missing_outcome // 0)) > 0) |
    "**Unscoreable:** \(.unscoreable.missing_declared) missing declared, \(.unscoreable.missing_outcome) missing outcome"' <<<"$cal"
  echo
  echo "The complex row is shown for completeness only: a complex classification changes the"
  echo "treatment, so its outcomes are not scored."
  echo

  local notes="" tick tag
  while IFS=$'\t' read -r tick tag; do
    [ -n "$tick" ] || continue
    notes+=$(retro_calibration_notes "$tick" "$root" | awk -F'\t' -v tag="$tag" 'BEGIN{OFS="\t"} {$1 = $1 tag; print}')
    notes+=$'\n'
  done < <(
    jq -r '(.complexity_calibration.false_simple_tickets // [])[] | "\(.ticket)\t"' "$json"
    jq -r '(.complexity_predictions // [])[] | select(.declared == "complex" and .actual == "Smooth") | "\(.ticket)\t (complex, confounded)"' "$json"
  )
  notes=$(grep -v '^$' <<<"$notes" || true)
  if [ -n "$notes" ]; then
    echo "## Complexity Calibration Notes"
    echo
    echo "| Ticket | Source | Gap |"
    echo "|--------|--------|-----|"
    awk -F'\t' '{ g = $3; gsub(/\|/, "\\|", g); print "| " $1 " | " $2 " | " g " |" }' <<<"$notes"
    echo
    echo "**Corrected:**"
    awk -F'\t' '{ t = $1; sub(/ \(complex, confounded\)$/, "", t); print "- " t ": " $4 }' <<<"$notes"
    echo
  fi

  [ -n "$scan" ] && [ "$(cat "$scan/claude-log-scan.status" 2>/dev/null)" = done ] || return 0
  echo "## Claude Log Failures"
  echo
  if [ -s "$scan/claude-log-correlated.txt" ]; then
    cat "$scan/claude-log-correlated.txt"
  elif [ -s "$scan/claude-log-failures.txt" ]; then
    cat "$scan/claude-log-failures.txt"
  else
    echo "No failure signals detected in Claude log."
  fi
  echo
  echo "## Agent Improvement Hints"
  echo
  if [ ! -s "$scan/claude-log-insights.txt" ] && [ ! -s "$scan/claude-log-hints.txt" ]; then
    echo "No agent improvement hints found."
  else
    echo "### Insight Blocks"
    echo
    if [ -s "$scan/claude-log-insights.txt" ]; then cat "$scan/claude-log-insights.txt"; else echo "No ★ Insight blocks found."; fi
    echo
    echo "### Explicit Hints"
    echo
    if [ -s "$scan/claude-log-hints.txt" ]; then cat "$scan/claude-log-hints.txt"; else echo "No explicit RETRO|hint entries found."; fi
  fi
  echo
  return 0
}

# retro_github_post <scratch-dir> — ticket-retro Step 5.5a/5.5c/5.5d after
# the agent wrote <dir>/retro-input.json (5.5b). Sources github-issues.sh,
# checks gh auth, runs github_retro_process (threshold, state file, the
# github_retro_map_severity labels, create-vs-comment), removes the 5.5b
# files and prints GITHUB_STATUS=posted|skipped-auth|skipped-lib,
# GITHUB_CREATED, GITHUB_UPDATED and the result JSON. Always returns 0: the
# proposal is written either way.
retro_github_post() {
  local tmp="$1" libs result
  libs=$(_retro_libs_dir)
  if ! { [ -f "$libs/github-issues.sh" ] && [ -f "$libs/github-issue-retro.sh" ]; }; then
    echo "WARN: github-issues.sh / github-issue-retro.sh not found under $libs — skipping GitHub post"
    printf 'GITHUB_STATUS=skipped-lib\nGITHUB_CREATED=0\nGITHUB_UPDATED=0\n'
    return 0
  fi
  (
    # shellcheck source=../../lib/github-issues.sh
    source "$libs/github-issues.sh"
    # shellcheck source=../../lib/github-issue-retro.sh
    source "$libs/github-issue-retro.sh"
    if ! github_check_auth; then
      echo "WARN: gh CLI not authenticated — skipping GitHub post (proposal still written)"
      printf 'GITHUB_STATUS=skipped-auth\nGITHUB_CREATED=0\nGITHUB_UPDATED=0\n'
      exit 0
    fi
    result=$(github_retro_process "$tmp/retro-input.json") || result=""
    [ -n "$result" ] || result='{"created":[],"updated":[],"skipped":[]}'
    echo "GITHUB_STATUS=posted"
    echo "GITHUB_CREATED=$(jq '.created | length' <<<"$result" 2>/dev/null || echo 0)"
    echo "GITHUB_UPDATED=$(jq '.updated | length' <<<"$result" 2>/dev/null || echo 0)"
    echo "$result"
  )
  (cd "$tmp" 2>/dev/null && rm -f retro-input.json issue-body-*.md evidence-*.md) || true
  return 0
}

# ── Source guard (GitHub #420) ───────────────────────────────────────────
# When sourced, stop here: the caller wants the helpers above, not a full
# retro aggregation run inline in its own shell (with its errexit/pipefail
# leaking into that shell and its argument parsing reading the caller's $@).
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

_RETRO_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || _RETRO_SELF_DIR=""
# Shared scripts freshness (lib/lib-sync-check.sh): a plugin updated inside a
# running session fires no SessionStart, so this entry point brings
# ~/.claude/skills to the installed version itself. Acts only for an installed
# copy (under ~/.claude/skills or the plugin cache); a checkout does nothing.
# After a sync this file may have been rewritten under bash, so it runs itself
# again once (LIB_SYNC_REEXEC stops a second time). One `if`, which bash reads
# in full before it runs any of it. Fail-open; TICKET_LIB_SYNC_CHECK=off.
if [ -z "${LIB_SYNC_REEXEC:-}" ]; then
  for _ls_f in "$_RETRO_SELF_DIR/../lib/lib-sync-check.sh" "$_RETRO_SELF_DIR/../../lib/lib-sync-check.sh"; do
    if [ -f "$_ls_f" ]; then
      # shellcheck source=/dev/null
      source "$_ls_f" 2>/dev/null || true
      break
    fi
  done
  if declare -f lib_sync_entry >/dev/null 2>&1 && lib_sync_entry "${BASH_SOURCE[0]}"; then
    export LIB_SYNC_REEXEC=1
    exec bash "$0" "$@"
  fi
fi

case "${1:-}" in
--claude-scan)
  retro_claude_scan
  exit $?
  ;;
--render-sections)
  shift
  retro_render_sections "$@"
  exit $?
  ;;
--github-post)
  [ -n "${2:-}" ] || {
    echo "usage: retro.sh --github-post <scratch-dir>" >&2
    exit 2
  }
  retro_github_post "$2"
  exit $?
  ;;
esac

# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

WINDOW="7d"
POSITIONAL_LOG=""
FORCE_RESCAN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
  --window)
    WINDOW="$2"
    shift 2
    ;;
  --force)
    FORCE_RESCAN=1
    shift
    ;;
  *)
    POSITIONAL_LOG="$1"
    shift
    ;;
  esac
done

# ── Source the shared complexity parser ──────────────────────────────────
# Two install layouts (GitHub #600): the plugin cache keeps lib/ at the plugin
# root (<plugin>/skills/ticket-retro -> <plugin>/lib), the synced skills dir
# keeps it beside the skills (~/.claude/skills/ticket-retro -> ~/.claude/skills/lib).
_RETRO_DIR="$(dirname "$(readlink -f "$0")")"
if [ -f "$_RETRO_DIR/../../lib/notes-parse.sh" ]; then
  LIBS_DIR="$_RETRO_DIR/../../lib"
else
  LIBS_DIR="$_RETRO_DIR/../lib"
fi
# shellcheck source=../../lib/notes-parse.sh
source "$LIBS_DIR/notes-parse.sh" 2>/dev/null || {
  echo "retro: notes-parse.sh not found under $LIBS_DIR, using fallback" >&2
  get_complexity() {
    local ticket_dir="$1"
    local notes="$ticket_dir/notes.md"
    [ -f "$notes" ] || return 0
    grep -A3 '## Complexity' "$notes" 2>/dev/null |
      grep '^\*\*Score:' |
      awk '{print $2}' |
      tr -d '\r' ||
      true
  }
}

WINDOW_DAYS="${WINDOW%d}"
# The anchored per-ticket state dir (lib/log-dir.sh, state-root-anchor),
# else (legacy, with a warning) today's ./logs; STATE_ROOT_STRICT=true and
# unresolved exits 13.
LOGS_DIR="./logs"
if [ -f "$LIBS_DIR/log-dir.sh" ]; then
  # shellcheck source=../../lib/log-dir.sh
  source "$LIBS_DIR/log-dir.sh"
  _ld_rc=0
  ticket_log_dir_or_legacy_set "./logs" || _ld_rc=$?
  if [ "$_ld_rc" -ne 0 ]; then
    exit "$_ld_rc"
  fi
  LOGS_DIR="$TICKET_LOG_DIR_RESOLVED"
fi
# ticket-planner writes its own append-only state.log (same ISO|PHASE|STEP|STATUS|MSG
# convention) to a different root, filename, and identity key than ticket-auto's
# pipeline logs — see GitHub #177. PLANNER_INITIATIVES_DIR is overridable for tests;
# in production it's derived the same way the planner itself derives it
# (ticket-planner/lib/planner-state.sh:planner_initiative_dir).
PLANNER_INITIATIVES_DIR="${PLANNER_INITIATIVES_DIR:-${REPOS_ROOT:-$HOME/repos}/.ticket-auto/initiatives}"

# ── Cursor file for deduplication ────────────────────────────────────────
CURSOR_FILE="${CURSOR_FILE:-$HOME/.claude/state/ticket-retro/retro-cursor.json}"
declare -A CURSOR_MTIMES=()
declare -A SCANNED_MTIMES=()
LOGS_SKIPPED=0

if [ "$FORCE_RESCAN" -eq 0 ] && [ -f "$CURSOR_FILE" ]; then
  while IFS= read -r entry; do
    [ -z "$entry" ] && continue
    tid=$(echo "$entry" | jq -r '.ticket_id // empty' 2>/dev/null || true)
    mtime=$(echo "$entry" | jq -r '.log_mtime // 0' 2>/dev/null || true)
    [ -n "$tid" ] && [ "$mtime" -gt 0 ] 2>/dev/null && CURSOR_MTIMES["$tid"]="$mtime"
  done < <(jq -c 'to_entries[] | {ticket_id: .key, log_mtime: .value.log_mtime}' "$CURSOR_FILE" 2>/dev/null || true)
fi

# ── Log file discovery ───────────────────────────────────────────────────

declare -a LOG_FILES=()
declare -a LOG_SOURCES=() # index-aligned with LOG_FILES: "ticket-auto" | "planner"

if [ -n "$POSITIONAL_LOG" ]; then
  if [ -f "$POSITIONAL_LOG" ]; then
    LOG_FILES=("$POSITIONAL_LOG")
    LOG_SOURCES=("ticket-auto")
  fi
else
  if [ -d "$LOGS_DIR" ]; then
    while IFS= read -r -d '' log; do
      LOG_FILES+=("$log")
      LOG_SOURCES+=("ticket-auto")
    done < <(find "$LOGS_DIR" -name '*-pipeline.log' -mtime -"$WINDOW_DAYS" -print0 2>/dev/null || true)
  fi
  # ticket-planner source (#177) — same discovery shape, different root/glob.
  # Guarded on directory existence so a host with no planner runs (or
  # REPOS_ROOT unset/nonexistent) never touches this branch — ticket-auto-only
  # behaviour stays exactly as before.
  if [ -d "$PLANNER_INITIATIVES_DIR" ]; then
    while IFS= read -r -d '' log; do
      LOG_FILES+=("$log")
      LOG_SOURCES+=("planner")
    done < <(find "$PLANNER_INITIATIVES_DIR" -mindepth 2 -maxdepth 2 -name 'state.log' -mtime -"$WINDOW_DAYS" -print0 2>/dev/null || true)
  fi
fi

if [ ${#LOG_FILES[@]} -eq 0 ]; then
  echo "no pipeline logs found in window" >&2
  exit 1
fi

# ── Aggregation state ────────────────────────────────────────────────────

declare -A FAILURE_COUNT=()
# DET-SU-2: which tickets (or planner initiatives) produced each code, as
# "CODE<TAB>TID" lines, and each id's agent transcripts. Built at the same
# sites as FAILURE_COUNT, so a cursor-skipped log adds nothing to either.
FAILURE_PAIRS=""
declare -A TICKET_TRANSCRIPTS=() # tid -> newline-delimited capture paths

# _count_failure CODE — one occurrence of CODE in the current log ($ticket_id).
_count_failure() {
  FAILURE_COUNT["$1"]=$((${FAILURE_COUNT["$1"]:-0} + 1))
  FAILURE_PAIRS+="$1"$'\t'"$ticket_id"$'\n'
}
GATE_STOP_TOTAL=0
GATE_WARN_TOTAL=0
CROSSCHECK_BLOCKING_TOTAL=0
CROSSCHECK_WARN_TOTAL=0
LOGS_SCANNED=0
LOGS_WITH_FAILURES=0
declare -A LOGS_SCANNED_BY_SOURCE=(["ticket-auto"]=0 [planner]=0)
declare -A LOGS_SKIPPED_BY_SOURCE=(["ticket-auto"]=0 [planner]=0)
declare -A LOGS_WITH_FAILURES_BY_SOURCE=(["ticket-auto"]=0 [planner]=0)

# Build predictions as a JSON array string, one element at a time
PREDICTIONS_JSON="["
PRED_FIRST=1

# Complexity calibration (complexity-classifier-calibration): declared x
# actual confusion matrix. Only the declared=simple row yields a rate — a
# complex classification changes the treatment (delegated investigation,
# openspec plan, and a person's approval where one is recorded: in `auto`
# mode a complex ticket is approved by policy), so a complex ticket's outcome
# is confounded.
declare -A CAL_MATRIX=(
  [simple_Smooth]=0 [simple_Rough]=0 [simple_Hard]=0
  [complex_Smooth]=0 [complex_Rough]=0 [complex_Hard]=0
)
UNSCOREABLE_MISSING_DECLARED=0
UNSCOREABLE_MISSING_OUTCOME=0
FALSE_SIMPLE_JSON="["
FALSE_SIMPLE_FIRST=1

# Minimum declared=simple sample for a reportable false_simple_rate — the
# small-sample floor #367 (RETRO_CURSOR_METRIC_SKEW) gave complexity_accuracy,
# carried over: below it a 0/2 reads as a misleadingly perfect 0.000.
# Overridable for tests; production default is deliberately small since a
# 7d window can legitimately have few tickets.
COMPLEXITY_CALIBRATION_MIN_N="${COMPLEXITY_CALIBRATION_MIN_N:-3}"

# ── Process each log ─────────────────────────────────────────────────────

for _i in "${!LOG_FILES[@]}"; do
  log_file="${LOG_FILES[$_i]}"
  log_source="${LOG_SOURCES[$_i]}"
  local_has_failure=0

  if [ "$log_source" = "planner" ]; then
    # Planner state.log lives at initiatives/{INIT_ID}/state.log — the
    # initiative id is the parent directory name, not derivable from the
    # (fixed) filename the way ticket-auto's "{ID}-pipeline.log" is.
    ticket_id=$(basename "$(dirname "$log_file")")
  else
    stem=$(basename "$log_file" .log)
    ticket_id="${stem%-pipeline}"
  fi

  # ── Cursor dedup: skip if log hasn't changed since last scan ──────────
  # Keyed by ticket_id alone (no source prefix): ticket-auto ids (CRE-47) and
  # planner initiative ids (INIT-...) are disjoint namespaces by construction
  # (planner-state.sh:PLANNER_ID_PATTERN), so they can't collide — a flat key
  # already dedupes each source independently without a cursor-format change.
  #
  # ── Dedup scope vs. metrics scope (#367: RETRO_CURSOR_METRIC_SKEW) ──
  # The cursor exists to stop *re-reporting failures* that were already
  # surfaced in a prior retro run — it must not also gate the *metrics*
  # population (complexity calibration). A cursor-skipped log still contributes
  # its declared/actual complexity pair below; only the failure-histogram
  # scan (and, transitively, heartbeat dedup via SCANNED_MTIMES) stays gated
  # on the cursor, exactly as before.
  log_mtime=$(stat -c %Y "$log_file" 2>/dev/null || echo 0)
  cursor_skip=0
  if [ "$FORCE_RESCAN" -eq 0 ] && [ -n "${CURSOR_MTIMES[$ticket_id]:-}" ]; then
    stored_mtime="${CURSOR_MTIMES[$ticket_id]}"
    if [ "$log_mtime" -eq "$stored_mtime" ] 2>/dev/null; then
      cursor_skip=1
    fi
  fi

  if [ "$cursor_skip" -eq 1 ]; then
    LOGS_SKIPPED=$((LOGS_SKIPPED + 1))
    LOGS_SKIPPED_BY_SOURCE["$log_source"]=$((${LOGS_SKIPPED_BY_SOURCE[$log_source]:-0} + 1))
  else
    LOGS_SCANNED=$((LOGS_SCANNED + 1))
    LOGS_SCANNED_BY_SOURCE["$log_source"]=$((${LOGS_SCANNED_BY_SOURCE[$log_source]:-0} + 1))
    SCANNED_MTIMES["$ticket_id"]="$log_mtime"
  fi

  # Resolve ticket/artifact directory
  ticket_dir=""
  if [ "$log_source" = "planner" ]; then
    # Planner artifacts live at a fixed path relative to state.log — no
    # notes.md marker to grep for (that's ticket-auto's convention).
    _planner_artifact_dir="$(dirname "$log_file")/artifacts"
    [ -d "$_planner_artifact_dir" ] && ticket_dir="$_planner_artifact_dir"
  else
    notes_line=$(grep '|META|artifact|info|notes:' "$log_file" 2>/dev/null | tail -1 || true)
    if [ -n "$notes_line" ]; then
      notes_path=$(echo "$notes_line" | cut -d'|' -f5 | sed 's/^notes://')
      [ -n "$notes_path" ] && [ -f "$notes_path" ] && ticket_dir=$(dirname "$notes_path")
    fi
    # Anchored on the {ID}--slug convention — a bare "${ticket_id}*" let CRE-1
    # resolve to CRE-12--slug (another ticket's complexity) and CRE-18 to its
    # .ticket-auto/worktrees/CRE-18 checkout. Not depth-bounded: workspaces
    # nest ticket dirs (e.g. handovers/attorney/CRE-40--slug).
    [ -z "$ticket_dir" ] && ticket_dir=$(find . \( -name .git -o -name .ticket-auto -o -name node_modules \) -prune -o \
      -type d -name "${ticket_id}--*" -print -quit 2>/dev/null || true)
  fi

  # ── Scan for failures ─────────────────────────────────────────────────
  # Gated on cursor_skip: this is the dedup surface the cursor exists to
  # protect (don't re-report a failure already surfaced in a prior retro
  # run). It must stay gated even though the complexity-metrics pairing
  # below (population scope) does not (#367).
  if [ "$cursor_skip" -eq 0 ]; then
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      IFS='|' read -r _ts phase step status msg <<<"$line"
      [ "$phase" != "META" ] && [ "$phase" != "GATE" ] && continue

      if [ "$phase" = "GATE" ] && [ "$step" = "gate" ] && [ "$status" = "fail" ]; then
        # gate-check.sh's own entry-gate hold line (GitHub #319) — a distinct,
        # earlier-stage event from the META|gate-stop| hard-stop codes below.
        # Those codes are designed with an UPPERCASE_CODE first token (see
        # lib/gate-check.sh's gate-stop _plog calls), so `awk '{print $1}'`
        # reliably recovers a stable bucket key. gate-check.sh's hold messages
        # have no such token — they're free prose ("held: complex ticket",
        # "held: plan missing 2/4 verification prerequisites (mode=...)") — so
        # bucketing by first word would collapse structurally distinct holds
        # (e.g. both "plan missing ... (mode=build ...)" and "plan missing ...
        # (mode=ui ...)" start with "plan") into one bucket and lose exactly the
        # signal the histogram exists for. Instead, match the known hold-message
        # shapes emitted by lib/gate-check.sh (kept in sync with it) and fall
        # back to a generic normalized-first-word key for any future hold
        # message not yet classified here — visibly "UNCLASSIFIED"-shaped so a
        # maintainer notices and adds a real case instead of the bucket silently
        # staying meaningless.
        case "$msg" in
        *"critique-plan cross-validation failed"*)
          _gate_hold_key="CRITIQUE_CROSS_VALIDATION"
          ;;
        *"content quality score"*)
          _gate_hold_key="CONTENT_QUALITY_SCORE"
          ;;
        *"plan missing"*"verification prerequisites"*)
          _gate_hold_key="MISSING_VERIFICATION_PREREQS"
          ;;
        *"complex ticket"*)
          _gate_hold_key="COMPLEX_TICKET"
          ;;
        *"manual mode"*)
          _gate_hold_key="MANUAL_MODE"
          ;;
        *"held: default"*)
          _gate_hold_key="DEFAULT_FALLBACK"
          ;;
        *)
          _gate_hold_key=$(echo "$msg" | grep -oP '(?<=held: )[a-z_-]+' | head -1 | tr '[:lower:]-' '[:upper:]_')
          [ -z "$_gate_hold_key" ] && _gate_hold_key="UNCLASSIFIED"
          ;;
        esac
        code="GATE_HELD_${_gate_hold_key}"
        _count_failure "$code"
        local_has_failure=1
        continue
      fi

      [ "$phase" != "META" ] && continue

      if [ "$step" = "gate-stop" ] && [ "$status" = "fail" ]; then
        GATE_STOP_TOTAL=$((GATE_STOP_TOTAL + 1))
        code=$(echo "$msg" | awk '{print $1}')
        _count_failure "$code"
        local_has_failure=1
      elif [ "$step" = "gate-warn" ] && [ "$status" = "info" ]; then
        # Warn-only completeness-gate telemetry (RETURN_INCOMPLETE) — kept
        # separate from GATE_STOP_TOTAL/FAILURE_COUNT since these never halt
        # the pipeline; counted so Phase 2 can measure the false-positive rate.
        GATE_WARN_TOTAL=$((GATE_WARN_TOTAL + 1))
      elif [ "$step" = "crosscheck" ] && [ "$status" = "fail" ]; then
        # ticket-planner Crosscheck blocking finding (#176). Histogram by CODE
        # like gate-stop, not by step name — "crosscheck" alone would collapse
        # every distinct finding code (CITATION_UNRESOLVED, RESOLUTION_NOT_-
        # PROPAGATED, ...) into one bucket and lose the signal #176 wants.
        CROSSCHECK_BLOCKING_TOTAL=$((CROSSCHECK_BLOCKING_TOTAL + 1))
        code=$(echo "$msg" | awk '{print $1}')
        _count_failure "$code"
        local_has_failure=1
      elif [ "$step" = "crosscheck" ] && [ "$status" = "warn" ]; then
        # Non-blocking Crosscheck finding, written as "info <CODE> <message>"
        # (see planner-crosscheck.sh:_planner_crosscheck_emit_finding) — code
        # is the second token, not the first. Counted separately, never in
        # FAILURE_COUNT, so it can't be mistaken for a blocking finding (#176
        # AC4).
        CROSSCHECK_WARN_TOTAL=$((CROSSCHECK_WARN_TOTAL + 1))
      elif [ "$status" = "fail" ] && [ "$step" != "schema" ] && [ "$step" != "migration" ]; then
        _count_failure "$step"
        local_has_failure=1
      fi
    done <"$log_file"
  fi

  if [ "$local_has_failure" -eq 1 ]; then
    if [ "$log_source" != "planner" ]; then
      for _tr in "$(dirname "$log_file")/${ticket_id}"-*-agent.log; do
        [ -f "$_tr" ] && TICKET_TRANSCRIPTS["$ticket_id"]+="$_tr"$'\n'
      done
    fi
    LOGS_WITH_FAILURES=$((LOGS_WITH_FAILURES + 1))
    LOGS_WITH_FAILURES_BY_SOURCE["$log_source"]=$((${LOGS_WITH_FAILURES_BY_SOURCE[$log_source]:-0} + 1))
  fi

  # Complexity calibration (declared vs. actual) is ticket-auto-
  # specific — planner initiatives have no notes.md complexity score or
  # Smooth/Rough/Hard outcome label. Its analogous quality signal is the
  # Crosscheck finding rate, already reported via crosscheck_*_total (#177).
  # Deliberately NOT gated on cursor_skip (#367: RETRO_CURSOR_METRIC_SKEW) —
  # this is the metrics population, computed over every ticket-auto log in
  # the window regardless of what the cursor left unread.
  [ "$log_source" = "planner" ] && continue

  # ── Complexity prediction pair ─────────────────────────────────────────
  declared="null"
  if [ -n "$ticket_dir" ] && [ -d "$ticket_dir" ]; then
    d=$(get_complexity "$ticket_dir" || true)
    [ -n "$d" ] && declared="$d"
  fi

  actual="null"
  actual_source="missing"
  # Read the dedicated outcome-label-check.sh marker instead of parsing the
  # free-prose IMPLEMENT|implement|done| message — that message's phrasing
  # varies per agent and broke every comma/regex heuristic tried so far
  # (GitHub #148).
  outcome_line=$(grep '|META|outcome-label|info|' "$log_file" 2>/dev/null | tail -1 || true)
  if [ -n "$outcome_line" ]; then
    actual=$(echo "$outcome_line" | cut -d'|' -f5)
    actual_source="log"
  fi

  # Append to predictions JSON array
  [ "$PRED_FIRST" -eq 1 ] && PRED_FIRST=0 || PREDICTIONS_JSON+=", "
  PREDICTIONS_JSON+="{\"ticket\":\"$ticket_id\",\"declared\":\"$declared\",\"actual\":\"$actual\",\"actual_source\":\"$actual_source\"}"

  # Calibration matrix. An incomplete pair is counted, not dropped, so a
  # shrinking denominator stays visible: missing_declared is an appraise-side
  # gap, missing_outcome an implement-side one. A log missing both counts in
  # both. A value outside the matrix vocabulary counts as missing.
  _d_lower=$(echo "$declared" | tr '[:upper:]' '[:lower:]')
  case "$_d_lower" in simple | complex) ;; *) _d_lower="" ;; esac
  case "$actual" in Smooth | Rough | Hard) _a_cell="$actual" ;; *) _a_cell="" ;; esac
  [ -z "$_d_lower" ] && UNSCOREABLE_MISSING_DECLARED=$((UNSCOREABLE_MISSING_DECLARED + 1))
  [ -z "$_a_cell" ] && UNSCOREABLE_MISSING_OUTCOME=$((UNSCOREABLE_MISSING_OUTCOME + 1))
  if [ -n "$_d_lower" ] && [ -n "$_a_cell" ]; then
    CAL_MATRIX["${_d_lower}_${_a_cell}"]=$((${CAL_MATRIX["${_d_lower}_${_a_cell}"]} + 1))
    if [ "$_d_lower" = "simple" ] && [ "$_a_cell" != "Smooth" ]; then
      [ "$FALSE_SIMPLE_FIRST" -eq 1 ] && FALSE_SIMPLE_FIRST=0 || FALSE_SIMPLE_JSON+=", "
      FALSE_SIMPLE_JSON+="{\"ticket\":\"$ticket_id\",\"outcome\":\"$_a_cell\"}"
    fi
  fi
done

PREDICTIONS_JSON+="]"
FALSE_SIMPLE_JSON+="]"

# ── Heartbeat log parsing ──────────────────────────────────────────────────

declare -A HB_FALLBACK_COUNT=()
declare -A HB_DECISION_COUNT=()
declare -A HB_RETRY_COUNT=()
HB_LOGS_SCANNED=0
HB_LOGS_WITH_DATA=0

# Error diagnostics state — populated from retry/api/gate fail events
# errors_by_ticket: JSON fragment built as an object string
declare -A TICKET_ERROR_EVENTS=() # ticket_id -> newline-delimited JSON event objects
TOTAL_ERROR_COUNT=0
declare -A ERROR_CATEGORY_HIST=() # event_name -> count

# ── _build_error_event ──────────────────────────────────────────────────────────
# Build a single JSON error event object for retro diagnostics.
# Usage: _build_error_event <category> <event> <message> <timestamp> [detail]
_build_error_event() {
  local category="$1" event="$2" msg="$3" ts="$4" detail="$5"
  local _detail_obj="{}"
  [ -n "$detail" ] && [ "$detail" != "{}" ] && _detail_obj=$(echo "$detail" | jq -c '.' 2>/dev/null || echo "{}")
  jq -c -n \
    --arg category "$category" --arg event "$event" \
    --arg message "$msg" --arg timestamp "$ts" \
    --argjson detail "$_detail_obj" \
    '{category: $category, event: $event, message: $message, timestamp: $timestamp, detail: $detail}'
}

for _i in "${!LOG_FILES[@]}"; do
  log_file="${LOG_FILES[$_i]}"
  # Heartbeat logs are a ticket-auto-only convention (${ticket_id}-heartbeat.log
  # alongside the pipeline log) — the planner has no heartbeat stream.
  [ "${LOG_SOURCES[$_i]}" = "planner" ] && continue
  stem=$(basename "$log_file" .log)
  ticket_id="${stem%-pipeline}"
  hb_file="$(dirname "$log_file")/${ticket_id}-heartbeat.log"

  if [ ! -f "$hb_file" ]; then
    continue
  fi
  # Skip heartbeat for logs that were cursor-skipped in the pipeline scan
  if [ "$FORCE_RESCAN" -eq 0 ] && [ -n "${CURSOR_MTIMES[$ticket_id]:-}" ] && [ -z "${SCANNED_MTIMES[$ticket_id]:-}" ]; then
    continue
  fi
  HB_LOGS_SCANNED=$((HB_LOGS_SCANNED + 1))
  local_has_hb=0

  while IFS= read -r line; do
    [ -z "$line" ] && continue
    category="" event="" status="" msg="" detail="" ts=""
    ts=$(echo "$line" | cut -d'|' -f1)
    category=$(echo "$line" | cut -d'|' -f2)
    event=$(echo "$line" | cut -d'|' -f3)
    status=$(echo "$line" | cut -d'|' -f4)
    msg=$(echo "$line" | cut -d'|' -f5)
    detail=$(echo "$line" | cut -d'|' -f6)

    [ "$category" = "META" ] && continue

    # Count every fallback event regardless of status — an "ok"/"info" fallback
    # (a graceful, correct fallback) is still signal for trending how often a
    # given fallback path fires, not just the degraded ("fired"/"warn") ones.
    if [ "$category" = "fallback" ]; then
      HB_FALLBACK_COUNT["$event"]=$((${HB_FALLBACK_COUNT["$event"]:-0} + 1))
      local_has_hb=1
    elif [ "$category" = "decision" ] && [ "$status" = "fired" ]; then
      HB_DECISION_COUNT["$event"]=$((${HB_DECISION_COUNT["$event"]:-0} + 1))
      local_has_hb=1
    elif [ "$category" = "retry" ]; then
      HB_RETRY_COUNT["$event"]=$((${HB_RETRY_COUNT["$event"]:-0} + 1))
      local_has_hb=1

      # Capture retry errors for diagnostics (task 4.1)
      if [ "$status" = "fail" ]; then
        TICKET_ERROR_EVENTS["$ticket_id"]+=$(_build_error_event "retry" "$event" "$msg" "$ts" "$detail")$'\n'
        TOTAL_ERROR_COUNT=$((TOTAL_ERROR_COUNT + 1))
        ERROR_CATEGORY_HIST["$event"]=$((${ERROR_CATEGORY_HIST["$event"]:-0} + 1))
      fi

    # Capture api errors for diagnostics (task 4.2)
    elif [ "$category" = "api" ] && [ "$status" = "fail" ]; then
      local_has_hb=1
      TICKET_ERROR_EVENTS["$ticket_id"]+=$(_build_error_event "api" "$event" "$msg" "$ts" "$detail")$'\n'
      TOTAL_ERROR_COUNT=$((TOTAL_ERROR_COUNT + 1))
      ERROR_CATEGORY_HIST["$event"]=$((${ERROR_CATEGORY_HIST["$event"]:-0} + 1))

    # Capture gate errors for diagnostics (task 4.2, gate events with fail status)
    elif [ "$category" = "gate" ] && [ "$status" = "fail" ]; then
      local_has_hb=1
      TICKET_ERROR_EVENTS["$ticket_id"]+=$(_build_error_event "gate" "$event" "$msg" "$ts" "$detail")$'\n'
      TOTAL_ERROR_COUNT=$((TOTAL_ERROR_COUNT + 1))
      ERROR_CATEGORY_HIST["$event"]=$((${ERROR_CATEGORY_HIST["$event"]:-0} + 1))
    fi
  done <"$hb_file"

  [ "$local_has_hb" -eq 1 ] && HB_LOGS_WITH_DATA=$((HB_LOGS_WITH_DATA + 1))
done

# ── Build error diagnostics JSON (tasks 4.3–4.4) ────────────────────────────

# Build errors_by_ticket JSON object: { "CRE-47": [{...}, ...], ... }
ERRORS_BY_TICKET_JSON="{"
_EBT_FIRST=1
for ticket_id in "${!TICKET_ERROR_EVENTS[@]}"; do
  [ "$_EBT_FIRST" -eq 1 ] && _EBT_FIRST=0 || ERRORS_BY_TICKET_JSON+=","
  # Each value in TICKET_ERROR_EVENTS is newline-delimited JSON objects
  _events_arr="["
  _evt_first=1
  while IFS= read -r evt_line; do
    [ -z "$evt_line" ] && continue
    [ "$_evt_first" -eq 1 ] && _evt_first=0 || _events_arr+=","
    _events_arr+="$evt_line"
  done <<<"${TICKET_ERROR_EVENTS[$ticket_id]}"
  _events_arr+="]"
  ERRORS_BY_TICKET_JSON+="\"$ticket_id\":$_events_arr"
done
ERRORS_BY_TICKET_JSON+="}"

# Build error_category_histogram: { "get-issue": 3, "flow-sh": 1, ... }
ERROR_HIST_JSON="{"
_EH_FIRST=1
for evt_name in "${!ERROR_CATEGORY_HIST[@]}"; do
  [ "$_EH_FIRST" -eq 1 ] && _EH_FIRST=0 || ERROR_HIST_JSON+=","
  ERROR_HIST_JSON+="\"$evt_name\":${ERROR_CATEGORY_HIST[$evt_name]}"
done
ERROR_HIST_JSON+="}"

# Build heartbeat-derived JSON
_HB_BUILD_OBJ() {
  local -n _counts=$1
  local first=1
  echo -n "{"
  for key in "${!_counts[@]}"; do
    [ "$first" -eq 1 ] && first=0 || echo -n ", "
    echo -n "\"$key\": ${_counts[$key]}"
  done
  echo -n "}"
}

HB_FALLBACK_JSON=$(_HB_BUILD_OBJ HB_FALLBACK_COUNT)
HB_DECISION_JSON=$(_HB_BUILD_OBJ HB_DECISION_COUNT)
HB_RETRY_JSON=$(_HB_BUILD_OBJ HB_RETRY_COUNT)

# ── Build failure histogram JSON (sorted descending by count) ────────────

# Process substitution keeps the read loop in this shell, with no temp file
# (a fixed /tmp/retro-hist-sorted.$$ name could be pre-planted, GitHub #624).
HISTOGRAM_JSON="{"
HIST_FIRST=1
while read -r count code; do
  [ -z "$code" ] && continue
  [ "$HIST_FIRST" -eq 1 ] && HIST_FIRST=0 || HISTOGRAM_JSON+=", "
  HISTOGRAM_JSON+="\"$code\": $count"
done < <(
  for code in "${!FAILURE_COUNT[@]}"; do
    echo "${FAILURE_COUNT[$code]} $code"
  done | sort -rn
)
HISTOGRAM_JSON+="}"

# ── Compute complexity calibration ───────────────────────────────────────
# Computed over the full window population of ticket-auto logs, independent
# of cursor state (#367: RETRO_CURSOR_METRIC_SKEW). false_simple_rate reads
# the declared=simple row only, and is suppressed (null) below
# COMPLEXITY_CALIBRATION_MIN_N — null, never 0: zero errors out of too few
# tickets is not a score.

SIMPLE_ROW_N=$((CAL_MATRIX[simple_Smooth] + CAL_MATRIX[simple_Rough] + CAL_MATRIX[simple_Hard]))
FALSE_SIMPLE_RATE_JSON="null"
CALIBRATION_SUPPRESSED=true
if [ "$SIMPLE_ROW_N" -gt 0 ] && [ "$SIMPLE_ROW_N" -ge "$COMPLEXITY_CALIBRATION_MIN_N" ]; then
  FALSE_SIMPLE_RATE_JSON=$(awk "BEGIN { printf \"%.3f\", (${CAL_MATRIX[simple_Rough]} + ${CAL_MATRIX[simple_Hard]}) / $SIMPLE_ROW_N }")
  CALIBRATION_SUPPRESSED=false
fi

CALIBRATION_JSON=$(jq -n \
  --argjson ss "${CAL_MATRIX[simple_Smooth]}" \
  --argjson sr "${CAL_MATRIX[simple_Rough]}" \
  --argjson sh "${CAL_MATRIX[simple_Hard]}" \
  --argjson cs "${CAL_MATRIX[complex_Smooth]}" \
  --argjson cr "${CAL_MATRIX[complex_Rough]}" \
  --argjson ch "${CAL_MATRIX[complex_Hard]}" \
  --argjson rate "$FALSE_SIMPLE_RATE_JSON" \
  --argjson simple_row_n "$SIMPLE_ROW_N" \
  --argjson min_n "$COMPLEXITY_CALIBRATION_MIN_N" \
  --argjson suppressed "$CALIBRATION_SUPPRESSED" \
  --arg false_simple_str "$FALSE_SIMPLE_JSON" \
  --argjson missing_declared "$UNSCOREABLE_MISSING_DECLARED" \
  --argjson missing_outcome "$UNSCOREABLE_MISSING_OUTCOME" \
  '{
    matrix: {
      simple: {Smooth: $ss, Rough: $sr, Hard: $sh},
      complex: {Smooth: $cs, Rough: $cr, Hard: $ch}
    },
    false_simple_rate: $rate,
    simple_row_n: $simple_row_n,
    min_n: $min_n,
    suppressed: $suppressed,
    false_simple_tickets: ($false_simple_str | fromjson),
    unscoreable: {missing_declared: $missing_declared, missing_outcome: $missing_outcome},
    confounded_rows: ["declared=complex"],
    confounded_reason: "A complex classification changes the treatment applied (delegated investigation, openspec plan, and a person'"'"'s approval where one is recorded), so a complex ticket outcome cannot be scored as an untreated observation. Excluded from every rate."
  }')

# ── Build per-source counts (#177 AC1) ────────────────────────────────────

LOGS_BY_SOURCE_JSON=$(jq -n \
  --argjson ta_scanned "${LOGS_SCANNED_BY_SOURCE["ticket-auto"]:-0}" \
  --argjson ta_skipped "${LOGS_SKIPPED_BY_SOURCE["ticket-auto"]:-0}" \
  --argjson ta_failures "${LOGS_WITH_FAILURES_BY_SOURCE["ticket-auto"]:-0}" \
  --argjson pl_scanned "${LOGS_SCANNED_BY_SOURCE[planner]:-0}" \
  --argjson pl_skipped "${LOGS_SKIPPED_BY_SOURCE[planner]:-0}" \
  --argjson pl_failures "${LOGS_WITH_FAILURES_BY_SOURCE[planner]:-0}" \
  '{
    "ticket-auto": {scanned: $ta_scanned, skipped: $ta_skipped, with_failures: $ta_failures},
    "planner": {scanned: $pl_scanned, skipped: $pl_skipped, with_failures: $pl_failures}
  }')

# ── Build failure attribution JSON (DET-SU-2) ────────────────────────────
# failure_tickets: {CODE: [tid, ...]} sorted and unique. Transcripts are
# keyed by tid; failure_context joins both with errors_by_ticket at emit.
FAILURE_TICKETS_JSON=$(printf '%s' "$FAILURE_PAIRS" | jq -R -s -c '
  split("\n") | map(select(length > 0) | split("\t") | select(length == 2))
  | group_by(.[0]) | map({key: .[0][0], value: (map(.[1]) | unique)})
  | from_entries' 2>/dev/null || echo '{}')
[ -n "$FAILURE_TICKETS_JSON" ] || FAILURE_TICKETS_JSON='{}'
TRANSCRIPTS_JSON=$(
  for _tid in "${!TICKET_TRANSCRIPTS[@]}"; do
    printf '%s' "${TICKET_TRANSCRIPTS[$_tid]}" | jq -R -s -c --arg t "$_tid" \
      '{($t): (split("\n") | map(select(length > 0)) | sort)}'
  done | jq -s -c 'add // {}' 2>/dev/null || echo '{}'
)
[ -n "$TRANSCRIPTS_JSON" ] || TRANSCRIPTS_JSON='{}'

# ── Emit final JSON ──────────────────────────────────────────────────────

jq -n \
  --argjson window_days "$WINDOW_DAYS" \
  --argjson logs_scanned "$LOGS_SCANNED" \
  --argjson logs_skipped "$LOGS_SKIPPED" \
  --argjson logs_with_failures "$LOGS_WITH_FAILURES" \
  --argjson logs_by_source "$LOGS_BY_SOURCE_JSON" \
  --argjson gate_stop_total "$GATE_STOP_TOTAL" \
  --argjson gate_warn_total "$GATE_WARN_TOTAL" \
  --argjson crosscheck_blocking_total "$CROSSCHECK_BLOCKING_TOTAL" \
  --argjson crosscheck_warn_total "$CROSSCHECK_WARN_TOTAL" \
  --argjson complexity_calibration "$CALIBRATION_JSON" \
  --arg histogram_str "$HISTOGRAM_JSON" \
  --arg predictions_str "$PREDICTIONS_JSON" \
  --argjson hb_logs_scanned "$HB_LOGS_SCANNED" \
  --argjson hb_logs_with_data "$HB_LOGS_WITH_DATA" \
  --arg hb_fallback_str "$HB_FALLBACK_JSON" \
  --arg hb_decision_str "$HB_DECISION_JSON" \
  --arg hb_retry_str "$HB_RETRY_JSON" \
  --argjson total_errors "$TOTAL_ERROR_COUNT" \
  --arg errors_by_ticket_str "$ERRORS_BY_TICKET_JSON" \
  --arg error_hist_str "$ERROR_HIST_JSON" \
  --argjson failure_tickets "$FAILURE_TICKETS_JSON" \
  --argjson transcripts "$TRANSCRIPTS_JSON" \
  '($errors_by_ticket_str | fromjson) as $ebt | {
    window_days: $window_days,
    logs_scanned: $logs_scanned,
    logs_skipped: $logs_skipped,
    logs_with_failures: $logs_with_failures,
    logs_by_source: $logs_by_source,
    failure_histogram: ($histogram_str | fromjson),
    failure_tickets: $failure_tickets,
    failure_context: ($failure_tickets | with_entries(.value |= map({
      ticket: ., errors: ($ebt[.] // []), transcripts: ($transcripts[.] // [])
    }))),
    gate_stop_total: $gate_stop_total,
    gate_warn_total: $gate_warn_total,
    crosscheck_blocking_total: $crosscheck_blocking_total,
    crosscheck_warn_total: $crosscheck_warn_total,
    complexity_predictions: ($predictions_str | fromjson),
    complexity_calibration: $complexity_calibration,
    heartbeat: {
      logs_scanned: $hb_logs_scanned,
      logs_with_data: $hb_logs_with_data,
      fallback_frequency: ($hb_fallback_str | fromjson),
      decision_patterns: ($hb_decision_str | fromjson),
      retry_distribution: ($hb_retry_str | fromjson)
    },
    error_diagnostics: {
      total_errors: $total_errors,
      errors_by_ticket: ($errors_by_ticket_str | fromjson),
      error_category_histogram: ($error_hist_str | fromjson)
    }
  }'

# ── Write cursor file ────────────────────────────────────────────────────
# _iso_now comes from heartbeat.sh via notes-parse.sh -> error-handler.sh. If
# the lib could not be sourced, the cursor must still be written (GitHub #600).
if ! declare -f _iso_now >/dev/null 2>&1; then
  echo "retro: heartbeat.sh not loaded from $LIBS_DIR, using fallback _iso_now" >&2
  _iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
fi
_CURSOR_JSON="{"
_CURSOR_FIRST=1
for tid in "${!SCANNED_MTIMES[@]}"; do
  _mtime="${SCANNED_MTIMES[$tid]}"
  _now=$(_iso_now)
  [ "$_CURSOR_FIRST" -eq 1 ] && _CURSOR_FIRST=0 || _CURSOR_JSON+=","
  _CURSOR_JSON+="\"$tid\":{\"scanned_at\":\"$_now\",\"log_mtime\":$_mtime}"
done
# Preserve existing cursor entries for tickets not in this scan window
if [ -f "$CURSOR_FILE" ]; then
  _preserved_file="$(mktemp)"
  jq -r 'to_entries[] | "\(.key) \(.value.log_mtime) \(.value.scanned_at)"' "$CURSOR_FILE" 2>/dev/null >"$_preserved_file" || true
  while read -r _tid _mtime _scanned_at; do
    [ -z "$_tid" ] && continue
    if [ -z "${SCANNED_MTIMES[$_tid]:-}" ]; then
      [ "$_CURSOR_FIRST" -eq 1 ] && _CURSOR_FIRST=0 || _CURSOR_JSON+=","
      _CURSOR_JSON+="\"$_tid\":{\"scanned_at\":\"$_scanned_at\",\"log_mtime\":$_mtime}"
    fi
  done <"$_preserved_file"
  rm -f "$_preserved_file"
fi
_CURSOR_JSON+="}"
mkdir -p "$(dirname "$CURSOR_FILE")"
echo "$_CURSOR_JSON" | jq '.' >"$CURSOR_FILE"
