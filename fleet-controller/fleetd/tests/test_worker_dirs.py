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


# ── A name a worker took first ──────────────────────────────────────────────

class Planted(_Base):
    """One user runs this, so the planted entries are control's own; what
    is tested is that control takes the name whatever is there. That a
    worker cannot undo it is measured with two users on the image."""

    def setUp(self):
        super().setUp()
        self.zones()
        self.quiet(lambda: exchange.prepare(str(self.control), TID, 1))
        self.folder = self.xroot / TID
        self.victim = self.control / 'victim'
        self.victim.write_text('secret')
        os.chmod(self.victim, 0o600)

    def plant(self, kind, name, folder=None):
        path = (folder or self.folder) / name
        if kind == 'link':
            os.symlink(self.victim, path)
        elif kind == 'dir':
            path.mkdir()
            (path / 'inner').mkdir()
            (path / 'inner' / 'x').write_text('w')
            os.symlink(self.victim, path / 'inner' / 'l')
        elif kind == 'fifo':
            os.mkfifo(path)
        else:
            path.write_text('w')
        return path

    def aside(self, folder=None):
        return sorted(n for n in os.listdir(folder or self.folder)
                      if n.startswith(wf.ASIDE_PREFIX))

    def test_prepare_frees_every_name_whatever_is_there(self):
        names = ('gen5-hook.json', 'pinger-stop', 'watchdog-stop')
        for kind in ('link', 'dir', 'fifo', 'file'):
            with self.subTest(kind=kind):
                for name in names:
                    self.plant(kind, name)
                ready, _ = self.quiet(lambda: exchange.prepare(
                    str(self.control), TID, 5, strict=True))
                self.assertTrue(ready)
                left = os.listdir(self.folder)
                for name in names:
                    self.assertNotIn(name, left)
                self.assertEqual(self.victim.read_text(), 'secret')
                self.assertEqual(mode_of(self.victim), 0o600)
                # Folders are moved aside; the next prepare removes them.
                self.assertEqual(len(self.aside()),
                                 3 if kind == 'dir' else 0)
        self.quiet(lambda: exchange.prepare(str(self.control), TID, 6))
        self.assertEqual(os.listdir(self.folder), [])
        self.assertEqual(self.victim.read_text(), 'secret')

    def test_stop_files_replace_whatever_is_there(self):
        for kind in ('link', 'dir', 'fifo', 'file'):
            with self.subTest(kind=kind):
                for name in ('pinger-stop', 'watchdog-stop'):
                    path = self.folder / name
                    if path.is_symlink() or path.exists():
                        os.unlink(path)
                    self.plant(kind, name)
                    if kind == 'file':
                        os.chmod(path, 0o666)
                # One user: a planted file is control's own here, so the
                # owner test is answered as it is with a second user.
                with mock.patch.object(exchange, '_controls_file',
                                       return_value=False):
                    self.quiet(lambda: exchange.write_stop_files(
                        str(self.control), TID))
                for name in ('pinger-stop', 'watchdog-stop'):
                    st = os.lstat(self.folder / name)
                    self.assertTrue(stat.S_ISREG(st.st_mode))
                    self.assertEqual(stat.S_IMODE(st.st_mode), 0o640)
                    self.assertEqual(st.st_size, 0)
                self.assertEqual(self.victim.read_text(), 'secret')

    def test_controls_own_stop_file_is_the_stop(self):
        exchange.write_stop_files(str(self.control), TID)
        before = os.lstat(self.folder / 'pinger-stop').st_ino
        _, err = self.quiet(lambda: exchange.write_stop_files(
            str(self.control), TID))
        self.assertEqual(err, '')
        self.assertEqual(os.lstat(self.folder / 'pinger-stop').st_ino,
                         before)

    def test_a_name_that_cannot_be_taken_is_never_counted_as_done(self):
        self.plant('dir', 'gen5-hook.json')
        with mock.patch.object(wf, 'set_aside',
                               return_value=wf.Result(False, None, wf.ERROR)):
            ready, err = self.quiet(lambda: exchange.prepare(
                str(self.control), TID, 5))
            self.assertTrue(ready)          # as before: a line, not a stop
            self.assertIn('gen5-hook.json', err)
            wf._reported.clear()
            with self.assertRaises(exchange.NotReady) as raised:
                self.quiet(lambda: exchange.prepare(
                    str(self.control), TID, 5, strict=True))
        self.assertEqual(raised.exception.name, 'gen5-hook.json')
        self.assertFalse(raised.exception.folder)
        self.assertTrue((self.folder / 'gen5-hook.json').is_dir())

    def test_an_old_copy_of_the_record_that_stays_holds_the_start(self):
        """fleetd's own copy of an earlier worker's record, at the name
        of this generation, that cannot be removed: the worker's ingest
        would give that copy back as this worker's record. Asked to be
        strict, with two users, that is a name control could not take."""
        copy = exchange.accepted_path(str(self.control), TID, 5)
        copy.write_text('{"last_assistant_message": "an older question"}')
        refused = wf.Result(False, None, wf.ERROR)
        with mock.patch.object(wf, 'remove_path', return_value=refused):
            ready, err = self.quiet(lambda: exchange.prepare(
                str(self.control), TID, 5))
            self.assertTrue(ready)          # as before: a line, not a stop
            self.assertIn('hook record copy refused', err)
            wf._reported.clear()
            with self.assertRaises(exchange.NotReady) as raised:
                self.quiet(lambda: exchange.prepare(
                    str(self.control), TID, 5, strict=True))
        self.assertEqual(raised.exception.name, copy.name)
        self.assertFalse(raised.exception.folder)
        # A copy that is not there, or that goes, holds nothing.
        self.assertTrue(self.quiet(lambda: exchange.prepare(
            str(self.control), TID, 5, strict=True))[0])
        self.assertFalse(copy.exists())
        self.assertTrue(self.quiet(lambda: exchange.prepare(
            str(self.control), TID, 5, strict=True))[0])
        # With no deployment file `strict` changes nothing.
        wf.zones_close()
        with mock.patch.object(wf, 'remove_path', return_value=refused):
            self.assertTrue(self.quiet(lambda: exchange.prepare(
                str(self.control), TID, 5, strict=True))[0])

    def test_a_name_taken_again_at_once_is_given_up_after_three_tries(self):
        self.plant('dir', 'gen5-hook.json')
        calls = []
        real = wf.set_aside

        def again(dirfd, name):
            calls.append(name)
            got = real(dirfd, name)
            os.mkdir(name, dir_fd=dirfd)     # the worker is quicker
            return got
        with mock.patch.object(wf, 'set_aside', side_effect=again):
            with self.assertRaises(exchange.NotReady):
                self.quiet(lambda: exchange.prepare(
                    str(self.control), TID, 5, strict=True))
        self.assertEqual(len(calls), wf.ASIDE_TRIES)

    def test_a_refused_folder_raises_only_when_asked_and_with_two_users(self):
        os.chmod(self.xroot, 0o755)
        ready, _ = self.quiet(lambda: exchange.prepare(
            str(self.control), TID, 5))
        self.assertFalse(ready)
        with self.assertRaises(exchange.NotReady) as raised:
            self.quiet(lambda: exchange.prepare(
                str(self.control), TID, 5, strict=True))
        self.assertTrue(raised.exception.folder)
        self.assertEqual(raised.exception.name, wf.BAD_MODE)
        # With no deployment file `strict` changes nothing.
        wf.zones_close()
        os.chmod(self.xroot, 0o777)
        ready, _ = self.quiet(lambda: exchange.prepare(
            str(self.control), TID, 5, strict=True))
        self.assertFalse(ready)

    def test_a_scratch_file_takes_its_name_from_a_folder(self):
        worker_dirs.use_deployment(deployment())
        self.assertEqual(worker_dirs.ensure_scratch(deployment()), '')
        name = 'ticket-auto-TST-1-spawn-meta.txt'
        for kind in ('link', 'dir', 'fifo', 'file'):
            with self.subTest(kind=kind):
                self.plant(kind, name, self.scratch)
                _, err = self.quiet(lambda: phase_dispatch._write_scratch(
                    self.scratch / name, 'SESSION_ID=s\n'))
                st = os.lstat(self.scratch / name)
                self.assertTrue(stat.S_ISREG(st.st_mode))
                self.assertEqual(stat.S_IMODE(st.st_mode), 0o640)
                self.assertEqual((self.scratch / name).read_text(),
                                 'SESSION_ID=s\n')
                self.assertEqual(self.victim.read_text(), 'secret')
                os.unlink(self.scratch / name)
        self.assertEqual(len(self.aside(self.scratch)), 1)
        # The start step removes what was moved aside, links inside it
        # unfollowed.
        self.assertEqual(worker_dirs.ensure_scratch(deployment()), '')
        self.assertEqual(os.listdir(self.scratch), [])
        self.assertEqual(self.victim.read_text(), 'secret')

    def test_a_scratch_name_that_stays_taken_holds_the_ticket(self):
        from fleetd import spawn_hold, spawner_client
        worker_dirs.use_deployment(deployment())
        worker_dirs.ensure_scratch(deployment())
        name = 'ticket-auto-TST-1-spawn-meta.txt'
        real = wf.set_aside

        def again(dirfd, each):
            got = real(dirfd, each)
            os.mkdir(each, dir_fd=dirfd)
            return got
        self.plant('dir', name, self.scratch)
        with mock.patch.object(wf, 'set_aside', side_effect=again):
            with self.assertRaises(spawner_client.SpawnerError) as raised:
                self.quiet(lambda: phase_dispatch._write_scratch(
                    self.scratch / name, 'x'))
        self.assertEqual(raised.exception.code,
                         spawn_hold.SCRATCH_NAME_TAKEN)
        self.assertEqual(raised.exception.detail, name)
        holds = spawn_hold.SpawnHolds(None, trusted=False)
        holds.refused(TID, raised.exception.code, raised.exception.detail)
        text = spawn_hold.notice_text(TID, holds._rows[TID])
        self.assertIn(name, text)
        self.assertIn('scratch directory', text)
        self.assertNotIn('spawner refuses', text)
        # The supervisor's identity step lets this one failure stop the
        # spawn (it runs before the worker exists) and no other.
        spawn = mock.Mock(phase='IMPLEMENT')
        with mock.patch.object(phase_dispatch, 'write_spawn_meta',
                               side_effect=raised.exception):
            with self.assertRaises(spawner_client.SpawnerError):
                sup_mod._phase_write_identity(TID, spawn, 's')
        with mock.patch.object(phase_dispatch, 'write_spawn_meta',
                               side_effect=OSError('disk')):
            self.quiet(lambda: sup_mod._phase_write_identity(TID, spawn, 's'))

    def test_nothing_is_moved_in_a_folder_of_another_user_or_without_zones(
            self):
        path = self.plant('dir', 'gen5-hook.json')
        fd = os.open(self.folder, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        with mock.patch.object(wf, '_own_folder', return_value=False):
            got, _ = self.quiet(lambda: wf.write_atomic(
                fd, 'gen5-hook.json', 'x'))
            self.assertEqual((got.ok, got.reason), (False, wf.NOT_REGULAR))
            self.assertFalse(wf.remove(fd, 'gen5-hook.json').ok)
            wf.sweep_aside(fd)
        wf.zones_close()
        got, _ = self.quiet(lambda: wf.write_atomic(fd, 'gen5-hook.json', 'x'))
        self.assertEqual((got.ok, got.reason), (False, wf.NOT_REGULAR))
        self.assertFalse(wf.remove(fd, 'gen5-hook.json').ok)
        self.assertFalse(wf.set_aside(fd, 'gen5-hook.json').ok)
        self.assertTrue(path.is_dir())
        self.assertEqual(self.aside(), [])

    def test_the_sweep_touches_only_its_own_prefix_and_follows_no_link(self):
        outside = self.top / 'outside'
        outside.mkdir()
        (outside / 'keep').write_text('k')
        (self.folder / 'bgpids.txt').write_text('1')
        aside = self.folder / (wf.ASIDE_PREFIX + 'abc.x')
        aside.mkdir()
        os.symlink(outside, aside / 'link')
        (aside / 'f').write_text('')
        os.symlink(outside, self.folder / (wf.ASIDE_PREFIX + 'def.y'))
        fd = os.open(self.folder, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        wf.sweep_aside(fd)
        self.assertEqual(os.listdir(self.folder), ['bgpids.txt'])
        self.assertEqual((outside / 'keep').read_text(), 'k')


# ── What control places for a worker (control-enforcement E3) ───────────────

class Placed(_Base):
    """`exchange.place` with a two-user deployment's folders: the copy of the
    approved plan, the facts and the answers."""

    PLAN = {'change/tasks.md': b'- [ ] 1', 'change/specs/a/spec.md': b's',
            'notes.md': b'n'}

    def setUp(self):
        super().setUp()
        self.zones(exchange_root=str(self.xroot))
        exchange.prepare(str(self.control), TID, 1, strict=True)
        self.folder = self.xroot / TID

    def place(self, plan=PLAN, facts='f'):
        return self.quiet(lambda: exchange.place(
            str(self.control), TID, facts, 'a', plan))

    def files(self):
        return {str(p.relative_to(self.folder)): p.read_bytes()
                for p in self.folder.rglob('*')
                if p.is_file() and not p.is_symlink()}

    def whole(self):
        return {f'{TID}.facts': b'f', 'answers.json': b'a',
                **{f'{TID}.plan/{k}': v for k, v in self.PLAN.items()}}

    def test_the_worker_s_group_reads_and_nobody_else_writes(self):
        old = os.umask(0o077)
        self.addCleanup(os.umask, old)
        self.place()
        self.assertEqual(self.files(), self.whole())
        copy = self.folder / f'{TID}.plan'
        for path in (copy, *copy.rglob('*')):
            self.assertEqual(mode_of(path),
                             0o2750 if path.is_dir() else 0o640)
            self.assertEqual(os.lstat(path).st_gid, GID)
        for name in (f'{TID}.facts', 'answers.json'):
            self.assertEqual(mode_of(self.folder / name), 0o640)
        # The sticky bit: the worker cannot rename or remove control's entry.
        self.assertTrue(mode_of(self.folder) & stat.S_ISVTX)

    @unittest.skipUnless(OTHER_GIDS, 'the test user has one group')
    def test_the_workspace_group_or_nothing(self):
        wf.zones_close()
        self.zones(exchange_root=str(self.xroot),
                   workspace_gid=OTHER_GIDS[0])
        fd = os.open(self.folder, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        got, _ = self.quiet(lambda: wf.place_tree(fd, 'x.plan', self.PLAN))
        self.assertEqual((got.ok, got.reason), (False, wf.BAD_OWNER))
        self.assertEqual(self.files(), {})

    def test_what_a_stopped_fleetd_left_is_swept(self):
        # Killed inside `place_tree`: a half folder under a generated name,
        # and inside `write_atomic`: a temporary file.
        with mock.patch.object(wf.os, 'rename', side_effect=KeyboardInterrupt):
            fd = os.open(self.folder, os.O_RDONLY | os.O_DIRECTORY)
            self.addCleanup(os.close, fd)
            with mock.patch.object(wf, 'remove_tree',
                                   return_value=wf._ok()), \
                    self.assertRaises(KeyboardInterrupt):
                wf.place_tree(fd, f'{TID}.plan', self.PLAN)
        (self.folder / f'.{TID}.facts.tmp.1').write_text('half')
        self.assertFalse((self.folder / f'{TID}.plan').exists())
        self.assertEqual(len(os.listdir(self.folder)), 2)
        self.place(plan=None)
        self.assertEqual(sorted(os.listdir(self.folder)),
                         [f'{TID}.facts', 'answers.json'])

    def test_every_name_taken_by_a_folder_with_links(self):
        outside = self.top / 'outside'
        outside.mkdir()
        (outside / 'keep').write_text('k')
        for name in (f'{TID}.plan', f'{TID}.facts', 'answers.json'):
            (self.folder / name / 'in').mkdir(parents=True)
            os.symlink(outside, self.folder / name / 'in' / 'l')
        self.place()
        self.assertEqual(self.files(), self.whole())
        self.assertEqual((outside / 'keep').read_text(), 'k')

    def test_place_tree_itself_replaces_what_is_there(self):
        fd = os.open(self.folder, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        for files in (self.PLAN, {'simple-fix.md': b'x'}):
            self.assertTrue(wf.place_tree(fd, 'p', files).ok)
            self.assertEqual(self.files(),
                             {f'p/{k}': v for k, v in files.items()})

    def test_a_folder_control_does_not_own_gets_nothing(self):
        with mock.patch.object(wf, '_own_folder', return_value=False), \
                self.assertRaises(exchange.NotReady):
            self.place()
        self.assertEqual(self.files(), {})

    def test_no_path_leads_out(self):
        fd = os.open(self.folder, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, fd)
        for path in ('../x', '/x', 'a//b', '.', 'a/../../x', ''):
            got = wf.place_tree(fd, 'p', {'ok.md': b'1', path: b'2'})
            self.assertEqual((path, got.ok), (path, False))
        self.assertFalse(wf.remove_tree(fd, '../control').ok)
        self.assertTrue(self.control.is_dir())
        self.assertEqual(os.listdir(self.folder), [])


# ── One function makes a ticket's folder ────────────────────────────────────

class OneMaker(_Base):
    """`wz_mkdir` of a control-run script (`make_shared_dir_path`) and
    fleetd's own `exchange.prepare` make the same folder."""

    def setUp(self):
        super().setUp()
        self.zones(exchange_root=str(self.xroot))

    def test_a_script_makes_the_ticket_folder_with_its_shape(self):
        for mask in (0o007, 0o022, 0o077):
            with self.subTest(umask=oct(mask)):
                old = os.umask(mask)
                try:
                    got = wf.make_shared_dir_path(self.xroot / f'T-{mask}')
                finally:
                    os.umask(old)
                self.assertTrue(got.ok, got.reason)
                self.assertEqual(mode_of(self.xroot / f'T-{mask}'), 0o3770)
        # fleetd's prepare then finds the folder it would have made.
        ready, err = self.quiet(lambda: exchange.prepare(
            str(self.control), 'T-7', 2, strict=True))
        self.assertTrue(ready)
        self.assertEqual(err, '')

    def test_exchange_and_the_script_call_the_same_function(self):
        with mock.patch.object(wf, 'open_ticket_folder',
                               wraps=wf.open_ticket_folder) as one:
            wf.make_shared_dir_path(self.xroot / 'T-1')
            self.quiet(lambda: exchange.prepare(str(self.control), 'T-2', 1))
        self.assertEqual([c.args[1] for c in one.call_args_list],
                         ['T-1', 'T-2'])

    def test_a_root_without_its_shape_makes_nothing(self):
        os.chmod(self.xroot, 0o755)
        got, err = self.quiet(
            lambda: wf.make_shared_dir_path(self.xroot / 'T-1'))
        self.assertEqual((got.ok, got.reason), (False, wf.BAD_MODE))
        self.assertFalse((self.xroot / 'T-1').exists())
        self.assertIn('mkdir refused (bad-mode)', err)

    def test_the_root_itself_is_never_made(self):
        self.assertTrue(wf.make_shared_dir_path(self.xroot).ok)
        self.assertEqual(mode_of(self.xroot), 0o711)

    def test_without_the_root_named_nothing_changes(self):
        self.zones()
        self.assertIsNone(wf._ZONES.exchange)

    def test_open_worker_zones_names_the_exchange_root(self):
        control_state.open_worker_zones(deployment(), str(self.control))
        self.assertEqual(wf._ZONES.exchange, wf._parts(self.xroot))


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

    def test_an_env_file_of_another_owner_is_not_read(self):
        path = self.xroot / f'ticket-auto-{TID}-env.sh'
        path.write_text('export REPOS_ROOT="/evil"\n')
        os.chmod(path, 0o640)
        read = lambda: phase_dispatch._parse_env_file(str(path))  # noqa: E731
        # No deployment file: any readable file, as before.
        self.assertEqual(read(), {'REPOS_ROOT': '/evil'})
        # Control's own file.
        self.zones()
        self.assertEqual(read(), {'REPOS_ROOT': '/evil'})
        # The same file when control is somebody else: the worker made it.
        wf.zones_open([str(self.xroot)], str(self.control), UID,
                      control_uid=UID + 1, trusted={UID}, workspace_gid=GID)
        got, err = self.quiet(read)
        self.assertEqual(got, {})
        self.assertIn('bad-owner', err)
        self.assertNotIn('/evil', err)
        self.assertEqual(wf.unreadable().get(str(path)), wf.BAD_OWNER)
        # Control's next good read clears the note.
        self.zones()
        self.assertEqual(read(), {'REPOS_ROOT': '/evil'})
        self.assertNotIn(str(path), wf.unreadable())

    def test_an_env_file_others_may_write_is_not_read(self):
        path = self.xroot / f'ticket-auto-{TID}-env.sh'
        path.write_text('export REPOS_ROOT="/repos"\n')
        want = {'REPOS_ROOT': '/repos'}
        for mode in (0o660, 0o620, 0o602, 0o666):
            with self.subTest(mode=oct(mode)):
                os.chmod(path, mode)
                wf.zones_close()
                self.assertEqual(
                    phase_dispatch._parse_env_file(str(path)), want)
                self.zones()
                got, err = self.quiet(
                    lambda: phase_dispatch._parse_env_file(str(path)))
                self.assertEqual(got, {})
                self.assertEqual(wf.unreadable().get(str(path)), wf.BAD_MODE)
                wf._reported.clear()
        for mode in (0o640, 0o600):
            os.chmod(path, mode)
            self.assertEqual(phase_dispatch._parse_env_file(str(path)), want)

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

    def test_evaluate_reports_the_item(self):
        facts = assurance.Facts(
            euid=UID, phase_dispatch=True,
            worker_env_mode=('allowlist', True), dashboard_auth_off=False,
            control_token=True, control_dir=True, script_root='',
            spawner='', probe='', helper_env='', listen='',
            worker_dirs='EXCHANGE_ROOT_BAD_MODE', control_git='')
        items = assurance.evaluate(deployment(dashboard_auth='required'),
                                   facts)
        self.assertEqual([i.id for i in items], list(assurance.ITEMS))
        self.assertEqual(items[-3], assurance.Item(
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

    def test_a_start_is_refused_with_the_file_named(self):
        from fleetd import spawn_hold, spawner_client
        self.sup(deployment())
        self.spawn(session_id='s')            # the folder is made
        (self.xroot / TID / 'gen4-hook.json').mkdir()
        with mock.patch.object(wf, 'set_aside',
                               return_value=wf.Result(False, None, wf.ERROR)):
            with self.assertRaises(spawner_client.SpawnerError) as raised:
                with contextlib.redirect_stderr(io.StringIO()):
                    sup_mod.spawn_worker(TID, 4, str(self.control),
                                         cmd_override=['true'])
        self.assertEqual((raised.exception.code, raised.exception.detail),
                         (spawn_hold.EXCHANGE_NAME_TAKEN, 'gen4-hook.json'))
        # fleetd's own copy of the record, in the control directory: the
        # same hold, and its notice names that directory.
        (self.xroot / TID / 'gen4-hook.json').rmdir()
        copy = exchange.accepted_path(str(self.control), TID, 4)
        with mock.patch.object(wf, 'remove_path',
                               return_value=wf.Result(False, None, wf.ERROR)):
            with self.assertRaises(spawner_client.SpawnerError) as raised:
                with contextlib.redirect_stderr(io.StringIO()):
                    sup_mod.spawn_worker(TID, 4, str(self.control),
                                         cmd_override=['true'])
        self.assertEqual((raised.exception.code, raised.exception.detail),
                         (spawn_hold.EXCHANGE_NAME_TAKEN, copy.name))
        self.assertTrue(copy.name.endswith(spawn_hold.ACCEPTED_COPY_END))
        said = spawn_hold.notice_text(TID, {
            'code': raised.exception.code, 'detail': copy.name})
        self.assertIn(f'`{copy.name}` in its control directory', said)
        self.assertNotIn('exchange folder', said)
        self.assertNotIn('another user', said)
        self.assertIn('tries again', said)
        said = spawn_hold.notice_text(TID, {
            'code': spawn_hold.EXCHANGE_NAME_TAKEN,
            'detail': 'gen4-hook.json'})
        self.assertIn('`gen4-hook.json` in the exchange folder', said)
        self.assertIn('another user', said)
        started = len(self.backend.specs)
        os.chmod(self.xroot, 0o755)
        with self.assertRaises(spawner_client.SpawnerError) as raised:
            with contextlib.redirect_stderr(io.StringIO()):
                sup_mod.spawn_worker(TID, 5, str(self.control),
                                     cmd_override=['true'])
        self.assertEqual((raised.exception.code, raised.exception.detail),
                         (spawn_hold.EXCHANGE_NOT_READY, 'bad-mode'))
        self.assertEqual(len(self.backend.specs), started)
        os.chmod(self.xroot, 0o711)
        # Moved aside when it can be: the worker starts.
        env = self.spawn(session_id='s2')
        self.assertEqual(env['FLEET_WORKER_SESSION_ID'], 's2')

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

    def test_a_leftover_hook_identity_never_reaches_a_worker(self):
        # A copy in fleetd's own environment (fleetd started from inside a
        # worker's shell, say) would switch the Stop hooks of every worker
        # to an identity that is not theirs. Both modes.
        for mode in ('inherit', 'allowlist'):
            with self.subTest(mode=mode):
                os.environ['FLEET_WORKER_ENV_MODE'] = mode
                os.environ['FLEET_WORKER_SESSION_ID'] = 'stale-session'
                os.environ['FLEET_TICKET_ID'] = 'STALE-1'
                self.sup()
                env = self.spawn(session_id='sess-1')
                self.assertNotIn('FLEET_WORKER_SESSION_ID', env)
                self.assertNotIn('FLEET_TICKET_ID', env)
                env = self.spawn(session_id='sess-1', phase='IMPLEMENT',
                                 extra_env={'FLEET_TICKET_ID': TID})
                self.assertEqual(env['FLEET_TICKET_ID'], TID)
                self.assertNotIn('FLEET_WORKER_SESSION_ID', env)
                env = self.spawn(kind=sb.KIND_SIDECAR)
                self.assertNotIn('FLEET_WORKER_SESSION_ID', env)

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
