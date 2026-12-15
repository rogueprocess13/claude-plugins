#!/usr/bin/env bash
# epic-cleanup-sweep.sh — creates the one cleanup ticket of an epic
# (epic-cleanup-sweep, design D4 and D5).
#
# Collects the epic's review notes (lib/epic-review-notes.sh). With at least
# one note it builds the ticket body, creates the ticket through
# skills/ticket-create/create.sh, records the ticket id in the state file,
# marks the ticket (`cleanup_ticket` on the epic manifest, `cleanup: true` on
# the ticket manifest) and attaches it to the epic's children.
#
# Usage: epic-cleanup-sweep.sh <EPIC> --state-file F
#                              [--tickets-root DIR] [--epic-title TEXT]
#
#   --state-file    the sweep's state for this epic. Written through a temp
#                   file and a move, never deleted.
#   --tickets-root  where ticket directories and ./logs live. Default:
#                   REPOS_ROOT. The script changes to it, so the caller's
#                   working directory does not matter.
#   --epic-title    the epic's title, for the ticket title. Default: the
#                   `title` field of the epic manifest when it has one. With
#                   neither, the ticket title ends at the epic id.
#
# Environment: REPOS_ROOT and LINEAR_API_KEY must be set (create.sh needs
# both). EPIC_CLEANUP_SWEEP_CREATE_SH names the create.sh to run: fleet sets
# it to the one it resolved, and tests set it to a stub.
# EPIC_CLEANUP_SWEEP_NOW (another clock, epoch seconds) and
# EPIC_CLEANUP_SWEEP_LINEAR_API (a file that defines get_issue, sourced in
# place of linear-api.sh) are for tests.
#
# Stdout is exactly two lines, and only on exit 0:
#   SWEEP=none|created|failed|failed-final
#   TID=<ticket id, or empty>
#
# State file (JSON, one object):
#   state        baseline|none|creating|created|done|failed|failed-final
#   tid          ticket id, or ""
#   attempts     failed create attempts so far
#   next_try_at  epoch seconds of the earliest next attempt, 0 when none
#   last_error   one line, or ""
#   at           when this state was written (UTC)
#   nonce        32 hex characters, or "". Made when the state first becomes
#                `creating`, kept across failed attempts, replaced before a
#                create call that follows a duplicate report, cleared at
#                `done`.
#   nonce_at     when the nonce was stored (UTC, to the second), or "".
# `created` and `done` are never written without a ticket id.
#
# Adoption marker. The ticket body ends with the line
#   <!-- epic-cleanup-sweep epic=<EPIC> nonce=<nonce> -->
# A ticket the duplicate check reports is adopted only when all of this
# holds: the state file held the nonce and its time before this run; the
# ticket is the only candidate whose description, read back from the tracker,
# holds that exact line; every candidate could be read; and the tracker's
# `createdAt` of the ticket is at or after `nonce_at`. A title alone never
# adopts a ticket: anyone who can create a tracker ticket can choose its
# title, and an adopted ticket is run by the pipeline. The marker alone does
# not either: the nonce is in the body of the real ticket, so someone who
# reads it can copy the line into another ticket. Two tickets with the line,
# or one that is older than the nonce, adopt nothing. Whenever no ticket is
# adopted, a new one is created, and with a new nonce: a nonce that a
# duplicate report followed is never sent in a second create call.
#
# What a run does, by the state it finds:
#   no file       epic names a cleanup ticket: mark and attach it, `done`.
#                 A child is marked `cleanup`: `done`, nothing else written.
#                 No note: `none`. Else: `creating`, then create.
#   creating      create again, first without --duplicate-ok, so a ticket
#                 made before an interruption is adopted and not made twice.
#   created       mark and attach only. create.sh is never called.
#   failed        before next_try_at: nothing. After it: create.
#   baseline, none, done, failed-final: nothing (final).
#
# create.sh exit codes:
#   0, 5   the id is read from the JSON on stdout -> `created`, mark, attach
#   3      exactly one DUPLICATE line whose title names this epic and
#          whose description holds the state's marker line, created at or
#          after `nonce_at` -> adopt that id. Else a new nonce, then one
#          more call with --duplicate-ok; a second 3 counts as 4.
#   1, 2   `failed-final`
#   4, any other code, or no id on stdout -> `failed`; the third failure
#          writes `failed-final`. Waits: 5 minutes, then 30 minutes.
#
# The caller holds the per-epic lock (fleet, design D4). This script takes
# none: two runs for one epic at the same time are the caller's to prevent.
#
# Exit: 0 the two lines were printed; 1 the epic has no manifest, or the
#       state file cannot be read or written (nothing printed, no ticket
#       created by this run after the failure); 2 usage, invalid epic id,
#       REPOS_ROOT or LINEAR_API_KEY not set, tickets root not a directory
#       (nothing printed, no state written).
#
# -e intentionally omitted: every failing command is handled where it runs.
set -o pipefail

