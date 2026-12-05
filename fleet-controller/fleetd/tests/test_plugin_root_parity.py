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


if __name__ == '__main__':
    unittest.main()
