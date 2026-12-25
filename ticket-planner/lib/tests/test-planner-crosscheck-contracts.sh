#!/usr/bin/env bash
# test-planner-crosscheck-contracts.sh — Tests for planner-crosscheck-contracts.sh (#175)
#
# Run: bash ticket-planner/lib/tests/test-planner-crosscheck-contracts.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

source "${LIB_DIR}/planner-crosscheck-contracts.sh"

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

echo "=== planner-crosscheck-contracts tests ==="

# ═══════════════════════════════════════════════════════════════════════════
# planner_crosscheck_contract_undefined
# ═══════════════════════════════════════════════════════════════════════════

echo "--- structure gains fields with no canonical names is CONTRACT_UNDEFINED ---"
SPECS_U1="${TMPDIR}/u1/specs"
mkdir -p "$SPECS_U1"
cat >"${SPECS_U1}/vs6-a.md" <<'EOF'
## Description

`ClassificationResult` gains fields for tier reached / attempt count, exact
shape decided later.
EOF

out=$(planner_crosscheck_contract_undefined "$SPECS_U1")
rc=$?
if [ "$rc" -eq 1 ]; then
  pass "undefined fields: returns 1"
else
  fail "undefined fields: returns 1" "returned $rc"
fi
case "$out" in
*"CONTRACT_UNDEFINED"*"ClassificationResult"*) pass "undefined fields: names the structure" ;;
*) fail "undefined fields: names the structure" "got: $out" ;;
esac

echo "--- structure gains fields WITH canonical backtick names does not fire ---"
SPECS_U2="${TMPDIR}/u2/specs"
mkdir -p "$SPECS_U2"
cat >"${SPECS_U2}/vs6-a.md" <<'EOF'
## Description

`ClassificationResult` gains fields for `tier_reached` and `attempt_count`.
EOF

if planner_crosscheck_contract_undefined "$SPECS_U2" >/tmp/cu-out.txt 2>&1; then
  pass "named fields: returns 0"
else
  fail "named fields: returns 0" "$(cat /tmp/cu-out.txt)"
fi

echo "--- a fenced Signals JSON block does not fire CONTRACT_UNDEFINED (#229) ---"
SPECS_U3="${TMPDIR}/u3/specs"
mkdir -p "$SPECS_U3"
cat >"${SPECS_U3}/vs1-a.md" <<'EOF'
## Description

Add tier tracking to the triage worker.

## Signals

```json
{
  "Decision": "Triage payload gains fields for tier reached and attempt count",
  "AffectedServices": "worker,api",
  "TargetSymbols": "_run_triage:worker/main.py:20"
}
```
EOF

if planner_crosscheck_contract_undefined "$SPECS_U3" >/tmp/cu-fenced.txt 2>&1; then
  pass "fenced Signals block: returns 0"
else
  fail "fenced Signals block: returns 0" "$(cat /tmp/cu-fenced.txt)"
fi

echo "--- prose outside a fence still fires when the file also has a Signals block ---"
SPECS_U4="${TMPDIR}/u4/specs"
mkdir -p "$SPECS_U4"
cat >"${SPECS_U4}/vs1-b.md" <<'EOF'
## Description

`ClassificationResult` gains fields for tier reached / attempt count, exact
shape decided later.

## Signals

```json
{
  "Decision": "Triage payload gains fields for tier reached",
  "AffectedServices": "worker,api"
}
```
EOF

out=$(planner_crosscheck_contract_undefined "$SPECS_U4")
case "$out" in
*"CONTRACT_UNDEFINED"*"ClassificationResult"*) pass "fence strip: prose finding preserved" ;;
*) fail "fence strip: prose finding preserved" "got: $out" ;;
esac
if [ "$(echo "$out" | grep -c CONTRACT_UNDEFINED)" -eq 1 ]; then
  pass "fence strip: exactly one finding"
else
  fail "fence strip: exactly one finding" "got: $out"
fi

echo "--- an identifier backticked only inside a fence is not a structure candidate ---"
SPECS_U5="${TMPDIR}/u5/specs"
mkdir -p "$SPECS_U5"
cat >"${SPECS_U5}/vs1-c.md" <<'EOF'
## Description

Touches `parent_document_id` only.

## Signals

