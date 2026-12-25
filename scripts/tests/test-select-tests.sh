#!/usr/bin/env bash
# Tests for scripts/select-tests.sh — which test commands a PR's CI run needs —
# and its use with run-tests.sh --only on the real Makefile.
set -uo pipefail

# CI exports TEST_ONLY (and a developer may export the others) for the real
# run; these tests drive run-tests.sh on their own fixtures and must not
# inherit any of them.
unset TEST_ONLY TEST_SHARD TEST_JOBS TEST_LOG_DIR TEST_MAKEFILE TEST_TIMEOUT TEST_DURATIONS

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
SEL="$ROOT/scripts/select-tests.sh"
RUNNER="$ROOT/scripts/run-tests.sh"
PASS=0
FAIL=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

ok() {
  PASS=$((PASS + 1))
  echo "  PASS: $1"
}
bad() {
  FAIL=$((FAIL + 1))
  echo "  FAIL: $1"
}
# sel PATH... — the selection for these changed paths.
sel() { printf '%s\n' "$@" | bash "$SEL" 2>/dev/null; }
expect() {
  local name="$1" want="$2" got
  shift 2
  got=$(sel "$@")
  [ "$got" = "$want" ] && ok "$name" || bad "$name: want [$want], got [$got]"
}

FF=fleet-controller/lib/tests/test-fleet-features.sh
# DD also carries test-plugin-requires.sh, which sorts directly after it.
DD="ticket-auto-pipeline/lib/tests/test-diagram-drift.sh ticket-auto-pipeline/lib/tests/test-plugin-requires.sh"
SR=ticket-auto-pipeline/lib/tests/test-skill-references.sh
TC=ticket-auto-pipeline/lib/tests/test-ticket-create.sh
AT=ticket-auto-pipeline/lib/tests/test-agent-tool-coverage.sh
LS=ticket-auto-pipeline/lib/tests/test-lib-sync-callers.sh
CS=scripts/tests/test-corpus-scrub.sh
EG=scripts/tests/test-eval-grade.sh
ER="scripts/tests/test-bash-worker-reads.sh scripts/tests/test-check-eval-stamp.sh $EG scripts/tests/test-eval-render.sh scripts/tests/test-no-eval-source.sh scripts/tests/test-plugin-update-e2e.sh scripts/tests/test-shared-copies.sh"
# What a grill-me change selects inside ticket-auto-pipeline (GRILL_TAP) and
# everything a ticket-planner change selects (PLANNER): the scans plus the
# single test files outside the plugin that read its files.
GRILL_TAP="ticket-auto-pipeline/lib/tests/test-diagram-drift.sh $LS ticket-auto-pipeline/lib/tests/test-plugin-requires.sh $SR"
PLANNER="$FF scripts/tests/test-bash-worker-reads.sh scripts/tests/test-check-eval-stamp.sh $CS $EG scripts/tests/test-eval-render.sh scripts/tests/test-no-eval-source.sh scripts/tests/test-plugin-update-e2e.sh scripts/tests/test-shared-copies.sh $AT $GRILL_TAP $TC ticket-planner/"

echo "=== one changed path ==="
expect "grill-me: itself, ticket-planner, test-lib-sync-callers.sh and the scans" \
  "$FF grill-me/ $ER $GRILL_TAP ticket-planner/" grill-me/lib/grill-seal.sh
expect "ticket-planner: itself, the four test files that read it and the scans" \
  "$PLANNER" ticket-planner/lib/planner-state.sh
expect "fleet-controller: itself, ticket-auto, ticket-planner, scripts" \
  "fleet-controller/ scripts/ ticket-auto-pipeline/ ticket-planner/" fleet-controller/fleetd/supervisor.py
expect "ticket-auto-pipeline: every group, said as all" all ticket-auto-pipeline/lib/linear-api.sh
# ticket-approve/approve.sh runs fleetd/terminal_decision.py
# (control-recorded-facts slice 3): a change to it runs the pipeline's tests.
expect "terminal_decision.py: ticket-auto-pipeline's approve test runs" \
  "fleet-controller/ scripts/ ticket-auto-pipeline/ ticket-planner/" fleet-controller/fleetd/terminal_decision.py
# control-git.sh runs fleet-controller's bin/spawner-run, and fleetd's
# self-check runs the pipeline's worker-job.sh (two-user-split P6).
expect "spawner_run.py: ticket-auto-pipeline's worker job test runs" \
  "fleet-controller/ scripts/ ticket-auto-pipeline/ ticket-planner/" fleet-controller/fleetd/spawner_run.py
