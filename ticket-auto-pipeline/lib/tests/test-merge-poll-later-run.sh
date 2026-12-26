#!/usr/bin/env bash
# test-merge-poll-later-run.sh — a merge a person makes after the run ended is
# recorded by the next run of the ticket (plugin-repo-split 2.6):
# merge-poll.sh --later-run, and pipeline-finalize.sh's call of it.
#
# The case: a run ends with its pull request open (a person merges it). The
# person merges, then runs /ticket-auto again. That run makes no pull request,
# so its run event has pr:null, the sweep's candidate list drops the ticket,
# and before this change nothing recorded the merge: uat-pass stayed refused
# (exit 11) and a ticket waiting in Review never reached Done.
#
# `gh` is a stub on PATH: no network. flow.sh is the real one, against a temp
# REPOS_ROOT; the board driver is a stub.
# -u (nounset) intentionally omitted, as in test-merge-poll.sh.
set -eo pipefail
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS MERGE_POLL_CONTROL_GIVEN_UP
unset FLEET_GENERATION FLEET_STATE_DIR FLEET_WORKER_PID TICKET_RUN_TRIGGER LOG_FILE TAP_LOG HB_LOG_FILE MERGE_POLL_MIN_INTERVAL_SECS

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
FLOW_SH="$LIB_DIR/../skills/ticket-flow/flow.sh"
MP="$LIB_DIR/merge-poll.sh"

PASS=0
FAIL=0
_ok() {
  echo "PASS: $1"
  PASS=$((PASS + 1))
}
_ko() {
  echo "FAIL: $1"
  FAIL=$((FAIL + 1))
}
_is() { # label want got
  if [ "$2" = "$3" ]; then _ok "$1"; else _ko "$1 (want '$2', got '$3')"; fi
}

source "$LIB_DIR/manifest-read.sh"

ORIG_PATH="$PATH"
ORIG_HOME="$HOME"
W=""
_world() {
  W=$(mktemp -d)
  W=$(cd "$W" && pwd -P)
  mkdir -p "$W/bin" "$W/repos/tickets/logs" "$W/drivers" "$W/home/.claude"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$W/drivers/linear.sh"
  chmod +x "$W/drivers/linear.sh"
  export HOME="$W/home" PATH="$W/bin:$ORIG_PATH"
  export REPOS_ROOT="$W/repos" CLAUDE_SKILLS_LIB="$LIB_DIR" TICKET_FLOW_LOCK_DIR="$W/locks"
  export OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE="$W/drivers" FLEET_PIPELINE_LOG_DIR="$W/repos/tickets/logs"
  export FLOW_RUN_FLOW_SH="$FLOW_SH"
  L="$W/repos/tickets/logs"
  RUNS="$L/runs.jsonl"
}
_world_rm() {
  export HOME="$ORIG_HOME" PATH="$ORIG_PATH"
  unset REPOS_ROOT CLAUDE_SKILLS_LIB TICKET_FLOW_LOCK_DIR OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE FLEET_PIPELINE_LOG_DIR FLOW_RUN_FLOW_SH
  rm -rf "$W" 2>/dev/null || true
}
# _gh STATE — the stub answers every `gh pr view` with STATE and counts calls.
_gh() {
  local merged_at=null commit=null
  [ "$1" = MERGED ] && merged_at='"2026-09-02T00:00:00Z"' && commit='{"oid":"abc123"}'
  cat >"$W/bin/gh" <<GH
#!/usr/bin/env bash
echo x >>"$W/gh-calls"
echo '{"state":"$1","mergedAt":$merged_at,"mergeCommit":$commit,"baseRefName":"main"}'
GH
  chmod +x "$W/bin/gh"
}
_gh_calls() {
  [ -f "$W/gh-calls" ] || {
    echo 0
    return 0
  }
  wc -l <"$W/gh-calls" | tr -d ' '
}
_flow() { (cd "$W/repos/tickets" && bash "$FLOW_SH" "$@" >/dev/null 2>&1); }
_stage() { get_ticket_manifest_field "$1" stage 2>/dev/null; }
_n_merged() { grep -c "\"tid\":\"$1\".*\"state\":\"merged\"" "$RUNS" 2>/dev/null || true; }
# _ticket TID OBSERVED_AGO REVIEW_TRIGGER — a finished first run that left pull
# request 7 of acme/app open (one `open` observation, OBSERVED_AGO old), then
# a second run that made no pull request (a run event with pr:null).
_ticket() {
  local tid="$1" ago seen
  ago=$(date -u -d "2 hours ago" +%Y-%m-%dT%H:%M:%SZ)
  seen=$(date -u -d "$2" +%Y-%m-%dT%H:%M:%SZ)
  _flow "$tid" implement-complete
  _flow "$tid" "$3"
  {
    echo "$ago|META|schema|info|1"
    echo "$ago|META|run-id|info|{\"run_id\":\"r1-$tid\"}"
    echo "$ago|META|branch-context|info|base=main;integration=main;source=default;ticket=feat/x"
    echo "$ago|META|pr-created|info|{\"pr\":7,\"url\":\"https://github.com/acme/app/pull/7\",\"repo\":\"acme/app\"}"
    echo "$ago|PR-REVIEW|merge-decision|done|skipped: this pull request waits for a person's merge"
    echo "$ago|MAINTENANCE|maintenance|done|clean"
    echo "$ago|META|outcome|info|completed: STEP_6"
  } >"$L/$tid-pipeline.log"
  {
    echo "{\"kind\":\"run\",\"tid\":\"$tid\",\"run_id\":\"r1-$tid\",\"ended_at\":\"$ago\",\"pr\":{\"pr\":7,\"url\":\"https://x\",\"repo\":\"acme/app\"},\"observed_at\":\"$ago\"}"
    echo "{\"kind\":\"merge\",\"tid\":\"$tid\",\"pr\":7,\"repo\":\"acme/app\",\"state\":\"open\",\"merged_at\":null,\"merge_sha\":null,\"observed_at\":\"$seen\"}"
  } >>"$RUNS"
}
_second_run_event() {
  echo "{\"kind\":\"run\",\"tid\":\"$1\",\"run_id\":\"r2-$1\",\"ended_at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"pr\":null,\"observed_at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" >>"$RUNS"
}
_later() { (cd "$W/repos/tickets" && bash "$MP" --later-run "$@"); }

