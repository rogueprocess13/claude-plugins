"""Worker zones walked by descriptor, and the hardened writer's rules for a
two-user deployment (two-user-split, slice P3).

Run: python3 -m pytest fleet-controller/fleetd/tests/test_worker_zone.py -v

`test_worker_file.py` holds the rules with no deployment file and is
unchanged. Here `zones_open` is called, as fleetd does only in a two-user
deployment. Each walk test runs twice: with `openat2` (skipped where the
kernel or a seccomp filter has none) and component by component.

Programme tests: T06 (a control-read file reached through a planted link)
and T79 (a replaced manifest), extended to a parent folder that is a link or
is swapped for one.

One Linux user runs the tests, so "the worker" is this user and a foreign
owner is a user id this user is not; what needs two real users is checked on
the built image.
"""
import contextlib
import io
import json
import os
import signal
import stat
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import assurance  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import exchange  # noqa: E402
from fleetd import worker_dirs  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import helper  # noqa: E402
from fleetd import log_dir as log_dir_mod  # noqa: E402
from fleetd import log_hold  # noqa: E402
from fleetd import observer  # noqa: E402
from fleetd import openat2  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402
from fleetd import pusher  # noqa: E402
from fleetd import spawn_backend  # noqa: E402
from fleetd import supervisor as sup  # noqa: E402
from fleetd import terminal_decision  # noqa: E402
from fleetd import worker_file as wf  # noqa: E402

TID = 'TST-1'
UID = os.getuid()
OTHER = UID + 1
SECRET = 'a control file a worker wants read or changed\n'


def mode_of(path):
    return stat.S_IMODE(os.stat(path).st_mode)


@contextlib.contextmanager
def umask(value):
    old = os.umask(value)
    try:
        yield
    finally:
        os.umask(old)


class _Alarm:
    def __enter__(self):
        def late(signum, frame):
            raise AssertionError('the call blocked')
        self._old = signal.signal(signal.SIGALRM, late)
        signal.alarm(20)

    def __exit__(self, *exc):
        signal.alarm(0)
        signal.signal(signal.SIGALRM, self._old)
        return False


class _Zone(unittest.TestCase):
    """<tmp>/zone is the worker's folder, <tmp>/control is control's."""

    use_openat2 = False

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(wf.zones_close)
        self.top = Path(os.path.realpath(tmp.name))
        self.zone = self.top / 'zone'
        self.control = self.top / 'control'
        self.logs = self.zone / 'project' / 'logs'
        self.logs.mkdir(parents=True)
        for folder in (self.zone, self.zone / 'project', self.logs):
            os.chmod(folder, 0o755)   # whatever the umask of the test run
        self.control.mkdir(mode=0o700)
        self.secret = self.control / 'secret.log'
        self.secret.write_text(SECRET)
        wf._reported.clear()
        wf._warned.clear()
        wf._unreadable.clear()
        wf._append_refused.clear()

    def open(self, worker_uid=UID, roots=None, **options):
        options.setdefault('use_openat2', self.use_openat2)
        wf.zones_open([self.zone] if roots is None else roots, self.control,
                      worker_uid, **options)

    def quiet(self, call):
        err = io.StringIO()
        with contextlib.redirect_stderr(err), _Alarm():
            got = call()
        return got, err.getvalue()

    def swap(self, folder, target):
        """The worker moves its folder away and puts a link in its place."""
        os.rename(folder, str(folder) + '.moved')
        os.symlink(target, folder)


class Walk(_Zone):
    """The walk itself: the same answer from both ways."""

    def setUp(self):
        super().setUp()
        self.root = os.open(self.zone, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.root)

    def walk(self, *parts):
        return wf.walk(self.root, parts, self.use_openat2)

    def test_a_real_folder(self):
        fd = self.walk('project', 'logs')
        self.addCleanup(os.close, fd)
        self.assertEqual(os.fstat(fd).st_ino, os.stat(self.logs).st_ino)
        self.assertFalse(os.get_inheritable(fd))

    def test_the_root_itself(self):
        fd = self.walk()
        self.addCleanup(os.close, fd)
        self.assertEqual(os.fstat(fd).st_ino, os.stat(self.zone).st_ino)

    def test_a_link_at_any_component_is_refused(self):
        os.symlink(self.control, self.zone / 'a')
        os.symlink('project', self.zone / 'b')   # inside the zone
        os.symlink(self.control, self.zone / 'project' / 'c')
        os.symlink('nowhere', self.zone / 'd')
        for parts in (('a',), ('b',), ('b', 'logs'), ('project', 'c'),
                      ('a', 'x'), ('d',)):
            with self.subTest(parts=parts):
                with self.assertRaises(OSError) as caught:
                    self.walk(*parts)
                self.assertEqual(wf._reason(caught.exception), wf.LINK)

    def test_absent_and_not_a_folder(self):
        (self.zone / 'file').write_text('x')
        for parts, reason in ((('nope',), wf.ABSENT),
                              (('nope', 'x'), wf.ABSENT),
                              (('file',), wf.NOT_DIRECTORY),
                              (('file', 'x'), wf.NOT_DIRECTORY)):
            with self.subTest(parts=parts):
                with self.assertRaises(OSError) as caught:
                    self.walk(*parts)
                self.assertEqual(wf._reason(caught.exception), reason)

    def test_names_that_leave_the_tree_are_refused(self):
        for part in ('..', '.', '', 'a/b', 'a\0b'):
            with self.subTest(part=part):
                with self.assertRaises(OSError) as caught:
                    self.walk('project', part)
                self.assertEqual(wf._reason(caught.exception), wf.BAD_NAME)

    def test_no_descriptor_is_left_open(self):
        os.symlink(self.control, self.logs / 'x')
        before = len(os.listdir('/proc/self/fd'))
        for _ in range(20):
            os.close(self.walk('project', 'logs'))
            with self.assertRaises(OSError):
                self.walk('project', 'logs', 'x', 'y')
        self.assertEqual(len(os.listdir('/proc/self/fd')), before)


