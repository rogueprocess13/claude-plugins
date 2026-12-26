#!/usr/bin/env bash
# gate-check.sh — deterministic bash gate logic for pipeline entry and re-approval.
# Replaces inline LLM gate reasoning in the orchestrator.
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
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
    wz_managed() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}"
source "$LIB_DIR/heartbeat.sh"
source "$LIB_DIR/linear-api.sh"
# F2: guard source of verifier-result.sh — it may not exist on fresh installs
# (the runtime lib path ~/.claude/skills/lib/ is populated by install.sh/Makefile)
if [ -f "$LIB_DIR/verifier-result.sh" ]; then
  source "$LIB_DIR/verifier-result.sh"
elif [ -f "$SCRIPT_DIR/verifier-result.sh" ]; then
  source "$SCRIPT_DIR/verifier-result.sh"
fi
source "$LIB_DIR/notes-parse.sh"
if [ -f "$LIB_DIR/events.sh" ]; then
  source "$LIB_DIR/events.sh"
elif [ -f "$SCRIPT_DIR/events.sh" ]; then
  source "$SCRIPT_DIR/events.sh"
fi
# manifest-read.sh backs the approval/stage decision reads below
# (tracker-approval-by-script) — gate-check.sh runs as its own `bash`
# subprocess (not sourced into a caller's shell), so it must source this
# itself rather than relying on a caller having already done so. Also
# backs Check 2.7b's pre-existing manifest-first type read, which was
# unreachable in production without this (get_ticket_manifest_field was
# never declared when gate-check.sh ran as a real subprocess).
if [ -f "$LIB_DIR/manifest-read.sh" ]; then
  source "$LIB_DIR/manifest-read.sh"
elif [ -f "$SCRIPT_DIR/manifest-read.sh" ]; then
  source "$SCRIPT_DIR/manifest-read.sh"
fi
# ticket-type.sh: Check 2.5b's manifest-first type read (#677).
if [ -f "$LIB_DIR/ticket-type.sh" ]; then
  source "$LIB_DIR/ticket-type.sh"
elif [ -f "$SCRIPT_DIR/ticket-type.sh" ]; then
  source "$SCRIPT_DIR/ticket-type.sh"
fi
# vplan-parse.sh backs Check 2.6's per-criterion table extraction below
# (dor-readiness-gate-foundation task 3.2) — the same declare-guard
# sourcing convention as manifest-read.sh above, since dor-check.sh also
# sources this file and the two must never carry independent copies of the
# parser (design.md Decision 5).
if [ -f "$LIB_DIR/vplan-parse.sh" ]; then
  source "$LIB_DIR/vplan-parse.sh"
elif [ -f "$SCRIPT_DIR/vplan-parse.sh" ]; then
  source "$SCRIPT_DIR/vplan-parse.sh"
fi

# plan-binding.sh: a person's approval is checked against the plan it was
# given for (_gate_manifest_approved). Sibling first, like verify-readiness.sh.
if [ -f "$SCRIPT_DIR/plan-binding.sh" ]; then
  source "$SCRIPT_DIR/plan-binding.sh"
elif [ -f "$LIB_DIR/plan-binding.sh" ]; then
  source "$LIB_DIR/plan-binding.sh"
fi

# autonomy.sh: the one mode reader (auto-mode-no-complexity-hold D1). Sibling
# first, so a stale synced copy never shadows the reader this gate shipped
# with. Not found: _get_autonomy answers `manual`.
if [ -f "$SCRIPT_DIR/autonomy.sh" ]; then
  source "$SCRIPT_DIR/autonomy.sh"
elif [ -f "$LIB_DIR/autonomy.sh" ]; then
  source "$LIB_DIR/autonomy.sh"
fi

# control-facts.sh (control-recorded-facts, slice 3): fleetd's own record of
# the ticket, read only when fleetd set FLEET_CONTROL_FACTS_DIR. Unset, it is
# not even sourced, and this gate runs exactly as before.
_GC_FACTS_INIT=0
_GC_FACTS_OK=0
_gate_cf_init() {
  [ "$_GC_FACTS_INIT" = 1 ] && return 0
  _GC_FACTS_INIT=1
  _GC_FACTS_OK=0
  [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ] || return 0
  if ! declare -f control_facts_load >/dev/null 2>&1; then
    if [ -f "$SCRIPT_DIR/control-facts.sh" ]; then
      source "$SCRIPT_DIR/control-facts.sh"
    elif [ -f "$LIB_DIR/control-facts.sh" ]; then
      source "$LIB_DIR/control-facts.sh"
    else
      # A lib synced before control-facts.sh existed: today's rule, said
      # once so a host on an old copy is visible.
      echo "gate-check: FLEET_CONTROL_FACTS_DIR is set but lib/control-facts.sh was not found (an older synced lib?); using today's inputs" >&2
      return 0
    fi
  fi
  if control_facts_load "${TICKET_ID:-}"; then
    _GC_FACTS_OK=1
  fi
  return 0
}

# _gate_cf_unreleased — prints fleetd's count of open [needs-human]
# questions no person has released (CONTROL_OPEN_UNRELEASED, slice 4b,
# design D3) and returns 0 when it is above 0. Returns 1, printing nothing,
# with no facts (the flag off: nothing changes) or a count of 0.
_gate_cf_unreleased() {
  _gate_cf_init
  [ "$_GC_FACTS_OK" = 1 ] || return 1
  local n="${CONTROL_OPEN_UNRELEASED:-}"
  [[ "$n" =~ ^[0-9]{1,9}$ ]] && [ "$n" -gt 0 ] || return 1
  printf '%s' "$n"
}

# _gate_managed — a managed deployment (control-enforcement E3): a person's
# decision is in fleetd's ledger only, and fleetd asks it before the worker
# that implements. The root-owned deployment file says so, so nothing a worker
# sets can turn this on or off. Without worker-zone.sh: yes when the file is there.
_gate_managed() {
  declare -f wz_managed >/dev/null 2>&1 && wz_managed
}

# _gate_managed_end <gate|reapprove> — the end of the entry and the reapprove
# gate in a managed deployment, after the content checks. Nobody is asked and
# no approval is read or written here, so a plan is put to a person once.
# Without CONTROL_ENFORCED from fleetd's facts the gate holds.
_gate_managed_end() {
  local step="$1" hb_name="entry-gate"
  [ "$step" = "gate" ] || hb_name="${step}-gate"
  _gate_cf_init
  if [ "$_GC_FACTS_OK" = 1 ] && [ "${CONTROL_ENFORCED:-}" = 1 ]; then
    _plog "$LOG_FILE" "GATE" "$step" "done" "content checked; fleetd's ledger says who must approve"
    hb_gate "$hb_name" "ok" "content checked" "{\"enforced\":true}" || true
    _write_gate_verdict PASS
    return 0
  fi
  _plog "$LOG_FILE" "GATE" "$step" "fail" "held: fleetd's facts for this ticket could not be read, so it is not known who must approve. Open $TICKET_ID in the dashboard; its self-check says what is wrong."
  hb_gate "$hb_name" "fail" "held: control facts not read" "{}" || true
  _gate_emit_held "default-fallback"
  return 1
}

# _gate_cf_plan_id — prints the plan's plan-v1 content id as fleetd computes
# it (fleet-controller's fleetd/terminal_decision.py plan-id, found through
# plugin_root fleet-controller; its output read with kv_read, never run).
# rc 1 with one stderr line when it cannot be taken (no fleet-controller, no
# python3, no reader, a failed helper): the caller then refuses (fail
# closed, review of #1002).
_gate_cf_plan_id() {
  local tdir="${1:-}" root="" td="" out="" CONTENT_ID="" pargs=()
  if ! declare -f plugin_root >/dev/null 2>&1; then
    if [ -f "$SCRIPT_DIR/plugin-root.sh" ]; then
      source "$SCRIPT_DIR/plugin-root.sh" >/dev/null 2>&1 || true
    elif [ -f "$LIB_DIR/plugin-root.sh" ]; then
      source "$LIB_DIR/plugin-root.sh" >/dev/null 2>&1 || true
    fi
  fi
  if ! declare -f kv_read >/dev/null 2>&1; then
    if [ -f "$SCRIPT_DIR/ticket-tmp.sh" ]; then
      source "$SCRIPT_DIR/ticket-tmp.sh" >/dev/null 2>&1 || true
    elif [ -f "$LIB_DIR/ticket-tmp.sh" ]; then
      source "$LIB_DIR/ticket-tmp.sh" >/dev/null 2>&1 || true
    fi
  fi
  if declare -f plugin_root >/dev/null 2>&1; then
    root=$(plugin_root fleet-controller 2>/dev/null) || root=""
  fi
  td="$root/fleetd/terminal_decision.py"
  if [ -z "$root" ] || [ ! -f "$td" ] || ! command -v python3 >/dev/null 2>&1 ||
    ! declare -f kv_read >/dev/null 2>&1; then
    echo "gate-check: fleetd's plan id helper (fleet-controller fleetd/terminal_decision.py) was not found; fleetd's policy approval cannot be compared with the plan" >&2
    return 1
  fi
  # The plan this gate resolved (plan-binding.sh's resolver, the one the
  # person's approval uses), so a ticket folder outside fleetd's depth-2
  # lookup still has an id; else terminal_decision's own lookup.
  if declare -f plan_binding_resolve >/dev/null 2>&1 &&
    plan_binding_resolve "$TICKET_ID" >/dev/null 2>&1; then
    case "${PB_TYPE:-}" in
    simple-fix) [ -z "${PB_DIR:-}" ] || pargs=(--ticket-dir "$PB_DIR" --plan simple-fix) ;;
    openspec)
      [ -z "$tdir" ] || [ -z "${PB_DIR:-}" ] ||
        pargs=(--ticket-dir "$tdir" --plan openspec --change-dir "$PB_DIR")
      ;;
    esac
  fi
  out=$(python3 "$td" plan-id --ticket "$TICKET_ID" --repos-root "${REPOS_ROOT:-}" "${pargs[@]}" 2>/dev/null) || out=""
  kv_read CONTENT_ID <<<"$out" 2>/dev/null || true
  if ! [[ "$CONTENT_ID" =~ ^[A-Za-z0-9:._-]{8,128}$ ]]; then
    echo "gate-check: fleetd's plan id helper gave no plan id for $TICKET_ID; fleetd's policy approval cannot be compared with the plan" >&2
    return 1
  fi
  printf '%s' "$CONTENT_ID"
}

# _gate_cf_unreleased_text <n> — the hold line for unreleased questions.
_gate_cf_unreleased_text() {
  printf '%s' "held: $1 open [needs-human] question(s) not yet released by a person — answer them, then run in your own terminal, from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $TICKET_ID. An approval made while a worker ran does not release a question, and an approval recorded before this release step needs approve.sh once more."
}

# _gate_cf_unreleased_hold <gate|reapprove> <n> — the entry or reapprove
# gate's hold on unreleased questions: records the count in the manifest
# (questions_unreleased, so approve.sh asks about them on a ticket already
# approved; a failed write changes nothing here), one GATE|<step>|fail line,
# the heartbeat and one gate-held event. The reasons are ones gate_hold.py
# already knows: `open-human-questions` for the entry gate, and
# `reapprove-needs-human` for the reapprove gate (so its probe runs
# --mode reapprove again).
_gate_cf_unreleased_hold() {
  local step="$1" n="$2"
  if ! declare -f set_ticket_questions_unreleased >/dev/null 2>&1; then
    if [ -f "$SCRIPT_DIR/manifest-write.sh" ]; then
      source "$SCRIPT_DIR/manifest-write.sh" >/dev/null 2>&1 || true
    elif [ -f "$LIB_DIR/manifest-write.sh" ]; then
      source "$LIB_DIR/manifest-write.sh" >/dev/null 2>&1 || true
    fi
  fi
  if declare -f set_ticket_questions_unreleased >/dev/null 2>&1; then
    set_ticket_questions_unreleased "$TICKET_ID" "$n" >/dev/null 2>&1 || true
  fi
  _plog "$LOG_FILE" "GATE" "$step" "fail" "$(_gate_cf_unreleased_text "$n")"
  if [ "$step" = "reapprove" ]; then
    hb_gate "reapprove-gate" "fail" "held: open needs-human questions not released" "{\"unreleased\":\"$n\"}" || true
    _gate_emit_held "reapprove-needs-human"
  else
    hb_gate "entry-gate" "fail" "held: open needs-human questions not released" "{\"unreleased\":\"$n\"}" || true
    _gate_emit_held "open-human-questions"
  fi
}

# verify-readiness.sh is Check 2.6's scorer, and it sources verify-mode.sh,
# the one ticket-mode classifier verify Step 1e also runs (skill-
# deterministic-extraction, decisions 1 and 3). Sibling first: a stale synced
# copy must never shadow the scorer this gate-check.sh shipped with.
if [ -f "$SCRIPT_DIR/verify-readiness.sh" ]; then
  source "$SCRIPT_DIR/verify-readiness.sh"
elif [ -f "$LIB_DIR/verify-readiness.sh" ]; then
  source "$LIB_DIR/verify-readiness.sh"
fi

# ── Verifier-result helper (Phase 0 RLVR) ──────────────────────────────────────
# Writes a META|verifier-result at gate decision time.
# Wrapped for set -e safety; failure never alters gate behaviour.
_write_gate_verdict() {
  local verdict="$1" criteria_met="${2:-0}" criteria_total="${3:-1}" phase="${4:-GATE}"
  # F8: PASS defaults to 1/1 criteria (not 0/1 — contradictory with score=1.0)
  if [ "$verdict" = "PASS" ] && [ "$criteria_met" = "0" ] && [ "$criteria_total" = "1" ]; then
    criteria_met=1
  fi
  write_verifier_result \
    verifier=gate_check verdict="$verdict" \
    criteria_met="$criteria_met" criteria_total="$criteria_total" \
    attempt=1 phase="$phase" || true
  # F13: 2>/dev/null removed — in a jq-less environment, silently dropping
  # every gate verdict with zero trace is worse than noisy stderr warnings.
  # write_verifier_result is fail-open (returns 0 on all error paths),
  # so stderr is the only signal of a configuration problem.
}

# ── Outbox dual-write (tracker-event-vocabulary-and-emitter) ──────────────────
# gate-check.sh never calls flow.sh for a hold — a hold changes no Linear
# label or state, so flow.sh's own idempotency rule would swallow the
# emission even if it did. Guarded: not every gate-check.sh invocation runs
# from a context where the outbox lib is installed alongside it, and this
# must never fail the gate decision itself.
_gate_emit_held() {
  declare -f emit_event >/dev/null 2>&1 || return 0
  emit_event "$TICKET_ID" gate-held "$(jq -nc --arg r "$1" '{reason: $r}')" 2>/dev/null || true
}

