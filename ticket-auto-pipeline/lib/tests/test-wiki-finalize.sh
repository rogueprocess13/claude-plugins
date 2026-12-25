#!/usr/bin/env bash
# test-wiki-finalize.sh — unit tests for lib/wiki-finalize.sh and
# lib/ai-context-find.sh (wiki-maintenance Steps 2.5a, 4 and 4.5,
# skill-deterministic-extraction 6a).
#
# Parity oracle: the pre-extraction fences themselves, main @ 267c17f,
# embedded verbatim below (_old_step4 / _old_step45 / _old_find) with the
# placeholders filled. CI checkouts are shallow, so the oracle cannot be
# `git show`n. Both sides run in identical workspaces; the pipeline log
# (timestamps masked), stdout+stderr and exit code are compared.
#
# Usage: bash test-wiki-finalize.sh
set -eo pipefail

WF_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF_LIB_DIR="$(cd "$WF_TEST_DIR/.." && pwd)"
TID="T-1"
MSG="docs(wiki): T-1 incorporate errata"

unset LOG_FILE TAP_LOG HB_LOG_FILE CLAUDE_LOG_FILE REPOS_ROOT FLEET_WORKER_PID FLEET_GENERATION
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export WIKI_LOCK_POLL_SECS=0 WIKI_LOCK_WAIT_SECS=0

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_same() {
  if [ "$2" = "$3" ]; then _ok "$1"; else
    _ko "$1"
    diff <(echo "$2") <(echo "$3") | sed 's/^/    /' || true
  fi
}

# Workspace: $WS/home/.claude/skills/lib -> LIB (a copy when $1=copy, so a
# test can replace one script), a git wiki at $WS/wiki, log at $WS/p.log.
_ws_new() {
  WS=$(mktemp -d)
  WS=$(cd "$WS" && pwd -P)
  mkdir -p "$WS/home/.claude/skills" "$WS/wiki/flows"
  if [ "${1:-}" = copy ]; then
    cp -r "$WF_LIB_DIR" "$WS/lib"
    LIB="$WS/lib"
  else
    LIB="$WF_LIB_DIR"
  fi
  ln -s "$LIB" "$WS/home/.claude/skills/lib"
  export HOME="$WS/home" TAP_LOG="$WS/p.log"
  : >"$TAP_LOG"
  WIKI="$WS/wiki"
  git -C "$WIKI" init -q
  printf '# Index\n' >"$WIKI/index.md"
  printf 'a\n' >"$WIKI/flows/a.md"
  # A marked wiki (app-knowledge-in-wiki): keeps MANIFEST_MISSING out of the
  # wiki-verify findings these cases count.
  bash "$WF_LIB_DIR/wiki-manifest.sh" write --wiki-root "$WIKI" >/dev/null
  git -C "$WIKI" add -A
  git -C "$WIKI" commit -q -m init
}
_ws_rm() { [ -n "${WS:-}" ] && rm -rf "$WS" 2>/dev/null || true; }
_mask() {
  sed -e "s|$WS|\$WS|g" -e 's/[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z/TS/g' \
    -e 's/WIKI_LOCK_COMMIT=[0-9a-f]*/WIKI_LOCK_COMMIT=SHA/'
}
_acquire() { bash "$LIB/wiki-lock.sh" acquire --wiki-root "$WIKI" --ticket "$TID" --log-file "$TAP_LOG" >/dev/null; }
_holder() { cut -d' ' -f1 "$WIKI/.git/wiki-maintenance.lock.d/owner" 2>/dev/null || true; }

