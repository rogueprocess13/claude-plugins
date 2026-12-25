#!/usr/bin/env bash
# planner-ticket-validate.sh — Pre-creation validation for planner-generated tickets.
#
# Wraps planned-ticket-check.sh to validate tickets before they are created in
# Linear. A ticket that fails validation is not created — the failure surfaces
# as a planner error, not a confusing pipeline error later.
#
# Also provides idempotency helpers: intent recording and existence checking
# for entity-creating phases (EpicGen, TicketGen).
#
# Usage:
#   planner_validate_ticket <description> [has_planned_label] [ticket_type]
#     Validates a ticket description against planned-ticket-check.sh (Planner
#     Context block structure) and, when ticket_type is given, against
#     planned-ticket-body-check.sh's check_planned_body (required ## sections
#     for that type — issue #285). Catches the same gap ticket-auto-pipeline's
#     gate-check (Check 2.7c) would otherwise catch several phases later, at
#     ticket-creation time instead.
#     Returns: 0 if valid, 1 if invalid (reports reason to stderr).
#
#   planner_record_intent <initiative_id> <phase> <entity_type> <entity_key>
#     Records intent before creating an entity (for idempotency).
#
#   planner_entity_exists <initiative_id> <entity_key>
#     Checks if entity was already created. Returns 0 if exists, 1 if not.
#
#   planner_entity_mark_created <initiative_id> <entity_key> <linear_id>
#     Marks entity as created after successful Linear API call.
#
# Sourceable library — no set -euo pipefail.

# Version-aware plugin-cache lookup (planner_cache_find) — issue #454.
# shellcheck source=planner-plugin-cache.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/planner-plugin-cache.sh"

_source_if_missing() {
  local name="$1" path="$2"
  if ! declare -f "$name" >/dev/null 2>&1; then
    [ -f "$path" ] && source "$path"
  fi
}

# Resolves ticket-auto-pipeline's manifest-write.sh (which itself sources
# manifest-read.sh) — tracker-planner-and-fallback-cutover, 4.4. Same
# plugin-cache → skills-lib fallback as the planned-ticket-check.sh
# resolution below. No bundled copy — a drifting duplicate would silently
# disagree with the schema manifest-write.sh actually writes.
_planner_verify_source_manifest_read() {
  declare -f ticket_manifest_exists >/dev/null 2>&1 && return 0
  local lib
  lib=$(planner_cache_find ticket-auto-pipeline "lib/manifest-write.sh")
  [ -n "$lib" ] || lib="${HOME}/.claude/skills/lib/manifest-write.sh"
  [ -f "$lib" ] && source "$lib"
}

# ── Ticket validation ──────────────────────────────────────────────────────────

