#!/usr/bin/env bash
# test-outbox-single-fact.sh — one fact, one outbox record (GitHub #767).
#
# Runs the real flow.sh, approve.sh, reject.sh and appraise-claim.sh against
# a scratch REPOS_ROOT and counts records in the ticket's outbox:
#   - one appraisal (router claim + ticket-appraise Step 4) → one
#     appraise-started, one complexity-scored
#   - one approval (/ticket-approve run twice) → one human-approved
# and the guards that a legitimate second occurrence still emits (a new
# approval after a reject or a re-hold, a re-appraisal, a corrected score).
#
# Usage: bash test-outbox-single-fact.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$LIB_DIR/.."
# shellcheck source=/dev/null
source "$SCRIPT_DIR/human-pty.sh"
human_pty_init
FLOW_SH_REAL="$PLUGIN_DIR/skills/ticket-flow/flow.sh"
APPROVE_SH="$PLUGIN_DIR/skills/ticket-approve/approve.sh"
REJECT_SH="$PLUGIN_DIR/skills/ticket-reject/reject.sh"
CLAIM_SH="$LIB_DIR/appraise-claim.sh"
TID="TST-1"

PASS=0
FAIL=0
_pass() {
  echo "PASS: $1"
  ((PASS++)) || true
}
_fail() {
  echo "FAIL: $1"
  ((FAIL++)) || true
}

_root=""
_setup() {
  _root=$(mktemp -d)
  mkdir -p "$_root/logs" "$_root/repos" "$_root/${TID}--test"
  # A person approves a specific plan (lib/plan-binding.sh).
  printf '# Fix\n- [ ] change it\n' >"$_root/${TID}--test/simple-fix.md"
}
_teardown() { rm -rf "$_root"; }

# _run <cmd...> — every script under test sees the same scratch state.
_run() {
  env -u LINEAR_API_KEY -u FLEET_GENERATION -u FLEET_WORKER_PID -u CLAUDE_CODE_SESSION_ID -u TAP_LOG -u FLEET_STATE_DIR \
    FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
    CLAUDE_SKILLS_LIB="$LIB_DIR" REPOS_ROOT="$_root/repos" \
    FLEET_PIPELINE_LOG_DIR="$_root/logs" TICKET_FLOW_LOCK_DIR="$_root/logs" \
    LOG_FILE="$_root/logs/${TID}-pipeline.log" \
    FLOW_SH="$FLOW_SH_REAL" FLOW_RUN_FLOW_SH="$FLOW_SH_REAL" \
    "$@"
}
_flow() { _run bash "$FLOW_SH_REAL" "$TID" "$@" >/dev/null 2>&1; }
# A person's decision needs a person: a terminal, and the id typed back
# (lib/tests/human-pty.sh).
_flow_person() { _run python3 "$HUMAN_PTY_DIR/pty_run.py" x bash "$FLOW_SH_REAL" "$TID" "$@" >/dev/null 2>&1; }
_approve() { (cd "$_root" && _run python3 "$HUMAN_PTY_DIR/pty_run.py" "$TID" bash "$APPROVE_SH" "$TID" 2>&1); }
_claim() { _run bash "$CLAIM_SH" "$TID" --complexity "$1" 2>&1; }
# The router's pre-spawn claim (dispatch-table.json STEP_1 pre_dispatch).
_router_claim() { _run bash "$CLAIM_SH" "$TID" --router 2>/dev/null; }
_log_count() { # <fixed text> → number of pipeline-log lines that hold it
  grep -cF -- "$1" "$_root/logs/${TID}-pipeline.log" 2>/dev/null || true
}

