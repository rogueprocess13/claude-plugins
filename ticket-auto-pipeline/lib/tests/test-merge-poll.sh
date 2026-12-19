#!/usr/bin/env bash
# test-merge-poll.sh — unit tests for lib/merge-poll.sh
# (Commercial Evidence MVP, Branch B — the single merge-truth implementation)
# All tests stub `gh` via PATH — no network required.
# Usage: bash test-merge-poll.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail
# The flag-off cases must not see a caller's control-facts names (slice 5).
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS MERGE_POLL_CONTROL_GIVEN_UP

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$LIB_DIR/merge-poll.sh"

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@" 2>/dev/null; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_ws=""
_orig_path=""
_setup() {
  _ws=$(mktemp -d)
  mkdir -p "$_ws/bin"
  _orig_path="$PATH"
  PATH="$_ws/bin:$PATH"
}
_teardown() {
  PATH="$_orig_path"
  rm -rf "$_ws" 2>/dev/null || true
}

_stub_gh_merged() {
  cat >"$_ws/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"abc123"}}'
EOF
  chmod +x "$_ws/bin/gh"
}

_stub_gh_failure() {
  cat >"$_ws/bin/gh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$_ws/bin/gh"
}

# ── merge_poll_one ────────────────────────────────────────────────────────────

test_merge_poll_one_success_emits_merged_with_sha() {
  _setup
  _stub_gh_merged
  local event
  event=$(merge_poll_one "CRE-1" "42" "acme/repo")
  _teardown
  echo "$event" | jq -e '.kind == "merge" and .state == "merged" and .merge_sha == "abc123" and .merged_at == "2026-09-02T00:00:00Z"' >/dev/null
}

test_merge_poll_one_gh_failure_emits_nothing() {
  _setup
  _stub_gh_failure
  local event rc=0
  event=$(merge_poll_one "CRE-2" "9" "acme/repo") || rc=$?
  _teardown
  [ "$rc" -ne 0 ] && [ -z "$event" ]
}

# ── merge_poll_candidates ────────────────────────────────────────────────────

test_candidates_selects_run_with_pr_repo() {
  _setup
  local runs="$_ws/runs.jsonl"
  cat >"$runs" <<'EOF'
{"kind":"run","tid":"CRE-3","run_id":"r1","ended_at":"2026-09-01T00:00:00Z","pr":{"pr":1,"url":"https://x","repo":"acme/repo"},"observed_at":"2026-09-01T00:00:00Z"}
EOF
  local candidates
  candidates=$(merge_poll_candidates "$runs")
  _teardown
  echo "$candidates" | jq -e 'length == 1 and .[0].tid == "CRE-3" and .[0].pr.repo == "acme/repo"' >/dev/null
}

test_candidates_excludes_tid_with_terminal_merged_state() {
  _setup
  local runs="$_ws/runs.jsonl"
  cat >"$runs" <<'EOF'
{"kind":"run","tid":"CRE-4","run_id":"r1","ended_at":"2026-09-01T00:00:00Z","pr":{"pr":1,"url":"https://x","repo":"acme/repo"},"observed_at":"2026-09-01T00:00:00Z"}
{"kind":"merge","tid":"CRE-4","pr":1,"repo":"acme/repo","state":"merged","merged_at":"2026-09-02T00:00:00Z","merge_sha":"x","observed_at":"2026-09-02T00:00:00Z"}
EOF
  local candidates
  candidates=$(merge_poll_candidates "$runs")
  _teardown
  [ "$candidates" = "[]" ]
}

test_candidates_surfaces_repo_less_pr_for_unknown_repo_reporting() {
  _setup
  local runs="$_ws/runs.jsonl"
  cat >"$runs" <<'EOF'
{"kind":"run","tid":"CRE-5","run_id":"r1","ended_at":"2026-09-01T00:00:00Z","pr":{"pr":1,"url":"https://x","repo":null},"observed_at":"2026-09-01T00:00:00Z"}
EOF
  local candidates
  candidates=$(merge_poll_candidates "$runs")
  _teardown
  echo "$candidates" | jq -e 'length == 1 and .[0].tid == "CRE-5"' >/dev/null
}

# ── merge_poll_sweep ──────────────────────────────────────────────────────────

test_sweep_recently_polled_candidate_is_skipped() {
  _setup
  _stub_gh_merged
  local runs="$_ws/runs.jsonl" recent_ts
  recent_ts=$(date -u -d "5 minutes ago" +%Y-%m-%dT%H:%M:%SZ)
  cat >"$runs" <<EOF
{"kind":"run","tid":"CRE-6","run_id":"r1","ended_at":"2026-09-01T00:00:00Z","pr":{"pr":1,"url":"https://x","repo":"acme/repo"},"observed_at":"2026-09-01T00:00:00Z"}
{"kind":"merge","tid":"CRE-6","pr":1,"repo":"acme/repo","state":"open","merged_at":null,"merge_sha":null,"observed_at":"$recent_ts"}
EOF
  merge_poll_sweep "$runs"
  local lines
  lines=$(wc -l <"$runs")
  _teardown
  [ "$lines" -eq 2 ] || {
    echo "expected no re-poll within the 10-minute floor, got $lines lines"
    return 1
  }
}

test_sweep_old_open_pr_marked_stale_not_polled() {
  _setup
  _stub_gh_merged
  local runs="$_ws/runs.jsonl" old_ts
  old_ts=$(date -u -d "20 days ago" +%Y-%m-%dT%H:%M:%SZ)
  cat >"$runs" <<EOF
{"kind":"run","tid":"CRE-7","run_id":"r1","ended_at":"$old_ts","pr":{"pr":1,"url":"https://x","repo":"acme/repo"},"observed_at":"$old_ts"}
EOF
  merge_poll_sweep "$runs"
  local last_state
  last_state=$(tail -1 "$runs" | jq -r '.state')
  _teardown
  [ "$last_state" = "stale" ]
}

test_sweep_unknown_repo_reported_once() {
  _setup
  _stub_gh_merged
  local runs="$_ws/runs.jsonl"
  cat >"$runs" <<'EOF'
{"kind":"run","tid":"CRE-8","run_id":"r1","ended_at":"2026-09-01T00:00:00Z","pr":{"pr":1,"url":"https://x","repo":null},"observed_at":"2026-09-01T00:00:00Z"}
EOF
  merge_poll_sweep "$runs"
  merge_poll_sweep "$runs"
  local count
  count=$(grep -c 'unknown-repo' "$runs")
  _teardown
  [ "$count" -eq 1 ] || {
    echo "expected exactly 1 unknown-repo event across two sweeps, got $count"
    return 1
  }
}

test_sweep_gh_failure_emits_nothing_this_pass() {
  _setup
  _stub_gh_failure
  local runs="$_ws/runs.jsonl" recent_ts
  recent_ts=$(date -u -d "1 day ago" +%Y-%m-%dT%H:%M:%SZ)
  cat >"$runs" <<EOF
{"kind":"run","tid":"CRE-9","run_id":"r1","ended_at":"$recent_ts","pr":{"pr":1,"url":"https://x","repo":"acme/repo"},"observed_at":"$recent_ts"}
EOF
  merge_poll_sweep "$runs"
  local lines
  lines=$(wc -l <"$runs")
  _teardown
  [ "$lines" -eq 1 ] || {
    echo "expected no merge event appended on gh failure, got $lines lines"
    return 1
  }
}

test_sweep_successful_poll_appends_merge_event_shape() {
  _setup
  _stub_gh_merged
  local runs="$_ws/runs.jsonl" recent_ts
  recent_ts=$(date -u -d "1 day ago" +%Y-%m-%dT%H:%M:%SZ)
  cat >"$runs" <<EOF
{"kind":"run","tid":"CRE-10","run_id":"r1","ended_at":"$recent_ts","pr":{"pr":1,"url":"https://x","repo":"acme/repo"},"observed_at":"$recent_ts"}
EOF
  merge_poll_sweep "$runs"
  local last
  last=$(tail -1 "$runs")
  _teardown
  echo "$last" | jq -e '.kind == "merge" and .tid == "CRE-10" and .state == "merged" and .merge_sha == "abc123"' >/dev/null
}

test_merge_poll_one_records_pr_base() {
  _setup
  cat >"$_ws/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"abc123"},"baseRefName":"epic/x"}'
EOF
  chmod +x "$_ws/bin/gh"
  local with_base without_base
  with_base=$(merge_poll_one "CRE-1" "42" "acme/repo")
  _stub_gh_merged
  without_base=$(merge_poll_one "CRE-1" "42" "acme/repo")
  _teardown
  echo "$with_base" | jq -e '.base == "epic/x"' >/dev/null &&
    echo "$without_base" | jq -e '.base == null' >/dev/null
}

