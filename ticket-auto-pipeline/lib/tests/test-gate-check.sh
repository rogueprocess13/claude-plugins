#!/usr/bin/env bash
# test-gate-check.sh — unit tests for lib/gate-check.sh
# Usage: bash test-gate-check.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

# These tests write approvals the way a person's approval is recorded
# (provenance human), in-process. The writer refuses that in an agent or
# fleetd-worker session, so the suite drops those variables: the environment
# of a person, the same seam test-regression-risk.sh uses.
unset CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION
# fleetd's facts directory (control-recorded-facts): a value left in the
# shell that runs the suite would tighten every gate below. The `test_cf_*`
# cases set it themselves.
unset FLEET_CONTROL_FACTS_DIR

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# ── Mock framework ──────────────────────────────────────────────────────────────

_ws=""       # workspace dir
_tid=""      # ticket ID
_flow_log="" # tracks flow.sh calls
_fake_issue='{"id":"CRE-47","identifier":"CRE-47","title":"Test","labels":{"nodes":[]}}'
_fake_complexity="simple"

_setup() {
  _ws=$(mktemp -d)
  _tid="CRE-47"
  _flow_log="${_ws}/flow-calls.log"
  touch "$_flow_log"
  _fake_issue='{"id":"CRE-47","identifier":"CRE-47","title":"Test","labels":{"nodes":[]}}'
  _fake_complexity="simple"
  _fake_manifest_exists_override=""

  LOG_FILE="${_ws}/${_tid}-pipeline.log"
  HB_LOG_FILE="${_ws}/${_tid}-heartbeat.log"
  TICKET_ID="$_tid"

  # A scratch tickets root, empty until a test or the mock flow.sh writes a
  # manifest in it (auto-mode-no-complexity-hold: in auto mode the gate reads
  # the manifest back after its policy approval, so a run with no root holds).
  # A test with its own root passes `REPOS_ROOT=... _gate_entry` as before.
  export REPOS_ROOT="${_ws}/repos-root"
  mkdir -p "$REPOS_ROOT"

  # Reset mocked functions after sourcing
  _install_mocks
}

_teardown() {
  rm -rf "$_ws" 2>/dev/null || true
}

# ── Scaffold pipeline log ──────────────────────────────────────────────────────

_plog_raw() {
  local phase="$1" step="$2" status="$3" msg="$4"
  local iso="${5:-2026-06-05T10:00:00Z}"
  echo "${iso}|${phase}|${step}|${status}|${msg}" >>"$LOG_FILE"
}

# ── Mock overrides (installed AFTER sourcing gate-check.sh) ─────────────────────

_install_mocks() {
  # Override get_issue to return configured fake response
  get_issue() { echo "$_fake_issue"; }

  # Override get_complexity to return configured fake value
  get_complexity() { echo "$_fake_complexity"; }

  # Override flow.sh resolution — never find real flow.sh
  _resolve_flow_sh() { echo "${_ws}/mock-flow.sh"; }
  FLOW_SH="${_ws}/mock-flow.sh"

  # Create a stub flow.sh that records calls. For `human-approve
  # --provenance policy` it also does what the real flow.sh does to the
  # manifest: creates it when the ticket has none (ensure_ticket_manifest),
  # records the policy approval (set_ticket_approval, which drops
  # approved_plan), moves the stage to Ready and advances `rev`.
  # MOCK_FLOW_NO_WRITE=1: the call is recorded and nothing is written (a
  # flow.sh whose write did not take); MOCK_FLOW_RC is then its exit code.
  cat >"${_ws}/mock-flow.sh" <<FLOWEOF
#!/usr/bin/env bash
echo "flow-sh-called|\$*" >> "${_ws}/flow-calls.log"
[ "\${MOCK_FLOW_NO_WRITE:-}" != "1" ] || exit "\${MOCK_FLOW_RC:-0}"
if [ "\${2:-}" = "human-approve" ] && [[ "\$*" == *"--provenance policy"* ]] && [ -n "\${REPOS_ROOT:-}" ]; then
  source "${LIB_DIR}/manifest-write.sh"
  ensure_ticket_manifest "\$1" >/dev/null 2>&1 || exit 0
  set_ticket_approval "\$1" true policy >/dev/null 2>&1 || exit 0
  set_ticket_stage "\$1" Ready >/dev/null 2>&1 || exit 0
  _mp=\$(get_ticket_manifest_path "\$1") || exit 0
  jq '.rev = ((.rev // 0) + 1)' "\$_mp" >"\$_mp.tmp" && mv "\$_mp.tmp" "\$_mp"
fi
exit 0
FLOWEOF
  chmod +x "${_ws}/mock-flow.sh"

  # Override resolve_ticket_dir
  resolve_ticket_dir() { echo "${_ws}/${1}--test"; }
  # The ticket's change dir, where plan-binding.sh looks for an openspec plan.
  resolve_change_dir() {
    local d
    d="${_ws}/openspec/changes/$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')-test/"
    [ -d "$d" ] || return 12
    echo "$d"
  }

  # Override emit_event to record calls instead of writing real outbox
  # files (tracker-inbound-approval) — gate-check.sh sources the real
  # events.sh, so without this override _gate_emit_held/_gate_emit_released
  # would attempt genuine outbox writes under FLEET_PIPELINE_LOG_DIR.
  # Mirrors the real `--idem KEY`: a key already seen is a no-op. The key is
  # logged as a trailing `|idem=KEY` field.
  emit_event() {
    local _idem=""
    echo "$*" >>"${_ws}/emit-attempts.log" # every call, before the --idem check
    if [ "${1:-}" = "--idem" ]; then
      _idem="$2"
      shift 2
      if grep -qxF "$_idem" "${_ws}/emit-idem.log" 2>/dev/null; then
        return 0
      fi
      echo "$_idem" >>"${_ws}/emit-idem.log"
    fi
    echo "emit_event|$1|$2|$3${_idem:+|idem=$_idem}" >>"${_ws}/emit-calls.log"
    # The record also goes to the outbox the gate reads (open hold, release
    # key), as the real emit_event writes it, so a release closes its hold.
    local _seq
    _seq=$(($(wc -l <"${_ws}/outbox.jsonl" 2>/dev/null || echo 0) + 1))
    jq -nc --argjson s "$_seq" --arg t "$1" --arg e "$2" --argjson d "$3" --arg i "$_idem" \
      '{seq: $s, tid: $t, ts: "2026-06-05T10:00:00Z", event: $e, data: $d, idem: (if $i == "" then null else $i end)}' \
      >>"${_ws}/outbox.jsonl" 2>/dev/null || true
  }
  # The outbox the gate reads. A test that needs a hold from an earlier run
  # seeds it (_seed_entry_hold).
  _events_outbox_file() { echo "${_ws}/outbox.jsonl"; }
}

# _seed_entry_hold [reason] [seq] — an entry-gate `gate-held` record in the
# ticket's outbox, as an earlier run of the gate wrote it (GitHub #947: the
# policy and reapprove passes release only an open hold).
_seed_entry_hold() {
  jq -nc --arg r "${1:-complex-ticket}" --argjson s "${2:-1}" --arg t "$_tid" \
    '{seq: $s, tid: $t, ts: "2026-06-05T09:00:00Z", event: "gate-held", data: {reason: $r}}' \
    >>"${_ws}/outbox.jsonl"
}

# Scaffold default context.md and notes.md so checks 2.5a (ZERO_AC) and
# 2.5b (BUG_NO_REPRO) get sane defaults. Specific tests override these
# via _scaffold_context_md / _scaffold_critique after calling this helper.
_scaffold_default_ticket_files() {
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true

  # Default context.md: 2 ACs, feature label, has repro steps
  cat >"${td}/context.md" <<'CTXEOF'
# Test Ticket

**Labels:** feature

## Description
1. Test acceptance criterion 1
2. Test acceptance criterion 2

## Steps to Reproduce
1. Go to /handover/
2. Click Send button
3. See error message
CTXEOF

  # Default notes.md: complexity only, no critique section
  cat >"${td}/notes.md" <<'NOTESEOF'
## Complexity
**Score:** simple
NOTESEOF
}

# Scaffold exec-done pipeline log with configurable params
_scaffold_exec_done() {
  local complexity="${1:-simple}"
  local autonomy="${2:-auto}"
  local artifact_type="${3:-simple-fix}"
  local artifact_path="${4:-${_ws}/simple-fix.md}"

  _fake_complexity="$complexity"

  # Schema header
  _plog_raw "META" "schema" "info" "1"
  # Title
  _plog_raw "META" "title" "info" "ID:${_tid} -- Test Ticket"
  # Autonomy
  _plog_raw "META" "autonomy" "info" "${autonomy}"
  # Appraise done
  _plog_raw "APPRAISE" "appraise" "done" "complexity=${complexity}"
  # Artifact path
  if [ -n "$artifact_path" ]; then
    _plog_raw "META" "artifact" "info" "plan:${artifact_path}"
  fi
  # Exec done with artifact type (canonical EXEC|create-artifact|done| token)
  _plog_raw "EXEC" "create-artifact" "done" "${artifact_type}"

  # Create artifact file if path is set and not "none"
  if [ -n "$artifact_path" ] && [ "$artifact_path" != "none" ]; then
    mkdir -p "$(dirname "$artifact_path")" 2>/dev/null || true
    touch "$artifact_path" 2>/dev/null || true
  fi

  # Default ticket files for structural gate checks (2.5a, 2.5b)
  _scaffold_default_ticket_files
}

# Like _scaffold_exec_done but omits META|artifact|info|plan: and writes
# EXEC|create-artifact|done| instead of EXEC|exec|done| — matching the actual
# ticket-appraise-exec log format. Exercises the fallback path in _get_artifact_path.
_scaffold_no_meta_artifact() {
  local complexity="${1:-simple}"
  local autonomy="${2:-auto}"
  local artifact_type="${3:-simple-fix}"

  _fake_complexity="$complexity"

  _plog_raw "META" "schema" "info" "1"
  _plog_raw "META" "title" "info" "ID:${_tid} -- Test Ticket"
  _plog_raw "META" "autonomy" "info" "${autonomy}"
  _plog_raw "APPRAISE" "appraise" "done" "complexity=${complexity}"
  # No META|artifact|info|plan: — forces fallback to EXEC|create-artifact|done|
  _plog_raw "EXEC" "create-artifact" "done" "${artifact_type}"

  # Default ticket files for structural gate checks (2.5a, 2.5b)
  _scaffold_default_ticket_files
}

# ── Source gate-check.sh (its main is guarded, functions load into this shell) ──

# Ensure gate-check.sh sources its dependencies from the local dev lib,
# not from ~/.claude/skills/lib (which may lack newer functions).
export CLAUDE_SKILLS_LIB="$LIB_DIR"

source "$LIB_DIR/gate-check.sh"
source "$LIB_DIR/manifest-write.sh"

# _bind_plan <repos_root> — what approve.sh records with a person's approval:
# the plan as it stands now (lib/plan-binding.sh), so the human approval a
# fixture writes is bound to the fixture's plan artifact.
_bind_plan() {
  REPOS_ROOT="$1" set_ticket_approved_plan "$_tid" \
    "$(REPOS_ROOT="$1" plan_binding_compute "$_tid" --log-file "$LOG_FILE")" >/dev/null
}

# Captured once, before any test-local override — used by the "stale
# manifest" guard tests below to force Check 2.7's planned-ticket branch
# onto its live-label path (no "planned" label in _fake_issue) while
# get_ticket_manifest_field/set_ticket_approval still read/write the real
# manifest file underneath. Check 2.7 (gate-check.sh:619,642) now calls
# ticket_is_planned (Section 5 discriminator fix), not the bare
# ticket_manifest_exists — both are overridden here, keyed off the same
# flag, so this override stays scoped to exactly the behavior those tests
# need to bypass.
eval "$(declare -f ticket_manifest_exists | sed '1s/^ticket_manifest_exists ()/_real_ticket_manifest_exists()/')"
eval "$(declare -f ticket_is_planned | sed '1s/^ticket_is_planned ()/_real_ticket_is_planned()/')"
_fake_manifest_exists_override=""
ticket_manifest_exists() {
  [ "$_fake_manifest_exists_override" = "false" ] && return 1
  _real_ticket_manifest_exists "$@"
}
ticket_is_planned() {
  [ "$_fake_manifest_exists_override" = "false" ] && return 1
  _real_ticket_is_planned "$@"
}

# ═══════════════════════════════════════════════════════════════════════════════
# Entry mode tests (core: 12, Check 2.5: 5, Check 2.5a: 2, Check 2.5b: 3,
# Check 2.6: 7, Cross-val: 4, Tightened regex: 2)
# ═══════════════════════════════════════════════════════════════════════════════

# 1. Artifact file missing → gate-stop EXEC_NO_ARTIFACT (exit 2)
test_entry_artifact_missing_gate_stop() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/nonexistent.md"
  # Remove the scaffolded file (scaffolding creates it)
  rm -f "${_ws}/nonexistent.md" 2>/dev/null || true

  _gate_entry
  local rc=$?

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2, got $rc"
    return 1
  }
}

# 2. Complexity mismatch (complex complexity + simple-fix artifact) → gate-stop
test_entry_complexity_artifact_mismatch() {
  _setup
  _scaffold_exec_done "complex" "auto" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'COMPLEXITY_ARTIFACT_MISMATCH' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2, got $rc"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected COMPLEXITY_ARTIFACT_MISMATCH gate-stop in log"
    return 1
  }
}

# 3. Simple + auto mode → calls flow.sh human-approve (exit 0)
test_entry_simple_auto_calls_flow_human_approve() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local flow_calls
  flow_calls=$(cat "$_flow_log" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
  grep -q "human-approve" <<<"$flow_calls" || {
    echo "flow.sh human-approve not called"
    return 1
  }
}

# 4. Simple + semi-auto mode → calls flow.sh human-approve (exit 0)
test_entry_simple_semi_auto_calls_flow_human_approve() {
  _setup
  _scaffold_exec_done "simple" "semi-auto" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local flow_calls
  flow_calls=$(cat "$_flow_log" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
  grep -q "human-approve" <<<"$flow_calls" || {
    echo "flow.sh human-approve not called"
    return 1
  }
}

# 5. Simple + manual → held (exit 1)
test_entry_simple_manual_held() {
  _setup
  _scaffold_exec_done "simple" "manual" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1, got $rc"
    return 1
  }
}

# 6. Complex → held in semi-auto and manual mode (exit 1). Re-scoped from
# `auto` by auto-mode-no-complexity-hold; the auto twin is
# test_auto_complex_no_question_policy_approves.
test_entry_complex_held() {
  local au rc
  for au in semi-auto manual; do
    _setup
    _scaffold_exec_done "complex" "$au" "openspec" "${_ws}/openspec-change.md"

    rc=0
    _gate_entry || rc=$?

    _teardown
    [ "$rc" -eq 1 ] || {
      echo "$au: expected exit 1, got $rc"
      return 1
    }
  done
}

# 6b. New auth logic plus one more axis is held in semi-auto mode (re-scoped
# from `auto` by auto-mode-no-complexity-hold; the auto twin follows). The score is the
# real complexity-score.sh output read by the real get_complexity, not a fake
# value: `reversibility:auth-new` weighs 2 (issue #826), `cross-layer` 2, so
# together they pass the threshold of 3.
test_entry_auth_new_with_second_axis_held_in_semi_auto() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec-change.md"
  local td="${_ws}/${_tid}--test" rc=0
  bash "$LIB_DIR/complexity-score.sh" write "$td" --axes "cross-layer,reversibility:auth-new" --reason "First sign-in module, UI and API." >/dev/null || rc=$?
  _fake_complexity=$(bash -c 'source "$1/notes-parse.sh"; get_complexity "$2"' _ "$LIB_DIR" "$td")
  [ "$rc" -eq 0 ] && [ "$_fake_complexity" = "complex" ] || {
    echo "expected auth-new plus cross-layer to score complex, got '$_fake_complexity' (rc=$rc)"
    _teardown
    return 1
  }

  rc=0
  _gate_entry || rc=$?
  local held approved
  held=$(grep -c '|GATE|gate|fail|held: complex ticket' "$LOG_FILE" 2>/dev/null || true)
  approved=$(grep -c '|GATE|gate|done|auto-approved' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 1 ] && [ "${held:-0}" -eq 1 ] && [ "${approved:-0}" -eq 0 ] || {
    echo "expected exit 1 with one held line and no auto-approve, got rc=$rc held=$held approved=$approved"
    return 1
  }
}
# 6c. The auto twin: the same real score is complex, and auto mode approves
# it by policy instead of holding it.
test_entry_auth_new_with_second_axis_passes_in_auto() {
  _setup
  _scaffold_exec_done "complex" "auto" "openspec" "${_ws}/openspec-change.md"
  local td="${_ws}/${_tid}--test" rc=0
  bash "$LIB_DIR/complexity-score.sh" write "$td" --axes "cross-layer,reversibility:auth-new" --reason "First sign-in module, UI and API." >/dev/null || rc=$?
  _fake_complexity=$(bash -c 'source "$1/notes-parse.sh"; get_complexity "$2"' _ "$LIB_DIR" "$td")
  [ "$rc" -eq 0 ] && [ "$_fake_complexity" = "complex" ] || {
    echo "expected auth-new plus cross-layer to score complex, got '$_fake_complexity' (rc=$rc)"
    _teardown
    return 1
  }

  rc=0
  _gate_entry || rc=$?
  local held approved
  held=$(grep -c '|GATE|gate|fail|held:' "$LOG_FILE" 2>/dev/null || true)
  approved=$(grep -c '|GATE|gate|done|auto-approved (complex + auto, policy, open_human=0)$' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] && [ "${held:-0}" -eq 0 ] && [ "${approved:-0}" -eq 1 ] || {
    echo "expected exit 0 with one policy auto-approve and no held line, got rc=$rc held=$held approved=$approved"
    return 1
  }
}

# 7. Gate start event written
test_entry_gate_start_event_written() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry

  local has_start
  has_start=$(grep -c '|GATE|gate|start|' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "${has_start:-0}" -ge 1 ] || {
    echo "gate start event not found"
    return 1
  }
}

# 8. Autonomy from pipeline log (crash recovery — detects auto correctly)
test_entry_autonomy_from_log() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 for auto mode, got $rc"
    return 1
  }
}

# 9. Complexity from notes.md
test_entry_complexity_from_notes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 for simple, got $rc"
    return 1
  }
}

# 10. Artifact path from log
test_entry_artifact_path_from_log() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"

  # Artifact file exists → check passes
  [ -f "${_ws}/simple-fix.md" ] || {
    echo "artifact file not scaffolded"
    _teardown
    return 1
  }

  _gate_entry
  local rc=$?

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
}

# 10b. Artifact path fallback — only EXEC|create-artifact|done|, no META|artifact
test_entry_artifact_path_fallback_from_create_artifact() {
  _setup
  # Scaffold WITHOUT the META|artifact entry — only EXEC|create-artifact|done|
  _scaffold_no_meta_artifact "simple" "auto" "simple-fix"

  # Create the artifact file at the ticket dir path that resolve_ticket_dir returns
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  touch "$td/simple-fix.md"

  _gate_entry
  local rc=$?

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
}

# 11. Fleet-detect format: held log entry matches |GATE|gate|fail|held:
test_entry_fleet_detect_format() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec-change.md"

  _gate_entry

  local held_line
  held_line=$(grep '|GATE|gate|fail|held:' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ -n "$held_line" ] || {
    echo "no gate-held line with held: prefix"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Reapprove mode tests (4)
# ═══════════════════════════════════════════════════════════════════════════════

# 12. Manifest approved=true + stage=Ready → passes (exit 0). No live
# tracker read at all (tracker-approval-by-script) — _fake_issue is
# deliberately left at its "not approved" default to prove that.
test_reapprove_approved_and_ready_passes() {
  _setup
  _plog_raw "META" "autonomy" "info" "auto"
  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null

  REPOS_ROOT="$repos_root" _gate_reapprove
  local rc=$?

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
}

# 12b. #404 regression: a plan with zero "## Verification #" sections must not
# yield prior_failures="0\n0" (grep -c prints 0 AND exits 1). A strict
# hb_gate stub rejects newline-bearing payloads like the real hb_write's JSON
# validation does; the PASS verdict must still be written.
test_reapprove_no_verification_sections_writes_pass() {
  _setup
  _plog_raw "META" "autonomy" "info" "auto"
  local repos_root art verdicts="${_ws}/verdicts.log" payloads="${_ws}/payloads.log"
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  art="${_ws}/plan.md"
  printf '# Plan\nno verification sections\n' >"$art"
  _plog_raw "META" "artifact" "info" "plan:${art}"
  hb_gate() {
    printf '%s\n' "$4" >>"$payloads"
    case "$4" in *$'\n'*) return 1 ;; esac
    return 0
  }
  _write_gate_verdict() { echo "$1" >>"$verdicts"; }

  # _run invokes tests inside an `if`, which suppresses errexit here, so the
  # set -e abort cannot be observed directly; assert on the malformed payload
  # (the root cause) and on the verdict as well.
  local rc=0
  REPOS_ROOT="$repos_root" _gate_reapprove || rc=$?
  local got bad
  got=$(cat "$verdicts" 2>/dev/null || true)
  bad=$(($(wc -l <"$payloads") - 1))

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
  [ "${bad:-0}" = "0" ] || {
    echo "prior_failures payload spans multiple lines (grep -c || echo 0 bug)"
    return 1
  }
  [ "$got" = "PASS" ] || {
    echo "expected PASS verdict written, got '$got'"
    return 1
  }
}

# 13. Manifest exists but approved is absent → APPROVAL_REVOKED (exit 2)
test_reapprove_label_missing_gate_stop() {
  _setup
  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null

  REPOS_ROOT="$repos_root" _gate_reapprove
  local rc=$?

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2, got $rc"
    return 1
  }
}

# 14. Manifest approved=true but wrong stage → APPROVAL_REVOKED (exit 2)
test_reapprove_wrong_state_gate_stop() {
  _setup
  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "In Progress" >/dev/null

  REPOS_ROOT="$repos_root" _gate_reapprove
  local rc=$?

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2, got $rc"
    return 1
  }
}

# 15. Both approved-absent and no stage — single gate-stop entry
test_reapprove_both_wrong_single_gate_stop() {
  _setup
  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null

  REPOS_ROOT="$repos_root" _gate_reapprove
  local rc=$?

  local gate_stop_count
  gate_stop_count=$(grep -c 'APPROVAL_REVOKED' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2, got $rc"
    return 1
  }
  [ "${gate_stop_count:-0}" -eq 1 ] || {
    echo "expected 1 APPROVAL_REVOKED, got ${gate_stop_count:-0}"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Verification plan extraction tests (Check 2.6) — exercises the new
# ## Verification Plan → per-criterion table → fallback chain
# ═══════════════════════════════════════════════════════════════════════════════

# Helper: scaffold notes.md with critique section (unlocks Check 2.6)
_scaffold_critique() {
  local score="${1:-75}"
  local status="${2:-CLEAR}"
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  cat >"${td}/notes.md" <<NOTESEOF
## Complexity
**Score:** simple

## Readiness Critique
**Score:** ${score}
**Status:** ${status}
NOTESEOF
}

# Helper: append a verification plan with a populated per-criterion table to notes.md
_scaffold_verify_plan_full() {
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  # Ensure critique section exists first
  if ! grep -q '## Readiness Critique' "${td}/notes.md" 2>/dev/null; then
    _scaffold_critique 75 CLEAR
  fi
  cat >>"${td}/notes.md" <<'PLANEOF'

## Verification Plan
**Date:** 2026-06-24
**Derived by:** ticket-appraise-exec Step 3.7
**Overall role scope:** global

### Role Scope Assessment

| Feature area | Affected roles | Scope type | Confidence | Basis |
|-------------|---------------|-----------|-----------|-------|
| handover | all | global | low | heuristic |

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|----------|-----------|----------------|-----------------|-------------------|-----------|
| 1 | Attorney clicks Send to create handover | global | /handover/ | none | Handover created and visible in list | ✓ |
| 2 | Admin views all handovers | role: admin | /admin/ | seed data: 3 handovers | All handovers displayed in admin table | ✓ |
PLANEOF
}

# Helper: append a verification plan with an empty per-criterion table (all columns blank)
_scaffold_verify_plan_empty() {
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  if ! grep -q '## Readiness Critique' "${td}/notes.md" 2>/dev/null; then
    _scaffold_critique 75 CLEAR
  fi
  cat >>"${td}/notes.md" <<'PLANEOF'

## Verification Plan
**Date:** 2026-06-24
**Derived by:** ticket-appraise-exec Step 3.7
**Overall role scope:** unknown

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|----------|-----------|----------------|-----------------|-------------------|-----------|
| 1 | Vague criterion |  |  |  |  | ✗ |
PLANEOF
}

# Helper: append a verification plan heading WITHOUT the per-criterion subsection
_scaffold_verify_plan_no_table() {
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  if ! grep -q '## Readiness Critique' "${td}/notes.md" 2>/dev/null; then
    _scaffold_critique 75 CLEAR
  fi
  cat >>"${td}/notes.md" <<'PLANEOF'

## Verification Plan
**Date:** 2026-06-24
**Derived by:** ticket-appraise-exec Step 3.7
**Overall role scope:** global
PLANEOF
}

# Helper: create an artifact file with verification prerequisites
_scaffold_artifact_with_prereqs() {
  local path="${1:-${_ws}/simple-fix.md}"
  cat >"$path" <<'ARTEOF'
# Simple Fix — Test

## Summary
Test fix with verification prerequisites.

**User:** test@example.com

## How to implement
1. Navigate to /handover/
2. Click Send button
3. Verify handover created

## Expected Behavior
- Handover appears in list after creation
- Admin can view all handovers at /admin/

## Setup
- Seed data: 3 test handovers
ARTEOF
}

# Helper: create a bare artifact file with NO verification prerequisites
_scaffold_artifact_bare() {
  local path="${1:-${_ws}/simple-fix.md}"
  cat >"$path" <<'ARTEOF'
# Simple Fix — Test

## Summary
Fix the thing.

## How to implement
Change line 42 of foo.js.
ARTEOF
}

# 16. Verification plan with populated table → all 4 prereqs found → auto-approve
test_verify_plan_full_table_auto_approves() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  _scaffold_verify_plan_full

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected Check 2.6 hold with full verification plan table"
    return 1
  }
}

# 17. Empty verification plan table → falls back to artifact scan → prereqs found in artifact → auto-approve
test_verify_plan_empty_table_falls_back_to_artifact() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  _scaffold_verify_plan_empty
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve via artifact fallback), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected Check 2.6 hold: artifact should have had prereqs"
    return 1
  }
}

# 18. Empty table AND bare artifact → Check 2.6 holds with 2+ missing
test_verify_plan_empty_table_and_bare_artifact_holds() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  _scaffold_verify_plan_empty
  _scaffold_artifact_bare "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held), got $rc"
    return 1
  }
  [ -n "$held_line" ] || {
    echo "expected Check 2.6 hold, but no 'held: plan missing' in log"
    return 1
  }
}

# 19. No verification plan section → falls back to artifact (backward compat)
test_no_verify_plan_falls_back_to_artifact() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  # No _scaffold_verify_plan — notes.md has critique but no verification plan
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected Check 2.6 hold: artifact had prereqs via fallback"
    return 1
  }
}

# 20. Verification plan heading without per-criterion table → falls back
test_verify_plan_heading_without_table_falls_back() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  _scaffold_verify_plan_no_table
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve via fallback), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected Check 2.6 hold: should have fallen back to artifact"
    return 1
  }
}

# 20b. Verification plan table found only in the planner's body.md (task 3.3
# source order: notes.md → body.md → description) → same verdict as a
# notes.md table, and the gate's own log line names body.md as the source.
test_verify_plan_found_in_body_md_names_source() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  # notes.md deliberately has no ## Verification Plan section at all — the
  # source chain must fall through past it to body.md.
  # Bare artifact (touched empty by _scaffold_exec_done) — if the table were
  # NOT actually being read from body.md, the artifact-fallback scan would
  # find zero prereqs and Check 2.6 would hold, failing this test.

  # Check 2.7's planned-body validation is orthogonal to what this test
  # exercises (Check 2.6's source resolution) — suppress it the same way
  # the existing REPOS_ROOT-based tests do, via the ticket_manifest_exists
  # mock override. This does NOT affect resolve_planner_dir, which reads
  # the on-disk initiative index directly rather than going through that
  # mocked function.
  _fake_manifest_exists_override="false"

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  local planner_dir="$repos_root/.ticket-auto/initiatives/INIT-1/tickets/${_tid}/planner"
  mkdir -p "$planner_dir"
  cat >"$planner_dir/body.md" <<'BODYEOF'
## Verification Plan
**Date:** 2026-06-24
**Derived by:** ticket-appraise-exec Step 3.7
**Overall role scope:** global

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|----------|-----------|----------------|-----------------|-------------------|-----------|
| 1 | Attorney clicks Send to create handover | global | /handover/ | none | Handover created and visible in list | ✓ |
| 2 | Admin views all handovers | role: admin | /admin/ | seed data: 3 handovers | All handovers displayed in admin table | ✓ |
BODYEOF

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  local held_line source_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)
  source_line=$(grep '|GATE|vplan-source|' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve via body.md table), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected Check 2.6 hold: body.md table should have supplied all 4 prereqs"
    return 1
  }
  grep -q 'source=body\.md' <<<"$source_line" || {
    echo "expected vplan-source log line to name body.md, got: $source_line"
    return 1
  }
}

