"""
Tests for fleetd/version_drift.py and Supervisor.version_check_cycle
(installed-root-resolution, B3): fleetd notices that it is behind the
installed fleet-controller.

Every case uses a temp HOME and a temp state dir. No case reads the real
install record, starts a fleetd, or sends a notice (the notify call is
stubbed).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_version_drift.py -v
"""

import importlib.util
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import version_drift as vd  # noqa: E402

FLEET = Path(__file__).resolve().parents[2]
REPO = FLEET.parent
MKT = 'test-marketplace'


class _Base(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.mkdtemp(prefix='fleetd-version-')
        self.home = Path(self._tmp) / 'home'
        self.state = Path(self._tmp) / 'state'
        self.state.mkdir()
        (self.home / '.claude' / 'plugins').mkdir(parents=True)

    def tearDown(self):
        shutil.rmtree(self._tmp, ignore_errors=True)

    def _root(self, version, where='cache'):
        if where == 'cache':
            root = (self.home / '.claude' / 'plugins' / 'cache' / MKT
                    / 'fleet-controller' / version)
        else:
            root = Path(self._tmp) / 'checkout' / 'fleet-controller'
        (root / '.claude-plugin').mkdir(parents=True, exist_ok=True)
        (root / '.claude-plugin' / 'plugin.json').write_text(
            json.dumps({'name': 'fleet-controller', 'version': version}))
        return root

    def _record(self, version, text=None):
        path = self.home / '.claude' / 'plugins' / 'installed_plugins.json'
        if text is not None:
            path.write_text(text)
            return
        root = self._root(version)
        path.write_text(json.dumps({'version': 2, 'plugins': {
            f'fleet-controller@{MKT}': [{
                'scope': 'user', 'installPath': str(root), 'version': version,
                'lastUpdated': '2026-01-02T00:00:00.000Z'}]}}))

    def _drift(self, running='0.8.0', env=None, where='cache'):
        return vd.VersionDrift(
            self.state, own_root=self._root(running, where),
            home=str(self.home), env=env if env is not None else {})

    def _sup(self, drift):
        sup = sup_mod.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 'test.pid'),
            spawn_enabled=True, max_concurrent=3)
        sup._version_drift = drift
        sup._notify_version_drift = mock.Mock()
        return sup

    def _cycle(self, sup):
        """One version check; returns (result, stderr text)."""
        err = io.StringIO()
        with redirect_stderr(err), redirect_stdout(io.StringIO()):
            result = sup.version_check_cycle()
        return result, err.getvalue()


class ModeTest(unittest.TestCase):
    def test_auto_is_warn_without_a_service_manager(self):
        self.assertEqual(vd.resolved_action({}), 'warn')

    def test_auto_is_exit_under_a_service_manager(self):
        self.assertEqual(vd.resolved_action({'INVOCATION_ID': 'abc'}), 'exit')

    def test_explicit_values(self):
        for value in ('warn', 'exit', 'off'):
            self.assertEqual(vd.resolved_action(
                {'FLEETD_VERSION_CHECK': value, 'INVOCATION_ID': 'abc'}), value)

    def test_unknown_value_reads_as_auto(self):
        self.assertEqual(vd.check_mode({'FLEETD_VERSION_CHECK': 'yes'}), 'auto')


