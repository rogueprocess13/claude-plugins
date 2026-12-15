"""`SpawnerBackend` with the fake spawner (two-user-split P2): T31 to T33 as
start failures, T88, exits, adoption, the lost reply, sidecars on the local
backend. The processes are real."""

import io
import os
import shutil
import signal
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import spawn_backend as sb  # noqa: E402
from fleetd import spawner_backend as spb  # noqa: E402
from fleetd import spawner_client as client  # noqa: E402
from fleetd.tests._fake_spawner import FakeSpawner  # noqa: E402

SLEEP = ['/bin/sh', '-c', 'exec sleep 300']


def until(check, seconds=15):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        got = check()
        if got:
            return got
        time.sleep(0.02)
    raise AssertionError('not in time')


class _Base(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='fleetd-spb-')).resolve()
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        (self.root / 'tickets').mkdir()
        self.sp = FakeSpawner(self.root / 'sp', workspace=self.root)
        self.sp.__enter__()
        self.addCleanup(self.sp.__exit__)
        self.err = io.StringIO()
        out = redirect_stderr(self.err)
        out.__enter__()
        self.addCleanup(out.__exit__, None, None, None)
        self.backend = self.new()

    def new(self):
        return spb.SpawnerBackend(self.sp.socket_path, self.sp.capture_dir,
                                  server_uid=os.getuid())

    def exits(self, backend=None):
        """One supervisor cycle's reap."""
        backend = backend or self.backend
        backend.begin_pass()
        backend.poll()
        return backend.collect()

    def spec(self, argv=SLEEP, gen=1, env=None, cwd=None):
        return sb.LaunchSpec(
            sb.KIND_WORKER, argv, {'PATH': '/bin', **(env or {})},
            cwd=cwd or str(self.root / 'tickets'),
            capture=(f'T-1-gen{gen}.json', f'T-1-gen{gen}.stderr'),
            identity={'ticket': 'T-1', 'generation': gen, 'phase': '',
                      'session_id': 's-1'})


