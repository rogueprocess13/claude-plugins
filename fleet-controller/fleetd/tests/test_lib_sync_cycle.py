"""
Tests for fleetd/lib_sync.py and Supervisor.lib_sync_cycle
(installed-root-resolution, A4.2): once per cycle, before the scan, fleetd
brings ~/.claude/skills to the installed plugin versions.

Every case uses a temp HOME. No case reads or writes the real ~/.claude.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_lib_sync_cycle.py -v
"""

import io
import json
import os
import re
import shutil
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import lib_sync  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

FLEET = Path(__file__).resolve().parents[2]
MKT = 'willard-pro-claude-plugins'


class _HomeTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.mkdtemp(prefix='fleetd-libsync-')
        self.home = Path(self._tmp) / 'home'
        (self.home / '.claude' / 'skills' / 'lib').mkdir(parents=True)
        (self.home / '.claude' / 'plugins').mkdir(parents=True)
        self.env = {'HOME': str(self.home), 'PATH': os.environ.get('PATH', '')}

    def tearDown(self):
        shutil.rmtree(self._tmp, ignore_errors=True)

    def _root(self, version, files=('fleet-a.sh',)):
        """A fake installed fleet-controller: the real hook, contract and check."""
        root = (self.home / '.claude' / 'plugins' / 'cache' / MKT
                / 'fleet-controller' / version)
        for sub in ('hooks', 'lib', '.claude-plugin', 'fleetd'):
            (root / sub).mkdir(parents=True, exist_ok=True)
        for name in ('lib-sync.sh', 'sync-contract.sh'):
            shutil.copy(FLEET / 'hooks' / name, root / 'hooks' / name)
        shutil.copy(FLEET / 'lib' / 'lib-sync-check.sh', root / 'lib')
        # The check reads the install record through plugin-root.sh beside it.
        shutil.copy(FLEET / 'lib' / 'plugin-root.sh', root / 'lib')
        (root / 'fleetd' / '__main__.py').write_text('')
        (root / '.claude-plugin' / 'plugin.json').write_text(
            json.dumps({'name': 'fleet-controller', 'version': version}))
        for name in files:
            (root / 'lib' / name).write_text(f'echo fleet {version}\n')
        return root

    def _record(self, root, version):
        (self.home / '.claude' / 'plugins' / 'installed_plugins.json').write_text(
            json.dumps({'version': 2, 'plugins': {
                f'fleet-controller@{MKT}': [{
                    'scope': 'user', 'installPath': str(root),
                    'version': version,
                    'lastUpdated': '2026-01-02T00:00:00.000Z'}]}}))

    def _stamp_version(self):
        stamp = self.home / '.claude' / 'skills' / 'lib' / '.sync-fleet-controller.json'
        if not stamp.is_file():
            return None
        return json.loads(stamp.read_text()).get('version')


class CheckTest(_HomeTest):
    def test_checkout_root_starts_nothing(self):
        # fleetd's own folder in this repository is not under the temp HOME's
        # plugin cache (nor the real one): no process may be started.
        with mock.patch.object(lib_sync.subprocess, 'Popen',
                               side_effect=AssertionError('started')):
            status, rows, _ = lib_sync.check(root=FLEET, env=self.env)
        self.assertEqual(status, 'inert')
        self.assertEqual(rows, [])

    def test_default_root_is_fleetds_own_folder(self):
        self.assertEqual(lib_sync._OWN_ROOT, FLEET)

    def test_off_switch(self):
        root = self._root('0.9.0')
        env = dict(self.env, TICKET_LIB_SYNC_CHECK='off')
        with mock.patch.object(lib_sync.subprocess, 'Popen',
                               side_effect=AssertionError('started')):
            status, _, _ = lib_sync.check(root=root, env=env)
        self.assertEqual(status, 'off')

    def test_no_home_is_inert(self):
        self.assertFalse(lib_sync.is_installed_root(FLEET, home=''))

    def test_missing_script(self):
        root = self._root('0.9.0')
        (root / 'lib' / 'lib-sync-check.sh').unlink()
        status, _, detail = lib_sync.check(root=root, env=self.env)
        self.assertEqual(status, 'missing')
        self.assertIn('lib-sync-check.sh', detail)

    def test_installed_root_syncs_a_stale_folder(self):
        old = self._root('0.8.0', files=('fleet-a.sh', 'fleet-old.sh'))
        self._record(old, '0.8.0')
        status, rows, _ = lib_sync.check(root=old, env=self.env)
        self.assertEqual(status, 'ok')
        self.assertEqual(self._stamp_version(), '0.8.0')
        new = self._root('0.9.0', files=('fleet-a.sh',))
        self._record(new, '0.9.0')
        # The running fleetd is still the old one; it runs its own copy of
        # the check, which runs the installed version's hook.
        status, rows, _ = lib_sync.check(root=old, env=self.env)
        self.assertEqual(status, 'ok')
        by_plugin = {r[0]: r for r in rows}
        self.assertEqual(by_plugin['fleet-controller'][1], 'synced')
        self.assertEqual(by_plugin['fleet-controller'][3], '0.9.0')
        self.assertEqual(self._stamp_version(), '0.9.0')
        lib = self.home / '.claude' / 'skills' / 'lib'
        self.assertEqual((lib / 'fleet-a.sh').read_text(), 'echo fleet 0.9.0\n')
        self.assertFalse((lib / 'fleet-old.sh').exists())
        # In sync: nothing to do, and it says so.
        status, rows, _ = lib_sync.check(root=old, env=self.env)
        self.assertEqual({r[0]: r[1] for r in rows}['fleet-controller'], 'ok')

    def test_timeout_is_bounded_and_kills_the_group(self):
        root = self._root('0.9.0')
        (root / 'lib' / 'lib-sync-check.sh').write_text(
            '#!/usr/bin/env bash\nsleep 30\n')
        started = time.monotonic()
        status, rows, detail = lib_sync.check(root=root, env=self.env, timeout=0.5)
        self.assertEqual(status, 'timeout')
        self.assertEqual(rows, [])
        self.assertLess(time.monotonic() - started, 5)

    def test_default_timeout_is_ten_seconds(self):
        self.assertEqual(lib_sync.DEFAULT_TIMEOUT_SECS, 10.0)

    def test_nonzero_exit_is_an_error_value(self):
        root = self._root('0.9.0')
        (root / 'lib' / 'lib-sync-check.sh').write_text('exit 3\n')
        status, _, detail = lib_sync.check(root=root, env=self.env)
        self.assertEqual((status, detail), ('error', 'exit 3'))

    def test_cannot_start_is_an_error_value(self):
        root = self._root('0.9.0')
        with mock.patch.object(lib_sync.subprocess, 'Popen',
                               side_effect=OSError('no bash')):
            status, _, detail = lib_sync.check(root=root, env=self.env)
        self.assertEqual(status, 'error')
        self.assertIn('no bash', detail)

    def test_any_exception_is_an_error_value(self):
        with mock.patch.object(lib_sync, '_check',
                               side_effect=RuntimeError('boom')):
            status, rows, detail = lib_sync.check()
        self.assertEqual((status, rows), ('error', []))
        self.assertIn('boom', detail)

    def test_parse_report(self):
        rows = lib_sync.parse_report(
            'LIB_SYNC|a|ok|1|1\nnoise\nLIB_SYNC|b|synced|1|2\nLIB_SYNC|short\n')
        self.assertEqual(rows, [('a', 'ok', '1', '1'), ('b', 'synced', '1', '2')])


