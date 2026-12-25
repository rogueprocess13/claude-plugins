#!/usr/bin/env bash
# test-ticket-preamble.sh — tests for lib/ticket-preamble.sh (task 4.10).
#
# The preamble's whole job is establishing an environment nothing else builds,
# so the assertions are about what exists afterwards — env file, schema line,
# branch-context line — and about the two properties fleetd actually depends
# on: re-entry is idempotent, and a recorded branch decision is never
# re-resolved.
#
# Linear is never called: preflight is skipped and branch resolution is
# stubbed, because the interesting behaviour here is the ordering and the
# guards, not the API clients those already have tests for.
# -u (nounset) intentionally omitted — see test-detect-resume.sh.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Scratch files (env.sh, spawn-meta) live in the private dir lib/ticket-tmp.sh
# resolves (GitHub #619); point it at a dir this suite owns.
TICKET_TMP_DIR=$(mktemp -d)
export TICKET_TMP_DIR
# A temp HOME: the preamble reads the plugin install record (requires.tsv
# check, plugin-root.sh), and no test may read the real ~/.claude.
_TP_TEST_HOME=$(mktemp -d)
export HOME="$_TP_TEST_HOME"
unset PLUGIN_ROOT_SELF PLUGIN_ROOT_FILE
trap 'rm -rf "$TICKET_TMP_DIR" "$_TP_TEST_HOME"' EXIT
PREAMBLE_SH="$LIB_DIR/ticket-preamble.sh"
# The preamble writes $REPOS_ROOT/.ticket-auto/log-dir when it is absent
# (state-root-anchor): never let an operator's exported REPOS_ROOT or log dir
# reach it from here. Anchor cases live in test-state-root-anchor.sh.
unset REPOS_ROOT FLEET_PIPELINE_LOG_DIR
# One ticket per Claude Code session (GitHub #904) is keyed on the session
# id; run as if from a plain terminal unless a test sets one.
unset CLAUDE_CODE_SESSION_ID

PASS=0
FAIL=0

_run() {
  local name="$1"
  shift
  if "$@"; then
    echo "PASS: $name"
    ((PASS++)) || true
  else
    echo "FAIL: $name"
    ((FAIL++)) || true
  fi
}

_field() {
  local block="$1" field="$2"
  echo "$block" | grep "^  ${field}:" | sed -E "s/^  ${field}: *//"
}

# Run the preamble inside a throwaway project dir, with branch-resolve.sh
# stubbed by a shim on PATH-equivalent terms: the stub is a file the preamble
# sources by name, so it is installed into a copied lib dir.
#
# Echoes the TICKET_PREAMBLE_RESULT block; leaves the sandbox at $_SANDBOX for
# the caller to inspect, and it is the caller's to remove.
_preamble() {
  local ticket_id="$1"
  shift
  (cd "$_SANDBOX" && bash "$_SANDBOX/lib/ticket-preamble.sh" \
    TICKET_ID="$ticket_id" PROJECT_DIR="$_SANDBOX" SKIP_PREFLIGHT=true "$@")
}

