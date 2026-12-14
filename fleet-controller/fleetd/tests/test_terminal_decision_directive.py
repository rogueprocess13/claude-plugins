"""`terminal_decision.py directive-change` and `bin/fleet-directive-
confirm.sh`: a person confirms or rejects an epic's Branch Directive change
(control-recorded-facts slice 6b-C, plan-6b 3.5).

The checks run in order: the terminal check first (F10: an agent name or no
terminal refuses with exit 4 and nothing is read or written), the ledger
directory, the epic's change episode by fleetd's own rule, what is shown,
the typed token, then the request and decision under one lock, bound to the
episode shown. Exit codes 0, 1 (with a CODE), 2, 3, 4, 6.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_terminal_decision_directive.py -v
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_hold as hm  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import terminal_decision as td  # noqa: E402
from fleetd.tests.test_directive_release import _Release, person  # noqa: E402
from fleetd.tests.test_facts import TID as RTID  # noqa: E402
from fleetd.tests.test_facts_directive_hold import EPIC  # noqa: E402
from fleetd.tests.test_terminal_decision import MARK, no_tty  # noqa: E402

FLEET = Path(__file__).resolve().parent.parent.parent
SCRIPT = FLEET / 'bin' / 'fleet-directive-confirm.sh'


def _count(root):
    reader = lg.open_reader(str(root))
    return len(reader.records)


class Refusal(_Release):

    def test_f10_each_name_and_no_terminal_refuse(self):
        before = _count(self.env.ledger_dir)
        for name in td.AGENT_NAMES:
            with self.subTest(name=name):
                code, out, err = self.person(environ={name: MARK})
                self.assertEqual((code, out), (td.NO_TERMINAL, ''))
                self.assertIn(name, err)
                self.assertNotIn(MARK, err)
        with mock.patch.object(td, '_open_tty', no_tty):
            # The person() helper patches the opener; call main directly.
            import io
            env = {k: v for k, v in os.environ.items()
                   if k not in td.AGENT_NAMES}
            out = io.StringIO()
            with mock.patch.dict(os.environ, env, clear=True), \
                    mock.patch('sys.stderr', io.StringIO()):
                code = td.main(['directive-change', '--epic', EPIC, '--root',
                                str(self.env.ledger_dir)], out)
            self.assertEqual((code, out.getvalue()), (td.NO_TERMINAL, ''))
        self.assertEqual(_count(self.env.ledger_dir), before)
        self.step()
        self.assertTrue(self.held())

    def test_the_terminal_check_comes_before_any_read(self):
        # No ledger at all: still exit 4, not NO_LEDGER.
        with tempfile.TemporaryDirectory() as tmp:
            code, out, _ = person(self, os.path.join(tmp, 'absent'),
                                  token='x',
                                  environ={'FLEET_WORKER_PID': MARK})
        self.assertEqual((code, out), (td.NO_TERMINAL, ''))


class Codes(_Release):

    def test_0_recorded_and_bound_to_the_episode(self):
        episode, sha = self.rec.directive_pending_of(EPIC)
        code, out, err = self.person()
        self.assertEqual(code, 0, out)
        self.assertIn('TERMINAL_DECISION=recorded\n', out)
        self.assertIn('ANSWER=confirm\n', out)
        self.assertIn(f'EPISODE={episode}\n', out)
        # No live fleetd switch file here.
        self.assertIn('nothing is released until it runs', err)
        reader = lg.open_reader(str(self.env.ledger_dir))
        request, decision = [r for r in reader.records
                             if r['kind'] in ('request', 'decision')][-2:]
        self.assertEqual(request['ticket'], EPIC)
        self.assertEqual(request['type'], f.DIRECTIVE_REQUEST_TYPE)
        self.assertEqual(request['content']['directive_sha256'], sha)
        self.assertEqual(decision['answer'], 'confirm')
        self.assertEqual(decision['channel'], 'terminal')
        self.assertEqual(decision['ext']['episode'], episode)

    def test_the_reject_uses_the_same_token(self):
        code, out, _ = self.person(reject=True)
        self.assertEqual(code, 0, out)
        self.assertIn('ANSWER=reject\n', out)

    def test_6_another_answer_records_nothing(self):
        before = _count(self.env.ledger_dir)
        code, out, _ = self.person(token='nope')
        self.assertEqual(code, td.NOT_CONFIRMED)
        self.assertIn('CODE=NOT_CONFIRMED', out)
        self.assertEqual(_count(self.env.ledger_dir), before)

    def test_3_nothing_pending(self):
        self.answer(RTID, _put_back())
        self.reap(gen=3)
        code, out, err = self.person(token='x')
        self.assertEqual(code, td.NOTHING_PENDING)
        self.assertIn('TERMINAL_DECISION=none', out)
        self.assertIn('nothing to confirm', err)
        code, _out, _err = self.person(epic='E-77', token='x')
        self.assertEqual(code, td.NOTHING_PENDING)

    def test_1_episode_not_recorded(self):
        # fleetd holds a child for the epic, but the note that opened the
        # episode is not in the ledger (here: another epic's hold file row).
        state = Path(self.env.root) / 'person-state'
        state.mkdir()
        path = td.control_path('control-hold', {'FLEET_STATE_DIR':
                                                str(state)})
        holds = hm.ControlHolds(str(state), now=self.env.clock, path=path)
        holds.record('WIL-55', hm.DIRECTIVE_CHANGED, hm.evidence_directive(
            'E-77', f.DIRECTIVE_EPISODE_UNRECORDED, 'a' * 64))
        code, out, err = self.person(epic='E-77', token='x',
                                     state_dir=state)
        self.assertEqual(code, 1)
        self.assertIn('CODE=EPISODE_NOT_RECORDED', out)
        self.assertIn('try again in a minute', err)

    def test_1_the_change_moved_since_it_was_shown(self):
        real = td._directive_pending
        calls = []

        def moved(root, epic):
            reader, entry, pending = real(root, epic)
            calls.append(1)
            if len(calls) > 1 and pending is not None:
                pending = dict(pending, episode_seq=pending['episode_seq']
                               + 1000)
            return reader, entry, pending

        before = _count(self.env.ledger_dir)
        with mock.patch.object(td, '_directive_pending', moved):
            code, out, _ = self.person()
        self.assertEqual(code, 1)
        self.assertIn('CODE=DIRECTIVE_CHANGED_AGAIN', out)
        self.assertEqual(_count(self.env.ledger_dir), before)

    def test_1_no_ledger_and_a_refused_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, out, err = person(self, os.path.join(tmp, 'absent'),
                                    token='x')
            self.assertEqual(code, 1)
            self.assertEqual(out, 'TERMINAL_DECISION=failed\nCODE=NO_LEDGER\n')
            self.assertEqual(len(err.strip().splitlines()), 1)
            self.assertFalse(os.path.exists(os.path.join(tmp, 'absent')))
            os.symlink(str(self.env.ledger_dir), os.path.join(tmp, 'link'))
            code, out, _ = person(self, os.path.join(tmp, 'link'), token='x')
            self.assertEqual(code, 1)
            self.assertIn('CODE=LEDGER_ROOT_REFUSED', out)
            Path(tmp, 'file').write_text('x')
            code, out, _ = person(self, os.path.join(tmp, 'file'), token='x')
            self.assertIn('CODE=LEDGER_ROOT_REFUSED', out)

    def test_1_a_faulted_ledger(self):
        with mock.patch.object(td.lg, 'open_reader') as opened:
            opened.return_value = mock.Mock(fault='LEDGER_CHAIN_BROKEN',
                                            records=[])
            code, out, err = self.person(token='x')
        self.assertEqual(code, 1)
        self.assertIn('CODE=LEDGER_UNAVAILABLE', out)
        self.assertIn('repair the ledger', err)

    def test_2_usage(self):
        import io
        self.assertEqual(td.main(['directive-change'], io.StringIO()), 2)
        with mock.patch('sys.stderr', io.StringIO()):
            self.assertEqual(td.main(['directive-change', '--epic',
                                      'not an id'], io.StringIO()), 2)


class Shown(_Release):

    def test_what_the_person_sees(self):
        state = Path(self.env.root) / 'person-state'
        state.mkdir()
        path = td.control_path('control-hold', {'FLEET_STATE_DIR':
                                                str(state)})
        holds = hm.ControlHolds(str(state), now=self.env.clock, path=path)
        episode, sha = self.rec.directive_pending_of(EPIC)
        holds.record(RTID, hm.DIRECTIVE_CHANGED,
                     hm.evidence_directive(EPIC, episode, sha))
        shown = []

        def capture(expected, lines, opener=None):
            shown.extend(lines)
            shown.append(expected)
            return td.NOT_CONFIRMED
        with mock.patch.object(td, 'confirm', capture):
            code, _out, _err = self.person(token='x', state_dir=state)
        self.assertEqual(code, td.NOT_CONFIRMED)
        text = '\n'.join(shown)
        self.assertIn(f'Epic {EPIC}', text)
        self.assertIn(f'Change episode {episode}', text)
        self.assertIn('Merge Policy  manual -> on-all-children-done  '
                      '(loosens)', text)
        self.assertNotIn('Branch        epic/e-1 -> epic/e-1  (loosens)',
                         text)
        self.assertIn('Base', text)
        self.assertIn('(not compared)', text)
        self.assertIn(f'Held children (1): {RTID}', text)
        self.assertIn('check the epic in the tracker', text)
        self.assertEqual(shown[-1], sha[:12])

    def test_a_live_switch_says_when_fleetd_takes_it_up(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, 'switch')
            path.write_text('FLEETD_PID=1\nFLEETD_START=0\n')
            self.assertFalse(td.switch_live(path))
            path.write_text(f'FLEETD_PID={os.getpid()}\nFLEETD_START=x\n')
            self.assertFalse(td.switch_live(path))
            self.assertFalse(td.switch_live(Path(tmp, 'absent')))
        with mock.patch.object(td, 'switch_live', return_value=True):
            code, _out, err = self.person(state_dir=self.env.root)
        self.assertEqual(code, 0)
        self.assertIn('at its next control-hold pass', err)


class Script(unittest.TestCase):
    """`bin/fleet-directive-confirm.sh`: finds terminal_decision.py beside
    itself and passes the exit code on."""

    def run_script(self, *args, env=None):
        environ = {k: v for k, v in os.environ.items()
                   if k not in td.AGENT_NAMES}
        environ.update(env or {})
        return subprocess.run(['bash', str(SCRIPT), *args], env=environ,
                              capture_output=True, text=True, timeout=60,
                              stdin=subprocess.DEVNULL,
                              start_new_session=True)

    def test_usage(self):
        self.assertEqual(self.run_script().returncode, 2)
        self.assertEqual(self.run_script('--reject').returncode, 2)

    def test_an_agent_and_no_terminal_get_4(self):
        got = self.run_script(EPIC, env={'CLAUDE_CODE_SESSION_ID': MARK})
        self.assertEqual(got.returncode, 4, got.stderr)
        self.assertIn('CLAUDE_CODE_SESSION_ID', got.stderr)
        # A new session has no controlling terminal.
        got = self.run_script(EPIC)
        self.assertEqual(got.returncode, 4, got.stderr)
        self.assertIn('no terminal', got.stderr)

    def test_it_sources_nothing(self):
        text = SCRIPT.read_text()
        code = [line for line in text.splitlines()
                if not line.lstrip().startswith('#')]
        self.assertFalse(any(word in line for line in code
                             for word in ('source ', 'eval ', '. "')))
        self.assertIn('terminal_decision.py" directive-change', text)


def _put_back():
    from fleetd.tests.test_facts_directive_hold import _got
    return _got()


if __name__ == '__main__':
    unittest.main()
