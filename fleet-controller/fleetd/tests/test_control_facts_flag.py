"""`FLEET_CONTROL_FACTS`: the setting, its own minimum, the start checks and
the home-copy health row (control-recorded-facts tasks 1.5, 1.5b, 1.6).

Flag off: nothing is read, nothing refuses, the health payload has no new
key, and fleetd imports no ledger module. Flag on: each refusal names the
setting and never a value. Hermetic: every environment is passed in, and the
subprocess cases run with a cleaned environment.
"""
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import __main__ as main_mod  # noqa: E402
from fleetd import control_facts_flag as cf  # noqa: E402
from fleetd import control_state as cs  # noqa: E402
from fleetd import script_root  # noqa: E402
from fleetd.tests import test_script_root as tsr  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

FLEET = Path(__file__).resolve().parent.parent.parent
REPO = FLEET.parent
MARK = 'zz-marker-value'


def on(**extra):
    env = {'FLEET_CONTROL_FACTS': 'true',
           'FLEET_PHASE_DISPATCH_ENABLE': 'true'}
    env.update(extra)
    return env


class _Tmp(unittest.TestCase):

    def setUp(self):
        holder = tempfile.TemporaryDirectory(prefix='cf-flag-')
        self.addCleanup(holder.cleanup)
        self.tmp = Path(holder.name).resolve()
        self.requires = self.tmp / 'requires-flags.tsv'
        self.write_requires('0.204.0')

    def write_requires(self, minimum, flag=cf.FLAG):
        self.requires.write_text(
            '# comment\n' + f'{flag}\tticket-auto-pipeline\t{minimum}\n')

    def root(self, version='0.204.0', facts=True):
        root = self.tmp / 'root'
        (root / 'lib').mkdir(parents=True, exist_ok=True)
        if facts:
            for name in cf.ROOT_FILES:
                (root / name).write_text('# facts\n')
        if version is not None:
            (root / cf.VERSION_FILE).write_text(version + '\n')
        return root

    def refusals(self, env, installed='0.204.0'):
        return cf.refusals(env, self.requires, lambda: installed)

    def codes(self, env, installed='0.204.0'):
        return [code for code, _, _ in self.refusals(env, installed)]


class Enabled(unittest.TestCase):

    def test_only_true_is_on(self):
        self.assertTrue(cf.enabled({'FLEET_CONTROL_FACTS': 'true'}))
        for value in ('', 'false', 'TRUE', '1', 'yes', 'on', ' true'):
            self.assertFalse(cf.enabled({'FLEET_CONTROL_FACTS': value}), value)
        self.assertFalse(cf.enabled({}))

    def test_default_reads_the_process_environment(self):
        with mock.patch.dict(os.environ, {'FLEET_CONTROL_FACTS': 'true'}):
            self.assertTrue(cf.enabled())
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertFalse(cf.enabled())


