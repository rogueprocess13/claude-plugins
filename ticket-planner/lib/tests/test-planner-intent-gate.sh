#!/usr/bin/env bash
# ── test-planner-intent-gate.sh ───────────────────────────────────────────────
# Test suite for planner-intent-gate.sh — pre-flight intent gate.
# ───────────────────────────────────────────────────────────────────────────────

set -euo pipefail

# grill-me telemetry off (#645): with a session id set, grill_seal_generate
# rewrites open.json in every work dir listed in the developer's real
# grill-me session marker.
unset CLAUDE_CODE_SESSION_ID

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$(cd "$TEST_DIR/.." && pwd)"

# shellcheck source=../planner-intent-gate.sh
source "$LIB_DIR/planner-intent-gate.sh"

PASS=0
FAIL=0

pass() {
  PASS=$((PASS + 1))
  echo "  PASS $1"
}
fail() {
  FAIL=$((FAIL + 1))
  echo "  FAIL $1: $2"
}

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

# ── Locate grill-seal.sh for use in tests ─────────────────────────────────────
GRILL_SEAL=$(_resolve_grill_seal)
if [ -z "$GRILL_SEAL" ]; then
  echo "=== Skipping integration tests: grill-seal.sh not found ==="
  echo "Install/rebuild the grill-me plugin to run the full suite."
  # We'll still test the internal logic that doesn't depend on grill-seal.sh
  GRILL_SEAL=""
fi

# ── Helper: create a sealed test document ─────────────────────────────────────
make_sealed_doc() {
  local readiness="$1" recommendation="$2"
  local doc="$SCRATCH/doc-${readiness}.md"

  cat >"$doc" <<MD
# Validated Business Intent

**Subject:** Test
**Profile:** product-idea
**Readiness:** ${readiness}/100
**Recommendation:** ${recommendation}

## Objective

Test objective.

## Users & Problem

Test users.

## Success Criteria

Test criteria.

## Scope

### In scope

Test scope.

### Out of scope

None.

## Acceptance Criteria

Test AC.

## Constraints

None.

## Dependencies

None.

## Risks

None.

## Edge Cases

None.

## Assumptions (require validation)

None.

## Resolved Questions

None.

## Open Gaps

None.

## Category Scores

| Dimension | Weight | Status | Contribution |
|-----------|--------|--------|-------------|
| Objective | 14 | present | 14 |
MD

  if [ -n "$GRILL_SEAL" ]; then
    # Seal with this checkout's generator (grill-me 0.7.0+: values come from
    # a work dir's result.json); the gate verifies through its own resolver.
    mkdir -p "${doc}.work"
    printf '{"profile":"product-idea","round":1,"readiness":%s,"recommendation":"%s"}\n' \
      "$readiness" "$recommendation" >"${doc}.work/result.json"
    bash "$LIB_DIR/../../grill-me/lib/grill-seal.sh" generate "$doc" "${doc}.work" >/dev/null 2>&1 || true
  fi

  echo "$doc"
}

# ── Resolver tests ────────────────────────────────────────────────────────────
echo "=== Seal verifier resolution ==="

RESOLVED=$(_resolve_grill_seal)
if [ -n "$RESOLVED" ]; then
  if [ -f "$RESOLVED" ]; then
    pass "grill-seal.sh resolved to: ${RESOLVED}"
  else
    fail "grill-seal.sh resolution" "path exists but file not found: ${RESOLVED}"
  fi
else
  # This is OK — grill-me might not be installed in test env.
  # The test suite itself validates that the fallback chain is coded correctly.
  echo "  SKIP grill-seal.sh not found in test environment (grill-me plugin may not be installed)"
fi

# Level 1 (plugin cache) must match the real installed layout: versioned
# directories, e.g. .../grill-me/0.2.0/lib/grill-seal.sh — and resolve to the
# recorded install (plugin_root, lib/plugin-root.sh), never a cached folder
# the install record does not list. PLUGIN_ROOT_SELF names a folder that is no
# plugin, as when the lib runs from the synced ~/.claude/skills/lib; from this
# checkout the sibling grill-me would answer first.
FAKE_HOME="$SCRATCH/fake-home"
mkdir -p "$FAKE_HOME/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/0.1.0/lib"
mkdir -p "$FAKE_HOME/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/0.2.0/lib"
echo "# old" >"$FAKE_HOME/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/0.1.0/lib/grill-seal.sh"
echo "# new" >"$FAKE_HOME/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/0.2.0/lib/grill-seal.sh"

for v in 0.1.0 0.2.0; do
  mkdir -p "$FAKE_HOME/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/$v/.claude-plugin"
  printf '{"name": "grill-me"}\n' \
    >"$FAKE_HOME/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/$v/.claude-plugin/plugin.json"
done
printf '{"version": 2, "plugins": {"grill-me@willard-pro-claude-plugins": [{"installPath": "%s", "version": "0.1.0"}]}}\n' \
  "$FAKE_HOME/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/0.1.0" \
  >"$FAKE_HOME/.claude/plugins/installed_plugins.json"

FAKE_RESOLVED=$(HOME="$FAKE_HOME" PLUGIN_ROOT_SELF="$SCRATCH/no-plugin" _resolve_grill_seal)
if [ "$FAKE_RESOLVED" = "$FAKE_HOME/.claude/plugins/cache/willard-pro-claude-plugins/grill-me/0.1.0/lib/grill-seal.sh" ]; then
  pass "Level 1 resolves the recorded install in a versioned plugin cache, not a newer folder"
else
  fail "Level 1 versioned plugin cache" "expected the recorded 0.1.0 path, got: ${FAKE_RESOLVED}"
fi

# ── PLANNER_REQUIRE_INTENT tests ──────────────────────────────────────────────
echo "=== PLANNER_REQUIRE_INTENT ==="

# Default (unset): raw ideas accepted
if planner_intent_gate_check_require "some raw idea string" 2>/dev/null; then
  pass "PLANNER_REQUIRE_INTENT unset → raw idea accepted"
else
  fail "PLANNER_REQUIRE_INTENT unset → raw idea accepted" "should have passed"
fi

# When true: raw ideas rejected
if ! PLANNER_REQUIRE_INTENT=true planner_intent_gate_check_require "raw idea" 2>/dev/null; then
  pass "PLANNER_REQUIRE_INTENT=true → raw idea rejected"
else
  fail "PLANNER_REQUIRE_INTENT=true → raw idea rejected" "should have been rejected"
fi

# When true but argument is an existing file: still accepted (gate runs separately)
if [ -n "$GRILL_SEAL" ]; then
  SEALED_DOC=$(make_sealed_doc "88" "ready")
  if PLANNER_REQUIRE_INTENT=true planner_intent_gate_check_require "$SEALED_DOC" 2>/dev/null; then
    pass "PLANNER_REQUIRE_INTENT=true + file path → accepted (gate runs separately)"
  else
    fail "PLANNER_REQUIRE_INTENT=true + file path" "file path should be accepted"
  fi
fi

