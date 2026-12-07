"""docs/phase-transitions.md stays in step with the code (design D16).

The page is the list a later audit of "every transition" works from, so a
trigger, a step or a route function that is not on it is a hole in that
audit. No model, no network: the test reads four files of this checkout.
"""
import json
import re
import sys
import unittest
from pathlib import Path

FLEETD = Path(__file__).resolve().parents[1]
FLEET = FLEETD.parent
REPO = FLEET.parent
sys.path.insert(0, str(FLEETD))

import phase_dispatch  # noqa: E402

DOC = FLEET / 'docs' / 'phase-transitions.md'
DEBT = FLEET / 'docs' / 'control-trust-debt.md'
FLOW = REPO / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
WORKFLOW = FLOW / 'workflow.json'
TABLE = FLOW / 'dispatch-table.json'
FEATURES = FLEET / 'features.json'

# Table rows that are not steps of a ticket: the terminal row and the
# catch-all row of the router's table.
NOT_STEPS = {'done', '*'}

# The functions that choose a transition. A new one belongs on the page.
ROUTE_FUNCTIONS = {
    'phase_dispatch': ('next_step', 'route_plan_review',
                       'plan_review_skip_decision', 'route_pr_feedback',
                       'transition_hook', 'parse_position'),
    'supervisor': ('_advance_sequence_locked', '_close_sequence_offlock',
                   '_record_stale_reason', 'spawn_whole_ticket'),
}


def _section(text, number):
    """The text of `## <number>. …` up to the next `## ` heading."""
    m = re.search(r'^## %d\. .*?$(.*?)(?=^## |\Z)' % number, text,
                  re.M | re.S)
    return m.group(1) if m else ''


def _first_cells(section):
    """Backticked names in the first cell of each table row."""
    names = []
    for line in section.splitlines():
        if not line.startswith('| `'):
            continue
        cell = line.split('|')[1]
        m = re.match(r'\s*`([^`]+)`', cell)
        if m:
            names.append(m.group(1))
    return names


class PhaseTransitionsDocTest(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.text = DOC.read_text()
        cls.triggers = set(json.loads(WORKFLOW.read_text())['triggers'])
        cls.steps = {s['step_id']
                     for s in json.loads(TABLE.read_text())['steps']}
        cls.steps -= NOT_STEPS

    def test_every_trigger_has_a_row(self):
        rows = set(_first_cells(_section(self.text, 1)))
        self.assertEqual(sorted(self.triggers - rows), [],
                         'workflow.json triggers with no row in section 1')

    def test_no_row_names_a_trigger_that_is_gone(self):
        rows = set(_first_cells(_section(self.text, 1)))
        self.assertEqual(sorted(rows - self.triggers), [],
                         'section 1 rows that are not workflow.json triggers')

    def test_every_table_step_has_a_row(self):
        rows = set(_first_cells(_section(self.text, 2)))
        self.assertEqual(sorted(self.steps - rows), [],
                         'dispatch-table steps with no row in section 2')

    def test_no_row_names_a_step_that_is_gone(self):
        rows = set(_first_cells(_section(self.text, 2)))
        self.assertEqual(sorted(rows - self.steps), [],
                         'section 2 rows that are not dispatch-table steps')

    def test_every_routed_step_has_a_row(self):
        rows = set(_first_cells(_section(self.text, 2)))
        self.assertEqual(sorted(set(phase_dispatch.ROUTED_STEPS) - rows), [],
                         'phase_dispatch.ROUTED_STEPS with no row')

    def test_route_functions_are_named_and_exist(self):
        for module, names in ROUTE_FUNCTIONS.items():
            source = (FLEETD / (module + '.py')).read_text()
            for name in names:
                self.assertRegex(source, r'(?m)^\s*def %s\(' % re.escape(name),
                                 '%s.%s is gone; fix the page and this list'
                                 % (module, name))
                self.assertIn('`%s`' % name,
                              self.text.replace('phase_dispatch.', '')
                              .replace('supervisor.', ''),
                              '%s is not named on the page' % name)

    def test_the_two_documents_name_each_other(self):
        self.assertIn('control-trust-debt.md', self.text)
        self.assertIn('phase-transitions.md', DEBT.read_text())


class FlagDefaultsTest(unittest.TestCase):
    """This change turns nothing on. The flip is a separate, owner-gated
    change (design D17)."""

    def test_both_flags_default_false(self):
        flags = {f['name']: f for f in json.loads(FEATURES.read_text())['flags']}
        for name in ('FLEET_PHASE_DISPATCH_ENABLE', 'FLEET_ROUTER_STEP_SHELL'):
            self.assertEqual(flags[name]['default'], 'false', name)


if __name__ == '__main__':
    unittest.main()
