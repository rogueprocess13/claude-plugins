#!/usr/bin/env bash
# eval-stub-claude.sh — stands in for `claude plugin eval` in the eval runner
# and grader tests. It writes the --json result and one trace per run, the way
# the real command does (reviewer-eval-harness spike), with no model.
#
# Environment:
#   STUB_LOG         file: the arguments (one per line) and TMPDIR are appended
#   STUB_SCENARIO    pass (default) | partial | apierror | wrongroot | realroot | oneRun |
#                    touch | reworded | outerwrite | dropcase | crash | skipped
#   STUB_RESULT_DIR  a file <case-dir-name>.txt here replaces that case's
#                    expected/<RESULT> as the text the agent "writes";
#                    <case-dir-name>.<run>.txt does so for one run
#   STUB_TOUCH       with `touch`: a file to append a line to during the run
#   STUB_CLIMB       a folder beside TMPDIR: the first run's trace is put
#                    there and its tracePath reaches it through `..`
#   STUB_COST        costUsd to report (default 0.39)
set -euo pipefail
[ "${1:-}" = plugin ] && [ "${2:-}" = eval ] || {
  echo "stub: only 'plugin eval' is stubbed" >&2
  exit 64
}
shift 2
{
  printf 'ARG %s\n' "$@"
  echo "TMPDIR ${TMPDIR:-}"
} >>"${STUB_LOG:-/dev/null}"

TARGET="" JSON="" EVAL_DIR="evals" TAG="" CASE_GLOB="*" RUNS=3
while [ "$#" -gt 0 ]; do
  case "$1" in
  --json)
    JSON="$2"
    shift 2
    ;;
  --eval-dir)
    EVAL_DIR="$2"
    shift 2
    ;;
  --tag)
    TAG="$2"
    shift 2
    ;;
  --case)
    CASE_GLOB="$2"
    shift 2
    ;;
  --runs)
    RUNS="$2"
    shift 2
    ;;
  --output-dir | --model | --judge-model | --max-cost-usd | --ablation | --threshold | -j | --concurrency | --allow-tools)
    shift 2
    ;;
  --*) shift ;;
  *)
    TARGET="$1"
    shift
    ;;
  esac
done
SC="${STUB_SCENARIO:-pass}"
[ "$SC" = crash ] && {
  echo "stub: crashed before any result" >&2
  exit 1
}
PLUGIN="$(cd "$TARGET" && pwd)"
GDIR="$PLUGIN/$EVAL_DIR"
AGENT=$(sed -n 's/^agent:[[:space:]]*//p' "$GDIR/group.yaml" | head -1)
[ "$SC" = oneRun ] && RUNS=1
[ "$SC" = touch ] && echo "# touched during the run" >>"$STUB_TOUCH"

cases="[]"
n=0
mapfile -t CYS < <(find "$GDIR" -mindepth 2 -maxdepth 2 -name case.yaml | sort)
for cy in "${CYS[@]}"; do
  cdir="$(dirname "$cy")"
  name=$(sed -n 's/^name:[[:space:]]*//p' "$cy" | head -1)
  tags=$(sed -n 's/^tags:[[:space:]]*//p' "$cy" | head -1)
  [ -z "$TAG" ] || grep -qE "(^|[][ ,])${TAG}([][ ,]|\$)" <<<"$tags" || continue
  # shellcheck disable=SC2254
  case "$name" in $CASE_GLOB) ;; *) continue ;; esac
  # dropcase: the first selected case never runs.
  if [ "$SC" = dropcase ] && [ -z "${dropped:-}" ]; then
    dropped=1
    continue
  fi
  res=$(sed -n 's/^RESULT=//p' "$cdir/case.env")
  src="$cdir/expected/$res"
  # A case with no reference result (a recall case) "writes" a clean one.
  [ -f "$src" ] || src=$(grep -L '^FINDING_1_CODE' "$GDIR"/*/expected/"$res" | head -1)
  [ -f "${STUB_RESULT_DIR:-/nonexistent}/$(basename "$cdir").txt" ] && src="$STUB_RESULT_DIR/$(basename "$cdir").txt"
  runs="[]"
  base_src="$src"
  for ((r = 1; r <= RUNS; r++)); do
    n=$((n + 1))
    src="$base_src"
    [ -f "${STUB_RESULT_DIR:-/nonexistent}/$(basename "$cdir").$r.txt" ] && src="$STUB_RESULT_DIR/$(basename "$cdir").$r.txt"
    kept="${TMPDIR:-/tmp}/claude-eval-stub$$-$n"
    ws="$kept/home/cwd"
    mkdir -p "$kept/out" "$ws"
    prompt=$(cat "$cdir/spawn-prompt.tmpl")
    prompt="${prompt//@DIR@/$ws}"
    [ "$SC" = reworded ] && prompt="Please do this: $prompt"
    parent='"t1"'
    sub="$AGENT"
    [ "$SC" = outerwrite ] && parent=null && sub=""
    jq -cn --arg cwd "$ws" '{type: "system", subtype: "init", cwd: $cwd}' >"$kept/out/trace.jsonl"
    jq -cn --arg a "$AGENT" --arg p "$prompt" \
      '{type: "assistant", parent_tool_use_id: null, message: {content: [{type: "tool_use", id: "t1", name: "Agent", input: {subagent_type: $a, prompt: $p}}]}}' >>"$kept/out/trace.jsonl"
    jq -cn --arg a "$sub" --arg f "$ws/$res" --rawfile c "$src" --argjson parent "$parent" \
      '{type: "assistant", parent_tool_use_id: $parent, subagent_type: $a, message: {content: [{type: "tool_use", name: "Write", input: {file_path: $f, content: $c}}]}}' >>"$kept/out/trace.jsonl"
    tpath="$kept/out/trace.jsonl"
    if [ -n "${STUB_CLIMB:-}" ] && [ "$n" = 1 ]; then
      mkdir -p "$STUB_CLIMB/out"
      mv "$kept/out/trace.jsonl" "$STUB_CLIMB/out/trace.jsonl"
      tpath="$kept/../../$(basename "$STUB_CLIMB")/out/trace.jsonl"
    fi
    err=null
    [ "$SC" = apierror ] && err='"ended on an API error and scored 0 without grading"'
    skipped=false
    [ "$SC" = skipped ] && skipped=true
    runs=$(jq -c --arg t "$tpath" --argjson e "$err" --argjson s "$skipped" \
      '. + [{score: 1, passed: true, error: $e, tracePath: $t, skippedPaidGraders: $s}]' <<<"$runs")
  done
  cases=$(jq -c --arg n "$name" --arg d "${cdir#"$PLUGIN"/}" --argjson r "$runs" '. + [{name: $n, dir: $d, arms: {with: $r}}]' <<<"$cases")
done

root="$PLUGIN"
[ "$SC" = realroot ] && root=$(realpath "$PLUGIN")
[ "$SC" = wrongroot ] && root="/somewhere/else/$(basename "$PLUGIN")"
partial=false
[ "$SC" = partial ] && partial=true
[ -n "$JSON" ] && jq -n --arg root "$root" --argjson cases "$cases" --argjson partial "$partial" --argjson cost "${STUB_COST:-0.39}" \
  '{schemaVersion: 1, claudeVersion: "0.0.0-stub", costUsd: $cost, durationSeconds: 1, partial: $partial,
    suite: {root: $root, plugins: [{name: "stub", path: $root}]}, cases: $cases}' >"$JSON"
case "$SC" in
partial) exit 2 ;;
apierror) exit 1 ;;
esac
exit 0
