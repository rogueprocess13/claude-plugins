#!/usr/bin/env bash
# test-playwright-setup.sh — the pipeline's pinned Playwright MCP server
# (follow-up to GitHub #913): lib/playwright-setup.sh (definition lookup,
# install command, the stdio launch probe), the static warnings and fleetd
# sources in lib/verify-preflight.sh, and the opt-in PLAYWRIGHT_LAUNCH rows of
# lib/readiness-env-check.sh. The probe runs against a stub MCP server (python
# over stdio), never a real browser, npx or network.
# Usage: bash test-playwright-setup.sh
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SETUP="$LIB_DIR/playwright-setup.sh"
PREFLIGHT="$LIB_DIR/verify-preflight.sh"
READINESS="$LIB_DIR/readiness-env-check.sh"
SHIPPED="$(cd "$LIB_DIR/../mcp" && pwd)/playwright.json"

PASS=0
FAIL=0
exec </dev/null
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
unset FLEET_PLAYWRIGHT_MCP_CONFIG FLEET_WORKER_SETTING_SOURCES TICKET_PLAYWRIGHT_MCP_CONFIG

_run() {
  local name="$1"
  shift
  if "$@" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# A stub MCP server: answers initialize, then browser_navigate per STUB_MODE
# (ok | error | exit | silent).
cat >"$T/stub.py" <<'PY'
import json, os, sys
mode = os.environ.get("STUB_MODE", "ok")
for line in sys.stdin:
    m = json.loads(line)
    if m.get("method") == "initialize":
        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": "2025-06-18",
              "capabilities": {"tools": {}}, "serverInfo": {"name": "stub", "version": "0"}}}), flush=True)
    elif m.get("method") == "tools/call":
        if mode == "exit":
            sys.exit(1)
        if mode == "silent":
            continue
        if mode == "error":
            r = {"content": [{"type": "text", "text": "### Error\nError: Browser \"chromium\" is not installed"}], "isError": True}
        else:
            r = {"content": [{"type": "text", "text": "### Page\n- Page Title: pwprobe"}]}
        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}), flush=True)
PY
_stub() { # mode — a server object running the stub
  printf '{"command":"python3","args":["%s"],"env":{"STUB_MODE":"%s"}}' "$T/stub.py" "$1"
}

