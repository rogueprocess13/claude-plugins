#!/usr/bin/env bash
# hold-question.sh — what a person is being asked at an approval hold
# (one-approval-action D9), as fixed sentences.
#
# A hold announcement (fleetd's tracker comment, the Slack message, the
# router's gate-held text) used to say "held: complex ticket" and nothing
# else. This script adds why the ticket is complex and whether the approval
# also acknowledges a recorded Regression Risk.
#
# Its output goes to the tracker and to Slack, so it is built by allow-list,
# never by cleaning text: fixed sentences, axis names from the fixed list
# below, and integers. No word from notes.md, the pipeline log or the
# manifest is ever printed. An axis name that is not in the list is dropped
# and counted ("and 1 other"), never shown.
#
# Read-only. It reads the pipeline log and the ticket manifest and writes
# nothing: no log line, no event, no manifest (a missing manifest stays
# missing). It never decides a hold; gate-check.sh does.
#
# Sourced:
#   hold_question_reason <reason>     the sentence for an approval-type hold
#                                     reason; the generic sentence for any other
#   hold_question_axes <log-file>     "Complex because of: …" from the FIRST
#                                     META|complexity-axes line, or nothing
#   hold_question_risk <TID> [<log-file>]
#                                     the acknowledgement sentence when a
#                                     recorded risk has no human
#                                     acknowledgement and every such version
#                                     is stored as plain text, else nothing.
#                                     Nothing either when <log-file> is given
#                                     and its effective mode
#                                     (lib/autonomy.sh) is `auto`: there a
#                                     risk is recorded and never gated, so no
#                                     acknowledgement is asked for or promised
#                                     (auto-mode-no-complexity-hold D5). No
#                                     log, or a mode that cannot be read,
#                                     keeps the sentence.
#   hold_question_log_reason <log>    the hold reason of the last
#                                     GATE|gate|fail|held: line, when it is an
#                                     approval-type entry hold or the
#                                     no-browser hold
#                                     (verify-browser-forbidden); else nothing
#   hold_question_text <TID> <reason> <log-file>
#   hold_question_router <TID> <log-file>
# All return 0 and print at most one line.
#
# CLI:
#   hold-question.sh reason <reason>
#   hold-question.sh text <TID> <reason|auto> <log-file>
#     The question for fleetd and Slack, without the reason sentence (the
#     caller has it): the axes sentence for `complex-ticket`, the risk
#     sentence for an entry-gate reason (complex-ticket, manual-mode,
#     default-fallback, plan-changed-since-approval, open-human-questions)
#     unless the log's effective mode is `auto`, nothing for any other
#     reason. `auto` takes the reason from the log (hold_question_log_reason).
#   hold-question.sh router <TID> <log-file>
#     The router's whole gate-held text: "Gate held for <TID>.", the reason
#     sentence and the question when the log names an approval-type entry
#     hold, then the one command.
# Exit codes: 0 (also when there is nothing to say), 2 usage or a ticket id
# that is not one.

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
    wz_managed() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_HQ_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The complexity sweep's axes: the names lib/complexity-score.sh `write`
# accepts (multi-service, cross-layer, reversibility, prior-rejection) and
# the one its `blast` step adds (blast-radius). A qualifier
# ("reversibility:3 (auth-modify)", kept as `detail` by get_complexity_axes)
# can be free text and is never printed. test-hold-question.sh holds this
# list equal to what complexity-score.sh writes.
HOLD_QUESTION_AXES="multi-service cross-layer reversibility prior-rejection blast-radius"

# The entry gate's approval-type hold reasons (gate-check.sh _gate_emit_held).
_HQ_ENTRY_REASONS="complex-ticket manual-mode default-fallback plan-changed-since-approval open-human-questions"

_HQ_ID_RE='^[A-Za-z0-9][-A-Za-z0-9]*$'