# Validate a generated ticket description before creating it in Linear.
# Uses planned-ticket-check.sh inline (source + call) to validate the
# Planner Context block without needing a Linear ticket ID. When ticket_type
# is given, also runs planned-ticket-body-check.sh's check_planned_body
# against the same description, inline, to catch a body missing required
# sections (issue #285) before the ticket is ever created.
#
# Usage: planner_validate_ticket <description> [has_planned_label] [ticket_type]
# Returns: 0 if valid, 1 if invalid (error on stderr), 2 if low confidence,
#          3 if a validator library is unavailable (hard stop).
planner_validate_ticket() {
  local description="$1" has_planned_label="${2:-true}" ticket_type="${3:-}"

  if [ -z "$description" ]; then
    echo "planner-validate: empty description" >&2
    return 1
  fi

  # Check Planner Context block presence
  if ! grep -q '## Planner Context' <<<"$description"; then
    echo "planner-validate: missing Planner Context block" >&2
    return 1
  fi

  # Exactly one occurrence of the substring (#499): downstream readers are
  # neither fence- nor anchor-aware (planned-ticket-check.sh's extractor;
  # gate-check.sh / planned-feedback-write.sh / fleet-feedback.sh's
  # `sed -n '/## Planner Context/,/^## /p'`), so a second copy — fenced,
  # `### Planner Context`, or mid-sentence — could be read instead of the
  # real block.
  local pc_count
  pc_count=$(printf '%s\n' "$description" | grep -oF '## Planner Context' | wc -l)
  if [ "${pc_count:-0}" -ne 1 ]; then
    echo "planner-validate: expected '## Planner Context' exactly once, found ${pc_count:-0}" >&2
    return 1
  fi

  # Resolve planned-ticket-check.sh
  local checker
  checker=$(planner_cache_find ticket-auto-pipeline "lib/planned-ticket-check.sh")
  if [ -z "$checker" ]; then
    checker="${HOME}/.claude/skills/lib/planned-ticket-check.sh"
  fi
  if [ ! -f "$checker" ]; then
    # Try relative path (same repo)
    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    checker="${script_dir}/../../ticket-auto-pipeline/lib/planned-ticket-check.sh"
  fi

  if [ ! -f "$checker" ]; then
    echo "planner-validate: planned-ticket-check.sh not found — HARD STOP (validator unavailable)" >&2
    return 3 # Fail closed: missing validator is a hard stop
  fi

  # Source and check. Pass the description inline to avoid API dependency.
  local exit_code=0
  source "$checker"
  # Use a fake TID — the checker only needs it for logging
  check_planned_ticket "PLANNER-PREVIEW" "$description" "$has_planned_label" 2>/dev/null || exit_code=$?

  case "$exit_code" in
  0) ;; # Planner Context block valid — fall through to the body-section check
  1)
    echo "planner-validate: ticket failed validation (malformed/missing fields)" >&2
    echo "  CHECK_RESULT=${CHECK_RESULT:-unknown}" >&2
    return 1
    ;;
  2)
    echo "planner-validate: ticket has low confidence + not pre-approved" >&2
    echo "  CHECK_RESULT=${CHECK_RESULT:-unknown}" >&2
    return 2
    ;;
  *)
    echo "planner-validate: unexpected exit code ${exit_code}" >&2
    return 1
    ;;
  esac

  # ── Body-section completeness (issue #285) ──────────────────────────────
  # planned-ticket-check.sh above validates only the Planner Context metadata
  # block. It never checks whether the body itself has the sections
  # ticket-auto-pipeline's gate-check (Check 2.7c, planned-ticket-body-check.sh)
  # requires before a planned ticket can leave the approve gate. Skipped when
  # the caller doesn't pass a ticket_type — existing callers that validate only
  # the Planner Context block keep prior behavior.
  if [ -n "$ticket_type" ]; then
    if ! declare -f check_planned_body >/dev/null 2>&1; then
      local body_checker
      body_checker="$(dirname "$checker")/planned-ticket-body-check.sh"
      [ -f "$body_checker" ] && source "$body_checker"
    fi
    if ! declare -f check_planned_body >/dev/null 2>&1; then
      echo "planner-validate: planned-ticket-body-check.sh not found — HARD STOP (body validator unavailable)" >&2
      return 3 # Fail closed: missing validator is a hard stop
    fi

    # has_planned_label="false" here on purpose: this is a pre-creation preview
    # of $description, not yet a real Linear ticket, so there is no artifact
    # plane directory to prefer — check_planned_body must validate exactly the
    # text this call is about to send to Linear, not a stale body.md.
    local body_exit_code=0
    check_planned_body "PLANNER-PREVIEW" "$ticket_type" "$description" "false" 2>/dev/null || body_exit_code=$?
    case "$body_exit_code" in
    0) return 0 ;;
    1)
      echo "planner-validate: ticket body missing required section(s) for type '${ticket_type}': ${BODY_CHECK_MISSING:-unknown}" >&2
      return 1
      ;;
    *)
      echo "planner-validate: body-section check failed (exit ${body_exit_code}, missing='${BODY_CHECK_MISSING:-unknown}')" >&2
      return 1
      ;;
    esac
  fi

  return 0
}

# ── Idempotency helpers ────────────────────────────────────────────────────────

# Intent file path for a given entity.
# Usage: _planner_intent_file <initiative_id> <entity_key>
_planner_intent_file() {
  local initiative_id="$1" entity_key="$2"
  # No ~/repos fallback (#459): an intent file in a stray tree would defeat
  # the idempotency check it exists for.
  local repos_root="${REPOS_ROOT:-}"
  if [ -z "$repos_root" ]; then
    echo "ERROR: REPOS_ROOT is not set — refusing to guess the intent directory" >&2
    return 1
  fi
  echo "${repos_root}/.ticket-auto/initiatives/${initiative_id}/.intents/${entity_key}.json"
}

