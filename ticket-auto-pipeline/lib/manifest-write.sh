#!/usr/bin/env bash
# manifest-write.sh — shared local-manifest write helpers (Track B Phase B3a,
# tracker-local-facts-read-migration). Sourceable bash library. Does NOT set
# -euo pipefail (caller controls error handling).
#
# Writers only — see manifest-read.sh for the read contract every migrated
# call site uses. This file is the only place manifest.json / epic
# manifest.json / the initiative index are ever created or mutated, mirroring
# manifest-read.sh's "one read implementation" discipline on the write side.
#
# Manifests are a current-state snapshot, not an event log: fields are
# overwritten in place on refresh, never appended (ticket-local-manifest
# spec). All writes are atomic (write to .tmp, then mv) to avoid a reader
# ever observing a partially-written file.
#
# Note: the per-ticket planner artifact directory
# (`tickets/{TID}/planner/`) is NOT pre-created by ticket-planner today —
# confirmed by direct inspection: body.md/exploration.md are never written
# anywhere, and proposal.md exists only at the initiative level, not
# per-ticket (see design.md's context section, which assumed otherwise).
# write_ticket_manifest therefore creates the directory itself rather than
# assuming planner-artifacts.sh's resolve_planner_dir already found one.

_MANIFEST_WRITE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$_MANIFEST_WRITE_LIB_DIR/manifest-read.sh"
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
    wz_put() { _wz_absent "$1" && printf '%s\n' "$2" >"$1.tmp.$$" && mv -f "$1.tmp.$$" "$1"; }
    wz_mkdir() { _wz_absent "$1" && mkdir -p "$1"; }
    wz_open() { _WZ_PATH="$2" && _wz_absent "$2" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_close() { _WZ_PATH=""; }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
    wz_managed() { ! _wz_absent 2>/dev/null; }
    wz_spawner() { return 127; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# _manifest_atomic_write <path> <content>
# Writes content to <path> via a same-directory .tmp file + mv, so a
# concurrent reader never observes a truncated/partial file.
_manifest_atomic_write() {
  local path="$1" content="$2"
  local dir
  dir=$(dirname "$path")
  if wz_on; then
    wz_mkdir "$dir" && wz_put "$path" "$content" && return 0
    return 1
  fi
  mkdir -p "$dir" || return 1
  local tmp="$dir/.$(basename "$path").tmp.${BASHPID:-$$}"
  printf '%s\n' "$content" >"$tmp" || {
    rm -f "$tmp"
    return 1
  }
  mv -f "$tmp" "$path" || {
    rm -f "$tmp"
    return 1
  }
}

# _manifest_jq <jq argument>... <manifest_path>
# `jq` on a manifest, for a read whose answer is written back. In a two-user
# deployment the file is opened once by the hardened reader and jq reads that
# open file (worker-zone.sh); rc 9 when it is refused, which no jq exit is.
_manifest_jq() {
  local rc=0
  wz_open read "${*: -1}" || return 9
  jq "${@:1:$#-1}" "$_WZ_PATH" || rc=$?
  wz_close
  return "$rc"
}

# _manifest_refused <rc> — 0 when _manifest_jq could not open the manifest.
# A caller that would go on from an empty manifest must stop instead: it
# would write one over the approval it could not read.
_manifest_refused() { [ "$1" -eq 9 ]; }

# _manifest_name_refused <path> — 0, with one stderr line, when a name that is
# no regular file is nevertheless there, or is reached through a link, in a
# two-user deployment. `[ -f ]` says "absent" for it, and a writer that starts
# from an empty object would put one in its place. Never true with one user.
_manifest_name_refused() {
  wz_on || return 1
  ! wz_view "$1" 2>/dev/null || return 1
  echo "manifest-write: refused: $1" >&2
}

# write_initiative_index <TID> <INIT>
# Writes/updates the {TID}.initiative index entry. Idempotent.
write_initiative_index() {
  local tid="$1" init="$2"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$tid" =~ $_MANIFEST_ID_RE ]] || {
    echo "manifest-write: invalid ticket ID '$tid'" >&2
    return 3
  }
  [[ "$init" =~ $_MANIFEST_ID_RE ]] || {
    echo "manifest-write: invalid initiative '$init'" >&2
    return 3
  }

  _manifest_atomic_write "$repos_root/.ticket-auto/initiatives/_index/${tid}.initiative" "$init"
}

# write_ticket_manifest <TID> <INIT> <TYPE> [blocked_by_json_array]
# Writes the ticket manifest at planning time. `dispatch` starts false,
# `outcome_label` starts absent (per ticket-local-manifest spec). Also
# writes the initiative index entry in the same operation (spec: "Index
# entry is written at the same time as the manifest").
write_ticket_manifest() {
  local tid="$1" init="$2" type="$3" blocked_by="${4:-[]}"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$tid" =~ $_MANIFEST_ID_RE ]] || {
    echo "manifest-write: invalid ticket ID '$tid'" >&2
    return 3
  }
  [[ "$init" =~ $_MANIFEST_ID_RE ]] || {
    echo "manifest-write: invalid initiative '$init'" >&2
    return 3
  }

  if ! echo "$blocked_by" | jq -es '.[] | type == "array"' >/dev/null 2>&1; then
    echo "manifest-write: blocked_by must be a JSON array, got '$blocked_by'" >&2
    return 3
  fi

  local manifest_path="$repos_root/.ticket-auto/initiatives/$init/tickets/$tid/planner/manifest.json"
  # Before the index is written: a refused name leaves both as they are.
  ! _manifest_name_refused "$repos_root/.ticket-auto/initiatives/_index/${tid}.initiative" || return 1
  ! _manifest_name_refused "$manifest_path" || return 1
  write_initiative_index "$tid" "$init" || return 1

  # A re-run on an existing manifest (planner resume) refreshes only the
  # fields creation owns and keeps everything the pipeline has written since
  # — rev, stage, flags, pending_event, approved, ready, a dispatch stamp.
  # Replacing the whole file restarted rev at 1, and the next `{tid}:1` idem
  # key then collided with an event already in the outbox (review ARCH-4).
  # The jq runs on the file read under the lock, or on `{}` for a new one.
  local rc=0 base content
  _manifest_lock "$manifest_path" || return 1
  base='{}'
  if [ -f "$manifest_path" ]; then
    base=$(_manifest_jq -c 'if type == "object" then . else {} end' "$manifest_path" 2>/dev/null) || {
      if _manifest_refused $?; then
        _manifest_unlock
        return 1
      fi
      base='{}'
    }
  fi
  if content=$(jq -c \
    --arg type "$type" --arg init "$init" --argjson blocked_by "$blocked_by" \
    '. + {type: $type, initiative: $init, blocked_by: $blocked_by}
     | .dispatch = (.dispatch // false)' <<<"$base"); then
    _manifest_atomic_write "$manifest_path" "$content" || rc=$?
  else
    rc=1
  fi
  _manifest_unlock
  return "$rc"
}

# write_epic_manifest <EPIC> <BRANCH> <UAT_POLICY> <MERGE_POLICY> [children_json_array]
# Writes the epic manifest at epic-creation time (or on drift-refresh from
# ensure_epic_branch). `children` defaults to empty — Ticket Gen appends to
# it as children are created via add_epic_manifest_child.
write_epic_manifest() {
  local epic="$1" branch="$2" uat_policy="$3" merge_policy="$4" children="${5:-}"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$epic" =~ $_MANIFEST_ID_RE ]] || {
    echo "manifest-write: invalid epic ID '$epic'" >&2
    return 3
  }

  if [ -n "$children" ] && ! echo "$children" | jq -es '.[] | type == "array"' >/dev/null 2>&1; then
    echo "manifest-write: children must be a JSON array, got '$children'" >&2
    return 3
  fi

  local manifest_path="$repos_root/.ticket-auto/initiatives/$epic/epic/manifest.json"
  _manifest_lock "$manifest_path" || return 1

  # Preserve existing children[] on refresh unless explicitly overridden —
  # ensure_epic_branch's drift-refresh (task 2.3) rewrites branch/uat/merge
  # without truncating a children list Ticket Gen has been appending to.
  # Read under the lock, so a concurrent add_epic_manifest_child is kept.
  if [ -z "$children" ]; then
    children=$(_manifest_jq -c '.children // [] | if type == "array" then . else [] end' "$manifest_path" 2>/dev/null) || {
      if _manifest_refused $?; then
        _manifest_unlock
        return 1
      fi
      children='[]'
    }
    [ -n "$children" ] || children='[]'
  fi

  # Like write_ticket_manifest, a refresh merges the fields this writer owns
  # into the existing object and keeps dispatch/stage/rev/pending_event.
  local base='{}' content rc=0
  if _manifest_name_refused "$manifest_path"; then
    _manifest_unlock
    return 1
  fi
  if [ -f "$manifest_path" ]; then
    base=$(_manifest_jq -c 'if type == "object" then . else {} end' "$manifest_path" 2>/dev/null) || {
      if _manifest_refused $?; then
        _manifest_unlock
        return 1
      fi
      base='{}'
    }
  fi
  content=$(jq -c \
    --arg branch "$branch" --arg uat "$uat_policy" --arg merge "$merge_policy" \
    --argjson children "$children" \
    '. + {branch: $branch, uat_policy: $uat, merge_policy: $merge, children: $children}' <<<"$base") || rc=1

  if [ "$rc" -eq 0 ]; then
    _manifest_atomic_write "$manifest_path" "$content" || rc=$?
  fi
  _manifest_unlock
  return "$rc"
}

# add_epic_manifest_child <EPIC> <CHILD_TID>
# Appends CHILD_TID to the epic manifest's children[] if not already present.
# Idempotent. No-op (exit 1) if the epic manifest doesn't exist yet.
add_epic_manifest_child() {
  local epic="$1" child="$2"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$epic" =~ $_MANIFEST_ID_RE ]] || return 3
  [[ "$child" =~ $_MANIFEST_ID_RE ]] || return 3

  local manifest_path="$repos_root/.ticket-auto/initiatives/$epic/epic/manifest.json"
  [ -f "$manifest_path" ] || return 1

  _manifest_update "$manifest_path" '.children = ((.children // []) + [$child] | unique)' \
    --arg child "$child"
}

# set_epic_cleanup_ticket <EPIC> <TID>
# The one writer of the cleanup ticket's identity (epic-cleanup-sweep, D7):
# `cleanup_ticket: <TID>` on the epic manifest and `cleanup: true` on the
# ticket manifest. Both are plain fields that a refresh by
# write_epic_manifest / write_ticket_manifest keeps. There is no reader of
# its own: get_epic_manifest_field <EPIC> cleanup_ticket and
# get_ticket_manifest_field <TID> cleanup read them, and a missing manifest
# or field reads as "no cleanup ticket".
#
# Idempotent: a field that already holds the value is not written again.
# Both manifests must exist before anything is written, so the epic never
# names a ticket that cannot carry the mark (the caller makes the ticket
# manifest first, with write_ticket_manifest or ensure_ticket_manifest).
# The epic field is written first; a failure after it leaves the epic field
# set, and a second call finishes the mark.
#
# Returns 0 both fields hold the values; 1 a manifest is missing or a write
# failed; 3 invalid id or REPOS_ROOT unset; 4 the epic already names another
# cleanup ticket (nothing is written — one cleanup ticket per epic).
set_epic_cleanup_ticket() {
  local epic="${1:-}" tid="${2:-}"
  local repos_root
  repos_root=$(_manifest_repos_root) || return 3
  [[ "$epic" =~ $_MANIFEST_ID_RE ]] || {
    echo "manifest-write: invalid epic ID '$epic'" >&2
    return 3
  }
  [[ "$tid" =~ $_MANIFEST_ID_RE ]] || {
    echo "manifest-write: invalid ticket ID '$tid'" >&2
    return 3
  }

  local epic_path="$repos_root/.ticket-auto/initiatives/$epic/epic/manifest.json"
  local ticket_path=""
  if [ ! -f "$epic_path" ]; then
    echo "manifest-write: no epic manifest for $epic" >&2
    return 1
  fi
  ticket_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || ticket_path=""
  if [ -z "$ticket_path" ] || [ ! -f "$ticket_path" ]; then
    echo "manifest-write: no ticket manifest for $tid" >&2
    return 1
  fi

  local current="" read_rc=0
  current=$(get_epic_manifest_field "$epic" cleanup_ticket 2>/dev/null) || read_rc=$?
  if manifest_refused "$read_rc"; then
    echo "manifest-write: the manifest of $epic was refused; its cleanup ticket is not known" >&2
    return 1
  fi
  [ "$read_rc" -eq 0 ] || current=""
  if [ "$current" = "null" ]; then
    current=""
  fi
  if [ -n "$current" ] && [ "$current" != "$tid" ]; then
    echo "manifest-write: epic $epic already names cleanup ticket $current" >&2
    return 4
  fi
  if [ "$current" != "$tid" ]; then
    _manifest_update "$epic_path" '.cleanup_ticket = $tid' --arg tid "$tid" || return 1
  fi

  local mark=""
  mark=$(get_ticket_manifest_field "$tid" cleanup 2>/dev/null) || mark=""
  if [ "$mark" != "true" ]; then
    _manifest_update "$ticket_path" '.cleanup = true' || return 1
  fi
  return 0
}

# stamp_ticket_dispatch <TID>
# One-way false→true stamp (ticket-local-manifest spec: "dispatch does not
# revert"). No-op if already true or if no manifest exists yet (the missing-
# manifest fallback in callers handles that case via live fetch instead).
stamp_ticket_dispatch() {
  local tid="$1"
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  local current
  current=$(get_ticket_manifest_field "$tid" dispatch 2>/dev/null)
  [ "$current" = "true" ] && return 0

  # `dispatched_at` (strict ISO time, UTC, seconds; dispatch-faults-everywhere
  # B2): this stamp was written by a version whose dispatch can queue a child
  # to wait. fleet-controller's _fleet_child_lost counts a child that never
  # started as lost only with this field, so a child stamped before it (which
  # may have run before manifests had a stage) is never queued again.
  _manifest_update "$manifest_path" '.dispatch = true | .dispatched_at = $at' \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# stamp_epic_dispatch <EPIC>
# One-way false→true stamp on the epic manifest, mirroring the
# `state:execution` label's semantics exactly. No-op if already true or no
# manifest exists yet.
stamp_epic_dispatch() {
  local epic="$1"
  local manifest_path
  manifest_path=$(get_epic_manifest_path "$epic" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  local current
  current=$(get_epic_manifest_field "$epic" dispatch 2>/dev/null)
  [ "$current" = "true" ] && return 0

  _manifest_update "$manifest_path" '.dispatch = true'
}

# backfill_ticket_fields <TID> <TYPE> <INITIATIVE> <BLOCKED_BY_JSON> <FLAGS_JSON>
# tracker-planner-and-fallback-cutover (2.1): one-shot seed of type/
# initiative/blocked_by/flags from the tracker's live labels — the last
# time any of the four is ever read. Partial update onto whatever manifest
# ensure_ticket_manifest already made addressable; never recreates the
# manifest (write_ticket_manifest would, discarding a stage/approved value
# a prior step of the same backfill run — or ordinary pipeline operation —
# already wrote). TYPE/INITIATIVE are left untouched when empty, so a live
# ticket with no matching type label or no INIT-* label doesn't overwrite
# an existing (possibly correct) value with nothing; BLOCKED_BY_JSON and
# FLAGS_JSON are always written, including empty, since an empty array IS
# the live answer ("no blockers/flags right now"), not a missing one.
# No-op (exit 1) if no manifest exists yet.
backfill_ticket_fields() {
  local tid="$1" type="$2" init="$3" blocked_by="${4:-[]}" flags="${5:-[]}"
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  if ! echo "$blocked_by" | jq -es '.[] | type == "array"' >/dev/null 2>&1; then
    echo "manifest-write: blocked_by must be a JSON array, got '$blocked_by'" >&2
    return 3
  fi
  if ! echo "$flags" | jq -es '.[] | type == "array"' >/dev/null 2>&1; then
    echo "manifest-write: flags must be a JSON array, got '$flags'" >&2
    return 3
  fi

  _manifest_update "$manifest_path" \
    '(if $type != "" then .type = $type else . end)
     | (if $init != "" then .initiative = $init else . end)
     | .blocked_by = $blocked_by
     | .flags = $flags' \
    --arg type "$type" --arg init "$init" \
    --argjson blocked_by "$blocked_by" --argjson flags "$(echo "$flags" | jq -c 'sort')"
}

# backfill_epic_manifest <EPIC> <BRANCH> <UAT_POLICY> <MERGE_POLICY> <CHILDREN_JSON>
# tracker-planner-and-fallback-cutover (2.1): one-shot seed of an epic
# manifest — including the `dispatch` stamp — from the tracker's live
# `state:execution` label and Branch Directive, for an epic planned before
# the manifest era ever wrote one. Thin wrapper composing write_epic_manifest
# (creates/refreshes branch/uat_policy/merge_policy/children) with
# stamp_epic_dispatch (one-way false→true, mirroring the label's semantics
# exactly) — no new manifest shape, just the two existing writers called
# together for the caller's convenience. BRANCH may be empty (an epic with
# no directive still needs its `dispatch`/`children` stamped for D-11/D-18
# to enumerate it; D-12 already treats an empty `branch` field as "no
# directive, skip" — same as the live path's description grep did).
backfill_epic_manifest() {
  local epic="$1" branch="$2" uat_policy="$3" merge_policy="$4" children="${5:-[]}"
  write_epic_manifest "$epic" "$branch" "$uat_policy" "$merge_policy" "$children" || return 1
  stamp_epic_dispatch "$epic"
}

# write_ticket_outcome_label <TID> <Smooth|Rough|Hard>
# Mirrors the Smooth/Rough/Hard tracker label locally (ticket-local-manifest
# spec: "outcome_label mirrors the Smooth/Rough/Hard classification
# locally"). No-op (exit 1) if no manifest exists yet.
write_ticket_outcome_label() {
  local tid="$1" outcome="$2"
  case "$outcome" in
  Smooth | Rough | Hard) ;;
  *)
    echo "manifest-write: invalid outcome_label '$outcome' (expected Smooth|Rough|Hard)" >&2
    return 3
    ;;
  esac

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_update "$manifest_path" '.outcome_label = $o' --arg o "$outcome"
}

# ensure_ticket_manifest <TID>
# Makes TID manifest-addressable before any manifest write (tracker-
# approval-by-script). A ticket created outside the planner has no
# initiative index entry, so get_ticket_manifest_path/every write helper
# would otherwise no-op on it forever. Resolves the existing initiative via
# _manifest_initiative_for_ticket; when absent, writes the reserved
# `_adhoc` initiative index entry instead (initiative names beginning with
# `_` are skipped by every initiative/epic enumerator — see
# _manifest_initiative_for_ticket's doc comment). When no manifest file
# exists yet at the resolved path, creates a minimal one
# ({"type":null,"initiative":null,"blocked_by":[],"dispatch":false}).
# Idempotent — a second call makes no change. Returns 0 on success,
# non-zero only on a genuine write failure.
ensure_ticket_manifest() {
  local tid="$1"
  [[ "$tid" =~ $_MANIFEST_ID_RE ]] || {
    echo "manifest-write: invalid ticket ID '$tid'" >&2
    return 3
  }

  local init init_rc=0
  init=$(_manifest_initiative_for_ticket "$tid") || init_rc=$?
  # Only "no index entry" (1) makes a new one. An entry that control was
  # refused (2, two-user deployment) names an initiative this side does not
  # know: a new `_adhoc` manifest would drop its blockers and its stage.
  case "$init_rc" in
  0 | 1) ;;
  *) return "$init_rc" ;;
  esac
  if [ -z "$init" ]; then
    write_initiative_index "$tid" "_adhoc" || return 1
    init="_adhoc"
  fi

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid") || return 1
  [ -f "$manifest_path" ] && return 0
  ! _manifest_name_refused "$manifest_path" || return 2

  # Re-check under the lock: two first callers must not both create it, the
  # second overwriting whatever the first's caller already wrote.
  local rc=0
  _manifest_lock "$manifest_path" || return 1
  if [ ! -f "$manifest_path" ]; then
    _manifest_atomic_write "$manifest_path" \
      '{"type":null,"initiative":null,"blocked_by":[],"dispatch":false}' || rc=$?
  fi
  _manifest_unlock
  return "$rc"
}

