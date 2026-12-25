#!/usr/bin/env bash
# eval-run.sh — run one reviewer eval group with a real model, then grade it
# with the production parser (reviewer-eval-harness). `make eval` calls this.
#
# It calls `claude plugin eval` with a fixed set of flags, checks that the run
# is a valid test of this checkout, grades it with scripts/eval-grade.sh, and
# on a full pass writes the group's stamp (<plugin>/evals/<group>/stamp.tsv,
# see scripts/eval-stamp-lib.sh), which scripts/check-eval-stamp.sh checks. It runs only on a
# person's machine: never in CI, never from a hook.
#
# Usage: eval-run.sh --group <plugin>/<group> [--suite regression|sensitivity|recall]
#                    [--case GLOB] [--runs N] [--root DIR]
#   --suite   which cases to run, by tag (default regression)
#   --case    run only cases whose name matches GLOB: for iteration. Such a run
#             is never stampable.
#   --runs    runs per case (default 3)
#
# Environment:
#   EVAL_MODEL            model for the agent under test (default claude-sonnet-5-5)
#   EVAL_JUDGE            judge model for llm graders (default claude-haiku-5-5)
#   EVAL_JOBS             runs at once, 1-8 (default 1: every run shares the
#                         person's one rate limit)
#   EVAL_DAILY_CAP_USD    refuse when today's ledger total plus this run's cap
#                         is above it (default 10)
#   EVAL_AGENT_BUDGET_USD in an agent session, the amount the person allows;
#                         unset there, the run is refused
#   EVAL_TMPDIR           where runs keep their workspaces (default
#                         ${XDG_CACHE_HOME:-~/.cache}/claude-plugins-eval). It
#                         must be outside /tmp — the shell sandbox makes a
#                         workspace there read-only — and outside this
#                         repository, which lint and the test-registration gate
#                         scan.
#   EVAL_KEEP=1           keep the run workspaces (default: removed after grading)
#   EVAL_CLAUDE_BIN       the claude binary (default claude; tests set a stub)
#
# The cap for a run is `cap_usd` in the group's group.yaml (default 3;
# `recall_cap_usd` for SUITE=recall, which also prints the recall report), or the
# smaller of that and EVAL_AGENT_BUDGET_USD in an agent session. Amounts are
# the tool's list-price estimate; on a subscription login they measure
# rate-limit use, not a charge.
#
# Output: <plugin>/evals/results/<UTC timestamp>-<group>-<suite>/ with
# result.json, report.html, grade.txt and verdict.json, and one row appended
# to <plugin>/evals/results/ledger.tsv for every run that started:
#   utc-time  group  suite  mode  cost_usd  exit  grade  stampable  model  reason
#
# verdict.json's `stampable` is true only when all of these hold: a whole
# --suite regression run of the group (no --case), `claude plugin eval` exit 0,
# not partial, no run error, every regression case ran --runs (>= 3) times,
# the plugin under test was this checkout's, eval-grade.sh passed, and the
# group's prompt material was the same after the run as before it.
#
# A stampable run writes the stamp. A group's first stamp also needs a recorded
# sensitivity run that detected the broken prompt (a ledger row); without one
# the regression run is refused before any model call.
#
# Exit 0 run and grade passed, 1 the run or the grade failed, 2 usage,
# 3 refused before any model call (in CI, an agent session with no budget, the
# daily cap, or a first stamp with no sensitivity record).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SELF_DIR="$ROOT/scripts"
GROUP=""
SUITE="regression"
CASE_GLOB=""
RUNS=3

die() {
  echo "eval-run: $1" >&2
  exit 2
}
refuse() {
  echo "eval-run: refused — $1" >&2
  exit 3
}
need() { [ "$#" -ge 2 ] || die "$1 needs a value"; }
while [ "$#" -gt 0 ]; do
  case "$1" in
  --group)
    need "$@"
    GROUP="$2"
    shift 2
    ;;
  --suite)
    need "$@"
    SUITE="$2"
    shift 2
    ;;
  --case)
    need "$@"
    CASE_GLOB="$2"
    shift 2
    ;;
  --runs)
    need "$@"
    RUNS="$2"
    shift 2
    ;;
  --root)
    need "$@"
    ROOT="$2"
    shift 2
    ;;
  *) die "unknown argument: $1" ;;
  esac