class Roots(_Zone):

    def anchors(self):
        return ['/' + '/'.join(a[0]) for a in wf._ZONES.anchors]

    def test_the_root_is_the_deepest_folder_only_control_can_replace(self):
        # Every folder is this user's, so with it trusted the root is the
        # configured folder itself.
        self.open(roots=[self.logs])
        self.assertIn(str(self.logs), self.anchors())

    def test_a_folder_of_another_user_is_walked_at_each_use(self):
        self.open(roots=[self.logs], trusted={0})
        self.assertFalse([a for a in self.anchors()
                          if a.startswith(str(self.top))])
        (self.logs / 'a.log').write_text('x\n')
        self.assertEqual(wf.log_lines(self.logs / 'a.log'), ['x'])

    def test_below_a_group_writable_folder_nothing_is_kept(self):
        # `project/` is 2775: a member of its group can rename `logs`.
        os.chmod(self.zone / 'project', 0o2775)
        self.open(roots=[self.logs])
        self.assertIn(str(self.zone / 'project'), self.anchors())
        self.assertNotIn(str(self.logs), self.anchors())

    def test_a_sticky_folder_keeps_its_control_owned_entry(self):
        os.chmod(self.zone / 'project', 0o3775)
        self.open(roots=[self.logs])
        self.assertIn(str(self.logs), self.anchors())

    def test_a_link_or_an_absent_folder_ends_the_root(self):
        os.symlink(self.control, self.zone / 'linked')
        self.open(roots=[self.zone / 'linked' / 'x', self.zone / 'later'])
        self.assertIn(str(self.zone), self.anchors())
        got, _ = self.quiet(lambda: wf.read_one_shot_path(
            self.zone / 'linked' / 'secret.log'))
        self.assertEqual(got.reason, wf.LINK)
        # A folder made later is found.
        (self.zone / 'later').mkdir()
        (self.zone / 'later' / 'a').write_text('x')
        self.assertEqual(
            wf.read_one_shot_path(self.zone / 'later' / 'a').data, b'x')

    def test_a_replaced_root_is_refused_until_it_is_back(self):
        (self.zone / 'a').write_text('x')
        self.open()
        self.swap(self.zone, self.control)
        got, _ = self.quiet(lambda: wf.read_one_shot_path(
            self.zone / 'secret.log'))
        self.assertEqual(got.reason, wf.ROOT_REPLACED)
        os.unlink(self.zone)
        self.zone.mkdir()
        got, _ = self.quiet(lambda: wf.write_atomic_path(
            self.zone / 'a', 'y'))
        self.assertEqual(got.reason, wf.ROOT_REPLACED)
        self.assertEqual(os.listdir(self.zone), [])
        os.rmdir(self.zone)
        os.rename(str(self.zone) + '.moved', self.zone)
        self.assertEqual(wf.read_one_shot_path(self.zone / 'a').data, b'x')

    def test_the_control_folder_is_opened_as_before(self):
        link = self.top / 'control-link'
        os.symlink(self.control, link)
        wf.zones_open([self.zone], link, UID,
                      use_openat2=self.use_openat2)
        self.assertTrue(wf.append_line_path(link / 'new.log', 'x\n').ok)
        self.assertEqual((self.control / 'new.log').read_text(), 'x\n')

    def test_a_path_in_no_zone_is_walked_too(self):
        elsewhere = self.top / 'elsewhere'
        os.symlink(self.control, elsewhere)
        self.open()
        got, _ = self.quiet(lambda: wf.read_one_shot_path(
            elsewhere / 'secret.log'))
        self.assertEqual(got.reason, wf.LINK)

    def test_a_dotted_path_into_control_is_control_and_out_is_a_zone(self):
        os.symlink(self.control, self.zone / 'out')
        self.open()
        got, _ = self.quiet(lambda: wf.read_one_shot_path(
            f'{self.control}/../zone/out/secret.log'))
        self.assertEqual(got.reason, wf.LINK)

    def test_dots_behind_a_link_never_lead_back_to_the_worker(self):
        # By its text this path is control's; as written it goes through
        # the worker's link into the worker's own tree.
        name = self.control.name
        planted = self.zone / 'x' / name
        (planted / 'sub').mkdir(parents=True)
        (planted / 'f').write_text('planted')
        (self.control / 'f').write_text('real')
        os.symlink(planted / 'sub', self.zone / 'link')
        for path in (f'{self.zone}/link/../../{name}/f',
                     f'{self.zone}/link/../../{name}/./f'):
            with self.subTest(path=path):
                self.open()
                self.assertFalse(wf._in_zone(path))
                # As written, the kernel would follow the link.
                wf.zones_close()
                followed = wf.read_one_shot_path(path)
                self.open()
                got = wf.read_one_shot_path(path)
                self.assertEqual(got.data, b'real')
                self.assertEqual(wf.log_text_path(path).data, 'real')
                self.assertTrue(wf.probe_log_path(path).ok)
                self.assertNotEqual(followed.data, b'real')
                self.assertTrue(wf.write_atomic_path(path, 'real').ok)
                self.assertEqual((planted / 'f').read_text(), 'planted')
        root = wf.open_root(f'{self.zone}/link/../../{name}', private=True)
        self.assertTrue(root.ok)
        self.assertTrue(os.path.samestat(os.fstat(root.data),
                                         os.stat(self.control)))
        os.close(root.data)

    def test_open_root_walks_and_takes_the_workers_folder(self):
        os.symlink(self.zone / 'project', self.zone / 'p')
        self.open()
        self.assertEqual(wf.open_root(self.zone / 'p' / 'logs').reason,
                         wf.LINK)
        opened = wf.open_root(self.logs)
        self.assertTrue(opened.ok)
        os.close(opened.data)
        wf.zones_open([self.zone], self.control, UID, control_uid=OTHER,
                      use_openat2=self.use_openat2)
        with mock.patch.object(os, 'geteuid', return_value=OTHER):
            opened = wf.open_root(self.logs)
            self.assertTrue(opened.ok)
            os.close(opened.data)
            self.assertEqual(
                wf.open_root(self.control, private=True).reason,
                wf.BAD_OWNER)


