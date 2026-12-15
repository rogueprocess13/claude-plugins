"""The folders control and the workers share in a two-user deployment
(two-user-split, slice P4): `worker_file`'s folder shapes, the exchange
folders of `exchange.py`, the scratch directory of `worker_dirs.py`, the
self-check item `worker-dirs`, and what a worker's environment then holds.

One user runs these tests, so "control" and "the worker" are the same uid
here. What a second user can and cannot do in these folders is measured in
the built image (the Dexter change's C suite), not here. A test that needs
a second group of the test user is skipped when there is none.

With no deployment file nothing changes: `NoFile` holds that, beside the
unchanged `test_exchange.py`, `test_scratch_dir_cases.py` and
`test_spawn_backend.py`.
"""
import contextlib
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import assurance  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import exchange  # noqa: E402
from fleetd import helper  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402
from fleetd import spawn_backend as sb  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import worker_dirs  # noqa: E402
from fleetd import worker_file as wf  # noqa: E402

UID = os.geteuid()
GID = os.getegid()
OTHER_GIDS = [g for g in os.getgroups() if g != GID]
REPO = Path(__file__).resolve().parents[3]
TICKET_TMP_SH = REPO / 'ticket-auto-pipeline' / 'lib' / 'ticket-tmp.sh'
TID = 'TST-1'
NAMES = ('TICKET_TMP_DIR', 'TICKET_TMP_OWNER_UID', 'TICKET_TMP_GROUP_GID',
         'FLEET_CONTROL_STATE_DIR', 'FLEET_WORKER_EXCHANGE_DIR',
         'FLEET_PIPELINE_LOG_DIR', 'FLEET_WORKER_ENV_MODE',
         'FLEET_HELPER_ENV_MODE', 'REPOS_ROOT')


def mode_of(path):
    return stat.S_IMODE(os.lstat(path).st_mode)


def deployment(**over):
    data = {'version': 1, 'two_user': True, 'managed': False,
            'worker_uid': UID + 1, 'control_uid': UID, 'workspace_gid': GID}
    data.update(over)
    data = {k: v for k, v in data.items() if v is not None}
    return assurance.Deployment(assurance.TRUSTED, True, False, data, '')


class _Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.top = Path(os.path.realpath(tmp.name))
        os.chmod(self.top, 0o755)
        self.control = self.top / 'control'
        self.control.mkdir(mode=0o700)
        self.xroot = self.top / 'exchange'
        self.xroot.mkdir()
        os.chmod(self.xroot, 0o711)
        self.scratch = self.xroot / 'tmp'
        self.addCleanup(wf.zones_close)
        self.addCleanup(worker_dirs.reset_for_test)
        self.addCleanup(helper.reset_for_test)
        clean = {k: v for k, v in os.environ.items() if k not in NAMES}
        clean.update({'FLEET_CONTROL_STATE_DIR': str(self.control),
                      'FLEET_WORKER_EXCHANGE_DIR': str(self.xroot),
                      'TICKET_TMP_DIR': str(self.scratch)})
        patch = mock.patch.dict(os.environ, clean, clear=True)
        patch.start()
        self.addCleanup(patch.stop)
        patch = mock.patch.object(worker_dirs, 'TOP', str(self.top))
        patch.start()
        self.addCleanup(patch.stop)
        wf._reported.clear()

    def zones(self, **options):
        options.setdefault('workspace_gid', GID)
        wf.zones_open([str(self.xroot)], str(self.control), UID + 1,
                      control_uid=UID, **options)

    def quiet(self, call):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            got = call()
        return got, err.getvalue()


# ── worker_file: a folder's owner, group and mode by name ───────────────────

