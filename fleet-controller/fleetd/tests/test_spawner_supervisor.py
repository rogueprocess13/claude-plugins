"""The supervisor on the spawner backend (two-user-split P2), with the fake
spawner and real processes: the choice of the backend, what a worker start
sends, the captures, a fleetd restart in the middle of a worker, the exit
record and cost event of an adopted worker, the self-check items, and a
running ticket whose next step waits on the self-check."""

import io
import json
import os
import shutil
import signal
import sys
import tempfile
import threading
import time
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import assurance  # noqa: E402
from fleetd import observer  # noqa: E402
from fleetd import spawn_backend as sb  # noqa: E402
from fleetd import spawner_backend as spb  # noqa: E402
from fleetd import spawner_client as client  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import worker_file  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests._fake_spawner import FakeSpawner  # noqa: E402

SETTINGS = ('FLEET_SPAWN_BACKEND', 'FLEET_SPAWNER_SOCKET',
            'FLEET_SPAWNER_CAPTURE_DIR')
RESULT = json.dumps({'type': 'result', 'result': 'done', 'session_id': 's',
                     'total_cost_usd': 0.25})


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
        self.addCleanup(_hermetic.isolate())
        self.root = Path(tempfile.mkdtemp(prefix='fleetd-sps-')).resolve()
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        os.chmod(self.root, 0o755)
        self.tickets = self.root / 'tickets'
        # The layout of a two-user image: control's directory, the exchange
        # directory, and the logs below the tickets root.
        self.state = self.root / 'control'
        self.state.mkdir(mode=0o700)
        (self.root / 'exchange').mkdir()
        self.logs = self.tickets / 'logs'
        self.logs.mkdir(parents=True)
        self.log = self.logs / 'T-1-pipeline.log'
        self.log.write_text('')
        # As the ticket log is made: control's, writable by the shared group.
        os.chmod(self.log, 0o664)
        self.addCleanup(worker_file.zones_close)
        # Nothing here may depend on fleetd's own working directory.
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir('/')
        self.sp = FakeSpawner(self.root / 'sp', workspace=self.root)
        self.sp.__enter__()
        self.addCleanup(self.sp.__exit__)
        self.addCleanup(sb.set_for_test, sb.set_for_test(None))
        self.addCleanup(signal.signal, signal.SIGCHLD,
                        signal.getsignal(signal.SIGCHLD))
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.out, self.err = io.StringIO(), io.StringIO()
        stack.enter_context(redirect_stdout(self.out))
        stack.enter_context(redirect_stderr(self.err))
        stack.enter_context(mock.patch.dict(os.environ, {
            'FLEET_CONTROL_STATE_DIR': str(self.state),
            'FLEET_WORKER_EXCHANGE_DIR': str(self.root / 'exchange'),
            'FLEET_PIPELINE_LOG_DIR': str(self.logs),
            'TICKET_TMP_DIR': str(self.root / 'tmp')}))
        (self.root / 'tmp').mkdir(mode=0o700)
        for name in SETTINGS:
            os.environ.pop(name, None)
        stack.enter_context(
            mock.patch.object(sup_mod, 'SPAWNER_UID', os.getuid()))
        stack.enter_context(
            mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True))

    def deployment(self, **over):
        data = {'version': 1, 'two_user': True, 'managed': False,
                'worker_uid': os.geteuid() + 1, 'control_uid': os.geteuid(),
                'workspace_gid': os.getegid(),
                'spawner_socket': self.sp.socket_path,
                'capture_dir': str(self.sp.capture_dir), **over}
        path = self.root / 'deployment.json'
        path.write_text(json.dumps({k: v for k, v in data.items()
                                    if v is not None}))
        os.chmod(path, 0o644)
        got = assurance.load(path, owner_uid=os.getuid(), top=self.root)
        self.assertEqual(got.state, 'trusted', got.code)
        return got

    def sup(self, deployment='default', fresh=True):
        """A fleetd. `fresh`: a new process, so a new backend too."""
        if fresh:
            sb.set_for_test(None)
        sup = sup_mod.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 'test.pid'),
            spawn_enabled=True, deployment_file=(
                self.deployment() if deployment == 'default' else deployment))
        sup._notify_version_drift = mock.Mock(return_value=True)
        sup.reconcile_orphaned_tickets = mock.Mock()
        return sup

    def worker(self, script, phase='APPRAISE', generation=1, tid='T-1'):
        return sup_mod.spawn_worker(
            tid, generation, str(self.state), phase=phase,
            cmd_override=['/bin/sh', '-c', script])

    def record(self, name='T-1-appraise-run.json'):
        return json.loads((self.state / name).read_text())

    def exit_record(self, generation=1):
        path = self.state / f'T-1-gen{generation}-exit.json'
        return json.loads(path.read_text()) if path.exists() else None

    def reap_until_exit(self, sup, generation=1):
        until(lambda: (self.reap(sup), self.exit_record(generation))[1])
        return self.exit_record(generation)

    @staticmethod
    def reap(sup):
        """The top of one supervisor cycle."""
        sb.get().begin_pass()
        sup._finish_adoption()
        sup._reap_children()


