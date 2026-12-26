#!/usr/bin/env bash
# pipeline-finalize.sh — deterministic exit finalizer for ticket-auto router.
# RLVR Phase 3: runs postmortem analysis, writes META|outcome, and exits.
# Commercial Evidence MVP (Branch B): also appends the post-outcome
# runs.jsonl sequence — run event, merge-poll sweep, human event — all
# strictly AFTER META|outcome is on disk, never modifying the pipeline log.
#
# Called at every router exit point (gate-stop, gate-held, exhaustion,
# STEP_6 completion, router-error) to ensure postmortem coverage and
# outcome writing on ALL paths.
#
# Usage: pipeline-finalize.sh <ticket-id> <exit-code> <log-file> [outcome-override]
#
# Exit code: the original exit code is preserved.
#
# -u intentionally omitted: Claude Code shell snapshots inject ZSH_VERSION.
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

_PF_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TICKET_ID="${1:-}"
EXIT_CODE="${2:-0}"
LOG_FILE="${3:-}"
OUTCOME_OVERRIDE="${4:-}"

if [ -z "$TICKET_ID" ] || [ -z "$LOG_FILE" ]; then
  echo "[pipeline-finalize] WARN: missing required args" >&2
  exit "${EXIT_CODE}"
fi

# ── Human hold detection (human-hold-protocol) ──────────────────────────────
# True when the log's latest *valid* human-hold record has no later
# `META|human-hold-released` marker. Has a `held: gate` sibling below
# (`_pf_has_unreleased_gate_hold`, issue #357) built on the same shape: a
# hold is a log fact here, not a store lookup — pipeline-finalize.sh runs
# inside the router/worker process, which never opens the fleet state
# store. An
# `invalid` record is deliberately NOT a hold (human-hold-request spec: "An
# invalid request creates no hold row") — it stays visible to
# `detect_human_hold` without parking the ticket on a premise nothing could
# parse.
_pf_has_unreleased_human_hold() {
  local log_view="$1"
  local last_valid_lineno=0 lineno=0 line step msg
  while IFS= read -r line; do
    lineno=$((lineno + 1))
    step=$(printf '%s' "$line" | awk -F'|' '{print $3}')
    [ "$step" = "human-hold" ] || continue
    msg=$(printf '%s' "$line" | awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}')
    case "$msg" in *'"parse_status":"ok"'*) last_valid_lineno=$lineno ;; esac
  done <"$log_view"
  [ "$last_valid_lineno" -gt 0 ] || return 1

  local released_lineno=0
  lineno=0
  while IFS= read -r line; do
    lineno=$((lineno + 1))
    step=$(printf '%s' "$line" | awk -F'|' '{print $3}')
    [ "$step" = "human-hold-released" ] && released_lineno=$lineno
  done <"$log_view"

  [ "$released_lineno" -gt "$last_valid_lineno" ] && return 1
  return 0
}

# ── Gate hold detection (FINALIZE_FALSE_SUCCESS_OUTCOME, issue #357) ────────
# True when the log's latest `META|gate-held` marker has no later gate
# resolution. The `held: gate` sibling of `_pf_has_unreleased_human_hold`
# above — a call site (STEP_2_5) reaches this finalizer with `EXIT_CODE=0`
# for a gate hold precisely because a hold is not a crash, but a bare
# `EXIT_CODE -eq 0` check has no way to tell that apart from a genuine
# STEP_6 completion. "Resolved" mirrors detect-resume.sh's own two gate
# completion markers (`GATE|gate|done|` from gate-check.sh's auto-approve/
# reapprove path, `GATE|reconcile|done|clean` from ticket-gate-reconcile,
# `GATE|reapprove|done|` from the reapprove gate or detect-resume's release
# of a reapprove hold, GitHub #820) so
# this function and the router's own resume logic never disagree about what
# counts as "the hold is over".
_pf_has_unreleased_gate_hold() {
  local log_view="$1"
  local last_held_lineno=0 lineno=0 line step
  while IFS= read -r line; do
    lineno=$((lineno + 1))
    step=$(printf '%s' "$line" | awk -F'|' '{print $3}')
    [ "$step" = "gate-held" ] && last_held_lineno=$lineno
  done <"$log_view"
  [ "$last_held_lineno" -gt 0 ] || return 1

  local resolved_lineno=0
  lineno=0
  while IFS= read -r line; do
    lineno=$((lineno + 1))
    if grep -qE '^[^|]*\|GATE\|(gate\|done\||reapprove\|done\||reconcile\|done\|clean)' <<<"$line"; then
      resolved_lineno=$lineno
    fi
  done <"$log_view"

  [ "$resolved_lineno" -gt "$last_held_lineno" ] && return 1
  return 0
}

