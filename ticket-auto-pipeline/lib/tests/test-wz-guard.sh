#!/usr/bin/env bash
# test-wz-guard.sh — wz_guard (lib/log-dir.sh) and its two seams in this
# plugin: manifest-read.sh's file read and plog.sh's log write
# (control-trust-audit, slice S7). The third seam, fleet-detect.sh's
# pipeline rows, is fleet-controller/lib/tests/test-fleet-detect-wz-guard.sh.
#
# Covers:
#   1. wz_guard itself: a regular file and a missing path pass; a symbolic
#      link (to a file, to nothing, to a directory), a FIFO and a directory
#      are refused with one stderr line; an empty path passes.
#   2. Safe under `set -e`, `set -u` and both.
#   3. Old against new for ordinary files: each seam gives the same output
#      and exit code with the real guard as with a guard that allows
#      everything (which is the code before the guard).
#   4. A manifest that is a link or a FIFO is "no manifest" (exit 1), and a
#      FIFO does not block.
#   5. A pipeline log that is a link or a FIFO is not written to (exit 1);
#      the link's target is unchanged.
#   6. No wz_guard (an older log-dir.sh beside the libs, or none): plog.sh
#      writes nothing and says what to update; manifest-read.sh makes the
#      link check itself, so an ordinary manifest is read ("cannot check"
#      is never "no manifest") and a linked one is still refused.
#   7. `wz_guard <path> read` also refuses a regular file with no read
#      permission; plain wz_guard does not, so an unreadable manifest stays
#      "cannot read" (exit 2).
#
# Run: bash ticket-auto-pipeline/lib/tests/test-wz-guard.sh

set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${TEST_DIR}/.." && pwd)"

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

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# rc_of <cmd...> — the command's exit code, with a 20 s bound: a call that
# blocks on a FIFO shows as 124.
rc_of() {
  local rc=0
  timeout 20 "$@" >/dev/null 2>&1 || rc=$?
  echo "$rc"
}

echo "1. wz_guard"
echo "body" >"$TMP/file"
mkdir "$TMP/dir"
mkfifo "$TMP/fifo"
ln -s "$TMP/file" "$TMP/link-file"
ln -s "$TMP/none" "$TMP/link-none"
ln -s "$TMP/dir" "$TMP/link-dir"

guard() { timeout 20 bash -c 'source "$1"; wz_guard "$2"' _ "$LIB_DIR/log-dir.sh" "$1"; }
# rc_fn <function> [args...] — a shell function's exit code.
rc_fn() {
  local rc=0
  "$@" >/dev/null 2>&1 || rc=$?
  echo "$rc"
}
for case in "file:0" "none:0" "link-file:1" "link-none:1" "link-dir:1" "fifo:1" "dir:1"; do
  name="${case%%:*}"
  want="${case##*:}"
  expect "1: $name -> $want" "$want" "$(rc_fn guard "$TMP/$name")"
done
expect "1: empty path -> 0" "0" "$(rc_fn guard "")"
expect "1: no argument -> 0" "0" "$(rc_of bash -c 'source "$1"; wz_guard' _ "$LIB_DIR/log-dir.sh")"
err=$(guard "$TMP/link-file" 2>&1 >/dev/null || true)
expect "1: a link is one stderr line" "1" "$(printf '%s\n' "$err" | wc -l | tr -d ' ')"
case "$err" in
*"symbolic link"*"$TMP/link-file"*) pass "1: the line names the reason and the path" ;;
*) fail "1: the line names the reason and the path" "$err" ;;
esac
err=$(guard "$TMP/fifo" 2>&1 >/dev/null || true)
case "$err" in
*"not a regular file"*) pass "1: a FIFO is 'not a regular file'" ;;
*) fail "1: a FIFO is 'not a regular file'" "$err" ;;
esac
expect "1: a regular file prints nothing" "" "$(guard "$TMP/file" 2>&1)"
expect "1: a missing path prints nothing" "" "$(guard "$TMP/none" 2>&1)"
expect "1: the file is not changed" "body" "$(cat "$TMP/file")"

