"""The hardened reader and writer for files in a worker's directories.

Run: python3 -m pytest fleet-controller/fleetd/tests/test_worker_file.py -v

`fleetd/worker_file.py` is the one way fleetd reads a file a worker wrote
and writes into a directory a worker owns (control-state-split, design D4).
Each case plants what a worker could plant (a symbolic link, a second hard
link, a FIFO, a directory, an oversized or malformed file) and checks that
the call refuses with a reason, raises nothing, never blocks, and leaves
the file the link points at unchanged. The ordinary-file cases hold the
behaviour a plain `open(path, 'a')` had: same bytes, same file mode, the
file created when it is absent.
"""
import json
import os
import signal
import stat
import sys
import tempfile
import threading
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import worker_file as wf  # noqa: E402


class _Alarm:
    """Fail the test when the body takes longer than `seconds`: a read or a
    write that blocks on a FIFO must not hang the suite."""

    def __init__(self, seconds=5):
        self.seconds = seconds

    def __enter__(self):
        def _late(signum, frame):
            raise AssertionError('the call blocked')
        self._old = signal.signal(signal.SIGALRM, _late)
        signal.alarm(self.seconds)

    def __exit__(self, *exc):
        signal.alarm(0)
        signal.signal(signal.SIGALRM, self._old)
        return False


class _Dir(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name) / 'zone'
        self.root.mkdir()
        self.outside = Path(self._tmp.name) / 'outside'
        self.outside.mkdir()
        self.victim = self.outside / 'victim.txt'
        self.victim.write_text('untouched\n')
        self.dirfd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        self.addCleanup(os.close, self.dirfd)
        wf._reported.clear()
        wf._warned.clear()


