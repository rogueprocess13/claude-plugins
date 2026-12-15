"""Nothing from the worker's home (two-user-split P7).

In a two-user deployment fleetd

  - starts no shared-scripts check and compares no home copy
    (`lib_sync.check`, `Supervisor.lib_sync_cycle`);
  - refuses to start on a script root the worker user could change, where
    one user gets a warning (`script_root.trust_refusal`,
    `__main__.script_root_gate`, `helper.py script-root`), and fails the
    self-check's item `script-root` when the folder changes later;
  - takes the workers' home from the user database, under the user id the
    deployment file names, never from its own `HOME`.

Two-user is known from the deployment file only (`helper.use_deployment`).
With no file, and with a trusted file that says one user, every case here
answers as before. The plugin-folder resolver's half is in
`test_plugin_root_parity.py`.

No case reads a file under /etc: a `Deployment` is built by hand, or a
scratch file is judged with the fixed owner (root), which makes it a bad
file, and a bad file counts as two users.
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

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import __main__ as main_mod  # noqa: E402
from fleetd import assurance as a  # noqa: E402
from fleetd import helper  # noqa: E402
from fleetd import lib_sync  # noqa: E402
from fleetd import script_root  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests.test_script_root import _complete, _plant  # noqa: E402

SETTING = helper.SCRIPT_ROOT_SETTING
EUID = os.geteuid()
FLEET = Path(__file__).resolve().parents[2]


def two_user(**over):
    data = {'version': 1, 'two_user': True, 'managed': False,
            'worker_uid': EUID + 1, 'control_uid': EUID}
    data.update(over)
    return a.Deployment(a.TRUSTED, True, False, data, '')


ONE_USER = a.Deployment(a.TRUSTED, False, False,
                        {'version': 1, 'two_user': False, 'managed': False},
                        '')
BAD = a.Deployment(a.BAD, True, False, {}, 'FILE_NOT_ROOT_OWNED')


class _Base(unittest.TestCase):
    def setUp(self):
        helper.reset_for_test()
        self.addCleanup(helper.reset_for_test)
        self._tmp = tempfile.TemporaryDirectory(prefix='worker-home-')
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name).resolve()
        # The scratch deployments name a worker this host does not have:
        # give that user id a home folder (a missing entry is a refusal).
        users = mock.patch.object(
            helper.pwd, 'getpwuid',
            return_value=mock.Mock(pw_dir='/home/the-worker'))
        users.start()
        self.addCleanup(users.stop)


class ModeTest(_Base):
    def test_two_user_is_known_from_the_deployment_only(self):
        self.assertFalse(helper.two_user())
        with mock.patch.dict(os.environ, {'FLEET_HELPER_ENV_MODE': 'narrow',
                                          'FLEET_TWO_USER': '1'}):
            self.assertFalse(helper.two_user())
        helper.use_deployment(a.NO_FILE)
        self.assertFalse(helper.two_user())
        helper.use_deployment(ONE_USER)
        self.assertFalse(helper.two_user())
        helper.use_deployment(two_user())
        self.assertTrue(helper.two_user())

    def test_a_bad_file_counts_as_two_users(self):
        helper.use_deployment(BAD)
        self.assertTrue(helper.two_user())
        self.assertEqual(helper.worker_home(), '')

    def test_worker_home_is_the_user_databases(self):
        self.assertEqual(helper.worker_home(), '')
        helper.use_deployment(two_user(worker_uid=4321))
        entry = mock.Mock(pw_dir='/home/the-worker')
        with mock.patch.object(helper.pwd, 'getpwuid',
                               return_value=entry) as asked:
            self.assertEqual(helper.worker_home(), '/home/the-worker')
        asked.assert_called_once_with(4321)
        # A user id with no entry, or an entry with no absolute folder: a
        # refusal for the caller, never ''.
        with mock.patch.object(helper.pwd, 'getpwuid', side_effect=KeyError):
            with self.assertRaises(LookupError):
                helper.worker_home()
        for folder in ('', 'relative/home'):
            with mock.patch.object(helper.pwd, 'getpwuid',
                                   return_value=mock.Mock(pw_dir=folder)):
                with self.assertRaises(LookupError):
                    helper.worker_home()
        helper.reset_for_test()
        self.assertEqual(helper.worker_home(), '')


class LibSyncTest(_Base):
    """P7.1: no shared-scripts check into the worker's home."""

    def _installed(self):
        home = self.tmp / 'home'
        root = (home / '.claude' / 'plugins' / 'cache' / 'm'
                / 'fleet-controller' / '0.9.0')
        (root / 'lib').mkdir(parents=True)
        (root / 'fleetd').mkdir()
        (root / 'lib' / 'lib-sync-check.sh').write_text(
            '#!/usr/bin/env bash\necho "LIB_SYNC|fleet-controller|ok|0.9.0|0.9.0"\n')
        (root / 'fleetd' / '__main__.py').write_text('')
        return root, {'HOME': str(home), 'PATH': os.environ.get('PATH', '')}

    def test_one_user_runs_the_check_as_before(self):
        root, env = self._installed()
        for deployment in (None, a.NO_FILE, ONE_USER):
            helper.reset_for_test()
            if deployment is not None:
                helper.use_deployment(deployment)
            with self.subTest(deployment=deployment):
                status, rows, _ = lib_sync.check(root=root, env=env)
                self.assertEqual(status, 'ok')
                self.assertEqual(rows, [('fleet-controller', 'ok', '0.9.0',
                                         '0.9.0')])

    def test_two_users_start_nothing(self):
        root, env = self._installed()
        for deployment in (two_user(), BAD):
            helper.reset_for_test()
            helper.use_deployment(deployment)
            with self.subTest(deployment=deployment.state), \
                    mock.patch.object(lib_sync.subprocess, 'Popen',
                                      side_effect=AssertionError('started')), \
                    mock.patch.object(helper, 'run_helper_group',
                                      side_effect=AssertionError('started')):
                self.assertEqual(lib_sync.check(root=root, env=env),
                                 ('two-user', [], ''))

    def test_two_users_win_over_the_off_switch_and_a_checkout(self):
        helper.use_deployment(two_user())
        self.assertEqual(
            lib_sync.check(root=FLEET, env={'HOME': str(self.tmp),
                                            'TICKET_LIB_SYNC_CHECK': 'off'})[0],
            'two-user')

    def _sup(self):
        state = self.tmp / 'state'
        state.mkdir(exist_ok=True)
        return sup_mod.Supervisor(state_dir=str(state),
                                  pidfile=str(self.tmp / 'test.pid'), port=0)

    def test_the_cycle_starts_and_compares_nothing_with_two_users(self):
        sup = self._sup()
        helper.use_deployment(two_user())
        sup._control_facts = True
        with mock.patch.object(sup_mod._lib_sync_mod, 'check',
                               side_effect=AssertionError('checked')), \
                mock.patch.object(sup_mod._control_facts_flag,
                                  'home_lib_state',
                                  side_effect=AssertionError('compared')):
            self.assertEqual(sup.lib_sync_cycle(), 'two-user')
        self.assertNotIn('home_lib',
                         sup._health_state.get('control_facts') or {})

    def test_the_cycle_checks_as_before_with_one_user(self):
        sup = self._sup()
        with mock.patch.object(sup_mod._lib_sync_mod, 'check',
                               return_value=('ok', [], '')) as check:
            self.assertEqual(sup.lib_sync_cycle(), 'ok')
        check.assert_called_once_with()


