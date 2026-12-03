#!/usr/bin/env bash
# render.sh <case-dir> <work-dir> — print the spawn prompt for one case, built
# by the production builder (dor_semantic_prompt). Called by
# scripts/eval-render.sh; see that script for the contract.
set -eo pipefail
case_dir="$1"
work="$2"
plugin="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
kind=$(sed -n 's/^KIND=//p' "$case_dir/case.env")
ticket=$(sed -n 's/^TICKET=//p' "$case_dir/case.env")
[ -n "$ticket" ] || {
  echo "render.sh: no TICKET in $case_dir/case.env" >&2
  exit 1
}
# shellcheck source=/dev/null
source "$plugin/lib/dor-semantic.sh"
case "$kind" in
scan) dor_semantic_prompt scan "$ticket" "$work/body.md" "$work/scan-result.txt" ;;
*)
  echo "render.sh: unknown KIND '$kind' in $case_dir/case.env" >&2
  exit 1
  ;;
esac
