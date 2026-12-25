#!/usr/bin/env bash
# gate-reconcile-finish.sh — ticket-gate-reconcile Steps 6-8
# (skill-deterministic-extraction 6a). Run from the tickets repo root.
#
# Usage:
#   gate-reconcile-finish.sh <TICKET-ID> decide --comments N --new-input N
#   gate-reconcile-finish.sh <TICKET-ID> hold --reason R
#   gate-reconcile-finish.sh <TICKET-ID> clean | clean-recorded
#   gate-reconcile-finish.sh <TICKET-ID> amend --body-file F
#
# The pipeline log is <log-dir>/<TID>-pipeline.log and the heartbeat log
# <log-dir>/<TID>-heartbeat.log, as in gate-reconcile-prep.sh. RECONCILE_N is
# recomputed from the log the same way (this cycle's done line is not written
# yet, so prep and finish agree).
#
# decide  reconcile-decide.sh over notes.md (#599: hold on an unstruck
#         [needs-human] bullet or new-input comment, never on answers alone;
#         an unstruck [agent-assumed] bullet holds too, except a valid one in
#         effective mode `auto`: the ticket dir and the log are passed);
#         prints RECONCILE_DECISION=clean|clean-recorded|hold, HOLD_REASON,
#         RECONCILE_N. Writes nothing.
# hold    flow-run.sh re-claim (non-fatal), then
#         GATE|reconcile|done|cycle#N held: R and the reconcile-result
#         heartbeat. Run after the amendment comment is posted.
# clean   ac-drift.sh --refresh --tag GATE over
#         <ticket-dir>/artifacts/tracker-description.md (its AC_* output is
#         printed; exit 1 there means drift, not failure), then
#         GATE|reconcile|done|clean and the three clean heartbeats. When
#         this cycle recorded the approver's answers the line is
#         `GATE|reconcile|done|clean — answers recorded` instead
#         (human-cost-evidence D5): "this cycle" is a
#         `GATE|reconcile|info|amended #N` line after the log's last
#         `GATE|reconcile|done|` line, or the mode `clean-recorded`, which
#         says so outright (reconcile-decide.sh's decision of that name).
#         Every reader matches the `clean` prefix, so routing is the same.
# amend   Step 6 (#920): appends F to the plan artifact (simple-fix.md, or the
#         change's tasks.md) as `\n## Amendment #N\n\n<F>\n`, the one shape
#         plan-binding.sh accepts after a person's approval, so recording the
#         approver's answers never needs a re-approval. Control bytes (CR
#         included) are dropped from F; text that is still not plain
#         (regression_risk_plain) is refused, nothing written (exit 3).
#         N is RECONCILE_N, or the plan's highest `## Amendment #M` plus one
#         when that is larger (#946: a clean pass writes no `cycle#N` line,
#         so a later cycle must not reuse a number). A re-run of the same
#         cycle is a no-op: an `amended #M` line already follows the log's
#         last `GATE|reconcile|done|` line, or the plan already ends with
#         this exact amendment text.
#         An append also logs `GATE|reconcile|info|amended #N`; a no-op logs
#         nothing.
#         Then, when the manifest binds an approved plan, plan_binding_check:
#         PLAN_BINDING=match|appended|changed|error (unbound: no record);
#         `changed` (a plan file edited some other way) also writes
#         META|plan-binding|warn|RECONCILE_PLAN_EDITED — <detail>. The gate
#         itself is untouched: that plan still needs a person's approval.
#         Managed deployment: always unbound; a person's approval is in
#         fleetd's ledger, and the amended plan is put to a person there.
#         Prints PLAN=<path>, AMEND=appended|already. Exit 1 no plan.
#
# Exit codes: 0 done, 2 usage; decide passes reconcile-decide.sh's own code.

