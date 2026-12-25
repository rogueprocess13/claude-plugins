#!/usr/bin/env bash
# test-manifest-read.sh — unit tests for lib/manifest-read.sh
# Usage: bash test-manifest-read.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$LIB_DIR/manifest-read.sh"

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

TMP_ROOT=$(mktemp -d)
export REPOS_ROOT="$TMP_ROOT"
trap 'rm -rf "$TMP_ROOT"' EXIT

_reset() {
  rm -rf "$REPOS_ROOT/.ticket-auto"
  mkdir -p "$REPOS_ROOT/.ticket-auto/initiatives/_index"
  mkdir -p "$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner"
  mkdir -p "$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/epic"
  echo "INIT-1" >"$REPOS_ROOT/.ticket-auto/initiatives/_index/TEST-1.initiative"
}
_reset

# ── get_ticket_manifest_field ────────────────────────────────────────────

echo '{"type":"bug","initiative":"INIT-1","blocked_by":["TEST-0"],"dispatch":false}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"

actual=$(get_ticket_manifest_field TEST-1 type)
[ "$actual" = "bug" ] && _pass "get_ticket_manifest_field: scalar string field" ||
  _fail "get_ticket_manifest_field: scalar string field (got '$actual')"

actual=$(get_ticket_manifest_field TEST-1 dispatch)
[ "$actual" = "false" ] && _pass "get_ticket_manifest_field: explicit false is not coerced to empty" ||
  _fail "get_ticket_manifest_field: explicit false should print 'false' (got '$actual')"

actual=$(get_ticket_manifest_field TEST-1 blocked_by)
[ "$actual" = '["TEST-0"]' ] && _pass "get_ticket_manifest_field: array field round-trips as compact JSON" ||
  _fail "get_ticket_manifest_field: array field (got '$actual')"

rc=0
actual=$(get_ticket_manifest_field TEST-1 outcome_label) || rc=$?
[ "$rc" = "0" ] && [ -z "$actual" ] && _pass "get_ticket_manifest_field: absent field is exit 0 with empty output" ||
  _fail "get_ticket_manifest_field: absent field should be exit 0/empty (rc=$rc, got '$actual')"

# ── missing manifest / malformed JSON — non-silent per spec ──────────────

rc=0
get_ticket_manifest_field NOPE-1 type >/dev/null 2>&1 || rc=$?
[ "$rc" = "1" ] && _pass "get_ticket_manifest_field: missing manifest is exit 1" ||
  _fail "get_ticket_manifest_field: missing manifest should be exit 1 (got $rc)"

echo 'not json' >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
rc=0
get_ticket_manifest_field TEST-1 type >/dev/null 2>&1 || rc=$?
[ "$rc" = "2" ] && _pass "get_ticket_manifest_field: malformed JSON is exit 2" ||
  _fail "get_ticket_manifest_field: malformed JSON should be exit 2 (got $rc)"
_reset

# ── get_epic_manifest_field ───────────────────────────────────────────────

echo '{"branch":"epic/init-1","uat_policy":"epic","merge_policy":"manual","children":["TEST-1"]}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/epic/manifest.json"

actual=$(get_epic_manifest_field INIT-1 branch)
[ "$actual" = "epic/init-1" ] && _pass "get_epic_manifest_field: scalar field" ||
  _fail "get_epic_manifest_field: scalar field (got '$actual')"

actual=$(get_epic_manifest_field INIT-1 children)
[ "$actual" = '["TEST-1"]' ] && _pass "get_epic_manifest_field: array field" ||
  _fail "get_epic_manifest_field: array field (got '$actual')"

rc=0
get_epic_manifest_field NOPE-EPIC branch >/dev/null 2>&1 || rc=$?
[ "$rc" = "1" ] && _pass "get_epic_manifest_field: missing manifest is exit 1" ||
  _fail "get_epic_manifest_field: missing manifest should be exit 1 (got $rc)"

# ── existence helpers ──────────────────────────────────────────────────────

echo '{"type":"bug"}' >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"

ticket_manifest_exists TEST-1 && _pass "ticket_manifest_exists: true when present" ||
  _fail "ticket_manifest_exists: should be true when present"

rc=0
ticket_manifest_exists NOPE-1 || rc=$?
[ "$rc" != "0" ] && _pass "ticket_manifest_exists: false when absent" ||
  _fail "ticket_manifest_exists: should be false when absent"

epic_manifest_exists INIT-1 && _pass "epic_manifest_exists: true when present" ||
  _fail "epic_manifest_exists: should be true when present"

# ── ticket_is_ready ──────────────────────────────────────────────────────────

_reset
echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"

rc=0
ticket_is_ready TEST-1 || rc=$?
[ "$rc" = "1" ] && _pass "ticket_is_ready: absent ready field reads not ready" ||
  _fail "ticket_is_ready: absent ready field should read not ready (got $rc)"

echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"ready":{"status":"ready","missing":[],"advisory":[],"waived":{}}}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
ticket_is_ready TEST-1 && _pass "ticket_is_ready: ready status reads ready" ||
  _fail "ticket_is_ready: ready status should read ready"

echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"ready":{"status":"not-ready","missing":["AC_VAGUE"],"advisory":[],"waived":{}}}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
rc=0
ticket_is_ready TEST-1 || rc=$?
[ "$rc" = "1" ] && _pass "ticket_is_ready: not-ready status reads not ready" ||
  _fail "ticket_is_ready: not-ready status should read not ready (got $rc)"

rc=0
ticket_is_ready NOPE-1 >/dev/null 2>&1 || rc=$?
[ "$rc" = "2" ] && _pass "ticket_is_ready: missing manifest is distinct code" ||
  _fail "ticket_is_ready: missing manifest should be a distinct code from not-ready (got $rc)"

# ── ticket_is_planned ────────────────────────────────────────────────────────

_reset
echo '{"type":null,"initiative":null,"blocked_by":[],"dispatch":false}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
rc=0
ticket_is_planned TEST-1 || rc=$?
[ "$rc" = "1" ] && _pass "ticket_is_planned: _adhoc-shaped (null initiative) manifest is not planned" ||
  _fail "ticket_is_planned: null initiative should not be planned (got $rc)"

echo '{"type":"bug","initiative":"_adhoc","blocked_by":[],"dispatch":false}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
rc=0
ticket_is_planned TEST-1 || rc=$?
[ "$rc" = "1" ] && _pass "ticket_is_planned: literal _adhoc initiative is not planned" ||
  _fail "ticket_is_planned: literal _adhoc initiative should not be planned (got $rc)"

echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
ticket_is_planned TEST-1 && _pass "ticket_is_planned: real initiative is planned" ||
  _fail "ticket_is_planned: real initiative should be planned"

# ── ticket_dispatch_blocked_by_flags ─────────────────────────────────────────

_reset
echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"flags":["needs-info"],"ready":{"status":"ready","missing":[],"advisory":[],"waived":{}}}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
ticket_dispatch_blocked_by_flags TEST-1 &&
  _pass "ticket_dispatch_blocked_by_flags: detected even with a stale-ready cached readiness" ||
  _fail "ticket_dispatch_blocked_by_flags: should detect needs-info regardless of cached readiness"

echo '{"type":"bug","initiative":"INIT-1","blocked_by":[],"dispatch":false,"flags":[]}' \
  >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-1/tickets/TEST-1/planner/manifest.json"
rc=0
ticket_dispatch_blocked_by_flags TEST-1 || rc=$?
[ "$rc" = "1" ] && _pass "ticket_dispatch_blocked_by_flags: absent from empty flags" ||
  _fail "ticket_dispatch_blocked_by_flags: should be absent from empty flags (got $rc)"

_reset

# ── REPOS_ROOT unset ────────────────────────────────────────────────────────

saved_root="$REPOS_ROOT"
unset REPOS_ROOT
rc=0
get_ticket_manifest_field TEST-1 type >/dev/null 2>&1 || rc=$?
[ "$rc" = "3" ] && _pass "get_ticket_manifest_field: REPOS_ROOT unset is exit 3" ||
  _fail "get_ticket_manifest_field: REPOS_ROOT unset should be exit 3 (got $rc)"
export REPOS_ROOT="$saved_root"

# ── invalid ID / path traversal rejected ───────────────────────────────────

rc=0
get_ticket_manifest_field "../../etc" type >/dev/null 2>&1 || rc=$?
[ "$rc" = "3" ] && _pass "get_ticket_manifest_field: traversal in ticket ID rejected" ||
  _fail "get_ticket_manifest_field: traversal in ticket ID should be rejected (got $rc)"

# ── ticket_pipeline_merge_state / ticket_pipeline_terminal_done (#412) ─────
# A completed run is only terminal for a dependent once its PR (if any) is
# merged. Each case: seed a pipeline log (+ optional runs.jsonl), then assert
# the state word and the terminal_done exit code together.

MS_WS="$TMP_ROOT/ms-ws"
_ms_reset() {
  rm -rf "$MS_WS"
  mkdir -p "$MS_WS"
}
# _ms_log <tid> <line>... — append pipeline-log lines verbatim
_ms_log() {
  local tid="$1"
  shift
  local l
  for l in "$@"; do echo "$l" >>"$MS_WS/${tid}-pipeline.log"; done
}
_ms_runs() { echo "$1" >>"$MS_WS/runs.jsonl"; }
_MS_PR='2026-01-01T00:00:01Z|META|pr-created|info|{"pr":42,"url":"https://github.com/acme/repo/pull/42","repo":"acme/repo"}'
_MS_DONE='2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6'
_MS_CTX='2026-01-01T00:00:00Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/x;uat-policy=per-ticket;merge-policy='
_MS_SKIP='2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|skipped: pipeline autonomy=manual requires human merge'