# 21. No critique section → Check 2.6 skipped entirely (old ticket backward compat)
test_no_critique_skips_readiness_check() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  # No critique section — old ticket without critique. Write notes.md directly
  # to avoid _scaffold_verify_plan_empty's auto-critique behavior.
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  cat >"${td}/notes.md" <<'NOTESEOF'
## Complexity
**Score:** simple

## Verification Plan
stuff but no per-criterion table
NOTESEOF
  _scaffold_artifact_bare "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve, check skipped), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected Check 2.6 hold: should have been skipped (no critique)"
    return 1
  }
}

# 22. Verification plan with partial data — one column populated, three empty → fallback
test_verify_plan_partial_data_falls_back() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR

  # Create a verification plan where only the nav path column has content
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  cat >>"${td}/notes.md" <<'PLANEOF'

## Verification Plan
**Date:** 2026-06-24

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|----------|-----------|----------------|-----------------|-------------------|-----------|
| 1 | Some criterion |  | /handover/ |  |  | ✗ |
PLANEOF

  # Artifact also bare — so fallback should still fail
  _scaffold_artifact_bare "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  # nav_path=1, but test_user=0 → OR fallback triggers → artifact scan
  # artifact is bare → 0 prereqs found → Check 2.6 holds (2+ missing)
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held — fallback to bare artifact), got $rc"
    return 1
  }
  [ -n "$held_line" ] || {
    echo "expected Check 2.6 hold after fallback to bare artifact"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Check 2.5a — Zero-AC structural gate
# ═══════════════════════════════════════════════════════════════════════════════

# Helper: scaffold context.md with configurable AC count and ticket type
_scaffold_context_md() {
  local ac_count="${1:-2}"
  local labels="${2:-feature}"
  local has_repro="${3:-true}"
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true

  # Build AC lines
  local ac_lines=""
  local i
  for ((i = 1; i <= ac_count; i++)); do
    ac_lines+="${i}. Test acceptance criterion ${i}"$'\n'
  done

  # Build repro steps if requested
  local repro_section=""
  if [ "$has_repro" = "true" ]; then
    repro_section="## Steps to Reproduce
1. Go to /handover/
2. Click Send button
3. See error message"
  fi

  cat >"${td}/context.md" <<CTXEOF
# ${TICKET_ID} — Test Ticket

**Labels:** ${labels}

## Description
${ac_lines}

${repro_section}
CTXEOF
}

# Helper: scaffold critique with specific findings (for cross-validation tests)
_scaffold_critique_with_findings() {
  local score="${1:-75}"
  local status="${2:-CLEAR}"
  local findings="${3:-}"
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  cat >"${td}/notes.md" <<NOTESEOF
## Complexity
**Score:** simple

## Readiness Critique
**Date:** 2026-06-25
**Status:** ${status}
**Score:** ${score}
**WARNING count:** 0
**BLOCKER count:** 1

### Findings
${findings}
NOTESEOF
}

# Helper: append a verification plan with nav path populated (used for cross-val tests
# where the LLM derived nav info from code/nav-hints despite critique gap)
_scaffold_verify_plan_with_nav() {
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  cat >>"${td}/notes.md" <<'PLANEOF'

## Verification Plan
**Date:** 2026-06-25
**Overall role scope:** global

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|----------|-----------|----------------|-----------------|-------------------|-----------|
| 1 | Test criterion | global | /handover/ | none | Handover created | ✓ |
PLANEOF
}

# 23. Zero acceptance criteria → gate-stop regardless of score
test_zero_ac_gate_stop() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 0 "feature" "true"
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"
  # Even with critique score 90, zero AC should be a hard stop
  _scaffold_critique 90 CLEAR

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'ZERO_AC' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected ZERO_AC gate-stop in log"
    return 1
  }
}

# 24. Zero AC without critique — still gate-stops (reads context.md directly)
test_zero_ac_no_critique_still_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 0 "feature" "true"
  # No critique section at all — Check 2.5a runs independently
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  cat >"${td}/notes.md" <<'NOTESEOF'
## Complexity
**Score:** simple
NOTESEOF
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'ZERO_AC' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected ZERO_AC gate-stop even without critique"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Check 2.5b — Bug repro structural gate
# ═══════════════════════════════════════════════════════════════════════════════

# 25. Bug ticket without reproduction steps → gate-stop
test_bug_no_repro_gate_stop() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "bug" "false" # bug label, no repro steps
  _scaffold_critique 75 CLEAR
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'BUG_NO_REPRO' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected BUG_NO_REPRO gate-stop in log"
    return 1
  }
}

# 26. Bug ticket WITH reproduction steps → passes Check 2.5b
test_bug_with_repro_passes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "bug" "true" # bug label WITH repro steps
  _scaffold_critique 75 CLEAR
  _scaffold_verify_plan_full
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'BUG_NO_REPRO' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve), got $rc"
    return 1
  }
  [ -z "$gate_stop" ] || {
    echo "unexpected BUG_NO_REPRO gate-stop: repro steps present"
    return 1
  }
}

# 27. Bug ticket without repro, good score — still gate-stops (structural, not score-based)
test_bug_no_repro_high_score_still_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 3 "bug" "false" # 3 AC, bug, no repro
  _scaffold_critique 75 CLEAR          # score 75 would normally clear
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'BUG_NO_REPRO' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc — score 75 should not override structural gate"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected BUG_NO_REPRO gate-stop even with score 75"
    return 1
  }
}

# 27b. #677: the manifest type decides Check 2.5b when the ticket has one. A
# planned bug carries no bug label; a planned feature is never judged by a
# stray label. The manifest-exists mock keeps Check 2.7 out of the way.
_bug_repro_manifest_case() { # <manifest type> <context labels> → 0 when BUG_NO_REPRO stopped the gate
  _setup
  local repos_root
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "$1" '[]' >/dev/null
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "$2" "false" # no repro steps
  _scaffold_critique 75 CLEAR
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  REPOS_ROOT="$repos_root" _gate_entry
  local stopped=1
  grep -q 'BUG_NO_REPRO' "$LOG_FILE" 2>/dev/null && stopped=0
  rm -rf "$repos_root"
  _teardown
  return "$stopped"
}

test_bug_no_repro_manifest_bug_without_label_stops() {
  _bug_repro_manifest_case "bug" "backend" || {
    echo "expected BUG_NO_REPRO for manifest type bug with no bug label"
    return 1
  }
}

test_bug_no_repro_manifest_feature_ignores_label() {
  if _bug_repro_manifest_case "feature" "bug"; then
    echo "unexpected BUG_NO_REPRO: manifest type feature must win over a bug label"
    return 1
  fi
}

# ═══════════════════════════════════════════════════════════════════════════════
# Check 2.5 — Critique score/status gates (previously untested)
# ═══════════════════════════════════════════════════════════════════════════════

# 28. Critique status BLOCKED → gate-stop (exit 2)
test_critique_blocked_gate_stop() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique_with_findings 35 "BLOCKED" "- [BLOCKER] No acceptance criteria: ticket has zero verifiable outcomes listed."
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'CRITIQUE_BLOCKED' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected CRITIQUE_BLOCKED gate-stop in log"
    return 1
  }
}

# 29. Critique score below 40 → held (exit 1)
test_critique_score_below_40_held() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique 35 "WARNINGS" # score 35 < 40
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: content quality score' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held), got $rc"
    return 1
  }
  [ -n "$held_line" ] || {
    echo "expected 'held: content quality score' in log"
    return 1
  }
}

# 29a. Critique started (APPRAISE|critique|start) but no ## Readiness Critique
# section → gate-stop CRITIQUE_NOT_RUN. A failed evaluator is "not run",
# never "no findings" (fail-closed).
test_critique_started_but_missing_gate_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"
  _plog_raw "APPRAISE" "critique" "start" "Validating ticket completeness"
  # notes.md from _scaffold_default_ticket_files: no critique section

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep '|META|gate-stop|fail|CRITIQUE_NOT_RUN' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected CRITIQUE_NOT_RUN gate-stop in log"
    return 1
  }
}

# 29b. No critique start marker and no section (critique legitimately never
# ran — pre-marker run, manual exec) → still skips Check 2.5 and passes.
test_critique_never_started_missing_passes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'CRITIQUE_NOT_RUN' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve), got $rc"
    return 1
  }
  [ -z "$gate_stop" ] || {
    echo "unexpected CRITIQUE_NOT_RUN without a critique start marker"
    return 1
  }
}

# 29c. Critique started and wrote its section (CLEAR) → passes as before.
test_critique_started_and_written_passes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique 75 "CLEAR"
  _scaffold_verify_plan_full
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"
  _plog_raw "APPRAISE" "critique" "start" "Validating ticket completeness"
  _plog_raw "APPRAISE" "critique" "done" "CLEAR"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'CRITIQUE_NOT_RUN' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve), got $rc"
    return 1
  }
  [ -z "$gate_stop" ] || {
    echo "unexpected CRITIQUE_NOT_RUN when the section exists"
    return 1
  }
}

# 30. Score implausibility: 2 BLOCKERs but score > 50 → gate-stop
test_critique_score_implausible_2_blockers() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  # 2 BLOCKERs → max plausible score = 50. Score 72 exceeds that.
  _scaffold_critique_with_findings 72 "WARNINGS" "- [BLOCKER] No test user or role specified.
- [BLOCKER] No acceptance criteria: ticket has zero verifiable outcomes listed."
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'CRITIQUE_SCORE_IMPLAUSIBLE' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected CRITIQUE_SCORE_IMPLAUSIBLE gate-stop for 2 BLOCKERs + score 72"
    return 1
  }
}

# 31. Score implausibility: 1 BLOCKER but score > 70 → gate-stop
test_critique_score_implausible_1_blocker() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  # 1 BLOCKER → max plausible score = 70. Score 82 exceeds that.
  _scaffold_critique_with_findings 82 "WARNINGS" "- [BLOCKER] No test user or role specified."
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep 'CRITIQUE_SCORE_IMPLAUSIBLE' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected CRITIQUE_SCORE_IMPLAUSIBLE gate-stop for 1 BLOCKER + score 82"
    return 1
  }
}

# 32. Score plausibility: 1 BLOCKER with score 65 → passes (max 70, 65 ≤ 70)
test_critique_score_plausible_1_blocker_passes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique_with_findings 65 "WARNINGS" "- [BLOCKER] No test user or role specified."
  _scaffold_verify_plan_full
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local implausible
  implausible=$(grep 'CRITIQUE_SCORE_IMPLAUSIBLE' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve), got $rc"
    return 1
  }
  [ -z "$implausible" ] || {
    echo "unexpected CRITIQUE_SCORE_IMPLAUSIBLE: 1 BLOCKER with score 65 is plausible"
    return 1
  }
}

# 32a. BLOCKED critique with an implausibly high score (issue #422). The
# BLOCKED stop used to return before the plausibility check ran, so a critique
# reading Status: BLOCKED / Score: 100 stopped with a bare CRITIQUE_BLOCKED and
# the scoring defect was never named. The code must stay CRITIQUE_BLOCKED (a
# readiness stop) with the implausibility appended as detail.
test_critique_blocked_implausible_score_named() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique_with_findings 100 "BLOCKED" "- [BLOCKER] Multi-role gap: AC requires 2 roles (admin, attorney), only 1 credential set(s) found."
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep '|META|gate-stop|fail|' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  grep -q '|fail|CRITIQUE_BLOCKED' <<<"$gate_stop" || {
    echo "expected the gate-stop code to stay CRITIQUE_BLOCKED, got: $gate_stop"
    return 1
  }
  grep -qF 'CRITIQUE_SCORE_IMPLAUSIBLE: score 100 with 1 BLOCKER(s) (max plausible: 70)' <<<"$gate_stop" || {
    echo "expected CRITIQUE_SCORE_IMPLAUSIBLE detail on the BLOCKED gate-stop, got: $gate_stop"
    return 1
  }
}

# 32b. BLOCKED critique whose score honours the ceiling → plain CRITIQUE_BLOCKED
test_critique_blocked_plausible_score_plain() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique_with_findings 70 "BLOCKED" "- [BLOCKER] Multi-role gap: AC requires 2 roles (admin, attorney), only 1 credential set(s) found."
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local gate_stop
  gate_stop=$(grep '|META|gate-stop|fail|' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  grep -q '|fail|CRITIQUE_BLOCKED$' <<<"$gate_stop" || {
    echo "expected a bare CRITIQUE_BLOCKED gate-stop, got: $gate_stop"
    return 1
  }
}

# 32c. Rubric/gate agreement (issue #422): ticket-critique's BLOCKER score
# ceiling must carry the same limits this gate enforces (1 → 70, 2+ → 50), and
# the multi-role credential BLOCKER must have a deduction row.
test_critique_rubric_ceiling_matches_gate() {
  local skill="${LIB_DIR}/../skills/ticket-critique/SKILL.md"
  [ -f "$skill" ] || {
    echo "missing $skill"
    return 1
  }
  grep -qF '| Multi-role credential gap (from Check 1) | -30 |' "$skill" || {
    echo "SKILL.md has no multi-role credential gap deduction row"
    return 1
  }
  grep -qF '**BLOCKER score ceiling.**' "$skill" || {
    echo "SKILL.md has no BLOCKER score ceiling rule"
    return 1
  }
  grep -qx '| 1 | 70 |' "$skill" || {
    echo "SKILL.md ceiling for 1 BLOCKER is not 70"
    return 1
  }
  grep -qx '| 2 or more | 50 |' "$skill" || {
    echo "SKILL.md ceiling for 2+ BLOCKERs is not 50"
    return 1
  }
  if ! grep -qF '"$critique_score" -gt 70' "${LIB_DIR}/gate-check.sh" ||
    ! grep -qF '"$critique_score" -gt 50' "${LIB_DIR}/gate-check.sh"; then
    echo "gate-check.sh plausibility limits no longer 70/50 — update SKILL.md ceiling to match"
    return 1
  fi
}

# ═══════════════════════════════════════════════════════════════════════════════
# Cross-validation — critique findings vs. verification plan
# ═══════════════════════════════════════════════════════════════════════════════

# 33. Critique flagged nav gap + plan also has no nav → held
test_cross_val_nav_gap_unresolved_held() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique_with_findings 65 "WARNINGS" "- [WARNING] No navigation path specified. Verifier will need to discover the feature location from code."
  # Verification plan exists but nav column is empty (empty table scaffold)
  _scaffold_verify_plan_empty
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'cross-validation failed' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held), got $rc"
    return 1
  }
  [ -n "$held_line" ] || {
    echo "expected cross-validation hold: nav gap flagged by critique AND unresolved in plan"
    return 1
  }
}

# 34. Critique flagged nav gap + plan resolved it (LLM derived from nav-hints) → passes
test_cross_val_nav_gap_resolved_passes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique_with_findings 65 "WARNINGS" "- [WARNING] No navigation path specified. Verifier will need to discover the feature location from code."
  # LLM derived nav path from nav-hints → plan has nav column populated
  _scaffold_verify_plan_with_nav
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'cross-validation failed' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve), got $rc — LLM resolved nav gap so cross-val should pass"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected cross-validation hold: nav was resolved in the plan"
    return 1
  }
}

# 35. Critique flagged repro gap → always held (cannot be derived by LLM)
test_cross_val_repro_gap_always_held() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "bug" "false" # bug with no repro
  _scaffold_critique_with_findings 65 "WARNINGS" "- [BLOCKER] Bug without repro steps: no numbered steps to reproduce the issue."
  _scaffold_verify_plan_with_nav # has nav and user, but repro gap is structural
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'cross-validation failed' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  # Check 2.5b should catch this first (BUG_NO_REPRO gate-stop, exit 2).
  # If 2.5b somehow misses it, cross-validation catches repro gap.
  [ "$rc" -ne 0 ] || {
    echo "expected non-zero exit (held or gate-stop), got $rc"
    return 1
  }
}

# 36. No critique → cross-validation skipped (backward compat)
test_cross_val_skipped_without_critique() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  # No critique section — cross-validation should be skipped
  local td
  td=$(resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws")
  mkdir -p "$td" 2>/dev/null || true
  cat >"${td}/notes.md" <<'NOTESEOF'
## Complexity
**Score:** simple
NOTESEOF
  _scaffold_verify_plan_empty
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local cross_val
  cross_val=$(grep 'cross-validation' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  # Without critique, Check 2.6 is skipped entirely → goes to auto-approve
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve, no critique), got $rc"
    return 1
  }
  [ -z "$cross_val" ] || {
    echo "unexpected cross-validation: no critique section exists"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Tightened fallback regex — false-positive avoidance
# ═══════════════════════════════════════════════════════════════════════════════

# Helper: artifact with incidental matches that SHOULD NOT count as verification prereqs
_scaffold_artifact_false_positives() {
  local path="${1:-${_ws}/simple-fix.md}"
  cat >"$path" <<'ARTEOF'
# Simple Fix — Test

## Summary
Fix the thing. You should update the dependency first.
The setup for your IDE is straightforward.

## How to implement
The /handover/ API endpoint was changed — update the client.
Change line 42 of foo.js.
You should also check the tests pass.
ARTEOF
}

# 37. Tightened regex: bare "should" without AC context → not counted as expected behavior
test_tightened_regex_bare_should_not_counted() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique 75 CLEAR
  _scaffold_artifact_false_positives "${_ws}/simple-fix.md"
  # No verification plan → fallback triggers. Artifact has "should" but no AC context.

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  # Bare "should" + URL without nav verb → artifact fails all 4 prereqs → 2+ missing → held
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held), got $rc — bare 'should' and bare URL must not count"
    return 1
  }
  [ -n "$held_line" ] || {
    echo "expected 'held: plan missing' — bare patterns should not match tightened regex"
    return 1
  }
}

# 38. Tightened regex: artifact with proper context → counted
test_tightened_regex_proper_context_counted() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique 75 CLEAR
  # This artifact has the proper context for all 4 prereqs per tightened patterns
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected Check 2.6 hold: artifact has proper verification context"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Increment C — set -e safety: one missing prereq must not abort _gate_entry
# ═══════════════════════════════════════════════════════════════════════════════

# Helper: artifact with exactly 3 of 4 prereqs (nav path missing)
_scaffold_artifact_three_prereqs() {
  local path="${1:-${_ws}/simple-fix.md}"
  cat >"$path" <<'ARTEOF'
# Simple Fix — Test

## Summary
Fix the thing.

**User:** test@example.com

## How to implement
Change line 42 of foo.js.

## Expected Behavior
- Result appears after save

## Setup
- Seed data: test fixture needed
ARTEOF
}

# 39. One missing prerequisite (nav path) → does NOT abort, evaluates below 2-missing threshold
test_entry_one_missing_prereq_no_abort() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  # No verification plan → fallback to artifact scan
  _scaffold_artifact_three_prereqs "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  # With 3 of 4 prereqs found, missing_count=1 < 2 → auto-approve
  # If set -e fired on ((missing_count++)), _gate_entry would abort before
  # reaching the 2-missing threshold check.
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (auto-approve — 1 missing prereq not threshold), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected Check 2.6 hold: 1 missing prereq should not trigger 2+ threshold"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Check 2.8c: manual-mode complex + approved override (issue #186)
# ═══════════════════════════════════════════════════════════════════════════════

# 40. Complex + manual + approved label + Ready state → Check 2.8c overrides Check 3 (exit 0)
test_entry_complex_manual_approved_ready_passes() {
  _setup
  _scaffold_exec_done "complex" "manual" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  local overridden_line
  overridden_line=$(grep 'manual mode overridden' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (Check 2.8c override), got $rc"
    return 1
  }
  [ -n "$overridden_line" ] || {
    echo "expected Check 2.8c override log entry"
    return 1
  }
}

# 41. Complex + manual + NOT approved → still held on Check 3 (regression guard)
test_entry_complex_manual_not_approved_still_held() {
  _setup
  _scaffold_exec_done "complex" "manual" "openspec" "${_ws}/openspec-change.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  _gate_entry
  local rc=$?

  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held: complex ticket), got $rc"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Cross-validation browser-mode guard (issue #186)
# ═══════════════════════════════════════════════════════════════════════════════

# Helper: build-only artifact — build command + BUILD SUCCESS outcome, no browser
# signals. No runtime words either: verify-mode.sh reads "circuit breaker" as
# live-backend (readiness + mode unification), which is a different profile.
_scaffold_artifact_build_only() {
  local path="${1:-${_ws}/simple-fix.md}"
  cat >"$path" <<'ARTEOF'
# Simple Fix — Test

## Summary
Bump the parent POM dependency versions.

## How to implement
1. Run `mvn clean install`
2. Confirm BUILD SUCCESS in CI logs
ARTEOF
}

# 42. Build-only ticket + critique flags nav gap → cross-val skipped (nav path is meaningless, no UI exists)
test_cross_val_build_only_nav_gap_not_held() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  # No UI repro steps: verify classifies the plan + context.md together, and
  # a click-through in context.md would make it a browser ticket.
  _scaffold_context_md 2 "feature" "false"
  _scaffold_critique_with_findings 65 "WARNINGS" "- [WARNING] No navigation path specified. Verifier will need to discover the feature location from code."
  _scaffold_artifact_build_only "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line
  held_line=$(grep 'cross-validation failed' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (build-only ticket, nav gap not applicable), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected cross-validation hold: nav path is meaningless for build-only tickets"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Cross-validation infra-dashboard guard (issue #316)
# ═══════════════════════════════════════════════════════════════════════════════

# Helper: artifact with a real test user but only infra-dashboard nav targets
# (Eureka, a bare host:port) — no feature-recognized path.
_scaffold_artifact_infra_dashboard() {
  local path="${1:-${_ws}/simple-fix.md}"
  cat >"$path" <<'ARTEOF'
# Simple Fix — Test

## Summary
Phase A smoke test across 5 microservices.

## How to implement
1. Open http://localhost:9000 (gateway UI)
2. Log in as gerhard.steyn at http://localhost:8761 (Eureka dashboard)
3. Confirm all services registered

## Expected Behavior
- All 5 services show as UP in Eureka

## Setup
- Seed data: test users pre-provisioned
ARTEOF
}

# 43. Real test user + infra-dashboard-only nav target (Eureka) and no UI
# words → verify classifies it live-backend, the gate maps that to the api-only
# profile, so critique's nav gap finding no longer false-holds it. (The old
# gate-only infra-only class is gone: readiness + mode unification.)
test_cross_val_live_backend_nav_gap_not_held() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "false"
  _scaffold_critique_with_findings 65 "WARNINGS" "- [WARNING] No navigation path specified. Verifier will need to discover the feature location from code."
  _scaffold_artifact_infra_dashboard "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local held_line missing_line
  held_line=$(grep 'cross-validation failed' "$LOG_FILE" 2>/dev/null || true)
  missing_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (live-backend ticket, nav gap not applicable), got $rc"
    return 1
  }
  [ -z "$held_line" ] || {
    echo "unexpected cross-validation hold: nav path is meaningless for infra-dashboard-only tickets"
    return 1
  }
  [ -z "$missing_line" ] || {
    echo "unexpected missing-prerequisite hold: the api-only profile only requires expected behavior + env prereqs"
    return 1
  }
}

# 44. No nav path AND no test user (genuine gap, browser signals present) →
# still holds — the pre-existing has_nav_path=0 && has_test_user=0 block is untouched.
test_cross_val_missing_nav_and_user_still_held() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique_with_findings 65 "WARNINGS" "- [WARNING] No navigation path specified. Verifier will need to discover the feature location from code."
  cat >"${_ws}/simple-fix.md" <<'ARTEOF'
# Simple Fix — Test

## Summary
Fix a UI bug in the dashboard.

## How to implement
1. Open the browser and click around to reproduce.
2. Take a screenshot of the broken state.

## Expected Behavior
- The dashboard should render without errors

## Setup
- Seed data: pre-existing dashboard state
ARTEOF

  _gate_entry
  local rc=$?

  local mode_line
  mode_line=$(grep -E 'mode=(infra-only|api-only)' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -ne 0 ] || {
    echo "expected non-zero exit (held): no nav path and no test user is a genuine gap"
    return 1
  }
  [ -z "$mode_line" ] || {
    echo "unexpected reclassification away from browser mode: neither nav path nor test user was found"
    return 1
  }
}

# 45. Real test user AND a real feature-path nav target → unaffected, stays
# in browser mode, all 4 prerequisites still required.
test_browser_mode_unaffected_with_feature_path_and_user() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique 75 CLEAR
  cat >"${_ws}/simple-fix.md" <<'ARTEOF'
# Simple Fix — Test

## Summary
Fix handover UI bug.

**User:** test@example.com

## How to implement
1. Navigate to /handover/
2. Click Send button
ARTEOF

  _gate_entry
  local rc=$?

  local missing_line
  missing_line=$(grep 'held: plan missing' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held: 2/4 prerequisites missing in browser mode), got $rc"
    return 1
  }
  grep -q 'missing 2/4' <<<"$missing_line" || {
    echo "expected browser mode to still require all 4 prerequisites, got: $missing_line"
    return 1
  }
  grep -q 'mode=browser' <<<"$missing_line" || {
    echo "expected ticket to stay in browser mode (real feature path + real test user present), got: $missing_line"
    return 1
  }
}

# Helper: artifact with a real test user, a real (but unlisted-route) feature
# path, and an incidental bare localhost:PORT mention in a Setup line — no
# named infra keyword (Eureka/Zipkin/actuator/registry/discovery/config-server)
# anywhere in the artifact.
_scaffold_artifact_bare_hostport_no_infra_keyword() {
  local path="${1:-${_ws}/simple-fix.md}"
  cat >"$path" <<'ARTEOF'
# Simple Fix — Test

## Summary
Fix the CSV export on the Invoices report.

**User:** test@example.com

## How to implement
1. Click the Export button on the Invoices tab within /reports/
2. Confirm the downloaded CSV includes every visible row

## Expected Behavior
- The exported CSV should include every visible invoice row

## Setup
- Local URL: http://localhost:4200
- Seed data: 12 invoices pre-loaded for the test tenant
ARTEOF
}

# 46. Real test user + real (unlisted) feature path + incidental bare
# localhost:PORT mention in a Setup section, with NO named infra keyword
# anywhere → must stay in browser mode, NOT be reclassified to infra-only.
# This project's own LOCAL_URL convention is almost always a bare
# localhost:PORT value, and it's routine for a plan's Setup/Environment line
# to state it separately from the step-by-step nav instructions — a bare
# host:port alone must never be sufficient to flag infra on its own. The
# critique's "No navigation path" finding is still genuinely unresolved by
# the plan here, so the nav_gap cross-validation must still fire — proving
# the hold path wasn't silently bypassed by a false infra-only
# reclassification (which would drop required prerequisites from 4 to 2 and
# skip this exact cross-validation).
test_cross_val_bare_hostport_alone_stays_browser_mode() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_context_md 2 "feature" "true"
  _scaffold_critique_with_findings 65 "WARNINGS" "- [WARNING] No navigation path specified. Verifier will need to discover the feature location from code."
  _scaffold_artifact_bare_hostport_no_infra_keyword "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local cross_val_line infra_mode_line
  cross_val_line=$(grep 'cross-validation failed' "$LOG_FILE" 2>/dev/null || true)
  infra_mode_line=$(grep 'mode=infra-only' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held: browser-mode nav_gap cross-validation still applies), got $rc"
    return 1
  }
  [ -n "$cross_val_line" ] || {
    echo "expected cross-validation hold: a bare localhost:PORT mention must not reclassify this real browser ticket to infra-only and skip nav_gap validation"
    return 1
  }
  [ -z "$infra_mode_line" ] || {
    echo "unexpected infra-only reclassification: bare host:port alone (no named infra keyword) must not trigger it"
    return 1
  }
}

# ── Commercial Evidence MVP (Branch B): META|complexity single-writer ──────────

# META|complexity is written exactly once per ticket, on the standard route.
test_complexity_line_written_once() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry >/dev/null 2>&1 || true

  local count value
  count=$(grep -c '|META|complexity|info|' "$LOG_FILE" 2>/dev/null || echo 0)
  value=$(grep '|META|complexity|info|' "$LOG_FILE" 2>/dev/null | tail -1 | cut -d'|' -f5-)

  _teardown
  [ "$count" -eq 1 ] || {
    echo "expected exactly 1 META|complexity line, got $count"
    return 1
  }
  [ "$value" = "simple" ] || {
    echo "expected complexity value 'simple', got '$value'"
    return 1
  }
}

# A second gate-check invocation for the same ticket (e.g. reapprove mode
# re-entering _gate_entry) must not duplicate the line.
test_complexity_line_not_duplicated_on_second_entry() {
  _setup
  _scaffold_exec_done "simple" "manual" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry >/dev/null 2>&1 || true
  _gate_entry >/dev/null 2>&1 || true

  local count
  count=$(grep -c '|META|complexity|info|' "$LOG_FILE" 2>/dev/null || echo 0)

  _teardown
  [ "$count" -eq 1 ] || {
    echo "expected exactly 1 META|complexity line after two _gate_entry calls, got $count"
    return 1
  }
}

