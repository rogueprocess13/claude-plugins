"""How fleetd starts, kills and reaps a process, shown on real children.

These tests run real child processes as the test's own user. They pin what
`spawn_worker`, `kill_worker` and the reaper do, so the move of that code
behind `fleetd/spawn_backend.py` can be checked against them.

The golden files under `fixtures/worker-env/` hold the whole environment a
child gets in the default mode, under a fixed, made-up fleetd environment.
Record them again with `SPAWN_GOLDEN_UPDATE=1` only when a change to the
default worker environment is intended.
"""
import json
import os
import signal
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import spawn_backend  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

GOLDEN_DIR = Path(__file__).resolve().parent / 'fixtures' / 'worker-env'
PY = sys.executable

# A made-up fleetd environment. No name or value here is real.
FIXED_ENV = {
    'PATH': '/usr/bin:/bin',
    'HOME': '/nonexistent-home',
    'LC_ALL': 'C.UTF-8',
    'MADE_UP_PROJECT_VAR': 'alpha',
    'FLEET_MADE_UP_SETTING': 'beta',
    'FLEET_PLAYWRIGHT_MCP_CONFIG': 'inherited-must-go',
    'FLEET_WORKER_SETTING_SOURCES': 'inherited-must-go',
    'LOG_FILE': 'inherited-must-go',
    'FLEET_WORKER_PID': '999999',
    'FLEET_WORKER_START_TICKS': '1',
    'GIT_PAGER': 'less',
    'TAP_LOG': 'from-fleetd',
}
DUMP_ENV = [PY, '-c',
            'import json, os; print(json.dumps(dict(os.environ)))']


def _wait_exit(pid, timeout=10.0):
    """Wait for our own child; returns the raw wait status."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            wpid, status = os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            return None
        if wpid == pid:
            return status
        time.sleep(0.02)
    raise AssertionError(f'child {pid} did not exit in {timeout}s')


def _gone(pid, timeout=5.0):
    """True once `pid` does not exist or is a zombie."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            stat = Path(f'/proc/{pid}/stat').read_text()
        except OSError:
            return True
        if stat[stat.rfind(')') + 2:].split()[0] == 'Z':
            return True
        time.sleep(0.02)
    return False


