#!/usr/bin/env bash
# pr-feedback-check.sh — after a passed PR review: is the pull request merged,
# or did a person comment on it?
#
# Usage (sourced):  pr_feedback_check <LOG_FILE>
#                   pr_review_state <LOG_FILE>
# CLI:              router-step.sh pr-feedback-check <TICKET-ID> --log-file F
#
# The one copy of the check `detect-resume.sh` makes for a log whose last
# PR-REVIEW terminal is done (phase-dispatch-complete, design D10). fleetd
# calls it through `router-step.sh` after its merge step.
#
# A person's comment is a notice and nothing else. It starts no work, fires no
# trigger, records no approval and merges nothing, and it never changes the
# route: the answer is the one of the same pull request with no comment.
#
# Output (stdout; the last line is always the one NEXT= line):
#   NOTICE=<where>[,<where>...]
#                   only on the call that wrote a notice line (below), before
#                   the NEXT= line: the pull requests a person commented on,
#                   each `<owner/repo>#<n>`, or `#<n>` when the log records no
#                   repository. A reader that knows only NEXT= may drop it
#   NEXT=STEP_6     the pull request is CLOSED without a merge: nothing to
#                   document
#   NEXT=STEP_5     anything else: a person's comment or none, MERGED (the ticket is not documented yet:
#                   the check only runs before STEP_5, and a merge by the
#                   pipeline comes first), no new comment, no recorded PR number, or
#                   `gh` is not there, not signed in, or its call failed
#   NEXT=UNAVAILABLE  FLEET_CONTROL_FACTS on (control-recorded-facts slice 5,
#                   D9) and the pull request is not in fleetd's verified set
#                   (CONTROL_PRS), its repository is not known, or the facts
#                   file cannot be read: not read at all, never a route
#                   (detect-resume.sh then stays at STEP_5; fleetd falls back
#                   to STEP_5 as for a timeout). One warn line per call:
#                   META|pr-feedback-check|warn|PR_UNVERIFIED: ...
#   NEXT=REFUSED    a two-user deployment, and the log is not one control
#                   reads (a link, a FIFO): whether a person commented is not
#                   known, so this is no route. fleetd stops the ticket with
#                   the item open; detect-resume.sh answers as for a log it
#                   cannot read
#
# A ticket with pull requests in several repositories (ticket_pipeline_pr_refs,
# GitHub #1075): each is judged as above. STEP_6 only when every one is closed
# without a merge, UNAVAILABLE when one is UNAVAILABLE, else STEP_5.
#
# The notice: an open pull request on which an account whose GitHub
# authorAssociation on the repository is OWNER, MEMBER or COLLABORATOR
# commented after the last comment of the bot account (or of
# github-actions[bot]) gets one log line per comment time, never a second
# one for the same comment:
#   META|pr-comment-notice|info|<where> (comment of <time>): a person
#     commented on the pull request after the review passed. Nothing was
#     changed and no work was started: the pipeline does not act on a pull
#     request comment. To have a change made, log a follow-up ticket with
#     /ticket-create.
# The same sentence goes to stderr, for the person who runs the router; fleetd
# sends its own notice from the NOTICE= line. The comment's text is in neither.
#
# The PR number is the last `PR-REVIEW|checkout-pr|done|<n>` message. The
# repository is the `META|pr-created` record's, when that record names the
# same number (lib/manifest-read.sh); else `gh` uses the current directory.
#
# Log lines: a `gh` that is unavailable or fails writes
#   META|pr-feedback-check|warn|<what failed> — falling back to STEP_5
# With no comment of the bot account on the pull request nothing is "newer
# than the review", so nothing is feedback (as before this file existed).
# A newer comment from any other account gets no notice: on a public
# repository anyone can comment. Such comments are counted in one line,
# without their text:
#   META|pr-feedback-check|info|ignored <n> comment(s) whose author is not OWNER, MEMBER or COLLABORATOR
# Nothing else is written. Always returns 0.
#
# pr_review_state <LOG_FILE> — for a review that did not pass
# (detect-resume.sh, a last PR review that ended BLOCK): the state of the same
# pull request, found by the same rules, as one word on stdout:
#   MERGED | CLOSED | OPEN   what GitHub answered. Several pull requests:
#                            OPEN when one is open, CLOSED when every one is
#                            closed without a merge, else MERGED
#   UNKNOWN                  not read (no `gh`, a failed call, no recorded
#                            number or repository, not in fleetd's verified
#                            set). Never read as merged or closed
#   REFUSED                  the log is not one control reads
# It reads no comment and writes no notice. Its warn lines end in
# "state not read" where the check above says "falling back to STEP_5".
# Always returns 0.
#
# -u and -e intentionally omitted (sourceable lib; repo convention).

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

