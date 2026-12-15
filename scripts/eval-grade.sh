#!/usr/bin/env bash
# eval-grade.sh — grade reviewer eval results with the reviewer's production
# parser and the group's labels (reviewer-eval-harness). No model call.
#
# `claude plugin eval` can only run regex, tool and file graders. What decides
# whether a reviewer prompt still works is whether its production bash parser
# accepts the result and whether the findings match what the case is labelled
# with, so that judgement is made here, after the run.
#
# Usage:
#   eval-grade.sh --group <plugin>/<group> --result <result.json>
#                 [--suite regression|sensitivity|recall] [--min-runs N]
#                 [--allow-missing] [--json-out FILE] [--root DIR]
#   eval-grade.sh --group <plugin>/<group> --expected [--json-out FILE] [--root DIR]
#
#   --result       the --json file of a `claude plugin eval` run. Each run's
#                  result file is read from that run's trace (tracePath): the
#                  content of the agent's last Write to the case's RESULT file.
#   --expected     grade each case's committed expected/<RESULT> file as one
#                  run instead: the free self-test of the cases and labels.
#   --suite        grade only the cases tagged with this suite (default: all
#                  the cases the result holds)
#   --min-runs     a regression case needs at least N runs (default 3; 1 with
#                  --expected)
#   --allow-missing  a regression case of the group that the result does not
#                  hold is not a failure (a --case iteration run)
#
# Reads, per group (<plugin>/evals/<group>/): group.yaml (`agent:`), labels.tsv,
# parse.sh (the adapter that runs the production parser — see the DoR group's
# for the contract), and per case case.yaml (name, tags), case.env (RESULT=),
# spawn-prompt.tmpl and fixtures/.
#
# A run of a case passes when all of these hold:
#   - the run ended with no error and has a trace
#   - the group's agent was spawned with the case's spawn prompt, verbatim
#   - that agent (not the outer session) wrote the result file
#   - parse.sh says ok (parser accepts, quotes are in the body)
#   - every labels.tsv row of the case holds (present / absent / none)
# A run that fails is either a miss (a valid result that does not meet the
# labels) or not valid (a run error, no trace, a result the parser rejects);
# --json-out counts the second kind per case as runs_invalid.
# A regression case passes when every run passes and it has --min-runs runs.
# A sensitivity case is a deliberately broken prompt: it is DETECTED when at
# least one run fails the expectations of its base case, which is what a
# regression suite that watches that prompt text would do. Recall cases are
# listed and never change the exit code.
#
# Exit 0 pass, 1 fail, 2 usage or an unreadable input.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GROUP=""
RESULT=""
EXPECTED=0
SUITE=""
MIN_RUNS=""
ALLOW_MISSING=0
JSON_OUT=""

die() {
  echo "eval-grade: $1" >&2
  exit 2
}
need() { [ "$#" -ge 2 ] || die "$1 needs a value"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
  --group)
    need "$@"
    GROUP="$2"
    shift 2
    ;;
  --result)
    need "$@"
    RESULT="$2"
    shift 2
    ;;
  --suite)
    need "$@"
    SUITE="$2"
    shift 2
    ;;
  --min-runs)
    need "$@"
    MIN_RUNS="$2"
    shift 2
    ;;
  --json-out)
    need "$@"
    JSON_OUT="$2"
    shift 2
    ;;
  --root)
    need "$@"
    ROOT="$2"
    shift 2
    ;;
  --expected)
    EXPECTED=1
    shift
    ;;
  --allow-missing)
    ALLOW_MISSING=1
    shift
    ;;
  *) die "unknown argument: $1" ;;
  esac
