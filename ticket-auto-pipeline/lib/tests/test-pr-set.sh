#!/usr/bin/env bash
# test-pr-set.sh — lib/pr-set.sh: the pull requests of a multi-repo ticket
# (GitHub #1075). Real git worktrees; `gh` is a stub with one JSON file per
# pull request, and `git fetch` is a stub (the origins are GitHub URLs).
# Usage: bash test-pr-set.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PS="$(cd "$SCRIPT_DIR/.." && pwd)/pr-set.sh"
unset LOG_FILE TAP_LOG BASE_BRANCH FLEET_CONTROL_FACTS_DIR FLEET_CONTROL_STATE_DIR
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
REAL_GIT=$(command -v git)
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

# _wt <repo> — a worktree of o/<repo>: develop, and one commit on feat/x.
_wt() {
  local d="$WS/root/.ticket-auto/worktrees/T-1/$1"
  git init -q -b develop "$d"
  git -C "$d" remote add origin "https://github.com/o/$1.git"
  git -C "$d" config user.email t@example.com
  git -C "$d" config user.name t
  git -C "$d" commit -q --allow-empty -m base
  git -C "$d" update-ref refs/remotes/origin/develop HEAD
  git -C "$d" checkout -q -b feat/x
  echo "change in $1" >"$d/$1.txt"
  git -C "$d" add . && git -C "$d" commit -q -m change
  git -C "$d" update-ref refs/remotes/origin/feat/x HEAD
}
_pr() { echo "2026-01-01T00:00:0$1Z|META|pr-created|info|{\"pr\":$3,\"url\":\"https://github.com/o/$2/pull/$3\",\"repo\":\"o/$2\"}" >>"$WS/log"; }
_gh() { printf '{"state":"%s","baseRefName":"develop","headRefName":"feat/x","isCrossRepository":%s}\n' "$3" "${4:-false}" >"$WS/gh/o_$1_$2"; }
_setup() {
  WS=$(cd "$(mktemp -d)" && pwd -P)
  mkdir -p "$WS/root" "$WS/bin" "$WS/gh"
  echo '2026-01-01T00:00:00Z|META|branch-context|info|base=develop;integration=;ticket=feat/x' >"$WS/log"
  : >"$WS/calls"
  echo '{"id": 4242}' >"$WS/gh/answer"
  cat >"$WS/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$WS/calls"
case "\$1 \$2" in
"pr view") f="$WS/gh/\${5/\//_}_\$3"; [ ! -e "\$f.after" ] || [ ! -e "$WS/viewed" ] || f="\$f.after"; : >"$WS/viewed"; case "\$*" in *--jq*) jq -r '.headRefOid + " " + .baseRefName' "\$f" ;; *) cat "\$f" ;; esac ;;
"pr diff") echo "gh diff of \$5#\$3" ;;
"api "*) { [ ! -e "$WS/gh/no-comment" ] || ! grep -q "\$2" "$WS/gh/no-comment"; } && cat "$WS/gh/answer" ;;
*) exit 1 ;;
esac
EOF
  printf '#!/usr/bin/env bash\nfor a in "$@"; do [ "$a" != fetch ] || exit "$(cat "%s/fetch-rc" 2>/dev/null || echo 0)"; done\nexec "%s" "$@"\n' "$WS" "$REAL_GIT" >"$WS/bin/git"
  chmod +x "$WS/bin/gh" "$WS/bin/git"
}
_teardown() { rm -rf "$WS"; }
_two() {
  _setup
  _wt api && _wt web
  _pr 1 api 7 && _pr 2 web 9
  _gh api 7 OPEN && _gh web 9 OPEN
}
_ps() {
  local cmd="$1"
  shift
  RC=0
  OUT=$(PATH="$WS/bin:$PATH" REPOS_ROOT="$WS/root" bash "$PS" "$cmd" T-1 --log-file "$WS/log" "$@" 2>"$WS/err") || RC=$?
}

