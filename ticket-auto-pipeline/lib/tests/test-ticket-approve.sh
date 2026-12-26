#!/usr/bin/env bash
# test-ticket-approve.sh — unit tests for skills/ticket-approve/approve.sh
# and skills/ticket-reject/reject.sh (tracker-approval-by-script).
# Usage: bash test-ticket-approve.sh
# Both are person-only actuators: every positive case runs under a
# pseudo-terminal with the ticket id typed back (lib/tests/human-pty.sh); the
# refusal cases at the end pin what an agent session, a missing terminal and
# a wrong answer do, for the scripts and for flow.sh called directly.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$LIB_DIR/.."
APPROVE_SH="$PLUGIN_DIR/skills/ticket-approve/approve.sh"
REJECT_SH="$PLUGIN_DIR/skills/ticket-reject/reject.sh"
FLOW_SH_REAL="$PLUGIN_DIR/skills/ticket-flow/flow.sh"

# A person runs these scripts at a terminal; so do the tests (human-pty.sh).
# shellcheck source=/dev/null
source "$SCRIPT_DIR/human-pty.sh"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib-sync-fixture.sh"
human_pty_init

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

# ── stub environment builders ────────────────────────────────────────────────

_stub_lib_dir() {
  # $1 dir, $2 marker file, $3 pre-mutation state (id,name), $4 post-mutation
  # state (id,name), $5 pre-mutation labels JSON, $6 post-mutation labels JSON
  local dir="$1" marker="$2"
  local from_id="$3" from_name="$4" to_id="$5" to_name="$6"
  local from_labels="$7" to_labels="$8"
  mkdir -p "$dir"
  cp "$LIB_DIR/heartbeat.sh" "$LIB_DIR/epic-precondition.sh" "$LIB_DIR/manifest-write.sh" "$LIB_DIR/manifest-read.sh" "$LIB_DIR/worker-zone.sh" "$dir/"
  cat >"$dir/linear-api.sh" <<STUBEOF
get_issue() {
  if [ -f "$marker" ]; then
    jq -n '{id:"issue-1",identifier:"WIL-1",team:{id:"team-1",name:"Test"},state:{id:"$to_id",name:"$to_name"},labels:{nodes:$to_labels},project:null,parent:null}'
  else
    jq -n '{id:"issue-1",identifier:"WIL-1",team:{id:"team-1",name:"Test"},state:{id:"$from_id",name:"$from_name"},labels:{nodes:$from_labels},project:null,parent:null}'
  fi
}
get_team() {
  jq -n '{states:[{id:"$from_id",name:"$from_name"},{id:"$to_id",name:"$to_name"}],labels:[{id:"lbl-approved",name:"approved"},{id:"lbl-rejected",name:"rejected"},{id:"lbl-pre-approved",name:"pre-approved"}]}'
}
update_issue() {
  touch "$marker"
  jq -n '{success:true,issue:{id:"issue-1",identifier:"WIL-1"}}'
}
get_me() { jq -n '{id:"me-1",name:"Test"}'; }
STUBEOF
}

_seed_manifest() {
  local repos_root="$1" tid="$2" init="${3:-INIT-1}" extra="${4:-}"
  mkdir -p "$repos_root/.ticket-auto/initiatives/_index" \
    "$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner"
  echo "$init" >"$repos_root/.ticket-auto/initiatives/_index/${tid}.initiative"
  local content='{"type":"bug","initiative":"'"$init"'","blocked_by":[],"dispatch":false}'
  [ -n "$extra" ] && content=$(echo "$content" | jq -c ". + $extra")
  echo "$content" >"$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner/manifest.json"
  _seed_plan "$(dirname "$repos_root")" "$tid"
}

# _seed_plan <tickets-root> <tid> — the ticket's plan, simple-fix.md in its
# ticket dir: a person approves a specific plan (lib/plan-binding.sh).
_seed_plan() {
  mkdir -p "$1/$2--test"
  [ -f "$1/$2--test/simple-fix.md" ] || printf '# Fix\n- [ ] change it\n' >"$1/$2--test/simple-fix.md"
}

# ── approve: planned ticket ──────────────────────────────────────────────────

test_approve_planned_ticket() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/lib" "$tmpdir/repos"
  local marker="$tmpdir/mutated.marker"
  _stub_lib_dir "$tmpdir/lib" "$marker" state-approve Approve state-ready Ready '[]' '[{"id":"lbl-approved","name":"approved"}]'
  _seed_manifest "$tmpdir/repos" WIL-1

  local out rc=0
  out=$(cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$tmpdir/lib" LOG_FILE="$tmpdir/logs/WIL-1-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?

  local manifest="$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"
  local approved stage
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  stage=$(jq -r '.stage // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"

  if [ "$rc" -eq 0 ] && [ "$approved" = "true" ] && [ "$stage" = "Ready" ] &&
    grep -q "approved=true" <<<"$out" && grep -q "approval_provenance=human" <<<"$out"; then
    _pass "approve.sh: approves a planned ticket, prints manifest fields"
  else
    _fail "approve.sh: should approve a planned ticket (rc=$rc approved=$approved stage=$stage out=$out)"
  fi
}

# ── approve: ad-hoc ticket (the _adhoc manifest flow.sh wrote on its way) ───

test_approve_adhoc_ticket() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/lib" "$tmpdir/repos"
  local marker="$tmpdir/mutated.marker"
  _stub_lib_dir "$tmpdir/lib" "$marker" state-approve Approve state-ready Ready '[]' '[{"id":"lbl-approved","name":"approved"}]'
  # An ad-hoc ticket held at the gate: flow.sh created its _adhoc manifest.
  (REPOS_ROOT="$tmpdir/repos" && export REPOS_ROOT && source "$LIB_DIR/manifest-write.sh" &&
    ensure_ticket_manifest WIL-1) >/dev/null 2>&1
  _seed_plan "$tmpdir" WIL-1

  local rc=0
  (cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$tmpdir/lib" LOG_FILE="$tmpdir/logs/WIL-1-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$APPROVE_SH" WIL-1) >/dev/null 2>&1 || rc=$?

  local init manifest approved
  init=$(cat "$tmpdir/repos/.ticket-auto/initiatives/_index/WIL-1.initiative" 2>/dev/null)
  manifest="$tmpdir/repos/.ticket-auto/initiatives/_adhoc/tickets/WIL-1/planner/manifest.json"
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"

  [ "$rc" -eq 0 ] && [ "$init" = "_adhoc" ] && [ "$approved" = "true" ] &&
    _pass "approve.sh: approves an ad-hoc ticket, does not silently no-op" ||
    _fail "approve.sh: should approve an ad-hoc ticket (rc=$rc init=$init approved=$approved)"
}

# ── reject: clears both fields on a previously approved ticket ──────────────

test_reject_clears_approval() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/lib" "$tmpdir/repos"
  local marker="$tmpdir/mutated.marker"
  _stub_lib_dir "$tmpdir/lib" "$marker" state-approve Approve state-todo Todo \
    '[{"id":"lbl-pre-approved","name":"pre-approved"}]' '[]'
  _seed_manifest "$tmpdir/repos" WIL-1 INIT-1 '{"approved":true,"approval_provenance":"human","stage":"Ready"}'

  local out rc=0
  out=$(cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$tmpdir/lib" LOG_FILE="$tmpdir/logs/WIL-1-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$REJECT_SH" WIL-1 2>&1) || rc=$?

  local manifest="$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"
  local approved provenance
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  provenance=$(jq -r '.approval_provenance // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"

  if [ "$rc" -eq 0 ] && [ -z "$approved" ] && [ -z "$provenance" ] && grep -q "approved=false" <<<"$out"; then
    _pass "reject.sh: clears approved and approval_provenance"
  else
    _fail "reject.sh: should clear both fields (rc=$rc approved=$approved provenance=$provenance out=$out)"
  fi
}

# ── approve: no manifest under the resolved root is refused (GitHub #818) ────
# A ticket held at the entry gate always has a manifest: flow.sh wrote it on
# the way there. So approve.sh no longer creates one: a missing manifest means
# REPOS_ROOT names the wrong project, and creating a fresh _adhoc manifest
# there recorded the approval where the ticket's own pipeline never looks.
test_approve_refused_without_manifest() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/repos"
  _seed_plan "$tmpdir" NOPE-1

  local rc=0 out
  out=$(cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" LOG_FILE="$tmpdir/logs/NOPE-1-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty NOPE-1 bash "$APPROVE_SH" NOPE-1 2>&1) || rc=$?
  local created=false
  [ ! -e "$tmpdir/repos/.ticket-auto" ] || created=true
  rm -rf "$tmpdir"

  if [ "$rc" -eq 3 ] && [ "$created" = "false" ] && grep -q "no manifest under REPOS_ROOT=" <<<"$out" &&
    ! grep -q "approved=true" <<<"$out"; then
    _pass "approve.sh: a ticket with no manifest under REPOS_ROOT is refused, nothing created"
  else
    _fail "approve.sh: should refuse a ticket with no manifest (rc=$rc created=$created out=$out)"
  fi
}

# ── approve: an exported REPOS_ROOT that disagrees with ./CLAUDE.md (#818) ───
# The person runs the command from project A's tickets root while their shell
# still exports project B's REPOS_ROOT. Both projects hold a manifest for the
# ticket. Nothing may be written to either; both roots are named.
test_approve_refused_on_repos_root_mismatch() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/A/tickets/logs" "$tmpdir/A/repos" "$tmpdir/B/repos"
  _seed_manifest "$tmpdir/A/repos" WIL-1
  _seed_manifest "$tmpdir/B/repos" WIL-1
  _seed_plan "$tmpdir/A/tickets" WIL-1
  printf '# Project A\n\n`REPOS_ROOT` = `%s`\n' "$tmpdir/A/repos" >"$tmpdir/A/tickets/CLAUDE.md"
  local before_a before_b
  before_a=$(cat "$tmpdir/A/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json")
  before_b=$(cat "$tmpdir/B/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json")

  local rc=0 out
  out=$(cd "$tmpdir/A/tickets" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/A/tickets/logs" REPOS_ROOT="$tmpdir/B/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  local after_a after_b
  after_a=$(cat "$tmpdir/A/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json")
  after_b=$(cat "$tmpdir/B/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json")
  local a_root="$tmpdir/A/repos" b_root="$tmpdir/B/repos"
  rm -rf "$tmpdir"

  if [ "$rc" -eq 3 ] && [ "$before_a" = "$after_a" ] && [ "$before_b" = "$after_b" ] &&
    grep -qF "environment: $b_root" <<<"$out" && grep -qF "CLAUDE.md: $a_root" <<<"$out" &&
    ! grep -q "approved=true" <<<"$out"; then
    _pass "approve.sh: an exported REPOS_ROOT that disagrees with ./CLAUDE.md is refused, both named"
  else
    _fail "approve.sh: should refuse a REPOS_ROOT mismatch (rc=$rc out=$out)"
  fi
}

# ── approve: a REPOS_ROOT that is not plain text is refused, never shown ─────
# The root and the manifest path are printed beside the prompt; an escape
# sequence in them could rewrite what the person reads (#818 review).
test_approve_refused_on_non_plain_repos_root() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local root="$tmpdir/r"$'\e[2J\e[H'"Approve WIL-1"
  mkdir -p "$root"
  _seed_manifest "$root" WIL-1
  _seed_plan "$tmpdir" WIL-1

  local rc=0 out
  out=$(cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$root" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  local approved
  approved=$(jq -r '.approved // empty' "$root/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json" 2>/dev/null)
  rm -rf "$tmpdir"

  if [ "$rc" -eq 3 ] && [ -z "$approved" ] && [[ "$out" != *$'\e'* ]] &&
    grep -q "is not plain text" <<<"$out"; then
    _pass "approve.sh: a REPOS_ROOT holding an escape sequence is refused and never printed"
  else
    _fail "approve.sh: should refuse a non-plain REPOS_ROOT (rc=$rc approved=$approved out=$(cat -v <<<"$out"))"
  fi
}

# ── approve: the prompt names the manifest before the id is typed (#818) ─────
# REPOS_ROOT from ./CLAUDE.md alone (nothing exported), and an exported one
# that names the same directory (trailing slash) is not a mismatch.
test_approve_prompt_names_target_manifest() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/tickets/logs" "$tmpdir/repos"
  _seed_manifest "$tmpdir/repos" WIL-1
  _seed_plan "$tmpdir/tickets" WIL-1
  printf 'REPOS_ROOT = %s\n' "$tmpdir/repos" >"$tmpdir/tickets/CLAUDE.md"
  local manifest="$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"

  local rc=0 out rc2=0 out2
  out=$(cd "$tmpdir/tickets" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/tickets/logs" FLOW_SH="$FLOW_SH_REAL" TICKET_TMP_DIR="$tmpdir/scratch" \
    human_pty WIL-1 env -u REPOS_ROOT bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  local approved
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  # Same directory, spelled with a trailing slash: agrees, already approved.
  out2=$(cd "$tmpdir/tickets" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/tickets/logs" REPOS_ROOT="$tmpdir/repos/" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc2=$?
  rm -rf "$tmpdir"

  if [ "$rc" -eq 0 ] && [ "$approved" = "true" ] &&
    grep -qF "Recording in: $manifest (REPOS_ROOT from the ./CLAUDE.md)" <<<"$out" &&
    [ "$rc2" -eq 0 ] && grep -q "already_approved=true" <<<"$out2"; then
    _pass "approve.sh: the prompt names the manifest; REPOS_ROOT from ./CLAUDE.md; same dir is no mismatch"
  else
    _fail "approve.sh: prompt should name the target manifest (rc=$rc approved=$approved rc2=$rc2 out=$out out2=$out2)"
  fi
}

# ── reject: the same REPOS_ROOT checks as approve.sh (lib/operator-root.sh) ──
# A rejection recorded in another project's manifest leaves this project's
# ticket approved. reject.sh resolves the root the way approve.sh does.

_reject_seed='{"approved":true,"approval_provenance":"human","stage":"Ready"}'

test_reject_refused_without_manifest() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/repos"

  local rc=0 out
  out=$(cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" LOG_FILE="$tmpdir/logs/NOPE-1-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty NOPE-1 bash "$REJECT_SH" NOPE-1 2>&1) || rc=$?
  local created=false
  [ ! -e "$tmpdir/repos/.ticket-auto" ] || created=true
  rm -rf "$tmpdir"

  if [ "$rc" -eq 3 ] && [ "$created" = "false" ] && grep -q "no manifest under REPOS_ROOT=" <<<"$out" &&
    ! grep -q "approved=false" <<<"$out"; then
    _pass "reject.sh: a ticket with no manifest under REPOS_ROOT is refused, nothing created"
  else
    _fail "reject.sh: should refuse a ticket with no manifest (rc=$rc created=$created out=$out)"
  fi
}

test_reject_refused_on_repos_root_mismatch() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/A/tickets/logs" "$tmpdir/A/repos" "$tmpdir/B/repos"
  _seed_manifest "$tmpdir/A/repos" WIL-1 INIT-1 "$_reject_seed"
  _seed_manifest "$tmpdir/B/repos" WIL-1 INIT-1 "$_reject_seed"
  printf '# Project A\n\n`REPOS_ROOT` = `%s`\n' "$tmpdir/A/repos" >"$tmpdir/A/tickets/CLAUDE.md"
  local before_a before_b
  before_a=$(cat "$tmpdir/A/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json")
  before_b=$(cat "$tmpdir/B/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json")

  local rc=0 out
  out=$(cd "$tmpdir/A/tickets" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/A/tickets/logs" REPOS_ROOT="$tmpdir/B/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$REJECT_SH" WIL-1 2>&1) || rc=$?
  local after_a after_b
  after_a=$(cat "$tmpdir/A/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json")
  after_b=$(cat "$tmpdir/B/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json")
  local a_root="$tmpdir/A/repos" b_root="$tmpdir/B/repos"
  rm -rf "$tmpdir"

  if [ "$rc" -eq 3 ] && [ "$before_a" = "$after_a" ] && [ "$before_b" = "$after_b" ] &&
    grep -qF "environment: $b_root" <<<"$out" && grep -qF "CLAUDE.md: $a_root" <<<"$out" &&
    ! grep -q "approved=false" <<<"$out"; then
    _pass "reject.sh: an exported REPOS_ROOT that disagrees with ./CLAUDE.md is refused, both named"
  else
    _fail "reject.sh: should refuse a REPOS_ROOT mismatch (rc=$rc out=$out)"
  fi
}

test_reject_refused_on_non_plain_repos_root() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs"
  local root="$tmpdir/r"$'\e[2J\e[H'"Reject WIL-1"
  mkdir -p "$root"
  _seed_manifest "$root" WIL-1 INIT-1 "$_reject_seed"

  local rc=0 out
  out=$(cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$root" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$REJECT_SH" WIL-1 2>&1) || rc=$?
  local approved
  approved=$(jq -r '.approved // empty' "$root/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json" 2>/dev/null)
  rm -rf "$tmpdir"

  if [ "$rc" -eq 3 ] && [ "$approved" = "true" ] && [[ "$out" != *$'\e'* ]] &&
    grep -q "is not plain text" <<<"$out"; then
    _pass "reject.sh: a REPOS_ROOT holding an escape sequence is refused and never printed"
  else
    _fail "reject.sh: should refuse a non-plain REPOS_ROOT (rc=$rc approved=$approved out=$(cat -v <<<"$out"))"
  fi
}

