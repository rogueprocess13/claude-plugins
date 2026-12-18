"""The helper kind of `worker_env.py` and its names-only report.

1. A helper gets today's environment: all of fleetd's own plus the names
   its call site sets, in both modes. Nothing is dropped for it yet.
2. With `FLEET_CONTROL_STATE_DIR` set, `helper-env-report.json` in that
   directory lists, per helper id, the names its environment held and the
   names a narrowing would drop. Names and rules, never a value.
3. With the setting unset nothing is noted and no file is written.
4. The report is best-effort. The names are noted before the start without
   waiting for anything; the file is written after the helper has ended,
   once per change; no failure of either reaches the caller.

Not a security boundary: fleetd, its helpers and its workers are one Linux
user. The report says what a process's own environment holds.
"""
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import helper, worker_env  # noqa: E402
from fleetd.spawn_backend import BACKEND_INJECTED  # noqa: E402

CONTROL = 'FLEET_CONTROL_STATE_DIR'
REPORT = worker_env.HELPER_REPORT_NAME
VALUE = 'S3CR3T-VALUE-not-a-name'
DONE = subprocess.CompletedProcess(['x'], 3, stdout='out', stderr='')


class _Case(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='helper-report-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        self.control = self.tmp / 'control'
        self.control.mkdir()
        worker_env.reset_for_test()
        self.addCleanup(worker_env.reset_for_test)

    def env(self, control=True, **names):
        base = {'PATH': '/usr/bin:/bin', 'HOME': str(self.tmp),
                'FLEETD_HELPER_STRICT': '1', 'SLACK_BOT_TOKEN': VALUE,
                'PYTHONSTARTUP': VALUE, 'MY_OWN_NAME': VALUE}
        if control:
            base[CONTROL] = str(self.control)
        base.update(names)
        return mock.patch.dict(os.environ, base, clear=True)

    def report(self):
        return json.loads((self.control / REPORT).read_text())

    def files(self):
        return sorted(p.name for p in self.tmp.rglob('*') if p.is_file())


class HelperKind(_Case):
    def test_a_helper_gets_everything_plus_its_own_names(self):
        # Everything fleetd has, plus its own names, ...
        never_inherited = list(worker_env._NEVER_INHERITED) + ['LOG_FILE']
        environ = {'PATH': '/bin', 'SLACK_BOT_TOKEN': 'x', 'LD_PRELOAD': 'y',
                   'UNLISTED_NAME': 'z', 'FLEET_TID': 'old'}
        environ.update({name: 'kept' for name in never_inherited})
        environ.update({name: 'kept' for name in BACKEND_INJECTED})
        names = {'FLEET_TID': None, 'RUNS_FILE': '/r'}
        for mode in (worker_env.MODE_INHERIT, worker_env.MODE_ALLOWLIST):
            with self.subTest(mode=mode):
                env = worker_env.build_env(worker_env.KIND_HELPER, mode,
                                           environ, names, None)
                # but the names no helper gets (`_HELPER_DROPPED`).
                expected = {k: v for k, v in environ.items()
                            if k not in worker_env._HELPER_DROPPED}
                self.assertEqual(env, {**expected, **names})
                for name in worker_env._HELPER_DROPPED:
                    self.assertNotIn(name, env)
                self.assertIsNot(env, environ)

    def test_environ_with_is_fleetds_environment_plus_the_names(self):
        with self.env(control=False, FLEET_WORKER_ENV_MODE='allowlist'):
            before = dict(os.environ)
            env = helper.environ_with({'A_NAME': 'a', 'PATH': '/x',
                                       'NOTHING': None})
            self.assertEqual(env, {**before, 'A_NAME': 'a', 'PATH': '/x',
                                   'NOTHING': None})
            self.assertEqual(helper.environ_with(), before)
            self.assertEqual(helper.environ_with({}), before)
            self.assertIsNot(helper.environ_with(), os.environ)
            # A change to the result is not a change to fleetd's own.
            env['LEAK'] = '1'
            self.assertNotIn('LEAK', os.environ)

    def test_a_worker_and_a_sidecar_are_built_as_before(self):
        environ = {'PATH': '/bin', 'LOG_FILE': 'x', 'UNLISTED_NAME': 'z'}
        worker = worker_env.build_env('worker', worker_env.MODE_INHERIT,
                                      environ, {}, None)
        self.assertEqual(worker, {'PATH': '/bin', 'UNLISTED_NAME': 'z'})
        narrowed = worker_env.build_env('worker', worker_env.MODE_ALLOWLIST,
                                        environ, {}, None)
        self.assertEqual(narrowed, {'PATH': '/bin'})


class TextArgument(unittest.TestCase):
    def test_it_is_what_the_quoted_text_gave(self):
        import shlex
        for value in (None, '', 0, False, b''):
            with self.subTest(value=value):
                self.assertEqual(shlex.quote(value), "''")
                self.assertEqual(helper.text_arg(value), '')
        for value in ('a', 'a b', "it's", '-x', 'a\nb', 'é', ' '):
            with self.subTest(value=value):
                self.assertEqual(helper.text_arg(value), value)
        for value in (5, b'x', Path('/x'), ['a'], 1.5, object()):
            with self.subTest(value=value):
                with self.assertRaises(TypeError):
                    shlex.quote(value)
                with self.assertRaises(TypeError):
                    helper.text_arg(value)


class ReportUnset(_Case):
    def test_nothing_is_noted_and_no_file_appears(self):
        with self.env(control=False), \
                mock.patch('subprocess.run', return_value=DONE), \
                mock.patch.object(worker_env, 'note_helper') as note, \
                mock.patch.object(worker_env, 'write_report') as write:
            self.assertIs(helper.run_helper('gate-check', ['x']), DONE)
            helper.run_helper('fleet-notify', ['x'], env={'A': '1'})
            helper.run_helper_group('router-step', lambda env: 0)
        note.assert_not_called()
        write.assert_not_called()
        self.assertEqual(self.files(), [])

    def test_an_empty_setting_is_unset(self):
        with self.env(control=False, **{CONTROL: ''}), \
                mock.patch('subprocess.run', return_value=DONE):
            helper.run_helper('gate-check', ['x'])
        self.assertEqual(self.files(), [])
        self.assertEqual(worker_env._helper_seen, {})

    def test_a_setting_that_is_not_absolute_writes_nowhere(self):
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.tmp)
        with self.env(control=False, **{CONTROL: 'relative/dir'}), \
                mock.patch('subprocess.run', return_value=DONE):
            self.assertIs(helper.run_helper('gate-check', ['x']), DONE)
        self.assertEqual(self.files(), [])


