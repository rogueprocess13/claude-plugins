#!/usr/bin/env bash
# test-ticket-tmp.sh — lib/ticket-tmp.sh and lib/ticket-env.sh (GitHub #619).
#
# Covers:
#   1. ticket_tmp_dir creates the scratch dir 0700 and prints it.
#   2. It refuses a pre-existing dir that is group/other accessible, a
#      symlink, or not a directory — and prints nothing.
#   3. The uid default is /tmp/ticket-auto-$EUID (fleetd parity lives in
#      fleet-controller/fleetd/tests/test_phase_dispatch.py).
#   4. ticket_tmp_path validates the ticket id; the CLI mirrors both forms.
#   5. ticket_tmp_trusted: regular, not a symlink, ours, not g/o writable.
#   6. ticket_tmp_peek never creates the dir.
#   7. ticket-env.sh sources a trusted env file, skips an untrusted one with
#      a warning, is silent on a missing one, and returns 0 under set -e.
#   8. A hook ignores a spawn-meta LOG_FILE that is not a *-pipeline.log.
#   9. The shared accept and refuse table (fixtures/ticket-tmp-cases.tsv):
#      the rule with neither owner setting, the named owner and group rule
#      (TICKET_TMP_OWNER_UID, TICKET_TMP_GROUP_GID), and ticket_tmp_trusted.
#      fleet-controller/fleetd/tests/test_scratch_dir_cases.py runs the "dir"
#      rows against fleetd. Rows that need another Linux user are skipped
#      with the reason "second user, Phase 6".
#
# Run: bash ticket-auto-pipeline/lib/tests/test-ticket-tmp.sh

set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${TEST_DIR}/.." && pwd)"
TT="$LIB_DIR/ticket-tmp.sh"
TENV="$LIB_DIR/ticket-env.sh"
HOOK="$LIB_DIR/../hooks/agent-activity.sh"

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}
expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP="$(mktemp -d)"
cleanup() {
  chmod -R u+rwx "$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
run_tt() { # $1=override, rest=args; prints "rc:stdout"
  local rc=0 out d="$1"
  shift
  out=$(TICKET_TMP_DIR="$d" bash "$TT" "$@" 2>/dev/null) || rc=$?
  printf '%s:%s' "$rc" "$out"
}

# ── 1. Creation ──────────────────────────────────────────────────────────────
expect "1a: missing dir is created and printed" "0:$TMP/s1" "$(run_tt "$TMP/s1")"
expect "1b: created 0700 (umask 002)" "700" "$(umask 002 && TICKET_TMP_DIR="$TMP/s1b" bash "$TT" >/dev/null && mode_of "$TMP/s1b")"
expect "1c: an existing 0700 dir is accepted" "0:$TMP/s1" "$(run_tt "$TMP/s1")"

# ── 2. Refusals ──────────────────────────────────────────────────────────────
mkdir -m 755 "$TMP/s2a"
chmod 755 "$TMP/s2a"
expect "2a: group/other-readable dir refused" "1:" "$(run_tt "$TMP/s2a")"
mkdir "$TMP/s2b"
chmod 777 "$TMP/s2b"
expect "2b: world-writable dir refused" "1:" "$(run_tt "$TMP/s2b")"
ln -s "$TMP/s1" "$TMP/s2c"
expect "2c: symlink to a good dir refused" "1:" "$(run_tt "$TMP/s2c")"
: >"$TMP/s2d"
expect "2d: a plain file refused" "1:" "$(run_tt "$TMP/s2d")"
err=$(TICKET_TMP_DIR="$TMP/s2b" bash "$TT" 2>&1 >/dev/null || true)
case "$err" in
*"refusing scratch dir"*) pass "2e: refusal warns on stderr" ;;
*) fail "2e: refusal warns on stderr" "stderr was '$err'" ;;
esac
# A foreign owner cannot be created without root; the -O branch is the same
# test as the symlink/file branch, and fleetd's parity test covers st_uid.