_count() { # <event> → number of outbox records
  local f="$_root/logs/${TID}-outbox.jsonl"
  [ -f "$f" ] || {
    echo 0
    return 0
  }
  jq -c --arg e "$1" 'select(.event == $e)' "$f" | wc -l | tr -d ' '
}
_field() { # <manifest field>
  jq -r --arg f "$1" '.[$f] // empty' "$_root"/repos/.ticket-auto/initiatives/*/tickets/"$TID"/planner/manifest.json
}

# ── appraise-started ─────────────────────────────────────────────────────────

test_router_appraisal_emits_one_appraise_started() {
  _setup
  _router_claim >/dev/null
  local out
  out=$(_claim complex)
  local started scored complexity
  started=$(_count appraise-started)
  scored=$(_count complexity-scored)
  complexity=$(jq -r 'select(.event == "complexity-scored") | .data.complexity' "$_root/logs/${TID}-outbox.jsonl")
  _teardown
  if [ "$started" = "1" ] && [ "$scored" = "1" ] && [ "$complexity" = "complex" ] &&
    grep -q '^CLAIMED=already$' <<<"$out" && grep -q '^SCORED=emitted$' <<<"$out"; then
    _pass "router claim + Step 4: one appraise-started, one complexity-scored{complex}"
  else
    _fail "router claim + Step 4 (appraise-started=$started complexity-scored=$scored complexity=$complexity out=$out)"
  fi
}

test_standalone_appraisal_claims_once() {
  _setup
  local out
  out=$(_claim complex)
  local started scored stage data
  started=$(_count appraise-started)
  scored=$(_count complexity-scored)
  stage=$(_field stage)
  data=$(jq -r 'select(.event == "appraise-started") | .data.complexity' "$_root/logs/${TID}-outbox.jsonl")
  _teardown
  if [ "$started" = "1" ] && [ "$scored" = "1" ] && [ "$stage" = "Todo" ] && [ "$data" = "complex" ] &&
    grep -q '^CLAIMED=fired$' <<<"$out"; then
    _pass "standalone Step 4: claims (Todo) with one appraise-started, one complexity-scored"
  else
    _fail "standalone Step 4 (appraise-started=$started complexity-scored=$scored stage=$stage data=$data out=$out)"
  fi
}

test_step4_rerun_is_one_score() {
  _setup
  _router_claim >/dev/null
  _claim complex >/dev/null
  _claim complex >/dev/null
  local started scored
  started=$(_count appraise-started)
  scored=$(_count complexity-scored)
  _teardown
  [ "$started" = "1" ] && [ "$scored" = "1" ] &&
    _pass "Step 4 re-run inside one appraisal: still one record each" ||
    _fail "Step 4 re-run (appraise-started=$started complexity-scored=$scored)"
}

# Guard: legitimate repeats still emit.
test_corrected_score_and_reappraisal_emit_again() {
  _setup
  _router_claim >/dev/null
  _claim simple >/dev/null
  _claim complex >/dev/null # the score was corrected: a new fact
  local after_correction
  after_correction=$(_count complexity-scored)
  _flow appraise-complete
  _flow_person human-reject # back to Todo for re-appraisal
  _router_claim >/dev/null  # the router claims the second appraisal
  _claim complex >/dev/null
  local started scored
  started=$(_count appraise-started)
  scored=$(_count complexity-scored)
  _teardown
  [ "$after_correction" = "2" ] && [ "$started" = "2" ] && [ "$scored" = "3" ] &&
    _pass "corrected score and a re-appraisal after reject each emit their own record" ||
    _fail "legit repeats (after_correction=$after_correction appraise-started=$started complexity-scored=$scored)"
}

# A ticket past Todo is not claimed again: appraise-start starts at Backlog or
# Todo (workflow.json), and flow.sh itself only warns on another stage.
test_step4_past_todo_keeps_the_stage() {
  _setup
  _router_claim >/dev/null
  _flow appraise-complete # Approve
  local out1 stage1 out2 stage2 started scored warns
  out1=$(_claim complex)
  stage1=$(_field stage)
  _flow implement-complete
  _flow merge-observed # Done
  out2=$(_claim simple)
  stage2=$(_field stage)
  started=$(_count appraise-started)
  scored=$(_count complexity-scored)
  warns=$(_log_count '|META|flow-warn|warn|appraise-start not fired')
  _teardown
  if [ "$stage1" = "Approve" ] && [ "$stage2" = "Done" ] && [ "$started" = "1" ] && [ "$scored" = "2" ] &&
    [ "$warns" = "2" ] && grep -q '^CLAIMED=skipped$' <<<"$out1" && grep -q '^SCORED=emitted$' <<<"$out1" &&
    grep -q '^CLAIMED=skipped$' <<<"$out2"; then
    _pass "Step 4 at Approve and at Done: stage kept, no appraise-started, score recorded, one warn line each"
  else
    _fail "Step 4 past Todo (stage=$stage1/$stage2 appraise-started=$started complexity-scored=$scored warns=$warns out=$out1 $out2)"
  fi
}

test_router_claim_rule() {
  _setup
  local out1 out2 out3 rc3=0 stage1 stage3 started scored claimed warns
  out1=$(_router_claim)
  stage1=$(_field stage)
  out2=$(_router_claim) # at Todo: a second appraisal is claimed again
  _flow appraise-complete
  _flow implement-complete # Review
  out3=$(_router_claim) || rc3=$?
  stage3=$(_field stage)
  started=$(_count appraise-started)
  scored=$(_count complexity-scored)
  claimed=$(_log_count '|META|ticket-claimed|info|')
  warns=$(_log_count '|META|flow-warn|warn|appraise-start not fired')
  _teardown
  if [ "$stage1" = "Todo" ] && [ "$stage3" = "Review" ] && [ "$rc3" -eq 0 ] && [ "$started" = "2" ] &&
    [ "$scored" = "0" ] && [ "$claimed" = "2" ] && [ "$warns" = "1" ] &&
    [ "$out1" = "CLAIMED=fired" ] && [ "$out2" = "CLAIMED=fired" ] && [ "$out3" = "CLAIMED=skipped" ]; then
    _pass "router claim: fires from no stage and from Todo, skips at Review with the stage kept"
  else
    _fail "router claim (stage=$stage1/$stage3 rc=$rc3 appraise-started=$started scored=$scored claimed=$claimed warns=$warns out=$out1/$out2/$out3)"
  fi
}

# The router stops when its claim fails: the script passes flow-run's code on.
test_router_claim_failure_is_the_exit_code() {
  _setup
  printf '#!/usr/bin/env bash\nexit 3\n' >"$_root/flow-stub.sh"
  local out rc=0 rc2=0 claimed
  out=$(_run env FLOW_RUN_FLOW_SH="$_root/flow-stub.sh" bash "$CLAIM_SH" "$TID" --router 2>/dev/null) || rc=$?
  _run bash "$CLAIM_SH" "$TID" --router --complexity simple >/dev/null 2>&1 || rc2=$?
  claimed=$(_log_count '|META|ticket-claimed|info|')
  _teardown
  [ "$rc" -eq 3 ] && [ "$out" = "CLAIMED=failed" ] && [ "$rc2" -eq 2 ] && [ "$claimed" = "0" ] &&
    _pass "router claim: a failed trigger is exit 3 and no claimed line; --router with --complexity is usage" ||
    _fail "router claim failure (rc=$rc out=$out rc2=$rc2 claimed=$claimed)"
}

# One rule in three places: workflow.json (the trigger's from list), the
# router's claim in dispatch-table.json (only_from) and appraise-claim.sh.
test_claim_rule_table() {
  local wf="$PLUGIN_DIR/skills/ticket-flow/workflow.json" dt="$PLUGIN_DIR/skills/ticket-flow/dispatch-table.json"
  local item want_from only bad="" s before after out mf want
  item=$(jq -c '.steps[] | select(.step_id == "STEP_1") | .pre_dispatch[] | select(.trigger == "appraise-start")' "$dt")
  want_from=$(jq -c '[""] + .triggers["appraise-start"].from' "$wf")
  only=$(jq -c '.only_from' <<<"$item")
  [ "$only" = "$want_from" ] || bad="$bad only_from=$only want=$want_from;"
  # fleetd runs no stage rule: an item with only_from stays with the worker.
  [ "$(jq -r '.fleetd' <<<"$item")" = "in-phase" ] || bad="$bad fleetd-executor;"
  for s in "" Backlog Todo Approve Ready Review UAT Done Canceled Bogus; do
    _setup
    _router_claim >/dev/null
    mf=$(echo "$_root"/repos/.ticket-auto/initiatives/*/tickets/"$TID"/planner/manifest.json)
    jq --arg s "$s" 'if $s == "" then del(.stage) else .stage = $s end' "$mf" >"$mf.new" && mv "$mf.new" "$mf"
    before=$(_count appraise-started)
    out=$(_router_claim) || true
    after=$(_count appraise-started)
    want=skipped
    jq -e --arg s "$s" 'index($s) != null' <<<"$only" >/dev/null && want=fired
    # A tombstone stage is refused, as flow.sh refuses it (exit 14).
    jq -e --arg s "$s" '.tombstone_stages | index($s) != null' "$wf" >/dev/null && want=failed
    [ "$out" = "CLAIMED=$want" ] || bad="$bad router@${s:-none}=$out;"
    if [ "$want" = fired ]; then [ "$after" = "$((before + 1))" ] || bad="$bad router@${s:-none} wrote $((after - before));"; else
      [ "$after" = "$before" ] && [ "$(_field stage)" = "$s" ] || bad="$bad router@$s moved;"
    fi
    # Step 4: the same list, less Todo (already claimed by the router).
    jq --arg s "$s" 'if $s == "" then del(.stage) else .stage = $s end' "$mf" >"$mf.new" && mv "$mf.new" "$mf"
    out=$(_claim simple | grep '^CLAIMED=')
    case "$s" in Todo) want=already ;; esac
    [ "$out" = "CLAIMED=$want" ] || bad="$bad step4@${s:-none}=$out;"
    _teardown
  done
  [ -z "$bad" ] && _pass "claim rule: workflow from list, the table's only_from and both modes of the script agree" ||
    _fail "claim rule table:$bad"
}

