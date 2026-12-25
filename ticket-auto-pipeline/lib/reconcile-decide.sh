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
#   reconcile-decide.sh --list <notes.md>
#       the open `[needs-human]` and `[agent-assumed]` lines of the section,
#       one per line (gate-reconcile-prep.sh shows them to the agent)
#
#   --comments   number of unprocessed comments (reconcile-comments.sh)
#   --new-input  how many of them are new input: a new requirement, a scope
#                change, a disagreement with the plan, or a question back.
#                Empty or omitted means all of them (the safe direction).
#
# Reads notes.md AFTER the amendment step: the open questions are the
# unstruck `[needs-human]` bullets of `## Open Questions`, in every shape the
# reapprove gate's counter reads (_rd_scan below; struck ones read
# `- ~~[needs-human] …~~` and do not match; a ticked `- [x]` box is answered
# too). New questions raised by the amendment are open bullets too, so they
# hold. Every open `[agent-assumed]` item in the file holds the same way
# (any bullet marker or indent), except in effective mode `auto`
# (agent-assumed-questions D4, slice B): there lib/assumed-question.sh's own
# item list decides, and only the items it reports `valid` do not hold.
# `auto` needs all of: --ticket-dir and --log-file, the log's effective mode
# `auto` (lib/autonomy.sh; with --mode also that value `auto`), the check
# exiting 0, no fence left open, and a report for every tagged line this
# script sees. Anything else: every tagged item is open.
#
# Output (KEY=value, always printed — callers eval it):
#   OPEN_QUESTIONS=<n>
#   RECONCILE_DECISION=hold | clean-recorded | clean
#     hold            post the amendment, re-claim, hold
#     clean-recorded  answers recorded: post the amendment comment (the
#                     record of them for the people on the ticket) WITHOUT
#                     re-claim, then pass
#     clean           nothing to record, pass
#   HOLD_REASON=unanswered_questions | unprocessed_comments | both joined by +
#               | reconcile_decide_error (bad or missing arguments; a notes
#                 file that is not given or not there is one)
#
# Exit: 0 decided, 2 usage (still prints a hold decision, never fails open).

