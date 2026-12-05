#!/usr/bin/env bash
# test-planner-lib-sync.sh — Tests for the SessionStart lib sync hook (#234).
#
# The hook is exercised as a subprocess with HOME, CLAUDE_PLUGIN_ROOT and
# CLAUDE_PROJECT_DIR pointed at a scratch tree, so nothing touches the real
# ~/.claude. CLAUDE_PROJECT_DIR is always set explicitly — left unset the hook
# falls back to $PWD, which during a test run is this very checkout.
#
# Run: bash ticket-planner/lib/tests/test-planner-lib-sync.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="${SCRIPT_DIR}/../../hooks/planner-lib-sync.sh"

TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}

# Build a fake source checkout: <root>/ticket-planner/{lib,.claude-plugin}.
make_checkout() {
  local root="$1" version="$2" body="$3"
  mkdir -p "${root}/ticket-planner/lib" "${root}/ticket-planner/.claude-plugin"
  printf '%s\n' "$body" >"${root}/ticket-planner/lib/planner-state.sh"
  cat >"${root}/ticket-planner/.claude-plugin/plugin.json" <<JSON
{ "name": "ticket-planner", "version": "${version}" }
JSON
}

# Build a fake marketplace cache install and echo its versioned root.
make_cache() {
  local home="$1" version="$2" body="$3"
  local root="${home}/.claude/plugins/cache/willard-pro-claude-plugins/ticket-planner/${version}"
  mkdir -p "${root}/lib" "${root}/.claude-plugin" "${home}/.claude/skills/lib"
  printf '%s\n' "$body" >"${root}/lib/planner-state.sh"
  cat >"${root}/.claude-plugin/plugin.json" <<JSON
{ "name": "ticket-planner", "version": "${version}" }
JSON
  echo "$root"
}

# Run the hook with an isolated HOME. Echoes stdout; env via leading VAR=VAL args.
run_hook() {
  local home="$1" plugin_root="$2" project_dir="$3"
  shift 3
  env HOME="$home" CLAUDE_PLUGIN_ROOT="$plugin_root" CLAUDE_PROJECT_DIR="$project_dir" \
    "$@" bash "$HOOK" 2>/dev/null
}

echo "=== planner-lib-sync.sh tests ==="

# ── Test 1: baseline — installed cache still populates ~/.claude/skills/lib ─────

echo "--- Test 1: baseline cache → skills lib ---"
H="${TMPROOT}/t1/home"
NEUTRAL="${TMPROOT}/t1/elsewhere"
mkdir -p "$NEUTRAL"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
run_hook "$H" "$CACHE" "$NEUTRAL" >/dev/null
if grep -q '^# installed$' "${H}/.claude/skills/lib/planner-state.sh" 2>/dev/null; then
  pass "cache lib/*.sh is copied into ~/.claude/skills/lib"
else
  fail "baseline copy" "skills lib does not hold the cache copy"
fi

# ── Test 2: an explicit PLANNER_DEV_ROOT overlays cache and skills lib ──────────

echo "--- Test 2: PLANNER_DEV_ROOT overlays both destinations ---"
H="${TMPROOT}/t2/home"
NEUTRAL="${TMPROOT}/t2/elsewhere"
mkdir -p "$NEUTRAL"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
make_checkout "${TMPROOT}/t2/src" 0.8.18 "# working tree"
out=$(run_hook "$H" "$CACHE" "$NEUTRAL" PLANNER_DEV_ROOT="${TMPROOT}/t2/src")
if grep -q '^# working tree$' "${CACHE}/lib/planner-state.sh" 2>/dev/null; then
  pass "the checkout's working tree overwrites the plugin cache lib"
else
  fail "dev → cache" "cache lib still holds the installed copy"
fi
if grep -q '^# working tree$' "${H}/.claude/skills/lib/planner-state.sh" 2>/dev/null; then
  pass "the checkout's working tree overwrites ~/.claude/skills/lib"
else
  fail "dev → skills lib" "skills lib still holds the installed copy"
fi
if grep -q "source checkout" <<<"$out"; then
  pass "a dev sync announces itself on stdout"
else
  fail "dev sync notice" "no notice emitted, got '$out'"
fi

# ── Test 3: the checkout is found by walking up from the project dir ────────────