_PFC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_pfc_warn() {
  local log="$1" msg="$2"
  if declare -f _plog >/dev/null 2>&1; then
    _plog "$log" "META" "pr-feedback-check" "warn" "$msg" || true
  else
    bash "$_PFC_DIR/plog.sh" --log-file "$log" META pr-feedback-check warn "$msg" || true
  fi
}

# One info line per distinct message per log: the check runs at every resume.
_pfc_info_once() {
  local log="$1" msg="$2"
  wz_view "$log" || return 0
  if grep -qF "|META|pr-feedback-check|info|$msg" "$_WZ_PATH" 2>/dev/null; then
    return 0
  fi
  if declare -f _plog >/dev/null 2>&1; then
    _plog "$log" "META" "pr-feedback-check" "info" "$msg" || true
  else
    bash "$_PFC_DIR/plog.sh" --log-file "$log" META pr-feedback-check info "$msg" || true
  fi
}

_PFC_NOTICE_TEXT='a person commented on the pull request after the review passed. Nothing was changed and no work was started: the pipeline does not act on a pull request comment. To have a change made, log a follow-up ticket with /ticket-create.'

# _pfc_where <REPO or empty> <PR> — how a notice names a pull request. The
# repository is the log's record (agent-written): only a plain owner/repo is
# named.
_pfc_where() {
  if [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "$1#$2"
  else
    echo "#$2"
  fi
}

# _pfc_notice <LOG> <where> <comment time> — the one notice line of a person's
# comment. rc 0 only when this call wrote it (a line for the same pull
# request and comment time is already there: rc 1, nothing written).
_pfc_notice() {
  local log="$1" where="$2" ts="$3" key
  [[ "$ts" =~ ^[0-9][0-9TZ:.+-]*$ ]] || ts=unknown
  key="$where (comment of $ts): "
  wz_view "$log" || return 1
  if grep -qF "|META|pr-comment-notice|info|$key" "$_WZ_PATH" 2>/dev/null; then
    return 1
  fi
  if declare -f _plog >/dev/null 2>&1; then
    _plog "$log" "META" "pr-comment-notice" "info" "$key$_PFC_NOTICE_TEXT" || return 1
  else
    bash "$_PFC_DIR/plog.sh" --log-file "$log" META pr-comment-notice info "$key$_PFC_NOTICE_TEXT" || return 1
  fi
  wz_view "$log" && grep -qF "|META|pr-comment-notice|info|$key" "$_WZ_PATH" 2>/dev/null || return 1
  echo "pr-feedback-check: $key$_PFC_NOTICE_TEXT" >&2
  return 0
}

# _pfc_control_listed <LOG> <REPO> <PR> — rc 0 when the pair is in fleetd's
# verified set (CONTROL_PRS of the ticket the log names, <tid>-pipeline.log).
# rc 1 when it is not, when the repository is not known, or when the facts
# file cannot be read (never looser). A lib synced before control-facts.sh
# existed: rc 1 as well (not listed), and one stderr line.
_pfc_control_listed() {
  local log="${1:-}" repo="${2:-}" pr="${3:-}" base tid=""
  base="${log##*/}"
  case "$base" in
  *-pipeline.log) tid="${base%-pipeline.log}" ;;
  esac
  if ! declare -f control_facts_load >/dev/null 2>&1; then
    if [ ! -f "$_PFC_DIR/control-facts.sh" ]; then
      echo "pr-feedback-check: FLEET_CONTROL_FACTS_DIR is set but lib/control-facts.sh is missing (an older synced lib?); no pull request counts as verified" >&2
      return 1
    fi
    # shellcheck source=control-facts.sh
    source "$_PFC_DIR/control-facts.sh" 2>/dev/null || return 1
  fi
  # shellcheck disable=SC2086 # the list of names, split on purpose
  local $CONTROL_FACTS_NAMES KV_READ_SEEN
  control_facts_load "$tid" || return 1
  control_facts_pr_listed "$repo" "$pr"
}

pr_review_state() {
  local out
  out=$(pr_feedback_check "$1" state) || out=""
  out="${out##*NEXT=}"
  case "$out" in
  STATE:MERGED | STATE:CLOSED | STATE:OPEN) echo "${out#STATE:}" ;;
  REFUSED) echo "REFUSED" ;;
  *) echo "UNKNOWN" ;;
  esac
  return 0
}

