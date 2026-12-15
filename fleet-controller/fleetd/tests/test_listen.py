"""fleetd's HTTP API on a Unix socket (two-user-split P8, `fleetd/listen.py`).

Hermetic half of the port-takeover test (S2): with `FLEETD_LISTEN=unix:<path>`
fleetd opens no TCP port, the socket is never connectable by another user
(mode 0600 from the first moment it has its name), a file already at the
path is replaced only when no process listens on it, a path too long for a
socket address is refused, and a connection from another user id is
answered 403 before the request is parsed. The token check on the POST
routes still applies on the socket.

The default-path proof: with the setting unset the listener is the same
`http.server.HTTPServer` on TCP as before and `GET /health` has no new key
(`test_supervisor.py`, `test_http_control_auth.py` and
`test_worker_status_api.py` are unchanged).

Run:
    python -m pytest fleet-controller/fleetd/tests/test_listen.py -v
"""

import http.client
import http.server
import io
import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import __main__ as main_mod  # noqa: E402
from fleetd import assurance as a  # noqa: E402
from fleetd import listen  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests.test_supervisor import (  # noqa: E402
    _child_env, _find_free_port,
)

TOKEN_HEADER = 'X-Fleetd-Token'


class _UnixConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout=5):
        super().__init__('fleetd', timeout=timeout)
        self._path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self._path)


def _request(path, method='GET', url='/health', body=None, headers=None):
    conn = _UnixConnection(path)
    try:
        conn.request(method, url, body=body, headers=headers or {})
        resp = conn.getresponse()
        data = resp.read()
    finally:
        conn.close()
    try:
        return resp.status, json.loads(data)
    except (json.JSONDecodeError, ValueError):
        return resp.status, None