# wiki-maintenance SKILL.md Step 4 fence, main @ 267c17f ({TICKET-ID}=T-1).
# Its `echo … | grep -q` is written as a here-string here (lint gate,
# GitHub #640); the fence ran without pipefail, so the result is the same.
_old_step4() {
  WIKI_ROOT="$1" bash -c '
_wlock="$HOME/.claude/skills/lib/wiki-lock.sh"
if [ -z "$WIKI_ROOT" ] || [ ! -d "$WIKI_ROOT/.git" ]; then
  echo "WARNING: WIKI_ROOT not configured or not a git repo — skipping wiki commit" >&2
  bash ~/.claude/skills/lib/plog.sh MAINTENANCE wiki-commit skip "WIKI_ROOT not configured or not a git repo"
else
  _adr_check_out=$(bash "$HOME/.claude/skills/lib/adr-check.sh" --wiki-root "$WIKI_ROOT" 2>&1)
  _adr_check_rc=$?
  if [ "$_adr_check_rc" -ne 0 ] && grep -q '"'"'ACCEPTED_ADR_MODIFIED'"'"' <<<"$_adr_check_out"; then
    echo "ERROR: adr-check.sh found a modification to an Accepted ADR — refusing to commit WIKI_ROOT." >&2
    echo "Accepted ADRs are immutable in meaning (docs/adr-schema.md). Revert the edit and draft a superseding ADR instead." >&2
    bash ~/.claude/skills/lib/plog.sh MAINTENANCE wiki-commit fail "ACCEPTED_ADR_MODIFIED — commit refused"
    bash "$_wlock" release --wiki-root "$WIKI_ROOT" --ticket "T-1" >/dev/null
    exit 1
  elif [ "$_adr_check_rc" -ne 0 ]; then
    bash ~/.claude/skills/lib/plog.sh MAINTENANCE adr-check warn "violations found — see command output"
  fi
  bash "$_wlock" commit --wiki-root "$WIKI_ROOT" --ticket "T-1" \
    --message "docs(wiki): T-1 incorporate errata"
  _wcommit_rc=$?
  case "$_wcommit_rc" in
    0) ;;
    6) echo "Nothing of this run'"'"'s to commit in WIKI_ROOT — skipping commit." ;;
    5)
      echo "WARNING: WIKI_ROOT lock no longer held by T-1 — commit refused" >&2
      bash ~/.claude/skills/lib/plog.sh MAINTENANCE wiki-commit fail "WIKI_ROOT lock not held — commit refused"
      ;;
    *) bash ~/.claude/skills/lib/plog.sh MAINTENANCE wiki-commit fail "git commit failed (rc $_wcommit_rc)" ;;
  esac
fi
if [ -n "$WIKI_ROOT" ] && [ -d "$WIKI_ROOT" ]; then
  bash "$_wlock" release --wiki-root "$WIKI_ROOT" --ticket "T-1"
fi
'
}
# Step 4.5 fence, main @ 267c17f. Its output was the agent's, not logged.
_old_step45() {
  WIKI_ROOT="$1" bash -c '
if [ -n "$WIKI_ROOT" ] && [ -d "$WIKI_ROOT" ]; then
  _wiki_verify_out=$(bash "$HOME/.claude/skills/lib/wiki-verify.sh" --wiki-root "$WIKI_ROOT" 2>&1)
  _wiki_verify_rc=$?
  _wiki_verify_count=$(echo "$_wiki_verify_out" | grep -oE '"'"'violations=[0-9]+'"'"' | tail -1 | cut -d= -f2)
  if [ "$_wiki_verify_rc" -eq 2 ]; then
    bash ~/.claude/skills/lib/plog.sh MAINTENANCE wiki-verify fail "setup error — see command output"
  elif [ "$_wiki_verify_rc" -ne 0 ]; then
    bash ~/.claude/skills/lib/plog.sh MAINTENANCE wiki-verify warn "${_wiki_verify_count:-?} violations found — see command output"
  fi
fi
'
}

# Runs the old flow (prose: re-acquire first, then Step 4; Step 4.5 runs
# only when Step 4 did not exit) and records LOG / RC.
_run_old() {
  local root="$1" rc=0
  [ -z "$root" ] || [ ! -d "$root/.git" ] || _acquire || true
  _old_step4 "$root" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || _old_step45 "$root" >/dev/null 2>&1 || true
  OLD_LOG=$(_mask <"$TAP_LOG")
  OLD_RC=$rc
  OLD_HOLDER=$(_holder)
  OLD_HEAD=$(git -C "$WIKI" log --format=%s -1 2>/dev/null || true)
}
_run_new() {
  local root="$1" rc=0
  NEW_OUT=$(bash "$WF_LIB_DIR/wiki-finalize.sh" --wiki-root "$root" --ticket "$TID" --message "$MSG" 2>&1) || rc=$?
  NEW_LOG=$(_mask <"$TAP_LOG")
  NEW_RC=$rc
  NEW_HOLDER=$(_holder)
  NEW_HEAD=$(git -C "$WIKI" log --format=%s -1 2>/dev/null || true)
}

_adr() { # <status>
  mkdir -p "$WIKI/decisions"
  cat >"$WIKI/decisions/0001-a.md" <<EOF
---
id: ADR-0001
status: $1
date: 2026-09-11
components: [foo]
ticket: T-1
deciders: [alice]
supersedes: ""
superseded_by: ""
---

# ADR-0001: Do the thing

## Context
Context text.

## Decision
We will do the thing.

## Considered Options
The alternative.

## Consequences
Some consequence.

## Affected Components
foo
EOF
}

