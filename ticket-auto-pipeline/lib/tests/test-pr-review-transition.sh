#!/usr/bin/env bash
# test-pr-review-transition.sh — unit tests for lib/pr-review-transition.sh,
# the ticket-pr-review Step 6a transition (skill-deterministic-extraction 2).
#
# Expected META lines are fixtures lifted from the pre-extraction SKILL.md
# (fixtures/pr-review/transition-*), timestamps masked. flow.sh is stubbed via
# FLOW_RUN_FLOW_SH; every call is recorded, so a test can prove the trigger
# fired exactly once. Runs from a temp cwd so resolve_uat_url finds no UAT target. Also carries the behavioural replacement for the #412
# "merge authorization before the transition" prose-grep test that lived in
# test-pipeline-phases.sh.
# Usage: bash test-pr-review-transition.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
PRT="$LIB_DIR/pr-review-transition.sh"
FX="$SCRIPT_DIR/fixtures/pr-review"

PASS=0
FAIL=0
FILTER="${1:-}"

_run() {
  local name="$1"
  shift
  [ -n "$FILTER" ] && [[ "$name" != *"$FILTER"* ]] && return 0
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

unset LOG_FILE TAP_LOG HB_LOG_FILE AUTONOMY MERGE_POLICY UAT_POLICY UAT_URL REPOS_ROOT COMPLEXITY TICKET_DIR
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR

_ws=""
# The head every default gh stub answers (merge-at-reviewed-commit): no test
# reaches the real gh. The default log's review run recorded it, so a
# passing review is not deferred for want of a record (task 6.8: a log
# with no record always defers).
_RV_LIVE=7777777777777777777777777777777777777777
_setup() {
  _ws=$(mktemp -d)
  printf '%s\n' '2026-10-01T00:00:00Z|PR-REVIEW|find-pr|start|Finding PR' \
    "2026-10-01T00:00:00Z|META|pr-reviewed|info|acme/app#12 $_RV_LIVE main" \
    '2026-10-01T00:00:00Z|PR-REVIEW|checkout-pr|done|12' >"$_ws/log"
  : >"$_ws/flow.calls"
  mkdir -p "$_ws/bin"
  cat >"$_ws/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh.calls"
case "\$*" in
*headRefOid,baseRefName*) echo "$_RV_LIVE main" ;;
esac
exit 0
EOF
  chmod +x "$_ws/bin/gh"
  cat >"$_ws/flow.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$_ws/flow.calls"
exit \${STUB_RC:-0}
EOF
  chmod +x "$_ws/flow.sh"
}
_teardown() { rm -rf "$_ws" 2>/dev/null || true; }

_rc=0
_out=""
# _prt <env assignments...> -- <script args...>
_prt() {
  _rc=0
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do
    envs+=("$1")
    shift
  done
  shift
  _out=$(cd "$_ws" && env PATH="$_ws/bin:$PATH" FLOW_RUN_FLOW_SH="$_ws/flow.sh" "${envs[@]}" \
    bash "$PRT" --log-file "$_ws/log" "$@" TEST-7 2>/dev/null) || _rc=$?
}

# META lines only — flow-run.sh's own failure records are not part of the fixture.
_meta_is() { diff <(grep '|META|uat-' "$_ws/log" | sed -E 's/^[^|]+\|/TS|/') "$FX/$1" >/dev/null; }
_flow_once() { [ "$(wc -l <"$_ws/flow.calls")" = 1 ] && grep -q "^TEST-7 $1\( \|$\)" "$_ws/flow.calls"; }
# A pull request the pipeline merges itself, after this step: the ticket
# stays in Review, marked reviewed, and is never Done before the merge
# (merge-poll.sh fires merge-observed once it sees the merge).
_PRT_SELF='; merge deferred: the pipeline merges after this step'
_self_merge() {
  _flow_once pr-review-pass-merge-pending && ! grep -q 'pr-review-pass-done' "$_ws/flow.calls" &&
    grep -q "|META|uat-decision|info|trigger=pr-review-pass-merge-pending${_PRT_SELF}\$" "$_ws/log"
}

