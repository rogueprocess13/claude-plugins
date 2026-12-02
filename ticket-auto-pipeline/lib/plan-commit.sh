#!/usr/bin/env bash
# plan-commit.sh — the router's commit of a ticket's OpenSpec plan into the
# tickets repo (GitHub #912; the durability rule is #363).
#
# Usage (from the tickets repo root):
#   plan-commit.sh <TICKET-ID> [--log-file F]
#
# Run by the router before the entry gate (dispatch-table STEP_2_5
# pre_dispatch): the manual router from SKILL.md STEP_2_5, fleetd through
# orchestration.run_step_orchestration with the project dir as cwd. It used
# to run inside appraise-exec-coherence.sh, in the EXEC agent, which may not
# commit: agents skipped it and checked coherence by hand, and the plan
# stayed untracked. The commit belongs to deterministic router code.
#
# It changes no plan file: plan-binding.sh hashes the files on disk, so a
# commit before or after a person's approval leaves the binding as it was.
#
# The ticket's change dir (ticket-dir.sh change-dir, whole-ID match):
#   none       → PLAN_COMMIT=none, nothing logged (simple-fix tickets)
#   several    → PLAN_COMMIT=ambiguous and
#                META|gate-warn|warn|OPENSPEC_ARTIFACT_COMMIT — ambiguous ...
#   one        → openspec-tracking-check.sh commit <dir> <TID>, then
#                META|gate-warn|info|OPENSPEC_ARTIFACT_COMMIT — rc=<rc> dir=<dir>
#                (warn on a failed commit), or under a tickets root that is
#                not a git repo (#763)
#                META|gate-warn|info|OPENSPEC_ARTIFACT_NOT_COMMITTED — ...
#                and the artifact-persisted heartbeat (hb-wrap.sh gate).
# Prints PLAN_COMMIT=<none|ambiguous|committed|noop|not-git|commit-failed>.
# Exit 0 always (a failed commit never halts; ticket-implement Step 5.5
# re-checks tracking), 2 usage.
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).

_PC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

pc_main() {
  local tid="" lf=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --log-file)
      # An unfilled "{LOG_FILE}" placeholder reads as absent.
      case "${2:-}" in "{"*"}" | "") ;; *) lf="$2" ;; esac
      shift 2 || shift
      ;;
    -*)
      echo "plan-commit.sh: unknown flag: $1" >&2
      return 2
      ;;
    *)
      if [ -n "$tid" ]; then
        echo "plan-commit.sh: unexpected argument: $1" >&2
        return 2
      fi
      tid="$1"
      shift
      ;;
    esac
  done
  if [ -z "$tid" ]; then
    echo "usage: plan-commit.sh <TICKET-ID> [--log-file F]" >&2
    return 2
  fi
  [ -z "$lf" ] || export LOG_FILE="$lf"

  local change_dir change_rc=0
  change_dir=$(bash "$_PC_DIR/ticket-dir.sh" change-dir "$tid" . 2>/dev/null) || change_rc=$?
  if [ "$change_rc" -eq 2 ]; then
    echo "PLAN_COMMIT=ambiguous"
    bash "$_PC_DIR/plog.sh" META gate-warn warn "OPENSPEC_ARTIFACT_COMMIT — ambiguous: several openspec change dirs match $tid; nothing committed" || true
    return 0
  fi
  if [ "$change_rc" -ne 0 ] || [ -z "$change_dir" ]; then
    echo "PLAN_COMMIT=none"
    return 0
  fi

  local commit_rc=0 commit_out status
  commit_out=$(bash "$_PC_DIR/openspec-tracking-check.sh" commit "$change_dir" "$tid") || commit_rc=$?
  [ -z "$commit_out" ] || echo "$commit_out"
  local level=warn
  [ "$commit_rc" -eq 0 ] && level=info
  case "$commit_out" in
  *OPENSPEC_COMMIT_STATUS=noop*) status=noop ;;
  *OPENSPEC_COMMIT_STATUS=committed*) status=committed ;;
  *OPENSPEC_COMMIT_STATUS=not-git*) status=not-git ;;
  *) status=commit-failed ;;
  esac
  echo "PLAN_COMMIT=$status"
  if [ "$status" = not-git ]; then
    bash "$_PC_DIR/plog.sh" META gate-warn info "OPENSPEC_ARTIFACT_NOT_COMMITTED — tickets root is not a git repo (supported layout) dir=$change_dir" || true
  else
    bash "$_PC_DIR/plog.sh" META gate-warn "$level" "OPENSPEC_ARTIFACT_COMMIT — rc=$commit_rc dir=$change_dir" || true
  fi
  local hb_status=ok
  [ "$commit_rc" -eq 0 ] || hb_status=warn
  bash "$_PC_DIR/hb-wrap.sh" gate "artifact-persisted" "$hb_status" "$status" \
    "{\"dir\":\"$change_dir\",\"rc\":\"$commit_rc\"}" 2>/dev/null || true
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  pc_main "$@"
  exit $?
fi