test_reject_prompt_names_target_manifest() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/tickets/logs" "$tmpdir/repos"
  _seed_manifest "$tmpdir/repos" WIL-1 INIT-1 "$_reject_seed"
  printf 'REPOS_ROOT = %s\n' "$tmpdir/repos" >"$tmpdir/tickets/CLAUDE.md"
  local manifest="$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"

  local rc=0 out
  out=$(cd "$tmpdir/tickets" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$LIB_DIR" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/tickets/logs" FLOW_SH="$FLOW_SH_REAL" TICKET_TMP_DIR="$tmpdir/scratch" \
    human_pty WIL-1 env -u REPOS_ROOT bash "$REJECT_SH" WIL-1 2>&1) || rc=$?
  local approved
  approved=$(jq -r '.approved // empty' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"

  if [ "$rc" -eq 0 ] && [ -z "$approved" ] &&
    grep -qF "Recording in: $manifest (REPOS_ROOT from the ./CLAUDE.md)" <<<"$out"; then
    _pass "reject.sh: the prompt names the manifest; REPOS_ROOT from ./CLAUDE.md"
  else
    _fail "reject.sh: prompt should name the target manifest (rc=$rc approved=$approved out=$out)"
  fi
}

# ── approve: clears a set needs-info flag (dor-readiness-gate-foundation 6.5) ─

test_approve_clears_needs_info_flag() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/lib" "$tmpdir/repos"
  local marker="$tmpdir/mutated.marker"
  _stub_lib_dir "$tmpdir/lib" "$marker" state-approve Approve state-ready Ready '[]' '[{"id":"lbl-approved","name":"approved"}]'
  _seed_manifest "$tmpdir/repos" WIL-1 INIT-1 '{"flags":["needs-info"]}'

  local out rc=0
  out=$(cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$tmpdir/lib" LOG_FILE="$tmpdir/logs/WIL-1-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?

  local manifest="$tmpdir/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"
  local flags
  flags=$(jq -c '.flags // []' "$manifest" 2>/dev/null)
  rm -rf "$tmpdir"

  if [ "$rc" -eq 0 ] && [ "$flags" = "[]" ] && grep -q "needs_info_cleared=true" <<<"$out"; then
    _pass "approve.sh: clears a set needs-info flag via needs-info-resolved"
  else
    _fail "approve.sh: should clear needs-info flag (rc=$rc flags=$flags out=$out)"
  fi
}

# ── approve: no-op when needs-info flag is absent ────────────────────────────

test_approve_noop_when_needs_info_absent() {
  local tmpdir
  tmpdir=$(mktemp -d)
  mkdir -p "$tmpdir/logs" "$tmpdir/lib" "$tmpdir/repos"
  local marker="$tmpdir/mutated.marker"
  _stub_lib_dir "$tmpdir/lib" "$marker" state-approve Approve state-ready Ready '[]' '[{"id":"lbl-approved","name":"approved"}]'
  _seed_manifest "$tmpdir/repos" WIL-1

  local out rc=0
  out=$(cd "$tmpdir" && FLEET_FENCE_ENFORCE=false CLAUDE_SKILLS_LIB="$tmpdir/lib" LOG_FILE="$tmpdir/logs/WIL-1-pipeline.log" \
    TICKET_FLOW_LOCK_DIR="$tmpdir/logs" REPOS_ROOT="$tmpdir/repos" FLOW_SH="$FLOW_SH_REAL" \
    human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  rm -rf "$tmpdir"

  if [ "$rc" -eq 0 ] && grep -q "needs_info_cleared=false" <<<"$out"; then
    _pass "approve.sh: no-op (needs_info_cleared=false) when flag is absent"
  else
    _fail "approve.sh: should report needs_info_cleared=false when flag absent (rc=$rc out=$out)"
  fi
}

test_approve_usage_error_on_missing_arg() {
  local rc=0
  bash "$APPROVE_SH" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] &&
    _pass "approve.sh: usage error (exit 1) with no ticket ID" ||
    _fail "approve.sh: should exit 1 with no ticket ID (got rc=$rc)"
}

# ── person-only: refusals ────────────────────────────────────────────────────

# _mk_ticket — prints a tmp root with a seeded WIL-1 manifest at Approve.
_mk_ticket() {
  local t
  t=$(mktemp -d)
  mkdir -p "$t/logs" "$t/repos"
  _seed_manifest "$t/repos" WIL-1 INIT-1 "${1:-{\"stage\":\"Approve\"\}}"
  echo "$t"
}
# _tenv <tmp> <cmd...> — cmd from the tmp tickets root, in the test env.
_tenv() {
  local t="$1"
  shift
  (cd "$t" && FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none CLAUDE_SKILLS_LIB="$LIB_DIR" \
    LOG_FILE="$t/logs/WIL-1-pipeline.log" FLEET_PIPELINE_LOG_DIR="$t/logs" \
    TICKET_FLOW_LOCK_DIR="$t/logs" REPOS_ROOT="$t/repos" FLOW_SH="$FLOW_SH_REAL" "$@")
}
_mf() { jq -r --arg f "$2" '.[$f] // empty' "$1/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json" 2>/dev/null; }
_events() {
  local n
  n=$(grep -c "\"event\":\"$2\"" "$1/logs/WIL-1-outbox.jsonl" 2>/dev/null) || n=0
  echo "$n"
}
# _untouched <tmp> — nothing approved, still at Approve, no approval event.
_untouched() {
  [ -z "$(_mf "$1" approved)" ] && [ "$(_mf "$1" stage)" = "Approve" ] &&
    [ "$(_events "$1" human-approved)" = "0" ] && [ "$(_events "$1" human-rejected)" = "0" ]
}