class FlagOff(_Tmp):

    def test_off_reads_nothing_and_refuses_nothing(self):
        with mock.patch.object(cf, 'flag_minimum',
                               side_effect=AssertionError('read')), \
                mock.patch.object(cf, 'installed_version',
                                  side_effect=AssertionError('read')):
            self.assertEqual(cf.refusals({}), [])
            self.assertEqual(cf.refusals({'FLEET_CONTROL_FACTS': 'false'}), [])
            self.assertEqual(cf.home_lib_state({}), (cf.HOME_OFF, ''))

    def test_f15_a_raised_flag_minimum_with_the_flag_off_starts(self):
        # Programme test F15: the flag's minimum above the installed
        # pipeline, a pre-built script root and a control directory, flag
        # off: the gate passes and prints nothing.
        self.write_requires('99.0.0')
        root = self.root(version='0.204.0', facts=False)
        env = {'FLEET_SCRIPT_ROOT': str(root),
               'FLEET_CONTROL_STATE_DIR': str(self.tmp / 'ctl'),
               'FLEET_PHASE_DISPATCH_ENABLE': 'true'}
        err = io.StringIO()
        with redirect_stderr(err):
            main_mod.control_facts_gate(env, self.requires, lambda: '0.204.0')
        self.assertEqual(err.getvalue(), '')

    def test_f15_every_start_gate_passes_with_the_flag_off(self):
        # Design D1 / F15 in full: the flag's minimum raised above the
        # installed pipeline, a complete script root built from the older
        # pipeline (no lib/control-facts.sh) and a usable control
        # directory. With the flag off the script-root gate, the flag's
        # gate and the control-state gate all let the start go on.
        self.addCleanup(os.umask, os.umask(0o077))
        self.write_requires('99.0.0')
        root = self.tmp / 'root'
        tsr._plant(root, 'x')
        tsr._complete(root)
        self.assertFalse((root / cf.FACTS_LIB).exists())
        for name in ('state', 'logs', 'repos'):
            (self.tmp / name).mkdir()
        env = {
            'FLEET_SCRIPT_ROOT': str(root),
            cs.CONTROL_SETTING: f'{self.tmp}/ctl',
            cs.EXCHANGE_SETTING: f'{self.tmp}/xch',
            cs.LOG_SETTING: f'{self.tmp}/logs',
            'REPOS_ROOT': f'{self.tmp}/repos',
            'FLEET_PHASE_DISPATCH_ENABLE': 'true',
        }
        err = io.StringIO()
        with mock.patch.dict(os.environ, env, clear=True), \
                mock.patch.object(cs, '_protected_hardlinks',
                                  return_value='1'), \
                mock.patch.object(script_root, 'trust_warning',
                                  return_value=None), \
                redirect_stderr(err):
            main_mod.script_root_gate(env)
            main_mod.control_facts_gate(env, self.requires,
                                        lambda: '0.204.0')
            state = main_mod.control_state_gate(
                str(self.tmp / 'state'), env,
                requires=lambda: [('ticket-auto-pipeline', 'ok')])
        self.assertEqual(err.getvalue(), '')
        self.assertEqual(Path(state), self.tmp / 'ctl')
        # The same layout with the flag on is refused by the flag alone.
        found = cf.refusals(dict(env, FLEET_CONTROL_FACTS='true'),
                            self.requires, lambda: '0.204.0')
        self.assertEqual([c for c, _, _ in found],
                         [cf.PIPELINE_TOO_OLD, cf.ROOT_STALE])

    def test_stale_root_with_the_flag_off_is_not_refused(self):
        root = self.root(version='0.100.0', facts=False)
        self.assertEqual(self.refusals({'FLEET_SCRIPT_ROOT': str(root)}), [])

    def test_the_shared_requires_line_is_not_raised_by_the_flag(self):
        # requires.tsv is read with the flag off (script root, control
        # state); the flag's minimum lives in its own file.
        shared = (FLEET / 'requires.tsv').read_text()
        self.assertNotIn(cf.FLAG, shared)
        self.assertEqual(cf.REQUIRES_FLAGS, FLEET / 'requires-flags.tsv')


