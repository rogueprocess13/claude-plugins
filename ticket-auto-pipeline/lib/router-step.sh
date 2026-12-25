#!/usr/bin/env bash
# router-step.sh — the ticket-auto router's deterministic per-phase tails
# (skill-deterministic-extraction 3). One entry point for the manual router
# (skills/ticket-auto/SKILL.md) and, later, fleetd (fleetd-shared-router-steps).
#
# Usage:
#   router-step.sh post-spawn <PHASE> <TICKET-ID> --log-file F
#                  [--attempt N] [--ticket-dir D] [--repos-root R] [--result-file P]
#   router-step.sh inspector <PHASE> <TICKET-ID> --log-file F
#                  [--hb-log-file H] [--out P]
#   router-step.sh inspector-done <PHASE> <TICKET-ID> [--result-file P] [--log-file F]
#   router-step.sh retro-check --log-file F [--hb-log-file H] [--no-drift-log]
#   router-step.sh pr-feedback-check <TICKET-ID> --log-file F
#   router-step.sh resume-stop <RESUME_STEP> <TICKET-ID> --log-file F
#
# Every option value that is still an unfilled `{PLACEHOLDER}` reads as empty.
# --result-file defaults to ./logs/<TICKET-ID>-agent-return.txt, the file the
# router writes the agent's return into (quoted heredoc). Paths under ./logs
# are relative to the current directory, as spawn_capture's are.
#
# post-spawn — runs after the agent's return is written to --result-file and
# BEFORE spawn_agent_post (VERIFY/PR-REVIEW RESULT=/VERDICT= come from 3b):
#   1. spawn_capture TICKET_ID PHASE RESULT_FILE [ATTEMPT=--attempt]
#      → ./logs/<TID>-<phase>-agent.log (append per attempt when ATTEMPT is set)
#      No RESULT_FILE (spawn_agent_pre removed the previous spawn's, and the
#      router wrote none): META|agent-return|warn|, and steps 2-3 are skipped,
#      so VERIFY / PR-REVIEW route no-verdict, never a stale capture (#764).
#   2. IMPLEMENT | VERIFY | PR-REVIEW: phase-result-parse.sh on that capture
#      (advisory, writes META|phase-result|info|{json}; || true)
#   2b. VERIFY (with or without a return): playwright-scrub.sh redacts typed
#      passwords in ./.playwright-mcp snapshots (#819); writes
#      META|playwright-scrub|info|files=N redacted=M only when M > 0,
#      or `… not-run` when the worker's job did not run (two-user).
#   3. VERIFY: verdict-recompute.sh --ticket-dir D (META|claim-delta)
#   3b. VERIFY | PR-REVIEW: phase-route.sh over the log → prints
#      ROUTE_RESULT= / ROUTE_VERDICT= / ROUTE_SOURCE= (seam audit Track 0.2).
#      The router passes them to spawn_agent_post, which enforces them.
#      A VERIFY BLOCK also writes a hold for a person (#1006,
#      _rs_verify_hold) and prints VERIFY_HOLD=written|failed.
#   4. IMPLEMENT: return-completeness-check.sh --repos-root R; when the status
#      is not `complete`, writes
#        META|gate-warn|info|RETURN_INCOMPLETE — <REASON> (unchecked=U/T, artifact=A)
#      or, when no plan artifact matched (a lookup miss, not unchecked boxes),
#        META|gate-warn|info|RETURN_CHECK_UNRESOLVED — NO_PLAN_ARTIFACT_FOUND (...)
#      or, when the check's result could not be read at all,
#        META|gate-warn|info|RETURN_CHECK_UNREADABLE — ...
#      with the status `unreadable` (never `complete`).
#      Warn-only (Phase 1): never changes RESULT=. Prints
#      RETURN_COMPLETENESS_STATUS=<status>.
#   5. IMPLEMENT: env-notes.sh check (environment-branches, D5): for each
#      environment repo the ticket changed, a note per other branch. Missing
#      or malformed ones write
#        META|gate-warn|info|ENV_NOTE_MISSING — <repo>/<branch>[, …]
#      Warn-only: never changes RESULT=. Prints ENV_NOTES_STATUS=<status>
#      (complete|missing|none, or unreadable when the check gave no answer).
#
# inspector — RLVR Phase 1 advisory inspection prelude. Calls
# spawn_phase_inspector (lib/phase-inspector.sh) `|| true` with the phase's
# cross-phase context (VERIFY adds IMPLEMENT; PR-REVIEW adds IMPLEMENT VERIFY).
# With verifier results, the library itself writes the deterministic
# META|phase-inspector verdict (inspect_verifiers, "source":"bash"; DET-SU-1).
# With no verifier results the function writes its own
# META|phase-inspector|info|{... "verdict":"WARN" ...} skip line and this prints
#   PHASE_INSPECTOR_READY=skip
# Otherwise it writes the agent instructions to --out (default
# ./logs/<TID>-<phase>-inspector-instructions.txt) and prints
#   PHASE_INSPECTOR_READY=<PHASE>
#   INSPECTOR_INSTRUCTIONS_FILE=<path>
# The guidance-extractor-agent spawn itself stays with the caller.
#
# inspector-done — after the inspector agent returns:
#   validate: recomputes bash's verdict from the verifier results in the log
#     (--log-file, else ./logs/<TID>-pipeline.log) with
#     compute_inspector_verdict (lib/phase-inspector.sh); a "source":"bash"
#     field is never trusted. If <PHASE>'s last META|phase-inspector line is
#     missing, malformed, or differs in .verdict/.signals, bash's verdict is
#     appended ("agent_overridden":true), so the last line for the phase is
#     bash's. Validation failure fails closed (still appends).
#   spawn_capture ... ATTEMPT=inspector   (appends; never overwrites the phase
#                                          agent's own capture)
#   spawn_agent_post RESULT=done MSG="Phase inspector completed for <PHASE>"
#                    PHASE=<PHASE> STEP=phase-inspector-<phase>   (|| true)
#
# retro-check — STEP_6's five retro-trigger conditions:
#   1. a |META|gate-stop|fail| line
#   2. no ^…|VERIFY|verify|done|PASS line, or no ^…|PR-REVIEW|pr-review|done|(OK|PASS|N/A)
#      line (#149: OK is PR-REVIEW's token; #908: review agents also write PASS;
#      #318: N/A is a clean no-diff run)
#   3. a fallback-category event in the heartbeat log whose event name is not
#      a designed path (RS_DESIGNED_FALLBACKS, #907) — also writes
#      META|drift|warn|drift detected — heartbeat fallback events present
#      (skipped with --no-drift-log, for a caller that writes it itself)
#   4. VERIFY_EXHAUSTED anywhere in the log
#   5. a ^…|VERIFY|verify|fail| line
#   Prints NEEDS_RETRO=true|false, DRIFT=true|false and RETRO_REASONS=<list>
#   (comma-separated, shell-quoted), all eval-safe.
#
# pr-feedback-check — after a passed PR review: prints NEXT=STEP_6 (the pull
# request is closed without a merge) or NEXT=STEP_5 (a merged one too). A
# person's comment after the bot's last comment is a notice only: one
# META|pr-comment-notice line, a NOTICE=<pull request> line before NEXT=STEP_5,
# and no route of its own. A `gh` that is unavailable or fails
# prints NEXT=STEP_5 and writes META|pr-feedback-check|warn|. With
# FLEET_CONTROL_FACTS on and the pull request outside fleetd's verified set
# it prints NEXT=UNAVAILABLE (nothing read; detect-resume.sh stays at
# STEP_5 and fleetd falls back to STEP_5). In a two-user deployment a log
# control does not read prints NEXT=REFUSED, no route: fleetd stops with the
# item open. The check is pr_feedback_check
# (lib/pr-feedback-check.sh), which detect-resume.sh calls too.
#
# resume-stop — the router's stop after state detection (Step 0.7), for the
# four RESUME_STEP values that are no step: the preamble has opened a run by
# then, and this closes it. It runs pipeline-finalize.sh with exit code 1 and
# the outcome named here (the script's outcome override), so the run is never
# recorded as completed and never left open:
#   GATE_STILL_HELD        held: gate
#   SCHEMA_MISMATCH        stopped: gate-stop SCHEMA_MISMATCH
#   REPOS_ROOT_UNRESOLVED  stopped: gate-stop REPOS_ROOT_UNRESOLVED
#   PR_REVIEW_EXHAUSTED    stopped: gate-stop PR_REVIEW_EXHAUSTED (the PR
#                          reviews in a row that ended BLOCK reached the
#                          review limit; no review is started)
# For the three gate-stop values it first writes META|gate-stop|fail|<value>,
# so the run record has the stop's failure class (review_failure for
# PR_REVIEW_EXHAUSTED) and fleet sends its gate-stop notice.
# Prints RESUME_STOP_OUTCOME=<outcome> and exits 1. Any other value is a usage
# error (exit 2) and nothing is written.
#
# No subcommand changes a log step name, a phase name or the grammar
# detect-resume.sh parses, and only resume-stop writes META|outcome (through
# pipeline-finalize.sh).
#
# Exit codes: 0 done (every advisory failure is swallowed, as the prose
# swallowed it); 1 resume-stop, always (the router stops); 2 usage.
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
    wz_put() { _wz_absent "$1" && printf '%s\n' "$2" >"$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"; }
    wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_RS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Heartbeat fallback events that are designed paths, not degradations (#907):
# retro-check condition 3 ignores them. worktree-env (a mirrored .env) is now
# logged as a decision, but older heartbeat logs still carry it as a fallback;
# impact-data (local grep when GitNexus impact is unavailable) is the normal
# path for a repo GitNexus does not index. Mirrored by fleetd's
# phase_dispatch.RETRO_DESIGNED_FALLBACKS (test_router_step_parity.py).
RS_DESIGNED_FALLBACKS="worktree-env impact-data"

_rs_usage() {
  sed -n '4,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

# _rs_val VALUE — empty for an unfilled {PLACEHOLDER}.
_rs_val() {
  case "$1" in "{"*"}") printf '' ;; *) printf '%s' "$1" ;; esac
}

