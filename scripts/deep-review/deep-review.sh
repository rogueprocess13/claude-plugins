#!/usr/bin/env bash
# deep-review.sh — the monthly deep review of this repository. A person starts
# it by hand; it is never a CI gate and it refuses to run when CI is set.
#
# Four stages. Stage 0 computes facts with no model (drlib.py facts) and a
# small mutation sample (mutate.py). Stage 1 starts one headless, read-only
# `claude -p` per (unit, lens): the units are in units.tsv, the cross-cutting
# runs in cross.tsv, the lenses in prompts/. Stage 2 checks every cited
# file:line in a script, then a second read-only agent tries to disprove each
# finding. Stage 3 merges, ranks and compares with the ledger of earlier runs.
# A run whose agent fails, times out or returns no well-formed block is NOT
# RUN, never clean. Findings never change the exit code.
#
# Limit: "read-only" is about the agents' tools. Each agent starts in --root
# with that checkout's own Claude settings loaded (.claude/settings.json and
# settings.local.json, with their hooks), beside the person's own settings and
# plugins. Review only a checkout whose settings files you trust.
#
# Usage: scripts/deep-review/deep-review.sh [options]
#   --full            review every unit (default: units changed since their last
#                     review, plus the DEEP_REVIEW_ROTATE reviewed longest ago)
#   --only IDS        comma-separated unit or cross-run ids (u02,a1); implies no rotation
#   --lens LENSES     comma-separated lenses to run (default: all a unit lists)
#   --stage S         facts | mutate | review | verify | synth | all (default all)
#   --no-mutate       leave the mutation sample out of `all`
#   -j N              agents at once (default 4)
#   --resume          keep this month's run list and skip runs that already ran
#   --list            print the run list and exit 0; starts nothing
#   --root DIR        checkout to review (default: git toplevel of the cwd)
#   --state DIR       ledger.tsv and baseline.tsv (default: <main checkout>/deep-reviews)
#   --out DIR         this run's output (default: <state>/YYYY-MM)
#   --specs-root DIR  checkout that holds the gitignored openspec/ (default: main checkout)
#
# Env: DEEP_REVIEW_CLAUDE_BIN (claude; it names the binary and lifts no check),
#      DEEP_REVIEW_MODEL_DEEP (opus: analyzer,
#      security, architect, big-picture), DEEP_REVIEW_MODEL_FAST (sonnet: qa and
#      verify), DEEP_REVIEW_BUDGET_DEEP_USD (8) and DEEP_REVIEW_BUDGET_FAST_USD (3)
#      per run, DEEP_REVIEW_TOTAL_CAP_USD (200) for the whole output folder
#      (dollars are the agents' own estimate at API prices; on a subscription
#      login nothing is billed and the cap guards the usage allowance),
#      DEEP_REVIEW_ALLOW_API_BILLING (set to run with ANTHROPIC_API_KEY,
#      ANTHROPIC_AUTH_TOKEN, CLAUDE_CODE_USE_BEDROCK or CLAUDE_CODE_USE_VERTEX
#      in the environment; unset, the driver refuses with any of them),
#      DEEP_REVIEW_TIMEOUT seconds per run (2400), DEEP_REVIEW_ROTATE (6),
#      DEEP_REVIEW_TMPDIR (~/.cache/claude-plugins-deep-review, the mutation
#      checkout), DEEP_REVIEW_WRAP (the command each mutation test runs under,
#      default `nice -n 19`; give a CPU-capping wrapper),
#      DEEP_REVIEW_MUTATE_BUDGET seconds per unit (480).
#
# Exit: 0 every run ran; 1 at least one not run; 2 usage.
#
# Outputs in --out: runs.tsv, files/, facts/, mutation.tsv, cost.tsv, raw/<run>.<stage>.out|.err|.prompt,
# res/<run>.<stage>.tsv, res/<run>.findings.tsv, res/<run>.verdicts.tsv,
# results.tsv, findings.tsv, README.md. Reports hold unfixed findings: keep them
# out of git (deep-reviews/ is gitignored).
set -uo pipefail

SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
HERE="$(dirname "$SELF")"
# DEEP_REVIEW_KIT: a folder with another units.tsv and cross.tsv (the self-test uses one).
KIT="${DEEP_REVIEW_KIT:-$HERE}"
DRLIB="$HERE/drlib.py"

_model_for() {
  case "$1" in
  qa | verify) printf '%s' "${DEEP_REVIEW_MODEL_FAST:-sonnet}" ;;
  *) printf '%s' "${DEEP_REVIEW_MODEL_DEEP:-opus}" ;;
  esac
}
_budget_for() {
  case "$1" in
  qa | verify) printf '%s' "${DEEP_REVIEW_BUDGET_FAST_USD:-3}" ;;
  *) printf '%s' "${DEEP_REVIEW_BUDGET_DEEP_USD:-8}" ;;
  esac
}

# Money. cost.tsv is append-only: <run><TAB><stage><TAB>reserve|actual<TAB><dollars>.
# A run reserves its whole budget before it starts and writes what it really
# cost when it ends, so four agents at once cannot pass the total cap together,
# and a second attempt of a run does not wipe the first attempt's cost.
# shellcheck disable=SC2016 # an awk program, not a shell string
_cost_awk='
  $3 == "reserve" { open[$1 "." $2] = $4 }
  $3 == "actual" { spent += $4; delete open[$1 "." $2] }
  END { for (k in open) spent += open[k]; printf "%g", spent + 0 }'
_spent() { awk -F'\t' "$_cost_awk" "$DR_OUT/cost.tsv" 2>/dev/null || printf 0; }
_reserve() { # run stage budget → 0 reserved, 1 the total cap would be passed
  (
    flock 9
    awk -v s="$(_spent)" -v b="$3" -v c="${DEEP_REVIEW_TOTAL_CAP_USD:-200}" 'BEGIN { exit !(s + b <= c) }' || exit 1
    printf '%s\t%s\treserve\t%s\n' "$1" "$2" "$3" >>"$DR_OUT/cost.tsv"
  ) 9>>"$DR_OUT/cost.lock"
}
_settle() { # run stage dollars
  (
    flock 9
    printf '%s\t%s\tactual\t%s\n' "$1" "$2" "$3" >>"$DR_OUT/cost.tsv"
  ) 9>>"$DR_OUT/cost.lock"
}

# _agent <run> <stage> <lens-or-verify> <prompt file> — one headless agent.
# Returns 0 and leaves raw/<run>.<stage>.out, or returns 1 after writing the
# not_run status itself.
_agent() {
  local run="$1" stage="$2" kind="$3" prompt="$4" rc=0 cost budget
  local out="$DR_OUT/raw/$run.$stage.out" err="$DR_OUT/raw/$run.$stage.err"
  local res="$DR_OUT/res/$run.$stage.tsv"
  budget="$(_budget_for "$kind")"
  if ! _reserve "$run" "$stage" "$budget"; then
    printf '%s\t%s\tnot_run:total-cap\t-\n' "$run" "$stage" >"$res"
    return 1
  fi
  local -a dirs=(--add-dir "$DR_OUT")
  [ -d "$DR_SPECS/openspec" ] && dirs+=(--add-dir "$DR_SPECS/openspec")
  timeout -k 10 "${DEEP_REVIEW_TIMEOUT:-2400}" "${DEEP_REVIEW_CLAUDE_BIN:-claude}" -p \
    --output-format stream-json --verbose \
    --model "$(_model_for "$kind")" \
    --tools Read,Grep,Glob \
    --permission-mode dontAsk \
    --no-session-persistence \
    --disable-slash-commands \
    --strict-mcp-config \
    "${dirs[@]}" \
    --max-budget-usd "$budget" \
    <"$prompt" >"$out.stream" 2>"$err" || rc=$?
  # The stream is every message of the run. Kept from it: the files the agent
  # opened with Read (what it says it read is checked against this), and the
  # closing result record, which is what the parsers read.
  jq -r 'select(.type == "assistant") | .message.content[]? | select(.type == "tool_use" and .name == "Read") | .input.file_path // empty' \
    "$out.stream" 2>/dev/null | sort -u >"$DR_OUT/raw/$run.$stage.read"
  jq -c 'select(type == "object" and .type == "result")' "$out.stream" 2>/dev/null | tail -1 >"$out"
  [ -s "$out" ] || cp "$out.stream" "$out" # not a stream: leave what came for the parser to judge
  rm -f "$out.stream"
  # What it cost: the agent's own figure, or the whole budget when it left none
  # (killed, timed out, not JSON), so the cap errs on the careful side.
  cost="$(jq -r 'if type == "object" and (.total_cost_usd | type) == "number" then .total_cost_usd else empty end' "$out" 2>/dev/null)"
  _settle "$run" "$stage" "${cost:-$budget}"
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    printf '%s\t%s\tnot_run:timeout\t-\n' "$run" "$stage" >"$res"
    return 1
  fi
  if [ "$rc" -ne 0 ] && [ ! -s "$out" ]; then
    printf '%s\t%s\tnot_run:exit-%s\t-\n' "$run" "$stage" "$rc" >"$res"
    return 1
  fi
  return 0
}

