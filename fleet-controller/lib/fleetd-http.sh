#!/usr/bin/env bash
# fleetd-http.sh — the one way a script talks to fleetd's HTTP API
# (two-user-split P8). No caller builds its own curl line.
#
# Where fleetd listens comes from the same settings fleetd reads:
#
#   FLEETD_LISTEN unset, empty or "tcp"   http://FLEETD_BIND:FLEETD_PORT
#                                         (127.0.0.1:21001 by default)
#   FLEETD_LISTEN=unix:<absolute path>    that Unix socket, with
#                                         `curl --unix-socket`
#   any other value                       refused; never TCP in its place
#
# In a two-user deployment (the deployment file
# /etc/fleet-controller/deployment.json is there) TCP is refused, also when
# FLEETD_LISTEN is simply not set in the caller's shell (rc 103): a worker
# can hold the TCP port, and a POST would hand it the control token. Set
# FLEETD_LISTEN to fleetd's socket. With no such file nothing changes.
#
# With the socket form fleetd answers only its own Linux user (it checks the
# peer of every connection), so a caller under another user gets HTTP 403.
#
# Sourced API:
#   fleetd_http_target             prints "tcp<TAB>host<TAB>port" or
#                                  "unix<TAB>path"; rc 100 on a bad setting,
#                                  103 for TCP in a two-user deployment
#   fleetd_http METHOD PATH [BODY] METHOD is GET, HEAD or POST; PATH starts
#                                  with "/" (for example /health). Prints the
#                                  response body.
#
# Run as a script it is `fleetd_http "$@"`:
#   bash fleetd-http.sh GET /health
#   bash fleetd-http.sh POST /dispatch '{"epic_id":"E-1"}'
#
# A POST sends the control token (X-Fleetd-Token) from fleetd's token file,
# `<control or state directory>/fleetd-<FLEET_INSTANCE_ID>-http.token`. The
# token and the body are handed to curl on file descriptors, never on the
# command line, where another user could read them from the process list.
#
# Exit codes of fleetd_http. The helper's own are 100 and up, which curl
# never uses; a value below 100 is curl's own exit code.
#   0    HTTP 2xx
#   100  usage, or a FLEETD_LISTEN, FLEETD_BIND or FLEETD_PORT value that
#        cannot be used
#   101  POST: the token file is missing, not readable or not a token
#   102  curl is not installed
#   103  TCP in a two-user deployment (set FLEETD_LISTEN to the socket)
#   104  the socket's folder cannot be entered by this user (fleetd answers
#        only its own user)
#   105  no socket file at the path (fleetd is not running, or listens
#        somewhere else)
#   106  fleetd answered with another HTTP status (the body is still
#        printed; the status is on stderr)
#   7    curl: nobody listens (connection refused)
#   28   curl: timed out
#
# Settings: FLEETD_HTTP_TIMEOUT (seconds for one request, default 10).
#
# Sourceable library — no set flags. Also sourceable from zsh: no variable
# is called `path` or `status` (zsh ties the first to PATH and keeps the
# second read-only).

# The most bytes a Unix socket address holds (fleetd/listen.py MAX_PATH_BYTES).
_FLEETD_HTTP_MAX_PATH=107

# The deployment file of a two-user image (fleetd/assurance.py
# DEPLOYMENT_FILE). A fixed path, never a setting; a test redefines this
# function. Only whether a file is there is read here: a file fleetd would
# call bad counts as two-user for fleetd too.
_fleetd_http_deployment_file() {
  printf '%s\n' /etc/fleet-controller/deployment.json
}

_fleetd_http_two_user() {
  local file
  file=$(_fleetd_http_deployment_file)
  [ -e "$file" ] || [ -L "$file" ]
}

fleetd_http_target() {
  local listen="${FLEETD_LISTEN:-}" sock_path host port LC_ALL=C
  # Same trim as fleetd/listen.py parse().
  listen="${listen#"${listen%%[![:space:]]*}"}"
  listen="${listen%"${listen##*[![:space:]]}"}"
  case "$listen" in
  "" | tcp)
    if _fleetd_http_two_user; then
      echo "fleetd-http: this is a two-user deployment and FLEETD_LISTEN does not name fleetd's socket; TCP is not used here (a worker could hold the port). Set FLEETD_LISTEN=unix:<path of fleetd's socket>" >&2
      return 103
    fi
    host="${FLEETD_BIND:-127.0.0.1}"
    port="${FLEETD_PORT:-21001}"
    case "$host" in
    0.0.0.0) host="127.0.0.1" ;;
    ::) host="[::1]" ;;
    \[*) ;;
    *:*) host="[$host]" ;;
    esac
    case "$host" in *[!A-Za-z0-9.:_\[\]-]*)
      echo "fleetd-http: FLEETD_BIND is not a host name or address" >&2
      return 100
      ;;
    esac
    case "$port" in '' | *[!0-9]*)
      echo "fleetd-http: FLEETD_PORT is not a number" >&2
      return 100
      ;;
    esac
    printf 'tcp\t%s\t%s\n' "$host" "$port"
    ;;
  unix:/*)
    sock_path="${listen#unix:}"
    case "$sock_path" in
    *[[:cntrl:]]* | */ | //* | *//* | */./* | */../* | */. | */..)
      echo "fleetd-http: FLEETD_LISTEN: the socket path must be written without '.', '..', a doubled or trailing '/', or a control character" >&2
      return 100
      ;;
    esac
    if [ "${#sock_path}" -gt "$_FLEETD_HTTP_MAX_PATH" ]; then
      echo "fleetd-http: FLEETD_LISTEN: the socket path is longer than ${_FLEETD_HTTP_MAX_PATH} bytes, the most a Unix socket address holds" >&2
      return 100
    fi
    printf 'unix\t%s\n' "$sock_path"
    ;;
  unix:*)
    echo "fleetd-http: FLEETD_LISTEN: the socket path must be absolute" >&2
    return 100
    ;;
  *)
    echo "fleetd-http: FLEETD_LISTEN must be 'tcp' or 'unix:<absolute path>'" >&2
    return 100
    ;;
  esac
}

