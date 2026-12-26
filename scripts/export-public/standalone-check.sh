#!/usr/bin/env bash
# standalone-check.sh — does the exported pipeline run with no other plugin?
# (openspec change plugin-repo-split, design D3; task 5.3)
#
# Reads a folder that scripts/export-public.sh built. It installs the plugin
# from that folder, and nothing else, into a new empty Claude home, and runs
# what runs without a model and without a network:
#
#   hooks      every SessionStart hook of plugin.json, then every other hook
#   env-check  the script behind /ticket-env-check
#   create     ticket-create for one stub ticket (STUB-1)
#   router     the ticket-auto router's own steps for that ticket: preamble,
#              detect-resume, the planned pre-check, the claim, the plan
#              commit and the entry gate, which must give a verdict
#   after      the steps after the entry gate that need no model: post-spawn,
#              the outcome label check, the phase inspector, the
#              implement-complete transition, verify carry, the verify retry
#              decision, the retro check and finalize
#   tests      the plugin's own tests, with the folder's scripts/run-tests.sh
#
# curl and gh are stubs (standalone/curl-stub.sh, standalone/gh-stub.sh), so
# the tracker answers from fixed text and nothing leaves the machine. The
# process environment is emptied: only HOME, PATH and the stub's settings are
# passed. The real ~/.claude is never read or written.
#
# A step fails when its exit code is not one the step may give, when a file
# it must write is not there, or when its output names a plugin that is not
# installed as missing (MISSING_RE below). That last rule is the point of the
# check: a pipeline script that needs fleet-controller, ticket-planner or
# grill-me to run is fixed in the pipeline, never excluded from the export.
#
# Not covered: a phase that an agent runs, a real merge, a two-user
# deployment.
#
# Usage: standalone-check.sh [--tests fast|full|none] [--keep] <folder>
#   --tests fast  (default) the tests listed in fast-tests.txt
#   --tests full  every command of the folder's scripts/test-commands.txt.
#                 For CI: it runs for a long time and loads every core
#   --tests none  no tests
#   --keep        keep the scratch home and print its path
#
# The scratch home is made under EXPORT_TMPDIR, else TMPDIR, else /tmp.
#
# Output: one PASS or FAIL line per step on stdout; a failed step's output
# follows it. Exit codes: 0 every step passed, 1 a step failed, 2 usage.
set -uo pipefail

PLUGIN="ticket-auto-pipeline"
MARKETPLACE="willard-pro"
TID="STUB-1"
OTHER_PLUGINS='fleet-controller|ticket-planner|grill-me|fleetd'
MISSING_RE="($OTHER_PLUGINS)[^|]*(no such file|not found|not installed|cannot find|is missing|is required)|(no such file|not found|not installed|cannot find)[^|]*($OTHER_PLUGINS)"

usage() {
  echo "usage: standalone-check.sh [--tests fast|full|none] [--keep] <folder>" >&2
  exit 2
}

TESTS=fast
KEEP=0
TREE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --tests)
    [ "$#" -ge 2 ] || usage
    TESTS="$2"
    shift
    ;;
  --keep) KEEP=1 ;;
  -*) usage ;;
  *)
    [ -z "$TREE" ] || usage
    TREE="$1"
    ;;
  esac
  shift
done
case "$TESTS" in fast | full | none) ;; *) usage ;; esac
if [ -z "$TREE" ] || [ ! -f "$TREE/$PLUGIN/.claude-plugin/plugin.json" ]; then
  echo "standalone-check.sh: no $PLUGIN/.claude-plugin/plugin.json under '${TREE:-}'" >&2
  usage
fi
TREE="$(cd "$TREE" && pwd)"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in standalone/curl-stub.sh standalone/gh-stub.sh standalone/ticket-body.md fast-tests.txt; do
  [ -f "$HERE/$f" ] || {
    echo "standalone-check.sh: missing: $HERE/$f" >&2
    exit 2
  }
done

BASE="${EXPORT_TMPDIR:-${TMPDIR:-/tmp}}"
mkdir -p "$BASE"
H="$(mktemp -d "$BASE/standalone-home.XXXXXX")"
cleanup() {
  if [ "$KEEP" -eq 1 ]; then echo "standalone-check.sh: the scratch home is kept in $H" >&2; else rm -rf "$H"; fi
}
trap cleanup EXIT