echo "--- Test 3: detection by ancestor walk from CLAUDE_PROJECT_DIR ---"
H="${TMPROOT}/t3/home"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
make_checkout "${TMPROOT}/t3/src" 0.8.18 "# working tree"
mkdir -p "${TMPROOT}/t3/src/ticket-planner/lib/tests"
run_hook "$H" "$CACHE" "${TMPROOT}/t3/src/ticket-planner/lib/tests" >/dev/null
if grep -q '^# working tree$' "${CACHE}/lib/planner-state.sh" 2>/dev/null; then
  pass "a project dir nested inside the checkout resolves it"
else
  fail "ancestor walk" "cache lib was not overlaid"
fi

# ── Test 4: a main worktree is recorded and reused from an unrelated session ────

echo "--- Test 4: main-worktree pointer persists across sessions ---"
H="${TMPROOT}/t4/home"
NEUTRAL="${TMPROOT}/t4/elsewhere"
mkdir -p "$NEUTRAL"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
make_checkout "${TMPROOT}/t4/src" 0.8.18 "# working tree"
git -C "${TMPROOT}/t4/src" init -q 2>/dev/null
git -C "${TMPROOT}/t4/src" -c user.email=t@t -c user.name=t add -A >/dev/null 2>&1
git -C "${TMPROOT}/t4/src" -c user.email=t@t -c user.name=t commit -qm init >/dev/null 2>&1
run_hook "$H" "$CACHE" "${TMPROOT}/t4/src" >/dev/null
POINTER="${H}/.claude/skills/lib/.ticket-planner-dev-root"
if [ -f "$POINTER" ] && grep -q "t4/src/ticket-planner" "$POINTER"; then
  pass "the main worktree is recorded as the dev root"
else
  fail "pointer written" "pointer missing or wrong: $(cat "$POINTER" 2>/dev/null)"
fi
# A later session started outside the checkout still syncs from it.
printf '%s\n' "# second edit" >"${TMPROOT}/t4/src/ticket-planner/lib/planner-state.sh"
run_hook "$H" "$CACHE" "$NEUTRAL" >/dev/null
if grep -q '^# second edit$' "${CACHE}/lib/planner-state.sh" 2>/dev/null; then
  pass "a session started elsewhere syncs from the recorded checkout"
else
  fail "pointer reuse" "cache lib was not refreshed from the recorded checkout"
fi

# ── Test 5: a linked worktree syncs but is never recorded ───────────────────────

echo "--- Test 5: a linked worktree is not recorded as the dev root ---"
H="${TMPROOT}/t5/home"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
make_checkout "${TMPROOT}/t5/src" 0.8.18 "# working tree"
git -C "${TMPROOT}/t5/src" init -q 2>/dev/null
git -C "${TMPROOT}/t5/src" -c user.email=t@t -c user.name=t add -A >/dev/null 2>&1
git -C "${TMPROOT}/t5/src" -c user.email=t@t -c user.name=t commit -qm init >/dev/null 2>&1
git -C "${TMPROOT}/t5/src" worktree add -q -b throwaway "${TMPROOT}/t5/wt" >/dev/null 2>&1
printf '%s\n' "# throwaway branch" >"${TMPROOT}/t5/wt/ticket-planner/lib/planner-state.sh"
run_hook "$H" "$CACHE" "${TMPROOT}/t5/wt" >/dev/null
POINTER="${H}/.claude/skills/lib/.ticket-planner-dev-root"
if grep -q '^# throwaway branch$' "${CACHE}/lib/planner-state.sh" 2>/dev/null; then
  pass "a session inside a linked worktree still syncs from it"
else
  fail "worktree sync" "cache lib was not overlaid from the linked worktree"
fi
if [ ! -f "$POINTER" ]; then
  pass "a linked worktree is not recorded as the global dev root"
else
  fail "worktree pointer" "pointer written: $(cat "$POINTER")"
fi

# ── Test 6: a stale pointer is dropped rather than retried forever ──────────────

echo "--- Test 6: stale pointer is dropped ---"
H="${TMPROOT}/t6/home"
NEUTRAL="${TMPROOT}/t6/elsewhere"
mkdir -p "$NEUTRAL"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
POINTER="${H}/.claude/skills/lib/.ticket-planner-dev-root"
printf '%s\n' "${TMPROOT}/t6/removed-worktree/ticket-planner" >"$POINTER"
run_hook "$H" "$CACHE" "$NEUTRAL" >/dev/null
if [ ! -f "$POINTER" ]; then
  pass "a pointer to a vanished checkout is removed"
