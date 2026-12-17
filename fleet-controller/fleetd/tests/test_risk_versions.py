"""The earlier versions of a regression risk (control-enforcement, slice E4,
task 5.10): the Python reading of the section against the pipeline's, what a
request carries, and that an approval counts only for what it showed."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
import test_enforce_approvals as ea  # noqa: E402
from fleetd import risk_versions as rv  # noqa: E402

SCRIPT = (HERE.parents[2] / 'ticket-auto-pipeline' / 'lib'
          / 'regression-risk.sh')
TID = m.TID
HEAD = '# N\n\n## ⚠️ Regression Risk\n\n'
MILD, BAD = '| a | small |', '| a | deletes every account |'


def sha(text):
    return rv.digest(text.encode())


def entry(text, body=True):
    return {'risk': sha(text), 'recorded_at': m.CLICK, 'plain': True,
            'body': text if body else None}


class Section(unittest.TestCase):

    TEXTS = (
        '', '# N\n', '## Regression Risk\n', HEAD + MILD + '\n',
        HEAD + '  a   b\t c  \r\n\n\n x\n## Next\nno\n',
        HEAD + 'a\n### Sub\nb\n## Other\nc\n### regression RISK\nd\n',
        HEAD + 'a\n### More regression risk\nb\n### Third\nc\n# One\nd\n',
        '   ## Regression Risk\na\n    ## no heading\nb\n',
        '##Regression Risk\na\n', '# Regression Risk\na\n',
        '## \tRegression Risk\na', '##\tRegression Risk\na\n \t \nb',
        HEAD + '**Status:** UNACKNOWLEDGED\n**Status:** ACKNOWLEDGED\n'
               '**Status:** ACKNOWLEDGED by me\n**Status:**  ACKNOWLEDGED\n'
               '**Status:**ACKNOWLEDGED\nx\n',
        HEAD + '→ Edit this file and change Status to `ACKNOWLEDGED` before '
               'running `/ticket-implement TST-1`.\n'
               '→ A person acknowledges this from a terminal: `bash '
               '~/.claude/skills/lib/regression-ack.sh TST-1`. An edit here '
               'does not.\n→ another\n',
        HEAD + 'é ü \x0b \x0c x\n', HEAD + '\xa0a\xa0\n',
        '```\n## Regression Risk\na\n```\nb\n',
    )

    def test_it_is_the_text_of_the_script(self):
        for text in self.TEXTS:
            with self.subTest(text[:60]):
                with tempfile.NamedTemporaryFile() as notes:
                    notes.write(text.encode())
                    notes.flush()
                    got = subprocess.run(
                        ['bash', '-c', 'source "$1"; regression_risk_body '
                         '"$2"', 'x', str(SCRIPT), notes.name],
                        capture_output=True, timeout=60)
                mine = rv.section(text.encode())
                self.assertEqual(got.returncode, 1 if mine is None else 0,
                                 got.stderr)
                self.assertEqual(got.stdout.rstrip(b'\n'), mine or b'')

    def test_a_bad_list_is_not_read_as_empty(self):
        for bad in (None, [], {'regression_risks': 'x'},
                    {'regression_risks': [1]},
                    {'regression_risks': [{'risk': 'ab'}]}):
            self.assertTrue(rv.of(bad, b'').unread, bad)
        self.assertEqual(rv.of({}, b''), rv.Risks((), False, False, False))

    def test_a_text_with_another_hash_is_not_shown(self):
        row = dict(entry(BAD), body=MILD)
        self.assertEqual(rv.of({'regression_risks': [row]}, b'').versions,
                         ((sha(BAD), None),))

    def test_a_risk_beside_the_plan_is_said(self):
        notes = f'# N\n\n## Session Log\n\n### Regression Risk\n\n{BAD}\n'
        got = rv.of({'regression_risks': [entry(BAD)]}, notes.encode())
        self.assertTrue(got.aside)
        self.assertEqual([n for n, _ in got.versions], [sha(BAD)])

    def test_the_limits(self):
        many = [entry(f'r{i}') for i in range(rv.MAX_VERSIONS + 1)]
        self.assertTrue(rv.of({'regression_risks': many}, b'').too_many)
        self.assertFalse(rv.of({'regression_risks': many[1:]}, b'').too_many)
        big = [entry('x' * (rv.MAX_BYTES + 1))]
        self.assertTrue(rv.of({'regression_risks': big}, b'').too_many)


class Asked(ea._Case):

    def manifest(self, h, *rows):
        h.rec._manifest = lambda tid: {'regression_risks': list(rows)}

    def mild(self, h, *rows):
        """The plan says `MILD`; `rows` were recorded before it."""
        self.notes(h, HEAD + MILD + '\n')
        self.manifest(h, *rows, entry(MILD))

    def ask(self, h):
        ea.dispatch(h, 'STEP_4')
        h.passes()
        return self.requests(h)[-1]

    def test_the_request_carries_each_earlier_version(self):
        h = self.started()
        self.mild(h, entry(BAD), entry('| b | gone |', body=False))
        request = self.ask(h)
        self.assertEqual(request['ext']['risks'], [
            {'risk': sha(BAD), 'text': True},
            {'risk': sha('| b | gone |'), 'text': False}])
        self.assertIn(sha(BAD), request['ext']['blobs'])
        self.assertIn('recorded in 2 other wordings', self.asked()[-1])
        self.assertTrue(self.decide(h).ok)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])
        placed = (h.exchange / TID / f'{TID}.plan' / 'approved-risks')
        self.assertEqual(placed.read_text().split(), [
            'by=person', sha(BAD), sha('| b | gone |')])

    def test_a_version_after_the_yes_is_asked_about(self):
        h = self.started()
        self.mild(h)
        self.ask(h)
        self.assertTrue(self.decide(h).ok)
        self.mild(h, entry(BAD))
        h.passes(3)
        self.assertEqual(self.spawned(h), [])
        self.assertEqual(h.hold()['hold_reason'], 'approval-stale')
        self.assertEqual(self.requests(h)[-1]['ext']['risks'],
                         [{'risk': sha(BAD), 'text': True}])
        self.assertTrue(self.decide(h).ok)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])

    def test_a_version_while_the_request_waits(self):
        h = self.started()
        self.mild(h)
        first = self.ask(h)
        self.mild(h, entry(BAD))
        h.sup._asks_made.clear()  # as after ASK_AGAIN_SECS
        h.passes(3)
        self.assertNotEqual(self.requests(h)[-1]['request'],
                            first['request'])

    def test_auto_never_waits_for_it(self):
        h = self.one_plan(self.harness(complexity='complex'))
        h.begin()
        h.observe()
        for manifest in ({'regression_risks': [entry(BAD)]}, None):
            h.rec._manifest = lambda tid, got=manifest: got
            ea.dispatch(h, 'STEP_4')
            h.passes(2)
            self.assertIsNone(h.hold())
            h.sup._children.remove(TID)
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_4'])
        placed = (h.exchange / TID / f'{TID}.plan' / 'approved-risks')
        self.assertEqual(placed.read_text(), 'by=policy\n')

    def test_a_list_that_cannot_be_read_now_is_no_yes(self):
        h = self.started()
        self.mild(h, entry(BAD))
        self.ask(h)
        self.assertTrue(self.decide(h).ok)
        good, h.rec._manifest = h.rec._manifest, lambda tid: None
        h.passes(2)
        self.assertEqual((self.spawned(h), h.waits()),
                         ([], 'FACTS_PENDING'))
        h.rec._manifest = good
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])

    def test_more_than_can_be_shown_is_not_asked(self):
        h = self.started()
        self.mild(h, *(entry(f'r{i}') for i in range(rv.MAX_VERSIONS + 1)))
        ea.dispatch(h, 'STEP_4')
        h.passes()
        self.assertEqual(self.requests(h), [])
        self.assertEqual(h.waits(), 'PLAN_NOT_SHOWABLE')


if __name__ == '__main__':
    unittest.main()