echo "2. shell flags"
for flags in "-e" "-u" "-eu" "-euo pipefail"; do
  # shellcheck disable=SC2086
  out=$(bash -c "set $flags"'
    source "$1"
    wz_guard "$2" || echo refused
    wz_guard "$3" || echo refused-link
    wz_guard || echo refused-empty
    echo end' _ "$LIB_DIR/log-dir.sh" "$TMP/file" "$TMP/link-file" 2>/dev/null) || out="died:$?"
  expect "2: set $flags" "refused-link end" "$(echo "$out" | tr '\n' ' ' | sed 's/ $//')"
done

echo "3-4. manifest-read.sh"
REPOS="$TMP/repos"
mk_manifest() { # <tid> <init>
  mkdir -p "$REPOS/.ticket-auto/initiatives/_index" \
    "$REPOS/.ticket-auto/initiatives/$2/tickets/$1/planner" \
    "$REPOS/.ticket-auto/initiatives/$2/epic"
  echo "$2" >"$REPOS/.ticket-auto/initiatives/_index/$1.initiative"
  printf '{"stage": "Ready", "dispatch": false, "flags": ["a"], "n": 3}\n' \
    >"$REPOS/.ticket-auto/initiatives/$2/tickets/$1/planner/manifest.json"
  printf '{"dispatch": true, "children": ["%s"]}\n' "$1" \
    >"$REPOS/.ticket-auto/initiatives/$2/epic/manifest.json"
}
mk_manifest TST-1 EPIC-1
mk_manifest TST-2 EPIC-2
printf 'not json\n' >"$REPOS/.ticket-auto/initiatives/EPIC-2/tickets/TST-2/planner/manifest.json"

# read_field <real|open> <fn> <id> <field> — "<rc>|<stdout>"
read_field() {
  local mode="$1" rc=0 out
  shift
  out=$(REPOS_ROOT="$REPOS" timeout 20 bash -c '
    source "$1"
    if [ "$2" = open ]; then wz_guard() { return 0; }; fi
    shift 2
    "$@"' _ "$LIB_DIR/manifest-read.sh" "$mode" "$@" 2>/dev/null) || rc=$?
  echo "$rc|$out"
}
for call in \
  "get_ticket_manifest_field TST-1 stage" \
  "get_ticket_manifest_field TST-1 dispatch" \
  "get_ticket_manifest_field TST-1 flags" \
  "get_ticket_manifest_field TST-1 absent-field" \
  "get_ticket_manifest_field TST-2 stage" \
  "get_ticket_manifest_field TST-9 stage" \
  "get_ticket_manifest_field bad/id stage" \
  "get_epic_manifest_field EPIC-1 dispatch" \
  "get_epic_manifest_field EPIC-1 children" \
  "get_epic_manifest_field EPIC-9 dispatch"; do
  # shellcheck disable=SC2086
  expect "3: $call (guard on = guard open)" "$(read_field open $call)" "$(read_field real $call)"
done
expect "3: a value is read" "0|Ready" "$(read_field real get_ticket_manifest_field TST-1 stage)"
expect "3: false stays false" "0|false" "$(read_field real get_ticket_manifest_field TST-1 dispatch)"
expect "3: malformed is exit 2" "2|" "$(read_field real get_ticket_manifest_field TST-2 stage)"
expect "3: no manifest is exit 1" "1|" "$(read_field real get_ticket_manifest_field TST-9 stage)"

M1="$REPOS/.ticket-auto/initiatives/EPIC-1/tickets/TST-1/planner/manifest.json"
mv "$M1" "$M1.real"
ln -s "$M1.real" "$M1"
expect "4: a linked manifest is 'no manifest'" "1|" "$(read_field real get_ticket_manifest_field TST-1 stage)"
expect "4: ticket_manifest_exists agrees (linked: no manifest)" "1|" "$(read_field real ticket_manifest_exists TST-1)"
expect "4: (before the guard it existed)" "0|" "$(read_field open ticket_manifest_exists TST-1)"
expect "4: an ordinary manifest exists" "0|" "$(read_field real ticket_manifest_exists TST-2)"
expect "4: (before the guard the link was followed)" "0|Ready" "$(read_field open get_ticket_manifest_field TST-1 stage)"
rm "$M1"
mkfifo "$M1"
expect "4: a FIFO manifest is 'no manifest', no block" "1|" "$(read_field real get_ticket_manifest_field TST-1 stage)"
rm "$M1"
mv "$M1.real" "$M1"
E1="$REPOS/.ticket-auto/initiatives/EPIC-1/epic/manifest.json"
mv "$E1" "$E1.real"
ln -s "$E1.real" "$E1"
expect "4: a linked epic manifest is 'no manifest'" "1|" "$(read_field real get_epic_manifest_field EPIC-1 dispatch)"
rm "$E1"
mv "$E1.real" "$E1"
expect "4: the manifest is read again once it is a file" "0|Ready" "$(read_field real get_ticket_manifest_field TST-1 stage)"

echo "3,5. plog.sh"
# plog_line <real|open> <log> — "<rc>|<line with the time masked>"
plog_run() { # <mode> <log> [args...]
  local mode="$1" log="$2" rc=0
  shift 2
  if [ "$mode" = open ]; then
    # The code before the guard: the same script with an open guard loaded.
    timeout 20 bash -c 'wz_guard() { return 0; }; export -f wz_guard; exec bash "$@"' _ \
      "$LIB_DIR/plog.sh" --log-file "$log" "$@" >/dev/null 2>&1 || rc=$?
  else
    timeout 20 env -u BASH_FUNC_wz_guard%% bash "$LIB_DIR/plog.sh" --log-file "$log" "$@" >/dev/null 2>&1 || rc=$?
  fi
  echo "$rc"
}
mask() { sed 's/^[^|]*|/T|/' "$1" 2>/dev/null; }
for mode in real open; do
  rc=$(plog_run "$mode" "$TMP/$mode.log" IMPLEMENT build done "a|b msg")
  rc2=$(plog_run "$mode" "$TMP/$mode.log" META note info)
  rc3=$(plog_run "$mode" "$TMP/$mode-new/dir/x-pipeline.log" VERIFY verify start "x")
  echo "$rc $rc2 $rc3" >"$TMP/$mode.rc"
  mask "$TMP/$mode.log" >"$TMP/$mode.lines"
  mask "$TMP/$mode-new/dir/x-pipeline.log" >>"$TMP/$mode.lines"
done
expect "3: plog exit codes (guard on = guard open)" "$(cat "$TMP/open.rc")" "$(cat "$TMP/real.rc")"
expect "3: plog lines (guard on = guard open)" "$(cat "$TMP/open.lines")" "$(cat "$TMP/real.lines")"
expect "3: the lines are the expected ones" "T|IMPLEMENT|build|done|a b msg T|META|note|info| T|VERIFY|verify|start|x" \
  "$(tr '\n' ' ' <"$TMP/real.lines" | sed 's/ $//')"
expect "3: exit codes are 0" "0 0 0" "$(cat "$TMP/real.rc")"

echo "victim" >"$TMP/victim"
ln -s "$TMP/victim" "$TMP/linked-pipeline.log"
expect "5: a linked log is exit 1" "1" "$(plog_run real "$TMP/linked-pipeline.log" META note info x)"
expect "5: the link's target is unchanged" "victim" "$(cat "$TMP/victim")"
expect "5: (before the guard the line went through the link)" "0" "$(plog_run open "$TMP/linked-pipeline.log" META note info x)"
expect "5: (and the target was changed)" "2" "$(wc -l <"$TMP/victim" | tr -d ' ')"
mkfifo "$TMP/fifo-pipeline.log"
expect "5: a FIFO log is exit 1, no block" "1" "$(plog_run real "$TMP/fifo-pipeline.log" META note info x)"
err=$(bash "$LIB_DIR/plog.sh" --log-file "$TMP/linked-pipeline.log" META note info x 2>&1 >/dev/null || true)
case "$err" in
*"could not append"*) pass "5: the message is the 'could not append' one" ;;
*) fail "5: the message is the 'could not append' one" "$err" ;;
esac
out=$(bash -c 'set -e; bash "$1" --log-file "$2" META note info x 2>/dev/null || echo "rc=$?"; echo end' _ \
  "$LIB_DIR/plog.sh" "$TMP/linked-pipeline.log")
