#!/usr/bin/env bash
# test-pr-set-merge.sh — lib/pr-set-merge.sh and its callers: every pull
# request of a multi-repo ticket is merged, or none (GitHub #1075). `gh` is a
# stub that keeps the state of each pull request in a file, so a merge is seen
# by the next read.
# Usage: bash test-pr-set-merge.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
unset LOG_FILE TAP_LOG HB_LOG_FILE AUTONOMY MERGE_POLICY UAT_POLICY UAT_URL COMPLEXITY TICKET_DIR
unset INTEGRATION_BRANCH BASE_BRANCH TICKET_BRANCH REPOS_ROOT FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 _PSM_RETRY_SLEEP=0 AUTO_MERGE_CHECKS_WAIT_SEC=0
PASS=0
FAIL=0
FILTER="${1:-}"
_run() {
  [ -z "$FILTER" ] || [[ "$1" == *"$FILTER"* ]] || return 0
  if "$1"; then
    echo "PASS: $1"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $1"
    FAIL=$((FAIL + 1))
  fi
}

_T=2026-10-01T00:00:0
# _rec <repo> <number>: the ticket's recorded pull request.
_rec() {
  echo "${_T}0Z|META|pr-created|info|{\"pr\":$2,\"url\":\"https://github.com/o/$1/pull/$2\",\"repo\":\"o/$1\"}" >>"$WS/log"
  printf '%s1Z|META|pr-reviewed|info|o/%s#%s %040d main\n' "$_T" "$1" "$2" "$2" >>"$WS/log"
}
# _pr <repo> <number> <state> [head] [base]: what GitHub says.
_pr() {
  local d="$WS/gh/o_$1_$2"
  mkdir -p "$d"
  echo "$3" >"$d/state"
  echo "${4:-feat}" >"$d/head"
  echo "${5:-main}" >"$d/base"
  echo CLEAN >"$d/mergeable"
  echo '[{"name":"ci","state":"SUCCESS","bucket":"pass"}]' >"$d/checks"
  printf '%040d\n' "$2" >"$d/sha"
}
_setup() {
  WS=$(cd "$(mktemp -d)" && pwd -P)
  mkdir -p "$WS/bin" "$WS/gh" "$WS/root"
  : >"$WS/calls"
  : >"$WS/env.sh"
  echo "${_T}0Z|META|branch-context|info|base=main;integration=epic/x;source=default;ticket=feat;uat-policy=per-ticket;merge-policy=" >"$WS/log"
  # The review run the records of _rec belong to (reviewed_commit).
  echo "${_T}0Z|PR-REVIEW|find-pr|start|Finding PR" >>"$WS/log"
  cat >"$WS/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$WS/calls"
case "\$1 \$2" in
"pr view" | "pr checks" | "pr diff") d="$WS/gh/\${5/\//_}_\$3" ;;
"api "*/merge) d=\$(sed -E 's#repos/([^/]+)/([^/]+)/pulls/([0-9]+)/merge#\1_\2_\3#' <<<"\$2") && d="$WS/gh/\$d" ;;
*) exit 0 ;;
esac
[ -d "\$d" ] || exit 1
case "\$1 \$2" in
"pr view")
  case "\$*" in
  *"headRefOid,baseRefName --jq"*) echo "\$(cat "\$d/sha") \$(cat "\$d/base")" ;;
  *mergeStateStatus*) echo "{\"mergeStateStatus\":\"\$(cat "\$d/mergeable")\",\"headRefOid\":\"\$(cat "\$d/sha")\",\"baseRefName\":\"\$(cat "\$d/base")\"}" ;;
  *) echo "{\"state\":\"\$(cat "\$d/state")\",\"baseRefName\":\"\$(cat "\$d/base")\",\"headRefName\":\"\$(cat "\$d/head")\",\"isCrossRepository\":false}" ;;
  esac
  ;;
"pr checks") cat "\$d/checks"; [ ! -e "\$d/checks-err" ] || cat "\$d/checks-err" >&2; [ ! -e "\$d/checks-rc" ] || exit "\$(cat "\$d/checks-rc")" ;;
"pr diff") cat "\$d/diff" 2>/dev/null || true ;;
*)
  [ ! -e "\$d/merge-fails" ] && [ "\${!#}" = "sha=\$(cat "\$d/sha")" ] && [ "\$(cat "\$d/state")" = OPEN ] || exit 1
  echo MERGED >"\$d/state"
  [ ! -e "$WS/after-merge" ] || . "$WS/after-merge"
  ;;
