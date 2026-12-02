#!/usr/bin/env bash
# test-planner-crosscheck-repo-ref.sh — Tests for planner-crosscheck-repo-ref.sh
# (issue #217: Crosscheck must resolve against the ref Discovery explored,
# not whatever branch the live REPOS_ROOT checkout happens to be on).
#
# Run: bash ticket-planner/lib/tests/test-planner-crosscheck-repo-ref.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/.."

source "${LIB_DIR}/planner-state.sh"
source "${LIB_DIR}/planner-crosscheck-repo-ref.sh"
source "${LIB_DIR}/planner-crosscheck-citations.sh"
source "${LIB_DIR}/planner-crosscheck-bypass.sh"
source "${LIB_DIR}/planner-crosscheck-contracts.sh"

TMPDIR=$(mktemp -d)
trap 'rm -rf "$TMPDIR"' EXIT

export REPOS_ROOT="${TMPDIR}/repos"
mkdir -p "$REPOS_ROOT"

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

echo "=== planner-crosscheck-repo-ref tests ==="

# ── Fixture: a git repo with two branches that genuinely differ ────────────
# Mirrors the VS-2 defect exactly: worker/metrics.py exists on develop only.

REPO_DIR="${REPOS_ROOT}/ledgerly"
mkdir -p "${REPO_DIR}/worker"
git -C "$REPOS_ROOT" init -q ledgerly
git -C "$REPO_DIR" config user.email "test@example.com"
git -C "$REPO_DIR" config user.name "Test"

echo "def handler(): pass" >"${REPO_DIR}/worker/main.py"
git -C "$REPO_DIR" add -A
git -C "$REPO_DIR" commit -q -m "main: baseline"
git -C "$REPO_DIR" branch -M main

git -C "$REPO_DIR" checkout -q -b develop
cat >"${REPO_DIR}/worker/metrics.py" <<'EOF'
def record_metric(name, value):
    pass
EOF
git -C "$REPO_DIR" add -A
git -C "$REPO_DIR" commit -q -m "develop: add metrics module"
DEVELOP_SHA=$(git -C "$REPO_DIR" rev-parse HEAD)

# Live checkout lands back on main — develop's file is now invisible to a
# plain filesystem resolve.
git -C "$REPO_DIR" checkout -q main

INIT_ID="INIT-217-test"
planner_state_init "$INIT_ID" "test idea" >/dev/null 2>&1

# ── planner_crosscheck_repo_refs: read-back ─────────────────────────────────

echo "--- planner_crosscheck_repo_refs ---"

OUT=$(planner_crosscheck_repo_refs "$INIT_ID")
if [ -z "$OUT" ]; then
  pass "no repo-ref entries yet returns nothing"
else
  fail "no repo-ref entries yet returns nothing" "$OUT"
fi

planner_state_write "$INIT_ID" "META" "discovery" "repo-ref" "ledgerly@develop@${DEVELOP_SHA}"

OUT=$(planner_crosscheck_repo_refs "$INIT_ID")
if [ "$OUT" = "ledgerly develop ${DEVELOP_SHA}" ]; then
  pass "reads back the recorded repo-ref"
else
  fail "reads back the recorded repo-ref" "$OUT"
fi

# Last-write-wins per repo.
OTHER_SHA="0000000000000000000000000000000000abcd"
planner_state_write "$INIT_ID" "META" "discovery" "repo-ref" "ledgerly@main@${OTHER_SHA}"
OUT=$(planner_crosscheck_repo_refs "$INIT_ID")
if [ "$OUT" = "ledgerly main ${OTHER_SHA}" ]; then
  pass "last-write-wins per repo"
else
  fail "last-write-wins per repo" "$OUT"
fi

# Restore the develop repo-ref for the rest of the tests.
planner_state_write "$INIT_ID" "META" "discovery" "repo-ref" "ledgerly@develop@${DEVELOP_SHA}"

# ── planner_crosscheck_repo_ref_ensure ──────────────────────────────────────

echo "--- planner_crosscheck_repo_ref_ensure ---"

LIVE_SHA=$(git -C "$REPO_DIR" rev-parse HEAD)
OUT=$(planner_crosscheck_repo_ref_ensure "$REPOS_ROOT" "ledgerly" "main" "$LIVE_SHA")
if [ -z "$OUT" ]; then
  pass "matching live checkout is a no-op (no worktree, no exclusion)"