class FlagOn(_Tmp):

    def test_a_good_start_has_no_refusal(self):
        self.assertEqual(self.refusals(on()), [])

    def test_phase_dispatch_off_refuses(self):
        for value in (None, 'false', ''):
            env = on()
            if value is None:
                del env['FLEET_PHASE_DISPATCH_ENABLE']
            else:
                env['FLEET_PHASE_DISPATCH_ENABLE'] = value
            self.assertEqual(self.codes(env), [cf.NEEDS_PHASE_DISPATCH])

    def test_pipeline_below_the_flag_minimum_refuses(self):
        self.write_requires('0.205.0')
        found = self.refusals(on(), '0.204.0')
        self.assertEqual([c for c, _, _ in found], [cf.PIPELINE_TOO_OLD])
        self.assertIn('0.205.0', found[0][2])
        self.assertEqual(self.codes(on(), '0.205.0'), [])
        self.assertEqual(self.codes(on(), '1.0.0'), [])

    def test_pipeline_not_installed_or_unreadable_refuses(self):
        for have in (None, '', 'garbage', '1.2'):
            self.assertEqual(self.codes(on(), have), [cf.PIPELINE_TOO_OLD],
                             have)

    def test_a_missing_requires_file_refuses(self):
        self.requires.unlink()
        found = self.refusals(on())
        self.assertEqual([c for c, _, _ in found], [cf.PIPELINE_TOO_OLD])
        self.assertIn('no minimum', found[0][2])

    def test_a_requires_file_that_is_a_link_refuses(self):
        target = self.tmp / 'elsewhere.tsv'
        target.write_text(self.requires.read_text())
        self.requires.unlink()
        self.requires.symlink_to(target)
        self.assertEqual(self.codes(on()), [cf.PIPELINE_TOO_OLD])

    def test_an_unparsable_requires_file_refuses(self):
        cases = ['', '# only a comment\n',
                 f'{cf.FLAG}\tticket-auto-pipeline\n',
                 f'{cf.FLAG}\tticket-auto-pipeline\tnext\n',
                 f'{cf.FLAG}\tticket-planner\t0.1.0\n',
                 'OTHER_FLAG\tticket-auto-pipeline\t0.1.0\n',
                 f'{cf.FLAG} ticket-auto-pipeline 0.1.0\n']
        for text in cases:
            self.requires.write_text(text)
            self.assertEqual(self.codes(on()), [cf.PIPELINE_TOO_OLD],
                             repr(text))

    def test_an_unreadable_requires_file_refuses(self):
        self.requires.chmod(0)
        self.addCleanup(self.requires.chmod, 0o600)
        if os.access(self.requires, os.R_OK):
            self.skipTest('running as a user who reads anything')
        self.assertEqual(self.codes(on()), [cf.PIPELINE_TOO_OLD])

    def test_the_last_line_for_the_flag_wins(self):
        self.requires.write_text(
            f'{cf.FLAG}\tticket-auto-pipeline\t9.0.0\n'
            f'{cf.FLAG}\tticket-auto-pipeline\t0.1.0\n')
        self.assertEqual(self.codes(on()), [])

    def test_a_check_that_raises_is_a_refusal(self):
        with mock.patch.object(cf, 'flag_minimum',
                               side_effect=RuntimeError(MARK)):
            found = self.refusals(on())
        self.assertEqual([c for c, _, _ in found], [cf.PIPELINE_TOO_OLD])
        self.assertNotIn(MARK, found[0][2])

    def test_messages_never_hold_a_setting_value(self):
        root = self.tmp / MARK
        root.mkdir()
        env = on(FLEET_SCRIPT_ROOT=str(root))
        del env['FLEET_PHASE_DISPATCH_ENABLE']
        found = self.refusals(env, None)
        self.assertEqual(len(found), 3)
        for _, setting, message in found:
            self.assertNotIn(MARK, message)
            self.assertIn(setting, (cf.FLAG, 'FLEET_SCRIPT_ROOT'))


