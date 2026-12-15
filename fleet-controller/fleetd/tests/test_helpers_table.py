"""`fleetd/helpers.tsv`: the rows are well formed, every helper id a call
site uses has a row, and an id with no row warns once or, in strict mode,
raises.
"""
import ast
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import helper, worker_env  # noqa: E402

FLEETD = _PLUGIN_ROOT / 'fleetd'
DISPATCH_TABLE = (_PLUGIN_ROOT.parent / 'ticket-auto-pipeline' / 'skills'
                  / 'ticket-flow' / 'dispatch-table.json')
MOVED = ('orchestration.py', 'phase_dispatch.py', 'preamble.py',
         'router_step.py', 'lib_sync.py', '__main__.py', 'facts.py')
# Scripts the group runner starts by a name built in code, not read from the
# dispatch table.
GROUP_SCRIPTS = ('router-step', 'prescan-run', 'plan-review',
                 'gitnexus-refresh', 'playwright-scrub', 'plog', 'flow-run')
# `untraced` is gone: every row was traced, and a row that names no known
# group could not be narrowed (two-user-split P5).
GROUPS = {worker_env.NO_GROUP} | set(worker_env.helper_groups())
CWD_RULES = {'inherit', 'project', 'item'}


def _ids_in_code():
    """{id: [module, ...]} for every string literal given as a helper id."""
    found = {}
    for name in MOVED:
        tree = ast.parse((FLEETD / name).read_text())
        for node in ast.walk(tree):
            if isinstance(node, ast.Call):
                func = node.func
                called = getattr(func, 'attr', getattr(func, 'id', ''))
                if called in ('run_helper', 'run_helper_group') and node.args:
                    first = node.args[0]
                    if isinstance(first, ast.Constant) and isinstance(
                            first.value, str):
                        found.setdefault(first.value, []).append(name)
                for kw in node.keywords:
                    if kw.arg == 'helper_id' and isinstance(
                            kw.value, ast.Constant):
                        found.setdefault(kw.value.value, []).append(name)
            if isinstance(node, ast.FunctionDef):
                args = node.args
                names = [a.arg for a in args.args]
                for arg, default in zip(names[::-1], args.defaults[::-1]):
                    if arg == 'helper_id' and isinstance(default,
                                                         ast.Constant):
                        found.setdefault(default.value, []).append(name)
    return found


def _dispatch_table_scripts():
    out = set()

    def walk(node):
        if isinstance(node, dict):
            script = node.get('script')
            if isinstance(script, str) and script.endswith('.sh') \
                    and node.get('fleetd') != 'in-phase':
                out.add(script[:-3])
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(json.loads(DISPATCH_TABLE.read_text()))
    return out


class TableShape(unittest.TestCase):
    def setUp(self):
        self.rows = helper.read_table()

    def test_rows_are_well_formed(self):
        self.assertGreater(len(self.rows), 20)
        for helper_id, row in self.rows.items():
            with self.subTest(id=helper_id):
                self.assertRegex(helper_id, r'^[a-z][a-z0-9-]*$')
                self.assertEqual(set(row), set(helper.COLUMNS))
                self.assertTrue(all(row.values()))
                self.assertIn(row['zone'], helper.ZONES)
                self.assertTrue(set(row['groups'].split()) <= GROUPS)
                self.assertIn(row['cwd'], CWD_RULES)
                self.assertRegex(row['timeout'], r'^(none|\d+(-\d+)?)$')

    def test_a_short_line_and_a_repeated_id_are_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / 'short.tsv'
            bad.write_text('one\ttwo\n')
            with self.assertRaises(ValueError):
                helper.read_table(bad)
            line = '\t'.join(['x'] * len(helper.COLUMNS)) + '\n'
            twice = Path(tmp) / 'twice.tsv'
            twice.write_text(line + line)
            with self.assertRaises(ValueError):
                helper.read_table(twice)

    def test_every_id_a_call_site_uses_has_a_row(self):
        used = _ids_in_code()
        self.assertGreaterEqual(len(used), 15)
        for helper_id, modules in sorted(used.items()):
            with self.subTest(id=helper_id, modules=modules):
                self.assertIn(helper_id, self.rows)

    def test_every_moved_module_names_a_helper(self):
        named = {m for modules in _ids_in_code().values() for m in modules}
        # router_step.py takes its ids from the script name (`id_for_argv`).
        self.assertEqual(named, set(MOVED) - {'router_step.py'})

    def test_every_script_the_group_runner_starts_has_a_row(self):
        from_table = _dispatch_table_scripts()
        self.assertIn('outcome-label-check', from_table)
        for helper_id in sorted(from_table | set(GROUP_SCRIPTS)):
            with self.subTest(id=helper_id):
                self.assertIn(helper_id, self.rows)


