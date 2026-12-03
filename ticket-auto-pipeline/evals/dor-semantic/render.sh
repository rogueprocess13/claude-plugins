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
scan) prompt=$(dor_semantic_prompt scan "$ticket" "$work/body.md" "$work/scan-result.txt") ;;
*)
  echo "render.sh: unknown KIND '$kind' in $case_dir/case.env" >&2
  exit 1
  ;;
esac

# DROP_CODE=<code> makes a deliberately broken prompt for a sensitivity case:
# the code's vocabulary entry and every other mention of it are removed, so a
# regression suite that still passes on it is not watching that code. A
# builder change that leaves a mention behind stops here, loudly.
drop=$(sed -n 's/^DROP_CODE=//p' "$case_dir/case.env")
if [ -n "$drop" ]; then
  grep -qE "^[0-9]+\. ${drop} " <<<"$prompt" || {
    echo "render.sh: DROP_CODE=$drop has no vocabulary entry in the prompt" >&2
    exit 1
  }
  prompt=$(sed -e "/^[0-9][0-9]*\\. ${drop} /,/^[0-9][0-9]*\\. [A-Z_]* /{/^[0-9][0-9]*\\. ${drop} /d;/^[0-9][0-9]*\\. [A-Z_]* /!d;}" \
    -e "s/ — not test data; use ${drop}//" -e "s/${drop}, //g" -e "s/, ${drop}//g" <<<"$prompt")
  if grep -q "$drop" <<<"$prompt"; then
    echo "render.sh: DROP_CODE=$drop is still named in the prompt: $(grep -m1 "$drop" <<<"$prompt")" >&2
    exit 1
  fi
fi
printf '%s\n' "$prompt"
