#!/usr/bin/env bash
# pr-feedback-check.sh — after a passed PR review: is the pull request merged,
# or did a person comment on it?
#
# Usage (sourced):  pr_feedback_check <LOG_FILE>
# CLI:              router-step.sh pr-feedback-check <TICKET-ID> --log-file F
#
# The one copy of the check `detect-resume.sh` makes for a log whose last
# PR-REVIEW terminal is done (phase-dispatch-complete, design D10). fleetd
# calls it through `router-step.sh` after its merge step.
#
# Output (stdout, always one line, eval-safe):
#   NEXT=STEP_6     the pull request is MERGED or CLOSED
#   NEXT=STEP_5_5   it is open and a person commented after the last comment
#                   of the bot account (or of github-actions[bot])
#   NEXT=STEP_5     anything else: no new comment, no recorded PR number, or
#                   `gh` is not there, not signed in, or its call failed
#
# The PR number is the last `PR-REVIEW|checkout-pr|done|<n>` message. The
# repository is the `META|pr-created` record's, when that record names the
# same number (lib/manifest-read.sh); else `gh` uses the current directory.
#
# Log lines: a `gh` that is unavailable or fails writes
#   META|pr-feedback-check|warn|<what failed> — falling back to STEP_5
# Nothing else is written. Always returns 0.
#
# -u and -e intentionally omitted (sourceable lib; repo convention).

_PFC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_pfc_warn() {
  local log="$1" msg="$2"
  if declare -f _plog >/dev/null 2>&1; then
    _plog "$log" "META" "pr-feedback-check" "warn" "$msg" || true
  else
    bash "$_PFC_DIR/plog.sh" --log-file "$log" META pr-feedback-check warn "$msg" || true
  fi
}

pr_feedback_check() {
  local log="$1" pr="" state="" bot="" comments="" last_bot="" has_new="" ref="" repo_args=()
  pr=$(grep '^[^|]*|PR-REVIEW|checkout-pr|done|' "$log" 2>/dev/null | tail -1 | awk -F'|' '{print $5}' || true)
  if ! command -v gh >/dev/null 2>&1 || ! gh auth status >/dev/null 2>&1; then
    _pfc_warn "$log" "gh unavailable — falling back to STEP_5"
    echo "NEXT=STEP_5"
    return 0
  fi
  if [ -z "$pr" ]; then
    echo "NEXT=STEP_5"
    return 0
  fi
  if ! declare -f ticket_pipeline_pr_ref >/dev/null 2>&1; then
    # shellcheck source=manifest-read.sh
    source "$_PFC_DIR/manifest-read.sh" 2>/dev/null || true
  fi
  if declare -f ticket_pipeline_pr_ref >/dev/null 2>&1; then
    ref=$(ticket_pipeline_pr_ref "$log" 2>/dev/null) || ref=""
    if [ -n "$(printf '%s\n' "$ref" | cut -f3)" ] && [ "$(printf '%s\n' "$ref" | cut -f2)" = "$pr" ]; then
      repo_args=(--repo "$(printf '%s\n' "$ref" | cut -f3)")
    fi
  fi

  state=$(gh pr view "$pr" "${repo_args[@]}" --json state --jq '.state' 2>/dev/null) || state=""
  if [ -z "$state" ]; then
    _pfc_warn "$log" "gh pr view failed — falling back to STEP_5"
    echo "NEXT=STEP_5"
    return 0
  fi
  if [ "$state" = "MERGED" ] || [ "$state" = "CLOSED" ]; then
    echo "NEXT=STEP_6"
    return 0
  fi

  # Open: a comment by anyone but the bot account, newer than the bot's last.
  bot=$(gh api user --jq '.login' 2>/dev/null || echo "")
  if ! comments=$(gh pr view "$pr" "${repo_args[@]}" --json comments --jq '.comments[] | select(.author.login != "'"$bot"'" and .author.login != "github-actions[bot]") | {createdAt: .createdAt, author: .author.login, body: .body}' 2>/dev/null); then
    _pfc_warn "$log" "gh pr view comments failed — falling back to STEP_5"
    echo "NEXT=STEP_5"
    return 0
  fi
  last_bot=$(gh pr view "$pr" "${repo_args[@]}" --json comments --jq '[.comments[] | select(.author.login == "'"$bot"'" or .author.login == "github-actions[bot]")] | last | .createdAt' 2>/dev/null || echo "")
  has_new=$(echo "$comments" |
    jq -e --arg ts "$last_bot" 'select(.createdAt > $ts)' >/dev/null 2>&1 &&
    echo true || echo false)
  if [ "$has_new" = "true" ]; then
    echo "NEXT=STEP_5_5"
  else
    echo "NEXT=STEP_5"
  fi
  return 0
}
