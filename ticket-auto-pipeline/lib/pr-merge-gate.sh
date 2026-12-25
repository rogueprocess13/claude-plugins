#!/usr/bin/env bash
# pr-merge-gate.sh — ticket-pr-review Step 6b: decide whether this run may
# merge the PR, and merge it (skill-deterministic-extraction 2).
#
# Usage:
#   pr-merge-gate.sh [--log-file F] [--skip skipped|gate-blocked]
#                    --repo OWNER/REPO --pr N --base REF --head REF
#                    --worktree PATH [--reviewed-commit SHA] <TICKET-ID>
#
# Replaces the Step 6b prose block. The decision order is unchanged, and every
# step fails closed (no merge):
#   0. --skip: the caller already knows this run must not merge (a ⚠️/❌
#      verdict or a blocking ADR verdict → `skipped`; Step 6a's verdict gate
#      refused the transition → `gate-blocked`). No gh call is made.
#   1. merge_blocked_reason (lib/branch-resolve.sh) non-empty → the PR is left
#      for a human (pipeline autonomy, or any epic Merge Policy). The same
#      function Step 6a and auto-merge.sh use, so the three cannot disagree
#      on it. The outcome rule auto-merge.sh and fleetd have for a simple ticket
#      (`Smooth` only) is not asked here: this step merges a simple ticket whatever its
#      outcome label.
#      AUTONOMY / MERGE_POLICY come from the caller's environment (source the
#      ticket env file first); an empty AUTONOMY does not block by itself,
#      but the mode a readable log records then does (`manual`).
#      The ticket must also be `simple` (#903): a complex ticket, or one whose
#      complexity notes.md / $COMPLEXITY cannot tell, is left for a human —
#      the rule auto-merge.sh applies, so the two merge paths agree on the
#      class. The one
#      exception is merge_blocked_reason's own (auto-mode-no-complexity-hold):
#      a complex ticket in effective mode `auto` whose outcome label is
#      `Smooth`. This script adds no rule for it; it only passes its log
#      (--log-file, else LOG_FILE / TAP_LOG) so the function can read the
#      mode and the outcome. With no log nothing is merged: step 1c finds
#      no reviewed-commit record (REVIEWED_COMMIT_UNRECORDED).
#      Control facts on: a reason that is only PR_UNVERIFIED (also a --pr
#      pair that differs from the log's) skips with its log line and no PR
#      comment; fleetd's merge decides once it has verified the pull request.
#      Epic children (auto-mode-epic-child-merge): in auto mode a pull request
#      into the ticket's epic branch passes this step whatever the Merge
#      Policy, class or outcome (merge_epic_child_check reads base and head
#      from GitHub; --base/--head never reach it); with control facts on it
#      is a deferral to fleetd, like PR_UNVERIFIED. A merge under it writes
#        META|merge-rule|info|epic-child: base=<E> class=<c> outcome=<o>
#      just before the done|merged line.
#   1b. A ticket with pull requests in several repositories (#1075): when the
#      rule allows the merge, pr-set-merge.sh checks and merges all of them in
#      place of steps 2 to 4. Merged only when every one is:
#        PR-REVIEW|merge-decision|done|blocked: <reason>
#        PR-REVIEW|merge-decision|fail|<reason>   (some may be merged)
#   1c. The reviewed commit (merge-at-reviewed-commit, design D4):
#      merge_reviewed_check (branch-resolve.sh) on the live head and base
#      (`gh pr view --json headRefOid,baseRefName`, or the epic-child rule's
#      read). Not `ok`: no merge and no PR comment,
#        PR-REVIEW|merge-decision|done|blocked: <code>
#      with REVIEWED_HEAD_MOVED, REVIEWED_BASE_MOVED,
#      REVIEWED_COMMIT_UNRECORDED or REVIEWED_HEAD_UNREADABLE; the router
#      (auto-merge.sh exit 5) or fleetd sends the ticket back to review. A
#      --reviewed-commit other than the live head is REVIEWED_HEAD_MOVED.
#      `warn-merge` (D1 option A, this release only: the log has no
#      META|pr-reviewed line at all) merges at the live head and writes
#        META|merge-rule|warn|reviewed-commit-unrecorded: merged at the live head
#      after the merge. A set that pr-set-merge.sh finds moved (its exit 6)
#      is the same blocked line, `blocked: <code>: <its reason>`.
#   2. `gh pr checks --json name,state,bucket` (#365: there is no status or
#      conclusion field). A checkless PR exits non-zero with "no checks
#      reported" — that alone is not a failure. Any other non-zero exit, output
#      that is not a JSON array, or an element without a known bucket is a hard
#      block, never "no blocking checks found".
#      Buckets: pass/skipping do not block; pending/fail/cancel block.
#      The rule is merge_checks_read (branch-resolve.sh), which auto-merge.sh
#      runs too before it merges an epic child.
#   3. conflict-marker-scan.sh over `git diff origin/BASE...<commit>` in the
#      worktree: <commit> is the commit of step 1c, the one the merge is
#      tied to (--reviewed-commit, when given, must equal it, for `ok` and
#      `warn-merge` alike, or it is REVIEWED_HEAD_MOVED). Any non-zero scan
#      exit (markers found, unreadable input, or a failed git diff) blocks.
#   4. REST merge (`gh api .../pulls/N/merge -X PUT`, squash, always with
#      `-f sha=<the commit of 1c>`; under the epic-child rule that is the
#      head commit the rule checked too, and no merge when that commit cannot
#      be read or differs) — not
#      `gh pr merge`, whose GraphQL view lags on a new PR. Never forced.
#
# Each refusal message is printed after the result lines and posted as a PR
# comment (REST, best-effort: a failed comment post never turns a block into
# a merge).
#
# Log lines (byte-identical to the Step 6b prose it replaces):
#   PR-REVIEW|merge-decision|start|Merge decision
#   then one of
#   PR-REVIEW|merge-decision|done|skipped | gate-blocked
#   PR-REVIEW|merge-decision|done|skipped: <merge_blocked_reason>
#   PR-REVIEW|merge-decision|done|blocked: checks command failed
#   PR-REVIEW|merge-decision|done|blocked: failing checks
#   PR-REVIEW|merge-decision|done|blocked: conflict markers
#   PR-REVIEW|merge-decision|fail|gh api merge failed for PR #N
#   PR-REVIEW|merge-decision|done|merged
# `done|merged` is what manifest-read.sh and run-summary.sh read as a merge.
#
# Stdout: MERGE_RESULT=merged|skipped|blocked|failed, MERGE_REASON=..., then
# the user-facing message (if any).
# Exit codes: 0 merged; 3 not merged (skip or block); 4 the merge call
# failed; 2 usage.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

