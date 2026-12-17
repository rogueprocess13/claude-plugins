#!/usr/bin/env bash
# playwright-scrub.sh — redact typed passwords from Playwright MCP snapshots
# (GitHub #819).
#
# Playwright MCP writes every browser_snapshot, and the snapshot after each
# action, as a YAML accessibility tree under `.playwright-mcp/` in the
# session's working directory (the tickets root). A filled password input is
# recorded with its value in clear text:
#     - textbox "Password" [ref=f6e26]: <the typed password>
# ticket-verify signs in through forms many times per ticket, so these files
# pile up. This script rewrites them in place:
#   1. the value of any `textbox "<name>"` whose name contains "password" or
#      "passcode" (any case) becomes `[REDACTED]`;
#   2. every literal occurrence of the configured UAT test password
#      (UAT_TEST_PASSWORD env, else the UAT_TEST_PASSWORD field of
#      ./CLAUDE.md; on a host with two Linux users only when that file
#      belongs to this user or to root), anywhere in any file, becomes
#      `[REDACTED]`. Values
#      shorter than 4 characters are not matched literally (too many false
#      hits); rule 1 still covers them in a password field.
#
# Usage:
#   playwright-scrub.sh [DIR...]
# DIR defaults to ./.playwright-mcp, plus $REPOS_ROOT/.playwright-mcp when
# REPOS_ROOT is set and differs. A missing DIR is skipped. Prints one line:
#   PLAYWRIGHT_SCRUB files=<scanned> redacted=<files rewritten>
# Never prints a secret. Best-effort: exit 0 unless the usage is wrong (2).

set -u

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_ps_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

case "${1:-}" in
-h | --help)
  sed -n '2,26p' "$0"
  exit 0
  ;;
-*)
  echo "usage: playwright-scrub.sh [DIR...]" >&2
  exit 2
  ;;
esac

# Two-user deployment: the snapshots are the worker's files, and control
# neither rewrites another user's file nor follows a path in its folder. The
# spawner runs this script as the worker, for the default folders only.
if wz_on; then
  if [ $# -eq 0 ] && [ -f "$_ps_lib/control-git.sh" ]; then
    # shellcheck source=control-git.sh
    source "$_ps_lib/control-git.sh"
    if _ps_line=$(control_worker_job 25 . scrub) && [[ "$_ps_line" == "PLAYWRIGHT_SCRUB files="* ]]; then
      echo "$_ps_line"
      exit 0
    fi
  fi
  # `not-run` is what router-step.sh and fleetd log: they drop stderr, and
  # they log nothing for a line that ends in `redacted=0`.
  echo "playwright-scrub: the worker's job did not run; a typed password may still be in the snapshots" >&2
  echo "PLAYWRIGHT_SCRUB files=0 redacted=0 not-run"
  exit 0
fi

_ps_dirs=()
if [ $# -gt 0 ]; then
  _ps_dirs=("$@")
else
  _ps_dirs=("./.playwright-mcp")
  if [ -n "${REPOS_ROOT:-}" ] && [ -d "$REPOS_ROOT/.playwright-mcp" ]; then
    _a=$(cd "$REPOS_ROOT/.playwright-mcp" && pwd -P)
    _b=$(cd ./.playwright-mcp 2>/dev/null && pwd -P || true)
    [ "$_a" = "$_b" ] || _ps_dirs+=("$REPOS_ROOT/.playwright-mcp")
  fi
fi

_ps_secret="${UAT_TEST_PASSWORD:-}"
if [ -z "$_ps_secret" ] && [ -f ./CLAUDE.md ] && [ -f "$_ps_lib/claude-md-field.sh" ]; then
  # shellcheck source=/dev/null
  source "$_ps_lib/claude-md-field.sh" 2>/dev/null || true
  # On a host with two Linux users the field is read only from a file the
  # rule of claude_md_secret_field accepts; else as before.
  if declare -f claude_md_secret_field >/dev/null 2>&1; then
    _ps_secret=$(claude_md_secret_field ./CLAUDE.md UAT_TEST_PASSWORD || true)
  elif [ -e /etc/fleet-controller/deployment.json ] || [ -L /etc/fleet-controller/deployment.json ]; then
    _ps_secret=""
  elif declare -f claude_md_field >/dev/null 2>&1; then
    _ps_secret=$(claude_md_field ./CLAUDE.md UAT_TEST_PASSWORD 2>/dev/null || true)
  fi
fi
[ "${#_ps_secret}" -ge 4 ] || _ps_secret=""

# The secret reaches awk through the environment, never argv.
_ps_awk='
BEGIN { sec = ENVIRON["_PS_SECRET"]; red = "[REDACTED]" }
{
  line = $0
  if (sec != "") {
    out = ""
    while ((i = index(line, sec)) > 0) {
      out = out substr(line, 1, i - 1) red
      line = substr(line, i + length(sec))
    }
    line = out line
  }
  low = tolower(line)
  if (match(low, /textbox "[^"]*pass(word|code)[^"]*"[^:]*: /)) {
    keep = substr(line, 1, RSTART + RLENGTH - 1)
    rest = substr(line, RSTART + RLENGTH)
    if (rest != "" && rest != red) line = keep red
  }
  print line
}'

_ps_files=0
_ps_redacted=0
for _d in "${_ps_dirs[@]}"; do
  # A snapshot dir that is a symlink is refused: it could point anywhere.
  _d="${_d%/}"
  [ -n "$_d" ] && [ -d "$_d" ] && [ ! -L "$_d" ] || continue
  while IFS= read -r -d '' _f; do
    # Only a regular file this user owns, never through a symlink, is
    # rewritten (a planted link must not get its target overwritten).
    [ -f "$_f" ] && [ ! -L "$_f" ] && [ -O "$_f" ] || continue
    _ps_files=$((_ps_files + 1))
    # Unpredictable temp name in the file's own dir: same filesystem, so the
    # mv below is an atomic rename.
    _tmp=$(mktemp "$(dirname "$_f")/.scrub.XXXXXX" 2>/dev/null) || continue
    if ! _PS_SECRET="$_ps_secret" awk "$_ps_awk" "$_f" >"$_tmp" 2>/dev/null; then
      rm -f "$_tmp"
      continue
    fi
    if cmp -s "$_f" "$_tmp"; then
      rm -f "$_tmp"
      continue
    fi
    chmod --reference="$_f" "$_tmp" 2>/dev/null || chmod 600 "$_tmp" 2>/dev/null || true
    if mv -f "$_tmp" "$_f"; then
      _ps_redacted=$((_ps_redacted + 1))
    else
      rm -f "$_tmp"
    fi
  done < <(find "$_d" -type f ! -name '*.scrub.*' ! -name '.scrub.*' -print0 2>/dev/null)
done

echo "PLAYWRIGHT_SCRUB files=$_ps_files redacted=$_ps_redacted"
exit 0
