#!/usr/bin/env bash
# test-fleetd-start.sh — bin/fleetd-start.sh starts the installed fleetd
# (installed-root-resolution, B4).
#
# Every case runs under a temp HOME with a stub python3 first on PATH. The
# stub writes its arguments to a file and exits with STUB_RC. No real fleetd
# starts and the real ~/.claude is never read.
#
# Run: bash fleet-controller/lib/tests/test-fleetd-start.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FLEET_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
START="${FLEET_DIR}/bin/fleetd-start.sh"
RESOLVER="${FLEET_DIR}/lib/plugin-root.sh"

PASS=0
FAIL=0
expect() {
  if [ "$2" = "$3" ]; then
    echo "  PASS $1"
    PASS=$((PASS + 1))
  else
    echo "  FAIL $1: expected '$2', got '$3'"
    FAIL=$((FAIL + 1))
  fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FX_HOME="${TMP}/home"
MKT="test-marketplace"
CACHE="${FX_HOME}/.claude/plugins/cache/${MKT}/fleet-controller"
RECORD="${FX_HOME}/.claude/plugins/installed_plugins.json"
STUB_BIN="${TMP}/bin"
ARGS_FILE="${TMP}/python-args"
mkdir -p "$STUB_BIN" "${FX_HOME}/.claude/plugins" "${FX_HOME}/.claude/skills/lib"

cat >"${STUB_BIN}/python3" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$PYTHON_ARGS_FILE"
exit "${STUB_RC:-0}"
STUB
chmod +x "${STUB_BIN}/python3"

# make_tree <folder> <version> [with-script]: a fleet-controller folder with
# fleetd/__main__.py and plugin.json; with-script also copies the start script
# and the resolver, as an installed version has them.
make_tree() {
  local root="$1" version="$2"
  mkdir -p "$root/fleetd" "$root/.claude-plugin"
  : >"$root/fleetd/__main__.py"
  printf '{"name": "fleet-controller", "version": "%s"}\n' "$version" \
    >"$root/.claude-plugin/plugin.json"
  if [ "${3:-}" = "with-script" ]; then
    mkdir -p "$root/bin" "$root/lib"
    cp "$START" "$root/bin/fleetd-start.sh"
    cp "$RESOLVER" "$root/lib/plugin-root.sh"
  fi
}

write_record() {
  printf '{"version":2,"plugins":{"fleet-controller@%s":[{"scope":"user","installPath":"%s","version":"%s","lastUpdated":"2026-01-02T00:00:00.000Z"}]}}\n' \
    "$MKT" "${CACHE}/${1}" "$1" >"$RECORD"
}

# run_start <script> [args...]: runs the script with the stub python3, prints
# "rc=<n>" and then the stub's arguments, one per line.
run_start() {
  local script="$1" rc=0
  shift
  rm -f "$ARGS_FILE"
  env -i HOME="$FX_HOME" PATH="${STUB_BIN}:${PATH}" PYTHON_ARGS_FILE="$ARGS_FILE" \
    STUB_RC="${STUB_RC:-0}" bash "$script" "$@" >"${TMP}/out" 2>"${TMP}/err" || rc=$?
  echo "rc=${rc}"
  if [ -f "$ARGS_FILE" ]; then
    cat "$ARGS_FILE"
  fi
}

first_arg() { sed -n '2p'; }

echo "=== fleetd-start.sh tests ==="

make_tree "${CACHE}/0.8.0" 0.8.0 with-script
make_tree "${CACHE}/0.9.0" 0.9.0 with-script

# 1. The recorded version starts, with the arguments passed through.
write_record 0.9.0
got="$(run_start "${CACHE}/0.9.0/bin/fleetd-start.sh" --port 21002 --state-dir "/x y/logs")"
expect "recorded version starts with its arguments" \
  "$(printf 'rc=0\n%s\n--port\n21002\n--state-dir\n/x y/logs' "${CACHE}/0.9.0/fleetd/__main__.py")" "$got"

# 2. An old copy of the script still starts the recorded version.
got="$(run_start "${CACHE}/0.8.0/bin/fleetd-start.sh" | first_arg)"
expect "an old copy starts the recorded version" "${CACHE}/0.9.0/fleetd/__main__.py" "$got"

# 3. A downgrade is respected: the record decides, not the highest number.
write_record 0.8.0
got="$(run_start "${CACHE}/0.9.0/bin/fleetd-start.sh" | first_arg)"
expect "the record decides after a downgrade" "${CACHE}/0.8.0/fleetd/__main__.py" "$got"

# 4. A copy in a stable place uses the synced resolver.
write_record 0.9.0
mkdir -p "${TMP}/stable/bin"
cp "$START" "${TMP}/stable/bin/fleetd-start.sh"
cp "$RESOLVER" "${FX_HOME}/.claude/skills/lib/plugin-root.sh"
got="$(run_start "${TMP}/stable/bin/fleetd-start.sh" | first_arg)"
expect "a copy in a stable place starts the recorded version" "${CACHE}/0.9.0/fleetd/__main__.py" "$got"

# 5. The exit code of fleetd is the exit code of the script (exec).
got="$(STUB_RC=75 run_start "${CACHE}/0.9.0/bin/fleetd-start.sh" | sed -n '1p')"
expect "fleetd's exit code 75 passes through" "rc=75" "$got"

# 6. No install record: the script runs the tree it is in.
rm -f "$RECORD"
got="$(run_start "${CACHE}/0.8.0/bin/fleetd-start.sh" | first_arg)"
expect "no install record runs the script's own tree" "${CACHE}/0.8.0/fleetd/__main__.py" "$got"

# 7. A record that names a folder with no fleetd: own tree.
mkdir -p "${CACHE}/0.9.5/.claude-plugin"
printf '{"name": "fleet-controller", "version": "0.9.5"}\n' >"${CACHE}/0.9.5/.claude-plugin/plugin.json"
write_record 0.9.5
got="$(run_start "${CACHE}/0.8.0/bin/fleetd-start.sh" | first_arg)"
expect "a recorded folder with no fleetd falls back to the own tree" "${CACHE}/0.8.0/fleetd/__main__.py" "$got"

# 8. A source checkout runs itself, also on a host with an install.
write_record 0.9.0
make_tree "${TMP}/checkout/fleet-controller" 0.9.9 with-script
got="$(run_start "${TMP}/checkout/fleet-controller/bin/fleetd-start.sh" | first_arg)"
expect "a checkout runs its own fleetd" "${TMP}/checkout/fleet-controller/fleetd/__main__.py" "$got"

# 9. No install and no tree: one line on stderr, exit 1, python never runs.
rm -f "$RECORD" "${FX_HOME}/.claude/skills/lib/plugin-root.sh"
got="$(run_start "${TMP}/stable/bin/fleetd-start.sh")"
expect "no install and no tree exits 1 without starting python" "rc=1" "$got"
expect "one line on stderr" "1" "$(wc -l <"${TMP}/err" | tr -d ' ')"
expect "nothing on stdout" "0" "$(wc -c <"${TMP}/out" | tr -d ' ')"

# 10. The shipped unit starts fleetd through the script and pins no folder.
UNIT="${FLEET_DIR}/systemd/fleetd.service"
expect "the unit's ExecStart uses the start script" "1" \
  "$(grep -c '^ExecStart=.*bin/fleetd-start\.sh' "$UNIT" || true)"
expect "the unit sets no PYTHONPATH" "0" "$(grep -c 'PYTHONPATH' "$UNIT" || true)"
expect "the unit no longer starts the module by name" "0" \
  "$(grep -c 'fleet-controller\.fleetd' "$UNIT" || true)"

echo
echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
