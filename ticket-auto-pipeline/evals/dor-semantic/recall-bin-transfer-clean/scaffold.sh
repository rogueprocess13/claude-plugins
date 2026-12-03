#!/usr/bin/env bash
# scaffold.sh — place this case's fixtures and its spawn prompt in the run's
# workspace (the current directory). Run by `claude plugin eval --scaffold`,
# as the person, before the agent starts. The same file in every case.
set -euo pipefail
case_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cp -r "$case_dir/fixtures/." .
tmpl="$(cat "$case_dir/spawn-prompt.tmpl")"
printf '%s\n' "${tmpl//@DIR@/$PWD}" >spawn-prompt.md