class Shapes(_Base):

    def root_fd(self):
        fd = os.open(self.xroot, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        return fd

    def test_a_root_with_the_named_shape_is_opened(self):
        got = wf.open_root(self.xroot, shape=wf.Shape(UID, GID, 0o711))
        self.assertTrue(got.ok)
        os.close(got.data)

    def test_a_root_is_refused_on_each_of_the_three(self):
        for shape, reason in ((wf.Shape(UID + 1, GID, 0o711), wf.BAD_OWNER),
                              (wf.Shape(UID, GID + 1, 0o711), wf.BAD_GROUP),
                              (wf.Shape(UID, GID, 0o710), wf.BAD_MODE),
                              (wf.Shape(UID, GID, 0o1711), wf.BAD_MODE)):
            with self.subTest(shape=shape):
                got = wf.open_root(self.xroot, shape=shape)
                self.assertEqual((got.ok, got.reason), (False, reason))
        # The rule without a shape still takes this folder, as before.
        got = wf.open_root(self.xroot)
        self.assertTrue(got.ok)
        os.close(got.data)

    def test_a_root_is_never_changed(self):
        os.chmod(self.xroot, 0o755)
        got = wf.open_root(self.xroot, shape=wf.Shape(UID, GID, 0o711))
        self.assertEqual(got.reason, wf.BAD_MODE)
        self.assertEqual(mode_of(self.xroot), 0o755)

    def test_a_root_that_is_a_link_is_refused(self):
        link = self.top / 'link'
        os.symlink(self.xroot, link)
        got = wf.open_root(link, shape=wf.Shape(UID, GID, 0o711))
        self.assertEqual((got.ok, got.reason), (False, wf.LINK))

    def test_a_new_folder_gets_the_mode_whatever_the_umask(self):
        shape = wf.Shape(UID, GID, 0o3770)
        for number, mask in enumerate((0o077, 0o007, 0o022, 0)):
            with self.subTest(umask=oct(mask)):
                old = os.umask(mask)
                try:
                    got = wf.open_child(self.root_fd(), f't{number}',
                                        create=True, shape=shape)
                finally:
                    os.umask(old)
                self.assertTrue(got.ok, got.reason)
                st = os.fstat(got.data)
                os.close(got.data)
                self.assertEqual(stat.S_IMODE(st.st_mode), 0o3770)
                self.assertEqual((st.st_uid, st.st_gid), (UID, GID))

    @unittest.skipUnless(OTHER_GIDS, 'the test user has one group only')
    def test_a_new_folder_gets_the_named_group(self):
        group = OTHER_GIDS[0]
        got = wf.open_child(self.root_fd(), TID, create=True,
                            shape=wf.Shape(UID, group, 0o3770))
        self.assertTrue(got.ok, got.reason)
        st = os.fstat(got.data)
        os.close(got.data)
        self.assertEqual(st.st_gid, group)
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o3770)

    def test_a_group_control_is_not_in_is_a_refusal_not_a_guess(self):
        groups = set(os.getgroups()) | {GID}
        strange = next(g for g in range(60000, 61000) if g not in groups)
        got = wf.open_child(self.root_fd(), TID, create=True,
                            shape=wf.Shape(UID, strange, 0o3770))
        if UID == 0:
            self.skipTest('root can give any group')
        self.assertEqual((got.ok, got.reason), (False, wf.BAD_GROUP))

    def test_controls_own_folder_gets_the_shape_again_only_with_create(self):
        (self.xroot / TID).mkdir()
        os.chmod(self.xroot / TID, 0o700)   # a start that stopped half way
        shape = wf.Shape(UID, GID, 0o3770)
        got = wf.open_child(self.root_fd(), TID, shape=shape)
        self.assertEqual((got.ok, got.reason), (False, wf.BAD_MODE))
        self.assertEqual(mode_of(self.xroot / TID), 0o700)
        got = wf.open_child(self.root_fd(), TID, create=True, shape=shape)
        self.assertTrue(got.ok, got.reason)
        os.close(got.data)
        self.assertEqual(mode_of(self.xroot / TID), 0o3770)

    def test_a_folder_of_another_owner_is_refused_and_left(self):
        (self.xroot / TID).mkdir()
        os.chmod(self.xroot / TID, 0o777)
        got = wf.open_child(self.root_fd(), TID, create=True,
                            shape=wf.Shape(UID + 1, GID, 0o3770))
        self.assertEqual((got.ok, got.reason), (False, wf.BAD_OWNER))
        self.assertEqual(mode_of(self.xroot / TID), 0o777)

    def test_a_link_or_a_file_at_the_name_is_refused(self):
        shape = wf.Shape(UID, GID, 0o3770)
        os.symlink(self.control, self.xroot / 'link')
        (self.xroot / 'file').write_text('')
        for name, reason in (('link', wf.LINK), ('file', wf.NOT_DIRECTORY),
                             ('../x', wf.BAD_NAME)):
            with self.subTest(name=name):
                got = wf.open_child(self.root_fd(), name, create=True,
                                    shape=shape)
                self.assertEqual((got.ok, got.reason), (False, reason))
        self.assertEqual(mode_of(self.control), 0o700)

    def test_without_a_shape_the_folder_is_made_as_before(self):
        old = os.umask(0o022)
        try:
            got = wf.open_child(self.root_fd(), TID, create=True)
        finally:
            os.umask(old)
        self.assertTrue(got.ok)
        os.close(got.data)
        self.assertEqual(mode_of(self.xroot / TID), 0o700)

    def test_the_ids_of_the_deployment(self):
        self.assertIsNone(wf.zone_ids())
        self.zones()
        self.assertEqual(wf.zone_ids(), wf.ZoneIds(UID, UID + 1, GID))
        wf.zones_close()
        self.assertIsNone(wf.zone_ids())


