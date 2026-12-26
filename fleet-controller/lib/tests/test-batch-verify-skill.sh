#!/usr/bin/env bash
# test-batch-verify-skill.sh — static checks on skills/ticket-batch-verify,
# the one fleet-controller skill that starts Claude agents (it moved here
# from ticket-auto-pipeline in fleet-controller 0.149.0).
#
#   1. No hard-coded credential in the skill or its docs page. This check
#      was in ticket-auto-pipeline/lib/tests/test-verify-agent-guard.sh
#      while the skill lived there.
#   2. Each agent is told to run the pipeline's verify by its plugin-qualified
#      name: a bare /ticket-verify resolves to a personal
#      ~/.claude/skills/ticket-verify copy first (GitHub #569), and
#      spawn_qualify_skill does not see a prompt this skill writes itself.
#   3. The skill is no longer shipped by ticket-auto-pipeline, so only one
#      plugin answers /ticket-batch-verify.
#
# Run: bash fleet-controller/lib/tests/test-batch-verify-skill.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
REPO_ROOT="$(cd "${PLUGIN_DIR}/.." && pwd)"
SKILL="$PLUGIN_DIR/skills/ticket-batch-verify/SKILL.md"
DOC="$PLUGIN_DIR/docs/skills/ticket-batch-verify.md"

PASS=0
FAIL=0
ok() {
  echo "  PASS $1"
  PASS=$((PASS + 1))
}
bad() {
  echo "  FAIL $1"
  FAIL=$((FAIL + 1))
}

if [ -f "$SKILL" ] && [ -f "$DOC" ]; then
  ok "the skill and its docs page exist in fleet-controller"
else
  bad "the skill and its docs page exist in fleet-controller"
fi

hits=$(grep -niE 'password.{0,40}\badmin\b|\badmin\b.{0,20}password' "$SKILL" "$DOC" 2>/dev/null || true)
if [ -z "$hits" ]; then
  ok "no hard-coded password in the skill or its docs page"
else
  bad "no hard-coded password in the skill or its docs page"
  echo "$hits" | sed 's/^/    /'
fi

if grep -q 'UAT_TEST_PASSWORD' "$SKILL"; then
  ok "the password comes from UAT_TEST_PASSWORD"
else
  bad "the password comes from UAT_TEST_PASSWORD"
fi

if grep -qE '^/ticket-auto-pipeline:ticket-verify --env uat --from-auto ' "$SKILL"; then
  ok "the agent prompt names the pipeline's verify skill, plugin-qualified"
else
  bad "the agent prompt names the pipeline's verify skill, plugin-qualified"
fi

bare=$(grep -nE '(^|[^:a-z-])/ticket-verify( |`|$)' "$SKILL" 2>/dev/null || true)
if [ -z "$bare" ]; then
  ok "no bare /ticket-verify invocation is left"
else
  bad "no bare /ticket-verify invocation is left"
  echo "$bare" | sed 's/^/    /'
fi

if [ ! -e "$REPO_ROOT/ticket-auto-pipeline/skills/ticket-batch-verify" ] &&
  [ ! -e "$REPO_ROOT/ticket-auto-pipeline/skills/ticket-batch-appraise" ]; then
  ok "ticket-auto-pipeline ships neither batch skill"
else
  bad "ticket-auto-pipeline ships neither batch skill"
fi

echo
echo "=== ${PASS} passed, ${FAIL} failed ==="
[ "$FAIL" -eq 0 ]