test_approve_refused_in_agent_or_worker_session() {
  local var t rc ok=true
  for var in CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION; do
    t=$(_mk_ticket)
    rc=0
    # A terminal is present and the right id is typed: the variable alone refuses.
    _tenv "$t" human_pty WIL-1 env "$var=1" bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
    { [ "$rc" -eq 4 ] && _untouched "$t" && grep -q 'agent or fleetd-worker context' "$t/out"; } || {
      ok=false
      echo "  $var: rc=$rc out=$(cat "$t/out")"
    }
    rm -rf "$t"
  done
  $ok && _pass "approve.sh: refused (exit 4) in an agent or fleetd-worker session, nothing recorded" ||
    _fail "approve.sh: an agent or fleetd-worker session must be refused"
}

# setsid drops the controlling terminal a developer's shell may have; the
# right id on stdin must not count.
test_approve_refused_without_terminal() {
  local t rc=0
  t=$(_mk_ticket)
  printf 'WIL-1\n' | _tenv "$t" human_env setsid -w bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
  if [ "$rc" -eq 4 ] && _untouched "$t" && grep -q 'no terminal' "$t/out"; then
    _pass "approve.sh: refused (exit 4) with no terminal, even with the id on stdin"
  else
    _fail "approve.sh: no terminal must be refused (rc=$rc out=$(cat "$t/out"))"
  fi
  rm -rf "$t"
}

test_approve_refused_on_wrong_typed_id() {
  local t rc ok=true answer
  for answer in "WIL-2" "yes" "" "wil-1"; do
    t=$(_mk_ticket)
    rc=0
    _tenv "$t" human_pty "$answer" bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
    { [ "$rc" -eq 6 ] && _untouched "$t"; } || {
      ok=false
      echo "  answer='$answer': rc=$rc out=$(cat "$t/out")"
    }
    rm -rf "$t"
  done
  $ok && _pass "approve.sh: a wrong, empty or generic answer records nothing (exit 6)" ||
    _fail "approve.sh: only the ticket id typed back may approve"
}

# Blanks around the typed id are a person's stray key; a blank inside it is
# another answer.
test_approve_typed_id_blanks() {
  local t rc ok=true answer
  for answer in " WIL-1" "WIL-1 " "  WIL-1  "; do
    t=$(_mk_ticket)
    rc=0
    _tenv "$t" human_pty "$answer" bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
    { [ "$rc" -eq 0 ] && [ "$(_mf "$t" approval_provenance)" = "human" ] &&
      [ "$(_events "$t" human-approved)" = "1" ]; } || {
      ok=false
      echo "  answer='$answer': rc=$rc out=$(cat "$t/out")"
    }
    rm -rf "$t"
  done
  for answer in "WIL- 1" "WI L-1" "W I L-1"; do
    t=$(_mk_ticket)
    rc=0
    _tenv "$t" human_pty "$answer" bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
    { [ "$rc" -eq 6 ] && _untouched "$t"; } || {
      ok=false
      echo "  answer='$answer': rc=$rc out=$(cat "$t/out")"
    }
    rm -rf "$t"
  done
  $ok && _pass "approve.sh: blanks around the typed id approve, a blank inside it records nothing (exit 6)" ||
    _fail "approve.sh: only the id itself, blanks around it aside, may approve"
}

test_approve_shows_ticket_and_stage_before_asking() {
  local t out rc=0
  t=$(_mk_ticket)
  out=$(_tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && grep -q 'Approve WIL-1 — current stage: Approve' <<<"$out" &&
    grep -q 'Type WIL-1 to confirm (anything else aborts)' <<<"$out" &&
    [ "$(_mf "$t" approval_provenance)" = "human" ] && [ "$(_events "$t" human-approved)" = "1" ]; then
    _pass "approve.sh: shows the ticket and stage, asks for the id, then records one human approval"
  else
    _fail "approve.sh: prompt or record wrong (rc=$rc out=$out)"
  fi
  rm -rf "$t"
}

# ── through the shared-scripts check (installed-root-resolution, A4.4) ──────
# approve.sh in ~/.claude/skills syncs the shared folder and runs itself again
# when the plugin was updated with no new session. The person-only checks
# must hold in that second run: the launcher changes no session marker and
# keeps the terminal. A fake HOME with two installed versions (0.1.0 synced,
# 0.2.0 recorded); nothing reads the real ~/.claude.
_ls_home() {
  local h
  h=$(mktemp -d)
  lsf_install "$h" ticket-auto-pipeline 0.1.0 >/dev/null
  lsf_install "$h" ticket-auto-pipeline 0.2.0 >/dev/null
  echo "$h"
}
# _ls_stale <home> — 0.1.0 in ~/.claude/skills, 0.2.0 recorded as installed.
_ls_stale() {
  local r1
  r1=$(lsf_root "$1" ticket-auto-pipeline 0.1.0)
  lsf_record "$1" ticket-auto-pipeline 0.1.0
  lsf_env "$1" env TICKET_LIB_SYNC_FORCE=1 CLAUDE_PLUGIN_ROOT="$r1" bash "$r1/hooks/lib-sync.sh" >/dev/null 2>&1
  lsf_record "$1" ticket-auto-pipeline 0.2.0 2026-02-01T00:00:00.000Z
}
# _ls_tenv <home> <tmp> <cmd...> — as _tenv, with the fake HOME and its synced
# libs (no CLAUDE_SKILLS_LIB, no FLOW_SH: what a person's shell has).
_ls_tenv() {
  local h="$1" t="$2"
  shift 2
  (
    cd "$t" || exit 1
    unset FLOW_SH CLAUDE_PLUGIN_ROOT CLAUDE_SKILLS_LIB TICKET_LIB_SYNC_CHECK LIB_SYNC_REEXEC TICKET_LIB_SYNC_FORCE
    export HOME="$h" PLANNER_DEV_SYNC=0 CLAUDE_PROJECT_DIR="$h/neutral"
    FLEET_FENCE_ENFORCE=false FLEET_BOARD_DRIVERS=none \
      LOG_FILE="$t/logs/WIL-1-pipeline.log" FLEET_PIPELINE_LOG_DIR="$t/logs" \
      TICKET_FLOW_LOCK_DIR="$t/logs" REPOS_ROOT="$t/repos" "$@"
  )
}

test_approve_after_resync_refused_in_agent_or_worker_session() {
  local h var t rc ok=true synced
  h=$(_ls_home)
  synced="$h/.claude/skills/ticket-approve/approve.sh"
  for var in CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION; do
    _ls_stale "$h"
    t=$(_mk_ticket)
    rc=0
    _ls_tenv "$h" "$t" human_pty WIL-1 env "$var=1" bash "$synced" WIL-1 >"$t/out" 2>&1 || rc=$?
    { [ "$rc" -eq 4 ] && _untouched "$t" && grep -q 'agent or fleetd-worker context' "$t/out" &&
      [ "$(grep -c 'lib-sync: ticket-auto-pipeline re-synced 0.1.0 -> 0.2.0' "$t/out")" = "1" ] &&
      [ "$(lsf_stamp "$h" ticket-auto-pipeline)" = "0.2.0" ]; } || {
      ok=false
      echo "  $var: rc=$rc stamp=$(lsf_stamp "$h" ticket-auto-pipeline) out=$(cat "$t/out")"
    }
    rm -rf "$t"
  done
  rm -rf "$h"
  $ok && _pass "approve.sh: after a re-sync and re-exec, an agent or fleetd-worker session is still refused (exit 4)" ||
    _fail "approve.sh: the re-exec after a re-sync must keep the agent-session refusal"
}

test_approve_after_resync_refused_without_terminal() {
  local h t rc=0
  h=$(_ls_home)
  _ls_stale "$h"
  t=$(_mk_ticket)
  printf 'WIL-1\n' | _ls_tenv "$h" "$t" human_env setsid -w bash "$h/.claude/skills/ticket-approve/approve.sh" WIL-1 >"$t/out" 2>&1 || rc=$?
  if [ "$rc" -eq 4 ] && _untouched "$t" && grep -q 'no terminal' "$t/out" &&
    [ "$(lsf_stamp "$h" ticket-auto-pipeline)" = "0.2.0" ]; then
    _pass "approve.sh: after a re-sync and re-exec, no terminal is still refused (exit 4)"
  else
    _fail "approve.sh: the re-exec after a re-sync must keep the terminal check (rc=$rc stamp=$(lsf_stamp "$h" ticket-auto-pipeline) out=$(cat "$t/out"))"
  fi
  rm -rf "$t" "$h"
}

test_approve_after_resync_person_approves_once() {
  local h t out rc=0
  h=$(_ls_home)
  _ls_stale "$h"
  t=$(_mk_ticket)
  out=$(_ls_tenv "$h" "$t" human_pty WIL-1 bash "$h/.claude/skills/ticket-approve/approve.sh" WIL-1 2>&1) || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(lsf_stamp "$h" ticket-auto-pipeline)" = "0.2.0" ] &&
    [ "$(grep -c 'Type WIL-1 to confirm (anything else aborts)' <<<"$out")" = "1" ] &&
    [ "$(grep -c 're-synced 0.1.0 -> 0.2.0' <<<"$out")" = "1" ] &&
    [ "$(_mf "$t" approval_provenance)" = "human" ] && [ "$(_events "$t" human-approved)" = "1" ]; then
    _pass "approve.sh: after a re-sync and re-exec, a person at a terminal is asked once and approves once"
  else
    _fail "approve.sh: a person must still approve after a re-sync (rc=$rc stamp=$(lsf_stamp "$h" ticket-auto-pipeline) out=$out)"
  fi
  rm -rf "$t" "$h"
}

test_no_bypass_flag_or_variable() {
  local t rc=0 ok=true f
  t=$(_mk_ticket)
  _tenv "$t" human_env bash "$APPROVE_SH" WIL-1 --yes >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || ok=false
  rc=0
  _tenv "$t" human_env bash "$REJECT_SH" WIL-1 --force >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || ok=false
  _untouched "$t" || ok=false
  rm -rf "$t"
  for f in "$APPROVE_SH" "$REJECT_SH" "$LIB_DIR/human-terminal.sh"; do
    ! grep -qE '(APPROVE|REJECT|HUMAN_TERMINAL)_(SKIP|FORCE|NO_TTY|ASSUME|TEST)|--force|--yes|--no-tty' "$f" || ok=false
  done
  $ok && _pass "approve.sh/reject.sh: no flag or variable skips the terminal check" ||
    _fail "approve.sh/reject.sh: a bypass flag or variable exists"
}

# ── reject: the same refusals ────────────────────────────────────────────────

test_reject_refusals() {
  local t rc ok=true seed='{"approved":true,"approval_provenance":"human","stage":"Ready"}'
  _kept() { [ "$(_mf "$1" approved)" = "true" ] && [ "$(_mf "$1" stage)" = "Ready" ] && [ "$(_events "$1" human-rejected)" = "0" ]; }
  t=$(_mk_ticket "$seed")
  rc=0
  _tenv "$t" human_pty WIL-1 env CLAUDE_CODE_SESSION_ID=abc bash "$REJECT_SH" WIL-1 >/dev/null 2>&1 || rc=$?
  { [ "$rc" -eq 4 ] && _kept "$t"; } || {
    ok=false
    echo "  agent session: rc=$rc"
  }
  rc=0
  printf 'WIL-1\n' | _tenv "$t" human_env setsid -w bash "$REJECT_SH" WIL-1 >/dev/null 2>&1 || rc=$?
  { [ "$rc" -eq 4 ] && _kept "$t"; } || {
    ok=false
    echo "  no terminal: rc=$rc"
  }
  rc=0
  _tenv "$t" human_pty nope bash "$REJECT_SH" WIL-1 >/dev/null 2>&1 || rc=$?
  { [ "$rc" -eq 6 ] && _kept "$t"; } || {
    ok=false
    echo "  wrong id: rc=$rc"
  }
  rm -rf "$t"
  $ok && _pass "reject.sh: refused in an agent session, with no terminal and on a wrong id; approval kept" ||
    _fail "reject.sh: must refuse like approve.sh"
}

# ── flow.sh called directly ──────────────────────────────────────────────────

test_flow_direct_human_triggers_refused_for_agents() {
  local t rc ok=true args
  # human-approve with the provenance named, with none (the default is
  # human), pr-iterate with none, and human-reject.
  for args in "human-approve --provenance human" "human-approve" "pr-iterate" "human-reject"; do
    t=$(_mk_ticket)
    rc=0
    # shellcheck disable=SC2086
    _tenv "$t" human_pty x env CLAUDE_CODE_SESSION_ID=abc bash "$FLOW_SH_REAL" WIL-1 $args >"$t/out" 2>&1 || rc=$?
    { [ "$rc" -eq 15 ] && _untouched "$t" && [ ! -s "$t/logs/WIL-1-pipeline.log" ]; } || {
      ok=false
      echo "  agent session, $args: rc=$rc out=$(cat "$t/out")"
    }
    rc=0
    # shellcheck disable=SC2086
    _tenv "$t" human_env setsid -w bash "$FLOW_SH_REAL" WIL-1 $args >"$t/out" 2>&1 </dev/null || rc=$?
    { [ "$rc" -eq 15 ] && _untouched "$t"; } || {
      ok=false
      echo "  no terminal, $args: rc=$rc out=$(cat "$t/out")"
    }
    rm -rf "$t"
  done
  $ok && _pass "flow.sh: human-approve/pr-iterate (provenance human) and human-reject refused (exit 15) for an agent session and with no terminal" ||
    _fail "flow.sh: a person-only trigger was applied without a person"
}

test_flow_policy_approval_unaffected() {
  local t rc=0
  t=$(_mk_ticket)
  # An agent session with no terminal: what gate-check.sh's auto-approve is.
  _tenv "$t" env CLAUDE_CODE_SESSION_ID=abc FLEET_WORKER_PID=1 setsid -w \
    bash "$FLOW_SH_REAL" WIL-1 human-approve --provenance policy >/dev/null 2>&1 </dev/null || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(_mf "$t" approved)" = "true" ] && [ "$(_mf "$t" approval_provenance)" = "policy" ] &&
    [ "$(_mf "$t" stage)" = "Ready" ] && [ "$(_events "$t" human-approved)" = "1" ] &&
    [ "$(_event_prov "$t")" = "policy" ]; then
    _pass "flow.sh: a policy approval (the simple-ticket auto-approve) still works from an agent session, event provenance policy"
  else
    _fail "flow.sh: policy approval broken (rc=$rc approved=$(_mf "$t" approved) provenance=$(_mf "$t" approval_provenance))"
  fi
  rm -rf "$t"
}

test_flow_invalid_provenance_is_usage_error() {
  local t rc=0
  t=$(_mk_ticket)
  _tenv "$t" bash "$FLOW_SH_REAL" WIL-1 human-approve --provenance operator >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ] && _untouched "$t"; then
    _pass "flow.sh: an unknown provenance is a usage error, nothing applied"
  else
    _fail "flow.sh: unknown provenance (rc=$rc)"
  fi
  rm -rf "$t"
}

