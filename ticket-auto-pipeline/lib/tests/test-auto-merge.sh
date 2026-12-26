#!/usr/bin/env bash
# test-auto-merge.sh — unit tests for lib/auto-merge.sh (review finding
# DET-RV-4: the router's inline auto-merge ignored MERGE_POLICY and merged
# when `gh pr view` failed). `gh` is stubbed via PATH; every invocation is
# recorded to $_ws/gh.calls.
# Usage: bash test-auto-merge.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail
# The flag-off cases must not see a caller's control-facts names (slice 5).
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
AM="$LIB_DIR/auto-merge.sh"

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

_ws=""
# The head commit the stub answers. auto-merge.sh reads CI once (no wait).
_OID=1111111111111111111111111111111111111111
export AUTO_MERGE_CHECKS_WAIT_SEC=0
_setup() {
  _ws=$(mktemp -d)
  mkdir -p "$_ws/bin"
  : >"$_ws/gh.calls"
  # Default gh: `pr view` prints a ticket head ref, `pr merge` succeeds.
  _stub_gh 'feat/cre-2' 0 0
  # A review run that recorded the head the stub answers, on develop. Its
  # find-pr line comes first so that a test's own run, added after the
  # waiting line, is the latest. Since task 6.8 a log with no record never
  # merges (test_no_record_is_exit_5).
  cat >"$_ws/log" <<'EOF'
2026-10-01T00:00:00Z|META|version|info|{"ticket_auto":"0.225.0"}
2026-10-01T00:00:00Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/cre-2;uat-policy=per-ticket;merge-policy=
2026-10-01T00:00:00Z|META|outcome-label|info|Smooth
2026-10-01T00:00:01Z|PR-REVIEW|find-pr|start|Finding PR
2026-10-01T00:00:01Z|META|pr-reviewed|info|acme/app#12 1111111111111111111111111111111111111111 develop
2026-10-01T00:00:01Z|PR-REVIEW|pr-review|waiting|Agent launched — Review the PR
2026-10-01T00:00:01Z|PR-REVIEW|checkout-pr|done|12
2026-10-01T00:00:02Z|META|phase-route-anchor|info|PR-REVIEW attempt=1
2026-10-01T00:00:02Z|META|phase-result|info|{"phase":"PR-REVIEW","claimed_verdict":"PASS","parse_status":"ok"}
2026-10-01T00:00:02Z|PR-REVIEW|pr-review|done|OK — Verdict: all requirements addressed
EOF
  : >"$_ws/env.sh"
}
_teardown() { rm -rf "$_ws" 2>/dev/null || true; }

# _stub_gh <head> <view_rc> <merge_rc>
_stub_gh() {
  cat >"$_ws/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh.calls"
case "\$1 \$2" in
"pr view")
  [ "$2" = 0 ] || exit "$2"
  case "\$*" in
  *headRefName,headRefOid*) echo '{"headRefName":"$1","headRefOid":"$_OID","baseRefName":"develop"}' ;;
  *headRefOid*) echo '$_OID develop' ;;
  *) echo "$1" ;;
  esac
  ;;
"pr checks") echo '[]' ;;
"pr merge") exit "$3" ;;
esac
exit 0
EOF
  chmod +x "$_ws/bin/gh"
}

# _am [flags...] — run auto-merge.sh with the default eligible inputs; extra
# flags override. Prints stdout; rc in $_rc.
_rc=0
_out=""
_am() {
  _rc=0
  _out=$(PATH="$_ws/bin:$PATH" AUTONOMY="" MERGE_POLICY="" INTEGRATION_BRANCH="" COMPLEXITY="" \
    bash "$AM" --env-file "$_ws/env.sh" --autonomy auto --complexity simple "$@" CRE-2 "$_ws/log" 2>/dev/null) || _rc=$?
}

_merged() { grep -q '^pr merge 12' "$_ws/gh.calls"; }

