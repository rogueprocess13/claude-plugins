"""
Tests for fleetd's entry point (fleetd/__main__.py), scoped to
`_run_startup_env_check` — the process-start gate on `lib/fleet-env-check.sh`.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_main.py -v

Covers issue #341 finding 3: a startup gate failure used to reach only
stderr, which nothing reads for an unattended cron/systemd restart. These
tests assert the Slack notify call fires (or doesn't) alongside the existing
stderr/exit behavior — never in place of it.
"""

import contextlib
import io
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import __main__ as main_mod  # noqa: E402


class TestRunStartupEnvCheck(unittest.TestCase):

    def _run(self, returncode, state_dir='/tmp/fake-state-dir'):
        calls = []
        with mock.patch.object(main_mod, '_notify_gate_stop',
                               lambda *a, **kw: calls.append((a, kw))), \
             mock.patch.object(main_mod.subprocess, 'run') as run_mock, \
             mock.patch.object(sys, 'exit', side_effect=SystemExit) as exit_mock:
            run_mock.return_value = mock.Mock(
                returncode=returncode, stdout='NAME|FAIL|reason', stderr='')
            raised = False
            try:
                main_mod._run_startup_env_check(state_dir)
            except SystemExit:
                raised = True
        return calls, exit_mock.called, raised

    def test_failure_notifies_and_exits(self):
        calls, exited, raised = self._run(returncode=1)
        self.assertTrue(exited)
        self.assertTrue(raised)
        self.assertEqual(len(calls), 1)
        args, kwargs = calls[0]
        # (fleet_lib_dir, state_dir, tid, gate_stop_code, detail)
        self.assertEqual(args[2], main_mod._STARTUP_PSEUDO_TID)
        self.assertEqual(args[3], 'FLEETD_STARTUP_ENV_CHECK_FAILED')

    def test_success_does_not_notify_or_exit(self):
        calls, exited, raised = self._run(returncode=0)
        self.assertFalse(exited)
        self.assertFalse(raised)
        self.assertEqual(calls, [])

    def test_opt_out_skips_the_check_entirely(self):
        with mock.patch.dict('os.environ', {'FLEET_STARTUP_ENV_CHECK': 'false'}), \
             mock.patch.object(main_mod, '_notify_gate_stop') as notify, \
             mock.patch.object(main_mod.subprocess, 'run') as run_mock:
            main_mod._run_startup_env_check('/tmp/fake-state-dir')
        run_mock.assert_not_called()
        notify.assert_not_called()

    def test_missing_state_dir_falls_back_to_resolve_state_dir(self):
        with mock.patch.object(main_mod, '_resolve_state_dir',
                               return_value=Path('/tmp/resolved')) as resolve, \
             mock.patch.object(main_mod, '_notify_gate_stop') as notify, \
             mock.patch.object(main_mod.subprocess, 'run') as run_mock, \
             mock.patch.object(sys, 'exit', side_effect=SystemExit):
            run_mock.return_value = mock.Mock(returncode=1, stdout='', stderr='')
            try:
                main_mod._run_startup_env_check(None)
            except SystemExit:
                pass
        resolve.assert_called_once()
        notify.assert_called_once()
        self.assertEqual(notify.call_args[0][1], Path('/tmp/resolved'))


