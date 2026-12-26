#!/usr/bin/env bash
# ticket-detect-resume: parse pipeline log, determine resume point.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"
source "$LIB_DIR/heartbeat.sh"
source "$LIB_DIR/linear-api.sh"
source "$LIB_DIR/ticket-dir.sh"
source "$LIB_DIR/notes-parse.sh"
# manifest-read.sh backs the GATE_HELD resume decision below
# (tracker-approval-by-script) — this script runs as its own `bash`
# subprocess, so it sources the lib itself rather than relying on a caller.
if [ -f "$LIB_DIR/manifest-read.sh" ]; then
  source "$LIB_DIR/manifest-read.sh"
elif [ -f "$SCRIPT_DIR/../../lib/manifest-read.sh" ]; then
  source "$SCRIPT_DIR/../../lib/manifest-read.sh"
fi
# pr-feedback-check.sh — the merged / human-comment check after a passed PR
# review (shared with fleetd through router-step.sh).
if [ -f "$LIB_DIR/pr-feedback-check.sh" ]; then
  source "$LIB_DIR/pr-feedback-check.sh"
elif [ -f "$SCRIPT_DIR/../../lib/pr-feedback-check.sh" ]; then
  source "$SCRIPT_DIR/../../lib/pr-feedback-check.sh"
fi
# verify-checkpoint.sh — attempt-scoped VERIFY_FROM / VERIFY_CHECKPOINT
# (DET-RV-16). Same two-location lookup as manifest-read.sh above, but the
# fallback is resolved from BASH_SOURCE: a sourced lib may reassign
# SCRIPT_DIR, and a LIB_DIR synced before this file existed lacks it.
if [ -f "$LIB_DIR/verify-checkpoint.sh" ]; then
  source "$LIB_DIR/verify-checkpoint.sh"
elif [ -f "$(dirname "${BASH_SOURCE[0]}")/../../lib/verify-checkpoint.sh" ]; then
  source "$(dirname "${BASH_SOURCE[0]}")/../../lib/verify-checkpoint.sh"
fi
# log-dir.sh — the per-ticket state dir resolver (state-root-anchor, ARCH-5).
# Same two-location lookup; a LIB_DIR without it keeps the old $PWD/logs.
if [ -f "$LIB_DIR/log-dir.sh" ]; then
  source "$LIB_DIR/log-dir.sh"
elif [ -f "$(dirname "${BASH_SOURCE[0]}")/../../lib/log-dir.sh" ]; then
  source "$(dirname "${BASH_SOURCE[0]}")/../../lib/log-dir.sh"
fi

# plan-review.sh — the router's independent plan review, STEP_2_2 (#667).
# Same two-location lookup; without it PLAN_REVIEW stays `off`.
if [ -f "$LIB_DIR/plan-review.sh" ]; then
  source "$LIB_DIR/plan-review.sh"
elif [ -f "$(dirname "${BASH_SOURCE[0]}")/../../lib/plan-review.sh" ]; then
  source "$(dirname "${BASH_SOURCE[0]}")/../../lib/plan-review.sh"
fi

# plan-binding.sh — a person's approval releases a held ticket only for the
# plan it was given for (GATE_HELD below). Same two-location lookup; without
# it no held ticket is released (fail closed).
if [ -f "$LIB_DIR/plan-binding.sh" ]; then
  source "$LIB_DIR/plan-binding.sh"
elif [ -f "$(dirname "${BASH_SOURCE[0]}")/../../lib/plan-binding.sh" ]; then
  source "$(dirname "${BASH_SOURCE[0]}")/../../lib/plan-binding.sh"
fi

# autonomy.sh — the one reader of the ticket's mode (auto-mode-no-complexity-
# hold D1): the strictest META|autonomy line. Same two-location lookup;
# without it the mode reads as manual, so nothing below is loosened.
if [ -f "$LIB_DIR/autonomy.sh" ]; then
  source "$LIB_DIR/autonomy.sh"
elif [ -f "$(dirname "${BASH_SOURCE[0]}")/../../lib/autonomy.sh" ]; then
  source "$(dirname "${BASH_SOURCE[0]}")/../../lib/autonomy.sh"
fi

CURRENT_SCHEMA_VERSION=1

# Lines that may follow the last `META|outcome|info|completed:` line and
# leave it in force: bookkeeping of the finished run. An allowlist on
# purpose: any line that is not listed here takes the outcome's place, so a
# new kind of line makes a finished ticket run STEP_6 once more (harmless)
# and never makes a ticket that was opened again read as done. fleetd adopts
# a first position from this script before any worker has written a new
# `META|run-id`, so "a new run writes run-id first" is not enough.
#
# Bookkeeping (allowed):
#   - every MAINTENANCE line (GitHub #1089: document, wiki, retro and
#     prescan steps keep writing after the outcome line);
#   - META worker-exit, fleet-restart, fleet-intervention (fleetd's and
#     fleet-controller's notes about a worker or a restart decision, #314),
#     manual-merge, pr-merged (a merge after completion, #395), schema,
#     migration (this script's own notices), tokens, cache-tokens, model,
#     verifier-result, log-misroute (#1089), board-projection,
#     board-dead-letter (the tracker projection of events already written);
#   - META trigger-def of the two triggers that close a finished ticket,
#     uat-pass and merge-observed, and the lines flow.sh writes beside any
#     trigger (flow-env, flow-warn, flow-refused, fence-guard, precondition,
#     verdict-gate, verdict-override): the trigger-def line itself decides.
# The ticket was opened again (not allowed, each has a test): a line of a
# pipeline phase, META run-id, a later outcome, gate-held, gate-stop,
# dead-letter, the trigger-def of any other trigger (uat-fail, re-claim,
# human-reject, human-approve, pr-iterate, needs-info, ...), ticket-start,
# verify-attempts-reset, human-hold, and a preamble line (autonomy,
# branch-context, title, version).
#
# Stricter than fleet-detect.sh's `_terminal_decision_line` and
# fleetd/supervisor.py's `_TerminalDecisionScan`, which let every line stand
# but a phase line and META run-id, gate-held, gate-stop, dead-letter. Every
# "done" case of fleetd/tests/test_terminal_trailing_lines.py is "done" here
# too (lib/tests/test-detect-resume.sh). Replaces
# `_DONE_TRAILING_META_ALLOWLIST`.
_DONE_TRAILING_ALLOWED='^([^|]*\|(MAINTENANCE\||META\|(worker-exit|fleet-restart|fleet-intervention|manual-merge|pr-merged|schema|migration|tokens|cache-tokens|model|verifier-result|log-misroute|board-projection|board-dead-letter|flow-env|flow-warn|flow-refused|fence-guard|precondition|verdict-gate|verdict-override)\||META\|trigger-def\|[^|]*\|(uat-pass|merge-observed)(:|$))|[[:space:]]*$)'

