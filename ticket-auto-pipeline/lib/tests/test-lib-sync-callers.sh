#!/usr/bin/env bash
# test-lib-sync-callers.sh — the shared-scripts freshness check at the entry
# points (installed-root-resolution, A4).
#
# A plugin updated inside a running session fires no SessionStart, so each
# entry point calls lib_sync_entry (lib/lib-sync-check.sh) first and, when a
# sync hook ran and the script was executed, runs itself again once.
#
#   static     which files call the check, and which must never (flow.sh,
#              plog.sh, heartbeat.sh, detect-resume.sh, outbox-drain.sh, hooks)
#   entry      lib_sync_entry: executed, sourced, guard, off switch, in sync,
#              a checkout (inert), the plugin cache, the `entry` CLI
#   operators  the pipeline's eight operator scripts, run from a fake
#              ~/.claude/skills after an update with no new session
#
# Every case runs in a temp HOME (lib-sync-fixture.sh). Nothing reads or
# writes the real ~/.claude.
#
# Usage: bash test-lib-sync-callers.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO_ROOT="$(cd "$PLUGIN_ROOT/.." && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib-sync-fixture.sh"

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
P=ticket-auto-pipeline

# Lines of a file that are not comments.
_code() { grep -v '^[[:space:]]*#' "$1"; }
_count() { # <pattern> <file> -> number of matching code lines
  local n
  n=$(_code "$2" | grep -c -- "$1") || true
  echo "${n:-0}"
}

echo "static"