# The fast-path (planned tickets skipping full investigation) flows through
# the same _gate_entry function — there is no separate code path — so the
# complexity line is written there too. A planned-labeled issue exercises
# Check 2.7 without changing the assertion under test.
test_complexity_line_written_on_planned_fast_path() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue='{"description":"## Planner Context\n**Confidence:** 0.9\n","labels":{"nodes":[{"name":"planned"},{"name":"feature"}]}}'

  _gate_entry >/dev/null 2>&1 || true

  local count
  count=$(grep -c '|META|complexity|info|' "$LOG_FILE" 2>/dev/null || echo 0)

  _teardown
  [ "$count" -eq 1 ] || {
    echo "expected exactly 1 META|complexity line on planned fast-path, got $count"
    return 1
  }
}

# ── human-cost-evidence D4: META|complexity-axes ──────────────────────────────

# _axes_run <class> <autonomy> <artifact> <notes Complexity block> — one entry
# gate run; sets _ax_rc, _ax_count, _ax_json (the line's message) and
# _ax_fields (how many `|` fields the line has).
_axes_run() {
  _scaffold_exec_done "$1" "$2" "$3" "${_ws}/$3.md"
  [ -z "${4:-}" ] || printf '%b' "$4" >"$(_t0_td)/notes.md"
  _ax_rc=0
  _gate_entry >/dev/null 2>&1 || _ax_rc=$?
  _ax_count=$(grep -c '|META|complexity-axes|info|' "$LOG_FILE" 2>/dev/null) || _ax_count=0
  _ax_json=$(grep '|META|complexity-axes|info|' "$LOG_FILE" 2>/dev/null | tail -1 | cut -d'|' -f5-)
  _ax_fields=$(grep '|META|complexity-axes|info|' "$LOG_FILE" 2>/dev/null | tail -1 | awk -F'|' '{print NF}')
}

# Written once, right after META|complexity, as valid JSON in one field.
test_complexity_axes_line_written_once_next_to_complexity() {
  _setup
  _axes_run simple auto simple-fix \
    '## Complexity\n**Score:** simple\n**Weighted score:** 2 (threshold 3)\n**Axes fired:** multi-service:2\n**Reason:** x\n'
  _gate_entry >/dev/null 2>&1 || true
  local count next got
  count=$(grep -c '|META|complexity-axes|info|' "$LOG_FILE" 2>/dev/null) || count=0
  next=$(grep -A1 '|META|complexity|info|' "$LOG_FILE" | tail -1 | cut -d'|' -f2-3)
  got=$(jq -c '[.class, .sweep, .blast, .source, (.axes | map("\(.name):\(.weight)") | join(","))]' <<<"$_ax_json" 2>/dev/null)
  _teardown
  [ "$count" -eq 1 ] && [ "$next" = "META|complexity-axes" ] && [ "$_ax_fields" = "5" ] &&
    [ "$got" = '["simple",2,0,"sweep","multi-service:2"]' ] || {
    echo "count=$count next=$next fields=$_ax_fields json=$_ax_json"
    return 1
  }
}

# Spec scenario: a sweep below the threshold, complex by blast radius alone.
test_complexity_axes_blast_escalation() {
  _setup
  _axes_run complex auto openspec \
    '## Complexity\n**Score:** complex (escalated from simple — blast radius: 4 d=1 callers (render|x); 2 execution flows)\n**Weighted score:** 5 (threshold 3)\n**Axes fired:** multi-service:2, blast-radius:3\n**Reason:** x\n'
  local got
  got=$(jq -c '[.class, .sweep, .blast, .source]' <<<"$_ax_json" 2>/dev/null)
  _teardown
  [ "$_ax_fields" = "5" ] && [ "$got" = '["complex",2,3,"blast-escalation"]' ] || {
    echo "fields=$_ax_fields json=$_ax_json"
    return 1
  }
}

# Spec scenario: a planned ticket complex on the fast path with no axis fired.
test_complexity_axes_planner_strategy() {
  _setup
  _axes_run complex auto openspec \
    '## Complexity\n**Score:** complex\n**Weighted score:** n/a (fast-path — Strategy-derived)\n**Axes fired:** none (fast-path — planner-provided; reversibility keyword scan: no match)\n**Reason:** x\n'
  local got
  got=$(jq -c '[.class, .sweep, .blast, .axes, .source]' <<<"$_ax_json" 2>/dev/null)
  _teardown
  [ "$got" = '["complex",null,0,[],"planner-strategy"]' ] || {
    echo "json=$_ax_json"
    return 1
  }
}

# Spec scenario: notes the parser cannot read give source unknown, and the
# gate's exit code and GATE lines are those of the same run with readable notes.
test_complexity_axes_unparseable_notes_never_change_the_gate() {
  local rc_good lines_good
  _setup
  _axes_run simple auto simple-fix \
    '## Complexity\n**Score:** simple\n**Weighted score:** 0 (threshold 3)\n**Axes fired:** none\n'
  rc_good=$_ax_rc
  lines_good=$(grep -v '|META|complexity-axes|' "$LOG_FILE" | cut -d'|' -f2- | sed "s#${_ws}#WS#g")
  _teardown
  _setup
  _axes_run simple auto simple-fix '## Complexity\n**Score:** simple\n**Axes fired:** a lot | of "things"\n'
  local got lines
  got=$(jq -c '[.class, .source]' <<<"$_ax_json" 2>/dev/null)
  lines=$(grep -v '|META|complexity-axes|' "$LOG_FILE" | cut -d'|' -f2- | sed "s#${_ws}#WS#g")
  _teardown
  [ "$got" = '["simple","unknown"]' ] && [ "$_ax_rc" = "$rc_good" ] && [ "$lines" = "$lines_good" ] &&
    [ "$_ax_count" = "1" ] && [ "$_ax_fields" = "5" ] || {
    echo "json=$_ax_json rc=$_ax_rc (readable notes: $rc_good) count=$_ax_count fields=$_ax_fields"
    return 1
  }
}

# No notes.md at all, a parser that is not loaded, and a parser whose class
# disagrees with the gate's: source unknown with the gate's class, never a stop.
test_complexity_axes_missing_parser_or_notes_is_unknown() {
  local ok=true
  _setup
  _scaffold_exec_done complex auto openspec "${_ws}/openspec.md"
  rm -f "$(_t0_td)/notes.md"
  [ "$(_gate_complexity_axes_json complex)" = '{"class":"complex","sweep":null,"blast":null,"axes":[],"source":"unknown"}' ] || ok=false
  printf '## Complexity\n**Score:** simple\n**Weighted score:** 0 (threshold 3)\n**Axes fired:** none\n' >"$(_t0_td)/notes.md"
  [ "$(_gate_complexity_axes_json complex | jq -c '[.class, .source]')" = '["complex","unknown"]' ] || ok=false
  (
    unset -f get_complexity_axes
    [ "$(_gate_complexity_axes_json simple | jq -c '[.class, .source]')" = '["simple","unknown"]' ]
  ) || ok=false
  _teardown
  $ok
}

# ═══════════════════════════════════════════════════════════════════════════════
# Issue #362 (LINEAR_GET_ISSUE_NULL_CONTINUES) — get_issue fetch failures must
# never fall through to a decision made against null.
#
# tracker-read-failure-policy section 6 changed the entry-gate consequence
# from an immediate gate-stop to a retryable hold: the first
# GATE_FETCH_MAX_ATTEMPTS-1 failures hold (exit 1, "held: linear fetch
# failed"), riding the same resumable-hold path a complex-ticket or
# manual-mode hold already uses, and only the Nth consecutive failure
# gate-stops (exit 2, LINEAR_FETCH_FAILED) — see gate-check.sh's
# _gate_fetch_issue_fail. reapprove-gate context is unaffected (still an
# immediate gate-stop; see the regression guard below).
# ═══════════════════════════════════════════════════════════════════════════════

# 42. get_issue fetch failure at Check 2.7 holds (exit 1) on the first two
# attempts, then gate-stops (exit 2, LINEAR_FETCH_FAILED) on the third —
# never a silent "not planned" fallthrough on any attempt.
test_entry_get_issue_fetch_failure_gate_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  get_issue() { return 1; }

  local rc1 rc2 rc3
  _gate_entry >/dev/null 2>&1
  rc1=$?
  _gate_entry >/dev/null 2>&1
  rc2=$?
  _gate_entry >/dev/null 2>&1
  rc3=$?

  local gate_stop held_count
  gate_stop=$(grep 'LINEAR_FETCH_FAILED' "$LOG_FILE" 2>/dev/null || true)
  held_count=$(grep -c 'held: linear fetch failed' "$LOG_FILE" 2>/dev/null || echo 0)

  _teardown
  [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ] && [ "$rc3" -eq 2 ] || {
    echo "expected hold, hold, gate-stop (1, 1, 2); got ($rc1, $rc2, $rc3)"
    return 1
  }
  [ "$held_count" -eq 2 ] || {
    echo "expected 2 held lines before the gate-stop, got $held_count"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected LINEAR_FETCH_FAILED gate-stop in log after retries exhausted"
    return 1
  }
}

# 42b. "Consecutive" means in a row: a gate result that is not a fetch-failed
# hold starts the count again; a start line, or such text inside another
# line's message, does not.
test_entry_fetch_failures_count_in_a_row() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  get_issue() { return 1; }

  local rc1 rc2 rc3 rc4 rc5 rc6 last
  _gate_entry >/dev/null 2>&1
  rc1=$?
  _gate_entry >/dev/null 2>&1
  rc2=$?
  # A gate run that read the ticket and held for another reason.
  _plog_raw "GATE" "gate" "start" ""
  _plog_raw "GATE" "gate" "fail" "held: complex ticket"
  _gate_entry >/dev/null 2>&1
  rc3=$?
  last=$(grep '|META|gate-fetch-fail|fail|' "$LOG_FILE" | tail -1)
  # Not a result line of the gate: the count goes on.
  _plog_raw "IMPLEMENT" "note" "info" "copied 2026-06-05T10:00:00Z|GATE|gate|done|auto-approved"
  _gate_entry >/dev/null 2>&1
  rc4=$?
  _gate_entry >/dev/null 2>&1
  rc5=$?
  # After the stop nothing has read the ticket: still stopped.
  _gate_entry >/dev/null 2>&1
  rc6=$?

  _teardown
  [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ] && [ "$rc3" -eq 1 ] || {
    echo "expected hold, hold, [other hold], hold (1, 1, 1); got ($rc1, $rc2, $rc3)"
    return 1
  }
  case "$last" in *"attempt=1/3 "*) ;; *)
    echo "expected the count to start again at 1/3, got: $last"
    return 1
    ;;
  esac
  [ "$rc4" -eq 1 ] && [ "$rc5" -eq 2 ] && [ "$rc6" -eq 2 ] || {
    echo "expected hold, gate-stop, gate-stop (1, 2, 2) after the reset; got ($rc4, $rc5, $rc6)"
    return 1
  }
}

# 43. get_issue returns unparseable/malformed JSON at Check 2.7 → same
# hold-then-gate-stop shape, never a jq crash and never treated as "zero
# labels".
test_entry_get_issue_malformed_payload_gate_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  get_issue() { echo 'not-json'; }

  local rc1 rc2 rc3
  _gate_entry >/dev/null 2>&1
  rc1=$?
  _gate_entry >/dev/null 2>&1
  rc2=$?
  _gate_entry >/dev/null 2>&1
  rc3=$?

  local gate_stop
  gate_stop=$(grep 'LINEAR_FETCH_FAILED' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ] && [ "$rc3" -eq 2 ] || {
    echo "expected hold, hold, gate-stop (1, 1, 2); got ($rc1, $rc2, $rc3)"
    return 1
  }
  [ -n "$gate_stop" ] || {
    echo "expected LINEAR_FETCH_FAILED gate-stop in log for malformed payload after retries exhausted"
    return 1
  }
}

# 42c. Design task 6.7: a gate re-evaluated after a fetch-failure hold
# applies IDENTICAL approval criteria once the fetch recovers — the prior
# failure must never be treated as, or bleed into, an approval decision.
# A complex ticket that recovers to a readable-but-unapproved state must
# still hold on Check 3 ("complex ticket"), not pass because attempt
# tracking happened to be in flight.
test_entry_fetch_recovery_applies_same_criteria_not_a_pass() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec-change.md"
  get_issue() { return 1; }

  _gate_entry >/dev/null 2>&1
  local rc1=$?

  # Fetch recovers, but the ticket is still unapproved — Check 3 must still
  # hold it, not treat the recovered read as approval.
  get_issue() { echo '{"id":"CRE-47","identifier":"CRE-47","labels":{"nodes":[]}}'; }
  _gate_entry >/dev/null 2>&1
  local rc2=$?

  local complex_held fetch_gate_stop
  complex_held=$(grep '|GATE|gate|fail|held: complex ticket' "$LOG_FILE" 2>/dev/null || true)
  fetch_gate_stop=$(grep 'LINEAR_FETCH_FAILED' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ] || {
    echo "expected both calls to hold (1, 1); got ($rc1, $rc2)"
    return 1
  }
  [ -n "$complex_held" ] || {
    echo "expected the recovered call to hold on Check 3 (complex ticket), not pass"
    return 1
  }
  [ -z "$fetch_gate_stop" ] || {
    echo "a single fetch-failure attempt must never gate-stop"
    return 1
  }
}

# 42b. A held fetch failure never gate-stops before the cap, and rides the
# same "held: " GATE/gate/fail shape every other entry-gate hold uses, so
# it resumes via the existing hold machinery with zero new resume-side code.
test_entry_get_issue_fetch_failure_holds_before_cap() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  get_issue() { return 1; }

  _gate_entry >/dev/null 2>&1
  local rc=$?

  local held_line
  held_line=$(grep '|GATE|gate|fail|held: linear fetch failed' "$LOG_FILE" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held) on the first failure, got $rc"
    return 1
  }
  [ -n "$held_line" ] || {
    echo "expected a GATE|gate|fail|held: linear fetch failed line, got none"
    return 1
  }
}

# 44. tracker-approval-by-script: _gate_reapprove no longer fetches the
# tracker at all — a missing manifest is a distinct migration/provisioning
# gap (D3), not conflated with an ordinary "not approved" APPROVAL_REVOKED.
# Both still gate-stop (the ticket cannot resume without a considered
# approval), but the log must say which happened.
test_reapprove_missing_manifest_not_conflated_with_revoked() {
  _setup
  local repos_root
  repos_root=$(mktemp -d)
  # No manifest written at all for $_tid.

  REPOS_ROOT="$repos_root" _gate_reapprove
  local rc=$?

  local manifest_missing revoked
  manifest_missing=$(grep 'MANIFEST_MISSING' "$LOG_FILE" 2>/dev/null || true)
  revoked=$(grep 'APPROVAL_REVOKED' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$manifest_missing" ] || {
    echo "expected META|manifest|warn|MANIFEST_MISSING in log"
    return 1
  }
  [ -n "$revoked" ] || {
    echo "expected APPROVAL_REVOKED gate-stop even for a missing manifest"
    return 1
  }
}

# 45. Manifest exists, approved=true, but stage doesn't match Ready — the
# two-factor check (D1) must reject it, and this is a plain hold, not a
# missing-manifest warning.
test_reapprove_manifest_wrong_stage_gate_stops() {
  _setup
  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Review" >/dev/null

  REPOS_ROOT="$repos_root" _gate_reapprove
  local rc=$?

  local manifest_missing revoked
  manifest_missing=$(grep 'MANIFEST_MISSING' "$LOG_FILE" 2>/dev/null || true)
  revoked=$(grep 'APPROVAL_REVOKED' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  [ -n "$revoked" ] || {
    echo "expected APPROVAL_REVOKED gate-stop for approved-but-wrong-stage"
    return 1
  }
  [ -z "$manifest_missing" ] || {
    echo "a manifest that exists but has the wrong stage must not warn MANIFEST_MISSING"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Outbox release-pairing (tracker-inbound-approval, Track B Phase B4)
# gate-hold-intake spec: "Every approval-type hold-clearing path emits a
# matching release event" — Check 5's policy auto-approve and Check
# 2.8c/4's manual-mode override must call _gate_emit_released with the
# correct provenance, matching the reapprove path's pre-existing behavior.
# ═══════════════════════════════════════════════════════════════════════════════

# 42. Check 5 (simple + auto) auto-approve emits gate-released with policy provenance
test_check5_auto_approve_emits_released_policy() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"

  _gate_entry
  local rc=$?

  local emit_calls
  emit_calls=$(cat "${_ws}/emit-calls.log" 2>/dev/null || true)
  local flow_calls
  flow_calls=$(cat "$_flow_log" 2>/dev/null || true)

  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
  grep -q 'emit_event|.*|gate-released|{"provenance":"policy"}' <<<"$emit_calls" || {
    echo "expected emit_event gate-released with policy provenance, got: $emit_calls"
    return 1
  }
  grep -q -- "--provenance policy" <<<"$flow_calls" || {
    echo "expected flow.sh human-approve called with --provenance policy, got: $flow_calls"
    return 1
  }
}

# 43. Check 2.8c (complex + manual + manifest approved+staged) override emits gate-released with human provenance
test_check28c_manual_override_emits_released_human() {
  _setup
  _scaffold_exec_done "complex" "manual" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  local emit_calls
  emit_calls=$(cat "${_ws}/emit-calls.log" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
  grep -q 'emit_event|.*|gate-released|{"provenance":"human"}' <<<"$emit_calls" || {
    echo "expected emit_event gate-released with human provenance, got: $emit_calls"
    return 1
  }
}

# 44. Check 4 (simple + manual + manifest approved+staged) override emits gate-released with human provenance
test_check4_manual_override_emits_released_human() {
  _setup
  _scaffold_exec_done "simple" "manual" "simple-fix" "${_ws}/${_tid}--test/simple-fix.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  local emit_calls
  emit_calls=$(cat "${_ws}/emit-calls.log" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0, got $rc"
    return 1
  }
  grep -q 'emit_event|.*|gate-released|{"provenance":"human"}' <<<"$emit_calls" || {
    echo "expected emit_event gate-released with human provenance, got: $emit_calls"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Approval decision reads are manifest-only, no tracker fallback
# (tracker-approval-by-script). Supersedes the B4-era "approval-decision
# reads stay live" pin below — that was this exact guard's opposite: B4
# deliberately left Checks 2.8b/2.8c/4/reapprove on a live Linear read and
# pinned a test proving a manifest approved=true could never override it.
# This change flips the authority: the manifest is the sole approval
# decision (local-approval-authority spec), so these tests now pin the two-
# factor check (D1: approved AND staged) and the missing-manifest-vs-
# field-absent distinction (D3) instead.
# ═══════════════════════════════════════════════════════════════════════════════

_scaffold_approved_no_stage_manifest() {
  local repos_root="$1"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  # Force Check 2.7's planned-ticket branch onto its live-label path (no
  # "planned" label in _fake_issue here) — this manifest exists only to
  # probe approval-decision reads, not to exercise the planned-ticket flow.
  _fake_manifest_exists_override="false"
}

# 45. Check 2.8b: approved=true + stage=Ready → passes, no live tracker read
# (the default _fake_issue below carries no "approved" label at all).
test_check28b_manifest_approved_and_staged_passes() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] || {
    echo "expected exit 0 (Check 2.8b auto-approve from manifest alone), got $rc"
    return 1
  }
}

# human-cost-evidence D1: Check 2.8b's pass on a person's approval records a
# release, once per approval, and changes neither the exit code nor the log.
test_check28b_emits_released_human_once_per_approval() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root rc1=0 rc2=0
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry || rc1=$?
  local after_first after_second done_lines
  after_first=$(grep -c '|gate-released|' "${_ws}/emit-calls.log" 2>/dev/null || true)
  REPOS_ROOT="$repos_root" _gate_entry || rc2=$?
  after_second=$(grep -c '|gate-released|' "${_ws}/emit-calls.log" 2>/dev/null || true)
  local emit_calls
  emit_calls=$(cat "${_ws}/emit-calls.log" 2>/dev/null || true)
  done_lines=$(grep -c '|GATE|gate|done|auto-approved (complex + semi-auto + approved)$' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] || {
    echo "expected exit 0 twice, got $rc1 and $rc2"
    return 1
  }
  [ "$after_first" = "1" ] && [ "$after_second" = "1" ] || {
    echo "expected one gate-released after each run, got $after_first then $after_second: $emit_calls"
    return 1
  }
  grep -qE '^emit_event\|CRE-47\|gate-released\|\{"provenance":"human"\}\|idem=CRE-47:gate-released:[0-9a-f]{12}:[0-9TZ:-]+$' <<<"$emit_calls" || {
    echo "expected a human release keyed on the approval, got: $emit_calls"
    return 1
  }
  [ "$done_lines" = "2" ] || {
    echo "expected the unchanged GATE|gate|done line once per run, got $done_lines"
    return 1
  }
}

# A new approval of the same ticket is a new release: the key follows
# approved_plan.recorded_at, not the ticket.
test_check28b_new_approval_emits_a_new_release() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root mp count
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry || true
  # A second approval one day later (set by hand: two real ones in one test
  # would share a second).
  mp=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "$_tid")
  jq '.approved_plan.recorded_at = "2030-01-02T03:04:05Z"' "$mp" >"$mp.tmp" && mv "$mp.tmp" "$mp"
  REPOS_ROOT="$repos_root" _gate_entry || true
  count=$(grep -c '|gate-released|' "${_ws}/emit-calls.log" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$count" = "2" ] || {
    echo "expected two releases for two approvals, got $count"
    return 1
  }
}

# A policy approval (the pipeline's own) never stands in for a person's:
# a complex ticket in any mode, and a simple ticket in manual mode, hold.
# _policy_approved_entry <complexity> <autonomy> <artifact type> <artifact>
_policy_approved_entry() {
  _setup
  _scaffold_exec_done "$1" "$2" "$3" "${_ws}/$4"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'
  local repos_root rc=0
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "policy" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  REPOS_ROOT="$repos_root" _gate_entry || rc=$?
  local emit_calls
  emit_calls=$(cat "${_ws}/emit-calls.log" 2>/dev/null || true)
  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 1 ] || {
    echo "$1/$2 with a policy approval: expected a hold (exit 1), got $rc"
    return 1
  }
  ! grep -q 'gate-released' <<<"$emit_calls" || {
    echo "$1/$2 with a policy approval: a gate-released event was emitted: $emit_calls"
    return 1
  }
}
# Re-scoped to semi-auto by auto-mode-no-complexity-hold; the auto twin is
# test_auto_policy_already_approved_writes_no_second_approval.
test_check28b_policy_approval_does_not_pass_complex() {
  _policy_approved_entry complex semi-auto openspec openspec-change.md
}
test_check28c_policy_approval_does_not_pass_complex_manual() {
  _policy_approved_entry complex manual openspec openspec-change.md
}
test_check4_policy_approval_does_not_pass_manual() {
  _policy_approved_entry simple manual simple-fix simple-fix.md
}

# ═══════════════════════════════════════════════════════════════════════════════
# --mode implement: ticket-implement Step 1's guard is the entry gate's rule
# ═══════════════════════════════════════════════════════════════════════════════
# A bare `approved` is not enough where the work starts: an agent could
# policy-approve a complex ticket and invoke /ticket-implement directly,
# skipping the router's entry gate.

# _implement_auth <complexity> <autonomy> <provenance|none> <stage> [prior-implement]
# Prints the mode's output; returns its exit code.
_implement_auth() {
  _setup
  _scaffold_exec_done "$1" "$2" "simple-fix" "${_ws}/${_tid}--test/simple-fix.md"
  [ "${5:-}" != "prior-implement" ] || _plog_raw "IMPLEMENT" "implement" "done" "Smooth"
  local repos_root rc=0 out
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  [ "$3" = "none" ] || REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "$3" >/dev/null
  [ "$3" != "human" ] || _bind_plan "$repos_root"
  [ -z "$4" ] || REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "$4" >/dev/null
  local log_before
  log_before=$(cat "$LOG_FILE")
  out=$(REPOS_ROOT="$repos_root" _gate_implement) || rc=$?
  # Read-only: no log line, no flow.sh call, no event.
  [ "$log_before" = "$(cat "$LOG_FILE")" ] && [ ! -s "$_flow_log" ] && [ ! -s "${_ws}/emit-calls.log" ] || rc=99
  rm -rf "$repos_root"
  _teardown
  echo "$out"
  return "$rc"
}
_implement_refused() {
  local out rc=0
  out=$(_implement_auth "$@") || rc=$?
  [ "$rc" -eq 1 ] && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" && grep -q '^REASON=' <<<"$out" || {
    echo "implement $*: expected a refusal (exit 1, IMPLEMENT_AUTH=none), got rc=$rc out=$out"
    return 1
  }
}
_implement_allowed() {
  local out rc=0
  out=$(_implement_auth "$@") || rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "IMPLEMENT_AUTH=approved" ] || {
    echo "implement $*: expected IMPLEMENT_AUTH=approved (exit 0), got rc=$rc out=$out"
    return 1
  }
}

