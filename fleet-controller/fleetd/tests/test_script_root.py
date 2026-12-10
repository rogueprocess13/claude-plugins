"""`FLEET_SCRIPT_ROOT`: where fleetd finds the scripts it runs.

Unset: every lookup answers as it did before the lookups became one
function (compared here with a copy of the old code).

Set: every lookup answers inside the root, a helper gets
`CLAUDE_SKILLS_LIB` pointing into the root whatever fleetd inherited, the
script of the same name in the home folder is not run. The last point runs
real processes: each script writes one line to a mark file, saying which
copy it is.

With the setting set fleetd still runs the shared-scripts check, unchanged
(a worker runs the home copy), refuses at start a root that lacks a file
control reads, and no longer says the setting is incomplete.

A layout step, not a protection: fleetd and its workers are one Linux
user. These tests show which folder is read, not who can write it.
"""
import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import __main__ as main_mod  # noqa: E402
from fleetd import helper, lib_sync, orchestration  # noqa: E402
from fleetd import phase_dispatch, preamble, router_step  # noqa: E402
from fleetd import script_root  # noqa: E402

SETTING = helper.SCRIPT_ROOT_SETTING

_RUN_SCRIPTS = ('ticket-preamble.sh', 'autonomy.sh', 'gate-check.sh',
                'pipeline-finalize.sh', 'router-step.sh')
_FUNCTIONS = {
    'manifest-read.sh': ('get_ticket_manifest_field',),
    'ticket-dir.sh': ('resolve_ticket_dir',),
    'notes-parse.sh': ('get_complexity',),
    'spawn-helper.sh': ('phase_bracket_open',),
    'worktree.sh': ('release_worktree',),
}


def _plant(folder, label):
    """A script folder laid out like the synced skills folder. Every script
    in it appends `<label>:<name>:<CLAUDE_SKILLS_LIB it was given>`."""
    lib = folder / 'lib'
    lib.mkdir(parents=True)
    line = 'echo "%s:%s:${CLAUDE_SKILLS_LIB:-}" >> "$MARK"\n'
    for name in _RUN_SCRIPTS:
        (lib / name).write_text(line % (label, name))
    for name, functions in _FUNCTIONS.items():
        (lib / name).write_text(''.join(
            '%s() { %s }\n' % (fn, (line % (label, fn)).strip() + ';')
            for fn in functions))
    for skill, name in (('ticket-detect-resume', 'detect-resume.sh'),
                        ('ticket-flow', 'flow.sh')):
        (folder / skill).mkdir()
        (folder / skill / name).write_text(line % (label, name))
    (folder / 'ticket-flow' / 'dispatch-table.json').write_text(
        '{"steps": [{}]}\n')
    return lib


def _complete(root):
    """Give a planted root every file the start-up check asks for."""
    for name in script_root.needed_files(root, {}):
        path = Path(root) / name
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists():
            path.write_text('')
    (Path(root) / script_root.VERSION_FILE).write_text(
        (script_root.minimum_version() or '0.0.0') + '\n')


class _Layout(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='script-root-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        self.home = self.tmp / 'home'
        self.home_lib = _plant(self.home / '.claude' / 'skills', 'home')
        self.root = self.tmp / 'root'
        self.root_lib = _plant(self.root, 'root')
        self.mark = self.tmp / 'mark'
        self.mark.write_text('')
        self.log = self.tmp / 'logs' / 'TST-1-pipeline.log'
        self.log.parent.mkdir()
        self.log.write_text('')

    def env(self, **names):
        base = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
                'HOME': str(self.home), 'MARK': str(self.mark),
                'FLEETD_HELPER_STRICT': '1'}
        base.update(names)
        return mock.patch.dict(os.environ, base, clear=True)

    def marks(self):
        return self.mark.read_text().splitlines()

    def run_every_site(self):
        """One real helper per moved module, found the way fleetd finds it
        (no folder is handed in)."""
        log = str(self.log)
        ctx = {'tid': 'TST-1', 'LOG_FILE': log, 'exit_code': 0}
        calls = [
            lambda: preamble.run_preamble(
                'TST-1', project_dir=str(self.tmp),
                logs_dir=str(self.log.parent), timeout=20),
            lambda: orchestration.effective_autonomy(log),
            lambda: orchestration.run_finalize({}, ctx),
            lambda: orchestration.run_worktree(
                {'function': 'release_worktree'}, ctx),
            lambda: phase_dispatch.run_gate_check('TST-1', log, 'hb'),
            lambda: phase_dispatch.resolve_ticket_type('TST-1'),
            lambda: phase_dispatch.resolve_ticket_complexity('TST-1'),
            lambda: phase_dispatch.phase_bracket_open(
                'IMPLEMENT', 'implement', 'TST-1', log),
            lambda: phase_dispatch.adopt_position_via_detect_resume(
                'TST-1', project_dir=str(self.tmp)),
            lambda: router_step._run(
                ['bash', str(router_step.lib_dir_path() / 'router-step.sh'),
                 'post-spawn'], 20, cwd=str(self.tmp)),
        ]
        for call in calls:
            try:
                call()
            except Exception:  # noqa: BLE001 - which copy ran is the point;
                # what a site makes of a stub's empty answer is not.
                pass
        return len(calls)