done
case "$GROUP" in
*/*/* | /* | */ | *..* | "") die "--group must be <plugin>/<group> (make eval GROUP=<plugin>/<group>)" ;;
*/*) ;;
*) die "--group must be <plugin>/<group> (make eval GROUP=<plugin>/<group>)" ;;
esac
case "$SUITE" in regression | sensitivity | recall) ;; *) die "unknown suite: $SUITE" ;; esac
[[ "$RUNS" =~ ^[1-9][0-9]*$ ]] || die "--runs must be a positive number"
[ -d "$ROOT" ] || die "root not found: $ROOT"
ROOT="$(cd "$ROOT" && pwd)"
PLUGIN="${GROUP%%/*}"
GNAME="${GROUP#*/}"
GDIR="$ROOT/$PLUGIN/evals/$GNAME"
[ -f "$GDIR/group.yaml" ] || die "no such group: $PLUGIN/evals/$GNAME"

# shellcheck source=scripts/eval-stamp-lib.sh
source "$SELF_DIR/eval-stamp-lib.sh"
MODEL="${EVAL_MODEL:-$EVAL_DEFAULT_MODEL}"
JUDGE="${EVAL_JUDGE:-$EVAL_DEFAULT_JUDGE}"
JOBS="${EVAL_JOBS:-1}"
DAILY_CAP="${EVAL_DAILY_CAP_USD:-10}"
CLAUDE_BIN="${EVAL_CLAUDE_BIN:-claude}"
RUN_TMP="${EVAL_TMPDIR:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-plugins-eval}"
is_amount() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]]; }
[[ "$JOBS" =~ ^[1-8]$ ]] || die "EVAL_JOBS must be 1-8"
is_amount "$DAILY_CAP" || die "EVAL_DAILY_CAP_USD must be a number"
CAP=$(sed -n 's/^cap_usd:[[:space:]]*//p' "$GDIR/group.yaml" | head -1)
CAP="${CAP:-3}"
is_amount "$CAP" || die "cap_usd in group.yaml must be a number"
if [ "$SUITE" = recall ]; then
  # A recall set is many more cases than a regression suite: its own cap.
  RCAP=$(sed -n 's/^recall_cap_usd:[[:space:]]*//p' "$GDIR/group.yaml" | head -1)
  CAP="${RCAP:-$CAP}"
  is_amount "$CAP" || die "recall_cap_usd in group.yaml must be a number"
fi

# Never in CI: a real-model run needs a person's Claude login and their say-so.
if [ -n "${CI:-}" ] || [ -n "${GITHUB_ACTIONS:-}" ]; then
  refuse "real-model evals never run in CI (CI or GITHUB_ACTIONS is set). CI runs the model-free gate: make check-evals"
fi

# ── who may spend ───────────────────────────────────────────────────────────
# An agent session runs evals only inside an amount the person set for it.
# shellcheck source=/dev/null
source "$SELF_DIR/../ticket-auto-pipeline/lib/human-terminal.sh"
WHO=person
if human_terminal_agent_context; then
  WHO=agent
  if [ -z "${EVAL_AGENT_BUDGET_USD:-}" ]; then
    refuse "an agent session may run evals only when the person has set EVAL_AGENT_BUDGET_USD. Ask them to run this in their own terminal: make eval GROUP=$GROUP$([ "$SUITE" = regression ] || echo " SUITE=$SUITE")"
  fi
  is_amount "$EVAL_AGENT_BUDGET_USD" || die "EVAL_AGENT_BUDGET_USD must be a number"
  CAP=$(awk -v a="$CAP" -v b="$EVAL_AGENT_BUDGET_USD" 'BEGIN { print (a < b) ? a : b }')
fi

RESULTS="$ROOT/$PLUGIN/evals/results"
LEDGER="$RESULTS/ledger.tsv"
TODAY="$(date -u +%Y-%m-%d)"
SPENT=0
if [ -f "$LEDGER" ]; then
  SPENT=$(awk -F'\t' -v d="$TODAY" 'substr($1, 1, 10) == d { s += $5 } END { printf "%.4f", s + 0 }' "$LEDGER")
fi
if awk -v s="$SPENT" -v c="$CAP" -v d="$DAILY_CAP" 'BEGIN { exit !(s + c > d) }'; then
  refuse "today's eval total is \$${SPENT} and this run may use \$${CAP}, over the daily cap of \$${DAILY_CAP} (EVAL_DAILY_CAP_USD)"