class ChooseBackend(_Base):
    def test_no_file_is_local(self):
        self.sup(None)
        self.assertIs(type(sb.get()), sb.LocalBackend)
        self.assertTrue(sb.get().starts_workers)
        self.assertEqual(self.err.getvalue(), '')

    def test_two_user_takes_the_file_and_ignores_the_settings(self):
        os.environ.update({'FLEET_SPAWN_BACKEND': 'local',
                           'FLEET_SPAWNER_SOCKET': '/tmp/other.sock',
                           'FLEET_SPAWNER_CAPTURE_DIR': '/tmp/other'})
        self.sup()
        backend = sb.get()
        self.assertIsInstance(backend, spb.SpawnerBackend)
        self.assertEqual(backend.socket_path, self.sp.socket_path)
        self.assertEqual(backend.capture_dir, str(self.sp.capture_dir))
        for name in SETTINGS:
            self.assertIn(name, self.err.getvalue())

    def test_the_settings_never_fill_a_gap_in_the_file(self):
        os.environ.update({
            'FLEET_SPAWNER_SOCKET': self.sp.socket_path,
            'FLEET_SPAWNER_CAPTURE_DIR': str(self.sp.capture_dir)})
        self.sup(self.deployment(spawner_socket=None))
        self.assertFalse(sb.get().starts_workers)
        with self.assertRaises(OSError):
            self.worker('exit 0')
        self.assertEqual(self.sp.log, [])

    def test_a_real_fleetd_expects_root(self):
        with mock.patch.object(sup_mod, 'SPAWNER_UID', 0):
            self.sup()
        if os.getuid():
            with self.assertRaises(OSError) as got:
                self.worker('exit 0')
            self.assertEqual(got.exception.code, 'SPAWNER_NOT_ROOT')

    def test_setting_without_a_file(self):
        os.environ['FLEET_SPAWN_BACKEND'] = 'spawner'
        self.sup(None)
        self.assertFalse(sb.get().starts_workers)
        os.environ['FLEET_SPAWNER_SOCKET'] = self.sp.socket_path
        os.environ['FLEET_SPAWNER_CAPTURE_DIR'] = str(self.sp.capture_dir)
        self.sup(None)
        self.assertEqual(sb.get().problem(True, False), '')
        os.environ['FLEET_SPAWN_BACKEND'] = 'remote'
        self.sup(None)
        self.assertIs(type(sb.get()), sb.LocalBackend)
        self.assertIn('neither', self.err.getvalue())


