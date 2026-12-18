"""The self-check in the supervisor (two-user-split P1).

Hermetic halves of T55 (a broken self-check item: no dispatch, one notice,
never the single-user path) and T91 (an enforcement setting off in a
two-user deployment: phase dispatch off, no dispatch), plus the no-file
proof: with no deployment file the supervisor reads nothing, writes no
status file, adds nothing to `GET /health` and dispatches as before.

The deployment is a scratch file judged by the test (`assurance.load` with
the test's own uid and scratch top) and handed to the supervisor as a
`Deployment`, so no file on the host is read. No worker is forked.
"""

import errno
import io
import json
import os
import shutil
import sys
import tempfile
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import assurance as a  # noqa: E402
from fleetd import enforce_check  # noqa: E402
from fleetd import helper  # noqa: E402
from fleetd import worker_dirs  # noqa: E402
from fleetd import spawn_backend as sb  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

EUID = os.geteuid()


class _FakeBackend(sb.SpawnBackend):
    """Starts nothing; counts the starts."""

    remote_workers = True

    def __init__(self):
        self.starts = []

    def held(self):
        return []

    def holds(self, pid):
        return False

    def problem(self, two_user, managed):
        return ''

    def probe(self):
        return ''

    def start(self, spec):
        self.starts.append(spec.kind)
        raise OSError(errno.EIO, 'fake backend starts nothing')

    def collect(self):
        return []


class _Base(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='fleetd-self-check-'))
        os.chmod(self.root, 0o755)
        self.state = self.root / 'state'
        self.state.mkdir()
        self.previous = sb.set_for_test(_FakeBackend())
        self.stack = ExitStack()
        self.stack.enter_context(redirect_stdout(io.StringIO()))
        self.err = io.StringIO()
        self.stack.enter_context(redirect_stderr(self.err))
        self.stack.enter_context(mock.patch.dict(os.environ))
        # A two-user deployment narrows every helper's environment for the
        # life of the process; its HOME is then the test user's own.
        helper.reset_for_test()
        self.addCleanup(helper.reset_for_test)
        # And sets or removes the scratch directory's owner and group in
        # the environment (slice P4).
        self.addCleanup(worker_dirs.reset_for_test)
        self.stack.enter_context(mock.patch.object(
            helper, '_control_home', lambda: str(self.root)))
        for name in ('DASHBOARD_AUTH_DISABLED', 'FLEET_WORKER_ENV_MODE',
                     'FLEET_SELF_CHECK_SECONDS', 'FLEET_CONTROL_STATE_DIR',
                     'FLEET_HELPER_ENV_MODE'):
            os.environ.pop(name, None)

    def tearDown(self):
        self.stack.close()
        sb.set_for_test(self.previous)
        shutil.rmtree(self.root, ignore_errors=True)

    def deployment(self, **over):
        data = {'version': 1, 'two_user': True, 'managed': False,
                'worker_uid': EUID + 1, 'control_uid': EUID,
                'dashboard_auth': 'required',
                'control_path': ['/usr/local/bin', '/usr/bin', '/bin']}
        data.update(over)
        path = self.root / 'deployment.json'
        path.write_text(json.dumps(data))
        os.chmod(path, 0o644)
        return a.load(path, owner_uid=os.getuid(), top=self.root)

    def sup(self, deployment=None):
        sup = sup_mod.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 'test.pid'),
            spawn_enabled=True, max_concurrent=2,
            deployment_file=deployment)
        sup._notify_version_drift = mock.Mock(return_value=True)
        return sup

    def passing(self):
        """Every item but the deployment file passes."""
        sup_mod.ensure_control_token(self.state)
        self.stack.enter_context(
            mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True))
        os.environ['FLEET_WORKER_ENV_MODE'] = 'allowlist'
        os.environ['FLEETD_WORKSPACE'] = str(self.state)
        # The control directory is the state directory itself.
        os.environ['FLEET_CONTROL_STATE_DIR'] = str(self.state)
        self.stack.enter_context(mock.patch.object(
            sup_mod.Supervisor, '_self_check_script_root',
            staticmethod(lambda: '')))
        # No health server runs in these tests; the listener item has its
        # own tests (test_listen.py).
        self.stack.enter_context(mock.patch.object(
            sup_mod.Supervisor, '_self_check_listen', lambda self: ''))
        # The shared folders have their own tests (test_worker_dirs.py).
        self.stack.enter_context(mock.patch.object(
            sup_mod.Supervisor, '_self_check_worker_dirs',
            lambda self: ''))
        # The job needs a spawner (test_spawner_supervisor.py).
        self.stack.enter_context(mock.patch.object(
            sup_mod.Supervisor, '_self_check_control_git', lambda self: ''))

    def enqueue(self, tid='T-1'):
        entry = {'tid': tid, 'reason': 'dispatched', 'generation': 1,
                 'timestamp': datetime.now(timezone.utc).isoformat()}
        queue = self.state / 'fleet-default-spawn-queue.jsonl'
        with open(queue, 'a') as f:
            f.write(json.dumps(entry) + '\n')
        return queue

    def consume(self, sup):
        """One queue pass; returns the tickets handed to dispatch."""
        handed = []

        def fake_dispatch(tid, reason):
            handed.append(tid)
            return True

        sup.acquire_lock()
        try:
            with mock.patch.object(sup, '_dispatch_phase_locked',
                                   side_effect=fake_dispatch), \
                    mock.patch.object(sup_mod, 'spawn_whole_ticket',
                                      side_effect=OSError('none')) as whole:
                sup._consume_queue()
                if whole.called:
                    handed.append('whole-ticket')
        finally:
            sup.release_lock()
        return handed

    def status_file(self):
        return self.state / 'fleetd-self-check.json'


