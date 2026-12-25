#!/usr/bin/env bash
# coverage-map.sh: run the test suite once with tracing on and record which
# test file runs which line of code. The deep review's mutation sample
# (mutate.py --map) then runs a changed line against the tests that really
# execute it, not against tests picked by file name.
#
# The full suite is too heavy for a laptop, so this runs in CI
# (.github/workflows/coverage-map.yml, started by hand) and a person fetches
# the result. It is never a gate: a test that fails under tracing is listed
# and the rest of the map stands.
#
# Usage:
#   coverage-map.sh --out DIR [--shard K/N] [--only LIST] [--jobs N] [--cmds FILE]
#       run this shard's test commands (from scripts/run-tests.sh --list, or
#       one command per line of FILE) and write DIR/rows-K.tsv and
#       DIR/results-K.tsv ("rc<TAB>seconds<TAB>command")
#   coverage-map.sh --merge OUT.tsv.gz DIR...    join the rows of all shards
#   coverage-map.sh --fetch [--state DIR]        download the newest map that
#       CI built into <state>/coverage-map.tsv.gz (default state: the main
#       checkout's deep-reviews/); needs gh
#
# How it traces. Bash: BASH_ENV names trace-env.sh, which sends each bash
# process's own trace (file and line) to a named pipe; covmap.py reads the
# pipe and keeps only the set of lines, so nothing large is written. Python:
# covsite/sitecustomize.py starts coverage.py in every Python process. A
# process started with a cleaned environment is not seen by either.
#
# Env: COVMAP_TIMEOUT (seconds per command, default 3600).
# Exit: 0 the run finished (also when tests failed), 2 usage.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
COVMAP="$HERE/covmap.py"
SELF="$HERE/$(basename "${BASH_SOURCE[0]}")"
_die() {
  echo "coverage-map: $1" >&2
  exit 2
}

# ── Worker: one test command, traced.
if [ "${1:-}" = "--worker" ]; then
  i="$2" cmd="$3"
  cd "$COVMAP_ROOT" || exit 0
  test="$(printf '%s\n' "$cmd" | sed -nE 's/^.*(^|[[:space:]])(bash|python3 -m pytest)[[:space:]]+([^[:space:]]+).*$/\3/p')"
  test="${test#"$COVMAP_ROOT"/}"
  [ -n "$test" ] || test="command-$i"
  work="$COVMAP_OUT/work/$i"
  mkdir -p "$work/py"
  fifo="$work/trace"
  mkfifo "$fifo"
  python3 "$COVMAP" reduce --root "$COVMAP_ROOT" --test "$test" --fifo "$fifo" --out "$work/rows.tsv" &
  reducer=$!
  printf '[run]\nparallel = true\ndata_file = %s/py/.coverage\n' "$work" >"$work/coveragerc"
  s=$(date +%s)
  rc=0
  envs=(BASH_ENV="$HERE/trace-env.sh" COVMAP_TRACE="$fifo" COVERAGE_PROCESS_START="$work/coveragerc"
    PYTHONPATH="$HERE/covsite${PYTHONPATH:+:$PYTHONPATH}")
  # trust-ok: the command is a recipe line of this repository's Makefile
  timeout --kill-after=30 "${COVMAP_TIMEOUT:-3600}" env -u CLAUDE_CODE_SESSION_ID "${envs[@]}" bash -c "$cmd" </dev/null >"$work/log" 2>&1 || rc=$?
  kill -TERM "$reducer" 2>/dev/null
  wait "$reducer" 2>/dev/null
  python3 "$COVMAP" python --root "$COVMAP_ROOT" --test "$test" --data "$work/py" --out "$work/rows.tsv" 2>>"$work/log"
  printf '%s\t%s\t%s\n' "$rc" "$(($(date +%s) - s))" "$cmd" >"$work/result.tsv"
  if [ "$rc" -eq 0 ]; then echo "ok   $test"; else echo "FAIL rc=$rc $test (under tracing; its rows are kept)"; fi
  rm -rf "$work/py" "$fifo"
  exit 0
fi

MODE=run OUT="" SHARD="1/1" ONLY=all JOBS=4 CMDS="" STATE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --out) OUT="${2:-}" && shift 2 ;;
  --shard) SHARD="${2:-}" && shift 2 ;;
  --only) ONLY="${2:-}" && shift 2 ;;
  --jobs) JOBS="${2:-}" && shift 2 ;;
  --cmds) CMDS="${2:-}" && shift 2 ;;
  --root) ROOT="$(cd "${2:-}" && pwd)" && shift 2 ;;
  --state) STATE="${2:-}" && shift 2 ;;
  --merge) MODE=merge && OUT="${2:-}" && shift 2 && break ;;
  --fetch) MODE=fetch && shift ;;
  -h | --help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//' && exit 0 ;;
  *) _die "unknown option '$1'" ;;
  esac
