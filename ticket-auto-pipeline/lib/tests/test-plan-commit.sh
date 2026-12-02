#!/usr/bin/env bash
# test-plan-commit.sh — unit tests for lib/plan-commit.sh, the router's commit
# of a ticket's OpenSpec plan (GitHub #912). Workspaces come from
# test-appraise-exec-coherence.sh's _ws_new; fixtures/plan-commit/<case>.log
# are the lines appraise-exec-coherence.sh wrote for these cases before the
# commit moved here, so the log contract is unchanged.
#
# Usage: bash test-plan-commit.sh
set -eo pipefail

PC_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PC="$(cd "$PC_TEST_DIR/.." && pwd)/plan-commit.sh"
PC_FX="$PC_TEST_DIR/fixtures/plan-commit"
AEC_TEST_LIB_ONLY=1 source "$PC_TEST_DIR/test-appraise-exec-coherence.sh"
set +e

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}

_tracked() { # number of change-dir files git tracks in the tickets root
  [ -d "$WS/tickets/.git" ] || {
    echo 0
    return
  }
  git -C "$WS/tickets" ls-files openspec/changes/t-5-fix-it | wc -l | tr -d ' '
}

echo "=== the old Step 3.4 commit lines, now from the router ==="
for c in complex_ok complex_noop complex_not_git complex_nested; do
  _ws_new "$c"
  rc=0
  out=$(cd "$WS/tickets" && bash "$PC" "$TID") || rc=$?
  got=$(_mask <"$TAP_LOG")
  [ "$got" = "$(cat "$PC_FX/$c.log")" ] && _ok "$c: log" || _ko "$c: log was: $got"
  [ "$rc" = 0 ] && _ok "$c: exit 0" || _ko "$c: exit $rc"
  case "$c" in
  complex_ok)
    [ "$(_tracked)" = 2 ] && _ok "complex_ok: change dir committed" || _ko "complex_ok: $(_tracked) files tracked"
    grep -q '^PLAN_COMMIT=committed$' <<<"$out" && _ok "complex_ok: PLAN_COMMIT=committed" || _ko "complex_ok: $out"
    grep -q '|gate|artifact-persisted|ok|committed|' "$HB_LOG_FILE" && _ok "complex_ok: persisted heartbeat" || _ko "complex_ok: heartbeat"
    ;;
  complex_noop)
    grep -q '^PLAN_COMMIT=noop$' <<<"$out" && _ok "complex_noop: PLAN_COMMIT=noop" || _ko "complex_noop: $out"
    ;;
  complex_not_git)
    grep -q '^PLAN_COMMIT=not-git$' <<<"$out" && _ok "complex_not_git: PLAN_COMMIT=not-git" || _ko "complex_not_git: $out"
    [ ! -e "$WS/tickets/.git" ] && _ok "complex_not_git: no repo created" || _ko "complex_not_git: .git appeared"
    ;;
  complex_nested)
    grep -q '^PLAN_COMMIT=commit-failed$' <<<"$out" && _ok "complex_nested: commit-failed" || _ko "complex_nested: $out"
    grep -q '|gate|artifact-persisted|warn|commit-failed|' "$HB_LOG_FILE" && _ok "complex_nested: warn heartbeat" || _ko "complex_nested: heartbeat"
    ;;
  esac
  _ws_rm
done

echo "=== no change dir: nothing logged, nothing committed ==="
_ws_new simple_ok
rc=0
out=$(cd "$WS/tickets" && bash "$PC" "$TID") || rc=$?
[ "$rc" = 0 ] && grep -q '^PLAN_COMMIT=none$' <<<"$out" && _ok "simple: PLAN_COMMIT=none" || _ko "simple: rc=$rc $out"
[ ! -s "$TAP_LOG" ] && _ok "simple: no log line" || _ko "simple: $(cat "$TAP_LOG")"
_ws_rm

echo "=== several change dirs: warn, commit nothing ==="
_ws_new ambiguous
rc=0
out=$(cd "$WS/tickets" && bash "$PC" "$TID") || rc=$?
[ "$rc" = 0 ] && grep -q '^PLAN_COMMIT=ambiguous$' <<<"$out" && _ok "ambiguous: PLAN_COMMIT=ambiguous" || _ko "ambiguous: rc=$rc $out"
grep -q '|META|gate-warn|warn|OPENSPEC_ARTIFACT_COMMIT — ambiguous' "$TAP_LOG" && _ok "ambiguous: warn line" || _ko "ambiguous: $(cat "$TAP_LOG")"
[ "$(_tracked)" = 0 ] && _ok "ambiguous: nothing committed" || _ko "ambiguous: committed"
_ws_rm

echo "=== --log-file wins; an unfilled placeholder reads as absent ==="
_ws_new complex_ok
alt="$WS/logs/alt-pipeline.log"
(cd "$WS/tickets" && bash "$PC" "$TID" --log-file "$alt") >/dev/null
grep -q 'OPENSPEC_ARTIFACT_COMMIT — rc=0' "$alt" && [ ! -s "$TAP_LOG" ] && _ok "--log-file used" || _ko "--log-file not used"
_ws_rm
_ws_new complex_ok
(cd "$WS/tickets" && bash "$PC" "$TID" --log-file "{LOG_FILE}") >/dev/null
grep -q 'OPENSPEC_ARTIFACT_COMMIT — rc=0' "$TAP_LOG" && _ok "{LOG_FILE} placeholder ignored" || _ko "placeholder: $(cat "$TAP_LOG")"
_ws_rm

echo "=== the commit leaves the plan files as they were (plan binding hashes them) ==="
_ws_new complex_ok
before=$(cd "$WS/tickets" && find openspec -type f -exec sha256sum {} + | sort)
(cd "$WS/tickets" && bash "$PC" "$TID") >/dev/null
after=$(cd "$WS/tickets" && find openspec -type f -exec sha256sum {} + | sort)
[ "$before" = "$after" ] && _ok "plan bytes unchanged" || _ko "plan bytes changed"
_ws_rm

echo "=== usage ==="
rc=0
bash "$PC" >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && _ok "no TICKET-ID: exit 2" || _ko "no TICKET-ID: rc=$rc"
rc=0
bash "$PC" A B >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && _ok "two ids: exit 2" || _ko "two ids: rc=$rc"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
