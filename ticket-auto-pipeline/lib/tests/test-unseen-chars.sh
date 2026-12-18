#!/usr/bin/env bash
# test-unseen-chars.sh — lib/unseen-chars.sh, the one list of characters a
# person cannot see (used by workspace-claude-md.sh and wiki-note.sh). One
# table: code point, whether unseen() is true, and unseen_mark()'s output.
# Usage: bash test-unseen-chars.sh
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
# shellcheck source=../unseen-chars.sh
source "$LIB_DIR/unseen-chars.sh"

PASS=0
FAIL=0

# code point (hex) | unseen | mark
TABLE='
0041|0|A
00E9|0|é
4E2D|0|中
1F600|0|😀
0007|0|<07>
007F|0|<7F>
0085|0|<85>
00AD|1|<U+00AD>
034F|1|<U+034F>
061C|1|<U+061C>
115F|1|<U+115F>
1160|1|<U+1160>
180B|1|<U+180B>
180F|1|<U+180F>
200B|1|<U+200B>
200D|1|<U+200D>
200E|1|<U+200E>
2028|1|<U+2028>
2029|1|<U+2029>
202E|1|<U+202E>
2060|1|<U+2060>
2066|1|<U+2066>
2800|1|<U+2800>
3164|1|<U+3164>
E000|1|<U+E000>
FE00|1|<U+FE00>
FE0F|1|<U+FE0F>
FEFF|1|<U+FEFF>
FFA0|1|<U+FFA0>
E0001|1|<U+E0001>
E0041|1|<U+E0041>
E007F|1|<U+E007F>
E0100|1|<U+E0100>
E01EF|1|<U+E01EF>
'

# shellcheck disable=SC2016
PROG='
import sys
for line in sys.stdin.read().split("\n"):
    if not line:
        continue
    cp, want, mark = line.split("|")
    c = chr(int(cp, 16))
    got = "1" if unseen(c) else "0"
    m = unseen_mark(c)
    print("%s %s" % (cp, "ok" if got == want and m == mark else "BAD unseen=%s mark=%r" % (got, m)))
# newline and tab are kept by default and marked when keep is empty
print("keep %s" % ("ok" if unseen_mark("a\n\tb") == "a\n\tb" and unseen_mark("\t", keep="") == "<09>" else "BAD"))
print("bidi %s" % ("ok" if UNSEEN_BIDI >= {0x202A, 0x202E, 0x2066, 0x2069, 0x061C, 0x200E, 0x200F} and 0x200B not in UNSEEN_BIDI else "BAD"))
'

while read -r cp result; do
  if [ "$result" = ok ]; then
    ((PASS++)) || true
  else
    echo "FAIL: $cp $result"
    ((FAIL++)) || true
  fi
done < <(printf '%s' "$TABLE" | python3 -I -c "$UNSEEN_CHARS_PY$PROG")

# Both users load the helper by path, never keep their own list.
for f in workspace-claude-md.sh wiki-note.sh; do
  if grep -qF 'source "$SCRIPT_DIR/unseen-chars.sh"' "$LIB_DIR/$f" && ! grep -qE 'hidden = \{|blank = \{' "$LIB_DIR/$f"; then
    ((PASS++)) || true
  else
    echo "FAIL: $f does not use lib/unseen-chars.sh alone"
    ((FAIL++)) || true
  fi
done

echo "unseen-chars: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
