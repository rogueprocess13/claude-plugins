"""A test that replaces `subprocess.run` or `subprocess.Popen` still stops
the real process of a moved call site, whichever way it names the target.

The call sites of the small fleetd modules now go through
`fleetd/helper.py`. Existing tests replace the process start in one of
three forms: the global name, the module's own `subprocess` attribute, and
the dotted string path. Each form must still reach the call, or those tests
would pass while a real process runs. The modules also keep their
`subprocess` name and its exception names, because the call sites catch
them.
"""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import __main__ as main_mod  # noqa: E402
from fleetd import helper, lib_sync, orchestration  # noqa: E402
from fleetd import phase_dispatch, preamble, router_step  # noqa: E402

RUN_MODULES = {'orchestration': orchestration,
               'phase_dispatch': phase_dispatch, 'preamble': preamble,
               '__main__': main_mod}
POPEN_MODULES = {'router_step': router_step, 'lib_sync': lib_sync}


class _Seen(Exception):
    """Raised by the replacement: the call reached it."""


def _raise_seen(*_args, **_kwargs):
    raise _Seen()


class Canary(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='helper-canary-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.lib = self.tmp / 'lib'
        self.lib.mkdir()
        for name in ('gate-check.sh', 'router-step.sh'):
            (self.lib / name).write_text('exit 0\n')
        self.log = self.tmp / 'TST-1-pipeline.log'
        self.log.write_text('')

    # One real call per start kind. Each starts bash when the replacement
    # does not reach it.
    def _run_site(self):
        return helper.run_helper('gate-check', ['bash', '-c', 'exit 7'],
                                 capture_output=True, text=True)

    def _popen_site(self):
        return router_step.run_group(
            ['bash', str(self.lib / 'router-step.sh'), 'inspector'], 5)

    def test_the_sites_start_a_real_process_when_nothing_is_replaced(self):
        self.assertEqual(self._run_site().returncode, 7)
        self.assertEqual(self._popen_site()[0], 0)

    def test_global_patch_of_run(self):
        with mock.patch('subprocess.run', _raise_seen):
            with self.assertRaises(_Seen):
                self._run_site()

    def test_module_attribute_patch_of_run(self):
        for name, mod in RUN_MODULES.items():
            with self.subTest(module=name):
                with mock.patch.object(mod.subprocess, 'run', _raise_seen):
                    with self.assertRaises(_Seen):
                        self._run_site()

    def test_string_path_patch_of_run(self):
        for name in RUN_MODULES:
            with self.subTest(module=name):
                with mock.patch(f'fleetd.{name}.subprocess.run',
                                _raise_seen):
                    with self.assertRaises(_Seen):
                        self._run_site()

    def test_the_three_forms_reach_popen(self):
        with mock.patch('subprocess.Popen', _raise_seen):
            with self.assertRaises(_Seen):
                self._popen_site()
        for name, mod in POPEN_MODULES.items():
            with self.subTest(module=name):
                with mock.patch.object(mod.subprocess, 'Popen', _raise_seen):
                    with self.assertRaises(_Seen):
                        self._popen_site()
                with mock.patch(f'fleetd.{name}.subprocess.Popen',
                                _raise_seen):
                    with self.assertRaises(_Seen):
                        self._popen_site()

    def test_a_replaced_start_is_what_a_real_call_site_gets(self):
        done = subprocess.CompletedProcess([], 4, stdout='', stderr='')
        with mock.patch.object(phase_dispatch.subprocess, 'run',
                               return_value=done) as run:
            code = phase_dispatch.run_gate_check(
                'TST-1', str(self.log), 'hb', lib_dir=str(self.lib))
        self.assertEqual(run.call_count, 1)
        self.assertEqual(code, 4)

    def test_modules_keep_subprocess_and_its_exception_names(self):
        for name, mod in {**RUN_MODULES, **POPEN_MODULES}.items():
            with self.subTest(module=name):
                self.assertIs(mod.subprocess, subprocess)
                self.assertIs(mod.subprocess.TimeoutExpired,
                              subprocess.TimeoutExpired)
                self.assertIs(mod.subprocess.SubprocessError,
                              subprocess.SubprocessError)

    def test_an_exception_from_the_start_is_caught_by_the_call_site(self):
        for boom in (subprocess.TimeoutExpired(['bash'], 1), OSError('x')):
            with self.subTest(error=type(boom).__name__):
                with mock.patch('subprocess.run', side_effect=boom):
                    self.assertEqual(phase_dispatch.run_gate_check(
                        'TST-1', str(self.log), 'hb',
                        lib_dir=str(self.lib)), 2)
                    self.assertIsNone(orchestration._gh(['pr'], 1, {}))
                    self.assertEqual(orchestration._lib_script(
                        ['bash', '-c', 'true'], {}), '')

    def test_a_table_function_name_that_is_not_a_plain_name_is_refused(
            self):
        (self.lib / 'worktree.sh').write_text('')
        ctx = {'tid': 'TST-1', 'LOG_FILE': str(self.log)}
        refused = ('--self-test', 'release_worktree --self-test', 'a;b',
                   '$(x)', 'a b', '-x', '1abc', 'name\n', 'a/b')
        with mock.patch('subprocess.run') as run:
            for name in refused:
                with self.subTest(name=name):
                    result = orchestration.run_worktree(
                        {'function': name}, ctx, lib_dir=str(self.lib))
                    self.assertEqual(result.status, orchestration.FAILED)
                    self.assertIn('refused', result.detail)
            run.assert_not_called()
            done = subprocess.CompletedProcess([], 0, stdout='', stderr='')
            run.return_value = done
            for name in ('release_worktree', '_private', 'name2', ''):
                with self.subTest(name=name):
                    result = orchestration.run_worktree(
                        {'function': name}, ctx, lib_dir=str(self.lib))
                    self.assertEqual(result.status, orchestration.OK)
            self.assertEqual(run.call_count, 4)
            # An absent name is the default, as before.
            self.assertEqual(run.call_args.args[0][-1], 'release_worktree')

    def test_the_call_point_adds_no_option(self):
        with mock.patch('subprocess.run') as run:
            helper.run_helper('gate-check', ['x'])
            helper.run_helper('gate-check', ['y'], timeout=3, cwd='/')
        self.assertEqual(run.call_args_list,
                         [mock.call(['x']),
                          mock.call(['y'], timeout=3, cwd='/')])


if __name__ == '__main__':
    unittest.main()