else
  fail "matching live checkout is a no-op" "$OUT"
fi

OUT=$(planner_crosscheck_repo_ref_ensure "$REPOS_ROOT" "ledgerly" "develop" "$DEVELOP_SHA")
if [ "$OUT" = "ledgerly" ]; then
  pass "mismatched live checkout returns the live dir's REPOS_ROOT-relative path to exclude"
else
  fail "mismatched live checkout returns the live dir's REPOS_ROOT-relative path to exclude" "$OUT"
fi

WORKTREE_DIR=$(find "$REPOS_ROOT" -maxdepth 1 -type d -name 'ledgerly-crosscheck-develop-*' | head -1)
if [ -n "$WORKTREE_DIR" ] && [ -f "${WORKTREE_DIR}/worker/metrics.py" ]; then
  pass "worktree created alongside the live repo, containing develop's file"
else
  fail "worktree created alongside the live repo, containing develop's file" "dir='$WORKTREE_DIR'"
fi

if [ "$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD)" = "main" ]; then
  pass "live checkout is untouched — still on main"
else
  fail "live checkout is untouched — still on main" "$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD)"
fi

# Idempotent — a second call reuses the existing worktree rather than failing.
OUT2=$(planner_crosscheck_repo_ref_ensure "$REPOS_ROOT" "ledgerly" "develop" "$DEVELOP_SHA")
if [ "$OUT2" = "ledgerly" ]; then
  pass "second call is idempotent (reuses the existing worktree)"
else
  fail "second call is idempotent" "$OUT2"
fi

# Non-git directory — best-effort no-op, never fatal.
mkdir -p "${REPOS_ROOT}/not-a-repo"
OUT=$(planner_crosscheck_repo_ref_ensure "$REPOS_ROOT" "not-a-repo" "develop" "deadbeef")
if [ -z "$OUT" ]; then
  pass "non-git repo dir is a silent no-op"
else
  fail "non-git repo dir is a silent no-op" "$OUT"
fi

# ── End-to-end: planner_crosscheck_citations resolves against the pinned ref ─

echo "--- planner_crosscheck_citations resolves against Discovery's pinned ref ---"

ARTIFACTS_DIR="${REPOS_ROOT}/.ticket-auto/initiatives/${INIT_ID}/artifacts"
mkdir -p "$ARTIFACTS_DIR"
cat >"${ARTIFACTS_DIR}/proposal.md" <<'EOF'
## Title
Repo-ref test proposal

## Description
Metrics are recorded via `worker/metrics.py:1`.

## Labels
planned
EOF

if planner_crosscheck_citations "$INIT_ID" >/tmp/cc-repo-ref-out.txt 2>&1; then
  pass "citation against develop-only file resolves via the pinned-ref worktree"
else
  fail "citation against develop-only file resolves via the pinned-ref worktree" "$(cat /tmp/cc-repo-ref-out.txt)"
fi

if [ "$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD)" = "main" ]; then
  pass "live checkout still untouched after a full Crosscheck citations run"
else
  fail "live checkout still untouched after a full Crosscheck citations run" "$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD)"
fi

# ── #500: nested repos (REPOS_ROOT/microservices/<repo>) ────────────────────

echo "--- #500: nested repo layout ---"

NESTED_PARENT="${REPOS_ROOT}/microservices"
NESTED_DIR="${NESTED_PARENT}/debt-collection"
mkdir -p "$NESTED_PARENT"
git -C "$NESTED_PARENT" init -q debt-collection
git -C "$NESTED_DIR" config user.email "test@example.com"
git -C "$NESTED_DIR" config user.name "Test"
mkdir -p "${NESTED_DIR}/src"
echo "class Base {}" >"${NESTED_DIR}/src/Base.java"
git -C "$NESTED_DIR" add -A
git -C "$NESTED_DIR" commit -q -m "main: baseline"
git -C "$NESTED_DIR" branch -M main
git -C "$NESTED_DIR" checkout -q -b feature
echo "class Collector {}" >"${NESTED_DIR}/src/Collector.java"
git -C "$NESTED_DIR" add -A
git -C "$NESTED_DIR" commit -q -m "feature: add collector"
NESTED_FEATURE_SHA=$(git -C "$NESTED_DIR" rev-parse HEAD)
git -C "$NESTED_DIR" checkout -q main

OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "microservices/debt-collection")
if [ "$OUT" = "$NESTED_DIR" ]; then
  pass "relative path recorded by Discovery resolves to the nested checkout"
else
  fail "relative path resolves to the nested checkout" "$OUT"
fi

OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "debt-collection")
if [ "$OUT" = "$NESTED_DIR" ]; then
  pass "bare name (older initiatives) resolves by unique search under REPOS_ROOT"
else
  fail "bare name resolves by unique search under REPOS_ROOT" "$OUT"
fi

OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "ledgerly")
if [ "$OUT" = "${REPOS_ROOT}/ledgerly" ]; then
  pass "root-level repo still resolves directly"
else
  fail "root-level repo still resolves directly" "$OUT"
fi

OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "../ledgerly")
if [ -z "$OUT" ]; then
  pass "a path escaping REPOS_ROOT never resolves"
else
  fail "a path escaping REPOS_ROOT never resolves" "$OUT"
fi

# Ambiguity: two same-named checkouts — no guessing.
mkdir -p "${REPOS_ROOT}/commons" "${REPOS_ROOT}/legacy"
git -C "${REPOS_ROOT}/commons" init -q util
git -C "${REPOS_ROOT}/legacy" init -q util
OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "util")
if [ -z "$OUT" ]; then
  pass "an ambiguous bare name resolves to nothing"
else
  fail "an ambiguous bare name resolves to nothing" "$OUT"
fi
OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "commons/util")
if [ "$OUT" = "${REPOS_ROOT}/commons/util" ]; then
  pass "a relative path disambiguates same-named repos"
else
  fail "a relative path disambiguates same-named repos" "$OUT"
fi

# Acceptance: Crosscheck creates the pinned-ref worktree for a nested repo
# whose live checkout has moved.
OUT=$(planner_crosscheck_repo_ref_ensure "$REPOS_ROOT" "debt-collection" "feature" "$NESTED_FEATURE_SHA")
NESTED_WT=$(find "$NESTED_PARENT" -maxdepth 1 -type d -name 'debt-collection-crosscheck-feature-*' | head -1)
if [ "$OUT" = "microservices/debt-collection" ] && [ -f "${NESTED_WT}/src/Collector.java" ]; then
  pass "nested repo with a moved live checkout gets a pinned-ref worktree beside it"
else
  fail "nested repo gets a pinned-ref worktree beside it" "out='$OUT' wt='$NESTED_WT'"
fi

# A same-named checkout *inside* a crosscheck worktree directory must not
# make the bare name ambiguous — the `*-crosscheck-*` prune has to fire.
mkdir -p "${REPOS_ROOT}/x-crosscheck-y/debt-collection/.git"
OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "debt-collection")
if [ "$OUT" = "$NESTED_DIR" ]; then
  pass "crosscheck worktree directories are never resolution candidates"
else
  fail "crosscheck worktree directories are never resolution candidates" "$OUT"
fi
rm -rf "${REPOS_ROOT}/x-crosscheck-y"

# Glob metacharacters in a recorded name match literally, not as a pattern.
OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "debt-*")
if [ -z "$OUT" ]; then
  pass "a glob in a recorded name never matches a real repo"
else
  fail "a glob in a recorded name never matches a real repo" "$OUT"
fi

# A stale relative path never falls back to a name search (which would pick
# another same-named repo).
mv "${REPOS_ROOT}/commons/util" "${REPOS_ROOT}/commons/util-moved"
OUT=$(planner_crosscheck_repo_dir "$REPOS_ROOT" "commons/util")
if [ -z "$OUT" ]; then
  pass "a stale relative path resolves to nothing, not to a same-named repo elsewhere"
else
  fail "a stale relative path resolves to nothing" "$OUT"
fi
rm -rf "${REPOS_ROOT}/commons" "${REPOS_ROOT}/legacy"

# A symlinked REPOS_ROOT is followed by the bare-name search.
ln -s "$REPOS_ROOT" "${TMPDIR}/repos-link"
OUT=$(planner_crosscheck_repo_dir "${TMPDIR}/repos-link" "debt-collection")
if [ "$OUT" = "${TMPDIR}/repos-link/microservices/debt-collection" ]; then
  pass "a bare name resolves under a symlinked REPOS_ROOT"
