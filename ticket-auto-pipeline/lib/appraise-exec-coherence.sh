#!/usr/bin/env bash
# appraise-exec-coherence.sh — ticket-appraise-exec Step 3.4, the
# complexity-coherence gate (skill-deterministic-extraction 5).
#
# Usage (from the tickets repo root, the skill's CWD):
#   appraise-exec-coherence.sh <TICKET-ID> <TICKET_DIR>
#
# Checks that the complexity declared in notes.md (get_complexity) matches the
# artifact on disk:
#   - several openspec change dirs match the ticket  → mismatch
#   - no **Score:** under ## Complexity              → mismatch
#   - a Score that is not simple or complex          → mismatch
#   - simple and no simple-fix.md                    → mismatch
#   - complex and no openspec change dir / tasks.md  → mismatch
# A mismatch writes
#   META|gate-stop|fail|COMPLEXITY_ARTIFACT_MISMATCH — declared=<c> artifact=<a>
# through plog.sh, where <a> is simple-fix, openspec, ambiguous or none (the
# artifact actually found). It commits nothing (GitHub #912): the EXEC agent
# runs it and may not commit, so the plan's commit is the router's
# (lib/plan-commit.sh, run before the entry gate).
#
# The coherence-check heartbeat (hb-wrap.sh gate) is written here too.
#
# Prints COMPLEXITY=, ARTIFACT= and CHANGE_DIR=.
# Exit codes:
#   0  coherent (simple or complex)
#   1  mismatch: the gate-stop line is written; the skill stops non-zero
#   2  usage
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).

_AEC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

aec_main() {
  local tid="${1:-}" td="${2:-}"
  if [ -z "$tid" ] || [ -z "$td" ] || [ $# -ne 2 ]; then
    echo "usage: appraise-exec-coherence.sh <TICKET-ID> <TICKET_DIR>" >&2
    return 2
  fi

  local complexity simple_fix change_dir change_rc=0 tasks artifact reason=""
  complexity=$(bash -c 'source "$1/notes-parse.sh"; get_complexity "$2"' _ "$_AEC_DIR" "$td" 2>/dev/null) || complexity=""
  if [ -f "$td/simple-fix.md" ]; then simple_fix="$td/simple-fix.md"; else simple_fix=""; fi
  change_dir=$(bash "$_AEC_DIR/ticket-dir.sh" change-dir "$tid" . 2>/dev/null) || change_rc=$?
  [ "$change_rc" -eq 0 ] || change_dir=""
  tasks="${change_dir}tasks.md"

  if [ -n "$simple_fix" ]; then
    artifact="simple-fix"
  elif [ "$change_rc" -eq 2 ]; then
    artifact="ambiguous"
  elif [ -n "$change_dir" ]; then
    artifact="openspec"
  else
    artifact="none"
  fi

  if [ "$change_rc" -eq 2 ]; then
    reason="several openspec change dirs match $tid"
  elif [ -z "$complexity" ]; then
    reason="notes.md missing **Score:** under ## Complexity"
  elif [ "$complexity" != simple ] && [ "$complexity" != complex ]; then
    complexity="${complexity//$'\n'/ }"
    reason="**Score:** under ## Complexity is neither simple nor complex"
  elif [ "$complexity" = simple ] && [ -z "$simple_fix" ] && [ -n "$change_dir" ]; then
    reason="declared simple but found openspec artifact (not simple-fix.md)"
  elif [ "$complexity" = simple ] && [ -z "$simple_fix" ]; then
    reason="declared simple but no simple-fix.md found"
  elif [ "$complexity" = complex ] && { [ -z "$change_dir" ] || [ ! -f "$tasks" ]; }; then
    reason="declared complex but no openspec tasks.md found"
  fi

  echo "COMPLEXITY=$complexity"
  echo "ARTIFACT=$artifact"
  echo "CHANGE_DIR=$change_dir"

  local hb_art="$artifact"
  [ "$complexity" = complex ] && [ -z "$reason" ] && hb_art="openspec"
  [ "$complexity" = simple ] && [ -z "$reason" ] && hb_art="simple-fix"

  if [ -n "$reason" ]; then
    echo "COHERENCE=mismatch ($reason)"
    bash "$_AEC_DIR/plog.sh" META gate-stop fail "COMPLEXITY_ARTIFACT_MISMATCH — declared=$complexity artifact=$artifact" || true
    bash "$_AEC_DIR/hb-wrap.sh" gate "coherence-check" "fail" "complexity-artifact mismatch" \
      "{\"declared\":\"$complexity\",\"artifact\":\"$artifact\"}" 2>/dev/null || true
    return 1
  fi

  bash "$_AEC_DIR/hb-wrap.sh" gate "coherence-check" "ok" "complexity-artifact match" \
    "{\"declared\":\"$complexity\",\"artifact\":\"$hb_art\"}" 2>/dev/null || true
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  aec_main "$@"
  exit $?
fi