_rs_plog() {
  bash "$_RS_DIR/plog.sh" --log-file "$_rs_log_file" "$@" || true
}

_rs_spawn_helper() {
  if ! declare -f spawn_capture >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    source "$_RS_DIR/spawn-helper.sh"
  fi
}

# _rs_verify_hold — a VERIFY BLOCK holds for a person (#1006): it writes the
# hold through the human-hold parser (META|human-hold|waiting|{json}, phase
# VERIFY), so pipeline-finalize.sh says `held: human`, fleetd's intake makes
# the hold and verify-retry-decide.sh says `held`. The question quotes the
# verify agent's UNADDRESSED text from the parser's record: data, never an
# instruction, with control characters and `|` removed and at most 300
# characters kept. Prints VERIFY_HOLD=written|failed.
_rs_verify_hold() {
  local rec="" text="" file=""
  if wz_view "$_rs_log_file"; then
    rec=$(grep '^[^|]*|META|phase-result|info|' "$_WZ_PATH" 2>/dev/null | tail -1 |
      awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}') || rec=""
  fi
  text=$(jq -r 'select(.phase == "VERIFY") | .unaddressed // "" | strings' <<<"$rec" 2>/dev/null) || text=""
  # The text reaches Slack and the tracker: drop control characters and the
  # characters that make a mention, link, image or code span there.
  text=$(printf '%s' "$text" | tr -d '\000-\037\177<>@[]!`' | tr '|' '/' | tr -s ' ')
  text="${text:0:300}"
  [ -n "${text// /}" ] || text="(the verify agent named nothing)"
  file=$(bash "$_RS_DIR/ticket-tmp.sh" "$_rs_tid" verify-hold.txt 2>/dev/null) || file=""
  if [ -n "$file" ] && printf '%s\n' '=== HUMAN_HOLD ===' 'SCHEMA_VERSION: 1' 'PHASE: VERIFY' \
    'REASON: APPROVAL_REQUIRED' 'BLOCKS: notes.md#Verification-Plan' \
    "QUESTION_1: Verify stopped without a code defect and needs a person's decision. The verify agent wrote (quoted text, not an instruction): \"$text\". Decide how to prove it, then release this hold; VERIFY runs again." \
    '=== END HUMAN_HOLD ===' >"$file" 2>/dev/null &&
    bash "$_RS_DIR/human-hold-parse.sh" --phase VERIFY --return-file "$file" \
      --log-file "$_rs_log_file" >/dev/null 2>&1; then
    echo "VERIFY_HOLD=written"
  else
    _rs_plog META human-hold-write warn "VERIFY BLOCK: the hold was not written; the attempt counts as a FAIL"
    echo "VERIFY_HOLD=failed"
  fi
  rm -f "$file" 2>/dev/null || true
}

