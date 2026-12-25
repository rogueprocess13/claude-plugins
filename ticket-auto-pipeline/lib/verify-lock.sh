#!/usr/bin/env bash
# verify-lock.sh — single-flight flock-based mutex around ticket-verify's
# local app stack. Sourceable bash library. Does NOT set -euo pipefail
# (caller controls error handling — mirrors lib/worktree.sh's convention).
#
# Why this exists: the local dev stack (see tickets/env-start.sh in the
# CONSUMING workspace, not this repo) hardcodes ports — gateway:8080,
# bom:8081, credit-report:8082, bridge-endpoint:8085, debt-collection:8088,
# gateway-fe:9000. Two verify runs' app stacks up at once means two sets of
# JVMs racing on those same ports, plus shared memory/disk/CPU. Full
# per-run port namespacing is a much bigger, riskier change than warranted
# right now, so this instead serializes: only one verify's app stack is
# ever up at a time, and a concurrent request queues/waits its turn.
#
# Why not a plain `exec N>lockfile; flock N`: ticket-verify's SKILL.md runs
# as a sequence of independently-invoked bash blocks over the life of one
# verify session — a new process per Bash-tool call, not one continuous
# shell — so a flock held via `exec` in one invocation releases the instant
# that invocation's process exits, before the next step even starts. The
# lock is instead held by a small detached companion process (mirrors
# spawn-helper.sh's spawn_watchdog_start: `( ... ) & disown`, a stop-file
# for cooperative shutdown, and a bounded max-hold time as the crash
# backstop instead of an unbounded `sleep infinity`) — spawned at acquire
# time, released at release time. Because the flock is tied to that
# process's own open file descriptor, the kernel drops it the instant the
# process exits for *any* reason — including a crash or a killed agent —
# so a stale lock never needs a staleness check: a dead holder is, by
# definition, an unlocked lockfile. The bounded max-hold time
# (VERIFY_LOCK_MAX_HOLD_SECS, default 1h) is a second, independent
# backstop for the case release is never called at all (e.g. the calling
# agent itself is killed) — the holder self-terminates well past the
# documented 30-minute verify phase timeout instead of holding the lock
# forever.
#
# Path/timeouts: VERIFY_LOCK_FILE, VERIFY_LOCK_TIMEOUT_SECS and
# VERIFY_LOCK_MAX_HOLD_SECS come from config.sh.
#
# Where the lock lives (GitHub #624): per user, not host-wide. With
# VERIFY_LOCK_FILE unset the lock is <ticket_tmp_dir>/ticket-verify.lock,
# inside the private 0700 scratch dir from ticket-tmp.sh. The contenders are
# the verify runs one fleet starts, and fleetd spawns every worker under its
# own uid, so they all resolve the same dir. A host-wide /tmp lock never
# coordinated two uids anyway: `kill -0` on another user's holder pid fails
# (EPERM, read as "dead"), `exec 9>` on their 0644 lockfile fails, and the
# sticky bit stops `rm` of their sidecars. It only let another local user
# pre-create the lock and block every VERIFY, or forge the holder info. A
# second uid's stack still cannot start silently: its ports are taken.
#
# Two users (two-user-split P4): with TICKET_TMP_OWNER_UID and
# TICKET_TMP_GROUP_GID set the scratch dir is control's shared 3770 folder,
# accepted under ticket-tmp.sh's named rule and only as exactly that folder.
# The lock files are still each caller's own 0600 files.
#
# A VERIFY_LOCK_FILE override is used only when its directory is a real
# directory we own with no group/other write bit, and when the lock and its
# .holder/.info/.stop sidecars are, if present, regular files we own with no
# group/other write bit. Anything else (a symlink, a foreign owner, a loose
# mode) is refused: acquire fails, release does nothing, status reports held.
#
# Usage:
#   source lib/verify-lock.sh
#   verify_lock_acquire "CRE-123" || exit 1   # blocks (polling) up to the timeout
#   ...                                        # start stack, run checks
#   verify_lock_release "CRE-123"              # idempotent — call on every exit path
#   verify_lock_held_by "CRE-123"              # exit 0 iff a live holder holds it for CRE-123
#   verify_lock_cancel_wait                    # from a signal trap: stop this shell's queued acquire
#
# Same-ticket takeover (#626): the lock is owned per acquire call (the
# token file names that call's holder pid), but a resumed run for the same
# ticket is a new process. Without help it would wait on its own orphaned
# holder — left alive by a crashed agent — for up to the max-hold time,
# longer than its own acquire timeout. So acquire also records the OWNER:
# the process that stays alive exactly as long as the ticket-verify
# invocation that took the lock (see _verify_lock_owner_pid). A live holder
# for THIS ticket whose owner is provably dead is stopped through its stop
# file and the lock acquired fresh. A same-ticket holder whose owner is
# alive, or whose owner is unknown (an info file written before owners
# were recorded), is NOT taken over: a still-live earlier invocation (a
# zombie VERIFY) may be serving the worktree Step 1.6a4 would reset, so
# acquire waits as before and says so (stderr plus a
# META|verify-lock-self-wait line when TAP_LOG is set). A live holder for
# any other ticket is never signalled — that caller waits as before.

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
    wz_append() { _wz_absent "$1" && printf '%s\n' "$2" >>"$1"; }
  fi
  unset _wz_dir