# Record intent before creating an entity. Call BEFORE the Linear API call.
# Idempotent — if intent already exists, this is a no-op.
#
# Usage: planner_record_intent <initiative_id> <phase> <entity_type> <entity_key>
planner_record_intent() {
  local initiative_id="$1" phase="$2" entity_type="$3" entity_key="$4"
  local intent_file iso
  intent_file=$(_planner_intent_file "$initiative_id" "$entity_key") || return 1
  iso=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

  # Already recorded — skip
  if [ -f "$intent_file" ]; then
    return 0
  fi

  mkdir -p "$(dirname "$intent_file")"

  jq -nc \
    --arg initiative_id "$initiative_id" \
    --arg phase "$phase" \
    --arg entity_type "$entity_type" \
    --arg entity_key "$entity_key" \
    --arg iso "$iso" \
    '{
      initiative_id: $initiative_id,
      phase: $phase,
      entity_type: $entity_type,
      entity_key: $entity_key,
      intent_created: $iso,
      status: "intent"
    }' >"$intent_file"
}

# Check if an entity was already created (Linear ID recorded).
# Used BEFORE the Linear API call — if the entity exists, skip creation.
#
# Usage: planner_entity_exists <initiative_id> <entity_key>
# Returns: 0 if entity exists (linear_id recorded), 1 if not.
planner_entity_exists() {
  local initiative_id="$1" entity_key="$2"
  local intent_file
  intent_file=$(_planner_intent_file "$initiative_id" "$entity_key")

  if [ -f "$intent_file" ] && grep -q '"status"[[:space:]]*:[[:space:]]*"created"' "$intent_file" 2>/dev/null; then
    return 0
  fi
  return 1
}

# Get the Linear ID of an already-created entity.
# Usage: planner_entity_get_id <initiative_id> <entity_key>
planner_entity_get_id() {
  local initiative_id="$1" entity_key="$2"
  local intent_file
  intent_file=$(_planner_intent_file "$initiative_id" "$entity_key")

  if [ -f "$intent_file" ]; then
    jq -r '.linear_id // empty' "$intent_file" 2>/dev/null
  fi
}

# _planner_intent_rewrite <intent_file> <jq args…>
# Replaces the intent file with the result of a jq filter over it, through a
# temp file and a rename, so a write that stops half way leaves the old file.
# A file that is missing or is not a JSON object counts as `{}`: what a
# caller records (a created id above all) must not be lost to a torn file.
# rc 1, and the file as it was, when the result cannot be written.
_planner_intent_rewrite() {
  local intent_file="$1" base tmp
  shift
  base=$(jq -c 'if type == "object" then . else {} end' "$intent_file" 2>/dev/null) || base=""
  [ -n "$base" ] || base="{}"
  mkdir -p "$(dirname "$intent_file")" 2>/dev/null || return 1
  tmp="${intent_file}.tmp.$$"
  if jq -c "$@" <<<"$base" >"$tmp" 2>/dev/null && [ -s "$tmp" ] && mv -f "$tmp" "$intent_file" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null
  return 1
}

# Mark an entity as created after a successful Linear API call.
# Call AFTER the Linear API call succeeds, and check the result: rc 1 means
# the id is not on disk (the file is as it was). The next run then finds the
# issue by its marker line (planner_entity_prepare_create).
#
# Usage: planner_entity_mark_created <initiative_id> <entity_key> <linear_id>
planner_entity_mark_created() {
  local initiative_id="$1" entity_key="$2" linear_id="$3"
  local intent_file iso
  intent_file=$(_planner_intent_file "$initiative_id" "$entity_key") || return 1
  iso=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

  if ! _planner_intent_rewrite "$intent_file" --arg linear_id "$linear_id" --arg iso "$iso" \
    '. + {linear_id: $linear_id, created_at: $iso, status: "created"}'; then
    echo "planner-intent: cannot record ${linear_id} in ${intent_file}" >&2
    return 1
  fi
}

# ── Re-entry of the create path ───────────────────────────────────────────────
#
# An intent at status `intent` does not say whether an earlier create call
# reached the tracker: the answer can be lost (a timeout, a crash before
# planner_entity_mark_created). A second create would then make a second
# issue. So every create carries one marker line,
#   <!-- ticket-planner create nonce=<32 hex> -->
# as the last line of the description, and the nonce and the time it was
# stored are in the intent file (`create_nonce`, `create_nonce_at`) before the
# call is sent. A later run that finds a nonce in an open intent asks the
# tracker for the team's issues created at or after that time and reads their
# descriptions:
#   one issue holds the exact line   it is adopted (the intent becomes
#                                    `created` with its id);
#   none does                        nothing was made: a new nonce, and the
#                                    caller creates;
#   two or more do, or the tracker   rc 1, nothing adopted, nothing created.
#   gave no complete answer
# A title never adopts an issue, and neither does a marker in an issue older
# than the nonce (the rule of the epic cleanup sweep, root CLAUDE.md). A
# nonce that a lookup followed is never sent in a second create call.
#
# An intent with no nonce (a first run, or a file written before markers
# existed) is not looked up: nothing in the tracker could be matched to it.

