#!/usr/bin/env bash
# test-human-cost-report.sh — tests for lib/human-cost-report.sh
# (human-cost-evidence D7, spec human-cost-report).
#
# The fixture tree lib/tests/fixtures/human-cost/ is synthetic (TKT-1..12):
#   state/    the log dir: outboxes, pipeline logs, runs.jsonl
#   repos/    REPOS_ROOT: .ticket-auto/initiatives/INIT-1/tickets/*/planner/manifest.json
#   tickets/  the tickets root: one plan artifact with an `## Amendment` heading
# What each ticket covers:
#   TKT-1  paired entry hold, 3 h 30 min, unchanged; complex/sweep/Smooth; pipeline merge
#   TKT-2  regression-risk hold 45 min; a policy release with no hold;
#          simple/sweep/Hard (underestimate); a person merged
#   TKT-3  before the change: approval, no release (24 h); plan `## Amendment`
#   TKT-4  still held, evaluated twice; complex/planner-strategy, no outcome
#   TKT-5  rejected, then approved; complex/blast-escalation/Rough
#   TKT-6  reconcile amended the plan and recorded answers; fast-path-keyword
#   TKT-7  before the change, manual mode, unchanged; no manifest
#   TKT-8  reconcile re-held, then a human hold answered; planner-strategy
#   TKT-9  torn lines in outbox, log and manifest; planner-strategy
#   TKT-10 human hold released only in the log; simple/sweep/Smooth
#   TKT-11 old-style cycle (approval only) followed by a cycle with a release;
#          simple/sweep/Rough (underestimate)
#   TKT-12 cancelled while held; outbox only
#
# Usage: bash test-human-cost-report.sh [test_name_filter]
# -u (nounset) intentionally omitted, as in the sibling tests.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPORT_SH="$LIB_DIR/human-cost-report.sh"
RETRO_SH="$(cd "$LIB_DIR/../skills/ticket-retro" && pwd)/retro.sh"
FX="$SCRIPT_DIR/fixtures/human-cost"
NOW="2026-12-03T12:00:00Z"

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

_TEST_TMPDIRS=()
_mktemp_test_dir() {
  local d
  d=$(mktemp -d)
  _TEST_TMPDIRS+=("$d")
  echo "$d"
}
_cleanup_test_tmpdirs() {
  local d
  for d in "${_TEST_TMPDIRS[@]}"; do
    rm -rf "$d" 2>/dev/null || true
  done
}
trap _cleanup_test_tmpdirs EXIT

# _report [args...] — the report over the fixture tree, from the tickets root,
# with no ambient REPOS_ROOT / log dir.
_report() {
  (cd "$FX/tickets" && env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u STATE_ROOT_STRICT \
    bash "$REPORT_SH" --log-dir "$FX/state" --repos-root "$FX/repos" --now "$NOW" "$@")
}

# _bare <cwd> [args...] — the report with nothing but the given arguments.
_bare() {
  local cwd="$1"
  shift
  (cd "$cwd" && env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u STATE_ROOT_STRICT bash "$REPORT_SH" "$@")
}

_JSON=""
_json() {
  if [ -z "$_JSON" ]; then
    _JSON=$(_report --json)
  fi
  printf '%s\n' "$_JSON"
}

_MD=""
# _md_has <regex> — a line of the fixture report's markdown matches. (Never
# `_report | grep -q`: grep's early exit fails the pipe under pipefail.)
_md_has() {
  if [ -z "$_MD" ]; then
    _MD=$(_report)
  fi
  grep -q -- "$1" <<<"$_MD"
}

# _q <jq filter> — one value from the fixture report's JSON.
_q() { _json | jq -r "$1"; }

# _hold <tid> <n> <jq filter> — the n-th (0-based) hold of a ticket.
_hold() { _json | jq -r --arg t "$1" --argjson n "$2" "[.holds[] | select(.tid == \$t)][\$n] | $3"; }

# _tree_digest <dir> — every path, type and file content under <dir>.
_tree_digest() {
  (cd "$1" && {
    find . -printf '%y %m %p\n' | LC_ALL=C sort
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum
  }) | sha256sum | cut -d' ' -f1
}

# ── Pairing and waits (spec: wait per gate) ──────────────────────────────────

test_entry_hold_paired_with_release() {
  [ "$(_hold TKT-1 0 '.gate')" = "entry" ] &&
    [ "$(_hold TKT-1 0 '.held_at')" = "2026-11-20T10:00:00Z" ] &&
    [ "$(_hold TKT-1 0 '.released_at')" = "2026-11-20T13:30:00Z" ] &&
    [ "$(_hold TKT-1 0 '.wait_seconds')" = "12600" ] &&
    [ "$(_hold TKT-1 0 '.release_source')" = "gate-released" ] &&
    [ "$(_hold TKT-1 0 '.provenance')" = "human" ] &&
    [ "$(_hold TKT-1 0 '.approved_at')" = "2026-11-20T13:29:00Z" ] &&
    _md_has '^| TKT-1 | entry | complex-ticket | 2026-11-20T10:00:00Z | 2026-11-20T13:30:00Z | 3 h 30 min | released | gate-released | human | no |$'
}

test_regression_risk_hold_listed_apart() {
  [ "$(_q '[.holds[] | select(.tid == "TKT-2")] | length')" = "1" ] &&
    [ "$(_hold TKT-2 0 '.gate')" = "regression-risk" ] &&
    [ "$(_hold TKT-2 0 '.wait_seconds')" = "2700" ] &&
    [ "$(_q '.gates[] | select(.gate == "regression-risk") | "\(.holds) \(.closed) \(.wait_seconds_total)"')" = "1 1 2700" ] &&
    [ "$(_q '[.holds[] | select(.gate == "entry" and .tid == "TKT-2")] | length')" = "0" ]
}

