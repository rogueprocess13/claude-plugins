#!/usr/bin/env bash
# eval-recall-report.sh — recall and false-alarm numbers for a reviewer eval
# group's recall set (reviewer-eval-harness). No model call: it reads the
# result of a `make eval GROUP=… SUITE=recall` run.
#
# Usage:
#   eval-recall-report.sh --group <plugin>/<group> --result <result.json> [--model ID] [--out FILE] [--root DIR]
#   eval-recall-report.sh --group <plugin>/<group> --freeze [--root DIR]
#   eval-recall-report.sh --group <plugin>/<group> --check-holdout [--root DIR]
#
# The recall set is the group's recall-labels.tsv (written by its
# recall-src/build.py): case, expectation, code, locus, split, base, kind,
# description. A seed (`present <code> <locus>`) is a ticket with one planted
# defect; a run HITS it when the production parser accepts the result and a
# finding with that code quotes the planted line. A control (`absent <code>`)
# has no such defect; a run is a FALSE ALARM when it raises the code anyway.
# A run that ended in an error or wrote a result the parser rejects is NOT
# VALID: it is counted and left out of both rates.
#
# Reported separately for the development split and the holdout split:
#   recall       mean, over seeds, of each seed's hit rate over its valid runs
#   90% interval by resampling whole bases (seeds from one base ticket are not
#                independent); with few bases it is wide, and it says so
#   per base     the same mean per base ticket
#   false alarms share of valid control runs that raised the code
#   stability    seeds hit in every run / in some runs / in none
#
# Holdout: about a third of the bases are held out. Their labels are frozen:
# --freeze records a digest of the holdout rows in recall-holdout.sha256
# (commit it before the first real-model recall run); a report refuses to run
# (exit 3) when the digest is missing or no longer matches, because a holdout
# whose labels were tuned after seeing results measures nothing. Use the
# development split to tune a prompt; read the holdout number once.
#
# The report never fails a build and never gates anything.
# Exit 0 report written, 2 usage or unreadable input, 3 refused (holdout digest).
set -euo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
GROUP=""
RESULT=""
OUT=""
MODE=report
MODEL=unknown
die() {
  echo "eval-recall-report: $1" >&2
  exit 2
}
while [ "$#" -gt 0 ]; do
  case "$1" in
  --group | --result | --out | --root | --model)
    [ "$#" -ge 2 ] || die "$1 needs a value"
    case "$1" in
    --group) GROUP="$2" ;;
    --result) RESULT="$2" ;;
    --out) OUT="$2" ;;
    --root) ROOT="$2" ;;
    --model) MODEL="$2" ;;
    esac
    shift 2
    ;;
  --freeze)
    MODE=freeze
    shift
    ;;
  --check-holdout)
    MODE=check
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
[ -d "$ROOT" ] || die "root not found: $ROOT"
ROOT="$(cd "$ROOT" && pwd)"
GDIR="$ROOT/${GROUP%%/*}/evals/${GROUP#*/}"
LABELS="$GDIR/recall-labels.tsv"
DIGEST="$GDIR/recall-holdout.sha256"
[ -f "$LABELS" ] || die "the group has no recall set (${LABELS#"$ROOT"/})"

# The holdout rows that decide a hit: case, expectation, code, locus.
holdout_digest() {
  awk -F'\t' '$0 !~ /^#/ && $5 == "holdout" { print $1 "\t" $2 "\t" $3 "\t" $4 }' "$LABELS" | LC_ALL=C sort | sha256sum | cut -d' ' -f1
}
N_HOLD=$(awk -F'\t' '$0 !~ /^#/ && $5 == "holdout" { n++ } END { print n + 0 }' "$LABELS")
if [ "$MODE" = freeze ]; then
  [ "$N_HOLD" -gt 0 ] || die "the recall set has no holdout rows"
  if [ -f "$DIGEST" ] && [ "$(cut -d' ' -f1 "$DIGEST")" != "$(holdout_digest)" ]; then
    echo "eval-recall-report: the holdout labels differ from the frozen digest. Refreezing discards the holdout: every earlier holdout number is void." >&2
  fi
  printf '%s  %s holdout rows of %s\n' "$(holdout_digest)" "$N_HOLD" "$(basename "$LABELS")" >"$DIGEST"
  echo "eval-recall-report: froze ${N_HOLD} holdout rows in ${DIGEST#"$ROOT"/}"
  exit 0
fi
if [ ! -f "$DIGEST" ]; then
  echo "eval-recall-report: refused — no ${DIGEST#"$ROOT"/}. Freeze the holdout labels before the first real-model recall run: bash scripts/eval-recall-report.sh --group $GROUP --freeze" >&2
  exit 3
fi
if [ "$(cut -d' ' -f1 "$DIGEST")" != "$(holdout_digest)" ]; then
  echo "eval-recall-report: refused — the holdout labels in ${LABELS#"$ROOT"/} no longer match ${DIGEST#"$ROOT"/}. A holdout whose labels changed after results were seen measures nothing. Restore the labels (git checkout), or build a new holdout and --freeze it." >&2
  exit 3
fi
if [ "$MODE" = check ]; then
  echo "eval-recall-report: holdout digest OK (${N_HOLD} rows)"
  exit 0
fi

