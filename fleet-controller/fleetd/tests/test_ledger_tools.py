"""`python3 -m fleetd.ledger verify|show`, and who imports the ledger.

1. Exit codes: `verify` 0 clean, 3 with one line that names file, line,
   seq and code (a stored copy under `blobs/` that is missing or does
   not hash to its name included), 2 on a usage error; `show` 0 with one JSON line, 1 when
   there is no record to print, 3 when the ledger does not verify (and then no
   decision is printed).
2. Both commands write nothing: the directory listing, every file's
   bytes and every mtime are the same before and after, and no lock file
   is made or taken.
3. One stderr line says the ledger is cooperative.
4. No module outside the four ledger modules (`ledger_format`, `ledger`,
   `content_id`, `decisions`) and their tests imports them, in
   either plugin's Python or shell code. The ledger is a library that
   nothing in production calls yet.

All ids are made up.
"""
import ast
import contextlib
import hashlib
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

    def test_show_prints_a_record_and_does_not_say_it_stands(self):
        # A pin of what docs/decision-ledger.md says of `show`: a policy
        # record is printed, a revoked decision is passed over, and a
        # later "no" for other content changes nothing.
        result = self.ledger.append('policy', dict(
            KEY, content=CONTENT, answer='approve', rule='auto-mode',
            generation=None, position=None))
        self.assertTrue(result.ok, result)
        policy = result.record
        self.request('a' * 32)
        approval = self.decision('a' * 32)
        other = {'files': [{'path': 'x', 'sha256': 'e' * 64, 'size': 1}]}
        elsewhere = dict(content=other, content_id=lf.content_id(
            'TST-1', 'plan-approval', 'plan-v1', other))
        self.request('b' * 32, **elsewhere)
        self.decision('b' * 32, answer='reject',
                      content_id=elsewhere['content_id'])
        done = self.show()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip().encode('ascii'),
                         lf.canonical(approval))
        self.assertTrue(self.ledger.append('revoke', {
            'decision_seq': approval['seq'], 'reason': 'mistake',
            'operator': dict(OPERATOR), 'channel': 'dashboard'}).ok)
        done = self.show()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip().encode('ascii'),
                         lf.canonical(policy))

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