# _gate_emit_released <provenance> [approval]
# With `approval` as the second argument (the entry gate's three passes on a
# person's approval: Checks 2.8b, 2.8c and 4, and every pass of the auto-mode
# branch, _gate_entry_auto) the event carries an idempotency key built from
# that approval, so the entry gate evaluated again for the same approval
# writes no second release (human-cost-evidence D1). A new approval has a new
# `approved_plan.recorded_at`, hence a new key; a policy approval has no
# approved_plan and is keyed on the manifest `rev` it was written at.
#
# Without `approval` (Check 5's policy pass and the reapprove gate's pass) a
# release means "a hold ended" (GitHub #947): it is written only while an
# entry-gate hold is open in the ticket's outbox (_gate_open_held_seq), and
# keyed on that hold, `<tid>:gate-released:h<seq>`, so the gate evaluated
# again writes no second one. A pass with no open hold writes none: the pass
# is in the log (GATE|gate|done, GATE|reapprove|done) and a policy approval
# in its `human-approved` record. An outbox that cannot be read is treated
# as an open hold (fail open): the release is written, with no key.
_gate_emit_released() {
  declare -f emit_event >/dev/null 2>&1 || return 0
  local _ger_data _ger_key="" _ger_seq _ger_rc=0
  _ger_data=$(jq -nc --arg p "$1" '{provenance: $p}')
  if [ "${2:-}" = "approval" ]; then
    _ger_key=$(_gate_release_idem_key) || _ger_key=""
  else
    _ger_seq=$(_gate_open_held_seq) || _ger_rc=$?
    [ "$_ger_rc" -ne 1 ] || return 0
    [ "$_ger_rc" -ne 0 ] || [ -z "$_ger_seq" ] || _ger_key="${TICKET_ID}:gate-released:h${_ger_seq}"
  fi
  if [ -n "$_ger_key" ]; then
    emit_event --idem "$_ger_key" "$TICKET_ID" gate-released "$_ger_data" 2>/dev/null || true
  else
    emit_event "$TICKET_ID" gate-released "$_ger_data" 2>/dev/null || true
  fi
}

# Prints `<tid>:gate-released:<plan id, 12 chars>:<recorded_at>` from the
# manifest's approved_plan, else `<tid>:gate-released:rev<rev>`, else nothing
# (rc 1): the caller then emits without a key, as before. When the ticket's
# outbox holds a `gate-held` record, `:h<seq of the latest one>` follows, so
# a later hold on the same approval gets its own release (a reader pairs a
# release with the hold before it; without it the hold stayed open for
# ever), while the gate evaluated again with no new hold still writes none.
_gate_release_idem_key() {
  local _grk_path _grk_part
  declare -f get_ticket_manifest_path >/dev/null 2>&1 || return 1
  _grk_path=$(get_ticket_manifest_path "$TICKET_ID" 2>/dev/null) || return 1
  wz_view "$_grk_path" && [ -f "$_grk_path" ] || return 1
  _grk_part=$(jq -r '
    if (.approved_plan | type) == "object" and ((.approved_plan.recorded_at // "") != "")
    then "\((.approved_plan.id // "") | tostring | .[0:12]):\(.approved_plan.recorded_at)"
    elif (.rev | type) == "number" then "rev\(.rev)"
    else empty end' "$_WZ_PATH" 2>/dev/null) || return 1
  [ -n "$_grk_part" ] || return 1
  printf '%s:gate-released:%s%s\n' "$TICKET_ID" "$_grk_part" "$(_gate_last_held_suffix)"
}

# _gate_open_held_seq — is an entry-gate hold open in the ticket's outbox?
# rc 0: the latest entry-gate `gate-held` has no later entry-gate
# `gate-released`; its `seq` is printed (nothing when it has none). rc 1: no
# hold is open (no outbox, no hold, or the last one was released). rc 2: the
# outbox cannot be read (no events lib, refused, jq failed). The gate of a
# record is read as fleetd's `_outbox_gate` reads it: `data.gate`, `entry`
# when absent or empty; a gate that is no text is the entry gate's for a
# hold and closes nothing for a release. A torn line is skipped. Any hold
# reason counts, as for fleetd's `_last_gate_held_reason`.
_gate_open_held_seq() {
  local _gos_file _gos_out
  declare -f _events_outbox_file >/dev/null 2>&1 || return 2
  _gos_file=$(_events_outbox_file "$TICKET_ID" 2>/dev/null) || return 2
  wz_view "$_gos_file" || return 2
  [ -f "$_gos_file" ] || return 1
  _gos_out=$(jq -nrR '
    def gate($held):
      (if (.data | type) == "object" then .data.gate else null end) as $g
      | if $g == null or $g == "" then "entry"
        elif ($g | type) == "string" then $g
        elif $held then "entry" else null end;
    reduce (inputs | fromjson? | select(type == "object")) as $r (null;
      if $r.event == "gate-held" and ($r | gate(true)) == "entry" then {seq: $r.seq}
      elif $r.event == "gate-released" and ($r | gate(false)) == "entry" then null
      else . end)
    | if . == null then "none"
      elif (.seq | type) == "number" and .seq >= 0 and (.seq | floor) == .seq then "open \(.seq)"
      else "open" end' "$_WZ_PATH" 2>/dev/null) || return 2
  case "$_gos_out" in
  none) return 1 ;;
  open) return 0 ;;
  "open "*)
    printf '%s' "${_gos_out#open }"
    return 0
    ;;
  *) return 2 ;;
  esac
}

# `:h<seq>` of the latest entry-gate `gate-held` record in the ticket's
# outbox (no `gate`, `entry`, or a gate that is not text, as fleetd pairs
# them), or nothing (no outbox, none there, or not readable). A hold of
# another gate (regression-risk) does not change the entry release's key.
# A torn line is skipped.
_gate_last_held_suffix() {
  local _glh_file _glh_seq
  declare -f _events_outbox_file >/dev/null 2>&1 || return 0
  _glh_file=$(_events_outbox_file "$TICKET_ID" 2>/dev/null) || return 0
  wz_view "$_glh_file" && [ -f "$_glh_file" ] || return 0
  _glh_seq=$(jq -R 'fromjson? | select(type == "object" and .event == "gate-held") | select(((.data.gate? // "entry") | if type == "string" then . else "entry" end) == "entry") | .seq | select(type == "number")' \
    "$_WZ_PATH" 2>/dev/null | tail -n 1) || return 0
  [[ "$_glh_seq" =~ ^[0-9]+$ ]] || return 0
  printf ':h%s' "$_glh_seq"
}

# _gate_manifest_approved <TID> <expected-stage> [human]
# tracker-approval-by-script: the sole approval decision read for Checks
# 2.8b/2.8c/4 and _gate_reapprove — no tracker fetch, no fallback. Two-
# factor (design D1): approved AND staged, so a manifest carrying a stale
# approval fact for a ticket that never actually transitioned cannot pass.
# With `human` as the third argument the approval must also carry
# approval_provenance=human: a complex ticket, a manual-mode ticket and a
# policy approval over open [needs-human] questions are a person's to
# approve, and a `policy` approval (the pipeline's own) never stands in for
# one. An approval of any other provenance reads as `hold`. The reapprove
# gate applies the same rule (GitHub #820): ticket-pr-iterate's own policy
# re-approval stands only for a ticket that needs no person.
# Echoes exactly one of:
#   pass                 — approved=true and stage matches
#   hold                 — manifest read cleanly; not approved, or wrong stage
#   hold-plan            — `human` only: approved and staged, but the plan on
#                          disk is not the one the person approved
#                          (lib/plan-binding.sh)
#   hold-missing-manifest — no manifest (or the lib itself/REPOS_ROOT is
#                           unavailable) — a migration/provisioning gap
#                           distinct from an ordinary hold (D3); the caller
#                           logs META|manifest|warn|MANIFEST_MISSING for
#                           this case only.
# Always exits 0 — callers branch on the echoed word, never on a coerced
# `|| echo false` (tracker-read-failure-policy: "empty is never substituted
# for unreadable").
_gate_manifest_approved() {
  local tid="$1" expected_stage="$2" need="${3:-}"
  if ! declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    echo "hold-missing-manifest"
    return 0
  fi
  local approved approved_rc=0
  approved=$(get_ticket_manifest_field "$tid" approved 2>/dev/null) || approved_rc=$?
  if [ "$approved_rc" -ne 0 ]; then
    echo "hold-missing-manifest"
    return 0
  fi
  if [ "$approved" != "true" ]; then
    echo "hold"
    return 0
  fi
  if [ "$need" = "human" ]; then
    local prov
    prov=$(get_ticket_manifest_field "$tid" approval_provenance 2>/dev/null) || prov=""
    if [ "$prov" != "human" ]; then
      echo "hold"
      return 0
    fi
  fi
  local stage stage_rc=0
  stage=$(get_ticket_manifest_field "$tid" stage 2>/dev/null) || stage_rc=$?
  if [ "$stage_rc" -ne 0 ] || [ "$stage" != "$expected_stage" ]; then
    echo "hold"
    return 0
  fi
  # A person's approval is of a specific plan (lib/plan-binding.sh): the
  # plan on disk must still be the one approve.sh recorded, appends allowed.
  # Anything else, a missing record or a check that cannot run included, is
  # `hold-plan`; the caller logs PLAN_CHANGED_SINCE_APPROVAL. A policy
  # approval is never checked.
  if [ "$need" = "human" ]; then
    if ! declare -f plan_binding_check >/dev/null 2>&1 ||
      ! plan_binding_check "$tid" --log-file "$LOG_FILE" >/dev/null 2>&1; then
      echo "hold-plan"
      return 0
    fi
  fi
  echo "pass"
}

# _gate_plan_hold — the hold for a person's approval whose plan changed
# (`hold-plan` above): GATE|gate|fail|held: PLAN_CHANGED_SINCE_APPROVAL — …,
# the heartbeat and one gate-held event. The approval is left as it is: the
# person re-runs approve.sh, which records the plan as it stands now.
# [step]: the log step and heartbeat gate, `gate` (entry, the default) or
# `reapprove` (GATE|reapprove|fail|held: …, heartbeat reapprove-gate).
_gate_plan_hold() {
  local step="${1:-gate}" hb_name="entry-gate" msg
  [ "$step" = "gate" ] || hb_name="${step}-gate"
  if declare -f plan_binding_check >/dev/null 2>&1; then
    plan_binding_check "$TICKET_ID" --log-file "$LOG_FILE" >/dev/null 2>&1 || true
    msg=$(plan_binding_hold_message "$TICKET_ID")
  else
    msg="PLAN_CHANGED_SINCE_APPROVAL — lib/plan-binding.sh not found, so the approved plan cannot be checked. Reinstall the plugin, then a person runs, in their own terminal from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $TICKET_ID"
  fi
  _plog "$LOG_FILE" "GATE" "$step" "fail" "held: $msg"
  hb_gate "$hb_name" "fail" "held: PLAN_CHANGED_SINCE_APPROVAL" "{}"
  if [ "$step" = "gate" ]; then
    _gate_emit_held "plan-changed-since-approval"
  else
    _gate_emit_held "${step}-plan-changed"
  fi
  return 0
}

# _gate_approval_need <complexity> <autonomy> [open-needs-human-count]
# The one statement of whose approval a ticket needs
# (auto-mode-no-complexity-hold D2). Echoes `policy` when the pipeline's own
# approval is enough, and only with no open [needs-human] question:
#   auto      — a simple or a complex ticket
#   semi-auto — a simple ticket only
# Echoes `human` for everything else: manual mode, a complex ticket in
# semi-auto mode, any open question, and an unreadable complexity, autonomy
# or count (a count that is not a plain integer reads as 1).
# <autonomy> is the effective mode (_get_autonomy → lib/autonomy.sh).
# The entry gate, the reapprove gate and `--mode implement` all pass the
# answer to _gate_manifest_approved, so they cannot disagree.
_gate_approval_need() {
  local complexity="$1" autonomy="$2" open_human="${3:-0}"
  [[ "$open_human" =~ ^[0-9]+$ ]] || open_human=1
  if [ "$open_human" -ne 0 ]; then
    echo "human"
  elif [ "$autonomy" = "auto" ] && { [ "$complexity" = "simple" ] || [ "$complexity" = "complex" ]; }; then
    echo "policy"
  elif [ "$autonomy" = "semi-auto" ] && [ "$complexity" = "simple" ]; then
    echo "policy"
  else
    echo "human"
  fi
}

# _gate_open_human_for_need <complexity> <autonomy> <ticket-dir>
# The open question count to hand to _gate_approval_need: one count per
# mode, get_open_question_count (notes-parse.sh; agent-assumed-questions D4).
# In effective mode `auto` it leaves out the `[agent-assumed]` items
# lib/assumed-question.sh finds valid (the log is $LOG_FILE); in every other
# mode every such item is open, as a `[needs-human]` one. With
# _GATE_LOG_DEMOTED=1 (the entry and reapprove gates) each demoted item gets
# one META|assumption|warn line. <autonomy> is the effective mode.
# A count that cannot be read (the counter missing or failing, not an
# integer):
#   - a complex ticket in auto mode prints `unreadable`, which
#     _gate_approval_need reads as "needs a person": the count is the only
#     thing between such a ticket and a policy approval;
#   - otherwise, with notes.md there, every tagged item anywhere in it is
#     counted as open (`[needs-human]` or `[agent-assumed]`), never 0;
#   - with no notes.md, 0, as before auto-mode-no-complexity-hold.
# A notes.md control is refused (two-user deployment) is `unreadable` for
# every ticket: a question may be open in it.
_gate_open_human_for_need() {
  local complexity="$1" autonomy="$2" td="${3:-.}" n="" rc=0 notes_view
  if ! wz_view "$td/notes.md"; then
    echo unreadable
    return 0
  fi
  notes_view="$_WZ_PATH"
  local _flag=""
  [ "${_GATE_LOG_DEMOTED:-0}" != 1 ] || _flag="--log-demoted"
  if declare -f get_open_question_count >/dev/null 2>&1; then
    n=$(get_open_question_count "$td" "$autonomy" "${LOG_FILE:-}" $_flag 2>/dev/null) || rc=$?
  elif declare -f get_open_needs_human_count >/dev/null 2>&1; then
    n=$(get_open_needs_human_count "$td" 2>/dev/null) || rc=$?
  else
    rc=1
  fi
  if [ "$rc" -ne 0 ] || ! [[ "$n" =~ ^[0-9]+$ ]]; then
    if [ "$complexity" = "complex" ] && [ "$autonomy" = "auto" ]; then
      n="unreadable"
    elif [ -f "$td/notes.md" ]; then
      # grep -c prints 0 and exits 1 when nothing matches; 2 is an error.
      n=$(grep -ciE '\[(needs-human|agent-assumed)\]' "$notes_view" 2>/dev/null) || [ "$?" -eq 1 ] || n="unreadable"
      [[ "$n" =~ ^[0-9]+$ ]] || n="unreadable"
    else
      n=0
    fi
  fi
  echo "$n"
}

# _gate_record_assumptions <ticket-dir>
# The entry gate let an auto-mode ticket through (agent-assumed-questions
# D5, D6): every `[agent-assumed]` item lib/assumed-question.sh finds valid
# now gets one `assumption-recorded` event (idem `<tid>:assumption:<key>`,
# so a re-run of the gate adds none) and one
# `META|assumption|info|<key> ac=<n or -> source=<source>` line. The event is
# the record the `late` rule, `list --markdown`, `list --ac` and the merge
# rule read. Runs before IMPLEMENT, since the gate does. Nothing to record,
# no events lib, or the check failing: nothing written, so such an item is
# `late` once IMPLEMENT starts and holds the ticket (never looser).
_gate_record_assumptions() {
  local td="${1:-.}" out key ac src log_view
  [ -f "$SCRIPT_DIR/assumed-question.sh" ] || return 0
  out=$(bash "$SCRIPT_DIR/assumed-question.sh" list --valid "$td" --log-file "$LOG_FILE" 2>/dev/null) || return 0
  [ -n "$out" ] || return 0
  while IFS=$'\t' read -r key ac src; do
    [[ "$key" =~ ^[0-9a-f]{12}$ ]] && [[ "$ac" =~ ^([0123456789]+|-)$ ]] || continue
    case "$src" in
    "Technical Context" | Scope | "Acceptance Criteria" | Description | "Planner Context") ;;
    *) continue ;;
    esac
    if declare -f emit_event >/dev/null 2>&1; then
      emit_event --idem "${TICKET_ID}:assumption:${key}" "$TICKET_ID" assumption-recorded \
        "$(jq -nc --arg k "$key" --arg a "$ac" --arg s "$src" '{key: $k, ac: $a, source: $s}')" 2>/dev/null || true
    fi
    if wz_view "$LOG_FILE" 2>/dev/null && log_view="$_WZ_PATH" &&
      grep -qF "|META|assumption|info|${key} " "$log_view" 2>/dev/null; then
      continue
    fi
    _plog "$LOG_FILE" "META" "assumption" "info" "${key} ac=${ac} source=${src}"
  done <<<"$out"
  return 0
}