# The gap: complex + policy approval + Ready, no router.
# Re-scoped to semi-auto and manual by auto-mode-no-complexity-hold; the auto
# twin is test_implement_policy_approval_passes_complex_auto.
test_implement_policy_approval_refused_for_complex() {
  _implement_refused complex semi-auto policy Ready &&
    _implement_refused complex manual policy Ready
}
test_implement_policy_approval_passes_complex_auto() {
  _implement_allowed complex auto policy Ready
}
test_implement_policy_approval_refused_in_manual_mode() {
  _implement_refused simple manual policy Ready
}
test_implement_refusal_names_the_terminal_command() {
  local out
  out=$(_implement_auth complex semi-auto policy Ready) || true
  grep -q "bash ~/.claude/skills/ticket-approve/approve.sh ${_tid:-CRE-47}" <<<"$out" &&
    ! grep -qE '(^|[^s])/ticket-approve' <<<"$out"
}
test_implement_human_approval_passes_everywhere() {
  _implement_allowed complex auto human Ready &&
    _implement_allowed complex manual human Ready &&
    _implement_allowed simple manual human Ready &&
    _implement_allowed simple auto human Ready
}
# Simple auto-approved tickets are not stranded.
test_implement_policy_approval_passes_simple_auto() {
  _implement_allowed simple auto policy Ready &&
    _implement_allowed simple semi-auto policy Ready
}
test_implement_unapproved_or_unstaged_refused() {
  _implement_refused simple auto none Ready &&
    _implement_refused complex auto none Ready &&
    _implement_refused complex auto human Approve &&
    _implement_refused simple auto policy ""
}
# ── Control facts (control-recorded-facts slice 3) ─────────────────────────
# _cf_facts <dir> [NAME=value...]: a facts file for the ticket, state ok.
_cf_facts() {
  local d="$1"
  shift
  mkdir -p "$d"
  {
    printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\n'
    printf '%s\n' "$@"
  } >"$d/${_tid:-CRE-47}.facts"
}
# T52: a policy approval written into the manifest alone is refused at
# implement when fleetd's facts record no approval; recorded, it passes.
test_cf_implement_policy_needs_fleetd_s_record() {
  local d rc=0 out
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=simple
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _implement_auth simple auto policy Ready) || rc=$?
  [ "$rc" -eq 1 ] && grep -q '^REASON=CONTROL_APPROVAL_MISSING' <<<"$out" || {
    echo "unrecorded: rc=$rc out=$out"
    rm -rf "$d"
    return 1
  }
  # Recorded with no plan version (review of #1002: fail closed). The pass
  # with a matching version is test_cf_implement_policy_for_this_plan_version_passes.
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=simple CONTROL_APPROVAL=policy
  rc=0
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _implement_auth simple auto policy Ready) || rc=$?
  rm -rf "$d"
  [ "$rc" -eq 1 ] && grep -q '^REASON=CONTROL_APPROVAL_STALE' <<<"$out" || {
    echo "recorded, no version: rc=$rc out=$out"
    return 1
  }
}
# T52 ("call the policy trigger" → "only fleetd's decision counts"): a fleetd
# worker runs the real `flow.sh human-approve --provenance policy`. flow.sh
# does not refuse it (a policy approval is not a person-only trigger; the
# pipeline's own auto-approve uses it) and writes the manifest. What T52
# rests on is the implement gate: with the flag on (a facts file) and no
# CONTROL_APPROVAL from fleetd, that approval does not count. With no facts
# file (flag off) the same approval passes, so the facts are what refuse.
_t52_worker_policy_then_implement() {
  # $1: facts dir ("" = flag off). Prints the gate's output and rc=<n>.
  local facts_dir="$1" repos_root rc=0 frc=0 out
  _setup
  _scaffold_exec_done simple auto simple-fix "${_ws}/${_tid}--test/simple-fix.md"
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" Approve >/dev/null
  # The worker context fleetd gives a phase worker: its pid and generation,
  # the facts dir (flag on), no terminal.
  (cd "$_ws" && env FLEET_WORKER_PID=$$ FLEET_GENERATION=3 FLEET_STATE_DIR="$_ws" \
    ${facts_dir:+FLEET_CONTROL_FACTS_DIR="$facts_dir"} \
    FLEET_BOARD_DRIVERS=none CLAUDE_SKILLS_LIB="$LIB_DIR" FLEET_PIPELINE_LOG_DIR="$_ws" \
    TICKET_FLOW_LOCK_DIR="$_ws" REPOS_ROOT="$repos_root" LOG_FILE="$LOG_FILE" \
    setsid -w bash "$LIB_DIR/../skills/ticket-flow/flow.sh" "$_tid" human-approve \
    --provenance policy --generation 3 </dev/null >/dev/null 2>&1) || frc=$?
  echo "flow_rc=$frc"
  local mf
  mf=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "$_tid" 2>/dev/null) || mf=""
  echo "manifest=$(jq -r '"\(.approved)/\(.approval_provenance)/\(.stage)"' "$mf" 2>/dev/null)"
  if [ -n "$facts_dir" ]; then
    out=$(REPOS_ROOT="$repos_root" FLEET_CONTROL_FACTS_DIR="$facts_dir" _GC_FACTS_INIT=0 _gate_implement) || rc=$?
  else
    out=$(REPOS_ROOT="$repos_root" _GC_FACTS_INIT=0 _gate_implement) || rc=$?
  fi
  echo "$out"
  echo "rc=$rc"
  rm -rf "$repos_root"
  _teardown
}
test_t52_worker_policy_trigger_does_not_count_without_fleetd() {
  local d out
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=simple
  out=$(_t52_worker_policy_then_implement "$d")
  rm -rf "$d"
  # The worker's call is applied: the manifest holds a policy approval.
  grep -qx 'flow_rc=0' <<<"$out" && grep -qx 'manifest=true/policy/Ready' <<<"$out" || {
    echo "worker policy trigger not applied as expected: $out"
    return 1
  }
  # It does not count: the implement gate refuses without fleetd's record.
  grep -qx 'rc=1' <<<"$out" && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" &&
    grep -q '^REASON=CONTROL_APPROVAL_MISSING' <<<"$out" || {
    echo "flag on: a worker's policy approval counted: $out"
    return 1
  }
  # Flag off: the same worker approval passes (today's rule).
  out=$(_t52_worker_policy_then_implement "")
  grep -qx 'manifest=true/policy/Ready' <<<"$out" && grep -qx 'rc=0' <<<"$out" &&
    grep -qx 'IMPLEMENT_AUTH=approved' <<<"$out" || {
    echo "flag off control: $out"
    return 1
  }
}
# A missing facts file (or none asked for) is today's rule.
test_cf_implement_missing_facts_is_today() {
  local d
  d=$(mktemp -d)
  FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _implement_allowed simple auto policy Ready
  local rc=$?
  rm -rf "$d"
  [ "$rc" -eq 0 ] && _GC_FACTS_INIT=0 _implement_allowed simple auto policy Ready
}
# A person's approval keeps today's rule (the plan binding).
test_cf_implement_human_unchanged() {
  local d rc
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=complex
  FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _implement_allowed complex manual human Ready
  rc=$?
  rm -rf "$d"
  return $rc
}
# The class fleetd recorded wins when stricter; an empty class stays empty.
test_cf_class_only_tightens() {
  local d out
  d=$(mktemp -d)
  _setup
  _cf_facts "$d" CONTROL_CLASS=complex
  _fake_complexity=simple
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _get_complexity 2>/dev/null)
  [ "$out" = complex ] || {
    echo "simple+complex: $out"
    return 1
  }
  _fake_complexity=""
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _get_complexity 2>/dev/null)
  [ -z "$out" ] || {
    echo "empty+complex: $out"
    return 1
  }
  _cf_facts "$d" CONTROL_CLASS=simple
  _fake_complexity=complex
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _get_complexity 2>/dev/null)
  [ "$out" = complex ] || return 1
  _fake_complexity=simple
  out=$(_GC_FACTS_INIT=0 _get_complexity 2>/dev/null)
  _teardown
  rm -rf "$d"
  [ "$out" = simple ]
}
# S6: the name set and an older synced lib with no control-facts.sh: today's
# rule plus one stderr line; nothing with the name unset.
test_cf_old_lib_says_one_line() {
  local d err err_off
  d=$(mktemp -d)
  cp -R "$LIB_DIR" "$d/lib"
  rm -f "$d/lib/control-facts.sh"
  err=$(cd "$d" && FLEET_CONTROL_FACTS_DIR="$d/facts" CLAUDE_SKILLS_LIB="$d/lib" REPOS_ROOT="$d" \
    bash "$d/lib/gate-check.sh" CFO-1 - - --mode implement 2>&1 >/dev/null) || true
  err_off=$(cd "$d" && env -u FLEET_CONTROL_FACTS_DIR CLAUDE_SKILLS_LIB="$d/lib" REPOS_ROOT="$d" \
    bash "$d/lib/gate-check.sh" CFO-1 - - --mode implement 2>&1 >/dev/null) || true
  rm -rf "$d"
  [ "$(grep -c 'control-facts.sh was not found' <<<"$err")" -eq 1 ] &&
    ! grep -q 'control-facts' <<<"$err_off" || {
    echo "on: $err"
    echo "off: $err_off"
    return 1
  }
}
# ── Control facts, slice 4b: unreleased questions and the plan's version ───
_CF_KEYS="0123456789ab,ba9876543210"
# Entry gate: CONTROL_OPEN_UNRELEASED above 0 holds for a person in auto
# mode even over a person's approval bound to the plan; the gate writes
# questions_unreleased into the manifest and emits the open-question reason.
test_cf_entry_unreleased_holds_over_human_approval() {
  local d out
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=complex CONTROL_APPROVAL=human \
    CONTROL_OPEN_UNRELEASED=2 "CONTROL_OPEN_KEYS=$_CF_KEYS"
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _auto_entry complex human)
  rm -rf "$d"
  _auto_held "$out" open-human-questions "2 open [needs-human] question(s) not yet released by a person" &&
    grep -qF 'bash ~/.claude/skills/ticket-approve/approve.sh CRE-47. An approval made while a worker ran does not release a question, and an approval recorded before this release step needs approve.sh once more.' <<<"$out" &&
    grep -q '^MANIFEST=.*"questions_unreleased":2' <<<"$out" &&
    grep -q '^MANIFEST=.*"approval_provenance":"human"' <<<"$out" &&
    [ "$(_auto_flow_calls "$out")" = "0" ] || {
    echo "auto, human approval, unreleased=2: expected a hold, got: $out"
    return 1
  }
}
# The same in semi-auto (simple, which would pass by policy) and manual.
test_cf_entry_unreleased_holds_every_mode() {
  local d out au
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_CLASS=simple CONTROL_OPEN_UNRELEASED=1 CONTROL_OPEN_KEYS=0123456789ab
  for au in semi-auto manual; do
    out=$(
      _setup
      _scaffold_exec_done simple "$au" simple-fix "${_ws}/simple-fix.md"
      _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'
      _fake_manifest_exists_override="false"
      write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
      rc=0
      FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _gate_entry >/dev/null 2>&1 || rc=$?
      printf '%s|%s\n' "$rc" "$(cat "$LOG_FILE")"
      cat "${_ws}/emit-calls.log" 2>/dev/null || true
      cat "$_flow_log"
      printf 'MANIFEST=%s\n' "$(jq -c . "$(get_ticket_manifest_path "$_tid")")"
      _teardown
    )
    _auto_held "$out" open-human-questions "1 open [needs-human] question(s) not yet released" &&
      grep -q '^MANIFEST=.*"questions_unreleased":1' <<<"$out" &&
      [ "$(_auto_flow_calls "$out")" = "0" ] || {
      rm -rf "$d"
      echo "$au: expected a hold, got: $out"
      return 1
    }
  done
  rm -rf "$d"
}
# A count of 0 (and a malformed count) is today's rule: auto passes on a
# person's approval, no questions_unreleased written.
test_cf_entry_unreleased_zero_is_today() {
  local d out v
  d=$(mktemp -d)
  for v in 0 "" x -1; do
    _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=complex CONTROL_APPROVAL=human "CONTROL_OPEN_UNRELEASED=$v"
    out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _auto_entry complex human)
    _auto_passed "$out" complex human 0 && ! grep -q 'questions_unreleased' <<<"$out" || {
      rm -rf "$d"
      echo "unreleased='$v': expected today's pass, got: $out"
      return 1
    }
  done
  rm -rf "$d"
}
# Reapprove: held with the reapprove reason gate_hold.py probes with
# --mode reapprove, over a person's approval of the amended plan.
test_cf_reapprove_unreleased_holds() {
  local d out
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=complex CONTROL_OPEN_UNRELEASED=3 "CONTROL_OPEN_KEYS=$_CF_KEYS"
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _reapprove_case complex auto human)
  [ "${out%%|*}" = "1" ] &&
    grep -qF '|GATE|reapprove|fail|held: 3 open [needs-human] question(s) not yet released by a person' <<<"$out" &&
    grep -q 'gate-held|{"reason":"reapprove-needs-human"}' <<<"$out" &&
    ! grep -q 'gate-released' <<<"$out" &&
    ! grep -q '|GATE|reapprove|done|' <<<"$out" &&
    ! grep -q 'PASS' <<<"${out##*|}" || {
    rm -rf "$d"
    echo "reapprove, unreleased=3: expected a hold, got: $out"
    return 1
  }
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=complex CONTROL_OPEN_UNRELEASED=0
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _reapprove_case complex auto human)
  rm -rf "$d"
  [ "${out%%|*}" = "0" ] && grep -q '|GATE|reapprove|done|' <<<"$out" || {
    echo "reapprove, unreleased=0: expected today's pass, got: $out"
    return 1
  }
}
# The reapprove hold writes questions_unreleased too.
test_cf_reapprove_unreleased_writes_the_count() {
  local d mp
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_OPEN_UNRELEASED=4
  _setup
  _scaffold_exec_done complex auto simple-fix "${_ws}/${_tid}--test/simple-fix.md"
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  set_ticket_approval "$_tid" true policy >/dev/null
  set_ticket_stage "$_tid" Ready >/dev/null
  FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _gate_reapprove >/dev/null 2>&1 || true
  mp=$(get_ticket_manifest_path "$_tid")
  local n
  n=$(jq -r '.questions_unreleased // "absent"' "$mp")
  _teardown
  rm -rf "$d"
  [ "$n" = 4 ] || {
    echo "questions_unreleased=$n"
    return 1
  }
}
# Implement: refused with CONTROL_QUESTIONS_UNRELEASED over a person's and
# a recorded policy approval; read-only (no manifest write here).
test_cf_implement_unreleased_refused() {
  local d out rc=0
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=complex CONTROL_APPROVAL=human CONTROL_OPEN_UNRELEASED=1
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _implement_auth complex auto human Ready) || rc=$?
  [ "$rc" -eq 1 ] && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" &&
    grep -qF 'REASON=CONTROL_QUESTIONS_UNRELEASED — held: 1 open [needs-human] question(s) not yet released by a person' <<<"$out" || {
    rm -rf "$d"
    echo "human: rc=$rc out=$out"
    return 1
  }
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=simple CONTROL_APPROVAL=policy CONTROL_OPEN_UNRELEASED=2
  rc=0
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _implement_auth simple auto policy Ready) || rc=$?
  [ "$rc" -eq 1 ] && grep -q '^REASON=CONTROL_QUESTIONS_UNRELEASED' <<<"$out" || {
    rm -rf "$d"
    echo "policy: rc=$rc out=$out"
    return 1
  }
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=complex CONTROL_APPROVAL=human CONTROL_OPEN_UNRELEASED=0
  FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _implement_allowed complex auto human Ready
  rc=$?
  rm -rf "$d"
  return $rc
}
# Task 4.4b. _cf_implement_version <equal|stale|missing|human>: a simple
# auto ticket with a policy approval at Ready that fleetd recorded for the
# plan's plan-v1 id (equal), another id (stale), with no helper to compute
# the id (missing), or fleetd's approval `human` with another id (human: not
# compared). Prints the output, then `rc=<n>` and the stderr lines.
_cf_implement_version() {
  local how="$1" d id out rc=0 err
  d=$(mktemp -d)
  (
    _setup
    _scaffold_exec_done simple auto simple-fix "${_ws}/${_tid}--test/simple-fix.md"
    printf '# Plan\n- [ ] step one\n' >"${_ws}/${_tid}--test/simple-fix.md"
    export REPOS_ROOT="$_ws"
    write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
    set_ticket_approval "$_tid" true policy >/dev/null
    set_ticket_stage "$_tid" Ready >/dev/null
    local fc
    fc="$(cd "$LIB_DIR/../.." && pwd)/fleet-controller"
    id=$(python3 "$fc/fleetd/terminal_decision.py" plan-id --ticket "$_tid" --repos-root "$_ws" | sed -n 's/^CONTENT_ID=//p')
    [ -n "$id" ] || {
      echo "no plan id"
      exit 1
    }
    case "$how" in
    equal | deep) _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=simple CONTROL_APPROVAL=policy "CONTROL_APPROVAL_CONTENT_ID=$id" ;;
    stale | missing) _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=simple CONTROL_APPROVAL=policy "CONTROL_APPROVAL_CONTENT_ID=plan-v1:0000000000000000000000000000000000000000000000000000000000000000" ;;
    human) _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=simple CONTROL_APPROVAL=human-observed "CONTROL_APPROVAL_CONTENT_ID=plan-v1:00000000" ;;
    esac
    if [ "$how" = deep ]; then
      # The ticket folder below terminal_decision's depth-2 lookup under
      # REPOS_ROOT, found by the gate from its working directory (S5 of the
      # review of #1002): the gate passes the folder it resolved, so the id
      # is still computed. The facts file's id is written by hand here:
      # fleetd's own lookup (facts.plan_sources, the same depth 2) finds no
      # plan for this folder, so in a real run fleetd records the policy
      # approval with no id and the gate refuses (R2-2, a known limit in
      # fleet-controller/docs/control-recorded-facts.md).
      mkdir -p "$_ws/a/b/c"
      mv "${_ws}/${_tid}--test" "$_ws/a/b/c/"
      python3 "$fc/fleetd/terminal_decision.py" plan-id --ticket "$_tid" --repos-root "$_ws" >/dev/null 2>&1 &&
        echo "fleetd's own lookup found it" >&2
      cd "$_ws/a/b" || exit 1
      # shellcheck disable=SC2317
      resolve_ticket_dir() { echo "${_ws}/a/b/c/${1}--test"; }
    fi
    if [ "$how" = missing ]; then
      plugin_root() { return 1; }
    else
      # shellcheck disable=SC2317
      plugin_root() { printf '%s\n' "$fc"; }
    fi
    out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _gate_implement 2>"$d/err") || rc=$?
    err=$(cat "$d/err")
    printf '%s\nrc=%s\n%s\n' "$out" "$rc" "$err"
    _teardown
  )
  rm -rf "$d"
}
test_cf_implement_policy_for_another_plan_version_refused() {
  local out
  out=$(_cf_implement_version stale)
  grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" && grep -qx 'rc=1' <<<"$out" &&
    grep -q "^REASON=CONTROL_APPROVAL_STALE — fleetd's policy approval is for another version of the plan" <<<"$out" || {
    echo "stale: $out"
    return 1
  }
}
test_cf_implement_policy_for_this_plan_version_passes() {
  local out
  out=$(_cf_implement_version equal)
  grep -qx 'IMPLEMENT_AUTH=approved' <<<"$out" && grep -qx 'rc=0' <<<"$out" || {
    echo "equal: $out"
    return 1
  }
}
test_cf_implement_gate_computes_the_id_of_a_deep_folder_it_resolved() {
  local out
  out=$(_cf_implement_version deep)
  grep -qx 'IMPLEMENT_AUTH=approved' <<<"$out" && grep -qx 'rc=0' <<<"$out" &&
    ! grep -q "fleetd's own lookup found it" <<<"$out" || {
    echo "deep: $out"
    return 1
  }
}
test_cf_implement_no_helper_refuses_with_one_line() {
  local out
  out=$(_cf_implement_version missing)
  grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" && grep -qx 'rc=1' <<<"$out" &&
    grep -q '^REASON=CONTROL_APPROVAL_STALE' <<<"$out" &&
    [ "$(grep -c "gate-check: fleetd's plan id helper" <<<"$out")" = 1 ] || {
    echo "missing: $out"
    return 1
  }
}
test_cf_implement_human_observed_not_compared() {
  local out
  out=$(_cf_implement_version human)
  grep -qx 'IMPLEMENT_AUTH=approved' <<<"$out" && grep -qx 'rc=0' <<<"$out" &&
    ! grep -q "plan id helper" <<<"$out" || {
    echo "human-observed: $out"
    return 1
  }
}
# The gate script run as a process under `set -u` with the slice 4b names
# unset: today's answers.
test_cf_gate_unset_names_under_nounset() {
  local d rc=0 out
  d=$(mktemp -d)
  out=$(cd "$d" && env -u FLEET_CONTROL_FACTS_DIR -u CONTROL_OPEN_UNRELEASED -u CONTROL_OPEN_KEYS REPOS_ROOT="$d" \
    bash -u "$LIB_DIR/gate-check.sh" CFO-1 - - --mode implement 2>&1) || rc=$?
  rm -rf "$d"
  [ "$rc" -eq 1 ] && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" && ! grep -qi 'unbound' <<<"$out" || {
    echo "rc=$rc out=$out"
    return 1
  }
}

# GitHub #820: ticket-pr-iterate's policy re-approval after a first
# implementation is no exception: a ticket that needs a person is refused,
# as the reapprove gate holds it; a simple auto ticket still goes on.
test_implement_policy_rework_after_prior_implementation_refused() {
  _implement_refused complex semi-auto policy Ready prior-implement &&
    _implement_refused simple manual policy Ready prior-implement &&
    _implement_refused complex auto none Ready prior-implement &&
    _implement_refused complex semi-auto none Ready prior-implement &&
    _implement_allowed simple auto policy Ready prior-implement &&
    _implement_allowed complex auto human Ready prior-implement &&
    _implement_allowed complex semi-auto human Ready prior-implement
}
# The auto twin (auto-mode-no-complexity-hold D4): the rework loop of a
# complex ticket does not wait for a person in auto mode.
test_implement_policy_rework_after_prior_implementation_passes_complex_auto() {
  _implement_allowed complex auto policy Ready prior-implement
}
# An open [needs-human] question makes a simple auto ticket a person's too
# (Check 5a), and an unreadable complexity is never read as simple.
test_implement_open_question_and_unreadable_complexity_need_a_person() {
  local out rc=0
  out=$(
    get_open_needs_human_count() { echo 1; }
    _implement_auth simple auto policy Ready
  ) || rc=$?
  [ "$rc" -eq 1 ] || {
    echo "open needs-human question + policy: expected refusal, got rc=$rc out=$out"
    return 1
  }
  # _scaffold_exec_done defaults an empty complexity to simple, so the
  # empty case itself is pinned by test_approval_need_rule.
  _implement_refused unreadable auto policy Ready
}
# One rule: for every complexity/autonomy pair the entry gate and the
# implement guard agree on a policy approval — where the entry gate does not
# pass it, the implement guard refuses it, and the other way round.
test_implement_agrees_with_entry_gate_on_policy_approvals() {
  local _cx _au entry_rc impl_rc artifact type
  for _cx in simple complex; do
    for _au in auto semi-auto manual; do
      type="simple-fix" artifact="simple-fix.md"
      [ "$_cx" = "simple" ] || { type="openspec" artifact="openspec-change.md"; }
      entry_rc=0
      _policy_approved_entry "$_cx" "$_au" "$type" "$artifact" >/dev/null 2>&1 || entry_rc=$?
      impl_rc=0
      _implement_auth "$_cx" "$_au" policy Ready >/dev/null 2>&1 || impl_rc=$?
      # _policy_approved_entry returns 0 when the entry gate HELD.
      if [ "$entry_rc" -eq 0 ] && [ "$impl_rc" -ne 1 ]; then
        echo "$_cx/$_au: entry gate holds a policy approval but implement returned $impl_rc"
        return 1
      fi
      if [ "$entry_rc" -ne 0 ] && [ "$impl_rc" -ne 0 ]; then
        echo "$_cx/$_au: entry gate passes a policy approval but implement returned $impl_rc"
        return 1
      fi
    done
  done
}
# The D2 table of auto-mode-no-complexity-hold. The one row that changed is
# `complex auto 0` (was human, now policy); `complex semi-auto 0` keeps the
# old answer.
test_approval_need_rule() {
  [ "$(_gate_approval_need simple auto 0)" = "policy" ] &&
    [ "$(_gate_approval_need simple semi-auto)" = "policy" ] &&
    [ "$(_gate_approval_need simple auto 2)" = "human" ] &&
    [ "$(_gate_approval_need simple auto x)" = "human" ] &&
    [ "$(_gate_approval_need simple manual 0)" = "human" ] &&
    [ "$(_gate_approval_need complex auto 0)" = "policy" ] &&
    [ "$(_gate_approval_need complex auto)" = "policy" ] &&
    [ "$(_gate_approval_need complex auto 1)" = "human" ] &&
    [ "$(_gate_approval_need complex auto unreadable)" = "human" ] &&
    [ "$(_gate_approval_need complex semi-auto 0)" = "human" ] &&
    [ "$(_gate_approval_need complex manual 0)" = "human" ] &&
    [ "$(_gate_approval_need simple semi-auto 0)" = "policy" ] &&
    [ "$(_gate_approval_need simple semi-auto 1)" = "human" ] &&
    [ "$(_gate_approval_need "" auto 0)" = "human" ] &&
    [ "$(_gate_approval_need openspec auto 0)" = "human" ] &&
    [ "$(_gate_approval_need simple "" 0)" = "human" ] &&
    [ "$(_gate_approval_need complex "" 0)" = "human" ] &&
    [ "$(_gate_approval_need complex AUTO 0)" = "human" ]
}
# The CLI ticket-implement Step 1 runs: `gate-check.sh <ID> - - --mode
# implement`, as its own process, log found through TAP_LOG, no heartbeat.
test_implement_mode_cli() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  local repos_root rc=0 out td
  repos_root=$(mktemp -d)
  td="${_ws}/${_tid}--test"
  printf '## Complexity\n**Score:** complex\n' >"$td/notes.md"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "policy" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  out=$(cd "$_ws" && REPOS_ROOT="$repos_root" CLAUDE_SKILLS_LIB="$LIB_DIR" TAP_LOG="$LOG_FILE" \
    bash "$LIB_DIR/gate-check.sh" "$_tid" - - --mode implement 2>&1) || rc=$?
  local ok=0
  [ "$rc" -eq 1 ] && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" || {
    echo "cli, complex + policy: expected exit 1 IMPLEMENT_AUTH=none, got rc=$rc out=$out"
    ok=1
  }
  [ ! -e "$HB_LOG_FILE" ] || {
    echo "cli wrote a heartbeat log"
    ok=1
  }
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$repos_root"
  rc=0
  out=$(cd "$_ws" && REPOS_ROOT="$repos_root" CLAUDE_SKILLS_LIB="$LIB_DIR" TAP_LOG="$LOG_FILE" \
    bash "$LIB_DIR/gate-check.sh" "$_tid" - - --mode implement 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "IMPLEMENT_AUTH=approved" ] || {
    echo "cli, complex + human: expected exit 0 IMPLEMENT_AUTH=approved, got rc=$rc out=$out"
    ok=1
  }
  rm -rf "$repos_root"
  _teardown
  return $ok
}
# ticket-implement Step 1 calls the script and no longer reads `approved`
# itself.
test_implement_skill_step1_calls_gate_check() {
  local skill="$LIB_DIR/../skills/ticket-implement/SKILL.md" block
  block=$(sed -n '/^## Step 1 /,/^## Step 2/p' "$skill")
  grep -qF 'bash ~/.claude/skills/lib/gate-check.sh "{TICKET-ID}" - - --mode implement' <<<"$block" &&
    grep -q 'IMPLEMENT_AUTH=approved' <<<"$block" &&
    ! grep -q 'get_ticket_manifest_field' <<<"$block" &&
    ! grep -q '/ticket-approve' <<<"$block"
}

# 46. Check 2.8b: approved=true but no stage → two-factor check holds (D1)
test_check28b_approved_without_stage_holds() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec-change.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  _scaffold_approved_no_stage_manifest "$repos_root"

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  local manifest_missing
  manifest_missing=$(grep 'MANIFEST_MISSING' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held: complex ticket) — approved without a matching stage must hold (Check 2.8b), got $rc"
    return 1
  }
  [ -z "$manifest_missing" ] || {
    echo "a manifest that exists but lacks a matching stage must not warn MANIFEST_MISSING"
    return 1
  }
}

# 47. Check 2.8c: approved=true but no stage → holds
test_check28c_approved_without_stage_holds() {
  _setup
  _scaffold_exec_done "complex" "manual" "openspec" "${_ws}/openspec-change.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  _scaffold_approved_no_stage_manifest "$repos_root"

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held: complex ticket) — approved without a matching stage must hold (Check 2.8c), got $rc"
    return 1
  }
}

# 48. Check 4: approved=true but no stage → holds
test_check4_approved_without_stage_holds() {
  _setup
  _scaffold_exec_done "simple" "manual" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  _scaffold_approved_no_stage_manifest "$repos_root"

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held: manual mode) — approved without a matching stage must hold (Check 4), got $rc"
    return 1
  }
}

# 49. Check 2.8b: a hand-applied live "approved" label with no manifest at
# all does not approve (local-approval-authority spec: "A hand-applied
# tracker label does not approve") — and the missing manifest warns.
test_check28b_live_label_ignored_manifest_missing_warns() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec-change.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Ready"},"labels":{"nodes":[{"name":"approved"},{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  # No manifest written at all.

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  local manifest_missing
  manifest_missing=$(grep 'MANIFEST_MISSING' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held: complex ticket) — a hand-applied live label must not approve, got $rc"
    return 1
  }
  [ -n "$manifest_missing" ] || {
    echo "expected META|manifest|warn|MANIFEST_MISSING when no manifest exists"
    return 1
  }
}

# 50. Check 4: manifest exists but the approved field is plain absent (not
# missing manifest) — holds silently, no MANIFEST_MISSING warning (D3).
test_check4_field_absent_holds_without_warning() {
  _setup
  _scaffold_exec_done "simple" "manual" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  _fake_manifest_exists_override="false"

  REPOS_ROOT="$repos_root" _gate_entry
  local rc=$?

  local manifest_missing
  manifest_missing=$(grep 'MANIFEST_MISSING' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 1 ] || {
    echo "expected exit 1 (held: manual mode) — an existing manifest with no approved field must hold, got $rc"
    return 1
  }
  [ -z "$manifest_missing" ] || {
    echo "an existing manifest with an absent field must hold silently, without MANIFEST_MISSING"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Dispatcher
# ═══════════════════════════════════════════════════════════════════════════════

FILTER="${1:-}"

# tracker-local-facts-read-migration (task 5.1): a local ticket manifest
# alone must be sufficient to drive Check 2.7, even when the live issue
# carries no "planned" label at all.
test_manifest_only_drives_check_2_7() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue='{"id":"CRE-47","identifier":"CRE-47","title":"Test","description":"## Planner Context\n**Confidence:** 0.9\n","labels":{"nodes":[{"name":"feature"}]}}'

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry >/dev/null 2>&1 || true

  local planned_check_lines
  planned_check_lines=$(grep -c '|GATE|planned-check|' "$LOG_FILE" 2>/dev/null || echo 0)

  rm -rf "$repos_root"
  _teardown
  [ "$planned_check_lines" -ge 1 ] || {
    echo "expected Check 2.7 to run from manifest presence alone (no live planned label), got $planned_check_lines planned-check lines"
    return 1
  }
}

# Section 5 (planned-vs-ad-hoc discriminator fix): an _adhoc-initiative
# manifest — exactly what flow.sh's ensure_ticket_manifest stamps onto every
# non-epic trigger — must never enter Check 2.7a-e. Before the fix, bare
# ticket_manifest_exists would have driven Check 2.7 off manifest presence
# alone, regardless of initiative.
test_adhoc_manifest_never_enters_check_2_7() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue='{"id":"CRE-48","identifier":"CRE-48","title":"Test","description":"Just a regular ticket","labels":{"nodes":[]}}'

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" ensure_ticket_manifest "CRE-48" >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry >/dev/null 2>&1 || true

  # grep -c already prints "0" (with exit 1) on zero matches — an `|| echo 0`
  # fallback here would duplicate it into a two-line value.
  local planned_check_lines
  planned_check_lines=$(grep -c '|GATE|planned-check|' "$LOG_FILE" 2>/dev/null)

  rm -rf "$repos_root"
  _teardown
  [ "$planned_check_lines" -eq 0 ] || {
    echo "expected Check 2.7 to be skipped for an _adhoc-initiative manifest, got $planned_check_lines planned-check lines"
    return 1
  }
}

