#!/usr/bin/env bash
# test-audit-comment-guard.sh — the real lib/audit-comment-guard.sh (the
# idempotency guard of ticket-audit-exec) and the real `ticket-audit-exec.sh
# start` on top of it.
#
# Only the tracker is a stub: a lib copy holds the real guard and the real
# ticket-audit-exec.sh beside a linear-api.sh whose get_comments prints the
# file $GUARD_COMMENTS (or fails when $GUARD_FETCH_FAIL is set). The other
# audit-exec tests replace the guard itself, so they cannot see a change in
# its marker text, its jq filter or its exit codes.
#
# Usage: bash test-audit-comment-guard.sh
set -eo pipefail

CG_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CG_LIB_DIR="$(cd "$CG_TEST_DIR/.." && pwd)"

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
_same() {
  if [ "$2" = "$3" ]; then _ok "$1"; else _ko "$1 (expected '$2', got '$3')"; fi
}

WS=$(mktemp -d)
WS=$(cd "$WS" && pwd -P)
trap 'rm -rf "$WS"' EXIT
export HOME="$WS/home" AUDIT_DIR="$WS/audit"
unset LINEAR_API_KEY
mkdir -p "$HOME" "$WS/lib"
cp "$CG_LIB_DIR/audit-comment-guard.sh" "$CG_LIB_DIR/ticket-audit-exec.sh" "$CG_LIB_DIR/config.sh" "$WS/lib/"
cat >"$WS/lib/linear-api.sh" <<'EOF'
# Stub of the tracker only. The asked ticket id goes to $GUARD_ASKED.
get_comments() {
  [ -z "${GUARD_ASKED:-}" ] || printf '%s\n' "$1" >>"$GUARD_ASKED"
  [ -z "${GUARD_FETCH_FAIL:-}" ] || {
    echo "get_comments: stub failure" >&2
    return 1
  }
  cat "$GUARD_COMMENTS"
}
EOF
export GUARD_COMMENTS="$WS/comments.json" GUARD_ASKED="$WS/asked"

_comments() { # <body>... -> the array get_comments returns
  jq -n '$ARGS.positional | to_entries | map({id: "c\(.key)", body: .value, createdAt: "2026-06-07T12:00:00Z"})' \
    --args "$@" >"$GUARD_COMMENTS"
}
_guard() { # <ticket> <source> -> exit code
  local rc=0
  bash "$WS/lib/audit-comment-guard.sh" "$@" >/dev/null 2>&1 </dev/null || rc=$?
  echo "$rc"
}

echo "=== the guard's answer ==="
_comments "A first note." $'Split candidate: too large.\n\n---\nSource: m-abc:WIL-78:structural'
: >"$GUARD_ASKED"
_same "marker in a comment: 0 (skip)" 0 "$(_guard WIL-78 m-abc:WIL-78:structural)"
_same "the comments of the given ticket are read" WIL-78 "$(cat "$GUARD_ASKED")"
_same "another kind for the same ticket: 1 (post)" 1 "$(_guard WIL-78 m-abc:WIL-78:needs-info)"
_same "another source: 1 (post)" 1 "$(_guard WIL-78 other:WIL-78:structural)"
# The marker is the text `Source: <id>`: the id alone, or the id behind
# another word, is no marker.
_comments "See m-abc:WIL-78:structural for the details." "Sources m-abc:WIL-78:structural" "Source:m-abc:WIL-78:structural"
_same "the id without 'Source: ' before it: 1 (post)" 1 "$(_guard WIL-78 m-abc:WIL-78:structural)"
_comments "one" "two" "three"
_same "comments, none with the marker: 1 (post)" 1 "$(_guard WIL-78 m-abc:WIL-78:structural)"
_comments
_same "no comments: 1 (post)" 1 "$(_guard WIL-78 m-abc:WIL-78:structural)"
_comments "one" "two" "Source: m-abc:WIL-78:structural"
_same "marker in the last of three comments: 0 (skip)" 0 "$(_guard WIL-78 m-abc:WIL-78:structural)"
# Pins today's behaviour, a limit docs/tracker-read-classification.md states
# ("lib/audit-comment-guard.sh:32": a failed read is read as no comments, so
# the answer is "post"). It changes if the owner gives "could not check" its
# own code.
_comments "Source: m-abc:WIL-78:structural"
_same "comments not read: 1 (post), the stated limit" 1 "$(GUARD_FETCH_FAIL=1 _guard WIL-78 m-abc:WIL-78:structural)"
_same "no source id: usage, 2" 2 "$(_guard WIL-78)"
_same "no arguments: usage, 2" 2 "$(_guard)"
mv "$WS/lib/linear-api.sh" "$WS/lib/linear-api.sh.off"
_same "no linear-api.sh beside the guard: 2" 2 "$(_guard WIL-78 m-abc:WIL-78:structural)"
mv "$WS/lib/linear-api.sh.off" "$WS/lib/linear-api.sh"

echo "=== ticket-audit-exec.sh start, with the real guard ==="
_rec() {
  mkdir -p "$AUDIT_DIR/recommendations"
  REC="$AUDIT_DIR/recommendations/m-1.md"
  cat >"$REC" <<'EOF'
# Audit Recommendations: m (2026-06-07)
Source: m-abc
Generated: 2026-06-07T12:00:00Z
Phase: needs-info-done

## Needs Info (run 1 — delegate to ticket-critique)
- [x] WIL-77 — needs-info: scope unclear

## Structural (run 2 — post comments only)
- [ ] WIL-78 — split candidate: too large
- [ ] WIL-79 — split candidate: two outcomes
- [ ] WIL-80 — merge candidate: same as WIL-78
EOF
}
_start() { bash "$WS/lib/ticket-audit-exec.sh" start "$REC" "$1" m-abc "$2" </dev/null 2>/dev/null | tail -1; }
_rec
# The comment the skill posts ends with `Source: {SOURCE_ID}:{TICKET_ID}:structural`.
_comments $'**Audit finding**\n\nSplit candidate: too large.\n\n---\nSource: m-abc:WIL-78:structural'
_same "start: the ticket's comment is there: DEDUP" DEDUP "$(_start WIL-78 structural)"
grep -qx -- '- \[x\] WIL-78 — split candidate: too large' "$REC" && _ok "start: DEDUP marks the item done" ||
  _ko "start: item after DEDUP: $(grep 'WIL-78' "$REC")"
_same "start: a comment of another ticket: PROCEED" PROCEED "$(_start WIL-79 structural)"
grep -qx -- '- \[>\] WIL-79 — split candidate: two outcomes' "$REC" && _ok "start: PROCEED leaves the item in work" ||
  _ko "start: item after PROCEED: $(grep 'WIL-79' "$REC")"
# The kind is part of the marker: the needs-info comment of run 1 is no
# structural comment.
_comments $'Needs info: scope unclear.\n\n---\nSource: m-abc:WIL-80:needs-info'
_same "start: the ticket's comment of the other kind: PROCEED" PROCEED "$(_start WIL-80 structural)"
grep -qx -- '- \[>\] WIL-80 — merge candidate: same as WIL-78' "$REC" && _ok "start: the other kind's comment leaves the item in work" ||
  _ko "start: item after the other kind's comment: $(grep '^- .* WIL-80' "$REC")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
