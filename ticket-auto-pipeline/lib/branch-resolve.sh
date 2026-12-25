#!/usr/bin/env bash
# branch-resolve.sh — deterministic branch decision for ticket-auto.
# Sourceable bash library. Does NOT set -euo pipefail (caller controls error
# handling). Resolves which branches a ticket should target: the ticket's own
# branch, the base branch it builds on, and an optional integration branch.
#
# Precedence chain (first match wins):
#   1. --branch flag               (BRANCH_SOURCE=flag)
#   2. Parent epic branch directive (BRANCH_SOURCE=epic-directive)
#   3. config.sh BASE_BRANCH        (BRANCH_SOURCE=default)
#
# Dependencies: config.sh, linear-api.sh, branch-directive-check.sh, jq
#
# Usage:
#   source lib/branch-resolve.sh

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
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# Source dependencies (main path — previously only self-test mode did this,
# leaving check_branch_directive_description undefined during real resolution).
_BR_LIB_DIR="$(dirname "${BASH_SOURCE[0]}")"
source "$_BR_LIB_DIR/config.sh" 2>/dev/null || true
source "$_BR_LIB_DIR/linear-api.sh" 2>/dev/null || true
source "$_BR_LIB_DIR/planned-ticket-check.sh" 2>/dev/null || true
source "$_BR_LIB_DIR/branch-directive-check.sh" 2>/dev/null || true
source "$_BR_LIB_DIR/manifest-read.sh" 2>/dev/null || true
# autonomy_effective / autonomy_stricter: the one mode reader (merge_blocked_reason).
source "$_BR_LIB_DIR/autonomy.sh" 2>/dev/null || true

#   resolve_branch_context "CRE-123"
#   resolve_branch_context "CRE-123" --branch "epic/test-x"
#   resolve_branch_context "CRE-123" --title "Fix auth" --parent-json '{"id":"CRE-100","description":"..."}'

# _epic_branch_directive <epic_id> <description>
# Resolves an epic's directive fields (branch, uat_policy, merge_policy) from
# the epic manifest alone (tracker-planner-and-fallback-cutover, 3.5) — no
# live description parse. <description> is accepted for signature stability
# only (every caller still has one in hand from its own ticket fetch) and is
# never read; a missing epic manifest is a reported condition (empty fields,
# _EBD_SOURCE="") rather than a fallback trigger.
#
# Sets _EBD_BRANCH / _EBD_UAT_POLICY / _EBD_MERGE_POLICY and _EBD_SOURCE
# ("manifest" | ""). Returns 0 — the malformed-directive exit 2 this used to
# produce belonged to the live parse; a cached manifest value is never
# re-validated here, since it was already validated once when written. The one
# exit 2 left: control was refused the epic manifest in a two-user deployment
# (manifest_refused). The directive is then unknown, not absent, and the
# strictest policies stand in for it (a person merges, UAT per ticket).
_epic_directive_refused() {
  _EBD_BRANCH="" _EBD_UAT_POLICY="per-ticket" _EBD_MERGE_POLICY="manual" _EBD_SOURCE="refused"
}

_epic_branch_directive() {
  local epic_id="$1"
  _EBD_BRANCH="" _EBD_UAT_POLICY="" _EBD_MERGE_POLICY="" _EBD_SOURCE=""

  local _ebd_r=1
  if [ -n "$epic_id" ] && declare -f epic_manifest_exists >/dev/null 2>&1; then
    _ebd_r=0
    epic_manifest_exists "$epic_id" 2>/dev/null || _ebd_r=$?
    if manifest_refused "$_ebd_r"; then
      _epic_directive_refused
      return 2
    fi
  fi
  if [ "$_ebd_r" -eq 0 ]; then
    _EBD_BRANCH=$(get_epic_manifest_field "$epic_id" branch 2>/dev/null) || _ebd_r=$?
    _EBD_UAT_POLICY=$(get_epic_manifest_field "$epic_id" uat_policy 2>/dev/null) || _ebd_r=$?
    _EBD_MERGE_POLICY=$(get_epic_manifest_field "$epic_id" merge_policy 2>/dev/null) || _ebd_r=$?
    _EBD_SOURCE="manifest"
    if manifest_refused "$_ebd_r"; then
      _epic_directive_refused
      return 2
    fi
  fi
  return 0
}

# ── Control facts: the epic's directive (control-recorded-facts 6b-D) ───────
# With FLEET_CONTROL_FACTS=true fleetd keeps the epic's Branch Directive as
# it fetched and judged it (design D8, D9; plan-6b decisions 3.2, 3.11) and
# writes it to the ticket's facts file (lib/control-facts.sh). The readers
# below use it only when CONTROL_DIRECTIVE_STATE is `verified`:
#   - Merge Policy: the stricter of the control value and today's (''
#     < on-all-children-done < manual) until CONTROL_DIRECTIVE_CONFIRMED=1,
#     then the control value, empty included (D9: a person confirmed the
#     loosening). Review of 6b-D (D-S1): an epic manifest tightened after
#     fleetd's first sight, or a re-parented ticket, is never loosened by an
#     unconfirmed control value;
#   - UAT policy: the same rule (`per-ticket` wins) until confirmed, then
#     the control value (a confirmed `epic` must win, or children park in
#     UAT);
#   - integration branch: the control value when the record is of the
#     epic today's lookup finds (CONTROL_DIRECTIVE_EPIC equals the epic
#     manifest's id) or a person confirmed it; else today's branch (a
#     re-parented ticket keeps its old epic's record, plan-6b 3.10).
# "Confirmed" (round R of the 6b review, R-S1): CONTROL_DIRECTIVE_CONFIRMED=1
# and the ticket's current epic (resolve_ticket_epic; in
# resolve_branch_context its epic_ref) is empty (the parent was lost) or
# CONTROL_DIRECTIVE_EPIC. A confirm of a re-parented ticket's old epic does
# not count for it: today's Branch, the stricter Merge Policy and UAT.
# `unverified`, `none`, a bad value, no facts file, or
# FLEET_CONTROL_FACTS_DIR unset: today's manifest values, as before. Not a
# security boundary: fleetd and its workers are one Linux user.
_BR_CF_STATE=""
_BR_CF_MERGE=""
_BR_CF_UAT=""
_BR_CF_INTEGRATION=""
_BR_CF_CONFIRMED=""
_BR_CF_EPIC=""
_BR_CF_CUR=""
_BR_CF_TOLD=""
# The current epic when control was refused a manifest that names it
# (two-user deployment). No epic has this id, so no confirm counts for it:
# the stricter value of each policy is used. Never "" for a refusal, which
# means "the parent was lost" and lets the confirm of an old epic count.
_BR_CF_UNKNOWN="?"

_branch_cf_clear() {
  _BR_CF_STATE="" _BR_CF_MERGE="" _BR_CF_UAT="" _BR_CF_INTEGRATION="" _BR_CF_CONFIRMED=""
  _BR_CF_EPIC="" _BR_CF_CUR=""
}

# _branch_cf_take [<TID> [<current epic>]] — copy the directive values
# control_facts_load has just read (and checked). rc 0 when the state is
# `verified`. With a confirm, the ticket's current epic (_BR_CF_CUR, round
# R): <current epic> when given (even empty), else resolve_ticket_epic
# <TID>; nothing found reads as empty, a refused manifest as
# _BR_CF_UNKNOWN.
_branch_cf_take() {
  _branch_cf_clear
  [ "${CONTROL_DIRECTIVE_STATE:-}" = verified ] || return 1
  _BR_CF_STATE="verified"
  _BR_CF_MERGE="${CONTROL_MERGE_POLICY:-}"
  _BR_CF_UAT="${CONTROL_UAT_POLICY:-}"
  _BR_CF_INTEGRATION="${CONTROL_INTEGRATION_BRANCH:-}"
  _BR_CF_CONFIRMED="${CONTROL_DIRECTIVE_CONFIRMED:-}"
  _BR_CF_EPIC="${CONTROL_DIRECTIVE_EPIC:-}"
  if [ $# -ge 2 ]; then
    _BR_CF_CUR="${2:-}"
  elif [ "$_BR_CF_CONFIRMED" = 1 ] && [ -n "${1:-}" ] && declare -f resolve_ticket_epic >/dev/null 2>&1; then
    local _cft_rc=0
    _BR_CF_CUR=$(resolve_ticket_epic "$1" 2>/dev/null) || _cft_rc=$?
    if manifest_refused "$_cft_rc"; then
      _BR_CF_CUR="$_BR_CF_UNKNOWN"
    elif [ "$_cft_rc" -ne 0 ]; then
      _BR_CF_CUR=""
    fi
  fi
  return 0
}

# _branch_cf_confirmed — rc 0 when a person's confirm counts for this
# ticket (round R, R-S1): CONTROL_DIRECTIVE_CONFIRMED=1 and its current
# epic is empty (a lost parent) or the confirmed one. fleetd's twins:
# facts.directive_parent_ok, orchestration._control_directive_parent_ok.
_branch_cf_confirmed() {
  [ "$_BR_CF_CONFIRMED" = 1 ] || return 1
  [ -z "$_BR_CF_CUR" ] || [ "$_BR_CF_CUR" = "$_BR_CF_EPIC" ]
}

# _branch_cf_directive <TID> [<current epic>] — read the ticket's facts
# file; rc 0 and the _BR_CF_* values set when fleetd's directive state is
# `verified`, rc 1 with them empty otherwise. FLEET_CONTROL_FACTS_DIR
# unset: rc 1, no file read. <current epic>: as _branch_cf_take.
_branch_cf_directive() {
  local tid="${1:-}" lib
  local -a cur=()
  [ $# -lt 2 ] || cur=("$2")
  _branch_cf_clear
  [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ] || return 1
  [ -n "$tid" ] || return 1
  if ! declare -f control_facts_load >/dev/null 2>&1; then
    lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || lib=""
    if [ -z "$lib" ] || [ ! -f "$lib/control-facts.sh" ]; then
      if [ -z "$_BR_CF_TOLD" ]; then
        _BR_CF_TOLD=1
        echo "branch-resolve: FLEET_CONTROL_FACTS_DIR is set but lib/control-facts.sh is not next to branch-resolve.sh (an older synced lib?); the epic's manifest values are used" >&2
      fi
      return 1
    fi
    # shellcheck source=control-facts.sh
    source "$lib/control-facts.sh" 2>/dev/null || return 1
  fi
  # shellcheck disable=SC2086 # the list of names, split on purpose
  local $CONTROL_FACTS_NAMES KV_READ_SEEN
  control_facts_load "$tid" || return 1
  _branch_cf_take "$tid" "${cur[@]}"
}

# _branch_cf_uat <today's policy> — prints the UAT policy to use after
# _branch_cf_directive (or _merge_cf_load) set the _BR_CF_* values: today's
# unless the state is `verified`; then the control value when confirmed,
# else `epic` only when both say `epic`.
_branch_cf_uat() {
  local today="${1:-}" ctl
  if [ "$_BR_CF_STATE" != verified ]; then
    printf '%s\n' "$today"
    return 0
  fi
  ctl="${_BR_CF_UAT:-per-ticket}"
  if _branch_cf_confirmed; then
    printf '%s\n' "$ctl"
  elif [ "$ctl" = epic ] && [ "$today" = epic ]; then
    printf '%s\n' epic
  else
    printf '%s\n' per-ticket
  fi
}

# _branch_cf_merge_rank <policy> — strictness of a Merge Policy: '' 0,
# on-all-children-done 1, manual 2; any other (today's only, the control
# value is checked) 3, so it is never replaced before a confirm.
_branch_cf_merge_rank() {
  case "${1:-}" in
  "") echo 0 ;;
  on-all-children-done) echo 1 ;;
  manual) echo 2 ;;
  *) echo 3 ;;
  esac
}