# tracker-local-facts-read-migration (task 5.12): manifest's type field
# drives template resolution even when the live labels carry no type label
# at all.
test_manifest_type_field_drives_template_resolution() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue='{"id":"CRE-47","identifier":"CRE-47","title":"Test","description":"## Planner Context\n**Confidence:** 0.9\n","labels":{"nodes":[]}}'

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null

  REPOS_ROOT="$repos_root" _gate_entry >/dev/null 2>&1 || true

  # grep -c already prints "0" (with exit 1) on zero matches — an `|| echo 0`
  # fallback here would duplicate it into a two-line value.
  local resolved
  resolved=$(grep -c 'template resolved:' "$LOG_FILE" 2>/dev/null)
  local no_template
  no_template=$(grep -c 'NO_TEMPLATE_FOR_TYPE' "$LOG_FILE" 2>/dev/null)

  rm -rf "$repos_root"
  _teardown
  [ "$resolved" -ge 1 ] && [ "$no_template" -eq 0 ] || {
    echo "expected template resolved from manifest type (no live type label present), got resolved=$resolved no_template=$no_template"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Check 2.7e: DoR entry-gate refusal (dor-readiness-gate-foundation task 6.4)
# ═══════════════════════════════════════════════════════════════════════════════

# A body with every section check_planned_body (2.7c, loose) requires, so
# every test below reaches 2.7e rather than gate-stopping earlier on
# PLANNED_BODY_INCOMPLETE. Readiness itself is seeded directly onto the
# manifest via set_ticket_readiness — the self-healing cache (design.md
# Decision 3) trusts a present `ready` field verbatim, so this exercises
# gate-check.sh's own consumption of ensure_ticket_readiness/
# ticket_dispatch_blocked_by_flags without depending on dor-check.sh's live
# body-parsing nuances (already covered by test-dor-check.sh).
_full_planned_body='## Acceptance Criteria
- [ ] Save button works
- [ ] Error toast appears

## Test User
`admin` — password `admin`

## Scope
| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | gateway | page |

## Navigation Path
`Settings > Handovers > Save`

## Test Data Prerequisites
None — no acceptance criterion needs test data.
'

test_check27e_not_ready_planned_ticket_gate_stops_naming_codes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue=$(jq -n --arg desc "$_full_planned_body" '{id:"CRE-47",identifier:"CRE-47",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_readiness "CRE-47" "not-ready" '["SCOPE_MISSING","AC_VAGUE"]' '[]' >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" _gate_entry >/dev/null 2>&1 || rc=$?

  local gate_stop
  gate_stop=$(grep 'TICKET_NOT_READY' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2, got $rc"
    return 1
  }
  grep -q "SCOPE_MISSING" <<<"$gate_stop" && grep -q "AC_VAGUE" <<<"$gate_stop" || {
    echo "expected TICKET_NOT_READY gate-stop naming SCOPE_MISSING,AC_VAGUE — got: $gate_stop"
    return 1
  }
}

test_check27e_ready_planned_ticket_passes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue=$(jq -n --arg desc "$_full_planned_body" '{id:"CRE-47",identifier:"CRE-47",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_readiness "CRE-47" "ready" '[]' '[]' >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" _gate_entry >/dev/null 2>&1 || rc=$?

  local gate_stop
  gate_stop=$(grep -c 'TICKET_NOT_READY' "$LOG_FILE" 2>/dev/null)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] && [ "$gate_stop" -eq 0 ] || {
    echo "expected a ready planned ticket to pass Check 2.7e (rc=$rc gate_stop_lines=$gate_stop)"
    return 1
  }
}

test_check27e_never_fires_for_adhoc_even_with_not_ready_cache() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue=$(jq -n --arg desc "$_full_planned_body" '{id:"CRE-48",identifier:"CRE-48",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  # ensure_ticket_manifest, not write_ticket_manifest — stamps the reserved
  # _adhoc initiative exactly as flow.sh's _ensure_manifest does.
  REPOS_ROOT="$repos_root" ensure_ticket_manifest "CRE-48" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_readiness "CRE-48" "not-ready" '["SCOPE_MISSING"]' '[]' >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" TICKET_ID="CRE-48" LOG_FILE="${_ws}/CRE-48-pipeline.log" \
    _gate_entry >/dev/null 2>&1 || rc=$?

  local gate_stop
  gate_stop=$(grep -c 'TICKET_NOT_READY' "${_ws}/CRE-48-pipeline.log" 2>/dev/null)

  rm -rf "$repos_root"
  _teardown
  [ "$gate_stop" -eq 0 ] || {
    echo "expected 2.7e to never fire for an _adhoc manifest, got $gate_stop TICKET_NOT_READY lines (rc=$rc)"
    return 1
  }
}

test_check27e_fires_on_needs_info_flag_alone() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue=$(jq -n --arg desc "$_full_planned_body" '{id:"CRE-47",identifier:"CRE-47",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_readiness "CRE-47" "ready" '[]' '[]' >/dev/null

  # No dedicated flags writer — write the flags field directly via jq
  # against the manifest path, matching how this suite reaches into fields
  # set_ticket_readiness itself doesn't cover.
  local manifest_path
  manifest_path=$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "CRE-47" 2>/dev/null)
  local tmp
  tmp=$(jq -c '.flags = ["needs-info"]' "$manifest_path")
  echo "$tmp" >"$manifest_path"

  local rc=0
  REPOS_ROOT="$repos_root" _gate_entry >/dev/null 2>&1 || rc=$?

  local gate_stop
  gate_stop=$(grep 'TICKET_NOT_READY' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2, got $rc"
    return 1
  }
  grep -q "FLAG_NEEDS_INFO" <<<"$gate_stop" || {
    echo "expected TICKET_NOT_READY gate-stop naming FLAG_NEEDS_INFO — got: $gate_stop"
    return 1
  }
}

# dor-template-intent-and-nav-path: a planned feature whose only nav evidence
# is the Verification Plan's "Navigation path" column header now gate-stops
# at the entry gate (2.7c). The header is not a click path.
_header_only_nav_planned_body='## Acceptance Criteria
- [ ] Save button works

## Test User
`admin` — password `admin`

## Scope
| Layer | Service | Area |
| ----- | ------- | ---- |
| FE    | gateway | page |

## Test Data Prerequisites
None — no acceptance criterion needs test data.

## Verification Plan
| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|---|---|---|---|---|---|
| 1 | Save button works | admin |  | none | saved | ✓ |
'

test_check27c_header_only_nav_gate_stops_planned_body_incomplete() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_issue=$(jq -n --arg desc "$_header_only_nav_planned_body" '{id:"CRE-47",identifier:"CRE-47",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_readiness "CRE-47" "ready" '[]' '[]' >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" _gate_entry >/dev/null 2>&1 || rc=$?

  local gate_stop
  gate_stop=$(grep '|META|gate-stop|fail|PLANNED_BODY_INCOMPLETE' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] && grep -q "Navigation Path" <<<"$gate_stop" || {
    echo "expected PLANNED_BODY_INCOMPLETE naming Navigation Path with exit 2 — rc=$rc got: $gate_stop"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# --mode planned: pre-APPRAISE fail-fast (issue #410)
# ═══════════════════════════════════════════════════════════════════════════════

# The body shape that kept recurring in the field: Acceptance Criteria only, no
# Test User / Scope / Navigation Path. Before #410 nothing stopped it until the
# entry gate, after APPRAISE and EXEC had both run.
_incomplete_planned_body='## Acceptance Criteria
- [ ] Save button works
'

test_planned_mode_incomplete_body_gate_stops_before_appraise() {
  _setup
  # Fresh log: no APPRAISE or EXEC progress at all — the router runs this
  # mode before the first spawn.
  _fake_issue=$(jq -n --arg desc "$_incomplete_planned_body" '{id:"CRE-47",identifier:"CRE-47",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" _gate_planned >/dev/null 2>&1 || rc=$?

  local gate_stop
  gate_stop=$(grep '|META|gate-stop|fail|PLANNED_BODY_INCOMPLETE' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] || {
    echo "expected exit 2 (gate-stop), got $rc"
    return 1
  }
  grep -q "Test User" <<<"$gate_stop" &&
    grep -q "Scope" <<<"$gate_stop" &&
    grep -q "Navigation Path" <<<"$gate_stop" || {
    echo "expected PLANNED_BODY_INCOMPLETE naming Test User, Scope and Navigation Path — got: $gate_stop"
    return 1
  }
}

test_planned_mode_not_ready_gate_stops_before_appraise() {
  _setup
  _fake_issue=$(jq -n --arg desc "$_full_planned_body" '{id:"CRE-47",identifier:"CRE-47",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_readiness "CRE-47" "not-ready" '["AC_VAGUE"]' '[]' >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" _gate_planned >/dev/null 2>&1 || rc=$?

  local gate_stop
  gate_stop=$(grep 'TICKET_NOT_READY' "$LOG_FILE" 2>/dev/null || true)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 2 ] && grep -q "AC_VAGUE" <<<"$gate_stop" || {
    echo "expected TICKET_NOT_READY naming AC_VAGUE with exit 2 — rc=$rc got: $gate_stop"
    return 1
  }
}

test_planned_mode_complete_body_passes() {
  _setup
  _fake_issue=$(jq -n --arg desc "$_full_planned_body" '{id:"CRE-47",identifier:"CRE-47",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_readiness "CRE-47" "ready" '[]' '[]' >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" _gate_planned >/dev/null 2>&1 || rc=$?

  local stops done_line gate_lines
  stops=$(grep -c '|META|gate-stop|' "$LOG_FILE" 2>/dev/null)
  done_line=$(grep -c '|GATE|planned-precheck|done|' "$LOG_FILE" 2>/dev/null)
  # Must not write the entry gate's own markers — detect-resume.sh routes on
  # GATE|gate|..., and a pre-APPRAISE line there would skip the real gate.
  gate_lines=$(grep -c '|GATE|gate|' "$LOG_FILE" 2>/dev/null)

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] && [ "$stops" -eq 0 ] && [ "$done_line" -eq 1 ] && [ "$gate_lines" -eq 0 ] || {
    echo "expected pass with one planned-precheck done line and no GATE|gate lines (rc=$rc stops=$stops done=$done_line gate=$gate_lines)"
    return 1
  }
}

test_planned_mode_adhoc_ticket_is_noop_without_fetch() {
  _setup
  local fetched="${_ws}/fetched"
  get_issue() {
    touch "$fetched"
    echo "$_fake_issue"
  }
  _fake_issue=$(jq -n --arg desc "$_incomplete_planned_body" '{id:"CRE-48",identifier:"CRE-48",title:"Test",description:$desc,labels:{nodes:[]}}')

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" ensure_ticket_manifest "CRE-48" >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" TICKET_ID="CRE-48" _gate_planned >/dev/null 2>&1 || rc=$?

  local stops was_fetched="no"
  # The log may not exist at all (nothing written) — grep -c then prints
  # nothing, so default it.
  stops=$(grep -c '|META|gate-stop|' "$LOG_FILE" 2>/dev/null || true)
  stops=${stops:-0}
  [ -f "$fetched" ] && was_fetched="yes"

  rm -rf "$repos_root"
  _teardown
  [ "$rc" -eq 0 ] && [ "$stops" -eq 0 ] && [ "$was_fetched" = "no" ] || {
    echo "expected ad-hoc ticket to pass with no fetch (rc=$rc stops=$stops fetched=$was_fetched)"
    return 1
  }
}

test_planned_mode_fetch_failure_defers_to_entry_gate() {
  _setup
  get_issue() { return 1; }

  local repos_root
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "CRE-47" "INIT-1" "feature" '[]' >/dev/null

  local rc=0
  REPOS_ROOT="$repos_root" _gate_planned >/dev/null 2>&1 || rc=$?

  local stops holds skip_line
  stops=$(grep -c '|META|gate-stop|' "$LOG_FILE" 2>/dev/null)
  holds=$(grep -c '|META|gate-fetch-fail|' "$LOG_FILE" 2>/dev/null)
  skip_line=$(grep -c '|GATE|planned-precheck|skip|' "$LOG_FILE" 2>/dev/null)

  rm -rf "$repos_root"
  _teardown
  # A gate-fetch-fail line here would eat into the entry gate's own retry
  # budget (it counts those lines), so the precheck must not write one.
  [ "$rc" -eq 0 ] && [ "$stops" -eq 0 ] && [ "$holds" -eq 0 ] && [ "$skip_line" -eq 1 ] || {
    echo "expected fetch failure to skip, not stop/hold (rc=$rc stops=$stops fetch_fail=$holds skip=$skip_line)"
    return 1
  }
}

# ═══════════════════════════════════════════════════════════════════════════════
# Seam audit Track 0.3 — the entry gate fails closed on text it cannot read
# ═══════════════════════════════════════════════════════════════════════════════

_t0_td() { resolve_ticket_dir "$TICKET_ID" "." 2>/dev/null || echo "$_ws"; }
_t0_stop() { grep -q "|META|gate-stop|fail|$1" "$LOG_FILE" 2>/dev/null; }
# _t0_result STATUS SCORE BLOCKERS — the bash-written CRITIQUE_RESULT block.
_t0_result() {
  printf '=== CRITIQUE_RESULT ===\nTICKET: %s\nSTATUS: %s\nSCORE: %s\nBLOCKERS: %s\nWARNINGS: 0\nBLOCK_REASON: none\n=== END CRITIQUE_RESULT ===\n' \
    "$TICKET_ID" "$1" "$2" "$3" >"$(_t0_td)/critique-result.txt"
}

# (a) critique status — case and format variants of BLOCKED still stop.
test_t0_critique_status_mixed_case_blocked_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 "Blocked"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop CRITIQUE_BLOCKED || ok=1
  _teardown
  return $ok
}
test_t0_critique_status_bold_colon_variant_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  printf '## Complexity\n**Score:** simple\n\n## Readiness Critique\n**Score:** 75\n**Status**: BLOCKED\n' >"$(_t0_td)/notes.md"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop CRITIQUE_BLOCKED || ok=1
  _teardown
  return $ok
}
# Must-fail: a critique section with no readable status never passes.
test_t0_critique_status_missing_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  printf '## Complexity\n**Score:** simple\n\n## Readiness Critique\n**Score:** 75\n' >"$(_t0_td)/notes.md"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop CRITIQUE_STATUS_MISSING || ok=1
  _teardown
  return $ok
}
test_t0_critique_status_unknown_value_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 "PASS"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop CRITIQUE_STATUS_MISSING || ok=1
  _teardown
  return $ok
}
# The bash-written CRITIQUE_RESULT wins over the agent's notes.md transcription.
test_t0_critique_result_file_blocked_wins_over_notes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  _t0_result BLOCKED 60 1
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop CRITIQUE_BLOCKED || ok=1
  _teardown
  return $ok
}
test_t0_critique_result_file_malformed_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  _t0_result "looks fine" 75 0
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop CRITIQUE_STATUS_MISSING || ok=1
  _teardown
  return $ok
}
# Must-pass: a CLEAR result file agreeing with notes.md passes.
test_t0_critique_result_file_clear_passes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique_with_findings 80 CLEAR "- [WARNING] minor wording"
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"
  _t0_result CLEAR 80 0
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 0 ] && ! grep -q 'gate-stop' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}

# Must-fail: a stale CLEAR file never loosens a stricter notes.md critique.
test_t0_critique_stale_clear_file_never_loosens_blocked_notes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 BLOCKED
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"
  _t0_result CLEAR 95 0
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop CRITIQUE_BLOCKED || ok=1
  _teardown
  return $ok
}
test_t0_critique_stale_file_lower_notes_score_wins() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 35 WARNINGS
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"
  _t0_result CLEAR 90 0
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 1 ] && grep -q 'held: content quality score 35 < 40' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
# Must-fail: a result file written for another ticket stops the gate.
test_t0_critique_file_for_other_ticket_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  _scaffold_artifact_with_prereqs "${_ws}/simple-fix.md"
  _t0_result CLEAR 75 0
  sed -i 's/^TICKET: .*/TICKET: CRE-999/' "$(_t0_td)/critique-result.txt"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop CRITIQUE_STATUS_MISSING || ok=1
  _teardown
  return $ok
}

# (b) complexity / artifact type — never defaulted to the simple path.
test_t0_complexity_missing_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _fake_complexity=""
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop COMPLEXITY_MISSING && ! grep -q 'auto-approved' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
test_t0_artifact_type_missing_stops() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  grep -v '|EXEC|create-artifact|\|META|artifact|' "$LOG_FILE" >"$LOG_FILE.new" && mv "$LOG_FILE.new" "$LOG_FILE"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 2 ] && _t0_stop ARTIFACT_TYPE_MISSING && ! grep -q 'auto-approved' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
# Must-pass: the type is read as the line's first word, case-insensitively.
test_t0_artifact_type_first_word_wins() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix (openspec not needed)" "${_ws}/simple-fix.md"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 0 ] && ! grep -q 'COMPLEXITY_ARTIFACT_MISMATCH' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
test_t0_artifact_type_capitalised_openspec_is_openspec() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "OpenSpec" "${_ws}/simple-fix.md"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 1 ] && ! grep -q 'COMPLEXITY_ARTIFACT_MISMATCH' "$LOG_FILE" &&
    grep -q 'held: complex ticket' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
# The auto twin: the type still reads as openspec (no mismatch), and the
# complex ticket is approved by policy.
test_t0_artifact_type_capitalised_openspec_is_openspec_auto() {
  _setup
  _scaffold_exec_done "complex" "auto" "OpenSpec" "${_ws}/simple-fix.md"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 0 ] && ! grep -q 'COMPLEXITY_ARTIFACT_MISMATCH' "$LOG_FILE" &&
    grep -q '|GATE|gate|done|auto-approved (complex + auto, policy, open_human=0)$' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
# Must-pass: no create-artifact line, but the plan file on disk names the type.
test_t0_artifact_type_from_plan_path() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  grep -v '|EXEC|create-artifact|' "$LOG_FILE" >"$LOG_FILE.new" && mv "$LOG_FILE.new" "$LOG_FILE"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 0 ] && ! grep -q 'gate-stop' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}

# (c) verify-readiness — one self-ticked ✓ no longer vouches for every column.
test_t0_vplan_tick_with_blank_user_and_nav_holds() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _scaffold_critique 75 CLEAR
  cat >>"$(_t0_td)/notes.md" <<'PLANEOF'

## Verification Plan

### Per-Criterion Verification

| # | Criterion | Role scope | Navigation path | Test data needed | Expected behavior | Verifiable |
|---|----------|-----------|----------------|-----------------|-------------------|-----------|
| 1 | Clicking Save stores the form |  | tbd | none | Saved banner shows | ✓ |
PLANEOF
  _scaffold_artifact_bare "${_ws}/simple-fix.md"
  printf 'Click the Save button on the form screen.\n' >>"${_ws}/simple-fix.md"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 1 ] && grep -q 'held: plan missing' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}

# (d) open [needs-human] questions hold an auto-approval.
_t0_questions() {
  printf '\n## Open Questions\n%s\n' "$1" >>"$(_t0_td)/notes.md"
}
test_t0_open_needs_human_holds_auto_approve() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _t0_questions "- [needs-human] Should archived handovers be included?"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 1 ] && grep -q 'held: open \[needs-human\] question' "$LOG_FILE" &&
    ! grep -q 'flow-sh-called|CRE-47 human-approve' "$_flow_log" || ok=1
  _teardown
  return $ok
}
test_t0_open_needs_human_variant_bullets_hold() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  printf '\n## Open questions\n\n### From critique\n* **[needs-human]** Which currency?\n' >>"$(_t0_td)/notes.md"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 1 ] && grep -q 'held: open \[needs-human\]' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
# Must-pass: struck and agent-resolvable questions do not hold.
test_t0_struck_needs_human_does_not_hold() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _t0_questions "- ~~[needs-human] Should archived handovers be included?~~ Answered: no.
- [agent-resolvable] Which table holds handovers?"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 0 ] && grep -q 'auto-approved' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
# Must-pass: a human's /ticket-approve is not blocked here — gate-reconcile
# (STEP_3_5) decides on the open questions after a human approval.
test_t0_open_needs_human_with_human_approval_passes() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  _t0_questions "- [needs-human] Should archived handovers be included?"
  local rc=0
  (
    _gate_manifest_approved() { echo pass; }
    _gate_entry
  ) || rc=$?
  local ok=0
  [ "$rc" -eq 0 ] || ok=1
  _teardown
  return $ok
}
# GitHub #767: one approval is one fact. A ticket the manifest already
# records as approved at Ready is not approved again by Check 5 — the second
# flow.sh call wrote a second human-approved outbox record and replaced a
# human provenance with policy.
test_767_check5_already_approved_does_not_fire_again() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  local rc=0
  (
    _gate_manifest_approved() { echo pass; }
    _gate_entry
  ) || rc=$?
  local ok=0
  [ "$rc" -eq 0 ] && grep -q 'auto-approved' "$LOG_FILE" &&
    ! grep -q 'human-approve' "$_flow_log" 2>/dev/null || ok=1
  _teardown
  return $ok
}
# Guard: a ticket not yet approved still gets exactly one policy approval.
test_767_check5_unapproved_still_fires_once() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  local rc=0
  _gate_entry || rc=$?
  local ok=0
  [ "$rc" -eq 0 ] && [ "$(grep -c 'human-approve' "$_flow_log" 2>/dev/null)" = "1" ] || ok=1
  _teardown
  return $ok
}

# ═══════════════════════════════════════════════════════════════════════════════
# Plan binding (lib/plan-binding.sh): a person's approval is of one plan
# ═══════════════════════════════════════════════════════════════════════════════

# _plan_bound_entry <complexity> <autonomy> <edit: none|append|edit|unbound>
# A person's approval bound to the plan, then the plan changed as named; runs
# the entry gate. Prints "rc|log|emits".
_plan_bound_entry() {
  _setup
  local plan="${_ws}/openspec/changes/cre-47-test/tasks.md" type="openspec"
  [ "$1" = "complex" ] || {
    plan="${_ws}/${_tid}--test/simple-fix.md"
    type="simple-fix"
  }
  _scaffold_exec_done "$1" "$2" "$type" "$plan"
  printf '# Plan\n- [ ] step one\n' >"$plan"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'
  local repos_root rc=0
  repos_root=$(mktemp -d)
  _fake_manifest_exists_override="false"
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  [ "$3" = "unbound" ] || _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  case "$3" in
  append) printf '\n## Amendment #1\nanswered\n' >>"$plan" ;;
  edit) printf '# Plan\n- [ ] step two\n' >"$plan" ;;
  esac
  REPOS_ROOT="$repos_root" _gate_entry >/dev/null 2>&1 || rc=$?
  printf '%s|%s|%s' "$rc" "$(cat "$LOG_FILE")" "$(cat "${_ws}/emit-calls.log" 2>/dev/null)"
  rm -rf "$repos_root"
  _teardown
}

