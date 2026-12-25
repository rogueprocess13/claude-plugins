#!/usr/bin/env bash
# gate-reconcile-prep.sh — ticket-gate-reconcile Steps 1-4 in one call
# (skill-deterministic-extraction 6a). Run from the tickets repo root.
#
# Usage:
#   gate-reconcile-prep.sh <TICKET-ID> [--comments-file F]
#
# 1. Sources the ticket env file; the pipeline log is <log-dir>/<TID>-pipeline.log
#    and the heartbeat log <log-dir>/<TID>-heartbeat.log (<log-dir>: the
#    lib/log-dir.sh anchor, else ./logs).
# 2. Resolves the ticket dir, notes.md, COMPLEXITY (get_complexity), the
#    artifact type (EXEC create-artifact line, else notes.md, else
#    simple-fix) and the plan artifact (lib/ticket-dir.sh's one resolver).
#    An openspec ticket with no unique change dir under ./openspec/changes/
#    logs GATE|reconcile|fail|openspec tasks.md for <TID> not found under …
#    and exits 1: never amend another change's tasks.md.
# 3. hb_init + the `reconcile` gate-start heartbeat.
# 4. RECONCILE_N = distinct `GATE|reconcile|done|cycle#N` numbers + 1.
# 5. Comments: F when given (an operator-saved comments JSON, interactive
#    runs only), else get_comments with LINEAR_API_KEY; neither -> exit 4
#    (no Linear MCP fallback since #838: an agent stops and reports it).
#    Managed deployment: no comment is read. What persons decided in the
#    dashboard and no reconcile has worked through comes from the
#    answers.json that control placed for this worker, and is printed as it
#    is (a `LEFT_OUT:` line when not all of it fitted); without it, exit 4.
#    Normalized, then run through reconcile-comments.sh. With
#    LINEAR_API_KEY the tracker description is written to
#    <ticket-dir>/artifacts/tracker-description.md for Step 8.
#    Every such fetch is recorded: GATE|reconcile|info|fetched newest=<the
#    tracker's createdAt of the newest comment read, or empty>. That record,
#    not an amendment comment, is where the next reconcile starts.
# 6. The unstruck `[needs-human]` and `[agent-assumed]` bullets of notes.md
#    `## Open Questions` (reconcile-decide.sh --list: the same lines that
#    script counts). In effective mode `auto` (the log's, lib/autonomy.sh)
#    an `[agent-assumed]` bullet lib/assumed-question.sh finds valid is no
#    question and is left out; each other one is followed by an indented
#    line `  (demoted: <reason>)` (agent-assumed-questions D4). The check
#    failing, or any other mode: every such bullet is listed, with no reason.
#
# Prints TICKET_DIR, NOTES_PATH, ARTIFACT_TYPE, ARTIFACT_PATH, COMPLEXITY,
# RECONCILE_N, TAP_LOG (KEY=value lines), then `=== RECONCILE_OUTPUT ===`
# (reconcile-comments.sh's output) and `=== OPEN_QUESTIONS ===`.
#
# Exit codes: 0 ok, 1 no plan artifact for an openspec ticket, 4 no way to
# fetch comments or the fetch failed, 2 usage.

_gr_file="" RECONCILE_OUTPUT=""
_GR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_gr_usage() {
  sed -n '6,7p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}
TID="${1:-}"
[ -n "$TID" ] && [ "${TID#-}" = "$TID" ] || _gr_usage
shift
_comments_file=""
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || _gr_usage
  case "$1" in
  --comments-file) _comments_file="$2" ;;
  *) _gr_usage ;;
  esac
  shift 2
done

# shellcheck source=ticket-env.sh
source "$_GR_DIR/ticket-env.sh" "$TID"
# The logs live in the anchored per-ticket state dir (lib/log-dir.sh,
# state-root-anchor), else (legacy, with a warning) ./logs under the tickets
# repo root; STATE_ROOT_STRICT=true and unresolved exits 13.
_gr_log_dir="$PWD/logs"
if [ -f "$_GR_DIR/log-dir.sh" ]; then
  # shellcheck source=log-dir.sh
  source "$_GR_DIR/log-dir.sh"
  _gr_ld_rc=0
  ticket_log_dir_or_legacy_set "$PWD/logs" || _gr_ld_rc=$?
  if [ "$_gr_ld_rc" -ne 0 ]; then
    exit "$_gr_ld_rc"
  fi
  _gr_log_dir="$TICKET_LOG_DIR_RESOLVED"
fi
export TAP_LOG="$_gr_log_dir/$TID-pipeline.log"
export HB_LOG_FILE="$_gr_log_dir/$TID-heartbeat.log"
# Sourced libs set errexit/pipefail at file scope; this script decides its
# own exits.
# shellcheck source=ticket-dir.sh
source "$_GR_DIR/ticket-dir.sh"
# shellcheck source=notes-parse.sh
source "$_GR_DIR/notes-parse.sh"
set +eo pipefail