```json
{
  "Decision": "Wire `fenced_only_symbol` through the worker"
}
```
EOF

out=$(_planner_crosscheck_contracts_structures_in_dir "$SPECS_U5")
case "$out" in
*"fenced_only_symbol"*) fail "fenced-only candidate: excluded" "got: $out" ;;
*"parent_document_id"*) pass "fenced-only candidate: excluded, prose candidate kept" ;;
*) fail "fenced-only candidate: excluded, prose candidate kept" "got: $out" ;;
esac

# ═══════════════════════════════════════════════════════════════════════════
# planner_crosscheck_contract_mismatch
# ═══════════════════════════════════════════════════════════════════════════

echo "--- disjoint shape terms across initiatives is CONTRACT_MISMATCH ---"
REPOS_M1="${TMPDIR}/m1/repos"
INITS_M1="${REPOS_M1}/.ticket-auto/initiatives"
SELF_M1="${INITS_M1}/INIT-SELF/artifacts/specs"
SIB_M1="${INITS_M1}/INIT-SIB/artifacts/specs"
mkdir -p "$SELF_M1" "$SIB_M1"

cat >"${SELF_M1}/ebc-a.md" <<'EOF'
## Description

Reads `ValidationOutcome` with fields `valid` and `confidence`.
EOF

cat >"${SIB_M1}/vs6-a.md" <<'EOF'
## Description

`ValidationOutcome` is defined with fields `status` and `code`.
EOF

out=$(planner_crosscheck_contract_mismatch "INIT-SELF" "$SELF_M1" "$REPOS_M1")
rc=$?
if [ "$rc" -eq 1 ]; then
  pass "disjoint shape: returns 1"
else
  fail "disjoint shape: returns 1" "returned $rc"
fi
case "$out" in
*"CONTRACT_MISMATCH"*"ValidationOutcome"*"disjoint shape terms"*) pass "disjoint shape: reports disjoint shape terms" ;;
*) fail "disjoint shape: reports disjoint shape terms" "got: $out" ;;
esac
case "$out" in
*"ebc-a.md"*"vs6-a.md"*) pass "disjoint shape: quotes both files" ;;
*) fail "disjoint shape: quotes both files" "got: $out" ;;
esac

echo "--- an abandoned sibling initiative is not a live contract (rehearsal F22) ---"
# Same disjoint fixture as M1, but the sibling was abandoned (its tickets were
# cancelled). planner_initiative_abandon writes the marker this reads.
cp -r "${TMPDIR}/m1" "${TMPDIR}/m1a"
REPOS_M1A="${TMPDIR}/m1a/repos"
SIB_M1A_DIR="${REPOS_M1A}/.ticket-auto/initiatives/INIT-SIB"
printf '%s\n' "2026-10-29T00:00:00Z|META|schema|start|1" >"${SIB_M1A_DIR}/state.log"
(
  # shellcheck disable=SC1091
  source "${LIB_DIR}/planner-state.sh"
  REPOS_ROOT="$REPOS_M1A" planner_initiative_abandon "INIT-SIB" "rehearsal issues cancelled"
) >/dev/null 2>&1
if grep -q '|META|initiative-abandoned|done|rehearsal issues cancelled$' "${SIB_M1A_DIR}/state.log"; then
  pass "abandon: writes META|initiative-abandoned|done with the reason"
else
  fail "abandon: writes META|initiative-abandoned|done with the reason" "$(cat "${SIB_M1A_DIR}/state.log")"
fi
if out=$(planner_crosscheck_contract_mismatch "INIT-SELF" "${REPOS_M1A}/.ticket-auto/initiatives/INIT-SELF/artifacts/specs" "$REPOS_M1A"); then
  pass "abandoned sibling: returns 0"
else
  fail "abandoned sibling: returns 0" "got: $out"
fi
# A sibling with a state log but no marker still counts.
printf '%s\n' "2026-10-29T00:00:00Z|META|schema|start|1" >"${INITS_M1}/INIT-SIB/state.log"
if planner_crosscheck_contract_mismatch "INIT-SELF" "$SELF_M1" "$REPOS_M1" >/dev/null 2>&1; then
  fail "live sibling with a state log: still returns 1" "returned 0"
else
  pass "live sibling with a state log: still returns 1"