# ── 3. Default ───────────────────────────────────────────────────────────────
out=$(env -u TICKET_TMP_DIR bash -c 'source "$1"; d=$(ticket_tmp_dir 2>/dev/null) || d=REFUSED; printf %s "$d"' _ "$TT")
case "$out" in
"/tmp/ticket-auto-$EUID" | REFUSED) pass "3a: default is /tmp/ticket-auto-\$EUID ($out)" ;;
*) fail "3a: default" "got '$out'" ;;
esac
expect "3b: empty override means the default" "$(env -u TICKET_TMP_DIR bash "$TT" 2>/dev/null || true)" "$(TICKET_TMP_DIR="" bash "$TT" 2>/dev/null || true)"

# ── 4. Paths and ids ─────────────────────────────────────────────────────────
expect "4a: CLI file path" "0:$TMP/s1/ticket-auto-ABC-12-env.sh" "$(run_tt "$TMP/s1" ABC-12 env.sh)"
expect "4b: traversal id refused" "1:" "$(run_tt "$TMP/s1" "../x" env.sh)"
expect "4c: id with a slash refused" "1:" "$(run_tt "$TMP/s1" "a/b" env.sh)"
expect "4d: id with a space refused" "1:" "$(run_tt "$TMP/s1" "a b" env.sh)"
expect "4e: empty id refused" "1:" "$(run_tt "$TMP/s1" "" env.sh)"
expect "4f: path in a refused dir refused" "1:" "$(run_tt "$TMP/s2b" ABC-12 env.sh)"

# ── 5. ticket_tmp_trusted ────────────────────────────────────────────────────
(
  # shellcheck source=../ticket-tmp.sh
  source "$TT"
  f="$TMP/s1/ok"
  : >"$f"
  chmod 600 "$f"
  ticket_tmp_trusted "$f" && echo ok600
  chmod 644 "$f"
  ticket_tmp_trusted "$f" && echo ok644
  chmod 664 "$f"
  ticket_tmp_trusted "$f" || echo no664
  chmod 602 "$f"
  ticket_tmp_trusted "$f" || echo no602
  chmod 600 "$f"
  ln -s "$f" "$TMP/s1/lnk"
  ticket_tmp_trusted "$TMP/s1/lnk" || echo nolink
  ticket_tmp_trusted "$TMP/s1" || echo nodir
  ticket_tmp_trusted "$TMP/s1/missing" || echo nomissing
) >"$TMP/t5.out"
expect "5: trusted verdicts" "ok600 ok644 no664 no602 nolink nodir nomissing" "$(tr '\n' ' ' <"$TMP/t5.out" | sed 's/ $//')"

# ── 6. peek never creates ────────────────────────────────────────────────────
rc=0
TICKET_TMP_DIR="$TMP/s6" bash -c 'source "$1"; ticket_tmp_peek' _ "$TT" || rc=$?
expect "6a: peek on a missing dir fails" "1" "$rc"
if [ ! -e "$TMP/s6" ]; then pass "6b: peek did not create the dir"; else fail "6b: peek created the dir" "exists"; fi
expect "6c: peek resolves an existing dir" "$TMP/s1" "$(TICKET_TMP_DIR="$TMP/s1" bash -c 'source "$1"; ticket_tmp_peek && printf %s "$TICKET_TMP_RESOLVED"' _ "$TT")"

# ── 7. ticket-env.sh ─────────────────────────────────────────────────────────
S7="$TMP/s7"
mkdir -m 700 "$S7"
printf 'export REPOS_ROOT="/r7"\n' >"$S7/ticket-auto-T-7-env.sh"
chmod 600 "$S7/ticket-auto-T-7-env.sh"
expect "7a: trusted env file is sourced" "/r7" "$(TICKET_TMP_DIR="$S7" bash -c 'source "$1" T-7; printf %s "$REPOS_ROOT"' _ "$TENV")"
chmod 664 "$S7/ticket-auto-T-7-env.sh"
out=$(TICKET_TMP_DIR="$S7" bash -c 'source "$1" T-7; printf %s "${REPOS_ROOT:-unset}"' _ "$TENV" 2>"$TMP/t7.err")
expect "7b: group-writable env file is not sourced" "unset" "$out"
case "$(cat "$TMP/t7.err")" in
*"refusing untrusted env file"*) pass "7c: untrusted env file warns" ;;
*) fail "7c: untrusted env file warns" "stderr was '$(cat "$TMP/t7.err")'" ;;
esac
out=$(TICKET_TMP_DIR="$S7" bash -c 'set -e; source "$1" NOPE-1; echo after' _ "$TENV" 2>&1)
expect "7d: missing env file is silent and set -e survives" "after" "$out"
out=$(TICKET_TMP_DIR="$S7" bash -c 'set -e; source "$1" "../T-7"; echo "after:${REPOS_ROOT:-unset}"' _ "$TENV" 2>/dev/null)
expect "7e: bad id sources nothing, returns 0" "after:unset" "$out"
out=$(TICKET_TMP_DIR="$S7" bash -c 'set -e; f=$1; set --; source "$f"; echo after' _ "$TENV" 2>&1)
expect "7f: no id is a silent no-op" "after" "$out"

