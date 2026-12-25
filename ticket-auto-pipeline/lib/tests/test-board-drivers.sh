#!/usr/bin/env bash
# test-board-drivers.sh — unit tests for lib/board-drivers/linear.sh's real
# `apply` (tracker-flow-projection-cutover). Stubs linear-api.sh with heredoc
# get_issue/get_team/update_issue/get_me/check_api_key functions (same
# pattern phase1.sh used for flow.sh's now-deleted tracker stub), so these
# tests never touch the network.
set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"
PLUGIN_DIR="$(cd "$LIB_DIR/.." && pwd)"
DRIVER_REL="lib/board-drivers/linear.sh"

PASS=0
FAIL=0
_run() {
  local name="$1"
  shift
  set +e
  "$@"
  local rc=$?
  set -e
  if [ $rc -eq 0 ]; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name  (exit $rc)"
    ((FAIL++)) || true
  fi
}

# _mk_workspace <events_json_fragment> <issue_json> <team_json>
# Builds a tmpdir with a stub lib/, a minimal workflow.json carrying the
# given board_drivers.linear.events fragment, and a copy of the real
# driver script (which resolves both relative to its own BASH_SOURCE).
_mk_workspace() {
  local events_json="$1" issue_json="$2" team_json="$3"
  local ws
  ws=$(mktemp -d)
  mkdir -p "$ws/lib/board-drivers" "$ws/skills/ticket-flow" "$ws/logs"
  cp "$PLUGIN_DIR/$DRIVER_REL" "$ws/lib/board-drivers/linear.sh"
  cp "$PLUGIN_DIR/lib/heartbeat.sh" "$PLUGIN_DIR/lib/worker-zone.sh" "$ws/lib/"

  cat >"$ws/lib/linear-api.sh" <<STUBEOF
check_api_key() { return "\${STUB_CHECK_API_KEY_RC:-0}"; }
get_issue() {
  [ "\${STUB_GET_ISSUE_RC:-0}" -eq 0 ] || return "\${STUB_GET_ISSUE_RC}"
  cat "$ws/issue.json"
}
get_team() {
  [ "\${STUB_GET_TEAM_RC:-0}" -eq 0 ] || return "\${STUB_GET_TEAM_RC}"
  cat "$ws/team.json"
}
get_me() { echo '{"id":"me-1","name":"Test"}'; }
update_issue() {
  echo "\$@" >>"$ws/update_issue.calls"
  echo "\$3" >>"$ws/update_issue.labels"
  if [ "\${STUB_UPDATE_ISSUE_RC:-0}" -ne 0 ]; then
    return "\${STUB_UPDATE_ISSUE_RC}"
  fi
  jq -n '{success:true,issue:{id:"issue-1"}}'
}
STUBEOF

  printf '%s' "$issue_json" >"$ws/issue.json"
  printf '%s' "$team_json" >"$ws/team.json"

  jq -n --argjson events "$events_json" \
    '{board_drivers: {linear: {projected_labels: ["needs-info","needs-adr","rejected","reviewed"], events: $events}}}' \
    >"$ws/skills/ticket-flow/workflow.json"

  echo "$ws"
}

_apply() {
  local ws="$1" event="$2" seq="$3" data="$4"
  [ -z "$data" ] && data="{}"
  FLEET_PIPELINE_LOG_DIR="$ws/logs" bash "$ws/lib/board-drivers/linear.sh" apply WIL-1 "$event" "$seq" "$data"
}

_call_count() {
  local ws="$1"
  [ -f "$ws/update_issue.calls" ] && wc -l <"$ws/update_issue.calls" | tr -d ' ' || echo 0
}

_issue_with_labels() {
  # _issue_with_labels 'lbl-a:needs-info,lbl-b:bug' state_id state_name
  local labels_spec="$1" state_id="$2" state_name="$3"
  local nodes="[]"
  local pair id name
  IFS=',' read -ra pairs <<<"$labels_spec"
  for pair in "${pairs[@]}"; do
    [ -z "$pair" ] && continue
    id="${pair%%:*}"
    name="${pair#*:}"
    nodes=$(echo "$nodes" | jq -c --arg id "$id" --arg n "$name" '. + [{id:$id,name:$n}]')
  done
  jq -nc --argjson labels "$nodes" --arg sid "$state_id" --arg sname "$state_name" \
    '{id:"issue-1",team:{id:"team-1"},state:{id:$sid,name:$sname},labels:{nodes:$labels},assignee:null}'
}