source "$SCRIPT_DIR/planned-ticket-check.sh"
source "$SCRIPT_DIR/template-select.sh"
source "$SCRIPT_DIR/planned-ticket-body-check.sh"
source "$SCRIPT_DIR/planner-artifacts.sh"

# Source ticket-dir.sh for resolve_ticket_dir — check multiple locations
if [ -f "$SCRIPT_DIR/ticket-dir.sh" ]; then
  source "$SCRIPT_DIR/ticket-dir.sh"
elif [ -f "$LIB_DIR/ticket-dir.sh" ]; then
  source "$LIB_DIR/ticket-dir.sh"
fi

# dor-check.sh backs Check 2.7e's readiness gate-stop below
# (dor-readiness-gate-foundation task 6.1) — same declare-guard sourcing
# convention as manifest-read.sh/vplan-parse.sh above. dor-check.sh guards
# its own sub-dependencies (manifest-write.sh, audit-ac-testability.sh,
# audit-test-data-check.sh) the same way, and check_planned_body is already
# loaded above by this point, so nothing is sourced twice.
if [ -f "$LIB_DIR/dor-check.sh" ]; then
  source "$LIB_DIR/dor-check.sh"
elif [ -f "$SCRIPT_DIR/dor-check.sh" ]; then
  source "$SCRIPT_DIR/dor-check.sh"
fi

usage() {
  echo "Usage: $0 <TICKET-ID> <LOG-FILE> <HB-LOG-FILE> --mode <entry|reapprove|planned|implement>" >&2
  exit 1
}

# ── Resolve flow.sh path dynamically ───────────────────────────────────────────
_resolve_flow_sh() {
  # Script root (FLEET_SCRIPT_ROOT, fleet-controller): the root's own copy, or
  # nothing. With no flow.sh the gate writes no policy approval and holds.
  # "In the script root" means: this file's own folder is
  # <FLEET_SCRIPT_ROOT>/lib, by physical path. A copy run from any other
  # folder (the home folder, an installed plugin, a checkout) ignores the
  # setting, so a fleetd worker that inherits it reads what it read before.
  local _sr=""
  [ -z "${FLEET_SCRIPT_ROOT:-}" ] || _sr=$(CDPATH="" cd -P -- "$FLEET_SCRIPT_ROOT/lib" 2>/dev/null && pwd -P) || _sr=""
  [ -z "$_sr" ] || [ "$_sr" = "$(CDPATH="" cd -P -- "$SCRIPT_DIR" 2>/dev/null && pwd -P)" ] || _sr=""
  if [ -n "$_sr" ]; then
    if [ -f "${_sr%/lib}/ticket-flow/flow.sh" ]; then
      echo "${_sr%/lib}/ticket-flow/flow.sh"
    else
      echo "gate-check.sh: ${_sr%/lib}/ticket-flow/flow.sh not found; this script runs from the script root (FLEET_SCRIPT_ROOT), so the home folder and the installed plugin are not read" >&2
    fi
    return 0
  fi
  if [ -f "$HOME/.claude/skills/ticket-flow/flow.sh" ]; then
    echo "$HOME/.claude/skills/ticket-flow/flow.sh"
  elif command -v find &>/dev/null; then
    source "$SCRIPT_DIR/plugin-cache.sh" 2>/dev/null ||
      source "$LIB_DIR/plugin-cache.sh" 2>/dev/null || true
    tap_cache_find ticket-auto-pipeline skills/ticket-flow/flow.sh 2>/dev/null || true
  fi
}

FLOW_SH=$(_resolve_flow_sh)

# ── Helpers ────────────────────────────────────────────────────────────────────

# Extract artifact path from pipeline log
# Checks META|artifact|info|plan: first, falls back to EXEC|create-artifact|done|
_get_artifact_path() {
  local artifact_path log_view
  wz_view "$LOG_FILE" || true # refused: no path, and the gate stops on that
  log_view="$_WZ_PATH"
  # Prefer explicit META|artifact entry
  artifact_path=$(grep '^[^|]*|META|artifact|info|plan:' "$log_view" 2>/dev/null | tail -1 | cut -d'|' -f5- | sed 's/^plan://' || true)
  if [ -z "$artifact_path" ]; then
    # Fall back to EXEC|create-artifact|done| line — the value field there may
    # be a type like "simple-fix", not a path.  Resolve it relative to the
    # ticket directory.
    local artifact_type td
    artifact_type=$(grep '^[^|]*|EXEC|create-artifact|done|' "$log_view" 2>/dev/null | tail -1 | cut -d'|' -f5- || true)
    # The type is the line's first word ("simple-fix (…)" → simple-fix).
    artifact_type=$(printf '%s' "$artifact_type" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[^a-z]*//; s/[^a-z-].*$//')
    if [ -n "$artifact_type" ] && command -v resolve_ticket_dir &>/dev/null; then
      td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || true)
      [ -n "$td" ] && artifact_path="$td/${artifact_type}.md"
    fi
  fi
  echo "$artifact_path"
}

# _gate_critique_field <file> <KEY> — the trimmed value of KEY: inside the
# (closed) === CRITIQUE_RESULT === block critique-status.sh writes. Empty
# when the block is missing, unclosed, or has no such field.
_gate_critique_field() {
  local cr_view="$1"
  awk -v k="$2" '
    { sub(/\r$/, "") }
    $0 == "=== CRITIQUE_RESULT ===" { inb = 1; next }
    inb && $0 == "=== END CRITIQUE_RESULT ===" { closed = 1; exit }
    inb && index($0, k ":") == 1 && v == "" {
      v = substr($0, length(k) + 2); gsub(/^[ \t]+|[ \t]+$/, "", v)
    }
    END { if (closed) print v }
  ' "$cr_view" 2>/dev/null || true
}

# The ticket's effective autonomy mode: the strictest META|autonomy line the
# pipeline log holds (lib/autonomy.sh), never the last one, so a line
# appended later cannot loosen the gate. No line, no log, an unknown value,
# or no reader: manual.
_get_autonomy() {
  if declare -f autonomy_effective >/dev/null 2>&1; then
    autonomy_effective "${LOG_FILE:-}"
  else
    echo "manual"
  fi
}

# Extract COMPLEXITY — uses get_complexity from notes-parse.sh which reads notes.md
# from the ticket directory. We resolve the ticket dir via ticket-dir.sh or fallback.
_get_complexity() {
  local td complexity
  if command -v resolve_ticket_dir &>/dev/null; then
    td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || true)
  fi
  if [ -z "$td" ]; then
    # Fallback: check PWD notes.md
    td="."
  fi
  complexity=$(get_complexity "$td" 2>/dev/null || true)
  # Seam audit Track 0.3: never default to `simple` — an unreadable
  # ## Complexity block prints empty and the entry gate stops on it
  # (COMPLEXITY_MISSING) instead of auto-approving.
  # Control facts: `complex` when fleetd recorded it, whatever notes.md says
  # now (the stricter class). An empty class stays empty: the stop stands.
  _gate_cf_init
  if [ -n "$complexity" ] && [ "$_GC_FACTS_OK" = 1 ] && [ "${CONTROL_CLASS:-}" = "complex" ]; then
    complexity="complex"
  fi
  echo "$complexity"
}

# _gate_complexity_axes_json <class>
# One line of JSON for META|complexity-axes (human-cost-evidence D4):
# get_complexity_axes' reading of the same notes.md _get_complexity read,
# with `class` set to the class the gate is using so the two META lines
# always agree. Anything unreadable gives `source: unknown`. Evidence only:
# always prints one line with no `|`, always returns 0, never a gate input.
_gate_complexity_axes_json() {
  local td="" json=""
  if command -v resolve_ticket_dir &>/dev/null; then
    td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || true)
  fi
  [ -n "$td" ] || td="."
  if declare -f get_complexity_axes >/dev/null 2>&1; then
    json=$(get_complexity_axes "$td" 2>/dev/null || true)
  fi
  json=$(jq -c --arg c "$1" '
    if type == "object" and (.source | type) == "string" then . else error("shape") end
    | if .class == $c then . else .class = $c | .source = "unknown" end' <<<"$json" 2>/dev/null) || json=""
  [ -n "$json" ] || json=$(jq -nc --arg c "$1" '{class: $c, sweep: null, blast: null, axes: [], source: "unknown"}' 2>/dev/null || true)
  [ -n "$json" ] || json='{"source":"unknown"}'
  printf '%s\n' "${json//|/ }"
  return 0
}

# Determine the artifact type: the first word of the last
# EXEC|create-artifact|done| line, case-folded ("OpenSpec (planner proposal
# reused)" → openspec, "simple-fix (openspec not needed)" → simple-fix); else
# the plan artifact on disk (<artifact_path>: an openspec change directory →
# openspec, a simple-fix.md file → simple-fix). Prints empty when neither
# names a type — the entry gate stops on that (ARTIFACT_TYPE_MISSING) rather
# than defaulting to simple-fix (seam audit Track 0.3).
_get_artifact_type() {
  local artifact_path="${1:-}" msg word log_view
  wz_view "$LOG_FILE" || true
  log_view="$_WZ_PATH"
  msg=$(grep '^[^|]*|EXEC|create-artifact|done|' "$log_view" 2>/dev/null | tail -1 | cut -d'|' -f5- || true)
  word=$(printf '%s' "$msg" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[^a-z]*//; s/[^a-z-].*$//')
  case "$word" in
  openspec | simple-fix)
    echo "$word"
    return 0
    ;;
  esac
  if [ -n "$artifact_path" ] && [ -d "$artifact_path" ]; then
    echo "openspec"
  elif [ -n "$artifact_path" ] && [ -f "$artifact_path" ] && [ "$(basename "$artifact_path")" = "simple-fix.md" ]; then
    echo "simple-fix"
  fi
  return 0
}

# Fetch an issue for gate/label evaluation and fail closed on an unreadable
# payload (issue #362, LINEAR_GET_ISSUE_NULL_CONTINUES). Never substitutes a
# 'null' placeholder for a failed fetch — a missing/malformed payload is
# never silently absorbed into an ambiguous "no labels" state a jq `?`/`//`
# guard could produce.
#
# Usage: _gate_fetch_issue <ticket-id> [hb-gate-context]
# Echoes the validated issue JSON and returns 0 on success. On failure,
# delegates to _gate_fetch_issue_fail (tracker-read-failure-policy) and
# propagates its return code — the caller must `|| return $?` immediately so
# a retryable hold (1) and a structural gate-stop (2) both surface correctly.
# [hb-gate-context] defaults to "entry-gate"; pass "reapprove-gate" from
# _gate_reapprove so a fetch failure there is never conflated with a real
# APPROVAL_REVOKED verdict.
_gate_fetch_issue() {
  local ticket_id="$1"
  local hb_ctx="${2:-entry-gate}"
  local issue_json
  if ! issue_json=$(get_issue "$ticket_id" 2>/dev/null); then
    # _gate_fetch_issue_fail always returns non-zero (1=hold, 2=gate-stop);
    # the `||` is load-bearing under this file's `set -e` — without it, the
    # helper's own non-zero return would abort the script before the
    # `return $?` below ever ran.
    _gate_fetch_issue_fail "$ticket_id" "$hb_ctx" "get_issue($ticket_id) failed (see stderr/heartbeat for detail)" || return $?
  fi
  if ! require_issue_payload "$issue_json" 2>/dev/null; then
    _gate_fetch_issue_fail "$ticket_id" "$hb_ctx" "get_issue($ticket_id) returned an unparseable/incomplete payload" "malformed_payload" || return $?
  fi
  echo "$issue_json"
  return 0
}

# _gate_fetch_issue's failure handling (tracker-read-failure-policy section
# 6). entry-gate context gets a retryable hold: it writes the same "held: "
# shape every other entry-gate hold uses (complex ticket, manual mode, ...),
# so it rides the existing hold infrastructure verbatim — fleetd's
# gate_hold.py reconciler already re-runs `gate-check.sh --mode entry` on its
# own cadence for any held ticket, and detect-resume.sh's GATE_HELD handling
# already resumes a held ticket once the approved label appears — with zero
# new code in either. It gate-stops only after GATE_FETCH_MAX_ATTEMPTS (3,
# matching the verify/PR-iterate/reconcile caps) consecutive failures: a
# gate result that is not a fetch-failed hold starts the count again.
#
# reapprove-gate context still gate-stops immediately, unchanged from
# before this section. A "held: " line looks identical, in the log's
# PHASE/STEP fields, whether it came from entry or reapprove context — only
# the message text differs — and detect-resume.sh's GATE_HELD resume logic
# (which checks for the approved label, an entry-gate-only condition, and
# resumes to STEP_3_5, entry-gate's own reconcile step) has no way to route
# a resumed reapprove-context hold back into the PR-review loop it actually
# came from. Giving reapprove-context fetch failures the same retry
# machinery would need that routing built first; until then, an immediate,
# correctly-attributed (never APPROVAL_REVOKED) gate-stop is the safe
# choice (design task 6.11).
_gate_fetch_issue_fail() {
  local ticket_id="$1" hb_ctx="$2" detail="$3" reason="${4:-}"

  if [ "$hb_ctx" != "entry-gate" ]; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "LINEAR_FETCH_FAILED — ${detail}"
    hb_gate "$hb_ctx" "fail" "LINEAR_FETCH_FAILED" "{\"ticket\":\"$ticket_id\"${reason:+,\"reason\":\"$reason\"}}"
    return 2
  fi

  local max_attempts="${GATE_FETCH_MAX_ATTEMPTS:-3}"
  local prior_attempts attempt log_view
  wz_view "$LOG_FILE" || true
  log_view="$_WZ_PATH"
  # In a row: only the failures after the gate's last result line that is
  # not a fetch-failed hold. Such a run read the ticket.
  local reset_at
  reset_at=$(grep -n '^[^|]*|GATE|gate|\(done\|fail\)|' "$log_view" 2>/dev/null |
    grep -v '^[0-9]*:[^|]*|GATE|gate|fail|held: linear fetch failed' |
    tail -n 1 | cut -d: -f1 || true)
  prior_attempts=$(tail -n "+$((${reset_at:-0} + 1))" "$log_view" 2>/dev/null |
    grep -c '|META|gate-fetch-fail|fail|' || true)
  attempt=$((${prior_attempts:-0} + 1))

  _plog "$LOG_FILE" "META" "gate-fetch-fail" "fail" "attempt=${attempt}/${max_attempts} ticket=${ticket_id} ${detail}"

  if [ "$attempt" -ge "$max_attempts" ]; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "LINEAR_FETCH_FAILED — ${detail} (attempt ${attempt}/${max_attempts}, retries exhausted)"
    hb_gate "$hb_ctx" "fail" "LINEAR_FETCH_FAILED" "{\"ticket\":\"$ticket_id\",\"attempt\":$attempt,\"max\":$max_attempts}"
    return 2
  fi

  _plog "$LOG_FILE" "GATE" "gate" "fail" "held: linear fetch failed (attempt ${attempt}/${max_attempts}) — ${detail}"
  hb_gate "$hb_ctx" "fail" "held: linear fetch failed" "{\"ticket\":\"$ticket_id\",\"attempt\":$attempt,\"max\":$max_attempts}"
  _gate_emit_held "linear-fetch-failed"
  return 1
}

