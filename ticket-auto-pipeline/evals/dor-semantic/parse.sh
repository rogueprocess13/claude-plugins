#!/usr/bin/env bash
# parse.sh <case-dir> <result-file> — judge one result file the way production
# does, for scripts/eval-grade.sh. Prints one JSON object:
#   {"ok": true|false, "error": "<why not>", "findings": [{"code", "quote"}]}
# ok is true only when the production parser (lib/dor-semantic-parse.sh)
# accepts the block AND every quote is found in the case body under the
# production normaliser (the strict test of dor_semantic_findings).
# Exit 0 with the object; non-zero only when this adapter itself cannot run.
set -eo pipefail
case_dir="$1"
result="$2"
plugin="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
kind=$(sed -n 's/^KIND=//p' "$case_dir/case.env")
# shellcheck source=/dev/null
source "$plugin/lib/dor-semantic.sh"

parsed=$(bash "$plugin/lib/dor-semantic-parse.sh" --kind "$kind" --result-file "$result" 2>/dev/null) || true
if [ "$(jq -r '.parse_status // "invalid"' <<<"$parsed" 2>/dev/null)" != "ok" ]; then
  jq -cn --arg e "parser rejected the block: $(jq -r '.parse_error // "no usable block"' <<<"$parsed" 2>/dev/null)" \
    '{ok: false, error: $e, findings: []}'
  exit 0
fi
findings=$(jq -c '[.findings[] | {code, quote}]' <<<"$parsed")
norm_body=$(_dor_semantic_normalise "$(cat "$case_dir/fixtures/body.md")")
err=""
while IFS= read -r q; do
  [ -n "$q" ] || continue
  nq=$(_dor_semantic_normalise "$q")
  case "$norm_body" in
  *"$nq"*) ;;
  *)
    err="a quote is not in the body: ${q:0:120}"
    break
    ;;
  esac
done < <(jq -r '.findings[] | .quote, (.quote_b // empty)' <<<"$parsed")
if [ -n "$err" ]; then
  jq -cn --arg e "$err" --argjson f "$findings" '{ok: false, error: $e, findings: $f}'
else
  jq -cn --argjson f "$findings" '{ok: true, error: "", findings: $f}'
fi