# ── Worker: one review run. Always exits 0 and always writes res/<run>.review.tsv.
_review() {
  local run="$1" target="${1%%.*}" lens="${1#*.}" prompt scope="" files facts status
  local res="$DR_OUT/res/$run.review.tsv"
  cd "$DR_ROOT" || {
    printf '%s\treview\tnot_run:no-root\t-\n' "$run" >"$res"
    exit 0
  }
  if [ -f "$DR_OUT/files/$target.tsv" ]; then
    scope="unit $target: $(awk -F'\t' -v u="$target" '$1 == u {print $2}' "$KIT/units.tsv")"
    files="$DR_OUT/files/$target.tsv"
    facts="$DR_OUT/facts/$target.md"
  else
    scope="$(awk -F'\t' -v u="$target" '$1 == u {print $4 ". Where to start: " $5}' "$KIT/cross.tsv")"
    files="(none for a cross-cutting run: start from the scope line)"
    facts="(none for a cross-cutting run)"
  fi
  if [ -z "$scope" ] || [ ! -f "$HERE/prompts/$lens.md" ]; then
    printf '%s\treview\tnot_run:no-such-run\t-\n' "$run" >"$res"
    exit 0
  fi
  # A review that runs again makes the verdicts on its old findings worthless.
  rm -f "$DR_OUT/res/$run.verify.tsv" "$DR_OUT/res/$run.verdicts.tsv"
  prompt="$DR_OUT/raw/$run.review.prompt"
  python3 "$DRLIB" prompt --part "$HERE/prompts/$lens.md" --part "$HERE/prompts/_common.md" \
    --set "RUN=$run" --set "SCOPE=$scope" --set "FILES=$files" --set "FACTS=$facts" \
    --set "SPECS=$DR_SPECS" >"$prompt"
  _agent "$run" review "$lens" "$prompt" || exit 0
  status="$(python3 "$DRLIB" --root "$DR_ROOT" parse --run "$run" \
    --raw "$DR_OUT/raw/$run.review.out" --out "$DR_OUT/res/$run.findings.tsv")" || status=$'not_run:parse-crash\t-'
  printf '%s\treview\t%s\n' "$run" "$status" >"$res"
  exit 0
}

