#!/usr/bin/env bash
# pr-review-transition.sh — ticket-pr-review Step 6a: fire the one Review
# transition a review verdict calls for (skill-deterministic-extraction 2).
#
# Usage:
#   pr-review-transition.sh [--log-file F] [--pr OWNER/REPO:N] --verdict pass|gaps <TICKET-ID>
#
# Replaces the Step 6a prose block:
#   gaps → flow-run.sh pr-review-fail (no verdict gate, so never exit 11).
#   pass → the trigger comes from uat_decide_trigger (lib/branch-resolve.sh),
#          the single UAT-vs-Done decision site, evaluated policy-first:
#            policy = $UAT_POLICY → resolve_uat_policy <TID> → per-ticket
#          and merge authorization is checked BEFORE the transition (#412): a
#          non-empty merge_blocked_reason passes --merge-pending, so a PR left
#          for a human merge never closes a per-ticket ticket to Done.
#          The log is passed to merge_blocked_reason (--log-file), the same
#          way pr-merge-gate.sh passes it, so Step 6a and Step 6b give one
#          answer for a complex ticket (mergeable only in effective mode
#          `auto` with outcome `Smooth`; otherwise merge pending).
#          Under `epic` a pending merge selects pr-review-pass-merge-pending
#          (stay in Review; merge-poll.sh fires merge-observed later, #765).
#          A pull request the pipeline merges itself is merged after this
#          step, by code that reads the checks and may refuse. So this step
#          never fires pr-review-pass-done for it: the ticket takes
#          pr-review-pass-merge-pending (per-ticket with a UAT target:
#          pr-review-pass-uat, as before) and merge-poll.sh moves it to Done
#          when it sees the merge, at the end of the run that merged it.
#          --pr is the pair Step 6b passes to pr-merge-gate.sh (--repo/--pr),
#          so both steps judge one pull request (control facts on: a pair
#          that differs from the log's is PR_UNVERIFIED). Without it the
#          log's checkout-pr pair is judged.
#          Control facts on, a reason that is only PR_UNVERIFIED is a
#          deferral to fleetd's own merge (STEP_4_6), never a person's stop:
#          uat_decide_trigger --merge-deferred keeps the ticket in Review
#          (pr-review-pass-merge-pending; merge-poll.sh fires merge-observed
#          after fleetd merges), except per-ticket with a UAT target, which
#          stays pr-review-pass-uat as with the flag off.
#          A ticket with pull requests in several repositories (#1075) is
#          deferred the same way: they are merged after this step, and the
#          ticket must not show Done while one is open.
# flow-run.sh is called exactly once.
#
# Environment: UAT_POLICY / AUTONOMY / MERGE_POLICY as the ticket env file
# exports them (source ticket-env.sh first); each falls back to standalone
# resolution, exactly as the prose did.
#
# Log lines (pass only; byte-identical to the prose):
#   META|uat-policy|info|<policy>
#   META|uat-decision|info|trigger=<trigger>; merge pending: <reason>   (merge pending only)
#   META|uat-decision|info|trigger=<trigger>; merge deferred to fleetd: <reason>
#                                         (control facts on, PR_UNVERIFIED only)
#   META|uat-decision|info|trigger=<trigger>; merge deferred: pull requests in several repositories
#   META|uat-decision|info|trigger=<trigger>; merge deferred: epic child into <epic branch>
#                                         (auto-mode-epic-child-merge, D3)
#   META|uat-decision|info|trigger=<trigger>; merge deferred: the pipeline merges after this step
#   META|uat-decision|info|trigger=<trigger>; merge deferred: <code>
#                                         (merge-at-reviewed-commit: the head
#                                         or base is not the reviewed one;
#                                         <code> REVIEWED_HEAD_MOVED,
#                                         REVIEWED_BASE_MOVED,
#                                         REVIEWED_COMMIT_UNRECORDED or
#                                         REVIEWED_HEAD_UNREADABLE)
# merge_epic_child_check may also write META|merge-rule|warn|epic-child-unavailable: <reason>.
# flow-run.sh writes its own failure records (META|flow-error, or
# META|gate-stop|fail|VERDICT_GATE_BLOCKED on exit 11).
#
# Stdout: TRIGGER=<trigger>, FLOW_RC=<rc>, GATE_BLOCKED=true|false.
# Exit codes: 11 the verdict gate refused the transition (Step 6b must not
# merge; Step 8 reports BLOCK); 0 otherwise — any other flow failure is
# already logged and non-fatal, as before; 2 usage.
#
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

_PRT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_prt_usage() {
  echo "Usage: pr-review-transition.sh [--log-file F] [--pr OWNER/REPO:N] --verdict pass|gaps <TICKET-ID>" >&2
  exit 2
}