class ReaderRefusals(_Dir):
    def test_ordinary_file_is_read_whole(self):
        (self.root / 'a.json').write_text('{"k": 1}')
        self.assertEqual(wf.read_one_shot(self.dirfd, 'a.json').data,
                         b'{"k": 1}')
        self.assertEqual(wf.read_json(self.dirfd, 'a.json').data, {'k': 1})
        self.assertEqual(wf.read_json_path(self.root / 'a.json').data,
                         {'k': 1})

    def test_absent(self):
        result = wf.read_one_shot(self.dirfd, 'none')
        self.assertFalse(result.ok)
        self.assertEqual(result.reason, wf.ABSENT)
        self.assertEqual(
            wf.read_json_path(self.root / 'nodir' / 'x').reason, wf.ABSENT)

    def test_symbolic_link_is_refused_and_target_not_opened(self):
        os.symlink(self.victim, self.root / 'link')
        for call in (wf.read_one_shot, wf.read_json, wf.read_tail,
                     wf.read_text, wf.read_tail_text):
            result = call(self.dirfd, 'link')
            self.assertFalse(result.ok, call.__name__)
            self.assertEqual(result.reason, wf.LINK)
            self.assertIsNone(result.data)

    def test_dangling_link_is_refused(self):
        os.symlink(self.outside / 'missing', self.root / 'link')
        self.assertEqual(wf.read_one_shot(self.dirfd, 'link').reason,
                         wf.LINK)

    def test_fifo_with_no_writer_does_not_block(self):
        os.mkfifo(self.root / 'fifo')
        with _Alarm():
            for call in (wf.read_one_shot, wf.read_json, wf.read_tail):
                result = call(self.dirfd, 'fifo')
                self.assertEqual(result.reason, wf.NOT_REGULAR)

    def test_fifo_with_a_writer_is_refused(self):
        os.mkfifo(self.root / 'fifo')
        opened = threading.Event()

        def _writer():
            fd = os.open(self.root / 'fifo', os.O_RDWR)
            opened.set()
            os.write(fd, b'{"forged": true}')
            done.wait(5)
            os.close(fd)
        done = threading.Event()
        thread = threading.Thread(target=_writer)
        thread.start()
        try:
            opened.wait(5)
            with _Alarm():
                result = wf.read_json(self.dirfd, 'fifo')
            self.assertEqual(result.reason, wf.NOT_REGULAR)
        finally:
            done.set()
            thread.join()

    def test_directory_is_refused(self):
        (self.root / 'sub').mkdir()
        self.assertEqual(wf.read_one_shot(self.dirfd, 'sub').reason,
                         wf.NOT_REGULAR)

    def test_device_is_refused(self):
        os.symlink('/dev/null', self.root / 'dev-link')
        self.assertEqual(wf.read_one_shot(self.dirfd, 'dev-link').reason,
                         wf.LINK)
        # The device itself, reached through a directory descriptor.
        dev = os.open('/dev', os.O_RDONLY | os.O_DIRECTORY)
        try:
            with _Alarm():
                self.assertEqual(wf.read_one_shot(dev, 'null').reason,
                                 wf.NOT_REGULAR)
                self.assertEqual(wf.read_tail(dev, 'zero').reason,
                                 wf.NOT_REGULAR)
        finally:
            os.close(dev)

    def test_name_with_a_slash_is_refused(self):
        for name in ('../outside/victim.txt', 'a/b', '..', '.', ''):
            self.assertEqual(wf.read_one_shot(self.dirfd, name).reason,
                             wf.BAD_NAME)
            self.assertEqual(
                wf.append_line(self.dirfd, name, 'x\n').reason, wf.BAD_NAME)

    def test_second_hard_link_is_read_with_one_warning(self):
        # Not a refusal: a `cp -al` snapshot of a directory gives every
        # file a second link, and the count can change under the check.
        import contextlib
        import io
        (self.outside / 'm.json').write_text('{"a": 1}')
        os.link(self.outside / 'm.json', self.root / 'a.json')
        wf._reported.clear()
        wf._warned.clear()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(wf.read_one_shot(self.dirfd, 'a.json').data,
                             b'{"a": 1}')
            self.assertEqual(wf.read_json(self.dirfd, 'a.json').data,
                             {'a': 1})
            self.assertTrue(wf.read_tail(self.dirfd, 'a.json').ok)
        lines = err.getvalue().splitlines()
        self.assertEqual(len(lines), 1, lines)
        self.assertIn('second hard link', lines[0])
        self.assertNotIn('refused', lines[0])

    def test_name_with_a_control_character_is_refused_and_never_raises(self):
        for name in ('a\x00b', 'a\nb', 'a\tb', 'a\x7fb', '\x00', b'bytes',
                     None, 7):
            self.assertEqual(wf.read_one_shot(self.dirfd, name).reason,
                             wf.BAD_NAME, repr(name))
            self.assertEqual(wf.append_line(self.dirfd, name, 'x').reason,
                             wf.BAD_NAME, repr(name))
            self.assertEqual(wf.open_child(self.dirfd, name).reason,
                             wf.BAD_NAME, repr(name))
            self.assertEqual(wf.remove(self.dirfd, name).reason,
                             wf.BAD_NAME, repr(name))
            self.assertEqual(wf.write_atomic(self.dirfd, name, 'x').reason,
                             wf.BAD_NAME, repr(name))
        self.assertEqual(
            wf.read_text_path(str(self.root) + '/a\x00b').reason,
            wf.BAD_NAME)
        self.assertFalse(
            wf.append_line_path('/no\x00where/dir/file', 'x').ok)

    def test_a_file_removed_while_open_is_not_called_a_hard_link(self):
        import contextlib
        import io
        from unittest import mock
        (self.root / 'gone.log').write_text('x\n')
        real = os.fstat

        def zero_links(fd):
            st = real(fd)
            if not __import__('stat').S_ISREG(st.st_mode):
                return st
            fields = list(st)
            fields[3] = 0
            return os.stat_result(fields)

        wf._reported.clear()
        wf._warned.clear()
        err = io.StringIO()
        with contextlib.redirect_stderr(err), \
                mock.patch.object(wf.os, 'fstat', zero_links):
            self.assertTrue(wf.append_line(self.dirfd, 'gone.log', 'y\n').ok)
            self.assertTrue(wf.read_one_shot(self.dirfd, 'gone.log').ok)
        self.assertEqual(err.getvalue(), '')

    def test_reported_lines_never_repeat_when_the_set_is_full(self):
        import contextlib
        import io
        from unittest import mock
        with mock.patch.object(wf, '_reported', set()), \
                mock.patch.object(wf, '_reported_full', False), \
                mock.patch.object(wf, '_REPORTED_MAX', 3):
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                for _round in range(4):
                    for n in range(6):
                        wf.report('write', f'/x/{n}', wf.LINK)
            lines = err.getvalue().splitlines()
        self.assertEqual(len(lines), 4, lines)
        self.assertEqual(len(set(lines)), 4)
        self.assertIn('not printed until restart', lines[-1])

    def test_warned_files_never_silence_a_later_refusal(self):
        import contextlib
        import io
        from unittest import mock
        with mock.patch.object(wf, '_reported', set()), \
                mock.patch.object(wf, '_reported_full', False), \
                mock.patch.object(wf, '_warned', set()), \
                mock.patch.object(wf, '_warned_full', False):
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                for n in range(600):
                    wf.warn_hard_link('the write', f'/x/{n}')
                os.symlink(self.root / 'elsewhere', self.root / 'l.log')
                result = wf.append_line(self.dirfd, 'l.log', 'x\n')
            lines = err.getvalue().splitlines()
        self.assertFalse(result.ok)
        refused = [ln for ln in lines if 'refused (link)' in ln]
        self.assertEqual(
            refused, ['fleetd: write refused (link): l.log'])
        self.assertEqual(len(lines) - len(refused), wf._WARNED_MAX + 1)
        self.assertIn('not printed until restart', lines[wf._WARNED_MAX])

    def test_single_line_capture_over_the_window_is_read_whole(self):
        import json as _json
        text = _json.dumps({'result': 'r' * 5000, 'total_cost_usd': 1.5})
        (self.root / 'c.json').write_text(text)
        got = wf.read_capture_text(self.dirfd, 'c.json', window=1024)
        self.assertTrue(got.ok)
        self.assertEqual(got.data, text)
        (self.root / 'c.json').write_text(text + '\n')
        self.assertEqual(
            wf.read_capture_text(self.dirfd, 'c.json', window=1024).data,
            text + '\n')
        self.assertEqual(
            wf.read_capture_text(self.dirfd, 'c.json', window=1024,
                                 limit=2048).reason, wf.OVERSIZE)
        # Many lines: still the tail, with whole lines only.
        (self.root / 'n.ndjson').write_text('\n'.join(['x' * 100] * 100))
        tail = wf.read_capture_text(self.dirfd, 'n.ndjson', window=1024)
        self.assertEqual(tail.reason, 'tail')
        self.assertLess(len(tail.data), 1024)

    def test_oversized_one_shot_is_refused(self):
        (self.root / 'big').write_bytes(b'x' * 101)
        result = wf.read_one_shot(self.dirfd, 'big', limit=100)
        self.assertEqual(result.reason, wf.OVERSIZE)
        self.assertIsNone(result.data)
        self.assertTrue(wf.read_one_shot(self.dirfd, 'big', limit=101).ok)

    def test_file_that_grows_during_the_read_stays_within_the_limit(self):
        # The size seen at open is under the limit; the file then grows.
        path = self.root / 'grow'
        path.write_bytes(b'x' * 50)
        real_fstat = os.fstat

        def _grow_after_stat(fd):
            st = real_fstat(fd)
            with open(path, 'ab') as fh:
                fh.write(b'y' * 500)
            return st
        wf.os.fstat = _grow_after_stat
        try:
            result = wf.read_one_shot(self.dirfd, 'grow', limit=100)
        finally:
            wf.os.fstat = real_fstat
        self.assertEqual(result.reason, wf.OVERSIZE)

    def test_malformed_json(self):
        (self.root / 'bad.json').write_text('{"k": ')
        self.assertEqual(wf.read_json(self.dirfd, 'bad.json').reason,
                         wf.MALFORMED)
        (self.root / 'bin.json').write_bytes(b'\xff\xfe{}')
        self.assertEqual(wf.read_json(self.dirfd, 'bin.json').reason,
                         wf.MALFORMED)

    def test_wrong_top_level_type(self):
        (self.root / 'list.json').write_text('[1, 2]')
        self.assertEqual(wf.read_json(self.dirfd, 'list.json').reason,
                         wf.WRONG_TYPE)
        self.assertEqual(
            wf.read_json(self.dirfd, 'list.json', kind=list).data, [1, 2])
        self.assertEqual(
            wf.read_json(self.dirfd, 'list.json', kind=None).data, [1, 2])

    def test_deeply_nested_json_is_malformed_not_an_exception(self):
        (self.root / 'deep.json').write_text('[' * 200000)
        self.assertEqual(
            wf.read_json(self.dirfd, 'deep.json', kind=None).reason,
            wf.MALFORMED)