[ -n "$RESULT" ] || die "give --result <result.json>, --freeze or --check-holdout"
[ -f "$RESULT" ] || die "result file not found: $RESULT"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP:?}"' EXIT
bash "$SELF_DIR/eval-grade.sh" --root "$ROOT" --group "$GROUP" --result "$RESULT" --suite recall --min-runs 1 --allow-missing \
  --json-out "$TMP/grade.json" >"$TMP/grade.txt" 2>&1 || {
  cat "$TMP/grade.txt" >&2
  die "eval-grade.sh could not grade the result"
}
REPORT=$(
  python3 - "$LABELS" "$TMP/grade.json" "$GROUP" "$MODEL" "$(basename "$RESULT")" <<'PY'
import json, random, sys

labels_path, grade_path, group, model, result_name = sys.argv[1:6]
rows = {}
for line in open(labels_path, encoding="utf-8"):
    if line.startswith("#") or not line.strip():
        continue
    f = line.rstrip("\n").split("\t")
    f += [""] * (8 - len(f))
    rows[f[0]] = dict(expect=f[1], code=f[2], locus=f[3], split=f[4], base=f[5], kind=f[6], desc=f[7])
graded = {c["dir"]: c for c in json.load(open(grade_path))["cases"] if c["suite"] == "recall"}
code = next((r["code"] for r in rows.values()), "?")


def interval(by_base):
    """90% interval of the mean seed hit rate, resampling whole bases."""
    bases = sorted(by_base)
    if len(bases) < 2:
        return None
    rng = random.Random(1)
    means = []
    for _ in range(4000):
        pick = [x for b in (rng.choice(bases) for _ in bases) for x in by_base[b]]
        means.append(sum(pick) / len(pick))
    means.sort()
    return means[int(0.05 * len(means))], means[int(0.95 * len(means)) - 1]


out = [f"# Recall report — {group} — {code}", "",
       f"Result: `{result_name}`. Model: {model}. Graded with the production parser; a hit must quote the planted line.", ""]
for split in ("dev", "holdout"):
    seeds = {k: r for k, r in rows.items() if r["split"] == split and r["expect"] == "present"}
    ctrls = {k: r for k, r in rows.items() if r["split"] == split and r["expect"] == "absent"}
    title = "Development split" if split == "dev" else "Holdout split (read once; never tune on it)"
    out += [f"## {title}", ""]
    ran = [k for k in seeds if k in graded and graded[k]["runs"] - graded[k]["runs_invalid"] > 0]
    by_base, always, some, never, invalid_runs, runs = {}, 0, 0, 0, 0, 0
    for k in sorted(seeds):
        g = graded.get(k)
        if not g:
            continue
        invalid_runs += g["runs_invalid"]
        runs += g["runs"]
        valid = g["runs"] - g["runs_invalid"]
        if valid <= 0:
            continue
        rate = g["runs_passed"] / valid
        by_base.setdefault(seeds[k]["base"], []).append(rate)
        if rate == 1:
            always += 1
        elif rate == 0:
            never += 1
        else:
            some += 1
    if not ran:
        out += [f"No seed of this split has a valid run in the result ({len(seeds)} seeds in the set).", ""]
    else:
        rates = [x for v in by_base.values() for x in v]
        mean = sum(rates) / len(rates)
        iv = interval(by_base)
        ivtxt = (f"90% interval {iv[0]:.0%} to {iv[1]:.0%} over {len(by_base)} bases" if iv
                 else "no interval: one base only")
        out += [f"- **Recall: {mean:.0%}** ({len(ran)} of {len(seeds)} seeds with a valid run; {ivtxt})",
                f"- Stability: {always} seeds hit in every run, {some} in some runs, {never} in none",
                f"- Runs: {runs}, of which {invalid_runs} not valid (left out)", "", "| Base | Seeds | Recall |", "|---|---|---|"]
        out += [f"| {b} | {len(v)} | {sum(v) / len(v):.0%} |" for b, v in sorted(by_base.items())]
        out.append("")
        missed = [k for k in sorted(seeds) if k in graded and graded[k]["runs_passed"] == 0
                  and graded[k]["runs"] - graded[k]["runs_invalid"] > 0]
        if missed:
            out += ["Seeds never hit:", ""] + [f"- `{k}` — {seeds[k]['desc']}" for k in missed] + [""]
    c_runs = sum(graded[k]["runs"] - graded[k]["runs_invalid"] for k in ctrls if k in graded)
    c_fa = sum(graded[k]["runs"] - graded[k]["runs_invalid"] - graded[k]["runs_passed"] for k in ctrls if k in graded)
    if c_runs:
        out.append(f"- **False alarms: {c_fa / c_runs:.0%}** ({c_fa} of {c_runs} valid control runs raised {code}; "
                   f"{sum(1 for k in ctrls if k in graded)} of {len(ctrls)} controls ran)")
        noisy = [k for k in sorted(ctrls) if k in graded and graded[k]["runs"] - graded[k]["runs_invalid"] > graded[k]["runs_passed"]]
        out += [f"  - `{k}` — {ctrls[k]['desc']}" for k in noisy]
    else:
        out.append(f"- No control of this split has a valid run in the result ({len(ctrls)} controls in the set).")
    out.append("")
out += ["Seeds are synthetic: one planted defect per ticket, written by the same people who wrote the prompt. "
        "The numbers bound what the reviewer does on defects like these, not on real tickets.", ""]
print("\n".join(out))
PY
)
printf '%s\n' "$REPORT"
if [ -n "$OUT" ]; then
  printf '%s\n' "$REPORT" >"$OUT"
  echo "eval-recall-report: written to ${OUT}" >&2
fi