# ── exchange.py in a two-user deployment ────────────────────────────────────

class TwoUserExchange(_Base):

    def prepare(self, generation=1):
        return self.quiet(lambda: exchange.prepare(
            str(self.control), TID, generation))

    def test_the_ticket_folder_is_made_with_its_shape(self):
        self.zones()
        ready, err = self.prepare()
        self.assertEqual((ready, err), (True, ''))
        folder = self.xroot / TID
        st = os.lstat(folder)
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o3770)
        self.assertEqual((st.st_uid, st.st_gid), (UID, GID))
        self.assertEqual(mode_of(self.xroot), 0o711)

    def test_a_root_with_another_mode_is_refused_and_nothing_is_made(self):
        for mode in (0o755, 0o770, 0o700, 0o1711, 0o2711):
            with self.subTest(mode=oct(mode)):
                wf._reported.clear()
                os.chmod(self.xroot, mode)
                self.zones()
                ready, err = self.prepare()
                self.assertFalse(ready)
                self.assertIn('exchange directory refused (bad-mode)', err)
                self.assertFalse((self.xroot / TID).exists())
                self.assertEqual(mode_of(self.xroot), mode)

    def test_no_workspace_group_in_the_file_opens_nothing(self):
        self.zones(workspace_gid=None)
        ready, err = self.prepare()
        self.assertFalse(ready)
        self.assertIn('(no-workspace-gid)', err)
        self.assertEqual(os.listdir(self.xroot), [])
        _, err = self.quiet(
            lambda: exchange.write_stop_files(str(self.control), TID))
        self.assertEqual(os.listdir(self.xroot), [])

    def test_a_ticket_folder_of_the_wrong_mode_is_set_again_at_start(self):
        (self.xroot / TID).mkdir()
        os.chmod(self.xroot / TID, 0o2775)
        self.zones()
        ready, _ = self.prepare()
        self.assertTrue(ready)
        self.assertEqual(mode_of(self.xroot / TID), 0o3770)

    def test_the_ingest_does_not_change_a_folder(self):
        (self.xroot / TID).mkdir()
        os.chmod(self.xroot / TID, 0o2775)
        (self.xroot / TID / 'gen1-hook.json').write_text(
            json.dumps({'last_assistant_message': 'planted'}))
        self.zones()
        got, err = self.quiet(lambda: exchange.ingest_hook_record(
            str(self.control), TID, 1))
        self.assertEqual(got, {})
        self.assertIn('bad-mode', err)
        self.assertEqual(mode_of(self.xroot / TID), 0o2775)

    def test_a_record_is_ingested_from_a_folder_with_the_shape(self):
        self.zones()
        self.prepare()
        (self.xroot / TID / 'gen1-hook.json').write_text(
            json.dumps({'last_assistant_message': 'a question'}))
        got, err = self.quiet(lambda: exchange.ingest_hook_record(
            str(self.control), TID, 1))
        self.assertEqual((got, err),
                         ({'last_assistant_message': 'a question'}, ''))
        self.assertFalse((self.xroot / TID / 'gen1-hook.json').exists())

    def test_stop_files_are_made_and_removed_before_the_next_worker(self):
        self.zones()
        self.prepare()
        folder = self.xroot / TID
        exchange.write_stop_files(str(self.control), TID)
        self.assertEqual(sorted(os.listdir(folder)),
                         ['pinger-stop', 'watchdog-stop'])
        self.assertEqual(mode_of(folder / 'pinger-stop'), 0o640)
        (folder / 'bgpids.txt').write_text('1\n')
        self.prepare(generation=2)
        # The worker cannot remove control's files in a sticky folder, so
        # fleetd does; the worker's own ledger stays.
        self.assertEqual(os.listdir(folder), ['bgpids.txt'])

    def test_without_a_deployment_file_stop_files_stay_at_start(self):
        ready, _ = self.prepare()
        self.assertTrue(ready)
        folder = self.xroot / TID
        self.assertEqual(mode_of(folder), 0o700)   # as before
        exchange.write_stop_files(str(self.control), TID)
        self.prepare(generation=2)
        self.assertEqual(sorted(os.listdir(folder)),
                         ['pinger-stop', 'watchdog-stop'])