# 1. Hot paths and hooks never run the check.
for f in \
  "$PLUGIN_ROOT/skills/ticket-flow/flow.sh" \
  "$PLUGIN_ROOT/lib/plog.sh" \
  "$PLUGIN_ROOT/lib/heartbeat.sh" \
  "$PLUGIN_ROOT/skills/ticket-detect-resume/detect-resume.sh" \
  "$PLUGIN_ROOT/skills/ticket-flow/outbox-drain.sh" \
  "$PLUGIN_ROOT"/hooks/*.sh \
  "$REPO_ROOT"/fleet-controller/hooks/*.sh \
  "$REPO_ROOT"/ticket-planner/hooks/*.sh \
  "$REPO_ROOT"/grill-me/hooks/*.sh; do
  [ -f "$f" ] || {
    fail "hot path exists: ${f#"$REPO_ROOT"/}" "missing"
    continue
  }
  expect "no check in ${f#"$REPO_ROOT"/}" "0" "$(_count 'lib_sync_ensure\|lib_sync_entry\|lib_sync_state\|lib-sync-check\.sh' "$f")"
done

# 2. Executed entry points: one call, one guarded re-exec.
EXECUTED="
ticket-auto-pipeline/skills/ticket-approve/approve.sh
ticket-auto-pipeline/skills/ticket-reject/reject.sh
ticket-auto-pipeline/skills/ticket-cancel/cancel.sh
ticket-auto-pipeline/skills/ticket-create/create.sh
ticket-auto-pipeline/skills/ticket-retro/retro.sh
ticket-auto-pipeline/lib/regression-ack.sh
ticket-auto-pipeline/lib/human-cost-report.sh
ticket-auto-pipeline/lib/env-check.sh
fleet-controller/lib/fleet-env-check.sh
fleet-controller/lib/fleet-monitor.sh
fleet-controller/lib/fleet-dispatch.sh
"
for rel in $EXECUTED; do
  f="$REPO_ROOT/$rel"
  # shellcheck disable=SC2016
  expect "$rel: one lib_sync_entry call" "1" "$(_count 'lib_sync_entry "${BASH_SOURCE\[0\]}"' "$f")"
  expect "$rel: one guard export" "1" "$(_count 'export LIB_SYNC_REEXEC=1' "$f")"
  # shellcheck disable=SC2016
  expect "$rel: one re-exec of itself" "1" "$(_count 'exec bash "$0" "$@"' "$f")"
  # shellcheck disable=SC2016
  expect "$rel: the block is skipped when the guard is set" "1" "$(_count 'if \[ -z "${LIB_SYNC_REEXEC:-}" \]; then' "$f")"
done

# 3. Sourced entry points sync and never exec.
for rel in fleet-controller/lib/fleet-dashboard.sh ticket-planner/lib/planner-lib-root.sh; do
  f="$REPO_ROOT/$rel"
  # shellcheck disable=SC2016
  expect "$rel: one lib_sync_entry call" "1" "$(_count 'lib_sync_entry "${BASH_SOURCE\[0\]}"' "$f")"
  expect "$rel: never execs" "0" "$(_count 'exec bash' "$f")"
done

# 4. fleet-dispatch.sh and fleet-monitor.sh check only when executed: the call
#    sits after the main guard.
for rel in fleet-controller/lib/fleet-dispatch.sh fleet-controller/lib/fleet-monitor.sh; do
  f="$REPO_ROOT/$rel"
  # shellcheck disable=SC2016
  guard=$(grep -n '^if \[ "${BASH_SOURCE\[0\]}" = "$0" \]; then' "$f" | head -1 | cut -d: -f1)
  call=$(grep -n 'lib_sync_entry "' "$f" | head -1 | cut -d: -f1)
  if [ -n "$guard" ] && [ -n "$call" ] && [ "$call" -gt "$guard" ]; then
    pass "$rel: the check is inside the main guard"
  else
    fail "$rel: the check is inside the main guard" "guard line '$guard', call line '$call'"
  fi
done

# 5. The planner's entry is the function, and no SKILL.md names the check.
if awk '/^planner_require_lib_root\(\)/ { inf = 1 } inf && /lib_sync_entry/ { found = 1 } inf && /^}/ { exit } END { exit(found ? 0 : 1) }' \
  "$REPO_ROOT/ticket-planner/lib/planner-lib-root.sh"; then
  pass "planner_require_lib_root runs the check"
else
  fail "planner_require_lib_root runs the check" "no call inside the function"
fi
n=$(grep -l 'lib-sync-check\|lib_sync_entry' "$REPO_ROOT"/*/skills/*/SKILL.md 2>/dev/null | grep -c .) || true
expect "no SKILL.md names the check" "0" "${n:-0}"

# 6. The check and the sync contract set and unset none of the session
#    markers a person-only check reads (lib/human-terminal.sh).
for rel in ticket-auto-pipeline/lib/lib-sync-check.sh ticket-auto-pipeline/hooks/sync-contract.sh \
  ticket-auto-pipeline/hooks/lib-sync.sh; do
  n=$(grep -c 'CLAUDE_CODE_SESSION_ID\|FLEET_WORKER_PID\|FLEET_GENERATION' "$REPO_ROOT/$rel") || true
  expect "$rel names no session marker" "0" "${n:-0}"
done
n=$(_count '^[[:space:]]*unset \|env -u \|env -i ' "$PLUGIN_ROOT/lib/lib-sync-check.sh")
expect "lib-sync-check.sh unsets nothing" "0" "$n"

echo ""
echo "lib_sync_entry"

H="$TMP/home"
mkdir -p "$H"
R1=$(lsf_install "$H" "$P" 0.1.0)
R2=$(lsf_install "$H" "$P" 0.2.0)
lsf_record "$H" "$P" 0.1.0
lsf_session "$H" "$P" 0.1.0
expect "fixture: a session on 0.1.0 wrote the stamp" "0.1.0" "$(lsf_stamp "$H" "$P")"
SK="$H/.claude/skills"

# A minimal entry point, the way the real ones call the check.
_write_entry() { # <file>
  cat >"$1" <<'ENTRY'
#!/usr/bin/env bash
_d="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$_d/lib-sync-check.sh"
if lib_sync_entry "${BASH_SOURCE[0]}"; then echo "ENTRY=reexec"; else echo "ENTRY=continue"; fi
ENTRY
}
_write_entry "$SK/lib/tst-entry.sh"
_update() { # the plugin is updated inside a running session: record only
  lsf_record "$H" "$P" 0.2.0 2026-02-01T00:00:00.000Z
}
_reset() { # back to: 0.1.0 synced and recorded
  lsf_record "$H" "$P" 0.1.0
  lsf_env "$H" env TICKET_LIB_SYNC_FORCE=1 CLAUDE_PLUGIN_ROOT="$R1" bash "$R1/hooks/lib-sync.sh" >/dev/null 2>&1
  _write_entry "$SK/lib/tst-entry.sh"
}

# 7. In sync: nothing runs.
out=$(lsf_env "$H" bash "$SK/lib/tst-entry.sh" 2>&1)
expect "in sync: no re-exec, no output" "ENTRY=continue" "$out"

# 8. Executed after an update: synced, and the caller must run itself again.
_update
out=$(lsf_env "$H" bash "$SK/lib/tst-entry.sh" 2>"$TMP/err")
expect "executed: re-exec wanted" "ENTRY=reexec" "$out"
expect "executed: stamp is the installed version" "0.2.0" "$(lsf_stamp "$H" "$P")"
expect "executed: one stderr line" "lib-sync: $P re-synced 0.1.0 -> 0.2.0" "$(cat "$TMP/err")"

# 9. Sourced after an update: synced, never a re-exec.
_reset
_update
out=$(lsf_env "$H" bash -c 'source "$1"' _ "$SK/lib/tst-entry.sh" 2>/dev/null)
expect "sourced: no re-exec" "ENTRY=continue" "$out"
expect "sourced: still synced" "0.2.0" "$(lsf_stamp "$H" "$P")"

# 10. The guard variable: the second run of a re-exec'd script checks nothing.
_reset
_update
out=$(lsf_env "$H" env LIB_SYNC_REEXEC=1 bash "$SK/lib/tst-entry.sh" 2>&1)
expect "guard set: no re-exec" "ENTRY=continue" "$out"
expect "guard set: nothing synced" "0.1.0" "$(lsf_stamp "$H" "$P")"

# 11. The off switch.
out=$(lsf_env "$H" env TICKET_LIB_SYNC_CHECK=off bash "$SK/lib/tst-entry.sh" 2>&1)
expect "off: no re-exec" "ENTRY=continue" "$out"
expect "off: nothing synced" "0.1.0" "$(lsf_stamp "$H" "$P")"

# 12. A checkout or a test fixture is inert: the same files outside
#     ~/.claude/skills and the plugin cache sync nothing, stale or not.
mkdir -p "$TMP/checkout/lib"
cp "$PLUGIN_ROOT/lib/lib-sync-check.sh" "$TMP/checkout/lib/"
_write_entry "$TMP/checkout/lib/tst-entry.sh"
out=$(lsf_env "$H" bash "$TMP/checkout/lib/tst-entry.sh" 2>&1)
expect "checkout: no re-exec, no output" "ENTRY=continue" "$out"
expect "checkout: nothing synced" "0.1.0" "$(lsf_stamp "$H" "$P")"
out=$(lsf_env "$H" bash "$TMP/checkout/lib/lib-sync-check.sh" entry "$TMP/checkout/lib/tst-entry.sh" 2>&1)
expect "checkout: the entry CLI prints nothing" "" "$out"
expect "checkout: the entry CLI synced nothing" "0.1.0" "$(lsf_stamp "$H" "$P")"
# The repository's own scripts, run with this HOME, are a checkout too.
out=$(cd "$H/neutral" && lsf_env "$H" bash "$PLUGIN_ROOT/lib/regression-ack.sh" 2>&1) || true
expect "checkout: a repository script synced nothing" "0.1.0" "$(lsf_stamp "$H" "$P")"

# 13. A caller in the plugin cache is an installed copy.
_write_entry "$R1/lib/tst-entry.sh"
out=$(lsf_env "$H" bash "$R1/lib/tst-entry.sh" 2>/dev/null)
expect "plugin cache: re-exec wanted" "ENTRY=reexec" "$out"
expect "plugin cache: synced" "0.2.0" "$(lsf_stamp "$H" "$P")"

# 14. The entry CLI for an installed caller prints the ensure report.
_reset
_update
out=$(lsf_env "$H" bash "$SK/lib/lib-sync-check.sh" entry "$SK/lib/tst-entry.sh" "$P" 2>/dev/null)
expect "entry CLI: installed caller is synced" "LIB_SYNC|$P|synced|0.2.0|0.2.0" "$out"
rc=0
lsf_env "$H" bash "$SK/lib/lib-sync-check.sh" entry >/dev/null 2>&1 || rc=$?
expect "entry CLI: no caller is a usage error" "2" "$rc"

# 15. One check per shell: a library that checked first (it is sourced, so no
#     re-exec) leaves the answer for the entry point that sourced it.
_reset
_update
cat >"$SK/lib/tst-two.sh" <<'ENTRY'
#!/usr/bin/env bash
_d="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$_d/lib-sync-check.sh"
if lib_sync_entry "$_d/some-library.sh"; then echo "LIB=reexec"; else echo "LIB=continue"; fi
if lib_sync_entry "${BASH_SOURCE[0]}"; then echo "ENTRY=reexec"; else echo "ENTRY=continue"; fi
ENTRY
out=$(lsf_env "$H" bash "$SK/lib/tst-two.sh" 2>"$TMP/err" | tr '\n' ' ')
expect "library first: the library does not re-exec, the entry point does" "LIB=continue ENTRY=reexec " "$out"
expect "library first: one sync only" "1" "$(grep -c 're-synced' "$TMP/err")"

echo ""
echo "operator scripts"

# Version 0.2.0 of each operator script says so before its check block, so a
# run that prints the marker was handled by the installed version.
OPS="ticket-approve/approve.sh ticket-reject/reject.sh ticket-cancel/cancel.sh ticket-create/create.sh ticket-retro/retro.sh lib/regression-ack.sh lib/human-cost-report.sh lib/env-check.sh"
for rel in $OPS; do
  case "$rel" in lib/*) src="$R2/$rel" ;; *) src="$R2/skills/$rel" ;; esac
  awk -v m="echo \"v2:${rel##*/}\" >&2" \
    '/^# Shared scripts freshness \(lib\/lib-sync-check.sh\)/ && !done { print m; done = 1 } { print }' \
    "$src" >"$src.fx" && mv "$src.fx" "$src"