class Reads(_Zone):
    """T06: a file control reads, reached through a linked or swapped
    parent folder. The reader refuses and logs."""

    READERS = {
        'one-shot': wf.read_one_shot_path,
        'text': wf.read_text_path,
        'json': wf.read_json_path,
        'tail': wf.read_tail_text_path,
        'capture': wf.read_capture_text_path,
        'log text': wf.log_text_path,
        'log lines': wf.log_lines_path,
        'probe': wf.probe_log_path,
    }

    def test_an_ordinary_file_reads_as_before(self):
        path = self.logs / 'a.log'
        path.write_text('{"a": 1}\n')
        before = {k: r(path) for k, r in self.READERS.items()}
        self.open()
        self.assertEqual({k: r(path) for k, r in self.READERS.items()},
                         before)
        self.assertTrue(all(r.ok for r in before.values()))

    def test_a_linked_parent_is_refused_by_every_reader(self):
        self.open()
        self.swap(self.logs, self.control)
        for kind, read in self.READERS.items():
            with self.subTest(kind=kind):
                got, _ = self.quiet(lambda: read(self.logs / 'secret.log'))
                self.assertFalse(got.ok)
                self.assertEqual(got.reason, wf.LINK)

    def test_a_linked_grandparent_is_refused_and_logged_once(self):
        self.open()
        (self.control / 'logs').mkdir()
        (self.control / 'logs' / 'a.log').write_text(SECRET)
        self.swap(self.zone / 'project', self.control)
        path = self.logs / 'a.log'
        (first, second), err = self.quiet(
            lambda: (wf.log_lines(path), wf.log_lines(path)))
        self.assertEqual((first, second), ([], []))
        self.assertEqual(err.splitlines(),
                         [f'fleetd: log read refused (link): {path}'])
        # The ticket of the file is then held (LOG_UNREADABLE).
        self.assertEqual(wf.unreadable(), {str(path): wf.LINK})

    def test_a_parent_linked_to_the_devices_is_refused(self):
        self.open()
        self.swap(self.logs, '/dev')
        got, _ = self.quiet(
            lambda: wf.read_one_shot_path(self.logs / 'zero'))
        self.assertEqual(got.reason, wf.LINK)

    def test_a_swap_while_fleetd_reads_never_shows_the_other_file(self):
        self.open()
        (self.logs / 'secret.log').write_text('mine\n')
        moved, link = str(self.logs) + '.moved', str(self.logs) + '.link'
        os.symlink(self.control, link)
        stop = threading.Event()

        def flip():
            while not stop.is_set():
                os.rename(self.logs, moved)
                os.rename(link, self.logs)
                os.rename(self.logs, link)
                os.rename(moved, self.logs)

        worker = threading.Thread(target=flip)
        worker.start()
        seen = set()
        try:
            for _ in range(3000):
                got = wf.read_one_shot_path(self.logs / 'secret.log')
                seen.add(got.data if got.ok else got.reason)
        finally:
            stop.set()
            worker.join()
        self.assertIn(b'mine\n', seen)
        self.assertLessEqual(
            seen, {b'mine\n', wf.LINK, wf.ABSENT, wf.NOT_DIRECTORY}, seen)

    def test_a_kept_folder_of_a_pass_was_walked(self):
        self.open()
        self.swap(self.logs, self.control)
        with wf.dir_pass():
            for _ in range(2):
                got, _err = self.quiet(
                    lambda: wf.read_one_shot_path(self.logs / 'secret.log'))
                self.assertEqual(got.reason, wf.LINK)


class Manifest(_Zone):
    """T79, the parent folder replaced: the manifest reads as "not
    confirmed" and fleetd does not block."""

    def setUp(self):
        super().setUp()
        self.planner = self.zone / '.ticket-auto' / TID / 'planner'
        self.planner.mkdir(parents=True)
        self.manifest = self.planner / 'manifest.json'
        self.manifest.write_text(json.dumps({'stage': 'Ready'}))
        forged = self.control / 'planner'
        forged.mkdir()
        (forged / 'manifest.json').write_text(json.dumps({'stage': 'Done'}))
        self.lib = self.top / 'lib'
        self.lib.mkdir()
        (self.lib / 'manifest-read.sh').write_text(
            'get_ticket_manifest_path() { printf "%s\\n" "'
            + str(self.manifest) + '"; }\n')

    def read(self):
        return self.quiet(lambda: gate_hold._read_ticket_manifest(
            TID, lib_dir=self.lib))

    def test_ordinary(self):
        self.open()
        self.assertEqual(self.read(), ({'stage': 'Ready'}, ''))

    def test_parent_swapped_for_a_link(self):
        self.open()
        self.swap(self.planner, self.control / 'planner')
        got, err = self.read()
        self.assertIsNone(got)
        self.assertIn('manifest read refused (link)', err)
        # The same swap with no deployment file is followed, as before.
        wf.zones_close()
        self.assertEqual(self.read()[0], {'stage': 'Done'})

    def test_parent_swapped_for_a_fifo_or_a_file(self):
        self.open()
        for make in (os.mkfifo, lambda p: Path(p).write_text('x')):
            os.rename(self.planner, str(self.planner) + '.moved')
            make(self.planner)
            got, err = self.read()
            self.assertIsNone(got)
            self.assertIn('not-directory', err)
            wf._reported.clear()
            os.unlink(self.planner)
            os.rename(str(self.planner) + '.moved', self.planner)

    def test_fifo_and_huge_manifest(self):
        self.open()
        self.manifest.unlink()
        os.mkfifo(self.manifest)
        self.assertIsNone(self.read()[0])
        self.manifest.unlink()
        with open(self.manifest, 'wb') as fh:
            fh.truncate(wf.ONE_SHOT_LIMIT + 1)
        self.assertIsNone(self.read()[0])