# ── Check 0: files the gate is refused (two-user deployment) ─────────────────
#
# _gate_refused_file — 0 with a fixed name on stdout when a file the gate
# judges by is there and cannot be read: a link at it or above it, a folder
# without permission, not a regular file. 1 when there is none, and always
# with one Linux user. Run first in every mode: below, each reader has its
# own answer for a file it cannot read, and "nothing there" is the looser one
# for an open question, a screen to verify or a planned ticket. The name is
# fixed text, never a path or a file name a worker chose.
_gate_refused_file() {
  wz_on || return 1
  local td="" art="" pdir="" f="" list="" rc=0
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    get_ticket_manifest_field "$TICKET_ID" stage >/dev/null 2>&1 || rc=$?
    if manifest_refused "$rc"; then
      echo "the ticket's manifest"
      return 0
    fi
  fi
  if command -v resolve_ticket_dir &>/dev/null; then
    td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || true)
  fi
  for f in notes.md context.md; do
    wz_view "${td:-.}/$f" && continue
    echo "$f"
    return 0
  done
  if declare -f resolve_planner_dir >/dev/null 2>&1; then
    pdir=$(resolve_planner_dir "$TICKET_ID" 2>/dev/null) || true
    if [ -n "$pdir" ] && ! wz_view "$pdir/body.md"; then
      echo "the planner's body.md"
      return 0
    fi
  fi
  art=$(_get_artifact_path)
  [ -n "$art" ] || return 1
  if [ -d "$art" ] && [ ! -L "$art" ]; then
    # An openspec change: every text in it. A link to a folder is listed too,
    # since what is behind it would be left out.
    list=$(find "$art" \( -type l -o ! -type d -name '*.md' \) 2>/dev/null) || {
      echo "the plan"
      return 0
    }
    [ -n "$list" ] || return 1
    while IFS= read -r f; do
      wz_view "$f" && continue
      echo "the plan"
      return 0
    done <<<"$list"
    return 1
  fi
  wz_view "$art" && return 1
  echo "the plan"
}

# _gate_refused_text <name> — the stop's message.
_gate_refused_text() {
  printf '%s' "TICKET_FILE_UNREADABLE — $1 is there and could not be read (a link, a folder without permission, or not a regular file); nothing is decided without it"
}

# _gate_refused_stop <heartbeat name> — 2 after logging the stop, else 0.
_gate_refused_stop() {
  local file
  file=$(_gate_refused_file) || return 0
  _plog "$LOG_FILE" "META" "gate-stop" "fail" "$(_gate_refused_text "$file")"
  hb_gate "$1" "fail" "TICKET_FILE_UNREADABLE" "$(jq -nc --arg f "$file" '{file: $f}')"
  return 2
}

# ── Check 2.7: planned-ticket structural checks ──────────────────────────────
#
# _gate_planned_checks <issue_json> [complexity]
# 2.7a Planner Context block (observe-only), 2.7b type → template, 2.7c body
# sections (PLANNED_BODY_INCOMPLETE), 2.7d exploration-depth soft signal (only
# when a complexity is known), 2.7e DoR readiness (TICKET_NOT_READY). A no-op
# for an ad-hoc ticket. Returns 0 pass / not planned, 2 gate-stop (already
# logged). Called by _gate_entry and by _gate_planned (--mode planned).
_gate_planned_checks() {
  local issue_json="$1"
  local complexity="${2:-}"
  local planned_check_rc
  # tracker-planner-and-fallback-cutover (3.1) + Section 5 discriminator fix:
  # the local ticket manifest's initiative is the ONLY record of "is this a
  # planned ticket" — no live label fallback, and bare manifest existence is
  # not enough: flow.sh's _ensure_manifest stamps an _adhoc-initiative
  # manifest onto every non-epic trigger, so a ticket with only an _adhoc
  # manifest must still report not-planned (2.7's checks are simply skipped
  # for it), never silently routed onto a live label read.
  local has_planned_label="false"
  if declare -f ticket_is_planned >/dev/null 2>&1 && ticket_is_planned "$TICKET_ID" 2>/dev/null; then
    has_planned_label="true"
  fi
  if [ "$has_planned_label" = "true" ]; then
    local planned_desc
    planned_desc=$(echo "$issue_json" | jq -r '.description // ""')

    # 2.7a: Passive Planner Context block validation (existing behavior)
    check_planned_ticket_description "$planned_desc" 2>/dev/null || planned_check_rc=$?
    case "${planned_check_rc:-0}" in
    0) _plog "$LOG_FILE" "GATE" "planned-check" "done" "valid" ;;
    1) _plog "$LOG_FILE" "GATE" "planned-check" "warn" "malformed — Planner Context block missing or invalid" ;;
    2) _plog "$LOG_FILE" "GATE" "planned-check" "warn" "low-confidence — confidence below threshold, not pre-approved" ;;
    esac
    hb_gate "planned-check" "info" "planned ticket validated" "{\"exit_code\":\"${planned_check_rc:-0}\",\"result\":\"$CHECK_RESULT\"}"

    # 2.7b: Resolve Type → template (active gate-stop)
    # tracker-planner-and-fallback-cutover (3.1): manifest's type field is
    # the only source — no live label fallback. A ticket manifest-proven
    # planned (has_planned_label above) but missing `type` reports as
    # NO_TEMPLATE_FOR_TYPE below, same as any other unresolvable type.
    local ticket_type=""
    if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
      ticket_type=$(get_ticket_manifest_field "$TICKET_ID" type 2>/dev/null)
    fi
    local template_path
    template_path=$(resolve_template "$ticket_type" 2>/dev/null) || true
    local template_rc=$?
    if [ "$template_rc" = "3" ] || [ -z "$template_path" ]; then
      local display_type="${ticket_type:-<none>}"
      _plog "$LOG_FILE" "META" "gate-stop" "fail" "NO_TEMPLATE_FOR_TYPE — no template for task type '$display_type'; add templates/${display_type}.md"
      hb_gate "entry-gate" "fail" "NO_TEMPLATE_FOR_TYPE" "{\"type\":\"$display_type\"}"
      return 2
    fi
    _plog "$LOG_FILE" "GATE" "planned-check" "done" "template resolved: $template_path"

    # 2.7c: Body completeness check (active gate-stop)
    local body_check_rc=0
    check_planned_body "$TICKET_ID" "$ticket_type" "$planned_desc" "true" 2>/dev/null || body_check_rc=$?
    if [ "$body_check_rc" != "0" ]; then
      local missing_sections="${BODY_CHECK_MISSING:-unknown}"
      _plog "$LOG_FILE" "META" "gate-stop" "fail" "PLANNED_BODY_INCOMPLETE — $ticket_type ticket missing $missing_sections"
      hb_gate "entry-gate" "fail" "PLANNED_BODY_INCOMPLETE" "{\"type\":\"$ticket_type\",\"missing\":\"$missing_sections\"}"
      return 2
    fi
    _plog "$LOG_FILE" "GATE" "planned-check" "done" "body complete for type $ticket_type"

    # 2.7d: Exploration depth mismatch detection (soft signal, never blocks)
    # Read through the shared extractor (planner-context-extract.sh, GitHub
    # #513): the real anchored, fence-aware block only, first field line
    # only — a `### Planner Context` or fenced copy above it is ignored.
    # Exploration Depth is an optional Schema-Version 2 field
    # (docs/planner-context-schema.md) that planner_context_generate does not
    # emit, so this check is dormant for planner-generated blocks and fires
    # only when a block carries the field. Kept rather than dropped: the
    # field is still validated by planned-ticket-check.sh, and a block that
    # declares a depth should still get the mismatch warning.
    local pc_block exploration_depth
    pc_block=$(_extract_planner_context_block "$planned_desc")
    exploration_depth=$(printf '%s\n' "$pc_block" | planner_context_field "Exploration Depth")
    if [ -n "$exploration_depth" ] && [ -n "$complexity" ]; then
      local affected_services_str svc_count
      affected_services_str=$(printf '%s\n' "$pc_block" | planner_context_field "Affected Services")
      svc_count=$(echo "$affected_services_str" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -cv '^$' || true)
      svc_count=${svc_count:-1}
      [ "$svc_count" -ge 1 ] 2>/dev/null || svc_count=1
      local mismatch_rc=0
      check_exploration_depth_mismatch "$exploration_depth" "$complexity" "$svc_count" 2>/dev/null || mismatch_rc=$?
      if [ "$mismatch_rc" = "1" ]; then
        _plog "$LOG_FILE" "GATE" "planned-check" "warn" "exploration depth mismatch: depth=$exploration_depth complexity=$complexity services=$svc_count"
        hb_gate "planned-check" "warn" "exploration depth mismatch" "{\"depth\":\"$exploration_depth\",\"complexity\":\"$complexity\",\"services\":\"$svc_count\"}"
      fi
    fi

    # 2.7e: DoR entry-gate refusal (dor-readiness-gate-foundation task 6.1).
    # Resolves readiness through ensure_ticket_readiness — never a raw
    # ticket_is_ready read, so a never-scanned planned ticket is evaluated
    # live here rather than read as permanently not-ready (design.md
    # Decision 3) — and independently checks ticket_dispatch_blocked_by_flags.
    # The two conditions are evaluated separately, never folded into one
    # cached object: the flags half must stay live even when the cached
    # `ready` object is stale, which is what lets approve.sh's
    # needs-info clear un-gate a ticket immediately (design.md Decision 3/8).
    local readiness_rc=0
    DOR_MISSING="[]"
    if declare -f ensure_ticket_readiness >/dev/null 2>&1; then
      ensure_ticket_readiness "$TICKET_ID" 2>/dev/null || readiness_rc=$?
    fi
    local flags_blocked="false"
    if declare -f ticket_dispatch_blocked_by_flags >/dev/null 2>&1 &&
      ticket_dispatch_blocked_by_flags "$TICKET_ID" 2>/dev/null; then
      flags_blocked="true"
    fi
    if [ "$readiness_rc" != "0" ] || [ "$flags_blocked" = "true" ]; then
      local not_ready_codes
      not_ready_codes=$(echo "${DOR_MISSING:-[]}" | jq -r 'join(",")' 2>/dev/null) || not_ready_codes=""
      if [ "$readiness_rc" = "2" ] && [ -z "$not_ready_codes" ]; then
        not_ready_codes="unavailable"
      fi
      if [ "$flags_blocked" = "true" ] && ! grep -q ',FLAG_NEEDS_INFO,' <<<",${not_ready_codes},"; then
        not_ready_codes="${not_ready_codes:+${not_ready_codes},}FLAG_NEEDS_INFO"
      fi
      [ -n "$not_ready_codes" ] || not_ready_codes="unknown"
      _plog "$LOG_FILE" "META" "gate-stop" "fail" "TICKET_NOT_READY — ${not_ready_codes}"
      hb_gate "entry-gate" "fail" "TICKET_NOT_READY" "{\"codes\":\"$not_ready_codes\"}"
      return 2
    fi
  fi
  return 0
}

# ── Mode: planned (pre-APPRAISE fail-fast, issue #410) ────────────────────────
#
# Runs Check 2.7 alone, before the router's first APPRAISE spawn. Without it a
# planned ticket missing Test User / Scope / Navigation Path (or one whose DoR
# verdict is not-ready) was only stopped at the entry gate, after APPRAISE and
# EXEC had both run to completion — 15-20 minutes of agent time spent on a
# ticket that could never pass. The checks are identical to the entry gate's
# (one function), so this can only stop a ticket the entry gate would have
# stopped anyway.
#
# Never holds and never gate-stops on a tracker read failure: this is an early
# exit, not the authoritative gate. A failed fetch logs a skip and returns 0 so
# the entry gate (with its own retry/hold policy) still decides. An ad-hoc
# ticket costs no Linear call at all. Exit 0 pass / not planned / deferred,
# 2 gate-stop (META|gate-stop line already written).
_gate_planned() {
  _gate_refused_stop "entry-gate" || return $?
  if ! declare -f ticket_is_planned >/dev/null 2>&1 || ! ticket_is_planned "$TICKET_ID" 2>/dev/null; then
    return 0
  fi
  local issue_json
  if ! issue_json=$(get_issue "$TICKET_ID" 2>/dev/null) ||
    ! require_issue_payload "$issue_json" 2>/dev/null; then
    _plog "$LOG_FILE" "GATE" "planned-precheck" "skip" "issue fetch failed — deferring to entry gate"
    return 0
  fi
  local rc=0
  _gate_planned_checks "$issue_json" "" || rc=$?
  if [ "$rc" -ne 0 ]; then
    return "$rc"
  fi
  _plog "$LOG_FILE" "GATE" "planned-precheck" "done" "planned ticket structurally complete"
  return 0
}

# ── Mode: entry ────────────────────────────────────────────────────────────────