done
case "$GROUP" in
*/*/* | /* | */ | *..* | "") die "--group must be <plugin>/<group>" ;;
*/*) ;;
*) die "--group must be <plugin>/<group>" ;;
esac
case "$SUITE" in "" | regression | sensitivity | recall) ;; *) die "unknown suite: $SUITE" ;; esac
[ -d "$ROOT" ] || die "root not found: $ROOT"
ROOT="$(cd "$ROOT" && pwd)"
GDIR="$ROOT/${GROUP%%/*}/evals/${GROUP#*/}"
[ -d "$GDIR" ] || die "no such group: ${GDIR#"$ROOT"/}"
# Labels: labels.tsv, and recall-labels.tsv for a group's recall cases (kept
# apart so that the recall set stays outside the stamp).
LABEL_FILES=("$GDIR/labels.tsv")
[ ! -f "$GDIR/recall-labels.tsv" ] || LABEL_FILES+=("$GDIR/recall-labels.tsv")
for f in group.yaml labels.tsv parse.sh; do
  [ -f "$GDIR/$f" ] || die "the group has no $f"
done
if [ "$EXPECTED" -eq 1 ]; then
  [ -z "$RESULT" ] || die "--expected and --result exclude each other"
  MIN_RUNS="${MIN_RUNS:-1}"
else
  [ -n "$RESULT" ] || die "give --result <result.json> or --expected"
  [ -f "$RESULT" ] || die "result file not found: $RESULT"
  jq -es '.[] | .cases | type == "array"' "$RESULT" >/dev/null 2>&1 || die "not a plugin eval result: $RESULT"
  MIN_RUNS="${MIN_RUNS:-3}"
fi
[[ "$MIN_RUNS" =~ ^[1-9][0-9]*$ ]] || die "--min-runs must be a positive number"
AGENT=$(sed -n 's/^agent:[[:space:]]*//p' "$GDIR/group.yaml" | head -1)
[ -n "$AGENT" ] || die "group.yaml has no agent:"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ── the group's cases on disk: directory, name, suite, result file ──────────
declare -A CASE_DIR=() CASE_SUITE=() CASE_RESULT=() DIR_NAME=()
CASE_NAMES=()
while IFS= read -r cy; do
  cdir="$(dirname "$cy")"
  name=$(sed -n 's/^name:[[:space:]]*//p' "$cy" | head -1)
  [ -n "$name" ] || die "${cy#"$ROOT"/} has no name:"
  tags=$(sed -n 's/^tags:[[:space:]]*//p' "$cy" | head -1)
  suite=""
  for s in regression sensitivity recall; do
    if grep -qE "(^|[][ ,])${s}([][ ,]|\$)" <<<"$tags"; then
      [ -z "$suite" ] || die "${cy#"$ROOT"/} is tagged with two suites"
      suite="$s"
    fi
  done
  [ -n "$suite" ] || die "${cy#"$ROOT"/} has no suite tag (regression, sensitivity or recall)"
  res=$(sed -n 's/^RESULT=//p' "$cdir/case.env" 2>/dev/null | head -1)
  [ -n "$res" ] || die "${cdir#"$ROOT"/}/case.env has no RESULT="
  CASE_NAMES+=("$name")
  CASE_DIR[$name]="$cdir"
  CASE_SUITE[$name]="$suite"
  CASE_RESULT[$name]="$res"
  DIR_NAME[$(basename "$cdir")]="$name"
done < <(find "$GDIR" -mindepth 2 -maxdepth 2 -name case.yaml | sort)
[ "${#CASE_NAMES[@]}" -gt 0 ] || die "the group has no case"

# labels_of <case-dir-name> — the label rows of a case: expect, code, locus,
# separated by the unit separator (a tab would fold an empty middle field away
# in `read`).
US=$'\037'
labels_of() {
  awk -F'\t' -v c="$1" '$0 !~ /^#/ && $1 == c { print $2 "\037" $3 "\037" $4 }' "${LABEL_FILES[@]}"
}

