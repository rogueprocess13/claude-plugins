#!/usr/bin/env bash
# test-plan-base-moved.sh — lib/plan-base-moved.sh (GitHub #922): a sibling
# merged into the base branch after the plan was written, touching a plan
# file or a test of one, is reported as PLAN_BASE_MOVED (warn only).
#
# Usage: bash test-plan-base-moved.sh
set -eo pipefail

T_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PBM="$(cd "$T_DIR/.." && pwd)/plan-base-moved.sh"
unset LOG_FILE TAP_LOG TICKET_ID
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}

TID="PBM-1"
PLAN_TS="2026-11-20T12:00:00Z"

# _commit <repo> <date> <path> <text>
_commit() {
  mkdir -p "$(dirname "$1/$3")"
  printf '%s\n' "$4" >"$1/$3"
  git -C "$1" add -A >/dev/null
  GIT_AUTHOR_DATE="$2" GIT_COMMITTER_DATE="$2" git -C "$1" commit -q -m "$3"
}

# _ws — $WS/app (the base repo, main), $WS/wt (a clone standing in for the
# ticket worktree), $WS/tickets/<TID>--x/simple-fix.md naming the plan files,
# and a pipeline log whose plan record is at PLAN_TS.
_ws() {
  WS=$(mktemp -d)
  git init -q -b main "$WS/app"
  _commit "$WS/app" "2026-11-01T00:00:00Z" src/header.component.html "<h1>old</h1>"
  _commit "$WS/app" "2026-11-01T00:00:01Z" src/other.ts "x"
  mkdir -p "$WS/tickets/$TID--x" "$WS/logs"
  cat >"$WS/tickets/$TID--x/simple-fix.md" <<'EOF'
# Fix
## Affected files
- `src/header.component.html` — move the page title
EOF
  printf '%s|EXEC|create-artifact|done|simple-fix\n%s|META|artifact|info|plan:%s\n' \
    "$PLAN_TS" "$PLAN_TS" "$WS/tickets/$TID--x/simple-fix.md" >"$WS/logs/$TID-pipeline.log"
}
_clone() { git clone -q "$WS/app" "$WS/wt"; }
_run() {
  bash "$PBM" "$TID" --base-ref origin/main --log-file "$WS/logs/$TID-pipeline.log" \
    --plan "$WS/tickets/$TID--x/simple-fix.md" --ticket-dir "$WS/tickets/$TID--x" "$WS/wt" 2>&1
}
_warned() { grep -q '|META|gate-warn|warn|PLAN_BASE_MOVED — ' "$WS/logs/$TID-pipeline.log"; }

# 1. A sibling merged after the plan edits a plan file.
_ws
_commit "$WS/app" "2026-11-21T00:00:00Z" src/header.component.html "<h1>sibling</h1>"
_clone
out=$(_run)
if grep -qx 'PLAN_BASE_MOVED=yes' <<<"$out" && grep -qx 'PLAN_BASE_MOVED_FILE=wt/src/header.component.html' <<<"$out" &&
  _warned && grep -q 'PLAN_BASE_MOVED — 1 file(s) changed on origin/main since the plan (2026-11-20T12:00:00Z): wt/src/header.component.html$' "$WS/logs/$TID-pipeline.log"; then
  _ok "a sibling merge touching a plan file is PLAN_BASE_MOVED"
else
  _ko "plan file: $out"
fi
rm -rf "$WS"

# 2. A sibling merged after the plan adds a test of a plan file.
_ws
_commit "$WS/app" "2026-11-21T00:00:00Z" e2e/header.spec.ts "expect title"
_clone
out=$(_run)
grep -qx 'PLAN_BASE_MOVED_FILE=wt/e2e/header.spec.ts' <<<"$out" && _warned &&
  _ok "a sibling's new test of a plan file is PLAN_BASE_MOVED" || _ko "test file: $out"
rm -rf "$WS"

# 3. The base moved, but not in the plan's files or their tests.
_ws
_commit "$WS/app" "2026-11-21T00:00:00Z" src/other.ts "y"
_commit "$WS/app" "2026-11-21T00:00:01Z" test/other.spec.ts "z"
_clone
out=$(_run)
grep -qx 'PLAN_BASE_MOVED=no' <<<"$out" && ! _warned &&
  _ok "no warn when the base moved elsewhere" || _ko "elsewhere: $out"
rm -rf "$WS"

# 4. A plan-file change merged before the plan was written is not a move.
_ws
_commit "$WS/app" "2026-11-19T00:00:00Z" src/header.component.html "<h1>earlier</h1>"
_clone
out=$(_run)
grep -qx 'PLAN_BASE_MOVED=no' <<<"$out" && ! _warned &&
  _ok "no warn when the base did not move since the plan" || _ko "before plan: $out"
rm -rf "$WS"

# 5. No plan record in the log: unknown, nothing written.
_ws
_clone
printf '2026-11-20T12:00:00Z|APPRAISE|appraise|done|ok\n' >"$WS/logs/$TID-pipeline.log"
out=$(_run)
grep -qx 'PLAN_BASE_MOVED=unknown' <<<"$out" && [ "$(wc -l <"$WS/logs/$TID-pipeline.log")" -eq 1 ] &&
  _ok "no plan time: unknown, log untouched" || _ko "no plan time: $out"
rm -rf "$WS"

# 6. Usage.
rc=0
bash "$PBM" "$TID" >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && _ok "usage error exits 2" || _ko "usage rc=$rc"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
