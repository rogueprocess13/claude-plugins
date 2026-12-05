#!/usr/bin/env bash
# test-plugin-update-e2e.sh — a plugin update, end to end, for all four plugins
# (installed-root-resolution, A6).
#
# A fake HOME holds a fake plugin cache with two versions (1.0.0, 2.0.0) of
# ticket-auto-pipeline, fleet-controller, ticket-planner and grill-me, built
# from this checkout. Version 1.0.0 ships one file that 2.0.0 dropped, and one
# file of each plugin says which version it is.
#
#   update       the install record flips to 2.0.0 with no new session; one
#                entry point per plugin brings ~/.claude/skills to 2.0.0
#   old session  a session of the older cached version cannot overwrite it
#   downgrade    a record that names the older version is followed
#   two sessions sessions of different versions, in either order
#
# Nothing reads or writes the real ~/.claude: every command runs through
# lsf_env with the fake HOME.
#
# Usage: bash scripts/tests/test-plugin-update-e2e.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "$REPO_ROOT/ticket-auto-pipeline/lib/tests/lib-sync-fixture.sh"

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
expect() { # <name> <want> <got>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want '$2', got '$3'"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PLUGINS="ticket-auto-pipeline fleet-controller ticket-planner grill-me"
OLD=1.0.0
NEW=2.0.0

# The file of each plugin that carries the version marker, and the file only
# the old version ships.
_marked() {
  case "$1" in
  ticket-auto-pipeline) echo lib/notes-parse.sh ;;
  fleet-controller) echo lib/fleet-config.sh ;;
  ticket-planner) echo lib/branch-directive-gen.sh ;;
  grill-me) echo lib/grill-hold.sh ;;
  esac
}
_dropped() { echo "lib/tst-dropped-$1.sh"; }

# _home <dir> — both versions of all four plugins in <dir>'s plugin cache.
_home() {
  local h="$1" p v r
  mkdir -p "$h"
  for p in $PLUGINS; do
    for v in $OLD $NEW; do
      r=$(lsf_install "$h" "$p" "$v")
      echo "# fixture version $v" >>"$r/$(_marked "$p")"
    done
    echo "# only in $OLD" >"$(lsf_root "$h" "$p" "$OLD")/$(_dropped "$p")"
  done
}
# _record_all <home> <version> [lastUpdated]
_record_all() {
  local p
  for p in $PLUGINS; do lsf_record "$1" "$p" "$2" "${3:-2026-01-01T00:00:00.000Z}"; done
}
# _session_all <home> <version> — a new session of that version, every plugin.
_session_all() {
  local p
  for p in $PLUGINS; do lsf_session "$1" "$p" "$2"; done
}
# _to_old <home> — the state before the update: 1.0.0 recorded and synced.
_to_old() {
  _record_all "$1" "$OLD"
  _session_all "$1" "$OLD"
}

# _assert_version <label> <home> <version> — ~/.claude/skills is exactly that
# version: every stamp names it and the recorded folder, every file a stamp
# lists equals the version's own file, the marker says so, the dropped file is
# there only for the old version, and no file is left that no stamp lists.
_assert_version() {
  local label="$1" h="$2" v="$3" p f root sk bad n want listed
  sk="$h/.claude/skills"
  listed="$TMP/listed.txt"
  : >"$listed"
  for p in $PLUGINS; do
    root=$(lsf_root "$h" "$p" "$v")
    expect "$label: $p stamp version" "$v" "$(lsf_stamp "$h" "$p")"
    expect "$label: $p stamp names the recorded folder" "$root" "$(lsf_stamp "$h" "$p" root)"
    bad=""
    n=0
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      n=$((n + 1))
      echo "$f" >>"$listed"
      [ -f "$sk/$f" ] || bad="$bad missing:$f"
    done < <(lsf_stamp_files "$h" "$p")
    expect "$label: $p every listed file is there" "" "$bad"
    if [ "$n" -gt 0 ]; then pass "$label: $p stamp lists $n files"; else fail "$label: $p stamp lists files" "none"; fi
    f=$(_marked "$p")
    expect "$label: $p $f is the $v file" "# fixture version $v" "$(tail -1 "$sk/$f" 2>/dev/null)"
    if cmp -s "$sk/$f" "$root/$f"; then pass "$label: $p $f equals the installed file"; else fail "$label: $p $f equals the installed file" "differs"; fi
    f=$(_dropped "$p")
    if [ "$v" = "$OLD" ]; then want=yes; else want=no; fi
    if [ -f "$sk/$f" ]; then n=yes; else n=no; fi
    expect "$label: $p dropped file present" "$want" "$n"
  done
  # Every lib/*.sh of each version folder is byte-equal in the shared folder.
  bad=""
  for p in $PLUGINS; do
    root=$(lsf_root "$h" "$p" "$v")
    for f in "$root"/lib/*.sh; do
      cmp -s "$f" "$sk/lib/${f##*/}" || bad="$bad $p/${f##*/}"
    done
  done
  expect "$label: every lib script equals its $v source" "" "$bad"
  # Nothing in ~/.claude/skills/lib that no stamp lists (dot files and the
  # session's own fingerprint file are not synced files).
  bad=""
  while IFS= read -r f; do
    f="${f#"$sk"/}"
    case "${f##*/}" in .* | skill-fingerprints.json) continue ;; esac
    grep -qxF "$f" "$listed" || bad="$bad $f"
  done < <(find "$sk/lib" -maxdepth 1 -type f | sort)
  expect "$label: no file outside the stamps" "" "$bad"
}