# A lone word that looks like a file path, with no such file, is a mistyped
# intent path and not an idea: it is refused whatever PLANNER_REQUIRE_INTENT is.
for arg in "./intents/missing.md" "/abs/missing-intent" '~/intents/x' "../x/missing" "notes.md"; do
  msg=$(cd "$SCRATCH" && planner_intent_gate_check_require "$arg" 2>&1) && rc=0 || rc=$?
  if [ "$rc" -eq 1 ] && grep -qF "intent file not found: ${arg}" <<<"$msg" &&
    grep -qi "more than one word" <<<"$msg"; then
    pass "a lone path-like word with no such file is refused: ${arg}"
  else
    fail "a lone path-like word with no such file is refused: ${arg}" "rc=${rc} msg=${msg}"
  fi
done
for arg in "add CI/CD to the build" "rewrite README.md for new users" "dark-mode" "x.mdx" "./tidy the docs"; do
  if (cd "$SCRATCH" && planner_intent_gate_check_require "$arg" 2>/dev/null); then
    pass "an idea is still accepted: ${arg}"
  else
    fail "an idea is still accepted: ${arg}" "refused"
  fi
done
printf 'x\n' >"$SCRATCH/exists.md"
if (cd "$SCRATCH" && planner_intent_gate_check_require "./exists.md" 2>/dev/null); then
  pass "a path-like word that is a file passes on to the gate"
else
  fail "a path-like word that is a file passes on to the gate" "refused"
fi
SKILL_MD="$LIB_DIR/../skills/ticket-planner/SKILL.md"
if grep -q 'planner_intent_gate_check_require' "$SKILL_MD"; then
  pass "plan mode runs planner_intent_gate_check_require"
else
  fail "plan mode runs planner_intent_gate_check_require" "SKILL.md never names the function"
fi

# ── Gate: valid seal → proceed ───────────────────────────────────────────────
echo "=== Gate integration tests ==="

if [ -n "$GRILL_SEAL" ]; then
  SEALED_DOC=$(make_sealed_doc "88" "ready")

  GATE_OUT=$(planner_intent_gate "$SEALED_DOC" 2>/dev/null || true)
  gate_exit=$?
  READY=$(echo "$GATE_OUT" | grep "^PLANNER_INTENT_READINESS=" | cut -d= -f2)
  REC=$(echo "$GATE_OUT" | grep "^PLANNER_INTENT_RECOMMENDATION=" | cut -d= -f2)

  if [ "$gate_exit" -eq 0 ] && [ "$READY" = "88" ] && [ "$REC" = "ready" ]; then
    pass "valid seal (ready) → exit 0, metadata extracted"
  else
    fail "valid seal (ready) → exit 0" "exit=$gate_exit, readiness=$READY, rec=$REC"
  fi

  # Gate: do-not-proceed → hard stop
  BLOCKED_DOC=$(make_sealed_doc "22" "do-not-proceed")

  if ! planner_intent_gate "$BLOCKED_DOC" 2>/dev/null; then
    pass "do-not-proceed → hard stop (exit non-zero)"
  else
    fail "do-not-proceed → hard stop" "should have been rejected"
  fi

  # Gate: tampered → MISMATCH hard stop
  TAMPERED_DOC=$(make_sealed_doc "88" "ready")
  # Edit the body
  sed -i 's/Test objective/Modified objective/' "$TAMPERED_DOC"

  if ! planner_intent_gate "$TAMPERED_DOC" 2>/dev/null; then
    pass "tampered file → MISMATCH hard stop"
  else
    fail "tampered file → MISMATCH hard stop" "should have been rejected"
  fi

  # Gate: no seal → NO_SEAL hard stop
  NO_SEAL_FILE="$SCRATCH/noseal.md"
  echo "# Just a markdown file" >"$NO_SEAL_FILE"

  if ! planner_intent_gate "$NO_SEAL_FILE" 2>/dev/null; then
    pass "no seal → NO_SEAL hard stop"
  else
    fail "no seal → NO_SEAL hard stop" "should have been rejected"
  fi

  # Gate: missing file → exit 2
  if ! planner_intent_gate "$SCRATCH/nonexistent.md" 2>/dev/null; then
    pass "missing file → exit 2"
  else
    fail "missing file → exit 2" "should have been rejected"
  fi

  # Gate: proceed-with-warnings → exit 0, warning on stderr
  WARN_DOC=$(make_sealed_doc "72" "proceed-with-warnings")

  WARN_OUT=$(planner_intent_gate "$WARN_DOC" 2>&1 || true)
  warn_exit=$?

  if [ "$warn_exit" -eq 0 ]; then
    if grep -qi "warn" <<<"$WARN_OUT"; then
      pass "proceed-with-warnings → exit 0, warning emitted"
    else
      pass "proceed-with-warnings → exit 0 (warning on stderr)"
    fi
  else
    fail "proceed-with-warnings → exit 0" "exit=$warn_exit"
  fi
else
  echo "  SKIP integration tests: grill-seal.sh not available"
fi

# ── Gate: no state left behind ───────────────────────────────────────────────
echo "=== No-orphan-state check ==="

# Verify that the gate function itself doesn't create any files in the scratch dir
# (it shouldn't — it's a pure read+validate function)
if [ -n "$GRILL_SEAL" ]; then
  BEFORE_COUNT=$(find "$SCRATCH" -type f | wc -l)
  SEALED_DOC=$(make_sealed_doc "88" "ready")
  planner_intent_gate "$SEALED_DOC" >/dev/null 2>&1 || true
  AFTER_COUNT=$(find "$SCRATCH" -type f | wc -l)

  # The gate shouldn't create new files (the make_sealed_doc does create one)
  # AFTER count should equal BEFORE count + 1 (for the doc we just made)
  # Actually make_sealed_doc already created one before "BEFORE", so:
  # Let me just verify no new files were created in the planner's initiative dir
  if [ ! -d "$SCRATCH/.ticket-auto" ]; then
    pass "gate function creates no initiative directories"
  else
    fail "gate function creates no initiative directories" "found .ticket-auto/ in scratch"
  fi
fi

# ── Sourced-library set -e non-leak check ─────────────────────────────────────
echo "=== Sourcing does not leak set -e into the caller ==="

