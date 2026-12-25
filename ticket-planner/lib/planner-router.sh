#!/usr/bin/env bash
# planner-router.sh — Phase router for the ticket-planner.
#
# The router is the deterministic core. It reads the state log, derives the
# current phase, validates transitions, and dispatches phases as isolated agents.
# It performs no reasoning of its own — it is a state machine executor.
#
# Pattern copied deliberately from ticket-auto: state lives in a durable log,
# resume re-derives position by re-reading the log.
#
# Sourceable library — no set -euo pipefail.

_source_if_missing() {
  local name="$1" path="$2"
  if ! declare -f "$name" >/dev/null 2>&1; then
    [ -f "$path" ] && source "$path"
  fi
}

# Source sibling libraries. BASH_SOURCE is the only lookup that cannot depend on
# CLAUDE_PLUGIN_ROOT being set — an unset-or-wrong value used to leave the router
# silently unsourced (it fell back to "." — the caller's cwd).
_PLANNER_ROUTER_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_source_if_missing "planner_initiative_dir" "${_PLANNER_ROUTER_LIB_DIR}/planner-state.sh"
# The goldfish lens (planner-goldfish-review): sourced here too, so a shell
# that sources only the router has the NEXT and APPLY its `pre` gate names.
_source_if_missing "planner_goldfish_due" "${_PLANNER_ROUTER_LIB_DIR}/planner-goldfish.sh"
# Phase results bash derives from artifacts (seam-bash-derives): the `post`
# gate records Specify's spec list, `pre` re-checks it before Review.
_source_if_missing "planner_specify_result_ensure" "${_PLANNER_ROUTER_LIB_DIR}/planner-phase-results.sh"
# Same reason for the review panel (planner-persona-panel): step 1e re-sources
# only the router before it calls planner_panel_next / planner_review_lenses_next.
_source_if_missing "planner_panel_due" "${_PLANNER_ROUTER_LIB_DIR}/planner-panel.sh"

# ── Phase dispatch ─────────────────────────────────────────────────────────────

# Dispatch a single phase. Spawns an isolated agent for the phase.
# The agent writes state log entries directly (same pattern as ticket-auto agents
# writing to pipeline log).
#
# Usage: planner_phase_dispatch <initiative_id> <phase> [idea]
# Returns: 0 on success, non-zero on failure.
planner_phase_dispatch() {
  local initiative_id="$1" phase="$2" idea="${3:-}"
  local state_dir
  state_dir=$(planner_initiative_dir "$initiative_id") || return 1

  # Write phase start entry
  planner_state_write "$initiative_id" "$phase" "dispatch" "start" "spawning ${phase} agent"

  # The actual agent spawn is done by the skill file (SKILL.md) — this function
  # provides the routing decision. The skill file reads the phase from the router
  # and spawns the appropriate agent type.
  #
  # This separation mirrors ticket-auto: the router determines what to do next;
  # the skill file orchestrates agent spawns with appropriate context.

  echo "PLANNER_PHASE=$phase"
  echo "PLANNER_INITIATIVE=$initiative_id"
  echo "PLANNER_STATE_DIR=$state_dir"
  if [ -n "$idea" ]; then
    echo "PLANNER_IDEA=$idea"
  fi
}

# ── Full run ───────────────────────────────────────────────────────────────────

# Run the planner from the current position to completion (or until a hold phase).
#
# The router loops: derive position → dispatch phase → wait for completion →
# read state log to determine next phase → repeat.
#
# Phases that require a human hold (if configured) will pause the loop.
#
# Usage: planner_run <initiative_id> [idea]
# Returns: 0 on completion, non-zero if a phase fails.
planner_run() {
  local initiative_id="$1" idea="${2:-}"
  local next_phase

  # Initialize state if needed
  if [ ! -f "$(planner_state_log "$initiative_id")" ]; then
    if [ -z "$idea" ]; then
      echo "ERROR: no state log and no idea provided — cannot initialize" >&2
      return 1
    fi
    planner_state_init "$initiative_id" "$idea"
  fi

  # Read the idea from state log if not provided
  if [ -z "$idea" ]; then
    idea=$(planner_state_read "$initiative_id" | grep '|META|idea|' | tail -1 | cut -d'|' -f5)
  fi

  # Main loop
  while true; do
    next_phase=$(planner_position_derive "$initiative_id")

    if [ -z "$next_phase" ]; then
      echo "PLANNER_COMPLETE=true"
      echo "PLANNER_INITIATIVE=$initiative_id"
      return 0
    fi

    echo "PLANNER_NEXT_PHASE=$next_phase"
    echo "PLANNER_INITIATIVE=$initiative_id"
    echo "PLANNER_IDEA=$idea"

    # The skill file reads PLANNER_NEXT_PHASE and spawns the agent.
    # When the agent completes, it writes done/fail to the state log.
    # The router then loops and re-derives position.
    break
  done
}

