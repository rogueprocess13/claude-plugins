"""fleetd/terminal_decision.py: a person's decision typed at a terminal
(control-recorded-facts task 1.2, design D5).

The checks: three agent names refuse, no terminal refuses, a real
pseudo-terminal passes; the confirmation reads one line from the terminal,
never stdin; the request and decision are written under one lock with
`ext.request_by: terminal`. Not a security boundary: a process that opens
its own pseudo-terminal passes (one Linux user).
"""
import io
import os
import select
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import content_id as cid  # noqa: E402
from fleetd import decisions as dc  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import terminal_decision as td  # noqa: E402

FLEET = Path(__file__).resolve().parent.parent.parent
TICKET = 'TST-1'
MARK = 'zz-marker-value'
SIMPLE = b'# Simple fix - TST-1\n\n## Plan\n\n- [ ] change one line\n'
NOTES = b'# Working Notes - TST-1\n\n## Session Log\n\nnothing\n'


def no_tty():
    raise OSError('no terminal')


class Pty:
    """A pseudo-terminal pair: the opener hands out a copy of the slave
    end, the test types into the master end."""

    def __init__(self, test):
        self.master, self.slave = os.openpty()
        test.addCleanup(os.close, self.master)
        test.addCleanup(os.close, self.slave)

    def opener(self):
        return os.dup(self.slave)

    def type(self, text):
        os.write(self.master, text.encode())

    def shown(self, text, limit=10):
        """What the master end gives, read until `text` is there or `limit`
        seconds are over: the kernel hands it on a moment after the write."""
        got, until = b'', time.monotonic() + limit
        while text.encode() not in got:
            left = until - time.monotonic()
            if left <= 0 or not select.select([self.master], [], [], left)[0]:
                break
            got += os.read(self.master, 65536)
        return got.decode('utf-8', 'replace')


class Checks(unittest.TestCase):

    def test_each_agent_name_refuses_and_is_named_without_its_value(self):
        pty = Pty(self)
        for name in td.AGENT_NAMES:
            problem = td.terminal_check({name: MARK}, pty.opener)
            self.assertIsNotNone(problem, name)
            self.assertIn(name, problem)
            self.assertNotIn(MARK, problem)

    def test_an_empty_agent_name_does_not_refuse(self):
        pty = Pty(self)
        env = {name: '' for name in td.AGENT_NAMES}
        self.assertIsNone(td.terminal_check(env, pty.opener))

    def test_no_terminal_refuses(self):
        self.assertIn('no terminal', td.terminal_check({}, no_tty))

    def test_a_file_that_is_not_a_terminal_refuses(self):
        with tempfile.TemporaryFile() as handle:
            opener = lambda: os.dup(handle.fileno())  # noqa: E731
            self.assertFalse(td.terminal_present(opener))

    def test_a_real_terminal_passes(self):
        self.assertIsNone(td.terminal_check({}, Pty(self).opener))

    def test_no_controlling_terminal_in_a_new_session(self):
        code = ('import sys; sys.path.insert(0, %r)\n'
                'from fleetd import terminal_decision as td\n'
                'print(td.terminal_present())\n' % str(FLEET))
        done = subprocess.run([sys.executable, '-c', code],
                              capture_output=True, text=True, timeout=60,
                              start_new_session=True,
                              env={'PATH': '/usr/bin:/bin'})
        self.assertEqual(done.stdout.strip(), 'False', done.stderr)

    def test_authorise_is_the_terminal_operator_on_the_terminal_channel(self):
        pty = Pty(self)
        check = td.authorise({}, pty.opener)
        self.assertTrue(check(td.OPERATOR, td.CHANNEL, 'plan-approval', TICKET))
        self.assertFalse(check({'id': 'U1', 'team': 'T1'}, td.CHANNEL,
                               'plan-approval', TICKET))
        self.assertFalse(check(td.OPERATOR, 'dashboard', 'plan-approval',
                               TICKET))
        refused = td.authorise({'FLEET_GENERATION': '3'}, pty.opener)
        self.assertFalse(refused(td.OPERATOR, td.CHANNEL, 'plan-approval',
                                 TICKET))