test_release_without_hold_is_ignored_and_counted() {
  # TKT-2's policy release and TKT-11's reapprove release have no open hold.
  [ "$(_q '.warnings.releases_without_hold')" = "2" ]
}

test_pre_change_hold_ends_at_approval() {
  [ "$(_hold TKT-3 0 '.release_source')" = "approval" ] &&
    [ "$(_hold TKT-3 0 '.wait_seconds')" = "86400" ] &&
    [ "$(_hold TKT-3 0 '.provenance')" = "unknown" ] &&
    [ "$(_hold TKT-3 0 '.status')" = "released" ] &&
    [ "$(_hold TKT-7 0 '.release_source')" = "approval" ] &&
    [ "$(_hold TKT-7 0 '.wait_seconds')" = "7200" ]
}

test_still_held_row_has_age_and_is_out_of_totals() {
  [ "$(_q '[.holds[] | select(.tid == "TKT-4")] | length')" = "1" ] &&
    [ "$(_hold TKT-4 0 '.status')" = "held" ] &&
    [ "$(_hold TKT-4 0 '.age_seconds')" = "172800" ] &&
    [ "$(_hold TKT-4 0 '.wait_seconds')" = "null" ] &&
    [ "$(_hold TKT-4 0 '.repeats')" = "1" ] &&
    [ "$(_hold TKT-4 0 '.changed')" = "null" ] &&
    [ "$(_q '.gates[] | select(.gate == "entry") | .still_held')" = "1" ] &&
    [ "$(_q '.gates[] | select(.gate == "entry") | .wait_seconds_total')" = "127140" ] &&
    _md_has '^| TKT-4 | entry | complex-ticket | 2026-12-01T12:00:00Z | - | held for 48 h 0 min | still held | - | - | - |$'
}

test_still_held_age_follows_now() {
  local out
  out=$(_report --json --now 2026-12-01T13:00:00Z)
  [ "$(jq -r '.holds[] | select(.tid == "TKT-4") | .age_seconds' <<<"$out")" = "3600" ]
}

test_old_cycle_does_not_pair_with_a_later_release() {
  # TKT-11: hold, approval, implement-completed, a stray release, then a new
  # hold with its own release. The first hold ends at its approval.
  [ "$(_q '[.holds[] | select(.tid == "TKT-11")] | length')" = "2" ] &&
    [ "$(_hold TKT-11 0 '.release_source')" = "approval" ] &&
    [ "$(_hold TKT-11 0 '.wait_seconds')" = "3600" ] &&
    [ "$(_hold TKT-11 1 '.release_source')" = "gate-released" ] &&
    [ "$(_hold TKT-11 1 '.wait_seconds')" = "1860" ] &&
    [ "$(_hold TKT-11 1 '.provenance')" = "human" ]
}

test_cancelled_hold_is_not_still_held() {
  [ "$(_hold TKT-12 0 '.status')" = "cancelled" ] &&
    [ "$(_hold TKT-12 0 '.wait_seconds')" = "null" ] &&
    [ "$(_q '.gates[] | select(.gate == "entry") | .cancelled')" = "1" ]
}

test_human_hold_pairs_with_release_event_and_log_line() {
  [ "$(_hold TKT-8 2 '.gate')" = "human-hold" ] &&
    [ "$(_hold TKT-8 2 '.release_source')" = "human-hold-released" ] &&
    [ "$(_hold TKT-8 2 '.wait_seconds')" = "1800" ] &&
    [ "$(_hold TKT-10 0 '.gate')" = "human-hold" ] &&
    [ "$(_hold TKT-10 0 '.release_source')" = "log" ] &&
    [ "$(_hold TKT-10 0 '.wait_seconds')" = "1200" ]
}

test_gate_totals() {
  [ "$(_q '.gates | map(.gate) | join(",")')" = "entry,regression-risk,human-hold" ] &&
    [ "$(_q '.gates[0] | "\(.holds) \(.closed) \(.still_held) \(.cancelled) \(.changed) \(.changed_share_pct) \(.wait_seconds_median) \(.wait_seconds_max) \(.inferred_from_approval)"')" = "13 11 1 1 4 36.4 3600 86400 3" ] &&
    [ "$(_q '.gates[0].by_provenance | "\(.human) \(.unknown)"')" = "8 3" ] &&
    [ "$(_q '.totals | "\(.tickets) \(.holds) \(.closed) \(.still_held) \(.cancelled) \(.changed) \(.wait_seconds_total)"')" = "12 16 14 1 1 6 132840" ] &&
    _md_has '^| entry | 13 | 11 | 1 | 1 | 4 | 36.4% | 35 h 19 min | 1 h 0 min | 24 h 0 min | 3 |$'
}

# ── Changed something (spec: whether each gate changed anything) ─────────────

test_approved_unchanged() {
  [ "$(_hold TKT-1 0 '.changed')" = "false" ] &&
    [ "$(_hold TKT-1 0 '.changed_reasons | length')" = "0" ] &&
    [ "$(_hold TKT-9 0 '.changed')" = "false" ] &&
    [ "$(_hold TKT-7 0 '.changed')" = "false" ]
}

test_amendment_and_recorded_answers() {
  [ "$(_hold TKT-6 0 '.changed')" = "true" ] &&
    [ "$(_hold TKT-6 0 '.changed_reasons | join(",")')" = "plan-amended,answers-recorded" ] &&
    _md_has '^| TKT-6 | entry | .* | yes: plan-amended, answers-recorded |$'
}