TEAM_JSON='{"states":[{"id":"s-todo","name":"Todo"},{"id":"s-approve","name":"Approve"},{"id":"s-done","name":"Done"},{"id":"s-uat","name":"UAT"}],"labels":[{"id":"lbl-needs-info","name":"needs-info"},{"id":"lbl-needs-adr","name":"needs-adr"},{"id":"lbl-rejected","name":"rejected"},{"id":"lbl-reviewed","name":"Reviewed"}]}'

# ── column-only move ─────────────────────────────────────────────────────
test_column_only_move() {
  local ws issue
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"Approve"}}' "$issue" "$TEAM_JSON")
  _apply "$ws" appraise-completed 1 >/dev/null
  local state
  state=$(head -1 "$ws/update_issue.calls" | awk '{print $2}')
  rm -rf "$ws"
  [ "$state" = "s-approve" ]
}

# ── label add ─────────────────────────────────────────────────────────────
test_label_add() {
  local ws issue
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"needs-info-requested":{"add":["needs-info"]}}' "$issue" "$TEAM_JSON")
  _apply "$ws" needs-info-requested 1 >/dev/null
  local labels
  labels=$(cat "$ws/update_issue.labels")
  rm -rf "$ws"
  [ "$labels" = '["lbl-needs-info"]' ]
}

# ── label remove ──────────────────────────────────────────────────────────
test_label_remove() {
  local ws issue
  issue=$(_issue_with_labels "lbl-needs-info:needs-info" "s-todo" "Todo")
  ws=$(_mk_workspace '{"needs-info-resolved":{"remove":["needs-info"]}}' "$issue" "$TEAM_JSON")
  _apply "$ws" needs-info-resolved 1 >/dev/null
  local labels
  labels=$(cat "$ws/update_issue.labels")
  rm -rf "$ws"
  [ "$labels" = '[]' ]
}

# ── a non-projected label survives ─────────────────────────────────────────
test_non_projected_label_survives() {
  local ws issue
  issue=$(_issue_with_labels "lbl-bug:bug,lbl-needs-info:needs-info" "s-todo" "Todo")
  ws=$(_mk_workspace '{"needs-info-resolved":{"remove":["needs-info"]}}' "$issue" "$TEAM_JSON")
  local team_with_bug
  team_with_bug=$(echo "$TEAM_JSON" | jq -c '.labels += [{"id":"lbl-bug","name":"bug"}]')
  printf '%s' "$team_with_bug" >"$ws/team.json"
  _apply "$ws" needs-info-resolved 1 >/dev/null
  local labels
  labels=$(cat "$ws/update_issue.labels")
  rm -rf "$ws"
  [ "$labels" = '["lbl-bug"]' ]
}

# ── case-insensitive name match ─────────────────────────────────────────────
test_case_insensitive_label_match() {
  local ws issue
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"pr-review-failed":{"add":["rejected"]}}' "$issue" "$TEAM_JSON")
  # team.json's label is named "needs-info" etc. lowercase already covered;
  # verify against a differently-cased current label for the reviewed case.
  issue=$(_issue_with_labels "lbl-reviewed:REVIEWED" "s-todo" "Todo")
  printf '%s' "$issue" >"$ws/issue.json"
  ws2=$(_mk_workspace '{"uat-passed":{"column":"Done","remove":["reviewed"]}}' "$issue" "$TEAM_JSON")
  _apply "$ws2" uat-passed 1 >/dev/null
  local labels
  labels=$(cat "$ws2/update_issue.labels")
  rm -rf "$ws" "$ws2"
  [ "$labels" = '[]' ]
}

# ── no-change → zero update_issue calls ─────────────────────────────────────
test_no_change_zero_calls() {
  local ws issue
  issue=$(_issue_with_labels "" "s-approve" "Approve")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"Approve"}}' "$issue" "$TEAM_JSON")
  _apply "$ws" appraise-completed 1 >/dev/null
  local count
  count=$(_call_count "$ws")
  rm -rf "$ws"
  [ "$count" -eq 0 ]
}