# Builds case <c> in the current workspace; echoes the --wiki-root to use.
_case() {
  case "$1" in
  committed)
    _acquire
    printf 'a fixed\n' >"$WIKI/flows/a.md"
    echo "$WIKI"
    ;;
  nothing)
    _acquire
    echo "$WIKI"
    ;;
  adr_modified)
    _adr accepted
    git -C "$WIKI" add -A && git -C "$WIKI" commit -q -m adr
    _acquire
    sed -i 's/We will do the thing\./We will do another thing./' "$WIKI/decisions/0001-a.md"
    echo "$WIKI"
    ;;
  adr_violation)
    _acquire
    _adr proposed
    sed -i 's/We will do the thing\./We should maybe do it./' "$WIKI/decisions/0001-a.md"
    echo "$WIKI"
    ;;
  core_untouched)
    mkdir -p "$WIKI/core"
    printf '{}\n' >"$WIKI/core/workspace.json"
    git -C "$WIKI" add -A && git -C "$WIKI" commit -q -m core
    _acquire
    printf 'a fixed\n' >"$WIKI/flows/a.md"
    echo "$WIKI"
    ;;
  empty_root) echo "" ;;
  not_git)
    mkdir -p "$WS/plain"
    echo "$WS/plain"
    ;;
  esac
}

# The adr-check/wiki-verify warn and fail lines are left out of the parity
# compare: GitHub #909 changed them on purpose (they name their findings and
# a missing decisions/ store is no longer a warn). "#909" below covers them.
_unwarned() { grep -vE '\|MAINTENANCE\|(adr-check|wiki-verify)\|' <<<"$1" || true; }

echo "=== wiki-finalize: parity with Steps 4 + 4.5 ==="
for c in committed nothing adr_modified adr_violation core_untouched empty_root not_git; do
  _ws_new
  root=$(_case "$c")
  _run_old "$root"
  _ws_rm
  _ws_new
  root=$(_case "$c")
  _run_new "$root"
  _same "$c: log lines" "$(_unwarned "$OLD_LOG")" "$(_unwarned "$NEW_LOG")"
  [ -z "${WF_DEBUG:-}" ] || echo "$NEW_LOG"
  _same "$c: exit code" "$OLD_RC" "$NEW_RC"
  _same "$c: lock released" "$OLD_HOLDER" "$NEW_HOLDER"
  _same "$c: wiki HEAD" "$OLD_HEAD" "$NEW_HEAD"
  _ws_rm
done

echo "=== wiki-finalize: behaviour ==="
_ws_new
root=$(_case committed)
_run_new "$root"
grep -q '^WIKI_LOCK_STATUS=committed$' <<<"$NEW_OUT" && grep -q '^WIKI_LOCK_STATUS=released$' <<<"$NEW_OUT" &&
  _ok "commit and release output reach the agent" || _ko "commit and release output reach the agent: $NEW_OUT"
[ "$NEW_HEAD" = "$MSG" ] && _ok "commit carries the message" || _ko "commit message: $NEW_HEAD"
_ws_rm

# Lock re-acquire fails (another ticket broke ours as stale and holds it):
# the commit is skipped, logged, and the other ticket's lock is untouched.
_ws_new
_acquire
printf 'a fixed\n' >"$WIKI/flows/a.md"
echo "T-2 $(date +%s)" >"$WIKI/.git/wiki-maintenance.lock.d/owner"
_run_new "$WIKI"
grep -q '|MAINTENANCE|wiki-commit|skip|WIKI_ROOT lock not re-acquired (rc 3) — commit skipped$' "$TAP_LOG" &&
  _ok "re-acquire failure logs a skip" || _ko "re-acquire failure logs a skip: $(cat "$TAP_LOG")"
[ "$NEW_HOLDER" = "T-2" ] && [ "$NEW_HEAD" = init ] && [ "$NEW_RC" = 0 ] &&
  _ok "other ticket's lock kept, nothing committed" || _ko "holder=$NEW_HOLDER head=$NEW_HEAD rc=$NEW_RC"
_ws_rm

# Our lock was broken as stale by another ticket, which then released it: the
# acquire in finalize succeeds, but as a new lock whose baseline already holds
# this run's edits. Nothing of them is committed, and that is logged.
_ws_new
_acquire
printf 'a fixed\n' >"$WIKI/flows/a.md"
echo "$TID 1000" >"$WIKI/.git/wiki-maintenance.lock.d/owner"
bash "$LIB/wiki-lock.sh" acquire --wiki-root "$WIKI" --ticket T-2 >/dev/null
bash "$LIB/wiki-lock.sh" release --wiki-root "$WIKI" --ticket T-2 >/dev/null
: >"$TAP_LOG"
_run_new "$WIKI"
[ "$(grep -c '|MAINTENANCE|wiki-commit|warn|WIKI_ROOT lock not re-acquired (taken new: acquired) — edits made before this step are not committed$' "$TAP_LOG")" = 1 ] &&
  ! grep -q '|MAINTENANCE|wiki-commit|skip|' "$TAP_LOG" &&
  _ok "lock lost and taken new: logs a warning, not a skip" || _ko "lock lost and taken new: logs a warning, not a skip: $(cat "$TAP_LOG")"
