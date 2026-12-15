#!/usr/bin/env python3
"""
One file operation in a worker's folder, for a bash script that control runs
(two-user-split, slice P3b).

    python3 -I zone_io.py OP ARGUMENT...

      append FILE        standard input to the end of a file both users
                         write; made, shared, when it is absent
      append-own FILE    the same for a file only control writes
      ensure FILE        make the shared file when it is absent
      put FILE [MODE]    standard input replaces the file (control's own)
      new FILE [MODE]    the same, only when nothing is there
      copy SOURCE FILE   a worker's file, read safely, put at FILE
      mkdir FOLDER       the folder and the missing ones above it, shared
      remove FILE...     the names, never what a link points at
      hold read FILE     open the file and keep it open (see below)
      hold lock FILE     the same for a lock file, made when it is absent
      hold-all           open every file named on standard input (each name
                         ends with a NUL byte) and keep them open

bash opens a file by its path and follows a link at every component, so a
worker that puts a link in its own folder chooses what control's script
reads or writes. `lib/worker-zone.sh` calls this program in a two-user
deployment and never without one. The rules are `worker_file.py`'s: every
folder walked by descriptor with no link followed, a regular file only, its
owner, group, mode and link count checked. What is written, made or removed
must be below a configured worker zone.

`hold` is for a script that must have the file open itself (`flock`, or
several reads by other programs). It prints one line, `/proc/<pid>/fd/<n>`,
and stays until its standard output is closed. The script opens that name
and has the checked file, with no path walked a second time.

`hold-all` is for a scan that reads many tickets' files: one line for each
name, in order: the `/proc` name, `refused`, `absent`, or `later` (more
files than this process may hold: ask for that one alone).

The deployment file is read here again, with the owner and mode checks of
`assurance.load`: what the caller believes about it decides nothing. A
deployment file that cannot be trusted names no worker, so no worker's file
is added to.

Exit codes: 0 done; 1 refused or failed (one line on standard error names
the reason and the path, never content); 2 usage; 3 `new`: the name is
taken; 4 absent.
"""
import os
import resource
import select
import sys

if __package__ in (None, ''):
    # Run by path, with `-I`: the folder that holds the fleetd package.
    sys.path.insert(0, os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))))

from fleetd import assurance  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import worker_file  # noqa: E402

DONE, REFUSED, USAGE, TAKEN, GONE = 0, 1, 2, 3, 4
#: How long `hold` waits for the script to open the file.
HOLD_SECONDS = 30
#: How long `hold-all` keeps the files of one scan open. Longer than the time
#: limit of any helper that scans.
SCAN_SECONDS = 900
#: Descriptors `hold-all` leaves free for the folder walk.
SPARE_FDS = 64
COUNTS = {'append': (1, 1), 'append-own': (1, 1), 'ensure': (1, 1),
          'put': (1, 2), 'new': (1, 2), 'copy': (2, 2), 'mkdir': (1, 1),
          'remove': (1, 64), 'hold': (2, 2), 'hold-all': (0, 0)}


def _inside_control(path):
    """Whether `path` is in the control directory, by name or by another name
    of the same folder. These operations are for a worker's folders: a path
    worked out from a worker's link can land in control's own."""
    zones = worker_file._ZONES
    if zones is None:
        return False
    if worker_file._zones_for(path) is None:
        return True
    if zones.control is None:
        return False
    parent = os.path.dirname(os.path.abspath(path))
    try:
        fd = zones.open_dir(parent)
    except OSError:
        return False    # the operation itself refuses it
    try:
        return zones.in_control(fd)
    finally:
        os.close(fd)


def _outside(path):
    """Whether `path` is below no configured worker zone. Control writes its
    own files elsewhere and never through this program, so such a path came
    from a mistake or from a worker."""
    zones = worker_file._ZONES
    return zones is not None and not zones.configured(path)


def _code(result, action, path):
    if result.ok:
        return DONE
    if result.reason == 'exists':
        return TAKEN
    if result.reason == worker_file.ABSENT:
        return GONE
    # Once per process and case: a refusal the module reported already is
    # not printed a second time.
    worker_file.report(action, path, result.reason)
    return REFUSED


def _mode(args):
    if len(args) < 2:
        return 0o644
    return int(args[1], 8)


def _hold(how, path, stdout):
    if how not in ('read', 'lock'):
        return USAGE
    opened = (worker_file.open_read_path(path) if how == 'read'
              else worker_file.open_shared_path(path))
    if not opened.ok:
        code = _code(opened, how, path)
        if code == GONE:
            # Said in words: the script cannot see this exit code.
            try:
                os.write(stdout, b'absent\n')
            except OSError:
                pass
        return code
    try:
        os.write(stdout, f'/proc/{os.getpid()}/fd/{opened.data}\n'.encode())
        poll = select.poll()
        poll.register(stdout, 0)    # an error or a hang-up is always told
        poll.poll(HOLD_SECONDS * 1000)
    except OSError:
        pass
    finally:
        os.close(opened.data)
    return DONE


def _room():
    """How many files this process may hold."""
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    try:
        resource.setrlimit(resource.RLIMIT_NOFILE, (hard, hard))
        soft = hard
    except (OSError, ValueError):
        pass
    if soft == resource.RLIM_INFINITY:
        return 1 << 20
    return max(0, soft - SPARE_FDS)


