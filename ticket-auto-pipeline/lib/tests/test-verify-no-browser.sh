#!/usr/bin/env bash
# test-verify-no-browser.sh — the no-browser switch (VERIFY_NO_BROWSER,
# plugin-repo-split D7): lib/verify-mode.sh's helpers, gate-check.sh
# Check 2.6b, hold-question.sh, detect-resume.sh's route back to the entry
# gate, and the refusal of ticket-reproduce and ticket-qa.
#
# Usage: bash test-verify-no-browser.sh
# -u (nounset) intentionally omitted (repo convention, see gate-check.sh).
set -eo pipefail

NB_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NB_LIB="$(cd "$NB_TEST_DIR/.." && pwd)"
NB_DETECT="$(cd "$NB_LIB/../skills/ticket-detect-resume" && pwd)/detect-resume.sh"
NB_TID="CRE-47"

unset LOG_FILE TAP_LOG HB_LOG_FILE CLAUDE_LOG_FILE REPOS_ROOT FLEET_WORKER_PID FLEET_GENERATION \
  TICKETS_ROOT CLAUDE_PLUGIN_ROOT VERIFY_NO_BROWSER TICKET_ENV VERIFY_AC_TAGS

PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}

NB_PLAN_BROWSER=$'# Fix\n\n**User:** test@example.com\n\n## How to implement\n1. Navigate to /handover/\n2. Click Send button\n\n## Expected Behavior\n- Handover appears in list\n\n## Setup\n- Seed data: 3 handovers\n'
NB_PLAN_API=$'# Fix\n\nPOST /api/x returns 201.\n\n## Expected Behavior\n- The response carries the new id\n\n## Setup\n- Test data: one tenant\n'
NB_PLAN_BUILD=$'# Fix\n\n## Summary\nBump the parent POM dependency versions.\n\n## How to implement\n1. Run `mvn clean install`\n2. Confirm BUILD SUCCESS in CI logs\n'
# No browser word, no API word, no build word: nothing places it.
NB_PLAN_UNPLACED=$'# Fix\n\n**User:** test@example.com\n\n## How to implement\nChange line 42 of foo.js.\n\n## Expected Behavior\n- Result appears after save\n\n## Setup\n- Seed data: test fixture needed\n'
NB_CTX_PLAIN=$'# Test Ticket\n\n**Labels:** feature\n\n## Description\n1. Test acceptance criterion 1\n2. Test acceptance criterion 2\n'