class StaleRoot(_Tmp):
    """CONTROL_FACTS_ROOT_STALE, flag on; the same roots with the flag off
    are covered by `FlagOff`."""

    def test_a_current_root_passes(self):
        root = self.root('0.204.0')
        self.assertEqual(self.codes(on(FLEET_SCRIPT_ROOT=str(root))), [])
        root = self.root('0.300.0')
        self.assertEqual(self.codes(on(FLEET_SCRIPT_ROOT=str(root))), [])

    def test_a_root_without_the_facts_lib_is_stale(self):
        root = self.root('0.204.0', facts=False)
        found = self.refusals(on(FLEET_SCRIPT_ROOT=str(root)))
        self.assertEqual([c for c, _, _ in found], [cf.ROOT_STALE])
        self.assertEqual(found[0][1], 'FLEET_SCRIPT_ROOT')
        self.assertIn(cf.FACTS_LIB, found[0][2])

    def test_a_facts_lib_that_is_a_link_is_stale(self):
        root = self.root('0.204.0', facts=False)
        (root / cf.FACTS_LIB).symlink_to(self.requires)
        self.assertEqual(self.codes(on(FLEET_SCRIPT_ROOT=str(root))),
                         [cf.ROOT_STALE])

    def test_an_old_or_unknown_root_version_is_stale(self):
        for version in ('0.203.0', None, 'garbage', ''):
            root = self.root(version)
            if version is None and (root / cf.VERSION_FILE).exists():
                (root / cf.VERSION_FILE).unlink()
            self.assertEqual(self.codes(on(FLEET_SCRIPT_ROOT=str(root))),
                             [cf.ROOT_STALE], version)

    def test_no_minimum_and_a_root_gives_both_refusals(self):
        self.requires.unlink()
        root = self.root('0.204.0')
        self.assertEqual(self.codes(on(FLEET_SCRIPT_ROOT=str(root))),
                         [cf.PIPELINE_TOO_OLD, cf.ROOT_STALE])

    def test_no_script_root_is_never_stale(self):
        self.assertEqual(self.codes(on(FLEET_SCRIPT_ROOT='')), [])


class Gate(_Tmp):

    def test_the_gate_prints_one_line_per_refusal_and_exits_1(self):
        env = on()
        del env['FLEET_PHASE_DISPATCH_ENABLE']
        self.requires.unlink()
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit) as done:
            main_mod.control_facts_gate(env, self.requires, lambda: '0.204.0')
        self.assertEqual(done.exception.code, 1)
        lines = err.getvalue().splitlines()
        self.assertEqual(len(lines), 2)
        self.assertIn(cf.NEEDS_PHASE_DISPATCH, lines[0])
        self.assertIn(cf.PIPELINE_TOO_OLD, lines[1])
        for line in lines:
            self.assertTrue(line.startswith('fleetd: CONTROL_FACTS_'))

    def test_the_gate_runs_before_the_supervisor(self):
        text = (FLEET / 'fleetd' / '__main__.py').read_text()
        order = [text.index('    script_root_gate()\n    two_user_pipeline_gate()\n'
                            '    control_facts_gate('
                            'command=_control_facts_flag.own_command)\n'),
                 text.index('state_dir = control_state_gate(state_dir)')]
        self.assertEqual(order, sorted(order))