fi
if (
  # shellcheck disable=SC1091
  source "${LIB_DIR}/planner-state.sh"
  REPOS_ROOT="$REPOS_M1A" planner_initiative_abandon "INIT-SIB" ""
) >/dev/null 2>&1; then
  fail "abandon: empty reason is refused" "returned 0"
else
  pass "abandon: empty reason is refused"
fi

echo "--- overlapping shape terms across initiatives does not fire ---"
REPOS_M2="${TMPDIR}/m2/repos"
INITS_M2="${REPOS_M2}/.ticket-auto/initiatives"
SELF_M2="${INITS_M2}/INIT-SELF/artifacts/specs"
SIB_M2="${INITS_M2}/INIT-SIB/artifacts/specs"
mkdir -p "$SELF_M2" "$SIB_M2"

cat >"${SELF_M2}/ebc-a.md" <<'EOF'
## Description

Reads `ValidationOutcome` with fields `valid` and `confidence`.
EOF

cat >"${SIB_M2}/vs6-a.md" <<'EOF'
## Description

`ValidationOutcome` is defined with fields `valid` and `confidence`.
EOF

if planner_crosscheck_contract_mismatch "INIT-SELF" "$SELF_M2" "$REPOS_M2" >/tmp/cm-out.txt 2>&1; then
  pass "overlapping shape: returns 0"
else
  fail "overlapping shape: returns 0" "$(cat /tmp/cm-out.txt)"
fi

echo "--- per-field vs top-level descriptor conflict is CONTRACT_MISMATCH even with overlapping backticks ---"
REPOS_M3="${TMPDIR}/m3/repos"
INITS_M3="${REPOS_M3}/.ticket-auto/initiatives"
SELF_M3="${INITS_M3}/INIT-VS3/artifacts/specs"
SIB_M3="${INITS_M3}/INIT-VS6/artifacts/specs"
mkdir -p "$SELF_M3" "$SIB_M3"

cat >"${SELF_M3}/vs-3a.md" <<'EOF'
## Description

Restructures `_llm_classify()` to return per-field `confidence`, not one
document-level score.
EOF

cat >"${SIB_M3}/vs6-a.md" <<'EOF'
## Description

Every tier provider calling `_llm_classify()` returns JSON with a single
top-level `confidence` key.
EOF

out=$(planner_crosscheck_contract_mismatch "INIT-VS3" "$SELF_M3" "$REPOS_M3")
rc=$?
if [ "$rc" -eq 1 ]; then
  pass "descriptor conflict: returns 1"
else
  fail "descriptor conflict: returns 1" "returned $rc"
fi
case "$out" in
*"CONTRACT_MISMATCH"*"shape-descriptor conflict"*) pass "descriptor conflict: reports shape-descriptor conflict" ;;
*) fail "descriptor conflict: reports shape-descriptor conflict" "got: $out" ;;
esac

echo "--- no sibling initiatives is a fast no-op (AC3) ---"
REPOS_M4="${TMPDIR}/m4/repos"
INITS_M4="${REPOS_M4}/.ticket-auto/initiatives"
SELF_M4="${INITS_M4}/INIT-ONLY/artifacts/specs"
mkdir -p "$SELF_M4"
cat >"${SELF_M4}/vs-a.md" <<'EOF'
## Description

Mentions `SomeStructure` with no siblings around to compare against.
EOF

if planner_crosscheck_contract_mismatch "INIT-ONLY" "$SELF_M4" "$REPOS_M4" >/tmp/cm-noop.txt 2>&1; then
  pass "no siblings: returns 0"
else
  fail "no siblings: returns 0" "$(cat /tmp/cm-noop.txt)"
fi

# ═══════════════════════════════════════════════════════════════════════════
# planner_crosscheck_contract_consumers_unnotified
# ═══════════════════════════════════════════════════════════════════════════

echo "--- retiring a structure without notifying a sibling consumer is CONTRACT_CONSUMERS_UNNOTIFIED ---"
REPOS_C1="${TMPDIR}/c1/repos"
INITS_C1="${REPOS_C1}/.ticket-auto/initiatives"
SELF_C1="${INITS_C1}/INIT-EBC/artifacts/specs"
SIB_C1="${INITS_C1}/INIT-VS6/artifacts/specs"
mkdir -p "$SELF_C1" "$SIB_C1"