[ "$NEW_HEAD" = init ] && [ "$NEW_RC" = 0 ] && [ -z "$NEW_HOLDER" ] &&
  _ok "lock lost and taken new: nothing committed, lock released" || _ko "head=$NEW_HEAD rc=$NEW_RC holder=$NEW_HOLDER"
_ws_rm

# A lock this run still holds logs no such line.
_ws_new
root=$(_case committed)
_run_new "$root"
! grep -q 'lock not re-acquired' "$TAP_LOG" &&
  _ok "lock still held: no such line" || _ko "lock still held: $(cat "$TAP_LOG")"
_ws_rm

# --log-file wins over TAP_LOG.
_ws_new
root=$(_case empty_root)
bash "$WF_LIB_DIR/wiki-finalize.sh" --wiki-root "" --ticket "$TID" --message "$MSG" --log-file "$WS/other.log" 2>/dev/null
grep -q '|MAINTENANCE|wiki-commit|skip|' "$WS/other.log" && [ ! -s "$TAP_LOG" ] &&
  _ok "--log-file is honoured" || _ko "--log-file is honoured"
_ws_rm

rc=0
bash "$WF_LIB_DIR/wiki-finalize.sh" --ticket T-1 --message m >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && _ok "usage: missing --wiki-root exits 2" || _ko "usage exit $rc"

# Killed mid-run (adr-check hangs; the Bash tool's timeout kills the process
# group): the EXIT trap releases the lock.
_ws_new copy
_acquire
printf 'a fixed\n' >"$WIKI/flows/a.md"
mkdir -p "$WIKI/decisions" # adr-check runs only on a wiki with an ADR store (#909)
printf '#!/usr/bin/env bash\nsleep 30\n' >"$LIB/adr-check.sh"
setsid bash "$LIB/wiki-finalize.sh" --wiki-root "$WIKI" --ticket "$TID" --message "$MSG" >/dev/null 2>&1 &
_pid=$!
for _ in $(seq 1 50); do
  pgrep -f "sleep 30" -s "$_pid" >/dev/null 2>&1 && break
  sleep 0.1
done
[ "$(_holder)" = "$TID" ] && _ok "lock held while the run is in flight" || _ko "lock not held mid-run"
kill -TERM -- "-$_pid" 2>/dev/null || true
wait "$_pid" 2>/dev/null || true
[ -z "$(_holder)" ] && _ok "killed run releases the lock" || _ko "killed run left the lock with $(_holder)"
_ws_rm

echo "=== wiki-finalize: core/ is left for a person (workspace-claude-md) ==="
# No core/ change: the log holds no core/ line and is the same as on a wiki
# without core/ (the parity cases above).
for c in committed nothing core_untouched; do
  _ws_new
  root=$(_case "$c")
  _run_new "$root"
  ! grep -q 'core/ left for a person' "$TAP_LOG" &&
    _ok "$c: no core/ warn line" || _ko "$c: $(cat "$TAP_LOG")"
  ! grep -q 'WIKI_LOCK_EXCLUDED' <<<"$NEW_OUT" &&
    _ok "$c: no excluded path printed" || _ko "$c: $NEW_OUT"
  _ws_rm
done

# core/ and flows/ changed: flows/ committed, core/ stays changed, one warn.
_ws_new
mkdir -p "$WIKI/core"
printf '{}\n' >"$WIKI/core/workspace.json"
printf 'rules\n' >"$WIKI/core/rules.md"
git -C "$WIKI" add -A && git -C "$WIKI" commit -q -m core
_acquire
printf 'a fixed\n' >"$WIKI/flows/a.md"
printf 'worker rule\n' >>"$WIKI/core/rules.md"
_run_new "$WIKI"
_files=$(git -C "$WIKI" show --name-only --format= HEAD)
[ "$NEW_HEAD" = "$MSG" ] && [ "$_files" = "flows/a.md" ] &&
  _ok "core+flows: flows/ committed alone" || _ko "core+flows: commit holds $_files (head $NEW_HEAD)"
[ "$(git -C "$WIKI" status --porcelain -- core)" = " M core/rules.md" ] &&
  _ok "core+flows: core/rules.md still changed in the tree" || _ko "core+flows: $(git -C "$WIKI" status --porcelain)"
[ "$(grep -c '|MAINTENANCE|wiki-commit|warn|core/ left for a person: core/rules.md$' "$TAP_LOG")" = 1 ] &&
  _ok "core+flows: one warn line names the path" || _ko "core+flows: $(cat "$TAP_LOG")"