class ReaderTail(_Dir):
    def test_small_log_is_returned_whole(self):
        (self.root / 'log').write_text('one\ntwo\n')
        result = wf.read_tail_text(self.dirfd, 'log', window=100)
        self.assertTrue(result.ok)
        self.assertEqual(result.data, 'one\ntwo\n')
        self.assertEqual(result.reason, '')

    def test_very_large_log_returns_the_last_window_of_whole_lines(self):
        lines = [f'line {n:06d}' for n in range(20000)]
        (self.root / 'log').write_text('\n'.join(lines) + '\n')
        result = wf.read_tail(self.dirfd, 'log', window=1000)
        self.assertTrue(result.ok)
        self.assertEqual(len(result.data), 1000)
        self.assertEqual(result.reason, 'tail')
        text = wf.read_tail_text(self.dirfd, 'log', window=1000)
        got = text.data.splitlines()
        self.assertEqual(got[-1], 'line 019999')
        # The first, partial, line is dropped: every line is a whole line.
        self.assertTrue(all(len(line) == 11 for line in got))
        self.assertLess(len(got), 100)

    def test_one_line_longer_than_the_window(self):
        (self.root / 'log').write_bytes(b'x' * 5000)
        result = wf.read_tail_text(self.dirfd, 'log', window=1000)
        self.assertTrue(result.ok)
        self.assertEqual(result.data, '')

    def test_bad_bytes_are_replaced(self):
        (self.root / 'log').write_bytes(b'ok\n\xff\xfe\n')
        self.assertTrue(wf.read_tail_text(self.dirfd, 'log').ok)