class ReadTest(_Base):
    def test_same_version(self):
        self._record('0.8.0')
        drift = self._drift('0.8.0')
        self.assertEqual([drift.check() for _ in range(3)], ['same'] * 3)

    def test_checkout_never_compares(self):
        self._record('0.9.0')
        drift = self._drift('0.8.0', where='checkout')
        self.assertEqual([drift.check() for _ in range(3)], ['checkout'] * 3)

    def test_off(self):
        self._record('0.9.0')
        drift = self._drift('0.8.0', env={'FLEETD_VERSION_CHECK': 'off'})
        self.assertEqual([drift.check() for _ in range(3)], ['off'] * 3)

    def test_two_differing_reads_confirm(self):
        self._record('0.9.0')
        drift = self._drift('0.8.0')
        self.assertEqual(drift.check(), 'pending')
        self.assertIsNone(drift.installed)
        self.assertEqual(drift.check(), 'drift')
        self.assertEqual((drift.running, drift.installed), ('0.8.0', '0.9.0'))

    def test_one_differing_read_then_same_is_no_drift(self):
        self._record('0.9.0')
        drift = self._drift('0.8.0')
        self.assertEqual(drift.check(), 'pending')
        self._record('0.8.0')
        self.assertEqual(drift.check(), 'same')
        self._record('0.9.0')
        self.assertEqual(drift.check(), 'pending')

    def test_two_reads_must_name_the_same_version(self):
        drift = self._drift('0.8.0')
        self._record('0.9.0')
        self.assertEqual(drift.check(), 'pending')
        self._record('0.9.1')
        self.assertEqual(drift.check(), 'pending')
        self.assertEqual(drift.check(), 'drift')
        self.assertEqual(drift.installed, '0.9.1')

    def test_unreadable_record_is_never_drift(self):
        drift = self._drift('0.8.0')
        self._record(None, text='{"version": 2, "plugins": {')
        with mock.patch.object(vd._plugin_root_mod.time, 'sleep'):
            self.assertEqual([drift.check() for _ in range(4)],
                             ['unreadable'] * 4)

    def test_no_record_and_unknown_format_are_no_reading(self):
        drift = self._drift('0.8.0')
        self.assertEqual(drift.check(), 'unreadable')
        self._record(None, text='{"version": 3, "plugins": {}}')
        self.assertEqual(drift.check(), 'unreadable')

    def test_one_bad_read_between_two_good_ones(self):
        self._record('0.8.0')
        drift = self._drift('0.8.0')
        self.assertEqual(drift.check(), 'same')
        self._record(None, text='not json')
        with mock.patch.object(vd._plugin_root_mod.time, 'sleep'):
            self.assertEqual(drift.check(), 'unreadable')
        self._record('0.8.0')
        self.assertEqual(drift.check(), 'same')

    def test_a_reader_that_raises_is_no_reading(self):
        def boom():
            raise RuntimeError('reader broke')
        drift = vd.VersionDrift(self.state, own_root=self._root('0.8.0'),
                                home=str(self.home), env={}, records=boom)
        self.assertEqual(drift.check(), 'unreadable')


class WarnTest(_Base):
    def test_warn_path(self):
        self._record('0.9.0')
        sup = self._sup(self._drift('0.8.0'))
        first, err1 = self._cycle(sup)
        self.assertIsNone(first)
        self.assertEqual(err1, '')
        self.assertIsNone(sup._health_state['version_drift'])
        second, err2 = self._cycle(sup)
        self.assertIsNone(second)
        self.assertEqual(sup.exit_code, 0)
        self.assertFalse(sup._version_drain)
        self.assertEqual(len(err2.strip().splitlines()), 1)
        self.assertIn('0.8.0', err2)
        self.assertIn('0.9.0', err2)
        self.assertEqual(sup._health_state['version_drift'],
                         {'running': '0.8.0', 'installed': '0.9.0',
                          'action': 'warn'})
        self.assertEqual(sup._health_state['installed_version'], '0.9.0')
        state = json.loads((self.state / vd.STATE_FILE).read_text())
        self.assertEqual((state['running'], state['installed'],
                          state['action'], state['pid']),
                         ('0.8.0', '0.9.0', 'warn', os.getpid()))
        self.assertFalse((self.state / vd.GUARD_FILE).exists())
        text = sup._notify_version_drift.call_args[0][0]
        self.assertIn('0.8.0', text)
        self.assertIn('0.9.0', text)

    def test_notice_once_log_line_each_cycle(self):
        self._record('0.9.0')
        sup = self._sup(self._drift('0.8.0'))
        self._cycle(sup)
        lines = 0
        for _ in range(10):
            _, err = self._cycle(sup)
            lines += len(err.strip().splitlines())
        self.assertEqual(lines, 10)
        self.assertEqual(sup._notify_version_drift.call_count, 1)

    def test_a_restarted_fleetd_does_not_send_the_notice_again(self):
        self._record('0.9.0')
        first = self._sup(self._drift('0.8.0'))
        self._cycle(first)
        self._cycle(first)
        second = self._sup(self._drift('0.8.0'))
        self._cycle(second)
        self._cycle(second)
        self.assertEqual(second._notify_version_drift.call_count, 0)

    def test_a_new_pair_gets_its_own_notice(self):
        self._record('0.9.0')
        sup = self._sup(self._drift('0.8.0'))
        self._cycle(sup)
        self._cycle(sup)
        self._record('0.9.1')
        self._cycle(sup)
        self._cycle(sup)
        self.assertEqual(sup._notify_version_drift.call_count, 2)

    def test_back_in_step_clears_the_state(self):
        self._record('0.9.0')
        sup = self._sup(self._drift('0.8.0'))
        self._cycle(sup)
        self._cycle(sup)
        self._record('0.8.0')
        _, err = self._cycle(sup)
        self.assertEqual(err, '')
        self.assertIsNone(sup._health_state['version_drift'])
        self.assertEqual(sup._health_state['installed_version'], '0.8.0')
        self.assertFalse((self.state / vd.STATE_FILE).exists())

    def test_same_version_logs_and_sends_nothing(self):
        self._record('0.8.0')
        sup = self._sup(self._drift('0.8.0'))
        for _ in range(3):
            result, err = self._cycle(sup)
            self.assertIsNone(result)
            self.assertEqual(err, '')
        sup._notify_version_drift.assert_not_called()
        self.assertEqual(os.listdir(self.state), [])

    def test_checkout_and_off_do_nothing(self):
        self._record('0.9.0')
        for drift in (self._drift('0.8.0', where='checkout'),
                      self._drift('0.8.0',
                                  env={'FLEETD_VERSION_CHECK': 'off'})):
            sup = self._sup(drift)
            for _ in range(3):
                result, err = self._cycle(sup)
                self.assertIsNone(result)
                self.assertEqual(err, '')
            sup._notify_version_drift.assert_not_called()
            self.assertIsNone(sup._health_state['version_drift'])

    def test_unreadable_record_does_nothing(self):
        self._record(None, text='{"version": 2,')
        sup = self._sup(self._drift('0.8.0', env={'INVOCATION_ID': 'x'}))
        with mock.patch.object(vd._plugin_root_mod.time, 'sleep'):
            for _ in range(3):
                result, err = self._cycle(sup)
                self.assertIsNone(result)
                self.assertEqual(err, '')
        self.assertEqual(sup.exit_code, 0)

    def test_the_check_never_raises_into_the_cycle(self):
        sup = self._sup(self._drift('0.8.0'))
        sup._version_drift.check = mock.Mock(side_effect=RuntimeError('x'))
        result, err = self._cycle(sup)
        self.assertIsNone(result)
        self.assertIn('version check failed', err)
        sup._version_drift = None
        self.assertEqual(self._cycle(sup), (None, ''))


