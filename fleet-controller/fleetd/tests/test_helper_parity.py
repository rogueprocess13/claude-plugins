"""Each helper call site of the small fleetd modules starts its process as
it did before the sites moved to `fleetd/helper.py`.

`fixtures/helper-parity/sites.json` was recorded on `main` before the move
(`helper_parity_sites.py`). A fresh recording must equal it: the argument
list, every option given to `subprocess.run` / `subprocess.Popen`, and the
child's whole environment, in four environments: no `CLAUDE_SKILLS_LIB`; one
inherited from fleetd's own; one set to the empty string; and the first
again without the tests' strict switch, as fleetd itself runs.

Five sites are meant to differ, and only in their argument list: their
`bash -c` text is now a constant and the value that was written into the
text is an argument. `_meant_to_change` states the new list for each.
"""
import json
import sys
import unittest
from pathlib import Path

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd.tests import helper_parity_sites as sites  # noqa: E402

_TYPE = ('source "$2/manifest-read.sh" >/dev/null 2>&1 && '
         'get_ticket_manifest_field "$1" type')
_COMPLEXITY = ('source "$3/ticket-dir.sh" >/dev/null 2>&1 && '
               'source "$3/notes-parse.sh" >/dev/null 2>&1 && '
               '_dir=$(resolve_ticket_dir "$1" "$2") && get_complexity "$_dir"')
_WORKTREE = 'source "$WT_HELPER" && "$1" "$WT_TID"'

_HOME_LIB = '<TMP>/home/.claude/skills/lib'
_INHERITED = '/inherited/skills/lib'


def _meant_to_change(scenario):
    # What the two older call sites read when no folder is handed in: the
    # name's value when it is set, the empty string included.
    default_lib = {'skills-lib-inherited': _INHERITED,
                   'skills-lib-empty': ''}.get(scenario, _HOME_LIB)
    return {
        'orchestration.run_worktree':
            ['bash', '-c', _WORKTREE, 'bash', 'release_worktree'],
        'phase_dispatch.resolve_ticket_type':
            ['bash', '-c', _TYPE, 'bash', 'TST-1', '<TMP>/lib'],
        'phase_dispatch.resolve_ticket_type.default_lib':
            ['bash', '-c', _TYPE, 'bash', 'TST-1', default_lib],
        'phase_dispatch.resolve_ticket_complexity':
            ['bash', '-c', _COMPLEXITY, 'bash', 'TST-1', '<TMP>',
             '<TMP>/lib'],
        'phase_dispatch.resolve_ticket_complexity.default_lib':
            ['bash', '-c', _COMPLEXITY, 'bash', 'TST-1', '.', default_lib],
    }


# Names a call site adds to the environment it was given, since the
# recording (0.99.0, control-trust-audit S8): `gh` never prompts and never
# starts a pager. Nothing else in that site's record may differ.
_MEANT_ENV_ADDED = {
    'orchestration._gh': {'GH_PROMPT_DISABLED': '1', 'GH_PAGER': 'cat'},
}


class HelperParity(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.before = json.loads(sites.FIXTURE.read_text())
        cls.now = sites.record_scenarios()

    def test_the_fixture_holds_both_environments_and_every_site(self):
        self.assertEqual(sorted(self.before),
                         ['no-strict', 'plain', 'skills-lib-empty',
                          'skills-lib-inherited'])
        for scenario in self.before:
            self.assertEqual(sorted(self.before[scenario]),
                             sorted(self.now[scenario]))
            self.assertGreaterEqual(len(self.before[scenario]), 28)

    def test_every_site_starts_one_process_as_before(self):
        # No site gained a process start and none lost its own.
        for scenario, recorded in self.now.items():
            for site, calls in recorded.items():
                starts = [c for c in calls if 'argv' in c]
                was = [c for c in self.before[scenario][site] if 'argv' in c]
                with self.subTest(scenario=scenario, site=site):
                    self.assertEqual(len(starts), 1)
                    self.assertEqual(len(was), 1)

    def test_each_site_equals_the_recording_from_main(self):
        for scenario, recorded in self.before.items():
            changed = _meant_to_change(scenario)
            for site, calls in recorded.items():
                expected = json.loads(json.dumps(calls))
                if site in changed:
                    expected[0]['argv'] = changed[site]
                if site in _MEANT_ENV_ADDED:
                    for name in _MEANT_ENV_ADDED[site]:
                        self.assertNotIn(name, expected[0]['env'])
                    expected[0]['env'].update(_MEANT_ENV_ADDED[site])
                with self.subTest(scenario=scenario, site=site):
                    self.assertEqual(self.now[scenario][site], expected)

    def test_the_meant_changes_are_real_and_touch_the_text_only(self):
        for scenario, recorded in self.before.items():
            for site, argv in _meant_to_change(scenario).items():
                old = recorded[site][0]
                with self.subTest(scenario=scenario, site=site):
                    self.assertNotEqual(old['argv'], argv)
                    self.assertEqual(old['argv'][:2], ['bash', '-c'])
                    # The new text holds no path and no table value.
                    self.assertNotIn('<TMP>', argv[2])
                    self.assertNotIn('skills/lib', argv[2])
                    self.assertNotIn('release_worktree', argv[2])

    def test_an_empty_name_still_fails_the_lookup_as_on_main(self):
        # `CLAUDE_SKILLS_LIB` set to the empty string: the two older call
        # sites read the empty string, not the home copy.
        before = self.before['skills-lib-empty']
        now = self.now['skills-lib-empty']
        site = 'phase_dispatch.resolve_ticket_type.default_lib'
        self.assertIn('source "/manifest-read.sh"', before[site][0]['argv'][2])
        self.assertEqual(now[site][0]['argv'][-1], '')

    def test_the_strict_switch_changes_no_start(self):
        for site, calls in self.now['no-strict'].items():
            strict = json.loads(json.dumps(self.now['plain'][site]))
            for call in strict:
                if call.get('env'):
                    call['env'].pop('FLEETD_HELPER_STRICT', None)
            with self.subTest(site=site):
                self.assertEqual(calls, strict)


if __name__ == '__main__':
    unittest.main()
