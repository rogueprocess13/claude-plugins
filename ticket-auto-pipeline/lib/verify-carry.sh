#!/usr/bin/env bash
# verify-carry.sh — carry a VERIFY PASS across a docs-only PR iteration.
#
# Usage:
#   verify-carry.sh record <TICKET-ID> --log-file F [--repos-root R]
#   verify-carry.sh check  <TICKET-ID> --log-file F [--repos-root R] [--wiki-root W]
#
# Why (SUN-54 retro, 2026-12-06): a PR review found one docs-only gap on the
# wiki PR. pr-iterate fixed the wiki, the app branch did not move, and the
# STEP_4_6 loop body still re-ran the whole browser verify on the unchanged
# app commit (about 13 minutes).
#
# record — run by `router-step.sh post-spawn VERIFY` when the route is PASS.
#   Writes `META|verify-heads|info|<repo>=<sha>;…` for every git worktree
#   under $REPOS_ROOT/.ticket-auto/worktrees/<TICKET-ID>/. Nothing to record
#   (no worktree) writes nothing. Always exits 0.
#
# check — run by the router before it spawns VERIFY at STEP_4_5. Prints
#   VERIFY_CARRY=yes|no and REASON=<code>. `yes` only when all of these hold:
#     - the last VERIFY verdict line (`VERIFY|verify|done|` or `fail|`) is a
#       PASS, and the last `META|verify-heads` line is after the verdict line
#       before it (so the heads belong to that PASS);
#     - the last VERIFY `META|phase-result` before that PASS has an empty
#       `unaddressed` (a PASS that left something unchecked is re-run);
#     - every recorded worktree still exists, and each one whose head moved
#       is the wiki repo (basename of --wiki-root / $WIKI_ROOT) or changed
#       only `*.md` files or files under the repo-root `docs/` or `openspec/`
#       since the recorded head (renames count both paths);
#     - no worktree exists that the record does not list.
#   On `yes` it writes the PASS as a real verify would — a new
#   `META|verify-heads` line, a `playwright_uat` verifier-result PASS with the
#   carried criteria counts, then `VERIFY|verify|done|PASS — carried …` — so
#   detect-resume, the verdict gate and the retro read it unchanged.
#   REASON codes for `no`: not-pass, no-record, unaddressed, code-changed,
#   worktree-missing, new-worktree, no-repos-root. Always exits 0 on a
#   decision; 2 on usage.

