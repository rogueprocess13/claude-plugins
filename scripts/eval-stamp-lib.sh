#!/usr/bin/env bash
# eval-stamp-lib.sh — what a reviewer eval stamp covers and how it is read
# (reviewer-eval-harness). Sourced by eval-run.sh (writes a stamp),
# check-eval-stamp.sh (the model-free gate) and eval-accept.sh, so the three
# cannot disagree about which files a stamp covers or how its digest is made.
#
# A stamp is <plugin>/evals/<group>/stamp.tsv, tab-separated:
#   # eval stamp v1 — written by `make eval`; never edit or merge by hand
#   meta    date=… model=… judge=… cli=… runs=… cases=… attempts=… cost_usd=… sensitivity=… result_sha256=…
#   cases   <sha256 over the sorted (path, blob) list of the case set>
#   file    <repo path>  evaluated=<blob>  accepted=<blob>      (one per owned file)
#   accept  <date>  lines=<n>  <reason>                         (one per `make eval-accept`)
#   digest  <sha256 over model, judge and the cases, file and accept rows>
#
# Owned files: the paths in the group's owns.txt (relative to the plugin root)
# and every case's rendered spawn-prompt.tmpl. They get a `file` row each, so
# a small edit to one can be accepted without a model run.
# Case set: every other file of the group directory except stamp.tsv and
# render.sh (the drift test ties render.sh and the builders to the templates).
# Any change to it makes the stamp stale; it cannot be accepted.
# Recall cases are outside the stamp altogether: everything named recall-*
# in the group directory (recall-<case>/, recall-src/, recall-labels.tsv,
# recall-holdout.sha256). They are measured for decisions and never gated, so
# growing the recall set does not cost a regression run.
#
# The digest is not a signature: it catches a hand edit and a bad merge, not
# someone who recomputes it. The stamp is a drift guard, not a security control.
#
# No `set -e` here: sourced by scripts with their own options.

EVAL_DEFAULT_MODEL=claude-sonnet-5-5
EVAL_DEFAULT_JUDGE=claude-haiku-5-5
EVAL_ACCEPT_MAX=2       # accepts per group since its last real run
EVAL_ACCEPT_MAX_LINES=5 # changed lines, evaluated -> accepted, over all owned files
EVAL_STAMP_HEADER='# eval stamp v1 — written by `make eval`; never edit or merge by hand'

eval_sha() { sha256sum | cut -d' ' -f1; }

# eval_blob <file> — the git blob id of the file's content; "missing" without one.
eval_blob() {
  if [ -f "$1" ]; then git hash-object "$1"; else echo missing; fi
}

# eval_owned_paths <root> <plugin> <group-dir> — repo-relative paths, one per line.
eval_owned_paths() {
  local root="$1" plugin="$2" gdir="$3"
  {
    sed -e 's/[[:space:]]*#.*$//' -e '/^[[:space:]]*$/d' "$gdir/owns.txt" 2>/dev/null | sed "s#^#$plugin/#"
    (cd "$root" && find "${gdir#"$root"/}" -mindepth 2 -maxdepth 2 -name spawn-prompt.tmpl ! -path '*/recall-*/*')
  } | LC_ALL=C sort -u
}

# eval_case_files <root> <group-dir> — repo-relative paths of the case set.
eval_case_files() {
  local root="$1" gdir="$2"
  (cd "$root" && find "${gdir#"$root"/}" -type f ! -name stamp.tsv ! -name spawn-prompt.tmpl ! -name render.sh \
    ! -path '*/recall-*' ! -path '*/__pycache__/*') | LC_ALL=C sort
}

# eval_cases_hash <root> <group-dir>
eval_cases_hash() {
  local root="$1" f
  eval_case_files "$1" "$2" | while IFS= read -r f; do
    printf '%s %s\n' "$f" "$(eval_blob "$root/$f")"
  done | eval_sha
}

# eval_stamp_meta <stamp> <key> — a field of the meta row; empty when absent.
eval_stamp_meta() {
  awk -F'\t' -v k="$2" '$1 == "meta" { for (i = 2; i <= NF; i++) if (index($i, k "=") == 1) { print substr($i, length(k) + 2); exit } }' "$1"
}

# eval_stamp_digest <stamp> — the digest its rows should carry.
eval_stamp_digest() {
  {
    printf 'model=%s\njudge=%s\n' "$(eval_stamp_meta "$1" model)" "$(eval_stamp_meta "$1" judge)"
    grep -E $'^(cases|file|accept)\t' "$1" || true
  } | eval_sha
}

# eval_stamp_wellformed <stamp> — rc 0 when it has the header, only known
# rows, and exactly one meta, cases and digest row. Else the reason on stdout.
eval_stamp_wellformed() {
  local stamp="$1" bad n
  if [ "$(head -1 "$stamp")" != "$EVAL_STAMP_HEADER" ]; then
    echo "the first line is not the stamp header"
    return 1
  fi
  bad=$(grep -vnE $'^(#|(meta|cases|file|accept|digest)\t)' "$stamp" | head -1)
  if [ -n "$bad" ]; then
    echo "line ${bad%%:*} is not a stamp row"
    return 1
  fi
  for n in meta cases digest; do
    if [ "$(grep -c "^${n}"$'\t' "$stamp")" != 1 ]; then
      echo "it needs exactly one ${n} row"
      return 1
    fi
  done
  if grep -E $'^file\t' "$stamp" | grep -qvE $'^file\t[^\t]+\tevaluated=[0-9a-f]{40,64}\taccepted=[0-9a-f]{40,64}$'; then
    echo "a file row is malformed"
    return 1
  fi
  if grep -E $'^accept\t' "$stamp" | grep -qvE $'^accept\t[0-9-]{10}\tlines=[0-9]+\t'; then
    echo "an accept row is malformed"
    return 1
  fi
  return 0
}

# eval_stamp_file_field <stamp> <path> evaluated|accepted
eval_stamp_file_field() {
  awk -F'\t' -v p="$2" -v k="$3" '$1 == "file" && $2 == p { for (i = 3; i <= NF; i++) if (index($i, k "=") == 1) { print substr($i, length(k) + 2); exit } }' "$1"
}

# eval_stamp_seal <stamp> — rewrite the digest row to match the other rows.
eval_stamp_seal() {
  local stamp="$1"
  grep -v $'^digest\t' "$stamp" >"$stamp.tmp"
  printf 'digest\t%s\n' "$(eval_stamp_digest "$stamp.tmp")" >>"$stamp.tmp"
  mv "$stamp.tmp" "$stamp"
}