class WriterAppend(_Dir):
    def test_ordinary_file_gets_the_same_bytes_as_a_plain_append(self):
        plain = self.root / 'plain.log'
        hardened = self.root / 'hardened.log'
        for path in (plain, hardened):
            path.write_text('first\n')
        with open(plain, 'a') as fh:
            fh.write('second|é|x\n')
        self.assertTrue(
            wf.append_line(self.dirfd, 'hardened.log', 'second|é|x\n').ok)
        self.assertEqual(plain.read_bytes(), hardened.read_bytes())

    def test_absent_file_is_created_with_the_mode_a_plain_open_gives(self):
        old = os.umask(0o027)
        try:
            with open(self.root / 'plain.log', 'a') as fh:
                fh.write('x\n')
            self.assertTrue(
                wf.append_line_path(self.root / 'new.log', 'x\n').ok)
        finally:
            os.umask(old)
        self.assertEqual(
            stat.S_IMODE((self.root / 'new.log').stat().st_mode),
            stat.S_IMODE((self.root / 'plain.log').stat().st_mode))
        self.assertEqual((self.root / 'new.log').read_text(), 'x\n')

    def test_existing_mode_is_kept(self):
        path = self.root / 'kept.log'
        path.write_text('')
        path.chmod(0o600)
        wf.append_line(self.dirfd, 'kept.log', 'x\n')
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)

    def test_missing_directory_is_quiet(self):
        result = wf.append_line_path(self.root / 'nodir' / 'a.log', 'x\n')
        self.assertFalse(result.ok)
        self.assertEqual(result.reason, wf.ABSENT)
        self.assertEqual(wf._reported, set())

    def test_symbolic_link_is_refused_and_target_unchanged(self):
        os.symlink(self.victim, self.root / 'a.log')
        result = wf.append_line(self.dirfd, 'a.log', 'forged\n')
        self.assertEqual(result.reason, wf.LINK)
        self.assertEqual(self.victim.read_text(), 'untouched\n')

    def test_dangling_link_creates_nothing(self):
        target = self.outside / 'made-by-fleetd'
        os.symlink(target, self.root / 'a.log')
        self.assertEqual(
            wf.append_line(self.dirfd, 'a.log', 'x\n').reason, wf.LINK)
        self.assertFalse(target.exists())

    def test_second_hard_link_is_written_with_one_warning(self):
        import contextlib
        import io
        os.link(self.victim, self.root / 'a.log')
        wf._reported.clear()
        wf._warned.clear()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertTrue(wf.append_line(self.dirfd, 'a.log', 'one\n').ok)
            self.assertTrue(wf.append_line(self.dirfd, 'a.log', 'two\n').ok)
        self.assertEqual((self.root / 'a.log').read_text(),
                         'untouched\none\ntwo\n')
        lines = err.getvalue().splitlines()
        self.assertEqual(len(lines), 1, lines)
        self.assertIn('second hard link', lines[0])

    def test_fifo_and_directory_are_refused_without_blocking(self):
        os.mkfifo(self.root / 'fifo')
        (self.root / 'sub').mkdir()
        with _Alarm():
            self.assertEqual(
                wf.append_line(self.dirfd, 'fifo', 'x\n').reason,
                wf.NOT_REGULAR)
            self.assertEqual(
                wf.append_line(self.dirfd, 'sub', 'x\n').reason,
                wf.NOT_REGULAR)

    def test_refusal_is_one_stderr_line_and_no_exception(self):
        os.symlink(self.victim, self.root / 'a.log')
        import contextlib
        import io
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            for _ in range(3):
                wf.append_line_path(self.root / 'a.log', 'secret text\n')
        lines = err.getvalue().splitlines()
        self.assertEqual(len(lines), 1, lines)
        self.assertIn('refused (link)', lines[0])
        self.assertNotIn('secret text', lines[0])

    def test_parent_directory_that_is_a_link_still_works(self):
        # A log directory that is itself a link is a normal deployment.
        os.symlink(self.root, Path(self._tmp.name) / 'logs')
        path = Path(self._tmp.name) / 'logs' / 'a.log'
        self.assertTrue(wf.append_line_path(path, 'x\n').ok)
        self.assertEqual((self.root / 'a.log').read_text(), 'x\n')

    def test_concurrent_appends_keep_whole_lines(self):
        def _go(tag):
            for n in range(200):
                wf.append_line_path(self.root / 'c.log',
                                    f'{tag}-{n:04d}-' + 'x' * 200 + '\n')
        threads = [threading.Thread(target=_go, args=(t,)) for t in 'abcd']
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        lines = (self.root / 'c.log').read_text().splitlines()
        self.assertEqual(len(lines), 800)
        self.assertTrue(all(len(line) == 207 for line in lines))