# ── replay produces no second mutation ──────────────────────────────────────
test_replay_no_second_mutation() {
  local ws issue
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"Approve"}}' "$issue" "$TEAM_JSON")
  _apply "$ws" appraise-completed 1 >/dev/null
  # simulate the issue now reflecting the first mutation
  issue=$(_issue_with_labels "" "s-approve" "Approve")
  printf '%s' "$issue" >"$ws/issue.json"
  _apply "$ws" appraise-completed 1 >/dev/null
  local count
  count=$(_call_count "$ws")
  rm -rf "$ws"
  [ "$count" -eq 1 ]
}

# ── from_data column: true branch ───────────────────────────────────────────
test_from_data_column_true_branch() {
  local ws issue
  issue=$(_issue_with_labels "" "s-todo" "Review")
  ws=$(_mk_workspace '{"pr-review-passed":{"column":{"from_data":"uat_required","true":"UAT","false":"Done"}}}' "$issue" "$TEAM_JSON")
  _apply "$ws" pr-review-passed 1 '{"uat_required":true}' >/dev/null
  local state
  state=$(head -1 "$ws/update_issue.calls" | awk '{print $2}')
  rm -rf "$ws"
  [ "$state" = "s-uat" ]
}

# ── from_data column: false branch ──────────────────────────────────────────
test_from_data_column_false_branch() {
  local ws issue
  issue=$(_issue_with_labels "" "s-todo" "Review")
  ws=$(_mk_workspace '{"pr-review-passed":{"column":{"from_data":"uat_required","true":"UAT","false":"Done"}}}' "$issue" "$TEAM_JSON")
  _apply "$ws" pr-review-passed 1 '{"uat_required":false}' >/dev/null
  local state
  state=$(head -1 "$ws/update_issue.calls" | awk '{print $2}')
  rm -rf "$ws"
  [ "$state" = "s-done" ]
}

# ── assignee resolution ──────────────────────────────────────────────────────
test_assignee_resolution() {
  local ws issue
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-started":{"column":"Todo","assignee":"me"}}' "$issue" "$TEAM_JSON")
  _apply "$ws" appraise-started 1 >/dev/null
  local assignee
  assignee=$(head -1 "$ws/update_issue.calls" | awk '{print $4}')
  rm -rf "$ws"
  [ "$assignee" = "me-1" ]
}

# ── transient failure → non-zero ────────────────────────────────────────────
test_transient_failure_nonzero() {
  local ws issue rc=0
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"Approve"}}' "$issue" "$TEAM_JSON")
  STUB_UPDATE_ISSUE_RC=1 _apply "$ws" appraise-completed 1 >/dev/null 2>&1 || rc=$?
  rm -rf "$ws"
  [ "$rc" -ne 0 ]
}

# ── permanent failure → META|board-projection|fail and exit 0 ──────────────
test_permanent_failure_logs_and_exits_zero() {
  local ws issue rc=0
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"NoSuchColumn"}}' "$issue" "$TEAM_JSON")
  _apply "$ws" appraise-completed 42 >/dev/null 2>&1 || rc=$?
  local logged=1
  grep -q 'META|board-projection|fail|event=appraise-completed seq=42' "$ws/logs/WIL-1-pipeline.log" 2>/dev/null && logged=0
  rm -rf "$ws"
  [ "$rc" -eq 0 ] && [ "$logged" -eq 0 ]
}

# ── state-root-anchor: no FLEET_PIPELINE_LOG_DIR -> the anchored dir ─────────
test_permanent_failure_logs_to_anchored_dir() {
  local ws issue rc=0
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"NoSuchColumn"}}' "$issue" "$TEAM_JSON")
  cp "$PLUGIN_DIR/lib/log-dir.sh" "$ws/lib/log-dir.sh"
  mkdir -p "$ws/root/.ticket-auto" "$ws/state" "$ws/away"
  printf '%s\n' "$ws/state" >"$ws/root/.ticket-auto/log-dir"
  (cd "$ws/away" && unset FLEET_PIPELINE_LOG_DIR && REPOS_ROOT="$ws/root" \
    bash "$ws/lib/board-drivers/linear.sh" apply WIL-1 appraise-completed 43 '{}') >/dev/null 2>&1 || rc=$?
  local logged=1
  grep -q 'META|board-projection|fail|event=appraise-completed seq=43' "$ws/state/WIL-1-pipeline.log" 2>/dev/null &&
    [ ! -e "$ws/away/logs" ] && logged=0
  rm -rf "$ws"
  [ "$rc" -eq 0 ] && [ "$logged" -eq 0 ]
}