echo "=== Part 1: verify-mode.sh helpers ==="
(
  # shellcheck source=/dev/null
  source "$NB_LIB/verify-mode.sh"
  verify_no_browser && echo "unset=on" || echo "unset=off"
  VERIFY_NO_BROWSER=false
  verify_no_browser && echo "false=on" || echo "false=off"
  VERIFY_NO_BROWSER=1
  verify_no_browser && echo "one=on" || echo "one=off"
  VERIFY_NO_BROWSER=true
  verify_no_browser && echo "true=on" || echo "true=off"
  echo "signal=$(verify_browser_need "$NB_PLAN_BROWSER" || echo none)"
  echo "stated=$(verify_browser_need $'Verify mode: browser\n'"$NB_PLAN_API" || echo none)"
  echo "unplaced=$(verify_browser_need "$NB_PLAN_UNPLACED" || echo none)"
  echo "empty=$(verify_browser_need "" || echo none)"
  echo "api=$(verify_browser_need "$NB_PLAN_API" || echo none)"
  echo "build=$(verify_browser_need "$NB_PLAN_BUILD" || echo none)"
  echo "stated-api=$(verify_browser_need $'Verify mode: api-only\n'"$NB_PLAN_BROWSER" || echo none)"
  echo "stated-diff=$(verify_browser_need $'**Verify mode:** diff-only\n'"$NB_PLAN_UNPLACED" || echo none)"
  echo "env-ticket=$(TICKET_ENV=staging verify_browser_need "$NB_PLAN_BROWSER" X-1 || echo none)"
  td=$(mktemp -d)
  printf '# T\n\n## Acceptance Criteria\n- [unit] the sum is right\n- [unit] the mean is right\n' >"$td/context.md"
  echo "all-unit-off=$(verify_browser_need "$NB_PLAN_UNPLACED" "" "$td" || echo none)"
  echo "all-unit-on=$(VERIFY_AC_TAGS=true verify_browser_need "$NB_PLAN_UNPLACED" "" "$td" || echo none)"
  rm -rf "$td"
  echo "note-unplaced=$(verify_no_browser_note unplaced simple-fix.md)"
  echo "note-signal=$(verify_no_browser_note signal)"
) >"${TMPDIR:-/tmp}/nb-part1.$$" 2>&1 || true
p1=$(cat "${TMPDIR:-/tmp}/nb-part1.$$")
rm -f "${TMPDIR:-/tmp}/nb-part1.$$"
_p1() { # name expected-line
  grep -qxF -- "$2" <<<"$p1" && _ok "$1" || _ko "$1: want [$2] in: $p1"
}
_p1 "switch: unset is off" "unset=off"
_p1 "switch: false is off" "false=off"
_p1 "switch: only the word true turns it on" "one=off"
_p1 "switch: true is on" "true=on"
_p1 "need: browser words" "signal=signal"
_p1 "need: a stated Verify mode: browser" "stated=stated"
_p1 "need: a ticket nothing places counts as browser" "unplaced=unplaced"
_p1 "need: an empty text counts as browser" "empty=unplaced"
_p1 "need: api-only is not browser" "api=none"
_p1 "need: build-only is not browser" "build=none"
_p1 "need: a stated api-only beats browser words" "stated-api=none"
_p1 "need: a stated diff-only places an unplaced ticket" "stated-diff=none"
_p1 "need: an environment ticket is build-only" "env-ticket=none"
_p1 "need: all [unit] criteria, VERIFY_AC_TAGS off: still browser" "all-unit-off=unplaced"
_p1 "need: all [unit] criteria, VERIFY_AC_TAGS on: build-only" "all-unit-on=none"
grep -q '^note-unplaced=.*VERIFY_NO_BROWSER=true.*host with a browser.*Verify mode: api-only.*states no mode and nothing in its text places it.*simple-fix.md' <<<"$p1" &&
  _ok "note: names both ways out, how to state the mode, and the plan file" || _ko "note-unplaced: $p1"
grep '^note-signal=' <<<"$p1" | grep -qv 'nothing in its text places it' &&
  _ok "note: no unplaced sentence for a ticket with browser words" || _ko "note-signal: $p1"

