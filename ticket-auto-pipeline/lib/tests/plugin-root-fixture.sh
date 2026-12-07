#!/usr/bin/env bash
# plugin-root-fixture.sh — the shared cases of the plugin_root resolver
# (installed-root-resolution PR B). Not a test: test-plugin-root.sh (bash) and
# fleet-controller/fleetd/tests/test_plugin_root_parity.py (bash against
# Python) both build their cases with it, so the two sides are held to one
# set of fixtures.
#
# Usage:
#   plugin-root-fixture.sh list             case names, one per line
#   plugin-root-fixture.sh build <case> <dir>
#
# `build` creates everything under <dir> (an empty temp dir; HOME is
# <dir>/home) and writes <dir>/case.env, KEY=VALUE lines:
#   PLUGIN   the plugin to ask for
#   EXPECT   the folder the resolver must print (empty: nothing)
#   RC       its return code (0 or 1)
#   SELF     PLUGIN_ROOT_SELF for the run (the resolver's own plugin folder)
#   FILE     PLUGIN_ROOT_FILE for the run (empty: not set)
#   CWD      the directory to run in
#   WORKER   1: run with FLEET_GENERATION=3 (a fleet worker)
#   STDERR   1: one stderr line is expected, 0: none
#
# Never touches the real HOME.

set -eo pipefail

_PRF_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
_PRF_MKT="test-marketplace"

_PRF_CASES="no-record one-record two-scopes downgrade missing-folder dev-root dev-root-sibling
unrecorded-newer key-substring unknown-format torn-record marker-in-cache stale-marker
project-inside project-outside outside-plugins no-plugin-json own-tree own-tree-sibling
own-in-cache worker-ignores-overrides override-file planner-pointer trailing-slash"

# _prf_plugin <folder> <name> — a plugin folder with its manifest.
_prf_plugin() {
  mkdir -p "$1/.claude-plugin" "$1/lib"
  printf '{\n  "name": "%s",\n  "version": "0.0.0"\n}\n' "$2" >"$1/.claude-plugin/plugin.json"
}

# _prf_cached <home> <plugin> <version> — a cached version folder; prints it.
_prf_cached() {
  local d="$1/.claude/plugins/cache/$_PRF_MKT/$2/$3"
  _prf_plugin "$d" "$2"
  printf '%s\n' "$d"
}

# _prf_record <home> <json of .plugins>
_prf_record() {
  mkdir -p "$1/.claude/plugins"
  printf '{"version": 2, "plugins": %s}\n' "$2" >"$1/.claude/plugins/installed_plugins.json"
}

# _prf_entry <path> <version> <lastUpdated> [<scope> [<projectPath>]]
_prf_entry() {
  if [ -n "${5:-}" ]; then
    printf '{"scope": "%s", "projectPath": "%s", "installPath": "%s", "version": "%s", "lastUpdated": "%s"}' \
      "${4:-project}" "$5" "$1" "$2" "$3"
  else
    printf '{"scope": "%s", "installPath": "%s", "version": "%s", "lastUpdated": "%s"}' \
      "${4:-user}" "$1" "$2" "$3"
  fi
}