# 7g: a copy of ticket-env.sh with no ticket-tmp.sh beside it (the situation
# under zsh, where BASH_SOURCE is empty) falls back to CLAUDE_SKILLS_LIB.
mkdir -m 700 "$TMP/lone"
cp "$TENV" "$TMP/lone/ticket-env.sh"
chmod 600 "$S7/ticket-auto-T-7-env.sh"
expect "7g: falls back to CLAUDE_SKILLS_LIB for ticket-tmp.sh" "/r7" \
  "$(TICKET_TMP_DIR="$S7" CLAUDE_SKILLS_LIB="$LIB_DIR" bash -c 'source "$1" T-7; printf %s "$REPOS_ROOT"' _ "$TMP/lone/ticket-env.sh")"

# 7h: the same source line from zsh, when zsh is installed.
if command -v zsh >/dev/null 2>&1; then
  expect "7h: zsh sources a trusted env file" "/r7" \
    "$(TICKET_TMP_DIR="$S7" CLAUDE_SKILLS_LIB="$LIB_DIR" zsh -c 'source "$1" T-7; printf %s "$REPOS_ROOT"' _ "$TENV" 2>/dev/null)"
  chmod 664 "$S7/ticket-auto-T-7-env.sh"
  expect "7i: zsh refuses an untrusted env file" "unset" \
    "$(TICKET_TMP_DIR="$S7" CLAUDE_SKILLS_LIB="$LIB_DIR" zsh -c 'source "$1" T-7; printf %s "${REPOS_ROOT:-unset}"' _ "$TENV" 2>/dev/null)"
  chmod 600 "$S7/ticket-auto-T-7-env.sh"
else
  echo "  SKIP 7h/7i: zsh not installed"
fi

# ── 8. Hook ignores a non-pipeline-log LOG_FILE ──────────────────────────────
S8="$TMP/s8"
mkdir -m 700 "$S8" "$TMP/ws8"
cat >"$S8/ticket-auto-T-8-spawn-meta.txt" <<EOF
PHASE=IMPLEMENT
LOG_FILE=$TMP/ws8/not-a-log.txt
SESSION_ID=sess-t8
EOF
printf '{"session_id":"sess-t8","tool_name":"Bash"}\n' | TICKET_TMP_DIR="$S8" bash "$HOOK" >/dev/null 2>&1 || true
if [ -z "$(ls -A "$TMP/ws8")" ]; then pass "8a: nothing written next to a non-pipeline LOG_FILE"; else fail "8a: hook wrote" "$(ls -A "$TMP/ws8")"; fi
sed -i "s#not-a-log.txt#T-8-pipeline.log#" "$S8/ticket-auto-T-8-spawn-meta.txt"
printf '{"session_id":"sess-t8","tool_name":"Bash"}\n' | TICKET_TMP_DIR="$S8" bash "$HOOK" >/dev/null 2>&1 || true
if [ -s "$TMP/ws8/T-8-activity.log" ]; then pass "8b: a pipeline LOG_FILE is still honoured"; else fail "8b: activity log missing" "$(ls -A "$TMP/ws8")"; fi

