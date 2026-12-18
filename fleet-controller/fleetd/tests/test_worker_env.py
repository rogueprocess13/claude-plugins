"""The worker environment builder (`fleetd/worker_env.py`).

No process is started here; `test_worker_env_children.py` has the tests on
real children. Every name and value below is made up.
"""
import json
import os
import re
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import spawn_backend  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import worker_env  # noqa: E402

GOLDEN_DIR = Path(__file__).resolve().parent / 'fixtures' / 'worker-env'
REPO_ROOT = Path(__file__).resolve().parents[3]

# The same made-up fleetd environment the golden files were recorded under
# (test_spawn_backend.FIXED_ENV).
FIXED_ENV = {
    'PATH': '/usr/bin:/bin',
    'HOME': '/nonexistent-home',
    'LC_ALL': 'C.UTF-8',
    'MADE_UP_PROJECT_VAR': 'alpha',
    'FLEET_MADE_UP_SETTING': 'beta',
    'FLEET_PLAYWRIGHT_MCP_CONFIG': 'inherited-must-go',
    'FLEET_WORKER_SETTING_SOURCES': 'inherited-must-go',
    'LOG_FILE': 'inherited-must-go',
    'FLEET_WORKER_PID': '999999',
    'FLEET_WORKER_START_TICKS': '1',
    'GIT_PAGER': 'less',
    'TAP_LOG': 'from-fleetd',
}


def build(environ, mode=worker_env.MODE_ALLOWLIST, kind='worker',
          fleet_values=None, extra_env=None):
    return worker_env.build(kind, mode, environ, fleet_values or {},
                            extra_env)[0]


class InheritIsTheRecordedEnvironment(unittest.TestCase):
    """Default mode against the files recorded before the block moved."""

    def _built(self, phase, extra_env):
        with mock.patch.dict(os.environ, FIXED_ENV, clear=True), \
                mock.patch.object(sup_mod, 'FLEET_OTEL_HEADERS',
                                  'x-made-up=1'), \
                mock.patch.object(sup_mod, 'FLEET_OTEL_WORKER_EXPORT_MS',
                                  2000), \
                mock.patch.object(sup_mod, 'FLEET_OTEL_WORKER_ENVIRONMENT',
                                  'pipeline'), \
                mock.patch.object(worker_env, 'write_report'):
            env = sup_mod._build_worker_env(
                ['made-up'], 'T-1', 1, '<state_dir>', '<state_dir>',
                'run-made-up', phase, extra_env)
        env['FLEET_VERSION'] = '<version>'
        return env

    def _golden(self, name):
        env = json.loads((GOLDEN_DIR / name).read_text())
        for injected in spawn_backend.BACKEND_INJECTED:
            env.pop(injected)
        return env

    def test_whole_ticket(self):
        self.assertEqual(self._built('', None),
                         self._golden('whole-ticket.json'))

    def test_phase(self):
        self.assertEqual(
            self._built('IMPLEMENT',
                        {'TAP_LOG': '/made-up/logs/T-1-pipeline.log',
                         'HB_LOG_FILE': '/made-up/logs/T-1-heartbeat.log',
                         'MADE_UP_PHASE_NUMBER': 7}),
            self._golden('phase.json'))

    def test_inherit_passes_everything_even_a_never_list_name(self):
        env = build({'SLACK_BOT_TOKEN': 'x', 'LD_PRELOAD': 'y', 'ODD': 'z'},
                    mode=worker_env.MODE_INHERIT)
        self.assertEqual(env, {'SLACK_BOT_TOKEN': 'x', 'LD_PRELOAD': 'y',
                               'ODD': 'z'})