else
  fail "a bare name resolves under a symlinked REPOS_ROOT" "$OUT"
fi

# ── #500 review: anchored exclusion, dedupe, end-to-end nested citations ────

echo "--- #500: nested citations end to end ---"

# microservices/gateway: live on main, Discovery pinned it at feature.
GW_DIR="${NESTED_PARENT}/gateway"
git -C "$NESTED_PARENT" init -q gateway
git -C "$GW_DIR" config user.email "test@example.com"
git -C "$GW_DIR" config user.name "Test"
mkdir -p "${GW_DIR}/src"
echo "class Router {}" >"${GW_DIR}/src/Router.java"
git -C "$GW_DIR" add -A
git -C "$GW_DIR" commit -q -m "main: baseline"
git -C "$GW_DIR" branch -M main
git -C "$GW_DIR" checkout -q -b feature
echo "class RateLimiter {}" >"${GW_DIR}/src/RateLimiter.java"
git -C "$GW_DIR" add -A
git -C "$GW_DIR" commit -q -m "feature: rate limiter"
GW_FEATURE_SHA=$(git -C "$GW_DIR" rev-parse HEAD)
git -C "$GW_DIR" checkout -q main
echo "class LiveOnlySymbol {}" >"${GW_DIR}/src/LiveOnly.java"
git -C "$GW_DIR" add -A
git -C "$GW_DIR" commit -q -m "main: moved on since Discovery"

# Sibling repo with a package directory that shares the gateway's name.
BILLING_DIR="${NESTED_PARENT}/billing"
mkdir -p "${BILLING_DIR}/src/main/java/com/x/gateway"
git -C "$NESTED_PARENT" init -q billing
echo "class BillingGatewayClient {}" >"${BILLING_DIR}/src/main/java/com/x/gateway/Client.java"

NINIT="INIT-500-nested"
planner_state_init "$NINIT" "nested test" >/dev/null 2>&1
# An older run recorded the bare name, the newer one the relative path —
# both name the same checkout and must yield exactly one entry/worktree.
planner_state_write "$NINIT" "META" "discovery" "repo-ref" "gateway@feature@${GW_FEATURE_SHA}"
planner_state_write "$NINIT" "META" "discovery" "repo-ref" "microservices/gateway@feature@${GW_FEATURE_SHA}"

OUT=$(planner_crosscheck_repo_refs_resolved "$NINIT" "$REPOS_ROOT")
if [ "$(printf '%s\n' "$OUT" | grep -c .)" -eq 1 ] &&
  [ "$(printf '%s' "$OUT" | cut -d$'\037' -f2)" = "microservices/gateway" ]; then
  pass "bare-name and relative-path refs to one checkout dedupe, last write wins"
else
  fail "bare-name and relative-path refs dedupe" "$OUT"
fi

OUT=$(planner_crosscheck_repo_ref_setup "$NINIT" "$REPOS_ROOT")
WT_COUNT=$(find "$NESTED_PARENT" -maxdepth 1 -type d -name 'gateway-crosscheck-*' | grep -c .)
if [ "$OUT" = "microservices/gateway" ] && [ "$WT_COUNT" -eq 1 ]; then
  pass "setup returns the anchored relative path and creates exactly one worktree"
else
  fail "setup returns the anchored relative path, one worktree" "out='$OUT' worktrees=$WT_COUNT"
fi

NART="${REPOS_ROOT}/.ticket-auto/initiatives/${NINIT}/artifacts"
mkdir -p "$NART"
cat >"${NART}/proposal.md" <<'EOF'
## Title
Nested repo-ref test proposal

## Description
The client lives at `src/main/java/com/x/gateway/Client.java:1` and the
limiter at `src/RateLimiter.java:1`. Billing mirrors the existing `BillingGatewayClient`.

## Labels
planned
EOF

if planner_crosscheck_citations "$NINIT" >"${TMPDIR}/cc-nested.txt" 2>&1; then
  pass "sibling repo's same-named package dir is not excluded with the live repo"
else
  fail "sibling repo's same-named package dir is not excluded" "$(cat "${TMPDIR}/cc-nested.txt")"
fi