# ── 9. The shared case table ─────────────────────────────────────────────────
CASES="$TEST_DIR/fixtures/ticket-tmp-cases.tsv"
MY_GID=$(id -g)
SKIPPED=0
mkdir "$TMP/c"
_case_env() { # prints the env arguments for one row: owner group explicit path
  local owner="$1" group="$2" explicit="$3" path="$4"
  case "$owner" in
  me) printf 'TICKET_TMP_OWNER_UID=%s\n' "$EUID" ;;
  other) printf 'TICKET_TMP_OWNER_UID=%s\n' "$((EUID + 1))" ;;
  bad) printf 'TICKET_TMP_OWNER_UID=bad-owner-marker-4c1e87\n' ;;
  esac
  case "$group" in
  mine) printf 'TICKET_TMP_GROUP_GID=%s\n' "$MY_GID" ;;
  other) printf 'TICKET_TMP_GROUP_GID=%s\n' "$((MY_GID + 1))" ;;
  bad) printf 'TICKET_TMP_GROUP_GID=g\n' ;;
  esac
  [ "$explicit" = "yes" ] && printf 'TICKET_TMP_DIR=%s\n' "$path"
  return 0
}
_case_make() { # what kind mode path
  local what="$1" kind="$2" mode="$3" path="$4" real="$4"
  [ "$kind" = "link" ] && real="${path}.real"
  case "$kind:$what" in
  missing:*) return 0 ;;
  dir:* | link:dir) mkdir "$real" ;;
  file:* | link:file) : >"$real" ;;
  esac
  chmod "$mode" "$real"
  [ "$kind" = "link" ] && ln -s "$real" "$path"
  return 0
}
while IFS=$'\t' read -r cid what owner group explicit kind mode want _note; do
  case "$cid" in '' | '#'*) continue ;; esac
  if [ "$want" = "second-user" ]; then
    echo "  SKIP 9 $cid: second user, Phase 6"
    SKIPPED=$((SKIPPED + 1))
    continue
  fi
  mkdir "$TMP/c/$cid"
  cpath="$TMP/c/$cid/p"
  _case_make "$what" "$kind" "$mode" "$cpath"
  mapfile -t cenv < <(_case_env "$owner" "$group" "$explicit" "$cpath")
  rc=0
  if [ "$what" = "dir" ]; then
    out=$(env -u TICKET_TMP_DIR -u TICKET_TMP_OWNER_UID -u TICKET_TMP_GROUP_GID "${cenv[@]}" \
      bash -c 'source "$1"; ticket_tmp_dir' _ "$TT" 2>"$TMP/c/$cid.err") || rc=$?
    peek=$(env -u TICKET_TMP_DIR -u TICKET_TMP_OWNER_UID -u TICKET_TMP_GROUP_GID "${cenv[@]}" \
      bash -c 'source "$1"; ticket_tmp_peek && printf %s "$TICKET_TMP_RESOLVED"' _ "$TT" 2>/dev/null) || true
    if [ "$want" = "accept" ]; then
      expect "9 $cid: accepted" "0:$cpath" "$rc:$out"
      expect "9 $cid: peek agrees" "$cpath" "$peek"
      [ "$kind" = "missing" ] && expect "9 $cid: created 0700" "700" "$(mode_of "$cpath")"
    else
      expect "9 $cid: refused" "1:" "$rc:$out"
      # Refused with one stderr line that names settings, never a value of one.
      expect "9 $cid: one stderr line" "1" "$(wc -l <"$TMP/c/$cid.err" | tr -d ' ')"
      if [ "$owner" != "-" ] || [ "$group" != "-" ]; then
        expect "9 $cid: peek refuses too" "" "$peek"
        if [ "$kind" = "missing" ] && [ -e "$cpath" ]; then fail "9 $cid: not created" "exists"; fi
        if grep -q 'bad-owner-marker-4c1e87' "$TMP/c/$cid.err"; then fail "9 $cid: no value in the message" "$(cat "$TMP/c/$cid.err")"; fi
      fi
    fi
  else
    env -u TICKET_TMP_DIR -u TICKET_TMP_OWNER_UID -u TICKET_TMP_GROUP_GID "${cenv[@]}" \
      bash -c 'source "$1"; ticket_tmp_trusted "$2"' _ "$TT" "$cpath" 2>/dev/null || rc=$?
    if [ "$want" = "accept" ]; then
      expect "9 $cid: trusted" "0" "$rc"
    else
      expect "9 $cid: not trusted" "1" "$rc"
    fi
  fi
done <"$CASES"
if [ "$SKIPPED" -ge 1 ]; then pass "9: $SKIPPED two-user rows are listed and skipped (second user, Phase 6)"; else fail "9: two-user rows" "none in the table"; fi

