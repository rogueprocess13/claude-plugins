#!/usr/bin/env bash
# test-plog.sh — lib/plog.sh, the CLI skills use to write one pipeline-log
# line through heartbeat.sh's `_plog` (skill-glue-collapse, design D1/D2).
#
# Covers:
#   1. Grammar: the line equals what `_plog` writes and what the legacy inline
#      `echo "$(date -u ...)|P|s|st|msg" >> "$LOG_FILE"` wrote (timestamp masked).
#   2. META pseudo-phase line.
#   3. LOG_FILE unset / empty: exit 0, nothing created — also under `set -e`.
#   4. A `set -e` caller survives the call as its last statement.
#   5. Missing parent directory is created.
#   6. `|`, CR and LF in MSG are sanitised to spaces: one 5-field line.
#   7. --log-file PATH overrides LOG_FILE; --log-file "" is a no-op; the flag
#      works in any position (after MSG, between STATUS and MSG).
#   8. MSG is optional (empty 5th field).
#   9. Usage errors exit 2 and write nothing.
#  10. Unwritable target exits 1.
#  11. TAP_LOG fallback.
#  12. Recovery from the spawn-meta file (#605).
#  13. Untrusted spawn-meta: symlink, writable mode, non-pipeline-log path,
#      bad TICKET_ID, directory (#619).
#  14. META|adversarial-override / verify-attempts-reset refused (exit 3).
#  15. `|`/CR/LF in PHASE/STEP/STATUS rejected (exit 2); no forged marker line.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-plog.sh

set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${TEST_DIR}/.." && pwd)"
PLOG="${LIB_DIR}/plog.sh"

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
trap 'rm -rf "$TMP"' EXIT

ISO_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
mask() { sed -E "s/${ISO_RE}/ISO/" "$1"; }

# ── 1. Grammar equals _plog and the legacy echo ──────────────────────────────
LOG_FILE="$TMP/t1.log" bash "$PLOG" APPRAISE complexity-sweep start "Scoring"
(
  # shellcheck source=../heartbeat.sh
  source "$LIB_DIR/heartbeat.sh"
  _plog "$TMP/t1-ref.log" APPRAISE complexity-sweep start "Scoring"
)
LOG_FILE="$TMP/t1-legacy.log"
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|APPRAISE|complexity-sweep|start|Scoring" >>"$LOG_FILE"
unset LOG_FILE
expect "1a: exactly one line" "1" "$(wc -l <"$TMP/t1.log" | tr -d ' ')"
if grep -qE "${ISO_RE}\|APPRAISE\|complexity-sweep\|start\|Scoring$" "$TMP/t1.log"; then
  pass "1b: ISO|PHASE|STEP|STATUS|MSG grammar"
else
  fail "1b: grammar" "$(cat "$TMP/t1.log")"
fi
expect "1c: equals _plog (timestamp masked)" "$(mask "$TMP/t1-ref.log")" "$(mask "$TMP/t1.log")"
expect "1d: equals legacy inline echo (timestamp masked)" "$(mask "$TMP/t1-legacy.log")" "$(mask "$TMP/t1.log")"

# ── 2. META line ─────────────────────────────────────────────────────────────
LOG_FILE="$TMP/t2.log" bash "$PLOG" META persona-select info "base=analyzer;spec=none;debug=none"
expect "2: META line" "ISO|META|persona-select|info|base=analyzer;spec=none;debug=none" "$(mask "$TMP/t2.log")"

# ── 3. LOG_FILE unset / empty ────────────────────────────────────────────────
rc=0
(
  set -e
  unset LOG_FILE
  cd "$TMP"
  bash "$PLOG" GATE gate-check "done" ok
) || rc=$?
expect "3a: unset LOG_FILE exits 0 under set -e" "0" "$rc"
rc=0
LOG_FILE="" bash "$PLOG" GATE gate-check "done" ok || rc=$?
expect "3b: empty LOG_FILE exits 0" "0" "$rc"
expect "3c: nothing created" "" "$(find "$TMP" -maxdepth 1 -newer "$TMP/t2.log" -type f)"