_gate_entry() {
  # Write gate start event
  _plog "$LOG_FILE" "GATE" "gate" "start" ""
  _gate_refused_stop "entry-gate" || return $?

  local artifact_path complexity autonomy artifact_type log_view
  # Populated by Check 2.6's vplan source resolution when it needs to fetch
  # the issue for the description-tier fallback (task 3.3) — Check 2.7
  # reuses it instead of fetching a second time. Stays empty when 2.6 never
  # runs (no artifact_path) or resolves its table from notes.md/body.md
  # without ever needing the description.
  local _gate_c26_issue_json=""
  artifact_path=$(_get_artifact_path)
  complexity=$(_get_complexity)
  autonomy=$(_get_autonomy)
  artifact_type=$(_get_artifact_type "$artifact_path")

  # Seam audit Track 0.3: complexity and artifact type gate the auto-approve
  # path, so a missing value stops the gate — it is never read as `simple` /
  # `simple-fix` (which agree by default and auto-approved).
  if [ -z "$complexity" ]; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "COMPLEXITY_MISSING — notes.md ## Complexity has no readable **Score:** (simple|complex)"
    hb_gate "entry-gate" "fail" "complexity missing" "{}"
    return 2
  fi
  if [ -z "$artifact_type" ]; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "ARTIFACT_TYPE_MISSING — no EXEC|create-artifact|done| type and no plan artifact on disk"
    hb_gate "entry-gate" "fail" "artifact type missing" "{\"path\":\"$artifact_path\"}"
    return 2
  fi

  # Commercial Evidence MVP (Branch B): single canonical writer for
  # META|complexity, guarded to fire once per ticket — present on both the
  # standard route (this function) and the planned-ticket fast-path, which
  # also flows through _gate_entry.
  wz_view "$LOG_FILE" || true
  log_view="$_WZ_PATH"
  if ! grep -q '|META|complexity|info|' "$log_view" 2>/dev/null; then
    _plog "$LOG_FILE" "META" "complexity" "info" "$complexity"
    # human-cost-evidence D4: which axes made that class, under the same
    # once-per-ticket guard. Never changes the gate's result.
    _plog "$LOG_FILE" "META" "complexity-axes" "info" "$(_gate_complexity_axes_json "$complexity")" || true
  fi

  # Check 1: Artifact file existence (accepts files and openspec directories)
  if [ -n "$artifact_path" ] && [ ! -f "$artifact_path" ] && [ ! -d "$artifact_path" ]; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "EXEC_NO_ARTIFACT"
    hb_gate "entry-gate" "fail" "artifact missing" "{\"path\":\"$artifact_path\"}"
    return 2
  fi

  # Check 2: Complexity-artifact coherence
  # Normalize both values to canonical forms before comparison:
  #   simple / simple-fix → "simple"
  #   complex / openspec  → "complex"
  # This prevents false positives when complexity="simple" and artifact="simple-fix"
  # (they are equivalent) and catches the reverse mismatch (simple + openspec).
  local _norm_complexity _norm_artifact
  case "$complexity" in
  simple | simple-fix) _norm_complexity="simple" ;;
  complex | openspec) _norm_complexity="complex" ;;
  *) _norm_complexity="$complexity" ;;
  esac
  case "$artifact_type" in
  simple-fix | simple) _norm_artifact="simple" ;;
  openspec | complex) _norm_artifact="complex" ;;
  *) _norm_artifact="$artifact_type" ;;
  esac
  if [ "$_norm_complexity" != "$_norm_artifact" ]; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "COMPLEXITY_ARTIFACT_MISMATCH — complexity=$complexity (normalized=$_norm_complexity) artifact=$artifact_type (normalized=$_norm_artifact)"
    hb_gate "entry-gate" "fail" "complexity-artifact mismatch" "{\"complexity\":\"$complexity\",\"normalized_complexity\":\"$_norm_complexity\",\"artifact\":\"$artifact_type\",\"normalized_artifact\":\"$_norm_artifact\"}"
    return 2
  fi

  # Check 2.5: Content quality score (from critique in notes.md)
  # Distinguish: critique never ran (section absent, no start marker → skip,
  #              backward compat / paths that never critique) vs.
  #              critique started but wrote no section (APPRAISE|critique|start
  #              logged → gate-stop CRITIQUE_NOT_RUN: a failed evaluator is
  #              "not run", never "no findings") vs.
  #              critique ran but failed (section present but no score → gate-stop)
  local critique_score critique_status td has_critique
  if command -v resolve_ticket_dir &>/dev/null; then
    td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || true)
  fi
  if [ -z "$td" ]; then
    td="."
  fi
  critique_score=$(get_critique_score "$td" 2>/dev/null || true)
  critique_status=$(get_critique_status "$td" 2>/dev/null || true)
  # Refused (two-user deployment): the critique may say BLOCKED. Never "no
  # critique ran".
  local cr_view
  if ! wz_view "$td/critique-result.txt" || { cr_view="$_WZ_PATH" && ! wz_view "$td/notes.md"; }; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "CRITIQUE_STATUS_MISSING — notes.md or critique-result.txt is there and was refused"
    hb_gate "entry-gate" "fail" "critique status missing" "{\"source\":\"refused\"}"
    return 2
  fi
  # Check whether the Readiness Critique section exists at all
  if [ -f "$td/notes.md" ] &&
    grep -q '## Readiness Critique' "$_WZ_PATH" 2>/dev/null; then
    has_critique="true"
  else
    has_critique="false"
  fi

  if [ "${has_critique}" = "false" ] && grep -q '|APPRAISE|critique|start|' "$log_view" 2>/dev/null; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "CRITIQUE_NOT_RUN — appraise started the readiness critique but notes.md has no ## Readiness Critique section (critique crashed or its fetch failed); re-run /ticket-critique {ID} --from-appraise"
    hb_gate "entry-gate" "fail" "critique not run" "{\"has_critique\":\"false\",\"critique_started\":\"true\"}"
    return 2
  fi

  # Seam audit Track 0.3: ticket-critique's status is computed by
  # critique-status.sh, which also writes it (with the score and BLOCKER
  # count it was given) as a CRITIQUE_RESULT block in the ticket dir. An
  # unparseable block, or one for another ticket, stops the gate. A valid one
  # is combined with the notes.md values strictly — never a replacement, so a
  # stale file can only make the gate stricter: the stricter status
  # (BLOCKED > WARNINGS > CLEAR), the lower score and the higher BLOCKER count
  # win. Without a file (a critique from before it existed) the notes.md
  # values stand, read case-insensitively.
  local critique_blocker_override=""
  if [ -f "$td/critique-result.txt" ]; then
    has_critique="true"
    local _cr_ticket _cr_status _cr_score _cr_blockers _cr_notes_blockers
    _cr_ticket=$(_gate_critique_field "$cr_view" TICKET)
    _cr_status=$(_gate_critique_field "$cr_view" STATUS)
    _cr_score=$(_gate_critique_field "$cr_view" SCORE)
    _cr_blockers=$(_gate_critique_field "$cr_view" BLOCKERS)
    case "$_cr_status" in
    BLOCKED | WARNINGS | CLEAR) ;;
    *) _cr_status="" ;;
    esac
    if [ "$_cr_ticket" != "$TICKET_ID" ] || [ -z "$_cr_status" ] ||
      ! [[ "$_cr_score" =~ ^[0-9]+$ ]] || ! [[ "$_cr_blockers" =~ ^[0-9]+$ ]]; then
      _plog "$LOG_FILE" "META" "gate-stop" "fail" "CRITIQUE_STATUS_MISSING — critique-result.txt is not a valid CRITIQUE_RESULT for $TICKET_ID (TICKET/STATUS/SCORE/BLOCKERS); re-run /ticket-critique $TICKET_ID --from-appraise"
      hb_gate "entry-gate" "fail" "critique status missing" "{\"source\":\"critique-result.txt\"}"
      return 2
    fi
    case "$critique_status/$_cr_status" in
    BLOCKED/* | */BLOCKED) critique_status="BLOCKED" ;;
    WARNINGS/* | */WARNINGS) critique_status="WARNINGS" ;;
    *) critique_status="CLEAR" ;;
    esac
    if ! [[ "$critique_score" =~ ^[0-9]+$ ]] || [ "$_cr_score" -lt "$critique_score" ]; then
      critique_score="$_cr_score"
    fi
    _cr_notes_blockers=$(get_critique_blocker_count "$td" 2>/dev/null || echo "0")
    [[ "$_cr_notes_blockers" =~ ^[0-9]+$ ]] || _cr_notes_blockers=0
    critique_blocker_override="$_cr_blockers"
    [ "$_cr_notes_blockers" -le "$_cr_blockers" ] || critique_blocker_override="$_cr_notes_blockers"
  fi

  if [ "${has_critique}" = "true" ] && [ -n "$critique_score" ] && [ -z "$critique_status" ]; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "CRITIQUE_STATUS_MISSING — ## Readiness Critique **Status:** absent or not BLOCKED|WARNINGS|CLEAR"
    hb_gate "entry-gate" "fail" "critique status missing" "{\"has_critique\":\"true\"}"
    return 2
  fi

  if [ "${has_critique}" = "true" ] && [ -z "$critique_score" ]; then
    # Critique ran but produced no score — structural failure, do not proceed
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "CRITIQUE_SCORE_MISSING — ## Readiness Critique exists but **Score:** absent or unparseable"
    hb_gate "entry-gate" "fail" "critique score missing" "{\"has_critique\":\"true\"}"
    return 2
  fi

  if [ -n "$critique_score" ]; then
    # Score plausibility cross-check (issue #422). ticket-critique's
    # "BLOCKER score ceiling" rule caps the score at 70 for one [BLOCKER]
    # finding and at 50 for two or more — this is the same table, so the
    # rubric and the gate cannot disagree. Computed before the BLOCKED
    # stop below: a BLOCKED critique carrying a high score is exactly the
    # inconsistency this catches, and returning on BLOCKED first used to
    # make the check unreachable for it.
    local critique_blocker_count critique_max_plausible=""
    critique_blocker_count=$(get_critique_blocker_count "$td" 2>/dev/null || echo "0")
    [ -z "$critique_blocker_override" ] || critique_blocker_count="$critique_blocker_override"
    if [[ "$critique_blocker_count" =~ ^[0-9]+$ ]] && [[ "$critique_score" =~ ^[0-9]+$ ]]; then
      if [ "$critique_blocker_count" -ge 2 ] && [ "$critique_score" -gt 50 ]; then
        critique_max_plausible=50
      elif [ "$critique_blocker_count" -ge 1 ] && [ "$critique_score" -gt 70 ]; then
        critique_max_plausible=70
      fi
    fi

    # BLOCKED status is a hard stop. The code stays CRITIQUE_BLOCKED even
    # when the score is implausible — the ticket genuinely has blockers, so
    # it must still classify as a readiness stop — but the scoring defect is
    # named in the trailing detail rather than silently discarded.
    if [ "$critique_status" = "BLOCKED" ]; then
      if [ -n "$critique_max_plausible" ]; then
        _plog "$LOG_FILE" "META" "gate-stop" "fail" "CRITIQUE_BLOCKED — CRITIQUE_SCORE_IMPLAUSIBLE: score $critique_score with $critique_blocker_count BLOCKER(s) (max plausible: $critique_max_plausible)"
        hb_gate "entry-gate" "fail" "critique blocked; score implausible" "{\"score\":\"$critique_score\",\"status\":\"$critique_status\",\"blockers\":\"$critique_blocker_count\",\"max_plausible\":$critique_max_plausible}"
      else
        _plog "$LOG_FILE" "META" "gate-stop" "fail" "CRITIQUE_BLOCKED"
        hb_gate "entry-gate" "fail" "critique blocked" "{\"score\":\"$critique_score\",\"status\":\"$critique_status\"}"
      fi
      return 2
    fi

    # Score below 40 holds the ticket — validate integer before comparison
    if [[ "$critique_score" =~ ^[0-9]+$ ]] && [ "$critique_score" -lt 40 ]; then
      _plog "$LOG_FILE" "GATE" "gate" "fail" "held: content quality score $critique_score < 40"
      hb_gate "entry-gate" "fail" "held: content quality score below threshold" "{\"score\":\"$critique_score\",\"threshold\":40}"
      _gate_emit_held "critique-score-below-threshold"
      return 1
    fi

    if [ -n "$critique_max_plausible" ]; then
      _plog "$LOG_FILE" "META" "gate-stop" "fail" "CRITIQUE_SCORE_IMPLAUSIBLE — score $critique_score with $critique_blocker_count BLOCKER(s) (max plausible: $critique_max_plausible)"
      hb_gate "entry-gate" "fail" "critique score implausible" "{\"score\":\"$critique_score\",\"blockers\":\"$critique_blocker_count\",\"max_plausible\":$critique_max_plausible}"
      return 2
    fi
  fi

  # Check 2.5a: Zero-AC structural gate
  # A ticket with zero acceptance criteria has nothing to verify — hard stop.
  # Runs even without critique (reads context.md directly).
  # When ac_count resolves empty (context.md missing or unreadable), default to
  # blocking — a missing context.md is not a signal that ACs exist. This prevents
  # the ZERO_AC→auto-approve inconsistency where the gate blocks on attempts 1-2
  # but auto-approves on attempt 3 when context.md resolution silently fails.
  local ac_count
  ac_count=$(get_ac_count "$td" 2>/dev/null || echo "")
  if [ -z "$ac_count" ]; then
    # context.md missing or unreadable — can't determine AC count
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "ZERO_AC — unable to determine acceptance criteria count (context.md missing or unreadable)"
    hb_gate "entry-gate" "fail" "zero acceptance criteria — count unresolvable" "{\"ac_count\":\"unresolvable\"}"
    return 2
  fi
  if [ "$ac_count" = "0" ]; then
    _plog "$LOG_FILE" "META" "gate-stop" "fail" "ZERO_AC — ticket has zero acceptance criteria; nothing verifiable exists"
    hb_gate "entry-gate" "fail" "zero acceptance criteria" "{\"ac_count\":\"0\"}"
    return 2
  fi

  # Check 2.5b: Bug repro structural gate
  # A bug ticket without reproduction steps cannot be verified — hard stop.
  # Reproductions steps cannot be derived by the LLM; they must come from the ticket.
  local ticket_type has_repro
  # The manifest type decides when the ticket has one (#677: a planned ticket
  # has no type label); get_ticket_type is the hand-filed fallback.
  ticket_type=""
  if declare -f ticket_type_from_manifest >/dev/null 2>&1; then
    ticket_type=$(ticket_type_from_manifest "$TICKET_ID")
  fi
  [ -n "$ticket_type" ] || ticket_type=$(get_ticket_type "$td" 2>/dev/null || echo "feature")
  if [ "$ticket_type" = "bug" ]; then
    has_repro=$(get_has_repro_steps "$td" 2>/dev/null || echo "false")
    if [ "$has_repro" = "false" ]; then
      _plog "$LOG_FILE" "META" "gate-stop" "fail" "BUG_NO_REPRO — bug ticket has no reproduction steps; verifier cannot reproduce the issue"
      hb_gate "entry-gate" "fail" "bug without repro steps" "{\"ticket_type\":\"bug\"}"
      return 2
    fi
  fi

  # Save ticket directory before Check 2.6 overwrites it — cross-validation needs the
  # original td (ticket workspace) to read notes.md, not the artifact scan target.
  local gate_td="${td:-.}"

  # Check 2.6: Verification readiness — check plan artifact for all 4 prerequisites
  # Verification prerequisites are independent of critique readiness. Check them
  # whenever we have an artifact, regardless of whether a critique has run yet.
  if [ -n "$artifact_path" ] && { [ -f "$artifact_path" ] || [ -d "$artifact_path" ]; }; then
    local has_test_user has_nav_path has_expected_behavior has_env_prereqs missing_count

    # Verification-plan extraction (task 3.2: delegated to the shared
    # vplan_parse — one parser, shared with dor-check.sh, design.md
    # Decision 5). Source order (task 3.3): notes.md → the planner's
    # body.md (both through verify_readiness_vplan) → the ticket
    # description, which only the gate reads: the first source that yields a
    # non-empty per-criterion table wins, and the chosen source is recorded
    # in the gate's own log line below. The issue fetch this needs for the
    # description tier is hoisted here from Check 2.7 rather than duplicated
    # — a fetch failure surfaces via the same _gate_fetch_issue_fail path.
    local vplan_section="" vplan_source="none" vplan_rows=0 vplan_verifiable=0 vplan_cols="0 0 0 0"
    local vplan_refused=0 _mode_text=""
    if declare -f verify_readiness_vplan >/dev/null 2>&1; then
      verify_readiness_vplan "$TICKET_ID" "$gate_td" || vplan_refused=1
      vplan_section="$VR_VPLAN_FOUND"
      vplan_source="$VR_VPLAN_SOURCE"
      vplan_rows="$VR_VPLAN_ROWS"
      vplan_verifiable="$VR_VPLAN_VERIFIABLE"
      vplan_cols="${VR_VPLAN_COLS:-0 0 0 0}"
    fi

    if [ "$vplan_source" = "none" ]; then
      _gate_c26_issue_json=$(_gate_fetch_issue "$TICKET_ID") || return $?
      local desc_text
      desc_text=$(echo "$_gate_c26_issue_json" | jq -r '.description // ""')
      if declare -f vplan_parse >/dev/null 2>&1 && vplan_parse "$desc_text" 2>/dev/null; then
        vplan_section="1"
        vplan_source="description"
        vplan_rows="$VPLAN_ROWS"
        vplan_verifiable="$VPLAN_VERIFIABLE"
        vplan_cols="$VPLAN_V_ROLE $VPLAN_V_NAV $VPLAN_V_DATA $VPLAN_V_EXPECTED"
      fi
    fi

    _plog "$LOG_FILE" "GATE" "vplan-source" "done" "source=$vplan_source rows=$vplan_rows verifiable=$vplan_verifiable"

    # Score the plan with the shared scorer (verify-readiness.sh). The table
    # vouches for a prerequisite only when every verifiable row fills that
    # column (seam audit Track 0.3); the rest are scanned for in the
    # artifact (an openspec change directory: every *.md in it).
    # The ticket mode is verify's own classification (verify_mode_classify
    # over the plan + context.md, the text verify Step 1e reads), mapped to a
    # prerequisite profile: live-backend and api-only → api-only, build-only →
    # build-only, diff-only → diff-only (expected behaviour only), browser →
    # browser, or api-only when the text carries no signal at all.
    # Scorer unavailable → browser with every prerequisite missing (the
    # strictest profile).
    local _ticket_mode="browser" _required_count=4 has_build_command=0 has_build_outcome=0
    local _mode_plan="$artifact_path"
    [ -d "$artifact_path" ] && _mode_plan="$gate_td/notes.md"
    # A text that was refused (two-user deployment) gives the same answer, and
    # the hold below is then enforced: what it says is not known.
    if declare -f verify_readiness_score >/dev/null 2>&1; then
      if [ "$vplan_refused" = 0 ] && _mode_text=$(verify_mode_text "$_mode_plan" "$gate_td"); then
        verify_readiness_score "$artifact_path" "$_mode_text" "$vplan_section" "$vplan_verifiable" "$vplan_cols" || vplan_section=1
      else
        verify_readiness_unavailable
        vplan_section=1
      fi
      _ticket_mode="$VR_MODE"
      _required_count="$VR_REQUIRED"
      missing_count="$VR_MISSING"
      has_test_user="$VR_TEST_USER"
      has_nav_path="$VR_NAV"
      has_expected_behavior="$VR_EXPECTED"
      has_env_prereqs="$VR_ENV"
      has_build_command="$VR_BUILD_COMMAND"
      has_build_outcome="$VR_BUILD_OUTCOME"
    else
      VR_PLAN_TEST_USER=0 VR_PLAN_NAV=0
      has_test_user=0 has_nav_path=0 has_expected_behavior=0 has_env_prereqs=0
      missing_count=4
    fi
    # Pre-fallback values for cross-validation: the plan's own data (not the
    # artifact scan) determines whether critique gaps were truly resolved.
    local plan_has_test_user="$VR_PLAN_TEST_USER"
    local plan_has_nav_path="$VR_PLAN_NAV"
    # TEST SEAM (read by tests only, never by the pipeline): when the caller sets
    # GATE_CHECK_TEST_MODE=1, expose the classification after _gate_entry returns
    # as GATE_CHECK_TEST_TICKET_MODE (e.g. a planner-synthesized test-data chore
    # classifies api-only, planner-test-data-derivation 6.6). Unset in
    # production, so nothing is exported and no gate decision depends on it.
    if [ "${GATE_CHECK_TEST_MODE:-0}" = "1" ]; then
      GATE_CHECK_TEST_TICKET_MODE="$_ticket_mode"
    fi

    # Hold if 2+ missing for browser tickets, or any missing for API-only/
    # build-only/diff-only (verify_readiness_score's INCOMPLETE threshold; this gate is the
    # only caller that holds on it — appraise-exec Step 3.8 is advisory).
    # Only enforce when a verification plan was attempted (plan section exists)
    # or a critique has been run (indicating the plan SHOULD exist). Tickets
    # without either are pre-verification-plan and the hold would be a false
    # positive — skip enforcement for them.
    if [ -n "$vplan_section" ] || [ -n "$critique_score" ]; then
      local _hold_threshold=2
      [ "$_ticket_mode" != "browser" ] && _hold_threshold=1
      if [ "$missing_count" -ge "$_hold_threshold" ] 2>/dev/null; then
        if [ "$_ticket_mode" = "build-only" ]; then
          _plog "$LOG_FILE" "GATE" "gate" "fail" "held: plan missing $missing_count/${_required_count} verification prerequisites (mode=$_ticket_mode build_command=$has_build_command build_outcome=$has_build_outcome)"
          hb_gate "entry-gate" "fail" "held: plan missing verification prerequisites" "{\"artifact\":\"$artifact_path\",\"missing\":\"$missing_count\",\"required\":\"$_required_count\",\"mode\":\"$_ticket_mode\",\"build_command\":\"$has_build_command\",\"build_outcome\":\"$has_build_outcome\"}"
          _gate_emit_held "verification-prerequisites-missing"
        else
          _plog "$LOG_FILE" "GATE" "gate" "fail" "held: plan missing $missing_count/${_required_count} verification prerequisites (mode=$_ticket_mode test_user=$has_test_user nav=$has_nav_path expected=$has_expected_behavior env=$has_env_prereqs)"
          hb_gate "entry-gate" "fail" "held: plan missing verification prerequisites" "{\"artifact\":\"$artifact_path\",\"missing\":\"$missing_count\",\"required\":\"$_required_count\",\"mode\":\"$_ticket_mode\",\"test_user\":\"$has_test_user\",\"nav\":\"$has_nav_path\",\"expected\":\"$has_expected_behavior\",\"env\":\"$has_env_prereqs\"}"
          _gate_emit_held "verification-prerequisites-missing"
        fi
        return 1
      fi
    fi # vplan_section || critique_score guard

    # Check 2.6b: the no-browser switch (plugin-repo-split D7). With
    # VERIFY_NO_BROWSER=true a ticket whose verify would run a browser
    # (verify_mode_classify, the mode VERIFY Step 1e runs; a ticket nothing
    # places counts as browser) is held here, before an implement run is
    # spent on it. Held, never failed: the hold ends when the gate, run
    # again, finds another mode stated or the switch off. Unset: nothing
    # here runs. A text that could not be read was held above.
    if declare -f verify_no_browser >/dev/null 2>&1 && verify_no_browser; then
      local _nb_need=""
      if _nb_need=$(verify_browser_need "$_mode_text" "$TICKET_ID" "$gate_td"); then
        _plog "$LOG_FILE" "GATE" "gate" "fail" "held: verify needs a browser (mode=browser, ${_nb_need}) — $(verify_no_browser_note "$_nb_need" "$(basename "$_mode_plan")")"
        hb_gate "entry-gate" "fail" "held: verify needs a browser and VERIFY_NO_BROWSER=true" "{\"mode\":\"browser\",\"need\":\"$_nb_need\"}"
        _gate_emit_held "verify-browser-forbidden"
        return 1
      fi
    fi

    # Cross-validation: if critique flagged specific gaps, verify the PLAN resolved them.
    # Uses pre-fallback plan_has_* values — the verification plan must resolve critique
    # gaps with its own data. Artifact fallback data doesn't count (it wasn't derived).
    # A critique BLOCKER that's still unaddressed in the plan means the LLM couldn't
    # derive the missing info from code/nav-hints/app-knowledge either → hold.
    # Uses gate_td (ticket workspace) — td was reassigned in Check 2.6.
    # NOTE: bare ((x++)) exits 1 when x=0 (post-increment evaluates as falsy),
    # triggering set -e. Use || true or $((x+1)) to avoid this.
    # Browser-only: nav_path/test_user gaps are meaningless for build-only/api-only
    # tickets (no UI exists to navigate, no test user to log in as) — mirrors the
    # mode-aware missing_count check above. Without this guard, a critique correctly
    # flagging "no navigation path" on a build-only ticket held it forever, since the
    # plan can never supply a navigation path that doesn't exist.
    if [ "$_ticket_mode" = "browser" ]; then
      local critique_nav_gap critique_user_gap critique_repro_gap cross_failures
      cross_failures=0
      if get_critique_has_finding "$gate_td" 'No navigation path' 2>/dev/null; then
        critique_nav_gap="true"
        if [ "${plan_has_nav_path:-0}" = "0" ]; then
          cross_failures=$((cross_failures + 1))
        fi
      fi
      if get_critique_has_finding "$gate_td" 'No test user' 2>/dev/null; then
        critique_user_gap="true"
        if [ "${plan_has_test_user:-0}" = "0" ]; then
          cross_failures=$((cross_failures + 1))
        fi
      fi
      # Repro steps are special: they can't be derived by the LLM. If the critique flagged
      # no repro steps, the ticket author must provide them — no plan can compensate.
      if get_critique_has_finding "$gate_td" 'Bug without repro steps' 2>/dev/null; then
        critique_repro_gap="true"
        cross_failures=$((cross_failures + 1))
      fi

      if [ "$cross_failures" -ge 1 ] 2>/dev/null; then
        _plog "$LOG_FILE" "GATE" "gate" "fail" "held: critique-plan cross-validation failed — $cross_failures critique gap(s) still unaddressed (nav_gap=${critique_nav_gap:-false} user_gap=${critique_user_gap:-false} repro_gap=${critique_repro_gap:-false})"
        hb_gate "entry-gate" "fail" "held: critique-plan cross-validation failed" "{\"nav_gap\":\"${critique_nav_gap:-false}\",\"user_gap\":\"${critique_user_gap:-false}\",\"repro_gap\":\"${critique_repro_gap:-false}\",\"cross_failures\":\"$cross_failures\"}"
        _gate_emit_held "critique-cross-validation-failed"
        return 1
      fi
    fi
  fi

  # Check 2.7: Planned ticket validation (template + body completeness)
  # For planned-labeled tickets, validates:
  #   1. Planner Context block is well-formed (passive, observe-only)
  #   2. Type label resolves to a known template (active gate-stop)
  #   3. Body has all required sections for the type (active gate-stop)
  # Phase 2 (appraise-fast-path) runs independently in ticket-appraise Step 1.3
  # via check_fast_path_eligible, which re-validates the Planner Context block
  # and routes to fast-path or full investigation based on the result.
  local issue_json
  # Reuse Check 2.6's fetch (task 3.3) when it already needed the issue for
  # its description-tier vplan fallback — avoids a second Linear call for
  # the same ticket in the same gate run.
  if [ -n "$_gate_c26_issue_json" ]; then
    issue_json="$_gate_c26_issue_json"
  else
    issue_json=$(_gate_fetch_issue "$TICKET_ID") || return $?
  fi
  # Shared with --mode planned (issue #410), which runs these same checks
  # before APPRAISE so a structurally incomplete planned ticket stops before
  # any agent time is spent on it. Re-run here regardless: the body can be
  # edited between the two, and this is the authoritative gate.
  _gate_planned_checks "$issue_json" "$complexity" || return $?

  if _gate_managed; then
    _gate_managed_end gate
    return $?
  fi

  # Control facts (slice 4b, design D3): fleetd's count of open
  # [needs-human] questions no person has released holds the ticket for a
  # person in every mode, also over a person's approval in the manifest.
  # With no facts (the flag off) nothing happens here.
  local _cf_unrel=""
  if _cf_unrel=$(_gate_cf_unreleased); then
    _gate_cf_unreleased_hold gate "$_cf_unrel"
    return 1
  fi

  # Auto mode (auto-mode-no-complexity-hold D3): one branch decides for a
  # ticket of any class, and nothing below this line runs for it. The checks
  # below are semi-auto's and manual's and are unchanged; their `auto`
  # conditions are kept as they were and are no longer reached.
  if [ "$autonomy" = "auto" ]; then
    _gate_entry_auto "$complexity" "$gate_td" || return $?
    return 0
  fi

  # Check 2.8b: Complex + auto/semi-auto + approved → auto-approve.
  # tracker-approval-by-script: manifest is the sole approval decision read
  # — no tracker fetch, no fallback. In auto and semi-auto modes, a local
  # approval fact means the human has explicitly signaled approval via
  # approve.sh — don't hold complex tickets that have it. Only applies
  # to non-manual modes (manual has its own check at Check 4).
  if [ "$complexity" = "complex" ] && { [ "$autonomy" = "auto" ] || [ "$autonomy" = "semi-auto" ]; }; then
    local _c28b_verdict
    _c28b_verdict=$(_gate_manifest_approved "$TICKET_ID" "Ready" "$(_gate_approval_need "$complexity" "$autonomy")")
    if [ "$_c28b_verdict" = "hold-missing-manifest" ]; then
      _plog "$LOG_FILE" "META" "manifest" "warn" "MANIFEST_MISSING — no local manifest for $TICKET_ID at approval check 2.8b"
    fi
    if [ "$_c28b_verdict" = "hold-plan" ]; then
      _gate_plan_hold
      return 1
    fi
    if [ "$_c28b_verdict" = "pass" ]; then
      _plog "$LOG_FILE" "GATE" "gate" "done" "auto-approved (complex + $autonomy + approved)"
      hb_gate "entry-gate" "ok" "complex auto-approved" "{\"complexity\":\"$complexity\",\"autonomy\":\"$autonomy\",\"approved\":true}"
      _gate_emit_released "human" approval
      _write_gate_verdict PASS
      return 0
    fi
  fi

  # Check 2.8c: Complex + manual + approved + staged → pass.
  # Mirrors 2.8b for manual autonomy. Without this, Check 3 below ("complex
  # tickets are always held") unconditionally intercepts every complex ticket
  # before Check 4 (manual mode's own approved+Ready override) ever runs —
  # Check 4's condition was unreachable for any complex ticket in manual mode,
  # contradicting 2.8b's own comment ("manual has its own check at Check 4").
  if [ "$complexity" = "complex" ] && [ "$autonomy" = "manual" ]; then
    local _c28c_verdict
    _c28c_verdict=$(_gate_manifest_approved "$TICKET_ID" "Ready" "$(_gate_approval_need "$complexity" "$autonomy")")
    if [ "$_c28c_verdict" = "hold-missing-manifest" ]; then
      _plog "$LOG_FILE" "META" "manifest" "warn" "MANIFEST_MISSING — no local manifest for $TICKET_ID at approval check 2.8c"
    fi
    if [ "$_c28c_verdict" = "hold-plan" ]; then
      _gate_plan_hold
      return 1
    fi
    if [ "$_c28c_verdict" = "pass" ]; then
      _plog "$LOG_FILE" "GATE" "gate" "done" "manual mode overridden: approved + staged confirmed in local manifest (complex ticket)"
      hb_gate "entry-gate" "ok" "manual mode overridden by manifest approval (complex)" "{\"autonomy\":\"manual\",\"complexity\":\"complex\"}"
      _gate_emit_released "human" approval
      _write_gate_verdict PASS
      return 0
    fi
  fi

  # Check 3: Complex tickets are always held (unless bypassed above)
  if [ "$complexity" = "complex" ]; then
    _plog "$LOG_FILE" "GATE" "gate" "fail" "held: complex ticket"
    hb_gate "entry-gate" "fail" "held: complex ticket" "{\"complexity\":\"$complexity\"}"
    _gate_emit_held "complex-ticket"
    return 1
  fi

  # Check 4: Manual mode tickets are held UNLESS already approved locally.
  # If the manifest records approved=true and stage=Ready, the human has
  # already approved via approve.sh — override the local autonomy
  # setting and pass.
  if [ "$autonomy" = "manual" ]; then
    local _c4_verdict
    _c4_verdict=$(_gate_manifest_approved "$TICKET_ID" "Ready" "$(_gate_approval_need "$complexity" "$autonomy")")
    if [ "$_c4_verdict" = "hold-missing-manifest" ]; then
      _plog "$LOG_FILE" "META" "manifest" "warn" "MANIFEST_MISSING — no local manifest for $TICKET_ID at approval check 4"
    fi
    if [ "$_c4_verdict" = "hold-plan" ]; then
      _gate_plan_hold
      return 1
    fi
    if [ "$_c4_verdict" = "pass" ]; then
      _plog "$LOG_FILE" "GATE" "gate" "done" "manual mode overridden: approved + staged confirmed in local manifest"
      hb_gate "entry-gate" "ok" "manual mode overridden by manifest approval" "{\"autonomy\":\"manual\"}"
      _gate_emit_released "human" approval
      _write_gate_verdict PASS
      return 0
    fi
    _plog "$LOG_FILE" "GATE" "gate" "fail" "held: manual mode"
    hb_gate "entry-gate" "fail" "held: manual mode" "{\"autonomy\":\"$autonomy\"}"
    _gate_emit_held "manual-mode"
    return 1
  fi

  # Check 5: Simple + auto/semi-auto → auto-approve via flow.sh
  if [ "$complexity" = "simple" ] && { [ "$autonomy" = "auto" ] || [ "$autonomy" = "semi-auto" ]; }; then
    # Check 5a (seam audit Track 0.3): a policy approval never goes over an
    # open [needs-human] question in notes.md ## Open Questions. A human's
    # approve.sh (manifest approval) is not held here — gate-reconcile
    # (STEP_3_5) decides on the questions after a human approval.
    # Through the one per-mode counter (agent-assumed-questions D4): in
    # semi-auto every [agent-assumed] item is open. A count that cannot be
    # read, or a refused notes.md, reads as 1 (one may be open).
    local open_human
    open_human=$(_gate_open_human_for_need "$complexity" "$autonomy" "$gate_td")
    [[ "$open_human" =~ ^[0-9]+$ ]] || open_human=1
    local _c5a_need
    _c5a_need=$(_gate_approval_need "$complexity" "$autonomy" "$open_human")
    local _c5a_verdict=""
    [ "$_c5a_need" != "human" ] || _c5a_verdict=$(_gate_manifest_approved "$TICKET_ID" "Ready" "$_c5a_need")
    if [ "$_c5a_verdict" = "hold-plan" ]; then
      _gate_plan_hold
      return 1
    fi
    if [ "$_c5a_need" = "human" ] && [ "$_c5a_verdict" != "pass" ]; then
      _plog "$LOG_FILE" "GATE" "gate" "fail" "held: open [needs-human] question(s) ($open_human) in notes.md ## Open Questions — answer them, then run in your own terminal, from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $TICKET_ID"
      hb_gate "entry-gate" "fail" "held: open needs-human questions" "{\"open\":\"$open_human\"}"
      _gate_emit_held "open-human-questions"
      return 1
    fi
    # One approval is one fact (GitHub #767): a ticket the manifest already
    # records as approved at Ready (a human's approve.sh after an
    # earlier hold, or this check on a run that died before IMPLEMENT) is
    # not approved again — that wrote a second `human-approved` record and
    # replaced a human provenance with `policy`.
    # The write is read back, as in auto mode: an approval the manifest
    # does not record at Ready is a hold, never a logged pass.
    if [ "$(_gate_manifest_approved "$TICKET_ID" "Ready")" != "pass" ]; then
      local _c5_cause="" _c5_rc=0 _c5_after
      if [ -n "$FLOW_SH" ] && [ -f "$FLOW_SH" ]; then
        bash "$FLOW_SH" "$TICKET_ID" "human-approve" --provenance policy || _c5_rc=$?
      else
        _c5_cause="flow.sh not found"
      fi
      _c5_after=$(_gate_manifest_approved "$TICKET_ID" "Ready")
      if [ "$_c5_after" != "pass" ]; then
        if [ -n "$_c5_cause" ]; then
          :
        elif [ -z "${REPOS_ROOT:-}" ]; then
          _c5_cause="REPOS_ROOT not set, the manifest cannot be read"
        elif [ "$_c5_after" = "hold-missing-manifest" ]; then
          _c5_cause="no local manifest for $TICKET_ID"
        elif [ "$_c5_rc" -ne 0 ]; then
          _c5_cause="flow.sh human-approve exit $_c5_rc"
        else
          _c5_cause="the manifest does not record an approval at stage Ready after flow.sh human-approve"
        fi
        _plog "$LOG_FILE" "META" "gate-warn" "warn" "POLICY_APPROVAL_NOT_RECORDED — $_c5_cause"
        _plog "$LOG_FILE" "GATE" "gate" "fail" "held: default"
        hb_gate "entry-gate" "fail" "held: default fallback" "{\"cause\":\"policy approval not recorded\"}"
        _gate_emit_held "default-fallback"
        return 1
      fi
    fi
    _plog "$LOG_FILE" "GATE" "gate" "done" "auto-approved"
    hb_gate "entry-gate" "ok" "auto-approved" "{\"complexity\":\"$complexity\",\"autonomy\":\"$autonomy\"}"
    _gate_emit_released "policy"
    _write_gate_verdict PASS
    return 0
  fi

  # Fallback: held (should not reach here given the checks above, but safety net)
  _plog "$LOG_FILE" "GATE" "gate" "fail" "held: default"
  hb_gate "entry-gate" "fail" "held: default fallback" "{}"
  _gate_emit_held "default-fallback"
  return 1
}