expect "worker-job.sh: fleet-controller's tests run (all)" all \
  ticket-auto-pipeline/lib/worker-job.sh
# fleetd/tests/test_content_id_compare.py runs these two scripts' functions
# against fleet-controller/fleetd/content_id.py (decision-ledger).
expect "plan-binding.sh: fleet-controller's comparison test runs (all)" all \
  ticket-auto-pipeline/lib/plan-binding.sh
expect "regression-risk.sh: fleet-controller's comparison test runs (all)" all \
  ticket-auto-pipeline/lib/regression-risk.sh
expect "a plugin doc counts as the plugin (tests read docs)" \
  "$PLANNER" ticket-planner/skills/ticket-planner/SKILL.md
# A plugin's evals/ (reviewer-eval-harness) is plugin content like any other
# path: ticket-auto-pipeline's reaches scripts/ through DEPENDENTS, which is
# where the eval drift and stamp tests live.
expect "ticket-auto-pipeline/evals: every group, said as all" all \
  ticket-auto-pipeline/evals/dor-semantic/case/prompt.md
expect "ticket-planner/evals: the plugin's own selection" \
  "$PLANNER" ticket-planner/evals/goldfish/case/prompt.md
expect "root notes (CHANGELOG.md) run nothing" none CHANGELOG.md
expect "root notes (next.md) run nothing" none next.md
for p in README.md CLAUDE.md .github/workflows/test.yml scripts/run-tests.sh Makefile \
  docs/index.html .claude-plugin/marketplace.json .gitignore LICENSE new-plugin/lib/x.sh; do
  expect "$p runs everything" all "$p"
done
expect "a file named like a plugin at the root runs everything" all ticket-planner

echo "=== several changed paths ==="
expect "notes plus a plugin: the plugin's selection" \
  "$FF grill-me/ $ER $GRILL_TAP ticket-planner/" CHANGELOG.md next.md grill-me/lib/grill-seal.sh
expect "two plugins: the union" \
  "${PLANNER/"$FF "/"$FF grill-me/ "}" ticket-planner/x grill-me/y
expect "a plugin plus scripts/: everything" all grill-me/x scripts/select-tests.sh
expect "ticket-auto plus grill-me: every group, said as all" all \
  ticket-auto-pipeline/lib/a.sh grill-me/b
expect "ticket-planner plus fleet-controller: no single-file entry inside a whole group" \
  "fleet-controller/ scripts/ ticket-auto-pipeline/ ticket-planner/" \
  ticket-planner/a fleet-controller/b
got=$(printf '' | bash "$SEL" 2>/dev/null)
[ "$got" = all ] && ok "an empty change list runs everything" || bad "empty list gave [$got]"
got=$(printf '\n\n' | bash "$SEL" 2>/dev/null)
[ "$got" = all ] && ok "blank lines only run everything" || bad "blank lines gave [$got]"
printf 'grill-me/a\nnext.md\n' >"$TMP/changed.txt"
got=$(bash "$SEL" --files "$TMP/changed.txt" 2>"$TMP/why.txt")
[ "$got" = "$FF grill-me/ $ER $GRILL_TAP ticket-planner/" ] && ok "--files FILE reads the list" || bad "--files gave [$got]"
grep -q "next.md -> no tests" "$TMP/why.txt" && grep -q "grill-me/a -> grill-me ticket-planner" "$TMP/why.txt" &&
  ok "the reason for each path goes to stderr" || bad "reasons: $(cat "$TMP/why.txt")"

echo "=== usage errors exit 2 ==="
bash "$SEL" --bogus </dev/null >/dev/null 2>&1
[ $? -eq 2 ] && ok "unknown option" || bad "unknown option did not exit 2"
bash "$SEL" --files "$TMP/no-such" >/dev/null 2>&1
[ $? -eq 2 ] && ok "--files with a missing file" || bad "missing --files did not exit 2"
bash "$SEL" --base >/dev/null 2>&1
[ $? -eq 2 ] && ok "--base with no value" || bad "--base with no value did not exit 2"