class ScriptRootTrustTest(_Base):
    """P7.2: the trust check refuses instead of warns."""

    def setUp(self):
        super().setUp()
        self.root = self.tmp / 'root'
        _plant(self.root, 'root')
        _complete(self.root)
        self.env = {SETTING: str(self.root)}

    def test_one_user_never_refuses(self):
        for deployment in (None, a.NO_FILE, ONE_USER):
            helper.reset_for_test()
            if deployment is not None:
                helper.use_deployment(deployment)
            with self.subTest(deployment=deployment):
                self.assertIsNone(script_root.trust_refusal(self.env))
                # The warning stands (this root is in a temporary folder).
                self.assertIn('a worker could change',
                              script_root.trust_warning(self.env))

    def test_two_users_refuse_a_root_a_worker_could_change(self):
        for deployment in (two_user(), BAD):
            helper.reset_for_test()
            helper.use_deployment(deployment)
            with self.subTest(deployment=deployment.state):
                code, setting, message = script_root.trust_refusal(self.env)
                self.assertEqual(code, 'SCRIPT_ROOT_NOT_TRUSTED')
                self.assertEqual(setting, SETTING)
                self.assertIn('a temporary folder', message)
                self.assertIn('two-user deployment', message)
                self.assertNotIn(str(self.root), message)

    def test_two_users_pass_a_root_no_rule_objects_to(self):
        helper.use_deployment(two_user())
        with mock.patch.object(script_root, 'script_root_trust_problems',
                               return_value=[]):
            self.assertIsNone(script_root.trust_refusal(self.env))

    def test_unset_and_unusable_are_not_this_refusal(self):
        helper.use_deployment(two_user())
        self.assertIsNone(script_root.trust_refusal({}))
        self.assertIsNone(script_root.trust_refusal({SETTING: ''}))
        self.assertIsNone(script_root.trust_refusal(
            {SETTING: str(self.tmp / 'no-such-folder')}))

    def test_a_worker_with_no_user_entry_refuses(self):
        """A user id the user database does not know: the worker's home
        cannot be ruled out, so the root is refused, also one that every
        other rule accepts."""
        helper.use_deployment(two_user())
        with mock.patch.object(helper.pwd, 'getpwuid', side_effect=KeyError):
            with self.assertRaises(LookupError):
                script_root.worker_zones(self.env)
            refusal = script_root.trust_refusal(self.env)
            self.assertEqual(refusal[0], 'SCRIPT_ROOT_NOT_TRUSTED')
            self.assertIn('no home folder in the user database', refusal[2])
            self.assertEqual(
                script_root.script_root_trust_problems(self.root),
                ["the worker's user has no home folder in the user "
                 'database, so the folder cannot be shown to be outside it'])
        # One user: the user database is not asked.
        helper.reset_for_test()
        with mock.patch.object(helper.pwd, 'getpwuid', side_effect=KeyError):
            self.assertIn('a worker could change',
                          script_root.trust_warning(self.env))

    def test_a_check_that_cannot_run_refuses(self):
        helper.use_deployment(two_user())
        with mock.patch.object(script_root, 'script_root_trust_problem',
                               side_effect=RuntimeError('boom')):
            refusal = script_root.trust_refusal(self.env)
        self.assertEqual(refusal[0], 'SCRIPT_ROOT_NOT_TRUSTED')
        self.assertIn('could not run', refusal[2])

    def test_real_rules_with_two_users(self):
        """The rules themselves, with the zones named by hand: a root of
        fleetd's own user with no group or other write passes; a group
        write bit on one file is found."""
        helper.use_deployment(two_user())
        os.chmod(self.root, 0o755)
        for folder, dirs, files in os.walk(self.root):
            for name in dirs:
                os.chmod(os.path.join(folder, name), 0o755)
            for name in files:
                os.chmod(os.path.join(folder, name), 0o644)
        self.assertEqual(script_root.script_root_trust_problems(
            self.root, zones=[], parents_below=self.tmp), [])
        victim = self.root / 'lib' / 'planted.sh'
        victim.write_text('')
        os.chmod(victim, 0o664)
        found = script_root.script_root_trust_problems(
            self.root, zones=[], parents_below=self.tmp)
        self.assertEqual(found, ['lib/planted.sh can be written by its '
                                 'group or by others'])

    def test_a_folder_the_walk_cannot_read_is_a_reason_with_two_users(self):
        if EUID == 0:
            self.skipTest('root reads every folder')
        closed = self.root / 'lib' / 'closed'
        closed.mkdir()
        os.chmod(closed, 0o000)
        self.addCleanup(os.chmod, closed, 0o700)
        one = script_root.script_root_trust_problems(
            self.root, zones=[], parents_below=self.tmp)
        self.assertFalse([t for t in one if 'cannot be read' in t])
        helper.use_deployment(two_user())
        two = script_root.script_root_trust_problems(
            self.root, zones=[], parents_below=self.tmp)
        self.assertIn('lib/closed cannot be read, so nothing in it was '
                      'checked', two)
        self.assertEqual([t for t in two if t not in one],
                         ['lib/closed cannot be read, so nothing in it was '
                          'checked'])

    def test_the_workers_home_is_the_worker_users_not_fleetds(self):
        control_home = self.tmp / 'control-home'
        worker_home = self.tmp / 'worker-home'
        control_home.mkdir()
        worker_home.mkdir()
        env = {'HOME': str(control_home)}
        one = dict(script_root.worker_zones(env))
        self.assertEqual(one["the workers' home folder"], str(control_home))
        helper.use_deployment(two_user())
        with mock.patch.object(helper, 'worker_home',
                               return_value=str(worker_home)):
            two = dict(script_root.worker_zones(env))
            self.assertEqual(two["the workers' home folder"],
                             str(worker_home))
            # A root in control's own home is not "inside the workers'
            # home"; one in the worker's home is.
            inside_control = script_root.script_root_trust_problems(
                control_home / 'root', environ=env,
                zones=script_root.worker_zones(env),
                parents_below=self.tmp)
            self.assertNotIn("it is inside the workers' home folder",
                             inside_control)
            (worker_home / 'root').mkdir()
            inside_worker = script_root.script_root_trust_problems(
                worker_home / 'root', environ=env,
                zones=script_root.worker_zones(env),
                parents_below=self.tmp)
            self.assertIn("it is inside the workers' home folder",
                          inside_worker)
        # A deployment that names no worker (a bad file): no home zone, and
        # never fleetd's own HOME.
        helper.reset_for_test()
        helper.use_deployment(BAD)
        self.assertNotIn("the workers' home folder",
                         dict(script_root.worker_zones(env)))