test_writer_refuses_human_provenance_for_agents() {
  local t rc=0 ok=true
  t=$(_mk_ticket)
  REPOS_ROOT="$t/repos" human_env env CLAUDE_CODE_SESSION_ID=abc bash -c \
    "source '$LIB_DIR/manifest-write.sh'; set_ticket_approval WIL-1 true human" 2>/dev/null || rc=$?
  { [ "$rc" -eq 4 ] && [ -z "$(_mf "$t" approved)" ]; } || ok=false
  rc=0
  REPOS_ROOT="$t/repos" human_env env FLEET_WORKER_PID=7 bash -c \
    "source '$LIB_DIR/manifest-write.sh'; set_ticket_approval WIL-1 true policy" 2>/dev/null || rc=$?
  { [ "$rc" -eq 0 ] && [ "$(_mf "$t" approval_provenance)" = "policy" ]; } || ok=false
  rm -rf "$t"
  $ok && _pass "set_ticket_approval: human refused (exit 4) in an agent context, policy written" ||
    _fail "set_ticket_approval: provenance refusal wrong (rc=$rc)"
}

# ── plan binding (lib/plan-binding.sh) ───────────────────────────────────────

_plan_file() { echo "$1/WIL-1--test/simple-fix.md"; }
# _event_prov <tmp> — data.provenance of every human-approved event, one per line.
_event_prov() { jq -r 'select(.event == "human-approved") | .data.provenance // "none"' "$1/logs/WIL-1-outbox.jsonl" 2>/dev/null; }
_bound_id() { jq -r '.approved_plan.id // empty' "$1/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json" 2>/dev/null; }