else
  fail "stale pointer" "pointer survived: $(cat "$POINTER")"
fi

# ── Test 7: an older checkout must not downgrade the installed plugin ───────────

echo "--- Test 7: version guard blocks a downgrade ---"
H="${TMPROOT}/t7/home"
NEUTRAL="${TMPROOT}/t7/elsewhere"
mkdir -p "$NEUTRAL"
CACHE=$(make_cache "$H" 0.9.0 "# installed")
make_checkout "${TMPROOT}/t7/src" 0.8.1 "# stale clone"
run_hook "$H" "$CACHE" "$NEUTRAL" PLANNER_DEV_ROOT="${TMPROOT}/t7/src" >/dev/null
if grep -q '^# installed$' "${CACHE}/lib/planner-state.sh" 2>/dev/null; then
  pass "a checkout older than the installed version is ignored"
else
  fail "version guard" "the stale clone overwrote the cache"
fi
# Equal versions are the normal case — a fix applied before the version bump.
make_checkout "${TMPROOT}/t7/same" 0.9.0 "# same version fix"
run_hook "$H" "$CACHE" "$NEUTRAL" PLANNER_DEV_ROOT="${TMPROOT}/t7/same" >/dev/null
if grep -q '^# same version fix$' "${CACHE}/lib/planner-state.sh" 2>/dev/null; then
  pass "a checkout at the installed version still syncs"
else
  fail "equal version" "an equal-version checkout was skipped"
fi

# ── Test 8: PLANNER_DEV_SYNC=0 disables the overlay, baseline survives ──────────

echo "--- Test 8: PLANNER_DEV_SYNC=0 opt-out ---"
H="${TMPROOT}/t8/home"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
make_checkout "${TMPROOT}/t8/src" 0.8.18 "# working tree"
run_hook "$H" "$CACHE" "${TMPROOT}/t8/src" PLANNER_DEV_SYNC=0 >/dev/null
if grep -q '^# installed$' "${CACHE}/lib/planner-state.sh" 2>/dev/null; then
  pass "the overlay is skipped when PLANNER_DEV_SYNC=0"
else
  fail "opt-out" "the cache was overlaid despite the opt-out"
fi
if grep -q '^# installed$' "${H}/.claude/skills/lib/planner-state.sh" 2>/dev/null; then
  pass "the baseline cache → skills lib copy still runs under the opt-out"
else
  fail "opt-out baseline" "skills lib was not populated"
fi

# ── Test 9: a no-op run is silent and leaves mtimes alone ───────────────────────

echo "--- Test 9: identical trees are a silent no-op ---"
H="${TMPROOT}/t9/home"
CACHE=$(make_cache "$H" 0.8.18 "# working tree")
make_checkout "${TMPROOT}/t9/src" 0.8.18 "# working tree"
run_hook "$H" "$CACHE" "${TMPROOT}/t9/src" >/dev/null
before=$(stat -c %Y "${CACHE}/lib/planner-state.sh" 2>/dev/null)
out=$(run_hook "$H" "$CACHE" "${TMPROOT}/t9/src")
after=$(stat -c %Y "${CACHE}/lib/planner-state.sh" 2>/dev/null)
if [ -z "$out" ]; then
  pass "nothing is injected into session context when nothing changed"
else
  fail "silent no-op" "hook printed '$out'"
fi
if [ "$before" = "$after" ]; then
  pass "an unchanged file is not rewritten"
else
  fail "mtime churn" "file was rewritten ($before → $after)"
fi

# ── Test 10: an unrelated project dir does not resolve a checkout ───────────────

echo "--- Test 10: unrelated project dirs are ignored ---"
H="${TMPROOT}/t10/home"
NEUTRAL="${TMPROOT}/t10/some-app/src"
mkdir -p "$NEUTRAL" "${TMPROOT}/t10/some-app/ticket-planner/lib"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
# A directory named ticket-planner without the marker + manifest is not a checkout.
run_hook "$H" "$CACHE" "$NEUTRAL" >/dev/null
if grep -q '^# installed$' "${CACHE}/lib/planner-state.sh" 2>/dev/null; then
  pass "a lookalike directory without a planner manifest is rejected"
