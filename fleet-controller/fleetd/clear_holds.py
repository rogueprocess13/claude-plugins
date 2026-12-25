"""Clear every hold row of a stopped fleetd's store.

    python3 -m fleetd.clear_holds <state-dir> [--dry-run]

For a person, or a migration step, on the way into a managed deployment and
on the way back (control-enforcement, design 3.4): a hold made under another
ledger, or of a kind this version does not know, is never released by
itself. Only the hold columns of the held tickets change
(`store.FleetStore.clear_holds`). An open question or a missing approval is
not lost: fleetd makes the hold again when it meets it.

In a managed deployment each cleared ticket that the decision ledger has
no start record of (it was set aside while a person was asked) and that no
person's queue entry starts again also gets the mark fleetd's own hold pass gives such a ticket: `dropped` with
code `NO_START_RECORD` in fleetd's spawn-hold file, written before the
rows are cleared. So after fleetd starts the ticket is in `GET /health`
`dropped`, its person is told to start it again, and it offers Retry,
instead of falling out of every list. Not managed: no file changes.

Prints the ticket ids, one per line. `--dry-run` prints them and changes
nothing. Exit 0: done. 1: the store could not be read or written. 2: usage.
3: a fleetd runs on this store, or it is not known whether one does. 4: there
is no store in this directory, so nothing was looked at: is the path right?

Do not start fleetd meanwhile: it would find its lock taken and stop. That
holds wherever its pidfile is: this command holds the lock of the store
(`store.lock_path`, a file beside the store) while it writes, and a fleetd
holds that lock for as long as it runs. A fleetd from before that lock is
found by its pidfile or its switch file only.
"""

import argparse
import errno
import fcntl
import os
import re
import sys
from pathlib import Path

if __package__ in (None, ''):  # run by its path
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from fleetd import assurance  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import spawn_backend  # noqa: E402
from fleetd import spawn_hold  # noqa: E402
from fleetd import store  # noqa: E402
from fleetd import worker_file  # noqa: E402

OK, FAILED, USAGE, RUNNING, NO_STORE = 0, 1, 2, 3, 4


def pidfiles(state_dir, environ=None):
    """Every place where the fleetd of this directory may keep its lock:
    the one the setting names, the split layout's, and the default of an
    unsplit one (`supervisor._default_pidfile`, `_old_pidfiles`)."""
    env = os.environ if environ is None else environ
    owner = os.stat(state_dir).st_uid
    scratch = env.get('TICKET_TMP_DIR') or f'/tmp/ticket-auto-{owner}'
    named = env.get('FLEETD_PIDFILE')
    return [Path(p) for p in (
        ([named] if named else [])
        + [os.path.join(state_dir, 'fleetd.pid'),
           os.path.join(scratch, 'fleetd.pid'), '/tmp/fleetd.pid'])]