echo "=== --base REF diffs against HEAD in the current repo ==="
R="$TMP/repo"
mkdir -p "$R/grill-me/lib"
(
  cd "$R" &&
    git init -q &&
    git config user.email t@example.invalid &&
    git config user.name t &&
    git config commit.gpgsign false &&
    echo a >grill-me/lib/a.sh &&
    echo n >next.md &&
    git add . &&
    git commit -qm one &&
    echo b >>grill-me/lib/a.sh &&
    echo m >>next.md &&
    git commit -qam two
) || bad "fixture repo setup failed"
got=$(cd "$R" && bash "$SEL" --base HEAD~1 2>/dev/null)
[ "$got" = "$FF grill-me/ $ER $GRILL_TAP ticket-planner/" ] && ok "--base HEAD~1 selects the commit's plugin" || bad "--base gave [$got]"
(cd "$R" && bash "$SEL" --base no-such-ref >/dev/null 2>&1)
[ $? -eq 2 ] && ok "a bad --base ref exits 2 (the caller runs everything)" || bad "bad ref did not exit 2"

# A moved file changes two places: the one it left and the one it arrived at.
# The old path must reach the rules too, or the tests of the plugin the file
# left (which may still source the old path) are not selected.
(
  cd "$R" &&
    mkdir -p fleet-controller/lib ticket-planner/lib scripts &&
    printf 'one\ntwo\nthree\nfour\n' >fleet-controller/lib/x.sh &&
    printf 'five\nsix\nseven\neight\n' >scripts/foo.sh &&
    git add . &&
    git commit -qm three &&
    git mv fleet-controller/lib/x.sh ticket-planner/lib/x.sh &&
    git commit -qm four &&
    git mv scripts/foo.sh grill-me/lib/foo.sh &&
    git commit -qm five
) || bad "fixture repo setup for the moved files failed"
got=$(cd "$R" && git -c diff.renames=true diff --name-only HEAD~2 HEAD~1)
[ "$got" = "ticket-planner/lib/x.sh" ] && ok "fixture: plain git diff lists a moved file by its new path only" ||
  bad "fixture: git diff did not detect the move, got [$got]"
got=$(cd "$R" && git checkout -q HEAD~1 && bash "$SEL" --base HEAD~1 2>"$TMP/why-mv.txt")
case " $got " in
*" fleet-controller/ "*" ticket-planner/ "*) ok "a file moved out of fleet-controller selects fleet-controller's tests" ;;
*) bad "a file moved from fleet-controller to ticket-planner gave [$got]" ;;
esac
grep -q "fleet-controller/lib/x.sh -> fleet-controller" "$TMP/why-mv.txt" &&
  ok "the old path of a moved file is given its own reason" || bad "reasons: $(cat "$TMP/why-mv.txt")"
got=$(cd "$R" && git checkout -q - && bash "$SEL" --base HEAD~1 2>/dev/null)
[ "$got" = all ] && ok "a file moved out of scripts/ into a plugin runs everything" ||
  bad "a file moved from scripts/ to grill-me gave [$got]"

echo "=== the map matches the repo ==="
plugins_script=$(sed -n 's/^PLUGINS=(\(.*\))$/\1/p' "$SEL" | tr ' ' '\n' | sort)
plugins_disk=$(cd "$ROOT" && for d in */.claude-plugin/plugin.json; do echo "${d%%/*}"; done | sort)
[ "$plugins_script" = "$plugins_disk" ] && ok "PLUGINS is every directory with a .claude-plugin/plugin.json" ||
  bad "PLUGINS [$(echo $plugins_script)] vs disk [$(echo $plugins_disk)]"
for f in "$FF" $DD "$SR" "$TC" "$AT" "$LS" "$CS" $ER; do
  if [ -f "$ROOT/$f" ] && grep -qF "$f" "$ROOT/Makefile"; then
    ok "$f exists and is a Makefile test"
  else
    bad "$f is gone or unregistered: update select-tests.sh"
  fi