test_rejection() {
  [ "$(_hold TKT-5 0 '.status')" = "rejected" ] &&
    [ "$(_hold TKT-5 0 '.release_source')" = "rejection" ] &&
    [ "$(_hold TKT-5 0 '.wait_seconds')" = "3600" ] &&
    [ "$(_hold TKT-5 0 '.changed_reasons | join(",")')" = "rejected" ] &&
    [ "$(_hold TKT-5 1 '.status')" = "released" ] &&
    [ "$(_hold TKT-5 1 '.changed')" = "false" ] &&
    [ "$(_hold TKT-5 1 '.wait_seconds')" = "3900" ]
}

test_reconcile_rehold_and_answered_human_hold() {
  [ "$(_hold TKT-8 0 '.changed_reasons | join(",")')" = "re-held" ] &&
    [ "$(_hold TKT-8 1 '.changed')" = "false" ] &&
    [ "$(_hold TKT-8 2 '.changed_reasons | join(",")')" = "answered" ]
}

test_human_hold_answered_inside_a_gate_window() {
  # A human hold released between an entry hold and the next phase start
  # counts as a change at that gate.
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state"
  cat >"$d/state/TKT-1-outbox.jsonl" <<'EOF'
{"seq":1,"tid":"TKT-1","ts":"2026-11-20T10:00:00Z","event":"gate-held","data":{"reason":"open-human-questions"}}
{"seq":2,"tid":"TKT-1","ts":"2026-11-20T10:05:00Z","event":"human-hold-requested","data":{"question":"q"}}
{"seq":3,"tid":"TKT-1","ts":"2026-11-20T10:20:00Z","event":"human-hold-released","data":{}}
{"seq":4,"tid":"TKT-1","ts":"2026-11-20T10:30:00Z","event":"gate-released","data":{"provenance":"human"}}
EOF
  out=$(_bare "$d" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -r '.holds[] | select(.gate == "entry") | .changed_reasons | join(",")' <<<"$out")" = "human-hold-answered" ]
}

test_pre_change_amendment_from_plan_heading() {
  local out
  [ "$(_hold TKT-3 0 '.changed_reasons | join(",")')" = "plan-amendment-heading" ] || return 1
  # Without the plan artifact there is no signal left for that hold.
  out=$(_bare "$FX" --json --log-dir "$FX/state" --repos-root "$FX/repos" --tickets-root "$FX/repos" --now "$NOW")
  [ "$(jq -r '.holds[] | select(.tid == "TKT-3") | .changed' <<<"$out")" = "false" ]
}

test_plan_heading_ignored_for_data_with_the_new_lines() {
  # TKT-6 has a complexity-axes line: a plan heading alone adds nothing.
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state" "$d/tickets/TKT-1--x"
  cp "$FX/state/TKT-1-outbox.jsonl" "$FX/state/TKT-1-pipeline.log" "$d/state/"
  printf '# plan\n\n## Amendment #1\n\ntext\n' >"$d/tickets/TKT-1--x/simple-fix.md"
  out=$(_bare "$d/tickets" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -r '.holds[0].changed' <<<"$out")" = "false" ]
}

test_plan_lookup_openspec_change_and_whole_id_rule() {
  # tkt-4-… belongs to TKT-4; tkt-42-… does not (lib/ticket-dir.sh's rule).
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state" "$d/tickets/openspec/changes/tkt-4-widget" "$d/tickets/openspec/changes/tkt-42-other"
  printf '## 1. Tasks\n\n## Amendment #1\n\nx\n\n## Amendment #2\n\ny\n' >"$d/tickets/openspec/changes/tkt-4-widget/tasks.md"
  printf '## 1. Tasks\n' >"$d/tickets/openspec/changes/tkt-42-other/tasks.md"
  local t
  for t in TKT-4 TKT-42; do
    cat >"$d/state/$t-outbox.jsonl" <<EOF
{"seq":1,"tid":"$t","ts":"2026-11-01T08:00:00Z","event":"gate-held","data":{"reason":"complex-ticket"}}
{"seq":2,"tid":"$t","ts":"2026-11-01T09:00:00Z","event":"human-approved","data":{}}
EOF
  done
  out=$(_bare "$d/tickets" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -r '.holds[] | select(.tid == "TKT-4") | .changed_reasons | join(",")' <<<"$out")" = "plan-amendment-heading" ] &&
    [ "$(jq -r '.holds[] | select(.tid == "TKT-42") | .changed' <<<"$out")" = "false" ]
}

test_plan_lookup_from_the_log_artifact_line() {
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state" "$d/tickets/plans"
  printf '## Amendment #1\n\nx\n' >"$d/tickets/plans/the-plan.md"
  cat >"$d/state/TKT-1-outbox.jsonl" <<'EOF'
{"seq":1,"tid":"TKT-1","ts":"2026-11-01T08:00:00Z","event":"gate-held","data":{"reason":"complex-ticket"}}
{"seq":2,"tid":"TKT-1","ts":"2026-11-01T09:00:00Z","event":"human-approved","data":{}}
EOF
  printf '%s\n' '2026-11-01T07:00:00Z|META|artifact|info|plan:plans/the-plan.md' >"$d/state/TKT-1-pipeline.log"
  out=$(_bare "$d/tickets" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -r '.holds[0].changed_reasons | join(",")' <<<"$out")" = "plan-amendment-heading" ]
}

# ── Class versus outcome by source (spec) ────────────────────────────────────

