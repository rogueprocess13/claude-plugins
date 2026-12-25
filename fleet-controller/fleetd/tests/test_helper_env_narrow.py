"""`FLEET_HELPER_ENV_MODE`: the narrowed environment of a helper
(two-user-split P5).

1. T85: no helper's environment holds a control secret; a credential is in
   it only when the helper's own table row grants its group. Measured in a
   real child process, once per row of `helpers.tsv`.
2. A name a call site sets itself is never dropped: every recorded site of
   the parity fixtures is started in `narrow`.
3. What is dropped is visible: one stderr line per helper id and the
   names-only report. Never a value.
4. `narrow` never falls back to the whole environment.
5. `inherit` (the default) hands the caller's environment on untouched; the
   modules that copied fleetd's environment themselves build the same one
   through `helper.environ_with` (the recorded sites are compared by
   `test_helper_parity*.py`; the three that start nothing are here).
6. A deployment file that says two users forces `narrow`.

Not a security boundary until the split is on: fleetd and its workers are
one Linux user, so a helper's environment can be read from /proc.
"""
import contextlib
import io
import json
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
from fleetd import assurance, helper, worker_env  # noqa: E402
from fleetd.tests import helper_parity_sites as sites  # noqa: E402

SETTING = 'FLEET_HELPER_ENV_MODE'
CONTROL = 'FLEET_CONTROL_STATE_DIR'
VALUE = 'planted-value'
DONE = subprocess.CompletedProcess(['x'], 0, stdout='', stderr='')

# Names no helper may have, whatever its row says.
NO_HELPER = (
    'FLEETD_CONTROL_TOKEN', 'FLEETD_API_TOKEN', 'DASHBOARD_AUTH_TOKEN',
    'DASHBOARD_SESSION_SECRET', 'FLEET_OTEL_HEADERS', 'SLACK_SIGNING_SECRET',
    'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'CLAUDE_CODE_OAUTH_TOKEN',
    'OTEL_EXPORTER_OTLP_HEADERS', 'SOME_DATABASE_PASSWORD',
    'LD_PRELOAD', 'LD_DEBUG', 'PYTHONPATH', 'PYTHONINSPECT', 'BASH_ENV',
    'ENV', 'NODE_OPTIONS', 'NODE_PATH', 'PROMPT_COMMAND', 'GIT_SSH_COMMAND',
    'GIT_CONFIG_COUNT', 'GIT_EXTERNAL_DIFF', 'FLEET_WORKER_PID',
    'FLEET_WORKER_START_TICKS', 'LOG_FILE_OF_SOMEONE', 'CDPATH',
)


def _deployment(two_user=True, paths=('/opt/control/bin', '/usr/bin', '/bin'),
                state=assurance.TRUSTED):
    data = {'control_path': list(paths)} if paths else {}
    return assurance.Deployment(state, two_user, False, data, '')


