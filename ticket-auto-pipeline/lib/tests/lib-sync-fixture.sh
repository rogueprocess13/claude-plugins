#!/usr/bin/env bash
# lib-sync-fixture.sh — test helper: a fake HOME with real plugin versions
# installed in a fake plugin cache. Sourced by the tests of the shared-scripts
# freshness check (test-lib-sync-callers.sh, test-ticket-approve.sh,
# scripts/tests/test-plugin-update-e2e.sh).
#
# Every function takes the fake HOME as its first argument and touches nothing
# outside it. No function reads the real ~/.claude.
#
#   lsf_install <home> <plugin> <version>   copy this repository's <plugin>
#                                           (the files a session uses, no
#                                           tests) into the fake cache as
#                                           <version>; prints the folder
#   lsf_record <home> <plugin> <version> [lastUpdated]
#                                           make <version> the recorded install
#                                           (one entry per plugin, others kept)
#   lsf_session <home> <plugin> <version>   run that version's SessionStart
#                                           sync hook, as a new session would
#   lsf_stamp <home> <plugin> [field]       a field of the plugin's stamp
#                                           (default: version)
#   lsf_stamp_files <home> <plugin>         the stamp's files, one per line
#   lsf_make_stale <home> <plugin>          rewrite the stamp's version so the
#                                           check reads the plugin as stale
#   lsf_env <home> <cmd...>                 run cmd with HOME=<home> and none
#                                           of the variables that steer the
#                                           check or the sync hooks
#
# Not a test itself (no test-*.sh name), so it is not registered in the
# Makefile.

LSF_MKT="willard-pro-claude-plugins"
LSF_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

lsf_hook_rel() {
  case "$1" in
  ticket-planner) echo hooks/planner-lib-sync.sh ;;
  *) echo hooks/lib-sync.sh ;;
  esac
}

lsf_root() { echo "$1/.claude/plugins/cache/$LSF_MKT/$2/$3"; }

lsf_install() {
  local home="$1" plugin="$2" version="$3" src root d f
  src="$LSF_REPO/$plugin"
  root="$(lsf_root "$home" "$plugin" "$version")"
  mkdir -p "$root/lib" "$root/hooks" "$root/.claude-plugin" "$home/.claude/skills/lib"
  cp "$src/hooks/"*.sh "$root/hooks/"
  for f in "$src/lib/"*.sh "$src/lib/"*.md "$src/lib/"*.tmpl; do
    [ -f "$f" ] && cp -p "$f" "$root/lib/"
  done
  jq --arg v "$version" '.version = $v' "$src/.claude-plugin/plugin.json" \
    >"$root/.claude-plugin/plugin.json"
  if [ "$plugin" = "ticket-auto-pipeline" ]; then
    mkdir -p "$root/lib/record-assets" "$root/templates" "$root/personas"
    cp "$src/lib/record-assets/"*.png "$root/lib/record-assets/" 2>/dev/null || true
    cp "$src/templates/"*.md "$root/templates/" 2>/dev/null || true
    cp -r "$src/personas/." "$root/personas/"
    cp "$src/pipeline-log-format.md" "$root/"
    for d in "$src/skills/"*/; do
      d="${d%/}"
      mkdir -p "$root/skills/${d##*/}"
      for f in "$d"/*.sh "$d"/*.json "$d"/*.py "$d"/SKILL.md; do
        [ -f "$f" ] && cp -p "$f" "$root/skills/${d##*/}/"
      done
    done
  fi
  if [ "$plugin" = "fleet-controller" ]; then
    mkdir -p "$root/fleetd"
    : >"$root/fleetd/__main__.py"
  fi
  echo "$root"
}

lsf_record() {
  local home="$1" plugin="$2" version="$3" at="${4:-2026-01-01T00:00:00.000Z}" f tmp
  f="$home/.claude/plugins/installed_plugins.json"
  mkdir -p "$home/.claude/plugins"
  [ -f "$f" ] || echo '{"version":2,"plugins":{}}' >"$f"
  tmp="$f.tmp.$$"
  jq --arg k "$plugin@$LSF_MKT" --arg p "$(lsf_root "$home" "$plugin" "$version")" \
    --arg v "$version" --arg at "$at" \
    '.plugins[$k] = [{scope: "user", installPath: $p, version: $v, installedAt: $at, lastUpdated: $at}]' \
    "$f" >"$tmp" && mv "$tmp" "$f"
}

lsf_env() {
  local home="$1"
  shift
  mkdir -p "$home/neutral"
  env -u CLAUDE_PLUGIN_ROOT -u CLAUDE_SKILLS_LIB -u TICKET_LIB_SYNC_CHECK -u LIB_SYNC_REEXEC \
    -u _TP_LIB_SYNC_REEXEC -u TICKET_LIB_SYNC_FORCE -u FLEET_LIB_SYNC_FORCE \
    HOME="$home" PLANNER_DEV_SYNC=0 CLAUDE_PROJECT_DIR="$home/neutral" "$@"
}

lsf_session() {
  local home="$1" plugin="$2" version="$3" root
  root="$(lsf_root "$home" "$plugin" "$version")"
  lsf_env "$home" env CLAUDE_PLUGIN_ROOT="$root" bash "$root/$(lsf_hook_rel "$plugin")" >/dev/null 2>&1 || true
}

lsf_stamp() {
  jq -r --arg f "${3:-version}" '.[$f] // ""' "$1/.claude/skills/lib/.sync-$2.json" 2>/dev/null || true
}

lsf_stamp_files() {
  jq -r '.files[]' "$1/.claude/skills/lib/.sync-$2.json" 2>/dev/null || true
}

lsf_make_stale() {
  local s="$1/.claude/skills/lib/.sync-$2.json"
  sed 's/^  "version": "[^"]*",$/  "version": "0.0.1",/; s/^  "root": "\(.*\)\/[^\/"]*",$/  "root": "\1\/0.0.1",/' \
    "$s" >"$s.fx" && mv "$s.fx" "$s"
}
