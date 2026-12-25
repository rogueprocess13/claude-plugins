#!/usr/bin/env bash
# test-skill-preamble-fetch.sh — the get_issue pattern of the two skill
# preambles (lib/skill-preamble.md, lib/skill-preamble-auto.md).
#
# linear_graphql prints its retry notices on stderr. The pattern captures the
# issue JSON in _raw, so a fetch that succeeds after a retry must leave _raw
# as JSON alone: text of stderr in front of it makes every later jq fail on a
# good fetch.
#
# Each test runs the block as the file has it, with a stub linear-api.sh
# under a scratch HOME. No network, no model.
#
# Usage: bash test-skill-preamble-fetch.sh [test_name_filter]
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0
FILTER="${1:-}"
SCRATCH=$(mktemp -d)
_cleanup() {
  if [ -d "$SCRATCH" ]; then rm -r "$SCRATCH"; fi
}
trap _cleanup EXIT

_run() {
  local name="$1"
  [ -z "$FILTER" ] || [[ "$name" == *"$FILTER"* ]] || return 0
  if "$name"; then
    PASS=$((PASS + 1))
    echo "PASS: $name"
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $name"
  fi
}

# _block <file> — the first fenced bash block after the get_issue pattern's
# heading line, without its fences.
_block() {
  local start
  start=$(grep -n '^\*\*get_issue failure pattern:\*\*' "$1" | head -1 | cut -d: -f1)
  [ -n "$start" ] || return 1
  tail -n +"$start" "$1" | sed -n '/^```bash$/,/^```$/p' | sed '/^```$/q' | sed '1d;$d'
}

# _home <mode> — a scratch HOME whose linear-api.sh answers like a fetch that
# needed one retry (mode retry) or that failed (mode fail).
_home() {
  local d
  d=$(mktemp -d -p "$SCRATCH")
  mkdir -p "$d/.claude/skills/lib"
  cat >"$d/.claude/skills/lib/linear-api.sh" <<STUB
get_issue() {
  echo "linear_graphql: transient error (attempt 1/3, http=502), retrying in 1s" >&2
  [ "$1" = retry ] || return 1
  echo '{"id":"abc","identifier":"TST-1","labels":{"nodes":[]}}'
}
require_issue_payload() { echo "\$1" | jq -e '.id != null' >/dev/null; }
STUB
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/hb.txt"\n' "$d" >"$d/.claude/skills/lib/hb-wrap.sh"
  chmod +x "$d/.claude/skills/lib/hb-wrap.sh"
  echo "$d"
}

# _fetch <file> <mode> — runs the block; prints "<rc>" then _raw.
_fetch() {
  local home block
  home=$(_home "$2")
  block=$(_block "$1") || return 1
  [ -n "$block" ] || return 1
  HOME="$home" bash -c "hb_retry() { ~/.claude/skills/lib/hb-wrap.sh retry \"\$@\"; }
$block
echo \"\$_rc\"
printf '%s\n' \"\$_raw\"" 2>/dev/null
}

_raw_is_json_after_a_retry() {
  local out
  out=$(_fetch "$1" retry) || return 1
  [ "$(head -1 <<<"$out")" = "0" ] || return 1
  [ "$(tail -n +2 <<<"$out" | jq -r '.id' 2>/dev/null)" = "abc" ]
}

test_preamble_auto_raw_is_json_after_a_retry() {
  _raw_is_json_after_a_retry "$LIB_DIR/skill-preamble-auto.md"
}

test_preamble_raw_is_json_after_a_retry() {
  _raw_is_json_after_a_retry "$LIB_DIR/skill-preamble.md"
}

# A failed fetch is still a failure with its record.
test_preamble_failed_fetch_is_still_reported() {
  local f out home
  for f in skill-preamble-auto.md skill-preamble.md; do
    home=$(_home fail)
    out=$(HOME="$home" bash -c "hb_retry() { ~/.claude/skills/lib/hb-wrap.sh retry \"\$@\"; }
$(_block "$LIB_DIR/$f")
echo \"\$_rc\"" 2>/dev/null) || return 1
    [ "$(tail -1 <<<"$out")" = "1" ] || return 1
    grep -q 'get-issue fail' "$home/hb.txt" || return 1
  done
}

# No capture of a linear-api.sh answer in either file merges stderr into it.
test_preamble_no_capture_merges_stderr() {
  local f
  for f in skill-preamble-auto.md skill-preamble.md; do
    ! grep -n -A6 '^_raw=\$(bash -c' "$LIB_DIR/$f" | grep -E '^[0-9]+[:-](_raw=.*|") 2>&1\)' || return 1
  done
}

for t in $(declare -F | cut -d' ' -f3 | grep '^test_'); do
  _run "$t"
done

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
