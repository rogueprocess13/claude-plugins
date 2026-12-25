#!/usr/bin/env bash
# auto-merge.sh — the router's post-PR-review auto-merge decision and merge.
#
# Usage:
#   auto-merge.sh [--complexity simple|complex] [--autonomy MODE]
#                 [--merge-policy POLICY] [--integration-branch BRANCH]
#                 [--env-file FILE] [--dry-run] [--set-only]
#                 <TICKET-ID> <LOG-FILE>
#
# Replaces the inline "Auto-merge logic" block in ticket-auto/SKILL.md, which
# (a) never consulted MERGE_POLICY — an epic declaring `Merge Policy: manual`
# still had its child PRs `gh pr merge --auto`-ed by the router — and (b)
# failed OPEN on a `gh pr view` error: an unreadable head ref was read as
# "not the integration branch" and the PR merged. fleetd's
# orchestration.run_auto_merge applies the same rules (it mirrors this file;
# see its docstring).
#
# Decision order (first match wins; every skip is fail-closed):
#   1. merge_blocked_reason (lib/branch-resolve.sh) non-empty → skip. That is
#      the same merge-authorization rule ticket-pr-review Step 6b applies:
#      AUTONOMY other than auto/semi-auto, or any epic MERGE_POLICY, requires
#      a human merge. AUTONOMY must additionally be auto or semi-auto here —
#      an unset AUTONOMY never auto-merges from the router (whatever mode
#      the log records). The log is passed
#      to it, so a log that records a stricter mode than AUTONOMY wins
#      (AUTONOMY in the env file is the requested mode, not the effective one).
#      An acceptance criterion an assumption changed, or assumptions that
#      cannot be read, is `assumption-changed-ac: …` there too
#      (agent-assumed-questions D7, merge_assumption_reason).
#   2. COMPLEXITY must be `simple`, in auto and semi-auto alike — or
#      `complex` when merge_complex_allowed (lib/branch-resolve.sh) agrees:
#      mode exactly `auto` (AUTONOMY and the log's effective mode) and the
#      latest outcome label `Smooth` (auto-mode-no-complexity-hold, D6). It is
#      the predicate merge_blocked_reason applies for ticket-pr-review (#903);
#      here it is called directly, so the skip stays silent.
#   3. The latest META|outcome-label|info| must read `Smooth`.
#   3b. The latest PR-REVIEW|pr-review terminal must be done|OK, AND
#      phase-route.sh, re-run here on the log, must route OK from a parsed
#      PHASE_RESULT (not no-diff, not missing) — PR_REVIEW_NOT_OK.
#   4. A PR number must be recorded (PR-REVIEW|checkout-pr|done|<n>), and the
#      whole message must be that number (`#<n>` tolerated) — PR_NUMBER_INVALID.
#      The ticket branch must be recorded (META|branch-context ticket=, else
#      TICKET_BRANCH from the env file) — TICKET_BRANCH_UNRECORDED.
#   5. The PR head ref must be readable (PR_HEAD_UNREADABLE), differ from
#      INTEGRATION_BRANCH when one is set (INTEGRATION_PR_GUARD), and equal
#      the ticket branch (PR_HEAD_MISMATCH). Every miss skips, never merges.
#   5a. The reviewed commit (merge-at-reviewed-commit, design D4): the head
#      commit and base of step 5's read must be those the passing review
#      recorded (merge_reviewed_check, lib/branch-resolve.sh).
#      REVIEWED_HEAD_MOVED, REVIEWED_BASE_MOVED, REVIEWED_COMMIT_UNRECORDED:
#      exit 5, the router sends the ticket back to review (no person).
#      REVIEWED_HEAD_UNREADABLE: skip. `warn-merge` (D1 option A, this
#      release only: the log has no META|pr-reviewed line at all) merges at
#      the live head and writes, after the merge,
#        META|merge-rule|warn|reviewed-commit-unrecorded: merged at the live head
#   5c. CI for that commit (D5, _am_checks): Step 6b's rule. Checks that
#      still run are read again every 30 s up to AUTO_MERGE_CHECKS_WAIT_SEC
#      (default 900), with the head: one that moved is exit 5. Still running
#      at the end: CHECKS_PENDING; failed: CHECKS_FAILING (EPIC_CHECKS_FAILING
#      for an epic child); unreadable: CHECKS_UNREADABLE (EPIC_...).
#   5d. Right before the merge (_am_still_bound), and after each wait of
#      5c: one fresh read of the head commit and the base together. A head
#      other than the reviewed commit is REVIEWED_HEAD_MOVED, a base other
#      than the one 5a validated (the epic branch, for an epic child) is
#      REVIEWED_BASE_MOVED: exit 5. --match-head-commit binds the head only.
#   6. gh pr merge <n> --squash --match-head-commit <that commit>, never
#      --auto (which queues a merge at whatever head is there later).
# Epic children (auto-mode-epic-child-merge, D4): step 0, before step 1,
# asks merge_epic_child_check (lib/branch-resolve.sh), which reads every pull
# request's base and head from GitHub once. When it holds (auto mode, a pull
# request into the epic branch the epic manifest names, head the ticket
# branch), steps 2 and 3 are not asked and step 5 uses that head read; every
# other step runs as before. A fork's pull request (isCrossRepository not
# false) never holds the rule. Before the merge, step 5b (_am_epic_gate)
# skips when Step 6b's latest merge decision is `done|blocked:` and when no
# head commit was read; CI is step 5c's, as for every pull request. Only
# after the merge it writes
#   META|merge-rule|info|epic-child: base=<E> class=<c> outcome=<o>
# With control facts on, step 1 skips it: fleetd merges an epic child.
# A ticket with pull requests in several repositories (#1075): after step 4
# pr-set-merge.sh checks and merges all of them in place of steps 5 and 6.
# --set-only: such a ticket only; any other is skipped with nothing logged.
# The router calls it once more before its last step, for checks that were
# still running and for a set that is merged in part.
#
# Inputs: flags win over the agent env file ($(ticket_tmp_dir)/ticket-auto-<TID>-env.sh,
# or --env-file), which wins over the process environment. The env file is
# read as text (ticket_env_read, ticket-tmp.sh): only `export NAME="value"`
# lines for the names in _AM_ENV_NAMES count, and nothing in it is run. COMPLEXITY is not
# in the env file — the router passes detect-resume's value via --complexity.
#
# Output (stdout): AUTO_MERGE=merged|skipped|failed and AUTO_MERGE_REASON=...
# Exit codes: 0 merged (or would merge, with --dry-run); 3 skipped;
#             4 `gh pr merge` failed (soft — the caller continues);
#             5 not at the reviewed commit (step 5a, 5c, or pr-set-merge.sh
#               exit 6): the router writes META|rereview and reviews again;
#             2 usage.
#
# Log lines written: META|pr-auto-merge|skip|<reason> for the policy skip,
# the integration guard, the unreadable head ref, the step-4/5 identity
# codes and the step-5a/5c codes above; META|pr-auto-merge|done|<n>
# on a merge. Plain eligibility skips (complexity, outcome, no PR) are silent,
# as they were before.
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
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_AM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The names this script, the libraries it sources (branch-resolve.sh and what
# that sources: config.sh, log-dir.sh, linear-api.sh, planned-ticket-check.sh,
# planner-context-extract.sh, branch-directive-check.sh, manifest-read.sh,
# autonomy.sh; phase-route.sh; ticket-tmp.sh) and its child processes (gh,
# jq, grep, sed) read out of the ticket env file. Found by tracing every
# name spawn_write_env writes through those files; the env file's other
# names (test commands, URLs of the app, recording fields, WORKTREE_ROOT, ...)
# are read by none of them and are no longer set or exported here.
# TICKET_ID (0.227.0): branch-resolve.sh runs assumed-question.sh, whose
# --log-demoted path runs plog.sh, which reads it (merge-check never logs).
# lib/tests/test-auto-merge-env-diff.sh fails when one of those files starts
# to read a name that is not in this list.
# BRANCH_SOURCE and TICKET_ENV (0.228.0): env-branches.sh, through
# branch-resolve.sh, picks each repo's base from them (environment-branches).
_AM_ENV_NAMES="REPOS_ROOT UAT_URL BASE_BRANCH INTEGRATION_BRANCH TICKET_BRANCH UAT_POLICY AUTONOMY MERGE_POLICY TAP_LOG TICKET_ID BRANCH_SOURCE TICKET_ENV CLAUDE_PLUGIN_ROOT"

_am_usage() {
  echo "Usage: auto-merge.sh [--complexity C] [--autonomy A] [--merge-policy P] [--integration-branch B] [--env-file F] [--dry-run] [--set-only] <TICKET-ID> <LOG-FILE>" >&2
  exit 2
}

_am_log() {
  [ -n "$_AM_LOG" ] || return 0
  # The message may carry values read from GitHub: a `|`, CR or LF in it
  # could forge a log field or a whole line, so none reaches the log.
  local msg="${2//|//}"
  msg="${msg//$'\r'/ }"
  msg="${msg//$'\n'/ }"
  wz_append "$_AM_LOG" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|pr-auto-merge|$1|$msg" 2>/dev/null || true
}

# _am_ref <value> — a branch name read from GitHub as the log shows it: the
# value when it is a plain ref name, else `(invalid)`; `(unread)` when empty.
_am_ref() {
  if [ -z "${1:-}" ]; then
    printf '(unread)'
  elif [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; then
    printf '%s' "$1"
  else
    printf '(invalid)'
  fi
}

# _am_sha12 <value> — the first 12 characters of a commit read from GitHub,
# or `(invalid)` when it is not 40 lowercase hex.
_am_sha12() {
  if [[ "${1:-}" =~ ^[0-9a-f]{40}$ ]]; then printf '%s' "${1:0:12}"; else printf '(invalid)'; fi
}

# _am_epic_gate <pr> <repo|""> <head oid> — what an epic child's merge
# needs besides the rule (rc 0), else logs the skip and prints the result
# (rc 1):
#   EPIC_MERGE_BLOCKED   Step 6b's latest merge decision is `done|blocked:`
#   EPIC_HEAD_UNREADABLE no head commit to tie the merge to
# CI is _am_checks', as for every pull request.
_am_epic_gate() {
  local pr="$1" oid="$3" last=""
  if wz_view "$_AM_LOG"; then
    last=$(awk -F'|' '$2 == "PR-REVIEW" && $3 == "merge-decision" { l = $4 "|" $5 } END { print l }' "$_WZ_PATH" 2>/dev/null) || last=""
  else
    last="unreadable"
  fi
  case "$last" in
  unreadable | "done|blocked:"*)
    _am_log skip "EPIC_MERGE_BLOCKED: the PR review merge decision for ${pr} is blocked or unreadable, not auto-merging"
    _am_out skipped "PR ${pr} merge decision is blocked"
    return 1
    ;;
  esac
  if ! [[ "$oid" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    _am_log skip "EPIC_HEAD_UNREADABLE: no head commit read for PR ${pr}, not auto-merging"
    _am_out skipped "PR ${pr} head commit unreadable"
    return 1
  fi
  return 0
}

# _am_head_pair <pr> <repo|""> — `<head commit> <base>` of the pull
# request, both from one read made now.
_am_head_pair() {
  local -a args=(pr view "$1")
  [ -z "$2" ] || args+=(--repo "$2")
  GH_PROMPT_DISABLED=1 GH_PAGER=cat gh "${args[@]}" --json headRefOid,baseRefName \
    --jq '"\(.headRefOid) \(.baseRefName)"' </dev/null 2>/dev/null
}

# _am_still_bound <pr> <repo|""> <commit> <base> — a fresh read of the head
# commit and the base together: rc 0 when both are still the ones step 5a
# validated (for an epic child that base is the epic branch), else the skip
# is logged and printed and rc 5 (back to review). An unreadable answer is
# REVIEWED_HEAD_MOVED too: nothing that was not judged is merged.
_am_still_bound() {
  local pr="$1" repo="$2" bound="$3" base="$4" now oid nbase
  now=$(_am_head_pair "$pr" "$repo") || now=""
  oid="${now%% *}" nbase="${now#* }"
  [ "$now" != "$oid" ] || nbase=""
  if [ "$oid" != "$bound" ]; then
    _am_log skip "REVIEWED_HEAD_MOVED: PR ${pr} head $(_am_sha12 "$oid") is not the reviewed commit ${bound:0:12}, not auto-merging"
    _am_out skipped "REVIEWED_HEAD_MOVED"
    return 5
  fi
  if [ "$nbase" != "$base" ]; then
    _am_log skip "REVIEWED_BASE_MOVED: PR ${pr} base $(_am_ref "$nbase") is not the reviewed base $(_am_ref "$base"), not auto-merging"
    _am_out skipped "REVIEWED_BASE_MOVED"
    return 5
  fi
  return 0
}

# _am_checks <pr> <repo|""> <reviewed commit> <base> <prefix> — CI for the commit
# about to be merged (design D5), by Step 6b's rule (merge_checks_read;
# "no checks reported" passes). rc 0: merge. Checks that still run are
# read again every 30 s, up to AUTO_MERGE_CHECKS_WAIT_SEC (default 900;
# 0 = no wait), and the head commit and base with them (_am_still_bound):
# one that moved is exit 5 (back to review). Else the skip is logged and printed, rc 3:
#   <prefix>CHECKS_FAILING     a check failed or was cancelled
#   <prefix>CHECKS_UNREADABLE  gh failed or its answer is not a JSON array
#   CHECKS_PENDING             still running at the end of the wait
# <prefix> is `EPIC_` for an epic child (its codes before this change).
_am_checks() {
  local pr="$1" repo="$2" bound="$3" base="$4" pfx="$5" limit="${AUTO_MERGE_CHECKS_WAIT_SEC:-900}" waited=0 step pend
  [[ "$limit" =~ ^[0-9]{1,6}$ ]] || limit=900
  while :; do
    MERGE_CHECKS=unreadable
    if declare -f merge_checks_read >/dev/null 2>&1; then
      merge_checks_read "$repo" "$pr"
    fi
    # gh exits 8 while checks run and 1 when one failed; the JSON still says
    # which (as pr-set-merge.sh reads it).
    if [ "$MERGE_CHECKS" = unreadable ] && jq -es 'length == 1 and (.[0] | type == "array")' \
      >/dev/null 2>&1 <<<"$MERGE_CHECKS_JSON"; then
      MERGE_CHECKS=blocking
    fi
    case "$MERGE_CHECKS" in
    pass | none) return 0 ;;
    unreadable)
      _am_log skip "${pfx}CHECKS_UNREADABLE: PR ${pr} checks could not be read, not auto-merging"
      _am_out skipped "PR ${pr} checks could not be read"
      return 3
      ;;
    esac
    pend=$(jq -r '[.[] | (.bucket // "") | select(IN("pass", "skipping") | not)] | all(. == "pending")' \
      <<<"$MERGE_CHECKS_JSON" 2>/dev/null) || pend=false
    if [ "$pend" != true ]; then
      _am_log skip "${pfx}CHECKS_FAILING: PR ${pr} has failing checks, not auto-merging"
      _am_out skipped "PR ${pr} has failing checks"
      return 3
    fi
    if [ "$waited" -ge "$limit" ]; then
      _am_log skip "CHECKS_PENDING: PR ${pr} checks are still running after ${waited}s, not auto-merging"
      _am_out skipped "PR ${pr} checks are still running"
      return 3
    fi
    step=30
    [ $((limit - waited)) -ge "$step" ] || step=$((limit - waited))
    sleep "$step"
    waited=$((waited + step))
    _am_still_bound "$pr" "$repo" "$bound" "$base" || return $?
  done
}

# _am_epic_line <epic branch> — the record of a merge under the epic-child
# rule (fixed words only; the branch passed the rule's name check).
_am_epic_line() {
  [ -n "${1:-}" ] && [ -n "$_AM_LOG" ] || return 0
  wz_append "$_AM_LOG" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|merge-rule|info|epic-child: base=$1 class=${MERGE_EPIC_CHILD_CLASS:-unknown} outcome=${MERGE_EPIC_CHILD_OUTCOME:-unknown}" 2>/dev/null || true
}

_am_out() {
  echo "AUTO_MERGE=$1"
  echo "AUTO_MERGE_REASON=$2"
}

# _am_env_tickets <tid> [<owner/repo>#<n>] — after a merge (never a dry
# run): the held environment tickets of a merge into an environment repo's
# work branch (environment-branches D5, lib/env-tickets.sh). Bounded; its
# result changes nothing here.
_am_env_tickets() {
  local args=()
  [ -n "$_AM_LOG" ] && [ -f "$_AM_DIR/env-tickets.sh" ] || return 0
  [ -z "${2:-}" ] || args=(--pr "$2")
  timeout 120 bash "$_AM_DIR/env-tickets.sh" run "$1" --log-file "$_AM_LOG" "${args[@]}" >&2 </dev/null || true
}

# _am_last_msg <log> <prefix> — field 5.. of the last line containing prefix.
_am_last_msg() {
  wz_view "$1" || return 0
  grep -F -- "$2" "$_WZ_PATH" 2>/dev/null | tail -1 |
    awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}' || true
}