class WorkerStart(_Base):
    def test_what_is_sent_and_recorded(self):
        self.sup()
        pid, session = self.worker(f"echo '{RESULT}'", generation=2)
        sent = self.sp.log[0]
        self.assertEqual(sent['cwd'], str(self.tickets))
        self.assertNotEqual(sent['cwd'], os.getcwd())
        self.assertEqual(sent['capture'], {
            'stdout': 'T-1-appraise-gen2.json',
            'stderr': 'T-1-appraise-gen2.stderr'})
        self.assertEqual((sent['ticket'], sent['generation'], sent['phase'],
                          sent['session_id']), ('T-1', 2, 'APPRAISE', session))
        self.assertEqual(sent['env']['FLEET_GENERATION'], '2')
        self.assertNotIn('PATH', sent['env'])
        handle = sb.get().handle_for(pid)
        record = self.record()
        self.assertEqual(record['handle'], handle.handle_id)
        self.assertEqual(record['start_ticks'], str(handle.start_ticks))
        self.assertEqual(list(self.state.glob('*-gen2*')), [])
        until(lambda: not sb.get().alive(handle))
        gen_file = sup_mod._worker_gen_file(str(self.state), 'T-1',
                                            'APPRAISE', 2)
        self.assertEqual(gen_file.parent, self.sp.capture_dir)
        self.assertEqual(sup_mod._phase_mod.worker_cost_usd(gen_file), 0.25)

    def test_local_record_and_files_have_no_trace_of_it(self):
        self.sup(None)
        pid, _ = self.worker('exit 0')
        os.waitpid(pid, 0)
        self.assertEqual(sorted(self.record()), [
            'generation', 'phase', 'pid', 'reason', 'session_id',
            'start_ticks', 'started_at', 'tid'])
        self.assertTrue((self.state / 'T-1-appraise-gen1.json').exists())
        sup_mod._record_resume(str(self.state), {})

    def test_the_sweep_asks_the_spawner(self):
        self.sup()
        for gen in range(1, 6):
            (self.sp.capture_dir / f'T-1-appraise-gen{gen}.ndjson').touch()
            (self.sp.capture_dir / f'T-1-gen{gen}.json').touch()
            (self.state / f'T-1-gen{gen}-exit.json').touch()
        sup_mod._sweep_stale_generation_files(
            str(self.state), 'T-1', 5, retention=3, phase='APPRAISE',
            phase_retention=2)
        self.assertEqual(
            sorted(p.name for p in self.sp.capture_dir.iterdir()),
            [f'T-1-appraise-gen{g}.ndjson' for g in (4, 5)]
            + [f'T-1-gen{g}.json' for g in (3, 4, 5)])
        self.assertEqual(
            sorted(p.name for p in self.state.glob('*-exit.json')),
            [f'T-1-gen{g}-exit.json' for g in (3, 4, 5)])
        # Only files that are there cost a request.
        self.assertEqual(len(self.sp.log), 5)

    def test_tickets_root(self):
        """C-5: the workspace setting, else the folder that holds the log
        directory, and no start when neither says."""
        sup = self.sup()
        (self.root / 'other').mkdir()
        os.environ['FLEETD_WORKSPACE'] = str(self.root / 'other')
        self.worker('exit 0')
        self.assertEqual(self.sp.log[-1]['cwd'], str(self.root / 'other'))
        os.environ['FLEETD_WORKSPACE'] = '.'
        self.assertEqual(sup_mod._tickets_root(str(self.state)),
                         str(self.tickets))
        os.environ['FLEET_PIPELINE_LOG_DIR'] = str(self.root)
        starts = len(self.sp.log)
        with self.assertRaises(OSError):
            self.worker('exit 0', generation=2)
        self.assertEqual(len(self.sp.log), starts)
        self.assertEqual(sup._self_check_spawner()[0], 'NO_TICKETS_ROOT')

    def test_kill(self):
        sup = self.sup()
        pid, session = self.worker('exec sleep 300')
        sup._children.add('T-1', pid, generation=1, phase='APPRAISE',
                          session_id=session)
        with mock.patch.object(sup_mod, 'KILL_SIGKILL_WAIT_SECS', 1):
            result = sup.kill_worker('T-1', grace_secs=0.3)
        self.assertTrue(result.success, result.error)
        self.assertEqual(result.method, 'SIGINT')
        self.assertTrue(self.exit_record()['killed_by_fleet'])
        self.reap(sup)
        self.assertEqual(self.sp.handles, {})
        self.assertTrue(self.exit_record()['killed_by_fleet'])


