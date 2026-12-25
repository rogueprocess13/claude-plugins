#!/usr/bin/env bash
# test-env-branches-mixed.sh — one ticket over `bom` (gitflow on develop) and
# `cloud-config`, an environment repo (REPO_ENV_BRANCHES=cloud-config=local:
# demo:uat, no develop branch), with BASE_BRANCH=develop (environment-
# branches, tasks 3.3 to 3.6). Real git, bare origins, no network.
#
# Per repo: the worktree base, the PR base the verify skill passes to
# `gh pr create`, implement-diff-check and plan-base-moved with
# `--base-ref per-repo`, ai-context-prep's base, verify-env-up's touched
# repos and pr-set.sh's PR_NOT_RECORDED check. `bom` uses develop and
# `cloud-config` uses local. Then: --branch local wins for both repos; an
# empty or unset setting is today's single base; a malformed entry is
# ignored with its warning and the rest is used. pr-set-merge.sh and
# ticket_pipeline_merge_state have their own cases (test-pr-set-merge.sh,
# test-manifest-read.sh).
# -u (nounset) intentionally omitted (repo convention).
set -o pipefail
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR LOG_FILE TAP_LOG BASE_REF INTEGRATION_BRANCH
unset TICKET_ENV BRANCH_SOURCE FLEET_PIPELINE_LOG_DIR CLAUDE_CODE_SESSION_ID

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

TMP=$(cd "$(mktemp -d)" && pwd -P)
export TICKET_TMP_DIR="$TMP/scratch"
mkdir -p "$TICKET_TMP_DIR" && chmod 700 "$TICKET_TMP_DIR"
export HOME="$TMP/home"
mkdir -p "$HOME"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
check() { # name expected actual
  if [ "$2" = "$3" ]; then
    echo "PASS: $1"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $1 (expected [$2], got [$3])"
    FAIL=$((FAIL + 1))
  fi
}

CC='cloud-config=local:demo:uat'
D1='2026-01-01T00:00:00Z'

# _origin <name> <branch>... — a bare origin whose branches each hold one
# commit (config.yml), dated $D1, and a clone under $ROOT without origin/HEAD.
_origin() {
  local name="$1" b first=""
  shift
  git init -q --bare "$TMP/origins/$name.git"
  git init -q "$TMP/seed-$name"
  for b in "$@"; do
    if [ -z "$first" ]; then
      git -C "$TMP/seed-$name" checkout -q -b "$b"
      echo "value: $b" >"$TMP/seed-$name/config.yml"
      git -C "$TMP/seed-$name" add config.yml
      GIT_COMMITTER_DATE="$D1" git -C "$TMP/seed-$name" commit -q --date "$D1" -m "init $b"
      first="$b"
    else
      git -C "$TMP/seed-$name" checkout -q -b "$b" "$first"
    fi
    git -C "$TMP/seed-$name" push -q "$TMP/origins/$name.git" "$b"
  done
  git clone -q "$TMP/origins/$name.git" "$ROOT/$name" 2>/dev/null
  git -C "$ROOT/$name" remote set-head origin -d 2>/dev/null || true
}