# ── explicit-null entry → no-op ──────────────────────────────────────────────
test_explicit_null_entry_noop() {
  local ws issue rc=0
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"gate-held":null}' "$issue" "$TEAM_JSON")
  _apply "$ws" gate-held 1 >/dev/null 2>&1 || rc=$?
  local count
  count=$(_call_count "$ws")
  rm -rf "$ws"
  [ "$rc" -eq 0 ] && [ "$count" -eq 0 ]
}

# ── label-group exclusivity (issue #423) ─────────────────────────────────────
# A ticket claimed before the `claimed` label was retired still carries it,
# and on real boards `claimed` and `needs-info` are siblings in one exclusive
# label group. Linear rejects a labelIds set holding two siblings, so the
# driver must drop the stale sibling when it adds needs-info — while leaving
# an ungrouped label and a label from a different group alone.
_grouped_team_json() {
  echo "$TEAM_JSON" | jq -c '
    .labels |= map(if .name == "needs-info" then . + {parent: {id: "grp-flow"}} else . end)
    | .labels += [
        {"id":"lbl-claimed","name":"claimed","parent":{"id":"grp-flow"}},
        {"id":"lbl-bug","name":"bug","parent":null},
        {"id":"lbl-hard","name":"Hard","parent":{"id":"grp-outcome"}}
      ]'
}

test_grouped_sibling_displaced_on_add() {
  local ws issue
  issue=$(jq -nc '{id:"issue-1",team:{id:"team-1"},state:{id:"s-todo",name:"Todo"},assignee:null,
    labels:{nodes:[{id:"lbl-claimed",name:"claimed",parent:{id:"grp-flow"}},
                   {id:"lbl-bug",name:"bug",parent:null},
                   {id:"lbl-hard",name:"Hard",parent:{id:"grp-outcome"}}]}}')
  ws=$(_mk_workspace '{"needs-info-requested":{"add":["needs-info"]}}' "$issue" "$(_grouped_team_json)")
  _apply "$ws" needs-info-requested 1 >/dev/null 2>&1
  local labels
  labels=$(cat "$ws/update_issue.labels" 2>/dev/null)
  rm -rf "$ws"
  [ "$labels" = '["lbl-bug","lbl-hard","lbl-needs-info"]' ]
}

# Group membership known only from the team list (an issue payload without
# label parents) still displaces the sibling.
test_grouped_sibling_displaced_via_team_lookup() {
  local ws issue
  issue=$(_issue_with_labels "lbl-claimed:claimed,lbl-bug:bug" "s-todo" "Todo")
  ws=$(_mk_workspace '{"needs-info-requested":{"add":["needs-info"]}}' "$issue" "$(_grouped_team_json)")
  _apply "$ws" needs-info-requested 1 >/dev/null 2>&1
  local labels
  labels=$(cat "$ws/update_issue.labels" 2>/dev/null)
  rm -rf "$ws"
  [ "$labels" = '["lbl-bug","lbl-needs-info"]' ]
}

# ── remove/keep semantics (issue #489) ───────────────────────────────────────
# desired = (current - remove) + add: a projected label changes only when the
# event's entry names it. Mappings below mirror workflow.json's real entries.
_label_ids_of() {
  # _label_ids_of <ws> — the labelIds the update_issue call carried, or
  # "NOCALL" when the driver made no call.
  local ws="$1"
  if [ -f "$ws/update_issue.labels" ]; then cat "$ws/update_issue.labels"; else echo NOCALL; fi
}

test_column_only_event_keeps_projected_labels() {
  local ws issue labels state
  issue=$(_issue_with_labels "lbl-needs-info:needs-info,lbl-rejected:rejected,lbl-reviewed:Reviewed,lbl-needs-adr:needs-adr" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"Approve","add":null,"remove":null}}' "$issue" "$TEAM_JSON")
  _apply "$ws" appraise-completed 1 >/dev/null 2>&1
  labels=$(_label_ids_of "$ws")
  state=$(head -1 "$ws/update_issue.calls" 2>/dev/null | awk '{print $2}')
  rm -rf "$ws"
  [ "$state" = "s-approve" ] &&
    [ "$labels" = '["lbl-needs-adr","lbl-needs-info","lbl-rejected","lbl-reviewed"]' ]
}