TICKET_DIR=$(resolve_ticket_dir "$TID" "." 2>/dev/null || echo ".")
NOTES_PATH="$TICKET_DIR/notes.md"
if [ -f "$NOTES_PATH" ]; then
  COMPLEXITY=$(get_complexity "$TICKET_DIR" 2>/dev/null || echo "$COMPLEXITY")
fi
ARTIFACT_TYPE=$(resolve_artifact_type "$TAP_LOG" "$NOTES_PATH")
ARTIFACT_TYPE="${ARTIFACT_TYPE:-simple-fix}"

PLAN_PATH=""
_plan_rc=0
_plan_out=$(resolve_plan_artifact "$TID" --root . --ticket-dir "$TICKET_DIR" --type "$ARTIFACT_TYPE") || _plan_rc=$?
[ "$_plan_rc" -eq 0 ] && eval "$_plan_out"
if [ "$ARTIFACT_TYPE" = "openspec" ]; then
  ARTIFACT_PATH="$PLAN_PATH"
  if [ "$_plan_rc" -ne 0 ] || [ ! -f "$ARTIFACT_PATH" ]; then
    bash "$_GR_DIR/plog.sh" GATE reconcile fail "openspec tasks.md for $TID not found under $PWD/openspec/changes/ (resolver rc=$_plan_rc)"
    echo "ticket-gate-reconcile: no unique openspec change for $TID under $PWD/openspec/changes/ — cannot amend the plan" >&2
    exit 1
  fi
else
  ARTIFACT_PATH="${PLAN_PATH:-$TICKET_DIR/simple-fix.md}"
fi

(
  # shellcheck source=heartbeat.sh
  source "$_GR_DIR/heartbeat.sh"
  hb_init
) >/dev/null 2>&1 || true
bash "$_GR_DIR/hb-wrap.sh" gate "reconcile" "info" "gate-reconcile agent starting" "{\"complexity\":\"$COMPLEXITY\"}"

# Distinct cycle numbers, not lines — the router echoes `cycle#N` in its own
# done line, so a line count double-counts (same rule as detect-resume.sh).
RECONCILE_N=$(grep -o '^[^|]*|GATE|reconcile|done|cycle#[0-9]*' "$TAP_LOG" 2>/dev/null |
  sed 's/.*cycle#//' | sort -u | wc -l | tr -d ' ')
RECONCILE_N=$((${RECONCILE_N:-0} + 1))

# _gr_answers <answers.json> — what persons decided and no reconcile has
# worked through, laid out as reconcile-comments.sh does it. fleetd marks what
# is new (it saw which reconcile finished): no log line, time or text takes
# part, so nothing that a worker writes can hide an answer.
_gr_answers() {
  jq -r '
    def new: if (.new | type) == "boolean" then select(.new) else error("new") end;
    ([(.answers[] | new | . + {say:
          ("Answer of a person to the question \"" + .question + "\": " + .answer
          + (if .text == "" then "" else " — " + .text end))}),
      (.earlier_rejections[], (.rejection // empty) | new | . + {say:
          ("A person said no to this plan"
          + (if .text == "" then ", without a reason" else ": " + .text end))})]
      | sort_by(.decision)) as $new
    | "LAST_RECONCILE_AT: (not used, fleetd says what is new)",
      "APPRAISAL_COMMENT_AT: (not used, no comment is read)",
      (if .left_out == 0 then empty else
        "LEFT_OUT: \(.left_out) (did not fit into answers.json; a new one among them is given to the next reconcile)" end),
      "UNPROCESSED_COMMENTS:",
      (if ($new | length) == 0 then "(none)" else
        ($new[] | "\(.at)|dashboard|\(.say) (decision \(.decision))") end)
  ' "$1"
}

if declare -f wz_managed >/dev/null 2>&1 && wz_managed; then
  # shellcheck source=control-facts.sh
  source "$_GR_DIR/control-facts.sh"
  if ! _gr_file=$(control_answers_file "$TID") ||
    ! RECONCILE_OUTPUT=$(_gr_answers "$_gr_file" 2>/dev/null); then
    echo "gate-reconcile-prep: no readable answers.json from fleetd — what persons decided is not known (exit 4). Stop and report it; only a worker that fleetd started can reconcile in this deployment" >&2
    exit 4
  fi
elif [ -n "$_comments_file" ]; then
  COMMENTS_JSON=$(cat "$_comments_file" 2>/dev/null) || COMMENTS_JSON=""
elif [ -n "${LINEAR_API_KEY:-}" ]; then
  # A fetch that failed is not "no comments": get_comments exits non-zero
  # with nothing on stdout when the tracker did not answer.
  _gr_fetch_rc=0
  COMMENTS_JSON=$(bash -c 'source "$1/linear-api.sh"; get_comments "$2"' _ "$_GR_DIR" "$TID") || _gr_fetch_rc=$?
  if [ "$_gr_fetch_rc" -ne 0 ] || [ -z "$COMMENTS_JSON" ]; then
    echo "gate-reconcile-prep: the comment fetch for $TID failed (rc=$_gr_fetch_rc) — the ticket's comments are not known (exit 4). Stop and report it; run the reconcile again when the tracker answers" >&2
    exit 4
  fi