_setup() {
  ROOT="$TMP/root-$1"
  mkdir -p "$ROOT" "$TMP/origins"
  rm -rf "$TMP/origins"/* "$TMP"/seed-*
  _origin bom develop
  _origin cloud-config local demo uat
  export REPOS_ROOT="$ROOT"
  LOG="$TMP/T-1-pipeline-$1.log"
}

# _ctx <base> <source> [env] — the ticket's branch-context record.
_ctx() {
  printf '%s|META|branch-context|info|base=%s;integration=%s;source=%s;ticket=feat/t-1;uat-policy=per-ticket;merge-policy=;env=%s\n' \
    "$D1" "$1" "$([ "$2" = flag ] && echo "$1")" "$2" "${3:-}" >"$LOG"
}

# _lookup <repo or worktree> — the branch, as the skills ask for it.
_lookup() { bash -c 'source "$1/ticket-env.sh" T-NONE; repo_branch_for_ticket "$2"' _ "$LIB_DIR" "$1"; }

# _worktrees — the ticket's two worktrees, each from its repo's branch.
_worktrees() {
  local r
  for r in bom cloud-config; do
    (
      source "$LIB_DIR/worktree.sh"
      source "$LIB_DIR/ticket-env.sh" T-NONE
      ensure_worktree T-1 "$ROOT/$r" feat/t-1 "$(repo_branch_for_ticket "$ROOT/$r")" >/dev/null
    )
  done
  WB="$ROOT/.ticket-auto/worktrees/T-1/bom"
  WC="$ROOT/.ticket-auto/worktrees/T-1/cloud-config"
}

# _fork_point <worktree> <ref> — rc 0 when HEAD starts at <ref>.
_starts_at() { [ "$(git -C "$1" rev-parse HEAD)" = "$(git -C "$1" rev-parse "$2")" ]; }

_commit() { # worktree
  echo "change" >>"$1/config.yml"
  git -C "$1" commit -qam "change"
  git -C "$1" push -q origin feat/t-1 2>/dev/null
}

echo "=== mixed ticket: bom on develop, cloud-config on local ==="
export BASE_BRANCH=develop BRANCH_SOURCE=default REPO_ENV_BRANCHES="$CC"
unset TICKET_ENV
_setup mixed
_ctx develop default
_worktrees
check "lookup: bom" "develop" "$(_lookup "$ROOT/bom")"
check "lookup: cloud-config" "local" "$(_lookup "$ROOT/cloud-config")"
check "worktree base: bom from origin/develop" "0" "$(_starts_at "$WB" origin/develop && echo 0 || echo 1)"
check "worktree base: cloud-config from origin/local" "0" "$(_starts_at "$WC" origin/local && echo 0 || echo 1)"
check "PR base (gh pr create --base): bom" "develop" "$(_lookup "$WB")"
check "PR base (gh pr create --base): cloud-config" "local" "$(_lookup "$WC")"

out=$(bash "$LIB_DIR/implement-diff-check.sh" --base-ref per-repo --log-file "$LOG" "$WB" "$WC")
check "implement-diff-check per-repo: no commits, no diff" "IMPLEMENT_DIFF=none" "$out"
check "implement-diff-check per-repo: the skip line names both bases" "1" \
  "$(grep -c '|IMPLEMENT|commit-push|skip|no source diff against origin/develop, origin/local — ' "$LOG")"
_commit "$WC"
out=$(bash "$LIB_DIR/implement-diff-check.sh" --base-ref per-repo --log-file "$LOG" "$WB" "$WC")
check "implement-diff-check per-repo: a commit on cloud-config is a diff" "IMPLEMENT_DIFF=present" "$out"
# With one base for every repo, cloud-config has no origin/develop: a ref that
# does not resolve counts as a diff, so the per-repo answer is what matters.
_commit "$WB"

# plan-base-moved: local moves after the plan, develop does not.
git -C "$TMP/seed-cloud-config" checkout -q local
echo "later" >"$TMP/seed-cloud-config/config.yml"
GIT_COMMITTER_DATE=2026-07-01T00:00:00Z git -C "$TMP/seed-cloud-config" commit -qam "later on local" --date 2026-07-01T00:00:00Z
git -C "$TMP/seed-cloud-config" push -q "$TMP/origins/cloud-config.git" local
git -C "$WC" fetch -q origin
echo "Edit config.yml" >"$TMP/plan.md"
out=$(LOG_FILE="$LOG" bash "$LIB_DIR/plan-base-moved.sh" T-1 --base-ref per-repo --log-file "$LOG" \
  --plan "$TMP/plan.md" --since 2026-06-01T00:00:00Z "$WB" "$WC")
check "plan-base-moved per-repo: cloud-config's local moved" "PLAN_BASE_MOVED=yes|PLAN_BASE_MOVED_FILE=cloud-config/config.yml" \
  "$(grep -E '^PLAN_BASE_MOVED(_FILE)?=' <<<"$out" | paste -sd'|' -)"
check "plan-base-moved per-repo: the warning names origin/local" "1" \
  "$(grep -c 'PLAN_BASE_MOVED — 1 file(s) changed on origin/local since the plan' "$LOG")"

# ai-context-prep: each worktree against its own base.
mkdir -p "$TMP/tickets/T-1--x"
: >"$TMP/tickets/T-1--x/notes.md"
out=$(cd "$TMP/tickets" && TAP_LOG="$LOG" bash "$LIB_DIR/ai-context-prep.sh" T-1 --ticket-dir "$TMP/tickets/T-1--x" \
  --worktree "$WB,$WC" --branch feat/t-1 2>/dev/null)
check "ai-context-prep: bom base" "WORKTREE_1_BASE_REF=origin/develop" "$(grep '^WORKTREE_1_BASE_REF=' <<<"$out")"
check "ai-context-prep: cloud-config base" "WORKTREE_2_BASE_REF=origin/local" "$(grep '^WORKTREE_2_BASE_REF=' <<<"$out")"
check "ai-context-prep: cloud-config log has its one commit" "1" \
  "$(sed -n '/^=== REPO 2\/2/,$p' <<<"$out" | sed -n '/^=== GIT LOG ===/,/^=== GIT DIFF ===/p' | grep -c ' change$')"

# verify-env-up: both repos are touched; cloud-config has no develop.
touched=$(TAP_LOG="$LOG" bash -c 'source "$1/verify-env-up.sh" >/dev/null 2>&1; _veu_touched_repos "" feat/t-1' _ "$LIB_DIR")
check "verify-env-up touched repos" "bom cloud-config" "$(printf '%s\n' "$touched" | sort | paste -sd' ' -)"

# pr-set.sh: cloud-config's commits are counted against origin/local.
git -C "$WC" remote set-url origin https://github.com/o/cloud-config.git
git -C "$WB" remote set-url origin https://github.com/o/bom.git
printf '%s|META|pr-created|info|{"pr":5,"url":"https://github.com/o/bom/pull/5","repo":"o/bom"}\n' "$D1" >>"$LOG"
mkdir -p "$TMP/bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
err=$(PATH="$TMP/bin:$PATH" bash "$LIB_DIR/pr-set.sh" list T-1 --log-file "$LOG" 2>&1 >/dev/null)
check "pr-set: PR_NOT_RECORDED counts cloud-config against origin/local" "1" \
  "$(grep -c 'PR_NOT_RECORDED: o/cloud-config has 1 commit(s)' <<<"$err")"

echo "=== --branch local wins for every repo ==="
export BASE_BRANCH=local BRANCH_SOURCE=flag
check "flag: bom" "local" "$(_lookup "$ROOT/bom")"
check "flag: cloud-config" "local" "$(_lookup "$ROOT/cloud-config")"
check "flag: env is ignored" "local" "$(TICKET_ENV=demo _lookup "$ROOT/cloud-config")"

echo "=== an environment ticket: env=demo ==="
export BASE_BRANCH=develop BRANCH_SOURCE=default
check "env demo: cloud-config" "demo" "$(TICKET_ENV=demo _lookup "$ROOT/cloud-config")"
check "env demo: bom keeps develop" "develop" "$(TICKET_ENV=demo _lookup "$ROOT/bom")"

echo "=== empty or unset setting: one base for every repo ==="
git -C "$WB" reset -q --hard origin/develop
for mode in empty unset; do
  if [ "$mode" = empty ]; then export REPO_ENV_BRANCHES=""; else unset REPO_ENV_BRANCHES; fi
  check "$mode: bom" "develop" "$(_lookup "$ROOT/bom")"
  check "$mode: cloud-config" "develop" "$(_lookup "$ROOT/cloud-config")"
  check "$mode: implement-diff-check message as before" "origin/develop" \
    "$(
      rm -f "$TMP/e.log"
      bash "$LIB_DIR/implement-diff-check.sh" --base-ref per-repo --log-file "$TMP/e.log" "$WB" >/dev/null
      sed -n 's/.*no source diff against \(.*\) — .*/\1/p' "$TMP/e.log"
    )"
  check "$mode: no warning" "" "$(bash -c 'source "$1/env-branches.sh"; env_branches_parse; repo_branch_for_ticket x' _ "$LIB_DIR" 2>&1 >/dev/null)"
done

echo "=== a malformed entry is ignored, the rest is used ==="
export REPO_ENV_BRANCHES='bom=develop,cloud-config=local:demo'
err=$(bash -c 'source "$1/ticket-env.sh" T-NONE; env_branches_parse; repo_branch_for_ticket "$2"' _ "$LIB_DIR" "$ROOT/cloud-config" 2>&1 >/dev/null)
check "warning text" "env-branches: REPO_ENV_BRANCHES entry 'bom=develop' ignored: fewer than 2 branches" "$err"
check "malformed bom is not listed: the ticket's base" "main" "$(BASE_BRANCH=main _lookup "$ROOT/bom" 2>/dev/null)"
check "cloud-config still listed" "local" "$(_lookup "$ROOT/cloud-config" 2>/dev/null)"

echo ""
echo "=== Results: $((PASS + FAIL)) tests, $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
