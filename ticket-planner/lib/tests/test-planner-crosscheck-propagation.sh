#!/usr/bin/env bash
# test-planner-crosscheck-propagation.sh — Tests for planner-crosscheck-propagation.sh
#
# Run: bash ticket-planner/lib/tests/test-planner-crosscheck-propagation.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

source "${LIB_DIR}/planner-crosscheck-propagation.sh"
source "${LIB_DIR}/planner-phase-results.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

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

echo "=== planner-crosscheck-propagation tests ==="

# ═══════════════════════════════════════════════════════════════════════════
# planner_crosscheck_consensus_propagation
# ═══════════════════════════════════════════════════════════════════════════

echo "--- resolution correctly propagated to both siblings passes ---"
SPECS1="${TMPDIR}/specs1"
mkdir -p "$SPECS1"
cat >"${SPECS1}/vs-1.md" <<'EOF'
## Title
Parent terminal state on confirm path

## Description
Sets `status` to classified when the confirm path completes.
EOF
cat >"${SPECS1}/vs-2.md" <<'EOF'
## Title
Parent terminal state on split path

## Description
Also sets `status` to classified when the split path completes.
EOF
CONSENSUS1="${TMPDIR}/consensus1.md"
cat >"$CONSENSUS1" <<'EOF'
## Findings Addressed

1. Parent terminal state must be consistent across both split paths.
   Disposition: Accepted.
   Both split paths flip the parent document to `status`. Applies to vs-1 and vs-2.

2. Naming nit in error message.
   Disposition: Rejected.
   Not worth a ticket.
EOF

if planner_crosscheck_consensus_propagation "$CONSENSUS1" "$SPECS1" >/tmp/pp-out-1.txt 2>&1; then
  pass "resolution reaching both siblings passes"
else
  fail "resolution reaching both siblings passes" "$(cat /tmp/pp-out-1.txt)"
fi

echo "--- resolution reaching one sibling but not the other is RESOLUTION_NOT_PROPAGATED ---"
SPECS2="${TMPDIR}/specs2"
mkdir -p "$SPECS2"
cat >"${SPECS2}/vs-3.md" <<'EOF'
## Title
Confirm-split endpoint

## Description
Flips `status` to classified.
EOF
cat >"${SPECS2}/vs-4.md" <<'EOF'
## Title
Auto-split endpoint

## Description
Flips out of needs_review to ready — no mention of the field being set.
EOF
CONSENSUS2="${TMPDIR}/consensus2.md"
cat >"$CONSENSUS2" <<'EOF'
## Findings Addressed

1. Parent terminal state must be consistent across both split paths.
   Disposition: Accepted.
   Both split paths flip the parent document to `status`. Applies to vs-3 and vs-4.
EOF

OUT=$(planner_crosscheck_consensus_propagation "$CONSENSUS2" "$SPECS2" 2>&1)
RC=$?
if [ "$RC" -ne 0 ] && grep -q "RESOLUTION_NOT_PROPAGATED" <<<"$OUT" &&
  grep -q "has-it=\[vs-3\]" <<<"$OUT" && grep -q "missing-it=\[vs-4\]" <<<"$OUT"; then
  pass "asymmetric propagation reports RESOLUTION_NOT_PROPAGATED naming both sides"
else
  fail "asymmetric propagation reports RESOLUTION_NOT_PROPAGATED naming both sides" "$OUT"
fi

echo "--- a typed OPEN_QUESTION line is never an accepted-finding block ---"
# planner-consensus-questions-stop: bash types Open Questions bullets as
# `- OPEN_QUESTION: <text> — Answer: <value>`. An owner answer that says
# "accepted" and names two slugs is an answer, not a finding disposition;
# read as one it raised a false RESOLUTION_NOT_PROPAGATED from the line's
# own words. The same text as a plain paragraph is still judged.
CONSENSUS_OQ="${TMPDIR}/consensus-oq.md"
cat >"$CONSENSUS_OQ" <<'EOF'
## Open Questions

- OPEN_QUESTION: Should both split paths flip `status`? Plan default: only vs-3 does. — Answer: accepted, flip `status` in vs-3 and vs-4 (round 1, client)
- OPEN_QUESTION: Should vs-4 log `status` too? Plan default: no. — Answer: PENDING
EOF
OUT=$(planner_crosscheck_consensus_propagation "$CONSENSUS_OQ" "$SPECS2" 2>&1)
RC=$?
if [ "$RC" -eq 0 ] && ! grep -q "RESOLUTION_NOT_PROPAGATED" <<<"$OUT"; then
  pass "typed OPEN_QUESTION answer saying 'accepted' with two slugs raises no finding"
