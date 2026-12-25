#!/usr/bin/env bash
# test-reproduce-plan-secrets.sh — skill-text test for ticket-reproduce.
#
# reproduce.md is saved in the ticket workspace, which may be a git
# repository. Its template in SKILL.md Step 4 must never ask for the test
# password: the login step names credentials.md instead.
#
# Usage: bash test-reproduce-plan-secrets.sh
set -eo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL="$DIR/../../skills/ticket-reproduce/SKILL.md"
PASS=0 FAIL=0
_ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
_ko() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}

# The first fenced block of Step 4: the plan template.
tmpl=$(sed -n '/^## Step 4 /,/^## Step 5 /p' "$SKILL" | sed -n '/^```markdown/,/^```$/p')
[ -n "$tmpl" ] && grep -q '^# Reproduction Plan' <<<"$tmpl" &&
  _ok "the Step 4 plan template was read" || _ko "Step 4 plan template not found in SKILL.md"

bad=$(grep -niE '^[[:space:]>*-]*\**(pass(word|wd|code)?|secret)\**[[:space:]]*:' <<<"$tmpl" || true)
[ -z "$bad" ] && _ok "the template has no password field" || _ko "the template asks for the password: $bad"

bad=$(grep -niE '\{[^}]*pass(word|wd|code)[^}]*\}' <<<"$tmpl" || true)
[ -z "$bad" ] && _ok "the template has no password placeholder" || _ko "password placeholder: $bad"

grep -q 'never written into this plan' <<<"$tmpl" &&
  _ok "the login step says the password is never written into the plan" || _ko "the login step lost its rule"

echo ""
echo "reproduce-plan-secrets: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
