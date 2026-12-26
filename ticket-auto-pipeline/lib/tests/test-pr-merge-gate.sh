#!/usr/bin/env bash
# test-pr-merge-gate.sh — unit tests for lib/pr-merge-gate.sh, the
# ticket-pr-review Step 6b merge gate (skill-deterministic-extraction 2).
#
# Expected log lines and user messages are fixtures lifted from the
# pre-extraction SKILL.md (fixtures/pr-review/merge-gate-*), never regenerated
# from the script; timestamps are masked. `gh` is stubbed via PATH and every
# call recorded to $_ws/gh.calls, so a test can prove no merge call was made.
# Also carries the behavioural replacements for the Step 6b prose-grep tests
# that lived in test-pipeline-phases.sh (#365 checks schema, checkless PR,
# fail-closed checks command, bucket evaluation, #412 shared merge rule).
# Usage: bash test-pr-merge-gate.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
PMG="$LIB_DIR/pr-merge-gate.sh"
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

unset LOG_FILE TAP_LOG HB_LOG_FILE AUTONOMY MERGE_POLICY UAT_POLICY COMPLEXITY TICKET_DIR REPOS_ROOT
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR
# auto-merge.sh reads CI once (no wait for running checks) in these tests.
export AUTO_MERGE_CHECKS_WAIT_SEC=0

_ws=""
# The head commit every stub answers; _setup sets it to the worktree's head.
_OID=""
# _setup [conflict] — temp workspace, a worktree whose origin/main...origin/feat
# diff is clean (or carries a real conflict block), and a default gh stub.
_setup() {
  _ws=$(mktemp -d)
  mkdir -p "$_ws/bin" "$_ws/wt"
  : >"$_ws/gh.calls"
  (
    cd "$_ws/wt"
    git init -q -b main .
    git config user.email t@t && git config user.name t
    mkdir -p src && echo base >src/a.txt
    git add . && git commit -qm base
    git update-ref refs/remotes/origin/main HEAD
    git switch -qc feat
    if [ "${1:-}" = conflict ]; then
      printf '<<<<<<< HEAD\nx\n=======\ny\n>>>>>>> b\n' >src/a.txt
    else
      printf 'Title\n=======\n' >src/a.txt
    fi
    git commit -qam change
    git update-ref refs/remotes/origin/feat HEAD
  ) >/dev/null 2>&1
  # The head every stub answers is the worktree's own head commit (the scan
  # reads that commit), and the review run recorded it
  # (merge-at-reviewed-commit); _masked_log leaves these lines out.
  _OID=$(git -C "$_ws/wt" rev-parse refs/remotes/origin/feat)
  printf '%s\n' '2026-10-01T00:00:00Z|PR-REVIEW|find-pr|start|Finding PR' \
    "2026-10-01T00:00:00Z|META|pr-reviewed|info|acme/app#12 $_OID main" >"$_ws/log"
  _stub_gh 0 '[]' 0
}
_teardown() {
  rm -rf "$_ws" 2>/dev/null || true
  # Set by _epic_fixture; never carried into the next test.
  _BP_CTX="" _BP_EXTRA=""
  unset _BP_REVIEWED _BP_REVIEWED_EARLY _BP_SET_MOVED _BP_VERSION _BP_LIVE_OID _BP_LIVE_BASE
}

# _stub_gh <checks_rc> <checks_output> <merge_rc>
_stub_gh() {
  printf '%s' "$2" >"$_ws/checks.out"
  cat >"$_ws/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$_ws/gh.calls"
case "\$1 \$2" in
"pr checks") cat "$_ws/checks.out"; exit $1 ;;
"pr view")
  case "\$*" in
  *mergeStateStatus*) echo '{"mergeStateStatus":"CLEAN","headRefOid":"1111111111111111111111111111111111111111","baseRefName":"main"}' ;;
  *baseRefName*) echo '{"state":"OPEN","baseRefName":"main","headRefName":"feat","headRefOid":"$_OID","isCrossRepository":false}' ;;
  *headRefOid*) echo '$_OID main' ;;
  *) echo feat ;;
  esac
  exit 0
  ;;
esac
case "\$*" in
*"/merge -X PUT"*) exit $3 ;;
esac
exit 0
EOF
  chmod +x "$_ws/bin/gh"
}

_rc=0
_out=""
_pmg() {
  _rc=0
  # Complexity defaults to simple (#903); _COMPLEXITY= / _REPOS_ROOT override.
  # The cwd is the temp workspace, so no stray ticket dir is ever found.
  _out=$(cd "$_ws" && PATH="$_ws/bin:$PATH" AUTONOMY="${_AUTONOMY-auto}" MERGE_POLICY="${_BP_MERGE_POLICY-}" \
    COMPLEXITY="${_COMPLEXITY-simple}" REPOS_ROOT="${_REPOS_ROOT-}" TICKET_DIR="" \
    bash "$PMG" --log-file "$_ws/log" --repo acme/app --pr 12 --base main --head feat \
    --worktree "$_ws/wt" "$@" TEST-7 2>/dev/null) || _rc=$?
}

_masked_log() { grep -v -e '|PR-REVIEW|find-pr|' -e '|META|pr-reviewed|' "$_ws/log" | sed -E 's/^[^|]+\|/TS|/'; }
_log_is() { diff <(_masked_log) "$FX/$1" >/dev/null; }
# The message is everything after the first blank line of stdout.
_msg_is() { diff <(sed '1,/^$/d' <<<"$_out") "$FX/$1" >/dev/null; }
_merge_called() { grep -q '/merge -X PUT' "$_ws/gh.calls"; }
_comment_posted() { grep -q 'repos/acme/app/issues/12/comments' "$_ws/gh.calls"; }

# ── fixture parity ──────────────────────────────────────────────────────────