class ExitTest(_Base):
    MANAGED = {'INVOCATION_ID': 'unit-1'}

    def test_exit_under_a_service_manager(self):
        self._record('0.9.0')
        sup = self._sup(self._drift('0.8.0', env=self.MANAGED))
        self.assertIsNone(self._cycle(sup)[0])
        result, err = self._cycle(sup)
        self.assertEqual(result, 'exit')
        self.assertEqual(sup.exit_code, 75)
        self.assertEqual(vd.EXIT_CODE, 75)
        self.assertTrue(sup._version_drain)
        self.assertEqual(len(err.strip().splitlines()), 1)
        guard = json.loads((self.state / vd.GUARD_FILE).read_text())
        self.assertEqual((guard['running'], guard['installed']),
                         ('0.8.0', '0.9.0'))
        self.assertEqual(sup._notify_version_drift.call_count, 1)
        self.assertEqual(sup._health_state['version_drift']['action'], 'exit')

    def test_exit_by_flag_without_a_service_manager(self):
        self._record('0.9.0')
        sup = self._sup(self._drift(
            '0.8.0', env={'FLEETD_VERSION_CHECK': 'exit'}))
        self._cycle(sup)
        self.assertEqual(self._cycle(sup)[0], 'exit')

    def test_warn_flag_wins_over_a_service_manager(self):
        self._record('0.9.0')
        sup = self._sup(self._drift(
            '0.8.0', env={'FLEETD_VERSION_CHECK': 'warn', **self.MANAGED}))
        self._cycle(sup)
        self.assertIsNone(self._cycle(sup)[0])
        self.assertEqual(sup.exit_code, 0)

    def test_no_new_worker_once_exit_is_decided(self):
        self._record('0.9.0')
        sup = self._sup(self._drift('0.8.0', env=self.MANAGED))
        self._cycle(sup)
        self._cycle(sup)
        with mock.patch.object(sup_mod, '_read_queue_entries') as read:
            self.assertEqual(sup._consume_queue(), set())
            read.assert_not_called()

    def test_no_exit_while_a_spawn_is_in_flight(self):
        self._record('0.9.0')
        sup = self._sup(self._drift(
            '0.8.0', env={'FLEETD_VERSION_CHECK': 'exit'}))
        self._cycle(sup)
        held, release = threading.Event(), threading.Event()

        def _dispatching():
            with sup._state_lock:
                held.set()
                release.wait(10)

        thread = threading.Thread(target=_dispatching)
        thread.start()
        try:
            self.assertTrue(held.wait(10))
            result, err = self._cycle(sup)
            self.assertIsNone(result)
            self.assertEqual(sup.exit_code, 0)
            self.assertIn('in flight', err)
            self.assertFalse((self.state / vd.GUARD_FILE).exists())
        finally:
            release.set()
            thread.join(10)
        self.assertEqual(self._cycle(sup)[0], 'exit')

    def test_no_exit_while_an_inspector_worker_is_parked(self):
        self._record('0.9.0')
        sup = self._sup(self._drift(
            '0.8.0', env={'FLEETD_VERSION_CHECK': 'exit'}))
        sup._children.add('TST-1', 4242, phase='INSPECTOR', aux={'k': 'v'})
        self._cycle(sup)
        self.assertIsNone(self._cycle(sup)[0])
        sup._children.remove('TST-1')
        self.assertEqual(self._cycle(sup)[0], 'exit')

    def test_under_a_service_manager_exit_waits_for_running_workers(self):
        self._record('0.9.0')
        sup = self._sup(self._drift('0.8.0', env=self.MANAGED))
        sup._children.add('TST-2', 4243)
        self._cycle(sup)
        result, err = self._cycle(sup)
        self.assertIsNone(result)
        self.assertEqual(sup.exit_code, 0)
        self.assertTrue(sup._version_drain)
        self.assertIn('1 worker(s) still running', err)
        self.assertFalse((self.state / vd.GUARD_FILE).exists())
        sup._children.remove('TST-2')
        self.assertEqual(self._cycle(sup)[0], 'exit')

    def test_sidecars_do_not_hold_the_exit(self):
        self._record('0.9.0')
        sup = self._sup(self._drift('0.8.0', env=self.MANAGED))
        sup._children.add(sup_mod.otel_service_id(), 4244)
        sup._children.add(sup_mod.observer_service_id(), 4245)
        self._cycle(sup)
        self.assertEqual(self._cycle(sup)[0], 'exit')

    def test_without_a_service_manager_a_running_worker_does_not_hold(self):
        self._record('0.9.0')
        sup = self._sup(self._drift(
            '0.8.0', env={'FLEETD_VERSION_CHECK': 'exit'}))
        sup._children.add('TST-3', 4246)
        self._cycle(sup)
        self.assertEqual(self._cycle(sup)[0], 'exit')

    def test_loop_guard_same_pair_warns_and_stays_up(self):
        self._record('0.9.0')
        first = self._sup(self._drift('0.8.0', env=self.MANAGED))
        self._cycle(first)
        self.assertEqual(self._cycle(first)[0], 'exit')

        second = self._sup(self._drift('0.8.0', env=self.MANAGED))
        self._cycle(second)
        for _ in range(3):
            result, err = self._cycle(second)
            self.assertIsNone(result)
            self.assertIn('already exited once', err)
        self.assertEqual(second.exit_code, 0)
        self.assertFalse(second._version_drain)
        self.assertEqual(second._health_state['version_drift']['action'],
                         'warn')

    def test_loop_guard_does_not_hold_another_pair(self):
        self._record('0.9.0')
        first = self._sup(self._drift('0.8.0', env=self.MANAGED))
        self._cycle(first)
        self._cycle(first)
        self._record('0.9.1')
        second = self._sup(self._drift('0.8.0', env=self.MANAGED))
        self._cycle(second)
        self.assertEqual(self._cycle(second)[0], 'exit')

    def test_loop_guard_is_cleared_when_versions_agree(self):
        self._record('0.9.0')
        first = self._sup(self._drift('0.8.0', env=self.MANAGED))
        self._cycle(first)
        self._cycle(first)
        self.assertTrue((self.state / vd.GUARD_FILE).exists())
        restarted = self._sup(self._drift('0.9.0', env=self.MANAGED))
        self._cycle(restarted)
        self.assertFalse((self.state / vd.GUARD_FILE).exists())