class Start(_Base):
    def test_start_exit_release(self):
        handle = self.backend.start(self.spec(
            ['sh', '-c', 'echo "$A:$FLEET_WORKER_PID:$PATH"; exit 3'],
            env={'A': 'b', 'FLEET_WORKER_PID': '9', 'LINEAR_API_KEY': 'k'}))
        self.assertTrue(handle.child)
        self.assertTrue(handle.handle_id)
        self.assertEqual(self.sp.log[0]['argv'][0], shutil.which('sh'))
        self.assertEqual(self.sp.log[0]['env'], {'A': 'b'})
        self.assertEqual(self.backend.handle_for(handle.pid), handle)
        self.assertEqual(until(self.exits),
                         [sb.ExitInfo(handle.pid, True, 'exit', 3)])
        self.assertEqual((self.sp.capture_dir / 'T-1-gen1.json').read_text(),
                         f'b:{handle.pid}:{os.defpath}\n')
        # Reported once, kept by the spawner until the next pass.
        self.assertEqual(len(self.sp.handles), 1)
        self.assertFalse(self.backend.alive(handle))
        self.assertTrue(self.backend.reap(handle))
        self.assertEqual(self.exits(), [])
        self.assertEqual(self.sp.handles, {})
        self.assertFalse(self.backend.holds(handle.pid))

    def test_refusals_are_start_failures(self):
        """T31, T32, T33: the caller sees an OSError and no worker."""
        self.sp.allow = [('worker', '/bin/sh', SLEEP[1:])]
        self.sp.env_allow = {'A'}
        for spec, code in (
                (self.spec(['/bin/cat']), 'EXECUTABLE_REFUSED'),
                (self.spec(SLEEP + ['x']), 'EXECUTABLE_REFUSED'),
                (self.spec(env={'NODE_OPTIONS': 'x'}), 'ENV_REFUSED'),
                (self.spec(cwd=str(self.root / 'tickets/../..')),
                 'CWD_REFUSED'),
                (self.spec(cwd='/'), 'CWD_REFUSED'),
                (self.spec(cwd=None)._replace(cwd=None), 'BAD_FIELD')):
            with self.subTest(code=code), self.assertRaises(OSError) as got:
                self.backend.start(spec)
            self.assertEqual(got.exception.code, code)
        self.assertEqual(self.sp.handles, {})
        self.assertEqual(self.exits(), [])

    def test_a_lost_reply_starts_one_worker(self):
        self.sp.drop_replies = 1
        handle = self.backend.start(self.spec())
        self.assertEqual([i['pid'] for i in self.sp.handles.values()],
                         [handle.pid])
        self.assertTrue(self.backend.alive(handle))

    def test_a_start_that_never_got_an_answer_is_ended(self):
        """The ticket gets no second worker before the first one is gone."""
        self.sp.drop_replies = 2
        with self.assertRaises(OSError):
            self.backend.start(self.spec())
        self.assertEqual(len(self.sp.handles), 1)
        self.sp.deaf = 1
        for _ in range(2):
            self.backend.begin_pass()
            with self.assertRaises(OSError):
                self.backend.start(self.spec(gen=2))
            self.assertEqual(self.exits(), [])
        self.assertEqual(len(self.sp.handles), 1)
        until(lambda: (self.assertEqual(self.exits(), []),
                       not self.sp.handles)[1])
        self.assertIn('reported as failed', self.err.getvalue())
        self.assertTrue(self.backend.start(self.spec(gen=2)).handle_id)

    def open_starts(self):
        return len(self.backend._doubtful)

    def test_a_slow_start_is_asked_for_until_it_is_settled(self):
        """A start in progress is not on `held`. However long it takes, its
        ticket gets no other worker, and the late worker is found and
        ended. No other call of the pass suffers."""
        other = self.backend.start(self.spec(['/bin/sh', '-c', 'exit 3'],
                                             gen=9))
        self.sp.start_delay = 2
        with mock.patch.object(client, 'START_TIMEOUT', 0.2), \
                mock.patch.object(client, 'TIMEOUT', 0.3), \
                mock.patch.object(spb, '_REPEAT_AFTER', (0, 0.1)):
            with self.assertRaises(OSError):
                self.backend.start(self.spec())
            begin = time.monotonic()
            got = []
            while time.monotonic() - begin < 1.5:
                got += self.exits()
                self.assertFalse(self.backend.lost)
                with self.assertRaises(client.SpawnerError) as no:
                    self.backend.start(self.spec(gen=2))
                self.assertEqual(no.exception.code, 'EARLIER_START_OPEN')
            self.assertEqual([e.pid for e in got], [other.pid])
            until(lambda: (self.assertEqual(self.exits(), []),
                           not self.open_starts()
                           and not self.sp.handles)[1])
        starts = [r for r in self.sp.log if r['request'] == 'start'
                  and r['generation'] == 1]
        self.assertGreater(len(starts), 2)
        self.assertEqual(len({r['ref'] for r in starts}), 1)
        self.sp.start_delay = 0
        self.assertTrue(self.backend.start(self.spec(gen=2)).handle_id)

    def test_repeats_back_off_and_end_with_a_definite_refusal(self):
        self.sp.down = True
        with self.assertRaises(OSError):
            self.backend.start(self.spec())
        self.sp.down = False
        for code in ('STOPPING', 'PEER_REFUSED', 'INTERNAL',
                     client.BAD_REPLY, client.UNREACHABLE):
            self.assertFalse(client.no_worker(client.SpawnerError(code)))
        self.assertFalse(client.no_worker(
            client.SpawnerError('BAD_FIELD', 'ref')))
        item, = self.backend._doubtful.values()
        real = client.call
        clock = [time.monotonic()]
        asked = []

        def call(path, request, **kw):
            if request['request'] != 'start':
                return real(path, request, **kw)
            asked.append(round(clock[0] - begin))
            raise client.SpawnerError('STOPPING')
        begin = clock[0]
        item['next'] = begin
        with mock.patch.object(client, 'call', call), \
                mock.patch.object(spb.time, 'monotonic', lambda: clock[0]):
            for _ in range(40):
                self.exits()
                clock[0] += 30
        self.assertEqual(asked, [0, 30, 90, 210, 510, 810, 1110])
        self.sp.allow = []
        item['next'] = 0
        self.exits()
        self.assertEqual(self.open_starts(), 0)
        with self.assertRaises(client.SpawnerError) as no:
            self.backend.start(self.spec())
        self.assertEqual(no.exception.code, 'EXECUTABLE_REFUSED')

    def answering(self, code, left):
        """The server carries out the next `left` starts and answers
        `code`."""
        real = client.call

        def call(path, request, **kw):
            reply = real(path, request, **kw)
            if request['request'] == 'start' and left[0]:
                left[0] -= 1
                raise client.SpawnerError(code)
            return reply
        return mock.patch.object(client, 'call', call)

    def test_internal_on_the_first_start_is_not_a_refusal(self):
        """The spawner may have forked before it failed."""
        for code in ('INTERNAL', client.BAD_REPLY):
            with self.subTest(code=code):
                # Settled at once: the same ref gets the same worker.
                with self.answering(code, [1]):
                    handle = self.backend.start(self.spec())
                self.assertEqual([i['pid'] for i in self.sp.handles.values()],
                                 [handle.pid])
                self.backend.signal(handle, signal.SIGKILL)
                until(lambda: (self.exits(), not self.sp.handles)[1])
                # Not settled at once: no second worker before it is.
                with self.answering(code, [2]), \
                        self.assertRaises(client.SpawnerError):
                    self.backend.start(self.spec())
                self.assertEqual(len(self.sp.handles), 1)
                with self.assertRaises(client.SpawnerError) as no:
                    self.backend.start(self.spec(gen=2))
                self.assertEqual(no.exception.code, 'EARLIER_START_OPEN')
                self.assertEqual(len(self.sp.handles), 1)
                until(lambda: (self.assertEqual(self.exits(), []),
                               not self.sp.handles)[1])

    def test_a_missing_program_has_its_own_code(self):
        folder = self.root / 'bin'
        folder.mkdir()
        backend = spb.SpawnerBackend(
            self.sp.socket_path, self.sp.capture_dir, server_uid=os.getuid(),
            program_path=f'/nowhere:{folder}')
        # `sh` is on fleetd's own PATH, and that does not count.
        for name in ('sh', 'bin/sh'):
            with self.assertRaises(OSError) as no:
                backend.start(self.spec([name]))
            self.assertEqual((no.exception.code, no.exception.detail),
                             ('WORKER_PROGRAM_NOT_FOUND', name))
        with self.assertRaises(client.SpawnerError) as no:
            self.backend.start(self.spec(['no-such-program']))
        self.assertEqual(no.exception.code, 'WORKER_PROGRAM_NOT_FOUND')
        no_path = spb.SpawnerBackend(
            self.sp.socket_path, self.sp.capture_dir, program_path='')
        with self.assertRaises(client.SpawnerError) as no:
            no_path.start(self.spec(['sh']))
        self.assertEqual(no.exception.code, 'WORKER_PROGRAM_NOT_FOUND')
        self.assertEqual(self.sp.log, [])
        self.assertEqual(no_path._doubtful, {})
        (folder / 'sh').write_text('#!/bin/sh\nexit 0\n')
        (folder / 'sh').chmod(0o755)
        backend.start(self.spec(['sh']))
        self.assertEqual(self.sp.log[0]['argv'], [str(folder / 'sh')])

    def test_without_socket_or_folder_no_worker_starts(self):
        for backend in (spb.SpawnerBackend('', '/x'),
                        spb.SpawnerBackend('/x', None)):
            self.assertFalse(backend.starts_workers)
            with self.assertRaises(OSError):
                backend.start(self.spec())