test_score_rows_by_source() {
  local rows
  rows=$(_q '.score.rows[] | "\(.source) \(.class) \(.tickets) \(.Smooth) \(.Rough) \(.Hard) \(.verdict) \(.underestimated)"')
  [ "$rows" = "sweep simple 3 1 1 1 scored 2
sweep complex 1 1 0 0 confounded null
blast-escalation complex 1 0 1 0 confounded null
fast-path-keyword complex 1 1 0 0 confounded null
planner-strategy complex 2 2 0 0 confounded null
unknown simple 1 1 0 0 scored 0
unknown complex 1 1 0 0 confounded null" ]
}

test_planner_strategy_row_is_confounded_and_on_its_own() {
  [ "$(_q '.score.rows[] | select(.source == "planner-strategy") | .ticket_ids | join(",")')" = "TKT-8,TKT-9" ] &&
    _md_has '^| planner-strategy | complex | 2 | 2 | 0 | 0 | confounded |$'
}

test_five_complex_by_planner_strategy_all_smooth() {
  local d out i
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state"
  for i in 1 2 3 4 5; do
    cat >"$d/state/TKT-$i-pipeline.log" <<EOF
2026-11-01T08:00:00Z|META|schema|info|1
2026-11-01T08:01:00Z|META|complexity|info|complex
2026-11-01T08:01:01Z|META|complexity-axes|info|{"class":"complex","sweep":null,"blast":null,"axes":[],"source":"planner-strategy"}
2026-11-01T09:00:00Z|META|outcome-label|info|Smooth
EOF
  done
  out=$(_bare "$d" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -c '.score.rows' <<<"$out" | jq -r 'length')" = "1" ] &&
    [ "$(jq -r '.score.rows[0] | "\(.source) \(.class) \(.tickets) \(.Smooth) \(.verdict)"' <<<"$out")" = "planner-strategy complex 5 5 confounded" ] &&
    [ "$(jq -r '.score.false_simple_tickets | length' <<<"$out")" = "0" ]
}

test_simple_ticket_that_ran_hard_is_an_underestimate() {
  [ "$(_q '.score.false_simple_tickets | map("\(.ticket):\(.outcome):\(.source)") | join(",")')" = "TKT-2:Hard:sweep,TKT-11:Rough:sweep" ] &&
    _md_has '^- Underestimated (declared simple, ran Rough or Hard): TKT-2 (Hard, sweep), TKT-11 (Rough, sweep)$'
}

test_missing_axes_line_reads_as_source_unknown() {
  [ "$(_q '.score.rows[] | select(.source == "unknown") | .ticket_ids[]' | tr '\n' ',')" = "TKT-7,TKT-3," ]
}

test_unscoreable_counted_not_dropped() {
  # TKT-12 has neither; TKT-4 has no outcome.
  [ "$(_q '.score.unscoreable | "\(.missing_declared) \(.missing_outcome)"')" = "1 2" ]
}

test_unknown_source_value_and_bad_axes_json_fall_back() {
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state"
  cat >"$d/state/TKT-1-pipeline.log" <<'EOF'
2026-11-01T08:01:00Z|META|complexity|info|complex
2026-11-01T08:01:01Z|META|complexity-axes|info|{"class":"complex","source":"made-up"}
2026-11-01T09:00:00Z|META|outcome-label|info|Hard
EOF
  cat >"$d/state/TKT-2-pipeline.log" <<'EOF'
2026-11-01T08:01:00Z|META|complexity|info|simple
2026-11-01T08:01:01Z|META|complexity-axes|info|{not json
2026-11-01T09:00:00Z|META|outcome-label|info|Smooth
EOF
  out=$(_bare "$d" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -r '.score.rows | map("\(.source) \(.class) \(.tickets)") | join(";")' <<<"$out")" = "unknown simple 1;unknown complex 1" ]
}

# The confounded rule is retro.sh's. That code is inline in retro.sh (not a
# sourceable function), so the report mirrors it; this test runs both over one
# population and holds them together.
test_score_matches_retro_calibration() {
  local d retro mine tid declared outcome
  d=$(_mktemp_test_dir)
  mkdir -p "$d/logs"
  while read -r tid declared outcome; do
    {
      echo "2026-09-01T20:00:00Z|META|schema|info|1"
      [ "$declared" = "-" ] || echo "2026-09-01T20:00:30Z|META|complexity|info|$declared"
      [ "$outcome" = "-" ] || echo "2026-09-01T20:01:01Z|META|outcome-label|info|$outcome"
    } >"$d/logs/${tid}-pipeline.log"
    if [ "$declared" != "-" ]; then
      mkdir -p "$d/${tid}--fix"
      printf '## Complexity\n**Score:** %s\n' "$declared" >"$d/${tid}--fix/notes.md"
    fi
  done <<'EOF'
TKT-1 simple Smooth
TKT-2 complex Smooth
TKT-3 simple Rough
TKT-4 complex Hard
TKT-5 simple Hard
TKT-6 complex Rough
TKT-7 simple Smooth
TKT-8 - Smooth
TKT-9 simple -
EOF
  retro=$(cd "$d" && _iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; } && export -f _iso_now &&
    env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u STATE_ROOT_STRICT \
      CURSOR_FILE="$d/cursor.json" PLANNER_INITIATIVES_DIR="$d/no-such-planner-dir" \
      bash "$RETRO_SH" --window 30 --force 2>/dev/null)
  mine=$(_bare "$d" --json --log-dir "$d/logs" --now "$NOW")
  [ -n "$retro" ] && [ -n "$mine" ] || return 1
  [ "$(jq -cS '.complexity_calibration.matrix' <<<"$retro")" = "$(jq -cS '.score.matrix' <<<"$mine")" ] &&
    [ "$(jq -cS '.complexity_calibration.unscoreable' <<<"$retro")" = "$(jq -cS '.score.unscoreable' <<<"$mine")" ] &&
    [ "$(jq -cS '.complexity_calibration.confounded_rows' <<<"$retro")" = "$(jq -cS '.score.confounded_rows' <<<"$mine")" ] &&
    [ "$(jq -r '.complexity_calibration.confounded_reason' <<<"$retro")" = "$(jq -r '.score.confounded_reason' <<<"$mine")" ] &&
    [ "$(jq -c '[.complexity_calibration.false_simple_tickets[] | {ticket, outcome}] | sort_by(.ticket)' <<<"$retro")" = "$(jq -c '[.score.false_simple_tickets[] | {ticket, outcome}] | sort_by(.ticket)' <<<"$mine")" ] &&
    [ "$(jq -r '.complexity_calibration.matrix.complex | add' <<<"$retro")" = "3" ] &&
    [ "$(jq -r '[.score.rows[] | select(.class == "complex") | select(.verdict != "confounded")] | length' <<<"$mine")" = "0" ]
}

# ── Approvals by class (auto-mode-no-complexity-hold D9) ─────────────────────

CONFOUNDED_REASON="A complex classification changes the treatment applied (delegated investigation, openspec plan, and a person's approval where one is recorded), so a complex ticket outcome cannot be scored as an untreated observation. Excluded from every rate."

test_confounded_reason_is_conditional_on_a_recorded_approval() {
  [ "$(_q '.score.confounded_reason')" = "$CONFOUNDED_REASON" ] &&
    [ "$(_q '.score.confounded_reason' | grep -c 'human gate')" = "0" ] &&
    [ "$(_q '.score.confounded_reason' | grep -c 'changes the treatment')" = "1" ]
}

test_approvals_by_class_fixture() {
  [ "$(_q '.score.approvals_by_class | tojson')" = '{"simple":{"tickets":4,"human":1,"policy":1,"unknown":2},"complex":{"tickets":7,"human":6,"policy":0,"unknown":1},"unclassified":{"tickets":1,"human":0,"policy":0,"unknown":0}}' ] &&
    _md_has '^- Approvals recorded, by class: simple 1 by policy, 1 by a person, 2 unknown, 4 ticket(s); complex 0 by policy, 6 by a person, 1 unknown, 7 ticket(s); unclassified 0 by policy, 0 by a person, 0 unknown, 1 ticket(s)$'
}

# A complex ticket in auto mode: approved by policy, no hold. It is counted
# under policy, stays confounded and adds no human action.
test_approvals_by_class_counts_policy_for_complex() {
  local d out t cls
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state"
  for t in TKT-1 TKT-2 TKT-3; do
    cls=complex
    [ "$t" != "TKT-3" ] || cls=simple
    {
      echo "2026-11-01T07:00:00Z|META|schema|info|1"
      echo "2026-11-01T07:00:00Z|META|autonomy|info|auto"
      echo "2026-11-01T07:00:30Z|META|complexity|info|$cls"
      echo "2026-11-01T09:00:00Z|META|outcome-label|info|Smooth"
    } >"$d/state/$t-pipeline.log"
  done
  cat >"$d/state/TKT-1-outbox.jsonl" <<'OUTBOX'
{"seq":1,"tid":"TKT-1","ts":"2026-11-01T08:00:00Z","event":"human-approved","data":{"provenance":"policy"}}
{"seq":2,"tid":"TKT-1","ts":"2026-11-01T08:00:01Z","event":"gate-released","data":{"provenance":"policy"}}
OUTBOX
  cat >"$d/state/TKT-2-outbox.jsonl" <<'OUTBOX'
{"seq":1,"tid":"TKT-2","ts":"2026-11-01T08:00:00Z","event":"gate-held","data":{"reason":"open-human-questions"}}
{"seq":2,"tid":"TKT-2","ts":"2026-11-01T08:30:00Z","event":"human-approved","data":{"provenance":"human"}}
{"seq":3,"tid":"TKT-2","ts":"2026-11-01T08:31:00Z","event":"gate-released","data":{"provenance":"human"}}
{"seq":4,"tid":"TKT-2","ts":"2026-11-01T08:40:00Z","event":"human-approved","data":{"provenance":"policy"}}
OUTBOX
  cat >"$d/state/TKT-3-outbox.jsonl" <<'OUTBOX'
{"seq":1,"tid":"TKT-3","ts":"2026-11-01T08:00:00Z","event":"human-approved","data":{"provenance":"policy"}}
OUTBOX
  out=$(_bare "$d" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -c '.score.approvals_by_class' <<<"$out")" = '{"simple":{"tickets":1,"human":0,"policy":1,"unknown":0},"complex":{"tickets":2,"human":1,"policy":2,"unknown":0},"unclassified":{"tickets":0,"human":0,"policy":0,"unknown":0}}' ] &&
    [ "$(jq -r '[.score.rows[] | select(.class == "complex") | .verdict] | unique | join(",")' <<<"$out")" = "confounded" ] &&
    [ "$(jq -r '.tickets[] | select(.tid == "TKT-1") | "\(.approvals.policy) \(.local_actions)"' <<<"$out")" = "1 0" ] &&
    [ "$(jq -r '[.holds[] | select(.tid == "TKT-1")] | length' <<<"$out")" = "0" ] &&
    [ "$(jq -r '.score.confounded_reason' <<<"$out")" = "$CONFOUNDED_REASON" ]
}

test_approvals_by_class_empty_report() {
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state"
  out=$(_bare "$d" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -c '.score.approvals_by_class.complex' <<<"$out")" = '{"tickets":0,"human":0,"policy":0,"unknown":0}' ] &&
    _bare "$d" --log-dir "$d/state" --now "$NOW" | grep -q '^- Approvals recorded, by class: simple 0 by policy, 0 by a person, 0 unknown, 0 ticket(s); '
}

# ── Human actions and merges ─────────────────────────────────────────────────

test_ticket_summary_actions() {
  [ "$(_q '.tickets | map(.tid) | join(",")')" = "TKT-1,TKT-2,TKT-3,TKT-4,TKT-5,TKT-6,TKT-7,TKT-8,TKT-9,TKT-10,TKT-11,TKT-12" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-1") | "\(.approvals.human) \(.approvers | join(",")) \(.tracker_actions) \(.comment_words) \(.wait_seconds)"')" = "1 Pat Example 2 37 12600" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-2") | "\(.approvals.human) \(.approvals.policy) \(.regression_acks) \(.tracker_actions) \(.local_actions)"')" = "0 1 1 null 1" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-5") | "\(.approvals.human) \(.rejections) \(.local_actions)"')" = "1 1 2" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-8") | "\(.approvals.human) \(.hold_answers) \(.local_actions)"')" = "2 1 3" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-3") | "\(.approvals.unknown) \(.approvers | length)"')" = "1 0" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-6") | .approvers | join(",")')" = "Sam Sample" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-6") | .last_approval | "\(.provenance) \(.at) \(.by)"')" = "human 2026-11-23T09:30:00Z Sam Sample" ]
}

test_merge_is_pipeline_only_when_the_run_merged() {
  [ "$(_q '.tickets[] | select(.tid == "TKT-1") | .merge | "\(.by) \(.merged_by)"')" = "pipeline acme-bot" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-2") | .merge | "\(.by) \(.merged_by) \(.merged_at)"')" = "person pat-example 2026-11-21T16:00:00Z" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-3") | .merge | "\(.by) \(.merged_by)"')" = "person null" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-5") | .merge')" = "null" ]
}

# ── Tolerance ────────────────────────────────────────────────────────────────

test_malformed_lines_are_skipped_and_counted() {
  # TKT-9: one bad log line, a torn outbox line, a non-object outbox line, an
  # event with no usable timestamp; runs.jsonl: one torn line.
  [ "$(_q '.warnings.malformed_lines')" = "5" ] &&
    [ "$(_q '[.holds[] | select(.tid == "TKT-9")] | length')" = "1" ] &&
    [ "$(_hold TKT-9 0 '.wait_seconds')" = "600" ]
}

test_missing_and_torn_manifests_do_not_drop_a_ticket() {
  # TKT-7 and TKT-12 have none, TKT-9's does not parse.
  [ "$(_q '.warnings.tickets_without_manifest')" = "3" ] &&
    [ "$(_q '.tickets[] | select(.tid == "TKT-9") | .last_approval')" = "null" ]
}

test_runs_without_a_repos_root() {
  local out
  out=$(_bare "$FX/repos" --json --log-dir "$FX/state" --now "$NOW")
  [ "$(jq -r '.repos_root' <<<"$out")" = "null" ] &&
    [ "$(jq -r '.totals.holds' <<<"$out")" = "16" ] &&
    [ "$(jq -r '.warnings.tickets_without_manifest' <<<"$out")" = "12" ]
}

test_files_that_are_not_tickets_are_ignored() {
  [ -f "$FX/state/fleetd-pipeline.log" ] && [ "$(_q '.totals.tickets')" = "12" ]
}

test_timestamps_with_fractions_and_offsets() {
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state"
  cat >"$d/state/TKT-1-outbox.jsonl" <<'EOF'
{"seq":1,"tid":"TKT-1","ts":"2026-11-20T10:00:00.250Z","event":"gate-held","data":null}
{"seq":2,"tid":"TKT-1","ts":"2026-11-20T10:10:00+00:00","event":"gate-released","data":{"provenance":"human"}}
EOF
  out=$(_bare "$d" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -r '.holds[0] | "\(.wait_seconds) \(.reason)"' <<<"$out")" = "600 null" ]
}

# ── Limits, JSON, exit codes, read-only (spec: states its limits) ────────────

test_limits_section() {
  local out
  out=$(_report)
  grep -q '^## Limits$' <<<"$out" &&
    grep -q 'wall-clock time' <<<"$out" &&
    grep -q 'typed into notes.md' <<<"$out" &&
    grep -q 'typed into a running session' <<<"$out" &&
    grep -q 'before `merged_by` existed' <<<"$out" &&
    [ "$(_q '.limits | length')" = "10" ]
}

test_markdown_sections_in_order() {
  local heads
  heads=$(_report | grep '^#' | tr '\n' ';')
  [ "$heads" = "# Human cost report;## Wait per gate kind;## Holds;## Human actions per ticket;## Complexity class versus outcome, by source;## Limits;## Data quality;" ]
}

test_json_is_one_object_with_the_same_numbers() {
  local md
  [ "$(_json | jq -s 'length')" = "1" ] || return 1
  [ "$(_q 'keys | join(",")')" = "gates,generated_at,holds,limits,log_dir,repos_root,score,tickets,totals,warnings" ] || return 1
  md=$(_report)
  grep -q '^- Tickets: 12; holds: 16 (14 closed, 1 still held, 1 cancelled)$' <<<"$md" &&
    grep -q '^- Total wait on closed holds: 36 h 54 min (wall-clock)$' <<<"$md" &&
    grep -q '^- Holds where the person changed something: 6 of 14 (42.9%)$' <<<"$md" &&
    [ "$(grep -c '^| TKT-' <<<"$md")" = "$(($(_q '.holds | length') + $(_q '.tickets | length')))" ]
}

test_empty_project_is_an_empty_report_exit_0() {
  local d out rc=0
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state"
  out=$(_bare "$d" --log-dir "$d/state" --now "$NOW") || rc=$?
  [ "$rc" -eq 0 ] && grep -q '^- Tickets: 0; holds: 0' <<<"$out" &&
    grep -q '^No holds recorded.$' <<<"$out" && grep -q '^## Limits$' <<<"$out" || return 1
  out=$(_bare "$d" --json --log-dir "$d/state" --now "$NOW") || rc=$?
  [ "$rc" -eq 0 ] && [ "$(jq -r '"\(.totals.tickets) \(.holds | length) \(.gates | length) \(.score.rows | length) \(.totals.changed_share_pct)"' <<<"$out")" = "0 0 0 0 null" ] || return 1
  # A log dir that does not exist yet is the same empty project.
  out=$(_bare "$d" --json --log-dir "$d/not-there" --now "$NOW") || rc=$?
  [ "$rc" -eq 0 ] && [ "$(jq -r '.totals.tickets' <<<"$out")" = "0" ]
}

test_usage_errors_exit_2() {
  local d rc
  d=$(_mktemp_test_dir)
  rc=0
  _bare "$d" --bogus >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  _bare "$d" --log-dir >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  _bare "$d" --log-dir "$d" --now yesterday >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  _bare "$d" --log-dir "$d" --tickets-root "$d/none" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || return 1
  rc=0
  _bare "$d" stray-word >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] && [ -z "$(_bare "$d" --bogus 2>/dev/null)" ]
}

