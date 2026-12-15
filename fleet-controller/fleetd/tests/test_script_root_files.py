"""`FLEET_SCRIPT_ROOT`: the two start-up checks of the root and the list
they use (`fleetd/script_root.py`, `fleetd/script_root_files.txt`), and the
two reads fleetd made from the installed plugin (agent files, the Playwright
MCP definition).

`ListHoldsEveryLookup` is static. It fails when a lookup site names a
pipeline file the list does not hold. What it reads:

  - the arguments of every `fleet_script_root_lib` call, and the second
    argument of every `_fleet_pipeline_file` call, in
    `fleet-controller/lib/*.sh` and `bin/*.sh`;
  - the `script` column of `helpers.tsv`;
  - every quoted `<name>.sh` or `<name>.json` in a fleetd module that is a
    file of ticket-auto-pipeline and not one of fleet-controller.

What it cannot see: a name built at run time or held in a variable (the
three such kinds, table scripts, agents and board drivers, are read from
the root at start instead and tested in `Completeness`); a file a pipeline
script loads from beside itself; a lookup in a pipeline script (three such
names are on the list by hand: `workflow.json`, `outbox-drain.sh`,
`validate-linear-config.sh`, the post-mortem's issue template).

Not a protection: fleetd and its workers are one Linux user. The trust rules
here say who could change the folder by its layout; they stop nothing.
"""
import os
import re
import stat
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

_PLUGIN_ROOT = Path(__file__).resolve().parent.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

from fleetd import helper, phase_dispatch, script_root  # noqa: E402
from fleetd import supervisor  # noqa: E402
from fleetd import control_facts_flag  # noqa: E402

# Pipeline files the flag needs, checked by its own start gate with the flag
# on only (control_facts_flag.ROOT_FILES, CONTROL_FACTS_ROOT_STALE). On the
# list they would refuse a root built from an older pipeline with the flag
# off (design D1, F15).
_FLAG_ONLY = {Path(name).name for name in control_facts_flag.ROOT_FILES}

SETTING = helper.SCRIPT_ROOT_SETTING
_PIPELINE = _PLUGIN_ROOT.parent / 'ticket-auto-pipeline'
_TABLE = ('{"steps": [{"spawn": {"agent": "ticket-auto-pipeline:a-agent"},'
          ' "pre_dispatch": [{"kind": "bash", "script": "one.sh"}]},'
          ' {"spawn": {"agent": "other-plugin:b-agent"}}]}\n')