# The second argument is pr_review_state's (`state`): the answer of a pull
# request that was read is then NEXT=STATE:<word>, and no comment is read.
pr_feedback_check() {
  local log="$1" mode="${2:-}" pr="" ref="" refs="" repo="" fb="falling back to STEP_5"
  [ "$mode" != state ] || fb="state not read"
  if ! wz_view "$log"; then
    echo "NEXT=REFUSED"
    return 0
  fi
  pr=$(grep '^[^|]*|PR-REVIEW|checkout-pr|done|' "$_WZ_PATH" 2>/dev/null | tail -1 | awk -F'|' '{print $5}' || true)
  if ! command -v gh >/dev/null 2>&1 || ! GH_PROMPT_DISABLED=1 GH_PAGER=cat gh auth status >/dev/null 2>&1; then
    _pfc_warn "$log" "gh unavailable — $fb"
    echo "NEXT=STEP_5"
    return 0
  fi
  if ! declare -f ticket_pipeline_pr_repo >/dev/null 2>&1; then
    # shellcheck source=manifest-read.sh
    source "$_PFC_DIR/manifest-read.sh" 2>/dev/null || true
  fi
  if declare -f ticket_pipeline_pr_refs >/dev/null 2>&1; then
    refs=$(ticket_pipeline_pr_refs "$log" 2>/dev/null) || refs=""
  fi
  if [ -n "$refs" ]; then
    _pfc_set "$log" "$refs" "$mode"
    return 0
  fi
  if [ -z "$pr" ]; then
    echo "NEXT=STEP_5"
    return 0
  fi
  # The line is agent-written: its whole message must be the number (an
  # optional leading # and surrounding blanks tolerated, as in auto-merge.sh).
  pr=$(printf '%s' "$pr" | sed -E 's/^[[:space:]]*#?//; s/[[:space:]]+$//')
  if ! [[ "$pr" =~ ^[0-9]+$ ]]; then
    _pfc_warn "$log" "recorded PR number is not a number — $fb"
    echo "NEXT=STEP_5"
    return 0
  fi
  # The repository the log records for this pull request, by the rule the
  # merge uses (ticket_pipeline_pr_repo). Not known among several: no call.
  if declare -f ticket_pipeline_pr_repo >/dev/null 2>&1; then
    ref=$(ticket_pipeline_pr_repo "$log" "$pr" 2>/dev/null) || ref=""
    case "${ref%%$'\t'*}" in
    one) repo="${ref#*$'\t'}" ;;
    ambiguous)
      _pfc_warn "$log" "repository of PR $pr not recorded — $fb"
      echo "NEXT=STEP_5"
      return 0
      ;;
    esac
  fi
  local next
  next=$(_pfc_one "$log" "$pr" "$repo" "$mode")
  case "$next" in
  NEXT=NOTICE:*)
    ref=$(_pfc_where "$repo" "$pr")
    ! _pfc_notice "$log" "$ref" "${next#NEXT=NOTICE:}" || echo "NOTICE=$ref"
    echo "NEXT=STEP_5"
    ;;
  *) echo "$next" ;;
  esac
  return 0
}

# _pfc_set <LOG> <refs> [state] — the one NEXT= line of a multi-repo ticket.
_pfc_set() {
  local log="$1" mode="${3:-}" n r next all_closed=true result=STEP_5 told="" open="" unknown=""
  local fb="falling back to STEP_5"
  [ "$mode" != state ] || fb="state not read"
  while IFS=$'\t' read -r _ n r; do
    if ! [[ "$r" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      _pfc_warn "$log" "a recorded repository is not a plain owner/repo — $fb"
      echo "NEXT=STEP_5"
      return 0
    fi
    next=$(_pfc_one "$log" "$n" "$r" "$mode" </dev/null) || next=""
    case "$next" in
    NEXT=STATE:CLOSED) ;;
    NEXT=STATE:MERGED) all_closed=false ;;
    NEXT=STATE:OPEN)
      all_closed=false
      open=1
      ;;
    NEXT=UNAVAILABLE)
      echo "$next"
      return 0
      ;;
    NEXT=NOTICE:*)
      # </dev/null: the loop reads the list of pull requests on stdin.
      ! _pfc_notice "$log" "$r#$n" "${next#NEXT=NOTICE:}" </dev/null || told="${told:+$told,}$r#$n"
      all_closed=false
      ;;
    NEXT=STEP_6) ;;
    *)
      all_closed=false
      unknown=1
      ;;
    esac
  done <<<"$2"
  if [ "$mode" = state ]; then
    if [ -n "$unknown" ]; then
      echo "NEXT=STEP_5"
    elif [ -n "$open" ]; then
      echo "NEXT=STATE:OPEN"
    elif [ "$all_closed" = true ]; then
      echo "NEXT=STATE:CLOSED"
    else
      echo "NEXT=STATE:MERGED"
    fi
    return 0
  fi
  [ "$all_closed" = false ] || result=STEP_6
  [ -z "$told" ] || echo "NOTICE=$told"
  echo "NEXT=$result"
}