# ── Part 2: the entry gate ──────────────────────────────────────────────────
# _nb_gate <switch value or -> <plan text> [context text] — prints
#   VERDICT=pass | hold:<reason> | stop:<code> | rc=<n>, then the gate's lines.
_nb_gate() (
  local sw="$1" plan="$2" ctx="${3:-$NB_CTX_PLAIN}" ws td rc=0
  ws=$(mktemp -d)
  ws=$(cd "$ws" && pwd -P)
  td="$ws/$NB_TID--test"
  mkdir -p "$td" "$ws/home"
  export HOME="$ws/home" CLAUDE_SKILLS_LIB="$NB_LIB" TICKET_TMP_DIR="$ws/scratch"
  mkdir -m 700 "$ws/scratch"
  [ "$sw" = "-" ] || export VERIFY_NO_BROWSER="$sw"
  LOG_FILE="$ws/$NB_TID-pipeline.log"
  HB_LOG_FILE="$ws/$NB_TID-heartbeat.log"
  TICKET_ID="$NB_TID"
  {
    echo "2026-06-05T10:00:00Z|META|schema|info|1"
    echo "2026-06-05T10:00:00Z|META|title|info|ID:$NB_TID -- Test Ticket"
    echo "2026-06-05T10:00:00Z|META|autonomy|info|semi-auto"
    echo "2026-06-05T10:00:00Z|APPRAISE|appraise|done|complexity=simple"
    echo "2026-06-05T10:00:00Z|META|artifact|info|plan:$ws/simple-fix.md"
    echo "2026-06-05T10:00:00Z|EXEC|create-artifact|done|simple-fix"
  } >"$LOG_FILE"
  printf '%s' "$plan" >"$ws/simple-fix.md"
  printf '%s' "$ctx" >"$td/context.md"
  printf '## Complexity\n**Score:** simple\n\n## Readiness Critique\n**Score:** 75\n**Status:** CLEAR\n' >"$td/notes.md"

  # shellcheck source=/dev/null
  source "$NB_LIB/gate-check.sh"
  get_issue() { echo '{"id":"CRE-47","identifier":"CRE-47","title":"Test","labels":{"nodes":[]}}'; }
  _NB_TD="$td" _NB_WS="$ws"
  get_complexity() { echo simple; }
  export REPOS_ROOT="$ws/repos-root"
  mkdir -p "$REPOS_ROOT"
  cat >"$ws/mock-flow.sh" <<FLOWEOF
#!/usr/bin/env bash
if [ "\${2:-}" = "human-approve" ]; then
  source "$NB_LIB/manifest-write.sh"
  ensure_ticket_manifest "\$1" >/dev/null 2>&1 || exit 0
  set_ticket_approval "\$1" true policy >/dev/null 2>&1 || exit 0
  set_ticket_stage "\$1" Ready >/dev/null 2>&1 || exit 0
fi
exit 0
FLOWEOF
  chmod +x "$ws/mock-flow.sh"
  _resolve_flow_sh() { echo "$_NB_WS/mock-flow.sh"; }
  FLOW_SH="$ws/mock-flow.sh"
  resolve_ticket_dir() { echo "$_NB_TD"; }
  emit_event() { echo "$2|$3" >>"$_NB_WS/emit.log"; }
  ticket_manifest_exists() { return 1; }
  ticket_is_planned() { return 1; }

  set +e
  _gate_entry >/dev/null 2>&1
  rc=$?
  set -e
  if [ "$rc" = 0 ]; then
    echo "VERDICT=pass"
  elif [ "$rc" = 1 ] && [ -f "$ws/emit.log" ] && grep -q '^gate-held|' "$ws/emit.log"; then
    echo "VERDICT=hold:$(grep '^gate-held|' "$ws/emit.log" | tail -1 | cut -d'|' -f2- | jq -r '.reason')"
  elif [ "$rc" = 2 ]; then
    echo "VERDICT=stop:$(grep '|META|gate-stop|fail|' "$LOG_FILE" | tail -1 | cut -d'|' -f5 | cut -d' ' -f1)"
  else
    echo "VERDICT=rc=$rc"
  fi
  grep -E '\|GATE\|gate\|(done|fail)\|' "$LOG_FILE" | cut -d'|' -f2- || true
  grep -c '|META|gate-stop|' "$LOG_FILE" | sed 's/^/GATE_STOPS=/' || true
  rm -rf "$ws"
)

_nb_verdict() { sed -n 's/^VERDICT=//p' <<<"$1"; }

echo "=== Part 2: entry gate, switch off (nothing changes) ==="
for sw in - false 1; do
  out=$(_nb_gate "$sw" "$NB_PLAN_BROWSER")
  [ "$(_nb_verdict "$out")" = "pass" ] && ! grep -q 'verify needs a browser' <<<"$out" &&
    _ok "browser ticket passes with VERIFY_NO_BROWSER=$sw" || _ko "switch $sw, browser ticket: $out"
done
out=$(_nb_gate - "$NB_PLAN_UNPLACED")
[ "$(_nb_verdict "$out")" = "pass" ] && _ok "unplaced ticket passes with the switch unset" || _ko "switch unset, unplaced: $out"

echo "=== Part 2: entry gate, switch on, each mode ==="
out=$(_nb_gate true "$NB_PLAN_BROWSER")
[ "$(_nb_verdict "$out")" = "hold:verify-browser-forbidden" ] && _ok "browser: held with its own reason" || _ko "browser: $out"
grep -q '^GATE|gate|fail|held: verify needs a browser (mode=browser, signal) — ' <<<"$out" &&
  _ok "browser: the held line (prefix read by hold-question.sh, detect-resume.sh and fleet-notify.sh)" || _ko "browser held line: $out"
