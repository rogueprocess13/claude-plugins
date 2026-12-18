#!/usr/bin/env bash
# unseen-chars.sh — the one list of characters a person cannot see, for text
# a person or a worker wrote into the wiki (workspace-claude-md). Users:
# lib/workspace-claude-md.sh (inputs, and the marks on the person's screen)
# and lib/wiki-note.sh (note text and `list` rows). Load it by path
# (`source "$SCRIPT_DIR/unseen-chars.sh"`), never by eval.
#
# UNSEEN_CHARS_PY is Python source that a caller puts in front of its own
# program: `python3 -I -c "$UNSEEN_CHARS_PY$PROGRAM"`. It defines
#   unseen(c)              True for a format character (bidi controls,
#                          zero-width characters, soft hyphen), private use,
#                          a surrogate, a line or paragraph separator, a tag
#                          character (U+E0000-E007F), a variation selector
#                          (U+FE00-FE0F, U+E0100-E01EF, U+180B-180F), the
#                          grapheme joiner U+034F, and letters and symbols
#                          that draw as blank (Hangul fillers, Braille blank)
#   unseen_mark(s, keep)   s with every control character shown as <XX>
#                          (<U+XXXX> above U+00FF) and every unseen one as
#                          <U+XXXX>; characters in keep stay as they are
#   UNSEEN_BIDI            the bidirectional controls, for a caller that
#                          removes them instead of refusing them
#
# Variable definitions only; sets no shell option. Tested by
# lib/tests/test-unseen-chars.sh, one table.

# shellcheck disable=SC2034
UNSEEN_CHARS_PY='
import unicodedata as _unseen_ud
UNSEEN_CATEGORIES = {"Cf", "Co", "Cs", "Zl", "Zp"}
UNSEEN_BLANK = {0x034F, 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800}
UNSEEN_BIDI = set(range(0x202A, 0x202F)) | set(range(0x2066, 0x206A)) | {0x061C, 0x200E, 0x200F}
def unseen(c):
    o = ord(c)
    return (_unseen_ud.category(c) in UNSEEN_CATEGORIES or o in UNSEEN_BLANK
            or 0xE0000 <= o <= 0xE007F or 0xE0100 <= o <= 0xE01EF
            or 0xFE00 <= o <= 0xFE0F or 0x180B <= o <= 0x180F)
def unseen_mark(s, keep="\n\t"):
    out = []
    for c in s:
        o = ord(c)
        if c in keep:
            out.append(c)
        elif _unseen_ud.category(c) == "Cc":
            out.append("<%02X>" % o if o < 0x100 else "<U+%04X>" % o)
        elif unseen(c):
            out.append("<U+%04X>" % o)
        else:
            out.append(c)
    return "".join(out)
'