else
  echo "gate-reconcile-prep: LINEAR_API_KEY unset and no --comments-file — cannot fetch the ticket comments (exit 4). An agent stops here and reports it. An operator sets LINEAR_API_KEY, or saves the comments JSON to a file and re-runs with --comments-file <file>" >&2
  exit 4
fi
if [ -z "$_gr_file" ]; then
  COMMENTS_JSON=$(bash -c 'source "$1/linear-api.sh"; normalize_comments' _ "$_GR_DIR" <<<"$COMMENTS_JSON")
fi

if [ -n "${LINEAR_API_KEY:-}" ]; then
  mkdir -p "$TICKET_DIR/artifacts"
  bash -c 'source "$1/linear-api.sh"; get_issue "$2"' _ "$_GR_DIR" "$TID" | jq -r '.description // ""' >"$TICKET_DIR/artifacts/tracker-description.md"
fi

if [ -z "$_gr_file" ]; then
  RECONCILE_OUTPUT=$(bash "$_GR_DIR/reconcile-comments.sh" "$TID" "$TAP_LOG" <<<"$COMMENTS_JSON")
  # What this fetch read: the tracker's time of its newest comment. The
  # next reconcile starts after it once this cycle has logged its held or clean line
  # (reconcile-comments.sh); written after the boundary above was read.
  _gr_newest=$(jq -r '[.[] | .createdAt | select(type == "string")] | max // ""' <<<"$COMMENTS_JSON" 2>/dev/null) || _gr_newest=""
  [[ "$_gr_newest" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$ ]] || _gr_newest=""
  bash "$_GR_DIR/plog.sh" GATE reconcile info "fetched newest=${_gr_newest}"
fi

# Only unstruck [needs-human] and [agent-assumed] bullets reach the gate;
# [agent-resolvable] ones are closed by ticket-appraise Step 3.5 with a
# verified path:line citation. Outside `auto` mode an [agent-assumed] bullet
# holds like a [needs-human] one, so a person answers it. The lines are the
# ones reconcile-decide.sh counts (its --list), in every bullet shape the
# reapprove gate's counter reads.
OPEN_QUESTIONS_LIST=$(bash "$_GR_DIR/reconcile-decide.sh" --list "$NOTES_PATH" 2>/dev/null || true)
# Auto mode (agent-assumed-questions D4, slice B): a valid [agent-assumed]
# bullet is no question; a demoted one is listed with its reason.
_gr_eff=""
if grep -qi '\[agent-assumed\]' <<<"$OPEN_QUESTIONS_LIST" && [ -f "$_GR_DIR/autonomy.sh" ]; then
  _gr_eff=$(bash -c 'source "$1" >/dev/null 2>&1 && autonomy_effective "$2"' _ "$_GR_DIR/autonomy.sh" "$TAP_LOG" 2>/dev/null) || _gr_eff=""
fi
if [ "$_gr_eff" = auto ] &&
  _gr_check=$(bash "$_GR_DIR/assumed-question.sh" check "$TICKET_DIR" --log-file "$TAP_LOG" 2>/dev/null); then
  _gr_list=""
  while IFS= read -r _gr_line; do
    [ -n "$_gr_line" ] || continue
    _gr_list="${_gr_list}${_gr_line}"$'\n'
    case "${_gr_line,,}" in
    *"[agent-assumed]"*)
      _gr_key=$(printf '%s' "$_gr_line" | sha256sum | cut -c1-12)
      _gr_state=$(grep -m1 "^ASSUMED|${_gr_key}|" <<<"$_gr_check" | cut -d'|' -f3-) || _gr_state=""
      case "$_gr_state" in
      valid\|*) _gr_list="${_gr_list%"${_gr_line}"$'\n'}" ;;
      demoted\|*) _gr_list="${_gr_list}  (demoted: ${_gr_state#demoted|})"$'\n' ;;
      esac
      ;;
    esac
  done <<<"$OPEN_QUESTIONS_LIST"
  OPEN_QUESTIONS_LIST="${_gr_list%$'\n'}"
fi

printf 'TICKET_DIR=%q\nNOTES_PATH=%q\nARTIFACT_TYPE=%q\nARTIFACT_PATH=%q\nCOMPLEXITY=%q\nRECONCILE_N=%s\nTAP_LOG=%q\n' \
  "$TICKET_DIR" "$NOTES_PATH" "$ARTIFACT_TYPE" "$ARTIFACT_PATH" "$COMPLEXITY" "$RECONCILE_N" "$TAP_LOG"
echo "=== RECONCILE_OUTPUT ==="
printf '%s\n' "$RECONCILE_OUTPUT"
echo "=== OPEN_QUESTIONS ==="
[ -z "$OPEN_QUESTIONS_LIST" ] || printf '%s\n' "$OPEN_QUESTIONS_LIST"
exit 0