class PlantedHomeScriptIsNotRun(_Layout):
    def test_unset_the_home_copy_runs_so_this_test_can_see_a_run(self):
        with self.env():
            count = self.run_every_site()
        marks = self.marks()
        self.assertGreaterEqual(len(marks), count)
        self.assertTrue(all(m.startswith('home:') for m in marks), marks)

    def test_set_only_the_root_copy_runs(self):
        hostile = {
            SETTING: str(self.root),
            # What fleetd may inherit: every older way to name a folder.
            'CLAUDE_SKILLS_LIB': str(self.home_lib),
            'FLEET_TICKET_FLOW_SH': str(
                self.home / '.claude' / 'skills' / 'ticket-flow' / 'flow.sh'),
            'FLEET_DETECT_RESUME_SCRIPT': str(
                self.home / '.claude' / 'skills' / 'ticket-detect-resume'
                / 'detect-resume.sh'),
        }
        with self.env(**hostile):
            count = self.run_every_site()
        marks = self.marks()
        self.assertGreaterEqual(len(marks), count)
        self.assertEqual([m for m in marks if not m.startswith('root:')], [])
        # Each helper was told the root's lib folder, not the inherited one.
        self.assertEqual({m.rsplit(':', 1)[1] for m in marks},
                         {str(self.root_lib)})
        names = {m.split(':')[1] for m in marks}
        for name in _RUN_SCRIPTS + ('detect-resume.sh', 'release_worktree',
                                    'get_ticket_manifest_field',
                                    'get_complexity', 'phase_bracket_open'):
            self.assertIn(name, names)

    def test_set_a_script_missing_from_the_root_is_not_looked_for_at_home(
            self):
        (self.root_lib / 'gate-check.sh').unlink()
        (self.root / 'ticket-flow' / 'flow.sh').unlink()
        with self.env(**{SETTING: str(self.root)}):
            phase_dispatch.run_gate_check('TST-1', str(self.log), 'hb')
            self.assertIsNone(phase_dispatch.ticket_flow_script())
        self.assertEqual(self.marks(), [])