else
  fail "lookalike" "cache lib was overwritten from a non-plugin directory"
fi

# ── Installed-version guard (#915 follow-up) ────────────────────────────────────

# Record <root> as the one installed ticket-planner in the fake HOME.
record_install() {
  local home="$1" root="$2"
  mkdir -p "${home}/.claude/plugins"
  printf '{"version":2,"plugins":{"ticket-planner@willard-pro-claude-plugins":[{"scope":"user","installPath":"%s"}]}}\n' \
    "$root" >"${home}/.claude/plugins/installed_plugins.json"
}

echo "--- Test 11: a stale cached version does not overwrite the skills lib ---"
H="${TMPROOT}/t11/home"
NEUTRAL="${TMPROOT}/t11/elsewhere"
mkdir -p "$NEUTRAL"
OLD=$(make_cache "$H" 0.8.17 "# old")
NEW=$(make_cache "$H" 0.8.18 "# installed")
record_install "$H" "$NEW"
run_hook "$H" "$NEW" "$NEUTRAL" >/dev/null
out=$(run_hook "$H" "$OLD" "$NEUTRAL")
if grep -q '^# installed$' "${H}/.claude/skills/lib/planner-state.sh"; then
  pass "the installed version's lib survives a session from 0.8.17"
else
  fail "stale baseline" "skills lib holds: $(cat "${H}/.claude/skills/lib/planner-state.sh")"
fi
if grep -q 'runs 0.8.17 but 0.8.18 is installed' <<<"$out"; then
  pass "the stale session is told why nothing was copied"
else
  fail "stale message" "hook printed '$out'"
fi

echo "--- Test 12: the installed version still syncs ---"
H="${TMPROOT}/t12/home"
NEUTRAL="${TMPROOT}/t12/elsewhere"
mkdir -p "$NEUTRAL"
make_cache "$H" 0.8.17 "# old" >/dev/null
NEW=$(make_cache "$H" 0.8.18 "# installed")
record_install "$H" "$NEW"
out=$(run_hook "$H" "$NEW" "$NEUTRAL")
if [ -z "$out" ] && grep -q '^# installed$' "${H}/.claude/skills/lib/planner-state.sh"; then
  pass "the recorded install copies silently"
else
  fail "installed baseline" "out='$out'"
fi

echo "--- Test 13: a stale session's dev overlay is checked against the installed version ---"
H="${TMPROOT}/t13/home"
OLD=$(make_cache "$H" 0.8.16 "# old")
NEW=$(make_cache "$H" 0.8.18 "# installed")
record_install "$H" "$NEW"
run_hook "$H" "$NEW" "${TMPROOT}/t13/elsewhere" >/dev/null
# 0.8.17 is newer than the session (0.8.16) but older than the install.
make_checkout "${TMPROOT}/t13/src" 0.8.17 "# checkout"
run_hook "$H" "$OLD" "${TMPROOT}/t13/src" >/dev/null
if grep -q '^# installed$' "${H}/.claude/skills/lib/planner-state.sh" &&
  grep -q '^# old$' "${OLD}/lib/planner-state.sh"; then
  pass "an older checkout does not downgrade the install through a stale session"
else
  fail "stale overlay" "skills lib holds: $(cat "${H}/.claude/skills/lib/planner-state.sh")"
fi

echo "--- Test 14: PLANNER_LIB_SYNC_FORCE=1 syncs a stale root anyway ---"
H="${TMPROOT}/t14/home"
NEUTRAL="${TMPROOT}/t14/elsewhere"
mkdir -p "$NEUTRAL"
OLD=$(make_cache "$H" 0.8.17 "# old")
NEW=$(make_cache "$H" 0.8.18 "# installed")
record_install "$H" "$NEW"
run_hook "$H" "$OLD" "$NEUTRAL" PLANNER_LIB_SYNC_FORCE=1 >/dev/null
if grep -q '^# old$' "${H}/.claude/skills/lib/planner-state.sh"; then
  pass "the force switch restores the unguarded copy"
else
  fail "force" "skills lib holds: $(cat "${H}/.claude/skills/lib/planner-state.sh")"
fi

# ── Sync contract: stamp and removal (hooks/sync-contract.sh) ───────────────────