# Build a sandbox: a copy of lib/ with branch-resolve.sh replaced by a stub
# that records every call, so "was it called again?" is an assertable fact.
_sandbox_new() {
  _SANDBOX="$(mktemp -d)"
  mkdir -p "$_SANDBOX/lib" "$_SANDBOX/logs"
  cp "$LIB_DIR"/*.sh "$_SANDBOX/lib/"

  cat >"$_SANDBOX/lib/branch-resolve.sh" <<'STUB'
#!/usr/bin/env bash
resolve_branch_context() {
  echo "$*" >>"${BRANCH_RESOLVE_CALLS:-/dev/null}"
  if [ -n "${BRANCH_RESOLVE_FAIL:-}" ]; then
    echo "$BRANCH_RESOLVE_FAIL" >&2
    return 1
  fi
  cat <<'BLOCK'
BRANCH_CONTEXT_RESULT:
  TICKET_BRANCH: feat/test-1
  BASE_BRANCH: develop
  INTEGRATION_BRANCH: epic/thing
  BRANCH_SOURCE: epic-directive
  UAT_POLICY: epic
  MERGE_POLICY: auto
BLOCK
}
STUB

  export BRANCH_RESOLVE_CALLS="$_SANDBOX/branch-calls.txt"
  : >"$BRANCH_RESOLVE_CALLS"
  unset BRANCH_RESOLVE_FAIL
}

_sandbox_rm() {
  [ -n "$_SANDBOX" ] && rm -rf "$_SANDBOX"
  rm -f "$TICKET_TMP_DIR"/ticket-auto-TEST-PRE*-env.sh
  _SANDBOX=""
}

# ── The environment the preamble is responsible for ───────────────────────────

test_writes_env_file_log_and_branch_context() {
  _sandbox_new
  local out rc=0
  out=$(_preamble TEST-PRE-1 AUTONOMY=auto) || rc=$?
  local log="$_SANDBOX/logs/TEST-PRE-1-pipeline.log"

  [ "$rc" -eq 0 ] &&
    [ -f "$TICKET_TMP_DIR/ticket-auto-TEST-PRE-1-env.sh" ] &&
    grep -q '^[^|]*|META|schema|info|1$' "$log" &&
    grep -q '|META|branch-context|info|base=develop;integration=epic/thing;source=epic-directive;ticket=feat/test-1;uat-policy=epic;merge-policy=auto;env=$' "$log" &&
    grep -q '|META|autonomy|info|auto$' "$log" &&
    grep -q '|META|from-planned|info|false$' "$log" &&
    [ "$(_field "$out" BRANCH_ORIGIN)" = "resolved" ] &&
    [ "$(_field "$out" INTEGRATION_BRANCH)" = "epic/thing" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# #817: with no --branch flag and no epic directive, an exported BASE_BRANCH
# is the default base. The stub below does what branch-resolve.sh does at
# precedence 3 — source config.sh and read ${BASE_BRANCH:-develop} — so the
# preamble's own local BASE_BRANCH must not hide the caller's value.
_stub_default_resolver() {
  cat >"$_SANDBOX/lib/branch-resolve.sh" <<'STUB'
#!/usr/bin/env bash
source "$(dirname "${BASH_SOURCE[0]}")/config.sh"
resolve_branch_context() {
  echo "$*" >>"${BRANCH_RESOLVE_CALLS:-/dev/null}"
  local base="${BASE_BRANCH:-develop}" src=default
  if [ "$2" = "--branch" ]; then base="$3"; src=flag; fi
  cat <<BLOCK
BRANCH_CONTEXT_RESULT:
  TICKET_BRANCH: feat/test-1
  BASE_BRANCH: ${base}
  INTEGRATION_BRANCH: ${base}
  BRANCH_SOURCE: ${src}
  UAT_POLICY: per-ticket
  MERGE_POLICY:
BLOCK
}
STUB
}

test_env_base_branch_is_the_default() {
  _sandbox_new
  _stub_default_resolver
  local out rc=0
  out=$(BASE_BRANCH=main _preamble TEST-PRE-B1) || rc=$?
  local log="$_SANDBOX/logs/TEST-PRE-B1-pipeline.log"
  [ "$rc" -eq 0 ] &&
    [ "$(_field "$out" BASE_BRANCH)" = "main" ] &&
    grep -q '|META|branch-context|info|base=main;integration=main;source=default;' "$log"
  local ok=$?
  _sandbox_rm
  return $ok
}

test_no_env_base_branch_falls_back_to_develop() {
  _sandbox_new
  _stub_default_resolver
  local out rc=0
  out=$(unset BASE_BRANCH && _preamble TEST-PRE-B2) || rc=$?
  [ "$rc" -eq 0 ] && [ "$(_field "$out" BASE_BRANCH)" = "develop" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

test_branch_flag_wins_over_env_base_branch() {
  _sandbox_new
  _stub_default_resolver
  local out rc=0
  out=$(BASE_BRANCH=main _preamble TEST-PRE-B3 BRANCH_FLAG=release/x) || rc=$?
  [ "$rc" -eq 0 ] &&
    [ "$(_field "$out" BASE_BRANCH)" = "release/x" ] &&
    [ "$(_field "$out" BRANCH_SOURCE)" = "flag" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# The schema line must be the log's first line. If a gate-stop lands in an
# empty log first, detect-resume.sh reads the file as a v0 log and applies
# grace — silently, and with the gate-stop no longer first in the cascade.
test_schema_line_precedes_a_branch_gate_stop() {
  _sandbox_new
  export BRANCH_RESOLVE_FAIL="BRANCH_DIRECTIVE_INVALID: malformed"
  local rc=0
  _preamble TEST-PRE-2 >/dev/null 2>&1 || rc=$?
  unset BRANCH_RESOLVE_FAIL
  local log="$_SANDBOX/logs/TEST-PRE-2-pipeline.log"

  [ "$rc" -eq 2 ] &&
    head -1 "$log" | grep -q '|META|schema|info|1$' &&
    grep -q '|META|gate-stop|fail|BRANCH_DIRECTIVE_INVALID$' "$log"
  local ok=$?
  _sandbox_rm
  return $ok
}

# A branch resolution that fails for a non-directive reason is not a gate-stop:
# an API blip must not be recorded as a malformed directive, which is an
# operator-fix-it state a retry can never clear.
test_non_directive_branch_failure_is_not_a_gate_stop() {
  _sandbox_new
  export BRANCH_RESOLVE_FAIL="linear-api: 502 Bad Gateway"
  local rc=0
  _preamble TEST-PRE-3 >/dev/null 2>&1 || rc=$?
  unset BRANCH_RESOLVE_FAIL

  [ "$rc" -eq 3 ] &&
    ! grep -q 'gate-stop' "$_SANDBOX/logs/TEST-PRE-3-pipeline.log"
  local ok=$?
  _sandbox_rm
  return $ok
}

# ── Re-entry after a fleetd restart ───────────────────────────────────────────

test_reentry_rehydrates_and_does_not_re_resolve() {
  _sandbox_new
  _preamble TEST-PRE-4 >/dev/null
  local first_calls
  first_calls=$(wc -l <"$BRANCH_RESOLVE_CALLS")

  local out
  out=$(_preamble TEST-PRE-4)
  local second_calls
  second_calls=$(wc -l <"$BRANCH_RESOLVE_CALLS")

  [ "$first_calls" -eq 1 ] && [ "$second_calls" -eq 1 ] &&
    [ "$(_field "$out" BRANCH_ORIGIN)" = "rehydrated" ] &&
    [ "$(_field "$out" BASE_BRANCH)" = "develop" ] &&
    [ "$(_field "$out" MERGE_POLICY)" = "auto" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

test_reentry_appends_no_duplicate_meta_lines() {
  _sandbox_new
  _preamble TEST-PRE-5 AUTONOMY=auto >/dev/null
  _preamble TEST-PRE-5 AUTONOMY=auto >/dev/null
  _preamble TEST-PRE-5 AUTONOMY=auto >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-5-pipeline.log"
  local hb="$_SANDBOX/logs/TEST-PRE-5-heartbeat.log"

  [ "$(grep -c '|META|schema|info|' "$log")" -eq 1 ] &&
    [ "$(grep -c '|META|branch-context|' "$log")" -eq 1 ] &&
    [ "$(grep -c '|META|autonomy|' "$log")" -eq 1 ] &&
    [ "$(grep -c '|META|from-planned|' "$log")" -eq 1 ] &&
    [ "$(grep -c '|heartbeat|pipeline-start|' "$hb")" -eq 1 ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# An autonomy that differs from the recorded one is a logged change, never a
# silent overwrite: gate decisions already taken under the old mode have to
# stay explicable.
test_autonomy_change_is_logged_not_overwritten() {
  _sandbox_new
  _preamble TEST-PRE-6 AUTONOMY=manual >/dev/null
  _preamble TEST-PRE-6 AUTONOMY=auto >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-6-pipeline.log"

  grep -q '|META|autonomy|info|manual$' "$log" &&
    grep -q '|META|mode-change|warn|auto (was manual)$' "$log"
  local ok=$?
  _sandbox_rm
  return $ok
}

# auto-mode-no-complexity-hold D1: the gates read the strictest META|autonomy
# line (lib/autonomy.sh). A run in a looser mode writes the mode-change line
# only, so it loosens nothing.
test_looser_restart_does_not_loosen_the_ticket() {
  local first second
  for first in manual semi-auto; do
    for second in semi-auto auto; do
      [ "$first" != "$second" ] || continue
      _sandbox_new
      _preamble TEST-PRE-6 AUTONOMY="$first" >/dev/null
      _preamble TEST-PRE-6 AUTONOMY="$second" >/dev/null
      local log="$_SANDBOX/logs/TEST-PRE-6-pipeline.log" ok=0
      [ "$(grep -c '|META|autonomy|info|' "$log")" -eq 1 ] &&
        grep -q "|META|autonomy|info|$first\$" "$log" &&
        [ "$(grep -c "|META|mode-change|warn|$second (was $first)\$" "$log")" -eq 1 ] &&
        [ "$(bash "$LIB_DIR/autonomy.sh" effective "$log")" = "$first" ] || ok=1
      _sandbox_rm
      [ "$ok" -eq 0 ] || {
        echo "$first then $second: expected one autonomy line and effective mode $first"
        return 1
      }
    done
  done
}

# A run in a stricter mode writes the mode-change line as before and also
# appends its own META|autonomy line: the ticket is stricter from here on.
test_stricter_restart_is_recorded_and_tightens() {
  local first second
  for first in auto semi-auto; do
    for second in semi-auto manual; do
      [ "$first" != "$second" ] || continue
      _sandbox_new
      _preamble TEST-PRE-6 AUTONOMY="$first" >/dev/null
      _preamble TEST-PRE-6 AUTONOMY="$second" >/dev/null
      local log="$_SANDBOX/logs/TEST-PRE-6-pipeline.log" ok=0
      [ "$(grep -c '|META|autonomy|info|' "$log")" -eq 2 ] &&
        [ "$(grep '|META|autonomy|info|' "$log" | tail -1 | cut -d'|' -f5)" = "$second" ] &&
        [ "$(grep -c "|META|mode-change|warn|$second (was $first)\$" "$log")" -eq 1 ] &&
        [ "$(bash "$LIB_DIR/autonomy.sh" effective "$log")" = "$second" ] || ok=1
      # The mode-change line comes first, then the new autonomy line.
      [ "$(grep -n '|META|mode-change|' "$log" | head -1 | cut -d: -f1)" -lt \
        "$(grep -n '|META|autonomy|info|' "$log" | tail -1 | cut -d: -f1)" ] || ok=1
      _sandbox_rm
      [ "$ok" -eq 0 ] || {
        echo "$first then $second: expected a second autonomy line and effective mode $second"
        return 1
      }
    done
  done
}

# The way back: auto, then semi-auto, then auto again. The ticket stays
# semi-auto, and the third run adds no autonomy line.
test_ticket_tightened_once_stays_tight() {
  _sandbox_new
  _preamble TEST-PRE-6 AUTONOMY=auto >/dev/null
  _preamble TEST-PRE-6 AUTONOMY=semi-auto >/dev/null
  _preamble TEST-PRE-6 AUTONOMY=auto >/dev/null
  _preamble TEST-PRE-6 AUTONOMY=semi-auto >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-6-pipeline.log"

  [ "$(grep -c '|META|autonomy|info|' "$log")" -eq 2 ] &&
    [ "$(grep -c '|META|mode-change|warn|semi-auto (was auto)$' "$log")" -eq 1 ] &&
    [ "$(grep -c '|META|mode-change|warn|auto (was semi-auto)$' "$log")" -eq 1 ] &&
    [ "$(grep -c '|META|mode-change|' "$log")" -eq 2 ] &&
    [ "$(bash "$LIB_DIR/autonomy.sh" effective "$log")" = "semi-auto" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# A forged looser line in the log is not what the guard compares with: the
# effective mode is, so a real run in the stricter mode adds nothing and a
# run in auto is still reported as a change from the stricter mode.
test_mode_guard_compares_with_the_effective_mode() {
  _sandbox_new
  _preamble TEST-PRE-6 AUTONOMY=semi-auto >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-6-pipeline.log"
  echo '2026-01-01T00:00:00Z|META|autonomy|info|auto' >>"$log"
  _preamble TEST-PRE-6 AUTONOMY=semi-auto >/dev/null
  local ok=0
  [ "$(grep -c '|META|mode-change|' "$log")" -eq 0 ] &&
    [ "$(grep -c '|META|autonomy|info|' "$log")" -eq 2 ] || ok=1
  _preamble TEST-PRE-6 AUTONOMY=auto >/dev/null
  [ "$(grep -c '|META|mode-change|warn|auto (was semi-auto)$' "$log")" -eq 1 ] &&
    [ "$(grep -c '|META|autonomy|info|' "$log")" -eq 2 ] &&
    [ "$(bash "$LIB_DIR/autonomy.sh" effective "$log")" = "semi-auto" ] || ok=1
  _sandbox_rm
  return $ok
}

# The env file is rewritten on a rehydrated entry too — a tmp sweep can remove
# it between two phases of one ticket, and the next phase would source
# nothing (the preamble in skill-preamble-auto.md sources it with `|| true`,
# so its absence is silent).
test_reentry_repairs_a_swept_env_file() {
  _sandbox_new
  _preamble TEST-PRE-7 >/dev/null
  rm -f "$TICKET_TMP_DIR/ticket-auto-TEST-PRE-7-env.sh"
  _preamble TEST-PRE-7 >/dev/null

  [ -f "$TICKET_TMP_DIR/ticket-auto-TEST-PRE-7-env.sh" ] &&
    grep -q 'export BASE_BRANCH="develop"' "$TICKET_TMP_DIR/ticket-auto-TEST-PRE-7-env.sh" &&
    grep -q 'export UAT_POLICY="epic"' "$TICKET_TMP_DIR/ticket-auto-TEST-PRE-7-env.sh"
  local ok=$?
  _sandbox_rm
  return $ok
}

# ── Project context extraction ────────────────────────────────────────────────

test_context_reads_claude_md_and_env_wins() {
  local tmp
  tmp="$(mktemp -d)"
  cat >"$tmp/CLAUDE.md" <<'MD'
# Project

`REPOS_ROOT` = `/repos/from/md`
ISSUE_PREFIX: CRE
`BE_TEST_CMD` = `mvn -q test`
MD

  local out
  out=$(REPOS_ROOT=/repos/from/env bash -c \
    "source '$PREAMBLE_SH'; ticket_preamble_project_context '$tmp'")

  grep -qx 'REPOS_ROOT=/repos/from/env' <<<"$out" &&
    grep -qx 'ISSUE_PREFIX=CRE' <<<"$out" &&
    grep -qx 'BE_TEST_CMD=mvn -q test' <<<"$out" &&
    grep -qx 'WIKI_ROOT=' <<<"$out"
  local ok=$?
  rm -rf "$tmp"
  return $ok
}

# Every field is emitted even when nothing declares it, so the caller reads a
# fixed field set rather than distinguishing "absent" from "empty".
test_context_emits_every_field_for_a_bare_project() {
  local tmp out
  tmp="$(mktemp -d)"
  out=$(env -u REPOS_ROOT -u ISSUE_PREFIX -u BE_SERVICES -u WIKI_ROOT \
    -u BE_TEST_CMD -u BE_TEST_RUNNER -u FE_TEST_CMD -u LOCAL_URL \
    -u UAT_URL -u SLACK_CHANNEL -u RECORD_ALLOWED -u RECORD_UAT_SYNTHETIC \
    -u RECORD_BOARD_URL \
    bash -c "source '$PREAMBLE_SH'; ticket_preamble_project_context '$tmp'")
  [ "$(echo "$out" | wc -l)" -eq 13 ] && ! grep -qv '=$' <<<"$out"
  local ok=$?
  rm -rf "$tmp"
  return $ok
}

# ── Argument handling ─────────────────────────────────────────────────────────

# Both usage errors exit 1, and 1 is deliberately not the gate-stop code: a
# caller's typo must never be recorded on a ticket as a malformed directive.
test_missing_ticket_id_fails_with_the_usage_code() {
  local rc=0
  bash "$PREAMBLE_SH" SKIP_PREFLIGHT=true >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
}

test_unknown_parameter_fails_with_the_usage_code() {
  local rc=0
  bash "$PREAMBLE_SH" TICKET_ID=X NONSENSE=1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
}

test_unrecognised_autonomy_falls_back_to_manual() {
  _sandbox_new
  local out
  out=$(_preamble TEST-PRE-8 AUTONOMY=turbo 2>/dev/null)
  [ "$(_field "$out" AUTONOMY)" = "manual" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# ── Run identity (Branch A) ───────────────────────────────────────────────────

# fleetd re-enters the preamble once per phase; run_identity_stamp's own
# open-run guard is what keeps two calls within one run down to one line —
# the preamble does not call it any differently the second time.
test_two_preamble_calls_in_one_run_write_one_run_id_line() {
  _sandbox_new
  _preamble TEST-PRE-9 >/dev/null
  _preamble TEST-PRE-9 >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-9-pipeline.log"
  [ "$(grep -c '|META|run-id|info|' "$log")" -eq 1 ]
  local ok=$?
  _sandbox_rm
  return $ok
}

test_preamble_starts_a_new_run_after_an_outcome() {
  _sandbox_new
  _preamble TEST-PRE-10 >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-10-pipeline.log"
  echo '2026-01-01T00:00:00Z|META|outcome|info|{"status":"done"}' >>"$log"
  _preamble TEST-PRE-10 >/dev/null
  [ "$(grep -c '|META|run-id|info|' "$log")" -eq 2 ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# ── META|version-change (installed-root-resolution A5.2) ─────────────────────
# The sandbox's own plugin.json is the pipeline version (run-identity.sh reads
# <lib>/../.claude-plugin/plugin.json when CLAUDE_PLUGIN_ROOT is unset).
_sandbox_version() {
  mkdir -p "$_SANDBOX/.claude-plugin"
  printf '{"name":"ticket-auto-pipeline","version":"%s"}\n' "$1" >"$_SANDBOX/.claude-plugin/plugin.json"
}
_preamble_v() { (
  unset CLAUDE_PLUGIN_ROOT
  _preamble "$@"
); }

test_version_change_is_logged_once_and_blocks_nothing() {
  _sandbox_new
  _sandbox_version 0.186.0
  _preamble_v TEST-PRE-VC1 >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-VC1-pipeline.log" ok=0 rc=0
  # The plugin is updated between two phases of the open run.
  _sandbox_version 0.188.0
  _preamble_v TEST-PRE-VC1 >/dev/null || rc=$?
  [ "$rc" -eq 0 ] || ok=1
  [ "$(grep -c '|META|version-change|warn|0.186.0 -> 0.188.0$' "$log")" -eq 1 ] || ok=1
  # A third phase on the same version adds no second line.
  _preamble_v TEST-PRE-VC1 >/dev/null
  [ "$(grep -c '|META|version-change|' "$log")" -eq 1 ] || ok=1
  # A new run on the new version stamps it; nothing more to report.
  echo '2026-01-01T00:00:00Z|META|outcome|info|completed: ok' >>"$log"
  _preamble_v TEST-PRE-VC1 >/dev/null
  [ "$(grep -c '|META|version-change|' "$log")" -eq 1 ] || ok=1
  _sandbox_rm
  return $ok
}

test_version_change_across_runs_is_logged() {
  _sandbox_new
  _sandbox_version 0.186.0
  _preamble_v TEST-PRE-VC2 >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-VC2-pipeline.log" ok=0
  echo '2026-01-01T00:00:00Z|META|outcome|info|held: gate' >>"$log"
  _sandbox_version 0.188.0
  _preamble_v TEST-PRE-VC2 >/dev/null
  [ "$(grep -c '|META|version-change|warn|0.186.0 -> 0.188.0$' "$log")" -eq 1 ] || ok=1
  # The line follows the new run's own META|version line.
  [ "$(grep -n '|META|version-change|' "$log" | cut -d: -f1)" -gt \
    "$(grep -n '|META|version|info|' "$log" | tail -1 | cut -d: -f1)" ] || ok=1
  _sandbox_rm
  return $ok
}

# ── META|plugin-requires (installed-root-resolution B5) ──────────────────────
# A fake install under the sandbox: fleet-controller needs a newer pipeline
# than the one installed. PLUGIN_ROOT_SELF makes the resolver read the record.
_sandbox_requires() { # <minimum the fleet asks for>
  local c="$_SANDBOX/home/.claude/plugins/cache/mkt" p
  for p in fleet-controller ticket-auto-pipeline; do
    mkdir -p "$c/$p/0.2.0/.claude-plugin"
    printf '{"name":"%s","version":"0.2.0"}\n' "$p" >"$c/$p/0.2.0/.claude-plugin/plugin.json"
  done
  printf 'ticket-auto-pipeline\t%s\n' "$1" >"$c/fleet-controller/0.2.0/requires.tsv"
  printf '{"version":2,"plugins":{"fleet-controller@mkt":[{"installPath":"%s","version":"0.2.0"}],"ticket-auto-pipeline@mkt":[{"installPath":"%s","version":"0.2.0"}]}}\n' \
    "$c/fleet-controller/0.2.0" "$c/ticket-auto-pipeline/0.2.0" >"$_SANDBOX/home/.claude/plugins/installed_plugins.json"
}
_preamble_rq() { (
  export HOME="$_SANDBOX/home"
  export PLUGIN_ROOT_SELF="$_SANDBOX/home/.claude/plugins/cache/mkt/ticket-auto-pipeline/0.2.0"
  _preamble "$@"
); }

test_requirement_not_met_is_one_warning_and_blocks_nothing() {
  _sandbox_new
  _sandbox_requires 0.3.0
  local log="$_SANDBOX/logs/TEST-PRE-RQ1-pipeline.log" ok=0 rc=0 out
  out=$(_preamble_rq TEST-PRE-RQ1) || rc=$?
  [ "$rc" -eq 0 ] || ok=1
  grep -q '^TICKET_PREAMBLE_RESULT' <<<"$out" || ok=1
  [ "$(grep -c '|META|plugin-requires|warn|fleet-controller 0.2.0 needs ticket-auto-pipeline 0.3.0 or newer, but ticket-auto-pipeline 0.2.0 is installed; update ticket-auto-pipeline$' "$log")" -eq 1 ] || ok=1
  # A second phase of the same ticket adds no second line.
  _preamble_rq TEST-PRE-RQ1 >/dev/null || ok=1
  [ "$(grep -c '|META|plugin-requires|' "$log")" -eq 1 ] || ok=1
  _sandbox_rm
  return $ok
}

test_requirement_met_writes_no_warning() {
  _sandbox_new
  _sandbox_requires 0.2.0
  local log="$_SANDBOX/logs/TEST-PRE-RQ2-pipeline.log"
  _preamble_rq TEST-PRE-RQ2 >/dev/null
  ! grep -q '|META|plugin-requires|' "$log"
  local ok=$?
  _sandbox_rm
  return $ok
}

test_version_unchanged_writes_no_version_change() {
  _sandbox_new
  _sandbox_version 0.186.0
  _preamble_v TEST-PRE-VC3 >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-VC3-pipeline.log"
  _preamble_v TEST-PRE-VC3 >/dev/null
  echo '2026-01-01T00:00:00Z|META|outcome|info|completed: ok' >>"$log"
  _preamble_v TEST-PRE-VC3 >/dev/null
  ! grep -q '|META|version-change|' "$log"
  local ok=$?
  _sandbox_rm
  return $ok
}

test_first_run_writes_no_version_change() {
  _sandbox_new
  _sandbox_version 0.188.0
  _preamble_v TEST-PRE-VC4 >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-VC4-pipeline.log" ok=0
  grep -q '|META|version|info|.*"ticket_auto":"0.188.0"' "$log" || ok=1
  if grep -q '|META|version-change|' "$log"; then ok=1; fi
  # A last version line with no pipeline version (null) is not a change either.
  _sandbox_rm
  _sandbox_new
  _preamble_v TEST-PRE-VC5 >/dev/null
  _sandbox_version 0.188.0
  _preamble_v TEST-PRE-VC5 >/dev/null
  if grep -q '|META|version-change|' "$_SANDBOX/logs/TEST-PRE-VC5-pipeline.log"; then ok=1; fi
  _sandbox_rm
  return $ok
}

# The copy a session runs is the flat synced lib (~/.claude/skills/lib): its
# parent folder holds no plugin.json and CLAUDE_PLUGIN_ROOT is unset in a Bash
# call. The pipeline version then comes from the install record.
test_version_from_install_record_when_lib_is_flat() {
  _sandbox_new
  _sandbox_requires 0.2.0
  local log="$_SANDBOX/logs/TEST-PRE-VC6-pipeline.log" ok=0
  (
    export HOME="$_SANDBOX/home"
    unset CLAUDE_PLUGIN_ROOT PLUGIN_ROOT_SELF
    _preamble TEST-PRE-VC6 >/dev/null
  ) || ok=1
  [ ! -e "$_SANDBOX/.claude-plugin/plugin.json" ] || ok=1
  grep -q '|META|version|info|.*"ticket_auto":"0.2.0"' "$log" || ok=1
  _sandbox_rm
  return $ok
}

# ticket-auto SKILL.md STEP_6 releases the worktree in a Bash call of its own,
# where only the env file the preamble wrote says where the repositories are.
test_step6_block_releases_the_worktree_from_the_env_file() {
  _sandbox_new
  local skill="$LIB_DIR/../skills/ticket-auto/SKILL.md" block home ok=0
  REPOS_ROOT="$_SANDBOX" _preamble TEST-PRE-WT1 >/dev/null || ok=1
  block=$(awk '/^### STEP_6 /{s=1} s && /^```bash/{f=1; buf=""; next}
    s && f && /^```/{f=0; if (buf ~ /release_worktree/) {printf "%s", buf; exit}; next}
    s && f {buf = buf $0 "\n"}' "$skill")
  [ -n "$block" ] || ok=1
  block="${block//\{TICKET_ID\}/TEST-PRE-WT1}"
  block="${block//\{LOG_FILE\}/$_SANDBOX/logs/TEST-PRE-WT1-pipeline.log}"
  home="$_SANDBOX/home"
  mkdir -p "$home/.claude/skills/lib"
  cp "$LIB_DIR"/*.sh "$home/.claude/skills/lib/"
  cat >"$home/.claude/skills/lib/worktree.sh" <<'STUB'
release_worktree() { echo "$1 ${REPOS_ROOT:-}" >>"$WT_CALLS"; }
STUB
  (cd "$_SANDBOX" && env -u REPOS_ROOT -u WORKTREE_ROOT HOME="$home" \
    WT_CALLS="$_SANDBOX/wt-calls.txt" bash -c "$block") >/dev/null 2>&1 || ok=1
  [ "$(cat "$_SANDBOX/wt-calls.txt" 2>/dev/null)" = "TEST-PRE-WT1 $_SANDBOX" ] || {
    echo "  release_worktree calls: $(cat "$_SANDBOX/wt-calls.txt" 2>/dev/null)"
    ok=1
  }
  _sandbox_rm
  return $ok
}

# ── Manual-router mode (skill-glue-collapse) ──────────────────────────────────
#
# ticket-auto SKILL.md Step 0.1 calls the preamble with TICKET_ARG,
# NEW_RUN and ANNOUNCE_START. Every test here also guards the other direction:
# without those parameters nothing about the fleetd path may change.

# Like _preamble, but the ticket id comes only from the caller's arguments.
_preamble_raw() {
  (cd "$_SANDBOX" && bash "$_SANDBOX/lib/ticket-preamble.sh" \
    PROJECT_DIR="$_SANDBOX" SKIP_PREFLIGHT=true "$@")
}

test_new_run_opens_a_run_where_the_default_rehydrates() {
  _sandbox_new
  _preamble TEST-PRE-11 >/dev/null
  _preamble TEST-PRE-11 >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-11-pipeline.log"
  local after_default after_new
  after_default=$(grep -c '|META|run-id|info|' "$log")
  _preamble TEST-PRE-11 NEW_RUN=true >/dev/null
  after_new=$(grep -c '|META|run-id|info|' "$log")

  [ "$after_default" -eq 1 ] && [ "$after_new" -eq 2 ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# ── one ticket per Claude Code session (GitHub #904) ───────────────────────
# A second ticket started by the manual router in a session whose first
# ticket's run is unfinished is refused (exit 7) before anything of it is
# written. A finished run, a resume of the same ticket, no session id and
# fleetd's phase dispatch (no NEW_RUN) all pass.
test_session_single_flight_refuses_a_second_ticket() {
  _sandbox_new
  local rc=0 err
  CLAUDE_CODE_SESSION_ID=sess-904 _preamble TEST-PRE-40 NEW_RUN=true >/dev/null
  err=$(CLAUDE_CODE_SESSION_ID=sess-904 _preamble TEST-PRE-41 NEW_RUN=true 2>&1 >/dev/null) || rc=$?
  local ok=0
  [ "$rc" -eq 7 ] && [[ "$err" == *"already running TEST-PRE-40"* ]] &&
    [ ! -e "$_SANDBOX/logs/TEST-PRE-41-pipeline.log" ] || ok=1
  # Same ticket resumes; phase dispatch (no NEW_RUN) and another session pass.
  CLAUDE_CODE_SESSION_ID=sess-904 _preamble TEST-PRE-40 NEW_RUN=true >/dev/null || ok=1
  CLAUDE_CODE_SESSION_ID=sess-904 _preamble TEST-PRE-42 >/dev/null || ok=1
  CLAUDE_CODE_SESSION_ID=sess-other _preamble TEST-PRE-43 NEW_RUN=true >/dev/null || ok=1
  _preamble TEST-PRE-44 NEW_RUN=true >/dev/null || ok=1
  [ "$ok" -eq 0 ] || echo "rc=$rc err=$err" >&2
  _sandbox_rm
  rm -f "$TICKET_TMP_DIR"/ticket-auto-session-*
  return $ok
}

test_session_single_flight_passes_after_an_outcome() {
  _sandbox_new
  CLAUDE_CODE_SESSION_ID=sess-905 _preamble TEST-PRE-45 NEW_RUN=true >/dev/null
  echo '2026-01-01T00:00:00Z|META|outcome|info|held: gate' >>"$_SANDBOX/logs/TEST-PRE-45-pipeline.log"
  local rc=0
  CLAUDE_CODE_SESSION_ID=sess-905 _preamble TEST-PRE-46 NEW_RUN=true >/dev/null || rc=$?
  # The claim moved to TEST-PRE-46, whose run is open: TEST-PRE-45 is refused now.
  local rc2=0
  CLAUDE_CODE_SESSION_ID=sess-905 _preamble TEST-PRE-45 NEW_RUN=true >/dev/null 2>&1 || rc2=$?
  _sandbox_rm
  rm -f "$TICKET_TMP_DIR"/ticket-auto-session-*
  [ "$rc" -eq 0 ] && [ "$rc2" -eq 7 ]
}

test_new_run_after_an_outcome_opens_a_new_run() {
  _sandbox_new
  _preamble TEST-PRE-12 NEW_RUN=true >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-12-pipeline.log"
  echo '2026-01-01T00:00:00Z|META|outcome|info|{"status":"done"}' >>"$log"
  _preamble TEST-PRE-12 NEW_RUN=true >/dev/null
  [ "$(grep -c '|META|run-id|info|' "$log")" -eq 2 ] &&
    tail -n +"$(grep -n '|META|outcome|' "$log" | cut -d: -f1)" "$log" |
    grep -q '|META|run-id|info|'
  local ok=$?
  _sandbox_rm
  return $ok
}

test_ticket_arg_strips_every_flag() {
  _sandbox_new
  local out
  out=$(_preamble_raw "TICKET_ARG=TEST-PRE-13 --auto --from-planned --branch epic/x")
  [ "$(_field "$out" TICKET_ID)" = "TEST-PRE-13" ] &&
    [ "$(_field "$out" AUTONOMY)" = "auto" ] &&
    [ "$(_field "$out" FROM_PLANNED)" = "true" ] &&
    grep -qx 'TEST-PRE-13 --branch epic/x' "$BRANCH_RESOLVE_CALLS" &&
    [ -f "$_SANDBOX/logs/TEST-PRE-13-pipeline.log" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# The router's grep cascade checked --semi-auto first, then --auto, then
# --manual, so that is the precedence whatever order the flags arrive in.
test_ticket_arg_autonomy_precedence() {
  _sandbox_new
  local a b c
  a=$(_preamble_raw "TICKET_ARG=--auto TEST-PRE-14 --semi-auto")
  b=$(_preamble_raw "TICKET_ARG=--manual TEST-PRE-15 --auto")
  c=$(_preamble_raw "TICKET_ARG=TEST-PRE-16 --manual")
  [ "$(_field "$a" AUTONOMY)" = "semi-auto" ] &&
    [ "$(_field "$b" AUTONOMY)" = "auto" ] &&
    [ "$(_field "$c" AUTONOMY)" = "manual" ] &&
    [ "$(_field "$c" FROM_PLANNED)" = "false" ] &&
    ! grep -q -- '--branch' "$BRANCH_RESOLVE_CALLS"
  local ok=$?
  _sandbox_rm
  return $ok
}

test_ticket_arg_env_fallback_for_autonomy() {
  _sandbox_new
  local out unset_out
  out=$(TICKET_AUTONOMY=semi-auto _preamble_raw "TICKET_ARG=TEST-PRE-17")
  unset_out=$(env -u TICKET_AUTONOMY bash -c \
    "cd '$_SANDBOX' && bash '$_SANDBOX/lib/ticket-preamble.sh' PROJECT_DIR='$_SANDBOX' SKIP_PREFLIGHT=true TICKET_ARG=TEST-PRE-18")
  [ "$(_field "$out" AUTONOMY)" = "semi-auto" ] &&
    [ "$(_field "$unset_out" AUTONOMY)" = "manual" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

test_explicit_args_win_over_ticket_arg() {
  _sandbox_new
  local out
  out=$(_preamble_raw "TICKET_ARG=TEST-PRE-19 --auto --from-planned --branch epic/x" \
    TICKET_ID=TEST-PRE-20 AUTONOMY=manual FROM_PLANNED=false BRANCH_FLAG=feat/y)
  [ "$(_field "$out" TICKET_ID)" = "TEST-PRE-20" ] &&
    [ "$(_field "$out" AUTONOMY)" = "manual" ] &&
    [ "$(_field "$out" FROM_PLANNED)" = "false" ] &&
    grep -qx 'TEST-PRE-20 --branch feat/y' "$BRANCH_RESOLVE_CALLS"
  local ok=$?
  _sandbox_rm
  return $ok
}

# A stray token would become part of every path derived from the id, so it is
# a usage error rather than a ticket called "CRE-1 --typo".
test_ticket_arg_usage_errors() {
  _sandbox_new
  local rc1=0 rc2=0 rc3=0
  _preamble_raw "TICKET_ARG=TEST-PRE-21 --typo" >/dev/null 2>&1 || rc1=$?
  _preamble_raw "TICKET_ARG=TEST-PRE-21 --branch" >/dev/null 2>&1 || rc2=$?
  _preamble_raw "TICKET_ARG=--auto" >/dev/null 2>&1 || rc3=$?
  [ "$rc1" -eq 1 ] && [ "$rc2" -eq 1 ] && [ "$rc3" -eq 1 ] &&
    [ ! -e "$_SANDBOX/logs/TEST-PRE-21-pipeline.log" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

test_announce_start_is_written_once() {
  _sandbox_new
  _preamble TEST-PRE-22 >/dev/null
  local hb="$_SANDBOX/logs/TEST-PRE-22-heartbeat.log"
  local before
  before=$(grep -c '|gate|phase-transition|ok|START → APPRAISE' "$hb" || true)
  _preamble TEST-PRE-22 ANNOUNCE_START=true NEW_RUN=true >/dev/null
  _preamble TEST-PRE-22 ANNOUNCE_START=true NEW_RUN=true >/dev/null
  [ "$before" -eq 0 ] &&
    [ "$(grep -c '|gate|phase-transition|ok|START → APPRAISE' "$hb")" -eq 1 ]
  local ok=$?
  _sandbox_rm
  return $ok
}

test_dashboard_fields_only_in_new_run_mode() {
  _sandbox_new
  local plain manual
  plain=$(_preamble TEST-PRE-23)
  manual=$(_preamble TEST-PRE-23 NEW_RUN=true)
  local log="$_SANDBOX/logs/TEST-PRE-23-pipeline.log"
  ! grep -q 'DASHBOARD_CMD' <<<"$plain" &&
    [ "$(echo "$plain" | grep -c '^  [A-Z_]*:')" -eq 17 ] &&
    [ "$(_field "$manual" DASHBOARD_CMD_LOG)" = "python3 ~/.claude/skills/ticket-auto/dashboard.py $log" ] &&
    [ "$(_field "$manual" DASHBOARD_CMD_FLEET)" = "python3 ~/.claude/skills/ticket-auto/dashboard.py --fleet $_SANDBOX/logs" ] &&
    [ "$(echo "$manual" | tail -1 | sed 's/:.*//')" = "  DASHBOARD_CMD_FLEET" ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# Independent plan review (#667): the flag is read once and recorded.
# `false` writes nothing; unset is `complex` (the default) and the router
# (NEW_RUN=true) records `router`; `true` records `router — every ticket`; an
# invalid value warns and counts as `complex`; a caller with no NEW_RUN
# records `inline`, because it does not run STEP_2_2, unless it says it does
# with TICKET_PLAN_REVIEW_DISPATCH=fleetd (fleetd's phase dispatch).
test_plan_review_marker_off_router_and_fleetd() {
  _sandbox_new
  local log
  TICKET_ROUTER_PLAN_REVIEW=false _preamble TEST-PRE-30 NEW_RUN=true >/dev/null
  log="$_SANDBOX/logs/TEST-PRE-30-pipeline.log"
  local off_n
  off_n=$(grep -c '|META|plan-review|' "$log" || true)
  (unset TICKET_ROUTER_PLAN_REVIEW && _preamble TEST-PRE-31 NEW_RUN=true >/dev/null)
  (unset TICKET_ROUTER_PLAN_REVIEW && _preamble TEST-PRE-31 NEW_RUN=true >/dev/null)
  local rlog="$_SANDBOX/logs/TEST-PRE-31-pipeline.log"
  TICKET_ROUTER_PLAN_REVIEW=true _preamble TEST-PRE-32 >/dev/null
  # A later router run does not change a recorded decision.
  TICKET_ROUTER_PLAN_REVIEW=true _preamble TEST-PRE-32 NEW_RUN=true >/dev/null
  local flog="$_SANDBOX/logs/TEST-PRE-32-pipeline.log"
  TICKET_ROUTER_PLAN_REVIEW=true _preamble TEST-PRE-33 NEW_RUN=true >/dev/null
  local alog="$_SANDBOX/logs/TEST-PRE-33-pipeline.log"
  local err="$_SANDBOX/prv-invalid.err"
  TICKET_ROUTER_PLAN_REVIEW=yes _preamble TEST-PRE-34 NEW_RUN=true >/dev/null 2>"$err"
  local ilog="$_SANDBOX/logs/TEST-PRE-34-pipeline.log"
  (unset TICKET_ROUTER_PLAN_REVIEW && TICKET_PLAN_REVIEW_DISPATCH=fleetd _preamble TEST-PRE-35 >/dev/null)
  local dlog="$_SANDBOX/logs/TEST-PRE-35-pipeline.log"
  TICKET_ROUTER_PLAN_REVIEW=false TICKET_PLAN_REVIEW_DISPATCH=fleetd _preamble TEST-PRE-36 >/dev/null
  local dofflog="$_SANDBOX/logs/TEST-PRE-36-pipeline.log"
  # Any other value is not the fleetd mark.
  (unset TICKET_ROUTER_PLAN_REVIEW && TICKET_PLAN_REVIEW_DISPATCH=yes _preamble TEST-PRE-37 >/dev/null)
  local dbadlog="$_SANDBOX/logs/TEST-PRE-37-pipeline.log"
  [ "$off_n" -eq 0 ] &&
    [ "$(grep -c '|META|plan-review|info|router$' "$rlog")" -eq 1 ] &&
    [ "$(grep -c '|META|plan-review|' "$rlog")" -eq 1 ] &&
    [ "$(bash "$_SANDBOX/lib/plan-review.sh" mode --log-file "$rlog")" = router ] &&
    [ "$(grep -c '|META|plan-review|info|' "$flog")" -eq 1 ] &&
    grep -q '|META|plan-review|info|inline — this caller does not run STEP_2_2' "$flog" &&
    [ "$(grep -c '|META|plan-review|info|router$' "$dlog")" -eq 1 ] &&
    [ "$(grep -c '|META|plan-review|' "$dofflog")" -eq 0 ] &&
    grep -q '|META|plan-review|info|inline — ' "$dbadlog" &&
    [ "$(bash "$_SANDBOX/lib/plan-review.sh" mode --log-file "$flog")" = inline ] &&
    [ "$(bash "$_SANDBOX/lib/plan-review.sh" mode --log-file "$log")" = inline ] &&
    [ "$(grep -c '|META|plan-review|info|router — every ticket$' "$alog")" -eq 1 ] &&
    [ "$(bash "$_SANDBOX/lib/plan-review.sh" mode --log-file "$alog")" = router ] &&
    [ "$(grep -c '|META|plan-review|info|router$' "$ilog")" -eq 1 ] &&
    grep -q 'TICKET_ROUTER_PLAN_REVIEW must be complex, true or false; using complex' "$err"
  local ok=$?
  _sandbox_rm
  return $ok
}

test_manual_mode_schema_line_precedes_branch_context() {
  _sandbox_new
  _preamble_raw "TICKET_ARG=TEST-PRE-24 --auto" NEW_RUN=true ANNOUNCE_START=true >/dev/null
  local log="$_SANDBOX/logs/TEST-PRE-24-pipeline.log"
  local schema_n branch_n
  schema_n=$(grep -n '|META|schema|info|1$' "$log" | head -1 | cut -d: -f1)
  branch_n=$(grep -n '|META|branch-context|info|' "$log" | head -1 | cut -d: -f1)
  [ "$schema_n" = "1" ] && [ -n "$branch_n" ] && [ "$branch_n" -gt 1 ] &&
    [ "$(grep -c '|META|run-id|info|' "$log")" -eq 1 ]
  local ok=$?
  _sandbox_rm
  return $ok
}

# detect-resume.sh must route a log the manual preamble wrote exactly as it
# routes the log the old prose Steps 0.1–0.6 wrote (no schema line, branch
# context first). The only intended difference is the schema line itself,
# which spares the legacy log its v0-grace migration.
test_detect_resume_routes_a_manual_preamble_log_like_a_legacy_one() {
  _sandbox_new
  _preamble_raw "TICKET_ARG=TEST-PRE-25 --auto" NEW_RUN=true ANNOUNCE_START=true >/dev/null
  local legacy_dir
  legacy_dir="$(mktemp -d)"
  mkdir -p "$legacy_dir/logs"
  grep -v '|META|schema|' "$_SANDBOX/logs/TEST-PRE-25-pipeline.log" \
    >"$legacy_dir/logs/TEST-PRE-25-pipeline.log"

  local detect="$LIB_DIR/../skills/ticket-detect-resume/detect-resume.sh"
  local a b
  a=$(cd "$_SANDBOX" && CLAUDE_SKILLS_LIB="$LIB_DIR" env -u LINEAR_API_KEY \
    bash "$detect" TEST-PRE-25 2>/dev/null | grep -v 'LOG_FILE')
  b=$(cd "$legacy_dir" && CLAUDE_SKILLS_LIB="$LIB_DIR" env -u LINEAR_API_KEY \
    bash "$detect" TEST-PRE-25 2>/dev/null | grep -v 'LOG_FILE')
  local migrated
  migrated=$(grep -c '|META|migration|info|v0-grace-applied' \
    "$legacy_dir/logs/TEST-PRE-25-pipeline.log" || true)

  [ -n "$a" ] && [ "$a" = "$b" ] &&
    grep -q 'RESUME_STEP: *STEP_1$' <<<"$a" &&
    grep -q 'AUTONOMY: *auto$' <<<"$a" &&
    [ "$migrated" -eq 1 ] &&
    ! grep -q '|META|migration|' "$_SANDBOX/logs/TEST-PRE-25-pipeline.log"
  local ok=$?
  rm -rf "$legacy_dir"
  _sandbox_rm
  return $ok
}

# ── Preflight (assertions formerly pinned on ticket-auto SKILL.md Step 0.4) ───

# A sandbox whose linear-api.sh answers the teams query with $TEAMS_RESPONSE,
# and whose workflow.json exists, so preflight reaches the team-count guard.
_preflight_sandbox() {
  _sandbox_new
  mkdir -p "$_SANDBOX/skills/ticket-flow"
  echo '{}' >"$_SANDBOX/skills/ticket-flow/workflow.json"
  cat >"$_SANDBOX/lib/linear-api.sh" <<'STUB'
linear_graphql() { printf '%s' "${TEAMS_RESPONSE:-}"; }
get_me() { echo '{"name":"stub"}'; }
STUB
}

_preflight() {
  (cd "$_SANDBOX" && env -u LINEAR_TEAM_ID HOME="$_SANDBOX" \
    TICKET_FLOW_STATE_DIR="$_SANDBOX/state" \
    bash -c "source '$_SANDBOX/lib/ticket-preamble.sh'; ticket_preamble_preflight")
}

# The team count must be numeric before it is compared: a failed query used to
# reach `[ "" -eq 1 ]` and report "multiple teams", sending the operator to
# set LINEAR_TEAM_ID when the real fault was the key or the network.
test_preflight_teams_query_failure_has_its_own_message() {
  _preflight_sandbox
  local err rc=0
  err=$(TEAMS_RESPONSE='not json' _preflight 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 5 ] &&
    grep -q 'Linear teams query failed' <<<"$err" &&
    ! grep -q 'set LINEAR_TEAM_ID' <<<"$err"
  local ok=$?
  _sandbox_rm
  return $ok
}

test_preflight_multiple_teams_asks_for_linear_team_id() {
  _preflight_sandbox
  local err rc=0
  err=$(TEAMS_RESPONSE='{"data":{"teams":{"nodes":[{"id":"a"},{"id":"b"}]}}}' \
    _preflight 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 4 ] &&
    grep -q '2 Linear teams visible — set LINEAR_TEAM_ID' <<<"$err" &&
    ! grep -q 'query failed' <<<"$err"
  local ok=$?
  _sandbox_rm
  return $ok
}

test_preflight_numeric_guard_is_in_the_script() {
  grep -q '\[\[ "\$team_count" =~ \^\[0-9\]+\$ \]\]' "$PREAMBLE_SH"
}

# ── A hand run of a blocked ticket warns (dispatch-faults-everywhere 6.1) ───

# _blocked_sandbox <TID> <blocked_by JSON>: a sandbox whose REPOS_ROOT holds
# one ticket manifest. Blockers get no manifest and no log, so each is
# "not-complete" unless a test writes a completed, no-PR log for it.
_blocked_sandbox() {
  _sandbox_new
  local tid="$1" deps="$2" d="$_SANDBOX/.ticket-auto/initiatives"
  mkdir -p "$d/_index" "$d/INIT-1/tickets/$tid/planner"
  echo "INIT-1" >"$d/_index/$tid.initiative"
  printf '{"initiative":"INIT-1","blocked_by":%s,"dispatch":false}\n' "$deps" \
    >"$d/INIT-1/tickets/$tid/planner/manifest.json"
}

# A blocker whose run completed with no PR: done by ticket_pipeline_merge_state.
_blocker_done() {
  printf '2026-01-01T00:00:00Z|META|schema|info|1\n2026-01-01T00:00:01Z|META|outcome|info|completed: STEP_6\n' \
    >"$_SANDBOX/logs/$1-pipeline.log"
}

_hand_run() {
  local tid="$1"
  shift
  (
    unset FLEET_WORKER_PID FLEET_GENERATION TICKET_RUN_TRIGGER
    REPOS_ROOT="$_SANDBOX" _preamble "$tid" NEW_RUN=true "$@"
  )
}

test_hand_run_with_an_open_blocker_warns_and_goes_on() {
  _blocked_sandbox TEST-PRE-60 '["TEST-PRE-61","TEST-PRE-62"]'
  _blocker_done TEST-PRE-62
  local out err rc=0 log="$_SANDBOX/logs/TEST-PRE-60-pipeline.log"
  err=$(_hand_run TEST-PRE-60 2>&1 >/dev/null) || rc=$?
  out=$(_hand_run TEST-PRE-60 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] &&
    [ -n "$(_field "$out" ENV_FILE)" ] &&
    grep -q 'TEST-PRE-60 is blocked by TEST-PRE-61, which are not done' <<<"$err" &&
    grep -q 'Ctrl-C' <<<"$err" &&
    grep -q '/ticket-cancel TEST-PRE-60' <<<"$err" &&
    grep -q '|META|blockers|warn|open: TEST-PRE-61$' "$log" &&
    ! grep -q 'TEST-PRE-62' < <(grep '|META|blockers|' "$log")
  local ok=$?
  _sandbox_rm
  return $ok
}

test_hand_run_with_every_blocker_done_is_silent() {
  _blocked_sandbox TEST-PRE-63 '["TEST-PRE-64"]'
  _blocker_done TEST-PRE-64
  local err rc=0
  err=$(_hand_run TEST-PRE-63 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 0 ] &&
    ! grep -q 'blocked by' <<<"$err" &&
    ! grep -q '|META|blockers|' "$_SANDBOX/logs/TEST-PRE-63-pipeline.log"
  local ok=$?
  _sandbox_rm
  return $ok
}

# Inside a fleetd worker, on fleetd's own phase-dispatch call and without
# NEW_RUN, the check does not run: fleetd holds a waiting entry itself.
test_blocker_warning_never_inside_fleetd() {
  _blocked_sandbox TEST-PRE-65 '["TEST-PRE-66"]'
  local log="$_SANDBOX/logs/TEST-PRE-65-pipeline.log" err="" ok=0
  err+=$(FLEET_WORKER_PID=$$ FLEET_GENERATION=g1 REPOS_ROOT="$_SANDBOX" \
    _preamble TEST-PRE-65 NEW_RUN=true 2>&1 >/dev/null) || ok=1
  err+=$(
    unset FLEET_WORKER_PID FLEET_GENERATION
    TICKET_RUN_TRIGGER=fleetd REPOS_ROOT="$_SANDBOX" \
      _preamble TEST-PRE-65 NEW_RUN=true 2>&1 >/dev/null
  ) || ok=1
  err+=$(
    unset FLEET_WORKER_PID FLEET_GENERATION TICKET_RUN_TRIGGER
    REPOS_ROOT="$_SANDBOX" _preamble TEST-PRE-65 2>&1 >/dev/null
  ) || ok=1
  [ "$ok" -eq 0 ] &&
    ! grep -q 'blocked by' <<<"$err" &&
    ! grep -q '|META|blockers|' "$log"
  ok=$?
  _sandbox_rm
  return $ok
}

# No manifest (an ad-hoc ticket, or no REPOS_ROOT): nothing to say.
test_hand_run_without_a_manifest_is_silent() {
  _sandbox_new
  local err rc=0
  err=$(_hand_run TEST-PRE-67 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 0 ] &&
    ! grep -q 'blocked by' <<<"$err" &&
    ! grep -q '|META|blockers|' "$_SANDBOX/logs/TEST-PRE-67-pipeline.log"
  local ok=$?
  _sandbox_rm
  return $ok
}

# ── one ticket per session: the claim's age and the other run's log ────────
# session-single-flight.sh's header: a claim held by another ticket blocks
# only while it "was written within TICKET_TMP_TTL_MIN minutes (default
# 1440)" and that ticket's log "exists and its last `META|run-id` line has no
# `META|outcome` line after it". Each case below is one side of one of those.

# _ssf_try <session> <ticket> [VAR=value] — prints the preamble's exit code.
_ssf_try() {
  local sid="$1" tid="$2" rc=0
  shift 2
  env "$@" CLAUDE_CODE_SESSION_ID="$sid" bash -c 'cd "$1" && bash "$1/lib/ticket-preamble.sh" TICKET_ID="$2" PROJECT_DIR="$1" SKIP_PREFLIGHT=true NEW_RUN=true' _ "$_SANDBOX" "$tid" >/dev/null 2>&1 </dev/null || rc=$?
  echo "$rc"
}

test_session_single_flight_claim_ages_out_at_the_default_ttl() {
  _sandbox_new
  local claim="$TICKET_TMP_DIR/ticket-auto-session-sess-906-ctx.txt" ok=0 rc
  [ "$(_ssf_try sess-906 TEST-PRE-50)" = 0 ] || ok=1
  # One hour short of the default 1440 minutes: the open run still blocks.
  touch -d '23 hours ago' "$claim"
  rc=$(_ssf_try sess-906 TEST-PRE-51)
  { [ "$rc" = 7 ] && grep -qx 'TICKET_ID=TEST-PRE-50' "$claim" &&
    [ ! -e "$_SANDBOX/logs/TEST-PRE-51-pipeline.log" ]; } || {
    ok=1
    echo "23h: rc=$rc" >&2
  }
  # One hour past it: the claim passes to the new ticket, run still open.
  touch -d '25 hours ago' "$claim"
  rc=$(_ssf_try sess-906 TEST-PRE-51)
  { [ "$rc" = 0 ] && grep -qx 'TICKET_ID=TEST-PRE-51' "$claim" &&
    grep -qx "LOG_FILE=.*TEST-PRE-51-pipeline.log" "$claim"; } || {
    ok=1
    echo "25h: rc=$rc claim=$(cat "$claim" 2>&1)" >&2
  }
  _sandbox_rm
  rm -f "$TICKET_TMP_DIR"/ticket-auto-session-*
  return $ok
}

test_session_single_flight_honours_a_set_ttl() {
  _sandbox_new
  local claim="$TICKET_TMP_DIR/ticket-auto-session-sess-907-ctx.txt" ok=0 rc
  [ "$(_ssf_try sess-907 TEST-PRE-52)" = 0 ] || ok=1
  touch -d '5 minutes ago' "$claim"
  rc=$(_ssf_try sess-907 TEST-PRE-53 TICKET_TMP_TTL_MIN=10)
  [ "$rc" = 7 ] || {
    ok=1
    echo "5 min of 10: rc=$rc" >&2
  }
  touch -d '20 minutes ago' "$claim"
  rc=$(_ssf_try sess-907 TEST-PRE-53 TICKET_TMP_TTL_MIN=10)
  { [ "$rc" = 0 ] && grep -qx 'TICKET_ID=TEST-PRE-53' "$claim"; } || {
    ok=1
    echo "20 min of 10: rc=$rc" >&2
  }
  _sandbox_rm
  rm -f "$TICKET_TMP_DIR"/ticket-auto-session-*
  return $ok
}

test_session_single_flight_non_numeric_ttl_is_the_default() {
  _sandbox_new
  local claim="$TICKET_TMP_DIR/ticket-auto-session-sess-908-ctx.txt" ok=0 rc
  [ "$(_ssf_try sess-908 TEST-PRE-54)" = 0 ] || ok=1
  # Not "no limit" and not "zero": two hours old blocks, two days old passes.
  touch -d '2 hours ago' "$claim"
  rc=$(_ssf_try sess-908 TEST-PRE-55 TICKET_TMP_TTL_MIN=abc)
  [ "$rc" = 7 ] || {
    ok=1
    echo "2h, ttl=abc: rc=$rc" >&2
  }
  touch -d '2 days ago' "$claim"
  rc=$(_ssf_try sess-908 TEST-PRE-55 TICKET_TMP_TTL_MIN=abc)
  { [ "$rc" = 0 ] && grep -qx 'TICKET_ID=TEST-PRE-55' "$claim"; } || {
    ok=1
    echo "2d, ttl=abc: rc=$rc" >&2
  }
  _sandbox_rm
  rm -f "$TICKET_TMP_DIR"/ticket-auto-session-*
  return $ok
}

test_session_single_flight_run_reopened_after_an_outcome_blocks() {
  _sandbox_new
  local log="$_SANDBOX/logs/TEST-PRE-56-pipeline.log" ok=0 rc
  [ "$(_ssf_try sess-909 TEST-PRE-56)" = 0 ] || ok=1
  echo '2026-01-01T00:00:00Z|META|outcome|info|held: gate' >>"$log"
  # The same ticket resumes in the session: run-id, outcome, run-id.
  [ "$(_ssf_try sess-909 TEST-PRE-56)" = 0 ] || ok=1
  [ "$(grep -c '|META|run-id|' "$log")" -eq 2 ] && [ "$(grep -c '|META|outcome|' "$log")" -eq 1 ] &&
    [ "$(grep -n '|META|run-id|' "$log" | tail -1 | cut -d: -f1)" -gt "$(grep -n '|META|outcome|' "$log" | cut -d: -f1)" ] || {
    ok=1
    echo "fixture is not run-id, outcome, run-id" >&2
  }
  rc=$(_ssf_try sess-909 TEST-PRE-57)
  { [ "$rc" = 7 ] && [ ! -e "$_SANDBOX/logs/TEST-PRE-57-pipeline.log" ]; } || {
    ok=1
    echo "reopened run: rc=$rc" >&2
  }
  _sandbox_rm
  rm -f "$TICKET_TMP_DIR"/ticket-auto-session-*
  return $ok
}

test_session_single_flight_missing_log_hands_the_session_on() {
  _sandbox_new
  local claim="$TICKET_TMP_DIR/ticket-auto-session-sess-910-ctx.txt" ok=0 rc
  [ "$(_ssf_try sess-910 TEST-PRE-58)" = 0 ] || ok=1
  rm -f "$_SANDBOX/logs/TEST-PRE-58-pipeline.log"
  rc=$(_ssf_try sess-910 TEST-PRE-59)
  { [ "$rc" = 0 ] && grep -qx 'TICKET_ID=TEST-PRE-59' "$claim"; } || {
    ok=1
    echo "missing log: rc=$rc" >&2
  }
  _sandbox_rm
  rm -f "$TICKET_TMP_DIR"/ticket-auto-session-*
  return $ok
}

# _ssf_run_open itself, sourced from the real file. Only wz_view (the
# worker-zone view of a two-user deployment, which this host is not) is
# replaced, and only for the refused case.
test_ssf_run_open_log_states() {
  local d ok=0
  d=$(mktemp -d)
  printf '%s\n' '2026-01-01T00:00:00Z|META|schema|info|1' \
    '2026-01-01T00:00:01Z|META|run-id|info|r1' >"$d/open.log"
  printf '%s\n' '2026-01-01T00:00:01Z|META|run-id|info|r1' \
    '2026-01-01T00:00:02Z|META|outcome|info|done' >"$d/finished.log"
  printf '%s\n' '2026-01-01T00:00:01Z|META|run-id|info|r1' \
    '2026-01-01T00:00:02Z|META|outcome|info|held: gate' \
    '2026-01-01T00:00:03Z|META|run-id|info|r2' >"$d/reopened.log"
  printf '%s\n' '2026-01-01T00:00:00Z|META|schema|info|1' \
    '2026-01-01T00:00:02Z|APPRAISE|appraise|waiting|x' >"$d/norun.log"
  (
    # shellcheck source=/dev/null
    source "$LIB_DIR/session-single-flight.sh"
    _ssf_run_open "$d/open.log" || exit 11
    ! _ssf_run_open "$d/finished.log" || exit 12
    _ssf_run_open "$d/reopened.log" || exit 13
    ! _ssf_run_open "$d/norun.log" || exit 14
    ! _ssf_run_open "$d/absent.log" || exit 15
    # A view that is refused says nothing about the run: it counts as open,
    # for a finished log too, so the second ticket is refused, never let in.
    wz_view() {
      _WZ_PATH=/dev/null/refused
      return 1
    }
    _ssf_run_open "$d/finished.log" || exit 16
    _ssf_run_open "$d/absent.log" || exit 17
  ) </dev/null || {
    ok=1
    echo "_ssf_run_open case $?" >&2
  }
  rm -rf "$d"
  return $ok
}

test_session_single_flight_refused_view_blocks() {
  # The whole claim with a refused view of the other ticket's finished log.
  local d rc=0 ok=0
  d=$(mktemp -d)
  mkdir -m 700 "$d/tmp"
  printf '%s\n' '2026-01-01T00:00:01Z|META|run-id|info|r1' \
    '2026-01-01T00:00:02Z|META|outcome|info|done' >"$d/A.log"
  (
    export TICKET_TMP_DIR="$d/tmp" CLAUDE_CODE_SESSION_ID=sess-911
    # shellcheck source=/dev/null
    source "$LIB_DIR/session-single-flight.sh"
    session_single_flight_claim TEST-PRE-60 "$d/A.log" || exit 21
    wz_view() {
      _WZ_PATH=/dev/null/refused
      return 1
    }
    session_single_flight_claim TEST-PRE-61 "$d/B.log" 2>/dev/null
  ) </dev/null || rc=$?
  { [ "$rc" -eq 7 ] && grep -qx 'TICKET_ID=TEST-PRE-60' "$d/tmp/ticket-auto-session-sess-911-ctx.txt"; } || {
    ok=1
    echo "refused view: rc=$rc" >&2
  }
  rm -rf "$d"
  return $ok
}

_run "writes env file, log and branch context" test_writes_env_file_log_and_branch_context
_run "env BASE_BRANCH is the default base (#817)" test_env_base_branch_is_the_default
_run "no env BASE_BRANCH falls back to develop" test_no_env_base_branch_falls_back_to_develop
_run "--branch flag wins over env BASE_BRANCH" test_branch_flag_wins_over_env_base_branch
_run "schema line precedes a branch gate-stop" test_schema_line_precedes_a_branch_gate_stop
_run "non-directive branch failure is not a gate-stop" test_non_directive_branch_failure_is_not_a_gate_stop
_run "re-entry rehydrates and does not re-resolve" test_reentry_rehydrates_and_does_not_re_resolve
_run "re-entry appends no duplicate META lines" test_reentry_appends_no_duplicate_meta_lines
_run "autonomy change is logged not overwritten" test_autonomy_change_is_logged_not_overwritten
_run "looser restart does not loosen the ticket" test_looser_restart_does_not_loosen_the_ticket
_run "stricter restart is recorded and tightens" test_stricter_restart_is_recorded_and_tightens
_run "ticket tightened once stays tight" test_ticket_tightened_once_stays_tight
_run "mode guard compares with the effective mode" test_mode_guard_compares_with_the_effective_mode
_run "re-entry repairs a swept env file" test_reentry_repairs_a_swept_env_file
_run "context reads CLAUDE.md and env wins" test_context_reads_claude_md_and_env_wins
_run "context emits every field for a bare project" test_context_emits_every_field_for_a_bare_project
_run "missing TICKET_ID fails with the usage code" test_missing_ticket_id_fails_with_the_usage_code
_run "unknown parameter fails with the usage code" test_unknown_parameter_fails_with_the_usage_code
_run "unrecognised autonomy falls back to manual" test_unrecognised_autonomy_falls_back_to_manual
_run "two preamble calls in one run write one run-id line" test_two_preamble_calls_in_one_run_write_one_run_id_line
_run "preamble starts a new run after an outcome" test_preamble_starts_a_new_run_after_an_outcome
_run "version change between two phases is logged once and blocks nothing" test_version_change_is_logged_once_and_blocks_nothing
_run "version change across two runs is logged after the new version line" test_version_change_across_runs_is_logged
_run "unchanged version writes no version-change line" test_version_unchanged_writes_no_version_change
_run "a minimum version that is not met is one warning line and blocks nothing" test_requirement_not_met_is_one_warning_and_blocks_nothing
_run "a minimum version that is met writes no warning" test_requirement_met_writes_no_warning
_run "first run of a ticket writes no version-change line" test_first_run_writes_no_version_change
_run "pipeline version comes from the install record when the lib is the flat synced copy" test_version_from_install_record_when_lib_is_flat
_run "the STEP_6 block releases the worktree with the env file's REPOS_ROOT" test_step6_block_releases_the_worktree_from_the_env_file
_run "NEW_RUN opens a run where the default rehydrates" test_new_run_opens_a_run_where_the_default_rehydrates
_run "NEW_RUN after an outcome opens a new run" test_new_run_after_an_outcome_opens_a_new_run
_run "TICKET_ARG strips every flag" test_ticket_arg_strips_every_flag
_run "TICKET_ARG autonomy precedence" test_ticket_arg_autonomy_precedence
_run "TICKET_ARG env fallback for autonomy" test_ticket_arg_env_fallback_for_autonomy
_run "explicit args win over TICKET_ARG" test_explicit_args_win_over_ticket_arg
_run "TICKET_ARG usage errors" test_ticket_arg_usage_errors
_run "ANNOUNCE_START is written once" test_announce_start_is_written_once
_run "one ticket per session: a second ticket is refused (#904)" test_session_single_flight_refuses_a_second_ticket
_run "one ticket per session: a finished run hands the session on (#904)" test_session_single_flight_passes_after_an_outcome
_run "dashboard fields only in NEW_RUN mode" test_dashboard_fields_only_in_new_run_mode
_run "plan review marker: false, default complex, true, invalid, fleetd phase dispatch" test_plan_review_marker_off_router_and_fleetd
_run "manual mode: schema line precedes branch context" test_manual_mode_schema_line_precedes_branch_context
_run "detect-resume routes a manual preamble log like a legacy one" test_detect_resume_routes_a_manual_preamble_log_like_a_legacy_one
_run "preflight: teams query failure has its own message" test_preflight_teams_query_failure_has_its_own_message
_run "preflight: multiple teams asks for LINEAR_TEAM_ID" test_preflight_multiple_teams_asks_for_linear_team_id
_run "preflight: numeric team-count guard is in the script" test_preflight_numeric_guard_is_in_the_script
_run "hand run with an open blocker warns and goes on" test_hand_run_with_an_open_blocker_warns_and_goes_on
_run "hand run with every blocker done writes nothing" test_hand_run_with_every_blocker_done_is_silent
_run "no blocker warning inside fleetd or without NEW_RUN" test_blocker_warning_never_inside_fleetd
_run "hand run without a manifest writes nothing" test_hand_run_without_a_manifest_is_silent
_run "one ticket per session: a claim older than the default TTL passes on, a younger one blocks" test_session_single_flight_claim_ages_out_at_the_default_ttl
_run "one ticket per session: a set TICKET_TMP_TTL_MIN is the limit" test_session_single_flight_honours_a_set_ttl
_run "one ticket per session: a non-numeric TICKET_TMP_TTL_MIN is the default" test_session_single_flight_non_numeric_ttl_is_the_default
_run "one ticket per session: a run reopened after an outcome blocks" test_session_single_flight_run_reopened_after_an_outcome_blocks
_run "one ticket per session: a claim whose log is gone passes on" test_session_single_flight_missing_log_hands_the_session_on
_run "_ssf_run_open: open, finished, reopened, no run, no log, refused view" test_ssf_run_open_log_states
_run "one ticket per session: a refused view of the other log blocks" test_session_single_flight_refused_view_blocks

echo ""
echo "ticket-preamble: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