# Same sentences as fleetd's gate_hold.GATE_HOLD_REASON_TEXT (held equal by
# fleetd/tests/test_gate_hold.py).
hold_question_reason() {
  case "${1:-}" in
  complex-ticket) echo "This is a complex ticket, so a person must approve the plan before implementation starts." ;;
  manual-mode) echo "The pipeline runs in manual mode, so every ticket waits for a person's approval." ;;
  default-fallback) echo "The gate could not approve this ticket automatically, so it waits for a person's approval." ;;
  plan-changed-since-approval) echo "The plan changed after it was approved, so a person must approve the current plan." ;;
  reapprove-needs-human) echo "The plan was amended after review, and only an automatic approval covers it. A person must approve the amended plan." ;;
  reapprove-plan-changed) echo "The plan changed after a person approved it, so a person must approve the current plan." ;;
  open-human-questions) echo "The plan has a question that only a person can answer, so the ticket waits for a person's approval." ;;
  # The no-browser switch (VERIFY_NO_BROWSER=true, lib/verify-mode.sh): not an
  # approval. The same sentence as verify_no_browser_reason there.
  verify-browser-forbidden) echo "This ticket is checked in a browser, and this host forbids the browser (VERIFY_NO_BROWSER=true). Run the ticket on a host with a browser, or state another verify mode: put the line Verify mode: api-only (or build-only, diff-only, live-backend) at the top of the ticket's plan (simple-fix.md, or notes.md for an openspec ticket). A ticket that states no mode and that nothing places counts as browser." ;;
  *) echo "The ticket is waiting for a person's approval." ;;
  esac
  return 0
}

hold_question_axes() {
  local log="${1:-}" json out
  [ -n "$log" ] && wz_view "$log" && [ -f "$log" ] && [ -r "$log" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  json=$(grep -a -m1 '^[^|]*|META|complexity-axes|info|' "$_WZ_PATH" 2>/dev/null | cut -d'|' -f5-) || json=""
  [ -n "$json" ] || return 0
  out=$(jq -r --arg allow "$HOLD_QUESTION_AXES" '
    ($allow | split(" ")) as $names
    | if type != "object" or .class != "complex" or (.axes | type) != "array" then empty
      elif (.axes | length) == 0 then
        (if .source == "planner-strategy" then "Complex by planner strategy; no risk axis fired." else empty end)
      else
        # An axis with weight 0 is recorded, not scored: it did not fire.
        [.axes[] | select((type == "object" and .weight == 0) | not)] as $fired
        | (reduce $fired[] as $a ({known: [], other: 0};
            if ($a | type) == "object"
               and ($a.name | type) == "string"
               and ($a.weight | type) == "number"
               and $a.weight == ($a.weight | floor) and $a.weight >= 1 and $a.weight <= 99
               and ($a.name as $n | $names | index($n)) != null
               and ($a.name as $n | .known | any(.name == $n) | not)
            then .known += [{name: $a.name, weight: $a.weight}]
            else .other += 1 end)) as $r
        | ($r.known | map("\(.name) (\(.weight))") | join(", ")) as $list
        | if ($r.known | length) == 0 and $r.other == 0 then empty
          elif ($r.known | length) == 0 then
            "Complex: \($r.other) risk \(if $r.other == 1 then "axis" else "axes" end) fired."
          elif $r.other == 0 then "Complex because of: \($list)."
          else "Complex because of: \($list) and \($r.other) other\(if $r.other == 1 then "" else "s" end)."
          end
      end' <<<"$json" 2>/dev/null) || out=""
  # Belt and braces: the sentence is fixed words, list names and integers.
  [[ "$out" =~ ^[A-Za-z0-9\ \(\)\;:,.-]+$ ]] || return 0
  printf '%s\n' "$out"
  return 0
}

# 0 when <log-file> is a readable log whose effective mode is exactly `auto`.
# Anything else is 1, also a missing lib/autonomy.sh: the caller then keeps
# the text it had before auto-mode-no-complexity-hold.
_hq_mode_is_auto() {
  local log="${1:-}"
  [ -n "$log" ] && [ -f "$log" ] && [ -r "$log" ] || return 1
  declare -f autonomy_effective >/dev/null 2>&1 ||
    source "$_HQ_LIB_DIR/autonomy.sh" 2>/dev/null || return 1
  declare -f autonomy_effective >/dev/null 2>&1 || return 1
  [ "$(autonomy_effective "$log" 2>/dev/null)" = "auto" ]
}

hold_question_risk() {
  local tid="${1:-}" log="${2:-}" path="" n=""
  [[ "$tid" =~ $_HQ_ID_RE ]] || return 0
  ! _hq_mode_is_auto "$log" || return 0
  command -v jq >/dev/null 2>&1 || return 0
  declare -f get_ticket_manifest_path >/dev/null 2>&1 ||
    source "$_HQ_LIB_DIR/manifest-read.sh" 2>/dev/null || return 0
  path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 0
  [ -n "$path" ] && wz_view "$path" && [ -f "$path" ] && [ -r "$path" ] || return 0
  # regression_risk_outstanding's rule, for recorded versions only. A version
  # stored as not plain is one approve.sh will not acknowledge, so nothing
  # is promised then.
  n=$(jq -r '
    if type != "object" then error("shape") else . end
    | ((.regression_acks // []) | if type == "array" then . else error("shape") end) as $a
    | ((.regression_risks // []) | if type == "array" then . else error("shape") end) as $r
    | [$r[] | select(type == "object" and (.risk | type) == "string")
        | .risk as $id
        | select(($a | any(type == "object" and .risk == $id and .provenance == "human")) | not)] as $open
    | if ($r | length) != ([$r[] | select(type == "object" and (.risk | type) == "string")] | length) then 0
      elif any($open[]; .plain != true) then 0
      else ($open | length) end' "$_WZ_PATH" 2>/dev/null) || n=""
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ] || return 0
  echo "Approving also acknowledges the recorded Regression Risk."
  return 0
}

hold_question_log_reason() {
  local log="${1:-}" line step msg
  [ -n "$log" ] && wz_view "$log" && [ -f "$log" ] && [ -r "$log" ] || return 0
  line=$(grep -a -E '^[^|]*\|GATE\|(gate|reapprove)\|fail\|held: ' "$_WZ_PATH" 2>/dev/null | tail -1) || line=""
  [ -n "$line" ] || return 0
  step=$(cut -d'|' -f3 <<<"$line")
  msg=$(cut -d'|' -f5- <<<"$line")
  [ "$step" = "gate" ] || return 0
  case "$msg" in
  "held: complex ticket") echo "complex-ticket" ;;
  "held: manual mode") echo "manual-mode" ;;
  "held: default") echo "default-fallback" ;;
  "held: PLAN_CHANGED_SINCE_APPROVAL"*) echo "plan-changed-since-approval" ;;
  # The count in the parentheses is an integer or `unreadable`.
  "held: open [needs-human] question(s) ("*) echo "open-human-questions" ;;
  "held: verify needs a browser"*) echo "verify-browser-forbidden" ;;
  esac
  return 0
}