stamp_of() { echo "${1}/.claude/skills/lib/.sync-ticket-planner.json"; }
stamp_files() { jq -r '.files[]' "$(stamp_of "$1")" 2>/dev/null | tr '\n' ' '; }

echo "--- Test 15: the baseline copy writes a stamp ---"
H="${TMPROOT}/t15/home"
NEUTRAL="${TMPROOT}/t15/elsewhere"
mkdir -p "$NEUTRAL"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
echo "# helper" >"${CACHE}/lib/planner-helper.sh"
record_install "$H" "$CACHE"
run_hook "$H" "$CACHE" "$NEUTRAL" >/dev/null
ST=$(stamp_of "$H")
if [ "$(jq -r .plugin "$ST")" = "ticket-planner" ] && [ "$(jq -r .version "$ST")" = "0.8.18" ] &&
  [ "$(jq -r .root "$ST")" = "$CACHE" ] && [ -n "$(jq -r .at "$ST")" ] &&
  [ "$(stamp_files "$H")" = "lib/planner-helper.sh lib/planner-state.sh " ]; then
  pass "stamp holds plugin, version, root, files and time"
else
  fail "baseline stamp" "$(cat "$ST" 2>/dev/null)"
fi
if [ -z "$(find "${H}/.claude/skills/lib" -name '.sync-*.tmp.*')" ]; then
  pass "no temp stamp file is left"
else
  fail "temp stamp" "a .tmp file was left behind"
fi

echo "--- Test 16: a version that drops a file removes it, and only it ---"
H="${TMPROOT}/t16/home"
NEUTRAL="${TMPROOT}/t16/elsewhere"
mkdir -p "$NEUTRAL" "${H}/.claude/skills/lib"
echo "# leftover" >"${H}/.claude/skills/lib/planner-leftover.sh"
OLD=$(make_cache "$H" 0.8.17 "# old")
echo "# dropped" >"${OLD}/lib/planner-dropped.sh"
echo "# shared" >"${OLD}/lib/shared-name.sh"
record_install "$H" "$OLD"
run_hook "$H" "$OLD" "$NEUTRAL" >/dev/null
if [ -f "${H}/.claude/skills/lib/planner-leftover.sh" ]; then
  pass "the first run, with no previous stamp, removes nothing"
else
  fail "first run" "a file from before any stamp was removed"
fi
echo "# mine" >"${H}/.claude/skills/lib/my-notes.sh"
echo "# mine" >"${H}/.claude/skills/lib/planner-dropped.sh.bak"
mkdir -p "${H}/.claude/skills/lib/keep-dir"
cat >"${H}/.claude/skills/lib/.sync-grill-me.json" <<JSON
{
  "plugin": "grill-me",
  "version": "1.0.0",
  "root": "/nowhere",
  "files": [
    "lib/shared-name.sh"
  ],
  "at": ""
}
JSON
NEW=$(make_cache "$H" 0.8.18 "# installed")
# A second file, so the copy list is not under half of the previous one (the
# contract's completeness rule would then keep the previous stamp).
echo "# new" >"${NEW}/lib/planner-new.sh"
record_install "$H" "$NEW"
touch -d '2020-01-01 00:00:00' "${H}/.claude/skills/lib/planner-state.sh"
printf '%s\n' "# installed" >"${H}/.claude/skills/lib/planner-state.sh"
touch -d '2020-01-01 00:00:00' "${H}/.claude/skills/lib/planner-state.sh"
run_hook "$H" "$NEW" "$NEUTRAL" >/dev/null
if [ ! -e "${H}/.claude/skills/lib/planner-dropped.sh" ] && [ "$(stamp_files "$H")" = "lib/planner-new.sh lib/planner-state.sh " ]; then
  pass "the dropped file is removed and the new stamp does not list it"
else
  fail "dropped file" "files: $(stamp_files "$H")"
fi
if [ -f "${H}/.claude/skills/lib/shared-name.sh" ]; then
  pass "a dropped file another plugin's stamp lists is kept"
else
  fail "other plugin's file" "shared-name.sh was removed"
fi
if [ -f "${H}/.claude/skills/lib/my-notes.sh" ] && [ -f "${H}/.claude/skills/lib/planner-dropped.sh.bak" ] &&
  [ -f "${H}/.claude/skills/lib/planner-leftover.sh" ] && [ -d "${H}/.claude/skills/lib/keep-dir" ]; then
  pass "a person's file, a .bak, an unlisted leftover and a directory are kept"
