#!/usr/bin/env bash
# test-control-facts-off-merge-poll.sh — frozen fixture merge-poll/
# (control-recorded-facts slice 0, design "Frozen fixtures").
#
# lib/merge-poll.sh over one runs.jsonl with nine tickets: the candidates it
# picks, the merge records it appends (gh stubbed per pull request), the
# pr-merged events, the gh calls it makes, and which tickets the
# merge-observed close moves from Review to Done (real flow-run.sh and
# flow.sh, a stub board driver). Recorded on main before any caller reads
# control facts; later slices must reproduce it with FLEET_CONTROL_FACTS and
# FLEET_CONTROL_FACTS_DIR unset.
#
#   test-control-facts-off-merge-poll.sh [--print | --record [--allow-changed-source]]
set -uo pipefail

# shellcheck source=control-facts-off-fixture.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/control-facts-off-fixture.sh"

CFF_NAME=merge-poll
CFF_KIND=dir
CFF_SOURCES="lib/merge-poll.sh lib/branch-resolve.sh lib/events.sh lib/manifest-read.sh lib/run-summary.sh lib/flow-run.sh skills/ticket-flow/flow.sh skills/ticket-flow/workflow.json"

FLOW_SH="$CFF_PLUGIN_DIR/skills/ticket-flow/flow.sh"

# tid|pr|repo|gh answer|ended|earlier merge record|base of the run|review trigger
#   gh answer: MERGED, OPEN, CLOSED, FAIL (gh exits 1), MERGED-OTHER-BASE
#   ended:     recent (1 hour ago) | old (2020, past the 14-day limit)
#   earlier:   none | recent-open (observed a minute ago) | merged (terminal)
#   review:    the flow trigger that leaves the ticket at Review (or "-")
TICKETS='MPF-1|1|acme/repo|MERGED|recent|none|develop|pr-review-pass-merge-pending
MPF-2|2|acme/repo|OPEN|recent|none|develop|pr-review-pass-merge-pending
MPF-3|3||MERGED|recent|none|develop|-
MPF-4|4|acme/repo|MERGED|old|none|develop|-
MPF-5|5|acme/repo|MERGED|recent|recent-open|develop|pr-review-pass-merge-pending
MPF-6|6|acme/repo|MERGED|recent|merged|develop|-
MPF-7|7|acme/repo|CLOSED|recent|none|develop|-
MPF-8|8|acme/repo|FAIL|recent|none|develop|-
MPF-9|9|acme/repo|MERGED-OTHER-BASE|recent|none|develop|pr-review-pass-merge-pending
MPF-10|10|acme/repo|MERGED|recent|none|develop|pr-review-pass-uat'

