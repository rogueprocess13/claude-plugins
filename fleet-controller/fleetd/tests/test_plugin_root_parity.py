"""
Parity of the two plugin_root resolvers (installed-root-resolution, B1.2):
`lib/plugin-root.sh` (bash) and `fleetd/plugin_root.py` (Python) must give the
same folder and the same return code on every shared case.

The cases are built by ticket-auto-pipeline's
`lib/tests/plugin-root-fixture.sh`, the same script the bash test
(`test-plugin-root.sh`) uses: no record, one record, two scopes, downgrade, a
record naming a folder that is gone, development root, unrecorded newer
folder, key substring, unknown format, torn record, project scope, a checkout
on a host with an install, an installed caller, a fleet worker.

Every case uses a temp HOME. No case reads or writes the real ~/.claude.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_plugin_root_parity.py -v
"""

import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import plugin_root  # noqa: E402

FLEET = Path(__file__).resolve().parents[2]
REPO = FLEET.parent
FIXTURE = REPO / 'ticket-auto-pipeline' / 'lib' / 'tests' / 'plugin-root-fixture.sh'
BASH_COPIES = [
    REPO / 'ticket-auto-pipeline' / 'lib' / 'plugin-root.sh',
    FLEET / 'lib' / 'plugin-root.sh',
]
PY = FLEET / 'fleetd' / 'plugin_root.py'


def _cases():
    out = subprocess.run(['bash', str(FIXTURE), 'list'], capture_output=True,
                         text=True, check=True)
    return [line for line in out.stdout.splitlines() if line]


class _Case:
    def __init__(self, name, tmp):
        self.dir = Path(tmp) / name
        self.dir.mkdir()
        subprocess.run(['bash', str(FIXTURE), 'build', name, str(self.dir)],
                       check=True)
        self.fields = {}
        for line in (self.dir / 'case.env').read_text().splitlines():
            key, _, value = line.partition('=')
            self.fields[key] = value

    def env(self):
        env = {k: v for k, v in os.environ.items()
               if k not in ('FLEET_WORKER_PID', 'FLEET_GENERATION',
                            'PLUGIN_ROOT_FILE', 'PLUGIN_ROOT_SELF', 'PWD')}
        env['HOME'] = str(self.dir / 'home')
        env['PLUGIN_ROOT_SELF'] = self.fields['SELF']
        env['PWD'] = self.fields['CWD']
        if self.fields['FILE']:
            env['PLUGIN_ROOT_FILE'] = self.fields['FILE']
        if self.fields['WORKER'] == '1':
            env['FLEET_GENERATION'] = '3'
        return env

    def run(self, argv):
        done = subprocess.run(argv, capture_output=True, text=True,
                              env=self.env(), cwd=self.fields['CWD'])
        return (done.stdout.strip(), done.returncode,
                len([ln for ln in done.stderr.splitlines() if ln]))


class PluginRootParityTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.mkdtemp(prefix='fleetd-plugin-root-')
        cls.cases = {name: _Case(name, cls._tmp) for name in _cases()}

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls._tmp, ignore_errors=True)

    def test_the_fixture_has_the_cases_the_design_names(self):
        for name in ('no-record', 'one-record', 'two-scopes', 'missing-folder',
                     'dev-root', 'unrecorded-newer', 'key-substring',
                     'unknown-format'):
            self.assertIn(name, self.cases)

    def test_bash_and_python_agree_on_every_case(self):
        for name, case in self.cases.items():
            want = (case.fields['EXPECT'], int(case.fields['RC']),
                    int(case.fields['STDERR']))
            plugin = case.fields['PLUGIN']
            with self.subTest(case=name, side='python'):
                self.assertEqual(
                    case.run([sys.executable, str(PY), plugin]), want)
            for script in BASH_COPIES:
                with self.subTest(case=name, side=str(script.relative_to(REPO))):
                    self.assertEqual(case.run(['bash', str(script), plugin]), want)

    def test_the_function_gives_the_cli_answer(self):
        """plugin_root() called in-process, with home, cwd and env passed."""
        for name, case in self.cases.items():
            with self.subTest(case=name):
                err = io.StringIO()
                got = plugin_root.plugin_root(
                    case.fields['PLUGIN'], home=str(case.dir / 'home'),
                    cwd=case.fields['CWD'], env=case.env(),
                    sleep=lambda _secs: None, stderr=err)
                self.assertEqual(got or '', case.fields['EXPECT'])
                self.assertEqual(len(err.getvalue().splitlines()),
                                 int(case.fields['STDERR']))

    def test_a_torn_record_is_read_three_times(self):
        case = self.cases['torn-record']
        pauses = []
        got = plugin_root.records(home=str(case.dir / 'home'),
                                  cwd=case.fields['CWD'], sleep=pauses.append)
        self.assertIsNone(got)
        self.assertEqual(len(pauses), 2)

    def test_records_gives_version_and_folder(self):
        case = self.cases['two-scopes']
        got = plugin_root.records(home=str(case.dir / 'home'),
                                  cwd=case.fields['CWD'])
        self.assertEqual(got, {'ticket-auto-pipeline':
                               ('0.9.4', case.fields['EXPECT'])})
        done = subprocess.run(['bash', str(BASH_COPIES[0]), 'records'],
                              capture_output=True, text=True, env=case.env(),
                              cwd=case.fields['CWD'])
        self.assertEqual(done.stdout.strip(),
                         'ticket-auto-pipeline\t0.9.4\t' + case.fields['EXPECT'])

    def test_plugin_file(self):
        case = self.cases['one-record']
        kwargs = dict(home=str(case.dir / 'home'), cwd=case.fields['CWD'],
                      env=case.env())
        self.assertEqual(
            plugin_root.plugin_file('ticket-auto-pipeline',
                                    '.claude-plugin/plugin.json', **kwargs),
            case.fields['EXPECT'] + '/.claude-plugin/plugin.json')
        self.assertIsNone(plugin_root.plugin_file(
            'ticket-auto-pipeline', 'lib/no-such-file.sh', **kwargs))

    def test_usage_errors_exit_2_on_both_sides(self):
        case = self.cases['one-record']
        for argv in ([], ['Bad/Name']):
            with self.subTest(argv=argv):
                self.assertEqual(
                    case.run([sys.executable, str(PY)] + argv)[:2], ('', 2))
                self.assertEqual(
                    case.run(['bash', str(BASH_COPIES[0])] + argv)[:2], ('', 2))

    def test_fleetd_from_this_checkout_resolves_the_checkout(self):
        """No override: a checkout on a host with an install runs its own code."""
        case = self.cases['one-record']
        env = case.env()
        env.pop('PLUGIN_ROOT_SELF')
        self.assertEqual(
            plugin_root.plugin_root('ticket-auto-pipeline',
                                    home=str(case.dir / 'home'), env=env),
            str(REPO / 'ticket-auto-pipeline'))
        self.assertEqual(
            plugin_root.plugin_root('fleet-controller',
                                    home=str(case.dir / 'home'), env=env),
            str(FLEET))


_TWO_USER = ('source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; '
             '_PLUGIN_ROOT_UID="$3"; plugin_root "$4"')
_TWO_USER_RECORDS = ('source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; '
                     '_PLUGIN_ROOT_UID="$3"; plugin_root_records')


