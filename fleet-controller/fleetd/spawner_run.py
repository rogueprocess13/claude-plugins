"""`bin/spawner-run`: the spawner protocol for bash (two-user-split P2b).

    spawner-run mode
        `two_user=0|1` and `managed=0|1`, two lines: what the deployment
        file says after its trust check (`assurance.load`). A bad file is
        `two_user=1`. The spawner is not asked. The one way bash learns the
        mode.
    spawner-run workers [--ticket T]
        The running workers the spawner holds, one line each:
        `TICKET HANDLE PID GENERATION`. No line: none runs.
    spawner-run alive HANDLE
        Exit 0: it runs. 3: it is gone.
    spawner-run signal HANDLE INT|TERM|KILL
        Exit 0: sent. 3: nothing sent, its leader has exited or the handle
        is not there.
    spawner-run job --status-fd N --cwd DIR --timeout SECS [--env NAME]...
                    -- PROGRAM [ARG]...
        Runs one listed program as the worker, to its end.

Every other exit code of `mode`, `workers`, `alive` and `signal` (125, and
whatever a shell gives a program it cannot run) means "not known". **A
caller takes a worker as gone only on exit 3**, never on "not 0".

`job`. PROGRAM and DIR are absolute paths. `--timeout` is 1 to 600 whole
seconds. `--env NAME` passes on this process's own value of NAME (not set:
left out); a name the spawner never takes is an error. The program reads
nothing from standard input. Its standard output and error are written to
this command's own, cut by the spawner at 32768 and 8192 bytes, and the exit
code is the program's (128 + N for signal N). Because a program may exit
with any code, the exit code alone never says that the call worked. That is
what the status says: nine `NAME=value` lines on descriptor N (3 or
higher), for `kv_read`:

    SPAWNER_ERROR             '' or an error code (`docs/spawner-protocol.md`,
                              `spawner_client.py`, or one of this file)
    SPAWNER_DETAIL            '' or the code's detail
    SPAWNER_EXIT_TYPE         exit, signal or ''
    SPAWNER_EXIT_CODE         the exit status or the signal's number, or ''
    SPAWNER_TIMED_OUT         0 or 1: ended by the spawner at the time limit
    SPAWNER_STDOUT_TRUNCATED  0 or 1: output was cut
    SPAWNER_STDERR_TRUNCATED  0 or 1
    SPAWNER_RESULT            exited    the program ran to its end and its
                                        output was written whole, but for
                                        the two cuts above
                              timed-out the spawner ended it at the time
                                        limit: what it did is not known, and
                                        nothing of it runs any more
                              output-lost
                                        it ran to its end and the EXIT lines
                                        are valid, but its output could not
                                        be written here
                              not-run   it did not run and will not
                              unknown   it may have run, or may still run
    SPAWNER_STATUS            end

With `output-lost`, `not-run` and `unknown` the exit code is 125. No `SPAWNER_STATUS=end`:
read it as `unknown`, but for exit 126 or 127 with no status line at all:
this command itself did not start, and nothing was asked of the spawner.

The socket comes from a trusted two-user deployment file only, never from
the environment or an argument. The spawner answers the control user; uid 0
gets `PEER_REFUSED` for everything but `mode`.

Stdlib only. Structure, not a security boundary, until the split is on and
the self-check passes on the built image.
"""

import argparse
import base64
import binascii
import os
import re
import sys

from fleetd import assurance, spawner_backend
from fleetd import spawner_client as client

OK, GONE, FAILED = 0, 3, 125

# Codes of this command, next to the spawner's and `spawner_client`'s.
NOT_TWO_USER = 'NOT_TWO_USER'
BAD_DEPLOYMENT = 'DEPLOYMENT_FILE_BAD'
USAGE = 'USAGE'
NOT_WRITTEN = 'OUTPUT_NOT_WRITTEN'

_BY_HANDLE = ('alive', 'signal')
_WORD = re.compile(r'[A-Za-z0-9_-]{1,64}\Z')


class _Parser(argparse.ArgumentParser):
    def error(self, message):
        raise client.SpawnerError(USAGE, message)


