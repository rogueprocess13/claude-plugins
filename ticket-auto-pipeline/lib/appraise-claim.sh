#!/usr/bin/env bash
# appraise-claim.sh — ticket-appraise Step 4: claim the ticket if nobody has,
# and record the complexity score as its own fact (GitHub #767).
#
# Usage:
#   appraise-claim.sh [--log-file F] <TICKET-ID> --complexity simple|complex
#   appraise-claim.sh [--log-file F] <TICKET-ID> --router
#
# Why this exists: Step 4 used to fire `appraise-start` unconditionally. Under
# /ticket-auto the router has already fired it before the appraise agent was
# spawned (dispatch-table.json STEP_1 pre_dispatch, complexity=simple as a
# placeholder), so every appraisal wrote two `appraise-started` records for
# one fact. flow.sh emits one event per invocation by design, so the fix is
# here, at the second caller.
#
#   1. Claim. The ticket is already claimed when its manifest stage is `Todo`
#      — the stage `appraise-start` itself sets. Only with no stage yet or at
#      `Backlog` (standalone /ticket-appraise) does this fire
#      `flow-run.sh <TID> appraise-start --data complexity=<C>`. A flow
#      failure is logged by flow-run.sh and is non-fatal, as before.
#      At any other stage (Approve, Ready, Review, UAT, Done, Canceled, an
#      unknown word) nothing is fired: the trigger starts at Backlog or Todo
#      (workflow.json `from`), flow.sh only warns on another stage, and a
#      re-appraisal must not move a ticket back to Todo. It prints
#      `CLAIMED=skipped` and writes one
#      `META|flow-warn|warn|appraise-start not fired: ...` line.
#      A claim that is not fired is still refused where flow.sh would have
#      refused the trigger. A tombstone stage (workflow.json
#      `tombstone_stages`: Canceled) writes nothing at all, no log line and
#      no score: `CLAIMED=failed`, `SCORED=failed`, and exit 14 with --router.
#      A caller the generation fence refuses (lib/fence-check.sh: 9 no token,
#      10 superseded) gets `CLAIMED=failed`, one `META|fence-guard|fail` line
#      and no warn line; with --router that code is the exit code.
#   2. Score. Always emits `complexity-scored {complexity}` to the outbox.
#      This is the authoritative complexity: `appraise-started.complexity` is
#      only what was known at claim time. Idempotency key
#      `{tid}:complexity-scored:{rev}:{complexity}`, rev being the manifest's
#      transition counter: re-running Step 4 inside one appraisal is a no-op,
#      a corrected score or a later re-appraisal (rev has moved) emits again.
#
# --router is the router's claim before the appraise agent is spawned
# (ticket-auto STEP_1, dispatch-table.json STEP_1 pre_dispatch), under the
# same stage rule: with no stage, at Backlog or at Todo it fires
# `appraise-start --data complexity=simple` and writes
# `META|ticket-claimed|info|<TID> claimed → Todo` (and the heartbeat gate
# record of that name); at any other stage it
# skips with the same warn line. No score is emitted. It prints only
# `CLAIMED=fired|skipped|failed`, and a failed trigger is the exit code
# (flow-run.sh's), so the router stops as it did.
#
# Prints CLAIMED=fired|already|skipped|failed and SCORED=emitted|failed.
# Exit codes: 0 done (flow / emit failures are non-fatal), 2 usage; with
# --router also flow-run.sh's code when the trigger failed.
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).

_AC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_ac_usage() {
  echo "Usage: appraise-claim.sh [--log-file F] <TICKET-ID> --complexity simple|complex | --router" >&2
  return 2
}

# _ac_tombstone <stage> — 0 when workflow.json lists the stage as final.
# With no workflow.json to read, the one stage that is final today.
_ac_tombstone() {
  local wf=""
  declare -f _events_resolve_workflow_json >/dev/null 2>&1 ||
    source "$_AC_DIR/events.sh" 2>/dev/null || true
  if declare -f _events_resolve_workflow_json >/dev/null 2>&1; then
    wf=$(_events_resolve_workflow_json 2>/dev/null) || wf=""
  fi
  if [ -n "$wf" ] && jq -e '.tombstone_stages | type == "array"' "$wf" >/dev/null 2>&1; then
    jq -e --arg s "$1" '.tombstone_stages | index($s) != null' "$wf" >/dev/null 2>&1
    return
  fi
  [ "$1" = "Canceled" ]
}