fi

# A recall run needs its holdout labels frozen first (see
# scripts/eval-recall-report.sh): checked before the model call.
if [ "$SUITE" = recall ] && [ -f "$GDIR/recall-labels.tsv" ]; then
  bash "$SELF_DIR/eval-recall-report.sh" --root "$ROOT" --group "$GROUP" --check-holdout >/dev/null || exit 3
fi

# A first stamp needs proof that the suite can fail: a recorded sensitivity run
# in which the deliberately broken prompt was detected. Checked before the
# model call, so a run that could not stamp is not paid for.
STAMP="$GDIR/stamp.tsv"
STAMP_RUN=false
SENS=none
if [ "$SUITE" = regression ] && [ -z "$CASE_GLOB" ] && [ "$RUNS" -ge 3 ]; then
  STAMP_RUN=true
  [ ! -f "$LEDGER" ] || SENS=$(awk -F'\t' -v g="$GROUP" '$2 == g && $3 == "sensitivity" && $6 == 0 && $7 == "pass" { d = substr($1, 1, 10) } END { print (d == "") ? "none" : d }' "$LEDGER")
  if [ "$SENS" = none ] && [ -f "$STAMP" ]; then
    SENS=$(eval_stamp_meta "$STAMP" sensitivity)
    SENS="${SENS:-none}"
  fi
  [ "$SENS" != none ] ||
    refuse "the group has no stamp and no recorded sensitivity run, so nothing shows its cases can fail. Run first: make eval GROUP=$GROUP SUITE=sensitivity"
fi
case "$RUN_TMP" in
"$ROOT" | "$ROOT"/*) die "EVAL_TMPDIR must be outside this repository" ;;
/tmp | /tmp/*) die "EVAL_TMPDIR must be outside /tmp: the shell sandbox makes a workspace there read-only" ;;
/*) ;;
*) die "EVAL_TMPDIR must be an absolute path" ;;
esac
command -v "$CLAUDE_BIN" >/dev/null 2>&1 || die "claude binary not found: $CLAUDE_BIN"

# ── what the run tests ──────────────────────────────────────────────────────
# fingerprint — one line per file of the group's prompt material (owned files,
# and every case file): path and git blob id. Compared before and after.
fingerprint() {
  {
    sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$GDIR/owns.txt" 2>/dev/null | sed "s#^#$ROOT/$PLUGIN/#"
    find "$GDIR" -type f ! -name stamp.tsv | sort
  } | while IFS= read -r f; do
    if [ -f "$f" ]; then
      printf '%s %s\n' "${f#"$ROOT"/}" "$(git hash-object "$f")"
    else
      printf '%s missing\n' "${f#"$ROOT"/}"
    fi
  done
}

# The cases this run must hold: the group's cases tagged with the suite.
WANT=()
while IFS= read -r cy; do
  tags=$(sed -n 's/^tags:[[:space:]]*//p' "$cy" | head -1)
  grep -qE "(^|[][ ,])${SUITE}([][ ,]|\$)" <<<"$tags" || continue
  WANT+=("$(sed -n 's/^name:[[:space:]]*//p' "$cy" | head -1)")
done < <(find "$GDIR" -mindepth 2 -maxdepth 2 -name case.yaml | sort)
[ "${#WANT[@]}" -gt 0 ] || die "the group has no case tagged ${SUITE}"

STAMP_UTC="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="$RESULTS/${STAMP_UTC}-${GNAME}-${SUITE}"
mkdir -p "$OUT" "$RUN_TMP"
BEFORE="$(fingerprint)"

ARGS=(plugin eval "./$PLUGIN" --eval-dir "evals/$GNAME" --tag "$SUITE" --scaffold --allow-tools Write
  --ablation none --runs "$RUNS" --threshold 1.0 --model "$MODEL" --judge-model "$JUDGE"
  --max-cost-usd "$CAP" -j "$JOBS" --no-publish --trust-plugin --keep-temp
  --output-dir "$OUT" --json "$OUT/result.json")
[ -z "$CASE_GLOB" ] || ARGS+=(--case "$CASE_GLOB")