_ECS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_ecs_err() {
  echo "epic-cleanup-sweep: $*" >&2
}

_ecs_usage() {
  if [ -n "${1:-}" ]; then
    _ecs_err "$1"
  fi
  echo "Usage: epic-cleanup-sweep.sh <EPIC> --state-file F [--tickets-root DIR] [--epic-title TEXT]" >&2
  exit 2
}

EPIC="" STATE_FILE="" TICKETS_ROOT="" EPIC_TITLE=""
while [ $# -gt 0 ]; do
  case "$1" in
  --state-file | --tickets-root | --epic-title)
    if [ $# -lt 2 ]; then
      _ecs_usage "$1 needs a value"
    fi
    case "$1" in
    --state-file) STATE_FILE="$2" ;;
    --tickets-root) TICKETS_ROOT="$2" ;;
    --epic-title) EPIC_TITLE="$2" ;;
    esac
    shift 2
    ;;
  -h | --help) _ecs_usage ;;
  -*) _ecs_usage "unknown argument: $1" ;;
  *)
    if [ -n "$EPIC" ]; then
      _ecs_usage "more than one epic id"
    fi
    EPIC="$1"
    shift
    ;;
  esac
done

if [ -z "$EPIC" ]; then
  _ecs_usage "an epic id is required"
fi
if [ -z "$STATE_FILE" ]; then
  _ecs_usage "--state-file is required"
fi
if [ -z "${REPOS_ROOT:-}" ]; then
  _ecs_err "REPOS_ROOT is not set"
  exit 2
fi
if [ -z "${LINEAR_API_KEY:-}" ]; then
  _ecs_err "LINEAR_API_KEY is not set"
  exit 2
fi
export REPOS_ROOT

source "$_ECS_LIB_DIR/manifest-write.sh" >/dev/null
source "$_ECS_LIB_DIR/epic-review-notes.sh" >/dev/null

if ! [[ "$EPIC" =~ $_MANIFEST_ID_RE ]] || [ "${EPIC#_}" != "$EPIC" ]; then
  _ecs_err "invalid epic id '$EPIC'"
  exit 2
fi