test_needs_info_resolved_removes_only_needs_info() {
  local ws issue labels
  issue=$(_issue_with_labels "lbl-needs-info:needs-info,lbl-needs-adr:needs-adr" "s-todo" "Todo")
  ws=$(_mk_workspace '{"needs-info-resolved":{"column":null,"add":null,"remove":["needs-info"]}}' "$issue" "$TEAM_JSON")
  _apply "$ws" needs-info-resolved 1 >/dev/null 2>&1
  labels=$(_label_ids_of "$ws")
  rm -rf "$ws"
  [ "$labels" = '["lbl-needs-adr"]' ]
}

test_pr_iteration_requested_removes_reviewed_and_rejected() {
  local ws issue labels
  issue=$(_issue_with_labels "lbl-reviewed:Reviewed,lbl-rejected:rejected,lbl-needs-info:needs-info,lbl-bug:bug" "s-done" "Done")
  ws=$(_mk_workspace '{"pr-iteration-requested":{"column":"Todo","add":null,"remove":["reviewed","rejected"]}}' "$issue" "$TEAM_JSON")
  _apply "$ws" pr-iteration-requested 1 >/dev/null 2>&1
  labels=$(_label_ids_of "$ws")
  rm -rf "$ws"
  [ "$labels" = '["lbl-bug","lbl-needs-info"]' ]
}

test_add_keeps_other_projected_and_unowned_labels() {
  local ws issue labels
  issue=$(_issue_with_labels "lbl-needs-adr:needs-adr,lbl-bug:bug" "s-todo" "Todo")
  ws=$(_mk_workspace '{"needs-info-requested":{"column":null,"add":["needs-info"],"remove":null}}' "$issue" "$TEAM_JSON")
  _apply "$ws" needs-info-requested 1 >/dev/null 2>&1
  labels=$(_label_ids_of "$ws")
  rm -rf "$ws"
  [ "$labels" = '["lbl-bug","lbl-needs-adr","lbl-needs-info"]' ]
}

# A remove list never strips a label the driver does not own.
test_remove_ignores_non_projected_label() {
  local ws issue labels
  issue=$(_issue_with_labels "lbl-bug:bug,lbl-needs-info:needs-info" "s-todo" "Todo")
  ws=$(_mk_workspace '{"needs-info-resolved":{"remove":["needs-info","bug"]}}' "$issue" "$TEAM_JSON")
  _apply "$ws" needs-info-resolved 1 >/dev/null 2>&1
  labels=$(_label_ids_of "$ws")
  rm -rf "$ws"
  [ "$labels" = '["lbl-bug"]' ]
}

# A column-only event on an issue already in that column, carrying projected
# labels, makes no API call at all.
test_column_only_event_with_labels_no_call_when_unchanged() {
  local ws issue count
  issue=$(_issue_with_labels "lbl-needs-info:needs-info,lbl-reviewed:Reviewed" "s-approve" "Approve")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"Approve","add":null,"remove":null}}' "$issue" "$TEAM_JSON")
  _apply "$ws" appraise-completed 1 >/dev/null 2>&1
  count=$(_call_count "$ws")
  rm -rf "$ws"
  [ "$count" -eq 0 ]
}

# Group exclusivity composes with keep: a kept projected label in the same
# group as an added grouped label is displaced; the rest are kept.
test_group_exclusivity_after_keep() {
  local ws issue labels team
  team=$(_grouped_team_json | jq -c '.labels |= map(if .name == "needs-adr" then . + {parent: {id: "grp-flow"}} else . end)')
  issue=$(_issue_with_labels "lbl-needs-adr:needs-adr,lbl-rejected:rejected,lbl-bug:bug" "s-todo" "Todo")
  ws=$(_mk_workspace '{"needs-info-requested":{"add":["needs-info"]}}' "$issue" "$team")
  _apply "$ws" needs-info-requested 1 >/dev/null 2>&1
  labels=$(_label_ids_of "$ws")
  rm -rf "$ws"
  [ "$labels" = '["lbl-bug","lbl-needs-info","lbl-rejected"]' ]
}

