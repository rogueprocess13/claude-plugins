"""The start-up refusals of the split layout (control-state-split, D1).

With `FLEET_CONTROL_STATE_DIR` unset nothing is checked and nothing changes.
With it set, each reason in `control_state.refusals` stops fleetd before a
Supervisor exists (`__main__.control_state_gate`), names the setting at
fault and never a value, and is an error row in `fleet-env-check.sh` through
the same function (`control_state.py refusals`). A new deployment (no store
anywhere) starts. The anchor is not read by control with the setting set
(programme test T72).
"""
import io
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
from fleetd import control_state as cs  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

FLEETD = Path(__file__).resolve().parent.parent
MARK = 'zz-marker-value'


def ok_requires():
    return [('ticket-auto-pipeline', 'ok')]


class _Sandbox(unittest.TestCase):

    def setUp(self):
        # Private directories, whatever the caller's umask: a parent another
        # user can write is itself a refusal (CONTROL_DIR_UNSAFE).
        self.addCleanup(os.umask, os.umask(0o077))
        # The host's kernel setting is not what these cases are about.
        self._hardlinks = mock.patch.object(
            cs, '_protected_hardlinks', return_value='1')
        self._hardlinks.start()
        self.addCleanup(self._hardlinks.stop)
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        for name in ('state', 'logs', 'repos'):
            (self.root / name).mkdir()
        self.env = {
            cs.CONTROL_SETTING: f'{self.root}/ctl',
            cs.EXCHANGE_SETTING: f'{self.root}/xch',
            cs.LOG_SETTING: f'{self.root}/logs',
            'REPOS_ROOT': f'{self.root}/repos',
        }
        self.state = self.root / 'state'

    def codes(self, env=None, state=None, requires=ok_requires):
        return [r.code for r in cs.refusals(
            state or self.state, self.env if env is None else env,
            requires=requires)]


class Unset(_Sandbox):

    def test_nothing_is_checked(self):
        env = {cs.EXCHANGE_SETTING: 'relative', cs.LOG_SETTING: 'relative',
               cs.PUSHER_SETTING: 'false'}
        (self.state / cs.STORE_NAME).write_text('')
        self.assertEqual(
            cs.refusals(self.state, env,
                        requires=lambda: [('ticket-auto-pipeline', 'below')]),
            [])

    def test_the_gate_returns_the_state_dir_as_given(self):
        env = {'FLEET_STATE_DIR': 'kept'}
        self.assertEqual(main_mod.control_state_gate('rel/dir', env),
                         'rel/dir')
        self.assertIsNone(main_mod.control_state_gate(None, env))
        self.assertEqual(env, {'FLEET_STATE_DIR': 'kept'})
        self.assertEqual(sorted(p.name for p in self.root.iterdir()),
                         ['logs', 'repos', 'state'])


