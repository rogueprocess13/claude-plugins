#!/usr/bin/env bash
# playwright-setup.sh — the pipeline's own Playwright MCP server: where its
# pinned definition lives, how to install the browser that pin launches, and a
# real launch probe (follow-up to GitHub #913).
#
# The verify agent's tools are `mcp__playwright__*`, so they exist only when a
# server keyed exactly `playwright` is loaded. Two facts make an operator's own
# server an unreliable source for headless workers:
#   - fleetd workers run with `--setting-sources project,local`, so a
#     user-scope server (~/.claude.json) is not loaded at all;
#   - "Connected" in `claude mcp list` proves only the MCP handshake. A server
#     with no `--browser` launches the Chrome channel (/opt/google/chrome,
#     often absent), and an unpinned `@playwright/mcp@latest` drifts past the
#     browser build in ~/.cache/ms-playwright. Both fail every browser call.
# So the pipeline ships one pinned definition, `mcp/playwright.json` (the only
# place the version is written), and fleetd passes it to workers with
# `--mcp-config` (fleet-controller FLEET_WORKER_PLAYWRIGHT_MCP).
#
# CLI:
#   playwright-setup.sh config        path of the shipped definition (exit 1 none)
#   playwright-setup.sh server        its `playwright` server object, compact JSON
#   playwright-setup.sh package       its `@playwright/mcp@X.Y.Z` argument
#   playwright-setup.sh add-command   the `claude mcp add` line for interactive sessions
#   playwright-setup.sh install       install the browser the pin launches (idempotent)
#   playwright-setup.sh probe [--server JSON]
#       Start the server (default: the shipped one) over stdio, call
#       browser_navigate on a data: URL and print `OK` or `FAIL <reason>`.
#       Exit 0 OK, 1 FAIL, 3 not probeable (no python3, a remote server).
#   playwright-setup.sh check         install-free: probe the shipped server
#
# Sourceable: sets no shell options. Overrides: TICKET_PLAYWRIGHT_MCP_CONFIG
# (another definition file), PLAYWRIGHT_PROBE_TIMEOUT (seconds, default 120),
# PLAYWRIGHT_SETUP_INSTALL_TIMEOUT (default 600).

_PWS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# playwright_setup_config — the shipped definition: the override, this
# checkout's mcp/ dir, the plugin root the SessionStart sync recorded in
# lib/.plugin-root, else the installed plugin cache.
playwright_setup_config() {
  local f root
  if [ -n "${TICKET_PLAYWRIGHT_MCP_CONFIG:-}" ]; then
    [ -f "$TICKET_PLAYWRIGHT_MCP_CONFIG" ] && echo "$TICKET_PLAYWRIGHT_MCP_CONFIG" && return 0
    return 1
  fi
  f="$_PWS_DIR/../mcp/playwright.json"
  if [ -f "$f" ]; then
    (cd "$(dirname "$f")" && echo "$PWD/playwright.json")
    return 0
  fi
  if [ -f "$_PWS_DIR/.plugin-root" ]; then
    root=$(head -n 1 "$_PWS_DIR/.plugin-root" 2>/dev/null)
    [ -n "$root" ] && [ -f "$root/mcp/playwright.json" ] && echo "$root/mcp/playwright.json" && return 0
  fi
  if [ -f "$_PWS_DIR/plugin-cache.sh" ]; then
    # shellcheck source=/dev/null
    source "$_PWS_DIR/plugin-cache.sh"
    f=$(tap_cache_find ticket-auto-pipeline mcp/playwright.json 2>/dev/null)
    [ -n "$f" ] && echo "$f" && return 0
  fi
  return 1
}

# playwright_setup_server [config] — the `playwright` server object.
playwright_setup_server() {
  local f="${1:-}"
  [ -n "$f" ] || f=$(playwright_setup_config) || return 1
  jq -ce '.mcpServers.playwright | objects' "$f" 2>/dev/null
}

# playwright_setup_package [server_json] — the `@playwright/mcp@X` argument.
playwright_setup_package() {
  local s="${1:-}"
  [ -n "$s" ] || s=$(playwright_setup_server) || return 1
  jq -re '(.args // []) | map(strings) | map(select(test("^@playwright/mcp(@|$)"))) | first // empty' <<<"$s" 2>/dev/null
}