# The live (moved-on) checkout is still excluded: a symbol that exists only
# there, not at the pinned ref, must not count as a precedent.
cat >"${NART}/proposal.md" <<'EOF'
## Title
Nested repo-ref test proposal

## Description
Routing mirrors the existing `LiveOnlySymbol`.

## Labels
planned
EOF
if planner_crosscheck_citations "$NINIT" >"${TMPDIR}/cc-nested2.txt" 2>&1; then
  fail "live-only symbol is excluded in favour of the pinned ref" "$(cat "${TMPDIR}/cc-nested2.txt")"
elif grep -q "PRECEDENT_NOT_FOUND.*LiveOnlySymbol" "${TMPDIR}/cc-nested2.txt"; then
  pass "live-only symbol is excluded in favour of the pinned ref"
else
  fail "live-only symbol is excluded in favour of the pinned ref" "$(cat "${TMPDIR}/cc-nested2.txt")"
fi

if [ "${#PLANNER_CROSSCHECK_EXCLUDE_PATHS[@]}" -eq 0 ]; then
  pass "anchored exclusions are restored after the run"
else
  fail "anchored exclusions are restored after the run" "${PLANNER_CROSSCHECK_EXCLUDE_PATHS[*]}"
fi

if [ "$(git -C "$NESTED_DIR" rev-parse --abbrev-ref HEAD)" = "main" ]; then
  pass "nested live checkout is untouched"
else
  fail "nested live checkout is untouched" "$(git -C "$NESTED_DIR" rev-parse --abbrev-ref HEAD)"
fi

# ── Rehearsal F23: code read from a ref Discovery did not pin ───────────────
# Mirrors iter-02: the live checkout is main@<empty baseline>; the backend
# exists only on origin/main. Discovery read origin/main via `git show` but
# pinned main, so every citation failed with a bare "no file matches".

echo "--- F23: unresolved citation names the ref that holds the file ---"

F23_DIR="${REPOS_ROOT}/sandbox"
git -C "$REPOS_ROOT" init -q sandbox
git -C "$F23_DIR" config user.email "test@example.com"
git -C "$F23_DIR" config user.name "Test"
echo "# sandbox" >"${F23_DIR}/README.md"
git -C "$F23_DIR" add -A
git -C "$F23_DIR" commit -q -m "baseline"
git -C "$F23_DIR" branch -M main
F23_BASE_SHA=$(git -C "$F23_DIR" rev-parse HEAD)
git -C "$F23_DIR" checkout -q -b tmp-backend
mkdir -p "${F23_DIR}/backend"
printf 'const app = 1;\nmodule.exports = app;\n' >"${F23_DIR}/backend/server.js"
git -C "$F23_DIR" add -A
git -C "$F23_DIR" commit -q -m "backend"
F23_REMOTE_SHA=$(git -C "$F23_DIR" rev-parse HEAD)
git -C "$F23_DIR" checkout -q main
git -C "$F23_DIR" update-ref refs/remotes/origin/main "$F23_REMOTE_SHA"
git -C "$F23_DIR" branch -q -D tmp-backend

F23_PINNED=$(printf '%s\037%s\037%s\037%s' "$F23_DIR" "sandbox" "main" "$F23_BASE_SHA")

OUT=$(planner_crosscheck_other_ref_hint "$REPOS_ROOT" "sandbox/backend/server.js" "$F23_PINNED")
if [ "$OUT" = "backend/server.js exists on origin/main but not on pinned sandbox@main@${F23_BASE_SHA:0:7}" ]; then
  pass "hint names the other ref for a repo-prefixed path"
else
  fail "hint names the other ref for a repo-prefixed path" "$OUT"
fi

OUT=$(planner_crosscheck_other_ref_hint "$REPOS_ROOT" "backend/server.js" "$F23_PINNED")
case "$OUT" in
"backend/server.js exists on origin/main but not on pinned "*) pass "hint works for a repo-relative path" ;;
*) fail "hint works for a repo-relative path" "$OUT" ;;
esac

OUT=$(planner_crosscheck_other_ref_hint "$REPOS_ROOT" "backend/nope.js" "$F23_PINNED")
if [ -z "$OUT" ]; then
  pass "no hint when no ref holds the file"
else
  fail "no hint when no ref holds the file" "$OUT"
