"""`_find_unreleased_gate_hold`: a release closes only a hold of its own
gate (GitHub #945). The gate is `data.gate`, `entry` when absent, the rule
`ticket-auto-pipeline/lib/human-cost-report.sh` pairs by.
"""

import json
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))

from fleetd import supervisor as sup_mod  # noqa: E402

TID = 'TST-1'
RISK = {'gate': 'regression-risk', 'provenance': 'human'}


class _Outbox(unittest.TestCase):

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix='fleetd-gate-pair-'))
        saved = os.environ.get('FLEET_PIPELINE_LOG_DIR')
        os.environ['FLEET_PIPELINE_LOG_DIR'] = str(self.dir)
        self.addCleanup(shutil.rmtree, self.dir, True)
        if saved is None:
            self.addCleanup(os.environ.pop, 'FLEET_PIPELINE_LOG_DIR', None)
        else:
            self.addCleanup(os.environ.__setitem__,
                            'FLEET_PIPELINE_LOG_DIR', saved)
        self.seq = 0

    def emit(self, event, data=None):
        self.seq += 1
        record = {'seq': self.seq, 'tid': TID, 'event': event}
        if data is not None:
            record['data'] = data
        with open(self.dir / f'{TID}-outbox.jsonl', 'a') as fh:
            fh.write(json.dumps(record) + '\n')

    def held(self):
        rec = sup_mod._find_unreleased_gate_hold(self.dir, TID)
        return None if rec is None else rec['seq']


class Pairing(_Outbox):

    def test_a_regression_risk_release_leaves_the_entry_hold(self):
        """The issue's reproduction."""
        self.emit('gate-held', {'reason': 'complex-ticket'})
        self.emit('gate-released', RISK)
        self.assertEqual(self.held(), 1)

    def test_an_entry_release_ends_it(self):
        for release in ({'provenance': 'human'}, {'gate': 'entry'},
                        {'gate': ''}):
            with self.subTest(release=release):
                self.emit('gate-held', {'reason': 'complex-ticket'})
                self.emit('gate-released', RISK)
                self.emit('gate-released', release)
                self.assertIsNone(self.held())

    def test_records_with_no_data_behave_as_before(self):
        self.emit('gate-held', {'reason': 'complex-ticket'})
        self.emit('gate-released')
        self.assertIsNone(self.held())
        self.emit('gate-held', {'reason': 'complex-ticket'})
        self.assertEqual(self.held(), 3)
        self.emit('gate-released', 'not an object')
        self.assertIsNone(self.held())

    def test_an_entry_hold_marked_entry_pairs_with_an_unmarked_release(self):
        self.emit('gate-held', {'reason': 'complex-ticket', 'gate': 'entry'})
        self.emit('gate-released', {'provenance': 'policy'})
        self.assertIsNone(self.held())

    def test_a_gate_that_is_no_text_releases_nothing(self):
        self.emit('gate-held', {'reason': 'complex-ticket'})
        self.emit('gate-released', {'gate': 7})
        self.assertEqual(self.held(), 1)

    def test_a_hold_whose_gate_is_no_text_is_the_entry_gates(self):
        """Fail closed once: it is a hold, and the entry gate's own release
        ends it, so the intake does not make it again at every pass."""
        self.emit('gate-held', {'reason': 'complex-ticket', 'gate': [1]})
        self.assertEqual(self.held(), 1)
        self.emit('gate-released', {'provenance': 'human'})
        self.assertIsNone(self.held())

    def test_a_regression_risk_hold_is_not_looked_at(self):
        """The record regression-risk.sh writes."""
        self.emit('gate-held', {'reason': 'regression-risk-unacknowledged',
                                'gate': 'regression-risk'})
        self.assertIsNone(self.held())

    def test_a_second_hold_on_the_same_approval(self):
        """The entry gate keys its release on the approval and the latest
        hold (`gate-check.sh`, `:h<seq>`), so a second hold gets a release
        of its own and is not open for ever."""
        self.emit('gate-held', {'reason': 'complex-ticket'})
        self.emit('human-approved', {'provenance': 'human'})
        self.emit('gate-released', {'provenance': 'human'})
        self.emit('gate-held', {'reason': 'open-human-questions'})
        self.assertEqual(self.held(), 4)    # until its own release
        self.emit('gate-released', {'provenance': 'human'})
        self.assertIsNone(self.held())


class ManagedHoldText(_Outbox):
    """`_last_gate_held_reason` (the managed hold's sentence) pairs the
    same way."""

    def reason(self):
        return sup_mod._last_gate_held_reason(self.dir, TID)

    def test_a_risk_release_keeps_the_entry_reason(self):
        self.emit('gate-held', {'reason': 'complex-ticket'})
        self.emit('gate-released', RISK)
        self.assertEqual(self.reason(), 'complex-ticket')
        self.emit('gate-released', {'provenance': 'human'})
        self.assertEqual(self.reason(), '')

    def test_a_risk_hold_is_ended_by_its_release(self):
        self.emit('gate-held', {'reason': 'regression-risk-unacknowledged',
                                'gate': 'regression-risk'})
        self.emit('gate-released', RISK)
        self.assertEqual(self.reason(), '')


if __name__ == '__main__':
    unittest.main()
