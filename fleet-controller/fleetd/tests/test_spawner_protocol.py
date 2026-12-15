"""The shared spawner cases against the fake spawner (two-user-split P2).

The cases are the contract with the spawner the Dexter image ships; its
tests run the same files. Here they hold the fake to the protocol page, so
the backend tests that use the fake mean something.
"""

import json
import re
import shutil
import socket
import sys
import tempfile
import threading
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
