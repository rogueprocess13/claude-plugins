#!/usr/bin/env bash
# test-spawn-skill-qualified.sh — GitHub #569 regression tests.
#
# A bare skill name (/ticket-implement) resolves to a personal
# ~/.claude/skills/<name> copy before the plugin's own skill, so a stale
# personal copy silently shadows the phase skill in an interactive
# /ticket-auto run. Guards both layers of the fix:
#   1. skills/ticket-auto/SKILL.md passes plugin-qualified names to
#      spawn_agent_pre (no bare SKILL=/<name>, no bare "Run /ticket-...").
#   2. spawn_agent_pre itself qualifies a bare plugin skill name, so a
#      dispatch site that regresses still spawns the plugin skill.
# Usage: bash test-spawn-skill-qualified.sh [test_name_filter]
# -u (nounset) intentionally omitted (see sibling test files).
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Scratch files (env.sh, spawn-meta) live in the private dir lib/ticket-tmp.sh
# resolves (GitHub #619); point it at a dir this suite owns.
TICKET_TMP_DIR=$(mktemp -d)
export TICKET_TMP_DIR
ROUTER_SKILL="$LIB_DIR/../skills/ticket-auto/SKILL.md"

_TMPDIR=$(mktemp -d)
_cleanup() {
  rm -rf "$_TMPDIR" 2>/dev/null || true
  rm -rf "$TICKET_TMP_DIR" 2>/dev/null || true
}
trap _cleanup EXIT

PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

# ── tests ──────────────────────────────────────────────────────────────────────

test_router_skill_has_no_bare_skill_args() {
  local bad
  bad=$(grep -nE 'SKILL=/[a-z]' "$ROUTER_SKILL" | grep -v 'SKILL=/ticket-auto-pipeline:' || true)
  if [ -n "$bad" ]; then
    echo "  bare SKILL= in ticket-auto/SKILL.md:" >&2
    echo "$bad" >&2
    return 1
  fi
}

test_router_skill_has_no_bare_run_instruction() {
  local bad
  bad=$(grep -nE 'Run /(ticket-|wiki-maintenance|guidance-extractor)' "$ROUTER_SKILL" |
    grep -vE 'Run /ticket-auto-pipeline:' || true)
  if [ -n "$bad" ]; then
    echo "  bare 'Run /<skill>' in ticket-auto/SKILL.md:" >&2
    echo "$bad" >&2
    return 1
  fi
}

test_qualify_bare_names() {
  (
    # shellcheck source=/dev/null
    source "$LIB_DIR/spawn-helper.sh" >/dev/null 2>&1
    [ "$(spawn_qualify_skill /ticket-implement)" = "/ticket-auto-pipeline:ticket-implement" ] &&
      [ "$(spawn_qualify_skill /wiki-maintenance)" = "/ticket-auto-pipeline:wiki-maintenance" ] &&
      [ "$(spawn_qualify_skill /guidance-extractor)" = "/ticket-auto-pipeline:guidance-extractor" ]
  )
}

test_qualify_leaves_qualified_and_foreign_names() {
  (
    # shellcheck source=/dev/null
    source "$LIB_DIR/spawn-helper.sh" >/dev/null 2>&1
    [ "$(spawn_qualify_skill /ticket-auto-pipeline:ticket-verify)" = "/ticket-auto-pipeline:ticket-verify" ] &&
      [ "$(spawn_qualify_skill /fleet-controller:fleet-controller)" = "/fleet-controller:fleet-controller" ] &&
      [ "$(spawn_qualify_skill /opsx:apply)" = "/opsx:apply" ] &&
      [ "$(spawn_qualify_skill /simplify)" = "/simplify" ] &&
      [ "$(spawn_qualify_skill /ticket-not-a-skill)" = "/ticket-not-a-skill" ]
  )
}

