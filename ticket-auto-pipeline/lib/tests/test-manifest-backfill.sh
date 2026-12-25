#!/usr/bin/env bash
# test-manifest-backfill.sh — unit tests for lib/manifest-backfill.sh
# (tracker-approval-by-script). Usage: bash test-manifest-backfill.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BACKFILL_SH="$LIB_DIR/manifest-backfill.sh"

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

_new_workspace() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/lib" "$tmpdir/repos" "$tmpdir/logs"
  cp "$LIB_DIR/manifest-write.sh" "$LIB_DIR/manifest-read.sh" "$LIB_DIR/log-dir.sh" "$LIB_DIR/worker-zone.sh" \
    "$LIB_DIR/planned-ticket-check.sh" "$LIB_DIR/planner-context-extract.sh" \
    "$LIB_DIR/branch-directive-check.sh" \
    "$LIB_DIR/epic-branch.sh" "$tmpdir/lib/"
  cat >"$tmpdir/lib/linear-api.sh" <<'STUBEOF'
get_issue() {
  case "$1" in
  WIL-1) jq -n '{id:"i1",identifier:"WIL-1",state:{name:"Ready"},labels:{nodes:[{name:"approved"},{name:"bug"},{name:"INIT-42"},{name:"blocked-by:WIL-9"},{name:"needs-info"}]}}' ;;
  WIL-2) jq -n '{id:"i2",identifier:"WIL-2",state:{name:"Backlog"},labels:{nodes:[]}}' ;;
  NOPE-1) return 1 ;;
  *) return 1 ;;
  esac
}
get_epics_by_label() {
  echo '[]'
}
STUBEOF
  echo "$tmpdir"
}

# ── seeds from a mocked get_issue ────────────────────────────────────────────

test_backfill_seeds_from_mocked_get_issue() {
  local ws
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log" "$ws/logs/WIL-2-pipeline.log"

  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?

  local m1 m2
  m1=$(find "$ws/repos" -path '*/WIL-1/planner/manifest.json' 2>/dev/null | head -1)
  m2=$(find "$ws/repos" -path '*/WIL-2/planner/manifest.json' 2>/dev/null | head -1)
  local approved1 stage1 stage2 approved2
  approved1=$(jq -r '.approved // empty' "$m1" 2>/dev/null)
  stage1=$(jq -r '.stage // empty' "$m1" 2>/dev/null)
  stage2=$(jq -r '.stage // empty' "$m2" 2>/dev/null)
  approved2=$(jq -r '.approved // empty' "$m2" 2>/dev/null)
  # tracker-planner-and-fallback-cutover (2.4): the four fields backfill now
  # also seeds from the same live labels — WIL-1's stub carries bug,
  # INIT-42, blocked-by:WIL-9 and needs-info.
  local type1 init1 blocked1 flags1
  type1=$(jq -r '.type // empty' "$m1" 2>/dev/null)
  init1=$(jq -r '.initiative // empty' "$m1" 2>/dev/null)
  blocked1=$(jq -c '.blocked_by // empty' "$m1" 2>/dev/null)
  flags1=$(jq -c '.flags // empty' "$m1" 2>/dev/null)
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && [ "$approved1" = "true" ] && [ "$stage1" = "Ready" ] &&
    [ "$stage2" = "Backlog" ] && [ -z "$approved2" ] &&
    [ "$type1" = "bug" ] && [ "$init1" = "INIT-42" ] &&
    [ "$blocked1" = '["WIL-9"]' ] && [ "$flags1" = '["needs-info"]' ] &&
    grep -q "2 seeded, 0 already complete, 0 failed" <<<"$out"; then
    _pass "manifest-backfill.sh: seeds approved+stage+type+initiative+blocked_by+flags from mocked get_issue"
  else
    _fail "manifest-backfill.sh: seeding mismatch (rc=$rc approved1=$approved1 stage1=$stage1 stage2=$stage2 approved2=$approved2 type1=$type1 init1=$init1 blocked1=$blocked1 flags1=$flags1 out=$out)"
  fi
}