# The state file is named before the directory change, so a relative path
# means what the caller meant.
case "$STATE_FILE" in
/*) ;;
*) STATE_FILE="$PWD/$STATE_FILE" ;;
esac

if [ -z "$TICKETS_ROOT" ]; then
  TICKETS_ROOT="$REPOS_ROOT"
fi
if ! cd "$TICKETS_ROOT" 2>/dev/null; then
  _ecs_err "tickets root is not a directory: $TICKETS_ROOT"
  exit 2
fi

if ! epic_manifest_exists "$EPIC" 2>/dev/null; then
  _ecs_err "no manifest for epic $EPIC"
  exit 1
fi

# ── State file ───────────────────────────────────────────────────────────────

# A UTC time to the second, as this script writes it.
_ECS_TIME_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

ST_STATE="" ST_TID="" ST_ATTEMPTS=0 ST_NEXT=0 ST_ERROR="" ST_NONCE="" ST_NONCE_AT=""

_ecs_now() {
  case "${EPIC_CLEANUP_SWEEP_NOW:-}" in
  "" | *[!0-9]*) date -u +%s ;;
  *) printf '%s\n' "$EPIC_CLEANUP_SWEEP_NOW" ;;
  esac
}

# _ecs_state_read — fills the ST_ variables. Returns 0 (also with no file,
# ST_STATE is then empty); 1 when the file is there and is not usable.
_ecs_state_read() {
  local line=""
  if [ ! -e "$STATE_FILE" ]; then
    return 0
  fi
  line=$(jq -r 'if type == "object" then
      [(.state // "" | tostring), (.tid // "" | tostring),
       (.attempts // 0 | tostring), (.next_try_at // 0 | tostring),
       (.nonce // "" | tostring), (.nonce_at // "" | tostring)] | join("\u001f")
    else error("not an object") end' "$STATE_FILE" 2>/dev/null) || return 1
  IFS=$'\037' read -r ST_STATE ST_TID ST_ATTEMPTS ST_NEXT ST_NONCE ST_NONCE_AT <<<"$line"
  # A nonce of any other shape, or one with no usable time, is no nonce:
  # nothing is adopted with it.
  if ! [[ "$ST_NONCE" =~ ^[0-9a-f]{32}$ ]] || ! [[ "$ST_NONCE_AT" =~ $_ECS_TIME_RE ]]; then
    ST_NONCE="" ST_NONCE_AT=""
  fi
  ST_ERROR=$(jq -r '.last_error // "" | tostring' "$STATE_FILE" 2>/dev/null) || ST_ERROR=""
  case "$ST_ATTEMPTS" in
  "" | *[!0-9]*) ST_ATTEMPTS=0 ;;
  esac
  case "$ST_NEXT" in
  "" | *[!0-9]*) ST_NEXT=0 ;;
  esac
  case "$ST_STATE" in
  baseline | none | creating | created | done | failed | failed-final) ;;
  *) return 1 ;;
  esac
  if [ -n "$ST_TID" ] && ! [[ "$ST_TID" =~ $_MANIFEST_ID_RE ]]; then
    return 1
  fi
  return 0
}

# _ecs_state_write <state> <tid> <attempts> <next_try_at> <last_error>
# Temp file in the state file's directory, then a move. `created` and `done`
# are refused without a ticket id. The nonce and its time are ST_NONCE and
# ST_NONCE_AT, and "" at `done`.
_ecs_state_write() {
  local state="$1" tid="$2" attempts="$3" next="$4" error="$5"
  local dir="" tmp="" at="" nonce="$ST_NONCE" nonce_at="$ST_NONCE_AT"
  if [ "$state" = "done" ] || [ -z "$nonce" ]; then
    nonce="" nonce_at=""
  fi
  case "$state" in
  created | done)
    if [ -z "$tid" ]; then
      _ecs_err "refusing to write state '$state' without a ticket id"
      return 1
    fi
    ;;
  esac
  dir=$(dirname "$STATE_FILE")
  mkdir -p "$dir" 2>/dev/null || return 1
  tmp="$dir/.$(basename "$STATE_FILE").tmp.$$"
  at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if ! jq -n --arg state "$state" --arg tid "$tid" --argjson attempts "$attempts" \
    --argjson next "$next" --arg error "$error" --arg at "$at" --arg nonce "$nonce" \
    --arg nonce_at "$nonce_at" \
    '{state: $state, tid: $tid, attempts: $attempts, next_try_at: $next,
      last_error: $error, at: $at, nonce: $nonce, nonce_at: $nonce_at}' >"$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  if ! mv -f "$tmp" "$STATE_FILE" 2>/dev/null; then
    rm -f "$tmp"
    return 1
  fi
  ST_STATE="$state" ST_TID="$tid" ST_ATTEMPTS="$attempts" ST_NEXT="$next" ST_ERROR="$error"
  ST_NONCE="$nonce" ST_NONCE_AT="$nonce_at"
  return 0
}

_ecs_state_write_or_die() {
  if ! _ecs_state_write "$@"; then
    _ecs_err "cannot write the state file $STATE_FILE (state '$1', ticket '${2:-none}')"
    exit 1
  fi
}

_ecs_out() {
  printf 'SWEEP=%s\nTID=%s\n' "$1" "${2:-}"
  exit 0
}

# _ecs_one_line <text> — one printable line of at most 200 characters.
_ecs_one_line() {
  local text=""
  text=$(printf '%s' "$1" | LC_ALL=C tr '\n\t' '  ' | LC_ALL=C tr -d '\000-\037\177')
  printf '%s\n' "${text:0:200}"
}

# ── Mark and attach (design D5 step 3) ───────────────────────────────────────

# _ecs_mark_attach <TID> — every step is idempotent. On success the state is
# `done`. A failure leaves `created`, and the next run repeats this step.
_ecs_mark_attach() {
  local tid="$1" rc=0 exists_rc=0
  # After create.sh exit 5, and for an adopted ticket whose run was killed,
  # the ticket has no manifest yet. The writer below needs both manifests.
  # One that control was refused is there: a new one would replace it.
  ticket_manifest_exists "$tid" 2>/dev/null || exists_rc=$?
  if manifest_refused "$exists_rc"; then
    _ecs_err "the manifest of $tid was refused; state stays 'created'"
    _ecs_out created "$tid"
  fi
  if [ "$exists_rc" -ne 0 ]; then
    if ! write_ticket_manifest "$tid" "_adhoc" "chore" >/dev/null; then
      _ecs_err "cannot write the ticket manifest of $tid; state stays 'created'"
      _ecs_out created "$tid"
    fi
  fi
  set_epic_cleanup_ticket "$EPIC" "$tid" >/dev/null || rc=$?
  if [ "$rc" -eq 4 ]; then
    local other=""
    other=$(get_epic_manifest_field "$EPIC" cleanup_ticket 2>/dev/null) || other=""
    _ecs_state_write_or_die failed-final "$tid" "$ST_ATTEMPTS" 0 \
      "epic $EPIC already names cleanup ticket ${other:-unknown}; $tid is not attached"
    _ecs_out failed-final "$tid"
  fi
  if [ "$rc" -ne 0 ]; then
    _ecs_err "cannot mark $tid as the cleanup ticket of $EPIC (rc=$rc); state stays 'created'"
    _ecs_out created "$tid"
  fi
  if ! add_epic_manifest_child "$EPIC" "$tid" >/dev/null; then
    _ecs_err "cannot attach $tid to $EPIC; state stays 'created'"
    _ecs_out created "$tid"
  fi
  _ecs_state_write_or_die "done" "$tid" "$ST_ATTEMPTS" 0 ""
  _ecs_out created "$tid"
}

# ── Create (design D5 steps 1 and 2) ─────────────────────────────────────────

_ECS_TMP=""
_ECS_MAY_ADOPT=0
_ecs_cleanup() {
  if [ -n "$_ECS_TMP" ]; then
    rm -rf "$_ECS_TMP"
  fi
}
trap _ecs_cleanup EXIT

_ecs_create_sh() {
  local candidate=""
  for candidate in "${EPIC_CLEANUP_SWEEP_CREATE_SH:-}" \
    "$_ECS_LIB_DIR/../skills/ticket-create/create.sh" \
    "$_ECS_LIB_DIR/../ticket-create/create.sh"; do
    if [ -n "$candidate" ] && [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

# _ecs_title — `Cleanup: review notes for <EPIC> — <epic title>`, or ending
# at the epic id when no title is known.
_ecs_title() {
  local title="$EPIC_TITLE"
  if [ -z "$title" ]; then
    title=$(get_epic_manifest_field "$EPIC" title 2>/dev/null) || title=""
    if [ "$title" = "null" ]; then
      title=""
    fi
  fi
  title=$(printf '%s' "$title" | LC_ALL=C tr '\n\t' '  ' | LC_ALL=C tr -d '\000-\037\177' |
    sed 's/^ *//;s/ *$//')
  title="${title:0:150}"
  if [ -n "$title" ]; then
    printf 'Cleanup: review notes for %s — %s\n' "$EPIC" "$title"
  else
    printf 'Cleanup: review notes for %s\n' "$EPIC"
  fi
}