[ "$NEW_RC" = 0 ] && [ -z "$NEW_HOLDER" ] &&
  _ok "core+flows: exit 0, lock released" || _ko "core+flows: rc=$NEW_RC holder=$NEW_HOLDER"
_ws_rm

# Only core/ changed, five paths: nothing committed, first three and +2 more.
_ws_new
_acquire
mkdir -p "$WIKI/core"
for i in 1 2 3 4 5; do printf 'x\n' >"$WIKI/core/n$i.md"; done
_run_new "$WIKI"
[ "$NEW_HEAD" = init ] && [ "$NEW_RC" = 0 ] &&
  _ok "core only: nothing committed, exit 0" || _ko "core only: head=$NEW_HEAD rc=$NEW_RC"
grep -q '|MAINTENANCE|wiki-commit|warn|core/ left for a person: core/n1.md, core/n2.md, core/n3.md (+2 more)$' "$TAP_LOG" &&
  _ok "core only: first three and +N more" || _ko "core only: $(cat "$TAP_LOG")"
_ws_rm

# Review proof through finalize: a newline-and-tab name cannot forge a
# core/ path; the warn lines are one line each and show the name escaped.
_ws_new
mkdir -p "$WIKI/core"
printf 'rules\n' >"$WIKI/core/rules.md"
git -C "$WIKI" add -A && git -C "$WIKI" commit -q -m core
_acquire
printf 'worker rule\n' >>"$WIKI/core/rules.md"
printf 'x\n' >"$WIKI/flows/x.md"
_d="$WIKI/flows/x.md"$'\n'"H"$'\t'"./core"
mkdir -p "$_d" && printf 'y\n' >"$_d/f"
_run_new "$WIKI"
_files=$(git -C "$WIKI" show --name-only --format= HEAD)
[ "$_files" = "flows/x.md" ] && [ "$(git -C "$WIKI" status --porcelain -- core)" = " M core/rules.md" ] &&
  _ok "newline name: core/ not committed" || _ko "newline name: commit holds $_files"
grep -q '|MAINTENANCE|wiki-commit|warn|core/ left for a person: core/rules.md$' "$TAP_LOG" &&
  grep -q "|MAINTENANCE|wiki-commit|warn|unsafe path names left uncommitted: \\\$'flows/x.md\\\\nH\\\\t./core/f'\$" "$TAP_LOG" &&
  _ok "newline name: escaped in one warn line" || _ko "newline name: $(cat "$TAP_LOG")"
[ "$(grep -c '' "$TAP_LOG")" = "$(grep -c '^[0-9TZ:-]*|' "$TAP_LOG")" ] &&
  _ok "newline name: every log line well formed" || _ko "newline name: split log $(cat "$TAP_LOG")"
_ws_rm

echo "=== wiki-finalize: the manifest bootstrap wrote is committed (app-knowledge-in-wiki) ==="
# A wiki made before the manifest: index.md has the plugin's headings, no
# manifest in HEAD. Bootstrap runs at the start of the ticket run, before
# wiki-maintenance takes the lock, so the lock's baseline already lists the
# manifest as dirty; the scoped commit must still include it.
_ws_unmarked() {
  _ws_new
  git -C "$WIKI" rm -q .wiki-manifest.json
  printf '# Index\n\n## File Registry\n\n| File | Description |\n|---|---|\n| flows/a.md | A |\n\n## Lookup by Topic\n\n## Lookup by Service\n' >"$WIKI/index.md"
  git -C "$WIKI" add -A
  git -C "$WIKI" commit -q -m unmarked
  boot_out=$(bash "$WF_LIB_DIR/wiki-bootstrap.sh" --wiki-root "$WIKI")
}
_ws_unmarked
grep -q '^WIKI_BOOTSTRAP_CREATED=.*\.wiki-manifest\.json' <<<"$boot_out" &&
  _ok "fixture: bootstrap wrote the manifest" || _ko "fixture: bootstrap output $boot_out"
root=$(_case committed)
_run_new "$root"
_files=$(git -C "$WIKI" show --name-only --format= HEAD)
[ "$NEW_HEAD" = "$MSG" ] && grep -qx '.wiki-manifest.json' <<<"$_files" && grep -qx 'flows/a.md' <<<"$_files" &&
  _ok "manifest committed with this run's edits" || _ko "commit holds: $_files (head $NEW_HEAD)"
grep -qx 'app/navigation.md' <<<"$_files" && grep -qx 'app/knowledge.md' <<<"$_files" &&
  _ok "scaffolded app files committed while not in HEAD" || _ko "app files missing from commit: $_files"
! grep -qx 'index.md' <<<"$_files" &&
  _ok "other pre-lock files stay out of the scoped commit" || _ko "commit swept in pre-lock files: $_files"
_ws_rm