# ── Stop conditions and the create gate ────────────────────────────────────────
#
# Phases 1-7 write only to disk; EpicGen (phase 8) is the first Linear write. The
# planner therefore stops after Crosscheck *by default* — that is a constant, not
# runtime state, so there is nothing that can fail to propagate and no flag whose
# absence silently authorizes creation.
#
# Crosscheck (#178) is the last artifact-only phase, not Consensus — it runs
# unconditionally, authorized or not, because it only reads and cross-references
# artifacts already on disk. A blocking finding halts the dispatch loop right
# there (see planner-crosscheck.sh), before this gate is even reached.
#
# Proceeding past that boundary takes a separate, deliberate invocation:
#
#   /ticket-planner resume <INIT_ID> --create
#
# which records `META|create-authorized|done` in the state log *before* the loop
# starts. Every later check re-reads that entry from disk, so the authorization
# survives a crashed router, a killed agent, and the process boundary between
# every pair of phases — exactly as the retry budget survives them.
#
# `--until <Phase>` narrows the stop further and is persisted the same way. When
# both apply the earliest wins: `--until TicketGen` without `--create` still
# stops at Crosscheck.
#
# Nothing here reads the environment. An `export` at argument-parsing time is
# gone by the next phase iteration — that was #144.

# Last artifact-only phase. EpicGen, the phase after it, is the first Linear write.
PLANNER_DRY_RUN_PHASE="Crosscheck"

# The phase after which creation must be explicitly authorized.
PLANNER_CREATE_GATE_PHASE="Crosscheck"

# Phases that create or mutate Linear entities. Gated on create-authorization.
PLANNER_LINEAR_WRITE_PHASES="EpicGen TicketGen"

# Has the operator authorized Linear entity creation for this initiative?
# Usage: planner_create_authorized <initiative_id>
# Returns: 0 when authorized, 1 otherwise.
planner_create_authorized() {
  local initiative_id="$1"
  planner_config_is_set "$initiative_id" "create-authorized"
}

# Record the operator's `--create` authorization. Persisted before the loop
# starts so a crash between here and EpicGen does not lose it — `resume` without
# the flag then still proceeds, because the decision lives on disk, not in a
# variable that died with the process.
#
# Usage: planner_authorize_create <initiative_id> [note]
planner_authorize_create() {
  local initiative_id="$1" note="${2:-operator passed --create}"
  planner_config_set "$initiative_id" "create-authorized" "$note"
}

# Is <phase> one that writes to Linear?
# Usage: planner_phase_writes_linear <phase>
planner_phase_writes_linear() {
  case " ${PLANNER_LINEAR_WRITE_PHASES} " in
  *" $1 "*) return 0 ;;
  *) return 1 ;;
  esac
}

# Refuse to dispatch a Linear-write phase without authorization.
# The dispatch loop calls this immediately before spawning each phase agent; the
# EpicGen and TicketGen prompts re-check it inside the agent. Two disk-backed
# guards, because the failure mode being prevented is silent entity creation.
#
# Usage: planner_create_gate_check <initiative_id> <phase>
# Returns: 0 to proceed, 1 to refuse (reason on stderr).
planner_create_gate_check() {
  local initiative_id="$1" phase="$2"

  planner_phase_writes_linear "$phase" || return 0
  planner_create_authorized "$initiative_id" && return 0

  echo "ERROR: ${phase} creates Linear entities and this initiative is not authorized to." >&2
  echo "Review the artifacts, then run: /ticket-planner resume ${initiative_id} --create" >&2
  return 1
}

# Persist an explicit --until stop point. Pass an empty value (or "none") to
# clear one an earlier invocation set — which is what --create does when it is
# not itself narrowing the run.
#
# Usage: planner_stop_after_set <initiative_id> <phase_or_empty>
planner_stop_after_set() {
  local initiative_id="$1" phase="${2:-}"
  planner_config_set "$initiative_id" "stop-after" "${phase:-none}"
}

# Resolve the effective stop phase for an initiative, entirely from disk.
#
# Usage: planner_stop_phase <initiative_id>
# Output: phase name on stdout, or empty when the run should go to completion.
planner_stop_phase() {
  local initiative_id="$1"
  local -a candidates=()
  local until_phase

  if [ -z "$initiative_id" ]; then
    echo "planner-router: planner_stop_phase requires an initiative ID" >&2
    return 1
  fi

  until_phase=$(planner_config_get "$initiative_id" "stop-after")
  [ -n "$until_phase" ] && candidates+=("$until_phase")

  # The create gate: unauthorized runs stop on the last artifact-only phase.
  if ! planner_create_authorized "$initiative_id"; then
    candidates+=("$PLANNER_CREATE_GATE_PHASE")
  fi

  [ "${#candidates[@]}" -eq 0 ] && {
    echo ""
    return 0
  }

  # Earliest wins — an --until before the create gate still stops the run there.
  local best="" best_idx=-1 phase idx
  for phase in "${candidates[@]}"; do
    idx=$(planner_phase_index "$phase") || continue
    if [ "$best_idx" -lt 0 ] || [ "$idx" -lt "$best_idx" ]; then
      best="$phase"
      best_idx="$idx"
    fi
  done

  echo "$best"
}