cat >"${SELF_C1}/ebc-c.md" <<'EOF'
## Description

This retires `ValidationOutcome`, replacing lib/legacy.py's own call site.
EOF

cat >"${SIB_C1}/vs6-b.md" <<'EOF'
## Description

Gates escalation on reading `ValidationOutcome`.valid.
EOF

cat >"${SIB_C1}/vs6-c.md" <<'EOF'
## Description

Gates DLQ routing on reading `ValidationOutcome`.confidence.
EOF

out=$(planner_crosscheck_contract_consumers_unnotified "INIT-EBC" "$SELF_C1" "$REPOS_C1")
rc=$?
if [ "$rc" -eq 1 ]; then
  pass "unnotified consumers: returns 1"
else
  fail "unnotified consumers: returns 1" "returned $rc"
fi
case "$out" in
*"CONTRACT_CONSUMERS_UNNOTIFIED"*"vs6-b"*) pass "unnotified consumers: names vs6-b" ;;
*) fail "unnotified consumers: names vs6-b" "got: $out" ;;
esac
case "$out" in
*"CONTRACT_CONSUMERS_UNNOTIFIED"*"vs6-c"*) pass "unnotified consumers: names vs6-c" ;;
*) fail "unnotified consumers: names vs6-c" "got: $out" ;;
esac

echo "--- consumer named by slug in the retiring paragraph is acknowledged and not flagged ---"
REPOS_C2="${TMPDIR}/c2/repos"
INITS_C2="${REPOS_C2}/.ticket-auto/initiatives"
SELF_C2="${INITS_C2}/INIT-EBC/artifacts/specs"
SIB_C2="${INITS_C2}/INIT-VS6/artifacts/specs"
mkdir -p "$SELF_C2" "$SIB_C2"

cat >"${SELF_C2}/ebc-c.md" <<'EOF'
## Description

This retires `ValidationOutcome`. vs6-b already migrated off it in the same
release.
EOF

cat >"${SIB_C2}/vs6-b.md" <<'EOF'
## Description

Gates escalation on reading `ValidationOutcome`.valid.
EOF

cat >"${SIB_C2}/vs6-c.md" <<'EOF'
## Description

Gates DLQ routing on reading `ValidationOutcome`.confidence.
EOF

out2=$(planner_crosscheck_contract_consumers_unnotified "INIT-EBC" "$SELF_C2" "$REPOS_C2")
case "$out2" in
*"vs6-b"*) fail "acknowledged consumer: vs6-b not flagged" "got: $out2" ;;
*) pass "acknowledged consumer: vs6-b not flagged" ;;
esac
case "$out2" in
*"vs6-c"*) pass "acknowledged consumer: vs6-c (still unacknowledged) is flagged" ;;
*) fail "acknowledged consumer: vs6-c (still unacknowledged) is flagged" "got: $out2" ;;
esac

echo "--- retirement with no other consumers anywhere is a no-op ---"
REPOS_C3="${TMPDIR}/c3/repos"
INITS_C3="${REPOS_C3}/.ticket-auto/initiatives"
SELF_C3="${INITS_C3}/INIT-EBC/artifacts/specs"
mkdir -p "$SELF_C3"
cat >"${SELF_C3}/ebc-c.md" <<'EOF'
## Description

This retires `SomeLocalHelper`, unused anywhere else.
EOF

if planner_crosscheck_contract_consumers_unnotified "INIT-EBC" "$SELF_C3" "$REPOS_C3" >/tmp/ccu-noop.txt 2>&1; then
  pass "no consumers: returns 0"
else
  fail "no consumers: returns 0" "$(cat /tmp/ccu-noop.txt)"
fi

echo "--- negation separated from its retire-phrase by a wrapped line does not fire (#225) ---"
REPOS_C4="${TMPDIR}/c4/repos"
INITS_C4="${REPOS_C4}/.ticket-auto/initiatives"
SELF_C4="${INITS_C4}/INIT-EBC/artifacts/specs"
SIB_C4="${INITS_C4}/INIT-VS6/artifacts/specs"
mkdir -p "$SELF_C4" "$SIB_C4"

