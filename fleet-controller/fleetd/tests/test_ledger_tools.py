"""`python3 -m fleetd.ledger verify|show`, and who imports the ledger.

1. Exit codes: `verify` 0 clean, 3 with one line that names file, line,
   seq and code, 2 on a usage error; `show` 0 with one JSON line, 1 when
   there is no decision, 3 when the ledger does not verify (and then no
   decision is printed).
2. Both commands write nothing: the directory listing, every file's
   bytes and every mtime are the same before and after, and no lock file
   is made or taken.
3. One stderr line says the ledger is cooperative.
4. No module outside the ledger modules and their tests imports them, in
   either plugin's Python or shell code. The ledger is a library that
   nothing in production calls yet.

All ids are made up.
"""
import ast
import contextlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

FLEET = Path(__file__).resolve().parent.parent.parent
REPO = FLEET.parent
sys.path.insert(0, str(FLEET))

from fleetd import ledger as lg  # noqa: E402
from fleetd import ledger_format as lf  # noqa: E402

START = 1796724000
CONTENT = {'files': []}
KEY = {'ticket': 'TST-1', 'type': 'plan-approval', 'scheme': 'plan-v1',
       'content_id': lf.content_id('TST-1', 'plan-approval', 'plan-v1',
                                   CONTENT)}
OPERATOR = {'id': 'U0EXAMPLE', 'team': 'T0EXAMPLE'}


class Clock:
    def __init__(self):
        self.now = START

    def __call__(self):
        self.now += 1
        return self.now


def snapshot(*paths):
    """Name, type, bytes and mtime of everything under the paths."""
    seen = {}
    for top in paths:
        if not os.path.lexists(top):
            seen[top] = None
            continue
        if os.path.isdir(top):
            for folder, _, files in os.walk(top):
                seen[folder] = ('dir', os.stat(folder).st_mtime_ns)
                for name in files:
                    path = os.path.join(folder, name)
                    seen[path] = (Path(path).read_bytes(),
                                  os.stat(path).st_mtime_ns)
        else:
            seen[top] = (Path(top).read_bytes(), os.stat(top).st_mtime_ns)
    return seen