class _Case(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='helper-narrow-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        for module in (helper, worker_env):
            module.reset_for_test()
            self.addCleanup(module.reset_for_test)
        self.err = io.StringIO()

    @contextlib.contextmanager
    def env(self, mode='narrow', **names):
        base = {'PATH': '/evil/bin:/usr/bin:/bin', 'HOME': str(self.tmp),
                'LANG': 'C', 'FLEETD_HELPER_STRICT': '1'}
        if mode is not None:
            base[SETTING] = mode
        base.update(names)
        with mock.patch.dict(os.environ, base, clear=True), \
                contextlib.redirect_stderr(self.err):
            yield

    def tool(self, name):
        path = self.tmp / 'own bin' / name
        path.parent.mkdir(exist_ok=True)
        path.write_text('#!/bin/sh\n')
        path.chmod(0o755)
        return path

    def given(self, helper_id, env=None, **names):
        """The `env` one start hands to `subprocess.run`."""
        with self.env(**names), \
                mock.patch('subprocess.run', return_value=DONE) as run:
            helper.run_helper(helper_id, ['x'], env=env)
        return run.call_args.kwargs['env']


class T85NoControlSecret(_Case):
    def test_a_real_child_of_every_row_holds_only_its_own_credentials(self):
        granted = {name: group
                   for group, names in worker_env.helper_groups().items()
                   for name in names if name not in worker_env.NETWORK}
        planted = {name: VALUE for name in (*granted, *NO_HELPER)
                   # These two would change or end the child itself.
                   if name not in ('LD_PRELOAD', 'LD_DEBUG')}
        rows = helper.read_table()
        with self.env(**planted):
            for helper_id, row in rows.items():
                groups = set(row['groups'].split())
                with self.subTest(id=helper_id):
                    done = helper.run_helper(
                        helper_id, ['bash', '-c', 'compgen -e'],
                        capture_output=True, text=True)
                    names = set(done.stdout.split())
                    self.assertIn('PATH', names)
                    self.assertEqual(names & set(NO_HELPER), set())
                    known = worker_env.helper_groups()
                    allowed = {n for g in groups for n in known.get(g, ())}
                    self.assertEqual(names & set(granted),
                                     set(granted) & allowed)

    def test_each_credential_reaches_only_the_rows_that_need_it(self):
        rows = helper.read_table()

        def with_group(group):
            return {i for i, r in rows.items() if group in r['groups'].split()}

        self.assertEqual(with_group('slack'),
                         {'fleet-env-check', 'fleet-notify', 'fleet-detect',
                          'fleet-reconcile', 'fleet-dispatch'})
        self.assertEqual(with_group('score-export'), {'run-score-export'})
        self.assertEqual(with_group('verify-login'),
                         {'playwright-scrub', 'router-step'})
        self.assertEqual(with_group('ssh-agent'),
                         {'fleet-dispatch', 'prescan-run', 'gitnexus-refresh'})

    def test_the_never_list_wins_over_a_rows_own_names(self):
        for name in NO_HELPER:
            if name in ('OTEL_EXPORTER_OTLP_HEADERS', 'NODE_OPTIONS',
                        'SOME_DATABASE_PASSWORD', 'LOG_FILE_OF_SOMEONE',
                        'CDPATH', 'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN',
                        'CLAUDE_CODE_OAUTH_TOKEN'):
                continue  # on no list: dropped, and a row could name it
            with self.subTest(name=name):
                self.assertIsNotNone(
                    worker_env.helper_drop_rule(name, '*', 'tracker'))
        # A loader name loses to nothing, and a name a group holds is given
        # with that group only.
        self.assertEqual(
            worker_env.helper_drop_rule('SLACK_BOT_TOKEN', '*', 'tracker'),
            worker_env.RULE_CONTROL_SECRET)
        self.assertIsNone(
            worker_env.helper_drop_rule('SLACK_BOT_TOKEN', '-', 'slack'))
        self.assertEqual(
            worker_env.helper_drop_rule('GH_CONFIG_DIR', '*', 'tracker'),
            worker_env.RULE_HELPER_NEVER)
        self.assertIsNone(
            worker_env.helper_drop_rule('GH_CONFIG_DIR', '-', 'github'))

    def test_no_settings_name_is_a_credential(self):
        for name in sorted(worker_env._HELPER_SETTINGS):
            self.assertIsNone(worker_env.helper_drop_rule(name), name)
            self.assertIsNone(worker_env._SECRET_SHAPED.search(name), name)

    def test_an_unknown_group_gives_nothing(self):
        self.assertEqual(
            worker_env.helper_drop_rule('LINEAR_API_KEY', '-', 'untraced'),
            worker_env.RULE_GROUP)
        self.assertEqual(
            worker_env.unknown_helper_groups('tracker untraced none'),
            ['untraced'])

    def test_an_id_with_no_row_gets_no_credential(self):
        secret = {'LINEAR_API_KEY': VALUE, 'GH_TOKEN': VALUE,
                  'OWN_NAME': VALUE, 'REPOS_ROOT': '/r'}
        for helper_id in ('no-such-helper', None):
            with self.subTest(id=helper_id), \
                    self.env(FLEETD_HELPER_STRICT='0', **secret):
                got = helper.run_helper_group(helper_id, dict, None)
                self.assertEqual(got['REPOS_ROOT'], '/r')
                self.assertEqual(set(got) & {'LINEAR_API_KEY', 'GH_TOKEN',
                                             'OWN_NAME'}, set())


class PathHomeAndLib(_Case):
    def test_path_is_fixed_and_home_stays_for_one_user(self):
        env = self.given('gate-check', TZ='UTC')
        self.assertEqual(env['PATH'], worker_env.HELPER_PATH)
        self.assertEqual(env['HOME'], str(self.tmp))
        self.assertEqual(env['TZ'], 'UTC')

    def test_a_path_the_call_site_hands_over_is_replaced_too(self):
        env = self.given('gate-check', env={'PATH': '/evil', 'HOME': '/h'})
        self.assertEqual(env['PATH'], worker_env.HELPER_PATH)

    def test_two_users_take_the_files_path_and_the_users_own_home(self):
        with mock.patch.object(helper, '_control_home',
                               lambda: '/var/lib/control'):
            helper.use_deployment(_deployment())
            env = self.given('gate-check', mode='inherit')
        self.assertEqual(env['PATH'], '/opt/control/bin:/usr/bin:/bin')
        self.assertEqual(env['HOME'], '/var/lib/control')

    def test_the_lib_folder_is_set_by_fleetd(self):
        self.assertEqual(
            self.given('gate-check',
                       CLAUDE_SKILLS_LIB='/s/lib')['CLAUDE_SKILLS_LIB'],
            '/s/lib')
        self.assertTrue(self.given('gate-check')['CLAUDE_SKILLS_LIB'])
        root = self.given('gate-check', FLEET_SCRIPT_ROOT='/srv/root',
                          CLAUDE_SKILLS_LIB='/s/lib')
        self.assertEqual(root['CLAUDE_SKILLS_LIB'], '/srv/root/lib')

    def test_the_shared_scripts_check_is_not_told_one(self):
        with self.env(CLAUDE_SKILLS_LIB='/s/lib'):
            got = helper.run_helper_group('lib-sync-check', dict, None,
                                          apply_root=False)
        self.assertNotIn('CLAUDE_SKILLS_LIB', got)


class NothingPlantedIsImported(_Case):
    """A helper's `python3 -c` runs in a folder a worker can write. Python
    puts that folder first on its path unless `PYTHONSAFEPATH` is set, so a
    planted `json.py` there would run as control."""

    def test_the_safe_path_is_always_set(self):
        for value in (None, '', '0', '1'):
            names = {} if value is None else {'PYTHONSAFEPATH': value}
            with self.subTest(value=value):
                out, dropped = worker_env.narrow_helper_env(names)
                self.assertEqual(out['PYTHONSAFEPATH'], '1')
                self.assertNotIn('PYTHONSAFEPATH', dropped)
        self.assertEqual(self.given('fleet-notify')['PYTHONSAFEPATH'], '1')

    @unittest.skipIf(sys.version_info < (3, 11), 'PYTHONSAFEPATH is 3.11+')
    def test_a_planted_module_does_not_run(self):
        folder = self.tmp / 'project'
        folder.mkdir()
        ran = self.tmp / 'ran'
        (folder / 'json.py').write_text(f'open({str(ran)!r}, "w").close()\n')
        script = 'cd "$1" && "$2" -c "import json, sys"'
        with self.env():
            for env, planted_runs in (
                    ({'PATH': '/usr/bin:/bin'}, True),
                    (worker_env.narrow_helper_env(dict(os.environ))[0],
                     False)):
                ran.unlink(missing_ok=True)
                subprocess.run(['bash', '-c', script, 'x', str(folder),
                                sys.executable], env=env, check=True)
                self.assertEqual(ran.exists(), planted_runs)

    def test_fleetds_own_scripts_still_find_each_other(self):
        fleetd = _PLUGIN_ROOT / 'fleetd'
        scripts = sorted(p for p in fleetd.glob('*.py')
                         if '\nif __name__ ==' in p.read_text())
        self.assertGreater(len(scripts), 8)
        for path in scripts:
            with self.subTest(script=path.name):
                done = subprocess.run(
                    [sys.executable, str(path), '--help'], cwd=self.tmp,
                    env={'PATH': '/usr/bin:/bin', 'HOME': str(self.tmp),
                         'PYTHONSAFEPATH': '1'},
                    stdin=subprocess.DEVNULL, capture_output=True, text=True,
                    timeout=60)
                self.assertNotIn('ModuleNotFoundError', done.stderr)
                self.assertNotIn('ImportError', done.stderr)

    def test_a_cleared_environment_in_the_notifier_keeps_it(self):
        text = (_PLUGIN_ROOT / 'lib' / 'fleet-notify.sh').read_text()
        self.assertEqual(
            text.count('env -i PYTHONSAFEPATH=1 '), text.count('env -i '))


class CallSiteNamesArriveWhole(_Case):
    """Every recorded call site, started in `narrow`."""

    def _run(self, chosen):
        lost = []
        real = worker_env.narrow_helper_env

        def watching(env, *args, **kwargs):
            out, dropped = real(env, *args, **kwargs)
            lost.extend(n for n in dropped if n not in os.environ)
            return out, dropped

        with mock.patch.object(worker_env, 'narrow_helper_env', watching), \
                contextlib.redirect_stderr(self.err):
            return sites.record_all({SETTING: 'narrow'}, sites=chosen), lost

    def test_no_site_loses_a_name_it_sets(self):
        for chosen in (sites._sites, sites._sites_hold_pusher,
                       sites._sites_supervisor):
            with self.subTest(sites=chosen.__name__):
                out, lost = self._run(chosen)
                # `GIVEN` is the recorder's own odd name, not a site's.
                self.assertEqual(set(lost) - {'GIVEN', 'EXTRA'}, set())
                started = [c for calls in out.values() for c in calls
                           if 'env' in c]
                self.assertGreater(len(started), 15)
                for call in started:
                    # fleetd's own unlisted name reached no child.
                    self.assertNotIn('MARKER', call['env'])
                    self.assertEqual(call['env']['PATH'],
                                     worker_env.HELPER_PATH)

    def test_the_dispatch_tables_items_keep_their_names(self):
        from fleetd import orchestration
        ctx = {'tid': 'T-1', 'LOG_FILE': '/l/T-1-pipeline.log',
               'HB_LOG_FILE': '/l/hb', 'CLAUDE_LOG_FILE': '/l/c',
               'TICKET_DIR': '/t', 'REPOS_ROOT': '/r',
               'FLEET_STATE_DIR': '/s', 'FLEET_PIPELINE_LOG_DIR': '/l'}
        rows = helper.read_table()
        # Every row a table item or a phase bracket starts with this one.
        items = [i for i, r in rows.items() if r['cwd'] == 'item']
        items += ['plan-review', 'phase-bracket-open', 'phase-terminal-write']
        self.assertGreater(len(items), 7)
        given = orchestration.build_item_env(ctx, environ={})
        for helper_id in items:
            with self.subTest(id=helper_id):
                env = self.given(helper_id, env=given)
                for name in set(given) - {'PATH', 'HOME'}:
                    self.assertEqual(env.get(name), given[name], name)


class DropsAreVisible(_Case):
    def test_one_line_per_helper_and_no_value(self):
        with self.env(LINEAR_API_KEY=VALUE, MY_NEEDED=VALUE,
                      **{'odd name': VALUE}), \
                mock.patch('subprocess.run', return_value=DONE):
            for _ in range(3):
                helper.run_helper('autonomy', ['x'])
            first = self.err.getvalue()
            os.environ['ANOTHER'] = VALUE
            helper.run_helper('autonomy', ['x'])
        lines = [x for x in first.splitlines() if 'autonomy' in x]
        self.assertEqual(len(lines), 1)
        self.assertIn('MY_NEEDED(unlisted)', lines[0])
        self.assertIn('LINEAR_API_KEY(group-not-granted)', lines[0])
        # The whole tail: the names, then the count of the nameless ones.
        self.assertTrue(lines[0].endswith(
            ' MY_NEEDED(unlisted) and 1 odd names'), lines[0])
        self.assertNotIn('odd name)', lines[0])
        later = self.err.getvalue()[len(first):]
        self.assertIn('ANOTHER(unlisted)', later)
        self.assertNotIn('MY_NEEDED', later)
        self.assertNotIn(VALUE, self.err.getvalue())

    def test_two_odd_names_are_counted_at_the_end_of_the_line(self):
        with self.env(MY_NEEDED=VALUE,
                      **{'odd name': VALUE, 'other odd-name': VALUE}), \
                mock.patch('subprocess.run', return_value=DONE):
            helper.run_helper('autonomy', ['x'])
        lines = [x for x in self.err.getvalue().splitlines()
                 if 'autonomy' in x]
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].endswith(
            ' MY_NEEDED(unlisted) and 2 odd names'), lines[0])
        self.assertNotIn('odd', lines[0][:-len(' and 2 odd names')])
        self.assertNotIn(VALUE, lines[0])

    def test_the_report_says_what_was_dropped(self):
        control = self.tmp / 'control'
        control.mkdir()
        with self.env(LINEAR_API_KEY=VALUE, MY_NEEDED=VALUE, REPOS_ROOT='/r',
                      **{CONTROL: str(control)}), \
                mock.patch('subprocess.run', return_value=DONE):
            helper.run_helper('autonomy', ['x'])
            helper.run_helper('gate-check', ['x'])
        text = (control / worker_env.HELPER_REPORT_NAME).read_text()
        self.assertNotIn(VALUE, text)
        report = json.loads(text)
        self.assertEqual(report['mode'], 'narrow')
        rows = report['helpers']
        rules = {d['name']: d['rule'] for d in rows['autonomy']['dropped']}
        self.assertEqual(rules['MY_NEEDED'], worker_env.RULE_UNLISTED)
        self.assertEqual(rules['LINEAR_API_KEY'], worker_env.RULE_GROUP)
        self.assertNotIn('LINEAR_API_KEY', rows['autonomy']['names'])
        self.assertIn('LINEAR_API_KEY', rows['gate-check']['names'])
        self.assertIn('REPOS_ROOT', rows['autonomy']['names'])

    def test_a_tool_the_fixed_path_lacks_is_named_once(self):
        with self.env(), mock.patch('subprocess.run', return_value=DONE), \
                mock.patch.object(worker_env, 'HELPER_PATH', '/nonexistent'):
            helper.run_helper('autonomy', ['x'])
            helper.run_helper('gate-check', ['x'])
        self.assertEqual(
            self.err.getvalue().count('not found on the fixed PATH'), 1)
        self.assertIn('jq', self.err.getvalue())
        self.assertIn('gitnexus', self.err.getvalue())

    def test_gitnexus_is_looked_for_under_its_setting(self):
        tool = self.tool('gn')
        with self.env(GITNEXUS_BIN=str(tool)), \
                mock.patch('subprocess.run', return_value=DONE), \
                mock.patch.object(worker_env, 'HELPER_PATH', '/nonexistent'):
            helper.run_helper('autonomy', ['x'])
        self.assertIn('jq', self.err.getvalue())
        self.assertNotIn('gitnexus', self.err.getvalue())

    def test_the_no_row_lines_fit_the_mode(self):
        for mode, words in (('narrow', 'no credential'),
                            ('inherit', 'call site')):
            for table in (None, OSError('x')):
                with self.subTest(mode=mode, table=table):
                    helper.reset_for_test()
                    self.err.seek(0)
                    self.err.truncate()
                    with self.env(mode, FLEETD_HELPER_STRICT='0'), \
                            mock.patch.object(helper, '_rows_cache', None), \
                            mock.patch.object(helper, '_warned', set()), \
                            mock.patch('subprocess.run', return_value=DONE), \
                            mock.patch.object(
                                helper, 'read_table', side_effect=table,
                                return_value={}):
                        helper.run_helper('no-such-row', ['x'])
                    lines = [ln for ln in self.err.getvalue().splitlines()
                             if 'helpers.tsv' in ln]
                    self.assertEqual(len(lines), 1 if table is None else 2)
                    for line in lines:
                        self.assertIn(words, line)