test_approve_records_plan_binding() {
  local t out rc=0 files
  t=$(_mk_ticket)
  out=$(_tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  files=$(jq -c '.approved_plan | [.type, (.files | map(.path))]' \
    "$t/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json" 2>/dev/null)
  local id
  id=$(_bound_id "$t")
  if [ "$rc" -eq 0 ] && [ "$files" = '["simple-fix",["simple-fix.md"]]' ] && [[ "$id" =~ ^[0-9a-f]{64}$ ]] &&
    grep -q "Plan: simple-fix ${id:0:12} in .*WIL-1--test, 1 file(s):" <<<"$out" &&
    grep -q '  simple-fix.md (' <<<"$out" && grep -q "plan_id=${id:0:12}" <<<"$out"; then
    _pass "approve.sh: shows the plan's short id and files, records approved_plan with the approval"
  else
    _fail "approve.sh: plan binding not recorded or not shown (rc=$rc files=$files out=$out)"
  fi
  rm -rf "$t"
}

# human-cost-evidence D2/D3: the event says a person approved, and the
# binding says who and when — from the local manifest, no tracker call.
test_approve_records_who_and_when() {
  local t rc=0 by at ok=true mf
  t=$(_mk_ticket)
  mf="$t/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"
  TICKET_APPROVE_BY='Pat|Example;x' _tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 >/dev/null 2>&1 || rc=$?
  by=$(jq -r '.approved_plan.by // empty' "$mf" 2>/dev/null)
  at=$(jq -r '.approved_plan.recorded_at // empty' "$mf" 2>/dev/null)
  { [ "$rc" -eq 0 ] && [ "$by" = "Pat Example x" ] && [[ "$at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]; } || ok=false
  [ "$(_event_prov "$t")" = "human" ] || ok=false
  rm -rf "$t"
  # No TICKET_APPROVE_BY: git's user.name, else $USER — never empty.
  t=$(_mk_ticket)
  mf="$t/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"
  rc=0
  (
    unset TICKET_APPROVE_BY
    _tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 >/dev/null 2>&1
  ) || rc=$?
  { [ "$rc" -eq 0 ] && [ -n "$(jq -r '.approved_plan.by // empty' "$mf" 2>/dev/null)" ]; } || ok=false
  rm -rf "$t"
  $ok && _pass "approve.sh: approved_plan holds by (pipes and semicolons stripped) and recorded_at; the event has provenance human" ||
    _fail "approve.sh: who/when not recorded (rc=$rc by=$by at=$at)"
}

test_approve_refused_without_plan() {
  local t rc=0
  t=$(_mk_ticket)
  rm -rf "$t/WIL-1--test"
  _tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
  if [ "$rc" -eq 7 ] && _untouched "$t" && grep -q 'no plan artifact found' "$t/out" &&
    ! grep -q 'anything else aborts' "$t/out"; then
    _pass "approve.sh: no plan artifact is a refusal (exit 7), nothing asked or recorded"
  else
    _fail "approve.sh: approving with no plan must be refused (rc=$rc out=$(cat "$t/out"))"
  fi
  rm -rf "$t"
}

test_approve_refused_for_symlinked_plan() {
  local t rc=0
  t=$(_mk_ticket)
  cp "$(_plan_file "$t")" "$t/copy.md"
  rm "$(_plan_file "$t")"
  ln -s "$t/copy.md" "$(_plan_file "$t")"
  _tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
  if [ "$rc" -eq 7 ] && _untouched "$t" && grep -q 'not a regular file' "$t/out"; then
    _pass "approve.sh: a symlinked plan file is refused (exit 7), nothing recorded"
  else
    _fail "approve.sh: a symlinked plan must be refused (rc=$rc out=$(cat "$t/out"))"
  fi
  rm -rf "$t"
}

test_approve_refused_for_non_plain_plan_file_name() {
  local t rc=0
  t=$(_mk_ticket)
  rm -rf "$t/WIL-1--test"
  mkdir -p "$t/openspec/changes/wil-1-fix"
  printf -- '- [ ] task\n' >"$t/openspec/changes/wil-1-fix/tasks.md"
  printf 'x\n' >"$t/openspec/changes/wil-1-fix/"$'evil\033[2Jname.md'
  _tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
  if [ "$rc" -eq 7 ] && _untouched "$t" && grep -q 'not plain text' "$t/out" && ! grep -q 'evil' "$t/out"; then
    _pass "approve.sh: a plan file name that is not plain text is refused, never printed"
  else
    _fail "approve.sh: a non-plain plan file name must be refused (rc=$rc out=$(cat -v "$t/out"))"
  fi
  rm -rf "$t"
}

# GitHub #767's shortcut fires nothing only while the recorded binding is the
# plan as it stands; a plan that changed, even by appended bytes, is approved
# again and re-bound.
test_approve_reapprove_rebinds_changed_plan() {
  local t out rc=0 id1 id2 ok=true
  t=$(_mk_ticket)
  _tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 >/dev/null 2>&1 || ok=false
  id1=$(_bound_id "$t")
  # Unchanged: already approved, nothing asked, no second event.
  out=$(_tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  { [ "$rc" -eq 0 ] && grep -q 'already_approved=true' <<<"$out" && ! grep -q 'anything else aborts' <<<"$out" &&
    [ "$(_events "$t" human-approved)" = "1" ] && [ "$(_bound_id "$t")" = "$id1" ]; } || {
    ok=false
    echo "  unchanged: rc=$rc out=$out"
  }
  # Ticking a checkbox is not a change either.
  sed -i 's/- \[ \] change it/- [x] change it/' "$(_plan_file "$t")"
  rc=0
  out=$(_tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  { [ "$rc" -eq 0 ] && grep -q 'already_approved=true' <<<"$out"; } || {
    ok=false
    echo "  ticked: rc=$rc out=$out"
  }
  # Appended bytes: a real approval again, new binding.
  printf '\n## Amendment #1\nanswer\n' >>"$(_plan_file "$t")"
  rc=0
  out=$(_tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  id2=$(_bound_id "$t")
  { [ "$rc" -eq 0 ] && grep -q 'already_approved=false' <<<"$out" && grep -q 'anything else aborts' <<<"$out" &&
    [ "$(_events "$t" human-approved)" = "2" ] && [ -n "$id2" ] && [ "$id2" != "$id1" ]; } || {
    ok=false
    echo "  appended: rc=$rc id1=$id1 id2=$id2 out=$out"
  }
  # An approval from before plan binding (no record) is approved again.
  jq 'del(.approved_plan)' "$t/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json" >"$t/m" &&
    mv "$t/m" "$t/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"
  rc=0
  out=$(_tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || rc=$?
  { [ "$rc" -eq 0 ] && grep -q 'already_approved=false' <<<"$out" && [ "$(_bound_id "$t")" = "$id2" ]; } || {
    ok=false
    echo "  legacy: rc=$rc out=$out"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: the already-approved shortcut holds only for the exact bound plan; a changed or unbound plan is approved again and re-bound" ||
    _fail "approve.sh: re-approval does not follow the plan binding"
}

test_reject_clears_plan_binding() {
  local t rc=0
  t=$(_mk_ticket)
  _tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 >/dev/null 2>&1 || rc=$?
  [ -n "$(_bound_id "$t")" ] || rc=99
  _tenv "$t" human_pty WIL-1 bash "$REJECT_SH" WIL-1 >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ] && [ -z "$(_bound_id "$t")" ] && [ -z "$(_mf "$t" approved)" ]; then
    _pass "reject.sh: clears approved_plan with the approval"
  else
    _fail "reject.sh: approved_plan must be cleared with the approval (rc=$rc bound=$(_bound_id "$t"))"
  fi
  rm -rf "$t"
}

test_binding_writer_refuses_agents_and_unapproved() {
  local t rc=0 ok=true rec='{"type":"simple-fix","id":"'"$(printf 'a%.0s' {1..64})"'","files":[{"path":"simple-fix.md","size":1,"sha256":"'"$(printf 'b%.0s' {1..64})"'"}]}'
  t=$(_mk_ticket)
  REPOS_ROOT="$t/repos" human_env env CLAUDE_CODE_SESSION_ID=abc bash -c \
    "source '$LIB_DIR/manifest-write.sh'; set_ticket_approved_plan WIL-1 '$rec'" 2>/dev/null || rc=$?
  [ "$rc" -eq 4 ] || ok=false
  rc=0
  REPOS_ROOT="$t/repos" human_env bash -c \
    "source '$LIB_DIR/manifest-write.sh'; set_ticket_approved_plan WIL-1 '$rec'" 2>/dev/null || rc=$?
  [ "$rc" -eq 5 ] || ok=false
  [ -z "$(_bound_id "$t")" ] || ok=false
  rm -rf "$t"
  $ok && _pass "set_ticket_approved_plan: refused in an agent context (4) and with no human approval (5)" ||
    _fail "set_ticket_approved_plan: refusals wrong"
}

# ── one approval covers the Regression Risk (one-approval-action) ───────────
# approve.sh shows the risk above its one question and, on the risk id typed
# back, records the approval, the plan binding and one acknowledgement per
# version shown. One test per scenario of the approval-covers-regression-risk
# spec. HUMAN_PTY_BEFORE_ANSWER changes something "while it is on screen".

RISK_SH="$LIB_DIR/regression-risk.sh"
ACK_SH="$LIB_DIR/regression-ack.sh"
_notes_file() { echo "$1/WIL-1--test/notes.md"; }
_mfile() { echo "$1/repos/.ticket-auto/initiatives/INIT-1/tickets/WIL-1/planner/manifest.json"; }
# _risk_notes <tmp> <detail|none> [more markdown] — notes.md with (or without)
# a Regression Risk section, then any further sections.
_risk_notes() {
  {
    echo "# Notes"
    if [ "$2" != "none" ]; then
      echo
      echo "## ⚠️ Regression Risk"
      echo
      echo "| \`src/a.ts\` | WIL-0 [local-ticket] | CONFLICT | $2 |"
      echo
      echo "**Status:** UNACKNOWLEDGED"
    fi
    echo
    [ -z "${3:-}" ] || printf '%b\n' "$3"
    echo "## Session Log"
  } >"$(_notes_file "$1")"
}
_risk_sha() { human_env bash "$RISK_SH" fingerprint "$(_notes_file "$1")"; }
_risk_record() { _tenv "$1" human_env env -u TICKET_ID bash "$RISK_SH" record WIL-1 "$(_notes_file "$1")" >/dev/null 2>&1; }
_risk_check() { _tenv "$1" human_env env -u TICKET_ID bash "$RISK_SH" check WIL-1 "$(_notes_file "$1")" 2>/dev/null; }
# _mk_risk_ticket [detail] — a ticket at Approve whose risk EXEC recorded.
_mk_risk_ticket() {
  local t
  t=$(_mk_ticket)
  _risk_notes "$t" "${1:-prior fix guards the null case}"
  _risk_record "$t"
  echo "$t"
}
_acks() { jq -c '[(.regression_acks // [])[] | select(.provenance == "human") | .risk]' "$(_mfile "$1")" 2>/dev/null; }
_approve() { # <tmp> <answer> → output in $_OUT, exit code in $_RC
  _RC=0
  _OUT=$(_tenv "$1" human_pty "$2" bash "$APPROVE_SH" WIL-1 2>&1) || _RC=$?
}
# _nothing_recorded <tmp> <manifest before> — manifest untouched, no outbox.
_nothing_recorded() {
  [ "$(cat "$(_mfile "$1")")" = "$2" ] && [ ! -e "$1/logs/WIL-1-outbox.jsonl" ]
}
# _line_no <pattern> — first line of $_OUT matching the fixed string.
_line_no() { grep -nF -- "$1" <<<"$_OUT" | head -1 | cut -d: -f1; }

test_approve_acknowledges_the_risk_shown() {
  local t sha id ok=true gate
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  id="${sha:0:12}"
  _approve "$t" "$id"
  [ "$_RC" -eq 0 ] || ok=false
  # The risk text and its id are the last block before the question.
  local l_plan l_risk l_text l_typing l_q
  l_plan=$(_line_no "Plan: simple-fix")
  l_risk=$(_line_no "--- risk $id: the section as notes.md has it now ---")
  l_text=$(_line_no "prior fix guards the null case")
  l_typing=$(_line_no "Typing $id approves the plan for WIL-1 and acknowledges the regression risk above (1 version(s)).")
  l_q=$(_line_no "Type $id to confirm (anything else aborts)")
  { [ -n "$l_plan" ] && [ -n "$l_risk" ] && [ -n "$l_text" ] && [ -n "$l_typing" ] && [ -n "$l_q" ] &&
    [ "$l_plan" -lt "$l_risk" ] && [ "$l_risk" -lt "$l_text" ] && [ "$l_text" -lt "$l_typing" ] &&
    [ "$((l_typing + 1))" -eq "$l_q" ]; } || ok=false
  ! grep -qF "Type WIL-1 to confirm" <<<"$_OUT" || ok=false
  # Approval, binding and the acknowledgement of exactly that risk.
  { [ "$(_mf "$t" approved)" = "true" ] && [ "$(_mf "$t" approval_provenance)" = "human" ] &&
    [ -n "$(_bound_id "$t")" ] && [ "$(_acks "$t")" = "[\"$sha\"]" ]; } || ok=false
  { grep -qx 'regression_risk=acknowledged' <<<"$_OUT" && grep -qx 'regression_risk_versions=1' <<<"$_OUT" &&
    grep -qx 'regression_ack_event=written' <<<"$_OUT"; } || ok=false
  gate=$(_risk_check "$t") || ok=false
  grep -qx 'REGRESSION_RISK_GATE=pass' <<<"$gate" || ok=false
  $ok && _pass "approve.sh: the risk is the last block above the question; its id records approval, binding and acknowledgement; the gate passes" ||
    _fail "approve.sh: one approval should cover the risk shown (rc=$_RC acks=$(_acks "$t") out=$_OUT)"
  rm -rf "$t"
}

test_approve_risk_event_order() {
  local t sha order data idem
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  _approve "$t" "${sha:0:12}"
  order=$(jq -r 'select(.event == "human-approved" or .event == "gate-released") | .event' "$t/logs/WIL-1-outbox.jsonl" 2>/dev/null | tr '\n' ' ')
  data=$(jq -c 'select(.event == "gate-released") | .data' "$t/logs/WIL-1-outbox.jsonl" 2>/dev/null)
  idem=$(jq -r 'select(.event == "gate-released") | .idem' "$t/logs/WIL-1-outbox.jsonl" 2>/dev/null)
  if [ "$_RC" -eq 0 ] && [ "$order" = "human-approved gate-released " ] &&
    [ "$data" = "{\"provenance\":\"human\",\"gate\":\"regression-risk\",\"risk\":\"$sha\",\"via\":\"approve\"}" ] &&
    [ "$idem" = "WIL-1:regression-ack:${sha:0:12}" ]; then
    _pass "approve.sh: the outbox holds human-approved, then one gate-released (human, regression-risk, via approve, the ack script's idem key)"
  else
    _fail "approve.sh: event order or data wrong (rc=$_RC order=$order data=$data idem=$idem)"
  fi
  rm -rf "$t"
}

test_ack_script_after_combined_approval_writes_nothing() {
  local t sha out rc=0 before
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  _approve "$t" "${sha:0:12}"
  before=$(jq -c '.regression_acks' "$(_mfile "$t")")
  # No prompt on a repeat: a wrong answer would abort if one were asked.
  out=$(_tenv "$t" human_pty "not-the-id" env -u TICKET_ID bash "$ACK_SH" WIL-1 --notes "$(_notes_file "$t")" 2>&1) || rc=$?
  if [ "$_RC" -eq 0 ] && [ "$rc" -eq 0 ] && grep -qx 'already_acknowledged=true' <<<"$out" &&
    ! grep -q 'anything else aborts' <<<"$out" && [ "$(_events "$t" gate-released)" = "1" ] &&
    [ "$(jq -c '.regression_acks' "$(_mfile "$t")")" = "$before" ]; then
    _pass "regression-ack.sh after a combined approval: nothing to acknowledge, no second gate-released"
  else
    _fail "regression-ack.sh after a combined approval should be a no-op (rc=$rc out=$out)"
  fi
  rm -rf "$t"
}

test_approve_risk_wrong_answer_records_nothing() {
  local t sha before ok=true answer
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  before=$(cat "$(_mfile "$t")")
  # The ticket id is on the command line: it is no answer when a risk is shown.
  for answer in "WIL-1" "yes" "" "${sha:12:12}"; do
    _approve "$t" "$answer"
    { [ "$_RC" -eq 6 ] && _nothing_recorded "$t" "$before" && _untouched "$t"; } || {
      ok=false
      echo "  answer='$answer': rc=$_RC"
    }
  done
  rm -rf "$t"
  $ok && _pass "approve.sh: with a risk shown, the ticket id or any other answer records nothing (exit 6)" ||
    _fail "approve.sh: only the risk id may approve when a risk is shown"
}

test_approve_plan_or_risk_changed_on_screen() {
  local t sha before ok=true
  # The plan changes while the prompt is up.
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  before=$(cat "$(_mfile "$t")")
  HUMAN_PTY_BEFORE_ANSWER="printf 'more\n' >>'$(_plan_file "$t")'" _approve "$t" "${sha:0:12}"
  { [ "$_RC" -eq 6 ] && _nothing_recorded "$t" "$before" && grep -q 'plan for WIL-1 changed while it was on screen' <<<"$_OUT"; } || {
    ok=false
    echo "  plan changed: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  # The Regression Risk section changes while the prompt is up.
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  before=$(cat "$(_mfile "$t")")
  HUMAN_PTY_BEFORE_ANSWER="sed -i 's/guards the null case/is removed/' '$(_notes_file "$t")'" _approve "$t" "${sha:0:12}"
  { [ "$_RC" -eq 6 ] && _nothing_recorded "$t" "$before" && grep -q 'Regression Risk for WIL-1 changed while it was on screen' <<<"$_OUT"; } || {
    ok=false
    echo "  risk changed: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: a plan or a Regression Risk section that changes while on screen records nothing (exit 6)" ||
    _fail "approve.sh: a change while on screen must record nothing"
}

test_approve_version_recorded_on_screen_not_acknowledged() {
  local t sha new mf
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  mf=$(_mfile "$t")
  new=$(printf 'c%.0s' {1..64})
  HUMAN_PTY_BEFORE_ANSWER="jq -c '.regression_risks += [{risk: \"$new\", recorded_at: \"2026-01-01T00:00:00Z\", plain: true, body: \"never shown\"}]' '$mf' >'$mf.n' && mv '$mf.n' '$mf'" \
    _approve "$t" "${sha:0:12}"
  if [ "$_RC" -eq 6 ] && [ "$(_acks "$t")" = "[]" ] && [ -z "$(_mf "$t" approved)" ] &&
    [ "$(jq '.regression_risks | length' "$mf")" = "2" ] &&
    ! grep -q 'regression_risk=acknowledged' <<<"$_OUT" && [ "$(_events "$t" gate-released)" = "0" ]; then
    _pass "approve.sh: a version recorded while the prompt is up is not acknowledged; nothing is recorded (exit 6)"
  else
    _fail "approve.sh: a version that was not shown must not be acknowledged (rc=$_RC acks=$(_acks "$t") out=$_OUT)"
  fi
  rm -rf "$t"
}

test_approve_withheld_version_is_plan_only() {
  local t ok=true mf bad
  # An earlier version recorded as not plain: no stored text to show.
  t=$(_mk_risk_ticket "stated plainly")
  mf=$(_mfile "$t")
  bad=$(printf 'b%.0s' {1..64})
  jq -c --arg r "$bad" '.regression_risks = [{risk: $r, recorded_at: "2026-01-01T00:00:00Z", plain: false, body: null}] + .regression_risks' "$mf" >"$mf.n" && mv "$mf.n" "$mf"
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && [ "$(_mf "$t" approved)" = "true" ] && [ -n "$(_bound_id "$t")" ] && [ "$(_acks "$t")" = "[]" ] &&
    grep -qx 'regression_risk=withheld' <<<"$_OUT" && grep -qx 'regression_risk_versions=2' <<<"$_OUT" &&
    ! grep -q '^regression_ack_event=' <<<"$_OUT" &&
    grep -qF 'A Regression Risk is recorded but cannot be shown. This approval does not acknowledge it.' <<<"$_OUT" &&
    grep -qF 'Type WIL-1 to confirm' <<<"$_OUT" && ! grep -q 'stated plainly' <<<"$_OUT" &&
    grep -qF 'bash ~/.claude/skills/lib/regression-ack.sh WIL-1' <<<"$_OUT" &&
    [ "$(_events "$t" gate-released)" = "0" ]; } || {
    ok=false
    echo "  recorded as not plain: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  # The section as it stands holds an escape sequence: nothing of it is shown.
  t=$(_mk_ticket)
  _risk_notes "$t" $'removes the guard\e[2Khidden'
  _risk_record "$t"
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && [ "$(_mf "$t" approved)" = "true" ] && [ "$(_acks "$t")" = "[]" ] &&
    grep -qx 'regression_risk=withheld' <<<"$_OUT" && ! grep -q 'hidden' <<<"$_OUT" &&
    [[ "${_OUT%%Type WIL-1 to confirm*}" != *$'\e'* ]]; } || {
    ok=false
    echo "  section not plain: rc=$_RC out=$(cat -v <<<"$_OUT")"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: a risk that cannot be shown is never acknowledged; the plan is approved, regression_risk=withheld" ||
    _fail "approve.sh: a withheld risk must leave a plan-only approval"
}

test_approve_risk_recorded_but_notes_unreadable() {
  local t
  t=$(_mk_risk_ticket)
  rm -f "$(_notes_file "$t")"
  _approve "$t" WIL-1
  if [ "$_RC" -eq 0 ] && [ "$(_mf "$t" approved)" = "true" ] && [ -n "$(_bound_id "$t")" ] && [ "$(_acks "$t")" = "[]" ] &&
    grep -qx 'regression_risk=withheld' <<<"$_OUT" && grep -qx 'regression_risk_versions=1' <<<"$_OUT" &&
    grep -qF 'cannot be shown. This approval does not acknowledge it.' <<<"$_OUT"; then
    _pass "approve.sh: a recorded risk with no notes.md is withheld; the plan is approved"
  else
    _fail "approve.sh: a recorded risk with no notes.md should be withheld (rc=$_RC out=$_OUT)"
  fi
  rm -rf "$t"
}

# _flow_then <tmp> <command> — a flow.sh that runs the real one and, after a
# human-approve, the command: something that happens between the approval
# and the acknowledgement write.
_flow_then() {
  cat >"$1/flow-then.sh" <<EOF
#!/usr/bin/env bash
bash "$FLOW_SH_REAL" "\$@"
rc=\$?
if [ "\$2" = "human-approve" ] && [ "\$rc" -eq 0 ]; then
  $2
fi
exit \$rc
EOF
}

test_approve_ack_write_fails_exit_20() {
  local t sha ok=true mf new
  # notes.md no longer says what was shown when the acknowledgement is due.
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  _flow_then "$t" "sed -i 's/guards the null case/is removed/' '$(_notes_file "$t")'"
  _RC=0
  _OUT=$(FLOW_SH_REAL="$t/flow-then.sh" _tenv "$t" human_pty "${sha:0:12}" bash "$APPROVE_SH" WIL-1 2>&1) || _RC=$?
  { [ "$_RC" -eq 20 ] && [ "$(_mf "$t" approved)" = "true" ] && [ "$(_mf "$t" stage)" = "Ready" ] && [ -n "$(_bound_id "$t")" ] &&
    [ "$(_acks "$t")" = "[]" ] && [ "$(_events "$t" gate-released)" = "0" ] && [ "$(_events "$t" human-approved)" = "1" ] &&
    grep -qx 'approved=true' <<<"$_OUT" && grep -qx 'regression_risk=outstanding' <<<"$_OUT" &&
    grep -qx 'regression_ack_event=failed' <<<"$_OUT" &&
    grep -qF 'Run: bash ~/.claude/skills/lib/regression-ack.sh WIL-1' <<<"$_OUT"; } || {
    ok=false
    echo "  section changed after the approval: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  # Another version is recorded after the approval: the one shown is
  # acknowledged, the other is not, and the run does not report success.
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  mf=$(_mfile "$t")
  new=$(printf 'c%.0s' {1..64})
  _flow_then "$t" "jq -c '.regression_risks += [{risk: \"$new\", recorded_at: \"2026-01-01T00:00:00Z\", plain: true, body: \"never shown\"}]' '$mf' >'$mf.n' && mv '$mf.n' '$mf'"
  _RC=0
  _OUT=$(FLOW_SH_REAL="$t/flow-then.sh" _tenv "$t" human_pty "${sha:0:12}" bash "$APPROVE_SH" WIL-1 2>&1) || _RC=$?
  { [ "$_RC" -eq 20 ] && [ "$(_mf "$t" approved)" = "true" ] && [ "$(_acks "$t")" = "[\"$sha\"]" ] &&
    ! grep -q 'regression_risk=acknowledged' <<<"$_OUT" && grep -qx 'regression_risk=outstanding' <<<"$_OUT" &&
    ! _risk_check "$t" >/dev/null; } || {
    ok=false
    echo "  version recorded after the approval: rc=$_RC acks=$(_acks "$t") out=$_OUT"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: when the acknowledgement cannot be recorded the approval stands, exit 20, regression-ack.sh is named" ||
    _fail "approve.sh: a failed acknowledgement must leave the approval and exit 20"
}

# ── auto mode: the closing text names no acknowledgement
#    (auto-mode-no-complexity-hold D5) ─────────────────────────────────────────
_ACK_OWED='A Regression Risk for WIL-1 is not acknowledged. A person acknowledges it with: bash ~/.claude/skills/lib/regression-ack.sh WIL-1'
_ACK_RECORDED='A Regression Risk for WIL-1 is recorded. In auto mode it does not block the ticket.'
# _mode_log <tmp> <mode>... — one META|autonomy line per mode in the ticket's log.
_mode_log() {
  local t="$1" m
  shift
  for m in "$@"; do
    echo "2026-01-01T00:00:00Z|META|autonomy|info|$m" >>"$t/logs/WIL-1-pipeline.log"
  done
}
# _withheld_ticket [mode...] — a ticket whose risk cannot be shown.
_withheld_ticket() {
  local t
  t=$(_mk_ticket)
  _risk_notes "$t" $'removes the guard\e[2Khidden'
  _risk_record "$t"
  [ $# -eq 0 ] || _mode_log "$t" "$@"
  echo "$t"
}

test_approve_auto_mode_closing_text_names_no_acknowledgement() {
  local t ok=true keys_auto keys_semi
  # withheld, auto
  t=$(_withheld_ticket auto)
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && grep -qx 'regression_risk=withheld' <<<"$_OUT" && grep -qxF "$_ACK_RECORDED" <<<"$_OUT" &&
    ! grep -qF "$_ACK_OWED" <<<"$_OUT" && ! grep -q '^A Regression Risk.*regression-ack\.sh' <<<"$_OUT" &&
    [ "$(_acks "$t")" = "[]" ] && [ "$(_events "$t" gate-released)" = "0" ]; } || {
    ok=false
    echo "  withheld, auto: rc=$_RC out=$(cat -v <<<"$_OUT")"
  }
  keys_auto=$(grep -E '^[a-z_]+=' <<<"$_OUT" | grep -v '^plan_id=' | tr '\n' ' ')
  rm -rf "$t"
  # withheld, semi-auto: the text and every key as before
  t=$(_withheld_ticket semi-auto)
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && grep -qxF "$_ACK_OWED" <<<"$_OUT" && ! grep -qF "$_ACK_RECORDED" <<<"$_OUT"; } || {
    ok=false
    echo "  withheld, semi-auto: rc=$_RC"
  }
  keys_semi=$(grep -E '^[a-z_]+=' <<<"$_OUT" | grep -v '^plan_id=' | tr '\n' ' ')
  [ -n "$keys_auto" ] && [ "$keys_auto" = "$keys_semi" ] || {
    ok=false
    echo "  output keys differ by mode: auto='$keys_auto' semi-auto='$keys_semi'"
  }
  rm -rf "$t"
  # outstanding on the already-approved path, auto
  t=$(_mk_ticket)
  _mode_log "$t" auto
  _approve "$t" WIL-1
  _risk_notes "$t" "prior fix guards the null case"
  _risk_record "$t"
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && grep -qx 'already_approved=true' <<<"$_OUT" && grep -qx 'regression_risk=outstanding' <<<"$_OUT" &&
    grep -qx 'regression_risk_versions=1' <<<"$_OUT" && grep -qxF "$_ACK_RECORDED" <<<"$_OUT" &&
    ! grep -q 'regression-ack\.sh' <<<"$_OUT" && [ "$(_acks "$t")" = "[]" ]; } || {
    ok=false
    echo "  outstanding, auto: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: in auto mode the closing line says the risk is recorded and names no acknowledgement command; keys unchanged" ||
    _fail "approve.sh: auto-mode closing text"
}

test_approve_unreadable_or_stricter_mode_keeps_the_text() {
  local t ok=true label
  for label in "none" "manual" "semi-auto auto" "auto manual" "Auto" "auto bogus"; do
    if [ "$label" = "none" ]; then
      t=$(_withheld_ticket)
    else
      # shellcheck disable=SC2086
      t=$(_withheld_ticket $label)
    fi
    _approve "$t" WIL-1
    { [ "$_RC" -eq 0 ] && grep -qx 'regression_risk=withheld' <<<"$_OUT" && grep -qxF "$_ACK_OWED" <<<"$_OUT" &&
      ! grep -qF "$_ACK_RECORDED" <<<"$_OUT"; } || {
      ok=false
      echo "  mode lines '$label': rc=$_RC"
    }
    rm -rf "$t"
  done
  # The environment is not the mode.
  t=$(_withheld_ticket)
  _RC=0
  _OUT=$(AUTONOMY=auto TICKET_AUTONOMY=auto _tenv "$t" human_pty WIL-1 bash "$APPROVE_SH" WIL-1 2>&1) || _RC=$?
  { [ "$_RC" -eq 0 ] && grep -qxF "$_ACK_OWED" <<<"$_OUT"; } || {
    ok=false
    echo "  AUTONOMY=auto in the environment changed the text"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: no mode line, a stricter or unknown line, or the environment keep the acknowledgement text" ||
    _fail "approve.sh: an unreadable mode must keep today's text"
}

test_approve_auto_mode_exit_20_message() {
  local t sha ok=true
  t=$(_mk_risk_ticket)
  _mode_log "$t" auto
  sha=$(_risk_sha "$t")
  _flow_then "$t" "sed -i 's/guards the null case/is removed/' '$(_notes_file "$t")'"
  _RC=0
  _OUT=$(FLOW_SH_REAL="$t/flow-then.sh" _tenv "$t" human_pty "${sha:0:12}" bash "$APPROVE_SH" WIL-1 2>&1) || _RC=$?
  { [ "$_RC" -eq 20 ] && [ "$(_mf "$t" approved)" = "true" ] && [ "$(_acks "$t")" = "[]" ] &&
    grep -qx 'regression_risk=outstanding' <<<"$_OUT" && grep -qx 'regression_ack_event=failed' <<<"$_OUT" &&
    grep -qxF "$_ACK_RECORDED" <<<"$_OUT" &&
    grep -qF 'ticket-approve: the plan for WIL-1 is approved. Its Regression Risk is recorded and, in auto mode, does not block the ticket' <<<"$_OUT" &&
    ! grep -q 'regression-ack\.sh' <<<"${_OUT##*needs_info_cleared=}" && ! grep -q 'was not acknowledged' <<<"$_OUT"; } || {
    ok=false
    echo "  auto: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: in auto mode exit 20 keeps its code and keys and names no acknowledgement command" ||
    _fail "approve.sh: auto-mode exit-20 message"
}

test_approve_already_approved_with_outstanding_risk() {
  local t ok=true
  t=$(_mk_ticket)
  _approve "$t" WIL-1
  [ "$_RC" -eq 0 ] || ok=false
  # A risk is recorded after the approval.
  _risk_notes "$t" "prior fix guards the null case"
  _risk_record "$t"
  _approve "$t" "$(_risk_sha "$t" | cut -c1-12)"
  { [ "$_RC" -eq 0 ] && grep -qx 'already_approved=true' <<<"$_OUT" && ! grep -q 'anything else aborts' <<<"$_OUT" &&
    ! grep -q 'guards the null case' <<<"$_OUT" && grep -qx 'regression_risk=outstanding' <<<"$_OUT" &&
    grep -qx 'regression_risk_versions=1' <<<"$_OUT" &&
    grep -qF 'bash ~/.claude/skills/lib/regression-ack.sh WIL-1' <<<"$_OUT" &&
    [ "$(_acks "$t")" = "[]" ] && [ "$(_events "$t" gate-released)" = "0" ] && [ "$(_events "$t" human-approved)" = "1" ]; } || ok=false
  $ok && _pass "approve.sh: already approved with a risk recorded since: no prompt, regression_risk=outstanding, regression-ack.sh named" ||
    _fail "approve.sh: already approved + outstanding risk (rc=$_RC out=$_OUT)"
  rm -rf "$t"
}

test_approve_already_approved_needs_info_with_outstanding_risk() {
  local t ok=true mf
  t=$(_mk_ticket)
  mf=$(_mfile "$t")
  _approve "$t" WIL-1
  [ "$_RC" -eq 0 ] || ok=false
  _risk_notes "$t" "prior fix guards the null case"
  _risk_record "$t"
  jq -c '.flags = ["needs-info"]' "$mf" >"$mf.n" && mv "$mf.n" "$mf"
  # The prompt is about needs-info: it asks for the ticket id and shows no risk.
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && grep -qx 'already_approved=true' <<<"$_OUT" &&
    grep -qF 'It is already approved. This clears its needs-info flag.' <<<"$_OUT" &&
    grep -qF 'Type WIL-1 to confirm' <<<"$_OUT" && ! grep -q 'guards the null case' <<<"$_OUT" &&
    ! grep -q 'Regression risk for' <<<"$_OUT" && ! grep -q 'cannot be shown' <<<"$_OUT" &&
    grep -qx 'regression_risk=outstanding' <<<"$_OUT" && grep -qx 'needs_info_cleared=true' <<<"$_OUT" &&
    [ "$(_acks "$t")" = "[]" ] && [ "$(_events "$t" gate-released)" = "0" ]; } || ok=false
  $ok && _pass "approve.sh: already approved, needs-info set, risk open: the prompt shows no risk and nothing is acknowledged" ||
    _fail "approve.sh: already approved + needs-info + outstanding risk (rc=$_RC out=$_OUT)"
  rm -rf "$t"
}

# The prompt of a ticket with no risk, and no notes.md, is today's, to the byte.
test_approve_no_risk_prompt_is_unchanged() {
  local t id want got ok=true
  t=$(_mk_ticket)
  _approve "$t" WIL-1
  id=$(_bound_id "$t")
  want="
Approve WIL-1 — current stage: Approve.
Recording in: $(_mfile "$t") (REPOS_ROOT from the environment)
This records your approval of its plan and moves it to Ready.
Plan: simple-fix ${id:0:12} in ./WIL-1--test, 1 file(s):
  simple-fix.md (22 bytes)
Your approval is bound to this plan: a later edit to it holds the ticket until you approve again.
Read the plan and the appraisal comment first; answer open questions before you approve.
Type WIL-1 to confirm (anything else aborts): WIL-1"
  got=$(head -n 9 <<<"$_OUT")
  { [ "$_RC" -eq 0 ] && [ "$got" = "$want" ] && grep -qx 'regression_risk=none' <<<"$_OUT" &&
    grep -qx 'regression_risk_versions=0' <<<"$_OUT" && ! grep -q '^regression_ack_event=' <<<"$_OUT" &&
    ! grep -q 'regression-ack.sh' <<<"$_OUT" && [ "$(_events "$t" gate-released)" = "0" ]; } || ok=false
  rm -rf "$t"
  # A notes.md with no risk and neither table adds nothing either.
  t=$(_mk_ticket)
  _risk_notes "$t" none '## Complexity\n\n**Score:** simple\n'
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && [ "$(head -n 9 <<<"$_OUT" | sed '3d;5d')" = "$(sed '3d;5d' <<<"$want")" ] &&
    grep -qx 'regression_risk=none' <<<"$_OUT"; } || ok=false
  $ok && _pass "approve.sh: with no risk the prompt is byte-identical to before and asks for the ticket id" ||
    _fail "approve.sh: the no-risk prompt changed (rc=$_RC got=$(cat -A <<<"$got"))"
  rm -rf "$t"
}

_BLAST_MD='## Blast Radius\n\n| Target | Risk | d=1 (WILL BREAK) | d=2 (LIKELY AFFECTED) | Affected Flows | Edit |\n|---|---|---|---|---|---|\n| `can()` | LOW | 2 callers | 4 indirect | Login | modifying |\n'
_VPLAN_MD='## Verification Plan\n\n### Per-Criterion Verification\n\n| # | Criterion | Check | Verifiable |\n|---|---|---|---|\n| 1 | Admin sees the list | open /admin | ✓ |\n| 2 | Export keeps order | compare files | ✗ |\n'

test_approve_shows_tables_and_omits_missing_sections() {
  local t sha ok=true l_b l_v l_p l_r
  # Both tables and a risk: blast radius, Verification Plan, plan, risk.
  t=$(_mk_ticket)
  _risk_notes "$t" "prior fix guards the null case" "${_BLAST_MD}\n${_VPLAN_MD}"
  _risk_record "$t"
  sha=$(_risk_sha "$t")
  _approve "$t" "${sha:0:12}"
  l_b=$(_line_no "Blast radius (notes.md), 1 target(s):")
  l_v=$(_line_no "Verification Plan (notes.md), 2 row(s):")
  l_p=$(_line_no "Plan: simple-fix")
  l_r=$(_line_no "Regression risk for WIL-1")
  { [ "$_RC" -eq 0 ] && [ -n "$l_b" ] && [ -n "$l_v" ] && [ -n "$l_p" ] && [ -n "$l_r" ] &&
    [ "$l_b" -lt "$l_v" ] && [ "$l_v" -lt "$l_p" ] && [ "$l_p" -lt "$l_r" ] &&
    grep -qxF '  can(): risk LOW, d=1 2, d=2 4 indirect' <<<"$_OUT" &&
    grep -qxF '  1. Admin sees the list (verifiable: yes)' <<<"$_OUT" &&
    grep -qxF '  2. Export keeps order (verifiable: no)' <<<"$_OUT" &&
    grep -qx 'regression_risk=acknowledged' <<<"$_OUT"; } || {
    ok=false
    echo "  both tables: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  # No Blast Radius section: that part is left out, the rest stays.
  t=$(_mk_ticket)
  _risk_notes "$t" none "${_VPLAN_MD}"
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && ! grep -q 'Blast radius' <<<"$_OUT" && grep -qF 'Verification Plan (notes.md), 2 row(s):' <<<"$_OUT" &&
    [ "$(_mf "$t" approved)" = "true" ]; } || {
    ok=false
    echo "  no blast radius: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  # No Verification Plan section.
  t=$(_mk_ticket)
  _risk_notes "$t" none "${_BLAST_MD}"
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && grep -qF 'Blast radius (notes.md), 1 target(s):' <<<"$_OUT" && ! grep -q 'Verification Plan' <<<"$_OUT" &&
    [ "$(_mf "$t" approved)" = "true" ]; } || {
    ok=false
    echo "  no verification plan: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  # No notes.md at all (and no risk on record): neither part, approval proceeds.
  t=$(_mk_ticket)
  _approve "$t" WIL-1
  { [ "$_RC" -eq 0 ] && ! grep -q 'Blast radius' <<<"$_OUT" && ! grep -q 'Verification Plan' <<<"$_OUT" &&
    [ "$(_mf "$t" approved)" = "true" ]; } || {
    ok=false
    echo "  no notes.md: rc=$_RC out=$_OUT"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: shows blast radius, Verification Plan, plan, then the risk; a missing section or notes.md is left out and the approval proceeds" ||
    _fail "approve.sh: table display or missing-section handling wrong"
}

# One table with 13 rows: one holds an escape sequence, one a direction
# override, one is 300 characters long.
test_approve_table_rows_non_plain_long_and_thirteenth() {
  local t i rows="" long prompt
  long=$(printf 'x%.0s' {1..300})
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13; do
    case "$i" in
    3) rows="${rows}| \`evil\\\\e[2Jname\` | LOW | 1 callers | 0 | none | modifying |\n" ;;
    4) rows="${rows}| \`bidi\\\\xe2\\\\x80\\\\xaetxet\` | LOW | 1 callers | 0 | none | modifying |\n" ;;
    5) rows="${rows}| \`long\` | LOW | 1 callers | ${long} | none | modifying |\n" ;;
    *) rows="${rows}| \`target${i}\` | LOW | 1 callers | 0 | none | modifying |\n" ;;
    esac
  done
  t=$(_mk_ticket)
  printf '%b' "# Notes\n\n## Blast Radius\n\n| Target | Risk | d=1 (WILL BREAK) | d=2 (LIKELY AFFECTED) | Affected Flows | Edit |\n|---|---|---|---|---|---|\n$(printf '%b' "$rows")\n## Session Log\n" >"$(_notes_file "$t")"
  _approve "$t" WIL-1
  prompt="${_OUT%%Type WIL-1 to confirm*}"
  if [ "$_RC" -eq 0 ] && [ "$(grep -cxF '  (row not shown: not plain text)' <<<"$prompt")" = "2" ] &&
    [[ "$prompt" != *$'\e'* ]] && [[ "$prompt" != *$'\xe2\x80\xae'* ]] && ! grep -q 'evil\|bidi' <<<"$prompt"; then
    _pass "approve.sh: a table row with a control or direction character is replaced by a fixed line"
  else
    _fail "approve.sh: a non-plain table row reached the terminal (rc=$_RC out=$(cat -v <<<"$_OUT"))"
  fi
  local cut
  cut=$(grep -F '  long: risk LOW' <<<"$prompt" || true)
  if [ "${#cut}" -eq 160 ] && [[ "$cut" == *"xxx..." ]] && ! grep -q "$long" <<<"$prompt"; then
    _pass "approve.sh: a table row longer than 160 characters is cut at 160"
  else
    _fail "approve.sh: a long table row was not cut at 160 (length ${#cut})"
  fi
  if grep -qxF 'Blast radius (notes.md), 13 target(s):' <<<"$prompt" && grep -qxF '  +1 more in notes.md' <<<"$prompt" &&
    grep -qF '  target12: risk LOW' <<<"$prompt" && ! grep -q 'target13' <<<"$prompt"; then
    _pass "approve.sh: a table of 13 rows shows 12 and '+1 more in notes.md'"
  else
    _fail "approve.sh: the 13th row should be counted, not shown (out=$_OUT)"
  fi
  rm -rf "$t"
}

# The person-only checks hold with a risk on screen: an agent or fleetd-worker
# variable refuses before anything is read, and nothing is acknowledged.
test_approve_with_risk_refused_in_agent_or_worker_session() {
  local var t sha rc before ok=true
  for var in CLAUDE_CODE_SESSION_ID FLEET_WORKER_PID FLEET_GENERATION; do
    t=$(_mk_risk_ticket)
    sha=$(_risk_sha "$t")
    before=$(cat "$(_mfile "$t")")
    rc=0
    _tenv "$t" human_pty "${sha:0:12}" env "$var=1" bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
    { [ "$rc" -eq 4 ] && _nothing_recorded "$t" "$before" && ! grep -q 'guards the null case' "$t/out"; } || {
      ok=false
      echo "  $var: rc=$rc out=$(cat "$t/out")"
    }
    rm -rf "$t"
  done
  # No terminal: the risk id on stdin does not count.
  t=$(_mk_risk_ticket)
  sha=$(_risk_sha "$t")
  before=$(cat "$(_mfile "$t")")
  rc=0
  printf '%s\n' "${sha:0:12}" | _tenv "$t" human_env setsid -w bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
  { [ "$rc" -eq 4 ] && _nothing_recorded "$t" "$before"; } || {
    ok=false
    echo "  no terminal: rc=$rc out=$(cat "$t/out")"
  }
  rm -rf "$t"
  $ok && _pass "approve.sh: with a risk recorded, an agent or fleetd-worker session and a missing terminal are refused (exit 4); nothing acknowledged" ||
    _fail "approve.sh: a risk acknowledgement was reachable without a person"
}

# ── operator text names the terminal command ────────────────────────────────
# /ticket-approve and /ticket-reject only print a command, so a message that
# tells a person to "run /ticket-approve <ID>" sends them on a detour. The
# places an operator is told how to approve must name approve.sh itself.
# Each entry: file (repo-relative) | text that must be present.
test_operator_text_names_terminal_command() {
  local repo="$PLUGIN_DIR/.." ok=true entry file want
  local cmd='bash ~/.claude/skills/ticket-approve/approve.sh'
  for entry in \
    "ticket-auto-pipeline/lib/gate-check.sh|$cmd \$TICKET_ID" \
    "ticket-auto-pipeline/lib/manifest-backfill.sh|$cmd <ID>" \
    "ticket-auto-pipeline/skills/ticket-flow/flow.sh|$cmd <ID>" \
    "ticket-auto-pipeline/install.sh|$cmd <ID>" \
    "ticket-auto-pipeline/skills/ticket-auto/SKILL.md|$cmd {TICKET_ID}" \
    "ticket-auto-pipeline/skills/ticket-appraise-exec/SKILL.md|$cmd {TICKET-ID}" \
    "ticket-auto-pipeline/skills/ticket-gate-reconcile/SKILL.md|$cmd {TICKET-ID}" \
    "ticket-auto-pipeline/README.md|$cmd <id>" \
    "fleet-controller/lib/fleet-notify.sh|$cmd %s" \
    "fleet-controller/README.md|$cmd <ID>" \
    "fleet-controller/features.json|$cmd <ID>" \
    "README.md|$cmd "; do
    file="${entry%%|*}" want="${entry#*|}"
    grep -qF -- "$want" "$repo/$file" 2>/dev/null || {
      echo "    $file does not name: $want"
      ok=false
    }
  done
  # None of them tells a person to run the slash command with a ticket id
  # (the two skills' own Usage blocks and ticket-verify, owned elsewhere,
  # are not operator instructions and are not scanned).
  local hits
  hits=$(cd "$repo" && grep -nE '(run|Run|with|requires|until|via) `?/ticket-(approve|reject)( |`|\.|$)' \
    ticket-auto-pipeline/lib/gate-check.sh ticket-auto-pipeline/lib/manifest-backfill.sh \
    ticket-auto-pipeline/skills/ticket-flow/flow.sh ticket-auto-pipeline/install.sh \
    ticket-auto-pipeline/skills/ticket-auto/SKILL.md ticket-auto-pipeline/skills/ticket-implement/SKILL.md \
    ticket-auto-pipeline/skills/ticket-appraise-exec/SKILL.md \
    ticket-auto-pipeline/skills/ticket-gate-reconcile/SKILL.md ticket-auto-pipeline/README.md \
    fleet-controller/lib/fleet-notify.sh fleet-controller/README.md fleet-controller/features.json \
    fleet-controller/CLAUDE.md README.md 2>/dev/null) || true
  [ -z "$hits" ] || {
    echo "    still tells a person to run the slash command:"
    echo "$hits" | sed 's/^/      /' | cut -c1-200
    ok=false
  }
  $ok && _pass "operator text names approve.sh as the command to run, not /ticket-approve" ||
    _fail "operator text still points at /ticket-approve"
}

# Approval is a local manifest fact (tracker-approval-by-script). No user-facing
# doc may tell a reader to approve by adding, or to wait for, the `approved`
# label. CHANGELOG history and openspec archives are deliberately out of scope.
# Moved here from test-diagram-drift.sh, which was deleted with the diagrams
# (plugin-repo-split task 2.26).
test_docs_do_not_teach_approval_by_label() {
  local repo="$PLUGIN_DIR/.." hits
  # shellcheck disable=SC2046 # the find output is a list of paths
  hits=$(cd "$repo" && grep -n -i -E \
    '(add|adds|attach|attaches|receives?) (the )?`?approved`? label|human `?approved`? label|approved label (is still|was removed)' \
    README.md CLAUDE.md ./*/README.md ./*/CLAUDE.md docs/*.html \
    ticket-auto-pipeline/pipeline-log-format.md \
    $(find ticket-auto-pipeline/docs -name '*.md' -not -name 'label-audit.md') 2>/dev/null || true)
  if [ -z "$hits" ]; then
    _pass "docs do not teach approval by label"
  else
    _fail "approval-by-label wording found in a user-facing doc"
    echo "$hits" | sed 's/^/      /' | cut -c1-200
  fi
}

# The answer a person types is compared after the blanks around it are
# dropped (lib/human-terminal.sh, human_terminal_confirm): a space before the
# id, a space or tab after it, is still that id, and records one approval.
test_approve_accepts_blanks_around_the_typed_id() {
  local t rc ok=true answer
  for answer in " WIL-1" "WIL-1 " "  WIL-1  " "WIL-1"$'\t'; do
    t=$(_mk_ticket)
    rc=0
    _tenv "$t" human_pty "$answer" bash "$APPROVE_SH" WIL-1 >"$t/out" 2>&1 || rc=$?
    { [ "$rc" -eq 0 ] && [ "$(_mf "$t" approval_provenance)" = "human" ] &&
      [ "$(_mf "$t" approved)" = "true" ] && [ "$(_events "$t" human-approved)" = "1" ]; } || {
      ok=false
      echo "  answer='$answer': rc=$rc out=$(cat "$t/out")"
    }
    rm -rf "$t"
  done
  $ok && _pass "approve.sh: blanks before or after the typed id still approve, once" ||
    _fail "approve.sh: the id with blanks around it must approve"
}

# ── run ───────────────────────────────────────────────────────────────────────

test_approve_planned_ticket
test_approve_adhoc_ticket
test_reject_clears_approval
test_approve_refused_without_manifest
test_approve_refused_on_repos_root_mismatch
test_approve_prompt_names_target_manifest
test_approve_refused_on_non_plain_repos_root
test_reject_refused_without_manifest
test_reject_refused_on_repos_root_mismatch
test_reject_refused_on_non_plain_repos_root
test_reject_prompt_names_target_manifest
test_approve_clears_needs_info_flag
test_approve_noop_when_needs_info_absent
test_approve_usage_error_on_missing_arg
test_approve_refused_in_agent_or_worker_session
test_approve_refused_without_terminal
test_approve_refused_on_wrong_typed_id
test_approve_typed_id_blanks
test_approve_shows_ticket_and_stage_before_asking
test_approve_after_resync_refused_in_agent_or_worker_session
test_approve_after_resync_refused_without_terminal
test_approve_after_resync_person_approves_once
test_no_bypass_flag_or_variable
test_reject_refusals
test_flow_direct_human_triggers_refused_for_agents
test_flow_policy_approval_unaffected
test_flow_invalid_provenance_is_usage_error
test_writer_refuses_human_provenance_for_agents
test_approve_records_plan_binding
test_approve_records_who_and_when
test_approve_refused_without_plan
test_approve_refused_for_non_plain_plan_file_name
test_approve_refused_for_symlinked_plan
test_approve_reapprove_rebinds_changed_plan
test_reject_clears_plan_binding
test_binding_writer_refuses_agents_and_unapproved
test_approve_acknowledges_the_risk_shown
test_approve_risk_event_order
test_ack_script_after_combined_approval_writes_nothing
test_approve_risk_wrong_answer_records_nothing
test_approve_plan_or_risk_changed_on_screen
test_approve_version_recorded_on_screen_not_acknowledged
test_approve_withheld_version_is_plan_only
test_approve_risk_recorded_but_notes_unreadable
test_approve_ack_write_fails_exit_20
test_approve_already_approved_with_outstanding_risk
test_approve_already_approved_needs_info_with_outstanding_risk
test_approve_auto_mode_closing_text_names_no_acknowledgement
test_approve_unreadable_or_stricter_mode_keeps_the_text
test_approve_auto_mode_exit_20_message
test_approve_no_risk_prompt_is_unchanged
test_approve_shows_tables_and_omits_missing_sections
test_approve_table_rows_non_plain_long_and_thirteenth
test_approve_with_risk_refused_in_agent_or_worker_session
test_operator_text_names_terminal_command
test_docs_do_not_teach_approval_by_label
test_approve_accepts_blanks_around_the_typed_id

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