# _branch_cf_merge <today's policy> — prints the Merge Policy to use after
# _branch_cf_directive (or _merge_cf_load) set the _BR_CF_* values: today's
# unless the state is `verified`; then the control value when confirmed
# (D9), else the stricter of both, today's on a tie (review of 6b-D,
# D-S1). fleetd's twin: orchestration.control_merge_policy.
_branch_cf_merge() {
  local today="${1:-}"
  if [ "$_BR_CF_STATE" != verified ]; then
    printf '%s\n' "$today"
  elif _branch_cf_confirmed; then
    printf '%s\n' "$_BR_CF_MERGE"
  elif [ "$(_branch_cf_merge_rank "$_BR_CF_MERGE")" -gt "$(_branch_cf_merge_rank "$today")" ]; then
    printf '%s\n' "$_BR_CF_MERGE"
  else
    printf '%s\n' "$today"
  fi
}

# _branch_cf_branch_ok <epic today's lookup found> — rc 0 when the control
# integration branch may be used: the state is `verified` and either a
# person's confirm counts for it (_branch_cf_confirmed, with the epic given
# as its current one) or it is of the same epic (review of 6b-D, D-S1
# branch). A re-parented ticket keeps its old epic's record (plan-6b 3.10),
# so its branch is today's: a confirm of the old epic does not count for it
# (round R, R-S1).
_branch_cf_branch_ok() {
  [ "$_BR_CF_STATE" = verified ] || return 1
  _BR_CF_CUR="${1:-}"
  ! _branch_cf_confirmed || return 0
  [ -n "$_BR_CF_EPIC" ] && [ "$_BR_CF_EPIC" = "${1:-}" ]
}

# branch_cf_uat_policy <TID> <today's policy> [<current epic>] — the UAT
# policy a decision uses: today's with FLEET_CONTROL_FACTS_DIR unset or no
# verified control directive, else as _branch_cf_uat says. <current epic>:
# as _branch_cf_take (a caller that has already resolved the ticket's epic
# passes it, so resolve_ticket_epic is not run twice; round R2, N-c).
# Always rc 0.
branch_cf_uat_policy() {
  local -a cur=()
  [ $# -lt 3 ] || cur=("$3")
  _branch_cf_directive "${1:-}" "${cur[@]}" || true
  _branch_cf_uat "${2:-}"
}

# ── Public API ──────────────────────────────────────────────────────────────

# _branch_ticket_env <TICKET_ID> <labels json>
# The ticket's environment (environment-branches, contract section 4): the
# ticket manifest's `env` field, else exactly one distinct tracker label
# `env:<b>`. A value that is no branch name, or is in no repo's
# REPO_ENV_BRANCHES list, is ignored with a warning. A refused manifest reads
# as no field. Prints the environment or nothing; rc 0.
_branch_ticket_env() {
  local tid="$1" labels_json="${2:-[]}" env="" rc=0
  if declare -f get_ticket_manifest_field >/dev/null 2>&1; then
    env=$(get_ticket_manifest_field "$tid" env 2>/dev/null) || rc=$?
    [ "$rc" -eq 0 ] || env=""
    [ "$env" = null ] && env=""
  fi
  if [ -z "$env" ]; then
    local -a found=()
    mapfile -t found < <(jq -r '(if type == "array" then . else [] end)[]
        | (if type == "object" then (.name // "") else tostring end)
        | select(startswith("env:")) | .[4:]' <<<"$labels_json" 2>/dev/null | LC_ALL=C sort -u)
    if [ "${#found[@]}" -gt 1 ]; then
      echo "branch-resolve: WARN $tid has more than one env: label; ignored" >&2
      return 0
    fi
    env="${found[0]:-}"
  fi
  [ -n "$env" ] || return 0
  if ! _validate_branch_name "$env" || ! declare -f env_branch_known >/dev/null 2>&1 ||
    ! env_branch_known "$env"; then
    echo "branch-resolve: WARN environment '$env' of $tid is in no repo's REPO_ENV_BRANCHES list; ignored" >&2
    return 0
  fi
  printf '%s\n' "$env"
}

# resolve_branch_context <TICKET_ID> [--branch <override>] [--title <title>] [--parent-json <json>]
#                        [--labels-json <json>]
# Resolves branch decisions for a ticket. Emits BRANCH_CONTEXT_RESULT block.
# When --title and --parent-json are provided, skips the get_issue API call
# (test mode); --labels-json gives the issue's labels then (an array of names
# or of {name} objects). On directive validation failure, emits BRANCH_DIRECTIVE_INVALID
# marker and exits non-zero.
resolve_branch_context() {
  local ticket_id="$1"
  shift

  local branch_override=""
  local inline_title=""
  local inline_parent_json=""
  local labels_json="[]"

  while [ $# -gt 0 ]; do
    case "$1" in
    --labels-json)
      labels_json="$2"
      shift 2
      ;;
    --branch)
      branch_override="$2"
      shift 2
      ;;
    --title)
      inline_title="$2"
      shift 2
      ;;
    --parent-json)
      inline_parent_json="$2"
      shift 2
      ;;
    *)
      echo "branch-resolve: unknown option: $1" >&2
      shift
      ;;
    esac
  done

  local title="$inline_title"
  local parent_id=""
  local parent_identifier=""
  local parent_description=""
  # Kept even if parent_id is cleared by a --branch override below — UAT/merge
  # policy is a property of the epic and must resolve regardless of which
  # precedence rule chose the branch itself.
  local epic_ref=""

  # Fetch ticket data if not provided inline
  if [ -z "$inline_title" ]; then
    local issue_json
    issue_json=$(get_issue "$ticket_id" 2>/dev/null) || {
      echo "branch-resolve: failed to fetch ticket $ticket_id" >&2
      return 1
    }

    # Type guard
    if ! echo "$issue_json" | jq -es '.[] | .id and .title' >/dev/null 2>&1; then
      echo "branch-resolve: unexpected response shape for $ticket_id" >&2
      return 1
    fi

    title=$(echo "$issue_json" | jq -r '.title // ""')
    parent_id=$(echo "$issue_json" | jq -r '.parent.id // ""')
    parent_identifier=$(echo "$issue_json" | jq -r '.parent.identifier // ""')
    parent_description=$(echo "$issue_json" | jq -r '.parent.description // ""')
    labels_json=$(echo "$issue_json" | jq -c '[.labels.nodes[]?.name // empty]' 2>/dev/null) || labels_json="[]"
  else
    # Extract parent info from inline JSON
    if [ -n "$inline_parent_json" ]; then
      parent_id=$(echo "$inline_parent_json" | jq -r '.id // ""')
      parent_identifier=$(echo "$inline_parent_json" | jq -r '.identifier // ""')
      parent_description=$(echo "$inline_parent_json" | jq -r '.description // ""')
    fi
  fi
  # GitHub #524: the epic manifest lives under the epic's IDENTIFIER, while
  # .parent.id is the tracker UUID and a planner child's `initiative` is
  # INIT-<n> — neither names the manifest directory. resolve_ticket_epic
  # tries the identifier, then the UUID, then the ticket's initiative, then
  # the epic whose children[] lists this ticket. Only consulted for a ticket
  # with a tracker parent, so a parentless ticket keeps resolving to default.
  if [ -n "$parent_id$parent_identifier" ] && declare -f resolve_ticket_epic >/dev/null 2>&1; then
    local _brc_rc=0
    epic_ref=$(resolve_ticket_epic "$ticket_id" "$parent_identifier" "$parent_id" 2>/dev/null) || _brc_rc=$?
    if manifest_refused "$_brc_rc"; then
      echo "BRANCH_DIRECTIVE_INVALID" >&2
      echo "branch-resolve: the manifest of $ticket_id was refused, its epic is not known — gate-stop" >&2
      return 2
    fi
    [ "$_brc_rc" -eq 0 ] || epic_ref=""
  fi
  [ -n "$parent_id" ] || parent_id="$parent_identifier"

  # ── Generate ticket branch name ───────────────────────────────────────────
  local ticket_branch
  ticket_branch=$(_generate_branch_name "$ticket_id" "$title")

  # ── Resolve base and integration branches ─────────────────────────────────
  local base_branch
  local integration_branch=""
  local branch_source=""
  # Control facts (slice 6b-D): fleetd's verified directive replaces the
  # manifest's integration branch and Merge Policy; --branch stays first.
  local _brc_cf=0 _brc_ebd=0
  # Round R (R-S1): the ticket's current epic is epic_ref (empty with no
  # tracker parent): a confirm of another epic does not count for it.
  if _branch_cf_directive "$ticket_id" "$epic_ref"; then
    _brc_cf=1
  fi

  # Precedence 1: --branch flag
  if [ -n "$branch_override" ]; then
    if ! _validate_branch_name "$branch_override"; then
      echo "branch-resolve: --branch override '$branch_override' failed branch-name validation" >&2
      return 2
    fi
    base_branch="$branch_override"
    integration_branch="$branch_override"
    branch_source="flag"
    parent_id="" # explicit override, ignore parent

  # Precedence 2, control facts on and fleetd's directive verified, of the
  # epic today's lookup finds or confirmed: its Branch (empty: no epic
  # branch, the default below). Another epic, unconfirmed: today's, below.
  elif [ "$_brc_cf" = 1 ] && _branch_cf_branch_ok "$epic_ref"; then
    # Today's values too: the UAT policy below is the stricter of both.
    _epic_branch_directive "$epic_ref" "$parent_description" >/dev/null 2>&1 || true
    _brc_ebd=1
    if [ -n "$_BR_CF_INTEGRATION" ]; then
      base_branch="$_BR_CF_INTEGRATION"
      integration_branch="$_BR_CF_INTEGRATION"
      branch_source="epic-directive"
    fi

  # Precedence 2: parent epic directive — epic manifest first
  # (tracker-local-facts-read-migration), live description parse as fallback.
  elif [ -n "$parent_id" ]; then
    _epic_branch_directive "$epic_ref" "$parent_description"
    local _ebd_rc=$?
    if [ "$_ebd_rc" -eq 2 ]; then
      # tracker-planner-and-fallback-cutover (3.5): _epic_branch_directive no
      # longer parses a live description; its exit 2 is an epic manifest that
      # control may not read. Same BRANCH_DIRECTIVE_INVALID gate-stop
      # contract (ticket-preamble.sh).
      echo "BRANCH_DIRECTIVE_INVALID" >&2
      echo "branch-resolve: parent $parent_id has a malformed or unreadable Branch Directive — gate-stop" >&2
      return 2
    fi

    if [ -n "$_EBD_BRANCH" ]; then
      base_branch="$_EBD_BRANCH"
      integration_branch="$_EBD_BRANCH"
      branch_source="epic-directive"
    elif [ -z "$epic_ref" ] && grep -q '## Branch Directive' <<<"$parent_description"; then
      # #524: a parent that carries a directive but has no resolvable epic
      # manifest used to fall to default silently, branching children off
      # the base and dropping the epic's Merge Policy.
      echo "branch-resolve: WARN parent ${parent_identifier:-$parent_id} has a Branch Directive but no epic manifest was found for $ticket_id — falling back to default (run manifest-backfill.sh)" >&2
    fi
  fi

  # Precedence 3: config default
  if [ -z "$branch_source" ]; then
    base_branch="${BASE_BRANCH:-develop}"
    branch_source="default"
  fi

  # ── Resolve UAT policy and merge policy ───────────────────────────────────
  # Both are properties of the epic, not of the branch target, so they are
  # read from the parent directive regardless of which precedence rule chose
  # the branch — an explicit --branch override retargets the branch, it does
  # not detach the ticket from its epic's acceptance model. Reuses whatever
  # _epic_branch_directive already resolved above when the branch itself came
  # from precedence 2; re-resolves (manifest-first, same helper) otherwise,
  # since a --branch/default branch_source never populated _EBD_*.
  if [ "$branch_source" != "epic-directive" ] && [ "$_brc_ebd" != 1 ]; then
    _epic_branch_directive "$epic_ref" "$parent_description" >/dev/null 2>&1 || true
  fi
  local uat_policy="${_EBD_UAT_POLICY:-per-ticket}"
  # Unlike UAT policy, merge policy has no normalised default — a ticket with
  # no epic directive has no Merge Policy opinion at all, and callers must not
  # treat empty as "auto" (that would defeat the point of the field).
  local merge_policy="${_EBD_MERGE_POLICY:-}"
  if [ "$_brc_cf" = 1 ]; then
    merge_policy=$(_branch_cf_merge "$merge_policy")
    uat_policy=$(_branch_cf_uat "$uat_policy")
  fi

  # The ticket's environment, resolved once here and recorded by the preamble
  # (env= on META|branch-context, TICKET_ENV in the env file).
  env_branches_parse || true
  local ticket_env
  ticket_env=$(_branch_ticket_env "$ticket_id" "$labels_json")

  # ── Emit result block ─────────────────────────────────────────────────────
  cat <<EOF
BRANCH_CONTEXT_RESULT
  TICKET_BRANCH:        ${ticket_branch}
  BASE_BRANCH:          ${base_branch}
  INTEGRATION_BRANCH:   ${integration_branch:-}
  EPIC_ID:              ${parent_id:+${epic_ref:-${parent_identifier:-$parent_id}}}
  BRANCH_SOURCE:        ${branch_source}
  UAT_POLICY:           ${uat_policy}
  MERGE_POLICY:         ${merge_policy}
  TICKET_ENV:           ${ticket_env}
END_BRANCH_CONTEXT_RESULT
EOF

  return 0
}