class Lists(unittest.TestCase):

    def test_an_unlisted_name_is_dropped_and_a_listed_one_kept(self):
        env = build({'PATH': '/bin', 'HOME': '/h', 'FLEET_MADE_UP': '1',
                     'MADE_UP_PROJECT_VAR': 'a', 'REPOS_ROOT': '/r',
                     'FLEET_PHASE_DISPATCH_ENABLE': 'true'})
        self.assertEqual(env, {'PATH': '/bin', 'HOME': '/h',
                               'REPOS_ROOT': '/r',
                               'FLEET_PHASE_DISPATCH_ENABLE': 'true'})

    def test_there_is_no_prefix_pass(self):
        for name in ('FLEET_X', 'TICKET_X', 'CLAUDE_CODE_X', 'OTEL_X'):
            self.assertEqual(build({name: '1'}), {}, name)

    def test_the_auto_memory_switch_reaches_a_worker(self):
        """control-enforcement E1: the two-user split sets it for its
        workers; on no list, `allowlist` mode dropped it."""
        name = 'CLAUDE_CODE_DISABLE_AUTO_MEMORY'
        for mode in (worker_env.MODE_ALLOWLIST, worker_env.MODE_INHERIT):
            self.assertEqual(build({name: '1'}, mode=mode).get(name), '1')
        self.assertEqual(worker_env.report_for({name: '1'})['dropped'], [])

    def test_every_group_passes_its_names(self):
        for group, members in worker_env.groups().items():
            for name in members:
                self.assertEqual(build({name: 'v'}), {name: 'v'},
                                 f'{group}: {name}')

    def test_the_borrowed_groups_are_fleetds_own_table(self):
        from fleetd import orchestration
        groups = worker_env.groups()
        for group in worker_env.BORROWED_GROUPS:
            self.assertEqual(groups[group],
                             tuple(orchestration._ENV_SECRETS[group]))

    def test_every_catalog_setting_is_listed(self):
        flags = json.loads(
            (REPO_ROOT / 'fleet-controller' / 'features.json').read_text()
        )['flags']
        self.assertGreater(len(flags), 10)
        listed = worker_env.listed_names()
        for flag in flags:
            self.assertIn(flag['name'], listed)

    def test_no_fixed_list_holds_a_never_list_name_or_the_identity_pair(self):
        # No list names what the never-list removes, the catalog included.
        listed = worker_env.listed_names()
        self.assertEqual([n for n in listed if worker_env.never_rule(n)], [])
        self.assertFalse(listed & set(spawn_backend.BACKEND_INJECTED))

    def test_node_options_is_on_no_list_and_not_on_the_never_list(self):
        self.assertNotIn('NODE_OPTIONS', worker_env.listed_names())
        self.assertIsNone(worker_env.never_rule('NODE_OPTIONS'))
        self.assertEqual(build({'NODE_OPTIONS': '--made-up'}), {})
        self.assertEqual(
            build({'NODE_OPTIONS': '--made-up',
                   'FLEET_WORKER_ENV_ALLOW': 'NODE_OPTIONS'}),
            {'NODE_OPTIONS': '--made-up'})