else
  fail "typed OPEN_QUESTION answer saying 'accepted' with two slugs raises no finding" "rc=$RC $OUT"
fi
CONSENSUS_OQ_PLAIN="${TMPDIR}/consensus-oq-plain.md"
cat >"$CONSENSUS_OQ_PLAIN" <<'EOF'
## Open Questions

- Should both split paths flip `status`? accepted, flip `status` in vs-3 and vs-4.
EOF
OUT=$(planner_crosscheck_consensus_propagation "$CONSENSUS_OQ_PLAIN" "$SPECS2" 2>&1)
RC=$?
if [ "$RC" -ne 0 ] && grep -q "missing-it=\[vs-4\]" <<<"$OUT"; then
  pass "the same text as an untyped bullet is still judged"
else
  fail "the same text as an untyped bullet is still judged" "rc=$RC $OUT"
fi

echo "--- resolution naming only one ticket never fires (false-positive guard) ---"
SPECS3="${TMPDIR}/specs3"
mkdir -p "$SPECS3"
cat >"${SPECS3}/vs-9.md" <<'EOF'
## Title
Single-ticket fix

## Description
Some unrelated content.
EOF
cat >"${SPECS3}/vs-10.md" <<'EOF'
## Title
Unrelated ticket

## Description
Nothing to do with the finding below.
EOF
CONSENSUS3="${TMPDIR}/consensus3.md"
cat >"$CONSENSUS3" <<'EOF'
## Findings Addressed

1. Single-ticket cleanup.
   Disposition: Accepted.
   Rename the `foo` variable in vs-9 for clarity.
EOF

if planner_crosscheck_consensus_propagation "$CONSENSUS3" "$SPECS3" >/tmp/pp-out-3.txt 2>&1; then
  pass "single-ticket resolution does not fire"
else
  fail "single-ticket resolution does not fire" "$(cat /tmp/pp-out-3.txt)"
fi

echo "--- rejected/deferred findings are excluded ---"
CONSENSUS4="${TMPDIR}/consensus4.md"
cat >"$CONSENSUS4" <<'EOF'
## Findings Addressed

1. Parent terminal state must be consistent across both split paths.
   Disposition: Deferred.
   Both split paths flip the parent document to `status`. Applies to vs-3 and vs-4.
EOF

if planner_crosscheck_consensus_propagation "$CONSENSUS4" "$SPECS2" >/tmp/pp-out-4.txt 2>&1; then
  pass "deferred finding is excluded from propagation check"
else
  fail "deferred finding is excluded from propagation check" "$(cat /tmp/pp-out-4.txt)"
fi

echo "--- per-ticket shares: each spec holding only its own share passes (rehearsal F25) ---"
SPECS5="${TMPDIR}/specs5"
mkdir -p "$SPECS5"
cat >"${SPECS5}/store.md" <<'EOF'
## Description
Every user gets a random UUID `id` when created.
EOF
cat >"${SPECS5}/auth.md" <<'EOF'
## Description
`requireAuth` looks the user up by `id` and compares `username`; otherwise 401 `token`.
EOF
cat >"${SPECS5}/editor.md" <<'EOF'
## Description
On a 401 `token`, clear `localStorage` and open `/login`. Lands on `/article/first` on a fresh store.
EOF
cat >"${SPECS5}/home.md" <<'EOF'
## Description
On a fresh server start the home page lists Welcome above Dragon.

## Signals
```json
{ "complexity": "moderate" }
```
EOF
CONSENSUS5="${TMPDIR}/consensus5.md"
cat >"$CONSENSUS5" <<'EOF'
**M1 — User ids. Accepted.**
- store: every user record gets a random UUID `id`.
- auth: `requireAuth` finds the user by `id` and checks `username`; otherwise 401 `token`.
- Frontend handling is placed in editor: a 401 `token` clears `localStorage` and opens `/login`. auth keeps page-load checks out of scope.

**M2 — Fresh state. Accepted.**
- Checked by home's "On a fresh server start the home page lists Welcome above Dragon" and editor's landing on `/article/first`.

**m7 — Signals. Accepted in part.** home keeps `complexity: moderate`; store and auth are unchanged.
EOF
if OUT=$(planner_crosscheck_consensus_propagation "$CONSENSUS5" "$SPECS5" 2>&1); then
  pass "per-ticket shares, possessive split and Signals JSON value all pass"
else
  fail "per-ticket shares, possessive split and Signals JSON value all pass" "$OUT"
fi