class ReportSet(_Case):
    def test_the_file_holds_names_and_rules_and_no_value(self):
        with self.env(), mock.patch('subprocess.run', return_value=DONE):
            helper.run_helper('gate-check', ['x'])
            names = sorted(os.environ)
        path = self.control / REPORT
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertNotIn(VALUE, path.read_text())
        report = self.report()
        self.assertEqual(report['kind'], 'helper')
        self.assertEqual(report['mode'], 'inherit')
        self.assertIn('not a security boundary', report['note'])
        entry = report['helpers']['gate-check']
        self.assertEqual(entry['names'], names)
        rules = {d['name']: d['rule'] for d in entry['would_drop']}
        self.assertEqual(rules['SLACK_BOT_TOKEN'],
                         worker_env.RULE_CONTROL_SECRET)
        self.assertEqual(rules['PYTHONSTARTUP'], worker_env.RULE_LOADER)
        self.assertEqual(rules['MY_OWN_NAME'], worker_env.RULE_UNLISTED)
        self.assertNotIn('PATH', rules)
        # Only the report and nothing else, in the control directory only.
        self.assertEqual(self.files(), [REPORT])

    def test_a_given_environment_is_what_is_listed(self):
        given = {'PATH': '/bin', 'FLEET_TID': VALUE,
                 'FLEET_FEEDBACK_SCRIPT': VALUE, 'OTHER_NAME': VALUE}
        with self.env(), mock.patch('subprocess.run', return_value=DONE):
            helper.run_helper('confidence-predicted', ['x'], env=given)
        entry = self.report()['helpers']['confidence-predicted']
        self.assertEqual(entry['names'], sorted(given))
        # The names of the helper's own table row are its own.
        self.assertEqual(entry['would_drop'],
                         [{'name': 'OTHER_NAME',
                           'rule': worker_env.RULE_UNLISTED}])
        self.assertNotIn(VALUE, (self.control / REPORT).read_text())

    def test_a_row_pattern_covers_its_names(self):
        self.assertEqual(
            worker_env.helper_would_drop(
                ['FLEET_RECONCILE_TIDS', 'FLEET_RECONCILE_X', 'ELSE_X'],
                'FLEET_PIPELINE_LOG_DIR FLEET_RECONCILE_*'),
            {'ELSE_X': worker_env.RULE_UNLISTED})
        self.assertEqual(worker_env.helper_would_drop(['ELSE_X'], '-'),
                         {'ELSE_X': worker_env.RULE_UNLISTED})

    def test_the_file_is_written_after_the_helper_ended(self):
        seen = []

        def fake(argv, **options):
            seen.append((self.control / REPORT).exists())
            return DONE

        with self.env(), mock.patch('subprocess.run', fake):
            helper.run_helper('gate-check', ['x'])
        self.assertEqual(seen, [False])
        self.assertTrue((self.control / REPORT).exists())

    def test_the_same_names_again_write_nothing(self):
        real = worker_env.write_report
        with self.env(), mock.patch('subprocess.run', return_value=DONE), \
                mock.patch.object(worker_env, 'write_report',
                                  side_effect=real) as write:
            for _ in range(5):
                helper.run_helper('gate-check', ['x'])
            self.assertEqual(write.call_count, 1)
            # A new name: one more write, and the names add up.
            helper.run_helper('gate-check', ['x'], env={'NEW_NAME': '1'})
            self.assertEqual(write.call_count, 2)
            helper.run_helper('gate-check', ['x'], env={'NEW_NAME': '2'})
            self.assertEqual(write.call_count, 2)
        self.assertIn('NEW_NAME', self.report()['helpers']['gate-check'][
            'names'])
        self.assertIn('PATH', self.report()['helpers']['gate-check'][
            'names'])

    def test_the_group_runner_is_reported_too(self):
        with self.env():
            self.assertEqual(helper.run_helper_group(
                'router-step', lambda env: 42, env={'A_NAME': '1'}), 42)
        self.assertEqual(self.report()['helpers']['router-step']['names'],
                         ['A_NAME'])

    def test_the_script_root_name_is_in_the_report_when_it_is_given(self):
        root = self.tmp / 'root'
        with self.env(FLEET_SCRIPT_ROOT=str(root)), \
                mock.patch('subprocess.run', return_value=DONE):
            helper.run_helper('gate-check', ['x'], env={'A_NAME': '1'})
        self.assertEqual(self.report()['helpers']['gate-check']['names'],
                         ['A_NAME', 'CLAUDE_SKILLS_LIB'])