VERSION="$(jq -r '.version' "$TREE/$PLUGIN/.claude-plugin/plugin.json")"
ROOT="$H/.claude/plugins/cache/$MARKETPLACE/$PLUGIN/$VERSION"
W="$H/work"
SK="$H/.claude/skills"
LOG="$W/logs/$TID-pipeline.log"
HB="$W/logs/$TID-heartbeat.log"
OUT="$H/out"
mkdir -p "$ROOT" "$W" "$H/bin" "$H/tmp" "$H/none" "$OUT"
chmod 700 "$H/tmp"

# The install: the plugin's folder in the plugin cache and its install record,
# as `claude plugin install` leaves them. No other plugin is there.
cp -a "$TREE/$PLUGIN/." "$ROOT/"
jq -n --arg k "$PLUGIN@$MARKETPLACE" --arg p "$ROOT" --arg v "$VERSION" \
  '{version: 2, plugins: {($k): [{scope: "user", installPath: $p, version: $v,
    installedAt: "2026-01-01T00:00:00.000Z", lastUpdated: "2026-01-01T00:00:00.000Z"}]}}' \
  >"$H/.claude/plugins/installed_plugins.json"
cp "$HERE/standalone/curl-stub.sh" "$H/bin/curl"
cp "$HERE/standalone/gh-stub.sh" "$H/bin/gh"
chmod +x "$H/bin/curl" "$H/bin/gh"
cp "$HERE/standalone/ticket-body.md" "$H/ticket-body.md"
printf '# CLAUDE.md\nREPOS_ROOT: %s\nLOCAL_URL: http://localhost:5173\nUAT_URL: https://staging.example.invalid\n' "$W" >"$W/CLAUDE.md"

# run <cmd...> — in the workspace, with an emptied environment.
run() {
  (
    cd "$W" || exit 97
    exec env -i HOME="$H" PATH="$H/bin:/usr/local/bin:/usr/bin:/bin" LANG=C.UTF-8 \
      REPOS_ROOT="$W" TICKET_TMP_DIR="$H/tmp" LINEAR_API_KEY=stub-linear \
      GITHUB_PERSONAL_ACCESS_TOKEN=stub-github ENV_CHECK_JGIT_LOCK_ROOT="$H/none" \
      STANDALONE_CALLS="$H/stub-calls.log" STANDALONE_BODY="$H/ticket-body.md" \
      CLAUDE_PLUGIN_ROOT="$ROOT" HB_LOG_FILE="$HB" LOG_FILE="$LOG" \
      GIT_AUTHOR_NAME=stub GIT_AUTHOR_EMAIL=stub@example.invalid \
      GIT_COMMITTER_NAME=stub GIT_COMMITTER_EMAIL=stub@example.invalid \
      timeout "${STANDALONE_STEP_TIMEOUT:-300}" "$@"
  )
}

PASS=0
FAIL=0
N=0
# step <name> <allowed exit codes, space-separated> <must-exist file or ""> <must-match ERE or ""> <cmd...>
step() {
  local name="$1" codes="$2" must="$3" want="$4" rc=0 why="" out
  shift 4
  N=$((N + 1))
  out="$OUT/$(printf '%02d' "$N").txt"
  run "$@" >"$out" 2>&1 </dev/null || rc=$?
  case " $codes " in *" $rc "*) ;; *) why="exit $rc (allowed: $codes)" ;; esac
  if [ -z "$why" ] && [ -n "$must" ] && [ ! -e "$must" ]; then why="did not write $must"; fi
  if [ -z "$why" ] && [ -n "$want" ] && ! grep -qE -e "$want" "$out"; then why="output has no '$want'"; fi
  if [ -z "$why" ] && grep -qiE -e "$MISSING_RE" "$out"; then
    why="names a plugin that is not installed: $(grep -iE -m1 -e "$MISSING_RE" "$out" | cut -c1-200)"
  fi
  if [ -z "$why" ]; then
    echo "PASS  $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL  $name: $why"
    tail -n 15 "$out" | sed 's/^/      /'
    FAIL=$((FAIL + 1))
  fi
}