def _parser():
    top = _Parser(prog='spawner-run', allow_abbrev=False)
    subs = top.add_subparsers(dest='command', required=True)
    subs.add_parser('mode')
    subs.add_parser('workers', allow_abbrev=False).add_argument(
        '--ticket')
    for name in _BY_HANDLE:  # named in the usage text; `_parse` reads them
        subs.add_parser(name)
    job = subs.add_parser('job', allow_abbrev=False)
    job.add_argument('--status-fd', type=int, required=True)
    job.add_argument('--cwd', required=True)
    job.add_argument('--timeout', type=int, required=True)
    job.add_argument('--env', action='append', default=[])
    return top


def _parse(argv):
    if argv[:1] and argv[0] in _BY_HANDLE:
        # By hand: a handle may start with a dash.
        want = 2 if argv[0] == 'alive' else 3
        if (len(argv) != want or not _WORD.match(argv[1])
                or argv[2:] not in ([], ['INT'], ['TERM'], ['KILL'])):
            raise client.SpawnerError(
                USAGE, 'alive HANDLE, or signal HANDLE INT|TERM|KILL')
        return argparse.Namespace(command=argv[0], handle=argv[1],
                                  signal=(argv[2:] or [None])[0])
    args = _parser().parse_args(argv)
    if args.command == 'workers' and args.ticket is not None \
            and not _WORD.match(args.ticket):
        raise client.SpawnerError(USAGE, '--ticket is not a ticket id')
    return args


class _Spawner:
    """The spawner of this deployment."""

    def __init__(self, deployment, server_uid):
        if deployment.state == assurance.BAD:
            raise client.SpawnerError(BAD_DEPLOYMENT, deployment.code)
        if not deployment.two_user:
            raise client.SpawnerError(NOT_TWO_USER)
        self._socket = deployment.data.get('spawner_socket')
        self._uid = server_uid

    def call(self, request, **fields):
        return client.call(self._socket, dict(fields, request=request),
                           server_uid=self._uid)

    def job(self, *args):
        return spawner_backend.SpawnerBackend(
            self._socket, None, server_uid=self._uid).job(*args)


def _workers(spawner, ticket):
    lines = []
    for row in client.field(spawner.call('held'), 'handles', list):
        if not isinstance(row, dict):
            raise client.SpawnerError(client.BAD_REPLY, 'handles')
        if (row.get('kind') != 'worker' or row.get('state') == 'exited'
                or (ticket and row.get('ticket') != ticket)):
            continue
        words = [client.field(row, 'ticket', str),
                 client.field(row, 'handle', str)]
        if not all(_WORD.match(w) for w in words):
            raise client.SpawnerError(client.BAD_REPLY, 'handles')
        lines.append('%s %s %d %d\n' % (
            *words, client.field(row, 'pid', int, 2),
            client.field(row, 'generation', int, 0)))
    sys.stdout.write(''.join(lines))
    return OK


def _by_handle(spawner, args):
    try:
        if args.command == 'alive':
            yes = client.field(spawner.call('alive', handle=args.handle),
                               'alive', bool)
        else:
            yes = client.field(
                spawner.call('signal', handle=args.handle,
                             signal=args.signal), 'sent', bool)
    except client.SpawnerError as exc:
        if exc.code != 'NO_SUCH_HANDLE':
            raise
        yes = False
    return OK if yes else GONE


def _write_all(fd, data):
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]


def _one_line(text):
    return ''.join(c if c.isprintable() else '?' for c in str(text))


def _report(fd, result, error='', detail='', kind='', code='', late=False,
            cut=(False, False)):
    rows = (('ERROR', error), ('DETAIL', _one_line(detail)),
            ('EXIT_TYPE', kind), ('EXIT_CODE', code),
            ('TIMED_OUT', int(late)), ('STDOUT_TRUNCATED', int(cut[0])),
            ('STDERR_TRUNCATED', int(cut[1])), ('RESULT', result),
            ('STATUS', 'end'))
    _write_all(fd, ''.join(f'SPAWNER_{n}={v}\n' for n, v in rows)
               .encode('utf-8', 'replace'))


