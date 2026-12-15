"""Where fleetd's HTTP API listens (two-user-split, slice P8).

`FLEETD_LISTEN` picks the listener:

    unset, empty, `tcp`   TCP on `FLEETD_BIND`:`FLEETD_PORT`, as before this
                          module existed. Nothing here runs.
    `unix:<path>`         a Unix socket at the absolute path `<path>`. No TCP
                          port is opened.
    anything else         fleetd does not start. It never falls back to TCP.

Why a socket: with control and workers as two Linux users, a TCP port on
the loopback address is reachable by a worker, and a worker can bind the
port while fleetd is down and answer in its place. A socket file in the
control directory can be neither reached nor replaced by a worker.

The socket (`bind_unix`):

- **Mode.** It is bound inside a new folder of mode 0700 that fleetd owns,
  set to mode 0600 and put in listening state there, and only then given
  its final name. At no moment can another user connect to it, whatever
  the process umask is, and the umask is never changed (fleetd has other
  threads that create files).
- **Two starts at once.** The check below and the naming step run under a
  lock (`flock`) on the socket's folder, waited for at most `LOCK_TIMEOUT`
  seconds, so two starts never both read one socket file as stale. The
  naming step is a hard link, which never replaces a file: anything that
  appeared at the path since the check stops the start
  (`LISTEN_PATH_CHANGED`) and is left as it is.
- **A file already at the path.** Replaced only when it is a socket, is
  owned by fleetd's user, and a connection attempt is refused
  (`ECONNREFUSED`: no process listens). A live listener, a file of another
  kind, another owner, or an attempt that ends any other way (a timeout
  included): fleetd does not start and removes nothing.
- **Path length.** A Unix socket address holds at most 107 bytes. A longer
  path is refused by `parse` with `LISTEN_PATH_TOO_LONG`; it is never cut.
  The temporary name is reached through `/proc/self/fd`, so it does not
  count.

Every connection (`UnixHTTPServer.verify_request`): the kernel's record of
the peer (`SO_PEERCRED`) must name fleetd's own user id. Any other user, or
a peer that cannot be read, gets `403` and the request is never parsed. The
API speaks HTTP/1.0, one request per connection, so this is a check per
request. The token check on the POST routes is unchanged and comes after.

In a two-user deployment the self-check item `fleetd-socket`
(`socket_problem`) fails unless fleetd listens on a socket inside the
control directory that is still the file it bound, owned by fleetd's user,
with no group or other permission.

This is structure, not a security boundary, until the split is on and the
self-check passes on the built image.

Stdlib only. Linux only for the socket form.
"""

import errno
import fcntl
import http.server
import os
import secrets
import socket
import stat
import struct
import time
from collections import namedtuple

SETTING = 'FLEETD_LISTEN'
TCP = 'tcp'
UNIX = 'unix'
BAD = 'bad'

# `sun_path` is 108 bytes and ends with a NUL.
MAX_PATH_BYTES = 107
# Seconds one connection attempt to an existing socket file may take.
PROBE_TIMEOUT = 2.0
# Seconds a start waits for another start in the same folder.
LOCK_TIMEOUT = 10.0

_MESSAGES = {
    'LISTEN_VALUE_UNKNOWN':
        "the value must be 'tcp' or 'unix:<absolute path>'",
    'LISTEN_PATH_NOT_ABSOLUTE':
        'the socket path must be absolute',
    'LISTEN_PATH_NOT_PLAIN':
        "the socket path must be written without '.', '..', a doubled or "
        "trailing '/', or a control character",
    'LISTEN_PATH_TOO_LONG':
        f'the socket path is longer than {MAX_PATH_BYTES} bytes, the most a '
        f'Unix socket address holds; use a shorter folder',
    'LISTEN_PARENT_UNUSABLE':
        'the folder of the socket path cannot be opened or written',
    'LISTEN_PATH_NOT_A_SOCKET':
        'a file that is not a socket is at the socket path; it was left '
        'as it is',
    'LISTEN_SOCKET_NOT_OURS':
        'the socket file at the path belongs to another user; it was left '
        'as it is',
    'LISTEN_SOCKET_IN_USE':
        'another process listens on the socket',
    'LISTEN_SOCKET_UNPROVEN':
        'it could not be shown that no process listens on the socket file '
        'at the path; it was left as it is',
    'LISTEN_START_BUSY':
        'another fleetd is starting on a socket in the same folder',
    'LISTEN_PATH_CHANGED':
        'the file at the socket path changed while fleetd was starting; '
        'it was left as it is',
    'LISTEN_BIND_FAILED':
        'the socket could not be made',
    'LISTEN_NO_PEER_CHECK':
        'this system cannot tell which user connects to a socket',
}