def _read_when_ready(path, timeout=5.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            text = Path(path).read_text()
        except OSError:
            text = ''
        if text.strip():
            return text
        time.sleep(0.02)
    raise AssertionError(f'{path} stayed empty')


class _Base(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.state_dir = Path(self._tmp.name).resolve()
        self._pids = []
        self.addCleanup(self._kill_leftovers)

    def _kill_leftovers(self):
        for pid in self._pids:
            # The group may not exist yet (the child has not reached its
            # setpgid), so signal the process as well.
            for send in (os.killpg, os.kill):
                try:
                    send(pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            try:
                os.waitpid(pid, 0)
            except ChildProcessError:
                pass

    def spawn(self, cmd, tid='T-1', generation=1, **kw):
        pid, session_id = sup_mod.spawn_worker(
            tid, generation, self.state_dir, cmd_override=cmd, **kw)
        self._pids.append(pid)
        return pid, session_id


class StartCharacterisation(_Base):

    def test_command_runs_and_output_goes_to_two_files(self):
        pid, _ = self.spawn([PY, '-c', 'import sys; print("to-out"); '
                             'print("to-err", file=sys.stderr)'])
        self.assertEqual(os.waitstatus_to_exitcode(_wait_exit(pid)), 0)
        self.assertEqual((self.state_dir / 'T-1-gen1.json').read_text(),
                         'to-out\n')
        self.assertEqual((self.state_dir / 'T-1-gen1.stderr').read_text(),
                         'to-err\n')

    def test_output_files_are_appended_and_phase_named(self):
        out = self.state_dir / 'T-1-implement-gen2.json'
        out.write_text('earlier\n')
        pid, _ = self.spawn([PY, '-c', 'print("later")'], generation=2,
                            phase='IMPLEMENT')
        _wait_exit(pid)
        self.assertEqual(out.read_text(), 'earlier\nlater\n')
        self.assertTrue((self.state_dir / 'T-1-implement-gen2.stderr').exists())

    def test_stdin_is_detached(self):
        pid, _ = self.spawn([PY, '-c', 'import sys; print(repr(sys.stdin.read()))'])
        _wait_exit(pid)
        self.assertEqual((self.state_dir / 'T-1-gen1.json').read_text(),
                         "''\n")

    def test_child_leads_its_own_group(self):
        pid, _ = self.spawn([PY, '-c', 'import os; print(os.getpgrp(), os.getpid())'])
        _wait_exit(pid)
        pgrp, cpid = (self.state_dir / 'T-1-gen1.json').read_text().split()
        self.assertEqual(int(cpid), pid)
        self.assertEqual(int(pgrp), pid)
        self.assertNotEqual(int(pgrp), os.getpgrp())

    def test_registry_record(self):
        pid, session_id = self.spawn([PY, '-c', 'import time; time.sleep(30)'],
                                     reason='made-up-reason')
        record = json.loads((self.state_dir / 'T-1-run.json').read_text())
        self.assertEqual(record['tid'], 'T-1')
        self.assertEqual(record['pid'], str(pid))
        self.assertEqual(record['generation'], 1)
        self.assertEqual(record['reason'], 'made-up-reason')
        self.assertEqual(record['session_id'], session_id)
        self.assertEqual(record['start_ticks'],
                         str(sup_mod._pid_start_time(pid)))
        self.assertNotIn('phase', record)

    def test_phase_registry_record(self):
        self.spawn([PY, '-c', 'import time; time.sleep(30)'], phase='VERIFY',
                   session_id='made-up-session')
        record = json.loads(
            (self.state_dir / 'T-1-verify-run.json').read_text())
        self.assertEqual(record['phase'], 'VERIFY')
        self.assertEqual(record['session_id'], 'made-up-session')

    def test_exec_failure_exits_127(self):
        pid, _ = self.spawn(['/nonexistent-made-up-binary'])
        self.assertEqual(os.waitstatus_to_exitcode(_wait_exit(pid)), 127)

    def test_identity_pair_is_the_childs_own(self):
        pid, _ = self.spawn(DUMP_ENV)
        _wait_exit(pid)
        env = json.loads((self.state_dir / 'T-1-gen1.json').read_text())
        self.assertEqual(env['FLEET_WORKER_PID'], str(pid))
        self.assertEqual(env['FLEET_GENERATION'], '1')
        self.assertEqual(env['FLEET_STATE_DIR'], str(self.state_dir))


class KillCharacterisation(_Base):

    WORKER = (
        'import os, signal, subprocess, sys, time\n'
        'trace = sys.argv[1]\n'
        'def note(name):\n'
        '    with open(trace, "a") as f:\n'
        '        f.write(name + "\\n")\n'
        'signal.signal(signal.SIGINT, lambda *a: note("INT"))\n'
        'def term(*a):\n'
        '    note("TERM")\n'
        '    os._exit(0)\n'
        'signal.signal(signal.SIGTERM, term)\n'
        'child = subprocess.Popen(["sleep", "60"])\n'
        'note("grandchild %d" % child.pid)\n'
        'while True:\n'
        '    time.sleep(0.05)\n'
    )

    def test_ladder_order_and_the_whole_group_is_signalled(self):
        trace = self.state_dir / 'trace.txt'
        pid, _ = self.spawn([PY, '-c', self.WORKER, str(trace)])
        first = _read_when_ready(trace)
        grandchild = int(first.split()[1])
        result = sup_mod.kill_worker('T-1', pid, 1, self.state_dir,
                                     grace_secs=0.4)
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'SIGTERM')
        self.assertEqual(trace.read_text().split('\n')[1:3], ['INT', 'TERM'])
        # The sleep never asked for a signal itself: it got the group's.
        self.assertTrue(_gone(grandchild))
        self.assertTrue((self.state_dir / 'T-1-fence').exists())

    def test_sigkill_is_the_last_rung(self):
        stubborn = ('import signal, time\n'
                    'signal.signal(signal.SIGINT, signal.SIG_IGN)\n'
                    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
                    'print("ready", flush=True)\n'
                    'while True:\n'
                    '    time.sleep(0.05)\n')
        pid, _ = self.spawn([PY, '-c', stubborn])
        _read_when_ready(self.state_dir / 'T-1-gen1.json')
        with mock.patch.object(sup_mod, 'KILL_SIGKILL_WAIT_SECS', 0.4):
            result = sup_mod.kill_worker('T-1', pid, 1, self.state_dir,
                                         grace_secs=0.2)
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'SIGKILL')

    def test_a_non_child_that_is_gone_is_dead_at_the_first_check(self):
        # A pid that is not our child and no longer exists: what an adopted
        # worker looks like once it has exited. Its run record carries the
        # start ticks read while it lived, as an adopted worker's does: the
        # number is free once the exit is taken, and another process that
        # gets it before the check is not this one (before, without the
        # ticks, such a process read as the worker alive and the ladder ran:
        # the flake).
        import subprocess
        proc = subprocess.Popen(['sleep', '60'])
        ticks = spawn_backend.read_start_ticks(proc.pid)
        self.assertIsNotNone(ticks)
        (self.state_dir / 'T-1-run.json').write_text(json.dumps(
            {'tid': 'T-1', 'pid': str(proc.pid), 'generation': 1,
             'start_ticks': str(ticks)}))
        proc.kill()
        proc.wait()
        self.assertTrue(sup_mod._try_reap(proc.pid))
        self.assertFalse(spawn_backend.get().handle_for(proc.pid).child)
        self.assertEqual(
            sup_mod._record_start_ticks('T-1', self.state_dir, proc.pid),
            ticks)
        started = time.monotonic()
        result = sup_mod.kill_worker('T-1', proc.pid, 1, self.state_dir,
                                     grace_secs=0)
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'cooperative')
        self.assertLess(time.monotonic() - started, 2.0)

    def test_a_non_child_with_no_record_that_is_gone_is_dead(self):
        # No run record, so no ticks: only "no such process" says it is
        # gone. A number above the kernel's `pid_max` is never a process.
        try:
            pid = int(Path('/proc/sys/kernel/pid_max').read_text()) + 1
        except (OSError, ValueError):
            self.skipTest('no /proc/sys/kernel/pid_max')
        self.assertFalse(spawn_backend.get().handle_for(pid).child)
        started = time.monotonic()
        result = sup_mod.kill_worker('T-1', pid, 1, self.state_dir,
                                     grace_secs=0)
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'cooperative')
        self.assertLess(time.monotonic() - started, 2.0)


class ReapCharacterisation(_Base):

    def setUp(self):
        super().setUp()
        previous = signal.getsignal(signal.SIGCHLD)
        self.reaper = sup_mod.ChildReaper()
        self.addCleanup(signal.signal, signal.SIGCHLD, previous)
        self.addCleanup(self.reaper.close)

    def _reap_until(self, pid, timeout=10.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for entry in self.reaper.reap():
                if entry[0] == pid:
                    return entry
            time.sleep(0.02)
        raise AssertionError(f'{pid} was not reaped')

    def test_exit_code(self):
        pid, _ = self.spawn([PY, '-c', 'import sys; sys.exit(3)'])
        self.assertEqual(self._reap_until(pid), (pid, 3, 'exit'))

    def test_signal_exit(self):
        pid, _ = self.spawn([PY, '-c', 'import time; print("up", flush=True); '
                             'time.sleep(60)'])
        _read_when_ready(self.state_dir / 'T-1-gen1.json')
        os.killpg(pid, signal.SIGKILL)
        self.assertEqual(self._reap_until(pid),
                         (pid, -signal.SIGKILL, 'signal'))


class GoldenEnvironment(_Base):
    """The default worker environment, name for name and value for value."""

    def _record(self, **kw):
        with mock.patch.dict(os.environ, FIXED_ENV, clear=True), \
                mock.patch.object(sup_mod, 'FLEET_OTEL_HEADERS',
                                  'x-made-up=1'), \
                mock.patch.object(sup_mod, 'FLEET_OTEL_WORKER_EXPORT_MS',
                                  2000), \
                mock.patch.object(sup_mod, 'FLEET_OTEL_WORKER_ENVIRONMENT',
                                  'pipeline'), \
                mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', False):
            pid, _ = self.spawn(DUMP_ENV, run_id='run-made-up', **kw)
        _wait_exit(pid)
        slug = 'T-1-' + kw['phase'].lower() if kw.get('phase') else 'T-1'
        env = json.loads((self.state_dir / f'{slug}-gen1.json').read_text())
        self.assertEqual(env['FLEET_WORKER_PID'], str(pid))
        self.assertTrue(env['FLEET_WORKER_START_TICKS'].isdigit())
        self.assertNotEqual(env['FLEET_WORKER_START_TICKS'], '1')
        env['FLEET_WORKER_PID'] = '<pid>'
        env['FLEET_WORKER_START_TICKS'] = '<ticks>'
        env['FLEET_VERSION'] = '<version>'
        return {k: v.replace(str(self.state_dir), '<state_dir>')
                for k, v in env.items()}

    def _check(self, name, env):
        path = GOLDEN_DIR / name
        if os.environ.get('SPAWN_GOLDEN_UPDATE') == '1':
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(env, indent=2, sort_keys=True) + '\n')
        self.assertEqual(env, json.loads(path.read_text()))

    def test_whole_ticket_spawn(self):
        self._check('whole-ticket.json', self._record())

    def test_phase_spawn(self):
        self._check('phase.json', self._record(
            phase='IMPLEMENT',
            extra_env={'TAP_LOG': '/made-up/logs/T-1-pipeline.log',
                       'HB_LOG_FILE': '/made-up/logs/T-1-heartbeat.log',
                       'MADE_UP_PHASE_NUMBER': 7}))


