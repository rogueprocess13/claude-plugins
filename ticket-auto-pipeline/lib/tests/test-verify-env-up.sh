#!/usr/bin/env bash
# test-verify-env-up.sh — lib/verify-env-up.sh, ticket-verify Step 1.6
# bring-up (skill-deterministic-extraction 4, staged).
#
# fixtures/verify-env-up/<case>.log / .err / .rc were produced by running the
# pre-extraction ticket-verify SKILL.md Step 1.6 blocks (main @ eacacbf) over
# the workspaces built below — never by the script. Timestamps are masked to
# TS and the workspace path to $WS. Since #865, up_envstart_fail.log and
# up_lock_busy.log also carry the env gate-stop line the script now writes.
#
# Each workspace runs a copy of lib/ in $WS/lib, where verify-worktree.sh is
# a thin stub over the real file (verify-worktree-real.sh): with
# STUB_SERVED_RC set it replaces the port probe, so the served-check branches
# run without a listening dev server. The old blocks reached the same copy
# through $HOME/.claude/skills/lib.
#
# With VERIFY_ENV_UP_TEST_LIB_ONLY=1 the file only defines its helpers.
set -eo pipefail

VE_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VE_LIB_DIR="$(cd "$VE_TEST_DIR/.." && pwd)"
VE_FX="$VE_TEST_DIR/fixtures/verify-env-up"
TID="T-4"

unset LOG_FILE TAP_LOG HB_LOG_FILE CLAUDE_LOG_FILE REPOS_ROOT FLEET_WORKER_PID FLEET_GENERATION \
  VERIFY_SERVED_PORTS VERIFY_ALWAYS_RESTART VERIFY_SERVED_WORKTREE_ENFORCE VERIFY_SERVED_WORKTREE_STRICT LINEAR_API_KEY

# Served-check cases: rc, message, extra env.
VE_SERVED_CASES="sv_ok sv_wrong sv_wrong_noenforce sv_noworktree sv_noworktree_strict sv_undecided sv_undecided_strict"