_ws_unmarked
root=$(_case nothing)
_run_new "$root"
[ "$NEW_HEAD" = "$MSG" ] && [ "$(git -C "$WIKI" show --name-only --format= HEAD | LC_ALL=C sort | tr '\n' ' ')" = ".wiki-manifest.json app/knowledge.md app/navigation.md " ] &&
  _ok "bootstrap's new files alone are committed when nothing else changed" || _ko "head=$NEW_HEAD files=$(git -C "$WIKI" show --name-only --format= HEAD)"
_ws_rm

# Once in HEAD it follows the normal rule: an edit made before the lock was
# taken is someone else's and stays out.
_ws_new
printf '{}\n' >"$WIKI/.wiki-manifest.json"
root=$(_case committed)
_run_new "$root"
_files=$(git -C "$WIKI" show --name-only --format= HEAD)
! grep -qx '.wiki-manifest.json' <<<"$_files" && [ -n "$(git -C "$WIKI" status --porcelain -- .wiki-manifest.json)" ] &&
  _ok "tracked manifest edited before the lock is not committed" || _ko "commit holds: $_files"
_ws_rm

echo "=== wiki-finalize: an ADR written before the lock (#1061) ==="
printf '## Context\nC.\n\n## Decision\nWe will do X.\n\n## Considered Options\nY.\n\n## Consequences\nZ.\n\n## Affected Components\nfoo\n' >"${TMPDIR:-/tmp}/wf-adr-body.$$"
_adr_body="${TMPDIR:-/tmp}/wf-adr-body.$$"
# _store <source flag> <id> <title>: what a ticket phase runs, with no lock.
_store() {
  bash "$LIB/adr-store.sh" write --wiki-root "$WIKI" --title "$3" \
    --components foo "$1" "$2" --body-file "$_adr_body" >/dev/null
}
_files() { git -C "$WIKI" show --name-only --format= HEAD | sort | tr '\n' ' '; }
_dirty() { git -C "$WIKI" status --porcelain --untracked-files=all -- "$@"; }
_fin() { bash "$LIB/wiki-finalize.sh" --wiki-root "$WIKI" --ticket "$TID" --message "$MSG" >/dev/null 2>&1; }

# A new store: neither file is in HEAD.
_ws_new
_store --ticket "$TID" "Do X"
_acquire
printf 'b\n' >>"$WIKI/flows/a.md"
_fin
_same "#1061: own ADR and a new index are committed" \
  "decisions/0001-do-x.md decisions/index.md flows/a.md " "$(_files)"
_ws_rm

# The usual case: the index is in HEAD already. Other sources stay out.
_ws_new
_store --ticket T-0 "Old one"
git -C "$WIKI" add decisions/0001-old-one.md decisions/index.md
git -C "$WIKI" commit -q -m store
_store --ticket "$TID" "Do X"
_store --ticket T-11 "Other ticket"
_acquire
printf 'b\n' >>"$WIKI/flows/a.md"
_fin
_same "#1061: own ADR and a tracked index are committed, no other ADR" \
  "decisions/0002-do-x.md decisions/index.md flows/a.md " "$(_files)"
[ -n "$(_dirty decisions/0003-other-ticket.md)" ] &&
  _ok "#1061: the other ticket's ADR stays uncommitted" || _ko "#1061: others: $(_dirty decisions)"
[ -z "$(_dirty decisions/index.md decisions/0002-do-x.md)" ] &&
  _ok "#1061: nothing of this ticket's ADR is left" || _ko "#1061: left: $(_dirty decisions)"
_ws_rm

# Own ADR already in HEAD, then another ticket's: its index change is not ours.
_ws_new
_store --ticket "$TID" "Do X"
git -C "$WIKI" add decisions/0001-do-x.md decisions/index.md
git -C "$WIKI" commit -q -m store
_store --ticket T-2 "Other ticket"
_acquire
printf 'b\n' >>"$WIKI/flows/a.md"
_fin
_same "#1061: a committed own ADR does not take another ticket's index change" \
  "flows/a.md " "$(_files)"
_ws_rm

# The same id under another source key is not this ticket's ADR.
_ws_new
_store --manual "$TID" "By hand"
_acquire
printf 'b\n' >>"$WIKI/flows/a.md"
_fin
_same "#1061: an ADR with the id under manual: stays uncommitted" "flows/a.md " "$(_files)"
_ws_rm

# The ADR is the only change of the run.
_ws_new
_store --ticket "$TID" "Do X"
_acquire
_fin
_same "#1061: an ADR alone is committed" "decisions/0001-do-x.md decisions/index.md " "$(_files)"
_ws_rm