echo "eval-run: ${GROUP} ${SUITE} — ${#WANT[@]} case(s) x ${RUNS} run(s), model ${MODEL}, cap \$${CAP} (${WHO}), today so far \$${SPENT}"
RC=0
(cd "$ROOT" && TMPDIR="$RUN_TMP" "$CLAUDE_BIN" "${ARGS[@]}") >"$OUT/eval.stdout" 2>"$OUT/eval.stderr" || RC=$?

# ── is the run a valid test of this checkout? ───────────────────────────────
REASONS=()
COST=0
R="$OUT/result.json"
if [ ! -s "$R" ] || ! jq -e '.cases | type == "array"' "$R" >/dev/null 2>&1; then
  REASONS+=("claude plugin eval wrote no result (exit ${RC}): $(tail -2 "$OUT/eval.stderr" | tr '\n' ' ')")
else
  COST=$(jq -r '.costUsd // 0' "$R")
  [ "$RC" -eq 0 ] || REASONS+=("claude plugin eval exit ${RC}")
  [ "$(jq -r '.partial // false' "$R")" = false ] || REASONS+=("the run is partial ($(jq -r '.partialReason // "no reason given"' "$R"))")
  got_root=$(jq -r '.suite.plugins[0].path // .suite.root // ""' "$R")
  # The CLI reports the resolved path; the checkout may be reached through a symlink.
  [ -n "$got_root" ] && [ "$(realpath -m -- "$got_root")" = "$(realpath -m -- "$ROOT/$PLUGIN")" ] || REASONS+=("the plugin under test was ${got_root:-unknown}, not this checkout's $PLUGIN")
  n_err=$(jq '[.cases[].arms.with[]? | select(.error != null)] | length' "$R")
  [ "$n_err" -eq 0 ] || REASONS+=("${n_err} run(s) ended with an error")
  if [ -z "$CASE_GLOB" ]; then
    for name in "${WANT[@]}"; do
      n=$(jq --arg n "$name" '[.cases[] | select(.name == $n) | .arms.with[]?] | length' "$R")
      [ "$n" -ge "$RUNS" ] || REASONS+=("case ${name} has ${n} run(s), needs ${RUNS}")
    done
  fi
fi

GRADE=skipped
if [ -s "$R" ] && jq -e '.cases | type == "array"' "$R" >/dev/null 2>&1; then
  GARGS=(--root "$ROOT" --group "$GROUP" --result "$R" --suite "$SUITE" --min-runs "$RUNS" --json-out "$OUT/grade.json")
  [ -z "$CASE_GLOB" ] || GARGS+=(--allow-missing)
  if bash "$SELF_DIR/eval-grade.sh" "${GARGS[@]}" >"$OUT/grade.txt" 2>&1; then
    GRADE=pass
  else
    GRADE=fail
  fi
  cat "$OUT/grade.txt"
  if [ "$SUITE" = recall ] && [ -f "$GDIR/recall-labels.tsv" ]; then
    bash "$SELF_DIR/eval-recall-report.sh" --root "$ROOT" --group "$GROUP" --result "$R" --model "$MODEL" --out "$OUT/recall-report.md" || true
  fi
fi

AFTER="$(fingerprint)"
[ "$BEFORE" = "$AFTER" ] || REASONS+=("the group's prompt material changed during the run")

# Kept workspaces hold a copy of the plugin and its synced lib; they are only
# needed for grading. Only this run's own directories are removed: a path
# that resolves (`..`, links) to anything but a direct child of RUN_TMP stays.
if [ "${EVAL_KEEP:-}" != 1 ] && [ -s "$R" ]; then
  while IFS= read -r t; do
    k="${t%/out/trace.jsonl}"
    case "$k" in
    "$RUN_TMP"/claude-eval-*)
      if [ "$(dirname -- "$(realpath -m -- "$k")")" = "$(realpath -m -- "$RUN_TMP")" ]; then
        chmod -R u+rwx "$k" 2>/dev/null || true
        rm -rf "$k"
      fi
      ;;
    esac
  done < <(jq -r '.cases[].arms.with[]?.tracePath // empty' "$R" 2>/dev/null)
fi