# playwright_setup_browser [server_json] — the browser it launches (`--browser`
# value; `chrome` when none is named, which is @playwright/mcp's default).
playwright_setup_browser() {
  local s="${1:-}" b
  [ -n "$s" ] || s=$(playwright_setup_server) || return 1
  b=$(jq -r '(.args // []) | map(strings) as $a
    | ([range(0; $a | length) | select($a[.] == "--browser") | $a[. + 1] // empty] | first)
      // ([$a[] | select(startswith("--browser=")) | ltrimstr("--browser=")] | first)
      // empty' <<<"$s" 2>/dev/null)
  echo "${b:-chrome}"
}

# playwright_setup_add_command — `claude mcp add -s user playwright -- <cmd>`
# built from the shipped definition, so no hint anywhere repeats the pin.
playwright_setup_add_command() {
  local s cmd
  s=$(playwright_setup_server) || return 1
  cmd=$(jq -r '[.command] + (.args // []) | map(strings | if test("^[A-Za-z0-9@/._=:+-]+$") then . else @sh end) | join(" ")' <<<"$s" 2>/dev/null) || return 1
  echo "claude mcp add -s user playwright -- $cmd"
}

playwright_setup_install() {
  local s pkg browser
  s=$(playwright_setup_server) || {
    echo "playwright-setup: no shipped mcp/playwright.json found" >&2
    return 1
  }
  pkg=$(playwright_setup_package "$s") || {
    echo "playwright-setup: the shipped server is not an npx @playwright/mcp server" >&2
    return 1
  }
  browser=$(playwright_setup_browser "$s")
  echo "playwright-setup: npx -y $pkg install-browser $browser"
  timeout -k 5 "${PLAYWRIGHT_SETUP_INSTALL_TIMEOUT:-600}" npx -y "$pkg" install-browser "$browser"
}

# The stdio probe. argv: timeout; stdin: the server object. Prints one line.
# Exit 0 OK, 1 FAIL, 3 not probeable.
_PWS_PROBE_PY='
import json, os, select, signal, subprocess, sys, tempfile, time, shutil
deadline = time.time() + float(sys.argv[1])
s = json.load(sys.stdin)
if not isinstance(s, dict) or s.get("url") or s.get("type", "stdio") not in ("stdio", None) or not s.get("command"):
    print("SKIP not a local stdio server"); sys.exit(3)
argv = [s["command"]] + [a for a in s.get("args", []) if isinstance(a, str)]
env = dict(os.environ)
env.update({k: str(v) for k, v in (s.get("env") or {}).items()})
work = tempfile.mkdtemp(prefix="pw-probe-")
try:
    p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                         text=True, cwd=work, env=env, start_new_session=True)
except OSError as e:
    print("FAIL cannot start %s: %s" % (argv[0], e)); shutil.rmtree(work, True); sys.exit(1)
def done(code, msg):
    print(msg)
    try: os.killpg(p.pid, signal.SIGKILL)
    except OSError: pass
    shutil.rmtree(work, True)
    sys.exit(code)
def send(m):
    try: p.stdin.write(json.dumps(m) + "\n"); p.stdin.flush()
    except (BrokenPipeError, OSError): done(1, "FAIL server exited before answering")
def recv(i):
    while time.time() < deadline:
        r, _, _ = select.select([p.stdout], [], [], 1)
        if not r: continue
        line = p.stdout.readline()
        if not line: done(1, "FAIL server exited before answering")
        try: m = json.loads(line)
        except ValueError: continue
        if isinstance(m, dict) and m.get("id") == i: return m
    done(1, "FAIL timed out after %ss" % sys.argv[1])
send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18",
      "capabilities": {}, "clientInfo": {"name": "playwright-setup-probe", "version": "1"}}})
m = recv(1)
if "error" in m: done(1, "FAIL initialize: %s" % json.dumps(m["error"])[:200])
send({"jsonrpc": "2.0", "method": "notifications/initialized"})
send({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "browser_navigate",
      "arguments": {"url": "data:text/html,<title>pwprobe</title>"}}})
m = recv(2)
res = m.get("result") or {}
text = " ".join(c.get("text", "") for c in res.get("content", []) if isinstance(c, dict))
if "error" in m: done(1, "FAIL browser_navigate: %s" % json.dumps(m["error"])[:200])
if res.get("isError") or "pwprobe" not in text:
    first = " ".join(l for l in text.splitlines() if l.strip() and not l.startswith("#"))
    done(1, "FAIL browser_navigate: %s" % (first or text)[:240])
done(0, "OK browser launched and navigated")
'

# playwright_setup_probe [server_json] — default: the shipped server.
playwright_setup_probe() {
  local s="${1:-}" t="${PLAYWRIGHT_PROBE_TIMEOUT:-120}" out rc
  [ -n "$s" ] || s=$(playwright_setup_server) || {
    echo "FAIL no shipped mcp/playwright.json found"
    return 1
  }
  if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP python3 not installed"
    return 3
  fi
  out=$(printf '%s' "$s" | timeout -k 5 "$((t + 15))" python3 -c "$_PWS_PROBE_PY" "$t" 2>/dev/null)
  rc=$?
  [ -n "$out" ] || out="FAIL probe did not finish (rc $rc)"
  # One line, no pipes: callers put it in pipe-delimited rows.
  out=$(printf '%s' "$out" | head -n 1 | tr '|' '/')
  echo "$out"
  case "$rc" in
  0 | 3) return "$rc" ;;
  *) return 1 ;;
  esac
}

playwright_setup_main() {
  local cmd="${1:-}"
  shift || true
  case "$cmd" in
  config) playwright_setup_config ;;
  server) playwright_setup_server ;;
  package) playwright_setup_package ;;
  add-command) playwright_setup_add_command ;;
  install) playwright_setup_install ;;
  probe)
    if [ "${1:-}" = --server ]; then
      [ -n "${2:-}" ] || {
        echo "usage: playwright-setup.sh probe [--server JSON]" >&2
        return 2
      }
      playwright_setup_probe "$2"
    else
      playwright_setup_probe
    fi
    ;;
  check) playwright_setup_probe ;;
  *)
    echo "usage: playwright-setup.sh config|server|package|add-command|install|probe [--server JSON]|check" >&2
    return 2
    ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  playwright_setup_main "$@"
  exit $?
fi