# _rd_scan <list: 0|1> <notes.md> — the one reader of the open questions.
# A `[needs-human]` line of the section counts when either rule finds it:
#   - the reapprove gate's counter (get_open_needs_human_count,
#     notes-parse.sh): a `## Open Questions` heading in any case, with a
#     trailing colon or count; any bullet marker (`-`, `*`, `+`, `1.`, `1)`),
#     any indent, an optional `[ ]` box or bold lead; not inside a code fence;
#   - the exact `## Open Questions` heading and a `- [needs-human]` bullet,
#     fenced or not.
# So reconcile never counts fewer than the gate, which holds on the same
# notes right after it. list=0 prints the count line and the tagged
# `[agent-assumed]` lines (see below); list=1 prints the open lines of the
# section, both tags, as they stand.
_rd_scan() {
  awk -v list="$1" '
    { sub(/\r$/, "") }
    { isf = ($0 ~ /^[ ]*(```|~~~)/); if (isf) fence = !fence }
    /^## Open Questions[[:space:]]*$/ { fo = 1 }
    fo && /^## / && !/^## Open Questions[[:space:]]*$/ { fo = 0 }
    !isf && !fence && /^##[ \t]/ && !/^###/ {
      t = tolower($0); sub(/^##[ \t]+/, "", t); sub(/[ \t:]+$/, "", t)
      fn = (t ~ /^open questions([^a-z].*)?$/)
    }
    {
      low = tolower($0); tol = (fn && !isf && !fence)
      hum = (fo && $0 ~ /^- \[needs-human\]/) || (tol && low ~ /^[ \t]*([-*+]|[0-9]+[.)])[ \t]+(\[[ \t]\][ \t]+)?(\*\*[^*]*\*\*[ \t]*)?(\*\*)?\[needs-human\]/)
      asm = (low ~ /^[ \t]*([-*+]|[0-9]+[.)])[ \t]+(\[[ \t]\][ \t]+)?(\*\*[^*]*\*\*[ \t]*)?(\*\*)?\[agent-assumed\]/)
    }
    list && (hum || (asm && (tol || fo))) { print; next }
    list { next }
    hum { h++ }
    asm { items[++a] = $0 }
    END { if (!list) { print h + 0, fence + 0; for (i = 1; i <= a; i++) print items[i] } }
  ' "$2"
}

# --list <notes.md>: the open question lines of the section, for
# gate-reconcile-prep.sh. Exit 0; 2 when the file is not there.
if [ "${1:-}" = "--list" ]; then
  [ "$#" -eq 2 ] && [ -f "$2" ] && [ -r "$2" ] || exit 2
  _rd_scan 1 "$2"
  exit 0
fi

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
# No notes file: the open questions are not known, and that is never 0.
[ -n "$notes" ] || _rd_error "--notes is missing"
[ -f "$notes" ] || _rd_error "--notes '${notes}' is not a file"

open=0
if [ -n "$notes" ] && [ -f "$notes" ]; then
  # First line: the [needs-human] count of the section (_rd_scan) and 1 when
  # a code fence (``` or ~~~) anywhere in the file is not closed. Then every line
  # anywhere in the file (any section, fenced or not) that carries an open
  # `[agent-assumed]` tag in the counter's shape: any bullet marker (`-`,
  # `*`, `+`, `1.`, `1)`), any indent, an optional `[ ]` box or bold lead.
  # Struck and ticked items do not match: they are answered. Only this list
  # is ever compared with the checker; it is never parsed for an answer.
  _rd_counts=$(_rd_scan 0 "$notes") || _rd_counts="1 1"
  read -r _rd_human _rd_fence <<<"${_rd_counts%%$'\n'*}"
  _rd_items=""
  [[ "$_rd_counts" != *$'\n'* ]] || _rd_items="${_rd_counts#*$'\n'}"
  [[ "${_rd_human:-}" =~ ^[0-9]+$ ]] || _rd_human=1
  [ "${_rd_fence:-1}" = 0 ] || _rd_fence=1
  # The strict count: every tagged line of the scan above.
  _rd_assumed=0
  [ -z "$_rd_items" ] || _rd_assumed=$(grep -c '' <<<"$_rd_items")
  # Auto mode (agent-assumed-questions D4): the checker's own item list is
  # the only source. Run whenever the ticket dir and log are given, even
  # with no tagged line here. Every item it reports that is not `valid`
  # (demoted for any reason, any other status) is open; valid items are
  # not. The strict count stands when the checker fails, a fence is left
  # open, or a tagged line of the scan above has no report of its own key
  # (the 12 hex of the line's sha256; each report used once).
  _rd_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  _rd_eff=""
  if [ -n "$td" ] && [ -n "$log" ] && { [ "$mode_set" = 0 ] || [ "$mode" = auto ]; } &&
    [ -f "$_rd_dir/autonomy.sh" ] && [ -f "$_rd_dir/assumed-question.sh" ]; then
    _rd_eff=$(bash -c 'source "$1" >/dev/null 2>&1 && autonomy_effective "$2"' _ "$_rd_dir/autonomy.sh" "$log" 2>/dev/null) || _rd_eff=""
  fi
  if [ "$_rd_eff" = auto ] && [ "$_rd_fence" = 0 ] &&
    _rd_out=$(bash "$_rd_dir/assumed-question.sh" check "$td" --log-file "$log" 2>/dev/null); then
    declare -A _rd_reported=()
    _rd_open=0 _rd_bad=0
    while IFS='|' read -r _rd_tag _rd_key _rd_state _; do
      [ "$_rd_tag" = ASSUMED ] || continue
      if ! [[ "$_rd_key" =~ ^[0-9a-f]{12}$ ]]; then
        _rd_bad=1
        continue
      fi
      _rd_reported[$_rd_key]=$((${_rd_reported[$_rd_key]:-0} + 1))
      [ "$_rd_state" = valid ] || _rd_open=$((_rd_open + 1))
    done <<<"$_rd_out"
    if [ -n "$_rd_items" ]; then
      while IFS= read -r _rd_line; do
        _rd_key=$(printf '%s' "$_rd_line" | sha256sum | cut -c1-12)
        if [ "${_rd_reported[$_rd_key]:-0}" -gt 0 ]; then
          _rd_reported[$_rd_key]=$((${_rd_reported[$_rd_key]} - 1))
        else
          _rd_bad=1
        fi
      done <<<"$_rd_items"
    fi
    if [ "$_rd_bad" = 0 ]; then
      _rd_assumed="$_rd_open"
    elif [ "$_rd_open" -gt "$_rd_assumed" ]; then
      _rd_assumed="$_rd_open"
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