test_human_merge_skips_without_gh_checks() {
  _setup
  _AUTONOMY=manual _pmg
  local ok=1
  [ "$_rc" = 3 ] && _log_is merge-gate-human.log && _msg_is merge-gate-human.msg &&
    ! grep -q 'pr checks' "$_ws/gh.calls" && ! _merge_called && _comment_posted || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_checks_command_failure_blocks() {
  _setup
  _stub_gh 1 'error connecting to api.github.com' 0
  _pmg
  local ok=1
  [ "$_rc" = 3 ] && _log_is merge-gate-checks-failed.log &&
    _msg_is merge-gate-checks-failed.msg && ! _merge_called && _comment_posted || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_failing_checks_block_with_state_bucket_table() {
  _setup
  _stub_gh 0 '[{"name":"build","state":"SUCCESS","bucket":"pass"},{"name":"test","state":"FAILURE","bucket":"fail"},{"name":"lint","state":"IN_PROGRESS","bucket":"pending"}]' 0
  _pmg
  local ok=1
  [ "$_rc" = 3 ] && _log_is merge-gate-failing-checks.log &&
    _msg_is merge-gate-failing-checks.msg && ! _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_conflict_markers_block() {
  _setup conflict
  _pmg
  local ok=1
  [ "$_rc" = 3 ] && _log_is merge-gate-conflict.log && _msg_is merge-gate-conflict.msg &&
    ! _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_green_checks_merge_via_rest() {
  _setup
  _stub_gh 0 '[{"name":"build","state":"SUCCESS","bucket":"pass"},{"name":"e2e","state":"SKIPPED","bucket":"skipping"}]' 0
  _pmg
  local ok=1
  [ "$_rc" = 0 ] && _log_is merge-gate-merged.log &&
    grep -qx "api repos/acme/app/pulls/12/merge -X PUT -f merge_method=squash -f sha=$_OID" "$_ws/gh.calls" &&
    grep -q '^MERGE_RESULT=merged' <<<"$_out" && ! grep -q 'pr merge' "$_ws/gh.calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_merge_call_failure_logs_fail() {
  _setup
  _stub_gh 0 '[]' 1
  _pmg
  local ok=1
  [ "$_rc" = 4 ] && _log_is merge-gate-merge-failed.log && grep -q '^MERGE_RESULT=failed' <<<"$_out" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_skip_flags_make_no_gh_call() {
  _setup
  local ok=1
  _pmg --skip gate-blocked
  [ "$_rc" = 3 ] && _log_is merge-gate-gate-blocked.log && [ ! -s "$_ws/gh.calls" ] || ok=0
  : >"$_ws/log"
  _pmg --skip skipped
  [ "$_rc" = 3 ] && _log_is merge-gate-skipped.log && [ ! -s "$_ws/gh.calls" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── #365: checks JSON schema, checkless PR, fail closed ────────────────────

test_checks_requests_real_json_fields() {
  _setup
  _pmg
  local ok=1
  grep -qx 'pr checks 12 --repo acme/app --json name,state,bucket' "$_ws/gh.calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_no_checks_reported_is_not_blocked() {
  _setup
  _stub_gh 8 "no checks reported on the 'feat' branch" 0
  _pmg
  local ok=1
  [ "$_rc" = 0 ] && _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_empty_checks_array_merges() {
  _setup
  _pmg
  local ok=1
  [ "$_rc" = 0 ] && _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_unparseable_checks_output_blocks() {
  _setup
  local ok=1 out
  for out in 'not json at all' '{"name":"x"}' '"a string"'; do
    _stub_gh 0 "$out" 0
    : >"$_ws/gh.calls"
    _pmg
    [ "$_rc" = 3 ] && ! _merge_called && grep -q 'blocked: checks command failed' "$_ws/log" || ok=0
  done
  _teardown
  [ "$ok" = 1 ]
}

test_cancel_and_unknown_buckets_block() {
  _setup
  local ok=1 b
  for b in cancel '' weird; do
    _stub_gh 0 "[{\"name\":\"c\",\"state\":\"X\",\"bucket\":\"$b\"}]" 0
    : >"$_ws/gh.calls"
    _pmg
    [ "$_rc" = 3 ] && ! _merge_called || ok=0
  done
  _stub_gh 0 '[{"name":"c","state":"X"}]' 0
  : >"$_ws/gh.calls"
  _pmg
  [ "$_rc" = 3 ] && ! _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_failed_git_diff_blocks() {
  _setup
  rm -rf "$_ws/wt/.git"
  _pmg
  local ok=1
  [ "$_rc" = 3 ] && ! _merge_called && grep -q 'blocked: conflict markers' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── #412: one merge-authorization rule ─────────────────────────────────────

test_epic_merge_policy_blocks() {
  _setup
  local ok=1
  _out=$(PATH="$_ws/bin:$PATH" AUTONOMY=auto MERGE_POLICY=manual \
    bash "$PMG" --log-file "$_ws/log" --repo acme/app --pr 12 --base main --head feat \
    --worktree "$_ws/wt" TEST-7 2>/dev/null) || _rc=$?
  [ "$_rc" = 3 ] && ! _merge_called &&
    grep -q 'merge-decision|done|skipped: epic Branch Directive Merge Policy: manual requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── #903: a complex ticket is never merged by the review agent ─────────────

# _notes <score> — a ticket workspace under $_ws/root whose notes.md carries
# the appraisal's ## Complexity block.
_notes() {
  mkdir -p "$_ws/root/TEST-7--fix-thing"
  printf '# Notes\n\n## Complexity\n**Score:** %s\n**Weighted:** 3\n' "$1" \
    >"$_ws/root/TEST-7--fix-thing/notes.md"
}

# _mlog <mode> <outcome> — the ticket's log records this mode and outcome
# label (either may be empty: no such line).
_mlog() {
  [ -z "$1" ] || echo "2026-10-01T00:00:00Z|META|autonomy|info|$1" >>"$_ws/log"
  [ -z "$2" ] || echo "2026-10-01T00:00:01Z|META|outcome-label|info|$2" >>"$_ws/log"
}
_PMG_COMPLEX='merge-decision|done|skipped: complex ticket (no merge policy) requires human merge'

# Re-scoped to semi-auto (auto-mode-no-complexity-hold), assertion unchanged.
test_complex_ticket_no_policy_skips() {
  _setup
  _mlog semi-auto Smooth
  _AUTONOMY=semi-auto _COMPLEXITY=complex _pmg
  local ok=1
  [ "$_rc" = 3 ] && ! _merge_called && ! grep -q 'pr checks' "$_ws/gh.calls" && _comment_posted &&
    grep -q '^MERGE_RESULT=skipped' <<<"$_out" &&
    grep -q 'merge-decision|done|skipped: complex ticket (no merge policy) requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# auto-mode-no-complexity-hold D6: the one complex ticket Step 6b merges.
test_complex_auto_smooth_merges() {
  _setup
  _mlog auto Smooth
  _COMPLEXITY=complex _pmg
  local ok=1
  [ "$_rc" = 0 ] && _merge_called && grep -q 'pr checks' "$_ws/gh.calls" &&
    grep -q '^MERGE_RESULT=merged' <<<"$_out" && grep -q '|PR-REVIEW|merge-decision|done|merged$' "$_ws/log" || ok=0
  _teardown
  # The score read from notes.md, not the environment.
  _setup
  _notes complex
  _mlog auto Smooth
  _COMPLEXITY="" _REPOS_ROOT="$_ws/root" _pmg
  [ "$_rc" = 0 ] && _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_auto_smooth_log_from_environment() {
  # No --log-file: LOG_FILE is the log the gate writes and the one it passes on.
  _setup
  _mlog auto Smooth
  local ok=1 rc=0
  (cd "$_ws" && PATH="$_ws/bin:$PATH" AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=complex \
    REPOS_ROOT="" TICKET_DIR="" LOG_FILE="$_ws/log" bash "$PMG" --repo acme/app --pr 12 \
    --base main --head feat --worktree "$_ws/wt" TEST-7 >/dev/null 2>&1) || rc=$?
  [ "$rc" = 0 ] && _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_auto_smooth_still_needs_green_checks() {
  _setup
  _mlog auto Smooth
  _stub_gh 0 '[{"name":"build","state":"FAILURE","bucket":"fail"}]' 0
  _COMPLEXITY=complex _pmg
  local ok=1
  [ "$_rc" = 3 ] && ! _merge_called && grep -q 'merge-decision|done|blocked: failing checks' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_auto_not_smooth_skips() {
  local ok=1 o
  for o in Rough Hard ""; do
    _setup
    _mlog auto "$o"
    _COMPLEXITY=complex _pmg
    [ "$_rc" = 3 ] && ! _merge_called && ! grep -q 'pr checks' "$_ws/gh.calls" && _comment_posted &&
      grep -qF "$_PMG_COMPLEX" "$_ws/log" || ok=0
    _teardown
  done
  [ "$ok" = 1 ]
}

test_complex_mode_not_auto_skips() {
  local ok=1
  # The log records no mode.
  _setup
  _mlog "" Smooth
  _COMPLEXITY=complex _pmg
  [ "$_rc" = 3 ] && ! _merge_called && grep -qF "$_PMG_COMPLEX" "$_ws/log" || ok=0
  _teardown
  # An empty AUTONOMY with an auto + Smooth log.
  _setup
  _mlog auto Smooth
  _AUTONOMY="" _COMPLEXITY=complex _pmg
  [ "$_rc" = 3 ] && ! _merge_called && grep -qF "$_PMG_COMPLEX" "$_ws/log" || ok=0
  _teardown
  # semi-auto in the variable, auto + Smooth in the log.
  _setup
  _mlog auto Smooth
  _AUTONOMY=semi-auto _COMPLEXITY=complex _pmg
  [ "$_rc" = 3 ] && ! _merge_called && grep -qF "$_PMG_COMPLEX" "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_forged_auto_line_skips() {
  local ok=1
  # A semi-auto ticket, an `auto` line appended, restarted with AUTONOMY=auto.
  _setup
  _mlog semi-auto Smooth
  _mlog auto ""
  _COMPLEXITY=complex _pmg
  [ "$_rc" = 3 ] && ! _merge_called && grep -qF "$_PMG_COMPLEX" "$_ws/log" || ok=0
  _teardown
  # A manual ticket: the mode rule answers, for a simple ticket as well.
  _setup
  _mlog manual Smooth
  _mlog auto ""
  _COMPLEXITY=simple _pmg
  [ "$_rc" = 3 ] && ! _merge_called &&
    grep -q 'merge-decision|done|skipped: pipeline autonomy=manual requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_unknown_complexity_auto_smooth_skips() {
  _setup
  _mlog auto Smooth
  _COMPLEXITY="" _pmg
  local ok=1
  [ "$_rc" = 3 ] && ! _merge_called &&
    grep -q 'skipped: ticket complexity unknown requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_simple_ticket_unchanged_by_recorded_mode() {
  local ok=1 m o
  for m in auto semi-auto; do
    for o in Smooth Rough ""; do
      _setup
      _mlog "$m" "$o"
      _AUTONOMY="$m" _pmg
      [ "$_rc" = 0 ] && _merge_called || ok=0
      _teardown
    done
  done
  [ "$ok" = 1 ]
}

test_complex_from_notes_skips() {
  # The review agent's env file carries no COMPLEXITY: notes.md decides.
  _setup
  _notes complex
  _mlog semi-auto Smooth
  _AUTONOMY=semi-auto _COMPLEXITY="" _REPOS_ROOT="$_ws/root" _pmg
  local ok=1
  [ "$_rc" = 3 ] && ! _merge_called &&
    grep -q 'skipped: complex ticket (no merge policy)' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_complex_notes_beat_simple_env() {
  _setup
  _notes complex
  _mlog semi-auto Smooth
  _AUTONOMY=semi-auto _COMPLEXITY=simple _REPOS_ROOT="$_ws/root" _pmg
  local ok=1
  [ "$_rc" = 3 ] && ! _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_unknown_complexity_skips() {
  _setup
  _COMPLEXITY="" _pmg
  local ok=1
  [ "$_rc" = 3 ] && ! _merge_called &&
    grep -q 'skipped: ticket complexity unknown requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_simple_from_notes_merges() {
  _setup
  _notes simple
  _COMPLEXITY="" _REPOS_ROOT="$_ws/root" _pmg
  local ok=1
  [ "$_rc" = 0 ] && _merge_called && _log_is merge-gate-merged.log || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Both merge paths, same inputs (no Merge Policy, a ticket workspace whose
# notes.md carries the score, one log that records the mode and the outcome):
# the router's auto-merge.sh and the review's pr-merge-gate.sh must give the
# _bp_review_lines [case] — the branch record and the PR review of one
# fixture log. `case` is the table's sixth column (empty: a passed review).
_bp_review_lines() {
  local c="${1:-}" verdict=PASS terminal="OK — Verdict: all requirements addressed"
  [ "$c" = no-branch ] ||
    echo "2026-10-01T00:00:00Z|META|branch-context|info|${_BP_CTX:-base=main;integration=;source=default;ticket=feat;uat-policy=per-ticket;merge-policy=}"
  local pair
  case "$c" in
  multi-repo | epic-multi-repo-one-base) set -- 7:acme/api 12:acme/web ;;
  multi-repo-older) set -- 12:acme/web 7:acme/api ;;
  multi-repo-none) set -- 7:acme/api 9:acme/web ;;
  multi-repo-same-number) set -- 12:acme/api 12:acme/web ;;
  *) set -- ;;
  esac
  # A record of an earlier review run (the `earlier-review` value).
  [ -z "${_BP_REVIEWED_EARLY:-}" ] || echo "2026-10-01T00:00:00Z|META|pr-reviewed|info|$_BP_REVIEWED_EARLY"
  # The version of the pipeline that ran the review (`none-old`/`none-new`).
  [ -z "${_BP_VERSION:-}" ] || echo "2026-10-01T00:00:00Z|META|version|info|{\"ticket_auto\":\"$_BP_VERSION\"}"
  # The review run (reviewed_commit): Step 3's line, then the records.
  echo '2026-10-01T00:00:01Z|PR-REVIEW|find-pr|start|Finding PR'
  local sha
  for pair in "$@"; do
    printf '2026-10-01T00:00:00Z|META|pr-created|info|{"pr":%s,"url":"https://github.com/%s/pull/%s","repo":"%s"}\n' \
      "${pair%%:*}" "${pair#*:}" "${pair%%:*}" "${pair#*:}"
    sha=1111111111111111111111111111111111111111
    # `moved` on a multi-repo row: acme/api #7 was reviewed at another commit.
    [ "${_BP_SET_MOVED:-}" != 1 ] || [ "$pair" != 7:acme/api ] || sha=2222222222222222222222222222222222222222
    echo "2026-10-01T00:00:01Z|META|pr-reviewed|info|${pair#*:}#${pair%%:*} $sha main"
  done
  # _BP_REVIEWED: the record of a one-repository review (the table's
  # `reviewed` column), `<repo>#<n> <commit> <base>`; set and empty: none.
  # Unset: the record of the head and base the stub answers.
  if [ -z "${_BP_REVIEWED+x}" ]; then
    echo "2026-10-01T00:00:01Z|META|pr-reviewed|info|acme/app#12 ${_BP_LIVE_OID:-$_OID} ${_BP_LIVE_BASE:-main}"
  elif [ -n "$_BP_REVIEWED" ]; then
    echo "2026-10-01T00:00:01Z|META|pr-reviewed|info|$_BP_REVIEWED"
  fi
  echo '2026-10-01T00:00:01Z|PR-REVIEW|pr-review|waiting|Agent launched — Review the PR'
  [ "$c" = no-pr ] || echo '2026-10-01T00:00:01Z|PR-REVIEW|checkout-pr|done|12'
  if [ "$c" = review-warn ]; then
    verdict=WARN terminal="WARN — Verdict: changes requested"
  fi
  if [ "$c" != review-unparsed ]; then
    echo '2026-10-01T00:00:02Z|META|phase-route-anchor|info|PR-REVIEW attempt=1'
    echo '2026-10-01T00:00:02Z|META|phase-result|info|{"phase":"PR-REVIEW","claimed_verdict":"'"$verdict"'","parse_status":"ok"}'
  fi
  echo "2026-10-01T00:00:02Z|PR-REVIEW|pr-review|done|$terminal"
}

# same answer. _both_paths <score> <mode> <outcome> [extra log line]
# With _BP_CASE set, only auto-merge.sh is asked and one number is printed.
# <score> `none` writes no notes.md (unknown complexity).
# _bp_assumed_files <case> — the outbox and notes.md of an `assumed-*` row
# (the table's header): written after _notes, beside both logs.
_BP_ASSUMED_ITEM='- [agent-assumed] One line? **Decision:** one line. **Basis:** "the footer component and its test" (Scope). **AC change:**'
_bp_assumed_files() {
  local c="${1:-}" box="$_ws/TEST-7-outbox.jsonl" notes="$_ws/root/TEST-7--fix-thing/notes.md"
  case "$c" in
  assumed-ac)
    echo '{"seq":1,"tid":"TEST-7","event":"assumption-recorded","data":{"key":"0123456789ab","ac":"1","source":"Scope"}}' >"$box"
    printf '\n## Open Questions\n%s AC 1 reads: "One line."\n' "$_BP_ASSUMED_ITEM" >>"$notes"
    ;;
  assumed-none)
    echo '{"seq":1,"tid":"TEST-7","event":"assumption-recorded","data":{"key":"0123456789ab","ac":"-","source":"Scope"}}' >"$box"
    printf '\n## Open Questions\n%s none\n' "$_BP_ASSUMED_ITEM" >>"$notes"
    ;;
  assumed-notes-ac) printf '\n## Open Questions\n%s AC 2 reads: "One line."\n' "$_BP_ASSUMED_ITEM" >>"$notes" ;;
  assumed-unreadable) mkdir -p "$box" ;;
  assumed-two-folders) mkdir -p "$_ws/root/TEST-7--other" ;;
  esac
}
# _bp_assumed_asserts <case> <want> — both bash paths named the block.
_bp_assumed_asserts() {
  local c="$1" want="$2" why="acceptance criteria 1 changed"
  [ "$want" = no ] || return 0
  [ "$c" != assumed-notes-ac ] || why="acceptance criteria 2 changed"
  case "$c" in assumed-unreadable | assumed-two-folders) why="the assumptions could not be read" ;; esac
  grep -qF "|PR-REVIEW|merge-decision|done|skipped: assumption-changed-ac: $why" "$_ws/log" &&
    grep -qF "|META|pr-auto-merge|skip|MERGE_AUTHORIZATION: assumption-changed-ac: $why" "$_ws/am.log" || {
    echo "  $c: the block is not named in both logs" >&2
    return 1
  }
}

_both_paths() {
  local score="$1" mode="$2" outcome="$3" extra="${4:-}" am_rc=0 log="$_ws/am.log"
  [ "$score" = none ] || _notes "$score"
  _bp_assumed_files "${_BP_ASSUMED:-}"
  : >"$log"
  [ -z "$mode" ] || echo "2026-10-01T00:00:00Z|META|autonomy|info|$mode" >>"$log"
  # `A>B` in the table: label A, then label B.
  local _bp_label _bp_labels=()
  IFS='>' read -ra _bp_labels <<<"$outcome"
  for _bp_label in "${_bp_labels[@]}"; do
    _bp_label="${_bp_label//\\r/$'\r'}" # `\r` in the table: a carriage return
    [ -z "$_bp_label" ] || echo "2026-10-01T00:00:00Z|META|outcome-label|info|$_bp_label" >>"$log"
  done
  [ -z "$extra" ] || echo "$extra" >>"$log"
  _bp_review_lines "${_BP_REVIEW:-${_BP_CASE:-}}" >>"$log"
  cp "$log" "$_ws/log"
  : >"$_ws/env.sh"
  local am_score="$score"
  [ "$score" != none ] || am_score=""
  (cd "$_ws" && PATH="$_ws/bin:$PATH" AUTONOMY="" MERGE_POLICY="${_BP_MERGE_POLICY-}" INTEGRATION_BRANCH="" \
    REPOS_ROOT="$_ws/root" bash "$LIB_DIR/auto-merge.sh" --env-file "$_ws/env.sh" --autonomy "${_BP_AUTONOMY-auto}" \
    --complexity "$am_score" --dry-run TEST-7 "$log" >/dev/null 2>&1) || am_rc=$?
  if [ -n "${_BP_CASE:-}" ]; then
    echo "$am_rc"
    return 0
  fi
  _AUTONOMY="${_BP_AUTONOMY-auto}" _COMPLEXITY="" _REPOS_ROOT="$_ws/root" _pmg
  echo "$am_rc $_rc"
}

test_both_merge_paths_agree() {
  local ok=1 got
  _setup
  got=$(_BP_AUTONOMY=semi-auto _both_paths complex semi-auto Smooth)
  [ "$got" = "3 3" ] || ok=0
  _teardown
  _setup
  got=$(_both_paths simple auto Smooth)
  [ "$got" = "0 0" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# The table (task 3.5, bash half; fleetd's half is TestMergeRuleParity in
# fleetd/tests/test_orchestration.py, which reads the same rows). One row:
# score, requested mode (AUTONOMY), mode the log records, outcome, expected
# merge (yes|no). A simple ticket is given a Smooth outcome only, because the
# outcome rule for a simple ticket is auto-merge.sh's alone (Step 6b has
# none), as before this change.
_MERGE_RULE_TABLE="$SCRIPT_DIR/fixtures/merge-rule/table.tsv"

# _bp_reviewed <value> <base> <oid> — the `reviewed` column (column 8) as
# _bp_review_lines' variables, and for `head-unreadable` a gh with no head
# commit. Run after the row's gh stub is written.
_bp_reviewed() {
  local v="${1:-match}" base="$2" oid="$3"
  _BP_REVIEWED="" _BP_REVIEWED_EARLY="" _BP_SET_MOVED="" _BP_VERSION=""
  case "$v" in
  none-old) _BP_VERSION=0.225.4 ;;
  none-new) _BP_VERSION=0.226.0 ;;
  match) _BP_REVIEWED="acme/app#12 $oid $base" ;;
  moved) _BP_REVIEWED="acme/app#12 2222222222222222222222222222222222222222 $base" _BP_SET_MOVED=1 ;;
  base-moved) _BP_REVIEWED="acme/app#12 $oid other" ;;
  earlier-review) _BP_REVIEWED_EARLY="acme/app#12 $oid $base" ;;
  other-pr) _BP_REVIEWED="acme/app#13 $oid $base" ;;
  head-unreadable)
    _BP_REVIEWED="acme/app#12 $oid $base"
    sed -i -e "s/\"headRefOid\":\"$oid\",//" -e "s/echo '$oid' ;;/echo '' ;;/" "$_ws/bin/gh"
    ;;
  esac
}
# _bp_reviewed_asserts <want> <reviewed> <oid> — what a row of both paths
# left: the merge is bound; never the old warn line; a re-review is
# Step 6b's `blocked: <code>` with no comment and auto-merge.sh's skip.
_bp_reviewed_asserts() {
  local want="$1" reviewed="$2" oid="$3" ok=1
  case "$want" in
  yes | deferred) ;;
  *) ! grep -qE -- '^(api repos/[^ ]*/merge|pr merge)' "$_ws/gh.calls" || ok=0 ;;
  esac
  if [ "$want" = yes ]; then
    _bp_merge_bound "$oid" || ok=0
  fi
  ! grep -q 'reviewed-commit-unrecorded' "$_ws/log" || ok=0
  if [ "$want" = rereview ]; then
    grep -qE '\|PR-REVIEW\|merge-decision\|done\|blocked: REVIEWED_(HEAD_MOVED|BASE_MOVED|COMMIT_UNRECORDED)$' "$_ws/log" &&
      grep -qE '\|META\|pr-auto-merge\|skip\|REVIEWED_' "$_ws/am.log" && ! _comment_posted || ok=0
  fi
  [ "$ok" = 1 ] || echo "  reviewed=$reviewed want=$want: the log or gh calls do not say so" >&2
  [ "$ok" = 1 ]
}
# _bp_merge_bound <oid> — the merge calls of a row that merged carried the
# commit and never --auto.
_bp_merge_bound() {
  ! grep -q -- '--auto' "$_ws/gh.calls" &&
    grep -qE -- "(sha=|--match-head-commit )$1" "$_ws/gh.calls"
}

# _bp_env_ctx <case> — the branch-context of an `env-*` row (base target).
_bp_env_ctx() {
  local env=""
  [ "$1" != env-ticket ] || env=demo
  echo "base=main;integration=;source=default;ticket=feat;uat-policy=per-ticket;merge-policy=;env=$env"
}
# _bp_env_files <case> — the ticket manifest of an env-manifest row (env
# demo) or an env-unreadable row (not JSON), under $_ws/root, which both
# paths use as REPOS_ROOT; as _merge_rule.write_env in fleetd's tests.
_bp_env_files() {
  local base="$_ws/root/.ticket-auto/initiatives" m
  case "$1" in env-manifest | env-unreadable) ;; *) return 0 ;; esac
  m="$base/_envtest/tickets/TEST-7/planner/manifest.json"
  mkdir -p "$base/_index" "${m%/*}"
  echo _envtest >"$base/_index/TEST-7.initiative"
  if [ "$1" = env-manifest ]; then
    echo '{"id": "TEST-7", "env": "demo"}' >"$m"
  else
    echo '{"id": ' >"$m"
  fi
}
# _bp_env_asserts <case> <want> — a `no` row of env-ticket, env-manifest or
# env-unreadable names the reason on both paths.
_bp_env_asserts() {
  local why="environment ticket (env=demo) requires human merge"
  [ "$1" != env-unreadable ] || why="environment ticket (env=unreadable) requires human merge"
  [ "$1" != env-empty ] && [ "$2" = no ] || return 0
  grep -qF "merge-decision|done|skipped: $why" "$_ws/log" &&
    grep -qF "|META|pr-auto-merge|skip|MERGE_AUTHORIZATION: $why" "$_ws/am.log" || {
    echo "  $1: the reason is not on both paths" >&2
    return 1
  }
}

