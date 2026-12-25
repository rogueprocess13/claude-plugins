"""fleetd/pusher.py — tracker event-board pusher (tracker-event-board-pusher,
Phase B2 of the tracker-decoupling programme, Track B).

Glob-scans `{FLEET_PIPELINE_LOG_DIR}/*-outbox.jsonl` each due cycle
(design.md Decision 4 — a total scan, no separate ticket registry, so a
from-cold-start fleetd sweep re-discovers every outbox with unconsumed
entries with no separate "did we miss this ticket" bookkeeping) and, for
each ticket and each board named in `FLEET_BOARD_DRIVERS`, drains that
ticket's outbox against the shared cursor/driver contract also used by
`skills/ticket-flow/outbox-drain.sh` — subprocess calls to
`lib/board-cursor.sh`'s `get`/`advance` CLI and to the driver script's own
`apply` CLI, so there is exactly one implementation of the locking/
read/write sequence, not a second one reimplemented per language
(design.md Decision 3).

Locking is taken in-process via Python's `fcntl.flock` on the identical
lock-file path `board-cursor.sh` itself locks — this correctly excludes
bash callers (`outbox-drain.sh`) too, because flock contention is
per-inode, not per-process (design.md Decision 2). Blocking, with the same
kind of bound bash's `flock -w` uses, implemented here as a bounded poll
since `fcntl.flock`'s blocking mode has no timeout parameter of its own.

Cadence and the `FLEET_BOARD_PUSHER_ENABLE` gate are the caller's concern
(`supervisor.py`'s `run_observe`, following the `_hold_reconcile_pass`
shape) — this module has no opinion on whether or how often it should run,
only on how one drain cycle behaves once invoked.

With `FLEET_CONTROL_STATE_DIR` set (control-state-split) the cursor and its
lock are in the control directory (`control_state.path`), and the outbox
stays in the log directory. A worker's own exit-time drain does nothing
then, so this module is the one drain for a fleetd worker's ticket: the
periodic pass (45 seconds by default in that layout) and one
`drain_ticket` call when the worker exits. A cursor an earlier version left
beside the outbox is the start point of a board with no control cursor yet:
`drain_ticket` has `board-cursor.sh adopt` write it as the control cursor,
under the lock, on its first pass over such a board.

Stdlib only.
"""

import fcntl
import json
import os
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

from fleetd import control_state as _control_state
from fleetd import helper as _helper
from fleetd import log_dir as _log_dir_mod
from fleetd import phase_dispatch
from fleetd import worker_file

DEFAULT_DRIVERS = 'linear'
DEFAULT_LOCK_TIMEOUT_SECS = 30
DEFAULT_MAX_ATTEMPTS = 5

# The values of the setting already reported, so one bad value is one line
# for the life of the process and not one per ticket and pass.
_bad_cap_said = set()


def board_max_attempts(environ=None):
    """`FLEET_BOARD_MAX_ATTEMPTS`: failed attempts on one entry before it
    is dead-lettered. Unset or empty: 5. Only digits (blanks around them
    left out) that make a number above 0 count; any other value reads as 5
    with one stderr line that names the setting. `outbox-drain.sh`
    (`_outbox_drain_max_attempts`) has the same rule."""
    raw = (os.environ if environ is None else environ).get(
        'FLEET_BOARD_MAX_ATTEMPTS')
    text = (raw or '').strip(' \t')
    if not text:
        return DEFAULT_MAX_ATTEMPTS
    if (text.isascii() and text.isdigit() and len(text) <= 9
            and int(text) > 0):
        return int(text)
    if raw not in _bad_cap_said:
        _bad_cap_said.add(raw)
        print(f'fleetd[{os.getpid()}]: FLEET_BOARD_MAX_ATTEMPTS={raw!r} is '
              f'not a whole number above 0; using {DEFAULT_MAX_ATTEMPTS}',
              file=sys.stderr)
    return DEFAULT_MAX_ATTEMPTS


def _pipeline_log_append(log_dir, tid, phase, step, status, msg):
    """Append one ISO|PHASE|STEP|STATUS|MSG line — a small, deliberate
    duplicate of `supervisor.py`'s `_append_pipeline_log_line` (same schema,
    same timestamp format). Not imported from there: `supervisor.py`
    imports this module, so the reverse import would be circular. Fail-soft
    — a logging failure must never interrupt a drain cycle.
    """
    log_file = Path(log_dir) / f'{tid}-pipeline.log'
    iso = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    msg = msg.replace('|', '/')
    worker_file.append_line_path(
        log_file, f'{iso}|{phase}|{step}|{status}|{msg}\n')