class RecordingBackend(spawn_backend.SpawnBackend):
    """Starts nothing. Keeps every LaunchSpec it was asked to start."""

    def __init__(self):
        self.specs = []

    def start(self, spec):
        self.specs.append(spec)
        return spawn_backend.Handle(4000000 + len(self.specs), None,
                                    spec.kind, True)


class EveryStartGoesThroughTheBackend(_Base):
    """Four ticket spawn kinds and the two sidecars, with `fork` refused."""

    def setUp(self):
        super().setUp()
        self.backend = RecordingBackend()
        previous = spawn_backend.set_for_test(self.backend)
        self.addCleanup(spawn_backend.set_for_test, previous)
        no_fork = mock.patch('os.fork', side_effect=AssertionError(
            'a fork outside the backend'))
        no_fork.start()
        self.addCleanup(no_fork.stop)
        env = mock.patch.dict(os.environ, {
            'TICKET_TMP_DIR': str(self.state_dir / 'tmp'),
            'FLEET_OTEL_ENABLE': 'true',
            'FLEET_OBSERVER_ENABLE': 'true',
        })
        env.start()
        self.addCleanup(env.stop)

    def _sup(self):
        return sup_mod.Supervisor(state_dir=str(self.state_dir),
                                  pidfile=str(self.state_dir / 'test.pid'))

    def _one(self, kind):
        self.assertEqual(len(self.backend.specs), 1)
        spec = self.backend.specs[0]
        self.assertEqual(spec.kind, kind)
        for name in spawn_backend.BACKEND_INJECTED:
            self.assertNotIn(name, spec.env)
        self.assertIsInstance(spec.stdout_fd, int)
        self.assertIsInstance(spec.stderr_fd, int)
        # fleetd closed its copies once the backend returned.
        for fd in (spec.stdout_fd, spec.stderr_fd):
            with self.assertRaises(OSError):
                os.fstat(fd)
        return spec

    def test_whole_ticket(self):
        with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', False):
            sup_mod.spawn_whole_ticket('T-1', 1, self.state_dir,
                                       cmd_override=['true'])
        self.assertEqual(self._one('worker').argv, ['true'])

    def test_plain_spawn_worker_builds_the_worker_command(self):
        sup_mod.spawn_worker('T-1', 1, self.state_dir, claude_bin='made-up-bin')
        self.assertEqual(self._one('worker').argv[0], 'made-up-bin')

    def test_phase_worker(self):
        from fleetd import phase_dispatch as phase_mod
        table = phase_mod.DispatchTable.load(
            Path(__file__).resolve().parents[3] / 'ticket-auto-pipeline'
            / 'skills' / 'ticket-flow' / 'dispatch-table.json')
        sup_mod.spawn_phase_worker(
            'T-1', 'STEP_4_5', 1, str(self.state_dir),
            log_file=str(self.state_dir / 'T-1-pipeline.log'), table=table,
            counters={'VERIFY_ATTEMPTS': 0}, attempt=1, cmd_override=['true'])
        spec = self._one('worker')
        self.assertIn('TAP_LOG', spec.env)

    def test_router_helper_worker(self):
        from fleetd import router_step
        log_file = str(self.state_dir / 'T-1-pipeline.log')
        spawn = router_step.build_inspector_spawn(
            'T-1', 'VERIFY', 'made-up instructions', log_file)
        self._sup().spawn_router_aux('T-1', spawn, log_file,
                                     cmd_override=['true'])
        self._one('worker')

    def test_telemetry_exporter_is_a_sidecar(self):
        if not sup_mod.otel_enabled():
            self.skipTest('exporter module not importable')
        self.assertIsNotNone(self._sup().maybe_spawn_otel())
        self._one('sidecar')

    def test_observer_is_a_sidecar(self):
        if not sup_mod.observer_enabled_for_sidecar():
            self.skipTest('observer module not importable')
        self.assertIsNotNone(self._sup().maybe_spawn_observer())
        self._one('sidecar')

    def test_a_mock_of_spawn_worker_is_still_what_callers_reach(self):
        # Canary for the tests that patch `supervisor.spawn_worker`.
        with mock.patch.object(sup_mod, 'spawn_worker',
                               return_value=(1, 'made-up')) as fake, \
                mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE',
                                  False):
            self.assertEqual(
                sup_mod.spawn_whole_ticket('T-1', 1, self.state_dir),
                (1, 'made-up'))
        fake.assert_called_once()
        self.assertEqual(self.backend.specs, [])


