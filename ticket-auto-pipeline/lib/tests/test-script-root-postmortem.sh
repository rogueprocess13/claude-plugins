#!/usr/bin/env bash
# test-script-root-postmortem.sh — pipeline-postmortem.sh's own two lookups:
# the lib files it sources (_resolve_lib) and the issue template
# (auto-retro-finding.md). Script-root completion parts 1 and 2 left both
# alone; a post-mortem that fleet-controller or pipeline-finalize.sh starts
# from the script root read the template from the home folder.
#
# Unset side: which copy each lookup takes in each layout, compared with a
# fixture recorded from the code BEFORE the lookups were changed
# (fixtures/script-root/unset-postmortem.tsv). The fixture is frozen: never
# record it again from changed code.
#
# Set side: a copy that runs from the script root (its own folder is
# <FLEET_SCRIPT_ROOT>/lib, by physical path) takes <root>/lib/<file> and
# <root>/ticket-retro/templates/auto-retro-finding.md and looks nowhere else:
# not in the folder CLAUDE_SKILLS_LIB names, the home folder or the install
# record. A copy run from any other folder ignores the setting.
#
# Each lookup is driven as a slice of its own text, written to a file in the
# layout's lib folder (the lookups use the script's own folder).
#
#   test-script-root-postmortem.sh            run the checks
#   test-script-root-postmortem.sh --record   write the fixture (unchanged code only)
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "$TESTS_DIR/../.." && pwd)"
SCRIPT="$PLUGIN_DIR/lib/pipeline-postmortem.sh"
FIXTURE="$TESTS_DIR/fixtures/script-root/unset-postmortem.tsv"
MKT="test-marketplace"
TEMPLATE_REL="ticket-retro/templates/auto-retro-finding.md"

# row name: the places that hold the files, the copy that runs, and whether
# CLAUDE_SKILLS_LIB names a folder.
ROWS="plugin-only|plugin|plugin|
plugin-and-home|plugin home|plugin|
plugin-home-named|plugin home named|plugin|named
home-only|home|home|
home-and-install|home install|home|
home-named|home named|home|named
install-only|install|bare|
root-and-home|root home|root|
root-home-named|root home named|root|named
root-only|root|root|
none||bare|"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/srpm.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

_slice_lib() {
  awk '/^_resolve_lib\(\) \{/ {on = 1} on {print} on && /^\}/ {exit}' "$SCRIPT"
}

_slice_template() {
  awk '/^  local _template$/ {on = 1} on {print} on && /tap_cache_find ticket-auto-pipeline skills\/ticket-retro/ {last = 1} on && last && /^  fi$/ {exit}' "$SCRIPT"
}

# _driver <lib dir> — the two slices as a script in that folder.
_driver() {
  mkdir -p "$1"
  {
    _slice_lib
    echo '_tpl() {'
    _slice_template
    # shellcheck disable=SC2016
    echo '  echo "$_template"'
    echo '}'
    # shellcheck disable=SC2016
    echo 'case "$1" in lib) _resolve_lib marker.sh ;; template) _tpl ;; esac'
  } >"$1/pipeline-postmortem.sh"
  cp "$PLUGIN_DIR/lib/plugin-cache.sh" "$PLUGIN_DIR/lib/plugin-root.sh" "$1/"
}

_mark() {
  mkdir -p "$(dirname "$1")"
  printf '# marker: %s\n' "$2" >"$1"
}

# build <places> <dir> — sets B_HOME, B_NAMED, B_ROOT and the three folders a
# copy can run from (B_RUN_plugin, B_RUN_home, B_RUN_root, B_RUN_bare).
build() {
  local places="$1" dir="$2" place inst
  B_HOME="$dir/home"
  B_NAMED="$dir/named"
  B_ROOT="$dir/root"
  B_RUN_plugin="$dir/plugins/ticket-auto-pipeline/lib"
  B_RUN_home="$B_HOME/.claude/skills/lib"
  B_RUN_root="$B_ROOT/lib"
  B_RUN_bare="$dir/bare/lib"
  mkdir -p "$B_HOME/.claude/plugins" "$dir/cwd" "$B_ROOT/lib"
  _driver "$B_RUN_plugin"
  _driver "$B_RUN_home"
  _driver "$B_RUN_root"
  _driver "$B_RUN_bare"
  # The home lib folder exists in every layout (the driver is there), so
  # "home holds the files" is the marker and the template, not the folder.
  for place in $places; do
    case "$place" in
    plugin)
      _mark "$B_RUN_plugin/marker.sh" plugin
      _mark "$dir/plugins/ticket-auto-pipeline/skills/$TEMPLATE_REL" plugin
      ;;
    home)
      _mark "$B_RUN_home/marker.sh" home
      _mark "$B_HOME/.claude/skills/$TEMPLATE_REL" home
      ;;
    named) _mark "$B_NAMED/marker.sh" named ;;
    root)
      _mark "$B_RUN_root/marker.sh" root
      _mark "$B_ROOT/$TEMPLATE_REL" root
      ;;
    install)
      inst="$B_HOME/.claude/plugins/cache/$MKT/ticket-auto-pipeline/9.9.9"
      mkdir -p "$inst/.claude-plugin"
      printf '{\n  "name": "ticket-auto-pipeline",\n  "version": "9.9.9"\n}\n' >"$inst/.claude-plugin/plugin.json"
      _mark "$inst/lib/marker.sh" install
      _mark "$inst/skills/$TEMPLATE_REL" install
      printf '{"version": 2, "plugins": {"ticket-auto-pipeline@%s": [{"scope": "user", "installPath": "%s", "version": "9.9.9", "lastUpdated": "2026-01-01T00:00:00.000Z"}]}}\n' \
        "$MKT" "$inst" >"$B_HOME/.claude/plugins/installed_plugins.json"
      ;;
    esac
  done
}