# ── playwright-setup.sh ─────────────────────────────────────────────────────
test_shipped_definition_is_the_one_pin() {
  [ "$(bash "$SETUP" config)" = "$SHIPPED" ] || return 1
  [[ "$(bash "$SETUP" package)" =~ ^@playwright/mcp@[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  local add
  add=$(bash "$SETUP" add-command)
  [[ "$add" == "claude mcp add -s user playwright -- npx -y $(bash "$SETUP" package) --headless --isolated --browser chromium" ]]
}
_run "shipped mcp/playwright.json is found and pinned; add-command is built from it" \
  test_shipped_definition_is_the_one_pin

test_plugin_root_fallback() {
  # Installed layout: lib synced to ~/.claude/skills/lib, no ../mcp beside it.
  local lib="$T/synced/lib" root="$T/plugin"
  mkdir -p "$lib" "$root/mcp" "$root/.claude-plugin" "$T/home-dev"
  cp "$SETUP" "$(dirname "$SETUP")/plugin-root.sh" "$lib/"
  echo '{"mcpServers":{"playwright":{"command":"npx","args":["-y","@playwright/mcp@9.9.9"]}}}' >"$root/mcp/playwright.json"
  echo '{"name": "ticket-auto-pipeline"}' >"$root/.claude-plugin/plugin.json"
  echo "$root" >"$lib/.plugin-root"
  [ "$(HOME="$T/home-dev" bash "$lib/playwright-setup.sh" config)" = "$root/mcp/playwright.json" ] &&
    [ "$(HOME="$T/home-dev" bash "$lib/playwright-setup.sh" package)" = "@playwright/mcp@9.9.9" ]
}
_run "installed layout resolves a development root through lib/.plugin-root" test_plugin_root_fallback

test_recorded_install_fallback() {
  # Installed layout, .plugin-root naming an older cached version: the install
  # record decides (plugin_root), never the stale root.
  local h="$T/home-rec" lib cache v
  lib="$h/.claude/skills/lib"
  cache="$h/.claude/plugins/cache/mkt/ticket-auto-pipeline"
  mkdir -p "$lib"
  cp "$SETUP" "$(dirname "$SETUP")/plugin-root.sh" "$lib/"
  for v in 1.0.0 2.0.0; do
    mkdir -p "$cache/$v/mcp" "$cache/$v/.claude-plugin"
    echo '{"name": "ticket-auto-pipeline"}' >"$cache/$v/.claude-plugin/plugin.json"
    echo "{\"mcpServers\":{\"playwright\":{\"command\":\"npx\",\"args\":[\"-y\",\"@playwright/mcp@$v\"]}}}" >"$cache/$v/mcp/playwright.json"
  done
  printf '{"version": 2, "plugins": {"ticket-auto-pipeline@mkt": [{"installPath": "%s", "version": "2.0.0"}]}}\n' \
    "$cache/2.0.0" >"$h/.claude/plugins/installed_plugins.json"
  echo "$cache/1.0.0" >"$lib/.plugin-root"
  [ "$(HOME="$h" bash "$lib/playwright-setup.sh" config)" = "$cache/2.0.0/mcp/playwright.json" ] || return 1
  # No record at all: nothing resolves, and no cached folder is picked.
  rm -f "$h/.claude/plugins/installed_plugins.json"
  ! HOME="$h" bash "$lib/playwright-setup.sh" config >/dev/null 2>&1
}
_run "installed layout follows the install record, not a stale lib/.plugin-root" test_recorded_install_fallback

test_install_uses_the_pin() {
  mkdir -p "$T/bin"
  printf '#!/usr/bin/env bash\necho "$*" >"%s/npx.args"\n' "$T" >"$T/bin/npx"
  chmod +x "$T/bin/npx"
  PATH="$T/bin:$PATH" bash "$SETUP" install >/dev/null || return 1
  [ "$(cat "$T/npx.args")" = "-y $(bash "$SETUP" package) install-browser chromium" ]
}
_run "install runs npx <pinned package> install-browser chromium" test_install_uses_the_pin

test_probe_ok() {
  local out
  out=$(bash "$SETUP" probe --server "$(_stub ok)") && [[ "$out" == OK* ]]
}
_run "probe: a server whose browser navigates is OK (exit 0)" test_probe_ok

test_probe_tool_error_fails() {
  local out rc=0
  out=$(bash "$SETUP" probe --server "$(_stub error)") || rc=$?
  [ "$rc" -eq 1 ] && [[ "$out" == "FAIL browser_navigate: Error: Browser \"chromium\" is not installed"* ]]
}
_run "probe: a connected server whose browser call errors is FAIL with the reason" \
  test_probe_tool_error_fails

test_probe_exit_and_timeout_fail() {
  local out rc=0
  out=$(bash "$SETUP" probe --server "$(_stub exit)") || rc=$?
  [ "$rc" -eq 1 ] && [[ "$out" == *"exited before answering"* ]] || return 1
  rc=0
  out=$(PLAYWRIGHT_PROBE_TIMEOUT=2 bash "$SETUP" probe --server "$(_stub silent)") || rc=$?
  [ "$rc" -eq 1 ] && [[ "$out" == *"timed out"* ]]
}
_run "probe: a server that dies or never answers is FAIL, bounded by the timeout" \
  test_probe_exit_and_timeout_fail

test_probe_remote_is_not_probed() {
  local rc=0
  bash "$SETUP" probe --server '{"type":"http","url":"http://x"}' >/dev/null || rc=$?
  [ "$rc" -eq 3 ]
}
_run "probe: a remote server is not probeable (exit 3)" test_probe_remote_is_not_probed

# ── verify-preflight.sh ─────────────────────────────────────────────────────
_pf() { # home proj server_json [VAR=value...] — run preflight with a user-scope server
  local home="$1" proj="$2" s="$3"
  shift 3
  mkdir -p "$home/.claude" "$proj"
  printf '{"mcpServers":{"playwright":%s}}' "$s" >"$home/.claude.json"
  env HOME="$home" "$@" bash "$PREFLIGHT" "" "$proj"
}

test_preflight_warns_no_browser_without_chrome() {
  local out
  out=$(_pf "$T/h1" "$T/p1" '{"command":"npx","args":["-y","@playwright/mcp@1.2.3"]}' VERIFY_PREFLIGHT_CHROME_PATHS="$T/none")
  [[ "$out" == *"|META|preflight|done|"* ]] && [[ "$out" == *"WARN: the server has no --browser"* ]] &&
    [[ "$out" != *"not pinned"* ]]
}
_run "preflight: no --browser and no Chrome is a done line with a WARN" \
  test_preflight_warns_no_browser_without_chrome

test_preflight_no_warn_with_chrome_or_browser() {
  local out
  touch "$T/chrome"
  out=$(_pf "$T/h2" "$T/p2" '{"command":"npx","args":["-y","@playwright/mcp@1.2.3"]}' VERIFY_PREFLIGHT_CHROME_PATHS="$T/chrome")
  [[ "$out" != *WARN* ]] || return 1
  out=$(_pf "$T/h3" "$T/p3" '{"command":"npx","args":["-y","@playwright/mcp@1.2.3","--browser","chromium"]}' VERIFY_PREFLIGHT_CHROME_PATHS="$T/none")
  [[ "$out" != *WARN* ]]
}
_run "preflight: Chrome present, or --browser named, is not warned" test_preflight_no_warn_with_chrome_or_browser

test_preflight_warns_unpinned() {
  local out
  out=$(_pf "$T/h4" "$T/p4" '{"command":"npx","args":["-y","@playwright/mcp@latest","--browser","chromium"]}')
  [[ "$out" == *"|META|preflight|done|"* ]] && [[ "$out" == *"WARN: @playwright/mcp@latest is not pinned"* ]] || return 1
  out=$(_pf "$T/h5" "$T/p5" '{"command":"npx","args":["-y","@playwright/mcp","--browser","chromium"]}')
  [[ "$out" == *"@playwright/mcp is not pinned"* ]]
}
_run "preflight: @latest or a bare package is warned as unpinned" test_preflight_warns_unpinned

test_preflight_isolated_worker_user_scope_fails() {
  local out
  out=$(_pf "$T/h6" "$T/p6" '{"command":"npx","args":["--browser","chromium"]}' FLEET_WORKER_SETTING_SOURCES=project,local)
  [[ "$out" == *"|META|preflight|fail|VERIFY_PREFLIGHT_FAILED — the only MCP server named 'playwright' is at user scope"* ]] || return 1
  out=$(_pf "$T/h7" "$T/p7" '{"command":"npx","args":["--browser","chromium"]}' FLEET_WORKER_SETTING_SOURCES=user,project,local)
  [[ "$out" == *"|META|preflight|done|"* ]]
}
_run "preflight: a user-scope server under --setting-sources project,local is a fail" \
  test_preflight_isolated_worker_user_scope_fails

test_preflight_fleetd_config_is_the_source() {
  local out
  out=$(_pf "$T/h8" "$T/p8" '{"command":"npx"}' FLEET_WORKER_SETTING_SOURCES=project,local FLEET_PLAYWRIGHT_MCP_CONFIG="$SHIPPED")
  [[ "$out" == *"|META|preflight|done|playwright MCP server configured in $SHIPPED (fleetd --mcp-config)"* ]] &&
    [[ "$out" != *WARN* ]]
}
_run "preflight: fleetd's --mcp-config file is the source, and the shipped pin has no WARN" \
  test_preflight_fleetd_config_is_the_source

test_preflight_fail_hint_is_pinned() {
  local home="$T/h9" proj="$T/p9" out
  mkdir -p "$home/.claude" "$proj"
  out=$(HOME="$home" bash "$PREFLIGHT" "" "$proj")
  [[ "$out" == *"|fail|VERIFY_PREFLIGHT_FAILED"* ]] && [[ "$out" == *"$(bash "$SETUP" add-command)"* ]] &&
    [[ "$out" != *"@latest"* ]]
}
_run "preflight: the no-server fail names the pinned add command, never @latest" \
  test_preflight_fail_hint_is_pinned

# ── readiness-env-check.sh PLAYWRIGHT_LAUNCH rows ───────────────────────────
_ready() { # proj [VAR=value...]
  local proj="$1"
  shift
  mkdir -p "$T/rh/.claude" "$proj"
  echo 'LOCAL_URL = http://localhost:3000' >"$proj/CLAUDE.md"
  env -u REPOS_ROOT HOME="$T/rh" GITNEXUS_REGISTRY="$T/rh/none.json" READINESS_NPX_CACHE="$T/rh/npx" "$@" \
    bash "$READINESS" "$proj" | grep '^PLAYWRIGHT_LAUNCH' || true
}

test_launch_rows_off_by_default() {
  [ -z "$(_ready "$T/r1")" ]
}
_run "readiness: no launch rows unless READINESS_PLAYWRIGHT_LAUNCH=true" test_launch_rows_off_by_default

test_launch_project_server_ok_one_row() {
  local rows
  mkdir -p "$T/r2"
  printf '{"mcpServers":{"playwright":%s}}' "$(_stub ok)" >"$T/r2/.mcp.json"
  rows=$(_ready "$T/r2" READINESS_PLAYWRIGHT_LAUNCH=true)
  [ "$(wc -l <<<"$rows")" -eq 1 ] && [[ "$rows" == "PLAYWRIGHT_LAUNCH|ok|launched|$T/r2/.mcp.json|"* ]]
}
_run "readiness: a project server is probed once (it is also what fleetd workers load)" \
  test_launch_project_server_ok_one_row

test_launch_fleetd_pinned_failure_warns() {
  local rows
  printf '{"mcpServers":{"playwright":%s}}' "$(_stub error)" >"$T/pinned.json"
  rows=$(_ready "$T/r3" READINESS_PLAYWRIGHT_LAUNCH=true TICKET_PLAYWRIGHT_MCP_CONFIG="$T/pinned.json")
  [ "$(wc -l <<<"$rows")" -eq 1 ] &&
    [[ "$rows" == "PLAYWRIGHT_LAUNCH_FLEETD|warn|launch failed|$T/pinned.json|"*"Fix: run bash "*"playwright-setup.sh install" ]]
}
_run "readiness: no session server, and fleetd's pinned server failing to launch is a warn" \
  test_launch_fleetd_pinned_failure_warns

echo ""
echo "=== Results: $((PASS + FAIL)) tests, $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