echo "--- per-ticket shares: a spec missing its own share still fires ---"
cat >"${SPECS5}/store.md" <<'EOF'
## Description
Users get sequential numbers.
EOF
OUT=$(planner_crosscheck_consensus_propagation "$CONSENSUS5" "$SPECS5" 2>&1)
RC=$?
if [ "$RC" -ne 0 ] && grep -q "missing-it=\[store\]" <<<"$OUT" && ! grep -q "missing-it=\[[^]]*auth" <<<"$OUT"; then
  pass "store without its UUID share is RESOLUTION_NOT_PROPAGATED, auth is not"
else
  fail "store without its UUID share is RESOLUTION_NOT_PROPAGATED, auth is not" "$OUT"
fi

echo "--- a shared list (a, b and c) gives every member the text after it ---"
SPECS6="${TMPDIR}/specs6"
mkdir -p "$SPECS6"
printf '## Description\nRun `npm install` in `backend/`.\n' >"${SPECS6}/a.md"
printf '## Description\nRun `npm install` in `backend/`.\n' >"${SPECS6}/b.md"
printf '## Description\nNothing about setup.\n' >"${SPECS6}/c.md"
CONSENSUS6="${TMPDIR}/consensus6.md"
cat >"$CONSENSUS6" <<'EOF'
**M2 — Setup. Accepted.**
- Copied into a, b and c: run `npm install` in `backend/` before every attempt.
EOF
OUT=$(planner_crosscheck_consensus_propagation "$CONSENSUS6" "$SPECS6" 2>&1)
if grep -q "has-it=\[a b\] missing-it=\[c\]" <<<"$OUT"; then
  pass "list member without the shared text fires"
else
  fail "list member without the shared text fires" "$OUT"
fi

echo "--- slugs named only in a header still get the unslugged bullet's terms ---"
CONSENSUS7="${TMPDIR}/consensus7.md"
cat >"$CONSENSUS7" <<'EOF'
**F3 — Accepted.** Applies to vs-3 and vs-4.
- Both paths set `status` on the response.
EOF
OUT=$(planner_crosscheck_consensus_propagation "$CONSENSUS7" "$SPECS2" 2>&1)
if grep -q "has-it=\[vs-3\] missing-it=\[vs-4\]" <<<"$OUT"; then
  pass "header-only slugs fall back to the block's slug-less text"
else
  fail "header-only slugs fall back to the block's slug-less text" "$OUT"
fi

# ═══════════════════════════════════════════════════════════════════════════
# planner_crosscheck_forward_references
# ═══════════════════════════════════════════════════════════════════════════

echo "--- unfulfilled forward reference is FORWARD_REF_UNFULFILLED ---"
SPECS5="${TMPDIR}/specs5"
mkdir -p "$SPECS5"
cat >"${SPECS5}/vs-5b.md" <<'EOF'
## Title
Lock override page (part 1)

## Description
This ticket does not add lock/override display — that lands in `vs-5c` and is
additive to this same page.
EOF
cat >"${SPECS5}/vs-5c.md" <<'EOF'
## Title
Pagination controls

## Description
This ticket adds pagination controls only. No new UI elements.
EOF

OUT=$(planner_crosscheck_forward_references "$SPECS5" 2>&1)
RC=$?
if [ "$RC" -ne 0 ] && grep -q "FORWARD_REF_UNFULFILLED" <<<"$OUT" && grep -q "vs-5c" <<<"$OUT"; then
  pass "unfulfilled forward reference reports FORWARD_REF_UNFULFILLED"
else
  fail "unfulfilled forward reference reports FORWARD_REF_UNFULFILLED" "$OUT"
fi

echo "--- fulfilled forward reference passes ---"
SPECS6="${TMPDIR}/specs6"
mkdir -p "$SPECS6"
cat >"${SPECS6}/vs-6b.md" <<'EOF'
## Title
Lock override page (part 1)

## Description
This ticket does not add lock/override display — that lands in `vs-6c` and is
additive to this same page.
EOF
cat >"${SPECS6}/vs-6c.md" <<'EOF'
## Title
Lock override page (part 2)

## Description
Adds the lock override display controls to the same page as vs-6b.
EOF

if planner_crosscheck_forward_references "$SPECS6" >/tmp/pp-out-6.txt 2>&1; then
  pass "fulfilled forward reference passes"
else
  fail "fulfilled forward reference passes" "$(cat /tmp/pp-out-6.txt)"
fi

echo "--- no forward-reference phrase present is a clean no-op ---"
SPECS7="${TMPDIR}/specs7"
mkdir -p "$SPECS7"
cat >"${SPECS7}/vs-7a.md" <<'EOF'
## Title
Standalone ticket