fi

OUT=$(planner_crosscheck_other_ref_hint "$REPOS_ROOT" "README.md" "$F23_PINNED")
if [ -z "$OUT" ]; then
  pass "no hint when the pinned commit already holds the file"
else
  fail "no hint when the pinned commit already holds the file" "$OUT"
fi

F23_INIT="INIT-F23-test"
planner_state_init "$F23_INIT" "test idea" >/dev/null 2>&1
planner_state_write "$F23_INIT" "META" "discovery" "repo-ref" "sandbox@main@${F23_BASE_SHA}"
F23_ART="${REPOS_ROOT}/.ticket-auto/initiatives/${F23_INIT}/artifacts"
mkdir -p "$F23_ART"
cat >"${F23_ART}/proposal.md" <<'EOF'
## Title
F23 proposal

## Description
The app is exported from `sandbox/backend/server.js:2`.

## Labels
planned
EOF

if planner_crosscheck_citations "$F23_INIT" >"${TMPDIR}/cc-f23.txt" 2>&1; then
  fail "citation into an unpinned ref fails" "$(cat "${TMPDIR}/cc-f23.txt")"
elif grep -q "CITATION_UNRESOLVED .*exists on origin/main but not on pinned sandbox@main@${F23_BASE_SHA:0:7}" "${TMPDIR}/cc-f23.txt"; then
  pass "CITATION_UNRESOLVED names the ref Discovery read but did not pin"
else
  fail "CITATION_UNRESOLVED names the ref Discovery read but did not pin" "$(cat "${TMPDIR}/cc-f23.txt")"
fi

if [ -z "$PLANNER_CROSSCHECK_PINNED_REFS" ]; then
  pass "pinned refs are restored after the run"
else
  fail "pinned refs are restored after the run" "$PLANNER_CROSSCHECK_PINNED_REFS"
fi

# Discovery now pins the ref it read (read_ref=origin/main): the same citation
# resolves through the pinned-ref worktree.
planner_state_write "$F23_INIT" "META" "discovery" "repo-ref" "sandbox@origin/main@${F23_REMOTE_SHA}"
if planner_crosscheck_citations "$F23_INIT" >"${TMPDIR}/cc-f23b.txt" 2>&1; then
  pass "pinning the remote ref Discovery read makes the citation resolve"
else
  fail "pinning the remote ref Discovery read makes the citation resolve" "$(cat "${TMPDIR}/cc-f23b.txt")"
fi

if [ "$(git -C "$F23_DIR" rev-parse --abbrev-ref HEAD)" = "main" ]; then
  pass "F23 live checkout is untouched"
else
  fail "F23 live checkout is untouched" "$(git -C "$F23_DIR" rev-parse --abbrev-ref HEAD)"
fi

# ── Bypass and contracts sweeps search the pinned ref too ───────────────────
# Both sweeps used to grep all of REPOS_ROOT: the live (wrong-branch) checkout
# and the pinned-ref worktree alike, so a writer present only on the live
# branch was reported, one present on both was reported twice, and a stale
# worktree from an earlier run added a third copy at some other ref.
# A REPOS_ROOT of its own, so the fixtures above do not leak in.

echo "--- bypass/contracts sweeps: Discovery-pinned ref ---"

_SAVED_REPOS_ROOT="$REPOS_ROOT"
export REPOS_ROOT="${TMPDIR}/sweeps"
mkdir -p "$REPOS_ROOT"

SVC_DIR="${REPOS_ROOT}/svc"
git -C "$REPOS_ROOT" init -q svc
git -C "$SVC_DIR" config user.email "test@example.com"
git -C "$SVC_DIR" config user.name "Test"
mkdir -p "${SVC_DIR}/app"
echo "balance_total = load_balance()" >"${SVC_DIR}/app/common_writer.py"
git -C "$SVC_DIR" add -A
git -C "$SVC_DIR" commit -q -m "main: baseline"
git -C "$SVC_DIR" branch -M main
SVC_BASE_SHA=$(git -C "$SVC_DIR" rev-parse HEAD)
git -C "$SVC_DIR" checkout -q -b feature
cat >"${SVC_DIR}/app/pinned_writer.py" <<'EOF'
balance_total = 0
def PinnedOutcome(): pass
EOF
git -C "$SVC_DIR" add -A
git -C "$SVC_DIR" commit -q -m "feature: pinned writer"
SVC_PIN_SHA=$(git -C "$SVC_DIR" rev-parse HEAD)
git -C "$SVC_DIR" checkout -q main
cat >"${SVC_DIR}/app/live_writer.py" <<'EOF'
balance_total = compute()
def LiveOutcome(): pass
EOF
git -C "$SVC_DIR" add -A
git -C "$SVC_DIR" commit -q -m "main: moved on since Discovery"