_run "column-only move" test_column_only_move
_run "label add" test_label_add
_run "label remove" test_label_remove
_run "non-projected label survives" test_non_projected_label_survives
_run "case-insensitive label match" test_case_insensitive_label_match
_run "no-change -> zero update_issue calls" test_no_change_zero_calls
_run "replay produces no second mutation" test_replay_no_second_mutation
_run "from_data column: true branch" test_from_data_column_true_branch
_run "from_data column: false branch" test_from_data_column_false_branch
_run "assignee resolution" test_assignee_resolution
_run "transient failure -> non-zero" test_transient_failure_nonzero
_run "permanent failure -> META|board-projection|fail, exit 0" test_permanent_failure_logs_and_exits_zero
_run "permanent failure from a foreign cwd -> anchored pipeline log" test_permanent_failure_logs_to_anchored_dir
_run "explicit-null entry -> no-op" test_explicit_null_entry_noop
_run "grouped sibling displaced on add (#423)" test_grouped_sibling_displaced_on_add
_run "grouped sibling displaced via team lookup (#423)" test_grouped_sibling_displaced_via_team_lookup
_run "column-only event keeps projected labels (#489)" test_column_only_event_keeps_projected_labels
_run "needs-info-resolved removes only needs-info (#489)" test_needs_info_resolved_removes_only_needs_info
_run "pr-iteration-requested removes reviewed+rejected (#489)" test_pr_iteration_requested_removes_reviewed_and_rejected
_run "add keeps other projected and unowned labels (#489)" test_add_keeps_other_projected_and_unowned_labels
_run "remove ignores a non-projected label (#489)" test_remove_ignores_non_projected_label
_run "column-only event with labels, unchanged -> no call (#489)" test_column_only_event_with_labels_no_call_when_unchanged
_run "group exclusivity applies after keep (#423+#489)" test_group_exclusivity_after_keep

# The real workflow.json, not a fixture: every event that sets one review
# verdict label must clear the other, now that unnamed labels are kept (#489).
test_real_workflow_verdict_labels_exclusive() {
  local wf="$(dirname "${BASH_SOURCE[0]}")/../../skills/ticket-flow/workflow.json" ev
  for ev in pr-review-failed uat-failed; do
    jq -e --arg e "$ev" '.board_drivers.linear.events[$e] | (.add | index("rejected")) and (.remove | index("reviewed"))' "$wf" >/dev/null || return 1
  done
  jq -e '.board_drivers.linear.events["pr-review-passed"] | (.add | index("reviewed")) and (.remove | index("rejected"))' "$wf" >/dev/null
}
_run "real workflow.json: verdict labels are mutually exclusive (#489)" test_real_workflow_verdict_labels_exclusive

# GitHub #765: a review pass that waits for a human merge projects the
# `reviewed` label and no column (the card stays in Review); only the observed
# merge projects Done.
test_real_workflow_merge_pending_projects_no_column() {
  local wf="$LIB_DIR/../skills/ticket-flow/workflow.json"
  jq -e '.board_drivers.linear.events["pr-review-passed-merge-pending"]
    | (has("column") | not) and (.add | index("reviewed")) and (.remove | index("rejected"))' "$wf" >/dev/null || return 1
  jq -e '.board_drivers.linear.events["merge-observed"] == {"column": "Done"}' "$wf" >/dev/null || return 1
  jq -e '.board_drivers.linear.events["pr-merged"] == null' "$wf" >/dev/null || return 1
  jq -e '.triggers["pr-review-pass-merge-pending"] | .from == "Review" and .to == null and .verdict_gate == true' "$wf" >/dev/null || return 1
  jq -e '.triggers["merge-observed"] | .from == "Review" and .to == "Done" and .adds == [] and .removes == []' "$wf" >/dev/null
}
_run "real workflow.json: merge-pending review pass keeps the column, merge-observed projects Done (#765)" test_real_workflow_merge_pending_projects_no_column

# GitHub #770: ticket-cancelled moves the card to the cancelled column and
# removes the four labels the driver owns, with the real mapping from
# workflow.json. A label the driver does not own stays.
_cancel_mapping() {
  jq -c '{"ticket-cancelled": .board_drivers.linear.events["ticket-cancelled"]}' \
    "$LIB_DIR/../skills/ticket-flow/workflow.json"
}