# set_ticket_stage <TID> <STAGE>
# Writes the manifest's `stage` field — the destination of the most recent
# transition that declared one (tracker-approval-by-script). Single
# _manifest_atomic_write, same shape as write_ticket_outcome_label. No-op
# (exit 1) if no manifest exists yet — callers write via flow.sh, which
# calls ensure_ticket_manifest first.
set_ticket_stage() {
  local tid="$1" stage="$2"
  [ -n "$stage" ] || {
    echo "manifest-write: stage must be non-empty" >&2
    return 3
  }

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_update "$manifest_path" '.stage = $s' --arg s "$stage"
}

# set_epic_stage <EPIC_ID> <STAGE>
# Same as set_ticket_stage but for the epic manifest.
set_epic_stage() {
  local epic="$1" stage="$2"
  [ -n "$stage" ] || {
    echo "manifest-write: stage must be non-empty" >&2
    return 3
  }

  local manifest_path
  manifest_path=$(get_epic_manifest_path "$epic" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_update "$manifest_path" '.stage = $s' --arg s "$stage"
}

# set_ticket_approval <TID> <true|false> [provenance]
# Writes approved/approval_provenance to the manifest — the authoritative
# approval decision fact as of tracker-approval-by-script (superseding B4's
# "informational only" stance, whose premise no longer holds once a script
# is the sole approval actuator; see ticket-local-manifest spec). Setting
# approved=true requires a provenance of human|policy. Setting
# approved=false clears both fields (removed, not just falsed) so a stale
# provenance value never survives a clear (re-claim/ticket-reject's
# clear-on-removal path). No-op (exit 1) if no manifest exists yet — callers
# call ensure_ticket_manifest first. Provenance `human` is refused (exit 4)
# in an agent or fleetd-worker context, like set_ticket_regression_ack: a
# pipeline approval is `policy`.
# Setting approved=true also writes `last_approval` {provenance, at}
# (human-cost-evidence D6): a record of the most recent approval that a clear
# leaves in place, because implement-complete clears the approval before the
# run's finalizer can read it. It is evidence for runs.jsonl and the
# human-cost report only. No gate, router or resume check reads it, and it
# never stands in for `approved`.
set_ticket_approval() {
  local tid="$1" approved="$2" provenance="${3:-}"
  case "$approved" in
  true | false) ;;
  *)
    echo "manifest-write: invalid approved value '$approved' (expected true|false)" >&2
    return 3
    ;;
  esac

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  if [ "$approved" = "true" ]; then
    case "$provenance" in
    human | policy) ;;
    ledger)
      # fleetd's label for a person's decision in its ledger (flow.sh,
      # managed deployment only). No reader takes it for a person's.
      declare -f wz_managed >/dev/null 2>&1 && wz_managed || {
        echo "manifest-write: invalid provenance '$provenance' (expected human|policy)" >&2
        return 3
      }
      ;;
    *)
      echo "manifest-write: invalid provenance '$provenance' (expected human|policy)" >&2
      return 3
      ;;
    esac
    if [ "$provenance" = "human" ] &&
      { [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; }; then
      echo "manifest-write: an approval with provenance human is a person's — refused in an agent or fleetd-worker context" >&2
      return 4
    fi
    # Every new approval starts with no plan binding: approve.sh records the
    # plan a person approved right after this write (set_ticket_approved_plan),
    # and a policy approval is never bound.
    _manifest_update "$manifest_path" \
      '.approved = true | .approval_provenance = $p | del(.approved_plan) | .last_approval = {provenance: $p, at: $at}' \
      --arg p "$provenance" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  else
    _manifest_update "$manifest_path" 'del(.approved, .approval_provenance, .approved_plan)'
  fi
}