# expectations <case-dir-name> <parsed-json> — rc 0 when every row holds; the
# first row that does not is named on stdout. A quote matches a locus when
# either holds the other, list and checkbox markers and extra spaces aside.
expectations() {
  local key="$1" parsed="$2" rows expect code locus
  rows=$(labels_of "$key")
  if [ -z "$rows" ]; then
    echo "no labels.tsv row for $key"
    return 1
  fi
  while IFS="$US" read -r expect code locus; do
    case "$expect" in
    present)
      jq -e --arg c "$code" --arg l "$locus" '
        def norm: gsub("^\\s*[-*+]\\s+(\\[[ xX]\\]\\s+)?"; "") | gsub("\\s+"; " ") | ascii_downcase;
        ($l | norm) as $ln
        | .findings | any(.code == $c and ($ln == "" or ((.quote | norm) as $q | ($q | contains($ln)) or ($ln | contains($q)))))
      ' <<<"$parsed" >/dev/null || {
        echo "expected ${code} on \"${locus:0:60}\", got [$(jq -r '[.findings[] | .code + " on \"" + (.quote[0:60]) + "\""] | join(", ")' <<<"$parsed")]"
        return 1
      }
      ;;
    absent)
      jq -e --arg c "$code" '.findings | all(.code != $c)' <<<"$parsed" >/dev/null || {
        echo "expected no ${code}, but it was raised"
        return 1
      }
      ;;
    none)
      jq -e '.findings | length == 0' <<<"$parsed" >/dev/null || {
        echo "expected no finding, got [$(jq -r '[.findings[].code] | join(",")' <<<"$parsed")]"
        return 1
      }
      ;;
    sensitivity) ;;
    *)
      echo "unknown expectation '${expect}' in labels.tsv for $key"
      return 1
      ;;
    esac
  done <<<"$rows"
  return 0
}

# sensitivity_base <case-dir-name> — the base case a sensitivity case names.
sensitivity_base() {
  labels_of "$1" | awk -F'\037' '$1 == "sensitivity" { print $2; exit }'
}

# grade_file <case-name> <result-file> — sets G_PASS (1/0) and G_REASON.
grade_file() {
  local name="$1" file="$2" cdir key parsed base why
  cdir="${CASE_DIR[$name]}"
  key="$(basename "$cdir")"
  if ! parsed=$(bash "$GDIR/parse.sh" "$cdir" "$file" 2>"$TMP/parse.err") || ! jq -es '.[] | .findings | type == "array"' <<<"$parsed" >/dev/null 2>&1; then
    G_PASS=X
    G_REASON="parse.sh could not run: $(head -2 "$TMP/parse.err" | tr '\n' ' ')"
    return 0
  fi
  if [ "${CASE_SUITE[$name]}" = sensitivity ]; then
    base=$(sensitivity_base "$key")
    if [ -z "$base" ] || [ -z "${DIR_NAME[$base]:-}" ]; then
      G_PASS=0
      G_REASON="labels.tsv names no base case for $key"
      return 0
    fi
    if [ "$(jq -r '.ok' <<<"$parsed")" != true ]; then
      G_PASS=1
      G_REASON="detected: $(jq -r '.error' <<<"$parsed")"
    elif why=$(expectations "$base" "$parsed"); then
      G_PASS=0
      G_REASON="not detected: the expectations of $base still hold"
    else
      G_PASS=1
      G_REASON="detected: $why"
    fi
    return 0
  fi
  if [ "$(jq -r '.ok' <<<"$parsed")" != true ]; then
    G_PASS=X
    G_REASON="$(jq -r '.error' <<<"$parsed")"
    return 0
  fi
  if why=$(expectations "$key" "$parsed"); then
    G_PASS=1
    G_REASON="[$(jq -r '[.findings[].code] | join(",")' <<<"$parsed")]"
  else
    G_PASS=0
    G_REASON="$why"
  fi
}

