#!/usr/bin/env bash
# test-retro-template-sync.sh — the ticket-retro templates are readable on a
# fresh install, by the path the skill uses.
#
# The SessionStart hook (hooks/lib-sync.sh) copies retro.sh into
# ~/.claude/skills/ticket-retro/ and no template. SKILL.md Step 3a once read
# ~/.claude/skills/ticket-retro/templates/{CODE}.md, a path that never
# existed after an install, so every run used the generic fallback text. Step
# 3a now resolves a template through lib/skill-ref.sh, as every other
# references/ and templates/ file is resolved.
#
# Covers, in an empty HOME with the plugin installed in a plugin cache and its
# hook run as a session start runs it:
#   1. Step 3a names the resolver call for templates/{CODE}.md.
#   2. SKILL.md names no ~/.claude/skills/ticket-retro/templates path.
#   3. The hook copies no template into the home (the reason for 1 and 2).
#   4. The synced skill-ref.sh prints, for every template the plugin ships,
#      a file inside the install with the source's bytes.
#   5. A code with no template: exit 1, empty stdout (the generic fallback).
#
# Run: bash ticket-auto-pipeline/lib/tests/test-retro-template-sync.sh

set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${TEST_DIR}/../.." && pwd)"
SKILL_MD="${PLUGIN_DIR}/skills/ticket-retro/SKILL.md"
SRC_TEMPLATES="${PLUGIN_DIR}/skills/ticket-retro/templates"

# shellcheck source=lib-sync-fixture.sh
source "${TEST_DIR}/lib-sync-fixture.sh"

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

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAKE_HOME="${TMP}/home"
mkdir -p "$FAKE_HOME"
VERSION="9.9.9"
P=ticket-auto-pipeline

# ── 1, 2: the path the skill uses ────────────────────────────────────────────
step3a="$(awk '/^### 3a /{on=1; next} on && /^###? /{exit} on' "$SKILL_MD")"
# shellcheck disable=SC2016  # literal backticks and braces
if grep -qF 'bash ~/.claude/skills/lib/skill-ref.sh ticket-retro templates/{CODE}.md' <<<"$step3a"; then
  pass "Step 3a resolves a template through skill-ref.sh"
else
  fail "Step 3a resolves a template through skill-ref.sh" "no resolver call in Step 3a"
fi
if grep -qE '~/\.claude/skills/ticket-retro/templates|CLAUDE_PLUGIN_ROOT[^[:space:]]*/templates/' "$SKILL_MD"; then
  fail "SKILL.md names no synced-home template path" "$(grep -nE '~/\.claude/skills/ticket-retro/templates|CLAUDE_PLUGIN_ROOT[^[:space:]]*/templates/' "$SKILL_MD" | head -1)"
else
  pass "SKILL.md names no synced-home template path"
fi

# ── install into an empty home, run the hook as a session start does ─────────
ROOT="$(lsf_install "$FAKE_HOME" "$P" "$VERSION")"
# lsf_install copies scripts and SKILL.md only; a real install has the whole
# skill folder.
mkdir -p "$ROOT/skills/ticket-retro/templates"
cp -p "$SRC_TEMPLATES/"*.md "$ROOT/skills/ticket-retro/templates/"
lsf_record "$FAKE_HOME" "$P" "$VERSION"
lsf_session "$FAKE_HOME" "$P" "$VERSION"

SYNCED_REF="${FAKE_HOME}/.claude/skills/lib/skill-ref.sh"
if [ -f "$SYNCED_REF" ] && [ -f "${FAKE_HOME}/.claude/skills/ticket-retro/retro.sh" ]; then
  pass "the hook synced skill-ref.sh and retro.sh"
else
  fail "the hook synced skill-ref.sh and retro.sh" "missing in ${FAKE_HOME}/.claude/skills"
fi

# ── 3: no template in the synced home ────────────────────────────────────────
if [ -e "${FAKE_HOME}/.claude/skills/ticket-retro/templates" ]; then
  fail "the hook copies no template" "templates/ is now synced: update Step 3a's reason and this test"
else
  pass "the hook copies no template"
fi

# ── 4: every shipped template resolves from the synced home ──────────────────
n=0
bad=""
for src in "$SRC_TEMPLATES"/*.md; do
  name="${src##*/}"
  n=$((n + 1))
  rc=0
  out="$(lsf_env "$FAKE_HOME" bash "$SYNCED_REF" ticket-retro "templates/${name}" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ] || [ "$out" != "${ROOT}/skills/ticket-retro/templates/${name}" ] || ! cmp -s "$out" "$src"; then
    bad="${bad} ${name}(rc=${rc})"
  fi
done
if [ "$n" -gt 0 ] && [ -z "$bad" ]; then
  pass "all ${n} templates resolve to the installed copy"
else
  fail "all templates resolve to the installed copy" "n=${n} bad:${bad}"
fi

# ── 5: a code with no template ───────────────────────────────────────────────
rc=0
out="$(lsf_env "$FAKE_HOME" bash "$SYNCED_REF" ticket-retro templates/NO_SUCH_CODE.md 2>/dev/null)" || rc=$?
if [ "$rc" -eq 1 ] && [ -z "$out" ]; then
  pass "a code with no template exits 1 with empty stdout"
else
  fail "a code with no template exits 1 with empty stdout" "rc=${rc} out='${out}'"
fi

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