test_merge_rule_table_both_bash_paths() {
  local ok=1 n=0 score req logmode outcome want tcase target reviewed got exp
  [ -f "$_MERGE_RULE_TABLE" ] || return 1
  while IFS=$'\t' read -r score req logmode outcome want tcase target reviewed; do
    case "$score" in "" | "#"*) continue ;; esac
    # Epic children (column 7): test_merge_rule_table_epic_rows.
    [ "${target:-base}" = base ] || continue
    [ "$req" != - ] || req=""
    [ "$logmode" != - ] || logmode=""
    [ "$outcome" != - ] || outcome=""
    [ "$tcase" != - ] || tcase=""
    # auto-merge.sh has no already-merged rule (see the table's header).
    [ "$tcase" != already-merged ] || continue
    _setup
    _bp_reviewed "$reviewed" main "$_OID"
    [ "$tcase" != checks-pending ] || _stub_gh 8 '[{"name":"ci","state":"PENDING","bucket":"pending"}]' 0
    if [ "$tcase" = ledger-absent ]; then
      # FLEET_CONTROL_FACTS on, no facts file: both paths are asked.
      mkdir -p "$_ws/facts"
      got=$(FLEET_CONTROL_FACTS_DIR="$_ws/facts" _BP_AUTONOMY="$req" _BP_CASE="" _both_paths "$score" "$logmode" "$outcome")
      tcase=""
    elif [ "${tcase#assumed-}" != "$tcase" ]; then
      # agent-assumed-questions D7: both paths are asked.
      got=$(_BP_ASSUMED="$tcase" _BP_AUTONOMY="$req" _BP_CASE="" _both_paths "$score" "$logmode" "$outcome")
      _bp_assumed_asserts "$tcase" "$want" || ok=0
      tcase=""
    elif [ "${tcase#env-}" != "$tcase" ]; then
      # environment-branches Q2: both paths are asked.
      _bp_env_files "$tcase"
      got=$(_BP_CTX="$(_bp_env_ctx "$tcase")" _BP_AUTONOMY="$req" _BP_CASE="" _both_paths "$score" "$logmode" "$outcome")
      _bp_env_asserts "$tcase" "$want" || ok=0
      tcase=""
    else
      got=$(_BP_AUTONOMY="$req" _BP_CASE="$tcase" _both_paths "$score" "$logmode" "$outcome")
    fi
    if [ -n "$tcase" ]; then
      # A case row: auto-merge.sh alone.
      exp="3"
      [ "$want" != yes ] || exp="0"
      [ "$want" != rereview ] || exp="5"
      case "$tcase" in
      checks-pending)
        grep -q '|META|pr-auto-merge|skip|CHECKS_PENDING: ' "$_ws/am.log" || {
          echo "  $tcase: no CHECKS_PENDING skip" >&2
          ok=0
        }
        ;;
      esac
      case "$tcase" in
      multi-repo | multi-repo-older)
        # A dry run: every pull request was read in its own repository.
        if ! grep -q '^pr view 12 --repo acme/web ' "$_ws/gh.calls"; then
          echo "  $tcase: the head was not read from acme/web" >&2
          ok=0
        fi
        ;;
      multi-repo-none | multi-repo-same-number)
        if grep -q '^pr ' "$_ws/gh.calls" 2>/dev/null ||
          ! grep -q '|META|pr-auto-merge|skip|MERGE_INPUT_MISSING: repo, not auto-merging' "$_ws/am.log"; then
          echo "  $tcase: gh was called, or the skip names no repo" >&2
          ok=0
        fi
        ;;
      esac
    else
      exp="3 3"
      case "$want" in
      yes) exp="0 0" ;;
      rereview) exp="5 3" ;;
      esac
      _bp_reviewed_asserts "$want" "$reviewed" "$_OID" || ok=0
    fi
    _teardown
    if [ "$got" != "$exp" ]; then
      echo "  $score req=$req log=$logmode outcome=$outcome case=$tcase reviewed=$reviewed: want $want, got '$got'" >&2
      ok=0
    fi
    n=$((n + 1))
  done <"$_MERGE_RULE_TABLE"
  [ "$n" -ge 20 ] || ok=0
  [ "$ok" = 1 ]
}