# _ms_expect <name> <tid> <want_state> <want_rc>
_ms_expect() {
  local name="$1" tid="$2" want_state="$3" want_rc="$4" got rc=0 trc=0
  got=$(ticket_pipeline_merge_state "$tid" "$MS_WS") || rc=$?
  ticket_pipeline_terminal_done "$tid" "$MS_WS" || trc=$?
  if [ "$got" = "$want_state" ] && [ "$rc" = "$want_rc" ] && [ "$trc" = "$want_rc" ]; then
    _pass "merge-aware terminal: $name"
  else
    _fail "merge-aware terminal: $name (state='$got' rc=$rc terminal_done_rc=$trc; want '$want_state' rc=$want_rc)"
  fi
}

_ms_reset
_ms_log T-1 "$_MS_CTX" "$_MS_PR" "$_MS_SKIP" "$_MS_DONE"
_ms_runs '{"kind":"run","tid":"T-1","pr":{"pr":42,"url":null,"repo":"acme/repo"}}'
_ms_runs '{"kind":"merge","tid":"T-1","pr":42,"repo":"acme/repo","state":"open","base":"develop"}'
_ms_expect "completed + PR still open -> blocked" T-1 open 1

_ms_runs '{"kind":"merge","tid":"T-1","pr":42,"repo":"acme/repo","state":"merged","base":"develop"}'
_ms_expect "completed + merge-poll recorded merged (human merged later) -> released" T-1 merged 0

_ms_reset
_ms_log T-2 "$_MS_CTX" "$_MS_PR" "$_MS_SKIP" "$_MS_DONE"
_ms_runs '{"kind":"merge","tid":"T-2","pr":42,"repo":"acme/repo","state":"closed","base":"develop"}'
_ms_expect "completed + PR closed unmerged -> blocked" T-2 closed 1

_ms_reset
_ms_log T-3 "$_MS_CTX" "$_MS_DONE"
_ms_expect "completed + no PR at all (no-code ticket) -> released" T-3 no-pr 0

_ms_reset
_ms_log T-4 "$_MS_CTX" "$_MS_PR" "$_MS_SKIP" "$_MS_DONE"
_ms_expect "completed + PR, no runs.jsonl at all -> unknown, blocked" T-4 unknown 1
_ms_runs 'this is not json'
_ms_runs '{"kind":"merge","tid":"T-4","pr":42,"repo":"acme/repo","state":"stale"}'
_ms_runs '{"kind":"merge","tid":"T-4","pr":42,"repo":null,"state":"unknown-repo"}'
_ms_runs '{"kind":"merge","tid":"T-4","pr":42,"repo":"acme/repo","state":"unknown"}'
_ms_expect "completed + PR, only stale/unknown evidence + a malformed line -> unknown, blocked" T-4 unknown 1
_ms_runs '{"kind":"merge","tid":"OTHER-1","pr":42,"repo":"acme/repo","state":"merged"}'
_ms_runs '{"kind":"merge","tid":"T-4","pr":7,"repo":"acme/repo","state":"merged"}'
_ms_expect "a merged event for another tid or another PR number is not evidence" T-4 unknown 1

_ms_reset
_ms_log T-5 "$_MS_CTX" "$_MS_PR" \
  '2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|merged' "$_MS_DONE"
_ms_expect "completed + pipeline merged the PR itself, no poll yet -> released" T-5 merged 0
_ms_runs '{"kind":"merge","tid":"T-5","pr":42,"repo":"acme/repo","state":"open"}'
_ms_expect "a gh 'open' observation outranks the log's own merge claim" T-5 open 1

_ms_reset
_ms_log T-6 "$_MS_CTX" "$_MS_PR" "$_MS_SKIP" "$_MS_DONE" \
  '2026-01-01T00:01:00Z|META|manual-merge|info|PR#42 merged, human-initiated'
_ms_expect "a human META|manual-merge annotation after the PR counts as merged" T-6 merged 0

_ms_reset
_ms_log T-7 "$_MS_CTX" '2026-01-01T00:00:04Z|PR-REVIEW|checkout-pr|done|42' "$_MS_SKIP" "$_MS_DONE"
_ms_expect "a checkout-pr-only reference is still a PR (no evidence -> blocked)" T-7 unknown 1
_ms_runs '{"kind":"merge","tid":"T-7","pr":42,"repo":"acme/repo","state":"merged"}'
_ms_expect "checkout-pr reference + merged event (no base recorded) -> released" T-7 merged 0

# Epic child: the PR's base is the epic branch. Merged into it releases;
# merged anywhere else does not.
_MS_EPIC_CTX='2026-01-01T00:00:00Z|META|branch-context|info|base=epic/foo;integration=epic/foo;source=epic-directive;ticket=feat/y;uat-policy=epic;merge-policy=manual'
_ms_reset
_ms_log T-8 "$_MS_EPIC_CTX" "$_MS_PR" \
  '2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|skipped: epic Branch Directive Merge Policy: manual requires human merge' "$_MS_DONE"
