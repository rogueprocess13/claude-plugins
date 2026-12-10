#!/usr/bin/env bash
# test-script-root-drain-notify.sh — outbox-drain.sh's lookup of
# fleet-controller's fleet-notify.sh (_outbox_drain_resolve_fleet_notify),
# the one lookup of script-root completion parts 1 and 2 left alone.
#
# Unset side: which copy the lookup takes in each layout, compared with a
# fixture recorded from the code BEFORE the lookup was changed
# (fixtures/script-root/unset-drain-notify.tsv). The fixture is frozen: never
# record it again from changed code.
#
# Set side: a drain that runs from the script root (its own folder is
# <FLEET_SCRIPT_ROOT>/ticket-flow) looks for the file nowhere, says so in one
# stderr line, and reads neither the home plugin folder nor the install
# record. A copy run from any other folder ignores the setting.
#
# The function is driven as a slice of its own text: the file around it
# resolves a lib folder and sources it when loaded.
#
#   test-script-root-drain-notify.sh            run the checks
#   test-script-root-drain-notify.sh --record   write the fixture (unchanged code only)
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "$TESTS_DIR/../.." && pwd)"
DRAIN="$PLUGIN_DIR/skills/ticket-flow/outbox-drain.sh"
FIXTURE="$TESTS_DIR/fixtures/script-root/unset-drain-notify.tsv"
MKT="test-marketplace"
LAYOUTS="sibling home-plugins install-record sibling-and-home home-and-install none"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/srdn.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

_slice() {
  awk '/^_outbox_drain_resolve_fleet_notify\(\) \{/ {on = 1} on {print} on && /^\}/ {exit}' "$DRAIN"
}

# _mark <file> <label> — a fleet-notify.sh that is never run; its label is read.
_mark() {
  mkdir -p "$(dirname "$1")"
  printf '# fleet-notify marker: %s\n' "$2" >"$1"
}

# build <layout> <dir> — sets B_HOME, B_LIB (the pipeline lib the drain uses),
# B_FLOW (the drain's own folder) and B_ROOT (a script root with the same lib).
build() {
  local layout="$1" dir="$2" inst
  B_HOME="$dir/home"
  B_LIB="$dir/plugins/ticket-auto-pipeline/lib"
  B_FLOW="$dir/plugins/ticket-auto-pipeline/skills/ticket-flow"
  B_ROOT="$dir/root"
  mkdir -p "$B_HOME/.claude/plugins" "$B_LIB" "$B_FLOW" "$B_ROOT/lib" "$B_ROOT/ticket-flow" "$dir/cwd"
  cp "$PLUGIN_DIR/lib/plugin-cache.sh" "$PLUGIN_DIR/lib/plugin-root.sh" "$B_LIB/"
  cp "$PLUGIN_DIR/lib/plugin-cache.sh" "$PLUGIN_DIR/lib/plugin-root.sh" "$B_ROOT/lib/"
  case "$layout" in sibling | sibling-and-home)
    _mark "$dir/plugins/fleet-controller/lib/fleet-notify.sh" sibling
    ;;
  esac
  case "$layout" in home-plugins | sibling-and-home | home-and-install)
    _mark "$B_HOME/.claude/plugins/fleet-controller/lib/fleet-notify.sh" home-plugins
    ;;
  esac
  case "$layout" in install-record | home-and-install)
    inst="$B_HOME/.claude/plugins/cache/$MKT/fleet-controller/9.9.9"
    mkdir -p "$inst/.claude-plugin"
    printf '{\n  "name": "fleet-controller",\n  "version": "9.9.9"\n}\n' >"$inst/.claude-plugin/plugin.json"
    _mark "$inst/lib/fleet-notify.sh" install-record
    printf '{"version": 2, "plugins": {"fleet-controller@%s": [{"scope": "user", "installPath": "%s", "version": "9.9.9", "lastUpdated": "2026-01-01T00:00:00.000Z"}]}}\n' \
      "$MKT" "$inst" >"$B_HOME/.claude/plugins/installed_plugins.json"
    ;;
  esac
}