done
# DEPENDENTS is complete: every script, Python file and test of one group
# (a plugin, or scripts/) that names a path into another plugin is selected by
# a change to that plugin, through a group edge, a single-file edge, ANY_PLUGIN
# or a row of the allow-list. Comment lines do not count. It cannot see a path
# built from a variable (a loop over plugin names).
ALLOW="$ROOT/scripts/tests/fixtures/select-tests/edges-allow.tsv"
edges=$(
  python3 - "$ROOT" "$SEL" "$ALLOW" <<'PY'
import os, re, sys
root, sel, allow_file = sys.argv[1:4]
text = open(sel).read()
plugins = re.search(r"^PLUGINS=\((.*)\)$", text, re.M).group(1).split()
deps = {m.group(1): m.group(2).split() for m in re.finditer(r'^\s*\["([a-z-]+)"\]="([^"]*)"$', text, re.M)}
any_plugin = re.search(r"^ANY_PLUGIN=\((.*?)^\)$", text, re.M | re.S).group(1).split()
allow = set()
for line in open(allow_file):
    if line.startswith("#") or not line.strip():
        continue
    f = line.rstrip("\n").split("\t")
    if len(f) != 3 or not f[2].strip():
        print("allow-list row needs file, plugin and a reason: " + line.strip())
        continue
    allow.add((f[0], f[1]))
pats = {o: re.compile(r"(?<![A-Za-z0-9_.-])" + re.escape(o) + "/") for o in plugins}
seen = set()
for group in plugins + ["scripts"]:
    for d, dirs, files in os.walk(os.path.join(root, group)):
        dirs[:] = [x for x in dirs if not x.startswith(".") and x not in ("node_modules", "__pycache__")]
        for name in files:
            if not (name.endswith((".sh", ".py")) or ("." not in name and os.path.basename(d) in ("bin", "hooks"))):
                continue
            path = os.path.join(d, name)
            rel = os.path.relpath(path, root)
            try:
                lines = [l for l in open(path, encoding="utf-8", errors="replace") if not l.lstrip().startswith("#")]
            except OSError:
                continue
            for other in plugins:
                if other == group or not any(pats[other].search(l) for l in lines):
                    continue
                seen.add((rel, other))
                want = deps.get(other, [])
                if group in want or rel in want or rel in any_plugin or (rel, other) in allow:
                    continue
                print(f"{rel} names {other}/ but a {other} change does not select it")
for rel, other in sorted(allow - seen):
    print(f"allow-list row is dead, remove it: {rel} {other}")
for other in plugins:
    if other not in deps:
        print(f"DEPENDENTS has no entry for {other}")
PY
) || edges="the edge scan failed"
[ -z "$edges" ] && ok "DEPENDENTS covers every path one group names in another plugin" ||
  bad "edges missing from DEPENDENTS in select-tests.sh (add the edge, or a row with a reason to ${ALLOW#"$ROOT"/}):
$edges"

read -r -a targets <<<"$(make -s --no-print-directory -C "$ROOT" print-test-targets)"
TEST_LOG_DIR="$TMP/real" bash "$RUNNER" --list "${targets[@]}" 2>/dev/null >"$TMP/all.txt"
groups="$(echo $plugins_disk) scripts"
stray=$(
  python3 - "$TMP/all.txt" "$ROOT" "$groups" <<'PY'
import re, sys
root, groups = sys.argv[2], set(sys.argv[3].split())
pat = re.compile(r"(?:^|\s)(?:bash|python3 -m pytest)\s+(\S+)")
for c in open(sys.argv[1]):
    m = pat.search(c)
    p = m.group(1) if m else ""
    p = p[len(root) + 1:] if p.startswith(root + "/") else p
    if p.split("/")[0] not in groups:
        print(c.strip())
PY
)
[ -z "$stray" ] && ok "every Makefile test lives in a plugin directory or scripts/" ||
  bad "tests no group selects (a subset run would never run them): $stray"

echo "=== a selection runs on the real Makefile, split over 4 shards ==="
total=$(wc -l <"$TMP/all.txt")
for change in grill-me/lib/grill-seal.sh ticket-planner/lib/planner-state.sh fleet-controller/lib/fleet-dispatch.sh; do
  only=$(sel "$change")
  TEST_LOG_DIR="$TMP/real" bash "$RUNNER" --list --only "$only" "${targets[@]}" 2>/dev/null | sort >"$TMP/subset.txt"
  n=$(wc -l <"$TMP/subset.txt")
  : >"$TMP/union.txt"
  for K in 1 2 3 4; do
    TEST_LOG_DIR="$TMP/real" bash "$RUNNER" --list --only "$only" --shard "$K/4" "${targets[@]}" 2>/dev/null >>"$TMP/union.txt"
  done
  if [ "$n" -gt 0 ] && [ "$n" -lt "$total" ] && [ "$(sort "$TMP/union.txt")" = "$(cat "$TMP/subset.txt")" ]; then
    ok "${change%%/*} change: $n of $total commands, 4 shards cover them once"
  else
    bad "${change%%/*} change: subset $n of $total, shard union $(wc -l <"$TMP/union.txt")"
  fi
done
grep -q "test-select-tests.sh" "$TMP/all.txt" && ok "this test is a Makefile test" || bad "test-select-tests.sh unregistered"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
