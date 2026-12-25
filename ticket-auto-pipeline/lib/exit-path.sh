#!/usr/bin/env bash
# exit-path.sh — deterministic reduction of a finished run to one exit path,
# and the failure classification built on top of it
# (run-failure-classification, langfuse-evidence-layer Phase 5).
#
# `_derive_exit_path` is extracted **verbatim** from `pipeline-postmortem.sh`
# (SC1): the post-mortem sources this file in place of its own inline
# definition, so there is exactly one implementation shared by both callers
# rather than two copies that will eventually drift. It is unmodified from
# its original form — same globals ($LOG_FILE, $EXIT_CODE), same behaviour.
#
# `derive_failure_class`/`derive_failure_phase` are new: a closed, ordered
# failure vocabulary derived from evidence the pipeline already writes (the
# pipeline log's own `META` lines), with no new evidence and no model
# invocation (run-failure-classification spec). Colocated here rather than
# in a third file because classification is built directly on the exit-path
# reduction above and on the same log-reading conventions.
#
# Sourcing this file alone has no side effects: it defines functions only,
# runs no analysis, writes no log entry, files no issue, and creates no
# temporary directory or state (task 10.1's acceptance test). No top-level
# execution, no `set` flags of its own — the caller's shell options apply.
#
# One narrow exception (FINALIZE_FALSE_SUCCESS_OUTCOME, issue #357):
# *calling* `derive_failure_class` appends one `META|failure-class-override`
# line to its own `LOG_FILE` argument, and only in the one case where the
# completed-outcome invariant below actually suppresses non-`none` evidence
# — never on a call that returns unchanged. This is an observability
# breadcrumb, not new evidence or a routing decision: nothing reads this key
# today, classification behaviour is unchanged, and the write is fail-soft
# (`|| true`) so it can never turn a read into an error. It exists so a
# future hold/park mechanism that forgets to add its own
# `_pf_has_unreleased_*` check to `pipeline-finalize.sh`'s outcome chain
# doesn't silently lose the very signal that caught #357 — the override
# firing on real evidence is now visible in the log it fired against,
# instead of only in this function's return value.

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

# ── Current-run window (#821) ──────────────────────────────────────────────────

# _exitpath_run_window LOG_FILE
# Prints the current run's lines: from the last `META|run-id` line
# (inclusive) to EOF, the same boundary run-summary.sh's
# `run_summary_window` and pr-evidence.sh's `_pe_window` use. A log with no
# run-id line (pre-run-identity) is printed whole. Without this window a
# gate-stop from an earlier, held run was reported as the exit path of a
# later run that completed normally (#821).
_exitpath_run_window() {
  local log_file="$1" start log_view
  wz_view "$log_file" || return 1
  log_view="$_WZ_PATH"
  [ -f "$log_file" ] || return 0
  start=$(grep -n '|META|run-id|info|' "$log_view" 2>/dev/null | tail -1 | cut -d: -f1) || start=""
  if [ -n "$start" ]; then
    tail -n "+${start}" "$log_view" 2>/dev/null
  else
    cat "$log_view" 2>/dev/null
  fi
}

# ── Exit-path derivation (SC1 — from pipeline-postmortem.sh) ──────────────────
# Reads only the current run's window of $LOG_FILE (#821).

_derive_exit_path() {
  local tmp="$1" _win
  _win=$(_exitpath_run_window "$LOG_FILE")

  # Gate-stop takes priority, but detect exhaustion wrapped as gate-stop
  # (F15: production writes exhaustion as META|gate-stop|fail|VERIFY_EXHAUSTED)
  if grep -q '|META|gate-stop|fail|' <<<"$_win" 2>/dev/null; then
    local _code
    _code=$(grep '|META|gate-stop|fail|' <<<"$_win" | tail -1 | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i==NF?"":"|")}')
    case "$_code" in
    VERIFY_EXHAUSTED) echo "verify-exhausted" ;;
    PR_FEEDBACK_EXHAUSTED) echo "pr-feedback-exhausted" ;;
    PR_REVIEW_EXHAUSTED) echo "pr-review-exhausted" ;;
    *) echo "gate-stop:${_code}" ;;
    esac
    return
  fi

  # Router error
  if grep -q '|META|router-error|' <<<"$_win" 2>/dev/null; then
    echo "router-error"
    return
  fi

  # Fleet kill
  if grep -q 'stopped: fleet-kill' <<<"$_win" 2>/dev/null; then
    echo "fleet-kill"
    return
  fi

  # Non-zero exit code with no clear signal
  if [ "${EXIT_CODE:-0}" -ne 0 ]; then
    echo "interrupted:exit-code-${EXIT_CODE}"
    return
  fi

  # Default: reached STEP_6
  echo "completed"
}