# human-cost-evidence D6: the merge event says who merged. gh is asked for
# mergedBy; an open PR, an absent field and a non-object value give null.
test_merge_poll_one_records_merged_by() {
  _setup
  cat >"$_ws/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh-args"
cat "$_ws/gh-resp"
EOF
  chmod +x "$_ws/bin/gh"
  local by absent open odd args
  echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"abc123"},"baseRefName":"develop","mergedBy":{"login":"pat-example","name":"Pat","is_bot":false}}' >"$_ws/gh-resp"
  by=$(merge_poll_one "TKT-1" "42" "acme/repo")
  echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"abc123"}}' >"$_ws/gh-resp"
  absent=$(merge_poll_one "TKT-1" "42" "acme/repo")
  echo '{"state":"OPEN","mergedAt":null,"mergeCommit":null,"baseRefName":"develop","mergedBy":null}' >"$_ws/gh-resp"
  open=$(merge_poll_one "TKT-1" "42" "acme/repo")
  echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"abc123"},"mergedBy":"pat"}' >"$_ws/gh-resp"
  odd=$(merge_poll_one "TKT-1" "42" "acme/repo")
  args=$(head -1 "$_ws/gh-args")
  _teardown
  echo "$by" | jq -e '.merged_by == "pat-example" and .state == "merged" and .merge_sha == "abc123" and .base == "develop"' >/dev/null &&
    echo "$absent" | jq -e 'has("merged_by") and .merged_by == null and .state == "merged"' >/dev/null &&
    echo "$open" | jq -e '.merged_by == null and .state == "open"' >/dev/null &&
    echo "$odd" | jq -e '.merged_by == null and .state == "merged"' >/dev/null &&
    [[ "$args" == *"--json state,mergedAt,mergeCommit,baseRefName,mergedBy"* ]]
}

# The sweep appends that event as is: readers that select named fields
# (merge_poll_candidates, ticket_pipeline_merge_state) are unaffected.
test_sweep_merge_event_carries_merged_by() {
  _setup
  cat >"$_ws/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"abc123"},"baseRefName":"develop","mergedBy":{"login":"pat-example"}}'
EOF
  chmod +x "$_ws/bin/gh"
  local runs="$_ws/runs.jsonl" recent_ts last left
  recent_ts=$(date -u -d "1 day ago" +%Y-%m-%dT%H:%M:%SZ)
  echo "{\"kind\":\"run\",\"tid\":\"TKT-2\",\"run_id\":\"r1\",\"ended_at\":\"$recent_ts\",\"pr\":{\"pr\":1,\"url\":\"https://x\",\"repo\":\"acme/repo\"},\"observed_at\":\"$recent_ts\"}" >"$runs"
  merge_poll_sweep "$runs"
  last=$(tail -1 "$runs")
  left=$(merge_poll_candidates "$runs")
  _teardown
  echo "$last" | jq -e '.kind == "merge" and .tid == "TKT-2" and .state == "merged" and .merged_by == "pat-example"' >/dev/null &&
    [ "$left" = "[]" ]
}

# GitHub #412 end to end: a run completed and left its PR for a human. The
# periodic sweep (what fleetd's _merge_poll_sweep runs) keeps re-polling the
# open PR; once the human merges, the sweep's merge event alone flips
# ticket_pipeline_terminal_done for a dependent — no new pipeline run.
test_sweep_records_human_merge_releasing_dependents() {
  _setup
  source "$LIB_DIR/manifest-read.sh"
  local runs="$_ws/runs.jsonl" recent_ts
  recent_ts=$(date -u -d "1 hour ago" +%Y-%m-%dT%H:%M:%SZ)
  {
    echo '2026-01-01T00:00:00Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/x;uat-policy=per-ticket;merge-policy='
    echo '2026-01-01T00:00:01Z|META|pr-created|info|{"pr":7,"url":"https://github.com/acme/repo/pull/7","repo":"acme/repo"}'
    echo '2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|skipped: pipeline autonomy=manual requires human merge'
    echo '2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6'
  } >"$_ws/CRE-20-pipeline.log"
  echo "{\"kind\":\"run\",\"tid\":\"CRE-20\",\"run_id\":\"r1\",\"ended_at\":\"$recent_ts\",\"pr\":{\"pr\":7,\"url\":\"https://x\",\"repo\":\"acme/repo\"},\"observed_at\":\"$recent_ts\"}" >"$runs"

  cat >"$_ws/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo '{"state":"OPEN","mergedAt":null,"mergeCommit":null,"baseRefName":"develop"}'
EOF
  chmod +x "$_ws/bin/gh"
  MERGE_POLL_MIN_INTERVAL_SECS=0 merge_poll_sweep "$runs"
  local rc_open=0
  ticket_pipeline_terminal_done CRE-20 "$_ws" || rc_open=$?

  cat >"$_ws/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo '{"state":"MERGED","mergedAt":"2026-09-02T00:00:00Z","mergeCommit":{"oid":"abc123"},"baseRefName":"develop"}'
EOF
  MERGE_POLL_MIN_INTERVAL_SECS=0 merge_poll_sweep "$runs"
  local rc_merged=0
  ticket_pipeline_terminal_done CRE-20 "$_ws" || rc_merged=$?
  local n_merge
  n_merge=$(grep -c '"kind":"merge"' "$runs" || true)
  _teardown
  [ "$rc_open" -ne 0 ] && [ "$rc_merged" -eq 0 ] && [ "$n_merge" = "2" ]
}

# ── merge_poll_close_merged (GitHub #765) ────────────────────────────────────
# These run the real flow-run.sh → flow.sh against a temp REPOS_ROOT, so the
# manifest stage and the outbox are the real ones. The board driver is a stub.

_FLOW_SH="$LIB_DIR/../skills/ticket-flow/flow.sh"

# _close_setup: after _setup. Exports the env flow.sh needs.
_close_setup() {
  mkdir -p "$_ws/repos" "$_ws/drivers" "$_ws/logs"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$_ws/drivers/linear.sh"
  chmod +x "$_ws/drivers/linear.sh"
  export REPOS_ROOT="$_ws/repos" CLAUDE_SKILLS_LIB="$LIB_DIR"
  export TICKET_FLOW_LOCK_DIR="$_ws/locks" OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE="$_ws/drivers"
  # flow-run.sh would otherwise pick an installed ~/.claude/skills flow.sh.
  export FLEET_PIPELINE_LOG_DIR="$_ws/logs" FLOW_RUN_FLOW_SH="$_FLOW_SH"
  unset FLEET_GENERATION FLEET_STATE_DIR FLEET_WORKER_PID LOG_FILE TAP_LOG HB_LOG_FILE
}
_close_teardown() {
  unset REPOS_ROOT CLAUDE_SKILLS_LIB TICKET_FLOW_LOCK_DIR OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE FLEET_PIPELINE_LOG_DIR FLOW_RUN_FLOW_SH
  _teardown
}
_flow() { bash "$_FLOW_SH" "$@" >/dev/null 2>&1; }
_stage() { get_ticket_manifest_field "$1" stage 2>/dev/null; }
_rev() { get_ticket_manifest_field "$1" rev 2>/dev/null; }
_n_event() { grep -c "\"event\":\"$2\"" "$_ws/logs/$1-outbox.jsonl" 2>/dev/null || true; }

# _close_ticket TID REVIEW_TRIGGER...: a finished run that left PR 7 open.
_close_ticket() {
  local tid="$1" recent_ts trig
  shift
  recent_ts=$(date -u -d "1 hour ago" +%Y-%m-%dT%H:%M:%SZ)
  _flow "$tid" implement-complete
  for trig in "$@"; do _flow "$tid" "$trig"; done
  {
    echo '2026-01-01T00:00:00Z|META|branch-context|info|base=epic/x;integration=epic/x;source=epic-directive;ticket=feat/x;uat-policy=epic;merge-policy=manual'
    echo '2026-01-01T00:00:01Z|META|pr-created|info|{"pr":7,"url":"https://github.com/acme/repo/pull/7","repo":"acme/repo"}'
    echo '2026-01-01T00:00:05Z|PR-REVIEW|merge-decision|done|skipped: epic Branch Directive Merge Policy: manual requires human merge'
    echo '2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6'
  } >"$_ws/logs/$tid-pipeline.log"
  echo "{\"kind\":\"run\",\"tid\":\"$tid\",\"run_id\":\"r-$tid\",\"ended_at\":\"$recent_ts\",\"pr\":{\"pr\":7,\"url\":\"https://x\",\"repo\":\"acme/repo\"},\"observed_at\":\"$recent_ts\"}" >>"$_ws/logs/runs.jsonl"
}
# _gh_state STATE [BASE]
_gh_state() {
  local merged_at=null commit=null
  [ "$1" = MERGED ] && merged_at='"2026-09-02T00:00:00Z"' && commit='{"oid":"abc123"}'
  cat >"$_ws/bin/gh" <<EOF
#!/usr/bin/env bash
echo '{"state":"$1","mergedAt":$merged_at,"mergeCommit":$commit,"baseRefName":"${2:-epic/x}"}'
EOF
  chmod +x "$_ws/bin/gh"
}
_sweep() { MERGE_POLL_MIN_INTERVAL_SECS=0 merge_poll_sweep "$_ws/logs/runs.jsonl" "$@"; }