class Order(unittest.TestCase):

    def test_fleet_values_win_over_the_start_set_and_extra_env_wins_last(self):
        for mode in (worker_env.MODE_INHERIT, worker_env.MODE_ALLOWLIST):
            env = build({'TMPDIR': 'inherited', 'PATH': '/bin'}, mode=mode,
                        fleet_values={'TMPDIR': 'fleet', 'FLEET_GENERATION': '3'},
                        extra_env={'TMPDIR': 'phase', 'TAP_LOG': '/l', 'N': 7})
            self.assertEqual(env, {'PATH': '/bin', 'TMPDIR': 'phase',
                                   'FLEET_GENERATION': '3', 'TAP_LOG': '/l',
                                   'N': '7'}, mode)

    def test_never_inherited_in_either_mode(self):
        environ = {'LOG_FILE': 'x', 'FLEET_PLAYWRIGHT_MCP_CONFIG': 'x',
                   'FLEET_WORKER_SETTING_SOURCES': 'x',
                   'FLEET_WORKER_PID': '1', 'FLEET_WORKER_START_TICKS': '1'}
        for mode in (worker_env.MODE_INHERIT, worker_env.MODE_ALLOWLIST):
            self.assertEqual(build(environ, mode=mode), {}, mode)

    def test_the_script_root_never_reaches_a_worker(self):
        # control-trust-audit: a worker runs the synced copy of the
        # pipeline's scripts and is never told where control finds its own.
        self.assertIn('FLEET_SCRIPT_ROOT', worker_env._NEVER_INHERITED)
        for mode in (worker_env.MODE_INHERIT, worker_env.MODE_ALLOWLIST):
            self.assertEqual(
                build({'FLEET_SCRIPT_ROOT': '/srv/root'}, mode=mode), {}, mode)

    def test_the_start_point_is_never_inherited(self):
        # dispatch-faults-everywhere: only the spawn code sets it, per spawn;
        # a value in fleetd's own environment reaches no worker and no
        # sidecar, and the name is on no list.
        self.assertIn('FLEET_START_POINT', worker_env._NEVER_INHERITED)
        self.assertNotIn('FLEET_START_POINT', worker_env.listed_names())
        for mode in (worker_env.MODE_INHERIT, worker_env.MODE_ALLOWLIST):
            for kind in ('worker', 'sidecar'):
                self.assertEqual(
                    build({'FLEET_START_POINT': 'T-1:3:7:1'}, mode=mode,
                          kind=kind), {}, (mode, kind))
        # Nor does a helper (detect-resume, the fleet scripts): fleetd's
        # environment reaches a helper whole, less this name.
        self.assertEqual(
            build({'FLEET_START_POINT': 'T-1:3:7:1', 'PATH': '/bin'},
                  kind=worker_env.KIND_HELPER), {'PATH': '/bin'})
        from fleetd import helper
        with mock.patch.dict(os.environ, {'FLEET_START_POINT': 'T-1:3:7:1'}):
            self.assertNotIn('FLEET_START_POINT', helper.environ_with())
            self.assertEqual(
                helper.environ_with({'X_NAME': '1'})['X_NAME'], '1')

    def test_the_merge_poll_control_names_never_reach_a_worker(self):
        # control-recorded-facts slice 5 review (M4): fleetd sets them for
        # its own merge-poll helper only.
        for name in ('MERGE_POLL_CONTROL_FILE', 'MERGE_POLL_CONTROL_PRS',
                     'MERGE_POLL_CONTROL_GIVEN_UP'):
            self.assertIn(name, worker_env._NEVER_INHERITED)
            self.assertNotIn(name, worker_env.listed_names())
            for mode in (worker_env.MODE_INHERIT,
                         worker_env.MODE_ALLOWLIST):
                self.assertEqual(build({name: 'stale'}, mode=mode), {},
                                 (name, mode))

    def test_a_phase_can_set_log_file_but_not_the_identity_pair(self):
        env = build({}, extra_env={'LOG_FILE': '/phase.log',
                                   'FLEET_WORKER_PID': '1'})
        self.assertEqual(env, {'LOG_FILE': '/phase.log'})

    def test_the_callers_dicts_are_not_changed(self):
        environ, fleet, extra = {'PATH': '/bin'}, {'A': '1'}, {'B': 2}
        build(environ, fleet_values=fleet, extra_env=extra)
        self.assertEqual((environ, fleet, extra),
                         ({'PATH': '/bin'}, {'A': '1'}, {'B': 2}))


class NoTokenName(unittest.TestCase):
    """dispatch-faults-everywhere R2 (design section 5, review S2): a
    worker's environment carries no name of fleetd's HTTP token, in either
    mode, also when fleetd's own environment has one. Old code: `inherit`
    passed it."""

    TOKENS = ('FLEETD_HTTP_TOKEN', 'FLEETD_TOKEN', 'FLEETD_MADE_UP_TOKEN_FILE',
              'fleetd_http_token')

    def test_both_modes(self):
        environ = {'PATH': '/bin', 'HOME': '/h',
                   **{name: 'secret-marker' for name in self.TOKENS}}
        for mode in (worker_env.MODE_INHERIT, worker_env.MODE_ALLOWLIST):
            for kind in ('worker',):
                with self.subTest(mode=mode, kind=kind):
                    env = build(environ, mode=mode, kind=kind,
                                fleet_values={'FLEET_GENERATION': '2'},
                                extra_env={'FLEET_START_POINT': 'T-1:2:6:1'})
                    self.assertFalse([n for n in env if 'TOKEN' in n.upper()],
                                     env)
                    self.assertNotIn('secret-marker', env.values())
                    self.assertEqual(env['PATH'], '/bin')

    def test_a_helper_and_a_sidecar_keep_it(self):
        """fleetd's own processes: their environment is as before."""
        for kind in ('helper', 'sidecar'):
            env = build({'FLEETD_HTTP_TOKEN': 'x'}, kind=kind,
                        mode=worker_env.MODE_INHERIT)
            self.assertEqual(env.get('FLEETD_HTTP_TOKEN'), 'x', kind)