class Confirm(unittest.TestCase):

    def test_the_right_answer_confirms(self):
        pty = Pty(self)
        pty.type('  TST-1 \n')
        self.assertEqual(td.confirm('TST-1', ['line one'], pty.opener),
                         td.CONFIRMED)
        shown = pty.shown('Type TST-1 to confirm')
        self.assertIn('line one', shown)
        self.assertIn('Type TST-1 to confirm', shown)

    def test_another_answer_does_not(self):
        for answer in ('TST-2\n', 'tst-1\n', '\n', 'TST-1TST-1\n',
                       'TST- 1\n', 'T ST-1\n', 'TST-\t1\n'):
            pty = Pty(self)
            pty.type(answer)
            self.assertEqual(td.confirm('TST-1', [], pty.opener),
                             td.NOT_CONFIRMED, answer)

    def test_no_terminal(self):
        self.assertEqual(td.confirm('TST-1', [], no_tty), td.NO_TERMINAL)

    def test_an_empty_expected_answer_never_confirms(self):
        pty = Pty(self)
        pty.type('\n')
        self.assertEqual(td.confirm('', [], pty.opener), td.NOT_CONFIRMED)

    def test_stdin_is_never_read(self):
        text = (FLEET / 'fleetd' / 'terminal_decision.py').read_text()
        self.assertNotIn('sys.stdin', text)
        self.assertNotIn('input(', text)


