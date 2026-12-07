#!/usr/bin/env bash
# test-skill-ref.sh — lib/skill-ref.sh, the resolver for a skill's reference
# files through the plugin cache (skill-glue-collapse, design D3).
#
# Covers:
#   1. installed_plugins.json's installPath wins over a newer cached version.
#   2. Without installed_plugins.json, numeric version order (0.62.7 > 0.9.4).
#   3. A stale installPath (file absent there) falls back to the scan.
#   4. Missing file: exit 1, empty stdout, stderr names skill and file.
#   5. Usage: fewer than two args or an empty arg → exit 2.
#   6. Path escape: `..` components and absolute paths → exit 2, empty stdout.
#   7. A skill's own SKILL.md resolves like a reference (the shared preamble
#      § 8 once read adr-gate's SKILL.md this way, GitHub #667).
#
# Run: bash ticket-auto-pipeline/lib/tests/test-skill-ref.sh

set -eo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "${TEST_DIR}/.." && pwd)"
SKILL_REF="${LIB_DIR}/skill-ref.sh"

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
expect() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export HOME="${TMP}/home"
CACHE="${HOME}/.claude/plugins/cache/willard-pro-claude-plugins"
INSTALLED="${HOME}/.claude/plugins/installed_plugins.json"
REF="references/x.md"

for v in 0.9.4 0.62.7; do
  mkdir -p "${CACHE}/ticket-auto-pipeline/${v}/skills/ticket-verify/references"
  echo "$v" >"${CACHE}/ticket-auto-pipeline/${v}/skills/ticket-verify/${REF}"
  # A recorded folder counts only when it holds .claude-plugin/plugin.json.
  mkdir -p "${CACHE}/ticket-auto-pipeline/${v}/.claude-plugin"
  printf '{"name": "ticket-auto-pipeline", "version": "%s"}\n' "$v" \
    >"${CACHE}/ticket-auto-pipeline/${v}/.claude-plugin/plugin.json"
done
# skill-ref.sh is this checkout's, and plugin_root (lib/plugin-root.sh) would
# resolve the checkout first. Name a folder that is no plugin as its own, as
# when it runs from the synced ~/.claude/skills/lib; section 8 checks the
# checkout.
export PLUGIN_ROOT_SELF="${TMP}/no-plugin"
# Only in the old version: the installed version does not ship it.
mkdir -p "${CACHE}/ticket-auto-pipeline/0.9.4/skills/ticket-verify/references"
echo old >"${CACHE}/ticket-auto-pipeline/0.9.4/skills/ticket-verify/references/old-only.md"

write_installed() {
  cat >"$INSTALLED" <<JSON
{
  "version": 2,
  "plugins": {
    "ticket-auto-pipeline@willard-pro-claude-plugins": [
      {"scope": "user", "installPath": "${CACHE}/ticket-auto-pipeline/${1}", "version": "${1}"}
    ]
  }
}
JSON
}

run() {
  OUT=""
  ERR=""
  RC=0
  OUT=$(bash "$SKILL_REF" "$@" 2>"$TMP/err") || RC=$?
  ERR=$(cat "$TMP/err")
}

# ── 1. installPath wins ──────────────────────────────────────────────────────
write_installed 0.9.4
run ticket-verify "$REF"
expect "1: installed 0.9.4 wins over cached 0.62.7" \
  "0:${CACHE}/ticket-auto-pipeline/0.9.4/skills/ticket-verify/${REF}" "${RC}:${OUT}"

# ── 2. No install record: no cached folder is picked ─────────────────────────
rm -f "$INSTALLED"
run ticket-verify "$REF"
expect "2: no install record finds nothing (no cache scan)" "1:" "${RC}:${OUT}"

# ── 3. A file only an older cached version ships ─────────────────────────────
write_installed 0.62.7
run ticket-verify "$REF"
expect "3a: the recorded 0.62.7 is used, not 0.9.4" \
  "0:${CACHE}/ticket-auto-pipeline/0.62.7/skills/ticket-verify/${REF}" "${RC}:${OUT}"
run ticket-verify references/old-only.md
expect "3b: a file only an older cached version ships is not found" "1:" "${RC}:${OUT}"

# ── 4. Missing file ──────────────────────────────────────────────────────────
run ticket-verify references/none.md
expect "4a: missing file exits 1 with empty stdout" "1:" "${RC}:${OUT}"
case "$ERR" in
*ticket-verify*references/none.md*) pass "4b: stderr names skill and file" ;;
*) fail "4b: stderr names skill and file" "$ERR" ;;
esac

# ── 5. Usage ─────────────────────────────────────────────────────────────────
run ticket-verify
expect "5a: one argument exits 2" "2:" "${RC}:${OUT}"
run
expect "5b: no arguments exits 2" "2:" "${RC}:${OUT}"
run "" "$REF"
expect "5c: empty skill exits 2" "2:" "${RC}:${OUT}"
run ticket-verify ""
expect "5d: empty file exits 2" "2:" "${RC}:${OUT}"

# ── 6. Path escape ───────────────────────────────────────────────────────────
run ticket-verify ../../lib/linear-api.sh
expect "6a: leading .. refused" "2:" "${RC}:${OUT}"
run ticket-verify references/../../ticket-flow/flow.sh
expect "6b: embedded .. refused" "2:" "${RC}:${OUT}"
run ticket-verify references/..
expect "6c: trailing .. refused" "2:" "${RC}:${OUT}"
run .. "$REF"
expect "6d: .. as the skill refused" "2:" "${RC}:${OUT}"
run ticket-verify /etc/passwd
expect "6e: absolute file refused" "2:" "${RC}:${OUT}"
run /ticket-verify "$REF"
expect "6f: absolute skill refused" "2:" "${RC}:${OUT}"
run ticket-verify references/..x.md
expect "6g: a name merely starting with .. is not a component (not found, exit 1)" "1:" "${RC}:${OUT}"

# ── 7. A skill's SKILL.md ────────────────────────────────────────────────────
mkdir -p "${CACHE}/ticket-auto-pipeline/0.62.7/skills/adr-gate"
echo gate >"${CACHE}/ticket-auto-pipeline/0.62.7/skills/adr-gate/SKILL.md"
run adr-gate SKILL.md
expect "7a: a skill's SKILL.md resolves from the installed version" \
  "0:${CACHE}/ticket-auto-pipeline/0.62.7/skills/adr-gate/SKILL.md" "${RC}:${OUT}"
rm -f "${CACHE}/ticket-auto-pipeline/0.62.7/skills/adr-gate/SKILL.md"
run adr-gate SKILL.md
expect "7b: a missing SKILL.md exits 1 with empty stdout" "1:" "${RC}:${OUT}"

# ── 8. A checkout on a host with an install ──────────────────────────────────
OUT=$(env -u PLUGIN_ROOT_SELF bash "$SKILL_REF" adr-gate SKILL.md 2>/dev/null) || true
expect "8: a checkout's skill-ref.sh names the checkout's file" \
  "$(cd "${LIB_DIR}/.." && pwd)/skills/adr-gate/SKILL.md" "$OUT"

echo ""
echo "skill-ref:${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