# _ecs_fail_retry <error> — `failed` with the next wait, or `failed-final`
# on the third failure.
_ecs_fail_retry() {
  local error="" attempts=$((ST_ATTEMPTS + 1)) wait=0
  error=$(_ecs_one_line "$1")
  if [ "$attempts" -ge 3 ]; then
    _ecs_state_write_or_die failed-final "" "$attempts" 0 "$error"
    _ecs_out failed-final ""
  fi
  case "$attempts" in
  1) wait=300 ;;
  *) wait=1800 ;;
  esac
  _ecs_state_write_or_die failed "" "$attempts" "$(($(_ecs_now) + wait))" "$error"
  _ecs_out failed ""
}

_ecs_fail_final() {
  _ecs_state_write_or_die failed-final "" "$ST_ATTEMPTS" 0 "$(_ecs_one_line "$1")"
  _ecs_out failed-final ""
}

# _ecs_created <TID> — the id is recorded before any other write.
_ecs_created() {
  local tid="$1"
  if ! _ecs_state_write created "$tid" "$ST_ATTEMPTS" 0 ""; then
    # The state stays `creating`: the next run finds the ticket through the
    # duplicate check and adopts it by its marker.
    _ecs_err "ticket $tid exists but the state file $STATE_FILE cannot be written"
    exit 1
  fi
  _ecs_mark_attach "$tid"
}