class Lookups(_Layout):
    def test_set_every_lookup_answers_inside_the_root(self):
        names = {SETTING: str(self.root),
                 'CLAUDE_SKILLS_LIB': str(self.home_lib),
                 'FLEET_TICKET_FLOW_SH': str(self.home_lib / 'x.sh'),
                 'FLEET_DETECT_RESUME_SCRIPT': str(self.home_lib / 'y.sh'),
                 'FLEET_DISPATCH_TABLE': str(self.home_lib / 'z.json')}
        with self.env(**names):
            self.assertEqual(helper.script_lib_dir(), self.root_lib)
            self.assertEqual(helper.script_lib_dir_text(),
                             str(self.root_lib))
            self.assertEqual(phase_dispatch.ticket_auto_lib_dir(),
                             self.root_lib)
            self.assertEqual(router_step.lib_dir_path(), self.root_lib)
            self.assertEqual(preamble.preamble_script(),
                             self.root_lib / 'ticket-preamble.sh')
            self.assertEqual(
                phase_dispatch.ticket_flow_script(),
                self.root / 'ticket-flow' / 'flow.sh')
            self.assertEqual(
                phase_dispatch.detect_resume_script_path(),
                self.root / 'ticket-detect-resume' / 'detect-resume.sh')
            self.assertEqual(
                phase_dispatch.dispatch_table_path(),
                self.root / 'ticket-flow' / 'dispatch-table.json')
            # No fallback to the checkout when the root's copy is gone.
            (self.root / 'ticket-flow' / 'dispatch-table.json').unlink()
            self.assertEqual(
                phase_dispatch.dispatch_table_path(),
                self.root / 'ticket-flow' / 'dispatch-table.json')

    def test_unset_the_dispatch_table_lookup_is_as_before(self):
        table = self.tmp / 'my-table.json'
        with self.env(FLEET_DISPATCH_TABLE=str(table)):
            self.assertEqual(phase_dispatch.dispatch_table_path(), table)
        with self.env():
            self.assertEqual(
                phase_dispatch.dispatch_table_path(),
                self.home / '.claude' / 'skills' / 'ticket-flow'
                / 'dispatch-table.json')
        empty_home = self.tmp / 'empty-home-2'
        empty_home.mkdir()
        with self.env(HOME=str(empty_home)):
            self.assertEqual(
                phase_dispatch.dispatch_table_path(),
                phase_dispatch._REPO_TICKET_FLOW / 'dispatch-table.json')

    def test_unset_the_lib_lookup_equals_the_code_it_replaced(self):
        def old_lookup():
            # `phase_dispatch.ticket_auto_lib_dir` as it was on `main`.
            env = os.environ.get('CLAUDE_SKILLS_LIB')
            if env:
                return Path(env)
            installed = Path.home() / '.claude' / 'skills' / 'lib'
            if installed.is_dir():
                return installed
            try:
                from fleetd import plugin_root as _plugin_root_mod
                root = _plugin_root_mod.plugin_root('ticket-auto-pipeline')
            except Exception:  # noqa: BLE001
                root = None
            if root and (Path(root) / 'lib').is_dir():
                return Path(root) / 'lib'
            return phase_dispatch._REPO_TICKET_AUTO_LIB

        def old_text():
            # The two `resolve_ticket_*` defaults as they were on `main`.
            return os.environ.get(
                'CLAUDE_SKILLS_LIB', os.path.expanduser('~/.claude/skills/lib'))

        empty_home = self.tmp / 'empty-home'
        empty_home.mkdir()
        cases = {
            'named': {'CLAUDE_SKILLS_LIB': '/somewhere/lib'},
            'named, not there': {'CLAUDE_SKILLS_LIB': '/nonexistent/lib'},
            'named, empty': {'CLAUDE_SKILLS_LIB': ''},
            'home copy': {},
            'no home copy': {'HOME': str(empty_home)},
            'empty setting reads as unset': {SETTING: ''},
        }
        for label, names in cases.items():
            with self.subTest(case=label), self.env(**names):
                self.assertEqual(phase_dispatch.ticket_auto_lib_dir(),
                                 old_lookup())
                self.assertEqual(helper.script_lib_dir_text(), old_text())
        with self.env():
            self.assertEqual(phase_dispatch.ticket_auto_lib_dir(),
                             self.home_lib)

    def test_unset_overrides_and_given_folders_work_as_before(self):
        flow = self.tmp / 'my-flow.sh'
        flow.write_text('')
        resume = self.tmp / 'my-resume.sh'
        with self.env(FLEET_TICKET_FLOW_SH=str(flow),
                      FLEET_DETECT_RESUME_SCRIPT=str(resume)):
            self.assertEqual(phase_dispatch.ticket_flow_script(), flow)
            self.assertEqual(phase_dispatch.detect_resume_script_path(),
                             resume)
        with self.env():
            self.assertEqual(
                phase_dispatch.detect_resume_script_path(),
                self.home / '.claude' / 'skills' / 'ticket-detect-resume'
                / 'detect-resume.sh')