class ReportNeverStopsAHelper(_Case):
    def _quiet(self):
        return redirect_stderr(io.StringIO())

    def test_a_directory_that_cannot_be_written(self):
        missing = self.tmp / 'gone' / 'deeper'
        err = io.StringIO()
        with self.env(**{CONTROL: str(missing)}), redirect_stderr(err), \
                mock.patch('subprocess.run', return_value=DONE) as run:
            for _ in range(3):
                self.assertIs(helper.run_helper('gate-check', ['x']), DONE)
        self.assertEqual(run.call_count, 3)
        self.assertEqual(self.files(), [])
        # One line, with the file's name and no path and no value.
        self.assertEqual(len(err.getvalue().splitlines()), 1)
        self.assertIn(REPORT, err.getvalue())
        self.assertNotIn(str(missing), err.getvalue())

    def test_a_failed_write_is_tried_once_per_change(self):
        with self.env(), self._quiet(), \
                mock.patch('subprocess.run', return_value=DONE), \
                mock.patch.object(worker_env, 'write_report',
                                  side_effect=OSError('disk')) as write:
            for _ in range(4):
                self.assertIs(helper.run_helper('gate-check', ['x']), DONE)
            self.assertEqual(write.call_count, 1)
            helper.run_helper('gate-check', ['x'], env={'NEW_NAME': '1'})
            self.assertEqual(write.call_count, 2)

    def test_every_failure_of_the_bookkeeping_is_swallowed(self):
        for target, name in ((worker_env, 'note_helper'),
                             (worker_env, 'helper_report_pending'),
                             (worker_env, 'flush_helper_report'),
                             (worker_env, 'helper_would_drop'),
                             (worker_env, 'helper_report')):
            for boom in (RuntimeError('x'), OSError('x'), KeyError('x'),
                         MemoryError()):
                worker_env.reset_for_test()
                with self.subTest(function=name, error=type(boom).__name__):
                    with self.env(), self._quiet(), \
                            mock.patch('subprocess.run', return_value=DONE), \
                            mock.patch.object(target, name,
                                              side_effect=boom):
                        self.assertIs(
                            helper.run_helper('gate-check', ['x']), DONE)
                        self.assertEqual(helper.run_helper_group(
                            'router-step', lambda env: 7), 7)

    def test_an_environment_that_is_not_a_dict_stops_nothing(self):
        with self.env(), self._quiet(), \
                mock.patch('subprocess.run', return_value=DONE) as run:
            for odd in (object(), 5, ['A'], {1: 'x', None: 'y'}):
                self.assertIs(
                    helper.run_helper('gate-check', ['x'], env=odd), DONE)
        self.assertEqual(run.call_count, 4)

    def test_what_the_helper_raises_reaches_the_caller_unchanged(self):
        boom = subprocess.TimeoutExpired(['x'], 1)
        with self.env(), mock.patch('subprocess.run', side_effect=boom):
            with self.assertRaises(subprocess.TimeoutExpired) as caught:
                helper.run_helper('gate-check', ['x'])
        self.assertIs(caught.exception, boom)
        # The names were still written.
        self.assertIn('gate-check', self.report()['helpers'])

    def test_a_note_never_waits_for_another_thread(self):
        # The lock is held: the note is skipped at once, the helper runs.
        with self.env(), mock.patch('subprocess.run', return_value=DONE):
            self.assertTrue(worker_env._helper_lock.acquire(blocking=False))
            try:
                self.assertIs(helper.run_helper('gate-check', ['x']), DONE)
            finally:
                worker_env._helper_lock.release()
            self.assertEqual(worker_env._helper_seen, {})
            self.assertEqual(self.files(), [])
            # The next start notes and writes.
            helper.run_helper('gate-check', ['x'])
        self.assertEqual(self.files(), [REPORT])

    def test_a_write_never_waits_for_another_write(self):
        with self.env(), mock.patch('subprocess.run', return_value=DONE):
            self.assertTrue(
                worker_env._helper_write_lock.acquire(blocking=False))
            try:
                self.assertIs(helper.run_helper('gate-check', ['x']), DONE)
                self.assertEqual(self.files(), [])
                self.assertTrue(worker_env.helper_report_pending())
            finally:
                worker_env._helper_write_lock.release()
            # Still pending: the next helper's end writes it.
            helper.run_helper('gate-check', ['x'])
        self.assertEqual(self.files(), [REPORT])
        self.assertFalse(worker_env.helper_report_pending())

    def test_the_call_point_gives_the_helper_no_new_option(self):
        with self.env(), mock.patch('subprocess.run',
                                    return_value=DONE) as run:
            helper.run_helper('gate-check', ['x'])
            helper.run_helper('gate-check', ['y'], timeout=3, env=None)
        self.assertEqual(run.call_args_list,
                         [mock.call(['x']),
                          mock.call(['y'], timeout=3, env=None)])


if __name__ == '__main__':
    unittest.main()
