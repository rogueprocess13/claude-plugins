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

# 6. A fleet-config.sh from before 0.100.0 beside the new files (a half-done
# update). It has no fleet_script_root_lib and sources fleet-log-dir.sh back.
# Set: no endless load (it was a crash), and nothing is read from the home
# folder. Unset: everything loads as recorded.
before=$fails
fsr_build installed-home "$WORK/old"
fsr_add_root "$WORK/old"
sed '/^fleet_script_root_lib() {$/,/^}$/d' "$FSR_FLEET_LIB/fleet-config.sh" >"$FSR_LIB/fleet-config.sh"
if grep -q '^fleet_script_root_lib()' "$FSR_LIB/fleet-config.sh" || cmp -s "$FSR_FLEET_LIB/fleet-config.sh" "$FSR_LIB/fleet-config.sh"; then
  fail "old fleet-config.sh: the function was not taken out of the copy"
fi
for f in fleet-config.sh fleet-log-dir.sh fleet-notify.sh fleet-dispatch.sh; do
  : >"$FSR_PICK"
  # shellcheck disable=SC2016
  out=$(cd "$FSR_CWD" && env -i PATH="$PATH" HOME="$FSR_HOME" LANG=C TICKET_LIB_SYNC_CHECK=off \
    FLEET_SCRIPT_ROOT="$FSR_ROOT" timeout 30 bash -c 'source "$1" >/dev/null; echo loaded' _ "$FSR_LIB/$f" 2>"$FSR_ERR" </dev/null)
  rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = loaded ] || fail "old fleet-config.sh, set, $f: rc=$rc (139 is the endless load), output '$out'"
  if grep -q ':home$' "$FSR_PICK"; then
    fail "old fleet-config.sh, set, $f: read from the home folder: $(paste -sd' ' "$FSR_PICK")"
  fi
  grep -q 'log-dir.sh is not read (FLEET_SCRIPT_ROOT is set' "$FSR_ERR" || fail "old fleet-config.sh, set, $f: stderr does not say that log-dir.sh is not read"
  [ "$(grep -c 'log-dir.sh is not read' "$FSR_ERR")" -le 1 ] || fail "old fleet-config.sh, set, $f: the line is printed more than once"
done
for site in top-fleet-config top-fleet-log-dir top-fleet-notify top-fleet-dispatch; do
  want=$(awk -F'\t' -v s="$site" '$1 == "installed-home" && $2 == s {print $3}' "$FIXTURE")
  got=$(fsr_run "$site")
  [ "$got" = "$want" ] || fail "old fleet-config.sh, unset, $site: got $got, recorded $want"
done
rm -rf "${WORK:?}/old"
[ "$fails" -eq "$before" ] && echo "PASS: an older fleet-config.sh beside the new files: no endless load, nothing from the home folder; unset as recorded"

# 7. Static: no new lookup of a pipeline file outside a guarded site. Per file
# of fleet-controller/lib and bin: the number of tests of the setting, and the
# number of code lines (comment lines left out) that name a place a pipeline
# file is looked for: the home skills folder, the sibling checkout,
# CLAUDE_SKILLS_LIB, the cache and install-record lookups, plugin_root. Both
# must equal the table. A new lookup changes a count: give it the two arms
# (fleet_script_root_lib in fleet-config.sh) and a site in
# script-root-fixture.sh, then change the table. A code line that is no
# lookup and names one of the places (a message for a person, a log line)
# changes the count too: change the table for it and say so in the change.
# The worker-zone loader block counts one line in each file that has it: the
# file beside the script is loaded, and the folder it names serves only a
# shell with no BASH_SOURCE (zsh), which fleetd never starts.
# bin/fleet-script-root-build.sh: its two lines name the folder inside the
# build target that the pipeline's sync hook wrote, not the home folder.
# Not seen: a path held in a variable that was set in another file or built
# from parts (`$skills/lib`); a lookup in a .py file or in a file outside
# these two folders; a line that only moves between the arms (the count is
# the same); a place named in a comment line. The table counts lines, so it
# does not say that each line is inside an unset arm: sections 1 and 2 show
# that for the sites the fixture lists.
before=$fails
want_table="lib/fleet-config.sh 3 1
lib/fleet-dashboard.sh 2 3
lib/fleet-detect.sh 10 13
lib/fleet-dispatch.sh 5 6
lib/fleet-env-check.sh 0 3
lib/fleet-features.sh 0 0
lib/fleet-feedback.sh 2 3
lib/fleet-intervene.sh 5 8
lib/fleet-log-dir.sh 2 2
lib/fleet-monitor.sh 2 3
lib/fleet-notify.sh 3 9
lib/fleet-plugin-cache.sh 0 2
lib/fleet-reconcile.sh 0 1
lib/fleet-registry.sh 0 0
lib/fleet-store.sh 0 0
lib/fleetd-http.sh 0 0
lib/lib-sync-check.sh 0 2
lib/plugin-root.sh 0 7
lib/run-score-export.sh 1 2
lib/worker-zone.sh 0 1
bin/fleetd-start.sh 0 1
bin/fleet-script-root-build.sh 0 2
bin/fleet-directive-confirm.sh 0 0
bin/fleet-start.sh 0 0"
got_table=""
for f in "$FSR_FLEET_LIB"/*.sh "$FSR_FLEET_LIB"/../bin/*.sh; do
  rel="$(basename "$(dirname "$f")")/$(basename "$f")"
  # shellcheck disable=SC2016
  guards=$(grep -cF '[ -n "${FLEET_SCRIPT_ROOT:-}" ]' "$f")
  places=$(grep -v '^[[:space:]]*#' "$f" | grep -cE '\.claude/skills|ticket-auto-pipeline/|CLAUDE_SKILLS_LIB|fleet_cache_find|tap_cache_find|tap_installed_find|plugin_root ')
  got_table+="$rel $guards $places"$'\n'
done
if [ "$(printf '%s' "$got_table" | sort)" != "$(printf '%s\n' "$want_table" | sort)" ]; then
  fail "a lookup of a pipeline file was added, removed or left unguarded (file, tests of the setting, lines that name a lookup place; < table, > now):"
  diff <(printf '%s\n' "$want_table" | sort) <(printf '%s' "$got_table" | sort) || true
fi
[ "$fails" -eq "$before" ] && echo "PASS: no lookup of a pipeline file outside the counted sites (static, per file)"

if [ "$fails" -eq 0 ]; then
  echo "ALL PASSED"
  exit 0
fi
echo "$fails check(s) failed"
exit 1
