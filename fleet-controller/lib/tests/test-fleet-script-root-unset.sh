#!/usr/bin/env bash
# test-fleet-script-root-unset.sh — with FLEET_SCRIPT_ROOT unset, every lookup
# of a pipeline file by a fleet-controller script reads the same copies, in
# the same order, as before the script-root work changed those lookups.
#
# The fixture fixtures/script-root/unset-lookups.tsv was recorded from the
# code before any of those lookups was changed. This test builds the same
# instrumented layouts (script-root-fixture.sh), runs each lookup in each
# layout and compares the result with the fixture byte for byte. The "unset"
# side is therefore frozen, not computed from the code under test.
#
#   test-fleet-script-root-unset.sh             compare with the fixture
#   test-fleet-script-root-unset.sh --print     print the table, compare nothing
#   test-fleet-script-root-unset.sh --record    rewrite the fixture. Refused when
#       a fleet script differs from the one the fixture was recorded from
#       (unset-lookups.src.sha256), unless --allow-changed-source is given:
#       recording from changed code freezes the change, not the evidence.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=script-root-fixture.sh
source "$TESTS_DIR/script-root-fixture.sh"

FIX_DIR="$TESTS_DIR/fixtures/script-root"
FIXTURE="$FIX_DIR/unset-lookups.tsv"
SRC_SUMS="$FIX_DIR/unset-lookups.src.sha256"
SOURCES="fleet-config.sh fleet-log-dir.sh fleet-notify.sh fleet-feedback.sh fleet-dashboard.sh
fleet-intervene.sh fleet-dispatch.sh fleet-monitor.sh run-score-export.sh fleet-detect.sh
fleet-reconcile.sh fleet-plugin-cache.sh plugin-root.sh"

mode=check
allow_changed=false
for arg in "$@"; do
  case "$arg" in
  --record) mode=record ;;
  --print) mode=print ;;
  --allow-changed-source) allow_changed=true ;;
  *)
    echo "Usage: test-fleet-script-root-unset.sh [--print | --record [--allow-changed-source]]" >&2
    exit 2
    ;;
  esac
done

command -v jq >/dev/null 2>&1 || {
  echo "SKIP: jq not found (the install record is read with it)"
  exit 0
}

_sums() {
  local f
  for f in $SOURCES; do
    printf '%s  %s\n' "$(sha256sum "$FSR_FLEET_LIB/$f" | cut -d' ' -f1)" "$f"
  done
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fsr-unset.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

_table() {
  local layout site
  printf '# Which copy of each pipeline file a fleet-controller lookup reads with\n'
  printf '# FLEET_SCRIPT_ROOT unset, per layout, in the order read ("none": nothing).\n'
  printf '# Recorded by test-fleet-script-root-unset.sh --record; never edited by hand.\n'
  printf '# layout\tsite\tread\n'
  for layout in $FSR_LAYOUTS; do
    fsr_build "$layout" "$WORK/$layout" || return 1
    for site in $FSR_SITES; do
      printf '%s\t%s\t%s\n' "$layout" "$site" "$(fsr_run "$site")"
    done
    rm -rf "${WORK:?}/$layout"
  done
}

_table >"$WORK/table.tsv" || {
  echo "FAIL: could not build the lookup table"
  exit 1
}

case "$mode" in
print)
  cat "$WORK/table.tsv"
  exit 0
  ;;
record)
  if [ -f "$SRC_SUMS" ] && ! $allow_changed && ! _sums | cmp -s - "$SRC_SUMS"; then
    echo "REFUSED: a fleet script differs from the one the fixture was recorded from:" >&2
    _sums | diff "$SRC_SUMS" - | sed -n 's/^> [0-9a-f]*  /  /p' >&2
    echo "Recording now would freeze the changed behaviour. Pass --allow-changed-source only for a change the fixture is meant to accept." >&2
    exit 1
  fi
  mkdir -p "$FIX_DIR"
  cp "$WORK/table.tsv" "$FIXTURE"
  _sums >"$SRC_SUMS"
  echo "recorded: $FIXTURE ($(grep -vc '^#' "$FIXTURE") rows)"
  exit 0
  ;;
esac

if [ ! -f "$FIXTURE" ]; then
  echo "FAIL: fixture missing: $FIXTURE"
  exit 1
fi
rows=$(grep -vc '^#' "$FIXTURE")
if ! cmp -s "$WORK/table.tsv" "$FIXTURE"; then
  echo "FAIL: a lookup reads another copy than recorded (< recorded, > now):"
  diff "$FIXTURE" "$WORK/table.tsv" || true
  exit 1
fi
echo "PASS: $rows lookups (site x layout) read the recorded copies with FLEET_SCRIPT_ROOT unset"

fails=0
# Every site is reached in some layout: a driver that stops before its lookup
# would record "none" everywhere and prove nothing.
for site in $FSR_SITES; do
  if ! awk -F'\t' -v s="$site" '$2 == s && $3 != "none" { found = 1 } END { exit !found }' "$FIXTURE"; then
    echo "FAIL: $site reads nothing in every layout: its driver does not reach the lookup"
    fails=$((fails + 1))
  fi
done
[ "$fails" -eq 0 ] && echo "PASS: every lookup is reached in at least one layout"

# Empty counts as unset.
for layout in checkout installed-home synced-home; do
  fsr_build "$layout" "$WORK/$layout"
  for site in $FSR_SITES; do
    want=$(awk -F'\t' -v l="$layout" -v s="$site" '$1 == l && $2 == s {print $3}' "$FIXTURE")
    got=$(fsr_run "$site" FLEET_SCRIPT_ROOT=)
    if [ "$got" != "$want" ]; then
      echo "FAIL: empty FLEET_SCRIPT_ROOT, $layout $site: got $got, recorded $want"
      fails=$((fails + 1))
    fi
  done
  rm -rf "${WORK:?}/$layout"
done
if [ "$fails" -eq 0 ]; then
  echo "PASS: an empty FLEET_SCRIPT_ROOT is the unset case"
  echo "ALL PASSED"
  exit 0
fi
exit 1
