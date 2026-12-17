#!/usr/bin/env bash
# outcome-label-check.sh — post-implement guard that verifies the
# Smooth/Rough/Hard outcome classification is recorded in the ticket's
# local manifest, writing it if missing.
#
# tracker-flow-projection-cutover: the outcome was never a real Linear
# label read (D10/the projection table names only needs-info/needs-adr/
# rejected/reviewed) — flow.sh's implement-outcome trigger has always had
# a null destination and, after the {outcome} placeholder strip, no label
# delta at all. This file's own live re-fetch of the "outcome label" was
# therefore a self-check on its own write, never on a real tracker
# mutation; it now reads/writes the manifest directly and no longer
# touches the tracker at all.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"
source "$LIB_DIR/heartbeat.sh"
# manifest-write.sh (which sources manifest-read.sh) is the only external
# dependency now — no tracker client, no flow.sh resolution. Guarded — a
# fresh install syncs lib/*.sh together, but this file is also copied
# standalone in some test fixtures.
if [ -f "$LIB_DIR/manifest-write.sh" ]; then
  source "$LIB_DIR/manifest-write.sh"
elif [ -f "$SCRIPT_DIR/manifest-write.sh" ]; then
  source "$SCRIPT_DIR/manifest-write.sh"
fi

usage() {
  echo "Usage: $0 <TICKET-ID> <LOG-FILE>" >&2
  exit 1
}

# ── Core logic ─────────────────────────────────────────────────────────────────

OUTCOME_LABELS="Smooth Rough Hard"

# Extract OUTCOME from pipeline log IMPLEMENT|implement-outcome| line.
# This is written by the implement agent after flow.sh applies the label.
# Tightened from IMPLEMENT|implement|done| to avoid matching prose lines
# like "2 files changed" that share the same phase/step prefix but are not
# the outcome declaration.
_get_outcome_from_log() {
  local outcome log_view
  wz_view "$LOG_FILE" || return 0
  log_view="$_WZ_PATH"
  outcome=$(grep '^[^|]*|IMPLEMENT|implement-outcome|info|' "$log_view" 2>/dev/null | tail -1 | cut -d'|' -f5- || true)
  # Some write paths copy the `--data outcome=Hard` flag syntax into the
  # log line (issue #393). Accept an optional `outcome=` prefix.
  outcome="${outcome#outcome=}"

  # Fallback: agents sometimes report the outcome only inside an
  # IMPLEMENT|implement|done| line and never invoke the flow.sh
  # implement-outcome trigger that writes the dedicated entry above
  # (WIL-78, 2026-09-10 — required a live router repair). That line is the
  # implement agent's own prose, so it may only WITHHOLD a merge, never
  # unlock one (seam audit Track 0.1): the worst of Rough/Hard it names is
  # recovered, and Smooth never is. "not Hard, Smooth" reads Hard; prose that
  # names only Smooth leaves the outcome unrecorded, and auto-merge.sh
  # skips an unrecorded outcome.
  if [ -z "$outcome" ]; then
    local tokens
    tokens=$(grep '^[^|]*|IMPLEMENT|implement|done|' "$log_view" 2>/dev/null |
      cut -d'|' -f5- | grep -oE '\b(Smooth|Rough|Hard)\b' || true)
    if grep -qx 'Hard' <<<"$tokens"; then
      outcome="Hard"
    elif grep -qx 'Rough' <<<"$tokens"; then
      outcome="Rough"
    fi
    if [ -n "$outcome" ]; then
      echo "outcome-label-check: recovered '$outcome' from IMPLEMENT|implement|done| (dedicated line absent; prose may only withhold a merge)" >&2
    elif [ -n "$tokens" ]; then
      echo "outcome-label-check: IMPLEMENT|implement|done| prose names only Smooth — a self-grade never unlocks auto-merge; outcome left unrecorded" >&2
    fi
  fi

  echo "$outcome"
}

# ── Review-round floor (GitHub #827) ───────────────────────────────────────────

# _outcome_attempt_window
# Prints the lines of the current attempt at this ticket: the current run
# (#821's `META|run-id` boundary, as exit-path.sh's `_exitpath_run_window`
# draws it) widened back over every earlier run that ended without
# completing. A gate hold or a stop closes its run with
# `META|outcome|info|held: …`/`stopped: …` and the resumed run gets a new
# run-id, but it is the same attempt: in the #827 case the failed PR review
# and the pr-iterate round sat in the held run, the re-implement in the next.
# So the window starts at the first `META|run-id` after the last
# `META|outcome|info|completed:` line; with no completed run it is the whole
# log (also the pre-run-identity case). rc 1: the log was refused.
_outcome_attempt_window() {
  wz_view "$LOG_FILE" || return 1
  [ -f "$LOG_FILE" ] || return 0
  awk '
    { line[NR] = $0 }
    index($0, "|META|outcome|info|completed:") { done_at = NR }
    END {
      start = 1
      if (done_at) {
        start = NR + 1
        for (i = done_at + 1; i <= NR; i++)
          if (index(line[i], "|META|run-id|info|")) { start = i; break }
      }
      for (i = start; i <= NR; i++) print line[i]
    }
  ' "$_WZ_PATH" 2>/dev/null || true
}