# A constant: the file, the ticket, the folder and the message are
# arguments, never written into the text.
_NOTIFY_TEXT = 'source "$1" && fleet_slack_post "$2" "$3" "$4"'


def _notify_stalled(fleet_lib_dir, state_dir, tid, board_id, seq, max_attempts):
    """Fires a best-effort BOARD_PROJECTION_STALLED Slack notification via
    fleet-notify.sh's `fleet_slack_post` — same shell-out shape as
    `supervisor.py`'s `_notify_worker_event`/`_notify_gate_stop`. Fail-soft:
    an absent script, missing SLACK_* env, or a transport failure must
    never affect the dead-letter itself.
    """
    if not fleet_lib_dir:
        return
    notify_script = Path(fleet_lib_dir) / 'fleet-notify.sh'
    if not notify_script.is_file():
        return
    text = (f'BOARD_PROJECTION_STALLED: {tid}/{board_id} entry seq {seq} '
            f'dead-lettered after {max_attempts} failed attempts')
    try:
        _helper.run_helper(
            'fleet-notify',
            # No ticket (None, or any empty value) is the empty string,
            # as `shlex.quote` made it when the text was built.
            ['bash', '-c', _NOTIFY_TEXT, 'bash', str(notify_script),
             tid if tid else '', str(state_dir), text],
            timeout=15, capture_output=True,
        )
    except (OSError, subprocess.SubprocessError):
        pass


def _pipeline_log_dir(log_dir=None):
    """The per-ticket log dir, always absolute (state-root-anchor).

    bash's lib/log-dir.sh ignores a relative FLEET_PIPELINE_LOG_DIR once a
    `$REPOS_ROOT/.ticket-auto/log-dir` anchor exists, so a relative value
    handed to board-cursor.sh / outbox-drain.sh would send bash to the
    anchor while this module keeps locking and reading the relative dir.
    Resolving it here, against fleetd's own cwd, keeps both sides on one
    directory.

    With no argument: `log_dir.resolve_log_dir` (absolute env, then the
    `$REPOS_ROOT/.ticket-auto/log-dir` anchor), else today's
    `${FLEET_PIPELINE_LOG_DIR:-./logs}`.
    """
    if log_dir:
        if worker_file.zones_active():
            # Two-user deployment: no link in a worker's path is followed.
            return Path(os.path.abspath(log_dir))
        return Path(log_dir).resolve()
    found = Path(_log_dir_mod.resolve_log_dir(
        fallback=os.environ.get('FLEET_PIPELINE_LOG_DIR') or './logs'))
    if worker_file.zones_active():
        return Path(os.path.abspath(found))
    return found.resolve()


def _configured_drivers():
    raw = os.environ.get('FLEET_BOARD_DRIVERS', DEFAULT_DRIVERS)
    return [d.strip() for d in raw.split(',') if d.strip()]


def recorder_notice():
    """fleetd's one line at its start when FLEET_BOARD_DRIVERS names the
    recorder in a two-user deployment, else ''. The driver itself does
    nothing there: its browser code is in a folder a worker can write."""
    if not _helper.two_user() or 'recorder' not in _configured_drivers():
        return ''
    return ('FLEET_BOARD_DRIVERS names recorder, which is not available with '
            'two users: no board frames are kept; the other drivers run')


def _driver_script(name, lib_dir=None, driver_dir_override=None):
    """Resolves a configured driver name to its script path.

    `driver_dir_override` (tests only, never production config) is checked
    FIRST and wins if it holds a script by that name — mirrors
    outbox-drain.sh's `_outbox_drain_driver_script` exactly, so a test can
    mix a real production driver (whose own BASH_SOURCE-anchored path
    resolution only works from its real location) alongside a test-only
    fixture driver named in the same override directory. Anything not
    found in the override falls back to the production directory.
    """
    if driver_dir_override:
        candidate = Path(driver_dir_override) / f'{name}.sh'
        if candidate.is_file():
            return candidate
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    return lib / 'board-drivers' / f'{name}.sh'


def _board_cursor_script(lib_dir=None):
    lib = Path(lib_dir) if lib_dir else phase_dispatch.ticket_auto_lib_dir()
    return lib / 'board-cursor.sh'


def _discover_outbox_tickets(log_dir):
    """Every ticket with an outbox file, discovered by glob — never a
    registry (design.md Decision 4)."""
    tids = []
    suffix = '-outbox.jsonl'
    try:
        for p in sorted(Path(log_dir).glob(f'*{suffix}')):
            if p.name.endswith(suffix):
                tids.append(p.name[:-len(suffix)])
    except OSError:
        return []
    return tids