class OutputDescriptors(_Base):

    def test_a_symbolic_link_at_the_output_path_is_not_followed(self):
        import contextlib
        import io
        outside = self.state_dir / 'outside-target.txt'
        outside.write_text('untouched\n')
        (self.state_dir / 'T-1-gen1.json').symlink_to(outside)
        said = io.StringIO()
        with contextlib.redirect_stderr(said):
            pid, _ = self.spawn([PY, '-c', 'import sys; print("to-out"); '
                                 'print("to-err", file=sys.stderr)'])
        self.assertEqual(os.waitstatus_to_exitcode(_wait_exit(pid)), 0)
        self.assertEqual(outside.read_text(), 'untouched\n')
        # The other stream is still captured, and fleetd said what happened.
        self.assertEqual((self.state_dir / 'T-1-gen1.stderr').read_text(),
                         'to-err\n')
        self.assertIn('worker output file not opened', said.getvalue())
        self.assertIn('T-1-gen1.json', said.getvalue())

    def test_a_dangling_link_creates_nothing(self):
        target = self.state_dir / 'never-created.txt'
        (self.state_dir / 'T-1-gen1.stderr').symlink_to(target)
        import contextlib
        import io
        with contextlib.redirect_stderr(io.StringIO()):
            pid, _ = self.spawn([PY, '-c', 'import sys; '
                                 'print("x", file=sys.stderr)'])
        _wait_exit(pid)
        self.assertFalse(target.exists())


class IdentityPair(_Base):

    def test_a_forged_pair_in_extra_env_does_not_survive(self):
        pid, _ = self.spawn(DUMP_ENV, extra_env={
            'FLEET_WORKER_PID': '1', 'FLEET_WORKER_START_TICKS': '1',
            'MADE_UP_PHASE_VALUE': 'kept'})
        record = json.loads((self.state_dir / 'T-1-run.json').read_text())
        _wait_exit(pid)
        env = json.loads((self.state_dir / 'T-1-gen1.json').read_text())
        self.assertEqual(env['FLEET_WORKER_PID'], str(pid))
        self.assertEqual(env['FLEET_WORKER_START_TICKS'],
                         record['start_ticks'])
        self.assertEqual(env['MADE_UP_PHASE_VALUE'], 'kept')

    def test_a_forged_pair_in_fleetds_environment_does_not_survive(self):
        with mock.patch.dict(os.environ, {'FLEET_WORKER_PID': '1',
                                          'FLEET_WORKER_START_TICKS': '1'}):
            pid, _ = self.spawn(DUMP_ENV)
        _wait_exit(pid)
        env = json.loads((self.state_dir / 'T-1-gen1.json').read_text())
        self.assertEqual(env['FLEET_WORKER_PID'], str(pid))
        self.assertNotEqual(env['FLEET_WORKER_START_TICKS'], '1')


class LocalBackendStart(_Base):

    def _start(self, env, **kw):
        r_fd, w_fd = os.pipe()
        backend = spawn_backend.LocalBackend()
        try:
            handle = backend.start(spawn_backend.LaunchSpec(
                'worker', DUMP_ENV, env, stdout_fd=w_fd, **kw))
        finally:
            os.close(w_fd)
        self._pids.append(handle.pid)
        with os.fdopen(r_fd) as out:
            text = out.read()
        _wait_exit(handle.pid)
        return backend, handle, json.loads(text)

    def test_the_backend_adds_the_identity_pair_and_nothing_else(self):
        given = {'PATH': '/usr/bin:/bin', 'LC_ALL': 'C.UTF-8',
                 'MADE_UP_NAME': 'v', 'FLEET_WORKER_PID': '1'}
        backend, handle, env = self._start(given)
        self.assertEqual(sorted(env), sorted(
            ['PATH', 'LC_ALL', 'MADE_UP_NAME', 'FLEET_WORKER_PID',
             'FLEET_WORKER_START_TICKS']))
        self.assertEqual(env['FLEET_WORKER_PID'], str(handle.pid))
        self.assertEqual(env['FLEET_WORKER_START_TICKS'],
                         str(handle.start_ticks))
        self.assertEqual(env['MADE_UP_NAME'], 'v')

    def test_the_handle_and_the_backends_own_table(self):
        backend, handle, _ = self._start({'PATH': '/usr/bin:/bin'})
        self.assertTrue(handle.child)
        self.assertEqual(handle.kind, 'worker')
        self.assertIsInstance(handle.start_ticks, int)
        self.assertEqual(backend.started(), [handle])

    def test_cwd(self):
        r_fd, w_fd = os.pipe()
        handle = spawn_backend.LocalBackend().start(spawn_backend.LaunchSpec(
            'sidecar', [PY, '-c', 'import os; print(os.getcwd())'],
            {'PATH': '/usr/bin:/bin'}, stdout_fd=w_fd,
            cwd=str(self.state_dir)))
        os.close(w_fd)
        self._pids.append(handle.pid)
        with os.fdopen(r_fd) as out:
            self.assertEqual(out.read().strip(), str(self.state_dir))
        self.assertEqual(handle.kind, 'sidecar')

    def test_the_default_backend_is_the_local_one(self):
        previous = spawn_backend.set_for_test(None)
        try:
            self.assertIsInstance(spawn_backend.get(),
                                  spawn_backend.LocalBackend)
        finally:
            spawn_backend.set_for_test(previous)


class _Unrelated:
    """A live process that is not a worker: a `sleep` in its own session, as
    another program of the same user would be."""

    def __init__(self, testcase, new_session=True):
        import subprocess
        self.proc = subprocess.Popen(['sleep', '60'],
                                     start_new_session=new_session)
        testcase.addCleanup(self._stop)

    @property
    def pid(self):
        return self.proc.pid

    def running(self):
        return self.proc.poll() is None

    def _stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait()


