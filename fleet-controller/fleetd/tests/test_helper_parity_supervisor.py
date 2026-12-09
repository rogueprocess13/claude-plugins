"""Each helper start of `supervisor.py` is what it was before the module
moved to `fleetd/helper.py`.

`fixtures/helper-parity/sites-supervisor.json` was recorded on `main` before
the move (`helper_parity_sites.py --supervisor`). A fresh recording must
equal it: the argument list, every option given to `subprocess.run`, and the
child's whole environment (`null` where the site gives none, so the child
inherits), in four environments: no `CLAUDE_SKILLS_LIB`; one inherited from
fleetd's own; one set to the empty string; and the first again without the
tests' strict switch, as fleetd itself runs.

Worker and sidecar starts are not helpers (`spawn_backend.py` starts them)
and are not recorded here.

How each site is driven: a module function is called as it is; a method is
called on a `Supervisor` that was built and never started. `dispatch_epic`
and `stop_epic` are recorded through their one runner, `_bash_dispatch`.
"""
import ast
import json
import sys
import unittest
from pathlib import Path

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd.tests import helper_parity_sites as sites  # noqa: E402

SCENARIOS = ['no-strict', 'plain', 'skills-lib-empty', 'skills-lib-inherited']
SUPERVISOR = _PLUGIN_ROOT / 'fleetd' / 'supervisor.py'

# Every function of the module that starts a helper, and how many starts
# one call makes. A new start needs a site in the recorder.
STARTS = {
    'supervisor._read_confidence_predicted': 1,
    'supervisor.DetectionCycle.run': 1,
    'supervisor._notify_worker_event': 1,
    'supervisor._notify_gate_stop': 1,
    'supervisor._emit_verify_failed_retrying': 1,
    'supervisor._notify_hold': 1,
    'supervisor._notify_gate_held': 1,
    'supervisor.Supervisor.reconcile_orphaned_tickets': 1,
    'supervisor.Supervisor._notify_version_drift': 1,
    'supervisor.Supervisor._bash_dispatch': 1,
    'supervisor.Supervisor._merge_poll_sweep': 1,
    'supervisor.Supervisor._score_export_sweep': 1,
}
# The two callers of the one runner: recorded as sites of their own.
THROUGH_RUNNER = {'supervisor.Supervisor.dispatch_epic': 1,
                  'supervisor.Supervisor.stop_epic': 1}
# In these environments the site finds no script and starts nothing: the
# inherited `CLAUDE_SKILLS_LIB` names a folder that does not exist.
NO_START = {
    'skills-lib-inherited': {
        'supervisor._emit_verify_failed_retrying.default_lib',
        'supervisor.Supervisor._merge_poll_sweep.default_lib'},
}
# A variant that is recorded because it starts nothing.
NEVER_STARTS = {'supervisor._notify_gate_stop.no_code'}


def _meant_to_change(scenario):
    """{site: [argument list of each start]} for the sites whose start is
    meant to differ from the fixture. None yet: the module is unchanged."""
    return {}


def _starting_functions():
    """The qualified names of the functions of `supervisor.py` that start a
    process themselves: a call of `subprocess.run`, `subprocess.Popen` or
    of the call point's `run_helper`."""
    tree = ast.parse(SUPERVISOR.read_text())
    found = set()

    def walk(node, prefix):
        for child in ast.iter_child_nodes(node):
            if isinstance(child, ast.ClassDef):
                walk(child, prefix + [child.name])
            elif isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                for inner in ast.walk(child):
                    if not isinstance(inner, ast.Call):
                        continue
                    func = inner.func
                    if not isinstance(func, ast.Attribute):
                        continue
                    owner = getattr(func.value, 'id', '')
                    if (owner == 'subprocess'
                            and func.attr in ('run', 'Popen', 'call',
                                              'check_call', 'check_output')
                            ) or func.attr in ('run_helper',
                                               'run_helper_group'):
                        found.add('.'.join(['supervisor'] + prefix
                                           + [child.name]))
                walk(child, prefix + [child.name])
    walk(tree, [])
    return found


def _base(site):
    """The function a site name belongs to: the name less its variant."""
    known = set(STARTS) | set(THROUGH_RUNNER)
    return site if site in known else site.rsplit('.', 1)[0]


class SupervisorParity(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.before = json.loads(sites.FIXTURE_SUPERVISOR.read_text())
        cls.now = sites.record_scenarios(sites._sites_supervisor)

    def test_the_fixture_holds_the_four_environments_and_every_site(self):
        self.assertEqual(sorted(self.before), SCENARIOS)
        for scenario in self.before:
            self.assertEqual(sorted(self.before[scenario]),
                             sorted(self.now[scenario]))

    def test_the_recorded_functions_are_the_ones_that_start_a_process(self):
        # From the code, not from a list kept by hand: a start added to the
        # module in a function with no site fails here.
        self.assertEqual(_starting_functions(), set(STARTS))

    def test_every_starting_function_is_recorded_with_all_its_starts(self):
        plain = self.before['plain']
        for site, count in {**STARTS, **THROUGH_RUNNER}.items():
            with self.subTest(site=site):
                starts = [c for c in plain[site] if 'argv' in c]
                self.assertEqual(len(starts), count)
        # The sites of the fixture are these functions and their variants.
        self.assertEqual({_base(s) for s in plain},
                         set(STARTS) | set(THROUGH_RUNNER))

    def test_a_site_starts_nothing_only_where_that_is_expected(self):
        for scenario, recorded in self.before.items():
            for site, calls in recorded.items():
                with self.subTest(scenario=scenario, site=site):
                    expected = 0 if (
                        site in NEVER_STARTS
                        or site in NO_START.get(scenario, ())) else 1
                    self.assertEqual(
                        len([c for c in calls if 'argv' in c]), expected)
                    # No site raised while it was recorded.
                    self.assertEqual([c for c in calls if 'raised' in c], [])

    def test_no_site_gained_or_lost_a_start(self):
        for scenario, recorded in self.now.items():
            for site, calls in recorded.items():
                with self.subTest(scenario=scenario, site=site):
                    self.assertEqual(
                        len([c for c in calls if 'argv' in c]),
                        len([c for c in self.before[scenario][site]
                             if 'argv' in c]))

    def test_every_start_is_what_it_was(self):
        for scenario in SCENARIOS:
            changed = _meant_to_change(scenario)
            for site, was in self.before[scenario].items():
                now = self.now[scenario][site]
                with self.subTest(scenario=scenario, site=site):
                    if site not in changed:
                        self.assertEqual(now, was)
                        continue
                    starts = [c for c in was if 'argv' in c]
                    self.assertEqual(len(changed[site]), len(starts))
                    expected = [dict(c, argv=argv) for c, argv
                                in zip(starts, changed[site])]
                    self.assertEqual([c for c in now if 'argv' in c],
                                     expected)
                    # Nothing else of the site (an exception, a result).
                    self.assertEqual([c for c in now if 'argv' not in c],
                                     [c for c in was if 'argv' not in c])


if __name__ == '__main__':
    unittest.main()