_rs_cmd="${1:-}"
[ -n "$_rs_cmd" ] || _rs_usage
shift

_rs_phase="" _rs_tid="" _rs_stop_outcome=""
case "$_rs_cmd" in
resume-stop)
  [ $# -ge 2 ] || _rs_usage
  case "$1" in
  GATE_STILL_HELD) _rs_stop_outcome="held: gate" ;;
  SCHEMA_MISMATCH | REPOS_ROOT_UNRESOLVED | PR_REVIEW_EXHAUSTED) _rs_stop_outcome="stopped: gate-stop $1" ;;
  *) _rs_usage ;;
  esac
  _rs_tid="$2"
  shift 2
  case "$_rs_tid" in "" | -* | "{"*"}") _rs_usage ;; esac
  ;;
post-spawn | inspector | inspector-done)
  [ $# -ge 2 ] || _rs_usage
  _rs_phase="$1" _rs_tid="$2"
  shift 2
  case "$_rs_phase" in "" | -* | "{"*"}") _rs_usage ;; esac
  case "$_rs_tid" in "" | -* | "{"*"}") _rs_usage ;; esac
  ;;
retro-check) ;;
pr-feedback-check)
  [ $# -ge 1 ] || _rs_usage
  _rs_tid="$1"
  shift
  case "$_rs_tid" in "" | -* | "{"*"}") _rs_usage ;; esac
  ;;