class StartCommand(_Tmp):
    """With the setting on, fleetd starts only with a command line the
    live-fleetd checks of approve.sh, reject.sh and
    fleet-directive-confirm.sh recognise."""

    SEEN = ('python3 /opt/plugins/fleet-controller/1.2.3/fleetd/__main__.py '
            '--port 8787 ')
    NOT_SEEN = ('python3 -m fleet-controller.fleetd --port 8787 ',
                'python3 __main__.py ', '')

    def test_a_command_line_the_checks_see_is_no_refusal(self):
        self.assertEqual(
            cf.refusals(on(), self.requires, lambda: '0.204.0',
                        command=self.SEEN), [])

    def test_a_command_line_they_do_not_see_is_a_refusal(self):
        for command in self.NOT_SEEN:
            with self.subTest(command=command):
                found = cf.refusals(on(), self.requires, lambda: '0.204.0',
                                    command=command)
                self.assertEqual([code for code, _, _ in found],
                                 [cf.START_NOT_SEEN])
                self.assertEqual(found[0][1], cf.FLAG)
                self.assertIn('fleetd-start.sh', found[0][2])

    def test_no_command_line_given_is_not_checked(self):
        # The env check runs this module as its own process: its command
        # line is not fleetd's.
        self.assertEqual(
            cf.refusals(on(), self.requires, lambda: '0.204.0'), [])

    def test_flag_off_reads_no_command_line(self):
        for command in self.NOT_SEEN:
            self.assertEqual(cf.refusals({}, command=command), [])
        asked = mock.Mock(return_value=self.NOT_SEEN[0])
        self.assertEqual(cf.refusals({}, command=asked), [])
        asked.assert_not_called()
        # Flag on: a function is asked once (fleetd passes `own_command`).
        found = cf.refusals(on(), self.requires, lambda: '0.204.0',
                            command=asked)
        self.assertEqual([code for code, _, _ in found],
                         [cf.START_NOT_SEEN])
        asked.assert_called_once_with()

    def test_own_command_is_this_process_s_as_proc_shows_it(self):
        with open('/proc/self/cmdline', 'rb') as handle:
            raw = handle.read()
        self.assertEqual(cf.own_command(),
                         raw.replace(b'\0', b' ').decode('utf-8', 'replace'))
        self.assertEqual(cf.own_command(pid='0-no-such'), '')

    def test_the_gate_refuses_fleetd_s_own_unseen_command_line(self):
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit) as done:
            main_mod.control_facts_gate(on(), self.requires,
                                        lambda: '0.204.0',
                                        command=self.NOT_SEEN[0])
        self.assertEqual(done.exception.code, 1)
        self.assertIn(f'fleetd: {cf.START_NOT_SEEN}: ', err.getvalue())
        err = io.StringIO()
        with redirect_stderr(err):
            main_mod.control_facts_gate(on(), self.requires,
                                        lambda: '0.204.0',
                                        command=self.SEEN)
            main_mod.control_facts_gate({}, self.requires,
                                        lambda: '0.204.0',
                                        command=self.NOT_SEEN[0])
        self.assertEqual(err.getvalue(), '')

    def test_the_mark_is_the_one_both_live_checks_look_for(self):
        # One text in three places: the bash check, its Python twin, and
        # the start script's own command line.
        bash = (REPO / 'ticket-auto-pipeline' / 'lib'
                / 'control-facts.sh').read_text()
        twin = (FLEET / 'fleetd' / 'terminal_decision.py').read_text()
        start = (FLEET / 'bin' / 'fleetd-start.sh').read_text()
        self.assertEqual(cf.START_MARK, 'fleetd/__main__.py')
        self.assertIn(f'*{cf.START_MARK}*) ;;', bash)
        self.assertIn(f"if '{cf.START_MARK}' not in cmd:", twin)
        self.assertIn(f'exec python3 "$_fs_root/{cf.START_MARK}" "$@"',
                      start)


class HomeLib(_Tmp):

    def setUp(self):
        super().setUp()
        self.pipeline = self.tmp / 'pipeline'
        (self.pipeline / 'lib').mkdir(parents=True)
        self.home = self.tmp / 'home'
        (self.home / cf.HOME_LIB).parent.mkdir(parents=True)

    def state(self):
        return cf.home_lib_state(on(), home=self.home,
                                 pipeline=self.pipeline)[0]

    def test_not_shipped_yet(self):
        self.assertEqual(self.state(), cf.HOME_NOT_SHIPPED)

    def test_missing_different_and_ok(self):
        (self.pipeline / cf.FACTS_LIB).write_text('a\n')
        self.assertEqual(self.state(), cf.HOME_MISSING)
        (self.home / cf.HOME_LIB).write_text('b\n')
        self.assertEqual(self.state(), cf.HOME_DIFFERENT)
        (self.home / cf.HOME_LIB).write_text('a\n')
        self.assertEqual(self.state(), cf.HOME_OK)

    def test_a_home_copy_that_is_a_link_is_different(self):
        (self.pipeline / cf.FACTS_LIB).write_text('a\n')
        (self.home / cf.HOME_LIB).symlink_to(self.pipeline / cf.FACTS_LIB)
        self.assertEqual(self.state(), cf.HOME_DIFFERENT)

    def test_no_pipeline_folder_is_unknown(self):
        with mock.patch.object(cf, 'installed_root', return_value=None):
            state, _ = cf.home_lib_state(on(), home=self.home)
        self.assertEqual(state, cf.HOME_UNKNOWN)

    def test_never_raises(self):
        with mock.patch.object(cf, 'installed_root',
                               side_effect=RuntimeError(MARK)):
            state, detail = cf.home_lib_state(on(), home=self.home)
        self.assertEqual(state, cf.HOME_UNKNOWN)
        self.assertNotIn(MARK, detail)