# _log_effectively_done <log_file>
# True when every line after the LAST `META|outcome|info|completed:` line is
# bookkeeping by the list above, so the "done" shortcut still fires when the
# outcome is not the log's literal last line (GitHub #314, #1089).
_log_effectively_done() {
  local log_view="$1"
  local outcome_lineno
  outcome_lineno=$(grep -n '|META|outcome|info|completed:' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  [ -n "$outcome_lineno" ] || return 1

  # grep reads to the end (no -q): tail is never cut off under pipefail.
  if tail -n "+$((outcome_lineno + 1))" "$log_view" 2>/dev/null |
    grep -vE "$_DONE_TRAILING_ALLOWED" >/dev/null; then
    return 1
  fi
  return 0
}

usage() {
  echo "Usage: $0 <TICKET-ID>" >&2
  echo "  Reads {LOG-DIR}/{TICKET-ID}-pipeline.log to determine where the last" >&2
  echo "  ticket-auto run left off. LOG-DIR is the anchored per-ticket state dir" >&2
  echo "  (lib/log-dir.sh), else \$PWD/logs." >&2
  exit 1
}

TICKET_ID="${1:-}"
[ -z "$TICKET_ID" ] && usage

# GitHub #902: REPOS_ROOT locates both the anchored log dir and the manifest
# the GATE_HELD decision reads. A caller's fresh shell may not have it, so
# resolve it the way flow.sh does (ticket env file, then ./CLAUDE.md;
# lib/repos-root-resolve.sh). Unresolved, the gate decision below reports
# REPOS_ROOT_UNRESOLVED rather than a hold nobody can release.
_DR_ROOT_RC=0
if [ -z "${REPOS_ROOT:-}" ]; then
  if ! declare -f repos_root_resolve >/dev/null 2>&1; then
    source "$LIB_DIR/repos-root-resolve.sh" 2>/dev/null ||
      source "$SCRIPT_DIR/../../lib/repos-root-resolve.sh" 2>/dev/null || true
  fi
  _DR_ROOT_RC=1
  if declare -f repos_root_resolve >/dev/null 2>&1; then
    _DR_ROOT_RC=0
    repos_root_resolve "detect-resume.sh" "$TICKET_ID" || _DR_ROOT_RC=$?
  fi
fi

# The pipeline log is the crash-recovery checkpoint, so it is read from the
# same anchored dir every writer resolves (state-root-anchor): an absolute
# FLEET_PIPELINE_LOG_DIR, else $REPOS_ROOT/.ticket-auto/log-dir, else (legacy,
# with a warning) today's $PWD/logs. STATE_ROOT_STRICT=true and unresolved
# exits 13 rather than read a cwd-relative log.
_DR_LOG_DIR="$PWD/logs"
if declare -f ticket_log_dir_or_legacy_set >/dev/null 2>&1; then
  _dr_rc=0
  ticket_log_dir_or_legacy_set "$PWD/logs" || _dr_rc=$?
  if [ "$_dr_rc" -ne 0 ]; then
    exit "$_dr_rc"
  fi
  _DR_LOG_DIR="$TICKET_LOG_DIR_RESOLVED"
fi
LOG_FILE="${_DR_LOG_DIR}/${TICKET_ID}-pipeline.log"
HB_LOG_FILE="${_DR_LOG_DIR}/${TICKET_ID}-heartbeat.log"
hb_init

# ── Heartbeat log validation ─────────────────────────────────────────────────
if [ -f "$HB_LOG_FILE" ]; then
  if ! hb_validate_file "$HB_LOG_FILE" 2>/dev/null; then
    hb_gate "schema-check" "fail" "heartbeat log validation failed" "{\"file\":\"$HB_LOG_FILE\"}"
  else
    hb_gate "schema-check" "ok" "heartbeat log valid" "{\"file\":\"$HB_LOG_FILE\"}"
  fi
fi

# The name every read below opens the log by. A log control is refused
# (two-user deployment) resumes nothing: the same stop as a log of a schema
# this script does not know.
_dr_unreadable() {
  cat <<EOF
DETECT_RESUME_RESULT
  RESUME_STEP:        SCHEMA_MISMATCH
  SCHEMA_LOG_VERSION: unreadable
  SCHEMA_EXPECTED:    ${CURRENT_SCHEMA_VERSION}
  LOG_FILE:           ${LOG_FILE}
END_DETECT_RESUME_RESULT
EOF
  exit 0
}
wz_view "$LOG_FILE" || _dr_unreadable
LOG_VIEW="$_WZ_PATH"

# ── Schema version check ─────────────────────────────────────────────────────
# Must happen before any resume logic so a mismatch aborts cleanly.

if [ -s "$LOG_VIEW" ]; then
  schema_line=$(grep '^[^|]*|META|schema|info|' "$LOG_VIEW" 2>/dev/null | head -1 || true)

  if [ -n "$schema_line" ]; then
    log_version=$(echo "$schema_line" | awk -F'|' '{print $5}')
    if [ "$log_version" = "$CURRENT_SCHEMA_VERSION" ]; then
      : # Current version — proceed
    elif [ "$log_version" = "1" ]; then
      # Idempotency guard: without this, every detect-resume.sh call re-appends
      # this line, which can land after pipeline-finalize.sh's terminal
      # `META|outcome|info|completed:` line and break the tail-only "done"
      # check a few lines below — reintroducing the exact naive-re-run-loops-
      # forever failure mode #168 was fixed to prevent.
      if ! grep -q '^[^|]*|META|schema|warn|Schema v1 detected' "$LOG_VIEW" 2>/dev/null; then
        _plog "$LOG_FILE" "META" "schema" "warn" "Schema v1 detected — pipe-safe extraction not guaranteed"
        hb_gate "schema-check" "warn" "schema v1 accepted with warning — pipe-safe extraction not guaranteed"
      fi
    else
      cat <<EOF
DETECT_RESUME_RESULT
  RESUME_STEP:        SCHEMA_MISMATCH
  SCHEMA_LOG_VERSION: ${log_version}
  SCHEMA_EXPECTED:    ${CURRENT_SCHEMA_VERSION}
  LOG_FILE:           ${LOG_FILE}
END_DETECT_RESUME_RESULT
EOF
      exit 0
    fi
  else
    # No schema line in a non-empty log — apply v0 grace if entries look valid
    if grep -qP '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\|[A-Z-]+\|[^|]+\|[^|]+\|' "$LOG_VIEW" 2>/dev/null; then
      _plog "$LOG_FILE" "META" "schema" "info" "1"
      _plog "$LOG_FILE" "META" "migration" "info" "v0-grace-applied"
      hb_gate "schema-check" "ok" "v0-grace applied — no schema header, entries look valid"
    else
      cat <<EOF
DETECT_RESUME_RESULT
  RESUME_STEP:        SCHEMA_MISMATCH
  SCHEMA_LOG_VERSION: none
  SCHEMA_EXPECTED:    ${CURRENT_SCHEMA_VERSION}
  LOG_FILE:           ${LOG_FILE}
END_DETECT_RESUME_RESULT
EOF
      exit 0
    fi
  fi
fi

# ── Level 1: RESUME_STEP detection ──────────────────────────────────────────

# Independent plan review (#667): off | review | revise | resolved | stopped,
# read from the log alone (lib/plan-review.sh). `off` unless the preamble
# recorded META|plan-review|info|router.
PLAN_REVIEW="off"
if [ -s "$LOG_VIEW" ] && declare -f plan_review_state >/dev/null 2>&1; then
  PLAN_REVIEW=$(plan_review_state "$LOG_FILE" 2>/dev/null || echo off)
fi

# _rereview_due <LOG> — merge-at-reviewed-commit (design D6): whether the
# PR review runs again. True when the latest `META|pr-auto-merge|skip|` line
# after the last passing PR-review terminal has a re-review code
# (REVIEWED_HEAD_MOVED, REVIEWED_BASE_MOVED, REVIEWED_COMMIT_UNRECORDED) and
# either a `META|rereview` marker follows that terminal already or fewer than
# PR_REREVIEW_MAX (default 2) markers are in the counted lines. The same rule
# as lib/rereview.sh `check`. The counted lines are those after the start
# point when start-point.sh is loaded, else the whole log (more counted,
# never fewer). Never fails.
_rereview_due() {
  local log_view="$1" max="${PR_REREVIEW_MAX:-2}" start=0 got
  [[ "$max" =~ ^[0-9]{1,4}$ ]] || max=2
  if [ -n "${FLEET_START_POINT:-}" ] && declare -f start_point_line >/dev/null 2>&1; then
    start=$(start_point_line "$TICKET_ID" "$LOG_FILE" 2>/dev/null) || start=0
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
  fi
  got=$(awk -F'|' -v start="$start" -v max="$max" '
    { sub(/\r$/, "") }
    $2 == "PR-REVIEW" && $3 == "pr-review" && $4 == "done" {
      ok = (substr($5, 1, 2) == "OK"); code = 0; marked = 0
    }
    $2 == "META" && $3 == "pr-auto-merge" && $4 == "skip" && ok {
      c = $5; sub(/:.*/, "", c)
      code = (c == "REVIEWED_HEAD_MOVED" || c == "REVIEWED_BASE_MOVED" ||
              c == "REVIEWED_COMMIT_UNRECORDED")
    }
    $2 == "META" && $3 == "rereview" && $4 == "info" {
      if (ok) marked = 1
      if (NR > start) count++
    }
    END { print ((code && (marked || count + 0 < max + 0)) ? "due" : "no") }
  ' "$log_view" 2>/dev/null) || got=no
  [ "$got" = due ]
}

# The STEP_4_6 loop's max_iterations (dispatch-table.json; a test holds the
# two together): the limit on PR reviews in a row that ended BLOCK.
_DR_REVIEW_CAP=3

# _review_blocks <LOG> — a last PR review that ended BLOCK. Prints how many
# `PR-REVIEW|pr-review|done|BLOCK` terminals in a row end the counted lines
# (those after the start point, as in _rereview_due), or nothing when the
# last PR-review terminal is not BLOCK or the log records a merge after it
# (the records ticket_pipeline_merge_state reads: `merge-decision|done|merged`,
# `META|pr-merged`, `META|manual-merge` other than `not-needed`). Never fails.
_review_blocks() {
  local log_view="$1" start=0
  if [ -n "${FLEET_START_POINT:-}" ] && declare -f start_point_line >/dev/null 2>&1; then
    start=$(start_point_line "$TICKET_ID" "$LOG_FILE" 2>/dev/null) || start=0
    [[ "$start" =~ ^[0-9]+$ ]] || start=0
  fi
  awk -F'|' -v start="$start" '
    { sub(/\r$/, "") }
    $2 == "PR-REVIEW" && $3 == "pr-review" && $4 == "done" {
      merged = 0
      if (substr($5, 1, 5) == "BLOCK") { last = 1; if (NR > start) n++ }
      else { last = 0; n = 0 }
      next
    }
    !last { next }
    $2 == "PR-REVIEW" && $3 == "merge-decision" && $4 == "done" && substr($5, 1, 6) == "merged" { merged = 1 }
    $2 == "META" && $3 == "pr-merged" { merged = 1 }
    $2 == "META" && $3 == "manual-merge" && substr($5, 1, 10) != "not-needed" { merged = 1 }
    END { if (last && !merged) print n + 0 }
  ' "$log_view" 2>/dev/null || true
  return 0
}

# _reapprove_since_review <LOG> — the reapprove gate's latest result after
# the last PR-review terminal: `held` (GATE|reapprove|fail|held: …),
# `passed` (GATE|reapprove|done|) or `none`. Never fails (set -e/pipefail).
_REAPPROVE_HELD=0
_reapprove_since_review() {
  local log_view="$1" ln_pr ln_held ln_done
  ln_pr=$(grep -n '^[^|]*|PR-REVIEW|pr-review|done|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  if [ -z "$ln_pr" ]; then
    echo none
    return 0
  fi
  ln_held=$(grep -n '^[^|]*|GATE|reapprove|fail|held' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  ln_done=$(grep -n '^[^|]*|GATE|reapprove|done|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  ln_held=${ln_held:-0}
  ln_done=${ln_done:-0}
  if [ "$ln_held" -gt "$ln_pr" ] && [ "$ln_held" -gt "$ln_done" ]; then
    echo held
  elif [ "$ln_done" -gt "$ln_pr" ]; then
    echo passed
  else
    echo none
  fi
  return 0
}

# _reimplemented_since_reapprove <LOG> — rc 0 when, after the last reapprove
# pass, an implement finished and the verify after it passed: the loop body
# ran, so its next step is the re-review. Never fails (set -e/pipefail).
_reimplemented_since_reapprove() {
  local log_view="$1" ln_done ln_impl ver
  ln_done=$(grep -n '^[^|]*|GATE|reapprove|done|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  ln_impl=$(grep -n '^[^|]*|IMPLEMENT|implement|done|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  ver=$(grep -nE '^[^|]*\|VERIFY\|verify\|(done|fail)\|' "$log_view" 2>/dev/null | tail -1 || true)
  [ -n "$ln_done" ] && [ -n "$ln_impl" ] && [ -n "$ver" ] || return 1
  [ "$ln_impl" -gt "$ln_done" ] && [ "${ver%%:*}" -gt "$ln_impl" ] || return 1
  [[ "$ver" == *'|VERIFY|verify|done|PASS'* ]]
}

# The ticket's effective mode (lib/autonomy.sh): the strictest META|autonomy
# line, `manual` for no log, no line, an unknown value or a missing reader.
# It is the AUTONOMY this script reports, and what decides the auto-mode
# routes of a held gate below.
_DR_MODE="manual"
if [ -s "$LOG_VIEW" ] && declare -f autonomy_effective >/dev/null 2>&1; then
  _DR_MODE=$(autonomy_effective "$LOG_FILE") || _DR_MODE="manual"
fi

# _entry_hold_after_pass <LOG> — rc 0 when the log's last entry-gate hold
# (GATE|gate|fail|held…) comes after its last gate pass (GATE|gate|done| or
# GATE|reconcile|done|clean). Line numbers decide, so an earlier pass does
# not hide a later hold and an earlier hold does not undo a later pass.
# rc 1 when there is no pass, no hold, or the pass is the later one.
_entry_hold_after_pass() {
  local log_view="$1" ln_pass ln_hold
  ln_pass=$(grep -nE '^[^|]*\|GATE\|(gate\|done\||reconcile\|done\|clean)' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  ln_hold=$(grep -n '^[^|]*|GATE|gate|fail|held' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  [ -n "$ln_pass" ] && [ -n "$ln_hold" ] && [ "$ln_hold" -gt "$ln_pass" ]
}

# _entry_hold_released_unreconciled <LOG> — rc 0 when the log's last
# entry-gate hold is followed by an entry-gate pass (GATE|gate|done|) and no
# clean gate reconcile (GATE|reconcile|done|clean) came after that hold.
# fleetd's gate-hold probe writes exactly this: it appends the entry gate's
# own pass line when the gate passes on re-check (GitHub #942). Never fails.
_entry_hold_released_unreconciled() {
  local log_view="$1" ln_hold ln_pass ln_clean
  ln_hold=$(grep -n '^[^|]*|GATE|gate|fail|held' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  ln_pass=$(grep -n '^[^|]*|GATE|gate|done|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  ln_clean=$(grep -n '^[^|]*|GATE|reconcile|done|clean' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  [ -n "$ln_hold" ] && [ -n "$ln_pass" ] && [ "$ln_pass" -gt "$ln_hold" ] &&
    { [ -z "$ln_clean" ] || [ "$ln_clean" -lt "$ln_hold" ]; }
}

# _reconcile_hold_after_pass <LOG> — rc 0 when a gate-reconcile hold
# (GATE|reconcile|done|…held:) comes after the log's last gate pass
# (GATE|gate|done| or GATE|reconcile|done|clean). rc 1 when there is no
# pass, no such hold, or the pass is the later one. Never fails.
_reconcile_hold_after_pass() {
  local log_view="$1" ln_pass ln_rec
  ln_pass=$(grep -nE '^[^|]*\|GATE\|(gate\|done\||reconcile\|done\|clean)' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  ln_rec=$(grep -nE '^[^|]*\|GATE\|reconcile\|done\|.*held:' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  [ -n "$ln_pass" ] && [ -n "$ln_rec" ] && [ "$ln_rec" -gt "$ln_pass" ]
}

# _person_approved_current_plan — rc 0 when the manifest records a person's
# approval (approved, provenance human, stage Ready) bound to the plan as it
# stands: the facts on which a held ticket resumes at gate reconcile below.
# Writes nothing. Never fails.
_person_approved_current_plan() {
  declare -f get_ticket_manifest_field >/dev/null 2>&1 || return 1
  declare -f plan_binding_check >/dev/null 2>&1 || return 1
  [ "$(get_ticket_manifest_field "$TICKET_ID" approved 2>/dev/null)" = "true" ] || return 1
  [ "$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null)" = "human" ] || return 1
  [ "$(get_ticket_manifest_field "$TICKET_ID" stage 2>/dev/null)" = "Ready" ] || return 1
  plan_binding_check "$TICKET_ID" --log-file "$LOG_FILE" >/dev/null 2>&1
}

# _last_entry_hold_text <LOG> — the message of the log's last entry-gate
# hold line (`held: …`), or nothing when a gate-reconcile hold
# (GATE|reconcile|done|…held:) comes after it: that hold is a person's to
# lift. Never fails.
_last_entry_hold_text() {
  local log_view="$1" ln_hold ln_rec
  ln_hold=$(grep -n '^[^|]*|GATE|gate|fail|held' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  [ -n "$ln_hold" ] || return 0
  ln_rec=$(grep -nE '^[^|]*\|GATE\|reconcile\|done\|.*held:' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1 || true)
  if [ -n "$ln_rec" ] && [ "$ln_rec" -gt "$ln_hold" ]; then
    return 0
  fi
  sed -n "${ln_hold}p" "$log_view" 2>/dev/null |
    awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", (i>5?"|":""), $i; print ""}' || true
  return 0
}

# _dr_assumed_only_valid — rc 0 when notes.md holds at least one open
# question and the auto-mode count (get_open_question_count, notes-parse.sh)
# is 0: every one is a valid `[agent-assumed]` item (only those are taken
# off the strict count). Any read that fails: rc 1 (the ticket stays held).
_dr_assumed_only_valid() {
  local td strict n
  declare -f get_open_question_count >/dev/null 2>&1 || return 1
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null) || return 1
  [ -n "$td" ] && [ -f "$td/notes.md" ] || return 1
  strict=$(get_open_needs_human_count "$td" 2>/dev/null) || return 1
  [[ "$strict" =~ ^[1-9][0-9]*$ ]] || return 1
  n=$(get_open_question_count "$td" auto "$LOG_FILE" 2>/dev/null) || return 1
  [ "$n" = 0 ]
}

if [ ! -s "$LOG_VIEW" ]; then
  RESUME_STEP="STEP_1"
else
  # Terminal state: pipeline-finalize.sh writes "completed: STEP_6" as the
  # LAST log line (tail-guarded, F10 fix) only when the pipeline genuinely
  # finished — never for "held: gate" (GATE_HELD, awaiting re-approval) or
  # "stopped: ..." (gate-stop/exhaustion) outcomes, which must fall through to
  # the normal backward-scan below so their own resume points are detected.
  # Without this, a naive /ticket-auto re-run after completion loops STEP_6
  # forever (#168).
  #
  # Checked via a backward search (#314), not a literal last-line compare:
  # any write appended after the outcome line — including fleet-controller's
  # own bookkeeping — used to silently defeat the shortcut and make a
  # fully-shipped ticket look unfinished. _log_effectively_done tolerates an
  # explicit, conservative allowlist of trailing bookkeeping-only META
  # subtypes; anything else after the outcome line (a genuine new phase/gate
  # line, or a fresh run's own preamble writes) still falls through to the
  # normal backward-scan below exactly as before.
  if _log_effectively_done "$LOG_VIEW"; then
    RESUME_STEP="done"
    # A multi-repo ticket whose last merge attempt left a pull request open
    # (#1075): STEP_6 starts with that merge.
    if grep '^[^|]*|META|pr-auto-merge|' "$LOG_VIEW" | tail -1 | grep '|skip|MERGE_SET_' >/dev/null; then
      RESUME_STEP="STEP_6"
    fi
  # Phase order: APPRAISE → REPRODUCE → EXEC → GATE → IMPLEMENT → VERIFY → PR-REVIEW → MAINTENANCE → REPORT
  # Check from latest phase backward.
  elif grep -q '^[^|]*|MAINTENANCE|maintenance|done|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_6"
  elif grep -q '^[^|]*|MAINTENANCE|maintenance|fail|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_6"
  elif grep -q '^[^|]*|MAINTENANCE|maintenance|waiting|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_5"
  elif grep -q '^[^|]*|MAINTENANCE|document|done|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_5"
  elif grep -q '^[^|]*|MAINTENANCE|document|fail|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_5"
  elif grep -q '^[^|]*|MAINTENANCE|document|waiting|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_5"
  elif grep -q '^[^|]*|MAINTENANCE|maintenance|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_5"
  elif grep -q '^[^|]*|MAINTENANCE|document|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_5"
  elif _ln_impl=$(grep -n '^[^|]*|IMPLEMENT|implement|done|' "$LOG_VIEW" | tail -1 | cut -d: -f1) &&
    _ln_ver=$(grep -nE '^[^|]*\|VERIFY\|verify\|(done|fail)\|' "$LOG_VIEW" | tail -1 | cut -d: -f1) &&
    [ -n "$_ln_impl" ] && [ -n "$_ln_ver" ] && [ "$_ln_impl" -gt "$_ln_ver" ]; then
    # A re-implement (PR-review iteration or remediation) landed after the last
    # verify — the new commit must be re-verified before PR review sees it
    # again (#407). Without this, the stale VERIFY PASS / PR-REVIEW WARN lines
    # below still match and resume skips straight to STEP_5.
    RESUME_STEP="STEP_4_5"
  elif _ra_since_review=$(_reapprove_since_review "$LOG_VIEW") &&
    [ "$_ra_since_review" = "held" ]; then
    # GitHub #820: the reapprove gate held the pr-iterate loop for a
    # person's approval of the amended plan. Resolved like an entry-gate
    # hold below, but a release resumes at the re-implement (STEP_4), not at
    # gate-reconcile.
    RESUME_STEP="GATE_HELD"
    _REAPPROVE_HELD=1
  elif [ "$_ra_since_review" = "passed" ] && ! _reimplemented_since_reapprove "$LOG_VIEW"; then
    # The reapprove gate passed after the last PR review and nothing was
    # implemented since: the loop body's next step is the re-implement.
    RESUME_STEP="STEP_4"
  elif _last_pr=$(grep '^[^|]*|PR-REVIEW|pr-review|done|' "$LOG_VIEW" | tail -1) &&
    [[ "$_last_pr" == *'|pr-review|done|WARN'* ]]; then
    # Latest PR-review verdict is WARN and nothing was re-implemented since:
    # route to STEP_4_6 (re-review; a still-WARN verdict then enters the
    # pr-iterate sub-loop, bounded by the ITERATION counter below) instead of
    # skipping straight to Document + merge on an unresolved WARN (#407).
    RESUME_STEP="STEP_4_6"
  elif _dr_blocks=$(_review_blocks "$LOG_VIEW") && [ -n "$_dr_blocks" ] &&
    {
      _dr_pr_state=UNKNOWN
      ! declare -f pr_review_state >/dev/null 2>&1 || _dr_pr_state=$(pr_review_state "$LOG_FILE") || _dr_pr_state=UNKNOWN
      [ "$_dr_pr_state" != MERGED ]
    }; then
    # The last PR review ended BLOCK, nothing was re-implemented since, the
    # log records no merge after it and GitHub does not say the pull request
    # is merged: it was not passed, so it is never documented as passed. A
    # closed pull request goes to the report step, as after a passed review.
    # Any other state, a state that was not read too, is reviewed again
    # (STEP_4_6), up to _DR_REVIEW_CAP reviews in a row that ended BLOCK;
    # past that no review is started and the router stops the run with
    # the loop's own gate-stop code (router-step.sh resume-stop). A merged
    # pull request falls through to the branches below, as before.
    case "$_dr_pr_state" in
    REFUSED) _dr_unreadable ;;
    CLOSED) RESUME_STEP="STEP_6" ;;
    *)
      RESUME_STEP="STEP_4_6"
      [ "$_dr_blocks" -lt "$_DR_REVIEW_CAP" ] || RESUME_STEP="PR_REVIEW_EXHAUSTED"
      ;;
    esac
  elif grep -q '^[^|]*|PR-REVIEW|pr-review|done|' "$LOG_VIEW" &&
    _rereview_due "$LOG_VIEW"; then
    # merge-at-reviewed-commit (D6): the merge found the pull request off
    # its reviewed commit; the PR review runs again (no pr-iterate, no
    # implement), and the merge after it.
    RESUME_STEP="STEP_4_6"
  elif grep -q '^[^|]*|PR-REVIEW|pr-review|done|' "$LOG_VIEW"; then
    # PR status check: closed without a merge → STEP_6, else (merged too) →
    # STEP_5. A person's comment on the pull request is a notice the check
    # writes itself, never a route. One copy, shared with fleetd
    # (lib/pr-feedback-check.sh, `router-step.sh pr-feedback-check`).
    RESUME_STEP="STEP_5"
    if declare -f pr_feedback_check >/dev/null 2>&1; then
      # The log's name, not the view: the check reads the ticket id in it
      # and writes its warnings there.
      _pfc_next=$(pr_feedback_check "$LOG_FILE") || _pfc_next=""
      _pfc_next="${_pfc_next##*NEXT=}"
      case "$_pfc_next" in
      STEP_5 | STEP_6) RESUME_STEP="$_pfc_next" ;;
      REFUSED) _dr_unreadable ;;
      esac
    elif ! grep -q '|META|pr-feedback-check|warn|pr-feedback-check.sh not found' "$LOG_VIEW" 2>/dev/null; then
      # A lib dir synced before the check moved out of this script: say so
      # once per log, never route to STEP_5 without a word.
      _plog "$LOG_FILE" "META" "pr-feedback-check" "warn" "pr-feedback-check.sh not found — falling back to STEP_5" || true
    fi
  elif grep -q '^[^|]*|VERIFY|verify|done|PASS' "$LOG_VIEW"; then
    RESUME_STEP="STEP_4_6"
  elif grep -q '^[^|]*|VERIFY|verify|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_4_5"
  elif grep -q '^[^|]*|IMPLEMENT|implement|done|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_4_5"
  elif [ "$_DR_MODE" = "auto" ] && _entry_hold_after_pass "$LOG_VIEW"; then
    # auto-mode-no-complexity-hold D7, auto mode only: the entry gate held
    # after an earlier pass and nothing was implemented since. The branch
    # below would match the earlier pass and skip the hold; here the later
    # line decides. semi-auto and manual keep the order below.
    RESUME_STEP="GATE_HELD"
  elif _reconcile_hold_after_pass "$LOG_VIEW"; then
    # GitHub #942: gate reconcile held again after the last gate pass (a
    # pass fleetd's probe appended, then STEP_3_5 below). The pass line must
    # not skip that hold: resolved like a reconcile hold with no pass.
    RESUME_STEP="GATE_HELD"
  elif _entry_hold_released_unreconciled "$LOG_VIEW" && _person_approved_current_plan; then
    # GitHub #942: fleetd's gate-hold probe released an entry hold on a
    # person's approval and appended the gate's pass line. The pass line
    # alone would skip the answers the person wrote, so the ticket goes
    # through gate reconcile first, as a held ticket resumed by hand does
    # (and as fleetd's phase dispatch does, from the hold row's position).
    # Only on the facts the GATE_HELD route below releases on; anything
    # else keeps the old route.
    RESUME_STEP="STEP_3_5"
    hb_gate "resume-point" "ok" "entry gate passed on fleetd's re-check after a hold, on a person's approval — resuming at STEP_3_5 (comment reconciliation)"
  elif grep -qE '^[^|]*\|GATE\|(gate\|done\||reconcile\|done\|clean)' "$LOG_VIEW"; then
    # Accept both the original gate-check completion marker (GATE|gate|done|)
    # and ticket-gate-reconcile's clean completion marker
    # (GATE|reconcile|done|clean). Without this, STEP_3_5 loops forever after
    # re-approval unless a hand-authored compensating GATE|gate|done| line is
    # written (see CRE-12 retro, 2026-08-29; GitHub #146). A held reconcile
    # (GATE|reconcile|done|cycle#N|held: ...) must NOT match this branch — it
    # needs to route back to GATE_HELD, not skip into IMPLEMENT (GitHub #195).
    RESUME_STEP="STEP_4"
  elif grep -qE '^[^|]*\|GATE\|reconcile\|done\|.*held:' "$LOG_VIEW"; then
    # ticket-gate-reconcile deliberately held this cycle for human input —
    # resuming must not bypass the hold (GitHub #195).
    RESUME_STEP="GATE_HELD"
  elif grep -q '^[^|]*|GATE|gate|fail|held' "$LOG_VIEW"; then
    RESUME_STEP="GATE_HELD"
  elif grep -q '^[^|]*|META|gate-stop|fail|EXEC_NO_ARTIFACT' "$LOG_VIEW"; then
    # EXEC phase claimed done but artifact was never written — re-run EXEC
    RESUME_STEP="STEP_2"
    hb_gate "resume-point" "ok" "EXEC_NO_ARTIFACT detected — resuming at STEP_2 (re-run EXEC)"
  elif [ "$PLAN_REVIEW" = "review" ] && grep -q '^[^|]*|EXEC|create-artifact|done|' "$LOG_VIEW"; then
    # The router reviews the plan itself (STEP_2_2) and no verdict covers the
    # plan as it now stands: EXEC wrote it, or wrote it again after a BLOCKED
    # verdict. Ahead of the ADVERSARIAL_BLOCKED branch below on purpose: in
    # router mode EXEC never writes a passing adversarial-review line, so that
    # branch would re-run EXEC forever after a person revised a stopped plan.
    RESUME_STEP="STEP_2_2"
  elif [ "$PLAN_REVIEW" = "revise" ]; then
    # Latest review BLOCKED the plan, under the cap, plan not yet revised:
    # re-run EXEC from create-artifact with the findings file as input (the
    # router adds the revise instructions; EXEC_FROM is forced below).
    RESUME_STEP="STEP_2"
    _PLAN_REVISE_RESUME=1
    hb_gate "resume-point" "ok" "plan review BLOCKED — resuming at STEP_2 (revise from create-artifact)"
  elif {
    _adv_ln=$(grep -n '^[^|]*|META|gate-stop|fail|ADVERSARIAL_BLOCKED' "$LOG_VIEW" 2>/dev/null | tail -1 | cut -d: -f1 || true)
    [ -n "$_adv_ln" ]
  } && ! grep -qE '^[^|]*\|EXEC\|adversarial-review\|done\|(PASS|WARNINGS)' < <(tail -n "+$((_adv_ln + 1))" "$LOG_VIEW" 2>/dev/null); then
    # Only a passing re-review (PASS/WARNINGS) resolves the block. Since
    # GitHub #203, Step 3.6 writes `adversarial-review|done|BLOCKED`
    # *before* its gate-stop, so a run that died between those two lines
    # leaves a `done|BLOCKED` after the previous round's gate-stop — that
    # must not read as "a fix landed".
    # An ADVERSARIAL_BLOCKED gate-stop halted EXEC and nothing since has
    # re-run adversarial-review to confirm a fix actually landed. Without
    # this branch, resume falls through to the EXEC|create-artifact|done|
    # match below and resolves STEP_2_5 (gate-check) — which, for an
    # already-approved complex ticket, sails straight to implement with
    # zero automated re-verification that a hand-revised plan actually
    # fixed the blocking defects (WIL-77, 2026-09-09; a human only
    # *claimed* the revision was correct). Re-run EXEC from create-artifact
    # — ticket-appraise-exec's own documented recovery instruction (SKILL.md
    # Step 3.6) — which replays regression-guard then adversarial-review in
    # order, exactly the two checks a plan edit invalidates. EXEC_FROM is
    # forced to "create-artifact" below (Level 2), overriding whatever the
    # generic per-sub-step extraction finds, because regression-guard's own
    # `done` line is written *before* adversarial-review runs and blocks —
    # the generic scan would otherwise resolve "regression-guard" and skip
    # straight past adversarial-review again.
    RESUME_STEP="STEP_2"
    _ADV_BLOCKED_RESUME=1
    hb_gate "resume-point" "ok" "ADVERSARIAL_BLOCKED unresolved — resuming at STEP_2 (re-run from create-artifact)"
  elif grep -q '^[^|]*|EXEC|create-artifact|done|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_2_5"
  elif grep -q '^[^|]*|REPRODUCE|reproduce|' "$LOG_VIEW" && ! grep -q '^[^|]*|REPRODUCE|reproduce|done|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_1_5"
  elif grep -q '^[^|]*|APPRAISE|appraise|done|' "$LOG_VIEW"; then
    RESUME_STEP="STEP_2"
  else
    RESUME_STEP="STEP_1"
  fi
fi

# ── Worker liveness ────────────────────────────────────────────────────────
# Answers one question for zombie detection: is some *other* live process
# still working this ticket?
#
# The original test was a bare `pgrep -f "ticket-auto.*${TICKET_ID}"`, which
# got both halves of that question wrong.
#
#   * It only ever matches a ticket-level `claude -p '/ticket-auto <ID> …'`
#     worker. It cannot match a fleetd-spawned *phase* worker, whose cmdline
#     is `claude -p '/ticket-appraise <ID> …'`, and it matches nothing at all
#     on the interactive path, where phases run as in-process Agent-tool
#     subagents with no cmdline of their own. Each miss reads as "the agent
#     is gone", so a live bracket is declared a zombie and its phase is
#     re-dispatched on top of the run still holding it.
#   * It also matches *this script* and its own ancestry: detect-resume.sh
#     lives under `.../ticket-auto-pipeline/skills/…` and is invoked with the
#     ticket id as argv[1], so `ticket-auto.*<ID>` matches its own cmdline.
#     A self-match reports "alive" unconditionally and suppresses zombie
#     detection entirely.
#
# The ancestry exclusion is the substantive part, not a tidy-up. The process
# that resumes a ticket is normally a descendant of the worker running it, so
# an ancestor being alive says nothing about whether the *previous* generation
# that opened this waiting bracket survived — which is the only thing the
# zombie check is asking. Evidence must come from a process outside our own
# chain.
#
# Ordered authoritative-first: the fleet run registry records the pid fleetd
# actually spawned, so it is consulted before the process table.

# Pids from this process up to init, used to exclude our own chain.
# Usage: _proc_ancestry   → newline-separated pid list on stdout
_proc_ancestry() {
  local pid=$$ guard=0
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] && [ "$guard" -lt 64 ]; do
    echo "$pid"
    pid=$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null || echo "")
    case "$pid" in '' | *[!0-9]*) break ;; esac
    guard=$((guard + 1))
  done
}

# Usage: _ticket_worker_alive <ticket_id>   → 0 alive elsewhere, 1 gone
_ticket_worker_alive() {
  local tid="$1"
  [ -n "$tid" ] || return 1

  # 0. Two Linux users, and this process is control's: the spawner knows
  #    every worker fleetd started, also the phase workers whose record and
  #    command line the checks below do not read. `kill -0` says nothing
  #    here: it fails for another user's live process. No answer is never
  #    "gone". An empty answer leaves the process list, for a session a
  #    person started.
  local held
  if wz_on; then
    held=$(wz_spawner workers --ticket "$tid") || return 0
    [ -z "$held" ] || return 0
  fi

  local ancestry
  ancestry=$(_proc_ancestry)

  # 1. Fleet run registry (authoritative when fleetd spawned the run).
  #    Both the ticket-level file and any phase-scoped sibling count.
  #    With FLEET_STATE_DIR unset the fleet state files sit in the
  #    per-ticket log dir resolved above (state-root-anchor).
  local state_dir="${FLEET_STATE_DIR:-$_DR_LOG_DIR}"
  if [ -d "$state_dir" ]; then
    local run_file pid ticks current
    for run_file in "${state_dir}/${tid}-run.json" "${state_dir}/${tid}-"*"-run.json"; do
      [ -f "$run_file" ] || continue
      pid=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('pid',''))" \
        "$run_file" 2>/dev/null || echo "")
      case "$pid" in '' | *[!0-9]*) continue ;; esac
      if [ "$pid" -le 1 ] || grep -qx "$pid" <<<"$ancestry"; then continue; fi
      kill -0 "$pid" 2>/dev/null || continue

      # PID-reuse guard, mirroring spawn-helper.sh: a recycled pid is a
      # different process and must not be read as this worker still running.
      ticks=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('start_ticks',''))" \
        "$run_file" 2>/dev/null || echo "")
      if [ -n "$ticks" ] && [ -r "/proc/$pid/stat" ]; then
        current=$(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null || echo "")
        if [ -n "$current" ] && [ "$current" != "$ticks" ]; then continue; fi
      fi
      return 0
    done
  fi

  # 2. Process table, covering every shape a worker cmdline actually takes:
  #    the ticket-level router (`-p '/ticket-auto <ID> …'`) and any per-phase
  #    skill invocation (`-p '/ticket-implement <ID> …'`), generalising the
  #    pattern `_fleet_tid_live` (fleet-controller/lib/fleet-reconcile.sh)
  #    already uses. Both halves of the anchoring matter: requiring whitespace
  #    between the skill name and the id keeps the pattern from matching any
  #    path that merely contains "ticket-auto" — this script's own cmdline is
  #    one — and the trailing (non-digit|end) guard keeps CRE-9 from matching
  #    a live CRE-90 worker.
  local pat found
  for pat in "ticket-auto[[:space:]]+${tid}([^0-9]|$)" "/ticket-[a-z-]+[[:space:]]+${tid}([^0-9]|$)"; do
    found=$(pgrep -f "$pat" 2>/dev/null || true)
    [ -n "$found" ] || continue
    local candidate
    while read -r candidate; do
      [ -n "$candidate" ] || continue
      if grep -qx "$candidate" <<<"$ancestry"; then continue; fi
      return 0
    done <<<"$found"
  done

  return 1
}

# ── Zombie detection ───────────────────────────────────────────────────────
# Detect steps stuck on "waiting" where the agent process is gone.
# A zombie is: status=waiting, timestamp > 5 min old, no agent process alive.
if [ -s "$LOG_VIEW" ]; then
  _zombie_cutoff=$(date -d "5 minutes ago" +%s 2>/dev/null || echo 0)
  if [ "$_zombie_cutoff" -gt 0 ]; then
    while IFS=: read -r _z_lineno _zline; do
      _z_iso=$(echo "$_zline" | awk -F'|' '{print $1}')
      _z_phase=$(echo "$_zline" | awk -F'|' '{print $2}')
      _z_step=$(echo "$_zline" | awk -F'|' '{print $3}')

      # Skip non-phase lines (META, schema headers) and inspector steps.
      # Inspector spawns are advisory observers; their zombies must not
      # trigger phase re-runs (RLVR Phase 1 — F4 fix).
      case "$_z_step" in phase-inspector-*) continue ;; esac
      case "$_z_phase" in APPRAISE | REPRODUCE | EXEC | GATE | IMPLEMENT | VERIFY | PR-REVIEW | MAINTENANCE) ;; *) continue ;; esac

      # Skip if a later done/fail entry for the same phase+step already
      # resolved this waiting marker. Long-lived, multi-generation pipeline
      # logs accumulate old waiting lines from crashed/superseded attempts
      # that a subsequent run went on to complete; without this check every
      # resume re-flags them as zombies and clobbers forward progress that
      # already happened (discovered live 2026-08-27 debugging CRE-9 — a
      # fresh GATE pass was immediately overwritten back to STEP_3 by a
      # week-old resolved GATE/reconcile waiting line).
      # Captured via command substitution, then matched with a herestring
      # (not a live pipe into grep -q): under `set -o pipefail` (active in
      # this script), `tail | grep -q` would have `tail` killed by SIGPIPE
      # the instant grep -q's first match closes its stdin, and pipefail
      # reports that SIGPIPE exit (141) as pipeline failure even though grep
      # truly matched — silently defeating this whole check on any phase+step
      # with more than one later resolution line (e.g. MAINTENANCE/prescan,
      # which accumulates one per repo).
      _z_rest="$(tail -n "+$((_z_lineno + 1))" "$LOG_VIEW" 2>/dev/null)"
      if grep -q "^[^|]*|${_z_phase}|${_z_step}|\(done\|fail\)|" <<<"$_z_rest"; then
        continue
      fi

      # An operator stopped this phase on purpose (#572): a later
      # `META|operator-stop|` line. The bracket is closed with a distinct
      # `operator-stopped:` message, which verify-checkpoint.sh's counters
      # (VERIFY_ATTEMPTS, VERIFY_LAST, verify-retry-decide.sh) skip just like
      # `zombie-detected:` — neither is a verdict. The 5-minute age cutoff
      # does not apply: the stop marker is the evidence, not elapsed time.
      _z_opstop=0
      if grep -q '^[^|]*|META|operator-stop|' <<<"$_z_rest"; then
        _z_opstop=1
      fi

      _z_epoch=$(date -d "$_z_iso" +%s 2>/dev/null || echo 0)
      if [ "$_z_opstop" = "1" ] || { [ "$_z_epoch" -gt 0 ] && [ "$_z_epoch" -lt "$_zombie_cutoff" ]; }; then
        # Older than 5 minutes (or operator-stopped) — check for agent process
        if ! _ticket_worker_alive "$TICKET_ID"; then
          if [ "$_z_opstop" = "1" ]; then
            _z_msg="operator-stopped: ${_z_phase} ${_z_step}"
            _plog "$LOG_FILE" "$_z_phase" "$_z_step" "fail" "$_z_msg"
            hb_gate "zombie-detection" "skip" "operator stop: ${_z_phase}/${_z_step} — re-running phase, no attempt counted"
          else
            _z_msg="zombie-detected: ${_z_phase} ${_z_step}"
            _plog "$LOG_FILE" "$_z_phase" "$_z_step" "fail" "$_z_msg"
            hb_gate "zombie-detection" "fail" "zombie detected: ${_z_phase}/${_z_step} — re-running phase"
          fi
          # Record this exact line as orchestrator-written in the control
          # file: the attempt counters only discount a synthetic close they
          # find recorded there, never one an agent appended to the log.
          if declare -f verify_ctl_record_synthetic >/dev/null 2>&1 &&
            tail -n 1 "$LOG_VIEW" 2>/dev/null | grep -qF "|${_z_phase}|${_z_step}|fail|${_z_msg}"; then
            verify_ctl_record_synthetic "$LOG_FILE" \
              "$(wc -l <"$LOG_VIEW" | tr -d ' ')"
          fi

          # Set resume point to re-run the phase
          case "$_z_phase" in
          APPRAISE) RESUME_STEP="STEP_1" ;;
          REPRODUCE) RESUME_STEP="STEP_1_5" ;;
          EXEC)
            # PHASE=EXEC is shared by STEP_2 and the router's plan review
            # (STEP_2_2, STEP=plan-review): a review that died re-runs the
            # review, never the phase that wrote the plan.
            case "$_z_step" in
            plan-review) RESUME_STEP="STEP_2_2" ;;
            *) RESUME_STEP="STEP_2" ;;
            esac
            ;;
          GATE)
            # PHASE=GATE is shared by two dispatch-table steps: STEP_2_5/
            # STEP_3 (gate-check.sh, synchronous bash run inline by the
            # router — it writes GATE|gate|start then done/fail in the same
            # invocation and never a |waiting| bracket, so it structurally
            # cannot zombie) and STEP_3_5 (the isolated ticket-gate-reconcile
            # agent, spawned via spawn_agent_pre with STEP=reconcile, which
            # DOES write GATE|reconcile|waiting|... and can genuinely zombie
            # mid-run). Routing every GATE zombie to STEP_3 silently skipped
            # the actual stuck reconciliation and re-ran gate-check.sh's
            # entry checks instead (GitHub #353 — same defect class as the
            # PR-REVIEW fix above). _z_step is "gate" only for gate-check.sh
            # (unreachable as a zombie) and "reconcile" for the agent spawn,
            # so branch on it the same way MAINTENANCE already does below.
            case "$_z_step" in
            reconcile) RESUME_STEP="STEP_3_5" ;;
            *) RESUME_STEP="STEP_3" ;;
            esac
            ;;
          IMPLEMENT) RESUME_STEP="STEP_4" ;;
          VERIFY) RESUME_STEP="STEP_4_5" ;;
          # PR Review dispatches at STEP_4_6 per ticket-auto/SKILL.md, not
          # STEP_5 (Document + Wiki Maintenance) — that stale label sent a
          # PR-REVIEW zombie straight past PR-REVIEW into MAINTENANCE,
          # implicitly treating an unresolved BLOCK/no-PR state as if it had
          # passed review (WIL-77 retro, 2026-09-10; caught and overridden by
          # the human operator, who re-dispatched PR-REVIEW manually before
          # this could skip a genuine bad-diff BLOCK the same way).
          PR-REVIEW) RESUME_STEP="STEP_4_6" ;;
          MAINTENANCE)
            # PHASE=MAINTENANCE is shared by two unrelated dispatch sites:
            # the Prescan gate (STEP=prescan, runs BEFORE appraise) and real
            # STEP_5 (STEP=document/wiki-maintenance, runs AFTER pr-review).
            # A stale prescan zombie must never force RESUME_STEP=STEP_5 on
            # a ticket that hasn't even reached APPRAISE yet (GitHub #151) —
            # leave RESUME_STEP untouched so the normal phase-order
            # computation above decides the resume point, exactly as if
            # this zombie flag hadn't fired.
            case "$_z_step" in
            prescan) : ;;
            *) RESUME_STEP="STEP_5" ;;
            esac
            ;;
          esac
        fi
      fi
    done < <(grep -n '|waiting|' "$LOG_VIEW" 2>/dev/null || true)
  fi
