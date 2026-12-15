"""The shared spawner cases against the fake spawner (two-user-split P2).

The cases are the contract with the spawner the Dexter image ships; its
tests run the same files. Here they hold the fake to the protocol page, so
the backend tests that use the fake mean something.
"""

import json
import os
import re
import resource
import shutil
import socket
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import spawner_client as client  # noqa: E402
from fleetd.tests import _spawner_replay as replay  # noqa: E402
from fleetd.tests._fake_spawner import FakeSpawner  # noqa: E402

FIXTURES = Path(__file__).resolve().parent / 'fixtures' / 'spawner'
PAGE = (Path(__file__).resolve().parents[2] / 'docs'
        / 'spawner-protocol.md').read_text()


class SharedCases(unittest.TestCase):
    def test_every_case(self):
        setup, cases = replay.load(FIXTURES)
        self.assertEqual(len({c['id'] for c in cases}), len(cases))
        root = Path(tempfile.mkdtemp(prefix='fleetd-spawner-')).resolve()
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        names = replay.build(setup, str(root))
        allow = [tuple(r) for r in replay.fill(setup['allow'], names)]
        with FakeSpawner(root / 'sp', workspace=names['@WORKSPACE@'],
                         allow=allow, env_allow=setup['env_allow']) as sp:
            def connect(peer):
                sp.peer = peer
                sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                sock.connect(sp.socket_path)
                return sock
            for case in cases:
                with self.subTest(case=case['id']):
                    self.assertEqual(replay.run_case(
                        case, names, connect, sp.capture_dir), '')
            self.assertEqual(sp.handles, {})

    def test_the_cases_use_only_codes_of_the_page(self):
        _setup, cases = replay.load(FIXTURES)
        used = set(re.findall(r'"error": "([A-Z_]+)"', json.dumps(cases)))
        table = PAGE.split('## Error codes')[1].split('## Client rules')[0]
        self.assertEqual(used - set(re.findall(r'`([A-Z_]+)`', table)), set())
        for test in ('T31', 'T32', 'T33', 'T34', 'T88', 'T89'):
            self.assertTrue(any(test in c['covers'] for c in cases), test)


