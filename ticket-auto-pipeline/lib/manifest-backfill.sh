#!/usr/bin/env bash
# manifest-backfill.sh — one-shot, idempotent seed of approved/
# approval_provenance/stage from the tracker for tickets already in flight
# when tracker-approval-by-script lands (design D5). Operator-invoked only
# — never auto-run at fleetd start, so a tracker outage at boot never looks
# like mass un-approval. The last tracker read of approval state the system
# ever performs; every decision read after this ships is manifest-only.
#
# A label is not a person. The tracker's `approved` label can be set by
# anyone with tracker access, an agent included, so an approval read from
# it is seeded with provenance `policy`, never `human`: the entry gate and
# ticket-implement's guard then let a simple auto/semi-auto ticket carry
# on, and hold a complex or manual-mode one until a person runs
# skills/ticket-approve/approve.sh in a terminal. Leaving the ticket
# unapproved instead would strand a simple ticket already past its entry
# gate (nothing re-approves it). A manifest that already carries a stage
# is skipped whole, so an approval recorded as `human` is never rewritten.
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${CLAUDE_SKILLS_LIB:-$SCRIPT_DIR}"
source "$LIB_DIR/manifest-write.sh"
source "$LIB_DIR/linear-api.sh"
# planned-ticket-check.sh -> branch-directive-check.sh -> epic-branch.sh's
# _parse_directive, needed by the epic-manifest backfill pass below (2.1)
# to read a live epic's Branch Directive without an eval of untrusted text.
source "$LIB_DIR/planned-ticket-check.sh"
source "$LIB_DIR/branch-directive-check.sh"
source "$LIB_DIR/epic-branch.sh"

# tracker-planner-and-fallback-cutover (2.1): the six type labels a ticket
# may carry — same set template-select.sh resolves templates from.
_BACKFILL_KNOWN_TYPES=("bug" "feature" "improvement" "security" "chore" "refactor")

# The provenance of an approval read from the tracker's label (see the
# header). A constant, not an option: nothing may seed `human` from here.
readonly _BACKFILL_LABEL_PROVENANCE="policy"

usage() {
  echo "Usage: $0 [--dry-run] [LOG-DIR]" >&2
  echo "  LOG-DIR defaults to the anchored log dir (lib/log-dir.sh), else" >&2
  echo "  \$FLEET_PIPELINE_LOG_DIR, else ./logs" >&2
  exit 1
}

DRY_RUN=false
LOG_DIR=""
for arg in "$@"; do
  case "$arg" in
  --dry-run) DRY_RUN=true ;;
  -h | --help) usage ;;
  -*)
    echo "manifest-backfill: unknown flag '$arg'" >&2
    usage
    ;;
  *) LOG_DIR="$arg" ;;
  esac
done
# No LOG-DIR argument: the anchored per-ticket state dir (lib/log-dir.sh,
# state-root-anchor), else (legacy, with a warning)
# ${FLEET_PIPELINE_LOG_DIR:-./logs}; STATE_ROOT_STRICT=true and unresolved
# exits 13.
if [ -z "$LOG_DIR" ]; then
  LOG_DIR="${FLEET_PIPELINE_LOG_DIR:-./logs}"
  if [ -f "$SCRIPT_DIR/log-dir.sh" ]; then
    source "$SCRIPT_DIR/log-dir.sh"
    _ld_rc=0
    ticket_log_dir_or_legacy_set || _ld_rc=$?
    if [ "$_ld_rc" -ne 0 ]; then
      exit "$_ld_rc"
    fi
    LOG_DIR="$TICKET_LOG_DIR_RESOLVED"
  fi
fi

[ -d "$LOG_DIR" ] || {
  echo "manifest-backfill: no such log directory: $LOG_DIR" >&2
  exit 1
}

seeded=0
skipped=0
failed=0
label_approved=0
# tracker-planner-and-fallback-cutover (2.2): per-field dry-run coverage
# counts, so an operator can confirm coverage before committing rather than
# reading through every "WOULD SEED" line by hand.
dry_type_count=0
dry_init_count=0
dry_blocked_count=0
dry_flags_count=0

