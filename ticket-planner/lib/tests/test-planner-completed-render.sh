#!/usr/bin/env bash
# test-planner-completed-render.sh — planner_completed_render (DET-PL-4):
# COMPLETED.md is rendered in bash from the state log and epic manifest, and the
# Completed prompt runs the renderer instead of asking the agent to write it.
#
# Run: bash ticket-planner/lib/tests/test-planner-completed-render.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-completed.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT
REPOS_ROOT="$TMPDIR"
export REPOS_ROOT
# No installed plugin cache: ticket-auto-pipeline's libs resolve to this
# checkout (the unevaluated-tickets warning sources them, seam-gate-safety G5).
export HOME="$TMPDIR/home"
mkdir -p "$HOME"

PASS=0
FAIL=0
pass() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
fail() {
  echo "  FAIL $1: $2"
  FAIL=$((FAIL + 1))
}
has() { grep -qF -- "$2" <<<"$1"; }

# Fake fleet-features.sh: prints FLEET_AUTO_DISPATCH=$FAKE_DISPATCH, never env-driven in prod.
FAKE_FF="$TMPDIR/fleet-features.sh"
cat >"$FAKE_FF" <<'EOF'
printf '{"flags":[{"name":"FLEET_AUTO_DISPATCH","value":"%s","source":"settings.local.json"}]}\n' "$FAKE_DISPATCH"
EOF
export FLEET_FEATURES_SH="$FAKE_FF"

# Fixture: all 11 phases, Specify retried, 3 created + 1 idempotent skip (intent files),
# one accepted Crosscheck finding, one test-data advisory.
mk_log() {
  local id="$1" dir
  dir="$TMPDIR/.ticket-auto/initiatives/$id"
  mkdir -p "$dir/artifacts"
  {
    echo "2026-01-01T00:00:00Z|META|schema|start|1"
    echo "2026-01-01T00:00:01Z|META|idea|start|Add CSV export"
    local i=10 p
    for p in Appraisal Discovery Architecture Specify Review Consensus Crosscheck EpicGen TicketGen Refinement Completed; do
      echo "2026-01-01T00:${i}:00Z|$p|main|start|go"
      if [ "$p" = Specify ]; then
        echo "2026-01-01T00:${i}:30Z|$p|main|fail|retry"
        echo "2026-01-01T00:${i}:40Z|$p|main|start|again"
      fi
      [ "$p" = Completed ] || echo "2026-01-01T00:${i}:50Z|$p|main|done|ok"
      [ "$p" != EpicGen ] || echo "2026-01-01T00:${i}:55Z|EpicGen|create|done|EPIC_ID=WIL-9"
      [ "$p" != Crosscheck ] || echo "2026-01-01T00:${i}:20Z|META|crosscheck|accepted|CARVE_SCOPE_LOST documented rescope"
      i=$((i + 1))
    done
    echo "2026-01-01T00:30:00Z|META|ticketgen|step|Created WIL-10: A"
    echo "2026-01-01T00:30:01Z|META|ticketgen|step|Created WIL-11: B"
    echo "2026-01-01T00:30:02Z|META|ticketgen|step|Created WIL-12: C"
    echo "2026-01-01T00:30:03Z|META|ticketgen|done|3 tickets created, 1 skipped (idempotent), 0 failed"
    echo "2026-01-01T00:31:00Z|META|refinement-testdata|warn|WIL-10 TEST_DATA_GAP: \"q\" — no user [abcd1234]"
  } >"$dir/state.log"
  mkdir -p "$TMPDIR/.ticket-auto/initiatives/WIL-9/epic"
  echo '{"children":["WIL-10","WIL-11","WIL-12","WIL-13"]}' >"$TMPDIR/.ticket-auto/initiatives/WIL-9/epic/manifest.json"
  # The facts COMPLETED.md reads (seam-bash-derives slice 2): Epic Gen's and
  # TicketGen's intent files, one spec per ticket. WIL-13 was created by an
  # earlier TicketGen run (the idempotent skip), so it was created first.
  mkdir -p "$dir/.intents" "$dir/artifacts/specs"
  intent "$dir/.intents/epic-${id}.json" "epic-${id}" WIL-9 2026-01-01T00:17:55Z
  local s n=10 t
  for s in a b c; do
    intent "$dir/.intents/ticket-${s}.json" "ticket-${s}" "WIL-${n}" "2026-01-01T00:30:0$((n - 10))Z"
    n=$((n + 1))
  done
  intent "$dir/.intents/ticket-d.json" ticket-d WIL-13 2025-12-31T00:00:00Z
  for t in a b c d; do printf '# %s\n' "$t" >"$dir/artifacts/specs/${t}.md"; done
  printf '# Index\n' >"$dir/artifacts/specs/INDEX.md"
}