fi

# ── GATE_HELD handling ──────────────────────────────────────────────────────

if [ "$RESUME_STEP" = "GATE_HELD" ]; then
  _gh_again="run approve.sh again"
  ! { declare -f wz_managed >/dev/null 2>&1 && wz_managed; } || _gh_again="a person decides in the dashboard"
  # tracker-approval-by-script: the manifest is the sole approval decision
  # read — no tracker fetch, so the old fetch-failure branch (issue #362,
  # LINEAR_GET_ISSUE_NULL_CONTINUES) no longer applies: there is no fetch
  # left to fail. A missing manifest is a distinct migration/provisioning
  # gap (D3) and gets its own warning rather than being silently folded
  # into "not approved yet".
  GATE_HELD_APPROVED=""
  GATE_HELD_APPROVED_RC=0
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    GATE_HELD_APPROVED=$(get_ticket_manifest_field "$TICKET_ID" approved 2>/dev/null) || GATE_HELD_APPROVED_RC=$?
  else
    GATE_HELD_APPROVED_RC=1
  fi
  # A held ticket is released by a person's approval only
  # (approval_provenance=human, written by /ticket-approve's script at a
  # terminal). A policy approval never lifts a hold: this resume goes to
  # gate-reconcile and then IMPLEMENT without re-running the entry gate.
  GATE_HELD_STAGE=""
  GATE_HELD_PROVENANCE=""
  if [ "$GATE_HELD_APPROVED_RC" -eq 0 ] && [ "$GATE_HELD_APPROVED" = "true" ]; then
    GATE_HELD_STAGE=$(get_ticket_manifest_field "$TICKET_ID" stage 2>/dev/null) || true
    GATE_HELD_PROVENANCE=$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null) || true
  fi
  # ...and only for the plan the person approved (lib/plan-binding.sh):
  # an approved file edited, shortened or removed, a new file in the change
  # dir, or an approval recorded before plan binding keeps the hold.
  GATE_HELD_PLAN="unchecked"
  if [ "$GATE_HELD_APPROVED_RC" -eq 0 ] && [ "$GATE_HELD_APPROVED" = "true" ] && [ "$GATE_HELD_STAGE" = "Ready" ] && [ "$GATE_HELD_PROVENANCE" = "human" ]; then
    if declare -f plan_binding_check >/dev/null 2>&1 && plan_binding_check "$TICKET_ID" --log-file "$LOG_FILE" >/dev/null 2>&1; then
      GATE_HELD_PLAN="match"
    else
      GATE_HELD_PLAN="changed"
      if declare -f plan_binding_hold_message >/dev/null 2>&1; then
        # Once per distinct message: a held ticket is resumed again and again.
        plan_binding_check "$TICKET_ID" --log-file "$LOG_FILE" >/dev/null 2>&1 || true
        _gh_plan_msg=$(plan_binding_hold_message "$TICKET_ID")
        grep -qF -- "|META|plan-binding|warn|$_gh_plan_msg" "$LOG_VIEW" 2>/dev/null ||
          _plog "$LOG_FILE" "META" "plan-binding" "warn" "$_gh_plan_msg"
      else
        _plog "$LOG_FILE" "META" "plan-binding" "warn" "PLAN_CHANGED_SINCE_APPROVAL — lib/plan-binding.sh not found; reinstall the plugin, then $_gh_again"
      fi
    fi
  fi
  # The no-browser switch (VERIFY_NO_BROWSER=true, gate-check.sh Check 2.6b):
  # its hold is no approval hold. In every mode, and also with a person's
  # approval in the manifest, the resume goes back to the entry gate, which
  # holds again until the ticket states another verify mode or the switch is
  # off, and applies every other check as before. An approval must never
  # carry such a ticket past the gate to IMPLEMENT.
  _DR_NO_BROWSER_HELD=0
  if [ "$_REAPPROVE_HELD" != "1" ]; then
    case "$(_last_entry_hold_text "$LOG_VIEW")" in
    "held: verify needs a browser"*) _DR_NO_BROWSER_HELD=1 ;;
    esac
  fi
  if [ "$_DR_NO_BROWSER_HELD" = "1" ]; then
    RESUME_STEP="STEP_2_5"
    hb_gate "resume-point" "ok" "entry gate was held by the no-browser switch — resuming at STEP_2_5 (entry gate), which decides again"
  elif [ "$GATE_HELD_PLAN" = "match" ] && [ "$_REAPPROVE_HELD" = "1" ]; then
    # A person approved the amended plan: the reapprove gate's hold is over.
    # The release line closes the hold for pipeline-finalize.sh and for the
    # next resume (`passed` above), which re-implements.
    RESUME_STEP="STEP_4"
    _plog "$LOG_FILE" "GATE" "reapprove" "done" "released: a person's approval (resume)"
    hb_gate "resume-point" "ok" "reapprove gate was held but a person approved the amended plan — resuming at STEP_4 (re-implement)"
  elif [ "$GATE_HELD_PLAN" = "match" ]; then
    RESUME_STEP="STEP_3_5"
    hb_gate "resume-point" "ok" "gate was held but manifest records approval — resuming at STEP_3_5 (comment reconciliation)"
  elif [ "$GATE_HELD_APPROVED_RC" -eq 3 ] && [ -z "${REPOS_ROOT:-}" ]; then
    # GitHub #902: the manifest could not be read at all, so whether a
    # person approved is unknown. GATE_STILL_HELD would send the user to
    # run approve.sh again for nothing.
    RESUME_STEP="REPOS_ROOT_UNRESOLVED"
    echo "detect-resume.sh: REPOS_ROOT is not set and neither the ticket env file nor ./CLAUDE.md names it — cannot read ${TICKET_ID}'s manifest, so its approval is unknown. Run from the tickets root or export REPOS_ROOT, then retry." >&2
    _plog "$LOG_FILE" "META" "manifest" "warn" "REPOS_ROOT_UNRESOLVED — manifest for $TICKET_ID not readable at resume (resolve rc=${_DR_ROOT_RC})"
    hb_gate "resume-point" "fail" "gate state unknown — REPOS_ROOT unresolved"
  else
    # No person released this hold. In effective mode `auto` the gate itself
    # may (auto-mode-no-complexity-hold D7); it decides, never this script:
    #   - reapprove hold: the reapprove gate is run again. Exit 0 resumes at
    #     STEP_4 (it writes its own GATE|reapprove|done| line and release);
    #     any other result leaves the ticket held. The read-only
    #     `--mode implement` check runs first, with the same rule, so a
    #     ticket that would hold again gets no second hold line or event.
    #   - entry hold whose last text is exactly `held: complex ticket`, or
    #     starts with `held: PLAN_CHANGED_SINCE_APPROVAL`: back to the entry
    #     gate, STEP_2_5.
    #   - any other entry hold (an open [needs-human] question, `held:
    #     default`, a readiness hold), a gate-reconcile hold, and every hold
    #     in semi-auto or manual mode: still held, as before.
    _DR_AUTO_ROUTE=""
    if [ "$_DR_MODE" = "auto" ]; then
      if [ "$_REAPPROVE_HELD" = "1" ]; then
        _dr_gate_sh=""
        if [ -f "$LIB_DIR/gate-check.sh" ]; then
          _dr_gate_sh="$LIB_DIR/gate-check.sh"
        elif [ -f "$(dirname "${BASH_SOURCE[0]}")/../../lib/gate-check.sh" ]; then
          _dr_gate_sh="$(dirname "${BASH_SOURCE[0]}")/../../lib/gate-check.sh"
        fi
        if [ -n "$_dr_gate_sh" ] &&
          bash "$_dr_gate_sh" "$TICKET_ID" "$LOG_FILE" - --mode implement >/dev/null 2>&1 &&
          bash "$_dr_gate_sh" "$TICKET_ID" "$LOG_FILE" "$HB_LOG_FILE" --mode reapprove >/dev/null 2>&1; then
          _DR_AUTO_ROUTE="STEP_4"
        fi
      else
        _dr_hold_text=$(_last_entry_hold_text "$LOG_VIEW")
        case "$_dr_hold_text" in
        "held: complex ticket" | "held: PLAN_CHANGED_SINCE_APPROVAL"*) _DR_AUTO_ROUTE="STEP_2_5" ;;
        "held: open [needs-human] question(s) ("[0-9]*)
          # agent-assumed-questions (slice B): every question left is an
          # [agent-assumed] item the check now finds valid (a hold from
          # before 0.227.0, or an item a person mended). The entry gate
          # decides again; this only routes there.
          ! _dr_assumed_only_valid || _DR_AUTO_ROUTE="STEP_2_5"
          ;;
        esac
      fi
    fi
    if [ "$_DR_AUTO_ROUTE" = "STEP_4" ]; then
      RESUME_STEP="STEP_4"
      hb_gate "resume-point" "ok" "reapprove gate was held; in auto mode it passed when run again — resuming at STEP_4 (re-implement)"
    elif [ "$_DR_AUTO_ROUTE" = "STEP_2_5" ]; then
      RESUME_STEP="STEP_2_5"
      hb_gate "resume-point" "ok" "entry gate was held for complexity, a changed plan or assumptions that are now valid; auto mode — resuming at STEP_2_5 (entry gate)"
    else
      RESUME_STEP="GATE_STILL_HELD"
      if [ "$GATE_HELD_APPROVED_RC" -ne 0 ]; then
        _plog "$LOG_FILE" "META" "manifest" "warn" "MANIFEST_MISSING — no local manifest for $TICKET_ID at resume"
      fi
      if [ "$GATE_HELD_PLAN" = "changed" ]; then
        hb_gate "resume-point" "fail" "gate still held — PLAN_CHANGED_SINCE_APPROVAL: $_gh_again"
      else
        hb_gate "resume-point" "fail" "gate still held — requires approval"
      fi
    fi
  fi