done

_run_op() { # <rel> <args...> -> stdout in $TMP/out, stderr in $TMP/err, rc in OP_RC
  local rel="$1"
  shift
  OP_RC=0
  (cd "$H/neutral" && lsf_env "$H" env -u REPOS_ROOT CLAUDE_CODE_SESSION_ID=tst-session \
    timeout 60 bash "$SK/$rel" "$@" </dev/null >"$TMP/out" 2>"$TMP/err") || OP_RC=$?
}

# 16. Each operator script, run from ~/.claude/skills after an update: the
#     shared folder is synced first, the installed version handles the command
#     once, and the command's own exit code comes back.
for spec in "ticket-approve/approve.sh:4:TST-1" "ticket-reject/reject.sh:4:TST-1" \
  "ticket-cancel/cancel.sh:1:" "ticket-create/create.sh:1:" "ticket-retro/retro.sh:2:--github-post" \
  "lib/regression-ack.sh:2:" "lib/human-cost-report.sh:2:--no-such-flag" "lib/env-check.sh:2:--anchor-log-dir"; do
  rel="${spec%%:*}"
  rest="${spec#*:}"
  want_rc="${rest%%:*}"
  arg="${rest#*:}"
  name="${rel##*/}"
  _reset
  _update
  if [ "$name" = "env-check.sh" ]; then
    _run_op "$rel" "$arg" "$TMP/anchor"
  elif [ -n "$arg" ]; then
    _run_op "$rel" "$arg"
  else
    _run_op "$rel"
  fi
  expect "$name: shared folder synced first" "0.2.0" "$(lsf_stamp "$H" "$P")"
  expect "$name: handled by the installed version, once" "1" "$(grep -c "^v2:$name\$" "$TMP/err")"
  expect "$name: one sync" "1" "$(grep -c "^lib-sync: $P re-synced 0.1.0 -> 0.2.0\$" "$TMP/err")"
  expect "$name: its own exit code" "$want_rc" "$OP_RC"
  if [ "$name" = "create.sh" ]; then
    expect "create.sh: nothing on stdout" "" "$(cat "$TMP/out")"
  fi
  # In sync now: a second run does not sync and does not re-exec.
  if [ -n "$arg" ] && [ "$name" != "env-check.sh" ]; then _run_op "$rel" "$arg"; elif [ "$name" = "env-check.sh" ]; then _run_op "$rel" "$arg" "$TMP/anchor"; else _run_op "$rel"; fi
  expect "$name: in sync, no second sync" "0" "$(grep -c '^lib-sync:' "$TMP/err")"
  expect "$name: in sync, runs once" "1" "$(grep -c "^v2:$name\$" "$TMP/err")"
done

# 17. A sync that cannot settle does not loop: the installed folder has no
#     plugin.json, so its hook writes no stamp. The script runs itself again
#     once and then goes on.
_reset
_update
mv "$R2/.claude-plugin/plugin.json" "$TMP/plugin.json.keep"
_run_op lib/regression-ack.sh
mv "$TMP/plugin.json.keep" "$R2/.claude-plugin/plugin.json"
expect "unsettled sync: the script still ends with its own exit code" "2" "$OP_RC"
expect "unsettled sync: one attempt" "1" "$(grep -c '^lib-sync: .*re-sync failed' "$TMP/err")"
expect "unsettled sync: the previous stamp is kept" "0.1.0" "$(lsf_stamp "$H" "$P")"

# 18. The off switch on a real script.
_reset
_update
OP_RC=0
(cd "$H/neutral" && lsf_env "$H" env TICKET_LIB_SYNC_CHECK=off bash "$SK/lib/regression-ack.sh" </dev/null >"$TMP/out" 2>"$TMP/err") || OP_RC=$?
expect "off: the script runs" "2" "$OP_RC"
expect "off: nothing synced" "0.1.0" "$(lsf_stamp "$H" "$P")"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