# intent <file> <key> <linear_id> <created_at> — a created entity's intent file.
intent() {
  jq -nc --arg k "$2" --arg id "$3" --arg at "$4" \
    '{entity_key: $k, linear_id: $id, created_at: $at, status: "created"}' >"$1"
}

echo "--- happy path ---"
mk_log INIT-A
out=$(FAKE_DISPATCH=false planner_completed_render INIT-A)
doc=$(cat "$TMPDIR/.ticket-auto/initiatives/INIT-A/artifacts/COMPLETED.md")
has "$out" "COMPLETED_TICKETS=4" && pass "prints 4 tickets (3 created + 1 skip)" || fail "ticket count" "$out"
has "$out" "COMPLETED_EPIC=WIL-9" && pass "prints the epic" || fail "epic" "$out"
for h in "## Initiative" "## Tickets Created" "## Epic" "## Execution Status" "## Phase Timeline" "## Warnings"; do
  has "$doc" "$h" && pass "heading $h" || fail "heading $h" "missing"
done
has "$doc" "- WIL-13" && pass "manifest child without a Created line listed" || fail "WIL-13" "missing"
has "$doc" "**Idea:** Add CSV export" && pass "idea from the log" || fail "idea" "missing"
rows=$(grep -c '^| [A-Z][A-Za-z]* | 2026' <<<"$doc" || true)
[ "$rows" -eq 11 ] && pass "11 timeline rows" || fail "timeline rows" "$rows"
has "$doc" "| Specify | 2026-01-01T00:13:00Z | 2026-01-01T00:13:50Z |" && pass "retried phase: first start, last done" || fail "retry row" "$(grep Specify <<<"$doc")"
has "$doc" "| Completed | 2026-01-01T00:20:00Z | - |" && pass "Completed in progress has no end" || fail "Completed row" "missing"
has "$doc" "Crosscheck accepted by operator: CARVE_SCOPE_LOST documented rescope" && pass "accepted reason quoted" || fail "accepted" "missing"
has "$doc" "WIL-10 TEST_DATA_GAP" && pass "test-data advisory listed" || fail "advisory" "missing"
has "$doc" "WARNING: FLEET_AUTO_DISPATCH is not true" && pass "dispatch-off warning" || fail "dispatch warning" "missing"
has "$doc" "(source: settings.local.json)" && pass "dispatch source named" || fail "dispatch source" "missing"

echo "--- determinism ---"
FAKE_DISPATCH=false planner_completed_render INIT-A >/dev/null
[ "$doc" = "$(cat "$TMPDIR/.ticket-auto/initiatives/INIT-A/artifacts/COMPLETED.md")" ] &&
  pass "re-render byte-identical" || fail "determinism" "differs"

echo "--- no warnings ---"
mk_log INIT-B
sed -i '/accepted\|refinement-testdata/d' "$TMPDIR/.ticket-auto/initiatives/INIT-B/state.log"
FAKE_DISPATCH=true planner_completed_render INIT-B >/dev/null
doc=$(cat "$TMPDIR/.ticket-auto/initiatives/INIT-B/artifacts/COMPLETED.md")
grep -A1 '^## Warnings' <<<"$doc" | grep -qx 'None.' && pass "no warnings -> None." || fail "None." "$doc"
has "$doc" "WARNING:" && fail "dispatch on" "warned anyway" || pass "dispatch on: no warning"

