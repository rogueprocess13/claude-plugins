#!/usr/bin/env bash
# test-ticket-setup.sh — skills/ticket-setup/setup.sh: the workspace folder
# a second run must find again, and the folders it must not write over.
# Linear is a stub (lib copy with its own linear-api.sh).
#
# Usage: bash test-ticket-setup.sh
set -eo pipefail

TS_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TS_LIB_DIR="$(cd "$TS_TEST_DIR/.." && pwd)"
SETUP="$TS_LIB_DIR/../skills/ticket-setup/setup.sh"

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}

WS=$(mktemp -d)
WS=$(cd "$WS" && pwd -P)
trap 'rm -rf "$WS"' EXIT
mkdir "$WS/lib"
cp -p "$TS_LIB_DIR/"*.sh "$WS/lib/"
cat >"$WS/lib/linear-api.sh" <<'EOF'
get_issue() { jq -n --arg id "$1" --arg t "$STUB_TITLE" '{identifier: $id, title: $t, description: "None", state: {name: "Todo"}, labels: {nodes: []}, project: {name: "Sample"}}'; }
get_comments() { printf '%s\n' '[]'; }
EOF

# _setup <case dir> <ID> <title> → stdout+stderr in $OUT, exit code in $RC
_setup() {
  mkdir -p "$1/tickets"
  RC=0
  OUT=$(cd "$1/tickets" && env -u REPOS_ROOT -u CLAUDE_LOG_FILE CLAUDE_SKILLS_LIB="$WS/lib" STUB_TITLE="$3" \
    bash "$SETUP" "$2" 2>&1 </dev/null) || RC=$?
}
_json() { sed -n '/^{/,$p' <<<"$OUT"; }

echo "=== a title with no ASCII letter or digit ==="
C="$WS/c1"
_setup "$C" WIL-4 "日本語"
dir=$(_json | jq -r '.ticket_dir // empty' 2>/dev/null || true)
[ "$RC" -eq 0 ] && [ -f "$dir/notes.md" ] && _ok "first run makes the workspace" || _ko "first run: rc=$RC $OUT"
case "$(basename "${dir:-x}")" in
WIL-4--?*) _ok "the folder name has a slug" ;;
*) _ko "folder name has no slug: ${dir:-none}" ;;
esac
[ -n "$dir" ] && echo "edited by the appraisal" >>"$dir/notes.md"
before=$(cat "$dir/notes.md" 2>/dev/null || true)
_setup "$C" WIL-4 "日本語"
[ "$RC" -eq 0 ] && [ "$(_json | jq -r '.existing' 2>/dev/null)" = "true" ] && _ok "second run reports existing:true" || _ko "second run: rc=$RC existing=$(_json | jq -r '.existing' 2>/dev/null)"
[ "$(cat "$dir/notes.md" 2>/dev/null || true)" = "$before" ] && _ok "second run leaves notes.md as it was" || _ko "second run rewrote notes.md"
[ "$(find "$C/tickets" -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 1 ] && _ok "one folder for the ticket" || _ko "more than one folder"

echo "=== two folders match the ticket ==="
C="$WS/c2"
mkdir -p "$C/tickets/WIL-4--old-title" "$C/tickets/WIL-4--new-title"
printf 'appraisal notes\n' >"$C/tickets/WIL-4--new-title/notes.md"
printf 'older notes\n' >"$C/tickets/WIL-4--old-title/notes.md"
_setup "$C" WIL-4 "New title"
[ "$RC" -ne 0 ] && _ok "exits non-zero" || _ko "exit 0 with two matching folders: $OUT"
grep -q 'Multiple ticket dirs' <<<"$OUT" && _ok "names the folders" || _ko "no message: $OUT"
[ "$(cat "$C/tickets/WIL-4--new-title/notes.md")" = "appraisal notes" ] &&
  [ "$(cat "$C/tickets/WIL-4--old-title/notes.md")" = "older notes" ] &&
  [ ! -e "$C/tickets/WIL-4--new-title/context.md" ] && _ok "no notes.md or context.md written" || _ko "a workspace file was written"

echo "=== an ordinary title is as before ==="
C="$WS/c3"
_setup "$C" WIL-42 "Fix the Login page!"
[ "$RC" -eq 0 ] && [ -f "$C/tickets/WIL-42--fix-the-login-page/notes.md" ] &&
  [ "$(_json | jq -r '.existing')" = "false" ] && _ok "new workspace, same folder name" || _ko "ordinary title: rc=$RC $OUT"
_setup "$C" WIL-4 "Other"
[ "$RC" -eq 0 ] && [ "$(_json | jq -r '.existing')" = "false" ] && _ok "WIL-4 is not WIL-42" || _ko "WIL-4 read WIL-42's folder: $OUT"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