cat >"${SIB_C4}/vs6-b.md" <<'EOF'
## Description

Gates escalation on reading `ValidationOutcome`.valid.
EOF

# Wrap A: the structure's own negation ("is not / retired") straddles the line
# break, so the physical line carrying `ValidationOutcome` also carries the
# preceding sentence's genuine retire-phrase.
cat >"${SELF_C4}/ebc-c.md" <<'EOF'
## Description

Once the deterministic validator lands, the interim shim module is retired. `ValidationOutcome` itself is not
retired. What is retired is the interim module's content.
EOF

out=$(planner_crosscheck_contract_consumers_unnotified "INIT-EBC" "$SELF_C4" "$REPOS_C4")
case "$out" in
*"ValidationOutcome"*) fail "wrapped negation (A): not flagged" "got: $out" ;;
*) pass "wrapped negation (A): not flagged" ;;
esac

# Wrap B: same prose, re-wrapped so the negated sentence shares a physical
# line with the *next* sentence's genuine retire-phrase instead. Line-scoped
# detection flags this one too; sentence-scoped detection flags neither.
cat >"${SELF_C4}/ebc-c.md" <<'EOF'
## Description

Once the deterministic validator lands, the interim shim module is retired.
`ValidationOutcome` itself is not retired. What is retired is the interim module's content.
EOF

out=$(planner_crosscheck_contract_consumers_unnotified "INIT-EBC" "$SELF_C4" "$REPOS_C4")
case "$out" in
*"ValidationOutcome"*) fail "wrapped negation (B): not flagged" "got: $out" ;;
*) pass "wrapped negation (B): not flagged" ;;
esac

echo "--- a genuine retirement wrapped across a line break still fires (#225) ---"
cat >"${SELF_C4}/ebc-c.md" <<'EOF'
## Description

This ticket retires
`ValidationOutcome`, replacing lib/legacy.py's own call site with the new type.
EOF

out=$(planner_crosscheck_contract_consumers_unnotified "INIT-EBC" "$SELF_C4" "$REPOS_C4")
case "$out" in
*"CONTRACT_CONSUMERS_UNNOTIFIED"*"ValidationOutcome"*"vs6-b"*) pass "wrapped retirement: still flagged" ;;
*) fail "wrapped retirement: still flagged" "got: $out" ;;
esac

echo "--- a neighboring bullet preserving a structure is not joined into the retiring one ---"
cat >"${SELF_C4}/ebc-c.md" <<'EOF'
## Description

- Retires the stale copy on `FORMAT_BADGES` once the new renderer lands
- `ValidationOutcome` is preserved unchanged by this ticket
EOF

out=$(planner_crosscheck_contract_consumers_unnotified "INIT-EBC" "$SELF_C4" "$REPOS_C4")
case "$out" in
*"ValidationOutcome"*) fail "neighboring bullet: preserved structure not flagged" "got: $out" ;;
*) pass "neighboring bullet: preserved structure not flagged" ;;
esac

# ── #460: the retired structure must be the retire phrase's object ─────────

REPOS_C5="${TMPDIR}/c5/repos"
INITS_C5="${REPOS_C5}/.ticket-auto/initiatives"
SELF_C5="${INITS_C5}/INIT-HB/artifacts/specs"
SIB_C5="${INITS_C5}/INIT-GW/artifacts/specs"
mkdir -p "$SELF_C5" "$SIB_C5"

# One sibling consumer that reads every structure the fixtures below mention,
# so any attribution of a retirement to one of them surfaces as a finding.
cat >"${SIB_C5}/gw-a.md" <<'EOF'
## Description

The gateway reads `HandoverBatchEntry`, `HandoverBatchEntryStatus`,
`HandoverBatchCancel`, `OldField`, `LegacyCancel`, and `importSummary`.
EOF

echo "--- #460 A1: retire word as domain verb on another noun does not fire ---"
cat >"${SELF_C5}/hb-a.md" <<'EOF'
## Description

The response reports the number of entries removed, keyed by `HandoverBatchEntry`.
Removed rows are kept in `HandoverBatchEntry` for audit.
The admin edits or removes the entry via `HandoverBatchEntry` before import.
EOF
out=$(planner_crosscheck_contract_consumers_unnotified "INIT-HB" "$SELF_C5" "$REPOS_C5")
case "$out" in
*"CONTRACT_CONSUMERS_UNNOTIFIED"*) fail "#460 domain verb: not flagged" "got: $out" ;;
*) pass "#460 domain verb: not flagged" ;;
esac

