#!/usr/bin/env bash
# test-rereview.sh — the route back to review (merge-at-reviewed-commit,
# design D6): lib/rereview.sh `mark` and `check`, the cap
# (PR_REREVIEW_MAX, REVIEW_HEAD_UNSTABLE), the count after a person's start
# point, and detect-resume.sh's resume at STEP_4_6 with ITERATION unchanged.
set -uo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN="$(cd -P "$HERE/../.." && pwd)"
RR="$PLUGIN/lib/rereview.sh"
DR="$PLUGIN/skills/ticket-detect-resume/detect-resume.sh"
PASSED=0 FAILED=0
ok() { PASSED=$((PASSED + 1)); }
bad() {
  FAILED=$((FAILED + 1))
  echo "FAIL: $1"
}
is() { [ "$2" = "$3" ] && ok || bad "$1: '$2', not '$3'"; }
has() { case "$2" in *"$3"*) ok ;; *) bad "$1: no '$3' in: $2" ;; esac }
hasnt() { case "$2" in *"$3"*) bad "$1: '$3' in: $2" ;; *) ok ;; esac }

W=$(mktemp -d) || exit 1
W=$(cd -P "$W" && pwd) || exit 1
trap 'rm -rf "${W:?}"' EXIT
unset FLEET_START_POINT FLEET_WORKER_PID FLEET_GENERATION PR_REREVIEW_MAX \
  FLEET_CONTROL_STATE_DIR FLEET_PIPELINE_LOG_DIR FLEET_CONTROL_FACTS
SHA=$(printf 'a%.0s' {1..40})
NEW=$(printf 'b%.0s' {1..40})
LOG="$W/T-1-pipeline.log"
T=2026-12-24T00:00:00Z

review() {
  printf '%s\n' "$T|PR-REVIEW|find-pr|start|Finding PR" \
    "$T|META|pr-reviewed|info|acme/app#12 $SHA develop" \
    "$T|PR-REVIEW|pr-review|done|${1:-OK} — Verdict: fine" >>"$LOG"
}
skip() { echo "$T|META|pr-auto-merge|skip|$1, not auto-merging" >>"$LOG"; }
moved() { skip "REVIEWED_HEAD_MOVED: PR 12 head ${NEW:0:12} is not the reviewed commit ${SHA:0:12} on develop"; }
fresh() {
  printf '%s\n' "$T|META|schema|info|1" "$T|META|title|info|x" >"$LOG"
}
rr() { bash "$RR" "$1" T-1 --log-file "$LOG" 2>&1; }
field() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }

# ── No re-review code: nothing ─────────────────────────────────────────────
fresh
review
skip "CHECKS_PENDING: PR 12 checks still running"
out=$(rr mark)
is "mark, other skip: exit" "$?" 1
is "mark, other skip: state" "$(field "$out" REREVIEW)" none
hasnt "mark, other skip: no marker" "$(cat "$LOG")" "|META|rereview|"
is "check, other skip" "$(field "$(rr check)" REREVIEW)" none

# A skip before the last passing review does not count.
fresh
review
moved
review
is "check, skip of an earlier review" "$(field "$(rr check)" REREVIEW)" none

# ── A moved head: the marker, the cycle, the pull request ──────────────────
fresh
review
moved
is "check, moved" "$(field "$(rr check)" REREVIEW)" due
out=$(rr mark)
is "mark 1: exit" "$?" 0
is "mark 1: state" "$(field "$out" REREVIEW)" spawn
is "mark 1: cycle" "$(field "$out" CYCLE)" 1
has "mark 1: marker" "$(cat "$LOG")" "|META|rereview|info|acme/app#12 reason=REVIEWED_HEAD_MOVED cycle=1"
# A second mark before the review ran (a stop between mark and spawn)
# writes nothing new.
out=$(rr mark)
is "mark again: exit" "$?" 0
is "mark again: markers" "$(grep -c '|META|rereview|' "$LOG")" 1

# The second cycle, then the cap.
review
moved
out=$(rr mark)
is "mark 2: cycle" "$(field "$out" CYCLE)" 2
review
moved
is "check past the cap" "$(field "$(rr check)" REREVIEW)" exhausted
out=$(rr mark)
is "mark 3: exit" "$?" 2
is "mark 3: state" "$(field "$out" REREVIEW)" stop
has "mark 3: gate-stop" "$(cat "$LOG")" "|META|gate-stop|fail|REVIEW_HEAD_UNSTABLE: acme/app#12 "
is "mark 3: markers" "$(grep -c '|META|rereview|' "$LOG")" 2

