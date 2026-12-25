#!/usr/bin/env bash
# test-env-carry.sh — lib/env-carry.sh (environment-branches, design D7):
# the run of an environment ticket. Real git in a temp dir: a remote with a
# work branch `local` and an environment branch `demo`, a carry of commits
# from local, cherry-picked onto a worktree of demo. lib/env-branches.sh is
# the real one (env-carry.sh sources it).
# Usage: bash test-env-carry.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
EC="$LIB_DIR/env-carry.sh"

exec </dev/null

unset REPOS_ROOT FLEET_PIPELINE_LOG_DIR LOG_FILE TAP_LOG TICKET_ID TICKET_ENV
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

source "$LIB_DIR/manifest-write.sh"

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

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

# _root <name> — a tickets root, a bare remote, a clone `cloud-config` on
# demo (the worktree), ticket CRE-201 with env demo and a carry of the two
# commits C1, C2 made on local. demo's config.txt differs from local's in
# its first line only (three lines apart from the timeout line).
_root() {
  ROOT="$T/$1"
  mkdir -p "$ROOT/logs"
  export REPOS_ROOT="$ROOT" LOG_FILE="$ROOT/logs/CRE-201-pipeline.log" REPO_ENV_BRANCHES="cloud-config=local:demo:uat"
  : >"$LOG_FILE"
  (
    set -e
    git init -q --bare "$ROOT/remote.git"
    git init -q -b local "$ROOT/seed"
    cd "$ROOT/seed"
    printf 'name: local\n\n#\n\ntimeout: 10\n' >config.txt
    printf 'a\n' >other.txt
    git add . && git commit -qm base
    git branch demo
    git switch -q demo
    printf 'name: demo\n\n#\n\ntimeout: 10\n' >config.txt
    git commit -qam "demo values"
    git switch -q local
    printf 'name: local\n\n#\n\ntimeout: 30\n' >config.txt
    git commit -qam "raise the timeout"
    printf 'b\n' >other.txt
    git commit -qam "change other"
    git remote add origin "$ROOT/remote.git"
    git push -q origin local demo
    git clone -q -b demo "$ROOT/remote.git" "$ROOT/cloud-config"
  ) >/dev/null 2>&1
  C1=$(git -C "$ROOT/seed" rev-parse local~1)
  C2=$(git -C "$ROOT/seed" rev-parse local)
  write_ticket_manifest CRE-201 _adhoc chore >/dev/null
  _carry "$C1" "$C2"
}

# _carry <sha>... — the ticket's env_carry for those commits.
_carry() {
  local commits="[]" s
  for s in "$@"; do
    commits=$(jq -c --arg s "$s" '. + [{sha: $s, subject: "x"}]' <<<"$commits")
  done
  set_ticket_env_carry CRE-201 demo "$(jq -nc --argjson c "$commits" \
    '{source: "CRE-123", repo: "cloud-config", work: "local", pr: "acme/cloud-config#5", commits: $c}')" >/dev/null
}

_ec() { bash "$EC" "$@" 2>"$ROOT/stderr"; }

test_apply_picks_with_x_and_keeps_environment_values() {
  _root apply
  local out
  out=$(_ec apply CRE-201 --worktree "$ROOT/cloud-config") || return 1
  grep -qx ENV_CARRY=done <<<"$out" && grep -qx ENV_CARRY_PICKED=2 <<<"$out" || return 1
  # The environment's own value stays, the change comes over.
  [ "$(cat "$ROOT/cloud-config/config.txt")" = "$(printf 'name: demo\n\n#\n\ntimeout: 30')" ] || return 1
  git -C "$ROOT/cloud-config" log -1 --format=%B | grep -qx "(cherry picked from commit $C2)" || return 1
  grep -q '|IMPLEMENT|env-carry|done|cloud-config picked=2 skipped=0$' "$LOG_FILE"
}

test_resume_skips_carried_commits() {
  _root resume
  _ec apply CRE-201 --worktree "$ROOT/cloud-config" >/dev/null || return 1
  local out
  out=$(_ec apply CRE-201 --worktree "$ROOT/cloud-config") || return 1
  grep -qx ENV_CARRY_PICKED=0 <<<"$out" && grep -qx ENV_CARRY_SKIPPED=2 <<<"$out" || return 1
  [ "$(git -C "$ROOT/cloud-config" rev-list --count origin/demo..HEAD)" = 2 ]
}