test_help_exits_0() {
  local d out
  d=$(_mktemp_test_dir)
  out=$(_bare "$d" --help)
  grep -q -- '--json' <<<"$out" && grep -q -- '--log-dir DIR' <<<"$out" &&
    [ "$(head -1 <<<"$out")" = "Usage (from the tickets root, where ./CLAUDE.md declares REPOS_ROOT):" ] &&
    [ "$(tail -1 <<<"$out")" = "  4  jq is not installed" ]
}

test_unresolvable_log_dir_exits_3() {
  local d rc=0 err
  d=$(_mktemp_test_dir)
  err=$(_bare "$d" --json 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 3 ] && grep -q 'log dir unresolvable' <<<"$err" && [ -z "$(ls -A "$d")" ]
}

test_log_dir_from_the_anchor_and_repos_root_from_claude_md() {
  # The way it runs on a tickets host: cwd = tickets root, ./CLAUDE.md names
  # REPOS_ROOT, $REPOS_ROOT/.ticket-auto/log-dir names the log dir.
  local d out before after
  d=$(_mktemp_test_dir)
  cp -R "$FX/repos" "$d/repos"
  cp -R "$FX/tickets" "$d/tickets"
  cp -R "$FX/state" "$d/state"
  printf '%s\n' "$d/state" >"$d/repos/.ticket-auto/log-dir"
  printf '# Project\n\n`REPOS_ROOT` = `%s`\n' "$d/repos" >"$d/tickets/CLAUDE.md"
  before=$(_tree_digest "$d")
  out=$(_bare "$d/tickets" --json --now "$NOW")
  after=$(_tree_digest "$d")
  [ "$before" = "$after" ] || return 1
  [ "$(jq -r '.log_dir' <<<"$out")" = "$d/state" ] &&
    [ "$(jq -r '.repos_root' <<<"$out")" = "$d/repos" ] &&
    [ "$(jq -cS 'del(.log_dir, .repos_root)' <<<"$out")" = "$(_json | jq -cS 'del(.log_dir, .repos_root)')" ]
}