_cff_record() {
  local out="$1" ws="$CFF_WORK/w" line tid pr repo gh ended earlier base review recent minute
  mkdir -p "$ws/bin" "$ws/repos" "$ws/logs" "$ws/drivers" "$ws/locks" "$ws/home"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$ws/drivers/linear.sh"
  chmod +x "$ws/drivers/linear.sh"
  # gh: answers `pr view N` from $ws/gh/N.json, or fails for FAIL.
  mkdir -p "$ws/gh"
  cat >"$ws/bin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$ws/gh.calls"
if [ "\$1 \$2" = "pr view" ] && [ -f "$ws/gh/\$3.json" ]; then cat "$ws/gh/\$3.json"; exit 0; fi
exit 1
EOF
  chmod +x "$ws/bin/gh"
  : >"$ws/gh.calls"
  recent=$(date -u -d "1 hour ago" +%Y-%m-%dT%H:%M:%SZ)
  minute=$(date -u -d "1 minute ago" +%Y-%m-%dT%H:%M:%SZ)

  export HOME="$ws/home" PATH="$ws/bin:$PATH" REPOS_ROOT="$ws/repos" CLAUDE_SKILLS_LIB="$CFF_LIB_DIR"
  export TICKET_FLOW_LOCK_DIR="$ws/locks" OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE="$ws/drivers"
  export FLEET_PIPELINE_LOG_DIR="$ws/logs" FLOW_RUN_FLOW_SH="$FLOW_SH" USER=tester
  unset FLEET_STATE_DIR MERGE_POLL_MIN_INTERVAL_SECS MERGE_POLL_MAX_AGE_DAYS MERGE_POLL_FLOW_RUN

  while IFS='|' read -r tid pr repo gh ended earlier base review; do
    bash "$FLOW_SH" "$tid" implement-complete >/dev/null 2>&1
    [ "$review" = - ] || bash "$FLOW_SH" "$tid" "$review" >/dev/null 2>&1
    {
      echo "2026-01-01T00:00:00Z|META|branch-context|info|base=$base;integration=;source=default;ticket=feat/x;uat-policy=per-ticket;merge-policy="
      if [ -n "$repo" ]; then
        echo "2026-01-01T00:00:01Z|META|pr-created|info|{\"pr\":$pr,\"url\":\"https://github.com/$repo/pull/$pr\",\"repo\":\"$repo\"}"
      fi
      echo "2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|skipped: complex ticket (no merge policy) requires human merge"
      echo "2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6"
    } >"$ws/logs/$tid-pipeline.log"
    local end_ts="$recent" repo_json="null"
    [ "$ended" = old ] && end_ts="2020-01-01T00:00:00Z"
    [ -z "$repo" ] || repo_json="\"$repo\""
    echo "{\"kind\":\"run\",\"tid\":\"$tid\",\"run_id\":\"r-$tid\",\"ended_at\":\"$end_ts\",\"pr\":{\"pr\":$pr,\"url\":\"https://x/$pr\",\"repo\":$repo_json},\"observed_at\":\"$end_ts\"}" >>"$ws/logs/runs.jsonl"
    case "$earlier" in
    recent-open) echo "{\"kind\":\"merge\",\"tid\":\"$tid\",\"pr\":$pr,\"repo\":\"$repo\",\"state\":\"open\",\"merged_at\":null,\"merge_sha\":null,\"observed_at\":\"$minute\"}" >>"$ws/logs/runs.jsonl" ;;
    merged) echo "{\"kind\":\"merge\",\"tid\":\"$tid\",\"pr\":$pr,\"repo\":\"$repo\",\"state\":\"merged\",\"merged_at\":\"2026-01-02T00:00:00Z\",\"merge_sha\":\"old111\",\"observed_at\":\"$recent\"}" >>"$ws/logs/runs.jsonl" ;;
    esac
    case "$gh" in
    MERGED) echo "{\"state\":\"MERGED\",\"mergedAt\":\"2026-09-02T00:00:00Z\",\"mergeCommit\":{\"oid\":\"sha$pr\"},\"baseRefName\":\"$base\",\"mergedBy\":{\"login\":\"a-person\"}}" >"$ws/gh/$pr.json" ;;
    MERGED-OTHER-BASE) echo "{\"state\":\"MERGED\",\"mergedAt\":\"2026-09-02T00:00:00Z\",\"mergeCommit\":{\"oid\":\"sha$pr\"},\"baseRefName\":\"main\",\"mergedBy\":{\"login\":\"a-person\"}}" >"$ws/gh/$pr.json" ;;
    OPEN) echo "{\"state\":\"OPEN\",\"mergedAt\":null,\"mergeCommit\":null,\"baseRefName\":\"$base\"}" >"$ws/gh/$pr.json" ;;
    CLOSED) echo "{\"state\":\"CLOSED\",\"mergedAt\":null,\"mergeCommit\":null,\"baseRefName\":\"$base\"}" >"$ws/gh/$pr.json" ;;
    esac
  done <<<"$TICKETS"

  # Outbox lengths before the sweep: only what the sweep adds is recorded.
  declare -A before=()
  while IFS='|' read -r tid _; do
    before[$tid]=$(wc -l <"$ws/logs/$tid-outbox.jsonl" 2>/dev/null || echo 0)
  done <<<"$TICKETS"
  local runs_before
  runs_before=$(wc -l <"$ws/logs/runs.jsonl")

  (
    # shellcheck source=../merge-poll.sh
    source "$CFF_LIB_DIR/merge-poll.sh"
    merge_poll_candidates "$ws/logs/runs.jsonl" | jq -S . | cff_norm "$CFF_WORK" >"$out/candidates.json"
  )
  # The CLI, as fleet-controller runs it; twice, so a repeat is recorded too.
  local rc1=0 rc2=0
  bash "$CFF_LIB_DIR/merge-poll.sh" "$ws/logs/runs.jsonl" >"$ws/sweep1.out" 2>&1 || rc1=$?
  bash "$CFF_LIB_DIR/merge-poll.sh" "$ws/logs/runs.jsonl" >"$ws/sweep2.out" 2>&1 || rc2=$?
  {
    printf '# merge-poll.sh RUNS_FILE, run twice, with FLEET_CONTROL_FACTS unset.\n'
    printf '## exit\n%s %s\n' "$rc1" "$rc2"
    cff_dump_file "output, first run" "$ws/sweep1.out" "$CFF_WORK"
    cff_dump_file "output, second run" "$ws/sweep2.out" "$CFF_WORK"
    printf '## gh calls\n'
    cff_norm "$CFF_WORK" <"$ws/gh.calls"
  } >"$out/sweep.txt"
  # Records the sweeps appended, in file order.
  tail -n +"$((runs_before + 1))" "$ws/logs/runs.jsonl" | jq -cS . | cff_norm "$CFF_WORK" >"$out/records.jsonl"
  {
    printf '# tid\tstage after\tflags after\tevents the sweeps added (outbox)\n'
    while IFS='|' read -r tid _; do
      local mf stage flags
      mf="$ws/repos/.ticket-auto/initiatives/_adhoc/tickets/$tid/planner/manifest.json"
      stage=$(jq -r '.stage // "-"' "$mf" 2>/dev/null || echo absent)
      flags=$(jq -c '.flags // []' "$mf" 2>/dev/null || echo absent)
      printf '%s\t%s\t%s\t%s\n' "$tid" "$stage" "$flags" \
        "$(tail -n +"$((${before[$tid]} + 1))" "$ws/logs/$tid-outbox.jsonl" 2>/dev/null |
          jq -c '{event, data}' | paste -sd' ')"
    done <<<"$TICKETS"
  } >"$out/choices.tsv"
}

cff_main "$@"