expect "5: a set -e caller sees the exit code" "rc=1 end" "$(echo "$out" | tr '\n' ' ' | sed 's/ $//')"

echo "6. no wz_guard"
OLD="$TMP/oldlib"
mkdir "$OLD"
cp "$LIB_DIR"/*.sh "$OLD/"
# A log-dir.sh from before the guard: the same file without the function.
awk '/^wz_guard\(\) \{/ {skip=1} skip && /^}/ {skip=0; next} !skip' "$LIB_DIR/log-dir.sh" >"$OLD/log-dir.sh"
if grep -q '^wz_guard()' "$OLD/log-dir.sh"; then
  fail "6: the old lib has no wz_guard" "still defined"
else
  pass "6: the old lib has no wz_guard"
fi
rc=0
out=$(REPOS_ROOT="$REPOS" bash -c 'source "$1"; get_ticket_manifest_field TST-1 stage' _ "$OLD/manifest-read.sh" 2>"$TMP/err") || rc=$?
expect "6: manifest read without the guard: an ordinary manifest is read" "0|Ready" "$rc|$out"
# The same with no log-dir.sh at all beside manifest-read.sh (a partial copy).
PART="$TMP/partlib"
mkdir "$PART"
cp "$LIB_DIR/manifest-read.sh" "$PART/"
rc=0
out=$(REPOS_ROOT="$REPOS" bash -c 'source "$1"; get_ticket_manifest_field TST-1 stage' _ "$PART/manifest-read.sh" 2>"$TMP/err") || rc=$?
expect "6: manifest-read.sh copied alone: an ordinary manifest is read" "0|Ready" "$rc|$out"
rc=0
REPOS_ROOT="$REPOS" bash -c 'source "$1"; ticket_manifest_exists TST-1' _ "$PART/manifest-read.sh" 2>/dev/null || rc=$?
expect "6: manifest-read.sh copied alone: the manifest exists" "0" "$rc"
# A linked manifest is refused by the lib's own check in both layouts.
mk_manifest TST-6 EPIC-6
M6="$REPOS/.ticket-auto/initiatives/EPIC-6/tickets/TST-6/planner/manifest.json"
mv "$M6" "$TMP/m6-real.json"
ln -s "$TMP/m6-real.json" "$M6"
for lib in "$OLD" "$PART"; do
  rc=0
  out=$(REPOS_ROOT="$REPOS" timeout 20 bash -c 'source "$1"; get_ticket_manifest_field TST-6 stage' _ "$lib/manifest-read.sh" 2>"$TMP/err") || rc=$?
  expect "6: ${lib##*/}: a linked manifest is no manifest" "1|" "$rc|$out"
  if grep -q 'manifest-read: refused (symbolic link)' "$TMP/err"; then
    pass "6: ${lib##*/}: one line says why"
  else
    fail "6: ${lib##*/}: one line says why" "$(cat "$TMP/err")"
  fi
  rc=0
  REPOS_ROOT="$REPOS" bash -c 'source "$1"; ticket_manifest_exists TST-6' _ "$lib/manifest-read.sh" 2>/dev/null || rc=$?
  expect "6: ${lib##*/}: a linked manifest does not exist" "1" "$rc"