# SPAWN_PLUGIN_SKILLS must list exactly the skills this plugin ships.
test_plugin_skill_list_matches_skills_dir() {
  local want got
  want=$(find "$LIB_DIR/../skills" -mindepth 2 -maxdepth 2 -name SKILL.md -printf '%h\n' |
    xargs -n1 basename | sort | tr '\n' ' ')
  got=$(
    # shellcheck source=/dev/null
    source "$LIB_DIR/spawn-helper.sh" >/dev/null 2>&1
    tr ' ' '\n' <<<"$SPAWN_PLUGIN_SKILLS" | sed '/^$/d' | sort | tr '\n' ' '
  )
  if [ "$want" != "$got" ]; then
    echo "  skills/: $want" >&2
    echo "  list:    $got" >&2
    return 1
  fi
}

test_spawn_agent_pre_prompt_is_qualified() {
  local log="$_TMPDIR/TEST-569-pipeline.log" out
  touch "$log"
  out=$(
    # shellcheck source=/dev/null
    source "$LIB_DIR/spawn-helper.sh" >/dev/null 2>&1
    unset HB_LOG_FILE
    spawn_agent_pre PHASE=IMPLEMENT STEP=implement TICKET_ID=TEST-569 \
      LOG_FILE="$log" SKILL=/ticket-implement 2>/dev/null
  )
  grep -q '^AGENT_PROMPT=Run /ticket-auto-pipeline:ticket-implement TEST-569 ' <<<"$out"
}

# GitHub #602: a phase agent type has no Skill tool, so it finds SKILL.md on
# disk and could pick a stale ~/.claude/skills/<name>/SKILL.md even with the
# qualified name. spawn_agent_pre must name the installed plugin's file.
# _fake_home <dir> [installed=1] — a HOME holding a stale personal copy and,
# optionally, an installed plugin version recorded in installed_plugins.json.
# _plugin_json <folder> — the manifest plugin_root requires of a plugin folder.
_plugin_json() {
  mkdir -p "$1/.claude-plugin"
  printf '{"name": "ticket-auto-pipeline"}\n' >"$1/.claude-plugin/plugin.json"
}

_fake_home() {
  local h="$1"
  mkdir -p "$h/.claude/skills/ticket-gate-reconcile"
  echo "STALE personal copy" >"$h/.claude/skills/ticket-gate-reconcile/SKILL.md"
  [ "${2:-1}" = 1 ] || return 0
  local inst="$h/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline/9.9.9"
  mkdir -p "$inst/skills/ticket-gate-reconcile"
  echo "installed copy" >"$inst/skills/ticket-gate-reconcile/SKILL.md"
  _plugin_json "$inst"
  cat >"$h/.claude/plugins/installed_plugins.json" <<EOF
{"plugins": {"ticket-auto-pipeline@willard-pro-claude-plugins": [{"installPath": "$inst"}]}}
EOF
}

_prompt_with_home() {
  local h="$1" log="$_TMPDIR/TEST-569-pipeline.log"
  touch "$log"
  (
    export HOME="$h" SPAWN_PLUGIN_ROOT_FILE="${SPAWN_PLUGIN_ROOT_FILE:-$h/no-plugin-root}"
    # The helper is this checkout's, which plugin_root would resolve first
    # (step 1). Name the synced lib's parent as its own folder instead, as
    # when it runs from ~/.claude/skills/lib; not for the checkout test.
    if [ -z "${SPAWN_TEST_CHECKOUT:-}" ]; then export PLUGIN_ROOT_SELF="$h/.claude/skills"; fi
    # shellcheck source=/dev/null
    source "$LIB_DIR/spawn-helper.sh" >/dev/null 2>&1
    unset HB_LOG_FILE
    spawn_agent_pre PHASE=GATE STEP=gate-reconcile TICKET_ID=TEST-569 \
      LOG_FILE="$log" SKILL=/ticket-auto-pipeline:ticket-gate-reconcile 2>/dev/null
  ) | grep '^AGENT_PROMPT='
}

test_spawn_prompt_pins_installed_skill_file() {
  local h="$_TMPDIR/home-installed" out want
  _fake_home "$h" 1
  want="$h/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline/9.9.9/skills/ticket-gate-reconcile/SKILL.md"
  out=$(_prompt_with_home "$h")
  if ! grep -qF "The skill's instructions are the file ${want}: read that exact file" <<<"$out"; then
    echo "  prompt does not pin $want:" >&2
    echo "  $out" >&2
    return 1
  fi
  # The stale personal copy is named only as the one NOT to use.
  ! grep -qF "file $h/.claude/skills/ticket-gate-reconcile/SKILL.md" <<<"$out"
}