_prf_build() {
  local case_name="$1" dir="$2" home p1 p2 dev
  local plugin="ticket-auto-pipeline" expect="" rc=1 self file="" cwd worker=0 stderr=0
  [ -d "$dir" ] || {
    echo "plugin-root-fixture: not a directory: $dir" >&2
    return 2
  }
  home="$dir/home"
  mkdir -p "$home/.claude/skills/lib" "$dir/neutral/lib"
  self="$dir/neutral"
  cwd="$dir"
  local D1="2026-01-01T00:00:00.000Z" D2="2026-01-02T00:00:00.000Z"

  case "$case_name" in
  no-record) ;;
  one-record)
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    expect="$p1" rc=0
    ;;
  two-scopes)
    # The higher version was installed first; the newest lastUpdated wins.
    p1=$(_prf_cached "$home" "$plugin" 0.62.7)
    p2=$(_prf_cached "$home" "$plugin" 0.9.4)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 0.62.7 "$D1"), $(_prf_entry "$p2" 0.9.4 "$D2" project)]}"
    expect="$p2" rc=0
    ;;
  downgrade)
    # Same, with the entries in the other order and under two marketplaces.
    p1=$(_prf_cached "$home" "$plugin" 2.0.0)
    p2=$(_prf_cached "$home" "$plugin" 1.5.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p2" 1.5.0 "$D2")], \"$plugin@other-marketplace\": [$(_prf_entry "$p1" 2.0.0 "$D1")]}"
    expect="$p2" rc=0
    ;;
  missing-folder)
    # The record names a folder that is gone; an older entry and another
    # cached folder exist and are not used.
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1"), $(_prf_entry "${p1%/*}/3.0.0" 3.0.0 "$D2")]}"
    ;;
  dev-root)
    # .plugin-root names a checkout: it wins over the record.
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    dev="$dir/dev/checkout-of-pipeline"
    _prf_plugin "$dev" "$plugin"
    printf '%s\n' "$dev" >"$home/.claude/skills/lib/.plugin-root"
    expect="$dev" rc=0
    ;;
  dev-root-sibling)
    # Another plugin is found beside the recorded development root.
    plugin="fleet-controller"
    _prf_plugin "$dir/dev/ticket-auto-pipeline" ticket-auto-pipeline
    _prf_plugin "$dir/dev/fleet-controller" fleet-controller
    printf '%s\n' "$dir/dev/ticket-auto-pipeline" >"$home/.claude/skills/lib/.plugin-root"
    expect="$dir/dev/fleet-controller" rc=0
    ;;
  unrecorded-newer)
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    _prf_cached "$home" "$plugin" 2.0.0 >/dev/null
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    expect="$p1" rc=0
    ;;
  key-substring)
    # Another plugin's key and path both contain the name: no match.
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    _prf_record "$home" "{\"$plugin-extras@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")], \"x-$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    ;;
  unknown-format)
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    mkdir -p "$home/.claude/plugins"
    printf '{"version": 3, "plugins": {"%s@%s": [%s]}}\n' "$plugin" "$_PRF_MKT" "$(_prf_entry "$p1" 1.0.0 "$D1")" \
      >"$home/.claude/plugins/installed_plugins.json"
    stderr=1
    ;;
  torn-record)
    _prf_cached "$home" "$plugin" 1.0.0 >/dev/null
    printf '{"version": 2, "plugins": {"%s@%s": [{"installPa' "$plugin" "$_PRF_MKT" \
      >"$home/.claude/plugins/installed_plugins.json"
    ;;
  marker-in-cache)
    # .plugin-root names an older cached version: the record decides.
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    p2=$(_prf_cached "$home" "$plugin" 0.5.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    printf '%s\n' "$p2" >"$home/.claude/skills/lib/.plugin-root"
    expect="$p1" rc=0
    ;;
  stale-marker)
    # .plugin-root names a folder that is gone: the record decides.
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    printf '%s\n' "$dir/dev/removed" >"$home/.claude/skills/lib/.plugin-root"
    expect="$p1" rc=0
    ;;
  project-inside | project-outside)
    # A project-scope entry counts only inside its project.
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    p2=$(_prf_cached "$home" "$plugin" 1.1.0)
    mkdir -p "$dir/proj/sub"
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1"), $(_prf_entry "$p2" 1.1.0 "$D2" project "$dir/proj")]}"
    rc=0
    if [ "$case_name" = project-inside ]; then
      cwd="$dir/proj/sub" expect="$p2"
    else
      expect="$p1"
    fi
    ;;
  outside-plugins)
    # A record naming a folder outside ~/.claude/plugins is not used.
    _prf_plugin "$dir/elsewhere/$plugin" "$plugin"
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$dir/elsewhere/$plugin" 1.0.0 "$D1")]}"
    ;;
  no-plugin-json)
    p1="$home/.claude/plugins/cache/$_PRF_MKT/$plugin/1.0.0"
    mkdir -p "$p1/lib"
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    ;;
  own-tree | own-tree-sibling)
    # A checkout on a host that has an install runs checkout code.
    p1=$(_prf_cached "$home" ticket-auto-pipeline 1.0.0)
    p2=$(_prf_cached "$home" fleet-controller 1.0.0)
    _prf_record "$home" "{\"ticket-auto-pipeline@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")], \"fleet-controller@$_PRF_MKT\": [$(_prf_entry "$p2" 1.0.0 "$D1")]}"
    _prf_plugin "$dir/checkout/ticket-auto-pipeline" ticket-auto-pipeline
    _prf_plugin "$dir/checkout/fleet-controller" fleet-controller
    self="$dir/checkout/ticket-auto-pipeline"
    rc=0
    if [ "$case_name" = own-tree ]; then
      expect="$self"
    else
      plugin="fleet-controller" expect="$dir/checkout/fleet-controller"
    fi
    ;;
  own-in-cache)
    # An installed caller (an older cached version) gets the record, never
    # its own folder.
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    p2=$(_prf_cached "$home" "$plugin" 0.5.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    self="$p2" expect="$p1" rc=0
    ;;
  worker-ignores-overrides)
    # In a fleet worker both override variables are ignored: the resolver
    # reads its real own tree, which is this repository.
    worker=1
    _prf_plugin "$dir/planted/ticket-auto-pipeline" ticket-auto-pipeline
    self="$dir/planted/ticket-auto-pipeline"
    printf '%s\n' "$dir/planted/ticket-auto-pipeline" >"$dir/planted-root"
    file="$dir/planted-root"
    expect="$_PRF_REPO/ticket-auto-pipeline" rc=0
    ;;
  override-file)
    # Outside a worker PLUGIN_ROOT_FILE names the recorded-root file.
    dev="$dir/dev/ticket-auto-pipeline"
    _prf_plugin "$dev" "$plugin"
    printf '%s\n' "$dev" >"$dir/root-file"
    file="$dir/root-file"
    expect="$dev" rc=0
    ;;
  planner-pointer)
    # The planner's own pointer names a repository root holding the plugin.
    plugin="ticket-planner"
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1" 1.0.0 "$D1")]}"
    _prf_plugin "$dir/dev/ticket-planner" ticket-planner
    printf '%s\n' "$dir/dev" >"$home/.claude/skills/lib/.ticket-planner-dev-root"
    expect="$dir/dev/ticket-planner" rc=0
    ;;
  trailing-slash)
    p1=$(_prf_cached "$home" "$plugin" 1.0.0)
    _prf_record "$home" "{\"$plugin@$_PRF_MKT\": [$(_prf_entry "$p1/" 1.0.0 "$D1")]}"
    expect="$p1" rc=0
    ;;
  *)
    echo "plugin-root-fixture: unknown case: $case_name" >&2
    return 2
    ;;
  esac

  {
    printf 'PLUGIN=%s\n' "$plugin"
    printf 'EXPECT=%s\n' "$expect"
    printf 'RC=%s\n' "$rc"
    printf 'SELF=%s\n' "$self"
    printf 'FILE=%s\n' "$file"
    printf 'CWD=%s\n' "$cwd"
    printf 'WORKER=%s\n' "$worker"
    printf 'STDERR=%s\n' "$stderr"
  } >"$dir/case.env"
  return 0
}

case "${1:-}" in
list)
  for _c in $_PRF_CASES; do printf '%s\n' "$_c"; done
  ;;
build)
  [ $# -eq 3 ] || {
    echo "usage: plugin-root-fixture.sh build <case> <dir>" >&2
    exit 2
  }
  _prf_build "$2" "$3"
  ;;
*)
  echo "usage: plugin-root-fixture.sh list | build <case> <dir>" >&2
  exit 2
  ;;
esac