# >>> worker-zone loader (worker_zone_loader.py --write)
# Writes into a worker's folder go through worker-zone.sh, beside this file.
# BASH_SOURCE is empty when an agent sources this from zsh: then the synced
# folder, as in ticket-env.sh. While the file is not there yet (a sync copies
# it late), or is an older one, the plain commands stand in; with a deployment
# file they refuse. _wz_deployment: the newest function of worker-zone.sh.
if ! declare -f _wz_deployment >/dev/null 2>&1; then
  _wz_dir="${BASH_SOURCE[0]:-${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/.}"
  case "$_wz_dir" in */*) _wz_dir="${_wz_dir%/*}/" ;; *) _wz_dir=./ ;; esac
  if [ -f "${_wz_dir}worker-zone.sh" ]; then
    # shellcheck source=worker-zone.sh
    source "${_wz_dir}worker-zone.sh"
  fi
  if ! declare -f _wz_deployment >/dev/null 2>&1; then
    _wz_absent() {
      [ -e /etc/fleet-controller/deployment.json ] ||
        [ -L /etc/fleet-controller/deployment.json ] || return 0
      echo "worker-zone.sh is missing or too old in a two-user deployment; refused: ${1:-}" >&2
      return 1
    }
    wz_view() { _WZ_PATH="$1" && _wz_absent "$1" || { _WZ_PATH=/dev/null/refused && return 1; }; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# control_git / control_git_legacy: the two names this file uses for git
# (lib/control-git.sh, control-trust-audit S8). With that file missing both
# names fail closed (exit 127): git is never run in its place.
if ! declare -f control_git >/dev/null 2>&1; then
  if [ -f "$(dirname "${BASH_SOURCE[0]}")/control-git.sh" ]; then
    # shellcheck source=control-git.sh
    source "$(dirname "${BASH_SOURCE[0]}")/control-git.sh"
  fi
fi
if ! declare -f control_git >/dev/null 2>&1; then
  control_git() {
    echo "control_git: lib/control-git.sh is missing beside ${BASH_SOURCE[0]}: nothing was run in its place" >&2
    return 127
  }
  control_git_legacy() { control_git; }
fi

set -o pipefail

_VC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_vc_usage() {
  echo "usage: verify-carry.sh record|check <TICKET-ID> --log-file F [--repos-root R] [--wiki-root W]" >&2
  exit 2
}

_vc_cmd="${1:-}"
_vc_tid="${2:-}"
[ -n "$_vc_cmd" ] && [ -n "$_vc_tid" ] || _vc_usage
shift 2
_vc_log="" _vc_repos="" _vc_wiki=""
while [ "$#" -gt 0 ]; do
  case "$1" in
  --log-file)
    _vc_log="${2:-}"
    shift 2
    ;;
  --repos-root)
    _vc_repos="${2:-}"
    shift 2
    ;;
  --wiki-root)
    _vc_wiki="${2:-}"
    shift 2
    ;;
  *) _vc_usage ;;
  esac
done
[ -n "$_vc_log" ] || _vc_usage
[[ "$_vc_tid" =~ ^[A-Za-z0-9_-]+$ ]] || _vc_usage

if [ -z "$_vc_repos" ] || [ -z "$_vc_wiki" ]; then
  # The ticket env file is read as text, never sourced (control-trust-audit):
  # this script runs inside router-step.sh post-spawn, which fleetd runs. Only
  # REPOS_ROOT and WIKI_ROOT (used below) and TICKET_ID and TAP_LOG (which the
  # plog.sh and verifier-result.sh calls read) are taken. No reader, no file
  # or an untrusted file: the process environment's values, else empty, as
  # before.
  # shellcheck source=ticket-tmp.sh
  source "$_VC_DIR/ticket-tmp.sh" >/dev/null 2>&1 || true
  if declare -f ticket_env_read >/dev/null 2>&1; then
    _vc_env=$(ticket_tmp_path "$_vc_tid" env.sh 2>/dev/null) || _vc_env=""
    if [ -n "$_vc_env" ] && ticket_tmp_trusted "$_vc_env" 2>/dev/null; then
      ticket_env_read "$_vc_env" REPOS_ROOT WIKI_ROOT TICKET_ID TAP_LOG || true
    fi
    unset _vc_env
  fi
  [ -n "$_vc_repos" ] || _vc_repos="${REPOS_ROOT:-}"
  [ -n "$_vc_wiki" ] || _vc_wiki="${WIKI_ROOT:-}"
fi

_vc_plog() {
  bash "$_VC_DIR/plog.sh" --log-file "$_vc_log" "$@"
}

# _vc_heads — "<repo>=<sha>" per git worktree of this ticket, sorted, one per line.
_vc_heads() {
  local base="$_vc_repos/.ticket-auto/worktrees/$_vc_tid" d sha
  [ -d "$base" ] || return 0
  for d in "$base"/*/; do
    d="${d%/}"
    [ -e "$d/.git" ] || continue
    sha=$(control_git "$d" rev-parse HEAD 2>/dev/null) || continue
    printf '%s=%s\n' "$(basename "$d")" "$sha"
  done | sort
}

_vc_record() {
  [ -n "$_vc_repos" ] || return 0
  local heads
  heads=$(_vc_heads | paste -sd';' -)
  [ -n "$heads" ] || return 0
  _vc_plog META verify-heads info "$heads"
}

_vc_no() {
  echo "VERIFY_CARRY=no"
  echo "REASON=$1"
  exit 0
}

# _vc_docs_only DIR FROM TO — every changed path is docs: *.md, or under the
# repo-root docs/ or openspec/. A nested docs/ (src/app/docs/route.ts) is
# code. --no-renames lists both sides of a rename, so a code file renamed to
# a .md name still shows its deleted code path.
_vc_docs_only() {
  local names
  names=$(control_git "$1" diff --no-renames --name-only "$2" "$3" -- 2>/dev/null) || return 1
  [ -n "$names" ] || return 0
  ! grep -qvE '(\.md$|^docs/|^openspec/)' <<<"$names"
}