done

if [ "$MODE" = merge ]; then
  if [ -z "$OUT" ] || [ "$#" -eq 0 ]; then _die "--merge wants OUT.tsv.gz and at least one folder"; fi
  parts=()
  for d in "$@"; do
    for f in "$d"/rows-*.tsv; do [ -f "$f" ] && parts+=("$f"); done
  done
  [ "${#parts[@]}" -gt 0 ] || _die "no rows-*.tsv in: $*"
  python3 "$COVMAP" merge --out "$OUT" --sha "$(git -C "$ROOT" rev-parse HEAD)" --date "$(date +%F)" \
    --need .sh --need .py "${parts[@]}"
  exit $?
fi

if [ "$MODE" = fetch ]; then
  command -v gh >/dev/null || _die "--fetch needs gh"
  if [ -z "$STATE" ]; then
    STATE="$(dirname "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")/deep-reviews"
  fi
  mkdir -p "$STATE"
  # Only a map that the default branch's own code built: a run started by hand
  # on that branch, at a commit that is part of it. A pull request's run
  # (its artifact has another name) is never taken.
  def="$(gh repo view --json defaultBranchRef --jq .defaultBranchRef.name)" || _die "could not read the default branch"
  run="$(gh run list --workflow coverage-map.yml --event workflow_dispatch --branch "$def" --status success --limit 1 \
    --json databaseId,headSha --jq '.[0] | select(. != null) | "\(.databaseId) \(.headSha)"')"
  id="${run%% *}" sha="${run##* }"
  [ -n "$id" ] || _die "no finished run of the coverage-map workflow on $def; start one: gh workflow run coverage-map.yml"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || _die "run $id has no usable commit id"
  git -C "$ROOT" fetch -q origin "$def" 2>/dev/null || true
  git -C "$ROOT" merge-base --is-ancestor "$sha" "origin/$def" 2>/dev/null ||
    _die "run $id was built from $sha, which is not a commit of origin/$def; not taken"
  tmp="$(mktemp -d)"
  gh run download "$id" --name coverage-map --dir "$tmp" || _die "could not download the map of run $id"
  python3 "$COVMAP" check "$tmp/coverage-map.tsv.gz" "$sha" || _die "the downloaded map is not well formed or names another commit; not taken"
  mv "$tmp/coverage-map.tsv.gz" "$STATE/coverage-map.tsv.gz"
  rm -rf "$tmp"
  echo "coverage-map: $STATE/coverage-map.tsv.gz (commit ${sha:0:12})"
  exit 0
fi

[ -n "$OUT" ] || _die "--out DIR is required"
[[ "$SHARD" =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] || _die "--shard wants K/N"
K="${BASH_REMATCH[1]}"
mkdir -p "$OUT/work"
OUT="$(cd "$OUT" && pwd)"
if [ -n "$CMDS" ]; then
  cp "$CMDS" "$OUT/cmds-$K.txt"
else
  # The Makefile is the one list of tests; run-tests.sh splits it into shards.
  # shellcheck disable=SC2046  # the target list is meant to split into words
  bash "$ROOT/scripts/run-tests.sh" --shard "$SHARD" --only "$ONLY" --list \
    $(make -s --no-print-directory -C "$ROOT" print-test-targets) >"$OUT/cmds-$K.txt" 2>/dev/null ||
    _die "could not list the test commands"
fi
total="$(grep -c . "$OUT/cmds-$K.txt" || true)"
python3 -c 'import coverage' 2>/dev/null || echo "coverage-map: the coverage package is not installed; the map will have no Python rows" >&2
echo "coverage-map: shard $SHARD, $total command(s), $JOBS at once"
export COVMAP_ROOT="$ROOT" COVMAP_OUT="$OUT"
n=0
while IFS= read -r c; do
  [ -n "$c" ] || continue
  n=$((n + 1))
  printf '%s\0%s\0' "$n" "$c"
done <"$OUT/cmds-$K.txt" |
  # trust-ok: SELF is this script's own path
  xargs -0 -n 2 -P "$JOBS" bash "$SELF" --worker || true
cat "$OUT"/work/*/rows.tsv >"$OUT/rows-$K.tsv" 2>/dev/null || : >"$OUT/rows-$K.tsv"
cat "$OUT"/work/*/result.tsv >"$OUT/results-$K.tsv" 2>/dev/null || : >"$OUT/results-$K.tsv"
failed="$(awk -F'\t' '$1 != 0' "$OUT/results-$K.tsv" | wc -l)"
echo "coverage-map: shard $SHARD done, $(wc -l <"$OUT/rows-$K.tsv") row(s), $failed of $total command(s) failed under tracing"
exit 0