fi

# ── Control facts: no gate skip from log lines (control-recorded-facts D7) ──
# Only with FLEET_CONTROL_FACTS_DIR set (fleetd with FLEET_CONTROL_FACTS=true
# runs this script as a helper at adoption) and a facts file that says `ok`.
# A route past the entry gate is taken only when fleetd's own position is
# past it (CONTROL_POSITION); a `GATE|...|done` line, a reconcile line or a
# later phase's line alone sends the ticket back to the entry gate (STEP_3),
# which passes again on its own rule. Unset: nothing is read, nothing
# changes. Not a security boundary (one Linux user).
if [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ]; then
  if ! declare -f control_facts_load >/dev/null 2>&1; then
    if [ -f "$LIB_DIR/control-facts.sh" ]; then
      source "$LIB_DIR/control-facts.sh"
    elif [ -f "$(dirname "${BASH_SOURCE[0]}")/../../lib/control-facts.sh" ]; then
      source "$(dirname "${BASH_SOURCE[0]}")/../../lib/control-facts.sh"
    fi
  fi
  if declare -f control_facts_load >/dev/null 2>&1 &&
    control_facts_past_gate "$RESUME_STEP" &&
    control_facts_load "$TICKET_ID" &&
    ! control_facts_past_gate "${CONTROL_POSITION:-}"; then
    hb_gate "resume-point" "ok" "control facts: fleetd's position (${CONTROL_POSITION:-none}) is not past the entry gate — resuming at STEP_3 instead of $RESUME_STEP"
    RESUME_STEP="STEP_3"
  fi
