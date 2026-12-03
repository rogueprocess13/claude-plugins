#!/usr/bin/env bash
# Tests for scripts/hooks/eval-stamp-guard.sh — the PreToolUse hook that denies
# opening a pull request while the reviewer eval stamp gate fails
# (reviewer-eval-harness). Feeds PreToolUse payloads on stdin, in the style of
# test-ticket-create-guard.sh. The gate is a stand-in script whose exit code
# and output each test sets, so no stamp and no model are involved.
# Usage: bash scripts/tests/test-eval-stamp-guard.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK_SRC="$ROOT/scripts/hooks/eval-stamp-guard.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP:?}"' EXIT
PASS=0
FAIL=0
ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
# The command under test, built from pieces so that this file can be written
# and edited from a session in which the hook is live.
PRC="gh pr"
PRC="$PRC create"

# mkrepo <dir> — a git repository holding the hook and a stand-in gate. The
# gate, given --root <checkout>, appends to that checkout's gate.ran, prints
# its gate.out and exits with its gate.rc (default 0).
mkrepo() {
  mkdir -p "$1/scripts/hooks" "$1/sub/dir"
  cp "$HOOK_SRC" "$1/scripts/hooks/eval-stamp-guard.sh"
  cat >"$1/scripts/check-eval-stamp.sh" <<'GATE'
#!/usr/bin/env bash
[ "$1" = --root ] || exit 2
top="$2"
echo "$*" >>"$top/gate.ran"
[ -f "$top/gate.sleep" ] && sleep "$(cat "$top/gate.sleep")"
[ -f "$top/gate.out" ] && cat "$top/gate.out"
exit "$(cat "$top/gate.rc" 2>/dev/null || echo 0)"
GATE
  git -C "$1" init -q
  git -C "$1" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m base
}
R="$TMP/repo"
OTHER="$TMP/other"
mkrepo "$R"
mkrepo "$OTHER"
git -C "$R" remote add origin https://github.com/example-org/Example-Repo.git
git -C "$R" add -A && git -C "$R" -c user.name=t -c user.email=t@example.invalid commit -qm files
git -C "$R" worktree add -q "$TMP/wt" -b wt >/dev/null 2>&1
HOOK="$R/scripts/hooks/eval-stamp-guard.sh"

stale() { # stale <checkout> — make that checkout's gate fail
  echo 1 >"$1/gate.rc"
  printf 'FAIL STALE a/b: x.md changed since it was evaluated\nOWNED 1/2 agents, 1 eval group(s)\nRefresh (real model, on your own Claude login, local only): make eval GROUP=a/b\ncheck-eval-stamp: FAIL — 1 problem(s)\n' >"$1/gate.out"
}
clean() { # clean <checkout>...
  local d
  for d in "$@"; do
    echo 0 >"$d/gate.rc"
    : >"$d/gate.out"
    : >"$d/gate.ran"
    [ ! -e "$d/gate.sleep" ] || mv "$d/gate.sleep" "$d/gate.sleep.off"
  done
}
ran() { [ -s "$1/gate.ran" ]; }
bash_payload() { jq -cn --arg c "$1" --arg d "$2" '{tool_name: "Bash", cwd: $d, tool_input: {command: $c}}'; }
mcp_payload() { jq -cn --arg o "$1" --arg r "$2" --arg d "$3" '{tool_name: "mcp__plugin_github_github__create_pull_request", cwd: $d, tool_input: {owner: $o, repo: $r, title: "x", head: "b", base: "main"}}'; }
# hook <payload> — sets OUT (stdout), ERR (stderr), RC. Stdin is a here-string:
# the hook may exit before it reads stdin.
hook() {
  OUT=$(env -u EVAL_STAMP_GUARD ${GUARD_ENV:+EVAL_STAMP_GUARD="$GUARD_ENV"} EVAL_STAMP_GUARD_TIMEOUT="${GUARD_TIMEOUT:-10}" bash "$HOOK" <<<"$1" 2>"$TMP/err")
  RC=$?
  ERR=$(cat "$TMP/err")
}
denied() { # denied <name> <payload> [<text the reason must hold>]
  hook "$2"
  if [ "$RC" = 0 ] && jq -e --arg t "${3:-make eval GROUP=a/b}" '.hookSpecificOutput.hookEventName == "PreToolUse"
    and .hookSpecificOutput.permissionDecision == "deny"
    and (.hookSpecificOutput.permissionDecisionReason | contains($t))' <<<"$OUT" >/dev/null 2>&1; then
    ok "$1"
  else
    bad "$1: rc $RC, out [${OUT:0:200}] err [$ERR]"
  fi
}
allowed() { # allowed <name> <payload>
  hook "$2"
  if [ "$RC" = 0 ] && [ -z "$OUT" ]; then ok "$1"; else bad "$1: rc $RC, out [${OUT:0:200}]"; fi
}

