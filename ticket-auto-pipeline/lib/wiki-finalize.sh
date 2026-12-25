#!/usr/bin/env bash
# wiki-finalize.sh — wiki-maintenance Steps 4 and 4.5 in one call
# (skill-deterministic-extraction 6a): refresh the WIKI_ROOT lock, run the
# Accepted-ADR immutability gate, make the scoped commit, release the lock,
# then run the whole-store integrity pass.
#
# Usage:
#   wiki-finalize.sh --wiki-root R --ticket T --message M [--log-file F]
#
# R may be empty: an empty or non-git R is the "not configured" skip, never a
# commit in the current directory (`git -C ""` is not an error).
#
# Order, and the log lines it writes (MAINTENANCE phase, via plog.sh; F or
# the caller's LOG_FILE/TAP_LOG):
#   1. not configured  -> wiki-commit|skip|WIKI_ROOT not configured or not a git repo
#   2. `wiki-lock.sh acquire` (refreshes the lock's age). Not 0 -> another run
#      broke the lock as stale: wiki-commit|skip|WIKI_ROOT lock not re-acquired
#      (rc N) — commit skipped, and go to the release. 0 with a status other
#      than `reacquired` -> the lock was lost and is taken new, so its
#      baseline already lists this run's edits: step 4 still runs (it commits
#      the --include files only), then wiki-commit|warn|WIKI_ROOT lock not
#      re-acquired (taken new: <status>) — edits made before this step are
#      not committed. The status is warn, not skip: step 4 ran.
#   3. adr-check.sh, only when R has a decisions/ store (no store, nothing to
#      check — the same skip wiki-verify.sh makes): ACCEPTED_ADR_MODIFIED ->
#      wiki-commit|fail|… commit refused, lock released, exit 1 (no integrity
#      pass). Any other violation -> adr-check|warn|<N> violation(s): <CODE
#      file>; … (first 3, +K more), setup error (rc 2) -> adr-check|warn|setup
#      error (rc 2): <first line>; the commit goes ahead (GitHub #909).
#   4. `wiki-lock.sh commit --include .wiki-manifest.json --include
#      app/navigation.md --include app/knowledge.md --exclude core` (files bootstrap
#      scaffolds are committed while they are not yet in HEAD, though
#      bootstrap wrote them before the lock was taken): 0 ok; 6 nothing of this run's; 5 lock not held
#      -> wiki-commit|fail; anything else -> wiki-commit|fail|git commit failed.
#      Each ADR under decisions/ whose frontmatter `ticket:` is T goes in as
#      `--include-with <adr> decisions/index.md` (#1061): an earlier phase of
#      this ticket wrote both before the lock was taken. Another ticket's ADR
#      stays out; the index is generated from the whole store, so it may list
#      that ADR before its own ticket commits it.
#      A path of this run under core/ is never committed (it belongs to a
#      person, workspace-claude-md): wiki-commit|warn|core/ left for a
#      person: <paths> (first 3, +K more). No core/ change, no line. A
#      name wiki-lock.sh refuses (newline, tab, `..`) is never committed:
#      wiki-commit|warn|unsafe path names left uncommitted: <%q names>. A
#      core/ path git staged anyway (rc 8) -> wiki-commit|fail, nothing
#      committed.
#   5. `wiki-lock.sh release` (stdout shown), when R is a directory.
#   6. wiki-verify.sh when R is a directory: rc 2 -> wiki-verify|fail|setup
#      error: <first line>, other non-zero -> wiki-verify|warn|<N> violation(s):
#      <CODE file>; … Never fails the run.
#
# Each warn names its findings, never "see command output" (GitHub #909: the
# output was dropped, so 41 warns in a row could not be traced). When a log
# file is known (F, else TAP_LOG, else LOG_FILE) the full report is also
# saved next to it as <T>-adr-check.txt / <T>-wiki-verify.txt and the warn
# ends "— full output: <path>". Both reports are printed on stdout as well.
#
# The lock is released on every exit path: an EXIT trap is installed before
# the acquire and releases quietly unless the normal release already ran.
# wiki-lock.sh release is identity-safe (it never releases another ticket's
# lock), so the trap cannot break someone else's.
#
# Exit codes: 0 done (including skips and warnings), 1 Accepted ADR modified,
# 2 usage.
#
# -u (nounset) intentionally omitted (repo convention, see verifier-result.sh).

