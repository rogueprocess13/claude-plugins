#!/usr/bin/env bash
# test-plugin-requires.sh — minimum versions between plugins (requires.tsv,
# installed-root-resolution B5).
#
# Covers:
#   1. The version compare (fields are numbers, not text).
#   2. plugin_requires_report / plugin_requires_warnings on a fake install:
#      met, not met, not installed, no requires.tsv, comment and bad lines.
#   3. The CLI (`requires`, `warnings`): exit 0 in every case.
#   4. The rows of both env checks and the planner's entry warning.
#   5. The real files: each plugin ships requires.tsv, names only plugins of
#      this repository, and no minimum is ahead of the version in this
#      repository.
#
# Every case runs with a temp HOME; the real ~/.claude is never read. Run:
#   bash ticket-auto-pipeline/lib/tests/test-plugin-requires.sh

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${LIB_DIR}/../.." && pwd)"
PR="${LIB_DIR}/plugin-root.sh"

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
CACHE="${FX_HOME}/.claude/plugins/cache/mkt"
RECORD="${FX_HOME}/.claude/plugins/installed_plugins.json"
mkdir -p "${FX_HOME}/.claude/plugins"

# install <plugin> <version>: a cache folder with plugin.json and the resolver.
install() {
  local root="${CACHE}/$1/$2"
  mkdir -p "$root/.claude-plugin" "$root/lib"
  printf '{\n  "name": "%s",\n  "version": "%s"\n}\n' "$1" "$2" >"$root/.claude-plugin/plugin.json"
  cp "$PR" "$root/lib/plugin-root.sh"
}

# record <plugin>=<version>...: the install record names exactly these.
record() {
  local pair sep="" body=""
  for pair in "$@"; do
    body="${body}${sep}\"${pair%%=*}@mkt\":[{\"scope\":\"user\",\"installPath\":\"${CACHE}/${pair%%=*}/${pair#*=}\",\"version\":\"${pair#*=}\"}]"
    sep=","
  done
  printf '{"version":2,"plugins":{%s}}\n' "$body" >"$RECORD"
}

# fx <command...>: runs with the fake HOME, as the installed fleet-controller.
fx() {
  env -u FLEET_WORKER_PID -u FLEET_GENERATION -u PLUGIN_ROOT_FILE -u CLAUDE_PLUGIN_ROOT \
    HOME="$FX_HOME" PLUGIN_ROOT_SELF="${CACHE}/fleet-controller/0.5.0" "$@"
}

echo "=== plugin requires (installed-root-resolution B5) ==="

echo "--- version compare ---"
# shellcheck source=/dev/null
source "$PR"
ge() {
  if _plugin_root_version_ge "$1" "$2"; then echo yes; else echo no; fi
}
expect "0.62.7 is newer than 0.9.4" "yes" "$(ge 0.62.7 0.9.4)"
expect "0.9.4 is older than 0.62.7" "no" "$(ge 0.9.4 0.62.7)"
expect "equal versions meet the minimum" "yes" "$(ge 0.185.0 0.185.0)"
expect "1.0.0 is newer than 0.999.0" "yes" "$(ge 1.0.0 0.999.0)"
expect "a missing field counts as 0" "no" "$(ge 0.185 0.185.1)"
expect "a suffix after the digits is ignored" "yes" "$(ge 0.186.0-rc1 0.186.0)"
expect "leading zeros are not octal" "yes" "$(ge 0.09.0 0.8.0)"

echo "--- report on a fake install ---"
install fleet-controller 0.5.0
install ticket-auto-pipeline 0.9.4
install ticket-planner 0.3.0
install grill-me 0.1.0
printf '# a comment\n\nticket-auto-pipeline\t0.9.0\n' >"${CACHE}/fleet-controller/0.5.0/requires.tsv"
printf '# calls no other plugin\n' >"${CACHE}/ticket-auto-pipeline/0.9.4/requires.tsv"
printf 'ticket-auto-pipeline\t0.62.7\ngrill-me\t0.1.0\n' >"${CACHE}/ticket-planner/0.3.0/requires.tsv"
record fleet-controller=0.5.0 ticket-auto-pipeline=0.9.4 ticket-planner=0.3.0 grill-me=0.1.0

got="$(fx bash "$PR" requires fleet-controller)"
expect "a minimum that is met reads ok" \
  "REQUIRES|fleet-controller|0.5.0|ticket-auto-pipeline|0.9.0|0.9.4|ok" "$got"
expect "a met minimum prints no warning" "" "$(fx bash "$PR" warnings fleet-controller)"

got="$(fx bash "$PR" requires ticket-planner)"
expect "a minimum that is not met reads below; the next line is still read" \
  "$(printf 'REQUIRES|ticket-planner|0.3.0|ticket-auto-pipeline|0.62.7|0.9.4|below\nREQUIRES|ticket-planner|0.3.0|grill-me|0.1.0|0.1.0|ok')" "$got"