_GF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_gf_usage() {
  sed -n '6,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}
TID="${1:-}"
MODE="${2:-}"
[ -n "$TID" ] && [ "${TID#-}" = "$TID" ] || _gf_usage
shift 2 2>/dev/null || _gf_usage

# shellcheck source=ticket-env.sh
source "$_GF_DIR/ticket-env.sh" "$TID"
# The logs live in the anchored per-ticket state dir (lib/log-dir.sh,
# state-root-anchor), else (legacy, with a warning) ./logs under the tickets
# repo root; STATE_ROOT_STRICT=true and unresolved exits 13.
_gr_log_dir="$PWD/logs"
if [ -f "$_GF_DIR/log-dir.sh" ]; then
  # shellcheck source=log-dir.sh
  source "$_GF_DIR/log-dir.sh"
  _gr_ld_rc=0
  ticket_log_dir_or_legacy_set "$PWD/logs" || _gr_ld_rc=$?
  if [ "$_gr_ld_rc" -ne 0 ]; then
    exit "$_gr_ld_rc"
  fi
  _gr_log_dir="$TICKET_LOG_DIR_RESOLVED"
fi
export TAP_LOG="$_gr_log_dir/$TID-pipeline.log"
export HB_LOG_FILE="$_gr_log_dir/$TID-heartbeat.log"
# shellcheck source=ticket-dir.sh
source "$_GF_DIR/ticket-dir.sh"
set +eo pipefail
TICKET_DIR=$(resolve_ticket_dir "$TID" "." 2>/dev/null || echo ".")
NOTES_PATH="$TICKET_DIR/notes.md"
RECONCILE_N=$(grep -o '^[^|]*|GATE|reconcile|done|cycle#[0-9]*' "$TAP_LOG" 2>/dev/null |
  sed 's/.*cycle#//' | sort -u | wc -l | tr -d ' ')
RECONCILE_N=$((${RECONCILE_N:-0} + 1))
_hb() { bash "$_GF_DIR/hb-wrap.sh" "$@"; }

case "$MODE" in
decide)
  _c="" _n=""
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || _gf_usage
    case "$1" in
    --comments) _c="$2" ;;
    --new-input) _n="$2" ;;
    *) _gf_usage ;;
    esac
    shift 2
  done
  [ -n "$_c" ] || _gf_usage
  _rc=0
  # An omitted --new-input is passed on empty: reconcile-decide.sh then counts
  # every comment as new input (its safe direction), never 0.
  # The ticket dir and the log: in effective mode `auto` a valid
  # [agent-assumed] item does not hold (agent-assumed-questions D4).
  _out=$(bash "$_GF_DIR/reconcile-decide.sh" --notes "$NOTES_PATH" --comments "$_c" --new-input "$_n" \
    --ticket-dir "$TICKET_DIR" --log-file "$TAP_LOG") || _rc=$?
  printf '%s\n' "$_out"
  echo "RECONCILE_N=$RECONCILE_N"
  exit "$_rc"
  ;;