# One entry point per plugin. Each runs from the fake ~/.claude/skills (or the
# fake cache for fleetd), as a person or fleetd runs it after an update.
_entry() { # <home> <name>
  local h="$1" sk="$1/.claude/skills"
  case "$2" in
  pipeline)
    (cd "$h/neutral" && lsf_env "$h" timeout 120 bash "$sk/lib/regression-ack.sh" </dev/null >/dev/null 2>&1) || true
    ;;
  fleet)
    (cd "$h/neutral" && lsf_env "$h" env -u LINEAR_API_KEY FLEET_ENV_CHECK_LIVE_PROBE=false \
      timeout 120 bash "$sk/lib/fleet-env-check.sh" "$h/neutral" </dev/null >/dev/null 2>&1) || true
    ;;
  planner)
    (cd "$h/neutral" && lsf_env "$h" timeout 120 bash -c \
      'source "$1" && planner_require_lib_root' _ "$sk/lib/planner-lib-root.sh" </dev/null >/dev/null 2>&1) || true
    ;;
  fleetd)
    # The running fleetd is the old version's own folder in the plugin cache.
    (cd "$h/neutral" && lsf_env "$h" timeout 120 python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
from fleetd import lib_sync
status, rows, detail = lib_sync.check(root=sys.argv[2])
print(status, detail)
sys.exit(0 if status == "ok" else 1)
' "$REPO_ROOT/fleet-controller" "$(lsf_root "$h" fleet-controller "$OLD")" </dev/null >"$TMP/fleetd.out" 2>&1) || true
    ;;
  esac
}

echo "update"

H="$TMP/home"
_home "$H"
mkdir -p "$H/neutral"
_to_old "$H"
_assert_version "before the update" "$H" "$OLD"

# 1. The record flips to 2.0.0. No session starts. One entry point of each
#    plugin, each from the same starting state.
for e in pipeline fleet planner fleetd; do
  _to_old "$H"
  expect "$e: starts from $OLD" "$OLD" "$(lsf_stamp "$H" ticket-auto-pipeline)"
  _record_all "$H" "$NEW" 2026-02-01T00:00:00.000Z
  _entry "$H" "$e"
  if [ "$e" = "fleetd" ]; then expect "fleetd: the cycle check ran" "ok " "$(cat "$TMP/fleetd.out")"; fi
  _assert_version "after $e" "$H" "$NEW"
  # A second run changes nothing.
  cp "$H/.claude/skills/lib/.sync-ticket-auto-pipeline.json" "$TMP/stamp.before"
  _entry "$H" "$e"
  if cmp -s "$TMP/stamp.before" "$H/.claude/skills/lib/.sync-ticket-auto-pipeline.json"; then
    pass "$e: in sync, a second run rewrites nothing"
  else
    fail "$e: in sync, a second run rewrites nothing" "the stamp changed"
  fi
done

echo ""
echo "old session"

# 2. Never downgrade by accident: a session of the older cached version starts
#    (resume, compaction) while 2.0.0 is the recorded install.
_session_all "$H" "$OLD"
_assert_version "after an old session" "$H" "$NEW"
# ... and an entry point run from the old version's own folder in the cache
# does not bring the old files back either.
(cd "$H/neutral" && lsf_env "$H" timeout 120 bash \
  "$(lsf_root "$H" ticket-auto-pipeline "$OLD")/lib/regression-ack.sh" </dev/null >/dev/null 2>&1) || true
_assert_version "after an old entry point" "$H" "$NEW"

echo ""
echo "downgrade"

# 3. A deliberate downgrade: the newest record names the older version.
_record_all "$H" "$OLD" 2026-03-01T00:00:00.000Z
_entry "$H" pipeline
_assert_version "after a downgrade (entry point)" "$H" "$OLD"
# The same through a new session, from 2.0.0.
_record_all "$H" "$NEW" 2026-04-01T00:00:00.000Z
_session_all "$H" "$NEW"
_assert_version "back on $NEW" "$H" "$NEW"
_record_all "$H" "$OLD" 2026-05-01T00:00:00.000Z
_session_all "$H" "$OLD"
_assert_version "after a downgrade (new session)" "$H" "$OLD"
# A session of the version that is no longer recorded changes nothing.
_session_all "$H" "$NEW"
_assert_version "after a session of the unrecorded newer version" "$H" "$OLD"

echo ""
echo "two sessions"

# 4. Two sessions of different versions, 2.0.0 recorded, either order, from an
#    empty shared folder.
H2="$TMP/home-old-first"
_home "$H2"
_record_all "$H2" "$NEW"
_session_all "$H2" "$OLD"
_session_all "$H2" "$NEW"
_assert_version "old session first" "$H2" "$NEW"

H3="$TMP/home-new-first"
_home "$H3"
_record_all "$H3" "$NEW"
_session_all "$H3" "$NEW"
_session_all "$H3" "$OLD"
_assert_version "new session first" "$H3" "$NEW"

# Interleaved per plugin: each plugin's two sessions in the opposite order of
# the plugin before it.
H4="$TMP/home-interleaved"
_home "$H4"
_record_all "$H4" "$NEW"
i=0
for p in $PLUGINS; do
  if [ $((i % 2)) -eq 0 ]; then
    lsf_session "$H4" "$p" "$OLD"
    lsf_session "$H4" "$p" "$NEW"
  else
    lsf_session "$H4" "$p" "$NEW"
    lsf_session "$H4" "$p" "$OLD"
  fi
  i=$((i + 1))
done
_assert_version "interleaved sessions" "$H4" "$NEW"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