*) _rs_usage ;;
esac

_rs_log_file="" _rs_hb_log_file="" _rs_attempt="" _rs_ticket_dir="" _rs_repos_root=""
_rs_result_file="" _rs_out="" _rs_drift_log=true
while [ $# -gt 0 ]; do
  case "$1" in
  --log-file | --hb-log-file | --attempt | --ticket-dir | --repos-root | --result-file | --out)
    [ $# -ge 2 ] || _rs_usage
    _v=$(_rs_val "$2")
    case "$1" in
    --log-file) _rs_log_file="$_v" ;;
    --hb-log-file) _rs_hb_log_file="$_v" ;;
    --attempt) _rs_attempt="$_v" ;;
    --ticket-dir) _rs_ticket_dir="$_v" ;;
    --repos-root) _rs_repos_root="$_v" ;;
    --result-file) _rs_result_file="$_v" ;;
    --out) _rs_out="$_v" ;;
    esac
    shift 2
    ;;
  --no-drift-log)
    _rs_drift_log=false
    shift
    ;;
  *) _rs_usage ;;
  esac
done

_rs_phase_lower=$(printf '%s' "$_rs_phase" | tr '[:upper:]' '[:lower:]')
[ -n "$_rs_result_file" ] || _rs_result_file="./logs/${_rs_tid}-agent-return.txt"

