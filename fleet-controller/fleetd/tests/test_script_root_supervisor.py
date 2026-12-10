"""`FLEET_SCRIPT_ROOT` and the helpers of `supervisor.py`, with the real
scripts.

Three copies of the real scripts are made, and every copied file gets one
added line that appends its copy and name to a mark file when it is run or
sourced:

  root     the pipeline's scripts, laid out like the synced skills folder;
           `FLEET_SCRIPT_ROOT` names it
  home     the same scripts under `~/.claude/skills`
  install  fleet-controller's own `lib`, in a folder with no pipeline
           plugin beside it (the layout of an installed plugin)

Each helper of `supervisor.py` is then started for real, once with the
setting unset and once with it set. The marks say which copy each file was
read from.

What this shows, and the notice at start says (`helper.INCOMPLETE_NOTICE`):

  - a pipeline script that fleetd starts itself, and each sibling that
    script finds through `CLAUDE_SKILLS_LIB`, is read from the root only;
  - fleet-controller's own scripts are read from the install folder in both
    layouts. The pipeline files THEY source are read from the home folder
    with the setting unset and from the root with it set (since 0.100.0:
    each lookup tests the setting, `fleet_script_root_lib`). `HOME_READERS`
    holds, per helper, what is still read from the home folder with the
    setting set: nothing. The list may only shrink, so it stays empty.

Data files are seen too, as far as `jq` reads them: `jq` is replaced by a
program that notes each file argument under the home copy or the root, then
runs the real one. That shows which copy of the event vocabulary a root-run
pipeline script reads: since ticket-auto-pipeline 0.201.0 `events.sh` looks
for `ticket-flow/workflow.json` beside its own lib folder, so the
`emit_event` of a control-run script and `flow.sh` read the root's one copy.
A data file read by another tool (`cat`, `source`, `grep`) is not seen.

A run reaches only the files its path sources: a file a script would
source on another path (a ticket that exists, a tracker that answers) is
not seen here. `curl` and `gh` are replaced by programs that fail at once,
so nothing leaves the machine.

A layout step, not a protection: fleetd and its workers are one Linux user,
and these tests show which folder is read, not who can write it.
"""
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import helper  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

SETTING = helper.SCRIPT_ROOT_SETTING
_REPO = _PLUGIN_ROOT.parent
_PIPELINE = _REPO / 'ticket-auto-pipeline'

# helper -> the pipeline files it may still read from the home folder with
# the setting set. Only shrinks, and since 0.100.0 every entry is empty:
# fleet-controller's own lookups read the root. A file read from the home
# folder with the setting set fails.
WORKFLOW = 'ticket-flow/workflow.json'
HOME_READERS = {
    'predicted confidence': (),
    'detection scan': (),
    'worker notice': (),
    'gate-stop notice': (),
    'verify-retry event': (),
    'hold notice': (),
    'gate-held notice': (),
    'orphan reconcile': (),
    'version notice': (),
    'epic dispatch': (),
    'epic stop': (),
    'merge poll': (),
    'score export': (),
}
# The two helpers that are a pipeline script fleetd starts itself: every
# script they read comes from the root.
IN_ROOT = ('verify-retry event', 'merge poll')

_JQ_SHIM = r'''#!/bin/bash
# Notes each file argument under a marked folder, then runs the real jq.
for a in "$@"; do
  [ -f "$a" ] || continue
  r=$(readlink -f -- "$a" 2>/dev/null) || continue
  case "$r" in
    "@HOME@"/*) printf '%s\n' "home:${r#"@HOME@"/}" >> '@MARK@' ;;
    "@ROOT@"/*) printf '%s\n' "root:${r#"@ROOT@"/}" >> '@MARK@' ;;
  esac
done
exec '@JQ@' "$@"
'''


def _is_script(mark):
    return mark.endswith('.sh')


def _copy_marked(source, target, label, mark):
    """Copy the `.sh` files of `source` (not its tests) to `target`; each
    gets a second line that appends `<label>:<path>` to the mark file."""
    line = "printf '%s\\n' '{}:{}' >> '{}'\n"
    for path in sorted(source.rglob('*')):
        rel = path.relative_to(source)
        if 'tests' in rel.parts or not path.is_file():
            continue
        out = target / rel
        out.parent.mkdir(parents=True, exist_ok=True)
        if path.suffix != '.sh':
            shutil.copy2(path, out)
            continue
        lines = path.read_text().splitlines(keepends=True)
        added = line.format(label, rel.as_posix(), mark)
        at = 1 if lines and lines[0].startswith('#!') else 0
        out.write_text(''.join(lines[:at] + [added] + lines[at:]))
        out.chmod(0o755)