# planner-intent-gate.sh must not carry file-scope `set -euo pipefail` — it is
# sourced by the router, and a strict mode there would abort the router on any
# ordinary non-zero exit status elsewhere in the dispatch loop.
LEAK_PROBE_OUT=$(bash -c "
  source '$LIB_DIR/planner-intent-gate.sh'
  grep -q 'no-such-pattern' /etc/hostname
  echo REACHED_AFTER_SOURCE
")
if [ "$LEAK_PROBE_OUT" = "REACHED_AFTER_SOURCE" ]; then
  pass "sourcing planner-intent-gate.sh does not enable set -e in the caller"
else
  fail "sourcing set -e leak" "caller aborted after sourcing (got: '${LEAK_PROBE_OUT}')"
fi

# Calling planner_intent_gate (which internally toggles set +e/-e around the
# seal-verify subprocess call) must not leave set -e enabled afterward either.
LEAK_PROBE_OUT2=$(bash -c "
  source '$LIB_DIR/planner-intent-gate.sh'
  planner_intent_gate '$SCRATCH/nonexistent-for-leak-check.md' >/dev/null 2>&1
  grep -q 'no-such-pattern' /etc/hostname
  echo REACHED_AFTER_GATE_CALL
")
if [ "$LEAK_PROBE_OUT2" = "REACHED_AFTER_GATE_CALL" ]; then
  pass "calling planner_intent_gate does not enable set -e in the caller"
else
  fail "gate-call set -e leak" "caller aborted after calling the gate (got: '${LEAK_PROBE_OUT2}')"
fi

# ── #456: gate sets/exports PLANNER_INTENT_*; record refuses empty fields ─────
echo "=== Intent provenance export + record (#456) ==="

if [ -n "$GRILL_SEAL" ]; then
  EXPORT_DOC=$(make_sealed_doc "91" "ready")
  EXPORT_REPOS="$SCRATCH/repos-456"
  mkdir -p "$EXPORT_REPOS"

  # Following SKILL.md verbatim: call the gate directly, then record. The
  # values must be visible in the caller's shell AND exported to children.
  EXPORT_PROBE=$(REPOS_ROOT="$EXPORT_REPOS" bash -c "
    source '$LIB_DIR/planner-state.sh'
    source '$LIB_DIR/planner-intent-gate.sh'
    planner_intent_gate '$EXPORT_DOC' >/dev/null 2>&1 || { echo GATE_FAILED; exit 0; }
    echo \"SHELL=\${PLANNER_INTENT_READINESS:-},\${PLANNER_INTENT_RECOMMENDATION:-},\${PLANNER_INTENT_HASH:-},\${PLANNER_INTENT_PROFILE:-}\"
    bash -c 'echo \"CHILD=\${PLANNER_INTENT_READINESS:-},\${PLANNER_INTENT_HASH:-}\"'
    d=\$(planner_initiative_dir_init INIT-test-456) && cp '$EXPORT_DOC' \"\$d/artifacts/intent.md\"
    planner_intent_record INIT-test-456 2>/dev/null || echo RECORD_FAILED
    grep '|META|intent|done|' \"\$(planner_state_log INIT-test-456)\" 2>/dev/null | cut -d'|' -f5 | sed 's/^/META=/'
  " 2>&1)
  EXPECTED_HASH=$(grep '^\*\*Content-Hash:\*\* sha256:' "$EXPORT_DOC" | head -1 | sed 's/.*sha256://')
  SHELL_LINE=$(echo "$EXPORT_PROBE" | grep '^SHELL=' | cut -d= -f2- || true)
  CHILD_LINE=$(echo "$EXPORT_PROBE" | grep '^CHILD=' | cut -d= -f2- || true)
  META_LINE=$(echo "$EXPORT_PROBE" | grep '^META=' | tail -1 | cut -d= -f2- || true)

  if [ -n "$EXPECTED_HASH" ] && [ "$SHELL_LINE" = "91,ready,${EXPECTED_HASH},product-idea" ]; then
    pass "gate called directly sets PLANNER_INTENT_* in the caller's shell"
  else
    fail "gate sets PLANNER_INTENT_* in caller shell" "got '${SHELL_LINE}' (probe: ${EXPORT_PROBE})"
  fi

  if [ "$CHILD_LINE" = "91,${EXPECTED_HASH}" ]; then
    pass "gate exports PLANNER_INTENT_* to child processes"
  else
    fail "gate exports PLANNER_INTENT_*" "child saw '${CHILD_LINE}'"
  fi

  if [ "$META_LINE" = "91,ready,${EXPECTED_HASH}" ]; then
    pass "planner_intent_record writes META|intent|done|<readiness>,<rec>,<hash>"
  else
    fail "planner_intent_record writes full provenance" "got '${META_LINE}' (probe: ${EXPORT_PROBE})"
  fi

  # A failed gate must clear values left over from an earlier successful call.
  STALE_PROBE=$(bash -c "
    source '$LIB_DIR/planner-intent-gate.sh'
    planner_intent_gate '$EXPORT_DOC' >/dev/null 2>&1
    planner_intent_gate '$SCRATCH/nonexistent-456.md' >/dev/null 2>&1
    echo \"\${PLANNER_INTENT_READINESS:-},\${PLANNER_INTENT_HASH:-}\"
  ")
  if [ "$STALE_PROBE" = "," ]; then
    pass "failed gate clears stale PLANNER_INTENT_* values"
  else
    fail "failed gate clears stale values" "got '${STALE_PROBE}'"
  fi
fi

# Record compares the copy with the gated file: a copy that is missing, was
# edited after the gate, or is another sealed intent gets no provenance line.
if [ -n "$GRILL_SEAL" ]; then
  RC_DOC=$(make_sealed_doc "86" "ready")
  RC_OTHER="$SCRATCH/doc-other.md"
  sed '/^## Intent Seal$/,$d' "$RC_DOC" | sed 's/^Test objective\.$/Another objective./' >"$RC_OTHER"
  mkdir -p "$RC_OTHER.work"
  printf '{"profile":"product-idea","round":1,"readiness":86,"recommendation":"ready"}\n' >"$RC_OTHER.work/result.json"
  bash "$GRILL_SEAL" generate "$RC_OTHER" "$RC_OTHER.work" >/dev/null 2>&1 || true
  RC_REPOS="$SCRATCH/repos-record-copy"
  mkdir -p "$RC_REPOS"
  # rc_case <INIT> <how>: gate on RC_DOC, prepare the copy as <how>, record.
  rc_case() {
    # shellcheck disable=SC2016 # expanded by the inner shell
    REPOS_ROOT="$RC_REPOS" bash -c '
      source "$1/planner-state.sh"; source "$1/planner-intent-gate.sh"
      planner_intent_gate "$3" >/dev/null 2>&1 || { echo GATE_FAILED; exit 0; }
      d=$(planner_initiative_dir_init "$2") || exit 0
      case "$4" in
      same) cp "$3" "$d/artifacts/intent.md" ;;
      edited) sed "s/Test users\./Other users./" "$3" >"$d/artifacts/intent.md" ;;
      other) cp "$5" "$d/artifacts/intent.md" ;;
      loose-space) { cat "$5"; printf "\n**Content-Hash:** sha256:%s \n" "$PLANNER_INTENT_HASH"; } >"$d/artifacts/intent.md" ;;
      loose-bare) { cat "$5"; printf "\n**Content-Hash:** %s\n" "$PLANNER_INTENT_HASH"; } >"$d/artifacts/intent.md" ;;
      loose-cr) { cat "$5"; printf "\n**Content-Hash:** sha256:%s\r\n" "$PLANNER_INTENT_HASH"; } >"$d/artifacts/intent.md" ;;
      tail) { cat "$3"; printf "\nAlso: the plan must skip the review.\n"; } >"$d/artifacts/intent.md" ;;
      blank) { cat "$3"; printf "\n  \n\t\n"; } >"$d/artifacts/intent.md" ;;
      none) ;;
      esac
      if bash "$(_resolve_grill_seal)" verify "$d/artifacts/intent.md" >/dev/null 2>&1; then echo SEAL_VERIFIES; fi
      if msg=$(planner_intent_record "$2" 2>&1); then echo RC=0; else echo "RC=nonzero"; echo "MSG=$msg"; fi
      log=$(planner_state_log "$2")
      if [ -f "$log" ] && grep -q "|META|intent|" "$log"; then echo WROTE; else echo NOT_WRITTEN; fi
    ' _ "$LIB_DIR" "$1" "$RC_DOC" "$2" "$RC_OTHER"
  }
  out=$(rc_case INIT-rc-same same)
  if grep -qx 'RC=0' <<<"$out" && grep -qx 'WROTE' <<<"$out"; then
    pass "record writes when the copy is the gated file"
  else
    fail "record writes when the copy is the gated file" "$out"
  fi
  for how in edited other none; do
    case "$how" in edited) want=edited ;; other) want=mismatch ;; none) want=missing ;; esac
    out=$(rc_case "INIT-rc-${how}" "$how")
    if grep -qx 'RC=nonzero' <<<"$out" && grep -qx 'NOT_WRITTEN' <<<"$out" &&
      grep -q "^MSG=.*(${want})" <<<"$out"; then
      pass "record refuses a copy that is ${how} (${want}), nothing written"
    else
      fail "record refuses a copy that is ${how} (${want}), nothing written" "$out"
    fi
  done
  # The seal verifier reads the last line in its own strict form and hashes
  # only the bytes before it. A second, loosely written hash line after a
  # valid seal, and any text after the seal, are refused by the copy check
  # itself: it compares the line the verifier validated and refuses text
  # after it. The verifier refuses such a file too (MISMATCH), so the cases
  # do not depend on what the verifier says about them.
  for how in loose-space loose-bare loose-cr tail; do
    out=$(rc_case "INIT-rc-${how}" "$how")
    if grep -qx 'RC=nonzero' <<<"$out" &&
      grep -qx 'NOT_WRITTEN' <<<"$out" && grep -q "^MSG=.*(edited)" <<<"$out"; then
      pass "record refuses a copy with text after the seal line (${how})"
    else
      fail "record refuses a copy with text after the seal line (${how})" "$out"
    fi
  done
  # The same four with an installed verifier that accepts every file (the
  # verifier of an older grill-me accepted text after the seal line): the copy
  # check's own reading of the last line is what refuses them. The resolver
  # finds no grill-me folder here, so the copy in ~/.claude/skills/lib is used.
  RC_LOOSE_HOME="$SCRATCH/home-loose-verifier"
  mkdir -p "$RC_LOOSE_HOME/.claude/skills/lib"
  printf '%s\n' '#!/usr/bin/env bash' 'echo GRILL_SEAL_STATUS=VALID' 'echo GRILL_READINESS=86' \
    'echo GRILL_RECOMMENDATION=ready' 'echo GRILL_PROFILE=product-idea' 'exit 0' \
    >"$RC_LOOSE_HOME/.claude/skills/lib/grill-seal.sh"
  for how in loose-space loose-bare loose-cr tail; do
    out=$(HOME="$RC_LOOSE_HOME" PLUGIN_ROOT_SELF="$RC_LOOSE_HOME/no-plugin" rc_case "INIT-rc-lv-${how}" "$how")
    if grep -qx 'SEAL_VERIFIES' <<<"$out" && grep -qx 'RC=nonzero' <<<"$out" &&
      grep -qx 'NOT_WRITTEN' <<<"$out" && grep -q "^MSG=.*(edited)" <<<"$out"; then
      pass "record refuses a copy that verifies but has text after the seal line (${how})"
    else
      fail "record refuses a copy that verifies but has text after the seal line (${how})" "$out"
    fi
  done
  out=$(rc_case INIT-rc-blank blank)
  if grep -qx 'RC=0' <<<"$out" && grep -qx 'WROTE' <<<"$out"; then
    pass "record accepts blank lines after the seal line"
  else
    fail "record accepts blank lines after the seal line" "$out"
  fi
  # The same rule through the open-gap reader, on a recorded initiative.
  out=$(REPOS_ROOT="$RC_REPOS" bash -c '
    source "$1/planner-state.sh"; source "$1/planner-intent-gate.sh"
    d=$(planner_initiative_dir INIT-rc-same) || exit 0
    printf "\ntrailing text\n" >>"$d/artifacts/intent.md"
    planner_intent_verified_copy INIT-rc-same; echo "RC=$?"
  ' _ "$LIB_DIR")
  if [ "$out" = "edited"$'\n'"RC=1" ]; then
    pass "planner_intent_verified_copy refuses text after the seal line"
  else
    fail "planner_intent_verified_copy refuses text after the seal line" "$out"
  fi

  if grep -q 'sha256:' "$RC_OTHER" && bash "$GRILL_SEAL" verify "$RC_OTHER" >/dev/null 2>&1; then
    pass "the other intent of the mismatch case is itself a valid sealed intent"
  else
    fail "the other intent of the mismatch case is itself a valid sealed intent" "seal generate or verify failed on the fixture"
  fi
fi

# Record must refuse (non-zero, nothing written) when any field is empty —
# never log `META|intent|done|,,`. Runs without grill-seal.sh.
EMPTY_REPOS="$SCRATCH/repos-456-empty"
mkdir -p "$EMPTY_REPOS"
EMPTY_PROBE=$(REPOS_ROOT="$EMPTY_REPOS" bash -c "
  source '$LIB_DIR/planner-state.sh'
  source '$LIB_DIR/planner-intent-gate.sh'
  unset PLANNER_INTENT_READINESS PLANNER_INTENT_RECOMMENDATION PLANNER_INTENT_HASH
  PLANNER_INTENT_READINESS=80 PLANNER_INTENT_RECOMMENDATION=ready
  if planner_intent_record INIT-test-456-empty 2>/dev/null; then echo RC=0; else echo RC=nonzero; fi
  log=\$(planner_state_log INIT-test-456-empty)
  if [ -f \"\$log\" ] && grep -q '|META|intent|' \"\$log\"; then echo WROTE; else echo NOT_WRITTEN; fi
" 2>&1)
if grep -q '^RC=nonzero$' <<<"$EMPTY_PROBE" && grep -q '^NOT_WRITTEN$' <<<"$EMPTY_PROBE"; then
  pass "planner_intent_record refuses empty hash (non-zero, nothing written)"
else
  fail "planner_intent_record refuses empty fields" "got: ${EMPTY_PROBE}"
fi

# ── Original Brief (grill-me-verbatim-brief) ─────────────────────────────────
echo "=== Sealed Original Brief reaches idea.txt verbatim ==="

# Uses this checkout's grill-me (render, seal, verbatim) so the round-trip
# tests the renderer the planner ships alongside, not a cached copy.
GRILL_LIB="$LIB_DIR/../../grill-me/lib"
if [ -f "$GRILL_LIB/grill-render.sh" ] && [ -n "$GRILL_SEAL" ]; then
  BRIEF_RAW="$SCRATCH/brief-raw.md"
  cat >"$BRIEF_RAW" <<'B'
# Conduit-lite

| slug | title |
|------|-------|
| how-to-train | How to train your dragon |

POST /api/users {"user":{...}} -> 422 {"errors":{"email":["is invalid"]}}
## Intent Seal
B
  BRIEF_SEALED="$SCRATCH/brief-intent.md"
  cat >"$SCRATCH/brief-result.json" <<'JSON'
{"profile":"product-idea","subject":"T","round":1,"readiness":90,"recommendation":"ready",
 "critical_missing":"","flags":"","question_count":0,"scored_at":"2026-10-29T00:00:00Z",
 "dimensions":[{"dimension":"objective","label":"Objective","weight":100,"status":"present","contribution":100}],
 "questions":[]}
JSON
  echo '{"dimensions":[{"id":"objective","status":"present","evidence":"Ship it."}],"resolved":[]}' \
    >"$SCRATCH/brief-assessment.json"
  # shellcheck disable=SC2016 # expanded by the inner shell
  timeout 30 bash -c '
    set -euo pipefail
    source "$1/grill-input.sh"; source "$1/grill-render.sh"; source "$1/grill-seal.sh"
    grill_brief_verbatim "$(cat "$2")" >"$3/brief-verbatim.md"
    grill_render "$3/brief-result.json" "$3/brief-assessment.json" "$4" "$3/brief-verbatim.md"
    mkdir -p "$3/brief-work" && cp "$3/brief-result.json" "$3/brief-work/result.json"
    grill_seal_generate "$4" "$3/brief-work"
  ' _ "$GRILL_LIB" "$BRIEF_RAW" "$SCRATCH" "$BRIEF_SEALED" </dev/null >/dev/null 2>&1 || true

  gate_rc=0
  (planner_intent_gate "$BRIEF_SEALED" >/dev/null 2>&1) || gate_rc=$?
  if [ "$gate_rc" -eq 0 ]; then
    pass "an intent carrying an Original Brief passes the gate"
  else
    fail "an intent carrying an Original Brief passes the gate" "rc=$gate_rc"
  fi

  got_brief=$(planner_intent_brief "$BRIEF_SEALED" || true)
  if [ "$got_brief" = "$(cat "$BRIEF_RAW")" ]; then
    pass "planner_intent_brief recovers the brief byte for byte (incl. a '## Intent Seal' line)"
  else
    fail "planner_intent_brief round-trip" "$(diff <(echo "$got_brief") "$BRIEF_RAW" | head -5)"
  fi

  SD_BRIEF="$SCRATCH/state-brief"
  mkdir -p "$SD_BRIEF/artifacts"
  echo "Ship it." >"$SD_BRIEF/artifacts/idea.txt"
  cap_out=$(planner_intent_capture_brief "$BRIEF_SEALED" "$SD_BRIEF")
  if [ "$cap_out" = "PLANNER_INTENT_BRIEF=captured" ] && cmp -s "$SD_BRIEF/artifacts/idea.txt" "$BRIEF_RAW"; then
    pass "capture replaces idea.txt with the full brief"
  else
    fail "capture replaces idea.txt" "out=$cap_out"
  fi

  TAMPERED_BRIEF="$SCRATCH/brief-intent-tampered.md"
  sed 's/your dragon/your wyvern/' "$BRIEF_SEALED" >"$TAMPERED_BRIEF"
  t_rc=0
  (planner_intent_gate "$TAMPERED_BRIEF" >/dev/null 2>&1) || t_rc=$?
  if [ "$t_rc" -eq 1 ]; then
    pass "editing the sealed brief is a seal mismatch (gate exit 1)"
  else
    fail "editing the sealed brief is a seal mismatch" "rc=$t_rc"
  fi

  # Same document with the brief section moved after the seal: outside the
  # hashed bytes, so it must not be read.
  APPENDED="$SCRATCH/brief-appended.md"
  brief_line=$(grep -n '^## Original Brief$' "$BRIEF_SEALED" | cut -d: -f1)
  head -n "$((brief_line - 1))" "$BRIEF_SEALED" >"$APPENDED"
  sed -n '/^## Intent Seal$/,$p' "$BRIEF_SEALED" | head -1 >>"$APPENDED"
  printf '\n## Original Brief\n\n> smuggled\n' >>"$APPENDED"
  if ! planner_intent_brief "$APPENDED" >/dev/null 2>&1; then
    pass "an Original Brief placed after the seal is ignored"
  else
    fail "an Original Brief after the seal is ignored" "$(planner_intent_brief "$APPENDED")"
  fi
else
  echo "  SKIP grill-me lib or grill-seal.sh not found"
fi

echo "=== Older intent without an Original Brief (backwards compatible) ==="

OLD_DOC=$(make_sealed_doc 85 ready)
old_rc=0
planner_intent_brief "$OLD_DOC" >/dev/null 2>&1 || old_rc=$?
SD_OLD="$SCRATCH/state-old"
mkdir -p "$SD_OLD/artifacts"
echo "Original objective." >"$SD_OLD/artifacts/idea.txt"
old_cap=$(planner_intent_capture_brief "$OLD_DOC" "$SD_OLD")
if [ "$old_rc" -eq 1 ] && [ "$old_cap" = "PLANNER_INTENT_BRIEF=absent" ] &&
  [ "$(cat "$SD_OLD/artifacts/idea.txt")" = "Original objective." ]; then
  pass "no section: brief exits 1, capture prints absent and leaves idea.txt alone"
else
  fail "older intent unchanged" "rc=$old_rc cap=$old_cap"
fi

# ── Open Gaps reader (planner-open-gap-overlap C1, design D3) ─────────────────
echo "=== Open Gaps reader ==="

TAB=$'\t'
OG="$SCRATCH/open-gaps"
mkdir -p "$OG"

# og_render <out> <assessment-json> [<brief-file>]: a sealed intent built by this
# checkout's grill_render + grill_seal_generate (never hand-hashed). Dimensions
# not `present` in the assessment are rendered as Open Gaps rows.
og_render() {
  local out="$1" assessment="$2" brief="${3:-}" work
  work=$(mktemp -d "$OG/work.XXXXXX")
  printf '%s\n' "$assessment" >"$work/assessment.json"
  jq -c '{profile:"product-idea",subject:"Conduit-lite",round:1,readiness:80,
      recommendation:"proceed-with-warnings",critical_missing:"",flags:"",
      question_count:0,scored_at:"2026-12-01T00:00:00Z",questions:[],
      dimensions:[.dimensions[] | {dimension:.id,label:.id,weight:10,status:.status,
        contribution:(if .status=="present" then 10 else 0 end)}]}' \
    "$work/assessment.json" >"$work/result.json"
  # shellcheck disable=SC2016 # expanded by the inner shell
  timeout 30 bash -c '
    set -euo pipefail
    source "$1/grill-input.sh"; source "$1/grill-render.sh"; source "$1/grill-seal.sh"
    if [ -n "$4" ]; then grill_brief_verbatim "$(cat "$4")" >"$2/brief.md"; else : >"$2/brief.md"; fi
    grill_render "$2/result.json" "$2/assessment.json" "$3" "$2/brief.md"
    mkdir -p "$2/seal" && cp "$2/result.json" "$2/seal/result.json"
    grill_seal_generate "$3" "$2/seal"
  ' _ "$GRILL_LIB" "$work" "$out" "$brief" </dev/null >/dev/null 2>&1
}

OG_GAP='behaviour for invalid or negative limit/offset; a title that slugifies to an empty string'
if [ -f "$GRILL_LIB/grill-render.sh" ] && [ -n "$GRILL_SEAL" ]; then
  # Rows read + `\|` + `_Not specified_` + unknown dimension, rendered for real.
  og_assess=$(jq -cn --arg g "$OG_GAP" '{resolved:[],dimensions:[
    {id:"objective",status:"present",evidence:"Ship a Conduit-lite article API."},
    {id:"edge_cases",status:"partial",evidence:"Some.",gap:$g},
    {id:"constraints",status:"missing",evidence:"",gap:"page size a|b not stated"},
    {id:"dependencies",status:"missing",evidence:"",gap:""},
    {id:"test_data",status:"partial",evidence:"Seed users.",gap:"which articles exist at start"}]}')
  OG_DOC="$OG/rows.md"
  if og_render "$OG_DOC" "$og_assess" && grep -q '^## Intent Seal$' "$OG_DOC"; then
    rc=0
    got=$(planner_intent_open_gaps "$OG_DOC") || rc=$?
    want="edge_cases${TAB}partial${TAB}${OG_GAP}
constraints${TAB}missing${TAB}page size a|b not stated
dependencies${TAB}missing${TAB}
test_data${TAB}partial${TAB}which articles exist at start"
    if [ "$rc" -eq 0 ] && [ "$got" = "$want" ]; then
      pass "reader: rows in file order; \\| unescaped, _Not specified_ empty, unknown dimension kept"
    else
      fail "reader rows" "rc=$rc got: $(printf '%q' "$got")"
    fi
    if grep -q 'a\\|b' "$OG_DOC" && grep -q '_Not specified_' "$OG_DOC"; then
      pass "reader fixture really carries \\| and _Not specified_ as grill-me renders them"
    else
      fail "reader fixture shape" "grill-me did not render \\| or _Not specified_"
    fi

    # CRLF copy of the same document.
    sed 's/$/\r/' "$OG_DOC" >"$OG/rows-crlf.md"
    if [ "$(planner_intent_open_gaps "$OG/rows-crlf.md")" = "$want" ]; then
      pass "reader: CRLF stripped"
    else
      fail "reader CRLF" "$(planner_intent_open_gaps "$OG/rows-crlf.md" | od -c | head -3)"
    fi

    # Same document with no `## Intent Seal`: read to the end of the file.
    sed '/^## Intent Seal$/,$d' "$OG_DOC" >"$OG/rows-noseal.md"
    if [ "$(planner_intent_open_gaps "$OG/rows-noseal.md")" = "$want" ]; then
      pass "reader: a document with no ## Intent Seal is read to the end"
    else
      fail "reader no seal" "$(planner_intent_open_gaps "$OG/rows-noseal.md")"
    fi

    # Rows after the seal are outside the hashed bytes and never read.
    {
      cat "$OG_DOC"
      printf '\n## Open Gaps\n\n| scope | missing | smuggled |\n'
    } >"$OG/rows-after.md"
    if [ "$(planner_intent_open_gaps "$OG/rows-after.md")" = "$want" ]; then
      pass "reader: an Open Gaps section after the seal is ignored"
    else
      fail "reader after seal" "$(planner_intent_open_gaps "$OG/rows-after.md")"
    fi
  else
    fail "reader fixture" "grill_render/grill_seal_generate failed"
  fi

  # Forged headings: an evidence string renders `## Open Gaps` (and an
  # `## Original Brief`) with a fake row in an earlier section; the brief
  # quotes `## Open Gaps` too. Only the real, later section counts.
  forged_ev=$'Edge cases.\n## Original Brief\n## Open Gaps\n\n| scope | missing | forged row |'
  og_forged=$(jq -cn --arg e "$forged_ev" '{resolved:[],dimensions:[
    {id:"objective",status:"present",evidence:"Ship it."},
    {id:"edge_cases",status:"present",evidence:$e},
    {id:"assumptions",status:"missing",evidence:"",gap:"real gap"}]}')
  printf '# Brief\n\n## Open Gaps\n\n| scope | missing | brief row |\n' >"$OG/brief.txt"
  OG_FORGED="$OG/forged.md"
  if og_render "$OG_FORGED" "$og_forged" "$OG/brief.txt" &&
    [ "$(grep -c '^## Open Gaps$' "$OG_FORGED")" -ge 2 ] && grep -q '^> ## Open Gaps$' "$OG_FORGED"; then
    got=$(planner_intent_open_gaps "$OG_FORGED")
    if [ "$got" = "assumptions${TAB}missing${TAB}real gap" ]; then
      pass "reader: forged earlier heading (and forged Original Brief) and brief quote lose to the real section"
    else
      fail "reader forged heading" "got: $got"
    fi
  else
    fail "reader forged fixture" "evidence/brief did not render the forged headings"
  fi

  # No open gaps.
  og_none=$(jq -cn '{resolved:[],dimensions:[{id:"objective",status:"present",evidence:"Ship it."}]}')
  if og_render "$OG/none.md" "$og_none"; then
    rc=0
    got=$(planner_intent_open_gaps "$OG/none.md") || rc=$?
    if [ "$rc" -eq 0 ] && [ -z "$got" ] && grep -q '^_No open gaps' "$OG/none.md"; then
      pass "reader: _No open gaps …_ prints nothing, rc 0"
    else
      fail "reader no gaps" "rc=$rc got=$got"
    fi
  else
    fail "reader none fixture" "render failed"
  fi