echo "--- #460 A1: active retirement of the structure still fires ---"
cat >"${SELF_C5}/hb-a.md" <<'EOF'
## Description

The admin flow no longer needs it, so this ticket removes the legacy `HandoverBatchEntry` type.
EOF
out=$(planner_crosscheck_contract_consumers_unnotified "INIT-HB" "$SELF_C5" "$REPOS_C5")
case "$out" in
*"CONTRACT_CONSUMERS_UNNOTIFIED"*"HandoverBatchEntry"*"gw-a"*) pass "#460 active retirement: still flagged" ;;
*) fail "#460 active retirement: still flagged" "got: $out" ;;
esac

echo "--- #460 A2: enum literal named like a retire word does not fire ---"
cat >"${SELF_C5}/hb-a.md" <<'EOF'
## Description

An entry's `HandoverBatchEntryStatus` moves through `READY_FOR_IMPORT`, `REMOVED`, and `COMPLETE`.
Entries in status `REMOVED` stay visible in `HandoverBatchEntry` listings.
EOF
out=$(planner_crosscheck_contract_consumers_unnotified "INIT-HB" "$SELF_C5" "$REPOS_C5")
case "$out" in
*"CONTRACT_CONSUMERS_UNNOTIFIED"*) fail "#460 enum literal: not flagged" "got: $out" ;;
*) pass "#460 enum literal: not flagged" ;;
esac

echo "--- #460 A2: passive retirement of a structure still fires ---"
cat >"${SELF_C5}/hb-a.md" <<'EOF'
## Description

`OldField` is removed once the new status model lands.
EOF
out=$(planner_crosscheck_contract_consumers_unnotified "INIT-HB" "$SELF_C5" "$REPOS_C5")
case "$out" in
*"CONTRACT_CONSUMERS_UNNOTIFIED"*"OldField"*"gw-a"*) pass "#460 passive retirement: still flagged" ;;
*) fail "#460 passive retirement: still flagged" "got: $out" ;;
esac

echo "--- #460 A2: passive retirement in a list still fires for every member ---"
cat >"${SELF_C5}/hb-a.md" <<'EOF'
## Description

`OldField` and `LegacyCancel` will both be removed in this release.
EOF
out=$(planner_crosscheck_contract_consumers_unnotified "INIT-HB" "$SELF_C5" "$REPOS_C5")
case "$out" in
*"OldField"*) pass "#460 passive list: first member flagged" ;;
*) fail "#460 passive list: first member flagged" "got: $out" ;;
esac
case "$out" in
*"LegacyCancel"*) pass "#460 passive list: second member flagged" ;;
*) fail "#460 passive list: second member flagged" "got: $out" ;;
esac

echo "--- #460 A3: a structure gaining a field is not reported as retired ---"
cat >"${SELF_C5}/hb-a.md" <<'EOF'
## Description

`HandoverBatchCancel` gains an optional `atUpload` field.

The old `HandoverBatchCancel` payload is replaced by the extended shape.
EOF
out=$(planner_crosscheck_contract_consumers_unnotified "INIT-HB" "$SELF_C5" "$REPOS_C5")
case "$out" in
*"HandoverBatchCancel"*) fail "#460 addition: extended structure not flagged" "got: $out" ;;
*) pass "#460 addition: extended structure not flagged" ;;
esac

echo "--- #460 A3: a real retirement next to an addition still fires ---"
cat >"${SELF_C5}/hb-a.md" <<'EOF'
## Description

`HandoverBatchCancel` gains an optional `atUpload` field.

This ticket retires `LegacyCancel`, which the extended shape supersedes.
EOF
out=$(planner_crosscheck_contract_consumers_unnotified "INIT-HB" "$SELF_C5" "$REPOS_C5")
case "$out" in
*"CONTRACT_CONSUMERS_UNNOTIFIED"*"LegacyCancel"*"gw-a"*) pass "#460 addition + retirement: retired structure flagged" ;;
*) fail "#460 addition + retirement: retired structure flagged" "got: $out" ;;
esac
case "$out" in
*"HandoverBatchCancel"*) fail "#460 addition + retirement: extended structure not flagged" "got: $out" ;;
*) pass "#460 addition + retirement: extended structure not flagged" ;;
esac

