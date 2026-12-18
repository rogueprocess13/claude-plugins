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

# ── Project settings: the generated tickets file first (workspace-claude-md) ──
#
# claude_md_setting <KEY> [repos_root]
#   The one reader of a project setting that steers a run (DESIGN_ROOT, the
#   RECORD_* fields, PR_REVIEW_FIX_SEVERITY, FAST_PATH_CONFIDENCE_THRESHOLD).
#   Order:
#     1. the environment;
#     2. when the tickets root (workspace_tickets_root) holds a generated file
#        (workspace_generated_part), the key in its generated part only; the
#        tail after the marker line is never read for a setting;
#     3. <repos_root>/CLAUDE.md, the whole file, first match (claude_md_field).
#   repos_root defaults to $REPOS_ROOT. Prints the value and returns 0;
#   returns 1 with no output when no step has a value. REPOS_ROOT itself, or a
#   key that is not a name, is a usage error: rc 2. Writes nothing, and nothing
#   to stderr: a warning inside a $(...) call would repeat on every call
#   (env-check reports a split instead).
#   Without a generated file step 2 has nothing, so the answer is the one
#   $REPOS_ROOT/CLAUDE.md gave before this reader existed.
#
# claude_md_setting_source <KEY> [repos_root]
#   The same lookup; prints where the value came from: `env`, or the path of
#   the file read. rc as claude_md_setting.
#
# workspace_tickets_root [repos_root]
#   The tickets root, found without writing and never from $PWD:
#     1. FLEETD_WORKSPACE when absolute (no further step, even when it holds
#        no CLAUDE.md: the operator named the root);
#     2. with FLEET_CONTROL_STATE_DIR or FLEETD_SCAN set (a control-run
#        caller): none;
#     3. with repos_root set: the parent of the anchored log dir
#        (<repos_root>/.ticket-auto/log-dir, read by log-dir.sh's
#        _tld_anchor_read only) when that is an absolute folder named `logs`;
#     4. none (rc 1).
#
# workspace_generated_part [tickets_root]
#   Prints the generated part of <tickets_root>/CLAUDE.md (every line before
#   the marker line) and returns 0 when the file is a generated file:
#   a regular file, not a link, at most 1 MiB, holding the marker prefix on
#   exactly one line, that line matching the anchored marker pattern (the
#   draft 2 form without `template=` included), and its `text=` value equal to
#   the sha256 of the bytes before it. A file without the marker prefix is
#   grepped once and never hashed. In a managed deployment the generated part
#   counts only when its sha256 equals `gen_sha256` in control's record,
#   $FLEET_WORKER_EXCHANGE_DIR/workspace-claude-md.json, read under the rule
#   of secret_file_text. Returns 1 with no output otherwise.
#
# A marker's hash is not authentication: outside managed a worker that can
# write the tickets file can write a matching marker, as it can write
# $REPOS_ROOT/CLAUDE.md today.

_WCM_MARK='<!-- workspace-claude-md END'
_WCM_MARK_RE='^<!-- workspace-claude-md END inputs=[0-9a-f]{64}( template=[0-9a-f]{64})? text=([0-9a-f]{64}) -->$'
_WCM_LIMIT=1048576

# _wcm_load_log_dir — define _tld_anchor_read (and worker-zone.sh's functions)
# from log-dir.sh beside this file, once. rc 1 when it cannot.
_wcm_load_log_dir() {
  declare -f _tld_anchor_read >/dev/null 2>&1 && return 0
  [ -f "${BASH_SOURCE[0]%/*}/log-dir.sh" ] || return 1
  # shellcheck source=log-dir.sh
  source "${BASH_SOURCE[0]%/*}/log-dir.sh" >/dev/null 2>&1 || return 1
  declare -f _tld_anchor_read >/dev/null 2>&1
}

workspace_tickets_root() {
  local rr="${1:-${REPOS_ROOT:-}}" value=""
  case "${FLEETD_WORKSPACE:-}" in
  /*)
    value="${FLEETD_WORKSPACE%/}"
    printf '%s\n' "${value:-/}"
    return 0
    ;;
  esac
  [ -z "${FLEET_CONTROL_STATE_DIR:-}" ] && [ -z "${FLEETD_SCAN:-}" ] || return 1
  [ -n "$rr" ] || return 1
  _wcm_load_log_dir || return 1
  value=$(_tld_anchor_read "${rr%/}/.ticket-auto/log-dir" 2>/dev/null) || return 1
  value="${value%/}"
  [ "${value##*/}" = logs ] || return 1
  value="${value%/logs}"
  [ -n "$value" ] || return 1
  printf '%s\n' "$value"
}