# Why did the run stop here? Used to build the operator-facing report, so the
# message distinguishes "you asked for this" from "creation needs authorizing".
#
# Usage: planner_stop_reason <initiative_id>
# Output: a one-line human-readable reason, or empty when there is no stop.
planner_stop_reason() {
  local initiative_id="$1"
  local stop until_phase
  stop=$(planner_stop_phase "$initiative_id") || return 1
  [ -z "$stop" ] && {
    echo ""
    return 0
  }

  until_phase=$(planner_config_get "$initiative_id" "stop-after")
  if [ -n "$until_phase" ] && [ "$until_phase" = "$stop" ]; then
    echo "--until ${stop}"
    return 0
  fi

  echo "creation not authorized — ${stop} is the last phase before any Linear write"
}

# Should the loop stop now that <phase> has completed?
# Usage: planner_should_stop_after <initiative_id> <phase>
# Returns: 0 to stop, 1 to keep dispatching.
planner_should_stop_after() {
  local initiative_id="$1" phase="$2"
  local stop
  stop=$(planner_stop_phase "$initiative_id") || return 1

  [ -z "$stop" ] && return 1
  [ "$phase" = "$stop" ] && return 0
  return 1
}

# Validate a --until value against the canonical phase sequence.
# The sequence is the single source of truth — never validate against a second list.
#
# Usage: planner_until_validate <until_phase> [initiative_id]
# Returns: 0 valid, 1 unknown phase, 2 phase already passed.
planner_until_validate() {
  local until_phase="$1" initiative_id="${2:-}"
  local -a phase_sequence
  planner_phase_sequence phase_sequence

  local until_idx
  # planner_phase_index returns 1 for an unknown name; tolerate it here so the
  # error is reported below rather than tripping a caller's errexit.
  until_idx=$(planner_phase_index "$until_phase" || true)
  if [ "$until_idx" -lt 0 ]; then
    local joined
    joined=$(printf '%s, ' "${phase_sequence[@]}")
    echo "ERROR: unknown phase '${until_phase}' for --until. Valid phases: ${joined%, }" >&2
    return 1
  fi

  # Nothing more to check for a fresh run — the position check needs a state log.
  if [ -z "$initiative_id" ] || [ ! -f "$(planner_state_log "$initiative_id")" ]; then
    return 0
  fi

  local current current_idx
  current=$(planner_position_derive "$initiative_id")
  if [ -z "$current" ]; then
    echo "ERROR: initiative '${initiative_id}' is already complete — --until ${until_phase} has nothing to stop." >&2
    return 2
  fi

  current_idx=$(planner_phase_index "$current" || true)
  if [ "$until_idx" -lt "$current_idx" ]; then
    echo "ERROR: --until ${until_phase} names a phase already passed — '${initiative_id}' is at ${current}." >&2
    return 2
  fi

  return 0
}

# ── Dispatch-loop halts ────────────────────────────────────────────────────────

# _planner_dispatch_consensus_facts <initiative_id> <loud|quiet> — what bash
# derives once Consensus's latest attempt ended `done` (seam-bash-derives
# slice 2): the canonical CITED_ARTIFACT questions in consensus.md, the typed
# OPEN_QUESTION lines under the consensus-questions-v1 marker
# (planner-consensus-questions-stop D2; rc 1 when consensus.md cannot be
# written), then phase-results/consensus.json. Nothing
# blocks on the dispositions yet: when the headings cannot be read there is no
# file, and `loud` (post) prints one WARNING; `quiet` (pre, every resume) does
# not repeat it. Idempotent; a no-op before Consensus has finished.
_planner_dispatch_consensus_facts() {
  local initiative_id="$1" mode="$2" err
  _planner_phase_done_ts "$(planner_state_log "$initiative_id")" Consensus >/dev/null || return 0
  _source_if_missing planner_cited_questions_sync "${_PLANNER_ROUTER_LIB_DIR}/planner-crosscheck-testdata.sh"
  planner_cited_questions_sync "$initiative_id" || {
    echo "ERROR: could not write the cited-artifact questions into consensus.md for '${initiative_id}'" >&2
    return 1
  }
  # planner-consensus-questions-stop D2: type the Open Questions bullets. The
  # marker check lives inside the sync, so an unmarked initiative returns at
  # once and its consensus.md is never opened for writing.
  _source_if_missing planner_consensus_questions_sync "${_PLANNER_ROUTER_LIB_DIR}/planner-consensus-gate.sh"
  if declare -f planner_consensus_questions_sync >/dev/null 2>&1; then
    planner_consensus_questions_sync "$initiative_id" || {
      echo "ERROR: could not type the Open Questions in consensus.md for '${initiative_id}'" >&2
      return 1
    }
  fi
  if ! err=$(planner_consensus_result_ensure "$initiative_id" 2>&1) && [ "$mode" = "loud" ]; then
    echo "WARNING: ${err:-could not record the Consensus dispositions} (nothing blocks on it yet)" >&2
  fi
  return 0
}

