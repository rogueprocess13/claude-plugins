"""The deployment file and the self-check items (two-user-split P1,
fleetd/assurance.py).

Hermetic: every file is a scratch file, judged with the test's own uid as
the owner and the scratch folder as the top of the walk (`load(path,
owner_uid=..., top=...)`), so a deployment file on the host is never read.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import assurance as a  # noqa: E402

UID = os.getuid()
EUID = os.geteuid()


def good(**over):
    data = {'version': 1, 'two_user': True, 'managed': False,
            'worker_uid': EUID + 1, 'control_uid': EUID,
            'dashboard_auth': 'required'}
    data.update(over)
    return data


def passing_facts(**over):
    facts = dict(euid=EUID, phase_dispatch=True,
                 worker_env_mode=('allowlist', True),
                 dashboard_auth_off=False, control_token=True,
                 control_dir=True, script_root='', spawner='', probe='',
                 helper_env='', listen='', worker_dirs='', control_git='')
    facts.update(over)
    return a.Facts(**facts)


class _Files(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='fleetd-assurance-'))
        os.chmod(self.root, 0o755)
        self.etc = self.root / 'etc' / 'fleet-controller'
        self.etc.mkdir(parents=True)
        os.chmod(self.root / 'etc', 0o755)
        os.chmod(self.etc, 0o755)
        self.path = self.etc / 'deployment.json'

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def write(self, data, mode=0o644):
        text = data if isinstance(data, str) else json.dumps(data)
        self.path.write_text(text)
        os.chmod(self.path, mode)

    def load(self, owner=UID):
        return a.load(self.path, owner_uid=owner, top=self.root)


GOOD = json.dumps(good())
LISTS = {
    'worker_gids': [5, 6], 'workspace_gid': 7, 'spawner_socket': '/run/s',
    'probe': '/opt/p', 'control_path': ['/a b', '/usr/bin'],
    'control_paths': ['/etc/x'], 'secret_paths': [], 'sockets': ['/run/y'],
    'control_ports': [1, 65535], 'capture_dir': '/var/c'}
ONE_USER = json.dumps({'version': 1, 'two_user': False, 'managed': False})

#: name -> (text, mode, what both rules say: None for "not managed", else
#: strict). The first nine are the ones where the two once differed.
FILES = {
    'no managed key': (GOOD.replace('"managed": false, ', ''), 0o644, 1),
    'cut off': ('{"version": 1, "two_user": true, "managed": false, '
                '"worker_uid"', 0o644, 1),
    'not json': ('"managed": false', 0o644, 1),
    'no closing brace': (GOOD[:-1], 0o644, 1),
    'unknown key': (json.dumps(good(managd=True)), 0o644, 1),
    'wrong version': (json.dumps(good(version=2)), 0o644, 1),
    'no worker uid': (GOOD.replace('worker_uid', 'workspace_gid'), 0o644, 1),
    'escaped key': (GOOD[:-1] + ', "\\u006danaged": true}', 0o644, 1),
    'parent others can write': (GOOD, 0o644, 1),

    'two users': (GOOD, 0o644, None),
    'one user': (ONE_USER, 0o644, None),
    'every key': (json.dumps(good(**LISTS)), 0o644, None),
    'spaces': (json.dumps(good(**LISTS), indent=4) + '\n\t ', 0o600, None),
    'the last of two counts': (
        ONE_USER.replace('{', '{"managed": true, '), 0o644, None),
    'managed': (json.dumps(good(managed=True)), 0o644, 1),
    'managed last': (ONE_USER[:-1] + ', "managed": true}', 0o644, 1),
    'managed, one user': (
        json.dumps(good(managed=True, two_user=False)), 0o644, 1),
    'only managed': ('{"managed": false}', 0o644, 1),
    'empty': ('', 0o644, 1),
    'a list': ('[]', 0o644, 1),
    'two values': (ONE_USER + ONE_USER, 0o644, 1),
    'trailing comma': (ONE_USER[:-1] + ',}', 0o644, 1),
    'managed is a word': (
        ONE_USER.replace('"managed": false', '"managed": "false"'),
        0o644, 1),
    'managed is 0': (
        ONE_USER.replace('"managed": false', '"managed": 0'), 0o644, 1),
    'version 1.0': (ONE_USER.replace('1', '1.0'), 0o644, 1),
    'version 01': (ONE_USER.replace('1', '01'), 0o644, 1),
    'version 1e0': (ONE_USER.replace('1', '1e0'), 0o644, 1),
    'uid too large': (json.dumps(good(worker_uid=2 ** 31 + 1)), 0o644, 1),
    'uid negative': (json.dumps(good(worker_uid=-1)), 0o644, 1),
    'uid NaN': (json.dumps(good(worker_uid=float('nan'))), 0o644, 1),
    'uid a word': (json.dumps(good(worker_uid='7')), 0o644, 1),
    'a null': (json.dumps(good(probe=None)), 0o644, 1),
    'a relative path': (json.dumps(good(probe='x')), 0o644, 1),
    'a path with a NUL': (json.dumps(good(probe='/x\0')), 0o644, 1),
    'a raw line end': (
        ONE_USER[:-1] + ', "probe": "/x\n"}', 0o644, 1),
    'a colon in a PATH entry': (
        json.dumps(good(control_path=['/a:b'])), 0o644, 1),
    'a port 0': (json.dumps(good(control_ports=[0])), 0o644, 1),
    'a long list': (json.dumps(good(worker_gids=[1] * 257)), 0o644, 1),
    'a long path': (json.dumps(good(probe='/' + 'x' * 4096)), 0o644, 1),
    'another dashboard_auth': (
        json.dumps(good(dashboard_auth='off')), 0o644, 1),
    'too large': (ONE_USER + ' ' * a.MAX_BYTES, 0o644, 1),
    'not utf-8': (ONE_USER[:-1].encode() + b', "probe": "/\xff"}', 0o644, 1),
    'a BOM': ('\ufeff' + ONE_USER, 0o644, 1),
    'group can write': (GOOD, 0o664, 1),
    'others can write': (GOOD, 0o646, 1),
}


class BothRules(_Files):
    """The pipeline's scripts ask `wz_managed` (lib/worker-zone.sh, the same
    file in both plugins); it must never say "not managed" for a file by
    which fleetd is strict."""

    def setUp(self):
        super().setUp()
        repo = Path(__file__).resolve().parents[3]
        text = (repo / 'ticket-auto-pipeline/lib/worker-zone.sh').read_text()
        self.assertEqual(
            text, (repo / 'fleet-controller/lib/worker-zone.sh').read_text())
        for name, value in (('_WZ_DEPLOYMENT', self.path),
                            ('_WZ_ROOT_UID', UID), ('_WZ_TOP', self.root)):
            text, n = re.subn(rf'(?m)^{name}=.*$', f'{name}={value}', text)
            self.assertEqual(n, 1, name)
        self.lib = self.root / 'worker-zone.sh'
        self.lib.write_text(text)

    def bash(self, env=None):
        got = subprocess.run(
            ['bash', '-c', 'source "$1"; wz_managed; echo "$?"; '
             'wz_control_uid', '_', str(self.lib)],
            capture_output=True, text=True, env=env, timeout=30)
        self.assertEqual(got.stderr, '')
        said, *uid = got.stdout.split()
        return said == '0', uid

    def python(self):
        found = self.load()
        return found.managed or found.state == a.BAD

    def test_one_table(self):
        for name, (text, mode, strict) in FILES.items():
            with self.subTest(name):
                if isinstance(text, bytes):
                    self.path.write_bytes(text)
                    self.path.chmod(mode)
                else:
                    self.write(text, mode)
                self.etc.chmod(0o777 if name.startswith('parent') else 0o755)
                self.assertEqual(self.python(), strict is not None)
                managed, uid = self.bash()
                self.assertEqual(managed, strict is not None)
                found = self.load()
                self.assertEqual(uid, [str(found.data['control_uid'])]
                                 if 'control_uid' in found.data else [])

    def test_what_is_not_a_file(self):
        self.assertEqual((self.python(), self.bash()[0]), (False, False))
        self.path.mkdir()
        self.assertEqual((self.python(), self.bash()[0]), (True, True))
        self.path.rmdir()
        real = self.root / 'real.json'
        real.write_text(GOOD)
        for target in (real, '/nowhere'):
            self.path.symlink_to(target)
            self.assertEqual((self.python(), self.bash()[0]), (True, True))
            self.path.unlink()
        self.write(GOOD)
        moved = self.root / 'moved'
        self.etc.rename(moved)
        self.etc.symlink_to(moved)
        self.assertEqual((self.python(), self.bash()[0]), (True, True))

    def test_without_jq_it_is_strict(self):
        self.write(GOOD)
        tools = self.root / 'bin'
        tools.mkdir()
        for name in ('bash', 'stat', 'grep'):
            (tools / name).symlink_to(shutil.which(name))
        self.assertEqual(self.bash({'PATH': str(tools)}), (True, []))

    def test_every_key_is_known_to_both(self):
        self.assertEqual(set(good(**LISTS)), set(a.KEYS))


class LoadTest(_Files):
    def test_absent_file_is_no_file(self):
        self.assertEqual(self.load(), a.NO_FILE)
        self.assertFalse(self.load().present)

    def test_absent_folder_is_no_file(self):
        shutil.rmtree(self.etc)
        self.assertEqual(self.load(), a.NO_FILE)

    def test_missing_file_under_bad_parents_is_no_file(self):
        """No file: no folder is judged (a host whose / or /etc is not
        root-owned, or is group-writable, stays as today)."""
        self.assertEqual(self.load(owner=UID + 1), a.NO_FILE)
        os.chmod(self.etc, 0o777)
        self.assertEqual(self.load(), a.NO_FILE)
        self.assertEqual(
            a.load(self.root / 'nope' / 'x.json', owner_uid=UID + 1),
            a.NO_FILE)
        self.assertEqual(
            a.load('/etc/fleet-controller-missing/deployment.json',
                   owner_uid=UID + 1), a.NO_FILE)

    def test_path_through_a_file_is_no_file(self):
        (self.etc / 'plain').write_text('x')
        self.assertEqual(
            a.load(self.etc / 'plain' / 'deployment.json',
                   owner_uid=UID, top=self.root), a.NO_FILE)

    @unittest.skipIf(EUID == 0, 'root searches any folder')
    def test_unsearchable_parent_is_no_file(self):
        self.write(good())
        os.chmod(self.etc, 0o600)
        try:
            self.assertEqual(self.load(), a.NO_FILE)
        finally:
            os.chmod(self.etc, 0o755)

    def test_existing_file_under_bad_parent_is_bad(self):
        self.write(good())
        os.chmod(self.etc, 0o777)
        self._bad('PARENT_WRITABLE')

    def test_dashboard_auth_value(self):
        self.write(good(dashboard_auth='off'))
        self._bad('BAD_VALUE')

    def test_no_path_reads_nothing(self):
        self.assertEqual(a.load(None), a.NO_FILE)
        self.assertEqual(a.load(''), a.NO_FILE)

    def test_trusted_file(self):
        self.write(good(managed=True))
        dep = self.load()
        self.assertEqual(dep.state, a.TRUSTED)
        self.assertTrue(dep.two_user)
        self.assertTrue(dep.managed)
        self.assertEqual(dep.code, '')

    def _bad(self, code):
        dep = self.load()
        self.assertEqual(dep.state, a.BAD)
        self.assertTrue(dep.two_user, 'a bad file counts as two-user')
        self.assertFalse(dep.managed)
        self.assertEqual(dep.code, code)

    def test_bad_owner(self):
        self.write(good())
        dep = self.load(owner=UID + 1)
        self.assertEqual(dep.state, a.BAD)
        self.assertTrue(dep.two_user)
        # The topmost folder is judged first.
        self.assertEqual(dep.code, 'PARENT_NOT_ROOT_OWNED')

    def test_group_writable_file(self):
        self.write(good(), mode=0o664)
        self._bad('FILE_WRITABLE')

    def test_other_writable_file(self):
        self.write(good(), mode=0o646)
        self._bad('FILE_WRITABLE')

    def test_writable_parent(self):
        self.write(good())
        os.chmod(self.etc, 0o775)
        self._bad('PARENT_WRITABLE')

    def test_writable_top(self):
        self.write(good())
        os.chmod(self.root, 0o777)
        self._bad('PARENT_WRITABLE')

    def test_linked_file(self):
        real = self.etc / 'real.json'
        real.write_text(json.dumps(good()))
        os.chmod(real, 0o644)
        os.symlink(real, self.path)
        self._bad('FILE_IS_LINK')

    def test_linked_parent(self):
        other = self.root / 'other'
        other.mkdir(mode=0o755)
        (other / 'deployment.json').write_text(json.dumps(good()))
        os.chmod(other / 'deployment.json', 0o644)
        shutil.rmtree(self.etc)
        os.symlink(other, self.etc)
        self._bad('PARENT_IS_LINK')

    def test_not_regular(self):
        self.path.mkdir(mode=0o755)
        dep = self.load()
        self.assertEqual(dep.state, a.BAD)

    def test_too_large(self):
        self.write(' ' * (a.MAX_BYTES + 1))
        self._bad('TOO_LARGE')

    def test_not_json(self):
        self.write('{not json')
        self._bad('NOT_JSON')

    def test_unknown_key(self):
        self.write(good(extra=1))
        self._bad('UNKNOWN_KEY')

    def test_missing_key(self):
        data = good()
        del data['managed']
        self.write(data)
        self._bad('MISSING_KEY')

    def test_missing_two_user_key(self):
        data = good()
        del data['worker_uid']
        self.write(data)
        self._bad('MISSING_KEY')

    def test_bool_is_not_an_int(self):
        self.write(good(worker_uid=True))
        self._bad('BAD_VALUE')

    def test_string_is_not_a_bool(self):
        self.write(good(two_user='true'))
        self._bad('BAD_VALUE')

    def test_relative_path_value(self):
        self.write(good(spawner_socket='run/spawner.sock'))
        self._bad('BAD_VALUE')

    def test_a_control_path_entry_with_a_colon(self):
        # '/usr/bin:.' would put the current folder on a helper's PATH.
        for entry in ('/usr/bin:.', '/usr/bin:/bin', '/usr/bin:'):
            with self.subTest(entry=entry):
                self.write(good(control_path=['/bin', entry]))
                self._bad('BAD_VALUE')
        # Only a PATH entry is joined; another path may hold one.
        self.write(good(control_paths=['/var/lib/a:b']))
        self.assertEqual(self.load().state, a.TRUSTED)

    def test_port_out_of_range(self):
        self.write(good(control_ports=[24005, 70000]))
        self._bad('BAD_VALUE')

    def test_bad_version(self):
        self.write(good(version=2))
        self._bad('BAD_VERSION')

    def test_managed_without_two_user(self):
        self.write({'version': 1, 'two_user': False, 'managed': True})
        self._bad('MANAGED_NOT_TWO_USER')

    def test_single_user_file(self):
        self.write({'version': 1, 'two_user': False, 'managed': False})
        dep = self.load()
        self.assertEqual(dep.state, a.TRUSTED)
        self.assertFalse(dep.two_user)

    def test_every_optional_key(self):
        self.write(good(
            worker_gids=[1000, 1500], workspace_gid=1500,
            spawner_socket='/run/dexter-spawner/spawner.sock',
            probe='/opt/dexter-root/probe',
            control_path=['/opt/dexter/scripts', '/usr/bin'],
            control_paths=['/var/lib/dexter-control'],
            secret_paths=['/var/lib/dexter-worker-secrets/env'],
            control_ports=[24005, 8080], sockets=['/run/x.sock']))
        self.assertEqual(self.load().state, a.TRUSTED)


class CheckSecondsTest(unittest.TestCase):
    def test_default(self):
        self.assertEqual(a.check_seconds({}), 300)
        self.assertEqual(a.check_seconds({'FLEET_SELF_CHECK_SECONDS': ''}),
                         300)
        self.assertEqual(a.check_seconds({'FLEET_SELF_CHECK_SECONDS': 'x'}),
                         300)

    def test_value_and_minimum(self):
        self.assertEqual(
            a.check_seconds({'FLEET_SELF_CHECK_SECONDS': '60'}), 60)
        self.assertEqual(
            a.check_seconds({'FLEET_SELF_CHECK_SECONDS': '1'}),
            a.MIN_SELF_CHECK_SECONDS)


class ItemsTest(unittest.TestCase):
    """Each item failing alone (task P1.5)."""

    dep = a.Deployment(a.TRUSTED, True, False, good(), '')

    def failed(self, dep=None, **facts):
        items = a.evaluate(dep or self.dep, passing_facts(**facts))
        self.assertEqual([i.id for i in items], list(a.ITEMS))
        return {i.id: i.code for i in items if not i.ok}

    def test_all_pass(self):
        self.assertEqual(self.failed(), {})

    def test_bad_file(self):
        dep = a.Deployment(a.BAD, True, False, {}, 'FILE_WRITABLE')
        self.assertEqual(self.failed(dep), {
            'deployment-file': 'FILE_WRITABLE',
            'worker-user': 'NO_TRUSTED_FILE',
            'dashboard-auth': 'DASHBOARD_AUTH_NOT_DECLARED'})

    def test_worker_user_same(self):
        dep = a.Deployment(a.TRUSTED, True, False,
                           good(worker_uid=EUID), '')
        self.assertEqual(self.failed(dep), {'worker-user': 'SAME_USER'})

    def test_worker_user_root(self):
        dep = a.Deployment(a.TRUSTED, True, False, good(worker_uid=0), '')
        self.assertEqual(self.failed(dep), {'worker-user': 'ROOT_USER'})

    def test_fleetd_not_control_user(self):
        self.assertEqual(self.failed(euid=EUID + 7),
                         {'worker-user': 'FLEETD_NOT_CONTROL_USER'})

    def test_single_user_file(self):
        dep = a.Deployment(a.TRUSTED, False, False,
                           {'version': 1, 'two_user': False,
                            'managed': False}, '')
        self.assertEqual(self.failed(dep), {
            'worker-user': 'NOT_TWO_USER',
            'dashboard-auth': 'DASHBOARD_AUTH_NOT_DECLARED'})

    def test_phase_dispatch_off(self):
        self.assertEqual(self.failed(phase_dispatch=False),
                         {'phase-dispatch': 'PHASE_DISPATCH_OFF'})

    def test_worker_env_inherit(self):
        self.assertEqual(self.failed(worker_env_mode=('inherit', True)),
                         {'worker-env': 'NOT_ALLOWLIST'})

    def test_worker_env_invalid(self):
        self.assertEqual(self.failed(worker_env_mode=('allowlist', False)),
                         {'worker-env': 'NOT_ALLOWLIST'})

    def test_dashboard_auth_disabled(self):
        self.assertEqual(self.failed(dashboard_auth_off=True),
                         {'dashboard-auth': 'DASHBOARD_AUTH_DISABLED'})

    def test_dashboard_auth_not_declared(self):
        data = good()
        del data['dashboard_auth']
        dep = a.Deployment(a.TRUSTED, True, False, data, '')
        self.assertEqual(self.failed(dep),
                         {'dashboard-auth': 'DASHBOARD_AUTH_NOT_DECLARED'})

    def test_no_control_token(self):
        self.assertEqual(self.failed(control_token=False),
                         {'dashboard-auth': 'NO_CONTROL_TOKEN'})

    def test_control_dir_unset(self):
        self.assertEqual(self.failed(control_dir=False),
                         {'control-dir': 'CONTROL_DIR_UNSET'})

    def test_script_root(self):
        self.assertEqual(self.failed(script_root='SCRIPT_ROOT_UNSET'),
                         {'script-root': 'SCRIPT_ROOT_UNSET'})

    def test_backend_refuses_workers(self):
        self.assertEqual(self.failed(spawner='SPAWNER_UNREACHABLE'),
                         {'spawner': 'SPAWNER_UNREACHABLE'})
        self.assertEqual(self.failed(probe='PROBE_FAILED_2_11'),
                         {'probe': 'PROBE_FAILED_2_11'})

    def test_fleetd_not_on_its_socket(self):
        self.assertEqual(self.failed(listen='FLEETD_NOT_ON_SOCKET'),
                         {'fleetd-socket': 'FLEETD_NOT_ON_SOCKET'})

    def test_helper_env_not_narrowed(self):
        self.assertEqual(self.failed(helper_env='HELPER_ENV_NOT_NARROW'),
                         {'helper-env': 'HELPER_ENV_NOT_NARROW'})

    def test_auth_disabled_words(self):
        for word in ('1', 'true', 'TRUE', 'yes', 'on'):
            self.assertTrue(a.auth_disabled({'DASHBOARD_AUTH_DISABLED': word}))
        for word in ('', '0', 'false', 'no'):
            self.assertFalse(
                a.auth_disabled({'DASHBOARD_AUTH_DISABLED': word}))
        self.assertFalse(a.auth_disabled({}))


class SelfCheckTest(unittest.TestCase):
    dep = a.Deployment(a.TRUSTED, True, False, good(), '')

    def test_not_run_is_not_passed(self):
        check = a.SelfCheck(self.dep, interval=300)
        self.assertFalse(check.passed)
        self.assertEqual(check.summary(), 'fail not-run')
        self.assertTrue(check.due(0))

    def test_one_notice_per_item(self):
        check = a.SelfCheck(self.dep, interval=300)
        new = check.run(passing_facts(phase_dispatch=False), 0)
        self.assertEqual([i.id for i in new], ['phase-dispatch'])
        self.assertEqual(check.summary(), 'fail phase-dispatch')
        # The same failure again: no second notice.
        self.assertEqual(check.run(passing_facts(phase_dispatch=False), 400),
                         [])
        # A second item fails: one notice for it only.
        new = check.run(passing_facts(phase_dispatch=False,
                                      control_dir=False), 800)
        self.assertEqual([i.id for i in new], ['control-dir'])
        # It passes, then fails again: a new notice.
        check.run(passing_facts(), 1200)
        self.assertTrue(check.passed)
        self.assertEqual(check.noticed, set())
        new = check.run(passing_facts(phase_dispatch=False), 1600)
        self.assertEqual([i.id for i in new], ['phase-dispatch'])

    def test_unmark_retries(self):
        check = a.SelfCheck(self.dep, interval=300)
        new = check.run(passing_facts(control_dir=False), 0)
        check.unmark(new[0].id)
        self.assertEqual(
            [i.id for i in check.run(passing_facts(control_dir=False), 1)],
            ['control-dir'])

    def test_due(self):
        check = a.SelfCheck(self.dep, interval=300)
        check.run(passing_facts(), 100)
        self.assertFalse(check.due(399))
        self.assertTrue(check.due(400))

    def test_marks_survive_a_restart(self):
        check = a.SelfCheck(self.dep, interval=300)
        check.run(passing_facts(control_dir=False), 0)
        text = json.dumps(check.status(123))
        again = a.SelfCheck(self.dep, interval=300)
        again.load_noticed(text)
        self.assertEqual(again.run(passing_facts(control_dir=False), 0), [])

    def test_marks_ignore_unknown_ids(self):
        check = a.SelfCheck(self.dep, interval=300)
        check.load_noticed(json.dumps({'noticed': ['control-dir', 'x', 3]}))
        self.assertEqual(check.noticed, {'control-dir'})
        check.load_noticed('not json')
        self.assertEqual(check.noticed, {'control-dir'})

    def test_health_shape(self):
        check = a.SelfCheck(self.dep, interval=300)
        check.run(passing_facts(dashboard_auth_off=True), 0)
        health = check.health()
        self.assertEqual(health['result'], 'fail')
        self.assertEqual(health['summary'], 'fail dashboard-auth')
        self.assertEqual(health['failed'], ['dashboard-auth'])
        self.assertTrue(health['two_user'])
        self.assertFalse(health['managed'])
        row = [i for i in health['items'] if i['id'] == 'dashboard-auth'][0]
        self.assertEqual(row['plan_item'], '8')
        status = check.status(42)
        self.assertEqual(status['pid'], 42)
        self.assertEqual(status['noticed'], ['dashboard-auth'])

    def test_notice_text_has_no_value(self):
        item = a.Item('phase-dispatch', False, 'PHASE_DISPATCH_OFF')
        text = a.notice_text(item)
        self.assertIn('phase-dispatch (plan item 6)', text)
        self.assertIn('PHASE_DISPATCH_OFF', text)
        self.assertIn('dispatches nothing', text)
        odd = a.Item('control-dir', False, 'value=/secret')
        self.assertNotIn('/secret', a.notice_text(odd))


class ManagedItems(unittest.TestCase):
    """The three items and the notice limit of a managed deployment
    (control-enforcement E1)."""

    dep = a.Deployment(a.TRUSTED, True, True, good(managed=True), '')
    BROKEN = {'control_facts': 'CONTROL_FACTS_OFF',
              'ledger': 'LEDGER_NOT_ENFORCED',
              'enforcement': 'ENFORCEMENT_INCOMPLETE'}

    def test_only_a_trusted_managed_file_has_them(self):
        unmanaged = a.Deployment(a.TRUSTED, True, False, good(), '')
        bad = a.Deployment(a.BAD, True, False, {}, 'FILE_WRITABLE')
        for dep in (unmanaged, bad, a.NO_FILE):
            want = a.evaluate(dep, passing_facts())
            self.assertEqual([i.id for i in want], list(a.ITEMS))
            self.assertEqual(a.evaluate(dep, passing_facts(**self.BROKEN)),
                             want)
        items = a.evaluate(self.dep, passing_facts())
        self.assertEqual([i.id for i in items],
                         list(a.ITEMS + a.MANAGED_ITEMS))
        self.assertTrue(all(i.ok for i in items))

    def test_each_item_gives_its_code(self):
        items = a.evaluate(self.dep, passing_facts(**self.BROKEN))
        self.assertEqual(
            {i.id: i.code for i in items if not i.ok},
            {'control-facts': 'CONTROL_FACTS_OFF',
             'ledger': 'LEDGER_NOT_ENFORCED',
             'enforcement': 'ENFORCEMENT_INCOMPLETE'})
        self.assertIn('ENFORCEMENT_INCOMPLETE', a.notice_text(items[-1]))

    def test_unmanaged_health_and_status_are_as_before(self):
        check = a.SelfCheck(a.Deployment(a.TRUSTED, True, False, good(), ''),
                            interval=300)
        check.run(passing_facts(control_dir=False, **self.BROKEN), 0)
        check.at = 'T'
        items = [{'id': name, 'ok': name != 'control-dir',
                  'code': '' if name != 'control-dir'
                  else 'CONTROL_DIR_UNSET',
                  'plan_item': a.PLAN_NUMBER.get(name)}
                 for name in ('deployment-file', 'worker-user',
                              'phase-dispatch', 'worker-env',
                              'dashboard-auth', 'control-dir', 'script-root',
                              'helper-env', 'spawner', 'probe', 'worker-dirs',
                              'control-git', 'fleetd-socket')]
        health = {'result': 'fail', 'summary': 'fail control-dir',
                  'failed': ['control-dir'], 'items': items,
                  'deployment': 'trusted', 'two_user': True,
                  'managed': False, 'checked_at': 'T', 'interval_secs': 300}
        self.assertEqual(check.health(), health)
        self.assertEqual(check.status(42), {
            'pid': 42, 'noticed': ['control-dir'], **health})

    def flap(self, dep):
        """The item fails, passes, fails, ... for ten minutes."""
        check, sent = a.SelfCheck(dep, interval=60), []
        for number in range(6):
            bad = passing_facts(phase_dispatch=number % 2 == 1)
            sent += [i.id for i in check.run(bad, number * 100)]
        return check, sent

    def test_a_flapping_check_sends_one_notice_an_hour(self):
        check, sent = self.flap(self.dep)
        self.assertEqual(sent, ['phase-dispatch'])
        # It passed since its notice and fails when the hour is over: told
        # once, and then no more while it stays failed.
        for now, want in ((3500, []), (3700, ['phase-dispatch']),
                          (4000, []), (9000, []), (90000, [])):
            self.assertEqual(
                [i.id for i in check.run(passing_facts(phase_dispatch=False),
                                         now)], want, now)
        # It passed after the hour, then fails again: a new notice.
        check.run(passing_facts(), 90100)
        self.assertEqual(check.noticed, set())
        self.assertEqual(len(check.run(passing_facts(phase_dispatch=False),
                                       90200)), 1)
        # Not managed: each failure after a pass is told, as before.
        _check, sent = self.flap(
            a.Deployment(a.TRUSTED, True, False, good(), ''))
        self.assertEqual(sent, ['phase-dispatch'] * 3)

    def test_a_second_failure_is_told_in_the_end_also_after_a_restart(self):
        bad, sent = passing_facts(phase_dispatch=False), []
        check = a.SelfCheck(self.dep, interval=300)
        check.run(bad, 0)
        check.run(passing_facts(), 300)
        check.run(bad, 600)
        again = a.SelfCheck(self.dep, interval=300)
        again.load_noticed(json.dumps(check.status(1)))
        for now in range(0, 90000, 300):
            sent += [now for _ in again.run(bad, now)]
        self.assertEqual(sent, [3600])

    def test_a_fault_that_never_passed_is_told_once(self):
        check = a.SelfCheck(self.dep, interval=300)
        sent = [now for now in range(0, 90000, 300)
                for _ in check.run(passing_facts(phase_dispatch=False), now)]
        self.assertEqual(sent, [0])

    def test_one_item_flaps_beside_one_that_always_fails(self):
        check, sent = a.SelfCheck(self.dep, interval=60), []
        for number in range(6):
            facts = passing_facts(phase_dispatch=number % 2 == 1,
                                  enforcement='ENFORCEMENT_INCOMPLETE')
            sent += [i.id for i in check.run(facts, number * 100)]
        self.assertEqual(sent, ['phase-dispatch', 'enforcement'])

    def test_marks_of_the_three_items_survive_a_restart(self):
        check = a.SelfCheck(self.dep, interval=300)
        self.assertEqual(len(check.run(passing_facts(**self.BROKEN), 0)), 3)
        again = a.SelfCheck(self.dep, interval=300)
        again.load_noticed(json.dumps(check.status(1)))
        self.assertEqual(again.run(passing_facts(**self.BROKEN), 50), [])
        again.run(passing_facts(), 100)
        self.assertEqual(again.run(passing_facts(**self.BROKEN), 200), [])

    def test_a_notice_not_sent_is_tried_again(self):
        check = a.SelfCheck(self.dep, interval=300)
        broken = passing_facts(ledger='LEDGER_NOT_ENFORCED')
        check.unmark(check.run(broken, 0)[0].id)
        self.assertEqual([i.id for i in check.run(broken, 1)], ['ledger'])


class Limits(_Files):
    """The largest value each limit lets through is a valid file. A file
    that is refused is a bad deployment, by which fleetd dispatches
    nothing, so the limit itself must not be refused by mistake."""

    AT = {
        'a user id': dict(worker_uid=2 ** 31),
        'a group id': dict(workspace_gid=2 ** 31),
        'a path': dict(probe='/' + 'x' * (a._MAX_PATH - 1)),
        'a list of ids': dict(worker_gids=[1] * a._MAX_LIST),
        'a list of paths': dict(control_paths=['/x'] * a._MAX_LIST),
        'a list of ports': dict(control_ports=[65535] * a._MAX_LIST),
    }
    OVER = {
        'a user id': dict(worker_uid=2 ** 31 + 1),
        'a path': dict(probe='/' + 'x' * a._MAX_PATH),
        'a list of ids': dict(worker_gids=[1] * (a._MAX_LIST + 1)),
        'a list of ports': dict(control_ports=[65536]),
    }

    def test_the_numbers_this_test_was_written_for(self):
        self.assertEqual((a._MAX_PATH, a._MAX_LIST, a.MAX_BYTES),
                         (4096, 256, 65536))

    def test_a_value_at_its_limit_is_valid(self):
        for name, over in self.AT.items():
            with self.subTest(name):
                data, code = a.parse(json.dumps(good(**over)))
                self.assertEqual(code, '')
                self.assertEqual(data, good(**over))

    def test_one_more_is_not(self):
        for name, over in self.OVER.items():
            with self.subTest(name):
                self.assertEqual(a.parse(json.dumps(good(**over))),
                                 ({}, 'BAD_VALUE'))

    def test_a_file_at_its_limit_is_read(self):
        text = json.dumps(good(**self.AT['a list of ids']))
        self.write(text + ' ' * (a.MAX_BYTES - len(text)))
        self.assertEqual(self.path.stat().st_size, a.MAX_BYTES)
        dep = self.load()
        self.assertEqual((dep.state, dep.code), (a.TRUSTED, ''))
        self.assertEqual(len(dep.data['worker_gids']), a._MAX_LIST)
        self.write(text + ' ' * (a.MAX_BYTES - len(text) + 1))
        dep = self.load()
        self.assertEqual((dep.state, dep.code), (a.BAD, 'TOO_LARGE'))


class LimitsInBothRules(BothRules):
    """`wz_managed` (lib/worker-zone.sh) has the same limits: a file at a
    limit is "not managed" by both, and one over it is strict by both."""

    # Its own cases only: the table of `BothRules` runs there.
    test_one_table = test_what_is_not_a_file = None
    test_without_jq_it_is_strict = test_every_key_is_known_to_both = None

    def test_at_the_limit_and_over_it(self):
        pad = json.dumps(good())
        cases = [(json.dumps(good(**over)), False)
                 for over in Limits.AT.values()]
        cases += [(json.dumps(good(**over)), True)
                  for over in Limits.OVER.values()]
        cases += [(pad + ' ' * (a.MAX_BYTES - len(pad)), False),
                  (pad + ' ' * (a.MAX_BYTES - len(pad) + 1), True)]
        for number, (text, strict) in enumerate(cases):
            with self.subTest(number=number, text=text[:60]):
                self.write(text)
                self.assertEqual((self.python(), self.bash()[0]),
                                 (strict, strict))


if __name__ == '__main__':
    unittest.main()