class Refusals(_Sandbox):

    def test_a_new_deployment_is_not_refused(self):
        self.assertEqual(self.codes(), [])
        # Also with directories that exist.
        (self.root / 'ctl').mkdir(mode=0o700)
        self.assertEqual(self.codes(), [])

    def test_repos_root_must_be_in_the_environment(self):
        # control-trust-audit: with the control setting set, REPOS_ROOT is a
        # control setting and comes from fleetd's own environment only.
        del self.env['REPOS_ROOT']
        self.assertEqual(self.codes(), ['REPOS_ROOT_NOT_IN_ENV'])
        self.env['REPOS_ROOT'] = MARK
        found = cs.refusals(self.state, self.env, requires=ok_requires)
        self.assertEqual([r.code for r in found], ['REPOS_ROOT_NOT_IN_ENV'])
        self.assertEqual(found[0].setting, 'REPOS_ROOT')
        self.assertNotIn(MARK, found[0].message)
        self.assertIn('CLAUDE.md', found[0].message)

    def test_a_notifier_token_needs_a_channel_in_the_environment(self):
        self.env[cs.NOTIFY_TOKEN_SETTING] = MARK
        found = cs.refusals(self.state, self.env, requires=ok_requires)
        self.assertEqual([r.code for r in found],
                         ['NOTIFY_CHANNEL_NOT_IN_ENV'])
        self.assertEqual(found[0].setting, cs.NOTIFY_CHANNEL_SETTING)
        self.assertNotIn(MARK, found[0].message)
        self.env[cs.NOTIFY_CHANNEL_SETTING] = 'C0'
        self.assertEqual(self.codes(), [])
        # No token: no notifier, so no channel is needed.
        del self.env[cs.NOTIFY_TOKEN_SETTING]
        del self.env[cs.NOTIFY_CHANNEL_SETTING]
        self.assertEqual(self.codes(), [])

    def test_without_the_control_setting_nothing_new_is_refused(self):
        env = {cs.NOTIFY_TOKEN_SETTING: MARK}
        self.assertEqual(
            cs.refusals(self.state, env, requires=ok_requires), [])

    def test_a_relative_control_directory(self):
        self.env[cs.CONTROL_SETTING] = MARK
        self.assertEqual(self.codes(), ['CONTROL_DIR_NOT_ABSOLUTE'])

    def test_the_exchange_directory_is_required_and_absolute(self):
        self.env[cs.EXCHANGE_SETTING] = MARK
        self.assertEqual(self.codes(), ['EXCHANGE_DIR_NOT_ABSOLUTE'])
        del self.env[cs.EXCHANGE_SETTING]
        self.assertEqual(self.codes(), ['EXCHANGE_DIR_NOT_ABSOLUTE'])

    def test_the_log_dir_is_required_and_absolute(self):
        self.env[cs.LOG_SETTING] = MARK
        self.assertEqual(self.codes(), ['LOG_DIR_NOT_ABSOLUTE'])
        del self.env[cs.LOG_SETTING]
        self.assertEqual(self.codes(), ['LOG_DIR_NOT_ABSOLUTE'])

    def test_the_control_root_under_a_worker_tree(self):
        for inside in ('repos', 'logs', 'xch'):
            with self.subTest(inside=inside):
                env = dict(self.env)
                env[cs.CONTROL_SETTING] = f'{self.root}/{inside}/ctl'
                self.assertEqual(self.codes(env), ['ROOTS_NESTED'])
        env = dict(self.env)
        env[cs.CONTROL_SETTING] = env[cs.LOG_SETTING]
        self.assertEqual(self.codes(env), ['ROOTS_NESTED'])

    def test_a_worker_tree_under_the_control_root(self):
        for name in (cs.LOG_SETTING, cs.EXCHANGE_SETTING, 'REPOS_ROOT'):
            with self.subTest(setting=name):
                env = dict(self.env)
                env[name] = f'{self.root}/ctl/sub'
                found = cs.refusals(self.state, env, requires=ok_requires)
                self.assertEqual([r.code for r in found], ['ROOTS_NESTED'])
                self.assertEqual(found[0].setting, name)

    def test_nesting_through_a_link_is_seen(self):
        (self.root / 'link').symlink_to(self.root / 'repos')
        self.env[cs.CONTROL_SETTING] = f'{self.root}/link/ctl'
        self.assertEqual(self.codes(), ['ROOTS_NESTED'])

    def test_not_migrated(self):
        (self.state / cs.STORE_NAME).write_text('')
        self.assertEqual(self.codes(), ['NOT_MIGRATED'])
        # A store in the control root: migrated.
        (self.root / 'ctl').mkdir()
        (self.root / 'ctl' / cs.STORE_NAME).write_text('')
        self.assertEqual(self.codes(), [])

    def test_not_migrated_without_a_store(self):
        # FLEET_STORE_ENABLE=false: there is no store file to read. A spawn
        # queue, a fence or a run record shows the directory is in use.
        for name in ('fleet-default-spawn-queue.jsonl', 'T-1-fence',
                     'T-1-run.json'):
            with self.subTest(file=name):
                path = self.state / name
                path.write_text('')
                env = dict(self.env, FLEET_STORE_ENABLE='false')
                self.assertEqual(self.codes(env), ['NOT_MIGRATED'])
                # The setting is not what is read: the files are.
                self.assertEqual(self.codes(), ['NOT_MIGRATED'])
                # One of the three in the control root: migrated.
                (self.root / 'ctl').mkdir(exist_ok=True)
                moved = self.root / 'ctl' / 'T-9-run.json'
                moved.write_text('')
                self.assertEqual(self.codes(env), [])
                moved.unlink()
                path.unlink()
        # Files that are not one of the three do not count.
        (self.state / 'T-1-pipeline.log').write_text('')
        (self.state / 'fleet-default-spawn-queue.jsonl.lock').write_text('')
        self.assertEqual(self.codes(), [])

    def test_not_migrated_names_no_value(self):
        (self.state / 'T-1-fence').write_text('')
        found = cs.refusals(self.state, self.env, requires=ok_requires)
        self.assertEqual([r.setting for r in found], [cs.CONTROL_SETTING])
        self.assertNotIn(str(self.root), found[0].message)

    def test_a_store_in_both_and_queue_files_only_in_the_old_one(self):
        # A copied store with the queue, fences and run records left
        # behind is not a finished migration.
        (self.root / 'ctl').mkdir()
        for directory in (self.state, self.root / 'ctl'):
            (directory / cs.STORE_NAME).write_text('')
        (self.state / 'T-1-fence').write_text('')
        self.assertEqual(self.codes(), ['NOT_MIGRATED'])

    def test_the_control_root_as_the_old_state_dir_is_not_a_migration(self):
        (self.root / 'ctl').mkdir()
        self.assertEqual(self.codes(state=self.root / 'ctl'), [])

    def test_repos_root_is_read_from_claude_md_only_without_the_setting(self):
        # Was `..._as_the_env_check_does`: with the control setting set the
        # workspace CLAUDE.md named REPOS_ROOT for the nesting check. Since
        # control-trust-audit it is not read then (a worker can write it).
        project = self.root / 'project'
        project.mkdir()
        (project / 'CLAUDE.md').write_text(
            '# Project\n\n`REPOS_ROOT` = `' + f'{self.root}/repos' + '`\n')
        env = dict(self.env)
        del env['REPOS_ROOT']
        env[cs.CONTROL_SETTING] = f'{self.root}/repos/ctl'
        found = cs.refusals(self.state, env, requires=ok_requires,
                            project_dir=project)
        self.assertEqual([r.code for r in found], ['REPOS_ROOT_NOT_IN_ENV'])
        self.assertIsNone(cs.repos_root(env, project))
        self.assertIsNone(cs.projection_marker_path(env, project))
        # In the environment, the nesting is found as before.
        env['REPOS_ROOT'] = f'{self.root}/repos'
        found = cs.refusals(self.state, env, requires=ok_requires,
                            project_dir=project)
        self.assertEqual([r.code for r in found], ['ROOTS_NESTED'])
        self.assertIn('REPOS_ROOT', found[0].message)
        # Without the control setting the file is read, as before.
        self.assertEqual(cs.repos_root({}, project),
                         Path(f'{self.root}/repos'))
        # The environment wins over the file.
        self.assertEqual(cs.repos_root({'REPOS_ROOT': '/elsewhere'}, project),
                         Path('/elsewhere'))
        self.assertIsNone(cs.repos_root({'REPOS_ROOT': 'relative'}, project))

    def test_the_control_root_in_the_scratch_dir_the_workspace_or_the_old_state_dir(self):
        for name in ('tmp', 'ws'):
            (self.root / name).mkdir()
        cases = {
            'scratch': dict(self.env, TICKET_TMP_DIR=f'{self.root}/tmp',
                            **{cs.CONTROL_SETTING: f'{self.root}/tmp/ctl'}),
            'scratch itself': dict(self.env, TICKET_TMP_DIR=f'{self.root}/ctl'),
            'workspace': dict(self.env, FLEETD_WORKSPACE=f'{self.root}/ws',
                              **{cs.CONTROL_SETTING: f'{self.root}/ws/ctl'}),
            'old state dir': dict(self.env, **{
                cs.CONTROL_SETTING: f'{self.root}/state/ctl'}),
        }
        for label, env in cases.items():
            with self.subTest(case=label):
                found = cs.refusals(self.state, env, requires=ok_requires)
                self.assertEqual([r.code for r in found], ['ROOTS_NESTED'])
                self.assertNotIn(str(self.root), found[0].message)
        # The default scratch directory, with no TICKET_TMP_DIR.
        env = dict(self.env)
        env[cs.CONTROL_SETTING] = f'/tmp/ticket-auto-{os.geteuid()}/ctl'
        self.assertIn('ROOTS_NESTED', self.codes(env))

    def test_an_existing_control_root_must_be_private_and_real(self):
        ctl = self.root / 'ctl'
        ctl.mkdir(mode=0o700)
        self.assertEqual(self.codes(), [])
        for mode in (0o770, 0o707, 0o1777, 0o720):
            with self.subTest(mode=oct(mode)):
                os.chmod(ctl, mode)
                self.assertEqual(self.codes(), ['CONTROL_DIR_UNSAFE'])
        ctl.rmdir()
        (self.root / 'real').mkdir(mode=0o700)
        ctl.symlink_to(self.root / 'real')
        found = cs.refusals(self.state, self.env, requires=ok_requires)
        self.assertEqual([r.code for r in found], ['CONTROL_DIR_UNSAFE'])
        self.assertNotIn(str(self.root), found[0].message)

    def test_a_parent_another_user_can_write_must_be_sticky(self):
        parent = self.root / 'shared'
        parent.mkdir()
        env = dict(self.env)
        env[cs.CONTROL_SETTING] = f'{parent}/deep/ctl'
        for mode, want in ((0o700, []), (0o755, []), (0o1777, []),
                           (0o775, ['CONTROL_DIR_UNSAFE']),
                           (0o777, ['CONTROL_DIR_UNSAFE'])):
            with self.subTest(mode=oct(mode)):
                os.chmod(parent, mode)
                self.assertEqual(self.codes(env), want)
        os.chmod(parent, 0o700)

    def test_the_kernel_setting_must_be_one(self):
        for value in ('0', '', None, '2'):
            with self.subTest(value=value), mock.patch.object(
                    cs, '_protected_hardlinks', return_value=value):
                found = cs.refusals(self.state, self.env,
                                    requires=ok_requires)
                self.assertEqual([r.code for r in found],
                                 ['HARDLINKS_UNPROTECTED'])
                self.assertIn('fs.protected_hardlinks', found[0].message)
        self._hardlinks.stop()
        try:
            setting = self.root / 'protected_hardlinks'
            with mock.patch.object(cs, 'PROTECTED_HARDLINKS', str(setting)):
                self.assertIsNone(cs._protected_hardlinks())
                setting.write_text('1\n')
                self.assertEqual(cs._protected_hardlinks(), '1')
        finally:
            self._hardlinks.start()

    def test_with_the_control_root_as_the_state_dir_the_workspace_is_examined(self):
        ws = self.root / 'ws'
        ws.mkdir()
        (self.root / 'ctl').mkdir(mode=0o700)
        env = dict(self.env, FLEETD_WORKSPACE=str(ws))
        ctl = self.root / 'ctl'
        self.assertEqual(self.codes(env, state=ctl), [])
        (ws / 'T-1-run.json').write_text('{}')
        self.assertEqual(self.codes(env, state=ctl), ['NOT_MIGRATED'])
        (ctl / 'T-9-fence').write_text('{}')
        self.assertEqual(self.codes(env, state=ctl), [])

    def test_more_files_show_a_deployment_in_use(self):
        for name in ('T-1-last-generation', 'T-1-post-dispatch.json'):
            with self.subTest(file=name):
                (self.state / name).write_text('1')
                self.assertEqual(self.codes(), ['NOT_MIGRATED'])
                (self.state / name).unlink()
        (self.state / 'kill-requests').mkdir()
        self.assertEqual(self.codes(), ['NOT_MIGRATED'])
        (self.state / 'kill-requests').rmdir()
        (self.state / 'notes.txt').write_text('not state')
        self.assertEqual(self.codes(), [])

    def test_a_directory_that_cannot_be_read_is_refused(self):
        with mock.patch.object(cs.os, 'listdir',
                               side_effect=PermissionError('no')):
            self.assertEqual(self.codes(), ['NOT_MIGRATED'])
        self.assertEqual(self.codes(state=self.root / 'absent'), [])
        (self.root / 'a-file').write_text('x')
        self.assertEqual(self.codes(state=self.root / 'a-file'),
                         ['NOT_MIGRATED'])

    def test_the_pipeline_below_the_minimum(self):
        for state in ('below', 'missing'):
            with self.subTest(state=state):
                self.assertEqual(
                    self.codes(requires=lambda: [
                        ('ticket-auto-pipeline', state)]),
                    ['PIPELINE_TOO_OLD'])
        self.assertEqual(
            self.codes(requires=lambda: [('ticket-auto-pipeline',
                                          'unknown')]), [])

    def test_the_pusher_off(self):
        self.env[cs.PUSHER_SETTING] = 'false'
        self.assertEqual(self.codes(), ['PUSHER_OFF'])

    def test_several_reasons_are_all_listed(self):
        env = {cs.CONTROL_SETTING: f'{self.root}/ctl'}
        self.assertEqual(
            self.codes(env),
            ['LOG_DIR_NOT_ABSOLUTE', 'EXCHANGE_DIR_NOT_ABSOLUTE',
             'REPOS_ROOT_NOT_IN_ENV'])

    def test_a_refusal_names_the_setting_and_never_a_value(self):
        env = {cs.CONTROL_SETTING: MARK, cs.EXCHANGE_SETTING: MARK,
               cs.LOG_SETTING: MARK, 'REPOS_ROOT': MARK}
        found = cs.refusals(self.state, env, requires=ok_requires)
        self.assertEqual(len(found), 4)
        for refusal in found:
            self.assertNotIn(MARK, refusal.message)
            self.assertIn(refusal.setting, refusal.message)
        (self.state / cs.STORE_NAME).write_text('')
        for refusal in cs.refusals(self.state, self.env,
                                   requires=ok_requires):
            self.assertNotIn(str(self.root), refusal.message)

    def test_the_requires_check_reads_this_plugins_file(self):
        states = cs._requires_states(FLEETD.parent)
        self.assertEqual([name for name, _ in states],
                         ['ticket-auto-pipeline'])
        self.assertEqual(cs._requires_states(self.root), [])
        self.assertTrue(cs._version_ge('0.195.0', '0.195.0'))
        self.assertTrue(cs._version_ge('0.200.1', '0.195.0'))
        self.assertFalse(cs._version_ge('0.194.9', '0.195.0'))
        self.assertTrue(cs._version_ge('1.0', '0.195.0'))