class NamesForOneRow(_Case):
    """`FLEET_HELPER_CLAUDE` and `FLEET_HELPER_NARROWED`."""
    CLAUDE, MARK = 'FLEET_HELPER_CLAUDE', 'FLEET_HELPER_NARROWED'

    def test_the_preamble_gets_the_claude_fleetds_own_path_finds(self):
        tool = self.tool('claude')
        env = self.given('ticket-preamble', PATH=f'{tool.parent}:/bin',
                         CLAUDE_BIN='/somewhere/else/claude')
        self.assertEqual(env[self.CLAUDE], str(tool))
        self.assertNotIn(str(tool.parent), env['PATH'])

    def test_claude_bin_is_used_only_as_an_absolute_program(self):
        tool = self.tool('claude')
        for named, want in ((str(tool), str(tool)), ('claude', None),
                            (f'{tool} --flag', None), ('', None),
                            (str(tool) + '-gone', None)):
            with self.subTest(named=named):
                env = self.given('ticket-preamble', PATH='/nonexistent',
                                 CLAUDE_BIN=named)
                self.assertEqual(env.get(self.CLAUDE), want)

    def test_two_users_do_not_look_at_fleetds_own_path(self):
        tool = self.tool('claude')
        helper.use_deployment(_deployment(paths=('/nonexistent',)))
        with mock.patch.object(helper, '_control_home', lambda: '/h'):
            env = self.given('ticket-preamble', mode=None,
                             PATH=str(tool.parent))
            self.assertNotIn(self.CLAUDE, env)
            # CLAUDE_BIN is the worker's program: control never runs it.
            env = self.given('ticket-preamble', mode=None,
                             PATH='/bin', CLAUDE_BIN=str(tool))
            self.assertNotIn(self.CLAUDE, env)
            helper.use_deployment(_deployment(paths=(str(tool.parent),)))
            env = self.given('ticket-preamble', mode=None, PATH='/bin')
            self.assertEqual(env[self.CLAUDE], str(tool))

    def test_two_users_never_run_the_workers_claude(self):
        """Real children: the version line's script and the start check."""
        ran = self.tmp / 'ran'
        tool = self.tool('claude')
        tool.write_text(f'#!/bin/sh\n: >"{ran}"\necho 9.9.9\n')
        plugin = Path(helper.__file__).resolve().parents[1]
        identity = (plugin.parent / 'ticket-auto-pipeline' / 'lib'
                    / 'run-identity.sh')
        (self.tmp / 'CLAUDE.md').write_text(f'REPOS_ROOT: {self.tmp}\n')
        given = {'CLAUDE_BIN': str(tool), 'FLEET_WORKER_ENV_MODE': 'allowlist',
                 'FLEET_ENV_CHECK_LIVE_PROBE': 'true', 'LINEAR_API_KEY': 'x',
                 'PATH': f'{tool.parent}:/usr/bin:/bin'}

        def start(mode):
            with self.env(mode, **given):
                helper.run_helper(
                    'ticket-preamble',
                    ['bash', '-c', '. "$1"; _run_identity_cc_version', '_',
                     str(identity)], capture_output=True, timeout=60)
                first = ran.exists()
                done = helper.run_helper(
                    'fleet-env-check',
                    ['bash', str(plugin / 'lib' / 'fleet-env-check.sh'),
                     str(self.tmp)], capture_output=True, text=True,
                    timeout=120)
            return first, done.stdout

        for mode in (None, 'narrow'):
            helper.reset_for_test()
            helper.use_deployment(_deployment(paths=('/usr/bin', '/bin')))
            with self.subTest(users=2, mode=mode):
                _, out = start(mode)
                self.assertFalse(ran.exists())
                self.assertIn('WORKER_ENV_PREFLIGHT', out)
                self.assertIn('not run with two users', out)
        helper.reset_for_test()
        first, out = start('narrow')   # one user: as before
        self.assertTrue(first)
        self.assertIn('claude --version', out)
        self.assertNotIn('not run with two users', out)

    def test_no_other_row_gets_them_and_an_inherited_one_is_dropped(self):
        tool = self.tool('claude')
        for helper_id in helper.read_table():
            env = self.given(helper_id, PATH=str(tool.parent),
                             **{self.CLAUDE: '/planted', self.MARK: 'x'})
            with self.subTest(id=helper_id):
                self.assertEqual(
                    env.get(self.CLAUDE),
                    str(tool) if helper_id == 'ticket-preamble' else None)
                self.assertEqual(
                    env.get(self.MARK),
                    '1' if helper_id == 'fleet-env-check' else None)

    def test_inherit_sets_neither(self):
        tool = self.tool('claude')
        for helper_id in ('ticket-preamble', 'fleet-env-check'):
            given = {'PATH': str(tool.parent)}
            env = self.given(helper_id, env=given, mode='inherit')
            self.assertIs(env, given)
            self.assertEqual(list(env), ['PATH'])