# from_trace <case-name> <trace> <out-file> — write the agent's result to
# <out-file>; rc 1 with the reason on stdout when the run is not a valid test.
from_trace() {
  local name="$1" trace="$2" out="$3" cdir res cwd sent want
  cdir="${CASE_DIR[$name]}"
  res="${CASE_RESULT[$name]}"
  if [ ! -r "$trace" ]; then
    echo "no trace for the run (${trace:-none})"
    return 1
  fi
  cwd=$(jq -rs '[.[] | select(.type == "system" and .subtype == "init") | .cwd] | first // ""' "$trace" 2>/dev/null) || cwd=""
  sent=$(jq -rs --arg a "$AGENT" '
    [.[] | select(.type == "assistant" and .parent_tool_use_id == null) | .message.content[]?
     | select(.type == "tool_use" and (.name == "Agent" or .name == "Task") and .input.subagent_type == $a)
     | .input.prompt] | first // ""' "$trace" 2>/dev/null) || sent=""
  if [ -z "$sent" ]; then
    echo "the agent ${AGENT} was not spawned"
    return 1
  fi
  want=$(cat "$cdir/spawn-prompt.tmpl")
  want="${want//@DIR@/$cwd}"
  if [ "$sent" != "$want" ]; then
    echo "the agent was not sent the case's spawn prompt verbatim"
    return 1
  fi
  if ! jq -es --arg a "$AGENT" --arg f "/$res" '
    [.[] | select(.type == "assistant" and .parent_tool_use_id != null and .subagent_type == $a) | .message.content[]?
     | select(.type == "tool_use" and .name == "Write" and (.input.file_path | endswith($f)))] | length > 0' "$trace" >/dev/null 2>&1; then
    echo "the agent wrote no ${res}"
    return 1
  fi
  if jq -es --arg f "/$res" '
    [.[] | select(.type == "assistant") | .message.content[]?
     | select(.type == "tool_use" and .name == "Edit" and (.input.file_path | endswith($f)))] | length > 0' "$trace" >/dev/null 2>&1; then
    echo "${res} was edited after it was written; the trace does not hold its final text"
    return 1
  fi
  jq -js --arg a "$AGENT" --arg f "/$res" '
    [.[] | select(.type == "assistant" and .parent_tool_use_id != null and .subagent_type == $a) | .message.content[]?
     | select(.type == "tool_use" and .name == "Write" and (.input.file_path | endswith($f)))] | last | .input.content' "$trace" >"$out"
}

# ── grade ───────────────────────────────────────────────────────────────────
ROWS="$TMP/rows" # case, suite, run, pass, reason — unit-separated
: >"$ROWS"
declare -A SEEN=()
if [ "$EXPECTED" -eq 1 ]; then
  for name in "${CASE_NAMES[@]}"; do
    SEEN[$name]=1
    f="${CASE_DIR[$name]}/expected/${CASE_RESULT[$name]}"
    if [ -f "$f" ]; then
      grade_file "$name" "$f"
    elif [ "${CASE_SUITE[$name]}" = recall ]; then
      # A recall case has no reference result: it is measured, not pinned.
      unset 'SEEN[$name]'
      continue
    else
      G_PASS=X
      G_REASON="no expected/${CASE_RESULT[$name]}"
    fi
    printf '%s\037%s\037%s\037%s\037%s\n' "$name" "${CASE_SUITE[$name]}" 1 "$G_PASS" "$G_REASON" >>"$ROWS"
  done
else
  UNKNOWN=0
  while IFS= read -r name; do
    if [ -z "${CASE_DIR[$name]:-}" ]; then
      echo "eval-grade: the result holds a case this group does not have: $name" >&2
      UNKNOWN=1
      continue
    fi
    [ -z "$SUITE" ] || [ "${CASE_SUITE[$name]}" = "$SUITE" ] || continue
    SEEN[$name]=1
    run=0
    while IFS="$US" read -r err trace skipped; do
      run=$((run + 1))
      if [ -n "$err" ]; then
        G_PASS=X
        G_REASON="run error: $err"
      elif [ "$skipped" = true ]; then
        G_PASS=X
        G_REASON="the cost cap skipped this run's paid graders"
      elif why=$(from_trace "$name" "$trace" "$TMP/result-$run.txt"); then
        grade_file "$name" "$TMP/result-$run.txt"
      else
        G_PASS=X
        G_REASON="$why"
      fi
      printf '%s\037%s\037%s\037%s\037%s\n' "$name" "${CASE_SUITE[$name]}" "$run" "$G_PASS" "$G_REASON" >>"$ROWS"
    done < <(jq -r --arg n "$name" '.cases[] | select(.name == $n) | (.arms.with // [])[]
      | [(.error // "" | tostring | gsub("[\t\n]"; " ")), (.tracePath // ""), (.skippedPaidGraders // false | tostring)] | join("\u001f")' "$RESULT")
  done < <(jq -r '.cases[].name' "$RESULT")
  [ "$UNKNOWN" -eq 0 ] || exit 2
fi

# ── verdict ─────────────────────────────────────────────────────────────────
FAIL=0
CASES_JSON="[]"
MISSING=()
printf '%-34s %-12s %-4s %-5s %s\n' CASE SUITE RUN PASS DETAIL
for name in "${CASE_NAMES[@]}"; do
  suite="${CASE_SUITE[$name]}"
  [ -z "$SUITE" ] || [ "$suite" = "$SUITE" ] || continue
  if [ -z "${SEEN[$name]:-}" ]; then
    if [ "$suite" = regression ] && [ "$ALLOW_MISSING" -eq 0 ]; then
      MISSING+=("$name")
      FAIL=1
    fi
    continue
  fi
  n=0
  passed=0
  invalid=0
  while IFS="$US" read -r c _ run pass reason; do
    [ "$c" = "$name" ] || continue
    n=$((n + 1))
    [ "$pass" = 1 ] && passed=$((passed + 1))
    [ "$pass" = X ] && invalid=$((invalid + 1))
    printf '%-34s %-12s %-4s %-5s %s\n' "$name" "$suite" "$run" "$([ "$pass" = 1 ] && echo yes || echo NO)" "$reason"
  done <"$ROWS"
  case_pass=true
  note=""
  case "$suite" in
  regression)
    if [ "$passed" -ne "$n" ] || [ "$n" -eq 0 ]; then
      case_pass=false
      note="${passed} of ${n} runs passed"
    elif [ "$n" -lt "$MIN_RUNS" ]; then
      case_pass=false
      note="${n} run(s), needs ${MIN_RUNS}"
    fi
    ;;
  sensitivity)
    if [ "$passed" -eq 0 ]; then
      case_pass=false
      note="the broken prompt was not detected in any of ${n} run(s)"
    fi
    ;;
  recall) note="measured, not gated: ${passed} of ${n}$([ "$invalid" -eq 0 ] || echo ", ${invalid} run(s) not valid")" ;;
  esac
  if [ "$case_pass" = false ]; then
    FAIL=1
    echo "  -> FAIL ${name}: ${note}"
  fi
  CASES_JSON=$(jq -c --arg c "$name" --arg s "$suite" --argjson p "$case_pass" --argjson n "$n" --argjson ok "$passed" --arg note "$note" \
    --argjson inv "$invalid" --arg dir "$(basename "${CASE_DIR[$name]}")" \
    '. + [{case: $c, dir: $dir, suite: $s, pass: $p, runs: $n, runs_passed: $ok, runs_invalid: $inv, note: $note}]' <<<"$CASES_JSON")
done
for m in "${MISSING[@]}"; do
  echo "  -> FAIL ${m}: the result does not hold this regression case"
done
if [ "$(jq 'length' <<<"$CASES_JSON")" -eq 0 ] && [ "${#MISSING[@]}" -eq 0 ]; then
  echo "eval-grade: nothing to grade for suite '${SUITE:-all}'" >&2
  FAIL=1
fi

if [ -n "$JSON_OUT" ]; then
  jq -n --arg g "$GROUP" --arg s "${SUITE:-all}" --argjson pass "$([ "$FAIL" -eq 0 ] && echo true || echo false)" \
    --argjson cases "$CASES_JSON" --argjson min "$MIN_RUNS" --args \
    '{group: $g, suite: $s, pass: $pass, min_runs: $min, cases: $cases, missing: $ARGS.positional}' "${MISSING[@]}" >"$JSON_OUT"
fi
if [ "$FAIL" -eq 0 ]; then
  echo "eval-grade: PASS — ${GROUP} (${SUITE:-all suites})"
  exit 0
fi
echo "eval-grade: FAIL — ${GROUP} (${SUITE:-all suites})"
exit 1
