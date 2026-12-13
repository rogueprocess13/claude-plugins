#!/usr/bin/env bash
# test-verify-carry.sh — lib/verify-carry.sh (SUN-54 retro, proposal 2).
#
# A VERIFY PASS carries across a PR iteration only when nothing but docs
# moved, the PASS left nothing unaddressed, and the record matches it.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-verify-carry.sh

set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
VC="$LIB_DIR/verify-carry.sh"
TID="T-1"

unset LOG_FILE TAP_LOG REPOS_ROOT WIKI_ROOT

PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_git() { git -c user.email=t@t -c user.name=t -c commit.gpgsign=false "$@"; }

# _ws_new — repos app and wiki, each with a ticket worktree; a log with one
# VERIFY PASS (phase-result unaddressed=$1) and its heads record.
_ws_new() {
  WS=$(mktemp -d)
  WS=$(cd "$WS" && pwd -P)
  export HOME="$WS/home" TICKET_TMP_DIR="$WS/scratch"
  mkdir -p "$HOME" "$WS/logs"
  mkdir -m 700 "$TICKET_TMP_DIR"
  local r
  for r in app wiki; do
    mkdir -p "$WS/$r"
    _git -C "$WS/$r" init -q -b main
    mkdir -p "$WS/$r/src" "$WS/$r/docs"
    echo a >"$WS/$r/src/a.ts"
    echo d >"$WS/$r/docs/d.md"
    _git -C "$WS/$r" add -A
    _git -C "$WS/$r" commit -q -m init
    _git -C "$WS/$r" worktree add -q -b feat "$WS/.ticket-auto/worktrees/$TID/$r"
  done
  LOG="$WS/logs/$TID-pipeline.log"
  printf '%s\n' '2026-12-06T10:00:00Z|IMPLEMENT|implement|done|pushed' >"$LOG"
  _pass_verify "${1:-}"
}

_wt() { echo "$WS/.ticket-auto/worktrees/$TID/$1"; }

# _pass_verify UNADDRESSED — the lines post-spawn + spawn_agent_post write.
_pass_verify() {
  printf '%s\n' "2026-12-06T10:10:00Z|META|phase-result|info|{\"phase\":\"VERIFY\",\"claimed_verdict\":\"PASS\",\"unaddressed\":\"$1\"}" >>"$LOG"
  printf '%s\n' '2026-12-06T10:10:01Z|META|verifier-result|info|{"verifier":"playwright_uat","verdict":"PASS","score":1.0,"criteria_met":19,"criteria_total":19,"attempt":1,"phase":"VERIFY"}' >>"$LOG"
  bash "$VC" record $TID --log-file "$LOG" --repos-root "$WS"
  printf '%s\n' '2026-12-06T10:10:02Z|VERIFY|verify|done|PASS — 19/19' >>"$LOG"
}

_commit() { # REPO FILE
  echo x >>"$(_wt "$1")/$2"
  _git -C "$(_wt "$1")" commit -qam "change $2"
}

_check() { bash "$VC" check $TID --log-file "$LOG" --repos-root "$WS" --wiki-root "$WS/wiki"; }

_ws_rm() { [ -n "${WS:-}" ] && rm -rf "$WS"; }

test_record_writes_heads() {
  _ws_new
  local line rc=0
  line=$(grep '|META|verify-heads|info|' "$LOG" | cut -d'|' -f5)
  [[ "$line" == "app="*";wiki="* ]] || rc=1
  _ws_rm
  return $rc
}

test_wiki_only_move_carries() {
  _ws_new
  _commit wiki src/a.ts # any file in the wiki repo is docs
  local out rc=0
  out=$(_check)
  grep -qx 'VERIFY_CARRY=yes' <<<"$out" || rc=1
  tail -1 "$LOG" | grep -q '|VERIFY|verify|done|PASS — carried' || rc=1
  [ "$(grep -c '"verifier":"playwright_uat"' "$LOG")" -eq 2 ] || rc=1
  grep '"verifier":"playwright_uat"' "$LOG" | tail -1 | grep -q '"criteria_met":19' || rc=1
  _ws_rm
  return $rc
}

test_app_docs_only_move_carries() {
  _ws_new
  _commit app docs/d.md
  local rc=0
  grep -qx 'VERIFY_CARRY=yes' <<<"$(_check)" || rc=1
  _ws_rm
  return $rc
}

test_app_code_move_does_not_carry() {
  _ws_new
  _commit app src/a.ts
  local out rc=0
  out=$(_check)
  grep -qx 'VERIFY_CARRY=no' <<<"$out" && grep -qx 'REASON=code-changed' <<<"$out" || rc=1
  [ "$(grep -c '|VERIFY|verify|done|' "$LOG")" -eq 1 ] || rc=1
  _ws_rm
  return $rc
}