test_plan_binding_append_passes_and_logs() {
  local out
  out=$(_plan_bound_entry complex auto append)
  [ "${out%%|*}" = "0" ] && grep -q '|META|plan-binding|info|appended to approved plan [0-9a-f]\{12\}: tasks.md:+' <<<"$out" || {
    echo "append: expected pass with one plan-binding info line, got: $out"
    return 1
  }
}
# Re-scoped from auto to semi-auto by auto-mode-no-complexity-hold (the pair
# skipped is still the one where a simple ticket needs no person); the auto
# twins are test_auto_stale_human_approval_* below.
test_plan_binding_edit_holds_naming_the_file() {
  local out cx au
  for cx in complex simple; do
    for au in semi-auto manual; do
      [ "$cx/$au" != "simple/semi-auto" ] || continue
      out=$(_plan_bound_entry "$cx" "$au" edit)
      [ "${out%%|*}" = "1" ] &&
        grep -q '|GATE|gate|fail|held: PLAN_CHANGED_SINCE_APPROVAL — the plan changed after a person approved it: [a-z.-]*md (edited)' <<<"$out" &&
        grep -q 'approve.sh CRE-47' <<<"$out" &&
        grep -q 'gate-held|{"reason":"plan-changed-since-approval"}' <<<"$out" &&
        ! grep -q 'gate-released' <<<"$out" || {
        echo "$cx/$au edit: expected a PLAN_CHANGED_SINCE_APPROVAL hold, got: $out"
        return 1
      }
    done
  done
}
test_plan_binding_legacy_unbound_approval_holds() {
  local out
  out=$(_plan_bound_entry complex semi-auto unbound)
  [ "${out%%|*}" = "1" ] && grep -q 'held: PLAN_CHANGED_SINCE_APPROVAL — the approval predates plan binding' <<<"$out" || {
    echo "unbound: expected a hold that names plan binding, got: $out"
    return 1
  }
}
test_plan_binding_unchanged_passes() {
  local out
  out=$(_plan_bound_entry complex manual none)
  [ "${out%%|*}" = "0" ] && ! grep -q 'plan-binding' <<<"$out" || {
    echo "unchanged: expected a pass with no plan-binding line, got: $out"
    return 1
  }
}
# A policy approval is never checked: the approval read passes it over any
# plan change, with or without a `policy` need.
test_plan_binding_policy_approval_unaffected() {
  _setup
  _scaffold_exec_done "simple" "auto" "simple-fix" "${_ws}/simple-fix.md"
  local repos_root rc=0
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "policy" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  echo "rewritten" >"${_ws}/simple-fix.md"
  local v1 v2
  v1=$(REPOS_ROOT="$repos_root" _gate_manifest_approved "$_tid" Ready)
  v2=$(REPOS_ROOT="$repos_root" _gate_manifest_approved "$_tid" Ready policy)
  rm -rf "$repos_root"
  _teardown
  [ "$v1" = "pass" ] && [ "$v2" = "pass" ] && [ "$rc" -eq 0 ] || {
    echo "policy: expected pass/pass/0, got $v1/$v2/$rc"
    return 1
  }
}
# _implement_stale_human <autonomy> <prior> <plan: rewrite|unbound> [question]
# A complex ticket a person approved at Ready, whose plan was then rewritten
# (or whose approval has no plan record), through --mode implement. Prints
# the gate's output, "rc=<n>", "prov=<manifest provenance afterwards>" and
# "flow=<number of flow.sh calls>".
_implement_stale_human() {
  _setup
  _scaffold_exec_done complex "$1" simple-fix "${_ws}/${_tid}--test/simple-fix.md"
  printf 'plan\n' >"${_ws}/${_tid}--test/simple-fix.md"
  [ -z "$2" ] || _plog_raw "IMPLEMENT" "implement" "done" "Smooth"
  local repos_root rc=0
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  [ "$3" = "unbound" ] || _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  [ "$3" != "rewrite" ] || printf 'other plan\n' >"${_ws}/${_tid}--test/simple-fix.md"
  [ "${4:-}" != "question" ] || get_open_needs_human_count() { echo 1; }
  REPOS_ROOT="$repos_root" _gate_implement || rc=$?
  echo "rc=$rc"
  echo "prov=$(REPOS_ROOT="$repos_root" get_ticket_manifest_field "$_tid" approval_provenance 2>/dev/null)"
  echo "flow=$(grep -c . "$_flow_log" || true)"
  rm -rf "$repos_root"
  _teardown
}
# auto-mode-no-complexity-hold: in auto mode, with no open question, a
# person's approval of an older plan (or one with no plan record) does not
# refuse the implement check: the policy rule applies. The check stays
# read-only. With an open question a person is needed, and the changed plan
# is refused as before.
test_plan_binding_implement_mode_auto_passes_changed_plan() {
  local prior how out
  for prior in "" prior-implement; do
    for how in rewrite unbound; do
      out=$(_implement_stale_human auto "$prior" "$how")
      grep -qx 'IMPLEMENT_AUTH=approved' <<<"$out" && grep -qx 'rc=0' <<<"$out" &&
        ! grep -q '^REASON=' <<<"$out" && grep -qx 'prov=human' <<<"$out" && grep -qx 'flow=0' <<<"$out" || {
        echo "implement, auto, ($prior) $how: expected approved and no write, got: $out"
        return 1
      }
    done
  done
  out=$(_implement_stale_human auto "" rewrite question)
  grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" && grep -qx 'rc=1' <<<"$out" &&
    grep -q '^REASON=PLAN_CHANGED_SINCE_APPROVAL' <<<"$out" || {
    echo "implement, auto, open question, changed plan: expected a refusal, got: $out"
    return 1
  }
}
test_plan_binding_implement_mode_semi_auto_and_manual_refuse_stale_or_unbound() {
  local au how out
  for au in semi-auto manual; do
    for how in rewrite unbound; do
      out=$(_implement_stale_human "$au" "" "$how")
      grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" && grep -qx 'rc=1' <<<"$out" &&
        grep -q '^REASON=PLAN_CHANGED_SINCE_APPROVAL' <<<"$out" && grep -qx 'flow=0' <<<"$out" || {
        echo "implement, $au, $how: expected a PLAN_CHANGED_SINCE_APPROVAL refusal, got: $out"
        return 1
      }
    done
  done
}
# --mode implement refuses a changed plan with the hold code, and the policy
# fallback for a ticket with a prior implementation never covers it.
# Re-scoped from auto to semi-auto by auto-mode-no-complexity-hold; the auto
# twin is test_plan_binding_implement_mode_auto_passes_changed_plan.
test_plan_binding_implement_mode_refuses_changed_plan() {
  local prior out rc
  for prior in "" prior-implement; do
    out=$(
      _setup
      _scaffold_exec_done complex semi-auto simple-fix "${_ws}/${_tid}--test/simple-fix.md"
      printf 'plan\n' >"${_ws}/${_tid}--test/simple-fix.md"
      [ -z "$prior" ] || _plog_raw "IMPLEMENT" "implement" "done" "Smooth"
      repos_root=$(mktemp -d)
      REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
      REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
      _bind_plan "$repos_root"
      REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
      printf 'other plan\n' >"${_ws}/${_tid}--test/simple-fix.md"
      rc=0
      REPOS_ROOT="$repos_root" _gate_implement || rc=$?
      echo "rc=$rc"
      rm -rf "$repos_root"
      _teardown
    )
    grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" && grep -qx 'rc=1' <<<"$out" &&
      grep -q '^REASON=PLAN_CHANGED_SINCE_APPROVAL — the plan changed after a person approved it: simple-fix.md (shortened\|edited)' <<<"$out" || {
      echo "implement ($prior): expected a PLAN_CHANGED_SINCE_APPROVAL refusal, got: $out"
      return 1
    }
  done
}
# GitHub #820: the reapprove gate follows ticket-pr-iterate's policy
# re-approval. It applies the entry gate's rule to it and releases with the
# provenance the manifest records, never an assumed `human`.
# _reapprove_case <complexity> <autonomy> <provenance> [rewrite] — prints
# "rc|<log>|<emit calls>|<verdicts>".
_reapprove_case() {
  _setup
  local plan="${_ws}/${_tid}--test/simple-fix.md"
  _scaffold_exec_done "$1" "$2" "simple-fix" "$plan"
  # ticket-pr-iterate appended its section before any re-approval.
  printf 'plan\n\n## PR Review #1\nfix the gap\n' >"$plan"
  _plog_raw "IMPLEMENT" "implement" "done" "Smooth"
  _plog_raw "PR-REVIEW" "pr-review" "done" "WARN"
  local repos_root rc=0 verdicts="${_ws}/verdicts.log"
  _write_gate_verdict() { echo "$1" >>"$verdicts"; }
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "$3" >/dev/null
  [ "$3" != "human" ] || _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  [ "${4:-}" != "rewrite" ] || printf 'other plan\n' >"$plan"
  # RA_ASSUMED=<kind>: an [agent-assumed] item (_assumed_item) in notes.md;
  # RA_RECORDED=1: the entry gate recorded it before IMPLEMENT.
  if [ -n "${RA_ASSUMED:-}" ]; then
    _assumed_ticket_files "$RA_ASSUMED"
    [ -z "${RA_RECORDED:-}" ] ||
      jq -nc --arg k "$(_assumed_key "$RA_ASSUMED")" \
        '{seq: 1, tid: "CRE-47", event: "assumption-recorded", data: {key: $k, ac: "-", source: "Scope"}}' \
        >>"${_ws}/${_tid}-outbox.jsonl"
  fi
  _seed_entry_hold reapprove-needs-human 4 # the hold this pass ends (#947)
  REPOS_ROOT="$repos_root" _gate_reapprove >/dev/null 2>&1 || rc=$?
  printf '%s|%s|%s|%s' "$rc" "$(cat "$LOG_FILE")" "$(cat "${_ws}/emit-calls.log" 2>/dev/null)" "$(cat "$verdicts" 2>/dev/null)"
  rm -rf "$repos_root"
  _teardown
}
# The bug: a policy approval on a ticket that needs a person was released,
# and as `human`.
# Re-scoped from auto to semi-auto by auto-mode-no-complexity-hold; the auto
# twin is test_reapprove_policy_releases_complex_auto_as_policy.
test_reapprove_policy_holds_ticket_that_needs_a_person() {
  local out cx au
  for cx in complex simple; do
    for au in semi-auto manual; do
      [ "$cx/$au" != "simple/semi-auto" ] || continue
      out=$(_reapprove_case "$cx" "$au" policy)
      [ "${out%%|*}" = "1" ] &&
        grep -q '|GATE|reapprove|fail|held: the amended plan needs a person' <<<"$out" &&
        grep -q 'bash ~/.claude/skills/ticket-approve/approve.sh' <<<"$out" &&
        grep -q 'gate-held|{"reason":"reapprove-needs-human"}' <<<"$out" &&
        ! grep -q 'gate-released' <<<"$out" &&
        ! grep -q '|GATE|reapprove|done|' <<<"$out" &&
        ! grep -q 'PASS' <<<"${out##*|}" &&
        ! grep -q 'APPROVAL_REVOKED' <<<"$out" || {
        echo "$cx/$au policy: expected a reapprove hold, got: $out"
        return 1
      }
    done
  done
}
test_reapprove_policy_releases_simple_auto_as_policy() {
  local out
  out=$(_reapprove_case simple auto policy)
  [ "${out%%|*}" = "0" ] &&
    grep -q 'gate-released|{"provenance":"policy"}' <<<"$out" &&
    ! grep -q '"provenance":"human"' <<<"$out" &&
    [ "${out##*|}" = "PASS" ] || {
    echo "simple/auto policy: expected a policy release, got: $out"
    return 1
  }
}
test_reapprove_human_approval_of_amended_plan_releases_as_human() {
  local out
  out=$(_reapprove_case complex auto human)
  [ "${out%%|*}" = "0" ] &&
    grep -q 'gate-released|{"provenance":"human"}' <<<"$out" &&
    grep -q '|GATE|reapprove|done|' <<<"$out" || {
    echo "complex/auto human: expected a human release, got: $out"
    return 1
  }
}
# Re-scoped from auto to semi-auto (and manual) by
# auto-mode-no-complexity-hold; the auto twin is
# test_reapprove_auto_stale_human_approval_passes_as_policy.
test_reapprove_human_approval_of_other_plan_holds() {
  local out au
  for au in semi-auto manual; do
    out=$(_reapprove_case complex "$au" human rewrite)
    [ "${out%%|*}" = "1" ] &&
      grep -q '|GATE|reapprove|fail|held: PLAN_CHANGED_SINCE_APPROVAL' <<<"$out" &&
      grep -q 'gate-held|{"reason":"reapprove-plan-changed"}' <<<"$out" &&
      ! grep -q 'gate-released' <<<"$out" || {
      echo "complex/$au human, plan rewritten: expected a plan hold, got: $out"
      return 1
    }
  done
}
# _reapprove_stale_human <complexity> <autonomy> <plan: rewrite|unbound> [question]
# A person's approval at Ready whose plan was rewritten after it (or that has
# no plan record), through the reapprove gate. Honours MOCK_FLOW_NO_WRITE.
# Prints "<rc>", "prov=<manifest provenance afterwards>",
# "bound=<approved_plan present>", "flow=<flow.sh calls>", then the log and
# the emit_event calls.
_reapprove_stale_human() {
  _setup
  local plan="${_ws}/${_tid}--test/simple-fix.md"
  _scaffold_exec_done "$1" "$2" "simple-fix" "$plan"
  printf 'plan\n\n## PR Review #1\nfix the gap\n' >"$plan"
  _plog_raw "IMPLEMENT" "implement" "done" "Smooth"
  _plog_raw "PR-REVIEW" "pr-review" "done" "WARN"
  local repos_root rc=0
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  [ "$3" = "unbound" ] || _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  [ "$3" != "rewrite" ] || printf 'other plan\n' >"$plan"
  [ "${4:-}" != "question" ] || get_open_needs_human_count() { echo 1; }
  [ -z "${_reapprove_no_flow:-}" ] || FLOW_SH=""
  _seed_entry_hold reapprove-needs-human 4 # the hold this pass ends (#947)
  REPOS_ROOT="$repos_root" _gate_reapprove >/dev/null 2>&1 || rc=$?
  echo "$rc"
  echo "prov=$(REPOS_ROOT="$repos_root" get_ticket_manifest_field "$_tid" approval_provenance 2>/dev/null)"
  echo "bound=$(jq -r 'has("approved_plan")' "$(REPOS_ROOT="$repos_root" get_ticket_manifest_path "$_tid")")"
  echo "flow=$(grep -c 'human-approve --provenance policy' "$_flow_log" || true)"
  cat "$LOG_FILE"
  cat "${_ws}/emit-calls.log" 2>/dev/null || true
  rm -rf "$repos_root"
  _teardown
}
# auto-mode-no-complexity-hold: auto never waits for a person because of
# complexity, at the reapprove gate either. A person's approval of an older
# plan, or one with no plan record, is replaced by a policy approval and the
# release says `policy`.
test_reapprove_auto_stale_human_approval_passes_as_policy() {
  local out cx how
  for cx in complex simple; do
    for how in rewrite unbound; do
      out=$(_reapprove_stale_human "$cx" auto "$how")
      [ "$(head -1 <<<"$out")" = "0" ] &&
        grep -qx 'prov=policy' <<<"$out" && grep -qx 'bound=false' <<<"$out" && grep -qx 'flow=1' <<<"$out" &&
        grep -q '|GATE|reapprove|done|' <<<"$out" &&
        grep -q 'gate-released|{"provenance":"policy"}' <<<"$out" &&
        ! grep -q '"provenance":"human"' <<<"$out" &&
        ! grep -q 'gate-held' <<<"$out" && ! grep -q 'held:' <<<"$out" &&
        ! grep -q 'gate-warn' <<<"$out" || {
        echo "reapprove, $cx/auto, $how: expected a policy release over the stale approval, got: $out"
        return 1
      }
    done
  done
}
# The replacing write did not take: the gate fails closed, as the entry gate
# does. One gate-warn line, the plan hold, no done line and no release. A
# write that did not take is never a pass.
test_reapprove_auto_stale_human_write_fails_holds() {
  local out cx how
  for cx in complex simple; do
    for how in rewrite unbound; do
      out=$(MOCK_FLOW_NO_WRITE=1 MOCK_FLOW_RC=13 _reapprove_stale_human "$cx" auto "$how")
      [ "$(head -1 <<<"$out")" = "1" ] && grep -qx 'prov=human' <<<"$out" && grep -qx 'flow=1' <<<"$out" &&
        [ "$(grep -c '|META|gate-warn|warn|' <<<"$out")" = "1" ] &&
        grep -q '|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — flow.sh human-approve exit 13 (reapprove gate)$' <<<"$out" &&
        [ "$(grep -c '|GATE|reapprove|fail|held: PLAN_CHANGED_SINCE_APPROVAL' <<<"$out")" = "1" ] &&
        [ "$(grep -c 'gate-held|{"reason":"reapprove-plan-changed"}' <<<"$out")" = "1" ] &&
        ! grep -q '|GATE|reapprove|done|' <<<"$out" && ! grep -q 'gate-released' <<<"$out" &&
        ! grep -q 'gate-stop' <<<"$out" || {
        echo "reapprove, $cx/auto, $how, write failed: expected a hold with one warn, got: $out"
        return 1
      }
    done
  done
}
# flow.sh reports success and the manifest still does not record a policy
# approval: the read-back decides, not the exit code.
test_reapprove_auto_stale_human_write_reports_ok_but_not_recorded_holds() {
  local out
  out=$(MOCK_FLOW_NO_WRITE=1 MOCK_FLOW_RC=0 _reapprove_stale_human complex auto rewrite)
  [ "$(head -1 <<<"$out")" = "1" ] && grep -qx 'prov=human' <<<"$out" &&
    grep -q '|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — the manifest does not record a policy approval at stage Ready after flow.sh human-approve (reapprove gate)$' <<<"$out" &&
    grep -q '|GATE|reapprove|fail|held: PLAN_CHANGED_SINCE_APPROVAL' <<<"$out" &&
    ! grep -q '|GATE|reapprove|done|' <<<"$out" && ! grep -q 'gate-released' <<<"$out" || {
    echo "reapprove, complex/auto, stale, write reported ok but did not take: expected a hold, got: $out"
    return 1
  }
}
# flow.sh is not installed: same hold, the cause says so.
test_reapprove_auto_stale_human_no_flow_sh_holds() {
  local out
  out=$(
    _reapprove_no_flow=1 _reapprove_stale_human complex auto rewrite
  )
  [ "$(head -1 <<<"$out")" = "1" ] && grep -qx 'prov=human' <<<"$out" && grep -qx 'flow=0' <<<"$out" &&
    grep -q '|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — flow.sh not found (reapprove gate)$' <<<"$out" &&
    grep -q 'gate-held|{"reason":"reapprove-plan-changed"}' <<<"$out" &&
    ! grep -q 'gate-released' <<<"$out" || {
    echo "reapprove, complex/auto, stale, no flow.sh: expected a hold, got: $out"
    return 1
  }
}
# The hold is not final: the next run of the gate writes the approval and
# passes, with no person.
test_reapprove_auto_failed_write_passes_on_the_next_run() {
  _setup
  local plan="${_ws}/${_tid}--test/simple-fix.md" repos_root rc1=0 rc2=0 prov
  _scaffold_exec_done complex auto "simple-fix" "$plan"
  printf 'plan\n' >"$plan"
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$repos_root"
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  printf 'other plan\n' >"$plan"
  _seed_entry_hold reapprove-needs-human 4 # the hold the second run ends (#947)
  MOCK_FLOW_NO_WRITE=1 MOCK_FLOW_RC=13 REPOS_ROOT="$repos_root" _gate_reapprove >/dev/null 2>&1 || rc1=$?
  REPOS_ROOT="$repos_root" _gate_reapprove >/dev/null 2>&1 || rc2=$?
  prov=$(REPOS_ROOT="$repos_root" get_ticket_manifest_field "$_tid" approval_provenance 2>/dev/null)
  local ok=0
  [ "$rc1" = "1" ] && [ "$rc2" = "0" ] && [ "$prov" = "policy" ] &&
    [ "$(grep -c '|GATE|reapprove|done|' "$LOG_FILE")" = "1" ] &&
    [ "$(grep -c 'gate-released|{"provenance":"policy"}' "${_ws}/emit-calls.log")" = "1" ] &&
    ! grep -q '"provenance":"human"' "${_ws}/emit-calls.log" || ok=1
  [ "$ok" = "0" ] || echo "failed write then retry: rc1=$rc1 rc2=$rc2 prov=$prov log: $(cat "$LOG_FILE")"
  rm -rf "$repos_root"
  _teardown
  return "$ok"
}
# With an open question a person is needed, so the stale approval holds, in
# auto mode too. A valid person's approval is left as it is.
test_reapprove_auto_stale_human_with_open_question_holds() {
  local out
  out=$(_reapprove_stale_human complex auto rewrite question)
  [ "$(head -1 <<<"$out")" = "1" ] && grep -qx 'prov=human' <<<"$out" && grep -qx 'flow=0' <<<"$out" &&
    grep -q '|GATE|reapprove|fail|held: PLAN_CHANGED_SINCE_APPROVAL' <<<"$out" &&
    grep -q 'gate-held|{"reason":"reapprove-plan-changed"}' <<<"$out" &&
    ! grep -q 'gate-released' <<<"$out" || {
    echo "reapprove, complex/auto, stale, open question: expected a plan hold, got: $out"
    return 1
  }
  out=$(_reapprove_stale_human complex auto none)
  [ "$(head -1 <<<"$out")" = "0" ] && grep -qx 'prov=human' <<<"$out" && grep -qx 'bound=true' <<<"$out" &&
    grep -qx 'flow=0' <<<"$out" && grep -q 'gate-released|{"provenance":"human"}' <<<"$out" || {
    echo "reapprove, complex/auto, a valid person's approval: expected a human release and no write, got: $out"
    return 1
  }
}
# semi-auto and manual: a stale or unbound approval of a ticket that needs a
# person holds, and nothing is written.
test_reapprove_semi_auto_stale_or_unbound_human_approval_holds() {
  local out au how
  for au in semi-auto manual; do
    for how in rewrite unbound; do
      out=$(_reapprove_stale_human complex "$au" "$how")
      [ "$(head -1 <<<"$out")" = "1" ] && grep -qx 'prov=human' <<<"$out" && grep -qx 'flow=0' <<<"$out" &&
        grep -q '|GATE|reapprove|fail|held: PLAN_CHANGED_SINCE_APPROVAL' <<<"$out" &&
        grep -q 'gate-held|{"reason":"reapprove-plan-changed"}' <<<"$out" &&
        ! grep -q 'gate-released' <<<"$out" || {
        echo "reapprove, complex/$au, $how: expected a plan hold, got: $out"
        return 1
      }
    done
  done
}

# ═══════════════════════════════════════════════════════════════════════════════
# Auto mode never holds for complexity (auto-mode-no-complexity-hold, D2–D4)
# ═══════════════════════════════════════════════════════════════════════════════

# _auto_entry <complexity> <approval> [question] [plan] [runs]
#   approval: none (manifest, stage Approve) | nomanifest | human (bound, at
#             Ready) | human-nostage | policy (at Ready)
#   question: none | question (one open [needs-human]) | unreadable (the
#             counter fails)
#   plan:     none | edit (the plan is rewritten after the approval) |
#             unbound (a person's approval with no plan record)
#   runs:     1 | 2 (the gate is evaluated twice)
# Runs the entry gate in auto mode against the scratch REPOS_ROOT of _setup.
# Honours MOCK_FLOW_NO_WRITE / MOCK_FLOW_RC and AUTO_ENTRY_NO_ROOT=1 (the
# gate runs with REPOS_ROOT unset). Prints "<rc>|<log>", the emit_event
# calls, the flow.sh calls and one "MANIFEST=<json|none>" line.
_auto_entry() {
  _setup
  local cx="$1" appr="${2:-none}" q="${3:-none}" edit="${4:-none}" runs="${5:-1}"
  local plan="${_ws}/openspec/changes/cre-47-test/tasks.md" type="openspec"
  [ "$cx" = "complex" ] || {
    plan="${_ws}/${_tid}--test/simple-fix.md"
    type="simple-fix"
  }
  _scaffold_exec_done "$cx" "${AUTO_ENTRY_MODE:-auto}" "$type" "$plan"
  printf '# Plan\n- [ ] step one\n' >"$plan"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'
  _fake_manifest_exists_override="false"
  case "$q" in
  question) printf '\n## Open Questions\n- [needs-human] Which currency applies?\n' >>"${_ws}/${_tid}--test/notes.md" ;;
  assumed | assumed-ac | assumed-bad) _assumed_ticket_files "$q" ;;
  unreadable)
    get_open_needs_human_count() {
      echo 0
      return 1
    }
    ;;
  esac
  local root="$REPOS_ROOT" rc=0 rc2=0 mp
  if [ "$appr" = "nomanifest" ]; then
    # A hand-applied tracker label approves nothing.
    _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Ready"},"labels":{"nodes":[{"name":"approved"},{"name":"bug"}]}}'
  else
    write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  fi
  case "$appr" in
  none) set_ticket_stage "$_tid" "Approve" >/dev/null ;;
  human | human-nostage)
    set_ticket_approval "$_tid" "true" "human" >/dev/null
    [ "$edit" = "unbound" ] || _bind_plan "$root"
    [ "$appr" = "human-nostage" ] || set_ticket_stage "$_tid" "Ready" >/dev/null
    ;;
  policy)
    set_ticket_approval "$_tid" "true" "policy" >/dev/null
    set_ticket_stage "$_tid" "Ready" >/dev/null
    mp=$(get_ticket_manifest_path "$_tid")
    jq '.rev = 3' "$mp" >"$mp.tmp" && mv "$mp.tmp" "$mp"
    ;;
  esac
  [ "$edit" != "edit" ] || printf '# Plan\n- [ ] step two\n' >"$plan"
  [ "${AUTO_ENTRY_NO_ROOT:-}" != "1" ] || unset REPOS_ROOT
  _gate_entry >/dev/null 2>&1 || rc=$?
  if [ "$runs" = "2" ]; then
    _gate_entry >/dev/null 2>&1 || rc2=$?
    rc="$rc$rc2"
  fi
  printf '%s|%s\n' "$rc" "$(cat "$LOG_FILE")"
  cat "${_ws}/emit-calls.log" 2>/dev/null || true
  cat "$_flow_log" 2>/dev/null || true
  mp=$(REPOS_ROOT="$root" get_ticket_manifest_path "$_tid" 2>/dev/null) || mp=""
  if [ -n "$mp" ] && [ -f "$mp" ]; then
    printf 'MANIFEST=%s\n' "$(jq -c . "$mp")"
  else
    echo "MANIFEST=none"
  fi
  _teardown
}
# ── agent-assumed questions (slice B) ──────────────────────────────────────
# _assumed_item <kind> — one [agent-assumed] item against the context.md of
# _assumed_ticket_files: `assumed` (valid, no criterion changed),
# `assumed-ac` (valid, criterion 1 changed), `assumed-bad` (a denied topic
# in the decision: demoted).
_assumed_item() {
  case "$1" in
  assumed) echo '- [agent-assumed] Which file? **Decision:** change the footer only. **Basis:** "The panel footer component and its test." (Scope). **AC change:** none' ;;
  assumed-ac) echo '- [agent-assumed] One line or more? **Decision:** one line. **Basis:** "The panel footer component and its test." (Scope). **AC change:** AC 1 reads: "The footer shows one status line after a save."' ;;
  assumed-bad) echo '- [agent-assumed] Who may save? **Decision:** relax the permission check. **Basis:** "The panel footer component and its test." (Scope). **AC change:** none' ;;
  esac
}
_assumed_key() { printf '%s' "$(_assumed_item "$1")" | sha256sum | cut -c1-12; }
# _assumed_ticket_files <kind> — a context.md with a Scope section and two
# criteria, and the item under notes.md ## Open Questions.
_assumed_ticket_files() {
  local td="${_ws}/${_tid}--test"
  cat >"$td/context.md" <<'CTXEOF'
# CRE-47: Test Ticket

**Labels:** feature

---

## Description

The panel says when a save worked.

## Scope

- The panel footer component and its test.

## Acceptance Criteria

1. The page shows one status line after a save.
2. The line reads "Saved".

## Steps to Reproduce
1. Go to /panel/
2. Click Save
CTXEOF
  printf '\n## Open Questions\n%s\n' "$(_assumed_item "$1")" >>"$td/notes.md"
}
# _assumed_recorded <out> <kind> — one assumption-recorded event for the
# item's key, idem keyed, and one META|assumption|info line.
_assumed_recorded() {
  local k ac=- out="$1"
  k=$(_assumed_key "$2")
  [ "$2" != assumed-ac ] || ac=1
  [ "$(grep -c '|assumption-recorded|' <<<"$out")" = "1" ] &&
    grep -qF "emit_event|CRE-47|assumption-recorded|{\"key\":\"$k\",\"ac\":\"$ac\",\"source\":\"Scope\"}|idem=CRE-47:assumption:$k" <<<"$out" &&
    [ "$(grep -c "|META|assumption|info|$k ac=$ac source=Scope\$" <<<"$out")" = "1" ]
}

# _auto_passed <out> <class> <provenance> <open> — rc 0, the done line, one
# release with that provenance, no hold of any kind.
_auto_passed() {
  [ "${1%%|*}" = "0" ] &&
    [ "$(grep -c "|GATE|gate|done|auto-approved ($2 + auto, $3, open_human=$4)\$" <<<"$1")" = "1" ] &&
    [ "$(grep -c '|gate-released|' <<<"$1")" = "1" ] &&
    grep -q "^emit_event|CRE-47|gate-released|{\"provenance\":\"$3\"}|idem=CRE-47:gate-released:" <<<"$1" &&
    ! grep -q '|GATE|gate|fail|' <<<"$1" &&
    ! grep -q '|gate-held|' <<<"$1" &&
    ! grep -q 'POLICY_APPROVAL_NOT_RECORDED' <<<"$1"
}
# _auto_held <out> <reason> <log text> — rc 1, that hold, no approval of any
# kind written or logged.
_auto_held() {
  [ "${1%%|*}" = "1" ] &&
    grep -qF "|GATE|gate|fail|held: $3" <<<"$1" &&
    grep -q "^emit_event|CRE-47|gate-held|{\"reason\":\"$2\"}" <<<"$1" &&
    ! grep -q '|GATE|gate|done|' <<<"$1" &&
    ! grep -q 'auto-approved' <<<"$1" &&
    ! grep -q '|gate-released|' <<<"$1"
}
_auto_flow_calls() { grep -c '^flow-sh-called|' <<<"$1" || true; }