echo "=== the fault: after a second run the sweep no longer reads the pull request ==="
_world
_ticket TKT-1 "1 hour ago" pr-review-pass-uat
_is "a ticket with a UAT step is in UAT" UAT "$(_stage TKT-1)"
rc=0
_flow TKT-1 uat-pass || rc=$?
_is "uat-pass is refused while the pull request is open" 11 "$rc"
_gh MERGED
_second_run_event TKT-1
(cd "$W/repos/tickets" && MERGE_POLL_MIN_INTERVAL_SECS=0 bash "$MP" --tid TKT-1 "$RUNS") >/dev/null 2>&1 || true
_is "the sweep reads nothing for a ticket whose latest run has no pull request" 0 "$(_gh_calls)"

echo "=== --later-run records the merge; the person's UAT step then passes ==="
_later TKT-1 "$RUNS" >/dev/null 2>&1
_is "one read of the pull request" 1 "$(_gh_calls)"
_is "a merged observation is on record" 1 "$(_n_merged TKT-1)"
_is "a ticket in UAT is not moved by the merge" UAT "$(_stage TKT-1)"
_is "pr-merged is in the outbox" 1 "$(grep -c '"event":"pr-merged"' "$L/TKT-1-outbox.jsonl" 2>/dev/null || true)"
rc=0
_flow TKT-1 uat-pass || rc=$?
_is "uat-pass is accepted now" 0 "$rc"
_is "the ticket is Done" Done "$(_stage TKT-1)"
_later TKT-1 "$RUNS" >/dev/null 2>&1
_is "a merge on record is not read again" 1 "$(_gh_calls)"
_world_rm

echo "=== a ticket that waits in Review for a person's merge is closed ==="
_world
_ticket TKT-2 "1 hour ago" pr-review-pass-merge-pending
_second_run_event TKT-2
_gh OPEN
_later TKT-2 "$RUNS" >/dev/null 2>&1
_is "still open: an open observation, nothing closed" "Review 0" "$(_stage TKT-2) $(_n_merged TKT-2)"
_gh MERGED
MERGE_POLL_MIN_INTERVAL_SECS=0 _later TKT-2 "$RUNS" >/dev/null 2>&1
_is "merged: the ticket moves to Done" "Done 1" "$(_stage TKT-2) $(_n_merged TKT-2)"
_is "merge-observed fired once" 1 "$(grep -c '"event":"merge-observed"' "$L/TKT-2-outbox.jsonl" 2>/dev/null || true)"
_world_rm

