#!/usr/bin/env bash
# Fleet dispatch script — enqueues planned child tickets from initiative epics.
#
# Reads an initiative epic from Linear, validates state:execution label,
# finds child tickets with planned label in Backlog state, resolves
# blocked-by dependencies, and writes to the spawn queue JSONL for
# consumption by fleet-monitor.sh.
#
# NOTE: Does NOT set -euo pipefail — this is a sourceable library.
# Callers are responsible for shell flags.
#
# tracker-client-consolidation: any Linear read routes through
# ticket-auto-pipeline/lib/linear-api.sh's client functions — no direct curl
# to the tracker endpoint from this file. The former `_fleet_linear_query`
# generic-query helper is gone; it was the transport this consolidation
# removes. tracker-planner-and-fallback-cutover (3.9) made epic/child
# enumeration and eligibility manifest-only; the two live reads still made
# here are `get_issue` (priority ordering only — out of the manifest schema
# by design) and `get_parent_with_children` (the stop path's children query,
# a fail-closed pin guarantee independent of dispatch's own enumeration).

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
    wz_view_scan() { :; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

_DISPATCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source config for state-directory resolver (used for queue path construction)
if [ -f "$_DISPATCH_DIR/fleet-config.sh" ]; then
  source "$_DISPATCH_DIR/fleet-config.sh"
fi

# Source linear-api.sh from canonical path (synced by ticket-auto-pipeline SessionStart hook)
# linear-api.sh sets `set -eo pipefail` and never restores it; fleet-* libs
# are sourceable and must not mutate the caller's shell flags (the monitor
# loop sources this file and relies on no -e). Snapshot + restore around it.
if ! declare -f get_issue >/dev/null 2>&1; then
  _fd_saved_opts=$(set +o)
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    if _lp=$(fleet_script_root_lib linear-api.sh); then source "$_lp/linear-api.sh"; fi
  else
    for _lp in "$HOME/.claude/skills/lib/linear-api.sh" "$_DISPATCH_DIR/../../ticket-auto-pipeline/lib/linear-api.sh"; do
      [ -f "$_lp" ] && source "$_lp" && break
    done
  fi
  # trust-ok: the text is this shell's own `set +o` output, saved above
  eval "$_fd_saved_opts" 2>/dev/null || true
fi

# Source epic-branch.sh and its transitive deps for epic branch lifecycle ops.
# planned-ticket-check.sh → branch-directive-check.sh → epic-branch.sh.
# Two candidate locations: the monorepo checkout (../../) and the installed
# plugin layout, where the ticket-auto-pipeline SessionStart hook syncs its
# libs to ~/.claude/skills/lib. Without the second, dispatch silently skips
# the epic branch precondition in installed deployments.
if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
  # The script root only. A file missing there is said once and not looked
  # for elsewhere (dispatch then stops an epic whose manifest names a branch).
  if ! declare -f ensure_epic_branch >/dev/null 2>&1; then
    if _TAP_LIB=$(fleet_script_root_lib planned-ticket-check.sh branch-directive-check.sh epic-branch.sh); then
      source "$_TAP_LIB/planned-ticket-check.sh"
      source "$_TAP_LIB/branch-directive-check.sh"
      source "$_TAP_LIB/epic-branch.sh"
    fi
  fi
else
  for _TAP_LIB in "$_DISPATCH_DIR/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
    if declare -f ensure_epic_branch >/dev/null 2>&1; then
      break
    fi
    [ -f "$_TAP_LIB/planned-ticket-check.sh" ] && source "$_TAP_LIB/planned-ticket-check.sh"
    [ -f "$_TAP_LIB/branch-directive-check.sh" ] && source "$_TAP_LIB/branch-directive-check.sh"
    [ -f "$_TAP_LIB/epic-branch.sh" ] && source "$_TAP_LIB/epic-branch.sh"
  done
fi

# control_git: the read-only wrapper this file's own repository checks go
# through (ticket-auto-pipeline lib/control-git.sh, 0.202.0; control-trust-audit
# S8). epic-branch.sh sources it when it ships beside it. With an older
# pipeline lib the name is missing: the stand-in below never runs git in its
# place, says so once here, and fleet_dispatch_initiative refuses the epic
# (CONTROL_GIT_UNAVAILABLE) rather than enqueue children with no branch check.
_FLEET_CONTROL_GIT_MISSING=0
if ! declare -f _control_git_refuse >/dev/null 2>&1; then
  if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
    # shellcheck source=../../ticket-auto-pipeline/lib/control-git.sh
    if _TAP_LIB=$(fleet_script_root_lib control-git.sh); then source "$_TAP_LIB/control-git.sh"; fi
  else
    for _TAP_LIB in "$_DISPATCH_DIR/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
      if [ -f "$_TAP_LIB/control-git.sh" ]; then
        # shellcheck source=../../ticket-auto-pipeline/lib/control-git.sh
        source "$_TAP_LIB/control-git.sh"
        break
      fi
    done
  fi
fi
# _control_git_refuse is defined by the real file only: a pipeline lib that
# found no control-git.sh beside it defines a stand-in control_git, which is
# still "missing" here.
if ! declare -f _control_git_refuse >/dev/null 2>&1 || ! declare -f control_git >/dev/null 2>&1; then
  _FLEET_CONTROL_GIT_MISSING=1
  echo "fleet-dispatch: control_git is missing (lib/control-git.sh, ticket-auto-pipeline 0.202.0 or newer); repository checks will not run git, and epics will not be dispatched" >&2
  control_git() {
    echo "control_git: lib/control-git.sh is missing (ticket-auto-pipeline 0.202.0 or newer is needed): nothing was run in its place" >&2
    return 127
  }
fi

# Source fleet-intervene.sh for fleet_kill_pipeline (fleet_stop_initiative's
# verified escalation). Conditional — the stop path must degrade with a clear
# warning rather than fail to source in a stripped environment.
if ! declare -f fleet_kill_pipeline >/dev/null 2>&1; then
  [ -f "$_DISPATCH_DIR/fleet-intervene.sh" ] && source "$_DISPATCH_DIR/fleet-intervene.sh"
fi

# ── Helpers ──────────────────────────────────────────────────────────────────────

# Check if a ticket is already in the spawn queue.
# Args: tid, queue_file
# Line-by-line jq parse: a torn/corrupt append must NOT false-match. The old
# substring grep matched the tid inside a torn JSON line and skipped the
# ticket forever — fleetd also skips malformed lines, so a torn line meant
# the ticket was neither spawned nor re-enqueued, ever. Valid JSON only.
_queue_has_ticket() {
  local tid="$1"
  local queue_file="$2"
  [ ! -f "$queue_file" ] && return 1
  local line
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    if echo "$line" | jq -es --arg tid "$tid" '.[] | .tid == $tid' >/dev/null 2>&1; then
      return 0
    fi
  done <"$queue_file"
  return 1
}

# _registry_pid_alive <tid> <workspace>
# Returns 0 when the ticket's run-registry entry carries a PID that is
# actually alive. Covers workers the pgrep cmdline pattern misses
# (pid-reused processes, monitor-spawned workers). Sentinel 0, empty, and
# missing entries are NOT evidence of a live worker — they are stale state.
#
# PID-reuse guard: kill -0 alone trusts that a live PID is the worker the
# registry recorded. When /proc start-time data is available, compare the
# process start (btime + starttime/CLK_TCK) against the registry's
# started_at — a reused PID fails the comparison and reads as dead, which
# keeps a dead pipeline from consuming a capacity slot forever. Fall back
# to kill -0 when /proc or the timestamp is unavailable.
#
# With two users the spawner answers instead (no answer: alive); no run file
# is read, because a phase worker's has another name.
_registry_pid_alive() {
  local tid="$1" workspace="$2"
  if fleet_two_user; then
    fleet_worker_alive "$tid"
    return
  fi
  local run_file run_pid run_started run_epoch stat_start btime clk proc_epoch delta
  run_file=$(_fleet_run_file "$tid" "$workspace")
  [ -f "$run_file" ] || return 1
  run_pid=$(jq -r '.pid // empty' "$run_file" 2>/dev/null)
  [ -z "$run_pid" ] || [ "$run_pid" = "0" ] && return 1
  run_started=$(jq -r '.started_at // empty' "$run_file" 2>/dev/null)
  if [ -n "$run_started" ] && [ -r "/proc/$run_pid/stat" ]; then
    stat_start=$(awk '{print $22}' "/proc/$run_pid/stat" 2>/dev/null)
    btime=$(awk '/^btime/ {print $2; exit}' /proc/stat 2>/dev/null)
    clk=$(getconf CLK_TCK 2>/dev/null || echo 100)
    if [ -n "$stat_start" ] && [ -n "$btime" ] && [ -n "$clk" ]; then
      proc_epoch=$((btime + stat_start / clk))
      run_epoch=$(date -d "$run_started" +%s 2>/dev/null)
      if [ -n "$run_epoch" ]; then
        delta=$((proc_epoch - run_epoch))
        # ±2s tolerance: started_at is second-resolution ISO, ticks truncate.
        [ "$delta" -ge -2 ] && [ "$delta" -le 2 ] && return 0
        return 1
      fi
    fi
  fi
  kill -0 "$run_pid" 2>/dev/null
}

# _fleet_stop_worker_alive <tid> <pid> — whether the worker that a run file
# names still runs, for fleet_stop_initiative.
_fleet_stop_worker_alive() {
  if fleet_two_user; then
    fleet_worker_alive "$1"
    return
  fi
  [ -n "$2" ] && [ "$2" != "0" ] && kill -0 "$2" 2>/dev/null
}

# _fleet_stop_run_matches <epic> <tid> <run reason> <child set> <fallback 0|1>
# Whether fleet_stop_initiative stops the worker of this run file: its reason
# names the epic, or the tracker named its ticket as a child of the epic. The
# fallback child list (tracker not reachable) is every log in the workspace,
# so it never selects a worker.
_fleet_stop_run_matches() {
  if grep -qE "(planned-dispatch|campaign-resume) from ${1}( |$)" <<<"$3"; then
    return 0
  fi
  if [ "$5" = "0" ] && [ -n "$4" ] && grep -qxF -- "$2" <<<"$4"; then
    return 0
  fi
  return 1
}

# Count LIVE pipelines only: a pipeline log without an outcome line whose
# worker is pgrep-live or run-registry-alive. A dead log with no live worker
# must not consume a FLEET_MAX_CONCURRENT slot — counting every no-outcome
# log permanently jammed the campaign after a kill. Shared by dispatch's
# Step 4 and the monitor loop's consume slot math so fleetd and the monitor
# agree on capacity.
# Args: workspace
_active_pipeline_count() {
  local workspace="${1:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local count=0
  if [ -d "$workspace" ]; then
    local log_file tid _FLEET_WORKERS=""
    # One question to the spawner for all the logs.
    if fleet_two_user; then _FLEET_WORKERS=$(fleet_workers_snapshot); fi
    # One process for all the logs too. Callers read this through `$( )`:
    # the files are closed with that shell.
    wz_view_scan "$workspace"/*-pipeline.log
    for log_file in "$workspace"/*-pipeline.log; do
      # A log this side does not read (a link, a FIFO, a directory, a file
      # it cannot open or one over the read limit) is never read here. It
      # takes a slot only when the liveness sources say its worker runs, as
      # for every other log: a planted file of a ticket nobody runs must not
      # fill the fleet's capacity.
      if declare -f fleet_log_refused >/dev/null 2>&1 && fleet_log_refused "$log_file"; then
        tid="${log_file##*/}"
        tid="${tid%-pipeline.log}"
        if _fleet_tid_live "$tid" || _registry_pid_alive "$tid" "$workspace"; then
          count=$((count + 1))
        fi
        continue
      fi
      [ -f "$log_file" ] || continue
      tid=$(basename "$log_file" | sed 's/-pipeline.log$//')
      # An outcome line means finished — but only when the worker is
      # actually gone. A kill outcome written before the kill was verified
      # (FLEET_KILL_VERIFY=false) can precede a surviving worker; counting
      # it active prevents over-dispatch past the true concurrency.
      if wz_view "$log_file" &&
        command grep -q '|META|outcome|' "$_WZ_PATH" 2>/dev/null &&
        ! _fleet_tid_live "$tid" &&
        ! _registry_pid_alive "$tid" "$workspace"; then
        continue
      fi
      if _fleet_tid_live "$tid" || _registry_pid_alive "$tid" "$workspace"; then
        count=$((count + 1))
      fi
    done
  fi
  echo "$count"
}