# ── worker_dirs: the environment and the scratch directory ─────────────────

class Environment(_Base):

    def test_no_file_touches_nothing(self):
        os.environ['TICKET_TMP_OWNER_UID'] = '7'
        before = dict(os.environ)
        self.assertFalse(worker_dirs.use_deployment(assurance.NO_FILE))
        self.assertEqual(dict(os.environ), before)
        self.assertEqual(worker_dirs.problem(assurance.NO_FILE,
                                             str(self.control)),
                         'WORKSPACE_GID_NOT_DECLARED')
        self.assertFalse(self.scratch.exists())

    def test_two_users_set_both_names_over_what_was_there(self):
        os.environ['TICKET_TMP_OWNER_UID'] = '7'
        os.environ['TICKET_TMP_GROUP_GID'] = '8'
        self.assertTrue(worker_dirs.use_deployment(deployment()))
        self.assertEqual(os.environ['TICKET_TMP_OWNER_UID'], str(UID))
        self.assertEqual(os.environ['TICKET_TMP_GROUP_GID'], str(GID))
        worker_dirs.reset_for_test()
        self.assertEqual(os.environ['TICKET_TMP_OWNER_UID'], '7')
        self.assertEqual(os.environ['TICKET_TMP_GROUP_GID'], '8')

    def test_a_file_without_the_group_or_a_bad_file_removes_both(self):
        for dep in (deployment(workspace_gid=None),
                    assurance._bad('NOT_JSON')):
            with self.subTest(state=dep.state):
                os.environ['TICKET_TMP_OWNER_UID'] = '7'
                os.environ['TICKET_TMP_GROUP_GID'] = '8'
                self.assertFalse(worker_dirs.use_deployment(dep))
                self.assertNotIn('TICKET_TMP_OWNER_UID', os.environ)
                self.assertNotIn('TICKET_TMP_GROUP_GID', os.environ)
                worker_dirs.reset_for_test()

    def test_a_given_environment_is_changed_and_fleetds_is_not(self):
        env = {}
        before = dict(os.environ)
        self.assertTrue(worker_dirs.use_deployment(deployment(), env))
        self.assertEqual(env, {'TICKET_TMP_OWNER_UID': str(UID),
                               'TICKET_TMP_GROUP_GID': str(GID)})
        self.assertEqual(dict(os.environ), before)

    def test_a_bool_is_not_an_id(self):
        self.assertIsNone(worker_dirs.ids(deployment(workspace_gid=True)))