_ms_runs '{"kind":"merge","tid":"T-8","pr":42,"repo":"acme/repo","state":"open","base":"epic/foo"}'
_ms_expect "epic child, PR into the epic branch still open -> blocked" T-8 open 1
_ms_runs '{"kind":"merge","tid":"T-8","pr":42,"repo":"acme/repo","state":"merged","base":"epic/foo"}'
_ms_expect "epic child, PR merged into the epic branch -> released" T-8 merged 0
_ms_reset
_ms_log T-9 "$_MS_EPIC_CTX" "$_MS_PR" "$_MS_DONE"
_ms_runs '{"kind":"merge","tid":"T-9","pr":42,"repo":"acme/repo","state":"merged","base":"develop"}'
_ms_expect "epic child, PR merged into a different branch -> blocked" T-9 merged-other-base 1

_ms_reset
_ms_log T-10 "$_MS_CTX" "$_MS_PR" '2026-01-01T00:00:09Z|META|outcome|info|held: gate'
_ms_runs '{"kind":"merge","tid":"T-10","pr":42,"repo":"acme/repo","state":"merged"}'
_ms_expect "a non-completed outcome stays blocked even with a merged PR" T-10 not-complete 1
_ms_expect "no pipeline log at all -> blocked" T-NOLOG not-complete 1

# ── resolve_ticket_epic (GitHub #524) ────────────────────────────────────
_rte_reset() {
  rm -rf "$REPOS_ROOT/.ticket-auto"
  local base="$REPOS_ROOT/.ticket-auto/initiatives"
  mkdir -p "$base/_index" "$base/INIT-9/tickets/KID-1/planner" "$base/EPIC-9/epic"
  echo "INIT-9" >"$base/_index/KID-1.initiative"
  echo '{"type":"feature","initiative":"INIT-9","blocked_by":[],"dispatch":false}' \
    >"$base/INIT-9/tickets/KID-1/planner/manifest.json"
  echo '{"branch":"epic/nine","uat_policy":"per-ticket","merge_policy":"manual","children":["KID-1"]}' \
    >"$base/EPIC-9/epic/manifest.json"
}
_rte_reset

actual=$(resolve_ticket_epic KID-1 "EPIC-9")
[ "$actual" = "EPIC-9" ] && _pass "resolve_ticket_epic: candidate with an epic manifest wins" ||
  _fail "resolve_ticket_epic: candidate (got '$actual')"

actual=$(resolve_ticket_epic KID-1 "0b49b633-0000-4000-8000-000000000001")
[ "$actual" = "EPIC-9" ] && _pass "resolve_ticket_epic: unknown UUID candidate falls through to children[] scan" ||
  _fail "resolve_ticket_epic: children scan (got '$actual')"

actual=$(resolve_ticket_epic KID-1)
[ "$actual" = "EPIC-9" ] && _pass "resolve_ticket_epic: INIT-<n> child with no candidate maps to its epic" ||
  _fail "resolve_ticket_epic: no-candidate scan (got '$actual')"

# Operator workaround symlinks must not shadow the real epic directory.
ln -s EPIC-9 "$REPOS_ROOT/.ticket-auto/initiatives/0b49b633-0000-4000-8000-000000000001"
ln -s ../EPIC-9/epic "$REPOS_ROOT/.ticket-auto/initiatives/INIT-9/epic"
actual=$(resolve_ticket_epic KID-1)
[ "$actual" = "EPIC-9" ] && _pass "resolve_ticket_epic: workaround symlinks do not shadow the real epic id" ||
  _fail "resolve_ticket_epic: symlink shadowing (got '$actual')"
_rte_reset

rc=0
actual=$(resolve_ticket_epic NOBODY-1) || rc=$?
[ "$rc" = "1" ] && [ -z "$actual" ] && _pass "resolve_ticket_epic: ticket in no epic is exit 1, empty" ||
  _fail "resolve_ticket_epic: no epic (rc=$rc, got '$actual')"

# Legacy/test layout where the initiative IS the epic keeps working.
mkdir -p "$REPOS_ROOT/.ticket-auto/initiatives/INIT-9/epic"
echo '{"branch":"epic/legacy","children":[]}' >"$REPOS_ROOT/.ticket-auto/initiatives/INIT-9/epic/manifest.json"
actual=$(resolve_ticket_epic KID-1 "")
[ "$actual" = "INIT-9" ] && _pass "resolve_ticket_epic: initiative that is itself an epic still resolves" ||
  _fail "resolve_ticket_epic: legacy initiative-as-epic (got '$actual')"
_reset