grep -q 'host with a browser.*Verify mode: api-only (or build-only, diff-only, live-backend).*simple-fix.md' <<<"$out" &&
  _ok "browser: the line names both ways out and the plan file" || _ko "browser note: $out"
grep -qx 'GATE_STOPS=0' <<<"$out" && _ok "browser: held, never failed (no gate-stop)" || _ko "browser gate-stop: $out"
[ "$(grep -c '|' <<<"$(grep 'held: verify needs a browser' <<<"$out")")" = 1 ] &&
  [ "$(grep 'held: verify needs a browser' <<<"$out" | tr -cd '|' | wc -c)" = 3 ] &&
  _ok "browser: the note adds no log field" || _ko "browser: pipes in the note: $out"
out=$(_nb_gate true $'Verify mode: browser\n'"$NB_PLAN_BROWSER")
grep -q 'held: verify needs a browser (mode=browser, stated)' <<<"$out" && _ok "a stated browser mode: held" || _ko "stated browser: $out"
out=$(_nb_gate true "$NB_PLAN_API")
[ "$(_nb_verdict "$out")" = "pass" ] && _ok "api-only (runs as live-backend): passes" || _ko "api-only: $out"
out=$(_nb_gate true "$NB_PLAN_BUILD")
[ "$(_nb_verdict "$out")" = "pass" ] && _ok "build-only: passes" || _ko "build-only: $out"
out=$(_nb_gate true $'Verify mode: diff-only\n\n# Fix\n\n## Expected Behavior\n- The README names the new flag\n')
[ "$(_nb_verdict "$out")" = "pass" ] && _ok "diff-only (runs as build-only): passes" || _ko "diff-only: $out"
out=$(_nb_gate true $'# Fix\n\nThe service must register with Eureka on startup.\n\n## Expected Behavior\n- Eureka lists the service as UP\n\n## Setup\n- Start the database before testing\n')
[ "$(_nb_verdict "$out")" = "pass" ] && _ok "live-backend: passes" || _ko "live-backend: $out"

echo "=== Part 2: entry gate, a ticket nothing places ==="
out=$(_nb_gate true "$NB_PLAN_UNPLACED")
[ "$(_nb_verdict "$out")" = "hold:verify-browser-forbidden" ] && _ok "unplaced: counts as browser, held" || _ko "unplaced: $out"
grep -q 'held: verify needs a browser (mode=browser, unplaced) — .*states no mode and nothing in its text places it' <<<"$out" &&
  _ok "unplaced: the note says so and how to state the mode" || _ko "unplaced note: $out"

echo "=== Part 2: a person's stated mode gets the ticket past the hold ==="
out=$(_nb_gate true $'Verify mode: api-only\n\n'"$NB_PLAN_UNPLACED")
[ "$(_nb_verdict "$out")" = "pass" ] && _ok "unplaced + Verify mode: api-only at the top of the plan: passes" || _ko "stated api-only: $out"
out=$(_nb_gate true $'Verify mode: api-only\n\n'"$NB_PLAN_BROWSER")
[ "$(_nb_verdict "$out")" = "pass" ] && _ok "browser words + Verify mode: api-only at the top of the plan: passes" || _ko "stated over signal: $out"
# The readiness hold comes first: a plan that says too little is told that.
out=$(_nb_gate true $'# Fix\n\n## How to implement\n1. Navigate to /handover/\n2. Click Send button\n')
[ "$(_nb_verdict "$out")" = "hold:verification-prerequisites-missing" ] &&
  _ok "a plan with missing prerequisites keeps its own hold" || _ko "readiness first: $out"