class NeverList(unittest.TestCase):

    CONTROL = ('SLACK_BOT_TOKEN', 'FLEET_SLACK_CHANNEL', 'slack_made_up',
               'MADE_UP_DASHBOARD_TOKEN', 'DASHBOARD_SESSION_SECRET',
               'FLEETD_HTTP_TOKEN', 'FLEETD_MADE_UP_TOKEN_FILE',
               'FLEET_OTEL_HEADERS')

    def test_rules(self):
        for name in self.CONTROL:
            self.assertEqual(worker_env.never_rule(name),
                             worker_env.RULE_CONTROL_SECRET, name)
        for name in worker_env.LOADER_NAMES:
            self.assertEqual(worker_env.never_rule(name),
                             worker_env.RULE_LOADER, name)
        for name in ('PATH', 'FLEET_STATE_DIR', 'OTEL_EXPORTER_OTLP_HEADERS',
                     'FLEETD_PORT', 'DASHBOARD_PORT', 'TOKEN'):
            self.assertIsNone(worker_env.never_rule(name), name)

    def test_it_wins_over_every_source(self):
        never = self.CONTROL + tuple(sorted(worker_env.LOADER_NAMES))
        environ = {name: 'e' for name in never}
        environ['FLEET_WORKER_ENV_ALLOW'] = ' '.join(never)
        with mock.patch.dict(worker_env.GROUPS,
                             {'made-up': never}, clear=False):
            env = build(environ, fleet_values={n: 'f' for n in never},
                        extra_env={n: 'x' for n in never})
        self.assertEqual(env, {})

    def test_it_is_not_applied_in_inherit_or_to_a_sidecar(self):
        environ = {'SLACK_BOT_TOKEN': 'x', 'PYTHONPATH': '/p'}
        self.assertEqual(build(environ, mode=worker_env.MODE_INHERIT), environ)
        self.assertEqual(build(environ, kind='sidecar'), environ)


class Sidecar(unittest.TestCase):

    def test_a_sidecar_gets_the_inherit_environment_in_both_modes(self):
        environ = dict(FIXED_ENV, FLEET_OTEL_HEADERS='x-made-up=1',
                       MADE_UP_EXPORTER_SECRET='s')
        fleet, extra = {'FLEET_GENERATION': '1'}, {'TAP_LOG': '/l'}
        a = build(environ, mode=worker_env.MODE_INHERIT, kind='sidecar',
                  fleet_values=fleet, extra_env=extra)
        b = build(environ, mode=worker_env.MODE_ALLOWLIST, kind='sidecar',
                  fleet_values=fleet, extra_env=extra)
        self.assertEqual(a, b)
        self.assertIn('MADE_UP_EXPORTER_SECRET', b)
        self.assertEqual(a, build(environ, mode=worker_env.MODE_INHERIT,
                                  fleet_values=fleet, extra_env=extra))


