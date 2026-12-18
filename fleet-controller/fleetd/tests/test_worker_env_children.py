"""`FLEET_WORKER_ENV_MODE=allowlist` against real children.

Each test starts fleetd's worker path with a made-up fleetd environment that
holds names a worker must not get, and reads what the child itself saw.
This shows what the builder hands a worker. It does not show a boundary: a
worker is the same user as fleetd and can still read fleetd's own
environment from /proc.

Every name and value here is made up. A value that must never be written
anywhere starts with MARK.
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
from fleetd import worker_env  # noqa: E402

PY = sys.executable
DUMP_ENV = [PY, '-c', 'import json, os; print(json.dumps(dict(os.environ)))']
MARK = 'made-up-marker-'
REPO_ROOT = Path(__file__).resolve().parents[3]

# Names a worker must not get in allowlist mode, each with a marker value.
CONTROL = ('SLACK_BOT_TOKEN', 'FLEET_SLACK_CHANNEL', 'FLEET_MADE_UP_SLACK_URL',
           'MADE_UP_DASHBOARD_TOKEN', 'FLEETD_HTTP_TOKEN', 'FLEET_OTEL_HEADERS')
UNLISTED = ('FLEET_MADE_UP_SETTING', 'MADE_UP_PROJECT_VAR',
            'MADE_UP_PROJECT_SECRET')
LOADERS = tuple(sorted(worker_env.LOADER_NAMES))
KEPT = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
        'HOME': '/nonexistent-home', 'LC_ALL': 'C.UTF-8',
        'REPOS_ROOT': '/made-up/repos',
        'GH_TOKEN': 'made-up-kept-1', 'LINEAR_API_KEY': 'made-up-kept-2',
        'FLEET_PHASE_DISPATCH_ENABLE': 'false'}


def fleetd_environment(**more):
    env = dict(KEPT)
    for n, name in enumerate(CONTROL + UNLISTED):
        env[name] = f'{MARK}{n}'
    env.update(more)
    return env


def _wait_exit(pid, timeout=20.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            wpid, _status = os.waitpid(pid, os.WNOHANG)
        except ChildProcessError:
            return
        if wpid == pid:
            return
        time.sleep(0.02)
    raise AssertionError(f'child {pid} did not exit in {timeout}s')


class _Base(unittest.TestCase):

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.state_dir = self.root / 'state'
        self.state_dir.mkdir()
        self._pids = []
        self.addCleanup(self._kill_leftovers)
        worker_env.reset_for_test()
        self.addCleanup(worker_env.reset_for_test)

    def _kill_leftovers(self):
        for pid in self._pids:
            for send in (os.killpg, os.kill):
                try:
                    send(pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            try:
                os.waitpid(pid, 0)
            except ChildProcessError:
                pass

    def child_env(self, environ, **kw):
        """Start a real worker under `environ`; what the child saw."""
        with mock.patch.dict(os.environ, environ, clear=True), \
                mock.patch.object(sup_mod, 'FLEET_OTEL_HEADERS', 'x-made-up=1'), \
                mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', False):
            pid, _ = sup_mod.spawn_worker('T-1', 1, self.state_dir,
                                          cmd_override=DUMP_ENV, **kw)
            self._pids.append(pid)
        _wait_exit(pid)
        slug = 'T-1-' + kw['phase'].lower() if kw.get('phase') else 'T-1'
        return json.loads((self.state_dir / f'{slug}-gen1.json').read_text())

    def files_under(self, *dirs):
        for base in dirs:
            for path in sorted(Path(base).rglob('*')):
                if path.is_file():
                    yield path, path.read_text(errors='replace')


class AllowlistChild(_Base):

    def test_the_child_gets_none_of_the_names_it_must_not_get(self):
        environ = fleetd_environment(
            FLEET_WORKER_ENV_MODE='allowlist',
            **{name: f'{MARK}loader' for name in LOADERS})
        env = self.child_env(environ)
        for name in CONTROL + UNLISTED + LOADERS:
            self.assertNotIn(name, env)
        self.assertEqual([n for n in env if worker_env.never_rule(n)], [])
        for name, value in KEPT.items():
            self.assertEqual(env[name], value, name)
        # fleetd's own values and the backend's pair are there.
        self.assertEqual(env['FLEET_GENERATION'], '1')
        self.assertEqual(env['FLEET_STATE_DIR'], str(self.state_dir))
        self.assertTrue(env['FLEET_WORKER_PID'].isdigit())
        self.assertFalse([v for v in env.values() if MARK in v])

    def test_inherit_is_unchanged_the_same_child_gets_them_all(self):
        environ = fleetd_environment(PYTHONSTARTUP='')
        env = self.child_env(environ)
        for name in CONTROL + UNLISTED:
            if name == 'FLEETD_HTTP_TOKEN':
                # dispatch-faults-everywhere R2: never a worker's, in
                # either mode (worker_env._WORKER_NEVER_PATTERNS).
                self.assertNotIn(name, env)
                continue
            self.assertEqual(env[name], environ[name], name)

    def test_the_operator_list_and_a_phase_cannot_restore_a_loader_name(self):
        loaders = {'PYTHONPATH': f'{MARK}p', 'BASH_ENV': f'{MARK}b',
                   'LD_PRELOAD': f'{MARK}l'}
        environ = fleetd_environment(
            FLEET_WORKER_ENV_MODE='allowlist', MADE_UP_PROJECT_VAR='kept',
            FLEET_WORKER_ENV_ALLOW='MADE_UP_PROJECT_VAR PYTHONPATH BASH_ENV '
                                   'LD_PRELOAD SLACK_BOT_TOKEN',
            PYTHONPATH=f'{MARK}env')
        env = self.child_env(
            environ, phase='IMPLEMENT',
            extra_env=dict(loaders, SLACK_BOT_TOKEN=f'{MARK}s',
                           TAP_LOG='/made-up/T-1-pipeline.log'))
        for name in tuple(loaders) + ('SLACK_BOT_TOKEN',):
            self.assertNotIn(name, env)
        self.assertEqual(env['MADE_UP_PROJECT_VAR'], 'kept')
        self.assertEqual(env['TAP_LOG'], '/made-up/T-1-pipeline.log')
        self.assertFalse([v for v in env.values() if MARK in v])

    def test_fleetds_telemetry_header_reaches_the_worker_only_as_today(self):
        # Owner question Q3, open: the header value is still passed to a
        # worker under the standard name, in both modes. fleetd's own setting
        # name is not.
        env = self.child_env(fleetd_environment(
            FLEET_WORKER_ENV_MODE='allowlist'), run_id='run-made-up')
        self.assertNotIn('FLEET_OTEL_HEADERS', env)
        self.assertEqual(env['OTEL_EXPORTER_OTLP_HEADERS'], 'x-made-up=1')


class SidecarChild(_Base):
    """A real child started as a sidecar, as the exporter and observer are."""

    def _env(self, mode, generation):
        more = {'FLEET_WORKER_ENV_MODE': mode} if mode else {}
        environ = fleetd_environment(
            **{name: f'{MARK}loader' for name in LOADERS
               if not name.startswith(('LD_', 'PYTHON'))}, **more)
        with mock.patch.dict(os.environ, environ, clear=True), \
                mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', False):
            pid, _ = sup_mod.spawn_worker(
                'made-up-sidecar', generation, self.state_dir,
                cmd_override=DUMP_ENV, kind=spawn_backend.KIND_SIDECAR,
                run_id='run-made-up')
            self._pids.append(pid)
        _wait_exit(pid)
        env = json.loads((self.state_dir /
                          f'made-up-sidecar-gen{generation}.json').read_text())
        for name in ('FLEET_WORKER_ENV_MODE', 'FLEET_WORKER_PID',
                     'FLEET_WORKER_START_TICKS', 'FLEET_GENERATION'):
            env.pop(name, None)
        return env

    def test_its_environment_is_the_same_in_both_modes(self):
        inherit = self._env(None, 1)
        allowlist = self._env('allowlist', 2)
        self.assertEqual(inherit, allowlist)
        for name in CONTROL + UNLISTED + ('BASH_ENV', 'NODE_PATH'):
            self.assertIn(name, allowlist)


class NoMarkerInAFileFleetdWrote(_Base):

    def test_report_and_state_files_hold_names_only(self):
        log_dir = self.root / 'logs'
        log_dir.mkdir()
        environ = fleetd_environment(
            FLEET_WORKER_ENV_MODE='allowlist',
            FLEET_PIPELINE_LOG_DIR=str(log_dir),
            FLEET_WORKER_ENV_ALLOW=f'PYTHONPATH 9{MARK}allow',
            PYTHONPATH=f'{MARK}env')
        self.child_env(environ)
        report = self.state_dir / worker_env.REPORT_NAME
        self.assertEqual(report.stat().st_mode & 0o777, 0o600)
        dropped = {d['name']: d['rule']
                   for d in json.loads(report.read_text())['dropped']}
        self.assertEqual(dropped['SLACK_BOT_TOKEN'], 'never:control-secret')
        self.assertEqual(dropped['PYTHONPATH'], 'operator-refused')
        self.assertEqual(dropped['MADE_UP_PROJECT_SECRET'], 'unlisted')
        seen = 0
        for path, text in self.files_under(self.state_dir, log_dir):
            seen += 1
            self.assertNotIn(MARK, text, path.name)
        self.assertGreaterEqual(seen, 2)

    def test_the_report_is_written_in_inherit_mode_too(self):
        environ = fleetd_environment()
        self.child_env(environ)
        report = self.state_dir / worker_env.REPORT_NAME
        self.assertEqual(report.stat().st_mode & 0o777, 0o600)
        body = json.loads(report.read_text())
        self.assertEqual(body['mode'], 'inherit')
        self.assertIn('SLACK_BOT_TOKEN', {d['name'] for d in body['dropped']})
        self.assertNotIn(MARK, report.read_text())


class RecordingBackend(spawn_backend.SpawnBackend):
    """Starts nothing. Keeps every LaunchSpec it was asked to start."""

    def __init__(self):
        self.specs = []

    def start(self, spec):
        self.specs.append(spec)
        return spawn_backend.Handle(4000000 + len(self.specs), None,
                                    spec.kind, True)


class _Recorded(_Base):

    def setUp(self):
        super().setUp()
        self.backend = RecordingBackend()
        previous = spawn_backend.set_for_test(self.backend)
        self.addCleanup(spawn_backend.set_for_test, previous)
        self.tmp_dir = self.root / 'tmp'

    def environ(self, **more):
        return fleetd_environment(
            TICKET_TMP_DIR=str(self.tmp_dir), FLEET_OTEL_ENABLE='true',
            FLEET_OBSERVER_ENABLE='true',
            **{name: f'{MARK}loader' for name in LOADERS}, **more)


class SidecarsKeepFleetdsEnvironment(_Recorded):

    def _sidecar_env(self, start, mode):
        self.backend.specs.clear()
        more = {'FLEET_WORKER_ENV_MODE': mode} if mode else {}
        with mock.patch.dict(os.environ, self.environ(**more), clear=True):
            sup = sup_mod.Supervisor(
                state_dir=str(self.state_dir),
                pidfile=str(self.state_dir / 'test.pid'))
            self.assertIsNotNone(getattr(sup, start)())
        self.assertEqual(len(self.backend.specs), 1)
        spec = self.backend.specs[0]
        self.assertEqual(spec.kind, 'sidecar')
        env = dict(spec.env)
        env.pop('FLEET_WORKER_ENV_MODE', None)
        return env

    def _same_in_both_modes(self, start):
        inherit = self._sidecar_env(start, None)
        allowlist = self._sidecar_env(start, 'allowlist')
        self.assertEqual(inherit, allowlist)
        for name in CONTROL + UNLISTED + LOADERS:
            self.assertIn(name, allowlist)

    def test_the_exporter(self):
        if not sup_mod.otel_enabled():
            self.skipTest('exporter module not importable')
        self._same_in_both_modes('maybe_spawn_otel')

    def test_the_observer(self):
        with mock.patch.dict(os.environ, {'FLEET_OBSERVER_ENABLE': 'true'}):
            if not sup_mod.observer_enabled_for_sidecar():
                self.skipTest('observer module not importable')
        self._same_in_both_modes('maybe_spawn_observer')


class PhaseFilesAndCommandLine(_Recorded):
    """The phase env file, the ctx file and the argv fleetd writes."""

    def test_they_hold_no_never_list_name_and_no_marker(self):
        from fleetd import phase_dispatch as phase_mod
        table = phase_mod.DispatchTable.load(
            REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
            / 'dispatch-table.json')
        environ = self.environ(FLEET_WORKER_ENV_MODE='allowlist')
        with mock.patch.dict(os.environ, environ, clear=True):
            sup_mod.spawn_phase_worker(
                'T-1', 'STEP_4_5', 1, str(self.state_dir),
                log_file=str(self.state_dir / 'T-1-pipeline.log'),
                table=table, counters={'VERIFY_ATTEMPTS': 0}, attempt=1,
                cmd_override=['made-up-bin', '-p', 'made-up'])
        self.assertEqual(len(self.backend.specs), 1)
        spec = self.backend.specs[0]
        self.assertEqual([n for n in spec.env if worker_env.never_rule(n)],
                         [])
        never = CONTROL + LOADERS
        texts = [('argv', '\n'.join(spec.argv))]
        texts += [(p.name, t) for p, t in
                  self.files_under(self.tmp_dir, self.state_dir)]
        self.assertGreaterEqual(len(texts), 3)
        for where, text in texts:
            self.assertNotIn(MARK, text, where)
            if where == worker_env.REPORT_NAME:
                continue  # the report's job is to name what was dropped
            for name in never:
                self.assertNotRegex(
                    text, rf'(?<![A-Z0-9_]){name}(?![A-Z0-9_])',
                    f'{where}: {name}')

    def test_the_files_fleetd_writes_at_a_phase_spawn_are_there(self):
        # Guards the test above against an empty walk. Under phase dispatch
        # fleetd writes the spawn-meta file and the run record; the phase env
        # file and the ctx file are written later by the worker's own
        # preamble, from the worker's environment, so they can hold no name
        # the worker did not get.
        from fleetd import phase_dispatch as phase_mod
        table = phase_mod.DispatchTable.load(
            REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
            / 'dispatch-table.json')
        with mock.patch.dict(os.environ, self.environ(), clear=True):
            sup_mod.spawn_phase_worker(
                'T-1', 'STEP_4_5', 1, str(self.state_dir),
                log_file=str(self.state_dir / 'T-1-pipeline.log'),
                table=table, counters={'VERIFY_ATTEMPTS': 0}, attempt=1,
                cmd_override=['made-up-bin', '-p', 'made-up'])
        names = sorted(p.name for p, _ in self.files_under(self.tmp_dir))
        self.assertTrue([n for n in names if n.endswith('-spawn-meta.txt')],
                        names)
        state = sorted(p.name for p, _ in self.files_under(self.state_dir))
        self.assertIn(worker_env.REPORT_NAME, state)
        self.assertGreaterEqual(len(state), 2, state)


class SplitLayoutChild(_Base):
    """control-state-split: what a real worker gets when the control
    directory is set, and what fleetd made before it started."""

    def _split(self, mode=None):
        ctl, xch = self.root / 'ctl', self.root / 'xch'
        ctl.mkdir(exist_ok=True)
        xch.mkdir(exist_ok=True)
        env = fleetd_environment(
            FLEET_CONTROL_STATE_DIR=str(ctl),
            FLEET_WORKER_EXCHANGE_DIR=str(xch),
            FLEET_PIPELINE_LOG_DIR=str(self.root / 'logs'))
        if mode:
            env['FLEET_WORKER_ENV_MODE'] = mode
        return ctl, xch, env

    def test_the_worker_gets_both_roots_and_its_directory_exists(self):
        for mode in (None, 'allowlist'):
            with self.subTest(mode=mode):
                ctl, xch, environ = self._split(mode)
                self.state_dir = ctl
                planted = xch / 'T-1'
                planted.mkdir(exist_ok=True)
                (planted / 'gen1-hook.json').write_text('{"planted": 1}')
                env = self.child_env(environ)
                self.assertEqual(env['FLEET_STATE_DIR'], str(ctl))
                self.assertEqual(env['FLEET_WORKER_EXCHANGE_DIR'], str(xch))
                self.assertTrue(planted.is_dir())
                self.assertFalse((planted / 'gen1-hook.json').exists())
                (ctl / 'T-1-gen1.json').unlink()

    def test_a_sidecar_gets_no_exchange_directory(self):
        ctl, xch, environ = self._split()
        with mock.patch.dict(os.environ, environ, clear=True), \
                mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', False):
            pid, _ = sup_mod.spawn_worker(
                'made-up-sidecar', 1, ctl, cmd_override=DUMP_ENV,
                kind=spawn_backend.KIND_SIDECAR, run_id='run-made-up')
            self._pids.append(pid)
        _wait_exit(pid)
        env = json.loads((ctl / 'made-up-sidecar-gen1.json').read_text())
        self.assertEqual(list(xch.iterdir()), [])
        self.assertNotIn('FLEET_WORKER_EXCHANGE_DIR', env)

    def test_unset_a_worker_gets_no_exchange_setting(self):
        env = self.child_env(fleetd_environment(
            FLEET_WORKER_EXCHANGE_DIR=str(self.root / 'xch')))
        self.assertNotIn('FLEET_WORKER_EXCHANGE_DIR', env)
        self.assertEqual(env['FLEET_STATE_DIR'], str(self.state_dir))
        self.assertFalse((self.root / 'xch').exists())


if __name__ == '__main__':
    unittest.main()
