#!/usr/bin/env bash
# test-appraise-resume-mode.sh — the Resume mode section of ticket-appraise.
#
# A phase agent has no way to ask (the headless contract: lib/skill-preamble-
# auto.md, "AskUserQuestion is absent"), so the section must give it a branch
# that asks nothing, and every re-run must end with the claim (Step 4) and
# the handoff check (Step 5). Text test: no model, no network.
#
# Usage: bash test-appraise-resume-mode.sh
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=skill-text.sh
source "$SCRIPT_DIR/skill-text.sh"
SKILL="$SCRIPT_DIR/../../skills/ticket-appraise/SKILL.md"

PASS=0 FAIL=0
ok() {
  PASS=$((PASS + 1))
  echo "PASS: $1"
}
nok() {
  FAIL=$((FAIL + 1))
  echo "FAIL: $1"
}

sec=$(_section "$SKILL" '^## Resume mode')
[ -n "$sec" ] && ok "the Resume mode section exists" || nok "no Resume mode section"

none=$(grep -F 'If no new comments' <<<"$sec" || true)
[ "$(grep -c . <<<"$none")" = 1 ] && ok "one branch for no new comments" || nok "no-new-comments branch: '$none'"
if grep -qi 'phase agent never asks' <<<"$none" && grep -q 'step 8' <<<"$none"; then
  ok "no new comments: a phase agent never asks and goes on to step 8"
else
  nok "no new comments: no branch for a phase agent: '$none'"
fi
# Every line that asks the user something names who it is for.
asks=$(grep -iE '(^|[^a-z])ask(s)?([^a-z]|$)' <<<"$sec" | grep -vi 'phase agent never asks' || true)
[ -z "$asks" ] && ok "no line asks without the phase-agent branch" || nok "a line asks unconditionally: $asks"

close=$(grep -nE '^9\. ' <<<"$sec" || true)
if grep -q 'appraise-claim\.sh' <<<"$close" && grep -q 'appraise-handoff-check\.sh' <<<"$close"; then
  ok "step 9 runs the claim and the handoff check"
else
  nok "step 9 names no claim or no handoff check: '$close'"
fi
# The claim comes before the handoff check, and both after the marker of step 8.
l8=$(grep -nE '^8\. ' <<<"$sec" | head -1 | cut -d: -f1)
l9=$(cut -d: -f1 <<<"$close" | head -1)
[ -n "$l8" ] && [ -n "$l9" ] && [ "$l8" -lt "$l9" ] && ok "step 9 follows step 8" || nok "step order: 8 at '$l8', 9 at '$l9'"
c=${close%%appraise-handoff-check.sh*}
grep -q 'appraise-claim\.sh' <<<"$c" && ok "the claim comes before the handoff check" || nok "claim not before the handoff check"
# The commands the step points at exist where it says.
grep -q 'appraise-claim.sh --log-file' <<<"$(_section "$SKILL" '^## Step 4 ' '^## Step 5 ')" &&
  grep -q 'appraise-handoff-check.sh' <<<"$(_section "$SKILL" '^## Step 5 ' '^## Resume mode')" &&
  ok "Step 4 and Step 5 hold the two commands" || nok "Step 4 or Step 5 lost its command"

echo "---"
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