esac
EOF
  chmod +x "$WS/bin/gh"
}
_teardown() { rm -rf "$WS"; }
_review_ok() {
  cat >>"$WS/log" <<EOF
${_T}0Z|META|autonomy|info|auto
${_T}0Z|META|outcome-label|info|Smooth
${_T}1Z|PR-REVIEW|pr-review|waiting|Agent launched
${_T}1Z|PR-REVIEW|checkout-pr|done|$1
${_T}2Z|META|phase-route-anchor|info|PR-REVIEW attempt=1
${_T}2Z|META|phase-result|info|{"phase":"PR-REVIEW","claimed_verdict":"PASS","parse_status":"ok"}
${_T}2Z|PR-REVIEW|pr-review|done|OK — Verdict: all requirements addressed
EOF
}
_two() {
  _setup
  _rec api 7 && _rec web 12
  _pr api 7 OPEN && _pr web 12 OPEN
  _review_ok 12
}
_env() { env PATH="$WS/bin:$PATH" REPOS_ROOT="$WS/root" COMPLEXITY=simple "$@"; }
# _sm [flags]: the script itself.
_sm() {
  RC=0
  OUT=$(cd "$WS" && _env bash "$LIB_DIR/pr-set-merge.sh" --log-file "$WS/log" --pr o/web:12 "$@" T-1 2>"$WS/err") || RC=$?
}
_gate() {
  RC=0
  OUT=$(cd "$WS" && _env AUTONOMY=auto bash "$LIB_DIR/pr-merge-gate.sh" --log-file "$WS/log" --repo o/web --pr 12 \
    --base main --head feat --worktree "$WS/none" T-1 2>"$WS/err") || RC=$?
}
_am() {
  RC=0
  OUT=$(cd "$WS" && _env bash "$LIB_DIR/auto-merge.sh" --env-file "$WS/env.sh" --autonomy auto --complexity simple \
    "$@" T-1 "$WS/log" 2>"$WS/err") || RC=$?
}
_state() { cat "$WS/gh/o_$1/state"; }
_merges() { grep -o '^api repos/o/[a-z]*/pulls/[0-9]*/merge' "$WS/calls" | sed -E 's#.*o/([a-z]*)/pulls/([0-9]*)/merge#\1\2#' | paste -sd, -; }
_reason() { grep -q "^SET_REASON=.*$1" <<<"$OUT"; }