class WriterLock(_Dir):
    def test_lock_file_is_created_and_usable(self):
        import fcntl
        result = wf.open_lock(self.dirfd, 'runs.jsonl.lock')
        self.assertTrue(result.ok)
        try:
            fcntl.flock(result.data, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(result.data)
        self.assertEqual((self.root / 'runs.jsonl.lock').read_bytes(), b'')

    def test_link_at_the_lock_name_is_refused(self):
        os.symlink(self.outside / 'made', self.root / 'x.lock')
        self.assertEqual(wf.open_lock(self.dirfd, 'x.lock').reason, wf.LINK)
        self.assertFalse((self.outside / 'made').exists())
        os.unlink(self.root / 'x.lock')
        os.link(self.victim, self.root / 'x.lock')
        opened = wf.open_lock_path(self.root / 'x.lock')
        self.assertTrue(opened.ok)
        os.close(opened.data)


class WriterAtomic(_Dir):
    def test_write_atomic_replaces_content_with_mode(self):
        self.assertTrue(
            wf.write_atomic(self.dirfd, 'a.json', '{"a": 1}', 0o600).ok)
        self.assertEqual((self.root / 'a.json').read_text(), '{"a": 1}')
        self.assertEqual(
            stat.S_IMODE((self.root / 'a.json').stat().st_mode), 0o600)
        self.assertTrue(wf.write_atomic(self.dirfd, 'a.json', b'two').ok)
        self.assertEqual((self.root / 'a.json').read_bytes(), b'two')
        self.assertEqual([p.name for p in self.root.iterdir()], ['a.json'])

    def test_write_atomic_replaces_a_link_and_leaves_its_target(self):
        os.symlink(self.victim, self.root / 'a.json')
        self.assertTrue(wf.write_atomic(self.dirfd, 'a.json', 'new').ok)
        self.assertFalse((self.root / 'a.json').is_symlink())
        self.assertEqual((self.root / 'a.json').read_text(), 'new')
        self.assertEqual(self.victim.read_text(), 'untouched\n')

    def test_write_atomic_over_a_directory_is_refused(self):
        (self.root / 'a.json').mkdir()
        result = wf.write_atomic(self.dirfd, 'a.json', 'x')
        self.assertFalse(result.ok)
        self.assertEqual([p.name for p in self.root.iterdir()], ['a.json'])

    def test_create_new_never_replaces(self):
        self.assertTrue(wf.create_new(self.dirfd, 'anchor', '/a\n').ok)
        second = wf.create_new(self.dirfd, 'anchor', '/b\n')
        self.assertFalse(second.ok)
        self.assertEqual(second.reason, 'exists')
        self.assertEqual((self.root / 'anchor').read_text(), '/a\n')
        self.assertEqual([p.name for p in self.root.iterdir()], ['anchor'])
        self.assertEqual((self.root / 'anchor').stat().st_nlink, 1)

    def test_create_new_does_not_follow_a_link(self):
        target = self.outside / 'made'
        os.symlink(target, self.root / 'anchor')
        result = wf.create_new_path(self.root / 'anchor', '/a\n')
        self.assertEqual(result.reason, 'exists')
        self.assertFalse(target.exists())

    def test_remove_takes_the_name_not_the_target(self):
        os.symlink(self.victim, self.root / 'gone')
        self.assertTrue(wf.remove(self.dirfd, 'gone').ok)
        self.assertTrue(self.victim.exists())
        self.assertTrue(wf.remove(self.dirfd, 'gone').ok)


class Directories(_Dir):
    def test_open_root_accepts_an_own_private_directory(self):
        result = wf.open_root(self.root)
        self.assertTrue(result.ok)
        os.close(result.data)

    def test_open_root_refuses_a_link(self):
        link = Path(self._tmp.name) / 'root-link'
        os.symlink(self.root, link)
        self.assertEqual(wf.open_root(link).reason, wf.LINK)

    def test_open_root_refuses_world_writable(self):
        self.root.chmod(0o777)
        self.assertEqual(wf.open_root(self.root).reason, wf.BAD_MODE)
        self.root.chmod(0o1777)
        result = wf.open_root(self.root)
        self.assertTrue(result.ok)
        os.close(result.data)
        self.root.chmod(0o700)

    def test_open_root_refuses_another_owner(self):
        if os.geteuid() == 0:
            self.skipTest('root owns everything it stats')
        self.assertEqual(wf.open_root('/').reason, wf.BAD_OWNER)
        result = wf.open_root('/', owner_uid=0)
        self.assertTrue(result.ok)
        os.close(result.data)

    def test_open_root_absent_and_not_a_directory(self):
        self.assertEqual(wf.open_root(self.root / 'none').reason, wf.ABSENT)
        self.assertEqual(wf.open_root(self.victim).reason, wf.NOT_DIRECTORY)

    def test_open_child_creates_and_opens(self):
        result = wf.open_child(self.dirfd, 'T-1', create=True)
        self.assertTrue(result.ok)
        try:
            self.assertTrue(wf.append_line(result.data, 'f', 'x\n').ok)
        finally:
            os.close(result.data)
        self.assertEqual((self.root / 'T-1' / 'f').read_text(), 'x\n')
        self.assertEqual(
            stat.S_IMODE((self.root / 'T-1').stat().st_mode), 0o700)

    def test_open_child_replaced_by_a_link_is_refused(self):
        os.symlink(self.outside, self.root / 'T-1')
        for create in (False, True):
            result = wf.open_child(self.dirfd, 'T-1', create=create)
            self.assertFalse(result.ok)
            self.assertEqual(result.reason, wf.LINK)
        self.assertEqual([p.name for p in self.outside.iterdir()],
                         ['victim.txt'])

    def test_open_child_bad_names(self):
        for name in ('..', 'a/b', ''):
            self.assertEqual(wf.open_child(self.dirfd, name).reason,
                             wf.BAD_NAME)


class NothingRaises(_Dir):
    def test_closed_descriptor(self):
        fd = os.open(self.root, os.O_RDONLY | os.O_DIRECTORY)
        os.close(fd)
        for call in (lambda: wf.read_one_shot(fd, 'a'),
                     lambda: wf.read_tail(fd, 'a'),
                     lambda: wf.append_line(fd, 'a', 'x'),
                     lambda: wf.write_atomic(fd, 'a', 'x'),
                     lambda: wf.create_new(fd, 'a', 'x'),
                     lambda: wf.open_lock(fd, 'a'),
                     lambda: wf.open_child(fd, 'a', create=True),
                     lambda: wf.remove(fd, 'a')):
            self.assertFalse(call().ok)

    def test_json_content_is_never_evaluated(self):
        (self.root / 'x.json').write_text(
            json.dumps({'cmd': '$(touch %s)' % (self.outside / 'ran')}))
        data = wf.read_json(self.dirfd, 'x.json').data
        self.assertIn('cmd', data)
        self.assertFalse((self.outside / 'ran').exists())


if __name__ == '__main__':
    unittest.main()
