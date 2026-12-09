#!/usr/bin/env bash
# test-fleet-log-refused-rule.sh — the edges of fleet_log_refused and
# fleet_log_read_limit (fleet-log-dir.sh), control-trust-audit follow-up.
#
# Covers:
#   1. The read limit: ASCII digits only (a limit written in the digits of
#      another script, under a UTF-8 locale, is the default and not an
#      arithmetic error), the 12-digit bound, leading zeros, zero.
#   2. The size edge: a file of exactly the limit is read, one byte more is
#      refused.
#   3. A size probe that fails or prints no number: the log is still read
#      (also one over the limit: the limit is off), with one stderr line
#      per scan.
#   4. One rule in three places: the shell test of the scan's fast path,
#      `_fleet_log_refusal <path> kind` and wz_guard's read check give the
#      same answer for every kind of file.
#   5. Inside a scan, a second check of an honest log calls no function.
#
# Run: bash fleet-controller/lib/tests/test-fleet-log-refused-rule.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0
SKIP=0
pass() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "FAIL: $1: $2"
  FAIL=$((FAIL + 1))
}
skip() {
  echo "SKIP: $1: $2"
  SKIP=$((SKIP + 1))
}
expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP=$(mktemp -d)
trap 'chmod -R u+rwx "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
export HOME="$TMP/home"
mkdir -p "$HOME"
unset FLEET_LOG_READ_LIMIT_MB REPOS_ROOT FLEET_STATE_DIR FLEET_CONTROL_STATE_DIR

# shellcheck source=/dev/null
source "$LIB_DIR/fleet-log-dir.sh" 2>/dev/null
if ! declare -F wz_guard >/dev/null 2>&1; then
  echo "FAIL: wz_guard not loaded (ticket-auto-pipeline/lib/log-dir.sh not found beside fleet-controller)"
  exit 1
fi

DEFAULT=67108864

# _limit <value> [locale] — fleet_log_read_limit in a fresh shell: "rc|stdout|stderr".
_limit() {
  local rc=0 out
  out=$(FLEET_LOG_READ_LIMIT_MB="$1" LC_ALL="${2:-C}" bash -c 'source "$1" 2>/dev/null; fleet_log_read_limit' _ "$LIB_DIR/fleet-log-dir.sh" 2>"$TMP/limit.err") || rc=$?
  echo "$rc|$out|$(cat "$TMP/limit.err")"
}

echo "1. the read limit"
expect "1: unset is the default" "0|$DEFAULT|" "$(
  rc=0
  o=$(fleet_log_read_limit 2>&1) || rc=$?
  echo "$rc|$o|"
)"
expect "1: 2" "0|2097152|" "$(_limit 2)"
expect "1: surrounding blanks" "0|2097152|" "$(_limit ' 2 ')"
expect "1: leading zeros are decimal" "0|9437184|" "$(_limit 009)"
expect "1: 12 digits are read" "0|$((999999999999 * 1048576))|" "$(_limit 999999999999)"
expect "1: 12 digits with leading zeros" "0|2097152|" "$(_limit 000000000002)"
expect "1: 13 digits are the default" "0|$DEFAULT|" "$(_limit 1000000000000)"
expect "1: 13 digits of zeros and a 2 are the default" "0|$DEFAULT|" "$(_limit 0000000000002)"
for bad in 0 00 -1 +1 1.5 1e3 0x10 "1 2" abc "2;id" '$(id)'; do
  expect "1: '$bad' is the default" "0|$DEFAULT|" "$(_limit "$bad")"
done

# A UTF-8 locale, and by preference one whose collation makes the range
# `[0-9]` match a digit of another script (en_US.UTF-8 and most language
# locales do; C.UTF-8 does not): only there did the old pattern fail.
UTF8=""
UTF8_RANGE=""
for cand in en_US.UTF-8 en_US.utf8 en_GB.UTF-8 $(locale -a 2>/dev/null | grep -i 'utf-\?8' | head -n 40 || true) C.UTF-8 C.utf8; do
  [ "$(LC_ALL="$cand" locale charmap 2>/dev/null)" = "UTF-8" ] || continue
  [ -n "$UTF8" ] || UTF8="$cand"
  if [ "$(LC_ALL="$cand" bash -c 'case "$1" in *[!0-9]*) echo no ;; *) echo match ;; esac' _ $'\xd9\xa6' 2>/dev/null)" = "match" ]; then
    UTF8="$cand"
    UTF8_RANGE=1
    break
  fi
done
if [ -n "$UTF8" ] && [ -z "$UTF8_RANGE" ]; then
  skip "1: a locale whose [0-9] matches a digit of another script" "none on this host; $UTF8 is used, where the old pattern did not fail either"
fi
if [ -z "$UTF8" ]; then
  skip "1: a limit in the digits of another script" "this host has no UTF-8 locale"