# ── A multi-repo ticket needs every repository's PR merged (GitHub #1075) ──
_mp_pr() { echo "2026-01-01T00:00:0$1Z|META|pr-created|info|{\"pr\":$3,\"url\":\"https://github.com/o/$2/pull/$3\",\"repo\":\"o/$2\"${4:-}}"; }
_mp_ev() { _ms_runs "{\"kind\":\"merge\",\"tid\":\"$1\",\"pr\":$3,\"repo\":\"o/$2\",\"state\":\"$4\",\"base\":\"${5:-develop}\"}"; }
for _mp_order in "a 11 b 22" "b 22 a 11"; do
  read -r _r1 _n1 _r2 _n2 <<<"$_mp_order"
  _ms_reset
  _ms_log M-1 "$_MS_CTX" "$(_mp_pr 1 "$_r1" "$_n1")" "$(_mp_pr 2 "$_r2" "$_n2")" "$_MS_DONE"
  _mp_ev M-1 b 22 merged
  _ms_expect "two repos ($_mp_order), one never read -> unknown" M-1 unknown 1
  _mp_ev M-1 a 11 open
  _ms_expect "two repos ($_mp_order), one merged and one open -> blocked" M-1 open 1
  _mp_ev M-1 a 11 merged
  _ms_expect "two repos ($_mp_order), both merged -> released" M-1 merged 0
done
_ms_reset
_ms_log M-2 "$_MS_CTX" "$(_mp_pr 1 a 7)" "$(_mp_pr 2 b 7)" "$_MS_DONE"
_mp_ev M-2 b 7 merged
_ms_expect "the same number in two repos is not mixed up" M-2 unknown 1
_mp_ev M-2 a 7 closed
_ms_expect "one of two closed unmerged -> blocked" M-2 closed 1
_ms_reset
_ms_log M-3 "$_MS_CTX" "$(_mp_pr 1 a 11)" "$(_mp_pr 2 b 22)" "$(_mp_pr 3 a 12)" "$_MS_DONE"
_mp_ev M-3 a 11 closed
_mp_ev M-3 a 12 merged
_mp_ev M-3 b 22 merged
_ms_expect "a newer PR in the same repo replaces the older one" M-3 merged 0
_ms_reset
_ms_log M-4 "$_MS_CTX" "$(_mp_pr 1 a 11)" "$(_mp_pr 2 b 22)" "$_MS_DONE"
_mp_ev M-4 a 11 merged
_mp_ev M-4 b 22 merged other
_ms_expect "one of two merged into another branch -> blocked" M-4 merged-other-base 1
# The log's own merge record counts for the PR it was made for.
_ms_reset
_ms_log M-5 "$_MS_CTX" "$(_mp_pr 1 a 11)" "$(_mp_pr 2 b 22)" '2026-01-01T00:00:04Z|PR-REVIEW|checkout-pr|done|11' \
  '2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|merged' "$_MS_DONE"
_ms_expect "the pipeline merged one of two, no poll yet -> blocked" M-5 unknown 1
_mp_ev M-5 b 22 merged
_ms_expect "the log's merge of one and GitHub's merge of the other -> released" M-5 merged 0
# A person leaves out a PR recorded by mistake; other PRs still count.
_ms_reset
_ms_log M-6 "$_MS_CTX" "$(_mp_pr 1 a 11)" "$(_mp_pr 2 b 22)" "$_MS_DONE"
_mp_ev M-6 a 11 merged
_mp_ev M-6 b 22 open
_ms_log M-6 '2026-01-02T00:00:00Z|META|manual-merge|info|not-needed o/b#2'
_ms_expect "not-needed for another number changes nothing" M-6 open 1
_ms_log M-6 '2026-01-02T00:00:00Z|META|manual-merge|info|not-needed o/b#22'
_ms_expect "a PR marked not-needed is left out" M-6 merged 0

# environment-branches: an environment repo's merge into its work branch is a
# merge, not merged-other-base, so merge-observed fires and blocked-by releases.
_MS_ENV='cloud-config=local:demo:uat'
_ms_reset
_ms_log E-1 "$_MS_CTX" "$(_mp_pr 1 bom 11)" "$(_mp_pr 2 cloud-config 22)" "$_MS_DONE"
_mp_ev E-1 bom 11 merged develop
_mp_ev E-1 cloud-config 22 merged local
REPO_ENV_BRANCHES="$_MS_ENV" _ms_expect "mixed ticket: bom into develop, cloud-config into local -> released" E-1 merged 0
REPO_ENV_BRANCHES="" _ms_expect "no setting: cloud-config into local is another base" E-1 merged-other-base 1
_ms_reset
_ms_log E-2 "$_MS_CTX" "$(_mp_pr 1 bom 11)" "$(_mp_pr 2 cloud-config 22)" "$_MS_DONE"
_mp_ev E-2 bom 11 merged develop
_mp_ev E-2 cloud-config 22 merged develop
REPO_ENV_BRANCHES="$_MS_ENV" _ms_expect "mixed ticket: cloud-config into develop is another base" E-2 merged-other-base 1
_ms_reset
_ms_log E-3 '2026-01-01T00:00:00Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/x;uat-policy=per-ticket;merge-policy=;env=demo' \
  "$(_mp_pr 1 cloud-config 5)" "$_MS_DONE"