# planner_decisions_owner_line <initiative_id> — the create gate's decision
# counts line (planner-decisions-report slice B6, design D8) for a
# decisions-section-v1 initiative; nothing for any other, so an unmarked halt
# report and describer block keep their bytes. The report lib is loaded only
# once the marker is seen. Display only: always rc 0.
planner_decisions_owner_line() {
  local log
  log=$(planner_state_log "$1" 2>/dev/null) || return 0
  [ -f "$log" ] || return 0
  grep -q '^[^|]*|META|contract|start|decisions-section-v1$' "$log" 2>/dev/null || return 0
  if ! declare -f planner_decisions_counts_line >/dev/null 2>&1; then
    # shellcheck source=planner-decisions-report.sh
    source "${_PLANNER_ROUTER_LIB_DIR}/planner-decisions-report.sh" 2>/dev/null || return 0
  fi
  planner_decisions_counts_line "$1"
  return 0
}

# The dispatch loop's halt blocks (SKILL.md step 7), one call each. Every gate
# prints the operator report its inline SKILL.md block printed before
# skill-deterministic-extraction moved it here; fixtures/halt-goldens pins the
# bytes. A halt is a normal terminal outcome, never a retry.
#
# Usage: planner_dispatch_gate <gate> <initiative_id> <phase> <state_dir>
#   pre        the contract markers (only on the first Specify dispatch, and
#              consensus-questions-v1 on the first Consensus dispatch when
#              PLANNER_CONSENSUS_QUESTION_STOP is true),
#              step 1 (create gate), then the Consensus readiness gate and,
#              under the consensus-questions-v1 marker, the owner-question
#              stop (only when <phase> is Crosscheck), then step 1c (open Specify
#              decisions and parameter rows, when <phase> is Review, and
#              again when it is Crosscheck for a contract initiative —
#              planner-specify-parameters' second stop); last, for Review
#              only, once every check passed: when a goldfish run is due
#              (planner_goldfish_due, planner-goldfish-review) or a panel
#              seat is due (planner_panel_due, planner-persona-panel), one
#              line `SPAWN NEXT=<fn> APPLY=<fn> TIMEOUT=<ms>` for SKILL.md
#              step 1e
#   create | consensus | specify   one of those alone
#   crosscheck step 1a: runs Crosscheck; halts on a blocking finding
#   adr        Architecture parked on the ADR gate (Architecture only)
#   post       step 4a, after every agent phase: for Specify, bash records the
#              specs on disk in artifacts/phase-results/specify.json
#              (planner_specify_result_ensure, seam-bash-derives; rc 1 when it
#              cannot); for Consensus, bash writes the canonical
#              CITED_ARTIFACT questions into consensus.md and records the
#              finding dispositions in phase-results/consensus.json
#              (_planner_dispatch_consensus_facts, slice 2); for EpicGen,
#              a stop of the project gate that still stands halts
#              (planner_project_gate_held); then the adr gate. `pre` repeats both before Review and Crosscheck
#              respectively, so a router that died in between still writes them
#   stop       step 6: --until or the create gate stops the run after <phase>
# Returns: 0 proceed (nothing printed but a gate's own output), 3 halted (the
#          report is on stdout; the caller exits 0), 1 error (stderr; exit 1).
#          The SKILL.md idiom: `planner_dispatch_gate ... || exit $(($? == 3 ? 0 : 1))`
planner_dispatch_gate() {
  local gate="$1" initiative_id="$2" phase="$3" state_dir="$4" rc g
  case "$gate" in
  pre)
    # Specify about to run for the first time: mark the initiative as a
    # parameter-, ownership- and AC-precondition-contract one
    # (planner-specify-parameters, planner-crosscheck-ownership,
    # planner-ac-code-precondition), or Consensus about to run for the first
    # time with PLANNER_CONSENSUS_QUESTION_STOP=true: mark it a
    # consensus-questions-v1 one (planner-consensus-questions-stop D1), or
    # Crosscheck about to run before it ever started with
    # PLANNER_DECISIONS_SECTION=true: mark it a decisions-section-v1 one
    # (planner-decisions-report D6). Before the gates, so a halt cannot skip it.
    _planner_dispatch_contract_mark "$initiative_id" "$phase" || {
      echo "ERROR: could not record the parameter, ownership, AC precondition, ticket-body, open-gap-overlap, decisions-section or consensus-questions contracts for '${initiative_id}'" >&2
      return 1
    }
    if [ "$phase" = "Review" ]; then
      planner_specify_result_ensure "$initiative_id" || {
        echo "ERROR: could not record Specify's spec list for '${initiative_id}' (artifacts/phase-results/specify.json)" >&2
        return 1
      }
    fi
    if [ "$phase" = "Crosscheck" ]; then
      _planner_dispatch_consensus_facts "$initiative_id" quiet || return 1
    fi
    for g in create consensus specify; do
      rc=0
      planner_dispatch_gate "$g" "$initiative_id" "$phase" "$state_dir" || rc=$?
      [ "$rc" -eq 0 ] || return "$rc"
    done
    # The goldfish lens runs before Review through step 1e. With the flag off
    # planner_goldfish_due records `skip … DISABLED` and nothing is printed; a
    # missing lib prints nothing either.
    # The review panel (planner-persona-panel) runs beside it, off by default
    # too: with only the panel due the line names its NEXT and APPLY; with
    # both due, one line names the combined list, so every lens starts in one
    # response.
    [ "$phase" = "Review" ] || return 0
    _source_if_missing planner_goldfish_due "${_PLANNER_ROUTER_LIB_DIR}/planner-goldfish.sh"
    _source_if_missing planner_panel_due "${_PLANNER_ROUTER_LIB_DIR}/planner-panel.sh"
    local _gf=0 _pn=0 _t _pt
    if declare -f planner_goldfish_due >/dev/null 2>&1 && planner_goldfish_due "$initiative_id" 2>/dev/null; then
      _gf=1
    fi
    if declare -f planner_panel_due >/dev/null 2>&1 && planner_panel_due "$initiative_id" 2>/dev/null; then
      _pn=1
    fi
    if [ "$_gf" -eq 1 ] && [ "$_pn" -eq 1 ]; then
      _t=$(planner_goldfish_timeout_ms)
      _pt=$(planner_panel_timeout_ms)
      [ "$_pt" -gt "$_t" ] && _t="$_pt"
      echo "SPAWN NEXT=planner_review_lenses_next APPLY=planner_review_lenses_apply TIMEOUT=${_t}"
    elif [ "$_gf" -eq 1 ]; then
      echo "SPAWN NEXT=planner_goldfish_next APPLY=planner_goldfish_apply TIMEOUT=$(planner_goldfish_timeout_ms)"
    elif [ "$_pn" -eq 1 ]; then
      echo "SPAWN NEXT=planner_panel_next APPLY=planner_panel_apply TIMEOUT=$(planner_panel_timeout_ms)"
    fi
    ;;
  create)
    if ! planner_create_gate_check "$initiative_id" "$phase"; then
      echo "Planning complete — nothing was created in Linear."
      echo "Artifacts:  ${state_dir}/artifacts/"
      echo "Specs:      ${state_dir}/artifacts/specs/"
      echo "State log:  $(planner_state_log "$initiative_id")"
      planner_decisions_owner_line "$initiative_id"
      echo "To create:  /ticket-planner resume ${initiative_id} --create"
      return 3
    fi
    ;;
  consensus)
    # DET-PL-11: only an explicit `Readiness: blocked` halts; any other rc of
    # the gate (ready, needs-further-discovery, missing) proceeds.
    [ "$phase" = "Crosscheck" ] || return 0
    _source_if_missing planner_consensus_gate "${_PLANNER_ROUTER_LIB_DIR}/planner-consensus-gate.sh"
    rc=0
    planner_consensus_gate "$initiative_id" || rc=$?
    if [ "$rc" -eq 3 ]; then
      planner_consensus_halt_report "$initiative_id" "$state_dir"
      return 3
    fi
    # planner-consensus-questions-stop D3, after Readiness: an open owner
    # question halts, then an answer the plan does not follow yet. The gate
    # returns 0 at once for an initiative without the marker.
    declare -f planner_consensus_questions_gate >/dev/null 2>&1 || return 0
    rc=0
    planner_consensus_questions_gate "$initiative_id" "$state_dir" || rc=$?
    case "$rc" in
    3)
      planner_consensus_questions_halt_report "$initiative_id" "$state_dir"
      return 3
      ;;
    4)
      planner_consensus_questions_unapplied_report "$initiative_id" "$state_dir"
      return 3
      ;;
    esac
    ;;
  specify)
    _source_if_missing planner_specify_gate "${_PLANNER_ROUTER_LIB_DIR}/planner-specify-decisions.sh"
    case "$phase" in
    Review) ;;
    # The second stop (planner-specify-parameters): after Consensus, before
    # Crosscheck — only for an initiative whose Specify ran under the
    # parameter contract, so an in-flight legacy one never newly halts here.
    Crosscheck)
      declare -f planner_params_contract_initiative >/dev/null 2>&1 || return 0
      planner_params_contract_initiative "$initiative_id" || return 0
      ;;
    *) return 0 ;;
    esac
    rc=0
    planner_specify_gate "$initiative_id" || rc=$?
    case "$rc" in
    0) ;;
    3)
      planner_specify_halt_report "$initiative_id" "$state_dir" "$phase"
      return 3
      ;;
    *)
      echo "ERROR: Specify decision gate could not read proposal.md" >&2
      return 1
      ;;
    esac
    ;;
  crosscheck)
    _source_if_missing planner_crosscheck_run "${_PLANNER_ROUTER_LIB_DIR}/planner-crosscheck.sh"
    if ! planner_crosscheck_run "$initiative_id"; then
      echo "Crosscheck found blocking findings — fix the cited artifacts and resume."
      echo ""
      planner_crosscheck_findings_report "$initiative_id"
      echo ""
      echo "Raw log:    grep 'META|crosscheck|fail' $(planner_state_log "$initiative_id")"
      echo "Artifacts:  ${state_dir}/artifacts/"
      echo "Resume:     /ticket-planner resume ${initiative_id}"
      return 3
    fi
    ;;
  post)
    if [ "$phase" = "Specify" ]; then
      planner_specify_result_ensure "$initiative_id" || {
        echo "ERROR: could not record Specify's spec list for '${initiative_id}' (artifacts/phase-results/specify.json)" >&2
        return 1
      }
    fi
    if [ "$phase" = "Consensus" ]; then
      _planner_dispatch_consensus_facts "$initiative_id" loud || return 1
    fi
    if [ "$phase" = "EpicGen" ]; then
      # Epic Gen's project gate stopped the agent: a person names the project
      # or opts out, so the loop halts here instead of retrying the phase.
      _source_if_missing planner_project_gate_held "${_PLANNER_ROUTER_LIB_DIR}/planner-project-gate.sh"
      local project_candidate
      if project_candidate=$(planner_project_gate_held "$initiative_id"); then
        planner_project_gate_halt_report "$initiative_id" "$project_candidate"
        return 3
      fi
    fi
    planner_dispatch_gate adr "$initiative_id" "$phase" "$state_dir"
    return
    ;;
  adr)
    [ "$phase" = "Architecture" ] || return 0
    _source_if_missing planner_adr_gate_blocked "${_PLANNER_ROUTER_LIB_DIR}/planner-adr-gate.sh"
    local hit verdict adr_id
    if hit=$(planner_adr_gate_blocked "$initiative_id" "Architecture" "design"); then
      verdict=$(echo "$hit" | cut -f1)
      adr_id=$(echo "$hit" | cut -f2)
      echo "Architecture parked on the ADR gate: ${verdict} (${adr_id})"
      echo ""
      echo "architecture.md was still written — the working design is unaffected. What's"
      echo "missing is ratification: a human accepts ${adr_id} (or resolves the conflict,"
      echo "for a CONFLICT verdict) out of band, then this phase resumes and re-classifies."
      echo ""
      echo "Artifacts:  ${state_dir}/artifacts/"
      echo "Raw log:    grep 'META|adr-gate|fail' $(planner_state_log "$initiative_id")"
      echo "Resume:     /ticket-planner resume ${initiative_id}"
      return 3
    fi
    ;;
  stop)
    if planner_should_stop_after "$initiative_id" "$phase"; then
      echo "Stopped after ${phase} — $(planner_stop_reason "$initiative_id")"
      echo "Artifacts:  ${state_dir}/artifacts/"
      echo "Specs:      ${state_dir}/artifacts/specs/"
      echo "State log:  $(planner_state_log "$initiative_id")"
      if planner_create_authorized "$initiative_id"; then
        echo "Continue:   /ticket-planner resume ${initiative_id}"
      else
        planner_decisions_owner_line "$initiative_id"
        echo "To create:  /ticket-planner resume ${initiative_id} --create"
      fi
      return 3
    fi
    ;;
  *)
    echo "planner-router: planner_dispatch_gate: unknown gate '${gate}' (pre|create|consensus|specify|crosscheck|adr|post|stop)" >&2
    return 1
    ;;
  esac
  return 0
}

