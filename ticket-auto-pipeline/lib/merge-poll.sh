#!/usr/bin/env bash
# merge-poll.sh — the single merge-truth implementation for the pipeline
# (Branch B of the Commercial Evidence MVP, next.md Step 1 / design.md).
#
# Sourceable (for pipeline-finalize.sh's one-shot post-outcome sweep) and
# runnable as a CLI (for fleet-controller's periodic sweep, Branch C).
#
# -u (nounset) intentionally omitted, matching run-identity.sh/run-summary.sh.
set -eo pipefail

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
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
    wz_on() { ! _wz_absent 2>/dev/null; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_MP_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! declare -f runs_append >/dev/null 2>&1; then
  [ -f "$_MP_LIB_DIR/run-summary.sh" ] && source "$_MP_LIB_DIR/run-summary.sh"
fi
# events.sh backs the pr-merged dual-write below
# (tracker-event-vocabulary-and-emitter).
if ! declare -f emit_event >/dev/null 2>&1; then
  [ -f "$_MP_LIB_DIR/events.sh" ] && source "$_MP_LIB_DIR/events.sh"
fi

# manifest-read.sh backs merge_poll_close_merged below (GitHub #765): the
# ticket's stage/flags, and ticket_pipeline_merge_state for the merge itself.
if ! declare -f ticket_pipeline_merge_state >/dev/null 2>&1; then
  [ -f "$_MP_LIB_DIR/manifest-read.sh" ] && source "$_MP_LIB_DIR/manifest-read.sh"
fi

MERGE_POLL_MIN_INTERVAL_SECS="${MERGE_POLL_MIN_INTERVAL_SECS:-600}"
MERGE_POLL_MAX_AGE_DAYS="${MERGE_POLL_MAX_AGE_DAYS:-14}"

# ── Control facts (control-recorded-facts slice 5, design D12) ────────────────
# With FLEET_CONTROL_FACTS=true fleetd sets FLEET_CONTROL_FACTS_DIR, and for
# its own sweep also:
#   MERGE_POLL_CONTROL_FILE  the control copy of the observations
#                            (<control root>/merge-observations.jsonl)
#   MERGE_POLL_CONTROL_PRS   <tid>:<owner/repo>:<number>[:<since>],
#                            comma-separated: the pull requests fleetd
#                            verified itself; <since> (YYYY-MM-DDTHH:MM:SSZ,
#                            may be empty) is the first dispatch of the
#                            ticket's current epoch
#   MERGE_POLL_CONTROL_GIVEN_UP  <tid>:<owner/repo>:<number>:<since>,
#                            comma-separated: tickets whose deferred merge
#                            fleetd gave up on (its `left for a person`
#                            line), each with the pull request fleetd read
#                            from the ticket log at the give-up and the
#                            first dispatch of the current epoch
# Then:
#   - a candidate not in that set is skipped (one stderr line), except that
#     a candidate whose run ended more than MERGE_POLL_MAX_AGE_DAYS ago is
#     recorded `stale` (in or out of the set), so it is not retried forever;
#   - each observation goes to the control file first (with `epoch_since`),
#     then to runs.jsonl; when the control append fails, one stderr line and
#     nothing else is written, so the next sweep observes it again;
#   - a terminal runs.jsonl merge record ends a candidate (in or out of the
#     set) only when the control file holds the same observation;
#   - a ticket is closed as Done only when the control file holds a merged
#     observation for a pair in the set whose merged_at is at or after that
#     pair's <since> (no <since>, or no merged_at: no close). A forged
#     runs.jsonl merge record, or an earlier epoch's merge, closes nothing.
#   - each pair in MERGE_POLL_CONTROL_GIVEN_UP (not in the verified set) is
#     observed by itself, whatever runs.jsonl names for the ticket (control
#     file first, at most once per MERGE_POLL_MIN_INTERVAL_SECS, never again
#     once the control file holds a merged observation of it or a closed one
#     made at or after its <since>; at most MERGE_POLL_GIVEN_UP_PER_SWEEP
#     pairs per sweep), and
#     a merged observation of exactly that pair at or after its <since>
#     closes the ticket: a merge a person made after fleetd gave up moves it
#     to Done (slice 5 review rounds 3 and 4, R3-1, R4-3). A runs.jsonl
#     candidate of a given-up ticket that is not in the verified set is
#     skipped like any other out-of-set one.
# With FLEET_CONTROL_FACTS_DIR set and no MERGE_POLL_CONTROL_FILE (a worker's
# one-shot sweep at finalize) nothing is observed or closed: fleetd's next
# sweep does both. FLEET_CONTROL_FACTS_DIR unset: as before. A stale record
# never closes a ticket.
# Not a security boundary: fleetd and its workers are one Linux user.

_MP_TS_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

# _merge_poll_control — rc 0 when the control rules above apply.
_merge_poll_control() {
  [ -n "${FLEET_CONTROL_FACTS_DIR:-}" ]
}

# _merge_poll_in_set <tid> <repo> <number> — rc 0 when the pair is in
# MERGE_POLL_CONTROL_PRS (with or without a <since> part).
_merge_poll_in_set() {
  local want="${1:-}:${2:-}:${3:-}" item
  [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 1
  while IFS= read -r item; do
    case "$item" in
    "$want" | "$want:"*) return 0 ;;
    esac
  done < <(printf '%s\n' "${MERGE_POLL_CONTROL_PRS:-}" | tr ',' '\n')
  return 1
}

# _merge_poll_set_since <tid> <repo> <number> — prints the pair's <since>
# from MERGE_POLL_CONTROL_PRS, or nothing when the pair is not in the set or
# its <since> is empty or not YYYY-MM-DDTHH:MM:SSZ. Always rc 0.
_merge_poll_set_since() {
  local want="${1:-}:${2:-}:${3:-}" item s
  [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 0
  while IFS= read -r item; do
    case "$item" in
    "$want:"*)
      s="${item#"$want:"}"
      if [[ "$s" =~ $_MP_TS_RE ]]; then printf '%s' "$s"; fi
      return 0
      ;;
    esac
  done < <(printf '%s\n' "${MERGE_POLL_CONTROL_PRS:-}" | tr ',' '\n')
  return 0
}

# _merge_poll_given_up_since <tid> <repo> <number> — prints the pair's
# <since> from MERGE_POLL_CONTROL_GIVEN_UP and returns 0 when exactly that
# pair is listed for the ticket with a well-formed <since>; rc 1 (nothing
# printed) otherwise.
_merge_poll_given_up_since() {
  local want="${1:-}:${2:-}:${3:-}" item s
  [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 1
  while IFS= read -r item; do
    case "$item" in
    "$want:"*)
      s="${item#"$want:"}"
      if [[ "$s" =~ $_MP_TS_RE ]]; then
        printf '%s' "$s"
        return 0
      fi
      return 1
      ;;
    esac
  done < <(printf '%s\n' "${MERGE_POLL_CONTROL_GIVEN_UP:-}" | tr ',' '\n')
  return 1
}

# _merge_poll_since <tid> <repo> <number> — the pair's <since>: from
# MERGE_POLL_CONTROL_PRS when the pair is in the set, else from
# MERGE_POLL_CONTROL_GIVEN_UP when the ticket's given-up pair is exactly
# this one, else nothing. Always rc 0.
_merge_poll_since() {
  if _merge_poll_in_set "$1" "$2" "$3"; then
    _merge_poll_set_since "$1" "$2" "$3"
  else
    _merge_poll_given_up_since "$1" "$2" "$3" || true
  fi
  return 0
}

# _merge_poll_at_or_after <a> <b> — rc 0 when both are YYYY-MM-DDTHH:MM:SSZ
# and a is at or after b; rc 1 otherwise (a missing value never passes).
_merge_poll_at_or_after() {
  [[ "${1:-}" =~ $_MP_TS_RE ]] && [[ "${2:-}" =~ $_MP_TS_RE ]] || return 1
  local a="${1//[!0-9]/}" b="${2//[!0-9]/}"
  [ "$((10#$a))" -ge "$((10#$b))" ]
}

# _merge_poll_control_append <tid> <repo> <number> <event json> — appends
# the event to MERGE_POLL_CONTROL_FILE with `epoch_since` (the pair's
# <since>, null when none) under the same lock runs_append uses. rc 1 and
# one stderr line when it was not written.
_merge_poll_control_append() {
  local file="${MERGE_POLL_CONTROL_FILE:-}" since line
  since=$(_merge_poll_since "$1" "$2" "$3")
  line=$(jq -c --arg s "$since" '. + {epoch_since: (if $s == "" then null else $s end)}' <<<"$4" 2>/dev/null) || line=""
  if [ -n "$file" ] && [ -n "$line" ] && [ ! -L "$file" ] &&
    { mkdir -p "$(dirname "$file")" && (
      flock -w 5 8 || exit 1
      printf '%s\n' "$line" >>"$file"
    ) 8>"$file.lock"; } 2>/dev/null; then
    return 0
  fi
  echo "merge-poll: $1 ${2:-?}#${3:-?} control observation not written to ${file:-?}; nothing recorded, the next sweep observes it again" >&2
  return 1
}

# _merge_poll_stale_ev <tid> <pr number> <repo> — the stale merge record.
_merge_poll_stale_ev() {
  jq -nc --arg tid "$1" --argjson pr "${2:-null}" --arg repo "$3" \
    '{kind:"merge",tid:$tid,pr:$pr,repo:(if $repo == "" then null else $repo end),state:"stale",merged_at:null,merge_sha:null,observed_at:(now|strftime("%Y-%m-%dT%H:%M:%SZ"))}'
}

# _merge_poll_slurp VIEW JQ_ARGS... — `jq -s` over a runs.jsonl. Every ticket's
# records are in that one file and a worker writes it: with two users a line
# that is no JSON object is left out, or it would end the poll for all tickets.
_merge_poll_slurp() {
  local runs_view="$1"
  shift
  if wz_on; then
    jq -cR 'fromjson? | objects' <"$runs_view" | jq -s "$@"
  else
    jq -s "$@" <"$runs_view"
  fi
}

# ── merge_poll_candidates ─────────────────────────────────────────────────────
# Usage: merge_poll_candidates RUNS_FILE
# Prints a JSON array on stdout: one entry per tid whose latest `run` event
# has a non-null pr and no later terminal merge event
# (merged|closed|stale|unknown-repo). Each entry:
#   {tid, pr: {pr,url,repo}, run_ended_at, last_merge_observed_at}
# `pr.repo` may itself be null/unresolvable — that is a downstream
# unknown-repo case handled by the sweep, not excluded here (a repo-less
# candidate must still surface so it can be reported once, not silently
# skipped forever).
# Order in the file is used as the chronology proxy — runs.jsonl is
# append-only, so file position is monotonic with observation time.
#
# A merge event with `multi: true` is of another pull request of a multi-repo
# ticket (_merge_poll_observe_others) and never ends this candidate.
#
# Under the control rules (FLEET_CONTROL_FACTS_DIR set), a terminal merge
# record ends the candidate only when MERGE_POLL_CONTROL_FILE holds the same
# observation (tid, repo, pr, state, observed_at), whether or not the pair
# is in MERGE_POLL_CONTROL_PRS: one that reached runs.jsonl alone leaves it a
# candidate (fleetd's _merge_poll_control_pairs applies the same rule). An
# out-of-set candidate is then skipped until its run is past the age limit
# and recorded stale, which ends it.
merge_poll_candidates() {
  local runs_file="$1"
  wz_view "$runs_file" && [ -f "$runs_file" ] || return 0

  local ctl=false cfile=/dev/null
  if _merge_poll_control; then
    ctl=true
    if [ -n "${MERGE_POLL_CONTROL_FILE:-}" ] && [ -f "$MERGE_POLL_CONTROL_FILE" ] &&
      [ ! -L "$MERGE_POLL_CONTROL_FILE" ]; then
      cfile="$MERGE_POLL_CONTROL_FILE"
    fi
  fi

  _merge_poll_slurp "$_WZ_PATH" -c --argjson ctl "$ctl" --rawfile ctlraw "$cfile" '
    (if $ctl then
      ($ctlraw | split("\n") | map(fromjson? | objects | select(.kind == "merge")
        | [.tid, .repo, .pr, .state, .observed_at] | map(tojson) | join("\t")))
    else [] end) as $copied
    | to_entries
    | map(.value + {_idx: .key})
    | group_by(.tid)
    | map(
        . as $events
        | ($events | map(select(.kind == "run")) | sort_by(._idx) | last) as $run
        | if ($run == null) or ($run.pr == null) then empty else
          ($events | map(select(.kind == "merge" and .multi != true)) | sort_by(._idx)) as $merges
          | ($merges | map(select(._idx > $run._idx))) as $later
          | if ($later | map(select(.state == "merged" or .state == "closed" or .state == "stale" or .state == "unknown-repo"))
              | map(select(($ctl | not) or
                  (([.tid, .repo, .pr, .state, .observed_at] | map(tojson) | join("\t")) as $k
                    | any($copied[]; . == $k))))
              | length) > 0 then empty else
            ($later | sort_by(._idx) | last) as $last_merge
            | {
                tid: $run.tid,
                pr: $run.pr,
                run_ended_at: ($run.ended_at // null),
                last_merge_observed_at: ($last_merge.observed_at // null)
              }
          end
        end
      )
  ' 2>/dev/null || echo "[]"
}

# ── merge_poll_one ────────────────────────────────────────────────────────────
# Usage: merge_poll_one TID PR_NUM REPO
# Prints one `merge` event JSON object on stdout, or nothing on gh failure
# (non-zero exit, timeout, or malformed JSON) — the caller must not append
# on empty output, leaving the candidate eligible for the next sweep.
# `base` (the PR's baseRefName, null when gh reports none) lets manifest-
# read.sh's ticket_pipeline_merge_state confirm a merge landed on the branch
# the ticket targeted — under an epic directive, the epic branch (#412).
# `merged_by` (human-cost-evidence D6) is the login gh reports as the merger,
# null for an unmerged PR or when gh names none. It is evidence, not a
# classifier: a person and the pipeline's auto-merge can share one account.
merge_poll_one() {
  local tid="$1" pr_num="$2" repo="$3"
  [ -n "$tid" ] && [ -n "$pr_num" ] && [ -n "$repo" ] || return 1

  local resp
  resp=$(GH_PROMPT_DISABLED=1 GH_PAGER=cat timeout 20 gh pr view "$pr_num" --repo "$repo" --json state,mergedAt,mergeCommit,baseRefName,mergedBy 2>/dev/null) || return 1
  echo "$resp" | jq -es '.[]' >/dev/null 2>&1 || return 1

  local gh_state norm_state merged_at merge_sha
  gh_state=$(echo "$resp" | jq -r '.state // empty' 2>/dev/null) || true
  case "$gh_state" in
  MERGED) norm_state="merged" ;;
  CLOSED) norm_state="closed" ;;
  OPEN) norm_state="open" ;;
  *) norm_state="unknown" ;;
  esac
  merged_at=$(echo "$resp" | jq -r '.mergedAt // empty' 2>/dev/null) || true
  merge_sha=$(echo "$resp" | jq -r '.mergeCommit.oid // empty' 2>/dev/null) || true
  local base_ref merged_by
  base_ref=$(echo "$resp" | jq -r '.baseRefName // empty' 2>/dev/null) || true
  merged_by=$(echo "$resp" | jq -r '(.mergedBy | objects | .login | strings) // empty' 2>/dev/null) || true

  jq -nc \
    --arg tid "$tid" --argjson pr "$pr_num" --arg repo "$repo" --arg state "$norm_state" \
    --arg merged_at "${merged_at:-}" --arg merge_sha "${merge_sha:-}" --arg base "${base_ref:-}" \
    --arg merged_by "${merged_by:-}" \
    '{
      kind: "merge", tid: $tid, pr: $pr, repo: $repo, state: $state,
      merged_at: (if $merged_at == "" then null else $merged_at end),
      merge_sha: (if $merge_sha == "" then null else $merge_sha end),
      base: (if $base == "" then null else $base end),
      merged_by: (if $merged_by == "" then null else $merged_by end),
      observed_at: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))
    }' 2>/dev/null
}