class Scratch(_Base):

    def test_it_is_made_with_its_shape_whatever_the_umask(self):
        old = os.umask(0o077)
        try:
            self.assertEqual(worker_dirs.ensure_scratch(deployment()), '')
        finally:
            os.umask(old)
        st = os.lstat(self.scratch)
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o3770)
        self.assertEqual((st.st_uid, st.st_gid), (UID, GID))
        # A second look changes nothing.
        self.assertEqual(worker_dirs.ensure_scratch(deployment()), '')

    def test_both_languages_take_the_folder_fleetd_made(self):
        dep = deployment()
        worker_dirs.use_deployment(dep)
        self.assertEqual(worker_dirs.ensure_scratch(dep), '')
        self.assertEqual(phase_dispatch.ticket_tmp_dir(), self.scratch)
        got = subprocess.run(['bash', str(TICKET_TMP_SH)],
                             capture_output=True, text=True, check=False)
        self.assertEqual((got.returncode, got.stdout.strip(), got.stderr),
                         (0, str(self.scratch), ''))
        # Without the two names the same folder is refused by both: the
        # rule of a deployment with no deployment file is the private one.
        worker_dirs.reset_for_test()
        for name in ('TICKET_TMP_OWNER_UID', 'TICKET_TMP_GROUP_GID'):
            os.environ.pop(name, None)
        with self.assertRaises(OSError):
            phase_dispatch.ticket_tmp_dir()
        got = subprocess.run(['bash', str(TICKET_TMP_SH)],
                             capture_output=True, text=True, check=False)
        self.assertEqual((got.returncode, got.stdout), (1, ''))

    def test_the_setting_must_be_an_absolute_path_written_plainly(self):
        for value in ('', 'relative/tmp', f'{self.xroot}/a/../tmp',
                      f'{self.xroot}/./tmp', '/', str(self.top),
                      '/somewhere/else/tmp'):
            with self.subTest(value=value):
                os.environ['TICKET_TMP_DIR'] = value
                self.assertEqual(worker_dirs.ensure_scratch(deployment()),
                                 'SCRATCH_DIR_NOT_SET')
        self.assertFalse(self.scratch.exists())

    def test_a_parent_a_worker_could_change_is_refused(self):
        for mode in (0o775, 0o757, 0o1777, 0o2775):
            with self.subTest(mode=oct(mode)):
                os.chmod(self.xroot, mode)
                self.assertEqual(worker_dirs.ensure_scratch(deployment()),
                                 'SCRATCH_PARENT_UNSAFE')
                self.assertFalse(self.scratch.exists())
        os.chmod(self.xroot, 0o711)

    def test_a_parent_that_is_a_link_or_absent_is_refused(self):
        real = self.top / 'real'
        real.mkdir(mode=0o711)
        os.symlink(real, self.top / 'link')
        for parent in ('link', 'absent'):
            with self.subTest(parent=parent):
                os.environ['TICKET_TMP_DIR'] = str(self.top / parent / 'tmp')
                self.assertEqual(worker_dirs.ensure_scratch(deployment()),
                                 'SCRATCH_PARENT_UNSAFE')
        self.assertEqual(os.listdir(real), [])

    def test_a_link_or_a_file_at_the_name_is_refused(self):
        os.symlink(self.control, self.scratch)
        self.assertEqual(worker_dirs.ensure_scratch(deployment()),
                         'SCRATCH_DIR_LINK')
        os.unlink(self.scratch)
        self.scratch.write_text('')
        self.assertEqual(worker_dirs.ensure_scratch(deployment()),
                         'SCRATCH_DIR_NOT_DIRECTORY')
        self.assertEqual(mode_of(self.control), 0o700)

    def test_controls_own_folder_gets_the_shape_again(self):
        self.scratch.mkdir()
        os.chmod(self.scratch, 0o2770)
        self.assertEqual(worker_dirs.ensure_scratch(deployment()), '')
        self.assertEqual(mode_of(self.scratch), 0o3770)

    def test_fleetd_as_another_user_makes_and_changes_nothing(self):
        dep = deployment(control_uid=UID + 1, worker_uid=UID + 2)
        # The parent is not control's or root's either.
        self.assertEqual(worker_dirs.ensure_scratch(dep),
                         'SCRATCH_PARENT_UNSAFE')
        os.environ['TICKET_TMP_DIR'] = str(self.top / 'tmp')
        self.assertEqual(worker_dirs.ensure_scratch(dep),
                         'SCRATCH_DIR_ABSENT')
        self.assertFalse((self.top / 'tmp').exists())
        (self.top / 'tmp').mkdir()
        os.chmod(self.top / 'tmp', 0o777)
        self.assertEqual(worker_dirs.ensure_scratch(dep),
                         'SCRATCH_DIR_BAD_OWNER')
        self.assertEqual(mode_of(self.top / 'tmp'), 0o777)

    def test_no_group_in_the_file_makes_nothing(self):
        self.assertEqual(
            worker_dirs.ensure_scratch(deployment(workspace_gid=None)),
            'WORKSPACE_GID_NOT_DECLARED')
        self.assertFalse(self.scratch.exists())