_PMG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_pmg_usage() {
  echo "Usage: pr-merge-gate.sh [--log-file F] [--skip skipped|gate-blocked] --repo OWNER/REPO --pr N --base REF --head REF --worktree PATH [--reviewed-commit SHA] <TICKET-ID>" >&2
  exit 2
}

_pmg_log_file="${LOG_FILE:-${TAP_LOG:-}}"
_pmg_set_log() {
  case "$1" in
  "" | "{"*"}") ;;
  *) _pmg_log_file="$1" ;;
  esac
}

_pmg_log() {
  local status="$1" msg="$2"
  if [ -n "$_pmg_log_file" ]; then
    bash "$_PMG_DIR/plog.sh" --log-file "$_pmg_log_file" PR-REVIEW merge-decision "$status" "$msg" || true
  else
    bash "$_PMG_DIR/plog.sh" PR-REVIEW merge-decision "$status" "$msg" || true
  fi
}

# _pmg_finish <result> <reason> <log-status> <log-msg> <rc> [message]
_pmg_finish() {
  local result="$1" reason="$2" status="$3" msg="$4" rc="$5" message="${6:-}"
  # A merge under the epic-child rule is shown (fixed words only).
  if [ "$result" = merged ] && [ -n "${_pmg_epic:-}" ] && [ -n "$_pmg_log_file" ]; then
    bash "$_PMG_DIR/plog.sh" --log-file "$_pmg_log_file" META merge-rule info \
      "epic-child: base=${_pmg_epic} class=${MERGE_EPIC_CHILD_CLASS:-unknown} outcome=${MERGE_EPIC_CHILD_OUTCOME:-unknown}" || true
  fi
  _pmg_log "$status" "$msg"
  # environment-branches D5: the held environment tickets of a merge into
  # an environment repo's work branch. Bounded, never blocks the merge's
  # result; a set merge (several repositories) passes no --pr.
  if [ "$result" = merged ] && [ -n "$_pmg_log_file" ] && [ -f "$_PMG_DIR/env-tickets.sh" ]; then
    local _pmg_env_args=()
    [ "${_pmg_set_rc:-5}" = 0 ] || _pmg_env_args=(--pr "${_pmg_repo}#${_pmg_pr}")
    timeout 120 bash "$_PMG_DIR/env-tickets.sh" run "$_pmg_tid" --log-file "$_pmg_log_file" \
      "${_pmg_env_args[@]}" >&2 </dev/null || true
  fi
  echo "MERGE_RESULT=$result"
  echo "MERGE_REASON=$reason"
  if [ -n "$message" ]; then
    echo
    printf '%s\n' "$message"
    gh api "repos/${_pmg_repo}/issues/${_pmg_pr}/comments" -f body="$message" >/dev/null 2>&1 ||
      echo "pr-merge-gate: could not post the PR comment (merge is still blocked)" >&2
  fi
  exit "$rc"
}