# The directory of fleetd's token file: the rule of fleetd's own
# _resolve_state_dir (FLEET_CONTROL_STATE_DIR, else FLEET_STATE_DIR, else
# FLEETD_WORKSPACE, else the current directory).
_fleetd_http_state_dir() {
  local dir
  case "${FLEET_CONTROL_STATE_DIR:-}" in
  /*)
    dir="$FLEET_CONTROL_STATE_DIR"
    while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
    printf '%s\n' "$dir"
    return 0
    ;;
  esac
  if [ -n "${FLEET_STATE_DIR:-}" ]; then
    printf '%s\n' "$FLEET_STATE_DIR"
  else
    printf '%s\n' "${FLEETD_WORKSPACE:-.}"
  fi
}

# Prints the control token. rc 101 when it cannot be read. The file is read
# only as a regular file, not a link.
_fleetd_http_token() {
  local file token=""
  file="$(_fleetd_http_state_dir)/fleetd-${FLEET_INSTANCE_ID:-default}-http.token"
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "fleetd-http: no readable control token file (fleetd-${FLEET_INSTANCE_ID:-default}-http.token) in fleetd's state directory" >&2
    return 101
  fi
  IFS= read -r token <"$file" || true
  case "$token" in
  '' | *[!A-Za-z0-9_-]*)
    echo "fleetd-http: the control token file does not hold a token" >&2
    return 101
    ;;
  esac
  printf '%s\n' "$token"
}

fleetd_http() {
  local method="${1:-}" req_path="${2:-}" body="${3:-}"
  local target kind a b url out rc http_status token sock_dir
  local -a args
  case "$method" in
  GET | HEAD | POST) ;;
  *)
    echo "usage: fleetd_http GET|HEAD|POST /path [json-body]" >&2
    return 100
    ;;
  esac
  case "$req_path" in
  /*) ;;
  *)
    echo "usage: fleetd_http GET|HEAD|POST /path [json-body]" >&2
    return 100
    ;;
  esac
  case "$req_path" in *[[:space:][:cntrl:]]*)
    echo "fleetd-http: the path holds a space or a control character" >&2
    return 100
    ;;
  esac
  if ! command -v curl >/dev/null 2>&1; then
    echo "fleetd-http: curl is not installed" >&2
    return 102
  fi
  target=$(fleetd_http_target) || return $?
  IFS=$'\t' read -r kind a b <<<"$target"

  # -q first: no curlrc. -g: no globbing of the URL. No proxy: fleetd is
  # always on this host.
  args=(-q -g -sS --noproxy '*' --max-time "${FLEETD_HTTP_TIMEOUT:-10}" -w '\n%{http_code}')
  if [ "$kind" = "unix" ]; then
    sock_dir="${a%/*}"
    [ -n "$sock_dir" ] || sock_dir="/"
    if [ -d "$sock_dir" ] && [ ! -x "$sock_dir" ]; then
      echo "fleetd-http: this user cannot enter $sock_dir, the folder of fleetd's socket; fleetd answers only its own user" >&2
      return 104
    fi
    if [ ! -S "$a" ]; then
      echo "fleetd-http: no socket at $a (is fleetd running with this FLEETD_LISTEN?)" >&2
      return 105
    fi
    args+=(--unix-socket "$a")
    url="http://fleetd${req_path}"
  else
    url="http://${a}:${b}${req_path}"
  fi

  case "$method" in
  GET)
    out=$(curl "${args[@]}" "$url")
    rc=$?
    ;;
  HEAD)
    out=$(curl "${args[@]}" -I "$url")
    rc=$?
    ;;
  POST)
    token=$(_fleetd_http_token) || return 101
    out=$(printf 'header = "X-Fleetd-Token: %s"\n' "$token" |
      curl "${args[@]}" -K - -X POST -H 'Content-Type: application/json' \
        --data-binary @/dev/fd/3 "$url" 3<<<"$body")
    rc=$?
    ;;
  esac
  if [ "$rc" -ne 0 ]; then
    return "$rc"
  fi
  http_status="${out##*$'\n'}"
  if [ "$out" != "$http_status" ]; then
    out="${out%$'\n'*}"
  else
    out=""
  fi
  [ -n "$out" ] && printf '%s\n' "$out"
  case "$http_status" in
  2[0-9][0-9]) return 0 ;;
  esac
  echo "fleetd-http: HTTP ${http_status}" >&2
  return 106
}

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
  fleetd_http "$@"
fi