# set_ticket_approved_plan <TID> <record_json> [by]
# Records the plan a person approved (lib/plan-binding.sh's record, plus
# recorded_at and by) as `approved_plan`. `by` is the approver's local name
# (human-cost-evidence D3; default $USER, else "unknown"), kept in this local
# file only, like a regression acknowledgement's `by`. Written only by approve.sh, right after
# flow.sh recorded the human approval. Refused (exit 4) in an agent or
# fleetd-worker context, like a human approval; exit 3 for a record that is
# not the expected shape; exit 5 when the manifest does not hold a human
# approval to bind (checked under the lock, in the same write). Cleared with
# the approval by set_ticket_approval. The same write completes
# `last_approval` (see set_ticket_approval) with this record's time, `by` and
# the plan's short id; that copy outlives the clear.
set_ticket_approved_plan() {
  local tid="$1" record="$2" by="${3:-}"
  [ -n "$by" ] || by="${USER:-unknown}"
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; then
    echo "manifest-write: a plan binding records a person's approval — refused in an agent or fleetd-worker context" >&2
    return 4
  fi
  jq -es '.[] | type == "object" and (.type == "simple-fix" or .type == "openspec")
    and (.id | type == "string" and test("^[0-9a-f]{64}$"))
    and (.files | type == "array" and length > 0)' >/dev/null 2>&1 <<<"$record" || {
    echo "manifest-write: invalid approved_plan record" >&2
    return 3
  }
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1
  local at
  at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _manifest_jq -es '.[] | .approved == true and .approval_provenance == "human"' "$manifest_path" >/dev/null 2>&1 || {
    echo "manifest-write: $tid holds no human approval to bind a plan to" >&2
    return 5
  }
  _manifest_update "$manifest_path" \
    'if .approved == true and .approval_provenance == "human" then .approved_plan = ($r + {recorded_at: $at, by: $b}) | .last_approval = {provenance: "human", at: $at, by: $b, plan: ($r.id | tostring | .[0:12])} else error("no human approval") end' \
    --argjson r "$record" --arg at "$at" --arg b "$by"
}

# set_ticket_regression_risk <TID> <risk_sha256> <body> <plain: true|false>
# Records that the ticket has a Regression Risk (GitHub #771): appends
# `{risk, recorded_at, plain, body}` to `.regression_risks` unless that
# fingerprint is already there. The list is append-only: this never changes
# or removes an entry, so a risk once seen stays on record whatever notes.md
# says later. `body` is the section text that was fingerprinted, kept so a
# person can still read a version notes.md no longer shows. It is kept only
# when the caller found it plain (regression_risk_plain); for anything else
# the entry carries `plain: false` and no text, so text with control
# characters is never stored for display. Exit 3 on a bad argument, 1 when
# no manifest exists yet or the write fails.
set_ticket_regression_risk() {
  local tid="$1" risk="$2" body="${3:-}" plain="${4:-}"
  if ! [[ "$risk" =~ ^[0-9a-f]{64}$ ]]; then
    echo "manifest-write: invalid risk fingerprint (expected 64 hex)" >&2
    return 3
  fi
  case "$plain" in
  true) ;;
  false) body="" ;;
  *)
    echo "manifest-write: plain must be true or false" >&2
    return 3
    ;;
  esac
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1
  _manifest_update "$manifest_path" \
    '(.regression_risks // []) as $l
     | .regression_risks = (if ($l | any(.risk == $r)) then $l
         else $l + [{risk: $r, recorded_at: $at, plain: $p,
           body: (if $p then $b else null end)}] end)' \
    --arg r "$risk" --arg b "$body" --argjson p "$plain" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# set_ticket_regression_ack <TID> <risk_sha256> <provenance> <by> [note]