test_spawn_prompt_unpinned_when_not_installed() {
  local h="$_TMPDIR/home-bare" out
  _fake_home "$h" 0
  out=$(_prompt_with_home "$h")
  grep -q '^AGENT_PROMPT=Run /ticket-auto-pipeline:ticket-gate-reconcile TEST-569 --from-auto\. Before starting' <<<"$out"
}

# installed-root-resolution: a checkout on a host that has an install pins the
# checkout's own SKILL.md, and skill-ref.sh names the same folder.
test_checkout_pins_its_own_skill_file() {
  local h="$_TMPDIR/home-checkout" out ref PLUGIN_ROOT
  PLUGIN_ROOT="$(cd "$LIB_DIR/.." && pwd)"
  _fake_home "$h" 1
  out=$(SPAWN_TEST_CHECKOUT=1 _prompt_with_home "$h")
  grep -qF "the file $PLUGIN_ROOT/skills/ticket-gate-reconcile/SKILL.md: read that exact file" <<<"$out" || {
    echo "  prompt does not pin the checkout's copy: $out" >&2
    return 1
  }
  ref=$(HOME="$h" bash "$LIB_DIR/skill-ref.sh" ticket-gate-reconcile SKILL.md)
  [ "$ref" = "$PLUGIN_ROOT/skills/ticket-gate-reconcile/SKILL.md" ]
}