# _review_iterate_rounds
# Counts the attempt window's fix rounds: a pr-iterate line (start or done)
# that follows a PR review whose verdict was not a pass (`done|WARN`,
# `done|BLOCK`, or `fail`). A passing review clears a pending verdict, and a
# round counts once however many pr-iterate lines it wrote.
_review_iterate_rounds() {
  _outcome_attempt_window | awk -F'|' '
    $2 == "PR-REVIEW" && $3 == "pr-review" {
      if ($4 == "fail" || ($4 == "done" && $5 ~ /^(WARN|BLOCK)/)) bad = 1
      else if ($4 == "done") bad = 0
      next
    }
    $2 == "PR-REVIEW" && $3 == "pr-iterate" && ($4 == "start" || $4 == "done") {
      if (bad) { rounds++; bad = 0 }
    }
    END { print rounds + 0 }
  '
}

# _apply_review_floor <outcome>
# The outcome is the whole attempt's, not the last implement round's self-
# grade (#827). One PR-review fix round, or a plan amended and re-approved
# (`GATE|reapprove|done|`), makes it at least Rough; two or more fix rounds
# make it Hard. The floor only raises an outcome, never lowers one.
_apply_review_floor() {
  local outcome="$1" rounds floor=""
  # Refused (two-user deployment): how many fix rounds there were is not
  # known. The strictest outcome, so that nothing is merged on a guess.
  if ! wz_view "$LOG_FILE"; then
    echo "outcome-label-check: the pipeline log was refused; recorded as Hard" >&2
    echo "Hard"
    return 0
  fi
  rounds=$(_review_iterate_rounds)
  [[ "$rounds" =~ ^[0-9]+$ ]] || rounds=0
  if [ "$rounds" -ge 2 ]; then
    floor="Hard"
  elif [ "$rounds" -ge 1 ] || grep -q '^[^|]*|GATE|reapprove|done|' <<<"$(_outcome_attempt_window)"; then
    floor="Rough"
  fi
  case "$floor:$outcome" in
  Hard:Smooth | Hard:Rough | Rough:Smooth)
    echo "outcome-label-check: implement round said '$outcome'; $rounds PR-review fix round(s) in this attempt make it '$floor' (#827)" >&2
    outcome="$floor"
    ;;
  esac
  echo "$outcome"
}

# _manifest_has_outcome_label — true when the manifest already carries an
# outcome_label value. No tracker read: the manifest is the only place
# this value has ever been written.
_manifest_has_outcome_label() {
  declare -f get_ticket_manifest_field >/dev/null 2>&1 || return 1
  local current
  current=$(get_ticket_manifest_field "$TICKET_ID" outcome_label 2>/dev/null)
  [ -n "$current" ]
}

_outcome_label_check() {
  local outcome

  # Read outcome from pipeline log
  outcome=$(_get_outcome_from_log)
  if [ -z "$outcome" ]; then
    echo "No IMPLEMENT|implement-outcome|info| line found in pipeline log" >&2
    return 1
  fi

  # Validate outcome is one of Smooth/Rough/Hard
  local valid=false
  for ol in $OUTCOME_LABELS; do
    [ "$outcome" = "$ol" ] && valid=true
  done
  if [ "$valid" != "true" ]; then
    echo "Unknown outcome: $outcome (expected Smooth, Rough, or Hard)" >&2
    return 1
  fi

  outcome=$(_apply_review_floor "$outcome")

  # If this outcome is already recorded, exit clean. A different recorded
  # value (an earlier implement round's) is overwritten below: a later
  # round's outcome must reach the manifest, not only the log (#827).
  if _manifest_has_outcome_label &&
    [ "$(get_ticket_manifest_field "$TICKET_ID" outcome_label 2>/dev/null)" = "$outcome" ]; then
    hb_gate "outcome-check" "ok" "outcome label already present" "{\"outcome\":\"$outcome\"}"
    _plog "$LOG_FILE" "META" "outcome-label" "info" "$outcome"
    return 0
  fi

  _mirror_outcome_to_manifest "$outcome"

  hb_gate "outcome-check" "ok" "outcome label applied" "{\"outcome\":\"$outcome\"}"
  # Authoritative source for auto-merge eligibility (ticket-auto/SKILL.md
  # Auto-merge logic) — the manifest's outcome_label, not the implement
  # terminal line.
  _plog "$LOG_FILE" "META" "outcome-label" "info" "$outcome"
  return 0
}

# _mirror_outcome_to_manifest <outcome>
# tracker-local-facts-read-migration (task 5.11/1.7), now the write of
# record (tracker-flow-projection-cutover task 8.5) — records the
# confirmed Smooth/Rough/Hard classification into the ticket's local
# manifest. A missing manifest (a ticket predating manifest addressability)
# is a silent no-op, never a failure of the outcome-label check itself.
_mirror_outcome_to_manifest() {
  local outcome="$1"
  declare -f write_ticket_outcome_label >/dev/null 2>&1 || return 0
  write_ticket_outcome_label "$TICKET_ID" "$outcome" 2>/dev/null || true
}

# ── Dispatch (only when executed directly) ─────────────────────────────────────

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  TICKET_ID="${1:-}"
  LOG_FILE="${2:-}"

  [ -z "$TICKET_ID" ] && usage
  [ -z "$LOG_FILE" ] && usage

  hb_init
  _outcome_label_check
fi