class CheckedSignal(_Base):
    """A signal is sent only to a process the backend can stand behind."""

    def setUp(self):
        super().setUp()
        self.backend = spawn_backend.get()

    def test_a_forged_run_record_does_not_get_a_stranger_signalled(self):
        # A run record that names a live process which is not the worker,
        # with start ticks that are not that process's own.
        victim = _Unrelated(self)
        real = spawn_backend.read_start_ticks(victim.pid)
        (self.state_dir / 'T-9-run.json').write_text(json.dumps({
            'tid': 'T-9', 'pid': str(victim.pid), 'generation': 1,
            'started_at': '2000-01-01T00:00:00+00:00',
            'start_ticks': str(real + 1)}))
        with mock.patch.object(sup_mod, 'KILL_SIGKILL_WAIT_SECS', 0.05):
            result = sup_mod.kill_worker('T-9', victim.pid, 1, self.state_dir,
                                         grace_secs=0.05)
        # The pid on record names another process now. The worker reads as
        # gone, and the stranger that has its number gets no signal.
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'cooperative')
        self.assertTrue(victim.running())

    def test_a_record_for_another_pid_lends_no_start_ticks(self):
        (self.state_dir / 'T-9-run.json').write_text(json.dumps({
            'tid': 'T-9', 'pid': '4000001', 'start_ticks': '77'}))
        self.assertIsNone(
            sup_mod._record_start_ticks('T-9', self.state_dir, 4000002))
        self.assertEqual(
            sup_mod._record_start_ticks('T-9', self.state_dir, 4000001), 77)
        self.assertIsNone(
            sup_mod._record_start_ticks('T-none', self.state_dir, 4000001))

    def test_a_reused_pid_is_not_alive_and_gets_no_signal(self):
        victim = _Unrelated(self)
        real = spawn_backend.read_start_ticks(victim.pid)
        stale = spawn_backend.Handle(victim.pid, real + 1, child=False)
        self.assertFalse(self.backend.alive(stale))
        self.assertFalse(self.backend.signal(stale, signal.SIGKILL))
        self.assertTrue(victim.running())
        # The same pid with its own start ticks is that process.
        own = spawn_backend.Handle(victim.pid, real, child=False)
        self.assertTrue(self.backend.alive(own))

    def test_an_adopted_worker_whose_pid_was_reused_reads_as_gone(self):
        victim = _Unrelated(self)
        real = spawn_backend.read_start_ticks(victim.pid)
        record = self.state_dir / 'T-7-run.json'
        sup = sup_mod.Supervisor(state_dir=str(self.state_dir),
                                 pidfile=str(self.state_dir / 'test.pid'))
        sup._children.add('T-7', pid=victim.pid, generation=1, adopted=True)
        # The record's own start ticks: the worker is still there.
        record.write_text(json.dumps({
            'tid': 'T-7', 'pid': str(victim.pid), 'start_ticks': str(real)}))
        sup.poll_adopted_workers()
        self.assertIsNotNone(sup._children.get('T-7'))
        # Other start ticks: the pid now names another process.
        record.write_text(json.dumps({
            'tid': 'T-7', 'pid': str(victim.pid),
            'start_ticks': str(real + 1)}))
        sup.poll_adopted_workers()
        self.assertIsNone(sup._children.get('T-7'))
        self.assertTrue(victim.running())

    def test_pid_one_is_never_signalled(self):
        with mock.patch.object(spawn_backend.os, 'killpg') as killpg:
            for pid in (1, 0, -1):
                handle = spawn_backend.Handle(pid, None, child=False)
                self.assertFalse(self.backend.signal(handle, signal.SIGTERM))
                self.assertFalse(self.backend.alive(handle))
        killpg.assert_not_called()

    def test_fleetds_own_group_is_never_signalled(self):
        # A process in the caller's own group, and the caller itself.
        sibling = _Unrelated(self, new_session=False)
        self.assertEqual(os.getpgid(sibling.pid), os.getpgrp())
        for pid in (sibling.pid, os.getpid()):
            handle = spawn_backend.Handle(pid, None, child=False)
            self.assertFalse(self.backend.signal(handle, signal.SIGKILL))
        self.assertTrue(sibling.running())

    def test_no_single_process_signal_when_the_group_signal_is_refused(self):
        victim = _Unrelated(self)
        handle = spawn_backend.Handle(victim.pid, None, child=False)
        with mock.patch.object(spawn_backend.os, 'killpg',
                               side_effect=PermissionError), \
                mock.patch.object(spawn_backend.os, 'kill') as kill:
            self.assertFalse(self.backend.signal(handle, signal.SIGTERM))
        kill.assert_not_called()
        self.assertTrue(victim.running())

    def test_a_started_worker_is_alive_and_takes_the_groups_signal(self):
        pid, _ = self.spawn([PY, '-c', 'import time; print("up", flush=True); '
                             'time.sleep(60)'])
        _read_when_ready(self.state_dir / 'T-1-gen1.json')
        handle = self.backend.handle_for(pid)
        self.assertTrue(handle.child)
        self.assertIsNotNone(handle.start_ticks)
        self.assertTrue(self.backend.alive(handle))
        self.assertTrue(self.backend.signal(handle, signal.SIGKILL))
        self.assertTrue(_gone(pid))

    def test_handle_for_a_pid_the_backend_did_not_start(self):
        handle = self.backend.handle_for(4000003, '55')
        self.assertEqual((handle.pid, handle.start_ticks, handle.child),
                         (4000003, 55, False))
        self.assertIsNone(self.backend.handle_for(4000003, '').start_ticks)

    def test_a_mock_of_pid_is_alive_is_still_what_the_supervisor_reaches(self):
        (self.state_dir / 'T-8-run.json').write_text(json.dumps({
            'tid': 'T-8', 'pid': str(os.getpid()), 'generation': 2}))
        with mock.patch.object(sup_mod, '_pid_is_alive',
                               return_value=False) as alive:
            self.assertEqual(sup_mod.scan_registry(self.state_dir), [])
        alive.assert_called_once_with(os.getpid())
        self.assertFalse((self.state_dir / 'T-8-run.json').exists())