# _ecs_new_nonce — 128 random bits as 32 hex characters. Prints nothing and
# returns 1 when the system gives none.
_ecs_new_nonce() {
  local nonce=""
  nonce=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | LC_ALL=C tr -d ' \n') || nonce=""
  if [[ "$nonce" =~ ^[0-9a-f]{32}$ ]]; then
    printf '%s\n' "$nonce"
    return 0
  fi
  return 1
}

# _ecs_fresh_nonce — a new nonce and its time in ST_NONCE and ST_NONCE_AT,
# or both "" when the system gives no random bytes. A nonce made here is
# never one a ticket is adopted by in this run.
_ecs_fresh_nonce() {
  _ECS_MAY_ADOPT=0
  ST_NONCE=$(_ecs_new_nonce) || ST_NONCE=""
  ST_NONCE_AT=""
  if [ -n "$ST_NONCE" ]; then
    ST_NONCE_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  fi
}

# _ecs_marker — the adoption marker line for this epic and the state's nonce.
_ecs_marker() {
  printf '<!-- epic-cleanup-sweep epic=%s nonce=%s -->\n' "$EPIC" "$ST_NONCE"
}

# _ecs_write_body — body.md is the built body, plus the marker line when
# there is a nonce. Without one the body carries no marker, and the ticket is
# never adopted.
_ecs_write_body() {
  cp "$_ECS_TMP/body.base.md" "$_ECS_TMP/body.md" || return 1
  if [ -n "$ST_NONCE" ]; then
    printf '\n%s\n' "$(_ecs_marker)" >>"$_ECS_TMP/body.md" || return 1
  fi
  return 0
}

# _ecs_read_candidate <TID> — reads the ticket back from the tracker.
# Returns 0 when one line of its description is exactly the state's marker
# (ECS_CAND_CREATED is then its `createdAt`, or "" when the tracker gave
# none), 1 when the ticket was read and has no such line, 2 when it could not
# be read. The reader runs in a subshell: linear-api.sh turns on `set -e`.
_ecs_read_candidate() {
  local tid="$1" issue="" description=""
  local api="${EPIC_CLEANUP_SWEEP_LINEAR_API:-$_ECS_LIB_DIR/linear-api.sh}"
  ECS_CAND_CREATED=""
  if [ ! -f "$api" ]; then
    return 2
  fi
  issue=$(
    source "$api" >/dev/null 2>&1 || exit 1
    get_issue "$tid" 2>/dev/null
  ) 2>/dev/null || return 2
  description=$(jq -ers '.[] | if type == "object" then (.description // "" | strings) else error("no issue") end' \
    <<<"$issue" 2>/dev/null) || return 2
  description=$(LC_ALL=C tr -d '\r' <<<"$description")
  if ! grep -qxF -- "$(_ecs_marker)" <<<"$description"; then
    return 1
  fi
  ECS_CAND_CREATED=$(jq -r '.createdAt // "" | strings' <<<"$issue" 2>/dev/null) || ECS_CAND_CREATED=""
  return 0
}