# resolve_uat_policy <TICKET_ID>
# Standalone resolution of a ticket's UAT policy, for skills invoked outside a
# pipeline run and therefore without an agent environment file. Echoes
# 'per-ticket' or 'epic'.
#
# Manifest-only (3.5) — no live fetch of any kind, so this cannot fail; it
# always echoes a value and returns 0.
resolve_uat_policy() {
  local ticket_id="$1"

  # tracker-planner-and-fallback-cutover (3.5): the ticket's own manifest
  # `initiative` field is the ONLY source of its epic id — no live ticket
  # fetch fallback. A ticket with no manifest (or no initiative field) has
  # no resolvable parent here and reports the 'per-ticket' default, same as
  # a ticket whose epic has no directive.
  # #524: the `initiative` field is INIT-<n> for a planner child, which has
  # no epic/ of its own — resolve_ticket_epic maps it to the epic whose
  # children[] lists the ticket (and still accepts an initiative that is
  # itself an epic).
  local parent_id="" _rte_rc=0
  if declare -f resolve_ticket_epic >/dev/null 2>&1; then
    parent_id=$(resolve_ticket_epic "$ticket_id" 2>/dev/null) || _rte_rc=$?
    [ "$_rte_rc" -eq 0 ] || parent_id=""
  fi

  _epic_branch_directive "$parent_id" >/dev/null 2>&1 || true
  if manifest_refused "$_rte_rc"; then
    _epic_directive_refused
    parent_id="$_BR_CF_UNKNOWN"
  fi
  # Control facts (slice 6b-D): stricter of fleetd's verified value and
  # the manifest's until a person confirmed (branch_cf_uat_policy). Its
  # one-line notice goes nowhere here: callers read this in $(...), where
  # the told-once flag would not stick (review of 6b-D, N1).
  branch_cf_uat_policy "$ticket_id" "${_EBD_UAT_POLICY:-per-ticket}" "$parent_id" 2>/dev/null
}

# resolve_merge_policy <TICKET_ID>
# Standalone resolution of a ticket's epic Merge Policy, for skills invoked
# outside a pipeline run and therefore without an agent environment file.
# Echoes the declared policy (`manual` | `on-all-children-done`), or an empty
# string when the ticket has no parent epic or the parent has no directive.
#
# Mirrors resolve_uat_policy — manifest-only (3.5), same directive parser —
# so the standalone and pipeline answers cannot diverge. Cannot fail; always
# echoes a value (possibly empty — a ticket with no epic directive has no
# Merge Policy opinion) and returns 0.
resolve_merge_policy() {
  local ticket_id="$1"

  # Zero-fetch path — see resolve_uat_policy above.
  # #524: the `initiative` field is INIT-<n> for a planner child, which has
  # no epic/ of its own — resolve_ticket_epic maps it to the epic whose
  # children[] lists the ticket (and still accepts an initiative that is
  # itself an epic).
  local parent_id="" _rte_rc=0
  if declare -f resolve_ticket_epic >/dev/null 2>&1; then
    parent_id=$(resolve_ticket_epic "$ticket_id" 2>/dev/null) || _rte_rc=$?
    [ "$_rte_rc" -eq 0 ] || parent_id=""
  fi

  _epic_branch_directive "$parent_id" >/dev/null 2>&1 || true
  if manifest_refused "$_rte_rc"; then
    _epic_directive_refused
    parent_id="$_BR_CF_UNKNOWN"
  fi
  # Control facts (slice 6b-D; review of 6b-D, D-S1): with fleetd's
  # directive verified, the stricter of its value and the manifest's until
  # a person confirmed, then its value (_branch_cf_merge).
  if _branch_cf_directive "$ticket_id" "$parent_id"; then
    _branch_cf_merge "${_EBD_MERGE_POLICY:-}"
    return 0
  fi
  echo "${_EBD_MERGE_POLICY:-}"
}

# merge_blocked_reason [--skip-complexity] [--log-file <LOG>] [--pr <REPO:N>] <TICKET_ID>
# Echoes why this pipeline run must NOT merge a passing PR itself (a human
# has to), or an empty string when the run may merge directly. Always
# returns 0.
#
# The single implementation of the merge-authorization rule ticket-pr-review
# needs twice (GitHub #412): Step 6a evaluates it BEFORE firing the Review
# transition (a PR left for a human must not close the ticket to Done), and
# Step 6b evaluates it to decide whether to merge. One function keeps the two
# answers from drifting apart.
#
# AUTONOMY/MERGE_POLICY come from the agent env file (pipeline runs). A
# standalone invocation has neither — MERGE_POLICY is then resolved from the
# ticket's epic directive so a human-driven review still honours it; AUTONOMY
# is then empty, and the mode judged is the one the log records, if any.
#
# The pipeline log (auto-mode-no-complexity-hold, design D6) is --log-file,
# else $TAP_LOG. AUTONOMY in the env file is the mode the run asked for, not
# the effective one, so when the log records a mode, the mode judged here is
# the stricter of AUTONOMY and `autonomy_effective <log>` (lib/autonomy.sh;
# with an empty AUTONOMY, the log's): a log that says `manual` blocks the
# merge whatever the variable says, also when it says nothing. A log can
# tighten the mode and never loosen it: the complex-ticket exception still
# needs AUTONOMY itself to be `auto`.
#
# Complexity (GitHub #903): after AUTONOMY and MERGE_POLICY the ticket must
# resolve to `simple` (_merge_ticket_complexity) for an agent to merge its
# PR, in `auto` and `semi-auto` alike — with ONE exception: a `complex`
# ticket may be merged when merge_complex_allowed says so (mode exactly
# `auto` and every recorded outcome `Smooth`). Every other complex ticket, and one whose
# complexity cannot be read, is left for a human with the same reason text
# as before. auto-merge.sh passes --skip-complexity because it applies the
# same two checks itself in its step 2, silently, as fleetd's mirror does.
#
# Control facts (control-recorded-facts slice 5, D9; FLEET_CONTROL_FACTS_DIR
# set): mode, class and outcome are each the stricter of fleetd's record and
# the sources above (see "Control facts in the merge rule" below), and an
# otherwise empty answer becomes "pull request not in fleetd's verified set
# (PR_UNVERIFIED) requires human merge" unless the pull request is in
# CONTROL_PRS. --pr names it (pr-merge-gate.sh and pr-review-transition.sh
# pass the pair the agent merges); without it the log's latest checkout-pr
# number and its one recorded repository are used. A --pr pair that differs
# from the log's gets the same reason. That reason is
# $MERGE_PR_UNVERIFIED_REASON (merge_reason_pr_unverified). Unset: no change.
#
# Assumptions (agent-assumed-questions D7, option A): right after the mode
# test, merge_assumption_reason. An acceptance criterion an assumption
# changed (recorded in the outbox, or an open `[agent-assumed]` item of
# notes.md that changes one), or an outbox or notes.md that cannot be read,
# is `assumption-changed-ac: … requires human merge`, in every mode and
# for an epic child too.
#
# Epic children (auto-mode-epic-child-merge, design D2): right after the
# mode test, merge_epic_child_check decides whether the pull request(s) are
# a child's into its epic branch in `auto` mode. Then Merge Policy,
# complexity and outcome are not asked; see the branch below for control
# facts. The rule reads base and head from GitHub itself; --pr only names
# which pull request, never its base or head.
merge_blocked_reason() {
  local skip_complexity=0 log_file="${TAP_LOG:-}" pr_pair=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --skip-complexity)
      skip_complexity=1
      shift
      ;;
    --pr)
      pr_pair="${2:-}"
      shift
      [ $# -eq 0 ] || shift
      ;;
    --log-file)
      log_file="${2:-}"
      shift
      [ $# -eq 0 ] || shift
      ;;
    *) break ;;
    esac
  done
  local ticket_id="${1:-}"
  local env_autonomy="${AUTONOMY:-}"
  local autonomy
  # Read the facts once in this shell, so a facts file that cannot be read
  # is reported once per call, not once per command substitution below.
  _merge_cf_load "$ticket_id" "$log_file"
  autonomy=$(merge_autonomy_mode "$env_autonomy" "$log_file" "$ticket_id")
  local merge_policy="${MERGE_POLICY:-}"
  if [ -z "$env_autonomy" ] && [ -z "$merge_policy" ] && [ -n "$ticket_id" ]; then
    merge_policy=$(resolve_merge_policy "$ticket_id" 2>/dev/null) || merge_policy=""
  fi
  # Control facts (slice 6b-D, D9; review of 6b-D, D-S1): fleetd's
  # verified Merge Policy, read by _merge_cf_load above, once a person
  # confirmed it; before that the stricter of it and today's.
  merge_policy=$(_branch_cf_merge "$merge_policy")

  # agent-assumed-questions D7 (option A): asked before the epic-child
  # rule, so a changed criterion waits for a person in an epic too.
  local assumed_reason
  assumed_reason=$(merge_assumption_reason "$ticket_id" "$log_file")
  # environment-branches (owner decision Q2): an environment ticket's pull
  # request always waits for a person, in every mode; no epic rule or
  # Merge Policy loosens it.
  local env_reason
  env_reason=$(merge_env_ticket_reason "$ticket_id" "$log_file")
  if [ -n "$autonomy" ] && [ "$autonomy" != "auto" ] && [ "$autonomy" != "semi-auto" ]; then
    echo "pipeline autonomy=${autonomy} requires human merge"
  elif [ -n "$assumed_reason" ]; then
    echo "$assumed_reason"
  elif [ -n "$env_reason" ]; then
    echo "$env_reason"
  elif merge_epic_child_check "$ticket_id" "$log_file" "$pr_pair"; then
    # auto-mode-epic-child-merge (D2): a child's pull request into its epic
    # branch, in auto mode. Merge Policy, complexity and outcome are not
    # asked. With control facts on the merge is fleetd's (it alone sees an
    # open directive-change hold): the PR_UNVERIFIED reason when the pull
    # request is not in its verified set, else MERGE_EPIC_CHILD_DEFERRED_REASON.
    # Both are deferrals (merge_reason_deferred), never a person's stop.
    if [ "$_MERGE_CF" != off ]; then
      local _mbr_cf
      _mbr_cf=$(_merge_cf_pr_reason "$ticket_id" "$log_file" "$pr_pair")
      echo "${_mbr_cf:-$MERGE_EPIC_CHILD_DEFERRED_REASON}"
    else
      echo ""
    fi
  elif [ -n "$merge_policy" ]; then
    echo "epic Branch Directive Merge Policy: ${merge_policy} requires human merge"
  elif [ "$skip_complexity" = 1 ]; then
    echo ""
  else
    local reason=""
    case "$(_merge_ticket_complexity "$ticket_id")" in
    simple) reason="" ;;
    complex)
      if merge_complex_allowed "$env_autonomy" "$log_file" "$ticket_id"; then
        reason=""
      else
        reason="complex ticket (no merge policy) requires human merge"
      fi
      ;;
    *) reason="ticket complexity unknown requires human merge" ;;
    esac
    # FLEET_CONTROL_FACTS on (control-recorded-facts slice 5, D9): the pull
    # request must be one fleetd verified itself (CONTROL_PRS). Not in the
    # set, not known, or no facts to say: a person merges. Off: nothing.
    [ -n "$reason" ] || reason=$(_merge_cf_pr_reason "$ticket_id" "$log_file" "$pr_pair")
    echo "$reason"
  fi
  return 0
}