for log_file in "$LOG_DIR"/*-pipeline.log; do
  [ -f "$log_file" ] || continue
  tid=$(basename "$log_file")
  tid="${tid%-pipeline.log}"
  [ -n "$tid" ] || continue

  # Already carrying both fields — idempotent skip. ensure_ticket_manifest
  # first so an ad-hoc ticket (no prior manifest at all) is addressable
  # before this check reads it. Dry-run skips it deliberately — it must
  # never create the ad-hoc index entry it's only reporting on; reading a
  # not-yet-provisioned ticket's fields below just falls through to
  # "would seed", same as any other missing-manifest ticket.
  if ! $DRY_RUN; then
    ensure_ticket_manifest "$tid" || {
      echo "$tid: FAIL (could not make manifest-addressable)"
      failed=$((failed + 1))
      continue
    }
  fi

  # Idempotency marker: `stage` alone, not `stage` AND `approved` together.
  # `approved` is only ever present when the live read found the ticket
  # actually approved — set_ticket_approval deletes rather than falsing it
  # (manifest-write.sh) — so a not-yet-approved ticket would never carry an
  # `approved` field even after a completed backfill, and requiring both
  # fields would re-fetch it, unproductively, on every single re-run.
  # `stage` is written unconditionally whenever the live state resolves, so
  # its presence alone proves this ticket has already been processed.
  existing_stage_rc=0
  existing_stage=$(get_ticket_manifest_field "$tid" stage 2>/dev/null) || existing_stage_rc=$?

  if [ "$existing_stage_rc" -eq 0 ] && [ -n "$existing_stage" ]; then
    echo "$tid: SKIP (already carries stage)"
    skipped=$((skipped + 1))
    continue
  fi
  # "Cannot read" is never "not seeded yet": a manifest that is there and
  # cannot be read may carry a person's approval, and seeding would write
  # `policy` over it. After ensure_ticket_manifest the read must succeed.
  if [ "$existing_stage_rc" -ge 2 ] || { ! $DRY_RUN && [ "$existing_stage_rc" -ne 0 ]; }; then
    echo "$tid: FAIL (manifest cannot be read, rc=$existing_stage_rc; nothing written)"
    failed=$((failed + 1))
    continue
  fi

  issue_json=$(get_issue "$tid" 2>/dev/null) || issue_json=""
  if [ -z "$issue_json" ] || ! echo "$issue_json" | jq -e . >/dev/null 2>&1; then
    echo "$tid: FAIL (get_issue failed or returned malformed payload)"
    failed=$((failed + 1))
    continue
  fi

  live_state=$(echo "$issue_json" | jq -r '.state.name // empty' 2>/dev/null)
  live_approved=$(echo "$issue_json" | jq -r \
    '[.labels.nodes[]?.name? // empty | ascii_downcase] | index("approved") != null' 2>/dev/null || echo 'false')

  # tracker-planner-and-fallback-cutover (2.1): type/initiative/blocked_by/
  # flags, seeded from the same live labels for the last time. `|| true` on
  # every grep-fed assignment below: under `set -eo pipefail`, a `grep`
  # that legitimately finds nothing (e.g. a ticket with no INIT-* label)
  # exits 1, and pipefail promotes that into the pipeline's own exit
  # status even though a later stage (head/jq) succeeded — without the
  # guard that kills the whole backfill run on this ticket's normal,
  # expected "no match" case.
  live_labels=$(echo "$issue_json" | jq -r '[.labels.nodes[]?.name? // empty] | .[]' 2>/dev/null)
  live_type=""
  for _t in "${_BACKFILL_KNOWN_TYPES[@]}"; do
    if grep -qx "$_t" <<<"$live_labels"; then
      live_type="$_t"
      break
    fi
  done
  live_init=$(echo "$live_labels" | grep -E '^INIT-[0-9]+$' | head -1) || true
  live_blocked_by=$(echo "$live_labels" | grep -oE '^blocked-by:[A-Z]+-[0-9]+$' |
    sed 's/^blocked-by://' | jq -R -s -c 'split("\n") | map(select(length > 0))') || true
  live_flags=$(echo "$live_labels" |
    grep -E '^(needs-info|needs-adr|rejected|reviewed)$' |
    jq -R -s -c 'split("\n") | map(select(length > 0))') || true

  if $DRY_RUN; then
    echo "$tid: WOULD SEED stage=${live_state:-<none>} approved=${live_approved} provenance=$([ "$live_approved" = "true" ] && echo "$_BACKFILL_LABEL_PROVENANCE" || echo "<none>") type=${live_type:-<none>} initiative=${live_init:-<none>} blocked_by=$live_blocked_by flags=$live_flags"
    seeded=$((seeded + 1))
    [ -n "$live_type" ] && dry_type_count=$((dry_type_count + 1))
    [ -n "$live_init" ] && dry_init_count=$((dry_init_count + 1))
    [ "$live_blocked_by" != "[]" ] && [ -n "$live_blocked_by" ] && dry_blocked_count=$((dry_blocked_count + 1))
    [ "$live_flags" != "[]" ] && [ -n "$live_flags" ] && dry_flags_count=$((dry_flags_count + 1))
    continue
  fi

  # The fields come first and `stage` last: `stage` is what a later run
  # skips on, so a ticket whose fields were not written is seeded again.
  if ! backfill_ticket_fields "$tid" "$live_type" "$live_init" "$live_blocked_by" "$live_flags" 2>/dev/null; then
    echo "$tid: FAIL (type, initiative, blocked_by and flags were not written; nothing else was — run again)"
    failed=$((failed + 1))
    continue
  fi
  seeded_provenance="<none>"
  if [ "$live_approved" = "true" ]; then
    # Say so instead of reporting an approval that was not written.
    if set_ticket_approval "$tid" true "$_BACKFILL_LABEL_PROVENANCE" 2>/dev/null; then
      seeded_provenance="$_BACKFILL_LABEL_PROVENANCE"
      label_approved=$((label_approved + 1))
    else
      live_approved="true-not-seeded"
    fi
  fi
  if [ -n "$live_state" ]; then
    set_ticket_stage "$tid" "$live_state" 2>/dev/null || true
  fi

  echo "$tid: SEEDED stage=${live_state:-<none>} approved=${live_approved} provenance=${seeded_provenance} type=${live_type:-<none>} initiative=${live_init:-<none>} blocked_by=$live_blocked_by flags=$live_flags"
  seeded=$((seeded + 1))
done

echo "---"
if $DRY_RUN; then
  echo "manifest-backfill (dry-run): $seeded would be seeded, $skipped already complete, $failed failed"
  echo "manifest-backfill (dry-run) field coverage: $dry_type_count would gain type, $dry_init_count would gain initiative, $dry_blocked_count would gain blocked_by, $dry_flags_count would gain flags"
else
  echo "manifest-backfill: $seeded seeded, $skipped already complete, $failed failed"
  if [ "$label_approved" -gt 0 ] && declare -f wz_managed >/dev/null 2>&1 && wz_managed; then
    echo "manifest-backfill: $label_approved approval(s) came from the tracker's approved label and are recorded as policy. They count for nothing in this deployment: a person decides in the dashboard, under Decisions."
  elif [ "$label_approved" -gt 0 ]; then
    echo "manifest-backfill: $label_approved approval(s) came from the tracker's approved label and are recorded as policy, not as a person's. A complex or manual-mode ticket among them stays held until a person runs, in their own terminal from the tickets root: bash ~/.claude/skills/ticket-approve/approve.sh <ID>"
  fi
fi

# ── Epic dispatch stamp (tracker-planner-and-fallback-cutover, 2.1) ─────────────
# Mandatory (design D6): an epic planned before this change has no `dispatch`
# stamp and is never enumerated by fleet_local_epics after group 3 lands —
# reads as an idle fleet, not an error. Seeded from state:execution — the
# last read this label ever gets — plus each epic's live Branch Directive
# and children, so D-11/D-12/D-18's manifest population matches the live
# population this same run would otherwise still be able to see.
echo "---"
echo "Epic dispatch stamp (state:execution epics):"

epic_seeded=0
epic_skipped=0
epic_failed=0

# A query that failed, or an answer that is no list, is a failure and not "no
# epics": the run then ends non-zero, as for a ticket whose fetch failed.
epics_rc=0
epics_json=$(get_epics_by_label "state:execution" "full" 2>/dev/null) || epics_rc=$?
if [ "$epics_rc" -ne 0 ] || ! echo "$epics_json" | jq -es '.[0] | type == "array"' >/dev/null 2>&1; then
  echo "epics: FAIL (the state:execution query failed; no epic was stamped — run again)"
  epic_failed=$((epic_failed + 1))
elif [ -n "$epics_json" ] && echo "$epics_json" | jq -e . >/dev/null 2>&1 &&
  [ "$(echo "$epics_json" | jq -r 'length // 0' 2>/dev/null)" -gt 0 ]; then
  epic_count=$(echo "$epics_json" | jq -r 'length // 0' 2>/dev/null)
  for i in $(seq 0 $((epic_count - 1))); do
    epic_id=$(echo "$epics_json" | jq -r ".[$i].identifier // empty" 2>/dev/null)
    [ -z "$epic_id" ] && continue

    existing_dispatch_rc=0
    existing_dispatch=$(get_epic_manifest_field "$epic_id" dispatch 2>/dev/null) || existing_dispatch_rc=$?
    if [ "$existing_dispatch_rc" -eq 0 ] && [ "$existing_dispatch" = "true" ]; then
      echo "$epic_id: SKIP (already stamped dispatch:true)"
      epic_skipped=$((epic_skipped + 1))
      continue
    fi

    if manifest_refused "$existing_dispatch_rc"; then
      echo "$epic_id: FAIL (the manifest was refused)"
      epic_failed=$((epic_failed + 1))
      continue
    fi

    epic_description=$(echo "$epics_json" | jq -r ".[$i].description // \"\"" 2>/dev/null)
    children_json=$(echo "$epics_json" | jq -c "[.[$i].children.nodes[]?.identifier // empty] | map(select(length > 0))" 2>/dev/null)
    [ -z "$children_json" ] && children_json='[]'

    branch="" uat_policy="per-ticket" merge_policy=""
    if _parse_directive "$epic_description"; then
      branch="$_DIRECTIVE_BRANCH"
      uat_policy="${_DIRECTIVE_UAT_POLICY:-per-ticket}"
      merge_policy="$_DIRECTIVE_MERGE_POLICY"
    fi

    if $DRY_RUN; then
      echo "$epic_id: WOULD SEED dispatch=true branch=${branch:-<none>} children=$(echo "$children_json" | jq -r 'length' 2>/dev/null)"
      epic_seeded=$((epic_seeded + 1))
      continue
    fi

    if ! backfill_epic_manifest "$epic_id" "$branch" "$uat_policy" "$merge_policy" "$children_json" 2>/dev/null; then
      echo "$epic_id: FAIL (could not write epic manifest)"
      epic_failed=$((epic_failed + 1))
      continue
    fi

    echo "$epic_id: SEEDED dispatch=true branch=${branch:-<none>} children=$(echo "$children_json" | jq -r 'length' 2>/dev/null)"
    epic_seeded=$((epic_seeded + 1))
  done
else
  echo "(no state:execution epics found — nothing to seed)"
fi

echo "---"
if $DRY_RUN; then
  echo "manifest-backfill epics (dry-run): $epic_seeded would be seeded, $epic_skipped already complete, $epic_failed failed"
else
  echo "manifest-backfill epics: $epic_seeded seeded, $epic_skipped already complete, $epic_failed failed"
fi

# ── Readiness backfill (dor-readiness-gate-foundation, Section 8) ──────────
# design.md Decision 6: every planned ticket manifest lacking `ready` is
# stamped ready-with-a-legacy-backfill-waiver, so an already-approved,
# in-flight ticket never takes a fresh, retroactive TICKET_NOT_READY the
# first time something touches it post-ship. Enumeration must NOT be the
# `*-pipeline.log` glob alone: a planned ticket that has never been
# dispatched has no log yet, and that's precisely the population
# fleet-dispatch.sh Step 2 governs. Unioned instead from three sources —
# the pipeline-log glob, the initiative index (one file per ticket,
# `{TID}.initiative`), and every epic manifest's own `children[]` — de-
# duplicated via an associative array (not a `sort -u` pipe, so a fallible
# command inside the union build can't trip `set -eo pipefail` mid-loop).
declare -A _backfill_readiness_seen=()
_backfill_readiness_tids=()
_backfill_readiness_add() {
  local t="$1"
  [ -n "$t" ] || return 0
  [ -n "${_backfill_readiness_seen[$t]:-}" ] && return 0
  _backfill_readiness_seen[$t]=1
  _backfill_readiness_tids+=("$t")
}

for log_file in "$LOG_DIR"/*-pipeline.log; do
  [ -f "$log_file" ] || continue
  _rb_tid=$(basename "$log_file")
  _backfill_readiness_add "${_rb_tid%-pipeline.log}"
done

_backfill_repos_root=$(_manifest_repos_root 2>/dev/null) || _backfill_repos_root=""
if [ -n "$_backfill_repos_root" ]; then
  if [ -d "$_backfill_repos_root/.ticket-auto/initiatives/_index" ]; then
    for idx_file in "$_backfill_repos_root/.ticket-auto/initiatives/_index"/*.initiative; do
      [ -f "$idx_file" ] || continue
      _rb_tid=$(basename "$idx_file")
      _backfill_readiness_add "${_rb_tid%.initiative}"
    done
  fi

  for epic_manifest in "$_backfill_repos_root"/.ticket-auto/initiatives/*/epic/manifest.json; do
    [ -f "$epic_manifest" ] || continue
    _rb_children=$(jq -r '.children[]? // empty' "$epic_manifest" 2>/dev/null) || _rb_children=""
    while IFS= read -r _rb_child_tid; do
      _backfill_readiness_add "$_rb_child_tid"
    done <<<"$_rb_children"
  done