# run <dir> <lib dir> <lib|template> [NAME=value...] — the label of the copy
# the lookup answers with, or none.
run() {
  local dir="$1" lib="$2" what="$3" out
  shift 3
  out=$(cd "$dir/cwd" && env -i PATH="$PATH" HOME="$dir/home" LANG=C "$@" \
    bash "$lib/pipeline-postmortem.sh" "$what" 2>"$dir/err" </dev/null)
  if [ -n "$out" ] && [ -f "$out" ]; then
    sed -n 's/^# marker: //p' "$out"
  else
    echo none
  fi
}

# both <dir> <lib dir> [NAME=value...] — "<lib label> <template label>".
both() {
  local dir="$1" lib="$2"
  shift 2
  echo "$(run "$dir" "$lib" lib "$@") $(run "$dir" "$lib" template "$@")"
}

_run_dir() {
  case "$1" in
  plugin) echo "$B_RUN_plugin" ;;
  home) echo "$B_RUN_home" ;;
  root) echo "$B_RUN_root" ;;
  *) echo "$B_RUN_bare" ;;
  esac
}

if [ -z "$(_slice_lib)" ] || [ -z "$(_slice_template)" ]; then
  echo "FAIL: a lookup was not found in pipeline-postmortem.sh"
  exit 1
fi

if [ "${1:-}" = "--record" ]; then
  mkdir -p "$(dirname "$FIXTURE")"
  : >"$FIXTURE"
  while IFS='|' read -r name places runner named; do
    [ -n "$name" ] || continue
    build "$places" "$WORK/$name"
    args=()
    [ -z "$named" ] || args=(CLAUDE_SKILLS_LIB="$B_NAMED")
    printf '%s\t%s\n' "$name" "$(both "$WORK/$name" "$(_run_dir "$runner")" "${args[@]}")" >>"$FIXTURE"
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

n=0
changed=0
grep -q 'FLEET_SCRIPT_ROOT' "$SCRIPT" && changed=1
while IFS='|' read -r name places runner named; do
  [ -n "$name" ] || continue
  dir="$WORK/$name"
  build "$places" "$dir"
  lib="$(_run_dir "$runner")"
  args=()
  [ -z "$named" ] || args=(CLAUDE_SKILLS_LIB="$B_NAMED")
  want=$(awk -F'\t' -v l="$name" '$1 == l {print $2}' "$FIXTURE")
  [ -n "$want" ] || fail "$name: no fixture row"
  # 1. Unset, and set to the empty string: as recorded.
  got=$(both "$dir" "$lib" "${args[@]}")
  [ "$got" = "$want" ] || fail "unset, $name: got '$got', recorded '$want'"
  got=$(both "$dir" "$lib" "${args[@]}" FLEET_SCRIPT_ROOT=)
  [ "$got" = "$want" ] || fail "set to the empty string, $name: got '$got', recorded '$want'"
  # 2. Set, and the copy does not run from the root (or the root does not
  # exist): as recorded.
  if [ "$runner" != root ]; then
    got=$(both "$dir" "$lib" "${args[@]}" FLEET_SCRIPT_ROOT="$B_ROOT")
    [ "$got" = "$want" ] || fail "set, run from another folder, $name: got '$got', recorded '$want'"
  fi
  got=$(both "$dir" "$lib" "${args[@]}" FLEET_SCRIPT_ROOT="$dir/no-such-root")
  [ "$got" = "$want" ] || fail "set to a folder that does not exist, $name: got '$got', recorded '$want'"
  # 3. Set, and the copy runs from the root: the root's files or nothing.
  if [ "$changed" -eq 1 ]; then
    case " $places " in
    *" root "*) want_root="root root" ;;
    *) want_root="none none" ;;
    esac
    for value in "$B_ROOT" "$B_ROOT/"; do
      got=$(both "$dir" "$B_RUN_root" "${args[@]}" FLEET_SCRIPT_ROOT="$value")
      [ "$got" = "$want_root" ] || fail "set, run from the root, $name: got '$got', expected '$want_root'"
    done
    # Through a link to the root: the same folder, by physical path.
    ln -s "$B_ROOT" "$dir/root-link"
    got=$(both "$dir" "$B_RUN_root" "${args[@]}" FLEET_SCRIPT_ROOT="$dir/root-link")
    [ "$got" = "$want_root" ] || fail "set through a link, run from the root, $name: got '$got', expected '$want_root'"
  fi
  n=$((n + 1))
  rm -rf "${dir:?}"
done <<<"$ROWS"
[ "$changed" -eq 1 ] || echo "NOTE: pipeline-postmortem.sh does not read FLEET_SCRIPT_ROOT yet: the set side was not checked"
[ "$fails" -eq 0 ] && echo "PASS: $n layouts: unset as recorded; set, only a copy run from the root reads the root alone"

if [ "$fails" -eq 0 ]; then
  echo "ALL PASSED"
  exit 0
fi
echo "$fails check(s) failed"
exit 1