test_conflict_stops_and_aborts() {
  _root conflict
  # demo changed the same line as C1.
  (
    cd "$ROOT/cloud-config"
    printf 'name: demo\n\n#\n\ntimeout: 20\n' >config.txt
    git commit -qam "demo timeout"
  ) >/dev/null
  local rc=0 head
  head=$(git -C "$ROOT/cloud-config" rev-parse HEAD)
  _ec apply CRE-201 --worktree "$ROOT/cloud-config" >/dev/null || rc=$?
  [ "$rc" = 4 ] || return 1
  [ "$(git -C "$ROOT/cloud-config" rev-parse HEAD)" = "$head" ] &&
    [ -z "$(git -C "$ROOT/cloud-config" status --porcelain)" ] || return 1
  grep -q "|IMPLEMENT|env-carry|fail|CHERRY_PICK_CONFLICT ${C1:0:12} files=1\$" "$LOG_FILE" &&
    grep -q "|META|gate-stop|fail|ENV_CHERRY_PICK_CONFLICT — ${C1:0:12} files=1\$" "$LOG_FILE"
}

test_empty_pick_is_skipped() {
  _root empty
  (
    cd "$ROOT/cloud-config"
    printf 'b\n' >other.txt
    git commit -qam "same change already here"
  ) >/dev/null
  _carry "$C2"
  local out
  out=$(_ec apply CRE-201 --worktree "$ROOT/cloud-config") || return 1
  grep -qx ENV_CARRY_SKIPPED=1 <<<"$out" && [ -z "$(git -C "$ROOT/cloud-config" status --porcelain)" ]
}

test_repo_check_refuses_other_repos() {
  _root refuse
  mkdir -p "$ROOT/platform"
  local rc=0
  TICKET_ENV=demo _ec repo-check CRE-201 "$ROOT/platform" >/dev/null || rc=$?
  [ "$rc" = 3 ] && grep -qx 'an environment ticket changes only environment repos (platform)' "$ROOT/stderr" || return 1
  grep -q '|META|gate-stop|fail|ENV_REPO_REFUSED — an environment ticket changes only environment repos (platform)$' "$LOG_FILE" || return 1
  # A listed repo whose list does not hold the environment.
  rc=0
  TICKET_ENV=prod _ec repo-check CRE-201 "$ROOT/cloud-config" >/dev/null || rc=$?
  [ "$rc" = 3 ] || return 1
  # The carry's own repo, with the manifest's env.
  local out
  out=$(_ec repo-check CRE-201 "$ROOT/cloud-config") || return 1
  grep -qx ENV_REPO_OK=cloud-config <<<"$out" && grep -qx ENV_REPO_BASE=demo <<<"$out"
}

test_repo_check_another_listed_repo_is_refused() {
  _root other-listed
  export REPO_ENV_BRANCHES="cloud-config=local:demo,infra=local:demo"
  mkdir -p "$ROOT/infra"
  local rc=0
  _ec repo-check CRE-201 "$ROOT/infra" >/dev/null || rc=$?
  [ "$rc" = 3 ]
}

test_not_an_environment_ticket() {
  _root none
  write_ticket_manifest CRE-300 _adhoc chore >/dev/null
  local out
  out=$(_ec repo-check CRE-300 "$ROOT/cloud-config") || return 1
  [ "$out" = ENV_CARRY=none ] && [ ! -s "$LOG_FILE" ]
}

test_no_carry_is_unreadable() {
  _root no-carry
  write_ticket_manifest CRE-301 _adhoc chore >/dev/null
  local rc=0
  TICKET_ENV=demo _ec apply CRE-301 --worktree "$ROOT/cloud-config" >/dev/null || rc=$?
  [ "$rc" = 5 ] && grep -q '|META|gate-stop|fail|ENV_CARRY_UNREADABLE — CRE-301 has no readable env_carry$' "$LOG_FILE"
}

test_usage() {
  local rc=0
  bash "$EC" apply CRE-1 2>/dev/null || rc=$?
  [ "$rc" = 2 ]
}

_run test_apply_picks_with_x_and_keeps_environment_values test_apply_picks_with_x_and_keeps_environment_values
_run test_resume_skips_carried_commits test_resume_skips_carried_commits
_run test_conflict_stops_and_aborts test_conflict_stops_and_aborts
_run test_empty_pick_is_skipped test_empty_pick_is_skipped
_run test_repo_check_refuses_other_repos test_repo_check_refuses_other_repos
_run test_repo_check_another_listed_repo_is_refused test_repo_check_another_listed_repo_is_refused
_run test_not_an_environment_ticket test_not_an_environment_ticket
_run test_no_carry_is_unreadable test_no_carry_is_unreadable
_run test_usage test_usage

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