# spawn_skill_file and skill-ref.sh agree when .plugin-root names an older
# cached version: both give the recorded install.
test_skill_file_and_skill_ref_agree() {
  local h="$_TMPDIR/home-agree" cache old new got ref f
  cache="$h/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline"
  old="$cache/0.140.0" new="$cache/0.142.0"
  mkdir -p "$old/skills/ticket-gate-reconcile" "$new/skills/ticket-gate-reconcile" "$h/.claude/skills/lib"
  echo old >"$old/skills/ticket-gate-reconcile/SKILL.md"
  echo new >"$new/skills/ticket-gate-reconcile/SKILL.md"
  _plugin_json "$old"
  _plugin_json "$new"
  printf '{"version": 2, "plugins": {"ticket-auto-pipeline@willard-pro-claude-plugins": [{"installPath": "%s", "version": "0.142.0"}]}}\n' \
    "$new" >"$h/.claude/plugins/installed_plugins.json"
  # The synced lib, as a session of the older version left it.
  for f in "$LIB_DIR"/*.sh; do cp "$f" "$h/.claude/skills/lib/"; done
  printf '%s\n' "$old" >"$h/.claude/skills/lib/.plugin-root"
  got=$(
    export HOME="$h"
    # shellcheck source=/dev/null
    source "$h/.claude/skills/lib/spawn-helper.sh" >/dev/null 2>&1
    spawn_skill_file /ticket-auto-pipeline:ticket-gate-reconcile
  )
  ref=$(HOME="$h" bash "$h/.claude/skills/lib/skill-ref.sh" ticket-gate-reconcile SKILL.md)
  if [ "$got" != "$new/skills/ticket-gate-reconcile/SKILL.md" ] || [ "$ref" != "$got" ]; then
    echo "  spawn_skill_file: $got" >&2
    echo "  skill-ref.sh:     $ref" >&2
    return 1
  fi
}

test_skill_file_ignores_foreign_skills() {
  local h="$_TMPDIR/home-foreign"
  _fake_home "$h" 1
  (
    export HOME="$h" SPAWN_PLUGIN_ROOT_FILE="${SPAWN_PLUGIN_ROOT_FILE:-$h/no-plugin-root}"
    # The helper is this checkout's, which plugin_root would resolve first
    # (step 1). Name the synced lib's parent as its own folder instead, as
    # when it runs from ~/.claude/skills/lib; not for the checkout test.
    if [ -z "${SPAWN_TEST_CHECKOUT:-}" ]; then export PLUGIN_ROOT_SELF="$h/.claude/skills"; fi
    # shellcheck source=/dev/null
    source "$LIB_DIR/spawn-helper.sh" >/dev/null 2>&1
    declare -f spawn_skill_file >/dev/null &&
      [ -n "$(spawn_skill_file /ticket-auto-pipeline:ticket-gate-reconcile)" ] &&
      [ -z "$(spawn_skill_file /opsx:apply)" ] &&
      [ -z "$(spawn_skill_file /ticket-gate-reconcile)" ] &&
      [ -z "$(spawn_skill_file /ticket-auto-pipeline:../x)" ]
  )
}

# A development root the SessionStart sync recorded (outside the plugin cache)
# wins over the install record, so the pinned SKILL.md and the synced libs
# come from one plugin version.
test_plugin_root_pin_beats_cache() {
  local h="$_TMPDIR/home-root" root="$_TMPDIR/dev-plugin" out
  _fake_home "$h" 1
  mkdir -p "$root/skills/ticket-gate-reconcile"
  echo "dev copy" >"$root/skills/ticket-gate-reconcile/SKILL.md"
  _plugin_json "$root"
  printf '%s\n' "$root" >"$_TMPDIR/plugin-root"
  out=$(SPAWN_PLUGIN_ROOT_FILE="$_TMPDIR/plugin-root" _prompt_with_home "$h")
  grep -qF "the file $root/skills/ticket-gate-reconcile/SKILL.md: read that exact file" <<<"$out" || return 1
  # A recorded root that is gone falls back to the install record.
  printf '%s\n' "$_TMPDIR/nowhere" >"$_TMPDIR/plugin-root"
  out=$(SPAWN_PLUGIN_ROOT_FILE="$_TMPDIR/plugin-root" _prompt_with_home "$h")
  grep -qF "ticket-auto-pipeline/9.9.9/skills/ticket-gate-reconcile/SKILL.md: read" <<<"$out"
}

# GitHub #915: an older session's SessionStart rewrote .plugin-root to its own
# cached version (0.140.0) while installed_plugins.json records 0.142.0. The
# installed version is pinned, and the drift is logged.
test_stale_cached_plugin_root_loses_to_installed() {
  local h="$_TMPDIR/home-stale" cache old new out log="$_TMPDIR/TEST-569-pipeline.log"
  mkdir -p "$h/.claude/skills"
  cache="$h/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline"
  old="$cache/0.140.0" new="$cache/0.142.0"
  mkdir -p "$old/skills/ticket-gate-reconcile" "$new/skills/ticket-gate-reconcile"
  echo old >"$old/skills/ticket-gate-reconcile/SKILL.md"
  echo new >"$new/skills/ticket-gate-reconcile/SKILL.md"
  _plugin_json "$old"
  _plugin_json "$new"
  cat >"$h/.claude/plugins/installed_plugins.json" <<EOF
{"plugins": {"ticket-auto-pipeline@willard-pro-claude-plugins": [{"installPath": "$new"}]}}
EOF
  printf '%s\n' "$old" >"$_TMPDIR/plugin-root-stale"
  : >"$log"
  out=$(SPAWN_PLUGIN_ROOT_FILE="$_TMPDIR/plugin-root-stale" _prompt_with_home "$h")
  grep -qF "the file $new/skills/ticket-gate-reconcile/SKILL.md: read that exact file" <<<"$out" || {
    echo "  prompt does not pin the installed 0.142.0 copy: $out" >&2
    return 1
  }
  grep -qF "|META|skill-drift|warn|/ticket-auto-pipeline:ticket-gate-reconcile resolved to $new/" "$log" || {
    echo "  no META|skill-drift line" >&2
    return 1
  }
  # When the recorded root IS the installed version, it is used, silently.
  printf '%s\n' "$new" >"$_TMPDIR/plugin-root-stale"
  : >"$log"
  out=$(SPAWN_PLUGIN_ROOT_FILE="$_TMPDIR/plugin-root-stale" _prompt_with_home "$h")
  grep -qF "the file $new/skills/ticket-gate-reconcile/SKILL.md: read" <<<"$out" &&
    ! grep -q 'skill-drift' "$log"
}

# The SessionStart sync command records CLAUDE_PLUGIN_ROOT next to the libs.
test_session_start_sync_records_plugin_root() {
  local h="$_TMPDIR/home-sync" cmd
  mkdir -p "$h"
  cmd=$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$LIB_DIR/../.claude-plugin/plugin.json")
  HOME="$h" CLAUDE_PLUGIN_ROOT="$(cd "$LIB_DIR/.." && pwd)" bash -c "$cmd" >/dev/null 2>&1
  [ "$(cat "$h/.claude/skills/lib/.plugin-root" 2>/dev/null)" = "$(cd "$LIB_DIR/.." && pwd)" ] &&
    [ -f "$h/.claude/skills/lib/spawn-helper.sh" ]
}

# GitHub #915 follow-up: a fake HOME holding cached 0.1.0 and installed 0.2.0.
# Each version's lib/ holds only a version-named file: no plugin-cache.sh, as in
# a version that predates tap_installed_find, so the guard cannot lean on the
# root it is judging. 0.1.0 carries an old plain-file .in_use marker, 0.2.0 the
# current directory form (per-session pid files).
_sync_home() {
  local h="$1" v c
  c="$h/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline"
  for v in 0.1.0 0.2.0; do
    mkdir -p "$c/$v/lib" "$c/$v/.claude-plugin"
    : >"$c/$v/lib/only-$v.sh"
    printf '{"name":"ticket-auto-pipeline","version":"%s"}\n' "$v" >"$c/$v/.claude-plugin/plugin.json"
  done
  : >"$c/0.1.0/.in_use"
  mkdir -p "$c/0.2.0/.in_use"
  echo '{"pid":1}' >"$c/0.2.0/.in_use/1"
  printf '{"version":2,"plugins":{"ticket-auto-pipeline@willard-pro-claude-plugins":[{"scope":"user","installPath":"%s","version":"0.2.0"}]}}\n' \
    "$c/0.2.0" >"$h/.claude/plugins/installed_plugins.json"
  echo "$c"
}

_run_sync() {
  local h="$1" root="$2"
  shift 2
  env "$@" HOME="$h" CLAUDE_PLUGIN_ROOT="$root" bash "$LIB_DIR/../hooks/lib-sync.sh" 2>&1
}

# A session started from a cached version older than the installed one copies
# nothing, keeps the installed version's marker and says so.
test_session_start_sync_skips_stale_cached_root() {
  local h="$_TMPDIR/home-stale" c out
  mkdir -p "$h"
  c=$(_sync_home "$h")
  out=$(_run_sync "$h" "$c/0.1.0")
  [ ! -e "$h/.claude/skills/lib/only-0.1.0.sh" ] || {
    echo "  stale lib was copied" >&2
    return 1
  }
  [ ! -e "$h/.claude/skills/lib/.plugin-root" ] || {
    echo "  .plugin-root written" >&2
    return 1
  }
  [ -f "$c/0.2.0/.in_use/1" ] && [ -f "$c/0.1.0/.in_use" ] || {
    echo "  an .in_use marker was touched" >&2
    return 1
  }
  grep -q '"systemMessage".*runs 0.1.0 but 0.2.0 is installed' <<<"$out" || {
    echo "  no systemMessage: $out" >&2
    return 1
  }
}

# The installed version syncs silently, drops another version's plain-file
# marker and leaves a directory marker alone.
test_session_start_sync_installed_root_copies() {
  local h="$_TMPDIR/home-inst" c out
  mkdir -p "$h"
  c=$(_sync_home "$h")
  out=$(_run_sync "$h" "$c/0.2.0")
  [ -z "$out" ] || {
    echo "  unexpected output: $out" >&2
    return 1
  }
  [ -f "$h/.claude/skills/lib/only-0.2.0.sh" ] &&
    [ "$(cat "$h/.claude/skills/lib/.plugin-root")" = "$c/0.2.0" ] &&
    [ -f "$c/0.2.0/.in_use/1" ] && [ ! -e "$c/0.1.0/.in_use" ]
}

# plugin-repo-split 2.7: the cache folder of any marketplace is handled, not
# one fixed name. The same install under another marketplace folder: the other
# version's plain-file marker is dropped there too.
test_session_start_sync_any_marketplace_name() {
  local h="$_TMPDIR/home-mkt" c out old
  mkdir -p "$h"
  old=$(_sync_home "$h")
  c="$h/.claude/plugins/cache/some-other-marketplace/ticket-auto-pipeline"
  mkdir -p "$(dirname "$c")"
  mv "$old" "$c"
  rmdir "$(dirname "$old")"
  printf '{"version":2,"plugins":{"ticket-auto-pipeline@some-other-marketplace":[{"scope":"user","installPath":"%s","version":"0.2.0"}]}}\n' \
    "$c/0.2.0" >"$h/.claude/plugins/installed_plugins.json"
  out=$(_run_sync "$h" "$c/0.2.0")
  [ -z "$out" ] || {
    echo "  unexpected output: $out" >&2
    return 1
  }
  [ -f "$h/.claude/skills/lib/only-0.2.0.sh" ] &&
    [ -f "$c/0.2.0/.in_use/1" ] && [ ! -e "$c/0.1.0/.in_use" ] &&
    ! grep -q 'cache/[a-z-]*claude-plugins/' "$LIB_DIR/../hooks/lib-sync.sh"
}

# A second recorded install (another scope) also counts as installed, and a
# directory .in_use on another version produces no error output.
test_session_start_sync_any_recorded_install_copies() {
  local h="$_TMPDIR/home-scopes" c out
  mkdir -p "$h"
  c=$(_sync_home "$h")
  rm -f "$c/0.1.0/.in_use" && mkdir -p "$c/0.1.0/.in_use"
  printf '{"version":2,"plugins":{"ticket-auto-pipeline@willard-pro-claude-plugins":[{"scope":"user","installPath":"%s","version":"0.2.0"},{"scope":"project","installPath":"%s","version":"0.1.0"}]}}\n' \
    "$c/0.2.0" "$c/0.1.0" >"$h/.claude/plugins/installed_plugins.json"
  out=$(_run_sync "$h" "$c/0.1.0")
  [ -z "$out" ] && [ -f "$h/.claude/skills/lib/only-0.1.0.sh" ] && [ -d "$c/0.2.0/.in_use" ]
}

# TICKET_LIB_SYNC_FORCE=1 syncs a stale root anyway.
test_session_start_sync_force_overrides_guard() {
  local h="$_TMPDIR/home-force" c
  mkdir -p "$h"
  c=$(_sync_home "$h")
  _run_sync "$h" "$c/0.1.0" TICKET_LIB_SYNC_FORCE=1 >/dev/null
  [ -f "$h/.claude/skills/lib/only-0.1.0.sh" ] &&
    [ "$(cat "$h/.claude/skills/lib/.plugin-root")" = "$c/0.1.0" ]
}

# ── dispatch ──────────────────────────────────────────────────────────────────

FILTER="${1:-}"
for fn in \
  test_router_skill_has_no_bare_skill_args \
  test_router_skill_has_no_bare_run_instruction \
  test_qualify_bare_names \
  test_qualify_leaves_qualified_and_foreign_names \
  test_plugin_skill_list_matches_skills_dir \
  test_spawn_agent_pre_prompt_is_qualified \
  test_spawn_prompt_pins_installed_skill_file \
  test_spawn_prompt_unpinned_when_not_installed \
  test_checkout_pins_its_own_skill_file \
  test_skill_file_and_skill_ref_agree \
  test_skill_file_ignores_foreign_skills \
  test_plugin_root_pin_beats_cache \
  test_stale_cached_plugin_root_loses_to_installed \
  test_session_start_sync_records_plugin_root \
  test_session_start_sync_skips_stale_cached_root \
  test_session_start_sync_installed_root_copies \
  test_session_start_sync_any_marketplace_name \
  test_session_start_sync_any_recorded_install_copies \
  test_session_start_sync_force_overrides_guard; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