class Item(_Base):

    def test_the_item_passes_on_the_layout_and_names_what_is_wrong(self):
        dep = deployment()
        self.zones()
        state = str(self.control)
        self.assertEqual(worker_dirs.problem(dep, state), '')
        self.assertEqual(mode_of(self.scratch), 0o3770)
        os.chmod(self.xroot, 0o755)
        self.assertEqual(worker_dirs.problem(dep, state),
                         'EXCHANGE_ROOT_BAD_MODE')
        os.chmod(self.xroot, 0o711)
        self.assertEqual(
            worker_dirs.problem(deployment(workspace_gid=GID + 1), state),
            'EXCHANGE_ROOT_BAD_GROUP')
        self.assertEqual(
            worker_dirs.problem(deployment(workspace_gid=None), state),
            'WORKSPACE_GID_NOT_DECLARED')
        self.assertEqual(
            worker_dirs.problem(assurance._bad('NOT_JSON'), state),
            'NO_TRUSTED_FILE')
        del os.environ['FLEET_WORKER_EXCHANGE_DIR']
        self.assertEqual(worker_dirs.problem(dep, state),
                         'EXCHANGE_DIR_UNSET')
        del os.environ['FLEET_CONTROL_STATE_DIR']
        self.assertEqual(worker_dirs.problem(dep, state),
                         'EXCHANGE_DIR_UNSET')

    def test_every_code_is_a_code(self):
        for reason in (wf.ABSENT, wf.LINK, wf.BAD_OWNER, wf.BAD_GROUP,
                       wf.BAD_MODE, wf.NOT_DIRECTORY, wf.ROOT_REPLACED,
                       wf.ERROR, wf.BAD_NAME):
            for prefix in ('EXCHANGE_ROOT', 'SCRATCH_DIR'):
                self.assertRegex(worker_dirs._code(prefix, reason),
                                 assurance._CODE)

    def test_evaluate_reports_the_item_last(self):
        facts = assurance.Facts(
            euid=UID, phase_dispatch=True,
            worker_env_mode=('allowlist', True), dashboard_auth_off=False,
            control_token=True, control_dir=True, script_root='',
            spawner='', probe='', helper_env='',
            worker_dirs='EXCHANGE_ROOT_BAD_MODE')
        items = assurance.evaluate(deployment(dashboard_auth='required'),
                                   facts)
        self.assertEqual([i.id for i in items], list(assurance.ITEMS))
        self.assertEqual(items[-1], assurance.Item(
            'worker-dirs', False, 'EXCHANGE_ROOT_BAD_MODE'))
        self.assertEqual([i.id for i in items if not i.ok], ['worker-dirs'])


# ── The supervisor: start, self-check, and a worker's environment ──────────

class _Recorder(sb.LocalBackend):
    """A backend that starts nothing and keeps what it was asked."""

    def __init__(self):
        super().__init__()
        self.specs = []

    def start(self, spec):
        self.specs.append(spec)
        return sb.Handle(os.getpid(), 1, spec.kind, None)

    def collect(self):
        return []


class _Sup(_Base):
    def setUp(self):
        super().setUp()
        self.logs = self.top / 'logs'
        self.logs.mkdir()
        os.environ['FLEET_PIPELINE_LOG_DIR'] = str(self.logs)
        os.environ['FLEET_WORKER_ENV_MODE'] = 'allowlist'
        self.backend = _Recorder()
        previous = sb.set_for_test(self.backend)
        self.addCleanup(sb.set_for_test, previous)
        patch = mock.patch.object(helper, '_control_home',
                                  lambda: str(self.top))
        patch.start()
        self.addCleanup(patch.stop)

    def sup(self, dep=None):
        with contextlib.redirect_stderr(io.StringIO()), \
                contextlib.redirect_stdout(io.StringIO()):
            return sup_mod.Supervisor(
                state_dir=str(self.control),
                pidfile=str(self.control / 'test.pid'),
                deployment_file=dep)

    def spawn(self, **kw):
        with contextlib.redirect_stderr(io.StringIO()):
            sup_mod.spawn_worker(TID, 3, str(self.control),
                                 cmd_override=['true'], **kw)
        return self.backend.specs[-1].env


