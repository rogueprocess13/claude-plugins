#!/usr/bin/env bash
# plan-base-moved.sh — did the base branch move under the plan? (GitHub #922)
#
# Usage (ticket-implement Step 3, after the worktrees exist, from the tickets
# repo root):
#   plan-base-moved.sh <TID> --base-ref <REF|per-repo> [--log-file F] [--plan P]
#                      [--ticket-dir D] [--since ISO] <WORKTREE>...
#
# --base-ref per-repo: each worktree's own repo branch for the ticket
# (repo_base_ref_for_worktree, lib/env-branches.sh; an environment repo of
# REPO_ENV_BRANCHES has its own). With none listed: origin/$BASE_BRANCH.
#
# A plan is written against the base branch as it was then. A sibling ticket
# merged afterwards can change a file the plan edits, or a test of one, and
# the implement agent then works from a stale picture. This compares, in
# each worktree, the base ref as it stood when the plan was written with the
# base ref now, and lists the changed files that the plan names or that are
# tests of a file the plan names.
#
#   plan time   --since, else the timestamp of the log's last
#               META|artifact|info|plan: line, else of its last
#               EXEC|create-artifact|done| line.
#   base then   git rev-list -1 --first-parent --before=<plan time> <REF>
#               (a merge's first-parent commit date is its merge time).
#   plan files  path-like tokens of P (simple-fix.md; for a change dir every
#               *.md in it) and of D/plan-files.txt. A changed file matches
#               a token when equal, or when one ends with "/" + the other.
#   their tests a changed test file (a test dir, or test_*, *_test.*,
#               *.test.*, *.spec.*, *Test(s).*, *IT.*) whose name contains
#               the stem of a plan file's name (4+ characters, any case).
#
# Prints PLAN_BASE_MOVED=yes|no|unknown, PLAN_BASE_SINCE=<time>, and one
# PLAN_BASE_MOVED_FILE=<worktree dir name>/<path> per overlap. On yes it
# writes META|gate-warn|warn|PLAN_BASE_MOVED — <n> file(s) changed on <REF>
# since the plan (<time>): <first 5>[, +K more]. Warn only: it never holds
# or stops; the agent re-reads those files before editing. `unknown` (no
# plan time, or no worktree could be compared) writes nothing.
# Exit 0, 2 usage.
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).

_PBM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_pbm_usage() {
  echo "usage: plan-base-moved.sh <TID> --base-ref REF|per-repo [--log-file F] [--plan P] [--ticket-dir D] [--since ISO] <WORKTREE>..." >&2
  exit 2
}

# _pbm_plan_time <log> — ISO timestamp of the plan's last record, or nothing.
_pbm_plan_time() {
  local log="$1" line
  [ -f "$log" ] || return 0
  line=$(grep '^[^|]*|META|artifact|info|plan:' "$log" 2>/dev/null | tail -1)
  [ -n "$line" ] || line=$(grep '^[^|]*|EXEC|create-artifact|done|' "$log" 2>/dev/null | tail -1)
  [ -n "$line" ] && printf '%s\n' "${line%%|*}"
  return 0
}

# _pbm_tokens <file>... — path-like tokens, one per line, normalized.
_pbm_tokens() {
  local f
  for f in "$@"; do
    [ -f "$f" ] && cat "$f"
  done 2>/dev/null |
    grep -oE '[A-Za-z0-9_@./-]*[A-Za-z0-9_@-]\.[A-Za-z][A-Za-z0-9]{0,7}' |
    sed -e 's#^\./##' -e 's#^/##' |
    grep -E '[A-Za-z_]' | LC_ALL=C sort -u
}

# _pbm_is_test <path> — 0 for a test file by path or name.
_pbm_is_test() {
  local p="/$1" b
  b="${1##*/}"
  case "$p" in
  */test/* | */tests/* | */__tests__/* | */spec/* | */specs/* | */e2e/* | */src/test/*) return 0 ;;
  esac
  case "$b" in
  test_* | *_test.* | *.test.* | *.spec.* | *Test.* | *Tests.* | *IT.*) return 0 ;;
  esac
  return 1
}

# _pbm_match <changed> <tokens-file> — 0 when <changed> is a plan file or a
# test of one.
_pbm_match() {
  local c="$1" toks="$2" t stem lc_b
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    if [ "$c" = "$t" ] || [[ "$c" == */"$t" ]] || [[ "$t" == */"$c" ]]; then
      return 0
    fi
  done <"$toks"
  _pbm_is_test "$c" || return 1
  lc_b=$(printf '%s' "${c##*/}" | tr '[:upper:]' '[:lower:]')
  while IFS= read -r t; do
    stem="${t##*/}"
    stem="${stem%%.*}"
    [ "${#stem}" -ge 4 ] || continue
    _pbm_is_test "$t" && continue
    stem=$(printf '%s' "$stem" | tr '[:upper:]' '[:lower:]')
    [[ "$lc_b" == *"$stem"* ]] && return 0
  done <"$toks"
  return 1
}