def _read_outbox_entries(log_dir, tid, after_seq):
    """Entries with seq > after_seq, in ascending seq order."""
    outbox = Path(log_dir) / f'{tid}-outbox.jsonl'
    entries = []
    log = worker_file.LogLines(outbox, what='outbox read')
    for line in log:
        line = line.strip()
        if not line:
            continue
        try:
            rec = worker_file.parse_json(line)
        except (json.JSONDecodeError, ValueError, RecursionError):
            continue
        if not isinstance(rec, dict):
            continue
        seq = rec.get('seq')
        if not isinstance(seq, int) or seq <= after_seq:
            continue
        entries.append(rec)
    if log.reason:
        return []
    entries.sort(key=lambda r: r['seq'])
    return entries


def _cursor_get(env, lib_dir, tid, board_id):
    """The authoritative cursor read, or None when it cannot be read.

    Never 0 on error (board-cursor-first-drain): 0 means "replay the whole
    outbox", the one answer that is never safe to guess. A None makes
    `drain_ticket` skip this (ticket, board) for the pass.
    """
    script = _board_cursor_script(lib_dir)
    try:
        proc = _helper.run_helper(
            'board-cursor',
            ['bash', str(script), 'get', tid, board_id],
            capture_output=True, text=True, timeout=30, env=env,
        )
    except (subprocess.TimeoutExpired, OSError):
        return None
    if proc.returncode != 0:
        return None
    try:
        seq = int(proc.stdout.strip())
    except (TypeError, ValueError):
        return None
    return seq if seq >= 0 else None


def _cursor_cli(env, lib_dir, verb, tid, board_id, *args):
    """One `board-cursor.sh <verb>` call that writes; True on exit 0."""
    script = _board_cursor_script(lib_dir)
    try:
        proc = _helper.run_helper(
            'board-cursor',
            ['bash', str(script), verb, tid, board_id, *args],
            capture_output=True, text=True, timeout=30, env=env,
        )
    except (subprocess.TimeoutExpired, OSError):
        return False
    return proc.returncode == 0


def _cursor_adopt(env, lib_dir, tid, board_id):
    """Split layout: let `board-cursor.sh adopt` write a cursor left beside
    the outbox as the control cursor (a no-op when there is none, or when
    the control cursor exists). False when the legacy cursor was refused or
    the call failed; the caller then skips the board for the pass."""
    return _cursor_cli(env, lib_dir, 'adopt', tid, board_id)


def _cursor_advance(env, lib_dir, tid, board_id, new_seq):
    return _cursor_cli(env, lib_dir, 'advance', tid, board_id, str(new_seq))


def _cursor_note_failure(env, lib_dir, tid, board_id):
    return _cursor_cli(env, lib_dir, 'note-failure', tid, board_id)


def _cursor_get_attempts(env, lib_dir, tid, board_id):
    script = _board_cursor_script(lib_dir)
    try:
        proc = _helper.run_helper(
            'board-cursor',
            ['bash', str(script), 'get-attempts', tid, board_id],
            capture_output=True, text=True, timeout=30, env=env,
        )
    except (subprocess.TimeoutExpired, OSError):
        return 0
    try:
        return int(proc.stdout.strip())
    except (TypeError, ValueError):
        return 0


def _cursor_seq_fast(log_dir, tid, board_id):
    """Unlocked, subprocess-free peek at a cursor's persisted seq — used
    only as a pre-check to skip a fully-drained ticket cheaply (task 6.6).
    Never the authoritative read: the locked `_cursor_get` subprocess call
    still runs on the path that decides whether to actually dispatch
    anything. A stale or missing read here only costs a redundant (safe)
    re-check on the next cycle, never a skipped mutation.
    """
    cursor_file = _control_state.path('board-cursor', log_dir=log_dir,
                                      tid=tid, board=board_id, ext='json')
    try:
        data = json.loads(cursor_file.read_text())
        seq = data.get('seq', 0)
        return seq if isinstance(seq, int) else 0
    except (OSError, ValueError, AttributeError, RecursionError):
        return 0


def _cursor_exists(log_dir, tid, board_id):
    """Whether the board has a cursor file where `board-cursor.sh` keeps
    it (the control directory in the split layout)."""
    try:
        return _control_state.path('board-cursor', log_dir=log_dir, tid=tid,
                                   board=board_id, ext='json').is_file()
    except (OSError, ValueError, KeyError):
        return True