# ── 4. set -e caller, plog as last statement ────────────────────────────────
rc=0
out=$(bash -c 'set -euo pipefail; LOG_FILE="" bash "$1" IMPLEMENT x done ok; echo after' _ "$PLOG") || rc=$?
expect "4a: set -e caller continues (empty LOG_FILE)" "0:after" "${rc}:${out}"
rc=0
out=$(bash -c 'set -euo pipefail; LOG_FILE="$2" bash "$1" IMPLEMENT x done ok; echo after' _ "$PLOG" "$TMP/t4.log") || rc=$?
expect "4b: set -e caller continues (real LOG_FILE)" "0:after" "${rc}:${out}"

# ── 5. Parent directory creation ─────────────────────────────────────────────
LOG_FILE="$TMP/new/dir/T-1-pipeline.log" bash "$PLOG" EXEC artifact "done" ok
expect "5: parent dir created and line appended" "ISO|EXEC|artifact|done|ok" "$(mask "$TMP/new/dir/T-1-pipeline.log" 2>/dev/null || true)"

# ── 6. Sanitisation ──────────────────────────────────────────────────────────
LOG_FILE="$TMP/t6.log" bash "$PLOG" GATE x fail "a|b"
LOG_FILE="$TMP/t6.log" bash "$PLOG" GATE y fail "$(printf 'line1\r\nline2')"
expect "6a: two calls, two lines" "2" "$(wc -l <"$TMP/t6.log" | tr -d ' ')"
expect "6b: every line has 5 fields" "5 5" "$(awk -F'|' '{printf "%s%s", (NR>1?" ":""), NF}' "$TMP/t6.log")"
expect "6c: pipe becomes space" "a b" "$(sed -n 1p "$TMP/t6.log" | cut -d'|' -f5)"
expect "6d: CR/LF become spaces" "line1  line2" "$(sed -n 2p "$TMP/t6.log" | cut -d'|' -f5)"

# ── 7. --log-file ────────────────────────────────────────────────────────────
LOG_FILE="$TMP/t7-env.log" bash "$PLOG" --log-file "$TMP/t7-flag.log" VERIFY v "done" ok
expect "7a: --log-file wins over LOG_FILE" "ISO|VERIFY|v|done|ok" "$(mask "$TMP/t7-flag.log")"
if [ ! -e "$TMP/t7-env.log" ]; then pass "7b: LOG_FILE untouched"; else fail "7b: LOG_FILE untouched" "file written"; fi
rc=0
bash "$PLOG" --log-file "" VERIFY v "done" ok || rc=$?
expect "7c: --log-file \"\" is a no-op exit 0" "0" "$rc"
# SUN-54: agents append the flag after MSG; it used to be ignored and the line dropped.
(
  unset LOG_FILE TAP_LOG
  bash "$PLOG" PR-REVIEW find-pr done "PR #50" --log-file "$TMP/t7d.log"
)
expect "7d: trailing --log-file writes there" "ISO|PR-REVIEW|find-pr|done|PR #50" "$(mask "$TMP/t7d.log")"
(
  unset LOG_FILE TAP_LOG
  bash "$PLOG" VERIFY v done --log-file "$TMP/t7e.log" "msg here"
)
expect "7e: --log-file between STATUS and MSG" "ISO|VERIFY|v|done|msg here" "$(mask "$TMP/t7e.log")"
err=$(
  unset LOG_FILE TAP_LOG
  bash "$PLOG" --log-file "$TMP/t7f.log" VERIFY v done two words 2>&1 >/dev/null
)
expect "7f: unquoted MSG warns" "1" "$(grep -c 'quote MSG' <<<"$err")"
expect "7f: first word still written" "ISO|VERIFY|v|done|two" "$(mask "$TMP/t7f.log")"

# ── 8. MSG optional ──────────────────────────────────────────────────────────
LOG_FILE="$TMP/t8.log" bash "$PLOG" MAINTENANCE m start
expect "8: empty message field" "ISO|MAINTENANCE|m|start|" "$(mask "$TMP/t8.log")"

