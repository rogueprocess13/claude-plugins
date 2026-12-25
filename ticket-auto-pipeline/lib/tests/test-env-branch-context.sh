#!/usr/bin/env bash
# test-env-branch-context.sh — the ticket's environment is resolved once and
# recorded (environment-branches, tasks 2.1 to 2.5, contract sections 3 and 4):
# resolve_branch_context's TICKET_ENV (manifest field `env`, else one
# `env:<b>` label, with its warnings), the preamble's `env=` field, the env
# file's BRANCH_SOURCE and TICKET_ENV, and detect-resume's TICKET_ENV.
# Linear is never called: branch resolution runs in its inline test mode.
# -u (nounset) intentionally omitted — see test-detect-resume.sh.
set -o pipefail
unset FLEET_CONTROL_FACTS FLEET_CONTROL_FACTS_DIR MERGE_POLL_CONTROL_FILE MERGE_POLL_CONTROL_PRS
unset REPOS_ROOT FLEET_PIPELINE_LOG_DIR CLAUDE_CODE_SESSION_ID BASE_BRANCH BRANCH_SOURCE TICKET_ENV

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DETECT="$LIB_DIR/../skills/ticket-detect-resume/detect-resume.sh"

TICKET_TMP_DIR=$(mktemp -d)
export TICKET_TMP_DIR
_TEST_HOME=$(mktemp -d)
export HOME="$_TEST_HOME"
unset PLUGIN_ROOT_SELF PLUGIN_ROOT_FILE
TMP=$(mktemp -d)
trap 'rm -rf "$TICKET_TMP_DIR" "$_TEST_HOME" "$TMP"' EXIT

PASS=0
FAIL=0
check() { # name expected actual
  if [ "$2" = "$3" ]; then
    echo "PASS: $1"
    PASS=$((PASS + 1))
  else
    echo "FAIL: $1 (expected [$2], got [$3])"
    FAIL=$((FAIL + 1))
  fi
}

CC='cloud-config=local:demo:uat'

# _resolve <repos root> <labels json> [extra args] — TICKET_ENV and stderr
# of one inline resolve_branch_context for T-1.
_resolve() {
  local root="$1" labels="$2"
  shift 2
  (
    get_issue() { return 1; }
    _plog() { :; }
    hb_gate() { :; }
    source "$LIB_DIR/config.sh" >/dev/null 2>&1
    source "$LIB_DIR/branch-directive-check.sh"
    source "$LIB_DIR/branch-resolve.sh"
    if [ "${_RESOLVE_REFUSE:-}" = 1 ]; then get_ticket_manifest_field() { return 9; }; fi
    local env
    env=$(REPOS_ROOT="$root" resolve_branch_context T-1 --title "Fix it" --labels-json "$labels" "$@" 2>"$TMP/err" |
      sed -n 's/^[[:space:]]*TICKET_ENV:[[:space:]]*//p')
    printf '%s|%s' "$env" "$(tr '\n' ' ' <"$TMP/err" | sed 's/ $//')"
  )
}

# _manifest <root> <env value|-> — an ad-hoc ticket manifest for T-1.
_manifest() {
  local root="$1" env="$2"
  (
    source "$LIB_DIR/manifest-write.sh"
    REPOS_ROOT="$root" write_ticket_manifest T-1 _adhoc chore >/dev/null 2>&1
  )
  local f="$root/.ticket-auto/initiatives/_adhoc/tickets/T-1/planner/manifest.json"
  if [ "$env" != - ]; then
    jq --arg e "$env" '. + {env: $e}' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
  fi
}

echo "=== resolve_branch_context: the ticket's environment ==="
R0="$TMP/r0"
mkdir -p "$R0"
check "no setting, no label: empty, silent" "|" \
  "$(REPO_ENV_BRANCHES='' _resolve "$R0" '[]')"