class Health(unittest.TestCase):

    def sup(self, tmp):
        state = Path(tmp) / 'state'
        state.mkdir()
        return sup_mod.Supervisor(state_dir=str(state),
                                  pidfile=str(Path(tmp) / 'test.pid'), port=0)

    def test_flag_off_adds_no_health_key_and_reads_nothing(self):
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.dict(os.environ, {'FLEET_CONTROL_FACTS': 'false'}):
            sup = self.sup(tmp)
            with mock.patch.object(cf, 'home_lib_state',
                                   side_effect=AssertionError('read')):
                self.assertIsNone(sup._control_facts_home_lib_check())
            self.assertNotIn('control_facts', sup._health_state)

    def test_flag_on_records_the_row_and_prints_once(self):
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.dict(os.environ, {'FLEET_CONTROL_FACTS': 'true'}):
            sup = self.sup(tmp)
            err = io.StringIO()
            with mock.patch.object(cf, 'home_lib_state',
                                   return_value=(cf.HOME_DIFFERENT, 'x')), \
                    redirect_stderr(err):
                for _ in range(3):
                    sup._control_facts_home_lib_check()
            self.assertEqual(err.getvalue().count(cf.HOME_LIB_CODE), 1)
            self.assertEqual(sup._health_state['control_facts'], {
                'enabled': True,
                'home_lib': {'state': cf.HOME_DIFFERENT, 'detail': 'x'}})

    def test_the_health_payload_names_the_key_only_when_present(self):
        text = (FLEET / 'fleetd' / 'supervisor.py').read_text()
        self.assertIn("if state.get('control_facts') is not None:", text)


def _clean_env(home, **extra):
    env = {'PATH': '/usr/bin:/bin', 'HOME': str(home), 'CI': 'true'}
    env.update(extra)
    return env


class _Home(unittest.TestCase):

    def setUp(self):
        holder = tempfile.TemporaryDirectory(prefix='cf-h-')
        self.addCleanup(holder.cleanup)
        self.home = Path(holder.name)


class Cli(_Home):
    SCRIPT = FLEET / 'fleetd' / 'control_facts_flag.py'

    def run_cli(self, *args, **env):
        return subprocess.run([sys.executable, str(self.SCRIPT), *args],
                              capture_output=True, text=True,
                              env=_clean_env(self.home, **env), timeout=60)

    def test_off_prints_nothing(self):
        done = self.run_cli('refusals')
        self.assertEqual((done.returncode, done.stdout), (0, ''))
        done = self.run_cli('home-lib')
        self.assertEqual(done.stdout, 'off\t\n')

    def test_on_without_phase_dispatch_prints_tab_rows(self):
        done = self.run_cli('refusals', FLEET_CONTROL_FACTS='true')
        self.assertEqual(done.returncode, 1)
        rows = [line.split('\t') for line in done.stdout.splitlines()]
        self.assertIn(cf.NEEDS_PHASE_DISPATCH, [row[0] for row in rows])
        for row in rows:
            self.assertEqual(len(row), 3)

    def test_usage(self):
        self.assertEqual(self.run_cli().returncode, 2)


