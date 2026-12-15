"""The client side of the spawner protocol, version 1
(`docs/spawner-protocol.md`): one JSON line out, one JSON line back, over a
Unix stream socket.

Only the wire: limits, the reply check, the errors and what may be sent in
an environment. What fleetd does with the answers is `spawner_backend.py`.

Stdlib only. This module starts nothing and must not import
`fleetd.supervisor`.
"""

import errno
import fnmatch
import json
import re
import socket
import struct
import time

VERSION = 1
MAX_LINE = 65536

# Seconds a call may take, connect included.
TIMEOUT = 5.0
START_TIMEOUT = 15.0
PROBE_TIMEOUT = 65.0

PROBE_ITEMS = ('2', '3', '4', '5', '7', '9', '10', '11', '12', '13')

CAPTURE_NAME = re.compile(
    r'[A-Za-z0-9][A-Za-z0-9_-]{0,127}-gen[0-9]{1,9}\.(json|ndjson|stderr)\Z')
_ERROR_CODE = re.compile(r'[A-Z][A-Z0-9_]{0,63}\Z')

# The names the spawner never takes from a client (protocol page,
# "Environment"). The client removes them before it sends.
_SET_BY_SPAWNER = frozenset({'PATH', 'HOME', 'TMPDIR'})
_INJECTED = frozenset({'FLEET_WORKER_PID', 'FLEET_WORKER_START_TICKS'})
_STARTUP_NAMES = frozenset({'BASH_ENV', 'ENV'})
_STARTUP_PREFIXES = ('LD_', 'PYTHON')
_CREDENTIAL_NAMES = frozenset({
    'LINEAR_API_KEY', 'GITHUB_PERSONAL_ACCESS_TOKEN', 'GH_TOKEN',
    'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN',
})
_CREDENTIAL_PATTERNS = ('*SLACK*', '*SMTP*', '*DASHBOARD*TOKEN*',
                        '*DASHBOARD*SECRET*', 'FLEETD_*TOKEN*')

# Codes of this client, next to the spawner's own.
UNREACHABLE = 'SPAWNER_UNREACHABLE'
BAD_REPLY = 'SPAWNER_BAD_REPLY'
NOT_ROOT = 'SPAWNER_NOT_ROOT'
REQUEST_TOO_LONG = 'REQUEST_TOO_LONG'
EARLIER_START_OPEN = 'EARLIER_START_OPEN'  # its worker may still run
PROGRAM_NOT_FOUND = 'WORKER_PROGRAM_NOT_FOUND'  # nothing was sent

#: Codes of a failed start that go away without a person. Every other code
#: says that the request, the spawner's lists or the image is wrong.
TEMPORARY = frozenset({'STOPPING', 'LIMIT_REACHED', UNREACHABLE,
                       EARLIER_START_OPEN})

#: Codes by which the spawner says that a `ref` has no worker: it looked the
#: `ref` up, did not find it, and refused the start.
_NO_WORKER = frozenset({
    'START_FAILED', 'LIMIT_REACHED', 'EXECUTABLE_REFUSED', 'ENV_REFUSED',
    'CWD_REFUSED', 'CAPTURE_NAME_REFUSED', 'UNKNOWN_FIELD', 'MISSING_FIELD',
})


def no_worker(exc):
    """Whether this failure of a repeated `start` is a definite one."""
    return exc.code in _NO_WORKER or (
        exc.code == 'BAD_FIELD' and exc.detail != 'ref')


def may_have_run(exc):
    """Whether the process may have been started although its request
    failed: no whole reply came, the reply was no use, or the spawner failed
    inside (`INTERNAL`), which it may do after the fork."""
    return exc.unknown or exc.code in ('INTERNAL', BAD_REPLY)


_ERRNO = {
    UNREACHABLE: errno.ECONNREFUSED, BAD_REPLY: errno.EPROTO,
    PROGRAM_NOT_FOUND: errno.ENOENT,
    NOT_ROOT: errno.EPERM, REQUEST_TOO_LONG: errno.E2BIG,
    'PEER_REFUSED': errno.EPERM, 'EXECUTABLE_REFUSED': errno.EPERM,
    'ENV_REFUSED': errno.EPERM, 'CWD_REFUSED': errno.EPERM,
    'NO_SUCH_HANDLE': errno.ESRCH, 'LIMIT_REACHED': errno.EAGAIN,
}


class SpawnerError(OSError):
    """A refusal by the spawner, or no usable answer from it. An `OSError`,
    so every caller that handles a failed start handles this one.

    code:    the spawner's error code, or one of this module's.
    unknown: True when the request may have been carried out all the same
             (it was sent and no whole reply came back).
    """

    def __init__(self, code, detail='', unknown=False, timed_out=False):
        text = f'spawner: {code}' + (f' ({detail})' if detail else '')
        super().__init__(_ERRNO.get(code, errno.EPROTO), text)
        self.code = code
        self.detail = detail
        self.unknown = unknown
        self.timed_out = timed_out  # the spawner is there and does not answer