echo "=== Part 3: hold-question.sh ==="
(
  # shellcheck source=/dev/null
  source "$NB_LIB/verify-mode.sh"
  # shellcheck source=/dev/null
  source "$NB_LIB/hold-question.sh"
  [ "$(hold_question_reason verify-browser-forbidden)" = "$(verify_no_browser_reason)" ] && echo same-sentence
  ws=$(mktemp -d)
  log="$ws/X-1-pipeline.log"
  echo "2026-06-05T10:00:00Z|GATE|gate|fail|held: verify needs a browser (mode=browser, signal) — note" >"$log"
  echo "log-reason=$(hold_question_log_reason "$log")"
  echo "text=[$(hold_question_text X-1 verify-browser-forbidden "$log")]"
  echo "router=$(hold_question_router X-1 "$log")"
  rm -rf "$ws"
) >"${TMPDIR:-/tmp}/nb-part3.$$" 2>&1 || true
p3=$(cat "${TMPDIR:-/tmp}/nb-part3.$$")
rm -f "${TMPDIR:-/tmp}/nb-part3.$$"
grep -qx 'same-sentence' <<<"$p3" && _ok "reason sentence equals verify_no_browser_reason" || _ko "sentence: $p3"
grep -qx 'log-reason=verify-browser-forbidden' <<<"$p3" && _ok "the log's held line gives the reason" || _ko "log reason: $p3"
grep -qx 'text=\[\]' <<<"$p3" && _ok "no approval question for this hold" || _ko "text: $p3"
grep '^router=' <<<"$p3" | grep -q 'Gate held for X-1\. This ticket is checked in a browser.*the entry gate decides again' &&
  ! grep '^router=' <<<"$p3" | grep -q 'approve.sh' &&
  _ok "router text: the note, and no approve command" || _ko "router: $p3"
[ "$(bash "$NB_LIB/hold-question.sh" reason verify-browser-forbidden)" = "$(bash -c "source '$NB_LIB/verify-mode.sh'; verify_no_browser_reason")" ] &&
  _ok "CLI: reason verify-browser-forbidden" || _ko "CLI reason"

echo "=== Part 4: detect-resume.sh goes back to the entry gate ==="
_nb_resume() { # <last hold text> [approved-by-human]
  local tmp out
  tmp=$(mktemp -d)
  tmp=$(cd "$tmp" && pwd -P)
  mkdir -p "$tmp/logs" "$tmp/repos"
  {
    echo "2026-07-05T10:00:00Z|META|schema|info|1"
    echo "2026-07-05T10:00:00Z|META|autonomy|info|semi-auto"
    echo "2026-07-05T10:00:01Z|APPRAISE|appraise|done|complexity=simple"
    echo "2026-07-05T10:00:02Z|EXEC|create-artifact|done|simple-fix"
    echo "2026-07-05T10:00:03Z|GATE|gate|fail|$1"
  } >"$tmp/logs/NB-1-pipeline.log"
  out=$(cd "$tmp" && REPOS_ROOT="$tmp/repos" TICKET_TMP_DIR="$tmp/scratch" CLAUDE_SKILLS_LIB="$NB_LIB" \
    bash "$NB_DETECT" "NB-1" 2>/dev/null) || true
  rm -rf "$tmp"
  grep '^  RESUME_STEP:' <<<"$out" | sed -E 's/^  RESUME_STEP: *//'
}
got=$(_nb_resume "held: verify needs a browser (mode=browser, signal) — note")
[ "$got" = "STEP_2_5" ] && _ok "the no-browser hold resumes at the entry gate (semi-auto, no approval)" || _ko "resume: [$got]"
got=$(_nb_resume "held: complex ticket")
[ "$got" = "GATE_STILL_HELD" ] && _ok "another hold is still held, as before" || _ko "other hold: [$got]"

echo "=== Part 5: ticket-reproduce and ticket-qa refuse ==="
rc=0
out=$(bash "$NB_LIB/verify-mode.sh" browser-check reproduce 2>&1) || rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && _ok "browser-check: switch off, exit 0 and silent" || _ko "browser-check off: rc=$rc $out"
rc=0
out=$(VERIFY_NO_BROWSER=true bash "$NB_LIB/verify-mode.sh" browser-check qa 2>&1) || rc=$?
[ "$rc" = 3 ] && grep -q 'ticket-qa uses a browser.*VERIFY_NO_BROWSER=true.*host with a browser' <<<"$out" &&
  _ok "browser-check qa: switch on, exit 3 with the note" || _ko "browser-check qa: rc=$rc $out"