# _ecs_created_since_nonce <createdAt> — true when the tracker time, to the
# second, is at or after ST_NONCE_AT. A time of another shape is never true.
# Both values are UTC in one fixed layout, so text order is time order.
_ecs_created_since_nonce() {
  local created="$1"
  if ! [[ "$created" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$ ]]; then
    return 1
  fi
  if ! [[ "$ST_NONCE_AT" =~ $_ECS_TIME_RE ]]; then
    return 1
  fi
  created="${created:0:19}Z"
  if [[ "$created" < "$ST_NONCE_AT" ]]; then
    return 1
  fi
  return 0
}

# _ecs_adoptable <create.sh stdout> <title prefix>
# Sets ECS_ADOPT_TID and returns 0 only when exactly one DUPLICATE line is
# this epic's own cleanup ticket. A candidate is a line whose title is the
# prefix, or starts with the prefix and a space (`TST-1` therefore never
# looks at the ticket of `TST-10`); the title only selects which tickets are
# read back. Every candidate is read. Nothing is adopted when two or more
# carry the state's marker line (the line can be copied from the real
# ticket), when a candidate cannot be read, or when the one that carries it
# has no `createdAt` at or after the time the nonce was stored.
_ecs_adoptable() {
  local out="$1" prefix="$2" tag="" id="" score="" title="" rc=0
  local seen=" " marked=0 unread=0 found="" created=""
  ECS_ADOPT_TID=""
  if [ "$_ECS_MAY_ADOPT" != "1" ] || [ -z "$ST_NONCE" ] || [ -z "$ST_NONCE_AT" ]; then
    return 1
  fi
  while IFS='|' read -r tag id score title; do
    if [ "$tag" != "DUPLICATE" ] || ! [[ "$id" =~ $_MANIFEST_ID_RE ]]; then
      continue
    fi
    if [ "$title" != "$prefix" ] && [ "${title#"$prefix "}" = "$title" ]; then
      continue
    fi
    case "$seen" in
    *" $id "*) continue ;;
    esac
    seen="$seen$id "
    rc=0
    _ecs_read_candidate "$id" || rc=$?
    case "$rc" in
    0)
      marked=$((marked + 1))
      found="$id"
      created="$ECS_CAND_CREATED"
      ;;
    1) ;;
    *) unread=$((unread + 1)) ;;
    esac
  done <<<"$out"
  if [ "$marked" -ne 1 ] || [ "$unread" -ne 0 ]; then
    if [ "$marked" -gt 1 ]; then
      _ecs_err "$marked tickets carry the marker of $EPIC; none is adopted"
    fi
    return 1
  fi
  if ! _ecs_created_since_nonce "$created"; then
    _ecs_err "$found carries the marker of $EPIC but was not created after the nonce was stored; it is not adopted"
    return 1
  fi
  ECS_ADOPT_TID="$found"
  return 0
}

# _ecs_run_create <create.sh> <title> <body file> [<duplicate-ok reason>]
# Sets CR_RC, CR_OUT (stdout) and CR_ERR (last stderr line). The DOR_STRICT_*
# switches of the host are not passed on: they are the planner's Refinement
# settings, and the body is fixed text that passes with advisories only.
_ecs_run_create() {
  local create_sh="$1" title="$2" body="$3" reason="${4:-}"
  local -a args=(--type chore --kind enabler --parent "$EPIC" --title "$title" --body-file "$body")
  if [ -n "$reason" ]; then
    args+=(--duplicate-ok "$reason")
  fi
  CR_RC=0
  CR_OUT=$(
    while IFS= read -r _ecs_var; do
      unset "$_ecs_var"
    done < <(compgen -v DOR_STRICT_ || true)
    bash "$create_sh" "${args[@]}" 2>"$_ECS_TMP/stderr" </dev/null
  ) || CR_RC=$?
  CR_ERR=$(grep -v '^[[:space:]]*$' "$_ECS_TMP/stderr" 2>/dev/null | tail -n 1) || CR_ERR=""
}