class TestPhaseDispatchGate(unittest.TestCase):
    """Track 0.5: classify_phase fails a loop-bearing phase closed when no
    verdict was recorded, and only router-step.sh post-spawn records one on
    the phase-dispatch path. Phase dispatch without FLEET_ROUTER_STEP_SHELL
    would fail every VERIFY, so fleetd refuses to start that combination."""

    def _gate(self, env):
        calls = []
        with mock.patch.dict('os.environ', env, clear=False), \
             mock.patch.object(main_mod, '_notify_gate_stop',
                               lambda *a, **kw: calls.append(a)), \
             mock.patch.object(sys, 'exit', side_effect=SystemExit) as exit_mock:
            raised = False
            try:
                main_mod._run_phase_dispatch_gate('/tmp/fake-state-dir')
            except SystemExit:
                raised = True
        return calls, exit_mock.called and raised

    def test_phase_dispatch_without_router_steps_refuses_to_start(self):
        for router in ('false', '', 'TRUE', '1'):
            with self.subTest(router=router):
                calls, exited = self._gate({
                    'FLEET_PHASE_DISPATCH_ENABLE': 'true',
                    'FLEET_ROUTER_STEP_SHELL': router})
                self.assertTrue(exited)
                self.assertEqual(len(calls), 1)
                self.assertEqual(calls[0][3],
                                 'FLEETD_PHASE_DISPATCH_NEEDS_ROUTER_STEP')

    def test_phase_dispatch_with_router_steps_starts(self):
        calls, exited = self._gate({'FLEET_PHASE_DISPATCH_ENABLE': 'true',
                                    'FLEET_ROUTER_STEP_SHELL': 'true'})
        self.assertFalse(exited)
        self.assertEqual(calls, [])

    def test_ticket_level_dispatch_is_unaffected(self):
        for router in ('true', 'false'):
            with self.subTest(router=router):
                calls, exited = self._gate({
                    'FLEET_PHASE_DISPATCH_ENABLE': 'false',
                    'FLEET_ROUTER_STEP_SHELL': router})
                self.assertFalse(exited)
                self.assertEqual(calls, [])

    def test_the_env_check_opt_out_does_not_skip_it(self):
        calls, exited = self._gate({'FLEET_PHASE_DISPATCH_ENABLE': 'true',
                                    'FLEET_ROUTER_STEP_SHELL': 'false',
                                    'FLEET_STARTUP_ENV_CHECK': 'false'})
        self.assertTrue(exited)

    def test_main_runs_the_gate_before_building_the_supervisor(self):
        order = []
        # Hermetic: the host's FLEET_CONTROL_FACTS, FLEET_SCRIPT_ROOT and
        # FLEET_CONTROL_STATE_DIR must not decide this test.
        with mock.patch.object(main_mod, 'script_root_gate',
                               lambda *a: None), \
             mock.patch.object(main_mod, 'control_facts_gate',
                               lambda *a, **k: None), \
             mock.patch.object(main_mod, '_run_startup_env_check',
                               lambda *a: order.append('env')), \
             mock.patch.object(main_mod, '_run_phase_dispatch_gate',
                               lambda *a: order.append('phase')), \
             mock.patch.object(main_mod, 'Supervisor') as sup_cls, \
             mock.patch.object(sys, 'argv', ['fleetd']):
            sup_cls.side_effect = lambda **kw: order.append('sup') or mock.Mock()
            main_mod.main(deployment_file='/nonexistent/d.json')
        self.assertEqual(order, ['env', 'phase', 'sup'])


class TestPortArgument(unittest.TestCase):
    """`--port` with a value that is no whole number: one line on stderr and
    exit 1, before any gate runs and before a supervisor exists."""

    def _main(self, argv):
        """main() with every gate and the supervisor replaced: (exit code,
        stderr, the names that ran, the supervisor's arguments)."""
        ran = []
        err = io.StringIO()
        code = None
        gates = ('listen_gate', 'script_root_gate', 'two_user_pipeline_gate',
                 'control_facts_gate', '_run_startup_env_check',
                 '_run_phase_dispatch_gate')
        with contextlib.ExitStack() as stack:
            for name in gates:
                stack.enter_context(mock.patch.object(
                    main_mod, name,
                    lambda *a, _n=name, **k: ran.append(_n)))
            stack.enter_context(mock.patch.object(
                main_mod, 'control_state_gate', lambda state_dir: state_dir))
            sup_cls = stack.enter_context(
                mock.patch.object(main_mod, 'Supervisor'))
            sup_cls.return_value.exit_code = 0
            stack.enter_context(mock.patch.object(sys, 'argv', argv))
            stack.enter_context(contextlib.redirect_stderr(err))
            try:
                main_mod.main(deployment_file='/nonexistent/d.json')
            except SystemExit as exc:
                code = exc.code
        kwargs = sup_cls.call_args.kwargs if sup_cls.called else None
        return code, err.getvalue(), ran, kwargs

    def test_a_port_that_is_no_number_is_refused_in_one_line(self):
        for value in ('abc', '', '21001x', '2.5', '0x10'):
            with self.subTest(value=value):
                code, err, ran, kwargs = self._main(
                    ['fleetd', '--port', value])
                self.assertEqual(code, 1)
                self.assertIn('--port', err)
                self.assertIn('fleetd does not start', err)
                self.assertNotIn('Traceback', err)
                self.assertEqual(err.count('\n'), 1)
                self.assertEqual(ran, [])
                self.assertIsNone(kwargs)

    def test_a_port_number_reaches_the_supervisor_as_before(self):
        for value, want in (('21002', 21002), (' 21002 ', 21002),
                            ('0', 0), ('-1', -1)):
            with self.subTest(value=value):
                code, err, ran, kwargs = self._main(
                    ['fleetd', '--port', value])
                self.assertIsNone(code)
                self.assertEqual(err, '')
                self.assertEqual(kwargs['port'], want)

    def test_no_port_argument_leaves_the_port_to_the_supervisor(self):
        code, err, ran, kwargs = self._main(['fleetd'])
        self.assertIsNone(code)
        self.assertIsNone(kwargs['port'])