# ── Worker: verify one run's findings. Always writes res/<run>.verify.tsv.
_verify() {
  local run="$1" target="${1%%.*}" prompt claims facts status
  local res="$DR_OUT/res/$run.verify.tsv" fnd="$DR_OUT/res/$run.findings.tsv"
  cd "$DR_ROOT" || exit 0
  if ! grep -q '^review	ok	' <(cut -f2- "$DR_OUT/res/$run.review.tsv" 2>/dev/null); then
    printf '%s\tverify\tnot_run:no-review\t-\n' "$run" >"$res"
    exit 0
  fi
  claims="$(awk -F'\t' '!/^#/ && NF == 13 {
    printf "Claim %s (%s) at %s\n  Quoted line: %s\n  Claim: %s\n\n", $4, $6, $7, $10, $11
  }' "$fnd")"
  if [ -z "$claims" ]; then
    : >"$DR_OUT/res/$run.verdicts.tsv"
    printf '%s\tverify\tok\t0\n' "$run" >"$res"
    exit 0
  fi
  facts="$DR_OUT/facts/$target.md"
  [ -f "$facts" ] || facts="(none)"
  printf '%s\n' "$claims" >"$DR_OUT/raw/$run.claims.txt"
  prompt="$DR_OUT/raw/$run.verify.prompt"
  python3 "$DRLIB" prompt --part "$HERE/prompts/verify.md" --set "RUN=$run" --set "FACTS=$facts" \
    --set-file "CLAIMS=$DR_OUT/raw/$run.claims.txt" >"$prompt"
  _agent "$run" verify verify "$prompt" || exit 0
  status="$(python3 "$DRLIB" --root "$DR_ROOT" parse-verify --run "$run" \
    --raw "$DR_OUT/raw/$run.verify.out" --findings "$fnd" --out "$DR_OUT/res/$run.verdicts.tsv")" || status=$'not_run:parse-crash\t-'
  printf '%s\tverify\t%s\n' "$run" "$status" >"$res"
  exit 0
}

if [ "${1:-}" = "--worker" ]; then
  case "$2" in
  review) _review "$3" ;;
  verify) _verify "$3" ;;
  esac
  exit 0
fi

# ── Main ────────────────────────────────────────────────────────────────────
_usage() {
  sed -n '15,29p' "$SELF" | sed 's/^# \{0,1\}//' >&2
  exit 2
}
_die() {
  echo "deep-review: $1" >&2
  exit 2
}

ROOT="" OUT="" STATE="" SPECS="" ONLY="" LENS="" STAGE=all JOBS=4
FULL=false LIST=false RESUME=false MUTATE=true
while [ $# -gt 0 ]; do
  case "$1" in
  --root) ROOT="${2:-}" && shift 2 ;;
  --out) OUT="${2:-}" && shift 2 ;;
  --state) STATE="${2:-}" && shift 2 ;;
  --specs-root) SPECS="${2:-}" && shift 2 ;;
  --only) ONLY="${2:-}" && shift 2 ;;
  --lens) LENS="${2:-}" && shift 2 ;;
  --stage) STAGE="${2:-}" && shift 2 ;;
  -j) JOBS="${2:-}" && shift 2 ;;
  --full) FULL=true && shift ;;
  --list) LIST=true && shift ;;
  --resume) RESUME=true && shift ;;
  --no-mutate) MUTATE=false && shift ;;
  -h | --help) _usage ;;
  *)
    echo "deep-review: unknown argument: $1" >&2
    _usage
    ;;
  esac
done
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || _die "-j needs a positive integer"
case "$STAGE" in facts | mutate | review | verify | synth | all) ;; *) _die "--stage: facts, mutate, review, verify, synth or all" ;; esac
[ -n "$ROOT" ] || ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || true
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then _die "no repository root (use --root)"; fi
ROOT="$(cd "$ROOT" && pwd)"
# The main checkout: a worktree is thrown away, the ledger must not be.
COMMON="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || COMMON=""
if [ -n "$COMMON" ] && [ -d "$COMMON" ] && [ "$(basename "$COMMON")" = .git ]; then MAIN="$(dirname "$COMMON")"; else MAIN="$ROOT"; fi
[ -n "$STATE" ] || STATE="$MAIN/deep-reviews"
[ -n "$SPECS" ] || SPECS="$MAIN"
[ -n "$OUT" ] || OUT="$STATE/$(date +%Y-%m)"

_select() {
  local -a args=(--state "$STATE" --rotate "${DEEP_REVIEW_ROTATE:-6}")
  [ "$FULL" = true ] && args+=(--full)
  [ -n "$ONLY" ] && args+=(--only "$ONLY")
  python3 "$DRLIB" --root "$ROOT" select "${args[@]}"
}