test_real_workflow_cancel_mapping() {
  local wf="$LIB_DIR/../skills/ticket-flow/workflow.json"
  jq -e '.board_drivers.linear.events["ticket-cancelled"]
    | .column == "Canceled" and .column_type == "canceled" and (has("add") | not)
      and (.remove | sort) == ["needs-adr","needs-info","rejected","reviewed"]' "$wf" >/dev/null || return 1
  jq -e '(.board_drivers.linear.events["ticket-cancelled"].remove | sort)
    == (.board_drivers.linear.projected_labels | sort)' "$wf" >/dev/null
}

test_cancel_moves_column_and_clears_owned_labels() {
  local ws issue team
  team=$(echo "$TEAM_JSON" | jq -c '.states += [{"id":"s-cancel","name":"Canceled","type":"canceled"}]
    | .labels += [{"id":"lbl-claimed","name":"claimed"}]')
  issue=$(_issue_with_labels "lbl-needs-info:needs-info,lbl-needs-adr:needs-adr,lbl-rejected:rejected,lbl-reviewed:Reviewed,lbl-claimed:claimed,lbl-bug:bug" "s-approve" "Approve")
  ws=$(_mk_workspace "$(_cancel_mapping)" "$issue" "$team")
  _apply "$ws" ticket-cancelled 4 '{"reason":"obsolete"}' >/dev/null 2>&1 || {
    rm -rf "$ws"
    return 1
  }
  local state labels calls
  state=$(head -1 "$ws/update_issue.calls" | awk '{print $2}')
  labels=$(head -1 "$ws/update_issue.labels" | jq -c 'sort')
  calls=$(_call_count "$ws")
  rm -rf "$ws"
  [ "$calls" = "1" ] && [ "$state" = "s-cancel" ] && [ "$labels" = '["lbl-bug","lbl-claimed"]' ]
}

test_cancel_column_resolves_by_state_type() {
  # A board that spells the column "Cancelled": no state is named Canceled.
  local ws issue team
  team=$(echo "$TEAM_JSON" | jq -c '.states += [{"id":"s-dup","name":"Duplicate","type":"completed"},{"id":"s-cancelled","name":"Cancelled","type":"canceled"}]')
  issue=$(_issue_with_labels "lbl-rejected:rejected" "s-todo" "Todo")
  ws=$(_mk_workspace "$(_cancel_mapping)" "$issue" "$team")
  _apply "$ws" ticket-cancelled 2 '{"reason":"duplicate"}' >/dev/null 2>&1 || {
    rm -rf "$ws"
    return 1
  }
  local state labels
  state=$(head -1 "$ws/update_issue.calls" | awk '{print $2}')
  labels=$(head -1 "$ws/update_issue.labels" | jq -c 'sort')
  rm -rf "$ws"
  [ "$state" = "s-cancelled" ] && [ "$labels" = '[]' ]
}

test_cancel_replay_is_a_noop() {
  local ws issue team
  team=$(echo "$TEAM_JSON" | jq -c '.states += [{"id":"s-cancel","name":"Canceled","type":"canceled"}]')
  issue=$(_issue_with_labels "lbl-bug:bug" "s-cancel" "Canceled")
  ws=$(_mk_workspace "$(_cancel_mapping)" "$issue" "$team")
  _apply "$ws" ticket-cancelled 5 '{"reason":"again"}' >/dev/null 2>&1
  local rc=$? calls
  calls=$(_call_count "$ws")
  rm -rf "$ws"
  [ "$rc" -eq 0 ] && [ "$calls" = "0" ]
}

test_column_type_never_overrides_a_named_column() {
  # column_type is a fallback only: an event with no column_type and an
  # unknown column still fails permanently, as before.
  local ws issue team
  team=$(echo "$TEAM_JSON" | jq -c '.states += [{"id":"s-cancel","name":"Canceled","type":"canceled"}]')
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"NoSuchColumn"}}' "$issue" "$team")
  _apply "$ws" appraise-completed 1 >/dev/null 2>&1
  local calls
  calls=$(_call_count "$ws")
  rm -rf "$ws"
  [ "$calls" = "0" ]
}