# ── Failure classification (run-failure-classification) ────────────────────────

#: Verifiers whose FAIL verdict means an actual test/build/UAT run failed,
#: as opposed to a review-shaped verifier (gate_check, critique,
#: adversarial_review, pr_review, audit, regression_guard).
_FAILURE_TEST_VERIFIERS=" implement_tests playwright_uat build_only live_backend "

# Reads the JSON payload (fields 5+) of one `META|<key>|` line, joined with
# the awk pattern every consumer of these lines uses (never `cut -f5` — see
# pipeline-log-format.md's MSG-parsing rule; a `|` inside the JSON silently
# truncates under `cut`).
_exitpath_json_field() {
  echo "$1" | awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}'
}

# _failure_has_test_verifier_fail LOG_FILE
# A FAIL verdict from one of the test-running verifiers (test_failure, ahead
# of the generic gate-stop/orchestration branches — SC6's precedence is fixed
# regardless of what shape the exit path itself took).
_failure_has_test_verifier_fail() {
  local log_file="$1" line json verifier verdict log_view
  wz_view "$log_file" || return 1
  log_view="$_WZ_PATH"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    json=$(_exitpath_json_field "$line")
    verdict=$(echo "$json" | jq -r '.verdict // empty' 2>/dev/null)
    [ "$verdict" = "FAIL" ] || continue
    verifier=$(echo "$json" | jq -r '.verifier // empty' 2>/dev/null)
    case "$_FAILURE_TEST_VERIFIERS" in
    *" ${verifier} "*) return 0 ;;
    esac
  done < <(grep '|META|verifier-result|' "$log_view" 2>/dev/null)
  return 1
}

# _failure_has_any_fail_verdict LOG_FILE
# The agent_failure fallback's evidence: any other failing verifier result,
# or a failing phase-inspector verdict.
_failure_has_any_fail_verdict() {
  local log_file="$1" line json verdict log_view
  wz_view "$log_file" || return 1
  log_view="$_WZ_PATH"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    json=$(_exitpath_json_field "$line")
    verdict=$(echo "$json" | jq -r '.verdict // empty' 2>/dev/null)
    [ "$verdict" = "FAIL" ] || [ "$verdict" = "BLOCK" ] && return 0
  done < <(grep '|META|verifier-result|' "$log_view" 2>/dev/null)

  local inspector_line inspector_json
  inspector_line=$(grep '|META|phase-inspector|' "$log_view" 2>/dev/null | tail -1)
  if [ -n "$inspector_line" ]; then
    inspector_json=$(_exitpath_json_field "$inspector_line")
    verdict=$(echo "$inspector_json" | jq -r '.verdict // empty' 2>/dev/null)
    [ "$verdict" = "FAIL" ] && return 0
  fi
  return 1
}