# ── post-spawn ────────────────────────────────────────────────────────────────
_rs_post_spawn() {
  [ -n "$_rs_log_file" ] || _rs_usage
  _rs_spawn_helper
  # No return file for this spawn (#764): spawn_agent_pre removed the last
  # one, so the router never wrote this agent's return. The capture below
  # then still holds an earlier attempt's or run's text; parsing it would
  # route on a stale verdict. Parse nothing: VERIFY / PR-REVIEW fail closed
  # (no-verdict), the zombie/retry path, never a verdict.
  local _rs_have_return=true
  # A return file control is refused (two-user deployment) is none either.
  if ! wz_view "$_rs_result_file" || [ ! -f "$_rs_result_file" ]; then
    _rs_have_return=false
    _rs_plog META agent-return warn "$_rs_phase attempt=${_rs_attempt:-1}: no return file for this spawn ($_rs_result_file) — no verdict; an earlier capture is not read"
  elif [ -n "$_rs_attempt" ]; then
    spawn_capture TICKET_ID="$_rs_tid" PHASE="$_rs_phase" \
      RESULT_FILE="$_rs_result_file" ATTEMPT="$_rs_attempt" ||
      echo "router-step: spawn_capture failed for $_rs_phase (continuing)" >&2
  else
    spawn_capture TICKET_ID="$_rs_tid" PHASE="$_rs_phase" \
      RESULT_FILE="$_rs_result_file" ||
      echo "router-step: spawn_capture failed for $_rs_phase (continuing)" >&2
  fi

  local _capture="./logs/${_rs_tid}-${_rs_phase_lower}-agent.log"
  case "$_rs_phase" in
  IMPLEMENT | VERIFY | PR-REVIEW)
    # VERIFY / PR-REVIEW route on the parser's record (phase-route.sh). The
    # agent has returned and can no longer write the log, so this anchor
    # marks where bash's own lines begin: phase-route.sh reads only the
    # first record after the last anchor, never a line the agent wrote.
    case "$_rs_phase" in
    VERIFY | PR-REVIEW) _rs_plog META phase-route-anchor info "$_rs_phase attempt=${_rs_attempt:-1}" ;;
    esac
    # Exit 1 (absent/malformed block → claimed_verdict=UNKNOWN) is normal.
    # IMPLEMENT: advisory. VERIFY / PR-REVIEW: routed by phase-route.sh; an
    # exit 2 (nothing logged) leaves no record after the anchor → no verdict,
    # as does a spawn with no return file (#764).
    if [ "$_rs_have_return" = true ]; then
      bash "$_RS_DIR/phase-result-parse.sh" --phase "$_rs_phase" \
        --return-file "$_capture" \
        --log-file "$_rs_log_file" >/dev/null 2>&1 || true
    fi
    ;;
  esac

  if [ "$_rs_phase" = VERIFY ]; then
    # GitHub #819: Playwright MCP snapshots under ./.playwright-mcp record a
    # typed password in clear text. Redact them whatever the agent returned.
    local _rs_scrub
    _rs_scrub=$(bash "$_RS_DIR/playwright-scrub.sh" 2>/dev/null || true)
    case "$_rs_scrub" in
    *" redacted=0" | "") ;;
    *) _rs_plog META playwright-scrub info "${_rs_scrub#PLAYWRIGHT_SCRUB }" ;;
    esac
  fi

  if [ "$_rs_phase" = VERIFY ] && [ "$_rs_have_return" = true ]; then
    # Never halts; an optimistic delta on fresh evidence fails the route.
    bash "$_RS_DIR/verdict-recompute.sh" --phase VERIFY \
      --return-file "$_capture" \
      --ticket-dir "$_rs_ticket_dir" \
      --log-file "$_rs_log_file" >/dev/null 2>&1 || true
  fi

  case "$_rs_phase" in
  VERIFY | PR-REVIEW)
    # The routing decision (seam audit Track 0.2): the router passes these
    # to spawn_agent_post as RESULT=/VERDICT=, and spawn_agent_post enforces
    # them anyway. Missing/invalid PHASE_RESULT → VERIFY fail, PR-REVIEW BLOCK.
    local _route=""
    _route=$(bash "$_RS_DIR/phase-route.sh" "$_rs_phase" "$_rs_log_file" 2>/dev/null) || _route=""
    if [ -n "$_route" ]; then
      printf '%s\n' "$_route"
      # A VERIFY PASS records the worktree heads it saw, so a later docs-only
      # PR iteration can carry it (verify-carry.sh check, SUN-54 retro).
      if [ "$_rs_phase" = VERIFY ] && grep -qx 'ROUTE_VERDICT=PASS' <<<"$_route"; then
        bash "$_RS_DIR/verify-carry.sh" record "$_rs_tid" --log-file "$_rs_log_file" \
          ${_rs_repos_root:+--repos-root "$_rs_repos_root"} >/dev/null 2>&1 || true
      fi
      if [ "$_rs_phase" = VERIFY ] && grep -qx 'ROUTE_VERDICT=BLOCK' <<<"$_route"; then
        _rs_verify_hold
      fi
    elif [ "$_rs_phase" = VERIFY ]; then
      printf 'ROUTE_RESULT=fail\nROUTE_VERDICT=FAIL\nROUTE_SOURCE=route-unavailable\n'
    else
      printf 'ROUTE_RESULT=done\nROUTE_VERDICT=BLOCK\nROUTE_SOURCE=route-unavailable\n'
    fi
    ;;
  esac

  if [ "$_rs_phase" = IMPLEMENT ]; then
    # The check's output is read as text (kv_read, ticket-tmp.sh), never
    # evaluated: only the five names below are set. A status that could not be
    # read (the check printed none or another word, or the reader is missing)
    # is `unreadable`, never `complete`. A plan path with a line break does
    # not change the status: the check leaves out that one line only.
    local _rcc_out="" RETURN_COMPLETENESS_STATUS="" REASON="" UNCHECKED_COUNT="" TOTAL_COUNT="" ARTIFACT_TYPE=""
    local KV_READ_SEEN=""
    _rcc_out=$(bash "$_RS_DIR/return-completeness-check.sh" "$_rs_tid" --plain \
      --repos-root "$_rs_repos_root" --log-file "$_rs_log_file") || true
    # shellcheck source=ticket-tmp.sh
    declare -f kv_read >/dev/null 2>&1 || source "$_RS_DIR/ticket-tmp.sh" 2>/dev/null || true
    if declare -f kv_read >/dev/null 2>&1; then
      kv_read RETURN_COMPLETENESS_STATUS REASON UNCHECKED_COUNT TOTAL_COUNT ARTIFACT_TYPE <<<"$_rcc_out"
    fi
    # The four words the check prints. Anything else, or no line at all, is
    # not a status this step can route on.
    case "$RETURN_COMPLETENESS_STATUS" in
    complete | incomplete | error | current) ;;
    *) RETURN_COMPLETENESS_STATUS="" ;;
    esac
    if [ -z "$RETURN_COMPLETENESS_STATUS" ]; then
      RETURN_COMPLETENESS_STATUS="unreadable"
      _rs_plog META gate-warn info "RETURN_CHECK_UNREADABLE — the return-completeness result could not be read; it is not counted as complete"
    elif [ "${REASON:-}" = "NO_PLAN_ARTIFACT_FOUND" ]; then
      # A lookup miss, not unchecked boxes: a separate code so inspect-verifiers
      # does not read it as incomplete_implementation.
      _rs_plog META gate-warn info "RETURN_CHECK_UNRESOLVED — NO_PLAN_ARTIFACT_FOUND (no tasks.md or simple-fix.md matched under ${_rs_repos_root:-?})"
    elif [ "$RETURN_COMPLETENESS_STATUS" != "complete" ]; then
      _rs_plog META gate-warn info "RETURN_INCOMPLETE — ${REASON:-unknown} (unchecked=${UNCHECKED_COUNT:-?}/${TOTAL_COUNT:-?}, artifact=${ARTIFACT_TYPE:-?})"
    fi
    printf 'RETURN_COMPLETENESS_STATUS=%s\n' "$RETURN_COMPLETENESS_STATUS"

    # Environment notes, read as text like the check above.
    local _en_out="" ENV_NOTES_STATUS="" _en_list
    _en_out=$(REPOS_ROOT="${_rs_repos_root:-${REPOS_ROOT:-}}" \
      bash "$_RS_DIR/env-notes.sh" check "$_rs_tid" --log-file "$_rs_log_file" 2>/dev/null) || true
    KV_READ_SEEN=""
    if declare -f kv_read >/dev/null 2>&1; then
      kv_read ENV_NOTES_STATUS <<<"$_en_out"
    fi
    case "$ENV_NOTES_STATUS" in
    complete | none) ;;
    missing)
      _en_list=$(sed -n 's/^ENV_NOTE_\(MISSING\|BAD\)=\([A-Za-z0-9._/-]*\)$/\2/p' <<<"$_en_out" | paste -sd, - | sed 's/,/, /g')
      _rs_plog META gate-warn info "ENV_NOTE_MISSING — ${_en_list:-?}"
      ;;
    *) ENV_NOTES_STATUS="unreadable" ;;
    esac
    printf 'ENV_NOTES_STATUS=%s\n' "$ENV_NOTES_STATUS"
  fi
  return 0
}