# An ignored store must not fail the commit of the rest.
_ws_new
printf 'decisions/\n' >"$WIKI/.gitignore"
git -C "$WIKI" add .gitignore
git -C "$WIKI" commit -q -m ignore
_store --ticket "$TID" "Do X"
_acquire
printf 'b\n' >>"$WIKI/flows/a.md"
_fin
_same "#1061: an ignored store leaves the rest committed" "flows/a.md " "$(_files)"
_ws_rm

# --exclude wins over --include-with, for both paths.
_ws_new
mkdir -p "$WIKI/core"
printf 'x\n' >"$WIKI/core/p.md"
printf 'x\n' >"$WIKI/core/q.md"
_acquire
rc=0
bash "$LIB/wiki-lock.sh" commit --wiki-root "$WIKI" --ticket "$TID" --message m \
  --include-with core/p.md core/q.md --exclude core >/dev/null || rc=$?
[ "$rc" = 6 ] && [ -n "$(_dirty core/p.md)" ] && [ -n "$(_dirty core/q.md)" ] &&
  _ok "#1061: --exclude wins over --include-with" || _ko "#1061: exclude rc $rc: $(_files)"
rc=0
bash "$LIB/wiki-lock.sh" commit --wiki-root "$WIKI" --ticket "$TID" --message m \
  --include-with core/p.md >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && _ok "#1061: --include-with with one path exits 2" || _ko "#1061: one path rc $rc"
_ws_rm
rm -f "$_adr_body"

echo "=== wiki-finalize: warn lines name their findings (#909) ==="
# No decisions/ store: adr-check.sh exits 2 there, which was logged as
# "violations found" on every run. Now no adr-check line at all.
_ws_new
root=$(_case committed)
_run_new "$root"
! grep -q '|adr-check|' "$TAP_LOG" &&
  _ok "no decisions/ store: no adr-check warn" || _ko "no decisions/ store: $(cat "$TAP_LOG")"
grep -q "|MAINTENANCE|wiki-verify|warn|1 violation(s): UNREGISTERED_FILE flows/a.md — full output: $WS/T-1-wiki-verify.txt\$" "$TAP_LOG" &&
  _ok "wiki-verify warn names the finding and the saved report" || _ko "wiki-verify warn: $(cat "$TAP_LOG")"
grep -q '^WIKI_VERIFY_SUMMARY|' "$WS/T-1-wiki-verify.txt" 2>/dev/null &&
  _ok "wiki-verify report saved in full" || _ko "wiki-verify report not saved"
! grep -q 'see command output' "$TAP_LOG" && _ok "no 'see command output'" || _ko "still 'see command output'"
_ws_rm

# A real ADR violation: named in the warn, full report saved and printed.
_ws_new
root=$(_case adr_violation)
_run_new "$root"
grep -q "|MAINTENANCE|adr-check|warn|1 violation(s): HEDGED_DECISION decisions/0001-a.md — full output: $WS/T-1-adr-check.txt\$" "$TAP_LOG" &&
  _ok "adr-check warn names the violation and the saved report" || _ko "adr-check warn: $(cat "$TAP_LOG")"
grep -q '^ADR_CHECK_SUMMARY|files=1|violations=1$' "$WS/T-1-adr-check.txt" 2>/dev/null &&
  _ok "adr-check report saved in full" || _ko "adr-check report not saved"
grep -q '^ADR_CHECK|.*|HEDGED_DECISION|' <<<"$NEW_OUT" &&
  _ok "adr-check report reaches the agent" || _ko "adr-check report not printed: $NEW_OUT"
[ "$NEW_HEAD" = "$MSG" ] && _ok "violation still commits" || _ko "violation blocked the commit: $NEW_HEAD"
_ws_rm

# More than three findings: the first three and a count of the rest.
_ws_new
root=$(_case committed)
for i in 1 2 3 4; do printf 'x\n' >"$WIKI/flows/n$i.md"; done
_run_new "$root"
grep -q '|wiki-verify|warn|5 violation(s): UNREGISTERED_FILE flows/a.md; UNREGISTERED_FILE flows/n1.md; UNREGISTERED_FILE flows/n2.md (+2 more) — full output: ' "$TAP_LOG" &&
  _ok "over three findings: first three and +N more" || _ko "over three: $(cat "$TAP_LOG")"
_ws_rm

# adr-check setup error (rc 2) is named as one, not as violations.
_ws_new copy
_acquire
_adr proposed
printf '#!/usr/bin/env bash\necho "ERROR: cannot read store" >&2\nexit 2\n' >"$LIB/adr-check.sh"
bash "$LIB/wiki-finalize.sh" --wiki-root "$WIKI" --ticket "$TID" --message "$MSG" >/dev/null 2>&1 || true
grep -q "|MAINTENANCE|adr-check|warn|setup error (rc 2): ERROR: cannot read store — full output: $WS/T-1-adr-check.txt\$" "$TAP_LOG" &&
  _ok "adr-check rc 2 logs a setup error" || _ko "adr-check rc 2: $(cat "$TAP_LOG")"
