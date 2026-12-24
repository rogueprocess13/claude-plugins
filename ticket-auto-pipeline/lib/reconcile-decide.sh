#!/usr/bin/env bash
# reconcile-decide.sh — the gate-reconcile hold decision (GitHub #599).
#
# ticket-gate-reconcile used to hold on any unprocessed comment. The pipeline
# and the operator post as the same tracker account, so the operator's own
# answer to an open question counted as "unreviewed change" and cost one more
# /ticket-approve round with nothing left to review. The agent still judges
# each comment (answer-only vs new-input) and strikes answered questions in
# notes.md. This script makes the decision from those results.
#
# Usage:
#   reconcile-decide.sh --notes <notes.md> --comments <N> [--new-input <N>]
#                       [--ticket-dir <dir> --log-file <log> [--mode <mode>]]
#
#   --comments   number of unprocessed comments (reconcile-comments.sh)
#   --new-input  how many of them are new input: a new requirement, a scope
#                change, a disagreement with the plan, or a question back.
#                Empty or omitted means all of them (the safe direction).
#
# Reads notes.md AFTER the amendment step: the open questions are the
# unstruck `- [needs-human]` bullets of `## Open Questions` (struck ones read
# `- ~~[needs-human] …~~` and do not match; a ticked `- [x]` box is answered
# too). New questions raised by the amendment are open bullets too, so they
# hold. An unstruck `- [agent-assumed]` bullet holds the same way, except in
# effective mode `auto` (agent-assumed-questions D4, slice B): there only the
# items lib/assumed-question.sh demotes hold, and the valid ones do not.
# `auto` needs all of: --ticket-dir and --log-file, the log's effective mode
# `auto` (lib/autonomy.sh; with --mode also that value `auto`), and the
# check exiting 0 with counts that add up. Anything else: every unstruck
# `[agent-assumed]` bullet is open.
#
# Output (KEY=value, always printed — callers eval it):
#   OPEN_QUESTIONS=<n>
#   RECONCILE_DECISION=hold | clean-recorded | clean
#     hold            post the amendment, re-claim, hold
#     clean-recorded  answers recorded: post the amendment comment (moves the
#                     reconcile boundary past them) WITHOUT re-claim, then pass
#     clean           nothing to record, pass
#   HOLD_REASON=unanswered_questions | unprocessed_comments | both joined by +
#               | reconcile_decide_error (bad or missing arguments)
#
# Exit: 0 decided, 2 usage (still prints a hold decision, never fails open).

_rd_error() {
  echo "reconcile-decide: $1 — holding (usage: --notes <notes.md> --comments <N> [--new-input <N>] [--ticket-dir <dir>] [--log-file <log>] [--mode <mode>])" >&2
  echo "OPEN_QUESTIONS=0"
  echo "RECONCILE_DECISION=hold"
  echo "HOLD_REASON=reconcile_decide_error"
  exit 2
}

notes="" comments="" new_input="" td="" log="" mode="" mode_set=0
while [ "$#" -gt 0 ]; do
  case "$1" in
  --notes | --comments | --new-input | --ticket-dir | --log-file | --mode)
    [ "$#" -ge 2 ] || _rd_error "$1 needs a value"
    case "$1" in
    --notes) notes="$2" ;;
    --comments) comments="$2" ;;
    --new-input) new_input="$2" ;;
    --ticket-dir) td="${2%/}" ;;
    --log-file) log="$2" ;;
    --mode) mode="$2" mode_set=1 ;;
    esac
    shift 2
    ;;
  *) _rd_error "unknown argument $1" ;;
  esac
done

case "$comments" in '' | *[!0-9]*) _rd_error "--comments must be a count, got '${comments}'" ;; esac
[ -n "$new_input" ] || new_input="$comments"
case "$new_input" in *[!0-9]*) _rd_error "--new-input must be a count, got '${new_input}'" ;; esac
# A new-input count above the total means the total is wrong, not the
# new-input count: raise the total (never lower the new-input count).
[ "$new_input" -le "$comments" ] || comments="$new_input"

open=0
if [ -n "$notes" ] && [ -f "$notes" ]; then
  # The third number: 1 when a code fence (``` or ~~~) anywhere in the
  # file is not closed. The checker skips fenced lines, so its view of the
  # section is then not this one: no auto-mode subtraction below.
  _rd_counts=$(awk '
    /^[ ]*(```|~~~)/ { fence = !fence }
    /^## Open Questions[[:space:]]*$/ { f = 1; next }
    f && /^## / { f = 0 }
    f && /^- \[needs-human\]/ { h++ }
    f && /^- \[agent-assumed\]/ { a++ }
    END { print h + 0, a + 0, fence + 0 }
  ' "$notes")
  read -r _rd_human _rd_assumed _rd_fence <<<"$_rd_counts"
  [[ "${_rd_human:-}" =~ ^[0-9]+$ ]] || _rd_human=1
  [[ "${_rd_assumed:-}" =~ ^[0-9]+$ ]] || _rd_assumed=1
  [ "${_rd_fence:-1}" = 0 ] || _rd_fence=1
  # Auto mode: only the demoted [agent-assumed] items are open.
  _rd_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  _rd_eff=""
  if [ "$_rd_assumed" -gt 0 ] && [ "$_rd_fence" = 0 ] && [ -n "$td" ] && [ -n "$log" ] &&
    { [ "$mode_set" = 0 ] || [ "$mode" = auto ]; } &&
    [ -f "$_rd_dir/autonomy.sh" ] && [ -f "$_rd_dir/assumed-question.sh" ]; then
    _rd_eff=$(bash -c 'source "$1" >/dev/null 2>&1 && autonomy_effective "$2"' _ "$_rd_dir/autonomy.sh" "$log" 2>/dev/null) || _rd_eff=""
  fi
  if [ "$_rd_eff" = auto ] && _rd_out=$(bash "$_rd_dir/assumed-question.sh" check "$td" --log-file "$log" 2>/dev/null); then
    _rd_t=$(sed -n 's/^ASSUMED_TAGGED=//p' <<<"$_rd_out" | tail -1)
    _rd_v=$(sed -n 's/^ASSUMED_VALID=//p' <<<"$_rd_out" | tail -1)
    _rd_d=$(sed -n 's/^ASSUMED_DEMOTED=//p' <<<"$_rd_out" | tail -1)
    # Only items the checker proved valid come off, and only when it saw at
    # least every item this script counted (two readers of one section: a
    # line only this one counts stays open). Then the checker's demoted
    # count is never below this script's count less the valid ones.
    if [[ "$_rd_t" =~ ^[0-9]+$ && "$_rd_v" =~ ^[0-9]+$ && "$_rd_d" =~ ^[0-9]+$ ]] &&
      [ "$((_rd_t - _rd_v))" -eq "$_rd_d" ] && [ "$_rd_t" -ge "$_rd_assumed" ] &&
      [ "$_rd_v" -le "$_rd_assumed" ]; then
      _rd_assumed="$_rd_d"
    fi
  fi
  open=$((_rd_human + _rd_assumed))
fi

reason=""
[ "$open" -gt 0 ] && reason="unanswered_questions"
if [ "$new_input" -gt 0 ]; then
  reason="${reason:+$reason+}unprocessed_comments"
fi

if [ -n "$reason" ]; then
  decision=hold
elif [ "$comments" -gt 0 ]; then
  decision=clean-recorded
else
  decision=clean
fi

echo "OPEN_QUESTIONS=$open"
echo "RECONCILE_DECISION=$decision"
echo "HOLD_REASON=$reason"
exit 0