class UnknownId(unittest.TestCase):
    def setUp(self):
        helper._warned.clear()
        self.addCleanup(helper._warned.clear)

    def _env(self, **names):
        env = {k: v for k, v in os.environ.items()
               if k not in (helper.STRICT_NAME, helper.SCRIPT_ROOT_SETTING)}
        env.update(names)
        return mock.patch.dict(os.environ, env, clear=True)

    def test_it_runs_as_asked_and_warns_once(self):
        err = io.StringIO()
        with self._env(), mock.patch('subprocess.run') as run, \
                contextlib.redirect_stderr(err):
            helper.run_helper('no-such-helper', ['x'], timeout=2)
            helper.run_helper('no-such-helper', ['x'], timeout=2)
        self.assertEqual(run.call_args_list,
                         [mock.call(['x'], timeout=2)] * 2)
        self.assertEqual(err.getvalue().count('no-such-helper'), 1)
        self.assertEqual(len(err.getvalue().splitlines()), 1)

    def test_a_known_id_prints_nothing(self):
        err = io.StringIO()
        with self._env(), mock.patch('subprocess.run'), \
                contextlib.redirect_stderr(err):
            helper.run_helper('gate-check', ['x'])
        self.assertEqual(err.getvalue(), '')

    def test_strict_mode_raises_and_starts_nothing(self):
        with self._env(**{helper.STRICT_NAME: '1'}), \
                mock.patch('subprocess.run') as run:
            with self.assertRaises(helper.UnknownHelper):
                helper.run_helper('no-such-helper', ['x'])
            with self.assertRaises(helper.UnknownHelper):
                helper.run_helper_group('no-such-helper', lambda env: 1)
        run.assert_not_called()

    def test_a_table_that_cannot_be_read_stops_no_helper(self):
        err = io.StringIO()
        with self._env(), mock.patch.object(helper, '_rows_cache', None), \
                mock.patch.object(helper, 'TABLE', Path('/nonexistent/x')), \
                mock.patch('subprocess.run') as run, \
                contextlib.redirect_stderr(err):
            helper.run_helper('gate-check', ['x'])
        run.assert_called_once_with(['x'])
        self.assertIn('helpers.tsv not usable', err.getvalue())


class _BrokenStream:
    """A stderr that cannot be written."""

    def write(self, _text):
        raise ValueError('I/O operation on closed file')

    def flush(self):
        raise ValueError('I/O operation on closed file')