# _fleet_queued_count_for_epic <workspace> <epic_id>
# Counts pending queue entries whose reason names this epic — dispatch or
# campaign-resume. Torn-line-safe (same per-line jq idiom as
# _queue_has_ticket): a corrupt append can neither false-match nor
# false-count. Dispatch's Step 4 reserves these slots so a re-dispatch does
# not over-enqueue past FLEET_MAX_CONCURRENT. An entry with
# `wait_for_blockers: true` is not counted: it takes no slot until its
# blockers are done, and fleetd enforces FLEET_MAX_CONCURRENT when it starts
# it (dispatch-faults-everywhere B2).
_fleet_queued_count_for_epic() {
  local workspace="$1" epic_id="$2"
  local queue_file count=0 line entry entry_reason
  queue_file=$(_fleet_queue_file "$workspace")
  [ ! -f "$queue_file" ] && {
    echo "0"
    return 0
  }
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    entry=$(echo "$line" | jq -c . 2>/dev/null) || continue
    [ "$(jq -r 'if type == "object" and .wait_for_blockers == true then "w" else "" end' <<<"$entry" 2>/dev/null)" = w ] && continue
    entry_reason=$(echo "$entry" | jq -r '.reason // empty' 2>/dev/null)
    if grep -qE "(planned-dispatch|campaign-resume) from ${epic_id}( |$)" <<<"$entry_reason"; then
      count=$((count + 1))
    fi
  done <"$queue_file"
  echo "$count"
}

# _fleet_dispatch_rank <priority>
# Maps a Linear priority value to an explicit dispatch rank for ordering:
# Urgent(1)→1, High(2)→2, Medium(3)→3, Low(4)→4, No priority(0) and any
# unexpected value→5 (sorted last, never ahead of Urgent).
_fleet_dispatch_rank() {
  case "$1" in
  1) echo "1" ;;
  2) echo "2" ;;
  3) echo "3" ;;
  4) echo "4" ;;
  *) echo "5" ;;
  esac
}

# _fleet_repos_under_root [root]
# Emits one path per line: REPOS_ROOT itself when it is a git repo (single-repo
# workspace), plus every git working-tree repo found under it, descending into
# non-repo directories up to FLEET_EPIC_REPOS_DEPTH levels (default 3) — this
# covers nested layouts (microservices/<svc>, endpoints/<adapter>) where
# service repos are not direct children of REPOS_ROOT. A directory is never
# descended into once it is itself identified as a repo (no scanning inside a
# repo's own working tree). Bare repositories are excluded — children build in
# working clones, and running branch creation against a stray bare repo (no
# origin remote, no working tree) would fail and gate-stop dispatch for
# unrelated layouts.
# FLEET_EPIC_REPOS, if set, bypasses enumeration entirely: a comma- or
# colon-separated list of explicit repo paths, for operators who want to pin
# the exact set rather than rely on directory discovery.
# Shared by dispatch's epic-branch precondition and the epic-branch-readiness
# detector so both cover the same repository set — the detector must not
# re-guess a different set than dispatch created branches in.
_fleet_repos_under_root() {
  local root="${1:-${EPIC_REPO_PATH:-${REPOS_ROOT:-.}}}"
  local depth_limit="${FLEET_EPIC_REPOS_DEPTH:-3}"

  # Only the top folder of a work tree is a repo, and such a folder always
  # has a `.git` entry (a directory, or a file for a linked work tree or a
  # submodule). A folder without one costs no git process: a plain folder
  # inside a repository is not a repo of its own, and the walk goes through
  # it on file tests alone, so a clone under it is still found. A folder with
  # the entry costs one call, which answers both questions: not bare (a
  # `.git` that is itself a bare repository is refused, the call fails), and
  # this folder is the top (a `.git` that is no repository makes git answer
  # for a folder above, which is refused).
  _fleet_is_worktree_repo() {
    local d="$1" out here
    [ -e "$d/.git" ] || return 1
    out=$(control_git "$d" rev-parse --is-bare-repository --show-toplevel 2>/dev/null) || return 1
    here=$(cd "$d" 2>/dev/null && pwd -P) || return 1
    [ "$out" = "false"$'\n'"$here" ]
  }

  if [ -n "${FLEET_EPIC_REPOS:-}" ]; then
    local _fer_saved_ifs="$IFS"
    local _fer_p
    IFS=$',:'
    for _fer_p in $FLEET_EPIC_REPOS; do
      [ -n "$_fer_p" ] && echo "$_fer_p"
    done
    IFS="$_fer_saved_ifs"
    return 0
  fi

  if _fleet_is_worktree_repo "$root"; then
    echo "$root"
  fi
  _fleet_walk_repo_children "$root" 1 "$depth_limit"
}