# ── epic children (auto-mode-epic-child-merge, design D6) ───────────────────

_EPIC_OID=2222222222222222222222222222222222222222
_EPIC_DEFERRED="epic child into its epic branch: fleetd merges it after its own checks (EPIC_CHILD_DEFERRED)"

# _epic_fixture <case> — the epic manifest (EPIC-1, branch epic/demo, Merge
# Policy manual, TEST-7 a child), the log's branch-context (_BP_CTX), a gh
# that answers base, head and default branch (or fails), and for the epic-cf
# cases fleetd's facts file. Sets _BP_EXTRA (an extra log line) too.
_epic_fixture() {
  local c="${1:-}" branch=epic/demo integ=epic/demo base=epic/demo head=feat dflt=main prfail=0 cross=false
  case "$c" in
  epic-base-unreadable) prfail=1 ;;
  epic-pr-into-base) base=main ;;
  epic-log-differs) integ=epic/other ;;
  epic-not-epic-prefix) branch=feature/demo integ=feature/demo base=feature/demo ;;
  epic-is-default-branch) dflt=epic/demo ;;
  epic-integration-head) head=epic/demo ;;
  epic-fork-head) cross=true ;;
  esac
  # The head GitHub answers is the worktree's head (the scan reads it), and
  # the review recorded it on the base GitHub answers.
  _EPIC_OID="$_OID" _BP_LIVE_OID="$_OID" _BP_LIVE_BASE="$base"
  mkdir -p "$_ws/root/.ticket-auto/initiatives/EPIC-1/epic"
  printf '{"branch":"%s","merge_policy":"manual","uat_policy":"epic","children":["TEST-7"]}\n' "$branch" \
    >"$_ws/root/.ticket-auto/initiatives/EPIC-1/epic/manifest.json"
  _BP_CTX="base=$branch;integration=$integ;source=epic-directive;ticket=feat;uat-policy=epic;merge-policy=manual"
  cat >"$_ws/bin/gh" <<GHSTUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$_ws/gh.calls"
