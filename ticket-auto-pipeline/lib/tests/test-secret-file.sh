#!/usr/bin/env bash
# test-secret-file.sh — a secret read from a file on a host with two Linux
# users (two-user-split P7): claude-md-field.sh's secret_file_text and
# claude_md_secret_field, and their two callers, linear-api.sh's `.env`
# lookup and playwright-scrub.sh's CLAUDE.md lookup.
#
# The deployment file's path and the reader's user id are shell variables of
# claude-md-field.sh. A case sets them after sourcing, or runs a
# copy of the lib folder whose assignments name a scratch file, so no case
# needs root and none reads /etc. Fake credentials only.
#
# Who reads: the worker is the user the deployment file names
# (`worker_uid`); every other process is control. $DEPLOY names another user,
# so the test's own process is control there; $DEPLOY_W names the test's
# user, so it is the worker.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
unset UAT_TEST_PASSWORD REPOS_ROOT LINEAR_API_KEY

PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

FAKE_PW='Fake-Pw-1234!'
FAKE_KEY='fake_lin_key_0001'
DEPLOY="$WORK/deployment.json"
NOFILE="$WORK/no-such-deployment.json"
DEPLOY_W="$WORK/deployment-worker.json"
OTHER_UID=$(($(id -u) + 4242))
_deploy() {
  printf '{"version": 1, "two_user": true, "worker_uid": %s}\n' "$(($(id -u) + 1))" >"$DEPLOY"
  printf '{"version": 1, "two_user": true, "worker_uid": %s}\n' "$(id -u)" >"$DEPLOY_W"
}
_deploy