class ModeAndOperatorList(unittest.TestCase):

    def test_mode(self):
        for raw, want in ((None, ('inherit', True)), ('', ('inherit', True)),
                          ('inherit', ('inherit', True)),
                          (' allowlist ', ('allowlist', True)),
                          ('Allowlist', ('inherit', False)),
                          ('true', ('inherit', False))):
            environ = {} if raw is None else {'FLEET_WORKER_ENV_MODE': raw}
            self.assertEqual(worker_env.read_mode(environ), want, raw)

    def test_the_process_default_is_inherit(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(worker_env.fleetd_mode(), ('inherit', True))
        with mock.patch.dict(os.environ,
                             {'FLEET_WORKER_ENV_MODE': 'allowlist'}):
            self.assertEqual(worker_env.fleetd_mode(), ('allowlist', True))

    def test_operator_list(self):
        allowed, refused, invalid = worker_env.read_operator(
            {'FLEET_WORKER_ENV_ALLOW':
             'MADE_UP_ONE, MADE_UP_TWO  PYTHONPATH SLACK_BOT_TOKEN '
             'made-up.value 9BAD FLEET_WORKER_PID'})
        self.assertEqual(sorted(allowed), ['MADE_UP_ONE', 'MADE_UP_TWO'])
        self.assertEqual(sorted(refused),
                         ['FLEET_WORKER_PID', 'PYTHONPATH', 'SLACK_BOT_TOKEN'])
        self.assertEqual(invalid, 2)

    def test_a_setting_with_an_equals_sign_is_not_used_at_all(self):
        for raw in ('MADE_UP_ONE PYTHONPATH MADE_UP_TOKEN=made-up-marker-1',
                    'MADE_UP_ONE=', '=', 'MADE_UP_ONE, A = b'):
            environ = {'FLEET_WORKER_ENV_ALLOW': raw, 'MADE_UP_ONE': '1',
                       'PATH': '/bin'}
            self.assertEqual(worker_env.read_operator(environ), ([], [], 1))
            self.assertEqual(build(environ), {'PATH': '/bin'}, raw)
            text = json.dumps(worker_env.report_for(environ))
            self.assertNotIn('made-up-marker', text)
            self.assertNotIn('MADE_UP_TOKEN', text)
            self.assertNotIn('PYTHONPATH', text)

    def test_an_operator_name_is_exact(self):
        environ = {'MADE_UP_ONE': '1', 'MADE_UP_ONE_MORE': '2',
                   'FLEET_WORKER_ENV_ALLOW': 'MADE_UP_ONE'}
        self.assertEqual(build(environ), {'MADE_UP_ONE': '1'})


class Announce(unittest.TestCase):

    def setUp(self):
        worker_env.reset_for_test()
        self.addCleanup(worker_env.reset_for_test)

    def _lines(self, environ, times=3):
        import contextlib
        import io
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            for _ in range(times):
                worker_env.announce(environ)
        return err.getvalue().splitlines()

    def test_nothing_is_said_for_a_clean_setting(self):
        self.assertEqual(self._lines({}), [])
        self.assertEqual(self._lines(
            {'FLEET_WORKER_ENV_MODE': 'allowlist',
             'FLEET_WORKER_ENV_ALLOW': 'MADE_UP_ONE'}), [])

    def test_each_problem_is_said_once_and_no_value_is_printed(self):
        lines = self._lines(
            {'FLEET_WORKER_ENV_MODE': 'made-up-marker-7731',
             'FLEET_WORKER_ENV_ALLOW': 'PYTHONPATH 9made-up-marker-7732',
             'PYTHONPATH': '/made-up-marker-7733'})
        self.assertEqual(len(lines), 3)
        text = '\n'.join(lines)
        self.assertIn('FLEET_WORKER_ENV_MODE has an unknown value', text)
        self.assertIn('PYTHONPATH is on the never-list', text)
        self.assertNotIn('made-up-marker', text)


class Report(unittest.TestCase):

    def setUp(self):
        import tempfile
        worker_env.reset_for_test()
        self.addCleanup(worker_env.reset_for_test)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)

    ENVIRON = {'PATH': '/made-up-marker-7731', 'MADE_UP_PROJECT_VAR': 'm-7732',
               'SLACK_BOT_TOKEN': 'm-7733', 'LD_PRELOAD': 'm-7734',
               'LOG_FILE': 'm-7735', 'FLEET_WORKER_PID': '7736',
               'MADE_UP_KEPT': 'm-7737',
               'FLEET_WORKER_ENV_ALLOW': 'MADE_UP_KEPT BASH_ENV 9m-7738 '
                                         'LOG_FILE FLEET_WORKER_PID'}

    def test_names_and_rules_only(self):
        report = worker_env.report_for(self.ENVIRON)
        self.assertEqual(report['mode'], 'inherit')
        self.assertEqual(
            {d['name']: d['rule'] for d in report['dropped']},
            {'MADE_UP_PROJECT_VAR': 'unlisted',
             'FLEET_WORKER_ENV_ALLOW': 'unlisted',
             'SLACK_BOT_TOKEN': 'never:control-secret',
             'LD_PRELOAD': 'never:loader',
             'BASH_ENV': 'operator-refused',
             'FLEET_WORKER_PID': 'operator-refused',
             'LOG_FILE': 'never-inherited'})
        self.assertEqual(report['dropped_set_values'], [])
        self.assertEqual(report['operator_allowed'], ['MADE_UP_KEPT'])
        self.assertEqual(report['operator_invalid_entries'], 1)
        text = json.dumps(report)
        for value in self.ENVIRON.values():
            self.assertNotIn(value, text)
        self.assertNotIn('m-77', text)

    def test_the_report_names_what_allowlist_drops(self):
        environ = dict(self.ENVIRON)
        dropped = {d['name'] for d in worker_env.report_for(environ)['dropped']}
        kept = set(build(environ))
        self.assertEqual(kept, set(environ) - dropped)

    def test_a_set_value_the_never_list_removed_is_named(self):
        environ = dict(self.ENVIRON, FLEET_WORKER_ENV_MODE='allowlist')
        fleet = {'FLEET_GENERATION': '1', 'MADE_UP_SLACK_URL': 'm-7741'}
        extra = {'TAP_LOG': '/l', 'LD_PRELOAD': 'm-7742'}
        env, report = worker_env.build('worker', 'allowlist', environ, fleet,
                                       extra)
        self.assertEqual(report['dropped_set_values'],
                         [{'name': 'LD_PRELOAD', 'rule': 'never:loader'},
                          {'name': 'MADE_UP_SLACK_URL',
                           'rule': 'never:control-secret'}])
        self.assertNotIn('m-77', json.dumps(report))
        self.assertNotIn('LD_PRELOAD', env)
        for kind, mode in (('sidecar', 'allowlist'), ('worker', 'inherit')):
            report = worker_env.report_for(
                dict(environ, FLEET_WORKER_ENV_MODE=mode), fleet, extra, kind)
            self.assertEqual(report['dropped_set_values'], [], (kind, mode))

    def test_the_file_is_private_and_written_only_when_changed(self):
        report = worker_env.report_for(self.ENVIRON)
        self.assertTrue(worker_env.write_report(self.dir, report))
        target = self.dir / worker_env.REPORT_NAME
        self.assertEqual(target.stat().st_mode & 0o777, 0o600)
        self.assertEqual(json.loads(target.read_text()), report)
        self.assertEqual([p.name for p in self.dir.iterdir()],
                         [worker_env.REPORT_NAME])
        self.assertFalse(worker_env.write_report(self.dir, report))
        self.assertTrue(worker_env.write_report(
            self.dir, worker_env.report_for({'PATH': '/bin'})))

    def test_a_symbolic_link_at_the_report_path_is_replaced_not_followed(self):
        victim = self.dir / 'victim'
        victim.write_text('untouched')
        (self.dir / worker_env.REPORT_NAME).symlink_to(victim)
        self.assertTrue(worker_env.write_report(self.dir, {'mode': 'inherit'}))
        self.assertEqual(victim.read_text(), 'untouched')
        self.assertFalse((self.dir / worker_env.REPORT_NAME).is_symlink())

    def test_a_failed_write_is_one_line_and_no_error(self):
        import contextlib
        import io
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            for _ in range(2):
                self.assertFalse(worker_env.write_report(
                    self.dir / 'missing', {'mode': 'inherit'}))
        self.assertEqual(len(err.getvalue().splitlines()), 1)


