#!/usr/bin/env bash
# test-env-notes.sh — lib/env-notes.sh and its warn-only check in
# router-step.sh post-spawn IMPLEMENT (environment-branches, D5, tasks 7.1,
# 7.2, 7.4). Real git, bare origins, no network.
# -u (nounset) intentionally omitted (repo convention).
set -o pipefail
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR LOG_FILE TAP_LOG BASE_REF INTEGRATION_BRANCH
unset TICKET_ENV BRANCH_SOURCE FLEET_PIPELINE_LOG_DIR FLEET_WORKER_PID FLEET_GENERATION AUTONOMY

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
EN="$LIB_DIR/env-notes.sh"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

TMP=$(cd "$(mktemp -d)" && pwd -P)
export HOME="$TMP/home" TICKET_TMP_DIR="$TMP/scratch" CLAUDE_SKILLS_LIB="$LIB_DIR"
mkdir -p "$HOME" && mkdir -m 700 "$TICKET_TMP_DIR"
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

ROOT="$TMP/root"
mkdir -p "$ROOT" "$TMP/origins"
# _repo <name> <branch>... — bare origin, a clone and the ticket's worktree on
# feat/t-1 from the first branch.
_repo() {
  local name="$1" first="$2" b
  shift
  git init -q "$TMP/seed-$name"
  git -C "$TMP/seed-$name" checkout -q -b "$first"
  echo base >"$TMP/seed-$name/f"
  git -C "$TMP/seed-$name" add f && git -C "$TMP/seed-$name" commit -qm init
  git init -q --bare "$TMP/origins/$name.git"
  for b in "$@"; do
    git -C "$TMP/seed-$name" branch -q "$b" "$first" 2>/dev/null || true
    git -C "$TMP/seed-$name" push -q "$TMP/origins/$name.git" "$b"
  done
  git clone -q "$TMP/origins/$name.git" "$ROOT/$name" 2>/dev/null
  git -C "$ROOT/$name" worktree add -q -b feat/t-1 "$ROOT/.ticket-auto/worktrees/T-1/$name" "origin/$first" 2>/dev/null
}
_repo bom develop
_repo cloud-config local demo uat
_repo platform local demo
WC="$ROOT/.ticket-auto/worktrees/T-1/cloud-config"
TD="$ROOT/T-1--change-config"
mkdir -p "$TD"
export REPOS_ROOT="$ROOT" BASE_BRANCH=develop BRANCH_SOURCE=default
export REPO_ENV_BRANCHES='cloud-config=local:demo:uat,platform=local:demo'
LOG="$TMP/T-1-pipeline.log"
printf '%s\n' '2026-12-24T00:00:00Z|META|schema|info|1' \
  '2026-12-24T00:00:01Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/t-1;uat-policy=per-ticket;merge-policy=;env=' >"$LOG"

_check() { bash "$EN" check T-1 "$@" 2>/dev/null | paste -sd'|' -; }

echo "=== nothing changed in a listed repo ==="
check "no commits: none" "ENV_NOTES_STATUS=none" "$(_check)"
echo x >>"$ROOT/.ticket-auto/worktrees/T-1/bom/f"
git -C "$ROOT/.ticket-auto/worktrees/T-1/bom" commit -qam bom
check "only bom (not listed) changed: none" "ENV_NOTES_STATUS=none" "$(_check)"