_mp_ev E-3 cloud-config 5 merged demo
REPO_ENV_BRANCHES="$_MS_ENV" _ms_expect "one repo, env=demo, merged into demo -> released" E-3 merged 0
_ms_reset
_ms_log E-4 '2026-01-01T00:00:00Z|META|branch-context|info|base=local;integration=local;source=flag;ticket=feat/x;uat-policy=per-ticket;merge-policy=;env=' \
  "$(_mp_pr 1 bom 3)" "$(_mp_pr 2 cloud-config 4)" "$_MS_DONE"
_mp_ev E-4 bom 3 merged local
_mp_ev E-4 cloud-config 4 merged local
REPO_ENV_BRANCHES="$_MS_ENV" _ms_expect "--branch local: every repo into local -> released" E-4 merged 0
_ms_reset
_ms_log M-7 "$_MS_CTX" "$(_mp_pr 1 a 11)" "$(_mp_pr 2 b 22)" '2026-01-02T00:00:00Z|META|manual-merge|info|not-needed o/b#22' "$_MS_DONE"
_ms_expect "not-needed is no merge record for the other PR" M-7 unknown 1
# Neither path reads not-needed as a merge: every PR left out, and one repo.
_ms_log M-7 '2026-01-02T00:00:01Z|META|manual-merge|info|not-needed o/a#11'
_ms_expect "every PR left out releases nothing" M-7 unknown 1
_ms_reset
_ms_log M-9 "$_MS_CTX" "$(_mp_pr 1 a 11)" '2026-01-02T00:00:00Z|META|manual-merge|info|not-needed o/a#11' "$_MS_DONE"
_ms_expect "one repo: not-needed is no merge record" M-9 unknown 1
# A person's merge line counts for the PR it names, and for no other.
_ms_reset
_ms_log M-10 "$_MS_CTX" "$(_mp_pr 1 a 11)" "$(_mp_pr 2 b 22)" "$_MS_DONE" '2026-01-02T00:00:00Z|META|manual-merge|info|merged by a person'
_ms_expect "a merge line that names no PR counts for none" M-10 unknown 1
_ms_log M-10 '2026-01-02T00:00:01Z|META|manual-merge|info|o/b#22 merged' '2026-01-02T00:00:02Z|META|manual-merge|info|o/a#110 merged'
_ms_expect "a merge line counts only for the PR it names" M-10 unknown 1
_ms_log M-10 '2026-01-02T00:00:03Z|META|pr-merged|info|O/A#11'
_ms_expect "each PR named as merged -> released" M-10 merged 0
# One repository: no list, so the ordinary rule decides.
_ms_reset
_ms_log M-8 "$_MS_CTX" "$(_mp_pr 1 a 11)" "$(_mp_pr 2 a 12)" "$_MS_DONE"
[ -z "$(ticket_pipeline_pr_refs "$MS_WS/M-8-pipeline.log")" ] && _pass "one repository: no pr refs" || _fail "one repository: no pr refs"

# ── ticket_pipeline_merge_state: a linked log is never read ───────────────
# Old against new: `_old_merge_state` is this file's function with the link
# check taken out (the code before). For regular files and a missing file
# the two answer the same; a link to a completed log is "not-complete" now.
_ms_ws="$TMP_ROOT/ms"
mkdir -p "$_ms_ws" "$TMP_ROOT/ms-else"
eval "$(declare -f _mr_merge_state | sed -e '1s/_mr_merge_state/_old_merge_state_impl/' -e 's/\[ -L "\$log_file" \] || //')"
_old_merge_state() { _old_merge_state_impl 0 "$@"; }
if declare -f _old_merge_state_impl | grep -q -- '-L "\$log_file"'; then
  _fail "merge_state: the old copy has no link check"
else
  _pass "merge_state: the old copy has no link check"
fi
printf '%s\n' '2026-01-01T00:00:00Z|META|outcome|info|completed: STEP_6' >"$_ms_ws/MS-1-pipeline.log"
printf '%s\n' '2026-01-01T00:00:00Z|IMPLEMENT|implement|done|x' >"$_ms_ws/MS-2-pipeline.log"
{
  printf '%s\n' '2026-01-01T00:00:00Z|META|pr-created|info|{"pr":7,"url":null,"repo":"acme/repo"}'
  printf '%s\n' '2026-01-01T00:00:01Z|META|outcome|info|completed: STEP_6'
} >"$_ms_ws/MS-3-pipeline.log"
echo '{"kind":"merge","tid":"MS-3","pr":7,"repo":"acme/repo","state":"merged"}' >"$_ms_ws/runs.jsonl"
{
  printf '%s\n' '2026-01-01T00:00:00Z|META|pr-created|info|{"pr":8,"url":null,"repo":"acme/repo"}'
  printf '%s\n' '2026-01-01T00:00:01Z|META|outcome|info|completed: STEP_6'
} >"$_ms_ws/MS-4-pipeline.log"
: >"$_ms_ws/MS-5-pipeline.log"
for _ms_t in MS-1 MS-2 MS-3 MS-4 MS-5 MS-ABSENT; do
  _ms_rc_old=0
  _ms_rc_new=0
  _ms_old=$(_old_merge_state "$_ms_t" "$_ms_ws") || _ms_rc_old=$?
  _ms_new=$(ticket_pipeline_merge_state "$_ms_t" "$_ms_ws") || _ms_rc_new=$?
  [ "$_ms_old|$_ms_rc_old" = "$_ms_new|$_ms_rc_new" ] &&
    _pass "merge_state: $_ms_t old = new ($_ms_new, rc $_ms_rc_new)" ||
    _fail "merge_state: $_ms_t old '$_ms_old|$_ms_rc_old' new '$_ms_new|$_ms_rc_new'"