def plant_skills(folder, label, mark):
    """The pipeline's scripts in the layout of the synced skills folder."""
    _copy_marked(_PIPELINE / 'lib', folder / 'lib', label, mark)
    for skill in ('ticket-flow', 'ticket-detect-resume'):
        _copy_marked(_PIPELINE / 'skills' / skill, folder / skill, label,
                     mark)
    return folder


class _Layout(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory(prefix='script-root-sup-')
        cls.addClassCleanup(cls._tmp.cleanup)
        cls.tmp = Path(cls._tmp.name).resolve()
        cls.mark = cls.tmp / 'mark'
        cls.home = cls.tmp / 'home'
        plant_skills(cls.home / '.claude' / 'skills', 'home', cls.mark)
        cls.root = plant_skills(cls.tmp / 'root', 'root', cls.mark)
        # An installed fleet-controller: no pipeline plugin beside it.
        cls.fleet_lib = cls.tmp / 'install' / 'fleet-controller' / 'lib'
        _copy_marked(_PLUGIN_ROOT / 'lib', cls.fleet_lib, 'install',
                     cls.mark)
        cls.bin = cls.tmp / 'bin'
        cls.bin.mkdir()
        for tool in ('curl', 'gh'):
            (cls.bin / tool).write_text('#!/bin/sh\nexit 7\n')
            (cls.bin / tool).chmod(0o755)
        jq = shutil.which('jq')
        if not jq:
            raise unittest.SkipTest('jq is not installed')
        shim = (_JQ_SHIM
                .replace('@HOME@', str(cls.home / '.claude' / 'skills'))
                .replace('@ROOT@', str(cls.root))
                .replace('@MARK@', str(cls.mark)).replace('@JQ@', jq))
        (cls.bin / 'jq').write_text(shim)
        (cls.bin / 'jq').chmod(0o755)

    def env(self, **names):
        base = {'PATH': f'{self.bin}:' + os.environ.get('PATH',
                                                        '/usr/bin:/bin'),
                'HOME': str(self.home), 'FLEETD_HELPER_STRICT': '1',
                'REPOS_ROOT': str(self.tmp / 'repos'), 'LANG': 'C'}
        base.update(names)
        return mock.patch.dict(os.environ, base, clear=True)

    def sites(self, state):
        def sup():
            return sup_mod.Supervisor(
                state_dir=str(state), pidfile=str(state / 'fleetd.pid'),
                fleet_lib_dir=str(self.fleet_lib), spawn_enabled=False)
        lib, st = str(self.fleet_lib), str(state)

        def score_export():
            # This one helper finds its script beside the module's own
            # file, so the module is told it lives in the install copy.
            beside = self.fleet_lib.parent / 'fleetd' / 'supervisor.py'
            with mock.patch.object(sup_mod, '__file__', str(beside)):
                return sup()._score_export_sweep()

        return {
            'predicted confidence': lambda:
                sup_mod._read_confidence_predicted('TST-1', lib),
            'detection scan': lambda:
                sup_mod.DetectionCycle(fleet_lib_dir=lib).run(st),
            'worker notice': lambda: sup_mod._notify_worker_event(
                lib, st, 'TST-1', 'crashed', 'exit 3'),
            'gate-stop notice': lambda: sup_mod._notify_gate_stop(
                lib, st, 'TST-1', 'EXEC_NO_ARTIFACT', 'no plan'),
            'verify-retry event': lambda:
                sup_mod._emit_verify_failed_retrying('TST-1', 1, 3),
            'hold notice': lambda: sup_mod._notify_hold(
                lib, st, 'TST-1', 'created'),
            'gate-held notice': lambda: sup_mod._notify_gate_held(
                lib, st, 'TST-1', 'hold-1', 'complex ticket'),
            'orphan reconcile': lambda: sup().reconcile_orphaned_tickets(),
            'version notice': lambda:
                sup()._notify_version_drift('1.0.0 runs, 1.1.0 installed'),
            'epic dispatch': lambda: sup().dispatch_epic('TST-100',
                                                         dry_run=True),
            'epic stop': lambda: sup().stop_epic('TST-100', 'test'),
            'merge poll': lambda: sup()._merge_poll_sweep(),
            'score export': score_export,
        }

    def run_every_site(self, name, **names):
        """{site: the marks of its run, in order, without repeats}."""
        state = self.tmp / name
        (state / 'repos').mkdir(parents=True, exist_ok=True)
        out = {}
        with self.env(**names):
            for site, call in self.sites(state).items():
                self.mark.write_text('')
                with mock.patch.object(sup_mod, 'FLEET_INSTANCE_ID',
                                       'default'):
                    call()
                out[site] = list(dict.fromkeys(
                    self.mark.read_text().splitlines()))
        return out


class SupervisorScriptRoot(_Layout):
    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        self = cls('run_every_site')
        cls.unset = self.run_every_site('unset')
        cls.set = self.run_every_site('set', **{SETTING: str(cls.root)})

    def test_every_helper_ran_something(self):
        for layout in (self.unset, self.set):
            for site, marks in layout.items():
                with self.subTest(site=site):
                    self.assertTrue(marks)

    def test_unset_nothing_is_read_from_the_root(self):
        for site, marks in self.unset.items():
            with self.subTest(site=site):
                self.assertEqual([m for m in marks if m.startswith('root:')],
                                 [])

    def test_set_a_pipeline_script_fleetd_starts_is_read_from_the_root(self):
        for site in IN_ROOT:
            with self.subTest(site=site):
                marks = self.set[site]
                scripts = [m for m in marks if _is_script(m)]
                self.assertTrue(marks[0].startswith('root:'))
                self.assertGreater(len(scripts), 1)
                self.assertEqual(
                    [m for m in scripts if not m.startswith('root:')], [])
                # Unset, the same files come from the home folder.
                self.assertEqual(
                    [m.replace('root:', 'home:', 1) for m in marks],
                    self.unset[site])

    def test_set_the_event_vocabulary_is_the_roots_copy(self):
        # `events.sh` reads the workflow.json beside its own lib folder, so
        # a root-run pipeline script takes no data file from the home folder.
        marks = self.set['verify-retry event']
        self.assertIn(f'root:{WORKFLOW}', marks)
        self.assertNotIn(f'home:{WORKFLOW}', marks)
        self.assertTrue((self.home / '.claude' / 'skills' / WORKFLOW).is_file())
        # A worker's home copy still reads the home file, and the notice
        # says so: two files, each read by the scripts beside it.
        self.assertIn('workflow.json', helper.INCOMPLETE_NOTICE)
        self.assertIn('runs the home copy', helper.INCOMPLETE_NOTICE)

    def test_set_the_home_folder_is_read_only_where_the_list_says(self):
        for site, marks in self.set.items():
            with self.subTest(site=site):
                home = {m[len('home:'):] for m in marks
                        if m.startswith('home:')}
                self.assertEqual(
                    sorted(home - set(HOME_READERS[site])), [],
                    'a pipeline file is read from the home folder with '
                    'FLEET_SCRIPT_ROOT set and is not in HOME_READERS. '
                    'Make the script read the root; the list only shrinks.')

    def test_fleets_own_scripts_read_the_roots_copy_of_the_same_files(self):
        # The setting moves none of fleet-controller's own scripts (they
        # are not in the root). Every pipeline file they source moves from
        # the home folder to the root: the same files, in the same order.
        for site, marks in self.set.items():
            if site in IN_ROOT:
                continue
            with self.subTest(site=site):
                self.assertTrue(marks[0].startswith('install:'))
                own = [m for m in marks if m.startswith('install:')]
                own_unset = [m for m in self.unset[site]
                             if m.startswith('install:')]
                # One more of its own files with the setting set, for a
                # script that did not load it before: the function that
                # names the root's lib folder is in fleet-config.sh.
                self.assertIn(
                    [m for m in own if m not in own_unset],
                    ([], ['install:fleet-config.sh']))
                self.assertEqual(
                    [m for m in own if m in own_unset], own_unset)
                moved = [m for m in marks if not m.startswith('install:')]
                self.assertTrue(moved)
                self.assertEqual(
                    [m for m in moved if not m.startswith('root:')], [])
                self.assertEqual(
                    [m.replace('home:', 'root:', 1) for m in self.unset[site]
                     if not m.startswith('install:')],
                    moved)

    def test_no_helper_reads_the_home_folder_and_the_notice_says_what_is_left(self):
        # No control-run helper reads a pipeline file from the home folder
        # any more. The notice stays (the next part removes it): a worker
        # still runs the home copy, and fleetd keeps that copy in step.
        self.assertEqual(
            {site for site, marks in self.set.items()
             if any(m.startswith('home:') for m in marks)}, set())
        self.assertEqual({k for k, v in HOME_READERS.items() if v}, set())
        for word in ("fleet-controller's own scripts", 'from the root only',
                     'runs the home copy', 'incomplete in this version'):
            self.assertIn(word, helper.INCOMPLETE_NOTICE)


class TwoCopiesOfTheVocabulary(_Layout):
    """Shown by content and not by a note of which file was opened: the
    root's copy and the home copy of `workflow.json` are given different
    vocabularies, and the verify-retry event is written or refused by what
    the ROOT's copy says."""

    EVENT = 'verify-failed-retrying'

    def _without_event(self, folder):
        import json
        path = folder / WORKFLOW
        data = json.loads(path.read_text())
        self.assertIn(self.EVENT, data['vocabulary'])
        original = path.read_text()
        self.addCleanup(path.write_text, original)
        del data['vocabulary'][self.EVENT]
        path.write_text(json.dumps(data))

    def _emit(self, name):
        logs = self.tmp / name
        logs.mkdir()
        with self.env(**{SETTING: str(self.root),
                         'FLEET_PIPELINE_LOG_DIR': str(logs)}):
            sup_mod._emit_verify_failed_retrying('TST-1', 1, 3)
        return [p.name for p in logs.iterdir() if 'outbox' in p.name
                and p.suffix == '.jsonl']

    def test_both_copies_know_the_event_and_it_is_written(self):
        self.assertEqual(self._emit('both'), ['TST-1-outbox.jsonl'])

    def test_the_root_copy_lacks_the_event_and_it_is_refused(self):
        self._without_event(self.root)
        self.assertEqual(self._emit('root-lacks'), [])

    def test_the_home_copy_lacks_the_event_and_it_is_still_written(self):
        self._without_event(self.home / '.claude' / 'skills')
        self.assertEqual(self._emit('home-lacks'), ['TST-1-outbox.jsonl'])


class EveryHelperGetsTheRootsLibFolder(_Layout):
    def test_set_each_start_carries_the_name(self):
        seen = []

        def fake(argv, **options):
            seen.append(options.get('env'))
            raise OSError('stop here')

        state = self.tmp / 'names'
        state.mkdir(exist_ok=True)
        with self.env(**{SETTING: str(self.root),
                         'CLAUDE_SKILLS_LIB': '/inherited/lib'}):
            sites = self.sites(state)
            with mock.patch('subprocess.run', fake):
                for call in sites.values():
                    call()
        self.assertEqual(len(seen), len(sites))
        for env in seen:
            self.assertEqual(env['CLAUDE_SKILLS_LIB'],
                             str(self.root / 'lib'))

    def test_unset_no_start_gains_the_name(self):
        seen = []

        def fake(argv, **options):
            seen.append(options.get('env'))
            raise OSError('stop here')

        state = self.tmp / 'names-unset'
        state.mkdir(exist_ok=True)
        with self.env():
            sites = self.sites(state)
            with mock.patch('subprocess.run', fake):
                for call in sites.values():
                    call()
        self.assertEqual(len(seen), len(sites))
        for env in seen:
            if env is not None:
                self.assertNotIn('CLAUDE_SKILLS_LIB', env)


class UnsetReadsAreFrozen(unittest.TestCase):
    """The unset side above is computed from the code under test, so by
    itself it cannot show that a change left the default path alone.
    `fixtures/script-root/unset-marks.json` holds what every helper read
    with the setting unset, recorded before fleet-controller's own lookups
    learned the setting (`--record-unset`; never edited by hand)."""

    def test_unset_every_helper_reads_what_it_read_before(self):
        import json
        if not hasattr(SupervisorScriptRoot, 'unset'):
            SupervisorScriptRoot.setUpClass()
            self.addCleanup(SupervisorScriptRoot.doClassCleanups)
        recorded = json.loads(UNSET_FIXTURE.read_text())
        self.assertEqual(_unset_marks(), recorded)


UNSET_FIXTURE = (Path(__file__).resolve().parent / 'fixtures' / 'script-root'
                 / 'unset-marks.json')


def _unset_marks():
    return {site: list(marks)
            for site, marks in SupervisorScriptRoot.unset.items()}


if __name__ == '__main__':
    if sys.argv[1:] == ['--record-unset']:
        import json
        SupervisorScriptRoot.setUpClass()
        UNSET_FIXTURE.parent.mkdir(parents=True, exist_ok=True)
        UNSET_FIXTURE.write_text(json.dumps(
            _unset_marks(), indent=1, sort_keys=True)
            + '\n')
        SupervisorScriptRoot.doClassCleanups()
        print(f'recorded: {UNSET_FIXTURE}')
    elif sys.argv[1:] == ['--marks']:
        # Print what each helper reads, for whoever updates HOME_READERS.
        SupervisorScriptRoot.setUpClass()
        for site, marks in SupervisorScriptRoot.set.items():
            was = SupervisorScriptRoot.unset[site]
            print(f'{site}: same={marks == was}')
            for m in marks:
                print(f'    {m}')
        SupervisorScriptRoot.doClassCleanups()
    else:
        unittest.main()