fi

# ── Level 2: per-sub-skill _FROM extraction ─────────────────────────────────

APPRAISE_FROM=""
REPRODUCE_FROM=""
EXEC_FROM=""
IMPLEMENT_FROM=""
MAINTENANCE_FROM=""
DOCUMENT_FROM=""
VERIFY_FROM=""
VERIFY_CHECKPOINT=""
PR_REVIEW_FROM=""
PR_ITERATE_FROM=""

if [ -s "$LOG_VIEW" ]; then
  APPRAISE_FROM=$(grep '^[^|]*|APPRAISE|[^|]*|done|' "$LOG_VIEW" 2>/dev/null |
    grep -v '|APPRAISE|appraise|done|' |
    tail -1 | awk -F'|' '{print $3}' || true)

  REPRODUCE_FROM=$(grep '^[^|]*|REPRODUCE|[^|]*|done|' "$LOG_VIEW" 2>/dev/null |
    grep -v '|REPRODUCE|reproduce|done|' |
    tail -1 | awk -F'|' '{print $3}' || true)

  # EXEC_FROM extracts the last sub-step within the EXEC phase, excluding the
  # terminal EXEC|create-artifact|done| marker. The grep -v '|EXEC|exec|done|'
  # exclusion below is currently a no-op — no producer ever writes "exec" as a
  # step name; the canonical terminal marker is "create-artifact", which this
  # grep already excludes via the |EXEC|[^|]*|done| pattern (it only matches
  # sub-step lines, never the terminal marker). The exclusion is harmless and
  # retained as a safety net in case a legacy log with the old token shape is
  # ever re-read.
  EXEC_FROM=$(grep '^[^|]*|EXEC|[^|]*|done|' "$LOG_VIEW" 2>/dev/null |
    grep -v '|EXEC|exec|done|' |
    grep -v '|EXEC|plan-review|' |
    tail -1 | awk -F'|' '{print $3}' || true)

  # An unresolved ADVERSARIAL_BLOCKED gate-stop (Level 1 above) always
  # resumes at create-artifact, overriding the generic scan above — see the
  # comment on that branch for why the generic result can't be trusted here.
  if [ "${_ADV_BLOCKED_RESUME:-}" = "1" ] || [ "${_PLAN_REVISE_RESUME:-}" = "1" ]; then
    EXEC_FROM="create-artifact"
  fi

  IMPLEMENT_FROM=$(grep '^[^|]*|IMPLEMENT|[^|]*|done|' "$LOG_VIEW" 2>/dev/null |
    grep -v '|IMPLEMENT|implement|done|' |
    grep -v '|IMPLEMENT|phase-inspector-' |
    tail -1 | awk -F'|' '{print $3}' || true)

  MAINTENANCE_FROM=$(grep '^[^|]*|MAINTENANCE|[^|]*|done|' "$LOG_VIEW" 2>/dev/null |
    grep -v '|MAINTENANCE|maintenance|done|' |
    grep -v '|MAINTENANCE|document|done|' |
    grep -v '|MAINTENANCE|prescan|' |
    tail -1 | awk -F'|' '{print $3}' || true)

  DOCUMENT_FROM=$(grep '^[^|]*|MAINTENANCE|document|done|' "$LOG_VIEW" 2>/dev/null |
    tail -1 | awk -F'|' '{print $3}' || true)

  # VERIFY_FROM and VERIFY_CHECKPOINT are scoped to the CURRENT verify attempt
  # (review finding DET-RV-16): only lines after the last real
  # `VERIFY|verify|done|`/`fail|` verdict or `IMPLEMENT|implement` line count.
  # An attempt that reached a verdict is over — the next attempt runs against
  # re-implemented code and must re-check every criterion, never skip one an
  # earlier attempt passed. A crashed attempt reached no verdict, so its own
  # progress is kept, including across a recorded zombie close written above
  # (#607); an operator stop or reset ends the attempt. The scoping
  # lives in lib/verify-checkpoint.sh, which ticket-verify also calls; fleetd
  # mirrors it in last_verify_checkpoint / last_verify_criterion.
  VERIFY_FROM=$(verify_attempt_lines "$LOG_FILE" |
    grep '^[^|]*|VERIFY|[^|]*|done|' |
    grep -v '|VERIFY|verify|done|' |
    grep -v '|VERIFY|phase-inspector-' |
    tail -1 | awk -F'|' '{print $3}' || true)
  # Highest criterion passed in this attempt — the per-criterion checkpoint
  # ticket-verify writes as `VERIFY|checkpoint|done|criterion-{N}-pass`.
  VERIFY_CHECKPOINT=$(verify_checkpoint_criterion "$LOG_FILE")

  PR_REVIEW_FROM=$(grep '^[^|]*|PR-REVIEW|[^|]*|done|' "$LOG_VIEW" 2>/dev/null |
    grep -v '|PR-REVIEW|pr-review|done|' |
    grep -v '|PR-REVIEW|plan-iterate' |
    grep -v '|PR-REVIEW|phase-inspector-' |
    tail -1 | awk -F'|' '{print $3}' || true)

  PR_ITERATE_FROM=$(grep '^[^|]*|PR-REVIEW|iterate-[^|]*|done|' "$LOG_VIEW" 2>/dev/null |
    tail -1 | awk -F'|' '{print $3}' || true)