echo "=== the floor between two reads, and the control rules ==="
_world
_ticket TKT-3 "5 minutes ago" pr-review-pass-uat
_second_run_event TKT-3
_gh MERGED
_later TKT-3 "$RUNS" >/dev/null 2>&1
_is "observed 5 minutes ago: not read again inside the floor" "0 0" "$(_gh_calls) $(_n_merged TKT-3)"
out=$(FLEET_CONTROL_FACTS_DIR="$W/facts" MERGE_POLL_MIN_INTERVAL_SECS=0 _later TKT-3 "$RUNS" 2>&1) || true
_is "control rules on: nothing read" "0 0" "$(_gh_calls) $(_n_merged TKT-3)"
grep -q "read by fleetd's sweep" <<<"$out" && _ok "control rules on: says who reads it" || _ko "control rules on: $out"
MERGE_POLL_MIN_INTERVAL_SECS=0 _later TKT-3 "$RUNS" >/dev/null 2>&1
_is "no floor: read and recorded" "1 1" "$(_gh_calls) $(_n_merged TKT-3)"
rc=0
_later 'bad id' "$RUNS" >/dev/null 2>&1 || rc=$?
_is "a ticket id that is no id: nothing, exit 0" "0 1" "$rc $(_gh_calls)"
rc=0
_later TKT-9 "$RUNS" >/dev/null 2>&1 || rc=$?
_is "a ticket with no log: nothing, exit 0" "0 1" "$rc $(_gh_calls)"
_world_rm

echo "=== pipeline-finalize.sh: the second run's finalize records the merge ==="
# _finalize_second_run TID [ENV=VALUE...] — what a second /ticket-auto run
# leaves in the log (a new run id, no pull request), then its finalize.
_finalize_second_run() {
  local tid="$1"
  shift
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|run-id|info|{\"run_id\":\"r2-$tid\"}" >>"$L/$tid-pipeline.log"
  (cd "$W/repos/tickets" && env "$@" bash "$LIB_DIR/pipeline-finalize.sh" "$tid" 0 "$L/$tid-pipeline.log" >/dev/null 2>&1) || true
}
_world
_ticket TKT-4 "5 minutes ago" pr-review-pass-uat
_gh MERGED
_finalize_second_run TKT-4 POSTMORTEM_ENABLED=false
_is "the second run's event names no pull request" null "$(grep '"run_id":"r2-TKT-4"' "$RUNS" | jq -c '.pr')"
_is "a person's run reads GitHub at once, inside the floor too" "1 1" "$(_gh_calls) $(_n_merged TKT-4)"
rc=0
_flow TKT-4 uat-pass || rc=$?
_is "uat-pass is accepted after the second run" "0 Done" "$rc $(_stage TKT-4)"
_world_rm

_world
_ticket TKT-5 "5 minutes ago" pr-review-pass-uat
_gh MERGED
_finalize_second_run TKT-5 POSTMORTEM_ENABLED=false FLEET_WORKER_PID=1 FLEET_GENERATION=1
_is "a fleetd worker's finalize keeps the floor" "0 0" "$(_gh_calls) $(_n_merged TKT-5)"
_world_rm

# A ticket that never had a pull request: finalize reads nothing.
_world
_gh MERGED
_flow TKT-6 implement-complete
{
  echo "2026-01-01T00:00:00Z|META|schema|info|1"
  echo "2026-01-01T00:00:00Z|META|run-id|info|{\"run_id\":\"r1-TKT-6\"}"
} >"$L/TKT-6-pipeline.log"
(cd "$W/repos/tickets" && POSTMORTEM_ENABLED=false bash "$LIB_DIR/pipeline-finalize.sh" TKT-6 0 "$L/TKT-6-pipeline.log" >/dev/null 2>&1) || true
_is "no pull request in any run: GitHub is not read" 0 "$(_gh_calls)"
_world_rm

echo ""
echo "merge-poll-later-run: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