class EnvCheckRows(_Home):
    """The env check prints one CONTROL_FACTS row with the flag off and the
    refusal rows plus a home-copy row with it on."""

    def run_check(self, **env):
        project = self.home / 'project'
        project.mkdir(exist_ok=True)
        done = subprocess.run(
            ['bash', str(FLEET / 'lib' / 'fleet-env-check.sh'), str(project)],
            capture_output=True, text=True, timeout=120,
            env=_clean_env(self.home, TICKET_LIB_SYNC_CHECK='off', **env))
        return [line for line in done.stdout.splitlines()
                if line.startswith('CONTROL_FACTS')]

    def test_off_is_one_info_row(self):
        rows = self.run_check()
        self.assertEqual(len(rows), 1)
        self.assertTrue(rows[0].startswith('CONTROL_FACTS|info|off|'), rows)

    def test_on_shows_fail_rows_and_the_home_row(self):
        rows = self.run_check(FLEET_CONTROL_FACTS='true')
        self.assertTrue(any(row.startswith(
            f'CONTROL_FACTS|fail|{cf.NEEDS_PHASE_DISPATCH}|') for row in rows),
            rows)
        self.assertEqual(len([r for r in rows
                              if r.startswith('CONTROL_FACTS_HOME_LIB|')]), 1)


class EnvCheckCrash(_Home):
    """A check that crashes with no answer is a `warn` row, never `ok`."""

    def test_a_crashing_check_is_not_ok(self):
        stub = self.home / 'bin'
        stub.mkdir()
        (stub / 'python3').write_text('#!/bin/sh\nexit 3\n')
        (stub / 'python3').chmod(0o755)
        project = self.home / 'project'
        project.mkdir()
        env = _clean_env(self.home, TICKET_LIB_SYNC_CHECK='off',
                         FLEET_CONTROL_FACTS='true',
                         FLEET_SCRIPT_ROOT=str(self.home / 'root'))
        env['PATH'] = f'{stub}:/usr/bin:/bin'
        done = subprocess.run(
            ['bash', str(FLEET / 'lib' / 'fleet-env-check.sh'), str(project)],
            capture_output=True, text=True, timeout=120, env=env)
        rows = done.stdout.splitlines()
        facts = [r for r in rows if r.startswith('CONTROL_FACTS|')]
        self.assertEqual(len(facts), 1, rows)
        self.assertTrue(facts[0].startswith('CONTROL_FACTS|warn|on|'), facts)
        self.assertIn('did not run', facts[0])
        root = [r for r in rows if r.startswith('SCRIPT_ROOT|')]
        self.assertEqual(len(root), 1, rows)
        self.assertTrue(root[0].startswith('SCRIPT_ROOT|warn|set|'), root)


class FlagOffImportsNoLedger(_Home):
    """Task 1.6: fleetd's entry modules with the flag off load no ledger
    module, in a fresh interpreter with a cleaned environment."""

    LEDGER = ('fleetd.ledger', 'fleetd.ledger_format', 'fleetd.content_id',
              'fleetd.decisions', 'fleetd.terminal_decision')

    def test_no_ledger_module_is_loaded(self):
        code = ('import sys; sys.path.insert(0, %r)\n'
                'import fleetd.__main__, fleetd.supervisor\n'
                'names = %r\n'
                'print(",".join(n for n in names if n in sys.modules))\n'
                % (str(FLEET), self.LEDGER))
        done = subprocess.run([sys.executable, '-c', code],
                              capture_output=True, text=True, timeout=120,
                              env=_clean_env(self.home, FLEET_CONTROL_FACTS='false'))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout.strip(), '')


class RequiresFlagsFile(unittest.TestCase):

    def test_the_shipped_file_names_the_flag(self):
        minimum, why = cf.flag_minimum()
        self.assertIsNone(why)
        version = json.loads((REPO / 'ticket-auto-pipeline' / '.claude-plugin'
                              / 'plugin.json').read_text())['version']
        self.assertLessEqual(cf.version_numbers(minimum), cf.version_numbers(version))


if __name__ == '__main__':
    unittest.main()