class NoFileTest(_Base):
    """No deployment file: nothing changes."""

    def test_no_path_reads_nothing(self):
        with mock.patch.object(a, 'load') as load:
            sup = self.sup(None)
        load.assert_not_called()
        self.assertIsNone(sup._self_check)
        sup.self_check_cycle(force=True)
        self.assertNotIn('self_check', sup._health_state)
        self.assertFalse(self.status_file().exists())
        self.assertEqual(sup._self_check_blocks(), '')
        sup._notify_version_drift.assert_not_called()

    def test_absent_file_is_today(self):
        dep = a.load(self.root / 'nope' / 'deployment.json',
                     owner_uid=os.getuid(), top=self.root)
        sup = self.sup(dep)
        sup.self_check_cycle(force=True)
        self.assertNotIn('self_check', sup._health_state)
        self.assertFalse(self.status_file().exists())
        self.enqueue()
        with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True):
            self.assertEqual(self.consume(sup), ['T-1'])

    def test_local_backend_not_refusing(self):
        local = sb.LocalBackend()
        sb.set_for_test(local)
        self.sup(None)
        self.assertTrue(local.starts_workers)

    def test_health_payload_has_no_key(self):
        sup = self.sup(None)
        payload = self._health_payload(sup)
        self.assertNotIn('self_check', payload)

    @staticmethod
    def _health_payload(sup):
        handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
        handler.supervisor_state = sup._health_state
        sent = {}
        handler._send_json = lambda code, body: sent.update(body)
        handler._handle_health()
        return sent