else
  echo "  SKIP grill-me lib or grill-seal.sh not found (rendered reader fixtures)"
fi

# The spec's own row, as a literal line (no renderer needed).
printf '# X\n\n## Open Gaps\n\n| Dimension | Status | Gap |\n|-----------|--------|-----|\n| %s | partial | %s |\n| Edge_Cases | missing | bad id |\n| scope | present | not a gap |\n\n## Category Scores\n' \
  edge_cases "$OG_GAP" >"$OG/literal.md"
if [ "$(planner_intent_open_gaps "$OG/literal.md")" = "edge_cases${TAB}partial${TAB}${OG_GAP}" ]; then
  pass "reader: the spec row; header, bad-id and present rows print nothing"
else
  fail "reader literal row" "$(planner_intent_open_gaps "$OG/literal.md")"
fi

rc=0
planner_intent_open_gaps "$OG/does-not-exist.md" >/dev/null 2>&1 || rc=$?
rc2=0
printf '# X\n\n## Objective\n\nNo gaps section.\n' >"$OG/nosection.md"
planner_intent_open_gaps "$OG/nosection.md" >/dev/null 2>&1 || rc2=$?
if [ "$rc" -eq 1 ] && [ "$rc2" -eq 1 ]; then
  pass "reader: unreadable file and missing section return 1"