# _pfc_one <LOG> <PR> <REPO or empty> [state] — the NEXT= line for one pull
# request. With `state`: NEXT=STATE:<MERGED|CLOSED|OPEN> for a pull request
# that was read, and no comment is read.
# NEXT=NOTICE:<comment time> is for the two callers above only: an open pull
# request with a person's new comment, which they turn into the notice and
# NEXT=STEP_5.
_pfc_one() {
  local log="$1" pr="$2" state="" bot="" comments="" counts="" trusted="" ignored="" newest="" repo_args=()
  local fb="falling back to STEP_5"
  [ "${4:-}" != state ] || fb="state not read"
  [ -z "${3:-}" ] || repo_args=(--repo "$3")

  # FLEET_CONTROL_FACTS on (control-recorded-facts slice 5, D9): a pull
  # request that is not in fleetd's verified set is not read at all, and
  # never routes to STEP_6 (closed) and gets no notice.
  if [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ] && ! _pfc_control_listed "$log" "${repo_args[1]:-}" "$pr"; then
    _pfc_warn "$log" "PR_UNVERIFIED: PR $pr is not in fleetd's verified set — not read"
    echo "NEXT=UNAVAILABLE"
    return 0
  fi
  state=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh pr view "$pr" "${repo_args[@]}" --json state --jq '.state' 2>/dev/null) || state=""
  if [ -z "$state" ]; then
    _pfc_warn "$log" "gh pr view failed — $fb"
    echo "NEXT=STEP_5"
    return 0
  fi
  if [ "${4:-}" = state ]; then
    case "$state" in
    MERGED | CLOSED | OPEN) echo "NEXT=STATE:$state" ;;
    *) echo "NEXT=STEP_5" ;;
    esac
    return 0
  fi
  if [ "$state" = "MERGED" ]; then
    echo "NEXT=STEP_5"
    return 0
  fi
  if [ "$state" = "CLOSED" ]; then
    echo "NEXT=STEP_6"
    return 0
  fi

  # Open: a comment newer than the bot's last, by an OWNER, MEMBER or
  # COLLABORATOR (an association, not a permission: a MEMBER may be
  # read-only). The login and the timestamp reach jq as --arg values, never as
  # filter text, and the comments are filtered here, not by gh.
  bot=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh api user --jq '.login' 2>/dev/null || echo "")
  if ! comments=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh pr view "$pr" "${repo_args[@]}" --json comments 2>/dev/null); then
    _pfc_warn "$log" "gh pr view comments failed — falling back to STEP_5"
    echo "NEXT=STEP_5"
    return 0
  fi
  if ! counts=$(printf '%s' "$comments" | jq -r --arg bot "$bot" '
      def is_bot: (.author.login == $bot) or (.author.login == "github-actions[bot]");
      ([.comments[]? | select(is_bot) | .createdAt] | last // "") as $ts
      | (if $ts == "" then [] else
          [.comments[]? | select(is_bot | not) | select((.createdAt // "") > $ts)]
         end) as $new
      | ($new | map(select(.authorAssociation == "OWNER"
                           or .authorAssociation == "MEMBER"
                           or .authorAssociation == "COLLABORATOR"))) as $trusted
      | "\($trusted | length) \(($new | length) - ($trusted | length)) \($trusted | map(.createdAt // "") | max // "")"' 2>/dev/null); then
    _pfc_warn "$log" "gh pr view comments unreadable — falling back to STEP_5"
    echo "NEXT=STEP_5"
    return 0
  fi
  trusted="${counts%% *}"
  ignored="${counts#* }"
  newest="${ignored#* }"
  ignored="${ignored%% *}"
  if [[ "$ignored" =~ ^[0-9]+$ ]] && [ "$ignored" -gt 0 ]; then
    _pfc_info_once "$log" "ignored $ignored comment(s) whose author is not OWNER, MEMBER or COLLABORATOR"
  fi
  if [[ "$trusted" =~ ^[0-9]+$ ]] && [ "$trusted" -gt 0 ]; then
    echo "NEXT=NOTICE:$newest"
  else
    echo "NEXT=STEP_5"
  fi
  return 0
}