# ── idempotency ───────────────────────────────────────────────────────────────

test_backfill_idempotent() {
  local ws
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log" "$ws/logs/WIL-2-pipeline.log"

  CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" >/dev/null 2>&1
  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && grep -q "0 seeded, 2 already complete, 0 failed" <<<"$out"; then
    _pass "manifest-backfill.sh: second run is a no-op for every already-processed ticket"
  else
    _fail "manifest-backfill.sh: should be a no-op on re-run (rc=$rc out=$out)"
  fi
}

# ── dry-run writes nothing ───────────────────────────────────────────────────

test_backfill_dry_run_writes_nothing() {
  local ws
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log"

  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" --dry-run "$ws/logs" 2>&1) || rc=$?

  local manifest_count
  manifest_count=$(find "$ws/repos" -name manifest.json 2>/dev/null | wc -l | tr -d ' ')
  local index_count
  index_count=$(find "$ws/repos" -name '*.initiative' 2>/dev/null | wc -l | tr -d ' ')
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && [ "$manifest_count" -eq 0 ] && [ "$index_count" -eq 0 ] &&
    grep -q "WOULD SEED" <<<"$out" && grep -q "dry-run" <<<"$out"; then
    _pass "manifest-backfill.sh: --dry-run reports without writing any manifest or index file"
  else
    _fail "manifest-backfill.sh: --dry-run should write nothing (rc=$rc manifests=$manifest_count index=$index_count out=$out)"
  fi
}

# ── ad-hoc ticket handled ────────────────────────────────────────────────────

test_backfill_handles_adhoc_ticket() {
  local ws
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log"
  # Deliberately no pre-seeded initiative index — WIL-1 is ad-hoc here.

  CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" >/dev/null 2>&1
  local rc=$?

  local init
  init=$(cat "$ws/repos/.ticket-auto/initiatives/_index/WIL-1.initiative" 2>/dev/null)
  local approved
  approved=$(jq -r '.approved // empty' "$ws/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-1/planner/manifest.json" 2>/dev/null)
  rm -rf "$ws"

  [ "$rc" -eq 0 ] && [ "$init" = "_adhoc" ] && [ "$approved" = "true" ] &&
    _pass "manifest-backfill.sh: provisions an ad-hoc ticket with no prior manifest" ||
    _fail "manifest-backfill.sh: should provision an ad-hoc ticket (rc=$rc init=$init approved=$approved)"
}

# ── get_issue failure is reported, not silently dropped ─────────────────────

test_backfill_reports_get_issue_failure() {
  local ws
  ws=$(_new_workspace)
  touch "$ws/logs/NOPE-1-pipeline.log"

  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
  rm -rf "$ws"

  grep -q "0 seeded, 0 already complete, 1 failed" <<<"$out" &&
    _pass "manifest-backfill.sh: a get_issue failure is counted as failed, not silently skipped" ||
    _fail "manifest-backfill.sh: expected 1 failed in summary (out=$out)"
}

# ── epic dispatch stamp (tracker-planner-and-fallback-cutover, 2.1/2.4) ────────

_EPIC_DIRECTIVE_DESC='## Branch Directive
**Schema-Version:** 1
**Branch:** epic/init-99
**Base:** develop
**Merge Policy:** manual
**Sync Policy:** none
**Created:** 2026-09-01T00:00:00Z'

_new_workspace_with_epic() {
  local tmpdir
  tmpdir=$(_new_workspace)
  cat >>"$tmpdir/lib/linear-api.sh" <<STUBEOF
get_epics_by_label() {
  jq -n --arg desc "$_EPIC_DIRECTIVE_DESC" '[{"id":"e1","identifier":"INIT-99","description":\$desc,"state":{"name":"Backlog"},"children":{"nodes":[{"identifier":"WIL-1"}]}}]'
}
STUBEOF
  echo "$tmpdir"
}

