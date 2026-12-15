#!/usr/bin/env bash
# test-fleetd-http.sh — fleetd-http.sh, the one way a script talks to
# fleetd's HTTP API (two-user-split P8).
#
# Covers: the target from FLEETD_LISTEN / FLEETD_BIND / FLEETD_PORT (unset is
# TCP on 127.0.0.1:21001, as before); refused values, with the socket path
# length limit; the curl line (a stub curl records it: --unix-socket only
# with the socket form, the token and the body never on the command line);
# a real fleetd listener on a Unix socket and on TCP (GET, HEAD, POST with
# the token, HTTP errors, no token file, fleetd down); never TCP in place of
# a socket; the FLEETD_LISTEN row of fleet-env-check.sh.
#
# Run: bash fleet-controller/lib/tests/test-fleetd-http.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"

PASS=0
FAIL=0
pass() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "FAIL: $1: $2"
  FAIL=$((FAIL + 1))
}
expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}
contains() {
  case "$3" in *"$2"*) pass "$1" ;; *) fail "$1" "no '$2' in '$3'" ;; esac
}
lacks() {
  case "$3" in *"$2"*) fail "$1" "'$2' is in '$3'" ;; *) pass "$1" ;; esac
}

# A Unix socket path holds 107 bytes: keep the scratch folder short.
TMP=$(mktemp -d /tmp/flh.XXXXXX)
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
unset FLEETD_LISTEN FLEETD_BIND FLEETD_PORT FLEETD_HTTP_TIMEOUT FLEETD_WORKSPACE
unset FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR FLEET_INSTANCE_ID

# shellcheck source=/dev/null
source "$LIB_DIR/fleetd-http.sh"

# ── The target ───────────────────────────────────────────────────────────────
expect "unset: TCP on the defaults" "tcp	127.0.0.1	21001" "$(fleetd_http_target)"
expect "tcp: TCP on the defaults" "tcp	127.0.0.1	21001" "$(FLEETD_LISTEN=tcp fleetd_http_target)"
expect "FLEETD_BIND and FLEETD_PORT" "tcp	10.0.0.5	24005" "$(FLEETD_BIND=10.0.0.5 FLEETD_PORT=24005 fleetd_http_target)"
expect "a bind to every address is reached on loopback" "tcp	127.0.0.1	21001" "$(FLEETD_BIND=0.0.0.0 fleetd_http_target)"
expect "an IPv6 address gets brackets" "tcp	[::1]	21001" "$(FLEETD_BIND=::1 fleetd_http_target)"
expect "unix path" "unix	/run/c/fleetd.sock" "$(FLEETD_LISTEN=unix:/run/c/fleetd.sock fleetd_http_target)"
expect "surrounding blanks are trimmed, as fleetd does" "unix	/run/c/f.sock" "$(FLEETD_LISTEN=' unix:/run/c/f.sock ' fleetd_http_target)"

refused() { # <label> <value>
  local out rc=0
  out=$(FLEETD_LISTEN="$2" fleetd_http_target 2>/dev/null) || rc=$?
  expect "refused: $1" "100:" "$rc:$out"
}
refused "unknown word" "udp:1"
refused "a bare path" "/run/fleetd.sock"
refused "host:port" "127.0.0.1:21001"
refused "relative path" "unix:fleetd.sock"
refused "abstract name" "unix:@fleetd"
refused "dot-dot" "unix:/a/../b.sock"
refused "doubled slash" "unix:/a//b.sock"
refused "trailing slash" "unix:/a/b/"
long107="/$(printf 'a%.0s' $(seq 1 106))"
long108="/$(printf 'a%.0s' $(seq 1 107))"
expect "107 bytes is the longest path" "unix	$long107" "$(FLEETD_LISTEN="unix:$long107" fleetd_http_target)"
refused "108 bytes" "unix:$long108"
# Bytes, not characters: 54 two-byte characters are 109 bytes with the "/".
refused "length is counted in bytes" "unix:/$(printf 'é%.0s' $(seq 1 54))"
contains "the refusal names the limit" "107 bytes" "$(FLEETD_LISTEN="unix:$long108" fleetd_http_target 2>&1 || true)"
out=$(FLEETD_PORT=abc fleetd_http_target 2>/dev/null) && rc=0 || rc=$?
expect "a port that is not a number is refused" "100:" "$rc:$out"