fi

# ── Reconcile cycle extraction ──────────────────────────────────────────────

# Counts DISTINCT cycle numbers, not lines: each cycle is logged twice — the
# gate-reconcile agent's own `done|cycle#N|held: ...` and the router's
# spawn_agent_post line whose MSG echoes `cycle#N` — and spawn_agent_post's
# last-line dup guard misses the echo whenever a META line lands in between.
# fleetd/phase_dispatch.py's resolve_loop_counters applies the same rule.
#
# The three log counters below count only the lines after a person's start
# that fleetd passed in FLEET_START_POINT (lib/start-point.sh, sourced
# through verify-checkpoint.sh; VERIFY_ATTEMPTS applies it there). 0, the
# answer whenever the name is unset or refused: the whole log, as before.
_DR_START=0
if [ -n "${FLEET_START_POINT:-}" ] && declare -f start_point_line >/dev/null 2>&1; then
  _DR_START=$(start_point_line "$TICKET_ID" "$LOG_FILE") || _DR_START=0
  [[ "$_DR_START" =~ ^[0-9]+$ ]] || _DR_START=0
fi
# _dr_counted_grep <grep args> — grep over the counted lines of the log.
_dr_counted_grep() {
  if [ "$_DR_START" -gt 0 ]; then
    tail -n "+$((_DR_START + 1))" "$LOG_VIEW" 2>/dev/null | grep "$@"
  else
    grep "$@" "$LOG_VIEW"
  fi
}
RECONCILE_CYCLE=$(_dr_counted_grep -o '^[^|]*|GATE|reconcile|done|cycle#[0-9]*' 2>/dev/null |
  sed 's/.*cycle#//' | sort -u | wc -l | tr -d ' ' || true)
