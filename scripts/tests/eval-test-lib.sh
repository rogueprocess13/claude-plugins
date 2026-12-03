#!/usr/bin/env bash
# eval-test-lib.sh — shared setup for test-eval-grade.sh and test-eval-run.sh:
# a throwaway copy of the DoR eval group and the lib its adapters source, and a
# stub `claude` (fixtures/eval-stub-claude.sh). Sourced, not run.
#
# Sets ROOT (this repository), R (the copy's root, with an eval-unowned.tsv),
# GRP, GD (the copied group
# directory), STUB, CACHE (a scratch directory outside /tmp and outside R, as
# eval-run.sh requires of EVAL_TMPDIR), and ok/bad/PASS/FAIL.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
STUB="$ROOT/scripts/tests/fixtures/eval-stub-claude.sh"
GRP=ticket-auto-pipeline/dor-semantic
TMP="$(mktemp -d)"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/claude-plugins-eval-test.$$"
mkdir -p "$CACHE"
trap 'rm -rf "$TMP" "$CACHE"' EXIT
R="$TMP/repo"
mkdir -p "$R/ticket-auto-pipeline/lib"
cp -r "$ROOT/ticket-auto-pipeline/evals" "$ROOT/ticket-auto-pipeline/agents" "$R/ticket-auto-pipeline/"
rm -rf "$R/ticket-auto-pipeline/evals/results"
# The copy starts unstamped: the tests write their own stamps with the stub.
find "$R/ticket-auto-pipeline/evals" -name stamp.tsv -delete
(cd "$ROOT/ticket-auto-pipeline/lib" && find . -maxdepth 1 -type f -exec cp {} "$R/ticket-auto-pipeline/lib/" \;)
GD="$R/ticket-auto-pipeline/evals/dor-semantic"
# Every agent of the copy but the DoR one is listed as unowned, so the stamp
# gate (check-eval-stamp.sh --root "$R") starts clean.
mkdir -p "$R/scripts"
for f in "$R"/ticket-auto-pipeline/agents/*.md; do
  [ "$(basename "$f")" = dor-semantic-agent.md ] || printf 'ticket-auto-pipeline/agents/%s\ta phase agent\n' "$(basename "$f")"
done >"$R/scripts/eval-unowned.tsv"
C27=scan-27-planned-all-none-miss
C25=scan-25-td-chore
C28=scan-28-threshold-only-none
S27=sens-27-no-test-data-gap

PASS=0
FAIL=0
ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
# check <name> <want-rc> <got-rc> <output> [<grep -E pattern the output must hold>]
check() {
  local name="$1" want="$2" got="$3" out="$4" pat="${5:-}"
  if [ "$got" != "$want" ]; then
    bad "$name: rc $got, want $want: $(tail -3 <<<"$out" | tr '\n' ' ')"
  elif [ -n "$pat" ] && ! grep -qE -e "$pat" <<<"$out"; then
    bad "$name: output lacks /$pat/: $(tail -3 <<<"$out" | tr '\n' ' ')"
  else
    ok "$name"
  fi
}
