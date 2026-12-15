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
#   any other value                       refused (rc 2); never TCP in its place
#
# With the socket form fleetd answers only its own Linux user (it checks the
# peer of every connection), so a caller under another user gets HTTP 403.
#
# Sourced API:
#   fleetd_http_target             prints "tcp<TAB>host<TAB>port" or
#                                  "unix<TAB>path"; rc 2 on a bad setting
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
# Exit codes of fleetd_http:
#   0   HTTP 2xx
#   2   usage, or a FLEETD_LISTEN value that cannot be used
#   3   POST: the token file is missing, not readable or not a token
#   4   curl is not installed
#   7   fleetd is not reachable (no socket file, or connection refused)
#   22  fleetd answered with another HTTP status (the body is still printed;
#       the status is on stderr)
#   any other value is curl's own exit code (28: timed out)
#
# Settings: FLEETD_HTTP_TIMEOUT (seconds for one request, default 10).
#
# Sourceable library — no set flags.

# The most bytes a Unix socket address holds (fleetd/listen.py MAX_PATH_BYTES).
_FLEETD_HTTP_MAX_PATH=107

fleetd_http_target() {
  local listen="${FLEETD_LISTEN:-}" path host port LC_ALL=C
  # Same trim as fleetd/listen.py parse().
  listen="${listen#"${listen%%[![:space:]]*}"}"
  listen="${listen%"${listen##*[![:space:]]}"}"
  case "$listen" in
  "" | tcp)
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
      return 2
      ;;
    esac
    case "$port" in '' | *[!0-9]*)
      echo "fleetd-http: FLEETD_PORT is not a number" >&2
      return 2
      ;;
    esac
    printf 'tcp\t%s\t%s\n' "$host" "$port"
    ;;
  unix:/*)
    path="${listen#unix:}"
    case "$path" in
    *[[:cntrl:]]* | */ | //* | *//* | */./* | */../* | */. | */..)
      echo "fleetd-http: FLEETD_LISTEN: the socket path must be written without '.', '..', a doubled or trailing '/', or a control character" >&2
      return 2
      ;;
    esac
    if [ "${#path}" -gt "$_FLEETD_HTTP_MAX_PATH" ]; then
      echo "fleetd-http: FLEETD_LISTEN: the socket path is longer than ${_FLEETD_HTTP_MAX_PATH} bytes, the most a Unix socket address holds" >&2
      return 2
    fi
    printf 'unix\t%s\n' "$path"
    ;;
  unix:*)
    echo "fleetd-http: FLEETD_LISTEN: the socket path must be absolute" >&2
    return 2
    ;;
  *)
    echo "fleetd-http: FLEETD_LISTEN must be 'tcp' or 'unix:<absolute path>'" >&2
    return 2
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

# Prints the control token. rc 3 when it cannot be read. The file is read
# only as a regular file, not a link.
_fleetd_http_token() {
  local file token=""
  file="$(_fleetd_http_state_dir)/fleetd-${FLEET_INSTANCE_ID:-default}-http.token"
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "fleetd-http: no readable control token file (fleetd-${FLEET_INSTANCE_ID:-default}-http.token) in fleetd's state directory" >&2
    return 3
  fi
  IFS= read -r token <"$file" || true
  case "$token" in
  '' | *[!A-Za-z0-9_-]*)
    echo "fleetd-http: the control token file does not hold a token" >&2
    return 3
    ;;
  esac
  printf '%s\n' "$token"
}

fleetd_http() {
  local method="${1:-}" path="${2:-}" body="${3:-}"
  local target kind a b url out rc status token
  local -a args
  case "$method" in
  GET | HEAD | POST) ;;
  *)
    echo "usage: fleetd_http GET|HEAD|POST /path [json-body]" >&2
    return 2
    ;;
  esac
  case "$path" in
  /*) ;;
  *)
    echo "usage: fleetd_http GET|HEAD|POST /path [json-body]" >&2
    return 2
    ;;
  esac
  case "$path" in *[[:space:][:cntrl:]]*)
    echo "fleetd-http: the path holds a space or a control character" >&2
    return 2
    ;;
  esac
  if ! command -v curl >/dev/null 2>&1; then
    echo "fleetd-http: curl is not installed" >&2
    return 4
  fi
  target=$(fleetd_http_target) || return 2
  IFS=$'\t' read -r kind a b <<<"$target"

  # -q first: no curlrc. No proxy: fleetd is always on this host.
  args=(-q -sS --noproxy '*' --max-time "${FLEETD_HTTP_TIMEOUT:-10}" -w '\n%{http_code}')
  if [ "$kind" = "unix" ]; then
    if [ ! -S "$a" ]; then
      echo "fleetd-http: no socket at $a (is fleetd running with this FLEETD_LISTEN?)" >&2
      return 7
    fi
    args+=(--unix-socket "$a")
    url="http://fleetd${path}"
  else
    url="http://${a}:${b}${path}"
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
    token=$(_fleetd_http_token) || return 3
    out=$(printf 'header = "X-Fleetd-Token: %s"\n' "$token" |
      curl "${args[@]}" -K - -X POST -H 'Content-Type: application/json' \
        --data-binary @/dev/fd/3 "$url" 3<<<"$body")
    rc=$?
    ;;
  esac
  if [ "$rc" -ne 0 ]; then
    return "$rc"
  fi
  status="${out##*$'\n'}"
  if [ "$out" != "$status" ]; then
    out="${out%$'\n'*}"
  else
    out=""
  fi
  [ -n "$out" ] && printf '%s\n' "$out"
  case "$status" in
  2[0-9][0-9]) return 0 ;;
  esac
  echo "fleetd-http: HTTP ${status}" >&2
  return 22
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  fleetd_http "$@"
fi
