"""`FLEET_SCRIPT_ROOT` and the helpers of `gate_hold.py` and `pusher.py`.

Unset: each helper runs the copy it ran before, with the environment it had
before (the parity test holds the exact start).

Set: each helper runs the root's copy and gets `CLAUDE_SKILLS_LIB` pointing
into the root, whatever fleetd inherited. So a script that finds a sibling
file through that name finds the root's sibling: the gate probe no longer
runs the root's `gate-check.sh` with sibling files from the home folder.

Real processes. Every script appends one line to a mark file, saying which
copy it is and which `CLAUDE_SKILLS_LIB` it was given.

The stalled-projection notice runs `fleet-notify.sh` from fleet-controller's
own `lib`, beside fleetd's code. It is not a script of the root and the
setting does not move it.

A layout step, not a protection: fleetd and its workers are one Linux
user. These tests show which folder is read, not who can write it.
"""
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import gate_hold, helper, pusher  # noqa: E402

SETTING = helper.SCRIPT_ROOT_SETTING

_RUN_SCRIPTS = ('hold-question.sh', 'board-cursor.sh',
                'board-drivers/linear.sh')
_FUNCTIONS = {
    'manifest-read.sh': ('get_ticket_manifest_path',
                         'ticket_dispatch_blocked_by_flags'),
    'linear-api.sh': ('get_me', 'get_comments', 'save_comment'),
    'events.sh': ('emit_event',),
}


def _plant(folder, label, mark):
    """A script folder laid out like the synced skills folder. The mark
    file's path is written into each script: two of the helpers are given a
    short list of names and would not see one from the environment."""
    lib = folder / 'lib'
    (lib / 'board-drivers').mkdir(parents=True)
    line = 'echo "%s:%s:${CLAUDE_SKILLS_LIB:-}" >> \'' + str(mark) + "'\n"
    for name in _RUN_SCRIPTS:
        (lib / name).write_text(line % (label, name))
    for name, functions in _FUNCTIONS.items():
        (lib / name).write_text(''.join(
            '%s() { %s }\n' % (fn, (line % (label, fn)).strip() + ';')
            for fn in functions))
    # The gate script finds its sibling as the pipeline's scripts do.
    (lib / 'gate-check.sh').write_text(
        (line % (label, 'gate-check.sh'))
        + 'source "${CLAUDE_SKILLS_LIB:-$HOME/.claude/skills/lib}'
          '/gate-sibling.sh"\n')
    (lib / 'gate-sibling.sh').write_text(line % (label, 'gate-sibling.sh'))
    (folder / 'ticket-flow').mkdir()
    (folder / 'ticket-flow' / 'flow.sh').write_text(line % (label, 'flow.sh'))
    (folder / 'ticket-flow' / 'dispatch-table.json').write_text('{}\n')
    (folder / 'ticket-detect-resume').mkdir()
    return lib