class StartGateTest(_Base):
    def setUp(self):
        super().setUp()
        self.root = self.tmp / 'root'
        _plant(self.root, 'root')
        _complete(self.root)

    def _gate(self, value):
        err = io.StringIO()
        code = None
        with contextlib.redirect_stderr(err):
            try:
                main_mod.script_root_gate({SETTING: value})
            except SystemExit as exc:
                code = exc.code
        return code, err.getvalue()

    def test_one_user_warns_and_starts(self):
        code, text = self._gate(str(self.root))
        self.assertIsNone(code)
        self.assertTrue(text.startswith('fleetd: warning: '), text)

    def test_two_users_refuse_the_start(self):
        helper.use_deployment(two_user())
        code, text = self._gate(str(self.root))
        self.assertEqual(code, 1)
        self.assertEqual(len(text.splitlines()), 1)
        self.assertIn('SCRIPT_ROOT_NOT_TRUSTED', text)
        self.assertIn('refusing to start', text)
        self.assertNotIn('warning', text)
        self.assertNotIn(str(self.root), text)

    def test_two_users_start_silently_on_a_trusted_root(self):
        helper.use_deployment(two_user())
        with mock.patch.object(script_root, 'script_root_trust_problems',
                               return_value=[]):
            self.assertEqual(self._gate(str(self.root)), (None, ''))

    def test_two_users_and_unset_pass_the_gate(self):
        """Unset is the self-check's item, not a refusal of the start."""
        helper.use_deployment(two_user())
        self.assertEqual(self._gate(''), (None, ''))

    def test_two_users_keep_the_earlier_refusals(self):
        helper.use_deployment(two_user())
        code, text = self._gate(str(self.tmp / 'no-such-folder'))
        self.assertEqual(code, 1)
        self.assertIn(helper.REFUSAL_CODE, text)
        (self.root / script_root.VERSION_FILE).unlink()
        code, text = self._gate(str(self.root))
        self.assertEqual(code, 1)
        self.assertIn(script_root.INCOMPLETE_CODE, text)

    def test_main_reads_the_deployment_before_the_gate(self):
        text = (FLEET / 'fleetd' / '__main__.py').read_text()
        self.assertLess(text.index('    _helper.use_deployment('),
                        text.index('    script_root_gate()\n'))