# A stale worktree an earlier run left at another ref (the baseline).
STALE_WT=$(planner_crosscheck_repo_ref_worktree_dir "$SVC_DIR" "old" "$SVC_BASE_SHA")
git -C "$SVC_DIR" worktree add -q --detach "$STALE_WT" "$SVC_BASE_SHA" >/dev/null 2>&1

# A real repo whose name merely contains -crosscheck- is never excluded.
KIT_DIR="${REPOS_ROOT}/tools-crosscheck-kit"
git -C "$REPOS_ROOT" init -q tools-crosscheck-kit
mkdir -p "${KIT_DIR}/bin"
echo "balance_total = kit_value()" >"${KIT_DIR}/bin/kit_writer.py"

SWEEP_INIT="INIT-SWEEP-pin"
planner_state_init "$SWEEP_INIT" "sweep pinned-ref test" >/dev/null 2>&1
planner_state_write "$SWEEP_INIT" "META" "discovery" "repo-ref" "svc@feature@${SVC_PIN_SHA}"
SWEEP_ART="${REPOS_ROOT}/.ticket-auto/initiatives/${SWEEP_INIT}/artifacts"
mkdir -p "${SWEEP_ART}/specs"
cat >"${SWEEP_ART}/specs/sweep-a.md" <<'EOF'
## Description

The ledger total `balance_total` must be locked after close.

Reads `LiveOutcome` with fields `amount` and `currency`.

Reads `PinnedOutcome` with fields `amount` and `currency`.
EOF

SIB_SPECS="${REPOS_ROOT}/.ticket-auto/initiatives/INIT-SWEEP-sib/artifacts/specs"
mkdir -p "$SIB_SPECS"
cat >"${SIB_SPECS}/sib-a.md" <<'EOF'
## Description

`LiveOutcome` is defined with fields `status` and `code`.

`PinnedOutcome` is defined with fields `status` and `code`.
EOF

OUT=$(planner_crosscheck_search_excludes "$SWEEP_INIT" "$REPOS_ROOT" 2>/dev/null)
EXPECTED=$(printf '%s\n%s' "svc" "${STALE_WT#"${REPOS_ROOT}"/}")
if [ "$OUT" = "$EXPECTED" ]; then
  pass "search scope excludes the replaced live checkout and the stale worktree only"
else
  fail "search scope excludes the replaced live checkout and the stale worktree only" "got: $OUT"
fi
PIN_WT=$(planner_crosscheck_repo_ref_worktree_dir "$SVC_DIR" "feature" "$SVC_PIN_SHA")

planner_crosscheck_bypass "$SWEEP_INIT" >"${TMPDIR}/sweep-bypass.txt" 2>&1
if grep -q "BYPASS_PATH_UNADDRESSED.*${PIN_WT}/app/pinned_writer.py" "${TMPDIR}/sweep-bypass.txt"; then
  pass "bypass: a writer only on the pinned ref is reported"
else
  fail "bypass: a writer only on the pinned ref is reported" "$(cat "${TMPDIR}/sweep-bypass.txt")"
fi
if grep -q "live_writer.py" "${TMPDIR}/sweep-bypass.txt"; then
  fail "bypass: a writer only on the live wrong-branch checkout is not reported" "$(cat "${TMPDIR}/sweep-bypass.txt")"
else
  pass "bypass: a writer only on the live wrong-branch checkout is not reported"
fi
if [ "$(grep -c "common_writer.py" "${TMPDIR}/sweep-bypass.txt")" -eq 1 ] &&
  grep -q "${PIN_WT}/app/common_writer.py" "${TMPDIR}/sweep-bypass.txt"; then
  pass "bypass: a writer on every ref is reported once, from the pinned worktree"