echo "--- UI foundation warns of the latest Crosscheck run (planner-ui-foundation) ---"
UIF_MSG="UI_FOUNDATION_MISSING 2 UI specs (order-detail, order-list) and no foundation answer"
# Shown: the latest run logged the warn. Another warn code of the same run and
# a UI foundation warn written before any Crosscheck start are not listed.
mk_log INIT-U1
ulog="$TMPDIR/.ticket-auto/initiatives/INIT-U1/state.log"
{
  echo "2026-01-01T00:39:00Z|META|crosscheck|warn|info UI_FOUNDATION_DUPLICATE written before any run"
  echo "2026-01-01T00:40:00Z|Crosscheck|check|start|running checks"
  echo "2026-01-01T00:40:01Z|META|crosscheck|warn|info ${UIF_MSG}"
  echo "2026-01-01T00:40:02Z|META|crosscheck|warn|info CONTRACT_UNDEFINED some other warn"
  echo "2026-01-01T00:40:03Z|Crosscheck|check|done|clean (2 warn, 0 accepted)"
} >>"$ulog"
FAKE_DISPATCH=true planner_completed_render INIT-U1 >/dev/null
doc=$(cat "$TMPDIR/.ticket-auto/initiatives/INIT-U1/artifacts/COMPLETED.md")
warnings=$(sed -n '/^## Warnings/,/^State log:/p' <<<"$doc")
has "$warnings" "- Crosscheck warning (did not block): ${UIF_MSG}" && pass "latest-run warn: code and message in Warnings" || fail "UI warn shown" "$warnings"
has "$warnings" "CONTRACT_UNDEFINED" && fail "other warn codes" "listed" || pass "other warn codes stay in the log only"
has "$warnings" "UI_FOUNDATION_DUPLICATE" && fail "warn outside a run" "listed" || pass "a warn before the run's start marker is not listed"
[ "$(grep -c 'UI_FOUNDATION_MISSING' <<<"$warnings")" -eq 1 ] && pass "listed once" || fail "listed once" "$warnings"
# Fixed: an earlier run logged the warn, the latest run did not.
mk_log INIT-U2
ulog="$TMPDIR/.ticket-auto/initiatives/INIT-U2/state.log"
{
  echo "2026-01-01T00:40:00Z|Crosscheck|check|start|running checks"
  echo "2026-01-01T00:40:01Z|META|crosscheck|warn|info ${UIF_MSG}"
  echo "2026-01-01T00:40:03Z|Crosscheck|check|done|clean (1 warn, 0 accepted)"
  echo "2026-01-01T00:50:00Z|Crosscheck|check|start|running checks"
  echo "2026-01-01T00:50:03Z|Crosscheck|check|done|clean (0 warn, 0 accepted)"
} >>"$ulog"
FAKE_DISPATCH=true planner_completed_render INIT-U2 >/dev/null
doc=$(cat "$TMPDIR/.ticket-auto/initiatives/INIT-U2/artifacts/COMPLETED.md")
has "$doc" "UI_FOUNDATION_" && fail "fixed warn" "still listed" || pass "a warn the latest run no longer logs is not listed"
has "$doc" "Crosscheck accepted by operator: CARVE_SCOPE_LOST" && pass "accepted lines are still read from the whole log" || fail "accepted" "missing"

echo "--- design map (planner-ui-foundation-and-design-map) ---"
# No UI spec (the specs of mk_log have no Navigation Path): no section, and
# INDEX.md is left as it was.
doc=$(cat "$TMPDIR/.ticket-auto/initiatives/INIT-U2/artifacts/COMPLETED.md")
has "$doc" "## Design map" && fail "no UI spec" "section written" || pass "no UI spec: no Design map section"
[ "$(cat "$TMPDIR/.ticket-auto/initiatives/INIT-U2/artifacts/specs/INDEX.md")" = "# Index" ] &&
  pass "no UI spec: INDEX.md untouched" || fail "INDEX.md" "changed"
# Three UI specs, tickets created for two of them (a, b); ui-c has none.
mk_log INIT-M
M="$TMPDIR/.ticket-auto/initiatives/INIT-M"
ui_spec() {
  printf '# Spec: %s\n\n## Labels\nfeature\n\n## Scope\n\n| Layer | Service | Area |\n| ----- | ------- | ---- |\n| FE | web | `web/src/%s.tsx` |\n\n## Navigation Path\n\n1. Sign in.\n2. Open page %s.\n\n## Design reference\n\n**Design:** `%s.png`\n\n| Region | Decision |\n| ------ | -------- |\n| Header | match |\n' \
    "$1" "$1" "$1" "$1" >"$M/artifacts/specs/$1.md"
}
ui_spec a
ui_spec b
ui_spec ui-c
out=$(FAKE_DISPATCH=true planner_completed_render INIT-M)
doc=$(cat "$M/artifacts/COMPLETED.md")
idx=$(cat "$M/artifacts/specs/INDEX.md")
has "$out" "COMPLETED_TICKETS=4" && pass "design map: stdout keys unchanged" || fail "stdout" "$out"
has "$doc" "## Design map" && pass "Design map section written" || fail "Design map" "missing"
for where in doc idx; do
  has "${!where}" "| Open page a. | a.png | a | WIL-10 |" && pass "$where: created ticket id (a)" || fail "$where row a" "${!where}"
  has "${!where}" "| Open page b. | b.png | b | WIL-11 |" && pass "$where: created ticket id (b)" || fail "$where row b" "${!where}"
  has "${!where}" "| Open page ui-c. | ui-c.png | ui-c | - |" && pass "$where: no ticket gives -" || fail "$where row ui-c" "${!where}"
done
[ "$(sed -n '/^## Design map$/,/^## Epic$/p' <<<"$doc" | grep -c '^|')" -eq 5 ] &&
  pass "section holds the header, the separator and three rows" || fail "section rows" "$doc"
[ "$(grep -n '^## ' <<<"$doc" | cut -d: -f2- | paste -sd, -)" = "## Initiative,## Tickets Created,## Design map,## Epic,## Execution Status,## Phase Timeline,## Warnings" ] &&
  pass "section sits after Tickets Created, before Epic" || fail "section order" "$(grep '^## ' <<<"$doc")"