# ── hooks: a new session ─────────────────────────────────────────────────────
PJ="$ROOT/.claude-plugin/plugin.json"
while IFS= read -r h; do
  [ -n "$h" ] || continue
  h="${h//\$\{CLAUDE_PLUGIN_ROOT\}/$ROOT}"
  # trust-ok: the path is a hook that the plugin under test declares in its own plugin.json; running it is the check
  step "hook SessionStart ${h##*/}" "0" "" "" bash "$h"
done < <(jq -r '.hooks.SessionStart[]?.hooks[]?.command' "$PJ")
step "session sync wrote the shared scripts" "0" "$SK/lib/ticket-preamble.sh" "" test -f "$SK/lib/.sync-$PLUGIN.json"

# ── env-check ────────────────────────────────────────────────────────────────
# Exit 1 or 2 is a report of missing settings, which a scratch home has.
step "ticket-env-check" "0 1 2" "$H/env-check.txt" "" bash "$SK/lib/env-check.sh" --summary-file "$H/env-check.txt"
if [ -f "$H/env-check.txt" ]; then
  N=$((N + 1))
  if grep -q -e '---BEGIN_VARS---' "$H/env-check.txt" && ! grep -iE -e "^[^|]*\\|(missing|fail)\\|.*($OTHER_PLUGINS)" "$H/env-check.txt" >"$OUT/env-rows.txt"; then
    echo "PASS  ticket-env-check rows name no missing plugin"
    PASS=$((PASS + 1))
  else
    echo "FAIL  ticket-env-check rows name no missing plugin"
    sed 's/^/      /' "$OUT/env-rows.txt"
    FAIL=$((FAIL + 1))
  fi
fi

# ── ticket-create ────────────────────────────────────────────────────────────
MANIFEST="$W/.ticket-auto/initiatives/_adhoc/tickets/$TID/planner/manifest.json"
step "ticket-create" "0" "$MANIFEST" "\"identifier\":\"$TID\"" bash "$SK/ticket-create/create.sh" \
  --type chore --kind enabler --title "Remove the unused legacy-report build profile" --body-file "$H/ticket-body.md"

# ── the router, to its first gate ────────────────────────────────────────────
step "router preamble" "0" "$LOG" "TICKET_PREAMBLE_RESULT" bash "$SK/lib/ticket-preamble.sh" \
  "TICKET_ARG=$TID --auto" NEW_RUN=true ANNOUNCE_START=true
step "detect-resume" "0" "" "RESUME_STEP: +STEP_1" bash "$SK/ticket-detect-resume/detect-resume.sh" "$TID"
step "planned pre-check" "0" "" "" bash "$SK/lib/gate-check.sh" "$TID" "$LOG" "$HB" --mode planned
step "claim (appraise-start)" "0" "" "CLAIMED=" bash "$SK/lib/appraise-claim.sh" --log-file "$LOG" "$TID" --router
step "plan commit" "0" "" "PLAN_COMMIT=" bash "$SK/lib/plan-commit.sh" "$TID" --log-file "$LOG"
# 0 approved, 1 held, 2 gate-stop: each is a verdict. A stub ticket with no
# appraisal is stopped, which is the true answer.
step "entry gate" "0 1 2" "" "" bash "$SK/lib/gate-check.sh" "$TID" "$LOG" "$HB" --mode entry
N=$((N + 1))
if grep -qE -e '\|GATE\|gate\|start\|' "$LOG" 2>/dev/null && grep -qE -e '\|META\|(gate-stop|gate-result|gate-held)\||\|GATE\|gate\|(done|waiting|fail)\|' "$LOG"; then
  echo "PASS  entry gate wrote a verdict to the pipeline log"
  PASS=$((PASS + 1))
else
  echo "FAIL  entry gate wrote a verdict to the pipeline log"
  FAIL=$((FAIL + 1))
fi

