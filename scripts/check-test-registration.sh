#!/usr/bin/env bash
# check-test-registration.sh — CI drift gate: every test file on disk must be
# run by the Makefile, and every test file the Makefile runs must exist.
#
# Test files are not auto-discovered: each one needs a line in a make target
# by hand. A file that is never registered passes review, never runs in CI,
# and gives false confidence. This gate turns that silent gap into a red build.
#
# What counts as a test file (relative to the repo root):
#   - any  test-*.sh            (bash test suites — lib/tests, plugin test dirs)
#   - any  test_*.py            (pytest modules — fleetd, ticket-auto)
#   - any  */tests/phase*.sh    (ticket-flow phase runners)
# Skipped: anything under a fixtures/ directory, .git, .claude, node_modules.
#
# What counts as "registered": `make test` runs the file. The gate asks make
# (`make -n`) for the recipes of the `test` target, of its prerequisites (the
# gates) and of the targets `print-test-targets` names (the list that
# scripts/run-tests.sh and CI's shards run), keeps the lines run-tests.sh
# keeps, and reads each one's test file as run-tests.sh does: the path after
# `bash` or `python3 -m pytest` (a leading "./" or the repo root is ignored).
# A path in a comment, an echo line, a lint or format list, or a target that
# `make test` does not reach does not count.
#
# The "must exist" side still reads every word on a non-comment Makefile line.
#
# Usage:
#   check-test-registration.sh [--root DIR] [--makefile FILE]
#
# Exit codes:
#   0  every test file is registered and every registered test file exists
#   1  drift: unregistered test file(s) and/or registered file(s) missing
#   2  usage error (bad flag, missing root or Makefile)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MAKEFILE=""

while [ $# -gt 0 ]; do
  case "$1" in
  --root)
    [ $# -ge 2 ] || {
      echo "check-test-registration: --root needs a value" >&2
      exit 2
    }
    ROOT="$2"
    shift 2
    ;;
  --makefile)
    [ $# -ge 2 ] || {
      echo "check-test-registration: --makefile needs a value" >&2
      exit 2
    }
    MAKEFILE="$2"
    shift 2
    ;;
  *)
    echo "check-test-registration: unknown argument: $1" >&2
    exit 2
    ;;
  esac
done

[ -d "$ROOT" ] || {
  echo "check-test-registration: root not found: $ROOT" >&2
  exit 2
}
[ -n "$MAKEFILE" ] || MAKEFILE="$ROOT/Makefile"
[ -f "$MAKEFILE" ] || {
  echo "check-test-registration: Makefile not found: $MAKEFILE" >&2
  exit 2
}

# Test-file shape, shared by the disk scan and the stale-registration check.
_is_test_path() {
  case "$1" in
  */fixtures/*) return 1 ;;
  test-*.sh | */test-*.sh | test_*.py | */test_*.py | */tests/phase*.sh) return 0 ;;
  *) return 1 ;;
  esac
}

# Disk side: every test file under ROOT, as a sorted repo-relative path list.
on_disk="$(
  cd "$ROOT" &&
    find . \( -name .git -o -name .claude -o -name node_modules -o -name fixtures \) -prune -o \
      -type f \( -name 'test-*.sh' -o -name 'test_*.py' -o -path '*/tests/phase*.sh' \) -print |
    sed 's|^\./||' | LC_ALL=C sort -u
)"

# Makefile side, what runs: the test file of every command `make test` runs.
MAKEFILE="$(cd "$(dirname "$MAKEFILE")" && pwd)/$(basename "$MAKEFILE")"
_make() { make -s --no-print-directory -C "$ROOT" -f "$MAKEFILE" "$@"; }
targets="$(_make print-test-targets 2>/dev/null || true)"
# shellcheck disable=SC2086 # a list of target names
recipes="$(_make -n test $targets 2>&1)" || {
  echo "check-test-registration: make cannot list the recipes of: test $targets" >&2
  echo "$recipes" >&2
  exit 2
}
run="$(
  awk '{ if (sub(/\\$/, "")) { buf = buf $0; next } print buf $0; buf = "" }' <<<"$recipes" |
    grep -vE '^[[:space:]]*(echo|#)' | sed -E 's/[[:space:]]#.*$//' |
    grep -oE '(^|[[:space:]])(bash|python3 -m pytest)[[:space:]]+[^[:space:]]+' |
    sed -E -e 's/^[[:space:]]*(bash|python3 -m pytest)[[:space:]]+//' \
      -e "s|^$(cd "$ROOT" && pwd -P)/||" -e "s|^$ROOT/||" -e 's|^(\./)+||' | LC_ALL=C sort -u || true
)"

# Makefile side, what is named: every word on a non-comment line, normalised.
registered="$(
  awk '!/^[[:space:]]*#/ { for (i = 1; i <= NF; i++) print $i }' "$MAKEFILE" |
    sed -e 's|^\$(CURDIR)/||' -e 's|^\./||' | LC_ALL=C sort -u
)"

drift=0

while IFS= read -r f; do
  [ -n "$f" ] || continue
  if ! grep -qxF -- "$f" <<<"$run"; then
    echo "UNREGISTERED: $f — add it to a test target in $(basename "$MAKEFILE") (make test does not run it)" >&2
    drift=1
  fi
done <<<"$on_disk"

while IFS= read -r w; do
  [ -n "$w" ] || continue
  _is_test_path "$w" || continue
  if [ ! -f "$ROOT/$w" ]; then
    echo "MISSING: $w is registered in $(basename "$MAKEFILE") but does not exist" >&2
    drift=1
  fi
done <<<"$registered"

if [ "$drift" -ne 0 ]; then
  echo "check-test-registration: FAIL — Makefile and on-disk test files disagree" >&2
  exit 1
fi

count="$(grep -c . <<<"$on_disk" || true)"
echo "check-test-registration: OK — $count test files, all registered"