# Requirement "Auto mode approves by policy whatever the complexity class".
test_auto_complex_no_question_policy_approves() {
  local out
  out=$(_auto_entry complex none)
  _auto_passed "$out" complex policy 0 &&
    [ "$(_auto_flow_calls "$out")" = "1" ] &&
    grep -q '^flow-sh-called|CRE-47 human-approve --provenance policy$' <<<"$out" &&
    grep -q 'idem=CRE-47:gate-released:rev[0-9][0-9]*$' <<<"$out" &&
    grep -q '^MANIFEST=.*"approved":true' <<<"$out" &&
    grep -q '^MANIFEST=.*"approval_provenance":"policy"' <<<"$out" &&
    grep -q '^MANIFEST=.*"stage":"Ready"' <<<"$out" &&
    ! grep -q '^MANIFEST=.*"approved_plan"' <<<"$out" || {
    echo "complex/auto, no question: expected a policy approval and pass, got: $out"
    return 1
  }
}
test_auto_simple_no_question_policy_approves() {
  local out
  out=$(_auto_entry simple none)
  _auto_passed "$out" simple policy 0 && [ "$(_auto_flow_calls "$out")" = "1" ] || {
    echo "simple/auto, no question: expected a policy approval and pass, got: $out"
    return 1
  }
}
# A ticket with no manifest yet: flow.sh creates one, as the real one does.
test_auto_complex_no_manifest_flow_creates_it() {
  local out
  out=$(_auto_entry complex nomanifest)
  _auto_passed "$out" complex policy 0 &&
    grep -q '^MANIFEST=.*"approval_provenance":"policy"' <<<"$out" || {
    echo "complex/auto, no manifest: expected flow.sh to create it and the gate to pass, got: $out"
    return 1
  }
}
# Scenario "Gate re-run adds nothing": one approval, one release, two done lines.
test_auto_gate_rerun_adds_no_second_release() {
  local out cx
  for cx in complex simple; do
    out=$(_auto_entry "$cx" none none none 2)
    [ "${out%%|*}" = "00" ] &&
      [ "$(_auto_flow_calls "$out")" = "1" ] &&
      [ "$(grep -c '|gate-released|' <<<"$out")" = "1" ] &&
      [ "$(grep -c "|GATE|gate|done|auto-approved ($cx + auto, policy, open_human=0)\$" <<<"$out")" = "2" ] || {
      echo "$cx/auto, two runs: expected one approval and one release, got: $out"
      return 1
    }
  done
}
# Scenario "A ticket a person approved": the provenance is the manifest's.
test_auto_complex_human_approval_passes_as_human() {
  local out
  out=$(_auto_entry complex human)
  _auto_passed "$out" complex human 0 &&
    [ "$(_auto_flow_calls "$out")" = "0" ] &&
    grep -qE 'idem=CRE-47:gate-released:[0-9a-f]{12}:[0-9TZ:-]+$' <<<"$out" &&
    grep -q '^MANIFEST=.*"approval_provenance":"human"' <<<"$out" &&
    grep -q '^MANIFEST=.*"approved_plan"' <<<"$out" || {
    echo "complex/auto, human approval: expected a human release and no flow.sh call, got: $out"
    return 1
  }
}
# The auto twins of test_check28b_emits_released_human_once_per_approval and
# test_check28b_new_approval_emits_a_new_release.
test_auto_human_approval_emits_released_once_per_approval() {
  local out
  out=$(_auto_entry complex human none none 2)
  [ "${out%%|*}" = "00" ] &&
    [ "$(grep -c '|gate-released|' <<<"$out")" = "1" ] &&
    [ "$(grep -c '|GATE|gate|done|auto-approved (complex + auto, human, open_human=0)$' <<<"$out")" = "2" ] || {
    echo "complex/auto, human approval, two runs: expected one release, got: $out"
    return 1
  }
}
test_auto_new_human_approval_emits_a_new_release() {
  _setup
  _scaffold_exec_done "complex" "auto" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'
  _fake_manifest_exists_override="false"
  local mp count
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$REPOS_ROOT"
  set_ticket_stage "$_tid" "Ready" >/dev/null
  _gate_entry >/dev/null 2>&1 || true
  mp=$(get_ticket_manifest_path "$_tid")
  jq '.approved_plan.recorded_at = "2030-01-02T03:04:05Z"' "$mp" >"$mp.tmp" && mv "$mp.tmp" "$mp"
  _gate_entry >/dev/null 2>&1 || true
  count=$(grep -c '|gate-released|{"provenance":"human"}' "${_ws}/emit-calls.log" 2>/dev/null || true)
  _teardown
  [ "$count" = "2" ] || {
    echo "expected two human releases for two approvals, got $count"
    return 1
  }
}
# Scenario "A ticket the policy already approved": no second approval. The
# auto twin of test_check28b_policy_approval_does_not_pass_complex.
test_auto_policy_already_approved_writes_no_second_approval() {
  local out cx
  for cx in complex simple; do
    out=$(_auto_entry "$cx" policy)
    _auto_passed "$out" "$cx" policy 0 &&
      [ "$(_auto_flow_calls "$out")" = "0" ] &&
      grep -q 'idem=CRE-47:gate-released:rev3$' <<<"$out" || {
      echo "$cx/auto, policy approval at Ready: expected a pass with no second approval, got: $out"
      return 1
    }
  done
}
# Scenario "A person's approval of an older plan, no open question": the
# stale approval does not count; a policy approval replaces it (and drops
# approved_plan). The auto twins of test_plan_binding_edit_holds_naming_the_file
# and test_plan_binding_legacy_unbound_approval_holds.
test_auto_stale_human_approval_no_question_replaced_by_policy() {
  local out cx edit
  for cx in complex simple; do
    for edit in edit unbound; do
      out=$(_auto_entry "$cx" human none "$edit")
      _auto_passed "$out" "$cx" policy 0 &&
        [ "$(_auto_flow_calls "$out")" = "1" ] &&
        grep -q '^MANIFEST=.*"approval_provenance":"policy"' <<<"$out" &&
        ! grep -q '^MANIFEST=.*"approved_plan"' <<<"$out" &&
        ! grep -q 'PLAN_CHANGED_SINCE_APPROVAL' <<<"$out" &&
        ! grep -q '"provenance":"human"' <<<"$out" || {
        echo "$cx/auto, human approval of an older plan ($edit), no question: expected a policy approval in its place, got: $out"
        return 1
      }
    done
  done
}
# The same, with an open question: the hold is PLAN_CHANGED_SINCE_APPROVAL as
# before, and the person's approval is left as it is.
test_auto_stale_human_approval_with_question_holds_plan_changed() {
  local out cx
  for cx in complex simple; do
    out=$(_auto_entry "$cx" human question edit)
    _auto_held "$out" plan-changed-since-approval "PLAN_CHANGED_SINCE_APPROVAL — the plan changed after a person approved it:" &&
      [ "$(_auto_flow_calls "$out")" = "0" ] &&
      grep -q 'approve.sh CRE-47' <<<"$out" &&
      grep -q '^MANIFEST=.*"approval_provenance":"human"' <<<"$out" || {
      echo "$cx/auto, human approval of an older plan, open question: expected a PLAN_CHANGED_SINCE_APPROVAL hold, got: $out"
      return 1
    }
  done
  out=$(_auto_entry complex human question unbound)
  _auto_held "$out" plan-changed-since-approval "PLAN_CHANGED_SINCE_APPROVAL — the approval predates plan binding" || {
    echo "complex/auto, unbound human approval, open question: expected a hold that names plan binding, got: $out"
    return 1
  }
}
# Task 1.7, against the real flow.sh: `human-approve --provenance policy`
# replaces a person's approval and clears approved_plan, and the gate passes
# on what the manifest then says.
test_auto_stale_human_approval_replaced_by_real_flow_sh() {
  _setup
  _scaffold_exec_done "complex" "auto" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  printf '# Plan\n- [ ] step one\n' >"${_ws}/openspec/changes/cre-47-test/tasks.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'
  _fake_manifest_exists_override="false"
  FLOW_SH="$LIB_DIR/../skills/ticket-flow/flow.sh"
  local rc=0 mp before after ok=0
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  set_ticket_approval "$_tid" "true" "human" >/dev/null
  _bind_plan "$REPOS_ROOT"
  set_ticket_stage "$_tid" "Ready" >/dev/null
  mp=$(get_ticket_manifest_path "$_tid")
  before=$(jq -c '[.approval_provenance, (.approved_plan | type)]' "$mp")
  printf '# Plan\n- [ ] step two\n' >"${_ws}/openspec/changes/cre-47-test/tasks.md"
  mkdir -p "${_ws}/flow-logs"
  FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none TICKET_FLOW_LOCK_DIR="${_ws}/flow-logs" \
    FLEET_PIPELINE_LOG_DIR="${_ws}/flow-logs" _gate_entry >/dev/null 2>&1 || rc=$?
  after=$(jq -c '[.approved, .approval_provenance, .stage, (.approved_plan | type)]' "$mp")
  [ "$before" = '["human","object"]' ] && [ "$rc" -eq 0 ] &&
    [ "$after" = '[true,"policy","Ready","null"]' ] &&
    grep -q '|GATE|gate|done|auto-approved (complex + auto, policy, open_human=0)$' "$LOG_FILE" &&
    grep -q '"event":"human-approved"' "${_ws}/flow-logs/${_tid}-outbox.jsonl" &&
    grep -q '"provenance":"policy"' "${_ws}/flow-logs/${_tid}-outbox.jsonl" &&
    grep -qE 'gate-released\|\{"provenance":"policy"\}\|idem=CRE-47:gate-released:rev[0-9]+$' "${_ws}/emit-calls.log" || {
    echo "real flow.sh: expected the policy approval to replace the person's, got rc=$rc before=$before after=$after log=$(cat "$LOG_FILE")"
    ok=1
  }
  _teardown
  return $ok
}
# Scenario "The policy approval was not recorded": fail closed, for a ticket
# of either class. A write that did not take is a hold, never a logged pass.
_auto_not_recorded() { # <out> <cause pattern>
  _auto_held "$1" default-fallback "default" &&
    [ "$(grep -c '|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — ' <<<"$1")" = "1" ] &&
    grep -q "|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — $2" <<<"$1" &&
    ! grep -q '^MANIFEST=.*"approved":true' <<<"$1"
}
test_auto_policy_write_not_recorded_holds() {
  local out cx
  for cx in complex simple; do
    out=$(MOCK_FLOW_NO_WRITE=1 _auto_entry "$cx" none)
    _auto_not_recorded "$out" "the manifest does not record a policy approval at stage Ready" &&
      [ "$(_auto_flow_calls "$out")" = "1" ] || {
      echo "$cx/auto, flow.sh wrote nothing: expected a default hold with one gate-warn, got: $out"
      return 1
    }
  done
}
# Semi-auto, simple ticket (Check 5): the same rule. A policy approval the
# gate cannot read back is a hold, never a logged pass.
test_semi_auto_policy_write_not_recorded_holds() {
  local out
  out=$(AUTO_ENTRY_MODE=semi-auto MOCK_FLOW_NO_WRITE=1 _auto_entry simple none)
  _auto_not_recorded "$out" "the manifest does not record an approval at stage Ready" &&
    [ "$(_auto_flow_calls "$out")" = "1" ] || {
    echo "simple/semi-auto, flow.sh wrote nothing: expected a default hold with one gate-warn, got: $out"
    return 1
  }
  out=$(AUTO_ENTRY_MODE=semi-auto MOCK_FLOW_NO_WRITE=1 MOCK_FLOW_RC=13 _auto_entry simple none)
  _auto_not_recorded "$out" "flow.sh human-approve exit 13" || {
    echo "simple/semi-auto, flow.sh exit 13: expected a default hold naming the exit code, got: $out"
    return 1
  }
  out=$(AUTO_ENTRY_MODE=semi-auto MOCK_FLOW_NO_WRITE=1 _auto_entry simple nomanifest)
  _auto_not_recorded "$out" "no local manifest for CRE-47" || {
    echo "simple/semi-auto, no manifest: expected a default hold naming the missing manifest, got: $out"
    return 1
  }
  # A write that took passes as before, and so does an approval already there.
  out=$(AUTO_ENTRY_MODE=semi-auto _auto_entry simple none)
  [ "${out%%|*}" = "0" ] && grep -q '|GATE|gate|done|auto-approved$' <<<"$out" &&
    grep -q '^MANIFEST=.*"approval_provenance":"policy"' <<<"$out" &&
    ! grep -q 'POLICY_APPROVAL_NOT_RECORDED' <<<"$out" || {
    echo "simple/semi-auto, healthy: expected the pass as before, got: $out"
    return 1
  }
  out=$(AUTO_ENTRY_MODE=semi-auto MOCK_FLOW_NO_WRITE=1 _auto_entry simple policy)
  [ "${out%%|*}" = "0" ] && [ "$(_auto_flow_calls "$out")" = "0" ] &&
    ! grep -q 'POLICY_APPROVAL_NOT_RECORDED' <<<"$out" || {
    echo "simple/semi-auto, approved at Ready: expected a pass with no write, got: $out"
    return 1
  }
}
test_auto_policy_write_flow_failed_holds() {
  local out
  out=$(MOCK_FLOW_NO_WRITE=1 MOCK_FLOW_RC=13 _auto_entry complex none)
  _auto_not_recorded "$out" "flow.sh human-approve exit 13" || {
    echo "complex/auto, flow.sh exit 13: expected a default hold naming the exit code, got: $out"
    return 1
  }
}
# The auto twin of test_check28b_live_label_ignored_manifest_missing_warns: a
# live `approved` label with no manifest approves nothing.
test_auto_missing_manifest_fails_closed() {
  local out cx
  for cx in complex simple; do
    out=$(MOCK_FLOW_NO_WRITE=1 _auto_entry "$cx" nomanifest)
    _auto_not_recorded "$out" "no local manifest for CRE-47" && grep -qx 'MANIFEST=none' <<<"$out" || {
      echo "$cx/auto, no manifest: expected a default hold naming the missing manifest, got: $out"
      return 1
    }
  done
}
test_auto_repos_root_unset_fails_closed() {
  local out cx
  for cx in complex simple; do
    out=$(AUTO_ENTRY_NO_ROOT=1 _auto_entry "$cx" none)
    _auto_held "$out" default-fallback "default" &&
      [ "$(grep -c '|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — REPOS_ROOT not set' <<<"$out")" = "1" ] || {
      echo "$cx/auto, REPOS_ROOT unset: expected a default hold naming REPOS_ROOT, got: $out"
      return 1
    }
  done
}
test_auto_flow_sh_missing_fails_closed() {
  _setup
  _scaffold_exec_done "complex" "auto" "openspec" "${_ws}/openspec-change.md"
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  _fake_manifest_exists_override="false"
  FLOW_SH="${_ws}/no-such-flow.sh"
  local rc=0 ok=0
  _gate_entry >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] && grep -q '|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — flow.sh not found$' "$LOG_FILE" &&
    grep -q '|GATE|gate|fail|held: default$' "$LOG_FILE" && ! grep -q 'auto-approved' "$LOG_FILE" || ok=1
  _teardown
  return $ok
}
# The auto twin of test_check28b_approved_without_stage_holds: an approval
# with no matching stage is not an approval; the gate writes its own.
test_auto_human_approval_without_stage_gets_policy_approval() {
  local out
  out=$(_auto_entry complex human-nostage)
  _auto_passed "$out" complex policy 0 && [ "$(_auto_flow_calls "$out")" = "1" ] &&
    ! grep -q 'MANIFEST_MISSING' <<<"$out" || {
    echo "complex/auto, approved without a stage: expected a policy approval, got: $out"
    return 1
  }
  out=$(MOCK_FLOW_NO_WRITE=1 _auto_entry complex human-nostage)
  _auto_held "$out" default-fallback "default" || {
    echo "complex/auto, approved without a stage, write not taken: expected a hold, got: $out"
    return 1
  }
}
# Stage guard: flow.sh only warns on a `from` mismatch, so a policy approval
# written for a ticket past the approval point would move it back to Ready
# (seen with the real flow.sh on a manifest at Done). In auto mode the gate
# writes nothing from such a stage and holds; the manifest is left as it is.
# _auto_entry_at_stage <class> <stage> [real] — the entry gate in auto mode
# for a ticket with no approval at <stage>; `real` uses the real flow.sh.
_auto_entry_at_stage() {
  _setup
  local cx="$1" stage="$2" real="${3:-}" rc=0 mp
  local plan="${_ws}/openspec/changes/cre-47-test/tasks.md" type="openspec"
  [ "$cx" = "complex" ] || {
    plan="${_ws}/${_tid}--test/simple-fix.md"
    type="simple-fix"
  }
  _scaffold_exec_done "$cx" "auto" "$type" "$plan"
  printf '# Plan\n- [ ] step one\n' >"$plan"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'
  _fake_manifest_exists_override="false"
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  set_ticket_stage "$_tid" "$stage" >/dev/null
  mp=$(get_ticket_manifest_path "$_tid")
  if [ "$real" = "real" ]; then
    FLOW_SH="$LIB_DIR/../skills/ticket-flow/flow.sh"
    mkdir -p "${_ws}/flow-logs"
    FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none TICKET_FLOW_LOCK_DIR="${_ws}/flow-logs" \
      FLEET_PIPELINE_LOG_DIR="${_ws}/flow-logs" _gate_entry >/dev/null 2>&1 || rc=$?
  else
    _gate_entry >/dev/null 2>&1 || rc=$?
  fi
  printf '%s|%s\n' "$rc" "$(cat "$LOG_FILE")"
  cat "${_ws}/emit-calls.log" 2>/dev/null || true
  cat "$_flow_log" 2>/dev/null || true
  [ ! -f "${_ws}/flow-logs/${_tid}-outbox.jsonl" ] || echo "REAL_OUTBOX=$(wc -l <"${_ws}/flow-logs/${_tid}-outbox.jsonl")"
  printf 'MANIFEST=%s\n' "$(jq -c . "$mp")"
  _teardown
}
test_auto_past_approval_stage_writes_nothing_and_holds() {
  local out cx stage
  for cx in complex simple; do
    for stage in Review UAT Done Canceled; do
      out=$(_auto_entry_at_stage "$cx" "$stage")
      _auto_not_recorded "$out" "the ticket is at stage $stage, past the approval point; no approval was written\$" &&
        [ "$(_auto_flow_calls "$out")" = "0" ] &&
        grep -q "^MANIFEST=.*\"stage\":\"$stage\"" <<<"$out" || {
        echo "$cx/auto at $stage: expected a hold, no flow.sh call and the stage kept, got: $out"
        return 1
      }
    done
  done
}
# The same against the real flow.sh, which would otherwise exit 0 and set
# the stage back to Ready.
test_auto_past_approval_stage_real_flow_sh_keeps_the_stage() {
  local out stage
  for stage in Review Done; do
    out=$(_auto_entry_at_stage complex "$stage" real)
    _auto_not_recorded "$out" "the ticket is at stage $stage, past the approval point" &&
      grep -q "^MANIFEST=.*\"stage\":\"$stage\"" <<<"$out" &&
      ! grep -q '^REAL_OUTBOX=' <<<"$out" || {
      echo "complex/auto at $stage, real flow.sh: expected the stage kept and no event, got: $out"
      return 1
    }
  done
}
# A stage that is not a plain word is not printed.
test_auto_unknown_stage_writes_nothing_and_names_no_text() {
  local out
  out=$(_auto_entry_at_stage complex 'Re|view x')
  _auto_held "$out" default-fallback "default" &&
    [ "$(_auto_flow_calls "$out")" = "0" ] &&
    grep -q 'POLICY_APPROVAL_NOT_RECORDED — the ticket is at stage not a known stage, past the approval point' <<<"$out" || {
    echo "complex/auto at an unknown stage: expected a hold with no stage text, got: $out"
    return 1
  }
}
# The stages at or before the approval point still get the policy approval.
test_auto_stage_at_or_before_approval_point_is_approved() {
  local out cx stage
  for cx in complex simple; do
    for stage in Backlog Todo Approve Ready; do
      out=$(_auto_entry_at_stage "$cx" "$stage")
      _auto_passed "$out" "$cx" policy 0 && [ "$(_auto_flow_calls "$out")" = "1" ] &&
        grep -q '^MANIFEST=.*"stage":"Ready"' <<<"$out" || {
        echo "$cx/auto at $stage: expected a policy approval and pass, got: $out"
        return 1
      }
    done
  done
}
# semi-auto is not touched by the guard: Check 5 writes as before.
test_semi_auto_simple_past_stage_unchanged_by_the_guard() {
  _setup
  _scaffold_exec_done "simple" "semi-auto" "simple-fix" "${_ws}/${_tid}--test/simple-fix.md"
  _fake_issue='{"id":"CRE-47","title":"Test","state":{"name":"Backlog"},"labels":{"nodes":[{"name":"bug"}]}}'
  _fake_manifest_exists_override="false"
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  set_ticket_stage "$_tid" "Review" >/dev/null
  local rc=0 ok=0
  _gate_entry >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && grep -q '|GATE|gate|done|auto-approved$' "$LOG_FILE" &&
    [ "$(grep -c '^flow-sh-called|CRE-47 human-approve --provenance policy$' "$_flow_log")" = "1" ] &&
    ! grep -q 'POLICY_APPROVAL_NOT_RECORDED' "$LOG_FILE" || {
    echo "simple/semi-auto at Review: expected the unchanged Check 5 pass, got rc=$rc log=$(cat "$LOG_FILE")"
    ok=1
  }
  _teardown
  return $ok
}
# Scenario "Complexity cannot be read": never a policy approval. A class that
# is neither word (the coherence check accepts `openspec` as complex) is not
# approved by policy either.
test_auto_unreadable_complexity_never_policy_approved() {
  _setup
  _scaffold_exec_done "complex" "auto" "openspec" "${_ws}/openspec-change.md"
  _fake_complexity=""
  local rc=0 ok=0
  _gate_entry >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] && grep -q 'COMPLEXITY_MISSING' "$LOG_FILE" && [ ! -s "$_flow_log" ] &&
    ! grep -q 'auto-approved' "$LOG_FILE" || ok=1
  _teardown
  [ "$ok" -eq 0 ] || {
    echo "auto, complexity unreadable: expected COMPLEXITY_MISSING and no approval"
    return 1
  }
  _setup
  _scaffold_exec_done "openspec" "auto" "openspec" "${_ws}/openspec-change.md"
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  _fake_manifest_exists_override="false"
  rc=0
  _gate_entry >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] && grep -q '|GATE|gate|fail|held: default$' "$LOG_FILE" && [ ! -s "$_flow_log" ] &&
    ! grep -q 'auto-approved' "$LOG_FILE" || ok=1
  _teardown
  [ "$ok" -eq 0 ] || {
    echo "auto, class 'openspec': expected a default hold and no policy approval"
    return 1
  }
}

# Requirement "Semi-auto and manual modes keep the person's approval".
test_semi_auto_complex_holds_with_reason_complex_ticket() {
  _setup
  _scaffold_exec_done "complex" "semi-auto" "openspec" "${_ws}/openspec-change.md"
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  _fake_manifest_exists_override="false"
  local rc=0 ok=0
  _gate_entry >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] && grep -q '|GATE|gate|fail|held: complex ticket$' "$LOG_FILE" &&
    grep -q '^emit_event|CRE-47|gate-held|{"reason":"complex-ticket"}$' "${_ws}/emit-calls.log" &&
    [ ! -s "$_flow_log" ] && ! jq -e '.approved == true' "$(get_ticket_manifest_path "$_tid")" >/dev/null 2>&1 || ok=1
  _teardown
  return $ok
}
test_manual_holds_with_reason_manual_mode() {
  local cx
  for cx in simple complex; do
    _setup
    if [ "$cx" = "simple" ]; then
      _scaffold_exec_done "simple" "manual" "simple-fix" "${_ws}/simple-fix.md"
    else
      _scaffold_exec_done "complex" "manual" "openspec" "${_ws}/openspec-change.md"
    fi
    local rc=0 ok=0 reason="manual-mode" text="manual mode"
    [ "$cx" = "simple" ] || { reason="complex-ticket" text="complex ticket"; }
    _gate_entry >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] && grep -q "|GATE|gate|fail|held: $text\$" "$LOG_FILE" &&
      grep -q "^emit_event|CRE-47|gate-held|{\"reason\":\"$reason\"}\$" "${_ws}/emit-calls.log" &&
      [ ! -s "$_flow_log" ] || ok=1
    _teardown
    [ "$ok" -eq 0 ] || {
      echo "$cx/manual: expected a hold with reason $reason"
      return 1
    }
  done
}
# The semi-auto pass of a simple ticket is the line and the event it was
# before this change: no class, no provenance, no count. Its release ends an
# open hold, keyed on it (GitHub #947).
test_semi_auto_simple_done_line_and_event_unchanged() {
  _setup
  _scaffold_exec_done "simple" "semi-auto" "simple-fix" "${_ws}/simple-fix.md"
  _seed_entry_hold linear-fetch-failed 7
  local rc=0 ok=0
  _gate_entry >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] && grep -q '|GATE|gate|done|auto-approved$' "$LOG_FILE" &&
    grep -qx 'emit_event|CRE-47|gate-released|{"provenance":"policy"}|idem=CRE-47:gate-released:h7' "${_ws}/emit-calls.log" &&
    grep -q '^flow-sh-called|CRE-47 human-approve --provenance policy$' "$_flow_log" || ok=1
  _teardown
  return $ok
}
# GitHub #947: the semi-auto policy pass with no open hold writes no
# release (the pass is the done line and flow.sh's human-approved record).
# Run again over an open hold, it writes exactly one.
test_semi_auto_simple_releases_only_an_open_hold() {
  _setup
  _scaffold_exec_done "simple" "semi-auto" "simple-fix" "${_ws}/simple-fix.md"
  local rc1=0 rc2=0 rc3=0 ok=0 n0 n1
  touch "${_ws}/emit-calls.log"
  _gate_entry >/dev/null 2>&1 || rc1=$?
  n0=$(grep -c '|gate-released|' "${_ws}/emit-calls.log" 2>/dev/null || true)
  _seed_entry_hold linear-fetch-failed 2
  _gate_entry >/dev/null 2>&1 || rc2=$?
  _gate_entry >/dev/null 2>&1 || rc3=$?
  n1=$(grep -c '|gate-released|' "${_ws}/emit-calls.log" 2>/dev/null || true)
  [ "$rc1$rc2$rc3" = "000" ] && [ "$n0" = "0" ] && [ "$n1" = "1" ] &&
    [ "$(grep -c '|GATE|gate|done|auto-approved$' "$LOG_FILE")" = "3" ] &&
    [ "$(grep -c ' gate-released ' "${_ws}/emit-attempts.log")" = "1" ] || {
    ok=1
    echo "rc=$rc1$rc2$rc3 releases: $n0 then $n1: $(cat "${_ws}/emit-calls.log" 2>/dev/null)"
  }
  _teardown
  return $ok
}
# GitHub #947: the reapprove pass with no open hold writes no release; over
# an open hold it writes one, however often it runs.
test_reapprove_releases_only_an_open_hold() {
  _setup
  local plan="${_ws}/${_tid}--test/simple-fix.md" repos_root rc=0 ok=0 n0 n1
  touch "${_ws}/emit-calls.log"
  _scaffold_exec_done simple auto "simple-fix" "$plan"
  printf 'plan\n' >"$plan"
  repos_root=$(mktemp -d)
  REPOS_ROOT="$repos_root" write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_approval "$_tid" "true" "policy" >/dev/null
  REPOS_ROOT="$repos_root" set_ticket_stage "$_tid" "Ready" >/dev/null
  REPOS_ROOT="$repos_root" _gate_reapprove >/dev/null 2>&1 || rc=$?
  n0=$(grep -c '|gate-released|' "${_ws}/emit-calls.log" 2>/dev/null || true)
  _seed_entry_hold reapprove-needs-human 5
  REPOS_ROOT="$repos_root" _gate_reapprove >/dev/null 2>&1 || rc=$((rc + $?))
  REPOS_ROOT="$repos_root" _gate_reapprove >/dev/null 2>&1 || rc=$((rc + $?))
  n1=$(grep -c '|gate-released|' "${_ws}/emit-calls.log" 2>/dev/null || true)
  [ "$rc" = "0" ] && [ "$n0" = "0" ] && [ "$n1" = "1" ] &&
    grep -qx 'emit_event|CRE-47|gate-released|{"provenance":"policy"}|idem=CRE-47:gate-released:h5' "${_ws}/emit-calls.log" &&
    [ "$(grep -c '|GATE|reapprove|done|' "$LOG_FILE")" = "3" ] &&
    [ "$(grep -c ' gate-released ' "${_ws}/emit-attempts.log")" = "1" ] || {
    ok=1
    echo "rc=$rc releases: $n0 then $n1: $(cat "${_ws}/emit-calls.log" 2>/dev/null)"
  }
  rm -rf "$repos_root"
  _teardown
  return $ok
}
# Semi-auto fails closed on the read-back too: with no manifest at all a
# write that did not take is a hold, not a logged pass.
test_semi_auto_simple_holds_when_flow_writes_nothing() {
  _setup
  _scaffold_exec_done "simple" "semi-auto" "simple-fix" "${_ws}/simple-fix.md"
  local rc=0 ok=0
  MOCK_FLOW_NO_WRITE=1 _gate_entry >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] && ! grep -q 'auto-approved' "$LOG_FILE" &&
    grep -q '|GATE|gate|fail|held: default$' "$LOG_FILE" &&
    [ "$(grep -c 'POLICY_APPROVAL_NOT_RECORDED' "$LOG_FILE")" = "1" ] || ok=1
  _teardown
  return $ok
}

# Requirement "An open question holds a ticket of any class".
test_auto_open_question_holds_any_class() {
  local out cx
  for cx in complex simple; do
    out=$(_auto_entry "$cx" none question)
    _auto_held "$out" open-human-questions "open [needs-human] question(s) (1) in notes.md ## Open Questions" &&
      [ "$(_auto_flow_calls "$out")" = "0" ] &&
      grep -q 'approve.sh CRE-47' <<<"$out" &&
      ! grep -q '^MANIFEST=.*"approved":true' <<<"$out" || {
      echo "$cx/auto, one open question: expected an open-human-questions hold and no approval, got: $out"
      return 1
    }
  done
}
# Scenario "The count cannot be read for a complex ticket": a hold, and no
# policy approval. A simple ticket reads an unreadable count as 0, as before.
test_auto_unreadable_question_count_holds_complex() {
  local out
  out=$(_auto_entry complex none unreadable)
  _auto_held "$out" open-human-questions "open [needs-human] question(s) (unreadable)" &&
    [ "$(_auto_flow_calls "$out")" = "0" ] &&
    ! grep -q '^MANIFEST=.*"approved":true' <<<"$out" || {
    echo "complex/auto, unreadable count: expected a hold and no policy approval, got: $out"
    return 1
  }
  out=$(_auto_entry complex policy unreadable)
  _auto_held "$out" open-human-questions "open [needs-human] question(s) (unreadable)" || {
    echo "complex/auto, policy approval, unreadable count: expected a hold, got: $out"
    return 1
  }
  out=$(_auto_entry simple none unreadable)
  _auto_passed "$out" simple policy 0 || {
    echo "simple/auto, unreadable count: expected it read as 0 and a policy pass, got: $out"
    return 1
  }
}
# Scenario "A policy approval does not cover an open question".
test_auto_policy_approval_does_not_cover_open_question() {
  local out cx
  for cx in complex simple; do
    out=$(_auto_entry "$cx" policy question)
    _auto_held "$out" open-human-questions "open [needs-human] question(s) (1)" &&
      [ "$(_auto_flow_calls "$out")" = "0" ] || {
      echo "$cx/auto, policy approval + open question: expected an open-human-questions hold, got: $out"
      return 1
    }
  done
}
# Scenario "The person answers": a person's approval of this plan passes over
# the open question (gate-reconcile then decides on it), as provenance human,
# and the done line carries the real count.
test_auto_open_question_with_human_approval_passes_as_human() {
  local out cx
  for cx in complex simple; do
    out=$(_auto_entry "$cx" human question)
    _auto_passed "$out" "$cx" human 1 && [ "$(_auto_flow_calls "$out")" = "0" ] || {
      echo "$cx/auto, open question + human approval: expected a human pass with open_human=1, got: $out"
      return 1
    }
  done
}
# A complex ticket with no manifest and an open question warns MANIFEST_MISSING
# (as Check 2.8b did) and holds for the question.
test_auto_open_question_missing_manifest_warns() {
  local out
  out=$(_auto_entry complex nomanifest question)
  _auto_held "$out" open-human-questions "open [needs-human] question(s) (1)" &&
    grep -q '|META|manifest|warn|MANIFEST_MISSING' <<<"$out" || {
    echo "complex/auto, no manifest, open question: expected the hold and a MANIFEST_MISSING warning, got: $out"
    return 1
  }
}
# The auto twins of test_entry_fleet_detect_format and
# test_entry_fetch_recovery_applies_same_criteria_not_a_pass.
test_auto_hold_line_has_fleet_detect_format() {
  local out
  out=$(_auto_entry complex none question)
  grep -q '|GATE|gate|fail|held:' <<<"$out" || {
    echo "no gate-held line with held: prefix: $out"
    return 1
  }
}
test_auto_fetch_recovery_applies_same_criteria_not_a_pass() {
  _setup
  _scaffold_exec_done "complex" "auto" "openspec" "${_ws}/openspec-change.md"
  printf '\n## Open Questions\n- [needs-human] Which currency applies?\n' >>"${_ws}/${_tid}--test/notes.md"
  get_issue() { return 1; }
  local rc1=0 rc2=0 ok=0
  _gate_entry >/dev/null 2>&1 || rc1=$?
  get_issue() { echo '{"id":"CRE-47","identifier":"CRE-47","labels":{"nodes":[]}}'; }
  _gate_entry >/dev/null 2>&1 || rc2=$?
  [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ] &&
    grep -q '|GATE|gate|fail|held: open \[needs-human\] question(s) (1)' "$LOG_FILE" &&
    ! grep -q 'LINEAR_FETCH_FAILED' "$LOG_FILE" && ! grep -q 'auto-approved' "$LOG_FILE" &&
    [ ! -s "$_flow_log" ] || ok=1
  _teardown
  return $ok
}