# ── after the entry gate, as far as it runs without a model ──────────────────
step "post-spawn IMPLEMENT" "0" "" "RETURN_COMPLETENESS_STATUS=" bash "$SK/lib/router-step.sh" post-spawn IMPLEMENT "$TID" --log-file "$LOG" --repos-root "$W"
# 1: no outcome line, true for a ticket no agent implemented.
step "outcome label check" "0 1" "" "" bash "$SK/lib/outcome-label-check.sh" "$TID" "$LOG"
step "phase inspector" "0" "" "PHASE_INSPECTOR_" bash "$SK/lib/router-step.sh" inspector IMPLEMENT "$TID" --log-file "$LOG"
step "flow implement-complete" "0" "" "FLOW_RC=0" bash "$SK/lib/flow-run.sh" --log-file "$LOG" "$TID" implement-complete
step "verify carry" "0" "" "VERIFY_CARRY=" bash "$SK/lib/verify-carry.sh" check "$TID" --log-file "$LOG"
step "verify retry decision" "0" "" "VERIFY_DECISION=" bash "$SK/lib/verify-retry-decide.sh" "$LOG"
step "retro check" "0" "" "NEEDS_RETRO=" bash "$SK/lib/router-step.sh" retro-check --log-file "$LOG" --hb-log-file "$HB"
step "finalize" "0" "" "" bash "$SK/lib/pipeline-finalize.sh" "$TID" 0 "$LOG"
N=$((N + 1))
if [ -f "$LOG" ] && ! grep -iE -e "$MISSING_RE" "$LOG" >"$OUT/log-missing.txt"; then
  echo "PASS  the pipeline log names no missing plugin"
  PASS=$((PASS + 1))
else
  echo "FAIL  the pipeline log names no missing plugin"
  cut -c1-240 "$OUT/log-missing.txt" 2>/dev/null | sed 's/^/      /'
  FAIL=$((FAIL + 1))
fi

# ── the other hooks ──────────────────────────────────────────────────────────
# Each gets an empty event on stdin, as a session with nothing to report.
while IFS=$'\t' read -r event h; do
  [ -n "$h" ] || continue
  h="${h//\$\{CLAUDE_PLUGIN_ROOT\}/$ROOT}"
  step "hook $event ${h##*/}" "0" "" "" bash -c 'echo "{}" | bash "$1"' _ "$h"
done < <(jq -r '.hooks | to_entries[] | select(.key != "SessionStart") | .key as $e | .value[]?.hooks[]? | [$e, .command] | @tsv' "$PJ")

# ── the plugin's own tests ───────────────────────────────────────────────────
if [ "$TESTS" != none ]; then
  if [ ! -f "$TREE/scripts/run-tests.sh" ] || [ ! -f "$TREE/scripts/test-commands.txt" ]; then
    N=$((N + 1))
    echo "FAIL  tests: the folder has no scripts/run-tests.sh or scripts/test-commands.txt"
    FAIL=$((FAIL + 1))
  else
    ONLY=()
    if [ "$TESTS" = fast ]; then
      while IFS= read -r t || [ -n "$t" ]; do
        case "$t" in '' | '#'*) continue ;; esac
        ONLY+=("$t")
      done <"$HERE/fast-tests.txt"
    fi
    # The tests run from a copy, so nothing they write lands in the folder
    # that is published.
    mkdir -p "$H/test-home" "$H/test-tmp"
    cp -a "$TREE" "$H/tree"
    rm -rf "$H/tree/.git"
    N=$((N + 1))
    rc=0
    (
      cd "$H/tree" || exit 97
      exec env -i HOME="$H/test-home" PATH="/usr/local/bin:/usr/bin:/bin" LANG=C.UTF-8 \
        TEST_JOBS="${TEST_JOBS:-2}" TEST_LOG_DIR="$H/test-logs" TMPDIR="$H/test-tmp" \
        bash scripts/run-tests.sh "${ONLY[@]}"
    ) >"$OUT/tests.txt" 2>&1 </dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "PASS  tests ($TESTS): $(tail -n 1 "$OUT/tests.txt")"
      PASS=$((PASS + 1))
    else
      echo "FAIL  tests ($TESTS): exit $rc"
      grep -E -e '^(FAIL|run-tests.sh:)' "$OUT/tests.txt" | cut -c1-240 | sed 's/^/      /'
      FAIL=$((FAIL + 1))
    fi
  fi
fi

echo "standalone-check.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