check "one env: label" "demo|" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R0" '["bug","env:demo"]')"
check "label objects with name" "uat|" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R0" '[{"name":"env:uat"}]')"
check "two distinct env: labels warn and are ignored" "|branch-resolve: WARN T-1 has more than one env: label; ignored" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R0" '["env:demo","env:uat"]')"
check "the same label twice is one label" "demo|" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R0" '["env:demo","env:demo"]')"
check "a branch in no list warns and is ignored" "|branch-resolve: WARN environment 'prod' of T-1 is in no repo's REPO_ENV_BRANCHES list; ignored" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R0" '["env:prod"]')"
check "no setting: a label is in no list" "|branch-resolve: WARN environment 'demo' of T-1 is in no repo's REPO_ENV_BRANCHES list; ignored" \
  "$(REPO_ENV_BRANCHES='' _resolve "$R0" '["env:demo"]')"
check "a bad branch name warns" "|branch-resolve: WARN environment 'de..mo' of T-1 is in no repo's REPO_ENV_BRANCHES list; ignored" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R0" '["env:de..mo"]')"

R1="$TMP/r1"
mkdir -p "$R1"
_manifest "$R1" uat
check "the manifest field wins over a label" "uat|" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R1" '["env:demo"]')"
R2="$TMP/r2"
mkdir -p "$R2"
_manifest "$R2" -
check "a manifest with no field: the label" "demo|" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R2" '["env:demo"]')"
check "--branch keeps the environment" "uat|" \
  "$(REPO_ENV_BRANCHES="$CC" _resolve "$R1" '[]' --branch local)"
# A refused manifest (two-user rc 9) reads as no field, then the label.
check "a refused manifest falls to the label" "demo|" \
  "$(_RESOLVE_REFUSE=1 REPO_ENV_BRANCHES="$CC" _resolve "$R1" '["env:demo"]')"