RECONCILE_CYCLE=${RECONCILE_CYCLE:-0}

# ── Browser-state correction ────────────────────────────────────────────────

# `checkpoint` is not a ticket-verify --from-step value: a per-criterion
# checkpoint is written inside execute-steps, so it resumes as execute-steps
# (then the browser correction below). The criterion number travels
# separately as VERIFY_CHECKPOINT.
if [ "$VERIFY_FROM" = "checkpoint" ]; then
  VERIFY_FROM="execute-steps"
fi
# Allow-list (#620): only build-plan resumes past setup. It is written at the
# end of Step 2, after Step 1.6 (verify lock, worktrees, env-start, seeds) and
# Step 1.7 have completed. Every other step — load-context (end of Step 1,
# before 1.6), seed-apply, seed-precheck, verify-lock, worktree-setup,
# pre-flight, or a step added later — restarts ticket-verify from Step 1
# (empty): seeding is idempotent and the lock must be re-acquired after a
# crash anyway. Passed criteria are still skipped: ticket-verify reads its
# checkpoint at the criterion loop, independent of --from-step. fleetd's
# last_verify_checkpoint applies the same mapping.
case "$VERIFY_FROM" in
"" | build-plan) ;;
browser-session | navigate | execute-steps) VERIFY_FROM="build-plan" ;;
*) VERIFY_FROM="" ;;
esac

# ── Context restoration (mid-pipeline only) ─────────────────────────────────

TICKET_DIR=""
COMPLEXITY=""
ARTIFACT_TYPE=""
BRANCH=""
BASE_BRANCH=""
INTEGRATION_BRANCH=""
BRANCH_SOURCE=""
UAT_POLICY=""
MERGE_POLICY=""
TICKET_ENV=""
TICKET_TITLE=""
VERIFY_ATTEMPTS=0
VERIFY_LAST=""
ITERATION=0
PR_FEEDBACK_CYCLE=0