# _derive_failure_class_evidence LOG_FILE OUTCOME
# The original ten-branch precedence chain (eleven since readiness-as-
# evidence added the `readiness` branch), unchanged in behaviour — pulled
# out of `derive_failure_class` so the completed-outcome invariant (check 0
# below) can compute "what would this have classified as" without
# duplicating the chain, purely to decide whether its own override actually
# suppressed something worth a breadcrumb for. `OUTCOME` is passed in rather
# than re-read so both the invariant and this chain see the exact same
# value from one `grep` (there's no window where they could disagree).
_derive_failure_class_evidence() {
  local log_file="$1" outcome="$2" log_view
  wz_view "$log_file" || return 1
  log_view="$_WZ_PATH"

  # 1. human_intervention — a hold with no corresponding release entry. A
  #    released hold never leaves `held: human` as the *final* outcome line
  #    (pipeline-finalize.sh only ever writes it for an unreleased request).
  if grep -q '^held: human' <<<"$outcome"; then
    echo "human_intervention"
    return
  fi

  local exit_path
  exit_path=$(LOG_FILE="$log_file" EXIT_CODE="${EXIT_CODE:-0}" _derive_exit_path "")
  # The two line checks below read the current run only, as the exit path
  # does (#821): a hold or stop that an earlier run resolved is not evidence
  # for this one.
  local run_win
  run_win=$(_exitpath_run_window "$log_file") || run_win=""

  # 2. readiness — a Definition-of-Ready stop: a gate-stop code naming a
  #    readiness failure, or a plan-missing entry-gate hold. Checked ahead of
  #    approval_gate/review_failure/orchestration_failure below (readiness-
  #    as-evidence, Decision 9) so these DoR-specific stops are counted
  #    distinctly instead of folding into a more generic sibling class.
  #    The plan-missing case is matched from the `GATE|gate|fail|held: plan
  #    missing` pipeline-log line itself, not from `$outcome` —
  #    `pipeline-finalize.sh` writes the bare literal `"held: gate"` for
  #    every unreleased gate hold, plan-missing or not, with no reason text;
  #    the reason only exists in that log line (gate-check.sh).
  case "$exit_path" in
  gate-stop:TICKET_NOT_READY* | gate-stop:PLANNED_BODY_INCOMPLETE* | gate-stop:CRITIQUE_BLOCKED*)
    echo "readiness"
    return
    ;;
  esac
  if grep -q '|GATE|gate|fail|held: plan missing' <<<"$run_win" 2>/dev/null; then
    echo "readiness"
    return
  fi

  # 3. approval_gate — a revoked approval, or held at the gate with no resume.
  if grep -q '^held: gate' <<<"$outcome"; then
    echo "approval_gate"
    return
  fi
  if grep -q '|META|gate-stop|fail|APPROVAL_REVOKED' <<<"$run_win" 2>/dev/null; then
    echo "approval_gate"
    return
  fi

  # 4. verification_failure — verify-retry exhaustion. `_derive_exit_path`
  #    normally reduces this to the bare "verify-exhausted" string, but real
  #    logs were found (task 10.10 replay) carrying trailing detail after the
  #    code (e.g. "ADVERSARIAL_BLOCKED — <description>"), which defeats that
  #    exact-string reduction and leaves the raw `gate-stop:VERIFY_EXHAUSTED…`
  #    shape instead — matched here too so the same real-world code shape
  #    that broke review_failure below cannot silently misclassify this one.
  case "$exit_path" in
  verify-exhausted | gate-stop:VERIFY_EXHAUSTED*)
    echo "verification_failure"
    return
    ;;
  esac

  # 5. review_failure — review/review-feedback exhaustion, an unparseable
  #    review verdict, or a blocked adversarial review. `ADVERSARIAL_BLOCKED`
  #    and `CRITIQUE_BLOCKED` are the two names for the same gate-stop that
  #    have drifted across docs, but `CRITIQUE_BLOCKED` is now peeled off
  #    earlier by the readiness branch above (readiness-as-evidence,
  #    Decision 9) — it can no longer reach this branch. Matched by prefix,
  #    not exact string — see the task-10.10 finding above.
  case "$exit_path" in
  pr-feedback-exhausted | pr-review-exhausted | \
    gate-stop:PR_FEEDBACK_EXHAUSTED* | gate-stop:PR_REVIEW_EXHAUSTED* | \
    gate-stop:PR_REVIEW_VERDICT_UNPARSEABLE* | gate-stop:ADVERSARIAL_BLOCKED* | \
    gate-stop:REVIEW_HEAD_UNSTABLE*)
    echo "review_failure"
    return
    ;;
  esac

  # 6. test_failure — a failing test-running verifier, no higher-precedence
  #    branch matched.
  if _failure_has_test_verifier_fail "$log_file"; then
    echo "test_failure"
    return
  fi

  # 7. orchestration_failure — a router error, or any structural gate-stop.
  #    Every gate-stop code not already peeled off by a more specific branch
  #    above is, by construction, an orchestration-level halt: the pipeline's
  #    own dispatcher stopped it, not an external test/review/timeout/infra
  #    signal. Named codes are listed for readability; the trailing `gate-stop:*`
  #    case is the actual catch-all so a code added later is not silently
  #    left unclassified.
  if [ "$exit_path" = "router-error" ]; then
    echo "orchestration_failure"
    return
  fi
  case "$exit_path" in
  gate-stop:EXEC_NO_ARTIFACT* | gate-stop:COMPLEXITY_ARTIFACT_MISMATCH* | \
    gate-stop:CRITIQUE_NOT_RUN* | gate-stop:CRITIQUE_SCORE_MISSING* | \
    gate-stop:BRANCH_DIRECTIVE_INVALID* | gate-stop:REMEDIATION_BRIEF_TRUNCATED* | \
    gate-stop:RECONCILE_EXHAUSTED*)
    echo "orchestration_failure"
    return
    ;;
  gate-stop:*)
    echo "orchestration_failure"
    return
    ;;
  esac
  # RETURN_INCOMPLETE only counts when the run did not go on to complete —
  # task 10.10's replay found real runs held mid-IMPLEMENT_RETRY that
  # resolved the incompleteness and finished cleanly on a later attempt; a
  # stale, already-resolved warning must not override "completed" (SC6: a
  # clean run is classified none, not left carrying an earlier attempt's scar).
  if [ "$exit_path" != "completed" ] &&
    grep -q '|META|gate-warn|info|RETURN_INCOMPLETE' "$log_view" 2>/dev/null; then
    echo "orchestration_failure"
    return
  fi

  # 8. timeout — a fleet-kill whose recorded reason names a stall or
  #    watchdog anomaly (run-failure-classification SC7; the anomaly reaches
  #    this outcome line via fleet-monitor.sh's kill-reason threading).
  if [ "$exit_path" = "fleet-kill" ] && grep -qiE 'stall|watchdog' <<<"$outcome"; then
    echo "timeout"
    return
  fi

  # 9. infrastructure_failure — any other fleet-kill, a worker API error, or
  #    a non-zero exit with no clearer signal.
  if [ "$exit_path" = "fleet-kill" ]; then
    echo "infrastructure_failure"
    return
  fi
  if grep -q '|META|worker-api-error|' "$log_view" 2>/dev/null; then
    echo "infrastructure_failure"
    return
  fi
  case "$exit_path" in
  interrupted:exit-code-*)
    echo "infrastructure_failure"
    return
    ;;
  esac

  # 10. agent_failure — a failing phase-inspector verdict or another failing
  #    verifier result, no higher-precedence branch matched.
  if _failure_has_any_fail_verdict "$log_file"; then
    echo "agent_failure"
    return
  fi

  # 11. none — a clean run.
  echo "none"
}