else
  # Arabic-Indic 6 4, fullwidth 6 4, Devanagari 6 4, and a mix with ASCII.
  for odd in $'\xd9\xa6\xd9\xa4' $'\xef\xbc\x96\xef\xbc\x94' $'\xe0\xa5\xac\xe0\xa5\xaa' $'1\xd9\xa6'; do
    expect "1: ($UTF8) non-ASCII digits are the default, no error" "0|$DEFAULT|" "$(_limit "$odd" "$UTF8")"
  done
  expect "1: ($UTF8) ASCII digits are read as before" "0|2097152|" "$(_limit 2 "$UTF8")"
  # The refusal itself, with such a limit: the size check is on, at the default.
  printf 'x\n' >"$TMP/small.log"
  expect "1: ($UTF8) a small log is read under such a limit, no error" "1||" "$(
    rc=0
    e=$(FLEET_LOG_READ_LIMIT_MB=$'\xd9\xa6\xd9\xa4' LC_ALL="$UTF8" bash -c 'source "$1" 2>/dev/null; fleet_log_refused "$2"; rc=$?; echo "$_FLEET_LOG_REFUSAL" >&2; exit $rc' _ "$LIB_DIR/fleet-log-dir.sh" "$TMP/small.log" 2>&1) || rc=$?
    echo "$rc|$e|"
  )"
fi

echo "2. the size edge"
export FLEET_LOG_READ_LIMIT_MB=1
head -c 1048576 /dev/zero >"$TMP/at.log"
head -c 1048577 /dev/zero >"$TMP/over.log"
head -c 1048575 /dev/zero >"$TMP/under.log"
expect "2: one byte under the limit is read" "" "$(fleet_log_refused_reason "$TMP/under.log")"
expect "2: exactly the limit is read" "" "$(fleet_log_refused_reason "$TMP/at.log")"
expect "2: one byte over the limit is refused" "oversize" "$(fleet_log_refused_reason "$TMP/over.log")"
fleet_log_scan begin
expect "2: in a scan, exactly the limit is read" "" "$(fleet_log_refused_reason "$TMP/at.log")"
expect "2: in a scan, one byte over is refused" "oversize" "$(fleet_log_refused_reason "$TMP/over.log")"
fleet_log_scan end

echo "3. a size probe that cannot be used"
_probe() { # <stat body> — three logs in one scan, then a second scan: "answers|stderr lines"
  FLEET_LOG_READ_LIMIT_MB=1 bash -c '
    source "$1" 2>/dev/null
    eval "stat() { $3; }"
    out=""
    fleet_log_scan begin
    for f in under at over; do
      fleet_log_refused "$2/$f.log" && out="$out $f:$_FLEET_LOG_REFUSAL" || out="$out $f:read"
      fleet_log_refused "$2/$f.log" && out="$out $f:$_FLEET_LOG_REFUSAL" || out="$out $f:read"
    done
    fleet_log_scan end
    fleet_log_scan begin
    fleet_log_refused "$2/under.log" && out="$out again:$_FLEET_LOG_REFUSAL" || out="$out again:read"
    fleet_log_scan end
    echo "$out"
  ' _ "$LIB_DIR/fleet-log-dir.sh" "$TMP" "$1" 2>"$TMP/probe.err"
}
for body in 'return 1' 'echo garbage' 'echo 12x' 'echo -5' 'echo; return 0' 'echo "1 2"'; do
  out=$(_probe "$body")
  expect "3: ($body) every log is read, the one over the limit too" " under:read under:read at:read at:read over:read over:read again:read" "$out"
  expect "3: ($body) one stderr line per scan" "2" "$(grep -c 'size of a pipeline log could not be found' "$TMP/probe.err" || true)"
  expect "3: ($body) and no other line" "2" "$(wc -l <"$TMP/probe.err" | tr -d ' ')"
done
out=$(_probe 'command stat "$@"')
expect "3: a probe that works: the limit holds" " under:read under:read at:read at:read over:oversize over:oversize again:read" "$out"
expect "3: a probe that works: no line" "0" "$(wc -l <"$TMP/probe.err" | tr -d ' ')"
# A link, a FIFO, a directory are refused with no size at all.
ln -s "$TMP/under.log" "$TMP/link.log"
expect "3: a link is refused whatever the probe says" "symlink" "$(bash -c 'source "$1" 2>/dev/null; stat() { return 1; }; fleet_log_refused_reason "$2"' _ "$LIB_DIR/fleet-log-dir.sh" "$TMP/link.log" 2>/dev/null)"
unset FLEET_LOG_READ_LIMIT_MB