echo "=== cloud-config changed ==="
echo x >>"$WC/f"
git -C "$WC" commit -qam cc
check "expected: one per other branch" "cloud-config	demo|cloud-config	uat" "$(bash "$EN" expected T-1 | paste -sd'|' -)"
check "no notes: both missing" "ENV_NOTES_STATUS=missing|ENV_NOTE_MISSING=cloud-config/demo|ENV_NOTE_MISSING=cloud-config/uat" "$(_check)"
mkdir -p "$TD/env-notes/cloud-config"
printf 'Applies: yes\nThe demo host is demo.example.invalid.\n' >"$TD/env-notes/cloud-config/demo.md"
check "one missing" "ENV_NOTES_STATUS=missing|ENV_NOTE_MISSING=cloud-config/uat" "$(_check)"
printf 'applies: maybe\n' >"$TD/env-notes/cloud-config/uat.md"
check "bad first line" "ENV_NOTES_STATUS=missing|ENV_NOTE_BAD=cloud-config/uat" "$(_check)"
head -c 9000 /dev/zero | tr '\0' 'a' | sed '1s/^/Applies: no\n/' >"$TD/env-notes/cloud-config/uat.md"
check "over 8 KiB is bad" "ENV_NOTES_STATUS=missing|ENV_NOTE_BAD=cloud-config/uat" "$(_check)"
printf 'Applies: no\nuat keeps the old flag.\n' >"$TD/env-notes/cloud-config/uat.md"
check "complete" "ENV_NOTES_STATUS=complete" "$(_check)"
check "read: yes" "APPLIES=yes|NOTE_FILE=$TD/env-notes/cloud-config/demo.md" \
  "$(bash "$EN" read T-1 cloud-config demo | paste -sd'|' -)"
check "read: no, repo by owner/name" "APPLIES=no|NOTE_FILE=$TD/env-notes/cloud-config/uat.md" \
  "$(bash "$EN" read T-1 acme/Cloud-Config uat | paste -sd'|' -)"
check "read: none" "APPLIES=unknown|NOTE_FILE=" "$(bash "$EN" read T-1 platform demo | paste -sd'|' -)"
check "a second listed repo is checked too" "ENV_NOTES_STATUS=missing|ENV_NOTE_MISSING=platform/demo" \
  "$(
    echo y >>"$ROOT/.ticket-auto/worktrees/T-1/platform/f"
    git -C "$ROOT/.ticket-auto/worktrees/T-1/platform" commit -qam p
    _check
  )"
mkdir -p "$TD/env-notes/platform" && printf 'Applies: yes\n' >"$TD/env-notes/platform/demo.md"

echo "=== an environment ticket writes no notes ==="
check "TICKET_ENV set: none" "ENV_NOTES_STATUS=none" "$(TICKET_ENV=demo _check)"
printf '%s\n' '2026-12-24T00:00:02Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/t-1;uat-policy=per-ticket;merge-policy=;env=demo' >"$TMP/env.log"
check "env= from --log-file: none" "ENV_NOTES_STATUS=none" "$(_check --log-file "$TMP/env.log")"
check "no setting: none" "ENV_NOTES_STATUS=none" "$(REPO_ENV_BRANCHES= _check)"

echo "=== router-step post-spawn IMPLEMENT: warn-only ==="
rm "$TD/env-notes/cloud-config/uat.md"
mkdir -p "$TMP/run/logs"
out=$(cd "$TMP/run" && bash "$LIB_DIR/router-step.sh" post-spawn IMPLEMENT T-1 --log-file "$LOG" --repos-root "$ROOT" 2>/dev/null)
rc=$?
check "post-spawn exits 0" "0" "$rc"
check "ENV_NOTES_STATUS printed" "ENV_NOTES_STATUS=missing" "$(grep '^ENV_NOTES_STATUS=' <<<"$out")"
check "the return-completeness status is still printed" "1" "$(grep -c '^RETURN_COMPLETENESS_STATUS=' <<<"$out")"
check "gate-warn line" "1" "$(grep -c '|META|gate-warn|info|ENV_NOTE_MISSING — cloud-config/uat$' "$LOG")"
check "no RESULT= or route is printed for IMPLEMENT" "0" "$(grep -c '^ROUTE_\|^RESULT=' <<<"$out")"
printf 'Applies: yes\n' >"$TD/env-notes/cloud-config/uat.md"
out=$(cd "$TMP/run" && bash "$LIB_DIR/router-step.sh" post-spawn IMPLEMENT T-1 --log-file "$LOG" --repos-root "$ROOT" 2>/dev/null)
check "complete: no new line" "1" "$(grep -c 'ENV_NOTE_MISSING' "$LOG")"
check "complete status" "ENV_NOTES_STATUS=complete" "$(grep '^ENV_NOTES_STATUS=' <<<"$out")"

echo ""
echo "=== Results: $((PASS + FAIL)) tests, $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
