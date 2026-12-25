#!/usr/bin/env bash
# test-planner-base-branch.sh — planner-base-branch-config group 2:
# planner_base_branch_resolve's detection order (develop → origin/HEAD → main →
# master) on temporary git repos, the explicit-base check, the failure codes,
# the no-repo-ref default, reuse of a persisted detection, the
# argument-parsing check/persist pair, and environment repos
# (REPO_ENV_BRANCHES), which are left out of the detection and the check.
#
# Run: bash ticket-planner/lib/tests/test-planner-base-branch.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-crosscheck-repo-ref.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}
assert_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$3', got '$2'"; fi
}
assert_contains() {
  case "$2" in *"$3"*) pass "$1" ;; *) fail "$1" "'$3' not in '$2'" ;; esac
}

export REPOS_ROOT="${TMPDIR}/repos"
mkdir -p "$REPOS_ROOT"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset BASE_BRANCH

# _repo <name> <branch...> — a repo whose local branches are the given names.
_repo() {
  local name="$1" dir="${REPOS_ROOT}/$1" b
  shift
  git init -q -b "$1" "$dir"
  git -C "$dir" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  for b in "${@:2}"; do git -C "$dir" branch -q "$b"; done
}

# _origin_head <name> <branch> — origin/HEAD → origin/<branch>, without a remote.
_origin_head() {
  local dir="${REPOS_ROOT}/$1"
  git -C "$dir" update-ref "refs/remotes/origin/$2" HEAD
  git -C "$dir" symbolic-ref refs/remotes/origin/HEAD "refs/remotes/origin/$2"
}

# _init <init> <repo...> — a state log with one Discovery repo-ref per repo.
_init() {
  local init="$1" r
  shift
  planner_state_init "$init" "an idea" >/dev/null
  for r in "$@"; do
    planner_state_write "$init" "META" "discovery" "repo-ref" "${r}@HEAD@0000000" >/dev/null
  done
}

_log() { cat "$(planner_state_log "$1")"; }

echo "--- detection order ---"
_repo main-only main
_init INIT-MAIN main-only
assert_eq "main-only repo → main" "$(planner_base_branch_resolve INIT-MAIN)" "main"
assert_contains "detected source line" "$(_log INIT-MAIN)" "|META|base-branch-source|done|detected:main-only=main"
assert_eq "detection persisted as base-branch" "$(planner_config_get INIT-MAIN base-branch)" "main"
assert_eq "second call reuses the persisted value" "$(planner_base_branch_resolve INIT-MAIN)" "main"
assert_eq "second call writes no second source line" \
  "$(_log INIT-MAIN | grep -c '|META|base-branch-source|done|')" "1"

_repo dev-and-main main develop
_origin_head dev-and-main main
_init INIT-DEV dev-and-main
assert_eq "develop beats origin/HEAD=main" "$(planner_base_branch_resolve INIT-DEV)" "develop"

_repo head-only trunk
_origin_head head-only trunk
_init INIT-HEAD head-only
assert_eq "origin/HEAD target when no develop" "$(planner_base_branch_resolve INIT-HEAD)" "trunk"

_repo master-only master
_init INIT-MASTER master-only
assert_eq "master last" "$(planner_base_branch_resolve INIT-MASTER)" "master"

_repo remote-develop main
git -C "${REPOS_ROOT}/remote-develop" update-ref refs/remotes/origin/develop HEAD
_init INIT-RDEV remote-develop
assert_eq "origin/develop counts" "$(planner_base_branch_resolve INIT-RDEV)" "develop"

echo "--- failures ---"
_init INIT-AMB dev-and-main main-only
out=$(planner_base_branch_resolve INIT-AMB 2>&1)
rc=$?
assert_eq "disagreeing repos → rc 1" "$rc" "1"
assert_contains "ambiguous names each repo" "$out" "BASE_BRANCH_AMBIGUOUS: pinned repos disagree on the base branch (dev-and-main=develop,main-only=main)"
assert_contains "ambiguous names the fix" "$out" "--base-branch"
assert_contains "ambiguous fail line" "$(_log INIT-AMB)" "|META|base-branch-source|fail|BASE_BRANCH_AMBIGUOUS"
assert_eq "nothing persisted on failure" "$(planner_config_get INIT-AMB base-branch)" ""