def take(path, locks):
    """Share the lock of this pidfile and add its descriptor to `locks`. The
    caller keeps it until the store is closed, so that no fleetd starts and
    makes a hold in between. False when a process holds it, or the file
    cannot be looked at, whoever owns it. No file: nothing to hold. Writes
    nothing."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
                     | os.O_CLOEXEC)
    except OSError as exc:
        return exc.errno in (errno.ENOENT, errno.ENOTDIR)
    locks.append(fd)
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        return True
    except OSError:
        return False


def named(state_dir, environ=None):
    """The switch file that names the running fleetd of this directory, or
    None. A fleetd writes it at start whatever its pidfile is
    (`Supervisor.queue_waits_switch_write`), so it also tells of one whose
    lock is at none of the places of `pidfiles`: started with `--pidfile`,
    or with `FLEETD_PIDFILE` in its own environment only. Running: the pid
    it names has the start time it names. A file that cannot be looked at,
    or whose place cannot be worked out, counts as naming one. No file, or
    one a stopped fleetd left: None. A fleetd older than the switch file
    (0.139.16) writes none."""
    try:
        path = control_state.path('queue-waits-switch', str(state_dir),
                                  environ)
        read = worker_file.read_one_shot_path(str(path), limit=256)
    except Exception:  # noqa: BLE001 - not known
        return 'its switch file'
    if not read.ok:
        return None if read.reason == worker_file.ABSENT else path
    values = {}
    for line in read.data.decode('ascii', 'replace').splitlines():
        name, sep, value = line.partition('=')
        if sep and name in ('FLEETD_PID', 'FLEETD_START'):
            values.setdefault(name, value)
    pid, start = values.get('FLEETD_PID', ''), values.get('FLEETD_START', '')
    if not (re.fullmatch(r'[1-9][0-9]{0,9}', pid)
            and re.fullmatch(r'[0-9]{1,20}', start)):
        return None
    return path if spawn_backend.read_start_ticks(pid) == int(start) else None


def take_store(state_dir, dry_run, locks):
    """Hold the lock of this directory's store (`store.lock_path`) until
    the caller closes `locks`. A running fleetd holds it whatever its
    pidfile is, and one that starts meanwhile stops on it. False when it is
    held, or the file cannot be looked at. A dry run only looks, as `take`
    does, and makes no file."""
    path = store.lock_path(state_dir)
    if dry_run:
        return take(path, locks)
    from fleetd import supervisor  # only here
    lock = supervisor.StoreLock(path)
    if lock.take():
        return False
    locks.append(lock.hold_fd)
    return True


def _say(text):
    print(f'clear_holds: {text}', file=sys.stderr)


def mark_dropped(state_dir, tids, environ=None):
    """Managed: put the tickets the ledger has no start record of in
    fleetd's `dropped` list, as `Supervisor._clear_old_holds` does, so that
    the person of a ticket held for them still finds it once fleetd runs.
    A ticket with a start record in this ledger (the way back to a version
    that does not know a kind of hold, with the live ledger) gets no mark:
    fleetd makes its hold again. A ticket a person has clicked since is not
    told to be clicked again. True when the marks are on the disk (or there
    is none to write); False when they are not, or the ledger cannot be
    read: then nobody can tell, as fleetd cannot."""
    from fleetd import enforce, facts, supervisor  # only here
    started = facts.started_in_ledger(
        control_state.path('ledger', str(state_dir), environ))
    if started is None:
        _say('the decision ledger cannot be read, so it is not known '
             'which tickets it started')
        return False
    clicked = {e['tid'] for e in supervisor._read_queue_entries(state_dir)
               if e.get("by") == enforce.PERSON}
    tids = [tid for tid in tids if tid not in clicked and tid not in started]
    if not tids:
        return True
    holds = spawn_hold.SpawnHolds(
        control_state.path('spawn-hold', str(state_dir), environ), True)
    for tid in tids:
        holds.drop(tid)
    return holds.save()


def main(argv=None, environ=None, deployment=None):
    parser = argparse.ArgumentParser(
        prog='fleetd.clear_holds', allow_abbrev=False,
        description='Clear every hold row of a stopped fleetd.')
    parser.add_argument('state_dir')
    parser.add_argument('--dry-run', action='store_true')
    args = parser.parse_args(argv)
    if not os.path.isdir(args.state_dir):
        _say(f'{args.state_dir} is not a directory')
        return USAGE
    locks = []
    try:
        return _clear(args, environ, locks, deployment)
    finally:
        for fd in locks:
            os.close(fd)


def _clear(args, environ, locks, deployment=None):
    for path in pidfiles(args.state_dir, environ):
        if not take(path, locks):
            _say(f'fleetd runs, or it is not known ({path}). Stop it first')
            return RUNNING
    switch = named(args.state_dir, environ)
    if switch:
        _say(f'fleetd runs, or it is not known ({switch}). Stop it first')
        return RUNNING
    if not store.store_path(args.state_dir).is_file():
        _say(f'no store in {args.state_dir}: nothing was cleared')
        return NO_STORE
    if not take_store(args.state_dir, args.dry_run, locks):
        _say(f'fleetd runs, or it is not known '
             f'({store.lock_path(args.state_dir)}). Stop it first')
        return RUNNING
    try:
        with store.FleetStore(store.store_path(args.state_dir),
                              read_only=args.dry_run) as db:
            if not args.dry_run and _managed(deployment):
                # The marks first: cleared rows with no mark would be lost.
                found = db.clear_holds(dry_run=True)
                if not mark_dropped(args.state_dir, found, environ):
                    _say('the dropped marks could not be written or the '
                         'ledger read: nothing was cleared')
                    return FAILED
            tids = db.clear_holds(dry_run=args.dry_run)
    except Exception as exc:  # noqa: BLE001 - said, never a traceback
        _say(f'{type(exc).__name__}: {exc}')
        return FAILED
    for tid in tids:
        print(tid)
    return OK


def _managed(deployment):
    if deployment is None:
        deployment = assurance.load()
    return deployment.managed


if __name__ == '__main__':
    sys.exit(main())