class Supervisor(_Sup):

    def test_start_names_the_owner_and_group_and_makes_the_scratch(self):
        sup = self.sup(deployment())
        self.assertEqual(os.environ['TICKET_TMP_OWNER_UID'], str(UID))
        self.assertEqual(os.environ['TICKET_TMP_GROUP_GID'], str(GID))
        self.assertEqual(mode_of(self.scratch), 0o3770)
        self.assertEqual(sup._self_check_worker_dirs(), '')
        self.assertEqual(sup._self_check_facts().worker_dirs, '')
        os.chmod(self.xroot, 0o750)
        self.assertEqual(sup._self_check_facts().worker_dirs,
                         'EXCHANGE_ROOT_BAD_MODE')

    def test_a_failed_folder_blocks_dispatch_under_its_own_item(self):
        os.chmod(self.xroot, 0o755)
        sup = self.sup(deployment())
        sup._notify_version_drift = mock.Mock(return_value=True)
        with contextlib.redirect_stderr(io.StringIO()):
            sup.self_check_cycle(force=True)
        failed = sup._health_state['self_check']['failed']
        self.assertIn('worker-dirs', failed)
        self.assertIn('worker-dirs', sup._self_check_blocks())

    def test_a_worker_gets_the_three_names_and_its_own_session(self):
        self.sup(deployment())
        env = self.spawn(phase='IMPLEMENT', session_id='sess-1',
                         extra_env={'FLEET_TICKET_ID': 'other'})
        self.assertEqual(env['TICKET_TMP_DIR'], str(self.scratch))
        self.assertEqual(env['TICKET_TMP_OWNER_UID'], str(UID))
        self.assertEqual(env['TICKET_TMP_GROUP_GID'], str(GID))
        self.assertEqual(env['FLEET_WORKER_SESSION_ID'], 'sess-1')
        self.assertEqual(env['FLEET_TICKET_ID'], TID)
        self.assertEqual(env['FLEET_GENERATION'], '3')
        self.assertEqual(env['FLEET_WORKER_EXCHANGE_DIR'], str(self.xroot))
        # And its exchange folder was made first.
        self.assertEqual(mode_of(self.xroot / TID), 0o3770)

    def test_a_stale_value_in_fleetds_environment_does_not_reach_it(self):
        os.environ['TICKET_TMP_OWNER_UID'] = '7'
        os.environ['TICKET_TMP_GROUP_GID'] = '8'
        os.environ['FLEET_WORKER_SESSION_ID'] = 'stale'
        self.sup(deployment())
        env = self.spawn(session_id='sess-2')
        self.assertEqual(env['TICKET_TMP_OWNER_UID'], str(UID))
        self.assertEqual(env['TICKET_TMP_GROUP_GID'], str(GID))
        self.assertEqual(env['FLEET_WORKER_SESSION_ID'], 'sess-2')

    def test_a_sidecar_gets_no_session_name(self):
        self.sup(deployment())
        env = self.spawn(kind=sb.KIND_SIDECAR, session_id='sess-3')
        self.assertNotIn('FLEET_WORKER_SESSION_ID', env)

    def test_a_helper_gets_the_three_names_narrowed(self):
        self.sup(deployment(control_path=['/usr/bin', '/bin']))
        self.assertEqual(helper.helper_env_mode()[0], helper.MODE_NARROW)
        with contextlib.redirect_stderr(io.StringIO()):
            env = helper._child_env('router-step', helper.environ_with())
        self.assertEqual(env['TICKET_TMP_DIR'], str(self.scratch))
        self.assertEqual(env['TICKET_TMP_OWNER_UID'], str(UID))
        self.assertEqual(env['TICKET_TMP_GROUP_GID'], str(GID))


class NoFile(_Sup):
    """No deployment file: nothing of this slice happens."""

    def test_nothing_is_set_made_or_checked(self):
        os.environ['FLEET_WORKER_ENV_MODE'] = 'inherit'
        before = dict(os.environ)
        sup = self.sup()
        self.assertEqual(dict(os.environ), before)
        self.assertFalse(self.scratch.exists())
        self.assertIsNone(sup._self_check)
        self.assertEqual(sup._self_check_blocks(), '')
        env = self.spawn(phase='IMPLEMENT', session_id='sess-1')
        for name in ('FLEET_WORKER_SESSION_ID', 'TICKET_TMP_OWNER_UID',
                     'TICKET_TMP_GROUP_GID', 'FLEET_TICKET_ID'):
            self.assertNotIn(name, env)
        self.assertEqual(env['TICKET_TMP_DIR'], str(self.scratch))
        # The exchange folder is the private one of the split layout.
        self.assertEqual(mode_of(self.xroot / TID), 0o700)
        self.assertEqual(mode_of(self.xroot), 0o711)

    def test_a_one_user_file_changes_nothing_either(self):
        dep = assurance.Deployment(assurance.TRUSTED, False, False,
                                   {'version': 1, 'two_user': False,
                                    'managed': False}, '')
        os.environ['TICKET_TMP_OWNER_UID'] = '7'
        self.sup(dep)
        self.assertEqual(os.environ['TICKET_TMP_OWNER_UID'], '7')
        self.assertFalse(self.scratch.exists())
        self.assertFalse(wf.zones_active())


if __name__ == '__main__':
    unittest.main()