# _ecs_created_id <create.sh stdout> — the `identifier` of the last JSON
# object on stdout, when it is a ticket id.
_ecs_created_id() {
  local id=""
  id=$(printf '%s\n' "$1" | jq -rR 'fromjson? | objects | .identifier // empty | strings' 2>/dev/null |
    tail -n 1) || id=""
  if [[ "$id" =~ $_MANIFEST_ID_RE ]] && [ "${id#_}" = "$id" ]; then
    printf '%s\n' "$id"
    return 0
  fi
  return 1
}

_ecs_create() {
  local create_sh="" title="" prefix="Cleanup: review notes for $EPIC" body_rc=0 tid="" second=""

  _ECS_TMP=$(mktemp -d 2>/dev/null) || {
    _ecs_err "cannot make a temp dir"
    exit 1
  }
  epic_review_notes_body "$EPIC" >"$_ECS_TMP/body.base.md" 2>/dev/null || body_rc=$?
  if [ "$body_rc" -eq 4 ]; then
    _ecs_state_write_or_die none "" "$ST_ATTEMPTS" 0 ""
    _ecs_out none ""
  fi
  if [ "$body_rc" -ne 0 ] || [ ! -s "$_ECS_TMP/body.base.md" ]; then
    _ecs_err "cannot build the ticket body for $EPIC (rc=$body_rc)"
    exit 1
  fi

  # A nonce read from the state file is kept for the first call, so a ticket
  # made before an interruption can be adopted. A nonce made by this run
  # cannot be on a ticket yet, so it never allows adoption.
  if [ -n "$ST_NONCE" ]; then
    _ECS_MAY_ADOPT=1
  else
    _ecs_fresh_nonce
  fi
  if ! _ecs_write_body; then
    _ecs_err "cannot write the ticket body for $EPIC"
    exit 1
  fi

  # `creating`, with the nonce, is on disk before create.sh runs.
  _ecs_state_write_or_die creating "" "$ST_ATTEMPTS" 0 "$ST_ERROR"

  create_sh=$(_ecs_create_sh) || _ecs_fail_final "create.sh was not found"
  title=$(_ecs_title)

  for second in "" "automatic sweep for $EPIC"; do
    _ecs_run_create "$create_sh" "$title" "$_ECS_TMP/body.md" "$second"
    case "$CR_RC" in
    0 | 5)
      tid=$(_ecs_created_id "$CR_OUT") ||
        _ecs_fail_retry "create.sh exit $CR_RC with no ticket id on stdout"
      _ecs_created "$tid"
      ;;
    1 | 2)
      _ecs_fail_final "create.sh exit $CR_RC: ${CR_ERR:-no message}"
      ;;
    3)
      if [ -n "$second" ]; then
        _ecs_fail_retry "create.sh exit 3 again with --duplicate-ok"
      fi
      if _ecs_adoptable "$CR_OUT" "$prefix"; then
        _ecs_created "$ECS_ADOPT_TID"
      fi
      # Nothing is adopted: the duplicates are other epics' cleanup tickets,
      # tickets this sweep did not make, or more than one ticket with the
      # marker. One more call, with --duplicate-ok and a new nonce, stored
      # before the call: the old one may be on a ticket by now, where
      # anyone can read it.
      _ecs_fresh_nonce
      if ! _ecs_write_body; then
        _ecs_err "cannot write the ticket body for $EPIC"
        exit 1
      fi
      _ecs_state_write_or_die creating "" "$ST_ATTEMPTS" 0 "$ST_ERROR"
      ;;
    *)
      _ecs_fail_retry "create.sh exit $CR_RC: ${CR_ERR:-no message}"
      ;;
    esac
  done
  _ecs_fail_retry "create.sh gave no result"
}

