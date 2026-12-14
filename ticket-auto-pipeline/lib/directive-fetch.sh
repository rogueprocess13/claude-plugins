#!/usr/bin/env bash
# directive-fetch.sh — fleetd's fetch of a ticket's parent epic and its
# Branch Directive (control-recorded-facts slice 6a, design D8).
#
#   bash directive-fetch.sh <TID>
#
# Control-run: fleetd starts it through the `directive-fetch` helper row
# (fleetd/helpers.tsv, tracker group) with FLEET_CONTROL_FACTS on, and
# nothing else calls it. It fetches the ticket once (`get_issue`, which
# also returns the parent's identifier and description), validates the
# parent's `## Branch Directive` block with branch-directive-check.sh, and
# prints plain `NAME=value` lines. fleetd reads them with its own parser
# (`facts.parse_directive`) and a bash reader would use `kv_read`; the
# output is never sourced or evaluated.
#
# Output, one line each, always in this order:
#   DIRECTIVE_FETCH=<state>   ok | absent | no-parent | malformed | failed
#   DIRECTIVE_EPIC=<id>       the parent's identifier (ok, absent, malformed)
#   DIRECTIVE_BRANCH=         \
#   DIRECTIVE_MERGE_POLICY=    | the validated fields (ok only; empty
#   DIRECTIVE_UAT_POLICY=      | otherwise). An absent `UAT Policy` is
#   DIRECTIVE_BASE=            | printed as its default, `per-ticket`.
#   DIRECTIVE_SYNC_POLICY=     |
#   DIRECTIVE_SCHEMA_VERSION= /
#   DIRECTIVE_BLOCK_SHA256=   sha256 of the `## Branch Directive` block's
#                             text (malformed only; empty otherwise), so
#                             fleetd notes each unreadable version once
#
# States:
#   ok         the parent carries a valid directive
#   absent     the parent carries no `## Branch Directive` block
#   no-parent  the ticket has no parent
#   malformed  the block is there but does not validate (today's
#              BRANCH_DIRECTIVE_INVALID); no field is printed
#   failed     the ticket could not be fetched or read
# Exit 0 whenever a state was printed (failed included); 2 on a usage
# error. Writes nothing and reads no worker file.

_DF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=linear-api.sh
source "$_DF_DIR/linear-api.sh" 2>/dev/null || true
# shellcheck source=planned-ticket-check.sh
source "$_DF_DIR/planned-ticket-check.sh" 2>/dev/null || true
# shellcheck source=branch-directive-check.sh
source "$_DF_DIR/branch-directive-check.sh" 2>/dev/null || true
# linear-api.sh turns on errexit and pipefail when sourced; this script
# decides on every exit status itself and must always print a state.
set +e +o pipefail

# _df_print <state> [epic] — prints every name; the field names come from
# the _DF_* variables the caller set (empty unless the state is ok).
_df_print() {
  local state="$1" epic="${2:-}"
  printf 'DIRECTIVE_FETCH=%s\n' "$state"
  printf 'DIRECTIVE_EPIC=%s\n' "$epic"
  printf 'DIRECTIVE_BRANCH=%s\n' "${_DF_BRANCH:-}"
  printf 'DIRECTIVE_MERGE_POLICY=%s\n' "${_DF_MERGE_POLICY:-}"
  printf 'DIRECTIVE_UAT_POLICY=%s\n' "${_DF_UAT_POLICY:-}"
  printf 'DIRECTIVE_BASE=%s\n' "${_DF_BASE:-}"
  printf 'DIRECTIVE_SYNC_POLICY=%s\n' "${_DF_SYNC_POLICY:-}"
  printf 'DIRECTIVE_SCHEMA_VERSION=%s\n' "${_DF_SCHEMA_VERSION:-}"
  printf 'DIRECTIVE_BLOCK_SHA256=%s\n' "${_DF_BLOCK_SHA256:-}"
}

# _df_block_sha <description> — sha256 (hex) of the description's
# `## Branch Directive` block, or nothing when there is no block or no
# sha256 tool. Only the hash is printed, never the text.
_df_block_sha() {
  local block sum=""
  block=$(_extract_md_section "$1" "Branch Directive" 2>/dev/null) || block=""
  [ -n "$block" ] || return 0
  if command -v sha256sum >/dev/null 2>&1; then
    sum=$(printf '%s' "$block" | sha256sum 2>/dev/null) || sum=""
  elif command -v shasum >/dev/null 2>&1; then
    sum=$(printf '%s' "$block" | shasum -a 256 2>/dev/null) || sum=""
  fi
  sum="${sum%% *}"
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] && printf '%s' "$sum"
  return 0
}

