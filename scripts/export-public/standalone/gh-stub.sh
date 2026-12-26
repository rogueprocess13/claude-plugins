#!/usr/bin/env bash
# gh-stub.sh — stands in for gh during the standalone check
# (scripts/export-public/standalone-check.sh). No network: every call is
# written to $STANDALONE_CALLS and fails (exit 1), as gh does with no login.
printf 'gh %s\n' "$*" >>"${STANDALONE_CALLS:-/dev/null}"
echo "gh: stub, no network" >&2
exit 1
