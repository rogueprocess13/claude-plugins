#!/usr/bin/env bash
# test-control-facts-off-autonomy.sh — frozen fixture autonomy.tsv
# (control-recorded-facts slice 0, design "Frozen fixtures").
#
# autonomy_effective, autonomy_recorded and the `autonomy.sh effective` CLI
# over a corpus of pipeline logs (no line, one line, a later looser or
# stricter line, malformed values, a missing log). Recorded on main; later
# slices must reproduce it with FLEET_CONTROL_FACTS and
# FLEET_CONTROL_FACTS_DIR unset.
#
#   test-control-facts-off-autonomy.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"

CFF_NAME=autonomy.tsv
CFF_KIND=file
CFF_SOURCES="lib/autonomy.sh"

# name<TAB>autonomy values, comma separated, in log order ("-" = no line;
# "<missing>" = no log file; "<other>" = an unrelated line only).
CASES='no-line	-
missing-log	<missing>
other-lines	<other>
auto	auto
semi-auto	semi-auto
manual	manual
auto-then-semi	auto,semi-auto
semi-then-auto	semi-auto,auto
manual-then-auto	manual,auto
auto-then-manual	auto,manual
auto-auto	auto,auto
trailing-blank	auto\x20\t
crlf	auto\r
unknown-word	fully-auto
empty-value
pipe-in-value	auto|extra
upper-case	AUTO
auto-then-unknown	auto,bogus
semi-then-semi	semi-auto,semi-auto'

_cff_record() {
  local out="$1" name vals log rc_fn rc_cli eff cli rec v
  {
    printf '# autonomy.sh with FLEET_CONTROL_FACTS unset, per log. Recorded by\n'
    printf '# test-control-facts-off-autonomy.sh --record; never edited by hand.\n'
    printf '# case\tlog_values\teffective\trecorded_rc\tcli_out\tcli_rc\n'
  } >"$out"
  while IFS=$'\t' read -r name vals; do
    log="$CFF_WORK/$name-pipeline.log"
    rm -f "$log"
    case "$vals" in
    '<missing>') ;;
    '<other>') printf '2026-06-05T10:00:00Z|META|schema|info|1\n2026-06-05T10:00:00Z|GATE|gate|done|x\n' >"$log" ;;
    -) printf '2026-06-05T10:00:00Z|META|schema|info|1\n' >"$log" ;;
    *)
      printf '2026-06-05T10:00:00Z|META|schema|info|1\n' >"$log"
      IFS=',' read -r -a _vs <<<"$vals"
      [ "${#_vs[@]}" -gt 0 ] || _vs=("")
      for v in "${_vs[@]}"; do
        printf '2026-06-05T10:00:01Z|META|autonomy|info|%b\n' "$v" >>"$log"
      done
      ;;
    esac
    eff=$(
      # shellcheck source=../autonomy.sh
      source "$CFF_LIB_DIR/autonomy.sh"
      autonomy_effective "$log"
    )
    rc_fn=$(
      source "$CFF_LIB_DIR/autonomy.sh"
      autonomy_recorded "$log"
      echo $?
    )
    rc_cli=0
    cli=$(bash "$CFF_LIB_DIR/autonomy.sh" effective "$log" 2>&1) || rc_cli=$?
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$vals" "$eff" "$rc_fn" "$cli" "$rc_cli" >>"$out"
  done <<<"$CASES"
}

cff_main "$@"