# merge_env_ticket_reason <TID> [LOG] — the merge rule's block for an
# environment ticket (environment-branches, owner decision Q2). Prints
#   environment ticket (env=<b>) requires human merge
# when any of these is set: TICKET_ENV (the env file), the ticket manifest's
# `env` or `env_carry`, the `env=` field of the log's last
# META|branch-context line. Prints
#   environment ticket (env=unreadable) requires human merge
# when a source that is there cannot be read: the manifest read exits 2
# (refused, malformed JSON, a link or not a regular file), or the log is
# there and refused by wz_view, is not a regular file or cannot be read.
# "Not there" is not "cannot be read": no manifest (exit 1), no log file, a
# log with no branch-context line, and a line with no `env` field all read
# as "no environment" (REPOS_ROOT unset or the id not a ticket id: there is
# no store; with one, an index naming no valid initiative, exit 3, blocks),
# so a ticket that never had one, whose files read
# cleanly, passes. fleetd's copy is orchestration.merge_env_reason; table
# rows env-ticket, env-empty, env-manifest and env-unreadable hold the two
# equal. Known limit: with one Linux user a worker can edit both sources.
merge_env_ticket_reason() {
  local tid="${1:-}" log="${2:-}" env="${TICKET_ENV:-}" v rc line field fields=()
  # A manifest store is asked when there is one: REPOS_ROOT resolves and the
  # id is a ticket id. Then only "no manifest" (exit 1) is not a block; an
  # index naming no valid initiative (exit 3) is a malformed file.
  local store=0
  if [ -z "$env" ] && [ -n "$tid" ] && [[ "$tid" =~ ^_?[A-Za-z0-9][-A-Za-z0-9]*$ ]] &&
    [ -n "${REPOS_ROOT:-}" ]; then
    store=1
    declare -f get_ticket_manifest_field >/dev/null 2>&1 || env=unreadable
  fi
  if [ -z "$env" ] && [ "$store" = 1 ]; then
    # The reader takes a link at the manifest or its index for "no manifest"
    # with one user; here it is a file that cannot be trusted, as in fleetd.
    local p
    for p in "$REPOS_ROOT/.ticket-auto/initiatives/_index/$tid.initiative" \
      "$(get_ticket_manifest_path "$tid" 2>/dev/null)"; do
      [ -n "$p" ] || continue
      if [ -L "$p" ] || { [ -e "$p" ] && [ ! -f "$p" ]; }; then env=unreadable; fi
    done
  fi
  if [ -z "$env" ] && [ "$store" = 1 ]; then
    for field in env env_carry; do
      rc=0
      v=$(get_ticket_manifest_field "$tid" "$field" 2>/dev/null) || rc=$?
      if [ "$rc" != 0 ] && [ "$rc" != 1 ]; then
        env=unreadable
        break
      fi
      [ "$rc" = 0 ] || v=""
      case "$v" in "" | null | '""' | '{}') continue ;; esac
      if [ "$field" = env ]; then env="$v"; else env=carry; fi
      break
    done
  fi
  if [ -z "$env" ] && [ -n "$log" ] && { [ -e "$log" ] || [ -L "$log" ]; }; then
    if [ -L "$log" ] || [ ! -f "$log" ] || ! wz_view "$log" || [ ! -r "$_WZ_PATH" ]; then
      env=unreadable
    else
      line=$(grep '|META|branch-context|info|' "$_WZ_PATH" 2>/dev/null | tail -n 1 | cut -d'|' -f5-)
      IFS=';' read -ra fields <<<"$line"
      for field in "${fields[@]}"; do
        case "$field" in env=*) env="${field#env=}" ;; esac
      done
    fi
  elif [ -z "$env" ] && [ -n "$log" ] && wz_on && ! wz_view "$log"; then
    # Two-user: a folder above the log hides whether it is there.
    env=unreadable
  fi
  if [ -n "$env" ]; then
    # Only the characters of a branch name are shown; a value with none of
    # them still blocks.
    v="${env//[!A-Za-z0-9._\/-]/}"
    echo "environment ticket (env=${v:-invalid}) requires human merge"
  fi
  return 0
}

# merge_assumption_reason <TID> [LOG] — the merge rule's block for an
# acceptance criterion an `[agent-assumed]` item changed
# (agent-assumed-questions D7, option A): the pull request waits for a
# person's merge. Asks `assumed-question.sh merge-check` (beside this file),
# which reads the outbox next to LOG (else the anchored log dir) and the
# ticket's notes.md (TICKET_DIR when it holds one, else the one
# `<TID>--<slug>` folder under the current folder or REPOS_ROOT). Prints
# nothing when no criterion changed; else one reason, which ends in
# `requires human merge`:
#   assumption-changed-ac: acceptance criteria <n,…> changed by an assumption (not approved by a person) requires human merge
#   assumption-changed-ac: the assumptions could not be read requires human merge
# The second also when the script is missing (an older synced lib) or its
# answer is not the one line it prints. Never fails. Known limit: with no
# log, no log dir and no ticket folder there is nothing to read, and the
# answer is empty.
MERGE_ASSUMED_PREFIX="assumption-changed-ac:"
merge_assumption_reason() {
  local tid="${1:-}" log="${2:-}" out rc=0 list args=()
  [ -n "$tid" ] || return 0
  if [ ! -f "$_BR_LIB_DIR/assumed-question.sh" ]; then
    echo "$MERGE_ASSUMED_PREFIX the assumptions could not be read requires human merge"
    return 0
  fi
  [ -z "$log" ] || args+=(--log-file "$log")
  [ -z "${TICKET_DIR:-}" ] || [ ! -f "${TICKET_DIR}/notes.md" ] || args+=(--ticket-dir "$TICKET_DIR")
  out=$(bash "$_BR_LIB_DIR/assumed-question.sh" merge-check "${args[@]}" "$tid" 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [[ "$out" != ASSUMED_AC_CHANGED=* ]] || [ "$(grep -c . <<<"$out")" -ne 1 ]; then
    echo "$MERGE_ASSUMED_PREFIX the assumptions could not be read requires human merge"
    return 0
  fi
  list="${out#ASSUMED_AC_CHANGED=}"
  [ -n "$list" ] || return 0
  [[ "$list" =~ ^[0-9?]+(,[0-9?]+)*$ ]] || list="?"
  echo "$MERGE_ASSUMED_PREFIX acceptance criteria ${list} changed by an assumption (not approved by a person) requires human merge"
  return 0
}

# ── Control facts in the merge rule (control-recorded-facts, slice 5, D9) ──
# With FLEET_CONTROL_FACTS=true fleetd sets FLEET_CONTROL_FACTS_DIR and keeps
# one facts file per active ticket (lib/control-facts.sh). Each input of the
# rule is then the stricter of fleetd's record and today's source: the mode
# (CONTROL_MODE), the class (CONTROL_CLASS complex wins), the outcome (every
# CONTROL_OUTCOMES label must be Smooth, so a label deleted from the log
# still counts), and the pull request must be in CONTROL_PRS. A facts file
# that cannot be read leaves mode, class and outcome as today and keeps
# every pull request out of the set (the merge waits for a person; never
# looser). FLEET_CONTROL_FACTS_DIR unset: nothing here reads a file. A lib
# synced before control-facts.sh existed reads as a facts file that cannot
# be read (no pull request verified), plus one stderr line.
# Not a security boundary: fleetd and its workers are one Linux user.
#
# MERGE_PR_UNVERIFIED_REASON is the one reason text for a pull request
# outside the verified set. merge_blocked_reason gives it only when every
# other rule allowed the merge, so a caller can tell "fleetd has not
# verified this pull request yet" (a deferral, never a person's stop) from
# a real block with merge_reason_pr_unverified.
MERGE_PR_UNVERIFIED_REASON="pull request not in fleetd's verified set (PR_UNVERIFIED) requires human merge"
_MERGE_CF="off"
_MERGE_CF_MODE=""
_MERGE_CF_CLASS=""
_MERGE_CF_BAD=""
_MERGE_CF_PRS=""
_MERGE_CF_REVIEWED=""
_MERGE_CF_TOLD=""

# _merge_cf_load <TID> [LOG] — sets _MERGE_CF (off | ok | unavailable) and
# the _MERGE_CF_* values. The ticket is TID, else the one the log names
# (<tid>-pipeline.log), as autonomy.sh reads it.
_merge_cf_load() {
  local tid="${1:-}" log="${2:-}" base lib
  _MERGE_CF="off" _MERGE_CF_MODE="" _MERGE_CF_CLASS="" _MERGE_CF_BAD="" _MERGE_CF_PRS="" _MERGE_CF_REVIEWED=""
  _branch_cf_clear
  [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ] || return 0
  # From here on a failure leaves "unavailable": no pull request verified.
  _MERGE_CF="unavailable"
  if [ -z "$tid" ]; then
    base="${log##*/}"
    case "$base" in
    *-pipeline.log) tid="${base%-pipeline.log}" ;;
    esac
  fi
  if ! declare -f control_facts_load >/dev/null 2>&1; then
    lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || lib=""
    if [ -z "$lib" ] || [ ! -f "$lib/control-facts.sh" ]; then
      if [ -z "$_MERGE_CF_TOLD" ]; then
        _MERGE_CF_TOLD=1
        echo "merge rule: FLEET_CONTROL_FACTS_DIR is set but lib/control-facts.sh is not next to branch-resolve.sh (an older synced lib?); no pull request counts as verified" >&2
      fi
      return 0
    fi
    # shellcheck source=control-facts.sh
    source "$lib/control-facts.sh" 2>/dev/null || return 0
  fi
  # shellcheck disable=SC2086 # the list of names, split on purpose
  local $CONTROL_FACTS_NAMES KV_READ_SEEN
  control_facts_load "$tid" || return 0
  _MERGE_CF="ok"
  _MERGE_CF_MODE="${CONTROL_MODE:-}"
  _MERGE_CF_CLASS="${CONTROL_CLASS:-}"
  _MERGE_CF_BAD="$(control_facts_outcome_bad)"
  _MERGE_CF_PRS="${CONTROL_PRS:-}"
  # merge-at-reviewed-commit (D7): what fleetd read at the review's end.
  _MERGE_CF_REVIEWED="${CONTROL_REVIEWED:-}"
  # Slice 6b-D: the epic's directive from the same read (_BR_CF_*).
  _branch_cf_take "$tid" || true
}

# _merge_cf_pr_listed <REPO> <NUMBER> — rc 0 when the pair is in the set
# _merge_cf_load read.
_merge_cf_pr_listed() {
  declare -f control_facts_pr_listed >/dev/null 2>&1 || return 1
  CONTROL_PRS="$_MERGE_CF_PRS" control_facts_pr_listed "${1:-}" "${2:-}"
}

# _merge_cf_pr_reason <TID> <LOG> [<owner/repo>:<number>] — prints the merge
# block for a pull request outside fleetd's verified set, or nothing. The
# pair is the one given, else the log's last PR-REVIEW|checkout-pr number
# with the repository ticket_pipeline_pr_repo names for it. A given pair
# that differs from the log's (the number, or the repository when the log
# names one) is never verified (S6: Step 6a and Step 6b judge one PR).
_merge_cf_pr_reason() {
  local tid="${1:-}" log="${2:-}" pair="${3:-}" repo="" number="" ref="" lib
  _merge_cf_load "$tid" "$log"
  [ "$_MERGE_CF" != "off" ] || return 0
  if _merge_log_readable "$log"; then
    number=$(grep '^[^|]*|PR-REVIEW|checkout-pr|done|' "$_WZ_PATH" 2>/dev/null | tail -1 |
      awk -F'|' '{print $5}' | sed -E 's/^[[:space:]]*#?//; s/[[:space:]]+$//') || number=""
    if [[ "$number" =~ ^[0-9]+$ ]]; then
      if ! declare -f ticket_pipeline_pr_repo >/dev/null 2>&1; then
        lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || lib=""
        # shellcheck source=manifest-read.sh
        [ -z "$lib" ] || source "$lib/manifest-read.sh" 2>/dev/null || true
      fi
      if declare -f ticket_pipeline_pr_repo >/dev/null 2>&1; then
        ref=$(ticket_pipeline_pr_repo "$log" "$number" 2>/dev/null) || ref=""
        [ "${ref%%$'\t'*}" = one ] && repo="${ref#*$'\t'}"
      fi
    else
      number=""
    fi
  fi
  if [ -n "$pair" ]; then
    if [ -n "$number" ] && { [ "$number" != "${pair##*:}" ] ||
      { [ -n "$repo" ] && [ "$repo" != "${pair%:*}" ]; }; }; then
      echo "$MERGE_PR_UNVERIFIED_REASON"
      return 0
    fi
    repo="${pair%:*}"
    number="${pair##*:}"
  fi
  if [ "$_MERGE_CF" = ok ] && _merge_cf_pr_listed "$repo" "$number"; then
    return 0
  fi
  echo "$MERGE_PR_UNVERIFIED_REASON"
}

