#!/usr/bin/env bash
# test-audit-title-similarity.sh — lib/audit-title-similarity.sh: the Jaccard
# score (integer 0–100) on two titles that ticket-audit's duplicate tiers
# (>80, 50–80, <50) and ticket-create's duplicate check read.
#
# The header's contract: lowercase, strip punctuation, word sets,
# intersection over union. Each case runs the real script, once directly
# (ticket-audit: `bash audit-title-similarity.sh A B`) and once sourced inside
# a command substitution (ticket-create: `$(audit_title_similarity A B)`).
#
# Usage: bash test-audit-title-similarity.sh
set -uo pipefail

TS_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TS="$(cd "$TS_TEST_DIR/.." && pwd)/audit-title-similarity.sh"

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}

# score <name> <expected> <title 1> <title 2>: both ways of calling give the
# expected score with exit 0, and the score does not depend on the order.
score() {
  local name="$1" want="$2" a="$3" b="$4" direct sourced swapped rc=0
  direct=$(bash "$TS" "$a" "$b" 2>&1 </dev/null) || rc=$?
  sourced=$(bash -c 'source "$1"; s=$(audit_title_similarity "$2" "$3"); echo "$s"' _ "$TS" "$a" "$b" 2>&1 </dev/null) || rc=$?
  swapped=$(bash "$TS" "$b" "$a" 2>&1 </dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && [ "$direct" = "$want" ] && [ "$sourced" = "$want" ] && [ "$swapped" = "$want" ]; then
    _ok "$name → $want"
  else
    _ko "$name: want $want, direct='$direct' sourced='$sourced' swapped='$swapped' rc=$rc"
  fi
}

echo "=== audit-title-similarity ==="
score "same words" 100 "a b c" "a b c"
score "no word shared" 0 "a b" "c d"
score "same words, other order" 100 "sync user role" "role sync user"
score "case is ignored" 100 "Fix Login Page" "fix login page"
score "a repeated word counts once" 100 "login login page" "login page"
score "extra spaces and tabs" 100 "  login   page " $'login\tpage'
score "2 of 4 words shared" 50 "a b c" "a b d"
score "3 of 5 words shared" 60 "a b c d" "a b c e"
score "1 of 3 words shared, rounded" 33 "a b" "a c"
score "2 of 3 words shared, rounded" 67 "a b c" "a b"
score "5 of 6 words shared, above the merge tier" 83 "a b c d e f" "a b c d e"
score "4 of 5 words shared, at the tier's edge" 80 "a b c d e" "a b c d"

# Punctuation is stripped, not turned into a space (the header: "strip
# punctuation"): a hyphen or slash joins its two words into one.
score "punctuation at a word's edge is dropped" 100 "Fix: login (page)!" "fix login page"
score "a hyphen joins two words: A-B is not 'a b'" 0 "A-B" "a b"
score "a hyphen joins two words: A-B is 'ab'" 100 "A-B" "ab"
score "user/role is one word" 40 "Fix user/role sync" "Fix user role sync"

# A title with no word at all against one with words: nothing is shared. This
# is the way ticket-create calls it (sourced, in a command substitution).
empty_case() {
  local name="$1" a="$2" b="$3" got rc=0
  got=$(bash -c 'source "$1"; s=$(audit_title_similarity "$2" "$3"); echo "$s"' _ "$TS" "$a" "$b" 2>&1 </dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && [ "$got" = 0 ]; then _ok "$name → 0"; else _ko "$name: got '$got' rc=$rc"; fi
}
empty_case "empty title against words (sourced)" "" "login page"
empty_case "words against an empty title (sourced)" "login page" ""
empty_case "only punctuation against words (sourced)" "!!! ---" "login page"

# Two titles with no word at all: nothing to compare is not a match.
empty_case "no word in either title (sourced)" "!!!" "???"
empty_case "two empty titles (sourced)" "" ""
empty_case "two titles with no Latin letter or digit (sourced)" "Привет мир" "Другой текст"

# Run directly (the way ticket-audit's skill text calls it), a title with no
# word still prints a score and exits 0.
direct_case() {
  local name="$1" a="$2" b="$3" got rc=0
  got=$(bash "$TS" "$a" "$b" 2>&1 </dev/null) || rc=$?
  if [ "$rc" -eq 0 ] && [ "$got" = 0 ]; then _ok "$name → 0"; else _ko "$name: got '$got' rc=$rc"; fi
}
direct_case "empty title against words (direct)" "" "login page"
direct_case "words against an empty title (direct)" "login page" ""
direct_case "only punctuation against words (direct)" "!!! ---" "login page"
direct_case "no word in either title (direct)" "!!!" "???"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
