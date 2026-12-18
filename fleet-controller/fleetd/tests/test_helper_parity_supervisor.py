"""Each helper start of `supervisor.py` is what it was before the module
moved to `fleetd/helper.py`.

`fixtures/helper-parity/sites-supervisor.json` was recorded on `main` before
the move (`helper_parity_sites.py --supervisor`). A fresh recording must
equal it: the argument list, every option given to `subprocess.run`, and the
child's whole environment (`null` where the site gives none, so the child
inherits), in four environments: no `CLAUDE_SKILLS_LIB`; one inherited from
fleetd's own; one set to the empty string; and the first again without the
tests' strict switch, as fleetd itself runs.

Seven functions are meant to differ, and only in their argument list
(`_meant_to_change`): the detection scan, the three notices whose text was
built from quoted values, the verify-retry event, and the dispatch and stop
of an epic. The other seven equal the fixture in full (`UNCHANGED`).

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


_FLEET_LIB = '<TMP>/fleet-lib'
_LIB = '<TMP>/plugin/lib'
_STATE = '<TMP>/state'
_SPACE = '<TMP>/work space'
# The recorder's awkward value: a space, both quotes, `$(`, a backtick,
# `;`, a glob and a non-ASCII letter.
_ODD = 'a b\'c"d$(e)`f`;g*h \u00e9'

_DETECT = 'source "$1" && fleet_detect_all "$2"'
_EVENT = 'source "$1" && fleet_notify_worker_event "$2" "$3" "$4" "$5"'
_STOP = 'source "$1" && fleet_notify_gate_stop "$2" "$3" "$4" "$5"'
_HOLD = 'source "$1" && fleet_notify_hold "$2" "$3" "$4"'
_EMIT = 'source "$1" && emit_event "$2" verify-failed-retrying "$3"'
# `--by-person` (fleet 0.139.8): POST /dispatch is a person's act.
# `--queue-waits` (fleet 0.139.17): this fleetd holds waiting entries.
_DISPATCH = ('source "$1" && CLAUDE_CODE_SESSION_ID= FLEET_DRY_RUN="$2" '
             'fleet_dispatch_initiative '
             '"$FLEET_DISPATCH_EPIC" "$FLEET_DISPATCH_STATE_DIR" --by-person '
             '--queue-waits')
_STOP_EPIC = ('source "$1" && fleet_stop_initiative "$FLEET_STOP_EPIC" '
              '"$FLEET_STOP_REASON" "$FLEET_STOP_STATE_DIR"')


def _bash(text, *args):
    return [['bash', '-c', text, 'bash', *args]]


def _meant_to_change(scenario):
    """{site: [argument list of each start]} for the sites whose start is
    meant to differ from the fixture. Their `bash -c` text was built from
    values; it is now a constant and each value is an argument. Options and
    environment stay as recorded. A value that was nothing (`None`) is the
    empty argument, as it was the empty word in the text."""
    notify = _FLEET_LIB + '/fleet-notify.sh'
    detect = _FLEET_LIB + '/fleet-detect.sh'
    dispatch = _FLEET_LIB + '/fleet-dispatch.sh'
    events = _LIB + '/events.sh'
    site = 'supervisor.'
    sup = 'supervisor.Supervisor.'
    emit = site + '_emit_verify_failed_retrying'
    out = {
        site + 'DetectionCycle.run': _bash(_DETECT, detect, _SPACE),
        site + 'DetectionCycle.run.cache': _bash(_DETECT, detect, _STATE),
        site + 'DetectionCycle.run.default_lib': _bash(
            _DETECT, '<REPO>/fleet-controller/lib/fleet-detect.sh', _STATE),
        site + '_notify_worker_event': _bash(
            _EVENT, notify, 'TST-1', _STATE, 'crashed', 'exit 3'),
        site + '_notify_worker_event.no_detail': _bash(
            _EVENT, notify, 'TST-1', _STATE, 'dead-lettered', ''),
        site + '_notify_worker_event.none': _bash(
            _EVENT, notify, '', _STATE, '', ''),
        site + '_notify_worker_event.odd': _bash(
            _EVENT, notify, _ODD, _SPACE, '-x', _ODD + '\n2'),
        site + '_notify_gate_stop': _bash(
            _STOP, notify, 'TST-1', _STATE, 'EXEC_NO_ARTIFACT', 'no plan'),
        site + '_notify_gate_stop.env': _bash(
            _STOP, notify, 'TST-1', _STATE, 'EXEC_NO_ARTIFACT', ''),
        site + '_notify_gate_stop.none': _bash(
            _STOP, notify, '', _STATE, 'EXEC_NO_ARTIFACT', ''),
        site + '_notify_gate_stop.odd': _bash(
            _STOP, notify, _ODD, _SPACE, _ODD, _ODD),
        emit: _bash(_EMIT, events, 'TST-1', '{"attempt": 2, "max": 3}'),
        emit + '.none': _bash(
            _EMIT, events, '', '{"attempt": null, "max": null}'),
        emit + '.odd': _bash(
            _EMIT, events, _ODD, json.dumps({'attempt': _ODD, 'max': 3})),
        emit + '.default_lib': _bash(
            _EMIT, '<REPO>/ticket-auto-pipeline/lib/events.sh', 'TST-1',
            '{"attempt": 1, "max": 3}'),
        site + '_notify_hold': _bash(
            _HOLD, notify, 'TST-1', _STATE, 'created'),
        site + '_notify_hold.none': _bash(_HOLD, notify, '', _STATE, ''),
        site + '_notify_hold.odd': _bash(_HOLD, notify, _ODD, _SPACE, _ODD),
        sup + 'dispatch_epic': _bash(_DISPATCH, dispatch, 'false'),
        sup + 'dispatch_epic.dry_run': _bash(_DISPATCH, dispatch, 'true'),
        sup + 'dispatch_epic.resume': _bash(
            _DISPATCH + ' --resume', dispatch, 'false'),
        sup + 'dispatch_epic.dry_run_resume': _bash(
            _DISPATCH + ' --resume', dispatch, 'true'),
        sup + 'dispatch_epic.none': _bash(_DISPATCH, dispatch, 'false'),
        sup + 'stop_epic': _bash(_STOP_EPIC, dispatch),
        sup + 'stop_epic.no_reason': _bash(_STOP_EPIC, dispatch),
        sup + 'stop_epic.odd': _bash(_STOP_EPIC, dispatch),
    }
    for name in NO_START.get(scenario, ()):
        if name in out:
            out[name] = []
    return out


# The sites whose start equals the fixture in full: their text was a
# constant before, with every value in the environment or an argument.
UNCHANGED = {
    'supervisor._read_confidence_predicted',
    'supervisor._notify_gate_held',
    'supervisor.Supervisor.reconcile_orphaned_tickets',
    'supervisor.Supervisor._notify_version_drift',
    'supervisor.Supervisor._bash_dispatch',
    'supervisor.Supervisor._merge_poll_sweep',
    'supervisor.Supervisor._score_export_sweep',
}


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

    def test_the_sites_meant_to_change_are_the_text_built_ones(self):
        changed = {_base(s) for s in _meant_to_change('plain')}
        every = set(STARTS) | set(THROUGH_RUNNER)
        self.assertEqual(changed | UNCHANGED, every)
        self.assertEqual(changed & UNCHANGED, set())
        # A changed text holds no value: only `$` names and fixed words.
        for site, starts in _meant_to_change('plain').items():
            for argv in starts:
                with self.subTest(site=site):
                    self.assertEqual(argv[:2], ['bash', '-c'])
                    self.assertNotIn('<TMP>', argv[2])
                    self.assertNotIn('TST-', argv[2])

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