test_merge_pending_routes_to_uat_without_uat_url() {
  _setup
  _prt UAT_POLICY=per-ticket AUTONOMY=manual -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && _meta_is transition-pass-merge-pending.log && _flow_once pr-review-pass-uat &&
    grep -qx 'GATE_BLOCKED=false' <<<"$_out" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_epic_policy_self_merge_stays_in_review() {
  _setup
  _prt UAT_POLICY=epic AUTONOMY=auto COMPLEXITY=simple UAT_URL=https://uat.example.com -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && _meta_is transition-pass-epic.log && _self_merge &&
    ! grep -q 'pr-review-pass-uat' "$_ws/flow.calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# GitHub #765: an epic-policy child whose PR waits for a human merge stays in
# Review (pr-review-pass-merge-pending); it never takes the Done trigger and
# never parks in UAT.
test_epic_policy_merge_pending_stays_in_review() {
  _setup
  _prt UAT_POLICY=epic AUTONOMY=manual -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending &&
    grep -qx 'TRIGGER=pr-review-pass-merge-pending' <<<"$_out" &&
    grep -q '|META|uat-decision|info|trigger=pr-review-pass-merge-pending; merge pending: pipeline autonomy=manual requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_epic_policy_manual_merge_policy_stays_in_review() {
  _setup
  _prt UAT_POLICY=epic AUTONOMY=auto MERGE_POLICY=manual UAT_URL=https://uat.example.com -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending &&
    grep -q '|META|uat-decision|info|trigger=pr-review-pass-merge-pending; merge pending: epic Branch Directive Merge Policy: manual requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# The verdict gate still guards the review pass on this path.
test_epic_policy_merge_pending_verdict_gate_exits_11() {
  _setup
  _prt STUB_RC=11 UAT_POLICY=epic AUTONOMY=manual -- --verdict pass
  local ok=1
  [ "$_rc" = 11 ] && grep -qx 'GATE_BLOCKED=true' <<<"$_out" &&
    grep -q '|META|gate-stop|fail|VERDICT_GATE_BLOCKED' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_per_ticket_self_merge_stays_in_review_until_merged() {
  _setup
  _prt UAT_POLICY=per-ticket AUTONOMY=auto COMPLEXITY=simple -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && _self_merge || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A UAT target still decides first: the ticket goes to UAT, as before.
test_per_ticket_self_merge_with_uat_target_goes_to_uat() {
  _setup
  _prt UAT_POLICY=per-ticket AUTONOMY=auto COMPLEXITY=simple UAT_URL=https://uat.example.com -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-uat || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# _mlog <mode> <outcome> — the ticket's log records this mode and outcome
# label (either may be empty: no such line).
_mlog() {
  [ -z "$1" ] || echo "2026-10-01T00:00:00Z|META|autonomy|info|$1" >>"$_ws/log"
  [ -z "$2" ] || echo "2026-10-01T00:00:01Z|META|outcome-label|info|$2" >>"$_ws/log"
}
_PRT_PENDING='|META|uat-decision|info|trigger=pr-review-pass-uat; merge pending: complex ticket (no merge policy) requires human merge'

# GitHub #903: Step 6b does not merge a complex ticket, so Step 6a must treat
# its PR as left for a human (#412) — a per-ticket ticket parks in UAT, an
# epic child stays in Review; neither closes to Done with its PR open.
# Re-scoped to semi-auto (auto-mode-no-complexity-hold), assertion unchanged.
test_complex_ticket_is_merge_pending() {
  _setup
  _mlog semi-auto Smooth
  _prt UAT_POLICY=per-ticket AUTONOMY=semi-auto COMPLEXITY=complex -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-uat && grep -qF "$_PRT_PENDING" "$_ws/log" || ok=0
  _teardown
  _setup
  _mlog semi-auto Smooth
  _prt UAT_POLICY=epic AUTONOMY=semi-auto COMPLEXITY=complex -- --verdict pass
  _flow_once pr-review-pass-merge-pending || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# auto-mode-no-complexity-hold D6: in auto a complex ticket is merge pending
# unless its outcome is Smooth — a Rough one must not reach Done with an
# open PR.
test_complex_auto_not_smooth_is_merge_pending() {
  local ok=1 o
  for o in Rough Hard ""; do
    _setup
    _mlog auto "$o"
    _prt UAT_POLICY=per-ticket AUTONOMY=auto COMPLEXITY=complex -- --verdict pass
    [ "$_rc" = 0 ] && _flow_once pr-review-pass-uat && grep -qF "$_PRT_PENDING" "$_ws/log" || ok=0
    _teardown
    _setup
    _mlog auto "$o"
    _prt UAT_POLICY=epic AUTONOMY=auto COMPLEXITY=complex -- --verdict pass
    _flow_once pr-review-pass-merge-pending || ok=0
    _teardown
  done
  [ "$ok" = 1 ]
}

test_complex_auto_smooth_self_merge_stays_in_review() {
  _setup
  _mlog auto Smooth
  _prt UAT_POLICY=per-ticket AUTONOMY=auto COMPLEXITY=complex -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && _self_merge || ok=0
  _teardown
  _setup
  _mlog auto Smooth
  _prt UAT_POLICY=epic AUTONOMY=auto COMPLEXITY=complex -- --verdict pass
  _self_merge || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_auto_smooth_log_from_environment() {
  # No --log-file value: the script's own LOG_FILE / TAP_LOG is what it passes on.
  _setup
  _mlog auto Smooth
  local ok=1 rc=0
  (cd "$_ws" && env PATH="$_ws/bin:$PATH" FLOW_RUN_FLOW_SH="$_ws/flow.sh" UAT_POLICY=per-ticket AUTONOMY=auto \
    COMPLEXITY=complex TAP_LOG="$_ws/log" bash "$PRT" --verdict pass TEST-7 >/dev/null 2>&1) || rc=$?
  [ "$rc" = 0 ] && _self_merge || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_mode_not_auto_is_merge_pending() {
  local ok=1
  # The log records no mode (_setup's log has only a review run).
  _setup
  _mlog "" Smooth
  _prt UAT_POLICY=per-ticket AUTONOMY=auto COMPLEXITY=complex -- --verdict pass
  _flow_once pr-review-pass-uat && grep -qF "$_PRT_PENDING" "$_ws/log" || ok=0
  _teardown
  # An empty AUTONOMY with an auto + Smooth log.
  _setup
  _mlog auto Smooth
  _prt UAT_POLICY=per-ticket AUTONOMY= COMPLEXITY=complex -- --verdict pass
  _flow_once pr-review-pass-uat && grep -qF "$_PRT_PENDING" "$_ws/log" || ok=0
  _teardown
  # A semi-auto ticket with a forged auto line, restarted with AUTONOMY=auto.
  _setup
  _mlog semi-auto Smooth
  _mlog auto ""
  _prt UAT_POLICY=per-ticket AUTONOMY=auto COMPLEXITY=complex -- --verdict pass
  _flow_once pr-review-pass-uat && grep -qF "$_PRT_PENDING" "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_unknown_complexity_auto_smooth_is_merge_pending() {
  _setup
  _mlog auto Smooth
  _prt UAT_POLICY=per-ticket AUTONOMY=auto COMPLEXITY= -- --verdict pass
  local ok=1
  _flow_once pr-review-pass-uat &&
    grep -q 'merge pending: ticket complexity unknown requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_simple_ticket_unchanged_by_recorded_mode() {
  local ok=1 m o
  for m in auto semi-auto; do
    for o in Smooth Rough; do
      _setup
      _mlog "$m" "$o"
      _prt UAT_POLICY=per-ticket AUTONOMY="$m" COMPLEXITY=simple -- --verdict pass
      [ "$_rc" = 0 ] && _self_merge || ok=0
      _teardown
    done
  done
  [ "$ok" = 1 ]
}

# ── control facts (control-recorded-facts slice 5, M1/S6, R2-1) ────────────

# _cf <prs> — fleetd's facts file for TEST-7 under $_ws/facts.
_cf() {
  mkdir -p "$_ws/facts"
  printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_MODE=auto\nCONTROL_PRS=%s\n' "$1" >"$_ws/facts/TEST-7.facts"
  # fleetd's read at the review: the head the stub answers.
  echo "CONTROL_REVIEWED=acme/app#12:$_RV_LIVE:main" >>"$_ws/facts/TEST-7.facts"
}
_PRT_PR12='2026-10-01T00:00:00Z|META|pr-created|info|{"pr":12,"url":"https://github.com/acme/app/pull/12","repo":"acme/app"}'
_PRT_UNVERIFIED="pull request not in fleetd's verified set (PR_UNVERIFIED) requires human merge"
# _deferred_is <trigger> — the decision line for a deferral with that trigger.
_deferred_is() {
  grep -qF "|META|uat-decision|info|trigger=$1; merge deferred to fleetd: $_PRT_UNVERIFIED" "$_ws/log" &&
    ! grep -q 'merge pending:' "$_ws/log"
}
# _cf_case <checkout-pr> <prs> <env...> -- <args...> — a log naming acme/app
# PR 12 and checkout <checkout-pr>, facts listing <prs>, then _prt.
_cf_case() {
  local checkout="$1" prs="$2"
  shift 2
  _setup
  printf '%s\n' "$_PRT_PR12" "2026-10-01T00:00:02Z|PR-REVIEW|checkout-pr|done|$checkout" >>"$_ws/log"
  printf '%s\n' '2026-10-01T00:00:02Z|PR-REVIEW|find-pr|start|Finding PR' \
    "2026-10-01T00:00:02Z|META|pr-reviewed|info|acme/app#12 $_RV_LIVE main" >>"$_ws/log"
  _cf "$prs"
  _prt FLEET_CONTROL_FACTS_DIR="$_ws/facts" AUTONOMY=auto COMPLEXITY=simple "$@"
}

# M1/R2-1: a pull request fleetd has not verified yet is a deferral to
# fleetd's merge, never a person's stop and never Done with the PR open:
# epic policy and per-ticket with no UAT URL stay in Review
# (pr-review-pass-merge-pending; merge-poll.sh closes it after the merge);
# per-ticket with a UAT URL is the flag-off trigger (UAT).
test_control_unverified_pr_is_deferred_not_pending() {
  local ok=1
  _cf_case 12 acme/app:99 UAT_POLICY=per-ticket -- --verdict pass
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending && _deferred_is pr-review-pass-merge-pending &&
    grep -q '|META|uat-policy|info|per-ticket$' "$_ws/log" || ok=0
  _teardown
  _cf_case 12 acme/app:99 UAT_POLICY=epic -- --verdict pass
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending && _deferred_is pr-review-pass-merge-pending &&
    grep -q '|META|uat-policy|info|epic$' "$_ws/log" || ok=0
  _teardown
  _cf_case 12 acme/app:99 UAT_POLICY=epic UAT_URL=https://uat.example.com -- --verdict pass
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending && _deferred_is pr-review-pass-merge-pending || ok=0
  _teardown
  _cf_case 12 acme/app:99 UAT_POLICY=per-ticket UAT_URL=https://uat.example.com -- --verdict pass
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-uat && _deferred_is pr-review-pass-uat || ok=0
  _teardown
  # The same pull request verified: the pipeline merges it, so Review until merged.
  _cf_case 12 acme/app:12 UAT_POLICY=per-ticket -- --verdict pass
  [ "$_rc" = 0 ] && _self_merge || ok=0
  _teardown
  # A real block next to an unverified pull request is still merge pending.
  _cf_case 12 acme/app:99 UAT_POLICY=per-ticket AUTONOMY=manual -- --verdict pass
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-uat && grep -q 'merge pending: pipeline autonomy=manual' "$_ws/log" ||
    ok=0
  _teardown
  # Flag off, the same inputs: the pipeline merges it, so Review until merged.
  local pol
  for pol in per-ticket epic; do
    _setup
    printf '%s\n' "$_PRT_PR12" '2026-10-01T00:00:02Z|PR-REVIEW|checkout-pr|done|12' >>"$_ws/log"
    _prt UAT_POLICY=$pol AUTONOMY=auto COMPLEXITY=simple -- --verdict pass
    [ "$_rc" = 0 ] && _self_merge || ok=0
    _teardown
  done
  [ "$ok" = 1 ]
}

# S6: --pr is the pair Step 6b merges. A pair other than the log's checkout
# is PR_UNVERIFIED (6b will not merge it), so 6a defers rather than stops;
# the log's own pair, verified, is the pipeline's own merge (Review until merged).
test_control_pr_other_than_log_checkout_is_deferred() {
  local ok=1
  _cf_case 13 acme/app:12,acme/app:13 UAT_POLICY=per-ticket -- --pr acme/app:12 --verdict pass
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending && _deferred_is pr-review-pass-merge-pending || ok=0
  _teardown
  _cf_case 12 acme/app:12 UAT_POLICY=per-ticket -- --pr acme/app:12 --verdict pass
  [ "$_rc" = 0 ] && _self_merge || ok=0
  _teardown
  # Flag off: --pr changes nothing.
  _setup
  printf '%s\n' '2026-10-01T00:00:02Z|PR-REVIEW|checkout-pr|done|13' >>"$_ws/log"
  _prt UAT_POLICY=per-ticket AUTONOMY=auto COMPLEXITY=simple -- --pr acme/app:12 --verdict pass
  [ "$_rc" = 0 ] && _self_merge || ok=0
  _teardown
  # A placeholder --pr is ignored, so the log's pair is judged (flag on): a
  # verified log pair is the pipeline's own merge, where a placeholder taken as a pair would
  # differ from the log's and defer.
  _cf_case 12 acme/app:12 UAT_POLICY=per-ticket -- --pr '{REPO}:{PR}' --verdict pass
  [ "$_rc" = 0 ] && _self_merge || ok=0
  _teardown
  _cf_case 12 acme/app:12 UAT_POLICY=per-ticket -- --pr '{owner}/{repo}:{number}' --verdict pass
  [ "$_rc" = 0 ] && _self_merge || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_unset_policy_defaults_per_ticket() {
  _setup
  _prt AUTONOMY=auto -- --verdict pass
  local ok=1
  grep -q '|META|uat-policy|info|per-ticket$' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_gaps_fires_pr_review_fail_only() {
  _setup
  _prt UAT_POLICY=per-ticket AUTONOMY=manual -- --verdict gaps
  local ok=1
  [ "$_rc" = 0 ] && _flow_once pr-review-fail && ! grep -q '|META|uat-' "$_ws/log" &&
    grep -qx 'TRIGGER=pr-review-fail' <<<"$_out" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_verdict_gate_refusal_exits_11() {
  _setup
  _prt STUB_RC=11 UAT_POLICY=per-ticket AUTONOMY=auto -- --verdict pass
  local ok=1
  [ "$_rc" = 11 ] && grep -qx 'GATE_BLOCKED=true' <<<"$_out" &&
    grep -q '|META|gate-stop|fail|VERDICT_GATE_BLOCKED' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_other_flow_failure_is_non_fatal() {
  _setup
  _prt STUB_RC=8 UAT_POLICY=per-ticket AUTONOMY=auto -- --verdict pass
  local ok=1
  [ "$_rc" = 0 ] && grep -qx 'FLOW_RC=8' <<<"$_out" && grep -qx 'GATE_BLOCKED=false' <<<"$_out" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_usage() {
  local rc=0
  bash "$PRT" --verdict maybe TEST-7 >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ]
}

test_skill_step6a_calls_the_script() {
  local skill="$PLUGIN_DIR/skills/ticket-pr-review/SKILL.md" block
  block=$(sed -n '/^### Step 6a/,/^### Step 6b/p' "$skill")
  grep -q 'pr-review-transition.sh' <<<"$block" && grep -q 'GATE_BLOCKED=true' <<<"$block" &&
    ! grep -q 'uat_decide_trigger --policy' <<<"$block" || return 1
  # S6: Step 6a passes the pair Step 6b merges (--repo/--pr there).
  grep -qF 'pr-review-transition.sh --log-file "{LOG_FILE}" --pr {owner}/{repo}:{number} ' <<<"$block" &&
    sed -n '/^### Step 6b/,/^## Step 7/p' "$skill" | grep -qF -- '--repo {owner}/{repo} --pr {number}'
}

# ── epic children (auto-mode-epic-child-merge, design D3) ───────────────────
# _epic_child [fail] — the epic manifest (EPIC-1, epic/x, Merge Policy
# manual), a complex Hard child's log in auto mode with base=epic/x;
# integration=epic/x, checkout-pr 12, and a gh that answers base epic/x and
# head feat/test-7 (or fails).
_epic_child() {
  mkdir -p "$_ws/root/.ticket-auto/initiatives/EPIC-1/epic" "$_ws/bin"
  printf '{"branch":"epic/x","merge_policy":"manual","uat_policy":"epic","children":["TEST-7"]}\n' \
    >"$_ws/root/.ticket-auto/initiatives/EPIC-1/epic/manifest.json"
  cat >"$_ws/log" <<'LOG'
2026-10-01T00:00:00Z|META|autonomy|info|auto
2026-10-01T00:00:00Z|META|outcome-label|info|Hard
2026-10-01T00:00:00Z|META|branch-context|info|base=epic/x;integration=epic/x;source=epic-directive;ticket=feat/test-7;uat-policy=epic;merge-policy=manual
2026-10-01T00:00:01Z|PR-REVIEW|checkout-pr|done|12
LOG
  local fail=0
  [ "${1:-}" != fail ] || fail=1
  cat >"$_ws/bin/gh" <<GHSTUB
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh.calls"
case "\$1 \$2" in
"pr view") [ "$fail" = 0 ] || exit 1; echo '{"baseRefName":"epic/x","headRefName":"feat/test-7","headRefOid":"6666666666666666666666666666666666666666","isCrossRepository":false}' ;;
"repo view") echo '{"defaultBranchRef":{"name":"main"}}' ;;
esac
exit 0
GHSTUB
  chmod +x "$_ws/bin/gh"
}

# Under the rule a passing review never closes the child to Done before the
# merge: reviewed, stays in Review (--merge-deferred), and no person's stop.
test_epic_child_under_rule_is_merge_deferred() {
  local ok=1 policy
  for policy in epic per-ticket; do
    _setup
    _epic_child
    _prt PATH="$_ws/bin:$PATH" REPOS_ROOT="$_ws/root" UAT_POLICY="$policy" AUTONOMY=auto MERGE_POLICY=manual \
      COMPLEXITY=complex -- --verdict pass
    [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending &&
      grep -q '|META|uat-decision|info|trigger=pr-review-pass-merge-pending; merge deferred: epic child into epic/x$' "$_ws/log" &&
      ! grep -q 'merge pending' "$_ws/log" || {
      echo "  $policy: not deferred" >&2
      ok=0
    }
    _teardown
  done
  [ "$ok" = 1 ]
}

# GitHub cannot be read: the old rule (a person merges), and one warning.
test_epic_child_base_unreadable_is_merge_pending() {
  local ok=1
  _setup
  _epic_child fail
  _prt PATH="$_ws/bin:$PATH" REPOS_ROOT="$_ws/root" UAT_POLICY=epic AUTONOMY=auto MERGE_POLICY=manual \
    COMPLEXITY=complex -- --verdict pass
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending &&
    grep -q 'merge pending: epic Branch Directive Merge Policy: manual requires human merge' "$_ws/log" &&
    [ "$(grep -c '|META|merge-rule|warn|epic-child-unavailable: base-unreadable$' "$_ws/log")" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Semi-auto: today's rule, the Merge Policy reason.
test_epic_child_semi_auto_is_merge_pending() {
  local ok=1
  _setup
  _epic_child
  _prt PATH="$_ws/bin:$PATH" REPOS_ROOT="$_ws/root" UAT_POLICY=epic AUTONOMY=semi-auto MERGE_POLICY=manual \
    COMPLEXITY=complex -- --verdict pass
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending &&
    grep -q 'merge pending: epic Branch Directive Merge Policy: manual requires human merge' "$_ws/log" &&
    [ ! -s "$_ws/gh.calls" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── the reviewed commit (merge-at-reviewed-commit, design 2.4) ──────────────
# _rv_child <recorded commit> <recorded base> — a simple auto ticket's log
# with a review run that recorded acme/app#12 at <commit> on <base>, and a
# gh that answers head 7…7 on main.
_rv_child() {
  mkdir -p "$_ws/bin"
  cat >"$_ws/log" <<LOG
2026-10-01T00:00:00Z|META|autonomy|info|auto
2026-10-01T00:00:00Z|META|outcome-label|info|Smooth
2026-10-01T00:00:00Z|META|branch-context|info|base=main;integration=;source=default;ticket=feat/test-7;uat-policy=per-ticket;merge-policy=
2026-10-01T00:00:01Z|PR-REVIEW|find-pr|start|Finding PR
2026-10-01T00:00:01Z|META|pr-reviewed|info|acme/app#12 $1 $2
2026-10-01T00:00:01Z|PR-REVIEW|checkout-pr|done|12
LOG
  cat >"$_ws/bin/gh" <<GHSTUB
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh.calls"
case "\$*" in
*headRefOid,baseRefName*) echo "$_RV_LIVE main" ;;
esac
exit 0
GHSTUB
  chmod +x "$_ws/bin/gh"
}
_rv_prt() {
  _prt PATH="$_ws/bin:$PATH" UAT_POLICY=per-ticket AUTONOMY=auto MERGE_POLICY= COMPLEXITY=simple -- \
    --pr acme/app:12 --verdict pass
}

# The reviewed head is the live head: the pipeline merges it, so Review until merged.
test_reviewed_head_self_merge_stays_in_review() {
  local ok=1
  _setup
  _rv_child "$_RV_LIVE" main
  _rv_prt
  [ "$_rc" = 0 ] && _self_merge || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A head or base that moved, or no record of the latest review run: stays
# in Review (--merge-deferred) with the code; never Done before the merge.
test_moved_head_is_merge_deferred() {
  local ok=1 code
  for code in REVIEWED_HEAD_MOVED REVIEWED_BASE_MOVED REVIEWED_COMMIT_UNRECORDED; do
    _setup
    case "$code" in
    REVIEWED_HEAD_MOVED) _rv_child 8888888888888888888888888888888888888888 main ;;
    REVIEWED_BASE_MOVED) _rv_child "$_RV_LIVE" develop ;;
    *)
      _rv_child "$_RV_LIVE" main
      echo '2026-10-01T00:00:02Z|PR-REVIEW|find-pr|start|Finding PR' >>"$_ws/log"
      ;;
    esac
    _rv_prt
    [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending &&
      grep -q "|META|uat-decision|info|trigger=pr-review-pass-merge-pending; merge deferred: $code\$" "$_ws/log" || {
      echo "  $code: not deferred" >&2
      ok=0
    }
    _teardown
  done
  [ "$ok" = 1 ]
}

# An old log (no META|pr-reviewed line at all): since task 6.8 (0.230.0)
# it stays in Review like any log with no record, never Done.
test_old_log_with_no_record_is_merge_deferred() {
  local ok=1
  _setup
  _rv_child "$_RV_LIVE" main
  sed -i '/|META|pr-reviewed|/d' "$_ws/log"
  _rv_prt
  [ "$_rc" = 0 ] && _flow_once pr-review-pass-merge-pending &&
    grep -q '|META|uat-decision|info|trigger=pr-review-pass-merge-pending; merge deferred: REVIEWED_COMMIT_UNRECORDED$' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  _run "$t" "$t"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