_pmg_skip="" _pmg_repo="" _pmg_pr="" _pmg_base="" _pmg_head="" _pmg_wt="" _pmg_tid="" _pmg_rcommit=""
while [ $# -gt 0 ]; do
  case "$1" in
  --log-file | --skip | --repo | --pr | --base | --head | --worktree | --reviewed-commit)
    [ $# -ge 2 ] || _pmg_usage
    case "$1" in
    --log-file) _pmg_set_log "$2" ;;
    --skip) _pmg_skip="$2" ;;
    --repo) _pmg_repo="$2" ;;
    --pr) _pmg_pr="$2" ;;
    --base) _pmg_base="$2" ;;
    --head) _pmg_head="$2" ;;
    --worktree) _pmg_wt="$2" ;;
    --reviewed-commit) _pmg_rcommit="$2" ;;
    esac
    shift 2
    ;;
  -*) _pmg_usage ;;
  *)
    [ -z "$_pmg_tid" ] || _pmg_usage
    _pmg_tid="$1"
    shift
    ;;
  esac
done
[ -n "$_pmg_tid" ] || _pmg_usage
case "$_pmg_skip" in "" | skipped | gate-blocked) ;; *) _pmg_usage ;; esac

# Inputs the gh calls depend on; checked before anything is logged.
if [ -z "$_pmg_skip" ]; then
  if ! [[ "$_pmg_pr" =~ ^[0-9]+$ ]] || ! [[ "$_pmg_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
    [ -z "$_pmg_base" ] || [ -z "$_pmg_head" ] || [ -z "$_pmg_wt" ]; then
    _pmg_usage
  fi
  # The agent's placeholder for "no commit" ({REVIEWED_COMMIT} unfilled) is
  # a usage error, never a scan of the moving ref.
  [ -z "$_pmg_rcommit" ] || [[ "$_pmg_rcommit" =~ ^[0-9a-f]{40}$ ]] || _pmg_usage
fi

_pmg_log start "Merge decision"

if [ -n "$_pmg_skip" ]; then
  echo "MERGE_RESULT=skipped"
  echo "MERGE_REASON=$_pmg_skip"
  _pmg_log done "$_pmg_skip"
  exit 3
fi

# 1. Merge authorization.
# shellcheck source=branch-resolve.sh
declare -f merge_blocked_reason >/dev/null 2>&1 || source "$_PMG_DIR/branch-resolve.sh" 2>/dev/null || true
if ! declare -f merge_blocked_reason >/dev/null 2>&1; then
  _pmg_finish skipped "merge_blocked_reason unavailable" done \
    "skipped: merge_blocked_reason unavailable" 3
fi
_pmg_mbr_args=()
[ -z "$_pmg_log_file" ] || _pmg_mbr_args=(--log-file "$_pmg_log_file")
# The pull request this run would merge: with FLEET_CONTROL_FACTS on it must
# be in fleetd's verified set (control-recorded-facts slice 5); off, unused.
_pmg_mbr_args+=(--pr "${_pmg_repo}:${_pmg_pr}")
# The epic-child rule (auto-mode-epic-child-merge), asked in this shell so
# its answer is kept for the log line after a merge. It reads the base and
# head from GitHub itself: --base and --head above never reach it.
_pmg_epic=""
if declare -f merge_epic_child_check >/dev/null 2>&1 &&
  merge_epic_child_check "$_pmg_tid" "$_pmg_log_file" "${_pmg_repo}:${_pmg_pr}"; then
  _pmg_epic="$MERGE_EPIC_CHILD_BASE"
fi
_pmg_reason=$(merge_blocked_reason "${_pmg_mbr_args[@]}" "$_pmg_tid") || _pmg_reason="merge authorization could not be determined"
# PR_UNVERIFIED alone, or an epic child fleetd merges (control facts on):
# fleetd merges once it has verified the pull request, so no "requires a
# human" comment and no gh call; the log line says why.
if declare -f merge_reason_deferred >/dev/null 2>&1 &&
  merge_reason_deferred "$_pmg_reason"; then
  _pmg_finish skipped "$_pmg_reason" done "skipped: $_pmg_reason" 3
fi
if [ -n "$_pmg_reason" ]; then
  _pmg_finish skipped "$_pmg_reason" done "skipped: $_pmg_reason" 3 \
    "✅ PR #${_pmg_pr} passed review and is ready to merge, but requires a human: ${_pmg_reason}.

Merge it yourself once you're ready:
gh pr merge ${_pmg_pr} --repo ${_pmg_repo} --squash"
fi

# 1b. Several repositories: all of them, or the reason why not.
_pmg_set_rc=5
_pmg_set_out=""
if [ -n "$_pmg_log_file" ]; then
  _pmg_set_rc=0
  _pmg_set_out=$(bash "$_PMG_DIR/pr-set-merge.sh" --log-file "$_pmg_log_file" --pr "${_pmg_repo}:${_pmg_pr}" \
    --head "$_pmg_head" "$_pmg_tid") || _pmg_set_rc=$?
fi
_pmg_set_reason=$(sed -n 's/^SET_REASON=//p' <<<"$_pmg_set_out")
case "$_pmg_set_rc" in
0) _pmg_finish merged "" done "merged" 0 ;;
5) ;; # one repository: the steps below
6)
  # A pull request of the set moved after the review: back to review, no
  # person's stop and no comment (merge-at-reviewed-commit, D4).
  _pmg_set_code=$(grep -oE '^SET_REASON=REVIEWED_[A-Z_]+' <<<"$_pmg_set_out" | sed 's/^SET_REASON=//' | head -1)
  _pmg_finish blocked "${_pmg_set_code:-REVIEWED_HEAD_MOVED}" done "blocked: ${_pmg_set_reason:-REVIEWED_HEAD_MOVED}" 3
  ;;