class NarrowNeverFallsBack(_Case):
    def test_an_environment_that_cannot_be_built_stops_the_helper(self):
        for target, name in ((worker_env, 'narrow_helper_env'),
                             (worker_env, 'helper_drop_rule')):
            with self.subTest(name=name), self.env(SECRET_X=VALUE), \
                    mock.patch.object(target, name,
                                      side_effect=RuntimeError(VALUE)), \
                    mock.patch('subprocess.run') as run:
                with self.assertRaises(OSError) as caught:
                    helper.run_helper('gate-check', ['x'])
                with self.assertRaises(OSError):
                    helper.run_helper_group('router-step', lambda env: 1)
                run.assert_not_called()
                self.assertNotIn(VALUE, str(caught.exception))

    def test_an_environment_that_is_not_a_mapping_stops_the_helper(self):
        with self.env(), mock.patch('subprocess.run') as run:
            with self.assertRaises(OSError):
                helper.run_helper('gate-check', ['x'], env=object())
        run.assert_not_called()

    def test_a_table_that_cannot_be_read_gives_no_credential(self):
        with mock.patch.object(helper, '_rows_cache', None), \
                mock.patch.object(helper, 'TABLE', Path('/nonexistent/x')):
            env = self.given('gate-check', FLEETD_HELPER_STRICT='0',
                             LINEAR_API_KEY=VALUE)
        self.assertNotIn('LINEAR_API_KEY', env)

    def test_a_closed_stderr_stops_nothing(self):
        with self.env(X_NAME=VALUE), mock.patch.object(sys, 'stderr', None), \
                mock.patch('subprocess.run', return_value=DONE):
            self.assertIs(helper.run_helper('gate-check', ['x']), DONE)