# _gate_policy_write_stage_ok
# May the entry gate write a policy approval for this ticket now? rc 0 when
# the manifest has no stage yet (no manifest, unreadable, null, or a new ticket:
# flow.sh creates it) or its stage is Backlog, Todo, Approve or Ready: the
# stages at or before the approval point. rc 1, with the cause on stdout,
# for every other stage (Review, UAT, Done, Canceled, an unknown word): the
# approval was cleared when the ticket moved on, and `human-approve` there
# would set the stage back to Ready. Auto mode only: semi-auto's Check 5
# has no stage guard; it reads its write back and holds the same way
# (POLICY_APPROVAL_NOT_RECORDED) when the approval is not there.
_gate_policy_write_stage_ok() {
  local stage="" rc=0
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    stage=$(get_ticket_manifest_field "$TICKET_ID" stage 2>/dev/null) || rc=$?
    if manifest_refused "$rc"; then
      echo "the ticket's manifest was refused, so its stage is not known; no approval was written"
      return 1
    fi
    [ "$rc" -eq 0 ] || stage=""
  fi
  case "$stage" in
  "" | null | Backlog | Todo | Approve | Ready) return 0 ;;
  esac
  [[ "$stage" =~ ^[A-Za-z][A-Za-z-]*$ ]] || stage="not a known stage"
  echo "the ticket is at stage $stage, past the approval point; no approval was written"
  return 1
}