_ws_rm

echo "=== ai-context-find ==="
_ws_new
mkdir -p "$WS/t/tickets/A-1--x" "$WS/t/tickets/A-2--y" "$WS/t/other"
: >"$WS/t/tickets/A-1--x/ai-context.md"
: >"$WS/t/tickets/A-2--y/ai-context.md"
: >"$WS/t/other/ai-context.md"
touch -d '200 days ago' "$WS/t/tickets/A-2--y/ai-context.md"
# Old fence (main @ 267c17f), run against the absolute root.
old=$(bash -c '_cutoff=$(date -u -d '"'"'90 days ago'"'"' +%Y-%m-%d 2>/dev/null || date -u -v-90d +%Y-%m-%d)
find "$1" -path "*/tickets/*/ai-context.md" -newermt "$_cutoff"' _ "$WS/t" | sort)
new=$(cd "$WS/t" && bash "$WF_LIB_DIR/ai-context-find.sh" | sort)
_same "find: same files as the old fence" "$old" "$new"
[ "$new" = "$WS/t/tickets/A-1--x/ai-context.md" ] && _ok "find: only recent ticket files" || _ko "find: $new"
# GitHub #864: run from the tickets root itself (Step 2.5a's cwd), no --root.
new=$(cd "$WS/t/tickets" && bash "$WF_LIB_DIR/ai-context-find.sh" | sort)
[ "$new" = "$WS/t/tickets/A-1--x/ai-context.md" ] &&
  _ok "find: from the tickets root with no args (#864)" || _ko "find: from the tickets root gave '$new'"
new=$(cd "$WS/t/tickets/A-1--x" && bash "$WF_LIB_DIR/ai-context-find.sh" --root .. | sort)
[ "$new" = "$WS/t/tickets/A-1--x/ai-context.md" ] &&
  _ok "find: relative --root .. into the tickets root (#864)" || _ko "find: --root .. gave '$new'"
new=$(bash "$WF_LIB_DIR/ai-context-find.sh" --root "$WS/t/tickets" | sort)
[ "$new" = "$WS/t/tickets/A-1--x/ai-context.md" ] &&
  _ok "find: --root <abs tickets path>" || _ko "find: --root abs tickets gave '$new'"
new=$(bash "$WF_LIB_DIR/ai-context-find.sh" --root "$WS/t" --days 365 | sort | sed "s|$WS|\$WS|g" | tr '\n' ' ')
[ "$new" = "\$WS/t/tickets/A-1--x/ai-context.md \$WS/t/tickets/A-2--y/ai-context.md " ] &&
  _ok "find: --root and --days" || _ko "find: --root/--days gave $new"
# A tickets root with another name is searched only when --root names it:
# its ticket folders, one level deep, and old files still drop out. With no
# --root nothing outside a `tickets` folder is ever listed.
mkdir -p "$WS/board/A-1--x" "$WS/board/A-2--y" "$WS/board/A-3--z/artifacts/deep"
: >"$WS/board/A-1--x/ai-context.md"
: >"$WS/board/A-2--y/ai-context.md"
: >"$WS/board/A-3--z/artifacts/deep/ai-context.md"
touch -d '200 days ago' "$WS/board/A-2--y/ai-context.md"
new=$(bash "$WF_LIB_DIR/ai-context-find.sh" --root "$WS/board" | sort)
[ "$new" = "$WS/board/A-1--x/ai-context.md" ] &&
  _ok "find: --root names a tickets root with another name" || _ko "find: --root board gave '$new'"
new=$(cd "$WS/board" && bash "$WF_LIB_DIR/ai-context-find.sh" | sort)
[ -z "$new" ] &&
  _ok "find: no --root, a folder not named tickets lists nothing" || _ko "find: board with no --root gave '$new'"
new=$(bash "$WF_LIB_DIR/ai-context-find.sh" --root "$WS/t" | sort)
[ "$new" = "$WS/t/tickets/A-1--x/ai-context.md" ] &&
  _ok "find: --root with a tickets folder keeps to it" || _ko "find: --root t gave '$new'"
rc=0
bash "$WF_LIB_DIR/ai-context-find.sh" --root "$WS/missing" >/dev/null 2>&1 || rc=$?
[ "$rc" = 1 ] && _ok "find: a find error exits 1, never an empty success" || _ko "find error exit $rc"
rc=0
bash "$WF_LIB_DIR/ai-context-find.sh" --days x >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && _ok "find: bad --days exits 2" || _ko "find: bad --days exit $rc"
_ws_rm

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