# "An agent appends META|autonomy|info|auto": the strictest mode in the log
# decides, in every gate mode.
test_forged_auto_line_does_not_loosen_the_entry_gate() {
  local first cx text reason
  for first in semi-auto manual; do
    for cx in complex simple; do
      [ "$first/$cx" != "semi-auto/simple" ] || continue
      _setup
      if [ "$cx" = "simple" ]; then
        _scaffold_exec_done "simple" "$first" "simple-fix" "${_ws}/simple-fix.md"
      else
        _scaffold_exec_done "complex" "$first" "openspec" "${_ws}/openspec-change.md"
      fi
      _plog_raw "META" "autonomy" "info" "auto"
      text="complex ticket" reason="complex-ticket"
      [ "$cx" = "complex" ] || { text="manual mode" reason="manual-mode"; }
      local rc=0 ok=0
      _gate_entry >/dev/null 2>&1 || rc=$?
      [ "$rc" -eq 1 ] && grep -q "|GATE|gate|fail|held: $text\$" "$LOG_FILE" &&
        grep -q "gate-held|{\"reason\":\"$reason\"}" "${_ws}/emit-calls.log" &&
        [ ! -s "$_flow_log" ] && ! grep -q 'auto-approved' "$LOG_FILE" || ok=1
      _teardown
      [ "$ok" -eq 0 ] || {
        echo "$first then a forged auto line, $cx: expected the $first hold ($reason), got rc=$rc"
        return 1
      }
    done
  done
}
test_forged_auto_line_does_not_loosen_implement_or_reapprove() {
  local out rc=0
  out=$(
    _scaffold_exec_done_orig=$(declare -f _scaffold_exec_done)
    eval "${_scaffold_exec_done_orig/_scaffold_exec_done/_scaffold_exec_done_real}"
    _scaffold_exec_done() {
      _scaffold_exec_done_real "$@"
      _plog_raw "META" "autonomy" "info" "auto"
    }
    _implement_auth complex semi-auto policy Ready
  ) || rc=$?
  [ "$rc" -eq 1 ] && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" || {
    echo "semi-auto then a forged auto line, implement: expected a refusal, got rc=$rc out=$out"
    return 1
  }
  out=$(
    _scaffold_exec_done_orig=$(declare -f _scaffold_exec_done)
    eval "${_scaffold_exec_done_orig/_scaffold_exec_done/_scaffold_exec_done_real}"
    _scaffold_exec_done() {
      _scaffold_exec_done_real "$@"
      _plog_raw "META" "autonomy" "info" "auto"
    }
    _reapprove_case complex semi-auto policy
  )
  [ "${out%%|*}" = "1" ] && grep -q 'gate-held|{"reason":"reapprove-needs-human"}' <<<"$out" &&
    ! grep -q 'gate-released' <<<"$out" || {
    echo "semi-auto then a forged auto line, reapprove: expected a hold, got: $out"
    return 1
  }
}
# A later stricter line tightens a ticket that started in auto.
test_later_stricter_line_tightens_the_entry_gate() {
  _setup
  _scaffold_exec_done "complex" "auto" "openspec" "${_ws}/openspec-change.md"
  _plog_raw "META" "mode-change" "warn" "semi-auto (was auto)"
  _plog_raw "META" "autonomy" "info" "semi-auto"
  local rc=0 ok=0
  _gate_entry >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] && grep -q '|GATE|gate|fail|held: complex ticket$' "$LOG_FILE" && [ ! -s "$_flow_log" ] || ok=1
  _teardown
  return $ok
}

# Requirement "Rework and implement checks use the same rule" (D4).
# _with_questions <unreadable|question> <command...> — runs the command with
# the open-question counter failing, or answering 1.
_with_questions() {
  local how="$1"
  shift
  (
    if [ "$how" = "unreadable" ]; then
      get_open_needs_human_count() {
        echo 0
        return 1
      }
    else
      get_open_needs_human_count() { echo 1; }
    fi
    "$@"
  )
}
test_implement_complex_auto_and_semi_auto() {
  _implement_allowed complex auto policy Ready &&
    _implement_refused complex semi-auto policy Ready &&
    _implement_allowed complex auto human Ready &&
    _implement_allowed complex semi-auto human Ready &&
    _implement_refused complex auto none Ready &&
    _implement_refused complex auto policy Approve
}
test_implement_complex_auto_open_or_unreadable_question_needs_a_person() {
  local out rc how
  for how in question unreadable; do
    rc=0
    out=$(_with_questions "$how" _implement_auth complex auto policy Ready) || rc=$?
    [ "$rc" -eq 1 ] && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" && grep -q '^REASON=needs a person' <<<"$out" || {
      echo "implement, complex/auto, policy, $how: expected a refusal, got rc=$rc out=$out"
      return 1
    }
    rc=0
    out=$(_with_questions "$how" _implement_auth complex auto human Ready) || rc=$?
    [ "$rc" -eq 0 ] || {
      echo "implement, complex/auto, human, $how: expected approved, got rc=$rc out=$out"
      return 1
    }
  done
  # A simple ticket reads an unreadable count as 0, as before.
  rc=0
  out=$(_with_questions unreadable _implement_auth simple auto policy Ready) || rc=$?
  [ "$rc" -eq 0 ] || {
    echo "implement, simple/auto, policy, unreadable count: expected approved, got rc=$rc out=$out"
    return 1
  }
  rc=0
  out=$(_with_questions unreadable _implement_auth simple semi-auto policy Ready) || rc=$?
  [ "$rc" -eq 0 ] || {
    echo "implement, simple/semi-auto, policy, unreadable count: expected approved, got rc=$rc out=$out"
    return 1
  }
}
# The auto twin of test_implement_mode_cli: the CLI, as its own process.
test_implement_mode_cli_complex_auto_policy() {
  _setup
  _scaffold_exec_done "complex" "auto" "openspec" "${_ws}/openspec/changes/cre-47-test/tasks.md"
  local rc=0 out td ok=0
  td="${_ws}/${_tid}--test"
  printf '## Complexity\n**Score:** complex\n' >"$td/notes.md"
  write_ticket_manifest "$_tid" "INIT-1" "feature" '[]' >/dev/null
  set_ticket_approval "$_tid" "true" "policy" >/dev/null
  set_ticket_stage "$_tid" "Ready" >/dev/null
  out=$(cd "$_ws" && CLAUDE_SKILLS_LIB="$LIB_DIR" TAP_LOG="$LOG_FILE" \
    bash "$LIB_DIR/gate-check.sh" "$_tid" - - --mode implement 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "IMPLEMENT_AUTH=approved" ] || {
    echo "cli, complex/auto + policy: expected exit 0 IMPLEMENT_AUTH=approved, got rc=$rc out=$out"
    ok=1
  }
  # One open question: a person's again.
  printf '\n## Open Questions\n- [needs-human] Which currency applies?\n' >>"$td/notes.md"
  rc=0
  out=$(cd "$_ws" && CLAUDE_SKILLS_LIB="$LIB_DIR" TAP_LOG="$LOG_FILE" \
    bash "$LIB_DIR/gate-check.sh" "$_tid" - - --mode implement 2>&1) || rc=$?
  [ "$rc" -eq 1 ] && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" || {
    echo "cli, complex/auto + policy + open question: expected exit 1, got rc=$rc out=$out"
    ok=1
  }
  # No log at all reads as manual: refused.
  sed -i '$d' "$td/notes.md"
  sed -i '$d' "$td/notes.md"
  rc=0
  out=$(cd "$_ws" && CLAUDE_SKILLS_LIB="$LIB_DIR" TAP_LOG="${_ws}/no-such.log" \
    bash "$LIB_DIR/gate-check.sh" "$_tid" - - --mode implement 2>&1) || rc=$?
  [ "$rc" -eq 1 ] && grep -qx 'IMPLEMENT_AUTH=none' <<<"$out" || {
    echo "cli, complex + policy, no log: expected exit 1 (manual), got rc=$rc out=$out"
    ok=1
  }
  _teardown
  return $ok
}
# The auto twin of test_reapprove_policy_holds_ticket_that_needs_a_person.
test_reapprove_policy_releases_complex_auto_as_policy() {
  local out
  out=$(_reapprove_case complex auto policy)
  [ "${out%%|*}" = "0" ] &&
    grep -q 'gate-released|{"provenance":"policy"}' <<<"$out" &&
    ! grep -q '"provenance":"human"' <<<"$out" &&
    grep -q '|GATE|reapprove|done|' <<<"$out" &&
    ! grep -q 'gate-held' <<<"$out" &&
    [ "${out##*|}" = "PASS" ] || {
    echo "complex/auto policy: expected a policy release, got: $out"
    return 1
  }
}
test_reapprove_complex_semi_auto_policy_holds() {
  local out
  out=$(_reapprove_case complex semi-auto policy)
  [ "${out%%|*}" = "1" ] &&
    grep -q '|GATE|reapprove|fail|held: the amended plan needs a person' <<<"$out" &&
    grep -q 'gate-held|{"reason":"reapprove-needs-human"}' <<<"$out" &&
    ! grep -q 'gate-released' <<<"$out" || {
    echo "complex/semi-auto policy: expected a reapprove-needs-human hold, got: $out"
    return 1
  }
}
test_reapprove_complex_auto_open_or_unreadable_question_holds() {
  local out how
  for how in question unreadable; do
    out=$(_with_questions "$how" _reapprove_case complex auto policy)
    [ "${out%%|*}" = "1" ] &&
      grep -q 'gate-held|{"reason":"reapprove-needs-human"}' <<<"$out" &&
      ! grep -q 'gate-released' <<<"$out" &&
      ! grep -q '|GATE|reapprove|done|' <<<"$out" || {
      echo "reapprove, complex/auto, policy, $how: expected a hold, got: $out"
      return 1
    }
  done
  # A simple ticket reads an unreadable count as 0, as before.
  out=$(_with_questions unreadable _reapprove_case simple auto policy)
  [ "${out%%|*}" = "0" ] || {
    echo "reapprove, simple/auto, policy, unreadable count: expected a release, got: $out"
    return 1
  }
}
# The implement guard and the entry gate agree in auto mode with an open
# question too: both refuse a policy approval.
test_implement_agrees_with_entry_gate_on_open_question_in_auto() {
  local out rc cx
  for cx in complex simple; do
    out=$(_auto_entry "$cx" policy question)
    [ "${out%%|*}" = "1" ] || {
      echo "$cx/auto, policy + question: entry gate did not hold: $out"
      return 1
    }
    rc=0
    out=$(_with_questions question _implement_auth "$cx" auto policy Ready) || rc=$?
    [ "$rc" -eq 1 ] || {
      echo "$cx/auto, policy + question: implement returned $rc"
      return 1
    }
  done
}

# ── agent-assumed questions, slice B (task 2.8) ─────────────────────────────
# Auto mode: a valid [agent-assumed] item is no open question. The pass
# records it (one event, one META line) before IMPLEMENT.
test_assumed_auto_valid_item_passes_and_records() {
  local out cx q
  for cx in complex simple; do
    for q in assumed assumed-ac; do
      out=$(_auto_entry "$cx" none "$q")
      _auto_passed "$out" "$cx" policy 0 && _assumed_recorded "$out" "$q" &&
        ! grep -q '|META|assumption|warn|' <<<"$out" || {
        echo "$cx/auto, $q: expected a policy pass that records the assumption, got: $out"
        return 1
      }
    done
  done
  # A person's approval passes too, and records it as well.
  out=$(_auto_entry complex human assumed)
  _auto_passed "$out" complex human 0 && _assumed_recorded "$out" assumed || {
    echo "complex/auto, human approval, assumed: got: $out"
    return 1
  }
}
# Auto mode: a demoted item holds, with one warn line naming the reason,
# and nothing is recorded.
test_assumed_auto_demoted_item_holds() {
  local out k
  k=$(_assumed_key assumed-bad)
  out=$(_auto_entry complex none assumed-bad)
  _auto_held "$out" open-human-questions "open [needs-human] question(s) (1) in notes.md ## Open Questions" &&
    [ "$(grep -c "|META|assumption|warn|demoted $k: denied-topic\$" <<<"$out")" = "1" ] &&
    ! grep -q 'assumption-recorded' <<<"$out" &&
    ! grep -q '|META|assumption|info|' <<<"$out" || {
    echo "complex/auto, demoted item: expected a hold and one warn line, got: $out"
    return 1
  }
}
# semi-auto and manual: every [agent-assumed] item is open, as before.
test_assumed_semi_auto_and_manual_hold() {
  local out
  out=$(AUTO_ENTRY_MODE=semi-auto _auto_entry simple none assumed)
  [ "${out%%|*}" = "1" ] && grep -qF '|GATE|gate|fail|held: open [needs-human] question(s) (1)' <<<"$out" &&
    ! grep -q 'assumption-recorded' <<<"$out" || {
    echo "simple/semi-auto, valid item: expected a hold, got: $out"
    return 1
  }
  out=$(AUTO_ENTRY_MODE=semi-auto _auto_entry complex none assumed)
  [ "${out%%|*}" = "1" ] && ! grep -q 'auto-approved' <<<"$out" || {
    echo "complex/semi-auto, valid item: expected a hold, got: $out"
    return 1
  }
  out=$(AUTO_ENTRY_MODE=manual _auto_entry simple none assumed)
  [ "${out%%|*}" = "1" ] && grep -qF '|GATE|gate|fail|held: manual mode' <<<"$out" || {
    echo "simple/manual, valid item: expected a hold, got: $out"
    return 1
  }
}
# An unreadable mode (a META|autonomy value nobody knows) is manual: held.
test_assumed_unreadable_mode_holds() {
  local out
  out=$(AUTO_ENTRY_MODE=turbo _auto_entry simple none assumed)
  [ "${out%%|*}" = "1" ] && ! grep -q 'auto-approved' <<<"$out" &&
    ! grep -q 'assumption-recorded' <<<"$out" || {
    echo "unknown mode, valid item: expected a hold, got: $out"
    return 1
  }
}
# The check failing (here: python3 fails) is the strict count: held.
test_assumed_check_failure_holds() {
  local out bin
  bin=$(mktemp -d)
  printf '#!/usr/bin/env bash\nexit 1\n' >"$bin/python3"
  chmod +x "$bin/python3"
  out=$(PATH="$bin:$PATH" _auto_entry simple none assumed)
  rm -rf "$bin"
  _auto_held "$out" open-human-questions "open [needs-human] question(s) (1)" || {
    echo "simple/auto, the check fails: expected a hold, got: $out"
    return 1
  }
}
# The gate evaluated twice: one event, one META line.
test_assumed_rerun_records_once() {
  local out
  out=$(_auto_entry complex none assumed none 2)
  [ "${out%%|*}" = "00" ] && _assumed_recorded "$out" assumed || {
    echo "complex/auto, assumed, two runs: expected one record, got: $out"
    return 1
  }
}
# An item first written after IMPLEMENT has no record: `late`, so the
# reapprove gate holds for it. Recorded before IMPLEMENT, it passes.
test_assumed_late_item_holds_at_reapprove() {
  local out
  out=$(RA_ASSUMED=assumed _reapprove_case simple auto policy)
  [ "${out%%|*}" = "1" ] &&
    grep -q '|GATE|reapprove|fail|held: the amended plan needs a person' <<<"$out" &&
    grep -q "|META|assumption|warn|demoted $(_assumed_key assumed): late" <<<"$out" || {
    echo "reapprove, simple/auto, late item: expected a hold, got: $out"
    return 1
  }
  out=$(RA_ASSUMED=assumed RA_RECORDED=1 _reapprove_case simple auto policy)
  [ "${out%%|*}" = "0" ] && [ "${out##*|}" = "PASS" ] || {
    echo "reapprove, simple/auto, recorded item: expected a release, got: $out"
    return 1
  }
}
# Control facts on: fleetd counts every [agent-assumed] item as a question
# (CONTROL_OPEN_UNRELEASED), so a valid one still holds.
test_assumed_control_facts_on_still_holds() {
  local d out
  d=$(mktemp -d)
  _cf_facts "$d" CONTROL_MODE=auto CONTROL_CLASS=complex \
    CONTROL_OPEN_UNRELEASED=1 "CONTROL_OPEN_KEYS=0123456789ab"
  out=$(FLEET_CONTROL_FACTS_DIR="$d" _GC_FACTS_INIT=0 _auto_entry complex none assumed)
  rm -rf "$d"
  _auto_held "$out" open-human-questions "1 open [needs-human] question(s) not yet released" &&
    ! grep -q 'assumption-recorded' <<<"$out" || {
    echo "control facts on, valid item: expected a hold, got: $out"
    return 1
  }
}
# A counter that fails on a readable notes.md counts every tagged item,
# never 0 (simple ticket, semi-auto; a complex auto ticket is `unreadable`).
test_assumed_counter_failure_counts_tagged_items() {
  local out
  out=$(AUTO_ENTRY_MODE=semi-auto _assumed_counter_fails)
  [ "${out%%|*}" = "1" ] && grep -qF 'held: open [needs-human] question(s) (1)' <<<"$out" || {
    echo "semi-auto, counter fails, one tagged item: expected a hold for 1, got: $out"
    return 1
  }
}
_assumed_counter_fails() {
  get_open_question_count() {
    echo 0
    return 1
  }
  _auto_entry simple none assumed
}

for fn in \
  test_assumed_auto_valid_item_passes_and_records \
  test_assumed_auto_demoted_item_holds \
  test_assumed_semi_auto_and_manual_hold \
  test_assumed_unreadable_mode_holds \
  test_assumed_check_failure_holds \
  test_assumed_rerun_records_once \
  test_assumed_late_item_holds_at_reapprove \
  test_assumed_control_facts_on_still_holds \
  test_assumed_counter_failure_counts_tagged_items \
  test_auto_complex_no_question_policy_approves \
  test_auto_simple_no_question_policy_approves \
  test_auto_complex_no_manifest_flow_creates_it \
  test_auto_gate_rerun_adds_no_second_release \
  test_auto_complex_human_approval_passes_as_human \
  test_auto_human_approval_emits_released_once_per_approval \
  test_auto_new_human_approval_emits_a_new_release \
  test_auto_policy_already_approved_writes_no_second_approval \
  test_auto_stale_human_approval_no_question_replaced_by_policy \
  test_auto_stale_human_approval_with_question_holds_plan_changed \
  test_auto_stale_human_approval_replaced_by_real_flow_sh \
  test_auto_policy_write_not_recorded_holds \
  test_semi_auto_policy_write_not_recorded_holds \
  test_auto_policy_write_flow_failed_holds \
  test_auto_missing_manifest_fails_closed \
  test_auto_repos_root_unset_fails_closed \
  test_auto_flow_sh_missing_fails_closed \
  test_auto_human_approval_without_stage_gets_policy_approval \
  test_auto_past_approval_stage_writes_nothing_and_holds \
  test_auto_past_approval_stage_real_flow_sh_keeps_the_stage \
  test_auto_unknown_stage_writes_nothing_and_names_no_text \
  test_auto_stage_at_or_before_approval_point_is_approved \
  test_semi_auto_simple_past_stage_unchanged_by_the_guard \
  test_auto_unreadable_complexity_never_policy_approved \
  test_semi_auto_complex_holds_with_reason_complex_ticket \
  test_manual_holds_with_reason_manual_mode \
  test_semi_auto_simple_done_line_and_event_unchanged \
  test_semi_auto_simple_releases_only_an_open_hold \
  test_reapprove_releases_only_an_open_hold \
  test_semi_auto_simple_holds_when_flow_writes_nothing \
  test_auto_open_question_holds_any_class \
  test_auto_unreadable_question_count_holds_complex \
  test_auto_policy_approval_does_not_cover_open_question \
  test_auto_open_question_with_human_approval_passes_as_human \
  test_auto_open_question_missing_manifest_warns \
  test_auto_hold_line_has_fleet_detect_format \
  test_auto_fetch_recovery_applies_same_criteria_not_a_pass \
  test_forged_auto_line_does_not_loosen_the_entry_gate \
  test_forged_auto_line_does_not_loosen_implement_or_reapprove \
  test_later_stricter_line_tightens_the_entry_gate \
  test_implement_complex_auto_and_semi_auto \
  test_implement_complex_auto_open_or_unreadable_question_needs_a_person \
  test_implement_mode_cli_complex_auto_policy \
  test_reapprove_policy_releases_complex_auto_as_policy \
  test_reapprove_complex_semi_auto_policy_holds \
  test_reapprove_complex_auto_open_or_unreadable_question_holds \
  test_implement_agrees_with_entry_gate_on_open_question_in_auto \
  test_entry_auth_new_with_second_axis_passes_in_auto \
  test_t0_artifact_type_capitalised_openspec_is_openspec_auto \
  test_implement_policy_approval_passes_complex_auto \
  test_implement_policy_rework_after_prior_implementation_passes_complex_auto \
  test_plan_binding_append_passes_and_logs \
  test_plan_binding_edit_holds_naming_the_file \
  test_plan_binding_legacy_unbound_approval_holds \
  test_plan_binding_unchanged_passes \
  test_plan_binding_policy_approval_unaffected \
  test_plan_binding_implement_mode_refuses_changed_plan \
  test_plan_binding_implement_mode_auto_passes_changed_plan \
  test_plan_binding_implement_mode_semi_auto_and_manual_refuse_stale_or_unbound \
  test_reapprove_policy_holds_ticket_that_needs_a_person \
  test_reapprove_policy_releases_simple_auto_as_policy \
  test_reapprove_human_approval_of_amended_plan_releases_as_human \
  test_reapprove_human_approval_of_other_plan_holds \
  test_reapprove_auto_stale_human_approval_passes_as_policy \
  test_reapprove_auto_stale_human_write_fails_holds \
  test_reapprove_auto_stale_human_write_reports_ok_but_not_recorded_holds \
  test_reapprove_auto_stale_human_no_flow_sh_holds \
  test_reapprove_auto_failed_write_passes_on_the_next_run \
  test_reapprove_auto_stale_human_with_open_question_holds \
  test_reapprove_semi_auto_stale_or_unbound_human_approval_holds \
  test_767_check5_already_approved_does_not_fire_again \
  test_767_check5_unapproved_still_fires_once \
  test_t0_critique_status_mixed_case_blocked_stops \
  test_t0_critique_status_bold_colon_variant_stops \
  test_t0_critique_status_missing_stops \
  test_t0_critique_status_unknown_value_stops \
  test_t0_critique_result_file_blocked_wins_over_notes \
  test_t0_critique_result_file_malformed_stops \
  test_t0_critique_result_file_clear_passes \
  test_t0_critique_stale_clear_file_never_loosens_blocked_notes \
  test_t0_critique_stale_file_lower_notes_score_wins \
  test_t0_critique_file_for_other_ticket_stops \
  test_t0_complexity_missing_stops \
  test_t0_artifact_type_missing_stops \
  test_t0_artifact_type_first_word_wins \
  test_t0_artifact_type_capitalised_openspec_is_openspec \
  test_t0_artifact_type_from_plan_path \
  test_t0_vplan_tick_with_blank_user_and_nav_holds \
  test_t0_open_needs_human_holds_auto_approve \
  test_t0_open_needs_human_variant_bullets_hold \
  test_t0_struck_needs_human_does_not_hold \
  test_t0_open_needs_human_with_human_approval_passes \
  test_entry_artifact_missing_gate_stop \
  test_entry_complexity_artifact_mismatch \
  test_entry_simple_auto_calls_flow_human_approve \
  test_entry_simple_semi_auto_calls_flow_human_approve \
  test_entry_simple_manual_held \
  test_entry_complex_held \
  test_entry_auth_new_with_second_axis_held_in_semi_auto \
  test_entry_gate_start_event_written \
  test_entry_autonomy_from_log \
  test_entry_complexity_from_notes \
  test_entry_artifact_path_from_log \
  test_entry_artifact_path_fallback_from_create_artifact \
  test_entry_fleet_detect_format \
  test_reapprove_approved_and_ready_passes \
  test_reapprove_no_verification_sections_writes_pass \
  test_reapprove_label_missing_gate_stop \
  test_reapprove_wrong_state_gate_stop \
  test_reapprove_both_wrong_single_gate_stop \
  test_verify_plan_full_table_auto_approves \
  test_verify_plan_empty_table_falls_back_to_artifact \
  test_verify_plan_empty_table_and_bare_artifact_holds \
  test_no_verify_plan_falls_back_to_artifact \
  test_verify_plan_heading_without_table_falls_back \
  test_verify_plan_found_in_body_md_names_source \
  test_no_critique_skips_readiness_check \
  test_verify_plan_partial_data_falls_back \
  test_zero_ac_gate_stop \
  test_zero_ac_no_critique_still_stops \
  test_bug_no_repro_gate_stop \
  test_bug_with_repro_passes \
  test_bug_no_repro_high_score_still_stops \
  test_bug_no_repro_manifest_bug_without_label_stops \
  test_bug_no_repro_manifest_feature_ignores_label \
  test_critique_blocked_gate_stop \
  test_critique_score_below_40_held \
  test_critique_started_but_missing_gate_stops \
  test_critique_never_started_missing_passes \
  test_critique_started_and_written_passes \
  test_critique_score_implausible_2_blockers \
  test_critique_score_implausible_1_blocker \
  test_critique_score_plausible_1_blocker_passes \
  test_critique_blocked_implausible_score_named \
  test_critique_blocked_plausible_score_plain \
  test_critique_rubric_ceiling_matches_gate \
  test_cross_val_nav_gap_unresolved_held \
  test_cross_val_nav_gap_resolved_passes \
  test_cross_val_repro_gap_always_held \
  test_cross_val_skipped_without_critique \
  test_tightened_regex_bare_should_not_counted \
  test_tightened_regex_proper_context_counted \
  test_entry_one_missing_prereq_no_abort \
  test_entry_complex_manual_approved_ready_passes \
  test_entry_complex_manual_not_approved_still_held \
  test_cross_val_build_only_nav_gap_not_held \
  test_cross_val_live_backend_nav_gap_not_held \
  test_cross_val_missing_nav_and_user_still_held \
  test_browser_mode_unaffected_with_feature_path_and_user \
  test_cross_val_bare_hostport_alone_stays_browser_mode \
  test_complexity_line_written_once \
  test_complexity_line_not_duplicated_on_second_entry \
  test_complexity_line_written_on_planned_fast_path \
  test_complexity_axes_line_written_once_next_to_complexity \
  test_complexity_axes_blast_escalation \
  test_complexity_axes_planner_strategy \
  test_complexity_axes_unparseable_notes_never_change_the_gate \
  test_complexity_axes_missing_parser_or_notes_is_unknown \
  test_entry_get_issue_fetch_failure_gate_stops \
  test_entry_fetch_failures_count_in_a_row \
  test_entry_get_issue_fetch_failure_holds_before_cap \
  test_entry_fetch_recovery_applies_same_criteria_not_a_pass \
  test_entry_get_issue_malformed_payload_gate_stops \
  test_reapprove_missing_manifest_not_conflated_with_revoked \
  test_reapprove_manifest_wrong_stage_gate_stops \
  test_manifest_only_drives_check_2_7 \
  test_adhoc_manifest_never_enters_check_2_7 \
  test_manifest_type_field_drives_template_resolution \
  test_check5_auto_approve_emits_released_policy \
  test_check28c_manual_override_emits_released_human \
  test_check4_manual_override_emits_released_human \
  test_check28b_manifest_approved_and_staged_passes \
  test_check28b_emits_released_human_once_per_approval \
  test_check28b_new_approval_emits_a_new_release \
  test_check28b_policy_approval_does_not_pass_complex \
  test_check28c_policy_approval_does_not_pass_complex_manual \
  test_check4_policy_approval_does_not_pass_manual \
  test_implement_policy_approval_refused_for_complex \
  test_implement_policy_approval_refused_in_manual_mode \
  test_implement_refusal_names_the_terminal_command \
  test_implement_human_approval_passes_everywhere \
  test_implement_policy_approval_passes_simple_auto \
  test_implement_unapproved_or_unstaged_refused \
  test_cf_implement_policy_needs_fleetd_s_record \
  test_t52_worker_policy_trigger_does_not_count_without_fleetd \
  test_cf_implement_missing_facts_is_today \
  test_cf_implement_human_unchanged \
  test_cf_class_only_tightens \
  test_cf_old_lib_says_one_line \
  test_cf_entry_unreleased_holds_over_human_approval \
  test_cf_entry_unreleased_holds_every_mode \
  test_cf_entry_unreleased_zero_is_today \
  test_cf_reapprove_unreleased_holds \
  test_cf_reapprove_unreleased_writes_the_count \
  test_cf_implement_unreleased_refused \
  test_cf_implement_policy_for_another_plan_version_refused \
  test_cf_implement_policy_for_this_plan_version_passes \
  test_cf_implement_gate_computes_the_id_of_a_deep_folder_it_resolved \
  test_cf_implement_no_helper_refuses_with_one_line \
  test_cf_implement_human_observed_not_compared \
  test_cf_gate_unset_names_under_nounset \
  test_implement_policy_rework_after_prior_implementation_refused \
  test_implement_open_question_and_unreadable_complexity_need_a_person \
  test_implement_agrees_with_entry_gate_on_policy_approvals \
  test_approval_need_rule \
  test_implement_mode_cli \
  test_implement_skill_step1_calls_gate_check \
  test_check28b_approved_without_stage_holds \
  test_check28c_approved_without_stage_holds \
  test_check4_approved_without_stage_holds \
  test_check28b_live_label_ignored_manifest_missing_warns \
  test_check4_field_absent_holds_without_warning \
  test_check27e_not_ready_planned_ticket_gate_stops_naming_codes \
  test_check27e_ready_planned_ticket_passes \
  test_check27e_never_fires_for_adhoc_even_with_not_ready_cache \
  test_check27e_fires_on_needs_info_flag_alone \
  test_check27c_header_only_nav_gate_stops_planned_body_incomplete \
  test_planned_mode_incomplete_body_gate_stops_before_appraise \
  test_planned_mode_not_ready_gate_stops_before_appraise \
  test_planned_mode_complete_body_passes \
  test_planned_mode_adhoc_ticket_is_noop_without_fetch \
  test_planned_mode_fetch_failure_defers_to_entry_gate; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