class AReportFailureNeverCostsASpawn(InheritIsTheRecordedEnvironment):
    """The recorded environments again, with every report step failing."""

    def _built(self, phase, extra_env):
        import contextlib
        import io
        boom = RuntimeError('made-up failure')
        said = io.StringIO()
        with mock.patch.object(worker_env, 'report_for', side_effect=boom), \
                mock.patch.object(worker_env, 'announce', side_effect=boom), \
                contextlib.redirect_stderr(said):
            env = super()._built(phase, extra_env)
        self.assertEqual(len(said.getvalue().splitlines()), 1)
        self.assertIn('RuntimeError', said.getvalue())
        return env

    def test_inherit_passes_everything_even_a_never_list_name(self):
        pass  # the parent's unit test of build(); nothing to add here

    def test_build_returns_the_environment_without_a_report(self):
        worker_env.reset_for_test()
        self.addCleanup(worker_env.reset_for_test)
        with mock.patch.object(worker_env, 'report_for',
                               side_effect=RuntimeError('made-up')):
            env, report = worker_env.build('worker', 'inherit', {'A': '1'},
                                           {}, None)
        self.assertEqual((env, report), ({'A': '1'}, None))
        self.assertFalse(worker_env.write_report('/nonexistent', None))

    def test_a_write_failure_of_any_kind_is_no_error(self):
        import tempfile
        worker_env.reset_for_test()
        self.addCleanup(worker_env.reset_for_test)
        with tempfile.TemporaryDirectory() as tmp:
            self.assertFalse(worker_env.write_report(tmp, {'x': object()}))

    def test_a_settings_file_that_is_not_text_reads_as_empty(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / 'worker_env_settings.txt'
            bad.write_bytes(b'\xff\xfe\x00MADE_UP\n')
            self.assertEqual(worker_env._settings_file_names(bad), ())


class ScriptSettingsList(unittest.TestCase):
    """`worker_env_settings.txt` is what the scan of the scripts gives."""

    def test_the_committed_list_is_current(self):
        self.assertEqual(
            worker_env.SETTINGS_FILE.read_text(),
            worker_env.render_settings_file(REPO_ROOT),
            'a worker-side script reads a name that is not on the list (or '
            'no longer reads one that is). Run: python3 '
            'fleet-controller/fleetd/worker_env.py regen')

    def test_it_holds_no_secret_shaped_name(self):
        names = worker_env.SCRIPT_SETTING_NAMES
        self.assertGreater(len(names), 100)
        shaped = re.compile(
            r'(TOKEN|SECRET|PASSWORD|PASSWD|_KEY|CREDENTIALS|HEADERS)$')
        self.assertEqual([n for n in names if shaped.search(n)], [],
                         'a credential goes in a named group in '
                         'worker_env.py, not in the generated list')

    def test_it_overlaps_no_group(self):
        names = set(worker_env.SCRIPT_SETTING_NAMES)
        for group, members in worker_env.groups().items():
            self.assertFalse(names & set(members), group)

    def test_the_scan_finds_shell_and_python_reads(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            lib = Path(tmp) / 'ticket-auto-pipeline' / 'lib'
            (lib / 'tests').mkdir(parents=True)
            (lib / 'a.sh').write_text(
                'x="${MADE_UP_ONE:-1}" y=${MADE_UP_TWO:?} z=${MADE_UP_SIX+x}\n'
                'k="${MADE_UP_API_KEY:-}" s="${MADE_UP_SLACK_HOOK:-}"\n'
                'h="${HOME:-/}" g="${GH_TOKEN:-}" lower="${made_up:-}"\n')
            (lib / 'b.py').write_text(
                "import os\nos.environ.get('MADE_UP_THREE')\n"
                "os.environ['MADE_UP_FOUR']\n")
            (lib / 'tests' / 't.sh').write_text('"${MADE_UP_FIVE:-}"\n')
            self.assertEqual(
                worker_env.scan_script_names(tmp),
                ['MADE_UP_FOUR', 'MADE_UP_ONE', 'MADE_UP_SIX',
                 'MADE_UP_THREE', 'MADE_UP_TWO'])


if __name__ == '__main__':
    unittest.main()
