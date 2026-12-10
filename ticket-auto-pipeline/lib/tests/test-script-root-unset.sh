#!/usr/bin/env bash
# test-script-root-unset.sh — with FLEET_SCRIPT_ROOT unset, every lookup the
# script-root work changes takes the same copy it took before that work.
#
# The fixture fixtures/script-root/unset-lookups.tsv was recorded from the
# code before any of those lookups was changed. This test builds the same
# instrumented layouts (script-root-fixture.sh), asks each lookup for its
# whole order in each layout, and compares the result with the fixture byte
# for byte. The lookups' "unset" side is therefore frozen, not computed from
# the code under test.
#
#   test-script-root-unset.sh             compare with the fixture
#   test-script-root-unset.sh --print     print the table, compare nothing
#   test-script-root-unset.sh --record    rewrite the fixture. Refused when a
#       looked-up script differs from the one the fixture was recorded from
#       (unset-lookups.src.sha256), unless --allow-changed-source is given:
#       recording from changed code freezes the change, not the evidence.
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=script-root-fixture.sh
source "$TESTS_DIR/script-root-fixture.sh"

FIX_DIR="$TESTS_DIR/fixtures/script-root"
FIXTURE="$FIX_DIR/unset-lookups.tsv"
SRC_SUMS="$FIX_DIR/unset-lookups.src.sha256"
SOURCES="lib/events.sh lib/board-drivers/linear.sh lib/board-drivers/recorder.sh lib/linear-labels.sh
lib/ticket-preamble.sh lib/gate-check.sh lib/flow-run.sh lib/pipeline-finalize.sh
lib/plugin-cache.sh lib/plugin-root.sh skills/ticket-flow/outbox-drain.sh"

mode=check
allow_changed=false
for arg in "$@"; do
  case "$arg" in
  --record) mode=record ;;
  --print) mode=print ;;
  --allow-changed-source) allow_changed=true ;;
  *)
    echo "Usage: test-script-root-unset.sh [--print | --record [--allow-changed-source]]" >&2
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
    printf '%s  %s\n' "$(sha256sum "$SRF_PLUGIN_DIR/$f" | cut -d' ' -f1)" "$f"
  done
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/srf-unset.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

_table() {
  local layout site
  printf '# Which copy each lookup takes with FLEET_SCRIPT_ROOT unset, per layout.\n'
  printf '# Recorded by test-script-root-unset.sh --record; never edited by hand.\n'
  printf '# A chain is the lookup order: each copy taken is put aside and the\n'
  printf '# lookup is asked again. "!absent": the lookup named a file not there.\n'
  printf '# layout\tsite\tchain\n'
  srf_drivers "$WORK/drivers" || return 1
  for layout in $SRF_LAYOUTS; do
    srf_build "$layout" "$WORK/$layout" || return 1
    for site in $(srf_site_names); do
      printf '%s\t%s\t%s\n' "$layout" "$site" "$(srf_chain "$site" "$WORK/drivers")"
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
    echo "REFUSED: a looked-up script differs from the one the fixture was recorded from:" >&2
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
if cmp -s "$WORK/table.tsv" "$FIXTURE"; then
  echo "PASS: $rows lookups (site x layout) take the recorded copy with FLEET_SCRIPT_ROOT unset"
  # Empty counts as unset.
  srf_drivers "$WORK/drivers" >/dev/null
  fails=0
  for layout in checkout installed-home; do
    srf_build "$layout" "$WORK/$layout"
    for site in $(srf_site_names); do
      want=$(awk -F'\t' -v l="$layout" -v s="$site" '$1 == l && $2 == s {print $3}' "$FIXTURE")
      got=$(srf_chain "$site" "$WORK/drivers" FLEET_SCRIPT_ROOT=)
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
fi
echo "FAIL: a lookup takes another copy than recorded (< recorded, > now):"
diff "$FIXTURE" "$WORK/table.tsv" || true
exit 1