class HelperEnvironment(_Layout):
    def test_unset_the_environment_is_the_callers_own_object(self):
        given = {'A': '1'}
        with self.env():
            self.assertIs(helper.helper_env(given), given)
            self.assertIsNone(helper.helper_env(None))
            with mock.patch('subprocess.run') as run:
                helper.run_helper('gh', ['gh'], env=given)
                helper.run_helper('gh', ['gh'])
        self.assertIs(run.call_args_list[0].kwargs['env'], given)
        self.assertNotIn('env', run.call_args_list[1].kwargs)

    def test_set_the_name_is_replaced_in_a_copy(self):
        given = {'A': '1', 'CLAUDE_SKILLS_LIB': str(self.home_lib)}
        with self.env(**{SETTING: str(self.root),
                         'CLAUDE_SKILLS_LIB': str(self.home_lib)}):
            with mock.patch('subprocess.run') as run:
                helper.run_helper('gh', ['gh'], env=given, timeout=4)
                helper.run_helper('gh', ['gh'])
            # fleetd's own environment is what workers start from: it is
            # not changed.
            self.assertEqual(os.environ['CLAUDE_SKILLS_LIB'],
                             str(self.home_lib))
        self.assertEqual(given['CLAUDE_SKILLS_LIB'], str(self.home_lib))
        first, second = run.call_args_list
        self.assertEqual(first.kwargs, {
            'env': {'A': '1', 'CLAUDE_SKILLS_LIB': str(self.root_lib)},
            'timeout': 4})
        self.assertEqual(second.kwargs['env']['CLAUDE_SKILLS_LIB'],
                         str(self.root_lib))
        self.assertEqual(second.kwargs['env']['HOME'], str(self.home))

    def test_set_the_start_up_check_is_told_the_root(self):
        done = subprocess.CompletedProcess([], 0, stdout='', stderr='')
        with self.env(**{SETTING: str(self.root),
                         'CLAUDE_SKILLS_LIB': str(self.home_lib)}):
            with mock.patch('subprocess.run', return_value=done) as run:
                main_mod._run_startup_env_check(str(self.tmp / 'state'))
        self.assertEqual(run.call_count, 1)
        self.assertEqual(run.call_args.kwargs['env']['CLAUDE_SKILLS_LIB'],
                         str(self.root_lib))


class LibSyncStillRuns(_Layout):
    """Decision of script-root completion part 3: control reads no pipeline
    file from the home folder any more, but a worker runs the home copy, and
    until workers are a second Linux user fleetd is what keeps that copy in
    step between sessions. So the shared-scripts check starts in both
    layouts, with the same arguments and the same environment, and is not
    told the root (its subject is the home copy)."""

    def _start(self, **names):
        installed = self.home / '.claude' / 'plugins' / 'cache' / 'x' / 'fc'
        (installed / 'lib').mkdir(parents=True, exist_ok=True)
        (installed / 'lib' / 'lib-sync-check.sh').write_text('')
        proc = mock.Mock(pid=4242, returncode=0)
        proc.communicate.return_value = ('', '')
        with self.env(**names):
            with mock.patch('subprocess.Popen', return_value=proc) as popen:
                lib_sync.check(root=str(installed), home=str(self.home))
        self.assertEqual(popen.call_count, 1)
        return popen.call_args

    def test_set_the_check_starts_exactly_as_unset(self):
        inherited = {'CLAUDE_SKILLS_LIB': str(self.home_lib)}
        unset = self._start(**inherited)
        with_root = self._start(**{SETTING: str(self.root)}, **inherited)
        self.assertEqual(with_root.args, unset.args)
        env = dict(with_root.kwargs['env'])
        self.assertEqual(env.pop(SETTING), str(self.root))
        self.assertEqual(env, unset.kwargs['env'])
        # Its subject is the home copy: it is not told the root.
        self.assertEqual(env['CLAUDE_SKILLS_LIB'], str(self.home_lib))
        self.assertEqual({k: v for k, v in with_root.kwargs.items()
                          if k != 'env'},
                         {k: v for k, v in unset.kwargs.items()
                          if k != 'env'})


