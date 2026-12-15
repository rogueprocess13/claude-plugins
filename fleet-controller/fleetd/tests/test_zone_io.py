"""`zone_io.py`, the tool control's bash scripts open a worker's file with, and
the shared files and folders of `worker_file.py` (two-user-split, slice P3b).

Run: python3 -m pytest fleet-controller/fleetd/tests/test_zone_io.py -v

`ticket-auto-pipeline/lib/tests/test-worker-zone.sh` runs the tool from bash.
Here: the worker's own files, the checks on what control makes, and the
environment name fleetd gives its helpers. One Linux user runs the tests, so
"the worker" is this user, or a user id this user is not.
"""
import contextlib
import io
import os
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import assurance  # noqa: E402
from fleetd import helper  # noqa: E402
from fleetd import worker_env  # noqa: E402
from fleetd import worker_file as wf  # noqa: E402
from fleetd import zone_io  # noqa: E402

UID = os.getuid()
GID = os.getgid()
OTHER = UID + 1
SECRET = 'control only\n'


def mode_of(path):
    return stat.S_IMODE(os.stat(path).st_mode)


class _Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(wf.zones_close)
        self.top = Path(os.path.realpath(tmp.name))
        self.logs = self.top / 'zone' / 'logs'
        self.logs.mkdir(parents=True)
        for folder in (self.top / 'zone', self.logs):
            os.chmod(folder, 0o755)
        self.control = self.top / 'control'
        self.control.mkdir(mode=0o700)
        self.secret = self.control / 'secret'
        self.secret.write_text(SECRET)
        wf._reported.clear()
        wf._warned.clear()
        wf._append_refused.clear()

    def deployment(self, **over):
        data = {'worker_uid': OTHER, 'control_uid': UID, 'workspace_gid': GID}
        data.update(over)
        return assurance.Deployment(assurance.TRUSTED, True, False, data, '')

    def env(self, **over):
        env = {'FLEET_CONTROL_STATE_DIR': str(self.control),
               'FLEET_WORKER_EXCHANGE_DIR': str(self.top / 'zone' / 'ex'),
               'FLEET_PIPELINE_LOG_DIR': str(self.logs),
               'REPOS_ROOT': str(self.top / 'zone')}
        env.update(over)
        return env

    def call(self, *args, data=b'', deployment=None, env=None):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            problem = zone_io.start(deployment or self.deployment(),
                                    env or self.env(), str(self.top / 'zone'))
            self.assertEqual(problem, '')
            code = zone_io.run([str(a) for a in args], io.BytesIO(data))
        return code, err.getvalue()