test_backfill_stamps_epic_dispatch_from_state_execution() {
  local ws
  ws=$(_new_workspace_with_epic)
  # get_epics_by_label is redefined last in the appended file — bash keeps
  # only the final definition, overriding the "[]" stub from _new_workspace.

  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?

  local m dispatch branch uat merge children
  m="$ws/repos/.ticket-auto/initiatives/INIT-99/epic/manifest.json"
  dispatch=$(jq -r '.dispatch // empty' "$m" 2>/dev/null)
  branch=$(jq -r '.branch // empty' "$m" 2>/dev/null)
  uat=$(jq -r '.uat_policy // empty' "$m" 2>/dev/null)
  merge=$(jq -r '.merge_policy // empty' "$m" 2>/dev/null)
  children=$(jq -c '.children // empty' "$m" 2>/dev/null)
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && [ "$dispatch" = "true" ] && [ "$branch" = "epic/init-99" ] &&
    [ "$uat" = "per-ticket" ] && [ "$merge" = "manual" ] && [ "$children" = '["WIL-1"]' ] &&
    grep -q "1 seeded, 0 already complete, 0 failed" <<<"$out"; then
    _pass "manifest-backfill.sh: stamps epic dispatch+directive+children from state:execution"
  else
    _fail "manifest-backfill.sh: epic stamp mismatch (rc=$rc dispatch=$dispatch branch=$branch uat=$uat merge=$merge children=$children out=$out)"
  fi
}

test_backfill_epic_dispatch_idempotent() {
  local ws
  ws=$(_new_workspace_with_epic)

  CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" >/dev/null 2>&1
  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && grep -q "0 seeded, 1 already complete, 0 failed" <<<"$out"; then
    _pass "manifest-backfill.sh: second run is a no-op for an already-stamped epic"
  else
    _fail "manifest-backfill.sh: epic stamp should be idempotent (rc=$rc out=$out)"
  fi
}

test_backfill_epic_dry_run_writes_nothing() {
  local ws
  ws=$(_new_workspace_with_epic)

  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" --dry-run "$ws/logs" 2>&1) || rc=$?

  local manifest_count
  manifest_count=$(find "$ws/repos" -name manifest.json 2>/dev/null | wc -l | tr -d ' ')
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && [ "$manifest_count" -eq 0 ] &&
    grep -q "epics (dry-run): 1 would be seeded" <<<"$out"; then
    _pass "manifest-backfill.sh: --dry-run reports the epic stamp without writing it"
  else
    _fail "manifest-backfill.sh: --dry-run should not write the epic manifest (rc=$rc manifests=$manifest_count out=$out)"
  fi
}

# ── readiness backfill (dor-readiness-gate-foundation, Section 8) ──────────────
#
# Fixture: a never-dispatched Backlog ticket — a ticket manifest under its
# initiative PLUS an entry in the epic manifest's own children[] — but
# deliberately no `*-pipeline.log`, since that's exactly the population the
# old glob-only enumeration missed (design.md Decision 6).
_new_workspace_with_never_dispatched_child() {
  local tmpdir
  tmpdir=$(_new_workspace)
  source "$tmpdir/lib/manifest-write.sh"
  REPOS_ROOT="$tmpdir/repos" write_epic_manifest "INIT-99" "" "per-ticket" "" '["WIL-5"]' >/dev/null
  REPOS_ROOT="$tmpdir/repos" write_ticket_manifest "WIL-5" "INIT-99" "feature" >/dev/null
  echo "$tmpdir"
}