4)
  _pmg_finish failed "$_pmg_set_reason" fail "$_pmg_set_reason" 4 \
    "⛔ ${_pmg_tid}: not every pull request of this ticket is merged.

${_pmg_set_reason}.

The next run of the pipeline merges the rest. The ticket stays open until all are merged."
  ;;
*)
  _pmg_set_reason="${_pmg_set_reason:-the pull requests could not be checked}"
  _pmg_finish blocked "$_pmg_set_reason" done "blocked: $_pmg_set_reason" 3 \
    "⛔ ${_pmg_tid} has pull requests in several repositories, and they are merged together — merge blocked.

${_pmg_set_reason}."
  ;;
esac

# 1c. The reviewed commit (merge-at-reviewed-commit, design D4): the live
# head and base must be those the review recorded (merge_reviewed_check).
# One read of GitHub: the epic-child rule's (cached in this shell), else one
# `gh pr view`. Not ok: no merge and no PR comment (it is not a finding);
# the router or fleetd sends the ticket back to review.
_pmg_live_oid="" _pmg_live_base=""
if [ -n "$_pmg_epic" ] && declare -f _mec_pr_read >/dev/null 2>&1 && _mec_pr_read "$_pmg_repo" "$_pmg_pr"; then
  _pmg_live_oid="$_MEC_HEAD_OID" _pmg_live_base="$_MEC_BASE"
else
  _pmg_live=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh pr view "$_pmg_pr" --repo "$_pmg_repo" \
    --json headRefOid,baseRefName </dev/null 2>/dev/null) || _pmg_live=""
  _pmg_live_oid=$(jq -r '.headRefOid // empty' <<<"$_pmg_live" 2>/dev/null) || _pmg_live_oid=""
  _pmg_live_base=$(jq -r '.baseRefName // empty' <<<"$_pmg_live" 2>/dev/null) || _pmg_live_base=""
fi
_pmg_rv=REVIEWED_HEAD_UNREADABLE
if declare -f merge_reviewed_check >/dev/null 2>&1; then
  _pmg_rv=$(merge_reviewed_check "$_pmg_log_file" "$_pmg_repo" "$_pmg_pr" "$_pmg_live_oid" "$_pmg_live_base" "$_pmg_tid")
fi
# The agent's Step 4 commit, when given, must be the one bound below, for
# `ok` and for `warn-merge` alike: a commit the review read that is not the
# live head is never merged.
case "$_pmg_rv" in
ok | warn-merge)
  if [ -n "$_pmg_rcommit" ] && [ "$_pmg_rcommit" != "$_pmg_live_oid" ]; then
    _pmg_rv=REVIEWED_HEAD_MOVED
  fi
  ;;
esac
case "$_pmg_rv" in
ok | warn-merge) ;;
*) _pmg_finish blocked "$_pmg_rv" done "blocked: $_pmg_rv" 3 ;;
esac
# The commit every merge below is tied to (-f sha=).
_pmg_bound="$_pmg_live_oid"