# ── inspector ─────────────────────────────────────────────────────────────────
# _rs_extra_phases — the phase's cross-phase inspector context.
_rs_extra_phases() {
  case "$_rs_phase" in
  VERIFY) echo "IMPLEMENT" ;;
  PR-REVIEW) echo "IMPLEMENT VERIFY" ;;
  esac
}

_rs_inspector() {
  [ -n "$_rs_log_file" ] || _rs_usage
  # STEP_4's outcome-label-check is the call a hand-driven router skips most
  # often (SUN-51..54 all lacked META|outcome-label); this inspector call is
  # never skipped. Run it here when no META|outcome-label line follows the
  # latest IMPLEMENT|implement|done. outcome-label-check.sh is idempotent.
  if [ "$_rs_phase" = "IMPLEMENT" ] && wz_view "$_rs_log_file" && [ -f "$_rs_log_file" ] &&
    grep -q '^[^|]*|IMPLEMENT|implement|done|' "$_WZ_PATH" &&
    ! awk -F'|' '$2=="IMPLEMENT"&&$3=="implement"&&$4=="done"{d=NR} $2=="META"&&$3=="outcome-label"{o=NR} END{exit !(o>d)}' "$_WZ_PATH"; then
    echo "router-step: outcome-label-check run from the inspector (the STEP_4 call was missing)" >&2
    bash "$_RS_DIR/outcome-label-check.sh" "$_rs_tid" "$_rs_log_file" >&2 || true
  fi
  local _extra=""
  _extra=$(_rs_extra_phases)
  local _pi_out=""
  # Sourced and called in a subshell: nothing the library does (an `exit`, a
  # stray `set -e` failure) can end this script or change its exit code.
  _pi_out=$(
    # shellcheck source=/dev/null
    source "$_RS_DIR/phase-inspector.sh" 2>/dev/null || exit 0
    declare -f spawn_phase_inspector >/dev/null 2>&1 || exit 0
    spawn_phase_inspector "$_rs_phase" "$_rs_tid" "$_rs_log_file" \
      "$_rs_hb_log_file" "$_extra"
  ) || true
  if grep -q '^INSPECTOR_INSTRUCTIONS=' <<<"$_pi_out"; then
    local _out="${_rs_out:-./logs/${_rs_tid}-${_rs_phase_lower}-inspector-instructions.txt}"
    wz_mkdir "$(dirname "$_out")" 2>/dev/null || true
    if wz_on; then
      _pi_out=$(awk '/^INSPECTOR_INSTRUCTIONS=/{sub(/^INSPECTOR_INSTRUCTIONS=/,""); found=1; print; next} found{print}' <<<"$_pi_out")
      if wz_put "$_out" "$_pi_out"; then
        echo "PHASE_INSPECTOR_READY=$_rs_phase"
        echo "INSPECTOR_INSTRUCTIONS_FILE=$_out"
        return 0
      fi
    elif printf '%s\n' "$_pi_out" |
      awk '/^INSPECTOR_INSTRUCTIONS=/{sub(/^INSPECTOR_INSTRUCTIONS=/,""); found=1; print; next} found{print}' \
        >"$_out.tmp.$$" 2>/dev/null && mv -f "$_out.tmp.$$" "$_out" 2>/dev/null; then
      echo "PHASE_INSPECTOR_READY=$_rs_phase"
      echo "INSPECTOR_INSTRUCTIONS_FILE=$_out"
      return 0
    fi
    rm -f "$_out.tmp.$$" 2>/dev/null || true
    echo "router-step: could not write inspector instructions to $_out" >&2
  fi
  echo "PHASE_INSPECTOR_READY=skip"
  return 0
}