test_one_repository_prints_nothing_and_asks_nothing() {
  _setup
  _wt api && _pr 1 api 6 && _pr 2 api 7
  local ok=1 c
  echo body >"$WS/body"
  for c in "list" "diff" "comment --body $WS/body" "check-rows --rows $WS/body"; do
    # shellcheck disable=SC2086 # the words of one command line
    _ps $c
    [ "$RC" = 0 ] && [ -z "$OUT" ] || ok=0
  done
  [ ! -s "$WS/calls" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_list_names_each_with_its_worktree_and_one_primary() {
  _two
  _ps list
  local w="$WS/root/.ticket-auto/worktrees/T-1" ok=1
  [ "$RC" = 0 ] && [ "$OUT" = "o/api"$'\t'"7"$'\t'"OPEN"$'\t'"develop"$'\t'"feat/x"$'\t'"$w/api"$'\t'"-"$'\n'"o/web"$'\t'"9"$'\t'"OPEN"$'\t'"develop"$'\t'"feat/x"$'\t'"$w/web"$'\t'"primary" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_primary_is_an_open_one_when_the_latest_is_merged() {
  _two
  _gh web 9 MERGED
  _ps list
  local ok=1
  [ "$(grep -c primary <<<"$OUT")" = 1 ] && grep -q '^o/api.*primary$' <<<"$OUT" || ok=0
  _gh api 7 MERGED
  _ps list
  grep -q '^o/web.*primary$' <<<"$OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_diff_has_both_repositories() {
  _two
  _ps diff
  local ok=1
  [ "$RC" = 0 ] && grep -q '^=== o/api#7 ' <<<"$OUT" && grep -q '^+change in api' <<<"$OUT" && grep -q '^+change in web' <<<"$OUT" || ok=0
  # Branches that cannot be fetched: GitHub's diff, never an old local one.
  echo 1 >"$WS/fetch-rc"
  _ps diff
  [ "$RC" = 0 ] && grep -q '^gh diff of o/web#9' <<<"$OUT" && ! grep -q '^+change' <<<"$OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_an_unreadable_or_forked_pull_request_refuses_the_set() {
  _two
  local ok=1
  _gh web 9 OPEN true
  _ps list
  [ "$RC" = 1 ] && [ -z "$OUT" ] || ok=0
  rm "$WS/gh/o_web_9"
  _ps diff
  [ "$RC" = 1 ] && [ -z "$OUT" ] && grep -q 'o/web#9 cannot be read' "$WS/err" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_a_changed_worktree_without_a_pull_request_refuses() {
  _setup
  _wt api && _wt web && _pr 1 api 7 && _gh api 7 OPEN
  local ok=1
  _ps list
  [ "$RC" = 1 ] && grep -q 'PR_NOT_RECORDED: o/web has 1 commit' "$WS/err" || ok=0
  # No commits of its own: nothing to review there.
  git -C "$WS/root/.ticket-auto/worktrees/T-1/web" reset -q --hard refs/remotes/origin/develop
  _ps list
  [ "$RC" = 0 ] && [ -z "$OUT" ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_comment_goes_to_every_open_one_and_a_failure_is_named() {
  _two
  local ok=1
  echo body >"$WS/body"
  _ps comment --body "$WS/body"
  [ "$RC" = 0 ] && [ "$(grep -c '^api repos/o/.*/comments' "$WS/calls")" = 2 ] || ok=0
  # The number of each comment is logged: pr-review-comment.sh fetch takes
  # the review by it.
  grep -q '|META|pr-review-comment|info|{"repo":"o/api","pr":7,"id":4242}$' "$WS/log" &&
    grep -q '|META|pr-review-comment|info|{"repo":"o/web","pr":9,"id":4242}$' "$WS/log" || ok=0
  # An answer with no number: posted, said, and nothing more is logged.
  echo '{}' >"$WS/gh/answer"
  _ps comment --body "$WS/body"
  [ "$RC" = 0 ] && [ "$(grep -c 'its number is not recorded' "$WS/err")" = 2 ] &&
    [ "$(grep -c '|META|pr-review-comment|info|' "$WS/log")" = 2 ] || ok=0
  echo '{"id": 4242}' >"$WS/gh/answer"
  echo repos/o/api/issues/7/comments >"$WS/gh/no-comment"
  _ps comment --body "$WS/body"
  [ "$RC" = 1 ] && grep -q 'not posted on: o/api#7$' "$WS/err" && grep -q 'posted o/web#9' <<<"$OUT" || ok=0
  _gh api 7 MERGED
  _ps comment --body "$WS/body"
  [ "$RC" = 0 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_check_rows_wants_a_repository_on_each_finding() {
  _two
  local ok=1
  printf '1\tlogin works\t✅\n2\t[o/web] the button\t⚠️\tmajor\n3\t[O/API] the route\t❌\tmajor\n' >"$WS/rows"
  _ps check-rows --rows "$WS/rows"
  [ "$RC" = 0 ] || ok=0
  printf '4\tthe route\t❌\tmajor\n5\t[o/other] x\t⚠️\tnit\n' >>"$WS/rows"
  _ps check-rows --rows "$WS/rows"
  [ "$RC" = 1 ] && grep -q 'row(s) 4,5:' "$WS/err" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_a_gap_in_a_merged_repository_stops_for_a_person() {
  _two
  _gh api 7 MERGED
  local ok=1
  printf '1\t[o/web] the button\t⚠️\tmajor\n2\t[o/api] a name\t⚠️\tnit\n' >"$WS/rows"
  _ps check-rows --rows "$WS/rows"
  [ "$RC" = 0 ] || ok=0
  printf '3\t[O/api] the route\t❌\n' >>"$WS/rows"
  _ps check-rows --rows "$WS/rows"
  [ "$RC" = 3 ] && grep -q 'MERGED_REPO: row(s) 3 need' "$WS/err" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_the_review_records_the_commits_it_read() {
  _two
  local ok=1 api web sha
  api=$(git -C "$WS/root/.ticket-auto/worktrees/T-1/api" rev-parse feat/x)
  web=$(git -C "$WS/root/.ticket-auto/worktrees/T-1/web" rev-parse feat/x)
  _ps diff
  ! grep -q pr-reviewed "$WS/log" || ok=0
  _ps diff --record
  [ "$RC" = 0 ] && grep -q "|META|pr-reviewed|info|o/api#7 $api develop\$" "$WS/log" && grep -q "|o/web#9 $web develop\$" "$WS/log" || ok=0
  # No fetch: the commit comes from GitHub, and one that cannot be read stops.
  echo 1 >"$WS/fetch-rc"
  _ps diff --record
  [ "$RC" = 1 ] && grep -q 'head commit cannot be read' "$WS/err" || ok=0
  sha=$(printf '%040d' 5)
  echo other >"$WS/base"
  echo "$sha" >"$WS/gh/o_api_7"
  echo "$sha" >"$WS/gh/o_web_9"
  # The stub has one answer per pull request; give the set's read its own.
  sed -i 's#^"pr view") .*#"pr view") case "$*" in *headRefOid*) echo '"$sha"' \$(cat '"$WS/base"') ;; *) echo "{\\"state\\":\\"OPEN\\",\\"baseRefName\\":\\"develop\\",\\"headRefName\\":\\"feat/x\\",\\"isCrossRepository\\":false}" ;; esac ;;#' "$WS/bin/gh"
  _ps diff --record
  [ "$RC" = 1 ] && grep -q 'changed during the review' "$WS/err" || ok=0
  echo develop >"$WS/base"
  _ps diff --record
  [ "$RC" = 0 ] && grep -q "|o/api#7 $sha develop\$" "$WS/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
# ── One pull request (merge-at-reviewed-commit, design D2) ─────────────────
# _one [state] [cross] [head] [oid] — a ticket with one worktree (o/app) and
# no set; GitHub's answer for o/app#5.
_one() {
  _setup
  _wt app
  local sha
  sha=$(git -C "$WS/root/.ticket-auto/worktrees/T-1/app" rev-parse feat/x)
  printf '{"state":"%s","baseRefName":"develop","headRefName":"%s","headRefOid":"%s","isCrossRepository":%s}\n' \
    "${1:-OPEN}" "${3:-feat/x}" "${4:-$sha}" "${2:-false}" >"$WS/gh/o_app_5"
  ONE_SHA="$sha"
  ONE_WT="$WS/root/.ticket-auto/worktrees/T-1/app"
}
test_one_pull_request_records_the_commit_it_prints() {
  _one
  local ok=1
  _ps diff --record --pr o/app:5 --worktree "$ONE_WT"
  [ "$RC" = 0 ] && [ "$(head -1 <<<"$OUT")" = "=== o/app#5 $ONE_SHA develop ===" ] &&
    grep -q '^+change in app' <<<"$OUT" &&
    [ "$(grep -c '|META|pr-reviewed|' "$WS/log")" = 1 ] &&
    grep -q "|META|pr-reviewed|info|o/app#5 $ONE_SHA develop\$" "$WS/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_one_pull_request_refusals_write_no_record() {
  local ok=1 c
  for c in fork closed head; do
    case "$c" in
    fork) _one OPEN true ;;
    closed) _one CLOSED ;;
    head) _one OPEN false feat/other ;;
    esac
    _ps diff --record --pr o/app:5 --worktree "$ONE_WT"
    [ "$RC" = 1 ] && ! grep -q pr-reviewed "$WS/log" || {
      echo "  $c: rc $RC" >&2
      ok=0
    }
    _teardown
  done
  [ "$ok" = 1 ]
}
test_one_pull_request_head_moved_during_the_read() {
  local ok=1
  # GitHub's head is not the fetched ref, also after one more read.
  _one OPEN false feat/x "$(printf '%040d' 7)"
  _ps diff --record --pr o/app:5 --worktree "$ONE_WT"
  [ "$RC" = 1 ] && grep -q 'the head moved during the review; read the diff again' "$WS/err" &&
    ! grep -q pr-reviewed "$WS/log" || ok=0
  _teardown
  # The second read agrees with the fetched ref: recorded.
  _one OPEN false feat/x "$(printf '%040d' 7)"
  sed "s/$(printf '%040d' 7)/$ONE_SHA/" "$WS/gh/o_app_5" >"$WS/gh/o_app_5.after"
  _ps diff --record --pr o/app:5 --worktree "$ONE_WT"
  [ "$RC" = 0 ] && grep -q "|o/app#5 $ONE_SHA develop\$" "$WS/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_one_pull_request_without_a_worktree_reads_github_before_and_after() {
  local ok=1 sha
  _one
  _ps diff --record --pr o/app:5
  [ "$RC" = 0 ] && grep -q '^gh diff of o/app#5' <<<"$OUT" && grep -q "|o/app#5 $ONE_SHA develop\$" "$WS/log" || ok=0
  _teardown
  _one
  sha=$(printf '%040d' 8)
  sed "s/$ONE_SHA/$sha/" "$WS/gh/o_app_5" >"$WS/gh/o_app_5.after"
  _ps diff --record --pr o/app:5
  [ "$RC" = 1 ] && grep -q 'the head moved during the review' "$WS/err" && ! grep -q pr-reviewed "$WS/log" || ok=0
  _teardown
  # A worktree whose branches cannot be fetched takes the same path.
  _one
  echo 1 >"$WS/fetch-rc"
  _ps diff --record --pr o/app:5 --worktree "$ONE_WT"
  [ "$RC" = 0 ] && grep -q '^gh diff of o/app#5' <<<"$OUT" || ok=0
  _teardown
  [ "$ok" = 1 ]
}
test_one_pull_request_append_failure_exits_1() {
  local ok=1
  _one
  chmod 444 "$WS/log"
  _ps diff --record --pr o/app:5 --worktree "$ONE_WT"
  [ "$RC" = 1 ] && grep -q 'the reviewed commit was not recorded' "$WS/err" || ok=0
  chmod 644 "$WS/log"
  _teardown
  [ "$ok" = 1 ]
}
test_one_pull_request_bad_pair_is_usage() {
  _one
  _ps diff --record --pr 'o/app#5'
  local rc="$RC"
  _teardown
  [ "$rc" = 2 ]
}
test_usage_is_2() {
  _setup
  local ok=1
  _ps nothing
  [ "$RC" = 2 ] || ok=0
  _ps comment
  [ "$RC" = 2 ] || ok=0
  _teardown
  [ "$ok" = 1 ]
}

# ── A set read from GitHub: the head is read before and after the diff ─────
# test_the_review_records_the_commits_it_read gives every head read the same
# commit, so only its base can differ. Here each head read of a pull request
# has its own answer: line N of $WS/gh/<pr>.heads is the Nth one (`FAIL`: the
# call fails; past the last line: the last line), given through the caller's
# own --jq filter.
_heads_stub() {
  cat >"$WS/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$WS/calls"
case "\$1 \$2" in
"pr view")
  key="\${5/\//_}_\$3"
  case "\$*" in
  *headRefOid*)
    filter="" prev=""
    for a in "\$@"; do
      [ "\$prev" != --jq ] || filter="\$a"
      prev="\$a"
    done
    c=\$((\$(cat "$WS/gh/\$key.n" 2>/dev/null || echo 0) + 1))
    echo "\$c" >"$WS/gh/\$key.n"
    line=\$(sed -n "\${c}p" "$WS/gh/\$key.heads")
    [ -n "\$line" ] || line=\$(tail -1 "$WS/gh/\$key.heads")
    [ "\$line" != FAIL ] || exit 1
    printf '{"headRefOid":"%s","baseRefName":"%s"}\n' "\${line%% *}" "\${line#* }" | jq -r "\$filter"
    ;;
  *) cat "$WS/gh/\$key" ;;
  esac
  ;;
"pr diff") echo "gh diff of \$5#\$3" ;;
*) exit 1 ;;
esac
EOF
}
# _heads <answers of o/api#7> <answers of o/web#9> — "|" between the answers.
_heads() {
  _two
  _heads_stub
  echo 1 >"$WS/fetch-rc"
  tr '|' '\n' <<<"$1" >"$WS/gh/o_api_7.heads"
  tr '|' '\n' <<<"$2" >"$WS/gh/o_web_9.heads"
}
test_a_set_s_head_that_moved_during_the_read_is_not_recorded() {
  local ok=1 a b c
  a=$(printf '%040d' 1) b=$(printf '%040d' 2) c=$(printf '%040d' 3)
  # Control: nothing moves. Two head reads each, and both commits recorded.
  _heads "$a develop" "$c develop"
  _ps diff --record
  [ "$RC" = 0 ] && grep -q "|META|pr-reviewed|info|o/api#7 $a develop\$" "$WS/log" &&
    grep -q "|META|pr-reviewed|info|o/web#9 $c develop\$" "$WS/log" &&
    [ "$(cat "$WS/gh/o_api_7.n")" = 2 ] && [ "$(cat "$WS/gh/o_web_9.n")" = 2 ] || {
    echo "  control: rc $RC" >&2
    ok=0
  }
  _teardown
  # A push between the two reads of the first pull request: nothing recorded.
  _heads "$a develop|$b develop" "$c develop"
  _ps diff --record
  [ "$RC" = 1 ] && grep -q 'o/api#7: its head commit cannot be read, or it changed during the review' "$WS/err" &&
    ! grep -q pr-reviewed "$WS/log" || {
    echo "  first moved: rc $RC $(grep -c pr-reviewed "$WS/log") line(s)" >&2
    ok=0
  }
  _teardown
  # The same for the second one: neither the old nor the new commit of it.
  _heads "$a develop" "$c develop|$b develop"
  _ps diff --record
  [ "$RC" = 1 ] && grep -q 'o/web#9: .*changed during the review' "$WS/err" &&
    ! grep -q 'pr-reviewed|info|o/web#9' "$WS/log" || {
    echo "  second moved: rc $RC" >&2
    ok=0
  }
  _teardown
  # A head read that fails, before or after the diff or both, records nothing.
  local h
  for h in "$a develop|FAIL" "FAIL|$a develop" "FAIL|FAIL"; do
    _heads "$h" "$c develop"
    _ps diff --record
    [ "$RC" = 1 ] && grep -q 'o/api#7: its head commit cannot be read' "$WS/err" && ! grep -q pr-reviewed "$WS/log" || {
      echo "  '$h': rc $RC" >&2
      ok=0
    }
    _teardown
  done
  # Without --record no head is read and nothing is written.
  _heads "$a develop|$b develop" "$c develop"
  _ps diff
  [ "$RC" = 0 ] && [ ! -e "$WS/gh/o_api_7.n" ] && ! grep -q pr-reviewed "$WS/log" || ok=0
  _teardown
  [ "$ok" = 1 ]
}

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do _run "$t"; done
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