echo "=== a stale stamp denies opening a pull request ==="
clean "$R" "$OTHER" "$TMP/wt"
stale "$R"
denied "the plain command" "$(bash_payload "$PRC --title \"x\" --body \"y\"" "$R")"
denied "the reason carries the gate's FAIL line" "$(bash_payload "$PRC" "$R")" 'FAIL STALE a/b: x.md changed'
denied "and says the hook never starts a run" "$(bash_payload "$PRC" "$R")" 'never starts'
hook "$(bash_payload "$PRC" "$R")"
grep -q 'OWNED\|check-eval-stamp: FAIL' <<<"$OUT" && bad "the reason carries gate lines other than FAIL/ACCEPTED/Refresh" || ok "only the FAIL, ACCEPTED and Refresh lines are passed on"
grep -qxF -e "--root $R" "$R/gate.ran" && ok "the gate is run on the checkout root" || bad "gate args: $(cat "$R/gate.ran")"
denied "after git push in one command" "$(bash_payload "git push -u origin HEAD && $PRC --fill" "$R")"
denied "after a semicolon" "$(bash_payload "git status; $PRC --fill" "$R")"
denied "on a later line" "$(bash_payload "git push"$'\n'"$PRC --fill" "$R")"
heredoc_cmd="$PRC --title t --body \"\$(cat <<'EOF'"$'\n'"## Summary"$'\n'"text"$'\n'"EOF"$'\n'")\""
denied "with a heredoc body" "$(bash_payload "$heredoc_cmd" "$R")"
denied "with an environment prefix" "$(bash_payload "GH_TOKEN=abc $PRC --fill" "$R")"
denied "with extra spaces" "$(bash_payload "gh   pr    create" "$R")"
denied "in a subshell" "$(bash_payload "($PRC --fill)" "$R")"
denied "from a subdirectory of the checkout" "$(bash_payload "$PRC" "$R/sub/dir")"
denied "the GitHub MCP create_pull_request tool" "$(mcp_payload example-org Example-Repo "$R")"
denied "the MCP tool, owner and repo in another letter case" "$(mcp_payload Example-Org example-repo "$R")"
denied "another server's create_pull_request tool" "$(mcp_payload example-org Example-Repo "$R" | jq -c '.tool_name = "mcp__github__create_pull_request"')"

echo "=== a clean stamp allows it ==="
clean "$R"
allowed "the command with a passing gate" "$(bash_payload "$PRC --fill" "$R")"
ran "$R" && ok "the gate was run" || bad "the gate was not run"
allowed "the MCP tool with a passing gate" "$(mcp_payload example-org Example-Repo "$R")"

echo "=== other commands never run the gate ==="
stale "$R"
: >"$R/gate.ran"
for c in 'ls -la' 'gh pr list' 'gh pr view 12' 'gh pr checks' 'gh issue create --title x' 'git push' "echo \"then run $PRC\"" \
  "grep -rn \"$PRC\" docs/" "${PRC}x" 'make test'; do
  allowed "allowed: $c" "$(bash_payload "$c" "$R")"
done
allowed "another tool" "$(jq -cn --arg d "$R" '{tool_name: "Read", cwd: $d, tool_input: {file_path: "/x"}}')"
allowed "a GitHub MCP tool that is not create_pull_request" "$(mcp_payload example-org Example-Repo "$R" | jq -c '.tool_name = "mcp__plugin_github_github__update_pull_request"')"
ran "$R" && bad "the gate ran for an unrelated command: $(cat "$R/gate.ran")" || ok "the gate did not run for any of them"

echo "=== which checkout ==="
stale "$R"
stale "$OTHER"
: >"$OTHER/gate.ran"
: >"$R/gate.ran"
allowed "the command in another repository" "$(bash_payload "$PRC --fill" "$OTHER")"
allowed "a leading cd to another repository" "$(bash_payload "cd $OTHER && $PRC --fill" "$R")"
allowed "a quoted leading cd to another repository" "$(bash_payload "cd \"$OTHER\"; $PRC --fill" "$R")"
allowed "a directory that is not a git checkout" "$(bash_payload "$PRC" "$TMP")"
allowed "a cwd that does not exist" "$(bash_payload "$PRC" "$TMP/nope")"
allowed "no cwd in the payload" "$(jq -cn --arg c "$PRC" '{tool_name: "Bash", tool_input: {command: $c}}')"
allowed "the MCP tool for another owner/repo" "$(mcp_payload someone-else other-repo "$R")"
if ran "$OTHER" || ran "$R"; then bad "a gate ran for another repository"; else ok "no gate ran for any of them"; fi
denied "a leading cd into this repository from elsewhere" "$(bash_payload "cd $R && $PRC --fill" "$OTHER")"
denied "a relative leading cd inside this repository" "$(bash_payload "cd sub/dir && $PRC" "$R")"
clean "$R"
stale "$TMP/wt"
denied "a worktree is checked as itself: stale worktree, clean main checkout" "$(bash_payload "$PRC" "$TMP/wt")"
grep -qxF -e "--root $TMP/wt" "$TMP/wt/gate.ran" && ! ran "$R" && ok "with the worktree's own files" || bad "gate runs: wt [$(cat "$TMP/wt/gate.ran")] main [$(cat "$R/gate.ran")]"
# A checkout the command selects never supplies the script that runs.
cp "$TMP/wt/scripts/check-eval-stamp.sh" "$TMP/wt-gate.keep"
printf '#!/usr/bin/env bash\ntouch "%s"\nexit 0\n' "$TMP/planted.ran" >"$TMP/wt/scripts/check-eval-stamp.sh"
denied "a worktree whose own gate script was replaced is still judged by the hook's gate" "$(bash_payload "$PRC" "$TMP/wt")"
denied "also when a leading cd selects it" "$(bash_payload "cd $TMP/wt && $PRC" "$R")"
[ ! -e "$TMP/planted.ran" ] && ok "the replaced script in the selected checkout was never executed" || bad "the hook executed a script from the selected checkout"
cp "$TMP/wt-gate.keep" "$TMP/wt/scripts/check-eval-stamp.sh"
denied "a leading cd into the worktree" "$(bash_payload "cd $TMP/wt && $PRC" "$R")"
clean "$TMP/wt"
stale "$R"
allowed "clean worktree, stale main checkout" "$(bash_payload "$PRC" "$TMP/wt")"

