"""A changed Branch Directive on the decision interface (control-enforcement,
slice E4, task 5.4): the old and the new value and the held children, a
decision bound to exactly that change, and that `reject` keeps the hold.

The recorder and the control-hold step are the real ones, as in
`test_directive_release.py`; the rest of the supervisor is a small object.
"""

import functools
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
import test_decision_http as th  # noqa: E402
from fleetd import enforce  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests.test_directive_release import _Release, person  # noqa: E402
from fleetd.tests.test_facts import TID  # noqa: E402
from fleetd.tests.test_facts_directive_hold import (  # noqa: E402
    EPIC, _got)

DIRECTIVE = 'directive-change'


class Directive(_Release):

    def setUp(self):
        patch = mock.patch.object(f, 'Recorder', functools.partial(
            f.Recorder, managed=True, assurance=lambda: 'enforced'))
        patch.start()
        self.addCleanup(patch.stop)
        super().setUp()
        sup = self.sup
        real = sup_mod.Supervisor
        sup._deployment = m.MANAGED
        sup._health_state = {}
        sup._enforce_ready = lambda: enforce.Ready(True, '')
        sup.held_rows = lambda: []
        sup.woken = []
        sup.decided = lambda: sup.woken.append(1)
        for name in ('_paused', 'directive_held', 'held_list'):
            setattr(sup, name, types.MethodType(getattr(real, name), sup))
        self.page = th.Page(self, sup)

    def shown(self):
        return self.page.open(DIRECTIVE)

    def click(self, shown, answer, text=None, **more):
        return self.page.click(shown, answer, text, **{
            'change': shown['directive']['change'], **more})

    def requests(self):
        return [r for r in self.env.records() if r['kind'] == 'request']

    def test_what_is_shown(self):
        shown = self.shown()
        self.assertEqual((shown['ticket'], shown['reason'],
                          shown['snapshot_sha256'], 'parts' in shown),
                         (EPIC, 'directive-changed', None, False))
        self.assertEqual([o['value'] for o in shown['options']],
                         ['confirm', 'reject'])
        got = shown['directive']
        self.assertEqual((got['epic'], got['held'], got['old_present'],
                          got['new_present']), (EPIC, [TID], True, True))
        self.assertEqual(
            {v['name']: (v['old'], v['new'], v['looser'])
             for v in got['fields']}['merge_policy'],
            ('manual', self.LOOSE, True))
        self.assertEqual([v['name'] for v in got['fields'] if v['looser']],
                         ['merge_policy'])
        self.assertIn({'ticket': TID, 'kind': 'control',
                       'reason': 'DIRECTIVE_CHANGED', 'hold': '',
                       'epic': EPIC},
                      self.page.get('/decisions')[1]['held'])

    def test_confirm(self):
        shown = self.shown()
        episode, sha = self.rec.directive_pending_of(EPIC)
        status, got = self.click(shown, 'confirm')
        self.assertEqual((status, got['recorded']), (200, True), got)
        (record,) = self.decisions()
        self.assertEqual((record['channel'], record['ext']['episode'],
                          record['ext']['to'], record['ext']['auth']),
                         ('dashboard', episode, sha, 'session'))
        self.assertTrue(self.held() and self.sup.woken)
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(TID))
        self.assertEqual(len(self.confirmed_notes()), 1)
        self.assertTrue(self.click(shown, 'confirm')[1]['duplicate'])
        self.assertIsNone(self.page.get(
            f'/decisions/{shown["request"]}')[1]['directive'])

    def test_reject_keeps_the_hold_and_a_person_can_still_confirm(self):
        shown = self.shown()
        self.assertFalse(shown['rejected_before'])
        self.assertEqual(self.click(shown, 'reject')[0], 200)
        for _ in range(3):
            self.step()
        self.assertTrue(self.held())
        # The page can say that a "no" was given and the tickets wait.
        self.assertTrue(self.shown()['rejected_before'])
        self.assertEqual(self.confirmed_notes(), [])
        # There is no command that asks, so fleetd itself asks once more.
        self.assertEqual(len(self.requests()), 2)
        self.assertEqual(self.click(self.shown(), 'confirm')[0], 200)
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(TID))

    def test_held_tickets_not_known_are_null(self):
        shown = self.shown()
        self.sup._control_holds = None
        got = self.page.get(f'/decisions/{shown["request"]}')[1]
        self.assertIsNone(got['directive']['held'])
        self.assertIsNone(self.page.get('/decisions')[1]['held'])

    def test_a_request_past_its_time_is_made_again(self):
        late = self.rec.ledger.now() + f.DIRECTIVE_REQUEST_TTL + 1
        with mock.patch.object(self.rec.ledger, 'now', lambda: late):
            self.step()
            self.assertEqual(self.page.get('/decisions')[1]['requests'][0][
                'request'], self.requests()[-1]['request'])
        self.assertEqual(len(self.requests()), 2)

    def test_put_back_in_the_tracker(self):
        """The change is over: not listed, and the old page decides
        nothing."""
        shown = self.shown()
        self.answer(TID, _got())
        self.reap()
        self.step()
        self.assertEqual(self.page.get('/decisions')[1]['requests'], [])
        status, got = self.click(shown, 'confirm')
        self.assertEqual((status, got['code'], got['recorded']),
                         (409, 'CHANGE_MOVED', False))
        self.assertEqual(self.decisions(), [])

    def test_it_is_bound_to_exactly_this_change(self):
        shown = self.shown()
        status, got = self.page.click(shown, 'confirm')
        self.assertEqual((status, got['code']), (400, 'BODY_INVALID'))
        status, got = self.click(shown, 'confirm', change='a' * 64)
        self.assertEqual((status, got['code']), (409, 'CHANGE_MOVED'))
        # The same new value again, but as another change.
        real = self.rec.directive_change
        for key, value in (('episode', 999), ('old', f.absent_directive())):
            with mock.patch.object(self.rec, 'directive_change', lambda e: {
                    **real(e), key: value}):
                status, got = self.click(shown, 'confirm')
            self.assertEqual((status, got['code']), (409, 'CHANGE_MOVED'))
        self.assertEqual(self.decisions(), [])

    def test_the_terminal_does_not_count_here(self):
        """By the deployment, not by what the record says."""
        with mock.patch.object(enforce, 'strict', lambda d: False):
            code, _out, _err = person(self, self.env.ledger_dir)
        for _ in range(2):
            self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.confirmed_notes(), [])
        self.assertEqual((code, len(self.decisions())), (0, 1))


if __name__ == '__main__':
    unittest.main()