# ── 9. Usage ─────────────────────────────────────────────────────────────────
rc=0
LOG_FILE="$TMP/t9.log" bash "$PLOG" GATE x 2>/dev/null || rc=$?
expect "9a: two args exit 2" "2" "$rc"
rc=0
bash "$PLOG" --log-file 2>/dev/null || rc=$?
expect "9b: --log-file without value exit 2" "2" "$rc"
if [ ! -e "$TMP/t9.log" ]; then pass "9c: usage error writes nothing"; else fail "9c: usage error writes nothing" "file written"; fi

# ── 10. Unwritable target ────────────────────────────────────────────────────
mkdir -p "$TMP/t10.log"
rc=0
LOG_FILE="$TMP/t10.log" bash "$PLOG" GATE x fail y 2>/dev/null || rc=$?
expect "10: unwritable target exits 1" "1" "$rc"

# ── 11. TAP_LOG (GitHub #575) ──────────────────────────────────────────
# Phase agents export the pipeline log as TAP_LOG, never LOG_FILE (which
# Spring Boot reads as its own log file).
(
  unset LOG_FILE
  TAP_LOG="$TMP/t11.log" bash "$PLOG" GATE g done ok
)
expect "11a: TAP_LOG is the fallback target" "ISO|GATE|g|done|ok" "$(mask "$TMP/t11.log")"
(
  unset LOG_FILE
  TAP_LOG="$TMP/t11b.log" bash "$PLOG" --log-file "{LOG_FILE}" GATE g done ok
)
expect "11b: unsubstituted placeholder falls back" "ISO|GATE|g|done|ok" "$(mask "$TMP/t11b.log")"
if [ ! -e "{LOG_FILE}" ]; then pass "11c: no file named {LOG_FILE}"; else fail "11c: no file named {LOG_FILE}" "created"; fi

# ── 12. Lost env in a later agent Bash call (GitHub #605) ────────────────────
# No LOG_FILE/TAP_LOG: recover the path from the spawn-meta file when
# TICKET_ID is known, and warn on stderr when the line really is dropped.
# spawn-helper.sh writes the meta file in the private scratch dir
# (ticket-tmp.sh, #619); TICKET_TMP_DIR points that at a 0700 dir of our own.
export TICKET_TMP_DIR="$TMP/scratch"
mkdir -m 700 "$TICKET_TMP_DIR"
T12_ID="PLOGTEST-$$"
T12_META="$TICKET_TMP_DIR/ticket-auto-${T12_ID}-spawn-meta.txt"
printf 'PHASE=MAINTENANCE\nTICKET_ID=%s\nLOG_FILE=%s\nCLOSED=0\n' "$T12_ID" "$TMP/t12-pipeline.log" >"$T12_META"
chmod 600 "$T12_META"
rc=0
err=$(env -u LOG_FILE -u TAP_LOG TICKET_ID="$T12_ID" \
  bash "$PLOG" MAINTENANCE document start "" 2>&1) || rc=$?
expect "12a: recovered from spawn-meta, exit 0" "0" "$rc"
expect "12b: line written to spawn-meta LOG_FILE" "ISO|MAINTENANCE|document|start|" "$(mask "$TMP/t12-pipeline.log" 2>/dev/null || true)"
expect "12c: no warning when recovered" "" "$err"
rc=0
err=$(env -u LOG_FILE -u TAP_LOG -u TICKET_ID \
  bash "$PLOG" MAINTENANCE document start "" 2>&1 >/dev/null) || rc=$?
expect "12d: dropped line still exits 0" "0" "$rc"
case "$err" in
*"line dropped: MAINTENANCE|document|start"*) pass "12e: dropped line warns on stderr" ;;
*) fail "12e: dropped line warns on stderr" "stderr was '$err'" ;;
esac
rc=0
err=$(env -u LOG_FILE -u TAP_LOG TICKET_ID="PLOGTEST-NOMETA-$$" \
  bash "$PLOG" IMPLEMENT x done ok 2>&1 >/dev/null) || rc=$?
case "${rc}:${err}" in
"0:"*"line dropped"*) pass "12f: TICKET_ID without spawn-meta warns, exit 0" ;;
*) fail "12f: TICKET_ID without spawn-meta" "rc=$rc stderr='$err'" ;;
esac