class Decide(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='terminal-decision-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.root = os.path.join(self.tmp, 'ledger')
        self.ticket_dir = os.path.join(self.tmp, 'TST-1--work')
        os.mkdir(self.ticket_dir)
        Path(self.ticket_dir, 'simple-fix.md').write_bytes(SIMPLE)
        Path(self.ticket_dir, 'notes.md').write_bytes(NOTES)
        self.ledger = lg.Ledger(self.root, log=lambda line: None)
        self.pty = Pty(self)

    def compute(self):
        sources = cid.PlanSources(self.ticket_dir, cid.PLAN_SIMPLE)
        return lambda: cid.compute(TICKET, 'plan-approval', 'plan-v1',
                                   sources)

    def decide(self, environ=None, opener=None):
        return td.decide(self.ledger, TICKET, 'plan-approval', self.compute(),
                         td.PLAN_QUESTION, td.PLAN_OPTIONS, 'approve',
                         environ={} if environ is None else environ,
                         opener=opener or self.pty.opener)

    def test_a_person_s_decision_is_recorded(self):
        made = self.decide()
        self.assertTrue(made.ok, (made.code, made.detail))
        self.assertEqual(made.record['channel'], 'terminal')
        self.assertEqual(made.record['operator'], td.OPERATOR)
        self.assertEqual(made.record['ext']['request_by'], 'terminal')
        self.assertEqual(made.request['question'], td.PLAN_QUESTION)
        found = dc.find_decision(self.ledger, TICKET, 'plan-approval',
                                 'plan-v1', made.record['content_id'],
                                 'approve')
        self.assertTrue(found.ok, (found.code, found.detail))

    def test_an_agent_or_no_terminal_writes_nothing(self):
        before = len(lg.open_reader(self.root).records)
        for environ, opener in (({'CLAUDE_CODE_SESSION_ID': MARK}, None),
                                ({}, no_tty)):
            made = self.decide(environ, opener)
            self.assertEqual(made.code, dc.NOT_AUTHORISED)
        self.assertEqual(len(lg.open_reader(self.root).records), before)


class Cli(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='terminal-cli-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.ticket_dir = os.path.join(self.tmp, 'TST-1--work')
        os.mkdir(self.ticket_dir)
        Path(self.ticket_dir, 'simple-fix.md').write_bytes(SIMPLE)
        Path(self.ticket_dir, 'notes.md').write_bytes(NOTES)

    def args(self, root, extra=()):
        return ['plan-approval', '--ticket', TICKET, '--root', root,
                '--ticket-dir', self.ticket_dir, '--plan', 'simple-fix',
                *extra]

    def run_main(self, root, environ, opener, extra=()):
        out = io.StringIO()
        err = io.StringIO()
        saved = dict(os.environ)
        try:
            os.environ.clear()
            os.environ.update(environ)
            real = td._open_tty
            td._open_tty = opener
            try:
                with redirect_stderr(err):
                    code = td.main(self.args(root, extra), out)
            finally:
                td._open_tty = real
        finally:
            os.environ.clear()
            os.environ.update(saved)
        return code, out.getvalue(), err.getvalue()

    def test_no_ledger_directory_is_silent(self):
        code, out, err = self.run_main(os.path.join(self.tmp, 'absent'), {},
                                       Pty(self).opener)
        self.assertEqual((code, out, err), (0, '', ''))
        self.assertFalse(os.path.exists(os.path.join(self.tmp, 'absent')))

    def test_no_ledger_directory_is_silent_even_for_an_agent(self):
        # Checked before the terminal: with the flag off approve.sh's call
        # is a no-op whoever runs it.
        for environ, opener in (({'FLEET_WORKER_PID': MARK}, Pty(self).opener),
                                ({}, no_tty)):
            code, out, err = self.run_main(
                os.path.join(self.tmp, 'absent'), environ, opener)
            self.assertEqual((code, out, err), (0, '', ''))

    def test_a_root_that_is_a_link_fails_out_loud(self):
        real = os.path.join(self.tmp, 'real')
        os.mkdir(real)
        link = os.path.join(self.tmp, 'link')
        os.symlink(real, link)
        code, out, _ = self.run_main(link, {}, Pty(self).opener)
        self.assertEqual(code, 1)
        self.assertEqual(
            out, 'TERMINAL_DECISION=failed\nCODE=LEDGER_ROOT_REFUSED\n')
        self.assertEqual(os.listdir(real), [])

    def test_a_root_that_is_a_file_fails_out_loud(self):
        path = os.path.join(self.tmp, 'file')
        Path(path).write_text('x')
        code, out, _ = self.run_main(path, {}, Pty(self).opener)
        self.assertEqual(code, 1)
        self.assertIn('LEDGER_ROOT_REFUSED', out)

    def test_a_ledger_directory_records(self):
        root = os.path.join(self.tmp, 'ledger')
        os.mkdir(root)
        code, out, _ = self.run_main(root, {}, Pty(self).opener)
        self.assertEqual(code, 0, out)
        self.assertTrue(out.startswith('TERMINAL_DECISION=recorded\n'), out)
        self.assertIn('CONTENT_ID=', out)

    def test_an_agent_context_refuses_with_exit_4(self):
        root = os.path.join(self.tmp, 'ledger')
        os.mkdir(root)
        code, out, err = self.run_main(root, {'FLEET_WORKER_PID': MARK},
                                       Pty(self).opener)
        self.assertEqual((code, out), (td.NO_TERMINAL, ''))
        self.assertIn('FLEET_WORKER_PID', err)
        self.assertNotIn(MARK, err)

    def test_usage_is_exit_2(self):
        self.assertEqual(td.main(['plan-approval'], io.StringIO()), 2)
        self.assertEqual(td.main(['plan-id'], io.StringIO()), 2)

    def _plan_id(self):
        out = io.StringIO()
        code = td.main(['plan-id', '--ticket', TICKET, '--ticket-dir',
                        self.ticket_dir, '--plan', 'simple-fix'], out)
        return code, out.getvalue()

    def test_plan_id_prints_the_id_plan_approval_records(self):
        code, out = self._plan_id()
        self.assertEqual(code, 0)
        self.assertRegex(out, r'^CONTENT_ID=\S+\n$')
        expect = out.split('=', 1)[1].strip()
        root = os.path.join(self.tmp, 'ledger')
        os.mkdir(root)
        code, out, _ = self.run_main(root, {}, Pty(self).opener,
                                     ('--expect-content-id', expect))
        self.assertEqual(code, 0, out)
        self.assertIn(f'CONTENT_ID={expect}\n', out)

    def test_plan_id_without_a_plan_fails(self):
        os.remove(os.path.join(self.ticket_dir, 'simple-fix.md'))
        code, out = self._plan_id()
        self.assertEqual(code, 1)
        self.assertIn('TERMINAL_DECISION=failed\n', out)

    def test_a_plan_changed_since_it_was_shown_records_nothing(self):
        """S4: the decision is bound to the plan approve.sh showed."""
        _code, out = self._plan_id()
        shown = out.split('=', 1)[1].strip()
        Path(self.ticket_dir, 'simple-fix.md').write_bytes(
            SIMPLE + b'\nchanged after the prompt\n')
        root = os.path.join(self.tmp, 'ledger')
        os.mkdir(root)
        code, out, _ = self.run_main(root, {}, Pty(self).opener,
                                     ('--expect-content-id', shown))
        self.assertEqual((code, out),
                         (1, 'TERMINAL_DECISION=failed\nCODE=PLAN_CHANGED\n'))
        found = lg.scan(root)
        self.assertEqual([r for r in found.records
                          if r.get('kind') in ('request', 'decision')], [])


if __name__ == '__main__':
    unittest.main()