done
cp "$_ms_ws/MS-1-pipeline.log" "$TMP_ROOT/ms-else/done.log"
ln -s "$TMP_ROOT/ms-else/done.log" "$_ms_ws/MS-L-pipeline.log"
ln -s "$TMP_ROOT/ms-else/absent.log" "$_ms_ws/MS-D-pipeline.log"
_ms_rc=0
_ms_old=$(_old_merge_state MS-L "$_ms_ws") || _ms_rc=$?
[ "$_ms_old|$_ms_rc" = "no-pr|0" ] && _pass "merge_state: before the check a link to a completed log read as done" ||
  _fail "merge_state: old code on a link (got '$_ms_old|$_ms_rc')"
for _ms_t in MS-L MS-D; do
  _ms_rc=0
  _ms_new=$(ticket_pipeline_merge_state "$_ms_t" "$_ms_ws") || _ms_rc=$?
  [ "$_ms_new|$_ms_rc" = "not-complete|1" ] && _pass "merge_state: $_ms_t (a link) is not-complete" ||
    _fail "merge_state: $_ms_t (got '$_ms_new|$_ms_rc')"
done
_ms_rc=0
ticket_pipeline_terminal_done MS-L "$_ms_ws" >/dev/null 2>&1 || _ms_rc=$?
[ "$_ms_rc" != "0" ] && _pass "terminal_done: a linked log releases nothing" ||
  _fail "terminal_done: a linked log read as Done"

# ── ticket_pipeline_pr_merge_state: the pull request, whatever the outcome ──
# The same words by the same evidence; only the last outcome is not asked for.
_pm_ws="$TMP_ROOT/pm-ws"
mkdir -p "$_pm_ws"
_pm_case() { # label tid want-pr-state want-merge-state
  local got rc=0 got2 rc2=0
  got=$(ticket_pipeline_pr_merge_state "$2" "$_pm_ws") || rc=$?
  got2=$(ticket_pipeline_merge_state "$2" "$_pm_ws") || rc2=$?
  [ "$got" = "$3" ] && [ "$got2" = "$4" ] && _pass "pr_merge_state: $1 ($got; merge_state $got2)" ||
    _fail "pr_merge_state: $1 (got '$got' rc $rc, merge_state '$got2' rc $rc2; want '$3' and '$4')"
}
_pm_pr='2026-10-01T10:00:00Z|META|pr-created|info|{"pr":7,"url":"https://example.invalid/o/r/pull/7","repo":"o/r"}'
printf '%s\n' "$_pm_pr" '2026-10-01T10:05:00Z|META|outcome|info|held: human' >"$_pm_ws/PM-1-pipeline.log"
printf '%s\n' "$_pm_pr" >"$_pm_ws/PM-2-pipeline.log"
printf '%s\n' "$_pm_pr" '2026-10-01T10:05:00Z|META|outcome|info|completed: STEP_6' >"$_pm_ws/PM-3-pipeline.log"
printf '%s\n' '2026-10-01T10:05:00Z|VERIFY|verify|done|ok' >"$_pm_ws/PM-4-pipeline.log"
ln -s "$_pm_ws/PM-3-pipeline.log" "$_pm_ws/PM-L-pipeline.log"
printf '%s\n' '{"kind":"merge","tid":"PM-1","pr":7,"state":"merged"}' '{"kind":"merge","tid":"PM-2","pr":7,"state":"open"}' \
  '{"kind":"merge","tid":"PM-3","pr":7,"state":"merged"}' >"$_pm_ws/runs.jsonl"
_pm_case "merged, the run is held" PM-1 merged not-complete
_pm_case "open, no outcome yet" PM-2 open not-complete
_pm_case "merged and completed: both agree" PM-3 merged merged
_pm_case "no pull request, no outcome" PM-4 no-pr not-complete
_pm_case "no log" PM-ABSENT not-complete not-complete
_pm_case "a linked log is not read" PM-L not-complete not-complete
printf '%s\n' '2026-10-01T10:00:00Z|META|pr-created|info|{"pr":7,"url":' '2026-10-01T10:05:00Z|META|outcome|info|completed: STEP_6' >"$_pm_ws/PM-5-pipeline.log"
_pm_case "a pull request record with no number: unknown, in flight and finished" PM-5 unknown unknown