_vc_check() {
  local _vc_view
  wz_view "$_vc_log" && [ -f "$_vc_log" ] || _vc_no no-record
  _vc_view="$_WZ_PATH"
  [ -n "$_vc_repos" ] || _vc_no no-repos-root

  # Line numbers of the last two VERIFY verdict lines and the last heads line.
  local verdicts last prev heads_ln heads_msg
  verdicts=$(grep -nE '^[^|]*\|VERIFY\|verify\|(done|fail)\|' "$_vc_view" | tail -2)
  last=$(tail -1 <<<"$verdicts")
  [ -n "$last" ] || _vc_no not-pass
  [[ "$last" == *'|VERIFY|verify|done|PASS'* ]] || _vc_no not-pass
  local last_ln="${last%%:*}" prev_ln=0
  prev=$(head -1 <<<"$verdicts")
  [ "$prev" != "$last" ] && prev_ln="${prev%%:*}"
  heads_ln=$(grep -n '^[^|]*|META|verify-heads|info|' "$_vc_view" | tail -1 | cut -d: -f1)
  [ -n "$heads_ln" ] && [ "$heads_ln" -gt "$prev_ln" ] && [ "$heads_ln" -lt "$last_ln" ] ||
    _vc_no no-record
  heads_msg=$(sed -n "${heads_ln}p" "$_vc_view" | cut -d'|' -f5-)

  # The PASS must not have left anything unchecked.
  local pr unaddressed
  pr=$(head -n "$last_ln" "$_vc_view" | grep '^[^|]*|META|phase-result|info|' |
    cut -d'|' -f5- | jq -c 'select(.phase == "VERIFY")' 2>/dev/null | tail -1)
  if [ -n "$pr" ]; then
    unaddressed=$(jq -r '.unaddressed // ""' <<<"$pr" 2>/dev/null)
    [ -z "$unaddressed" ] || _vc_no unaddressed
  fi

  local wiki_name="" now entry repo sha d cur
  [ -n "$_vc_wiki" ] && wiki_name=$(basename "$_vc_wiki")
  now=$(_vc_heads)
  IFS=';' read -r -a _vc_entries <<<"$heads_msg"
  for entry in "${_vc_entries[@]}"; do
    repo="${entry%%=*}" sha="${entry#*=}"
    [ -n "$repo" ] && [ -n "$sha" ] || continue
    d="$_vc_repos/.ticket-auto/worktrees/$_vc_tid/$repo"
    cur=$(control_git "$d" rev-parse HEAD 2>/dev/null) || _vc_no worktree-missing
    [ "$cur" = "$sha" ] && continue
    [ -n "$wiki_name" ] && [ "$repo" = "$wiki_name" ] && continue
    _vc_docs_only "$d" "$sha" "$cur" || _vc_no code-changed
  done
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    grep -qF ";${line%%=*}=" <<<";$heads_msg" || _vc_no new-worktree
  done <<<"$now"

  # Carry: the records a real PASS writes, in the same order.
  local vr met total
  vr=$(head -n "$last_ln" "$_vc_view" | grep '^[^|]*|META|verifier-result|info|' |
    cut -d'|' -f5- | jq -c 'select(.verifier == "playwright_uat")' 2>/dev/null | tail -1)
  met=$(jq -r '.criteria_met // 0' <<<"$vr" 2>/dev/null)
  total=$(jq -r '.criteria_total // 0' <<<"$vr" 2>/dev/null)
  _vc_plog META verify-heads info "$(paste -sd';' - <<<"$now")"
  (
    export LOG_FILE="$_vc_log"
    # shellcheck source=verifier-result.sh
    source "$_VC_DIR/verifier-result.sh"
    write_verifier_result verifier=playwright_uat verdict=PASS \
      criteria_met="${met:-0}" criteria_total="${total:-0}" phase=VERIFY
  ) >/dev/null 2>&1 || true
  _vc_plog VERIFY verify "done" "PASS — carried: only docs changed since the PASS at log line $last_ln (${met:-0}/${total:-0})"
  echo "VERIFY_CARRY=yes"
  echo "REASON=docs-only"
}

case "$_vc_cmd" in
record) _vc_record ;;
check) _vc_check ;;
*) _vc_usage ;;
esac
exit 0
