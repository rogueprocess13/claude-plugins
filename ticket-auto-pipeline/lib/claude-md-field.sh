#!/usr/bin/env bash
# claude-md-field.sh — the one CLAUDE.md field reader.
#
# Every place that reads a project-context field (REPOS_ROOT, LOCAL_URL,
# UAT_URL, ...) out of a project CLAUDE.md goes through claude_md_field, so
# /ticket-env-check (both its report and validate modes), resolve_uat_url and
# the runtime preamble cannot disagree about what a project declares. They
# used to carry their own copies of the regex, and the copies drifted: validate
# mode anchored on a bare `^REPOS_ROOT`, so a backticked declaration — the
# form these CLAUDE.md files document their fields in — read as missing there
# while every other reader found it.
#
# Grammar (one declaration per line, anchored at line start):
#   KEY = value        KEY: value
#   `KEY` = value      `KEY`: `value`
# The key and the value may each be wrapped in backticks. The value runs to the
# next backtick or end of line, trailing whitespace trimmed — values may
# contain spaces (BE_TEST_CMD is a command line). The first match wins.
#
# Function definitions only — safe to source.

# claude_md_field <CLAUDE_MD_PATH> <KEY>
# Echoes the value and returns 0; returns 1 (no output) when the file is
# missing or declares no non-empty value for KEY.
claude_md_field() {
  local claude_md="$1" key="$2" val=""
  [ -n "$key" ] && [ -f "$claude_md" ] || return 1
  val=$(grep -oP '^`?'"$key"'`?\s*[=:]\s*`?\K[^`]+' "$claude_md" 2>/dev/null |
    head -1 | sed 's/[[:space:]]*$//' || true)
  [ -n "$val" ] || return 1
  printf '%s\n' "$val"
}

# ── A secret read from a file, on a host with two Linux users ────────────────
# (two-user-split P7)
#
# Two readers take a secret from a file when their environment has none:
# linear-api.sh (LINEAR_API_KEY from a `.env` in the working folder or the two
# above it) and playwright-scrub.sh (UAT_TEST_PASSWORD from ./CLAUDE.md). Both
# files are in the workspace, which the worker user writes.
#
# The rule. On a host that has the deployment file
# /etc/fleet-controller/deployment.json (present at all: a bad file counts,
# and so does one that says one user) a secret is read from a file only when
# the file is a regular file that belongs to the reader's own user, or to
# root with no group or other write bit. So control (fleetd and every script
# it runs) reads a secret only from its environment, from a file of its own
# or from one the image holds, and never from a file the worker user wrote; a
# worker still reads its own. The file is opened once and judged and read
# through that one descriptor, so the file that was judged is the file that
# is read. A refused file is one stderr line that names it, never a value.
#
# With no deployment file nothing is looked at: secret_file_text is `cat` and
# claude_md_secret_field is claude_md_field.
#
# The file's path and the reader's user id are the two shell variables
# assigned below, never read from the environment; a test sets them after it
# sources this file.
_SECRET_FILE_DEPLOYMENT="/etc/fleet-controller/deployment.json"
_SECRET_FILE_UID=""

# rc 0 on a host with a deployment file.
secret_file_two_user() {
  [ -e "$_SECRET_FILE_DEPLOYMENT" ] || [ -L "$_SECRET_FILE_DEPLOYMENT" ]
}

# rc 0 when the file open on descriptor $1 may hold a secret for this reader.
# $2 is the name for the stderr line.
_secret_file_fd_ok() {
  local fd="$1" what="$2" got owner mode kind me
  got=$(stat -L -c '%u %a %F' "/dev/fd/$fd" 2>/dev/null) || got=""
  owner="${got%% *}"
  got="${got#* }"
  mode="${got%% *}"
  kind="${got#* }"
  me="$_SECRET_FILE_UID"
  if [ -z "$me" ]; then me=$(id -u 2>/dev/null) || me=""; fi
  case "$mode" in "" | *[!0-7]*) mode="" ;; esac
  if [ -n "$owner" ] && [ -n "$me" ] && [ -n "$mode" ] && [ "$kind" = "regular file" ]; then
    if [ "$owner" = "$me" ]; then return 0; fi
    if [ "$owner" = "0" ] && [ $((8#$mode & 8#22)) -eq 0 ]; then return 0; fi
  fi
  echo "secret-file: ${what} is not a file of this user, or of root with no group or other write; not read (two-user deployment)" >&2
  return 1
}

# secret_file_text <PATH>
# Prints the file's text and returns 0. Returns 1 and prints nothing when the
# file is missing, cannot be opened or is refused by the rule above.
secret_file_text() {
  local path="${1:-}" fd="" rc=0
  [ -n "$path" ] && [ -f "$path" ] || return 1
  if ! secret_file_two_user; then
    cat "$path" 2>/dev/null
    return $?
  fi
  [ -r "$path" ] || return 1
  { exec {fd}<"$path"; } 2>/dev/null || return 1
  if _secret_file_fd_ok "$fd" "$path"; then
    cat <&"$fd" 2>/dev/null || rc=1
  else
    rc=1
  fi
  exec {fd}<&-
  return "$rc"
}

# claude_md_secret_field <CLAUDE_MD_PATH> <KEY>
# claude_md_field for a field that holds a secret: the same answer, under the
# rule above.
claude_md_secret_field() {
  local path="${1:-}" key="${2:-}" fd="" rc=0
  if ! secret_file_two_user; then
    claude_md_field "$path" "$key"
    return $?
  fi
  [ -n "$key" ] && [ -f "$path" ] && [ -r "$path" ] || return 1
  { exec {fd}<"$path"; } 2>/dev/null || return 1
  if _secret_file_fd_ok "$fd" "$path"; then
    claude_md_field "/dev/fd/$fd" "$key" || rc=1
  else
    rc=1
  fi
  exec {fd}<&-
  return "$rc"
}