# ── Main ─────────────────────────────────────────────────────────────────────

if ! _ecs_state_read; then
  _ecs_err "the state file $STATE_FILE is not usable; nothing was done"
  exit 1
fi

case "$ST_STATE" in
baseline | none)
  _ecs_out none ""
  ;;
"done")
  _ecs_out created "$ST_TID"
  ;;
failed-final)
  _ecs_out failed-final "$ST_TID"
  ;;
created)
  if [ -n "$ST_TID" ]; then
    _ecs_mark_attach "$ST_TID"
  fi
  # `created` with no id is not a state this script writes. Read it as
  # `creating`: the duplicate check finds a ticket that exists.
  _ecs_create
  ;;
failed)
  if [ "$(_ecs_now)" -lt "$ST_NEXT" ]; then
    _ecs_out failed ""
  fi
  _ecs_create
  ;;
creating)
  _ecs_create
  ;;
esac

# No state file. A wiped state dir must not lead to a second ticket.
# Nor may a manifest that control was refused (manifest_refused).
_ecs_stop_if_refused() {
  manifest_refused "$1" || return 0
  _ecs_err "the manifest of $2 was refused; nothing was done"
  exit 1
}
_ecs_named=$(get_epic_manifest_field "$EPIC" cleanup_ticket 2>/dev/null) || {
  _ecs_stop_if_refused $? "$EPIC"
  _ecs_named=""
}
if [ "$_ecs_named" = "null" ]; then
  _ecs_named=""
fi
if [ -n "$_ecs_named" ]; then
  if ! [[ "$_ecs_named" =~ $_MANIFEST_ID_RE ]]; then
    _ecs_err "epic $EPIC has an unreadable cleanup_ticket; nothing was done"
    exit 1
  fi
  _ecs_state_write_or_die created "$_ecs_named" 0 0 ""
  _ecs_mark_attach "$_ecs_named"
fi

_ecs_children=$(get_epic_manifest_field "$EPIC" children 2>/dev/null) || {
  _ecs_stop_if_refused $? "$EPIC"
  _ecs_children=""
}
while IFS= read -r _ecs_child; do
  if [ -z "$_ecs_child" ] || ! [[ "$_ecs_child" =~ $_MANIFEST_ID_RE ]]; then
    continue
  fi
  _ecs_mark=$(get_ticket_manifest_field "$_ecs_child" cleanup 2>/dev/null) || {
    _ecs_stop_if_refused $? "$_ecs_child"
    _ecs_mark=""
  }
  if [ "$_ecs_mark" = "true" ]; then
    # A mark alone names no cleanup ticket on the epic, and this script does
    # not add one: only the state is written.
    _ecs_state_write_or_die "done" "$_ecs_child" 0 0 ""
    _ecs_out created "$_ecs_child"
  fi
done < <(printf '%s\n' "${_ecs_children:-[]}" | jq -r '.[]? | strings' 2>/dev/null)

_ecs_collected=""
_ecs_rc=0
_ecs_collected=$(epic_review_notes_collect "$EPIC" 2>/dev/null) || _ecs_rc=$?
if [ "$_ecs_rc" -ne 0 ]; then
  _ecs_err "cannot collect the review notes of $EPIC (rc=$_ecs_rc)"
  exit 1
fi
_ecs_status="${_ecs_collected##*$'\n'}"
_ecs_notes="${_ecs_status#NOTES=}"
_ecs_notes="${_ecs_notes%% *}"
case "$_ecs_notes" in
"" | *[!0-9]*)
  _ecs_err "the collector printed no status line for $EPIC"
  exit 1
  ;;
esac
if [ "$_ecs_notes" -eq 0 ]; then
  _ecs_state_write_or_die none "" 0 0 ""
  _ecs_out none ""
fi

_ecs_create