class Replace(_Zone):
    """A file control owns: created or replaced, with an explicit mode."""

    def test_the_mode_is_never_group_or_world_writable(self):
        self.open()
        for mask in (0o000, 0o007, 0o077):
            for asked, want in ((0o640, 0o640), (0o644, 0o644),
                                (0o666, 0o644), (0o660, 0o640),
                                (0o777, 0o644), (0o600, 0o600)):
                for write in (wf.write_atomic_path, wf.create_new_path):
                    with self.subTest(mask=oct(mask), asked=oct(asked),
                                      write=write.__name__):
                        path = self.logs / 'f'
                        with umask(mask):
                            self.assertTrue(write(path, 'x', asked).ok)
                        self.assertEqual(mode_of(path), want)
                        self.assertEqual(path.read_text(), 'x')
                        path.unlink()
        self.assertEqual(os.listdir(self.logs), [])

    def test_the_new_file_is_never_open_to_the_group(self):
        # A worker that opens the file before its mode is set keeps a
        # writable descriptor of the finished file.
        self.open()
        modes = []
        real = os.open

        def seen(path, flags, mode=0o777, **kw):
            fd = real(path, flags, mode, **kw)
            if flags & os.O_CREAT:
                modes.append(stat.S_IMODE(os.fstat(fd).st_mode))
            return fd

        with umask(0o007), mock.patch.object(os, 'open', seen):
            self.assertTrue(wf.create_new_path(self.logs / 'a', 'x').ok)
            self.assertTrue(wf.write_atomic_path(
                self.logs / 'b', 'x', 0o666).ok)
            self.assertTrue(wf.append_control_file_path(
                self.logs / 'c', 'x', 0o666).ok)
        self.assertEqual(modes, [0o600] * 3)
        self.assertEqual(mode_of(self.logs / 'a'), 0o644)

    def test_a_planted_name_is_replaced_and_never_written_through(self):
        self.open()
        path = self.logs / 'f'
        os.symlink(self.secret, path)
        self.assertTrue(wf.write_atomic_path(path, 'x').ok)
        self.assertFalse(path.is_symlink())
        self.assertEqual(self.secret.read_text(), SECRET)
        path.unlink()
        os.symlink(self.secret, path)
        self.assertEqual(wf.create_new_path(path, 'x').reason, 'exists')
        self.assertEqual(self.secret.read_text(), SECRET)

    def test_a_linked_parent_is_refused_by_every_writer(self):
        self.open()
        self.swap(self.logs, self.control)
        path = self.logs / 'secret.log'
        before = sorted(os.listdir(self.control))
        for write in (lambda: wf.write_atomic_path(path, 'x'),
                      lambda: wf.create_new_path(self.logs / 'new', 'x'),
                      lambda: wf.append_line_path(path, 'x'),
                      lambda: wf.append_control_file_path(path, 'x'),
                      lambda: wf.open_lock_path(self.logs / 'new'),
                      lambda: wf.remove_path(path)):
            wf._reported.clear()
            got, err = self.quiet(write)
            self.assertEqual(got.reason, wf.LINK)
            self.assertIn('refused (parent folder: link)', err)
        self.assertEqual(sorted(os.listdir(self.control)), before)
        self.assertEqual(self.secret.read_text(), SECRET)

    def test_a_file_that_is_not_controls_is_not_put_in_place(self):
        self.open()
        path = self.logs / 'f'
        path.write_text('old')
        real = os.fstat

        def foreign(fd):
            st = list(real(fd))
            st[stat.ST_UID] = OTHER
            return os.stat_result(st)

        dirfd = os.open(self.logs, os.O_RDONLY)
        self.addCleanup(os.close, dirfd)
        with mock.patch.object(os, 'fstat', foreign):
            got, err = self.quiet(lambda: wf.write_atomic(dirfd, 'f', 'new'))
        self.assertEqual(got.reason, wf.BAD_OWNER)
        self.assertIn('bad-owner', err)
        self.assertEqual(path.read_text(), 'old')
        self.assertEqual(os.listdir(self.logs), ['f'])

    def test_the_folder_must_have_a_known_owner_and_be_closed(self):
        self.open(control_uid=UID, worker_uid=UID)
        os.chmod(self.logs, 0o777)
        got, _ = self.quiet(
            lambda: wf.write_atomic_path(self.logs / 'f', 'x'))
        self.assertEqual(got.reason, wf.BAD_MODE)
        os.chmod(self.logs, 0o1777)
        self.assertTrue(wf.write_atomic_path(self.logs / 'f', 'x').ok)
        os.chmod(self.logs, 0o3770)
        self.assertTrue(wf.write_atomic_path(self.logs / 'f', 'x').ok)
        # Neither root, control nor the worker.
        wf.zones_open([self.zone], self.control, OTHER, control_uid=OTHER,
                      trusted={0}, use_openat2=self.use_openat2)
        got, _ = self.quiet(
            lambda: wf.write_atomic_path(self.logs / 'f', 'x'))
        self.assertEqual(got.reason, wf.BAD_OWNER)

    def test_a_swap_while_fleetd_writes_never_reaches_the_other_folder(self):
        self.open()
        moved, link = str(self.logs) + '.moved', str(self.logs) + '.link'
        os.symlink(self.control, link)
        stop = threading.Event()

        def flip():
            flips = 0
            while not stop.is_set():
                os.rename(self.logs, moved)
                os.rename(link, self.logs)
                os.rename(self.logs, link)
                os.rename(moved, self.logs)
                flips += 1
                if flips % 8 == 0:
                    # The real folder stays a moment, so that a write can
                    # land; every other flip is as fast as it can be.
                    time.sleep(0.002)

        worker = threading.Thread(target=flip)
        worker.start()
        done, end = 0, time.monotonic() + 60
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                done = sum(wf.write_atomic_path(
                    self.logs / 'secret.log', 'mine').ok
                    for _ in range(1500))
                while not done and time.monotonic() < end:
                    done += wf.write_atomic_path(
                        self.logs / 'secret.log', 'mine').ok
        finally:
            stop.set()
            worker.join()
        self.assertGreater(done, 0)
        self.assertEqual(os.listdir(self.control), ['secret.log'])
        self.assertEqual(self.secret.read_text(), SECRET)