main() {
  local f_complexity="" f_autonomy="" f_policy="" f_integration="" env_file="" dry_run=0 set_only=0
  local set_c=0 set_a=0 set_p=0 set_i=0
  while [ $# -gt 0 ]; do
    case "$1" in
    --complexity | --autonomy | --merge-policy | --integration-branch | --env-file)
      [ $# -ge 2 ] || _am_usage
      case "$1" in
      --complexity) f_complexity="$2" set_c=1 ;;
      --autonomy) f_autonomy="$2" set_a=1 ;;
      --merge-policy) f_policy="$2" set_p=1 ;;
      --integration-branch) f_integration="$2" set_i=1 ;;
      --env-file) env_file="$2" ;;
      esac
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    --set-only)
      set_only=1
      shift
      ;;
    --)
      shift
      break
      ;;
    -*) _am_usage ;;
    *) break ;;
    esac
  done
  [ $# -eq 2 ] || _am_usage
  local tid="$1"
  _AM_LOG="$2"
  [ -n "$tid" ] && [ -n "$_AM_LOG" ] || _am_usage

  # Precedence: process env < env file < flags.
  # The default env file is trusted only as ticket-tmp.sh judges it (#619);
  # an explicit --env-file is the caller's own choice.
  if [ -z "$env_file" ]; then
    # shellcheck source=ticket-tmp.sh
    source "$_AM_DIR/ticket-tmp.sh" 2>/dev/null || true
    env_file=$(ticket_tmp_path "$tid" env.sh 2>/dev/null) || env_file=""
    if [ -n "$env_file" ] && [ -e "$env_file" ] && ! ticket_tmp_trusted "$env_file"; then
      echo "auto-merge: ignoring untrusted env file $env_file" >&2
      env_file=""
    fi
  fi
  # The env file is read as text, never sourced (control-trust-audit): only
  # `export NAME="value"` lines for the names in _AM_ENV_NAMES are taken, set
  # and exported; any other line is ignored and nothing in the file runs. An
  # env file that is there and cannot be read (no reader: ticket-tmp.sh is
  # missing or older; or the read fails) is a skip, never a merge judged
  # without the file's MERGE_POLICY.
  if [ -n "$env_file" ] && [ -f "$env_file" ]; then
    # shellcheck source=ticket-tmp.sh
    declare -f ticket_env_read >/dev/null 2>&1 || source "$_AM_DIR/ticket-tmp.sh" 2>/dev/null || true
    if declare -f ticket_env_read >/dev/null 2>&1; then
      # shellcheck disable=SC2086
      if ! ticket_env_read "$env_file" $_AM_ENV_NAMES; then
        _am_out skipped "env file not readable"
        return 3
      fi
    else
      echo "auto-merge: ticket_env_read unavailable (ticket-tmp.sh); env file $env_file not read" >&2
      _am_out skipped "env file reader unavailable"
      return 3
    fi
  fi
  [ "$set_c" = 1 ] && COMPLEXITY="$f_complexity"
  [ "$set_a" = 1 ] && AUTONOMY="$f_autonomy"
  [ "$set_p" = 1 ] && MERGE_POLICY="$f_policy"
  [ "$set_i" = 1 ] && INTEGRATION_BRANCH="$f_integration"

  # shellcheck source=branch-resolve.sh
  source "$_AM_DIR/branch-resolve.sh" 2>/dev/null || true
  if ! declare -f merge_blocked_reason >/dev/null 2>&1; then
    _am_out skipped "merge_blocked_reason unavailable"
    return 3
  fi

  # The pull requests of a multi-repo ticket; empty for any other.
  local refs=""
  if declare -f ticket_pipeline_pr_refs >/dev/null 2>&1; then
    refs=$(ticket_pipeline_pr_refs "$_AM_LOG") || {
      _am_out skipped "pipeline log not readable"
      return 3
    }
  fi
  if [ "$set_only" = 1 ] && [ -z "$refs" ]; then
    _am_out skipped "not a multi-repo ticket"
    return 3
  fi

  # 0. The epic-child rule (auto-mode-epic-child-merge, D4), asked here in
  # this shell: it reads every pull request's base and head from GitHub
  # once (cached; step 5 reuses the head read), and merge_blocked_reason
  # below inherits its memo. Under it steps 2 and 3 are not asked.
  local epic=""
  if declare -f merge_epic_child_check >/dev/null 2>&1 &&
    merge_epic_child_check "$tid" "$_AM_LOG" ""; then
    epic="$MERGE_EPIC_CHILD_BASE"
  fi

  # 1. Merge authorization — the shared rule.
  local blocked
  # --skip-complexity: step 2 below checks complexity itself (a silent skip,
  # as fleetd's run_auto_merge does), so step 1 stays the policy rule only.
  blocked=$(AUTONOMY="${AUTONOMY:-}" MERGE_POLICY="${MERGE_POLICY:-}" merge_blocked_reason --skip-complexity --log-file "$_AM_LOG" "$tid") || blocked=""
  if [ -n "$blocked" ]; then
    _am_log skip "MERGE_AUTHORIZATION: ${blocked}"
    _am_out skipped "$blocked"
    return 3
  fi
  case "${AUTONOMY:-}" in
  auto | semi-auto) ;;
  *)
    _am_out skipped "autonomy=${AUTONOMY:-unset}"
    return 3
    ;;
  esac

  # FLEET_CONTROL_FACTS on (control-recorded-facts slice 5, D9): fleetd's
  # own record of the ticket (lib/control-facts.sh, read by
  # branch-resolve.sh). Its class `complex` wins over --complexity; every
  # label it recorded must be Smooth; the pull request must be in its
  # verified set (step 4c). Unset: nothing is read.
  _merge_cf_load "$tid" "$_AM_LOG"
  [ "$_MERGE_CF_CLASS" != complex ] || COMPLEXITY=complex

  # 2 and 3 are not asked for an epic child under the rule (step 0).
  if [ -z "$epic" ]; then
    # 2. Complexity. A complex ticket passes only on the shared predicate
    # (mode exactly auto + every recorded outcome Smooth); anything else that is not `simple`
    # skips, as before.
    case "${COMPLEXITY:-}" in
    simple) ;;
    complex)
      if ! declare -f merge_complex_allowed >/dev/null 2>&1 ||
        ! merge_complex_allowed "${AUTONOMY:-}" "$_AM_LOG" "$tid"; then
        _am_out skipped "complexity=complex"
        return 3
      fi
      ;;
    *)
      _am_out skipped "complexity=${COMPLEXITY:-unset}"
      return 3
      ;;
    esac

    # 3. Outcome label (never the IMPLEMENT terminal line).
    local outcome
    outcome=$(_am_last_msg "$_AM_LOG" '|META|outcome-label|info|')
    if [ "$outcome" != "Smooth" ]; then
      _am_out skipped "outcome=${outcome:-unrecorded}"
      return 3
    fi
    _merge_cf_load "$tid" "$_AM_LOG"
    if [ -n "$_MERGE_CF_BAD" ]; then
      _am_out skipped "outcome=${_MERGE_CF_BAD}"
      return 3
    fi
  fi

  # 3b. The latest PR-REVIEW|pr-review terminal must be `done|OK`. That line
  # is spawn_agent_post's, routed from the parsed PHASE_RESULT
  # (lib/phase-route.sh, seam audit Track 0.2) — a missing or invalid review
  # verdict reads BLOCK there, so it can never reach a merge here.
  local review
  wz_view "$_AM_LOG" || true # refused: no review verdict, so no merge
  review=$(grep -E '^[^|]*\|PR-REVIEW\|pr-review\|(done|fail)\|' "$_WZ_PATH" 2>/dev/null | tail -1 |
    cut -d'|' -f4-) || review=""
  case "$review" in
  "done|OK"*) ;;
  *)
    _am_log skip "PR_REVIEW_NOT_OK: latest PR review terminal is not done|OK, not auto-merging"
    _am_out skipped "PR review verdict is not OK"
    return 3
    ;;
  esac
  # …and the route itself is re-derived here rather than trusted from that
  # line: OK from a parsed PHASE_RESULT only. A no-diff route has no PR to
  # merge, and any other source is not a review verdict.
  local route=""
  # shellcheck source=phase-route.sh
  source "$_AM_DIR/phase-route.sh" 2>/dev/null && route=$(phase_route PR-REVIEW "$_AM_LOG" 2>/dev/null) || route=""
  if ! grep -qx 'ROUTE_VERDICT=OK' <<<"$route" || ! grep -qx 'ROUTE_SOURCE=phase-result' <<<"$route"; then
    _am_log skip "PR_REVIEW_NOT_OK: PR review route is not OK from a parsed PHASE_RESULT ($(sed -n 's/^ROUTE_SOURCE=//p' <<<"$route")), not auto-merging"
    _am_out skipped "PR review route is not OK"
    return 3
  fi

  # 4. PR number — resolved BEFORE the integration guard. The checkout-pr
  # line is agent-written, so its whole message must be the number (an
  # optional leading `#` and surrounding blanks tolerated). Prose such as
  # "12 (see also #34)" used to yield its first number; now it refuses.
  local pr_raw pr_num
  pr_raw=$(_am_last_msg "$_AM_LOG" '|PR-REVIEW|checkout-pr|done|')
  if [ -z "$pr_raw" ]; then
    _am_out skipped "no PR number recorded"
    return 3
  fi
  pr_num=$(printf '%s' "$pr_raw" | sed -E 's/^[[:space:]]*#?//; s/[[:space:]]+$//')
  if ! [[ "$pr_num" =~ ^[0-9]+$ ]]; then
    _am_log skip "PR_NUMBER_INVALID: checkout-pr message is not a PR number, not auto-merging"
    _am_out skipped "PR number not numeric"
    return 3
  fi

  # 4b. The ticket's recorded branch (META|branch-context ticket=, written
  # once by ticket-preamble.sh, else TICKET_BRANCH from the env file). The
  # PR's head must equal it — no recorded branch means nothing to compare
  # against, so no merge.
  local ticket_branch
  # Refused: a recorded branch may be there. Never the environment's instead.
  if ! wz_view "$_AM_LOG"; then
    _am_out skipped "pipeline log not readable"
    return 3
  fi
  ticket_branch=$(grep '^[^|]*|META|branch-context|info|' "$_WZ_PATH" 2>/dev/null | tail -1 |
    awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}' |
    tr ';' '\n' | sed -n 's/^ticket=//p' | head -1) || ticket_branch=""
  [ -n "$ticket_branch" ] || ticket_branch="${TICKET_BRANCH:-}"
  if [ -z "$ticket_branch" ]; then
    _am_log skip "TICKET_BRANCH_UNRECORDED: no ticket branch recorded, not auto-merging ${pr_num}"
    _am_out skipped "no ticket branch recorded"
    return 3
  fi

  # Repo scope: the repository the log records for this same PR
  # (ticket_pipeline_pr_repo). A log that names more than one repository and
  # does not say which one holds this PR is a missing input: with no --repo,
  # gh would merge in whichever repository this process stands in.
  local repo_args=() ref=""
  if declare -f ticket_pipeline_pr_repo >/dev/null 2>&1; then
    ref=$(ticket_pipeline_pr_repo "$_AM_LOG" "$pr_num") || ref=""
    case "${ref%%$'\t'*}" in
    one) repo_args=(--repo "${ref#*$'\t'}") ;;
    ambiguous)
      _am_log skip "MERGE_INPUT_MISSING: repo, not auto-merging"
      _am_out skipped "repository of PR ${pr_num} not recorded"
      return 3
      ;;
    esac
  fi

  # 4c. FLEET_CONTROL_FACTS on (slice 5, D9): the pull request must be one
  # fleetd verified itself (head and base against its branch record). Not
  # in CONTROL_PRS, no repository to pair it with, or no facts to say: no
  # merge call, no pause; a person merges.
  _merge_cf_load "$tid" "$_AM_LOG"
  if [ "$_MERGE_CF" != "off" ] && { [ "${ref%%$'\t'*}" != one ] ||
    [ "$_MERGE_CF" != ok ] || ! _merge_cf_pr_listed "${ref#*$'\t'}" "$pr_num"; }; then
    _am_log skip "PR_UNVERIFIED: PR ${pr_num} is not in fleetd's verified set, not auto-merging"
    _am_out skipped "PR ${pr_num} not verified by fleetd"
    return 3
  fi

  # 4d. Several repositories: all of them, or none when one fails a check.
  if [ -n "$refs" ]; then
    local set_out set_rc=0 set_reason set_args=()
    [ "$dry_run" = 0 ] || set_args=(--dry-run)
    set_out=$(bash "$_AM_DIR/pr-set-merge.sh" --log-file "$_AM_LOG" --pr "${ref#*$'\t'}:${pr_num}" \
      --head "$ticket_branch" --integration "${INTEGRATION_BRANCH:-}" "${set_args[@]}" "$tid") || set_rc=$?
    set_reason=$(sed -n 's/^SET_REASON=//p' <<<"$set_out")
    case "$set_rc" in
    0)
      # Merged before this call: logged once, so that a resume does not come
      # back for a set that was left open and is merged since.
      if [ "$dry_run" = 0 ]; then
        if grep -qx 'SET_RESULT=merged' <<<"$set_out" ||
          { wz_view "$_AM_LOG" && awk -F'|' '$2 == "META" && $3 == "pr-auto-merge" { l = $4 "|" $5 } END { exit l !~ /^skip[|]MERGE_SET_/ }' "$_WZ_PATH"; }; then
          _am_epic_line "$epic"
          _am_log "done" "$pr_num"
        fi
        _am_env_tickets "$tid"
      fi
      _am_out merged "$set_reason"
      return 0
      ;;
    4)
      _am_log skip "MERGE_SET_PARTIAL: $set_reason"
      _am_out failed "$set_reason"
      return 4
      ;;
    6)
      # A pull request of the set is not at the commit its review recorded:
      # back to review (merge-at-reviewed-commit, D6). The reason starts
      # with the code.
      _am_log skip "${set_reason:-REVIEWED_HEAD_MOVED: a pull request of the set moved}, not auto-merging"
      _am_out skipped "${set_reason:-REVIEWED_HEAD_MOVED}"
      return 5
      ;;
    esac
    _am_log skip "MERGE_SET_BLOCKED: ${set_reason:-the pull requests could not be checked}"
    _am_out skipped "${set_reason:-the pull requests could not be checked}"
    return 3
  fi

  # 5. Head ref — always read, fail closed. First the integration-PR guard,
  # then the PR must be this ticket's own (head == recorded ticket branch).
  local head rc=0 epic_oid="" live_oid="" live_base="" live=""
  if [ -n "$epic" ]; then
    # The head the rule read in step 0 (no second gh call). The pair must be
    # one the rule read, else this is not the pull request it judged.
    local epic_pair="${pr_num}"
    if [ "${ref%%$'\t'*}" = one ]; then
      epic_pair="${ref#*$'\t'}:${pr_num}"
    else
      epic_pair=":${pr_num}"
    fi
    if grep -qxF -- "$epic_pair" <<<"$_MEC_PRS" && _mec_pr_read "${epic_pair%:*}" "$pr_num"; then
      head="$_MEC_HEAD"
      epic_oid="$_MEC_HEAD_OID"
      live_oid="$_MEC_HEAD_OID" live_base="$_MEC_BASE"
    else
      rc=1
    fi
  else
    # One read: the head ref, and the head commit and base the reviewed
    # commit is checked against (merge-at-reviewed-commit, D4).
    live=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat gh pr view "$pr_num" "${repo_args[@]}" --json headRefName,headRefOid,baseRefName 2>/dev/null) || rc=$?
    head=$(jq -r '.headRefName // empty' <<<"$live" 2>/dev/null) || head=""
    live_oid=$(jq -r '.headRefOid // empty' <<<"$live" 2>/dev/null) || live_oid=""
    live_base=$(jq -r '.baseRefName // empty' <<<"$live" 2>/dev/null) || live_base=""
  fi
  if [ "$rc" -ne 0 ] || [ -z "$head" ]; then
    _am_log skip "PR_HEAD_UNREADABLE: could not read PR ${pr_num} head ref, not auto-merging"
    _am_out skipped "could not read PR ${pr_num} head ref"
    return 3
  fi
  if [ -n "${INTEGRATION_BRANCH:-}" ] && [ "$head" = "$INTEGRATION_BRANCH" ]; then
    _am_log skip "INTEGRATION_PR_GUARD: ${pr_num} is integration PR, not auto-merging"
    _am_out skipped "${pr_num} is an integration PR"
    return 3
  fi
  if [ "$head" != "$ticket_branch" ]; then
    _am_log skip "PR_HEAD_MISMATCH: PR ${pr_num} head $(_am_ref "$head") is not the ticket branch ${ticket_branch}, not auto-merging"
    _am_out skipped "PR ${pr_num} head is not the ticket branch"
    return 3
  fi

  # 5a. The reviewed commit (merge-at-reviewed-commit, design D4): the live
  # head and base of the read above must be those the passing review
  # recorded. A moved head or base, or no record, goes back to review
  # (exit 5); a head commit that could not be read is a plain skip.
  local rv="REVIEWED_HEAD_UNREADABLE" rec="" repo_name=""
  [ "${ref%%$'\t'*}" != one ] || repo_name="${ref#*$'\t'}"
  if declare -f merge_reviewed_check >/dev/null 2>&1; then
    rv=$(merge_reviewed_check "$_AM_LOG" "$repo_name" "$pr_num" "$live_oid" "$live_base" "$tid")
    rec=$(reviewed_commit "$_AM_LOG" "$repo_name" "$pr_num" 2>/dev/null) || rec=""
  fi
  case "$rv" in
  ok | warn-merge) ;;
  REVIEWED_HEAD_UNREADABLE)
    _am_log skip "REVIEWED_HEAD_UNREADABLE: PR ${pr_num} head commit could not be read, not auto-merging"
    _am_out skipped "PR ${pr_num} head commit unreadable"
    return 3
    ;;
  *)
    # The words name what differs (fixed text, a commit and branch names
    # that passed their checks; fleetd's _reviewed_reason is the twin).
    local why="head $(_am_sha12 "$live_oid") is not the reviewed commit ${rec:0:12}${rec:+ on }$(_am_ref "${rec#* }")"
    case "$rv" in
    REVIEWED_COMMIT_UNRECORDED) why="no commit recorded by the latest review" ;;
    REVIEWED_BASE_MOVED) why="base $(_am_ref "$live_base") is not the reviewed base $(_am_ref "${rec#* }")" ;;
    REVIEWED_HEAD_MOVED)
      # The record is the live pair: fleetd's own read after the review
      # (CONTROL_REVIEWED, control facts on) is what differs.
      [ "$rec" != "$live_oid $live_base" ] ||
        why="head $(_am_sha12 "$live_oid") is not the commit fleetd read after the review"
      ;;
    esac
    [ "$rv" = REVIEWED_COMMIT_UNRECORDED ] && why=": ${why}" || why=" ${why}"
    _am_log skip "${rv}: PR ${pr_num}${why}, not auto-merging"
    _am_out skipped "$rv"
    return 5
    ;;
  esac

  # 5b. Epic child: steps 2 and 3 were skipped, so this path checks what
  # Step 6b checks before its own merge: no blocked merge decision of
  # Step 6b and a head commit to tie the merge to.
  if [ -n "$epic" ]; then
    _am_epic_gate "$pr_num" "${epic_pair%:*}" "$epic_oid" || return 3
  fi

  # 5c. CI for that commit (design D5): read now, waiting for checks that
  # still run, and merged now or not at all.
  local checks_rc=0
  _am_checks "$pr_num" "$repo_name" "$live_oid" "$live_base" "${epic:+EPIC_}" || checks_rc=$?
  [ "$checks_rc" = 0 ] || return "$checks_rc"

  if [ "$dry_run" = 1 ]; then
    _am_out merged "dry-run: would merge ${pr_num}"
    return 0
  fi

  # 5d. Once more right before the merge: the head and the base, read
  # together, are still the ones validated in 5a. --match-head-commit binds
  # the head only; a base changed after the review is caught here.
  _am_still_bound "$pr_num" "$repo_name" "$live_oid" "$live_base" || return $?

  # 6. Merge (soft failure), now or not at all: never --auto, which only
  # queues a merge GitHub makes later at whatever head is there, and only at
  # the reviewed commit (--match-head-commit): GitHub refuses a head that
  # moved after the check, and the lines after it mean merged.
  if GH_PROMPT_DISABLED=1 GH_PAGER=cat gh pr merge "$pr_num" "${repo_args[@]}" --squash \
    --match-head-commit "$live_oid" >/dev/null 2>&1; then
    # D1 option A (this release only): a log with no record.
    [ "$rv" != warn-merge ] || merge_reviewed_warn "$_AM_LOG"
    _am_epic_line "$epic"
    _am_log "done" "$pr_num"
    _am_env_tickets "$tid" "${repo_name:+${repo_name}#${pr_num}}"
    _am_out merged "merged ${pr_num}"
    return 0
  fi
  _am_out failed "gh pr merge ${pr_num} failed (head ${live_oid:0:12})"
  return 4
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  _AM_LOG=""
  rc=0
  main "$@" || rc=$?
  exit "$rc"
fi