_prt_log_file="${LOG_FILE:-${TAP_LOG:-}}"
_prt_verdict="" _prt_tid="" _prt_pr=""
while [ $# -gt 0 ]; do
  case "$1" in
  --log-file | --verdict | --pr)
    [ $# -ge 2 ] || _prt_usage
    if [ "$1" = --verdict ]; then
      _prt_verdict="$2"
    elif [ "$1" = --pr ]; then
      case "$2" in "" | "{"*"}" | *":{"*"}") ;; *) _prt_pr="$2" ;; esac
    else
      case "$2" in "" | "{"*"}") ;; *) _prt_log_file="$2" ;; esac
    fi
    shift 2
    ;;
  -*) _prt_usage ;;
  *)
    [ -z "$_prt_tid" ] || _prt_usage
    _prt_tid="$1"
    shift
    ;;
  esac
done
[ -n "$_prt_tid" ] || _prt_usage
case "$_prt_verdict" in pass | gaps) ;; *) _prt_usage ;; esac

# _prt_reviewed <log> [<owner/repo>:<n>] <TID> — merge_reviewed_check for
# the pair (the given one, else the log's last checkout-pr number, any
# repository) against one read of GitHub's head commit and base.
_prt_reviewed() {
  local log="$1" pair="$2" tid="$3" repo="" n="" live="" oid="" base=""
  if [ -n "$pair" ]; then
    repo="${pair%:*}" n="${pair##*:}"
  elif _merge_log_readable "$log"; then
    n=$(grep '^[^|]*|PR-REVIEW|checkout-pr|done|' "$_WZ_PATH" 2>/dev/null | tail -1 |
      awk -F'|' '{print $5}' | sed -E 's/^[[:space:]]*#?//; s/[[:space:]]+$//') || n=""
  fi
  if [[ "$n" =~ ^[0-9]+$ ]]; then
    if [ -n "$repo" ]; then
      live=$(timeout 20 gh pr view "$n" --repo "$repo" --json headRefOid,baseRefName \
        --jq '"\(.headRefOid) \(.baseRefName)"' 2>/dev/null) || live=""
    else
      live=$(timeout 20 gh pr view "$n" --json headRefOid,baseRefName \
        --jq '"\(.headRefOid) \(.baseRefName)"' 2>/dev/null) || live=""
    fi
    oid="${live%% *}" base="${live#* }"
    [ "$live" != "$oid" ] || base=""
  fi
  merge_reviewed_check "$log" "$repo" "$n" "$oid" "$base" "$tid"
}

_prt_plog() {
  if [ -n "$_prt_log_file" ]; then
    bash "$_PRT_DIR/plog.sh" --log-file "$_prt_log_file" "$@" || true
  else
    bash "$_PRT_DIR/plog.sh" "$@" || true
  fi
}

if [ "$_prt_verdict" = gaps ]; then
  _prt_trigger=pr-review-fail