class StoredCopies(unittest.TestCase):
    """`verify` and the stored copies under `blobs/`."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='ledger-blobs-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.root = os.path.join(self.tmp, 'ledger')
        self.ledger = lg.Ledger(self.root, clock=Clock(),
                                log=lambda line: None)
        self.blobs = os.path.join(self.root, lg.BLOBS_DIR)
        os.mkdir(self.blobs)
        self.one = self.copy(b'the plan\n')
        self.two = self.copy(b'')
        self.request(1, [self.one, self.two])

    def copy(self, data):
        name = hashlib.sha256(data).hexdigest()
        Path(self.blobs, name).write_bytes(data)
        return name

    def request(self, n, names, kind='request'):
        fields = dict(KEY, content=CONTENT)
        if kind == 'request':
            fields.update(request=f'{n:032x}', question='approve-plan',
                          options=['approve'], snapshot=None, expires=None,
                          generation=None, plan_id=None, position=None,
                          supersedes=None)
        else:
            fields.update(answer='approve', rule='auto-mode',
                          generation=None, position=None)
        result = self.ledger.append(kind, fields, {lg.BLOBS_KEY: names})
        self.assertTrue(result.ok, (result.code, result.detail))
        return result.record

    def fault(self, code, name, seq=1):
        exit_code, lines, _ = lg.verify(self.root)
        self.assertEqual(exit_code, 3)
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].startswith(
            f'FAULT {code} file=blobs/{name} line=- seq={seq}'), lines[0])

    def test_clean(self):
        exit_code, lines, _ = lg.verify(self.root)
        self.assertEqual(exit_code, 0)
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].startswith('OK '))

    def test_a_missing_copy(self):
        os.unlink(os.path.join(self.blobs, self.one))
        self.fault(lg.BLOB_MISSING, self.one)

    def test_no_blobs_directory(self):
        shutil.rmtree(self.blobs)
        self.fault(lg.BLOB_MISSING, min(self.one, self.two))

    def test_a_blobs_directory_that_is_a_link(self):
        real = os.path.join(self.tmp, 'elsewhere')
        os.rename(self.blobs, real)
        os.symlink(real, self.blobs)
        self.fault(lg.BLOB_MISSING, min(self.one, self.two))

    def test_a_changed_copy(self):
        for change in (b'the plaN\n', b'the plan\n\n', b''):
            with self.subTest(change=change):
                Path(self.blobs, self.one).write_bytes(change)
                self.fault(lg.BLOB_MISMATCH, self.one)

    def test_a_copy_that_is_a_link_a_directory_or_a_fifo(self):
        path = os.path.join(self.blobs, self.one)
        target = os.path.join(self.tmp, 'target')
        Path(target).write_bytes(b'the plan\n')
        for make in (lambda: os.symlink(target, path),
                     lambda: os.mkdir(path), lambda: os.mkfifo(path)):
            os.unlink(path) if not os.path.isdir(path) else os.rmdir(path)
            make()
            with self.subTest(mode=oct(os.lstat(path).st_mode)):
                self.fault(lg.BLOB_MISSING, self.one)

    def test_the_first_record_that_names_a_bad_copy_is_reported(self):
        three = self.copy(b'three')
        self.request(2, [self.one, three])
        self.request(3, [three], kind='policy')
        os.unlink(os.path.join(self.blobs, three))
        self.fault(lg.BLOB_MISSING, three, seq=2)
        os.unlink(os.path.join(self.blobs, self.one))
        self.fault(lg.BLOB_MISSING, self.one, seq=1)

    def test_a_policy_record_s_copies_are_checked(self):
        three = self.copy(b'three')
        self.request(2, [three], kind='policy')
        Path(self.blobs, three).write_bytes(b'four')
        self.fault(lg.BLOB_MISMATCH, three, seq=2)

    def test_an_unused_copy_is_a_warning(self):
        extra = self.copy(b'left by a writer that died')
        Path(self.blobs, '.tmp.1.abc').write_bytes(b'x')
        exit_code, lines, _ = lg.verify(self.root)
        self.assertEqual(exit_code, 0)
        self.assertEqual(sorted(lines[:-1]),
                         sorted([f'WARN blob-unused file=blobs/{extra}',
                                 'WARN blob-unused file=blobs/.tmp.1.abc']))
        self.assertTrue(lines[-1].startswith('OK '))

    def test_many_unused_copies_are_counted_not_listed(self):
        for n in range(lg.UNUSED_BLOB_LINES + 5):
            self.copy(b'unused %d' % n)
        exit_code, lines, _ = lg.verify(self.root)
        self.assertEqual(exit_code, 0)
        warnings = [line for line in lines if line.startswith('WARN ')]
        self.assertEqual(len(warnings), lg.UNUSED_BLOB_LINES + 1)
        self.assertEqual(warnings[-1], 'WARN blob-unused 5 more')

    def test_an_unused_name_that_is_not_plain_text_is_not_printed(self):
        Path(self.blobs, 'a\nFAULT forged').write_bytes(b'x')
        exit_code, lines, _ = lg.verify(self.root)
        self.assertEqual(exit_code, 0)
        self.assertEqual(lines[0], 'WARN blob-unused file=(a name that is '
                         'not plain text)')
        self.assertEqual(len(lines), 2)

    def test_a_list_that_is_not_a_list_of_names_is_a_warning(self):
        bad = [self.request(n, names).get('seq') for n, names in (
            (2, 'not a list'), (3, ['short']), (4, [7]),
            (5, [self.one, 'A' * 64]))]
        exit_code, lines, _ = lg.verify(self.root)
        self.assertEqual(exit_code, 0)
        self.assertEqual(lines[:-1],
                         [f'WARN blob-list-malformed seq={seq}'
                          for seq in bad])

    def test_other_kinds_and_other_ext_keys_name_no_copy(self):
        self.assertTrue(self.ledger.append(
            'void', {'request': f'{1:032x}', 'reason': 'cancelled'},
            {lg.BLOBS_KEY: ['f' * 64]}).ok)
        self.request(2, None)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_a_chain_fault_is_reported_before_a_copy(self):
        os.unlink(os.path.join(self.blobs, self.one))
        file = os.path.join(self.root, lg.FIRST_FILE)
        data = Path(file).read_bytes()
        Path(file).write_bytes(data.replace(b'approve-plan',
                                            b'approve-plaN'))
        line = lg.verify(self.root)[1][0]
        self.assertTrue(line.startswith('FAULT '))
        self.assertNotIn('BLOB_', line)

    def test_verify_writes_nothing(self):
        self.copy(b'unused')
        before = snapshot(self.root, self.root + '.head.json')
        self.assertEqual(lg.verify(self.root)[0], 0)
        os.unlink(os.path.join(self.blobs, self.one))
        before = snapshot(self.root, self.root + '.head.json')
        self.assertEqual(lg.verify(self.root)[0], 3)
        self.assertEqual(snapshot(self.root, self.root + '.head.json'),
                         before)

    def test_the_command_line(self):
        os.unlink(os.path.join(self.blobs, self.two))
        done = subprocess.run(
            [sys.executable, '-m', 'fleetd.ledger', 'verify', '--root',
             self.root],
            cwd=FLEET, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 3)
        self.assertTrue(done.stdout.startswith(
            f'FAULT BLOB_MISSING file=blobs/{self.two} line=- seq=1'))


class NothingImportsTheLedger(unittest.TestCase):
    """Only the allow-listed modules import the ledger (control-recorded-
    facts D10), and with `FLEET_CONTROL_FACTS` off fleetd loads none of
    them: `FlagOffImportsNoLedger` below runs fleetd's entry modules in a
    fresh interpreter and looks at what was loaded."""

    MODULES = ('ledger', 'ledger_format', 'content_id', 'decisions')
    OWN = {'ledger.py', 'ledger_format.py', 'content_id.py', 'decisions.py'}
    # The only production modules that may import a ledger module. Each
    # imports it only on a flag-on path, or is itself never imported with
    # the flag off.
    ALLOWED = {'fleet-controller/fleetd/facts.py',
               'fleet-controller/fleetd/control_hold.py',
               'fleet-controller/fleetd/terminal_decision.py',
               'fleet-controller/fleetd/decision_http.py',
               'fleet-controller/fleetd/risk_versions.py',
               'fleet-controller/fleetd/supervisor.py'}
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

    def test_only_the_allowed_modules_import_it(self):
        hits = []
        count = 0
        for path in self.python_files():
            count += 1
            if str(path.relative_to(REPO)) in self.ALLOWED:
                continue
            for line, name in self.imports_of(path):
                hits.append(f'{path.relative_to(REPO)}:{line} imports {name}')
        self.assertGreater(count, 10)
        self.assertEqual(hits, [])

    def test_a_flag_off_supervisor_cycle_loads_no_ledger_module(self):
        # One whole flag-off cycle (shared-scripts check, detection scan,
        # version check) in a fresh interpreter with a cleaned environment:
        # an allow-listed module that imported a ledger module on a path
        # the flag does not guard would show here.
        fleet = REPO / 'fleet-controller'
        with tempfile.TemporaryDirectory(prefix='ledger-cycle-') as tmp:
            code = (
                'import os, sys\n'
                'sys.path.insert(0, %r)\n'
                'from fleetd import supervisor as s\n'
                'os.makedirs(%r, exist_ok=True)\n'
                'sup = s.Supervisor(state_dir=%r, pidfile=%r, port=0)\n'
                'sup.lib_sync_cycle()\n'
                'sup.run_detection_cycle()\n'
                'sup.version_check_cycle()\n'
                'names = [n for n in sys.modules if n.split(".")[-1] in\n'
                '         ("ledger", "ledger_format", "content_id",\n'
                '          "decisions", "terminal_decision")]\n'
                'print("LOADED=" + ",".join(sorted(names)))\n'
            ) % (str(fleet), os.path.join(tmp, 'state'),
                 os.path.join(tmp, 'state'), os.path.join(tmp, 'fleetd.pid'))
            env = {'PATH': '/usr/bin:/bin', 'HOME': tmp, 'CI': 'true',
                   'FLEET_CONTROL_FACTS': 'false',
                   'TICKET_LIB_SYNC_CHECK': 'off',
                   'FLEET_STARTUP_ENV_CHECK': 'false',
                   'FLEETD_VERSION_CHECK': 'off'}
            done = subprocess.run([sys.executable, '-c', code], cwd=tmp,
                                  env=env, capture_output=True, text=True,
                                  timeout=300)
        self.assertEqual(done.returncode, 0, done.stderr[-2000:])
        loaded = [line for line in done.stdout.splitlines()
                  if line.startswith('LOADED=')]
        self.assertEqual(loaded, ['LOADED='], done.stdout[-2000:])

    def test_the_allowed_modules_are_in_fleetd(self):
        for name in self.ALLOWED:
            self.assertTrue(name.startswith('fleet-controller/fleetd/'))

    def test_no_module_names_it_for_a_late_import(self):
        # A module name in quotes next to an import call, or with its
        # package (`'fleetd.ledger'`). A bare word `'ledger'` is not an
        # import (`control_state` names the kind `ledger`).
        pattern = re.compile(
            r"""(?:import_module|__import__)\(\s*f?['"](?:fleetd\.)?"""
            r"""(?:ledger(?:_format)?|decisions|content_id)['"]"""
            r"""|['"]fleetd\.(?:ledger(?:_format)?|decisions|content_id)"""
            r"""['"]""")
        hits = [str(path.relative_to(REPO)) for path in self.python_files()
                if str(path.relative_to(REPO)) not in self.ALLOWED
                and pattern.search(path.read_text())]
        self.assertEqual(hits, [])

    def test_no_script_runs_it(self):
        pattern = re.compile(
            r'fleetd[./](?:ledger(?:_format)?|content_id|decisions)\b')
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
                     'f.py': 'from fleetd import content_id as cid\n',
                     'g.py': 'from fleetd.decisions import record_decision\n',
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
        allowed = {'ledger.py': {'ledger_format'}, 'ledger_format.py': set(),
                   'content_id.py': {'ledger_format', 'worker_file'},
                   'decisions.py': {'content_id', 'ledger', 'ledger_format'}}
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