_set_stage() { # <stage> — the manifest's stage, set by hand
  local mf
  mf=$(echo "$_root"/repos/.ticket-auto/initiatives/*/tickets/"$TID"/planner/manifest.json)
  jq --arg s "$1" '.stage = $s' "$mf" >"$mf.new" && mv "$mf.new" "$mf"
}

# A cancelled ticket takes no claim: exit 14 for the router, as flow.sh gives
# it, and nothing is written (its log already ends with its outcome).
test_claim_at_tombstone_writes_nothing() {
  _setup
  _router_claim >/dev/null
  _set_stage Canceled
  local log="$_root/logs/${TID}-pipeline.log" before after out1 rc1=0 out2 rc2=0 ev_before ev_after
  before=$(cksum <"$log")
  ev_before=$(wc -l <"$_root/logs/${TID}-outbox.jsonl")
  out1=$(_router_claim 2>/dev/null) || rc1=$?
  out2=$(_claim complex 2>/dev/null) || rc2=$?
  after=$(cksum <"$log")
  ev_after=$(wc -l <"$_root/logs/${TID}-outbox.jsonl")
  local stage
  stage=$(_field stage)
  _teardown
  if [ "$rc1" -eq 14 ] && [ "$out1" = "CLAIMED=failed" ] && [ "$rc2" -eq 0 ] &&
    grep -q '^CLAIMED=failed$' <<<"$out2" && grep -q '^SCORED=failed$' <<<"$out2" &&
    [ "$before" = "$after" ] && [ "$ev_before" = "$ev_after" ] && [ "$stage" = "Canceled" ]; then
    _pass "claim at Canceled: router exit 14, Step 4 scores nothing, log and outbox unchanged"
  else
    _fail "claim at Canceled (rc=$rc1/$rc2 out=$out1 / $out2 log=$before/$after events=$ev_before/$ev_after stage=$stage)"
  fi
}

# A skipped claim is still a write attempt of this generation: a superseded
# worker is refused as flow.sh refuses it (9 no token, 10 superseded).
test_skipped_claim_is_fenced() {
  _setup
  _router_claim >/dev/null
  _set_stage Review
  mkdir -p "$_root/state"
  printf '{"fenced_generation": 5}\n' >"$_root/state/${TID}-fence"
  _fenced() { # <generation or ""> <claim args...>
    local gen="$1"
    shift
    if [ -n "$gen" ]; then
      _run env FLEET_FENCE_ENFORCE=true FLEET_STATE_DIR="$_root/state" FLEET_WORKER_PID=1 FLEET_GENERATION="$gen" \
        bash "$CLAIM_SH" "$TID" "$@" 2>/dev/null
    else
      _run env FLEET_FENCE_ENFORCE=true FLEET_STATE_DIR="$_root/state" FLEET_WORKER_PID=1 \
        bash "$CLAIM_SH" "$TID" "$@" 2>/dev/null
    fi
  }
  local o_old rc_old=0 o_none rc_none=0 o_cur rc_cur=0 o_s4 rc_s4=0 warns_refused warns scored fence_lines
  o_old=$(_fenced 1 --router) || rc_old=$?
  o_none=$(_fenced "" --router) || rc_none=$?
  o_s4=$(_fenced 1 --complexity complex) || rc_s4=$?
  warns_refused=$(_log_count '|META|flow-warn|warn|appraise-start not fired')
  fence_lines=$(_log_count '|META|fence-guard|fail|')
  scored=$(_count complexity-scored)
  o_cur=$(_fenced 7 --router) || rc_cur=$?
  warns=$(_log_count '|META|flow-warn|warn|appraise-start not fired')
  local stage
  stage=$(_field stage)
  _teardown
  if [ "$rc_old" -eq 10 ] && [ "$o_old" = "CLAIMED=failed" ] && [ "$rc_none" -eq 9 ] && [ "$o_none" = "CLAIMED=failed" ] &&
    [ "$rc_s4" -eq 0 ] && grep -q '^CLAIMED=failed$' <<<"$o_s4" && grep -q '^SCORED=failed$' <<<"$o_s4" &&
    [ "$warns_refused" = "0" ] && [ "$fence_lines" = "3" ] && [ "$scored" = "0" ] &&
    [ "$rc_cur" -eq 0 ] && [ "$o_cur" = "CLAIMED=skipped" ] && [ "$warns" = "1" ] && [ "$stage" = "Review" ]; then
    _pass "skipped claim: a superseded generation is exit 10, no token exit 9, the current generation skips"
  else
    _fail "skipped claim fence (rc=$rc_old/$rc_none/$rc_s4/$rc_cur out=$o_old|$o_none|$o_s4|$o_cur warns=$warns_refused/$warns fence=$fence_lines scored=$scored stage=$stage)"
  fi
}

test_claim_usage_errors() {
  _setup
  local rc1=0 rc2=0 rc3=0
  _run bash "$CLAIM_SH" "$TID" >/dev/null 2>&1 || rc1=$?
  _run bash "$CLAIM_SH" "$TID" --complexity medium >/dev/null 2>&1 || rc2=$?
  _run bash "$CLAIM_SH" --complexity simple >/dev/null 2>&1 || rc3=$?
  local lines
  lines=$(_count appraise-started)
  _teardown
  [ "$rc1" -eq 2 ] && [ "$rc2" -eq 2 ] && [ "$rc3" -eq 2 ] && [ "$lines" = "0" ] &&
    _pass "appraise-claim.sh: usage errors exit 2 and write nothing" ||
    _fail "appraise-claim.sh usage (rc=$rc1/$rc2/$rc3 records=$lines)"
}

# A claim that fails is reported and is not fatal: the score is still a fact.
test_claim_failed_flow_still_scores() {
  _setup
  printf '#!/usr/bin/env bash\nexit 3\n' >"$_root/flow-stub.sh"
  local out rc=0
  out=$(_run env FLOW_RUN_FLOW_SH="$_root/flow-stub.sh" bash "$CLAIM_SH" "$TID" --complexity complex 2>/dev/null) || rc=$?
  local started scored
  started=$(_count appraise-started)
  scored=$(_count complexity-scored)
  _teardown
  [ "$rc" -eq 0 ] && [ "$started" = "0" ] && [ "$scored" = "1" ] &&
    [ "$out" = $'CLAIMED=failed\nSCORED=emitted' ] &&
    _pass "a failed claim: CLAIMED=failed, exit 0, one complexity-scored" ||
    _fail "failed claim (rc=$rc appraise-started=$started complexity-scored=$scored out=$out)"
}

# A manifest that control was refused has no readable revision: no score event
# is written under revision 0.
test_claim_refused_manifest_scores_nothing() {
  _setup
  printf '#!/usr/bin/env bash\nexit 0\n' >"$_root/flow-stub.sh"
  local out rc=0
  out=$(_run env FLOW_RUN_FLOW_SH="$_root/flow-stub.sh" EMIT_MARK="$_root/emitted" bash -c '
    get_ticket_manifest_field() { return 2; }
    manifest_refused() { [ "${1:-0}" -eq 2 ]; }
    emit_event() { echo "$*" >>"$EMIT_MARK"; }
    source "$1"
    _ac_main "$2" --complexity simple' _ "$CLAIM_SH" "$TID" 2>/dev/null) || rc=$?
  local marked=no
  [ ! -e "$_root/emitted" ] || marked=yes
  _teardown
  [ "$rc" -eq 0 ] && [ "$marked" = no ] && grep -qx 'SCORED=failed' <<<"$out" &&
    _pass "a refused manifest: SCORED=failed and no complexity-scored event" ||
    _fail "refused manifest (rc=$rc emit called=$marked out=$out)"
}

# ── human-approved ───────────────────────────────────────────────────────────

_to_gate() {
  _router_claim >/dev/null
  _flow appraise-complete
}

test_double_approve_emits_one_human_approved() {
  _setup
  _to_gate
  local out1 out2 rc=0
  out1=$(_approve)
  out2=$(_approve) || rc=$?
  local approved rev provenance
  approved=$(_count human-approved)
  provenance=$(_field approval_provenance)
  _teardown
  if [ "$rc" -eq 0 ] && [ "$approved" = "1" ] && [ "$provenance" = "human" ] &&
    grep -q '^already_approved=false$' <<<"$out1" &&
    grep -q '^already_approved=true$' <<<"$out2" && grep -q '^approved=true$' <<<"$out2"; then
    _pass "/ticket-approve twice: one human-approved, second run reports already_approved=true"
  else
    _fail "/ticket-approve twice (human-approved=$approved rc=$rc out2=$out2)"
  fi
}

# Guard: a real second approval — after a reject, and after a re-hold — emits.
test_reapproval_after_reject_and_rehold_emits() {
  _setup
  _to_gate
  _approve >/dev/null
  _run python3 "$HUMAN_PTY_DIR/pty_run.py" "$TID" bash "$REJECT_SH" "$TID" >/dev/null 2>&1
  _to_gate
  _approve >/dev/null
  local after_reject
  after_reject=$(_count human-approved)
  _flow re-claim # gate-reconcile re-hold: clears the approval, stage stays Ready
  _approve >/dev/null
  local after_rehold
  after_rehold=$(_count human-approved)
  _teardown
  [ "$after_reject" = "2" ] && [ "$after_rehold" = "3" ] &&
    _pass "re-approval after a reject and after a re-hold each emit human-approved" ||
    _fail "re-approval (after_reject=$after_reject after_rehold=$after_rehold)"
}

# Guard: a human approving over a policy approval records the new provenance.
test_human_over_policy_still_fires() {
  _setup
  _to_gate
  _flow human-approve --provenance policy
  local out
  out=$(_approve)
  local approved provenance
  approved=$(_count human-approved)
  provenance=$(_field approval_provenance)
  _teardown
  [ "$approved" = "2" ] && [ "$provenance" = "human" ] && grep -q '^already_approved=false$' <<<"$out" &&
    _pass "human /ticket-approve over a policy approval still fires and records human" ||
    _fail "human over policy (human-approved=$approved provenance=$provenance out=$out)"
}

# Guard: the skip never strands a needs-info flag.
test_already_approved_still_clears_needs_info() {
  _setup
  _to_gate
  _approve >/dev/null
  _flow needs-info
  local out
  out=$(_approve)
  local approved flags
  approved=$(_count human-approved)
  flags=$(jq -c '.flags // []' "$_root"/repos/.ticket-auto/initiatives/*/tickets/"$TID"/planner/manifest.json)
  _teardown
  [ "$approved" = "1" ] && [ "$flags" = "[]" ] && grep -q '^needs_info_cleared=true$' <<<"$out" &&
    _pass "already-approved run still clears needs-info" ||
    _fail "already-approved + needs-info (human-approved=$approved flags=$flags out=$out)"
}