# _gate_entry_auto <complexity> <ticket-dir>
# The entry gate's approval decision in effective mode `auto`
# (auto-mode-no-complexity-hold D3), after every readiness check has passed.
# In auto mode a ticket waits for a person only for an open [needs-human]
# question, never for its complexity class. In order:
#   1. Count the open questions. An unreadable count needs a person for a
#      complex ticket and reads as 0 for a simple one.
#   2. A person's approval at Ready, bound to the plan as it stands, passes
#      (also over open questions: gate-reconcile decides on them).
#   3. A person is needed (step 1, or a class that is neither simple nor
#      complex) and there is no such approval: hold. A person's approval
#      whose plan changed holds as PLAN_CHANGED_SINCE_APPROVAL.
#   4. No person is needed. A policy approval already at Ready passes as it
#      is. Otherwise the gate writes one (flow.sh human-approve --provenance
#      policy), also over a person's approval of an older plan, which does
#      not count, and reads the manifest again. It writes only from a
#      stage at or before the approval point (_gate_policy_write_stage_ok);
#      a ticket already at Review, UAT or Done is never moved back to Ready
#      by this gate. Not approved by policy at
#      Ready after that: hold `default-fallback` with one
#      META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED line. A write that
#      did not take is never a pass.
#   5. GATE|gate|done|auto-approved (<class> + auto, <human|policy>,
#      open_human=<n>) and one gate-released with the provenance the manifest
#      records, keyed on the approval (_gate_release_idem_key).
# Returns 0 pass, 1 hold.
_gate_entry_auto() {
  local complexity="$1" td="${2:-.}"
  local open_human need human_verdict

  # 1. Open questions first. Each demoted [agent-assumed] item gets its
  # own META|assumption|warn line, so a person sees why the ticket held.
  open_human=$(_GATE_LOG_DEMOTED=1 _gate_open_human_for_need "$complexity" "auto" "$td")
  need=$(_gate_approval_need "$complexity" "auto" "$open_human")

  # 2. A person's approval, bound to the current plan.
  human_verdict=$(_gate_manifest_approved "$TICKET_ID" "Ready" human)
  if [ "$human_verdict" = "pass" ]; then
    _gate_record_assumptions "$td"
    _plog "$LOG_FILE" "GATE" "gate" "done" "auto-approved ($complexity + auto, human, open_human=$open_human)"
    hb_gate "entry-gate" "ok" "auto-approved on a person's approval" "{\"complexity\":\"$complexity\",\"autonomy\":\"auto\",\"provenance\":\"human\",\"open_human\":\"$open_human\"}"
    _gate_emit_released "human" approval
    _write_gate_verdict PASS
    return 0
  fi

  # 3. A person is needed and has not approved this plan.
  if [ "$need" = "human" ]; then
    if [ "$human_verdict" = "hold-missing-manifest" ]; then
      _plog "$LOG_FILE" "META" "manifest" "warn" "MANIFEST_MISSING — no local manifest for $TICKET_ID at approval check auto"
    fi
    if [ "$human_verdict" = "hold-plan" ]; then
      _gate_plan_hold
      return 1
    fi
    if [ "$open_human" = "0" ]; then
      # No open question, yet a person is needed: the class is neither
      # simple nor complex. Never approved by policy.
      _plog "$LOG_FILE" "GATE" "gate" "fail" "held: default"
      hb_gate "entry-gate" "fail" "held: default fallback" "{}"
      _gate_emit_held "default-fallback"
      return 1
    fi
    _plog "$LOG_FILE" "GATE" "gate" "fail" "held: open [needs-human] question(s) ($open_human) in notes.md ## Open Questions — answer them, then run in your own terminal, from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $TICKET_ID"
    hb_gate "entry-gate" "fail" "held: open needs-human questions" "{\"open\":\"$open_human\"}"
    _gate_emit_held "open-human-questions"
    return 1
  fi

  # 4. Policy approval. One approval is one fact (GitHub #767): a policy
  # approval already at Ready is not written again. A person's approval of
  # an older plan (hold-plan) does not count and is replaced.
  local prov="" cause="" flow_rc=0 after
  if [ "$human_verdict" != "hold-plan" ] &&
    [ "$(_gate_manifest_approved "$TICKET_ID" "Ready")" = "pass" ]; then
    prov=$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null) || prov=""
  fi
  if [ "$prov" != "policy" ]; then
    prov=""
    # Stage guard: flow.sh only warns on a `from` mismatch, so
    # `human-approve` on a ticket at Review, UAT or Done would move it back
    # to Ready. The gate writes only from a stage where an approval means
    # something (_gate_policy_write_stage_ok); from any other stage it
    # writes nothing and holds through the fail-closed path below.
    if ! cause=$(_gate_policy_write_stage_ok); then
      :
    elif [ -n "$FLOW_SH" ] && [ -f "$FLOW_SH" ]; then
      bash "$FLOW_SH" "$TICKET_ID" "human-approve" --provenance policy || flow_rc=$?
    else
      cause="flow.sh not found"
    fi
    after=$(_gate_manifest_approved "$TICKET_ID" "Ready")
    if [ "$after" = "pass" ]; then
      prov=$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null) || prov=""
    fi
    if [ "$prov" != "policy" ]; then
      if [ -n "$cause" ]; then
        :
      elif [ -z "${REPOS_ROOT:-}" ]; then
        cause="REPOS_ROOT not set, the manifest cannot be read"
      elif [ "$after" = "hold-missing-manifest" ]; then
        cause="no local manifest for $TICKET_ID"
      elif [ "$flow_rc" -ne 0 ]; then
        cause="flow.sh human-approve exit $flow_rc"
      else
        cause="the manifest does not record a policy approval at stage Ready after flow.sh human-approve"
      fi
      _plog "$LOG_FILE" "META" "gate-warn" "warn" "POLICY_APPROVAL_NOT_RECORDED — $cause"
      _plog "$LOG_FILE" "GATE" "gate" "fail" "held: default"
      hb_gate "entry-gate" "fail" "held: default fallback" "{\"cause\":\"policy approval not recorded\"}"
      _gate_emit_held "default-fallback"
      return 1
    fi
  fi

  # 5. Done. The valid assumptions this pass lets through are recorded
  # first (D5, D6), before IMPLEMENT can start.
  _gate_record_assumptions "$td"
  _plog "$LOG_FILE" "GATE" "gate" "done" "auto-approved ($complexity + auto, policy, open_human=$open_human)"
  hb_gate "entry-gate" "ok" "auto-approved" "{\"complexity\":\"$complexity\",\"autonomy\":\"auto\",\"provenance\":\"policy\",\"open_human\":\"$open_human\"}"
  _gate_emit_released "policy" approval
  _write_gate_verdict PASS
  return 0
}

# ── Mode: reapprove ────────────────────────────────────────────────────────────