plan_base_moved_main() {
  local tid="" ref="" log="${LOG_FILE:-${TAP_LOG:-}}" plan="" tdir="" since=""
  local -a wts=()
  while [ $# -gt 0 ]; do
    case "$1" in
    --base-ref | --log-file | --plan | --ticket-dir | --since)
      [ $# -ge 2 ] || _pbm_usage
      case "$1" in
      --base-ref) ref="$2" ;;
      --log-file) case "$2" in "{"*"}" | "") ;; *) log="$2" ;; esac ;;
      --plan) plan="$2" ;;
      --ticket-dir) tdir="$2" ;;
      --since) since="$2" ;;
      esac
      shift 2
      ;;
    -*) _pbm_usage ;;
    *)
      if [ -z "$tid" ]; then tid="$1"; else wts+=("$1"); fi
      shift
      ;;
    esac
  done
  [ -n "$tid" ] && [ -n "$ref" ] && [ "${#wts[@]}" -gt 0 ] || _pbm_usage

  [ -n "$since" ] || since=$(_pbm_plan_time "$log")
  if [ -z "$since" ]; then
    echo "PLAN_BASE_MOVED=unknown"
    return 0
  fi
  echo "PLAN_BASE_SINCE=$since"

  local -a plan_files=()
  if [ -d "$plan" ]; then
    local f
    while IFS= read -r -d '' f; do plan_files+=("$f"); done < <(find "$plan" -type f -name '*.md' -print0 2>/dev/null)
  elif [ -n "$plan" ]; then
    plan_files+=("$plan")
  fi
  [ -n "$tdir" ] && plan_files+=("$tdir/plan-files.txt")
  local toks
  toks=$(mktemp) || return 0
  _pbm_tokens "${plan_files[@]}" >"$toks"

  local wt wref base_then now c compared=0 n=0 hit_refs=""
  local -a hits=()
  if [ "$ref" = per-repo ]; then
    # shellcheck source=env-branches.sh
    declare -f repo_base_ref_for_worktree >/dev/null 2>&1 || source "$_PBM_DIR/env-branches.sh"
    env_branches_parse
  fi
  for wt in "${wts[@]}"; do
    wref="$ref"
    if [ "$ref" = per-repo ]; then
      wref=$(repo_base_ref_for_worktree "$wt") || continue
    fi
    now=$(git -C "$wt" rev-parse --verify --quiet "${wref}^{commit}" 2>/dev/null) || continue
    base_then=$(git -C "$wt" rev-list -1 --first-parent --before="$since" "$now" 2>/dev/null)
    [ -n "$base_then" ] || continue
    compared=1
    [ "$base_then" = "$now" ] && continue
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      if _pbm_match "$c" "$toks"; then
        hits+=("$(basename "$wt")/$c")
        case ", $hit_refs, " in *", $wref, "*) ;; *) hit_refs="${hit_refs:+$hit_refs, }$wref" ;; esac
      fi
    done < <(git -C "$wt" diff --name-only "$base_then" "$now" 2>/dev/null)
  done
  rm -f "$toks"

  if [ "$compared" -eq 0 ]; then
    echo "PLAN_BASE_MOVED=unknown"
    return 0
  fi
  if [ "${#hits[@]}" -eq 0 ]; then
    echo "PLAN_BASE_MOVED=no"
    return 0
  fi
  echo "PLAN_BASE_MOVED=yes"
  local h shown=""
  for h in "${hits[@]}"; do
    echo "PLAN_BASE_MOVED_FILE=$h"
    n=$((n + 1))
    [ "$n" -le 5 ] && shown="${shown:+$shown, }$h"
  done
  [ "$n" -gt 5 ] && shown="$shown, +$((n - 5)) more"
  LOG_FILE="$log" bash "$_PBM_DIR/plog.sh" META gate-warn warn \
    "PLAN_BASE_MOVED — $n file(s) changed on $hit_refs since the plan ($since): $shown" || true
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  plan_base_moved_main "$@"
  exit $?
fi
