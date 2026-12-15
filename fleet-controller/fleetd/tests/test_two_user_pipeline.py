"""A two-user fleetd does not start on a pipeline whose scripts still read a
worker's files by path, and it works from the tickets root wherever it was
started (two-user-split P3c)."""
import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import __main__ as main_mod  # noqa: E402
from fleetd import helper, preamble, supervisor  # noqa: E402
from fleetd import two_user_pipeline as tup  # noqa: E402

GOOD = '# library\nwz_view() {\n  :\n}\n'


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        self.requires = self.tmp / 'requires-flags.tsv'
        self.requires.write_text(
            'two-user-deployment\tticket-auto-pipeline\t0.220.0\n')

    def two_users(self, on=True):
        patch = mock.patch.object(helper, '_forced', ('',) if on else None)
        patch.start()
        self.addCleanup(patch.stop)

    def root(self, version='0.220.0', library=GOOD):
        root = self.tmp / 'root'
        (root / 'lib').mkdir(parents=True)
        if library is not None:
            (root / 'lib' / 'worker-zone.sh').write_text(library)
        if version is not None:
            (root / 'pipeline-version').write_text(version + '\n')
        return root


class TestPipeline(Base):
    def ask(self, env, installed=None):
        return tup.refusal(env, self.requires, installed)

    def test_one_user_asks_nothing(self):
        self.two_users(False)
        with mock.patch.object(tup, '_why', side_effect=AssertionError):
            self.assertIsNone(self.ask({'FLEET_SCRIPT_ROOT': '/none'}))

    def test_script_root(self):
        self.two_users()
        for version, library, want in (
                ('0.220.0', GOOD, None), ('1.0.0', GOOD, None),
                ('0.219.9', GOOD, 'is 0.219.9'),
                (None, GOOD, 'cannot be read'),
                ('new', GOOD, 'cannot be read'),
                ('0.220.0', None, 'no lib/worker-zone.sh'),
                ('0.220.0', 'wz_on() {\n', 'older lib/worker-zone.sh')):
            with self.subTest(version=version, library=library):
                root = self.root(version, library)
                got = self.ask({'FLEET_SCRIPT_ROOT': str(root)})
                if want is None:
                    self.assertIsNone(got)
                else:
                    self.assertIn(tup.CODE, got)
                    self.assertIn(want, got)
                    self.assertNotIn(str(root), got)
                subprocess.run(['rm', '-r', str(root)], check=True)

    def test_installed_pipeline(self):
        self.two_users()
        env = {'CLAUDE_SKILLS_LIB': str(self.root(None) / 'lib')}
        self.assertIsNone(self.ask(env, lambda: '0.220.1'))
        self.assertIn('is 0.219.0', self.ask(env, lambda: '0.219.0'))
        self.assertIn('cannot be read', self.ask(env, lambda: None))
        (self.tmp / 'root/lib/worker-zone.sh').unlink()
        self.assertIn('no lib/', self.ask(env, lambda: '0.220.1'))

    def test_no_minimum_is_a_refusal(self):
        self.two_users()
        self.requires.write_text('')
        env = {'FLEET_SCRIPT_ROOT': str(self.root())}
        self.assertIn('minimum is not known', self.ask(env))

    def test_a_check_that_fails_is_a_refusal(self):
        self.two_users()
        with mock.patch.object(tup, '_why', side_effect=RuntimeError):
            self.assertIn('RuntimeError', self.ask({}))

    def test_the_gate_exits_1(self):
        self.two_users()
        err = io.StringIO()
        with contextlib.redirect_stderr(err), \
                self.assertRaises(SystemExit) as stop:
            main_mod.two_user_pipeline_gate(
                {'FLEET_SCRIPT_ROOT': str(self.root('0.1.0'))}, self.requires)
        self.assertEqual(stop.exception.code, 1)
        self.assertEqual(err.getvalue().count('\n'), 1)

    def test_this_checkout_passes(self):
        self.two_users()
        repo = _PLUGIN_ROOT.parent / 'ticket-auto-pipeline'
        version = json.loads((repo / '.claude-plugin/plugin.json')
                             .read_text())['version']
        self.assertIsNone(tup.refusal(
            {'CLAUDE_SKILLS_LIB': str(repo / 'lib')}, None, lambda: version))