_gate_reapprove() {
  # tracker-approval-by-script: the manifest is the sole approval decision
  # read here too — no tracker fetch, so the LINEAR_FETCH_FAILED distinction
  # this comment used to describe (issue #362) no longer applies: there is
  # no fetch left to fail. APPROVAL_REVOKED (D6) keeps its name and
  # gate-stop semantics, now meaning "the manifest records no approval at
  # reapprove time" — reachable only via re-claim or reject.sh.
  _gate_refused_stop "reapprove-gate" || return $?
  if _gate_managed; then
    _gate_managed_end reapprove
    return $?
  fi
  local _reapprove_verdict
  _reapprove_verdict=$(_gate_manifest_approved "$TICKET_ID" "Ready")
  if [ "$_reapprove_verdict" = "hold-missing-manifest" ]; then
    _plog "$LOG_FILE" "META" "manifest" "warn" "MANIFEST_MISSING — no local manifest for $TICKET_ID at reapprove gate"
  fi

  # Count prior verification failures in the plan artifact (informational only)
  local artifact_path verify_count
  artifact_path=$(_get_artifact_path)
  if [ -n "$artifact_path" ] && wz_view "$artifact_path" && [ -f "$artifact_path" ]; then
    verify_count=$(grep -c '^## Verification #' "$_WZ_PATH" 2>/dev/null || true)
    verify_count=${verify_count:-0}
    if [ "$verify_count" -gt 0 ] 2>/dev/null; then
      _plog "$LOG_FILE" "GATE" "reapprove" "info" "plan has $verify_count prior verification failure(s)"
    fi
  fi

  if [ "$_reapprove_verdict" = "pass" ]; then
    # GitHub #820: the approval this gate reads is usually ticket-pr-iterate's
    # own (`pr-iterate --provenance policy`), written after it amended the
    # plan. The entry gate's rule decides whether that is enough: a ticket
    # that needs a person (_gate_approval_need: complex, manual mode or an
    # open [needs-human] question) is held until a person runs approve.sh on
    # the amended plan. The release carries the provenance the manifest
    # records, never an assumed `human`.
    # auto-mode-no-complexity-hold D4: in auto mode a complex ticket's
    # policy re-approval stands when it has no open question, so an
    # unreadable count there needs a person (_gate_open_human_for_need).
    local _ra_td="" _ra_open=0 _ra_need _ra_prov _ra_cx _ra_au
    if command -v resolve_ticket_dir &>/dev/null; then
      _ra_td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || true)
    fi
    _ra_cx=$(_get_complexity)
    _ra_au=$(_get_autonomy)
    # In auto mode an [agent-assumed] item first written after IMPLEMENT
    # (no assumption-recorded event: `late`) is demoted and holds here.
    _ra_open=$(_GATE_LOG_DEMOTED=1 _gate_open_human_for_need "$_ra_cx" "$_ra_au" "${_ra_td:-.}")
    _ra_need=$(_gate_approval_need "$_ra_cx" "$_ra_au" "$_ra_open")
    if [ "$_ra_need" = "human" ]; then
      _reapprove_verdict=$(_gate_manifest_approved "$TICKET_ID" "Ready" human)
      if [ "$_reapprove_verdict" = "hold-plan" ]; then
        _gate_plan_hold reapprove
        return 1
      fi
      if [ "$_reapprove_verdict" != "pass" ]; then
        _plog "$LOG_FILE" "GATE" "reapprove" "fail" "held: the amended plan needs a person's approval; a policy approval (ticket-pr-iterate's) does not count. A person runs, in their own terminal from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $TICKET_ID"
        hb_gate "reapprove-gate" "fail" "held: needs a person's approval" "{\"prior_failures\":\"${verify_count:-0}\"}" || true
        _gate_emit_held "reapprove-needs-human"
        return 1
      fi
    fi
    _ra_prov=$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null) || _ra_prov=""
    [ "$_ra_prov" = "human" ] || _ra_prov="policy"
    # Auto mode, no person needed (auto-mode-no-complexity-hold): the policy
    # rule passes this ticket whatever the manifest's approval is, so a
    # person's approval of an older plan, or one with no plan record, does
    # not hold it. It does not count as a person's release either: the gate
    # replaces it with a policy approval, as the entry gate does, and the
    # release says `policy`. When that write does not take (the manifest,
    # read again, does not record a policy approval at Ready), the gate
    # fails closed like the entry gate: one META|gate-warn line, then the
    # hold semi-auto writes for the same manifest (PLAN_CHANGED_SINCE_APPROVAL,
    # reason `reapprove-plan-changed`), no done line and no release. A write
    # that did not take is never a pass. The next run of this gate tries the
    # write again. semi-auto and manual never reach this block.
    # Control facts (slice 4b): unreleased questions hold here too, also
    # over a person's approval, and before the auto-mode policy rewrite below
    # (a hold never rewrites a person's approval). Nothing with no facts.
    local _ra_unrel=""
    if _ra_unrel=$(_gate_cf_unreleased); then
      _gate_cf_unreleased_hold reapprove "$_ra_unrel"
      return 1
    fi
    if [ "$_ra_need" = "policy" ] && [ "$_ra_au" = "auto" ] && [ "$_ra_prov" = "human" ] &&
      [ "$(_gate_manifest_approved "$TICKET_ID" "Ready" human)" != "pass" ]; then
      local _ra_cause="" _ra_flow_rc=0
      if [ -n "$FLOW_SH" ] && [ -f "$FLOW_SH" ]; then
        bash "$FLOW_SH" "$TICKET_ID" "human-approve" --provenance policy || _ra_flow_rc=$?
      else
        _ra_cause="flow.sh not found"
      fi
      _ra_prov=""
      if [ "$(_gate_manifest_approved "$TICKET_ID" "Ready")" = "pass" ]; then
        _ra_prov=$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null) || _ra_prov=""
      fi
      if [ "$_ra_prov" != "policy" ]; then
        if [ -n "$_ra_cause" ]; then
          :
        elif [ "$_ra_flow_rc" -ne 0 ]; then
          _ra_cause="flow.sh human-approve exit $_ra_flow_rc"
        else
          _ra_cause="the manifest does not record a policy approval at stage Ready after flow.sh human-approve"
        fi
        _plog "$LOG_FILE" "META" "gate-warn" "warn" "POLICY_APPROVAL_NOT_RECORDED — $_ra_cause (reapprove gate)"
        _gate_plan_hold reapprove
        return 1
      fi
    fi
    _plog "$LOG_FILE" "GATE" "reapprove" "done" ""
    hb_gate "reapprove-gate" "ok" "re-approval confirmed" "{\"prior_failures\":\"${verify_count:-0}\"}" || true
    _gate_emit_released "$_ra_prov"
    _write_gate_verdict PASS
    return 0
  fi

  local reason="manifest records no approval"
  [ "$_reapprove_verdict" = "hold-missing-manifest" ] && reason="no local manifest"

  _plog "$LOG_FILE" "META" "gate-stop" "fail" "APPROVAL_REVOKED"
  hb_gate "reapprove-gate" "fail" "APPROVAL_REVOKED" "{\"reason\":\"$reason\"}"
  _write_gate_verdict BLOCK
  return 2
}

# ── Mode: implement ────────────────────────────────────────────────────────────
# ticket-implement Step 1's approval guard. The entry gate's own rule
# (_gate_approval_need + _gate_manifest_approved), read again where the
# work starts, so an approval the entry gate would hold is refused here
# too when /ticket-implement is invoked without the router. Read-only: no
# log line, no heartbeat, no event, no flow.sh call. One exception:
# plan_binding_check notes bytes appended to an approved plan as one
# META|plan-binding|info line (once per distinct message). A person's
# approval whose plan changed is refused with REASON=PLAN_CHANGED_SINCE_APPROVAL
# — ….
#
# No exception for a rework pass (GitHub #820): ticket-pr-iterate's policy
# re-approval of a ticket that needs a person is refused here exactly as
# the reapprove gate holds it, so the person approves the amended plan.
#
# Prints IMPLEMENT_AUTH=approved (exit 0) or IMPLEMENT_AUTH=none with a
# REASON= line (exit 1). LOG-FILE `-`: TAP_LOG from the
# environment, else the ticket's env file; no log reads as manual mode.
_gate_implement() {
  local complexity autonomy open_human=0 td="" need verdict refused_file
  # Managed: control places a copy of the approved plan before the worker that
  # implements, and only then. Nothing else says that the work may start.
  if _gate_managed; then
    _gate_cf_init
    if declare -f control_plan_copy >/dev/null 2>&1 && control_plan_copy "$TICKET_ID" >/dev/null; then
      echo "IMPLEMENT_AUTH=approved"
      return 0
    fi
    echo "IMPLEMENT_AUTH=none"
    echo "REASON=PLAN_COPY_MISSING — fleetd placed no copy of an approved plan for this worker. Only a step that fleetd started may implement; a person decides in the dashboard: open $TICKET_ID there, then Decisions."
    return 1
  fi
  if refused_file=$(_gate_refused_file); then
    echo "IMPLEMENT_AUTH=none"
    echo "REASON=$(_gate_refused_text "$refused_file")"
    return 1
  fi
  complexity=$(_get_complexity)
  autonomy=$(_get_autonomy)
  if command -v resolve_ticket_dir &>/dev/null; then
    td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || true)
  fi
  # auto-mode-no-complexity-hold D4: a complex ticket in auto mode with an
  # unreadable count needs a person (_gate_open_human_for_need).
  open_human=$(_gate_open_human_for_need "$complexity" "$autonomy" "${td:-.}")
  need=$(_gate_approval_need "$complexity" "$autonomy" "$open_human")
  # When the answer is `policy` (auto mode with no open question included)
  # the plan binding is not checked: an approval of any provenance at Ready
  # passes, also a person's approval of an older plan. The plan binding
  # guards a person's approval only where a person's approval is needed.
  verdict=$(_gate_manifest_approved "$TICKET_ID" "Ready" "$need")
  # Control facts (T52, policy provenance only in this phase): a policy
  # approval counts only when fleetd recorded an approval too. One written
  # into the manifest alone is refused. A person's approval keeps today's
  # rule (the plan binding).
  local cf_refused=0 cf_prov="" cf_unrel=""
  _gate_cf_init
  # Slice 4b (design D3): open [needs-human] questions fleetd has not seen a
  # person release refuse the work, whatever approval the manifest holds.
  if cf_unrel=$(_gate_cf_unreleased); then
    echo "IMPLEMENT_AUTH=none"
    echo "REASON=CONTROL_QUESTIONS_UNRELEASED — $(_gate_cf_unreleased_text "$cf_unrel")"
    return 1
  fi
  if [ "$verdict" = "pass" ] && [ "$need" = "policy" ] && [ "$_GC_FACTS_OK" = 1 ]; then
    cf_prov=$(get_ticket_manifest_field "$TICKET_ID" approval_provenance 2>/dev/null) || cf_prov=""
    if [ "$cf_prov" != "human" ]; then
      case "${CONTROL_APPROVAL:-}" in
      policy | human | human-observed) ;;
      *) cf_refused=1 ;;
      esac
    fi
    # Task 4.4b: fleetd's policy approval is for one version of the plan
    # (CONTROL_APPROVAL_CONTENT_ID, plan-v1). A plan that is another version
    # now is refused, and so is one whose version cannot be told: no id
    # recorded, or no id computed now (fail closed; with the flag on
    # fleet-controller is installed, so the helper is there). A person's
    # approval (human, human-observed) is not compared here: the bash plan
    # binding covers it.
    if [ "$cf_refused" = 0 ] && [ "${CONTROL_APPROVAL:-}" = "policy" ]; then
      local cf_now=""
      if [ -z "${CONTROL_APPROVAL_CONTENT_ID:-}" ] || ! cf_now=$(_gate_cf_plan_id "$td"); then
        cf_refused=3
      elif [ "$cf_now" != "$CONTROL_APPROVAL_CONTENT_ID" ]; then
        cf_refused=2
      fi
    fi
  fi
  if [ "$verdict" = "pass" ] && [ "$cf_refused" = 0 ]; then
    echo "IMPLEMENT_AUTH=approved"
    return 0
  fi
  if [ "$cf_refused" = 1 ]; then
    echo "IMPLEMENT_AUTH=none"
    echo "REASON=CONTROL_APPROVAL_MISSING — the manifest records a policy approval at Ready that fleetd did not record (control facts: approval ${CONTROL_APPROVAL:-none}). The entry gate must pass under fleetd again; re-dispatch the ticket."
    return 1
  fi
  if [ "$cf_refused" = 3 ]; then
    echo "IMPLEMENT_AUTH=none"
    echo "REASON=CONTROL_APPROVAL_STALE — fleetd's policy approval names no plan version, or the plan's version on disk could not be computed (control facts: plan ${CONTROL_APPROVAL_CONTENT_ID:-none}). The entry gate must pass under fleetd again for this plan; re-dispatch the ticket."
    return 1
  fi
  if [ "$cf_refused" = 2 ]; then
    echo "IMPLEMENT_AUTH=none"
    echo "REASON=CONTROL_APPROVAL_STALE — fleetd's policy approval is for another version of the plan than the one on disk now (control facts: plan ${CONTROL_APPROVAL_CONTENT_ID:0:19}, on disk ${cf_now:0:19}). The entry gate must pass under fleetd again for this plan; re-dispatch the ticket."
    return 1
  fi
  echo "IMPLEMENT_AUTH=none"
  if [ "$verdict" = "hold-plan" ]; then
    if declare -f plan_binding_check >/dev/null 2>&1; then
      plan_binding_check "$TICKET_ID" --log-file "$LOG_FILE" >/dev/null 2>&1 || true
      echo "REASON=$(plan_binding_hold_message "$TICKET_ID")"
    else
      echo "REASON=PLAN_CHANGED_SINCE_APPROVAL — lib/plan-binding.sh not found; reinstall the plugin, then a person runs, in their own terminal from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $TICKET_ID"
    fi
  elif [ "$verdict" = "hold-missing-manifest" ]; then
    echo "REASON=no local manifest for $TICKET_ID"
  elif [ "$need" = "human" ]; then
    echo "REASON=needs a person's approval at stage Ready (complexity=${complexity:-unreadable}, autonomy=$autonomy, open needs-human questions=$open_human); a policy approval does not count. A person runs, in their own terminal from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh $TICKET_ID"
  else
    echo "REASON=the manifest records no approval at stage Ready"
  fi
  return 1
}

# ── Dispatch (only when executed directly, not when sourced for testing) ──────

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  TICKET_ID="${1:-}"
  LOG_FILE="${2:-}"
  HB_LOG_FILE="${3:-}"
  MODE=""

  shift 3 2>/dev/null || true
  while [ $# -gt 0 ]; do
    case "$1" in
    --mode)
      MODE="$2"
      shift 2
      ;;
    *) usage ;;
    esac
  done

  [ -z "$TICKET_ID" ] && usage
  [ -z "$LOG_FILE" ] && usage
  [ -z "$MODE" ] && usage
  [[ "$MODE" =~ ^(entry|reapprove|planned|implement)$ ]] || {
    echo "Invalid mode: $MODE (expected entry, reapprove, planned or implement)" >&2
    exit 1
  }

  # Read fleetd's facts once, in this shell (nothing when the name is unset).
  _gate_cf_init

  if [ "$MODE" = "implement" ]; then
    case "$LOG_FILE" in - | "{"*"}") LOG_FILE="${TAP_LOG:-}" ;; esac
    # The ticket env file is read as text, never sourced (control-trust-
    # audit): only its TAP_LOG / LOG_FILE lines are taken. No reader, no
    # file or an untrusted file: no log, which reads as manual below.
    if [ -z "$LOG_FILE" ] && [ -f "$SCRIPT_DIR/ticket-tmp.sh" ]; then
      LOG_FILE=$(
        unset LOG_FILE TAP_LOG
        # shellcheck source=ticket-tmp.sh
        source "$SCRIPT_DIR/ticket-tmp.sh" >/dev/null 2>&1 || exit 0
        declare -f ticket_env_read >/dev/null 2>&1 || exit 0
        _gc_env=$(ticket_tmp_path "$TICKET_ID" env.sh 2>/dev/null) || exit 0
        if [ -e "$_gc_env" ] || [ -L "$_gc_env" ]; then
          ticket_tmp_trusted "$_gc_env" || exit 0
          ticket_env_read "$_gc_env" TAP_LOG LOG_FILE || exit 0
          unset TICKET_ENV_SEEN
        fi
        printf '%s' "${TAP_LOG:-${LOG_FILE:-}}"
      ) || LOG_FILE=""
    fi
    _gate_implement
    exit $?
  fi

  # A log control is refused (two-user deployment) has no gate: nothing can be
  # read from it or written to it. `implement` above reads such a log as
  # manual, so it asks for a person's approval.
  wz_view "$LOG_FILE" || {
    echo "gate-check: the pipeline log was refused: $LOG_FILE" >&2
    exit 2
  }

  hb_init

  case "$MODE" in
  entry) _gate_entry ;;
  reapprove) _gate_reapprove ;;
  planned) _gate_planned ;;
  *) usage ;;
  esac
fi
