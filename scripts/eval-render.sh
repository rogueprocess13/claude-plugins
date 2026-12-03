#!/usr/bin/env bash
# eval-render.sh — render the spawn prompt of every reviewer eval case with the
# production prompt builder (reviewer-eval-harness).
#
# A reviewer agent's .md file is a thin wrapper: the prompt a model receives is
# built by a bash function. An eval case must send that prompt, not a hand-
# written one, so each case commits it as `spawn-prompt.tmpl`, with the work
# directory replaced by the placeholder @DIR@. This script writes those files,
# and with --check it re-renders and fails when a committed one differs: an
# edit to a builder that changes what the model is sent then shows in
# `make test`, with no model call.
#
# Layout it reads, per group (<plugin>/evals/<group>/):
#   render.sh              the group's adapter: `render.sh <case-dir> <work-dir>`
#                          prints the spawn prompt, with every path under
#                          <work-dir>. It calls the real builder.
#   <case>/fixtures/       copied flat into <work-dir> before render.sh runs
#                          (the same files the case's scaffold places at run time)
#   <case>/case.env        KEY=value lines the adapter reads (never sourced)
#   <case>/spawn-prompt.tmpl   written here
# A directory under the group is a case when it has a fixtures/ directory.
#
# render.sh runs with a fixed, small environment (PATH, a temporary HOME and
# REPOS_ROOT, LC_ALL=C), so the result does not depend on the caller's shell.
#
# Usage: eval-render.sh [--check] [--root DIR] [<plugin>/<group> ...]
#   no group   every */evals/*/render.sh under the root
#   --check    write nothing; exit 1 when a template is missing or differs
#   --root     repository root (default: this script's parent directory)
# Exit 0 rendered / in step, 1 drift or a render failure, 2 usage.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK=0
GROUPS_ARG=()
while [ "$#" -gt 0 ]; do
  case "$1" in
  --check)
    CHECK=1
    shift
    ;;
  --root)
    [ "$#" -ge 2 ] || {
      echo "eval-render: --root needs a value" >&2
      exit 2
    }
    ROOT="$2"
    shift 2
    ;;
  -*)
    echo "eval-render: unknown option: $1" >&2
    exit 2
    ;;
  *)
    GROUPS_ARG+=("$1")
    shift
    ;;
  esac
done
[ -d "$ROOT" ] || {
  echo "eval-render: root not found: $ROOT" >&2
  exit 2
}
ROOT="$(cd "$ROOT" && pwd)"

# Group ids are <plugin>/<group>; the directory is <plugin>/evals/<group>.
if [ "${#GROUPS_ARG[@]}" -eq 0 ]; then
  while IFS= read -r r; do
    g="${r#"$ROOT"/}"
    g="${g%/render.sh}"
    GROUPS_ARG+=("${g%%/evals/*}/${g##*/evals/}")
  done < <(find "$ROOT" -mindepth 4 -maxdepth 4 -path '*/evals/*/render.sh' -not -path '*/evals/results/*' | sort)
fi
if [ "${#GROUPS_ARG[@]}" -eq 0 ]; then
  echo "eval-render: no eval group with a render.sh under $ROOT"
  exit 0
fi

WORK_ROOT="$(mktemp -d)"
trap 'rm -rf "$WORK_ROOT"' EXIT
mkdir -p "$WORK_ROOT/home" "$WORK_ROOT/repos"

FAIL=0
N=0
for id in "${GROUPS_ARG[@]}"; do
  case "$id" in
  */*/* | /* | */ | *..*)
    echo "eval-render: group must be <plugin>/<group>: $id" >&2
    exit 2
    ;;
  */*) ;;
  *)
    echo "eval-render: group must be <plugin>/<group>: $id" >&2
    exit 2
    ;;
  esac
  gdir="$ROOT/${id%%/*}/evals/${id#*/}"
  if [ ! -f "$gdir/render.sh" ]; then
    echo "eval-render: no render.sh in ${gdir#"$ROOT"/}" >&2
    exit 2
  fi
  cases=0
  while IFS= read -r cdir; do
    [ -d "$cdir/fixtures" ] || continue
    cases=$((cases + 1))
    N=$((N + 1))
    rel="${cdir#"$ROOT"/}"
    work="$WORK_ROOT/w$N"
    mkdir -p "$work"
    cp -r "$cdir/fixtures/." "$work/"
    if ! out=$(env -i PATH="$PATH" HOME="$WORK_ROOT/home" REPOS_ROOT="$WORK_ROOT/repos" LC_ALL=C \
      bash "$gdir/render.sh" "$cdir" "$work" 2>"$WORK_ROOT/err"); then
      echo "FAIL $rel: render.sh failed: $(head -3 "$WORK_ROOT/err" | tr '\n' ' ')"
      FAIL=1
      continue
    fi
    if [ -z "$out" ]; then
      echo "FAIL $rel: render.sh printed no prompt"
      FAIL=1
      continue
    fi
    tmpl="${out//"$work"/@DIR@}"
    # Any path left that is not under the work directory would differ from
    # one machine to the next, and would be wrong inside an eval run.
    if grep -qF -e "$WORK_ROOT" -e "$ROOT/" <<<"$tmpl"; then
      echo "FAIL $rel: the prompt names a path outside the work directory: $(grep -F -m1 -e "$WORK_ROOT" -e "$ROOT/" <<<"$tmpl")"
      FAIL=1
      continue
    fi
    if [ "$CHECK" -eq 1 ]; then
      if [ ! -f "$cdir/spawn-prompt.tmpl" ]; then
        echo "DRIFT $rel: spawn-prompt.tmpl is missing — run: make eval-render GROUP=$id"
        FAIL=1
      elif ! printf '%s\n' "$tmpl" | cmp -s - "$cdir/spawn-prompt.tmpl"; then
        echo "DRIFT $rel: the prompt builder no longer produces spawn-prompt.tmpl — run: make eval-render GROUP=$id"
        FAIL=1
      fi
    else
      printf '%s\n' "$tmpl" >"$cdir/spawn-prompt.tmpl"
      echo "rendered $rel/spawn-prompt.tmpl"
    fi
  done < <(find "$gdir" -mindepth 1 -maxdepth 1 -type d | sort)
  if [ "$cases" -eq 0 ]; then
    echo "FAIL ${gdir#"$ROOT"/}: no case (a directory with fixtures/)"
    FAIL=1
  fi
done

if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
[ "$CHECK" -eq 1 ] && echo "eval-render: OK — $N case prompt(s) match the builders"
exit 0