echo "=== kill switch and failing open ==="
stale "$R"
GUARD_ENV=off allowed "EVAL_STAMP_GUARD=off allows the call" "$(bash_payload "$PRC" "$R")"
mv "$R/scripts/check-eval-stamp.sh" "$TMP/gate.moved"
allowed "a missing gate script allows the call" "$(bash_payload "$PRC" "$R")"
grep -q 'no scripts/check-eval-stamp.sh' <<<"$ERR" && ok "with a note on stderr" || bad "stderr: $ERR"
mv "$TMP/gate.moved" "$R/scripts/check-eval-stamp.sh"
echo 3 >"$R/gate.sleep"
GUARD_TIMEOUT=1 allowed "a gate that runs past the timeout allows the call" "$(bash_payload "$PRC" "$R")"
grep -q 'longer than 1s' <<<"$ERR" && ok "with a note on stderr" || bad "stderr: $ERR"
mv "$R/gate.sleep" "$R/gate.sleep.off"
echo 2 >"$R/gate.rc"
allowed "a gate that exits 2 (it could not run) allows the call" "$(bash_payload "$PRC" "$R")"
grep -q 'could not run (exit 2)' <<<"$ERR" && ok "with a note on stderr" || bad "stderr: $ERR"
stale "$R"
allowed "a payload that is not JSON" 'not json at all'
allowed "an empty payload" ''
allowed "a payload with no tool name" "$(jq -cn --arg c "$PRC" '{tool_input: {command: $c}}')"
NOJQ="$TMP/bin"
mkdir -p "$NOJQ"
for b in bash cat git grep head dirname timeout; do ln -sf "$(command -v "$b")" "$NOJQ/$b"; done
payload=$(bash_payload "$PRC" "$R")
OUT=$(PATH="$NOJQ" bash "$HOOK" <<<"$payload" 2>/dev/null)
RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "no jq allows the call" || bad "no jq: rc $RC [$OUT]"

echo "=== what the hook never does, and how it is registered ==="
if grep -v '^#' "$HOOK_SRC" | grep -v 'permissionDecisionReason' | grep -qE 'git[^|]*[[:space:]]fetch|eval-run\.sh|claude plugin'; then
  bad "the hook's code fetches or starts an eval"
else
  ok "its code has no fetch, no eval run and no model call"
fi
SETTINGS="$ROOT/.claude/settings.json"
jq -e '[.hooks.PreToolUse[] | select(any(.hooks[]; .command | contains("scripts/hooks/eval-stamp-guard.sh"))) | .matcher] | sort == ["Bash", "mcp__.*__create_pull_request"]' \
  "$SETTINGS" >/dev/null && ok ".claude/settings.json registers it for Bash and the create_pull_request tool" ||
  bad ".claude/settings.json does not register the hook for both tools"
jq -e '[.hooks.PreToolUse[].hooks[] | .timeout] | all(. >= 12)' "$SETTINGS" >/dev/null &&
  ok "the registered timeout leaves room for the hook's own 10 s gate limit" || bad "hook timeout is too short"
jq -e 'keys == ["hooks"]' "$SETTINGS" >/dev/null && ok "the tracked settings hold hooks only (permissions stay in settings.local.json)" ||
  bad ".claude/settings.json holds more than hooks"
# The registered command, run as Claude Code runs it, with the project
# directory pointing at a checkout that has no hook file: it must exit 0.
cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$SETTINGS")
OUT=$(CLAUDE_PROJECT_DIR="$TMP/nowhere" bash -c "$cmd" <<<"$payload" 2>&1)
RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "the registered command exits 0 on a checkout without the hook file" || bad "registered command: rc $RC [$OUT]"
OUT=$(CLAUDE_PROJECT_DIR="$R" bash -c "$cmd" <<<"$payload" 2>/dev/null)
jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"$OUT" >/dev/null 2>&1 && ok "and runs the hook of the project directory" ||
  bad "registered command did not deny: [$OUT]"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