class HoldPusherScriptRoot(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='script-root-hp-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        self.mark = self.tmp / 'mark'
        self.mark.write_text('')
        self.home = self.tmp / 'home'
        self.home_lib = _plant(self.home / '.claude' / 'skills', 'home',
                               self.mark)
        self.root = self.tmp / 'root'
        self.root_lib = _plant(self.root, 'root', self.mark)
        self.fleet_lib = self.tmp / 'fleet-lib'
        self.fleet_lib.mkdir()
        (self.fleet_lib / 'fleet-notify.sh').write_text(
            'fleet_slack_post() { echo "fleet:fleet_slack_post:'
            '${CLAUDE_SKILLS_LIB:-}" >> \'' + str(self.mark) + "'; }\n")
        self.log = self.tmp / 'TST-1-pipeline.log'
        self.log.write_text('')

    def env(self, **names):
        base = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                'HOME': str(self.home), 'FLEETD_HELPER_STRICT': '1'}
        base.update(names)
        return mock.patch.dict(os.environ, base, clear=True)

    def marks(self):
        return self.mark.read_text().splitlines()

    def run_every_site(self):
        """Every helper of the two modules, found the way fleetd finds it
        (no folder is handed in). Returns the marks, one list per site."""
        given = dict(os.environ)
        calls = {
            'gate probe': lambda: gate_hold.run_entry_gate('TST-1', 'hb'),
            'manifest path': lambda:
                gate_hold._read_ticket_manifest('TST-1'),
            'tracker read': lambda: gate_hold.probe_human_answer(
                'TST-1', 'h', '2026-01-01T00:00:00Z'),
            'released event': lambda:
                gate_hold._emit_human_hold_released('TST-1'),
            'human hold comment': lambda:
                gate_hold.post_human_hold_comment('TST-1', 'h', 'x', []),
            'hold question': lambda: gate_hold.hold_question(
                'TST-1', 'complex-ticket', str(self.log)),
            'gate hold comment': lambda: gate_hold.post_gate_hold_comment(
                'TST-1', 'h', 'complex-ticket'),
            'needs-info clear': lambda:
                gate_hold.clear_needs_info_on_release('TST-1'),
            'cursor get': lambda: pusher._cursor_get(
                given, None, 'TST-1', 'linear'),
            'cursor get, no environment': lambda: pusher._cursor_get(
                None, None, 'TST-1', 'linear'),
            'cursor adopt': lambda: pusher._cursor_adopt(
                given, None, 'TST-1', 'linear'),
            'cursor attempts': lambda: pusher._cursor_get_attempts(
                given, None, 'TST-1', 'linear'),
            'driver apply': lambda: pusher._driver_apply(
                given, pusher._driver_script('linear'), 'TST-1',
                'gate-held', 1, {}),
            'notice': lambda: pusher._notify_stalled(
                str(self.fleet_lib), str(self.tmp), 'TST-1', 'linear', 1, 5),
        }
        seen = {}
        for name, call in calls.items():
            before = len(self.marks())
            call()
            seen[name] = self.marks()[before:]
        return seen

    def test_unset_the_home_copy_runs_so_this_test_can_see_a_run(self):
        with self.env():
            seen = self.run_every_site()
        for name, marks in seen.items():
            with self.subTest(site=name):
                self.assertTrue(marks, 'no script ran')
                own = [m for m in marks if not m.startswith('fleet:')]
                self.assertTrue(all(m.startswith('home:') for m in own),
                                marks)
                # No name is added: the helper has what it had before.
                self.assertTrue(all(m.endswith(':') for m in marks), marks)

    def test_set_only_the_root_copy_runs_with_the_root_as_its_lib(self):
        hostile = {
            SETTING: str(self.root),
            # What fleetd may inherit: every older way to name a folder.
            'CLAUDE_SKILLS_LIB': str(self.home_lib),
            'FLEET_TICKET_FLOW_SH': str(
                self.home / '.claude' / 'skills' / 'ticket-flow' / 'flow.sh'),
        }
        with self.env(**hostile):
            seen = self.run_every_site()
        tail = ':' + str(self.root_lib)
        for name, marks in seen.items():
            with self.subTest(site=name):
                self.assertTrue(marks, 'no script ran')
                own = [m for m in marks if not m.startswith('fleet:')]
                self.assertTrue(all(m.startswith('root:') for m in own),
                                marks)
                self.assertTrue(all(m.endswith(tail) for m in marks), marks)
        self.assertEqual(seen['notice'],
                         ['fleet:fleet_slack_post' + tail])

    def test_set_the_gate_probe_runs_no_mixed_copy(self):
        with self.env(**{SETTING: str(self.root),
                         'CLAUDE_SKILLS_LIB': str(self.home_lib)}):
            gate_hold.run_entry_gate('TST-1', 'hb')
            gate_hold.run_reapprove_gate('TST-1')
        tail = ':' + str(self.root_lib)
        self.assertEqual(self.marks(), [
            'root:gate-check.sh' + tail, 'root:gate-sibling.sh' + tail] * 2)

    def test_set_with_nothing_inherited_the_sibling_is_still_the_roots(
            self):
        # Before the move the probe gave the script no `CLAUDE_SKILLS_LIB`,
        # so the root's script read its sibling from the home folder.
        with self.env(**{SETTING: str(self.root)}):
            gate_hold.run_entry_gate('TST-1', 'hb')
        tail = ':' + str(self.root_lib)
        self.assertEqual(self.marks(), [
            'root:gate-check.sh' + tail, 'root:gate-sibling.sh' + tail])

    def test_set_a_short_environment_gains_only_the_lib_name(self):
        seen = {}

        def fake(argv, **options):
            seen[argv[1] if argv[1] != '-c' else argv[2]] = options['env']
            raise OSError('stop here')

        with self.env(**{SETTING: str(self.root), 'OTHER': 'x'}):
            with mock.patch('subprocess.run', fake):
                gate_hold._read_ticket_manifest('TST-1')
                gate_hold.hold_question('TST-1', 'r', str(self.log))
        self.assertEqual(len(seen), 2)
        for env in seen.values():
            self.assertEqual(env['CLAUDE_SKILLS_LIB'], str(self.root_lib))
            self.assertNotIn('OTHER', env)
            self.assertNotIn(SETTING, env)

    def test_unset_a_short_environment_is_the_short_one(self):
        seen = []

        def fake(argv, **options):
            seen.append(options['env'])
            raise OSError('stop here')

        with self.env(CLAUDE_SKILLS_LIB=str(self.home_lib), OTHER='x'):
            with mock.patch('subprocess.run', fake):
                gate_hold._read_ticket_manifest('TST-1')
                gate_hold.hold_question('TST-1', 'r', str(self.log))
        self.assertEqual(len(seen), 2)
        for env in seen:
            self.assertNotIn('CLAUDE_SKILLS_LIB', env)
            self.assertNotIn('OTHER', env)

    def test_the_notice_and_the_env_check_row_are_still_there(self):
        # Every module uses the call point, and since 0.100.0
        # fleet-controller's own scripts read the pipeline's files from the
        # root only. What is left is named: a worker runs the home copy.
        self.assertNotIn('supervisor.py', helper.INCOMPLETE_NOTICE)
        self.assertIn("fleet-controller's own scripts",
                      helper.INCOMPLETE_NOTICE)
        self.assertIn('from the root only', helper.INCOMPLETE_NOTICE)
        self.assertIn('runs the home copy', helper.INCOMPLETE_NOTICE)
        self.assertIn('Do not use it in production yet',
                      helper.INCOMPLETE_NOTICE)


if __name__ == '__main__':
    unittest.main()