class TestListenArgument(unittest.TestCase):
    """`--listen <value>` through `main()` with the real `listen_gate`:
    the value reaches the gate and the supervisor, a value that cannot be
    used stops the start before any other gate, and with no argument the
    choice is left to the setting."""

    def _main(self, argv):
        """main() with the real listen gate and every other gate and the
        supervisor replaced: (exit code, stderr, the gates that ran, the
        supervisor's arguments)."""
        ran = []
        err = io.StringIO()
        code = None
        gates = ('script_root_gate', 'two_user_pipeline_gate',
                 'control_facts_gate', '_run_startup_env_check',
                 '_run_phase_dispatch_gate')
        with contextlib.ExitStack() as stack:
            for name in gates:
                stack.enter_context(mock.patch.object(
                    main_mod, name,
                    lambda *a, _n=name, **k: ran.append(_n)))
            stack.enter_context(mock.patch.object(
                main_mod, 'control_state_gate', lambda state_dir: state_dir))
            sup_cls = stack.enter_context(
                mock.patch.object(main_mod, 'Supervisor'))
            sup_cls.return_value.exit_code = 0
            stack.enter_context(mock.patch.object(sys, 'argv', argv))
            stack.enter_context(mock.patch.dict('os.environ'))
            main_mod.os.environ.pop('FLEETD_LISTEN', None)
            stack.enter_context(contextlib.redirect_stderr(err))
            try:
                main_mod.main(deployment_file='/nonexistent/d.json')
            except SystemExit as exc:
                code = exc.code
        kwargs = sup_cls.call_args.kwargs if sup_cls.called else None
        return code, err.getvalue(), ran, kwargs

    def test_a_command_line_main_cannot_read_is_refused(self):
        """A value option with no value, the `--name=value` form and an
        argument fleetd does not know: one stderr line, exit 1, before any
        gate and before the supervisor. fleetd never starts on another
        port, folder or socket than the one that was asked for."""
        cases = [['fleetd', name] for name in main_mod.VALUE_OPTIONS]
        cases += [['fleetd', '--state-dir', '/x', name]
                  for name in main_mod.VALUE_OPTIONS]
        cases += [['fleetd', '--listen=unix:/x/s'], ['fleetd', '--port=21002'],
                  ['fleetd', '--no-such-flag'], ['fleetd', 'stray'],
                  ['fleetd', '--port', '--state-dir', '/x']]
        self.assertEqual(sorted(main_mod.VALUE_OPTIONS),
                         ['--bind', '--listen', '--pidfile', '--port',
                          '--state-dir'])
        for argv in cases:
            with self.subTest(argv=argv):
                code, err, ran, kwargs = self._main(argv)
                self.assertEqual(code, 1)
                self.assertIn('fleetd does not start', err)
                self.assertEqual(err.count('\n'), 1, err)
                self.assertEqual(ran, [])
                self.assertIsNone(kwargs)

    def test_every_value_option_reaches_the_supervisor(self):
        code, err, ran, kwargs = self._main(
            ['fleetd', '--port', '21002', '--state-dir', '/x/state',
             '--pidfile', '/x/p.pid', '--bind', '127.0.0.1',
             '--listen', 'tcp'])
        self.assertIsNone(code)
        self.assertEqual(err, '')
        self.assertEqual(
            (kwargs['port'], kwargs['state_dir'], kwargs['pidfile'],
             kwargs['bind'], kwargs['listen']),
            (21002, '/x/state', '/x/p.pid', '127.0.0.1', 'tcp'))

    def test_a_socket_value_reaches_the_supervisor(self):
        for value in ('unix:/x/s', 'tcp'):
            with self.subTest(value=value):
                code, err, ran, kwargs = self._main(
                    ['fleetd', '--listen', value])
                self.assertIsNone(code)
                self.assertEqual(err, '')
                self.assertEqual(kwargs['listen'], value)

    def test_a_value_that_cannot_be_used_stops_the_start(self):
        for value in ('unix:relative/s', 'udp:/x/s', 'unix:'):
            with self.subTest(value=value):
                code, err, ran, kwargs = self._main(
                    ['fleetd', '--listen', value])
                self.assertEqual(code, 1)
                self.assertIn('FLEETD_LISTEN cannot be used', err)
                self.assertIn('fleetd does not start', err)
                self.assertEqual(ran, [])
                self.assertIsNone(kwargs)

    def test_no_listen_argument_leaves_the_choice_to_the_setting(self):
        code, err, ran, kwargs = self._main(['fleetd', '--port', '21002'])
        self.assertIsNone(code)
        self.assertIsNone(kwargs['listen'])
        self.assertEqual(kwargs['port'], 21002)


if __name__ == '__main__':
    unittest.main()