expect "one warning line for the minimum that is not met" \
  "ticket-planner 0.3.0 needs ticket-auto-pipeline 0.62.7 or newer, but ticket-auto-pipeline 0.9.4 is installed; update ticket-auto-pipeline" \
  "$(fx bash "$PR" warnings ticket-planner)"

expect "a file with no data line prints nothing" "" "$(fx bash "$PR" requires ticket-auto-pipeline)"
expect "a plugin with no requires.tsv prints nothing" "" "$(fx bash "$PR" requires grill-me)"

got="$(fx bash "$PR" requires)"
expect "no argument reports every plugin" "3" "$(sed -n '/^REQUIRES|/p' <<<"$got" | wc -l | tr -d ' ')"

echo "--- not installed ---"
record fleet-controller=0.5.0 ticket-planner=0.3.0 grill-me=0.1.0
got="$(fx bash "$PR" requires fleet-controller)"
expect "a needed plugin that is not installed reads missing" \
  "REQUIRES|fleet-controller|0.5.0|ticket-auto-pipeline|0.9.0||missing" "$got"
expect "one warning line for the plugin that is not installed" \
  "fleet-controller 0.5.0 needs ticket-auto-pipeline 0.9.0 or newer, but ticket-auto-pipeline is not installed; install ticket-auto-pipeline" \
  "$(fx bash "$PR" warnings fleet-controller)"
rc=0
fx bash "$PR" warnings >/dev/null 2>&1 || rc=$?
expect "warnings exits 0 with a requirement not met" "0" "$rc"
rc=0
fx bash "$PR" requires >/dev/null 2>&1 || rc=$?
expect "requires exits 0 with a requirement not met" "0" "$rc"

echo "--- bad lines and no install ---"
record fleet-controller=0.5.0 ticket-auto-pipeline=0.9.4 ticket-planner=0.3.0 grill-me=0.1.0
printf 'ticket-auto-pipeline\n../etc\t1.0.0\nticket-auto-pipeline\t$(id)\nticket-auto-pipeline\t0.9.4' \
  >"${CACHE}/fleet-controller/0.5.0/requires.tsv"
expect "bad lines are skipped; a last line with no newline is read" \
  "REQUIRES|fleet-controller|0.5.0|ticket-auto-pipeline|0.9.4|0.9.4|ok" "$(fx bash "$PR" requires fleet-controller)"
rm -f "$RECORD"
rc=0
got="$(fx bash "$PR" requires 2>&1)" || rc=$?
expect "no install record: nothing printed, exit 0" "0|" "${rc}|${got}"

echo "--- env-check rows and the planner's entry ---"
printf 'ticket-auto-pipeline\t0.62.7\n' >"${CACHE}/fleet-controller/0.5.0/requires.tsv"
printf 'ticket-auto-pipeline\t0.9.0\n' >"${CACHE}/ticket-planner/0.3.0/requires.tsv"
record fleet-controller=0.5.0 ticket-auto-pipeline=0.9.4 ticket-planner=0.3.0
PROJ="${TMP}/proj"
mkdir -p "$PROJ"
printf 'REPOS_ROOT=%s\n' "$PROJ" >"$PROJ/CLAUDE.md"

rc_base=0
env -u PLUGIN_ROOT_SELF HOME="${TMP}/empty-home" LINEAR_API_KEY=x \
  bash "${REPO_ROOT}/fleet-controller/lib/fleet-env-check.sh" "$PROJ" >/dev/null 2>&1 || rc_base=$?
rc=0
out="$(LINEAR_API_KEY=x fx bash "${REPO_ROOT}/fleet-controller/lib/fleet-env-check.sh" "$PROJ" 2>/dev/null)" || rc=$?
expect "fleet env check: a warn row for the minimum that is not met" "1" \
  "$(grep -c '^PLUGIN_REQUIRES|warn|fleet-controller needs ticket-auto-pipeline >= 0.62.7|ticket-auto-pipeline 0.9.4|ticket-auto-pipeline 0.9.4 is older than the minimum' <<<"$out" || true)"
expect "fleet env check: an ok row for the minimum that is met" "1" \
  "$(grep -c '^PLUGIN_REQUIRES|ok|ticket-planner needs ticket-auto-pipeline >= 0.9.0|ticket-auto-pipeline 0.9.4|$' <<<"$out" || true)"
expect "fleet env check: the warn row changes no exit code" "$rc_base" "$rc"

out="$(ENV_CHECK_SKIP_LINEAR=1 fx bash "${LIB_DIR}/env-check.sh" --mode=full "$PROJ" 2>/dev/null </dev/null)" || true
expect "pipeline env check: a warn row for the minimum that is not met" "1" \
  "$(grep -c '^PLUGIN_REQUIRES|warn|fleet-controller needs ticket-auto-pipeline >= 0.62.7|ticket-auto-pipeline 0.9.4|' <<<"$out" || true)"
expect "pipeline env check: an ok row for the minimum that is met" "1" \
  "$(grep -c '^PLUGIN_REQUIRES|ok|ticket-planner needs ticket-auto-pipeline >= 0.9.0|' <<<"$out" || true)"