class SupervisorCycleTest(_HomeTest):
    def _sup(self):
        state = Path(self._tmp) / 'state'
        state.mkdir(exist_ok=True)
        return sup_mod.Supervisor(state_dir=str(state),
                                  pidfile=str(Path(self._tmp) / 'test.pid'),
                                  port=0)

    def test_never_raises_and_logs_a_repeated_failure_once(self):
        sup = self._sup()
        err = io.StringIO()
        with mock.patch.object(lib_sync, 'check',
                               side_effect=RuntimeError('boom')), \
                redirect_stderr(err):
            for _ in range(3):
                self.assertEqual(sup.lib_sync_cycle(), 'error')
        self.assertEqual(err.getvalue().count('shared-scripts check failed'), 1)

    def test_timeout_logged_once_then_again_after_a_good_cycle(self):
        sup = self._sup()
        err = io.StringIO()
        results = [('timeout', [], 'no answer in 10s')] * 2 + \
            [('ok', [], '')] + [('timeout', [], 'no answer in 10s')]
        with mock.patch.object(lib_sync, 'check', side_effect=results), \
                redirect_stderr(err):
            for _ in results:
                sup.lib_sync_cycle()
        self.assertEqual(err.getvalue().count('shared-scripts check failed'), 2)

    def test_a_sync_is_logged(self):
        sup = self._sup()
        out = io.StringIO()
        rows = [('fleet-controller', 'synced', '0.9.0', '0.9.0'),
                ('ticket-planner', 'ok', '1.0.0', '1.0.0')]
        with mock.patch.object(lib_sync, 'check',
                               return_value=('ok', rows, '')), \
                redirect_stdout(out):
            self.assertEqual(sup.lib_sync_cycle(), 'ok')
        self.assertIn('fleet-controller re-synced to 0.9.0', out.getvalue())
        self.assertNotIn('ticket-planner', out.getvalue())

    def test_from_a_checkout_the_cycle_is_inert(self):
        sup = self._sup()
        with mock.patch.dict(os.environ, {'HOME': str(self.home)}), \
                mock.patch.object(lib_sync.subprocess, 'Popen',
                                  side_effect=AssertionError('started')):
            self.assertEqual(sup.lib_sync_cycle(), 'inert')

    def test_run_observe_checks_before_every_scan(self):
        # Static: each detection call of the run loop is directly preceded by
        # the shared-scripts check.
        src = (FLEET / 'fleetd' / 'supervisor.py').read_text()
        body = src[src.index('    def run_observe('):]
        end = re.search(r'\n(    def |def |class )', body[10:])
        if end:
            body = body[:end.start() + 10]
        calls = re.findall(r'self\.(lib_sync_cycle|run_detection_cycle)\(\)', body)
        self.assertEqual(calls, ['lib_sync_cycle', 'run_detection_cycle'] * 2)


if __name__ == '__main__':
    unittest.main()