# _fleet_walk_repo_children <dir> <depth> <limit>
# Recursion helper for _fleet_repos_under_root: emits every git working-tree
# repo found among <dir>'s descendants, stopping at a repo boundary (no
# descent into a found repo's own tree) or at <limit> levels of non-repo
# directories, whichever comes first.
_fleet_walk_repo_children() {
  local dir="${1%/}" depth="$2" limit="$3"
  [ "$depth" -gt "$limit" ] && return 0
  local child
  for child in "$dir"/*/; do
    [ -d "$child" ] || continue
    if _fleet_is_worktree_repo "$child"; then
      echo "$child"
    else
      _fleet_walk_repo_children "$child" $((depth + 1)) "$limit"
    fi
  done
}

# _fleet_queue_append <entry_json> <queue_file> [dead_letter_reason]
# Shared spawn-queue append: flock-protected write with bounded retry and
# exponential backoff; dead-letters the entry when all attempts are exhausted.
# Single canonical implementation — both the normal dispatch enqueue path and
# fleetd startup reconciliation MUST append through this function.
#
# On dead-lettering, emits a structured, greppable line
#   fleet-dead-letter|tid=<TID>|reason=<REASON>
# so a permanently-stuck ticket is surfaced rather than sitting silently on
# disk (the tickets workspace's status-reporting convention scans for it).
#
# Exit codes:
#   0 — entry appended to the queue
#   1 — entry dead-lettered (queue unavailable after all retries)
_fleet_queue_append() {
  local entry="$1"
  local queue_file="$2"
  local dead_letter_reason="${3:-queue-contention-exhausted}"

  # Bounded retry with backoff for queue append. A single flock timeout
  # does not mean the queue is permanently unavailable — the monitor may
  # be mid-rewrite. Retry with backoff; dead-letter entries that exhaust
  # all attempts so nothing is silently lost.
  local lock_file="${queue_file}.lock"
  local lock_timeout="${FLEET_QUEUE_LOCK_TIMEOUT:-5}"
  local max_retries="${FLEET_QUEUE_MAX_RETRIES:-3}"
  local backoff_secs="${FLEET_QUEUE_RETRY_BACKOFF_SECS:-2}"
  local attempt=0
  local _qa_tid
  _qa_tid=$(echo "$entry" | jq -r '.tid // empty' 2>/dev/null)

  while [ "$attempt" -lt "$max_retries" ]; do
    attempt=$((attempt + 1))
    if (
      flock -w "$lock_timeout" 9 2>/dev/null || exit 1
      # Last line of defense against duplicates: _queue_has_ticket callers
      # (reconcile Step 1.75, dispatch Step 5) check BEFORE the flock, so
      # two concurrent appends of one tid can both pass the check. Re-check
      # by tid while holding the lock; an existing entry is an idempotent
      # win, not a duplicate (two workers appending one pipeline log is
      # worse than a skipped append). Valid-JSON scan only — torn lines
      # must not false-match, same contract as _queue_has_ticket.
      if [ -n "$_qa_tid" ] && _queue_has_ticket "$_qa_tid" "$queue_file"; then
        exit 0
      fi
      echo "$entry" >>"$queue_file"
    ) 9>"$lock_file"; then
      return 0
    fi
    if [ "$attempt" -lt "$max_retries" ]; then
      sleep "$backoff_secs"
      # Use bc for multiplication to support fractional backoff values
      # (bash $(( )) is integer-only). Fall back to integer arithmetic if
      # bc is unavailable in a stripped environment.
      if command -v bc >/dev/null 2>&1; then
        backoff_secs=$(echo "$backoff_secs * 2" | bc)
      else
        backoff_secs=$((backoff_secs * 2))
      fi
    fi
  done

  # Dead-letter: write to a separate file so the entry is not lost.
  # The dead-letter file is human-readable and replayable.
  local dead_letter_file="${queue_file%.jsonl}-dead-letter.jsonl"
  echo "$entry" >>"$dead_letter_file"

  # Structured notification — greppable, names the ticket and the reason.
  local _dl_tid
  _dl_tid=$(echo "$entry" | jq -r '.tid // empty' 2>/dev/null)
  echo "fleet-dead-letter|tid=${_dl_tid}|reason=${dead_letter_reason}"
  return 1
}

# fleet_requeue_dead_letter <entry_json> <queue_file>
# The ONLY sanctioned way to set `override_terminal: true` on a queue entry
# (GitHub #332). Stamps the field onto the given entry — typically a line
# copied verbatim from `{queue_file%.jsonl}-dead-letter.jsonl` per
# docs/fleet-controller.md's replay instructions — and appends it through the
# shared _fleet_queue_append. This is a deliberate, human-invoked operator
# override of the terminal-state guard both consume paths apply to every
# other entry (`_log_reached_terminal` in fleetd/supervisor.py,
# `fleet_ticket_terminal_state` at the `_spawn_queue_consume` call site in
# fleet-monitor.sh): without the field, a dead-letter marker is permanent and
# a freshly requeued entry for that tid is silently dropped the moment either
# consume loop sees it — no worker spawns, no error, and an empty queue looks
# identical to success.
#
# Normal dispatch (fleet_dispatch_initiative) and reconciliation
# (fleet_reconcile_orphans) must NEVER call this or otherwise set
# override_terminal themselves — only an explicit operator action (this
# function, or the equivalent hand-edit described in the docs) may bypass the
# terminal check. Doing so from any automated path would defeat the guard's
# whole purpose: distinguishing a stale leftover entry for a genuinely
# finished ticket from an intentional requeue.
#
# Run by a person (fleet_not_agent: no agent session, no fleetd worker), the
# entry also says `by: person` and gets the time of this call, in every
# deployment (dispatch-faults-everywhere R2). Managed, fleetd starts a ticket
# only for a person; not managed, fleetd gives the ticket fresh loop limits
# for it (start_book.py). An entry's time is what tells a new start from a
# used one. Without the mark the entry has neither, and one stderr line says
# that the start gives no fresh limits.
#
# Exit codes and dead-letter behavior are identical to _fleet_queue_append
# (0 = appended, 1 = re-dead-lettered — queue contention, not resolved by the
# override).
fleet_requeue_dead_letter() {
  local entry="$1"
  local queue_file="$2"
  local stamped add='{override_terminal: true}'
  if fleet_not_agent; then
    add='{override_terminal: true, by: "person", timestamp: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))}'
  else
    fleet_no_person_mark_say "fleet_requeue_dead_letter"
  fi
  stamped=$(echo "$entry" | jq -c ". + $add" 2>/dev/null)
  if [ -z "$stamped" ]; then
    echo "fleet_requeue_dead_letter: malformed entry JSON, refusing to requeue" >&2
    return 1
  fi
  _fleet_queue_append "$stamped" "$queue_file" "requeue-contention-exhausted"
}

# fleet_person_mark <entry_json> — the entry with `by: "person"` and the time
# of this call (ISO, seconds), as a person's start is written: fleetd takes
# it as a start (enforce.start_rule `record`). Only for a caller with the
# person mark and fleet_not_agent; prints nothing on malformed input.
fleet_person_mark() {
  printf '%s' "$1" | jq -c '. + {by: "person", timestamp: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))}' 2>/dev/null
}

# fleet_no_person_mark_say <who> — the one line a writer without the person
# mark prints (stderr): its entries start the ticket but give no fresh loop
# limits.
fleet_no_person_mark_say() {
  echo "${1}: no person's mark (an agent session, a fleetd worker or an automatic call): the queued start gives no fresh loop limits. A person starts with fresh limits from their own terminal (fleet-start.sh, fleet-dispatch.sh) or the dashboard." >&2
}

# ── Waiting entries (dispatch-faults-everywhere B2) ─────────────────────────────
# A child whose blockers are not done is queued with `wait_for_blockers: true`
# when the running fleetd holds such an entry until its blockers are done
# (fleetd 0.139.16 and later, in every deployment). An older fleetd starts
# such an entry at once, so the script asks first, in this order (design 6.1):
#   1. `--queue-waits`: fleetd's own POST /dispatch passes it. The word is in
#      fleetd's fixed command text, never taken from a request.
#   2. GET /health through fleetd-http.sh, 3 seconds: `capabilities` holds
#      `queue-waits`. An answer without it (an older fleetd) is a no, which
#      no file can turn into a yes.
#   3. Only when fleetd gives no answer: `fleetd-queue-waits.on` in the
#      control directory (`_fleet_control_dir`; the state directory unless
#      FLEET_CONTROL_STATE_DIR is set), only while it names a live
#      fleetd/__main__.py with the start time it holds.
# Otherwise the child is skipped as before. With one user a worker can plant
# the file; then an older fleetd starts a child early, as a worker can make
# it do today by removing the child's `blocked_by` edge.

# _fleet_pid_switch_live <file>: 0 when <file> (FLEETD_PID=, FLEETD_START=
# lines, as fleetd's _pid_switch_write writes them) names a live process
# whose command line holds fleetd/__main__.py and whose start time
# (/proc/<pid>/stat field 22) is FLEETD_START. A file left by a crash names a
# dead pid; a reused pid has another start time. Only the two names are read,
# and nothing in the file runs.
_fleet_pid_switch_live() {
  local file="${1:-}" line pid="" start="" cmd stat rest now
  [ -n "$file" ] && [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
    FLEETD_PID=*) pid="${line#FLEETD_PID=}" ;;
    FLEETD_START=*) start="${line#FLEETD_START=}" ;;
    esac
  done < <(head -c 512 -- "$file" 2>/dev/null)
  [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || return 1
  [[ "$start" =~ ^[0-9]{1,20}$ ]] || return 1
  [ -r "/proc/$pid/cmdline" ] || return 1
  cmd=$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null) || return 1
  case "$cmd" in
  *fleetd/__main__.py*) ;;
  *) return 1 ;;
  esac
  stat=$(cat "/proc/$pid/stat" 2>/dev/null) || return 1
  # The name (field 2) may hold spaces and parentheses: count from after the
  # last ') '. Field 22 is then the 20th.
  rest="${stat##*) }"
  now=$(printf '%s\n' "$rest" | awk '{print $20}') || return 1
  [ -n "$now" ] && [ "$now" = "$start" ]
}

# _fleet_queue_waits_capable <workspace> [self]: 0 when the running fleetd
# holds waiting entries (the order above; <self> is `true` for fleetd's own
# call). On 1, _FLEET_QW_WHY says why; on a 0 from the file,
# _FLEET_QW_NOTE says that fleetd did not answer.
_fleet_queue_waits_capable() {
  local workspace="$1" self="${2:-false}" body="" rc=0 dir
  _FLEET_QW_WHY="" _FLEET_QW_NOTE=""
  [ "$self" = true ] && return 0
  if ! declare -f fleetd_http >/dev/null 2>&1 && [ -f "$_DISPATCH_DIR/fleetd-http.sh" ]; then
    # shellcheck source=fleetd-http.sh
    source "$_DISPATCH_DIR/fleetd-http.sh"
  fi
  if declare -f fleetd_http >/dev/null 2>&1; then
    body=$(FLEETD_HTTP_TIMEOUT=3 fleetd_http GET /health 2>/dev/null) || rc=$?
    if { [ "$rc" -eq 0 ] || [ "$rc" -eq 106 ]; } &&
      jq -e 'type == "object"' <<<"$body" >/dev/null 2>&1; then
      if jq -e '(.capabilities // []) | type == "array" and any(.[]; . == "queue-waits")' \
        <<<"$body" >/dev/null 2>&1; then
        return 0
      fi
      _FLEET_QW_WHY="the running fleetd answered GET /health without the queue-waits capability (an older fleetd)"
      return 1
    fi
  fi
  dir=$(_fleet_control_dir "$workspace" 2>/dev/null) || dir=""
  if [ -n "$dir" ] && _fleet_pid_switch_live "$dir/fleetd-queue-waits.on"; then
    _FLEET_QW_NOTE="fleetd was busy or not answering GET /health within 3s; fleetd-queue-waits.on names the running fleetd, which holds waiting entries"
    return 0
  fi
  _FLEET_QW_WHY="fleetd was busy or not answering GET /health within 3s, and fleetd-queue-waits.on names no running fleetd (none runs, or an older one)"
  return 1
}

# _fleet_child_lost: in fleet-config.sh, which the detectors share.

# Source fleet-reconcile.sh for the campaign-resume hook (Step 1.75) and its
# kill-aware terminal classifier. Deliberately placed AFTER _fleet_queue_append:
# fleet-reconcile.sh conditionally sources fleet-dispatch.sh when
# _fleet_queue_append is undefined, so sourcing it earlier (in the prologue
# source block) would re-enter this file mid-source and recurse. All of
# fleet-reconcile.sh's own sources are declare -f-guarded, so this closes the
# cycle without re-executing anything.
if ! declare -f fleet_reconcile_orphans >/dev/null 2>&1; then
  [ -f "$_DISPATCH_DIR/fleet-reconcile.sh" ] && source "$_DISPATCH_DIR/fleet-reconcile.sh"
fi

# ── Stop-file helpers (fleet-epic-stop) ──────────────────────────────────────────
# {state_dir}/stop-{epic}.json gates every dispatch trigger path for that epic
# until an explicit resume clears it. The path constructor lives in
# fleet-config.sh (_fleet_epic_stop_file) alongside every other state-path
# constructor; the read/write/clear helpers live here with their only
# consumers (dispatch and stop).

# Exit 0 when the epic has a stop-file. Usage: _fleet_is_stopped <workspace> <epic_id>
_fleet_is_stopped() {
  local workspace="$1" epic_id="$2"
  [ -f "$(_fleet_epic_stop_file "$workspace" "$epic_id")" ]
}

# Write the stop-file. Usage: _fleet_stop_write <workspace> <epic_id> <tickets_json> <reason>
# Written to a temporary name beside it and renamed, so a reader (fleetd's
# stop pins, the bash twin below) never meets half a file, and a write that
# fails keeps the stop file that was there. The temporary name does not match
# `stop-*.json`. Returns non-zero when nothing was written.
_fleet_stop_write() {
  local workspace="$1" epic_id="$2" tickets_json="$3" reason="${4:-}"
  local target tmp
  target=$(_fleet_epic_stop_file "$workspace" "$epic_id")
  tmp="${target}.tmp.$$"
  if jq -nc \
    --arg initiative_id "$epic_id" \
    --arg stopped_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg reason "$reason" \
    --argjson tickets "$tickets_json" \
    '{initiative_id: $initiative_id, stopped_at: $stopped_at, reason: $reason, tickets: $tickets}' \
    >"$tmp" && mv -f "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Clear the stop-file — explicit resume only, never the auto-sweep.
# Usage: _fleet_stop_clear <workspace> <epic_id>
_fleet_stop_clear() {
  local workspace="$1" epic_id="$2"
  rm -f "$(_fleet_epic_stop_file "$workspace" "$epic_id")"
}

# Union of ticket ids pinned by any stop-*.json in the state dir, as a
# space-delimited list. The bash twin of fleetd's _collect_stop_pinned_tids:
# fleet_reconcile_orphans has no epic context of its own, so this list is
# what makes every stop survive across consumers — fleetd startup passes
# its own derivation, dispatch Step 1.75 passes this one.
# Usage: _fleet_stop_pinned_tids <workspace>
_fleet_stop_pinned_tids() {
  local workspace="$1" state_dir stop_file tids pinned=""
  state_dir=$(_fleet_state_dir "$workspace")
  for stop_file in "$state_dir"/stop-*.json; do
    [ -f "$stop_file" ] || continue
    tids=$(jq -r '.tickets[]? // empty' "$stop_file" 2>/dev/null)
    [ -n "$tids" ] && pinned="${pinned}${pinned:+ }${tids}"
  done
  printf '%s' "$pinned"
}

# ── fleet_dispatch_initiative ────────────────────────────────────────────────────
# Main entry point: dispatch planned child tickets from an initiative epic.
# Usage: fleet_dispatch_initiative <initiative_id> [workspace] [--resume] [--by-person] [--auto] [--queue-waits]
#
# --queue-waits: fleetd's own POST /dispatch, which holds waiting entries
# (dispatch-faults-everywhere B2): no need to ask it. A blocked child is then
# queued with `wait_for_blockers: true`. Without the word the script asks the
# running fleetd (_fleet_queue_waits_capable) and skips the child as before
# when it cannot hold such an entry.
#
# A child that was dispatched and lost its entry before it ever started
# (_fleet_child_lost) is queued again on every call, never with the person
# mark: `requeued <TID>`.
#
# --auto: the FLEET_AUTO_DISPATCH sweep (fleet-detect.sh). It never marks,
# and it does not print the "no person's mark" line.
#
# --by-person: the caller is a person's own act (this script run from a
# terminal, or fleetd's POST /dispatch). The campaign reconcile then passes
# `person` to fleet_can_restart, so the auto-restart switch, which limits
# fleetd's own restarts, does not refuse the person's resume (one user or two).
# The automatic callers (FLEET_AUTO_DISPATCH) never pass it.
#
# Runs under an epic-scoped flock ({queue_file}.{epic}.dispatch.lock) so the
# check-then-append sequence is atomic across processes (skill session,
# fleetd HTTP handler, auto-sweep). --resume clears the epic's stop-file
# before scanning; without it a stopped epic early-exits with a message.
#
# Exit 4, before anything is written, in a managed deployment: the children
# are named by a manifest a worker can write, so a person would start more
# than was on the screen. The dashboard queues the tickets it has shown.
fleet_dispatch_initiative() {
  if fleet_managed; then
    echo "Start the initiative in the dashboard." >&2
    return 4
  fi
  local initiative_id="$1"
  local workspace="$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")"
  local resume=false by_person=false auto=false queue_waits=false
  local arg
  for arg in "${@:2}"; do
    case "$arg" in
    --resume) resume=true ;;
    --by-person) by_person=true ;;
    --auto) auto=true ;;
    --queue-waits) queue_waits=true ;;
    *) workspace="$arg" ;;
    esac
  done

  if [ -z "$initiative_id" ]; then
    echo "ERROR: initiative_id required" >&2
    echo "Usage: fleet_dispatch_initiative <INITIATIVE_ID> [workspace] [--resume]" >&2
    return 1
  fi

  local queue_file lock_file
  queue_file=$(_fleet_queue_file "$workspace")
  lock_file="${queue_file}.${initiative_id}.dispatch.lock"
  # The subshell scopes the flock fd — every exit path of the locked body
  # (including its `return`s) closes fd 9 and releases the lock.
  # `command flock` (not bare `flock`): test suites mock the flock function
  # to simulate queue-append contention; the epic lock must keep its real
  # serialization regardless.
  (
    if ! command flock -w "${FLEET_DISPATCH_LOCK_TIMEOUT:-5}" 9; then
      echo "ERROR: dispatch lock busy for ${initiative_id} after ${FLEET_DISPATCH_LOCK_TIMEOUT:-5}s" >&2
      exit 1
    fi
    declare -f fleet_view_scan >/dev/null 2>&1 && fleet_view_scan "$workspace"
    _fleet_dispatch_initiative_locked "$initiative_id" "$workspace" "$resume" "$by_person" "$auto" "$queue_waits"
  ) 9>"$lock_file"
}

_fleet_dispatch_initiative_locked() {
  local initiative_id="$1"
  local workspace="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  local resume="${3:-false}"
  local reconcile_person="" person_mark=false
  if [ "${4:-false}" = "true" ]; then
    reconcile_person=person
    # The entries say `by: person` only while the mark still holds where
    # they are written (dispatch-faults-everywhere R2).
    fleet_not_agent && person_mark=true
  fi
  local queue_file
  queue_file=$(_fleet_queue_file "$workspace")
  local max_concurrent
  max_concurrent=$(fleet_ticket_cap "$workspace")
  local dry_run="${FLEET_DRY_RUN:-false}"
  local resume_count=0 blocked_count=0 not_ready_count=0 enqueued=0 dead_letter_count=0
  # B2: children queued to wait, lost children queued again, entries with
  # the person mark. `waits_ok` is asked once, at the first blocked child.
  local waiting_count=0 requeued_count=0 waiting_list="" waits_ok="" marked_count=0
  local queue_waits_self="${6:-false}"

  if [ -z "$initiative_id" ]; then
    echo "ERROR: initiative_id required" >&2
    echo "Usage: fleet_dispatch_initiative <INITIATIVE_ID> [workspace] [--resume]" >&2
    return 1
  fi

  # Stop-file gate: only an explicit resume clears it. The auto-sweep never
  # passes --resume, so a stopped epic stays stopped across sweep cycles.
  if [ "$resume" = "true" ]; then
    if _fleet_is_stopped "$workspace" "$initiative_id"; then
      _fleet_stop_clear "$workspace" "$initiative_id"
      echo "stop-file cleared for ${initiative_id} — resuming dispatch"
    fi
  elif _fleet_is_stopped "$workspace" "$initiative_id"; then
    echo "initiative ${initiative_id} is stopped (stop-${initiative_id}.json present) — dispatch skipped; use --resume to un-stop"
    return 0
  fi

  # tracker-planner-and-fallback-cutover (3.9): epic eligibility, children
  # enumeration and per-child eligibility are manifest-only now — no live
  # Linear fallback anywhere in this function. Priority remains a live
  # Linear concern regardless (it is not part of the manifest schema, out
  # of scope for this migration) but is only fetched for a child that has
  # already passed the local eligibility and blocked-by filters.
  # manifest-write.sh sources manifest-read.sh itself, so one guard brings in
  # both the readers used throughout this function and stamp_ticket_dispatch
  # (used at the Step 5 enqueue point below, task 1.6).
  if ! declare -f get_epic_manifest_field >/dev/null 2>&1; then
    local _tap_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _tap_lib=$(fleet_script_root_lib manifest-write.sh); then source "$_tap_lib/manifest-write.sh"; fi
    else
      for _tap_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        [ -f "$_tap_lib/manifest-write.sh" ] && source "$_tap_lib/manifest-write.sh" && break
      done
    fi
  fi

  # dor-check.sh backs the readiness exclusion below (dor-readiness-gate-
  # foundation task 7.6) — same two-candidate guard-source convention as
  # every other cross-plugin dependency in this function. dor-check.sh
  # guards its own sub-dependencies (manifest-write.sh, audit-*-check.sh,
  # vplan-parse.sh), so nothing here is sourced twice.
  if ! declare -f ensure_ticket_readiness >/dev/null 2>&1; then
    local _dor_tap_lib
    if [ -n "${FLEET_SCRIPT_ROOT:-}" ]; then
      if _dor_tap_lib=$(fleet_script_root_lib dor-check.sh); then source "$_dor_tap_lib/dor-check.sh"; fi
    else
      for _dor_tap_lib in "${_CONFIG_DIR}/../../ticket-auto-pipeline/lib" "$HOME/.claude/skills/lib"; do
        [ -f "$_dor_tap_lib/dor-check.sh" ] && source "$_dor_tap_lib/dor-check.sh" && break
      done
    fi
  fi

  if ! declare -f epic_manifest_exists >/dev/null 2>&1 || ! epic_manifest_exists "$initiative_id" 2>/dev/null; then
    echo "ERROR: initiative ${initiative_id} has no local epic manifest — cannot dispatch (run manifest-backfill.sh for an epic planned before this change)" >&2
    return 1
  fi

  echo "fleet_dispatch: validating initiative ${initiative_id} (manifest)..."
  if [ "$(get_epic_manifest_field "$initiative_id" dispatch 2>/dev/null)" != "true" ]; then
    echo "initiative ${initiative_id} not in execution state (manifest dispatch=false)"
    return 0
  fi
  echo "fleet_dispatch: initiative ${initiative_id} validated (manifest dispatch=true)"

  # Step 1.5: Epic branch precondition — ensure the declared branch exists
  # and sync it with its base before any child ticket needs it, in every
  # repository under REPOS_ROOT. Only meaningful when the epic carries a
  # Branch Directive; no-op otherwise (ensure_epic_branch exits 0 for that).
  if ! declare -f ensure_epic_branch >/dev/null 2>&1; then
    # Fail closed when the epic's manifest names a branch (or cannot say):
    # children would be queued against a branch nobody ensured. An epic
    # with no Branch Directive has an empty branch field and nothing to
    # ensure. Same output shape as below.
    local _eb_branch="" _eb_branch_rc=0
    _eb_branch=$(get_epic_manifest_field "$initiative_id" branch 2>/dev/null) || _eb_branch_rc=$?
    if [ "$_eb_branch_rc" -ne 0 ] || { [ -n "$_eb_branch" ] && [ "$_eb_branch" != "null" ]; }; then
      local _eb_missing="EPIC_BRANCH_UNAVAILABLE: initiative ${initiative_id} — lib/epic-branch.sh of ticket-auto-pipeline was not loaded, so the epic branch '${_eb_branch:-unreadable}' was not ensured, skipping dispatch"
      echo "$_eb_missing"
      echo "$_eb_missing" >&2
      return 0
    fi
    echo "fleet_dispatch: WARNING: epic-branch.sh not sourceable — epic branch precondition skipped (the epic's manifest names no branch)" >&2
  elif [ "${_FLEET_CONTROL_GIT_MISSING:-0}" = "1" ]; then
    # Fail closed: without the wrapper no repository is found, and the branch
    # precondition would be skipped in silence. Same output shape as
    # EPIC_BRANCH_UNAVAILABLE (stdout for the /dispatch caller, stderr copy).
    local _cg_msg="CONTROL_GIT_UNAVAILABLE: initiative ${initiative_id} — lib/control-git.sh was not found (ticket-auto-pipeline 0.202.0 or newer is needed): no repository was read, skipping dispatch"
    echo "$_cg_msg"
    echo "$_cg_msg" >&2
    return 0
  else
    # Enumerate every git repo to cover: REPOS_ROOT itself (single-repo
    # workspace) plus every direct child directory that is a git repo.
    # Deliberate over-approximation — dispatch has no structured source for
    # which repos an epic's children touch, and branch creation is idempotent.
    local _epic_repos
    _epic_repos=$(_fleet_repos_under_root)

    # Sync: integrate base changes into the epic branch per the directive's policy.
    # Sync failure warns but does not block dispatch — children still enqueue.
    local epic_sync_enabled="${FLEET_EPIC_BRANCH_SYNC:-true}"

    while IFS= read -r _epic_repo; do
      [ -z "$_epic_repo" ] && continue

      # Creation failure in any one repo gate-stops the whole initiative —
      # enqueueing children at a base that does not exist somewhere would turn
      # one clear failure into one failure per child.
      # The gate-stop line goes to STDOUT (with a stderr copy kept for
      # existing log consumers): supervisor.py's dispatch_epic reports the
      # last STDOUT line to the /dispatch caller, so a stderr-only gate-stop
      # rendered as a clean empty no-op instead of a failure (GitHub #381).
      local _eb_out=""
      if _eb_out=$(ensure_epic_branch "$initiative_id" "$_epic_repo" 2>&1); then
        if [ -n "$_eb_out" ]; then
          echo "$_eb_out"
        fi
      else
        if [ -n "$_eb_out" ]; then
          echo "$_eb_out"
        fi
        local _eb_msg _eb_reason
        _eb_msg="EPIC_BRANCH_UNAVAILABLE: initiative ${initiative_id} — cannot ensure epic branch in ${_epic_repo}, skipping dispatch"
        _eb_reason=$(printf '%s' "$_eb_out" | tail -1)
        if [ -n "$_eb_reason" ]; then
          _eb_msg="${_eb_msg} — ${_eb_reason}"
        fi
        echo "$_eb_msg"
        echo "$_eb_msg" >&2
        return 0
      fi

      # A sync failure in one repo is reported and does not block syncing the
      # remaining repos, nor dispatch of ready children.
      if [ "$epic_sync_enabled" = "true" ]; then
        epic_branch_sync "$initiative_id" "$_epic_repo" || {
          echo "fleet_dispatch: sync warning for ${initiative_id} in ${_epic_repo} — continuing with dispatch" >&2
        }
      fi
    done <<<"$_epic_repos"
  fi

  # Step 1.75: Campaign reconcile — resume dead/incomplete child pipelines
  # before enumerating the next wave. ALL children participate (a mid-flight
  # child is not in Backlog), and classification is log-based. Runs inside
  # the epic flock: reconcile appends via _fleet_queue_append (queue lock),
  # and the epic→queue lock ordering matches fleet_stop_initiative's purge,
  # so no deadlock. The stop-file gate above guarantees a stopped epic never
  # reaches here. Scoped through FLEET_RECONCILE_TIDS/EPIC/DRY_RUN, so the
  # fleetd startup path (no envs) is untouched.
  local child_tids reconcile_out
  local _manifest_children
  _manifest_children=$(get_epic_manifest_field "$initiative_id" children 2>/dev/null)
  [ -z "$_manifest_children" ] && _manifest_children='[]'
  child_tids=$(echo "$_manifest_children" | jq -r '.[]?' 2>/dev/null)
  if [ -n "$child_tids" ] && declare -f fleet_reconcile_orphans >/dev/null 2>&1; then
    echo "fleet_dispatch: reconciling children of ${initiative_id}..."
    reconcile_out=$(
      FLEET_RECONCILE_TIDS="$child_tids" \
        FLEET_RECONCILE_EPIC="$initiative_id" \
        FLEET_RECONCILE_DRY_RUN="$dry_run" \
        fleet_reconcile_orphans "$workspace" "$queue_file" "" \
        "$(_fleet_stop_pinned_tids "$workspace")" "$reconcile_person" \
        "$([ "$person_mark" = true ] && echo mark)"
    )
    echo "$reconcile_out"
    if [ "$dry_run" = "true" ]; then
      resume_count=$(echo "$reconcile_out" | grep -c 'would resume' || true)
    else
      resume_count=$(echo "$reconcile_out" | grep -c '^  resumed ' || true)
      # Reconcile dead-letters at the restart cap — a queue mutation the
      # summary must surface, or the operator sees "resumed 0" and misses
      # that a child was permanently parked.
      dead_letter_count=$(echo "$reconcile_out" | grep -c 'fleet-dead-letter|' || true)
    fi
  elif declare -f fleet_reconcile_orphans >/dev/null 2>&1; then
    echo "fleet_dispatch: no children to reconcile for ${initiative_id}"
  fi

  # Step 2: Find dispatchable child tickets, and Step 3, blocked-by
  # resolution (tracker-planner-and-fallback-cutover, 3.9).
  #
  # Manifest-only: eligibility is each child's own manifest `dispatch:false`
  # (replacing the live planned-label+Backlog-state query), and blocked-by
  # resolution reads the child's manifest `blocked_by[]` plus each blocker's
  # OWN pipeline log terminal state (replacing a live get_issue per
  # blocker). A child named in the epic manifest with no ticket manifest of
  # its own is skipped — reported via the epic-level "no manifest" gate
  # above having already failed if the whole epic predates the manifest
  # era; a single stray child otherwise is a data-integrity gap, not a
  # dispatch decision this function can safely improvise around.
  #
  # Priority stays a live Linear concern regardless — it is not part of the
  # manifest schema (out of scope for this change) — but is only fetched
  # for a child that has already passed the local eligibility and
  # blocked-by filters, not for every enumerated child.
  local dispatchable=""

  echo "fleet_dispatch: enumerating child tickets (manifest)..."
  if [ -z "$child_tids" ]; then
    echo "no child tickets found for ${initiative_id}"
    return 0
  fi

  while IFS= read -r child_id; do
    [ -z "$child_id" ] && continue

    if ! declare -f ticket_manifest_exists >/dev/null 2>&1 || ! ticket_manifest_exists "$child_id" 2>/dev/null; then
      echo "  skip ${child_id} (no ticket manifest)"
      continue
    fi

    # A cancelled child (manifest stage Canceled, /ticket-cancel — GitHub
    # #770) is never dispatched, whatever its dispatch flag says. It is named
    # on every pass: the epic cannot reach "all children Done" while it is
    # listed, and that needs a person's decision, not a silent skip.
    # One exception to the message (epic-cleanup-sweep): the epic's own
    # cleanup ticket. Cancelled, it counts as done for the epic
    # (epic_branch_children_done), so the epic can still integrate.
    if declare -f ticket_is_cancelled >/dev/null 2>&1 && ticket_is_cancelled "$child_id"; then
      if [ "$(get_epic_manifest_field "$initiative_id" cleanup_ticket 2>/dev/null)" = "$child_id" ]; then
        echo "  cancelled ${child_id} — not dispatched; it is the cleanup ticket of ${initiative_id} and does not hold the epic"
      else
        echo "  cancelled ${child_id} — not dispatched; ${initiative_id} cannot integrate while it lists a cancelled child (re-plan, or remove it from the epic)"
      fi
      continue
    fi

    # A finished child is never dispatched again (GitHub #1090): a child run
    # by hand with /ticket-auto keeps dispatch:false after it is Done.
    local _mc_finished=""
    if _mc_finished=$(_fleet_child_finished "$child_id" "$workspace"); then
      echo "  skip ${child_id} (finished: ${_mc_finished})"
      continue
    fi

    # dispatch:false is the eligibility gate.
    local _mc_dispatch="" _mc_read_rc=0 _mc_lost=false
    _mc_dispatch=$(get_ticket_manifest_field "$child_id" dispatch 2>/dev/null) || _mc_read_rc=$?
    if [ "$_mc_dispatch" = "true" ]; then
      # Dispatched before. Only a lost child goes on: it is queued again.
      _fleet_child_lost "$child_id" "$workspace" "$queue_file" || continue
      _mc_lost=true
    fi
    if _fleet_manifest_refused "$_mc_read_rc"; then
      echo "  skip ${child_id} (its manifest was refused: it may be dispatched already)"
      continue
    fi

    if [ "$_mc_lost" = true ]; then
      echo "  checking ${child_id} (lost: dispatched, never started, no queue entry)..."
    else
      echo "  checking ${child_id} (manifest dispatch=false)..."
    fi

    # Readiness exclusion (dor-readiness-gate-foundation task 7.1): evaluated
    # independently of, and before, blocked-by resolution — a child with no
    # cached `ready` verdict is computed and cached here via
    # ensure_ticket_readiness, never treated as permanently excluded. The
    # needs-info flag is checked separately and always live
    # (ticket_dispatch_blocked_by_flags), never satisfied from a stale cached
    # readiness verdict, so an approve.sh needs-info clear un-gates a child on
    # the very next dispatch pass. Counted distinctly from blocked_count so a
    # fleet idling on readiness is visibly different from one idling on
    # dependencies.
    local _mc_readiness_rc=0 _mc_flags_blocked=false _mc_score="" _mc_gaps="" _mc_missing="" _mc_semantic=""
    if declare -f ensure_ticket_readiness >/dev/null 2>&1; then
      ensure_ticket_readiness "$child_id" >/dev/null 2>&1 || _mc_readiness_rc=$?
      _mc_score="${DOR_SCORE:-}"
      _mc_gaps="${DOR_GAPS:-}"
      _mc_missing="${DOR_MISSING:-}"
      _mc_semantic="${DOR_SEMANTIC:-}"
    fi
    if declare -f ticket_dispatch_blocked_by_flags >/dev/null 2>&1; then
      local _mc_flags_rc=0
      ticket_dispatch_blocked_by_flags "$child_id" 2>/dev/null || _mc_flags_rc=$?
      # Refused: the flag may be set.
      if [ "$_mc_flags_rc" -eq 0 ] || _fleet_manifest_refused "$_mc_flags_rc"; then
        _mc_flags_blocked=true
      fi
    fi
    if [ "$_mc_readiness_rc" != "0" ] || [ "$_mc_flags_blocked" = "true" ]; then
      not_ready_count=$((not_ready_count + 1))
      # dor-quality-score task 7.1: score/gaps are reported only — nothing
      # here branches on them. Omitted entirely when the readiness computation
      # never ran (e.g. dor-check.sh unavailable) or reported no score.
      local _mc_summary_extra=""
      if [ -n "$_mc_score" ]; then
        _mc_summary_extra=" score=${_mc_score}"
        if [ -n "$_mc_gaps" ] && [ "$_mc_gaps" != "[]" ] && [ "$_mc_gaps" != "null" ]; then
          _mc_summary_extra="${_mc_summary_extra} gaps=$(echo "$_mc_gaps" | jq -r 'join(",")' 2>/dev/null)"
        fi
      fi
      # dor-semantic-evaluator task 7.2: SEMANTIC_* codes (report only — the
      # exclusion above already acted on the readiness return code, this
      # just names why) and any disputed deterministic code, with the exact
      # waive command an operator would run. Neither branches dispatch.
      if [ -n "$_mc_missing" ] && [ "$_mc_missing" != "[]" ] && [ "$_mc_missing" != "null" ]; then
        local _mc_semantic_codes
        _mc_semantic_codes=$(echo "$_mc_missing" | jq -r '[.[] | select(startswith("SEMANTIC_"))] | join(",")' 2>/dev/null)
        [ -n "$_mc_semantic_codes" ] && _mc_summary_extra="${_mc_summary_extra} semantic=${_mc_semantic_codes}"
      fi
      if [ -n "$_mc_semantic" ] && [ "$_mc_semantic" != "null" ]; then
        # planner-refinement-convergence 5.1: a code the audit demoted (a key
        # of ready.demoted) no longer blocks, so it gets no waive hint.
        # ensure_ticket_readiness has already rewritten the manifest by now,
        # so the cached ready.demoted is the current one.
        local _mc_disputed _mc_demoted
        _mc_demoted=$(get_ticket_manifest_field "$child_id" ready 2>/dev/null |
          jq -c '(.demoted // {}) | if type == "object" then keys else [] end' 2>/dev/null) || _mc_demoted=""
        [ -n "$_mc_demoted" ] || _mc_demoted='[]'
        _mc_disputed=$(echo "$_mc_semantic" | jq -r \
          --arg tid "$child_id" \
          --argjson demoted "$_mc_demoted" \
          '[(.audit // [])[] | select(.verdict == "disputed")
            | select(.code as $c | ($demoted | index($c)) == null)
            | "\(.code) (\(.reason)) — waive: dor-check.sh --waive \($tid) \(.code) \"\(.reason)\""]
           | join("; ")' 2>/dev/null)
        [ -n "$_mc_disputed" ] && _mc_summary_extra="${_mc_summary_extra} disputed=[${_mc_disputed}]"
      fi
      echo "  not-ready ${child_id} (readiness_rc=${_mc_readiness_rc} needs_info=${_mc_flags_blocked})${_mc_summary_extra}"
      continue
    fi

    # Merge-aware (GitHub #412): a blocker whose run completed but left its
    # PR for a human is not Done until merge-poll.sh records the merge —
    # fleetd's periodic sweep does, so the next dispatch pass releases the
    # dependent with no new pipeline run. ticket_pipeline_merge_state is the
    # shared implementation behind ticket_pipeline_terminal_done; it is
    # called directly here only to name WHY a blocker still blocks.
    local _mc_blocked_by_json _mc_is_blocked=false _mc_blocker_id _mc_bstate _mc_why _mc_then
    _mc_read_rc=0
    _mc_blocked_by_json=$(get_ticket_manifest_field "$child_id" blocked_by 2>/dev/null) || _mc_read_rc=$?
    if _fleet_manifest_refused "$_mc_read_rc"; then
      echo "  skip ${child_id} (its manifest was refused: its blockers are not known)"
      continue
    fi
    [ -z "$_mc_blocked_by_json" ] && _mc_blocked_by_json='[]'
    while IFS= read -r _mc_blocker_id; do
      [ -z "$_mc_blocker_id" ] && continue
      if _mc_bstate=$(ticket_pipeline_merge_state "$_mc_blocker_id" "$workspace"); then
        echo "    blocked-by ${_mc_blocker_id} resolved (Done, ${_mc_bstate})"
      else
        case "$_mc_bstate" in
        cancelled) _mc_why="cancelled — it will never be Done; cancel this ticket too or re-plan to drop the dependency" ;;
        open) _mc_why="run completed, PR still open — awaiting merge" ;;
        closed) _mc_why="PR closed unmerged — needs a human decision" ;;
        merged-other-base) _mc_why="PR merged into a branch other than its recorded base — needs a human decision" ;;
        unknown) _mc_why="run completed, PR merge state unknown — not released" ;;
        *) _mc_why="not yet Done" ;;
        esac
        # Asked once per call, at the first blocked child.
        if [ -z "$waits_ok" ]; then
          if _fleet_queue_waits_capable "$workspace" "$queue_waits_self"; then
            waits_ok=true
            [ -n "${_FLEET_QW_NOTE:-}" ] && echo "fleet_dispatch: ${_FLEET_QW_NOTE}"
          else
            waits_ok=false
            echo "fleet_dispatch: blocked children are not queued to wait: ${_FLEET_QW_WHY:-the running fleetd cannot hold them}"
          fi
        fi
        _mc_then="skipping"
        [ "$waits_ok" = true ] && _mc_then="queued to wait"
        echo "    blocked by ${_mc_blocker_id} (${_mc_why}) — ${_mc_then}"
        _mc_is_blocked=true
        break
      fi
    done < <(echo "$_mc_blocked_by_json" | jq -r '.[]?' 2>/dev/null)

    if [ "$_mc_is_blocked" = "true" ]; then
      if [ "$waits_ok" = true ]; then
        # Queued below, outside max_to_enqueue: a waiting entry takes no
        # slot until its blockers are done.
        waiting_list="${waiting_list}${child_id}|${_mc_blocker_id}|${_mc_why}|${_mc_lost}"$'\n'
        continue
      fi
      blocked_count=$((blocked_count + 1))
      echo "  not queued ${child_id} (blocked; the running fleetd does not hold waiting entries)"
      echo "  blocked ${child_id}"
      continue
    fi

    # Get priority and map it to an explicit dispatch rank. Raw-value sorting
    # is wrong in both directions: descending puts Low (4) before Urgent (1);
    # ascending puts No priority (0) before Urgent (1). The rank mapping
    # fixes the semantic: Urgent(1)→1, High(2)→2, Medium(3)→3, Low(4)→4,
    # No priority(0)/anything unexpected→5.
    local _mc_priority=0 _mc_rank
    if declare -f get_issue >/dev/null 2>&1; then
      local _mc_prio_json
      _mc_prio_json=$(tracker_read informational "" -- get_issue "$child_id")
      _mc_priority=$(echo "$_mc_prio_json" | jq -r '.priority // 0' 2>/dev/null)
      [ -z "$_mc_priority" ] && _mc_priority=0
    fi
    _mc_rank=$(_fleet_dispatch_rank "$_mc_priority")
    dispatchable="${dispatchable}${_mc_rank}|${child_id}|${_mc_priority}|${_mc_lost}"$'\n'
  done <<<"$child_tids"

  # Step 3.5 (B2): queue the blocked children to wait. Outside
  # FLEET_MAX_CONCURRENT and before its early returns: fleetd starts each one
  # when every blocker is done, as slots allow. A lost child gets no person
  # mark (it never ran, and a requeue is nobody's start).
  local _w_tid _w_blocker _w_why _w_lost _w_entry
  while IFS='|' read -r _w_tid _w_blocker _w_why _w_lost; do
    [ -z "$_w_tid" ] && continue
    if _queue_has_ticket "$_w_tid" "$queue_file"; then
      echo "  skip ${_w_tid} (already queued)"
      continue
    fi
    _w_entry=$(jq -nc \
      --arg tid "$_w_tid" \
      --arg reason "planned-dispatch from ${initiative_id}" \
      --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{tid: $tid, reason: $reason, timestamp: $timestamp, restarts: 0, dispatch_type: "initial", generation: 1, wait_for_blockers: true}')
    if [ "$person_mark" = true ] && [ "$_w_lost" != true ]; then
      _w_entry=$(jq -c '. + {by: "person"}' <<<"$_w_entry")
    fi
    if [ "$dry_run" = "true" ]; then
      echo "  would wait ${_w_tid} (would be queued; waits for ${_w_blocker}: ${_w_why})"
      if [ "$_w_lost" = true ]; then
        echo "  would requeue ${_w_tid}"
        requeued_count=$((requeued_count + 1))
      fi
      waiting_count=$((waiting_count + 1))
      [ "$person_mark" = true ] && [ "$_w_lost" != true ] && marked_count=$((marked_count + 1))
    elif _fleet_queue_append "$_w_entry" "$queue_file"; then
      echo "  waiting ${_w_tid} (queued; waits for ${_w_blocker}: ${_w_why})"
      if [ "$_w_lost" = true ]; then
        echo "  requeued ${_w_tid}"
        requeued_count=$((requeued_count + 1))
      else
        declare -f stamp_ticket_dispatch >/dev/null 2>&1 && stamp_ticket_dispatch "$_w_tid"
        [ "$person_mark" = true ] && marked_count=$((marked_count + 1))
      fi
      waiting_count=$((waiting_count + 1))
    else
      echo "  ERROR: failed to enqueue ${_w_tid} — dead-lettering" >&2
      echo "  dead-lettered ${_w_tid} → ${queue_file%.jsonl}-dead-letter.jsonl" >&2
      dead_letter_count=$((dead_letter_count + 1))
    fi
  done <<<"$waiting_list"

  # Sort ascending on the mapped dispatch rank (Urgent first, No priority last)
  local sorted
  sorted=$(echo "$dispatchable" | sort -t'|' -k1 -n | grep -v '^$' || true)
  # The summary's B2 counts, each only when it is not 0, so a dispatch that
  # queues nothing to wait prints the line it printed before.
  # person-start: entries this call wrote with the person mark (fresh loop
  # limits when fleetd takes them).
  _fleet_dispatch_more() {
    local more="" person_start=0
    [ "$person_mark" = true ] && person_start=$((marked_count + resume_count))
    [ "$waiting_count" -gt 0 ] && more="${more} | waiting ${waiting_count}"
    [ "$requeued_count" -gt 0 ] && more="${more} | requeued ${requeued_count}"
    [ "$person_start" -gt 0 ] && more="${more} | person-start ${person_start}"
    printf '%s' "$more"
  }
  if [ -z "$sorted" ]; then
    # All children were skipped by blocked-by resolution (or filtered out) —
    # the summary makes that visible instead of a silent "no dispatchable
    # tickets" when nothing was actually resumable either.
    if [ "$blocked_count" -gt 0 ] || [ "$not_ready_count" -gt 0 ] || [ "$resume_count" -gt 0 ] || [ "$dead_letter_count" -gt 0 ] || [ "$waiting_count" -gt 0 ]; then
      if [ "$dry_run" = "true" ]; then
        echo "[DRY-RUN] would resume ${resume_count} | blocked ${blocked_count} | not_ready ${not_ready_count}$(_fleet_dispatch_more) | would enqueue 0 ticket(s) for ${initiative_id}"
      else
        echo "fleet_dispatch: resumed ${resume_count} | dead-lettered ${dead_letter_count} | blocked ${blocked_count} | not_ready ${not_ready_count}$(_fleet_dispatch_more) | enqueued 0 ticket(s) for ${initiative_id}"
      fi
    else
      echo "no dispatchable tickets for ${initiative_id}"
    fi
    return 0
  fi

  # Step 4: Enforce the ticket cap (fleet_ticket_cap). Capacity counts live pipelines
  # only (dead logs must not jam the campaign) and reserves slots for this
  # epic's own pending queue entries — resume entries were appended first
  # (FIFO) and consume enforces the hard cap at spawn.
  local active_count queued_for_epic max_to_enqueue
  active_count=$(_active_pipeline_count "$workspace")
  queued_for_epic=$(_fleet_queued_count_for_epic "$workspace" "$initiative_id")
  max_to_enqueue=$((max_concurrent - active_count - queued_for_epic))
  if [ "$max_to_enqueue" -le 0 ]; then
    # Two users: no answer about the workers fills every place. Say so.
    local unknown_why=""
    if fleet_two_user; then
      unknown_why=$(fleet_workers_snapshot 2>&1 >/dev/null | tail -n 2 | tr '\n' ' ') || unknown_why=""
    fi
    echo "fleet_dispatch: at capacity (${active_count}/${max_concurrent} active, ${queued_for_epic} queued for ${initiative_id})${unknown_why:+ — ${unknown_why% }}"
    return 0
  fi

  echo "fleet_dispatch: ${active_count}/${max_concurrent} active (${queued_for_epic} queued for ${initiative_id}), can enqueue up to ${max_to_enqueue}"

  # Step 5: Write spawn queue
  local lost slots=0
  while IFS='|' read -r rank child_id priority lost; do
    [ -z "$child_id" ] && continue
    [ "$slots" -ge "$max_to_enqueue" ] && break

    # Idempotency: skip if already in queue
    if _queue_has_ticket "$child_id" "$queue_file"; then
      echo "  skip ${child_id} (already queued)"
      continue
    fi

    local entry
    entry=$(jq -nc \
      --arg tid "$child_id" \
      --arg reason "planned-dispatch from ${initiative_id}" \
      --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson restarts 0 \
      --argjson generation 1 \
      --arg dispatch_type "initial" \
      '{tid: $tid, reason: $reason, timestamp: $timestamp, restarts: $restarts, dispatch_type: $dispatch_type, generation: $generation}')
    # A lost child queued again is nobody's start: no person mark.
    if [ "$person_mark" = true ] && [ "$lost" != true ]; then
      entry=$(jq -c '. + {by: "person"}' <<<"$entry")
    fi

    if [ "$dry_run" = "true" ]; then
      echo "[DRY-RUN] would enqueue: ${entry}"
      [ "$lost" = true ] && echo "  would requeue ${child_id}"
    elif [ "$lost" = true ] && _fleet_queue_append "$entry" "$queue_file"; then
      echo "  requeued ${child_id} (priority=${priority})"
    elif [ "$lost" != true ] && _fleet_queue_append "$entry" "$queue_file"; then
      echo "  enqueued ${child_id} (priority=${priority})"
      # tracker-local-facts-read-migration (task 1.6): stamp the ticket
      # manifest's local dispatch flag at the same point a child is
      # actually marked dispatched — enqueue into the spawn queue, mirroring
      # state:execution's one-way semantics. Additive; no-op when the child
      # has no manifest (predates this migration).
      declare -f stamp_ticket_dispatch >/dev/null 2>&1 && stamp_ticket_dispatch "$child_id"
    else
      # Dead-lettered by the shared append function — the dead-letter file
      # must be manually replayed or the dispatch re-run.
      echo "  ERROR: failed to enqueue ${child_id} — dead-lettering" >&2
      echo "  dead-lettered ${child_id} → ${queue_file%.jsonl}-dead-letter.jsonl" >&2
      dead_letter_count=$((dead_letter_count + 1))
      continue
    fi
    slots=$((slots + 1))
    if [ "$lost" = true ]; then
      requeued_count=$((requeued_count + 1))
    else
      enqueued=$((enqueued + 1))
      [ "$person_mark" = true ] && marked_count=$((marked_count + 1))
    fi
  done <<<"$sorted"

  # Not for the automatic sweep (--auto): no person could have run it.
  if [ "$dry_run" != "true" ] && [ "$person_mark" != true ] && [ "${5:-false}" != true ] &&
    [ $((enqueued + resume_count + waiting_count)) -gt 0 ]; then
    fleet_no_person_mark_say "fleet_dispatch ${initiative_id}"
  fi

  # Summary is the LAST stdout line — the supervisor's dispatch_epic keeps it
  # as `message` and parses the per-tid `  resumed`/`  blocked`/`  enqueued`
  # lines above into the response arrays.
  if [ "$dry_run" = "true" ]; then
    echo "[DRY-RUN] would resume ${resume_count} | blocked ${blocked_count} | not_ready ${not_ready_count}$(_fleet_dispatch_more) | would enqueue ${enqueued} ticket(s) for ${initiative_id}"
  else
    echo "fleet_dispatch: resumed ${resume_count} | dead-lettered ${dead_letter_count} | blocked ${blocked_count} | not_ready ${not_ready_count}$(_fleet_dispatch_more) | enqueued ${enqueued} ticket(s) for ${initiative_id}"
  fi

  return 0
}

# ── fleet_stop_initiative ────────────────────────────────────────────────────────
# Epic-scoped stop: purge queue entries, escalate-kill running workers, write the
# stop-file. The SINGLE stop implementation — both the /fleet-controller stop
# skill subcommand and fleetd's POST /stop shell out here. Works with the daemon
# down: workers forked into their own process groups outlive a dead fleetd.
#
# Usage: fleet_stop_initiative <epic_id> [reason] [workspace]
# Emits a final structured line:
#   STOP_RESULT|purged=<json-array>|killed=<json-array>|pinned=<json-array>
# `killed` carries ONLY tids whose workers are verified dead; `pinned` carries
# every other tid recorded for the epic (refused/unverified kills, already-dead
# workers) — the stop-file union pins both.
fleet_stop_initiative() {
  local epic_id="$1"
  local reason="${2:-}"
  local workspace="${3:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"

  if [ -z "$epic_id" ]; then
    echo "ERROR: epic_id required" >&2
    echo "Usage: fleet_stop_initiative <EPIC_ID> [reason] [workspace]" >&2
    return 1
  fi

  local queue_file lock_file
  queue_file=$(_fleet_queue_file "$workspace")
  lock_file="${queue_file}.${epic_id}.dispatch.lock"
  (
    if ! command flock -w "${FLEET_DISPATCH_LOCK_TIMEOUT:-5}" 9; then
      echo "ERROR: dispatch lock busy for ${epic_id} after ${FLEET_DISPATCH_LOCK_TIMEOUT:-5}s" >&2
      exit 1
    fi
    declare -f fleet_view_scan >/dev/null 2>&1 && fleet_view_scan "$workspace"
    _fleet_stop_initiative_locked "$epic_id" "$reason" "$workspace"
  ) 9>"$lock_file"
}

_fleet_stop_initiative_locked() {
  local epic_id="$1" reason="$2" workspace="$3"
  local queue_file state_dir
  queue_file=$(_fleet_queue_file "$workspace")
  state_dir=$(_fleet_state_dir "$workspace")

  # 0. Resolve the epic's children from Linear — the child tid set makes
  # purge, kill, and pin cover children whose queue was already empty at
  # stop time (the CRE-9 gap: `tickets: []` pinned nothing). A children-query
  # failure degrades with a warning and an empty set — stop never aborts on
  # a Linear outage or a missing API key; the reason/registry-derived tid
  # list still lands in the stop-file. (The API-key guard also keeps stop
  # hermetic in offline/keyless test environments — no curl to Linear.)
  local child_set="" child_tid _fbf_log
  local children_resp children_json children_fallback=0
  if [ -n "${LINEAR_API_KEY:-}" ]; then
    # `|| children_resp=""`: linear-api.sh sources with `set -e`, which
    # leaks into the caller shell — a failing query (curl down, mock
    # returning 1) must degrade here, never kill the stop. get_parent_with_
    # children can itself call `exit` on a hard client failure
    # (check_api_key/linear_graphql) — always inside this command
    # substitution's own subshell, so it never kills the caller either.
    children_resp=$(get_parent_with_children "$epic_id" 2>/dev/null) || children_resp=""
  fi
  # get_parent_with_children never guards .data.issue itself, so a
  # nonexistent epic comes back as {parent:{id:null,...}, children:[]} —
  # indistinguishable from "real epic, zero children" by children alone.
  # Guard on parent.id instead (the tracker-client-consolidation equivalent
  # of the old `.data.issue.children.nodes != null` check, which caught a
  # null `.data.issue` the same way).
  if [ -z "${children_resp:-}" ] || ! echo "${children_resp:-}" | jq -e '.parent.id != null' >/dev/null 2>&1; then
    # Fail closed on the pin guarantee: with Linear unreachable, the true
    # child set is unknowable, and an unpinned incomplete child is exactly
    # what lets a stopped campaign resurrect on the next restart
    # (reconciliation re-enqueues it). Fall back to every incomplete
    # pipeline log in the workspace — the 2b loop below already filters to
    # incomplete-only, so completed pipelines stay unpinned. Over-pinning
    # unrelated epics' mid-flight tickets is the cost of the outage; an
    # explicit stop-file clear unpins them, and their own dispatch cycles
    # keep working meanwhile.
    children_fallback=1
    echo "fleet_stop: WARNING: cannot fetch children of ${epic_id} (Linear unreachable) — falling back to state-dir derivation; every incomplete pipeline log in ${workspace} is pinned" >&2
    for _fbf_log in "$workspace"/*-pipeline.log; do
      [ -f "$_fbf_log" ] || continue
      child_tid=$(basename "$_fbf_log" | sed 's/-pipeline.log$//')
      child_set="${child_set}${child_tid}"$'\n'
    done
  else
    children_json=$(echo "$children_resp" | jq -r '.children[]?.identifier // empty' 2>/dev/null)
    while IFS= read -r child_tid; do
      [ -z "$child_tid" ] && continue
      child_set="${child_set}${child_tid}"$'\n'
    done <<<"$children_json"
  fi
  # Purge-by-tid uses child_set too; in fallback mode that over-purges
  # unrelated epics' queue entries. They are re-enqueued by their own
  # dispatch/reconcile cycles — the stop sticking is the higher guarantee.

  # 1. Purge queue entries whose reason names this epic. Malformed lines are
  # kept untouched. Read AND rewrite both happen under the queue flock —
  # mirroring the consume-time rewrite — so an append landing mid-purge
  # (another epic's dispatch, startup reconcile) is never clobbered. The
  # flock result is checked: a busy lock aborts the stop instead of silently
  # reporting a purge that did not happen.
  local purged="[]" purged_tmp purge_rc=0
  if [ -f "$queue_file" ]; then
    purged_tmp=$(mktemp)
    (
      flock -w "${FLEET_QUEUE_LOCK_TIMEOUT:-5}" 9 || exit 1
      local kept="" line entry tid entry_reason do_purge
      while IFS= read -r line; do
        [ -z "$line" ] && continue
        if ! entry=$(echo "$line" | jq -c . 2>/dev/null); then
          kept="${kept}${line}"$'\n'
          continue
        fi
        tid=$(echo "$entry" | jq -r '.tid // empty' 2>/dev/null)
        entry_reason=$(echo "$entry" | jq -r '.reason // empty' 2>/dev/null)
        # Purge by reason (dispatch OR campaign-resume) or by child tid —
        # a resume entry must die with the stop, and a child-tid entry with
        # some other reason still belongs to this epic.
        do_purge=false
        if grep -qE "(planned-dispatch|campaign-resume) from ${epic_id}( |$)" <<<"$entry_reason"; then
          do_purge=true
        elif [ -n "$child_set" ] && grep -qx "$tid" <<<"$child_set"; then
          do_purge=true
        fi
        if [ "$do_purge" = "true" ]; then
          printf '%s\n' "$tid" >>"$purged_tmp"
          echo "  purged ${tid} from queue"
        else
          kept="${kept}${line}"$'\n'
        fi
      done <"$queue_file"
      if [ -n "$kept" ]; then
        printf '%s' "$kept" >"$queue_file"
      else
        rm -f "$queue_file"
      fi
      # `|| purge_rc=$?` (not a plain capture): linear-api.sh sources with
      # `set -e`, so a failing subshell would kill the whole caller before
      # the rc could be checked. The || form keeps the failure in a
      # condition context while still capturing the rc.
    ) 9>"${queue_file}.lock" || purge_rc=$?
    if [ "$purge_rc" -ne 0 ]; then
      rm -f "$purged_tmp"
      echo "ERROR: queue purge failed (flock rc=${purge_rc}) — stop aborted" >&2
      return 1
    fi
    if [ -s "$purged_tmp" ]; then
      purged=$(jq -R -s -c 'split("\n") | map(select(length > 0))' "$purged_tmp" 2>/dev/null || echo "[]")
    fi
    rm -f "$purged_tmp"
  fi

  # 2. Kill running workers whose run-registry reason names this epic, or
  # whose ticket the tracker named as a child (a child started by the orphan
  # reconcile or by a person has another reason), via
  # fleet_kill_pipeline's verified escalation. The fallback child list names
  # other epics' tickets too, so with it only the reason counts. `killed` carries ONLY tids
  # verified dead; every other tid for this epic — survivors of a refused or
  # unverified kill, and workers already dead — lands in `pinned` so the
  # stop-file union pins them regardless. Reconciliation must never
  # resurrect a ticket of a stopped epic.
  local killed="[]" killed_list="" pinned="[]" pinned_list=""
  local run_file run_data run_tid run_reason run_pid
  # Pin first: the stop-file names every ticket of the kill loop before the
  # first kill, so a fleetd cycle that sees a worker die inside this stop
  # finds the pin. Step 3 writes the file again with the full list.
  local pre_list="" pre_existing="[]" pre_tickets
  for run_file in "${state_dir}"/*-run.json; do
    [ -f "$run_file" ] || continue
    run_data=$(cat "$run_file" 2>/dev/null || true)
    run_tid=$(echo "$run_data" | jq -r '.tid // empty' 2>/dev/null)
    run_reason=$(echo "$run_data" | jq -r '.reason // empty' 2>/dev/null)
    [ -z "$run_tid" ] && continue
    if _fleet_stop_run_matches "$epic_id" "$run_tid" "$run_reason" "$child_set" "$children_fallback"; then
      pre_list="${pre_list}${run_tid}"$'\n'
    fi
  done
  if [ -n "$pre_list" ]; then
    if _fleet_is_stopped "$workspace" "$epic_id"; then
      pre_existing=$(jq -c '.tickets // []' "$(_fleet_epic_stop_file "$workspace" "$epic_id")" 2>/dev/null || echo "[]")
    fi
    pre_tickets=$(printf '%s' "$pre_list" | jq -R -s -c --argjson p "$purged" --argjson e "$pre_existing" \
      '($p + $e + (split("\n") | map(select(length > 0)))) | unique' 2>/dev/null || echo "")
    if [ -n "$pre_tickets" ]; then
      _fleet_stop_write "$workspace" "$epic_id" "$pre_tickets" "$reason"
    fi
  fi
  for run_file in "${state_dir}"/*-run.json; do
    [ -f "$run_file" ] || continue
    run_data=$(cat "$run_file" 2>/dev/null || true)
    [ -z "$run_data" ] && continue
    run_tid=$(echo "$run_data" | jq -r '.tid // empty' 2>/dev/null)
    run_reason=$(echo "$run_data" | jq -r '.reason // empty' 2>/dev/null)
    run_pid=$(echo "$run_data" | jq -r '.pid // empty' 2>/dev/null)
    [ -z "$run_tid" ] && continue
    if _fleet_stop_run_matches "$epic_id" "$run_tid" "$run_reason" "$child_set" "$children_fallback"; then
      # Dead worker: nothing to kill, but pin it anyway — a FIRST stop must
      # record it, or restart reconciliation resurrects the ticket.
      if ! _fleet_stop_worker_alive "$run_tid" "$run_pid"; then
        pinned_list="${pinned_list}${run_tid}"$'\n'
        echo "  ${run_tid} — worker pid gone, pinned (no kill needed)"
        continue
      fi
      if declare -f fleet_kill_pipeline >/dev/null 2>&1; then
        if fleet_kill_pipeline "$run_tid" "epic-stop ${epic_id}" "$workspace" >/dev/null 2>&1; then
          # fleet_kill_pipeline returns 0 even on kill-unverified (PID-reuse
          # guard declined to signal). Verify liveness so `killed` only ever
          # reports workers actually terminated; unverified survivors are
          # pinned so reconciliation cannot resurrect them.
          if _fleet_stop_worker_alive "$run_tid" "$run_pid"; then
            pinned_list="${pinned_list}${run_tid}"$'\n'
            echo "  ${run_tid} survived escalation (kill-unverified) — pinned"
          else
            killed_list="${killed_list}${run_tid}"$'\n'
            echo "  killed ${run_tid}"
          fi
        else
          # Refused/deferred kill (flow.sh mutex held, no pipeline log, or
          # survived SIGKILL): the worker may still be running — pin it,
          # but do NOT report it as killed. The daemon keeps supervising it.
          pinned_list="${pinned_list}${run_tid}"$'\n'
          echo "  kill refused for ${run_tid} — pinned, still supervised"
        fi
      else
        pinned_list="${pinned_list}${run_tid}"$'\n'
        echo "  WARNING: fleet_kill_pipeline not available — ${run_tid} pinned without kill" >&2
      fi
    fi
  done

  # 2b. Pin every child with an incomplete pipeline log — the missing source
  # of truth that let an orphan get re-adopted after a stop with an empty
  # queue and no live workers. Classification is log-based and kill-aware
  # (kill outcomes count as resumable), so the pin must be too. Fallback
  # when the classifier is unavailable: any log without an outcome line.
  local child_log child_state
  while IFS= read -r child_tid; do
    [ -z "$child_tid" ] && continue
    child_log="${workspace}/${child_tid}-pipeline.log"
    # A dangling link, a FIFO or a directory at the name is a log this side
    # does not read: it is pinned like a link to a file, not skipped.
    [ -e "$child_log" ] || [ -L "$child_log" ] || continue
    if declare -f fleet_ticket_terminal_state >/dev/null 2>&1; then
      child_state=$(fleet_ticket_terminal_state "$child_tid" "$child_log")
    elif ! wz_view "$child_log"; then
      child_state="unreadable"
    elif command grep -q '|META|outcome|' "$_WZ_PATH" 2>/dev/null; then
      # Classifier unavailable: the conservative fallback is only to pin
      # logs without ANY outcome line — a completed pipeline stays unpinned
      # (it could not resume anyway).
      continue
    else
      child_state="incomplete"
    fi
    if [ "$child_state" = "unreadable" ]; then
      pinned_list="${pinned_list}${child_tid}"$'\n'
      echo "  pinned ${child_tid} (log unreadable)"
    elif [ "$child_state" = "incomplete" ]; then
      pinned_list="${pinned_list}${child_tid}"$'\n'
      echo "  pinned ${child_tid} (incomplete pipeline)"
    fi
  done <<<"$child_set"

  # sort -u: the same tid can legitimately land in the list twice — a dead
  # run-registry worker AND an incomplete pipeline log (children fallback) —
  # and the STOP_RESULT arrays must not carry duplicates.
  if [ -n "$killed_list" ]; then
    killed=$(echo "$killed_list" | grep -v '^$' | sort -u | jq -R -s -c 'split("\n") | map(select(length > 0))' 2>/dev/null || echo "[]")
  fi
  if [ -n "$pinned_list" ]; then
    pinned=$(echo "$pinned_list" | grep -v '^$' | sort -u | jq -R -s -c 'split("\n") | map(select(length > 0))' 2>/dev/null || echo "[]")
  fi

  # 3. Write the stop-file with the union of purged, killed, pinned, and any
  # tickets pinned by an existing stop-file — an idempotent re-stop must
  # never unpin tickets a previous stop recorded.
  local existing="[]"
  if _fleet_is_stopped "$workspace" "$epic_id"; then
    existing=$(jq -c '.tickets // []' "$(_fleet_epic_stop_file "$workspace" "$epic_id")" 2>/dev/null || echo "[]")
  fi
  local tickets
  tickets=$(jq -nc --argjson p "$purged" --argjson k "$killed" --argjson n "$pinned" --argjson e "$existing" '($p + $k + $n + $e) | unique')
  _fleet_stop_write "$workspace" "$epic_id" "$tickets" "$reason"
  echo "stop-file written: stop-${epic_id}.json ($(echo "$tickets" | jq 'length') ticket(s) pinned)"

  echo "STOP_RESULT|purged=${purged}|killed=${killed}|pinned=${pinned}"
  return 0
}

# ── Sourceable/executable guard ──────────────────────────────────────────────────
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  # Shared scripts freshness (lib/lib-sync-check.sh): a plugin updated inside a
  # running session fires no SessionStart, so this entry point brings
  # ~/.claude/skills to the installed version itself. Acts only for an installed
  # copy (under ~/.claude/skills or the plugin cache); a checkout does nothing.
  # After a sync this file may have been rewritten under bash, so it runs itself
  # again once (LIB_SYNC_REEXEC stops a second time). One `if`, which bash reads
  # in full before it runs any of it. Fail-open; TICKET_LIB_SYNC_CHECK=off.
  if [ -z "${LIB_SYNC_REEXEC:-}" ]; then
    _ls_f="$_DISPATCH_DIR/lib-sync-check.sh"
    if [ -f "$_ls_f" ]; then
      # shellcheck source=/dev/null
      source "$_ls_f" 2>/dev/null || true
    fi
    if declare -f lib_sync_entry >/dev/null 2>&1 && lib_sync_entry "${BASH_SOURCE[0]}"; then
      export LIB_SYNC_REEXEC=1
      exec bash "$0" "$@"
    fi
  fi
  INITIATIVE_ID="${1:-}"
  WORKSPACE="${2:-$(fleet_log_dir_or "${FLEET_PIPELINE_LOG_DIR:-./logs}")}"
  # --resume may follow the workspace; the other words are not a person's.
  _DISPATCH_RESUME=""
  for _dispatch_arg in "${@:3}"; do
    [ "$_dispatch_arg" != "--resume" ] || _DISPATCH_RESUME=1
  done
  # Run as a script from a person's own shell: a person's command. An agent
  # session or a fleetd worker (human_terminal_agent_context) gets no mark.
  if fleet_not_agent; then
    fleet_dispatch_initiative "$INITIATIVE_ID" "$WORKSPACE" ${_DISPATCH_RESUME:+--resume} --by-person
  else
    fleet_dispatch_initiative "$INITIATIVE_ID" "$WORKSPACE" ${_DISPATCH_RESUME:+--resume}
  fi
fi