if [ "$LIST" = true ]; then
  if [ "$RESUME" = true ] && [ -s "$OUT/runs.tsv" ]; then cat "$OUT/runs.tsv"; else _select; fi
  exit $?
fi
[ -z "${CI:-}" ] || _die "refusing to run in CI: this spends a person's model budget"
command -v jq >/dev/null || _die "jq is required"
# The agents use the person's own Claude login. With an API key or a cloud
# provider in the environment the same runs would be billed per token, so that
# needs a plain yes. Naming a binary (DEEP_REVIEW_CLAUDE_BIN) does not lift it.
if [ -z "${DEEP_REVIEW_ALLOW_API_BILLING:-}" ] &&
  [ -n "${ANTHROPIC_API_KEY:-}${ANTHROPIC_AUTH_TOKEN:-}${CLAUDE_CODE_USE_BEDROCK:-}${CLAUDE_CODE_USE_VERTEX:-}" ]; then
  _die "an API key or cloud provider is set, so these runs would be billed per token; unset it to use the subscription login, or set DEEP_REVIEW_ALLOW_API_BILLING=1"
fi

mkdir -p "$OUT/raw" "$OUT/res" "$OUT/files" "$OUT/facts" "$STATE" || exit 2
OUT="$(cd "$OUT" && pwd)"
STATE="$(cd "$STATE" && pwd)"
if [ "$RESUME" = true ] && [ -s "$OUT/runs.tsv" ]; then
  :
else
  _select >"$OUT/runs.tsv.tmp" || exit 2
  mv "$OUT/runs.tsv.tmp" "$OUT/runs.tsv"
fi
[ -s "$OUT/runs.tsv" ] || _die "nothing selected: no unit changed and --full was not given"

RUNS=() UNITS=()
while IFS=$'\t' read -r target lens; do
  [ -n "$target" ] || continue
  if [ -n "$LENS" ] && [[ ",$LENS," != *",$lens,"* ]]; then continue; fi
  # With --resume the month's run list is kept, and --only narrows it.
  if [ "$RESUME" = true ] && [ -n "$ONLY" ] && [[ ",$ONLY," != *",$target,"* ]]; then continue; fi
  RUNS+=("$target.$lens")
  if grep -q "^$target	" "$KIT/units.tsv" && [[ " ${UNITS[*]:-} " != *" $target "* ]]; then UNITS+=("$target"); fi
done <"$OUT/runs.tsv"
[ "${#RUNS[@]}" -gt 0 ] || _die "no run matches --lens '$LENS' --only '$ONLY'"
SHA="$(git -C "$ROOT" rev-parse HEAD)"
# A resumed run keeps the commit it started on: the baseline must not claim
# that commits made between two calls were reviewed.
if [ "$RESUME" = true ] && [ -s "$OUT/sha" ]; then SHA="$(head -1 "$OUT/sha")"; else printf '%s\n' "$SHA" >"$OUT/sha"; fi
export DR_ROOT="$ROOT" DR_OUT="$OUT" DR_SPECS="$SPECS"

_want() { [ "$STAGE" = all ] || [ "$STAGE" = "$1" ]; }

_facts() {
  local u
  for u in "${UNITS[@]:-}"; do
    [ -n "$u" ] || continue
    python3 "$DRLIB" --root "$ROOT" files --unit "$u" >"$OUT/files/$u.tsv"
    python3 "$DRLIB" --root "$ROOT" facts --unit "$u" --state "$STATE" \
      --mutation "$OUT/mutation.tsv" --out "$OUT/facts/$u.md"
  done
}

BOX=""
_cleanup() {
  [ -n "$BOX" ] || return 0
  git -C "$ROOT" worktree remove --force "$BOX" >/dev/null 2>&1 || true
  rm -rf "$BOX.scratch"
  BOX=""
}
trap _cleanup EXIT
trap 'exit 130' INT TERM