class Listen(namedtuple('Listen', 'kind path code')):
    """`kind` is `tcp`, `unix` or `bad`; `path` the socket path (`unix`);
    `code` the refusal (`bad`)."""
    __slots__ = ()

    def describe(self):
        if self.kind == UNIX:
            return f'unix:{self.path}'
        return self.kind


class ListenError(OSError):
    """The socket cannot be used. `code` is a fixed word."""

    def __init__(self, code, detail=''):
        self.code = code
        text = f'{code}: {message(code)}'
        if detail:
            text += f' ({detail})'
        super().__init__(text)


def message(code):
    return _MESSAGES.get(code, 'the listener cannot be used')


def parse(value):
    """Read a `FLEETD_LISTEN` value. Never raises."""
    text = (value or '').strip() if isinstance(value, str) else ''
    if value is not None and not isinstance(value, str):
        return Listen(BAD, '', 'LISTEN_VALUE_UNKNOWN')
    if text in ('', TCP):
        return Listen(TCP, '', '')
    if not text.startswith('unix:'):
        return Listen(BAD, '', 'LISTEN_VALUE_UNKNOWN')
    path = text[len('unix:'):]
    if not path.startswith('/'):
        return Listen(BAD, '', 'LISTEN_PATH_NOT_ABSOLUTE')
    if (any(ord(ch) < 32 or ord(ch) == 127 for ch in path)
            or path.endswith('/') or os.path.normpath(path) != path
            or path.startswith('//')):
        return Listen(BAD, '', 'LISTEN_PATH_NOT_PLAIN')
    try:
        raw = os.fsencode(path)
    except (UnicodeError, ValueError):
        return Listen(BAD, '', 'LISTEN_PATH_NOT_PLAIN')
    if len(raw) > MAX_PATH_BYTES:
        return Listen(BAD, '', 'LISTEN_PATH_TOO_LONG')
    return Listen(UNIX, path, '')


def from_environ(environ=None):
    env = os.environ if environ is None else environ
    return parse(env.get(SETTING))


def peer_uid(conn):
    """The user id of the process at the other end of a connected Unix
    socket, from the kernel (`SO_PEERCRED`). Raises `OSError` when it
    cannot be read."""
    opt = getattr(socket, 'SO_PEERCRED', None)
    if opt is None:
        raise ListenError('LISTEN_NO_PEER_CHECK')
    size = struct.calcsize('3i')
    raw = conn.getsockopt(socket.SOL_SOCKET, opt, size)
    if len(raw) != size:
        raise ListenError('LISTEN_NO_PEER_CHECK')
    _pid, uid, _gid = struct.unpack('3i', raw)
    return uid


def _probe(parent_fd, name, timeout):
    """Whether a process listens on the socket file `name` in the folder
    `parent_fd`: True, False (refused: nobody listens), or None (not
    shown either way)."""
    probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        probe.settimeout(timeout)
        try:
            probe.connect(f'/proc/self/fd/{parent_fd}/{name}')
        except ConnectionRefusedError:
            return False
        except OSError:
            return None
        return True
    finally:
        probe.close()


def _check_existing(parent_fd, name, timeout):
    """Refuse unless the path is free or holds a socket of ours that no
    process listens on. Returns that stale socket's `(st_dev, st_ino)`,
    or None when the path is free."""
    try:
        st = os.lstat(name, dir_fd=parent_fd)
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise ListenError('LISTEN_SOCKET_UNPROVEN',
                          errno.errorcode.get(exc.errno, 'error'))
    if not stat.S_ISSOCK(st.st_mode):
        raise ListenError('LISTEN_PATH_NOT_A_SOCKET')
    if st.st_uid != os.geteuid():
        raise ListenError('LISTEN_SOCKET_NOT_OURS')
    live = _probe(parent_fd, name, timeout)
    if live is True:
        raise ListenError('LISTEN_SOCKET_IN_USE')
    if live is None:
        raise ListenError('LISTEN_SOCKET_UNPROVEN')
    return (st.st_dev, st.st_ino)