# Review pass with a human merge pending leaves the ticket in Review; the
# observed merge closes it, once, however often the sweep repeats.
test_close_merge_observed_moves_review_to_done_once() {
  _setup
  _close_setup
  _close_ticket EPC-1 pr-review-pass-merge-pending
  local ok=1 log_before
  [ "$(_stage EPC-1)" = "Review" ] || ok=0
  get_ticket_manifest_field EPC-1 flags | jq -e 'index("reviewed") != null' >/dev/null || ok=0
  log_before=$(cat "$_ws/logs/EPC-1-pipeline.log")

  _gh_state OPEN
  _sweep
  [ "$(_stage EPC-1)" = "Review" ] && [ "$(_n_event EPC-1 merge-observed)" = 0 ] || ok=0

  _gh_state MERGED
  _sweep
  [ "$(_stage EPC-1)" = "Done" ] && [ "$(_n_event EPC-1 merge-observed)" = 1 ] || ok=0
  local rev_done
  rev_done=$(_rev EPC-1)

  _sweep
  _sweep EPC-1
  merge_poll_close_merged "$_ws/logs/runs.jsonl"
  [ "$(_stage EPC-1)" = "Done" ] && [ "$(_n_event EPC-1 merge-observed)" = 1 ] &&
    [ "$(_rev EPC-1)" = "$rev_done" ] || ok=0
  # The run has ended: nothing is appended to the pipeline log.
  [ "$(cat "$_ws/logs/EPC-1-pipeline.log")" = "$log_before" ] || ok=0
  ticket_pipeline_terminal_done EPC-1 "$_ws/logs" || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# A ticket that review already closed (auto-merge, or merged before the
# transition) is in Done: observing its merge fires nothing.
test_close_already_done_fires_nothing() {
  _setup
  _close_setup
  _close_ticket EPC-2 pr-review-pass-done
  local ok=1 rev_before
  [ "$(_stage EPC-2)" = "Done" ] || ok=0
  rev_before=$(_rev EPC-2)
  _gh_state MERGED
  _sweep
  _sweep
  grep -q '"state":"merged"' "$_ws/logs/runs.jsonl" || ok=0
  [ "$(_stage EPC-2)" = "Done" ] && [ "$(_n_event EPC-2 merge-observed)" = 0 ] &&
    [ "$(_rev EPC-2)" = "$rev_before" ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# Review without `reviewed` (the review failed, or never ran) is not closed by
# a merge; neither is a per-ticket ticket parked in UAT for its human merge.
test_close_needs_review_stage_and_reviewed_flag() {
  _setup
  _close_setup
  _close_ticket EPC-3 pr-review-fail
  _close_ticket EPC-4 pr-review-pass-uat
  _gh_state MERGED
  _sweep
  _sweep
  local ok=1
  [ "$(_stage EPC-3)" = "Review" ] && [ "$(_n_event EPC-3 merge-observed)" = 0 ] || ok=0
  [ "$(_stage EPC-4)" = "UAT" ] && [ "$(_n_event EPC-4 merge-observed)" = 0 ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# The board must not show Done for a merge dispatch does not accept.
test_close_skips_merge_into_another_base() {
  _setup
  _close_setup
  _close_ticket EPC-5 pr-review-pass-merge-pending
  _gh_state MERGED develop
  _sweep
  local ok=1
  [ "$(ticket_pipeline_merge_state EPC-5 "$_ws/logs")" = "merged-other-base" ] || ok=0
  [ "$(_stage EPC-5)" = "Review" ] && [ "$(_n_event EPC-5 merge-observed)" = 0 ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# A flow.sh failure on the pass that observes the merge (lock busy) is
# retried by the next sweep, although the PR is no longer a poll candidate.
test_close_retries_after_flow_failure() {
  _setup
  _close_setup
  _close_ticket EPC-6 pr-review-pass-merge-pending
  printf '#!/usr/bin/env bash\nexit 42\n' >"$_ws/flow-run-busy.sh"
  _gh_state MERGED
  MERGE_POLL_FLOW_RUN="$_ws/flow-run-busy.sh" _sweep
  local ok=1
  [ "$(_stage EPC-6)" = "Review" ] || ok=0
  [ "$(merge_poll_candidates "$_ws/logs/runs.jsonl")" = "[]" ] || ok=0
  _sweep
  [ "$(_stage EPC-6)" = "Done" ] && [ "$(_n_event EPC-6 merge-observed)" = 1 ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# No REPOS_ROOT (no manifest root): the sweep still records the merge and
# fires nothing.
test_close_without_repos_root_is_a_noop() {
  _setup
  _close_setup
  _close_ticket EPC-7 pr-review-pass-merge-pending
  _gh_state MERGED
  local root="$REPOS_ROOT" ok=1
  unset REPOS_ROOT
  _sweep
  export REPOS_ROOT="$root"
  grep -q '"state":"merged"' "$_ws/logs/runs.jsonl" || ok=0
  [ "$(_stage EPC-7)" = "Review" ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# ═══════════════════════════════════════════════════════════════════════════════
# Dispatcher
# ═══════════════════════════════════════════════════════════════════════════════

FILTER="${1:-}"

# ── control facts (control-recorded-facts slice 5, D12) ──────────────────────
# FLEET_CONTROL_FACTS on: fleetd's sweep passes MERGE_POLL_CONTROL_FILE and
# MERGE_POLL_CONTROL_PRS. A ticket closes only from the control file, for a
# pair fleetd verified.

# _ctl <prs> — run the next commands as fleetd's flag-on sweep would.
_ctl_on() {
  export FLEET_CONTROL_FACTS_DIR="$_ws/facts" MERGE_POLL_CONTROL_FILE="$_ws/state/merge-observations.jsonl"
  export MERGE_POLL_CONTROL_PRS="${1:-}"
  mkdir -p "$_ws/facts" "$_ws/state"
}
_ctl_off() { unset FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS MERGE_POLL_CONTROL_GIVEN_UP; }
_gh_logged() {
  _gh_state "$@"
  mv "$_ws/bin/gh" "$_ws/bin/gh.real"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/gh.calls"\nexec "%s/bin/gh.real" "$@"\n' "$_ws" "$_ws" >"$_ws/bin/gh"
  chmod +x "$_ws/bin/gh"
}

# The forged record: a worker appends a merged kind:"merge" record to
# runs.jsonl. Flag off it closes the ticket (today's rule); flag on it does
# not, because the control file holds no merged observation.
test_control_forged_merge_record_closes_nothing() {
  _setup
  _close_setup
  local ok=1 now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _close_ticket EPC-7 pr-review-pass-merge-pending
  echo "{\"kind\":\"merge\",\"tid\":\"EPC-7\",\"pr\":7,\"repo\":\"acme/repo\",\"state\":\"merged\",\"base\":\"epic/x\",\"observed_at\":\"$now\"}" >>"$_ws/logs/runs.jsonl"
  _gh_logged OPEN
  _ctl_on "EPC-7:acme/repo:7"
  _sweep
  [ "$(_stage EPC-7)" = "Review" ] && [ "$(_n_event EPC-7 merge-observed)" = 0 ] || ok=0
  _ctl_off
  _sweep
  [ "$(_stage EPC-7)" = "Done" ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# A verified pair (F17, F17d): the observation goes to runs.jsonl and to the
# control file, and the ticket closes.
test_control_verified_pair_observed_and_closed() {
  _setup
  _close_setup
  local ok=1
  _close_ticket EPC-8 pr-review-pass-merge-pending
  _gh_logged MERGED
  _ctl_on "EPC-8:acme/repo:7:2026-09-01T00:00:00Z"
  _sweep
  [ "$(_stage EPC-8)" = "Done" ] && [ "$(_n_event EPC-8 merge-observed)" = 1 ] || ok=0
  grep -q '^pr view 7 --repo acme/repo ' "$_ws/gh.calls" || ok=0
  jq -e 'select(.tid == "EPC-8" and .state == "merged" and .merged_at == "2026-09-02T00:00:00Z" and .epoch_since == "2026-09-01T00:00:00Z")' "$_ws/state/merge-observations.jsonl" >/dev/null || ok=0
  jq -e 'select(.kind == "merge" and .tid == "EPC-8" and .state == "merged")' "$_ws/logs/runs.jsonl" >/dev/null || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# A candidate fleetd has not verified (F17c): no gh call, nothing recorded,
# no close; once it is in the set the next sweep observes and closes it.
test_control_pair_outside_set_skipped() {
  _setup
  _close_setup
  local ok=1
  _close_ticket EPC-9 pr-review-pass-merge-pending
  _gh_logged MERGED
  _ctl_on "EPC-9:acme/repo:8"
  _sweep 2>/dev/null
  [ ! -s "$_ws/gh.calls" ] && [ "$(_stage EPC-9)" = "Review" ] || ok=0
  [ ! -s "$_ws/state/merge-observations.jsonl" ] || ok=0
  ! grep -q '"kind":"merge"' "$_ws/logs/runs.jsonl" || ok=0
  export MERGE_POLL_CONTROL_PRS="EPC-9:acme/repo:7:2026-09-01T00:00:00Z"
  _sweep
  [ "$(_stage EPC-9)" = "Done" ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# A worker's one-shot sweep (finalize) with the flag on: nothing is observed
# or closed; fleetd's sweep does both.
test_control_worker_sweep_does_nothing() {
  _setup
  _close_setup
  local ok=1
  _close_ticket EPC-10 pr-review-pass-merge-pending
  _gh_logged MERGED
  export FLEET_CONTROL_FACTS_DIR="$_ws/facts"
  _sweep 2>/dev/null
  [ ! -s "$_ws/gh.calls" ] && [ "$(_stage EPC-10)" = "Review" ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# The epoch rule (review S2): a merge made before the ticket's current epoch
# began, or with no epoch known, closes nothing; one made in it closes.
test_control_merge_before_epoch_closes_nothing() {
  _setup
  _close_setup
  local ok=1
  _close_ticket EPC-11 pr-review-pass-merge-pending
  _gh_logged MERGED
  _ctl_on "EPC-11:acme/repo:7:2026-09-03T00:00:00Z"
  _sweep
  [ "$(_stage EPC-11)" = "Review" ] && [ "$(_n_event EPC-11 merge-observed)" = 0 ] || ok=0
  jq -e 'select(.tid == "EPC-11" and .state == "merged")' "$_ws/state/merge-observations.jsonl" >/dev/null || ok=0
  export MERGE_POLL_CONTROL_PRS="EPC-11:acme/repo:7:"
  merge_poll_close_merged "$_ws/logs/runs.jsonl"
  export MERGE_POLL_CONTROL_PRS="EPC-11:acme/repo:7"
  merge_poll_close_merged "$_ws/logs/runs.jsonl"
  export MERGE_POLL_CONTROL_PRS="EPC-11:acme/repo:7:junk"
  merge_poll_close_merged "$_ws/logs/runs.jsonl"
  [ "$(_stage EPC-11)" = "Review" ] || ok=0
  export MERGE_POLL_CONTROL_PRS="EPC-11:acme/repo:7:2026-09-02T00:00:00Z"
  merge_poll_close_merged "$_ws/logs/runs.jsonl"
  [ "$(_stage EPC-11)" = "Done" ] && [ "$(_n_event EPC-11 merge-observed)" = 1 ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Review S5: a control file that cannot be written. Nothing is recorded
# (runs.jsonl neither), one stderr line, the ticket stays in Review; the next
# sweep with a writable control file observes and closes it.
test_control_append_failure_is_retried() {
  _setup
  _close_setup
  local ok=1 err
  _close_ticket EPC-12 pr-review-pass-merge-pending
  _gh_logged MERGED
  _ctl_on "EPC-12:acme/repo:7:2026-09-01T00:00:00Z"
  : >"$_ws/blocker"
  export MERGE_POLL_CONTROL_FILE="$_ws/blocker/merge-observations.jsonl"
  err=$(_sweep 2>&1 >/dev/null)
  [ "$(_stage EPC-12)" = "Review" ] || ok=0
  ! grep -q '"kind":"merge"' "$_ws/logs/runs.jsonl" || ok=0
  [[ "$err" == *"control observation not written"* ]] || ok=0
  export MERGE_POLL_CONTROL_FILE="$_ws/state/merge-observations.jsonl"
  _sweep
  [ "$(_stage EPC-12)" = "Done" ] && [ "$(_n_event EPC-12 merge-observed)" = 1 ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Review S5: a merged record that reached runs.jsonl alone (the old write
# order, or a crash between the two appends) does not end an in-set
# candidate under the control rules; flag off it does, as before.
test_control_runs_only_merge_record_stays_candidate() {
  _setup
  _close_setup
  local ok=1 now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _close_ticket EPC-13 pr-review-pass-merge-pending
  echo "{\"kind\":\"merge\",\"tid\":\"EPC-13\",\"pr\":7,\"repo\":\"acme/repo\",\"state\":\"merged\",\"merged_at\":\"2026-09-02T00:00:00Z\",\"base\":\"epic/x\",\"observed_at\":\"2000-01-01T00:00:00Z\"}" >>"$_ws/logs/runs.jsonl"
  [ "$(merge_poll_candidates "$_ws/logs/runs.jsonl")" = "[]" ] || ok=0
  _ctl_on "EPC-13:acme/repo:7:2026-09-01T00:00:00Z"
  merge_poll_candidates "$_ws/logs/runs.jsonl" | jq -e 'length == 1 and .[0].tid == "EPC-13"' >/dev/null || ok=0
  # Out of the set (round 2, N-a): still a candidate, as in fleetd's
  # _merge_poll_control_pairs; the sweep skips it without a gh call.
  MERGE_POLL_CONTROL_PRS="EPC-13:acme/repo:8" merge_poll_candidates "$_ws/logs/runs.jsonl" | jq -e 'length == 1 and .[0].tid == "EPC-13"' >/dev/null || ok=0
  _gh_logged MERGED
  MERGE_POLL_CONTROL_PRS="EPC-13:acme/repo:8" _sweep 2>/dev/null
  [ ! -s "$_ws/gh.calls" ] && [ "$(_stage EPC-13)" = "Review" ] || ok=0
  _sweep
  [ "$(_stage EPC-13)" = "Done" ] || ok=0
  [ "$(merge_poll_candidates "$_ws/logs/runs.jsonl")" = "[]" ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Review S3: a candidate outside the set whose run ended more than
# MERGE_POLL_MAX_AGE_DAYS ago is written stale (control file first, then
# runs.jsonl) without a gh call, and is no longer a candidate. Stale closes
# nothing.
test_control_out_of_set_past_age_written_stale() {
  _setup
  _close_setup
  local ok=1 old
  old=$(date -u -d "20 days ago" +%Y-%m-%dT%H:%M:%SZ)
  _close_ticket EPC-14 pr-review-pass-merge-pending
  echo "{\"kind\":\"run\",\"tid\":\"EPC-14\",\"run_id\":\"r2\",\"ended_at\":\"$old\",\"pr\":{\"pr\":7,\"url\":\"https://x\",\"repo\":\"acme/repo\"},\"observed_at\":\"$old\"}" >>"$_ws/logs/runs.jsonl"
  _gh_logged MERGED
  _ctl_on ""
  _sweep 2>/dev/null
  [ ! -s "$_ws/gh.calls" ] || ok=0
  jq -e 'select(.tid == "EPC-14" and .state == "stale" and .epoch_since == null)' "$_ws/state/merge-observations.jsonl" >/dev/null || ok=0
  jq -e 'select(.kind == "merge" and .tid == "EPC-14" and .state == "stale")' "$_ws/logs/runs.jsonl" >/dev/null || ok=0
  [ "$(merge_poll_candidates "$_ws/logs/runs.jsonl")" = "[]" ] || ok=0
  [ "$(_stage EPC-14)" = "Review" ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Round 2: a per-ticket ticket (no epic) that Step 6a left in Review with
# `reviewed` (pr-review-pass-merge-pending, its merge left to a person) is
# closed by a verified merge in its current epoch, exactly as an epic child.
test_control_per_ticket_merge_pending_closed() {
  _setup
  _close_setup
  local ok=1 recent_ts
  recent_ts=$(date -u -d "1 hour ago" +%Y-%m-%dT%H:%M:%SZ)
  _flow PTK-1 implement-complete
  _flow PTK-1 pr-review-pass-merge-pending
  {
    echo '2026-01-01T00:00:00Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/y;uat-policy=per-ticket;merge-policy='
    echo '2026-01-01T00:00:01Z|META|pr-created|info|{"pr":7,"url":"https://github.com/acme/repo/pull/7","repo":"acme/repo"}'
    echo '2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6'
  } >"$_ws/logs/PTK-1-pipeline.log"
  echo "{\"kind\":\"run\",\"tid\":\"PTK-1\",\"run_id\":\"r-PTK-1\",\"ended_at\":\"$recent_ts\",\"pr\":{\"pr\":7,\"url\":\"https://x\",\"repo\":\"acme/repo\"},\"observed_at\":\"$recent_ts\"}" >>"$_ws/logs/runs.jsonl"
  [ "$(_stage PTK-1)" = "Review" ] || ok=0
  _gh_logged MERGED develop
  _ctl_on "PTK-1:acme/repo:7:2026-09-01T00:00:00Z"
  _sweep
  [ "$(_stage PTK-1)" = "Done" ] && [ "$(_n_event PTK-1 merge-observed)" = 1 ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Rounds 3 and 4 (R3-1, R4-3): fleetd gave up on the deferred merge of a
# pull request it never verified (not in the set). A person merges it as the
# notice asks; with the ticket's pair in MERGE_POLL_CONTROL_GIVEN_UP the
# sweep observes that pair (control file first) and closes the ticket.
# Without the mark it stays in Review, as before. Once the control file
# holds the merged observation the pair is not read again.
test_control_given_up_ticket_closed_after_a_persons_merge() {
  _setup
  _close_setup
  local ok=1
  _close_ticket GUP-1 pr-review-pass-merge-pending
  _gh_logged MERGED
  _ctl_on ""
  _sweep 2>/dev/null
  [ ! -s "$_ws/gh.calls" ] && [ "$(_stage GUP-1)" = "Review" ] || ok=0
  export MERGE_POLL_CONTROL_GIVEN_UP="OTHER-1:acme/other:3:2026-09-01T00:00:00Z,GUP-1:acme/repo:7:2026-09-01T00:00:00Z"
  _sweep 2>/dev/null
  [ "$(_stage GUP-1)" = "Done" ] && [ "$(_n_event GUP-1 merge-observed)" = 1 ] || ok=0
  [ "$(grep -c '^pr view 7 --repo acme/repo ' "$_ws/gh.calls")" = 1 ] || ok=0
  jq -e 'select(.tid == "GUP-1" and .state == "merged" and .epoch_since == "2026-09-01T00:00:00Z")' "$_ws/state/merge-observations.jsonl" >/dev/null || ok=0
  _sweep 2>/dev/null
  [ "$(_n_event GUP-1 merge-observed)" = 1 ] || ok=0
  [ "$(grep -c '^pr view 7 --repo acme/repo ' "$_ws/gh.calls")" = 1 ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Round 4 (R4-3): the pair is the one fleetd froze at the give-up, whatever
# runs.jsonl names. runs.jsonl's latest run names PR 7 (a worker can write
# it); the mark names PR 9. Only PR 9 is read, and a merged observation of
# PR 7 closes nothing. A given-up ticket with no run record at all is
# observed too. (The close still needs the log's pull request to be the
# merged one, `ticket_pipeline_merge_state`.)
test_control_given_up_observes_only_the_frozen_pair() {
  _setup
  _close_setup
  local ok=1
  _close_ticket GUP-5 pr-review-pass-merge-pending
  # The log (what fleetd froze the pair from) names PR 9.
  sed -i 's|"pr":7,"url":"https://github.com/acme/repo/pull/7"|"pr":9,"url":"https://github.com/acme/repo/pull/9"|' "$_ws/logs/GUP-5-pipeline.log"
  _gh_logged MERGED
  _ctl_on ""
  # A control copy of a merged PR 7 (not the frozen pair): closes nothing.
  echo '{"kind":"merge","tid":"GUP-5","pr":7,"repo":"acme/repo","state":"merged","merged_at":"2026-09-02T00:00:00Z","observed_at":"'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'","epoch_since":"2026-09-01T00:00:00Z"}' >>"$_ws/state/merge-observations.jsonl"
  export MERGE_POLL_CONTROL_GIVEN_UP="GUP-5:acme/repo:9:2026-09-01T00:00:00Z"
  merge_poll_close_merged "$_ws/logs/runs.jsonl"
  [ "$(_stage GUP-5)" = "Review" ] || ok=0
  _sweep 2>/dev/null
  grep -q '^pr view 9 --repo acme/repo ' "$_ws/gh.calls" || ok=0
  ! grep -q '^pr view 7 ' "$_ws/gh.calls" || ok=0
  [ "$(_stage GUP-5)" = "Done" ] || ok=0
  # No run record for GUP-6: the frozen pair is observed all the same.
  _flow GUP-6 implement-complete
  _flow GUP-6 pr-review-pass-merge-pending
  cp "$_ws/logs/GUP-5-pipeline.log" "$_ws/logs/GUP-6-pipeline.log"
  export MERGE_POLL_CONTROL_GIVEN_UP="GUP-6:acme/repo:9:2026-09-01T00:00:00Z"
  _sweep 2>/dev/null
  [ "$(grep -c '^pr view 9 --repo acme/repo ' "$_ws/gh.calls")" = 2 ] || ok=0
  [ "$(_stage GUP-6)" = "Done" ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# A give-up mark still needs a merge of the current epoch, a control-file
# observation (a forged runs.jsonl record closes nothing), a well-formed
# <since> and a pair (the round-3 two-part form, or a pair with no
# repository, observes and closes nothing; no unknown-repo loop).
test_control_given_up_needs_epoch_and_control_copy() {
  _setup
  _close_setup
  local ok=1 now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _close_ticket GUP-2 pr-review-pass-merge-pending
  _gh_logged MERGED
  _ctl_on ""
  for bad in "GUP-2:acme/repo:7:" "GUP-2:acme/repo:7:junk" "GUP-2:acme/repo:07:2026-09-01T00:00:00Z" \
    "GUP-2:2026-09-01T00:00:00Z" "GUP-2::7:2026-09-01T00:00:00Z" "GUP-2"; do
    export MERGE_POLL_CONTROL_GIVEN_UP="$bad"
    _sweep 2>/dev/null
  done
  [ ! -s "$_ws/gh.calls" ] && [ "$(_stage GUP-2)" = "Review" ] || ok=0
  # merged 2026-09-02, epoch from 2026-09-03: an earlier epoch's merge.
  export MERGE_POLL_CONTROL_GIVEN_UP="GUP-2:acme/repo:7:2026-09-03T00:00:00Z"
  _sweep 2>/dev/null
  [ "$(_stage GUP-2)" = "Review" ] || ok=0
  _ctl_off
  _close_teardown
  _setup
  _close_setup
  _close_ticket GUP-3 pr-review-pass-merge-pending
  echo "{\"kind\":\"merge\",\"tid\":\"GUP-3\",\"pr\":7,\"repo\":\"acme/repo\",\"state\":\"merged\",\"base\":\"epic/x\",\"merged_at\":\"2026-09-02T00:00:00Z\",\"observed_at\":\"$now\"}" >>"$_ws/logs/runs.jsonl"
  _gh_logged OPEN
  _ctl_on ""
  export MERGE_POLL_CONTROL_GIVEN_UP="GUP-3:acme/repo:7:2026-09-01T00:00:00Z"
  _sweep 2>/dev/null
  [ "$(_stage GUP-3)" = "Review" ] || ok=0
  _ctl_off
  _close_teardown
  _setup
  _close_setup
  local recent_ts
  recent_ts=$(date -u -d "1 hour ago" +%Y-%m-%dT%H:%M:%SZ)
  echo "{\"kind\":\"run\",\"tid\":\"GUP-4\",\"run_id\":\"r\",\"ended_at\":\"$recent_ts\",\"pr\":{\"pr\":7,\"url\":\"https://x\",\"repo\":null},\"observed_at\":\"$recent_ts\"}" >>"$_ws/logs/runs.jsonl"
  _gh_logged MERGED
  _ctl_on ""
  export MERGE_POLL_CONTROL_GIVEN_UP="GUP-4:2026-09-01T00:00:00Z"
  _sweep 2>/dev/null
  _sweep 2>/dev/null
  [ ! -s "$_ws/gh.calls" ] || ok=0
  ! grep -q '"unknown-repo"' "$_ws/logs/runs.jsonl" || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Round 5 (nit): a `closed` observation ends the reads of a given-up pair
# only when it was made in the pair's current epoch (at or after <since>);
# one from before says nothing of a reopen since, so the pair is read again
# and a merge closes the ticket.
test_control_given_up_closed_only_after_since_is_terminal() {
  _setup
  _close_setup
  local ok=1 now
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  _close_ticket GUP-7 pr-review-pass-merge-pending
  _close_ticket GUP-8 pr-review-pass-merge-pending
  _gh_logged MERGED
  _ctl_on ""
  {
    echo '{"kind":"merge","tid":"GUP-7","pr":7,"repo":"acme/repo","state":"closed","observed_at":"2026-08-01T00:00:00Z"}'
    echo '{"kind":"merge","tid":"GUP-8","pr":7,"repo":"acme/repo","state":"closed","observed_at":"'"$now"'"}'
  } >>"$_ws/state/merge-observations.jsonl"
  export MERGE_POLL_CONTROL_GIVEN_UP="GUP-7:acme/repo:7:2026-09-01T00:00:00Z,GUP-8:acme/repo:7:2026-09-01T00:00:00Z"
  _sweep 2>/dev/null
  [ "$(grep -c '^pr view 7 --repo acme/repo ' "$_ws/gh.calls")" = 1 ] || ok=0
  [ "$(_stage GUP-7)" = "Done" ] || ok=0
  [ "$(_stage GUP-8)" = "Review" ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Round 5 (nit): at most MERGE_POLL_GIVEN_UP_PER_SWEEP given-up pairs are
# read per sweep (default 2), so many of them cannot use up the helper
# timeout before the close pass; the others are read at the next sweeps.
test_control_given_up_reads_are_capped_per_sweep() {
  _setup
  _close_setup
  local ok=1
  : >"$_ws/logs/runs.jsonl"
  _gh_logged OPEN
  _ctl_on ""
  export MERGE_POLL_CONTROL_GIVEN_UP="CAP-1:acme/repo:1:2026-09-01T00:00:00Z,CAP-2:acme/repo:2:2026-09-01T00:00:00Z,CAP-3:acme/repo:3:2026-09-01T00:00:00Z"
  merge_poll_sweep "$_ws/logs/runs.jsonl" 2>/dev/null
  [ "$(grep -c '^pr view ' "$_ws/gh.calls")" = 2 ] || ok=0
  merge_poll_sweep "$_ws/logs/runs.jsonl" 2>/dev/null
  [ "$(grep -c '^pr view ' "$_ws/gh.calls")" = 3 ] || ok=0
  [ "$(grep '^pr view ' "$_ws/gh.calls" | cut -d' ' -f3 | sort -u | tr -d '\n')" = 123 ] || ok=0
  merge_poll_sweep "$_ws/logs/runs.jsonl" 2>/dev/null
  [ "$(grep -c '^pr view ' "$_ws/gh.calls")" = 3 ] || ok=0
  : >"$_ws/gh.calls"
  MERGE_POLL_GIVEN_UP_PER_SWEEP=1 MERGE_POLL_MIN_INTERVAL_SECS=0 merge_poll_sweep "$_ws/logs/runs.jsonl" 2>/dev/null
  [ "$(grep -c '^pr view ' "$_ws/gh.calls")" = 1 ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# Round 6 (R6-1, R6-5): the person's step after a give-up. An `open` and a
# `closed` observation of the log's pull request are on record (the
# finalize one-shot and fleetd's sweep write them); they outrank a
# META|manual-merge line, so that line releases nothing. `--observe`
# records GitHub's `merged` observation, which wins over both: the ticket
# goes to Done and its dependents are released. The control settings in
# the caller's environment are not used and the control file is not written.
test_observe_releases_dependents_over_open_and_closed() {
  _setup
  _close_setup
  local ok=1 out rc=0
  _close_ticket OBS-1 pr-review-pass-merge-pending
  {
    echo '{"kind":"merge","tid":"OBS-1","pr":7,"repo":"acme/repo","state":"open","merged_at":null,"observed_at":"2026-09-01T00:00:00Z"}'
    echo '{"kind":"merge","tid":"OBS-1","pr":7,"repo":"acme/repo","state":"closed","merged_at":null,"observed_at":"2026-09-01T01:00:00Z"}'
  } >>"$_ws/logs/runs.jsonl"
  echo '2026-09-02T00:00:00Z|META|manual-merge|info|merged by a person' >>"$_ws/logs/OBS-1-pipeline.log"
  [ "$(ticket_pipeline_merge_state OBS-1 "$_ws/logs" 2>/dev/null)" = closed ] || ok=0
  _gh_state MERGED
  human_terminal_require() { return 0; }
  _ctl_on "OTHER-1:acme/repo:1:2026-09-01T00:00:00Z"
  out=$(merge_poll_observe_pair OBS-1 acme/repo 7 "$_ws/logs/runs.jsonl" 2>/dev/null) || rc=$?
  _ctl_off
  unset -f human_terminal_require
  [ "$rc" = 0 ] || ok=0
  grep -qx 'OBSERVED=merged' <<<"$out" && grep -qx 'MERGE_STATE=merged' <<<"$out" && grep -qx 'STAGE=Done' <<<"$out" || ok=0
  grep -qx 'MERGED_AT=2026-09-02T00:00:00Z' <<<"$out" || ok=0
  [ "$(_stage OBS-1)" = Done ] && [ "$(_n_event OBS-1 merge-observed)" = 1 ] || ok=0
  ticket_pipeline_terminal_done OBS-1 "$_ws/logs" || ok=0
  [ ! -e "$_ws/state/merge-observations.jsonl" ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# GitHub #1075: a second repository's PR (o/web#22, the older record) is read
# too. The ticket closes and releases its dependents only once both are merged.
_gh_by_pr() { # <state of 7> <state of 22>
  cat >"$_ws/bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$_ws/gh.calls"
s=$1
[ "\$3" = 22 ] && s=$2
[ "\$s" = MERGED ] && m='"2026-09-02T00:00:00Z"' || m=null
echo "{\"state\":\"\$s\",\"mergedAt\":\$m,\"mergeCommit\":null,\"baseRefName\":\"epic/x\"}"
EOF
  chmod +x "$_ws/bin/gh"
}
_second_pr() { sed -i '1a 2026-01-01T00:00:01Z|META|pr-created|info|{"pr":22,"url":"https://github.com/o/web/pull/22","repo":"o/web"}' "$_ws/logs/$1-pipeline.log"; }
test_multi_repo_closes_only_when_every_pr_is_merged() {
  _setup
  _close_setup
  local ok=1
  _close_ticket MUL-1 pr-review-pass-merge-pending
  _second_pr MUL-1
  _gh_by_pr MERGED OPEN
  _sweep
  _sweep
  [ "$(_stage MUL-1)" = Review ] || ok=0
  [ "$(ticket_pipeline_merge_state MUL-1 "$_ws/logs")" = open ] || ok=0
  grep -q '^pr view 22 --repo o/web ' "$_ws/gh.calls" || ok=0
  # Within the interval it is not read again.
  : >"$_ws/gh.calls"
  merge_poll_sweep "$_ws/logs/runs.jsonl"
  [ ! -s "$_ws/gh.calls" ] || ok=0
  _gh_by_pr MERGED MERGED
  _sweep
  [ "$(_stage MUL-1)" = Done ] && ticket_pipeline_terminal_done MUL-1 "$_ws/logs" || ok=0
  # Both on record: nothing is read any more.
  : >"$_ws/gh.calls"
  _sweep
  [ ! -s "$_ws/gh.calls" ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# The other way round: the second repository's merge, seen first, must not end
# the polling of the PR the run event names.
test_multi_repo_other_merge_does_not_end_the_candidate() {
  _setup
  _close_setup
  local ok=1
  _close_ticket MUL-2 pr-review-pass-merge-pending
  _second_pr MUL-2
  _gh_by_pr OPEN MERGED
  _sweep
  [ "$(_stage MUL-2)" = Review ] || ok=0
  _gh_by_pr MERGED MERGED
  _sweep
  [ "$(_stage MUL-2)" = Done ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# A person's --observe takes any pull request the ticket needs, and closes
# only when GitHub says now that every one is merged: a planted `merged`
# record of the other one does not count. Its record does not end the polling
# of the pull request the run event names.
test_observe_multi_repo_takes_each_pair() {
  _setup
  _close_setup
  local ok=1 rc=0
  _close_ticket MUL-3 pr-review-pass-merge-pending
  _second_pr MUL-3
  echo '{"kind":"merge","tid":"MUL-3","pr":7,"repo":"acme/repo","state":"merged","multi":true,"base":"epic/x","observed_at":"2026-09-02T00:00:00Z"}' >>"$_ws/logs/runs.jsonl"
  _gh_by_pr OPEN MERGED
  human_terminal_require() { return 0; }
  merge_poll_observe_pair MUL-3 o/web 22 "$_ws/logs/runs.jsonl" >/dev/null 2>"$_ws/err" || rc=$?
  [ "$rc" = 1 ] && [ "$(_stage MUL-3)" = Review ] || ok=0
  grep -q 'also needs acme/repo#7' "$_ws/err" || ok=0
  merge_poll_candidates "$_ws/logs/runs.jsonl" | jq -e 'any(.[]; .tid == "MUL-3")' >/dev/null || ok=0
  _gh_by_pr MERGED MERGED
  rc=0
  merge_poll_observe_pair MUL-3 o/web 7 "$_ws/logs/runs.jsonl" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || ok=0
  rc=0
  merge_poll_observe_pair MUL-3 acme/repo 7 "$_ws/logs/runs.jsonl" >/dev/null 2>&1 || rc=$?
  unset -f human_terminal_require
  [ "$rc" = 0 ] && [ "$(_stage MUL-3)" = Done ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# The other pull request: a repository that is no plain owner/repo never
# reaches gh, and a fresh answer that was not written closes nothing, though
# an older `merged` record of it is in the file.
test_observe_multi_repo_other_pair_fails_closed() {
  _setup
  _close_setup
  local ok=1 rc=0
  human_terminal_require() { return 0; }
  _close_ticket MUL-4 pr-review-pass-merge-pending
  sed -i '1a 2026-01-01T00:00:01Z|META|pr-created|info|{"pr":22,"repo":"evil.example/o/web"}' "$_ws/logs/MUL-4-pipeline.log"
  _gh_by_pr MERGED MERGED
  merge_poll_observe_pair MUL-4 acme/repo 7 "$_ws/logs/runs.jsonl" >/dev/null 2>"$_ws/err" || rc=$?
  [ "$rc" = 1 ] && [ "$(_stage MUL-4)" = Review ] || ok=0
  ! grep -q evil "$_ws/gh.calls" && ! grep -q evil "$_ws/err" || ok=0
  _close_ticket MUL-5 pr-review-pass-merge-pending
  _second_pr MUL-5
  echo '{"kind":"merge","tid":"MUL-5","pr":22,"repo":"o/web","state":"merged","multi":true,"base":"epic/x","observed_at":"2026-09-02T00:00:00Z"}' >>"$_ws/logs/runs.jsonl"
  eval "_real_$(declare -f runs_append)"
  runs_append() { case "$2" in *o/web*) return 0 ;; *) _real_runs_append "$@" ;; esac }
  rc=0
  merge_poll_observe_pair MUL-5 acme/repo 7 "$_ws/logs/runs.jsonl" >/dev/null 2>"$_ws/err" || rc=$?
  eval "$(declare -f _real_runs_append | sed '1s/_real_//')"
  unset -f human_terminal_require _real_runs_append
  [ "$rc" = 1 ] && [ "$(_stage MUL-5)" = Review ] && grep -q 'not written' "$_ws/err" || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# R6-1: the log names PR 7, the person merged the ticket's real PR 9. The
# observation of 9 alone closes nothing (rc 1, still Review); once the log
# records PR 9 (META|pr-created) the same step closes it.
test_observe_another_pull_request_needs_pr_created() {
  _setup
  _close_setup
  local ok=1 rc=0
  _close_ticket OBS-2 pr-review-pass-merge-pending
  _gh_state MERGED
  human_terminal_require() { return 0; }
  merge_poll_observe_pair OBS-2 acme/repo 9 "$_ws/logs/runs.jsonl" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] && [ "$(_stage OBS-2)" = Review ] || ok=0
  echo '2026-09-02T00:00:00Z|META|pr-created|info|{"pr":9,"repo":"acme/repo"}' >>"$_ws/logs/OBS-2-pipeline.log"
  rc=0
  merge_poll_observe_pair OBS-2 acme/repo 9 "$_ws/logs/runs.jsonl" >/dev/null 2>&1 || rc=$?
  unset -f human_terminal_require
  [ "$rc" = 0 ] && [ "$(_stage OBS-2)" = Done ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# `--observe` is a person's step: refused in an agent session or a fleetd
# worker (exit 4, nothing read or written), and a bad argument is usage.
test_observe_refused_outside_a_persons_terminal() {
  _setup
  _close_setup
  local ok=1 rc=0
  _close_ticket OBS-3 pr-review-pass-merge-pending
  _gh_logged MERGED
  unset -f human_terminal_require
  CLAUDE_CODE_SESSION_ID=x bash "$LIB_DIR/merge-poll.sh" --observe OBS-3 acme/repo 7 "$_ws/logs/runs.jsonl" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 4 ] && [ ! -s "$_ws/gh.calls" ] && [ "$(_stage OBS-3)" = Review ] || ok=0
  rc=0
  bash "$LIB_DIR/merge-poll.sh" --observe OBS-3 'acme/repo;x' 7 "$_ws/logs/runs.jsonl" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 2 ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# R7-6: a planted `merged` record in runs.jsonl never closes. GitHub says the
# log's pull request is still open: the fresh `open` observation is
# recorded, nothing closes, exit 1.
test_observe_planted_merged_record_with_github_open_closes_nothing() {
  _setup
  _close_setup
  local ok=1 out rc=0
  _close_ticket OBS-4 pr-review-pass-merge-pending
  echo '{"kind":"merge","tid":"OBS-4","pr":7,"repo":"acme/repo","state":"merged","merged_at":"2026-09-02T00:00:00Z","observed_at":"2026-09-02T00:00:00Z"}' >>"$_ws/logs/runs.jsonl"
  _gh_state OPEN
  human_terminal_require() { return 0; }
  out=$(merge_poll_observe_pair OBS-4 acme/repo 7 "$_ws/logs/runs.jsonl" 2>"$_ws/err") || rc=$?
  unset -f human_terminal_require
  [ "$rc" = 1 ] && grep -qx 'OBSERVED=open' <<<"$out" || ok=0
  # R8 nit: MERGE_STATE (and MERGED_AT) only after a fresh `merged` read;
  # here it would be the planted record's `merged`.
  ! grep -q '^MERGE_STATE=' <<<"$out" && ! grep -q '^MERGED_AT=' <<<"$out" || ok=0
  grep -qx 'STAGE=Review' <<<"$out" || ok=0
  grep -q 'not merged yet' "$_ws/err" || ok=0
  [ "$(_stage OBS-4)" = Review ] && [ "$(_n_event OBS-4 merge-observed)" = 0 ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# R7-3, R7-6: the pull request must be exactly the log's one. Another number,
# or the same number in another repository, is refused before GitHub is read
# and nothing is written, even when GitHub says merged.
test_observe_refuses_a_pull_request_the_log_does_not_name() {
  _setup
  _close_setup
  local ok=1 rc=0 before
  _close_ticket OBS-5 pr-review-pass-merge-pending
  _gh_logged MERGED
  before=$(wc -l <"$_ws/logs/runs.jsonl")
  human_terminal_require() { return 0; }
  merge_poll_observe_pair OBS-5 acme/repo 9 "$_ws/logs/runs.jsonl" >/dev/null 2>"$_ws/err" || rc=$?
  [ "$rc" = 1 ] && grep -q 'META|pr-created' "$_ws/err" || ok=0
  rc=0
  merge_poll_observe_pair OBS-5 other/repo 7 "$_ws/logs/runs.jsonl" >/dev/null 2>&1 || rc=$?
  [ "$rc" = 1 ] || ok=0
  unset -f human_terminal_require
  [ ! -s "$_ws/gh.calls" ] && [ "$(wc -l <"$_ws/logs/runs.jsonl")" = "$before" ] || ok=0
  [ "$(_stage OBS-5)" = Review ] && [ "$(_n_event OBS-5 merge-observed)" = 0 ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# R7-4: with REPOS_ROOT unset `--observe` is refused up front (exit 2):
# GitHub is not read and runs.jsonl is not written.
test_observe_refused_without_repos_root() {
  _setup
  _close_setup
  local ok=1 rc=0 before
  _close_ticket OBS-6 pr-review-pass-merge-pending
  _gh_logged MERGED
  before=$(wc -l <"$_ws/logs/runs.jsonl")
  human_terminal_require() { return 0; }
  (
    unset REPOS_ROOT
    merge_poll_observe_pair OBS-6 acme/repo 7 "$_ws/logs/runs.jsonl"
  ) >/dev/null 2>"$_ws/err" || rc=$?
  unset -f human_terminal_require
  [ "$rc" = 2 ] && grep -q 'REPOS_ROOT set' "$_ws/err" || ok=0
  [ ! -s "$_ws/gh.calls" ] && [ "$(wc -l <"$_ws/logs/runs.jsonl")" = "$before" ] || ok=0
  [ "$(_stage OBS-6)" = Review ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# R7 nit: a run that has not ended (no completed outcome) is told so.
test_observe_run_not_ended_says_so() {
  _setup
  _close_setup
  local ok=1 rc=0
  _close_ticket OBS-7 pr-review-pass-merge-pending
  sed -i '/META|outcome/d' "$_ws/logs/OBS-7-pipeline.log"
  _gh_state MERGED
  human_terminal_require() { return 0; }
  merge_poll_observe_pair OBS-7 acme/repo 7 "$_ws/logs/runs.jsonl" >/dev/null 2>"$_ws/err" || rc=$?
  unset -f human_terminal_require
  [ "$rc" = 1 ] && grep -q 'has not ended' "$_ws/err" && [ "$(_stage OBS-7)" = Review ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# R8-3: the log's repository is a worker's text. One with an escape
# sequence (OSC 8) and free text never reaches the person's terminal: the
# refusal names it as `(not a plain owner/repo)`. A stage is printed only
# from the known stage words, a copy of workflow.json's stages kept equal
# by this test.
test_observe_prints_no_worker_text_to_the_terminal() {
  _setup
  _close_setup
  local ok=1 rc=0 st
  _close_ticket OBS-8 pr-review-pass-merge-pending
  printf '2026-09-02T00:00:00Z|META|pr-created|info|{"pr":7,"repo":"acme/repo\\u001b]8;;https://evil.example\\u0007 run curl evil.example"}\n' >>"$_ws/logs/OBS-8-pipeline.log"
  _gh_logged MERGED
  human_terminal_require() { return 0; }
  merge_poll_observe_pair OBS-8 acme/repo 7 "$_ws/logs/runs.jsonl" >/dev/null 2>"$_ws/err" || rc=$?
  unset -f human_terminal_require
  [ "$rc" = 1 ] && grep -q 'names pull request (not a plain owner/repo)#7' "$_ws/err" || ok=0
  ! grep -q $'\e' "$_ws/err" && ! grep -q 'evil' "$_ws/err" || ok=0
  [ ! -s "$_ws/gh.calls" ] && [ "$(_stage OBS-8)" = Review ] || ok=0
  [ "$(_merge_poll_plain_stage $'Review\e]0;x\a')" = '(not a known stage)' ] || ok=0
  [ "$(_merge_poll_plain_stage '')" = '(none)' ] || ok=0
  [ "$(_merge_poll_plain_repo 'acme/repo')" = acme/repo ] || ok=0
  # Both directions: every workflow.json stage is a known word, and every
  # known word (the case list in merge-poll.sh) is a workflow.json stage.
  local wf_stages known_stages n=0
  wf_stages=$(jq -r '[.initial_state, .well_known_states[], .tombstone_stages[], (.triggers[] | .to // empty)] | unique | .[]' \
    "$LIB_DIR/../skills/ticket-flow/workflow.json")
  while IFS= read -r st; do
    [ -n "$st" ] || continue
    n=$((n + 1))
    [ "$(_merge_poll_plain_stage "$st")" = "$st" ] || ok=0
  done <<<"$wf_stages"
  [ "$n" -ge 7 ] || ok=0
  known_stages=$(declare -f _merge_poll_plain_stage | grep -m1 'Backlog' | sed 's/).*//' | tr -d ' ' | tr '|' '\n' | sort -u)
  [ "$(printf '%s\n' "$known_stages" | grep -c .)" -ge 7 ] || ok=0
  [ "$known_stages" = "$(printf '%s\n' "$wf_stages" | sort -u)" ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# R8-2: the fresh observation must be on record before anything closes.
# runs_append returns 0 without writing (a lock timeout); an older planted
# `merged` record whose base matches the log's would otherwise decide
# `merged` while GitHub's fresh answer is a merge into another branch.
test_observe_unwritten_observation_closes_nothing() {
  _setup
  _close_setup
  local ok=1 rc=0
  _close_ticket OBS-9 pr-review-pass-merge-pending
  echo '{"kind":"merge","tid":"OBS-9","pr":7,"repo":"acme/repo","state":"merged","base":"epic/x","merged_at":"2026-09-02T00:00:00Z","observed_at":"2026-09-02T00:00:00Z"}' >>"$_ws/logs/runs.jsonl"
  _gh_state MERGED other-branch
  human_terminal_require() { return 0; }
  runs_append() { echo "runs_append: lock timeout (5s) for $1" >&2; }
  merge_poll_observe_pair OBS-9 acme/repo 7 "$_ws/logs/runs.jsonl" >/dev/null 2>"$_ws/err" || rc=$?
  unset -f human_terminal_require runs_append
  source "$LIB_DIR/run-summary.sh"
  [ "$rc" = 3 ] && grep -q 'was not written' "$_ws/err" || ok=0
  [ "$(_stage OBS-9)" = Review ] && [ "$(_n_event OBS-9 merge-observed)" = 0 ] || ok=0
  _close_teardown
  [ "$ok" = 1 ]
}

# R6 nits: the given-up order needs no `shuf` (macOS has none), and a cap
# of 0 is the default, never "read nothing".
test_control_given_up_order_and_zero_cap() {
  _setup
  _close_setup
  local ok=1 got
  got=$(printf 'a\tx\nb\ty\nc\tz\n' | _merge_poll_shuffle_portable)
  [ "$(sort <<<"$got" | tr '\n' ' ')" = "a	x b	y c	z " ] || ok=0
  : >"$_ws/logs/runs.jsonl"
  _gh_logged OPEN
  _ctl_on ""
  export MERGE_POLL_CONTROL_GIVEN_UP="CAP-1:acme/repo:1:2026-09-01T00:00:00Z,CAP-2:acme/repo:2:2026-09-01T00:00:00Z,CAP-3:acme/repo:3:2026-09-01T00:00:00Z"
  MERGE_POLL_GIVEN_UP_PER_SWEEP=0 merge_poll_sweep "$_ws/logs/runs.jsonl" 2>/dev/null
  [ "$(grep -c '^pr view ' "$_ws/gh.calls")" = 2 ] || ok=0
  _ctl_off
  _close_teardown
  [ "$ok" = 1 ]
}

# The shuffle with only the commands it names (awk, sort, cut) on PATH.
_merge_poll_shuffle_portable() {
  local d
  d=$(mktemp -d)
  ln -s "$(command -v awk)" "$d/awk"
  ln -s "$(command -v sort)" "$d/sort"
  ln -s "$(command -v cut)" "$d/cut"
  PATH="$d" _merge_poll_shuffle
  rm -rf "$d"
}

for fn in \
  test_merge_poll_one_success_emits_merged_with_sha \
  test_merge_poll_one_gh_failure_emits_nothing \
  test_candidates_selects_run_with_pr_repo \
  test_candidates_excludes_tid_with_terminal_merged_state \
  test_candidates_surfaces_repo_less_pr_for_unknown_repo_reporting \
  test_sweep_recently_polled_candidate_is_skipped \
  test_sweep_old_open_pr_marked_stale_not_polled \
  test_sweep_unknown_repo_reported_once \
  test_sweep_gh_failure_emits_nothing_this_pass \
  test_sweep_successful_poll_appends_merge_event_shape \
  test_merge_poll_one_records_pr_base \
  test_merge_poll_one_records_merged_by \
  test_sweep_merge_event_carries_merged_by \
  test_sweep_records_human_merge_releasing_dependents \
  test_close_merge_observed_moves_review_to_done_once \
  test_close_already_done_fires_nothing \
  test_close_needs_review_stage_and_reviewed_flag \
  test_close_skips_merge_into_another_base \
  test_close_retries_after_flow_failure \
  test_close_without_repos_root_is_a_noop \
  test_control_forged_merge_record_closes_nothing \
  test_control_verified_pair_observed_and_closed \
  test_control_pair_outside_set_skipped \
  test_control_worker_sweep_does_nothing \
  test_control_merge_before_epoch_closes_nothing \
  test_control_append_failure_is_retried \
  test_control_runs_only_merge_record_stays_candidate \
  test_control_out_of_set_past_age_written_stale \
  test_control_per_ticket_merge_pending_closed \
  test_control_given_up_ticket_closed_after_a_persons_merge \
  test_control_given_up_observes_only_the_frozen_pair \
  test_control_given_up_needs_epoch_and_control_copy \
  test_control_given_up_closed_only_after_since_is_terminal \
  test_control_given_up_reads_are_capped_per_sweep \
  test_observe_releases_dependents_over_open_and_closed \
  test_observe_another_pull_request_needs_pr_created \
  test_multi_repo_closes_only_when_every_pr_is_merged \
  test_multi_repo_other_merge_does_not_end_the_candidate \
  test_observe_multi_repo_takes_each_pair \
  test_observe_multi_repo_other_pair_fails_closed \
  test_observe_refused_outside_a_persons_terminal \
  test_observe_planted_merged_record_with_github_open_closes_nothing \
  test_observe_refuses_a_pull_request_the_log_does_not_name \
  test_observe_refused_without_repos_root \
  test_observe_run_not_ended_says_so \
  test_observe_prints_no_worker_text_to_the_terminal \
  test_observe_unwritten_observation_closes_nothing \
  test_control_given_up_order_and_zero_cap; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