_WF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_wf_usage() {
  sed -n '7,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

_WF_ROOT="" _WF_TID="" _WF_MSG="" _WF_LOG="" _wf_root_set=0
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || _wf_usage
  case "$1" in
  --wiki-root)
    _WF_ROOT="$2"
    _wf_root_set=1
    ;;
  --ticket) _WF_TID="$2" ;;
  --message) _WF_MSG="$2" ;;
  --log-file) _WF_LOG="$2" ;;
  *) _wf_usage ;;
  esac
  shift 2
done
[ "$_wf_root_set" = 1 ] && [ -n "$_WF_TID" ] && [ -n "$_WF_MSG" ] || _wf_usage

_wf_plog() {
  if [ -n "$_WF_LOG" ]; then
    bash "$_WF_DIR/plog.sh" --log-file "$_WF_LOG" MAINTENANCE "$@"
  else
    bash "$_WF_DIR/plog.sh" MAINTENANCE "$@"
  fi
}

# _wf_findings <PREFIX> <output>: "<N> violation(s): CODE file; CODE file;
# CODE file (+K more)" from the PREFIX|… lines of adr-check.sh (ADR_CHECK|
# file|code|detail) or wiki-verify.sh (WIKI_VERIFY|code|location|detail). The
# log writer turns `|` into spaces, so the message carries none. No finding
# lines (a crash mid-run): the first output line instead.
_wf_findings() {
  local prefix="$1" out="$2" line rest code loc n=0 shown=""
  while IFS= read -r line; do
    case "$line" in "$prefix|"*) ;; *) continue ;; esac
    rest="${line#"$prefix|"}"
    if [ "$prefix" = ADR_CHECK ]; then
      loc="${rest%%|*}"
      rest="${rest#*|}"
      code="${rest%%|*}"
    else
      code="${rest%%|*}"
      rest="${rest#*|}"
      loc="${rest%%|*}"
    fi
    loc="${loc#"$_WF_ROOT_ABS"/}"
    loc="${loc#"${_WF_ROOT%/}"/}"
    n=$((n + 1))
    if [ "$n" -le 3 ]; then shown="${shown:+$shown; }$code $loc"; fi
  done <<<"$out"
  if [ "$n" -eq 0 ]; then
    line=$(grep -m1 . <<<"$out" || true)
    printf 'no finding lines: %s' "${line:-no output}" | cut -c1-200
    return 0
  fi
  if [ "$n" -gt 3 ]; then shown="$shown (+$((n - 3)) more)"; fi
  printf '%s violation(s): %s' "$n" "$shown"
}

# _wf_excluded <commit output> <KEY>: "p1, p2, p3 (+K more)" from the KEY=
# lines (WIKI_LOCK_EXCLUDED or WIKI_LOCK_REFUSED) of `wiki-lock.sh commit`;
# nothing when none. wiki-lock.sh prints an unusual name in `%q` form, one
# line each, so a name with a newline cannot split or forge a line here.
_wf_excluded() {
  local line n=0 shown=""
  while IFS= read -r line; do
    case "$line" in "$2="*) ;; *) continue ;; esac
    n=$((n + 1))
    if [ "$n" -le 3 ]; then shown="${shown:+$shown, }${line#"$2="}"; fi
  done <<<"$1"
  [ "$n" -gt 0 ] || return 0
  if [ "$n" -gt 3 ]; then shown="$shown (+$((n - 3)) more)"; fi
  printf '%s' "$shown"
}

# _wf_save <name> <output>: writes the full report next to the pipeline log
# and prints " — full output: <path>", or nothing when no log file is known
# or the write fails. TID is used in a file name, so only [A-Za-z0-9_-].
_wf_save() {
  local log="${_WF_LOG:-${TAP_LOG:-${LOG_FILE:-}}}" path
  [ -n "$log" ] || return 0
  [[ "$_WF_TID" =~ ^[A-Za-z0-9_-]+$ ]] || return 0
  path="$(dirname "$log")/${_WF_TID}-$1.txt"
  printf '%s\n' "$2" >"$path" 2>/dev/null || return 0
  printf ' — full output: %s' "$path"
}