class TwoUserParityTest(unittest.TestCase):
    """Two Linux users (two-user-split P7): on a host with a deployment
    file, steps 2 and 3 use a file only when it belongs to the caller's own
    user or to root. The deployment file's path and the user id are
    arguments on both sides (shell variables set after sourcing, keyword
    arguments in Python), so no case needs root or reads /etc."""

    # Resolved by step 2 or 3 from files under the case's HOME.
    FROM_HOME = ('one-record', 'two-scopes', 'downgrade', 'dev-root',
                 'dev-root-sibling', 'planner-pointer', 'override-file',
                 'trailing-slash')
    # Resolved by step 1, the caller's own tree.
    OWN_TREE = ('own-tree', 'own-tree-sibling')

    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.mkdtemp(prefix='fleetd-plugin-root-2u-')
        cls.cases = {name: _Case(name, cls._tmp) for name in _cases()}
        cls.present = str(Path(cls._tmp) / 'deployment.json')
        Path(cls.present).write_text('')
        cls.dangling = str(Path(cls._tmp) / 'dangling.json')
        os.symlink(str(Path(cls._tmp) / 'nowhere'), cls.dangling)
        cls.absent = str(Path(cls._tmp) / 'no-such-deployment.json')
        cls.other = os.geteuid() + 4242

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls._tmp, ignore_errors=True)

    def _python(self, case, deployment, uid):
        err = io.StringIO()
        got = plugin_root.plugin_root(
            case.fields['PLUGIN'], home=str(case.dir / 'home'),
            cwd=case.fields['CWD'], env=case.env(),
            sleep=lambda _secs: None, stderr=err,
            deployment_file=deployment, uid=uid)
        return (got or '', 0 if got else 1,
                len(err.getvalue().splitlines()))

    def _bash(self, script, case, deployment, uid):
        return case.run(['bash', '-c', _TWO_USER, '_', str(script),
                         deployment, '' if uid is None else str(uid),
                         case.fields['PLUGIN']])

    def _modes(self):
        return (('no file, other user', self.absent, self.other),
                ('file, own user', self.present, None),
                ('file, other user', self.present, self.other),
                ('dangling file, other user', self.dangling, self.other))

    def test_the_named_cases_exist(self):
        for name in self.FROM_HOME + self.OWN_TREE:
            self.assertIn(name, self.cases)
            self.assertTrue(self.cases[name].fields['EXPECT'], name)

    def test_bash_and_python_agree_in_every_mode(self):
        for name, case in self.cases.items():
            for label, deployment, uid in self._modes():
                want = self._python(case, deployment, uid)
                for script in BASH_COPIES:
                    with self.subTest(case=name, mode=label,
                                      side=str(script.relative_to(REPO))):
                        self.assertEqual(
                            self._bash(script, case, deployment, uid), want)

    def test_no_file_and_own_files_change_nothing(self):
        for name, case in self.cases.items():
            want = (case.fields['EXPECT'], int(case.fields['RC']),
                    int(case.fields['STDERR']))
            for deployment, uid in ((self.absent, self.other),
                                    (self.present, None)):
                with self.subTest(case=name, deployment=deployment):
                    self.assertEqual(self._python(case, deployment, uid), want)

    def test_another_users_record_or_pointer_gives_no_folder(self):
        for name in self.FROM_HOME:
            case = self.cases[name]
            for deployment in (self.present, self.dangling):
                with self.subTest(case=name, deployment=deployment):
                    got, code, lines = self._python(case, deployment,
                                                    self.other)
                    self.assertEqual((got, code), ('', 1))
                    self.assertGreaterEqual(lines, 1)

    def test_the_refusal_names_the_file(self):
        case = self.cases['one-record']
        err = io.StringIO()
        self.assertIsNone(plugin_root.plugin_root(
            case.fields['PLUGIN'], home=str(case.dir / 'home'),
            cwd=case.fields['CWD'], env=case.env(), stderr=err,
            deployment_file=self.present, uid=self.other))
        self.assertIn('does not belong to this user or to root',
                      err.getvalue())
        self.assertIn('two-user deployment', err.getvalue())

    def test_the_callers_own_tree_still_answers(self):
        for name in self.OWN_TREE:
            case = self.cases[name]
            with self.subTest(case=name):
                self.assertEqual(
                    self._python(case, self.present, self.other),
                    (case.fields['EXPECT'], 0, 0))

    def test_an_answer_folder_of_another_user_is_refused(self):
        """A record of the caller's own that names another user's folder
        cannot be built without root, so the rule for the answer is shown
        through `_Trust.answer` directly."""
        case = self.cases['one-record']
        err = io.StringIO()
        trust = plugin_root._Trust(self.present, self.other, err)
        self.assertFalse(trust.answer(case.fields['EXPECT']))
        self.assertTrue(plugin_root._Trust(self.present, None, err).answer(
            case.fields['EXPECT']))
        self.assertTrue(plugin_root._Trust(self.absent, self.other, err).answer(
            case.fields['EXPECT']))

    def test_a_root_owned_file_passes_for_any_user(self):
        for path in ('/etc/passwd', '/etc/hostname', '/usr'):
            try:
                if os.stat(path).st_uid != 0:
                    continue
            except OSError:
                continue
            err = io.StringIO()
            self.assertTrue(plugin_root._Trust(self.present, self.other,
                                               err).ok(path))
            done = subprocess.run(
                ['bash', '-c', 'source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; '
                 '_PLUGIN_ROOT_UID="$3"; _plugin_root_trusted "$4"', '_',
                 str(BASH_COPIES[0]), self.present, str(self.other), path],
                capture_output=True, text=True)
            self.assertEqual((done.returncode, done.stderr), (0, ''))
            return
        self.skipTest('no root-owned path on this host')

    def test_records_follows_the_rule_on_both_sides(self):
        case = self.cases['two-scopes']
        kwargs = dict(home=str(case.dir / 'home'), cwd=case.fields['CWD'],
                      stderr=io.StringIO())
        self.assertIsNone(plugin_root.records(
            deployment_file=self.present, uid=self.other, **kwargs))
        self.assertEqual(
            plugin_root.records(deployment_file=self.present, **kwargs),
            {'ticket-auto-pipeline': ('0.9.4', case.fields['EXPECT'])})
        self.assertEqual(
            plugin_root.records(deployment_file=self.absent, uid=self.other,
                                **kwargs),
            {'ticket-auto-pipeline': ('0.9.4', case.fields['EXPECT'])})
        done = case.run(['bash', '-c', _TWO_USER_RECORDS, '_',
                         str(BASH_COPIES[0]), self.present, str(self.other)])
        self.assertEqual(done[:2], ('', 1))

    def test_neither_side_reads_the_path_or_the_user_from_the_environment(self):
        text = BASH_COPIES[0].read_text()
        self.assertIn('\n_PLUGIN_ROOT_DEPLOYMENT_FILE='
                      '"/etc/fleet-controller/deployment.json"\n', text)
        self.assertIn('\n_PLUGIN_ROOT_UID=""\n', text)
        self.assertEqual(plugin_root.DEPLOYMENT_FILE,
                         '/etc/fleet-controller/deployment.json')
        source = PY.read_text()
        self.assertNotIn("environ.get('DEPLOYMENT", source)
        from fleetd import assurance
        self.assertEqual(plugin_root.DEPLOYMENT_FILE,
                         assurance.DEPLOYMENT_FILE)


if __name__ == '__main__':
    unittest.main()