# run <dir> <lib> <flow dir> [NAME=value...] — the copy the lookup takes
# (sibling, home-plugins, install-record, none). stderr is in <dir>/err.
run() {
  local dir="$1" lib="$2" flow="$3" out
  shift 3
  # shellcheck disable=SC2016
  out=$(cd "$dir/cwd" && env -i PATH="$PATH" HOME="$dir/home" LANG=C "$@" \
    bash -c '_OD_LIB_DIR="$1"; _OD_DIR="$2"; source "$3"; _outbox_drain_resolve_fleet_notify' \
    _ "$lib" "$flow" <(_slice) 2>"$dir/err" </dev/null)
  if [ -n "$out" ] && [ -f "$out" ]; then
    sed -n 's/^# fleet-notify marker: //p' "$out"
  else
    echo none
  fi
}

[ -n "$(_slice)" ] || {
  echo "FAIL: _outbox_drain_resolve_fleet_notify not found in outbox-drain.sh"
  exit 1
}

if [ "${1:-}" = "--record" ]; then
  mkdir -p "$(dirname "$FIXTURE")"
  : >"$FIXTURE"
  for layout in $LAYOUTS; do
    build "$layout" "$WORK/$layout"
    printf '%s\t%s\n' "$layout" "$(run "$WORK/$layout" "$B_LIB" "$B_FLOW")" >>"$FIXTURE"
  done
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

# 1. Unset, and set to the empty string: the recorded copy in every layout.
# The set side is not optional: the lookup must read the setting.
grep -q 'FLEET_SCRIPT_ROOT' <(_slice) ||
  fail "outbox-drain.sh's fleet-notify.sh lookup has no FLEET_SCRIPT_ROOT arm"

n=0
for layout in $LAYOUTS; do
  build "$layout" "$WORK/$layout"
  want=$(awk -F'\t' -v l="$layout" '$1 == l {print $2}' "$FIXTURE")
  [ -n "$want" ] || fail "$layout: no fixture row"
  got=$(run "$WORK/$layout" "$B_LIB" "$B_FLOW")
  [ "$got" = "$want" ] || fail "unset, $layout: got $got, recorded $want"
  got=$(run "$WORK/$layout" "$B_LIB" "$B_FLOW" FLEET_SCRIPT_ROOT=)
  [ "$got" = "$want" ] || fail "set to the empty string, $layout: got $got, recorded $want"
  # 2. Set, and the drain does NOT run from the root: the recorded copy.
  got=$(run "$WORK/$layout" "$B_LIB" "$B_FLOW" FLEET_SCRIPT_ROOT="$B_ROOT")
  [ "$got" = "$want" ] || fail "set, run from another folder, $layout: got $got, recorded $want"
  got=$(run "$WORK/$layout" "$B_LIB" "$B_FLOW" FLEET_SCRIPT_ROOT="$WORK/$layout/no-such-root")
  [ "$got" = "$want" ] || fail "set to a folder that does not exist, $layout: got $got, recorded $want"
  # 3. Set, and the drain runs from the root: no copy, one line, no other folder.
  got=$(run "$WORK/$layout" "$B_ROOT/lib" "$B_ROOT/ticket-flow" FLEET_SCRIPT_ROOT="$B_ROOT")
  [ "$got" = none ] || fail "set, run from the root, $layout: took the $got copy"
  [ "$(grep -c 'FLEET_SCRIPT_ROOT' "$WORK/$layout/err")" -eq 1 ] ||
    fail "set, run from the root, $layout: stderr does not name the setting once: $(cat "$WORK/$layout/err")"
  got=$(run "$WORK/$layout" "$B_ROOT/lib" "$B_ROOT/ticket-flow" FLEET_SCRIPT_ROOT="$B_ROOT/")
  [ "$got" = none ] || fail "set with a trailing slash, run from the root, $layout: took the $got copy"
  # The root's files with the setting unset: the list as it was.
  got=$(run "$WORK/$layout" "$B_ROOT/lib" "$B_ROOT/ticket-flow")
  case "$layout" in
  sibling) want_root=none ;;
  sibling-and-home) want_root=home-plugins ;;
  *) want_root=$want ;;
  esac
  [ "$got" = "$want_root" ] || fail "unset, the root's own files, $layout: got $got, expected $want_root"
  n=$((n + 1))
  rm -rf "${WORK:?}/$layout"
done
[ "$fails" -eq 0 ] && echo "PASS: $n layouts: unset as recorded; set, only a drain run from the root stops looking"

if [ "$fails" -eq 0 ]; then
  echo "ALL PASSED"
  exit 0
fi
echo "$fails check(s) failed"
exit 1