# merge_reason_pr_unverified <REASON> — rc 0 when REASON is only the
# PR_UNVERIFIED reason (every other rule allowed the merge).
merge_reason_pr_unverified() {
  [ -n "${1:-}" ] && [ "$1" = "$MERGE_PR_UNVERIFIED_REASON" ]
}

# merge_reason_deferred <REASON> — rc 0 when REASON is a deferral to
# fleetd's own merge, never a person's stop: the PR_UNVERIFIED reason, or
# the epic-child reason with control facts on (auto-mode-epic-child-merge).
merge_reason_deferred() {
  merge_reason_pr_unverified "${1:-}" ||
    { [ -n "${1:-}" ] && [ "$1" = "$MERGE_EPIC_CHILD_DEFERRED_REASON" ]; }
}

# ── The epic-child rule (auto-mode-epic-child-merge, design D1) ─────────────
# In `auto` mode a child's pull request into its epic branch is merged by the
# pipeline after review and CI, whatever the epic's Merge Policy and the
# ticket's class or outcome. The epic's own pull request into the base
# branch is never merged by the pipeline (INTEGRATION_PR_GUARD). Every input
# that cannot be read means the rule is off and the old rule decides.
#
# merge_epic_child_allowed <mode> <log> <tid> <owner/repo:n>...
#   rc 0 only when all hold:
#   1. <mode> is exactly `auto`, the log is readable, autonomy_effective
#      <log> is `auto`, and fleetd's CONTROL_MODE is empty or `auto`;
#   2. the epic branch E is the epic manifest's `branch`
#      (resolve_ticket_epic, _epic_branch_directive), never the log's; the
#      log's branch-context `integration=`, when set, equals E;
#   3. E matches ^epic/[A-Za-z0-9][A-Za-z0-9._/-]*$ (no `..`, `//`, trailing
#      `/` or `.lock`), is not main, master, develop or the tickets root
#      CLAUDE.md BASE_BRANCH, and is no repository's default branch (one
#      `gh repo view` per repository, cached in this shell);
#   4. control facts on: the facts file is usable, fleetd's directive state
#      is `verified` and its integration branch is E;
#   5. every pull request's base, read from GitHub here (`gh pr view`, one
#      call per pull request, 20 s, cached in this shell), is E; its head is
#      not E and equals the log's branch-context `ticket=`.
#   Pairs are `<owner/repo>:<n>`; `:<n>` (no repository recorded, a
#   one-repository ticket) reads in gh's current repository, as auto-merge.sh
#   does. A base or head is never taken from a caller.
#   Sets MERGE_EPIC_CHILD_BASE (E, or empty), MERGE_EPIC_CHILD_CLASS
#   (simple|complex|unknown) and MERGE_EPIC_CHILD_OUTCOME (the worst label:
#   Hard|Rough|Smooth|unknown). Echoes nothing. When the rule is off only
#   because a read failed, appends one line to the log:
#     META|merge-rule|warn|epic-child-unavailable: <reason>
#   <reason>: base-unreadable, default-branch-unreadable,
#   epic-manifest-unreadable (only when the log names an integration branch),
#   control-directive-not-verified. The answer is memoised in this shell for
#   the same arguments, so a caller that asks first (and a $(...) of
#   merge_blocked_reason after it, which inherits the memo) reads GitHub once
#   and writes the warning once.
#
# merge_epic_child_check <tid> <log> [<owner/repo:n>] — the pull requests of
#   the ticket, then merge_epic_child_allowed with $AUTONOMY as the mode.
#   A multi-repo ticket (ticket_pipeline_pr_refs): all of its pull requests,
#   and a given pair must be one of them. Otherwise the given pair, which
#   must agree with the log's last checkout-pr number (and repository, when
#   the log names one); with none given, that log pair. No pull request:
#   rc 1.
#
# Not a security boundary: a worker that edits the epic manifest can point
# the rule at another epic/ branch (one Linux user). With control facts on,
# the bash paths defer the merge to fleetd (merge_blocked_reason), which
# also knows about an open directive-change hold that the facts file does
# not carry.
MERGE_EPIC_CHILD_DEFERRED_REASON="epic child into its epic branch: fleetd merges it after its own checks (EPIC_CHILD_DEFERRED)"
MERGE_EPIC_CHILD_BASE=""
MERGE_EPIC_CHILD_CLASS=""
MERGE_EPIC_CHILD_OUTCOME=""
_MEC_MEMO_KEY=""
_MEC_MEMO_RC=1
_MEC_READS=""
_MEC_DEFAULTS=""
_MEC_BASE=""
_MEC_HEAD=""
_MEC_HEAD_OID=""
_MEC_DEFAULT=""
MERGE_CHECKS=""
MERGE_CHECKS_JSON=""
_MEC_PRS=""

merge_epic_child_check() {
  local tid="${1:-}" log="${2:-}" given="${3:-}" refs="" ln n r number="" ref repo=""
  local -a pairs=()
  _merge_log_readable "$log" || return 1
  if ! declare -f ticket_pipeline_pr_refs >/dev/null 2>&1; then
    # shellcheck source=manifest-read.sh
    source "$_BR_LIB_DIR/manifest-read.sh" 2>/dev/null || true
  fi
  declare -f ticket_pipeline_pr_refs >/dev/null 2>&1 || return 1
  refs=$(ticket_pipeline_pr_refs "$log") || return 1
  if [ -n "$refs" ]; then
    while IFS=$'\t' read -r ln n r; do
      [ -z "$n" ] || pairs+=("$r:$n")
    done <<<"$refs"
    if [ -n "$given" ]; then
      local p found=""
      for p in "${pairs[@]}"; do
        [ "$p" != "$given" ] || found=1
      done
      [ -n "$found" ] || return 1
    fi
  else
    _merge_log_readable "$log" || return 1
    number=$(grep '^[^|]*|PR-REVIEW|checkout-pr|done|' "$_WZ_PATH" 2>/dev/null | tail -1 |
      awk -F'|' '{print $5}' | sed -E 's/^[[:space:]]*#?//; s/[[:space:]]+$//') || number=""
    [[ "$number" =~ ^[0-9]+$ ]] || number=""
    if [ -n "$number" ]; then
      ref=$(ticket_pipeline_pr_repo "$log" "$number" 2>/dev/null) || ref=""
      case "${ref%%$'\t'*}" in
      one) repo="${ref#*$'\t'}" ;;
      none) repo="" ;;
      *) return 1 ;;
      esac
    fi
    if [ -n "$given" ]; then
      if [ -n "$number" ]; then
        [ "${given##*:}" = "$number" ] || return 1
        [ -z "$repo" ] || [ "${given%:*}" = "$repo" ] || return 1
      fi
      pairs=("$given")
    else
      [ -n "$number" ] || return 1
      pairs=("$repo:$number")
    fi
  fi
  [ "${#pairs[@]}" -gt 0 ] || return 1
  merge_epic_child_allowed "${AUTONOMY:-}" "$log" "$tid" "${pairs[@]}"
}