fi

echo "---"
echo "Readiness backfill (planned tickets lacking 'ready'):"

ready_seeded=0
ready_skipped=0
ready_failed=0
ready_dry_count=0

for tid in "${_backfill_readiness_tids[@]}"; do
  if ! ticket_manifest_exists "$tid" 2>/dev/null; then
    echo "$tid: SKIP (no ticket manifest)"
    ready_skipped=$((ready_skipped + 1))
    continue
  fi

  if ! ticket_is_planned "$tid" 2>/dev/null; then
    echo "$tid: SKIP (ad-hoc, not planned)"
    ready_skipped=$((ready_skipped + 1))
    continue
  fi

  existing_ready_rc=0
  existing_ready=$(get_ticket_manifest_field "$tid" ready 2>/dev/null) || existing_ready_rc=$?
  if [ "$existing_ready_rc" -eq 0 ] && [ -n "$existing_ready" ]; then
    echo "$tid: SKIP (already carries ready)"
    ready_skipped=$((ready_skipped + 1))
    continue
  fi

  if manifest_refused "$existing_ready_rc"; then
    echo "$tid: FAIL (the manifest was refused)"
    ready_failed=$((ready_failed + 1))
    continue
  fi

  if $DRY_RUN; then
    echo "$tid: WOULD SEED ready=ready (legacy-backfill waiver)"
    ready_dry_count=$((ready_dry_count + 1))
    continue
  fi

  if ! set_ticket_readiness "$tid" ready '[]' '[]' 2>/dev/null; then
    echo "$tid: FAIL (could not write readiness)"
    ready_failed=$((ready_failed + 1))
    continue
  fi
  if ! waive_ticket_readiness_code "$tid" "*" "legacy-backfill" \
    "migration-granted: ticket predates the DoR readiness gate" 2>/dev/null; then
    echo "$tid: FAIL (could not write legacy waiver)"
    ready_failed=$((ready_failed + 1))
    continue
  fi

  echo "$tid: SEEDED ready=ready (legacy-backfill waiver)"
  ready_seeded=$((ready_seeded + 1))
done

echo "---"
if $DRY_RUN; then
  echo "manifest-backfill readiness (dry-run): $ready_dry_count would be seeded, $ready_skipped already complete/ad-hoc/no-manifest, $ready_failed failed"
else
  echo "manifest-backfill readiness: $ready_seeded seeded, $ready_skipped already complete/ad-hoc/no-manifest, $ready_failed failed"
fi

[ "$failed" -eq 0 ] && [ "$epic_failed" -eq 0 ] && [ "$ready_failed" -eq 0 ]