# ── 10. Two users: file mode and the log control created (two-user-split P4) ─
# One user runs this, so the named owner is the caller; the rules read the
# file's owner and group.
NAMED=(TICKET_TMP_OWNER_UID="$EUID" TICKET_TMP_GROUP_GID="$MY_GID")
BARE=(env -u TICKET_TMP_DIR -u TICKET_TMP_OWNER_UID -u TICKET_TMP_GROUP_GID)
expect "10 file mode without the names" "600" "$("${BARE[@]}" bash -c 'source "$1"; ticket_tmp_file_mode' _ "$TT")"
expect "10 file mode with the names" "640" "$("${BARE[@]}" "${NAMED[@]}" bash -c 'source "$1"; ticket_tmp_file_mode' _ "$TT")"
expect "10 file mode with one name only" "600" "$("${BARE[@]}" TICKET_TMP_OWNER_UID="$EUID" bash -c 'source "$1"; ticket_tmp_file_mode' _ "$TT")"
mkdir "$TMP/l"
_log_case() { # label want mode [env...]
  local label="$1" want="$2" mode="$3" rc=0 f
  shift 3
  f="$TMP/l/$RANDOM-$RANDOM-pipeline.log"
  : >"$f"
  chmod "$mode" "$f"
  "${BARE[@]}" "$@" bash -c 'source "$1"; ticket_tmp_control_log "$2"' _ "$TT" "$f" 2>/dev/null || rc=$?
  expect "10 control log: $label" "$want" "$rc"
}
_log_case "660 with the names" 0 660 "${NAMED[@]}"
_log_case "664 with the names" 0 664 "${NAMED[@]}"
_log_case "660 without the names" 1 660
_log_case "660 with the owner only" 1 660 TICKET_TMP_OWNER_UID="$EUID"
_log_case "640: the group may not write" 1 640 "${NAMED[@]}"
_log_case "600: the private file" 1 600 "${NAMED[@]}"
_log_case "666: others may write" 1 666 "${NAMED[@]}"
_log_case "670: an execute bit" 1 670 "${NAMED[@]}"
_log_case "661: an execute bit for others" 1 661 "${NAMED[@]}"
_log_case "2660: set-group-id" 1 2660 "${NAMED[@]}"
_log_case "4660: set-user-id" 1 4660 "${NAMED[@]}"
_log_case "another owner named" 1 660 TICKET_TMP_OWNER_UID="$((EUID + 1))" TICKET_TMP_GROUP_GID="$MY_GID"
_log_case "another group named" 1 660 TICKET_TMP_OWNER_UID="$EUID" TICKET_TMP_GROUP_GID="$((MY_GID + 1))"
: >"$TMP/l/two-pipeline.log"
chmod 660 "$TMP/l/two-pipeline.log"
ln "$TMP/l/two-pipeline.log" "$TMP/l/two-second-name"
rc=0
"${BARE[@]}" "${NAMED[@]}" bash -c 'source "$1"; ticket_tmp_control_log "$2"' _ "$TT" "$TMP/l/two-pipeline.log" || rc=$?
expect "10 control log: a second link" "1" "$rc"
: >"$TMP/l/real-pipeline.log"
chmod 660 "$TMP/l/real-pipeline.log"
ln -s "$TMP/l/real-pipeline.log" "$TMP/l/link-pipeline.log"
rc=0
"${BARE[@]}" "${NAMED[@]}" bash -c 'source "$1"; ticket_tmp_control_log "$2"' _ "$TT" "$TMP/l/link-pipeline.log" || rc=$?
expect "10 control log: a symbolic link" "1" "$rc"
mkdir "$TMP/l/dir-pipeline.log"
chmod 2770 "$TMP/l/dir-pipeline.log"
rc=0
"${BARE[@]}" "${NAMED[@]}" bash -c 'source "$1"; ticket_tmp_control_log "$2"' _ "$TT" "$TMP/l/dir-pipeline.log" || rc=$?
expect "10 control log: a directory" "1" "$rc"