merge_epic_child_allowed() {
  local mode="${1:-}" log="${2:-}" tid="${3:-}"
  [ $# -lt 3 ] || shift 3
  local key="$mode|$log|$tid|$*|${FLEET_CONTROL_FACTS_DIR:-}"
  if [ -n "$_MEC_MEMO_KEY" ] && [ "$_MEC_MEMO_KEY" = "$key" ]; then
    return "$_MEC_MEMO_RC"
  fi
  local rc=0
  _merge_epic_child_eval "$mode" "$log" "$tid" "$@" || rc=$?
  _MEC_MEMO_KEY="$key"
  _MEC_MEMO_RC="$rc"
  return "$rc"
}

# _mec_warn <log> <reason> — the one warning line (fixed reason words).
_mec_warn() {
  [ -n "${1:-}" ] || return 0
  declare -f wz_append >/dev/null 2>&1 || return 0
  wz_append "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|merge-rule|warn|epic-child-unavailable: $2" 2>/dev/null || true
}

# _mec_gh <args...> — gh with no prompt and no pager, 20 s where timeout is.
_mec_gh() {
  if command -v timeout >/dev/null 2>&1; then
    GH_PROMPT_DISABLED=1 GH_PAGER=cat timeout 20 gh "$@" 2>/dev/null
  else
    GH_PROMPT_DISABLED=1 GH_PAGER=cat gh "$@" 2>/dev/null
  fi
}

# _mec_pr_read <repo> <n> — sets _MEC_BASE, _MEC_HEAD and _MEC_HEAD_OID from
# GitHub (or this shell's cache). rc 1, all empty, when the read fails, a
# value is not one plain word, the head commit is not a full hex id, or
# isCrossRepository is anything but false (missing included). rc 2 when
# GitHub says the head is in another repository (a fork): a fork's branch
# can carry the ticket branch's name, so it is never this ticket's.
_mec_pr_read() {
  local key="$1:$2" k b h o x out
  local -a args=(pr view "$2" --json baseRefName,headRefName,headRefOid,isCrossRepository)
  _MEC_BASE="" _MEC_HEAD="" _MEC_HEAD_OID=""
  while IFS=$'\t' read -r k b h o; do
    if [ -n "$k" ] && [ "$k" = "$key" ]; then
      _MEC_BASE="$b" _MEC_HEAD="$h" _MEC_HEAD_OID="$o"
      return 0
    fi
  done <<<"$_MEC_READS"
  [ -z "$1" ] || args+=(--repo "$1")
  out=$(_mec_gh "${args[@]}") || return 1
  b=$(jq -r '.baseRefName // empty' <<<"$out" 2>/dev/null) || b=""
  h=$(jq -r '.headRefName // empty' <<<"$out" 2>/dev/null) || h=""
  o=$(jq -r '.headRefOid // empty' <<<"$out" 2>/dev/null) || o=""
  x=$(jq -r 'if .isCrossRepository == false then "same" elif .isCrossRepository == true then "fork" else "unknown" end' \
    <<<"$out" 2>/dev/null) || x=unknown
  [ "$x" != fork ] || return 2
  [ "$x" = same ] || return 1
  [[ "$b" =~ ^[^[:space:]]+$ ]] && [[ "$h" =~ ^[^[:space:]]+$ ]] || return 1
  [[ "$o" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
  _MEC_BASE="$b" _MEC_HEAD="$h" _MEC_HEAD_OID="$o"
  _MEC_READS+="$key"$'\t'"$b"$'\t'"$h"$'\t'"$o"$'\n'
}

# merge_epic_child_oid <n> — prints the head commit the epic-child rule
# checked for pull request <n> (from this shell's cache, never a new read).
# rc 1 when the rule did not judge exactly one pull request numbered <n>.
# A caller that merges under the rule passes this commit to GitHub, so a
# head pushed after the check is not merged.
merge_epic_child_oid() {
  local n="${1:-}" line pair="" count=0
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  while IFS= read -r line; do
    [ "${line##*:}" = "$n" ] || continue
    pair="$line"
    count=$((count + 1))
  done <<<"$_MEC_PRS"
  [ "$count" = 1 ] || return 1
  _mec_pr_read "${pair%:*}" "$n" || return 1
  [ -n "$_MEC_HEAD_OID" ] || return 1
  printf '%s\n' "$_MEC_HEAD_OID"
}

# merge_checks_read <repo|""> <n> — the CI rule of pr-merge-gate.sh step 2,
# shared with auto-merge.sh's epic-child path. Sets MERGE_CHECKS to
#   none        gh exits non-zero with "no checks reported" (merge allowed)
#   pass        every check's bucket is pass or skipping (merge allowed)
#   blocking    a check is failing, pending, or has an unknown bucket
#   unreadable  gh failed otherwise, or its output is not a JSON array
# and MERGE_CHECKS_JSON to gh's output (stderr included). Returns 0.
merge_checks_read() {
  local rc=0 out n
  local -a args=(pr checks "$2")
  [ -z "$1" ] || args+=(--repo "$1")
  args+=(--json name,state,bucket)
  out=$(gh "${args[@]}" 2>&1) || rc=$?
  MERGE_CHECKS_JSON="$out"
  # Anchored: gh's own message, not a check of that name inside the JSON.
  if [ "$rc" -ne 0 ] && grep -qi "^no checks reported" <<<"$out"; then
    MERGE_CHECKS=none
    return 0
  fi
  if [ "$rc" -ne 0 ] || ! jq -es '.[] | type == "array"' >/dev/null 2>&1 <<<"$out"; then
    MERGE_CHECKS=unreadable
    return 0
  fi
  # Anything but pass/skipping blocks — including an unknown or missing bucket.
  n=$(jq -r '[.[] | select(((.bucket // "") | IN("pass", "skipping")) | not)] | length' \
    <<<"$out" 2>/dev/null) || n=unknown
  if [ "$n" = 0 ]; then
    MERGE_CHECKS=pass
  else
    MERGE_CHECKS=blocking
  fi
  return 0
}

# ── The reviewed commit (merge-at-reviewed-commit, design D3 and D4) ────────
# Every pipeline merge is of the commit the passing review recorded:
# `META|pr-reviewed|info|<owner/repo>#<n> <commit> <base>`, which bash writes
# (pr-set.sh diff --record) when it prints the diff the review agent reads.
#
# reviewed_commit <log> <owner/repo|""> <n> — prints `<commit> <base>` of
#   the record that counts, or nothing (rc 1). The review run starts at the
#   latest `PR-REVIEW|find-pr|start` line and ends at the first
#   `PR-REVIEW|pr-review|done|` or `fail|` terminal after it; only a record
#   inside that run counts (so Step 6b, before the terminal, and a caller
#   after it read the same record, and a record from an earlier review
#   cycle never counts). The repository is compared without case (an empty
#   one, a log that names no repository for the pull request, matches any);
#   the number is digits only and compared as written; the commit is 40
#   lowercase hex; the base is one plain branch word; the line has exactly
#   five `|` fields. The last record for the pair wins. The twin is
#   fleetd's orchestration.reviewed_commit; test_reviewed_commit_parity.py
#   runs both on lib/tests/fixtures/reviewed-commit/.
#
# merge_reviewed_check <log> <owner/repo|""> <n> <live head> <live base> [<tid>] —
#   echoes one code (<tid>: the ticket whose facts are read, else the one
#   the log's name says):
#     ok                          a record counts and equals the live pair
#     REVIEWED_HEAD_MOVED         a record counts and the live head differs
#     REVIEWED_BASE_MOVED         the same head, another live base
#     REVIEWED_COMMIT_UNRECORDED  no record counts
#     REVIEWED_HEAD_UNREADABLE    the live head is not 40 hex
#     warn-merge                  the transition (design D1 option A): no
#                                 record counts, the log has no
#                                 META|pr-reviewed line at all (not even
#                                 the `begin` marker Step 3 writes) and its
#                                 latest review run was provably made by a
#                                 pipeline before 0.226.0
#                                 (_merge_reviewed_old_run). The caller
#                                 merges at the live head and writes
#                                 META|merge-rule|warn|reviewed-commit-unrecorded:
#                                 merged at the live head (merge_reviewed_warn)
#   With control facts (FLEET_CONTROL_FACTS_DIR set; design D7) the
#   stricter of both: fleetd's CONTROL_REVIEWED entry for the pull request
#   must also equal the live pair. No entry, a `stale` one, or facts that
#   cannot be read: REVIEWED_HEAD_MOVED (never warn-merge). Returns 0.
#   The twin is fleetd's orchestration.reviewed_check.
#
# _MERGE_REVIEWED_UNRECORDED: `warn-merge` for this one release (D1 option
# A, decided 2026-12-24); the follow-up release sets it to `rereview`, and
# then no record is REVIEWED_COMMIT_UNRECORDED for every log. Its fleetd
# twin is orchestration.REVIEWED_UNRECORDED_ACTION.
_MERGE_REVIEWED_UNRECORDED=warn-merge
MERGE_REVIEWED_WARN_LINE="reviewed-commit-unrecorded: merged at the live head"

reviewed_commit() {
  local log="${1:-}" repo="${2:-}" n="${3:-}"
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  _merge_log_readable "$log" || return 1
  awk -F'|' -v want="${repo,,}" -v n="$n" '
    $2 == "PR-REVIEW" && $3 == "find-pr" && $4 == "start" { run = 1; ended = 0; rec = ""; next }
    $2 == "PR-REVIEW" && $3 == "pr-review" && ($4 == "done" || $4 == "fail") { if (run) ended = 1; next }
    run && !ended && NF == 5 && $2 == "META" && $3 == "pr-reviewed" && $4 == "info" {
      if (split($5, f, " ") != 3 || $5 != f[1] " " f[2] " " f[3]) next
      k = index(f[1], "#")
      if (k == 0) next
      r = substr(f[1], 1, k - 1); num = substr(f[1], k + 1)
      if (r !~ /^[A-Za-z0-9][A-Za-z0-9._-]*\/[A-Za-z0-9][A-Za-z0-9._-]*$/) next
      if (num !~ /^[0-9]+$/ || num != n) next
      if (want != "" && tolower(r) != want) next
      if (length(f[2]) != 40 || f[2] !~ /^[0-9a-f]+$/) next
      if (f[3] !~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/) next
      rec = f[2] " " f[3]
    }
    END { if (rec == "") exit 1; print rec }' "$_WZ_PATH" 2>/dev/null
}

# _merge_reviewed_none <log> — rc 0 when the log can be read and has no
# META|pr-reviewed line at all (an old log, D1).
_merge_reviewed_none() {
  _merge_log_readable "${1:-}" || return 1
  ! awk -F'|' '$2 == "META" && $3 == "pr-reviewed" { found = 1; exit } END { exit !found }' "$_WZ_PATH" 2>/dev/null
}

# _merge_reviewed_old_run <log> — rc 0 when the latest review run of the
# log was provably made by a pipeline before 0.226.0, the first that records
# the reviewed commit (D1 option A applies to such runs only). The run's
# version is the last `META|version|info|` line (its `"ticket_auto":"X.Y.Z"`)
# or `META|version-change|warn|<a> -> X.Y.Z` line at or before the run's end
# (the first PR-REVIEW|pr-review|done| or fail| after the latest
# PR-REVIEW|find-pr|start; the log's end while the run is open). No run, no
# version line, or a last line whose version cannot be read: rc 1 (counts as
# new, fail closed). The twin is fleetd's orchestration.reviewed_records.
_MERGE_REVIEWED_FIRST_VERSION="0 226 0"
_merge_reviewed_old_run() {
  _merge_log_readable "${1:-}" || return 1
  awk -F'|' -v first="$_MERGE_REVIEWED_FIRST_VERSION" '
    function vers(s, t) {
      if (s == "") return ""
      if (s !~ /^[0-9]+[.][0-9]+[.][0-9]+$/) return ""
      return s
    }
    $2 == "META" && $3 == "version" && $4 == "info" {
      t = $0; sub(/^[^|]*[|][^|]*[|][^|]*[|][^|]*[|]/, "", t)
      cur = ""
      if (match(t, /"ticket_auto":"[0-9]+[.][0-9]+[.][0-9]+"/))
        cur = substr(t, RSTART + 15, RLENGTH - 16)
      next
    }
    $2 == "META" && $3 == "version-change" && $4 == "warn" {
      cur = ""
      if (NF == 5 && match($5, / -> [0-9]+[.][0-9]+[.][0-9]+$/) && $5 ~ /^[^ ]+ -> [^ ]+$/)
        cur = substr($5, RSTART + 4)
      next
    }
    $2 == "PR-REVIEW" && $3 == "find-pr" && $4 == "start" { run = 1; ended = 0; next }
    $2 == "PR-REVIEW" && $3 == "pr-review" && ($4 == "done" || $4 == "fail") {
      if (run && !ended) { ended = 1; runver = cur }
      next
    }
    END {
      if (!run) exit 1
      v = ended ? runver : cur
      if (vers(v) == "") exit 1
      split(v, a, "."); split(first, b, " ")
      for (i = 1; i <= 3; i++) {
        if (a[i] + 0 < b[i] + 0) exit 0
        if (a[i] + 0 > b[i] + 0) exit 1
      }
      exit 1
    }' "$_WZ_PATH" 2>/dev/null
}

# _merge_cf_reviewed <owner/repo|""> <n> — prints `<commit> <base>` of
# fleetd's CONTROL_REVIEWED entry for the pull request (after
# _merge_cf_load), `stale`, or nothing. Entries are comma-separated
# `<owner/repo>#<n>:<commit>:<base>` or `<owner/repo>#<n>:stale`.
_merge_cf_reviewed() {
  local repo="${1,,}" n="${2:-}" e r rest found=""
  [ "$_MERGE_CF" = ok ] || return 0
  while IFS= read -r e; do
    [ -n "$e" ] || continue
    r="${e%%#*}"
    rest="${e#*#}"
    [ "${rest%%:*}" = "$n" ] || continue
    [ -z "$repo" ] || [ "${r,,}" = "$repo" ] || continue
    rest="${rest#*:}"
    case "$rest" in
    stale) found=stale ;;
    *:*) found="${rest%%:*} ${rest#*:}" ;;
    esac
  done < <(tr ',' '\n' <<<"${_MERGE_CF_REVIEWED:-}")
  printf '%s' "$found"
}

merge_reviewed_check() {
  local log="${1:-}" repo="${2:-}" n="${3:-}" head="${4:-}" base="${5:-}" tid="${6:-}" rec cf
  if ! [[ "$head" =~ ^[0-9a-f]{40}$ ]]; then
    echo REVIEWED_HEAD_UNREADABLE
    return 0
  fi
  if ! rec=$(reviewed_commit "$log" "$repo" "$n"); then
    if [ "$_MERGE_REVIEWED_UNRECORDED" = warn-merge ] && [ -z "${FLEET_CONTROL_FACTS_DIR:-}" ] &&
      _merge_reviewed_none "$log" && _merge_reviewed_old_run "$log"; then
      echo warn-merge
    else
      echo REVIEWED_COMMIT_UNRECORDED
    fi
    return 0
  fi
  if [ "${rec%% *}" != "$head" ]; then
    echo REVIEWED_HEAD_MOVED
    return 0
  fi
  if [ "${rec#* }" != "$base" ]; then
    echo REVIEWED_BASE_MOVED
    return 0
  fi
  # Control facts (D7): fleetd's own read at the PR-REVIEW boundary must
  # say the same commit. Missing, stale or unreadable: back to review.
  if [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ]; then
    _merge_cf_load "$tid" "$log"
    cf=$(_merge_cf_reviewed "$repo" "$n")
    if [ "$cf" != "$head $base" ]; then
      echo REVIEWED_HEAD_MOVED
      return 0
    fi
  fi
  echo ok
}

# merge_reviewed_rereview <code> — rc 0 when the code sends the ticket back
# to a new PR review (design D6), never to a person.
merge_reviewed_rereview() {
  case "${1:-}" in
  REVIEWED_HEAD_MOVED | REVIEWED_BASE_MOVED | REVIEWED_COMMIT_UNRECORDED) return 0 ;;
  esac
  return 1
}

# merge_reviewed_warn <log> — the transition's warn line (D1 option A).
merge_reviewed_warn() {
  [ -n "${1:-}" ] || return 0
  declare -f wz_append >/dev/null 2>&1 || return 0
  wz_append "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|merge-rule|warn|$MERGE_REVIEWED_WARN_LINE" 2>/dev/null || true
}

