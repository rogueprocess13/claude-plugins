#!/usr/bin/env bash
# wiki-lock.sh — cross-process write lock and scoped commit for WIKI_ROOT.
#
# WIKI_ROOT is one docs repo shared by every concurrent fleet worker on the
# host. Two tickets' MAINTENANCE phases running wiki-maintenance at the same
# time used to have nothing serialising them: the second run could edit files
# the first had changed but not yet committed, and Step 4's
# `git -C "$WIKI_ROOT" add -A` would then commit the other ticket's half-done
# edits under the wrong ticket's message. The only thing that ever prevented
# it was an agent happening to notice the dirty tree and choosing to wait.
#
# Why a lock *directory* and not flock: wiki-maintenance runs as many separate
# Bash tool calls, each its own process. A flock taken in one call is released
# the moment that call exits, so it cannot cover the edit -> lint -> commit
# window. `mkdir` is atomic and the directory outlives the process that made
# it. flock is still used, but only around the few-millisecond
# check-and-take critical section inside a single call (so two waiters cannot
# both break the same stale lock).
#
# Ownership is the ticket id, not a pid: the pid of a Bash tool call is dead
# before the next call starts, so it says nothing about whether the run is
# still alive. A holder that crashed is detected by age instead
# (WIKI_LOCK_STALE_SECS since the owner last acquired or refreshed). The same
# ticket re-acquiring is a refresh, which is what lets a resumed run continue
# and lets Step 4 prove it still owns the lock just before committing.
#
# The scoped commit is the second, independent layer: at acquire time the lock
# records a baseline of every path already dirty in WIKI_ROOT (another
# ticket's errata appends, a crashed run's leftovers). `commit` stages and
# commits only paths that are new or changed since that baseline, and passes
# them as an explicit pathspec, so nothing the run did not touch is swept in
# even if something else was already in the index.
#
# Subcommands (also usable as sourced functions wiki_lock_<subcommand>):
#   acquire --wiki-root R --ticket T [--log-file F]
#       0 held (WIKI_LOCK_STATUS=acquired|reacquired|stale-broken)
#       3 busy: another ticket holds it; waited WIKI_LOCK_WAIT_SECS this call.
#         Run acquire again — the overall wait is bounded across calls.
#       4 gave up: waited more than WIKI_LOCK_MAX_WAIT_SECS in total.
#   release --wiki-root R --ticket T
#       0 released or not held; 5 held by another ticket (left in place).
#   status --wiki-root R
#       0 always; prints WIKI_LOCK_HOLDER / WIKI_LOCK_AGE (empty when free).
#   commit --wiki-root R --ticket T --message M [--include P]...
#          [--include-with P Q]... [--exclude P]...
#       0 committed (WIKI_LOCK_COMMIT=<sha>), 6 nothing of this run's to
#       commit, 5 lock not held by T, 1 git failure.
#       --include P (a path relative to R) is committed too when it is dirty
#       and not yet in HEAD, even if it was already dirty at acquire time.
#       For a file whose content is fixed and owned by no ticket: the wiki
#       manifest, which wiki-bootstrap.sh writes before the lock is taken
#       (app-knowledge-in-wiki). Once committed it follows the normal rule.
#       --include-with P Q: P is committed when it is dirty and not yet in
#       HEAD, as with --include, and then Q is committed with it when Q is
#       dirty, also when Q is in HEAD and was dirty at acquire time. For a
#       generated file that must move with P: an ADR and decisions/index.md
#       (#1061). P in HEAD, or not dirty (an ignored file): neither is added.
#       --exclude P (a path relative to R, repeatable) is never staged or
#       committed: a path equal to P or under `P/` is dropped from the list
#       before `git add`, even when it is new or named by --include. The
#       match is an exact prefix compare in bash, so `core` leaves `core2/`
#       alone, and it works with literal pathspecs (no `:(exclude)`
#       pathspec); case is ignored. Each dropped path of this run is
#       printed as WIKI_LOCK_EXCLUDED=<path> (workspace-claude-md: `core/` is
#       left for a person). Fail closed: every path is normalized (`./`,
#       `//`) before the test; a name with a newline, tab or CR, an absolute
#       path or a `..` component is never staged (WIKI_LOCK_REFUSED=<%q
#       form>); and after `git add` the staged paths the commit names are
#       checked again: an excluded one is unstaged and the commit refused,
#       8 (WIKI_LOCK_STATUS=refused-excluded-staged).
#   2 usage error on any subcommand.
#   7 unsafe lock location (non-git wiki only): the private per-user base is
#     a symlink, not owned by the current user, or cannot be created.
#
# Lock location: `$WIKI_ROOT/.git/` for a git wiki. For a non-git wiki, a
# private per-user base — WIKI_LOCK_BASE_DIR, else
# `$XDG_RUNTIME_DIR/ticket-auto/wiki-lock`, else
# `$HOME/.cache/ticket-auto/wiki-lock` — created mode 700. It is never a shared
# TMPDIR path, where another local user could pre-plant the names. The guard
# and waiter files always sit next to the lock dir, in that same parent.
#
# Env: WIKI_LOCK_WAIT_SECS (per-call wait, default 90 — fits inside the Bash
# tool's default 2-minute timeout), WIKI_LOCK_POLL_SECS (default 15),
# WIKI_LOCK_MAX_WAIT_SECS (total wait across calls, default 3600),
# WIKI_LOCK_STALE_SECS (default 3600).
#
# Sourceable lib and standalone CLI. No `set -e` at file scope, so sourcing
# never changes the caller's error handling.