# spawn_write_env takes the env file's mode from the same rule: 0600 in the
# private directory, 0640 in the directory of the named pair, and the
# reader of the pair (ticket_tmp_trusted) takes that file.
SH="$LIB_DIR/spawn-helper.sh"
mkdir "$TMP/s10p" "$TMP/s10n"
chmod 700 "$TMP/s10p"
chmod 3770 "$TMP/s10n"
(umask 022 && "${BARE[@]}" TICKET_TMP_DIR="$TMP/s10p" bash -c 'source "$1"; spawn_write_env TICKET_ID=TST-10 REPOS_ROOT=/tmp/tst ISSUE_PREFIX=TST BE_SERVICES=svc1' _ "$SH" >/dev/null 2>&1) || true
expect "10 env file in the private directory" "600" "$(mode_of "$TMP/s10p/ticket-auto-TST-10-env.sh")"
(umask 022 && "${BARE[@]}" "${NAMED[@]}" TICKET_TMP_DIR="$TMP/s10n" bash -c 'source "$1"; spawn_write_env TICKET_ID=TST-10 REPOS_ROOT=/tmp/tst ISSUE_PREFIX=TST BE_SERVICES=svc1' _ "$SH" >/dev/null 2>&1) || true
expect "10 env file with the names" "640" "$(mode_of "$TMP/s10n/ticket-auto-TST-10-env.sh")"
rc=0
"${BARE[@]}" "${NAMED[@]}" TICKET_TMP_DIR="$TMP/s10n" bash -c 'source "$1"; ticket_tmp_trusted "$2"' _ "$TT" "$TMP/s10n/ticket-auto-TST-10-env.sh" || rc=$?
expect "10 env file with the names is trusted" "0" "$rc"
# The scratch folder of a two-user deployment is one folder for all tickets,
# and the env file is group-readable there. That is acceptable only while it
# holds no credential (#578). Two guards: no name spawn_write_env writes
# looks like a credential, and a credential in the caller's environment
# never ends up in the file.
ENV_NAMES=$(grep -o '_spawn_env_line [A-Za-z_][A-Za-z0-9_]*' "$SH" | awk '{print $2}' | sort -u)
expect "10 env file: spawn_write_env writes some names" "yes" "$([ "$(printf '%s\n' "$ENV_NAMES" | grep -c .)" -ge 10 ] && echo yes || echo no)"
SECRET_LIKE=$(printf '%s\n' "$ENV_NAMES" | grep -iE 'KEY|TOKEN|SECRET|PASSW|PASS$|CREDENTIAL|AUTH|COOKIE|PRIVATE|BEARER|SESSION' || true)
expect "10 env file: no name it writes looks like a credential" "" "$SECRET_LIKE"
CANARY="p4-canary-$RANDOM-$RANDOM"
(umask 022 && "${BARE[@]}" "${NAMED[@]}" TICKET_TMP_DIR="$TMP/s10n" \
  LINEAR_API_KEY="$CANARY" GITHUB_PERSONAL_ACCESS_TOKEN="$CANARY" GH_TOKEN="$CANARY" ANTHROPIC_API_KEY="$CANARY" \
  CLAUDE_CODE_OAUTH_TOKEN="$CANARY" SLACK_BOT_TOKEN="$CANARY" UAT_TEST_PASSWORD="$CANARY" LOCAL_TEST_PASSWORD="$CANARY" \
  FLEETD_TOKEN="$CANARY" DASHBOARD_TOKEN="$CANARY" LANGFUSE_SECRET_KEY="$CANARY" \
  bash -c 'source "$1"; spawn_write_env TICKET_ID=TST-11 REPOS_ROOT=/tmp/tst ISSUE_PREFIX=TST BE_SERVICES=svc1 UAT_URL=https://uat.example LOCAL_URL=http://localhost:9000' _ "$SH" >/dev/null 2>&1) || true
if [ -f "$TMP/s10n/ticket-auto-TST-11-env.sh" ]; then
  expect "10 env file: no credential of the caller's environment is in it" "0" "$(grep -c -- "$CANARY" "$TMP/s10n/ticket-auto-TST-11-env.sh" || true)"
else
  fail "10 env file" "spawn_write_env wrote no file for the credential check"
fi

if grep -nE 'chmod 600 "\$(_tmp_env|meta_file)"' "$SH" >/dev/null; then fail "10 spawn-helper" "a fixed 600 is left on the env or meta file"; else pass "10 spawn-helper has no fixed 600 on the env or meta file"; fi

echo ""
echo "ticket-tmp: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