# ── Two-user deployment: never TCP ───────────────────────────────────────────
# The deployment file's path is fixed; the test redefines the function that
# names it. Present (whatever it holds): TCP is refused with its own code,
# also when FLEETD_LISTEN is simply not set, and nothing is sent.
REAL_DEPLOYMENT_FILE=$(_fleetd_http_deployment_file)
expect "the deployment file path is the fixed one" "/etc/fleet-controller/deployment.json" "$REAL_DEPLOYMENT_FILE"
HOST_IS_TWO_USER=0
if [ -e "$REAL_DEPLOYMENT_FILE" ] || [ -L "$REAL_DEPLOYMENT_FILE" ]; then
  HOST_IS_TWO_USER=1
  echo "NOTE: this host has a deployment file; the cases that run the helper as a script on TCP are skipped"
fi
_fleetd_http_deployment_file() { printf '%s\n' "$TMP/deployment.json"; }
expect "no deployment file: TCP as before" "tcp	127.0.0.1	21001" "$(fleetd_http_target)"
printf '{}\n' >"$TMP/deployment.json"
out=$(fleetd_http_target 2>/dev/null) && rc=0 || rc=$?
expect "two-user, FLEETD_LISTEN unset: refused with rc 103" "103:" "$rc:$out"
out=$(FLEETD_LISTEN=tcp fleetd_http_target 2>/dev/null) && rc=0 || rc=$?
expect "two-user, FLEETD_LISTEN=tcp: refused with rc 103" "103:" "$rc:$out"
contains "two-user: the message says what to set" "Set FLEETD_LISTEN=unix:" "$(fleetd_http_target 2>&1 || true)"
expect "two-user: the socket form is used" "unix	/run/c/f.sock" "$(FLEETD_LISTEN=unix:/run/c/f.sock fleetd_http_target)"
mkdir -p "$TMP/tu-bin" "$TMP/tu-state"
printf '#!/usr/bin/env bash\necho called >>"%s"\nprintf "{}\\n200"\n' "$TMP/tu-curl.record" >"$TMP/tu-bin/curl"
chmod +x "$TMP/tu-bin/curl"
printf 'tok_SECRET\n' >"$TMP/tu-state/fleetd-default-http.token"
rc=0
out=$(PATH="$TMP/tu-bin:$PATH" FLEET_STATE_DIR="$TMP/tu-state" fleetd_http POST /stop '{"epic_id":"E-1"}' 2>/dev/null) || rc=$?
expect "two-user, unset: a POST is rc 103" "103:" "$rc:$out"
[ ! -e "$TMP/tu-curl.record" ] && pass "two-user, unset: nothing is sent, the token stays here" || fail "two-user, unset: nothing is sent" "curl ran"
rm -f "$TMP/deployment.json"
ln -s /nonexistent "$TMP/deployment.json"
out=$(fleetd_http_target 2>/dev/null) && rc=0 || rc=$?
expect "a dangling link at the deployment file counts as present" "103:" "$rc:$out"
rm -f "$TMP/deployment.json"
# From here on: no deployment file, whatever this host has.
_fleetd_http_deployment_file() { printf '%s\n' "$TMP/no-deployment.json"; }

# ── Usage ────────────────────────────────────────────────────────────────────
rc=0
fleetd_http DELETE /health >/dev/null 2>&1 || rc=$?
expect "only GET, HEAD and POST" "100" "$rc"
rc=0
fleetd_http GET health >/dev/null 2>&1 || rc=$?
expect "the path starts with a slash" "100" "$rc"
rc=0
fleetd_http GET "/a b" >/dev/null 2>&1 || rc=$?
expect "no space in the path" "100" "$rc"
rc=0
FLEETD_LISTEN=bogus fleetd_http GET /health >/dev/null 2>&1 || rc=$?
expect "a bad FLEETD_LISTEN is rc 100" "100" "$rc"