def _grandchild(testcase, script):
    """Start `script` as a process that is NOT a child of this test: a
    middle process starts it in its own session and exits. This is what an
    adopted worker is to fleetd. Returns its pid."""
    import subprocess
    middle = ('import subprocess, sys\n'
              'p = subprocess.Popen([sys.executable, "-c", sys.argv[1]],\n'
              '                     stdin=subprocess.DEVNULL,\n'
              '                     stdout=subprocess.DEVNULL,\n'
              '                     stderr=subprocess.DEVNULL,\n'
              '                     start_new_session=True)\n'
              'print(p.pid, flush=True)\n')
    out = subprocess.run([PY, '-c', middle, script], capture_output=True,
                         text=True, timeout=30)
    pid = int(out.stdout.strip())

    def stop():
        for send in (os.killpg, os.kill):
            try:
                send(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
    testcase.addCleanup(stop)
    with testcase.assertRaises(ChildProcessError):
        os.waitpid(pid, os.WNOHANG)
    return pid


class AdoptedWorkerKill(_Base):
    """A worker this fleetd did not start is dead when it is gone, not when
    there is no exit to take."""

    SLEEPER = 'import time\nwhile True:\n    time.sleep(0.05)\n'
    STUBBORN = ('import signal, time\n'
                'signal.signal(signal.SIGINT, signal.SIG_IGN)\n'
                'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
                'while True:\n    time.sleep(0.05)\n')

    def _record(self, pid, **extra):
        data = {'tid': 'T-5', 'pid': str(pid), 'generation': 1}
        data.update(extra)
        (self.state_dir / 'T-5-run.json').write_text(json.dumps(data))

    def test_the_ladder_really_stops_a_live_non_child(self):
        pid = _grandchild(self, self.STUBBORN)
        self._record(pid, start_ticks=str(spawn_backend.read_start_ticks(pid)))
        with mock.patch.object(sup_mod, 'KILL_SIGKILL_WAIT_SECS', 0.5):
            result = sup_mod.kill_worker('T-5', pid, 1, self.state_dir,
                                         grace_secs=0.2)
        # It ignored the stop files, SIGINT and SIGTERM, so every earlier
        # rung found it alive and said so.
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'SIGKILL')
        self.assertTrue(_gone(pid))

    def test_a_live_non_child_is_not_reported_dead_at_the_first_check(self):
        pid = _grandchild(self, self.SLEEPER)
        self._record(pid)
        result = sup_mod.kill_worker('T-5', pid, 1, self.state_dir,
                                     grace_secs=0.2)
        self.assertTrue(result.success)
        self.assertNotEqual(result.method, 'cooperative')
        self.assertTrue(_gone(pid))

    def test_a_non_child_whose_record_has_other_ticks_is_left_alone(self):
        pid = _grandchild(self, self.SLEEPER)
        self._record(pid,
                     start_ticks=str(spawn_backend.read_start_ticks(pid) + 1))
        with mock.patch.object(sup_mod, 'KILL_SIGKILL_WAIT_SECS', 0.05):
            result = sup_mod.kill_worker('T-5', pid, 1, self.state_dir,
                                         grace_secs=0.05)
        # The pid on record is another process now: the worker is gone, and
        # the process that has its number gets no signal.
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'cooperative')
        self.assertFalse(_gone(pid, timeout=0.3))


class RecordWithoutStartTicks(_Base):
    """A run record written before start ticks were recorded: allowed, not
    refused, and not checked."""

    def test_poll_keeps_a_live_adopted_worker(self):
        victim = _Unrelated(self)
        (self.state_dir / 'T-6-run.json').write_text(json.dumps({
            'tid': 'T-6', 'pid': str(victim.pid), 'generation': 1}))
        sup = sup_mod.Supervisor(state_dir=str(self.state_dir),
                                 pidfile=str(self.state_dir / 'test.pid'))
        sup._children.add('T-6', pid=victim.pid, generation=1, adopted=True)
        sup.poll_adopted_workers()
        self.assertIsNotNone(sup._children.get('T-6'))

    def test_signal_is_sent(self):
        pid = _grandchild(self, AdoptedWorkerKill.SLEEPER)
        (self.state_dir / 'T-6-run.json').write_text(json.dumps({
            'tid': 'T-6', 'pid': str(pid), 'generation': 1,
            'start_ticks': ''}))
        self.assertIsNone(
            sup_mod._record_start_ticks('T-6', self.state_dir, pid))
        backend = spawn_backend.get()
        handle = backend.handle_for(pid, None)
        self.assertTrue(backend.alive(handle))
        self.assertTrue(backend.signal(handle, signal.SIGKILL))
        self.assertTrue(_gone(pid))