# ── 13. Untrusted spawn-meta (GitHub #619) ───────────────────────────────────
# The meta file sits at a predictable path, so another local user can plant
# one. Each case must drop the line with a stderr warning, exit 0, and write
# nothing to the path the planted file names.
t13_run() { # $1=ticket id; prints "rc:stderr"
  local rc=0 err
  err=$(env -u LOG_FILE -u TAP_LOG TICKET_ID="$1" bash "$PLOG" IMPLEMENT x done ok 2>&1 >/dev/null) || rc=$?
  printf '%s:%s' "$rc" "$err"
}
t13_expect_drop() { # $1=name $2=result $3=target that must stay untouched $4=stderr fragment
  case "$2" in
  "0:"*"$4"*"line dropped"*) pass "$1: dropped with warning, exit 0" ;;
  *) fail "$1: dropped with warning" "got '$2'" ;;
  esac
  if [ ! -s "$3" ]; then pass "$1: target untouched"; else fail "$1: target untouched" "written"; fi
}
T13_ID="PLOGTEST13-$$"
T13_META="$TICKET_TMP_DIR/ticket-auto-${T13_ID}-spawn-meta.txt"

# 13a: symlink to a meta file the user does own.
printf 'LOG_FILE=%s\n' "$TMP/t13a-pipeline.log" >"$TMP/t13a-real-meta.txt"
chmod 600 "$TMP/t13a-real-meta.txt"
ln -s "$TMP/t13a-real-meta.txt" "$T13_META"
t13_expect_drop "13a symlink" "$(t13_run "$T13_ID")" "$TMP/t13a-pipeline.log" "untrusted spawn-meta"
rm -f "$T13_META"

# 13b: group/other-writable meta file. A file owned by another user cannot be
# created without root, so this mode check stands in for the foreign-owner
# case, which the same branch rejects via `-O`.
printf 'LOG_FILE=%s\n' "$TMP/t13b-pipeline.log" >"$T13_META"
chmod 666 "$T13_META"
t13_expect_drop "13b world-writable" "$(t13_run "$T13_ID")" "$TMP/t13b-pipeline.log" "group/other writable"
chmod 620 "$T13_META"
t13_expect_drop "13c group-writable" "$(t13_run "$T13_ID")" "$TMP/t13b-pipeline.log" "group/other writable"
rm -f "$T13_META"

# 13d: the recovered path is not a pipeline log.
printf 'LOG_FILE=%s\n' "$TMP/t13d-target.txt" >"$T13_META"
chmod 600 "$T13_META"
t13_expect_drop "13d non-pipeline-log path" "$(t13_run "$T13_ID")" "$TMP/t13d-target.txt" "is not a *-pipeline.log"
rm -f "$T13_META"

# 13e: a TICKET_ID that would change the path.
t13_expect_drop "13e bad TICKET_ID" "$(t13_run "../${T13_ID}")" "$TMP/none" "invalid TICKET_ID"
t13_expect_drop "13f TICKET_ID with a space" "$(t13_run "A B")" "$TMP/none" "invalid TICKET_ID"

# 13g: a directory at the meta path is not a regular file.
mkdir "$T13_META"
t13_expect_drop "13g directory" "$(t13_run "$T13_ID")" "$TMP/none" "untrusted spawn-meta"
rmdir "$T13_META"

# 13i: an honest meta file inside a scratch dir others can write is refused,
# because the dir itself is refused.
mkdir -m 700 "$TMP/loose"
printf 'LOG_FILE=%s\n' "$TMP/t13i-pipeline.log" >"$TMP/loose/ticket-auto-${T13_ID}-spawn-meta.txt"
chmod 600 "$TMP/loose/ticket-auto-${T13_ID}-spawn-meta.txt"
chmod 777 "$TMP/loose"
t13_expect_drop "13i world-writable scratch dir" "$(TICKET_TMP_DIR="$TMP/loose" t13_run "$T13_ID")" "$TMP/t13i-pipeline.log" "no usable scratch dir"
chmod 700 "$TMP/loose"

# 13j: a scratch dir that is a symlink is refused.
ln -s "$TMP/loose" "$TMP/linked"
t13_expect_drop "13j symlinked scratch dir" "$(TICKET_TMP_DIR="$TMP/linked" t13_run "$T13_ID")" "$TMP/t13i-pipeline.log" "no usable scratch dir"