# _log_failure_class_override LOG_FILE SUPPRESSED_CLASS OUTCOME
# Appends one `META|failure-class-override|info|{json}` breadcrumb —
# observability only, see the file-header note above. Fail-soft: a write
# failure (read-only filesystem, missing dir, ...) never surfaces to the
# caller, since this must never turn a pure classification read into an
# error.
_log_failure_class_override() {
  local log_file="$1" suppressed_class="$2" outcome="$3"
  wz_append "$log_file" "$(
    printf '%s|META|failure-class-override|info|' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    jq -nc --arg class "$suppressed_class" --arg outcome "$outcome" \
      '{suppressed_class: $class, outcome: $outcome, reason: "completed outcome overrides evidence-based failure_class"}' 2>/dev/null
  )" 2>/dev/null || true
}

# derive_failure_class LOG_FILE
# Exactly one class from the closed vocabulary, by first match in a fixed
# precedence order. `EXIT_CODE`/`LOG_FILE` are set for the `_derive_exit_path`
# sub-call the same way pipeline-postmortem.sh's own argument parsing sets
# them — a caller with neither available passes EXIT_CODE=0 (the "no signal"
# default `_derive_exit_path` itself already treats as unremarkable).
# A log control is refused (two-user deployment) has no class: nothing is
# printed, rc 1. Never `none`, which is a clean run.
derive_failure_class() {
  local log_file="$1" log_view
  wz_view "$log_file" || return 1
  log_view="$_WZ_PATH"
  [ -f "$log_file" ] || {
    echo "none"
    return
  }

  # META|outcome's MSG is a bare string (not JSON) for every branch this
  # classifier reads.
  local outcome
  outcome=$(grep '|META|outcome|info|' "$log_view" 2>/dev/null | tail -1 | awk -F'|' '{for(i=5;i<=NF;i++) printf "%s%s", $i, (i==NF?"":"|")}')

  local evidence_class
  evidence_class=$(_derive_failure_class_evidence "$log_file" "$outcome")

  # 0. Invariant: a `completed` outcome never carries a non-`none`
  #    failure_class (FINALIZE_FALSE_SUCCESS_OUTCOME, issue #357).
  #    pipeline-finalize.sh only ever writes "completed: STEP_6" once a run
  #    has genuinely reached STEP_6 with no unreleased hold open (see its
  #    own outcome-derivation comment) — an earlier gate-stop/
  #    VERIFY_EXHAUSTED/... marker still sitting in this log is exactly the
  #    resolved-then-completed case `_derive_failure_class_evidence` has no
  #    way to see past on its own (it reads for evidence anywhere in the
  #    log, not "was this later resolved"), the same staleness class the
  #    RETURN_INCOMPLETE branch inside it already special-cased for itself
  #    alone. Checked first so every later branch inherits the guarantee
  #    instead of needing its own copy of it.
  if grep -q '^completed:' <<<"$outcome"; then
    # Breadcrumb only when the override actually did something — a clean
    # run's evidence chain already returns "none" on its own, and logging
    # a no-op override on every completed run would just be noise nothing
    # can distinguish from a real one.
    if [ "$evidence_class" != "none" ]; then
      _log_failure_class_override "$log_file" "$evidence_class" "$outcome"
    fi
    echo "none"
    return
  fi

  echo "$evidence_class"
}