test_log_dir_from_env_and_legacy_logs() {
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/logs"
  cp "$FX/state/TKT-1-outbox.jsonl" "$d/logs/"
  out=$(cd "$d" && env -u REPOS_ROOT -u STATE_ROOT_STRICT FLEET_PIPELINE_LOG_DIR="$FX/state" bash "$REPORT_SH" --json --now "$NOW")
  [ "$(jq -r '.totals.tickets' <<<"$out")" = "12" ] || return 1
  # A relative FLEET_PIPELINE_LOG_DIR carries no intent (log-dir.sh); ./logs is the legacy fallback.
  out=$(cd "$d" && env -u REPOS_ROOT -u STATE_ROOT_STRICT FLEET_PIPELINE_LOG_DIR="elsewhere" bash "$REPORT_SH" --json --now "$NOW" 2>/dev/null)
  [ "$(jq -r '"\(.totals.tickets) \(.log_dir)"' <<<"$out")" = "1 ./logs" ]
}

test_read_only() {
  # No file under the fixture tree changes and none is created, in either
  # mode, with the tree as cwd, log dir, REPOS_ROOT and tickets root.
  local d before after
  d=$(_mktemp_test_dir)
  cp -R "$FX/." "$d/"
  before=$(_tree_digest "$d")
  (cd "$d/tickets" && env -u FLEET_PIPELINE_LOG_DIR REPOS_ROOT="$d/repos" bash "$REPORT_SH" --log-dir "$d/state" --now "$NOW" >/dev/null) || return 1
  (cd "$d/tickets" && env -u FLEET_PIPELINE_LOG_DIR REPOS_ROOT="$d/repos" bash "$REPORT_SH" --json --log-dir "$d/state" --now "$NOW" >/dev/null) || return 1
  (cd "$d/state" && env -u FLEET_PIPELINE_LOG_DIR REPOS_ROOT="$d/repos" bash "$REPORT_SH" --log-dir "$d/state" --tickets-root "$d/tickets" >/dev/null) || return 1
  after=$(_tree_digest "$d")
  [ -n "$before" ] && [ "$before" = "$after" ]
}