# ═══════════════════════════════════════════════════════════════════════════
# planner_crosscheck_contracts (public entry point)
# ═══════════════════════════════════════════════════════════════════════════

echo "--- public entry point runs all three checks ---"
REPOS_E1="${TMPDIR}/e1/repos"
INITS_E1="${REPOS_E1}/.ticket-auto/initiatives"
SELF_E1="${INITS_E1}/INIT-EBC/artifacts/specs"
mkdir -p "$SELF_E1"
cat >"${SELF_E1}/ebc-a.md" <<'EOF'
## Description

`ClassificationResult` gains fields for tier reached / attempt count.
EOF

out=$(REPOS_ROOT="$REPOS_E1" planner_crosscheck_contracts "INIT-EBC")
rc=$?
if [ "$rc" -eq 1 ]; then
  pass "entry point: returns 1 (undefined-fields finding present)"
else
  fail "entry point: returns 1 (undefined-fields finding present)" "returned $rc"
fi
case "$out" in
*"CONTRACT_UNDEFINED"*) pass "entry point: surfaces CONTRACT_UNDEFINED" ;;
*) fail "entry point: surfaces CONTRACT_UNDEFINED" "got: $out" ;;
esac

echo "--- public entry point fails when artifacts directory is missing ---"
if REPOS_ROOT="${TMPDIR}/e2/repos" planner_crosscheck_contracts "INIT-MISSING" >"${TMPDIR}/ce-out.txt" 2>&1; then
  fail "entry point: missing artifacts dir returns 1" "returned 0"
else
  pass "entry point: missing artifacts dir returns 1"
fi
# The refusal is a message on stderr and nothing on stdout: a caller that reads
# stdout as the finding list must not see "no findings" as the whole answer.
ce_out=$(REPOS_ROOT="${TMPDIR}/e2/repos" planner_crosscheck_contracts "INIT-MISSING" 2>"${TMPDIR}/ce-err.txt")
ce_rc=$?
if [ "$ce_rc" -eq 1 ] && [ -z "$ce_out" ] &&
  grep -qF "artifacts directory not found: ${TMPDIR}/e2/repos/.ticket-auto/initiatives/INIT-MISSING/artifacts" "${TMPDIR}/ce-err.txt"; then
  pass "entry point: missing artifacts dir names the directory on stderr"
else
  fail "entry point: missing artifacts dir names the directory on stderr" "rc=$ce_rc out=$ce_out err=$(cat "${TMPDIR}/ce-err.txt")"
fi

# #459: with REPOS_ROOT unset the entry point refuses; it never reads a guessed
# root. HOME holds a complete initiative with a finding in it, so a check that
# fell back to ~/repos would report that finding, and one that returned 0
# would report the family clean.
echo "--- public entry point refuses when REPOS_ROOT is unset ---"
CE_HOME="${TMPDIR}/e3/home"
mkdir -p "${CE_HOME}/repos/.ticket-auto/initiatives/INIT-EBC/artifacts/specs"
cp "${SELF_E1}/ebc-a.md" "${CE_HOME}/repos/.ticket-auto/initiatives/INIT-EBC/artifacts/specs/"
ce_out=$(
  unset REPOS_ROOT
  HOME="$CE_HOME" planner_crosscheck_contracts "INIT-EBC" 2>"${TMPDIR}/ce-err.txt"
)
ce_rc=$?
if [ "$ce_rc" -eq 1 ]; then
  pass "entry point: unset REPOS_ROOT returns 1"
else
  fail "entry point: unset REPOS_ROOT returns 1" "returned $ce_rc"
fi
if [ -z "$ce_out" ] && grep -qF "REPOS_ROOT is not set" "${TMPDIR}/ce-err.txt"; then
  pass "entry point: unset REPOS_ROOT says so on stderr and reads nothing"
else
  fail "entry point: unset REPOS_ROOT says so on stderr and reads nothing" "out=$ce_out err=$(cat "${TMPDIR}/ce-err.txt")"
fi