class EnvCheckRowTest(_Base):
    """`helper.py script-root`, which `fleet-env-check.sh` reads."""

    def setUp(self):
        super().setUp()
        self.root = self.tmp / 'root'
        _plant(self.root, 'root')
        _complete(self.root)
        self.absent = str(self.tmp / 'no-such-deployment.json')
        # Judged with the fixed owner (root): the test's own file is a bad
        # file, and a bad file counts as two users.
        self.bad = str(self.tmp / 'deployment.json')
        Path(self.bad).write_text('{}')

    def _cli(self, args, deployment_file):
        out = io.StringIO()
        with mock.patch.dict(os.environ, {SETTING: str(self.root)}), \
                contextlib.redirect_stdout(out):
            code = helper.main(args, deployment_file=deployment_file)
        helper.reset_for_test()
        return code, out.getvalue()

    def test_no_file_answers_as_before(self):
        self.assertEqual(self._cli(['script-root'], self.absent), (0, ''))
        code, text = self._cli(['script-root-trust'], self.absent)
        self.assertEqual(code, 0)
        self.assertIn('a worker could change', text)

    def test_two_users_make_it_a_refusal_row(self):
        if EUID == 0:
            self.skipTest('as root the scratch file is a trusted file')
        code, text = self._cli(['script-root'], self.bad)
        self.assertEqual(code, 0)
        fields = text.rstrip('\n').split('\t')
        self.assertEqual(fields[:2], ['SCRIPT_ROOT_NOT_TRUSTED', SETTING])
        self.assertEqual(self._cli(['script-root-trust'], self.bad), (0, ''))

    def test_run_as_a_script_it_refuses_too(self):
        """`fleet-env-check.sh` runs `python3 helper.py script-root`: the
        file is then `__main__`, beside a second copy of itself that
        `script_root` imports. The driver only names the scratch
        deployment file, then runs the file the way the env check does."""
        if EUID == 0:
            self.skipTest('as root the scratch file is a trusted file')
        fleetd = FLEET / 'fleetd'
        driver = (
            'import runpy, sys\n'
            'sys.path.insert(0, sys.argv[1])\n'
            'try:\n'
            '    from fleetd import assurance\n'
            'except ImportError:\n'
            '    import assurance\n'
            'assurance.DEPLOYMENT_FILE = sys.argv[2]\n'
            'sys.argv = [sys.argv[1] + "/helper.py", sys.argv[3]]\n'
            'runpy.run_path(sys.argv[0], run_name="__main__")\n')
        env = dict(os.environ)
        env[SETTING] = str(self.root)

        def run(deployment, command, start=None):
            done = subprocess.run(
                [sys.executable, '-c', driver, str(fleetd), deployment,
                 command], capture_output=True, text=True, env=env,
                cwd=start)
            self.assertEqual(done.returncode, 0, done.stderr)
            return done.stdout

        self.assertEqual(run(self.absent, 'script-root'), '')
        self.assertIn('a worker could change',
                      run(self.absent, 'script-root-trust'))
        row = run(self.bad, 'script-root').rstrip('\n').split('\t')
        self.assertEqual(row[:2], ['SCRIPT_ROOT_NOT_TRUSTED', SETTING])
        self.assertEqual(run(self.bad, 'script-root-trust'), '')
        # From any start folder: beside the package (`from fleetd import
        # assurance` then works in the driver and in helper.py alike), in
        # it, and outside the checkout.
        for start in (FLEET, fleetd, self.tmp, Path('/')):
            with self.subTest(start=str(start)):
                row = run(self.bad, 'script-root',
                          start=str(start)).rstrip('\n').split('\t')
                self.assertEqual(row[:2],
                                 ['SCRIPT_ROOT_NOT_TRUSTED', SETTING])
                self.assertEqual(
                    run(self.absent, 'script-root', start=str(start)), '')

    def test_the_default_is_the_fixed_path(self):
        seen = []
        real = a.load

        def load(path, *args, **kwargs):
            seen.append(path)
            return real(str(self.tmp / 'no-such-deployment.json'))

        with mock.patch.object(a, 'load', load):
            self._cli(['script-root'], None)
        self.assertEqual(seen, [a.DEPLOYMENT_FILE])