test_backfill_readiness_stamps_never_dispatched_child() {
  local ws
  ws=$(_new_workspace_with_never_dispatched_child)
  # No WIL-5-pipeline.log anywhere — must still be found via the epic's children[].

  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?

  local m status by reason missing
  m="$ws/repos/.ticket-auto/initiatives/INIT-99/tickets/WIL-5/planner/manifest.json"
  status=$(jq -r '.ready.status // empty' "$m" 2>/dev/null)
  by=$(jq -r '.ready.waived["*"].by // empty' "$m" 2>/dev/null)
  reason=$(jq -r '.ready.waived["*"].reason // empty' "$m" 2>/dev/null)
  missing=$(jq -c '.ready.missing // empty' "$m" 2>/dev/null)
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && [ "$status" = "ready" ] && [ "$by" = "legacy-backfill" ] &&
    [ -n "$reason" ] && [ "$missing" = "[]" ] &&
    grep -q "WIL-5: SEEDED ready=ready" <<<"$out" &&
    grep -q "readiness: 1 seeded, 0 already complete/ad-hoc/no-manifest, 0 failed" <<<"$out"; then
    _pass "manifest-backfill.sh: enumerates and stamps a never-dispatched child via epic children[], recording the legacy waiver as migration-granted"
  else
    _fail "manifest-backfill.sh: readiness stamp mismatch (rc=$rc status=$status by=$by reason=$reason missing=$missing out=$out)"
  fi
}

test_backfill_readiness_dry_run_writes_nothing() {
  local ws
  ws=$(_new_workspace_with_never_dispatched_child)

  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" --dry-run "$ws/logs" 2>&1) || rc=$?

  local m ready_field
  m="$ws/repos/.ticket-auto/initiatives/INIT-99/tickets/WIL-5/planner/manifest.json"
  ready_field=$(jq -r '.ready // empty' "$m" 2>/dev/null)
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && [ -z "$ready_field" ] &&
    grep -q "WIL-5: WOULD SEED ready=ready" <<<"$out" &&
    grep -q "readiness (dry-run): 1 would be seeded" <<<"$out"; then
    _pass "manifest-backfill.sh: --dry-run reports the readiness stamp without writing it"
  else
    _fail "manifest-backfill.sh: --dry-run readiness pass should write nothing (rc=$rc ready_field=$ready_field out=$out)"
  fi
}

test_backfill_readiness_idempotent() {
  local ws
  ws=$(_new_workspace_with_never_dispatched_child)

  CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" >/dev/null 2>&1
  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && grep -q "WIL-5: SKIP (already carries ready)" <<<"$out" &&
    grep -q "readiness: 0 seeded, 1 already complete/ad-hoc/no-manifest, 0 failed" <<<"$out"; then
    _pass "manifest-backfill.sh: second run is a no-op for an already-stamped readiness field"
  else
    _fail "manifest-backfill.sh: readiness stamp should be idempotent (rc=$rc out=$out)"
  fi
}

test_backfill_readiness_skips_adhoc_and_already_ready() {
  local ws
  ws=$(_new_workspace)
  source "$ws/lib/manifest-write.sh"
  # A planned ticket already carrying `ready` — must be skipped, not re-stamped.
  REPOS_ROOT="$ws/repos" write_ticket_manifest "WIL-1" "INIT-1" "bug" >/dev/null
  REPOS_ROOT="$ws/repos" set_ticket_readiness "WIL-1" not-ready '["AC_MISSING"]' '[]' >/dev/null
  # An ad-hoc ticket with no pipeline log — enumerated only via the
  # initiative-index union source, and must be skipped as not-planned,
  # never stamped ready-with-waiver. (Deliberately no pipeline log: giving
  # it one would route it through the unrelated stage/approved backfill
  # loop above, which needs its own mocked get_issue response — out of
  # scope for this readiness-only fixture.)
  REPOS_ROOT="$ws/repos" ensure_ticket_manifest "WIL-9" >/dev/null

  local out rc=0
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?

  local status1 ready9
  status1=$(jq -r '.ready.status // empty' "$ws/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json" 2>/dev/null)
  ready9=$(jq -r '.ready // empty' "$ws/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-9/planner/manifest.json" 2>/dev/null)
  rm -rf "$ws"

  if [ "$rc" -eq 0 ] && [ "$status1" = "not-ready" ] && [ -z "$ready9" ] &&
    grep -q "WIL-1: SKIP (already carries ready)" <<<"$out" &&
    grep -q "WIL-9: SKIP (ad-hoc, not planned)" <<<"$out"; then
    _pass "manifest-backfill.sh: readiness pass never clobbers an existing verdict and never stamps an ad-hoc ticket"
  else
    _fail "manifest-backfill.sh: readiness pass should skip pre-existing ready + ad-hoc tickets (rc=$rc status1=$status1 ready9=$ready9 out=$out)"
  fi
}