# ── The curl line (a stub records it) ────────────────────────────────────────
mkdir -p "$TMP/bin" "$TMP/state"
cat >"$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
{
  printf 'ARGV'
  printf ' [%s]' "$@"
  printf '\n'
  case " $* " in *" -K - "*) printf 'STDIN %s\n' "$(cat)" ;; esac
  case " $* " in *"@/dev/fd/3"*) printf 'FD3 %s\n' "$(cat <&3)" ;; esac
} >>"$CURL_RECORD"
printf '{"ok": true}\n200'
STUB
chmod +x "$TMP/bin/curl"
export CURL_RECORD="$TMP/curl.record"
printf 'tok_EN-123\n' >"$TMP/state/fleetd-default-http.token"
touch "$TMP/a.sock"
stub() { PATH="$TMP/bin:$PATH" FLEET_STATE_DIR="$TMP/state" "$@"; }

: >"$CURL_RECORD"
out=$(stub fleetd_http GET /health)
expect "stub: the body is printed" '{"ok": true}' "$out"
rec=$(cat "$CURL_RECORD")
contains "unset: the TCP address of before" "[http://127.0.0.1:21001/health]" "$rec"
lacks "unset: no --unix-socket" "unix-socket" "$rec"
contains "no curlrc is read" "ARGV [-q]" "$rec"
contains "no proxy" "[--noproxy] [*]" "$rec"
contains "no URL globbing" "[-g]" "$rec"

# A socket is needed for the socket form; make one that nobody listens on.
python3 - "$TMP/s.sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.close()
PY
: >"$CURL_RECORD"
stub env FLEETD_LISTEN="unix:$TMP/s.sock" FLEETD_PORT=24005 bash "$LIB_DIR/fleetd-http.sh" GET /workers/T-1 >/dev/null
rec=$(cat "$CURL_RECORD")
contains "socket: --unix-socket and the path" "[--unix-socket] [$TMP/s.sock]" "$rec"
contains "socket: a fixed host name in the URL" "[http://fleetd/workers/T-1]" "$rec"
lacks "socket: the TCP port is not used" "24005" "$rec"

: >"$CURL_RECORD"
stub env FLEETD_LISTEN="unix:$TMP/s.sock" bash "$LIB_DIR/fleetd-http.sh" POST /dispatch '{"epic_id":"E-77"}' >/dev/null
argv=$(grep '^ARGV' "$CURL_RECORD")
lacks "POST: the token is not on the command line" "tok_EN-123" "$argv"
lacks "POST: the body is not on the command line" "E-77" "$argv"
contains "POST: the token goes in on stdin" 'STDIN header = "X-Fleetd-Token: tok_EN-123"' "$(cat "$CURL_RECORD")"
contains "POST: the body goes in on a descriptor" 'FD3 {"epic_id":"E-77"}' "$(cat "$CURL_RECORD")"
contains "POST: JSON content type" "[Content-Type: application/json]" "$argv"

: >"$CURL_RECORD"
rc=0
stub env FLEET_STATE_DIR="$TMP/nowhere" bash "$LIB_DIR/fleetd-http.sh" POST /stop '{}' >/dev/null 2>&1 || rc=$?
expect "POST with no token file is rc 101" "101" "$rc"
expect "POST with no token file sends nothing" "" "$(cat "$CURL_RECORD")"
printf 'bad token"\nheader = "X: y\n' >"$TMP/state/fleetd-other-http.token"
rc=0
stub env FLEET_INSTANCE_ID=other bash "$LIB_DIR/fleetd-http.sh" POST /stop '{}' >/dev/null 2>&1 || rc=$?
expect "a token file that holds no token is rc 101" "101" "$rc"
ln -s "$TMP/state/fleetd-default-http.token" "$TMP/state/fleetd-link-http.token"
rc=0
stub env FLEET_INSTANCE_ID=link bash "$LIB_DIR/fleetd-http.sh" POST /stop '{}' >/dev/null 2>&1 || rc=$?
expect "a linked token file is not read" "101" "$rc"
mkdir -p "$TMP/control"
printf 'ctl_TOKEN\n' >"$TMP/control/fleetd-default-http.token"
: >"$CURL_RECORD"
stub env FLEET_CONTROL_STATE_DIR="$TMP/control" bash "$LIB_DIR/fleetd-http.sh" POST /stop '{}' >/dev/null
contains "the control directory's token is used first" "ctl_TOKEN" "$(cat "$CURL_RECORD")"