_ENV_NAME = re.compile('[A-Za-z_][A-Za-z0-9_]*')


def never_sent(name):
    """Whether the spawner refuses (or itself sets) `name`. A name that is
    no identifier is among them: bash exports a function as
    `BASH_FUNC_<name>%%`, and runs its text in the shell that imports it."""
    if not _ENV_NAME.fullmatch(name):
        return True
    if (name in _SET_BY_SPAWNER or name in _INJECTED
            or name in _STARTUP_NAMES or name in _CREDENTIAL_NAMES
            or name.startswith(_STARTUP_PREFIXES)):
        return True
    upper = name.upper()
    return any(fnmatch.fnmatchcase(upper, pattern)
               for pattern in _CREDENTIAL_PATTERNS)


def request_env(env):
    """`env` less the names the spawner never takes from a client."""
    return {name: str(value) for name, value in env.items()
            if not never_sent(name)}


def encode(fields):
    """One request line."""
    line = json.dumps(dict(fields, v=VERSION), separators=(',', ':'))
    data = line.encode('ascii') + b'\n'
    if len(data) > MAX_LINE:
        raise SpawnerError(REQUEST_TOO_LONG, str(fields.get('request')))
    return data


def decode(line):
    """The reply in `line`. Raises SpawnerError for an error reply and for
    anything that is not a version 1 reply."""
    try:
        reply = json.loads(line.decode('utf-8'))
    except (ValueError, RecursionError):
        raise SpawnerError(BAD_REPLY, 'not JSON', unknown=True) from None
    if not isinstance(reply, dict) or not isinstance(reply.get('ok'), bool):
        raise SpawnerError(BAD_REPLY, 'not a reply', unknown=True)
    if not reply['ok']:
        code = reply.get('error')
        if not isinstance(code, str) or not _ERROR_CODE.match(code):
            raise SpawnerError(BAD_REPLY, 'no error code')
        detail = reply.get('detail')
        detail = detail[:200] if isinstance(detail, str) else ''
        raise SpawnerError(code, ''.join(
            c if c.isprintable() else '?' for c in detail))
    if reply.get('v') != VERSION or isinstance(reply.get('v'), bool):
        raise SpawnerError(BAD_REPLY, 'version', unknown=True)
    return reply


def field(reply, name, kind, least=None):
    """`reply[name]`, checked. `kind` is `int`, `str`, `bool`, `dict` or
    `list`; an int is never a bool."""
    value = reply.get(name)
    if (not isinstance(value, kind)
            or (kind is int and isinstance(value, bool))
            or (least is not None and value < least)):
        raise SpawnerError(BAD_REPLY, name, unknown=True)
    return value


def call(path, fields, timeout=TIMEOUT, server_uid=None):
    """Send one request and return the checked reply.

    `server_uid`: the uid the server must run as (0 in a two-user image);
    None checks nothing. `timeout` bounds the whole call. Raises
    SpawnerError, and only that.
    """
    data = encode(fields)
    if not path:
        raise SpawnerError(UNREACHABLE, 'no socket path')
    sent = False
    sock = None
    end = time.monotonic() + timeout
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(timeout)
        sock.connect(str(path))
        if server_uid is not None:
            size = struct.calcsize('3i')
            _pid, uid, _gid = struct.unpack('3i', sock.getsockopt(
                socket.SOL_SOCKET, socket.SO_PEERCRED, size))
            if uid != server_uid:
                raise SpawnerError(NOT_ROOT)
        sent = True
        try:
            sock.sendall(data)
        except (BrokenPipeError, ConnectionResetError):
            pass  # refused before it was read: the reply says why
        got = bytearray()
        while b'\n' not in got:
            sock.settimeout(max(0.001, end - time.monotonic()))
            chunk = sock.recv(65536)
            if not chunk:
                raise SpawnerError(UNREACHABLE, 'closed with no reply',
                                   unknown=True)
            got += chunk
            if len(got) > MAX_LINE and b'\n' not in got[:MAX_LINE]:
                raise SpawnerError(BAD_REPLY, 'too long', unknown=True)
        return decode(bytes(got[:got.index(b'\n')]))
    except SpawnerError:
        raise
    except (OSError, ValueError) as exc:
        name = errno.errorcode.get(getattr(exc, 'errno', None) or 0,
                                   type(exc).__name__)
        raise SpawnerError(UNREACHABLE, name, unknown=sent,
                           timed_out=isinstance(exc, TimeoutError)) from None
    finally:
        if sock is not None:
            sock.close()
