#!/usr/bin/env bash
# test-script-root-fleet-config.sh — the two lookups of fleet-controller's
# fleet-config.sh (old name: config.sh) in the pipeline's lib:
# check_generation_fence (fence-check.sh) and the top of spawn-helper.sh.
# Both source the first file found beside the plugin or in the home folder.
#
# Unset side: which copy each site sources in each layout, compared with a
# fixture recorded from the code BEFORE the sites were changed
# (fixtures/script-root/unset-fleet-config.tsv). The fixture is frozen: never
# record it again from changed code.
#
# Set side: a copy that runs from the script root (its own folder is
# <FLEET_SCRIPT_ROOT>/lib, by physical path) sources no fleet-config.sh at
# all: not the one beside the root, not a home copy. The fence file is then
# the one the sourced file would have named (the same rule, in line). A copy
# run from any other folder ignores the setting.
#
# The real files are run: each layout gets a copy of the whole lib folder.
#
#   test-script-root-fleet-config.sh            run the checks
#   test-script-root-fleet-config.sh --record   write the fixture (unchanged code only)
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "$TESTS_DIR/../.." && pwd)"
FIXTURE="$TESTS_DIR/fixtures/script-root/unset-fleet-config.tsv"

# row name | places that hold a file | the copy that runs
ROWS="none||plugin
sibling|sibling|plugin
home-skills|home-skills|plugin
home-plugins|home-plugins|plugin
sibling-and-home|sibling home-skills home-plugins|plugin
both-home|home-skills home-plugins|plugin
sibling-old|sibling-old|plugin
home-skills-old|home-skills-old|plugin
home-plugins-old|home-plugins-old|plugin
old-sibling-new-home|sibling-old home-plugins|plugin
root-none||root
root-sibling|sibling|root
root-home-skills|home-skills|root
root-home-plugins-old|home-plugins-old|root
root-sibling-and-home|sibling home-skills|root"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/srfc.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# _mark <file> <label> — a fleet-config.sh that says which copy it is and
# has the functions the two sites call.
_mark() {
  mkdir -p "$(dirname "$1")"
  cat >"$1" <<EOF
_SRFC_MARK="$2"
_fleet_state_dir() { echo "\${FLEET_STATE_DIR:-\${1:-./logs}}"; }
_fleet_fence_file() { echo "\$(_fleet_state_dir "\${2:-./logs}")/\$1-fence"; }
EOF
}