# ── vocabulary ───────────────────────────────────────────────────────────────

test_complexity_scored_is_declared_and_projects_nothing() {
  local wf="$PLUGIN_DIR/skills/ticket-flow/workflow.json"
  if jq -e '.vocabulary["complexity-scored"] | (.trigger == null) and (.payload.complexity == "string")' "$wf" >/dev/null &&
    jq -e '.board_drivers.linear.events | has("complexity-scored") and (.["complexity-scored"] == null)' "$wf" >/dev/null; then
    _pass "complexity-scored: declared, trigger-less, explicit null board projection"
  else
    _fail "complexity-scored vocabulary / board_drivers entry"
  fi
}

# ── run ──────────────────────────────────────────────────────────────────────

test_router_appraisal_emits_one_appraise_started
test_standalone_appraisal_claims_once
test_step4_rerun_is_one_score
test_corrected_score_and_reappraisal_emit_again
test_step4_past_todo_keeps_the_stage
test_router_claim_rule
test_router_claim_failure_is_the_exit_code
test_claim_rule_table
test_claim_at_tombstone_writes_nothing
test_skipped_claim_is_fenced
test_claim_usage_errors
test_claim_failed_flow_still_scores
test_claim_refused_manifest_scores_nothing
test_double_approve_emits_one_human_approved
test_reapproval_after_reject_and_rehold_emits
test_human_over_policy_still_fires
test_already_approved_still_clears_needs_info
test_complexity_scored_is_declared_and_projects_nothing

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