ws=$(mktemp -d)
rc=0
out=$(VERIFY_NO_BROWSER=true LOG_FILE="$ws/X-1-pipeline.log" bash "$NB_LIB/verify-mode.sh" browser-check reproduce --from-auto 2>/dev/null) || rc=$?
[ "$rc" = 3 ] && [ "$out" = "REPRODUCE_RESULT=BLOCKED" ] &&
  grep -q '|REPRODUCE|reproduce|done|BLOCKED: ticket-reproduce uses a browser' "$ws/X-1-pipeline.log" &&
  _ok "browser-check reproduce --from-auto: BLOCKED in the log, not a failure" || _ko "reproduce --from-auto: rc=$rc out=$out log=$(cat "$ws/X-1-pipeline.log" 2>/dev/null)"
rc=0
out=$(VERIFY_NO_BROWSER=true bash "$NB_LIB/verify-mode.sh" browser-check reproduce 2>/dev/null) || rc=$?
[ "$rc" = 3 ] && [ -z "$out" ] && _ok "browser-check reproduce by hand: exit 3, nothing logged" || _ko "reproduce by hand: rc=$rc $out"
rc=0
bash "$NB_LIB/verify-mode.sh" browser-check other >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && _ok "browser-check: usage" || _ko "browser-check usage rc=$rc"
rc=0
out=$(cd "$ws" && VERIFY_NO_BROWSER=true HOME="$ws" TICKET_TMP_DIR="$ws/scratch" bash "$NB_LIB/qa-explore.sh" prepare X-1 2>&1) || rc=$?
[ "$rc" = 1 ] && grep -q 'ticket-qa uses a browser' <<<"$out" && [ ! -e "$ws/scratch" ] &&
  _ok "qa-explore.sh prepare: refuses before it makes anything" || _ko "qa prepare: rc=$rc $out"
grep -q 'verify-mode.sh browser-check reproduce' "$NB_LIB/../skills/ticket-reproduce/SKILL.md" &&
  _ok "ticket-reproduce SKILL.md runs the check" || _ko "ticket-reproduce SKILL.md does not run browser-check"
rm -rf "$ws"

echo "=== Part 6: VERIFY only warns ==="
ws=$(mktemp -d)
ws=$(cd "$ws" && pwd -P)
td="$ws/X-1--t"
mkdir -p "$td"
printf '%s' "$NB_PLAN_BROWSER" >"$td/notes.md"
printf '%s' "$NB_CTX_PLAIN" >"$td/context.md"
out=$(cd "$ws" && VERIFY_NO_BROWSER=true LOG_FILE="$ws/X-1-pipeline.log" HOME="$ws" bash "$NB_LIB/verify-mode.sh" X-1 --ticket-dir "$td" --root "$ws" --env local 2>/dev/null) || true
grep -qx 'VERIFY_MODE=browser' <<<"$out" && grep -q '|META|verify-no-browser|warn|' "$ws/X-1-pipeline.log" &&
  _ok "switch on: the mode is unchanged and one warning is logged" || _ko "verify warn: $out / $(cat "$ws/X-1-pipeline.log" 2>/dev/null)"
: >"$ws/X-1-pipeline.log"
out=$(cd "$ws" && LOG_FILE="$ws/X-1-pipeline.log" HOME="$ws" bash "$NB_LIB/verify-mode.sh" X-1 --ticket-dir "$td" --root "$ws" --env local 2>/dev/null) || true
grep -qx 'VERIFY_MODE=browser' <<<"$out" && ! grep -q 'verify-no-browser' "$ws/X-1-pipeline.log" &&
  _ok "switch off: no warning" || _ko "verify no warn: $out"
rm -rf "$ws"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