_copy_lib() {
  mkdir -p "$1"
  cp "$PLUGIN_DIR"/lib/*.sh "$1/"
}

# build <places> <runner> <dir> — sets B_HOME, B_ROOT, B_LIB (the lib folder
# of the copy that runs) and B_STATE.
build() {
  local places="$1" runner="$2" dir="$3" place sib
  B_HOME="$dir/home"
  B_ROOT="$dir/top/root"
  B_STATE="$dir/state"
  mkdir -p "$B_HOME" "$B_STATE" "$dir/cwd" "$B_ROOT"
  if [ "$runner" = root ]; then
    B_LIB="$B_ROOT/lib"
    sib="$dir/top/fleet-controller/lib"
  else
    B_LIB="$dir/plugins/ticket-auto-pipeline/lib"
    sib="$dir/plugins/fleet-controller/lib"
  fi
  _copy_lib "$B_LIB"
  for place in $places; do
    case "$place" in
    sibling) _mark "$sib/fleet-config.sh" sibling ;;
    sibling-old) _mark "$sib/config.sh" sibling-old ;;
    home-skills) _mark "$B_HOME/.claude/skills/fleet-controller/lib/fleet-config.sh" home-skills ;;
    home-skills-old) _mark "$B_HOME/.claude/skills/fleet-controller/lib/config.sh" home-skills-old ;;
    home-plugins) _mark "$B_HOME/.claude/plugins/fleet-controller/lib/fleet-config.sh" home-plugins ;;
    home-plugins-old) _mark "$B_HOME/.claude/plugins/fleet-controller/lib/config.sh" home-plugins-old ;;
    esac
  done
}

# run <dir> <lib> <fence|spawn> [NAME=value...] — the label of the copy the
# site sourced, or none. The fence site also prints the fence status, so a
# fence file read from the wrong folder shows.
run() {
  local dir="$1" lib="$2" what="$3"
  shift 3
  if [ "$what" = fence ]; then
    # shellcheck disable=SC2016
    (cd "$dir/cwd" && env -i PATH="$PATH" HOME="$dir/home" LANG=C TICKET_TMP_DIR="$dir/tmp" "$@" \
      bash -c 'source "$1/fence-check.sh"; check_generation_fence TST-1 1 "$2"; echo "${_SRFC_MARK:-none}:$FENCE_CHECK_STATUS"' \
      _ "$lib" "$dir/state" 2>"$dir/err" </dev/null)
  else
    # shellcheck disable=SC2016
    (cd "$dir/cwd" && env -i PATH="$PATH" HOME="$dir/home" LANG=C TICKET_TMP_DIR="$dir/tmp" "$@" \
      bash -c 'source "$1/spawn-helper.sh"; echo "${_SRFC_MARK:-none}"' \
      _ "$lib" 2>"$dir/err" </dev/null)
  fi
}

both() {
  local dir="$1" lib="$2"
  shift 2
  echo "$(run "$dir" "$lib" fence "$@") $(run "$dir" "$lib" spawn "$@")"
}

if [ "${1:-}" = "--record" ]; then
  mkdir -p "$(dirname "$FIXTURE")"
  : >"$FIXTURE"
  while IFS='|' read -r name places runner; do
    [ -n "$name" ] || continue
    build "$places" "$runner" "$WORK/$name"
    echo '{"fenced_generation":5}' >"$B_STATE/TST-1-fence"
    printf '%s\t%s\n' "$name" "$(both "$WORK/$name" "$B_LIB")" >>"$FIXTURE"
    rm -rf "${WORK:?}/$name"
  done <<<"$ROWS"
  echo "recorded $(wc -l <"$FIXTURE") rows in $FIXTURE"
  exit 0
fi

fails=0
fail() {
  echo "FAIL: $*"
  fails=$((fails + 1))
}

[ -f "$FIXTURE" ] || {
  echo "FAIL: fixture missing: $FIXTURE"
  exit 1
}

# The set side is not optional: both sites must read the setting.
for f in fence-check.sh spawn-helper.sh; do
  grep -q 'FLEET_SCRIPT_ROOT' "$PLUGIN_DIR/lib/$f" || fail "$f has no FLEET_SCRIPT_ROOT arm"
done

n=0
while IFS='|' read -r name places runner; do
  [ -n "$name" ] || continue
  dir="$WORK/$name"
  build "$places" "$runner" "$dir"
  # A fence at generation 5: the caller's generation 1 is superseded, so the
  # status shows that the fence file in the state folder was the one read.
  echo '{"fenced_generation":5}' >"$B_STATE/TST-1-fence"
  want=$(awk -F'\t' -v l="$name" '$1 == l {print $2}' "$FIXTURE")
  [ -n "$want" ] || fail "$name: no fixture row"
  # 1. Unset, and set to the empty string: as recorded.
  got=$(both "$dir" "$B_LIB")
  [ "$got" = "$want" ] || fail "unset, $name: got '$got', recorded '$want'"
  got=$(both "$dir" "$B_LIB" FLEET_SCRIPT_ROOT=)
  [ "$got" = "$want" ] || fail "set to the empty string, $name: got '$got', recorded '$want'"
  # 2. Set to a folder that is not this copy's: as recorded.
  got=$(both "$dir" "$B_LIB" FLEET_SCRIPT_ROOT="$dir/no-such-root")
  [ "$got" = "$want" ] || fail "set to a folder that does not exist, $name: got '$got', recorded '$want'"
  if [ "$runner" != root ]; then
    mkdir -p "$B_ROOT/lib"
    got=$(both "$dir" "$B_LIB" FLEET_SCRIPT_ROOT="$B_ROOT")
    [ "$got" = "$want" ] || fail "set, run from another folder, $name: got '$got', recorded '$want'"
  else
    # 3. Set, and the copy runs from the root: no file is sourced, and the
    # fence in the state folder is still the one read.
    status="${want%% *}"
    status="${status#*:}"
    for value in "$B_ROOT" "$B_ROOT/"; do
      got=$(both "$dir" "$B_LIB" FLEET_SCRIPT_ROOT="$value")
      [ "$got" = "none:$status none" ] || fail "set, run from the root, $name: got '$got', expected 'none:$status none'"
    done
    ln -s "$B_ROOT" "$dir/root-link"
    got=$(both "$dir" "$B_LIB" FLEET_SCRIPT_ROOT="$dir/root-link")
    [ "$got" = "none:$status none" ] || fail "set through a link, run from the root, $name: got '$got'"
    # The state folder rule of the file that is no longer sourced:
    # FLEET_CONTROL_STATE_DIR (absolute), else FLEET_STATE_DIR, else the
    # caller's folder.
    mkdir -p "$dir/ctl" "$dir/env-state"
    got=$(run "$dir" "$B_LIB" fence FLEET_SCRIPT_ROOT="$B_ROOT" FLEET_STATE_DIR="$dir/env-state")
    [ "$got" = "none:unfenced" ] || fail "set, run from the root, FLEET_STATE_DIR names an empty folder, $name: got '$got'"
    echo '{"fenced_generation":5}' >"$dir/ctl/TST-1-fence"
    got=$(run "$dir" "$B_LIB" fence FLEET_SCRIPT_ROOT="$B_ROOT" FLEET_STATE_DIR="$dir/env-state" FLEET_CONTROL_STATE_DIR="$dir/ctl/")
    [ "$got" = "none:superseded" ] || fail "set, run from the root, the control folder holds the fence, $name: got '$got'"
    got=$(run "$dir" "$B_LIB" fence FLEET_SCRIPT_ROOT="$B_ROOT" FLEET_STATE_DIR="$dir/env-state" FLEET_CONTROL_STATE_DIR="relative/ctl")
    [ "$got" = "none:unfenced" ] || fail "set, run from the root, a control setting that is not absolute, $name: got '$got'"
  fi
  n=$((n + 1))
  rm -rf "${dir:?}"
done <<<"$ROWS"
[ "$fails" -eq 0 ] && echo "PASS: $n layouts: unset as recorded; set, only a copy run from the root sources no fleet-config.sh"

if [ "$fails" -eq 0 ]; then
  echo "ALL PASSED"
  exit 0
fi
echo "$fails check(s) failed"
exit 1