# GitHub #640: `printf '%s' "$block" | grep -qiE` under pipefail returned 141
# once grep -q matched an early line while printf was still writing, so a
# deferential paragraph read as non-deferential (every time for a big block).
echo "--- large paragraph with an early deferential phrase, under pipefail ---"
big_block="This shape is modeled on the existing \`AuditEvent\` record."$'\n'
big_block+=$(printf 'filler line for size filler line for size filler line\n%.0s' $(seq 1 4000))
_sp_fail=0
for _ in 1 2 3 4 5; do
  (
    set -o pipefail
    _planner_crosscheck_contracts_is_deferential "$big_block"
  ) || _sp_fail=$((_sp_fail + 1))
done
if [ "$_sp_fail" -eq 0 ]; then
  pass "is_deferential: ${#big_block}-byte block with an early match matches under pipefail"
else
  fail "is_deferential: large block under pipefail" "missed in $_sp_fail/5 runs (SIGPIPE from printf | grep -q)"
fi

# ── F72: a code span holding ERE metacharacters stays literal ───────────────
# The consumers check hands every backtick span of a retire sentence to
# _is_retire_object before the structure filter. `{username, email}` reached
# the ERE as an interval: ugrep (an agent's Bash `grep`) rejected the pattern.
_f72_esc=$(_planner_crosscheck_contracts_ere_escape '{a+b}|[c].*?^$\')
if printf '%s\n' '{a+b}|[c].*?^$\' | command grep -qE "^${_f72_esc}\$" &&
  ! printf '%s\n' 'aab|c' | command grep -qE "^${_f72_esc}\$"; then
  pass "ere_escape: every ERE metacharacter is matched literally"
else
  fail "ere_escape: ERE metacharacters" "escaped=${_f72_esc}"
fi
_f72_err=$(_planner_crosscheck_contracts_is_retire_object \
  'The old `{username, email}` payload is removed.' '{username, email}' 2>&1 >/dev/null)
if _planner_crosscheck_contracts_is_retire_object \
  'The old `{username, email}` payload is removed.' '{username, email}' 2>/dev/null &&
  [ -z "$_f72_err" ]; then
  pass "is_retire_object: brace span is a literal retire object, no regex error (F72)"
else
  fail "is_retire_object: brace span (F72)" "stderr=${_f72_err}"
fi
# Run the same call through ugrep when the harness provides it (the agent's
# grep); GNU grep reads a bad interval as a literal and hides the defect.
_f72_ugrep=""
for _c in "$(command -v ugrep 2>/dev/null)" "$HOME"/.local/share/claude/versions/*; do
  [ -n "$_c" ] && [ -x "$_c" ] && [ -f "$_c" ] && _f72_ugrep="$_c"
done
if [ -n "$_f72_ugrep" ]; then
  _f72_uerr=$(
    grep() { (exec -a ugrep "$_f72_ugrep" -G "$@"); }
    _planner_crosscheck_contracts_is_retire_object \
      'The old `{username, email}` payload is removed.' '{username, email}' 2>&1 >/dev/null
  )
  if [ -z "$_f72_uerr" ]; then
    pass "is_retire_object under ugrep: no regex error (F72)"
  else
    fail "is_retire_object under ugrep (F72)" "$_f72_uerr"
  fi
fi

echo "--- exists_in_repo finds a definition inside a repo named ledgerly ---"
LREPOS="${TMPDIR}/ledgerly-def/repos"
mkdir -p "${LREPOS}/ledgerly/lib"
printf 'export function buildLedgerKey(x) {\n  return x;\n}\n' >"${LREPOS}/ledgerly/lib/keys.ts"
if _planner_crosscheck_contracts_exists_in_repo "$LREPOS" 'buildLedgerKey()'; then
  pass "exists_in_repo: a definition under ledgerly/ resolves"
else
  fail "exists_in_repo: a definition under ledgerly/ resolves" "not found"
fi
case " ${PLANNER_CROSSCHECK_CONTRACTS_EXCLUDE_DIRS[*]} " in
*" ledgerly "*) fail "contracts exclude list names no application repo" "${PLANNER_CROSSCHECK_CONTRACTS_EXCLUDE_DIRS[*]}" ;;
*) pass "contracts exclude list names no application repo" ;;
esac

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