rc=0
BASH_BIN=$(command -v bash)
out=$(PATH="$TMP/empty" "$BASH_BIN" -c "source '$LIB_DIR/fleetd-http.sh'; fleetd_http GET /health" 2>&1) || rc=$?
expect "no curl is rc 102" "102" "$rc"

# ── A real fleetd listener ───────────────────────────────────────────────────
if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: live cases (curl or python3 not installed)"
else
  mkdir -p "$TMP/live"
  cat >"$TMP/serve.py" <<'PY'
import os, sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from fleetd import listen
from fleetd.supervisor import HealthServer, Supervisor

state = Path(sys.argv[2])
sup = Supervisor(state_dir=str(state), pidfile=str(state / 't.pid'),
                 port=0, spawn_enabled=False, listen='tcp')
on_socket = HealthServer(listen=listen.parse('unix:' + str(state / 'f.sock')))
on_socket.start(sup)
on_tcp = HealthServer('127.0.0.1', 0)
on_tcp.start(sup)
tmp = state / 'port.tmp'
tmp.write_text(str(on_tcp._httpd.server_address[1]))
os.replace(tmp, state / 'port')
while True:
    time.sleep(60)
PY
  python3 "$TMP/serve.py" "$PLUGIN_DIR" "$TMP/live" >"$TMP/serve.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 100); do
    [ -f "$TMP/live/port" ] && break
    sleep 0.1
  done
  if [ ! -f "$TMP/live/port" ]; then
    fail "live: the test listener started" "$(tail -5 "$TMP/serve.log")"
  else
    PORT=$(cat "$TMP/live/port")
    SOCK="$TMP/live/f.sock"
    live() { FLEET_STATE_DIR="$TMP/live" FLEETD_LISTEN="unix:$SOCK" bash "$LIB_DIR/fleetd-http.sh" "$@"; }

    expect "live: the socket is mode 0600" "600" "$(stat -c '%a' "$SOCK")"
    out=$(live GET /health)
    contains "live socket: GET /health" '"worker_count": 0' "$out"
    contains "live socket: fleetd says it is on a socket" '"kind": "unix"' "$out"
    contains "live socket: HEAD /health" "200 OK" "$(live HEAD /health)"
    rc=0
    out=$(live GET /nothing 2>"$TMP/err") || rc=$?
    expect "live socket: another status is rc 106" "106" "$rc"
    contains "live socket: the status is on stderr" "HTTP 404" "$(cat "$TMP/err")"
    out=$(live POST /stop '{"epic_id": "E-9", "reason": "test"}')
    contains "live socket: POST with the token" "STOP_RESULT" "$out"
    [ -f "$TMP/live/stop-E-9.json" ] && pass "live socket: the stop was done" || fail "live socket: the stop was done" "no stop file"
    rc=0
    out=$(live POST /stop '{"reason": "no epic"}' 2>/dev/null) || rc=$?
    expect "live socket: a refused POST is rc 106 with the body" '106:{"error": "epic_id is required"}' "$rc:$out"

    out=$(FLEET_STATE_DIR="$TMP/live" FLEETD_PORT="$PORT" fleetd_http GET /health)
    contains "live TCP (unset): GET /health" '"worker_count": 0' "$out"
    lacks "live TCP (unset): the payload has no listen key" '"listen"' "$out"
    out=$(FLEET_STATE_DIR="$TMP/live" FLEETD_PORT="$PORT" fleetd_http POST /stop '{"epic_id": "E-10"}')
    contains "live TCP (unset): POST with the token" "STOP_RESULT" "$out"
    if [ "$HOST_IS_TWO_USER" = "0" ]; then
      out=$(FLEET_STATE_DIR="$TMP/live" FLEETD_PORT="$PORT" bash "$LIB_DIR/fleetd-http.sh" GET /health)
      contains "live TCP (unset), run as a script" '"worker_count": 0' "$out"
    else
      echo "SKIP: live TCP run as a script (this host has a deployment file)"
    fi

    # A folder this user cannot enter is named as such, not as "no socket".
    if [ "$(id -u)" != "0" ]; then
      mkdir -p "$TMP/closed"
      chmod 000 "$TMP/closed"
      rc=0
      FLEETD_LISTEN="unix:$TMP/closed/f.sock" fleetd_http GET /health >/dev/null 2>"$TMP/err" || rc=$?
      chmod 700 "$TMP/closed"
      expect "a folder this user cannot enter: rc 104" "104" "$rc"
      contains "a folder this user cannot enter: the message says so" "cannot enter" "$(cat "$TMP/err")"
    else
      echo "SKIP: the closed-folder case (runs as root)"
    fi

    # A socket that is not there is never answered by the TCP port.
    rc=0
    out=$(FLEET_STATE_DIR="$TMP/live" FLEETD_PORT="$PORT" FLEETD_LISTEN="unix:$TMP/live/gone.sock" \
      bash "$LIB_DIR/fleetd-http.sh" GET /health 2>/dev/null) || rc=$?
    expect "no socket file: rc 105 and nothing from TCP" "105:" "$rc:$out"
    rc=0
    out=$(FLEET_STATE_DIR="$TMP/live" FLEETD_PORT="$PORT" FLEETD_LISTEN="unix:$TMP/s.sock" \
      bash "$LIB_DIR/fleetd-http.sh" GET /health 2>/dev/null) || rc=$?
    expect "a socket nobody listens on: rc 7 and nothing from TCP" "7:" "$rc:$out"

    kill "$SERVER_PID" 2>/dev/null
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
    rc=0
    FLEET_STATE_DIR="$TMP/live" FLEETD_PORT="$PORT" fleetd_http GET /health >/dev/null 2>&1 || rc=$?
    expect "fleetd down on TCP: rc 7 (curl's own)" "7" "$rc"
  fi