test_read_only_tree_can_be_reported() {
  # A tree the process cannot write to still reports (it never tries).
  local d rc=0 out
  d=$(_mktemp_test_dir)
  cp -R "$FX/." "$d/"
  chmod -R a-w "$d"
  out=$(_bare "$d/tickets" --json --log-dir "$d/state" --repos-root "$d/repos" --now "$NOW") || rc=$?
  chmod -R u+w "$d"
  [ "$rc" -eq 0 ] && [ "$(jq -r '.totals.holds' <<<"$out")" = "16" ]
}

test_script_has_no_write_or_network_commands() {
  # Static guard beside the checksum tests, over the bash part of the script
  # (the jq program is data): no redirection to a file, no temp file, no
  # file-changing command, no network client, no model call.
  local bash_part
  bash_part=$(sed "/^_HC_PROGRAM='/,/^'\$/d" "$REPORT_SH" | grep -vE '^[[:space:]]*#')
  [ -n "$bash_part" ] || return 1
  if grep -E '[^<>&0-9]>>?[[:space:]]*"?[$/.A-Za-z]' <<<"$bash_part" | grep -vE '>&2|>/dev/null' | grep -q .; then
    return 1
  fi
  if grep -qE '(^|[[:space:];|(])(mktemp|curl|wget|claude|tee|rm|mv|cp|touch|mkdir|ln|chmod|flock)([[:space:]]|$)' <<<"$bash_part"; then
    return 1
  fi
  return 0
}