_wiki_lock_now() { date +%s; }

# _wiki_lock_git <root> <git args> — every git call of this file. The wiki's
# .git/config and hooks are writable by a worker, and a person's session runs
# this file too (wiki-note.sh): no file-monitor program (core.fsmonitor), no
# hook (core.hooksPath=/dev/null), no optional index lock, pathspecs taken
# literally, and every GIT_* variable but the author and committer identity
# removed, so the environment cannot point git at another repository, index
# or config. hash-object runs with --no-filters. Limit: a clean or process
# filter set in the wiki's config can still run during `status`; control-run
# scripts use control_git, which refuses that case (lib/control-git.sh).
_wiki_lock_git() {
  local root="${1}" v
  shift
  (
    for v in $(compgen -e); do
      case "$v" in
      GIT_AUTHOR_NAME | GIT_AUTHOR_EMAIL | GIT_AUTHOR_DATE | GIT_COMMITTER_NAME | GIT_COMMITTER_EMAIL | GIT_COMMITTER_DATE) ;;
      GIT_*) unset "$v" ;;
      esac
    done
    exec git -c core.fsmonitor=false -c core.hooksPath=/dev/null --no-optional-locks --literal-pathspecs -C "$root" "$@"
  )
}

_wiki_lock_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

_wiki_lock_refuse() {
  echo "wiki-lock: refusing lock base ${1}: ${2}" >&2
  return 7
}

# Private per-user base for the non-git fallback. Never a shared, predictable
# TMPDIR path: there, another local user could pre-create the lock dir (hold
# the lock forever) or plant symlinks at the guard/wait/owner names so our `>`
# writes clobber a file we can write. The base must be a real directory (not a
# symlink), owned by us, and is forced to mode 700; anything else is refused.
_wiki_lock_private_base() {
  local base="${WIKI_LOCK_BASE_DIR:-}"
  if [ -z "$base" ]; then
    if [ -n "${XDG_RUNTIME_DIR:-}" ]; then
      base="${XDG_RUNTIME_DIR}/ticket-auto/wiki-lock"
    elif [ -n "${HOME:-}" ]; then
      base="${HOME}/.cache/ticket-auto/wiki-lock"
    else
      _wiki_lock_refuse "(unset)" "neither XDG_RUNTIME_DIR nor HOME is set"
      return 7
    fi
  fi
  if [ -L "$base" ]; then
    _wiki_lock_refuse "$base" "it is a symlink"
    return 7
  fi
  if [ ! -e "$base" ]; then
    (umask 077 && mkdir -p -m 700 "$base") 2>/dev/null || {
      _wiki_lock_refuse "$base" "cannot create it"
      return 7
    }
  fi
  if [ -L "$base" ] || [ ! -d "$base" ]; then
    _wiki_lock_refuse "$base" "not a real directory"
    return 7
  fi
  local owner
  owner=$(stat -c %u "$base" 2>/dev/null || stat -f %u "$base" 2>/dev/null)
  if [ "$owner" != "$(id -u)" ]; then
    _wiki_lock_refuse "$base" "not owned by the current user (owner uid ${owner:-?})"
    return 7
  fi
  chmod 700 "$base" 2>/dev/null || {
    _wiki_lock_refuse "$base" "cannot set mode 700"
    return 7
  }
  echo "$base"
}

