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
             '_PLUGIN_ROOT_UID="$3"; _PLUGIN_ROOT_TOP="$4"; '
             'plugin_root "$5"')
_TWO_USER_RECORDS = ('source "$1"; _PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; '
                     '_PLUGIN_ROOT_UID="$3"; _PLUGIN_ROOT_TOP="$4"; '
                     'plugin_root_records')
_REFUSED_WORKER = 'does not belong to this user or to root'
_REFUSED_CONTROL = ('it or a folder above it is a link, belongs to another '
                    'user, or has a write bit for its group or for others '
                    '(chmod g-w,o-w)')


class _Mode:
    """Who asks: the deployment file, the user id, and the folder the walk
    starts at."""

    def __init__(self, label, deployment, uid=None, top='/'):
        self.label, self.deployment = label, deployment
        self.uid, self.top = uid, top

    def kwargs(self):
        return dict(deployment_file=self.deployment, uid=self.uid,
                    top=self.top)

    def argv(self):
        return [self.deployment,
                '' if self.uid is None else str(self.uid), self.top]


class TwoUserParityTest(unittest.TestCase):
    """Two Linux users (two-user-split P7): on a host with a deployment
    file, steps 2 and 3 use a file under one of two rules. The worker (the
    user the file names) reads a file that belongs to its own user or to
    root. Control (every other process) uses a file only when nobody but
    itself and root can change it or put something else in its place. The
    deployment file's path, the user id and the folder the walk starts at
    are arguments on both sides (shell variables set after
    sourcing, keyword arguments in Python), so no case needs root or reads
    /etc."""

    # Resolved by step 2 or 3 from files under the case's HOME.
    FROM_HOME = ('one-record', 'two-scopes', 'downgrade', 'dev-root',
                 'dev-root-sibling', 'planner-pointer', 'override-file',
                 'trailing-slash')
    # Resolved by step 1, the caller's own tree.
    OWN_TREE = ('own-tree', 'own-tree-sibling')

    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.mkdtemp(prefix='fleetd-plugin-root-2u-')
        tmp = Path(cls._tmp)
        # Control's rule refuses a write bit for the group: the cases are
        # built with umask 022, whatever the caller's.
        before = os.umask(0o022)
        cls.addClassCleanup(os.umask, before)
        cls.cases = {name: _Case(name, cls._tmp) for name in _cases()}
        me = os.geteuid()
        cls.other = me + 4242
        cls.absent = str(tmp / 'no-such-deployment.json')
        control = str(tmp / 'deployment.json')
        Path(control).write_text(
            '{"version": 1, "two_user": true,\n "worker_uid"\t: %d}\n'
            % (me + 1))
        empty = str(tmp / 'deployment-empty.json')
        Path(empty).write_text('')
        worker = str(tmp / 'deployment-worker.json')
        Path(worker).write_text('{"two_user": true, "worker_uid": %d}' % me)
        worker_other = str(tmp / 'deployment-worker-other.json')
        Path(worker_other).write_text(
            '{"worker_uid":%d}' % cls.other)
        dangling = str(tmp / 'dangling.json')
        os.symlink(str(tmp / 'nowhere'), dangling)
        top = cls._tmp
        cls.no_file = _Mode('no file, other user', cls.absent, cls.other)
        cls.control = _Mode('control, own files', control, top=top)
        cls.control_empty = _Mode('control (empty file), own files', empty,
                                  top=top)
        cls.control_other = _Mode('control, other user', control, cls.other,
                                  top=top)
        cls.control_root = _Mode('control, walked from /', control)
        cls.control_dangling = _Mode('control (dangling file), other user',
                                     dangling, cls.other, top=top)
        cls.worker = _Mode('worker, own files', worker, top=top)
        cls.worker_root = _Mode('worker, walked from /', worker)
        cls.worker_other = _Mode('worker, other user', worker_other,
                                 cls.other, top=top)
        cls.modes = (cls.no_file, cls.control, cls.control_empty,
                     cls.control_other, cls.control_root,
                     cls.control_dangling, cls.worker, cls.worker_root,
                     cls.worker_other)
        # What a worker can do to files that stay control's own or root's:
        # a link in a folder it may write, and a folder it may rename in.
        cls.changed = {}
        for name, case, change in (
                ('link-plugins', 'one-record', cls._link_plugins),
                ('link-claude', 'one-record', cls._link_claude),
                ('link-home', 'one-record', cls._link_home),
                ('link-skills-lib', 'dev-root', cls._link_skills_lib),
                ('group-claude', 'one-record',
                 cls._write('home/.claude', 0o020)),
                ('group-record', 'one-record', cls._write(
                    'home/.claude/plugins/installed_plugins.json', 0o020)),
                ('group-above-answer', 'one-record', cls._write(
                    'home/.claude/plugins/cache/test-marketplace', 0o020)),
                ('write-home', 'one-record', cls._write('home')),
                ('write-claude', 'one-record', cls._write('home/.claude')),
                ('write-plugins', 'one-record',
                 cls._write('home/.claude/plugins')),
                ('write-skills-lib', 'dev-root',
                 cls._write('home/.claude/skills/lib')),
                ('write-record', 'one-record', cls._write(
                    'home/.claude/plugins/installed_plugins.json')),
                ('write-pointer', 'dev-root', cls._write(
                    'home/.claude/skills/lib/.plugin-root')),
                ('write-above-answer', 'one-record', cls._write(
                    'home/.claude/plugins/cache/test-marketplace')),
                ('write-above-dev', 'dev-root', cls._write('dev')),
                ('write-above-planner', 'planner-pointer',
                 cls._write('dev')),
                ('link-manifest', 'one-record', cls._link_manifest),
                ('link-answer', 'one-record', cls._link_answer)):
            folder = tmp / ('changed-' + name)
            folder.mkdir()
            built = _Case(case, str(folder))
            change(built)
            cls.changed[name] = built

    @staticmethod
    def _link_plugins(case):
        plugins = case.dir / 'home' / '.claude' / 'plugins'
        plugins.rename(case.dir / 'elsewhere')
        os.symlink(str(case.dir / 'elsewhere'), str(plugins))

    @staticmethod
    def _link_claude(case):
        claude = case.dir / 'home' / '.claude'
        claude.rename(case.dir / 'home' / '.claude-real')
        os.symlink('.claude-real', str(claude))

    @staticmethod
    def _link_home(case):
        (case.dir / 'home').rename(case.dir / 'home-real')
        os.symlink('home-real', str(case.dir / 'home'))

    @staticmethod
    def _link_skills_lib(case):
        lib = case.dir / 'home' / '.claude' / 'skills' / 'lib'
        lib.rename(lib.parent / 'lib-real')
        os.symlink('lib-real', str(lib))

    @staticmethod
    def _write(rel, bit=0o002):
        def change(case):
            path = case.dir / rel
            path.chmod(path.stat().st_mode | bit)
        return change

    @staticmethod
    def _link_manifest(case):
        manifest = Path(case.fields['EXPECT']) / '.claude-plugin' / 'plugin.json'
        manifest.rename(manifest.parent / 'real.json')
        os.symlink('real.json', str(manifest))

    @staticmethod
    def _link_answer(case):
        answer = Path(case.fields['EXPECT'])
        answer.rename(answer.parent / (answer.name + '-real'))
        os.symlink(answer.name + '-real', str(answer))

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls._tmp, ignore_errors=True)

    def _python(self, case, mode, text=False):
        err = io.StringIO()
        got = plugin_root.plugin_root(
            case.fields['PLUGIN'], home=str(case.dir / 'home'),
            cwd=case.fields['CWD'], env=case.env(),
            sleep=lambda _secs: None, stderr=err, **mode.kwargs())
        if text:
            return got or '', err.getvalue()
        return (got or '', 0 if got else 1,
                len(err.getvalue().splitlines()))

    def _bash(self, script, case, mode):
        return case.run(['bash', '-c', _TWO_USER, '_', str(script)]
                        + mode.argv() + [case.fields['PLUGIN']])

    def _want(self, case):
        return (case.fields['EXPECT'], int(case.fields['RC']),
                int(case.fields['STDERR']))

    def test_the_named_cases_exist(self):
        for name in self.FROM_HOME + self.OWN_TREE:
            self.assertIn(name, self.cases)
            self.assertTrue(self.cases[name].fields['EXPECT'], name)

    def test_bash_and_python_agree_in_every_mode(self):
        every = dict(self.cases)
        every.update(self.changed)
        for name, case in every.items():
            for mode in self.modes:
                want = self._python(case, mode)
                for script in BASH_COPIES:
                    with self.subTest(case=name, mode=mode.label,
                                      side=str(script.relative_to(REPO))):
                        self.assertEqual(self._bash(script, case, mode), want)

    def test_no_file_and_own_files_change_nothing(self):
        for name, case in self.cases.items():
            for mode in (self.no_file, self.control, self.control_empty,
                         self.worker, self.worker_root):
                with self.subTest(case=name, mode=mode.label):
                    self.assertEqual(self._python(case, mode),
                                     self._want(case))

    def test_another_users_record_or_pointer_gives_no_folder(self):
        for name in self.FROM_HOME:
            case = self.cases[name]
            for mode, said in ((self.control_other, _REFUSED_CONTROL),
                               (self.control_dangling, _REFUSED_CONTROL),
                               (self.worker_other, _REFUSED_WORKER)):
                with self.subTest(case=name, mode=mode.label):
                    got, err = self._python(case, mode, text=True)
                    self.assertEqual(got, '')
                    self.assertIn(said, err)
                    self.assertIn('two-user deployment', err)

    def _role_bash(self, deployment, uid):
        done = subprocess.run(
            ['bash', '-c', 'source "$1"; '
             '_PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; _PLUGIN_ROOT_UID="$3"; '
             '_plugin_root_role; printf %s "$_PLUGIN_ROOT_ROLE"', '_',
             str(BASH_COPIES[0]), deployment,
             '' if uid is None else str(uid)],
            capture_output=True, text=True)
        return done.stdout

    def test_who_is_the_worker(self):
        """The file's one "worker_uid", against the caller's id."""
        for mode, role in ((self.no_file, 'none'), (self.control, 'control'),
                           (self.control_empty, 'control'),
                           (self.control_dangling, 'control'),
                           (self.worker, 'worker'),
                           (self.worker_other, 'worker')):
            with self.subTest(mode=mode.label):
                self.assertEqual(plugin_root._Trust(
                    mode.deployment, mode.uid).role, role)
                self.assertEqual(
                    self._role_bash(mode.deployment, mode.uid), role)

    def test_a_file_the_worker_cannot_be_read_from_gives_controls_rule(self):
        """The name not exactly once, a value that is no plain whole number,
        a NUL byte: both sides answer `control`, for the very user the file
        seems to name."""
        me = str(os.geteuid()).encode()
        odd = Path(self._tmp) / 'deployment-odd.json'
        cases = (
            (b'{"worker_uid": %s, "worker_uid": 7}', 'control'),
            (b'{"worker_uid": 7, "worker_uid": %s}', 'control'),
            (b'{"note": "worker_uid", "worker_uid": %s}', 'control'),
            (b'{"worker_uid": "%s"}', 'control'),
            (b'{"worker_uid": %s.5}', 'control'),
            (b'{"worker_uid": %se0}', 'control'),
            (b'{"worker_uid": 0%s}', 'control'),
            (b'{"worker_uid": -%s}', 'control'),
            (b'{"worker_uid": %s', 'control'),
            (b'{"worker_uid": %s, "x": "\0"}', 'control'),
            (b'\0{"worker_uid": %s}', 'control'),
            (b'{"worker_uid" %s}', 'control'),
            (b'{"WORKER_UID": %s}', 'control'),
            (b'', 'control'),
            (b'{\n"worker_uid"\t:\r\n %s\n}', 'worker'),
            (b'{"worker_uid":%s,"control_uid":1}', 'worker'),
            (b'{"control_uid":1,"worker_uid": %s }', 'worker'),
        )
        for text, role in cases:
            with self.subTest(text=text):
                odd.write_bytes(text.replace(b'%s', me))
                self.assertEqual(plugin_root._Trust(str(odd)).role, role)
                self.assertEqual(self._role_bash(str(odd), None), role)

    def test_control_takes_nothing_through_a_link_or_a_shared_folder(self):
        """Every changed case: the files are still the caller's own, so the
        worker's rule and a host with no deployment file answer as before.
        Control never answers with the folder the changed path leads to: it
        gives nothing, or (a refused pointer beside a good record) the
        record's folder, and one line names what it refused."""
        for name, case in self.changed.items():
            with self.subTest(case=name):
                for mode in (self.no_file, self.worker):
                    self.assertEqual(self._python(case, mode),
                                     self._want(case), mode.label)
                got, err = self._python(case, self.control, text=True)
                self.assertIn(_REFUSED_CONTROL, err)
                self.assertNotEqual(got, case.fields['EXPECT'])
                if got:
                    self.assertTrue(got.startswith(
                        str(case.dir / 'home/.claude/plugins/cache/')), got)

    def test_the_record_by_mode(self):
        """0660 is refused for control, also when the group is its own (with
        an access control list that bit is the list's mask); 0640, 0600 and
        0644 are read. The worker reads its own record with any mode."""
        case = _Case('one-record', tempfile.mkdtemp(dir=self._tmp))
        record = case.dir / 'home/.claude/plugins/installed_plugins.json'
        for mode, read in ((0o660, False), (0o620, False), (0o606, False),
                           (0o640, True), (0o600, True), (0o644, True)):
            with self.subTest(mode=oct(mode)):
                record.chmod(mode)
                want = self._want(case) if read else ('', 1, 1)
                self.assertEqual(self._python(case, self.control), want)
                for script in BASH_COPIES:
                    self.assertEqual(
                        self._bash(script, case, self.control), want)
                self.assertEqual(self._python(case, self.worker),
                                 self._want(case))

    def test_the_callers_own_tree_still_answers(self):
        for name in self.OWN_TREE:
            case = self.cases[name]
            for mode in (self.control_other, self.worker_other,
                         self.control_root):
                with self.subTest(case=name, mode=mode.label):
                    self.assertEqual(self._python(case, mode),
                                     (case.fields['EXPECT'], 0, 0))

    def test_an_answer_folder_of_another_user_is_refused(self):
        """A record of the caller's own that names another user's folder
        cannot be built without root, so the rule for the answer is shown
        through `_Trust.answer` directly."""
        answer = self.cases['one-record'].fields['EXPECT']
        err = io.StringIO()

        def trust(mode):
            return plugin_root._Trust(mode.deployment, mode.uid, err,
                                      mode.top)

        for mode in (self.control_other, self.worker_other):
            self.assertFalse(trust(mode).answer(answer), mode.label)
        for mode in (self.control, self.worker, self.no_file):
            self.assertTrue(trust(mode).answer(answer), mode.label)

    def test_a_root_owned_file_passes_for_any_user(self):
        """The worker's rule on a root-owned path, and control's on a
        root-owned file below folders only root can change."""
        for path in ('/etc/passwd', '/etc/hostname', '/usr/bin/env'):
            try:
                chain = [os.lstat(p) for p in
                         (path, os.path.dirname(path), '/usr', '/etc', '/')]
            except OSError:
                continue
            if any(st.st_uid != 0 or st.st_mode & 0o022 for st in chain) \
                    or os.path.islink(path):
                continue
            err = io.StringIO()
            self.assertTrue(plugin_root._Trust(
                self.worker_other.deployment, self.other, err).ok(path))
            self.assertTrue(plugin_root._Trust(
                self.control.deployment, self.other, err).fixed(path))
            for function, deployment in (
                    ('_plugin_root_trusted', self.worker_other.deployment),
                    ('_plugin_root_fixed', self.control.deployment)):
                done = subprocess.run(
                    ['bash', '-c', 'source "$1"; '
                     '_PLUGIN_ROOT_DEPLOYMENT_FILE="$2"; '
                     '_PLUGIN_ROOT_UID="$3"; "$4" "$5"', '_',
                     str(BASH_COPIES[0]), deployment, str(self.other),
                     function, path],
                    capture_output=True, text=True)
                self.assertEqual((done.returncode, done.stderr), (0, ''),
                                 function)
            return
        self.skipTest('no root-owned path on this host')

    def test_the_words_of_stat_are_not_compared(self):
        """A locale that translates `stat`'s words changes no answer: the
        owner, group and raw mode are read as numbers."""
        text = BASH_COPIES[0].read_text()
        self.assertIn("LC_ALL=C stat -c '%u %f'", text)
        self.assertNotIn('%F', text)

    def test_records_follows_the_rule_on_both_sides(self):
        case = self.cases['two-scopes']
        kwargs = dict(home=str(case.dir / 'home'), cwd=case.fields['CWD'],
                      stderr=io.StringIO())
        full = {'ticket-auto-pipeline': ('0.9.4', case.fields['EXPECT'])}
        for mode in (self.control_other, self.worker_other):
            self.assertIsNone(plugin_root.records(**mode.kwargs(), **kwargs))
            done = case.run(['bash', '-c', _TWO_USER_RECORDS, '_',
                             str(BASH_COPIES[0])] + mode.argv())
            self.assertEqual(done[:2], ('', 1))
        for mode in (self.control, self.worker, self.no_file):
            self.assertEqual(
                plugin_root.records(**mode.kwargs(), **kwargs), full)
        linked = self.changed['link-plugins']
        kwargs['home'] = str(linked.dir / 'home')
        self.assertIsNone(
            plugin_root.records(**self.control.kwargs(), **kwargs))
        self.assertIsNotNone(
            plugin_root.records(**self.worker.kwargs(), **kwargs))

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