def _lock_folder(parent_fd, timeout):
    """Take the start lock on the socket's folder, so that two starts never
    both read one socket file as stale. Waits at most `timeout` seconds.
    The lock goes when the descriptor is closed."""
    deadline = time.monotonic() + timeout
    while True:
        try:
            fcntl.flock(parent_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return
        except BlockingIOError:
            if time.monotonic() >= deadline:
                raise ListenError('LISTEN_START_BUSY')
            time.sleep(0.05)
        except OSError as exc:
            raise ListenError('LISTEN_PARENT_UNUSABLE',
                              errno.errorcode.get(exc.errno, 'error'))


def _retire_stale(parent_fd, name, stale, tmp_fd):
    """Move the stale socket `stale` out of the way, into our private
    folder, and remove it there. When the file at the name is no longer
    that socket, it is put back and the start is refused."""
    os.rename(name, 'old', src_dir_fd=parent_fd, dst_dir_fd=tmp_fd)
    st = os.lstat('old', dir_fd=tmp_fd)
    if (st.st_dev, st.st_ino) == stale and stat.S_ISSOCK(st.st_mode):
        os.unlink('old', dir_fd=tmp_fd)
        return
    # Not the file that was checked: it is not ours to remove.
    os.rename('old', name, src_dir_fd=tmp_fd, dst_dir_fd=parent_fd)
    raise ListenError('LISTEN_PATH_CHANGED')


def bind_unix(sock, path, backlog=5, probe_timeout=PROBE_TIMEOUT,
              lock_timeout=LOCK_TIMEOUT):
    """Bind the unbound `AF_UNIX` socket `sock` at `path`, listening, mode
    0600, with no moment at which another user can connect. Returns the
    socket file's `(st_dev, st_ino)`. Raises `ListenError`; on a failure
    nothing of ours is left behind and a file that was at the path is
    untouched.

    The check of a file already at the path and the step that gives the
    socket its name run under a lock on the folder, and that step never
    replaces a file: the new socket is linked to the name, which fails
    when anything is there."""
    listen = parse(f'unix:{path}')
    if listen.kind != UNIX:
        raise ListenError(listen.code)
    parent, name = os.path.split(path)
    try:
        parent_fd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY
                            | os.O_CLOEXEC)
    except OSError as exc:
        raise ListenError('LISTEN_PARENT_UNUSABLE',
                          errno.errorcode.get(exc.errno, 'error'))
    tmp_name = f'.{name}.{os.getpid()}.{secrets.token_hex(6)}'
    tmp_fd = None
    made_dir = False
    made_sock = False
    try:
        _lock_folder(parent_fd, lock_timeout)
        stale = _check_existing(parent_fd, name, probe_timeout)
        try:
            os.mkdir(tmp_name, 0o700, dir_fd=parent_fd)
            made_dir = True
            tmp_fd = os.open(tmp_name, os.O_RDONLY | os.O_DIRECTORY
                             | os.O_NOFOLLOW | os.O_CLOEXEC,
                             dir_fd=parent_fd)
            st = os.fstat(tmp_fd)
            if st.st_uid != os.geteuid():
                raise ListenError('LISTEN_PARENT_UNUSABLE', 'owner')
            # mkdir's mode can only lose bits to the umask; say it again.
            os.fchmod(tmp_fd, 0o700)
        except ListenError:
            raise
        except OSError as exc:
            raise ListenError('LISTEN_PARENT_UNUSABLE',
                              errno.errorcode.get(exc.errno, 'error'))
        try:
            sock.bind(f'/proc/self/fd/{tmp_fd}/s')
            made_sock = True
            # Nobody else can enter the folder, so the name is ours.
            os.chmod('s', 0o600, dir_fd=tmp_fd)
            st = os.lstat('s', dir_fd=tmp_fd)
            if (not stat.S_ISSOCK(st.st_mode) or st.st_uid != os.geteuid()
                    or stat.S_IMODE(st.st_mode) & 0o077):
                raise ListenError('LISTEN_BIND_FAILED', 'mode')
            sock.listen(backlog)
            if stale is not None:
                _retire_stale(parent_fd, name, stale, tmp_fd)
            try:
                # A link never replaces: a file that appeared at the name
                # since the check stops the start.
                os.link('s', name, src_dir_fd=tmp_fd, dst_dir_fd=parent_fd)
            except FileExistsError:
                raise ListenError('LISTEN_PATH_CHANGED')
        except ListenError:
            raise
        except OSError as exc:
            raise ListenError('LISTEN_BIND_FAILED',
                              errno.errorcode.get(exc.errno, 'error'))
        return (st.st_dev, st.st_ino)
    finally:
        if tmp_fd is not None:
            if made_sock:
                # The name in our folder; the socket keeps its final name.
                try:
                    os.unlink('s', dir_fd=tmp_fd)
                except OSError:
                    pass
            os.close(tmp_fd)
        if made_dir:
            try:
                os.rmdir(tmp_name, dir_fd=parent_fd)
            except OSError:
                pass
        # Closing the descriptor ends the start lock.
        os.close(parent_fd)