test_nested_docs_dir_is_code() {
  _ws_new
  mkdir -p "$(_wt app)/src/docs"
  echo r >"$(_wt app)/src/docs/route.ts"
  _git -C "$(_wt app)" add -A
  _git -C "$(_wt app)" commit -qm "nested docs"
  grep -qx 'REASON=code-changed' <<<"$(_check)"
  local rc=$?
  _ws_rm
  return $rc
}

test_code_renamed_to_md_is_code() {
  _ws_new
  _git -C "$(_wt app)" mv src/a.ts src/a.md
  _git -C "$(_wt app)" commit -qm "rename"
  grep -qx 'REASON=code-changed' <<<"$(_check)"
  local rc=$?
  _ws_rm
  return $rc
}

test_unaddressed_does_not_carry() {
  _ws_new "break-glass not seen live"
  _commit wiki docs/d.md
  grep -qx 'REASON=unaddressed' <<<"$(_check)"
  local rc=$?
  _ws_rm
  return $rc
}

test_no_record_does_not_carry() {
  _ws_new
  sed -i '/|META|verify-heads|/d' "$LOG"
  grep -qx 'REASON=no-record' <<<"$(_check)"
  local rc=$?
  _ws_rm
  return $rc
}

test_fail_does_not_carry() {
  _ws_new
  printf '%s\n' '2026-12-06T10:20:00Z|VERIFY|verify|fail|FAIL — 18/19' >>"$LOG"
  grep -qx 'REASON=not-pass' <<<"$(_check)"
  local rc=$?
  _ws_rm
  return $rc
}

test_new_worktree_does_not_carry() {
  _ws_new
  mkdir -p "$WS/api"
  _git -C "$WS/api" init -q -b main
  echo a >"$WS/api/a"
  _git -C "$WS/api" add -A
  _git -C "$WS/api" commit -q -m init
  _git -C "$WS/api" worktree add -q -b feat "$(_wt api)"
  grep -qx 'REASON=new-worktree' <<<"$(_check)"
  local rc=$?
  _ws_rm
  return $rc
}

test_carry_twice_needs_a_fresh_record() {
  _ws_new
  _commit wiki docs/d.md
  _check >/dev/null
  _commit wiki docs/d.md
  local rc=0
  grep -qx 'VERIFY_CARRY=yes' <<<"$(_check)" || rc=1
  _commit app src/a.ts
  grep -qx 'REASON=code-changed' <<<"$(_check)" || rc=1
  _ws_rm
  return $rc
}

test_detect_resume_routes_a_carried_pass_to_pr_review() {
  _ws_new
  local dr="$LIB_DIR/../skills/ticket-detect-resume/detect-resume.sh" out rc=0
  printf '%s\n' '2026-12-06T10:30:00Z|PR-REVIEW|pr-review|done|WARN — 22/23' \
    '2026-12-06T10:40:00Z|IMPLEMENT|implement|done|iteration 1' >>"$LOG"
  _commit wiki docs/d.md
  grep -qx 'VERIFY_CARRY=yes' <<<"$(_check)" || rc=1
  out=$(cd "$WS" && REPOS_ROOT="$WS" CLAUDE_SKILLS_LIB="$LIB_DIR" bash "$dr" $TID 2>&1) || true
  grep -q '^  RESUME_STEP: *STEP_4_6$' <<<"$out" || {
    echo "$out" | tail -20 >&2
    rc=1
  }
  _ws_rm
  return $rc
}

test_usage() {
  local rc=0
  bash "$VC" check 2>/dev/null && rc=1
  bash "$VC" check $TID 2>/dev/null && rc=1
  bash "$VC" bogus $TID --log-file /dev/null 2>/dev/null && rc=1
  bash "$VC" check 'T|1' --log-file /dev/null 2>/dev/null && rc=1
  return $rc
}

_run "record writes the worktree heads" test_record_writes_heads
_run "a wiki-only move carries the PASS" test_wiki_only_move_carries
_run "a docs-only app move carries the PASS" test_app_docs_only_move_carries
_run "an app code move does not carry" test_app_code_move_does_not_carry
_run "a nested docs/ dir is code, not docs" test_nested_docs_dir_is_code
_run "a code file renamed to .md does not carry" test_code_renamed_to_md_is_code
_run "a PASS with UNADDRESSED does not carry" test_unaddressed_does_not_carry
_run "no heads record does not carry" test_no_record_does_not_carry
_run "a later FAIL does not carry" test_fail_does_not_carry
_run "a worktree the record does not list does not carry" test_new_worktree_does_not_carry
_run "a carried PASS can carry again, until code moves" test_carry_twice_needs_a_fresh_record
_run "detect-resume routes a carried PASS to PR review" test_detect_resume_routes_a_carried_pass_to_pr_review
_run "usage errors exit 2" test_usage

echo ""
echo "verify-carry: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
