"""Clear every hold row of a stopped fleetd's store.

    python3 -m fleetd.clear_holds <state-dir> [--dry-run]

For a person, or a migration step, on the way into a managed deployment and
on the way back (control-enforcement, design 3.4): a hold made under another
ledger, or of a kind this version does not know, is never released by
itself. Only the hold columns of the held tickets change
(`store.FleetStore.clear_holds`). An open question or a missing approval is
not lost: fleetd makes the hold again when it meets it.

Prints the ticket ids, one per line. `--dry-run` prints them and changes
nothing. Exit 0: done, also when there is no store. 1: the store could not
be read or written. 2: usage. 3: a fleetd runs on this store, or it is not
known whether one does.
"""

import argparse
import errno
import fcntl
import os
import sys
from pathlib import Path

if __package__ in (None, ''):  # run by its path
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from fleetd import store  # noqa: E402

OK, FAILED, USAGE, RUNNING = 0, 1, 2, 3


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


def held(path):
    """Whether a process holds the lock of this pidfile. A file that cannot
    be looked at counts as held, whoever owns it. Writes nothing."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
                     | os.O_CLOEXEC)
    except OSError as exc:
        return exc.errno not in (errno.ENOENT, errno.ENOTDIR)
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        return False
    except OSError:
        return True
    finally:
        os.close(fd)


def _say(text):
    print(f'clear_holds: {text}', file=sys.stderr)


def main(argv=None, environ=None):
    parser = argparse.ArgumentParser(
        prog='fleetd.clear_holds', allow_abbrev=False,
        description='Clear every hold row of a stopped fleetd.')
    parser.add_argument('state_dir')
    parser.add_argument('--dry-run', action='store_true')
    args = parser.parse_args(argv)
    if not os.path.isdir(args.state_dir):
        _say(f'{args.state_dir} is not a directory')
        return USAGE
    for path in pidfiles(args.state_dir, environ):
        if held(path):
            _say(f'fleetd runs, or it is not known ({path}). Stop it first')
            return RUNNING
    if not store.store_path(args.state_dir).is_file():
        _say('no store there: nothing is held')
        return OK
    try:
        with store.FleetStore(store.store_path(args.state_dir),
                              read_only=args.dry_run) as db:
            tids = db.clear_holds(dry_run=args.dry_run)
    except Exception as exc:  # noqa: BLE001 - said, never a traceback
        _say(f'{type(exc).__name__}: {exc}')
        return FAILED
    for tid in tids:
        print(tid)
    return OK


if __name__ == '__main__':
    sys.exit(main())
