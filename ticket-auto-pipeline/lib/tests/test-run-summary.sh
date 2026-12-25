#!/usr/bin/env bash
# test-run-summary.sh — unit tests for lib/run-summary.sh
# (Commercial Evidence MVP, Branch B — runs.jsonl `run` event summarizer)
# Usage: bash test-run-summary.sh [test_name_filter]
# -u (nounset) intentionally omitted: Claude Code shell snapshots inject
# ZSH_VERSION references that trigger false-positive "unbound variable"
# errors in this bash version when nounset is active.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$LIB_DIR/run-summary.sh"
source "$LIB_DIR/manifest-write.sh"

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
_setup() { _ws=$(mktemp -d); }
_teardown() { rm -rf "$_ws" 2>/dev/null || true; }

# ── run_summary_window ───────────────────────────────────────────────────────

test_window_isolates_current_run() {
  _setup
  local log="$_ws/CRE-1-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-1-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|VERIFY|verify|fail|FAIL
2026-09-01T00:00:03Z|VERIFY|verify|fail|FAIL
2026-09-01T00:00:04Z|META|outcome|info|held: gate
2026-09-01T02:00:00Z|META|run-id|info|{"run_id":"CRE-1-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T02:00:01Z|VERIFY|verify|fail|FAIL
2026-09-01T02:00:02Z|META|outcome|info|completed: STEP_6
EOF
  local window
  window=$(run_summary_window "$log")
  _teardown
  local n
  n=$(echo "$window" | grep -c '|VERIFY|verify|fail|')
  [ "$n" -eq 1 ] || {
    echo "expected window to contain only the later run's 1 verify-fail, got $n"
    return 1
  }
  echo "$window" | head -1 | grep -q 'CRE-1-b'
}

test_window_falls_back_to_whole_log_without_run_id() {
  _setup
  local log="$_ws/CRE-2-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|VERIFY|verify|fail|FAIL
EOF
  local window
  window=$(run_summary_window "$log")
  _teardown
  grep -q 'schema' <<<"$window"
}

# ── versions passthrough ─────────────────────────────────────────────────────

# run-summary.sh copies the whole META|version object into the run record's
# `versions` field rather than picking fields out of it. That is the reason the
# skill fingerprints reach runs.jsonl with no change to this file, so it is
# worth an explicit assertion: if someone ever narrows the copy to a field list,
# this fails instead of the fingerprints silently disappearing downstream.
test_json_versions_carries_skill_fingerprints_verbatim() {
  _setup
  local log="$_ws/CRE-20-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-20-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|version|info|{"ticket_auto":"0.42.0","fleet":null,"cc":"1.0.0","model_default":null,"skills":{"ticket-implement":{"sha256":"aaa111","manifest_n":6},"ticket-verify":{"sha256":"unresolved","manifest_n":8,"missing":["lib:skill-preamble-auto.md"]}},"skills_unresolved":1}
2026-09-01T00:00:03Z|META|outcome|info|completed: STEP_6
EOF
  local json log_skills rec_skills
  json=$(run_summary_json CRE-20 "$log" 0)

  log_skills=$(grep '|META|version|info|' "$log" | cut -d'|' -f5- | jq -cS '.skills')
  rec_skills=$(echo "$json" | jq -cS '.versions.skills')
  _teardown

  [ "$log_skills" = "$rec_skills" ] || {
    echo "versions.skills does not match the log line's skills object"
    echo "  log:    $log_skills"
    echo "  record: $rec_skills"
    return 1
  }
  [ "$(echo "$json" | jq -r '.versions.skills_unresolved')" = "1" ] || {
    echo "skills_unresolved did not survive the copy"
    return 1
  }
  # The `missing` array is part of the object and must not be projected away.
  [ "$(echo "$json" | jq -r '.versions.skills["ticket-verify"].missing[0]')" = "lib:skill-preamble-auto.md" ]
}

# Two runs whose ticket-implement fingerprint differs must be separable by a
# plain jq group-by — the whole point of carrying the field.
test_json_versions_groupable_by_skill_revision() {
  _setup
  local log_a="$_ws/CRE-21-pipeline.log" log_b="$_ws/CRE-22-pipeline.log" runs="$_ws/runs.jsonl" n
  cat >"$log_a" <<'EOF'
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-21-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|version|info|{"ticket_auto":"0.42.0","skills":{"ticket-implement":{"sha256":"aaa111","manifest_n":6}},"skills_unresolved":0}
2026-09-01T00:00:03Z|META|outcome|info|completed: STEP_6
EOF
  cat >"$log_b" <<'EOF'
2026-09-01T01:00:01Z|META|run-id|info|{"run_id":"CRE-22-a","gen":null,"trigger":"manual","pid":2}
2026-09-01T01:00:02Z|META|version|info|{"ticket_auto":"0.42.0","skills":{"ticket-implement":{"sha256":"bbb222","manifest_n":6}},"skills_unresolved":0}
2026-09-01T01:00:03Z|META|outcome|info|completed: STEP_6
EOF
  runs_append "$runs" "$(run_summary_json CRE-21 "$log_a" 0)"
  runs_append "$runs" "$(run_summary_json CRE-22 "$log_b" 0)"

  n=$(jq -s '[.[] | select(.kind == "run")]
             | group_by(.versions.skills["ticket-implement"].sha256)
             | length' "$runs")
  _teardown

  [ "$n" = "2" ] || {
    echo "expected 2 fingerprint cohorts, got $n"
    return 1
  }
}

# ── run_summary_json: window isolation of counters ──────────────────────────

test_json_verify_attempts_counts_only_later_run() {
  _setup
  local log="$_ws/CRE-3-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-3-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|VERIFY|verify|fail|FAIL
2026-09-01T00:00:03Z|VERIFY|verify|fail|FAIL
2026-09-01T00:00:04Z|META|outcome|info|held: gate
2026-09-01T02:00:00Z|META|run-id|info|{"run_id":"CRE-3-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T02:00:01Z|VERIFY|verify|fail|FAIL
2026-09-01T02:00:02Z|META|outcome|info|completed: STEP_6
EOF
  local json attempts
  json=$(run_summary_json "CRE-3" "$log" 0)
  attempts=$(echo "$json" | jq -r '.verify_attempts')
  _teardown
  [ "$attempts" = "1" ] || {
    echo "expected verify_attempts=1 for the resumed run, got $attempts"
    return 1
  }
}

test_json_resumed_after_hold_ms() {
  _setup
  local log="$_ws/CRE-4-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-4-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:04Z|META|outcome|info|held: gate
2026-09-01T00:01:04Z|META|run-id|info|{"run_id":"CRE-4-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T00:01:05Z|META|outcome|info|completed: STEP_6
EOF
  local json held resumed_ms
  json=$(run_summary_json "CRE-4" "$log" 0)
  held=$(echo "$json" | jq -r '.gate_held_at')
  resumed_ms=$(echo "$json" | jq -r '.resumed_after_hold_ms')
  _teardown
  [ "$held" = "2026-09-01T00:00:04Z" ] || {
    echo "expected gate_held_at=2026-09-01T00:00:04Z, got $held"
    return 1
  }
  [ "$resumed_ms" = "60000" ] || {
    echo "expected resumed_after_hold_ms=60000, got $resumed_ms"
    return 1
  }
}

test_json_resumed_after_human_hold_ms() {
  # Regression pin (human-hold-protocol task 3.3): the gate_held_at /
  # resumed_after_hold_ms bridge matches the `held:` PREFIX, not the exact
  # string `held: gate` — verified at run-summary.sh:110 that it already
  # does. This is a pin against a future accidental tightening to an exact
  # match, not a fix.
  _setup
  local log="$_ws/CRE-12-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-12-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:04Z|META|outcome|info|held: human
2026-09-01T00:01:04Z|META|run-id|info|{"run_id":"CRE-12-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T00:01:05Z|META|outcome|info|completed: STEP_6
EOF
  local json held resumed_ms
  json=$(run_summary_json "CRE-12" "$log" 0)
  held=$(echo "$json" | jq -r '.gate_held_at')
  resumed_ms=$(echo "$json" | jq -r '.resumed_after_hold_ms')
  _teardown
  [ "$held" = "2026-09-01T00:00:04Z" ] || {
    echo "expected gate_held_at=2026-09-01T00:00:04Z, got $held"
    return 1
  }
  [ "$resumed_ms" = "60000" ] || {
    echo "expected resumed_after_hold_ms=60000, got $resumed_ms"
    return 1
  }
}

test_json_human_hold_requested_true_with_parse_status() {
  _setup
  local log="$_ws/CRE-13-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-13-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|human-hold|waiting|{"schema_version":1,"phase":"APPRAISE","reason":"SCOPE_UNDEFINED","blocks":"notes.md#AC-2","supersedes":"","questions":[{"id":1,"text":"which archive?"}],"parse_status":"ok","parse_error":""}
2026-09-01T00:00:03Z|META|outcome|info|held: human
EOF
  local json requested status
  json=$(run_summary_json "CRE-13" "$log" 0)
  requested=$(echo "$json" | jq -r '.human_hold_requested')
  status=$(echo "$json" | jq -r '.human_hold_parse_status')
  _teardown
  [ "$requested" = "true" ] || {
    echo "expected human_hold_requested=true, got $requested"
    return 1
  }
  [ "$status" = "ok" ] || {
    echo "expected human_hold_parse_status=ok, got $status"
    return 1
  }
}

test_json_human_hold_requested_false_when_absent() {
  _setup
  local log="$_ws/CRE-14-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-14-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|outcome|info|completed: STEP_6
EOF
  local json requested status
  json=$(run_summary_json "CRE-14" "$log" 0)
  requested=$(echo "$json" | jq -r '.human_hold_requested')
  status=$(echo "$json" | jq -r '.human_hold_parse_status')
  _teardown
  [ "$requested" = "false" ] && [ "$status" = "null" ]
}

test_json_human_hold_requested_scoped_to_current_run_window() {
  # A human-hold record from a PREVIOUS run must not leak into a later
  # run's own event — matches verify_attempts' window isolation.
  _setup
  local log="$_ws/CRE-15-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-15-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|human-hold|waiting|{"schema_version":1,"phase":"APPRAISE","reason":"SCOPE_UNDEFINED","blocks":"notes.md#AC-2","supersedes":"","questions":[{"id":1,"text":"x?"}],"parse_status":"ok","parse_error":""}
2026-09-01T00:00:03Z|META|outcome|info|held: human
2026-09-01T02:00:00Z|META|run-id|info|{"run_id":"CRE-15-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T02:00:01Z|META|outcome|info|completed: STEP_6
EOF
  local json requested
  json=$(run_summary_json "CRE-15" "$log" 0)
  requested=$(echo "$json" | jq -r '.human_hold_requested')
  _teardown
  [ "$requested" = "false" ] || {
    echo "expected human_hold_requested=false for the later, unrelated run, got $requested"
    return 1
  }
}

test_json_human_hold_invalid_parse_status_carried() {
  _setup
  local log="$_ws/CRE-16-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-16-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|human-hold|waiting|{"schema_version":1,"phase":"APPRAISE","reason":"","blocks":"","supersedes":"","questions":[],"parse_status":"invalid","parse_error":"missing required field: REASON"}
2026-09-01T00:00:03Z|META|outcome|info|completed: STEP_6
EOF
  local json status
  json=$(run_summary_json "CRE-16" "$log" 0)
  status=$(echo "$json" | jq -r '.human_hold_parse_status')
  _teardown
  [ "$status" = "invalid" ]
}

test_json_pr_created_beats_checkout_pr() {
  _setup
  local log="$_ws/CRE-5-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-5-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|PR-REVIEW|checkout-pr|done|99
2026-09-01T00:00:03Z|META|pr-created|info|{"pr":42,"url":"https://github.com/acme/repo/pull/42","repo":"acme/repo"}
2026-09-01T00:00:04Z|META|outcome|info|completed: STEP_6
EOF
  local json pr_num pr_repo
  json=$(run_summary_json "CRE-5" "$log" 0)
  pr_num=$(echo "$json" | jq -r '.pr.pr')
  pr_repo=$(echo "$json" | jq -r '.pr.repo')
  _teardown
  [ "$pr_num" = "42" ] && [ "$pr_repo" = "acme/repo" ] || {
    echo "expected pr-created (42, acme/repo) to win over checkout-pr (99), got ($pr_num, $pr_repo)"
    return 1
  }
}

# GitHub #412: merge-poll can only poll a PR whose repo the run event names.
# A resumed run that re-entered PR-REVIEW without re-running VERIFY has only
# checkout-pr in its window — the repo comes from the earlier pr-created.
test_json_checkout_pr_borrows_repo_from_earlier_pr_created() {
  _setup
  local log="$_ws/CRE-7-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-7-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|pr-created|info|{"pr":42,"url":"https://github.com/acme/repo/pull/42","repo":"acme/repo"}
2026-09-01T00:00:03Z|META|run-id|info|{"run_id":"CRE-7-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T00:00:04Z|PR-REVIEW|checkout-pr|done|42
2026-09-01T00:00:05Z|META|outcome|info|completed: STEP_6
EOF
  local json
  json=$(run_summary_json "CRE-7" "$log" 0)
  _teardown
  echo "$json" | jq -e '.pr.pr == 42 and .pr.repo == "acme/repo"' >/dev/null || {
    echo "expected pr 42 with repo acme/repo, got $(echo "$json" | jq -c '.pr')"
    return 1
  }
}

# A run whose window names no PR still owns the PR an earlier, never-
# completed run of the same ticket opened (crash after PR-REVIEW, resumed at
# MAINTENANCE) — otherwise merge-poll never polls it and dependents stay
# blocked forever.
test_json_inherits_pr_from_unfinished_earlier_run() {
  _setup
  local log="$_ws/CRE-8-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-8-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|pr-created|info|{"pr":43,"url":"https://github.com/acme/repo/pull/43","repo":"acme/repo"}
2026-09-01T00:00:03Z|PR-REVIEW|merge-decision|done|skipped: pipeline autonomy=manual requires human merge
2026-09-01T00:00:04Z|META|run-id|info|{"run_id":"CRE-8-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T00:00:05Z|MAINTENANCE|document|done|ok
2026-09-01T00:00:06Z|META|outcome|info|completed: STEP_6
EOF
  local json
  json=$(run_summary_json "CRE-8" "$log" 0)
  _teardown
  echo "$json" | jq -e '.pr.pr == 43 and .pr.repo == "acme/repo"' >/dev/null || {
    echo "expected inherited pr 43, got $(echo "$json" | jq -c '.pr')"
    return 1
  }
}

# ...but a PR that already belonged to an earlier COMPLETED run is not
# re-attributed to a later no-PR run.
test_json_does_not_inherit_pr_from_completed_earlier_run() {
  _setup
  local log="$_ws/CRE-9-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-9-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|pr-created|info|{"pr":44,"url":"https://github.com/acme/repo/pull/44","repo":"acme/repo"}
2026-09-01T00:00:03Z|META|outcome|info|completed: STEP_6
2026-09-01T00:00:04Z|META|run-id|info|{"run_id":"CRE-9-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T00:00:06Z|META|outcome|info|completed: STEP_6
EOF
  local json
  json=$(run_summary_json "CRE-9" "$log" 0)
  _teardown
  echo "$json" | jq -e '.pr == null' >/dev/null || {
    echo "expected pr null, got $(echo "$json" | jq -c '.pr')"
    return 1
  }
}

test_json_token_split_summed_across_phases() {
  _setup
  local log="$_ws/CRE-6-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-6-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|tokens|info|IMPLEMENT:100/50/10|elapsed_ms=1000
2026-09-01T00:00:03Z|META|cache-tokens|info|IMPLEMENT:8/2
2026-09-01T00:00:04Z|META|tokens|info|VERIFY:20/5/1|elapsed_ms=500
2026-09-01T00:00:05Z|META|cache-tokens|info|VERIFY:1/0
2026-09-01T00:00:06Z|META|outcome|info|completed: STEP_6
EOF
  local json
  json=$(run_summary_json "CRE-6" "$log" 0)
  _teardown
  echo "$json" | jq -e '
    .tokens.in == 120 and .tokens.out == 55 and .tokens.cache == 11
    and .tokens.cache_read == 9 and .tokens.cache_write == 2
    and .phase_elapsed_ms.IMPLEMENT == 1000 and .phase_elapsed_ms.VERIFY == 500
  ' >/dev/null
}

# A phase that ran more than once (a verify retry) has one token line per
# spawn. Its elapsed time is the sum, like the tokens of the same lines; a
# line with no elapsed time adds none.
test_json_phase_elapsed_summed_across_spawns() {
  _setup
  local log="$_ws/CRE-6-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-6-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|tokens|info|IMPLEMENT:100/50/10|elapsed_ms=1000
2026-09-01T00:00:03Z|META|tokens|info|VERIFY:20/5/1|elapsed_ms=100
2026-09-01T00:00:04Z|META|tokens|info|VERIFY:3/1/0
2026-09-01T00:00:05Z|META|tokens|info|VERIFY:20/5/1|elapsed_ms=50
2026-09-01T00:00:06Z|META|outcome|info|completed: STEP_6
EOF
  local json
  json=$(run_summary_json "CRE-6" "$log" 0)
  _teardown
  echo "$json" | jq -e '
    .tokens.in == 143 and .phase_elapsed_ms.VERIFY == 150
    and .phase_elapsed_ms.IMPLEMENT == 1000
  ' >/dev/null || {
    echo "expected VERIFY 150, got $(echo "$json" | jq -c '.phase_elapsed_ms')"
    return 1
  }
}

# auto-mode-no-complexity-hold D1: the run record's autonomy is the effective
# mode (the strictest META|autonomy line, lib/autonomy.sh), the one the gates
# used; never the last line. No line at all stays null.
_autonomy_of() { # <mode>... — the run record's autonomy for a log with these lines
  _setup
  local log="$_ws/CRE-9-pipeline.log" m json
  echo '2026-09-01T00:00:00Z|META|schema|info|1' >"$log"
  for m in "$@"; do
    printf '2026-09-01T00:00:01Z|META|autonomy|info|%s\n' "$m" >>"$log"
  done
  echo '2026-09-01T00:00:02Z|META|outcome|info|completed: STEP_6' >>"$log"
  json=$(run_summary_json "CRE-9" "$log" 0)
  _teardown
  jq -r '.autonomy | if . == null then "null" else . end' <<<"$json"
}
test_json_autonomy_is_the_effective_mode() {
  local got
  got="$(_autonomy_of auto)|$(_autonomy_of semi-auto)|$(_autonomy_of manual)"
  [ "$got" = "auto|semi-auto|manual" ] || {
    echo "single line: got $got"
    return 1
  }
  got="$(_autonomy_of semi-auto auto)|$(_autonomy_of manual auto)|$(_autonomy_of auto semi-auto)|$(_autonomy_of auto manual)"
  [ "$got" = "semi-auto|manual|semi-auto|manual" ] || {
    echo "strictest line wins: got $got"
    return 1
  }
  got="$(_autonomy_of garbage)|$(_autonomy_of auto 'auto|x')"
  [ "$got" = "manual|manual" ] || {
    echo "unknown value reads as manual: got $got"
    return 1
  }
}
test_json_autonomy_null_without_a_line() {
  local got
  got=$(_autonomy_of)
  [ "$got" = "null" ] || {
    echo "no META|autonomy line: expected null, got $got"
    return 1
  }
}

test_json_empty_window_is_valid_json_with_zero_counters() {
  _setup
  local log="$_ws/CRE-7-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-7-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|outcome|info|completed: STEP_6
EOF
  local json
  json=$(run_summary_json "CRE-7" "$log" 0)
  _teardown
  echo "$json" | jq -e '
    .verify_attempts == 0 and .review_iterations == 0 and .fix_rounds == 0
    and .reconcile_cycles == 0 and .readiness_stops == 0 and .gate_stops == []
    and .pr == null and .tokens.in == 0
  ' >/dev/null
}

test_json_reconcile_cycles_counts_each_cycle_once() {
  # Agent line + router echo per cycle, split by a META line (defeats
  # spawn_agent_post's last-line dup guard) — same rule as detect-resume.sh.
  _setup
  local log="$_ws/RS-8-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"RS-8-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|GATE|reconcile|done|cycle#1|held: open
2026-09-01T00:00:03Z|META|tokens|info|GATE:1/2/3/4
2026-09-01T00:00:04Z|GATE|reconcile|done|cycle#1 held: open
2026-09-01T00:00:05Z|GATE|reconcile|done|cycle#2|held: still
2026-09-01T00:00:06Z|META|tokens|info|GATE:1/2/3/4
2026-09-01T00:00:07Z|GATE|reconcile|done|cycle#2 held: still
EOF
  local json
  json=$(run_summary_json "RS-8" "$log" 0)
  _teardown
  echo "$json" | jq -e '.reconcile_cycles == 2' >/dev/null
}

# human-cost-evidence D4/D5: the new log lines change no run counter. An
# `amended #N` line is not a reconcile cycle, a `clean — answers recorded`
# line is not one either, and META|complexity-axes leaves `complexity` alone.
test_json_new_evidence_lines_change_no_counter() {
  _setup
  local log="$_ws/RS-30-pipeline.log" base with
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"RS-30-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|complexity|info|complex
2026-09-01T00:00:03Z|GATE|reconcile|done|cycle#1 held: open
2026-09-01T00:00:09Z|GATE|reconcile|done|clean
EOF
  base=$(run_summary_json "RS-30" "$log" 0 | jq -cS 'del(.observed_at)')
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"RS-30-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|complexity|info|complex
2026-09-01T00:00:02Z|META|complexity-axes|info|{"class":"complex","sweep":2,"blast":3,"axes":[{"name":"multi-service","weight":2},{"name":"blast-radius","weight":3}],"source":"blast-escalation"}
2026-09-01T00:00:03Z|GATE|reconcile|done|cycle#1 held: open
2026-09-01T00:00:08Z|GATE|reconcile|info|amended #2
2026-09-01T00:00:09Z|GATE|reconcile|done|clean — answers recorded
EOF
  with=$(run_summary_json "RS-30" "$log" 0 | jq -cS 'del(.observed_at)')
  _teardown
  [ -n "$base" ] && [ "$base" = "$with" ] &&
    echo "$with" | jq -e '.reconcile_cycles == 1 and .complexity == "complex"' >/dev/null
}

# human-cost-evidence D6: the human and merge records in their new shapes go
# through runs_append like any other, and a reader that selects named fields
# of an old merge record still reads a new one.
test_runs_append_accepts_new_human_and_merge_shapes() {
  _setup
  local runs="$_ws/runs.jsonl"
  runs_append "$runs" '{"kind":"human","tid":"RS-31","run_id":"RS-31-a","approved_by":"Pat Example","approved_at":"2026-09-01T00:00:05Z","approval_provenance":"human","approval_state":"cleared","human_actions":null,"comment_words":null,"observed_at":"2026-09-01T00:10:00Z"}'
  runs_append "$runs" '{"kind":"merge","tid":"RS-31","pr":7,"repo":"acme/repo","state":"merged","merged_at":"2026-09-01T00:20:00Z","merge_sha":"abc123","base":"develop","merged_by":"pat-example","observed_at":"2026-09-01T00:20:05Z"}'
  local n old
  n=$(jq -s 'length' "$runs")
  old=$(jq -c 'select(.kind == "merge") | [.tid, .pr, .state, .merged_at, .base]' "$runs")
  _teardown
  [ "$n" -eq 2 ] && [ "$old" = '["RS-31",7,"merged","2026-09-01T00:20:00Z","develop"]' ]
}

# ── readiness_stops (readiness-as-evidence, dor-readiness-gate-foundation §9) ──

test_json_readiness_stops_counts_gate_stop_codes_and_plan_missing_line() {
  # Same two-part match as exit-path.sh's `readiness` failure class: a
  # gate-stop code prefix and a plan-missing entry-gate hold line, both
  # counted here across one run's window.
  _setup
  local log="$_ws/CRE-17-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-17-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|GATE|gate|fail|held: plan missing 2/5 verification prerequisites (mode=browser)
2026-09-01T00:00:03Z|META|outcome|info|held: gate
2026-09-01T02:00:00Z|META|run-id|info|{"run_id":"CRE-17-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T02:00:01Z|META|gate-stop|fail|TICKET_NOT_READY
2026-09-01T02:00:02Z|META|outcome|info|stopped: gate-stop TICKET_NOT_READY
EOF
  local json count
  json=$(run_summary_json "CRE-17" "$log" 1)
  count=$(echo "$json" | jq -r '.readiness_stops')
  _teardown
  [ "$count" -eq 1 ] || {
    echo "expected readiness_stops=1 scoped to the later run's window (the plan-missing hold belongs to the earlier run), got $count"
    return 1
  }
}

test_json_readiness_stops_zero_on_a_run_with_no_readiness_evidence() {
  _setup
  local log="$_ws/CRE-18-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-18-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|gate-stop|fail|VERIFY_EXHAUSTED
2026-09-01T00:00:03Z|META|outcome|info|stopped: gate-stop VERIFY_EXHAUSTED
EOF
  local json count
  json=$(run_summary_json "CRE-18" "$log" 1)
  count=$(echo "$json" | jq -r '.readiness_stops')
  _teardown
  [ "$count" -eq 0 ]
}

# ── dor_quality_score (dor-quality-score, task 8.7) ──────────────────────────

test_json_dor_quality_score_present() {
  _setup
  export REPOS_ROOT="$_ws/repos-root"
  write_ticket_manifest "CRE-19" "INIT-1" "feature" '[]'
  set_ticket_readiness "CRE-19" "ready" '[]' '[]' '{"score": 72}'
  local log="$_ws/CRE-19-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-19-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|outcome|info|completed: STEP_6
EOF
  local json
  json=$(run_summary_json "CRE-19" "$log" 0)
  unset REPOS_ROOT
  _teardown
  [ "$(echo "$json" | jq -r '.dor_quality_score')" = "72" ] || {
    echo "expected dor_quality_score=72, got $(echo "$json" | jq -c '.dor_quality_score')"
    return 1
  }
}

test_json_dor_quality_score_null_without_manifest_score() {
  _setup
  export REPOS_ROOT="$_ws/repos-root"
  write_ticket_manifest "CRE-20" "INIT-1" "feature" '[]'
  set_ticket_readiness "CRE-20" "ready" '[]' '[]'
  local log="$_ws/CRE-20-pipeline.log"
  cat >"$log" <<'EOF'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"CRE-20-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:00:02Z|META|outcome|info|completed: STEP_6
EOF
  local json
  json=$(run_summary_json "CRE-20" "$log" 0)
  unset REPOS_ROOT
  _teardown
  [ "$(echo "$json" | jq -r '.dor_quality_score')" = "null" ] || {
    echo "expected dor_quality_score=null for a manifest with no ready.score, got $(echo "$json" | jq -c '.dor_quality_score')"
    return 1
  }
}

test_json_detect_resume_not_sourced() {
  # run-summary.sh must never source detect-resume.sh (zombie-synthesis
  # side effects). Grep the source, not behaviour — a reliable static check.
  ! grep -q 'source.*detect-resume' "$LIB_DIR/run-summary.sh"
}

# ── runs_append ────────────────────────────────────────────────────────────────

test_runs_append_concurrent_writers_all_valid() {
  _setup
  local runs="$_ws/runs.jsonl"
  local i
  for i in $(seq 1 12); do
    (runs_append "$runs" "{\"kind\":\"run\",\"n\":$i}") &
  done
  wait
  local total bad
  total=$(wc -l <"$runs" 2>/dev/null || echo 0)
  bad=0
  while IFS= read -r line; do
    echo "$line" | jq -e . >/dev/null 2>&1 || bad=$((bad + 1))
  done <"$runs"
  _teardown
  [ "$total" -eq 12 ] && [ "$bad" -eq 0 ]
}

# A caller's own stderr outlives runs_append: the lock-file open must not
# redirect the calling shell's stderr to /dev/null (pipeline-finalize.sh and
# merge-poll.sh print their messages after it).
test_runs_append_keeps_the_callers_stderr() {
  _setup
  local runs="$_ws/runs.jsonl" err
  err=$(
    bash -c 'source "$1"; runs_append "$2" "{\"kind\":\"run\"}"; echo "after-append" >&2' \
      _ "$LIB_DIR/run-summary.sh" "$runs" 2>&1 >/dev/null
  )
  local n
  n=$(wc -l <"$runs")
  _teardown
  [ "$err" = after-append ] && [ "$n" -eq 1 ]
}

# ── review_notes / review_rule (review-finding-rule) ────────────────────────
# One case per scenario of "Each review leaves evidence of its severity rule".

_review_sev_log() { # <log> <extra lines...> — a one-run log with those lines
  local log="$1"
  shift
  {
    echo '2026-09-01T00:00:00Z|META|schema|info|1'
    echo '2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"RS-40-a","gen":null,"trigger":"manual","pid":1}'
    [ "$#" -eq 0 ] || printf '%s\n' "$@"
    echo '2026-09-01T00:09:00Z|META|outcome|info|completed: STEP_6'
  } >"$log"
}

test_json_review_rule_and_notes_from_severity_line() {
  _setup
  local log="$_ws/RS-40-pipeline.log" json
  _review_sev_log "$log" \
    '2026-09-01T00:05:00Z|META|pr-review-severity|info|{"rule":2,"threshold":"major","met":3,"total":5,"gaps":0,"notes":2,"rows":[{"n":4,"status":"partial","agent":"minor","effective":"minor"},{"n":5,"status":"partial","agent":"nit","effective":"nit"}]}'
  json=$(run_summary_json "RS-40" "$log" 0)
  _teardown
  echo "$json" | jq -e '
    .review_rule == 2 and .review_notes == 2 and .review_iterations == 0
    and (keys_unsorted | index("review_notes")) == (keys_unsorted | index("review_iterations")) + 1
    and (keys_unsorted | index("review_rule")) == (keys_unsorted | index("review_iterations")) + 2
  ' >/dev/null
}

test_json_review_notes_takes_the_last_severity_line() {
  _setup
  local log="$_ws/RS-40-pipeline.log" json
  _review_sev_log "$log" \
    '2026-09-01T00:05:00Z|META|pr-review-severity|info|{"rule":2,"threshold":"major","met":2,"total":5,"gaps":1,"notes":2,"rows":[]}' \
    '2026-09-01T00:05:30Z|PR-REVIEW|pr-review|done|WARN' \
    '2026-09-01T00:08:00Z|META|pr-review-severity|info|{"rule":2,"threshold":"major","met":5,"total":5,"gaps":0,"notes":0,"rows":[]}'
  json=$(run_summary_json "RS-40" "$log" 0)
  _teardown
  echo "$json" | jq -e '.review_notes == 0 and .review_rule == 2 and .review_iterations == 1' >/dev/null
}

test_json_review_rule_null_without_severity_line() {
  _setup
  local log="$_ws/RS-40-pipeline.log" json
  _review_sev_log "$log" '2026-09-01T00:05:30Z|PR-REVIEW|pr-review|done|OK'
  json=$(run_summary_json "RS-40" "$log" 0)
  _teardown
  echo "$json" | jq -e '.review_rule == null and .review_notes == 0 and has("review_rule") and has("review_notes")' >/dev/null
}

test_json_review_severity_line_of_an_earlier_run_is_not_read() {
  _setup
  local log="$_ws/RS-40-pipeline.log" json
  cat >"$log" <<'LOG'
2026-09-01T00:00:00Z|META|schema|info|1
2026-09-01T00:00:01Z|META|run-id|info|{"run_id":"RS-40-a","gen":null,"trigger":"manual","pid":1}
2026-09-01T00:05:00Z|META|pr-review-severity|info|{"rule":2,"threshold":"major","met":3,"total":5,"gaps":0,"notes":2,"rows":[]}
2026-09-01T00:06:00Z|META|outcome|info|held: gate
2026-09-01T02:00:00Z|META|run-id|info|{"run_id":"RS-40-b","gen":null,"trigger":"manual","pid":2}
2026-09-01T02:00:02Z|META|outcome|info|completed: STEP_6
LOG
  json=$(run_summary_json "RS-40" "$log" 0)
  _teardown
  echo "$json" | jq -e '.review_rule == null and .review_notes == 0' >/dev/null
}

test_json_review_severity_line_that_does_not_parse() {
  _setup
  local log="$_ws/RS-40-pipeline.log" json ok=1
  _review_sev_log "$log" '2026-09-01T00:05:00Z|META|pr-review-severity|info|{"rule":2,"notes":'
  json=$(run_summary_json "RS-40" "$log" 0)
  echo "$json" | jq -e '.review_rule == null and .review_notes == 0 and .kind == "run"' >/dev/null || ok=0
  # Values of the wrong type are not copied either.
  _review_sev_log "$log" '2026-09-01T00:05:00Z|META|pr-review-severity|info|{"rule":"two","notes":"many"}'
  json=$(run_summary_json "RS-40" "$log" 0)
  echo "$json" | jq -e '.review_rule == null and .review_notes == 0' >/dev/null || ok=0
  _teardown
  [ "$ok" -eq 1 ]
}

# ═══════════════════════════════════════════════════════════════════════════════
# Dispatcher
# ═══════════════════════════════════════════════════════════════════════════════

FILTER="${1:-}"

for fn in \
  test_window_isolates_current_run \
  test_window_falls_back_to_whole_log_without_run_id \
  test_json_verify_attempts_counts_only_later_run \
  test_json_resumed_after_hold_ms \
  test_json_resumed_after_human_hold_ms \
  test_json_human_hold_requested_true_with_parse_status \
  test_json_human_hold_requested_false_when_absent \
  test_json_human_hold_requested_scoped_to_current_run_window \
  test_json_human_hold_invalid_parse_status_carried \
  test_json_pr_created_beats_checkout_pr \
  test_json_checkout_pr_borrows_repo_from_earlier_pr_created \
  test_json_inherits_pr_from_unfinished_earlier_run \
  test_json_does_not_inherit_pr_from_completed_earlier_run \
  test_json_token_split_summed_across_phases \
  test_json_phase_elapsed_summed_across_spawns \
  test_json_autonomy_is_the_effective_mode \
  test_json_autonomy_null_without_a_line \
  test_json_empty_window_is_valid_json_with_zero_counters \
  test_json_reconcile_cycles_counts_each_cycle_once \
  test_json_new_evidence_lines_change_no_counter \
  test_json_review_rule_and_notes_from_severity_line \
  test_json_review_notes_takes_the_last_severity_line \
  test_json_review_rule_null_without_severity_line \
  test_json_review_severity_line_of_an_earlier_run_is_not_read \
  test_json_review_severity_line_that_does_not_parse \
  test_runs_append_accepts_new_human_and_merge_shapes \
  test_json_readiness_stops_counts_gate_stop_codes_and_plan_missing_line \
  test_json_readiness_stops_zero_on_a_run_with_no_readiness_evidence \
  test_json_detect_resume_not_sourced \
  test_json_versions_carries_skill_fingerprints_verbatim \
  test_json_versions_groupable_by_skill_revision \
  test_json_dor_quality_score_present \
  test_json_dor_quality_score_null_without_manifest_score \
  test_runs_append_concurrent_writers_all_valid \
  test_runs_append_keeps_the_callers_stderr; do
  [ -z "$FILTER" ] || [[ "$fn" == *"$FILTER"* ]] || continue
  _run "$fn" "$fn"
done

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