class Append(_Zone):
    """A file the worker owns and keeps writing: added to, never made,
    never replaced."""

    def test_appends_in_place(self):
        self.open()
        path = self.logs / 'a.log'
        path.write_text('worker 1\n')
        os.chmod(path, 0o664)
        inode = os.stat(path).st_ino
        with open(path, 'a') as held:   # the worker has it open
            self.assertTrue(wf.append_line_path(path, 'control\n').ok)
            held.write('worker 2\n')
        self.assertEqual(path.read_text(), 'worker 1\ncontrol\nworker 2\n')
        self.assertEqual(os.stat(path).st_ino, inode)
        self.assertEqual(mode_of(path), 0o664)

    def test_an_absent_file_is_not_made(self):
        self.open()
        got, err = self.quiet(
            lambda: wf.append_line_path(self.logs / 'a.log', 'x'))
        self.assertEqual(got.reason, wf.ABSENT)
        self.assertIn('append refused (absent)', err)
        self.assertEqual(os.listdir(self.logs), [])

    def test_only_the_workers_own_regular_file(self):
        path = self.logs / 'a.log'
        path.write_text('x\n')
        # The file is this user's, the worker is another user.
        self.open(worker_uid=OTHER)
        for write in (lambda: wf.append_line_path(path, 'y'),
                      lambda: wf.open_lock_path(path)):
            got, _ = self.quiet(write)
            self.assertEqual(got.reason, wf.BAD_OWNER)
        self.open(worker_uid=None)
        got, _ = self.quiet(lambda: wf.append_line_path(path, 'y'))
        self.assertEqual(got.reason, wf.BAD_OWNER)
        self.assertEqual(path.read_text(), 'x\n')
        self.open()
        path.unlink()
        os.symlink(self.secret, path)
        got, _ = self.quiet(lambda: wf.append_line_path(path, 'y'))
        self.assertEqual(got.reason, wf.LINK)
        path.unlink()
        os.mkfifo(path)
        got, _ = self.quiet(lambda: wf.append_line_path(path, 'y'))
        self.assertEqual(got.reason, wf.NOT_REGULAR)
        self.assertEqual(self.secret.read_text(), SECRET)

    def test_a_descriptor_append_follows_the_same_rule(self):
        self.open()
        dirfd = os.open(self.logs, os.O_RDONLY)
        self.addCleanup(os.close, dirfd)
        got, _ = self.quiet(lambda: wf.append_line(dirfd, 'a', 'x'))
        self.assertEqual(got.reason, wf.ABSENT)

    def test_a_lock_is_the_workers_file(self):
        self.open()
        path = self.logs / 'runs.jsonl.lock'
        path.write_text('')
        got = wf.open_lock_path(path)
        self.assertTrue(got.ok)
        os.close(got.data)

    def test_a_file_control_owns_and_adds_to(self):
        self.open(worker_uid=OTHER)
        path = self.logs / 'events.jsonl'
        with umask(0):
            self.assertTrue(wf.append_control_file_path(path, 'a\n').ok)
            self.assertTrue(wf.append_control_file_path(path, 'b\n').ok)
        self.assertEqual(path.read_text(), 'a\nb\n')
        self.assertEqual(mode_of(path), 0o640)
        # One another user can write is not control's any more.
        os.chmod(path, 0o660)
        got, _ = self.quiet(lambda: wf.append_control_file_path(path, 'c'))
        self.assertEqual(got.reason, wf.BAD_OWNER)
        path.unlink()
        os.symlink(self.secret, path)
        got, _ = self.quiet(lambda: wf.append_control_file_path(path, 'c'))
        self.assertEqual(got.reason, wf.LINK)
        self.assertEqual(self.secret.read_text(), SECRET)