class BookkeepingNeverStopsAHelper(unittest.TestCase):
    """Outside strict mode the table read and the warning cannot raise,
    cannot repeat and cannot change what the helper returns."""

    def setUp(self):
        helper._warned.clear()
        self.addCleanup(helper._warned.clear)
        env = {k: v for k, v in os.environ.items()
               if k not in (helper.STRICT_NAME, helper.SCRIPT_ROOT_SETTING)}
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def _no_table(self):
        return (mock.patch.object(helper, '_rows_cache', None),
                mock.patch.object(helper, 'TABLE', Path('/nonexistent/x')))

    def test_missing_table_and_a_closed_stderr(self):
        cache, table = self._no_table()
        with cache, table, mock.patch.object(sys, 'stderr', _BrokenStream()):
            done = helper.run_helper('gate-check', ['bash', '-c', 'exit 6'],
                                     capture_output=True, text=True)
            again = helper.run_helper('no-such-helper',
                                      ['bash', '-c', 'echo out; exit 3'],
                                      capture_output=True, text=True)
            group = helper.run_helper_group('no-such-helper', lambda e: e,
                                            {'A': '1'})
        self.assertEqual(done.returncode, 6)
        self.assertEqual((again.returncode, again.stdout), (3, 'out\n'))
        self.assertEqual(group, {'A': '1'})

    def test_stderr_set_to_none(self):
        cache, table = self._no_table()
        with cache, table, mock.patch.object(sys, 'stderr', None):
            done = helper.run_helper('no-such-helper',
                                     ['bash', '-c', 'exit 5'])
        self.assertEqual(done.returncode, 5)

    def test_the_table_is_read_once_when_the_line_cannot_be_printed(self):
        reads = []

        def failing_read(path=None):
            reads.append(1)
            raise OSError('gone')

        with mock.patch.object(helper, '_rows_cache', None), \
                mock.patch.object(helper, 'read_table', failing_read), \
                mock.patch.object(sys, 'stderr', _BrokenStream()), \
                mock.patch('subprocess.run') as run:
            for _ in range(3):
                helper.run_helper('gate-check', ['x'])
        self.assertEqual(len(reads), 1)
        self.assertEqual(run.call_count, 3)

    def test_the_warning_is_tried_once_per_id_when_it_cannot_be_printed(
            self):
        said = []

        class Counting(_BrokenStream):
            def write(self, text):
                said.append(text)
                raise ValueError('closed')

        with mock.patch.object(sys, 'stderr', Counting()), \
                mock.patch('subprocess.run') as run:
            for _ in range(3):
                helper.run_helper('no-such-helper', ['x'])
        self.assertEqual(len(said), 1)
        self.assertEqual(run.call_count, 3)

    def test_a_table_error_of_any_kind_stops_nothing(self):
        with mock.patch.object(helper, '_rows_cache', None), \
                mock.patch.object(helper, 'read_table',
                                  side_effect=RuntimeError('odd')), \
                mock.patch.object(sys, 'stderr', _BrokenStream()), \
                mock.patch('subprocess.run') as run:
            helper.run_helper('gate-check', ['x'], timeout=1)
        run.assert_called_once_with(['x'], timeout=1)

    def test_an_id_that_cannot_be_looked_up_stops_nothing(self):
        with mock.patch('subprocess.run') as run:
            helper.run_helper(['not', 'hashable'], ['x'])
        run.assert_called_once_with(['x'])


class IdForArgv(unittest.TestCase):
    def test_shapes(self):
        cases = [
            (['bash', '/a/b/router-step.sh', 'inspector'], 'router-step'),
            (['bash', 'plog.sh'], 'plog'),
            (['bash', '-c', 'true'], None),
            (['gh', 'pr', 'view'], None),
            (['bash'], None),
            ([], None),
            (['bash', '/a/.sh'], None),
            (None, None),
        ]
        for argv, expected in cases:
            with self.subTest(argv=argv):
                self.assertEqual(helper.id_for_argv(argv), expected)

    def test_a_group_start_with_no_id_makes_no_lookup(self):
        env = {k: v for k, v in os.environ.items()
               if k != helper.SCRIPT_ROOT_SETTING}
        env[helper.STRICT_NAME] = '1'
        with mock.patch.dict(os.environ, env, clear=True):
            given = {'A': '1'}
            self.assertIs(
                helper.run_helper_group(None, lambda e: e, given), given)


if __name__ == '__main__':
    unittest.main()