def _outbox_tail_seq(log_dir, tid):
    """The highest `seq` in a ticket's outbox, read directly (no
    subprocess) — the other half of task 6.6's pre-check."""
    outbox = Path(log_dir) / f'{tid}-outbox.jsonl'
    tail = 0
    log = worker_file.LogLines(outbox, what='outbox read')
    for line in log:
        line = line.strip()
        if not line:
            continue
        try:
            rec = worker_file.parse_json(line)
        except (json.JSONDecodeError, ValueError, RecursionError):
            continue
        if not isinstance(rec, dict):
            continue
        seq = rec.get('seq')
        if isinstance(seq, int) and seq > tail:
            tail = seq
    if log.reason:
        return 0
    return tail


def _driver_apply(env, driver_script, tid, event, seq, data):
    try:
        proc = _helper.run_helper(
            'board-driver',
            ['bash', str(driver_script), 'apply', tid, event, str(seq),
             json.dumps(data if data is not None else {})],
            capture_output=True, text=True, timeout=60, env=env,
        )
    except (subprocess.TimeoutExpired, OSError, ValueError):
        # ValueError: a NUL or a lone surrogate in the event's name.
        return False
    return proc.returncode == 0


class _CursorLock:
    """A blocking flock on the same lock-file path `board-cursor.sh`'s own
    `board_cursor_lock` uses, taken via Python's `fcntl.flock` in-process —
    see module docstring for why this, not a subprocess call, is correct
    here (a lock acquired inside a subprocess releases the instant that
    subprocess exits, which cannot span read -> apply -> write).
    """

    def __init__(self, log_dir, tid, board_id,
                 timeout_secs=DEFAULT_LOCK_TIMEOUT_SECS):
        self._path = _control_state.path('board-cursor', log_dir=log_dir,
                                         tid=tid, board=board_id, ext='lock')
        self._timeout_secs = timeout_secs
        self._fd = None

    def __enter__(self):
        self._path.parent.mkdir(parents=True, exist_ok=True)
        self._fd = os.open(str(self._path), os.O_CREAT | os.O_RDWR, 0o644)
        deadline = time.monotonic() + self._timeout_secs
        while True:
            try:
                fcntl.flock(self._fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self
            except OSError:
                if time.monotonic() >= deadline:
                    os.close(self._fd)
                    self._fd = None
                    raise TimeoutError(
                        f'pusher: lock timeout acquiring cursor lock for '
                        f'{self._path}')
                time.sleep(0.05)

    def __exit__(self, exc_type, exc, tb):
        if self._fd is not None:
            try:
                fcntl.flock(self._fd, fcntl.LOCK_UN)
            finally:
                os.close(self._fd)
                self._fd = None
        return False


def drain_ticket(tid, log_dir=None, lib_dir=None, driver_dir_override=None,
                  drivers=None, extra_env=None, fleet_lib_dir=None,
                  max_attempts=None, state_dir=None, deadline=None):
    """Drains one ticket's outbox against every configured driver,
    independently — one driver's cursor is untouched by another driver's
    failure (`tracker-board-pusher` spec's "one board's cursor does not
    affect another board's cursor" requirement).

    Returns True if every configured driver's pending backlog (as of the
    start of this call) drained cleanly, False if any driver failed on some
    entry (that driver's cursor is left at the last successful entry, to
    retry next cycle). Never raises for an ordinary driver failure — only a
    lock-acquisition timeout is treated as this ticket/driver's own
    failure, same fail-soft shape as every other fleetd pass.

    A repeatedly-failing entry is dead-lettered once its attempt count
    reaches `max_attempts` (default `FLEET_BOARD_MAX_ATTEMPTS`/5): a
    `META|board-dead-letter` marker is appended to the ticket's own
    pipeline log, a best-effort `BOARD_PROJECTION_STALLED` notification is
    raised, the cursor advances past the entry, and its attempt count
    resets — so a permanently-unprojectable event cannot block every later
    event for this ticket forever.

    `deadline` (a `time.monotonic()` value, optional): no further driver
    call is started after it; what is left stays pending and the call
    returns False.
    """
    log_dir = _pipeline_log_dir(log_dir)
    driver_names = drivers if drivers is not None else _configured_drivers()
    env = _helper.environ_with({**(extra_env or {}),
                                'FLEET_PIPELINE_LOG_DIR': str(log_dir)})
    max_attempts = max_attempts or board_max_attempts()
    fleet_lib_dir = fleet_lib_dir or str(
        Path(__file__).resolve().parent.parent / 'lib')
    state_dir = state_dir or str(log_dir)

    overall_ok = True
    for board_id in driver_names:
        driver_script = _driver_script(
            board_id, lib_dir=lib_dir, driver_dir_override=driver_dir_override)
        if not driver_script.is_file():
            continue

        # Task 6.6: a cheap, subprocess-free skip for a ticket whose
        # cursor already caught up to the outbox tail — the common case on
        # a busy fleet. Not authoritative: the locked path below still
        # re-reads the real cursor before deciding anything.
        # A cursor above a tail of at least 1 is not caught up: the outbox
        # was started again, and `board-cursor.sh get` then answers with the
        # start point, so that case takes the locked path.
        fast_cursor = _cursor_seq_fast(log_dir, tid, board_id)
        fast_tail = _outbox_tail_seq(log_dir, tid)
        restarted = fast_tail >= 1 and fast_cursor > fast_tail
        if fast_cursor >= fast_tail and not restarted:
            continue

        try:
            with _CursorLock(log_dir, tid, board_id):
                new_board = (_control_state.split()
                             and not _cursor_exists(log_dir, tid, board_id))
                cursor = None
                if not new_board or _cursor_adopt(env, lib_dir, tid, board_id):
                    cursor = _cursor_get(env, lib_dir, tid, board_id)
                if cursor is None:
                    print(f'fleetd: board pusher: cursor read failed for '
                          f'{tid}/{board_id}; skipped this pass',
                          file=sys.stderr)
                    overall_ok = False
                    continue
                entries = _read_outbox_entries(log_dir, tid, cursor)
                if (not entries and new_board
                        and not _cursor_exists(log_dir, tid, board_id)):
                    # Split layout, no control cursor and no legacy one,
                    # nothing pending: the start point (the origin or the
                    # tail) is written once, so the cheap skip above
                    # answers from the next pass on.
                    _cursor_advance(env, lib_dir, tid, board_id, cursor)
                elif not entries and restarted and cursor < fast_cursor:
                    # The start point of an outbox that was started again
                    # is written once too, for the same reason.
                    _cursor_advance(env, lib_dir, tid, board_id, cursor)
                for rec in entries:
                    seq = rec['seq']
                    event = rec.get('event')
                    data = rec.get('data') or {}
                    if not event or not isinstance(event, str):
                        continue
                    if deadline is not None and time.monotonic() >= deadline:
                        overall_ok = False
                        break
                    if _driver_apply(env, driver_script, tid, event, seq, data):
                        _cursor_advance(env, lib_dir, tid, board_id, seq)
                        continue

                    _cursor_note_failure(env, lib_dir, tid, board_id)
                    attempts = _cursor_get_attempts(env, lib_dir, tid, board_id)
                    if attempts >= max_attempts:
                        _pipeline_log_append(
                            log_dir, tid, 'META', 'board-dead-letter', 'warn',
                            f'seq={seq}')
                        _notify_stalled(fleet_lib_dir, state_dir, tid,
                                         board_id, seq, max_attempts)
                        _cursor_advance(env, lib_dir, tid, board_id, seq)
                        continue

                    overall_ok = False
                    break
        except TimeoutError:
            overall_ok = False
            continue

    return overall_ok


def pusher_pass(log_dir=None, lib_dir=None, driver_dir_override=None,
                 drivers=None, extra_env=None, fleet_lib_dir=None,
                 max_attempts=None, state_dir=None):
    """One full cycle: discover every ticket with an outbox, drain each
    independently. A single ticket's failure never stops the pass from
    reaching the rest — the same `try/except: continue` shape
    `Supervisor._hold_reconcile_pass` uses.

    Returns {tid: bool} — whether that ticket's drain (across every
    configured driver) was fully clean this cycle.
    """
    log_dir = _pipeline_log_dir(log_dir)
    tids = _discover_outbox_tickets(log_dir)
    results = {}
    # One open of the log directory for the pass, not one per outbox.
    with worker_file.dir_pass():
        for tid in tids:
            try:
                results[tid] = drain_ticket(
                    tid, log_dir=log_dir, lib_dir=lib_dir,
                    driver_dir_override=driver_dir_override, drivers=drivers,
                    extra_env=extra_env, fleet_lib_dir=fleet_lib_dir,
                    max_attempts=max_attempts, state_dir=state_dir)
            except Exception:  # noqa: BLE001 - one ticket must not sink the pass
                results[tid] = False
    return results