# ── merge_poll_close_merged ───────────────────────────────────────────────────
# Usage: merge_poll_close_merged RUNS_FILE [TID]
# GitHub #765. A child of a `UAT Policy: epic` epic whose PR waits for a human
# merge passes review with pr-review-pass-merge-pending: it is marked
# `reviewed` and stays in Review. This fires the `merge-observed` trigger
# (Review → Done) for each such ticket once its merge is on record. With
# control facts on, a ticket whose only merge block was PR_UNVERIFIED takes
# the same trigger (per-ticket with no UAT URL too) and is closed the same way
# once fleetd has merged its pull request.
#
# A ticket is closed only when all three hold:
#   1. runs.jsonl has a `merged` merge event for it, observed within the last
#      MERGE_POLL_MAX_AGE_DAYS (bounds the manifest reads of one pass);
#   2. its manifest says stage `Review` with the `reviewed` flag — the state
#      only a passing review leaves behind (pr-review-fail and pr-iterate both
#      remove the flag), so a PR merged over a failed review is never closed;
#   3. ticket_pipeline_merge_state says `merged` — the same check that
#      releases the ticket's blocked-by dependents, so the board never shows
#      Done for a merge dispatch does not accept (merged-other-base).
# Condition 2 makes it idempotent: after the trigger the stage is Done, so a
# repeat sweep fires nothing. A failed flow.sh call (lock busy, emit replay)
# leaves the stage in Review and the next sweep retries.
#
# The trigger goes through flow-run.sh → flow.sh (no tracker I/O here). No
# log file is passed on purpose: the run has ended and META|outcome stays the
# pipeline log's last record. The audit trail is the runs.jsonl merge event,
# the manifest rev and the `merge-observed` outbox event.
# Needs REPOS_ROOT (the manifest root); without it every read fails and
# nothing fires. Always returns 0.
merge_poll_close_merged() {
  local runs_file="$1" only_tid="${2:-}"
  [ -n "$runs_file" ] && [ -f "$runs_file" ] || return 0
  declare -f get_ticket_manifest_field >/dev/null 2>&1 || return 0
  declare -f ticket_pipeline_merge_state >/dev/null 2>&1 || return 0
  local flow_run="${MERGE_POLL_FLOW_RUN:-$_MP_LIB_DIR/flow-run.sh}"
  [ -f "$flow_run" ] || return 0

  local workspace
  workspace=$(cd "$(dirname "$runs_file")" 2>/dev/null && pwd) || return 0

  local since tids
  since=$(date -u -d "@$(($(date +%s) - MERGE_POLL_MAX_AGE_DAYS * 86400))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || since=""
  if _merge_poll_control; then
    # Only the control file's merged observations, only for a pair in
    # fleetd's verified set (D12), and only a merge made in the ticket's
    # current epoch: merged_at at or after the pair's <since>.
    local cfile="${MERGE_POLL_CONTROL_FILE:-}" t r n m epoch
    [ -n "$cfile" ] && [ -f "$cfile" ] && [ ! -L "$cfile" ] || return 0
    tids=""
    while IFS=$'\t' read -r t r n m; do
      [ -n "$t" ] || continue
      if ! _merge_poll_in_set "$t" "$r" "$n"; then
        # A ticket fleetd gave up on closes on a merged observation of
        # its given-up pair in the control file, made in its current
        # epoch (R3-1, R4-3); a merge of any other pull request does not.
        _merge_poll_given_up_since "$t" "$r" "$n" >/dev/null || continue
      fi
      epoch=$(_merge_poll_since "$t" "$r" "$n")
      _merge_poll_at_or_after "$m" "$epoch" || continue
      tids="$tids$t"$'\n'
    done < <(jq -rRs --arg since "$since" --arg only "$only_tid" '
      [split("\n")[] | fromjson? | objects
        | select(.kind == "merge" and .state == "merged")
        | select((.tid // "") | strings | test("^[A-Za-z0-9_-]+$"))
        | select($only == "" or .tid == $only)
        | select((.observed_at // "") | strings | . >= $since)
        | [.tid, (.repo // "" | tostring), (.pr // "" | tostring),
          (.merged_at // "" | tostring)] | @tsv]
      | unique | .[]' "$cfile" 2>/dev/null || true)
    tids=$(printf '%s' "$tids" | sort -u)
  else
    wz_view "$runs_file" || return 0
    tids=$(jq -rRs --arg since "$since" --arg only "$only_tid" '
      [split("\n")[] | fromjson? | objects
        | select(.kind == "merge" and .state == "merged")
        | select((.tid // "") | strings | test("^[A-Za-z0-9_-]+$"))
        | select($only == "" or .tid == $only)
        | select((.observed_at // "") >= $since)
        | .tid] | unique | .[]' "$_WZ_PATH" 2>/dev/null) || tids=""
  fi
  [ -n "$tids" ] || return 0

  local tid stage flags
  while IFS= read -r tid; do
    [ -n "$tid" ] || continue
    stage=$(get_ticket_manifest_field "$tid" stage 2>/dev/null) || continue
    [ "$stage" = "Review" ] || continue
    flags=$(get_ticket_manifest_field "$tid" flags 2>/dev/null) || continue
    jq -es '.[] | type == "array" and index("reviewed") != null' <<<"$flags" >/dev/null 2>&1 || continue
    [ "$(ticket_pipeline_merge_state "$tid" "$workspace" 2>/dev/null)" = "merged" ] || continue
    # FLEET_PIPELINE_LOG_DIR: every outbox writer for a ticket must resolve
    # the directory RUNS_FILE lives in (same reason as the pr-merged emit).
    env -u LOG_FILE -u TAP_LOG FLEET_PIPELINE_LOG_DIR="$workspace" \
      bash "$flow_run" "$tid" merge-observed >/dev/null 2>&1 || true
    # environment-branches D5: a person's merge, seen here, makes the held
    # environment tickets (lib/env-tickets.sh). Bounded; never blocks.
    _merge_poll_env_tickets run "$tid" --log-file "$workspace/${tid}-pipeline.log"
  done <<<"$tids"
  return 0
}

# _merge_poll_env_tickets <env-tickets.sh arguments> — env-tickets.sh beside
# this file, bounded by 30 s (fleetd's helper bound is 60 s for the whole
# sweep), stdout to stderr, result ignored. Nothing when it is not there.
_merge_poll_env_tickets() {
  [ -f "$_MP_LIB_DIR/env-tickets.sh" ] || return 0
  timeout 30 bash "$_MP_LIB_DIR/env-tickets.sh" "$@" >&2 </dev/null || true
  return 0
}

# ── merge_poll_sweep ──────────────────────────────────────────────────────────
# Usage: merge_poll_sweep RUNS_FILE [TID]
# The poll pass (_merge_poll_observe), then merge_poll_close_merged over what
# is now on record. Always exits 0 — every step is fail-soft.
merge_poll_sweep() {
  if _merge_poll_control && [ -z "${MERGE_POLL_CONTROL_FILE:-}" ]; then
    echo "merge-poll: FLEET_CONTROL_FACTS_DIR is set and this is not fleetd's sweep; nothing observed or closed (fleetd's sweep does both)" >&2
    return 0
  fi
  _merge_poll_observe "$@" || true
  # Under the control rules fleetd names every pull request to read itself.
  _merge_poll_control || _merge_poll_observe_others "$@" || true
  merge_poll_close_merged "$@" || true
  # environment-branches D5: fleetd's own merge, and every retry of a
  # failed environment ticket, are picked up here (one sweep later).
  if [ -n "${2:-}" ]; then
    _merge_poll_env_tickets run "$2" --log-file "$(dirname "$1")/${2}-pipeline.log"
  else
    _merge_poll_env_tickets sweep --log-dir "$(dirname "$1")"
  fi
  return 0
}

# ── _merge_poll_observe ───────────────────────────────────────────────────────
# Usage: _merge_poll_observe RUNS_FILE [TID]
# One pass over merge_poll_candidates: skips recently-polled candidates
# (< MERGE_POLL_MIN_INTERVAL_SECS since their last merge event), emits
# state:"stale" for candidates whose run ended more than
# MERGE_POLL_MAX_AGE_DAYS ago, emits state:"unknown-repo" once for a
# candidate with no resolvable repo, and otherwise calls merge_poll_one and
# appends its event. Always exits 0 — every step is fail-soft.
_merge_poll_observe() {
  local runs_file="$1" only_tid="${2:-}"
  [ -n "$runs_file" ] && [ -f "$runs_file" ] || return 0

  if _merge_poll_control; then
    # The given-up pairs do not depend on runs.jsonl's candidates (R4-3).
    _merge_poll_observe_given_up "$runs_file" "$only_tid" || true
  fi

  local candidates
  candidates=$(merge_poll_candidates "$runs_file") || return 0
  [ -n "$candidates" ] && [ "$candidates" != "[]" ] || return 0

  local now_epoch max_age_secs
  now_epoch=$(date +%s)
  max_age_secs=$((MERGE_POLL_MAX_AGE_DAYS * 86400))

  local cand
  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    local c_tid c_pr_num c_pr_repo c_ended c_last_merge_ts
    c_tid=$(jq -r '.tid // empty' <<<"$cand" 2>/dev/null) || true
    [ -n "$only_tid" ] && [ "$c_tid" != "$only_tid" ] && continue
    c_pr_num=$(jq -r '.pr.pr // empty' <<<"$cand" 2>/dev/null) || true
    c_pr_repo=$(jq -r '.pr.repo // empty' <<<"$cand" 2>/dev/null) || true
    c_ended=$(jq -r '.run_ended_at // empty' <<<"$cand" 2>/dev/null) || true
    c_last_merge_ts=$(jq -r '.last_merge_observed_at // empty' <<<"$cand" 2>/dev/null) || true

    local is_stale=0
    if [ -n "$c_ended" ]; then
      local ended_epoch
      ended_epoch=$(date -d "$c_ended" +%s 2>/dev/null || echo 0)
      if [ "$ended_epoch" -gt 0 ] 2>/dev/null && [ $((now_epoch - ended_epoch)) -gt "$max_age_secs" ]; then
        is_stale=1
      fi
    fi

    if _merge_poll_control; then
      # Under the control rules the age rule comes first, in or out of the
      # set: a pair fleetd never verifies would otherwise be retried for
      # good. Control file first; nothing else when that append fails.
      if [ "$is_stale" = 1 ]; then
        local ctl_stale_ev
        ctl_stale_ev=$(_merge_poll_stale_ev "$c_tid" "$c_pr_num" "$c_pr_repo") || continue
        _merge_poll_control_append "$c_tid" "$c_pr_repo" "$c_pr_num" "$ctl_stale_ev" || continue
        runs_append "$runs_file" "$ctl_stale_ev"
        continue
      fi
      if ! _merge_poll_in_set "$c_tid" "$c_pr_repo" "$c_pr_num"; then
        # A given-up ticket's own pair is observed below, by itself (R4-3).
        echo "merge-poll: $c_tid ${c_pr_repo:-?}#${c_pr_num:-?} is not in fleetd's verified set; skipped" >&2
        continue
      fi
    fi
    if [ -z "$c_pr_repo" ]; then
      local unknown_ev
      unknown_ev=$(jq -nc --arg tid "$c_tid" --argjson pr "${c_pr_num:-null}" \
        '{kind:"merge",tid:$tid,pr:$pr,repo:null,state:"unknown-repo",merged_at:null,merge_sha:null,observed_at:(now|strftime("%Y-%m-%dT%H:%M:%SZ"))}')
      runs_append "$runs_file" "$unknown_ev"
      continue
    fi

    if [ -n "$c_last_merge_ts" ]; then
      local last_epoch
      last_epoch=$(date -d "$c_last_merge_ts" +%s 2>/dev/null || echo 0)
      if [ "$last_epoch" -gt 0 ] 2>/dev/null && [ $((now_epoch - last_epoch)) -lt "$MERGE_POLL_MIN_INTERVAL_SECS" ]; then
        continue
      fi
    fi

    if [ "$is_stale" = 1 ]; then
      local stale_ev
      stale_ev=$(_merge_poll_stale_ev "$c_tid" "$c_pr_num" "$c_pr_repo")
      runs_append "$runs_file" "$stale_ev"
      continue
    fi

    _merge_poll_record "$runs_file" "$c_tid" "$c_pr_num" "$c_pr_repo" || continue
  done < <(jq -c '.[]' <<<"$candidates" 2>/dev/null || true)

  return 0
}

# _merge_poll_observe_others <runs file> [TID] — the other pull requests of a
# multi-repo ticket (GitHub #1075). The `run` event names one; each other one
# ticket_pipeline_pr_refs names in the ticket's log (beside the runs file) is
# read too and recorded with `multi: true`, since ticket_pipeline_merge_state
# needs all of them merged. Same limits as a candidate: not once it is merged
# (or was closed after the run), not within MERGE_POLL_MIN_INTERVAL_SECS, not
# when the run ended more than MERGE_POLL_MAX_AGE_DAYS ago. At most
# MERGE_POLL_OTHERS_PER_SWEEP are read per sweep, in a random order, so they
# cannot use up the caller's time limit. Always rc 0.
MERGE_POLL_OTHERS_PER_SWEEP=4
_merge_poll_observe_others() {
  local runs_file="$1" only_tid="${2:-}" runs_view workspace now_epoch
  [ -n "$runs_file" ] && [ -f "$runs_file" ] && wz_view "$runs_file" || return 0
  runs_view="$_WZ_PATH"
  declare -f ticket_pipeline_pr_refs >/dev/null 2>&1 || return 0
  workspace=$(cd "$(dirname "$runs_file")" 2>/dev/null && pwd) || return 0
  now_epoch=$(date +%s)

  local t ended main log refs n r at seen due="" read_n=0
  while IFS=$'\t' read -r t ended main; do
    [ -n "$t" ] || continue
    [ -z "$only_tid" ] || [ "$t" = "$only_tid" ] || continue
    if [ "$ended" != - ]; then
      at=$(date -d "$ended" +%s 2>/dev/null) || at=0
      [ "$at" -eq 0 ] || [ $((now_epoch - at)) -le $((MERGE_POLL_MAX_AGE_DAYS * 86400)) ] || continue
    fi
    log="$workspace/$t-pipeline.log"
    [ -f "$log" ] && [ ! -L "$log" ] || continue
    refs=$(ticket_pipeline_pr_refs "$log") || continue
    while IFS=$'\t' read -r _ n r; do
      [ -n "$r" ] && [ "$r#$n" != "$main" ] || continue
      [[ "$r" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
      seen=$(jq -rRs --arg t "$t" --arg r "$r" --arg n "$n" --arg ended "$ended" '
        [split("\n")[] | fromjson? | objects
          | select(.kind == "merge" and .tid == $t and .repo == $r and ((.pr // "") | tostring) == $n)]
        | if any(.[]; .state == "merged"
            or (.state == "closed" and ((.observed_at // "") | tostring) >= $ended))
          then "terminal"
          else (map(.observed_at // "" | strings) | max // "") end' "$runs_view" 2>/dev/null) || seen=""
      [ "$seen" != terminal ] || continue
      if [ -n "$seen" ]; then
        at=$(date -d "$seen" +%s 2>/dev/null) || at=0
        [ "$at" -eq 0 ] || [ $((now_epoch - at)) -ge "$MERGE_POLL_MIN_INTERVAL_SECS" ] || continue
      fi
      due="$due$t"$'\t'"$r"$'\t'"$n"$'\n'
    done <<<"$refs"
  done < <(jq -rRs '
    [split("\n")[] | fromjson? | objects | select(.kind == "run")
      | select((.tid // "") | strings | test("^[A-Za-z0-9_-]+$"))]
    | group_by(.tid)[] | last
    | [.tid, ((.ended_at // "-") | tostring),
       (if .pr == null then "-" else "\(.pr.repo? // "")#\(.pr.pr? // "")" end)] | @tsv' "$runs_view" 2>/dev/null || true)
  [ -n "$due" ] || return 0
  while IFS=$'\t' read -r t r n; do
    [ -n "$t" ] && [ "$read_n" -lt "$MERGE_POLL_OTHERS_PER_SWEEP" ] || break
    read_n=$((read_n + 1))
    _merge_poll_record "$runs_file" "$t" "$n" "$r" multi || true
  done < <(printf '%s' "$due" | _merge_poll_shuffle)
  return 0
}

# _merge_poll_record <runs file> <tid> <pr number> <repo> [multi] — one read of the
# pull request (merge_poll_one); its observation goes to the control file
# first (control rules on: when that append fails nothing else is
# written, rc 1), then to runs.jsonl, and a merged one emits pr-merged. With
# `multi` the event carries `multi: true`.
# rc 1 when nothing was recorded.
_merge_poll_record() {
  local runs_file="$1" c_tid="$2" c_pr_num="$3" c_pr_repo="$4"
  local merge_event
  merge_event=$(merge_poll_one "$c_tid" "$c_pr_num" "$c_pr_repo") || return 1
  [ -n "$merge_event" ] || return 1
  if [ "${5:-}" = multi ]; then
    merge_event=$(jq -c '. + {multi: true}' <<<"$merge_event") || return 1
  fi
  if _merge_poll_control; then
    # The control copy (D12), written first: what merge_poll_close_merged
    # closes from. When it fails nothing else is written, and the
    # candidate is observed again at the next sweep.
    _merge_poll_control_append "$c_tid" "$c_pr_repo" "$c_pr_num" "$merge_event" || return 1
  fi
  runs_append "$runs_file" "$merge_event"

  # Dual-write (tracker-event-vocabulary-and-emitter): pr-merged{pr,sha}.
  # Source of truth is this exact runs.jsonl merge event — pr/sha are read
  # straight out of it, never independently reconstructed — and this site
  # runs strictly after META|outcome, since merge_poll_candidates only
  # ever surfaces a tid whose own `run` event (itself written post-outcome
  # by pipeline-finalize.sh) already exists. A given-up pair (fleetd's
  # sweep only) is a ticket whose merge fleetd left for a person.
  if [ "$(jq -r '.state // empty' <<<"$merge_event" 2>/dev/null)" = "merged" ] &&
    declare -f emit_event >/dev/null 2>&1; then
    local _pm_pr _pm_sha
    _pm_pr=$(jq -r '.pr // empty' <<<"$merge_event" 2>/dev/null)
    _pm_sha=$(jq -r '.merge_sha // empty' <<<"$merge_event" 2>/dev/null)
    # FLEET_PIPELINE_LOG_DIR is overridden to this call only, to the
    # directory RUNS_FILE actually lives in — a caller invoking this sweep
    # (fleetd's periodic sweep, the CLI entrypoint) may not have that env
    # var set to match, and every outbox writer for a ticket must resolve
    # the identical directory.
    FLEET_PIPELINE_LOG_DIR="$(dirname "$runs_file")" \
      emit_event "$c_tid" pr-merged \
      "$(jq -nc --argjson pr "${_pm_pr:-null}" --arg sha "${_pm_sha:-}" \
        '{pr: $pr, sha: (if $sha == "" then null else $sha end)}')" 2>/dev/null || true
  fi
  return 0
}

# _merge_poll_observe_given_up <runs file> [TID] — control rules only. Each
# pair in MERGE_POLL_CONTROL_GIVEN_UP that is not in the verified set is
# observed by itself (R4-3): skipped when the control file already holds a
# merged observation of it, or a closed one made at or after its <since>
# (merge_poll_close_merged closes from a merged one; a closed one of an
# earlier epoch says nothing of a reopen since, R5 nit), or one younger
# than MERGE_POLL_MIN_INTERVAL_SECS. At most MERGE_POLL_GIVEN_UP_PER_SWEEP
# (default 2) of the pairs left are read per sweep, picked in a random
# order (R5 nit): the reads come before the candidates and the close pass
# inside fleetd's 60 s helper timeout (each `gh` call has its own 20 s
# limit), so many given-up pairs must not use it up, and a pair whose read
# keeps failing must not keep the others from being read. The order comes
# from awk's rand() (no `shuf` on macOS, R6 nit). A cap that is not a whole
# number above 0 is the default: 0 would read no given-up pair at all (R6
# nit). fleetd stops passing a pair 14 days after the give-up. Always rc 0.
MERGE_POLL_GIVEN_UP_PER_SWEEP="${MERGE_POLL_GIVEN_UP_PER_SWEEP:-2}"
_merge_poll_observe_given_up() {
  local runs_file="$1" only_tid="${2:-}" item t rest r n since
  local cfile="${MERGE_POLL_CONTROL_FILE:-}"
  [ -n "${MERGE_POLL_CONTROL_GIVEN_UP:-}" ] || return 0
  [ -n "$cfile" ] || return 0
  local now_epoch due=""
  now_epoch=$(date +%s)
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    t="${item%%:*}"
    rest="${item#*:}"
    r="${rest%%:*}"
    rest="${rest#*:}"
    n="${rest%%:*}"
    since="${rest#*:}"
    [[ "$t" =~ ^[A-Za-z0-9_-]+$ ]] || continue
    [[ "$r" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || continue
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    [[ "$since" =~ $_MP_TS_RE ]] || continue
    [ -z "$only_tid" ] || [ "$t" = "$only_tid" ] || continue
    _merge_poll_in_set "$t" "$r" "$n" && continue
    local seen=""
    if [ -f "$cfile" ] && [ ! -L "$cfile" ]; then
      seen=$(jq -rRs --arg t "$t" --arg r "$r" --argjson n "$n" --arg since "$since" '
        [split("\n")[] | fromjson? | objects
          | select(.kind == "merge" and .tid == $t and .repo == $r and .pr == $n)]
        | if any(.[]; .state == "merged"
            or (.state == "closed" and ((.observed_at // "") | strings) >= $since))
          then "terminal"
          else (map(.observed_at // "" | strings) | max // "") end' "$cfile" 2>/dev/null) || seen=""
    fi
    [ "$seen" = "terminal" ] && continue
    if [ -n "$seen" ]; then
      local last_epoch
      last_epoch=$(date -d "$seen" +%s 2>/dev/null || echo 0)
      if [ "$last_epoch" -gt 0 ] 2>/dev/null && [ $((now_epoch - last_epoch)) -lt "$MERGE_POLL_MIN_INTERVAL_SECS" ]; then
        continue
      fi
    fi
    due="$due$t"$'\t'"$r"$'\t'"$n"$'\n'
  done < <(printf '%s\n' "${MERGE_POLL_CONTROL_GIVEN_UP}" | tr ',' '\n')
  [ -n "$due" ] || return 0
  local read_n=0 cap="$MERGE_POLL_GIVEN_UP_PER_SWEEP"
  [[ "$cap" =~ ^[1-9][0-9]*$ ]] || cap=2
  while IFS=$'\t' read -r t r n; do
    [ -n "$t" ] || continue
    [ "$read_n" -lt "$cap" ] || break
    read_n=$((read_n + 1))
    _merge_poll_record "$runs_file" "$t" "$n" "$r" || true
  done < <(printf '%s' "$due" | _merge_poll_shuffle)
  return 0
}

# _merge_poll_shuffle — stdin lines in a random order (awk rand(), seeded
# from the time and the shell's pid: portable where `shuf` is missing).
_merge_poll_shuffle() {
  awk -v seed="$$" 'BEGIN { srand(); srand(srand() + seed) } { printf "%.9f\t%s\n", rand(), $0 }' |
    sort -k1,1 | cut -f2-
}

# ── merge_poll_later_run ──────────────────────────────────────────────────────
# Usage: merge_poll_later_run TID RUNS_FILE   (CLI: merge-poll.sh --later-run)
# For pipeline-finalize.sh at the end of a run that made no pull request of
# its own, of a ticket whose log names one from an earlier run
# (plugin-repo-split 2.6). merge_poll_candidates takes a ticket's latest run
# event, and that event now has pr:null, so the sweep no longer reads the
# earlier pull request. Without this a person's merge made after the first run
# ended is never recorded on a host with no fleetd, however often the ticket
# is run again.
#
# Each pull request the ticket's log names (ticket_pipeline_pr_refs for a
# multi-repo ticket, else ticket_pipeline_pr_ref with its repository) is read
# from GitHub once and its observation appended, as the sweep does
# (_merge_poll_record: a merged one emits pr-merged). Not read:
#   - a pair runs.jsonl already holds a `merged` observation of;
#   - a pair observed less than MERGE_POLL_MIN_INTERVAL_SECS ago;
#   - a number or repository that is not a plain number and owner/repo.
# Then merge_poll_close_merged runs for the ticket, under its own three
# conditions, and the environment tickets step as in the sweep. A ticket in
# UAT is not moved: its merge is now on record, so the person's UAT step
# (uat-pass) is no longer refused.
# Under the control rules (FLEET_CONTROL_FACTS_DIR set) nothing is read:
# fleetd names every pull request to read itself. Always returns 0.
merge_poll_later_run() {
  local tid="${1:-}" runs_file="${2:-}"
  [[ "$tid" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || return 0
  [ -n "$runs_file" ] && [ -f "$runs_file" ] && [ ! -L "$runs_file" ] || return 0
  if _merge_poll_control; then
    echo "merge-poll: FLEET_CONTROL_FACTS_DIR is set; an earlier run's pull request of $tid is read by fleetd's sweep, not here" >&2
    return 0
  fi
  declare -f ticket_pipeline_pr_ref >/dev/null 2>&1 || return 0
  local workspace log pairs ref n repo
  workspace=$(cd "$(dirname "$runs_file")" 2>/dev/null && pwd) || return 0
  runs_file="$workspace/$(basename "$runs_file")"
  log="$workspace/$tid-pipeline.log"
  pairs=$(ticket_pipeline_pr_refs "$log" 2>/dev/null | cut -f2,3) || pairs=""
  local multi=""
  if [ "$(grep -c . <<<"$pairs")" -ge 2 ]; then
    multi=multi
  else
    ref=$(ticket_pipeline_pr_ref "$log" 2>/dev/null) || ref=""
    n=$(printf '%s\n' "$ref" | cut -f2)
    repo=$(printf '%s\n' "$ref" | cut -f3)
    if [ -n "$n" ] && [ -z "$repo" ]; then
      repo=$(ticket_pipeline_pr_repo "$log" "$n" 2>/dev/null |
        awk -F'\t' '$1 == "one" { print $2 }') || repo=""
    fi
    pairs=""
    [ -z "$n" ] || pairs="$n"$'\t'"$repo"
  fi
  [ -n "$pairs" ] || return 0

  local now_epoch seen last last_epoch
  now_epoch=$(date +%s)
  wz_view "$runs_file" || return 0
  while IFS=$'\t' read -r n repo; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
    # "merged" when a merged observation of the pair is on record, else the
    # time of its latest observation (empty: never observed).
    seen=$(jq -rRs --arg tid "$tid" --arg repo "$repo" --argjson pr "$n" '
      [split("\n")[] | fromjson? | objects
        | select(.kind == "merge" and .tid == $tid and .pr == $pr and .repo == $repo)]
      | if any(.[]; .state == "merged") then "merged"
        else (map(.observed_at // "" | strings) | max // "") end' "$_WZ_PATH" 2>/dev/null) || seen=""
    [ "$seen" != merged ] || continue
    if [ -n "$seen" ]; then
      last_epoch=$(date -d "$seen" +%s 2>/dev/null || echo 0)
      if [ "$last_epoch" -gt 0 ] 2>/dev/null && [ $((now_epoch - last_epoch)) -lt "$MERGE_POLL_MIN_INTERVAL_SECS" ]; then
        continue
      fi
    fi
    _merge_poll_record "$runs_file" "$tid" "$n" "$repo" $multi || true
  done <<<"$pairs"

  merge_poll_close_merged "$runs_file" "$tid" || true
  _merge_poll_env_tickets run "$tid" --log-file "$log"
  return 0
}

# ── merge_poll_observe_pair ───────────────────────────────────────────────────
# Usage: merge_poll_observe_pair TID OWNER/REPO NUMBER RUNS_FILE
# A person's one step after a merge fleetd left to them (control-recorded-
# facts slice 5 review rounds 6 and 7, R6-1, R6-5, R7-3, R7-4, R7-6; CLI:
# merge-poll.sh --observe). Run it from the tickets root, with REPOS_ROOT set.
#
# It closes on GitHub's fresh answer only, never on what runs.jsonl already
# holds:
#   1. REPOS_ROOT must be set (exit 2, nothing read or written).
#   2. The ticket log's pull request (ticket_pipeline_pr_ref: the latest
#      META|pr-created, else PR-REVIEW|checkout-pr) must be exactly NUMBER,
#      and its repository (that record's repo, else ticket_pipeline_pr_repo)
#      exactly OWNER/REPO (a multi-repo ticket: one of the pairs
#      ticket_pipeline_pr_refs names). Otherwise exit 1, nothing read or written: record
#      the merged one first (META|pr-created {"pr":N,"repo":"o/r"}).
#   3. The pull request is read from GitHub (merge_poll_one) and that
#      observation is appended to runs.jsonl (a pr-merged event when it is
#      merged). When the fresh read is not `merged`, exit 1 ("not merged
#      yet") and nothing is closed, whatever runs.jsonl already holds. Every
#      other pull request of a multi-repo ticket is read the same way, and
#      one that is not merged means nothing is closed.
#   4. Only then merge_poll_close_merged runs for the ticket. The fresh
#      `merged` observation is what ticket_pipeline_merge_state reads first
#      (over an earlier `open` or `closed` one and any META|manual-merge
#      line), so the ticket moves to Done and its blocked-by dependents are
#      released.
# Today's rule, as any person's own run (design D4): the control settings
# are not used, and the control copy of the observations is not written.
# Refused in an agent session or a fleetd worker and without a terminal
# (human-terminal.sh), so a worker cannot close its own ticket with it.
# Prints OBSERVED=<state>, MERGED_AT=<GitHub's merged_at> and
# MERGE_STATE=<ticket_pipeline_merge_state> (the last two only when GitHub
# says merged) and STAGE=<manifest stage> once GitHub was read. There is no
# epoch check: MERGED_AT is printed so the person sees when the merge was.
# What the ticket log and the manifest hold is a worker's text: a repository
# is printed only as a plain owner/repo and a stage only from the known
# stage words (R8-3). Exit 0 when the ticket is Done afterwards, 1 when it
# is not (or step 2 refused), 2 usage or REPOS_ROOT unset, 3 the pull request
# could not be read or its observation is not in RUNS_FILE afterwards (R8-2:
# nothing closed), 4 refused.
merge_poll_observe_pair() {
  local tid="${1:-}" repo="${2:-}" n="${3:-}" runs_file="${4:-}"
  if ! [[ "$tid" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] ||
    ! [[ "$repo" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
    ! [[ "$n" =~ ^[1-9][0-9]*$ ]] || [ -z "$runs_file" ] || [ ! -f "$runs_file" ] || [ -L "$runs_file" ]; then
    echo "Usage: merge-poll.sh --observe TID OWNER/REPO NUMBER RUNS_FILE (an existing runs.jsonl)" >&2
    return 2
  fi
  if [ -z "${REPOS_ROOT:-}" ] || [ ! -d "$REPOS_ROOT" ]; then
    echo "merge-poll: REPOS_ROOT is not set (or not a directory); run this from the tickets root, with REPOS_ROOT set. Nothing read or written." >&2
    return 2
  fi
  if ! declare -f human_terminal_require >/dev/null 2>&1; then
    # shellcheck source=human-terminal.sh
    source "$_MP_LIB_DIR/human-terminal.sh" 2>/dev/null || {
      echo "merge-poll: human-terminal.sh not found; refusing" >&2
      return 4
    }
  fi
  human_terminal_require merge-poll "record a pull request's merge for $tid" || return 4
  (
    unset FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS MERGE_POLL_CONTROL_GIVEN_UP
    local ev state workspace merge_state stage pr_ref log_n log_repo
    workspace=$(cd "$(dirname "$runs_file")" 2>/dev/null && pwd) || {
      echo "merge-poll: the folder of $runs_file cannot be read; nothing recorded" >&2
      exit 2
    }
    runs_file="$workspace/$(basename "$runs_file")"
    # The ticket log's own pull request, number and repository, exactly.
    pr_ref=$(ticket_pipeline_pr_ref "$workspace/$tid-pipeline.log" 2>/dev/null) || pr_ref=""
    log_n=$(printf '%s\n' "$pr_ref" | cut -f2)
    log_repo=$(printf '%s\n' "$pr_ref" | cut -f3)
    if [ -n "$log_n" ] && [ -z "$log_repo" ]; then
      log_repo=$(ticket_pipeline_pr_repo "$workspace/$tid-pipeline.log" "$log_n" 2>/dev/null |
        awk -F'\t' '$1 == "one" { print $2 }') || log_repo=""
    fi
    # A multi-repo ticket: any pull request it needs (#1075). Not when one of
    # the recorded repositories is no plain owner/repo: then the rule above.
    local needed
    # A list that cannot be read is never "no other pull request".
    needed=$(ticket_pipeline_pr_refs "$workspace/$tid-pipeline.log" 2>/dev/null) || {
      echo "merge-poll: the pull requests of $tid cannot be read from its log; nothing read or recorded" >&2
      exit 3
    }
    needed=$(cut -f2,3 <<<"$needed")
    if grep -qxF -- "$n"$'\t'"$repo" <<<"$needed" &&
      ! grep -qvE $'^[0-9]+\t[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$' <<<"$needed"; then
      log_n="$n" log_repo="$repo"
    fi
    if [ "$log_n" != "$n" ] || [ "$log_repo" != "$repo" ]; then
      local named
      if [ -z "$log_n" ] || [ -z "$log_repo" ]; then
        named="no pull request with its repository"
      else
        # log_n is digits only (ticket_pipeline_pr_ref); the repository is
        # a worker's text, printed only as a plain owner/repo (R8-3).
        named="pull request $(_merge_poll_plain_repo "$log_repo")#$log_n, not $repo#$n"
      fi
      echo "merge-poll: the log of $tid names $named; nothing read or recorded. When $repo#$n is the ticket's merged pull request, record it in the ticket log first (META|pr-created {\"pr\":$n,\"repo\":\"$repo\"}) and run this again." >&2
      exit 1
    fi
    ev=$(merge_poll_one "$tid" "$n" "$repo") || ev=""
    if [ -z "$ev" ]; then
      echo "merge-poll: $repo#$n could not be read from GitHub; nothing recorded" >&2
      exit 3
    fi
    # `multi` on a multi-repo ticket: this merge must not end the polling of
    # the pull request the run event names.
    if [ "$(grep -c . <<<"$needed")" -ge 2 ]; then
      ev=$(jq -c '. + {multi: true}' <<<"$ev") || exit 3
    fi
    # The fresh observation must be in the file afterwards (R8-2):
    # runs_append returns 0 on a lock timeout or a failed write, and then an
    # older `merged` record (which a worker can write) would decide the
    # merge state. Not on record: nothing closes.
    # A refused file counts as 0 both times: nothing closes.
    if ! _merge_poll_append_seen "$runs_file" "$ev"; then
      echo "merge-poll: the observation of $repo#$n was not written to $runs_file; nothing closed. Run this again." >&2
      exit 3
    fi
    state=$(jq -r '.state // empty' <<<"$ev" 2>/dev/null) || state=""
    if [ "$state" = merged ]; then
      if declare -f emit_event >/dev/null 2>&1; then
        FLEET_PIPELINE_LOG_DIR="$workspace" \
          emit_event "$tid" pr-merged \
          "$(jq -nc --argjson pr "$n" --arg sha "$(jq -r '.merge_sha // empty' <<<"$ev")" \
            '{pr: $pr, sha: (if $sha == "" then null else $sha end)}')" 2>/dev/null || true
      fi
      # A multi-repo ticket: GitHub's fresh answer for every other pull
      # request too, never what runs.jsonl holds (#1075).
      local all_merged=true o_n o_repo o_ev o_state
      while IFS=$'\t' read -r o_n o_repo; do
        [ -n "$o_repo" ] && [ "$o_repo#$o_n" != "$repo#$n" ] || continue
        [ "$(grep -c . <<<"$needed")" -ge 2 ] || continue
        # Only a plain owner/repo reaches gh; anything else stays not merged.
        o_ev="" o_state=""
        if [[ "$o_repo" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && [[ "$o_n" =~ ^[1-9][0-9]*$ ]]; then
          o_ev=$(merge_poll_one "$tid" "$o_n" "$o_repo") || o_ev=""
        fi
        if [ -n "$o_ev" ] && o_ev=$(jq -c '. + {multi: true}' <<<"$o_ev" 2>/dev/null); then
          o_state=$(jq -r '.state // empty' <<<"$o_ev" 2>/dev/null) || o_state=""
          _merge_poll_append_seen "$runs_file" "$o_ev" || o_state="$o_state, but that was not written to the runs file"
        fi
        if [ "$o_state" != merged ]; then
          all_merged=false
          echo "merge-poll: $tid also needs $(_merge_poll_plain_repo "$o_repo")#$o_n, which is not merged (GitHub says ${o_state:-unreadable}); nothing closed. Run this again after it is merged." >&2
        fi
      done <<<"$needed"
      # GitHub's fresh answer is `merged` for exactly the log's pull
      # request(s): only now may anything close.
      if [ "$all_merged" = true ]; then
        merge_poll_close_merged "$runs_file" "$tid" || true
      fi
    fi
    merge_state=$(ticket_pipeline_merge_state "$tid" "$workspace" 2>/dev/null) || true
    stage=$(get_ticket_manifest_field "$tid" stage 2>/dev/null) || stage=""
    local shown_stage merged_at
    shown_stage=$(_merge_poll_plain_stage "$stage")
    echo "OBSERVED=$state"
    if [ "$state" = merged ]; then
      merged_at=$(jq -r '.merged_at // empty' <<<"$ev" 2>/dev/null) || merged_at=""
      [[ "$merged_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || merged_at="(unknown)"
      echo "MERGED_AT=$merged_at"
      echo "MERGE_STATE=$merge_state"
    fi
    echo "STAGE=$shown_stage"
    [ "$state" = merged ] && [ "$stage" = Done ] && exit 0
    if [ "$state" != merged ]; then
      echo "merge-poll: $repo#$n is not merged yet (GitHub says ${state:-unknown}); nothing closed. Run this again after it is merged." >&2
    elif [ "$merge_state" = not-complete ]; then
      echo "merge-poll: the run of $tid has not ended; run this again after it does." >&2
    elif [ -z "$stage" ]; then
      echo "merge-poll: no manifest stage for $tid under REPOS_ROOT=$REPOS_ROOT; check REPOS_ROOT." >&2
    else
      echo "merge-poll: $tid is not Done (merge state ${merge_state:-unknown}, stage $shown_stage); it closes only from Review with a passing review." >&2
    fi
    exit 1
  )
}

# _merge_poll_append_seen <runs file> <event> — append and check that it is in
# the file afterwards (R8-2). rc 1 when it is not.
_merge_poll_append_seen() {
  local before after
  wz_view "$1" || true
  before=$(grep -cxF -- "$2" "$_WZ_PATH" 2>/dev/null) || before=0
  runs_append "$1" "$2" || true
  wz_view "$1" || true
  after=$(grep -cxF -- "$2" "$_WZ_PATH" 2>/dev/null) || after=0
  [ "$after" -gt "$before" ]
}

# _merge_poll_plain_repo <text> — the text when it is a plain owner/repo,
# else a placeholder: a worker-written repository never reaches a person's
# terminal with an escape sequence or free text in it (R8-3).
_merge_poll_plain_repo() {
  if [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    printf '%s' "$1"
  else
    printf '%s' "(not a plain owner/repo)"
  fi
}

# _merge_poll_plain_stage <text> — a known stage word (workflow.json's
# stages), `(none)` when empty, else a placeholder (R8-3).
_merge_poll_plain_stage() {
  case "${1:-}" in
  Backlog | Blocked | Todo | Approve | Ready | Review | UAT | Done | Canceled) printf '%s' "$1" ;;
  "") printf '%s' "(none)" ;;
  *) printf '%s' "(not a known stage)" ;;
  esac
}

# ── CLI entrypoint ────────────────────────────────────────────────────────────
# Usage: merge-poll.sh [--tid TID] RUNS_FILE
#        merge-poll.sh --observe TID OWNER/REPO NUMBER RUNS_FILE
#        merge-poll.sh --later-run TID RUNS_FILE

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  if [ "${1:-}" = --observe ]; then
    shift
    merge_poll_observe_pair "$@"
    exit $?
  fi
  if [ "${1:-}" = --later-run ]; then
    shift
    merge_poll_later_run "$@"
    exit $?
  fi
  _MP_TID=""
  while [ $# -gt 0 ]; do
    case "$1" in
    --tid)
      _MP_TID="$2"
      shift 2
      ;;
    *)
      _MP_RUNS_FILE="$1"
      shift
      ;;
    esac
  done

  if [ -z "${_MP_RUNS_FILE:-}" ]; then
    echo "Usage: merge-poll.sh [--tid TID] RUNS_FILE" >&2
    exit 1
  fi

  merge_poll_sweep "$_MP_RUNS_FILE" "$_MP_TID"
fi