# Lock directory for a wiki root. Its guard (`<dir>.guard`) and waiter
# (`<dir>.wait.<ticket>`) files are siblings, so they always share its parent:
# .git when the wiki is a repo (the lock can never be staged), otherwise the
# private per-user base above. Returns 7 when that base is unsafe.
_wiki_lock_dir() {
  local root="${1}"
  if [ -d "$root/.git" ]; then
    echo "$root/.git/wiki-maintenance.lock.d"
  else
    local key base
    base=$(_wiki_lock_private_base) || return 7
    key=$(printf '%s' "$root" | cksum | cut -d' ' -f1)
    echo "${base}/wiki-maintenance-${key}.lock.d"
  fi
}

_wiki_lock_sanitize() { printf '%s' "${1}" | tr -c 'A-Za-z0-9._-' '_'; }

# Prints "<ticket> <epoch>" for the current holder, or nothing when free.
# A directory with no owner file yet (mid-acquire, or a crash between mkdir
# and the owner write) is aged by the directory's own mtime.
_wiki_lock_read_owner() {
  local dir="${1}"
  [ -d "$dir" ] || return 0
  if [ -s "$dir/owner" ]; then
    head -1 "$dir/owner"
  else
    local mt
    mt=$(stat -c %Y "$dir" 2>/dev/null || stat -f %m "$dir" 2>/dev/null || echo 0)
    echo "? $mt"
  fi
}

_wiki_lock_write_owner() {
  local dir="${1}" ticket="${2}"
  printf '%s %s\n' "$ticket" "$(_wiki_lock_now)" >"$dir/owner.tmp" &&
    mv -f "$dir/owner.tmp" "$dir/owner"
}