case "\$1 \$2" in
"pr checks") echo '[]'; exit 0 ;;
"api repos/acme/app/pulls/12/merge")
  # GitHub's rule for sha=: the merge is refused when the head moved.
  if [ -f "$_ws/head.now" ]; then
    case " \$* " in *" sha=\$(cat "$_ws/head.now") "*) ;; *) exit 1 ;; esac
  fi
  exit 0
  ;;
"repo view") echo '{"defaultBranchRef":{"name":"$dflt"}}'; exit 0 ;;
"pr view")
  case "\$*" in
  *baseRefName,headRefName*)
    [ "$prfail" = 0 ] || exit 1
    case "\$*" in
    *"--repo acme/api"*) echo '{"baseRefName":"main","headRefName":"$head","headRefOid":"$_EPIC_OID","isCrossRepository":false}' ;;
    *) echo '{"baseRefName":"$base","headRefName":"$head","headRefOid":"$_EPIC_OID","isCrossRepository":$cross}' ;;
    esac
    ;;
  *mergeStateStatus*) echo '{"mergeStateStatus":"CLEAN","headRefOid":"1111111111111111111111111111111111111111","baseRefName":"$base"}' ;;
  *baseRefName*) echo '{"state":"OPEN","baseRefName":"$base","headRefName":"$head","headRefOid":"$_EPIC_OID","isCrossRepository":false}' ;;
  *headRefOid*) echo '$_EPIC_OID $base' ;;
  *) echo "$head" ;;
  esac
  exit 0
  ;;
esac
exit 0
GHSTUB
  chmod +x "$_ws/bin/gh"
  _BP_EXTRA=""
  case "$c" in epic-cf-*)
    local state=verified prs="acme/app:12,acme/app:99"
    [ "$c" != epic-cf-directive-unverified ] || state=unverified
    [ "$c" != epic-cf-pr-unverified ] || prs="acme/app:99"
    mkdir -p "$_ws/facts"
    {
      echo "CONTROL_FACTS_V=1"
      echo "CONTROL_FACTS_STATE=ok"
      echo "CONTROL_MODE=auto"
      echo "CONTROL_CLASS=complex"
      echo "CONTROL_OUTCOMES=Hard"
      echo "CONTROL_PRS=$prs"
      echo "CONTROL_DIRECTIVE_STATE=$state"
      if [ "$state" = verified ]; then
        echo "CONTROL_MERGE_POLICY=manual"
        echo "CONTROL_UAT_POLICY=epic"
        echo "CONTROL_INTEGRATION_BRANCH=epic/demo"
        echo "CONTROL_DIRECTIVE_CONFIRMED=0"
        echo "CONTROL_DIRECTIVE_EPIC=EPIC-1"
      fi
    } >"$_ws/facts/TEST-7.facts"
    _BP_EXTRA="$_PR_CREATED"
    ;;
  esac
}

# _epic_review_case <table case> — the _bp_review_lines case of an epic row.
_epic_review_case() {
  case "${1:-}" in
  epic-multi-repo-one-base) echo "$1" ;;
  esac
}

test_merge_rule_table_epic_rows() {
  local ok=1 n=0 score req logmode outcome want tcase target reviewed got exp cls out facts
  [ -f "$_MERGE_RULE_TABLE" ] || return 1
  while IFS=$'\t' read -r score req logmode outcome want tcase target reviewed; do
    case "$score" in "" | "#"*) continue ;; esac
    [ "${target:-base}" = epic ] || continue
    [ "$req" != - ] || req=""
    [ "$logmode" != - ] || logmode=""
    [ "$outcome" != - ] || outcome=""
    [ "$tcase" != - ] || tcase=""
    _setup
    _epic_fixture "$tcase"
    [ "$tcase" != env-ticket ] || _BP_CTX="$_BP_CTX;env=demo"
    _bp_reviewed "$reviewed" epic/demo "$_EPIC_OID"
    facts=""
    case "$tcase" in epic-cf-*) facts="$_ws/facts" ;; esac
    # _BP_CASE stays empty (both paths are asked); _BP_REVIEW names the
    # review fixture of the multi-repo case.
    got=$(FLEET_CONTROL_FACTS_DIR="$facts" _BP_AUTONOMY="$req" _BP_CASE="" _BP_MERGE_POLICY=manual \
      _BP_REVIEW="$(_epic_review_case "$tcase")" _BP_ASSUMED="$tcase" \
      _both_paths "$score" "$logmode" "$outcome" "$_BP_EXTRA")
    case "$tcase" in assumed-*) _bp_assumed_asserts "$tcase" "$want" || ok=0 ;; esac
    case "$tcase" in env-*) _bp_env_asserts "$tcase" "$want" || ok=0 ;; esac
    exp="3 3"
    [ "$want" != yes ] || exp="0 0"
    [ "$want" != rereview ] || exp="5 3"
    [ -n "$tcase" ] || _bp_reviewed_asserts "$want" "$reviewed" "$_EPIC_OID" || ok=0
    if [ "$got" != "$exp" ]; then
      echo "  epic $score req=$req log=$logmode outcome=$outcome case=$tcase: want $want, got '$got'" >&2
      ok=0
    fi
    case "$score" in complex | simple) cls="$score" ;; *) cls=unknown ;; esac
    case "$outcome" in *Hard*) out=Hard ;; *Rough*) out=Rough ;; "") out=unknown ;; *) out="$outcome" ;; esac
    if [ "$want" = yes ]; then
      grep -q "|META|merge-rule|info|epic-child: base=epic/demo class=$cls outcome=$out\$" "$_ws/log" &&
        grep -q '|PR-REVIEW|merge-decision|done|merged$' "$_ws/log" && ! grep -q 'Merge Policy' "$_ws/log" || {
        echo "  epic yes row ($score/$outcome): no epic-child line before the merge" >&2
        ok=0
      }
    elif grep -q '|META|merge-rule|info|' "$_ws/log" "$_ws/am.log"; then
      echo "  epic no row ($tcase): an epic-child line was written" >&2
      ok=0
    fi
    case "$tcase" in
    epic-cf-verified | epic-cf-directive-hold)
      # The bash paths defer to fleetd: no comment, no person's stop.
      grep -qF "merge-decision|done|skipped: $_EPIC_DEFERRED" "$_ws/log" && ! _comment_posted || {
        echo "  $tcase: pr-merge-gate.sh did not defer to fleetd" >&2
        ok=0
      }
      ;;
    epic-cf-pr-unverified)
      grep -q "merge-decision|done|skipped: pull request not in fleetd's verified set (PR_UNVERIFIED)" "$_ws/log" || {
        echo "  $tcase: not PR_UNVERIFIED" >&2
        ok=0
      }
      ;;
    epic-base-unreadable)
      grep -q '|META|merge-rule|warn|epic-child-unavailable: base-unreadable$' "$_ws/log" || {
        echo "  $tcase: no warn line" >&2
        ok=0
      }
      ;;
    epic-cf-directive-unverified)
      grep -q '|META|merge-rule|warn|epic-child-unavailable: control-directive-not-verified$' "$_ws/log" || {
        echo "  $tcase: no warn line" >&2
        ok=0
      }
      ;;
    esac
    # A plain "no" row: the old rule, so the Merge Policy reason (asked first).
    if [ "$want" = no ] && [ -z "$tcase" ] && ! grep -q 'skipped: epic Branch Directive Merge Policy: manual requires human merge' "$_ws/log"; then
      echo "  epic no row ($score/$req/$logmode): not the Merge Policy reason" >&2
      ok=0
    fi
    _teardown
    n=$((n + 1))
  done <"$_MERGE_RULE_TABLE"
  [ "$n" -ge 19 ] || ok=0
  [ "$ok" = 1 ]
}