class ObserverFolder(_Base):
    def test_observer_reads_the_capture_folder(self):
        self.sup()
        argv = sup_mod._observer_cmd(self.state, sb.get().capture_dir)
        self.assertEqual(argv[-2:], ['--capture-dir',
                                     str(self.sp.capture_dir)])
        self.assertEqual(sup_mod._observer_cmd('/x', None)[-2:],
                         ['--log-dir', '/x'])
        name = 'T-1-appraise-gen1.ndjson'
        (self.sp.capture_dir / name).write_text('{"type": "result"}\n')
        self.assertEqual(observer.main([
            '--once', '--log-dir', str(self.state), '--capture-dir',
            str(self.sp.capture_dir)]), 0)
        self.assertTrue((self.state / 'T-1-appraise-events.jsonl').exists())


class Restart(_Base):
    """A second fleetd beside the spawner that goes on."""

    def spawn_step(self, sup, script):
        # The self-check is another test's subject.
        with mock.patch.object(sup, '_self_check_blocks', return_value=''):
            return sup.spawn_phase('T-1', 'STEP_1', str(self.log),
                                   cmd_override=['/bin/sh', '-c', script])

    def test_restart_in_the_middle_of_a_worker(self):
        go = self.root / 'go'
        first = self.sup()
        pid, session, _spawn = self.spawn_step(
            first, f"echo before; while [ ! -e {go} ]; do sleep 0.05; done; "
                   f"echo after >&2 && echo '{RESULT}' && exit 5")
        started = self.record()['started_at']
        del first
        second = self.sup()
        second.scan_workers()
        entry = second._children.get('T-1')
        self.assertTrue(entry['adopted'])
        self.assertEqual(
            (entry['pid'], entry['phase'], entry['session_id'],
             entry['step_id'], entry['log_file'], entry['generation']),
            (pid, 'APPRAISE', session, 'STEP_1', str(self.log), 1))
        self.assertEqual(entry['started_at'][:19], started[:19])
        # A running worker is not polled away and not reaped.
        second.poll_adopted_workers()
        self.reap(second)
        self.assertIsNotNone(second._children.get('T-1'))
        go.touch()
        with mock.patch.object(second, '_advance_phase_dispatch_locked'
                               ) as advance, \
                mock.patch.object(sup_mod, '_record_cost_event') as cost:
            record = self.reap_until_exit(second)
        self.assertEqual((record['exit_code'], record['exit_type'],
                          record['cost_usd'], record['session_id']),
                         (5, 'exit', 0.25, session))
        cost.assert_called_once_with(str(self.state), 'T-1', 1, 'APPRAISE',
                                     0.25)
        self.assertEqual(advance.call_args[0][1]['step_id'], 'STEP_1')
        # No broken pipe: what the worker wrote after the restart is there.
        self.assertEqual((self.sp.capture_dir / 'T-1-appraise-gen1.json')
                         .read_text(), f'before\n{RESULT}\n')
        self.assertEqual((self.sp.capture_dir / 'T-1-appraise-gen1.stderr')
                         .read_text(), 'after\n')
        self.assertIn('META|worker-exit|fail|code=5', self.log.read_text())

    def test_exit_while_fleetd_was_down(self):
        first = self.sup()
        self.spawn_step(first, 'exit 6')
        until(lambda: all(i['done'].is_set()
                          for i in self.sp.handles.values()))
        second = self.sup()
        second.scan_workers()
        with mock.patch.object(second, '_advance_phase_dispatch_locked'):
            self.assertEqual(self.reap_until_exit(second)['exit_code'], 6)
        # fleetd stops before the release: the third one finds the exit on
        # record, releases it and reports nothing again.
        self.assertEqual(len(self.sp.handles), 1)
        third = self.sup()
        third.scan_workers()
        self.assertIsNone(third._children.get('T-1'))
        with mock.patch.object(sup_mod, '_write_exit_record') as write:
            self.reap(third)
        write.assert_not_called()
        self.assertEqual(self.sp.handles, {})

    def test_no_run_record(self):
        """fleetd stopped between the start and the record: the spawner's
        list is enough. The step is not known, so the ticket goes through
        the scoped reconcile."""
        first = self.sup()
        self.spawn_step(first, 'exit 0')
        (self.state / 'T-1-appraise-run.json').unlink()
        second = self.sup()
        second.scan_workers()
        self.assertEqual(self.record()['reason'], 'adopted')
        with mock.patch.object(second, '_advance_phase_dispatch_locked'
                               ) as advance, \
                mock.patch.object(sup_mod, '_notify_worker_event'):
            self.reap_until_exit(second)
        advance.assert_not_called()
        second.reconcile_orphaned_tickets.assert_called_with(
            scope_tids=['T-1'])

    def test_stale_record(self):
        self.sup()
        for name, extra in (('T-1-appraise-run.json', {'handle': 'h-gone'}),
                            ('T-2-run.json', {})):
            (self.state / name).write_text(json.dumps(dict(
                extra, tid=name[:3], pid=str(os.getpid()), generation=4,
                started_at='2026-01-01T00:00:00Z')))
        sup = self.sup()
        sup.scan_workers()
        self.assertEqual(len(sup._children), 0)
        self.assertEqual(list(self.state.glob('*-run.json')), [])
        self.assertEqual(sup._resolve_generation('T-1'), 5)

    def test_spawner_silent_at_start(self):
        first = self.sup()
        self.spawn_step(first, 'exit 7')
        self.sp.down = True
        second = self.sup()
        second.scan_workers()
        self.assertIsNotNone(second._children.get('T-1'))
        self.reap(second)
        second.poll_adopted_workers()
        self.assertIsNotNone(second._children.get('T-1'))
        self.sp.down = False
        with mock.patch.object(second, '_advance_phase_dispatch_locked'):
            self.assertEqual(self.reap_until_exit(second)['exit_code'], 7)

    def test_adoption_is_done_again_when_the_spawner_answers(self):
        """C-1. Held without a record: T-2. A record whose handle is gone:
        T-3. Nothing is dispatched before both are known."""
        first = self.sup()
        self.spawn_step(first, 'exec sleep 300')
        pid, _ = self.worker('exec sleep 300', tid='T-2')
        (self.state / 'T-2-appraise-run.json').unlink()
        record = dict(self.record(), tid='T-3', handle='h-gone',
                      pid='4000001')
        (self.state / 'T-3-appraise-run.json').write_text(json.dumps(record))
        self.sp.down = True
        second = self.sup()
        second.scan_workers()
        self.assertEqual({c['tid'] for c in second._children},
                         {'T-1', 'T-3'})
        with mock.patch.object(second._self_check, 'items', [
                assurance.Item('spawner', True, '')]):
            self.assertIn('adoption', second._self_check_blocks())
            self.assertEqual(second._consume_queue(), set())
            with self.assertRaises(sup_mod.SpawnError):
                second.spawn_phase('T-1', 'STEP_1', str(self.log))
            self.reap(second)
            self.assertIn('adoption', second._self_check_blocks())
            second.reconcile_orphaned_tickets.assert_not_called()
            self.sp.down = False
            self.reap(second)
            self.assertEqual(second._self_check_blocks(), '')
        self.assertEqual({c['tid'] for c in second._children},
                         {'T-1', 'T-2'})
        self.assertEqual(second._children.get('T-1')['step_id'], 'STEP_1')
        self.assertEqual(second._children.get('T-2')['pid'], pid)
        self.assertFalse((self.state / 'T-3-appraise-run.json').exists())
        second.reconcile_orphaned_tickets.assert_called_once_with()
        self.reap(second)
        second.reconcile_orphaned_tickets.assert_called_once_with()
        self.assertEqual(list(self.state.glob('*-exit.json')), [])

    def test_a_second_worker_of_one_ticket_is_ended(self):
        self.sup()
        self.worker('exec sleep 300', generation=1)
        self.worker('exec sleep 300', phase='EXEC', generation=2)
        sup = self.sup()
        sup.scan_workers()
        self.assertEqual(sup._children.get('T-1')['generation'], 2)
        # C-4: a KILL that does nothing is sent again; until the worker is
        # gone its handle stays and the ticket gets no other worker.
        self.sp.deaf = 2
        for _ in range(2):
            self.reap(sup)
            self.assertEqual(len(self.sp.handles), 2)
            with self.assertRaises(OSError):
                self.worker('exit 0', generation=3)
        until(lambda: (self.reap(sup), len(self.sp.handles) == 1)[1])
        self.assertIsNone(self.exit_record(1))
        self.assertEqual(sup._children.get('T-1')['generation'], 2)

    def test_kill_of_an_adopted_worker(self):
        first = self.sup()
        self.spawn_step(first, "trap '' INT; while :; do sleep 0.1; done")
        second = self.sup()
        second.scan_workers()
        result = second.kill_worker('T-1', grace_secs=0.3)
        self.assertEqual((result.success, result.method), (True, 'SIGTERM'))