_repo odd-only feature-x
_init INIT-NONE odd-only
out=$(planner_base_branch_resolve INIT-NONE 2>&1)
assert_eq "no candidate branch → rc 1" "$?" "1"
assert_contains "unresolved code" "$out" "BASE_BRANCH_UNRESOLVED: no base branch for odd-only=none"

_init INIT-GONE missing-repo
out=$(planner_base_branch_resolve INIT-GONE 2>&1)
assert_eq "pinned repo with no checkout → rc 1" "$?" "1"
assert_contains "no-checkout named" "$out" "missing-repo=no-checkout"

echo "--- explicit ---"
_init INIT-EXP main-only dev-and-main
planner_config_set INIT-EXP base-branch main >/dev/null
assert_eq "explicit present in every repo" "$(planner_base_branch_resolve INIT-EXP)" "main"
assert_eq "explicit writes no source line" "$(_log INIT-EXP | grep -c 'base-branch-source')" "0"

_init INIT-EXPM main-only
planner_config_set INIT-EXPM base-branch release >/dev/null
out=$(planner_base_branch_resolve INIT-EXPM 2>&1)
assert_eq "explicit missing → rc 1" "$?" "1"
assert_contains "explicit missing names the repo" "$out" "BASE_BRANCH_UNRESOLVED: no base branch for main-only=no-release"

_init INIT-EXPBAD main-only
planner_config_set INIT-EXPBAD base-branch 'x"; rm -rf /' >/dev/null
out=$(planner_base_branch_resolve INIT-EXPBAD 2>&1)
assert_eq "unsafe explicit → rc 1" "$?" "1"
assert_contains "unsafe explicit code" "$out" "BASE_BRANCH_INVALID"

echo "--- no repo-refs ---"
_init INIT-NOREF
assert_eq "no repo-ref → develop" "$(planner_base_branch_resolve INIT-NOREF)" "develop"
assert_contains "default source line" "$(_log INIT-NOREF)" "|META|base-branch-source|done|default"
assert_eq "default is not persisted as config" "$(planner_config_get INIT-NOREF base-branch)" ""

echo "--- name validation ---"
for good in main develop release/1.2 feat_x-y; do
  planner_base_branch_name_valid "$good" && pass "valid: $good" || fail "valid: $good" "rejected"
done
for bad in "" -main 'a b' 'a$b' "a'b" 'a`b' a..b a/ a.lock; do
  planner_base_branch_name_valid "$bad" && fail "invalid: '$bad'" "accepted" || pass "invalid: '$bad'"
done

# The directive checker's rule (ticket-auto-pipeline/docs/branch-directive-schema.md,
# "Branch Name Rules"): lowercase, at most 99 characters. A name it refuses
# is refused here, before any ticket exists.
long99=$(printf 'a%.0s' $(seq 1 99))
planner_base_branch_name_valid "$long99" && pass "valid: 99 characters" || fail "valid: 99 characters" "rejected"
for bad in Develop release/V2 "${long99}a"; do
  planner_base_branch_name_valid "$bad" && fail "invalid: '${bad:0:20}'" "accepted" || pass "invalid: '${bad:0:20}'"
done

_init INIT-EXPUP main-only
planner_config_set INIT-EXPUP base-branch Develop >/dev/null
out=$(planner_base_branch_resolve INIT-EXPUP 2>&1)
assert_eq "explicit base with an uppercase letter → rc 1" "$?" "1"
assert_contains "explicit base with an uppercase letter: code" "$out" "BASE_BRANCH_INVALID"