# ── combined approval (one-approval-action D12) ─────────────────────────────
# fixtures/human-cost-approve/: outboxes only.
#   TKT-21 entry hold, one approve.sh run that also acknowledged one risk
#          version (`via: approve`), then the entry gate's own release
#   TKT-22 a risk met at IMPLEMENT and acknowledged with regression-ack.sh
#   TKT-23 one approval acknowledging two versions, then a later version
#          held at IMPLEMENT and acknowledged with regression-ack.sh
#   TKT-24 a regression hold already open when the approval acknowledged it

FXA="$SCRIPT_DIR/fixtures/human-cost-approve"

_json_a() {
  [ -n "${_JSON_A:-}" ] || _JSON_A=$(cd "$FXA" && env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u STATE_ROOT_STRICT \
    bash "$REPORT_SH" --json --log-dir "$FXA/state" --now "$NOW")
  printf '%s\n' "$_JSON_A"
}
_ticket_a() { _json_a | jq -r --arg t "$1" ".tickets[] | select(.tid == \$t) | $2"; }
_holds_a() { _json_a | jq -r --arg t "$1" "[.holds[] | select(.tid == \$t)] | $2"; }

test_combined_approval_is_one_action_and_no_stray() {
  [ "$(_ticket_a TKT-21 '"\(.approvals.human) \(.regression_acks) \(.local_actions)"')" = "1 0 1" ] &&
    [ "$(_holds_a TKT-21 'map(.gate) | join(",")')" = "entry" ] &&
    [ "$(_holds_a TKT-21 '.[0] | "\(.status) \(.release_source) \(.wait_seconds)"')" = "released gate-released 3900" ] &&
    [ "$(_json_a | jq -r '.warnings.releases_without_hold')" = "0" ]
}

test_combined_approval_of_two_versions_is_still_one_action() {
  [ "$(_ticket_a TKT-23 '"\(.approvals.human) \(.regression_acks) \(.local_actions)"')" = "1 1 2" ] &&
    [ "$(_holds_a TKT-23 'map("\(.gate):\(.status):\(.wait_seconds)") | join(",")')" = "entry:released:1500,regression-risk:released:600" ]
}

test_later_acknowledgement_still_pairs_and_counts() {
  [ "$(_ticket_a TKT-22 '"\(.approvals.human) \(.regression_acks) \(.local_actions)"')" = "0 1 1" ] &&
    [ "$(_holds_a TKT-22 '.[0] | "\(.gate) \(.status) \(.release_source) \(.provenance) \(.wait_seconds)"')" = "regression-risk released gate-released human 1800" ] &&
    [ "$(_json_a | jq -r '.gates[] | select(.gate == "regression-risk") | "\(.holds) \(.closed)"')" = "3 3" ]
}

# The saved stop has no regression-risk row; a hold that did happen is
# closed by the approval's acknowledgement, never left "still held".
test_combined_approval_closes_an_open_regression_hold() {
  [ "$(_ticket_a TKT-24 '"\(.approvals.human) \(.regression_acks) \(.local_actions) \(.still_held)"')" = "1 0 1 0" ] &&
    [ "$(_holds_a TKT-24 'map("\(.gate):\(.status):\(.wait_seconds)") | join(",")')" = "regression-risk:released:2401,entry:released:2100" ] &&
    [ "$(_json_a | jq -r '"\(.totals.still_held) \(.warnings.releases_without_hold)"')" = "0 0" ]
}

# Without the marker the same records count as before: an acknowledgement
# action, and a release with no hold.
test_same_records_without_via_count_as_before() {
  local d out
  d=$(_mktemp_test_dir)
  mkdir -p "$d/state"
  jq -c 'del(.data.via)' "$FXA/state/TKT-21-outbox.jsonl" >"$d/state/TKT-21-outbox.jsonl"
  out=$(cd "$d" && env -u REPOS_ROOT -u FLEET_PIPELINE_LOG_DIR -u STATE_ROOT_STRICT \
    bash "$REPORT_SH" --json --log-dir "$d/state" --now "$NOW")
  [ "$(jq -r '.tickets[0] | "\(.approvals.human) \(.regression_acks) \(.local_actions)"' <<<"$out")" = "1 1 2" ] &&
    [ "$(jq -r '.warnings.releases_without_hold' <<<"$out")" = "1" ]
}

test_fixture_tree_is_synthetic() {
  # Ticket ids are TKT-<n> only.
  ! grep -rhoE '\b[A-Z]{2,5}-[0-9]+\b' "$FX" "$FXA" | grep -vE '^(TKT|INIT)-[0-9]+$' | grep -q .
}

# ── Runner ───────────────────────────────────────────────────────────────────

FILTER="${1:-}"
for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  if [ -n "$FILTER" ] && [[ "$t" != *"$FILTER"* ]]; then
    continue
  fi
  _run "$t" "$t"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