class Gate(_Sandbox):

    def gate(self, env, state_dir=None):
        err = io.StringIO()
        with redirect_stderr(err), mock.patch.object(
                main_mod, '_notify_gate_stop') as notify:
            try:
                result = main_mod.control_state_gate(
                    state_dir, env, requires=ok_requires)
                code = None
            except SystemExit as exc:
                result, code = None, exc.code
        return result, code, err.getvalue(), notify

    def test_a_usable_layout_starts_on_the_control_root(self):
        env = dict(self.env, FLEET_STATE_DIR=str(self.state))
        result, code, err, notify = self.gate(env)
        self.assertIsNone(code, err)
        self.assertEqual(result, f'{self.root}/ctl')
        self.assertEqual(env['FLEET_STATE_DIR'], f'{self.root}/ctl')
        for name in ('ctl', 'xch'):
            made = self.root / name
            self.assertTrue(made.is_dir())
            self.assertEqual(made.stat().st_mode & 0o777, 0o700)
        notify.assert_not_called()

    def test_a_state_dir_argument_is_the_directory_used_before(self):
        other = self.root / 'other-state'
        other.mkdir()
        (other / cs.STORE_NAME).write_text('')
        _, code, err, _ = self.gate(dict(self.env), str(other))
        self.assertEqual(code, 1)
        self.assertIn('NOT_MIGRATED', err)

    def test_each_refusal_stops_the_start_and_makes_nothing(self):
        cases = {
            'CONTROL_DIR_NOT_ABSOLUTE': {cs.CONTROL_SETTING: MARK},
            'EXCHANGE_DIR_NOT_ABSOLUTE': {cs.EXCHANGE_SETTING: MARK},
            'LOG_DIR_NOT_ABSOLUTE': {cs.LOG_SETTING: MARK},
            'ROOTS_NESTED': {cs.CONTROL_SETTING: f'{self.root}/repos/c'},
            'PUSHER_OFF': {cs.PUSHER_SETTING: 'false'},
        }
        for want, change in cases.items():
            with self.subTest(code=want):
                env = dict(self.env, FLEET_STATE_DIR=str(self.state),
                           **change)
                _, code, err, notify = self.gate(env)
                self.assertEqual(code, 1)
                self.assertIn(want, err)
                self.assertNotIn(MARK, err)
                self.assertIn('refusing to start', err)
                self.assertEqual(env['FLEET_STATE_DIR'], str(self.state))
                self.assertFalse((self.root / 'ctl').exists())
                self.assertFalse((self.root / 'xch').exists())
                self.assertFalse((self.root / 'repos' / 'c').exists())
                self.assertEqual(notify.call_count, 1)
                self.assertEqual(notify.call_args[0][3],
                                 'FLEETD_CONTROL_STATE_REFUSED')
                self.assertNotIn(MARK, notify.call_args[0][4])

    def test_a_control_root_made_unsafe_stops_the_start(self):
        with mock.patch.object(cs, 'check_control_root',
                               side_effect=[None, 'bad-mode']):
            _, code, err, _ = self.gate(dict(self.env))
        self.assertEqual(code, 1)
        self.assertIn('CONTROL_DIR_UNSAFE', err)

    def test_the_notice_of_a_refusal_is_posted_once_over_three_starts(self):
        # A service manager restarts a refused fleetd again and again. The
        # "already sent" mark is in the state directory used before, which
        # exists when the control directory does not.
        bindir = self.root / 'bin'
        bindir.mkdir()
        posts = self.root / 'posts'
        (bindir / 'curl').write_text(
            '#!/usr/bin/env bash\ncat >/dev/null 2>&1 || true\n'
            f'echo post >>{posts}\n'
            'printf \'{"ok": true, "ts": "1700000000.000100"}\'\n')
        os.chmod(bindir / 'curl', 0o755)
        environ = {
            'PATH': f'{bindir}:{os.environ.get("PATH", "")}',
            'HOME': str(self.root), 'SLACK_BOT_TOKEN': 'xoxb-test',
            'SLACK_CHANNEL': 'C1', cs.CONTROL_SETTING: 'relative',
            cs.EXCHANGE_SETTING: f'{self.root}/xch',
            cs.LOG_SETTING: f'{self.root}/logs',
        }
        with mock.patch.dict(os.environ, environ, clear=True):
            for _ in range(3):
                err = io.StringIO()
                with redirect_stderr(err), self.assertRaises(SystemExit):
                    main_mod.control_state_gate(
                        str(self.state), os.environ, requires=ok_requires)
                self.assertIn('CONTROL_DIR_NOT_ABSOLUTE', err.getvalue())
        self.assertEqual(posts.read_text().splitlines(), ['post'])
        marks = sorted(p.name for p in self.state.iterdir())
        self.assertTrue(any(n.endswith('-gate-stop-notify.json')
                            for n in marks), marks)
        self.assertFalse((self.root / 'ctl').exists())

    def test_a_directory_that_cannot_be_made_stops_the_start(self):
        (self.root / 'ctl').write_text('a file')
        _, code, err, _ = self.gate(dict(self.env))
        self.assertEqual(code, 1)
        self.assertIn('refusing to start', err)

    def test_main_runs_the_gate_before_the_env_check(self):
        source = (FLEETD / '__main__.py').read_text()
        body = source[source.index('def main('):]
        self.assertLess(body.index('control_state_gate(state_dir)'),
                        body.index('_run_startup_env_check(state_dir)'))