class StopAndLiveness(_Base):
    def test_signal_and_group(self):
        handle = self.backend.start(self.spec())
        self.assertTrue(self.backend.alive(handle))
        self.assertTrue(self.backend.group_alive(handle.pid))
        self.assertTrue(self.backend.signal(handle, signal.SIGTERM))
        self.assertEqual(until(self.exits),
                         [sb.ExitInfo(handle.pid, True, 'signal', -15)])
        self.assertFalse(self.backend.signal(handle, signal.SIGKILL))
        self.assertFalse(self.backend.group_alive(handle.pid))

    def test_t88_a_stop_never_reaches_a_reused_pid(self):
        """The worker is gone and its pid is another process now: nothing
        is signalled, by handle or by pid."""
        other = sb.LocalBackend()
        stranger = other.start(sb.LaunchSpec(
            sb.KIND_SIDECAR, SLEEP, dict(os.environ)))
        self.addCleanup(other.reap, stranger)
        self.addCleanup(os.waitpid, stranger.pid, 0)
        self.addCleanup(os.kill, stranger.pid, signal.SIGKILL)
        # An adopted record whose handle the spawner does not know.
        self.backend.adopt(stranger.pid, 5, 'h-gone')
        gone = self.backend.handle_for(stranger.pid)
        self.assertFalse(self.backend.signal(gone, signal.SIGKILL))
        # Known to the spawner, but the caller means an earlier process.
        mine = self.backend.start(self.spec())
        old = self.backend.handle_for(mine.pid, mine.start_ticks + 1)
        self.assertEqual(old.handle_id, '')
        self.assertFalse(self.backend.signal(old, signal.SIGKILL))
        self.assertFalse(self.backend.alive(old))
        # No handle at all.
        bare = self.new().handle_for(stranger.pid, None)
        self.assertFalse(self.backend.signal(bare, signal.SIGKILL))
        time.sleep(0.1)
        self.assertTrue(other.alive(stranger))
        self.assertTrue(self.backend.alive(mine))

    def test_no_answer_means_alive(self):
        handle = self.backend.start(self.spec(['/bin/sh', '-c', 'exit 0']))
        until(lambda: not self.backend.alive(handle))
        self.sp.down = True
        self.assertTrue(self.backend.alive(handle))
        self.assertTrue(self.backend.group_alive(handle.pid))
        self.assertFalse(self.backend.reap(handle))
        self.assertEqual(self.exits(), [])
        self.assertTrue(self.backend.lost)
        self.sp.down = False
        self.assertEqual(len(self.exits()), 1)
        self.assertFalse(self.backend.lost)

    def test_a_hanging_spawner_costs_one_timeout_a_pass(self):
        handles = [self.backend.start(self.spec(gen=g)) for g in range(1, 6)]
        self.sp.hang = True
        with mock.patch.object(client, 'TIMEOUT', 0.5), \
                mock.patch.object(client, 'START_TIMEOUT', 0.5):
            for _ in range(2):
                begin = time.monotonic()
                self.assertEqual(self.exits(), [])
                for handle in handles:
                    self.assertTrue(self.backend.alive(handle))
                    self.assertFalse(
                        self.backend.signal(handle, signal.SIGKILL))
                    self.assertTrue(self.backend.group_alive(handle.pid))
                with self.assertRaises(OSError):
                    self.backend.start(self.spec(gen=6))
                took = time.monotonic() - begin
                self.assertGreater(took, 0.4)
                self.assertLess(took, 0.9)
            # A start that hangs is not asked for twice.
            self.backend.begin_pass()
            begin = time.monotonic()
            with self.assertRaises(OSError):
                self.backend.start(self.spec(gen=6))
            self.assertLess(time.monotonic() - begin, 0.9)
        self.sp.hang = False

    def test_a_kill_takes_an_exit_that_was_polled(self):
        handle = self.backend.start(self.spec(['/bin/sh', '-c', 'exit 0']))
        until(lambda: self.sp.handles[handle.handle_id]['done'].is_set())
        self.backend.poll()
        self.assertTrue(self.backend.reap(handle))
        self.assertEqual(self.backend.collect(), [])
        self.assertEqual(self.exits(), [])
        self.assertEqual(self.sp.handles, {})

    def test_not_permitted_is_alive(self):
        with mock.patch('os.kill', side_effect=PermissionError):
            self.assertTrue(sb.alive_or_unknown(sb.Handle(
                os.getpid(), None, sb.KIND_WORKER, False)))
            self.assertFalse(sb.alive_or_unknown(sb.Handle(
                os.getpid(), 1, sb.KIND_WORKER, False)))

    def test_a_handle_the_spawner_lost_is_an_unknown_exit(self):
        self.backend.adopt(4000001, 5, 'h-gone')
        self.assertEqual(self.exits(),
                         [sb.ExitInfo(4000001, False)])


