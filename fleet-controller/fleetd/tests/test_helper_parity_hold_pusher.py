"""Each helper start of `gate_hold.py` and `pusher.py` is what it was
before the two modules moved to `fleetd/helper.py`.

`fixtures/helper-parity/sites-gate-hold-pusher.json` was recorded on `main`
before the move (`helper_parity_sites.py --gate-hold-pusher`). A fresh
recording must equal it: the argument list, every option given to
`subprocess.run`, and the child's whole environment (`null` where the site
gives none, so the child inherits), in four environments: no
`CLAUDE_SKILLS_LIB`; one inherited from fleetd's own; one set to the empty
string; and the first again without the tests' strict switch, as fleetd
itself runs.

Five sites are meant to differ, and only in their argument list
(`_meant_to_change`): the two tracker reads of the human-hold probe, the
hold-released event (also its key and data since #948) and the
stalled-projection notice (with a ticket, and with none: the empty string,
as before).
"""
import json
import sys
import unittest
from pathlib import Path

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd.tests import helper_parity_sites as sites  # noqa: E402

SCENARIOS = ['no-strict', 'plain', 'skills-lib-empty', 'skills-lib-inherited']

# Every function of the two modules that starts a process, and how many
# starts one call makes. A new start needs a site in the recorder.
STARTS = {
    'gate_hold.run_entry_gate': 1,
    'gate_hold.run_reapprove_gate': 1,
    'gate_hold._read_ticket_manifest': 1,
    'gate_hold.probe_human_answer': 2,
    'gate_hold._emit_human_hold_released': 1,
    'gate_hold.post_human_hold_comment': 2,
    'gate_hold.hold_question': 1,
    'gate_hold.post_gate_hold_comment': 1,
    'gate_hold.clear_needs_info_on_release': 1,
    'pusher._notify_stalled': 1,
    'pusher._cursor_get': 1,
    'pusher._cursor_adopt': 1,
    'pusher._cursor_advance': 1,
    'pusher._cursor_note_failure': 1,
    'pusher._cursor_get_attempts': 1,
    'pusher._driver_apply': 1,
}


_LIB = '<TMP>/plugin/lib'
_READ = 'source "$1"; "$2" "${@:3}"'
_EMIT = ('source "$1"; if [ -n "$3" ]; then '
         'emit_event --idem "$3" "$2" human-hold-released "$4"; '
         'else emit_event "$2" human-hold-released "$4"; fi')
_NOTIFY = 'source "$1" && fleet_slack_post "$2" "$3" "$4"'
_PROBE = [
    ['bash', '-c', _READ, 'bash', _LIB + '/linear-api.sh', 'get_me'],
    ['bash', '-c', _READ, 'bash', _LIB + '/linear-api.sh', 'get_comments',
     'TST-1'],
]


def _meant_to_change(scenario):
    """{site: [argument list of each start]} for the sites whose start is
    meant to differ from the fixture, the same in every environment. Their
    `bash -c` text was built from values; it is now a constant and each
    value is an argument. Options and environment stay as recorded."""
    return {
        'gate_hold.probe_human_answer': _PROBE,
        'gate_hold.probe_human_answer.timeout': _PROBE,
        'gate_hold._emit_human_hold_released': [
            ['bash', '-c', _EMIT, 'bash', _LIB + '/events.sh', 'TST-1', '',
             '{"hold_id": ""}']],
        'pusher._notify_stalled': [
            ['bash', '-c', _NOTIFY, 'bash',
             '<TMP>/fleet-lib/fleet-notify.sh', 'TST-1', '<TMP>/state',
             'BOARD_PROJECTION_STALLED: TST-1/linear entry seq 3 '
             'dead-lettered after 5 failed attempts']],
        'pusher._notify_stalled.no_ticket': [
            ['bash', '-c', _NOTIFY, 'bash',
             '<TMP>/fleet-lib/fleet-notify.sh', '', '<TMP>/state',
             'BOARD_PROJECTION_STALLED: None/linear entry seq 3 '
             'dead-lettered after 5 failed attempts']],
    }


class HoldPusherParity(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.before = json.loads(sites.FIXTURE_HOLD_PUSHER.read_text())
        cls.now = sites.record_scenarios(sites._sites_hold_pusher)

    def test_the_fixture_holds_the_four_environments_and_every_site(self):
        self.assertEqual(sorted(self.before), SCENARIOS)
        for scenario in self.before:
            self.assertEqual(sorted(self.before[scenario]),
                             sorted(self.now[scenario]))

    def test_every_starting_function_is_recorded_with_all_its_starts(self):
        plain = self.before['plain']
        for site, count in STARTS.items():
            with self.subTest(site=site):
                starts = [c for c in plain[site] if 'argv' in c]
                self.assertEqual(len(starts), count)
        # The sites of the fixture are these functions and their variants.
        self.assertEqual({s.split('.default_lib')[0] for s in plain}
                         - {s for s in plain if s in STARTS}
                         - {s for s in plain
                            if s.rsplit('.', 1)[0] in STARTS}, set())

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