class _Root(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='script-root-files-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        # Two levels, so a parent's mode can be changed without touching
        # the temporary folder itself.
        self.root = self.tmp / 'parent' / 'root'
        for name in script_root.listed_files():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            self._blank(path)
        (self.root / script_root.VERSION_FILE).write_text(
            script_root.minimum_version() + '\n')
        self._strict(self.tmp)

    def _blank(self, path):
        """An empty file; the dispatch table must still be JSON."""
        path.write_text('{"steps": [{}]}' if path.name.endswith('.json')
                        else '')

    def _linear(self):
        (self.root / 'lib' / 'board-drivers').mkdir(exist_ok=True)
        (self.root / 'lib' / 'board-drivers' / 'linear.sh').write_text('')

    def _strict(self, top):
        for folder, dirs, files in os.walk(top):
            os.chmod(folder, 0o755)
            for name in files:
                os.chmod(os.path.join(folder, name), 0o644)

    def problems(self, **options):
        options.setdefault('zones', [])
        options.setdefault('parents_below', self.tmp)
        return script_root.script_root_trust_problems(self.root, **options)


class TrustRules(_Root):
    def test_a_strict_root_has_no_problem(self):
        self.assertEqual(self.problems(), [])
        self.assertIsNone(script_root.script_root_trust_problem(
            self.root, zones=[], parents_below=self.tmp))

    def test_owner_the_root_a_parent_and_a_file(self):
        other = os.geteuid() + 1
        found = self.problems(uid=other)
        self.assertIn('the folder itself is owned by another user', found)
        self.assertIn('the parent folder 1 level(s) above it is owned by '
                      'another user', found)
        self.assertIn('lib/log-dir.sh is owned by another user', found)

    def test_owner_root_counts_as_fleetds_own(self):
        st = types.SimpleNamespace(st_uid=0, st_mode=0o40755)
        self.assertIsNone(script_root._owner_problem(st, 1000))
        st = types.SimpleNamespace(st_uid=1000, st_mode=0o40755)
        self.assertIsNone(script_root._owner_problem(st, 1000))
        st = types.SimpleNamespace(st_uid=1001, st_mode=0o40755)
        self.assertEqual(script_root._owner_problem(st, 1000),
                         'is owned by another user')

    def test_group_or_other_write(self):
        cases = {
            (self.root, 0o775): 'the folder itself can be written by its '
                                'group or by others',
            (self.root, 0o757): 'the folder itself can be written by its '
                                'group or by others',
            (self.root.parent, 0o775): 'the parent folder 1 level(s) above '
                                       'it can be written by its group or '
                                       'by others',
            (self.root / 'lib', 0o775): 'lib can be written by its group or '
                                        'by others',
            (self.root / 'lib' / 'events.sh', 0o664):
                'lib/events.sh can be written by its group or by others',
            (self.root / 'ticket-flow' / 'workflow.json', 0o646):
                'ticket-flow/workflow.json can be written by its group or '
                'by others',
        }
        for (path, mode), text in cases.items():
            with self.subTest(path=path.name, mode=oct(mode)):
                before = stat.S_IMODE(os.lstat(path).st_mode)
                os.chmod(path, mode)
                try:
                    self.assertEqual(self.problems(), [text])
                finally:
                    os.chmod(path, before)
        self.assertEqual(self.problems(), [])

    def test_a_parent_above_the_test_folder_is_looked_at_by_default(self):
        # Without the test's stop the walk goes up to /: a temporary folder
        # is writable by others, and that is reported.
        found = script_root.script_root_trust_problems(self.root, zones=[])
        self.assertTrue(any('parent folder' in text and 'group or by others'
                            in text for text in found), found)

    def test_a_symbolic_link_in_the_root(self):
        (self.root / 'lib' / 'link.sh').symlink_to(
            self.root / 'lib' / 'events.sh')
        (self.root / 'linked-folder').symlink_to(self.root / 'lib')
        self.assertEqual(self.problems(), [
            'linked-folder is a symbolic link',
            'lib/link.sh is a symbolic link'])

    def test_a_symbolic_link_in_the_path_of_the_root(self):
        link = self.tmp / 'link'
        link.symlink_to(self.root)
        found = script_root.script_root_trust_problems(
            link, zones=[], parents_below=self.tmp)
        self.assertEqual(found, ['a symbolic link is part of its path'])

    def test_every_file_is_regular(self):
        os.mkfifo(self.root / 'lib' / 'pipe')
        self.assertEqual(self.problems(), ['lib/pipe is not a regular file'])

    def test_each_place_a_worker_writes(self):
        base = {'HOME': '/nonexistent/home', 'FLEETD_WORKSPACE': '/nonexistent/ws'}
        cases = {
            'HOME': "it is inside the workers' home folder",
            'FLEETD_WORKSPACE': 'it is inside the fleetd workspace',
            'FLEET_WORKER_EXCHANGE_DIR':
                'it is inside the worker exchange directory',
            'REPOS_ROOT': 'it is inside REPOS_ROOT',
            'FLEET_PIPELINE_LOG_DIR': 'it is inside the pipeline log directory',
        }
        for name, text in cases.items():
            for zone in (self.root, self.root.parent):
                with self.subTest(name=name, zone=zone.name):
                    env = dict(base, **{name: str(zone)})
                    found = script_root.script_root_trust_problems(
                        self.root, zones=script_root.worker_zones(env),
                        parents_below=self.tmp)
                    self.assertEqual(found, [text])
        # A folder beside the root, or one whose name only starts the same.
        for zone in (self.tmp / 'parent' / 'roo', self.tmp / 'elsewhere'):
            env = dict(base, REPOS_ROOT=str(zone))
            self.assertEqual(script_root.script_root_trust_problems(
                self.root, zones=script_root.worker_zones(env),
                parents_below=self.tmp), [])

    def test_the_workspace_is_the_current_folder_when_not_named(self):
        with mock.patch('os.getcwd', return_value=str(self.root.parent)):
            zones = script_root.worker_zones({'HOME': '/nonexistent/home'})
        self.assertIn(('the fleetd workspace', str(self.root.parent)), zones)

    def test_temporary_folders(self):
        for name in ('TMPDIR', 'TICKET_TMP_DIR'):
            with self.subTest(name=name):
                zones = script_root.temp_folders({name: str(self.root.parent)})
                self.assertIn(('a temporary folder', str(self.root.parent)),
                              zones)
                self.assertEqual(
                    self.problems(zones=[z for z in zones
                                         if z[1] == str(self.root.parent)]),
                    ['it is inside a temporary folder'])
        fixed = [path for _what, path in script_root.temp_folders({})]
        for path in ('/tmp', '/var/tmp'):
            self.assertIn(os.path.realpath(path), fixed)
        # With the real lists this root, made by tempfile, is in one.
        found = script_root.script_root_trust_problems(
            self.root, environ={'HOME': '/nonexistent/home',
                                'FLEETD_WORKSPACE': '/nonexistent/ws'},
            parents_below=self.tmp)
        self.assertEqual(found, ['it is inside a temporary folder'])

    def test_a_place_is_named_once(self):
        # A temporary folder inside another one is two zones, one text.
        zones = [('a temporary folder', str(self.tmp)),
                 ('a temporary folder', str(self.root.parent)),
                 ('REPOS_ROOT', str(self.root.parent))]
        self.assertEqual(self.problems(zones=zones),
                         ['it is inside a temporary folder',
                          'it is inside REPOS_ROOT'])

    def test_one_text_with_a_count_and_never_an_exception(self):
        os.chmod(self.root, 0o775)
        os.chmod(self.root / 'lib', 0o775)
        self.assertEqual(
            script_root.script_root_trust_problem(
                self.root, zones=[], parents_below=self.tmp),
            'the folder itself can be written by its group or by others '
            '(and 1 more)')
        gone = script_root.script_root_trust_problem(
            self.tmp / 'absent', zones=[], parents_below=self.tmp)
        self.assertEqual(gone, 'the check could not run (FileNotFoundError)')

    def test_the_warning_names_the_setting_and_never_the_value(self):
        self.assertIsNone(script_root.trust_warning({}))
        self.assertIsNone(script_root.trust_warning({SETTING: ''}))
        text = script_root.trust_warning({
            SETTING: str(self.root), 'HOME': '/nonexistent/home',
            'FLEETD_WORKSPACE': '/nonexistent/ws'})
        self.assertIn(SETTING, text)
        self.assertIn('a worker could change', text)
        self.assertIn('warning in this version', text)
        self.assertNotIn(str(self.root), text)
        self.assertNotIn(str(self.tmp), text)

    def test_there_is_no_setting_for_the_check(self):
        source = (_PLUGIN_ROOT / 'fleetd' / 'script_root.py').read_text()
        names = set(re.findall(r"env\.get\('([A-Z_]+)'", source))
        self.assertEqual(names, {
            'HOME', 'FLEETD_WORKSPACE', 'FLEET_WORKER_EXCHANGE_DIR',
            'REPOS_ROOT', 'FLEET_PIPELINE_LOG_DIR', 'TMPDIR',
            'TICKET_TMP_DIR'})
        self.assertNotIn('os.environ.get', source)


class Completeness(_Root):
    def _env(self, **names):
        return dict({SETTING: str(self.root)}, **names)

    def test_a_built_root_lacks_nothing(self):
        self.assertEqual(script_root.script_root_missing(self.root, {}),
                         ['lib/board-drivers/linear.sh'])
        (self.root / 'lib' / 'board-drivers').mkdir()
        (self.root / 'lib' / 'board-drivers' / 'linear.sh').write_text('')
        self.assertEqual(script_root.script_root_missing(self.root, {}), [])
        self.assertIsNone(script_root.incomplete_refusal(self._env()))

    def test_each_listed_file_is_asked_for(self):
        (self.root / 'lib' / 'board-drivers').mkdir()
        (self.root / 'lib' / 'board-drivers' / 'linear.sh').write_text('')
        for name in script_root.listed_files():
            with self.subTest(name=name):
                path = self.root / name
                path.unlink()
                try:
                    self.assertEqual(
                        script_root.script_root_missing(self.root, {}), [name])
                    if name == helper.DISPATCH_TABLE_IN_ROOT:
                        # The older check refuses a root with no table.
                        self.assertIsNotNone(
                            helper.script_root_refusal(self._env()))
                        self.assertIsNone(
                            script_root.incomplete_refusal(self._env()))
                        continue
                    code, setting, message = script_root.incomplete_refusal(
                        self._env())
                    self.assertEqual((code, setting),
                                     (script_root.INCOMPLETE_CODE, SETTING))
                    self.assertIn(f'missing: {name}.', message)
                    self.assertNotIn(str(self.root), message)
                finally:
                    self._blank(path)

    def test_a_root_from_before_worker_zone_is_whole(self):
        """lib/worker-zone.sh came with a later pipeline than requires.tsv
        asks for, and the libraries load it from beside themselves: a root
        built before it must not stop a fleet-only upgrade."""
        self.assertFalse((self.root / 'lib/worker-zone.sh').exists())
        self.assertNotIn('lib/worker-zone.sh', script_root.listed_files())
        (self.root / 'lib' / 'board-drivers').mkdir()
        (self.root / 'lib' / 'board-drivers' / 'linear.sh').write_text('')
        self.assertEqual(script_root.script_root_missing(self.root, {}), [])
        self.assertIsNone(script_root.incomplete_refusal(self._env()))

    def test_a_link_or_a_folder_is_not_the_file(self):
        (self.root / 'lib' / 'board-drivers').mkdir()
        (self.root / 'lib' / 'board-drivers' / 'linear.sh').write_text('')
        target = self.root / 'lib' / 'events.sh'
        target.unlink()
        target.symlink_to(self.root / 'lib' / 'heartbeat.sh')
        self.assertEqual(script_root.script_root_missing(self.root, {}),
                         ['lib/events.sh'])
        target.unlink()
        target.mkdir()
        self.assertEqual(script_root.script_root_missing(self.root, {}),
                         ['lib/events.sh'])

    def test_what_the_roots_own_table_names(self):
        self._linear()
        (self.root / helper.DISPATCH_TABLE_IN_ROOT).write_text(_TABLE)
        self.assertEqual(script_root.table_files(self.root),
                         ['lib/one.sh', 'agents/a-agent.md'])
        missing = script_root.script_root_missing(
            self.root, {'FLEET_BOARD_DRIVERS': ''})
        self.assertEqual(missing, ['lib/one.sh', 'agents/a-agent.md'])
        (self.root / 'lib' / 'one.sh').write_text('')
        (self.root / 'agents').mkdir()
        (self.root / 'agents' / 'a-agent.md').write_text('')
        self.assertEqual(script_root.script_root_missing(
            self.root, {'FLEET_BOARD_DRIVERS': ''}), [])

    def test_a_table_name_that_is_a_path_is_not_followed(self):
        (self.root / helper.DISPATCH_TABLE_IN_ROOT).write_text(
            '{"a": {"script": "../../x.sh", "agent": '
            '"ticket-auto-pipeline:../y"}}')
        self.assertEqual(script_root.table_files(self.root), [])

    def test_the_configured_board_drivers(self):
        self.assertEqual(script_root.driver_files({}),
                         ['lib/board-drivers/linear.sh'])
        self.assertEqual(
            script_root.driver_files(
                {'FLEET_BOARD_DRIVERS': ' linear, recorder ,,../x'}),
            ['lib/board-drivers/linear.sh', 'lib/board-drivers/recorder.sh'])

    def test_an_empty_driver_setting_is_linear(self):
        # `outbox-drain.sh` reads an empty value as its default.
        # A value that is not empty and yields no name is no driver, as in
        # `outbox-drain.sh` (its default is for an empty value only; a name
        # made of spaces has no script and is skipped) and in `pusher.py`.
        for value in ('', ' ', ',', ' , ', ',,'):
            with self.subTest(value=value):
                want = (['lib/board-drivers/linear.sh'] if not value
                        else [])
                self.assertEqual(script_root.driver_files(
                    {'FLEET_BOARD_DRIVERS': value}), want)
                self.assertIsNone(script_root.driver_problem(
                    {'FLEET_BOARD_DRIVERS': value}))
        self.assertEqual(script_root.script_root_missing(
            self.root, {'FLEET_BOARD_DRIVERS': ' , '}), [])
        self.assertEqual(
            script_root.script_root_missing(
                self.root, {'FLEET_BOARD_DRIVERS': ''}),
            ['lib/board-drivers/linear.sh'])

    def test_a_driver_name_that_is_not_plain_is_named(self):
        self._linear()
        self.assertIsNone(script_root.driver_problem({}))
        self.assertIsNone(script_root.driver_problem(
            {'FLEET_BOARD_DRIVERS': 'linear,recorder'}))
        for value in ('../evil', 'linear,../evil', 'a/b', '-x', 'a b'):
            with self.subTest(value=value):
                env = self._env(FLEET_BOARD_DRIVERS=value)
                missing = script_root.script_root_missing(self.root, env)
                self.assertEqual(len(missing), 1, missing)
                self.assertIn('FLEET_BOARD_DRIVERS', missing[0])
                self.assertIn('not a plain name', missing[0])
                _code, _setting, message = script_root.incomplete_refusal(
                    env)
                self.assertNotIn('evil', message)
                self.assertNotIn(value, message)

    def test_a_table_that_is_not_json_is_a_refusal(self):
        self._linear()
        table = self.root / helper.DISPATCH_TABLE_IN_ROOT
        for text in ('', '{ not json', '\x00\x01'):
            with self.subTest(text=text):
                table.write_text(text)
                self.assertEqual(
                    script_root.script_root_missing(self.root, {}),
                    [f'{helper.DISPATCH_TABLE_IN_ROOT} (not valid JSON)'])
                _code, _setting, message = script_root.incomplete_refusal(
                    self._env())
                self.assertIn(helper.DISPATCH_TABLE_IN_ROOT, message)
        # Valid JSON of another shape: fleetd could load no step from it.
        for text in ('[]', '"x"', '{}', '7', 'null', '{"steps": {}}',
                     '{"steps": []}', '{"steps": "x"}', '[{"steps": [1]}]'):
            with self.subTest(text=text):
                table.write_text(text)
                missing = script_root.script_root_missing(self.root, {})
                self.assertEqual(len(missing), 1, missing)
                self.assertTrue(missing[0].startswith(
                    helper.DISPATCH_TABLE_IN_ROOT), missing)
                self.assertIn('not a dispatch table', missing[0])
        table.write_text('{"steps": [{"id": "STEP_1"}]}')
        self.assertEqual(script_root.script_root_missing(self.root, {}), [])
        table.write_text('[' * 100000)
        self.assertEqual(len(script_root.script_root_missing(self.root, {})),
                         1)

    def test_the_minimum_is_the_line_of_requires_tsv(self):
        lines = [line.split('\t') for line in
                 (_PLUGIN_ROOT / 'requires.tsv').read_text().splitlines()]
        want = [parts[1].strip() for parts in lines
                if parts[0] == 'ticket-auto-pipeline'][-1]
        self.assertEqual(script_root.minimum_version(), want)
        self.assertIsNone(script_root.minimum_version(self.tmp / 'absent'))

    def test_a_root_older_than_the_minimum_is_a_refusal(self):
        self._linear()
        requires = self.tmp / 'requires.tsv'
        requires.write_text('# a comment\nother-plugin\t9.9.9\n'
                            'ticket-auto-pipeline\t0.203.0\n')
        marker = self.root / script_root.VERSION_FILE
        cases = {'0.203.0': None, '0.203.1': None, '1.0.0': None,
                 '0.1000.0': None,
                 '0.202.0': 'needs 0.203.0 or later',
                 '0.202.99': 'needs 0.203.0 or later',
                 '0.99.9': 'needs 0.203.0 or later',
                 '': 'does not hold a version',
                 'v0.203.0': 'does not hold a version',
                 '0.203': 'does not hold a version',
                 '1.2': 'does not hold a version',
                 '0.203.0.1': 'does not hold a version',
                 '0.203.0\nx': 'does not hold a version',
                 # Digits that are not ASCII, and a part too long to be a
                 # version: not a version, and no exception.
                 '\u0660.\u0662\u0660\u0663.\u0660':
                     'does not hold a version',
                 '\uff10.\uff12\uff10\uff13.\uff10':
                     'does not hold a version',
                 '0.' + '9' * 5000 + '.0': 'does not hold a version',
                 '0.1234567890.0': 'does not hold a version',
                 '0.123456789.0': None}
        for text, want in cases.items():
            with self.subTest(version=text):
                marker.write_text(text + '\n')
                got = script_root.version_problem(self.root, requires)
                if want is None:
                    self.assertIsNone(got)
                else:
                    self.assertIn(want, got)
                    self.assertTrue(got.startswith(script_root.VERSION_FILE))
        marker.unlink()
        self.assertIn('the build script writes it',
                      script_root.version_problem(self.root, requires))
        marker.symlink_to(self.root / 'lib' / 'events.sh')
        self.assertIsNotNone(script_root.version_problem(self.root, requires))
        marker.unlink()
        # No minimum that can be read: a refusal, never a pass.
        marker.write_text('0.203.0\n')
        for text in ('other-plugin\t9.9.9\n', '',
                     'ticket-auto-pipeline\t1.2\n',
                     'ticket-auto-pipeline\tlatest\n',
                     'ticket-auto-pipeline\t0.' + '9' * 5000 + '.0\n',
                     'ticket-auto-pipeline\t\u0660.\u0662.\u0663\n',
                     'ticket-auto-pipeline 0.203.0\n',
                     # The last line of the plugin is the one that counts.
                     'ticket-auto-pipeline\t0.203.0\n'
                     'ticket-auto-pipeline\tsoon\n'):
            with self.subTest(requires=text[:40]):
                requires.write_text(text)
                self.assertIsNone(script_root.minimum_version(requires))
                self.assertEqual(
                    script_root.version_problem(self.root, requires),
                    script_root.NO_MINIMUM)
                self.assertEqual(
                    script_root.source_problem('9.9.9', requires),
                    script_root.NO_MINIMUM)
        for missing_file in (self.tmp / 'absent', self.tmp):
            self.assertEqual(
                script_root.version_problem(self.root, missing_file),
                script_root.NO_MINIMUM)
        with mock.patch.object(script_root, 'REQUIRES', self.tmp / 'absent'):
            missing = script_root.script_root_missing(self.root, {})
            self.assertEqual(missing, [script_root.NO_MINIMUM])
            _code, _setting, message = script_root.incomplete_refusal(
                self._env())
            self.assertIn('requires.tsv', message)
            self.assertEqual(script_root.main(['source-version', '9.9.9']), 1)
        marker.unlink()
        # What the build asks before it writes anything.
        requires.write_text('ticket-auto-pipeline\t0.203.0\n')
        for version, want in (('0.203.0', None), ('0.204.1', None),
                              ('0.202.9', 'needs 0.203.0 or later'),
                              ('1.2', 'not three numbers'),
                              ('0.202', 'not three numbers'),
                              ('', 'not three numbers'),
                              ('0.' + '9' * 5000 + '.0', 'not three numbers'),
                              ('\uff10.\uff12\uff10\uff13.\uff10',
                               'not three numbers')):
            with self.subTest(source=version[:20]):
                got = script_root.source_problem(version, requires)
                if want is None:
                    self.assertIsNone(got)
                else:
                    self.assertIn(want, got)
        # The start-up check carries it.
        missing = script_root.script_root_missing(self.root, {})
        self.assertEqual(len(missing), 1)
        self.assertIn(script_root.VERSION_FILE, missing[0])
        code, _setting, message = script_root.incomplete_refusal(self._env())
        self.assertEqual(code, script_root.INCOMPLETE_CODE)
        self.assertIn(script_root.VERSION_FILE, message)

    def test_the_stamp_files_the_build_script_reads(self):
        stamp = self.tmp / 'stamp.json'
        stamp.write_text('{"files": ["lib/a.sh", "/abs", "../up", 7, "",'
                         ' "ticket-flow/flow.sh"]}')
        self.assertEqual(script_root.stamp_files(stamp),
                         ['lib/a.sh', 'ticket-flow/flow.sh'])
        for text in ('', '[]', '{"files": "x"}', '{}'):
            stamp.write_text(text)
            self.assertEqual(script_root.stamp_files(stamp), [])
        self.assertEqual(script_root.stamp_files(self.tmp / 'absent'), [])
        self.assertEqual(script_root.main(['stamp-files', str(stamp)]), 1)

    def test_a_list_that_cannot_be_read_is_a_refusal(self):
        self._linear()
        with mock.patch.object(script_root, 'FILES', self.tmp / 'absent'):
            missing = script_root.script_root_missing(
                self.root, {'FLEET_BOARD_DRIVERS': ''})
            self.assertEqual(len(missing), 1)
            self.assertIn('script_root_files.txt', missing[0])
            self.assertIsNotNone(script_root.incomplete_refusal(self._env()))

    def test_unset_or_unusable_is_not_this_checks_answer(self):
        self.assertIsNone(script_root.incomplete_refusal({}))
        self.assertIsNone(script_root.incomplete_refusal({SETTING: ''}))
        self.assertIsNone(script_root.incomplete_refusal(
            {SETTING: 'relative/root'}))
        self.assertIsNone(script_root.incomplete_refusal(
            {SETTING: str(self.tmp / 'absent')}))

    def test_a_long_list_is_cut(self):
        empty = self.tmp / 'empty'
        for folder in helper.ROOT_FOLDERS:
            (empty / folder).mkdir(parents=True)
        (empty / helper.DISPATCH_TABLE_IN_ROOT).write_text('{}')
        _code, _setting, message = script_root.incomplete_refusal(
            {SETTING: str(empty)})
        self.assertRegex(message, r'\(and \d+ more\)')

    def test_the_command_the_build_script_runs(self):
        self.assertEqual(script_root.main(['files']), 0)
        self.assertEqual(script_root.main(['nothing']), 2)
        self.assertEqual(script_root.main(['check', str(self.root)]), 1)
        self.assertEqual(script_root.main(['minimum']), 0)
        self.assertEqual(script_root.main(
            ['source-version', script_root.minimum_version()]), 0)
        self.assertEqual(script_root.main(['source-version', '0.0.1']), 1)
        self.assertEqual(script_root.main(['source-version', '1.2']), 1)


@unittest.skipUnless(_PIPELINE.is_dir(), 'no ticket-auto-pipeline checkout')
class ListHoldsEveryLookup(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.listed = script_root.listed_files()
        cls.names = {os.path.basename(name) for name in cls.listed}

    @staticmethod
    def _in_checkout(name):
        """A root path as the path in a pipeline checkout."""
        top = name.split('/', 1)[0]
        if top in ('lib', 'mcp', 'agents'):
            return _PIPELINE / name
        return _PIPELINE / 'skills' / name

    def test_no_duplicate_and_every_listed_file_is_shipped(self):
        self.assertEqual(len(self.listed), len(set(self.listed)))
        self.assertGreater(len(self.listed), 40)
        for name in self.listed:
            with self.subTest(name=name):
                self.assertTrue(self._in_checkout(name).is_file(),
                                f'{name} is on the list and the pipeline '
                                f'does not ship it')

    def _code_lines(self):
        for folder in ('lib', 'bin'):
            for path in sorted((_PLUGIN_ROOT / folder).glob('*.sh')):
                for line in path.read_text().splitlines():
                    if not line.lstrip().startswith('#'):
                        yield path.name, line

    def test_every_lookup_of_a_fleet_script_is_on_the_list(self):
        seen = 0
        for file_name, line in self._code_lines():
            for found in re.finditer(r'fleet_script_root_lib((?:[ \t]+[^ \t;)|&]+)*)',
                                     line):
                for arg in found.group(1).split():
                    if arg.startswith(('>', '2>')):
                        break
                    if arg == '"../${2:-}"':
                        # `_fleet_pipeline_file`: its callers are read below.
                        self.assertEqual(file_name, 'fleet-detect.sh')
                        continue
                    self.assertRegex(arg, r'^(\.\./)?[A-Za-z0-9._/-]+$',
                                     f'{file_name}: an argument that is no '
                                     f'plain file name: {arg}')
                    name = arg[3:] if arg.startswith('../') else f'lib/{arg}'
                    self.assertIn(name, self.listed, f'{file_name} looks up '
                                  f'{name}: add it to script_root_files.txt')
                    seen += 1
            for found in re.finditer(
                    r'_fleet_pipeline_file[ \t]+"[^"]*"[ \t]+"([^"]*)"', line):
                self.assertIn(found.group(1), self.listed,
                              f'{file_name} looks up {found.group(1)}: add '
                              f'it to script_root_files.txt')
                seen += 1
        self.assertGreater(seen, 30)

    def test_every_pipeline_script_of_the_helper_table_is_on_the_list(self):
        own = {'fleet-env-check', 'lib-sync-check'}
        # A flag-on helper's script is checked by the flag's own start gate
        # instead (control_facts_flag.ROOT_FILES; F15).
        seen = 0
        for helper_id, row in helper.read_table().items():
            if helper_id in own or "fleet-controller's own lib" in row['script']:
                continue
            for name in re.findall(r'[A-Za-z0-9_<>/-]+\.sh', row['script']):
                if name == 'board-drivers/<name>.sh':
                    continue  # read from FLEET_BOARD_DRIVERS at start
                if name in _FLAG_ONLY:
                    continue
                self.assertIn(name, self.names, f'helpers.tsv row '
                              f'{helper_id} runs {name}: add it to '
                              f'script_root_files.txt')
                seen += 1
        self.assertGreater(seen, 25)

    def test_every_pipeline_file_a_fleetd_module_names_is_on_the_list(self):
        own = {path.name for folder in ('lib', 'bin', 'fleetd')
               for path in (_PLUGIN_ROOT / folder).iterdir()}
        shipped = {path.name for pattern in ('lib/*', 'skills/*/*', 'mcp/*')
                   for path in _PIPELINE.glob(pattern) if path.is_file()}
        # Checked in the root by the flag's own start gate, with the flag on
        # only (control_facts_flag.py, CONTROL_FACTS_ROOT_STALE). On the
        # list it would refuse a root built from an older pipeline with the
        # flag off (design D1, F15).
        shipped -= _FLAG_ONLY
        # Used in a two-user deployment only, where the self-check's item
        # `control-git` looks for it. On the list it would refuse, with one
        # user, a root built from an older pipeline.
        shipped -= {'worker-job.sh'}
        seen = 0
        for path in sorted((_PLUGIN_ROOT / 'fleetd').glob('*.py')):
            for name in set(re.findall(
                    r'''['"/]([A-Za-z0-9_-]+\.(?:sh|json))['"]''',
                    path.read_text())):
                if name in own or name not in shipped:
                    continue
                self.assertIn(name, self.names, f'{path.name} names the '
                              f'pipeline file {name}: add it to '
                              f'script_root_files.txt')
                seen += 1
        self.assertGreater(seen, 25)

    def test_the_real_table_and_agents_are_in_a_checkout(self):
        # What the start-up check adds from the root's own table, shown on
        # the real table: each name is a file the build script copies.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'ticket-flow').mkdir()
            (root / helper.DISPATCH_TABLE_IN_ROOT).write_text(
                (_PIPELINE / 'skills' / 'ticket-flow'
                 / 'dispatch-table.json').read_text())
            names = script_root.table_files(root)
        self.assertGreater(len([n for n in names if n.startswith('agents/')]), 5)
        self.assertGreater(len([n for n in names if n.startswith('lib/')]), 5)
        for name in names + script_root.driver_files({}):
            with self.subTest(name=name):
                self.assertTrue(self._in_checkout(name).is_file())


class ReadsThatCameFromTheInstallRecord(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='script-root-reads-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        self.root = self.tmp / 'root'
        (self.root / 'mcp').mkdir(parents=True)
        self.installed = self.tmp / 'installed'
        (self.installed / 'mcp').mkdir(parents=True)
        (self.installed / 'mcp' / 'playwright.json').write_text('{}')

    def env(self, **names):
        return mock.patch.dict(os.environ, names, clear=True)

    def lookup(self):
        return mock.patch.object(
            phase_dispatch, '_newest_installed_ticket_auto_pipeline_root',
            return_value=self.installed)

    def test_set_the_agent_file_is_the_roots(self):
        with self.env(**{SETTING: str(self.root)}), self.lookup() as lookup:
            self.assertEqual(
                phase_dispatch._agent_md_path('ticket-auto-pipeline:x-agent'),
                self.root / 'agents' / 'x-agent.md')
            self.assertIsNone(phase_dispatch._agent_md_path(None))
            # A folder a caller hands in (tests do) still wins.
            self.assertEqual(
                phase_dispatch._agent_md_path('p:x', ticket_auto_root=self.tmp),
                self.tmp / 'agents' / 'x.md')
        lookup.assert_not_called()

    def test_unset_the_agent_file_is_found_as_before(self):
        for value in ({}, {SETTING: ''}):
            with self.env(**value), self.lookup() as lookup:
                self.assertEqual(
                    phase_dispatch._agent_md_path('p:x-agent'),
                    self.installed / 'agents' / 'x-agent.md')
            lookup.assert_called_once_with()
        with self.env(), mock.patch.object(
                phase_dispatch, '_newest_installed_ticket_auto_pipeline_root',
                return_value=None):
            self.assertEqual(
                phase_dispatch._agent_md_path('p:x-agent'),
                phase_dispatch._PLUGIN_ROOT / 'ticket-auto-pipeline'
                / 'agents' / 'x-agent.md')

    def test_set_the_playwright_definition_is_the_roots_or_nothing(self):
        with self.env(**{SETTING: str(self.root)}), self.lookup() as lookup:
            self.assertIsNone(supervisor._playwright_mcp_config_path())
            (self.root / 'mcp' / 'playwright.json').write_text('{}')
            self.assertEqual(supervisor._playwright_mcp_config_path(),
                             self.root / 'mcp' / 'playwright.json')
        lookup.assert_not_called()

    def test_set_a_file_a_person_names_still_wins(self):
        named = self.tmp / 'named.json'
        named.write_text('{}')
        with self.env(**{SETTING: str(self.root),
                         'FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG': str(named)}):
            self.assertEqual(supervisor._playwright_mcp_config_path(), named)

    def test_unset_the_playwright_definition_is_found_as_before(self):
        for value in ({}, {SETTING: ''}):
            with self.env(**value), self.lookup() as lookup:
                self.assertEqual(
                    supervisor._playwright_mcp_config_path(),
                    self.installed / 'mcp' / 'playwright.json')
            lookup.assert_called_once_with()


if __name__ == '__main__':
    unittest.main()