else
  fail "bypass: a writer on every ref is reported once, from the pinned worktree" "$(cat "${TMPDIR}/sweep-bypass.txt")"
fi
if grep -q "kit_writer.py" "${TMPDIR}/sweep-bypass.txt"; then
  pass "bypass: a real repo named *-crosscheck-* is still searched"
else
  fail "bypass: a real repo named *-crosscheck-* is still searched" "$(cat "${TMPDIR}/sweep-bypass.txt")"
fi

planner_crosscheck_contracts "$SWEEP_INIT" >"${TMPDIR}/sweep-contracts.txt" 2>&1
if grep -q "CONTRACT_MISMATCH.*LiveOutcome" "${TMPDIR}/sweep-contracts.txt"; then
  pass "contracts: a definition only on the live wrong-branch checkout is not found"
else
  fail "contracts: a definition only on the live wrong-branch checkout is not found" "$(cat "${TMPDIR}/sweep-contracts.txt")"
fi
if grep -q "CONTRACT_MISMATCH.*PinnedOutcome" "${TMPDIR}/sweep-contracts.txt"; then
  fail "contracts: a definition only on the pinned ref is found" "$(cat "${TMPDIR}/sweep-contracts.txt")"
else
  pass "contracts: a definition only on the pinned ref is found"
fi

if [ "${#PLANNER_CROSSCHECK_EXCLUDE_PATHS[@]}" -eq 0 ]; then
  pass "sweeps leave the global exclusions untouched"
else
  fail "sweeps leave the global exclusions untouched" "${PLANNER_CROSSCHECK_EXCLUDE_PATHS[*]}"
fi
if [ "$(git -C "$SVC_DIR" rev-parse --abbrev-ref HEAD)" = "main" ] &&
  [ -z "$(git -C "$SVC_DIR" status --porcelain)" ]; then
  pass "sweeps leave the live checkout untouched"
else
  fail "sweeps leave the live checkout untouched" "$(git -C "$SVC_DIR" status --short --branch)"
fi

# No pinned refs (older initiatives): no exclusions, and both sweeps search
# REPOS_ROOT exactly as before — live checkout and every worktree included.
NOPIN_INIT="INIT-SWEEP-nopin"
planner_state_init "$NOPIN_INIT" "sweep no-pin test" >/dev/null 2>&1
NOPIN_ART="${REPOS_ROOT}/.ticket-auto/initiatives/${NOPIN_INIT}/artifacts"
mkdir -p "${NOPIN_ART}/specs"
cp "${SWEEP_ART}/specs/sweep-a.md" "${NOPIN_ART}/specs/sweep-a.md"
OUT=$(planner_crosscheck_search_excludes "$NOPIN_INIT" "$REPOS_ROOT" 2>/dev/null)
if [ -z "$OUT" ]; then
  pass "no pinned refs: search scope excludes nothing"
else
  fail "no pinned refs: search scope excludes nothing" "got: $OUT"
fi
planner_crosscheck_bypass "$NOPIN_INIT" >"${TMPDIR}/sweep-nopin.txt" 2>&1
planner_crosscheck_bypass_sweep "${NOPIN_ART}/specs" "$REPOS_ROOT" >"${TMPDIR}/sweep-nopin-bare.txt" 2>&1
# The bare sweep never computes a search scope, so it is today's behaviour.
if grep -q "${SVC_DIR}/app/live_writer.py" "${TMPDIR}/sweep-nopin.txt" &&
  grep -q "${STALE_WT}/app/common_writer.py" "${TMPDIR}/sweep-nopin.txt" &&
  diff -q <(grep BYPASS "${TMPDIR}/sweep-nopin.txt") "${TMPDIR}/sweep-nopin-bare.txt" >/dev/null; then
  pass "no pinned refs: bypass searches the live checkout and every worktree, as before"
else
  fail "no pinned refs: bypass searches as before" "$(cat "${TMPDIR}/sweep-nopin.txt")"
fi
if _planner_crosscheck_contracts_exists_in_repo "$REPOS_ROOT" 'LiveOutcome()'; then
  pass "no pinned refs: a bare contracts search still reads the live checkout"
else
  fail "no pinned refs: a bare contracts search still reads the live checkout" "not found"
fi

export REPOS_ROOT="$_SAVED_REPOS_ROOT"

echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