_ws_new() {
  WS=$(mktemp -d)
  WS=$(cd "$WS" && pwd -P)
  mkdir -p "$WS/logs" "$WS/home/.claude/skills" "$WS/repos" "$WS/lib"
  mkdir -m 700 "$WS/scratch"
  cp "$VE_LIB_DIR"/*.sh "$WS/lib/"
  mv "$WS/lib/verify-worktree.sh" "$WS/lib/verify-worktree-real.sh"
  cat >"$WS/lib/verify-worktree.sh" <<'STUB'
source "$(dirname "${BASH_SOURCE[0]}")/verify-worktree-real.sh"
if [ -n "${STUB_SERVED_RC:-}" ]; then
  verify_served_ports() { echo "${STUB_PORTS:-3000}"; }
  verify_served_check_ports() {
    printf '%b' "${STUB_SERVED_MSG:-}"
    return "$STUB_SERVED_RC"
  }
fi
STUB
  cat >>"$WS/lib/seed-apply.sh" <<'STUB'
if [ -n "${STUB_SEED_RC:-}" ]; then
  seed_apply() {
    SEED_APPLY_MSG="${STUB_SEED_MSG:-}"
    return "$STUB_SEED_RC"
  }
fi
STUB
  ln -s "$WS/lib" "$WS/home/.claude/skills/lib"
  mkdir -p "$WS/home/.claude/skills/ticket-flow" "$WS/tickets"
  cp "$VE_LIB_DIR/../skills/ticket-flow/workflow.json" "$WS/home/.claude/skills/ticket-flow/"
  export FLEET_PIPELINE_LOG_DIR="$WS/logs"
  # env-start.sh stub: records its args and the verify exports, sleeps
  # STUB_ENVSTART_SLEEP, exits STUB_ENVSTART_RC.
  cat >"$WS/tickets/env-start.sh" <<'STUB'
#!/usr/bin/env bash
# reads VERIFY_REPO_PATH_*
{
  echo "args: $*"
  env | grep -E '^(VERIFY_TICKET_ID|VERIFY_REPO_PATH_)' | sort
} >>"${STUB_CALLS:-/dev/null}"
[ -n "${STUB_ENVSTART_SLEEP:-}" ] && sleep "$STUB_ENVSTART_SLEEP"
exit "${STUB_ENVSTART_RC:-0}"
STUB
  export STUB_CALLS="$WS/env-start.calls"
  export HOME="$WS/home" TICKET_TMP_DIR="$WS/scratch" CLAUDE_SKILLS_LIB="$WS/lib"
  export VERIFY_LOCK_FILE="$WS/scratch/ticket-verify.lock" VERIFY_LOCK_TIMEOUT_SECS=5 VERIFY_LOCK_OWNER_PID=$$
  export TAP_LOG="$WS/logs/$TID-pipeline.log"
  : >"$TAP_LOG"
  printf 'REPOS_ROOT = %s\nLOCAL_URL = http://localhost:3000\n' "$WS/repos" >"$WS/CLAUDE.md"
  VEU="$WS/lib/verify-env-up.sh"
}
_ws_rm() {
  [ -n "${WS:-}" ] || return 0
  (source "$WS/lib/verify-lock.sh" && verify_lock_release) >/dev/null 2>&1 || true
  rm -rf "$WS" 2>/dev/null || true
}
_mask() { sed -e "s|$WS|\$WS|g" -e 's/[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z/TS/g'; }
_lock_take() { (source "$WS/lib/verify-lock.sh" && verify_lock_acquire "$TID" 5) >/dev/null 2>&1; }
_lock_held() { (source "$WS/lib/verify-lock.sh" && verify_lock_status) >/dev/null 2>&1; }

_sv_env() { # case -> exports STUB_* and policy env
  export STUB_SERVED_MSG='port 3000: pid 42 cwd=/x|y\nbranch=feat/T-4' STUB_PORTS=3000
  case "$1" in
  sv_ok) export STUB_SERVED_RC=0 ;;
  sv_wrong) export STUB_SERVED_RC=1 ;;
  sv_wrong_noenforce) export STUB_SERVED_RC=1 VERIFY_SERVED_WORKTREE_ENFORCE=false ;;
  sv_noworktree) export STUB_SERVED_RC=4 ;;
  sv_noworktree_strict) export STUB_SERVED_RC=4 VERIFY_SERVED_WORKTREE_STRICT=true ;;
  sv_undecided) export STUB_SERVED_RC=3 ;;
  sv_undecided_strict) export STUB_SERVED_RC=3 VERIFY_SERVED_WORKTREE_STRICT=true ;;
  esac
}
# Worktree cases (stage 2).
VE_WT_CASES="wt_two wt_fallback wt_none wt_bad_branch wt_no_repos_root wt_wired"
VE_BRANCH="feat/T-4-fix"

_mk_repo() { # name: a repo under $WS/repos with $VE_BRANCH pushed to its origin
  local r="$WS/repos/$1" o="$WS/origins/$1.git"
  mkdir -p "$r" "$(dirname "$o")"
  git init -q -b main "$r" 2>/dev/null || git init -q "$r"
  git -C "$r" config user.email t@t
  git -C "$r" config user.name T
  echo hi >"$r/README.md"
  git -C "$r" add -A
  git -C "$r" commit -qm init --no-gpg-sign
  git init -q --bare "$o"
  git -C "$r" remote add origin "$o"
  git -C "$r" push -q origin main 2>/dev/null
  git -C "$r" checkout -qb "$VE_BRANCH"
  echo change >"$r/f.txt"
  git -C "$r" add -A
  git -C "$r" commit -qm change --no-gpg-sign
  git -C "$r" push -q origin "$VE_BRANCH" 2>/dev/null
  git -C "$r" checkout -q main
}

# Sets WT_SERVICES (what the old block's placeholder held), WT_ARGS (the
# script's extra flags) and WT_BRANCH.
_wt_case() {
  WT_BRANCH="$VE_BRANCH" WT_ARGS=() WT_SERVICES=""
  printf '#!/bin/sh\necho start\n' >"$WS/tickets/env-start.sh"
  case "$1" in
  wt_two)
    _mk_repo svc-a
    _mk_repo svc-b
    WT_SERVICES="svc-a svc-b"
    WT_ARGS=(--services "svc-a svc-b")
    ;;
  wt_fallback)
    _mk_repo svc-a
    _mk_repo svc-b
    mkdir -p "$WS/repos/not-a-repo"
    WT_SERVICES="svc-a svc-b"
    ;;
  wt_none)
    WT_SERVICES="nope"
    WT_ARGS=(--services "nope")
    ;;
  wt_bad_branch)
    _mk_repo svc-a
    WT_BRANCH="feat/T-4-missing"
    WT_SERVICES="svc-a"
    WT_ARGS=(--services "svc-a")
    ;;
  wt_no_repos_root)
    printf 'LOCAL_URL = http://localhost:3000\n' >"$WS/CLAUDE.md"
    WT_SERVICES="svc-a"
    WT_ARGS=(--services "svc-a")
    ;;
  wt_wired)
    _mk_repo svc-a
    printf '#!/bin/sh\n: "${VERIFY_REPO_PATH_SVC_A:-}"\n' >"$WS/tickets/env-start.sh"
    WT_SERVICES="svc-a"
    WT_ARGS=(--services "svc-a")
    ;;
  esac
}

# up cases (stage 3). Sets UP_SERVICES and the stub env.
VE_UP_CASES="up_ok_all up_ok_services up_envstart_fail up_served_wrong up_seed_fail up_lock_busy"
_up_case() {
  UP_SERVICES=""
  _mk_repo svc-a
  _mk_repo svc-b
  export STUB_SERVED_RC=0 STUB_SERVED_MSG='port 3000: ok' STUB_PORTS=3000
  case "$1" in
  up_ok_services) UP_SERVICES="svc-a" ;;
  up_envstart_fail) export STUB_ENVSTART_RC=7 ;;
  up_served_wrong) export STUB_SERVED_RC=1 STUB_SERVED_MSG='port 3000: other checkout' ;;
  up_seed_fail) export STUB_SEED_RC=1 STUB_SEED_MSG='T-3: make seed-demo exited 2' ;;
  up_lock_busy)
    (VERIFY_LOCK_OWNER_PID=$$ source "$WS/lib/verify-lock.sh" && verify_lock_acquire T-9 5) >/dev/null 2>&1
    export VERIFY_LOCK_TIMEOUT_SECS=1
    ;;
  esac
}
_up_unenv() { unset STUB_SERVED_RC STUB_SERVED_MSG STUB_PORTS STUB_ENVSTART_RC STUB_SEED_RC STUB_SEED_MSG STUB_ENVSTART_SLEEP; }
_lock_ticket() { sed -n 's/^ticket=//p' "$VERIFY_LOCK_FILE.info" 2>/dev/null || true; }
_outbox() { jq -c '[.event, .data.reason]' "$WS/logs/$TID-outbox.jsonl" 2>/dev/null || true; }

_sv_unenv() { unset STUB_SERVED_RC STUB_SERVED_MSG STUB_PORTS VERIFY_SERVED_WORKTREE_ENFORCE VERIFY_SERVED_WORKTREE_STRICT; }

[ "${VERIFY_ENV_UP_TEST_LIB_ONLY:-0}" = 1 ] && return 0

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_same() { # label want got
  if [ "$2" = "$3" ]; then _ok "$1"; else
    _ko "$1"
    diff <(echo "$2") <(echo "$3") | sed 's/^/    /' || true
  fi
}

echo "=== stage 1: served-check parity with the Step 1.6b served block ==="
for c in $VE_SERVED_CASES; do
  _ws_new
  _lock_take
  _sv_env "$c"
  rc=0
  (cd "$WS" && bash "$VEU" served-check "$TID" --local-url "http://localhost:3000") 2>"$WS/err" || rc=$?
  _sv_unenv
  _same "$c: log" "$(cat "$VE_FX/$c.log")" "$(_mask <"$TAP_LOG")"
  _same "$c: stderr" "$(cat "$VE_FX/$c.err")" "$(_mask <"$WS/err")"
  _same "$c: exit" "$(cat "$VE_FX/$c.rc")" "$rc"
  held=free
  _lock_held && held=held
  _same "$c: lock" "$(cat "$VE_FX/$c.lock")" "$held"
  _ws_rm
done

echo "=== stage 2: worktrees parity with the Step 1.6a4 block ==="
for c in $VE_WT_CASES; do
  _ws_new
  _lock_take
  _wt_case "$c"
  rc=0
  (cd "$WS" && bash "$VEU" worktrees "$TID" --branch "$WT_BRANCH" "${WT_ARGS[@]}" --tickets-root "$WS/tickets") 2>"$WS/err" || rc=$?
  _same "$c: log" "$(cat "$VE_FX/$c.log")" "$(_mask <"$TAP_LOG")"
  _same "$c: exit" "$(cat "$VE_FX/$c.rc")" "$rc"
  held=free
  _lock_held && held=held
  _same "$c: lock" "$(cat "$VE_FX/$c.lock")" "$held"
  case "$c" in
  wt_two | wt_fallback)
    [ -d "$WS/repos/.verify-worktrees/svc-a/$TID" ] && [ -d "$WS/repos/.verify-worktrees/svc-b/$TID" ] &&
      _ok "$c: both worktrees exist" || _ko "$c: worktrees missing"
    [ "$(git -C "$WS/repos/.verify-worktrees/svc-a/$TID" rev-parse HEAD)" = "$(git -C "$WS/repos/svc-a" rev-parse "$VE_BRANCH")" ] &&
      _ok "$c: worktree is at the ticket branch" || _ko "$c: worktree HEAD"
    ;;
  esac
  _ws_rm
done

echo "=== stage 2: a git tickets root under REPOS_ROOT is never a verify repo (#763) ==="
# The tickets root may be its own git repo (plans are committed there). It
# has no ticket branch, so with no --services it must be left out of "every
# git repo under REPOS_ROOT" rather than gate-stop VERIFY_WORKTREE_FAILED.
for how in flag cwd; do
  _ws_new
  _lock_take
  _mk_repo svc-a
  mkdir -p "$WS/repos/tickets"
  git init -q "$WS/repos/tickets"
  git -C "$WS/repos/tickets" -c user.email=t@t -c user.name=T commit -q --allow-empty -m init --no-gpg-sign
  printf '#!/bin/sh\n: "${VERIFY_REPO_PATH_SVC_A:-}"\n' >"$WS/repos/tickets/env-start.sh"
  rc=0
  if [ "$how" = flag ]; then
    (cd "$WS" && bash "$VEU" worktrees "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/repos/tickets") 2>"$WS/err" || rc=$?
  else
    (cd "$WS/repos/tickets" && bash "$VEU" worktrees "$TID" --branch "$VE_BRANCH" --claude-md "$WS/CLAUDE.md") 2>"$WS/err" || rc=$?
  fi
  _same "git tickets root ($how): exit" 0 "$rc"
  ! grep -q 'VERIFY_WORKTREE_FAILED' "$TAP_LOG" && _ok "git tickets root ($how): no VERIFY_WORKTREE_FAILED" || _ko "git tickets root ($how): $(cat "$TAP_LOG")"
  grep -q '|VERIFY|worktree-setup|done|1 worktree(s) ready' "$TAP_LOG" && _ok "git tickets root ($how): one worktree, the code repo" || _ko "git tickets root ($how): $(cat "$TAP_LOG")"
  [ -d "$WS/repos/.verify-worktrees/svc-a/$TID" ] && [ ! -e "$WS/repos/.verify-worktrees/tickets" ] &&
    _ok "git tickets root ($how): no worktree of the tickets repo" || _ko "git tickets root ($how): worktree dirs"
  _ws_rm
done

echo "=== stage 2: with no --services, a repo with no ticket branch is skipped (#865) ==="
# A layout without microservices/ gives Step 1.6a an empty service list. The
# fallback must only take repos the ticket branch exists in: an untouched
# sibling repo (no branch locally or on origin) is skipped, not gate-stopped.
_ws_new
_lock_take
_mk_repo app
_mk_repo platform
git -C "$WS/repos/platform" checkout -q main
git -C "$WS/repos/platform" branch -qD "$VE_BRANCH"
git -C "$WS/repos/platform" push -q origin --delete "$VE_BRANCH" 2>/dev/null || true
rc=0
(cd "$WS" && bash "$VEU" worktrees "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/tickets") 2>"$WS/err" || rc=$?
_same "no-branch repo: exit" 0 "$rc"
! grep -q 'VERIFY_WORKTREE_FAILED' "$TAP_LOG" && _ok "no-branch repo: no VERIFY_WORKTREE_FAILED" || _ko "no-branch repo: $(cat "$TAP_LOG")"
grep -q '|VERIFY|worktree-setup|done|1 worktree(s) ready' "$TAP_LOG" && _ok "no-branch repo: one worktree, the touched repo" || _ko "no-branch repo: $(cat "$TAP_LOG")"
[ -d "$WS/repos/.verify-worktrees/app/$TID" ] && [ ! -e "$WS/repos/.verify-worktrees/platform" ] &&
  _ok "no-branch repo: no worktree of the untouched repo" || _ko "no-branch repo: worktree dirs"
grep -q '|META|verify-worktree-skip|info|platform: no branch' "$TAP_LOG" && _ok "no-branch repo: skip logged" || _ko "no-branch repo: $(cat "$TAP_LOG")"
_ws_rm

echo "=== stage 2: repos one level deeper under REPOS_ROOT (#989) ==="
# REPOS_ROOT/<group>/<repo>: a named service resolves to the one repo of that
# name one level down; the fallback finds such repos too. The worktree and
# VERIFY_REPO_PATH_<SLUG> stay keyed on the repo's own name.
_wt_nested() { # label services want-count
  rc=0
  (cd "$WS" && bash "$VEU" worktrees "$TID" --branch "$VE_BRANCH" ${2:+--services "$2"} --tickets-root "$WS/tickets") 2>"$WS/err" || rc=$?
  _same "$1: exit" 0 "$rc"
  grep -q "|VERIFY|worktree-setup|done|$3 worktree(s) ready" "$TAP_LOG" && _ok "$1: $3 worktree(s)" || _ko "$1: $(cat "$TAP_LOG")"
}
_ws_new
_lock_take
_mk_repo microservices/svc-a
_wt_nested "nested named" "svc-a" 1
! grep -q 'VERIFY_WORKTREE_NONE' "$TAP_LOG" && _ok "nested named: no VERIFY_WORKTREE_NONE" || _ko "nested named: $(cat "$TAP_LOG")"
[ "$(git -C "$WS/repos/.verify-worktrees/svc-a/$TID" rev-parse HEAD 2>/dev/null)" = "$(git -C "$WS/repos/microservices/svc-a" rev-parse "$VE_BRANCH")" ] &&
  _ok "nested named: worktree svc-a at the ticket branch" || _ko "nested named: worktree HEAD"
_same "nested named: env-start contract" "export VERIFY_REPO_PATH_SVC_A=$WS/repos/.verify-worktrees/svc-a/$TID" \
  "$(REPOS_ROOT="$WS/repos" bash -c 'source "$1/verify-worktree.sh"; verify_worktree_exports "$2"' _ "$WS/lib" "$TID" | grep REPO_PATH)"
_ws_rm

_ws_new
_lock_take
_mk_repo microservices/svc-a
_mk_repo svc-b
mkdir -p "$WS/repos/microservices/notes"
_wt_nested "nested fallback" "" 2
[ -d "$WS/repos/.verify-worktrees/svc-a/$TID" ] && [ -d "$WS/repos/.verify-worktrees/svc-b/$TID" ] &&
  _ok "nested fallback: both worktrees exist" || _ko "nested fallback: worktrees missing"
_ws_rm

# _wt_stop label services: no worktree made while a repo holds the ticket's
# commits — a VERIFY_WORKTREE_NONE gate-stop, lock released, exit 1 (#989).
_wt_stop() {
  rc=0
  (cd "$WS" && bash "$VEU" worktrees "$TID" --branch "$VE_BRANCH" ${2:+--services "$2"} --tickets-root "$WS/tickets") 2>"$WS/err" || rc=$?
  _same "$1: exit" 1 "$rc"
  grep -q '|META|gate-stop|fail|VERIFY_WORKTREE_NONE — ' "$TAP_LOG" && ! grep -q '|META|gate-warn|warn|VERIFY_WORKTREE_NONE' "$TAP_LOG" &&
    _ok "$1: VERIFY_WORKTREE_NONE gate-stop" || _ko "$1: $(cat "$TAP_LOG")"
  ! grep -q '|VERIFY|worktree-setup|done|' "$TAP_LOG" && ! _lock_held &&
    _ok "$1: stopped, lock released" || _ko "$1: $(cat "$TAP_LOG")"
}
_ws_new
_lock_take
_mk_repo microservices/svc-a
_mk_repo endpoints/svc-a
_wt_stop "ambiguous named" "svc-a"
grep -q '|META|verify-worktree-skip|info|svc-a: 2 repos with this name' "$TAP_LOG" && _ok "ambiguous named: logged, none chosen" || _ko "ambiguous named: $(cat "$TAP_LOG")"
[ ! -d "$WS/repos/.verify-worktrees/svc-a" ] && _ok "ambiguous named: no worktree" || _ko "ambiguous named: worktree made"
: >"$TAP_LOG"
_lock_take
_wt_stop "ambiguous fallback" ""
[ "$(grep -c '|META|verify-worktree-skip|info|.*another repo under REPOS_ROOT has the name svc-a' "$TAP_LOG")" = 2 ] &&
  _ok "ambiguous fallback: both left out, logged" || _ko "ambiguous fallback: $(cat "$TAP_LOG")"
_ws_rm

echo "=== stage 2: VERIFY_WORKTREE_NONE stops only for a touched repo (#989) ==="
_ws_new
_lock_take
_mk_repo svc-a
_wt_stop "touched repo, wrong service named" "nope"
grep -q 'VERIFY_WORKTREE_NONE — feat/T-4-fix has commits in svc-a ' "$TAP_LOG" && _ok "touched repo: the stop names the repo" || _ko "touched repo: $(cat "$TAP_LOG")"
_ws_rm

_ws_new
_lock_take
_mk_repo svc-a
# The ticket branch exists but holds nothing its base does not: untouched.
git -C "$WS/repos/svc-a" push -q -f origin "main:$VE_BRANCH" 2>/dev/null
git -C "$WS/repos/svc-a" branch -qf "$VE_BRANCH" main
_wt_nested "branch with no commits" "nope" 0
grep -q '|META|gate-warn|warn|VERIFY_WORKTREE_NONE' "$TAP_LOG" && ! grep -q 'gate-stop' "$TAP_LOG" &&
  _ok "branch with no commits: still only the warning" || _ko "branch with no commits: $(cat "$TAP_LOG")"
_ws_rm

_ws_new
_lock_take
_mk_repo svc-a
# The router resolved an epic branch as the base, and the ticket branch holds
# nothing beyond it: untouched, even though main is behind both.
git -C "$WS/repos/svc-a" push -q -f origin "refs/remotes/origin/$VE_BRANCH:refs/heads/epic/x" 2>/dev/null ||
  git -C "$WS/repos/svc-a" push -q -f origin "$VE_BRANCH:refs/heads/epic/x" 2>/dev/null
git -C "$WS/repos/svc-a" fetch -q origin 2>/dev/null
echo "2026-10-01T00:00:00Z|META|branch-context|info|base=epic/x;integration=epic/x;source=directive;ticket=$VE_BRANCH" >>"$TAP_LOG"
_wt_nested "epic base" "nope" 0
grep -q '|META|gate-warn|warn|VERIFY_WORKTREE_NONE' "$TAP_LOG" && ! grep -q 'gate-stop' "$TAP_LOG" &&
  _ok "epic base: the resolved base is used, only the warning" || _ko "epic base: $(cat "$TAP_LOG")"
_ws_rm

echo "=== stage 2: the VERIFY_ALWAYS_RESTART service is always restarted, so its commits get a worktree too ==="
# Step 1.6a never lists the service VERIFY_ALWAYS_RESTART names (web-app
# here) and `up` restarts it with every service list. _fe_up <services>: one
# `up` run; the env-start.sh stub records its arguments and the
# VERIFY_REPO_PATH_* it was given. FE_SETTING is the setting's value for the
# run (empty: not set).
FE_SETTING=web-app
_fe_up() {
  rc=0
  export STUB_SERVED_RC=0 STUB_SERVED_MSG='port 3000: ok' STUB_PORTS=3000
  (cd "$WS" && VERIFY_ALWAYS_RESTART="$FE_SETTING" bash "$VEU" up "$TID" --branch "$VE_BRANCH" --services "$1" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>"$WS/err" || rc=$?
  _up_unenv
}
_fe_wt() { echo "$WS/repos/.verify-worktrees/web-app/$TID"; }
_ws_new
_mk_repo svc-a
_mk_repo web-app
_fe_up "svc-a"
_same "web-app with commits: exit" 0 "$rc"
grep -qx 'args: --restart svc-a web-app' "$STUB_CALLS" && grep -qx "VERIFY_REPO_PATH_WEB_APP=$(_fe_wt)" "$STUB_CALLS" &&
  _ok "web-app with commits: env-start.sh gets its verify worktree" || _ko "web-app with commits: $(cat "$STUB_CALLS" 2>/dev/null)"
[ "$(git -C "$(_fe_wt)" rev-parse HEAD 2>/dev/null)" = "$(git -C "$WS/repos/web-app" rev-parse "origin/$VE_BRANCH")" ] &&
  _ok "web-app with commits: the worktree is at the branch tip" || _ko "web-app with commits: worktree head"
grep -q '|VERIFY|worktree-setup|done|2 worktree(s) ready for feat/T-4-fix (web-app added' "$TAP_LOG" &&
  _ok "web-app with commits: the log line says it was added" || _ko "web-app with commits: $(cat "$TAP_LOG")"
_ws_rm

# A branch with nothing beyond its base is not a change: no worktree, as before.
_ws_new
_mk_repo svc-a
_mk_repo web-app
git -C "$WS/repos/web-app" push -q -f origin "main:$VE_BRANCH" 2>/dev/null
git -C "$WS/repos/web-app" branch -qf "$VE_BRANCH" main
_fe_up "svc-a"
_same "web-app branch with no commits: exit" 0 "$rc"
[ ! -e "$(_fe_wt)" ] && ! grep -q 'VERIFY_REPO_PATH_WEB_APP' "$STUB_CALLS" &&
  grep -q '|VERIFY|worktree-setup|done|1 worktree(s) ready for feat/T-4-fix$' "$TAP_LOG" &&
  _ok "web-app branch with no commits: no worktree, the log line as before" || _ko "web-app branch with no commits: $(cat "$TAP_LOG")"
_ws_rm

# No web-app branch at all, and a list that names it: both as before.
_ws_new
_mk_repo svc-a
_mk_repo web-app
git -C "$WS/repos/web-app" push -q origin ":$VE_BRANCH" 2>/dev/null
git -C "$WS/repos/web-app" branch -qD "$VE_BRANCH"
git -C "$WS/repos/web-app" fetch -q --prune origin 2>/dev/null
_fe_up "svc-a"
[ "$rc" = 0 ] && [ ! -e "$(_fe_wt)" ] && grep -q '|VERIFY|worktree-setup|done|1 worktree(s) ready for feat/T-4-fix$' "$TAP_LOG" &&
  _ok "web-app without the branch: untouched" || _ko "web-app without the branch: rc=$rc $(cat "$TAP_LOG")"
_ws_rm
_ws_new
_mk_repo svc-a
_mk_repo web-app
_fe_up "svc-a web-app"
[ "$rc" = 0 ] && grep -q '|VERIFY|worktree-setup|done|2 worktree(s) ready for feat/T-4-fix (web-app added' "$TAP_LOG" &&
  grep -qx 'args: --restart svc-a web-app' "$STUB_CALLS" &&
  _ok "web-app named in the list: counted once, passed once" || _ko "web-app named in the list: rc=$rc $(cat "$TAP_LOG")"
_ws_rm
# Named beside another service but with no ticket branch: no worktree is
# asked for it, so nothing fails, and it is still restarted.
_ws_new
_mk_repo svc-a
_mk_repo web-app
git -C "$WS/repos/web-app" push -q origin ":$VE_BRANCH" 2>/dev/null
git -C "$WS/repos/web-app" branch -qD "$VE_BRANCH"
git -C "$WS/repos/web-app" fetch -q --prune origin 2>/dev/null
_fe_up "svc-a web-app"
[ "$rc" = 0 ] && [ ! -e "$(_fe_wt)" ] && grep -qx 'args: --restart svc-a web-app' "$STUB_CALLS" &&
  _ok "web-app named in the list without the branch: no worktree, no failure" || _ko "web-app named without the branch: rc=$rc $(cat "$TAP_LOG")"
_ws_rm
# A list that names only that service keeps it.
_ws_new
_mk_repo web-app
_fe_up "web-app"
[ "$rc" = 0 ] && grep -q '|VERIFY|worktree-setup|done|1 worktree(s) ready for feat/T-4-fix$' "$TAP_LOG" &&
  grep -qx 'args: --restart web-app' "$STUB_CALLS" &&
  _ok "a list of only that service: its worktree, passed once" || _ko "only that service: rc=$rc $(cat "$TAP_LOG")"
_ws_rm

# plugin-repo-split 2.2: no setting, no fixed name. A repo called web-app with
# commits gets no worktree and no restart, and one log line says why.
_ws_new
_mk_repo svc-a
_mk_repo web-app
FE_SETTING=""
_fe_up "svc-a"
_same "setting not set: exit" 0 "$rc"
grep -qx 'args: --restart svc-a' "$STUB_CALLS" && ! grep -q 'VERIFY_REPO_PATH_WEB_APP' "$STUB_CALLS" && [ ! -e "$(_fe_wt)" ] &&
  _ok "setting not set: only the listed service is restarted, no extra worktree" || _ko "setting not set: $(cat "$STUB_CALLS" 2>/dev/null)"
[ "$(grep -c '|META|verify-always-restart|info|VERIFY_ALWAYS_RESTART is not set' "$TAP_LOG")" = 1 ] &&
  grep -q '|VERIFY|worktree-setup|done|1 worktree(s) ready for feat/T-4-fix$' "$TAP_LOG" &&
  _ok "setting not set: one log line says so" || _ko "setting not set: $(cat "$TAP_LOG")"
_ws_rm
# The field in the workspace CLAUDE.md is read when the environment has none.
_ws_new
_mk_repo svc-a
_mk_repo web-app
printf '\nVERIFY_ALWAYS_RESTART = web-app\n' >>"$WS/CLAUDE.md"
_fe_up "svc-a"
grep -qx 'args: --restart svc-a web-app' "$STUB_CALLS" && grep -qx "VERIFY_REPO_PATH_WEB_APP=$(_fe_wt)" "$STUB_CALLS" &&
  ! grep -q 'verify-always-restart' "$TAP_LOG" &&
  _ok "setting from the CLAUDE.md field: restarted, with its worktree" || _ko "setting from the CLAUDE.md field: rc=$rc $(cat "$STUB_CALLS" 2>/dev/null)"
_ws_rm
# A value that is not one plain name never reaches env-start.sh.
_ws_new
_mk_repo svc-a
FE_SETTING='web-app --all'
_fe_up "svc-a"
grep -qx 'args: --restart svc-a' "$STUB_CALLS" && grep -q "is not one service name" "$WS/err" &&
  _ok "a value with a space is ignored, with a message" || _ko "bad value: $(cat "$STUB_CALLS" 2>/dev/null) $(cat "$WS/err")"
_ws_rm
FE_SETTING=web-app

# The stop for a list that made no worktree is about the services the caller
# named: a web-app with commits does not stand in for them.
_ws_new
_lock_take
_mk_repo svc-a
_mk_repo web-app
export VERIFY_ALWAYS_RESTART=web-app
_wt_stop "wrong service named, web-app with commits" "nope"
[ ! -e "$(_fe_wt)" ] && _ok "wrong service named, web-app with commits: no web-app worktree" || _ko "wrong service named: web-app worktree made"
_ws_rm
unset VERIFY_ALWAYS_RESTART

echo "=== stage 3: up parity with Steps 1.6a3 to 1.6c ==="
for c in $VE_UP_CASES; do
  _ws_new
  _up_case "$c"
  rc=0
  (cd "$WS" && bash "$VEU" up "$TID" --branch "$VE_BRANCH" --services "$UP_SERVICES" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>"$WS/err" || rc=$?
  _up_unenv
  _same "$c: log" "$(cat "$VE_FX/$c.log")" "$(_mask <"$TAP_LOG")"
  _same "$c: exit" "$(cat "$VE_FX/$c.rc")" "$rc"
  _same "$c: lock holder" "$(cat "$VE_FX/$c.lock")" "$(_lock_ticket)"
  calls=""
  [ -f "$STUB_CALLS" ] && calls=$(_mask <"$STUB_CALLS")
  _same "$c: env-start calls" "$(cat "$VE_FX/$c.calls")" "$calls"
  _same "$c: outbox" "$(cat "$VE_FX/$c.outbox")" "$(_outbox)"
  _ws_rm
done

echo "=== stage 2: the fallback prefers depth 1 and follows no link back (#989) ==="
# A second clone of a flat repo one level down (archive/svc-a) never hides the
# flat one, and a link folder pointing back at REPOS_ROOT lists nothing twice.
_ws_new
_lock_take
_mk_repo svc-a
_mk_repo archive/svc-a
_wt_nested "flat wins" "" 1
[ "$(git -C "$WS/repos/svc-a" worktree list | grep -c "verify-worktrees/svc-a/$TID")" = 1 ] &&
  _ok "flat wins: the worktree belongs to the flat svc-a" || _ko "flat wins: $(git -C "$WS/repos/svc-a" worktree list)"
! grep -q 'another repo under REPOS_ROOT' "$TAP_LOG" && _ok "flat wins: no ambiguity" || _ko "flat wins: $(cat "$TAP_LOG")"
: >"$TAP_LOG"
_wt_nested "flat wins (named)" "svc-a" 1
_ws_rm

_ws_new
_lock_take
_mk_repo svc-a
_mk_repo svc-b
ln -s . "$WS/repos/cur"
ln -s "$WS/repos" "$WS/repos/again"
mkdir -p "$WS/repos/group"
ln -s "$WS/repos/svc-a" "$WS/repos/group/svc-a-link"
_wt_nested "link folder" "" 2
! grep -q 'verify-worktree-skip' "$TAP_LOG" && _ok "link folder: nothing listed twice or skipped" || _ko "link folder: $(cat "$TAP_LOG")"
_ws_rm

echo "=== stage 3: VERIFY_ENV_START_FAILED names why, in a local line only (#993) ==="
# The gate-stop line stays exactly as before (fleet-reconcile posts its text
# after " — " to Slack); env-start.sh's last stderr lines, cleaned and
# redacted, go on a VERIFY|env-start-reason|info line before it.
_ws_new
_up_case up_envstart_fail
cat >"$WS/tickets/env-start.sh" <<'STUB'
#!/usr/bin/env bash
echo "args: $*" >>"${STUB_CALLS:-/dev/null}"
echo "starting svc-a" >&2
printf '\033[31m[env-start] HARD STOP: svc-a port 8080 in use|busy\033[0m\n' >&2
echo "DB_PASSWORD=hunter2 x" >&2
exit 7
STUB
rc=0
(cd "$WS" && bash "$VEU" up "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>"$WS/err" || rc=$?
_up_unenv
_same "start reason: exit" 7 "$rc"
_same "start reason: gate-stop line unchanged" "VERIFY_ENV_START_FAILED — env-start.sh exited 7" \
  "$(grep '|META|gate-stop|fail|' "$TAP_LOG" | cut -d'|' -f5-)"
_same "start reason: local reason line, before the gate-stop" \
  "VERIFY|env-start-reason|info|starting svc-a [env-start] HARD STOP: svc-a port 8080 in use/busy DB_PASSWORD=[redacted] x
META|gate-stop|fail|VERIFY_ENV_START_FAILED — env-start.sh exited 7" \
  "$(grep -E '\|VERIFY\|env-start-reason\||\|META\|gate-stop\|' "$TAP_LOG" | cut -d'|' -f2-)"
! grep -q -e hunter2 -e $'\x1b' "$TAP_LOG" && _ok "start reason: values and colour codes stripped" || _ko "start reason: leaked"
grep -q 'hunter2' "$WS/err" && _ok "start reason: env-start stderr still reaches the caller" || _ko "start reason: stderr lost"
[ -z "$(ls "$WS/scratch" | grep 'verify-env-start-err')" ] && _ok "start reason: scratch file removed" || _ko "start reason: $(ls "$WS/scratch")"
_ws_rm

# Unchanged when env-start.sh writes no stderr: no reason line.
_ws_new
_up_case up_envstart_fail
rc=0
(cd "$WS" && bash "$VEU" up "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>/dev/null || rc=$?
_up_unenv
! grep -q 'env-start-reason' "$TAP_LOG" && _ok "start reason: none without stderr" || _ko "start reason: $(cat "$TAP_LOG")"
_ws_rm

# No private scratch file (ticket_tmp_path fails): stderr stays inherited,
# no file anywhere, the gate-stop line as before.
_ws_new
_up_case up_envstart_fail
printf 'ticket_tmp_path() { return 1; }\n' >>"$WS/lib/ticket-tmp.sh"
printf '#!/usr/bin/env bash\necho "HARD STOP: inherited" >&2\nexit 7\n' >"$WS/tickets/env-start.sh"
rc=0
(cd "$WS" && bash "$VEU" up "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>"$WS/err" || rc=$?
_up_unenv
grep -q 'HARD STOP: inherited' "$WS/err" && ! grep -q 'env-start-reason' "$TAP_LOG" &&
  _ok "no scratch dir: stderr inherited, no reason line" || _ko "no scratch dir: $(cat "$TAP_LOG")"
[ -z "$(ls -A "$WS" | grep '^\.')" ] && _ok "no scratch dir: no stray temp file in the working dir" || _ko "no scratch dir: $(ls -A "$WS")"
_ws_rm

# SIGTERM while env-start.sh runs: the trap copies its stderr out and removes the file.
_ws_new
_up_case up_ok_all
printf '#!/usr/bin/env bash\necho "args: $*" >>"$STUB_CALLS"\necho "half started" >&2\nsleep 30\n' >"$WS/tickets/env-start.sh"
(cd "$WS" && exec bash "$VEU" up "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>"$WS/err" &
pid=$!
for _ in $(seq 1 100); do
  [ -s "$STUB_CALLS" ] && break
  sleep 0.1
done
sleep 0.3
kill -TERM "$pid"
wait "$pid" || true
_up_unenv
grep -q 'half started' "$WS/err" && _ok "SIGTERM: env-start stderr copied out" || _ko "SIGTERM: stderr lost"
[ -z "$(ls "$WS/scratch" | grep 'verify-env-start-err')" ] && _ok "SIGTERM: scratch file removed" || _ko "SIGTERM: $(ls "$WS/scratch")"
pkill -f "$WS/tickets/env-start.sh" 2>/dev/null || true
_ws_rm

# One check per secret shape, on _veu_start_reason directly.
_ws_new
_reason() { # stderr text -> reason
  printf '%s\n' "$1" >"$WS/stderr.txt"
  (source "$VEU" && _veu_start_reason "$WS/stderr.txt")
}
_red() { # label input must-not-contain
  local got
  got=$(_reason "$2")
  case "$got" in *"$3"*) _ko "redact $1: $got" ;; *"[redacted]"*) _ok "redact $1" ;; *) _ko "redact $1: no mark: $got" ;; esac
}
_red "NAME=value" "DB_PASSWORD=hunter2" hunter2
_red "NAME = value" "PGPASSWORD = pw4" pw4
_red "quoted value" "API_TOKEN='s e c'" "s e c"
_red "Bearer" "Authorization: Bearer abc.def" abc.def
_red "token x" "using token t0k3n now" t0k3n
_red "URL credentials" "clone https://deploy:s3cr3tPass@github.com/x" s3cr3tPass
_red "JSON secret key" '{"password": "pw123", "name":"ok"}' pw123
_red "JSON token key" '{"token":"tk9"}' tk9
_red "password: x" "password: hunter5" hunter5
_red "--password x" "--password hunter3" hunter3
_red "--token x" "--token tk7" tk7
_red "ghp_" "found ghp_abc123" ghp_abc123
_red "gho_" "found gho_abc123" gho_abc123
_red "github_pat_" "found github_pat_11abc" github_pat_11abc
_red "sk-" "found sk-ant-api03-x" sk-ant-api03-x
_red "xoxb-" "found xoxb-123-456" xoxb-123-456
_red "xoxp-" "found xoxp-123" xoxp-123
_red "lin_api_" "found lin_api_abc" lin_api_abc
_red "AKIA" "found AKIAIOSFODNN7EXAMPLE" AKIAIOSFODNN7EXAMPLE
_red "long run" "blob $(printf 'q%.0s' $(seq 1 40))" qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq
_red "password:x" "password:hunter1 ok" hunter1
_red "quoted value after key:" "secret: 'a b' tail" "b'"
_red "JSON non-string value" '{"api_key":1234567, "n":1}' 1234567
_red "-pX" "mysql -pX9secret db" X9secret
_red "-p X" "mysql -p hunter6 db" hunter6
# Bounded work: a long separator or dotted line finishes well under 5 s.
_fast() { # label line
  local t0 t1 got
  printf '%s\n' "$2" >"$WS/stderr.txt"
  t0=$(date +%s%N)
  got=$( (source "$VEU" && _veu_start_reason "$WS/stderr.txt"))
  t1=$(date +%s%N)
  if [ $(((t1 - t0) / 1000000)) -lt 1000 ] && [ "${#got}" -le 200 ]; then _ok "fast: $1 ($(((t1 - t0) / 1000000)) ms)"; else _ko "fast: $1 took $(((t1 - t0) / 1000000)) ms"; fi
}
_fast "65,000 dashes" "$(head -c 65000 /dev/zero | tr '\0' '-')"
_fast "a. repeated" "$(python3 -c "print('a.' * 64000)")"
_fast "token runs" "$(python3 -c "print(('x' * 31 + ' ') * 2000)")"
tok=$(head -c 270 /dev/zero | tr '\0' 'k')
printf '%s\n' "boom $tok" >"$WS/stderr.txt"
r=$( (source "$VEU" && _veu_start_reason "$WS/stderr.txt"))
case "$r" in *kkkk*) _ko "a 270-character token leaks: $r" ;; *) _ok "a 270-character token is all redacted" ;; esac
_same "keeps plain text" "[env-start] HARD STOP: svc-a port 8080 in use/busy task-runner" "$(_reason "[env-start] HARD STOP: svc-a port 8080 in use|busy task-runner")"
_same "last 3 non-empty lines" "b c d" "$(_reason $'a\n\nb\nc\n\nd\n')"
r=$(_reason "x $(printf 'é—%.0s' $(seq 1 150))")
_same "200 characters, not bytes" 200 "$(printf '%s' "$r" | python3 -c 'import sys; print(len(sys.stdin.buffer.read().decode("utf-8")))' 2>&1)"
_ws_rm

echo "=== stage 3: no env-start.sh means a pre-started stack (#865) ==="
# With no env-start.sh nothing is started: LOCAL_URL must answer (curl, stubbed
# on PATH), else VERIFY_ENV_NOT_STARTED stops the run and releases the lock.
for up in answers down; do
  _ws_new
  _up_case up_ok_all
  rm -f "$WS/tickets/env-start.sh"
  mkdir -p "$WS/bin"
  printf '#!/bin/sh\nexit "${STUB_CURL_RC:-0}"\n' >"$WS/bin/curl"
  chmod +x "$WS/bin/curl"
  curl_rc=0
  [ "$up" = down ] && curl_rc=7
  rc=0
  (cd "$WS" && PATH="$WS/bin:$PATH" STUB_CURL_RC=$curl_rc bash "$VEU" up "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>"$WS/err" || rc=$?
  _up_unenv
  grep -q '|META|verify-env-start|info|no env-start.sh in .*the stack must be pre-started' "$TAP_LOG" &&
    _ok "pre-started ($up): logged" || _ko "pre-started ($up): $(cat "$TAP_LOG")"
  [ ! -s "$STUB_CALLS" ] && _ok "pre-started ($up): nothing started" || _ko "pre-started ($up): env-start ran"
  ! grep -q 'verify-worktree-unwired' "$TAP_LOG" && _ok "pre-started ($up): no unwired warning" || _ko "pre-started ($up): unwired warning"
  if [ "$up" = answers ]; then
    _same "pre-started (answers): exit" 0 "$rc"
    grep -q '|META|verify-env-start|info|pre-started stack answers at http://localhost:3000' "$TAP_LOG" &&
      _ok "pre-started (answers): probe logged" || _ko "pre-started (answers): $(cat "$TAP_LOG")"
    ! grep -q 'gate-stop' "$TAP_LOG" && _ok "pre-started (answers): no gate-stop" || _ko "pre-started (answers): $(cat "$TAP_LOG")"
    _same "pre-started (answers): lock kept" "$TID" "$(_lock_ticket)"
  else
    _same "pre-started (down): exit" 1 "$rc"
    grep -q '|META|gate-stop|fail|VERIFY_ENV_NOT_STARTED — no env-start.sh in .*curl exit 7' "$TAP_LOG" &&
      _ok "pre-started (down): VERIFY_ENV_NOT_STARTED" || _ko "pre-started (down): $(cat "$TAP_LOG")"
    grep -q 'must be pre-started' "$WS/err" && _ok "pre-started (down): stderr says why" || _ko "pre-started (down): $(cat "$WS/err")"
    _lock_held && _ko "pre-started (down): lock still held" || _ok "pre-started (down): lock released"
  fi
  _ws_rm
done

echo "=== stage 3: the lock is released on every exit path ==="
# SIGTERM while env-start.sh runs: the trap releases the lock and stops the child.
_ws_new
_up_case up_ok_all
export STUB_ENVSTART_SLEEP=30
(cd "$WS" && exec bash "$VEU" up "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>/dev/null &
pid=$!
for _ in $(seq 1 100); do
  [ -s "$STUB_CALLS" ] && break
  sleep 0.1
done
[ "$(_lock_ticket)" = "$TID" ] && _ok "mid-run: lock held while env-start.sh runs" || _ko "mid-run: lock not held"
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
_up_unenv
_same "SIGTERM mid-run -> exit 143" 143 "$rc"
sleep 1
_lock_held && _ko "SIGTERM mid-run: lock still held" || _ok "SIGTERM mid-run: lock released"
pgrep -f "sleep 30" >/dev/null 2>&1 && pgrep -f "$WS/tickets/env-start.sh" >/dev/null 2>&1 &&
  _ko "SIGTERM mid-run: env-start.sh child left running" || _ok "SIGTERM mid-run: env-start.sh child stopped"
_ws_rm

# SIGTERM while waiting for another ticket's lock: that lock is never touched.
_ws_new
(VERIFY_LOCK_OWNER_PID=$$ source "$WS/lib/verify-lock.sh" && verify_lock_acquire T-9 5) >/dev/null 2>&1
export VERIFY_LOCK_TIMEOUT_SECS=30
(cd "$WS" && exec bash "$VEU" up "$TID" --branch "$VE_BRANCH" --tickets-root "$WS/tickets" --local-url "http://localhost:3000") 2>/dev/null &
pid=$!
sleep 2
kill -TERM "$pid"
wait "$pid" || true
_same "SIGTERM while queued: the other ticket keeps its lock" T-9 "$(_lock_ticket)"
[ ! -s "$STUB_CALLS" ] && [ ! -d "$WS/repos/.verify-worktrees" ] &&
  _ok "SIGTERM while queued: no worktree resync, no env-start before the lock" || _ko "work done before the lock"
# The interrupted run's own waiter must not take the lock later, with nobody
# left to use or release it.
(source "$WS/lib/verify-lock.sh" && verify_lock_release T-9) >/dev/null 2>&1
sleep 2
_same "SIGTERM while queued (up): the lock is free once the other ticket releases" "" "$(_lock_ticket)"
_ws_rm

# The same for `lock` alone (a resume past Step 1.6).
_ws_new
(VERIFY_LOCK_OWNER_PID=$$ source "$WS/lib/verify-lock.sh" && verify_lock_acquire T-9 5) >/dev/null 2>&1
export VERIFY_LOCK_TIMEOUT_SECS=30
(cd "$WS" && exec bash "$VEU" lock "$TID") 2>/dev/null &
pid=$!
sleep 2
kill -TERM "$pid"
rc=0
wait "$pid" || rc=$?
_same "SIGTERM while queued (lock): exit 143" 143 "$rc"
_same "SIGTERM while queued (lock): the other ticket keeps its lock" T-9 "$(_lock_ticket)"
(source "$WS/lib/verify-lock.sh" && verify_lock_release T-9) >/dev/null 2>&1
sleep 2
_same "SIGTERM while queued (lock): the lock is free once the other ticket releases" "" "$(_lock_ticket)"
_ws_rm

# lock alone (resume past Step 1.6).
_ws_new
rc=0
(cd "$WS" && bash "$VEU" lock "$TID") 2>/dev/null || rc=$?
_same "lock: acquires and logs" "0|TS|VERIFY|verify-lock|done|acquired" "$rc|$(_mask <"$TAP_LOG")"
_same "lock: still held after the call returns" "$TID" "$(_lock_ticket)"
_ws_rm

echo "=== a release names the ticket: another ticket's holder survives ==="
# served-check alone (a standalone subcommand) releases on a wrong checkout.
# With the lock held for T-9, T-4's release must leave it.
_ws_new
(source "$WS/lib/verify-lock.sh" && verify_lock_acquire T-9 5) >/dev/null 2>&1
_sv_env sv_wrong
rc=0
(cd "$WS" && bash "$VEU" served-check "$TID" --local-url "http://localhost:3000") 2>"$WS/err" || rc=$?
_sv_unenv
_same "other ticket's lock: served-check still stops" "$(cat "$VE_FX/sv_wrong.rc")" "$rc"
sleep 1.2
_same "other ticket's lock: still held for T-9" T-9 "$(_lock_ticket)"
(source "$WS/lib/verify-lock.sh" && verify_lock_release T-9) >/dev/null 2>&1
_ws_rm

echo "=== usage ==="
_ws_new
rc=0
bash "$VEU" served-check >/dev/null 2>&1 || rc=$?
_same "served-check without a ticket -> exit 2" 2 "$rc"
rc=0
bash "$VEU" bogus "$TID" >/dev/null 2>&1 || rc=$?
_same "unknown subcommand -> exit 2" 2 "$rc"
rc=0
bash "$VEU" worktrees "$TID" >/dev/null 2>&1 || rc=$?
_same "worktrees without --branch -> exit 2" 2 "$rc"
rc=0
bash "$VEU" up "$TID" --branch b >/dev/null 2>&1 || rc=$?
_same "up without --tickets-root -> exit 2" 2 "$rc"
_ws_rm

echo ""
echo "verify-env-up: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