class Operations(_Base):
    def test_the_workers_own_file_is_added_to_and_stays_the_workers(self):
        path = self.logs / 'T-1-pipeline.log'
        path.write_text('first\n')
        os.chmod(path, 0o640)
        inode = os.stat(path).st_ino
        code, err = self.call('append', path, data=b'second\n',
                              deployment=self.deployment(worker_uid=UID))
        self.assertEqual((code, err), (zone_io.DONE, ''))
        self.assertEqual(path.read_text(), 'first\nsecond\n')
        self.assertEqual((os.stat(path).st_ino, mode_of(path)),
                         (inode, 0o640))

    def test_a_file_of_another_owner_is_refused(self):
        path = self.logs / 'a'
        path.write_text('first\n')
        os.chmod(path, 0o600)    # control's, and not shared
        code, err = self.call('append', path, data=b'x')
        self.assertEqual(code, zone_io.REFUSED)
        self.assertIn('refused', err)
        self.assertEqual(path.read_text(), 'first\n')

    def test_a_new_file_is_shared_whatever_the_umask(self):
        old = os.umask(0o077)
        self.addCleanup(os.umask, old)
        path = self.logs / 'a'
        self.assertEqual(self.call('append', path, data=b'x')[0], 0)
        self.assertEqual(mode_of(path), 0o660)
        self.assertEqual(self.call('append', path, data=b'y')[0], 0)
        self.assertEqual(path.read_text(), 'xy')

    def test_nothing_is_made_without_a_group_or_outside_the_zones(self):
        path = self.logs / 'a'
        self.assertEqual(self.call('append', path, data=b'x',
                                   deployment=self.deployment(
                                       workspace_gid=None))[0], zone_io.GONE)
        self.assertFalse(path.exists())
        outside = self.top / 'else'
        outside.mkdir(mode=0o755)
        self.assertEqual(
            self.call('append', outside / 'a', data=b'x')[0], zone_io.GONE)
        self.assertEqual(
            self.call('mkdir', outside / 'b' / 'c')[0], zone_io.GONE)
        self.assertEqual(self.call('append-own', outside / 'a', data=b'x')[0],
                         zone_io.REFUSED)
        self.assertEqual(os.listdir(outside), [])

    def test_each_write_needs_a_worker_zone(self):
        home = self.top / 'home'      # control's, and in no zone
        home.mkdir(mode=0o755)
        kept = home / 'kept'
        kept.write_text('first\n')
        source = self.logs / 'source'
        source.write_text('x')
        for args in (('put', kept), ('new', home / 'n'), ('remove', kept),
                     ('remove', source, kept), ('copy', source, kept),
                     ('ensure', home / 'n'),
                     ('mkdir', home / 'd')):
            with self.subTest(args=args):
                code, err = self.call(*args, data=b'x')
                self.assertNotEqual(code, zone_io.DONE)
                if args[0] not in ('ensure', 'mkdir'):
                    self.assertEqual(code, zone_io.REFUSED)
                    self.assertEqual(err.count('\n'), 1)
                    wf._reported.clear()
        self.assertEqual(kept.read_text(), 'first\n')
        self.assertEqual(os.listdir(home), ['kept'])
        self.assertTrue(source.exists())
        # No zone at all is known without the control directory setting.
        env = self.env()
        del env['FLEET_CONTROL_STATE_DIR']
        self.assertEqual(self.call('put', self.logs / 'p', data=b'x',
                                   env=env)[0], zone_io.REFUSED)

    def test_a_shared_file_has_its_final_mode_from_the_start(self):
        seen = []

        def look(fd, *_args):
            seen.append(stat.S_IMODE(os.fstat(fd).st_mode))
        old = os.umask(0o077)
        self.addCleanup(os.umask, old)
        tool = os.umask

        def umask(value):    # what main() sets for the tool
            seen.append(value)
            return tool(value)
        with mock.patch.object(os, 'umask', umask), \
                mock.patch.object(os, 'fchown', look), \
                contextlib.redirect_stderr(io.StringIO()):
            code = zone_io.main(
                ['ensure', str(self.logs / 'a')], self.deployment(),
                environ=self.env(), cwd=str(self.top / 'zone'))
        self.assertEqual((code, seen), (zone_io.DONE, [0o007, 0o660]))

    def test_a_group_that_cannot_be_set_leaves_no_file(self):
        path = self.logs / 'a'
        with mock.patch.object(os, 'fchown', side_effect=PermissionError):
            self.assertEqual(self.call('ensure', path)[0], zone_io.REFUSED)
        self.assertFalse(path.exists())

    def test_two_at_once_both_write(self):
        path = self.logs / 'a'
        zone_io.start(self.deployment(), self.env(), str(self.top / 'zone'))
        got = []
        threads = [threading.Thread(target=lambda: got.append(
            wf.append_shared_path(path, 'line\n').ok)) for _ in range(16)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(got, [True] * 16)
        self.assertEqual(path.read_text(), 'line\n' * 16)

    def test_mkdir_does_not_open_up_a_folder_that_was_put_in_its_place(self):
        # Between the mkdir and the open a worker moves another folder of
        # control's there. It is not the empty one just made.
        private = self.logs / 'private'
        private.mkdir(mode=0o700)
        (private / 'f').write_text('x')
        real = os.mkdir

        def swapped(name, mode, *, dir_fd):
            real(name, mode, dir_fd=dir_fd)
            os.rename(name, 'away', src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
            os.rename('private', name, src_dir_fd=dir_fd, dst_dir_fd=dir_fd)
        with mock.patch.object(os, 'mkdir', swapped):
            self.assertEqual(self.call('mkdir', self.logs / 'n')[0],
                             zone_io.REFUSED)
        self.assertEqual(mode_of(self.logs / 'n'), 0o700)

    def test_mkdir_takes_a_folder_that_is_there(self):
        self.assertEqual(self.call('mkdir', self.logs)[0], 0)
        self.assertEqual(mode_of(self.logs), 0o755)
        (self.logs / 'f').write_text('')
        self.assertEqual(self.call('mkdir', self.logs / 'f')[0],
                         zone_io.REFUSED)

    def test_copy_gives_away_nothing_of_controls(self):
        src, dst = self.logs / 'src', self.logs / 'dst'
        src.symlink_to(self.secret)
        self.assertEqual(self.call('copy', src, dst)[0], zone_io.REFUSED)
        self.assertFalse(dst.exists())

    def test_the_control_directory_is_refused_by_either_name(self):
        real = self.top / 'zone' / 'real'
        real.mkdir(mode=0o700)
        kept = real / 'kept'
        kept.write_text('first\n')
        os.chmod(kept, 0o660)
        self.control.rename(self.top / 'old')
        self.control.symlink_to(real)     # the setting is a link
        for path in (self.control / 'kept', kept):
            for args in (('append', path), ('put', path), ('remove', path),
                         ('hold', 'read', path), ('copy', path,
                                                  self.logs / 'c')):
                with self.subTest(args=args):
                    self.assertEqual(self.call(*args, data=b'x')[0],
                                     zone_io.REFUSED)
        self.assertEqual(kept.read_text(), 'first\n')
        self.assertEqual(os.listdir(self.logs), [])

    def test_usage(self):
        for args in ((), ('nope', 'a'), ('append',), ('append', ''),
                     ('append', 'a', 'b'), ('put', 'a', 'rw'),
                     ('hold', 'write', 'a'), ('copy', 'a')):
            with self.subTest(args=args):
                self.assertEqual(self.call(*args)[0], zone_io.USAGE)


class Start(_Base):
    def test_another_user_than_control_is_refused(self):
        self.assertIn('control user', zone_io.start(
            self.deployment(control_uid=OTHER), self.env()))

    def test_a_bad_deployment_file_adds_to_nothing(self):
        path = self.logs / 'a'
        path.write_text('first\n')
        code, _ = self.call('append', path, data=b'x',
                            deployment=assurance._bad('NOT_JSON'))
        self.assertEqual(code, zone_io.REFUSED)
        self.assertEqual(path.read_text(), 'first\n')

    def test_a_failure_is_one_line_and_no_traceback(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err), mock.patch.object(
                zone_io, 'run', side_effect=RuntimeError('secret text')):
            code = zone_io.main(['append', 'a'], assurance.NO_FILE)
        self.assertEqual(code, zone_io.REFUSED)
        self.assertEqual(err.getvalue(), 'zone_io: failed: RuntimeError\n')

    def test_run_by_path_in_isolated_mode(self):
        tool = Path(zone_io.__file__).resolve()
        done = subprocess.run([sys.executable, '-I', str(tool), 'nope'],
                              capture_output=True, text=True, cwd=self.top)
        self.assertEqual(done.returncode, zone_io.USAGE)
        self.assertTrue(done.stderr.startswith('usage:'))


class HelperName(unittest.TestCase):
    NAME = 'FLEET_ZONE_TOOL'

    def setUp(self):
        helper.reset_for_test()
        self.addCleanup(helper.reset_for_test)

    def build(self):
        with contextlib.redirect_stderr(io.StringIO()):
            return helper._child_env('merge-poll', {'PATH': '/bin',
                                                    self.NAME: '/leftover'})

    def test_only_a_two_user_deployment_names_the_tool(self):
        with mock.patch.dict(os.environ, {'FLEET_HELPER_ENV_MODE': 'narrow'}):
            self.assertNotIn(self.NAME, self.build())
        helper.use_deployment(assurance._bad('NOT_JSON'))
        self.assertEqual(self.build()[self.NAME],
                         str(Path(zone_io.__file__).resolve()))

    def test_a_worker_never_inherits_it(self):
        self.assertIn(self.NAME, worker_env._NEVER_INHERITED)


if __name__ == '__main__':
    unittest.main()