# _mec_default_read <repo> — sets _MEC_DEFAULT (cached in this shell).
_mec_default_read() {
  local k d out
  local -a args=(repo view)
  _MEC_DEFAULT=""
  while IFS=$'\t' read -r k d; do
    if [ -n "$d" ] && [ "$k" = "r:$1" ]; then
      _MEC_DEFAULT="$d"
      return 0
    fi
  done <<<"$_MEC_DEFAULTS"
  [ -z "$1" ] || args+=("$1")
  args+=(--json defaultBranchRef)
  out=$(_mec_gh "${args[@]}") || return 1
  d=$(jq -r '.defaultBranchRef.name // empty' <<<"$out" 2>/dev/null) || d=""
  [[ "$d" =~ ^[^[:space:]]+$ ]] || return 1
  _MEC_DEFAULT="$d"
  _MEC_DEFAULTS+="r:$1"$'\t'"$d"$'\n'
}

# _mec_worst_outcome <log view> — Hard, Rough, Smooth (every label Smooth)
# or unknown (no label, or one that is none of the three).
_mec_worst_outcome() {
  local log_view="$1"
  awk -F'|' '
    NF >= 5 && $2 == "META" && $3 == "outcome-label" && $4 == "info" {
      s = $5
      for (i = 6; i <= NF; i++) s = s "|" $i
      if (s == "Hard") h = 1
      else if (s == "Rough") r = 1
      else if (s == "Smooth") m = 1
      else o = 1
    }
    END {
      if (h) print "Hard"
      else if (r) print "Rough"
      else if (o || !m) print "unknown"
      else print "Smooth"
    }' "$log_view" 2>/dev/null || echo unknown
}

_merge_epic_child_eval() {
  local mode="$1" log="$2" tid="$3"
  shift 3
  MERGE_EPIC_CHILD_BASE="" MERGE_EPIC_CHILD_CLASS="" MERGE_EPIC_CHILD_OUTCOME="" _MEC_PRS=""
  [ $# -gt 0 ] || return 1

  # 1. Mode: requested, effective, and fleetd's.
  [ "$mode" = auto ] || return 1
  _merge_log_readable "$log" || return 1
  local log_view="$_WZ_PATH" branch_ctx integ ticket_branch
  branch_ctx=$(grep '^[^|]*|META|branch-context|info|' "$log_view" 2>/dev/null | tail -1 |
    awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}') || branch_ctx=""
  integ=$(tr ';' '\n' <<<"$branch_ctx" | sed -n 's/^integration=//p' | head -1) || integ=""
  ticket_branch=$(tr ';' '\n' <<<"$branch_ctx" | sed -n 's/^ticket=//p' | head -1) || ticket_branch=""
  declare -f autonomy_effective >/dev/null 2>&1 || return 1
  [ "$(autonomy_effective "$log")" = auto ] || return 1
  _merge_cf_load "$tid" "$log"
  [ -z "$_MERGE_CF_MODE" ] || [ "$_MERGE_CF_MODE" = auto ] || return 1

  # 2. The epic branch, from the epic manifest.
  local epic="" erc=0
  if declare -f resolve_ticket_epic >/dev/null 2>&1; then
    epic=$(resolve_ticket_epic "$tid" 2>/dev/null) || erc=$?
  else
    erc=3
  fi
  if [ "$erc" -ne 0 ] || [ -z "$epic" ]; then
    # 1: no epic lists the ticket (not an epic child). Anything else is a
    # manifest that could not be read.
    if [ "$erc" -ne 1 ] && [ -n "$integ" ]; then
      _mec_warn "$log" epic-manifest-unreadable
    fi
    return 1
  fi
  local drc=0
  _epic_branch_directive "$epic" >/dev/null 2>&1 || drc=$?
  local e="$_EBD_BRANCH"
  if [ "$drc" -ne 0 ] || [ "$_EBD_SOURCE" != manifest ] || [ -z "$e" ]; then
    if [ -n "$integ" ]; then
      _mec_warn "$log" epic-manifest-unreadable
    fi
    return 1
  fi
  [ -z "$integ" ] || [ "$integ" = "$e" ] || return 1

  # 3. An epic branch, never a protected one.
  [[ "$e" =~ ^epic/[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || return 1
  case "$e" in *..* | *//* | */ | *.lock) return 1 ;; esac
  case "$e" in main | master | develop) return 1 ;; esac
  # The project's base branch: the tickets root CLAUDE.md, never $BASE_BRANCH
  # (for a child the env file's BASE_BRANCH is E itself).
  local cfg_base=""
  if [ -n "${REPOS_ROOT:-}" ] && [ -f "$REPOS_ROOT/CLAUDE.md" ]; then
    if ! declare -f claude_md_field >/dev/null 2>&1; then
      # shellcheck source=claude-md-field.sh
      source "$_BR_LIB_DIR/claude-md-field.sh" 2>/dev/null || true
    fi
    if declare -f claude_md_field >/dev/null 2>&1; then
      cfg_base=$(claude_md_field "$REPOS_ROOT/CLAUDE.md" BASE_BRANCH 2>/dev/null) || cfg_base=""
    fi
  fi
  [ -z "$cfg_base" ] || [ "$cfg_base" != "$e" ] || return 1

  # 4. Control facts: fleetd's verified directive, for this branch.
  if [ "$_MERGE_CF" != off ]; then
    if [ "$_MERGE_CF" != ok ] || [ "$_BR_CF_STATE" != verified ] ||
      [ "$_BR_CF_INTEGRATION" != "$e" ]; then
      _mec_warn "$log" control-directive-not-verified
      return 1
    fi
  fi

  # 5. Every pull request: base E, head the ticket branch (so never E).
  [ -n "$ticket_branch" ] && [ "$ticket_branch" != "$e" ] || return 1
  local pair num repo repos="" _mec_rc
  for pair in "$@"; do
    num="${pair##*:}"
    repo="${pair%:*}"
    [ "$pair" != "$num" ] || return 1
    [[ "$num" =~ ^[0-9]+$ ]] || return 1
    [ -z "$repo" ] || [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
    _mec_rc=0
    _mec_pr_read "$repo" "$num" || _mec_rc=$?
    # 2: a fork's pull request, read fine: the rule does not hold, no warning.
    [ "$_mec_rc" != 2 ] || return 1
    if [ "$_mec_rc" != 0 ]; then
      _mec_warn "$log" base-unreadable
      return 1
    fi
    [ "$_MEC_BASE" = "$e" ] || return 1
    [ "$_MEC_HEAD" != "$e" ] || return 1
    [ "$_MEC_HEAD" = "$ticket_branch" ] || return 1
    case $'\n'"$repos" in *$'\n'"$repo"$'\n'*) ;; *) repos+="$repo"$'\n' ;; esac
  done
  # One read per repository; an empty name is gh's current repository.
  while IFS= read -r repo; do
    if ! _mec_default_read "$repo"; then
      _mec_warn "$log" default-branch-unreadable
      return 1
    fi
    [ "$_MEC_DEFAULT" != "$e" ] || return 1
  done < <(printf '%s' "$repos" | sort -u)

  MERGE_EPIC_CHILD_BASE="$e"
  _MEC_PRS=$(printf '%s\n' "$@")
  MERGE_EPIC_CHILD_CLASS=$(_merge_ticket_complexity "$tid")
  MERGE_EPIC_CHILD_CLASS="${MERGE_EPIC_CHILD_CLASS:-unknown}"
  MERGE_EPIC_CHILD_OUTCOME=$(_mec_worst_outcome "$log_view")
  return 0
}

# _merge_log_readable <LOG> — rc 0 when LOG names a readable regular file,
# and then _WZ_PATH is the name to read it by.
_merge_log_readable() {
  [ -n "${1:-}" ] && wz_view "$1" && [ -f "$1" ] && [ -r "$1" ]
}

# merge_autonomy_mode <AUTONOMY> <LOG> [TID]
# Prints the mode the merge rules judge. When the log records a mode, a set
# AUTONOMY is replaced by the log's effective mode only when that mode is
# stricter, and an empty AUTONOMY (a standalone review asked for no mode)
# by the log's effective mode: a ticket whose log says `manual` is not
# merged by a review that was started with no mode.
# With no readable log, no recorded mode or no autonomy.sh, AUTONOMY is
# printed as given (an empty one stays empty), unless fleetd's facts record
# a mode (below).
# With control facts (slice 5) fleetd's CONTROL_MODE for TID (else the
# ticket the log names) replaces the result when it is stricter, also when
# AUTONOMY is empty.
merge_autonomy_mode() {
  local mode="${1:-}" log="${2:-}" eff
  if _merge_log_readable "$log" &&
    declare -f autonomy_effective >/dev/null 2>&1 &&
    autonomy_recorded "$log"; then
    eff=$(autonomy_effective "$log")
    if [ -z "$mode" ] || autonomy_stricter "$eff" "$mode"; then
      mode="$eff"
    fi
  fi
  # A log this side refuses (two-user deployment) may say anything: the
  # strictest mode.
  if [ -n "$log" ] && ! wz_view "$log"; then mode=manual; fi
  # FLEET_CONTROL_FACTS on (slice 5, D9): fleetd's recorded mode, when
  # stricter, on both branches (AUTONOMY set or empty).
  _merge_cf_load "${3:-}" "$log"
  case "$_MERGE_CF_MODE" in
  auto | semi-auto | manual)
    if [ -z "$mode" ] || [ "$(_merge_mode_rank "$_MERGE_CF_MODE")" -gt "$(_merge_mode_rank "$mode")" ]; then
      mode="$_MERGE_CF_MODE"
    fi
    ;;
  esac
  printf '%s\n' "$mode"
}

# _merge_mode_rank <MODE> — 0 auto, 1 semi-auto, 2 anything else (the rank
# autonomy.sh uses, here so that no autonomy.sh is needed for it).
_merge_mode_rank() {
  case "${1:-}" in
  auto) echo 0 ;;
  semi-auto) echo 1 ;;
  *) echo 2 ;;
  esac
}

# merge_outcome_label <LOG>
# Prints the message of the latest `ISO|META|outcome-label|info|` line, or
# nothing. The confirmed outcome (outcome-label-check.sh), never the
# IMPLEMENT terminal line.
merge_outcome_label() {
  _merge_log_readable "${1:-}" || return 0
  grep '^[^|]*|META|outcome-label|info|' "$_WZ_PATH" 2>/dev/null | tail -1 |
    awk -F'|' '{s=$5; for(i=6;i<=NF;i++) s=s"|"$i; print s}' || true
}

# merge_complex_allowed <AUTONOMY> <LOG> [TID]
# rc 0 only when the pipeline may merge a COMPLEX ticket's PR
# (auto-mode-no-complexity-hold, design D6). All of these must hold:
#   - AUTONOMY (the env file's or the caller's flag) is exactly `auto`;
#   - LOG is a readable file and `autonomy_effective <LOG>` is exactly `auto`
#     (so a log with no mode line, an unknown value, or any stricter line
#     anywhere reads as not allowed; a forged `auto` line cannot loosen);
#   - LOG holds at least one META|outcome-label and every one is exactly
#     `Smooth` (merge_outcome_all_smooth), not only the latest.
# Everything else — semi-auto, manual, an empty or unknown mode, no log,
# Rough, Hard, no label, autonomy.sh not loaded — is rc 1: the complexity
# rule stands. With control facts (slice 5) CONTROL_MODE must also be empty
# or `auto`, and every CONTROL_OUTCOMES label Smooth (TID as above). The one predicate merge_blocked_reason and auto-merge.sh
# share; fleetd's orchestration.merge_complex_allowed mirrors it.
merge_complex_allowed() {
  local mode="${1:-}" log="${2:-}" tid="${3:-}"
  [ "$mode" = "auto" ] || return 1
  _merge_log_readable "$log" || return 1
  declare -f autonomy_effective >/dev/null 2>&1 || return 1
  [ "$(autonomy_effective "$log")" = "auto" ] || return 1
  merge_outcome_all_smooth "$log" "$tid" || return 1
  # FLEET_CONTROL_FACTS on (slice 5): a control mode other than auto keeps
  # the complexity rule.
  _merge_cf_load "$tid" "$log"
  [ -z "$_MERGE_CF_MODE" ] || [ "$_MERGE_CF_MODE" = auto ] || return 1
  return 0
}