class Tools(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='ledger-tools-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.root = os.path.join(self.tmp, 'ledger')
        self.file = os.path.join(self.root, lg.FIRST_FILE)
        self.head = self.root + '.head.json'
        self.ledger = lg.Ledger(self.root, clock=Clock(),
                                log=lambda message: None)

    def request(self, rid, **changes):
        fields = dict(KEY, request=rid, content=CONTENT,
                      question='approve-plan', options=['approve', 'reject'],
                      snapshot={'sha256': 'd' * 64, 'size': 10},
                      expires=lf.format_ts(START + 3600), generation=1,
                      plan_id=None, position=None, supersedes=None)
        fields.update(changes)
        result = self.ledger.append('request', fields)
        self.assertTrue(result.ok, result)

    def decision(self, rid, answer='approve', **changes):
        fields = dict(KEY, request=rid, answer=answer, operator=OPERATOR,
                      channel='dashboard', client_ref=None,
                      snapshot_sha256='d' * 64)
        fields.update(changes)
        result = self.ledger.append('decision', fields)
        self.assertTrue(result.ok, result)
        return result.record

    def run_tool(self, *args, cwd=FLEET, module=True):
        command = ([sys.executable, '-m', 'fleetd.ledger'] if module else
                   [sys.executable, str(FLEET / 'fleetd' / 'ledger.py')])
        return subprocess.run(command + list(args), cwd=cwd,
                              capture_output=True, text=True, timeout=60)

    def show(self, **changes):
        key = dict(KEY, **changes)
        return self.run_tool('show', '--root', self.root,
                             '--ticket', key['ticket'], '--type', key['type'],
                             '--scheme', key['scheme'],
                             '--content-id', key['content_id'])

    def break_chain(self):
        lines = Path(self.file).read_bytes().split(b'\n')[:-1]
        del lines[1]
        Path(self.file).write_bytes(b''.join(x + b'\n' for x in lines))

    # ── verify ──

    def test_verify_a_clean_ledger(self):
        self.request('a' * 32)
        self.decision('a' * 32)
        done = self.run_tool('verify', '--root', self.root)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(
            done.stdout.strip(),
            f'OK ledger={self.ledger.ledger_id} records=3 head_seq=2')
        self.assertEqual(done.stderr.strip(), lg.COOPERATIVE_WARNING)

    def test_verify_names_the_bad_record(self):
        self.request('a' * 32)
        self.decision('a' * 32)
        self.break_chain()
        done = self.run_tool('verify', '--root', self.root)
        self.assertEqual(done.returncode, 3)
        [line] = done.stdout.strip().splitlines()
        self.assertRegex(
            line, rf'^FAULT SEQ_GAP file={lg.FIRST_FILE} line=2 seq=2 ')
        self.assertEqual(done.stderr.strip(), lg.COOPERATIVE_WARNING)

    def test_verify_a_torn_tail_and_a_cut_tail(self):
        self.request('a' * 32)
        whole = Path(self.file).read_bytes()
        Path(self.file).write_bytes(whole + b'{"v":1,"seq":2')
        done = self.run_tool('verify', '--root', self.root)
        self.assertEqual(done.returncode, 3)
        self.assertRegex(done.stdout, r'^FAULT TORN_TAIL file=\S+ line=3 '
                                      r'seq=2 ')
        Path(self.file).write_bytes(whole.split(b'\n')[0] + b'\n')
        done = self.run_tool('verify', '--root', self.root)
        self.assertEqual(done.returncode, 3)
        self.assertRegex(done.stdout,
                         r'^FAULT LEDGER_BEHIND_HEAD file=- line=- seq=- ')

    def test_verify_with_no_ledger(self):
        missing = os.path.join(self.tmp, 'nothing-here')
        done = self.run_tool('verify', '--root', missing)
        self.assertEqual(done.returncode, 3)
        self.assertTrue(done.stdout.startswith('FAULT NO_LEDGER '))
        self.assertEqual(done.stderr, '')
        self.assertFalse(os.path.exists(missing))

    def test_usage_errors_exit_2(self):
        for args in ((), ('verify',), ('show', '--root', self.root),
                     ('repair', '--root', self.root),
                     ('anchor', '--root', self.root)):
            with self.subTest(args=args):
                self.assertEqual(self.run_tool(*args).returncode, 2)

    def test_the_file_can_be_run_as_a_script_from_anywhere(self):
        done = self.run_tool('verify', '--root', self.root, cwd=self.tmp,
                             module=False)
        self.assertEqual(done.returncode, 0, done.stderr)

    # ── show ──

    def test_show_prints_the_latest_matching_decision(self):
        self.request('a' * 32)
        self.decision('a' * 32, answer='approve')
        self.request('b' * 32)
        latest = self.decision('b' * 32, answer='reject')
        done = self.show()
        self.assertEqual(done.returncode, 0, done.stderr)
        [line] = done.stdout.splitlines()
        self.assertEqual(line.encode('ascii'), lf.canonical(latest))
        self.assertEqual(json.loads(line)['answer'], 'reject')
        self.assertEqual(done.stderr.strip(), lg.COOPERATIVE_WARNING)

    def test_show_exits_1_when_nothing_matches(self):
        self.request('a' * 32)
        self.decision('a' * 32)
        for change in ({'ticket': 'TST-2'}, {'type': 'merge'},
                       {'scheme': 'plan-v2'}, {'content_id': 'e' * 64}):
            with self.subTest(change=change):
                done = self.show(**change)
                self.assertEqual(done.returncode, 1)
                self.assertEqual(done.stdout, '')

    def test_show_does_not_count_a_request_as_a_decision(self):
        self.request('a' * 32)
        self.assertEqual(self.show().returncode, 1)

    def test_show_prints_no_decision_when_the_chain_is_broken(self):
        self.request('a' * 32)
        self.decision('a' * 32)
        self.break_chain()
        done = self.show()
        self.assertEqual(done.returncode, 3)
        self.assertEqual(done.stdout, '')
        self.assertIn('FAULT SEQ_GAP ', done.stderr)

    def test_show_answers_up_to_the_head_only(self):
        self.request('a' * 32)
        head_before = Path(self.head).read_bytes()
        self.decision('a' * 32)
        Path(self.head).write_bytes(head_before)
        done = self.show()
        self.assertEqual(done.returncode, 1)
        self.assertEqual(done.stdout, '')

    # ── nothing is written ──

    def test_neither_command_writes_anything(self):
        self.request('a' * 32)
        self.decision('a' * 32)
        os.unlink(os.path.join(self.root, lg.LOCK_NAME))
        cases = {'clean': lambda: None, 'broken': self.break_chain}
        for name, prepare in cases.items():
            with self.subTest(state=name):
                prepare()
                before = snapshot(self.root, self.head, self.head + '.tmp')
                names = sorted(os.listdir(self.tmp))
                self.run_tool('verify', '--root', self.root)
                self.show()
                self.assertEqual(
                    snapshot(self.root, self.head, self.head + '.tmp'),
                    before)
                self.assertEqual(sorted(os.listdir(self.tmp)), names)
                self.assertFalse(os.path.exists(
                    os.path.join(self.root, lg.LOCK_NAME)))

    def test_a_lost_head_write_is_reported_and_not_healed_by_a_reader(self):
        self.request('a' * 32)
        head_before = Path(self.head).read_bytes()
        self.decision('a' * 32)
        Path(self.head).write_bytes(head_before)
        done = self.run_tool('verify', '--root', self.root)
        self.assertEqual(done.returncode, 0)
        self.assertIn('NOTE ahead-of-head count=1', done.stdout)
        self.assertEqual(Path(self.head).read_bytes(), head_before)


    # ── failures are exit 3, never "no decision" ──

    def test_a_huge_file_is_exit_3_with_no_traceback(self):
        self.request('a' * 32)
        self.decision('a' * 32)
        os.truncate(self.file, 0)
        os.truncate(self.file, 6 * 1024 ** 3)  # sparse: no disk is used
        for done in (self.run_tool('verify', '--root', self.root),
                     self.show()):
            self.assertEqual(done.returncode, 3, done.stderr)
            self.assertNotIn('Traceback', done.stderr)
            self.assertIn('FAULT RECORD_TOO_LARGE ',
                          done.stdout + done.stderr)

    def test_an_error_nobody_expected_is_exit_3_and_one_line(self):
        self.request('a' * 32)
        self.decision('a' * 32)
        key = [f'--{name}={value}' for name, value in (
            ('ticket', KEY['ticket']), ('type', KEY['type']),
            ('scheme', KEY['scheme']), ('content-id', KEY['content_id']))]
        for argv, target in ((['verify', '--root', self.root], 'verify'),
                             (['show', '--root', self.root] + key, 'show')):
            for error in (RuntimeError('secret detail'), MemoryError(),
                          KeyError('x')):
                with self.subTest(command=target, error=type(error).__name__):
                    out, err = io.StringIO(), io.StringIO()
                    with mock.patch.object(lg, target, side_effect=error), \
                            contextlib.redirect_stdout(out), \
                            contextlib.redirect_stderr(err):
                        code = lg.main(argv)
                    self.assertEqual(code, 3)
                    self.assertEqual(out.getvalue(), '')
                    self.assertEqual(err.getvalue().count('\n'), 1)
                    self.assertIn(f'unexpected {type(error).__name__}',
                                  err.getvalue())
                    self.assertNotIn('secret detail', err.getvalue())

    def test_verify_reports_a_lock_file_no_writer_could_use(self):
        self.request('a' * 32)
        lock = os.path.join(self.root, lg.LOCK_NAME)
        os.unlink(lock)
        os.symlink(os.path.join(self.tmp, 'elsewhere'), lock)
        done = self.run_tool('verify', '--root', self.root)
        self.assertEqual(done.returncode, 3)
        self.assertRegex(done.stdout,
                         r'^FAULT LEDGER_LOCK_UNUSABLE file=\.lock ')
        self.assertFalse(os.path.exists(os.path.join(self.tmp, 'elsewhere')))
        # `show` reads without the lock and still answers.
        self.assertEqual(self.show().returncode, 1)

    def test_a_head_of_another_version(self):
        self.request('a' * 32)
        head = lf.parse_head(Path(self.head).read_bytes())
        Path(self.head).write_bytes(lf.canonical(dict(head, v=2)))
        done = self.run_tool('verify', '--root', self.root)
        self.assertEqual(done.returncode, 3)
        self.assertTrue(done.stdout.startswith(
            'FAULT HEAD_UNKNOWN_VERSION '))
        self.assertEqual(self.show().returncode, 3)


class NothingImportsTheLedger(unittest.TestCase):
    """The ledger is a library with no production caller yet."""

    MODULES = ('ledger', 'ledger_format')
    OWN = {'ledger.py', 'ledger_format.py'}
    PLUGINS = ('fleet-controller', 'ticket-auto-pipeline', 'ticket-planner',
               'grill-me')

    def python_files(self):
        for plugin in self.PLUGINS:
            for path in (REPO / plugin).rglob('*.py'):
                if 'tests' in path.parts or path.name in self.OWN:
                    continue
                yield path
        for path in (REPO / 'scripts').rglob('*.py'):
            if 'tests' not in path.parts:
                yield path

    def imports_of(self, path):
        found = []
        tree = ast.parse(path.read_text(), filename=str(path))
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                names = [alias.name for alias in node.names]
            elif isinstance(node, ast.ImportFrom):
                names = [node.module or ''] + [
                    f"{node.module or ''}.{alias.name}"
                    for alias in node.names]
            else:
                continue
            for name in names:
                if name.split('.')[-1] in self.MODULES:
                    found.append((node.lineno, name))
        return found

    def test_no_python_module_imports_it(self):
        hits = []
        count = 0
        for path in self.python_files():
            count += 1
            for line, name in self.imports_of(path):
                hits.append(f'{path.relative_to(REPO)}:{line} imports {name}')
        self.assertGreater(count, 10)
        self.assertEqual(hits, [])

    def test_no_module_names_it_for_a_late_import(self):
        pattern = re.compile(r'''['"](?:fleetd\.)?ledger(?:_format)?['"]''')
        hits = [str(path.relative_to(REPO)) for path in self.python_files()
                if pattern.search(path.read_text())]
        self.assertEqual(hits, [])

    def test_no_script_runs_it(self):
        pattern = re.compile(r'fleetd[./]ledger(?:_format)?\b')
        hits = []
        for plugin in self.PLUGINS:
            for path in (REPO / plugin).rglob('*'):
                if (path.suffix not in ('.sh', '.service', '.json')
                        or 'tests' in path.parts or not path.is_file()):
                    continue
                if pattern.search(path.read_text(errors='replace')):
                    hits.append(str(path.relative_to(REPO)))
        self.assertEqual(hits, [])

    def test_the_scan_sees_an_import_when_there_is_one(self):
        with tempfile.TemporaryDirectory() as tmp:
            cases = {'a.py': 'from fleetd import ledger\n',
                     'b.py': 'import fleetd.ledger_format as lf\n',
                     'c.py': 'from . import ledger as lg\n',
                     'd.py': 'from fleetd.ledger import Ledger\n'}
            for name, text in cases.items():
                path = Path(tmp, name)
                path.write_text(text)
                self.assertTrue(self.imports_of(path), name)
            clean = Path(tmp, 'e.py')
            clean.write_text('from fleetd import store\nledger = 1\n')
            self.assertEqual(self.imports_of(clean), [])

    def test_the_ledger_modules_import_nothing_of_fleetd(self):
        allowed = {'ledger.py': {'ledger_format'}, 'ledger_format.py': set()}
        siblings = {p.stem for p in (FLEET / 'fleetd').glob('*.py')}
        for name, may in allowed.items():
            tree = ast.parse((FLEET / 'fleetd' / name).read_text())
            used = set()
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    used |= {a.name.split('.')[-1] for a in node.names}
                elif isinstance(node, ast.ImportFrom):
                    used |= {a.name for a in node.names}
                    used.add((node.module or '').split('.')[-1])
            self.assertEqual((used & siblings) - may, set(), name)

    def test_the_ledger_modules_read_no_setting_and_start_no_process(self):
        for name in self.OWN:
            text = (FLEET / 'fleetd' / name).read_text()
            self.assertNotIn('os.environ', text, name)
            self.assertNotIn('getenv', text, name)
            self.assertNotIn('subprocess', text, name)


if __name__ == '__main__':
    unittest.main()