class FakeHolds(unittest.TestCase):
    """What no shared case can show: the fake with a slow start, and with a
    sweep that does not finish."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='fleetd-fake-')).resolve()
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.sp = FakeSpawner(self.root, limit=2)
        self.sp.__enter__()
        self.addCleanup(self.sp.__exit__)

    def ask(self, request, **fields):
        return client.call(self.sp.socket_path,
                           dict(fields, request=request), timeout=10)

    def start(self, ref, gen, **over):
        return self.ask('start', **{
            'ref': ref, 'kind': 'worker', 'ticket': 'T-1', 'generation': gen,
            'argv': ['/bin/sh', '-c', 'exec sleep 300'], 'env': {},
            'cwd': str(self.root), 'capture': {
                'stdout': f'T-1-gen{gen}.json',
                'stderr': f'T-1-gen{gen}.stderr'}, **over})

    def refused(self, code, *args, **kw):
        with self.assertRaises(client.SpawnerError) as got:
            self.start(*args, **kw)
        self.assertEqual(got.exception.code, code)

    def test_a_start_in_progress_holds_its_reservations(self):
        self.sp.start_delay = 1.5
        replies = []
        threads = [threading.Thread(
            target=lambda: replies.append(self.start('a', 1)))
            for _ in range(3)]
        for thread in threads:
            thread.start()
        while not self.sp.starts:
            time.sleep(0.01)
        self.assertEqual(self.ask('held')['handles'], [])
        self.refused('CAPTURE_NAME_REFUSED', 'b', 1)
        self.refused('BAD_FIELD', 'a', 2)
        with self.assertRaises(client.SpawnerError) as got:
            self.ask('capture-remove', name='T-1-gen1.json')
        self.assertEqual(got.exception.code, 'CAPTURE_IN_USE')
        self.sp.limit = 1
        self.refused('LIMIT_REACHED', 'c', 3)
        self.assertEqual(replies, [])
        for thread in threads:
            thread.join(10)
        self.assertEqual(len(replies), 3)
        self.assertEqual(len({r['handle'] for r in replies}), 1)
        self.assertEqual(len(self.sp.handles), 1)

    def test_a_sweep_that_does_not_finish(self):
        self.sp.sweep_stuck = True
        ended = self.start('a', 1, argv=['/bin/sh', '-c', 'exit 0'])
        while not self.sp.handles[ended['handle']]['exited']:
            time.sleep(0.01)
        other = self.start('b', 2)  # served meanwhile
        self.assertTrue(self.ask('alive', handle=other['handle'])['alive'])
        for _ in range(5):
            self.assertEqual(
                self.ask('wait', handle=ended['handle'])['state'], 'running')
        self.assertFalse(self.ask(
            'signal', handle=ended['handle'], signal='KILL')['sent'])
        self.sp.sweep_stuck = False
        self.assertTrue(self.sp.handles[ended['handle']]['done'].wait(10))

    def shell(self):
        """A shell as control; returns its handle and the master."""
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(10)
            sock.connect(self.sp.socket_path)
            sock.sendall(b'{"v":1,"request":"shell","rows":24,"cols":80}\n')
            data, fds, _, _ = socket.recv_fds(sock, 65536, 4)
        self.assertEqual(len(fds), 1)
        return json.loads(data)['handle'], fds[0]

    def until(self, test):
        end = time.monotonic() + 20
        while not test():
            self.assertLess(time.monotonic(), end)
            time.sleep(0.02)

    def test_an_exited_shell_is_released_after_the_grace_time(self):
        self.sp.shell_grace = 0.3
        worker = self.start('a', 1, argv=['/bin/sh', '-c', 'exit 0'])
        handle, master = self.shell()
        time.sleep(0.8)  # it still runs: the grace time has not begun
        self.assertEqual(self.ask('wait', handle=handle)['state'], 'running')
        os.close(master)
        self.until(lambda: handle not in self.sp.handles)
        # The handle of a `start` stays until a `wait` releases it.
        self.assertEqual(
            self.ask('wait', handle=worker['handle'])['state'], 'exited')

    def test_a_shell_whose_reply_was_not_delivered_is_released(self):
        self.sp.hang = True  # so that the client is gone before the reply
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.connect(self.sp.socket_path)
            sock.sendall(b'{"v":1,"request":"shell","rows":24,"cols":80}\n')
        released, release = [], self.sp._release
        self.sp._release = lambda item: (release(item), released.append(item))
        self.sp.hang = False
        self.until(lambda: released)
        self.assertEqual(released[0]['kind'], 'shell')
        self.assertEqual(self.sp.handles, {})

    def test_a_process_whose_first_thread_ended_is_no_zombie(self):
        """It reads `Z`, and its other thread runs on: the sweep ends it.
        Its leader, not yet released, is a zombie and is skipped."""
        code = ('import ctypes, threading, time\n'
                'threading.Thread(target=time.sleep, args=(300,)).start()\n'
                'ctypes.CDLL(None).pthread_exit(None)\n')
        pid_file = self.root / 'pid'
        started = self.start('a', 1, argv=[
            '/bin/sh', '-c',
            f'{sys.executable} -c "$1" & echo $! > {pid_file}\n'
            'until read -r s < /proc/$!/stat && [ "${s#*) Z}" != "$s" ]; '
            'do sleep 0.05; done', 'sh', code])
        self.assertTrue(
            self.sp.handles[started['handle']]['done'].wait(20))
        left = int(pid_file.read_text())
        for _ in range(100):  # until init has reaped it
            if not os.path.exists(f'/proc/{left}'):
                break
            time.sleep(0.05)
        self.assertFalse(os.path.exists(f'/proc/{left}'))

    def test_many_open_descriptors(self):
        limit = resource.getrlimit(resource.RLIMIT_NOFILE)
        self.addCleanup(resource.setrlimit, resource.RLIMIT_NOFILE, limit)
        resource.setrlimit(resource.RLIMIT_NOFILE, (limit[1], limit[1]))
        null = os.open(os.devnull, os.O_RDONLY)
        taken = [null] + [os.dup(null) for _ in range(1100)]
        try:
            started = self.start('a', 1, argv=['/bin/sh', '-c', 'echo x'])
            self.assertTrue(
                self.sp.handles[started['handle']]['done'].wait(10))
        finally:
            for fd in taken:
                os.close(fd)
        self.assertEqual(
            (self.sp.capture_dir / 'T-1-gen1.json').read_text(), 'x\n')

    def test_no_marker_no_selftest(self):
        self.sp.test_build = False
        for request in ('selftest', 'no-such-request'):
            with self.assertRaises(client.SpawnerError) as got:
                self.ask(request)
            self.assertEqual((got.exception.code, got.exception.detail),
                             ('UNKNOWN_REQUEST', ''))


class ClientWire(unittest.TestCase):
    """The client against a server that answers wrongly."""

    def answer(self, data, timeout=2.0, server_uid=None):
        root = tempfile.mkdtemp(prefix='fleetd-wire-')
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(server.close)
        server.bind(f'{root}/s')
        server.listen(1)

        def serve():
            conn, _ = server.accept()
            with conn:
                conn.recv(65536)
                if data is None:
                    stop.wait(5)
                else:
                    try:
                        conn.sendall(data)
                    except OSError:
                        pass  # the client refused this server and left
        stop = threading.Event()
        thread = threading.Thread(target=serve, daemon=True)
        thread.start()
        try:
            return client.call(f'{root}/s', {'request': 'mode'},
                               timeout=timeout, server_uid=server_uid)
        finally:
            stop.set()
            thread.join(5)

    def fails(self, code, unknown, *args, **kw):
        with self.assertRaises(client.SpawnerError) as got:
            self.answer(*args, **kw)
        self.assertEqual((got.exception.code, got.exception.unknown),
                         (code, unknown))
        self.assertIsInstance(got.exception, OSError)

    def test_wrong_answers(self):
        for data in (b'nonsense\n', b'[]\n', b'{"v":1}\n', b'{"ok":1}\n',
                     b'{"v":2,"ok":true}\n', b'{"v":true,"ok":true}\n',
                     b'x' * 70000):
            with self.subTest(data=data[:30]):
                self.fails(client.BAD_REPLY, True, data)
        self.fails(client.UNREACHABLE, True, b'{"v":1,"ok":tr')
        self.fails(client.UNREACHABLE, True, None, timeout=0.2)
        self.fails(client.BAD_REPLY, False, b'{"v":1,"ok":false,"error":1}\n')
        self.fails('SOME_NEW_CODE', False,
                   b'{"v":1,"ok":false,"error":"SOME_NEW_CODE"}\n')

    def test_unknown_reply_fields_are_ignored(self):
        self.assertEqual(self.answer(b'{"v":1,"ok":true,"new":1}\n')['new'],
                         1)

    def test_the_server_must_be_the_expected_user(self):
        self.fails(client.NOT_ROOT, False, b'{"v":1,"ok":true}\n',
                   server_uid=-5)

    def test_no_socket_and_too_long(self):
        for path, fields, code in (
                ('', {}, client.UNREACHABLE),
                ('/nonexistent/s', {}, client.UNREACHABLE),
                ('/nonexistent/s', {'x': 'y' * 65536},
                 client.REQUEST_TOO_LONG)):
            with self.assertRaises(client.SpawnerError) as got:
                client.call(path, fields)
            self.assertEqual(got.exception.code, code)
            self.assertFalse(got.exception.unknown)

    def test_request_env(self):
        kept = {'FLEET_GENERATION': '1', 'GIT_AUTHOR_EMAIL': 'a@example.org',
                'ENVIRONMENT': 'x', 'LDAP': 'x'}
        dropped = dict.fromkeys((
            'PATH', 'HOME', 'TMPDIR', 'LD_PRELOAD', 'PYTHONUNBUFFERED',
            'BASH_ENV', 'ENV', 'LINEAR_API_KEY', 'GH_TOKEN', 'SLACK_CHANNEL',
            'DASHBOARD_AUTH_TOKEN', 'FLEETD_CONTROL_TOKEN', 'SMTP_PASSWORD',
            'FLEET_WORKER_PID', 'FLEET_WORKER_START_TICKS',
            'BASH_FUNC_which%%', 'a.b', '1A', ''), 'x')
        self.assertEqual(client.request_env({**kept, **dropped}), kept)


if __name__ == '__main__':
    unittest.main()