class Restart(_Base):
    def test_exit_while_fleetd_was_down(self):
        handle = self.backend.start(self.spec(['/bin/sh', '-c', 'exit 4']))
        until(lambda: self.sp.handles[handle.handle_id]['done'].is_set())
        later = self.new()
        held = later.held()
        self.assertEqual([(h.handle_id, h.ticket, h.exited, h.session_id)
                          for h in held],
                         [(handle.handle_id, 'T-1', True, 's-1')])
        later.adopt(held[0].pid, held[0].start_ticks, held[0].handle_id)
        self.assertEqual(self.exits(later),
                         [sb.ExitInfo(handle.pid, True, 'exit', 4)])

    def test_forget_releases_and_reports_nothing(self):
        handle = self.backend.start(self.spec(['/bin/sh', '-c', 'exit 4']))
        until(lambda: self.sp.handles[handle.handle_id]['done'].is_set())
        later = self.new()
        later.forget(handle)
        self.assertEqual(self.exits(later), [])
        self.assertEqual(self.sp.handles, {})


class SidecarsAndCaptures(_Base):
    def test_sidecars_stay_local(self):
        handle = self.backend.start(sb.LaunchSpec(
            sb.KIND_SIDECAR, SLEEP, dict(os.environ)))
        self.assertEqual(self.sp.log, [])
        self.assertEqual(handle.handle_id, '')
        self.assertEqual(self.backend.handle_for(handle.pid), handle)
        self.assertTrue(self.backend.alive(handle))
        # Its own group exists a moment after the fork.
        until(lambda: self.backend.group_alive(handle.pid))
        self.assertTrue(self.backend.signal(handle, signal.SIGKILL))
        self.assertEqual(until(self.exits),
                         [sb.ExitInfo(handle.pid, True, 'signal', -9)])

    def test_capture_remove(self):
        (self.sp.capture_dir / 'T-1-gen1.json').write_text('x')
        self.assertTrue(self.backend.capture_remove('T-1-gen1.json'))
        self.assertEqual(list(self.sp.capture_dir.iterdir()), [])
        n = len(self.sp.log)
        self.assertFalse(self.backend.capture_remove('T-1-gen1-exit.json'))
        self.assertEqual(len(self.sp.log), n)

    def test_job(self):
        got = self.backend.job(['/bin/echo', 'x'], {'PATH': '/x'},
                               self.root / 'tickets', 5)
        self.assertEqual((got['exit_code'], got['stdout']), (0, 'eAo='))