echo "4. one rule in three places"
K="$TMP/kinds"
mkdir -p "$K"
printf 'a|b|c|d|e\n' >"$K/plain"
: >"$K/empty"
printf 'x\n' >"$K/target"
ln -s "$K/target" "$K/link"
ln -s "$K/nowhere" "$K/dangling"
ln -s "$K" "$K/dirlink"
mkfifo "$K/fifo"
mkdir "$K/dir"
printf 'x\n' >"$K/noread"
chmod 000 "$K/noread"
printf 'x\n' >"$K/readonly"
chmod 400 "$K/readonly"
printf 'x\n' >"$K/exec"
chmod 755 "$K/exec"
KINDS="plain empty link dangling dirlink fifo dir noread readonly exec missing"
if [ -r "$K/noread" ]; then
  skip "4: a file that may not be read" "this user reads a mode 000 file (root)"
  KINDS="plain empty link dangling dirlink fifo dir readonly exec missing"
fi

# The fast path alone: with the size already found within the limit, is the
# answer given before _fleet_log_refusal is called?
_fast() { # <path> — "readable" or "full"
  (
    _fleet_log_refusal() {
      echo full
      _FLEET_LOG_REFUSAL=""
    }
    fleet_log_scan begin
    _FLEET_LOG_SCAN_SEEN[$1]="size-ok"
    if fleet_log_refused "$1"; then :; fi
  )
}
readable_seen=0
refused_seen=0
for kind in $KINDS; do
  p="$K/$kind"
  fast=$(_fast "$p")
  fast="${fast:-readable}"
  _fleet_log_refusal "$p" kind
  rule="${_FLEET_LOG_REFUSAL:-readable}"
  if wz_guard "$p" read 2>/dev/null; then guard=readable; else guard=refused; fi
  # The whole answer inside a scan, by whichever path.
  fleet_log_scan begin
  _FLEET_LOG_SCAN_SEEN[$p]="size-ok"
  if fleet_log_refused "$p"; then whole=refused; else whole=readable; fi
  fleet_log_scan end
  if [ "$kind" = "missing" ]; then
    # Nothing there: nobody refuses it, and the fast path does not claim it.
    expect "4: ($kind) fast path leaves it to the full check" "full" "$fast"
    expect "4: ($kind) kind rule" "readable" "$rule"
    expect "4: ($kind) wz_guard" "readable" "$guard"
    expect "4: ($kind) whole answer" "readable" "$whole"
    continue
  fi
  if [ "$guard" = "readable" ]; then
    readable_seen=$((readable_seen + 1))
    expect "4: ($kind) wz_guard reads it: the fast path answers readable" "readable" "$fast"
    expect "4: ($kind) wz_guard reads it: the kind rule reads it" "readable" "$rule"
    expect "4: ($kind) wz_guard reads it: the whole answer" "readable" "$whole"
  else
    refused_seen=$((refused_seen + 1))
    expect "4: ($kind) wz_guard refuses it: the fast path does not answer" "full" "$fast"
    case "$rule" in
    symlink | not-regular | error) pass "4: ($kind) wz_guard refuses it: the kind rule refuses it ($rule)" ;;
    *) fail "4: ($kind) wz_guard refuses it: the kind rule refuses it" "$rule" ;;
    esac
    expect "4: ($kind) wz_guard refuses it: the whole answer" "refused" "$whole"
  fi
done
[ "$readable_seen" -ge 4 ] && pass "4: readable kinds were driven ($readable_seen)" || fail "4: readable kinds were driven" "$readable_seen"
[ "$refused_seen" -ge 5 ] && pass "4: refused kinds were driven ($refused_seen)" || fail "4: refused kinds were driven" "$refused_seen"

echo "5. inside a scan, an honest log is checked once in full"
out=$(
  calls=0
  eval "$(declare -f _fleet_log_refusal | sed '1s/.*/_real_refusal()/')"
  _fleet_log_refusal() {
    calls=$((calls + 1))
    _real_refusal "$@"
  }
  eval "$(declare -f wz_guard | sed '1s/.*/_real_guard()/')"
  guards=0
  wz_guard() {
    guards=$((guards + 1))
    _real_guard "$@"
  }
  fleet_log_scan begin
  for _ in 1 2 3 4 5 6; do
    if fleet_log_refused "$K/plain"; then echo refused; fi
  done
  echo "full=$calls guard=$guards"
  # Replaced by a link in the middle of the scan: the next check refuses it.
  rm -f "$K/plain"
  ln -s "$K/target" "$K/plain"
  if fleet_log_refused "$K/plain"; then echo "then:$_FLEET_LOG_REFUSAL"; else echo "then:read"; fi
  fleet_log_scan end
)
expect "5: six checks, one full check, one guard call; a link planted later is refused" "full=1 guard=1
then:symlink" "$out"

echo ""
echo "fleet-log-refused-rule: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" -eq 0 ]