# _df_one_word <value> — the value when it is one printable word (what a
# validated branch name, policy or version always is), else empty.
_df_one_word() {
  local v="$1"
  [[ "$v" =~ ^[[:graph:]]{1,255}$ ]] && [[ "$v" != *"'"* ]] && printf '%s' "$v"
}

directive_fetch_main() {
  local tid="${1:-}"
  _DF_BRANCH="" _DF_MERGE_POLICY="" _DF_UAT_POLICY="" _DF_BASE=""
  _DF_SYNC_POLICY="" _DF_SCHEMA_VERSION="" _DF_BLOCK_SHA256=""
  if ! [[ "$tid" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
    echo "usage: directive-fetch.sh <TID>" >&2
    return 2
  fi
  # Every function this script or the checker calls from a sourced file:
  # a missing one is `failed`, never `absent` (the checker reads a missing
  # section helper as "no block").
  local fn
  for fn in get_issue check_branch_directive_description \
    _validate_branch_name _extract_md_section _extract_field \
    _validate_enum _validate_iso8601; do
    declare -f "$fn" >/dev/null 2>&1 && continue
    echo "directive-fetch: $fn not defined (linear-api.sh, planned-ticket-check.sh or branch-directive-check.sh not found beside this script)" >&2
    _df_print failed
    return 0
  done

  local issue_json
  issue_json=$(get_issue "$tid" 2>/dev/null) || issue_json=""
  if [ -z "$issue_json" ] ||
    ! jq -e 'type == "object" and ((.id != null) or (.identifier != null))' \
      >/dev/null 2>&1 <<<"$issue_json"; then
    _df_print failed
    return 0
  fi

  local parent_ref parent_desc epic
  parent_ref=$(jq -r '(.parent.identifier // .parent.id) // ""' <<<"$issue_json" 2>/dev/null) || parent_ref=""
  if [ -z "$parent_ref" ]; then
    _df_print no-parent
    return 0
  fi
  epic=""
  [[ "$parent_ref" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] && epic="$parent_ref"
  if [ -z "$epic" ]; then
    _df_print failed
    return 0
  fi
  parent_desc=$(jq -r '.parent.description // ""' <<<"$issue_json" 2>/dev/null) || parent_desc=""

  local parsed rc
  parsed=$(check_branch_directive_description "$parent_desc" 2>/dev/null)
  rc=$?
  case "$rc" in
  0) ;;
  1)
    _df_print absent "$epic"
    return 0
    ;;
  *)
    _DF_BLOCK_SHA256=$(_df_block_sha "$parent_desc")
    _df_print malformed "$epic"
    return 0
    ;;
  esac

  # The checker printed `BRANCH_DIRECTIVE_<NAME>='<value>'` lines of values
  # it validated; read them as text, one known name at a time.
  local line name value
  while IFS= read -r line; do
    [[ "$line" =~ ^BRANCH_DIRECTIVE_([A-Z_]+)=\'(.*)\'$ ]] || continue
    name="${BASH_REMATCH[1]}"
    value=$(_df_one_word "${BASH_REMATCH[2]}")
    case "$name" in
    BRANCH) _DF_BRANCH="$value" ;;
    BASE) _DF_BASE="$value" ;;
    MERGE_POLICY) _DF_MERGE_POLICY="$value" ;;
    SYNC_POLICY) _DF_SYNC_POLICY="$value" ;;
    UAT_POLICY) _DF_UAT_POLICY="$value" ;;
    esac
  done <<<"$parsed"
  local block
  block=$(_extract_md_section "$parent_desc" "Branch Directive" 2>/dev/null) || block=""
  _DF_SCHEMA_VERSION=$(_df_one_word "$(_extract_field "Schema-Version" <<<"$block" 2>/dev/null)")
  [[ "$_DF_SCHEMA_VERSION" =~ ^[0-9]{1,9}$ ]] || _DF_SCHEMA_VERSION=""
  if [ -z "$_DF_BRANCH" ] || [ -z "$_DF_MERGE_POLICY" ] || [ -z "$_DF_UAT_POLICY" ]; then
    _DF_BRANCH="" _DF_MERGE_POLICY="" _DF_UAT_POLICY="" _DF_BASE=""
    _DF_SYNC_POLICY="" _DF_SCHEMA_VERSION=""
    _DF_BLOCK_SHA256=$(_df_block_sha "$parent_desc")
    _df_print malformed "$epic"
    return 0
  fi
  _df_print ok "$epic"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  directive_fetch_main "$@"
  exit $?
fi
