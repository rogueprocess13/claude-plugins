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


class Pairing(unittest.TestCase):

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

    def test_a_regression_risk_hold_is_not_looked_at(self):
        self.emit('gate-held', {'reason': 'regression-risk',
                                'gate': 'regression-risk'})
        self.assertIsNone(self.held())


if __name__ == '__main__':
    unittest.main()