# _epic_log <mode> <outcome> — an epic child's log for the tests below.
_epic_log() {
  _notes complex
  _mlog "$1" "$2"
  _bp_review_lines >>"$_ws/log"
}

# The agent's --base/--head never reach the rule: a pull request GitHub says
# targets main stays a person's merge, even with the epic branch as --base.
test_epic_rule_ignores_agent_base() {
  local ok=1
  _setup
  _epic_fixture epic-pr-into-base
  _epic_log auto Hard
  _rc=0
  _out=$(cd "$_ws" && PATH="$_ws/bin:$PATH" AUTONOMY=auto MERGE_POLICY=manual COMPLEXITY="" REPOS_ROOT="$_ws/root" \
    TICKET_DIR="" bash "$PMG" --log-file "$_ws/log" --repo acme/app --pr 12 --base epic/demo --head feat \
    --worktree "$_ws/wt" TEST-7 2>/dev/null) || _rc=$?
  [ "$_rc" = 3 ] && ! _merge_called && grep -q 'Merge Policy: manual requires human merge' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# One gh read per pull request and per repository's default branch in a
# decision (memo and cache), and at most one warning line.
test_epic_rule_reads_github_once() {
  local ok=1
  _setup
  _epic_fixture ""
  _epic_log auto Hard
  _AUTONOMY=auto _COMPLEXITY="" _BP_MERGE_POLICY=manual _REPOS_ROOT="$_ws/root" _pmg
  [ "$_rc" = 0 ] && [ "$(grep -c 'baseRefName,headRefName' "$_ws/gh.calls")" = 1 ] &&
    [ "$(grep -c '^repo view' "$_ws/gh.calls")" = 1 ] || ok=0
  _teardown
  _setup
  _epic_fixture epic-base-unreadable
  _epic_log auto Hard
  _AUTONOMY=auto _COMPLEXITY="" _BP_MERGE_POLICY=manual _REPOS_ROOT="$_ws/root" _pmg
  [ "$_rc" = 3 ] && [ "$(grep -c 'epic-child-unavailable' "$_ws/log")" = 1 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# The merge is tied to the head commit the rule checked (-f sha=): a head
# pushed after the check is not merged, and the record line is not written.
test_epic_merge_tied_to_checked_head() {
  local ok=1
  _setup
  _epic_fixture ""
  _epic_log auto Hard
  _AUTONOMY=auto _COMPLEXITY="" _BP_MERGE_POLICY=manual _REPOS_ROOT="$_ws/root" _pmg
  [ "$_rc" = 0 ] && grep -q "/merge -X PUT -f merge_method=squash -f sha=$_EPIC_OID\$" "$_ws/gh.calls" || ok=0
  _teardown
  _setup
  _epic_fixture ""
  echo 3333333333333333333333333333333333333333 >"$_ws/head.now"
  _epic_log auto Hard
  _AUTONOMY=auto _COMPLEXITY="" _BP_MERGE_POLICY=manual _REPOS_ROOT="$_ws/root" _pmg
  [ "$_rc" = 4 ] && ! grep -q '|META|merge-rule|info|' "$_ws/log" &&
    ! grep -q 'merge-decision|done|merged$' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# _old_run_log [version] — a log whose one review run that pipeline version
# made (default 0.225.0, before the record existed) and that has no record.
# Since task 6.8 (0.230.0) it never merges, whatever the version.
_old_run_log() {
  printf '%s\n' "2026-10-01T00:00:00Z|META|version|info|{\"ticket_auto\":\"${1:-0.225.0}\"}" \
    '2026-10-01T00:00:01Z|PR-REVIEW|find-pr|start|Finding PR' >"$_ws/log"
}

# --reviewed-commit (Step 4's commit) that is not the live head blocks
# (security review): a head other than the one the agent read is never
# merged. The same commit merges, bound.
test_merge_checks_the_given_commit() {
  local ok=1
  _setup
  _pmg --reviewed-commit 9999999999999999999999999999999999999999
  [ "$_rc" = 3 ] && ! _merge_called && ! _comment_posted &&
    grep -q '|PR-REVIEW|merge-decision|done|blocked: REVIEWED_HEAD_MOVED$' "$_ws/log" || ok=0
  _teardown
  _setup
  _pmg --reviewed-commit "$_OID"
  [ "$_rc" = 0 ] && grep -q "/merge -X PUT -f merge_method=squash -f sha=$_OID\$" "$_ws/gh.calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# The conflict scan reads the commit the merge is tied to: markers in that
# commit block, whatever --reviewed-commit was.
test_scan_reads_the_bound_commit() {
  local ok=1
  _setup conflict
  _pmg
  [ "$_rc" = 3 ] && ! _merge_called && grep -q 'merge-decision|done|blocked: conflict markers' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# Every merge is tied to a commit (merge-at-reviewed-commit, D4): the
# recorded one, which is the live head; no warn line (task 6.8).
test_base_merge_is_tied_to_the_head() {
  local ok=1
  _setup
  _pmg
  [ "$_rc" = 0 ] && grep -q "/merge -X PUT -f merge_method=squash -f sha=$_OID\$" "$_ws/gh.calls" &&
    ! grep -q 'reviewed-commit-unrecorded' "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A log with no record, from a review run of any version (one before
# 0.226.0 too, since task 6.8, or one whose version cannot be read): Step 6b
# blocks with REVIEWED_COMMIT_UNRECORDED and the review runs again.
test_no_record_blocks_for_every_version() {
  local ok=1 v
  for v in 0.225.0 0.225.4 0.226.0 1.0.0 0.226 x; do
    _setup
    _old_run_log "$v"
    _pmg
    [ "$_rc" = 3 ] && ! _merge_called && ! _comment_posted &&
      grep -q '|PR-REVIEW|merge-decision|done|blocked: REVIEWED_COMMIT_UNRECORDED$' "$_ws/log" &&
      ! grep -q 'reviewed-commit-unrecorded' "$_ws/log" || {
      echo "  $v: rc $_rc" >&2
      ok=0
    }
    _teardown
  done
  [ "$ok" = 1 ]
}

# An edited manifest that names main (no epic/ prefix) or the project's
# BASE_BRANCH: the old rule decides.
test_epic_rule_refuses_protected_branches() {
  local ok=1 b
  for b in main epic/base; do
    _setup
    _epic_fixture ""
    printf '{"branch":"%s","merge_policy":"manual","uat_policy":"epic","children":["TEST-7"]}\n' "$b" \
      >"$_ws/root/.ticket-auto/initiatives/EPIC-1/epic/manifest.json"
    printf 'REPOS_ROOT = %s\nBASE_BRANCH = epic/base\n' "$_ws/root" >"$_ws/root/CLAUDE.md"
    _BP_CTX="base=$b;integration=$b;source=epic-directive;ticket=feat;uat-policy=epic;merge-policy=manual"
    _epic_log auto Hard
    _AUTONOMY=auto _COMPLEXITY="" _BP_MERGE_POLICY=manual _REPOS_ROOT="$_ws/root" _pmg
    [ "$_rc" = 3 ] && ! _merge_called && ! grep -q 'baseRefName,headRefName' "$_ws/gh.calls" || {
      echo "  branch $b was not refused" >&2
      ok=0
    }
    _teardown
  done
  [ "$ok" = 1 ]
}

test_script_uses_shared_rule_and_scanner() {
  # The call names the function and the ticket; the only other argument it
  # may carry is the log (--log-file), never a complexity or mode override.
  grep -q 'merge_blocked_reason "\${_pmg_mbr_args\[@\]}" "\$_pmg_tid"' "$PMG" &&
    grep -q '_pmg_mbr_args=(--log-file "\$_pmg_log_file")' "$PMG" &&
    ! grep -q 'skip-complexity' "$PMG" && grep -q 'conflict-marker-scan.sh' "$PMG"
}

test_failing_check_named_like_no_checks_blocks() {
  _setup
  _stub_gh 1 '[{"name":"no checks reported","state":"FAILURE","bucket":"fail"}]' 0
  _pmg
  local ok=1
  [ "$_rc" = 3 ] && ! _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

test_usage_errors_log_nothing() {
  _setup
  : >"$_ws/log"
  local ok=1 rc=0
  PATH="$_ws/bin:$PATH" bash "$PMG" --log-file "$_ws/log" --repo 'bad repo' --pr 12 --base main \
    --head feat --worktree "$_ws/wt" TEST-7 >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] && [ ! -s "$_ws/log" ] && [ ! -s "$_ws/gh.calls" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── SKILL.md wiring ─────────────────────────────────────────────────────────

test_skill_step6b_calls_the_gate() {
  local skill="$PLUGIN_DIR/skills/ticket-pr-review/SKILL.md" block
  block=$(sed -n '/^### Step 6b/,/^## Step 7 /p' "$skill")
  grep -q 'pr-merge-gate.sh' <<<"$block" && ! grep -q 'gh pr checks {number}' <<<"$block" &&
    ! grep -q 'pulls/{number}/merge' <<<"$block"
}

# ── control facts in the merge rule (control-recorded-facts slice 5, D9) ────

_MERGE_RULE_CONTROL="$SCRIPT_DIR/fixtures/merge-rule/table-control.tsv"
_PR_CREATED='2026-10-01T00:00:00Z|META|pr-created|info|{"pr":12,"url":"https://github.com/acme/app/pull/12","repo":"acme/app"}'

# _facts <mode> <class> <outcomes> <in|out|unavailable> [<directive state>
# <control Merge Policy> [<confirmed>]] — fleetd's facts file for TEST-7
# under $_ws/facts (`-` = no value; no directive state: no directive lines,
# slice 6b-D; confirmed `-` = 0). The directive's epic is EPIC-1.
#
# _current_epic <same|other|-> — the epic manifest that lists TEST-7 under
# $_ws/root (round R, R-S1): EPIC-1, EPIC-2, or none.
_facts() {
  local prs="acme/app:99" state=ok
  [ "$4" != in ] || prs="acme/app:12,acme/app:99"
  [ "$4" != unavailable ] || state=unavailable
  mkdir -p "$_ws/facts"
  {
    echo "CONTROL_FACTS_V=1"
    echo "CONTROL_FACTS_STATE=$state"
    echo "CONTROL_MODE=${1#-}"
    echo "CONTROL_CLASS=${2#-}"
    echo "CONTROL_OUTCOMES=${3#-}"
    echo "CONTROL_PRS=$prs"
    # The commit fleetd read at the review (merge-at-reviewed-commit): the
    # head and base the stub answers, unless _FACTS_REVIEWED says otherwise.
    echo "CONTROL_REVIEWED=${_FACTS_REVIEWED-acme/app#12:${_BP_LIVE_OID:-$_OID}:${_BP_LIVE_BASE:-main}}"
    if [ -n "${5:-}" ] && [ "$5" != - ]; then
      echo "CONTROL_DIRECTIVE_STATE=$5"
      echo "CONTROL_MERGE_POLICY=${6#-}"
      echo "CONTROL_UAT_POLICY="
      echo "CONTROL_INTEGRATION_BRANCH="
      echo "CONTROL_DIRECTIVE_CONFIRMED=$([ "${7:--}" = 1 ] && echo 1 || echo 0)"
      echo "CONTROL_DIRECTIVE_EPIC=EPIC-1"
    fi
  } >"$_ws/facts/TEST-7.facts"
}

_current_epic() {
  local epic=""
  case "${1:--}" in
  same) epic=EPIC-1 ;;
  other) epic=EPIC-2 ;;
  esac
  [ -n "$epic" ] || return 0
  mkdir -p "$_ws/root/.ticket-auto/initiatives/$epic/epic"
  printf '{"branch":"","merge_policy":"","uat_policy":"per-ticket","children":["TEST-7"]}\n' \
    >"$_ws/root/.ticket-auto/initiatives/$epic/epic/manifest.json"
}

test_merge_rule_control_table_both_bash_paths() {
  local ok=1 n=0 score req logmode outcome cmode cclass couts cprs want envmp dstate cmp conf cur rvw cenv got exp
  [ -f "$_MERGE_RULE_CONTROL" ] || return 1
  while IFS=$'\t' read -r score req logmode outcome cmode cclass couts cprs want envmp dstate cmp conf cur rvw cenv; do
    case "$score" in "" | "#"*) continue ;; esac
    [ "$req" != - ] || req=""
    [ "$logmode" != - ] || logmode=""
    [ "$outcome" != - ] || outcome=""
    # Slice 6b-D columns 10-13 and round R column 14 (may be left out).
    [ "${envmp:--}" != - ] || envmp=""
    _setup
    # Column 15: fleetd's reviewed fact and the log's record.
    case "${rvw:--}" in
    fact-other) _FACTS_REVIEWED="acme/app#12:2222222222222222222222222222222222222222:main" ;;
    fact-stale) _FACTS_REVIEWED="acme/app#12:stale" ;;
    fact-absent) _FACTS_REVIEWED="" ;;
    log-other) _BP_REVIEWED="acme/app#12 2222222222222222222222222222222222222222 main" ;;
    esac
    _facts "$cmode" "$cclass" "$couts" "$cprs" "${dstate:--}" "${cmp:--}" "${conf:--}"
    unset _FACTS_REVIEWED
    # Column 16: the environment in fleetd's branch record.
    [ "${cenv:--}" = - ] || echo "CONTROL_TICKET_ENV=$cenv" >>"$_ws/facts/TEST-7.facts"
    _current_epic "${cur:--}"
    got=$(FLEET_CONTROL_FACTS_DIR="$_ws/facts" _BP_AUTONOMY="$req" _BP_CASE="" _BP_MERGE_POLICY="$envmp" \
      _both_paths "$score" "$logmode" "$outcome" "$_PR_CREATED")
    exp="3 3"
    [ "$want" != yes ] || exp="0 0"
    [ "$want" != 6b-only ] || exp="3 0"
    [ "$want" != rereview ] || exp="5 3"
    if [ "$got" != "$exp" ]; then
      echo "  $score req=$req log=$logmode outcome=$outcome control=$cmode/$cclass/$couts/$cprs env-merge=$envmp directive=${dstate:--}/${cmp:--}/confirmed=${conf:--}/epic=${cur:--} reviewed=${rvw:--}: want $want, got '$got'" >&2
      ok=0
    fi
    if [ "${cenv:--}" != - ] && { ! grep -qF "|PR-REVIEW|merge-decision|done|skipped: environment ticket (env=$cenv) requires human merge" "$_ws/log" ||
      ! grep -qF "environment ticket (env=$cenv) requires human merge" "$_ws/am.log"; }; then
      echo "  control environment row: not blocked by the environment rule" >&2
      ok=0
    fi
    if [ "$want" = rereview ]; then
      _bp_reviewed_asserts rereview "${rvw}" "$_OID" || ok=0
    fi
    if [ "$cprs" = out ] && ! grep -q '|META|pr-auto-merge|skip|PR_UNVERIFIED: PR 12 ' "$_ws/am.log"; then
      echo "  out-of-set row: auto-merge.sh did not say PR_UNVERIFIED" >&2
      ok=0
    fi
    # A "no" is the rule's (a skip with its reason), never a later block.
    if [ "$want" = no ] && ! grep -q '|PR-REVIEW|merge-decision|done|skipped: .' "$_ws/log"; then
      echo "  no row: pr-merge-gate.sh did not skip with a reason" >&2
      ok=0
    fi
    # In the set, a "no" is the mode, class or outcome rule, never the PR.
    if [ "$want" = no ] && [ "$cprs" = in ] && grep -q '|PR-REVIEW|merge-decision|done|skipped: pull request not in' "$_ws/log"; then
      echo "  no row in the set: pr-merge-gate.sh blamed the pull request" >&2
      ok=0
    fi
    if [ "$cprs" != in ] && ! grep -q "|PR-REVIEW|merge-decision|done|skipped: pull request not in fleetd's verified set (PR_UNVERIFIED)" "$_ws/log"; then
      echo "  $cprs row: pr-merge-gate.sh did not say PR_UNVERIFIED" >&2
      ok=0
    fi
    _teardown
    n=$((n + 1))
  done <"$_MERGE_RULE_CONTROL"
  [ "$n" -ge 12 ] || ok=0
  [ "$ok" = 1 ]
}

# F5: a worker deletes the Rough label from the log of a complex ticket; the
# control list still holds it, so neither path merges by policy.
test_deleted_rough_label_still_blocks() {
  local ok=1 got
  _setup
  _facts auto complex Rough in
  got=$(FLEET_CONTROL_FACTS_DIR="$_ws/facts" _both_paths complex auto Smooth "$_PR_CREATED")
  [ "$got" = "3 3" ] || ok=0
  # Without the control list the same log merges: the label is what blocks.
  rm -f "$_ws/facts/TEST-7.facts"
  _facts auto complex Smooth in
  got=$(FLEET_CONTROL_FACTS_DIR="$_ws/facts" _both_paths complex auto Smooth "$_PR_CREATED")
  [ "$got" = "0 0" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# PR_UNVERIFIED: the review agent's gate makes no gh call at all (no checks,
# no merge, no "requires a human" comment: fleetd merges once it has
# verified the pull request), and says why in its log line.
test_pr_outside_control_set_gate_skips() {
  local ok=1
  _setup
  _facts auto simple Smooth out
  printf '%s\n' "$_PR_CREATED" >>"$_ws/log"
  FLEET_CONTROL_FACTS_DIR="$_ws/facts" _pmg
  [ "$_rc" = 3 ] && ! _merge_called && ! _comment_posted && [ ! -s "$_ws/gh.calls" ] &&
    grep -q "merge-decision|done|skipped: pull request not in fleetd's verified set (PR_UNVERIFIED) requires human merge" "$_ws/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# S6: Step 6b is given a pull request other than the one the log checked out
# (both in the verified set): never merged, no comment, PR_UNVERIFIED. The
# repository differing is the same. Without control facts: merged as today.
test_pr_other_than_log_checkout_is_unverified() {
  local ok=1 line
  for line in '2026-10-01T00:00:00Z|PR-REVIEW|checkout-pr|done|13' \
    '2026-10-01T00:00:00Z|PR-REVIEW|checkout-pr|done|12'; do
    _setup
    mkdir -p "$_ws/facts"
    printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_PRS=acme/app:12,acme/app:13,acme/web:12\n' \
      >"$_ws/facts/TEST-7.facts"
    if [ "${line##*|}" = 12 ]; then
      # Number agrees, repository differs.
      printf '%s\n' '2026-10-01T00:00:00Z|META|pr-created|info|{"pr":12,"url":"https://github.com/acme/web/pull/12","repo":"acme/web"}' >>"$_ws/log"
    else
      printf '%s\n' "$_PR_CREATED" >>"$_ws/log"
    fi
    printf '%s\n' "$line" >>"$_ws/log"
    FLEET_CONTROL_FACTS_DIR="$_ws/facts" _pmg
    [ "$_rc" = 3 ] && [ ! -s "$_ws/gh.calls" ] &&
      grep -q "merge-decision|done|skipped: pull request not in fleetd's verified set (PR_UNVERIFIED)" "$_ws/log" || ok=0
    : >"$_ws/gh.calls"
    _pmg
    [ "$_rc" = 0 ] && _merge_called || ok=0
    _teardown
  done
  # The same pair as the log's: merged.
  _setup
  _facts auto simple Smooth in
  printf '%s\n' "$_PR_CREATED" '2026-10-01T00:00:00Z|PR-REVIEW|checkout-pr|done|12' >>"$_ws/log"
  FLEET_CONTROL_FACTS_DIR="$_ws/facts" _pmg
  [ "$_rc" = 0 ] && _merge_called || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# B N4/N5: a facts file that cannot be used (a link, mode 000, another
# version) keeps the pull request out of the set at every bash merge entry
# point: merge_blocked_reason gives PR_UNVERIFIED with one stderr line (N-b:
# once per call), and neither pr-merge-gate.sh nor auto-merge.sh merges. The
# same file, usable, merges.
test_unusable_facts_file_never_merges() {
  local ok=1 kind out err got
  for kind in usable link mode000 v2; do
    if [ "$kind" = mode000 ] && [ "$(id -u)" = 0 ]; then
      continue # root reads a mode 000 file
    fi
    _setup
    _facts auto simple Smooth in
    case "$kind" in
    link)
      mv "$_ws/facts/TEST-7.facts" "$_ws/facts/real"
      ln -s real "$_ws/facts/TEST-7.facts"
      ;;
    mode000) chmod 000 "$_ws/facts/TEST-7.facts" ;;
    v2) sed -i 's/^CONTROL_FACTS_V=1$/CONTROL_FACTS_V=2/' "$_ws/facts/TEST-7.facts" ;;
    esac
    err=$(cd "$_ws" && FLEET_CONTROL_FACTS_DIR="$_ws/facts" AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=simple \
      bash -c 'source "$1/branch-resolve.sh"; merge_blocked_reason --pr acme/app:12 TEST-7' _ "$LIB_DIR" 2>&1 >"$_ws/mbr.out")
    out=$(cat "$_ws/mbr.out")
    got=$(FLEET_CONTROL_FACTS_DIR="$_ws/facts" _both_paths simple auto Smooth "$_PR_CREATED")
    if [ "$kind" = usable ]; then
      [ -z "$out" ] && [ -z "$err" ] && [ "$got" = "0 0" ] || {
        echo "  usable facts: reason='$out' err='$err' got='$got'" >&2
        ok=0
      }
    else
      [ "$out" = "pull request not in fleetd's verified set (PR_UNVERIFIED) requires human merge" ] &&
        [ "$(grep -c '^control-facts: ' <<<"$err")" = 1 ] && [ "$got" = "3 3" ] &&
        grep -q '|META|pr-auto-merge|skip|PR_UNVERIFIED: PR 12 ' "$_ws/am.log" &&
        grep -q "merge-decision|done|skipped: pull request not in fleetd's verified set (PR_UNVERIFIED)" "$_ws/log" || {
        echo "  $kind facts: reason='$out' err='$err' got='$got'" >&2
        ok=0
      }
    fi
    chmod 600 "$_ws/facts/TEST-7.facts" 2>/dev/null || true
    _teardown
  done
  [ "$ok" = 1 ]
}

# A lib synced before control-facts.sh existed, with the name set: never
# looser, so PR_UNVERIFIED (no pull request counts as verified) and one
# stderr line. And with every new name unset under set -u: today's.
test_control_facts_lib_absent_and_names_unset() {
  local ok=1 lib out err
  _setup
  lib="$_ws/lib"
  cp -r "$LIB_DIR" "$lib"
  rm -f "$lib/control-facts.sh"
  err=$(cd "$_ws" && FLEET_CONTROL_FACTS_DIR="$_ws/facts" AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=simple \
    bash -c 'source "$1/branch-resolve.sh"; merge_blocked_reason TEST-7' _ "$lib" 2>&1 >/dev/null)
  out=$(cd "$_ws" && FLEET_CONTROL_FACTS_DIR="$_ws/facts" AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=simple \
    bash -c 'source "$1/branch-resolve.sh"; merge_blocked_reason TEST-7' _ "$lib" 2>/dev/null)
  [ "$out" = "pull request not in fleetd's verified set (PR_UNVERIFIED) requires human merge" ] &&
    grep -q 'control-facts.sh is not next to branch-resolve.sh' <<<"$err" || ok=0
  out=$(cd "$_ws" && env -u FLEET_CONTROL_FACTS_DIR -u FLEET_CONTROL_FACTS AUTONOMY=auto MERGE_POLICY="" COMPLEXITY=simple \
    bash -uc 'source "$1/branch-resolve.sh"; merge_blocked_reason TEST-7; echo "rc=$?"' _ "$LIB_DIR" 2>&1)
  [ "$out" = $'\nrc=0' ] || [ "$out" = "rc=0" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

for t in $(declare -F | awk '$3 ~ /^test_/ {print $3}'); do
  _run "$t" "$t"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