class ControlLog(_Zone):
    """The log control created for a ticket: in the workspace group and
    group-writable. `append_line` adds to it when every condition holds.
    The worker is another user here."""

    def setUp(self):
        super().setUp()
        self.path = self.logs / f'{TID}-pipeline.log'
        self.path.write_text('first\n')
        self.gid = os.stat(self.path).st_gid
        os.chmod(self.path, 0o660)

    def start(self, **over):
        options = {'worker_uid': OTHER, 'workspace_gid': self.gid}
        options.update(over)
        self.open(**options)

    def append(self, path=None):
        wf._reported.clear()
        return self.quiet(
            lambda: wf.append_line_path(path or self.path, 'line\n'))

    def refused(self, reason, path=None):
        got, err = self.append(path)
        self.assertEqual(got.reason, reason)
        self.assertIn(f'append refused ({reason})', err)
        self.assertEqual((path or self.path).read_text(), 'first\n')

    def test_every_condition_holds(self):
        self.start()
        for mode in (0o660, 0o664, 0o620):
            os.chmod(self.path, mode)
            self.assertTrue(self.append()[0].ok)
            self.assertEqual(mode_of(self.path), mode)
        self.assertEqual(self.path.read_text(), 'first\n' + 'line\n' * 3)

    def test_a_second_link(self):
        self.start()
        os.link(self.path, self.logs / 'second')
        self.refused(wf.HARD_LINK)
        os.unlink(self.logs / 'second')
        self.assertTrue(self.append()[0].ok)

    def test_a_refused_append_is_not_said_to_go_on(self):
        self.start()
        os.link(self.path, self.logs / 'second')
        self.assertNotIn('goes on', self.append()[1])
        # The worker's own file: added to, with the warning.
        self.start(worker_uid=UID, control_uid=OTHER, trusted={0, UID})
        got, err = self.append()
        self.assertTrue(got.ok)
        self.assertIn('the write goes on', err)

    def test_the_control_directory_under_another_name(self):
        # The control setting is a link to a folder in the zone: its files
        # are control's own by their other name too.
        inside = self.zone / 'kept' / 'below'
        inside.mkdir(parents=True)
        link = self.top / 'control-link'
        os.symlink(self.zone / 'kept', link)
        for folder in (inside.parent, inside):
            path = folder / 'a.log'
            path.write_text('first\n')
            os.chmod(path, 0o660)
            wf.zones_open([self.zone], link, OTHER, workspace_gid=self.gid,
                          use_openat2=self.use_openat2)
            self.assertTrue(wf._ZONES.configured(path))
            self.refused(wf.BAD_OWNER, path)
        self.assertTrue(self.append()[0].ok)
        # A control directory that is not there yet is nobody's folder.
        wf.zones_open([self.zone], self.top / 'none', OTHER,
                      workspace_gid=self.gid, use_openat2=self.use_openat2)
        self.assertTrue(self.append()[0].ok)

    def test_no_link_left(self):
        st = list(os.stat(self.path))
        st[stat.ST_NLINK] = 0
        self.start()
        self.assertEqual(
            wf._control_log_reason(os.stat_result(st), wf._ZONES), wf.ABSENT)

    def test_another_owner(self):
        # Neither the worker nor control.
        self.start(control_uid=OTHER + 1, trusted={0, UID})
        with mock.patch.object(wf._ZONES, 'owners', {UID}):
            self.refused(wf.BAD_OWNER)

    def test_another_group(self):
        self.start(workspace_gid=self.gid + 1)
        self.refused(wf.BAD_OWNER)

    def test_no_group_in_the_deployment_file(self):
        self.start(workspace_gid=None)
        self.refused(wf.BAD_OWNER)

    def test_each_wrong_mode(self):
        self.start()
        for mode in (0o640, 0o600,                  # not group-writable
                     0o662, 0o666,                  # world-writable
                     0o4660, 0o2660,                # setuid, setgid
                     0o760, 0o670, 0o661):          # execute
            with self.subTest(mode=oct(mode)):
                os.chmod(self.path, mode)
                self.assertEqual(mode_of(self.path), mode)
                self.refused(wf.BAD_MODE)

    def test_not_a_regular_file(self):
        self.start()
        self.path.unlink()
        os.mkfifo(self.path, 0o660)
        self.assertEqual(self.append()[0].reason, wf.NOT_REGULAR)

    def test_outside_every_configured_root(self):
        self.start()
        other = self.top / 'elsewhere.log'
        other.write_text('first\n')
        os.chmod(other, 0o660)
        self.refused(wf.BAD_OWNER, other)

    def test_a_folder_of_the_control_directory_is_no_zone_for_it(self):
        # A configured root inside the control directory is walked, and
        # control's files in it are not logs a worker shares.
        inside = self.control / 'exchange'
        inside.mkdir()
        path = inside / 'a.log'
        path.write_text('first\n')
        os.chmod(path, 0o660)
        self.start(roots=[self.zone, inside])
        self.assertTrue(wf._in_zone(path))
        self.refused(wf.BAD_OWNER, path)

    def test_no_control_directory_known(self):
        wf.zones_open([self.zone], None, OTHER, workspace_gid=self.gid,
                      use_openat2=self.use_openat2)
        self.refused(wf.BAD_OWNER)

    def test_only_the_append_of_a_line_takes_it(self):
        self.start()
        dirfd = os.open(self.logs, os.O_RDONLY)
        self.addCleanup(os.close, dirfd)
        for call in (
                lambda: wf.open_lock_path(self.path),
                lambda: wf.open_lock(dirfd, self.path.name),
                # The descriptor form does not know the path.
                lambda: wf.append_line(dirfd, self.path.name, 'x'),
                lambda: wf.append_control_file_path(self.path, 'x')):
            got, _ = self.quiet(call)
            self.assertEqual(got.reason, wf.BAD_OWNER)
        self.assertEqual(self.path.read_text(), 'first\n')

    def test_with_no_deployment_file_none_of_it_applies(self):
        os.link(self.path, self.logs / 'second')
        os.chmod(self.path, 0o600)
        self.assertTrue(self.append()[0].ok)
        self.assertTrue(wf.probe_log_path(self.path).ok)
        self.assertEqual(wf.append_refused(), {})

    # ── the operator sees a refusal for a second link ──────────────────

    def holds(self):
        return log_hold.LogHolds(
            self.control,
            lambda tid: log_hold.probe_paths(self.path, self.logs, tid),
            lambda: self.logs)

    def test_a_second_link_holds_the_ticket_until_it_is_gone(self):
        self.start()
        holds = self.holds()
        self.assertEqual(holds.check(TID), '')
        os.link(self.path, self.logs / 'second')
        self.assertEqual(holds.check(TID), wf.HARD_LINK)
        self.assertEqual(holds.take_new(),
                         [(TID, wf.HARD_LINK, self.path.name, True)])
        self.assertEqual(holds.check(TID), wf.HARD_LINK)
        os.unlink(self.logs / 'second')
        self.assertEqual(holds.check(TID), '')

    def test_a_link_that_is_gone_again_is_still_told(self):
        self.start()
        holds = self.holds()
        os.link(self.path, self.logs / 'second')
        self.refused(wf.HARD_LINK)
        os.unlink(self.logs / 'second')
        self.assertTrue(wf.probe_log_path(self.path).ok)
        self.assertEqual(holds.noted_tids(), {TID})
        self.assertEqual(holds.check(TID), wf.HARD_LINK)
        self.assertEqual(holds.check(TID), wf.HARD_LINK)
        self.assertEqual(holds.take_new(),
                         [(TID, wf.HARD_LINK, self.path.name, True)])
        self.assertEqual(holds.check(TID), '')
        self.assertEqual(wf.append_refused(), {})

    def test_a_link_to_the_heartbeat_log_is_told_too(self):
        self.start()
        holds = self.holds()
        beat = self.logs / f'{TID}-heartbeat.log'
        beat.write_text('first\n')
        os.chmod(beat, 0o660)
        os.link(beat, self.logs / 'second')
        self.refused(wf.HARD_LINK, beat)
        self.assertEqual(holds.check(TID), wf.HARD_LINK)
        self.assertEqual(holds.take_new()[0][2], beat.name)

    def test_the_workers_own_log_with_a_second_link_is_no_hold(self):
        self.start(worker_uid=UID)
        os.link(self.path, self.logs / 'second')
        self.assertEqual(self.holds().check(TID), '')
        self.assertTrue(self.append()[0].ok)


class Notices(unittest.TestCase):

    def test_each_reason_says_what_to_do(self):
        for reason, words in (
                (wf.ROOT_REPLACED, 'Put the old folder back at its name, '
                                   'or restart fleetd'),
                (wf.HARD_LINK, 'second link'),
                (wf.NOT_DIRECTORY, 'Put the folder back'),
                (wf.LINK, 'Put a regular file back')):
            with self.subTest(reason=reason):
                self.assertIn(reason, log_hold._REASONS)
                text = log_hold.notice_text(TID, reason, 'a.log')
                self.assertIn(words, text)
                self.assertNotIn('cannot be opened', text)


def _with_openat2(case):
    """The same tests through `openat2`."""
    made = type(case.__name__ + 'Openat2', (case,), {
        'use_openat2': True, '__doc__': case.__doc__,
        '__module__': __name__})
    return unittest.skipUnless(
        wf.openat2_available(), 'this host has no openat2')(made)


WalkOpenat2 = _with_openat2(Walk)
RootsOpenat2 = _with_openat2(Roots)
ReadsOpenat2 = _with_openat2(Reads)
ManifestOpenat2 = _with_openat2(Manifest)
ReplaceOpenat2 = _with_openat2(Replace)
AppendOpenat2 = _with_openat2(Append)
ControlLogOpenat2 = _with_openat2(ControlLog)