# ── Post-outcome evidence sequence (Branch B, Commercial Evidence MVP) ──────
# Runs AFTER META|outcome is already on disk (guaranteed by every call site
# below). Every step is wrapped `|| true` and never touches EXIT_CODE or the
# pipeline log — all facts land in runs.jsonl instead.
_pf_post_outcome() {
  local tid="$1" exit_code="$2" log_file="$3"

  [ -f "$_PF_LIB_DIR/run-summary.sh" ] || return 0
  source "$_PF_LIB_DIR/run-summary.sh" 2>/dev/null || return 0

  local runs_file
  runs_file="$(dirname "$log_file")/runs.jsonl"

  # Idempotency guard: skip the whole sequence if a run event for this
  # run_id already exists (F: idempotent re-run of finalize itself).
  local run_id
  run_id=$(run_summary_window "$log_file" 2>/dev/null |
    grep '|META|run-id|info|' | tail -1 |
    awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}' | jq -r '.run_id // empty' 2>/dev/null) || true

  wz_view "$runs_file" || return 0
  if [ -n "$run_id" ] && [ -f "$runs_file" ] &&
    jq -es --arg rid "$run_id" '.[] | select(.kind == "run" and .run_id == $rid)' "$_WZ_PATH" >/dev/null 2>&1; then
    return 0
  fi

  local run_json
  run_json=$(run_summary_json "$tid" "$log_file" "$exit_code" 2>/dev/null) || run_json=""
  [ -n "$run_json" ] && runs_append "$runs_file" "$run_json"

  # One-shot merge-poll sweep, only when this run produced a PR. Via the CLI
  # entrypoint (not a sourced function call) so `timeout` can actually bound
  # it — timeout cannot exec a bash function directly (same constraint
  # documented in run-identity.sh's run_identity_ticket_meta).
  #
  # A later run of the same ticket names no pull request of its own (its run
  # event has pr:null), so the sweep no longer reads the pull request an
  # earlier run left for a person's merge. When runs.jsonl holds an earlier
  # run event of this ticket with a pull request, merge-poll.sh --later-run
  # reads the pull requests the ticket's log names: a second /ticket-auto run
  # after the person merged records that merge (plugin-repo-split 2.6).
  # A run a person started (no fleetd worker) reads GitHub now, without the
  # 10-minute floor between two reads: the person has just merged.
  local has_pr
  has_pr=$(echo "$run_json" | jq -r '(.pr // null) != null' 2>/dev/null) || has_pr="false"
  if [ -f "$_PF_LIB_DIR/merge-poll.sh" ] && command -v gh >/dev/null 2>&1; then
    if [ "$has_pr" = "true" ]; then
      timeout 20 bash "$_PF_LIB_DIR/merge-poll.sh" --tid "$tid" "$runs_file" 2>/dev/null || true
    elif wz_view "$runs_file" && [ -f "$_WZ_PATH" ] &&
      jq -es --arg tid "$tid" 'any(.[]; objects | .kind == "run" and .tid == $tid and (.pr // null) != null)' \
        "$_WZ_PATH" >/dev/null 2>&1; then
      if [ -z "${FLEET_WORKER_PID:-}" ] && [ -z "${FLEET_GENERATION:-}" ] && [ "${TICKET_RUN_TRIGGER:-}" != "fleetd" ]; then
        MERGE_POLL_MIN_INTERVAL_SECS=0 timeout 20 bash "$_PF_LIB_DIR/merge-poll.sh" --later-run "$tid" "$runs_file" 2>/dev/null || true
      else
        timeout 20 bash "$_PF_LIB_DIR/merge-poll.sh" --later-run "$tid" "$runs_file" 2>/dev/null || true
      fi
    fi
  fi

  # Human event (human-cost-evidence D6). The approval comes from the local
  # manifest, so the event is written whenever the manifest holds one, with
  # or without a tracker key:
  #   approved_at          approved_plan.recorded_at, else last_approval.at
  #   approved_by          approved_plan.by, else last_approval.by
  #   approval_provenance  approval_provenance, else last_approval.provenance
  #   approval_state       current (the manifest still holds the approval) |
  #                        cleared (read from last_approval: implement-complete
  #                        and re-claim clear the approval, and a finished run
  #                        finalizes after that) | null (no approval on record)
  # `approved_at` may be older than this run: a ticket that loops back without
  # a new approval reports the same one again, with the same timestamp.
  # human_actions and comment_words are the tracker's and need LINEAR_API_KEY;
  # they are null without one and when the fetch fails. With a key the event
  # is written even when no approval is on record, as before. The old
  # "approved" label history entry supplies approved_by/approved_at only then
  # (nothing writes that label any more; it is there for old tickets).
  local approval_json="{}" have_key=false
  if [ -f "$_PF_LIB_DIR/manifest-write.sh" ]; then
    source "$_PF_LIB_DIR/manifest-write.sh" 2>/dev/null || true
    if declare -f get_ticket_manifest_path >/dev/null 2>&1; then
      local _pf_mpath
      _pf_mpath=$(get_ticket_manifest_path "$tid" 2>/dev/null) || _pf_mpath=""
      if [ -n "$_pf_mpath" ] && wz_view "$_pf_mpath" && [ -f "$_pf_mpath" ]; then
        approval_json=$(jq -c '
          def s: if type == "string" and . != "" then . else null end;
          (if .approved_plan | type == "object" then .approved_plan else {} end) as $ap
          | (if .last_approval | type == "object" then .last_approval else {} end) as $la
          | (.approved == true and ((.approval_provenance | s) != null)) as $cur
          # last_approval describes the current approval only when it names
          # the same provenance (a manifest seeded by hand or by backfill may
          # carry an older one).
          | (if ($la.provenance | s) == (.approval_provenance | s) then $la else {} end) as $same
          | if $cur then
              {provenance: (.approval_provenance | s), at: (($ap.recorded_at | s) // ($same.at | s)),
               by: (($ap.by | s) // ($same.by | s)), state: "current"}
            elif ($la.provenance | s) != null then
              {provenance: ($la.provenance | s), at: ($la.at | s), by: ($la.by | s), state: "cleared"}
            else {} end' "$_WZ_PATH" 2>/dev/null) || approval_json="{}"
        [ -n "$approval_json" ] || approval_json="{}"
      fi
    fi
  fi
  if [ -n "${LINEAR_API_KEY:-}" ] && [ -f "$_PF_LIB_DIR/linear-api.sh" ]; then
    have_key=true
  fi

  if [ "$have_key" = true ] || [ "$approval_json" != "{}" ]; then
    local history_json="null" comments_json="null" me_json my_id="" human_json
    if [ "$have_key" = true ]; then
      history_json=$(timeout 20 bash -c 'source "$1"; get_issue_history "$2"' bash "$_PF_LIB_DIR/linear-api.sh" "$tid" 2>/dev/null) || history_json=""
      comments_json=$(timeout 20 bash -c 'source "$1"; get_comments "$2"' bash "$_PF_LIB_DIR/linear-api.sh" "$tid" 2>/dev/null) || comments_json=""
      me_json=$(timeout 20 bash -c 'source "$1"; get_me' bash "$_PF_LIB_DIR/linear-api.sh" 2>/dev/null) || me_json=""
      echo "$history_json" | jq -es '.[] | type == "array"' >/dev/null 2>&1 || history_json="null"
      echo "$comments_json" | jq -es '.[] | type == "array"' >/dev/null 2>&1 || comments_json="null"
      my_id=$(echo "$me_json" | jq -r '.id // empty' 2>/dev/null) || true
    fi

    human_json=$(jq -nc \
      --argjson history "$history_json" --argjson comments "$comments_json" \
      --arg my_id "${my_id:-}" --arg tid "$tid" --arg run_id "${run_id:-}" \
      --argjson approval "$approval_json" '
      def is_approval_label: (.addedLabels // []) | map(.name // "" | ascii_downcase) | any(contains("approved"));
      def is_human: (.botActor == null) and ((.actor.id // "") != $my_id);
      (($history // []) | map(select(is_approval_label and is_human)) | sort_by(.createdAt) | last) as $seen |
      {
        kind: "human", tid: $tid, run_id: (if $run_id == "" then null else $run_id end),
        approved_by: (if $approval == {} then ($seen.actor.name // null) else ($approval.by // null) end),
        approved_at: (if $approval == {} then ($seen.createdAt // null) else ($approval.at // null) end),
        approval_provenance: ($approval.provenance // null),
        approval_state: ($approval.state // null),
        human_actions: (if $history == null then null else ($history | map(select(is_human)) | length) end),
        comment_words: (if $comments == null then null
          else ($comments | map(select((.user.id // "") != $my_id)) | map(.body // "" | split(" ") | length) | add // 0) end),
        observed_at: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))
      }' 2>/dev/null) || human_json=""
    [ -n "$human_json" ] && runs_append "$runs_file" "$human_json"
  fi

  return 0
}

# ── Post-mortem analysis ────────────────────────────────────────────────────

# "In the script root": this file's own folder is <FLEET_SCRIPT_ROOT>/lib, by
# physical path. A copy run from any other folder ignores the setting.
_pf_sr=""
[ -z "${FLEET_SCRIPT_ROOT:-}" ] || _pf_sr=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/lib" 2>/dev/null && pwd -P) || _pf_sr=""
[ -z "$_pf_sr" ] || [ "$_pf_sr" = "$(CDPATH="" cd -P -- "$_PF_LIB_DIR" 2>/dev/null && pwd -P)" ] || _pf_sr=""
_pm_script="$HOME/.claude/skills/lib/pipeline-postmortem.sh"
if [ -n "$_pf_sr" ]; then
  # In the script root: the root's own copy, or no post-mortem. Never the home copy or the installed plugin.
  _pm_script="${_pf_sr}/pipeline-postmortem.sh"
  [ -f "$_pm_script" ] ||
    echo "[pipeline-finalize] WARN: $_pm_script not found; this script runs from the script root (FLEET_SCRIPT_ROOT), so the home folder and the installed plugin are not read" >&2
  # The drain script is looked up at the end of this file; its warning is
  # written here because stderr is no longer open by then.
  [ -f "${_pf_sr%/lib}/ticket-flow/outbox-drain.sh" ] ||
    echo "[pipeline-finalize] WARN: ${_pf_sr%/lib}/ticket-flow/outbox-drain.sh not found; this script runs from the script root (FLEET_SCRIPT_ROOT), so the home folder and the installed plugin are not read" >&2
elif [ ! -f "$_pm_script" ]; then
  source "$_PF_LIB_DIR/plugin-cache.sh" 2>/dev/null || true
  _pm_script=$(tap_cache_find ticket-auto-pipeline lib/pipeline-postmortem.sh 2>/dev/null || true)
fi

if [ -n "$_pm_script" ] && [ -f "$_pm_script" ]; then
  timeout 60 bash "$_pm_script" "$TICKET_ID" --exit-code "$EXIT_CODE" 2>&1 || true
fi

# ── Outcome write ───────────────────────────────────────────────────────────
# Replaces the old STEP_6-only outcome write and the trap handler's
# idempotency-guarded write. Uses a tail-check guard: only skips if the
# LAST substantive line in the log is an outcome — prevents stale outcomes
# from crash-resume from blocking a fresh write (F10 fix).

# Refused (two-user deployment): what the run did is not known, so no outcome
# and no run record. Never "completed" from a log this side did not read.
if ! wz_view "$LOG_FILE"; then
  echo "[pipeline-finalize] WARN: the pipeline log was refused; no outcome written" >&2
  exit "${EXIT_CODE}"
fi
LOG_VIEW="$_WZ_PATH"

if [ ! -f "$LOG_FILE" ]; then
  exit "${EXIT_CODE}"
fi

# Derive outcome summary from log evidence, not exit code alone (F07 fix).
# EXIT_CODE==0 is checked before the *generic* grep-based failure branches
# below (gate-stop, VERIFY_EXHAUSTED, ...): this function is called at every
# router exit point, and on a long-lived, multi-generation pipeline log a
# ticket that failed early in a superseded earlier generation but went on to
# genuinely complete would otherwise have its final "completed: STEP_6"
# outcome permanently overwritten by that stale historical marker — those
# grep checks have no notion of "was this later resolved," same class of bug
# as the zombie-detection fix in detect-resume.sh.
#
# The two hold checks are deliberately evaluated *before* EXIT_CODE==0
# instead (FINALIZE_FALSE_SUCCESS_OUTCOME, issue #357): STEP_2_5's gate-held
# call site, and any call site that reaches STEP_6 with an unreleased human
# hold still open, both pass `EXIT_CODE=0` on purpose — a hold is not a
# crash — so treating a clean exit code as proof of "just succeeded" was
# always wrong for exactly the two call sites that rely on it most. Both
# checks are narrowly scoped to "no resolution *after* the last hold record"
# the same way `_pf_has_unreleased_human_hold` already was, so a hold that
# really was resolved earlier in a resumed run's history still correctly
# yields "completed" — this is not a blanket revert of the F07 fix above,
# only a correction for the two outcomes a hold can leave unambiguous
# evidence for.
#
# The three failure lookups below (gate-stop, VERIFY_EXHAUSTED,
# PR_FEEDBACK_EXHAUSTED) read the current run only: the lines from the last
# `META|run-id` line to the end, the boundary exit-path.sh's
# `_exitpath_run_window` and run-summary.sh use. A log with no run-id line is
# read whole. A code that an earlier, resolved run wrote is not this run's
# outcome: this run then ends `stopped: exit <n>`, which fleet reads as not
# finished (`fleet_ticket_terminal_state`: gate-stopped).
_pf_run_start=$(grep -n '|META|run-id|info|' "$LOG_VIEW" 2>/dev/null | tail -1 | cut -d: -f1) || _pf_run_start=""
_pf_run_window=$(tail -n "+${_pf_run_start:-1}" "$LOG_VIEW" 2>/dev/null) || _pf_run_window=""

_outcome_summary=""
if [ -n "$OUTCOME_OVERRIDE" ]; then
  _outcome_summary="$OUTCOME_OVERRIDE"
elif _pf_has_unreleased_human_hold "$LOG_VIEW"; then
  _outcome_summary="held: human"
elif _pf_has_unreleased_gate_hold "$LOG_VIEW"; then
  _outcome_summary="held: gate"
elif [ "$EXIT_CODE" -eq 0 ]; then
  _outcome_summary="completed: STEP_6"
elif grep -q '|META|gate-stop|fail|' <<<"$_pf_run_window" 2>/dev/null; then
  _gs_code=$(grep '|META|gate-stop|fail|' <<<"$_pf_run_window" | tail -1 | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i==NF?"":"|")}')
  _outcome_summary="stopped: gate-stop ${_gs_code}"
elif grep -q 'VERIFY_EXHAUSTED' <<<"$_pf_run_window" 2>/dev/null; then
  _outcome_summary="stopped: VERIFY_EXHAUSTED"
elif grep -q 'PR_FEEDBACK_EXHAUSTED' <<<"$_pf_run_window" 2>/dev/null; then
  _outcome_summary="stopped: PR_FEEDBACK_EXHAUSTED"
else
  _outcome_summary="stopped: exit ${EXIT_CODE}"
fi

# Tail-check guard: skip only if the LAST line is an outcome entry (F10 fix).
# A grep anywhere in the log means nothing — crash-resume leaves stale outcomes
# mid-log. Only a tail-match indicates this run already wrote outcome. Either
# way, the post-outcome sequence below still runs — it is guarded on its own
# run_id idempotency key, independent of this outcome-write guard, so a
# retried finalize call reaches it even when the outcome line was written by
# an earlier call.
_last_line=$(tail -1 "$LOG_VIEW" 2>/dev/null || true)
if ! grep -q '|META|outcome|info|' <<<"$_last_line"; then
  # GitHub #525: a PR the log names without a `META|pr-created` record (an
  # agent paraphrased ticket-verify's capture step) gets one now, before the
  # outcome line — run-summary.sh needs its repo, or merge-poll records
  # `unknown-repo` and blocked-by dependents are held after the merge.
  if [ -f "$_PF_LIB_DIR/pr-evidence.sh" ]; then
    (
      source "$_PF_LIB_DIR/pr-evidence.sh" && pr_evidence_backfill "$LOG_FILE" "$TICKET_ID"
    ) >/dev/null 2>&1 || true
  fi
  wz_append "$LOG_FILE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|outcome|info|${_outcome_summary}"
fi

_pf_post_outcome "$TICKET_ID" "$EXIT_CODE" "$LOG_FILE" || true

# ── Outbox drain (tracker-event-board-pusher, Phase B2) ─────────────────────
# pipeline-finalize.sh is called at every router exit point — success and
# gate-held/human-hold exits alike (this file's own header comment) — which
# makes it the one place that already runs on every clean exit regardless of
# outcome. A fleetd-down run (fleetd's own pusher.py pass never runs) would
# otherwise leave this ticket's outbox undrained until fleetd next starts;
# draining here closes that gap for the common "no fleetd" case without a
# second exit-path convention. Best-effort and never fatal: a drain failure
# is retried on the next drain (either this script's next invocation, or
# fleetd's pusher once it runs), never blocks the router's own exit.
_od_script="$HOME/.claude/skills/ticket-flow/outbox-drain.sh"
if [ -n "$_pf_sr" ]; then
  # The root's own copy, or no drain (warned about above).
  _od_script="${_pf_sr%/lib}/ticket-flow/outbox-drain.sh"
elif [ ! -f "$_od_script" ]; then
  source "$_PF_LIB_DIR/plugin-cache.sh" 2>/dev/null || true
  _od_script=$(tap_cache_find ticket-auto-pipeline skills/ticket-flow/outbox-drain.sh 2>/dev/null || true)
fi
if [ -n "$_od_script" ] && [ -f "$_od_script" ]; then
  bash "$_od_script" "$TICKET_ID" >/dev/null 2>&1 || true
fi

exit "${EXIT_CODE}"