# Records a person's acknowledgement of one recorded Regression Risk
# (GitHub #771): appends `{risk, provenance, by, at[, note]}` to
# `.regression_acks` (append-only, one human entry per risk). `risk` is the
# fingerprint of the text the person reviewed (lib/regression-risk.sh), so an
# acknowledgement never covers a risk that changed afterwards. Only
# provenance `human` is accepted: there is no policy acknowledgement.
# Refuses an agent or fleetd-worker context (exit 4), like adr_accept. The
# only caller is regression_ack_record (lib/regression-risk.sh), which
# lib/regression-ack.sh and ticket-approve/approve.sh run. Exit 3 on a bad
# argument, 1 when no manifest exists yet.
set_ticket_regression_ack() {
  local tid="$1" risk="$2" provenance="$3" by="$4" note="${5:-}"
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; then
    echo "manifest-write: a regression-risk acknowledgement is a person's — refused in an agent or fleetd-worker context" >&2
    return 4
  fi
  if ! [[ "$risk" =~ ^[0-9a-f]{64}$ ]]; then
    echo "manifest-write: invalid risk fingerprint (expected 64 hex)" >&2
    return 3
  fi
  if [ "$provenance" != "human" ]; then
    echo "manifest-write: invalid regression-ack provenance '$provenance' (only human)" >&2
    return 3
  fi
  [ -n "$by" ] || {
    echo "manifest-write: by must be non-empty" >&2
    return 3
  }
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1
  _manifest_update "$manifest_path" \
    '(.regression_acks // []) as $l
     | .regression_acks = (if ($l | any(.risk == $r and .provenance == "human")) then $l
         else $l + [{risk: $r, provenance: $p, by: $b, at: $at}
           + (if $n == "" then {} else {note: $n} end)] end)' \
    --arg r "$risk" --arg p "$provenance" --arg b "$by" --arg n "$note" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# set_ticket_questions_unreleased <TID> <n>
# Records how many open [needs-human] questions fleetd has not seen a person
# release (control-recorded-facts slice 4b, design D3): the entry,
# reapprove and implement gates write it when they hold on
# CONTROL_OPEN_UNRELEASED, so approve.sh knows to ask about them on a ticket
# already approved. `n` is a non-negative integer; 0 removes the field.
# Callable from any context: the gate runs inside fleetd workers. A worker
# that lowers or clears it only delays the prompt by one hold pass (the gate
# writes it again); raising it only adds a prompt. Never a gate input.
# Exit 3 on a bad argument, 1 when no manifest exists yet or the write fails.
set_ticket_questions_unreleased() {
  local tid="$1" n="${2:-}"
  if ! [[ "$n" =~ ^[0-9]{1,9}$ ]]; then
    echo "manifest-write: questions_unreleased must be a non-negative integer" >&2
    return 3
  fi
  n=$((10#$n))
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1
  if [ "$n" -eq 0 ]; then
    _manifest_update "$manifest_path" 'del(.questions_unreleased)'
  else
    _manifest_update "$manifest_path" '.questions_unreleased = $n' --argjson n "$n"
  fi
}

# set_ticket_questions_ack <TID> <prefixes>
# Records the questions a person released with approve.sh (slice 4b, design
# D3 manifest path): `questions_ack` = {at, keys}, `keys` the 12-character
# lowercase hex key prefixes the person was shown (comma- or space-separated;
# an empty list is allowed and clears the gate's prompt), and removes
# `questions_unreleased` in the same write. fleetd releases only keys it had
# recorded before this write; a prefix that names none releases nothing.
# Refused (exit 4) in an agent or fleetd-worker context, like
# set_ticket_approved_plan. Exit 3 on a prefix that is not 12 lowercase hex,
# 1 when no manifest exists yet or the write fails.
set_ticket_questions_ack() {
  local tid="$1" list="${2:-}" k keys="[]"
  local -a _qa_items=()
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; then
    echo "manifest-write: a question release is a person's — refused in an agent or fleetd-worker context" >&2
    return 4
  fi
  IFS=$', \t\n' read -r -d '' -a _qa_items <<<"$list" || true
  for k in ${_qa_items[@]+"${_qa_items[@]}"}; do
    [ -n "$k" ] || continue
    if ! [[ "$k" =~ ^[0-9a-f]{12}$ ]]; then
      echo "manifest-write: invalid question key prefix (expected 12 lowercase hex)" >&2
      return 3
    fi
    keys=$(jq -c --arg k "$k" 'if index($k) then . else . + [$k] end' <<<"$keys") || return 1
  done
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1
  _manifest_update "$manifest_path" \
    '.questions_ack = {at: $at, keys: $k} | del(.questions_unreleased)' \
    --argjson k "$keys" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# set_ticket_last_reject <TID>
# Records that a person rejected the ticket's plan (slice 4b, design D3a
# manifest path): `last_reject` = {at}. Written only by reject.sh, after
# flow.sh human-reject and the approval clear, and only while a flag-on
# fleetd runs; fleetd resets the ticket's class from it when the change is
# first seen between worker brackets. Refused (exit 4) in an agent or
# fleetd-worker context. Exit 1 when no manifest exists yet or the write
# fails.
set_ticket_last_reject() {
  local tid="$1"
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || [ -n "${FLEET_WORKER_PID:-}" ] || [ -n "${FLEET_GENERATION:-}" ]; then
    echo "manifest-write: a rejection is a person's — refused in an agent or fleetd-worker context" >&2
    return 4
  fi
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1
  _manifest_update "$manifest_path" '.last_reject = {at: $at}' \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# set_ticket_transition <TID> <STAGE> <FLAGS_JSON> <PENDING_JSON>
# The transition executor's one write (tracker-flow-projection-cutover):
# `stage`, `flags` (sorted), `rev` (current + 1) and `pending_event` land in
# a single atomic write so no reader ever observes a stage that does not
# match its flags. FLAGS_JSON must be a JSON array of strings. PENDING_JSON
# is either a JSON object (the event about to be emitted) or an empty string
# to clear `pending_event`. No-op (exit 1) if no manifest exists yet —
# callers call ensure_ticket_manifest first.
#
# `rev` is read and bumped under the manifest lock, and the rev actually
# written is left in the global MANIFEST_TRANSITION_REV (review ARCH-4).
# flow.sh builds its idempotency key `{tid}:{rev}` from that value, never
# from a rev it read earlier: two overlapping transitions computing the same
# "current + 1" would otherwise share an idem key, and emit_event would drop
# the second one as a duplicate. It is a variable, not stdout, because
# flow.sh's stdout is its JSON result. Unset/empty on any failure.
set_ticket_transition() {
  MANIFEST_TRANSITION_REV=""
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$1" 2>/dev/null) || return 1
  _manifest_write_transition "$manifest_path" "$2" "$3" "${4:-}"
}

# clear_pending_event <TID> [EXPECTED_REV]
# Single atomic write removing `pending_event` once its emission has
# returned (tracker-flow-projection-cutover). With EXPECTED_REV, removes it
# only while the manifest's `rev` still equals EXPECTED_REV — the rev the
# emitted event was written with — so a clear can never remove a newer
# transition's pending event (exit 0 either way). No-op (exit 1) if no
# manifest exists yet.
clear_pending_event() {
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$1" 2>/dev/null) || return 1
  _manifest_drop_pending "$manifest_path" "${2:-}"
}

# set_epic_transition <EPIC> <STAGE> <FLAGS_JSON> <PENDING_JSON>
# Epic-manifest equivalent of set_ticket_transition (also sets
# MANIFEST_TRANSITION_REV).
set_epic_transition() {
  MANIFEST_TRANSITION_REV=""
  local manifest_path
  manifest_path=$(get_epic_manifest_path "$1" 2>/dev/null) || return 1
  _manifest_write_transition "$manifest_path" "$2" "$3" "${4:-}"
}

# clear_epic_pending_event <EPIC> [EXPECTED_REV]
clear_epic_pending_event() {
  local manifest_path
  manifest_path=$(get_epic_manifest_path "$1" 2>/dev/null) || return 1
  _manifest_drop_pending "$manifest_path" "${2:-}"
}

# _manifest_write_transition <manifest_path> <STAGE> <FLAGS_JSON> <PENDING_JSON>
# Shared body of set_ticket_transition/set_epic_transition.
_manifest_write_transition() {
  local manifest_path="$1" stage="$2" flags="$3" pending="${4:-}"
  # An empty stage means "leave stage as it currently is" — a trigger
  # declaring to:null on a ticket that has never had a stage set at all
  # (e.g. needs-info hand-applied to an ad-hoc ticket before appraise-start
  # ever ran) must not be forced to invent one. rev/flags/pending_event
  # still advance; only the stage field is conditionally skipped.
  if ! echo "$flags" | jq -es '.[] | type == "array"' >/dev/null 2>&1; then
    echo "manifest-write: flags must be a JSON array, got '$flags'" >&2
    return 3
  fi
  if [ -n "$pending" ] && ! echo "$pending" | jq -es '.[] | type == "object"' >/dev/null 2>&1; then
    echo "manifest-write: pending_event must be a JSON object, got '$pending'" >&2
    return 3
  fi
  [ -f "$manifest_path" ] || return 1

  local sorted_flags
  sorted_flags=$(echo "$flags" | jq -c 'sort') || return 1
  local stage_filter='.'
  [ -n "$stage" ] && stage_filter='.stage = $s'
  local pending_filter='del(.pending_event)'
  [ -n "$pending" ] && pending_filter='.pending_event = $pending'
  [ -n "$pending" ] || pending='null'

  _manifest_lock "$manifest_path" || return 1
  local current_rev content rc=0
  current_rev=$(_manifest_jq -r '.rev // 0' "$manifest_path" 2>/dev/null) || {
    if _manifest_refused $?; then
      _manifest_unlock
      return 1
    fi
    current_rev=0
  }
  [[ "$current_rev" =~ ^[0-9]+$ ]] || current_rev=0
  local next_rev=$((current_rev + 1))
  if content=$(_manifest_jq -c --arg s "$stage" --argjson flags "$sorted_flags" \
    --argjson rev "$next_rev" --argjson pending "$pending" \
    "$stage_filter"' | .flags = $flags | .rev = $rev | '"$pending_filter" \
    "$manifest_path") && [ -n "$content" ]; then
    _manifest_atomic_write "$manifest_path" "$content" || rc=$?
  else
    # Also a manifest file with no JSON in it (zero bytes after a crash): jq
    # prints nothing for it and exits 0. Nothing is written back.
    rc=1
  fi
  _manifest_unlock
  [ "$rc" -eq 0 ] && MANIFEST_TRANSITION_REV="$next_rev"
  return "$rc"
}

# _manifest_drop_pending <manifest_path> [EXPECTED_REV]
_manifest_drop_pending() {
  local manifest_path="$1" expected="${2:-}"
  [ -f "$manifest_path" ] || return 1
  if [ -n "$expected" ]; then
    [[ "$expected" =~ ^[0-9]+$ ]] || {
      echo "manifest-write: expected rev must be an integer, got '$expected'" >&2
      return 3
    }
    _manifest_update "$manifest_path" \
      'if ((.rev // 0) | tostring) == $rev then del(.pending_event) else . end' --arg rev "$expected"
  else
    _manifest_update "$manifest_path" 'del(.pending_event)'
  fi
}

# ── Manifest lock (blocking flock, FD 200) ──────────────────────────────────
# Every whole-file writer below serialises its read-modify-write on one
# per-manifest `{manifest_path}.lock` file (review ARCH-4; first introduced
# for the readiness writers by dor-readiness-gate-foundation). Without it a
# readiness re-scan overlapping a transition wrote back a stale stage/rev, or
# a transition wiped a fresh verdict, because each writer reads the file and
# writes the whole object back. The lock file sits beside the manifest, not
# in it: `_manifest_atomic_write` replaces the manifest's inode on every write.
#
# FD 200 is deliberately distinct from every flock FD already in use in this
# codebase (events.sh FD 7, board-cursor.sh/run-summary.sh FD 8,
# adr-store.sh/corrections-parse.sh/guidance-store.sh/verify-lock.sh/flow.sh
# FD 9) because flow.sh holds FD 9 open for its own ticket-flow lock for its
# entire process lifetime — reusing 9 here would silently steal and then
# close flow.sh's own lock the instant a manifest writer runs inside the same
# sourced shell.
#
# Re-entrant per shell. flock locks belong to an open file description, so a
# writer that re-opened the lock file while its caller already held it would
# wait on its own lock until the timeout, and its unlock would close the
# caller's FD. A nested `_manifest_lock` on the same manifest therefore only
# counts depth, and the lock is released when the depth returns to 0. A
# nested lock on a *different* manifest is refused (rc 1): FD 200 holds one
# lock at a time. No writer in this file calls another writer while holding
# the lock, so neither case arises today; the guard keeps a future one safe.
# Re-entrancy is per process (the holder's BASHPID is recorded): a subshell,
# `( writer ) &` or `$(writer)` alike, takes the lock afresh on a new open
# file description, so it waits while its parent holds the lock — a
# `$(writer)` called under a held lock therefore times out instead of
# writing concurrently. Nothing in this file does that.
_MANIFEST_LOCK_DEPTH=0
_MANIFEST_LOCK_HELD=""
_MANIFEST_LOCK_PID=""

# _manifest_lock <manifest_path>
_manifest_lock() {
  local lock_file="${1}.lock"
  # The hold belongs to the process that took it. A subshell copies the
  # depth counter but is another process: `( writer ) &` must take the lock
  # itself, never ride on a parent that may release it mid-write.
  if [ "${_MANIFEST_LOCK_PID:-}" != "${BASHPID:-$$}" ]; then
    _MANIFEST_LOCK_DEPTH=0
    _MANIFEST_LOCK_HELD=""
  fi
  if [ "${_MANIFEST_LOCK_DEPTH:-0}" -gt 0 ]; then
    if [ "$_MANIFEST_LOCK_HELD" = "$lock_file" ]; then
      _MANIFEST_LOCK_DEPTH=$((_MANIFEST_LOCK_DEPTH + 1))
      return 0
    fi
    echo "manifest-write: refusing to lock ${lock_file} while ${_MANIFEST_LOCK_HELD} is held" >&2
    return 1
  fi
  wz_mkdir "$(dirname "$lock_file")" 2>/dev/null || true
  if ! wz_open lock "$lock_file" || ! exec 200>"$_WZ_PATH"; then
    wz_close
    echo "manifest-write: failed to open lock file ${lock_file}" >&2
    return 1
  fi
  wz_close
  if ! flock -w "${MANIFEST_LOCK_TIMEOUT_SECS:-15}" 200; then
    echo "manifest-write: lock timeout acquiring manifest lock (${lock_file})" >&2
    { exec 200>&-; } 2>/dev/null || true
    return 1
  fi
  _MANIFEST_LOCK_HELD="$lock_file"
  _MANIFEST_LOCK_PID="${BASHPID:-$$}"
  _MANIFEST_LOCK_DEPTH=1
}

# _manifest_unlock — releases one level of _manifest_lock; closes FD 200
# (dropping the flock) only at depth 0.
_manifest_unlock() {
  # A depth inherited from a parent process is not ours to release.
  [ "${_MANIFEST_LOCK_PID:-}" = "${BASHPID:-$$}" ] || return 0
  [ "${_MANIFEST_LOCK_DEPTH:-0}" -gt 0 ] || return 0
  _MANIFEST_LOCK_DEPTH=$((_MANIFEST_LOCK_DEPTH - 1))
  [ "$_MANIFEST_LOCK_DEPTH" -eq 0 ] || return 0
  _MANIFEST_LOCK_HELD=""
  _MANIFEST_LOCK_PID=""
  # The group scopes 2>/dev/null to the close. A bare `exec 200>&- 2>/dev/null`
  # would also redirect the caller shell's own stderr to /dev/null for good.
  { exec 200>&-; } 2>/dev/null || true
}

# _manifest_update <manifest_path> <jq_filter> [jq args...]
# The shared locked read-modify-write: under the manifest lock, runs jq with
# the given filter and args over the current file and writes the result back
# atomically. Returns 1 when the manifest is missing, jq fails or the write
# fails; the file is left untouched on any failure.
_manifest_update() {
  local manifest_path="$1" filter="$2"
  shift 2
  _manifest_lock "$manifest_path" || return 1
  local content rc=0
  if [ ! -f "$manifest_path" ]; then
    rc=1
  elif content=$(_manifest_jq -c "$@" "$filter" "$manifest_path"); then
    _manifest_atomic_write "$manifest_path" "$content" || rc=$?
  else
    rc=1
  fi
  _manifest_unlock
  return "$rc"
}

# Which codes of a `ready` object still count after its waivers: every code
# of `missing` that is no key of `waived`. The key `*` is the legacy waiver
# manifest-backfill.sh writes for a ticket that predates the readiness gate;
# it waives every code but BODY_DRIFT and BODY_UNVERIFIED, which are never
# waivable (waive_ticket_readiness_code), and FLAG_NEEDS_INFO, which is a
# person's hold (the live needs-info flag): the wildcard never makes a hold
# easier to pass. Only seed_ticket_legacy_readiness writes the key, for a
# ticket with no `ready` object yet. A jq definition, put in front of
# each status rule below and used as is by dor-semantic.sh, which sources
# this file. ticket-planner's readers hold the same line
# (planner-refinement.sh, planner-stop-describe.sh);
# lib/tests/fixtures/readiness-waiver/table.tsv is run through every copy.
_MANIFEST_JQ_UNWAIVED='def unwaived: ((.waived // {}) | keys) as $w | (.missing // []) as $m | if ($w | index("*")) != null then [$m[] | select(. == "BODY_DRIFT" or . == "BODY_UNVERIFIED" or . == "FLAG_NEEDS_INFO")] else $m - $w end;'

# set_ticket_readiness <TID> <status|ready|not-ready> <missing_json> <advisory_json> [<extras_json>]
# Writes a freshly computed readiness verdict (ticket-local-manifest spec).
# Deliberately takes no `waived` argument: it always reads the manifest's
# current `ready.waived` (defaulting to `{}` if absent), writes it back
# verbatim alongside the fresh `missing`/`advisory`/`checked_at`, and
# recomputes `status` itself as `ready` iff every code in the new `missing`
# list is a key of that *preserved* `waived` map — the caller's own `status`
# argument is validated but never trusted, since it was computed with no
# knowledge of any waiver. It is structurally impossible for a re-scan to
# clear a waiver because this function never receives one (design.md
# Decision 2, revised 2026-09-27 — the original draft's single `[waived_json]`
# parameter let a re-scan silently clobber an operator's waiver). Serializes
# under the manifest lock with waive_ticket_readiness_code so the two
# writers cannot lose one another's update. No-op (exit 1) if no manifest
# exists yet — callers call ensure_ticket_manifest first.
#
# `extras_json` (dor-quality-score design.md Decision 8) is optional and, when
# given, MUST be a JSON object whose keys are limited to `score`, `dimensions`,
# `gaps`, `body_hash`, `section_hashes`, `unit_hashes` (objects — dor-check.sh's
# _dor_section_hashes/_dor_unit_hashes) and `check_profile` (a string, e.g.
# `planner-strict` — planner-refinement-convergence D9) — any other key, or a
# wrongly typed one, is rejected with exit 3 and the manifest is left
# untouched. Extras omitted from the call are absent from the written
# `ready` object, so a fresh verdict never carries a previous verdict's score
# or hash. A 4-arg call (no extras) writes exactly the pre-existing fields,
# unchanged.
#
# Semantic preserve/stale (dor-semantic-evaluator design.md Decision 9): when
# the manifest's existing `ready.semantic` is present, this rewrite either
# carries it forward untouched (extras.body_hash equals semantic.body_hash —
# every prior `SEMANTIC_*` code in `missing` survives too) or invalidates it
# (any other case, including no fresh hash to compare) by stamping
# `semantic.stale: true` and replacing every prior `SEMANTIC_*` code with the
# single code `SEMANTIC_STALE`. `semantic` is never an allowed extras key —
# only `set_ticket_semantic` writes it fresh.
#
# Section-scoped staleness (planner-refinement-convergence D4) refines the
# "any other case" branch. When the hash changed, the verdict is fresh (not
# already stale, computed on the previously checked body) and both the stored
# `ready.section_hashes` and extras.section_hashes are present, the changed
# headings are computed (`#n` repeat suffixes stripped). The verdict is
# REBASED — kept with its `SEMANTIC_*` codes, `semantic.body_hash` moved to
# the new hash, `semantic.rebased_from` set to the old one — when every
# changed heading is in DOR_SEMANTIC_INERT_SECTIONS (`|`-separated, default
# `Related Tickets`), no finding is anchored in a changed heading (a verified
# finding with no `unit`/`units` counts as anchored everywhere), and
# `ready.demoted` is empty. Otherwise it goes stale as before and records
# `semantic.changed_sections` (merged with an earlier list when it was
# already stale; dropped when an already-stale verdict had none — a full
# rescan stays a full rescan). Without hashes on either side the old rule
# applies unchanged.
#
# `ready.lineage` is never written here: it is copied forward verbatim, except
# that a rebase moves its `body_hash`/`section_hashes`/`units` onto the new
# body. A rebase never changes `lineage.round`. Only set_ticket_lineage
# writes it.
#
# `ready.demoted` (planner-refinement-convergence D5, written only by
# set_ticket_demotions) is kept entry by entry while the entry's `body_hash`
# equals extras.body_hash, and each kept code is re-applied: removed from the
# fresh `missing` and appended to `advisory` (when the check still reports
# it). An entry for any other hash — or every entry, on a call with no
# body_hash — is dropped, so an edited body blocks on the code again.
set_ticket_readiness() {
  local tid="$1" status="$2" missing="${3:-[]}" advisory="${4:-[]}" extras="${5:-}"
  case "$status" in
  ready | not-ready) ;;
  *)
    echo "manifest-write: invalid readiness status '$status' (expected ready|not-ready)" >&2
    return 3
    ;;
  esac
  if ! echo "$missing" | jq -es '.[] | type == "array"' >/dev/null 2>&1; then
    echo "manifest-write: missing must be a JSON array, got '$missing'" >&2
    return 3
  fi
  if ! echo "$advisory" | jq -es '.[] | type == "array"' >/dev/null 2>&1; then
    echo "manifest-write: advisory must be a JSON array, got '$advisory'" >&2
    return 3
  fi
  if [ -n "$extras" ]; then
    if ! echo "$extras" | jq -es '.[] | type == "object"' >/dev/null 2>&1; then
      echo "manifest-write: extras must be a JSON object, got '$extras'" >&2
      return 3
    fi
    local _bad_keys
    _bad_keys=$(echo "$extras" | jq -r '[keys[] | select(. as $k | ["score","dimensions","gaps","body_hash","section_hashes","unit_hashes","check_profile"] | index($k) == null)] | join(",")' 2>/dev/null)
    if [ -n "$_bad_keys" ]; then
      echo "manifest-write: extras contains unknown key(s) '$_bad_keys' (allowed: score, dimensions, gaps, body_hash, section_hashes, unit_hashes, check_profile)" >&2
      return 3
    fi
    if ! echo "$extras" | jq -e '((.section_hashes // {}) | type == "object")
        and ((.unit_hashes // {}) | type == "object")
        and ((.check_profile // "") | type == "string")' >/dev/null 2>&1; then
      echo "manifest-write: extras section_hashes/unit_hashes must be objects and check_profile a string" >&2
      return 3
    fi
  else
    extras='{}'
  fi

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_lock "$manifest_path" || return 1

  local waived
  waived=$(_manifest_jq -c '.ready.waived // {}' "$manifest_path" 2>/dev/null) || {
    if _manifest_refused $?; then
      _manifest_unlock
      return 1
    fi
    waived='{}'
  }
  [ -n "$waived" ] || waived='{}'

  local content write_rc
  content=$(_manifest_jq -c \
    --argjson missing "$missing" --argjson advisory "$advisory" --argjson waived "$waived" \
    --argjson extras "$extras" \
    --arg inert "${DOR_SEMANTIC_INERT_SECTIONS-Related Tickets}" \
    --arg checked_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$_MANIFEST_JQ_UNWAIVED"'(.ready) as $old_ready
     | ($old_ready.semantic // null) as $old_semantic
     | ($old_ready.lineage // null) as $old_lineage
     | ($old_ready.missing // []) as $old_missing
     | ($extras.body_hash // null) as $new_hash
     | ($old_ready.section_hashes // null) as $old_sec
     | ($extras.section_hashes // null) as $new_sec
     | ($inert | split("|") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) as $inert_list
     # Section-scoped staleness (planner-refinement-convergence D4). The
     # stored section_hashes describe the semantic verdict body only while
     # that verdict is fresh and was computed on the last checked body.
     | (if ($old_sec | type) == "object" and ($new_sec | type) == "object" then
          [(($old_sec | keys) + ($new_sec | keys) | unique)[]
           | select($old_sec[.] != $new_sec[.])]
        else null end) as $changed
     | ($changed // [] | map(sub("#[0-9]+$"; "")) | unique) as $changed_heads
     # A finding anchored in a changed heading blocks the rebase. A verified
     # finding with no recorded anchor (a verdict predating units) might be
     # anchored anywhere, so it blocks too.
     | ([($old_semantic.findings // [])[], ($old_lineage.findings // [])[]
         | select(.verified != false)
         | if ((.unit // null) == null) and (((.units // []) | length) == 0) then "*"
           else ((.unit // empty), (.units // [])[]) end
         | if . == "*" then . else (sub("/ac:.*$"; "") | sub("#[0-9]+$"; "")) end]
        | unique) as $anchor_heads
     | (if $old_semantic == null then
          {semantic: null, extra_missing: [], rebased: false}
        elif ($new_hash != null) and ($new_hash == ($old_semantic.body_hash // null)) then
          {semantic: $old_semantic, extra_missing: [$old_missing[] | select(startswith("SEMANTIC_"))], rebased: false}
        elif ($new_hash != null) and ($changed != null)
             and (($old_semantic.stale // false) | not)
             and (($old_ready.body_hash // null) == ($old_semantic.body_hash // null))
             and ($changed_heads | all(. as $h | $inert_list | index($h) != null))
             and ([$changed_heads[] | . as $h | select(($anchor_heads | index($h) != null) or ($anchor_heads | index("*") != null))] | length == 0)
             and ((($old_ready.demoted // {}) | length) == 0) then
          {semantic: ($old_semantic + {body_hash: $new_hash, rebased_from: $old_semantic.body_hash}),
           extra_missing: [$old_missing[] | select(startswith("SEMANTIC_"))], rebased: true}
        elif $changed != null then
          # Scoped rescan hint. An already-stale verdict accumulates its
          # earlier changed_sections (they changed relative to the verdict
          # body too); one stale without a list keeps a full rescan.
          (if ($old_semantic.stale // false) then
             (if $old_semantic | has("changed_sections") then ($old_semantic.changed_sections + $changed_heads | unique) else null end)
           else $changed_heads end) as $cs
          | {semantic: (($old_semantic | del(.changed_sections)) + {stale: true}
                        + (if $cs != null then {changed_sections: $cs} else {} end)),
             extra_missing: ["SEMANTIC_STALE"], rebased: false}
        else
          {semantic: (($old_semantic | del(.changed_sections)) + {stale: true}), extra_missing: ["SEMANTIC_STALE"], rebased: false}
        end) as $sem
     # ready.lineage is written only by set_ticket_lineage; it is copied
     # forward on every rewrite. A rebase moves its hashes onto the new body
     # and never touches its round.
     | (if $old_lineage == null then null
        elif $sem.rebased then
          ($old_lineage + {body_hash: $new_hash, section_hashes: $new_sec}
           + (if ($extras.unit_hashes // null) != null then {units: $extras.unit_hashes} else {} end))
        else $old_lineage end) as $lineage
     # Audit demotions (D5) are bound to the body hash: an entry is kept
     # only while its body_hash equals the fresh one (a call with no fresh
     # hash keeps none), and each kept code is moved from missing to
     # advisory again. With no demotions this is the identity.
     | (($old_ready.demoted // {}) | with_entries(select($new_hash != null and .value.body_hash == $new_hash))) as $demoted
     | ($demoted | keys) as $dem_codes
     | ($missing + $sem.extra_missing | unique) as $all_missing
     | ($all_missing - $dem_codes) as $full_missing
     | ($advisory + [$all_missing[] | select(. as $c | ($dem_codes | index($c)) != null and ($advisory | index($c)) == null)]) as $full_advisory
     | .ready = ({
         status: (if ({missing: $full_missing, waived: $waived} | unwaived) == [] then "ready" else "not-ready" end),
         checked_at: $checked_at, missing: $full_missing, advisory: $full_advisory, waived: $waived
       } + $extras
       + (if $sem.semantic != null then {semantic: $sem.semantic} else {} end)
       + (if $lineage != null then {lineage: $lineage} else {} end)
       + (if ($dem_codes | length) > 0 then {demoted: $demoted} else {} end)
       # A harness error (seam-gate-safety D4) describes the semantic verdict:
       # it survives only while that verdict is carried forward unstaled.
       + (if ($old_ready.harness_error // null) != null and $sem.semantic != null
             and (($sem.semantic.stale // false) | not)
          then {harness_error: $old_ready.harness_error} else {} end))' \
    "$manifest_path") || {
    _manifest_unlock
    return 1
  }
  write_rc=0
  _manifest_atomic_write "$manifest_path" "$content" || write_rc=$?
  _manifest_unlock
  return "$write_rc"
}

# seed_ticket_legacy_readiness <TID>
# manifest-backfill.sh's one write for a planned ticket that predates the
# readiness gate: `ready` = ready, nothing missing, and the legacy waiver
# `*` (by `legacy-backfill`). The only writer of the key `*`. It takes no
# code, name or reason, and it refuses (rc 3, nothing written) a manifest
# that already has a `ready` object, checked under the manifest lock: a
# ticket that was ever scanned or seeded cannot get the wildcard through
# any function of this file. rc 1: no manifest, or the write failed.
# This stops a mistaken call. A caller that runs the libs can still seed a
# manifest that has no `ready` object yet (the backfill is told apart only
# by the function it calls), and a process that writes the manifest file
# itself is not stopped.
seed_ticket_legacy_readiness() {
  local tid="$1"
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_lock "$manifest_path" || return 1

  local has_ready
  has_ready=$(_manifest_jq -r 'if (.ready // null) == null then "no" else "yes" end' "$manifest_path" 2>/dev/null) || has_ready=""
  if [ "$has_ready" != "no" ]; then
    _manifest_unlock
    if [ "$has_ready" = "yes" ]; then
      echo "manifest-write: ticket $tid already has a readiness record — the legacy waiver is only for a ticket that has none" >&2
      return 3
    fi
    return 1
  fi

  local content write_rc
  content=$(_manifest_jq -c --arg checked_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.ready = {status: "ready", checked_at: $checked_at, missing: [], advisory: [],
       waived: {"*": {by: "legacy-backfill", reason: "migration-granted: ticket predates the DoR readiness gate"}}}' \
    "$manifest_path") || {
    _manifest_unlock
    return 1
  }
  write_rc=0
  _manifest_atomic_write "$manifest_path" "$content" || write_rc=$?
  _manifest_unlock
  return "$write_rc"
}

# waive_ticket_readiness_code <TID> <CODE> <by> <reason>
# The only writer that adds a named code to `ready.waived`. Merges one waiver in and
# recomputes `status` from the manifest's own current `ready.missing` against
# the updated waiver set — never touches `missing`, `advisory`, or any other
# code's waiver. Serializes under the same manifest lock as
# set_ticket_readiness. No-op (exit 1) if no manifest exists yet.
# FLAG_NEEDS_INFO is a person's hold, so only a person at a terminal may waive
# it: anyone else gets rc 4 and nothing is written (human-terminal.sh, which
# also says what that check does not stop). The waiver changes the stored
# status only. The entry gate and dispatch read the live flag, which
# `needs-info-resolved` clears.
waive_ticket_readiness_code() {
  local tid="$1" code="$2" by="$3" reason="${4:-}"
  [ -n "$code" ] || {
    echo "manifest-write: code must be non-empty" >&2
    return 3
  }
  [ -n "$by" ] || {
    echo "manifest-write: by must be non-empty" >&2
    return 3
  }
  # BODY_DRIFT and BODY_UNVERIFIED are not waivable (planner-refinement-
  # convergence D6): they say the body itself is in doubt, and the fix is
  # `/ticket-planner resume <INIT> --refresh-bodies`, never a waiver.
  # The key `*` waives nearly every code at once, so no caller of this
  # function may write it: it is the backfill's, through
  # seed_ticket_legacy_readiness.
  case "$code" in
  "*")
    echo "manifest-write: '*' cannot be waived here — a waiver names one code (only the legacy backfill writes the wildcard, for a ticket with no readiness record yet)" >&2
    return 3
    ;;
  BODY_DRIFT | BODY_UNVERIFIED)
    echo "manifest-write: $code cannot be waived — refresh the body instead (/ticket-planner resume <INIT> --refresh-bodies)" >&2
    return 3
    ;;
  FLAG_NEEDS_INFO)
    if ! declare -f human_terminal_require >/dev/null 2>&1; then
      # shellcheck source=human-terminal.sh
      source "$_MANIFEST_WRITE_LIB_DIR/human-terminal.sh" 2>/dev/null || {
        echo "manifest-write: human-terminal.sh not found, so a person cannot be confirmed; $code not waived" >&2
        return 4
      }
    fi
    human_terminal_require "manifest-write" "waive $code for $tid" || return 4
    ;;
  esac

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_lock "$manifest_path" || return 1

  local content write_rc
  content=$(_manifest_jq -c \
    --arg code "$code" --arg by "$by" --arg reason "$reason" \
    "$_MANIFEST_JQ_UNWAIVED"'.ready.waived = ((.ready.waived // {}) + {($code): {by: $by, reason: $reason}})
     | .ready.status = (if (.ready | unwaived) == [] then "ready" else "not-ready" end)' \
    "$manifest_path") || {
    _manifest_unlock
    return 1
  }
  write_rc=0
  _manifest_atomic_write "$manifest_path" "$content" || write_rc=$?
  _manifest_unlock
  return "$write_rc"
}

# dor_semantic_blocking_codes <semantic_json>
# Prints the JSON array (sorted, unique) of `SEMANTIC_*` codes a semantic
# verdict puts into ready.missing — steps 2–4 of set_ticket_semantic below:
# SEMANTIC_UNAVAILABLE when .unavailable is true, SEMANTIC_UNVERIFIED once
# when a finding whose code_class is not "advisory" has verified:false or
# .unverified_gaps is non-empty (an advisory-class finding with an unverified
# quote is only that finding's own problem, seam-gate-safety D4). code_class
# is the code's class when dor_semantic_findings judged it, never the
# severity after a demotion; a finding without it counts as blocking. And
# SEMANTIC_<DIMENSION_UPPER> per finding whose severity is "blocking". Pure:
# no manifest read or write. Extracted (planner-draft-readiness D3) so a
# draft verdict on disk is judged by the same jq that judges a ticket. It
# lives here, not in dor-semantic.sh, because set_ticket_semantic calls it
# and this file does not source dor-semantic.sh. Exit 1 on a non-object.
dor_semantic_blocking_codes() {
  local semantic_json="$1"
  echo "$semantic_json" | jq -c 'if type != "object" then error("not an object") else . end
     | (.unavailable == true) as $unavailable
     | (([.findings[]? | select(.verified == false and .code_class != "advisory")] | length > 0)
        or ((.unverified_gaps // []) | length > 0)) as $has_unverified
     | ([.findings[]? | select(.severity == "blocking")
         | ("SEMANTIC_" + (.dimension | ascii_upcase))]) as $blocking_codes
     | ((if $unavailable then ["SEMANTIC_UNAVAILABLE"] else [] end)
        + (if $has_unverified then ["SEMANTIC_UNVERIFIED"] else [] end)
        + $blocking_codes | unique)' 2>/dev/null || return 1
}

# set_ticket_semantic <TID> <semantic_json>
# The third writer of `ready` (dor-semantic-evaluator design.md Decision 8),
# modelled on waive_ticket_readiness_code. Requires an existing `ready`
# object — exit 3, nothing written, when absent. Under the same readiness
# lock as set_ticket_readiness/waive_ticket_readiness_code:
#
#   1. remove every `SEMANTIC_`-prefixed element from ready.missing;
#   2. append `SEMANTIC_UNAVAILABLE` when semantic_json.unavailable is true;
#   3. append `SEMANTIC_UNVERIFIED` once when any finding whose code_class is
#      not "advisory" has verified:false, or when semantic_json.unverified_gaps is non-empty (a gap marked
#      "finding" with no matching finding in that dimension — dor_semantic_
#      apply's own structural check, which has no single finding to mark);
#   4. append `SEMANTIC_<DIMENSION_UPPER>` for each finding whose
#      severity is "blocking" (severity is decided by the caller —
#      dor-semantic.sh's dor_semantic_apply — never by this function);
#   5. de-duplicate, set ready.semantic to semantic_json verbatim, recompute
#      ready.status from the new missing minus the keys of the *existing*
#      waived map;
#   6. drop ready.harness_error: a fresh verdict replaces the record of the
#      evaluator failing (the caller re-records it after an `unavailable`
#      verdict, set_ticket_harness_error).
#
# checked_at, advisory, waived, score, dimensions, gaps, body_hash and
# lineage are never touched — checked_at stays because fleet-controller's
# D-18 detector reads it as the not-ready-since clock.
set_ticket_semantic() {
  local tid="$1" semantic_json="$2"

  if ! echo "$semantic_json" | jq -es '.[] | type == "object"' >/dev/null 2>&1; then
    echo "manifest-write: semantic_json must be a JSON object, got '$semantic_json'" >&2
    return 3
  fi

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  local new_semantic_codes
  new_semantic_codes=$(dor_semantic_blocking_codes "$semantic_json") || return 1

  _manifest_lock "$manifest_path" || return 1

  if ! _manifest_jq -es '.[] | (.ready // null) != null' "$manifest_path" >/dev/null 2>&1; then
    _manifest_unlock
    echo "manifest-write: ticket $tid has no ready object — set_ticket_readiness must run first" >&2
    return 3
  fi

  local content write_rc
  content=$(_manifest_jq -c \
    --argjson semantic "$semantic_json" \
    --argjson new_semantic_codes "$new_semantic_codes" \
    "$_MANIFEST_JQ_UNWAIVED"'.ready.missing = (((.ready.missing // []) | map(select(startswith("SEMANTIC_") | not)))
                          + $new_semantic_codes | unique)
     | .ready.semantic = $semantic
     | del(.ready.harness_error)
     | .ready.status = (if (.ready | unwaived) == [] then "ready" else "not-ready" end)' \
    "$manifest_path") || {
    _manifest_unlock
    return 1
  }
  write_rc=0
  _manifest_atomic_write "$manifest_path" "$content" || write_rc=$?
  _manifest_unlock
  return "$write_rc"
}

# set_ticket_harness_error <TID> <harness_json|null>
# The writer of `ready.harness_error` (seam-gate-safety D4): the semantic
# evaluator could not judge the ticket (no usable result after its attempts,
# or quoted evidence that does not verify). An object records it, `null`
# removes it. Requires an existing `ready` object (exit 3, nothing written).
# Touches nothing else: never `missing`, never `status`, so the ticket stays
# exactly as not-ready as its codes make it — the field explains the codes,
# it never replaces them. set_ticket_semantic drops it; set_ticket_readiness
# carries it only while the semantic verdict is carried unstaled.
set_ticket_harness_error() {
  local tid="$1" harness_json="$2"

  if ! echo "$harness_json" | jq -es '.[] | type == "object" or type == "null"' >/dev/null 2>&1; then
    echo "manifest-write: harness_json must be a JSON object or null, got '$harness_json'" >&2
    return 3
  fi

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_lock "$manifest_path" || return 1

  if ! _manifest_jq -es '.[] | (.ready // null) != null' "$manifest_path" >/dev/null 2>&1; then
    _manifest_unlock
    echo "manifest-write: ticket $tid has no ready object — set_ticket_readiness must run first" >&2
    return 3
  fi

  local content write_rc
  content=$(_manifest_jq -c --argjson h "$harness_json" \
    'if $h == null then del(.ready.harness_error) else .ready.harness_error = $h end' "$manifest_path") || {
    _manifest_unlock
    return 1
  }
  write_rc=0
  _manifest_atomic_write "$manifest_path" "$content" || write_rc=$?
  _manifest_unlock
  return "$write_rc"
}

# set_ticket_lineage <TID> <lineage_json>
# The writer of `ready.lineage` (planner-refinement-convergence D9) — the
# per-ticket round counter and finding history Refinement converges on:
# `{round, evaluator, body_hash, section_hashes, units, findings, resolved,
# first_audit, policy}`. Called only by dor-semantic.sh (dor_semantic_apply,
# dor_semantic_migrate_v2). Requires an existing `ready` object (exit 3,
# nothing written, when absent — same as set_ticket_semantic). Replaces
# `ready.lineage` wholesale under the manifest lock and touches nothing else:
# not `missing`, not `status`, not `semantic`. set_ticket_semantic never
# touches lineage and set_ticket_readiness copies it forward, so a fresh
# `unavailable` verdict (planner_refinement_unavailable) keeps the rounds.
set_ticket_lineage() {
  local tid="$1" lineage_json="$2"

  if ! echo "$lineage_json" | jq -es '.[] | type == "object"' >/dev/null 2>&1; then
    echo "manifest-write: lineage_json must be a JSON object, got '$lineage_json'" >&2
    return 3
  fi

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_lock "$manifest_path" || return 1

  if ! _manifest_jq -es '.[] | (.ready // null) != null' "$manifest_path" >/dev/null 2>&1; then
    _manifest_unlock
    echo "manifest-write: ticket $tid has no ready object — set_ticket_readiness must run first" >&2
    return 3
  fi

  local content write_rc
  content=$(_manifest_jq -c --argjson lineage "$lineage_json" '.ready.lineage = $lineage' "$manifest_path") || {
    _manifest_unlock
    return 1
  }
  write_rc=0
  _manifest_atomic_write "$manifest_path" "$content" || write_rc=$?
  _manifest_unlock
  return "$write_rc"
}

# set_ticket_demotions <TID> <demotions_json>
# The only writer of `ready.demoted` (planner-refinement-convergence D5).
# <demotions_json> is an object `{CODE: {by, reason, quote, body_hash,
# evaluator}}`; `by` and `body_hash` are required strings. Under the
# manifest lock it merges the entries into `ready.demoted`, moves each code
# from `missing` to `advisory` (appended once, only when it was in
# `missing`) and recomputes `status` against the existing waivers. Exit 3,
# nothing written, when the argument is malformed, when there is no `ready`
# object, when an entry's `body_hash` is not the verdict's own
# `ready.body_hash` (a demotion binds to the body it was judged on), or when
# a code is `SEMANTIC_*` (set_ticket_semantic re-derives those) or `BODY_*`
# (never demotable). Exit 1 when no manifest exists. dor-semantic.sh's
# dor_audit_demote is the caller; the set_ticket_readiness rewrite keeps an
# entry only while the body hash is unchanged.
set_ticket_demotions() {
  local tid="$1" demotions_json="$2"

  if ! echo "$demotions_json" | jq -es '.[] | type == "object" and length > 0
      and all(.[]; type == "object"
        and ((.by // "") | type == "string" and length > 0)
        and ((.body_hash // "") | type == "string" and length > 0))' >/dev/null 2>&1; then
    echo "manifest-write: demotions_json must be a non-empty object of {by, reason, quote, body_hash, evaluator} entries, got '$demotions_json'" >&2
    return 3
  fi
  local _bad
  _bad=$(echo "$demotions_json" | jq -r '[keys[] | select(startswith("SEMANTIC_") or startswith("BODY_"))] | join(",")')
  if [ -n "$_bad" ]; then
    echo "manifest-write: code(s) '$_bad' can never be demoted" >&2
    return 3
  fi

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_lock "$manifest_path" || return 1

  if ! _manifest_jq -es '.[] | (.ready // null) != null' "$manifest_path" >/dev/null 2>&1; then
    _manifest_unlock
    echo "manifest-write: ticket $tid has no ready object — set_ticket_readiness must run first" >&2
    return 3
  fi
  if ! _manifest_jq -e --argjson d "$demotions_json" \
    '(.ready.body_hash // null) as $h | $h != null and all($d[]; .body_hash == $h)' \
    "$manifest_path" >/dev/null 2>&1; then
    _manifest_unlock
    echo "manifest-write: ticket $tid demotion body_hash does not match ready.body_hash" >&2
    return 3
  fi

  local content write_rc
  content=$(_manifest_jq -c --argjson d "$demotions_json" \
    "$_MANIFEST_JQ_UNWAIVED"'($d | keys) as $codes
     | (.ready.missing // []) as $m
     | .ready.demoted = ((.ready.demoted // {}) + $d)
     | .ready.advisory = ((.ready.advisory // [])
         + [$codes[] | select(. as $c | ($m | index($c)) != null)]
         | reduce .[] as $c ([]; if index($c) == null then . + [$c] else . end))
     | .ready.missing = ($m - $codes)
     | .ready.status = (if (.ready | unwaived) == [] then "ready" else "not-ready" end)' \
    "$manifest_path") || {
    _manifest_unlock
    return 1
  }
  write_rc=0
  _manifest_atomic_write "$manifest_path" "$content" || write_rc=$?
  _manifest_unlock
  return "$write_rc"
}

# add_ticket_blocked_by <TID> <BLOCKER>
# Appends BLOCKER to the ticket manifest's blocked_by[] if not already
# present. Idempotent. Modelled on add_epic_manifest_child. No-op (exit 1)
# if no manifest exists yet.
add_ticket_blocked_by() {
  local tid="$1" blocker="$2"
  [[ "$blocker" =~ $_MANIFEST_ID_RE ]] || return 3

  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1

  _manifest_update "$manifest_path" '.blocked_by = ((.blocked_by // []) + [$blocker] | unique)' \
    --arg blocker "$blocker"
}

# set_ticket_env_carry <TID> <branch> <carry_json>
# The one writer of an environment ticket's fields (environment-branches,
# design contract section 6): `env: <branch>` and `env_carry: <carry_json>`.
# <carry_json> is an object {source, repo, work, pr, commits}: `source` a
# ticket id, `repo` a lower-case repo slug, `work` a branch name, `pr`
# `<owner/repo>#<n>`, `commits` a non-empty array of {sha (40 hex),
# subject (a string)}. Exit 3, nothing written, when an argument is
# malformed; exit 1 when the ticket has no manifest. lib/env-tickets.sh is
# the caller; resolve_branch_context reads `env`, lib/env-carry.sh reads
# `env_carry`.
set_ticket_env_carry() {
  local tid="$1" branch="$2" carry="$3"
  if ! [[ "$branch" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || [[ "$branch" == *..* ]] ||
    [[ "$branch" == *//* ]] || [[ "$branch" == */ ]] || [[ "$branch" == *.lock ]]; then
    echo "manifest-write: invalid environment branch '$branch'" >&2
    return 3
  fi
  if ! jq -es '.[] | type == "object"
      and (.source | type == "string" and test("^[A-Za-z0-9][-A-Za-z0-9]*$"))
      and (.repo | type == "string" and test("^[a-z0-9][a-z0-9._-]*$"))
      and (.work | type == "string" and . != "")
      and (.pr | type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+$"))
      and (.commits | type == "array" and length != 0
        and all(.[]; type == "object" and (.sha | type == "string" and test("^[0-9a-f]{40}$"))
          and (.subject | type == "string")))' <<<"$carry" >/dev/null 2>&1; then
    echo "manifest-write: carry_json is not an environment carry object" >&2
    return 3
  fi
  local manifest_path
  manifest_path=$(get_ticket_manifest_path "$tid" 2>/dev/null) || return 1
  [ -f "$manifest_path" ] || return 1
  _manifest_update "$manifest_path" '.env = $env | .env_carry = $carry' \
    --arg env "$branch" --argjson carry "$carry"
}

# ── Self-test mode ────────────────────────────────────────────────────────

if [ "${1:-}" = "--self-test" ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "Running self-tests..."
  tmp=$(mktemp -d)
  export REPOS_ROOT="$tmp"

  write_ticket_manifest "TEST-1" "INIT-1" "bug" '["TEST-0"]'
  [ "$(get_ticket_manifest_field TEST-1 type)" = "bug" ] && echo "✓ write_ticket_manifest" || echo "✗ write_ticket_manifest"
  [ -f "$tmp/.ticket-auto/initiatives/_index/TEST-1.initiative" ] && echo "✓ initiative index written" || echo "✗ initiative index missing"

  write_epic_manifest "INIT-1" "epic/init-1" "epic" "manual" '[]'
  [ "$(get_epic_manifest_field INIT-1 branch)" = "epic/init-1" ] && echo "✓ write_epic_manifest" || echo "✗ write_epic_manifest"

  add_epic_manifest_child "INIT-1" "TEST-1"
  add_epic_manifest_child "INIT-1" "TEST-1"
  children=$(get_epic_manifest_field INIT-1 children)
  [ "$(echo "$children" | jq 'length')" = "1" ] && echo "✓ add_epic_manifest_child idempotent" || echo "✗ add_epic_manifest_child should be idempotent"

  stamp_ticket_dispatch "TEST-1"
  [ "$(get_ticket_manifest_field TEST-1 dispatch)" = "true" ] && echo "✓ stamp_ticket_dispatch" || echo "✗ stamp_ticket_dispatch"

  write_ticket_outcome_label "TEST-1" "Smooth"
  [ "$(get_ticket_manifest_field TEST-1 outcome_label)" = "Smooth" ] && echo "✓ write_ticket_outcome_label" || echo "✗ write_ticket_outcome_label"

  write_ticket_outcome_label "TEST-1" "Bogus" 2>/dev/null
  [ "$?" = "3" ] && echo "✓ invalid outcome_label rejected" || echo "✗ invalid outcome_label should be rejected"

  set_ticket_approval "TEST-1" "true" "human"
  [ "$(get_ticket_manifest_field TEST-1 approved)" = "true" ] && [ "$(get_ticket_manifest_field TEST-1 approval_provenance)" = "human" ] && echo "✓ set_ticket_approval true" || echo "✗ set_ticket_approval true"

  set_ticket_approval "TEST-1" "false"
  approved_after_clear=$(get_ticket_manifest_field TEST-1 approved)
  [ -z "$approved_after_clear" ] && echo "✓ set_ticket_approval clear" || echo "✗ set_ticket_approval clear should remove field"

  set_ticket_stage "TEST-1" "Ready"
  [ "$(get_ticket_manifest_field TEST-1 stage)" = "Ready" ] && echo "✓ set_ticket_stage" || echo "✗ set_ticket_stage"

  set_epic_stage "INIT-1" "Review"
  [ "$(get_epic_manifest_field INIT-1 stage)" = "Review" ] && echo "✓ set_epic_stage" || echo "✗ set_epic_stage"

  ensure_ticket_manifest "TEST-1"
  [ "$(get_ticket_manifest_field TEST-1 type)" = "bug" ] && echo "✓ ensure_ticket_manifest is a no-op on an existing manifest" || echo "✗ ensure_ticket_manifest should not touch an existing manifest"

  ensure_ticket_manifest "ADHOC-1"
  [ "$(get_ticket_manifest_field ADHOC-1 dispatch)" = "false" ] && echo "✓ ensure_ticket_manifest creates an ad-hoc manifest" || echo "✗ ensure_ticket_manifest should create an ad-hoc manifest"
  [ "$(cat "$tmp/.ticket-auto/initiatives/_index/ADHOC-1.initiative")" = "_adhoc" ] && echo "✓ ensure_ticket_manifest reserves _adhoc initiative" || echo "✗ ensure_ticket_manifest should reserve _adhoc initiative"

  ensure_ticket_manifest "ADHOC-1"
  [ "$(get_ticket_manifest_field ADHOC-1 dispatch)" = "false" ] && echo "✓ ensure_ticket_manifest is idempotent on an ad-hoc ticket" || echo "✗ ensure_ticket_manifest should be idempotent"

  rm -rf "$tmp"
  echo "Self-tests complete — run test-manifest-write.sh for full coverage."
  exit 0
fi
