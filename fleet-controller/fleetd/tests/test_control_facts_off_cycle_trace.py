"""The frozen phase-dispatch cycle trace, flag off (control-recorded-facts,
slice 0).

Runs the scenarios of `_cycle_trace.py` again and compares them with
`fixtures/control-facts-off/cycle-trace.json`, which was recorded on `main`
before the change touched fleetd. A difference means fleetd's flag-off
behaviour moved: fix the code, or, when design "Default-path changes" lists
the difference, re-record with

    python3 fleet-controller/fleetd/tests/_cycle_trace.py --write

and say so in the change's handoff.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_control_facts_off_cycle_trace.py -v
"""

import difflib
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd.tests import _cycle_trace  # noqa: E402

SCENARIOS = ('auto-simple', 'auto-complex', 'semi-auto-hold-release',
             'reapprove', 'plan-review-revise', 'sequence', 'adoption')


def _lines(value):
    return json.dumps(value, indent=1, sort_keys=True).splitlines()


class FrozenFixtureTest(unittest.TestCase):
    """The fixture itself is whole and was recorded with every scenario
    driving a real worker step."""

    def setUp(self):
        self.fixture = json.loads(_cycle_trace.FIXTURE.read_text())

    def test_every_design_scenario_is_recorded(self):
        self.assertEqual(sorted(self.fixture), sorted(SCENARIOS))

    def test_no_step_reaped_a_worker_that_was_not_there(self):
        for name, steps in self.fixture.items():
            for step in steps:
                self.assertNotIn({'no_live_worker': True}, step['events'],
                                 f'{name}: {step["op"]}')

    def test_no_machine_path_or_time_is_frozen(self):
        text = _cycle_trace.FIXTURE.read_text()
        for needle in ('/tmp/', '/home/', 'fleetd-cycle-trace-'):
            self.assertNotIn(needle, text)

    def test_the_flag_names_are_unset_while_recording(self):
        self.assertIn('FLEET_CONTROL_FACTS', _cycle_trace.UNSET)
        self.assertIn('FLEET_CONTROL_FACTS_DIR', _cycle_trace.UNSET)
        # #1012 review S1: the bracket's `META|model` line names it.
        self.assertIn('ANTHROPIC_MODEL', _cycle_trace.UNSET)


class CycleTraceTest(unittest.TestCase):
    """fleetd with the flag off does what it did when the fixture was
    recorded: same spawns, positions, hook calls, gate calls, terminals,
    holds, fleetd log lines, printed lines and state file names."""

    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.fixture = json.loads(_cycle_trace.FIXTURE.read_text())
        cls.now = _cycle_trace.record()

    def test_each_scenario_matches_the_frozen_trace(self):
        for name in SCENARIOS:
            with self.subTest(scenario=name):
                want = self.fixture.get(name)
                got = self.now.get(name)
                if want == got:
                    continue
                diff = '\n'.join(difflib.unified_diff(
                    _lines(want), _lines(got), 'fixture', 'now',
                    lineterm='', n=2))
                self.fail(f'{name}: flag-off cycle trace changed\n{diff}')


if __name__ == '__main__':
    unittest.main()
