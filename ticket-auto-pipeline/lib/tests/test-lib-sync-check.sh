#!/usr/bin/env bash
# test-lib-sync-check.sh — the shared scripts in ~/.claude/skills follow the
# installed plugin version when no SessionStart fired (a plugin updated and
# reloaded inside a running session).
#
# Covers lib/lib-sync-check.sh (lib_sync_state, lib_sync_ensure, the CLI) and
# the block at the top of lib/ticket-preamble.sh that calls it. Every case
# runs in a temp HOME with a fake plugin cache holding two versions, each with
# the real hooks/lib-sync.sh; the real ~/.claude is never read or written.
#
# Run: bash ticket-auto-pipeline/lib/tests/test-lib-sync-check.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PLUGIN_ROOT="$(cd "${LIB_DIR}/.." && pwd)"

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
expect() {
  # expect <name> <expected> <got>
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset TICKET_LIB_SYNC_CHECK TICKET_LIB_SYNC_FORCE _TP_LIB_SYNC_REEXEC _TP_LIB_SYNC_NOTE CLAUDE_PLUGIN_ROOT

# The preamble's own block, cut from the real file (from its first line to the
# line before the first lib it sources), with a body that says which version
# ran and how. So the tests run the shipped block, not a copy of it.
_preamble_stub() { # <version> -> stub text on stdout
  awk '/^# heartbeat.sh provides/ { exit } { print }' "$LIB_DIR/ticket-preamble.sh"
  cat <<EOF
if [ "\${BASH_SOURCE[0]}" = "\${0}" ]; then _how=executed; else _how=sourced; fi
echo "body $1 \$_how reexec=\${_TP_LIB_SYNC_REEXEC:-} note=\${_TP_LIB_SYNC_NOTE:-} args=\$*"
echo "$1" >>"\$HOME/body-runs"
EOF
}

# A fresh HOME: cache with 0.9.0 and 0.10.0 (text order would pick 0.9.0),
# ~/.claude/skills synced from 0.9.0. Prints the HOME path.
_mk_home() {
  local h v root
  h=$(mktemp -d "$TMP/home.XXXXXX")
  for v in 0.9.0 0.10.0; do
    root="$h/.claude/plugins/cache/mkt/ticket-auto-pipeline/$v"
    mkdir -p "$root/hooks" "$root/lib"
    cp "$PLUGIN_ROOT/hooks/lib-sync.sh" "$root/hooks/lib-sync.sh"
    cp "$LIB_DIR/lib-sync-check.sh" "$LIB_DIR/plugin-cache.sh" "$root/lib/"
    echo "echo $v" >"$root/lib/version-marker.sh"
    _preamble_stub "$v" >"$root/lib/ticket-preamble.sh"
  done
  mkdir -p "$h/.claude/skills/lib"
  cp "$h/.claude/plugins/cache/mkt/ticket-auto-pipeline/0.9.0/lib/"*.sh "$h/.claude/skills/lib/"
  echo "$h/.claude/plugins/cache/mkt/ticket-auto-pipeline/0.9.0" >"$h/.claude/skills/lib/.plugin-root"
  echo "$h"
}
_cache() { echo "$1/.claude/plugins/cache/mkt/ticket-auto-pipeline"; }
_install() { # <home> <version>...
  local h="$1" v first=1
  shift
  {
    echo '{"version":2,"plugins":{"ticket-auto-pipeline@mkt":['
    for v in "$@"; do
      [ -n "$first" ] || echo ','
      first=""
      echo '{"scope":"user",'
      echo "\"installPath\": \"$(_cache "$h")/$v\"}"
    done
    echo ']}}'
  } >"$h/.claude/plugins/installed_plugins.json"
}
_marker() { cat "$1/.claude/skills/lib/version-marker.sh" 2>/dev/null | sed 's/^echo //'; }
_recorded() { head -1 "$1/.claude/skills/lib/.plugin-root" 2>/dev/null || true; }
_field() { sed -n "s/^$1=//p" <<<"$2"; }
_check() { HOME="$1" bash "$LIB_DIR/lib-sync-check.sh" check 2>/dev/null; }
_ensure() { HOME="$1" bash "$LIB_DIR/lib-sync-check.sh" ensure 2>"$1/stderr"; }

echo "lib-sync-check.sh"

# 1. In sync: nothing is copied.
H=$(_mk_home)
_install "$H" 0.9.0
echo "echo local-edit" >"$H/.claude/skills/lib/version-marker.sh"
out=$(_ensure "$H")
expect "in sync: ok" "ok" "$(_field LIB_SYNC "$out")"
expect "in sync: no copy" "local-edit" "$(_marker "$H")"
expect "in sync: no stderr" "" "$(cat "$H/stderr")"

# 2. Stale: the installed version's files land and .plugin-root is updated.
H=$(_mk_home)
_install "$H" 0.10.0
out=$(_check "$H")
expect "stale: check says stale" "stale" "$(_field LIB_SYNC "$out")"
expect "stale: check RECORDED" "$(_cache "$H")/0.9.0" "$(_field RECORDED "$out")"
expect "stale: check INSTALLED" "$(_cache "$H")/0.10.0" "$(_field INSTALLED "$out")"
expect "stale: check copies nothing" "0.9.0" "$(_marker "$H")"
out=$(_ensure "$H")
expect "stale: ensure says synced" "synced" "$(_field LIB_SYNC "$out")"
expect "stale: files are the installed version's" "0.10.0" "$(_marker "$H")"
expect "stale: .plugin-root updated" "$(_cache "$H")/0.10.0" "$(_recorded "$H")"
expect "stale: one stderr line" "lib-sync: re-synced shared scripts 0.9.0 -> 0.10.0" "$(cat "$H/stderr")"
expect "stale: second check is ok" "ok" "$(_field LIB_SYNC "$(_check "$H")")"

# 3. No record with an install present is stale.
H=$(_mk_home)
_install "$H" 0.10.0
rm -f "$H/.claude/skills/lib/.plugin-root"
expect "no record: stale" "stale" "$(_field LIB_SYNC "$(_check "$H")")"
_ensure "$H" >/dev/null
expect "no record: synced" "0.10.0" "$(_marker "$H")"
expect "no record: stderr names unknown" "lib-sync: re-synced shared scripts unknown -> 0.10.0" "$(cat "$H/stderr")"

# 4. Several installs recorded (scopes): the newest by version, not by text.
H=$(_mk_home)
_install "$H" 0.10.0 0.9.0
expect "two scopes: newest install" "$(_cache "$H")/0.10.0" "$(_field INSTALLED "$(_check "$H")")"

# 5. Recorded root outside the cache (a --plugin-dir checkout): untouched.
H=$(_mk_home)
_install "$H" 0.10.0
mkdir -p "$TMP/checkout/ticket-auto-pipeline"
echo "$TMP/checkout/ticket-auto-pipeline" >"$H/.claude/skills/lib/.plugin-root"
out=$(_ensure "$H")
expect "checkout: ok" "ok" "$(_field LIB_SYNC "$out")"
expect "checkout: no copy" "0.9.0" "$(_marker "$H")"
expect "checkout: record kept" "$TMP/checkout/ticket-auto-pipeline" "$(_recorded "$H")"

# 6. No install recorded: unknown, untouched.
H=$(_mk_home)
out=$(_ensure "$H")
expect "no install: unknown" "unknown" "$(_field LIB_SYNC "$out")"
expect "no install: no copy" "0.9.0" "$(_marker "$H")"
H=$(_mk_home)
echo '{"version":2,"plugins":{"other@mkt":[{"installPath": "/nowhere/other/1.0.0"}]}}' \
  >"$H/.claude/plugins/installed_plugins.json"
expect "other plugin only: unknown" "unknown" "$(_field LIB_SYNC "$(_ensure "$H")")"

# 7. Recorded newer than every install: never synced toward the older one.
H=$(_mk_home)
_install "$H" 0.9.0
cp "$(_cache "$H")/0.10.0/lib/version-marker.sh" "$H/.claude/skills/lib/"
echo "$(_cache "$H")/0.10.0" >"$H/.claude/skills/lib/.plugin-root"
out=$(_ensure "$H")
expect "recorded newer: ok" "ok" "$(_field LIB_SYNC "$out")"
expect "recorded newer: no copy" "0.10.0" "$(_marker "$H")"
expect "recorded newer: record kept" "$(_cache "$H")/0.10.0" "$(_recorded "$H")"

# 8. The comparison is on resolved directories: a symlinked spelling is ok.
H=$(_mk_home)
_install "$H" 0.9.0
ln -s 0.9.0 "$(_cache "$H")/current"
echo "$(_cache "$H")/current" >"$H/.claude/skills/lib/.plugin-root"
expect "symlinked record: ok" "ok" "$(_field LIB_SYNC "$(_check "$H")")"

# 9. TICKET_LIB_SYNC_CHECK=off: untouched.
H=$(_mk_home)
_install "$H" 0.10.0
out=$(TICKET_LIB_SYNC_CHECK=off _ensure "$H")
expect "off: says off" "off" "$(_field LIB_SYNC "$out")"
expect "off: no copy" "0.9.0" "$(_marker "$H")"

# 10. A broken hook: fail open, rc 0, nothing changed.
H=$(_mk_home)
_install "$H" 0.10.0
echo 'echo boom >&2; exit 3' >"$(_cache "$H")/0.10.0/hooks/lib-sync.sh"
rc=0
out=$(_ensure "$H") || rc=$?
expect "broken hook: rc 0" "0" "$rc"
expect "broken hook: says failed" "failed" "$(_field LIB_SYNC "$out")"
expect "broken hook: no copy" "0.9.0" "$(_marker "$H")"
expect "broken hook: record kept" "$(_cache "$H")/0.9.0" "$(_recorded "$H")"

# 11. Unreadable installed_plugins.json and a missing HOME dir: rc 0.
H=$(_mk_home)
echo 'not json at all' >"$H/.claude/plugins/installed_plugins.json"
rc=0
out=$(_ensure "$H") || rc=$?
expect "garbage install file: rc 0" "0" "$rc"
expect "garbage install file: unknown" "unknown" "$(_field LIB_SYNC "$out")"
rc=0
out=$(HOME="$TMP/no-such-home" bash "$LIB_DIR/lib-sync-check.sh" ensure 2>/dev/null) || rc=$?
expect "no HOME dir: rc 0" "0" "$rc"
expect "no HOME dir: unknown" "unknown" "$(_field LIB_SYNC "$out")"

# 12. The sourced function returns 0 under set -e and sets its result.
H=$(_mk_home)
_install "$H" 0.10.0
out=$(HOME="$H" bash -c 'set -eo pipefail; source "$1"; lib_sync_ensure; echo "$LIB_SYNC_RESULT/$LIB_SYNC_ATTEMPTED/$LIB_SYNC_FROM/$LIB_SYNC_TO"' _ \
  "$LIB_DIR/lib-sync-check.sh" 2>/dev/null)
expect "sourced under set -e" "synced/1/0.9.0/0.10.0" "$out"

echo ""
echo "ticket-preamble.sh block"

# 13. Executed with stale libs: syncs, re-execs once, runs the new version.
H=$(_mk_home)
_install "$H" 0.10.0
out=$(HOME="$H" bash "$H/.claude/skills/lib/ticket-preamble.sh" TICKET_ID=TST-1 A=b 2>"$H/stderr")
expect "executed: the new version ran, once, with its arguments" \
  "body 0.10.0 executed reexec=1 note=re-synced shared scripts 0.9.0 -> 0.10.0 args=TICKET_ID=TST-1 A=b" "$out"
expect "executed: body ran once" "0.10.0" "$(cat "$H/body-runs")"
expect "executed: stderr line" "lib-sync: re-synced shared scripts 0.9.0 -> 0.10.0" "$(cat "$H/stderr")"
expect "executed: .plugin-root updated" "$(_cache "$H")/0.10.0" "$(_recorded "$H")"
# A second run is in sync: no exec, no note.
out=$(HOME="$H" bash "$H/.claude/skills/lib/ticket-preamble.sh" TICKET_ID=TST-1 2>/dev/null)
expect "executed again: no re-exec" "body 0.10.0 executed reexec= note= args=TICKET_ID=TST-1" "$out"

# 14. A hook that syncs nothing cannot make it loop: one re-exec, then the run.
H=$(_mk_home)
_install "$H" 0.10.0
echo 'exit 0' >"$(_cache "$H")/0.10.0/hooks/lib-sync.sh"
rc=0
out=$(HOME="$H" timeout 30 bash "$H/.claude/skills/lib/ticket-preamble.sh" TICKET_ID=TST-1 2>/dev/null) || rc=$?
expect "no loop: rc 0" "0" "$rc"
expect "no loop: ran once on the old scripts" "body 0.9.0 executed reexec=1 note= args=TICKET_ID=TST-1" "$out"
expect "no loop: body ran once" "1" "$(wc -l <"$H/body-runs" | tr -d ' ')"

# 15. Sourced with stale libs: syncs, never execs.
H=$(_mk_home)
_install "$H" 0.10.0
out=$(HOME="$H" bash -c 'source "$HOME/.claude/skills/lib/ticket-preamble.sh"; echo "after reexec=${_TP_LIB_SYNC_REEXEC:-}"' 2>/dev/null)
expect "sourced: body ran in the caller, no exec" \
  "body 0.9.0 sourced reexec= note=re-synced shared scripts 0.9.0 -> 0.10.0 args=
after reexec=" "$out"
expect "sourced: files synced" "0.10.0" "$(_marker "$H")"
expect "sourced: body ran once" "1" "$(wc -l <"$H/body-runs" | tr -d ' ')"

# 16. In sync, off, and no install: the preamble just runs.
H=$(_mk_home)
_install "$H" 0.9.0
out=$(HOME="$H" bash "$H/.claude/skills/lib/ticket-preamble.sh" 2>/dev/null)
expect "preamble in sync: plain run" "body 0.9.0 executed reexec= note= args=" "$out"
H=$(_mk_home)
_install "$H" 0.10.0
out=$(HOME="$H" TICKET_LIB_SYNC_CHECK=off bash "$H/.claude/skills/lib/ticket-preamble.sh" 2>/dev/null)
expect "preamble off: plain run" "body 0.9.0 executed reexec= note= args=" "$out"
expect "preamble off: no copy" "0.9.0" "$(_marker "$H")"
H=$(_mk_home)
out=$(HOME="$H" bash "$H/.claude/skills/lib/ticket-preamble.sh" 2>/dev/null)
expect "preamble no install: plain run" "body 0.9.0 executed reexec= note= args=" "$out"

# 17. A preamble in a checkout (outside ~/.claude/skills and the cache) never
#     syncs, whatever HOME holds. This is what keeps the rest of the suite inert.
H=$(_mk_home)
_install "$H" 0.10.0
mkdir -p "$TMP/co/lib"
cp "$LIB_DIR/lib-sync-check.sh" "$LIB_DIR/plugin-cache.sh" "$TMP/co/lib/"
_preamble_stub checkout >"$TMP/co/lib/ticket-preamble.sh"
out=$(HOME="$H" bash "$TMP/co/lib/ticket-preamble.sh" 2>/dev/null)
expect "checkout preamble: plain run" "body checkout executed reexec= note= args=" "$out"
expect "checkout preamble: no copy" "0.9.0" "$(_marker "$H")"

# 18. A preamble in the plugin cache does check.
H=$(_mk_home)
_install "$H" 0.10.0
out=$(HOME="$H" bash "$(_cache "$H")/0.10.0/lib/ticket-preamble.sh" 2>/dev/null)
expect "cache preamble: synced and ran" \
  "body 0.10.0 executed reexec=1 note=re-synced shared scripts 0.9.0 -> 0.10.0 args=" "$out"
expect "cache preamble: files synced" "0.10.0" "$(_marker "$H")"

# 19. The real preamble writes the note as one META|lib-sync line.
if grep -q '_plog "$LOG_FILE" "META" "lib-sync" "info" "$_TP_LIB_SYNC_NOTE"' "$LIB_DIR/ticket-preamble.sh"; then
  pass "preamble logs META|lib-sync"
else
  fail "preamble logs META|lib-sync" "line not found"
fi

# 20. lib-sync-check.sh holds no copy list: hooks/lib-sync.sh is the one sync.
copies=$(awk '/^[[:space:]]*#/ { next } /(^|[^_[:alnum:]])(cp|rsync|mv)[[:space:]]/ { n++ } END { print n + 0 }' "$LIB_DIR/lib-sync-check.sh")
if [ "$copies" -ne 0 ]; then
  fail "no copy in lib-sync-check.sh" "found a copy command"
else
  pass "no copy in lib-sync-check.sh"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
