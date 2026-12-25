#!/usr/bin/env bash
# test-appraise-exec-coherence.sh — unit tests for lib/appraise-exec-coherence.sh
# (ticket-appraise-exec Step 3.4, skill-deterministic-extraction 5).
#
# fixtures/appraise-exec-coherence/<case>.log were produced by running the
# pre-extraction Step 3.4 fences of ticket-appraise-exec SKILL.md (main @
# 20b4113: the get_complexity line, the artifact-presence block, then either
# the gate-stop line or the commit block, as the prose's coherence rules
# choose) over the workspaces built below — never by the script. Timestamps
# are masked to TS and the workspace path to $WS. In the gate-stop line the
# prose's {artifact-found} placeholder is filled with what the block found:
# simple-fix, ambiguous (several change dirs), openspec, else none.
# Issue #763 added simple_not_git, complex_not_git and complex_nested. GitHub
# #912 moved the commit to plan-commit.sh: the complex fixtures here are now
# empty, and their old commit lines are fixtures/plan-commit/<case>.log.
#
# Usage: bash test-appraise-exec-coherence.sh
# With AEC_TEST_LIB_ONLY=1 the file only defines its helpers.
set -eo pipefail

AEC_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AEC_LIB_DIR="$(cd "$AEC_TEST_DIR/.." && pwd)"
AEC="$AEC_LIB_DIR/appraise-exec-coherence.sh"
AEC_FX="$AEC_TEST_DIR/fixtures/appraise-exec-coherence"
TID="T-5"
AEC_CASES="simple_ok simple_missing simple_openspec complex_ok complex_noop complex_no_tasks no_score ambiguous complex_not_git simple_not_git complex_nested"

unset LOG_FILE TAP_LOG HB_LOG_FILE CLAUDE_LOG_FILE REPOS_ROOT FLEET_WORKER_PID FLEET_GENERATION

_ws_new() { # case
  WS=$(mktemp -d)
  WS=$(cd "$WS" && pwd -P)
  mkdir -p "$WS/logs" "$WS/home/.claude/skills" "$WS/tickets/$TID--fix-it"
  mkdir -m 700 "$WS/scratch"
  ln -s "$AEC_LIB_DIR" "$WS/home/.claude/skills/lib"
  export HOME="$WS/home" TICKET_TMP_DIR="$WS/scratch" CLAUDE_SKILLS_LIB="$AEC_LIB_DIR"
  export TAP_LOG="$WS/logs/$TID-pipeline.log" HB_LOG_FILE="$WS/logs/$TID-heartbeat.log"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  : >"$TAP_LOG"
  TD="$WS/tickets/$TID--fix-it"
  local score="" sf=0 os=0 tasks=1 git=1 two=0 pre=0
  case "$1" in
  simple_ok) score=simple sf=1 ;;
  simple_missing) score=simple ;;
  simple_openspec) score=simple os=1 ;;
  complex_ok) score=complex os=1 ;;
  complex_noop) score=complex os=1 pre=1 ;;
  complex_no_tasks) score=complex os=1 tasks=0 ;;
  no_score) sf=1 ;;
  ambiguous) score=complex os=1 two=1 ;;
  complex_not_git) score=complex os=1 git=0 ;;
  simple_not_git) score=simple sf=1 git=0 ;;
  complex_nested) score=complex os=1 git=2 ;;
  esac
  {
    echo "# Notes"
    echo
    echo "## Complexity"
    [ -z "$score" ] || echo "**Score:** $score"
    echo
    echo "## Initial Investigation"
  } >"$TD/notes.md"
  [ "$sf" = 0 ] || printf '# Simple fix\n' >"$TD/simple-fix.md"
  if [ "$os" = 1 ]; then
    mkdir -p "$WS/tickets/openspec/changes/t-5-fix-it"
    printf '# Proposal\n' >"$WS/tickets/openspec/changes/t-5-fix-it/proposal.md"
    [ "$tasks" = 0 ] || printf -- '- [ ] 1.1 do it\n' >"$WS/tickets/openspec/changes/t-5-fix-it/tasks.md"
  fi
  if [ "$two" = 1 ]; then
    mkdir -p "$WS/tickets/openspec/changes/t-5-other"
    printf -- '- [ ] 1.1\n' >"$WS/tickets/openspec/changes/t-5-other/tasks.md"
  fi
  # git=2: the unsupported layout, a tickets root inside another repo.
  [ "$git" != 2 ] || git -C "$WS" init -q
  if [ "$git" = 1 ]; then
    git -C "$WS/tickets" init -q
    printf 'openspec/\n' >"$WS/tickets/.gitignore"
    git -C "$WS/tickets" add .gitignore
    git -C "$WS/tickets" commit -q -m init
    if [ "$pre" = 1 ]; then
      git -C "$WS/tickets" add -f openspec/changes/t-5-fix-it/
      git -C "$WS/tickets" commit -q -m pre
    fi
  fi
}
_ws_rm() { [ -n "${WS:-}" ] && rm -rf "$WS" 2>/dev/null || true; }
_mask() { sed -e "s|$WS|\$WS|g" -e 's/[0-9]\{4\}-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z/TS/g'; }