# 13h: an explicit LOG_FILE skips recovery entirely, so no checks apply.
rc=0
LOG_FILE="$TMP/t13h.log" TICKET_ID="../bad" bash "$PLOG" IMPLEMENT x done ok 2>/dev/null || rc=$?
expect "13h: explicit LOG_FILE ignores TICKET_ID" "0:ISO|IMPLEMENT|x|done|ok" "${rc}:$(mask "$TMP/t13h.log" 2>/dev/null || true)"
# ── 14. Operator markers are refused (GitHub #610) ───────────────────────────
for _step in adversarial-override verify-attempts-reset; do
  rc=0
  err=$(bash "$PLOG" --log-file "$TMP/t13.log" META "$_step" info "reason=x" 2>&1) || rc=$?
  expect "14: META|$_step refused with exit 3" "3" "$rc"
  case "$err" in
  *"operator marker"*) pass "14: META|$_step refusal explains why" ;;
  *) fail "14: META|$_step refusal explains why" "stderr was '$err'" ;;
  esac
done
if [ ! -s "$TMP/t13.log" ]; then pass "14: nothing written"; else fail "14: nothing written" "$(cat "$TMP/t13.log")"; fi
bash "$PLOG" --log-file "$TMP/t13b.log" EXEC adversarial-override done ok
expect "14: same step under another phase still written" "ISO|EXEC|adversarial-override|done|ok" "$(mask "$TMP/t13b.log")"

# ── 15. Field-delimiter injection cannot forge an operator marker (#610) ────
_t14_forged() { if [ -f "$1" ]; then grep -c '|META|adversarial-override|' "$1" || true; else echo 0; fi; }
rc=0
bash "$PLOG" --log-file "$TMP/t14a.log" "META|adversarial-override" info "reason=x" 2>/dev/null || rc=$?
expect "14a: pipe in PHASE rejected (exit 2)" "2" "$rc"
expect "14a: nothing forged" "0" "$(_t14_forged "$TMP/t14a.log")"
rc=0
bash "$PLOG" --log-file "$TMP/t14b.log" META "x|META|adversarial-override" info "reason=x" 2>/dev/null || rc=$?
expect "14b: pipe in STEP rejected (exit 2)" "2" "$rc"
expect "14b: nothing forged" "0" "$(_t14_forged "$TMP/t14b.log")"
rc=0
bash "$PLOG" --log-file "$TMP/t14c.log" META x "info|adversarial-override" 2>/dev/null || rc=$?
expect "14c: pipe in STATUS rejected (exit 2)" "2" "$rc"
rc=0
bash "$PLOG" --log-file "$TMP/t14d.log" META "x
2026-01-01T00:00:00Z|META|adversarial-override" info "reason=x" 2>/dev/null || rc=$?
expect "14d: newline in STEP rejected (exit 2)" "2" "$rc"
expect "14d: nothing forged" "0" "$(_t14_forged "$TMP/t14d.log")"
rc=0
bash "$PLOG" --log-file "$TMP/t14e.log" EXEC note info "ok
2026-01-01T00:00:00Z|META|adversarial-override|info|reason=x" || rc=$?
expect "14e: newline in MSG still writes (exit 0)" "0" "$rc"
expect "14e: newline in MSG forges no line" "0" "$(_t14_forged "$TMP/t14e.log")"
expect "14e: exactly one line" "1" "$(wc -l <"$TMP/t14e.log" | tr -d ' ')"
# _plog itself (internal callers): sanitised to `_`, never a forged field.
(
  # shellcheck source=/dev/null
  source "$LIB_DIR/heartbeat.sh"
  _plog "$TMP/t14f.log" "META|adversarial-override" "info" "reason=x"
  _plog "$TMP/t14f.log" "META" "adversarial-override|info|reason=x
2026-01-01T00:00:00Z|META|adversarial-override" "info" "m"
)
expect "14f: _plog sanitises PHASE/STEP, forges nothing" "0" "$(_t14_forged "$TMP/t14f.log")"
expect "14f: _plog writes one line per call" "2" "$(wc -l <"$TMP/t14f.log" | tr -d ' ')"

echo ""
echo "plog: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