# _wf_own_adrs: the wiki-relative path of each ADR this ticket wrote, one per
# line. A subshell, since adr-store.sh sets -e and pipefail when sourced.
_wf_own_adrs() (
  [ -d "$_WF_ROOT/decisions" ] && [ -f "$_WF_DIR/adr-store.sh" ] || exit 0
  # shellcheck source=./adr-store.sh
  source "$_WF_DIR/adr-store.sh"
  set +eo pipefail
  while IFS= read -r -d '' f; do
    if [ "$(_adr_fm_get "$(_adr_extract_frontmatter "$f")" ticket)" = "$_WF_TID" ]; then
      printf 'decisions/%s\n' "${f##*/}"
    fi
  done < <(find "$_WF_ROOT/decisions" -maxdepth 1 -type f -name '[0-9][0-9][0-9][0-9]-*.md' -print0 2>/dev/null)
)

_WF_ROOT_ABS=""
[ -z "$_WF_ROOT" ] || [ ! -d "$_WF_ROOT" ] || _WF_ROOT_ABS=$(cd "$_WF_ROOT" && pwd)

_wlock="$_WF_DIR/wiki-lock.sh"
_wf_released=0
_wf_release() {
  bash "$_wlock" release --wiki-root "$_WF_ROOT" --ticket "$_WF_TID"
  _wf_released=1
}
_wf_trap() {
  if [ "$_wf_released" = 0 ] && [ -n "$_WF_ROOT" ] && [ -d "$_WF_ROOT" ]; then
    bash "$_wlock" release --wiki-root "$_WF_ROOT" --ticket "$_WF_TID" >/dev/null 2>&1 || true
  fi
}
trap _wf_trap EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

if [ -z "$_WF_ROOT" ] || [ ! -d "$_WF_ROOT/.git" ]; then
  echo "WARNING: WIKI_ROOT not configured or not a git repo — skipping wiki commit" >&2
  _wf_plog wiki-commit skip "WIKI_ROOT not configured or not a git repo"