# _planner_specify_first_dispatch <initiative_id> — rc 0 when Specify has
# never produced anything: the state log has no `|Specify|<step>|done|` line
# and artifacts/specs/ holds no `*.md` file. A retry after a crash that wrote
# no spec still counts as the first dispatch; a re-dispatch of an initiative
# whose Specify already wrote specs (under an older prompt) does not
# (planner-crosscheck-ownership, design D12).
_planner_specify_first_dispatch() {
  local log specs f
  log=$(planner_state_log "$1") || return 1
  if [ -f "$log" ] && grep -q '^[^|]*|Specify|[^|]*|done|' "$log" 2>/dev/null; then
    return 1
  fi
  specs="$(planner_initiative_dir "$1")/artifacts/specs"
  for f in "$specs"/*.md; do
    [ -e "$f" ] && return 1
  done
  return 0
}

# _planner_consensus_first_dispatch <initiative_id> — rc 0 when the state log
# has no `|Consensus|<step>|done|` line: Consensus has never finished, so a
# retry after a crash still counts as the first dispatch, and a Consensus
# that finished without the marker is never marked later
# (planner-consensus-questions-stop D1).
_planner_consensus_first_dispatch() {
  local log
  log=$(planner_state_log "$1") || return 1
  if [ -f "$log" ] && grep -q '^[^|]*|Consensus|[^|]*|done|' "$log" 2>/dev/null; then
    return 1
  fi
  return 0
}

# _planner_crosscheck_started <initiative_id> — rc 0 when the state log has a
# `|Crosscheck|check|start|` line (written by the Crosscheck lib itself, after
# `pre`). rc 1 when it has none, or the log cannot be resolved.
_planner_crosscheck_started() {
  local log
  log=$(planner_state_log "$1") || return 1
  [ -f "$log" ] && grep -q '^[^|]*|Crosscheck|check|start|' "$log" 2>/dev/null
}

# _planner_dispatch_contract_mark <initiative_id> <phase> — before the
# Specify agent is first dispatched, record that this initiative's Specify
# runs under the current prompt's contracts: specify-parameters-v1
# (planner_params_contract_mark), then spec-ownership-v1
# (planner_ownership_contract_mark), then ac-precondition-v1
# (planner_acpre_contract_mark, planner-ac-code-precondition D11), each
# written once. Only on the first dispatch (_planner_specify_first_dispatch),
# so a re-dispatch never flips an initiative whose specs were written without
# them. Every other phase: nothing. A mark function that is not defined is
# skipped. rc 1 when a marker could not be written (in order: when one fails,
# the later ones are not tried). Last, open-gap-overlap-v1
# (planner_params_gap_contract_mark, planner-open-gap-overlap), only when
# PLANNER_OPEN_GAP_OVERLAP is exactly `true` at that first dispatch; the flag
# is read here and nowhere else.
# Consensus (planner-consensus-questions-stop D1): consensus-questions-v1,
# only when PLANNER_CONSENSUS_QUESTION_STOP is `true` at the first Consensus
# dispatch (_planner_consensus_first_dispatch). The flag is read here and
# nowhere else, so an in-flight initiative never changes behaviour when it
# flips.
# Crosscheck (planner-decisions-report D6): decisions-section-v1
# (planner_decisions_contract_mark), only while the state log has no
# `|Crosscheck|check|start|` line and only when PLANNER_DECISIONS_SECTION is
# `true` then. The flag is read here and nowhere else, and never after
# Crosscheck started: a gate halt in the same `pre` leaves no start line, so
# the flag is read again at the next `pre … Crosscheck`. Every draft and
# ticket body is composed after `Crosscheck|check|done`, so all of them see
# the same marker.
# `planner_dispatch_gate pre` calls it first.
_planner_dispatch_contract_mark() {
  if [ "$2" = "Crosscheck" ]; then
    _planner_crosscheck_started "$1" && return 0
    [ "${PLANNER_DECISIONS_SECTION:-false}" = "true" ] || return 0
    _source_if_missing planner_decisions_contract_mark "${_PLANNER_ROUTER_LIB_DIR}/planner-decisions-report.sh"
    if declare -f planner_decisions_contract_mark >/dev/null 2>&1; then
      planner_decisions_contract_mark "$1" || return 1
    fi
    return 0
  fi
  if [ "$2" = "Consensus" ]; then
    [ "${PLANNER_CONSENSUS_QUESTION_STOP:-false}" = "true" ] || return 0
    _planner_consensus_first_dispatch "$1" || return 0
    _source_if_missing planner_consensus_questions_contract_mark "${_PLANNER_ROUTER_LIB_DIR}/planner-consensus-gate.sh"
    if declare -f planner_consensus_questions_contract_mark >/dev/null 2>&1; then
      planner_consensus_questions_contract_mark "$1" || return 1
    fi
    return 0
  fi
  [ "$2" = "Specify" ] || return 0
  _planner_specify_first_dispatch "$1" || return 0
  _source_if_missing planner_params_contract_mark "${_PLANNER_ROUTER_LIB_DIR}/planner-specify-params.sh"
  _source_if_missing planner_ownership_contract_mark "${_PLANNER_ROUTER_LIB_DIR}/planner-spec-ownership.sh"
  _source_if_missing planner_acpre_contract_mark "${_PLANNER_ROUTER_LIB_DIR}/planner-ac-precondition.sh"
  _source_if_missing planner_body_contract_mark "${_PLANNER_ROUTER_LIB_DIR}/planner-body-template.sh"
  if declare -f planner_params_contract_mark >/dev/null 2>&1; then
    planner_params_contract_mark "$1" || return 1
  fi
  if declare -f planner_ownership_contract_mark >/dev/null 2>&1; then
    planner_ownership_contract_mark "$1" || return 1
  fi
  if declare -f planner_acpre_contract_mark >/dev/null 2>&1; then
    planner_acpre_contract_mark "$1" || return 1
  fi
  # ticket-body-v2 (GitHub #773): turns on the Crosscheck ticket-body family.
  if declare -f planner_body_contract_mark >/dev/null 2>&1; then
    planner_body_contract_mark "$1" || return 1
  fi
  # open-gap-overlap-v1 (planner-open-gap-overlap): only when the flag is
  # exactly `true` here; everything after keys off the marker.
  if [ "${PLANNER_OPEN_GAP_OVERLAP:-false}" = "true" ] &&
    declare -f planner_params_gap_contract_mark >/dev/null 2>&1; then
    planner_params_gap_contract_mark "$1" || return 1
  fi
  return 0
}

# ── Retry budget ───────────────────────────────────────────────────────────────

# Has <phase> exhausted its retry budget? Derived from `fail` entries in the log,
# so the count survives a crashed router the same way position does.
#
# Usage: planner_phase_retries_exhausted <initiative_id> <phase>
# Returns: 0 when the budget is spent (stop), 1 when a retry remains.
planner_phase_retries_exhausted() {
  local initiative_id="$1" phase="$2"
  local max="${PLANNER_MAX_PHASE_RETRIES:-2}"
  local fails
  # A phase the log has moved past succeeded on its latest attempt: its
  # earlier fail lines are no reason to stop.
  [ "$(planner_position_derive "$initiative_id")" = "$phase" ] || return 1
  fails=$(planner_phase_fail_count "$initiative_id" "$phase")

  # `fails` counts attempts that already failed; the budget is retries *after*
  # the first attempt, so failing once with max=2 still leaves two retries.
  [ "$fails" -gt "$max" ]
}

# ── Terminal phase ─────────────────────────────────────────────────────────────
#
# `planner_position_derive` returning the literal string "Completed" means the
# terminal phase has NOT run yet — it is the next phase to dispatch, exactly like
# every other name that function returns. Only the empty string means the
# initiative is finished.
#
# Conflating the two is what left VS-1 and VS-2 without a completion summary
# (#226): Ticket Gen's dispatch-gate write puts the tickets in Linear, which is
# the part operators watch, so a run that halted right after it looked done while
# `artifacts/COMPLETED.md` — the operator's primary summary document — was never
# written. Completed writes only to disk, so no gate stands between Ticket Gen
# and it; the loop dispatches it in the same invocation.

# The last phase in the sequence. Reaching it is not the same as finishing it.
PLANNER_TERMINAL_PHASE="Completed"

# Is the terminal phase still pending dispatch?
# Usage: planner_terminal_pending <initiative_id>
# Returns: 0 when Completed still needs to run, 1 otherwise.
planner_terminal_pending() {
  local initiative_id="$1"
  [ "$(planner_position_derive "$initiative_id")" = "$PLANNER_TERMINAL_PHASE" ]
}

# Did the terminal phase actually produce what it exists to produce? Both halves
# are checked — the summary on disk and the terminal state log entry. One without
# the other is a half-run phase, not a completed initiative, and nothing else in
# the pipeline looks for that file specifically.
#
# Usage: planner_completion_verify <initiative_id>
# Returns: 0 when both exist, 1 otherwise (what is missing goes to stderr).
planner_completion_verify() {
  local initiative_id="$1"
  local state_dir log_file missing=0

  state_dir=$(planner_initiative_dir "$initiative_id") || return 1
  log_file=$(planner_state_log "$initiative_id") || return 1

  if [ ! -s "${state_dir}/artifacts/COMPLETED.md" ]; then
    echo "planner-router: no completion summary at ${state_dir}/artifacts/COMPLETED.md" >&2
    missing=1
  fi

  if ! grep -q "|${PLANNER_TERMINAL_PHASE}|.*|done|" "$log_file" 2>/dev/null; then
    echo "planner-router: no terminal ${PLANNER_TERMINAL_PHASE} entry in ${log_file}" >&2
    missing=1
  fi

  [ "$missing" -eq 0 ]
}

# ── Resume ─────────────────────────────────────────────────────────────────────

# Derive position from the log and return what to do next.
# This is a cold-start function: it reads the log and reports current position.
# No memory of prior execution is retained between invocations.
#
# Usage: planner_resume <initiative_id>
# Returns: phase name to resume at, or empty if complete.
planner_resume() {
  local initiative_id="$1"
  local next_phase

  if [ ! -f "$(planner_state_log "$initiative_id")" ]; then
    echo "ERROR: no state log for initiative '$initiative_id' — cannot resume" >&2
    return 1
  fi

  next_phase=$(planner_position_derive "$initiative_id")

  if [ -z "$next_phase" ]; then
    echo "PLANNER_COMPLETE=true"
    echo "PLANNER_INITIATIVE=$initiative_id"
    return 0
  fi

  echo "PLANNER_NEXT_PHASE=$next_phase"
  echo "PLANNER_INITIATIVE=$initiative_id"

  # Also surface the last few log entries for context
  local log_file
  log_file=$(planner_state_log "$initiative_id")
  echo "PLANNER_LAST_LOG=$(tail -5 "$log_file" 2>/dev/null | tr '\n' '|')"
}