_hq_is_entry_reason() {
  case " $_HQ_ENTRY_REASONS " in *" ${1:-} "*) [ -n "${1:-}" ] ;; *) return 1 ;; esac
}

hold_question_text() {
  local tid="${1:-}" reason="${2:-}" log="${3:-}" axes="" risk=""
  [ "$reason" != "auto" ] || reason=$(hold_question_log_reason "$log")
  _hq_is_entry_reason "$reason" || return 0
  [ "$reason" != "complex-ticket" ] || axes=$(hold_question_axes "$log")
  risk=$(hold_question_risk "$tid" "$log")
  if [ -n "$axes" ] && [ -n "$risk" ]; then
    printf '%s %s\n' "$axes" "$risk"
  elif [ -n "$axes$risk" ]; then
    printf '%s\n' "$axes$risk"
  fi
  return 0
}

hold_question_router() {
  local tid="${1:-}" log="${2:-}" reason="" question="" out
  reason=$(hold_question_log_reason "$log")
  out="Gate held for ${tid}."
  if [ -n "$reason" ]; then
    out="$out $(hold_question_reason "$reason")"
    question=$(hold_question_text "$tid" "$reason" "$log")
    [ -z "$question" ] || out="$out $question"
  fi
  if [ "$reason" = "verify-browser-forbidden" ]; then
    # Nothing to approve: the entry gate decides again at the next run.
    printf '%s Then run the ticket again; the entry gate decides again.\n' "$out"
    return 0
  fi
  if declare -f wz_managed >/dev/null 2>&1 && wz_managed; then
    printf '%s Questions and plans are decided in the dashboard: open %s there, then Decisions.\n' "$out" "$tid"
    return 0
  fi
  printf '%s Answer the Open Questions in Linear first (approving first re-holds it), then run in your own terminal, from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh %s\n' \
    "$out" "$tid"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  _hq_usage() {
    echo "usage: hold-question.sh reason <reason> | text <TICKET-ID> <reason|auto> <log-file> | router <TICKET-ID> <log-file>" >&2
    exit 2
  }
  case "${1:-}" in
  reason)
    [ "$#" -eq 2 ] || _hq_usage
    hold_question_reason "$2"
    ;;
  text)
    [ "$#" -eq 4 ] || _hq_usage
    [[ "$2" =~ $_HQ_ID_RE ]] || _hq_usage
    hold_question_text "$2" "$3" "$4"
    ;;
  router)
    [ "$#" -eq 3 ] || _hq_usage
    [[ "$2" =~ $_HQ_ID_RE ]] || _hq_usage
    hold_question_router "$2" "$3"
    ;;
  *) _hq_usage ;;
  esac
  exit 0
fi