class SelfCheck(_Base):
    def items(self, sup):
        sup.self_check_cycle(force=True)
        return {i.id: i.code for i in sup._self_check.items if not i.ok}

    def test_spawner_and_probe_items(self):
        sup = self.sup()
        failed = self.items(sup)
        self.assertNotIn('spawner', failed)
        self.assertNotIn('probe', failed)
        self.sp.probe_failed = {'3': ('/etc/shadow', '')}
        self.assertEqual(self.items(sup)['probe'], 'PROBE_FAILED_3')
        self.sp.mode['managed'] = 1
        failed = self.items(sup)
        self.assertEqual((failed['spawner'], failed['probe']),
                         ('MODE_MISMATCH', 'NO_SPAWNER'))
        self.sp.down = True
        self.assertEqual(self.items(sup)['spawner'], 'SPAWNER_UNREACHABLE')

    def test_a_lost_spawner_is_checked_at_once(self):
        sup = self.sup()
        with mock.patch.object(assurance, 'evaluate', return_value=[
                assurance.Item('spawner', True, '')]):
            sup.self_check_cycle(force=True)
        self.assertEqual(sup._self_check_blocks(), '')
        sup.self_check_cycle()
        self.assertEqual(sup._self_check_blocks(), '')
        self.sp.down = True
        sb.get().group_alive(4000001)
        sup.self_check_cycle()
        self.assertIn('spawner', sup._self_check_blocks())
        # And again in every cycle until it answers.
        self.sp.down = False
        sb.get().begin_pass()
        sup.self_check_cycle()
        self.assertNotIn('spawner', sup._self_check_blocks())

    def test_the_probe_does_not_hold_the_cycle(self):
        """C-6: a slow probe is no failure yet, and its result is taken in
        the first cycle after it ends."""
        self.sp.probe_delay = 1.5
        self.sp.probe_failed = {'3': ('/x', '')}
        sup = self.sup()
        with mock.patch.object(sup_mod, 'PROBE_WAIT_SECS', 0.2):
            begin = time.monotonic()
            self.assertEqual(self.items(sup)['probe'], 'PROBE_RUNNING')
            self.assertLess(time.monotonic() - begin, 1.2)
            self.assertNotIn('probe', sup._self_check.noticed)
            self.assertNotEqual(sup._self_check_blocks(), '')
            until(lambda: not sup._probe_run['thread'].is_alive())
            sup.self_check_cycle()  # not due, not forced
            codes = {i.id: i.code for i in sup._self_check.items}
            self.assertEqual(codes['probe'], 'PROBE_FAILED_3')
            self.assertIn('probe', sup._self_check.noticed)
            # Later ones keep the last result while they run.
            self.assertEqual(self.items(sup)['probe'], 'PROBE_FAILED_3')
            self.assertEqual(
                sum(r['request'] == 'probe' for r in self.sp.log), 2)

    def test_the_next_step_waits_in_the_queue(self):
        """A continuation while the self-check fails: the position is kept,
        the ticket is queued once, nothing is started and nothing is lost."""
        sup = self.sup()
        sup.self_check_cycle(force=True)
        self.assertNotEqual(sup._self_check_blocks(), '')
        args = ('T-1', 'STEP_4', sup_mod._phase_mod.DispatchTable.load(),
                str(self.log), '', '', 'phase-dispatch')
        for _ in range(2):
            self.assertFalse(sup._dispatch_step_locked(*args))
        queue = sup_mod._read_queue_entries(self.state)
        self.assertEqual([(e['tid'], e['reason']) for e in queue],
                         [('T-1', 'self-check-resume')])
        self.assertEqual(sup_mod._store_get_position(
            str(self.state), 'T-1')['position'], 'STEP_4')
        self.assertFalse(sup._dispatch_sequence_locked(
            'T-1', 'STEP_5', *args[2:6], 'x', 1))
        self.assertEqual(sup_mod._phase_mod.parse_position(
            sup_mod._store_get_position(str(self.state), 'T-1')['position']),
            ('STEP_5', 1))
        self.assertEqual(self.sp.log[-1]['request'], 'probe')