class RunLoopTest(_Base):
    """run_observe leaves its loop on 'exit' and main() exits 75 after it."""

    def _observe(self, results):
        sup = self._sup(self._drift('0.8.0'))
        answers = iter(results)

        def _check():
            answer = next(answers)
            if answer == 'exit':
                sup.exit_code = vd.EXIT_CODE
            return answer

        sup.version_check_cycle = mock.Mock(side_effect=_check)
        sup._cycle_interval = 0.01
        health = mock.Mock()
        names = ('acquire_lock', 'ensure_log_dir_anchor', 'scan_workers',
                 'reconcile_orphaned_tickets', 'maybe_spawn_otel',
                 'maybe_spawn_observer', 'lib_sync_cycle',
                 'run_detection_cycle', '_reap_children',
                 '_process_kill_requests', 'poll_adopted_workers',
                 '_merge_poll_sweep', '_score_export_sweep', '_consume_queue',
                 '_hold_reconcile_pass', '_human_hold_intake_pass',
                 '_gate_hold_intake_pass', '_board_pusher_pass', 'stop_otel',
                 'stop_observer', 'release_lock')
        for name in names:
            setattr(sup, name, mock.Mock())
        with mock.patch.object(sup_mod, 'HealthServer', return_value=health), \
                mock.patch.object(sup_mod.signal, 'signal'), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            sup.run_observe()
        return sup, health

    def test_exit_at_the_first_boundary_runs_no_loop_pass(self):
        sup, health = self._observe(['exit'])
        self.assertEqual(sup.exit_code, 75)
        sup._consume_queue.assert_not_called()
        sup.release_lock.assert_called_once()
        health.shutdown.assert_called_once()

    def test_exit_after_a_later_cycle(self):
        sup, _ = self._observe([None, None, 'exit'])
        self.assertEqual(sup.exit_code, 75)
        self.assertEqual(sup._consume_queue.call_count, 2)
        self.assertEqual(sup.run_detection_cycle.call_count, 3)
        sup.release_lock.assert_called_once()

    def test_main_exits_with_the_code_after_the_run_loop(self):
        spec = importlib.util.spec_from_file_location(
            'fleetd_main_under_test', FLEET / 'fleetd' / '__main__.py')
        main_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(main_mod)
        order = []
        for code, expect in ((75, 75), (0, None)):
            fake = mock.Mock()
            fake.exit_code = code
            fake.run_observe.side_effect = lambda: order.append('loop done')
            # With FLEET_CONTROL_FACTS exported, main() runs a gate this test
            # is not about: the flag is unset here (review-5 N-e).
            env = {k: v for k, v in os.environ.items()
                   if k not in ('FLEET_CONTROL_FACTS',
                                'FLEET_CONTROL_FACTS_DIR')}
            with mock.patch.dict(os.environ, env, clear=True), \
                    mock.patch.object(main_mod, 'Supervisor', return_value=fake), \
                    mock.patch.object(main_mod, '_run_startup_env_check'), \
                    mock.patch.object(main_mod, '_run_phase_dispatch_gate'), \
                    mock.patch.object(sys, 'argv', ['fleetd']):
                if expect is None:
                    main_mod.main(deployment_file='/nonexistent/d.json')
                else:
                    with self.assertRaises(SystemExit) as caught:
                        main_mod.main(deployment_file='/nonexistent/d.json')
                    self.assertEqual(caught.exception.code, expect)
        self.assertEqual(order, ['loop done', 'loop done'])