else
  # shellcheck source=branch-resolve.sh
  declare -f uat_decide_trigger >/dev/null 2>&1 || source "$_PRT_DIR/branch-resolve.sh"

  _prt_policy="${UAT_POLICY:-}"
  [ -n "$_prt_policy" ] || _prt_policy=$(resolve_uat_policy "$_prt_tid" 2>/dev/null) || _prt_policy=""
  _prt_policy="${_prt_policy:-per-ticket}"
  # Control facts (control-recorded-facts 6b-D): fleetd's verified directive
  # applies to $UAT_POLICY too, at decision time. Off: unchanged.
  if declare -f branch_cf_uat_policy >/dev/null 2>&1; then
    # branch_cf_uat_policy always returns 0 and prints a policy.
    _prt_policy=$(branch_cf_uat_policy "$_prt_tid" "$_prt_policy" 2>/dev/null)
  fi

  _prt_pending=()
  _prt_mbr_args=()
  [ -z "$_prt_log_file" ] || _prt_mbr_args=(--log-file "$_prt_log_file")
  [ -z "$_prt_pr" ] || _prt_mbr_args+=(--pr "$_prt_pr")
  # The epic-child rule (auto-mode-epic-child-merge, D3), asked in this shell
  # first so its answer (MERGE_EPIC_CHILD_BASE) is kept; merge_blocked_reason
  # below inherits the memo and reads GitHub no second time.
  _prt_epic=""
  if declare -f merge_epic_child_check >/dev/null 2>&1 &&
    merge_epic_child_check "$_prt_tid" "$_prt_log_file" "$_prt_pr"; then
    _prt_epic="$MERGE_EPIC_CHILD_BASE"
  fi
  _prt_reason=$(merge_blocked_reason "${_prt_mbr_args[@]}" "$_prt_tid") || _prt_reason=""
  # PR_UNVERIFIED alone (control facts on), or an epic child that fleetd
  # merges, is a deferral to fleetd's merge, never a person's stop: no
  # --merge-pending.
  _prt_deferred=""
  if declare -f merge_reason_deferred >/dev/null 2>&1 &&
    merge_reason_deferred "$_prt_reason"; then
    _prt_deferred="$_prt_reason"
    _prt_reason=""
  fi
  [ -z "$_prt_reason" ] || _prt_pending=(--merge-pending)
  [ -z "$_prt_deferred" ] || _prt_pending=(--merge-deferred)
  # An epic child the rule lets through is merged after this step (Step 6b,
  # auto-merge.sh or fleetd): reviewed, stays in Review, and merge-poll.sh
  # moves it to Done once the merge is seen. Never Done before the merge.
  _prt_epic_deferred=""
  if [ -z "$_prt_reason$_prt_deferred" ] && [ -n "$_prt_epic" ]; then
    _prt_pending=(--merge-deferred)
    _prt_epic_deferred="$_prt_epic"
  fi
  # A log that cannot be read counts as several: never Done too early.
  _prt_set=""
  if [ -z "$_prt_reason$_prt_deferred$_prt_epic_deferred" ] && [ -n "$_prt_log_file" ]; then
    declare -f ticket_pipeline_pr_refs >/dev/null 2>&1 || source "$_PRT_DIR/manifest-read.sh"
    _prt_set=$(ticket_pipeline_pr_refs "$_prt_log_file") || _prt_set=unreadable
    [ -z "$_prt_set" ] || _prt_pending=(--merge-deferred)
  fi
  # The reviewed commit (merge-at-reviewed-commit, design 2.4): a pull
  # request whose head or base is no longer the one the review recorded is
  # never closed before the merge path sees it. Only for a log with a
  # META|pr-reviewed line, or with control facts on: an old log with none is
  # `warn-merge` (D1 option A, this release), as in Step 6b, and needs no
  # GitHub read. `ok` and `warn-merge` change nothing; any other code defers.
  _prt_rv=""
  if [ -z "$_prt_reason$_prt_deferred$_prt_epic_deferred$_prt_set" ] && [ -n "$_prt_log_file" ] &&
    declare -f merge_reviewed_check >/dev/null 2>&1 &&
    { [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ] || ! _merge_reviewed_none "$_prt_log_file"; }; then
    _prt_rv=$(_prt_reviewed "$_prt_log_file" "$_prt_pr" "$_prt_tid")
    case "$_prt_rv" in
    ok | warn-merge) _prt_rv="" ;;
    *) _prt_pending=(--merge-deferred) ;;
    esac
  fi

  # Nothing above blocks or defers the merge, so the pipeline merges this
  # pull request itself, after this step (Step 6b, auto-merge.sh or fleetd).
  # Those read the checks and may still refuse, so the ticket is never Done
  # here: reviewed, in Review, and merge-poll.sh moves it to Done once the
  # merge is seen (pipeline-finalize.sh's sweep at the end of this run, or
  # fleetd's). A per-ticket ticket with a UAT target goes to UAT as before.
  _prt_self=""
  if [ "${#_prt_pending[@]}" -eq 0 ]; then
    _prt_pending=(--merge-deferred)
    _prt_self=1
  fi

  _prt_trigger=$(uat_decide_trigger --policy "$_prt_policy" "${_prt_pending[@]}")

  # Record the decision so any Done reached without an individual UAT step is
  # explainable from the log alone.
  _prt_plog META uat-policy info "$_prt_policy"
  if [ -n "$_prt_reason" ]; then
    _prt_plog META uat-decision info "trigger=${_prt_trigger}; merge pending: ${_prt_reason}"
  elif [ -n "$_prt_deferred" ]; then
    _prt_plog META uat-decision info "trigger=${_prt_trigger}; merge deferred to fleetd: ${_prt_deferred}"
  elif [ -n "$_prt_epic_deferred" ]; then
    _prt_plog META uat-decision info "trigger=${_prt_trigger}; merge deferred: epic child into ${_prt_epic_deferred}"
  elif [ -n "$_prt_set" ]; then
    _prt_plog META uat-decision info "trigger=${_prt_trigger}; merge deferred: pull requests in several repositories"
  elif [ -n "$_prt_rv" ]; then
    _prt_plog META uat-decision info "trigger=${_prt_trigger}; merge deferred: ${_prt_rv}"
  elif [ -n "$_prt_self" ]; then
    _prt_plog META uat-decision info "trigger=${_prt_trigger}; merge deferred: the pipeline merges after this step"
  fi
fi

_prt_rc=0
bash "$_PRT_DIR/flow-run.sh" --log-file "${_prt_log_file:-}" "$_prt_tid" "$_prt_trigger" >&2 || _prt_rc=$?

_prt_blocked=false
[ "$_prt_rc" -ne 11 ] || _prt_blocked=true
echo "TRIGGER=$_prt_trigger"
echo "FLOW_RC=$_prt_rc"
echo "GATE_BLOCKED=$_prt_blocked"
[ "$_prt_blocked" = false ] || exit 11
exit 0