class Inherit(_Case):
    def test_the_callers_environment_is_handed_on_untouched(self):
        given = {'A': '1', 'LD_PRELOAD': 'x', 'PATH': '/p'}
        for mode in (None, '', 'inherit'):
            with self.subTest(mode=mode), self.env(mode=mode), \
                    mock.patch('subprocess.run', return_value=DONE) as run:
                helper.run_helper('gate-check', ['x'])
                self.assertEqual(run.call_args, mock.call(['x']))
                helper.run_helper('gate-check', ['x'], env=None)
                self.assertEqual(run.call_args, mock.call(['x'], env=None))
                helper.run_helper('gate-check', ['x'], env=given)
                self.assertIs(run.call_args.kwargs['env'], given)
                self.assertIs(helper.run_helper_group(
                    'router-step', lambda env: env, given), given)
        self.assertEqual(given, {'A': '1', 'LD_PRELOAD': 'x', 'PATH': '/p'})
        self.assertEqual(self.err.getvalue(), '')

    def test_an_unknown_value_is_inherit_and_says_so_once(self):
        with self.env(mode='narow-' + VALUE), \
                mock.patch('subprocess.run', return_value=DONE) as run:
            self.assertEqual(helper.helper_env_mode(), ('inherit', False))
            helper.run_helper('gate-check', ['x'])
            helper.run_helper('gate-check', ['x'])
        self.assertEqual(run.call_args, mock.call(['x']))
        self.assertEqual(self.err.getvalue().count('unknown value'), 1)
        self.assertNotIn(VALUE, self.err.getvalue())

    def test_the_three_copies_that_start_nothing_build_the_same(self):
        from fleetd import orchestration, pusher
        with self.env(mode=None, ODD='1', **{CONTROL: str(self.tmp)}):
            old = {**os.environ}
            ctx = {'LOG_FILE': '/l', 'TICKET_DIR': '/t'}
            self.assertEqual(orchestration._item_env(ctx), {**old, **ctx})
            # pusher.drain_ticket: what it hands the cursor and the driver.
            seen = {}

            def cursor_get(env, *args, **kwargs):
                seen.update(env)
                raise RuntimeError('stop here')

            driver = self.tmp / 'd.sh'
            driver.write_text('')
            with mock.patch.object(pusher, '_driver_script',
                                   return_value=driver), \
                    mock.patch.object(pusher, '_cursor_seq_fast',
                                      return_value=0), \
                    mock.patch.object(pusher, '_outbox_tail_seq',
                                      return_value=1), \
                    mock.patch.object(pusher, '_cursor_exists',
                                      return_value=True), \
                    mock.patch.object(pusher, '_cursor_get', cursor_get), \
                    self.assertRaises(RuntimeError):
                pusher.drain_ticket('T-1', log_dir=str(self.tmp),
                                    drivers=['linear'],
                                    extra_env={'ODD': '2', 'E': '3'})
            self.assertEqual(seen, {**old, 'ODD': '2', 'E': '3',
                                    'FLEET_PIPELINE_LOG_DIR': str(self.tmp)})
            # __main__.control_state_gate: the notifier without the setting.
            refusal = mock.Mock(code='C', setting='S', message='m')
            with mock.patch.object(main_mod._control_state, 'refusals',
                                   return_value=[refusal]), \
                    mock.patch.object(main_mod, '_notify_gate_stop') as note, \
                    self.assertRaises(SystemExit):
                main_mod.control_state_gate(str(self.tmp))
            old.pop(CONTROL)
            self.assertEqual(note.call_args.kwargs['env'], old)