class LowDescriptor(_Base):

    def test_an_output_file_never_sits_on_a_standard_stream_number(self):
        # A fleetd started with stdin closed: the first open would get 0.
        import subprocess
        root = str(Path(__file__).resolve().parent.parent.parent)
        script = ('import os, sys\n'
                  'sys.path.insert(0, sys.argv[1])\n'
                  'from fleetd import supervisor\n'
                  'os.close(0)\n'
                  'fd = supervisor._open_worker_output(sys.argv[2])\n'
                  'free = os.open(os.devnull, os.O_RDONLY)\n'
                  'print(fd, free, os.get_inheritable(fd))\n')
        path = self.state_dir / 'out.json'
        out = subprocess.run([PY, '-c', script, root, str(path)],
                             capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        fd, free, inheritable = out.stdout.split()
        self.assertGreaterEqual(int(fd), 3)
        self.assertEqual(int(free), 0)  # the low number was given back
        self.assertEqual(inheritable, 'False')
        self.assertTrue(path.exists())


class _AnsweringBackend(spawn_backend.SpawnBackend):
    """Starts nothing. Records every liveness question and says no."""

    def __init__(self):
        self.asked = []

    def alive(self, handle):
        self.asked.append(handle.pid)
        return False


class LivenessGoesThroughTheBackend(_Base):

    def setUp(self):
        super().setUp()
        self.backend = _AnsweringBackend()
        previous = spawn_backend.set_for_test(self.backend)
        self.addCleanup(spawn_backend.set_for_test, previous)

    def test_supervisor_store_and_phase_dispatch(self):
        from fleetd import phase_dispatch, store
        me = os.getpid()
        self.assertFalse(sup_mod._pid_is_alive(me))
        self.assertFalse(store._pid_alive(me))
        self.assertFalse(phase_dispatch._pid_alive(me))
        self.assertEqual(self.backend.asked, [me, me, me])


class Collect(_Base):
    """The reaper takes the exits of the backend's own processes only."""

    def setUp(self):
        super().setUp()
        previous = signal.getsignal(signal.SIGCHLD)
        self.reaper = sup_mod.ChildReaper()
        self.addCleanup(signal.signal, signal.SIGCHLD, previous)
        self.addCleanup(self.reaper.close)

    def test_a_helper_keeps_its_own_exit_status(self):
        import subprocess
        import threading
        codes = []

        def helper():
            for _ in range(20):
                codes.append(subprocess.run(
                    [PY, '-c', 'import sys; sys.exit(3)']).returncode)

        pid, _ = self.spawn([PY, '-c', 'import sys, time; time.sleep(0.5); '
                             'sys.exit(5)'])
        thread = threading.Thread(target=helper)
        thread.start()
        seen = None
        deadline = time.monotonic() + 30
        while (seen is None or thread.is_alive()) \
                and time.monotonic() < deadline:
            for entry in self.reaper.reap():
                if entry[0] == pid:
                    seen = entry
        thread.join(30)
        self.assertEqual(seen, (pid, 5, 'exit'))
        self.assertEqual(codes, [3] * 20)

    def test_a_reaped_pid_leaves_the_backends_table(self):
        backend = spawn_backend.get()
        pid, _ = self.spawn([PY, '-c', 'pass'])
        self.assertIn(pid, [h.pid for h in backend.started()])
        deadline = time.monotonic() + 10
        reaped = []
        while not reaped and time.monotonic() < deadline:
            reaped = [e for e in self.reaper.reap() if e[0] == pid]
            time.sleep(0.02)
        self.assertEqual(reaped, [(pid, 0, 'exit')])
        self.assertNotIn(pid, [h.pid for h in backend.started()])
        self.assertEqual(self.reaper.reap(), [])

    def test_a_kills_own_reap_leaves_nothing_for_the_reaper(self):
        backend = spawn_backend.get()
        pid, _ = self.spawn([PY, '-c', 'pass'])
        deadline = time.monotonic() + 10
        while not sup_mod._try_reap(pid) and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertNotIn(pid, [h.pid for h in backend.started()])
        self.assertEqual([e for e in self.reaper.reap() if e[0] == pid], [])

    def test_a_process_that_is_not_a_child_has_no_exit_to_take(self):
        backend = spawn_backend.get()
        handle = spawn_backend.Handle(1, None, child=False)
        self.assertTrue(backend.reap(handle))


class HelperGroupKill(unittest.TestCase):

    def test_kill_group_ends_a_helpers_whole_session(self):
        import subprocess
        proc = subprocess.Popen(['sleep', '60'], start_new_session=True)
        try:
            self.assertTrue(spawn_backend.kill_group(proc.pid,
                                                     signal.SIGKILL))
            self.assertEqual(proc.wait(10), -signal.SIGKILL)
            self.assertFalse(spawn_backend.kill_group(proc.pid,
                                                      signal.SIGKILL))
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()

    def test_kill_group_refuses_pid_one_and_the_callers_own_group(self):
        with mock.patch.object(spawn_backend.os, 'killpg') as killpg:
            for pgid in (1, 0, os.getpgrp(), 'x', None):
                self.assertFalse(spawn_backend.kill_group(pgid,
                                                          signal.SIGKILL))
        killpg.assert_not_called()


class NewSessionFlag(_Base):
    """`FLEET_WORKER_NEW_SESSION`: a worker in its own session.

    The real-terminal tests run a small stand-in for fleetd under a
    pseudo-terminal: it handles SIGINT as fleetd does (it notes it and goes
    on), and starts one worker through `spawn_worker`.
    """

    ROOT = str(Path(__file__).resolve().parent.parent.parent)

    DRIVER = (
        'import json, os, signal, sys, time\n'
        'sys.path.insert(0, sys.argv[1])\n'
        'from fleetd import supervisor\n'
        'state, out = sys.argv[2], sys.argv[3]\n'
        'seen = []\n'
        'signal.signal(signal.SIGINT, lambda *a: seen.append(1))\n'
        'pid, _ = supervisor.spawn_worker(\n'
        '    "T-1", 1, state, cmd_override=[sys.executable, "-c",\n'
        '                                   sys.argv[4], out])\n'
        'with open(state + "/driver.tmp", "w") as f:\n'
        '    json.dump({"worker": pid, "sid": os.getsid(0),\n'
        '               "pgrp": os.getpgrp()}, f)\n'
        'os.rename(state + "/driver.tmp", state + "/driver.json")\n'
        'while not seen:\n'
        '    time.sleep(0.02)\n'
        'open(state + "/driver-int", "w").close()\n'
        'while True:\n'
        '    time.sleep(0.02)\n'
    )

    WORKER = (
        'import json, os, signal, sys, time\n'
        'out = sys.argv[1]\n'
        'signal.signal(signal.SIGHUP,\n'
        '              lambda *a: open(out + ".hup", "w").close())\n'
        'signal.signal(signal.SIGINT,\n'
        '              lambda *a: open(out + ".int", "w").close())\n'
        'try:\n'
        '    os.close(os.open("/dev/tty", os.O_RDWR))\n'
        '    tty = "opened"\n'
        'except OSError:\n'
        '    tty = "refused"\n'
        'with open(out + ".tmp", "w") as f:\n'
        '    json.dump({"pid": os.getpid(), "sid": os.getsid(0),\n'
        '               "pgid": os.getpgrp(), "tty": tty}, f)\n'
        'os.rename(out + ".tmp", out)\n'
        'while True:\n'
        '    time.sleep(0.02)\n'
    )

    def _under_a_terminal(self, flag):
        """Run the stand-in under a pseudo-terminal. Returns
        (driver pid, terminal descriptor, driver facts, worker facts)."""
        import pty
        env = dict(os.environ)
        env.pop('FLEET_WORKER_NEW_SESSION', None)
        if flag is not None:
            env['FLEET_WORKER_NEW_SESSION'] = flag
        out = self.state_dir / 'worker.json'
        argv = [PY, '-c', self.DRIVER, self.ROOT, str(self.state_dir),
                str(out), self.WORKER]
        try:
            driver, master = pty.fork()
        except OSError as exc:
            self.skipTest(f'no pseudo-terminal here: {exc}')
        if driver == 0:
            try:
                os.execve(PY, argv, env)
            finally:
                os._exit(126)
        self.addCleanup(self._end, driver, master)
        facts = json.loads(_read_when_ready(self.state_dir / 'driver.json'))
        worker = json.loads(_read_when_ready(out))
        self._pids.append(worker['pid'])
        self.assertEqual(worker['pid'], facts['worker'])
        return driver, master, facts, worker

    def _end(self, driver, master):
        try:
            os.kill(driver, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            os.close(master)
        except OSError:
            pass
        try:
            os.waitpid(driver, 0)
        except ChildProcessError:
            pass

    def _ctrl_c(self, master):
        """Type Ctrl-C at the terminal: the terminal's own SIGINT, to its
        foreground group."""
        os.write(master, b'\x03')
        deadline = time.monotonic() + 10
        marker = self.state_dir / 'driver-int'
        while not marker.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertTrue(marker.exists(), 'the stand-in got no SIGINT')
        time.sleep(0.3)  # time for a signal to reach the worker, if one will

    def test_unset_is_todays_group_in_fleetds_session(self):
        _driver, master, facts, worker = self._under_a_terminal(None)
        self.assertEqual(worker['sid'], facts['sid'])
        self.assertEqual(worker['pgid'], worker['pid'])
        self.assertNotEqual(worker['pgid'], facts['pgrp'])
        self.assertEqual(worker['tty'], 'opened')

    def test_false_is_the_same_as_unset(self):
        _driver, _master, facts, worker = self._under_a_terminal('false')
        self.assertEqual(worker['sid'], facts['sid'])
        self.assertEqual(worker['tty'], 'opened')

    def test_on_gives_a_session_with_no_terminal(self):
        _driver, _master, facts, worker = self._under_a_terminal('true')
        self.assertEqual(worker['sid'], worker['pid'])
        self.assertEqual(worker['pgid'], worker['pid'])
        self.assertNotEqual(worker['sid'], facts['sid'])
        self.assertEqual(worker['tty'], 'refused')

    def test_on_the_worker_outlives_the_terminal(self):
        driver, master, _facts, worker = self._under_a_terminal('true')
        out = self.state_dir / 'worker.json'
        os.kill(driver, signal.SIGKILL)
        os.waitpid(driver, 0)
        os.close(master)
        time.sleep(0.5)
        self.assertFalse(Path(str(out) + '.hup').exists())
        self.assertFalse(_gone(worker['pid'], timeout=0.2))

    def _ctrl_c_leaves_the_worker(self, flag):
        _driver, master, _facts, worker = self._under_a_terminal(flag)
        self._ctrl_c(master)
        out = self.state_dir / 'worker.json'
        self.assertFalse(Path(str(out) + '.int').exists())
        self.assertFalse(_gone(worker['pid'], timeout=0.2))

    def test_ctrl_c_at_fleetds_terminal_leaves_the_worker_flag_unset(self):
        self._ctrl_c_leaves_the_worker(None)

    def test_ctrl_c_at_fleetds_terminal_leaves_the_worker_flag_on(self):
        self._ctrl_c_leaves_the_worker('true')

    def test_the_backend_child_with_and_without_a_new_session(self):
        backend = spawn_backend.LocalBackend()
        show = [PY, '-c', 'import os; print(os.getsid(0), os.getpgrp(), '
                'os.getpid())']
        for new_session in (False, True):
            path = self.state_dir / f'sid-{new_session}.txt'
            fd = os.open(path, os.O_WRONLY | os.O_CREAT)
            try:
                handle = backend.start(spawn_backend.LaunchSpec(
                    'worker', show, dict(os.environ), stdout_fd=fd,
                    new_session=new_session))
            finally:
                os.close(fd)
            self._pids.append(handle.pid)
            _wait_exit(handle.pid)
            sid, pgid, pid = (int(x) for x in path.read_text().split())
            self.assertEqual(pid, handle.pid)
            self.assertEqual(pgid, pid)
            self.assertEqual(sid, pid if new_session else os.getsid(0))


class NewSessionIsForWorkersOnly(EveryStartGoesThroughTheBackend):
    """The flag reaches a worker's LaunchSpec and never a sidecar's."""

    # Only the tests below; the parent's own tests run in the parent.
    test_whole_ticket = None
    test_plain_spawn_worker_builds_the_worker_command = None
    test_phase_worker = None
    test_router_helper_worker = None
    test_telemetry_exporter_is_a_sidecar = None
    test_observer_is_a_sidecar = None
    test_a_mock_of_spawn_worker_is_still_what_callers_reach = None

    def _spec(self, flag, **kw):
        self.backend.specs.clear()
        env = {} if flag is None else {'FLEET_WORKER_NEW_SESSION': flag}
        with mock.patch.dict(os.environ, env):
            if flag is None:
                os.environ.pop('FLEET_WORKER_NEW_SESSION', None)
            sup_mod.spawn_worker('T-1', 1, self.state_dir,
                                 cmd_override=['true'], **kw)
        return self.backend.specs[0]

    def test_a_worker_follows_the_flag(self):
        self.assertFalse(self._spec(None).new_session)
        self.assertFalse(self._spec('false').new_session)
        self.assertFalse(self._spec('1').new_session)
        self.assertTrue(self._spec('true').new_session)

    def test_a_sidecar_never_gets_a_new_session(self):
        spec = self._spec('true', kind=spawn_backend.KIND_SIDECAR)
        self.assertFalse(spec.new_session)


class Types(unittest.TestCase):

    def test_launch_spec_refuses_an_unknown_kind(self):
        with self.assertRaises(ValueError):
            spawn_backend.LaunchSpec('helper', ['true'], {})

    def test_launch_spec_defaults(self):
        spec = spawn_backend.LaunchSpec('worker', ('true',), {'A': '1'})
        self.assertEqual(spec.argv, ['true'])
        self.assertIsNone(spec.stdout_fd)
        self.assertIsNone(spec.cwd)
        self.assertFalse(spec.new_session)

    def test_identity_pair(self):
        self.assertEqual(spawn_backend.BACKEND_INJECTED,
                         ('FLEET_WORKER_PID', 'FLEET_WORKER_START_TICKS'))

    def test_held_is_not_implemented(self):
        with self.assertRaises(NotImplementedError):
            spawn_backend.SpawnBackend().held()
        with self.assertRaises(NotImplementedError):
            spawn_backend.LocalBackend().held()

    def test_set_for_test_returns_the_previous_backend(self):
        marker = object()
        previous = spawn_backend.set_for_test(marker)
        try:
            self.assertIs(spawn_backend.get(), marker)
        finally:
            self.assertIs(spawn_backend.set_for_test(previous), marker)

class GroupAlive(unittest.TestCase):
    """control-recorded-facts slice 4b (review of #1002): an unknown answer
    is the stricter one, True."""

    def test_answers(self):
        from unittest import mock
        self.assertFalse(spawn_backend.group_alive(None))
        self.assertFalse(spawn_backend.group_alive(1))
        self.assertTrue(spawn_backend.group_alive(os.getpgrp()))
        with mock.patch.object(spawn_backend.os, 'killpg',
                               side_effect=ProcessLookupError):
            self.assertFalse(spawn_backend.group_alive(424242))
        for exc in (PermissionError, OSError):
            with mock.patch.object(spawn_backend.os, 'killpg',
                                   side_effect=exc):
                self.assertTrue(spawn_backend.group_alive(424242))
        with mock.patch.object(spawn_backend.os, 'killpg',
                               return_value=None):
            self.assertTrue(spawn_backend.group_alive(424242))


if __name__ == '__main__':
    unittest.main()