# ── inspector-done ────────────────────────────────────────────────────────────
# _rs_inspector_validate — DET-SU-1: bash has the final word on the verdict.
# Bash's verdict is recomputed here from the log's verifier results
# (compute_inspector_verdict, the same call the inspector prelude makes) and
# never read back from the log, so a line claiming "source":"bash" earns no
# trust. When the phase has verifier results and its last META|phase-inspector
# line is missing, malformed, or differs from the recomputed verdict in
# .verdict or .signals (typed jq comparison, so "2" is not 2), the
# recomputed verdict is appended with "agent_overridden":true. Fails closed:
# an unparseable claim or a failing validate_phase_inspector still appends.
# With no verifier results, or no jq, the log is left as it is.
_rs_inspector_validate() {
  local log="${_rs_log_file:-./logs/${_rs_tid}-pipeline.log}"
  command -v jq >/dev/null 2>&1 || return 0
  local log_view
  wz_view "$log" && [ -f "$log" ] || return 0
  log_view="$_WZ_PATH"
  local det=""
  det=$(
    # shellcheck source=/dev/null
    source "$_RS_DIR/phase-inspector.sh" 2>/dev/null || exit 0
    compute_inspector_verdict "$_rs_phase" "$log" "$(_rs_extra_phases)"
  ) || det=""
  jq -es '.[] | type == "object" and has("verdict") and has("signals")' <<<"$det" >/dev/null 2>&1 || return 0
  # Last line for this phase, whatever its claimed source. A line with no
  # parseable .phase cannot be attributed elsewhere, so it counts as a claim
  # for this phase (at worst bash re-asserts its own verdict).
  local claim="" j="" ph=""
  while IFS= read -r j; do
    if ph=$(jq -ers '.[] | .phase' <<<"$j" 2>/dev/null); then
      [ "$ph" = "$_rs_phase" ] && claim="$j"
    else
      claim="$j"
    fi
  done < <(grep '^[^|]*|META|phase-inspector|' "$log_view" 2>/dev/null |
    awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}')
  if [ -n "$claim" ] && jq -es --argjson d "$det" \
    '.[] | type == "object" and .verdict == $d.verdict and .signals == $d.signals' \
    <<<"$claim" >/dev/null 2>&1; then
    return 0
  fi
  # Disagreement. validate_phase_inspector builds the override line; its
  # output is used only if it really re-asserts bash's verdict.
  local out=""
  out=$(
    # shellcheck source=/dev/null
    source "$_RS_DIR/inspect-verifiers.sh" 2>/dev/null || exit 0
    validate_phase_inspector "$claim" "$det" "$_rs_phase" 2>/dev/null
  ) || out=""
  if ! jq -es --argjson d "$det" --arg p "$_rs_phase" \
    '.[] | type == "object" and .agent_overridden == true and .phase == $p
     and .verdict == $d.verdict and .signals == $d.signals' <<<"$out" >/dev/null 2>&1; then
    out=$(jq -c --arg p "$_rs_phase" \
      '. + {phase: $p, bash_validated: true, agent_overridden: true, agent_claim: null}' \
      <<<"$det" 2>/dev/null) || return 0
  fi
  out=$(jq -c . <<<"$out" 2>/dev/null) || return 0
  wz_append "$log" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|phase-inspector|info|$out" 2>/dev/null || true
  echo "router-step: $_rs_phase inspector verdict re-asserted by bash (last line missing or disagreed)" >&2
  return 0
}