class OneBadHandle(_Base):
    """The spawner answers, but for one handle with an error."""

    def failing(self, handle, code='INTERNAL'):
        real = client.call

        def call(path, request, **kw):
            if request.get('handle') == handle.handle_id:
                raise client.SpawnerError(code)
            return real(path, request, **kw)
        return mock.patch.object(client, 'call', call)

    def test_the_other_exits_are_read(self):
        bad = self.backend.start(self.spec())
        good = self.backend.start(self.spec(['/bin/sh', '-c', 'exit 3'],
                                            gen=2))
        with self.failing(bad):
            got = until(self.exits)
            self.assertEqual([e.pid for e in got], [good.pid])
            self.assertEqual(self.backend.problem(True, False), '')
            self.assertEqual(self.backend.unread(),
                             {bad.handle_id: (bad, '', 'INTERNAL')})
            # The exit of the other one is released, the bad one stays.
            self.assertEqual(self.exits(), [])
            self.assertEqual(list(self.sp.handles), [bad.handle_id])
            self.assertTrue(self.backend.alive(bad))
            self.assertEqual(self.err.getvalue().count('INTERNAL'), 1)
        self.assertEqual(self.exits(), [])
        self.assertEqual(self.backend.unread(), {})

    def test_a_release_and_an_end_that_fail(self):
        bad = self.backend.start(self.spec(['/bin/true']))
        until(self.exits)
        ended = self.backend.start(self.spec(gen=2))
        late = self.backend.start(self.spec(['/bin/sh', '-c', 'exit 4'],
                                            gen=3))
        with self.failing(bad):
            self.assertEqual([e.pid for e in until(self.exits)], [late.pid])
            self.backend.end(ended, 'T-9')
            until(lambda: (self.exits(),
                           ended.handle_id not in self.sp.handles)[1])
            self.assertEqual(list(self.backend.unread()), [bad.handle_id])
        self.exits()
        self.assertEqual(self.sp.handles, {})
        stuck = self.backend.start(self.spec(gen=4))
        self.backend.end(stuck, 'T-9')
        with self.failing(stuck):
            self.exits()
            self.assertEqual(self.backend.unread(),
                             {stuck.handle_id: (stuck, 'T-9', 'INTERNAL')})

    def test_no_answer_still_ends_the_pass(self):
        first = self.backend.start(self.spec())
        self.backend.start(self.spec(gen=2))
        asked = []

        def call(path, request, **kw):
            asked.append(request['request'])
            raise client.SpawnerError(client.UNREACHABLE)
        with self.failing(first):
            self.exits()
        with mock.patch.object(client, 'call', call):
            self.exits()
        self.assertEqual(asked, ['wait'])
        self.assertEqual(list(self.backend.unread()), [first.handle_id])


