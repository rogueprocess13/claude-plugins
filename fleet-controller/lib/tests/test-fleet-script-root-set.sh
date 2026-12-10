#!/usr/bin/env bash
# test-fleet-script-root-set.sh — with FLEET_SCRIPT_ROOT set, every lookup of
# a pipeline file by a fleet-controller script reads the script root and no
# other folder, in every layout; a file missing from the root is an error
# that names the file and the setting, never a read of another copy.
#
# The unset side is test-fleet-script-root-unset.sh (a frozen fixture). Both
# use the instrumented layouts of script-root-fixture.sh.
#
#   test-fleet-script-root-set.sh            run the checks
#   test-fleet-script-root-set.sh --print    print layout, site and what is read
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=script-root-fixture.sh
source "$TESTS_DIR/script-root-fixture.sh"
FIXTURE="$TESTS_DIR/fixtures/script-root/unset-lookups.tsv"

command -v jq >/dev/null 2>&1 || {
  echo "SKIP: jq not found (the install record is read with it)"
  exit 0
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fsr-set.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

if [ "${1:-}" = "--print" ]; then
  for layout in $FSR_LAYOUTS; do
    fsr_build "$layout" "$WORK/$layout"
    fsr_add_root "$WORK/$layout"
    for site in $FSR_SITES; do
      printf '%s\t%s\t%s\n' "$layout" "$site" "$(fsr_run "$site" FLEET_SCRIPT_ROOT="$FSR_ROOT")"
    done
    rm -rf "${WORK:?}/$layout"
  done
  exit 0
fi

fails=0
fail() {
  echo "FAIL: $*"
  fails=$((fails + 1))
}

# _names <marks> — the file names of a mark list, sorted, one line.
_names() {
  printf '%s\n' "$1" | tr ' ' '\n' | sed 's/:[^:]*$//' | sort -u | paste -sd' ' -
}

# 1. Every layout, every site: the root's copy and nothing else, and the same
# files as a layout where every file is found reads with the setting unset.
n=0
for layout in $FSR_LAYOUTS; do
  fsr_build "$layout" "$WORK/$layout"
  fsr_add_root "$WORK/$layout"
  for site in $FSR_SITES; do
    got=$(fsr_run "$site" FLEET_SCRIPT_ROOT="$FSR_ROOT")
    n=$((n + 1))
    if [ "$got" = none ]; then
      fail "$layout $site: nothing read with the script root set"
      continue
    fi
    other=$(printf '%s\n' "$got" | tr ' ' '\n' | grep -v ':root$' | paste -sd' ' -)
    [ -z "$other" ] || fail "$layout $site: read outside the script root: $other"
    want=$(awk -F'\t' -v s="$site" '$1 == "checkout" && $2 == s {print $3}' "$FIXTURE")
    if [ "$(_names "$got")" != "$(_names "$want")" ]; then
      fail "$layout $site: files read with the root set ($(_names "$got")) are not the files read unset ($(_names "$want"))"
    fi
    if grep -q 'FLEET_SCRIPT_ROOT' "$FSR_ERR"; then
      fail "$layout $site: a missing-file line though the root is whole: $(grep 'FLEET_SCRIPT_ROOT' "$FSR_ERR" | head -1)"
    fi
  done
  # A trailing slash on the value is the same root.
  got=$(fsr_run detect-flow FLEET_SCRIPT_ROOT="$FSR_ROOT/")
  [ "$got" = "ticket-flow/flow.sh:root" ] || fail "$layout detect-flow, value with a trailing slash: $got"
  rm -rf "${WORK:?}/$layout"
done
[ "$fails" -eq 0 ] && echo "PASS: $n lookups (site x layout) read the script root only"

# 2. A root with no file: nothing is read from any other folder, and stderr
# names the file and the setting (never the setting's value).
before=$fails
for layout in checkout installed-home installed-home-named installed-cache; do
  fsr_build "$layout" "$WORK/$layout"
  fsr_add_root "$WORK/$layout" empty
  for site in $FSR_SITES; do
    got=$(fsr_run "$site" FLEET_SCRIPT_ROOT="$FSR_ROOT")
    [ "$got" = none ] || fail "$layout $site, empty root: read $got"
    grep -q 'FLEET_SCRIPT_ROOT is set' "$FSR_ERR" || fail "$layout $site, empty root: stderr does not name the setting"
    if grep -qF "$FSR_ROOT" "$FSR_ERR"; then
      fail "$layout $site, empty root: stderr holds the setting's value"
    fi
    fsr_site_spec "$site"
    for f in $FSR_NEEDS; do
      grep -q "$f is not in the script root" "$FSR_ERR" || fail "$layout $site, empty root: stderr does not name $f"
    done
  done
  rm -rf "${WORK:?}/$layout"
done
[ "$fails" -eq "$before" ] && echo "PASS: a file missing from the root is an error that names it; no other folder is read"

# 3. The function itself.
before=$fails
fsr_build installed-home "$WORK/fn"
fsr_add_root "$WORK/fn"
_fn() {
  env -i PATH="$PATH" HOME="$FSR_HOME" TICKET_LIB_SYNC_CHECK=off "$@" bash -c '
    source "$1/fleet-config.sh" >/dev/null 2>&1
    shift
    fleet_script_root_lib "$@"
  ' _ "$FSR_LIB" "${FN_ARGS[@]}"
}
FN_ARGS=()
out=$(_fn 2>/dev/null)
rc=$?
[ "$rc" -eq 2 ] && [ -z "$out" ] || fail "function, setting unset: rc=$rc out=$out (want 2 and nothing)"
out=$(_fn FLEET_SCRIPT_ROOT= 2>/dev/null)
rc=$?
[ "$rc" -eq 2 ] && [ -z "$out" ] || fail "function, setting empty: rc=$rc out=$out (want 2 and nothing)"
out=$(_fn FLEET_SCRIPT_ROOT="$FSR_ROOT" 2>/dev/null)
[ "$out" = "$FSR_ROOT/lib" ] || fail "function, no file argument: $out"
FN_ARGS=(manifest-read.sh ../ticket-flow/flow.sh)
out=$(_fn FLEET_SCRIPT_ROOT="$FSR_ROOT" 2>/dev/null)
[ "$out" = "$FSR_ROOT/lib" ] || fail "function, two files present: $out"
FN_ARGS=(manifest-read.sh no-such.sh ../ticket-flow/absent.sh)
out=$(_fn FLEET_SCRIPT_ROOT="$FSR_ROOT" 2>"$WORK/fn.err")
rc=$?
[ "$rc" -eq 1 ] && [ -z "$out" ] || fail "function, a file missing: rc=$rc out=$out (want 1 and nothing)"
grep -q '^fleet: lib/no-such.sh is not in the script root' "$WORK/fn.err" || fail "function: no line for lib/no-such.sh"
grep -q '^fleet: ticket-flow/absent.sh is not in the script root' "$WORK/fn.err" || fail "function: no line for ticket-flow/absent.sh"
[ "$(wc -l <"$WORK/fn.err")" -eq 2 ] || fail "function: $(wc -l <"$WORK/fn.err") stderr lines, want one per missing file"
# A directory with the file's name is not the file.
mkdir "$FSR_ROOT/lib/dir.sh"
FN_ARGS=(dir.sh)
_fn FLEET_SCRIPT_ROOT="$FSR_ROOT" >/dev/null 2>&1 && fail "function: a directory counted as the file"
[ "$fails" -eq "$before" ] && echo "PASS: fleet_script_root_lib (unset 2, folder, missing file 1 with one line each)"

# 4. The hold question's cleared environment: with the setting set it gets the
# setting and the root's lib folder; unset it gets neither, as before.
before=$fails
fsr_build installed-home "$WORK/hq"
fsr_add_root "$WORK/hq"
for d in "$FSR_ROOT/lib" "$FSR_HOME/.claude/skills/lib"; do
  cat >"$d/hold-question.sh" <<EOF
#!/usr/bin/env bash
printf '%s|%s|%s\n' "\${FLEET_SCRIPT_ROOT:-unset}" "\${CLAUDE_SKILLS_LIB:-unset}" "\$(env | grep -c .)" >"$WORK/hq.env"
EOF
done
: >"$WORK/hq.env"
fsr_run notify-hold-question FLEET_SCRIPT_ROOT="$FSR_ROOT" CLAUDE_SKILLS_LIB=/elsewhere >/dev/null
got=$(cut -d'|' -f1,2 "$WORK/hq.env")
[ "$got" = "$FSR_ROOT|$FSR_ROOT/lib" ] || fail "hold question, set: environment was '$got'"
: >"$WORK/hq.env"
fsr_run notify-hold-question >/dev/null
got=$(cut -d'|' -f1,2 "$WORK/hq.env")
[ "$got" = "unset|unset" ] || fail "hold question, unset: environment was '$got' (want neither name)"
[ "$fails" -eq "$before" ] && echo "PASS: the hold question gets the setting and the root's lib folder only when the setting is set"

# 5. Kept as it is (plan decision 5): the legacy flow mutex path.
before=$fails
# shellcheck disable=SC2016
grep -qF '$HOME/.claude/skills/ticket-flow/locks/.ticket-flow-' "$FSR_FLEET_LIB/fleet-intervene.sh" ||
  fail "fleet-intervene.sh no longer checks the legacy flow mutex path"
[ "$fails" -eq "$before" ] && echo "PASS: the legacy flow mutex path is still checked"

if [ "$fails" -eq 0 ]; then
  echo "ALL PASSED"
  exit 0
fi
echo "$fails check(s) failed"
exit 1