class SelfCheckItemTest(_Base):
    def setUp(self):
        super().setUp()
        self.root = self.tmp / 'root'
        _plant(self.root, 'root')
        _complete(self.root)

    def _code(self):
        with mock.patch.dict(os.environ, {SETTING: str(self.root)}):
            return sup_mod.Supervisor._self_check_script_root()

    def test_the_item_fails_on_a_root_a_worker_could_change(self):
        helper.use_deployment(two_user())
        self.assertEqual(self._code(), 'SCRIPT_ROOT_NOT_TRUSTED')
        with mock.patch.object(script_root, 'script_root_trust_problems',
                               return_value=[]):
            self.assertEqual(self._code(), '')

    def test_one_user_is_not_judged(self):
        self.assertEqual(self._code(), '')

    def test_the_code_reaches_the_item(self):
        facts = a.Facts(euid=EUID, phase_dispatch=True,
                        worker_env_mode=('allowlist', True),
                        dashboard_auth_off=False, control_token=True,
                        control_dir=True,
                        script_root='SCRIPT_ROOT_NOT_TRUSTED',
                        helper_env='', spawner='', probe='', listen='',
                        worker_dirs='', control_git='')
        items = {i.id: i for i in a.evaluate(
            two_user(dashboard_auth='required'), facts)}
        self.assertFalse(items['script-root'].ok)
        self.assertEqual(items['script-root'].code,
                         'SCRIPT_ROOT_NOT_TRUSTED')
        self.assertIn('SCRIPT_ROOT_NOT_TRUSTED',
                      a.notice_text(items['script-root']))


if __name__ == '__main__':
    unittest.main()
