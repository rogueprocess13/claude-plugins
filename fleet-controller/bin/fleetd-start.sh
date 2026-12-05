#!/usr/bin/env bash
# fleetd-start.sh — start the installed fleetd (installed-root-resolution).
#
# A plugin update puts the new fleet-controller in a new folder,
# ~/.claude/plugins/cache/<marketplace>/fleet-controller/<version>/. A start
# command that names one folder keeps starting the old version. This script
# asks the resolver (lib/plugin-root.sh) for the fleet-controller folder each
# time it runs and then runs
#
#   python3 <folder>/fleetd/__main__.py "$@"
#
# So a copy of this script from an older version, or a copy in a stable place
# such as /usr/local/bin, still starts the version the install record names.
#
# Which folder
#   1. The resolver's answer. The resolver beside this script
#      (<own folder>/lib/plugin-root.sh) is used first, then the synced copy
#      ~/.claude/skills/lib/plugin-root.sh. From a source checkout the
#      resolver answers the checkout itself.
#   2. With no answer (no install record, no resolver): the tree this script
#      is in, when it holds fleetd/__main__.py.
#   3. Otherwise one line on stderr and exit 1.
#
# The process is replaced (exec), so a service manager or a watchdog sees
# fleetd itself and its exit code. A watchdog that looks for the process must
# match `fleetd/__main__.py`; the old `fleet-controller.fleetd` module name is
# not on this command line. See docs/process-supervision.md.

set -u

_fs_self="${BASH_SOURCE[0]:-$0}"
_fs_dir="$(cd "$(dirname "$_fs_self")" 2>/dev/null && pwd)" || _fs_dir=""
_fs_own=""
if [ -n "$_fs_dir" ]; then
  _fs_own="$(cd "$_fs_dir/.." 2>/dev/null && pwd)" || _fs_own=""
fi

_fs_root=""
for _fs_resolver in "${_fs_own:+$_fs_own/lib/plugin-root.sh}" "${HOME:+$HOME/.claude/skills/lib/plugin-root.sh}"; do
  if [ -z "$_fs_resolver" ] || [ ! -f "$_fs_resolver" ]; then
    continue
  fi
  _fs_root="$(bash "$_fs_resolver" fleet-controller 2>/dev/null)" || _fs_root=""
  if [ -n "$_fs_root" ] && [ -f "$_fs_root/fleetd/__main__.py" ]; then
    break
  fi
  _fs_root=""
done

if [ -z "$_fs_root" ] && [ -n "$_fs_own" ] && [ -f "$_fs_own/fleetd/__main__.py" ]; then
  _fs_root="$_fs_own"
fi

if [ -z "$_fs_root" ]; then
  echo "fleetd-start: no installed fleet-controller found (no install record under ~/.claude/plugins, and no fleetd beside this script)" >&2
  exit 1
fi

exec python3 "$_fs_root/fleetd/__main__.py" "$@"
