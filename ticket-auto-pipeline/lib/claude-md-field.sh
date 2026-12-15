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
  val=$(_claude_md_field_match "$key" "$claude_md")
  [ -n "$val" ] || return 1
  printf '%s\n' "$val"
}

# _claude_md_field_match <KEY> [FILE] — the one copy of the grammar's regex.
# Reads FILE, or standard input when there is none. Always rc 0.
_claude_md_field_match() {
  grep -oP '^`?'"$1"'`?\s*[=:]\s*`?\K[^`]+' "${@:2}" 2>/dev/null |
    head -1 | sed 's/[[:space:]]*$//' || true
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
# and so does one that says one user) a secret is read only from a regular
# file, and:
#   the worker   (the process whose user id is the file's `worker_uid`) reads
#                a file of its own user, or one of root with no group or
#                other write bit.
#   control      (every other process: fleetd and each script it runs) reads
#                a file of root or of its own user with no write bit for its
#                group or for others. Its own group is no exception: on a
#                file with an access control list the group bit is the
#                list's mask, and a worker can make control create such a
#                file (a folder with a default list), then give it the name
#                `.env` or `CLAUDE.md` and write into it. So a `.env` that
#                control made itself with umask 007 (mode 0660) is refused
#                until it is 0640 or 0600 (`chmod g-w`).
# So control reads a secret only from its environment, from a file only it or
# root can write, and never from a file the worker user wrote. The file is
# opened once, without waiting (a named pipe put in its place cannot hold the
# reader), and judged and read through that one descriptor, so the file that
# was judged is the file that is read. A refused file is one stderr line that
# names it, never a value. Needs python3 on such a host; without it nothing
# is read.
#
# With no deployment file nothing is looked at: secret_file_text is `cat` and
# claude_md_secret_field is claude_md_field.
#
# Who the worker is: the deployment file must hold the name "worker_uid"
# exactly once, with a plain whole number as its value, and no NUL byte;
# anything else gives control's rule (the reading of lib/plugin-root.sh).
#
# The deployment file's path and the reader's user id are the shell variables
# assigned below, never read from the environment; a test sets them after it
# sources this file.
_SECRET_FILE_DEPLOYMENT="/etc/fleet-controller/deployment.json"
_SECRET_FILE_UID=""

# The reader: <file> <deployment file> <uid or "">. Prints the
# file's bytes and exits 0, or prints nothing and exits 1.
# shellcheck disable=SC2016
_SECRET_FILE_READER='
import os, re, stat, sys
path, deployment, uid = sys.argv[1:4]
me = int(uid) if uid else os.geteuid()
limit = 4 * 1024 * 1024
try:
    with open(deployment, "rb") as fh:
        text = fh.read()
except OSError:
    text = b"\0"
worker = False
if b"\0" not in text:
    for char in (b"\n", b"\r", b"\t"):
        text = text.replace(char, b" ")
    hit = re.search(rb"\"worker_uid\" *: *([0-9]+) *[,}]", text)
    if hit and text.count(b"\"worker_uid\"") == 1:
        number = hit.group(1).decode("ascii")
        worker = number == str(me) and not (len(number) > 1 and number.startswith("0"))
try:
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY | os.O_CLOEXEC)
except OSError:
    sys.exit(1)
info = os.fstat(fd)
mode = info.st_mode
good = stat.S_ISREG(mode) and info.st_size <= limit
if good and info.st_uid == me and worker:
    good = True
elif good and info.st_uid in (0, me):
    good = not mode & 0o022
else:
    good = False
if not good:
    sys.stderr.write("secret-file: %s is not a regular file of this user or of root with no write bit for its group or for others (chmod g-w,o-w a file of your own); not read (two-user deployment)\n" % path)
    sys.exit(1)
data = b""
while len(data) <= limit:
    try:
        part = os.read(fd, 65536)
    except OSError:
        sys.exit(1)
    if not part:
        break
    data += part
data = data[:limit]
# A reader that has what it wants closes the pipe: end quietly.
try:
    while data:
        data = data[os.write(1, data):]
except OSError:
    pass
'

# rc 0 on a host with a deployment file.
secret_file_two_user() {
  [ -e "$_SECRET_FILE_DEPLOYMENT" ] || [ -L "$_SECRET_FILE_DEPLOYMENT" ]
}

# secret_file_text <PATH>
# Prints the file's text and returns 0. Returns 1 and prints nothing when the
# file is missing, cannot be opened or is refused by the rule above.
secret_file_text() {
  local file="${1:-}"
  [ -n "$file" ] && [ -f "$file" ] || return 1
  if ! secret_file_two_user; then
    cat "$file" 2>/dev/null
    return $?
  fi
  python3 -I -c "$_SECRET_FILE_READER" "$file" "$_SECRET_FILE_DEPLOYMENT" \
    "$_SECRET_FILE_UID" || return 1
  return 0
}

# claude_md_secret_field <CLAUDE_MD_PATH> <KEY>
# claude_md_field for a field that holds a secret: the same answer, under the
# rule above.
claude_md_secret_field() {
  local file="${1:-}" key="${2:-}" text="" val=""
  if ! secret_file_two_user; then
    claude_md_field "$file" "$key"
    return $?
  fi
  [ -n "$key" ] || return 1
  text=$(secret_file_text "$file") || return 1
  val=$(printf '%s\n' "$text" | _claude_md_field_match "$key")
  [ -n "$val" ] || return 1
  printf '%s\n' "$val"
}