done
rm -f "$M6"
mkfifo "$M6"
rc=0
out=$(REPOS_ROOT="$REPOS" timeout 20 bash -c 'source "$1"; get_ticket_manifest_field TST-6 stage' _ "$PART/manifest-read.sh" 2>/dev/null) || rc=$?
expect "6: partlib: a FIFO manifest is no manifest, and does not block" "1|" "$rc|$out"
rm -f "$M6"
rc=0
bash "$OLD/plog.sh" --log-file "$TMP/old-pipeline.log" META note info x 2>"$TMP/err" || rc=$?
expect "6: plog without the guard: exit 1" "1" "$rc"
if [ ! -e "$TMP/old-pipeline.log" ]; then pass "6: nothing was written"; else fail "6: nothing was written" "file exists"; fi
if grep -q 'wz_guard not found' "$TMP/err"; then
  pass "6: plog says wz_guard was not found"
else
  fail "6: plog says wz_guard was not found" "$(cat "$TMP/err")"
fi
# manifest-read.sh loads its own log-dir.sh when an older one came first.
rc=0
out=$(REPOS_ROOT="$REPOS" bash -c 'source "$1"; source "$2"; get_ticket_manifest_field TST-1 stage' _ \
  "$OLD/log-dir.sh" "$LIB_DIR/manifest-read.sh" 2>/dev/null) || rc=$?
expect "6: an older log-dir.sh loaded first: this lib's own is loaded" "0|Ready" "$rc|$out"

echo "7. wz_guard <path> read"
guard_read() { timeout 20 bash -c 'source "$1"; wz_guard "$2" read' _ "$LIB_DIR/log-dir.sh" "$1"; }
rc=0
guard_read "$TMP/file" 2>/dev/null || rc=$?
expect "7: a readable regular file passes" "0" "$rc"
rc=0
guard_read "$TMP/none" 2>/dev/null || rc=$?
expect "7: a missing path passes" "0" "$rc"
rc=0
guard_read "$TMP/link-file" 2>/dev/null || rc=$?
expect "7: a link is refused" "1" "$rc"
if [ "$(id -u)" != "0" ]; then
  echo "body" >"$TMP/noread"
  chmod 000 "$TMP/noread"
  rc=0
  guard_read "$TMP/noread" 2>"$TMP/err" || rc=$?
  expect "7: no read permission: refused in read mode" "1" "$rc"
  expect "7: one stderr line" "1" "$(wc -l <"$TMP/err" | tr -d ' ')"
  rc=0
  guard "$TMP/noread" 2>/dev/null || rc=$?
  expect "7: no read permission: plain wz_guard passes" "0" "$rc"
  # ... so a manifest that cannot be opened stays "cannot read", exit 2.
  mk_manifest TST-7 EPIC-7
  chmod 000 "$REPOS/.ticket-auto/initiatives/EPIC-7/tickets/TST-7/planner/manifest.json"
  expect "7: an unreadable manifest is exit 2, not no manifest" "2|" "$(read_field real get_ticket_manifest_field TST-7 stage)"
  chmod 600 "$REPOS/.ticket-auto/initiatives/EPIC-7/tickets/TST-7/planner/manifest.json" "$TMP/noread"
else
  echo "  SKIP 5 no-read-permission cases (root reads every file)"
fi

echo ""
echo "wz-guard: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