test_one_repository_has_no_set() {
  _setup
  _rec api 7 && _rec api 12 && _pr api 12 OPEN
  local ok=1
  _sm
  [ "$RC" = 5 ] && grep -qx SET_RESULT=none <<<"$OUT" && [ ! -s "$WS/calls" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_all_are_merged_in_the_order_recorded() {
  local ok=1 order
  for order in "api 7 web 12" "web 12 api 7"; do
    _setup
    # shellcheck disable=SC2086 # four words
    set -- $order
    _rec "$1" "$2" && _rec "$3" "$4" && _pr "$1" "$2" OPEN && _pr "$3" "$4" OPEN
    _sm
    [ "$RC" = 0 ] && [ "$(_merges)" = "$1$2,$3$4" ] && grep -qx "SET_REASON=o/$1#$2, o/$3#$4" <<<"$OUT" &&
      [ "$(grep -c '|META|pr-merged|info|o/[a-z]*#[0-9]*$' "$WS/log")" = 2 ] || ok=0
    _teardown
  done
  [ "$ok" = 1 ]
}
test_the_same_number_in_two_repositories() {
  _setup
  _rec api 12 && _rec web 12 && _pr api 12 OPEN && _pr web 12 OPEN
  _sm
  local ok=1
  [ "$RC" = 0 ] && [ "$(_merges)" = api12,web12 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
# _stops <words of the reason> <file> <content>: on either pull request, one
# thing is wrong and nothing is merged.
_stops() {
  local d ok=1
  for d in o_api_7 o_web_12; do
    _two
    printf '%s\n' "$3" >"$WS/gh/$d/$2"
    _sm
    [ "$RC" = "${_STOPS_RC:-3}" ] && [ -z "$(_merges)" ] && _reason "$1" || {
      echo "  $d $2=$3: rc=$RC $OUT"
      ok=0
    }
    _teardown
  done
  [ "$ok" = 1 ]
}
test_one_failing_check_merges_none() { _stops 'checks did not pass' checks '[{"name":"a","bucket":"pass"},{"name":"b","bucket":"fail"}]'; }
test_one_running_check_merges_none() { _stops 'checks are still running' checks '[{"name":"a","bucket":"pending"}]'; }
test_an_unknown_bucket_merges_none() { _stops 'checks did not pass' checks '[{"name":"a"}]'; }
test_unreadable_checks_merge_none() { _stops 'checks could not be read' checks 'HTTP 502'; }
test_a_conflict_merges_none() { _stops 'conflicts with its base' mergeable DIRTY; }
test_a_repository_rule_merges_none() { _stops 'rule of the repository' mergeable BLOCKED; }
test_an_unknown_merge_state_merges_none() { _stops 'does not say' mergeable UNKNOWN; }
test_a_closed_one_merges_none() { _stops 'is closed and not merged' state CLOSED; }
test_another_branch_merges_none() { _stops 'not the ticket branch' head other; }
test_another_base_merges_none() { _stops 'not the base recorded' base develop; }
test_an_integration_pull_request_merges_none() { _stops 'integration pull request' head epic/x; }
test_a_check_named_like_no_checks_merges_none() {
  _two
  local ok=1
  echo 1 >"$WS/gh/o_api_7/checks-rc"
  echo "[{\"name\":\"no checks reported on the 'feat' branch\",\"bucket\":\"fail\"}]" >"$WS/gh/o_api_7/checks"
  _sm
  [ "$RC" = 3 ] && [ -z "$(_merges)" ] && _reason 'checks did not pass' || ok=0
  _teardown
  [ "$ok" = 1 ]
}
# A moved head is exit 6 with its code: the callers review it again
# (merge-at-reviewed-commit, D4).
test_a_commit_that_was_not_reviewed_merges_none() {
  _STOPS_RC=6 _stops 'REVIEWED_HEAD_MOVED: o/.*is not the one that was reviewed' sha "$(printf '%040d' 99)"
}
# Reviewed against another base, then pointed at the recorded one: the commit
# is the same and the diff is not.
test_a_base_changed_after_the_review_merges_none() {
  _two
  sed -i 's/\(pr-reviewed|info|o\/api#7 .*\) main$/\1 other/' "$WS/log"
  _sm
  local ok=1
  [ "$RC" = 6 ] && [ -z "$(_merges)" ] && _reason 'REVIEWED_BASE_MOVED: o/api#7: its base is not' || ok=0
  _teardown
  [ "$ok" = 1 ]
}
# Only a record of the latest review run counts: a record from a review
# before the last `find-pr|start` (an earlier cycle) is no record.
test_a_record_of_an_earlier_review_counts_for_nothing() {
  _two
  sed -i '0,/|PR-REVIEW|find-pr|start|/{/|PR-REVIEW|find-pr|start|/d}' "$WS/log"
  sed -i 's/^\(.*|META|pr-reviewed|info|o\/api#7 .*\)$/\1\n'"${_T}"'1Z|PR-REVIEW|find-pr|start|Finding PR/' "$WS/log"
  _sm
  local ok=1
  [ "$RC" = 6 ] && [ -z "$(_merges)" ] && _reason 'REVIEWED_COMMIT_UNRECORDED: o/api#7' || ok=0
  # pr-merge-gate.sh and auto-merge.sh send it back to review.
  _gate
  [ "$RC" = 3 ] && grep -q '|PR-REVIEW|merge-decision|done|blocked: REVIEWED_COMMIT_UNRECORDED: o/api#7' "$WS/log" &&
    ! grep -q 'issues/12/comments' "$WS/calls" || ok=0
  _am
  [ "$RC" = 5 ] && grep -q '|META|pr-auto-merge|skip|REVIEWED_COMMIT_UNRECORDED: o/api#7.*, not auto-merging$' "$WS/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_no_recorded_base_merges_none() {
  _two
  sed -i 's/base=main;//' "$WS/log"
  _sm
  local ok=1
  [ "$RC" = 3 ] && [ -z "$(_merges)" ] && _reason 'no base branch recorded' || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_a_bad_head_commit_merges_none() { _stops 'head commit could not be read' sha nope; }
test_conflict_markers_merge_none() {
  _stops 'conflict markers' diff $'diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1,5 @@\n+<<<<<<< HEAD\n+a\n+=======\n+b\n+>>>>>>> c'
}
test_checks_while_running_exit_8_and_none_reported() {
  _two
  local ok=1
  echo '[{"name":"a","bucket":"pending"}]' >"$WS/gh/o_api_7/checks"
  echo 8 >"$WS/gh/o_api_7/checks-rc"
  _sm
  [ "$RC" = 3 ] && _reason 'o/api#7: its checks are still running' || ok=0
  : >"$WS/gh/o_api_7/checks"
  echo "no checks reported on the 'feat' branch" >"$WS/gh/o_api_7/checks-err"
  echo 1 >"$WS/gh/o_api_7/checks-rc"
  _sm
  [ "$RC" = 0 ] && [ "$(_merges)" = api7,web12 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_an_unreadable_one_merges_none() {
  _two
  rm -r "$WS/gh/o_api_7"
  _sm
  local ok=1
  [ "$RC" = 3 ] && [ -z "$(_merges)" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_the_reviewed_one_must_be_in_the_set() {
  _two
  _sm --pr o/web:99
  local ok=1
  [ "$RC" = 3 ] && [ -z "$(_merges)" ] && _reason 'not one of the ticket' || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_a_failure_in_between_is_finished_by_the_next_call() {
  _two
  local ok=1
  : >"$WS/gh/o_web_12/merge-fails"
  _sm
  [ "$RC" = 4 ] && [ "$(_state api_7)" = MERGED ] && [ "$(_state web_12)" = OPEN ] &&
    _reason 'o/web#12 failed; merged: o/api#7; not merged: o/web#12$' || ok=0
  rm "$WS/gh/o_web_12/merge-fails"
  : >"$WS/calls"
  _sm
  [ "$RC" = 0 ] && [ "$(_merges)" = web12 ] && [ "$(_state web_12)" = MERGED ] || ok=0
  : >"$WS/calls"
  _sm
  [ "$RC" = 0 ] && grep -qx SET_RESULT=already <<<"$OUT" && [ -z "$(_merges)" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_a_base_changed_between_two_merges_stops() {
  _two
  echo "echo other >'$WS/gh/o_web_12/base'" >"$WS/after-merge"
  _sm
  local ok=1
  [ "$RC" = 4 ] && [ "$(_merges)" = api7 ] && _reason 'o/web#12 changed during the merge; merged: o/api#7; not merged: o/web#12$' || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_dry_run_merges_nothing() {
  _two
  _sm --dry-run
  local ok=1
  [ "$RC" = 0 ] && [ -z "$(_merges)" ] && _reason 'would merge o/api#7, o/web#12' || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_control_facts_want_every_one_verified() {
  _two
  local ok=1 prs
  mkdir "$WS/facts"
  # fleetd's reviewed fact (merge-at-reviewed-commit, D7): each pull
  # request's commit and base as fleetd read them at the review.
  local both
  both=$(printf 'o/api#7:%040d:main,o/web#12:%040d:main' 7 12)
  for prs in o/web:12 no-reviewed o/api:7,o/web:12; do
    if [ "$prs" = no-reviewed ]; then
      # Every one verified, but no reviewed fact for o/api#7 (security
      # review: the set path asks the fact like the other paths).
      printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_PRS=o/api:7,o/web:12\nCONTROL_REVIEWED=%s\n' \
        "$(printf 'o/web#12:%040d:main' 12)" >"$WS/facts/T-1.facts"
    else
      printf 'CONTROL_FACTS_V=1\nCONTROL_FACTS_STATE=ok\nCONTROL_PRS=%s\nCONTROL_REVIEWED=%s\n' "$prs" "$both" \
        >"$WS/facts/T-1.facts"
    fi
    RC=0
    OUT=$(cd "$WS" && _env FLEET_CONTROL_FACTS_DIR="$WS/facts" bash "$LIB_DIR/pr-set-merge.sh" \
      --log-file "$WS/log" --pr o/web:12 T-1 2>/dev/null) || RC=$?
    case "$prs" in
    o/web:12) [ "$RC" = 3 ] && [ -z "$(_merges)" ] && _reason 'o/api#7: .*PR_UNVERIFIED' || ok=0 ;;
    no-reviewed) [ "$RC" = 6 ] && [ -z "$(_merges)" ] && _reason 'REVIEWED_HEAD_MOVED: o/api#7' || ok=0 ;;
    *) [ "$RC" = 0 ] && [ "$(_merges)" = api7,web12 ] || ok=0 ;;
    esac
  done
  _teardown
  [ "$ok" = 1 ]
}

# fleetd's call: exactly the pull requests it judged, and no worktree.
test_control_mode_checks_the_judged_set_without_a_worktree() {
  _two
  local ok=1
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/git.calls"\nexit 1\n' "$WS" >"$WS/bin/git"
  chmod +x "$WS/bin/git"
  mkdir -p "$WS/root/.ticket-auto/worktrees/T-1/api"
  _sm --control o/web:12
  [ "$RC" = 3 ] && _reason 'not the ones fleetd judged' && [ -z "$(_merges)" ] || ok=0
  printf '%s\n' 'diff --git a/x b/x' '+++ b/x' '@@ -1 +1,5 @@' '+<<<<<<< HEAD' '+=======' '+>>>>>>> c' >"$WS/gh/o_api_7/diff"
  _sm --control o/web:12,O/api:7
  [ "$RC" = 3 ] && _reason 'conflict markers' && [ -z "$(_merges)" ] || ok=0
  rm "$WS/gh/o_api_7/diff"
  # The facts file is not asked: fleetd did that itself.
  FLEET_CONTROL_FACTS_DIR="$WS/no-facts" _sm --control o/web:12,o/api:7
  [ "$RC" = 0 ] && [ -z "$(_merges)" ] &&
    [ "$(grep '^SET_PR=' <<<"$OUT")" = "$(printf 'SET_PR=o/%s %s %040d main\n' api 7 7 web 12 12)" ] && ! grep -v "rev-parse --show-toplevel$" "$WS/git.calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# What fleetd judged wins over the log, which a worker writes.
test_control_mode_takes_branch_and_base_from_fleetd() {
  _two
  local ok=1
  _sm --control o/web:12,o/api:7 --head other
  [ "$RC" = 3 ] && _reason 'not the ticket branch' || ok=0
  _sm --control o/web:12,o/api:7 --head feat --base epic/x
  [ "$RC" = 3 ] && _reason 'not the base recorded' || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# A diff that cannot be read blocks; one GitHub finds too large is read file
# by file, and a file without a patch as a whole.
test_control_mode_scans_a_diff_of_any_size() {
  _two
  local ok=1 d="$WS/gh/o_api_7" sha=1111111111111111111111111111111111111111
  mv "$WS/bin/gh" "$WS/bin/gh-base"
  cat >"$WS/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in
"pr diff 7 "*) cat "$d/diff-err" >&2; exit 1 ;;
"pr view 7 "*changedFiles*) cat "$d/total" ;;
"api --paginate repos/o/api/pulls/7/files"*) cat "$d/files" ;;
"api repos/o/api/git/blobs/$sha "*) cat "$d/blob" ;;
*) exec "$WS/bin/gh-base" "\$@" ;;
esac
EOF
  chmod +x "$WS/bin/gh"
  echo 'HTTP 502' >"$d/diff-err"
  _sm --control o/web:12,o/api:7
  [ "$RC" = 3 ] && _reason 'could not be read' || ok=0
  echo 'HTTP 406: the diff exceeded the maximum number of lines' >"$d/diff-err"
  printf '%s\n' '{"filename":"a","status":"modified","sha":"x","changes":1,"patch":"@@ -1 +1 @@\n+ok"}' \
    "{\"filename\":\"big\",\"status\":\"added\",\"sha\":\"$sha\",\"changes\":9,\"patch\":null}" >"$d/files"
  echo 2 >"$d/total"
  echo fine >"$d/blob"
  _sm --control o/web:12,o/api:7
  [ "$RC" = 0 ] || ok=0
  printf '%s\n' '<<<<<<< HEAD' '=======' '>>>>>>> c' >"$d/blob"
  _sm --control o/web:12,o/api:7
  [ "$RC" = 3 ] && _reason 'conflict markers' || ok=0
  # GitHub listed fewer files than the pull request has.
  echo fine >"$d/blob"
  echo 3 >"$d/total"
  _sm --control o/web:12,o/api:7
  [ "$RC" = 3 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── the callers ─────────────────────────────────────────────────────────────
test_the_review_gate_merges_all() {
  _two
  _gate
  local ok=1
  [ "$RC" = 0 ] && [ "$(_merges)" = api7,web12 ] && grep -qx MERGE_RESULT=merged <<<"$OUT" &&
    grep -q '|PR-REVIEW|merge-decision|done|merged$' "$WS/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_the_review_gate_never_calls_a_part_merged() {
  _two
  local ok=1
  : >"$WS/gh/o_web_12/merge-fails"
  _gate
  [ "$RC" = 4 ] && grep -qx MERGE_RESULT=failed <<<"$OUT" &&
    grep -q '|PR-REVIEW|merge-decision|fail|the merge of o/web#12 failed' "$WS/log" &&
    ! grep -q 'merge-decision|done|merged' "$WS/log" || ok=0
  echo DIRTY >"$WS/gh/o_web_12/mergeable"
  _gate
  [ "$RC" = 3 ] && grep -q 'merge-decision|done|blocked: o/web#12: it has conflicts with its base (already merged: o/api#7)$' "$WS/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_the_review_gate_still_leaves_a_manual_ticket_to_a_person() {
  _two
  sed -i 's/autonomy|info|auto/autonomy|info|manual/' "$WS/log"
  _gate
  local ok=1
  [ "$RC" = 3 ] && [ -z "$(_merges)" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_auto_merge_merges_all_and_finishes_a_part() {
  _two
  local ok=1
  : >"$WS/gh/o_web_12/merge-fails"
  _am
  [ "$RC" = 4 ] && grep -qx AUTO_MERGE=failed <<<"$OUT" && grep -q '|META|pr-auto-merge|skip|MERGE_SET_PARTIAL: ' "$WS/log" &&
    ! grep -q 'pr-auto-merge|done' "$WS/log" || ok=0
  rm "$WS/gh/o_web_12/merge-fails"
  _am --set-only
  [ "$RC" = 0 ] && [ "$(_state web_12)" = MERGED ] && [ "$(grep -c 'pr-auto-merge|done|12$' "$WS/log")" = 1 ] || ok=0
  _am --set-only
  [ "$RC" = 0 ] && [ "$(grep -c 'pr-auto-merge|done|12$' "$WS/log")" = 1 ] || ok=0
  ! grep -q '^pr merge' "$WS/calls" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_auto_merge_waits_for_a_running_check() {
  _two
  local ok=1
  echo '[{"name":"a","bucket":"pending"}]' >"$WS/gh/o_web_12/checks"
  _am
  [ "$RC" = 3 ] && [ -z "$(_merges)" ] && grep -q 'pr-auto-merge|skip|MERGE_SET_BLOCKED: o/web#12: its checks are still running$' "$WS/log" || ok=0
  echo '[{"name":"a","bucket":"pass"}]' >"$WS/gh/o_web_12/checks"
  _am --set-only
  [ "$RC" = 0 ] && [ "$(_merges)" = api7,web12 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
# _resume: the step a new run of the finished ticket starts at.
_resume() {
  cp "$WS/log" "$WS/T-1-pipeline.log"
  echo "${_T}9Z|META|outcome|info|completed: STEP_6" >>"$WS/T-1-pipeline.log"
  (cd "$WS" && _env CLAUDE_SKILLS_LIB="$LIB_DIR" FLEET_PIPELINE_LOG_DIR="$WS" \
    bash "$LIB_DIR/../skills/ticket-detect-resume/detect-resume.sh" T-1 2>/dev/null) |
    sed -n 's/^ *RESUME_STEP: *//p'
}
_merge_state() { (cd "$WS" && _env bash -c 'source "$1/manifest-read.sh"; ticket_pipeline_merge_state T-1 "$2"' _ "$LIB_DIR" "$WS" 2>/dev/null) || true; }
test_a_finished_run_comes_back_for_what_is_left() {
  _two
  local ok=1
  : >"$WS/gh/o_web_12/merge-fails"
  _am
  [ "$(_resume)" = STEP_6 ] && [ "$(_merge_state)" != merged ] || ok=0
  # A person merges the rest.
  echo MERGED >"$WS/gh/o_web_12/state"
  _am --set-only
  [ "$RC" = 0 ] && [ "$(_resume)" = "done" ] || ok=0
  _teardown
  _two
  _am
  [ "$(_resume)" = "done" ] && [ "$(_merge_state)" = merged ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_set_only_is_silent_for_one_repository() {
  _setup
  _rec web 12 && _pr web 12 OPEN && _review_ok 12
  cp "$WS/log" "$WS/before"
  _am --set-only --autonomy manual
  local ok=1
  [ "$RC" = 3 ] && cmp -s "$WS/log" "$WS/before" && [ ! -s "$WS/calls" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
# The ticket never shows Done before its pull requests are merged.
test_the_transition_keeps_the_ticket_in_review() {
  local ok=1 c
  for c in "two epic pr-review-pass-merge-pending" "two per-ticket pr-review-pass-merge-pending" \
    "one epic pr-review-pass-merge-pending" "one per-ticket pr-review-pass-merge-pending"; do
    # shellcheck disable=SC2086 # three words
    set -- $c
    if [ "$1" = two ]; then _two; else _setup && _rec web 12 && _pr web 12 OPEN && _review_ok 12; fi
    printf '#!/usr/bin/env bash\necho "$*" >>"%s/flow.calls"\n' "$WS" >"$WS/flow.sh"
    chmod +x "$WS/flow.sh"
    OUT=$(cd "$WS" && _env AUTONOMY=auto UAT_POLICY="$2" FLOW_RUN_FLOW_SH="$WS/flow.sh" \
      bash "$LIB_DIR/pr-review-transition.sh" --log-file "$WS/log" --pr o/web:12 --verdict pass T-1 2>/dev/null) || ok=0
    grep -qx "TRIGGER=$3" <<<"$OUT" || {
      echo "  $c: $OUT"
      ok=0
    }
    _teardown
  done
  [ "$ok" = 1 ]
}
# environment-branches: each pull request's base is its repo's branch for the
# ticket. web is an environment repo (work branch local), api is not (main).
_env_two() {
  _setup
  echo "${_T}0Z|META|pr-created|info|{\"pr\":7,\"url\":\"https://github.com/o/api/pull/7\",\"repo\":\"o/api\"}" >>"$WS/log"
  printf '%s1Z|META|pr-reviewed|info|o/api#7 %040d main\n' "$_T" 7 >>"$WS/log"
  echo "${_T}0Z|META|pr-created|info|{\"pr\":12,\"url\":\"https://github.com/o/web/pull/12\",\"repo\":\"o/web\"}" >>"$WS/log"
  printf '%s1Z|META|pr-reviewed|info|o/web#12 %040d %s\n' "$_T" 12 "${1:-local}" >>"$WS/log"
  _pr api 7 OPEN && _pr web 12 OPEN feat "${1:-local}"
  _review_ok 12
}
test_env_repo_merges_into_its_work_branch() {
  local ok=1
  _env_two
  REPO_ENV_BRANCHES=web=local:demo:uat _sm
  [ "$RC" = 0 ] && [ "$(_merges)" = "api7,web12" ] || ok=0
  _teardown
  _env_two
  REPO_ENV_BRANCHES= _sm
  [ "$RC" = 3 ] && _reason 'o/web#12: its base is not the base recorded' && [ -z "$(_merges)" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_env_repo_control_mode_prints_each_base() {
  local ok=1
  _env_two
  REPO_ENV_BRANCHES=web=local:demo:uat _sm --control o/web:12,o/api:7
  [ "$RC" = 0 ] && [ -z "$(_merges)" ] &&
    [ "$(grep '^SET_PR=' <<<"$OUT")" = "$(printf 'SET_PR=o/api 7 %040d main\nSET_PR=o/web 12 %040d local\n' 7 12)" ] || ok=0
  _teardown
  # --env and --source win over the record: an environment ticket for demo.
  _env_two demo
  REPO_ENV_BRANCHES=web=local:demo:uat _sm --control o/web:12,o/api:7 --env demo --source default
  [ "$RC" = 0 ] && grep -q "^SET_PR=o/web 12 $(printf '%040d' 12) demo$" <<<"$OUT" || ok=0
  REPO_ENV_BRANCHES=web=local:demo:uat _sm --control o/web:12,o/api:7 --env "" --source default
  [ "$RC" = 3 ] && _reason 'o/web#12: its base is not the base recorded' || ok=0
  _teardown
  # A flag ticket: every repo uses the flag's branch.
  _env_two main
  REPO_ENV_BRANCHES=web=local:demo:uat _sm --control o/web:12,o/api:7 --source flag
  [ "$RC" = 0 ] && grep -q "^SET_PR=o/web 12 $(printf '%040d' 12) main$" <<<"$OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_usage_is_2() {
  _setup
  local ok=1
  _sm --pr nope
  [ "$RC" = 2 ] && [ ! -s "$WS/calls" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do _run "$t"; done
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