_mutate() {
  local tmp="${DEEP_REVIEW_TMPDIR:-$HOME/.cache/claude-plugins-deep-review}" u
  mkdir -p "$tmp" || return 0
  git -C "$ROOT" worktree prune >/dev/null 2>&1 || true
  BOX="$tmp/sandbox-${SHA:0:12}-$$"
  git -C "$ROOT" worktree add --detach "$BOX" "$SHA" >/dev/null 2>&1 || {
    echo "deep-review: no mutation checkout, the sample is skipped" >&2
    BOX=""
    return 0
  }
  touch "$OUT/mutation.tsv" "$OUT/mutation.done"
  # With a coverage map (built in CI, fetched with `make deep-review-map`) a
  # changed line meets the tests that run it. Without one, tests are picked by
  # file name, which misses tests and overstates what survives.
  local -a map=()
  if [ -s "$STATE/coverage-map.tsv.gz" ]; then
    map=(--map "$STATE/coverage-map.tsv.gz")
    echo "deep-review: mutation sample uses $STATE/coverage-map.tsv.gz ($(zcat "$STATE/coverage-map.tsv.gz" 2>/dev/null | head -1 | cut -f2- | tr -cd 'A-Za-z0-9 :-' | cut -c1-80))" >&2
  else
    echo "deep-review: no coverage map in $STATE (make deep-review-map fetches one); the mutation sample picks tests by file name" >&2
  fi
  for u in "${UNITS[@]:-}"; do
    [ -n "$u" ] || continue
    grep -qx "$u" "$OUT/mutation.done" && continue
    # A unit that was interrupted starts again: drop its partial rows.
    grep -v "^$u	" "$OUT/mutation.tsv" >"$OUT/mutation.tsv.tmp" || true
    mv "$OUT/mutation.tsv.tmp" "$OUT/mutation.tsv"
    python3 "$HERE/mutate.py" --root "$ROOT" --sandbox "$BOX" --unit "$u" --state "$STATE" \
      --out "$OUT/mutation.tsv" --budget "${DEEP_REVIEW_MUTATE_BUDGET:-480}" \
      --wrap "${DEEP_REVIEW_WRAP:-nice -n 19}" "${map[@]}" >&2 && echo "$u" >>"$OUT/mutation.done"
  done
  _cleanup
}

_fanout() { # stage
  local stage="$1" run
  local -a todo=()
  for run in "${RUNS[@]}"; do
    if [ "$RESUME" = true ] && [ -f "$OUT/res/$run.$stage.tsv" ] &&
      ! cut -f3 "$OUT/res/$run.$stage.tsv" | grep -q '^not_run'; then
      continue
    fi
    todo+=("$run")
  done
  echo "deep-review: $stage: ${#todo[@]} of ${#RUNS[@]} run(s), -j $JOBS → $OUT" >&2
  [ "${#todo[@]}" -gt 0 ] || return 0
  # trust-ok: SELF is this script's own path
  printf '%s\0' "${todo[@]}" | xargs -0 -n1 -P"$JOBS" bash "$SELF" --worker "$stage" || true
}

if _want mutate && { [ "$STAGE" = mutate ] || [ "$MUTATE" = true ]; }; then _mutate; fi
if _want facts || _want mutate; then _facts; fi
case "$STAGE" in facts | mutate) exit 0 ;; esac
_want review && _fanout review
_want verify && _fanout verify

# ── Aggregate ───────────────────────────────────────────────────────────────
: >"$OUT/results.tsv"
for run in "${RUNS[@]}"; do
  for stage in review verify; do
    f="$OUT/res/$run.$stage.tsv"
    if [ -f "$f" ]; then cat "$f" >>"$OUT/results.tsv"; else printf '%s\t%s\tnot_run:no-result\t-\n' "$run" "$stage" >>"$OUT/results.tsv"; fi
  done
done
notrun=$(cut -f3 "$OUT/results.tsv" | grep -c '^not_run')
if _want synth; then
  python3 "$DRLIB" --root "$ROOT" synth --out "$OUT" --state "$STATE" --sha "$SHA" --date "${DEEP_REVIEW_DATE:-$(date +%F)}" >&2 || exit 2
fi
echo "deep-review: ${#RUNS[@]} run(s), not run (review or verify): $notrun, usage \$$(_spent) at API prices — $OUT/README.md" >&2
[ "$notrun" -eq 0 ]
