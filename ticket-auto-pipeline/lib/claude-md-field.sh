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
#   Prints the generated part of <tickets_root>/CLAUDE.md (the bytes before
#   the marker line) and returns 0 when the file is a generated file:
#   a regular file, not a link, at most 1 MiB, holding the marker prefix on
#   exactly one line, that line matching the anchored marker pattern (the
#   draft 2 form without `template=` included), and its `text=` value equal to
#   the sha256 of the bytes before it. Outside a deployment a file without the
#   marker prefix is grepped once and never hashed. The file is read once, by
#   one `python3 -I` reader, through wz_view's name for it: no link followed
#   at the name, non-blocking, at most 1 MiB. In a managed deployment control's
#   record is checked first ($FLEET_WORKER_EXCHANGE_DIR/
#   workspace-claude-md.json: a regular file of root or of control's user,
#   wz_control_uid, with no group or other write bit, holding `gen_sha256`);
#   with no valid record the tickets file is not opened at all, and with one
#   the generated part counts only when its sha256 equals it. Returns 1 with
#   no output otherwise.
#
# A marker's hash is not authentication: outside managed a worker that can
# write the tickets file can write a matching marker, as it can write
# $REPOS_ROOT/CLAUDE.md today.
#
# Loading. log-dir.sh (and through it worker-zone.sh) is sourced only when a
# generated file may be there: on a host without a deployment file, only after
# a plain look finds the marker prefix in the tickets root's CLAUDE.md. A
# caller that runs these functions outside a subshell then has log-dir.sh's
# functions and worker-zone.sh's `_WZ_*` globals in its own shell.

_WCM_MARK='<!-- workspace-claude-md END'

# The tickets file reader: <path> <1: refuse a link at the name> <record hash
# or "">. Prints the generated part and exits 0, or exits 1 with no output.
# shellcheck disable=SC2016
_WCM_READER='
import hashlib, os, re, stat, sys
path, nofollow, record = sys.argv[1:4]
limit = 1048576
mark = b"<!-- workspace-claude-md END"
pattern = re.compile(rb"<!-- workspace-claude-md END inputs=[0-9a-f]{64}( template=[0-9a-f]{64})? text=([0-9a-f]{64}) -->")
flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY | os.O_CLOEXEC
if nofollow == "1":
    flags |= os.O_NOFOLLOW
try:
    fd = os.open(path, flags)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
        sys.exit(1)
    data = b""
    while len(data) <= limit:
        part = os.read(fd, 65536)
        if not part:
            break
        data += part
except OSError:
    sys.exit(1)
if len(data) > limit:
    sys.exit(1)
lines = data.split(b"\n")
hits = [i for i, line in enumerate(lines) if mark in line]
if len(hits) != 1:
    sys.exit(1)
found = pattern.fullmatch(lines[hits[0]])
if not found:
    sys.exit(1)
offset = sum(len(line) + 1 for line in lines[:hits[0]])
part = data[:offset]
digest = hashlib.sha256(part).hexdigest()
if digest != found.group(2).decode("ascii") or (record and digest != record):
    sys.exit(1)
try:
    while part:
        part = part[os.write(1, part):]
except OSError:
    pass
'

# The record reader: <path> <control uid>. Prints gen_sha256 and exits 0, or
# exits 1 with no output.
# shellcheck disable=SC2016
_WCM_RECORD_READER='
import os, re, stat, sys
path, uid = sys.argv[1:3]
try:
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY | os.O_CLOEXEC | os.O_NOFOLLOW)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_size > 65536:
        sys.exit(1)
    if info.st_uid not in (0, int(uid)) or info.st_mode & 0o022:
        sys.exit(1)
    data = os.read(fd, 65537)
except (OSError, ValueError):
    sys.exit(1)
hit = re.search(rb"\"gen_sha256\"\s*:\s*\"([0-9a-f]{64})\"", data)
if not hit:
    sys.exit(1)
print(hit.group(1).decode("ascii"))
'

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

# _wcm_may_have <repos_root> — rc 1 when a plain look, with nothing loaded,
# shows no generated file can be found: on a host without a deployment file,
# the tickets root (as workspace_tickets_root finds it) has no regular
# CLAUDE.md holding the marker prefix. rc 0 otherwise, and always on a host
# with a deployment file (there only the hardened path looks).
_wcm_may_have() {
  local rr="$1" root="" anchor="" line=""
  secret_file_two_user && return 0
  case "${FLEETD_WORKSPACE:-}" in
  /*) root="${FLEETD_WORKSPACE%/}" ;;
  *)
    [ -z "${FLEET_CONTROL_STATE_DIR:-}" ] && [ -z "${FLEETD_SCAN:-}" ] || return 1
    [ -n "$rr" ] || return 1
    anchor="${rr%/}/.ticket-auto/log-dir"
    [ -f "$anchor" ] || return 1
    IFS= read -r line <"$anchor" 2>/dev/null || [ -n "$line" ] || return 1
    line="${line%/}"
    case "$line" in /*/logs) root="${line%/logs}" ;; *) return 1 ;; esac
    ;;
  esac
  [ ! -L "$root/CLAUDE.md" ] && [ -f "$root/CLAUDE.md" ] || return 1
  grep -qF -- "$_WCM_MARK" "$root/CLAUDE.md" 2>/dev/null
}

# _wcm_managed — rc 0 when the generated part needs control's record: a
# deployment file is there and worker-zone.sh says managed, or cannot say.
_wcm_managed() {
  secret_file_two_user || return 1
  _wcm_load_log_dir || return 0
  declare -f wz_managed >/dev/null 2>&1 || return 0
  wz_managed 2>/dev/null
}

# _wcm_control_record — gen_sha256 of control's record, or rc 1. The record
# must be a regular file of root or of control's user (wz_control_uid) with
# no group or other write bit; with no known control user it is refused.
_wcm_control_record() {
  local dir="${FLEET_WORKER_EXCHANGE_DIR:-}" uid=""
  case "$dir" in /*) ;; *) return 1 ;; esac
  _wcm_load_log_dir || return 1
  declare -f wz_control_uid >/dev/null 2>&1 || return 1
  uid=$(wz_control_uid 2>/dev/null) || return 1
  [[ "$uid" =~ ^[0-9]+$ ]] || return 1
  python3 -I -c "$_WCM_RECORD_READER" "${dir%/}/workspace-claude-md.json" "$uid" 2>/dev/null
}

workspace_generated_part() {
  local root="${1:-}" file record="" nofollow=1
  [ -n "$root" ] || root=$(workspace_tickets_root 2>/dev/null) || return 1
  file="${root%/}/CLAUDE.md"
  if _wcm_managed; then
    # Control's record first: without one the worker's file is not opened.
    record=$(_wcm_control_record) || return 1
    [ -n "$record" ] || return 1
  elif ! secret_file_two_user; then
    [ ! -L "$file" ] && [ -f "$file" ] || return 1
    grep -qF -- "$_WCM_MARK" "$file" 2>/dev/null || return 1
  fi
  _wcm_load_log_dir || return 1
  declare -f wz_view >/dev/null 2>&1 || return 1
  wz_view "$file" 2>/dev/null || return 1
  # wz_view's own name for a checked descriptor is a link by nature.
  [ "$_WZ_PATH" = "$file" ] || nofollow=0
  python3 -I -c "$_WCM_READER" "$_WZ_PATH" "$nofollow" "$record" 2>/dev/null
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
  if _wcm_may_have "$rr" &&
    root=$(workspace_tickets_root "$rr" 2>/dev/null) &&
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