# _wcm_managed — rc 0 when the generated part needs control's record: a
# deployment file is there and worker-zone.sh says managed, or cannot say.
_wcm_managed() {
  secret_file_two_user || return 1
  _wcm_load_log_dir || return 0
  declare -f wz_managed >/dev/null 2>&1 || return 0
  wz_managed 2>/dev/null
}

# _wcm_control_record — gen_sha256 of control's record, or rc 1.
_wcm_control_record() {
  local dir="${FLEET_WORKER_EXCHANGE_DIR:-}" text hit
  case "$dir" in /*) ;; *) return 1 ;; esac
  text=$(secret_file_text "${dir%/}/workspace-claude-md.json" 2>/dev/null) || return 1
  hit=$(printf '%s\n' "$text" | grep -oE '"gen_sha256"[[:space:]]*:[[:space:]]*"[0-9a-f]{64}"' 2>/dev/null |
    head -1 | grep -oE '[0-9a-f]{64}') || return 1
  [ -n "$hit" ] || return 1
  printf '%s\n' "$hit"
}

workspace_generated_part() {
  local root="${1:-}" file size i idx=-1 count=0 want sum
  local -a lines=()
  [ -n "$root" ] || root=$(workspace_tickets_root 2>/dev/null) || return 1
  file="${root%/}/CLAUDE.md"
  [ ! -L "$file" ] && [ -f "$file" ] || return 1
  size=$(stat -c %s -- "$file" 2>/dev/null) || return 1
  [ "$size" -le "$_WCM_LIMIT" ] || return 1
  grep -qF -- "$_WCM_MARK" "$file" 2>/dev/null || return 1
  mapfile -t lines <"$file" 2>/dev/null || return 1
  for i in "${!lines[@]}"; do
    case "${lines[i]}" in
    *"$_WCM_MARK"*)
      count=$((count + 1))
      idx=$i
      ;;
    esac
  done
  [ "$count" -eq 1 ] || return 1
  [[ "${lines[idx]}" =~ $_WCM_MARK_RE ]] || return 1
  want="${BASH_REMATCH[2]}"
  sum=$({ [ "$idx" -eq 0 ] || printf '%s\n' "${lines[@]:0:idx}"; } | sha256sum 2>/dev/null) || return 1
  sum="${sum%% *}"
  [ "$sum" = "$want" ] || return 1
  if _wcm_managed; then
    [ "$(_wcm_control_record)" = "$sum" ] || return 1
  fi
  [ "$idx" -eq 0 ] || printf '%s\n' "${lines[@]:0:idx}"
  return 0
}

# _claude_md_setting_find <KEY> <repos_root> — sets _CMS_VALUE and
# _CMS_SOURCE; rc as claude_md_setting.
_claude_md_setting_find() {
  local key="$1" rr="$2" root="" gen="" val=""
  _CMS_VALUE=""
  _CMS_SOURCE=""
  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && [ "$key" != REPOS_ROOT ] || return 2
  val="${!key:-}"
  if [ -n "$val" ]; then
    _CMS_VALUE="$val"
    _CMS_SOURCE="env"
    return 0
  fi
  if root=$(workspace_tickets_root "$rr" 2>/dev/null) &&
    gen=$(workspace_generated_part "$root" 2>/dev/null); then
    val=$(printf '%s\n' "$gen" | _claude_md_field_match "$key")
    if [ -n "$val" ]; then
      _CMS_VALUE="$val"
      _CMS_SOURCE="${root%/}/CLAUDE.md"
      return 0
    fi
  fi
  [ -n "$rr" ] || return 1
  val=$(claude_md_field "$rr/CLAUDE.md" "$key" 2>/dev/null) || return 1
  _CMS_VALUE="$val"
  _CMS_SOURCE="${rr%/}/CLAUDE.md"
  return 0
}

claude_md_setting() {
  local rc=0
  _claude_md_setting_find "${1:-}" "${2:-${REPOS_ROOT:-}}" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s\n' "$_CMS_VALUE"
}

claude_md_setting_source() {
  local rc=0
  _claude_md_setting_find "${1:-}" "${2:-${REPOS_ROOT:-}}" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  printf '%s\n' "$_CMS_SOURCE"
}