echo "=== preamble: env= on META|branch-context, the env file ==="
# A sandbox lib with branch-resolve.sh stubbed, as in test-ticket-preamble.sh.
_sandbox() {
  local env="$1"
  SB="$(mktemp -d)"
  mkdir -p "$SB/lib" "$SB/logs"
  cp "$LIB_DIR"/*.sh "$SB/lib/"
  cat >"$SB/lib/branch-resolve.sh" <<STUB
resolve_branch_context() {
  echo "\$*" >>"$SB/calls"
  cat <<'BLOCK'
BRANCH_CONTEXT_RESULT
  TICKET_BRANCH:        feat/t-1
  BASE_BRANCH:          develop
  INTEGRATION_BRANCH:
  EPIC_ID:
  BRANCH_SOURCE:        default
  UAT_POLICY:           per-ticket
  MERGE_POLICY:
  TICKET_ENV:           $env
END_BRANCH_CONTEXT_RESULT
BLOCK
}
STUB
  : >"$SB/calls"
}
_pre() {
  (cd "$SB" && bash "$SB/lib/ticket-preamble.sh" TICKET_ID="$1" PROJECT_DIR="$SB" SKIP_PREFLIGHT=true)
}
_field() { sed -n "s/^  $2: *//p" <<<"$1" | head -1; }

_sandbox demo
out=$(REPO_ENV_BRANCHES="$CC" _pre T-ENV-1)
log="$SB/logs/T-ENV-1-pipeline.log"
envf="$TICKET_TMP_DIR/ticket-auto-T-ENV-1-env.sh"
check "branch-context line ends with env=demo" "1" \
  "$(grep -c '|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/t-1;uat-policy=per-ticket;merge-policy=;env=demo$' "$log")"
check "result block: TICKET_ENV after RECORD" "demo" \
  "$(grep -A1 '^  RECORD:' <<<"$out" | sed -n 's/^  TICKET_ENV: *//p')"
check "env file: TICKET_ENV" "1" "$(grep -c '^export TICKET_ENV="demo"$' "$envf")"
check "env file: BRANCH_SOURCE" "1" "$(grep -c '^export BRANCH_SOURCE="default"$' "$envf")"
check "env file: both after TICKET_BRANCH" "TICKET_BRANCH BRANCH_SOURCE TICKET_ENV" \
  "$(grep -oE '^export (TICKET_BRANCH|BRANCH_SOURCE|TICKET_ENV)=' "$envf" | sed 's/^export //; s/=$//' | paste -sd' ' -)"
check "env file: REPO_ENV_BRANCHES is not written" "0" "$(grep -c 'REPO_ENV_BRANCHES' "$envf")"
rm -f "$envf"
out=$(REPO_ENV_BRANCHES="$CC" _pre T-ENV-1)
check "re-entry: not resolved again" "1" "$(wc -l <"$SB/calls" | tr -d ' ')"
check "re-entry: rehydrated environment" "demo" "$(_field "$out" TICKET_ENV)"
check "re-entry: env file written again" "1" "$(grep -c '^export TICKET_ENV="demo"$' "$envf")"
detect=$(cd "$SB" && CLAUDE_SKILLS_LIB="$LIB_DIR" env -u LINEAR_API_KEY bash "$DETECT" T-ENV-1 2>/dev/null)
check "detect-resume prints TICKET_ENV last" "  TICKET_ENV:         demo" \
  "$(grep -B1 '^END_DETECT_RESUME_RESULT' <<<"$detect" | head -1)"
rm -rf "$SB"

# An older log line (no env=) reads as empty, in the preamble and detect-resume.
_sandbox ignored
mkdir -p "$SB/logs"
printf '%s\n' '2026-12-01T00:00:00Z|META|schema|info|1' \
  '2026-12-01T00:00:01Z|META|branch-context|info|base=develop;integration=;source=default;ticket=feat/t-2;uat-policy=per-ticket;merge-policy=' \
  >"$SB/logs/T-ENV-2-pipeline.log"
out=$(_pre T-ENV-2)
check "older line: no resolve" "0" "$(wc -l <"$SB/calls" | tr -d ' ')"
check "older line: TICKET_ENV empty" "" "$(_field "$out" TICKET_ENV)"
check "older line: env file TICKET_ENV empty" "1" \
  "$(grep -c '^export TICKET_ENV=""$' "$TICKET_TMP_DIR/ticket-auto-T-ENV-2-env.sh")"
detect=$(cd "$SB" && CLAUDE_SKILLS_LIB="$LIB_DIR" env -u LINEAR_API_KEY bash "$DETECT" T-ENV-2 2>/dev/null)
check "older line: detect-resume TICKET_ENV empty" "1" "$(grep -c '^  TICKET_ENV: *$' <<<"$detect")"
rm -rf "$SB"

echo "=== empty and unset setting: the same env file ==="
_sandbox ""
REPO_ENV_BRANCHES='' _pre T-ENV-3 >/dev/null
cp "$TICKET_TMP_DIR/ticket-auto-T-ENV-3-env.sh" "$TMP/empty.env"
rm -rf "$SB/logs"/* "$TICKET_TMP_DIR/ticket-auto-T-ENV-3-env.sh"
env -u REPO_ENV_BRANCHES bash -c "cd '$SB' && bash '$SB/lib/ticket-preamble.sh' TICKET_ID=T-ENV-3 PROJECT_DIR='$SB' SKIP_PREFLIGHT=true" >/dev/null
check "unset and empty give byte-identical env files" "same" \
  "$(cmp -s "$TMP/empty.env" "$TICKET_TMP_DIR/ticket-auto-T-ENV-3-env.sh" && echo same || echo differ)"
check "the empty case's env= is empty" "1" "$(grep -c ';merge-policy=;env=$' "$SB/logs/T-ENV-3-pipeline.log")"
rm -rf "$SB"

echo ""
echo "=== Results: $((PASS + FAIL)) tests, $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