class TestTicketsRoot(Base):
    """fleetd started in a folder of control's own."""

    def setUp(self):
        super().setUp()
        self.tickets = self.tmp / 'tickets'
        self.tickets.mkdir()
        (self.tmp / 'own').mkdir()
        before = os.getcwd()
        os.chdir(self.tmp / 'own')
        self.addCleanup(os.chdir, before)
        patch = mock.patch.object(supervisor, '_tickets_root',
                                  lambda _s: str(self.tickets))
        patch.start()
        self.addCleanup(patch.stop)

    def test_one_user_names_no_folder(self):
        self.two_users(False)
        self.assertIsNone(supervisor.two_user_tickets_root('x'))

    def test_two_users_name_the_tickets_root(self):
        self.two_users()
        self.assertEqual(supervisor.two_user_tickets_root('x'),
                         str(self.tickets))

    def _env_check(self):
        with mock.patch.dict(os.environ, {'FLEET_STARTUP_ENV_CHECK': 'true'}), \
                mock.patch.object(helper, 'run_helper',
                                  return_value=types.SimpleNamespace(
                                      returncode=0)) as run:
            main_mod._run_startup_env_check(str(self.tmp))
        return run.call_args.args[1]

    def test_the_env_check_gets_the_folder(self):
        self.two_users()
        self.assertEqual(self._env_check()[2:], [str(self.tickets)])

    def test_the_env_check_of_one_user_is_as_before(self):
        self.two_users(False)
        self.assertEqual(self._env_check()[2:], [])

    def test_the_preamble_runs_in_the_folder(self):
        lib = self.tmp / 'lib'
        lib.mkdir()
        (lib / 'ticket-preamble.sh').write_text(
            'printf "%s\\n%s\\n" "$PWD" "$*" >"$0.seen"\nexit 1\n')
        for two, folder in ((True, self.tickets), (False, self.tmp / 'own')):
            self.two_users(two)
            preamble.run_preamble('ABC-1', project_dir=str(self.tickets),
                                  lib_dir=str(lib))
            seen = (lib / 'ticket-preamble.sh.seen').read_text()
            self.assertTrue(seen.startswith(f'{folder}\n'), seen)
            self.assertIn(f'PROJECT_DIR={self.tickets} ', seen)
        preamble.run_preamble('ABC-1', lib_dir=str(lib))
        seen = (lib / 'ticket-preamble.sh.seen').read_text()
        self.assertTrue(seen.startswith(f"{self.tmp / 'own'}\n"))
        self.assertIn(f"PROJECT_DIR={self.tmp / 'own'} ", seen)

    def test_the_browser_settings_are_looked_for_there(self):
        (self.tickets / '.mcp.json').write_text(
            '{"mcpServers": {"playwright": {}}}')
        self.two_users()
        self.assertTrue(supervisor._project_defines_playwright())
        helper._forced = None
        self.assertFalse(supervisor._project_defines_playwright())

    def test_a_pipe_there_does_not_stop_fleetd(self):
        os.mkfifo(self.tickets / '.mcp.json')
        self.two_users()
        self.assertFalse(supervisor._project_defines_playwright())

    def test_a_deeply_nested_file_there_defines_nothing(self):
        deep = '[' * 200000
        (self.tickets / '.mcp.json').write_text(
            '{"mcpServers": ' + deep + ']' * 200000 + '}')
        self.two_users()
        self.assertFalse(supervisor._project_defines_playwright())


class TestDeepLines(unittest.TestCase):
    """One line a worker nested too deeply is skipped as a malformed one."""

    DEEP = '[' * 200000 + ']' * 200000

    def test_json_itself_raises(self):
        with self.assertRaises(RecursionError):
            json.loads(self.DEEP)

    def test_the_readers_skip_it(self):
        from fleetd import facts, phase_dispatch, pusher
        with tempfile.TemporaryDirectory() as tmp:
            outbox = Path(tmp) / 'ABC-1-outbox.jsonl'
            outbox.write_text(self.DEEP + '\n[1]\n{"seq": 7, "event": "x"}\n')
            self.assertEqual(pusher._outbox_tail_seq(tmp, 'ABC-1'), 7)
            capture = Path(tmp) / 'out.json'
            capture.write_text(self.DEEP)
            phase_dispatch.worker_return_text(str(capture))
        line = f'2026-01-01T00:00:00Z|META|phase-result|info|{self.DEEP}'
        self.assertIsNone(phase_dispatch._last_ndjson_result_frame(self.DEEP))
        self.assertEqual(
            facts.pr_pairs([line.replace('phase-result', 'pr-created')]), [])
        self.assertIsNone(phase_dispatch._last_phase_result([line]))


if __name__ == '__main__':
    unittest.main()