class Cli(_Sandbox):

    def run_cli(self, env):
        full = {'PATH': os.environ.get('PATH', ''),
                'HOME': str(self.root / 'home')}
        full.update(env)
        return subprocess.run(
            [sys.executable, str(FLEETD / 'control_state.py'), 'refusals',
             '--state-dir', str(self.state)],
            env=full, capture_output=True, text=True, timeout=30)

    def test_unset_prints_nothing(self):
        done = self.run_cli({})
        self.assertEqual((done.returncode, done.stdout), (0, ''))

    def test_a_refusal_is_one_tab_separated_line(self):
        env = dict(self.env)
        env[cs.LOG_SETTING] = MARK
        done = self.run_cli(env)
        self.assertEqual(done.returncode, 1)
        rows = [line.split('\t') for line in done.stdout.splitlines()]
        codes = [row[0] for row in rows]
        self.assertIn('LOG_DIR_NOT_ABSOLUTE', codes)
        for row in rows:
            self.assertEqual(len(row), 3)
        self.assertNotIn(MARK, done.stdout + done.stderr)


class AnchorIgnored(_Sandbox):
    """T72: with the setting set, control never reads the anchor."""

    def setUp(self):
        super().setUp()
        anchor = self.root / 'repos' / '.ticket-auto'
        anchor.mkdir()
        (self.root / 'elsewhere').mkdir()
        (anchor / 'log-dir').write_text(f'{self.root}/elsewhere\n')
        (self.root / 'ctl').mkdir()
        self.ctl = self.root / 'ctl'

    def test_the_log_dir_is_the_setting(self):
        with mock.patch.dict(os.environ, self.env):
            self.assertEqual(sup_mod._resolved_log_dir(self.ctl),
                             f'{self.root}/logs')
            self.assertEqual(sup_mod._pipeline_log_dir(self.ctl),
                             self.root / 'logs')
            self.assertEqual(
                sup_mod._pipeline_log_path(self.ctl, 'T-1'),
                self.root / 'logs' / 'T-1-pipeline.log')

    def test_the_anchor_is_never_opened(self):
        with mock.patch.dict(os.environ, self.env), mock.patch.object(
                cs._log_dir_mod, 'resolve_log_dir',
                side_effect=AssertionError('anchor read')), \
                mock.patch.object(cs._log_dir_mod, 'read_anchor',
                                  side_effect=AssertionError('anchor read')):
            sup_mod._resolved_log_dir(self.ctl)
            sup_mod._pipeline_log_dir(self.ctl)

    def test_unset_the_anchor_is_read_as_before(self):
        env = {'REPOS_ROOT': self.env['REPOS_ROOT']}
        with mock.patch.dict(os.environ, env):
            for name in (cs.CONTROL_SETTING, cs.LOG_SETTING):
                os.environ.pop(name, None)
            self.assertEqual(sup_mod._resolved_log_dir(self.state),
                             f'{self.root}/elsewhere')

    def test_a_setting_that_cannot_be_used_never_falls_back_to_it(self):
        env = dict(self.env)
        env[cs.LOG_SETTING] = 'relative'
        with mock.patch.dict(os.environ, env):
            self.assertEqual(sup_mod._resolved_log_dir(self.ctl),
                             str(self.ctl))
            self.assertEqual(sup_mod._pipeline_log_dir(self.ctl), self.ctl)


if __name__ == '__main__':
    sys.exit(unittest.main())