echo "--- argument parsing check/persist ---"
planner_directive_config_check "Develop" 2>/dev/null && fail "check rejects an uppercase base" "rc 0" || pass "check rejects an uppercase base"
planner_directive_config_check "main" && pass "check accepts a plain base" || fail "check accepts a plain base" "rc $?"
planner_directive_config_check "a b" 2>/dev/null && fail "check rejects a bad base" "rc 0" || pass "check rejects a bad base"
PLANNER_MERGE_POLICY=sometimes planner_directive_config_check "" 2>/dev/null &&
  fail "check rejects a bad merge policy" "rc 0" || pass "check rejects a bad merge policy"
PLANNER_SYNC_POLICY=always planner_directive_config_check "" 2>/dev/null &&
  fail "check rejects a bad sync policy" "rc 0" || pass "check rejects a bad sync policy"

_init INIT-PERSIST
PLANNER_MERGE_POLICY=on-all-children-done PLANNER_SYNC_POLICY=none \
  planner_directive_config_persist INIT-PERSIST release >/dev/null
assert_eq "persist base" "$(planner_config_get INIT-PERSIST base-branch)" "release"
assert_eq "persist merge" "$(planner_config_get INIT-PERSIST merge-policy)" "on-all-children-done"
assert_eq "persist sync none as no-sync (none is the clear marker)" "$(planner_config_get INIT-PERSIST sync-policy)" "no-sync"
_init INIT-EMPTY
env -u PLANNER_MERGE_POLICY -u PLANNER_SYNC_POLICY bash -c \
  'source "$1/planner-crosscheck-repo-ref.sh"; planner_directive_config_persist INIT-EMPTY ""' _ "$LIB_DIR"
assert_eq "empty values write nothing" \
  "$(_log INIT-EMPTY | grep -cE '\|META\|(base-branch|merge-policy|sync-policy)\|')" "0"

echo "--- the project's BASE_BRANCH ---"
_init INIT-PB dev-and-main
assert_eq "BASE_BRANCH=main beats develop" "$(BASE_BRANCH=main planner_base_branch_resolve INIT-PB)" "main"
assert_contains "source names the repo" "$(_log INIT-PB)" "|META|base-branch-source|done|detected:dev-and-main=main"
assert_eq "persisted, so a later call without it keeps main" "$(planner_base_branch_resolve INIT-PB)" "main"

_init INIT-PBMISS dev-and-main
assert_eq "a repo without BASE_BRANCH falls back to the old order" \
  "$(BASE_BRANCH=release planner_base_branch_resolve INIT-PBMISS)" "develop"

_init INIT-PBAMB dev-and-main main-only
assert_eq "both repos have main → one answer" "$(BASE_BRANCH=main planner_base_branch_resolve INIT-PBAMB)" "main"

_init INIT-PBSPLIT dev-and-main master-only
out=$(BASE_BRANCH=main planner_base_branch_resolve INIT-PBSPLIT 2>&1)
assert_eq "one repo lacks it and falls back differently → rc 1" "$?" "1"
assert_contains "still ambiguous, never a guess" "$out" "BASE_BRANCH_AMBIGUOUS"

_init INIT-PBBAD dev-and-main
assert_eq "an invalid BASE_BRANCH is ignored" \
  "$(BASE_BRANCH='-x;rm' planner_base_branch_resolve INIT-PBBAD)" "develop"

# A project base that is a real git name the directive cannot carry is a
# stop, not a silent fall back to another branch.
_repo upper-and-main main Develop
_init INIT-PBUP upper-and-main
out=$(BASE_BRANCH=Develop planner_base_branch_resolve INIT-PBUP 2>&1)
assert_eq "BASE_BRANCH with an uppercase letter → rc 1" "$?" "1"
assert_contains "BASE_BRANCH with an uppercase letter: code" "$out" "BASE_BRANCH_INVALID"
assert_contains "BASE_BRANCH with an uppercase letter: fail line" "$(_log INIT-PBUP)" "|META|base-branch-source|fail|BASE_BRANCH_INVALID"
planner_config_set INIT-PBUP base-branch main >/dev/null
assert_eq "an explicit base gets past it" "$(BASE_BRANCH=Develop planner_base_branch_resolve INIT-PBUP)" "main"