def _stale_socket(path):
    """A socket file nobody listens on: what a killed fleetd leaves."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(str(path))
    s.close()


class _Tmp(unittest.TestCase):
    def setUp(self):
        # A socket path holds 107 bytes: a deep TMPDIR leaves no room.
        base = tempfile.gettempdir()
        self.root = Path(tempfile.mkdtemp(
            prefix='fl-', dir=base if len(os.fsencode(base)) <= 40
            else '/tmp'))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.path = str(self.root / 'fleetd.sock')

    def new_socket(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(s.close)
        return s


class ParseTest(unittest.TestCase):
    def test_unset_empty_and_tcp_are_tcp(self):
        for value in (None, '', '  ', 'tcp'):
            self.assertEqual(listen.parse(value), listen.Listen('tcp', '', ''))

    def test_unix_path(self):
        self.assertEqual(listen.parse('unix:/run/c/fleetd.sock'),
                         listen.Listen('unix', '/run/c/fleetd.sock', ''))

    def test_refusals(self):
        cases = {
            'udp:1': 'LISTEN_VALUE_UNKNOWN',
            '/run/fleetd.sock': 'LISTEN_VALUE_UNKNOWN',
            '127.0.0.1:21001': 'LISTEN_VALUE_UNKNOWN',
            'unix:': 'LISTEN_PATH_NOT_ABSOLUTE',
            'unix:fleetd.sock': 'LISTEN_PATH_NOT_ABSOLUTE',
            # The abstract namespace has no file and no mode.
            'unix:@fleetd': 'LISTEN_PATH_NOT_ABSOLUTE',
            'unix:/a/../b.sock': 'LISTEN_PATH_NOT_PLAIN',
            'unix:/a//b.sock': 'LISTEN_PATH_NOT_PLAIN',
            'unix:/a/b/': 'LISTEN_PATH_NOT_PLAIN',
            'unix://a/b': 'LISTEN_PATH_NOT_PLAIN',
            'unix:/a/b\nc': 'LISTEN_PATH_NOT_PLAIN',
            'unix:/' + 'a' * 107: 'LISTEN_PATH_TOO_LONG',
        }
        for value, code in cases.items():
            got = listen.parse(value)
            self.assertEqual((got.kind, got.code), ('bad', code), value)

    def test_length_limit_is_in_bytes_and_exact(self):
        self.assertEqual(listen.parse('unix:/' + 'a' * 106).kind, 'unix')
        self.assertEqual(listen.parse('unix:/' + 'é' * 53).kind, 'unix')
        self.assertEqual(listen.parse('unix:/' + 'é' * 54).code,
                         'LISTEN_PATH_TOO_LONG')

    def test_not_a_string(self):
        self.assertEqual(listen.parse(5).kind, 'bad')

    def test_every_code_has_a_message(self):
        self.assertNotEqual(listen.message('LISTEN_PATH_TOO_LONG'),
                            listen.message('NO_SUCH_CODE'))
        self.assertIn('107', listen.message('LISTEN_PATH_TOO_LONG'))


class BindTest(_Tmp):
    def test_mode_is_0600_under_an_open_umask(self):
        old = os.umask(0)
        self.addCleanup(os.umask, old)
        ident = listen.bind_unix(self.new_socket(), self.path)
        st = os.lstat(self.path)
        self.assertTrue(stat.S_ISSOCK(st.st_mode))
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)
        self.assertEqual((st.st_dev, st.st_ino), ident)
        self.assertEqual(os.umask(0), 0, 'the umask was changed')

    def test_socket_is_private_and_listening_before_it_has_its_name(self):
        """When it gets its name the socket is already 0600, in a 0700
        folder of ours, and accepts a connection: no moment of another
        mode, and no moment at which a second fleetd would read it as
        stale."""
        seen = {}
        real = os.link

        def spy(src, dst, *, src_dir_fd=None, dst_dir_fd=None):
            st = os.lstat(src, dir_fd=src_dir_fd)
            seen['mode'] = stat.S_IMODE(st.st_mode)
            seen['dir_mode'] = stat.S_IMODE(os.fstat(src_dir_fd).st_mode)
            seen['final_exists'] = os.path.lexists(self.path)
            probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                probe.connect(f'/proc/self/fd/{src_dir_fd}/{src}')
                seen['listening'] = True
            finally:
                probe.close()
            return real(src, dst, src_dir_fd=src_dir_fd,
                        dst_dir_fd=dst_dir_fd)

        old = os.umask(0)
        self.addCleanup(os.umask, old)
        with mock.patch.object(listen.os, 'link', spy):
            listen.bind_unix(self.new_socket(), self.path)
        self.assertEqual(seen, {'mode': 0o600, 'dir_mode': 0o700,
                                'final_exists': False, 'listening': True})

    def test_nothing_else_is_left_in_the_folder(self):
        listen.bind_unix(self.new_socket(), self.path)
        self.assertEqual(os.listdir(self.root), ['fleetd.sock'])

    def test_stale_socket_is_replaced(self):
        _stale_socket(self.path)
        before = os.lstat(self.path).st_ino
        ident = listen.bind_unix(self.new_socket(), self.path)
        self.assertEqual(os.lstat(self.path).st_ino, ident[1])
        self.assertNotEqual(before, ident[1])
        self.assertEqual(os.listdir(self.root), ['fleetd.sock'])

    def test_live_listener_is_never_replaced(self):
        first = self.new_socket()
        ident = listen.bind_unix(first, self.path)
        with self.assertRaises(listen.ListenError) as ctx:
            listen.bind_unix(self.new_socket(), self.path)
        self.assertEqual(ctx.exception.code, 'LISTEN_SOCKET_IN_USE')
        st = os.lstat(self.path)
        self.assertEqual((st.st_dev, st.st_ino), ident)
        self.assertEqual(os.listdir(self.root), ['fleetd.sock'])
        # The first listener still answers.
        probe = self.new_socket()
        probe.connect(self.path)

    def test_unanswered_probe_is_not_proof(self):
        """A probe that ends any other way than "refused" (here: a timeout)
        never counts as "nobody listens"."""
        _stale_socket(self.path)
        before = os.lstat(self.path).st_ino
        with mock.patch.object(listen, '_probe', return_value=None):
            with self.assertRaises(listen.ListenError) as ctx:
                listen.bind_unix(self.new_socket(), self.path)
        self.assertEqual(ctx.exception.code, 'LISTEN_SOCKET_UNPROVEN')
        self.assertEqual(os.lstat(self.path).st_ino, before)

    def test_probe_reads_refused_as_stale_and_accept_as_live(self):
        _stale_socket(self.path)
        fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        self.assertIs(listen._probe(fd, 'fleetd.sock', 1), False)
        self.assertIsNone(listen._probe(fd, 'missing.sock', 1))
        os.unlink(self.path)
        listen.bind_unix(self.new_socket(), self.path)
        self.assertIs(listen._probe(fd, 'fleetd.sock', 1), True)

    def test_other_file_at_the_path_is_left_alone(self):
        for make in (lambda: Path(self.path).write_text('keep'),
                     lambda: os.mkdir(self.path),
                     lambda: os.symlink('/nowhere', self.path)):
            make()
            with self.assertRaises(listen.ListenError) as ctx:
                listen.bind_unix(self.new_socket(), self.path)
            self.assertEqual(ctx.exception.code, 'LISTEN_PATH_NOT_A_SOCKET')
            self.assertTrue(os.path.lexists(self.path))
            self.assertEqual(os.listdir(self.root), ['fleetd.sock'])
            if os.path.isdir(self.path) and not os.path.islink(self.path):
                os.rmdir(self.path)
            else:
                os.unlink(self.path)

    def test_socket_of_another_user_is_left_alone(self):
        _stale_socket(self.path)
        with mock.patch.object(listen.os, 'geteuid',
                               return_value=os.geteuid() + 1):
            with self.assertRaises(listen.ListenError) as ctx:
                listen._check_existing(
                    os.open(self.root, os.O_RDONLY | os.O_DIRECTORY),
                    'fleetd.sock', 1)
        self.assertEqual(ctx.exception.code, 'LISTEN_SOCKET_NOT_OURS')
        self.assertTrue(os.path.lexists(self.path))

    def test_missing_folder(self):
        with self.assertRaises(listen.ListenError) as ctx:
            listen.bind_unix(self.new_socket(), str(self.root / 'no' / 's'))
        self.assertEqual(ctx.exception.code, 'LISTEN_PARENT_UNUSABLE')

    def test_too_long_path_is_refused_not_cut(self):
        deep = self.root / ('d' * 100)
        deep.mkdir()
        path = str(deep / 'fleetd.sock')
        self.assertGreater(len(os.fsencode(path)), listen.MAX_PATH_BYTES)
        with self.assertRaises(listen.ListenError) as ctx:
            listen.bind_unix(self.new_socket(), path)
        self.assertEqual(ctx.exception.code, 'LISTEN_PATH_TOO_LONG')
        self.assertEqual(os.listdir(deep), [])

    def test_longest_path_binds(self):
        """The temporary name is longer than the limit; it does not count."""
        room = listen.MAX_PATH_BYTES - len(os.fsencode(str(self.root))) - 2
        self.assertGreater(room, 12, 'the scratch folder is too deep')
        deep = self.root / ('d' * (room - 1))
        deep.mkdir()
        path = str(deep / 's')
        self.assertEqual(len(os.fsencode(path)), listen.MAX_PATH_BYTES)
        listen.bind_unix(self.new_socket(), path)
        probe = self.new_socket()
        probe.connect(path)

    def test_failed_bind_leaves_nothing(self):
        with mock.patch.object(listen.os, 'link',
                               side_effect=OSError(5, 'no')):
            with self.assertRaises(listen.ListenError) as ctx:
                listen.bind_unix(self.new_socket(), self.path)
        self.assertEqual(ctx.exception.code, 'LISTEN_BIND_FAILED')
        self.assertEqual(os.listdir(self.root), [])

    def test_two_starts_on_one_stale_socket(self):
        """The forced interleaving: the first start has read the socket
        file as stale and is held there; the second start begins. Without
        the lock both would bind. With it the second waits, then finds a
        live listener."""
        import threading
        _stale_socket(self.path)
        checked = threading.Event()
        go_on = threading.Event()
        real_mkdir = os.mkdir
        first_thread = threading.current_thread()

        def held_mkdir(*args, **kw):
            # mkdir is the first step after the check.
            if threading.current_thread() is not first_thread:
                checked.set()
                go_on.wait(10)
            return real_mkdir(*args, **kw)

        result = {}

        def first():
            try:
                result['first'] = listen.bind_unix(self.new_socket(),
                                                   self.path)
            except listen.ListenError as exc:
                result['first'] = exc.code

        with mock.patch.object(listen.os, 'mkdir', held_mkdir):
            worker = threading.Thread(target=first)
            worker.start()
            self.assertTrue(checked.wait(10))
            # The second start cannot get past the lock while the first
            # is between its check and its naming step.
            with self.assertRaises(listen.ListenError) as ctx:
                listen.bind_unix(self.new_socket(), self.path,
                                 lock_timeout=0.3)
            self.assertEqual(ctx.exception.code, 'LISTEN_START_BUSY')
            # With time to wait it goes on after the first, and refuses.
            second = {}

            def late():
                try:
                    listen.bind_unix(self.new_socket(), self.path)
                    second['code'] = 'bound'
                except listen.ListenError as exc:
                    second['code'] = exc.code
            waiter = threading.Thread(target=late)
            waiter.start()
            time.sleep(0.2)
            go_on.set()
            worker.join(10)
            waiter.join(10)
        self.assertIsInstance(result['first'], tuple)
        self.assertEqual(second['code'], 'LISTEN_SOCKET_IN_USE')
        st = os.lstat(self.path)
        self.assertEqual((st.st_dev, st.st_ino), result['first'])
        self.assertEqual(os.listdir(self.root), ['fleetd.sock'])

    def test_lock_is_released_after_a_start_and_after_a_refusal(self):
        first = self.new_socket()
        listen.bind_unix(first, self.path)
        for _ in range(2):
            with self.assertRaises(listen.ListenError) as ctx:
                listen.bind_unix(self.new_socket(), self.path,
                                 lock_timeout=0.2)
            self.assertEqual(ctx.exception.code, 'LISTEN_SOCKET_IN_USE')

    def _after_check(self, act):
        """Run `act` once, right after the check of the path."""
        real_mkdir = os.mkdir

        def mkdir(*args, **kw):
            act()
            return real_mkdir(*args, **kw)
        return mock.patch.object(listen.os, 'mkdir', mkdir)

    def test_file_that_appears_at_a_free_path_is_not_replaced(self):
        with self._after_check(lambda: Path(self.path).write_text('keep')):
            with self.assertRaises(listen.ListenError) as ctx:
                listen.bind_unix(self.new_socket(), self.path)
        self.assertEqual(ctx.exception.code, 'LISTEN_PATH_CHANGED')
        self.assertEqual(Path(self.path).read_text(), 'keep')
        self.assertEqual(os.listdir(self.root), ['fleetd.sock'])

    def test_file_that_takes_the_place_of_the_stale_socket_is_kept(self):
        _stale_socket(self.path)

        def swap():
            os.unlink(self.path)
            Path(self.path).write_text('keep')
        with self._after_check(swap):
            with self.assertRaises(listen.ListenError) as ctx:
                listen.bind_unix(self.new_socket(), self.path)
        self.assertEqual(ctx.exception.code, 'LISTEN_PATH_CHANGED')
        self.assertEqual(Path(self.path).read_text(), 'keep')
        self.assertEqual(os.listdir(self.root), ['fleetd.sock'])

    def test_remove_if_ours(self):
        ident = listen.bind_unix(self.new_socket(), self.path)
        self.assertFalse(listen.remove_if_ours(self.path, (0, 0)))
        self.assertTrue(os.path.lexists(self.path))
        self.assertTrue(listen.remove_if_ours(self.path, ident))
        self.assertFalse(os.path.lexists(self.path))


class _Served(_Tmp):
    """A `HealthServer` on a socket in the state directory."""

    def setUp(self):
        super().setUp()
        self.state = self.root / 'state'
        self.state.mkdir()
        self.path = str(self.state / 'fleetd.sock')
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(out):
            self.sup = sup_mod.Supervisor(
                state_dir=str(self.state),
                pidfile=str(self.state / 'test.pid'),
                port=0, spawn_enabled=False, listen=f'unix:{self.path}')
        self.server = sup_mod.HealthServer('127.0.0.1', 0,
                                           listen=self.sup._listen)
        self.server.start(self.sup)
        self.addCleanup(self.server.shutdown)
        self.sup._health_server = self.server


class ServerTest(_Served):
    def test_own_user_is_answered(self):
        status, payload = _request(self.path)
        self.assertEqual(status, 200)
        self.assertEqual(payload['listen'], {
            'kind': 'unix', 'path': self.path, 'peer_refused': 0})
        self.assertIn('workers', payload)

    def test_peer_check_reads_the_kernel_record(self):
        a_side, b_side = socket.socketpair(socket.AF_UNIX,
                                           socket.SOCK_STREAM)
        self.addCleanup(a_side.close)
        self.addCleanup(b_side.close)
        self.assertEqual(listen.peer_uid(a_side), os.geteuid())

    def test_other_user_is_refused_before_the_request_is_read(self):
        self.server._httpd.peer_uid = lambda conn: os.geteuid() + 1
        with mock.patch.object(sup_mod.HealthHandler, 'do_GET') as get, \
                mock.patch.object(sup_mod.HealthHandler, 'do_POST') as post:
            status, payload = _request(self.path)
            self.assertEqual(status, 403)
            self.assertEqual(payload, {'error': 'peer user refused'})
            token = (self.state / 'fleetd-default-http.token').read_text()
            status, _ = _request(
                self.path, 'POST', '/stop', b'{"epic_id": "E-1"}',
                {'Content-Type': 'application/json',
                 TOKEN_HEADER: token.strip()})
            self.assertEqual(status, 403)
        get.assert_not_called()
        post.assert_not_called()
        self.assertFalse((self.state / 'stop-E-1.json').exists())
        self.assertEqual(self.server.peer_refused(), 2)

    def test_root_is_not_fleetd(self):
        if os.geteuid() == 0:
            self.skipTest('runs as root')
        self.server._httpd.peer_uid = lambda conn: 0
        self.assertEqual(_request(self.path)[0], 403)

    def test_unreadable_peer_is_refused(self):
        def broken(conn):
            raise OSError('no record')
        self.server._httpd.peer_uid = broken
        self.assertEqual(_request(self.path)[0], 403)

    def test_every_connection_is_checked(self):
        uids = [os.geteuid(), os.geteuid() + 1, os.geteuid()]
        self.server._httpd.peer_uid = lambda conn: uids.pop(0)
        self.assertEqual([_request(self.path)[0] for _ in range(3)],
                         [200, 403, 200])

    def test_token_check_still_applies(self):
        body = b'{"epic_id": "E-1"}'
        json_type = {'Content-Type': 'application/json'}
        self.assertEqual(
            _request(self.path, 'POST', '/stop', body, json_type)[0], 401)
        self.assertEqual(
            _request(self.path, 'POST', '/stop', body,
                     dict(json_type, **{TOKEN_HEADER: 'wrong'}))[0], 401)
        self.assertEqual(
            _request(self.path, 'POST', '/stop', body,
                     dict(json_type, Origin='http://x',
                          **{TOKEN_HEADER: 'wrong'}))[0], 403)
        self.assertFalse((self.state / 'stop-E-1.json').exists())
        token = (self.state / 'fleetd-default-http.token').read_text()
        status, _ = _request(self.path, 'POST', '/stop', body,
                             dict(json_type, **{TOKEN_HEADER: token.strip()}))
        self.assertEqual(status, 200)

    def test_shutdown_removes_its_own_socket_only(self):
        self.server.shutdown()
        self.assertFalse(os.path.lexists(self.path))
        # A socket another fleetd put at the path after ours is not ours.
        server = sup_mod.HealthServer('127.0.0.1', 0, listen=self.sup._listen)
        server.start(self.sup)
        os.unlink(self.path)
        _stale_socket(self.path)
        server.shutdown()
        self.assertTrue(os.path.lexists(self.path))

    def test_second_server_on_the_same_socket_refuses(self):
        second = sup_mod.HealthServer('127.0.0.1', 0, listen=self.sup._listen)
        with self.assertRaises(listen.ListenError) as ctx:
            second.start(self.sup)
        self.assertEqual(ctx.exception.code, 'LISTEN_SOCKET_IN_USE')
        self.assertEqual(_request(self.path)[0], 200)

    def test_bad_value_never_becomes_tcp(self):
        server = sup_mod.HealthServer('127.0.0.1', 0,
                                      listen=listen.parse('unix:rel'))
        with self.assertRaises(listen.ListenError):
            server.start(self.sup)
        self.assertIsNone(server._httpd)


class DefaultPathTest(_Tmp):
    """Unset: the listener of before, and nothing new on `GET /health`."""

    def setUp(self):
        super().setUp()
        self.state = self.root / 'state'
        self.state.mkdir()

    def supervisor(self, **kw):
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(out):
            return sup_mod.Supervisor(
                state_dir=str(self.state),
                pidfile=str(self.state / 'test.pid'),
                port=0, spawn_enabled=False, **kw)

    def test_module_default_is_unset(self):
        if 'FLEETD_LISTEN' in os.environ:
            self.skipTest('FLEETD_LISTEN is set on this host')
        self.assertEqual(sup_mod.FLEETD_LISTEN, 'tcp')
        self.assertEqual(listen.parse(sup_mod.FLEETD_LISTEN),
                         listen.parse(None))

    def test_unset_is_the_tcp_server_of_before(self):
        with mock.patch.object(sup_mod, 'FLEETD_LISTEN', 'tcp'):
            sup = self.supervisor()
        self.assertEqual(sup._listen, listen.Listen('tcp', '', ''))
        for server in (sup_mod.HealthServer('127.0.0.1', 0),
                       sup_mod.HealthServer('127.0.0.1', 0,
                                            listen=sup._listen)):
            server.start(sup)
            try:
                self.assertIs(type(server._httpd), http.server.HTTPServer)
                self.assertEqual(server._httpd.socket.family, socket.AF_INET)
                self.assertIsNone(server.socket_id())
                port = server._httpd.server_address[1]
                self.assertEqual(server.describe(), f'127.0.0.1:{port}'
                                 if server._port else '127.0.0.1:0')
                conn = http.client.HTTPConnection('127.0.0.1', port,
                                                  timeout=5)
                conn.request('GET', '/health')
                payload = json.loads(conn.getresponse().read())
                conn.close()
                self.assertNotIn('listen', payload)
            finally:
                server.shutdown()
        self.assertEqual(
            sorted(p.name for p in self.state.iterdir()
                   if p.name.endswith('.sock')), [])

    def test_setting_is_read_when_no_argument_is_given(self):
        with mock.patch.object(sup_mod, 'FLEETD_LISTEN', 'unix:/c/f.sock'):
            self.assertEqual(self.supervisor()._listen.path, '/c/f.sock')
            # `--listen` wins over the setting.
            self.assertEqual(self.supervisor(listen='tcp')._listen.kind,
                             'tcp')


class SelfCheckItemTest(_Served):
    def problem(self, **over):
        args = dict(listen=self.sup._listen, ident=self.server.socket_id(),
                    control_root=str(self.state))
        args.update(over)
        return listen.socket_problem(args['listen'], args['ident'],
                                     args['control_root'])

    def test_passes_on_its_socket_in_the_control_directory(self):
        self.assertEqual(self.problem(), '')

    def test_tcp_fails(self):
        self.assertEqual(self.problem(listen=listen.parse('')),
                         'FLEETD_NOT_ON_SOCKET')
        self.assertEqual(self.problem(listen=None), 'FLEETD_NOT_ON_SOCKET')

    def test_no_server_fails(self):
        self.assertEqual(self.problem(ident=None),
                         'FLEETD_SOCKET_NOT_LISTENING')

    def test_outside_the_control_directory_fails(self):
        other = self.root / 'other'
        other.mkdir()
        self.assertEqual(self.problem(control_root=str(other)),
                         'FLEETD_SOCKET_OUTSIDE_CONTROL_DIR')
        # No control directory set at all.
        self.assertEqual(self.problem(control_root=''),
                         'FLEETD_SOCKET_OUTSIDE_CONTROL_DIR')
        # A name that only starts like the control directory.
        self.assertEqual(self.problem(control_root=str(self.state)[:-1]),
                         'FLEETD_SOCKET_OUTSIDE_CONTROL_DIR')

    def test_link_out_of_the_control_directory_fails(self):
        """The folder of the socket is judged by where it really is."""
        outside = self.root / 'outside'
        outside.mkdir()
        control = self.root / 'control'
        control.mkdir()
        os.symlink(outside, control / 'run')
        got = listen.parse(f'unix:{control}/run/fleetd.sock')
        ident = listen.bind_unix(self.new_socket(), got.path)
        self.assertEqual(listen.socket_problem(got, ident, str(control)),
                         'FLEETD_SOCKET_OUTSIDE_CONTROL_DIR')

    def test_replaced_or_removed_socket_fails(self):
        os.unlink(self.path)
        self.assertEqual(self.problem(), 'FLEETD_SOCKET_REPLACED')
        _stale_socket(self.path)
        self.assertEqual(self.problem(), 'FLEETD_SOCKET_REPLACED')

    def test_loosened_mode_fails(self):
        os.chmod(self.path, 0o660)
        self.assertEqual(self.problem(), 'FLEETD_SOCKET_MODE')

    def test_supervisor_fact(self):
        with mock.patch.dict(os.environ):
            os.environ.pop('FLEET_CONTROL_STATE_DIR', None)
            self.assertEqual(self.sup._self_check_listen(),
                             'FLEETD_SOCKET_OUTSIDE_CONTROL_DIR')
            os.environ['FLEET_CONTROL_STATE_DIR'] = str(self.state)
            self.assertEqual(self.sup._self_check_listen(), '')
            self.sup._health_server = None
            self.assertEqual(self.sup._self_check_listen(),
                             'FLEETD_SOCKET_NOT_LISTENING')
            with mock.patch.object(listen, 'socket_problem',
                                   side_effect=RuntimeError('x')):
                self.assertEqual(self.sup._self_check_listen(),
                                 'FLEETD_SOCKET_UNCHECKED')

    def test_supervisor_on_tcp_fails_the_item(self):
        out = io.StringIO()
        with redirect_stdout(out), redirect_stderr(out), \
                mock.patch.object(sup_mod, 'FLEETD_LISTEN', 'tcp'):
            sup = sup_mod.Supervisor(
                state_dir=str(self.state),
                pidfile=str(self.state / 'tcp.pid'),
                port=0, spawn_enabled=False)
        self.assertEqual(sup._self_check_listen(), 'FLEETD_NOT_ON_SOCKET')

    def test_item_is_last_and_fails_with_the_code(self):
        self.assertEqual(a.ITEMS[-1], 'fleetd-socket')
        self.assertIn('listen', a.Facts._fields)


class GateTest(unittest.TestCase):
    def test_unset_and_good_values_pass(self):
        self.assertEqual(main_mod.listen_gate(environ={}).kind, 'tcp')
        self.assertEqual(
            main_mod.listen_gate(environ={'FLEETD_LISTEN': 'unix:/c/s'}).path,
            '/c/s')
        self.assertEqual(
            main_mod.listen_gate('tcp', {'FLEETD_LISTEN': 'bad'}).kind, 'tcp')

    def test_bad_value_stops_the_start(self):
        for value in ('bad', 'unix:rel', 'unix:/' + 'a' * 200):
            err = io.StringIO()
            with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
                main_mod.listen_gate(environ={'FLEETD_LISTEN': value})
            self.assertEqual(ctx.exception.code, 1)
            self.assertIn('FLEETD_LISTEN cannot be used: LISTEN_',
                          err.getvalue())


class ProcessTest(_Tmp):
    """A real fleetd: on the socket it opens no TCP port."""

    def start(self, env_extra, port):
        state = self.root / 'state'
        state.mkdir(exist_ok=True)
        env = _child_env()
        env.pop('FLEETD_LISTEN', None)
        env.update({'FLEET_STARTUP_ENV_CHECK': 'false'}, **env_extra)
        for name in ('FLEET_CONTROL_STATE_DIR', 'FLEET_STATE_DIR'):
            env.pop(name, None)
        proc = subprocess.Popen(
            [sys.executable, '-m', 'fleet-controller.fleetd',
             '--state-dir', str(state), '--pidfile', str(state / 'f.pid'),
             '--port', str(port)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.addCleanup(self.stop, proc)
        return proc, state

    @staticmethod
    def stop(proc):
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)
        for stream in (proc.stdout, proc.stderr):
            if stream:
                stream.close()

    @staticmethod
    def tcp_open(port):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(1)
        try:
            return s.connect_ex(('127.0.0.1', port)) == 0
        finally:
            s.close()

    def test_socket_and_no_tcp_port(self):
        port = _find_free_port()
        path = str(self.root / 'state' / 'fleetd.sock')
        proc, state = self.start({'FLEETD_LISTEN': f'unix:{path}'}, port)
        deadline = time.time() + 60
        payload = None
        while time.time() < deadline and proc.poll() is None:
            if os.path.exists(path):
                try:
                    status, payload = _request(path)
                    if status == 200:
                        break
                except OSError:
                    pass
            time.sleep(0.1)
        self.assertIsNotNone(payload, 'fleetd did not answer on its socket')
        self.assertEqual(payload['listen']['kind'], 'unix')
        self.assertFalse(self.tcp_open(port), 'a TCP port was opened')
        self.assertEqual(stat.S_IMODE(os.lstat(path).st_mode), 0o600)
        self.assertNotIn('self_check', payload)
        # fleetd takes its signal handlers after the listener is up: wait
        # for the first cycle, or the signal ends it with no clean-up.
        while time.time() < deadline and proc.poll() is None:
            if _request(path)[1].get('cycle_count'):
                break
            time.sleep(0.1)
        proc.terminate()
        proc.wait(timeout=10)
        self.assertFalse(os.path.lexists(path),
                         'the socket file was left behind')

    def test_bad_value_exits_and_opens_nothing(self):
        port = _find_free_port()
        proc, state = self.start({'FLEETD_LISTEN': 'unix:relative.sock'},
                                 port)
        self.assertEqual(proc.wait(timeout=60), 1)
        self.assertIn(b'FLEETD_LISTEN cannot be used: '
                      b'LISTEN_PATH_NOT_ABSOLUTE', proc.stderr.read())
        self.assertFalse(self.tcp_open(port))
        self.assertFalse((state / 'f.pid').exists())

    def test_live_socket_stops_a_second_fleetd(self):
        """Another pidfile, the same socket: the second one does not start
        and the first keeps its socket."""
        state = self.root / 'state'
        state.mkdir()
        path = str(state / 'fleetd.sock')
        holder = self.new_socket()
        ident = listen.bind_unix(holder, path)
        proc, _ = self.start({'FLEETD_LISTEN': f'unix:{path}'},
                             _find_free_port())
        self.assertEqual(proc.wait(timeout=60), 1)
        self.assertIn(b'LISTEN_SOCKET_IN_USE', proc.stderr.read())
        st = os.lstat(path)
        self.assertEqual((st.st_dev, st.st_ino), ident)


if __name__ == '__main__':
    unittest.main()