def _job_request(args, argv, environ):
    """(argv, env, cwd, seconds), or SpawnerError before anything is sent."""
    if not argv or not os.path.isabs(argv[0]):
        raise client.SpawnerError(USAGE, 'PROGRAM is not an absolute path')
    if not os.path.isabs(args.cwd):
        raise client.SpawnerError(USAGE, '--cwd is not an absolute path')
    if not 1 <= args.timeout <= 600:
        raise client.SpawnerError(USAGE, '--timeout is not 1 to 600')
    for name in args.env:
        if client.never_sent(name):
            raise client.SpawnerError('ENV_REFUSED', name)
    return (argv, {n: environ[n] for n in args.env if n in environ},
            args.cwd, args.timeout)


def _job(spawner, args, argv):
    """Run the job. Raises SpawnerError, with nothing on the status yet."""
    reply = spawner.job(*_job_request(args, argv, os.environ))
    kind = client.field(reply, 'exit_type', str)
    code = client.field(reply, 'exit_code', int, 0)
    late = client.field(reply, 'timed_out', bool)
    cut = [client.field(reply, f'{n}_truncated', bool)
           for n in ('stdout', 'stderr')]
    if kind not in ('exit', 'signal') or code > (
            255 if kind == 'exit' else 127):
        raise client.SpawnerError(client.BAD_REPLY, 'exit_type')
    try:
        out, err = (base64.b64decode(client.field(reply, n, str),
                                     validate=True)
                    for n in ('stdout', 'stderr'))
    except (binascii.Error, ValueError):
        raise client.SpawnerError(client.BAD_REPLY, 'output') from None
    result, error, detail = 'timed-out' if late else 'exited', '', ''
    try:
        _write_all(1, out)
        _write_all(2, err)
    except OSError as exc:
        # The program has ended: how is not lost with its output.
        error, detail = NOT_WRITTEN, type(exc).__name__
        result = result if late else 'output-lost'
        _say(f'{error} ({detail})')
    _report(args.status_fd, result, error, detail, kind, code, late, cut)
    if error:
        return FAILED
    return code if kind == 'exit' else 128 + code


def _say(text):
    try:
        print(f'spawner-run: {_one_line(text)}', file=sys.stderr)
    except OSError:
        pass


def main(argv=None, deployment=None, server_uid=0):
    """Returns the exit code. `deployment` and `server_uid` are for tests;
    the command passes neither."""
    argv = list(sys.argv[1:] if argv is None else argv)
    program = []
    if argv[:1] == ['job'] and '--' in argv:
        cut = argv.index('--')
        argv, program = argv[:cut], argv[cut + 1:]
    args = None
    try:
        args = _parse(argv)
        if args.command == 'job':
            if args.status_fd < 3:
                args = None
                raise client.SpawnerError(USAGE, '--status-fd is below 3')
            try:
                os.fstat(args.status_fd)
            except OSError:
                args = None
                raise client.SpawnerError(
                    USAGE, '--status-fd is not open') from None
        if deployment is None:
            deployment = assurance.load()
        if args.command == 'mode':
            sys.stdout.write(f'two_user={int(deployment.two_user)}\n'
                             f'managed={int(deployment.managed)}\n')
            return OK
        spawner = _Spawner(deployment, server_uid)
        if args.command == 'job':
            return _job(spawner, args, program)
        if args.command == 'workers':
            return _workers(spawner, args.ticket)
        return _by_handle(spawner, args)
    except client.SpawnerError as exc:
        _say(exc.code + (f' ({exc.detail})' if exc.detail else ''))
        if args is not None and args.command == 'job':
            try:
                _report(args.status_fd,
                        'unknown' if client.may_have_run(exc) else 'not-run',
                        exc.code, exc.detail)
            except OSError:
                pass  # no status is `unknown`
        return FAILED
    except Exception as exc:  # noqa: BLE001 - never Python's own exit code 1
        _say(f'failed ({type(exc).__name__})')
        return FAILED
