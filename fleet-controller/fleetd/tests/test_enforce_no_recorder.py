"""A managed fleetd whose recorder did not start (`_facts` is None): every
path that asks whether the facts of a ticket are settled refuses with a
code, and none raises. The self-check names the cause, `RECORDER_MISSING`.

Drives the real supervisor through `_managed.ManagedHarness`. No worker is
forked, no model runs, nothing leaves the machine.
"""

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
from fleetd import enforce  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

TID = m.TID


class NoRecorder(unittest.TestCase):

    def setUp(self):
        h = m.ManagedHarness()
        h.__enter__()
        self.addCleanup(h.__exit__, None, None, None)
        h.begin()
        h.sup._facts = None     # what a failed `control_facts_start` leaves
        self.h = h

    def test_settled_is_no_and_names_no_recorder(self):
        sup = self.h.sup
        self.assertFalse(sup._enforce_settled(TID))
        self.assertEqual(sup._enforce_wait_code(TID), 'NOT_READY')
        self.assertEqual(sup._see_questions(TID, 'STEP_4'), 'NOT_READY')

    def test_the_self_check_and_ready_name_it(self):
        sup = self.h.sup
        facts, ledger, _enforcement = sup._self_check_managed()
        self.assertEqual((facts, ledger), ('RECORDER_MISSING', ''))
        found = sup._enforce_ready()
        self.assertEqual((found.ok, found.code), (False, 'RECORDER_MISSING'))

    def test_each_caller_refuses_and_none_raises(self):
        sup, h = self.h.sup, self.h
        with sup._state_lock:
            self.assertEqual(sup._judge_locked(TID, 'STEP_4'),
                             (enforce.WAIT, 'NOT_READY', ''))
            self.assertIsNone(sup._start_rule_locked(
                TID, {'tid': TID, 'reason': 'dispatched'}))
            self.assertEqual(h.waits(), 'NOT_READY')
            # The decision hold of one ticket: refused, not raised.
            self.assertIsNone(sup._decision_hold_locked(
                {'tid': TID, 'position': 'STEP_4', 'hold_id': 1}))
            self.assertIsNone(sup._left_alone_locked(TID, set(), set()))
            with self.assertRaises(sup_mod.EnforceRefused) as caught:
                sup._enforce_guard_aux(TID, {'kind': 'inspector'})
            self.assertEqual(caught.exception.code, 'NOT_READY')
        self.assertEqual(h.forks, [])

    def test_a_whole_queue_pass_starts_nothing(self):
        h = self.h
        sup_mod._queue_file_path(h.state_dir).write_text(
            '{"tid": "%s", "reason": "dispatched"}\n' % TID)
        with h.sup._state_lock:
            h.sup._consume_queue_locked()
        h.sup._decision_hold_pass()
        self.assertEqual(h.forks, [])
        self.assertEqual(h.queued(), ['dispatched'])


if __name__ == '__main__':
    unittest.main()
