#!/usr/bin/env bash
# test-fleet-dispatch-env-repos.sh — epic dispatch on a project with an
# environment repo (environment-branches, design D4).
#
# _fleet_dispatch_initiative_locked tries ensure_epic_branch in every repo
# under REPOS_ROOT. An environment repo (REPO_ENV_BRANCHES) has no `develop`,
# so before D4 one such repo made every directive epic fail dispatch with
# EPIC_BRANCH_UNAVAILABLE. Real git: two repos with bare origins, `bom` with
# `develop`, `cloud-config` with `local` only. No network, no fleetd.
#
# Usage: bash test-fleet-dispatch-env-repos.sh

set -u

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$DIR/lib"
TAP_LIB="$(cd "$DIR/../ticket-auto-pipeline/lib" && pwd)"
# shellcheck source=../../../ticket-auto-pipeline/lib/manifest-write.sh
source "$TAP_LIB/manifest-write.sh"

PASS=0
FAIL=0
ok() {
  echo "PASS: $*"
  PASS=$((PASS + 1))
}
fail() {
  echo "FAIL: $*"
  FAIL=$((FAIL + 1))
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

N=0
# fresh: a new REPOS_ROOT ($R) with bom (develop) and cloud-config (local only).
fresh() {
  N=$((N + 1))
  R="$WORK/r$N"
  WS="$WORK/ws$N"
  mkdir -p "$R" "$WS" "$WORK/o$N"
  local repo branch
  for repo in bom:develop cloud-config:local; do
    branch="${repo#*:}"
    repo="${repo%%:*}"
    git init -q --bare "$WORK/o$N/$repo.git"
    git init -q -b "$branch" "$R/$repo"
    git -C "$R/$repo" commit -q --allow-empty -m init
    git -C "$R/$repo" remote add origin "$WORK/o$N/$repo.git"
    git -C "$R/$repo" push -q origin "$branch" 2>/dev/null
  done
  REPOS_ROOT="$R" write_epic_manifest E-1 "epic/x" "per-ticket" "manual" '["T-1"]' >/dev/null
  REPOS_ROOT="$R" stamp_epic_dispatch E-1 >/dev/null
  REPOS_ROOT="$R" write_ticket_manifest T-1 E-1 bug '[]' >/dev/null
  local p
  p=$(REPOS_ROOT="$R" get_ticket_manifest_path T-1)
  jq -c '.ready = {status: "ready", checked_at: "2026-01-01T00:00:00Z", missing: [], advisory: [], waived: {}}' \
    "$p" >"$p.tmp" && mv "$p.tmp" "$p"
}

# The epic's Branch Directive, as get_issue returns it.
STUB='get_issue() {
  [ "$1" = E-1 ] || return 1
  jq -n --arg d "## Branch Directive
**Schema-Version:** 1
**Branch:** epic/x
**Base:** develop
**Merge Policy:** manual
**Sync Policy:** none
**Created:** 2026-12-24T00:00:00Z" "{description: \$d}"
}'

dispatch() { # <REPO_ENV_BRANCHES value>
  OUT=$(env -u CLAUDE_CODE_SESSION_ID -u FLEET_WORKER_PID -u FLEET_GENERATION \
    REPOS_ROOT="$R" FLEET_INSTANCE_ID=t FLEET_PIPELINE_LOG_DIR="$WS" \
    TICKET_LIB_SYNC_CHECK=off FLEET_DRY_RUN=false FLEET_EPIC_BRANCH_SYNC=false \
    REPO_ENV_BRANCHES="$1" \
    bash -c "
      source '$LIB/fleet-dispatch.sh' >/dev/null 2>&1
      fleetd_http() { return 28; }
      $STUB
      fleet_dispatch_initiative E-1 '$WS'
    " 2>&1)
}

has_branch() { # <origin repo> <branch>
  git --git-dir="$WORK/o$N/$1.git" rev-parse -q --verify "refs/heads/$2" >/dev/null 2>&1
}

echo "=== dispatch with an environment repo ==="

fresh
dispatch 'cloud-config=local:demo:uat'
if has_branch bom epic/x; then ok "epic branch created in bom"; else fail "epic branch created in bom: $OUT"; fi
if has_branch cloud-config epic/x; then fail "no epic branch in cloud-config"; else ok "no epic branch in cloud-config"; fi
if grep -q EPIC_BRANCH_UNAVAILABLE <<<"$OUT"; then fail "no EPIC_BRANCH_UNAVAILABLE: $OUT"; else ok "no EPIC_BRANCH_UNAVAILABLE"; fi
if grep -qx 'epic-branch: cloud-config is an environment repo: no epic branch' <<<"$OUT"; then
  ok "the skip is said in one line"
else
  fail "the skip is said in one line: $OUT"
fi
if [ -f "$WS/fleet-t-spawn-queue.jsonl" ] && jq -e 'select(.tid == "T-1")' "$WS/fleet-t-spawn-queue.jsonl" >/dev/null 2>&1; then
  ok "the child is queued"
else
  fail "the child is queued: $OUT"
fi

echo "=== the same project with no environment repos (today) ==="

fresh
dispatch ''
if grep -q EPIC_BRANCH_UNAVAILABLE <<<"$OUT"; then
  ok "empty REPO_ENV_BRANCHES: cloud-config without develop still stops dispatch"
else
  fail "empty REPO_ENV_BRANCHES: cloud-config without develop still stops dispatch: $OUT"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