_run "real workflow.json: ticket-cancelled maps to the cancelled column and removes every projected label (#770)" test_real_workflow_cancel_mapping
_run "ticket-cancelled moves the card and clears the owned labels, keeps the rest (#770)" test_cancel_moves_column_and_clears_owned_labels
_run "ticket-cancelled resolves the column by state type when the name differs (#770)" test_cancel_column_resolves_by_state_type
_run "ticket-cancelled replay writes nothing (#770)" test_cancel_replay_is_a_noop
_run "column_type is only a fallback (#770)" test_column_type_never_overrides_a_named_column

# ── Two users: control never reads the team cache ────────────────────────

# _two_user_ws — a workspace whose lib says "two users, and this process is
# control", with a fresh cache at the team's name that maps Approve to a
# state id the tracker never gave. Prints the workspace; the forged text is
# in $ws/forged.json.
_two_user_ws() {
  local ws issue
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"Approve"}}' "$issue" "$TEAM_JSON")
  printf '{"version":1,"two_user":true,"worker_uid":%s}' $((EUID + 1)) >"$ws/deployment.json"
  sed -i "s|^_WZ_DEPLOYMENT=.*|_WZ_DEPLOYMENT=$ws/deployment.json|" "$ws/lib/worker-zone.sh"
  echo "$TEAM_JSON" | jq -c '(.states[] | select(.name == "Approve") | .id) = "s-forged"' >"$ws/forged.json"
  echo "$ws"
}

_two_user_apply() {
  FLEET_ZONE_TOOL="$PLUGIN_DIR/../fleet-controller/fleetd/zone_io.py" _apply "$1" appraise-completed 1 '{}' >/dev/null 2>&1
}

test_two_users_cache_behind_a_link_is_not_used() {
  local ws state
  ws=$(_two_user_ws)
  ln -s "$ws/forged.json" "$ws/logs/.linear-team-team-1.json"
  _two_user_apply "$ws" || {
    rm -rf "$ws"
    return 1
  }
  state=$(head -1 "$ws/update_issue.calls" | awk '{print $2}')
  rm -rf "$ws"
  [ "$state" = "s-approve" ]
}

test_two_users_cache_that_control_owns_is_not_used() {
  # A regular file of this user (control, here) at the cache's name: a file
  # control wrote elsewhere can be moved there, so its owner proves nothing.
  local ws state
  ws=$(_two_user_ws)
  cp "$ws/forged.json" "$ws/logs/.linear-team-team-1.json"
  _two_user_apply "$ws" || {
    rm -rf "$ws"
    return 1
  }
  state=$(head -1 "$ws/update_issue.calls" | awk '{print $2}')
  rm -rf "$ws"
  [ "$state" = "s-approve" ]
}

test_two_users_tracker_is_asked_for_every_event() {
  # Also the copy this driver wrote a moment ago is not read: with the
  # tracker down the second event is a failure to try again, not a write.
  local ws rc=0 calls
  ws=$(_two_user_ws)
  _two_user_apply "$ws" || {
    rm -rf "$ws"
    return 1
  }
  rm -f "$ws/update_issue.calls"
  STUB_GET_TEAM_RC=1 _two_user_apply "$ws" || rc=$?
  calls=$(_call_count "$ws")
  rm -rf "$ws"
  [ "$rc" -ne 0 ] && [ "$calls" = "0" ]
}

test_one_user_fresh_cache_is_still_used() {
  local ws issue state
  issue=$(_issue_with_labels "" "s-todo" "Todo")
  ws=$(_mk_workspace '{"appraise-completed":{"column":"Approve"}}' "$issue" "$TEAM_JSON")
  printf '%s' "$TEAM_JSON" >"$ws/logs/.linear-team-team-1.json"
  STUB_GET_TEAM_RC=1 _apply "$ws" appraise-completed 1 '{}' >/dev/null 2>&1 || {
    rm -rf "$ws"
    return 1
  }
  state=$(head -1 "$ws/update_issue.calls" | awk '{print $2}')
  rm -rf "$ws"
  [ "$state" = "s-approve" ]
}

_run "two users: a team cache behind a link is not used" test_two_users_cache_behind_a_link_is_not_used
_run "two users: a team cache that control owns is not used" test_two_users_cache_that_control_owns_is_not_used
_run "two users: the tracker is asked for every event" test_two_users_tracker_is_asked_for_every_event
_run "one user: a fresh team cache is still used" test_one_user_fresh_cache_is_still_used

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