# _wiki_lock_norm <path>: prints the path with every leading `./` removed and
# each run of `/` collapsed to one. Returns 1 (prints nothing) for a path that
# is unsafe to name in a pathspec: empty, absolute, holding a `..` component,
# a newline, a tab or a carriage return. Fail closed: an unsafe path is never
# staged.
_wiki_lock_norm() {
  local p="${1}"
  case "$p" in
  '' | /* | *$'\n'* | *$'\t'* | *$'\r'*) return 1 ;;
  esac
  while [[ "$p" == *//* ]]; do p="${p//\/\///}"; done
  while [[ "$p" == ./* ]]; do p="${p#./}"; done
  p="${p%/}"
  case "/$p/" in */../* | //) return 1 ;; esac
  [ "$p" != . ] || return 1
  printf '%s' "$p"
}

# _wiki_lock_show <path>: one line, safe to print or log (`%q` form when the
# name holds a character outside a plain set).
_wiki_lock_show() {
  if [[ "${1}" =~ ^[A-Za-z0-9._/@+=,:\ -]*$ ]]; then
    printf '%s' "${1}"
  else
    printf '%q' "${1}"
  fi
}

# Emit "<hash>\t<path>" for every dirty path in the wiki repo (worktree or
# index differs from HEAD, plus untracked files). A deleted path hashes as
# "-". Silent (no output) when the root is not a git repo. A path that
# _wiki_lock_norm refuses (a newline or tab in the name would split this
# record into a forged second path) is emitted as "!\t<%q form>" instead and
# is never staged.
_wiki_lock_dirty_snapshot() {
  local root="${1}"
  [ -d "$root/.git" ] || return 0
  local entry path xy h skip_next=0
  while IFS= read -r -d '' entry; do
    if [ "$skip_next" = 1 ]; then
      skip_next=0
      continue
    fi
    xy="${entry:0:2}"
    path="${entry:3}"
    # Rename/copy entries carry the source path as the next NUL field.
    case "$xy" in R* | C*) skip_next=1 ;; esac
    if ! _wiki_lock_norm "$path" >/dev/null; then
      printf '!\t%q\n' "$path"
      continue
    fi
    if [ -e "$root/$path" ] || [ -L "$root/$path" ]; then
      h=$(_wiki_lock_git "$root" hash-object --no-filters -- "$path" 2>/dev/null || echo "?")
    else
      h="-"
    fi
    printf '%s\t%s\n' "$h" "$path"
  done < <(_wiki_lock_git "$root" status --porcelain=v1 -z --untracked-files=all 2>/dev/null)
}

# One check-and-take attempt. Caller holds the guard flock (when available).
# Prints acquired|reacquired|stale-broken:<prev>|busy:<holder>:<age>.
_wiki_lock_try() {
  local root="${1}" dir="${2}" ticket="${3}"
  local stale="${WIKI_LOCK_STALE_SECS:-3600}"
  if mkdir "$dir" 2>/dev/null; then
    _wiki_lock_write_owner "$dir" "$ticket"
    _wiki_lock_dirty_snapshot "$root" >"$dir/baseline"
    echo "acquired"
    return 0
  fi
  local owner holder ts age
  owner=$(_wiki_lock_read_owner "$dir")
  holder="${owner%% *}"
  ts="${owner##* }"
  case "$ts" in '' | *[!0-9]*) ts=0 ;; esac
  if [ "$holder" = "$ticket" ]; then
    # Refresh: keeps a long run from aging into "stale", and keeps the
    # original baseline so the commit still excludes pre-existing edits.
    _wiki_lock_write_owner "$dir" "$ticket"
    [ -f "$dir/baseline" ] || _wiki_lock_dirty_snapshot "$root" >"$dir/baseline"
    echo "reacquired"
    return 0
  fi
  age=$(($(_wiki_lock_now) - ts))
  if [ "$age" -gt "$stale" ]; then
    rm -rf "$dir"
    if mkdir "$dir" 2>/dev/null; then
      _wiki_lock_write_owner "$dir" "$ticket"
      _wiki_lock_dirty_snapshot "$root" >"$dir/baseline"
      echo "stale-broken:${holder}"
      return 0
    fi
  fi
  echo "busy:${holder}:${age}"
  return 1
}

# Run _wiki_lock_try under a short flock on a guard file next to the lock dir.
_wiki_lock_try_guarded() {
  local root="${1}" dir="${2}" ticket="${3}"
  if command -v flock >/dev/null 2>&1; then
    (
      flock -w 10 9 || {
        echo "busy:?:0"
        exit 1
      }
      _wiki_lock_try "$root" "$dir" "$ticket"
    ) 9>"${dir}.guard"
  else
    _wiki_lock_try "$root" "$dir" "$ticket"
  fi
}

_wiki_lock_log() {
  local log="${1}" msg="${2}"
  [ -n "$log" ] || return 0
  echo "$(_wiki_lock_iso)|${msg}" >>"$log" 2>/dev/null || true
}

_wiki_lock_parse_args() {
  _WL_ROOT="" _WL_TICKET="" _WL_LOG="${LOG_FILE:-${TAP_LOG:-}}" _WL_MSG=""
  _WL_INCLUDE=() _WL_EXCLUDE=() _WL_WITH_P=() _WL_WITH_Q=()
  while [ $# -gt 0 ]; do
    case "${1}" in
    --exclude)
      local _x
      _x=$(_wiki_lock_norm "${2:-}") || return 2
      _WL_EXCLUDE+=("$_x")
      shift 2 || return 2
      ;;
    --include-with)
      [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 2
      _WL_WITH_P+=("${2}")
      _WL_WITH_Q+=("${3}")
      shift 3 || return 2
      ;;
    --include)
      [ -n "${2:-}" ] || return 2
      _WL_INCLUDE+=("${2}")
      shift 2 || return 2
      ;;
    --wiki-root)
      _WL_ROOT="${2:-}"
      shift 2 || return 2
      ;;
    --ticket)
      _WL_TICKET="${2:-}"
      shift 2 || return 2
      ;;
    --log-file)
      _WL_LOG="${2:-}"
      shift 2 || return 2
      ;;
    --message)
      _WL_MSG="${2:-}"
      shift 2 || return 2
      ;;
    *)
      echo "wiki-lock: unknown argument: ${1}" >&2
      return 2
      ;;
    esac
  done
  if [ -z "$_WL_ROOT" ] || [ ! -d "$_WL_ROOT" ]; then
    echo "wiki-lock: --wiki-root must name an existing directory" >&2
    return 2
  fi
  return 0
}

_wiki_lock_require_ticket() {
  if [ -z "$_WL_TICKET" ]; then
    echo "wiki-lock: --ticket is required" >&2
    return 2
  fi
  _WL_TICKET=$(_wiki_lock_sanitize "$_WL_TICKET")
}

wiki_lock_acquire() {
  _wiki_lock_parse_args "$@" || return 2
  _wiki_lock_require_ticket || return 2
  local root="$_WL_ROOT" ticket="$_WL_TICKET" log="$_WL_LOG"
  local dir wait_file res
  dir=$(_wiki_lock_dir "$root") || return 7
  wait_file="${dir}.wait.${ticket}"
  local wait="${WIKI_LOCK_WAIT_SECS:-90}" poll="${WIKI_LOCK_POLL_SECS:-15}"
  local max_wait="${WIKI_LOCK_MAX_WAIT_SECS:-3600}"
  local deadline=$(($(_wiki_lock_now) + wait))
  while :; do
    if res=$(_wiki_lock_try_guarded "$root" "$dir" "$ticket"); then
      rm -f "$wait_file"
      case "$res" in
      stale-broken:*)
        _wiki_lock_log "$log" "META|wiki-lock|warn|broke stale WIKI_ROOT lock held by ${res#stale-broken:}"
        echo "WIKI_LOCK_STATUS=stale-broken"
        echo "WIKI_LOCK_PREVIOUS_HOLDER=${res#stale-broken:}"
        ;;
      *) echo "WIKI_LOCK_STATUS=${res}" ;;
      esac
      echo "WIKI_LOCK_DIR=${dir}"
      return 0
    fi
    local rest="${res#busy:}" holder age now first
    holder="${rest%%:*}"
    age="${rest##*:}"
    now=$(_wiki_lock_now)
    if [ ! -f "$wait_file" ]; then
      echo "$now" >"$wait_file"
      _wiki_lock_log "$log" "META|wiki-contention|warn|WIKI_ROOT lock held by ${holder} (age ${age}s); waiting"
    fi
    first=$(head -1 "$wait_file" 2>/dev/null)
    case "$first" in '' | *[!0-9]*) first=$now ;; esac
    if [ $((now - first)) -ge "$max_wait" ]; then
      rm -f "$wait_file"
      _wiki_lock_log "$log" "META|wiki-contention|fail|gave up after $((now - first))s waiting on WIKI_ROOT lock held by ${holder}"
      echo "WIKI_LOCK_STATUS=gave-up"
      echo "WIKI_LOCK_HOLDER=${holder}"
      return 4
    fi
    if [ "$now" -ge "$deadline" ]; then
      echo "WIKI_LOCK_STATUS=busy"
      echo "WIKI_LOCK_HOLDER=${holder}"
      echo "WIKI_LOCK_WAITED=$((now - first))"
      return 3
    fi
    sleep "$poll"
  done
}

wiki_lock_release() {
  _wiki_lock_parse_args "$@" || return 2
  _wiki_lock_require_ticket || return 2
  local root="$_WL_ROOT" ticket="$_WL_TICKET" dir rc=0
  dir=$(_wiki_lock_dir "$root") || return 7
  rm -f "${dir}.wait.${ticket}"
  _release_inner() {
    local owner holder
    owner=$(_wiki_lock_read_owner "$dir")
    if [ -z "$owner" ]; then
      echo "WIKI_LOCK_STATUS=not-held"
      return 0
    fi
    holder="${owner%% *}"
    if [ "$holder" != "$ticket" ]; then
      echo "WIKI_LOCK_STATUS=held-by-other"
      echo "WIKI_LOCK_HOLDER=${holder}"
      return 5
    fi
    rm -rf "$dir"
    echo "WIKI_LOCK_STATUS=released"
    return 0
  }
  if command -v flock >/dev/null 2>&1 && [ -d "$(dirname "$dir")" ]; then
    (
      flock -w 10 9 || exit 1
      _release_inner
    ) 9>"${dir}.guard" || rc=$?
  else
    _release_inner || rc=$?
  fi
  return "$rc"
}

wiki_lock_status() {
  _wiki_lock_parse_args "$@" || return 2
  local dir owner
  dir=$(_wiki_lock_dir "$_WL_ROOT") || return 7
  owner=$(_wiki_lock_read_owner "$dir")
  if [ -z "$owner" ]; then
    echo "WIKI_LOCK_HOLDER="
    echo "WIKI_LOCK_AGE="
  else
    local ts="${owner##* }"
    case "$ts" in '' | *[!0-9]*) ts=0 ;; esac
    echo "WIKI_LOCK_HOLDER=${owner%% *}"
    echo "WIKI_LOCK_AGE=$(($(_wiki_lock_now) - ts))"
  fi
  return 0
}

# _wiki_lock_excluded <path>: 0 when the path equals an --exclude value or
# lies under it (case ignored).
_wiki_lock_excluded() {
  local p="${1,,}" x
  for x in "${_WL_EXCLUDE[@]}"; do
    x="${x,,}"
    if [ "$p" = "$x" ] || [ "${p:0:$((${#x} + 1))}" = "$x/" ]; then return 0; fi
  done
  return 1
}

# _wiki_lock_listed <value> [item]...: 0 when value is one of the items.
_wiki_lock_listed() {
  local want="${1}" x
  shift
  for x in "$@"; do
    if [ "$x" = "$want" ]; then return 0; fi
  done
  return 1
}

wiki_lock_commit() {
  _wiki_lock_parse_args "$@" || return 2
  _wiki_lock_require_ticket || return 2
  local root="$_WL_ROOT" ticket="$_WL_TICKET" msg="$_WL_MSG"
  if [ -z "$msg" ]; then
    echo "wiki-lock: --message is required" >&2
    return 2
  fi
  if [ ! -d "$root/.git" ]; then
    echo "wiki-lock: $root is not a git repo root" >&2
    return 2
  fi
  local dir owner
  dir=$(_wiki_lock_dir "$root") || return 7
  owner=$(_wiki_lock_read_owner "$dir")
  if [ "${owner%% *}" != "$ticket" ]; then
    echo "WIKI_LOCK_STATUS=not-owner"
    echo "WIKI_LOCK_HOLDER=${owner%% *}"
    return 5
  fi
  # Paths that are dirty now and either were clean at acquire time or have
  # changed since. Pre-existing, untouched edits stay out of this commit.
  local -a paths=() dirty=()
  local h path base
  while IFS=$'\t' read -r h path; do
    [ -n "$path" ] || continue
    if [ "$h" = "!" ]; then
      printf 'WIKI_LOCK_REFUSED=%s\n' "$path"
      continue
    fi
    dirty+=("$path")
    base=$(awk -F'\t' -v p="$path" '$2 == p { print $1; exit }' "$dir/baseline" 2>/dev/null)
    if [ -z "$base" ] || [ "$base" != "$h" ]; then
      paths+=("$path")
    fi
  done < <(_wiki_lock_dirty_snapshot "$root")
  # --include: dirty, not yet in HEAD, not already listed.
  local inc p listed
  for inc in "${_WL_INCLUDE[@]}"; do
    [ -n "$inc" ] || continue
    listed=0
    for p in "${paths[@]}"; do
      if [ "$p" = "$inc" ]; then listed=1; fi
    done
    [ "$listed" = 0 ] || continue
    [ -e "$root/$inc" ] || continue
    if _wiki_lock_git "$root" cat-file -e "HEAD:$inc" 2>/dev/null; then
      continue
    fi
    paths+=("$inc")
  done
  # --include-with P Q: P dirty and not yet in HEAD, then Q when dirty.
  local i
  for i in "${!_WL_WITH_P[@]}"; do
    _wiki_lock_listed "${_WL_WITH_P[$i]}" "${dirty[@]}" || continue
    if _wiki_lock_git "$root" cat-file -e "HEAD:${_WL_WITH_P[$i]}" 2>/dev/null; then
      continue
    fi
    for p in "${_WL_WITH_P[$i]}" "${_WL_WITH_Q[$i]}"; do
      _wiki_lock_listed "$p" "${dirty[@]}" || continue
      _wiki_lock_listed "$p" "${paths[@]}" || paths+=("$p")
    done
  done
  # Normalize every path (`./`, `//`) and drop an unsafe one, then
  # --exclude: drop P and everything under P/ (exact prefix, no glob, case
  # ignored so `Core/` on a case-insensitive file system is dropped too).
  if [ "${#paths[@]}" -gt 0 ]; then
    local -a kept=()
    local np
    for p in "${paths[@]}"; do
      if ! np=$(_wiki_lock_norm "$p"); then
        printf 'WIKI_LOCK_REFUSED=%s\n' "$(_wiki_lock_show "$p")"
        continue
      fi
      if _wiki_lock_excluded "$np"; then
        printf 'WIKI_LOCK_EXCLUDED=%s\n' "$(_wiki_lock_show "$np")"
      else
        kept+=("$np")
      fi
    done
    paths=("${kept[@]}")
  fi
  if [ "${#paths[@]}" -eq 0 ]; then
    echo "WIKI_LOCK_STATUS=nothing-to-commit"
    return 6
  fi
  # Literal pathspecs: a wiki filename containing glob characters must name
  # exactly that file, never a pattern matching someone else's.
  _wiki_lock_git "$root" add -A -- "${paths[@]}" || return 1
  # Last check, on what git itself resolved: no staged path the commit's
  # pathspecs name may be excluded. Any hit is unstaged and the commit is
  # refused (rc 8), whatever let it through.
  if [ "${#_WL_EXCLUDE[@]}" -gt 0 ]; then
    local -a staged_bad=()
    local sp
    while IFS= read -r -d '' sp; do
      if _wiki_lock_excluded "$sp"; then staged_bad+=("$sp"); fi
    done < <(_wiki_lock_git "$root" diff --cached --name-only -z -- "${paths[@]}" 2>/dev/null)
    if [ "${#staged_bad[@]}" -gt 0 ]; then
      _wiki_lock_git "$root" reset -q -- "${staged_bad[@]}" >/dev/null 2>&1 || true
      for sp in "${staged_bad[@]}"; do
        printf 'WIKI_LOCK_EXCLUDED=%s\n' "$(_wiki_lock_show "$sp")"
      done
      echo "WIKI_LOCK_STATUS=refused-excluded-staged"
      return 8
    fi
  fi
  if _wiki_lock_git "$root" diff --cached --quiet -- "${paths[@]}"; then
    echo "WIKI_LOCK_STATUS=nothing-to-commit"
    return 6
  fi
  _wiki_lock_git "$root" commit -q -m "$msg" -- "${paths[@]}" || return 1
  echo "WIKI_LOCK_STATUS=committed"
  echo "WIKI_LOCK_COMMIT=$(_wiki_lock_git "$root" rev-parse HEAD)"
  printf 'WIKI_LOCK_PATH=%s\n' "${paths[@]}"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  _sub="${1:-}"
  shift || true
  case "$_sub" in
  acquire) wiki_lock_acquire "$@" ;;
  release) wiki_lock_release "$@" ;;
  status) wiki_lock_status "$@" ;;
  commit) wiki_lock_commit "$@" ;;
  *)
    echo "usage: wiki-lock.sh acquire|release|status|commit --wiki-root <dir> [--ticket <id>] [--log-file <f>] [--message <m>] [--include <path>] [--include-with <path> <path>] [--exclude <path>]" >&2
    exit 2
    ;;
  esac
  exit $?
fi