def remove_if_ours(path, ident):
    """Remove the socket file at `path` when it is still the one with the
    identity `ident` (`bind_unix`'s result). A newer fleetd's socket at the
    same path is left alone."""
    try:
        st = os.lstat(path)
        if stat.S_ISSOCK(st.st_mode) and (st.st_dev, st.st_ino) == ident:
            os.unlink(path)
            return True
    except OSError:
        pass
    return False


def _inside(path, folder):
    try:
        real = os.path.realpath(path)
        top = os.path.realpath(folder)
    except (OSError, ValueError):
        return False
    return top != '/' and real.startswith(top.rstrip('/') + '/')


def socket_problem(listen, ident, control_root):
    """'' when fleetd's listener is a Unix socket that is safe for a
    two-user deployment, else a fixed code (the self-check item
    `fleetd-socket`).

    `listen`: fleetd's `Listen`; `ident`: the bound socket's identity, None
    when no socket server runs; `control_root`: the control directory, or
    '' when `FLEET_CONTROL_STATE_DIR` is not set."""
    if listen is None or listen.kind != UNIX:
        return 'FLEETD_NOT_ON_SOCKET'
    if ident is None:
        return 'FLEETD_SOCKET_NOT_LISTENING'
    if not control_root or not _inside(os.path.dirname(listen.path) + '/x',
                                       str(control_root)):
        return 'FLEETD_SOCKET_OUTSIDE_CONTROL_DIR'
    try:
        st = os.lstat(listen.path)
    except OSError:
        return 'FLEETD_SOCKET_REPLACED'
    if not stat.S_ISSOCK(st.st_mode) or (st.st_dev, st.st_ino) != ident:
        return 'FLEETD_SOCKET_REPLACED'
    if st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) & 0o077:
        return 'FLEETD_SOCKET_MODE'
    if getattr(socket, 'SO_PEERCRED', None) is None:
        return 'FLEETD_SOCKET_NO_PEER_CHECK'
    return ''


_REFUSAL_BODY = b'{"error": "peer user refused"}'
_REFUSAL = (b'HTTP/1.0 403 Forbidden\r\n'
            b'Content-Type: application/json\r\n'
            b'Content-Length: ' + str(len(_REFUSAL_BODY)).encode() + b'\r\n'
            b'Connection: close\r\n\r\n' + _REFUSAL_BODY)


class UnixHTTPServer(http.server.HTTPServer):
    """`http.server.HTTPServer` on a Unix socket, with the peer check.

    `peer_uid` is the function that reads a connection's user id; a test
    replaces it on the instance. `refused` counts refused connections.
    """

    address_family = socket.AF_UNIX
    allow_reuse_address = False

    def __init__(self, path, handler):
        self.listen_path = path
        self.socket_id = None
        self.refused = 0
        self.peer_uid = peer_uid
        if getattr(socket, 'SO_PEERCRED', None) is None:
            raise ListenError('LISTEN_NO_PEER_CHECK')
        super().__init__(path, handler, bind_and_activate=False)
        try:
            self.socket_id = bind_unix(self.socket, path,
                                       self.request_queue_size)
        except BaseException:
            self.socket.close()
            raise
        self.server_name = 'fleetd'
        self.server_port = 0

    def get_request(self):
        conn, _ = self.socket.accept()
        # A Unix peer has no address; the handler base class wants a pair.
        return conn, ('unix', 0)

    def verify_request(self, request, client_address):
        try:
            uid = self.peer_uid(request)
        except Exception:  # noqa: BLE001 - an unread peer is refused
            uid = None
        if uid is not None and uid == os.geteuid():
            return True
        self.refused += 1
        try:
            # Answer, then take what the peer still sends (a body that
            # follows its headers) until it closes, so that the peer reads
            # the answer and not a reset or a broken pipe. Bounded: 64 KiB
            # and about half a second. Nothing read here is parsed.
            request.settimeout(0.2)
            try:
                request.recv(65536)
            except OSError:
                pass
            request.sendall(_REFUSAL)
            request.shutdown(socket.SHUT_WR)
            left = 65536
            deadline = time.monotonic() + 0.3
            while left > 0 and time.monotonic() < deadline:
                data = request.recv(min(left, 65536))
                if not data:
                    break
                left -= len(data)
        except OSError:
            pass
        return False

    def server_close(self):
        super().server_close()
        if self.socket_id is not None:
            remove_if_ours(self.listen_path, self.socket_id)
            self.socket_id = None