# Branch-context recovery is independent of RESUME_STEP — it's written at
# the preamble (ticket-preamble.sh) before the first agent spawn and must be recoverable from any
# resume state, including STEP_1 and GATE_STILL_HELD.
if [ -s "$LOG_VIEW" ]; then
  _branch_ctx=$(grep '^[^|]*|META|branch-context|info|' "$LOG_VIEW" 2>/dev/null |
    tail -1 | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", (i>5?"|":""), $i; print ""}' || true)
  if [ -n "$_branch_ctx" ]; then
    BASE_BRANCH=$(echo "$_branch_ctx" | sed -n 's/.*base=\([^;]*\).*/\1/p')
    INTEGRATION_BRANCH=$(echo "$_branch_ctx" | sed -n 's/.*integration=\([^;]*\).*/\1/p')
    BRANCH_SOURCE=$(echo "$_branch_ctx" | sed -n 's/.*source=\([^;]*\).*/\1/p')
    UAT_POLICY=$(echo "$_branch_ctx" | sed -n 's/.*uat-policy=\([^;]*\).*/\1/p')
    MERGE_POLICY=$(echo "$_branch_ctx" | sed -n 's/.*merge-policy=\([^;]*\).*/\1/p')
    # environment-branches: an older line has no env= and reads as empty.
    TICKET_ENV=$(echo "$_branch_ctx" | sed -n 's/.*;env=\([^;]*\).*/\1/p')
  fi
fi

# Autonomy is likewise independent of RESUME_STEP: the router writes
# META|autonomy in its preamble, before the first dispatch, so a fresh STEP_1 run
# already has it on the log and must report it rather than defaulting to manual.
# It is the effective mode (lib/autonomy.sh, the strictest line), read above:
# the router writes this value back to the ticket env file, so a later, looser
# line in the log must not reach it.
AUTONOMY="$_DR_MODE"

if [ "$RESUME_STEP" != "STEP_1" ] && [ "$RESUME_STEP" != "GATE_STILL_HELD" ] &&
  [ "$RESUME_STEP" != "REPOS_ROOT_UNRESOLVED" ]; then
  TICKET_DIR=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || true)

  if [ -n "$TICKET_DIR" ]; then
    COMPLEXITY=$(get_complexity "$TICKET_DIR" || true)
  fi

  if [ -s "$LOG_VIEW" ]; then
    # Actual log line is EXEC|create-artifact|done|{simple-fix|openspec} —
    # "exec" is not a step name ticket-appraise-exec ever writes.
    ARTIFACT_TYPE=$(grep '^[^|]*|EXEC|create-artifact|done|' "$LOG_VIEW" 2>/dev/null |
      tail -1 | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", (i>5?"|":""), $i; print ""}' || true)

    BRANCH=$(grep '^[^|]*|IMPLEMENT|checkout-branch|done|' "$LOG_VIEW" 2>/dev/null |
      tail -1 | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", (i>5?"|":""), $i; print ""}' || true)

    TICKET_TITLE=$(grep '^[^|]*|META|title|info|' "$LOG_VIEW" 2>/dev/null |
      tail -1 | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", (i>5?"|":""), $i; print ""}' | sed 's/^[^:]*: //' || true)

    # R6: count only terminal FAIL entries — a PASS naturally exits the retry
    # loop and should not inflate the 3-attempt exhaustion cap. Counting
    # both fail|done would ambiguously mix success and failure into the limit.
    # #573/#572: counted per attempt, not per fail line (the agent's own
    # terminal plus the router's spawn_agent_post line are one attempt),
    # synthetic zombie-detected:/operator-stopped: closes never count, and
    # META|verify-attempts-reset zeroes the count. One implementation in
    # lib/verify-checkpoint.sh, shared with verify-retry-decide.sh.
    if declare -f verify_attempt_count >/dev/null 2>&1; then
      VERIFY_ATTEMPTS=$(verify_attempt_count "$LOG_FILE" 2>/dev/null || true)
    else
      # verify-checkpoint.sh missing: never fail open to 0 (the cap would
      # never trip) — fall back to the old per-line count, which over-counts.
      echo "detect-resume: verify-checkpoint.sh not found; VERIFY_ATTEMPTS uses the per-line fallback" >&2
      VERIFY_ATTEMPTS=$(grep -Ec '^[^|]*\|VERIFY\|verify\|fail\|' "$LOG_VIEW" 2>/dev/null || true)
    fi
    [[ "$VERIFY_ATTEMPTS" =~ ^[0-9]+$ ]] || VERIFY_ATTEMPTS=0

    # WARN is the canonical verdict token spawn_agent_post prepends for a
    # gaps-found PR-review verdict (see pipeline-log-format.md#verdict-tokens).
    # Matching the token avoids the byte-exact warning-emoji coupling this
    # replaced (variation-selector bytes made the old prose match brittle).
    ITERATION=$(_dr_counted_grep -c '^[^|]*|PR-REVIEW|pr-review|done|WARN' 2>/dev/null || true)
    ITERATION=${ITERATION:-0}
    PR_FEEDBACK_CYCLE=$(_dr_counted_grep -c '^[^|]*|PR-REVIEW|pr-reconcile|done|cycle#' 2>/dev/null || true)
    PR_FEEDBACK_CYCLE=${PR_FEEDBACK_CYCLE:-0}

    # R8: distinguish crash-resume-after-verify-fail from a fresh verify dispatch.
    # If the last terminal VERIFY event is a fail with no later IMPLEMENT|implement|done
    # line, the pipeline crashed before re-implementing — resuming straight into verify
    # would re-run against the same broken code. VERIFY_LAST tells STEP_4_5 to dispatch
    # re-implement first instead.
    # A synthetic zombie-detected:/operator-stopped: close this script
    # recorded in the control file is not a verdict (#572): skip it, so an
    # interrupted VERIFY resumes VERIFY instead of asking for a re-implement
    # of code no verdict ever judged. One that only an agent wrote counts.
    if declare -f verify_last_verdict_line >/dev/null 2>&1; then
      _verify_last_ln=$(verify_last_verdict_line "$LOG_FILE" 2>/dev/null || true)
    else
      _verify_last_ln=$(grep -nE '^[^|]*\|VERIFY\|verify\|(done|fail)\|' "$LOG_VIEW" 2>/dev/null | tail -1 | cut -d: -f1 || true)
    fi
    if [ -n "$_verify_last_ln" ]; then
      _verify_last_content=$(sed -n "${_verify_last_ln}p" "$LOG_VIEW")
      # An environment block (#865: a verify-env-up.sh gate-stop such as
      # VERIFY_WORKTREE_FAILED in that attempt) judged no code, so it owes no
      # re-implement: VERIFY_LAST stays clear and the resume runs VERIFY.
      _verify_env_block=""
      if declare -f verify_latest_env_block >/dev/null 2>&1; then
        _verify_env_block=$(verify_latest_env_block "$LOG_FILE" 2>/dev/null || true)
      fi
      # A held attempt (#1006: a VERIFY BLOCK with its hold record) judged no
      # code defect either: once a person released it, the resume runs VERIFY.
      if [ -z "$_verify_env_block" ] && declare -f verify_latest_hold >/dev/null 2>&1; then
        _verify_env_block=$(verify_latest_hold "$LOG_FILE" 2>/dev/null || true)
      fi
      if [ -n "$_verify_env_block" ]; then
        :
      elif grep -q '|VERIFY|verify|fail|' <<<"$_verify_last_content"; then
        _implement_after=$(awk -F'|' -v n="$_verify_last_ln" 'NR>n && $2=="IMPLEMENT" && $3=="implement" && $4=="done"{f=1; exit} END{print f+0}' "$LOG_VIEW")
        [ "$_implement_after" = "0" ] && VERIFY_LAST="fail"
      elif grep -q '|VERIFY|verify|done|PASS' <<<"$_verify_last_content"; then
        VERIFY_LAST="pass"
      fi
    fi
  fi
fi

# ── Output ──────────────────────────────────────────────────────────────────
#
# DETECT_RESUME_RESULT block fields:
#   RESUME_STEP       — next step to execute (STEP_1 through STEP_6, STEP_*_*, GATE_*),
#                       or PR_REVIEW_EXHAUSTED: no step, the router stops
#   APPRAISE_FROM     — sub-step within APPRAISE phase (or empty)
#   REPRODUCE_FROM    — sub-step within REPRODUCE phase (or empty)
#   EXEC_FROM         — sub-step within EXEC phase (or empty)
#   IMPLEMENT_FROM    — sub-step within IMPLEMENT phase (or empty)
#   MAINTENANCE_FROM  — sub-step within MAINTENANCE phase (or empty)
#   DOCUMENT_FROM     — sub-step within document phase (or empty)
#   VERIFY_FROM       — sub-step within the CURRENT VERIFY attempt (or empty); never
#                       `checkpoint` (mapped to execute-steps → build-plan)
#   VERIFY_CHECKPOINT — last N of the unbroken run 1..N of `VERIFY|checkpoint|done|criterion-N-pass`
#                       in the current attempt (or empty) — ticket-verify skips criteria
#                       1..N in build-only/live-backend mode; browser mode re-verifies all
#   PR_REVIEW_FROM    — sub-step within PR-REVIEW phase (or empty)
#   PR_ITERATE_FROM   — sub-step within PR-ITERATE phase (or empty)
#   TICKET_DIR        — workspace directory for the ticket (or empty)
#   COMPLEXITY        — simple|complex (from notes.md)
#   AUTONOMY          — auto|semi-auto|manual (the strictest pipeline log META|autonomy line, lib/autonomy.sh; defaults to manual)
#   ARTIFACT_TYPE     — simple-fix|openspec (from EXEC phase completion line)
#   BRANCH            — git branch name (from IMPLEMENT checkout)
#   BASE_BRANCH       — base branch resolved by the preamble (from META|branch-context)
#   INTEGRATION_BRANCH — integration branch if epic-scoped (from META|branch-context; empty if none)
#   BRANCH_SOURCE     — flag|epic-directive|default (from META|branch-context; empty on legacy logs)
#   UAT_POLICY        — per-ticket|epic (from META|branch-context; 'per-ticket' on legacy logs
#                       that predate the field, so consumers never re-derive the default)
#   MERGE_POLICY      — manual|on-all-children-done|'' (from META|branch-context; empty on
#                       legacy logs and on tickets with no epic directive — empty means no
#                       epic opinion, NOT "auto", so it must not be defaulted to a non-empty
#                       value the way UAT_POLICY is)
#   TICKET_TITLE      — human-readable ticket title
#   VERIFY_ATTEMPTS   — count of terminal verify fail entries in pipeline log (PASS excluded)
#   VERIFY_LAST       — "fail" if the last terminal VERIFY event is a fail with no
#                       later IMPLEMENT done (crash-resume must re-implement before
#                       re-verifying); "pass" if PASS; empty otherwise, and empty
#                       for a fail whose attempt was an environment block (#865)
#   ITERATION         — count of PR review WARN-verdict (⚠️) entries in pipeline log
#   RECONCILE_CYCLE   — count of distinct gate reconcile cycle#N numbers
#   PR_FEEDBACK_CYCLE — count of pr-reconcile done entries (older logs; no step reads it)
#   PLAN_REVIEW       — off|review|revise|resolved|stopped (lib/plan-review.sh): the
#                       router's independent plan review. `review` → STEP_2_2;
#                       `revise` → STEP_2 with EXEC_FROM=create-artifact

cat <<EOF
DETECT_RESUME_RESULT
  RESUME_STEP:        ${RESUME_STEP}
  APPRAISE_FROM:      ${APPRAISE_FROM:-}
  REPRODUCE_FROM:     ${REPRODUCE_FROM:-}
  EXEC_FROM:          ${EXEC_FROM:-}
  IMPLEMENT_FROM:     ${IMPLEMENT_FROM:-}
  MAINTENANCE_FROM:   ${MAINTENANCE_FROM:-}
  DOCUMENT_FROM:      ${DOCUMENT_FROM:-}
  VERIFY_FROM:        ${VERIFY_FROM:-}
  VERIFY_CHECKPOINT:  ${VERIFY_CHECKPOINT:-}
  PR_REVIEW_FROM:     ${PR_REVIEW_FROM:-}
  PR_ITERATE_FROM:    ${PR_ITERATE_FROM:-}
  TICKET_DIR:         ${TICKET_DIR:-}
  COMPLEXITY:         ${COMPLEXITY:-}
  AUTONOMY:           ${AUTONOMY:-manual}
  ARTIFACT_TYPE:      ${ARTIFACT_TYPE:-}
  BRANCH:             ${BRANCH:-}
  BASE_BRANCH:        ${BASE_BRANCH:-}
  INTEGRATION_BRANCH: ${INTEGRATION_BRANCH:-}
  BRANCH_SOURCE:      ${BRANCH_SOURCE:-}
  UAT_POLICY:         ${UAT_POLICY:-per-ticket}
  MERGE_POLICY:       ${MERGE_POLICY:-}
  TICKET_TITLE:       ${TICKET_TITLE:-}
  VERIFY_ATTEMPTS:    ${VERIFY_ATTEMPTS}
  VERIFY_LAST:        ${VERIFY_LAST:-}
  ITERATION:          ${ITERATION}
  RECONCILE_CYCLE:    ${RECONCILE_CYCLE}
  PR_FEEDBACK_CYCLE:  ${PR_FEEDBACK_CYCLE}
  PLAN_REVIEW:        ${PLAN_REVIEW}
  TICKET_ENV:         ${TICKET_ENV:-}
END_DETECT_RESUME_RESULT
EOF