def _hold_all(names, stdout):
    """One answer per name; a refusal is also told on standard error."""
    room, held, lines = _room(), [], []
    worker_file.dir_pass_begin()
    for path in names:
        if len(held) >= room:
            lines.append('later')
            continue
        if _inside_control(path):
            worker_file.report('read', path, 'control-directory')
            lines.append('refused')
            continue
        opened = worker_file.open_read_path(path)
        if opened.ok:
            held.append(opened.data)
            lines.append(f'/proc/{os.getpid()}/fd/{opened.data}')
        elif opened.reason == worker_file.ABSENT:
            lines.append('absent')
        else:
            worker_file.report('read', path, opened.reason)
            lines.append('refused')
    worker_file.dir_pass_end()
    # The script's caller may wait for the end of this stream, and this
    # process can outlive the script by a moment.
    null = os.open(os.devnull, os.O_RDONLY)
    os.dup2(null, 2)
    os.close(null)
    try:
        data = ''.join(line + '\n' for line in lines).encode()
        while data:
            data = data[os.write(stdout, data):]
        poll = select.poll()
        poll.register(stdout, 0)
        poll.poll(SCAN_SECONDS * 1000)
    except OSError:
        pass
    finally:
        for fd in held:
            os.close(fd)
    return DONE


def run(args, stdin=None, stdout=1):
    """One operation under the rules that are already set up."""
    op, rest = (args[0], list(args[1:])) if args else ('', [])
    low, high = COUNTS.get(op, (1, 0))
    if not low <= len(rest) <= high or not all(rest):
        return USAGE
    files = (rest[1:] if op == 'hold' else rest[:1] if op in ('put', 'new')
             else rest)
    for path in files:
        if _inside_control(path):
            worker_file.report(op, path, 'control-directory')
            return REFUSED
    try:
        mode = _mode(rest) if op in ('put', 'new') else 0
    except ValueError:
        return USAGE
    # `append`, `ensure` and `mkdir` ask this in worker_file before they make
    # anything; `append-own` may add to a file of control's that is there,
    # and makes none outside a zone.
    written = (rest if op == 'remove' else rest[:1]
               if op in ('put', 'new') else rest[1:]
               if op == 'copy' else rest if op == 'append-own'
               and not os.path.lexists(rest[0]) else [])
    for path in written:
        if _outside(path):
            worker_file.report(op, path, 'not-in-a-worker-zone')
            return REFUSED
    if op == 'hold':
        return _hold(rest[0], rest[1], stdout)
    if op == 'hold-all':
        data = (sys.stdin.buffer if stdin is None else stdin).read()
        return _hold_all([os.fsdecode(name) for name in data.split(b'\0')
                          if name], stdout)
    path = rest[0]
    if op == 'remove':
        codes = [_code(worker_file.remove_path(p), 'remove', p) for p in rest]
        # A folder that is not there holds no file: that is done too.
        return REFUSED if REFUSED in codes else DONE
    if op == 'mkdir':
        return _code(worker_file.make_shared_dir_path(path), 'mkdir', path)
    if op == 'ensure':
        opened = worker_file.open_shared_path(path)
        if opened.ok:
            os.close(opened.data)
        return _code(opened, 'create', path)
    if op == 'copy':
        data = worker_file.read_one_shot_path(
            path, worker_file.log_read_limit())
        if not data.ok:
            return _code(data, 'copy', path)
        return _code(worker_file.write_atomic_path(rest[1], data.data),
                     'write', rest[1])
    data = (sys.stdin.buffer if stdin is None else stdin).read()
    if op == 'append':
        return _code(worker_file.append_shared_path(path, data),
                     'append', path)
    if op == 'append-own':
        return _code(worker_file.append_control_file_path(path, data),
                     'append', path)
    if op == 'put':
        return _code(worker_file.write_atomic_path(path, data, mode),
                     'write', path)
    return _code(worker_file.create_new_path(path, data, mode),
                 'create', path)


def start(deployment, environ=None, cwd=None, **options):
    """Set the rules up. '' or why this process must not write at all."""
    environ = os.environ if environ is None else environ
    control = (deployment.data or {}).get('control_uid')
    if deployment.two_user and control is not None and (
            control != os.geteuid()):
        # What another user makes here, neither side could use.
        return 'this process does not run as the control user'
    state = (environ.get(control_state.CONTROL_SETTING)
             or environ.get('FLEET_STATE_DIR') or '')
    try:
        control_state.open_worker_zones(deployment, state, environ, cwd,
                                        **options)
    except (OSError, ValueError) as exc:
        return f'worker zones not set up: {type(exc).__name__}'
    return ''


def main(argv=None, deployment=None, **options):
    """`deployment` and `options` are for tests."""
    args = list(sys.argv[1:] if argv is None else argv)
    if deployment is None:
        deployment = assurance.load()
    # A shared file is made with its final mode (worker_file._make_shared).
    os.umask(0o007)
    try:
        problem = start(deployment, **options)
        if problem:
            print(f'zone_io: refused: {problem}', file=sys.stderr)
            return REFUSED
        code = run(args)
    except Exception as exc:  # noqa: BLE001 - a fixed answer, no traceback
        print(f'zone_io: failed: {type(exc).__name__}', file=sys.stderr)
        return REFUSED
    if code == USAGE:
        print('usage: zone_io.py OP ARGUMENT... (see the file\'s header)',
              file=sys.stderr)
    return code


if __name__ == '__main__':
    sys.exit(main())