class SpawnerGoesAway(_Base):
    def dispatch(self, sup, step='STEP_4'):
        return sup._dispatch_step_locked(
            'T-1', step, sup_mod._phase_mod.DispatchTable.load(),
            str(self.log), '', '', 'phase-dispatch')

    def test_a_step_whose_start_fails_waits_at_its_position(self):
        """C-2: no restart is counted, and the step starts later."""
        sup = self.sup()
        with mock.patch.object(sup, '_self_check_blocks', return_value=''), \
                mock.patch.object(spb, '_DOUBTFUL_SECS', 0):
            self.sp.down = True
            self.assertFalse(self.dispatch(sup))
            [entry] = sup_mod._read_queue_entries(self.state)
            self.assertEqual((entry['tid'], entry['reason'],
                              entry['restarts']), ('T-1', 'spawner-resume', 0))
            self.assertEqual(sup_mod._store_get_position(
                str(self.state), 'T-1')['position'], 'STEP_4')
            self.assertIsNone(sup._children.get('T-1'))
            # A sub-step keeps its index.
            table = sup_mod._phase_mod.DispatchTable.load()
            self.assertFalse(sup._dispatch_sequence_locked(
                'T-1', 'STEP_5', table, str(self.log), '', '', 'x', 1))
            self.assertEqual(sup_mod._phase_mod.parse_position(
                sup_mod._store_get_position(
                    str(self.state), 'T-1')['position']), ('STEP_5', 1))
            self.sp.down = False
            with mock.patch.object(sup, '_claude_cmd', '/bin/true'):
                until(lambda: (self.reap(sup), self.dispatch(sup))[1])
        self.assertEqual(sup._children.get('T-1')['step_id'], 'STEP_4')

    def test_another_failure_is_not_parked(self):
        sup = self.sup(None)
        with mock.patch.object(sb.get(), 'start', side_effect=OSError(5, 'x')):
            self.assertFalse(self.dispatch(sup))
        self.assertEqual(list(sup_mod._read_queue_entries(self.state)), [])

    def test_the_lock_is_free_while_the_spawner_hangs(self):
        """C-3: exits are asked for with no lock held."""
        sup = self.sup()
        pid, session = self.worker('exec sleep 300')
        sup._children.add('T-1', pid, generation=1, phase='APPRAISE',
                          session_id=session)
        self.sp.hang = True
        with mock.patch.object(client, 'TIMEOUT', 1.5):
            thread = threading.Thread(target=self.reap, args=(sup,))
            thread.start()
            time.sleep(0.5)
            self.assertTrue(thread.is_alive())
            self.assertTrue(sup._state_lock.acquire(timeout=0.2))
            sup._state_lock.release()
            thread.join(10)
        self.sp.hang = False
        self.assertIsNotNone(sup._children.get('T-1'))


if __name__ == '__main__':
    unittest.main()