# PR_REREVIEW_MAX: a higher cap lets it go on; not digits only is 2.
PR_REREVIEW_MAX=5 out=$(PR_REREVIEW_MAX=5 bash "$RR" check T-1 --log-file "$LOG")
is "max 5: due" "$(field "$out" REREVIEW)" due
out=$(PR_REREVIEW_MAX=x bash "$RR" check T-1 --log-file "$LOG")
is "max x: 2" "$(field "$out" REREVIEW)" exhausted

# One of a set names its repository; the base code goes back too.
fresh
review
skip "REVIEWED_BASE_MOVED: acme/web: PR 7 base main is not the reviewed base develop"
out=$(rr mark)
has "set: marker" "$(cat "$LOG")" "|META|rereview|info|acme/web#7 reason=REVIEWED_BASE_MOVED cycle=1"

# A forged field in the skip line cannot inject: the PR is matched strictly.
fresh
review
skip "REVIEWED_HEAD_MOVED: PR 12x head"
out=$(rr mark)
is "no number: unknown" "$(field "$out" PR)" unknown

# A failed review terminal ends the window.
fresh
review
moved
review WARN
is "warn after: none" "$(field "$(rr check)" REREVIEW)" none

# Usage.
bash "$RR" mark >/dev/null 2>&1
is "usage exit" "$?" 64
bash "$RR" mark T-1 --log-file "$W/none.log" >/dev/null 2>&1
is "unreadable log exit" "$?" 1

# ── The start point: markers before it do not count ────────────────────────
fresh
review
moved
rr mark >/dev/null
review
moved
rr mark >/dev/null
lines=$(wc -l <"$LOG" | tr -d ' ')
echo "$T|META|ticket-start|info|by=person epoch=1 from-line=$lines" >>"$LOG"
review
moved
out=$(FLEET_START_POINT="T-1:3:$lines:1" FLEET_WORKER_PID=$$ FLEET_GENERATION=3 \
  bash "$RR" mark T-1 --log-file "$LOG" 2>&1)
is "after a start: spawn" "$(field "$out" REREVIEW)" spawn
is "after a start: cycle" "$(field "$out" CYCLE)" 1
out=$(bash "$RR" check T-1 --log-file "$LOG" 2>&1)
is "no start point: the whole log" "$(field "$out" CYCLE)" 3

# ── detect-resume.sh: STEP_4_6, ITERATION unchanged ────────────────────────
dr_root="$W/root"
mkdir -p "$dr_root/logs" "$W/home"
dr() {
  # This checkout's lib and a scratch HOME: no synced ~/.claude/skills/lib
  # is needed (CI has none) and none is read.
  (cd "$dr_root" && HOME="$W/home" CLAUDE_SKILLS_LIB="$PLUGIN/lib" REPOS_ROOT="$dr_root" \
    bash "$DR" T-1 2>/dev/null) |
    sed -n "s/^  $1: *//p"
}
dr_log() {
  LOG="$dr_root/logs/T-1-pipeline.log"
  printf '%s\n' "$T|META|schema|info|1" "$T|META|title|info|x" \
    "$T|VERIFY|verify|done|PASS" >"$LOG"
}
dr_log
review
moved
is "resume: moved head" "$(dr RESUME_STEP)" STEP_4_6
is "resume: ITERATION" "$(dr ITERATION)" 0
bash "$RR" mark T-1 --log-file "$LOG" >/dev/null
is "resume: marked" "$(dr RESUME_STEP)" STEP_4_6
review
moved
bash "$RR" mark T-1 --log-file "$LOG" >/dev/null
review
moved
# Two markers, the cap: no review again; the usual route.
resume=$(dr RESUME_STEP)
[ "$resume" != STEP_4_6 ] && ok || bad "resume past the cap: $resume"
is "resume past the cap: ITERATION" "$(dr ITERATION)" 0
dr_log
review
skip "CHECKS_FAILING: PR 12 a check failed"
resume=$(dr RESUME_STEP)
[ "$resume" != STEP_4_6 ] && ok || bad "resume, other skip: $resume"

echo "test-rereview: $PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