## Description
Nothing here references any other ticket.
EOF
cat >"${SPECS7}/vs-7b.md" <<'EOF'
## Title
Another standalone ticket

## Description
Also nothing to see here.
EOF

if planner_crosscheck_forward_references "$SPECS7" >/tmp/pp-out-7.txt 2>&1; then
  pass "specs with no forward references are a clean no-op"
else
  fail "specs with no forward references are a clean no-op" "$(cat /tmp/pp-out-7.txt)"
fi

# ═══════════════════════════════════════════════════════════════════════════
# planner_crosscheck_carve_scope
# ═══════════════════════════════════════════════════════════════════════════

# carve_scope compares the slugs bash recorded at Specify end
# (phase-results/specify.json) with the specs on disk — never a count from a
# status line (seam-bash-derives, rehearsal F67). Corpus replays of the real
# iter-10 shape are in test-planner-corpus.sh.
SPECS8="${TMPDIR}/specs8"
mkdir -p "$SPECS8"
cat >"${SPECS8}/a.md" <<'EOF'
## Title
A
EOF
cat >"${SPECS8}/b.md" <<'EOF'
## Title
B
EOF
RESULT8="${TMPDIR}/specify8.json"

echo "--- recorded slugs equal to the specs on disk pass ---"
echo '{"version":1,"phase":"Specify","derived_by":"bash","specify_done":"t","specs":["a","b"],"count":2}' >"$RESULT8"
if planner_crosscheck_carve_scope "$RESULT8" "$SPECS8" >/tmp/pp-out-9.txt 2>&1; then
  pass "matching slugs pass"
else
  fail "matching slugs pass" "$(cat /tmp/pp-out-9.txt)"
fi

echo "--- a recorded slug missing on disk is CARVE_SCOPE_LOST ---"
echo '{"version":1,"phase":"Specify","derived_by":"bash","specify_done":"t","specs":["a","b","c"],"count":3}' >"$RESULT8"
OUT=$(planner_crosscheck_carve_scope "$RESULT8" "$SPECS8" 2>&1)
RC=$?
if [ "$RC" -ne 0 ] && grep -q "CARVE_SCOPE_LOST .*missing: c" <<<"$OUT"; then
  pass "lost spec reports CARVE_SCOPE_LOST naming it"
else
  fail "lost spec reports CARVE_SCOPE_LOST naming it" "$OUT"
fi

echo "--- a missing record is CHECK_ERRORED, never a pass ---"
OUT=$(planner_crosscheck_carve_scope "${TMPDIR}/does-not-exist.json" "$SPECS8" 2>&1)
RC=$?
if [ "$RC" -ne 0 ] && grep -q "CHECK_ERRORED carve_scope" <<<"$OUT"; then
  pass "missing record fails closed"
else
  fail "missing record fails closed" "$OUT"
fi

# ═══════════════════════════════════════════════════════════════════════════
# planner_crosscheck_propagation: full initiative sweep
# ═══════════════════════════════════════════════════════════════════════════

echo "--- planner_crosscheck_propagation sweeps all three checks ---"
export REPOS_ROOT="${TMPDIR}/repos"
INIT_ID="INIT-1234567890-0002"
ARTIFACTS_DIR="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT_ID}/artifacts"
mkdir -p "${ARTIFACTS_DIR}/specs"

cp "${SPECS1}/vs-1.md" "${ARTIFACTS_DIR}/specs/vs-1.md"
cp "${SPECS1}/vs-2.md" "${ARTIFACTS_DIR}/specs/vs-2.md"
cp "$CONSENSUS1" "${ARTIFACTS_DIR}/consensus.md"
cat >"${REPOS_ROOT}/.ticket-auto/initiatives/${INIT_ID}/state.log" <<'EOF'
1
2026-08-31T10:00:00Z|Specify|synthesize|start|Synthesizing proposal and writing ticket specs
2026-08-31T10:05:00Z|Specify|synthesize|done|Proposal and ticket specs written
EOF
planner_specify_result_ensure "$INIT_ID"

if planner_crosscheck_propagation "$INIT_ID" >/tmp/pp-out-11.txt 2>&1; then
  pass "clean initiative sweep passes all three checks"
else
  fail "clean initiative sweep passes all three checks" "$(cat /tmp/pp-out-11.txt)"
fi

echo "--- planner_crosscheck_propagation on missing artifacts dir fails cleanly ---"
if ! planner_crosscheck_propagation "INIT-does-not-exist" >/dev/null 2>&1; then
  pass "missing artifacts directory fails cleanly"
else
  fail "missing artifacts directory fails cleanly" "expected non-zero return"
fi

# ── summary ──────────────────────────────────────────────────────────────────

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
