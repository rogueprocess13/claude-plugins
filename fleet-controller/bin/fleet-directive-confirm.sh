#!/usr/bin/env bash
# fleet-directive-confirm.sh — a person confirms (or rejects) a change of an
# epic's Branch Directive that holds the epic's children (control-recorded-
# facts slice 6b-C, plan-6b decision 3.5).
#
# Usage: bash fleet-directive-confirm.sh <EPIC> [--reject]
#            [--root LEDGER_DIR | --repos-root DIR]
#
# With FLEET_CONTROL_FACTS on, fleetd holds the children of an epic whose
# Branch Directive was loosened in the tracker (DIRECTIVE_CHANGED) until a
# person decides, or the directive is put back. This script shows the change
# and asks the person to type a short token; the decision goes into fleetd's
# decision ledger, and fleetd releases the children at its next pass. With
# --reject the decision is recorded as a rejection and the children stay
# held: put the directive back in the tracker to release them.
#
# It runs, from its own folder,
#
#   python3 <folder>/../fleetd/terminal_decision.py directive-change \
#       --epic <EPIC> [--reject] [...]
#
# and passes the exit code on: 0 recorded, 1 failed (a CODE line), 2 usage,
# 3 nothing to confirm, 4 not a person at a terminal (an agent session, a
# fleetd worker, or no terminal), 6 not confirmed. The Python terminal check
# is the one gate; this script sources nothing and reads nothing itself.
# It guards against accidents, not a determined process (one Linux user).

set -u

_fdc_self="${BASH_SOURCE[0]:-$0}"
_fdc_dir="$(cd "$(dirname "$_fdc_self")" 2>/dev/null && pwd)" || _fdc_dir=""
if [ -z "$_fdc_dir" ] || [ ! -f "$_fdc_dir/../fleetd/terminal_decision.py" ]; then
  echo "fleet-directive-confirm: fleetd/terminal_decision.py not found beside this script" >&2
  exit 1
fi

case "${1:-}" in
'' | -h | --help)
  echo "usage: bash fleet-directive-confirm.sh <EPIC> [--reject] [--root LEDGER_DIR | --repos-root DIR]" >&2
  exit 2
  ;;
-*)
  echo "fleet-directive-confirm: the first argument is the epic's issue id" >&2
  exit 2
  ;;
esac

_fdc_epic="$1"
shift
exec python3 "$_fdc_dir/../fleetd/terminal_decision.py" directive-change --epic "$_fdc_epic" "$@"