# derive_failure_phase LOG_FILE
# The phase of the last failing entry, or the phase associated with the
# gate-stop that ended the run. `none` for a clean run.
derive_failure_phase() {
  local log_file="$1" log_view
  wz_view "$log_file" || return 1
  log_view="$_WZ_PATH"
  [ -f "$log_file" ] || {
    echo "none"
    return
  }

  if [ "$(derive_failure_class "$log_file")" = "none" ]; then
    echo "none"
    return
  fi

  # Most specific: the phase recorded on the last failing/blocked
  # verifier-result line.
  local last_fail_line last_fail_json phase
  # The loop reads a here-string, not a pipe: it breaks at the first match,
  # and a writer still feeding a pipe would then die of SIGPIPE, which
  # pipefail + errexit in a direct caller turn into a silent exit 141 (#656).
  last_fail_line=$(while IFS= read -r line; do
    last_fail_json=$(_exitpath_json_field "$line")
    verdict=$(echo "$last_fail_json" | jq -r '.verdict // empty' 2>/dev/null)
    if [ "$verdict" = "FAIL" ] || [ "$verdict" = "BLOCK" ]; then
      echo "$line"
      break
    fi
  done <<<"$(grep '|META|verifier-result|' "$log_view" 2>/dev/null | tac)")
  if [ -n "$last_fail_line" ]; then
    phase=$(echo "$(_exitpath_json_field "$last_fail_line")" | jq -r '.phase // empty' 2>/dev/null)
    if [ -n "$phase" ]; then
      echo "$phase"
      return
    fi
  fi

  # Next: the phase of the log's most recent `|fail|` bracket terminal.
  local last_bracket_fail
  # `|| true`: a grep that matches nothing fails the pipeline under pipefail,
  # and a direct `set -e` caller would exit instead of reaching the fallbacks.
  last_bracket_fail=$(grep -E '^[^|]*\|[A-Za-z-]+\|[^|]*\|fail\|' "$log_view" 2>/dev/null | grep -v '|META|' | tail -1) || true
  if [ -n "$last_bracket_fail" ]; then
    echo "$last_bracket_fail" | awk -F'|' '{print $2}'
    return
  fi

  # Gate-stop and fleet-kill both name no phase field of their own — fall
  # back to the phase of the log's last non-META line before the halt, which
  # is the phase that was actually running when it happened.
  phase=$(grep -v '|META|' "$log_view" 2>/dev/null | tail -1 | awk -F'|' '{print $2}') || true
  if [ -n "$phase" ]; then
    echo "$phase"
    return
  fi

  echo "none"
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  case "${1:-}" in
  class)
    derive_failure_class "$2"
    ;;
  phase)
    derive_failure_phase "$2"
    ;;
  *)
    echo "Usage: exit-path.sh class|phase LOG_FILE" >&2
    exit 1
    ;;
  esac
fi