class SelfCheckAnswers(_Base):
    def test_problem(self):
        self.assertEqual(self.backend.problem(True, False), '')
        self.assertEqual(self.backend.problem(True, True), 'MODE_MISMATCH')
        self.assertEqual(spb.SpawnerBackend('', '/x').problem(True, False),
                         'NO_SPAWNER_SOCKET')
        self.assertEqual(spb.SpawnerBackend('/x', '').problem(True, False),
                         'NO_CAPTURE_DIR')
        self.sp.down = True
        self.assertEqual(self.backend.problem(True, False),
                         client.UNREACHABLE)

    def test_probe(self):
        self.assertEqual(self.backend.probe(), '')
        self.sp.probe_failed = {'2': ('/ctl\n', 'EACCES'), '11': ('', '')}
        self.assertEqual(self.backend.probe(), 'PROBE_FAILED_2_11')
        self.assertIn('probe failed: 2 /ctl? EACCES', self.err.getvalue())

    def test_a_probe_that_leaves_an_item_out_fails(self):
        for items, result in (({}, 'ok'),
                              (dict.fromkeys(client.PROBE_ITEMS, 'ok'),
                               'fail')):
            reply = {'items': items, 'failed': [], 'result': result}
            with mock.patch.object(client, 'call', return_value=reply):
                self.assertTrue(
                    self.backend.probe().startswith('PROBE_FAILED'))


if __name__ == '__main__':
    unittest.main()