class StartUpRefusal(_Layout):
    def _gate(self, value):
        err = io.StringIO()
        code = None
        with contextlib.redirect_stderr(err):
            try:
                main_mod.script_root_gate({SETTING: value})
            except SystemExit as exc:
                code = exc.code
        return code, err.getvalue()

    def test_unset_passes_silently(self):
        self.assertEqual(self._gate(''), (None, ''))
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            main_mod.script_root_gate({})
        self.assertEqual(err.getvalue(), '')

    def test_usable_and_complete_starts_with_no_notice(self):
        """The "incomplete in this version" line is gone. What may still be
        printed is the one trust warning (this root is in a temporary
        folder), and with nothing to warn about the start is silent."""
        _complete(self.root)
        self.assertIsNone(self._gate(str(self.root) + '/')[0])
        code, text = self._gate(str(self.root))
        self.assertIsNone(code)
        self.assertEqual(len(text.splitlines()), 1)
        self.assertTrue(text.startswith(
            f'fleetd: warning: {SETTING}: a worker could change'), text)
        self.assertIn('a temporary folder', text)
        self.assertNotIn('incomplete', text)
        self.assertNotIn('production', text)
        self.assertNotIn(str(self.root), text)
        with mock.patch.object(script_root, 'trust_warning',
                               return_value=None):
            self.assertEqual(self._gate(str(self.root)), (None, ''))
        self.assertFalse(hasattr(helper, 'INCOMPLETE_NOTICE'))

    def test_a_root_that_lacks_a_file_control_reads_stops_the_start(self):
        code, text = self._gate(str(self.root))
        self.assertEqual(code, 1)
        self.assertEqual(len(text.splitlines()), 1)
        self.assertIn(script_root.INCOMPLETE_CODE, text)
        self.assertIn(SETTING, text)
        self.assertIn('lib/log-dir.sh', text)
        self.assertIn('fleet-script-root-build.sh', text)
        self.assertNotIn(str(self.root), text)
        # One file short is enough, and it is named.
        _complete(self.root)
        (self.root / 'lib' / 'epic-branch.sh').unlink()
        code, text = self._gate(str(self.root))
        self.assertEqual(code, 1)
        self.assertIn('missing: lib/epic-branch.sh.', text)

    def _root_without(self, name, *parts):
        root = self.tmp / name
        _plant(root, 'x')
        target = root.joinpath(*parts)
        if target.is_dir():
            import shutil
            shutil.rmtree(target)
        else:
            target.unlink()
        return root

    def test_a_root_that_cannot_be_used_stops_the_start(self):
        no_lib = self._root_without('no-lib', 'lib')
        a_file = self.tmp / 'a-file'
        a_file.write_text('')
        link = self.tmp / 'zz-link'
        link.symlink_to(self.root)
        lib_link = self._root_without('lib-link', 'lib')
        (lib_link / 'lib').symlink_to(self.root_lib)
        cases = {
            'relative/zz-marker': 'not an absolute path',
            str(self.tmp / 'zz-marker-absent'): 'not a directory',
            str(a_file): 'not a directory',
            str(no_lib): 'no lib folder in it',
            str(self._root_without('no-flow', 'ticket-flow')):
                'no ticket-flow folder in it',
            str(self._root_without('no-resume', 'ticket-detect-resume')):
                'no ticket-detect-resume folder in it',
            str(self._root_without('no-table', 'ticket-flow',
                                   'dispatch-table.json')):
                'no ticket-flow/dispatch-table.json in it',
            str(link): 'a symbolic link, . or .. is part of the path',
            str(link / '..' / 'root'): 'a symbolic link, . or .. is part of the path',
            str(self.root) + '/./':
                'a symbolic link, . or .. is part of the path',
            str(lib_link): 'lib is a symbolic link',
        }
        for value, reason in cases.items():
            with self.subTest(reason=reason, value=Path(value).name):
                code, text = self._gate(value)
                self.assertEqual(code, 1)
                self.assertIn(helper.REFUSAL_CODE, text)
                self.assertIn(SETTING, text)
                self.assertIn(reason, text)
                # The setting's name, never its value.
                self.assertNotIn(value, text)
                self.assertEqual(len(text.splitlines()), 1)

    def test_the_env_check_reads_the_same_refusal(self):
        script = _PLUGIN_ROOT / 'fleetd' / 'helper.py'
        base = {'PATH': os.environ.get('PATH', '/usr/bin:/bin')}

        def ask(**names):
            return subprocess.run(
                [sys.executable, str(script), 'script-root'],
                capture_output=True, text=True, env={**base, **names})

        self.assertEqual(ask().stdout, '')
        short = ask(**{SETTING: str(self.root)}).stdout.rstrip('\n')
        self.assertEqual(short.split('\t')[:2],
                         [script_root.INCOMPLETE_CODE, SETTING])
        self.assertNotIn(str(self.root), short)
        _complete(self.root)
        self.assertEqual(ask(**{SETTING: str(self.root)}).stdout, '')
        bad = ask(**{SETTING: 'relative/zz-marker'})
        self.assertEqual(bad.returncode, 0)
        fields = bad.stdout.rstrip('\n').split('\t')
        self.assertEqual(fields[:2], [helper.REFUSAL_CODE, SETTING])
        self.assertNotIn('zz-marker', bad.stdout)
        self.assertEqual(subprocess.run(
            [sys.executable, str(script)], capture_output=True, text=True,
            env=base).returncode, 2)


if __name__ == '__main__':
    unittest.main()