_PLANNER_CREATE_NONCE_RE='^[0-9a-f]{32}$'
_PLANNER_CREATE_TIME_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

_planner_create_marker() {
  printf '<!-- ticket-planner create nonce=%s -->\n' "$1"
}

# planner_entity_prepare_create <initiative_id> <entity_key> <team_id>
# Call after planner_record_intent and before planner_entity_exists. Prints
# the marker line the description of this entity carries (nothing for an
# entity created before markers existed); the caller appends it, after a
# blank line, to the description it sends or stores. An adoption makes
# planner_entity_exists true and writes `META|entity-adopt|info|<key> <id>`.
# rc 1 (reason on stderr, nothing printed, the intent file unchanged) when
# the caller must not create: no intent file, no nonce can be made or
# stored, or the lookup gave no single answer.
planner_entity_prepare_create() {
  local initiative_id="$1" entity_key="$2" team_id="${3:-}"
  local intent_file fields status nonce nonce_at found n
  intent_file=$(_planner_intent_file "$initiative_id" "$entity_key") || return 1
  if [ ! -f "$intent_file" ]; then
    echo "planner-intent: no intent file for ${entity_key} — call planner_record_intent first" >&2
    return 1
  fi
  fields=$(jq -r 'if type == "object" then . else {} end
    | [(.status // "" | tostring), (.create_nonce // "" | tostring), (.create_nonce_at // "" | tostring)]
    | join("\u001f")' "$intent_file" 2>/dev/null) || fields=""
  IFS=$'\x1f' read -r status nonce nonce_at <<<"$fields"
  # A nonce of another shape, or one with no usable time, is no nonce.
  if ! [[ "$nonce" =~ $_PLANNER_CREATE_NONCE_RE ]] || ! [[ "$nonce_at" =~ $_PLANNER_CREATE_TIME_RE ]]; then
    nonce="" nonce_at=""
  fi

  if [ "$status" = "created" ]; then
    if [ -n "$nonce" ]; then
      _planner_create_marker "$nonce"
    fi
    return 0
  fi

  if [ -n "$nonce" ]; then
    if [ -z "$team_id" ]; then
      echo "planner-intent: ${entity_key} has a create with no recorded outcome and no team id to look it up with" >&2
      return 1
    fi
    if ! declare -f planner_linear_find_marked_issues >/dev/null 2>&1; then
      source "$(dirname "${BASH_SOURCE[0]}")/planner-linear-api.sh" || return 1
    fi
    if ! found=$(planner_linear_find_marked_issues "$team_id" "$nonce_at" "$(_planner_create_marker "$nonce")"); then
      echo "planner-intent: ${entity_key} has a create with no recorded outcome, and the tracker lookup for it failed — nothing created; run again when the tracker answers" >&2
      return 1
    fi
    n=$(grep -c . <<<"$found" || true)
    if [ "$n" -gt 1 ]; then
      echo "planner-intent: ${n} tracker issues carry the create marker of ${entity_key}: $(paste -sd, - <<<"$found") — none is adopted and nothing is created; keep one of them, then run again" >&2
      return 1
    fi
    if [ "$n" -eq 1 ]; then
      planner_entity_mark_created "$initiative_id" "$entity_key" "$found" || return 1
      if declare -f planner_state_write >/dev/null 2>&1; then
        planner_state_write "$initiative_id" "META" "entity-adopt" "info" "${entity_key} ${found}" >/dev/null 2>&1 || true
      fi
      echo "planner-intent: adopted ${found} for ${entity_key} by its create marker" >&2
      _planner_create_marker "$nonce"
      return 0
    fi
  fi

  nonce=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | LC_ALL=C tr -d ' \n') || nonce=""
  nonce_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  if ! [[ "$nonce" =~ $_PLANNER_CREATE_NONCE_RE ]]; then
    echo "planner-intent: cannot make a create nonce for ${entity_key}" >&2
    return 1
  fi
  if ! _planner_intent_rewrite "$intent_file" --arg n "$nonce" --arg at "$nonce_at" \
    '. + {create_nonce: $n, create_nonce_at: $at}'; then
    echo "planner-intent: cannot store the create nonce in ${intent_file}" >&2
    return 1
  fi
  _planner_create_marker "$nonce"
}

# ── Post-creation verification ────────────────────────────────────────────────

# Verify that created tickets actually exist in Linear with correct labels.
# This is the last checkpoint after entity creation — catches transient API
# failures that returned success but didn't persist, and label drift.
#
# Usage: planner_verify_tickets <initiative_id> <ticket_ids_json>
#   initiative_id: the initiative ID
#   ticket_ids_json: JSON array of ticket identifiers (e.g., ["PRO-101", "PRO-102"])
# Returns: 0 if all verified, 1 if mismatches found (reports to stdout).
planner_verify_tickets() {
  local initiative_id="$1" ticket_ids_json="$2"
  local intent_dir="${REPOS_ROOT:-${HOME}/repos}/.ticket-auto/initiatives/${initiative_id}/.intents"

  local failures=0 verified=0 missing=0
  local ticket_id entity_key intent_file linear_id

  for ticket_id in $(echo "$ticket_ids_json" | jq -r '.[]'); do
    # Reverse-lookup: find the intent file that recorded this Linear ID.
    # Intent files are keyed by entity slug ("ticket-{spec-slug}", e.g.
    # "ticket-vs-1a-client-web-upload-source-hash-verification.json"),
    # written by planner_record_intent BEFORE the ticket is created — the
    # Linear ID doesn't exist yet at that point, which is the entire reason
    # intent recording happens first (idempotency across a crash between
    # intent and creation). Deriving a filename FROM the post-creation
    # Linear ID (the previous "ticket-${lowercased ticket_id}.json" guess)
    # can never match anything on disk, since nothing is ever written under
    # that name — every ticket showed up as "missing-intent" regardless of
    # whether it was actually fine, silently no-opping the label check.
    intent_file=""
    if [ -d "$intent_dir" ]; then
      local candidate cand_linear_id
      for candidate in "$intent_dir"/ticket-*.json; do
        [ -f "$candidate" ] || continue
        cand_linear_id=$(jq -r '.linear_id // ""' "$candidate" 2>/dev/null)
        if [ "$cand_linear_id" = "$ticket_id" ]; then
          intent_file="$candidate"
          break
        fi
      done
    fi
    if [ -z "$intent_file" ]; then
      echo "planner-verify: WARNING — no intent file for $ticket_id (created outside planner?)"
      missing=$((missing + 1))
      continue
    fi

    linear_id=$(jq -r '.linear_id // ""' "$intent_file" 2>/dev/null)
    if [ -z "$linear_id" ] || [ "$linear_id" = "null" ]; then
      echo "planner-verify: FAIL — no Linear ID recorded for $ticket_id"
      failures=$((failures + 1))
      continue
    fi

    # Verify the ticket manifest exists and carries type + initiative
    # (tracker-planner-and-fallback-cutover, 4.4) — manifest-only, no live
    # Linear fetch or label read. write_ticket_manifest ran synchronously at
    # creation time (TicketGen step 5), so its absence here is a real
    # failure, not a timing race.
    _planner_verify_source_manifest_read
    if declare -f ticket_manifest_exists >/dev/null 2>&1 && ticket_manifest_exists "$linear_id"; then
      local manifest_type manifest_init
      manifest_type=$(get_ticket_manifest_field "$linear_id" type 2>/dev/null)
      manifest_init=$(get_ticket_manifest_field "$linear_id" initiative 2>/dev/null)

      if [ -n "$manifest_type" ] && [ -n "$manifest_init" ]; then
        echo "planner-verify: OK — $ticket_id ($linear_id) manifest carries type=$manifest_type initiative=$manifest_init"
        verified=$((verified + 1))
      else
        echo "planner-verify: FAIL — $ticket_id ($linear_id) manifest missing type or initiative"
        failures=$((failures + 1))
      fi
    else
      echo "planner-verify: FAIL — $ticket_id ($linear_id) no ticket manifest found"
      failures=$((failures + 1))
    fi
  done

  echo "planner-verify: $verified verified, $failures failed, $missing missing-intent"
  return $((failures > 0 ? 1 : 0))
}