hold)
  [ "${1:-}" = --reason ] && [ -n "${2:-}" ] && [ $# -eq 2 ] || _gf_usage
  _reason="$2"
  # flow-run.sh logs any failure itself; it is non-fatal.
  bash "$_GF_DIR/flow-run.sh" --log-file "$TAP_LOG" "$TID" re-claim || true
  bash "$_GF_DIR/plog.sh" GATE reconcile done "cycle#${RECONCILE_N} held: ${_reason}"
  _hb decision "reconcile-result" "fired" "held: ${_reason}" "{\"cycle\":\"${RECONCILE_N}\",\"reason\":\"${_reason}\"}"
  if declare -f wz_managed >/dev/null 2>&1 && wz_managed; then
    echo "NEXT_STEP=A person decides in the dashboard: open $TID there, then Decisions. Say this as the next step of your report; no command approves here."
  fi
  ;;
clean | clean-recorded)
  [ $# -eq 0 ] || _gf_usage
  # Read before ac-drift.sh writes its own GATE lines.
  _recorded=false
  if [ "$MODE" = clean-recorded ]; then
    _recorded=true
  elif [ -f "$TAP_LOG" ]; then
    _recorded=$(awk -F'|' '
      $2 == "GATE" && $3 == "reconcile" && $4 == "done" { r = 0 }
      $2 == "GATE" && $3 == "reconcile" && $4 == "info" && $5 ~ /^amended #[0-9]+/ { r = 1 }
      END { print (r ? "true" : "false") }' "$TAP_LOG" 2>/dev/null)
  fi
  bash "$_GF_DIR/ac-drift.sh" "$TICKET_DIR" --description-file "$TICKET_DIR/artifacts/tracker-description.md" --refresh --tag GATE --log-file "$TAP_LOG" || true
  if [ "$_recorded" = true ]; then
    bash "$_GF_DIR/plog.sh" GATE reconcile done "clean — answers recorded"
  else
    bash "$_GF_DIR/plog.sh" GATE reconcile done "clean"
  fi
  _hb decision "reconcile-result" "fired" "clean pass — no open questions or new input" "{\"cycle\":\"${RECONCILE_N}\"}"
  _hb gate "reconcile" "ok" "clean pass — proceeding to implement"
  _hb gate "phase-transition" "ok" "GATE → IMPLEMENT"
  ;;
amend)
  [ "${1:-}" = --body-file ] && [ -n "${2:-}" ] && [ $# -eq 2 ] || _gf_usage
  _bf="$2"
  [ -f "$_bf" ] && [ -r "$_bf" ] || {
    echo "gate-reconcile-finish.sh: body file not readable: $_bf" >&2
    exit 2
  }
  _type=$(resolve_artifact_type "$TAP_LOG" "$NOTES_PATH" 2>/dev/null)
  PLAN_PATH=""
  _prc=0
  _pout=$(resolve_plan_artifact "$TID" --root . --ticket-dir "$TICKET_DIR" --type "${_type:-simple-fix}" 2>/dev/null) || _prc=$?
  [ "$_prc" -eq 0 ] && eval "$_pout"
  if [ -z "$PLAN_PATH" ] || [ ! -f "$PLAN_PATH" ] || [ -L "$PLAN_PATH" ]; then
    bash "$_GF_DIR/plog.sh" GATE reconcile fail "amend: no single plan artifact for $TID (resolver rc=$_prc)"
    echo "gate-reconcile-finish.sh: no single plan artifact for $TID" >&2
    exit 1
  fi
  echo "PLAN=$PLAN_PATH"
  _body=$(
    LC_ALL=C tr -d '\000-\010\013-\037\177' <"$_bf"
    printf x
  )
  _body="${_body%x}"
  while [ "${_body%$'\n'}" != "$_body" ]; do _body="${_body%$'\n'}"; done
  # #946: the number is never one the plan already has.
  _amend_n=$RECONCILE_N
  _top=$(grep -oE '^## Amendment #[0-9]+([[:space:]]|$)' "$PLAN_PATH" 2>/dev/null |
    sed 's/^## Amendment #//; s/[[:space:]]*$//' | sort -n | tail -1)
  if [ -n "$_top" ] && [ "$((10#$_top + 1))" -gt "$_amend_n" ]; then
    _amend_n=$((10#$_top + 1))
  fi
  # A re-run of this cycle: it already amended (the log), or the plan already
  # ends with this exact text (a log without that line).
  _rerun=false
  if [ -f "$TAP_LOG" ]; then
    _rerun=$(awk -F'|' '
      $2 == "GATE" && $3 == "reconcile" && $4 == "done" { r = 0 }
      $2 == "GATE" && $3 == "reconcile" && $4 == "info" && $5 ~ /^amended #[0-9]+/ { r = 1 }
      END { print (r ? "true" : "false") }' "$TAP_LOG" 2>/dev/null)
  fi
  if [ "$_rerun" != true ] && [ -n "$_top" ]; then
    _last=$(
      awk '/^## Amendment #[0-9]+([[:space:]]|$)/ { b = ""; next } { b = b $0 "\n" } END { printf "%s", b }' "$PLAN_PATH" 2>/dev/null
      printf x
    )
    [ "${_last%x}" = $'\n'"$_body"$'\n' ] && _rerun=true
  fi
  if [ "$_rerun" = true ]; then
    echo "AMEND=already"
  else
    # shellcheck source=regression-risk.sh
    declare -f regression_risk_plain >/dev/null 2>&1 || source "$_GF_DIR/regression-risk.sh" 2>/dev/null
    set +eo pipefail
    if [ -z "${_body//[[:space:]]/}" ] || ! regression_risk_plain "$_body"; then
      bash "$_GF_DIR/plog.sh" GATE reconcile fail "amend: amendment body is empty or not plain text; nothing written"
      echo "gate-reconcile-finish.sh: amendment body is empty or not plain text (invalid UTF-8, C1, zero-width or direction marks); rewrite it" >&2
      exit 3
    fi
    _tmp=$(mktemp "$(dirname "$PLAN_PATH")/.amend.XXXXXX") || exit 1
    # A copy that was not written whole (a read or write error, a full disk)
    # never replaces the plan.
    if ! {
      cat "$PLAN_PATH" &&
        printf '\n## Amendment #%s\n\n%s\n' "$_amend_n" "$_body"
    } >"$_tmp"; then
      rm -f "$_tmp"
      bash "$_GF_DIR/plog.sh" GATE reconcile fail "amend: could not write the amended plan; the plan is unchanged"
      echo "gate-reconcile-finish.sh: could not write the amended plan for $TID; the plan is unchanged" >&2
      exit 1
    fi
    chmod --reference="$PLAN_PATH" "$_tmp" 2>/dev/null
    mv -f "$_tmp" "$PLAN_PATH" || {
      rm -f "$_tmp"
      exit 1
    }
    echo "AMEND=appended"
    bash "$_GF_DIR/plog.sh" GATE reconcile info "amended #${_amend_n}"
  fi
  # Report the binding only when a person's approval binds a plan.
  # shellcheck source=plan-binding.sh
  source "$_GF_DIR/plan-binding.sh" 2>/dev/null
  set +eo pipefail
  if declare -f wz_managed >/dev/null 2>&1 && wz_managed; then
    echo "PLAN_BINDING=unbound"
  elif _pb_recorded "$TID" >/dev/null 2>&1; then
    plan_binding_check "$TID" --log-file "$TAP_LOG" >/dev/null 2>&1
    echo "PLAN_BINDING=$PB_STATUS"
    if [ "$PB_STATUS" = changed ]; then
      bash "$_GF_DIR/plog.sh" META plan-binding warn "RECONCILE_PLAN_EDITED — ${PB_DETAIL}"
    fi
  else
    echo "PLAN_BINDING=unbound"
  fi
  ;;
*) _gf_usage ;;
esac
exit 0