[ "${AEC_TEST_LIB_ONLY:-0}" = 1 ] && return 0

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

echo "=== parity with the Step 3.4 fences ==="
for c in $AEC_CASES; do
  _ws_new "$c"
  rc=0
  out=$(cd "$WS/tickets" && bash "$AEC" "$TID" "$TD") || rc=$?
  _same "$c: log" "$(cat "$AEC_FX/$c.log")" "$(_mask <"$TAP_LOG")"
  case "$c" in
  simple_ok | complex_ok | complex_noop | complex_not_git | simple_not_git | complex_nested) want=0 ;;
  *) want=1 ;;
  esac
  [ "$rc" = "$want" ] && _ok "$c: exit $want" || _ko "$c: exit $rc (want $want)"
  case "$c" in
  complex_ok | complex_noop | complex_not_git | complex_nested)
    # GitHub #912: the check commits nothing; plan-commit.sh (the router) does.
    n=0
    [ ! -d "$WS/tickets/.git" ] || n=$(git -C "$WS/tickets" ls-files openspec/changes/t-5-fix-it | wc -l | tr -d ' ')
    want_n=0
    [ "$c" != complex_noop ] || want_n=2
    [ "$n" = "$want_n" ] && _ok "$c: nothing committed" || _ko "$c: $n files tracked (want $want_n)"
    ! grep -q '^COMMIT_RC=' <<<"$out" && _ok "$c: no COMMIT_RC" || _ko "$c: $out"
    ! grep -q 'artifact-persisted' "$HB_LOG_FILE" 2>/dev/null && _ok "$c: no artifact-persisted heartbeat" || _ko "$c: persisted heartbeat written"
    grep -q '|gate|coherence-check|ok|' "$HB_LOG_FILE" && _ok "$c: ok heartbeat" || _ko "$c: heartbeat"
    ;;
  simple_not_git)
    ! grep -q 'OPENSPEC_ARTIFACT' "$TAP_LOG" && _ok "simple_not_git: no OPENSPEC_ARTIFACT line" || _ko "simple_not_git: $(cat "$TAP_LOG")"
    ;;
  simple_missing)
    grep -q '^ARTIFACT=none$' <<<"$out" && _ok "simple_missing: ARTIFACT=none" || _ko "simple_missing: $out"
    grep -q '|gate|coherence-check|fail|' "$HB_LOG_FILE" && _ok "simple_missing: fail heartbeat" || _ko "simple_missing: heartbeat"
    ;;
  simple_ok)
    grep -q '|gate|coherence-check|ok|complexity-artifact match|{"declared":"simple","artifact":"simple-fix"}' "$HB_LOG_FILE" &&
      _ok "simple_ok: ok heartbeat" || _ko "simple_ok: heartbeat"
    ;;
  esac
  _ws_rm
done

echo "=== a score that is neither simple nor complex ==="
# get_complexity prints the word after **Score:** as written, and one line per
# Score line it finds. Only `simple` and `complex` are coherent with anything.
for c in "Complex|complex_ok" "Complex|no_score" "two|complex_ok"; do
  _ws_new "${c#*|}"
  case "${c%%|*}" in
  two) printf '# Notes\n\n## Complexity\n**Score:** complex\n**Score:** simple\n' >"$TD/notes.md" ;;
  *) printf '# Notes\n\n## Complexity\n**Score:** %s (escalated)\n' "${c%%|*}" >"$TD/notes.md" ;;
  esac
  [ "$c" != "Complex|no_score" ] || rm -f "$TD/simple-fix.md"
  rc=0
  out=$(cd "$WS/tickets" && bash "$AEC" "$TID" "$TD") || rc=$?
  [ "$rc" = 1 ] && _ok "$c: exit 1" || _ko "$c: exit $rc (want 1): $out"
  [ "$(grep -c '|META|gate-stop|fail|COMPLEXITY_ARTIFACT_MISMATCH — declared=' "$TAP_LOG")" = 1 ] && [ "$(wc -l <"$TAP_LOG" | tr -d ' ')" = 1 ] &&
    _ok "$c: one gate-stop line" || _ko "$c: log: $(cat "$TAP_LOG")"
  [ "$(grep -c '^COMPLEXITY=' <<<"$out")" = 1 ] && [ "$(wc -l <<<"$out" | tr -d ' ')" = 4 ] && _ok "$c: output is four lines" || _ko "$c: output: $out"
  ! grep -q '|gate|coherence-check|ok|' "$HB_LOG_FILE" 2>/dev/null && _ok "$c: no ok heartbeat" || _ko "$c: ok heartbeat written"
  _ws_rm
done

echo "=== usage ==="
rc=0
bash "$AEC" "$TID" >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && _ok "missing TICKET_DIR: exit 2" || _ko "missing TICKET_DIR: rc=$rc"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