# ── run ───────────────────────────────────────────────────────────────────────

# ── a label-derived approval is never a person's ─────────────────────────────
# The tracker's `approved` label can be set by an agent, so the backfill
# records it as `policy`. Run once as a person would (no agent variables)
# and once from an agent session: neither may write `human`.
_backfill_label_provenance() {
  local ws out rc=0 prov approved
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log"
  out=$(env "$@" CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
  local m
  m=$(find "$ws/repos" -path '*/WIL-1/planner/manifest.json' 2>/dev/null | head -1)
  approved=$(jq -r '.approved // empty' "$m" 2>/dev/null)
  prov=$(jq -r '.approval_provenance // empty' "$m" 2>/dev/null)
  rm -rf "$ws"
  [ "$rc" -eq 0 ] && [ "$approved" = "true" ] && [ "$prov" = "policy" ] &&
    grep -q 'WIL-1: SEEDED .*approved=true provenance=policy ' <<<"$out" &&
    grep -q 'recorded as policy, not as a person' <<<"$out" &&
    grep -q 'bash ~/.claude/skills/ticket-approve/approve.sh <ID>' <<<"$out" || {
    echo "    rc=$rc approved=$approved provenance=$prov out=$out"
    return 1
  }
}

test_backfill_label_approval_is_policy_never_human() {
  if _backfill_label_provenance -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION &&
    _backfill_label_provenance CLAUDE_CODE_SESSION_ID=agent-session; then
    _pass "manifest-backfill.sh: an approval read from the tracker label is seeded as policy, from a terminal and from an agent session"
  else
    _fail "manifest-backfill.sh: a label-derived approval must be seeded as policy, never human"
  fi
}

test_backfill_dry_run_reports_policy() {
  local ws out
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log"
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" --dry-run "$ws/logs" 2>&1) || true
  rm -rf "$ws"
  if grep -q 'WIL-1: WOULD SEED .*approved=true provenance=policy ' <<<"$out" && ! grep -q 'provenance=human' <<<"$out"; then
    _pass "manifest-backfill.sh: dry run reports a label-derived approval as policy"
  else
    _fail "manifest-backfill.sh: dry run should report provenance=policy (out=$out)"
  fi
}

# A manifest that already records a person's approval is left exactly as it
# is: the backfill never downgrades (or re-derives) an existing `human`.
test_backfill_leaves_existing_human_approval_alone() {
  local ws m before after out rc=0
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log"
  m="$ws/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-1/planner/manifest.json"
  mkdir -p "$(dirname "$m")" "$ws/repos/.ticket-auto/initiatives/_index"
  echo "_adhoc" >"$ws/repos/.ticket-auto/initiatives/_index/WIL-1.initiative"
  jq -n '{id:"WIL-1",dispatch:false,stage:"Ready",approved:true,approval_provenance:"human"}' >"$m"
  before=$(jq -S -c '{stage,approved,approval_provenance}' "$m")
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
  after=$(jq -S -c '{stage,approved,approval_provenance}' "$m")
  rm -rf "$ws"
  if [ "$rc" -eq 0 ] && [ "$before" = "$after" ] &&
    [ "$after" = '{"approval_provenance":"human","approved":true,"stage":"Ready"}' ] &&
    grep -q 'WIL-1: SKIP (already carries stage)' <<<"$out"; then
    _pass "manifest-backfill.sh: an existing human approval is not rewritten"
  else
    _fail "manifest-backfill.sh: existing human approval changed (rc=$rc before=$before after=$after out=$out)"
  fi
}

# Review of the control-trust change: in a partial copy of the libs
# (manifest-read.sh with no log-dir.sh beside it, and an older log-dir.sh
# with no wz_guard) every manifest read as "no manifest", and the backfill
# seeded `policy` over a person's approval. The manifest must be read there
# too, and left alone.
test_backfill_partial_lib_copy_leaves_human_approval_alone() {
  local kind ws m before after out rc ok=true
  for kind in no-log-dir old-log-dir; do
    rc=0
    ws=$(_new_workspace)
    if [ "$kind" = no-log-dir ]; then
      rm -f "$ws/lib/log-dir.sh"
    else
      awk '/^wz_guard\(\) \{/ {skip=1} skip && /^}/ {skip=0; next} !skip' "$LIB_DIR/log-dir.sh" >"$ws/lib/log-dir.sh"
    fi
    touch "$ws/logs/WIL-1-pipeline.log"
    m="$ws/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-1/planner/manifest.json"
    mkdir -p "$(dirname "$m")" "$ws/repos/.ticket-auto/initiatives/_index"
    echo "_adhoc" >"$ws/repos/.ticket-auto/initiatives/_index/WIL-1.initiative"
    jq -n '{id:"WIL-1",dispatch:false,stage:"Ready",approved:true,approval_provenance:"human"}' >"$m"
    before=$(cat "$m")
    out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
    after=$(cat "$m")
    rm -rf "$ws"
    if [ "$before" != "$after" ] || ! grep -q 'WIL-1: SKIP (already carries stage)' <<<"$out" || [ "$rc" -ne 0 ]; then
      ok=false
      echo "  $kind: rc=$rc before=$before after=$after out=$out"
    fi
  done
  if $ok; then
    _pass "manifest-backfill.sh: partial lib copy: an existing human approval is read and not rewritten"
  else
    _fail "manifest-backfill.sh: partial lib copy changed an existing human approval"
  fi
}

# A manifest that is there and cannot be read is a failure with nothing
# written, never "not seeded yet".
test_backfill_unreadable_manifest_is_a_failure() {
  local ws m before after out rc=0
  if [ "$(id -u)" = "0" ]; then
    echo "SKIP: 1 unreadable-manifest case (root reads every file)"
    return 0
  fi
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log"
  m="$ws/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-1/planner/manifest.json"
  mkdir -p "$(dirname "$m")" "$ws/repos/.ticket-auto/initiatives/_index"
  echo "_adhoc" >"$ws/repos/.ticket-auto/initiatives/_index/WIL-1.initiative"
  jq -n '{id:"WIL-1",dispatch:false,stage:"Ready",approved:true,approval_provenance:"human"}' >"$m"
  before=$(cat "$m")
  chmod 000 "$m"
  out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
  chmod 600 "$m"
  after=$(cat "$m")
  rm -rf "$ws"
  if [ "$before" = "$after" ] && grep -q 'WIL-1: FAIL (manifest cannot be read' <<<"$out" && [ "$rc" -ne 0 ]; then
    _pass "manifest-backfill.sh: an unreadable manifest fails and is not rewritten"
  else
    _fail "manifest-backfill.sh: unreadable manifest (rc=$rc before=$before after=$after out=$out)"
  fi
}

# A failed epic query is a failure, never "no epics": the stamp is mandatory,
# and an epic without it is never dispatched.
test_backfill_epic_query_failure_is_a_failure() {
  local kind ws out rc ok=true
  for kind in rc1 not-json; do
    rc=0
    ws=$(_new_workspace)
    if [ "$kind" = rc1 ]; then
      echo 'get_epics_by_label() { return 1; }' >>"$ws/lib/linear-api.sh"
    else
      echo 'get_epics_by_label() { echo "<html>rate limited</html>"; }' >>"$ws/lib/linear-api.sh"
    fi
    out=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc=$?
    rm -rf "$ws"
    if [ "$rc" -eq 0 ] || ! grep -q '^epics: FAIL (the state:execution query failed' <<<"$out" ||
      ! grep -q 'manifest-backfill epics: 0 seeded, 0 already complete, 1 failed' <<<"$out"; then
      ok=false
      echo "  $kind: rc=$rc out=$out"
    fi
  done
  if $ok; then
    _pass "manifest-backfill.sh: a failed epic query prints FAIL, counts as failed and exits non-zero"
  else
    _fail "manifest-backfill.sh: a failed epic query must not read as nothing to seed"
  fi
}

# A failed field write is a failure, and the ticket is not marked as done:
# `stage` is what a later run skips on, so a run that could not write
# blocked_by must leave the ticket for the next run to seed.
test_backfill_field_write_failure_is_retried() {
  local ws out1 out2 rc1=0 rc2=0 m stage1 blocked2 stage2
  ws=$(_new_workspace)
  touch "$ws/logs/WIL-1-pipeline.log"
  cp "$ws/lib/linear-api.sh" "$ws/linear-api.sh.orig"
  echo 'backfill_ticket_fields() { return 1; }' >>"$ws/lib/linear-api.sh"
  out1=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc1=$?
  m=$(find "$ws/repos" -path '*/WIL-1/planner/manifest.json' 2>/dev/null | head -1)
  stage1=$(jq -r '.stage // empty' "$m" 2>/dev/null)
  cp "$ws/linear-api.sh.orig" "$ws/lib/linear-api.sh"
  out2=$(CLAUDE_SKILLS_LIB="$ws/lib" REPOS_ROOT="$ws/repos" bash "$BACKFILL_SH" "$ws/logs" 2>&1) || rc2=$?
  blocked2=$(jq -c '.blocked_by // empty' "$m" 2>/dev/null)
  stage2=$(jq -r '.stage // empty' "$m" 2>/dev/null)
  rm -rf "$ws"
  if [ "$rc1" -ne 0 ] && grep -q '^WIL-1: FAIL (type, initiative, blocked_by and flags were not written' <<<"$out1" &&
    grep -q '0 seeded, 0 already complete, 1 failed' <<<"$out1" && [ -z "$stage1" ] &&
    [ "$rc2" -eq 0 ] && [ "$blocked2" = '["WIL-9"]' ] && [ "$stage2" = "Ready" ]; then
    _pass "manifest-backfill.sh: a failed field write prints FAIL and the next run seeds blocked_by"
  else
    _fail "manifest-backfill.sh: a failed field write must not read as SEEDED (rc1=$rc1 stage1=$stage1 rc2=$rc2 blocked2=$blocked2 stage2=$stage2 out1=$out1 out2=$out2)"
  fi
}

test_backfill_seeds_from_mocked_get_issue
test_backfill_epic_query_failure_is_a_failure
test_backfill_field_write_failure_is_retried
test_backfill_label_approval_is_policy_never_human
test_backfill_partial_lib_copy_leaves_human_approval_alone
test_backfill_unreadable_manifest_is_a_failure
test_backfill_dry_run_reports_policy
test_backfill_leaves_existing_human_approval_alone
test_backfill_idempotent
test_backfill_dry_run_writes_nothing
test_backfill_handles_adhoc_ticket
test_backfill_reports_get_issue_failure
test_backfill_stamps_epic_dispatch_from_state_execution
test_backfill_epic_dispatch_idempotent
test_backfill_epic_dry_run_writes_nothing
test_backfill_readiness_stamps_never_dispatched_child
test_backfill_readiness_dry_run_writes_nothing
test_backfill_readiness_idempotent
test_backfill_readiness_skips_adhoc_and_already_ready

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