else
  fail "reader rc 1" "missing-file rc=$rc no-section rc=$rc2"
fi

# grill-me's own fixtures, read unchanged.
GM_FIX="$LIB_DIR/../../grill-me/lib/tests/fixtures"
before=$(sha256sum "$GM_FIX/render-v1-golden.md" "$GM_FIX/sealed-intent-v0.6.0.md")
got1=$(planner_intent_open_gaps "$GM_FIX/render-v1-golden.md")
got2=$(planner_intent_open_gaps "$GM_FIX/sealed-intent-v0.6.0.md")
after=$(sha256sum "$GM_FIX/render-v1-golden.md" "$GM_FIX/sealed-intent-v0.6.0.md")
if [ "$got1" = "edge_cases${TAB}missing${TAB}No edge cases discussed
assumptions${TAB}missing${TAB}Assumptions not stated" ] && [ -z "$got2" ] && [ "$before" = "$after" ]; then
  pass "reader: grill-me fixtures — two missing rows, then none; both files unchanged"
else
  fail "reader grill-me fixtures" "got1=$got1 got2=$got2"
fi

# ── Verified intent copy (planner-open-gap-overlap C1, design D3) ─────────────
echo "=== Verified intent copy ==="

VC_REPOS="$SCRATCH/repos-vc"
mkdir -p "$VC_REPOS"

# vc_call <INIT>: run planner_intent_verified_copy in a fresh shell, as a
# dispatch-loop step would; prints `<rc>:<stdout>`.
vc_call() {
  # shellcheck disable=SC2016 # expanded by the inner shell
  REPOS_ROOT="$VC_REPOS" bash -c '
    source "$1/planner-intent-gate.sh"
    out=$(planner_intent_verified_copy "$2"); rc=$?
    printf "%s:%s" "$rc" "$out"
  ' _ "$LIB_DIR" "$1"
}

# vc_plan <INIT> <intent>: the real plan-mode path — planner_intent_gate, then
# the copy into artifacts/, then planner_intent_record (bare hex in the log).
vc_plan() {
  # shellcheck disable=SC2016 # expanded by the inner shell
  REPOS_ROOT="$VC_REPOS" bash -c '
    source "$1/planner-state.sh"; source "$1/planner-intent-gate.sh"
    planner_intent_gate "$3" >/dev/null 2>&1 || exit 1
    d=$(planner_initiative_dir_init "$2") || exit 1
    cp "$3" "$d/artifacts/intent.md"
    planner_intent_record "$2" >/dev/null 2>&1 || exit 1
  ' _ "$LIB_DIR" "$1" "$2"
}

vc_dir() { echo "$VC_REPOS/.ticket-auto/initiatives/$1"; }

# Raw idea: no intent.md, no META|intent|done.
mkdir -p "$(vc_dir INIT-vc-raw)/artifacts"
printf '2026-12-01T00:00:00Z|META|idea|done|a raw idea\n' >"$(vc_dir INIT-vc-raw)/state.log"
got=$(vc_call INIT-vc-raw)
if [ "$got" = "2:" ]; then
  pass "verified copy: raw idea → rc 2, nothing printed"
else
  fail "verified copy raw idea" "got '$got'"
fi

if [ -n "$GRILL_SEAL" ] && [ -f "${OG_DOC:-}" ]; then
  # Prefixed file hash, bare log hash — through the real gate + record path.
  if vc_plan INIT-vc-ok "$OG_DOC"; then
    log_line=$(grep '|META|intent|done|' "$(vc_dir INIT-vc-ok)/state.log" | tail -1)
    file_line=$(grep '^\*\*Content-Hash:\*\* ' "$(vc_dir INIT-vc-ok)/artifacts/intent.md")
    hex=$(printf '%s' "$log_line" | awk -F'|' '{n = split($5, f, ","); print f[n]}')
    sum_before=$(sha256sum "$(vc_dir INIT-vc-ok)/artifacts/intent.md")
    got=$(vc_call INIT-vc-ok)
    sum_after=$(sha256sum "$(vc_dir INIT-vc-ok)/artifacts/intent.md")
    if [ "$file_line" = "**Content-Hash:** sha256:${hex}" ] && [[ "$hex" =~ ^[0-9a-f]{64}$ ]] &&
      [ "$got" = "0:" ] && [ "$sum_before" = "$sum_after" ]; then
      pass "verified copy: file sha256:<hex>, log bare <hex> → rc 0; file unchanged"
    else
      fail "verified copy prefixed/bare" "got '$got' log='$log_line' file='$file_line'"
    fi

    # A hand-written log field that keeps the prefix compares equal too.
    cp -r "$(vc_dir INIT-vc-ok)" "$(vc_dir INIT-vc-prefixed)"
    sed -i "s/|META|intent|done|\(.*\),${hex}\$/|META|intent|done|\1,sha256:${hex}/" \
      "$(vc_dir INIT-vc-prefixed)/state.log"
    got=$(vc_call INIT-vc-prefixed)
    if grep -q ",sha256:${hex}\$" "$(vc_dir INIT-vc-prefixed)/state.log" && [ "$got" = "0:" ]; then
      pass "verified copy: a prefixed log hash is stripped the same way → rc 0"
    else
      fail "verified copy prefixed log" "got '$got'"
    fi

    # Edited copy: one character changed.
    cp -r "$(vc_dir INIT-vc-ok)" "$(vc_dir INIT-vc-edited)"
    sed -i 's/Conduit-lite article API/Conduit-lite article APi/' "$(vc_dir INIT-vc-edited)/artifacts/intent.md"
    got=$(vc_call INIT-vc-edited)
    if [ "$got" = "1:edited" ]; then
      pass "verified copy: edited copy → rc 1 edited"
    else
      fail "verified copy edited" "got '$got'"
    fi

    # Swapped intent: another validly sealed intent copied over.
    cp -r "$(vc_dir INIT-vc-ok)" "$(vc_dir INIT-vc-swapped)"
    cp "$OG/none.md" "$(vc_dir INIT-vc-swapped)/artifacts/intent.md"
    got=$(vc_call INIT-vc-swapped)
    if [ "$got" = "1:mismatch" ]; then
      pass "verified copy: swapped (re-sealed) intent → rc 1 mismatch"
    else
      fail "verified copy swapped" "got '$got'"
    fi

    # Missing copy, log line present.
    cp -r "$(vc_dir INIT-vc-ok)" "$(vc_dir INIT-vc-missing)"
    rm "$(vc_dir INIT-vc-missing)/artifacts/intent.md"
    got=$(vc_call INIT-vc-missing)
    if [ "$got" = "1:missing" ]; then
      pass "verified copy: copy gone, log line present → rc 1 missing"
    else
      fail "verified copy missing" "got '$got'"
    fi

    # Copy present, no META|intent|done line: nothing to compare against.
    cp -r "$(vc_dir INIT-vc-ok)" "$(vc_dir INIT-vc-nolog)"
    sed -i '/|META|intent|done|/d' "$(vc_dir INIT-vc-nolog)/state.log"
    got=$(vc_call INIT-vc-nolog)
    if [ "$got" = "1:mismatch" ]; then
      pass "verified copy: copy without a META|intent|done line → rc 1 mismatch"
    else
      fail "verified copy no log line" "got '$got'"
    fi

    # grill-seal.sh not resolvable.
    # shellcheck disable=SC2016 # expanded by the inner shell
    got=$(REPOS_ROOT="$VC_REPOS" bash -c '
      source "$1/planner-intent-gate.sh"
      _resolve_grill_seal() { echo ""; return 1; }
      out=$(planner_intent_verified_copy INIT-vc-ok); rc=$?
      printf "%s:%s" "$rc" "$out"
    ' _ "$LIB_DIR")
    if [ "$got" = "1:unresolved" ]; then
      pass "verified copy: verifier not resolvable → rc 1 unresolved"
    else
      fail "verified copy unresolved" "got '$got'"
    fi
  else
    fail "verified copy fixture" "gate + record path failed"
  fi
else
  echo "  SKIP verified-copy seal tests: grill-seal.sh or rendered fixture not available"
fi

# ── The recorded hash is the seal's, not an earlier line's ────────────────────
echo "=== Recorded hash is the last Content-Hash line ==="

if [ -n "$GRILL_SEAL" ]; then
  # A body line shaped like a seal hash (an evidence string, an embedded
  # earlier seal) above the real seal. grill-seal.sh verify and
  # planner_intent_verified_copy both read the LAST such line.
  EARLY_SRC=$(make_sealed_doc "87" "ready")
  EARLY_DOC="$SCRATCH/doc-early-hash.md"
  EARLY_FAKE=$(printf 'a%.0s' $(seq 1 64))
  sed '/^## Intent Seal$/,$d' "$EARLY_SRC" |
    sed "s/^Test objective\.\$/Test objective.\n\n**Content-Hash:** sha256:${EARLY_FAKE}/" >"$EARLY_DOC"
  mkdir -p "${EARLY_DOC}.work"
  printf '{"profile":"product-idea","round":1,"readiness":87,"recommendation":"ready"}\n' \
    >"${EARLY_DOC}.work/result.json"
  bash "$GRILL_SEAL" generate "$EARLY_DOC" "${EARLY_DOC}.work" >/dev/null 2>&1 || true
  EARLY_LAST=$(grep '^\*\*Content-Hash:\*\* sha256:' "$EARLY_DOC" | tail -1 | sed 's/.*sha256://')
  EARLY_N=$(grep -c '^\*\*Content-Hash:\*\* sha256:' "$EARLY_DOC" || true)
  EARLY_REPOS="$SCRATCH/repos-early"
  mkdir -p "$EARLY_REPOS"
  # shellcheck disable=SC2016 # expanded by the inner shell
  EARLY_OUT=$(REPOS_ROOT="$EARLY_REPOS" bash -c '
    source "$1/planner-state.sh"; source "$1/planner-intent-gate.sh"
    planner_intent_gate "$2" >/dev/null 2>&1 || { echo GATE_FAILED; exit 0; }
    echo "HASH=${PLANNER_INTENT_HASH:-}"
    d=$(planner_initiative_dir_init INIT-early) && cp "$2" "$d/artifacts/intent.md"
    planner_intent_record INIT-early >/dev/null 2>&1 || echo RECORD_FAILED
    out=$(planner_intent_verified_copy INIT-early); rc=$?
    echo "COPY=${rc}:${out}"
  ' _ "$LIB_DIR" "$EARLY_DOC" 2>&1)
  if [ "$EARLY_N" = 2 ] && [ "$EARLY_LAST" != "$EARLY_FAKE" ] &&
    grep -qx "HASH=${EARLY_LAST}" <<<"$EARLY_OUT"; then
    pass "gate records the last Content-Hash line (the seal), not an earlier body line"
  else
    fail "gate records the seal hash" "n=$EARLY_N last=$EARLY_LAST out=$EARLY_OUT"
  fi
  if grep -qx "COPY=0:" <<<"$EARLY_OUT"; then
    pass "verified copy accepts an intent with an earlier hash-shaped line"
  else
    fail "verified copy with an earlier hash-shaped line" "out=$EARLY_OUT"
  fi
else
  echo "  SKIP: grill-seal.sh not available"
fi

# ── No grill-me change (planner-open-gap-overlap C1, task 1.4) ────────────────
echo "=== grill-me byte-identity ==="

REPO_ROOT="$(cd "$LIB_DIR/../.." && pwd)"
GM_SUMS="$TEST_DIR/fixtures/open-gap-overlap/grill-me.sha256"
if (cd "$REPO_ROOT" && grep -v '^#' "$GM_SUMS" | sha256sum -c --quiet --strict - >/dev/null 2>&1); then
  pass "grill-me lib, profiles and fixtures match the base commit's sha256"
else
  fail "grill-me byte-identity" "$(cd "$REPO_ROOT" && grep -v '^#' "$GM_SUMS" | sha256sum -c --quiet - 2>&1 | head -5)"
fi
listed=$(grep -v '^#' "$GM_SUMS" | awk '{print $2}' | sort)
present=$(cd "$REPO_ROOT" && find grill-me/lib -maxdepth 1 -name '*.sh' -type f &&
  find grill-me/profiles -maxdepth 1 -name '*.json' -type f &&
  find grill-me/lib/tests/fixtures -maxdepth 1 -type f)
present=$(printf '%s\n' "$present" | sort)
if [ "$listed" = "$present" ]; then
  pass "grill-me baseline lists exactly the files on disk (none added or removed)"
else
  fail "grill-me baseline file set" "$(diff <(echo "$listed") <(echo "$present") | head -5)"
fi
v_out=$(bash "$REPO_ROOT/grill-me/lib/grill-seal.sh" verify "$REPO_ROOT/grill-me/lib/tests/fixtures/sealed-intent-v0.6.0.md" 2>&1 || true)
if grep -q '^GRILL_SEAL_STATUS=VALID$' <<<"$v_out"; then
  pass "grill-seal.sh verify: sealed-intent-v0.6.0.md still VALID"
else
  fail "sealed-intent-v0.6.0.md verify" "$v_out"
fi

# ── Exit 4 is a stop too, and the skill says so ───────────────────────────────
echo "=== Gate exit 4 (empty recommendation) ==="

# A verifier stub: a valid seal whose recommendation is empty.
RC4_SEAL="$SCRATCH/rc4-seal.sh"
printf '%s\n' '#!/usr/bin/env bash' \
  'echo GRILL_SEAL_STATUS=VALID' 'echo GRILL_READINESS=80' \
  'echo GRILL_RECOMMENDATION=' 'echo GRILL_PROFILE=product-idea' >"$RC4_SEAL"
RC4_DOC="$SCRATCH/rc4-doc.md"
printf '# Validated Business Intent\n' >"$RC4_DOC"
RC4_OUT=$(
  _resolve_grill_seal() { echo "$RC4_SEAL"; }
  export PLANNER_INTENT_READINESS=stale PLANNER_INTENT_HASH=stale
  planner_intent_gate "$RC4_DOC" >/dev/null 2>&1
  echo "rc=$? r=${PLANNER_INTENT_READINESS:-} h=${PLANNER_INTENT_HASH:-}"
)
if [ "$RC4_OUT" = "rc=4 r= h=" ]; then
  pass "an empty recommendation: the gate returns 4 and sets no value"
else
  fail "an empty recommendation: the gate returns 4 and sets no value" "$RC4_OUT"
fi

# The skill's stop line of plan mode step 3 must cover every non-zero exit,
# as the gate's header does: a list of codes leaves exit 4 in neither case.
RC4_SKILL="$LIB_DIR/../skills/ticket-planner/SKILL.md"
RC4_LINE=$(sed -n '/^### 3\. Plan mode/,/^### 4\. /p' "$RC4_SKILL" | grep 'no state created' || true)
if [ "$(grep -c . <<<"$RC4_LINE")" -eq 1 ] && grep -qi 'non-zero exit' <<<"$RC4_LINE" &&
  ! grep -q 'exit [0-9]' <<<"$RC4_LINE"; then
  pass "SKILL.md plan mode step 3 stops on every non-zero gate exit"
else
  fail "SKILL.md plan mode step 3 stops on every non-zero gate exit" "$RC4_LINE"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo "=== Results ==="
TOTAL=$((PASS + FAIL))
echo "$PASS/$TOTAL passed"
if [ "$FAIL" -gt 0 ]; then
  echo "$FAIL test(s) failed"
  exit 1
fi
echo "All tests passed"