test_happy_path_merges() {
  _setup
  _am
  local ok=1
  [ "$_rc" = 0 ] && _merged && grep -q '^AUTO_MERGE=merged' <<<"$_out" &&
    grep -q '|META|pr-auto-merge|done|12' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# environment-branches Q2 (review finding): an environment ticket whose
# only mark is TICKET_ENV in the env file (no manifest, no env= in the log)
# waits for a person.
test_env_file_ticket_env_skips() {
  _setup
  echo 'export TICKET_ENV="demo"' >"$_ws/env.sh"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged && grep -qx 'AUTO_MERGE=skipped' <<<"$_out" &&
    grep -q '|META|pr-auto-merge|skip|MERGE_AUTHORIZATION: environment ticket (env=demo) requires human merge$' "$_ws/log" || ok=0
  ! grep -q '|META|branch-context|.*env=' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_semi_auto_merges() {
  _setup
  _am --autonomy semi-auto
  local ok=1
  [ "$_rc" = 0 ] && _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_merge_policy_manual_skips() {
  _setup
  _am --merge-policy manual
  local ok=1
  [ "$_rc" = 3 ] && ! _merged && grep -q 'Merge Policy: manual' <<<"$_out" &&
    grep -q '|META|pr-auto-merge|skip|MERGE_AUTHORIZATION' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_merge_policy_on_all_children_done_skips() {
  _setup
  _am --merge-policy on-all-children-done
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_merge_policy_from_env_file_skips() {
  # The router passes no --merge-policy flag; the agent env file is the
  # source of truth on a pipeline run.
  _setup
  echo 'MERGE_POLICY="manual"' >"$_ws/env.sh"
  _rc=0
  _out=$(PATH="$_ws/bin:$PATH" AUTONOMY="" MERGE_POLICY="" bash "$AM" --env-file "$_ws/env.sh" \
    --autonomy auto --complexity simple CRE-2 "$_ws/log" 2>/dev/null) || _rc=$?
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_manual_autonomy_never_merges() {
  _setup
  _am --autonomy manual
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_unset_autonomy_never_merges() {
  _setup
  _am --autonomy ""
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# _mode <mode> — record the ticket's autonomy mode at the top of the log.
_mode() {
  { echo "2026-10-01T00:00:00Z|META|autonomy|info|$1" && cat "$_ws/log"; } >"$_ws/log.new"
  mv "$_ws/log.new" "$_ws/log"
}

# Re-scoped to semi-auto (auto-mode-no-complexity-hold): a complex ticket is
# not auto-merged there, Smooth or not.
test_complex_skips() {
  _setup
  _mode semi-auto
  _am --autonomy semi-auto --complexity complex
  local ok=1
  [ "$_rc" = 3 ] && ! _merged && grep -q '^AUTO_MERGE_REASON=complexity=complex$' <<<"$_out" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_auto_smooth_merges() {
  _setup
  _mode auto
  _am --complexity complex
  local ok=1
  [ "$_rc" = 0 ] && _merged && grep -q '|META|pr-auto-merge|done|12$' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_auto_rough_skips() {
  local ok=1 o
  for o in Rough Hard; do
    _setup
    _mode auto
    echo "2026-10-01T00:00:03Z|META|outcome-label|info|$o" >>"$_ws/log"
    _am --complexity complex
    [ "$_rc" = 3 ] && ! _merged || ok=0
    _teardown
  done
  # No label at all.
  _setup
  _mode auto
  grep -v 'outcome-label' "$_ws/log" >"$_ws/log.new" && mv "$_ws/log.new" "$_ws/log"
  _am --complexity complex
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_auto_flag_without_recorded_mode_skips() {
  # --autonomy auto alone is not enough: the log must say auto as well.
  _setup
  _am --complexity complex
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_forged_auto_line_skips() {
  # semi-auto ticket, an `auto` line appended later, restarted with --auto.
  _setup
  _mode semi-auto
  echo '2026-10-01T00:00:03Z|META|autonomy|info|auto' >>"$_ws/log"
  _am --complexity complex
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_unknown_complexity_skips() {
  local ok=1 c
  for c in "" openspec Complex; do
    _setup
    _mode auto
    _am --complexity "$c"
    [ "$_rc" = 3 ] && ! _merged || ok=0
    _teardown
  done
  [ "$ok" = 1 ]
}

test_recorded_manual_mode_beats_auto_flag() {
  # The env file's AUTONOMY is the requested mode. A log that records
  # `manual` never auto-merges, simple ticket included.
  _setup
  _mode manual
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged &&
    grep -q 'pr-auto-merge|skip|MERGE_AUTHORIZATION: pipeline autonomy=manual requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_simple_merges_in_both_recorded_modes() {
  local ok=1 m
  for m in auto semi-auto; do
    _setup
    _mode "$m"
    _am --autonomy "$m"
    [ "$_rc" = 0 ] && _merged || ok=0
    _teardown
  done
  [ "$ok" = 1 ]
}

test_rough_outcome_skips() {
  _setup
  echo '2026-10-01T00:00:02Z|META|outcome-label|info|Rough' >>"$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_quoted_label_is_no_label() {
  # A line that only quotes a label in its message is not the ticket's label:
  # it stops no Smooth ticket and does not hide a Rough one.
  local ok=1 q='2026-10-01T00:00:03Z|IMPLEMENT|note|info|copied |META|outcome-label|info|'
  _setup
  echo "${q}Rough" >>"$_ws/log"
  _am
  [ "$_rc" = 0 ] && _merged || ok=0
  _teardown
  _setup
  {
    echo '2026-10-01T00:00:02Z|META|outcome-label|info|Rough'
    echo "${q}Smooth"
  } >>"$_ws/log"
  _am
  [ "$_rc" = 3 ] && ! _merged && printf '%s' "$_out" | grep -q 'outcome=Rough' || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_no_pr_number_skips() {
  _setup
  echo '2026-10-01T00:00:00Z|META|outcome-label|info|Smooth' >"$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! grep -q '^pr ' "$_ws/gh.calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_integration_pr_guarded() {
  _setup
  _stub_gh 'epic/thing' 0 0
  _am --integration-branch epic/thing
  local ok=1
  [ "$_rc" = 3 ] && ! _merged && grep -q 'INTEGRATION_PR_GUARD' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_ticket_pr_targeting_epic_still_merges() {
  _setup
  _stub_gh 'feat/cre-2' 0 0
  _am --integration-branch epic/thing
  local ok=1
  [ "$_rc" = 0 ] && _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_gh_view_failure_fails_closed() {
  _setup
  _stub_gh '' 1 0
  _am --integration-branch epic/thing
  local ok=1
  [ "$_rc" = 3 ] && ! _merged && grep -q 'PR_HEAD_UNREADABLE' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_gh_merge_failure_is_soft_rc4() {
  _setup
  _stub_gh 'feat/cre-2' 0 1
  _am
  local ok=1
  [ "$_rc" = 4 ] && grep -q '^AUTO_MERGE=failed' <<<"$_out" &&
    ! grep -q '|pr-auto-merge|done|' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_repo_scoped_from_pr_created() {
  _setup
  echo '2026-10-01T00:00:00Z|META|pr-created|info|{"pr":12,"url":"https://github.com/acme/app/pull/12","repo":"acme/app"}' >>"$_ws/log"
  _am --integration-branch epic/thing
  local ok=1
  [ "$_rc" = 0 ] && grep -q '^pr view 12 --repo acme/app' "$_ws/gh.calls" &&
    grep -q '^pr merge 12 --repo acme/app' "$_ws/gh.calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_dry_run_never_merges() {
  _setup
  _am --dry-run
  local ok=1
  [ "$_rc" = 0 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── Track 0.1: merge identity (seam audit) ───────────────────────────────────
# The PR number comes from an agent-written log line, so it must be exactly a
# number, and the PR's head ref must be the ticket's recorded branch
# (META|branch-context ticket=). Anything else refuses to merge.

# Must-fail: prose on the checkout-pr line used to yield its first number.
test_non_numeric_pr_number_refuses() {
  _setup
  echo '2026-10-01T00:00:02Z|PR-REVIEW|checkout-pr|done|12 (see also #34)' >>"$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! grep -q '^pr ' "$_ws/gh.calls" &&
    grep -q '|META|pr-auto-merge|skip|PR_NUMBER_INVALID' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Must-pass: a leading # is tolerated.
test_hash_prefixed_pr_number_merges() {
  _setup
  echo '2026-10-01T00:00:02Z|PR-REVIEW|checkout-pr|done|#12' >>"$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 0 ] && _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Must-fail: the PR's head is not the ticket branch (another ticket's PR).
test_head_ref_mismatch_refuses() {
  _setup
  _stub_gh 'feat/cre-9-other' 0 0
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged &&
    grep -q '|META|pr-auto-merge|skip|PR_HEAD_MISMATCH' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Must-fail: no recorded ticket branch → nothing to compare against.
test_no_ticket_branch_refuses() {
  _setup
  grep -v 'branch-context' "$_ws/log" >"$_ws/log.new" && mv "$_ws/log.new" "$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged &&
    grep -q '|META|pr-auto-merge|skip|TICKET_BRANCH_UNRECORDED' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Must-fail: the head ref is read even with no integration branch, and an
# unreadable one never merges.
test_gh_view_failure_without_integration_fails_closed() {
  _setup
  _stub_gh '' 1 0
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged && grep -q 'PR_HEAD_UNREADABLE' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── Track 0.2: the merge needs bash's own PR-REVIEW OK ───────────────────────
# The latest PR-REVIEW|pr-review terminal is what spawn_agent_post wrote from
# the parsed PHASE_RESULT. Anything but done|OK refuses the merge, whatever
# the router model concluded.
test_pr_review_block_refuses() {
  _setup
  echo '2026-10-01T00:00:03Z|PR-REVIEW|pr-review|done|BLOCK — no PHASE_RESULT' >>"$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! grep -q '^pr ' "$_ws/gh.calls" &&
    grep -q '|META|pr-auto-merge|skip|PR_REVIEW_NOT_OK' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_pr_review_warn_refuses() {
  _setup
  echo '2026-10-01T00:00:03Z|PR-REVIEW|pr-review|done|WARN — gaps' >>"$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Must-fail: a done|OK terminal written by anyone (router skipping
# enforcement, an agent) does not merge when the parser's record says BLOCK.
test_ok_terminal_with_block_record_refuses() {
  _setup
  sed -i 's/"claimed_verdict":"PASS"/"claimed_verdict":"BLOCK"/' "$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged && grep -q 'PR_REVIEW_NOT_OK' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Must-fail: a no-diff route never merges (there is no PR of its own).
test_no_diff_route_refuses() {
  _setup
  cat >"$_ws/log" <<'EOF'
2026-10-01T00:00:00Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/cre-2;uat-policy=per-ticket;merge-policy=
2026-10-01T00:00:00Z|META|outcome-label|info|Smooth
2026-10-01T00:00:00Z|IMPLEMENT|implement|waiting|Agent launched
2026-10-01T00:00:00Z|IMPLEMENT|commit-push|skip|no diff
2026-10-01T00:00:01Z|PR-REVIEW|pr-review|waiting|Agent launched — Review the PR
2026-10-01T00:00:01Z|PR-REVIEW|pr-review|done|N/A — no PR
2026-10-01T00:00:02Z|META|phase-route-anchor|info|PR-REVIEW attempt=1
2026-10-01T00:00:02Z|META|phase-result|info|{"phase":"PR-REVIEW","claimed_verdict":"UNKNOWN","parse_status":"absent"}
2026-10-01T00:00:02Z|PR-REVIEW|pr-review|done|OK — no diff
EOF
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! grep -q '^pr ' "$_ws/gh.calls" && grep -q 'PR_REVIEW_NOT_OK' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_no_pr_review_terminal_refuses() {
  _setup
  grep -v '|PR-REVIEW|pr-review|' "$_ws/log" >"$_ws/log.new" && mv "$_ws/log.new" "$_ws/log"
  _am
  local ok=1
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_usage_rc2() {
  local rc=0
  bash "$AM" CRE-2 >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ]
}

# The router must delegate to the script — no inline `gh pr merge` left in the
# Auto-merge logic section of ticket-auto/SKILL.md.
test_router_delegates_to_script() {
  local section
  section=$(awk '/^### Auto-merge logic/{f=1;next} f&&/^### /{exit} f' "$PLUGIN_DIR/skills/ticket-auto/SKILL.md")
  grep -q 'auto-merge.sh' <<<"$section" && ! grep -q 'gh pr merge "\$_pr_num"' <<<"$section"
}

# ── epic children (auto-mode-epic-child-merge, design D4) ───────────────────
# _epic_setup [<pr view json|fail>] [<default branch>] — the epic manifest
# (EPIC-1, branch epic/x, Merge Policy manual) under $_ws/root, a complex
# ticket's log in auto mode with outcome Hard and branch-context
# base=epic/x;integration=epic/x, and a gh that answers the rule's reads.
_EPIC_OID=4444444444444444444444444444444444444444
# _v <base> <head> [<isCrossRepository>] — a pull request view of the rule.
_v() {
  printf '{"baseRefName":"%s","headRefName":"%s","headRefOid":"%s","isCrossRepository":%s}' \
    "$1" "$2" "$_EPIC_OID" "${3:-false}"
}

_epic_setup() {
  local view="${1:-}" dflt="${2:-main}"
  [ -n "$view" ] || view=$(_v epic/x feat/cre-2)
  _setup
  mkdir -p "$_ws/root/.ticket-auto/initiatives/EPIC-1/epic"
  printf '{"branch":"epic/x","merge_policy":"manual","uat_policy":"epic","children":["CRE-2"]}\n' \
    >"$_ws/root/.ticket-auto/initiatives/EPIC-1/epic/manifest.json"
  sed -i -e 's/base=develop;integration=;source=default;ticket=feat\/cre-2;uat-policy=per-ticket;merge-policy=/base=epic\/x;integration=epic\/x;source=epic-directive;ticket=feat\/cre-2;uat-policy=epic;merge-policy=manual/' \
    -e 's/|META|outcome-label|info|Smooth/|META|outcome-label|info|Hard/' \
    -e "s/|META|pr-reviewed|info|acme\/app#12 $_OID develop\$/|META|pr-reviewed|info|acme\/app#12 $_EPIC_OID epic\/x/" "$_ws/log"
  sed -i '1i 2026-10-01T00:00:00Z|META|autonomy|info|auto' "$_ws/log"
  printf '%s\n' "$view" >"$_ws/view.json"
  # CI: green by default; _epic_checks sets another answer.
  echo '[{"name":"ci","state":"SUCCESS","bucket":"pass"}]' >"$_ws/checks.out"
  echo 0 >"$_ws/checks.rc"
  cat >"$_ws/bin/gh" <<GHSTUB
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh.calls"
case "\$1 \$2" in
"pr view")
  case "\$*" in
  *baseRefName,headRefName*) [ "\$(cat "$_ws/view.json")" != fail ] || exit 1; cat "$_ws/view.json" ;;
  *headRefOid,baseRefName*)
    # The fresh read of head and base together (_am_still_bound);
    # base.now, when present, is a base changed after the review.
    b=\$(jq -r .baseRefName "$_ws/view.json")
    [ ! -f "$_ws/base.now" ] || b=\$(cat "$_ws/base.now")
    echo "$_EPIC_OID \$b"
    ;;
  *) echo feat/cre-2 ;;
  esac
  ;;
"repo view") echo '{"defaultBranchRef":{"name":"$dflt"}}' ;;
"pr checks") cat "$_ws/checks.out"; exit "\$(cat "$_ws/checks.rc")" ;;
"pr merge")
  # GitHub's rule for --match-head-commit: refused when the head moved.
  if [ -f "$_ws/head.now" ]; then
    case " \$* " in *" --match-head-commit \$(cat "$_ws/head.now") "*) ;; *) exit 1 ;; esac
  fi
  exit 0
  ;;
esac
exit 0
GHSTUB
  chmod +x "$_ws/bin/gh"
}

_am_epic() {
  _rc=0
  _out=$(PATH="$_ws/bin:$PATH" AUTONOMY="" MERGE_POLICY="" INTEGRATION_BRANCH="" COMPLEXITY="" REPOS_ROOT="$_ws/root" \
    bash "$AM" --env-file "$_ws/env.sh" --autonomy auto --complexity complex --merge-policy manual \
    --integration-branch epic/x "$@" CRE-2 "$_ws/log" 2>/dev/null) || _rc=$?
}

# A complex child that ended Hard, Merge Policy manual: merged into epic/x,
# with the record line, and the head comes from the rule's one read.
test_epic_child_hard_merges() {
  _epic_setup
  _am_epic
  local ok=1
  [ "$_rc" = 0 ] && _merged &&
    grep -q '|META|merge-rule|info|epic-child: base=epic/x class=complex outcome=Hard$' "$_ws/log" &&
    grep -q '|META|pr-auto-merge|done|12' "$_ws/log" &&
    [ "$(grep -c '^pr view.*baseRefName,headRefName' "$_ws/gh.calls")" = 1 ] &&
    grep -qx "pr merge 12 --squash --match-head-commit $_EPIC_OID" "$_ws/gh.calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# The same child in semi-auto mode: today's rule (the Merge Policy).
test_epic_child_semi_auto_waits() {
  _epic_setup
  _am_epic --autonomy semi-auto
  local ok=1
  [ "$_rc" = 3 ] && ! _merged && grep -q 'Merge Policy: manual' <<<"$_out" &&
    ! grep -q '|META|merge-rule|' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# GitHub cannot be read: the old rule, and one warning line.
test_epic_child_base_unreadable_waits() {
  _epic_setup fail
  _am_epic
  local ok=1
  [ "$_rc" = 3 ] && ! _merged &&
    [ "$(grep -c '|META|merge-rule|warn|epic-child-unavailable: base-unreadable$' "$_ws/log")" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# The epic's own pull request (head epic/x), a pull request into main, and
# a fork's pull request whose branch has the ticket branch's name: never
# merged, and no warning (each was read fine).
test_epic_integration_and_base_prs_never_merge() {
  local ok=1 view
  for view in "$(_v main epic/x)" "$(_v main feat/cre-2)" "$(_v epic/x feat/cre-2 true)"; do
    _epic_setup "$view"
    _am_epic
    [ "$_rc" = 3 ] && ! _merged && ! grep -q '|META|merge-rule|' "$_ws/log" || ok=0
    _teardown
  done
  # The default branch of the repository is epic/x: the old rule.
  _epic_setup "" epic/x
  _am_epic
  [ "$_rc" = 3 ] && ! _merged || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# _epic_checks <rc> <output> — what `gh pr checks` answers.
_epic_checks() {
  echo "$1" >"$_ws/checks.rc"
  printf '%s\n' "$2" >"$_ws/checks.out"
}

# CI by Step 6b's rule: red and pending never merge, an unreadable answer
# never merges, and "no checks reported" merges (as in Step 6b).
test_epic_child_ci_rule() {
  local ok=1
  _epic_setup
  _epic_checks 0 '[{"name":"ci","state":"FAILURE","bucket":"fail"}]'
  _am_epic
  [ "$_rc" = 3 ] && ! _merged && grep -q '|META|pr-auto-merge|skip|EPIC_CHECKS_FAILING' "$_ws/log" &&
    ! grep -q '|META|merge-rule|info|' "$_ws/log" || {
    echo "  ci red: rc=$_rc" >&2
    ok=0
  }
  _teardown
  _epic_setup
  _epic_checks 0 '[{"name":"ci","state":"PENDING","bucket":"pending"}]'
  _am_epic
  [ "$_rc" = 3 ] && ! _merged && grep -q '|META|pr-auto-merge|skip|CHECKS_PENDING' "$_ws/log" || {
    echo "  ci pending: rc=$_rc" >&2
    ok=0
  }
  _teardown
  # gh's own exit 8 (checks pending): not "no checks reported", so no merge.
  _epic_setup
  _epic_checks 8 '[{"name":"ci","state":"PENDING","bucket":"pending"}]'
  _am_epic
  [ "$_rc" = 3 ] && ! _merged && grep -q '|META|pr-auto-merge|skip|CHECKS_PENDING' "$_ws/log" || {
    echo "  ci pending rc 8: rc=$_rc" >&2
    ok=0
  }
  _teardown
  _epic_setup
  _epic_checks 1 'could not connect'
  _am_epic
  [ "$_rc" = 3 ] && ! _merged && grep -q '|META|pr-auto-merge|skip|EPIC_CHECKS_UNREADABLE' "$_ws/log" || {
    echo "  ci unreadable: rc=$_rc" >&2
    ok=0
  }
  _teardown
  _epic_setup
  _epic_checks 1 "no checks reported on the 'feat/cre-2' branch"
  _am_epic
  [ "$_rc" = 0 ] && _merged && grep -q '|META|merge-rule|info|epic-child:' "$_ws/log" || {
    echo "  ci none: rc=$_rc" >&2
    ok=0
  }
  _teardown
  [ "$ok" = 1 ]
}

# A head pushed after the rule's check: GitHub refuses --match-head-commit,
# nothing is merged and no record line is written.
test_epic_child_moved_head_not_merged() {
  local ok=1
  _epic_setup
  echo 5555555555555555555555555555555555555555 >"$_ws/head.now"
  _am_epic
  [ "$_rc" = 4 ] && grep -q "^pr merge 12 --squash --match-head-commit $_EPIC_OID\$" "$_ws/gh.calls" &&
    ! grep -q '|META|merge-rule|info|' "$_ws/log" && ! grep -q '|META|pr-auto-merge|done|' "$_ws/log" || ok=0
  _teardown
  # No head commit in GitHub's answer: the rule does not hold, no merge.
  _epic_setup '{"baseRefName":"epic/x","headRefName":"feat/cre-2","isCrossRepository":false}'
  _am_epic
  [ "$_rc" = 3 ] && ! _merged && grep -q 'epic-child-unavailable: base-unreadable' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Step 6b blocked the merge (for example on its conflict-marker scan): this
# path does not merge over it.
test_epic_child_blocked_merge_decision_not_merged() {
  local ok=1
  _epic_setup
  echo '2026-10-01T00:00:03Z|PR-REVIEW|merge-decision|done|blocked: conflict markers' >>"$_ws/log"
  _am_epic
  [ "$_rc" = 3 ] && ! _merged && grep -q '|META|pr-auto-merge|skip|EPIC_MERGE_BLOCKED' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── The reviewed commit (merge-at-reviewed-commit, D4 and D5) ─────────────
# _rv_log <commit> — the review run records <commit> on develop.
_rv_log() {
  sed -i '/|PR-REVIEW|pr-review|waiting|/a 2026-10-01T00:00:01Z|PR-REVIEW|find-pr|start|Finding PR\n2026-10-01T00:00:01Z|META|pr-reviewed|info|acme/app#12 '"$1"' develop' "$_ws/log"
}
test_reviewed_commit_merges_bound_and_never_auto() {
  _setup
  _rv_log "$_OID"
  _am
  local ok=1
  [ "$_rc" = 0 ] && grep -qx "pr merge 12 --squash --match-head-commit $_OID" "$_ws/gh.calls" &&
    ! grep -q -- '--auto' "$_ws/gh.calls" && ! grep -q 'reviewed-commit-unrecorded' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_moved_head_is_exit_5_and_no_merge() {
  _setup
  _rv_log 2222222222222222222222222222222222222222
  _am
  local ok=1
  [ "$_rc" = 5 ] && ! _merged &&
    grep -q '|META|pr-auto-merge|skip|REVIEWED_HEAD_MOVED: PR 12 head 111111111111 is not the reviewed commit 222222222222 on develop, not auto-merging$' "$_ws/log" || ok=0
  _teardown
  _setup
  sed -i '/|PR-REVIEW|pr-review|waiting|/a 2026-10-01T00:00:01Z|PR-REVIEW|find-pr|start|Finding PR\n2026-10-01T00:00:01Z|META|pr-reviewed|info|acme/app#12 '"$_OID"' main' "$_ws/log"
  _am
  [ "$_rc" = 5 ] && ! _merged && grep -q '|skip|REVIEWED_BASE_MOVED: ' "$_ws/log" || ok=0
  _teardown
  # A record of an earlier review run only: no record that counts.
  _setup
  sed -i '1i 2026-09-01T00:00:00Z|PR-REVIEW|find-pr|start|Finding PR\n2026-09-01T00:00:00Z|META|pr-reviewed|info|acme/app#12 '"$_OID"' develop\n2026-09-01T00:00:00Z|PR-REVIEW|pr-review|done|WARN — changes' "$_ws/log"
  _rv_log ""
  sed -i '/|META|pr-reviewed|info|acme\/app#12  develop$/d' "$_ws/log"
  _am
  [ "$_rc" = 5 ] && ! _merged && grep -q '|skip|REVIEWED_COMMIT_UNRECORDED: ' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
# A log with no record that counts (task 6.8, 0.230.0): exit 5, back to
# review, no merge, whatever pipeline version made the review run (one
# before 0.226.0 too, or one that cannot be read).
test_no_record_is_exit_5() {
  local ok=1 edit
  for edit in \
    's/"ticket_auto":"0.225.0"/"ticket_auto":"0.225.0"/' \
    's/"ticket_auto":"0.225.0"/"ticket_auto":"0.226.0"/' \
    's/"ticket_auto":"0.225.0"/"ticket_auto":null/' \
    '/|META|version|info|/d' \
    '/|PR-REVIEW|find-pr|start|/i 2026-10-01T00:00:01Z|META|version-change|warn|0.225.0 -> 0.226.0'; do
    _setup
    sed -i -e '/|META|pr-reviewed|info|/d' -e "$edit" "$_ws/log"
    _am
    if ! { [ "$_rc" = 5 ] && ! _merged && grep -q '|skip|REVIEWED_COMMIT_UNRECORDED: ' "$_ws/log" &&
      ! grep -q 'reviewed-commit-unrecorded' "$_ws/log"; }; then
      echo "  $edit: rc $_rc" >&2
      ok=0
    fi
    _teardown
  done
  [ "$ok" = 1 ]
}
# Checks that still run: read again until the wait ends (CHECKS_PENDING);
# a head that moved during the wait is exit 5; failed checks skip.
test_checks_wait_and_head_moves() {
  local ok=1
  _setup
  sed -i 's/^"pr checks") echo .\[\]. ;;$/"pr checks") echo '"'"'[{"name":"ci","bucket":"pending"}]'"'"'; exit 8 ;;/' "$_ws/bin/gh"
  _am
  [ "$_rc" = 3 ] && ! _merged && grep -q '|skip|CHECKS_PENDING: PR 12 checks are still running after 0s' "$_ws/log" || ok=0
  _teardown
  _setup
  sed -i 's/^"pr checks") echo .\[\]. ;;$/"pr checks") echo '"'"'[{"name":"ci","bucket":"fail"}]'"'"'; exit 1 ;;/' "$_ws/bin/gh"
  _am
  [ "$_rc" = 3 ] && ! _merged && grep -q '|skip|CHECKS_FAILING: ' "$_ws/log" || ok=0
  _teardown
  # A wait of one step: the head moved meanwhile.
  _setup
  sed -i 's/^"pr checks") echo .\[\]. ;;$/"pr checks") echo '"'"'[{"name":"ci","bucket":"pending"}]'"'"' ;;/' "$_ws/bin/gh"
  sed -i "s/^  \*headRefOid\*) echo '$_OID develop' ;;\$/  *headRefOid*) echo '3333333333333333333333333333333333333333 develop' ;;/" "$_ws/bin/gh"
  _rc=0
  _out=$(PATH="$_ws/bin:$PATH" AUTONOMY="" MERGE_POLICY="" INTEGRATION_BRANCH="" COMPLEXITY="" AUTO_MERGE_CHECKS_WAIT_SEC=1 \
    bash "$AM" --env-file "$_ws/env.sh" --autonomy auto --complexity simple CRE-2 "$_ws/log" 2>/dev/null) || _rc=$?
  [ "$_rc" = 5 ] && ! _merged && grep -q '|skip|REVIEWED_HEAD_MOVED: PR 12 head 333333333333' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A base changed after step 5a validated it (security review, TOCTOU): the
# fresh read right before the merge sees it, exit 5, no merge. An epic
# child retargeted away from the epic branch the same way.
test_base_moved_before_merge_is_exit_5() {
  local ok=1
  _setup
  _rv_log "$_OID"
  sed -i "s/^  \*headRefOid\*) echo '$_OID develop' ;;\$/  *headRefOid*) echo '$_OID main' ;;/" "$_ws/bin/gh"
  _rc=0
  _out=$(PATH="$_ws/bin:$PATH" AUTONOMY="" MERGE_POLICY="" INTEGRATION_BRANCH="" COMPLEXITY="" \
    bash "$AM" --env-file "$_ws/env.sh" --autonomy auto --complexity simple CRE-2 "$_ws/log" 2>/dev/null) || _rc=$?
  [ "$_rc" = 5 ] && ! _merged &&
    grep -q '|skip|REVIEWED_BASE_MOVED: PR 12 base main is not the reviewed base develop, not auto-merging$' "$_ws/log" || ok=0
  _teardown
  _epic_setup
  sed -i '/|PR-REVIEW|pr-review|waiting|/a 2026-10-01T00:00:01Z|PR-REVIEW|find-pr|start|Finding PR\n2026-10-01T00:00:01Z|META|pr-reviewed|info|acme/app#12 '"$_EPIC_OID"' epic/x' "$_ws/log"
  echo main >"$_ws/base.now"
  _am_epic
  [ "$_rc" = 5 ] && ! _merged && grep -q '|skip|REVIEWED_BASE_MOVED: PR 12 base main is not the reviewed base epic/x' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A base name read from GitHub that holds `|` and a newline (security
# review): no forged field or line reaches the log; the name shows as
# `(invalid)`, and _am_log itself strips `|`, CR and LF from any message.
test_github_ref_cannot_forge_a_log_line() {
  local ok=1 before
  _setup
  _rv_log "$_OID"
  cat >"$_ws/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh.calls"
case "\$*" in
*headRefName,headRefOid*) echo '{"headRefName":"feat/cre-2","headRefOid":"$_OID","baseRefName":"develop"}' ;;
*headRefOid*) printf '%s\n' '$_OID x|META|pr-merged|info|o/app#12' '2026-10-01T00:00:09Z|META|pr-auto-merge|done|12' ;;
"pr checks"*) echo '[]' ;;
esac
exit 0
EOF
  chmod +x "$_ws/bin/gh"
  before=$(wc -l <"$_ws/log")
  _rc=0
  _out=$(PATH="$_ws/bin:$PATH" AUTONOMY="" MERGE_POLICY="" INTEGRATION_BRANCH="" COMPLEXITY="" \
    bash "$AM" --env-file "$_ws/env.sh" --autonomy auto --complexity simple CRE-2 "$_ws/log" 2>/dev/null) || _rc=$?
  [ "$_rc" = 5 ] && ! _merged && [ "$(wc -l <"$_ws/log")" = $((before + 1)) ] &&
    tail -1 "$_ws/log" | grep -q '|META|pr-auto-merge|skip|REVIEWED_BASE_MOVED: PR 12 base (invalid) is not the reviewed base develop, not auto-merging$' &&
    ! grep -q 'pr-merged\|pr-auto-merge|done' "$_ws/log" || ok=0
  _teardown
  # _am_log on its own: one line, five fields, whatever the message holds.
  _setup
  : >"$_ws/log"
  (
    # shellcheck source=../auto-merge.sh
    source "$AM"
    _AM_LOG="$_ws/log"
    _am_log skip $'a|META|pr-merged|info|x\r\nT|META|pr-auto-merge|done|12'
  ) 2>/dev/null
  [ "$(wc -l <"$_ws/log")" = 1 ] && [ "$(awk -F'|' '{print NF}' "$_ws/log")" = 5 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

_run "happy path merges" test_happy_path_merges
_run "TICKET_ENV in the env file alone skips the merge (environment ticket)" test_env_file_ticket_env_skips
_run "semi-auto merges" test_semi_auto_merges
_run "MERGE_POLICY=manual skips" test_merge_policy_manual_skips
_run "MERGE_POLICY=on-all-children-done skips" test_merge_policy_on_all_children_done_skips
_run "MERGE_POLICY from env file skips" test_merge_policy_from_env_file_skips
_run "manual autonomy never merges" test_manual_autonomy_never_merges
_run "unset autonomy never merges" test_unset_autonomy_never_merges
_run "complex in semi-auto skips" test_complex_skips
_run "complex + auto + Smooth merges" test_complex_auto_smooth_merges
_run "complex + auto + Rough, Hard or no label skips" test_complex_auto_rough_skips
_run "complex + --autonomy auto with no mode in the log skips" test_complex_auto_flag_without_recorded_mode_skips
_run "complex + a forged auto line skips" test_complex_forged_auto_line_skips
_run "unknown complexity skips" test_unknown_complexity_skips
_run "a recorded manual mode beats --autonomy auto" test_recorded_manual_mode_beats_auto_flag
_run "simple merges with auto and semi-auto recorded" test_simple_merges_in_both_recorded_modes
_run "Rough outcome skips" test_rough_outcome_skips
_run "a quoted label is no label" test_quoted_label_is_no_label
_run "no PR number skips" test_no_pr_number_skips
_run "integration PR guarded" test_integration_pr_guarded
_run "ticket PR targeting epic merges" test_ticket_pr_targeting_epic_still_merges
_run "gh pr view failure fails closed" test_gh_view_failure_fails_closed
_run "gh pr merge failure is soft rc 4" test_gh_merge_failure_is_soft_rc4
_run "repo scoped from META|pr-created" test_repo_scoped_from_pr_created
_run "dry-run never merges" test_dry_run_never_merges
_run "non-numeric PR number refuses" test_non_numeric_pr_number_refuses
_run "#-prefixed PR number merges" test_hash_prefixed_pr_number_merges
_run "head ref != ticket branch refuses" test_head_ref_mismatch_refuses
_run "no recorded ticket branch refuses" test_no_ticket_branch_refuses
_run "unreadable head ref without integration branch refuses" test_gh_view_failure_without_integration_fails_closed
_run "PR-REVIEW BLOCK terminal refuses" test_pr_review_block_refuses
_run "PR-REVIEW WARN terminal refuses" test_pr_review_warn_refuses
_run "no PR-REVIEW terminal refuses" test_no_pr_review_terminal_refuses
_run "done|OK terminal with a BLOCK record refuses" test_ok_terminal_with_block_record_refuses
_run "no-diff route refuses" test_no_diff_route_refuses
_run "usage error rc 2" test_usage_rc2
_run "router delegates to auto-merge.sh" test_router_delegates_to_script

_run "epic child: complex Hard merges into its epic branch" test_epic_child_hard_merges
_run "epic child: semi-auto keeps the Merge Policy" test_epic_child_semi_auto_waits
_run "epic child: unreadable base waits, one warning" test_epic_child_base_unreadable_waits
_run "epic child: integration and base pull requests never merge" test_epic_integration_and_base_prs_never_merge
_run "epic child: CI red, pending, unreadable and none" test_epic_child_ci_rule
_run "epic child: a moved head is not merged" test_epic_child_moved_head_not_merged
_run "epic child: a blocked merge decision is not merged over" test_epic_child_blocked_merge_decision_not_merged
_run "reviewed commit: merge bound, never --auto" test_reviewed_commit_merges_bound_and_never_auto
_run "reviewed commit: moved head, base, earlier record are exit 5" test_moved_head_is_exit_5_and_no_merge
_run "reviewed commit: no record is exit 5, any version" test_no_record_is_exit_5
_run "checks: pending waits, failing skips, moved head exit 5" test_checks_wait_and_head_moves
_run "reviewed commit: a base moved before the merge is exit 5" test_base_moved_before_merge_is_exit_5
_run "a GitHub ref cannot forge a log line" test_github_ref_cannot_forge_a_log_line
echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