out="$(ENV_CHECK_SKIP_LINEAR=1 fx bash "${LIB_DIR}/env-check.sh" --mode=validate "$PROJ" 2>/dev/null </dev/null)" || true
expect "pipeline env check, validate mode: one warn line, one ok line" "1|1" \
  "$(grep -c 'warn.*fleet-controller needs ticket-auto-pipeline >= 0.62.7' <<<"$out" || true)|$(grep -c 'ok.*ticket-planner needs ticket-auto-pipeline >= 0.9.0' <<<"$out" || true)"

record fleet-controller=0.5.0 ticket-planner=0.3.0
out="$(LINEAR_API_KEY=x fx bash "${REPO_ROOT}/fleet-controller/lib/fleet-env-check.sh" "$PROJ" 2>/dev/null)" || true
expect "fleet env check: a warn row for a plugin that is not installed" "2" \
  "$(grep -c '^PLUGIN_REQUIRES|warn|.* needs ticket-auto-pipeline >= .*|ticket-auto-pipeline not installed|' <<<"$out" || true)"

echo "--- the real files ---"
ver() { sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${REPO_ROOT}/$1/.claude-plugin/plugin.json" | sed -n '1p'; }
ahead=""
unknown=""
lines=0
for plugin in ticket-auto-pipeline fleet-controller ticket-planner grill-me; do
  expect "$plugin ships requires.tsv" "yes" "$([ -f "${REPO_ROOT}/${plugin}/requires.tsv" ] && echo yes || echo no)"
  while IFS=$'\t' read -r needs minimum _ || [ -n "$needs" ]; do
    case "$needs" in "" | \#*) continue ;; esac
    lines=$((lines + 1))
    case "$needs" in
    ticket-auto-pipeline | fleet-controller | ticket-planner | grill-me) ;;
    *)
      unknown="${unknown} ${plugin}:${needs}"
      continue
      ;;
    esac
    if [ "$needs" = "$plugin" ] || [ -z "$minimum" ]; then
      unknown="${unknown} ${plugin}:${needs}"
    elif ! _plugin_root_version_ge "$(ver "$needs")" "$minimum"; then
      ahead="${ahead} ${plugin}:${needs}>=${minimum}"
    fi
  done <"${REPO_ROOT}/${plugin}/requires.tsv"
done
expect "every line names another plugin of this repository and a minimum" "" "$unknown"
expect "no minimum is ahead of the version in this repository" "" "$ahead"
got="$(env -u PLUGIN_ROOT_SELF -u PLUGIN_ROOT_FILE HOME="${TMP}/empty-home" bash "$PR" requires)"
expect "the checkout reads every real line" "$lines" "$(sed -n '/^REQUIRES|/p' <<<"$got" | wc -l | tr -d ' ')"
expect "the checkout meets every real minimum" "0" "$(grep -vc '|ok$' <<<"$got" || true)"
expect "the checkout prints no warning" "" \
  "$(env -u PLUGIN_ROOT_SELF -u PLUGIN_ROOT_FILE HOME="${TMP}/empty-home" bash "$PR" warnings)"

echo "--- fleet-controller/requires-flags.tsv (a setting's own minimum) ---"
# Read only with the setting on (control-recorded-facts D1); held to the
# same rule as requires.tsv: another plugin of this repository, a minimum
# no higher than the version in this repository.
flag_ahead=""
flag_unknown=""
flag_lines=0
while IFS=$'\t' read -r flag needs minimum _ || [ -n "$flag" ]; do
  case "$flag" in "" | \#*) continue ;; esac
  flag_lines=$((flag_lines + 1))
  case "$needs" in
  ticket-auto-pipeline | ticket-planner | grill-me) ;;
  *)
    flag_unknown="${flag_unknown} ${flag}:${needs}"
    continue
    ;;
  esac
  if [ -z "$minimum" ]; then
    flag_unknown="${flag_unknown} ${flag}:${needs}"
  elif ! _plugin_root_version_ge "$(ver "$needs")" "$minimum"; then
    flag_ahead="${flag_ahead} ${flag}:${needs}>=${minimum}"
  fi
done <"${REPO_ROOT}/fleet-controller/requires-flags.tsv"
expect "requires-flags.tsv has a line for FLEET_CONTROL_FACTS" "1" \
  "$(grep -c $'^FLEET_CONTROL_FACTS\tticket-auto-pipeline\t' "${REPO_ROOT}/fleet-controller/requires-flags.tsv" || true)"
expect "requires-flags.tsv has a line for a two-user deployment" "1" \
  "$(grep -c $'^two-user-deployment\tticket-auto-pipeline\t' "${REPO_ROOT}/fleet-controller/requires-flags.tsv" || true)"
expect "every requires-flags line names another plugin and a minimum" "" "$flag_unknown"
expect "no setting's minimum is ahead of the version in this repository" "" "$flag_ahead"
expect "requires-flags.tsv has at least one line" "yes" "$([ "$flag_lines" -gt 0 ] && echo yes || echo no)"

echo
echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