fi

# ── Sourced from zsh ─────────────────────────────────────────────────────────
# zsh ties a variable called `path` to PATH and keeps `status` read-only: a
# helper that uses either name loses curl or stops there.
lacks "no variable is called path or status" "x" "$(grep -nE '(^|[^_[:alnum:]])(local|read)[^#]*[[:space:]](path|status)([[:space:]=]|$)' "$LIB_DIR/fleetd-http.sh" | sed 's/.*/x/')"
if command -v zsh >/dev/null 2>&1; then
  out=$(CURL_RECORD="$TMP/zsh.record" FLEET_STATE_DIR="$TMP/state" PATH="$TMP/bin:$PATH" zsh -c "
    source '$LIB_DIR/fleetd-http.sh'
    _fleetd_http_deployment_file() { printf '%s\n' '$TMP/no-deployment.json'; }
    fleetd_http GET /health && fleetd_http POST /stop '{}'
    echo \"rc=\$?\"" 2>&1)
  contains "zsh: sourced, GET and POST work" "rc=0" "$out"
  lacks "zsh: curl is found" "curl is not installed" "$out"
  contains "zsh: the request was made" "[http://127.0.0.1:21001/health]" "$(cat "$TMP/zsh.record" 2>/dev/null)"
else
  echo "SKIP: zsh is not installed; the sourced form was not run in zsh"
fi

# ── fleet-env-check.sh row ───────────────────────────────────────────────────
mkdir -p "$TMP/proj" "$TMP/home"
envcheck() {
  env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u FLEET_STATE_DIR -u FLEET_CONTROL_STATE_DIR \
    -u FLEET_WORKER_EXCHANGE_DIR HOME="$TMP/home" "$@" bash "$LIB_DIR/fleet-env-check.sh" "$TMP/proj" 2>/dev/null || true
}
expect "env check, unset: no FLEETD_LISTEN row" "" "$(envcheck | grep '^FLEETD_LISTEN|' || true)"
contains "env check, socket: ok row" "FLEETD_LISTEN|ok|unix|env|" "$(envcheck FLEETD_LISTEN=unix:/run/c/f.sock | grep '^FLEETD_LISTEN|')"
contains "env check, bad value: fail row" "FLEETD_LISTEN|fail|invalid|env|FAIL fleetd-listen" "$(envcheck FLEETD_LISTEN="unix:$long108" | grep '^FLEETD_LISTEN|')"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