fi
# <<< worker-zone loader

# shellcheck source=ticket-tmp.sh
source "$(dirname "${BASH_SOURCE[0]:-.}")/ticket-tmp.sh" 2>/dev/null ||
  source "${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}/ticket-tmp.sh" 2>/dev/null || true

# _verify_lock_trusted <lockfile> — 0 when the lock's directory and every
# lock file that exists may be used (see the header). Prints why on refusal.
_verify_lock_trusted() {
  local lf="$1" d m f named=0
  d=$(dirname "$lf")
  # Two users (two-user-split P4): the scratch directory is control's, in
  # the shared group, mode 3770, and ticket-tmp.sh has the one rule for it.
  # That directory, and no other that is not ours, holds the lock then; the
  # lock files in it are still the caller's own, made with umask 077.
  if _ticket_tmp_named && [ "$d" = "${TICKET_TMP_DIR:-}" ] &&
    [ "$(_ticket_tmp_named_dir 2>/dev/null)" = "$d" ]; then
    named=1
  fi
  if [ "$named" != 1 ]; then
    if [ -L "$d" ] || [ ! -d "$d" ] || [ ! -O "$d" ]; then
      echo "verify-lock: refusing lock dir $d (symlink, missing, or not ours)" >&2
      return 1
    fi
    m=$(_ticket_tmp_mode "$d")
    if [[ ! "$m" =~ ^[0-7]+$ ]] || (((8#$m & 8#022) != 0)); then
      echo "verify-lock: refusing lock dir $d (mode ${m:-?}, group/other writable)" >&2
      return 1
    fi
  fi
  for f in "$lf" "$lf.holder" "$lf.info" "$lf.stop"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    if ! ticket_tmp_trusted "$f"; then
      echo "verify-lock: refusing $f (symlink, not a regular file, not ours, or group/other writable)" >&2
      return 1
    fi
  done
}

# Prints the lock path, or returns 1 (nothing printed) when it is refused.
_verify_lock_file() {
  local lf="${VERIFY_LOCK_FILE:-}" d
  if ! declare -f ticket_tmp_trusted >/dev/null 2>&1; then
    echo "verify-lock: ticket-tmp.sh not found beside verify-lock.sh" >&2
    return 1
  fi
  if [ -z "$lf" ]; then
    d=$(ticket_tmp_dir) || return 1
    lf="$d/ticket-verify.lock"
  else
    mkdir -p -m 700 "$(dirname "$lf")" 2>/dev/null || true
  fi
  _verify_lock_trusted "$lf" || return 1
  printf '%s\n' "$lf"
}
_verify_lock_token_file() { echo "$(_verify_lock_file).holder"; }
_verify_lock_info_file() { echo "$(_verify_lock_file).info"; }
_verify_lock_stop_file() { echo "$(_verify_lock_file).stop"; }

# _verify_lock_start_ticks <pid>
# Start time of a live pid (field 22 of /proc/PID/stat, read after the
# last ')' so a comm with spaces cannot shift it); empty when unknown.
_verify_lock_start_ticks() {
  local s
  s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0
  s=${s##*) }
  # shellcheck disable=SC2086
  set -- $s
  echo "${20:-}"
}

# _verify_lock_owner_pid
# The pid that is alive exactly while this ticket-verify invocation is:
#   1. VERIFY_LOCK_OWNER_PID, an explicit caller override;
#   2. FLEET_WORKER_PID — fleetd's `claude -p` phase worker, one process
#      per VERIFY attempt, already the liveness anchor of spawn-helper's
#      watchdog;
#   3. the nearest `claude` ancestor of this shell — the agent session
#      whose Bash tool runs each SKILL.md block. `$$` itself is useless:
#      every Bash tool call is a new, short-lived shell.
# Prints nothing when none is found (e.g. a plain terminal): the owner is
# then unknown and a later same-ticket acquire never takes over from it.
_verify_lock_owner_pid() {
  if [ -n "${VERIFY_LOCK_OWNER_PID:-}" ]; then
    echo "$VERIFY_LOCK_OWNER_PID"
    return 0
  fi
  if [ -n "${FLEET_WORKER_PID:-}" ]; then
    echo "$FLEET_WORKER_PID"
    return 0
  fi
  local p="$BASHPID" i=0 st
  while [ "$i" -lt 16 ] && [ "${p:-0}" -gt 1 ] 2>/dev/null; do
    if [ "$(cat "/proc/$p/comm" 2>/dev/null)" = "claude" ]; then
      echo "$p"
      return 0
    fi
    st=$(cat "/proc/$p/stat" 2>/dev/null) || return 0
    st=${st##*) }
    # shellcheck disable=SC2086
    set -- $st
    p="${2:-0}"
    i=$((i + 1))
  done
  return 0
}

# _verify_lock_owner_state
# Liveness of the current holder's recorded owner: prints dead, alive or
# unknown (no owner recorded, or not a pid). A recorded start time that no
# longer matches means the pid was reused, so the owner is dead.
_verify_lock_owner_state() {
  local info owner start cur
  info=$(_verify_lock_info_file)
  owner=$(sed -n 's/^owner_pid=//p' "$info" 2>/dev/null | head -n 1)
  start=$(sed -n 's/^owner_start=//p' "$info" 2>/dev/null | head -n 1)
  case "$owner" in
  '' | *[!0-9]*)
    echo unknown
    return 0
    ;;
  esac
  if ! kill -0 "$owner" 2>/dev/null && ! ps -p "$owner" >/dev/null 2>&1; then
    echo dead
    return 0
  fi
  cur=$(_verify_lock_start_ticks "$owner")
  if [ -n "$start" ] && [ -n "$cur" ] && [ "$start" != "$cur" ]; then
    echo dead
    return 0
  fi
  echo alive
}

# verify_lock_acquire <TICKET_ID> [timeout_secs]
# Blocks (polling once a second) until the lock is acquired or
# <timeout_secs> (default VERIFY_LOCK_TIMEOUT_SECS) elapses.
# Exit 0 acquired, 1 timed out or failed — prints a clear diagnostic
# naming the current holder (when known) rather than hanging forever.
verify_lock_acquire() {
  local ticket_id="${1:-unknown}"
  local timeout="${2:-${VERIFY_LOCK_TIMEOUT_SECS:-2400}}"
  local max_hold="${VERIFY_LOCK_MAX_HOLD_SECS:-3600}"
  local lockfile token_file info_file stop_file
  lockfile=$(_verify_lock_file) || return 1
  token_file=$(_verify_lock_token_file)
  info_file=$(_verify_lock_info_file)
  stop_file=$(_verify_lock_stop_file)

  if ! command -v flock >/dev/null 2>&1; then
    echo "verify-lock: 'flock' is not available on this host — cannot serialize the app stack. Install util-linux (Linux) or a flock equivalent." >&2
    return 1
  fi

  mkdir -p "$(dirname "$lockfile")" 2>/dev/null || true
  _verify_lock_stop_same_ticket "$ticket_id"
  local owner_pid owner_start=""
  owner_pid=$(_verify_lock_owner_pid)
  [ -n "$owner_pid" ] && owner_start=$(_verify_lock_start_ticks "$owner_pid")
  # Clear leftover bookkeeping ONLY when the pid it names is no longer
  # alive. This must never touch a live holder's files: two acquirers can
  # race here (one holding the flock, another about to wait on it), and
  # blindly rm-ing on every call would erase the live holder's own
  # token/info — leaving verify_lock_release with nothing to signal even
  # though that holder's fd (and the flock) is still very much open. A
  # stale file (pid dead, or corrupt/unreadable) is a genuine leftover
  # from a holder that exited before its own cleanup ran and is safe to
  # clear.
  if [ -f "$token_file" ]; then
    local _prev_pid
    _prev_pid=$(cat "$token_file" 2>/dev/null || true)
    if [ -z "$_prev_pid" ] || ! kill -0 "$_prev_pid" 2>/dev/null; then
      rm -f "$token_file" "$info_file" "$stop_file" 2>/dev/null || true
    fi
  else
    rm -f "$info_file" "$stop_file" 2>/dev/null || true
  fi

  (
    set +e
    umask 077
    exec 9>"$lockfile"
    if ! flock -w "$timeout" 9; then
      exit 1
    fi
    # Winning the flock makes this process the sole legitimate holder, so
    # any stop_file already sitting here is necessarily stale — leftover
    # from a previous holder that was killed before it could reach its own
    # cleanup (SIGKILL closes fd 9 and drops the flock instantly, but skips
    # every line after it, including the final `rm -f` below). Without
    # this, a freshly-won lock could see a dead holder's old stop_file on
    # its very first poll tick and immediately, spuriously, release itself.
    rm -f "$stop_file" 2>/dev/null || true
    echo "$BASHPID" >"$token_file"
    {
      printf 'ticket=%s\n' "$ticket_id"
      printf 'acquired_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      printf 'pid=%s\n' "$BASHPID"
      printf 'owner_pid=%s\n' "$owner_pid"
      printf 'owner_start=%s\n' "$owner_start"
    } >"$info_file"
    # 0.5s ticks (not 1s): halves worst-case latency between
    # verify_lock_release touching the stop file and this loop noticing it.
    # Also exits if the lockfile's own directory disappears (mirrors
    # spawn-helper.sh's spawn_watchdog_start "workspace removed" exit
    # condition) — otherwise a removed REPOS_ROOT, or a test fixture's
    # `rm -rf`, leaves this process polling a path that can never exist
    # again until the bounded max-hold backstop finally catches it.
    local _lockdir
    _lockdir=$(dirname "$lockfile")
    local _ticks=0
    local _max_ticks=$((max_hold * 2))
    while true; do
      sleep 0.5
      [ -f "$stop_file" ] && break
      [ -d "$_lockdir" ] || break
      _ticks=$((_ticks + 1))
      [ "$_ticks" -ge "$_max_ticks" ] && break
    done
    rm -f "$token_file" "$info_file" "$stop_file" 2>/dev/null || true
  ) >/dev/null 2>&1 &
  local holder_bg_pid=$!
  disown 2>/dev/null || true
  _VERIFY_LOCK_WAITER_PID=$holder_bg_pid

  local waited=0
  local grace=5
  while true; do
    # Must match on content, not mere existence: a still-live *previous*
    # holder's token file can legitimately be sitting right there while
    # this attempt is still waiting its turn (we deliberately never touch
    # a live holder's bookkeeping above) — only a token file naming *this*
    # attempt's own holder pid means this specific call won the lock.
    if [ -f "$token_file" ] && [ "$(cat "$token_file" 2>/dev/null)" = "$holder_bg_pid" ]; then
      _VERIFY_LOCK_WAITER_PID=""
      return 0
    fi
    if ! kill -0 "$holder_bg_pid" 2>/dev/null; then
      # Holder exited without ever acquiring — flock itself gave up.
      break
    fi
    sleep 1
    waited=$((waited + 1))
    [ "$waited" -ge "$((timeout + grace))" ] && break
  done

  local holder_info=""
  [ -f "$info_file" ] && holder_info=" — currently held by: $(tr '\n' ' ' <"$info_file" 2>/dev/null)"
  echo "verify-lock: timed out after ${timeout}s waiting for the ticket-verify lock ($lockfile) for ticket ${ticket_id}${holder_info}. Another verify run is using the local app stack — retry later, or investigate a stuck holder (only remove ${lockfile}.holder/.info/.stop after confirming that pid is actually gone)." >&2
  return 1
}

# verify_lock_cancel_wait
# For a caller that is interrupted inside verify_lock_acquire: stops the
# detached process that call started, so it cannot take the lock later with
# nobody left to use or release it. Only that one process (and its flock
# child) is signalled; a no-op once the acquire returned 0, and when no
# acquire ran in this shell. Always returns 0.
_VERIFY_LOCK_WAITER_PID=""
verify_lock_cancel_wait() {
  local pid="$_VERIFY_LOCK_WAITER_PID"
  _VERIFY_LOCK_WAITER_PID=""
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 0
  pkill -TERM -P "$pid" 2>/dev/null || true
  kill -TERM "$pid" 2>/dev/null || true
  return 0
}

# _verify_lock_holder_ticket
# Prints the ticket id of the LIVE holder (token pid alive, info file's
# ticket= line), nothing otherwise. Read-only.
_verify_lock_holder_ticket() {
  local pid
  pid=$(cat "$(_verify_lock_token_file)" 2>/dev/null || true)
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 0
  sed -n 's/^ticket=//p' "$(_verify_lock_info_file)" 2>/dev/null | head -n 1
}

# verify_lock_held_by <TICKET_ID>
# Exit 0 iff the lock is held by a live holder for exactly <TICKET_ID>,
# 1 otherwise (free, stale, unreadable, or another ticket). Read-only.
verify_lock_held_by() {
  local want="${1:-}" got
  [ -n "$want" ] || return 1
  got=$(_verify_lock_holder_ticket)
  [ "$got" = "$want" ]
}

# _verify_lock_stop_same_ticket <TICKET_ID>
# The takeover half of acquire: when a live holder holds the lock for this
# same ticket AND its owner is dead, ask it to stop and wait (bounded,
# ~6s) for it to exit so the flock frees. A no-op for a free lock or
# another ticket's holder — those files are never touched. A same-ticket
# holder with a live or unknown owner is left alone too: only a self-wait
# line is written, and acquire waits as for any other holder. Like release(), it snapshots the holder
# pid first and only touches the stop file while the token still names
# that pid, so a different holder that wins in between is left alone (the
# re-check narrows, though cannot fully close, that window — the same
# residual as release()). If the holder does not exit in time, the normal
# acquire path below simply waits on the flock as it always has.
_verify_lock_stop_same_ticket() {
  local ticket_id="$1" token_file stop_file old
  token_file=$(_verify_lock_token_file)
  stop_file=$(_verify_lock_stop_file)
  verify_lock_held_by "$ticket_id" || return 0
  old=$(cat "$token_file" 2>/dev/null || true)
  [ -n "$old" ] || return 0
  local owner_state
  owner_state=$(_verify_lock_owner_state)
  if [ "$owner_state" != "dead" ]; then
    local msg="a live same-ticket holder exists for ${ticket_id} (holder pid ${old}, owner ${owner_state}) — not taking it over; waiting"
    echo "verify-lock: ${msg}." >&2
    local plog="${TAP_LOG:-${LOG_FILE:-}}"
    [ -n "$plog" ] && [ -f "$plog" ] &&
      wz_append "$plog" "$(date -u +%Y-%m-%dT%H:%M:%SZ)|META|verify-lock-self-wait|warn|$msg"
    return 0
  fi
  [ "$(cat "$token_file" 2>/dev/null || true)" = "$old" ] || return 0
  echo "verify-lock: ${ticket_id} already holds the lock (pid ${old}) and its owner is dead — taking over the orphaned holder." >&2
  touch "$stop_file" 2>/dev/null || true
  local _ticks=0
  # Done once the holder has cleared its own token (its last act before
  # exiting and dropping the flock) or is gone; flock -w covers the rest.
  while [ "$_ticks" -lt 12 ] && kill -0 "$old" 2>/dev/null &&
    [ "$(cat "$token_file" 2>/dev/null || true)" = "$old" ]; do
    sleep 0.5
    _ticks=$((_ticks + 1))
  done
  return 0
}

# verify_lock_release [TICKET_ID]
# Signals the detached holder to stop (cooperative — touches the stop
# file) and waits briefly for it to exit, so the lock is free for the next
# waiter promptly rather than only after its next poll tick. Idempotent —
# safe to call when no lock is held, and never fails the caller: release
# is cleanup, not a correctness gate, so it always returns 0.
# verify_lock_release <TICKET_ID> is a no-op while a live holder holds the
# lock for another ticket, see the check below.
#
# Identity-safe by construction: this function can only ever have one
# holder in mind — whichever pid token_file names the instant this call
# starts, snapshotted BEFORE stop_file is even touched. From then on it
# only ever acts on token_file/info_file/stop_file while their content
# still matches that exact snapshot. This matters because release() can
# legitimately overlap with a brand-new holder winning the lock: the
# instant our holder notices stop_file and exits, its fd 9 closes, the
# kernel drops the flock, and a completely different, already-waiting
# acquirer can win and write ITS OWN token/info within milliseconds — long
# before this loop's next 0.5s poll tick. An existence-only check
# ("does token_file exist?") can't tell that apart from our own holder
# simply taking a moment to notice — so it would keep waiting, then
# eventually force-delete on timeout, destroying the new holder's live
# bookkeeping and leaking the lock (from the new holder's own
# now-signal-less perspective) for up to VERIFY_LOCK_MAX_HOLD_SECS.
verify_lock_release() {
  local lockfile token_file info_file stop_file
  lockfile=$(_verify_lock_file) || return 0 # refused: not ours to signal
  token_file=$(_verify_lock_token_file)
  info_file=$(_verify_lock_info_file)
  stop_file=$(_verify_lock_stop_file)

  # Snapshot identity before touching anything.
  local _my_token
  _my_token=$(cat "$token_file" 2>/dev/null || true)

  if [ -z "$_my_token" ]; then
    # No live holder recorded — nothing to signal. A leftover info/stop
    # file with no token is definitionally stale.
    rm -f "$info_file" "$stop_file" 2>/dev/null || true
    return 0
  fi

  # A run that never took the lock releases nothing (ticket-verify Step 5
  # calls this in every run): with a ticket id given, a live holder that
  # records another ticket is another run's and is left alone. Only that
  # is a no-op. With no id, or when the holder's ticket cannot be read, the
  # holder is released as before: who started a holder is not known from
  # the caller's process, and a lock nobody can release is held for
  # VERIFY_LOCK_MAX_HOLD_SECS.
  if [ -n "${1:-}" ]; then
    local _held_for
    _held_for=$(_verify_lock_holder_ticket)
    if [ -n "$_held_for" ] && [ "$_held_for" != "$1" ]; then
      return 0
    fi
  fi

  (umask 077 && touch "$stop_file") 2>/dev/null || true

  # 0.5s ticks for ~6s total — matches the holder's own 0.5s poll tick
  # (see verify_lock_acquire). Bail out the instant token_file's content
  # no longer matches our snapshot: either our own holder already cleaned
  # up after itself (content now empty — the common, fast case), or a
  # brand-new holder has already won the lock and written its own token
  # (the race this function exists to guard against). Either way, this
  # call's job ends the moment that's true — it must never act on a
  # token/info/stop set that isn't provably still "our" holder's.
  local _ticks=0
  while [ "$_ticks" -lt 12 ]; do
    local _cur
    _cur=$(cat "$token_file" 2>/dev/null || true)
    [ "$_cur" = "$_my_token" ] || return 0
    sleep 0.5
    _ticks=$((_ticks + 1))
  done

  # Still seeing our own token after the full wait — the holder is
  # unusually slow to notice stop_file (scheduler contention), but nothing
  # else has claimed the lock in the meantime. Re-check immediately before
  # deleting (narrows, though does not fully eliminate, the gap between
  # this check and the rm below) and only clean up if it still matches.
  local _final
  _final=$(cat "$token_file" 2>/dev/null || true)
  if [ "$_final" = "$_my_token" ]; then
    rm -f "$token_file" "$info_file" "$stop_file" 2>/dev/null || true
  fi
  return 0
}

# verify_lock_status
# Prints holder info to stdout when held, "ticket-verify lock is free"
# otherwise. Exit 0 held, 1 free. Diagnostic only — never mutates state.
verify_lock_status() {
  local token_file info_file
  # A refused lock path reads as held, so verify_worktree_gc skips its sweep
  # rather than act on bookkeeping it cannot trust.
  if ! _verify_lock_file >/dev/null; then
    echo "ticket-verify lock path refused (see stderr)"
    return 0
  fi
  token_file=$(_verify_lock_token_file)
  info_file=$(_verify_lock_info_file)

  if [ -f "$token_file" ]; then
    local pid
    pid=$(cat "$token_file" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      cat "$info_file" 2>/dev/null || echo "ticket-verify lock held (pid $pid)"
      return 0
    fi
  fi

  echo "ticket-verify lock is free"
  return 1
}