_repo upper-head main Trunk
_origin_head upper-head Trunk
_init INIT-HEADUP upper-head
out=$(planner_base_branch_resolve INIT-HEADUP 2>&1)
assert_eq "origin/HEAD with an uppercase letter → rc 1, no guess" "$?" "1"
assert_contains "origin/HEAD with an uppercase letter: code" "$out" "BASE_BRANCH_UNRESOLVED: no base branch for upper-head=none"

_init INIT-PBEXP main-only dev-and-main
planner_config_set INIT-PBEXP base-branch main >/dev/null
assert_eq "an explicit base still wins" "$(BASE_BRANCH=develop planner_base_branch_resolve INIT-PBEXP)" "main"

_init INIT-PBNOREF
assert_eq "no repo-ref → BASE_BRANCH" "$(BASE_BRANCH=trunk planner_base_branch_resolve INIT-PBNOREF)" "trunk"
assert_contains "no repo-ref source is project" "$(_log INIT-PBNOREF)" "|META|base-branch-source|done|project"

echo "--- environment repos (REPO_ENV_BRANCHES) ---"
_repo bom main develop
_repo cloud-config local demo uat prod
_origin_head cloud-config local
ENVS='cloud-config=local:demo:uat:prod'

_init INIT-ENVCTL bom cloud-config
out=$(BASE_BRANCH=develop REPO_ENV_BRANCHES= planner_base_branch_resolve INIT-ENVCTL 2>&1)
assert_eq "not listed: the two repos disagree → rc 1" "$?" "1"
assert_contains "not listed: ambiguous, as before" "$out" "BASE_BRANCH_AMBIGUOUS"

_init INIT-ENV bom cloud-config
out=$(BASE_BRANCH=develop REPO_ENV_BRANCHES="$ENVS" planner_base_branch_resolve INIT-ENV 2>&1)
assert_eq "bom + listed cloud-config, BASE_BRANCH=develop → develop" "$out" "develop"
assert_contains "the listed repo is left out of the source line" "$(_log INIT-ENV)" "|META|base-branch-source|done|detected:bom=develop"
case "$(_log INIT-ENV)" in *BASE_BRANCH_AMBIGUOUS* | *BASE_BRANCH_UNRESOLVED*) fail "no failure line" "found one" ;; *) pass "no failure line" ;; esac

_init INIT-ENVONLY cloud-config
assert_eq "only the listed repo pinned → the no-repo answer (BASE_BRANCH)" \
  "$(BASE_BRANCH=develop REPO_ENV_BRANCHES="$ENVS" planner_base_branch_resolve INIT-ENVONLY)" "develop"
assert_contains "no-repo source is project" "$(_log INIT-ENVONLY)" "|META|base-branch-source|done|project"

_init INIT-ENVEXP bom cloud-config
planner_config_set INIT-ENVEXP base-branch develop >/dev/null
out=$(REPO_ENV_BRANCHES="$ENVS" planner_base_branch_resolve INIT-ENVEXP 2>&1)
assert_eq "explicit develop, listed cloud-config lacks it → develop" "$out" "develop"
_init INIT-ENVEXPCTL bom cloud-config
planner_config_set INIT-ENVEXPCTL base-branch develop >/dev/null
out=$(REPO_ENV_BRANCHES= planner_base_branch_resolve INIT-ENVEXPCTL 2>&1)
assert_contains "not listed: explicit develop is missing in cloud-config, as before" "$out" "BASE_BRANCH_UNRESOLVED: no base branch for cloud-config=no-develop"

_init INIT-ENVMAL bom cloud-config
out=$(BASE_BRANCH=develop REPO_ENV_BRANCHES='cloud-config=local' planner_base_branch_resolve INIT-ENVMAL 2>&1)
assert_contains "a malformed entry is ignored with a warning" "$out" "env-branches: REPO_ENV_BRANCHES entry 'cloud-config=local' ignored: fewer than 2 branches"
assert_contains "a malformed entry lists nothing" "$out" "BASE_BRANCH_AMBIGUOUS"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