class SurfaceTest(_Base):
    """Health payload, pidfile, dashboard line and overseer line."""

    def test_health_state_and_pidfile_carry_the_version(self):
        own = vd.own_version(str(FLEET))
        self.assertTrue(own)
        sup = self._sup(self._drift('0.8.0'))
        self.assertEqual(sup._health_state['version'], own)
        self.assertIn('installed_version', sup._health_state)
        sup.acquire_lock()
        try:
            lines = (self.state / 'test.pid').read_text().split('\n')
            self.assertEqual(lines[0], str(os.getpid()))
            self.assertEqual(lines[1], own)
        finally:
            sup.release_lock()

    def test_health_endpoint_payload_has_the_pair(self):
        sent = {}
        handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
        handler.supervisor_state = {
            'version': '0.8.0', 'installed_version': '0.9.0',
            'version_drift': {'running': '0.8.0', 'installed': '0.9.0',
                              'action': 'warn'}}
        handler._send_json = lambda status, payload: sent.update(payload)
        handler._handle_health()
        self.assertEqual(sent['version'], '0.8.0')
        self.assertEqual(sent['installed_version'], '0.9.0')
        self.assertEqual(sent['version_drift']['action'], 'warn')

    def _dashboard_line(self, workspace):
        script = ('source "$1" >/dev/null 2>&1; '
                  'fleet_version_drift_line "$2"')
        env = {'HOME': str(self.home), 'PATH': os.environ.get('PATH', ''),
               'TICKET_LIB_SYNC_CHECK': 'off'}
        out = subprocess.run(
            ['bash', '-c', script, '_',
             str(FLEET / 'lib' / 'fleet-dashboard.sh'), str(workspace)],
            capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(out.returncode, 0, out.stderr)
        return out.stdout.strip()

    def _overseer(self):
        spec = importlib.util.spec_from_file_location(
            'overseer_report_under_test',
            REPO / 'ticket-auto-pipeline' / 'skills' / 'ticket-overseer'
            / 'report.py')
        mod = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = mod
        try:
            spec.loader.exec_module(mod)
        finally:
            sys.modules.pop(spec.name, None)
        return mod

    def _state_file(self, pid, action='warn'):
        (self.state / vd.STATE_FILE).write_text(json.dumps({
            'pid': pid, 'running': '0.8.0', 'installed': '0.9.0',
            'action': action, 'noticed': True, 'at': '2026-01-02T00:00:00Z'}))

    def _dead_pid(self):
        """A pid no process can have. A reaped child's pid is not enough:
        under a full parallel test run the pid space wraps within minutes,
        and the pid can belong to a live process again. Linux hands out
        pids below kernel.pid_max only, so pid_max itself is never live."""
        try:
            with open('/proc/sys/kernel/pid_max') as fh:
                return int(fh.read().strip())
        except (OSError, ValueError):
            proc = subprocess.Popen([sys.executable, '-c', 'pass'])
            proc.wait(timeout=10)
            return proc.pid

    def test_dashboard_line_names_both_versions(self):
        self.assertEqual(self._dashboard_line(self.state), '')
        self._state_file(os.getpid())
        line = self._dashboard_line(self.state)
        self.assertIn('0.8.0', line)
        self.assertIn('0.9.0', line)
        self.assertEqual(len(line.splitlines()), 1)

    def test_dashboard_line_ignores_a_stopped_fleetd(self):
        self._state_file(self._dead_pid())
        self.assertEqual(self._dashboard_line(self.state), '')

    def test_dashboard_and_report_print_the_line(self):
        self._state_file(os.getpid(), action='exit')
        data = json.dumps({'pipelines': [], 'fleet_wide': [], 'summary': {
            'total': 0, 'healthy': 0, 'warn': 0, 'kill': 0, 'restart': 0}})
        script = ('source "$1" >/dev/null 2>&1; '
                  'fleet_render_dashboard_from_data "$2" "$3"; '
                  'fleet_write_report_from_data "$2" "$3" >/dev/null; '
                  'cat "$3/reports/fleet-dashboard.md"')
        env = {'HOME': str(self.home), 'PATH': os.environ.get('PATH', ''),
               'TICKET_LIB_SYNC_CHECK': 'off'}
        out = subprocess.run(
            ['bash', '-c', script, '_',
             str(FLEET / 'lib' / 'fleet-dashboard.sh'), data, str(self.state)],
            capture_output=True, text=True, timeout=60, env=env)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn('Version: fleetd runs fleet-controller 0.8.0, 0.9.0 '
                      'is installed', out.stdout)
        self.assertIn('**Version:** fleetd runs fleet-controller 0.8.0',
                      out.stdout)

    def test_overseer_alert_names_both_versions(self):
        report = self._overseer()
        workspace = Path(self._tmp) / 'ws'
        (workspace / 'logs').mkdir(parents=True)
        self.assertIsNone(report.fleetd_version_alert(str(workspace)))
        self.state = workspace / 'logs'
        self._state_file(os.getpid())
        line = report.fleetd_version_alert(str(workspace))
        self.assertIn('0.8.0', line)
        self.assertIn('0.9.0', line)
        self.assertIn(line, report.generate_status(str(workspace)))
        self._state_file(self._dead_pid())
        self.assertIsNone(report.fleetd_version_alert(str(workspace)))
        (self.state / vd.STATE_FILE).write_text('not json')
        self.assertIsNone(report.fleetd_version_alert(str(workspace)))


if __name__ == '__main__':
    unittest.main()