else
  fail "person's files" "something no stamp listed was removed"
fi
if [ "$(date -r "${H}/.claude/skills/lib/planner-state.sh" +%Y)" = "2020" ]; then
  pass "an identical file is still not copied again (mtime unchanged)"
else
  fail "copy only when different" "planner-state.sh was rewritten"
fi

echo "--- Test 17: unsafe stamp entries are ignored ---"
H="${TMPROOT}/t17/home"
NEUTRAL="${TMPROOT}/t17/elsewhere"
mkdir -p "$NEUTRAL" "${H}/.claude/skills/lib" "${H}/.claude/skills/old-dir" "${TMPROOT}/t17/outside"
echo x >"${TMPROOT}/t17/outside/file.txt"
echo x >"${H}/.claude/outside.txt"
echo x >"${H}/.claude/skills/old-dir/file.sh"
cat >"$(stamp_of "$H")" <<JSON
{
  "plugin": "ticket-planner",
  "version": "0.8.17",
  "root": "/nowhere",
  "files": [
    "../outside.txt",
    "lib/../../outside.txt",
    "${TMPROOT}/t17/outside/file.txt",
    "old-dir",
    "lib"
  ],
  "at": ""
}
JSON
CACHE=$(make_cache "$H" 0.8.18 "# installed")
run_hook "$H" "$CACHE" "$NEUTRAL" >/dev/null
if [ -f "${TMPROOT}/t17/outside/file.txt" ] && [ -f "${H}/.claude/outside.txt" ] &&
  [ -f "${H}/.claude/skills/old-dir/file.sh" ] && [ -f "${H}/.claude/skills/lib/planner-state.sh" ]; then
  pass "entries with .., an absolute path and a directory remove nothing"
else
  fail "unsafe entries" "a file outside the contract was removed"
fi

echo "--- Test 18: the stamp's root is the checkout when the overlay ran ---"
H="${TMPROOT}/t18/home"
CACHE=$(make_cache "$H" 0.8.18 "# installed")
echo "# cache only" >"${CACHE}/lib/planner-cache-only.sh"
make_checkout "${TMPROOT}/t18/src" 0.8.19 "# checkout"
echo "# dev only" >"${TMPROOT}/t18/src/ticket-planner/lib/planner-dev-only.sh"
run_hook "$H" "$CACHE" "${TMPROOT}/t18/elsewhere" PLANNER_DEV_ROOT="${TMPROOT}/t18/src" >/dev/null
ST=$(stamp_of "$H")
DEV_REAL="$(cd "${TMPROOT}/t18/src/ticket-planner" && pwd -P)"
if [ "$(jq -r .root "$ST")" = "$DEV_REAL" ] && [ "$(jq -r .version "$ST")" = "0.8.19" ]; then
  pass "root and version are the checkout's"
else
  fail "overlay stamp" "root=$(jq -r .root "$ST") version=$(jq -r .version "$ST")"
fi
if [ "$(stamp_files "$H")" = "lib/planner-cache-only.sh lib/planner-dev-only.sh lib/planner-state.sh " ]; then
  pass "the stamp lists the cache's and the checkout's files"
else
  fail "overlay files" "files: $(stamp_files "$H")"
fi

echo "--- Test 19: a stale session leaves the stamp alone ---"
H="${TMPROOT}/t19/home"
NEUTRAL="${TMPROOT}/t19/elsewhere"
mkdir -p "$NEUTRAL"
OLD=$(make_cache "$H" 0.8.17 "# old")
NEW=$(make_cache "$H" 0.8.18 "# installed")
echo "# new only" >"${NEW}/lib/planner-new-only.sh"
record_install "$H" "$NEW"
run_hook "$H" "$NEW" "$NEUTRAL" >/dev/null
before=$(cat "$(stamp_of "$H")")
run_hook "$H" "$OLD" "$NEUTRAL" >/dev/null
if [ "$before" = "$(cat "$(stamp_of "$H")")" ] && [ -f "${H}/.claude/skills/lib/planner-new-only.sh" ]; then
  pass "no stamp is written and nothing is removed from 0.8.17"
else
  fail "stale stamp" "the stamp or a file changed"
fi

echo ""
echo "=== Results ==="
echo "PASS: $PASS | FAIL: $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