has "$idx" "# Index" && pass "INDEX.md keeps its own lines" || fail "INDEX.md" "$idx"
has "$idx" "$TMPDIR" && fail "INDEX.md" "absolute path" || pass "no absolute path in INDEX.md"
FAKE_DISPATCH=true planner_completed_render INIT-M >/dev/null
[ "$doc" = "$(cat "$M/artifacts/COMPLETED.md")" ] && [ "$idx" = "$(cat "$M/artifacts/specs/INDEX.md")" ] &&
  pass "re-render: both files byte-identical" || fail "re-render" "differs"
[ "${SCRIPT_DIR}" = "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" ] && ! declare -f design_ref_parse >/dev/null 2>&1 &&
  pass "the pipeline library stays out of the renderer's shell" || fail "leak" "SCRIPT_DIR or design_ref_parse changed"

echo "--- facts come from the intent files, not status-line messages ---"
mk_log INIT-D
D="$TMPDIR/.ticket-auto/initiatives/INIT-D"
# Messages that disagree with the intents: they are free text now.
sed -i 's/EPIC_ID=WIL-9$/EPIC_ID=WIL-99/; s/|3 tickets created, 1 skipped (idempotent), 0 failed$/|9 tickets created, 0 skipped (idempotent), 2 failed/; s/Created WIL-12: C/Created WIL-98: C/' "$D/state.log"
out=$(FAKE_DISPATCH=true planner_completed_render INIT-D)
doc=$(cat "$D/artifacts/COMPLETED.md")
has "$out" "COMPLETED_EPIC=WIL-9" && ! has "$out" "WIL-99" && pass "epic id from the epic intent" || fail "epic intent" "$out"
has "$out" "COMPLETED_TICKETS=4" && pass "ticket count from the intents" || fail "intent count" "$out"
has "$doc" "- WIL-12" && ! has "$doc" "WIL-98" && pass "ticket ids from the intents" || fail "intent ids" "$doc"
! has "$doc" "failed" && pass "a status line's failed count is not a warning" || fail "failed count" "$doc"
[ "$(sed -n '/^## Tickets Created/,/^$/p' <<<"$doc" | grep '^- ' | tr '\n' ' ')" = "- WIL-13 - WIL-10 - WIL-11 - WIL-12 " ] &&
  pass "tickets in creation order" || fail "ticket order" "$(sed -n '/^## Tickets Created/,/^$/p' <<<"$doc")"

echo "--- a spec without a created ticket is a warning ---"
printf '# e\n' >"$D/artifacts/specs/e.md"
jq -nc '{entity_key: "ticket-e", status: "intent"}' >"$D/.intents/ticket-e.json"
FAKE_DISPATCH=true planner_completed_render INIT-D >/dev/null
doc=$(cat "$D/artifacts/COMPLETED.md")
has "$doc" "- Specs with no created ticket: e" && has "$doc" "4 tickets" &&
  pass "spec e named, count unchanged" || fail "missing ticket warning" "$doc"

echo "--- failure: no created epic intent ---"
mk_log INIT-C
rm -f "$TMPDIR/.ticket-auto/initiatives/INIT-C/.intents/epic-INIT-C.json"
if FAKE_DISPATCH=true planner_completed_render INIT-C >/dev/null 2>&1; then
  fail "no epic intent" "rendered"
else
  [ ! -e "$TMPDIR/.ticket-auto/initiatives/INIT-C/artifacts/COMPLETED.md" ] &&
    pass "no epic intent -> rc 1, nothing written (the EPIC_ID line is not read)" || fail "no epic intent" "file written"
fi
jq -nc '{entity_key: "epic-INIT-C", status: "intent"}' >"$TMPDIR/.ticket-auto/initiatives/INIT-C/.intents/epic-INIT-C.json"
if FAKE_DISPATCH=true planner_completed_render INIT-C >/dev/null 2>&1; then
  fail "epic intent not created" "rendered"
else
  pass "an epic intent never marked created -> rc 1"
fi

echo "--- CLI ---"
FAKE_DISPATCH=true bash "${LIB_DIR}/planner-completed.sh" INIT-B | grep -q '^COMPLETED_TICKETS=4$' &&
  pass "CLI runs" || fail "CLI" "no output"

echo "--- prompt ---"
source "${LIB_DIR}/planner-phase-prompts.sh"
prompt=$(planner_prompt_completed INIT-A "idea" "$TMPDIR/.ticket-auto/initiatives/INIT-A")
has "$prompt" "planner-completed.sh" && pass "prompt runs the renderer" || fail "prompt renderer" "missing"
has "$prompt" "Write a completion summary" && fail "prompt" "still asks the agent to write it" || pass "prompt no longer hand-writes"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