# A pr-created record that cannot be read, beside a merged pull request.
_pm_bad='2026-10-01T10:01:00Z|META|pr-created|info|{"pr":8,"url":'
_pm_out='2026-10-01T10:05:00Z|META|outcome|info|completed: STEP_6'
_pm_pr2='2026-10-01T10:02:00Z|META|pr-created|info|{"pr":7,"url":"https://example.invalid/o/r/pull/7","repo":"o/r"}'
_pm_b1='2026-10-01T10:00:00Z|META|pr-created|info|{"pr":3,"url":"https://example.invalid/o/a/pull/3","repo":"o/a"}'
_pm_b2='2026-10-01T10:00:30Z|META|pr-created|info|{"pr":4,"url":"https://example.invalid/o/b/pull/4","repo":"o/b"}'
_pm_b3='2026-10-01T10:02:00Z|META|pr-created|info|{"pr":4,"url":"https://example.invalid/o/b/pull/4","repo":"o/b"}'
printf '%s\n' "$_pm_pr" "$_pm_bad" "$_pm_out" >"$_pm_ws/PM-6-pipeline.log"
printf '%s\n' "$_pm_pr" "$_pm_bad" "$_pm_pr2" "$_pm_out" >"$_pm_ws/PM-7-pipeline.log"
printf '%s\n' "$_pm_pr" "$_pm_bad" '2026-10-01T10:02:00Z|META|manual-merge|info|not-needed o/x#8' "$_pm_out" >"$_pm_ws/PM-8-pipeline.log"
printf '%s\n' "$_pm_b1" "$_pm_b2" "$_pm_bad" "$_pm_out" >"$_pm_ws/PM-9-pipeline.log"
printf '%s\n' "$_pm_b1" "$_pm_b2" "$_pm_bad" "$_pm_b3" "$_pm_out" >"$_pm_ws/PM-10-pipeline.log"
for _pm_t in PM-6 PM-7 PM-8; do
  printf '{"kind":"merge","tid":"%s","pr":7,"state":"merged"}\n' "$_pm_t" >>"$_pm_ws/runs.jsonl"
done
for _pm_t in PM-9 PM-10; do
  printf '{"kind":"merge","tid":"%s","pr":3,"repo":"o/a","state":"merged"}\n{"kind":"merge","tid":"%s","pr":4,"repo":"o/b","state":"merged"}\n' "$_pm_t" "$_pm_t" >>"$_pm_ws/runs.jsonl"
done
# A finished ticket gets the same answer: a pull request record that cannot
# be read is never "no pull request", which would read as done.
_pm_case "one repo: an unread record after the merged one" PM-6 unknown unknown
_pm_case "one repo: a readable record after the unread one" PM-7 merged merged
_pm_case "one repo: a not-needed line after the unread one, no readable record" PM-8 unknown unknown
_pm_case "two repos: an unread record after the merged ones" PM-9 unknown unknown
_pm_case "two repos: a readable record after the unread one" PM-10 merged merged

# A finished one-repository ticket whose pull request is still open, with an
# unread record after it: never done.
printf '%s\n' "$_pm_pr" "$_pm_bad" "$_pm_out" >"$_pm_ws/PM-11-pipeline.log"
printf '%s\n' "$_pm_pr" "$_pm_bad" "$_pm_pr2" "$_pm_out" >"$_pm_ws/PM-12-pipeline.log"
printf '%s\n' '2026-10-01T10:00:00Z|IMPLEMENT|implement|done|ok' "$_pm_out" >"$_pm_ws/PM-13-pipeline.log"
printf '%s\n' '2026-10-01T10:00:00Z|PR-REVIEW|checkout-pr|done|none' "$_pm_out" >"$_pm_ws/PM-14-pipeline.log"
for _pm_t in PM-11 PM-12; do
  printf '{"kind":"merge","tid":"%s","pr":7,"state":"open"}\n' "$_pm_t" >>"$_pm_ws/runs.jsonl"
done
_pm_case "finished, an open pull request then an unread record" PM-11 unknown unknown
_pm_case "finished, a readable record after the unread one wins" PM-12 open open
_pm_case "finished, no pull request line at all" PM-13 no-pr no-pr
_pm_case "finished, a checkout line that names no number" PM-14 unknown unknown
_pm_rc=0
ticket_pipeline_terminal_done PM-11 "$_pm_ws" >/dev/null 2>&1 || _pm_rc=$?
[ "$_pm_rc" != "0" ] && _pass "terminal_done: an unread pull request record releases nothing" ||
  _fail "terminal_done: an unread pull request record read as Done"
_pm_rc=0
ticket_pipeline_terminal_done PM-13 "$_pm_ws" >/dev/null 2>&1 || _pm_rc=$?
[ "$_pm_rc" = "0" ] && _pass "terminal_done: a finished ticket with no pull request line is Done" ||
  _fail "terminal_done: a finished ticket with no pull request line (rc $_pm_rc)"

echo "---"
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && exit 0 || exit 1