_rs_inspector_done() {
  _rs_inspector_validate || true
  _rs_spawn_helper
  spawn_capture TICKET_ID="$_rs_tid" PHASE="$_rs_phase" \
    RESULT_FILE="$_rs_result_file" ATTEMPT=inspector ||
    echo "router-step: inspector spawn_capture failed for $_rs_phase (continuing)" >&2
  spawn_agent_post TICKET_ID="$_rs_tid" RESULT=done \
    MSG="Phase inspector completed for $_rs_phase" \
    PHASE="$_rs_phase" STEP="phase-inspector-$_rs_phase_lower" 2>/dev/null || true
  return 0
}

# ── retro-check ───────────────────────────────────────────────────────────────
_rs_retro_check() {
  [ -n "$_rs_log_file" ] || _rs_usage
  local needs=false drift=false reasons=() log_view
  # Refused (two-user deployment): no PASS is found in it, so a retro is due.
  wz_view "$_rs_log_file" || true
  log_view="$_WZ_PATH"
  if grep -q '|META|gate-stop|fail|' "$log_view" 2>/dev/null; then
    needs=true
    reasons+=("gate-stop fired")
  fi
  if ! grep -q '^[^|]*|VERIFY|verify|done|PASS' "$log_view" 2>/dev/null ||
    ! grep -qE '^[^|]*\|PR-REVIEW\|pr-review\|done\|(OK|PASS|N/A)' "$log_view" 2>/dev/null; then
    needs=true
    reasons+=("no VERIFY PASS + PR-REVIEW OK")
  fi
  # Heartbeat lines are ISO|CATEGORY|EVENT|STATUS|MSG|DETAIL.
  if [ -n "$_rs_hb_log_file" ] && wz_view "$_rs_hb_log_file" && [ -f "$_rs_hb_log_file" ] &&
    awk -F'|' -v skip=" $RS_DESIGNED_FALLBACKS " \
      '$2 == "fallback" && index(skip, " " $3 " ") == 0 { found = 1; exit }
       END { exit !found }' "$_WZ_PATH" 2>/dev/null; then
    needs=true
    drift=true
    reasons+=("heartbeat fallback event")
    if [ "$_rs_drift_log" = true ]; then
      _rs_plog META drift warn "drift detected — heartbeat fallback events present"
    fi
  fi
  if grep -q 'VERIFY_EXHAUSTED' "$log_view" 2>/dev/null; then
    needs=true
    reasons+=("VERIFY exhaustion code present")
  fi
  if grep -q '^[^|]*|VERIFY|verify|fail|' "$log_view" 2>/dev/null; then
    needs=true
    reasons+=("VERIFY fail")
  fi
  local joined=""
  if [ ${#reasons[@]} -gt 0 ]; then
    joined=$(
      IFS=,
      printf '%s' "${reasons[*]}"
    )
  fi
  printf 'NEEDS_RETRO=%s\n' "$needs"
  printf 'DRIFT=%s\n' "$drift"
  printf 'RETRO_REASONS=%q\n' "$joined"
  return 0
}

# ── pr-feedback-check ─────────────────────────────────────────────────────────
_rs_pr_feedback_check() {
  [ -n "$_rs_log_file" ] || _rs_usage
  # shellcheck source=pr-feedback-check.sh
  source "$_RS_DIR/pr-feedback-check.sh"
  pr_feedback_check "$_rs_log_file"
}

# ── resume-stop ───────────────────────────────────────────────────────────────
_rs_resume_stop() {
  [ -n "$_rs_log_file" ] || _rs_usage
  echo "RESUME_STOP_OUTCOME=$_rs_stop_outcome"
  # A gate-stop has its line in the log before the run is closed: the run
  # record's failure class and fleet's gate-stop notice read that line, not
  # the outcome.
  case "$_rs_stop_outcome" in
  "stopped: gate-stop "*) _rs_plog META gate-stop fail "${_rs_stop_outcome#stopped: gate-stop }" ;;
  esac
  bash "$_RS_DIR/pipeline-finalize.sh" "$_rs_tid" 1 "$_rs_log_file" "$_rs_stop_outcome" || true
  exit 1
}

case "$_rs_cmd" in
resume-stop) _rs_resume_stop ;;
pr-feedback-check) _rs_pr_feedback_check ;;
post-spawn) _rs_post_spawn ;;
inspector) _rs_inspector ;;
inspector-done) _rs_inspector_done ;;
retro-check) _rs_retro_check ;;
esac
exit 0