# ── verdict ─────────────────────────────────────────────────────────────────
STAMPABLE=true
WHY=""
[ "$GRADE" = pass ] || {
  STAMPABLE=false
  WHY="grade ${GRADE}"
}
[ "${#REASONS[@]}" -eq 0 ] || {
  STAMPABLE=false
  WHY="${WHY:+$WHY; }$(printf '%s; ' "${REASONS[@]}" | sed 's/; $//')"
}
if [ "$SUITE" != regression ]; then
  STAMPABLE=false
  WHY="${WHY:+$WHY; }a ${SUITE} run does not stamp"
elif [ -n "$CASE_GLOB" ]; then
  STAMPABLE=false
  WHY="${WHY:+$WHY; }a --case run does not stamp"
elif [ "$RUNS" -lt 3 ]; then
  STAMPABLE=false
  WHY="${WHY:+$WHY; }fewer than 3 runs per case"
fi
MODE=group
[ -z "$CASE_GLOB" ] || MODE=case
jq -n --arg g "$GROUP" --arg s "$SUITE" --arg mode "$MODE" --arg model "$MODEL" --arg judge "$JUDGE" \
  --arg grade "$GRADE" --argjson stampable "$STAMPABLE" --arg why "$WHY" --argjson runs "$RUNS" \
  --argjson cost "$COST" --argjson exit "$RC" --arg who "$WHO" --arg at "$STAMP_UTC" \
  --arg cli "$(jq -r '.claudeVersion // ""' "$R" 2>/dev/null || true)" --arg fp "$(printf '%s\n' "$AFTER" | sha256sum | cut -d' ' -f1)" \
  '{group: $g, suite: $s, mode: $mode, at: $at, who: $who, model: $model, judge: $judge, cli: $cli, runs: $runs,
    cost_usd: $cost, exit: $exit, grade: $grade, stampable: $stampable, reason: $why, fingerprint_sha256: $fp}' >"$OUT/verdict.json"
printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$GROUP" "$SUITE" "$MODE" "$COST" "$RC" \
  "$GRADE" "$STAMPABLE" "$MODEL" "${WHY//$'\t'/ }" >>"$LEDGER"

# ── stamp ───────────────────────────────────────────────────────────────────
# Only a whole-group regression run that fully passed gets here with
# STAMPABLE=true. A real run resets the accepts: evaluated = accepted = now.
if [ "$STAMPABLE" = true ] && [ "$STAMP_RUN" = true ]; then
  ATTEMPTS=$(awk -F'\t' -v g="$GROUP" '$2 == g && $3 == "regression" && $4 == "group" { n++; t[n] = $8 }
    END { c = 1; for (i = n - 1; i >= 1 && t[i] != "true"; i--) c++; print c }' "$LEDGER")
  {
    echo "$EVAL_STAMP_HEADER"
    printf 'meta\tdate=%s\tmodel=%s\tjudge=%s\tcli=%s\truns=%s\tcases=%s\tattempts=%s\tcost_usd=%s\tsensitivity=%s\tresult_sha256=%s\n' \
      "$(date -u +%Y-%m-%d)" "$MODEL" "$JUDGE" "$(jq -r '.claudeVersion // "unknown"' "$R")" "$RUNS" "${#WANT[@]}" "$ATTEMPTS" "$COST" "$SENS" \
      "$(sha256sum "$R" | cut -d' ' -f1)"
    printf 'cases\t%s\n' "$(eval_cases_hash "$ROOT" "$GDIR")"
    while IFS= read -r p; do
      b=$(eval_blob "$ROOT/$p")
      printf 'file\t%s\tevaluated=%s\taccepted=%s\n' "$p" "$b" "$b"
    done < <(eval_owned_paths "$ROOT" "$PLUGIN" "$GDIR")
  } >"$OUT/stamp.tsv"
  eval_stamp_seal "$OUT/stamp.tsv"
  cp "$OUT/stamp.tsv" "$STAMP"
  echo "eval-run: STAMP written: ${STAMP#"$ROOT"/} — commit it with the prompt change"
fi

for r in "${REASONS[@]}"; do echo "eval-run: INVALID — $r"; done
echo "eval-run: cost \$${COST}, results in ${OUT#"$ROOT"/}"
if [ "$STAMPABLE" = true ]; then
  echo "eval-run: STAMPABLE: yes"
else
  echo "eval-run: STAMPABLE: no (${WHY})"
fi
[ "$GRADE" = pass ] && [ "${#REASONS[@]}" -eq 0 ] && exit 0
exit 1