class Choice(_Zone):
    """Which walk is used."""

    def setUp(self):
        super().setUp()
        self.addCleanup(setattr, openat2, '_works', openat2._works)
        openat2._works = None

    def test_a_refused_call_falls_back_to_the_component_walk(self):
        (self.logs / 'a').write_text('x')
        for code in (38, 1):   # ENOSYS, EPERM
            openat2._works = None
            with mock.patch.object(openat2, 'open_beneath',
                                   side_effect=OSError(code, 'no')) as call:
                self.assertFalse(wf.openat2_available())
                self.open(use_openat2=None)
                self.assertTrue(wf.read_one_shot_path(self.logs / 'a').ok)
                self.swap(self.logs, self.control)
                got, _ = self.quiet(lambda: wf.read_one_shot_path(
                    self.logs / 'secret.log'))
                self.assertEqual(got.reason, wf.LINK)
            self.assertEqual(call.call_count, 1)   # asked once
            os.unlink(self.logs)
            os.rename(str(self.logs) + '.moved', self.logs)

    def test_a_module_that_cannot_load_falls_back(self):
        self.addCleanup(setattr, wf, '_openat2_mod', wf._openat2_mod)
        wf._openat2_mod = False
        self.assertFalse(wf.openat2_available())
        (self.logs / 'a').write_text('x')
        self.open(use_openat2=None)
        self.assertTrue(wf.read_one_shot_path(self.logs / 'a').ok)

    def test_the_call_stays_beneath_its_root(self):
        if not wf.openat2_available():
            self.skipTest('this host has no openat2')
        root = os.open(self.zone, os.O_RDONLY)
        self.addCleanup(os.close, root)
        for path in ('..', '../control', 'project/../../control',
                     str(self.control)):
            with self.subTest(path=path), self.assertRaises(OSError):
                os.close(openat2.open_beneath(
                    root, path, os.O_RDONLY | os.O_DIRECTORY))

    def test_openat2_is_used_where_it_works(self):
        if not wf.openat2_available():
            self.skipTest('this host has no openat2')
        (self.logs / 'a').write_text('x')
        self.open(use_openat2=None)
        with mock.patch.object(openat2, 'open_beneath',
                               wraps=openat2.open_beneath) as call:
            self.assertTrue(wf.read_one_shot_path(self.logs / 'a').ok)
        self.assertEqual(call.call_count, 1)


class NoDeploymentFile(_Zone):
    """Nothing of this module runs without a two-user deployment."""

    def test_the_rules_are_off(self):
        self.assertFalse(wf.zones_active())
        for deployment in (
                assurance.NO_FILE,
                assurance.Deployment(assurance.TRUSTED, False, False, {}, '')):
            self.assertFalse(control_state.open_worker_zones(
                deployment, self.control))
            self.assertFalse(wf.zones_active())

    def test_no_new_call_is_made(self):
        (self.logs / 'a.log').write_text('x\n')
        with mock.patch.object(wf, 'walk', side_effect=AssertionError), \
                mock.patch.object(os, 'fchmod', side_effect=AssertionError):
            wf.log_lines(self.logs / 'a.log')
            wf.append_line_path(self.logs / 'a.log', 'y\n')
            wf.write_atomic_path(self.logs / 'b', 'y')
            wf.create_new_path(self.logs / 'c', 'y')

    def test_a_linked_parent_and_the_old_modes_are_as_before(self):
        os.symlink(self.logs, self.zone / 'l')
        with umask(0):
            self.assertTrue(wf.append_line_path(
                self.zone / 'l' / 'new.log', 'x\n').ok)
            self.assertTrue(wf.write_atomic_path(
                self.zone / 'l' / 'f', 'x', 0o666).ok)
        self.assertEqual(mode_of(self.logs / 'new.log'), 0o666)
        self.assertEqual(mode_of(self.logs / 'f'), 0o666)