# A lib folder whose claude-md-field.sh names deployment file $2 and user $3.
_lib_copy() {
  local dest="$1" deploy="$2" uid="$3"
  mkdir -p "$dest"
  cp "$LIB_DIR"/*.sh "$dest"/
  sed -i \
    -e "s|^_SECRET_FILE_DEPLOYMENT=.*|_SECRET_FILE_DEPLOYMENT=\"$deploy\"|" \
    -e "s|^_SECRET_FILE_UID=.*|_SECRET_FILE_UID=\"$uid\"|" \
    "$dest/claude-md-field.sh"
  grep -q "^_SECRET_FILE_DEPLOYMENT=\"$deploy\"\$" "$dest/claude-md-field.sh"
}

_project() {
  local d="$1"
  mkdir -p "$d/.playwright-mcp"
  printf 'UAT_TEST_PASSWORD: `%s`\n' "$FAKE_PW" >"$d/CLAUDE.md"
  printf 'LINEAR_API_KEY="%s"\n' "$FAKE_KEY" >"$d/.env"
  # Control reads its own file only with no group or other write bit.
  chmod 640 "$d/CLAUDE.md" "$d/.env"
  printf -- '- paragraph [ref=e11]: Your secret was %s\n' "$FAKE_PW" >"$d/.playwright-mcp/page-1.yml"
}

# 1. The two assignments are literal and unconditional: the environment
#    cannot name another deployment file or another user.
t_no_environment_seam() {
  grep -qx '_SECRET_FILE_DEPLOYMENT="/etc/fleet-controller/deployment.json"' "$LIB_DIR/claude-md-field.sh" &&
    grep -qx '_SECRET_FILE_UID=""' "$LIB_DIR/claude-md-field.sh" || return 1
  local out
  out=$(_SECRET_FILE_DEPLOYMENT="$WORK/x" _SECRET_FILE_UID=7 bash -c '
    source "$1"; printf "%s|%s" "$_SECRET_FILE_DEPLOYMENT" "$_SECRET_FILE_UID"' _ "$LIB_DIR/claude-md-field.sh")
  [ "$out" = "/etc/fleet-controller/deployment.json|" ]
}

# 2. No deployment file: both functions answer as plain cat and
#    claude_md_field, whoever owns the file, and print nothing on stderr.
t_no_file_unchanged() {
  local d="$WORK/t2" out
  _project "$d"
  out=$(bash -c '
    source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; _SECRET_FILE_UID="$3"; cd "$4"
    printf "%s|%s|%s" "$(secret_file_text .env)" \
      "$(claude_md_secret_field ./CLAUDE.md UAT_TEST_PASSWORD)" \
      "$(claude_md_field ./CLAUDE.md UAT_TEST_PASSWORD)"
  ' _ "$LIB_DIR/claude-md-field.sh" "$NOFILE" "$OTHER_UID" "$d" 2>"$WORK/t2.err") || return 1
  [ "$out" = "LINEAR_API_KEY=\"$FAKE_KEY\"|$FAKE_PW|$FAKE_PW" ] && [ ! -s "$WORK/t2.err" ]
}

# 3. Deployment file present, a file only the reader can write: read, by
#    control (also with a file that names no worker) and by the worker.
t_two_user_own_file() {
  local d="$WORK/t3" out dep
  _project "$d"
  chmod 600 "$d/.env" "$d/CLAUDE.md"
  _deploy
  : >"$WORK/empty.json"
  for dep in "$DEPLOY" "$WORK/empty.json" "$DEPLOY_W"; do
    out=$(bash -c '
      source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; cd "$3"
      printf "%s|%s" "$(secret_file_text .env)" "$(claude_md_secret_field ./CLAUDE.md UAT_TEST_PASSWORD)"
    ' _ "$LIB_DIR/claude-md-field.sh" "$dep" "$d" 2>"$WORK/t3.err") || return 1
    [ "$out" = "LINEAR_API_KEY=\"$FAKE_KEY\"|$FAKE_PW" ] && [ ! -s "$WORK/t3.err" ] || return 1
  done
}

# 4. Deployment file present, a file of another user: refused, one stderr
#    line each that names the file and never the value. A dangling link as
#    the deployment file counts as present.
t_two_user_other_owner() {
  local d="$WORK/t4" out link="$WORK/dangling.json"
  _project "$d"
  ln -sf "$WORK/nowhere" "$link"
  _deploy
  for dep in "$DEPLOY" "$link"; do
    out=$(bash -c '
      source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; _SECRET_FILE_UID="$3"; cd "$4"
      a=$(secret_file_text .env) && exit 9
      b=$(claude_md_secret_field ./CLAUDE.md UAT_TEST_PASSWORD) && exit 9
      printf "[%s|%s]" "$a" "$b"
    ' _ "$LIB_DIR/claude-md-field.sh" "$dep" "$OTHER_UID" "$d" 2>"$WORK/t4.err") || return 1
    [ "$out" = "[|]" ] || return 1
    [ "$(grep -c '^secret-file: ' "$WORK/t4.err")" = 2 ] || return 1
    grep -qF 'two-user deployment' "$WORK/t4.err" || return 1
    if grep -qF -e "$FAKE_PW" -e "$FAKE_KEY" "$WORK/t4.err"; then return 1; fi
  done
}

# 5. A file of root is read only with no group or other write bit. Uses
#    files the host has; skipped where none fits.
t_two_user_root_file() {
  local f out
  _deploy
  for f in /etc/hostname /etc/passwd /etc/os-release; do
    [ -f "$f" ] && [ ! -L "$f" ] && [ -r "$f" ] || continue
    [ "$(stat -c '%u' "$f" 2>/dev/null)" = "0" ] || continue
    [ $((8#$(stat -c '%a' "$f") & 8#22)) -eq 0 ] || continue
    out=$(bash -c 'source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; _SECRET_FILE_UID="$3"
      secret_file_text "$4" | cmp -s - "$4"' _ "$LIB_DIR/claude-md-field.sh" "$DEPLOY" "$OTHER_UID" "$f") || return 1
    return 0
  done
  echo "  (skipped: no root-owned plain file found)"
  return 0
}

# 6. Not a regular file, a missing file, an unreadable file: nothing read.
t_two_user_odd_files() {
  local d="$WORK/t6"
  mkdir -p "$d/dir"
  _deploy
  bash -c '
    source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; cd "$3"
    secret_file_text ./dir && exit 1
    secret_file_text ./missing && exit 1
    claude_md_secret_field ./missing KEY && exit 1
    claude_md_secret_field ./dir KEY && exit 1
    exit 0
  ' _ "$LIB_DIR/claude-md-field.sh" "$DEPLOY" "$d" 2>/dev/null
}

# 7. The judged file is the read file: a link to another user's file is
#    judged by its target (here: this user's own, so it is read; with the
#    other user id it is refused), and no descriptor stays open.
t_two_user_link_and_descriptors() {
  local d="$WORK/t7" out
  _project "$d"
  ln -s "$d/.env" "$d/link.env"
  _deploy
  out=$(bash -c '
    source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; cd "$3"
    before=$(ls /proc/$$/fd | wc -l)
    secret_file_text ./link.env >/dev/null || exit 1
    claude_md_secret_field ./CLAUDE.md UAT_TEST_PASSWORD >/dev/null || exit 1
    _SECRET_FILE_UID="$4"
    secret_file_text ./link.env >/dev/null 2>&1 && exit 1
    after=$(ls /proc/$$/fd | wc -l)
    [ "$before" = "$after" ] && echo same
  ' _ "$LIB_DIR/claude-md-field.sh" "$DEPLOY" "$d" "$OTHER_UID") || return 1
  [ "$out" = "same" ]
}

# 8. linear-api.sh: the `.env` key, by mode and owner.
_linear_key() { # <lib dir> <project dir>
  (
    cd "$2"
    unset LINEAR_API_KEY
    bash -c 'source "$1/linear-api.sh"; check_api_key; printf "%s" "$LINEAR_API_KEY"' _ "$1"
  )
}
t_linear_api() {
  local d="$WORK/t8/proj/a/b" out rc
  _project "$WORK/t8/proj"
  mkdir -p "$d"
  _deploy
  _lib_copy "$WORK/t8/lib-nofile" "$NOFILE" "$OTHER_UID" || return 1
  _lib_copy "$WORK/t8/lib-own" "$DEPLOY" "" || return 1
  _lib_copy "$WORK/t8/lib-other" "$DEPLOY" "$OTHER_UID" || return 1
  # The real lib on this host (no deployment file is assumed for the suite).
  if [ ! -e /etc/fleet-controller/deployment.json ]; then
    out=$(_linear_key "$LIB_DIR" "$d") || return 1
    [ "$out" = "$FAKE_KEY" ] || return 1
  fi
  out=$(_linear_key "$WORK/t8/lib-nofile" "$d") || return 1
  [ "$out" = "$FAKE_KEY" ] || return 1
  out=$(_linear_key "$WORK/t8/lib-own" "$d") || return 1
  [ "$out" = "$FAKE_KEY" ] || return 1
  rc=0
  out=$(_linear_key "$WORK/t8/lib-other" "$d" 2>"$WORK/t8.err") || rc=$?
  [ "$rc" = 4 ] && [ -z "$out" ] || return 1
  grep -q '^secret-file: ' "$WORK/t8.err" && grep -qF 'LINEAR_API_KEY not set' "$WORK/t8.err" || return 1
  if grep -qF "$FAKE_KEY" "$WORK/t8.err"; then return 1; fi
  return 0
}

# 9. linear-api.sh with a deployment file and no secret_file_text loaded
#    reads no file (fail closed).
t_linear_api_no_reader() {
  local d="$WORK/t9" out
  _project "$d"
  _deploy
  out=$(cd "$d" && bash -c '
    source "$1/linear-api.sh"
    unset -f secret_file_text
    secret_file_two_user() { return 0; }
    _linear_dotenv_line ./.env
  ' _ "$LIB_DIR") || return 1
  [ -z "$out" ]
}

# 10. playwright-scrub.sh: the CLAUDE.md password is used for the literal
#     redaction only from a file the rule accepts.
_scrub() { (cd "$2" && bash "$1/playwright-scrub.sh"); }
t_playwright_scrub() {
  local out
  _deploy
  _lib_copy "$WORK/t10/lib-nofile" "$NOFILE" "$OTHER_UID" || return 1
  _lib_copy "$WORK/t10/lib-own" "$DEPLOY" "" || return 1
  _lib_copy "$WORK/t10/lib-other" "$DEPLOY" "$OTHER_UID" || return 1
  for lib in lib-nofile lib-own; do
    _project "$WORK/t10/$lib-p"
    out=$(_scrub "$WORK/t10/$lib" "$WORK/t10/$lib-p" 2>"$WORK/t10.err") || return 1
    [ "$out" = "PLAYWRIGHT_SCRUB files=1 redacted=1" ] || return 1
    [ ! -s "$WORK/t10.err" ] || return 1
    if grep -qF "$FAKE_PW" "$WORK/t10/$lib-p/.playwright-mcp/page-1.yml"; then return 1; fi
  done
  _project "$WORK/t10/other-p"
  out=$(_scrub "$WORK/t10/lib-other" "$WORK/t10/other-p" 2>"$WORK/t10.err") || return 1
  [ "$out" = "PLAYWRIGHT_SCRUB files=1 redacted=0" ] || return 1
  grep -q '^secret-file: ./CLAUDE.md ' "$WORK/t10.err" || return 1
  if grep -qF "$FAKE_PW" "$WORK/t10.err"; then return 1; fi
  # The environment still gives the password, whoever owns the file.
  out=$(cd "$WORK/t10/other-p" && UAT_TEST_PASSWORD="$FAKE_PW" bash "$WORK/t10/lib-other/playwright-scrub.sh" 2>/dev/null) || return 1
  [ "$out" = "PLAYWRIGHT_SCRUB files=1 redacted=1" ]
}

# 11. Control's own file with a write bit for its group or for others is
#     refused, its own group included (found in review, twice). Control's
#     ordinary workspace files are group-writable, and the worker can give
#     one the name `.env` or `CLAUDE.md`, by a rename or a hard link, and
#     write into it. On a file with an access control list the group bit is
#     the list's mask, so the owner's own group says nothing. The worker
#     itself still reads its own file, whatever its mode.
_read_both() { # <deployment> <dir> — prints "<.env text>|<password>"
  bash -c '
    source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; cd "$3"
    printf "%s|%s" "$(secret_file_text .env)" "$(claude_md_secret_field ./CLAUDE.md UAT_TEST_PASSWORD)"
  ' _ "$LIB_DIR/claude-md-field.sh" "$1" "$2"
}
t_control_refuses_a_shared_file() {
  local d="$WORK/t11" out want m
  _project "$d"
  _deploy
  want="LINEAR_API_KEY=\"$FAKE_KEY\"|$FAKE_PW"
  # A hard link to an ordinary file of the reader, written through the link.
  : >"$d/ctl.txt"
  : >"$d/ctl2.txt"
  rm "$d/.env" "$d/CLAUDE.md"
  ln "$d/ctl.txt" "$d/.env"
  ln "$d/ctl2.txt" "$d/CLAUDE.md"
  printf 'LINEAR_API_KEY="%s"\n' "$FAKE_KEY" >"$d/.env"
  printf 'UAT_TEST_PASSWORD: `%s`\n' "$FAKE_PW" >"$d/CLAUDE.md"
  # A write bit for the group (the reader's own group here) or for others.
  for m in 660 620 664 606 666; do
    chmod "$m" "$d/ctl.txt" "$d/ctl2.txt"
    out=$(_read_both "$DEPLOY" "$d" 2>"$WORK/t11.err") || return 1
    [ "$out" = "|" ] || return 1
    [ "$(grep -c '^secret-file: .* with no write bit for its group or for others (chmod g-w,o-w a file of your own); not read (two-user deployment)$' "$WORK/t11.err")" = 2 ] || return 1
    if grep -qF -e "$FAKE_PW" -e "$FAKE_KEY" "$WORK/t11.err"; then return 1; fi
    # The worker reads its own file with the same mode.
    out=$(_read_both "$DEPLOY_W" "$d" 2>"$WORK/t11.err") || return 1
    [ "$out" = "$want" ] && [ ! -s "$WORK/t11.err" ] || return 1
    # No deployment file: nothing is judged.
    out=$(_read_both "$NOFILE" "$d" 2>"$WORK/t11.err") || return 1
    [ "$out" = "$want" ] && [ ! -s "$WORK/t11.err" ] || return 1
  done
  # No group or other write: read.
  for m in 640 600 644 400; do
    chmod "$m" "$d/ctl.txt" "$d/ctl2.txt"
    out=$(_read_both "$DEPLOY" "$d" 2>"$WORK/t11.err") || return 1
    [ "$out" = "$want" ] && [ ! -s "$WORK/t11.err" ] || return 1
  done
}

# 12. The same through linear-api.sh: the key in a 0660 file is not taken by
#     control; 0640 is; the worker takes its own 0660 file.
t_linear_api_shared_file() {
  local d="$WORK/t12/proj" out rc=0
  _project "$d"
  _deploy
  _lib_copy "$WORK/t12/lib-control" "$DEPLOY" "" || return 1
  _lib_copy "$WORK/t12/lib-worker" "$DEPLOY_W" "" || return 1
  out=$(_linear_key "$WORK/t12/lib-control" "$d") || return 1
  [ "$out" = "$FAKE_KEY" ] || return 1
  chmod 660 "$d/.env"
  out=$(_linear_key "$WORK/t12/lib-worker" "$d") || return 1
  [ "$out" = "$FAKE_KEY" ] || return 1
  out=$(_linear_key "$WORK/t12/lib-control" "$d" 2>"$WORK/t12.err") || rc=$?
  [ "$rc" = 4 ] && [ -z "$out" ] || return 1
  grep -q '^secret-file: .*chmod g-w' "$WORK/t12.err" || return 1
  if grep -qF "$FAKE_KEY" "$WORK/t12.err"; then return 1; fi
  return 0
}

# 13. A named pipe in the file's place never holds the reader (found in
#     review: the file was swapped after the regular-file test). The reader
#     opens without waiting and refuses what is not a regular file.
t_a_pipe_does_not_hold_the_reader() {
  local d="$WORK/t13" rc=0 reader
  mkdir -p "$d"
  mkfifo "$d/.env"
  _deploy
  # The reader itself, as if the swap had just happened.
  reader=$(bash -c 'source "$1"; printf "%s" "$_SECRET_FILE_READER"' _ "$LIB_DIR/claude-md-field.sh")
  timeout 20 python3 -I -c "$reader" "$d/.env" "$DEPLOY" "" >"$WORK/t13.out" 2>"$WORK/t13.err" || rc=$?
  [ "$rc" = 1 ] && [ ! -s "$WORK/t13.out" ] || return 1
  grep -q '^secret-file: .* is not a regular file' "$WORK/t13.err" || return 1
  # And through both functions.
  rc=0
  timeout 20 bash -c '
    source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; cd "$3"
    secret_file_text .env && exit 9
    claude_md_secret_field .env KEY && exit 9
    exit 0
  ' _ "$LIB_DIR/claude-md-field.sh" "$DEPLOY" "$d" 2>/dev/null || rc=$?
  [ "$rc" = 0 ]
}

# 14. A file over 4 MiB is not a secret file: refused, nothing printed.
t_a_huge_file_is_refused() {
  local d="$WORK/t14" out
  mkdir -p "$d"
  _deploy
  truncate -s 5M "$d/.env"
  chmod 600 "$d/.env"
  out=$(bash -c 'source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; secret_file_text "$3" | wc -c' _ \
    "$LIB_DIR/claude-md-field.sh" "$DEPLOY" "$d/.env" 2>/dev/null) || return 1
  [ "$(printf '%s' "$out" | tr -d ' ')" = 0 ]
}

# 15. The one regex: claude_md_field and the secret reader give the same
#     value for every form of the grammar.
t_one_grammar() {
  local d="$WORK/t15" out line
  mkdir -p "$d"
  _deploy
  while IFS= read -r line; do
    printf 'OTHER: x\n%s\nKEY: second\n' "$line" >"$d/CLAUDE.md"
    chmod 600 "$d/CLAUDE.md"
    out=$(bash -c 'source "$1"; a=$(claude_md_field "$3" KEY) || a="<none>"
      _SECRET_FILE_DEPLOYMENT="$2"; b=$(claude_md_secret_field "$3" KEY) || b="<none>"
      printf "%s|%s" "$a" "$b"' _ "$LIB_DIR/claude-md-field.sh" "$DEPLOY" "$d/CLAUDE.md") || return 1
    [ "${out%%|*}" = "${out#*|}" ] && [ "${out%%|*}" != "<none>" ] || return 1
  done <<'EOF'
KEY = a value with spaces
KEY: `ticked`
`KEY` = `ticked both`
KEY=tight   
EOF
  printf 'NOKEY: x\n' >"$d/CLAUDE.md"
  out=$(bash -c 'source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; claude_md_secret_field "$3" KEY; echo "rc=$?"' _ \
    "$LIB_DIR/claude-md-field.sh" "$DEPLOY" "$d/CLAUDE.md") || return 1
  [ "$out" = "rc=1" ]
}

# 16. A large accepted file whose reader stops early (grep -m1 closes the
#     pipe): the value is right and nothing is printed on stderr.
t_a_closed_pipe_is_quiet() {
  local d="$WORK/t16/a/b" out
  mkdir -p "$d"
  _deploy
  {
    printf 'LINEAR_API_KEY="%s"\n' "$FAKE_KEY"
    head -c 3000000 /dev/zero | tr '\0' 'x' | fold -w 100
  } >"$WORK/t16/.env"
  chmod 600 "$WORK/t16/.env"
  out=$(bash -c 'source "$1"; _SECRET_FILE_DEPLOYMENT="$2"
    secret_file_text "$3" | grep -m1 "^LINEAR_API_KEY="' _ \
    "$LIB_DIR/claude-md-field.sh" "$DEPLOY" "$WORK/t16/.env" 2>"$WORK/t16.err") || return 1
  [ "$out" = "LINEAR_API_KEY=\"$FAKE_KEY\"" ] && [ ! -s "$WORK/t16.err" ] || return 1
  _lib_copy "$WORK/t16/lib" "$DEPLOY" "" || return 1
  out=$(_linear_key "$WORK/t16/lib" "$d" 2>"$WORK/t16.err") || return 1
  [ "$out" = "$FAKE_KEY" ] && [ ! -s "$WORK/t16.err" ]
}

# 17. Who the worker is: a deployment file the worker's id cannot be read
#     from with certainty gives control's rule (a 0660 file is refused).
t_worker_uid_reading() {
  local d="$WORK/t17" me text
  me=$(id -u)
  mkdir -p "$d"
  printf 'K=v\n' >"$d/.env"
  chmod 660 "$d/.env"
  _reads() { # <deployment text as a printf format>
    # shellcheck disable=SC2059
    printf "$1" "$me" >"$d/deployment.json"
    bash -c 'source "$1"; _SECRET_FILE_DEPLOYMENT="$2"; secret_file_text "$3"' _ \
      "$LIB_DIR/claude-md-field.sh" "$d/deployment.json" "$d/.env" 2>/dev/null
  }
  for text in '{"worker_uid": %s}' '{\n"worker_uid"\t: %s ,"a":1}'; do
    [ "$(_reads "$text")" = "K=v" ] || return 1
  done
  for text in '{"worker_uid": %s, "worker_uid": 7}' '{"note": "worker_uid", "worker_uid": %s}' \
    '{"worker_uid": "%s"}' '{"worker_uid": %s.5}' '{"worker_uid": 0%s}' '{"worker_uid": %s' \
    '{"worker_uid": %s, "x": "\000"}' ''; do
    [ -z "$(_reads "$text")" ] || return 1
  done
}

_run "the deployment file and user id are not read from the environment" t_no_environment_seam
_run "no deployment file: plain cat and claude_md_field, no stderr" t_no_file_unchanged
_run "two users: the reader's own file is read" t_two_user_own_file
_run "two users: another user's file is refused, value never printed" t_two_user_other_owner
_run "two users: a root file with no group or other write is read" t_two_user_root_file
_run "two users: a folder, a missing file: nothing read" t_two_user_odd_files
_run "two users: a link is judged by its target; no descriptor left open" t_two_user_link_and_descriptors
_run "linear-api.sh .env key: no file, own file, another user's file" t_linear_api
_run "linear-api.sh reads no file when the reader is not loaded" t_linear_api_no_reader
_run "playwright-scrub.sh CLAUDE.md password: no file, own, another user's" t_playwright_scrub

_run "control refuses its own file with a group or other write bit; 0640 and 0600 are read" t_control_refuses_a_shared_file
_run "linear-api.sh takes no key from a 0660 file as control" t_linear_api_shared_file
_run "a named pipe in the file's place does not hold the reader" t_a_pipe_does_not_hold_the_reader
_run "a file over 4 MiB is refused" t_a_huge_file_is_refused
_run "the secret reader and claude_md_field share one grammar" t_one_grammar
_run "a reader that stops early gets its value and no error text" t_a_closed_pipe_is_quiet
_run "a deployment file with no certain worker gives control's rule" t_worker_uid_reading

echo "test-secret-file: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