class TwoUserDeployment(_Case):
    def test_it_forces_narrow_whatever_the_setting_says(self):
        for mode in (None, 'inherit', 'nonsense', 'narrow'):
            with self.subTest(mode=mode), self.env(mode=mode):
                helper.reset_for_test()
                helper.use_deployment(_deployment())
                self.assertEqual(helper.helper_env_mode()[0], 'narrow')

    def test_a_bad_file_forces_it_and_names_no_path(self):
        helper.use_deployment(_deployment(state=assurance.BAD, paths=()))
        with mock.patch.object(helper, '_control_home', lambda: '/h'):
            env = self.given('gate-check', mode=None)
        self.assertEqual(env['PATH'], worker_env.HELPER_PATH)
        with self.env(mode=None):
            self.assertEqual(helper.narrow_problem(),
                             'CONTROL_PATH_NOT_DECLARED')

    def test_no_file_and_a_one_user_file_change_nothing(self):
        with self.env(mode=None):
            helper.use_deployment(assurance.NO_FILE)
            helper.use_deployment(_deployment(two_user=False))
            self.assertEqual(helper.helper_env_mode(), ('inherit', True))

    def test_main_takes_it_before_the_first_helper(self):
        order = []
        with self.env(mode=None), \
                mock.patch.object(main_mod._assurance, 'load',
                                  return_value=_deployment()) as load, \
                mock.patch.object(
                    main_mod, 'script_root_gate',
                    lambda: order.append(helper.helper_env_mode()[0])), \
                mock.patch.object(main_mod, 'control_facts_gate',
                                  side_effect=SystemExit), \
                mock.patch.object(sys, 'argv', ['fleetd']), \
                self.assertRaises(SystemExit):
            main_mod.main(deployment_file='/scratch/d.json')
        load.assert_called_once_with('/scratch/d.json')
        self.assertEqual(order, ['narrow'])

    def test_git_credentials_go_where_git_runs(self):
        """The worker runs these helpers' network git (P6); with one user
        `narrow` gives them what it gave them."""
        rows = {'prescan-run': '', 'gitnexus-refresh': '',
                'fleet-dispatch': 'tracker github slack',
                'router-step': 'github verify-login'}
        table = helper.read_table()
        for helper_id in rows:
            full = table[helper_id]['groups']
            self.assertEqual(helper._groups(helper_id, full), full)
        helper.use_deployment(_deployment())
        for helper_id, left in rows.items():
            self.assertEqual(helper._groups(
                helper_id, table[helper_id]['groups']), left)

    def test_the_self_check_answer(self):
        with self.env(mode='inherit'):
            self.assertEqual(helper.narrow_problem(),
                             'HELPER_ENV_NOT_NARROW')
        with self.env():
            self.assertEqual(helper.narrow_problem(),
                             'CONTROL_PATH_NOT_DECLARED')
            helper.use_deployment(_deployment())
            self.assertEqual(helper.narrow_problem(), '')
            rows = {'x': {'groups': 'tracker untraced'}}
            with mock.patch.object(helper, '_rows_cache', rows):
                self.assertEqual(helper.narrow_problem(),
                                 'HELPER_ROW_NOT_TRACED')
            with mock.patch.object(helper, '_rows_cache', {}):
                self.assertEqual(helper.narrow_problem(),
                                 'HELPER_TABLE_UNUSABLE')


if __name__ == '__main__':
    unittest.main()