class Sites(_Zone):
    """What fleetd's own call sites do once the rules are on."""

    def env(self, **over):
        env = {'FLEET_CONTROL_STATE_DIR': str(self.control),
               'FLEET_WORKER_EXCHANGE_DIR': str(self.zone / 'exchange'),
               'FLEET_PIPELINE_LOG_DIR': str(self.logs),
               'REPOS_ROOT': str(self.zone / 'project'),
               'TICKET_TMP_DIR': str(self.zone / 'scratch')}
        env.update(over)
        return mock.patch.dict(os.environ, env)

    def deployment(self, **over):
        data = {'worker_uid': UID, 'control_uid': UID}
        data.update(over)
        return assurance.Deployment(assurance.TRUSTED, True, False, data, '')

    def start(self, deployment=None):
        return control_state.open_worker_zones(
            deployment or self.deployment(), self.control,
            cwd=str(self.zone))

    def test_the_configured_folders_are_the_zones(self):
        with self.env():
            self.assertEqual(
                control_state.worker_zone_roots(self.control,
                                                cwd=str(self.zone)),
                [str(self.logs), str(self.zone / 'exchange'),
                 str(self.zone / 'project'), str(self.zone),
                 str(self.zone / 'scratch')])

    def test_the_supervisor_turns_the_rules_on_and_off(self):
        # A two-user Supervisor also narrows every later helper's environment.
        self.addCleanup(helper.reset_for_test)
        # It also puts its own backend in the shared place.
        self.addCleanup(spawn_backend.set_for_test,
                        spawn_backend.set_for_test(None))
        # And takes the scratch directory's owner and group from the file.
        self.addCleanup(worker_dirs.reset_for_test)
        with self.env(), contextlib.redirect_stderr(io.StringIO()):
            sup.Supervisor(state_dir=str(self.control),
                           deployment_file=self.deployment())
            self.assertTrue(wf.zones_active())
            self.assertEqual(wf._ZONES.worker_uid, UID)
            # A bad file: two-user, and no worker whose file is added to.
            sup.Supervisor(state_dir=str(self.control),
                           deployment_file=assurance._bad('NOT_JSON'))
            self.assertTrue(wf.zones_active())
            self.assertIsNone(wf._ZONES.worker_uid)
            sup.Supervisor(state_dir=str(self.control))
            self.assertFalse(wf.zones_active())

    def test_a_link_in_the_log_setting_never_names_another_folder(self):
        with self.env():
            self.start()
            self.swap(self.logs, self.control)
            self.assertEqual(control_state.resolved_log_dir(self.control),
                             str(self.logs))
            self.assertEqual(pusher._pipeline_log_dir(self.logs), self.logs)
            got, _ = self.quiet(lambda: wf.log_lines_path(
                control_state.log_dir(self.control) / 'secret.log'))
            self.assertEqual(got.reason, wf.ROOT_REPLACED)
            wf.zones_close()
            self.assertEqual(control_state.resolved_log_dir(self.control),
                             str(self.control))
            self.assertEqual(pusher._pipeline_log_dir(self.logs),
                             self.control)

    def test_without_the_control_setting_every_path_is_walked(self):
        with self.env(FLEET_CONTROL_STATE_DIR=''):
            self.start()
            link = self.top / 'c'
            os.symlink(self.control, link)
            got, _ = self.quiet(
                lambda: wf.read_one_shot_path(link / 'secret.log'))
            self.assertEqual(got.reason, wf.LINK)

    def test_a_persons_decision_command_sets_the_rules_up(self):
        with self.env(), mock.patch.object(
                assurance, 'load', return_value=self.deployment()):
            terminal_decision._open_zones('/x')
            self.assertTrue(wf.zones_active())
        with mock.patch.object(assurance, 'load',
                               return_value=assurance.NO_FILE):
            terminal_decision._open_zones('/x')
            self.assertFalse(wf.zones_active())

    def test_a_relative_log_folder_is_still_made_absolute(self):
        self.start()
        self.assertEqual(pusher._pipeline_log_dir('logs'),
                         Path.cwd() / 'logs')

    def test_the_spawn_hand_off_files(self):
        scratch = self.zone / 'scratch'
        scratch.mkdir(mode=0o700)
        spawn = mock.Mock(phase='IMPLEMENT', step='implement', attempt=None,
                          env={})
        with self.env(), umask(0o007):
            plain = phase_dispatch.write_spawn_meta(
                TID, spawn, 's', model='m', meta_dir=scratch)
            text = plain.read_text()
            self.start()
            os.unlink(plain)
            os.symlink(self.secret, plain)
            path = phase_dispatch.write_spawn_meta(
                TID, spawn, 's', model='m', meta_dir=scratch)
            stamp = phase_dispatch.write_phase_start_marker(
                TID, 'IMPLEMENT', meta_dir=scratch)
            self.assertEqual(path.read_text(), text)
            self.assertEqual(mode_of(path), 0o640)
            self.assertEqual(mode_of(stamp), 0o640)
            self.assertTrue(stamp.read_text().isdigit())
            self.assertEqual(self.secret.read_text(), SECRET)
            self.swap(scratch, self.control)
            for write in (
                    lambda: phase_dispatch.write_spawn_meta(
                        TID, spawn, 's', model='m', meta_dir=scratch),
                    lambda: phase_dispatch.write_phase_start_marker(
                        TID, 'IMPLEMENT', meta_dir=scratch)):
                with self.assertRaises(OSError), \
                        contextlib.redirect_stderr(io.StringIO()):
                    write()
        self.assertEqual(os.listdir(self.control), ['secret.log'])

    def exchange_folder(self):
        """A ticket's exchange folder under a root with the shape of a
        two-user deployment (slice P4: control's, the shared group, 0711);
        the deployment to start with names that group."""
        folder = self.zone / 'exchange' / TID
        folder.mkdir(parents=True)
        os.chmod(self.zone / 'exchange', 0o711)
        return folder, self.deployment(workspace_gid=os.getegid())

    def test_the_stop_files_are_made_and_a_planted_one_is_replaced(self):
        # Slice P4: only control's own file is "the stop is there already".
        # A link at the name is replaced by control's file, never followed.
        folder, deployment = self.exchange_folder()
        os.symlink(self.secret, folder / 'pinger-stop')
        with self.env(), umask(0):
            self.start(deployment)
            self.quiet(lambda: exchange.write_stop_files(self.control, TID))
        self.assertFalse((folder / 'pinger-stop').is_symlink())
        self.assertEqual(mode_of(folder / 'pinger-stop'), 0o640)
        self.assertEqual(mode_of(folder / 'watchdog-stop'), 0o640)
        self.assertEqual(self.secret.read_text(), SECRET)

    def test_a_stop_file_that_cannot_be_made_is_reported(self):
        folder, deployment = self.exchange_folder()
        (folder / 'pinger-stop').write_text('')
        with self.env():
            self.start(deployment)
            _, err = self.quiet(
                lambda: exchange.write_stop_files(self.control, TID))
            self.assertEqual(err, '')    # one that is there is the stop
            os.unlink(folder / 'watchdog-stop')
            with mock.patch.object(os, 'link', side_effect=PermissionError):
                _, err = self.quiet(
                    lambda: exchange.write_stop_files(self.control, TID))
        self.assertIn(f'stop file refused (error): {TID}/watchdog-stop', err)

    def test_the_shared_group_comes_from_the_deployment_file(self):
        with self.env():
            self.start()
            self.assertIsNone(wf._ZONES.workspace_gid)
            self.start(self.deployment(workspace_gid=1500))
            self.assertEqual(wf._ZONES.workspace_gid, 1500)

    def test_no_folder_is_made_in_a_workers_folder(self):
        repos = self.zone / 'project'
        with self.env():
            self.start()
            got, _ = self.quiet(control_state.sync_projection_marker)
            self.assertEqual(got, 'failed')
            got, _ = self.quiet(lambda: log_dir_mod.write_anchor('/a/logs'))
            self.assertIsNone(got)
            self.assertFalse((repos / '.ticket-auto').exists())
            (repos / '.ticket-auto').mkdir()
            self.assertEqual(control_state.sync_projection_marker(),
                             'written')
            self.assertEqual(log_dir_mod.write_anchor('/a/logs'), '/a/logs')

    def test_the_observers_files(self):
        config = observer.ObserverConfig.from_env(str(self.logs))
        watcher = observer.Observer(config)
        stream = mock.Mock(tid=TID, phase='IMPLEMENT')
        events = self.logs / f'{TID}-implement-events.jsonl'
        findings = self.logs / 'f-findings.jsonl'

        def write():
            watcher._write_events(stream, [{'a': 1}, {'b': 2}])
            observer._write_findings(findings, {'x': {'fingerprint': 'x'}})
            return events.read_text(), findings.read_text()

        before = write()
        events.unlink()
        findings.unlink()
        self.assertTrue(observer._open_zones(None, str(self.logs)))
        self.assertFalse(wf.zones_active())
        with self.env():
            self.start()
            self.assertEqual(write(), before)
            self.assertEqual(mode_of(events), 0o640)
            self.assertEqual(mode_of(findings), 0o640)
            self.assertEqual(watcher.events_written, 4)

    def test_the_observer_sets_the_rules_up_from_the_file(self):
        with self.env(), mock.patch.object(
                assurance, 'load', return_value=self.deployment()):
            self.assertTrue(observer._open_zones('/x', str(self.logs)))
            self.assertTrue(wf.zones_active())
        with mock.patch.object(assurance, 'load', side_effect=ValueError):
            got, err = self.quiet(
                lambda: observer._open_zones('/x', str(self.logs)))
            self.assertFalse(got)
            self.assertIn('not set up', err)


if __name__ == '__main__':
    unittest.main()