# 2. CI checks (merge_checks_read, branch-resolve.sh: the one rule, shared
# with auto-merge.sh's epic-child path).
MERGE_CHECKS=unreadable MERGE_CHECKS_JSON="merge_checks_read unavailable (branch-resolve.sh)"
if declare -f merge_checks_read >/dev/null 2>&1; then
  merge_checks_read "$_pmg_repo" "$_pmg_pr"
fi
_pmg_checks_json="$MERGE_CHECKS_JSON"
case "$MERGE_CHECKS" in
none | pass) ;;
unreadable)
  _pmg_finish blocked "checks command failed" done "blocked: checks command failed" 3 \
    "⛔ PR #${_pmg_pr} — could not read CI check status, merge blocked.

\`gh pr checks\` failed or returned unparseable output:
${_pmg_checks_json}

Investigate the checks command failure and re-run \`/ticket-pr-review ${_pmg_tid}\` or merge
manually once you've confirmed checks are green."
  ;;
*)
  _pmg_rows=$(jq -r '.[] | "| \(.name // "?") | \(.state // "?") | \(.bucket // "?") |"' \
    <<<"$_pmg_checks_json" 2>/dev/null) || _pmg_rows="| ? | ? | ? |"
  _pmg_finish blocked "failing checks" done "blocked: failing checks" 3 \
    "⛔ PR #${_pmg_pr} has failing or pending build checks — merge blocked.

| Check | State | Bucket |
|-------|-------|--------|
${_pmg_rows}

Fix the failing checks and re-run \`/ticket-pr-review ${_pmg_tid}\` or merge manually once they pass."
  ;;
esac

# 3. Conflict markers (a setext `=======` underline never blocks), in the
# diff of the commit the merge is tied to (1c), never a moving ref.
_pmg_scan_head="$_pmg_bound"
_pmg_cms_rc=0
_pmg_cms_out=$(
  set -o pipefail
  git -C "$_pmg_wt" diff "origin/${_pmg_base}...${_pmg_scan_head}" 2>/dev/null |
    bash "$_PMG_DIR/conflict-marker-scan.sh"
) || _pmg_cms_rc=$?
if [ "$_pmg_cms_rc" -ne 0 ]; then
  [ -n "$_pmg_cms_out" ] || _pmg_cms_out="(scan could not run: exit ${_pmg_cms_rc})"
  _pmg_finish blocked "conflict markers" done "blocked: conflict markers" 3 \
    "⛔ PR #${_pmg_pr} contains conflict markers — merge blocked.

Lines with conflict markers:
${_pmg_cms_out}

Resolve the conflicts on the branch and re-run \`/ticket-pr-review ${_pmg_tid}\`."
fi

# 4. Merge, always tied to the commit of 1c (-f sha=, as pr-set-merge.sh
# does): GitHub refuses it when the head moved since. Under the epic-child
# rule that is also the commit the rule checked; the two can never differ.
_pmg_merge_args=(-X PUT -f merge_method=squash)
if [ -n "$_pmg_epic" ]; then
  _pmg_oid=$(merge_epic_child_oid "$_pmg_pr") || _pmg_oid=""
  if [ -z "$_pmg_oid" ] || [ "$_pmg_oid" != "$_pmg_bound" ]; then
    _pmg_finish blocked "head commit unreadable" done "blocked: epic child head commit unreadable" 3 \
      "⛔ PR #${_pmg_pr} — the head commit the merge rule checked could not be read, merge blocked.

Re-run \`/ticket-pr-review ${_pmg_tid}\` or merge manually."
  fi
fi
_pmg_merge_args+=(-f sha="$_pmg_bound")
if ! gh api "repos/${_pmg_repo}/pulls/${_pmg_pr}/merge" "${_pmg_merge_args[@]}" >/dev/null 2>&1; then
  echo "ERROR: REST API merge failed for PR #${_pmg_pr}" >&2
  bash "$_PMG_DIR/hb-wrap.sh" retry "pr-merge" "fail" "REST API merge failed for PR #${_pmg_pr}" \
    "{\"pr_number\":\"${_pmg_pr}\",\"owner\":\"${_pmg_repo%%/*}\",\"repo\":\"${_pmg_repo#*/}\"}" >/dev/null 2>&1 || true
  _pmg_log fail "gh api merge failed for PR #${_pmg_pr}"
  echo "MERGE_RESULT=failed"
  echo "MERGE_REASON=gh api merge failed"
  exit 4
fi
# D1 option A (this release only): a log with no record merged at the head.
[ "$_pmg_rv" != warn-merge ] || merge_reviewed_warn "$_pmg_log_file"
_pmg_finish merged "" done "merged" 0