# merge_outcome_all_smooth <LOG> [TID]
# rc 0 only when LOG has at least one `ISO|META|outcome-label|info|` line and
# the message of every one is exactly `Smooth`. Any Rough, Hard or other
# value anywhere, no label, no log or a failing awk is rc 1. With control
# facts (slice 5) a non-Smooth CONTROL_OUTCOMES label for TID is rc 1 too.
# Why the worst label and not the latest: agents can append to the log, so a
# trailing `Smooth` after a real Rough or Hard must not allow the merge.
merge_outcome_all_smooth() {
  _merge_log_readable "${1:-}" || return 1
  local log_view="$_WZ_PATH"
  # FLEET_CONTROL_FACTS on (slice 5): every label fleetd recorded counts
  # too, so a label deleted from the log still blocks.
  _merge_cf_load "${2:-}" "$1"
  [ -z "$_MERGE_CF_BAD" ] || return 1
  awk -F'|' '
    NF >= 5 && $2 == "META" && $3 == "outcome-label" && $4 == "info" {
      n++; s = $5
      for (i = 6; i <= NF; i++) s = s "|" $i
      if (s != "Smooth") bad = 1
    }
    END { exit (n > 0 && !bad) ? 0 : 1 }
  ' "$log_view" 2>/dev/null || return 1
  return 0
}

# _merge_ticket_complexity <TICKET_ID>
# Prints `complex`, `simple`, or nothing. Two sources: the `## Complexity`
# **Score:** in the ticket's notes.md (TICKET_DIR, else the one `{ID}--slug`
# dir under the cwd or REPOS_ROOT — the rule resolve_ticket_dir and
# spawn-helper's _appraise_score_msg use) and $COMPLEXITY (the router passes
# detect-resume's value, which is read from the same notes.md). Either
# source saying `complex` wins; `simple` needs one source and no `complex`.
_merge_ticket_complexity() {
  local tid="${1:-}" dir="${TICKET_DIR:-}" root matches notes_val="" env_val refused=""
  local kind=(-type d)
  # Two-user deployment: a link with a ticket folder's name is looked at too,
  # and refused. With `-type d` alone it would read as "no notes.md".
  if wz_on; then
    kind=(\( -type d -o -type l \))
    [ -z "$dir" ] || wz_view "$dir/notes.md" || refused=1
  fi
  if { [ -z "$dir" ] || [ ! -f "$dir/notes.md" ]; } && [[ "$tid" =~ ^[A-Za-z0-9_-]+$ ]]; then
    dir=""
    for root in . "${REPOS_ROOT:-}"; do
      [ -n "$root" ] && [ -d "$root" ] || continue
      matches=$(find "$root" -maxdepth 2 "${kind[@]}" -iregex ".*/${tid}--[a-z0-9-]+$" 2>/dev/null || true)
      [ "$(grep -c . <<<"$matches" || true)" -eq 1 ] || continue
      dir="$matches"
      break
    done
  fi
  if [ -n "$refused" ] || { [ -n "$dir" ] && ! wz_view "$dir/notes.md"; }; then
    # Refused (two-user deployment): its class is unknown, so the strict one.
    notes_val=complex
  elif [ -n "$dir" ] && [ -f "$dir/notes.md" ]; then
    notes_val=$(grep -A3 '^## Complexity' "$_WZ_PATH" 2>/dev/null | grep '^\*\*Score:' |
      head -1 | awk '{print tolower($2)}' | tr -d '\r') || notes_val=""
  fi
  env_val=$(printf '%s' "${COMPLEXITY:-}" | tr '[:upper:]' '[:lower:]')
  # FLEET_CONTROL_FACTS on (slice 5): fleetd's recorded class is a third
  # source; only its `complex` counts (never looser).
  _merge_cf_load "$tid" ""
  if [ "$notes_val" = complex ] || [ "$env_val" = complex ] || [ "$_MERGE_CF_CLASS" = complex ]; then
    echo complex
  elif [ "$notes_val" = simple ] || [ "$env_val" = simple ]; then
    echo simple
  fi
  return 0
}

# uat_decide_trigger [--policy <policy>] [--uat-url <url>] [--ticket <TICKET_ID>]
#                    [--project-dir <dir>] [--merge-pending] [--merge-deferred]
# Echoes the ticket-flow trigger to fire after a passing PR review:
#   pr-review-pass-done           (Review → Done)
#   pr-review-pass-uat            (Review → UAT)
#   pr-review-pass-merge-pending  (stays in Review, marked reviewed)
#
# This is the single UAT-vs-Done decision site. It is a function that echoes a
# trigger name rather than prose in a SKILL file, so the decision cannot vary
# between runs with the same inputs.
#
# Policy resolution order: --policy → UAT_POLICY in the environment (delivered
# by the agent env file) → standalone resolution from --ticket → 'per-ticket'.
#
# Policy is evaluated BEFORE the UAT URL, and that ordering is load-bearing:
# the UAT URL is exported into every pipeline agent's environment
# unconditionally, so it is effectively always set. An epic-policy check placed
# after a "is a UAT target configured?" check would never be reached.
#
# --merge-pending (GitHub #412): the caller has already determined that this
# pipeline run will NOT merge the PR (pipeline autonomy or the epic's Merge
# Policy requires a human). Under per-ticket policy that forces
# pr-review-pass-uat even with no UAT target — closing to Done here would
# claim the ticket finished while its code is still sitting in an open PR.
# The ticket parks in UAT until a human merges and fires uat-pass. Under epic
# policy a child never parks in UAT (that is the deadlock UAT Policy: epic
# exists to avoid), but it must not show Done while its PR is still open
# either (GitHub #765): the flag selects pr-review-pass-merge-pending, which
# marks the ticket reviewed and leaves it in Review. lib/merge-poll.sh fires
# merge-observed (Review → Done) once it sees the merge. Without the flag an
# epic child still goes straight to Done.
#
# --merge-deferred (control-recorded-facts slice 5, R2-1): this run will not
# merge, but fleetd will once it has verified the pull request (the reason
# is only PR_UNVERIFIED); no person is involved. The ticket must not show
# Done while its PR is open, and must not park in UAT for a person either:
# pr-review-pass-merge-pending under epic policy and under per-ticket policy
# with no UAT target (merge-poll.sh fires merge-observed after the merge).
# Per-ticket with a UAT target is unchanged (pr-review-pass-uat, as with no
# flag). --merge-pending wins when both are given.
uat_decide_trigger() {
  local policy=""
  local uat_url=""
  local uat_url_given=false
  local merge_pending=false
  local merge_deferred=false
  local ticket_id=""
  local project_dir="."

  while [ $# -gt 0 ]; do
    case "$1" in
    --policy)
      policy="$2"
      shift 2
      ;;
    --uat-url)
      uat_url="$2"
      uat_url_given=true
      shift 2
      ;;
    --ticket)
      ticket_id="$2"
      shift 2
      ;;
    --project-dir)
      project_dir="$2"
      shift 2
      ;;
    --merge-pending)
      merge_pending=true
      shift
      ;;
    --merge-deferred)
      merge_deferred=true
      shift
      ;;
    *)
      echo "uat_decide_trigger: unknown option: $1" >&2
      shift
      ;;
    esac
  done

  [ -z "$policy" ] && policy="${UAT_POLICY:-}"
  if [ -z "$policy" ] && [ -n "$ticket_id" ]; then
    policy=$(resolve_uat_policy "$ticket_id" 2>/dev/null) || true
  fi
  policy="${policy:-per-ticket}"
  # Control facts (slice 6b-D): with --ticket, fleetd's verified directive
  # is applied at decision time, whatever the policy's source.
  if [ -n "$ticket_id" ]; then
    # 2>/dev/null: in $(...) the told-once flag would not stick (N1).
    policy=$(branch_cf_uat_policy "$ticket_id" "$policy" 2>/dev/null)
  fi

  # Epic policy wins outright — there is no environment in which one child of a
  # shared epic branch can be observed, so a UAT target is irrelevant.
  local _uat_required=false
  local _trigger
  if [ "$policy" = "epic" ]; then
    if $merge_pending || $merge_deferred; then
      _trigger="pr-review-pass-merge-pending"
    else
      _trigger="pr-review-pass-done"
    fi
  else
    if ! $uat_url_given; then
      uat_url=$(resolve_uat_url "$project_dir" 2>/dev/null) || uat_url=""
    fi

    if [ -n "$uat_url" ] || $merge_pending; then
      _trigger="pr-review-pass-uat"
      _uat_required=true
    elif $merge_deferred; then
      _trigger="pr-review-pass-merge-pending"
    else
      _trigger="pr-review-pass-done"
    fi
  fi

  echo "$_trigger"
  return 0
}

# ── Internal helpers ────────────────────────────────────────────────────────

# _generate_branch_name <ticket-id> <title>
# Deterministically generates a branch name: {BRANCH_PREFIX}{ID}-{slug}
# Capped at 60 characters. Uses BRANCH_PREFIX from config (default feat/).
_generate_branch_name() {
  local id="$1"
  local title="$2"
  local prefix="${BRANCH_PREFIX:-feat/}"

  # Slugify title: lowercase, replace non-alphanumeric with hyphens, collapse
  local slug
  slug=$(echo "$title" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/-/g; s/--*/-/g; s/^-//; s/-$//')

  # Build full name
  local full_name="${prefix}${id}-${slug}"

  # Cap at 60 chars, trimming from the slug end
  if [ ${#full_name} -gt 60 ]; then
    local prefix_len=$((${#prefix} + ${#id} + 1)) # +1 for the hyphen
    local max_slug_len=$((60 - prefix_len))
    if [ "$max_slug_len" -lt 1 ]; then
      # Prefix+ID alone exceeds 60 chars — trim the ID suffix
      full_name="${full_name:0:60}"
    else
      slug="${slug:0:$max_slug_len}"
      # Remove trailing hyphen from truncation
      slug="${slug%-}"
      full_name="${prefix}${id}-${slug}"
    fi
  fi

  echo "$full_name"
}

# ── Self-test mode ──────────────────────────────────────────────────────────

if [ "${1:-}" = "--self-test" ]; then
  # Save and clear positional args so sourced deps don't inherit --self-test
  set -- ""
  source "$(dirname "${BASH_SOURCE[0]}")/config.sh" 2>/dev/null || true
  source "$(dirname "${BASH_SOURCE[0]}")/planned-ticket-check.sh" 2>/dev/null || true
  source "$(dirname "${BASH_SOURCE[0]}")/branch-directive-check.sh" 2>/dev/null || true

  echo "Running self-tests..."

  # Slug generation
  result=$(_generate_branch_name "CRE-123" "Fix authentication bug")
  [[ "$result" == feat/CRE-123-fix-authentication-bug ]] && echo "✓ basic slug" || echo "✗ basic slug: got '$result'"

  result=$(_generate_branch_name "CRE-123" "Add User Profile & Settings!!!")
  [[ "$result" == feat/CRE-123-add-user-profile-settings ]] && echo "✓ special chars collapsed" || echo "✗ special chars: got '$result'"

  result=$(_generate_branch_name "CRE-123" "  Leading and trailing spaces  ")
  [[ "$result" == feat/CRE-123-leading-and-trailing-spaces ]] && echo "✓ trimmed" || echo "✗ trimmed: got '$result'"

  result=$(_generate_branch_name "CRE-123" "a very long title that goes on and on and on way past the sixty character limit for branch names")
  [ ${#result} -le 60 ] && echo "✓ capped at 60 chars (len=${#result})" || echo "✗ not capped: len=${#result} '$result'"

  # Determinism
  a=$(_generate_branch_name "CRE-123" "Fix auth")
  b=$(_generate_branch_name "CRE-123" "Fix auth")
  [ "$a" = "$b" ] && echo "✓ deterministic" || echo "✗ not deterministic: '$a' vs '$b'"

  echo "Self-tests complete."
  exit 0
fi