_ac_main() {
  local tid="" complexity="" router=0 log="${LOG_FILE:-${TAP_LOG:-}}"
  while [ $# -gt 0 ]; do
    case "$1" in
    --log-file | --complexity)
      [ $# -ge 2 ] || return 2
      case "$1" in
      --log-file)
        # An unsubstituted skill placeholder is not a path (flow-run.sh rule).
        case "$2" in "" | "{"*"}") ;; *) log="$2" ;; esac
        ;;
      --complexity) complexity="$2" ;;
      esac
      shift 2
      ;;
    --router)
      router=1
      shift
      ;;
    -*) return 2 ;;
    *)
      [ -z "$tid" ] || return 2
      tid="$1"
      shift
      ;;
    esac
  done
  [[ "$tid" =~ ^[A-Z]+-[0-9]+$ ]] || return 2
  if [ "$router" -eq 1 ]; then
    [ -z "$complexity" ] || return 2
    complexity="simple"
  fi
  case "$complexity" in simple | complex) ;; *) return 2 ;; esac

  declare -f get_ticket_manifest_field >/dev/null 2>&1 ||
    source "$_AC_DIR/manifest-read.sh" 2>/dev/null || true

  local stage=""
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    stage=$(get_ticket_manifest_field "$tid" stage 2>/dev/null) || stage=""
  fi

  # The stages appraise-start may start at: none yet, Backlog, and for the
  # router Todo (a second appraisal is claimed again; Step 4 reads Todo as
  # "the router claimed it").
  local claimed="already" fire=0 flow_rc=0
  case "$stage" in
  "" | Backlog) fire=1 ;;
  Todo) fire=$router ;;
  *) claimed="skipped" ;;
  esac
  if [ "$claimed" = "skipped" ]; then
    if _ac_tombstone "$stage"; then
      echo "appraise-claim: $tid is $stage; 'appraise-start' not applied. A cancelled ticket takes no further transition." >&2
      echo "CLAIMED=failed"
      [ "$router" -eq 1 ] || echo "SCORED=failed"
      [ "$router" -eq 1 ] || return 0
      return 14
    fi
    declare -f check_generation_fence >/dev/null 2>&1 ||
      source "$_AC_DIR/fence-check.sh" 2>/dev/null || true
    if declare -f check_generation_fence >/dev/null 2>&1; then
      check_generation_fence "$tid" "${FLEET_GENERATION:-}" "${FLEET_STATE_DIR:-}" || flow_rc=$?
      case "$flow_rc" in
      9 | 10)
        claimed="failed"
        echo "appraise-claim: fence guard refused $tid (generation '${FLEET_GENERATION:-}', fenced at ${FENCE_CHECK_FENCED_GEN:-?}); 'appraise-start' not applied" >&2
        [ -z "$log" ] || bash "$_AC_DIR/plog.sh" --log-file "$log" META fence-guard fail \
          "appraise-claim: generation ${FLEET_GENERATION:-none} refused, fenced at ${FENCE_CHECK_FENCED_GEN:-?}" || true
        ;;
      *) flow_rc=0 ;;
      esac
    fi
  fi
  if [ "$fire" -eq 1 ]; then
    claimed="fired"
    if [ -n "$log" ]; then
      bash "$_AC_DIR/flow-run.sh" --log-file "$log" "$tid" appraise-start \
        --data "complexity=$complexity" >/dev/null || flow_rc=$?
    else
      bash "$_AC_DIR/flow-run.sh" "$tid" appraise-start \
        --data "complexity=$complexity" >/dev/null || flow_rc=$?
    fi
    [ "$flow_rc" -eq 0 ] || claimed="failed"
  fi
  if [ "$claimed" = "skipped" ] && [ -n "$log" ]; then
    bash "$_AC_DIR/plog.sh" --log-file "$log" META flow-warn warn \
      "appraise-start not fired: $tid is at stage ${stage//[^A-Za-z0-9_-]/?}, not Backlog or Todo" || true
  fi

  if [ "$router" -eq 1 ]; then
    if [ "$claimed" = "fired" ] && [ -n "$log" ]; then
      bash "$_AC_DIR/plog.sh" --log-file "$log" META ticket-claimed info "$tid claimed → Todo" || true
      bash "$_AC_DIR/hb-wrap.sh" gate "ticket-claimed" "ok" "ticket claimed — Todo + claimed label + assigned" || true
    fi
    echo "CLAIMED=$claimed"
    return "$flow_rc"
  fi

  local rev="" rev_rc=0
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    rev=$(get_ticket_manifest_field "$tid" rev 2>/dev/null) || rev_rc=$?
  fi
  [[ "$rev" =~ ^[0-9]+$ ]] || rev=0

  local scored="failed"
  declare -f emit_event >/dev/null 2>&1 || source "$_AC_DIR/events.sh" 2>/dev/null || true
  # Refused: the key would name revision 0, and the event could come twice.
  if ! { [ "$rev_rc" -eq 2 ] && manifest_refused "$rev_rc"; } &&
    declare -f emit_event >/dev/null 2>&1 &&
    emit_event --idem "${tid}:complexity-scored:${rev}:${complexity}" "$tid" complexity-scored \
      "$(jq -nc --arg c "$complexity" '{complexity: $c}')" >/dev/null; then
    scored="emitted"
  fi

  echo "CLAIMED=$claimed"
  echo "SCORED=$scored"
  return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  _ac_main "$@"
  _ac_rc=$?
  [ "$_ac_rc" -ne 2 ] || _ac_usage
  exit "$_ac_rc"
fi