class FailingTest(_Base):
    def test_t55_broken_item_no_dispatch_one_notice(self):
        """T55 (H): one item broken (dashboard authentication off): no
        dispatch, one notice, the queue entry stays."""
        self.passing()
        os.environ['DASHBOARD_AUTH_DISABLED'] = '1'
        sup = self.sup(self.deployment())
        queue = self.enqueue()
        before = queue.read_text()
        sup.self_check_cycle(force=True)
        self.assertEqual(self.consume(sup), [])
        self.assertEqual(queue.read_text(), before)
        self.assertEqual(sup._health_state['self_check']['summary'],
                         'fail dashboard-auth')
        self.assertEqual(sup._notify_version_drift.call_count, 1)
        text = sup._notify_version_drift.call_args[0][0]
        self.assertIn('dashboard-auth', text)
        self.assertEqual(
            sup._notify_version_drift.call_args[1]['thread'],
            'fleetd-self-check')
        # The next checks find the same fault: no second notice.
        sup.self_check_cycle(force=True)
        sup.self_check_cycle(force=True)
        self.assertEqual(sup._notify_version_drift.call_count, 1)
        self.assertEqual(self.consume(sup), [])
        self.assertIn('self-check fail dashboard-auth', self.err.getvalue())

    def test_t91_phase_dispatch_off_no_dispatch(self):
        """T91 (H): an enforcement setting off in a two-user deployment
        (phase dispatch off): no dispatch, never the whole-ticket path."""
        self.passing()
        self.stack.enter_context(
            mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', False))
        sup = self.sup(self.deployment())
        self.enqueue()
        sup.self_check_cycle(force=True)
        self.assertEqual(sup._self_check_blocks(), 'fail phase-dispatch')
        self.assertEqual(self.consume(sup), [])
        self.assertEqual(sup._notify_version_drift.call_count, 1)

    def test_not_run_blocks(self):
        """A present file and no check yet: nothing is dispatched."""
        self.passing()
        sup = self.sup(self.deployment())
        self.enqueue()
        self.assertEqual(self.consume(sup), [])

    def test_bad_file_counts_as_two_user_and_failed(self):
        path = self.root / 'deployment.json'
        path.write_text('{"version": 1}')
        os.chmod(path, 0o666)
        dep = a.load(path, owner_uid=os.getuid(), top=self.root)
        local = sb.LocalBackend()
        sb.set_for_test(local)
        self.passing()
        sup = self.sup(dep)
        self.assertFalse(local.starts_workers)
        sup.self_check_cycle(force=True)
        failed = sup._health_state['self_check']['failed']
        self.assertEqual(failed[:2], ['deployment-file', 'worker-user'])
        self.assertEqual(failed[-2:], ['spawner', 'probe'])
        self.assertEqual(self.consume(sup), [])

    def test_failed_notice_is_retried(self):
        self.passing()
        os.environ['FLEET_WORKER_ENV_MODE'] = 'inherit'
        sup = self.sup(self.deployment())
        sup._notify_version_drift.return_value = False
        sup.self_check_cycle(force=True)
        sup.self_check_cycle(force=True)
        self.assertEqual(sup._notify_version_drift.call_count, 2)

    def test_status_file_and_restart(self):
        self.passing()
        os.environ['FLEET_WORKER_ENV_MODE'] = 'inherit'
        sup = self.sup(self.deployment())
        sup.self_check_cycle(force=True)
        status = json.loads(self.status_file().read_text())
        self.assertEqual(status['pid'], os.getpid())
        self.assertEqual(status['failed'], ['worker-env'])
        self.assertEqual(status['noticed'], ['worker-env'])
        self.assertEqual(self.status_file().stat().st_mode & 0o777, 0o644)
        # A restarted fleetd with the same fault sends no second notice.
        again = self.sup(self.deployment())
        again.self_check_cycle(force=True)
        again._notify_version_drift.assert_not_called()

    def test_health_payload(self):
        self.passing()
        os.environ['FLEET_WORKER_ENV_MODE'] = 'inherit'
        sup = self.sup(self.deployment())
        sup.self_check_cycle(force=True)
        payload = NoFileTest._health_payload(sup)
        self.assertEqual(payload['self_check']['summary'], 'fail worker-env')

    def test_due_interval(self):
        self.passing()
        os.environ['FLEET_SELF_CHECK_SECONDS'] = '600'
        sup = self.sup(self.deployment())
        sup.self_check_cycle()
        first = sup._self_check.last_run
        sup.self_check_cycle()
        self.assertEqual(sup._self_check.last_run, first)
        self.assertEqual(sup._self_check.interval, 600)


class ManagedTest(_Base):
    """The managed items as the supervisor measures them, and what its one
    recorder is given (control-enforcement E1)."""

    def codes(self, sup):
        facts = sup._self_check_facts()
        return facts.control_facts, facts.ledger, facts.enforcement

    def test_the_codes(self):
        self.passing()
        sup = self.sup(self.deployment(managed=True))
        # No recorder: both guards refuse and the judge waits (never an
        # error, bug round B2). No server: the routes cannot be asked.
        self.assertEqual(self.codes(sup), (
            'CONTROL_FACTS_OFF', '', 'ENFORCEMENT_INCOMPLETE_ROUTES'))
        sup._control_facts = True
        self.assertEqual(self.codes(sup)[:2], ('RECORDER_MISSING', ''))
        sup._facts = mock.Mock()
        sup._facts.ledger_problem.return_value = ''
        self.assertEqual(self.codes(sup)[:2],
                         ('', 'CONTROL_HOLDS_UNREADABLE'))
        sup._control_holds = mock.Mock(state_refused='not-json')
        self.assertEqual(self.codes(sup)[1], 'CONTROL_HOLDS_UNREADABLE')
        sup._control_holds.state_refused = ''
        sup._facts.ledger_problem.return_value = 'LEDGER_NOT_ENFORCED'
        self.assertEqual(self.codes(sup)[:2], ('', 'LEDGER_NOT_ENFORCED'))
        sup._facts.ledger_problem.side_effect = RuntimeError('x')
        self.assertEqual(self.codes(sup)[1], 'LEDGER_UNCHECKED')
        sup._facts.ledger_problem = lambda: ''
        with mock.patch.object(enforce_check, 'missing', lambda *a: ''):
            self.assertEqual(self.codes(sup), ('', '', ''))
        with mock.patch.object(enforce_check, 'missing',
                               side_effect=RuntimeError('x')):
            self.assertEqual(self.codes(sup)[2], 'ENFORCEMENT_INCOMPLETE')

    def test_not_managed_measures_nothing(self):
        self.passing()
        sup = self.sup(self.deployment())
        sup._control_facts = True
        sup._facts = mock.Mock()
        self.assertEqual(self.codes(sup), ('', '', ''))
        sup._facts.ledger_problem.assert_not_called()

    def test_a_managed_fleetd_with_a_part_missing_starts_nothing(self):
        """This one has no recorder and no server (`enforce_check`)."""
        self.passing()
        sup = self.sup(self.deployment(managed=True))
        self.enqueue()
        sup.self_check_cycle(force=True)
        self.assertIn('enforcement', sup._self_check_blocks())
        self.assertEqual(self.consume(sup), [])

    def test_the_recorder_gets_the_level_of_the_file(self):
        """Before any self-check, and also after a failed one."""
        from fleetd import facts as facts_mod
        self.passing()
        for over, want in (({}, ('cooperative', False)),
                           ({'managed': True}, ('enforced', True))):
            for checked in (False, True):
                sup = self.sup(self.deployment(**over))
                if checked:
                    sup.self_check_cycle(force=True)
                sup._control_facts = True
                with mock.patch.object(facts_mod, 'Recorder') as made:
                    sup.control_facts_start()
                kwargs = made.call_args[1]
                self.assertEqual((kwargs['assurance'](), kwargs['managed']),
                                 want)
                self.assertIs(kwargs['untrusted'], False)

    def test_the_recorder_is_told_of_a_file_it_cannot_trust(self):
        from fleetd import facts as facts_mod
        self.passing()
        self.deployment(managed=True)
        path = self.root / 'deployment.json'
        os.chmod(path, 0o666)
        sup = self.sup(a.load(path, owner_uid=os.getuid(), top=self.root))
        sup._control_facts = True
        with mock.patch.object(facts_mod, 'Recorder') as made:
            sup.control_facts_start()
        kwargs = made.call_args[1]
        self.assertEqual((kwargs['assurance'](), kwargs['managed'],
                          kwargs['untrusted']), ('cooperative', False, True))


class PassingTest(_Base):
    def test_all_items_pass_dispatches(self):
        self.passing()
        sup = self.sup(self.deployment())
        self.enqueue()
        sup.self_check_cycle(force=True)
        self.assertEqual(sup._health_state['self_check']['result'], 'pass')
        self.assertEqual(self.consume(sup), ['T-1'])
        sup._notify_version_drift.assert_not_called()

    def test_a_file_with_no_spawner_socket_fails_the_check(self):
        local = sb.LocalBackend()
        sb.set_for_test(local)
        self.passing()
        sup = self.sup(self.deployment())
        self.assertFalse(local.starts_workers)
        self.enqueue()
        sup.self_check_cycle(force=True)
        self.assertEqual(sup._self_check_blocks(), 'fail spawner probe')
        self.assertEqual(self.consume(sup), [])


class ContinuationGateTest(_Base):
    """A failed self-check refuses a phase or router spawn before anything
    is prepared for it; no file never refuses."""

    def test_failed_check_refuses_phase_spawn(self):
        self.passing()
        os.environ['FLEET_WORKER_ENV_MODE'] = 'inherit'
        sup = self.sup(self.deployment())
        sup.self_check_cycle(force=True)
        with mock.patch.object(sup_mod, 'spawn_phase_worker') as worker, \
                mock.patch.object(sup, '_facts_prepare') as prepare:
            with self.assertRaises(sup_mod.SpawnError):
                sup.spawn_phase('T-1', 'STEP_1', str(self.state / 'x.log'))
            with self.assertRaises(sup_mod.SpawnError):
                sup.spawn_router_aux('T-1', mock.Mock(),
                                     str(self.state / 'x.log'))
        worker.assert_not_called()
        prepare.assert_not_called()

    def test_backend_without_the_attribute_cannot_start(self):
        class Bare(sb.SpawnBackend):
            pass
        sb.set_for_test(Bare())
        self.passing()
        sup = self.sup(self.deployment())
        sup.self_check_cycle(force=True)
        self.assertEqual(sup._self_check_blocks(), 'fail spawner probe')

    def test_no_file_never_refuses(self):
        sup = self.sup(None)
        with mock.patch.object(sup_mod, 'spawn_phase_worker',
                               side_effect=OSError('reached')):
            with self.assertRaises(OSError) as raised:
                sup.spawn_phase('T-1', 'STEP_1', str(self.state / 'x.log'))
        self.assertEqual(str(raised.exception), 'reached')


class LocalBackendRefusalTest(unittest.TestCase):
    """Task P1.4, keyed by kind: workers refused, sidecars still start."""

    def test_worker_refused(self):
        backend = sb.LocalBackend()
        self.assertTrue(backend.starts_workers)
        backend.refuse_workers()
        self.assertFalse(backend.starts_workers)
        with self.assertRaises(OSError) as raised:
            backend.start(sb.LaunchSpec(sb.KIND_WORKER, ['true'],
                                        dict(os.environ)))
        self.assertEqual(raised.exception.errno, errno.EPERM)
        self.assertEqual(backend.started(), [])

    def test_sidecar_still_starts(self):
        backend = sb.LocalBackend()
        backend.refuse_workers()
        handle = backend.start(sb.LaunchSpec(
            sb.KIND_SIDECAR, ['true'], {'PATH': os.environ.get('PATH', '')}))
        self.assertEqual(handle.kind, sb.KIND_SIDECAR)
        for _ in range(200):
            if not backend.alive(handle) or backend.reap(handle):
                break
            import time
            time.sleep(0.01)
        backend.reap(handle)


if __name__ == '__main__':
    unittest.main()