else
  _acq_rc=0 _acq_st=""
  _acq_out=$(bash "$_wlock" acquire --wiki-root "$_WF_ROOT" --ticket "$_WF_TID" --log-file "${_WF_LOG:-${TAP_LOG:-}}") || _acq_rc=$?
  while IFS= read -r _acq_line; do
    case "$_acq_line" in WIKI_LOCK_STATUS=*) _acq_st="${_acq_line#WIKI_LOCK_STATUS=}" ;; esac
  done <<<"$_acq_out"
  if [ "$_acq_rc" -ne 0 ]; then
    echo "WARNING: WIKI_ROOT lock not re-acquired by $_WF_TID (rc $_acq_rc) — skipping wiki commit" >&2
    _wf_plog wiki-commit skip "WIKI_ROOT lock not re-acquired (rc $_acq_rc) — commit skipped"
  else
    # adr-governance-gate: run before staging — adr-check.sh's immutability
    # check diffs the working-tree body against the last COMMITTED revision.
    # No decisions/ store: adr-check.sh exits 2 (setup error), which this
    # step used to log as "violations found" on every run (GitHub #909).
    _adr_check_rc=0 _adr_check_out=""
    [ ! -d "$_WF_ROOT/decisions" ] ||
      _adr_check_out=$(bash "$_WF_DIR/adr-check.sh" --wiki-root "$_WF_ROOT" 2>&1) || _adr_check_rc=$?
    if [ "$_adr_check_rc" -ne 0 ] && grep -q 'ACCEPTED_ADR_MODIFIED' <<<"$_adr_check_out"; then
      echo "ERROR: adr-check.sh found a modification to an Accepted ADR — refusing to commit WIKI_ROOT." >&2
      echo "Accepted ADRs are immutable in meaning (docs/adr-schema.md). Revert the edit and draft a superseding ADR instead." >&2
      _wf_plog wiki-commit fail "ACCEPTED_ADR_MODIFIED — commit refused"
      bash "$_wlock" release --wiki-root "$_WF_ROOT" --ticket "$_WF_TID" >/dev/null
      _wf_released=1
      exit 1
    elif [ "$_adr_check_rc" -eq 2 ]; then
      printf '%s\n' "$_adr_check_out"
      _wf_plog adr-check warn "setup error (rc 2): $(grep -m1 . <<<"$_adr_check_out" | cut -c1-200)$(_wf_save adr-check "$_adr_check_out")"
    elif [ "$_adr_check_rc" -ne 0 ]; then
      printf '%s\n' "$_adr_check_out"
      _wf_plog adr-check warn "$(_wf_findings ADR_CHECK "$_adr_check_out")$(_wf_save adr-check "$_adr_check_out")"
    fi

    # Scoped commit, never `git add -A`: only paths new or changed since this
    # run acquired the lock. Refuses (rc 5) unless the ticket owns the lock.
    _wcommit_rc=0
    # The wiki manifest and the two app files are written by
    # wiki-bootstrap.sh at the start of a ticket run, before this run took
    # the lock, so the baseline would keep them out of every commit.
    # --include commits each while it is not yet in HEAD
    # (app-knowledge-in-wiki).
    # --include-with: this ticket's own ADRs, with the index (#1061).
    _wf_adr_args=()
    while IFS= read -r _wf_adr; do
      [ -z "$_wf_adr" ] || _wf_adr_args+=(--include-with "$_wf_adr" decisions/index.md)
    done < <(_wf_own_adrs)
    # --exclude core: core/ (workspace.json, rules.md) belongs to a person
    # (workspace-claude-md). A run's change there stays in the working tree
    # and is named in one warn line; the rest is committed as before.
    _wcommit_out=$(bash "$_wlock" commit --wiki-root "$_WF_ROOT" --ticket "$_WF_TID" --message "$_WF_MSG" \
      --include .wiki-manifest.json --include app/navigation.md \
      --include app/knowledge.md "${_wf_adr_args[@]}" --exclude core) || _wcommit_rc=$?
    [ -z "$_wcommit_out" ] || printf '%s\n' "$_wcommit_out"
    # Rc 0 from the acquire is not "still my lock": acquired / stale-broken is
    # a new lock, whose baseline already lists what this run edited.
    case "$_acq_st:$_wcommit_rc" in
    acquired:[06] | stale-broken:[06])
      echo "WARNING: WIKI_ROOT lock was not held by $_WF_TID before this step (taken new: $_acq_st) — earlier edits are not committed" >&2
      _wf_plog wiki-commit warn "WIKI_ROOT lock not re-acquired (taken new: $_acq_st) — edits made before this step are not committed"
      ;;
    esac
    case "$_wcommit_rc" in
    0) ;;
    6) echo "Nothing of this run's to commit in WIKI_ROOT — skipping commit." ;;
    5)
      echo "WARNING: WIKI_ROOT lock no longer held by $_WF_TID — commit refused" >&2
      _wf_plog wiki-commit fail "WIKI_ROOT lock not held — commit refused"
      ;;
    8)
      echo "WARNING: a core/ path was staged by the commit's own paths — commit refused" >&2
      _wf_plog wiki-commit fail "core/ path staged — commit refused"
      ;;
    *) _wf_plog wiki-commit fail "git commit failed (rc $_wcommit_rc)" ;; # git-ok: message text, not a command
    esac
    _wf_core=$(_wf_excluded "$_wcommit_out" WIKI_LOCK_EXCLUDED)
    [ -z "$_wf_core" ] || _wf_plog wiki-commit warn "core/ left for a person: $_wf_core"
    _wf_bad=$(_wf_excluded "$_wcommit_out" WIKI_LOCK_REFUSED)
    [ -z "$_wf_bad" ] || _wf_plog wiki-commit warn "unsafe path names left uncommitted: $_wf_bad"
  fi
fi
if [ -n "$_WF_ROOT" ] && [ -d "$_WF_ROOT" ]; then
  _wf_release
fi

# Step 4.5 — whole-store integrity pass, non-blocking.
if [ -n "$_WF_ROOT" ] && [ -d "$_WF_ROOT" ]; then
  _wiki_verify_rc=0
  _wiki_verify_out=$(bash "$_WF_DIR/wiki-verify.sh" --wiki-root "$_WF_ROOT" 2>&1) || _wiki_verify_rc=$?
  if [ "$_wiki_verify_rc" -eq 2 ]; then
    _wf_plog wiki-verify fail "setup error: $(grep -m1 . <<<"$_wiki_verify_out" | cut -c1-200)$(_wf_save wiki-verify "$_wiki_verify_out")"
  elif [ "$_wiki_verify_rc" -ne 0 ]; then
    _wf_plog wiki-verify warn "$(_wf_findings WIKI_VERIFY "$_wiki_verify_out")$(_wf_save wiki-verify "$_wiki_verify_out")"
  fi
  [ -z "$_wiki_verify_out" ] || printf '%s\n' "$_wiki_verify_out"
fi
exit 0
