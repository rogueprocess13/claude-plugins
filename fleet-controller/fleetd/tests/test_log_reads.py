"""fleetd's reads of a ticket's logs, and the hold for a log it cannot read
(control-trust-audit, slice S6).

Run: python3 -m pytest fleet-controller/fleetd/tests/test_log_reads.py -v

Four parts:

  Reader    `worker_file.LogLines` and its list and text forms: for honest
            input the lines are what a plain `open()` gave; a link, a FIFO,
            a socket, a directory, a file that may not be opened and a file
            over the limit are refused and nothing blocks or raises.
  Sites     every converted reader of `supervisor.py`, `gate_hold.py`,
            `phase_dispatch.py`, `orchestration.py` and `pusher.py`, called
            through its production function on fixture logs, against the
            values recorded from the plain reads (`log_read_sites.py`).
  Hold      a ticket whose log cannot be read is held with `LOG_UNREADABLE`
            for that cycle, another ticket goes on in the same cycle, one
            notice is sent, and the hold clears by itself.
  Static    the count of plain reads left in the five modules only goes
            down.

These rules apply with every setting unset.
"""
import contextlib
import io
import json
import os
import re
import signal
import socket
import sys
import tempfile
import time
import tracemalloc
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import log_hold  # noqa: E402
from fleetd import supervisor as sup  # noqa: E402
from fleetd import worker_file  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import log_read_sites as sites_mod  # noqa: E402

TID = sites_mod.TID
FLEETD = Path(sup.__file__).resolve().parent
MIB = 1024 * 1024


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Alarm:
    """Fail, rather than hang, when the body blocks."""

    def __init__(self, seconds=20):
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


def _quiet(call):
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        return call(), err.getvalue()


def _reset_reader():
    worker_file._reported.clear()
    worker_file._warned.clear()
    worker_file._unreadable.clear()
    worker_file._limit_cache = None


def _plant(path, kind):
    """Put something that is not an honest log at `path`; return a cleanup
    callable."""
    path = Path(path)
    if path.is_symlink() or path.exists():
        path.unlink()
    if kind == 'link':
        target = path.parent / f'{path.name}.target'
        target.write_text('2026-01-01T00:00:22Z|META|outcome|info|done: x\n')
        path.symlink_to(target)
    elif kind == 'fifo':
        os.mkfifo(path)
    elif kind == 'socket':
        sock = socket.socket(socket.AF_UNIX)
        sock.bind(str(path))
        sock.close()
    elif kind == 'directory':
        path.mkdir()
    elif kind == 'oversize':
        path.write_bytes(b'x' * 40 + b'\n')
    else:
        raise AssertionError(kind)


#: kind -> the reason code the reader gives. `oversize` needs a small limit.
REFUSED = {'link': worker_file.LINK, 'fifo': worker_file.NOT_REGULAR,
           'socket': worker_file.NOT_REGULAR,
           'directory': worker_file.NOT_REGULAR,
           'oversize': worker_file.OVERSIZE}


class _Tmp(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.dir = Path(self._tmp.name).resolve()
        _reset_reader()
        self.addCleanup(_reset_reader)


# ── Reader ──────────────────────────────────────────────────────────────────

class ReaderHonestInput(_Tmp):

    def test_lines_are_what_a_plain_open_gave(self):
        seen = 0
        for name, files in sorted(sites_mod.fixtures().items()):
            for kind, data in files.items():
                if data is None:
                    continue
                with self.subTest(fixture=name, file=kind):
                    path = self.dir / 'f.log'
                    path.write_bytes(data)
                    with open(path) as fh:
                        loop = list(fh)
                    with open(path) as fh:
                        whole = fh.read()
                    with open(path, newline='') as fh:
                        raw = fh.read()
                    log = worker_file.LogLines(path)
                    self.assertEqual(list(log), loop)
                    self.assertEqual(log.reason, '')
                    self.assertEqual(
                        worker_file.log_lines_path(path).data,
                        whole.splitlines())
                    self.assertEqual(
                        worker_file.log_text_path(path).data, whole)
                    self.assertEqual(
                        worker_file.log_text_path(path, newline='').data,
                        raw)
                    self.assertEqual(
                        worker_file.log_tail_lines(path), whole.splitlines())
                    self.assertEqual(sum(1 for _ in worker_file.LogLines(
                        path)), len(loop))
                    seen += 1
        self.assertGreater(seen, 60)

    def test_a_line_longer_than_the_buffer_and_a_file_of_many_buffers(self):
        path = self.dir / 'f.log'
        long_line = 'a' * (3 * worker_file._LOG_CHUNK + 7)
        text = ''.join(f'{i}|{long_line if i % 50 == 0 else "b"}\n'
                       for i in range(400)) + 'last'
        path.write_text(text)
        with open(path) as fh:
            self.assertEqual(list(worker_file.LogLines(path)), list(fh))

    def test_bytes_that_are_not_utf8_are_replaced_and_nothing_raises(self):
        path = self.dir / 'f.log'
        path.write_bytes(b'a|\xff\xfe|b\nok\n')
        self.assertEqual(list(worker_file.LogLines(path)),
                         ['a|��|b\n', 'ok\n'])
        self.assertEqual(worker_file.log_lines(path),
                         ['a|��|b', 'ok'])

    def test_a_missing_file_is_absent_and_silent(self):
        for path in (self.dir / 'none.log', self.dir / 'no-dir' / 'x.log'):
            with self.subTest(path=path.name):
                log, err = _quiet(lambda: worker_file.LogLines(path))
                self.assertEqual(log.reason, worker_file.ABSENT)
                self.assertEqual(list(log), [])
                self.assertEqual(err, '')
                self.assertEqual(worker_file.log_lines(path), [])
                self.assertEqual(worker_file.unreadable(), {})
        self.assertEqual(worker_file.log_lines(''), [])
        self.assertEqual(worker_file.log_lines(None), [])
        self.assertEqual(worker_file.log_tail_lines(''), [])


class ReaderRefusals(_Tmp):

    def test_each_kind_is_refused_without_blocking(self):
        for kind, reason in REFUSED.items():
            with self.subTest(kind=kind):
                _reset_reader()
                path = self.dir / f'{kind}.log'
                _plant(path, kind)
                limit = 8 if kind == 'oversize' else None
                with _Alarm():
                    log, err = _quiet(
                        lambda: worker_file.LogLines(path, limit))
                    self.assertEqual(log.reason, reason)
                    self.assertEqual(list(log), [])
                    self.assertFalse(log.ok)
                    lines, _ = _quiet(
                        lambda: worker_file.log_lines_path(path, limit))
                    self.assertEqual((lines.ok, lines.reason),
                                     (False, reason))
                    text, _ = _quiet(
                        lambda: worker_file.log_text_path(path, limit))
                    self.assertEqual(text.reason, reason)
                    probe = worker_file.probe_log_path(path, limit)
                    self.assertEqual(probe.reason, reason)
                # One line, with the reason and the path, no content.
                self.assertEqual(err.count('\n'), 1, err)
                self.assertIn(f'refused ({reason})', err)
                self.assertNotIn('outcome', err)
                self.assertEqual(worker_file.unreadable(),
                                 {str(path): reason})

    def test_the_tail_reader_refuses_a_link_and_a_fifo(self):
        for kind in ('link', 'fifo', 'directory'):
            with self.subTest(kind=kind):
                _reset_reader()
                path = self.dir / f'{kind}.log'
                _plant(path, kind)
                with _Alarm():
                    lines, err = _quiet(
                        lambda: worker_file.log_tail_lines(path))
                self.assertEqual(lines, [])
                self.assertIn(REFUSED[kind], err)
                self.assertEqual(worker_file.unreadable(),
                                 {str(path): REFUSED[kind]})

    @unittest.skipIf(os.geteuid() == 0, 'root may open any file')
    def test_a_file_that_may_not_be_opened(self):
        path = self.dir / 'p.log'
        path.write_text('a\n')
        path.chmod(0)
        self.addCleanup(path.chmod, 0o600)
        log, _ = _quiet(lambda: worker_file.LogLines(path))
        self.assertEqual(log.reason, worker_file.ERROR)
        self.assertEqual(worker_file.unreadable(),
                         {str(path): worker_file.ERROR})

    def test_a_file_that_grows_past_the_limit_while_it_is_read(self):
        path = self.dir / 'g.log'
        path.write_text('1\n2\n')
        log = worker_file.LogLines(path, limit=10)
        self.assertEqual(log.reason, '')
        with open(path, 'a') as fh:
            fh.write('x' * 100 + '\n')
        got, _ = _quiet(lambda: list(log))
        # Some lines came out, and the caller is told to drop them.
        self.assertEqual(log.reason, worker_file.OVERSIZE)
        self.assertLessEqual(sum(len(x) for x in got), 11)
        self.assertEqual(worker_file.unreadable(),
                         {str(path): worker_file.OVERSIZE})
        text, _ = _quiet(lambda: worker_file.log_text_path(path, limit=10))
        self.assertFalse(text.ok)

    def test_a_good_read_takes_the_file_out_of_the_table(self):
        path = self.dir / 'x.log'
        _plant(path, 'fifo')
        _quiet(lambda: worker_file.log_lines(path))
        self.assertIn(str(path), worker_file.unreadable())
        path.unlink()
        path.write_text('a\n')
        self.assertEqual(worker_file.log_lines(path), ['a'])
        self.assertEqual(worker_file.unreadable(), {})
        # A missing file clears it too.
        _plant(path, 'fifo')
        _quiet(lambda: worker_file.log_lines(path))
        path.unlink()
        worker_file.probe_log_path(path)
        self.assertEqual(worker_file.unreadable(), {})

    def test_a_second_hard_link_is_read_with_one_warning(self):
        path = self.dir / 'h.log'
        path.write_text('a\nb\n')
        os.link(path, self.dir / 'other')
        got, err = _quiet(lambda: (worker_file.log_lines(path),
                                   worker_file.log_lines(path)))
        self.assertEqual(got, (['a', 'b'], ['a', 'b']))
        self.assertEqual(err.count('second hard link'), 1)


class ReadLimitSetting(_Tmp):

    def test_values(self):
        default = 64 * MIB
        cases = [(None, default), ('', default), ('  ', default),
                 ('1', MIB), ('64', default), ('256', 256 * MIB),
                 (' 8 ', 8 * MIB), ('0', default), ('-1', default),
                 ('1.5', default), ('abc', default), ('1e3', default),
                 ('٣', default)]
        for raw, want in cases:
            with self.subTest(raw=raw):
                env = {} if raw is None else {'FLEET_LOG_READ_LIMIT_MB': raw}
                got, _ = _quiet(lambda: worker_file.log_read_limit(env))
                self.assertEqual(got, want)
        self.assertEqual(worker_file.LOG_READ_LIMIT, default)

    def test_a_bad_value_is_one_warning_that_names_the_setting(self):
        with mock.patch.dict(os.environ,
                             {'FLEET_LOG_READ_LIMIT_MB': 'lots'}):
            got, err = _quiet(lambda: (worker_file.log_read_limit(),
                                       worker_file.log_read_limit()))
        self.assertEqual(got, (64 * MIB, 64 * MIB))
        self.assertEqual(err.count('\n'), 1, err)
        self.assertIn('FLEET_LOG_READ_LIMIT_MB', err)

    def test_the_setting_is_read_once_and_used_by_the_readers(self):
        path = self.dir / 'big.log'
        path.write_bytes(b'x' * (MIB + 10))
        with mock.patch.dict(os.environ, {'FLEET_LOG_READ_LIMIT_MB': '1'}):
            log, _ = _quiet(lambda: worker_file.LogLines(path))
            self.assertEqual(log.reason, worker_file.OVERSIZE)
        # Cached: a later change of the environment is not seen.
        with mock.patch.dict(os.environ, {'FLEET_LOG_READ_LIMIT_MB': '9'}):
            self.assertEqual(worker_file.log_read_limit(), MIB)


class ReaderMemory(_Tmp):
    """A count or a sum never holds the file: the peak of traced memory
    while a 24 MiB log is read stays far below the file's size."""

    SIZE = 24 * MIB

    def _big(self, name, line):
        path = self.dir / name
        chunk = (line + '\n').encode() * 4096
        with open(path, 'wb') as fh:
            for _ in range(self.SIZE // len(chunk) + 1):
                fh.write(chunk)
        self.lines = 4096 * (self.SIZE // len(chunk) + 1)
        return path

    def _peak(self, call):
        tracemalloc.start()
        try:
            result = call()
            return result, tracemalloc.get_traced_memory()[1]
        finally:
            tracemalloc.stop()

    def test_streaming_readers(self):
        from fleetd import gate_hold, pusher
        self._big(f'{TID}-outbox.jsonl',
                  '{"seq": 1, "event": "x", "data": {}}')
        log = self._big(f'{TID}-pipeline.log',
                        '2026-01-01T00:00:04Z|META|tokens|info|A:1/1/1')
        n_lines = self.lines
        readers = [
            ('supervisor._sum_tokens', lambda: sup._sum_tokens(str(log)),
             3 * n_lines),
            ('supervisor._count_log_lines',
             lambda: sup._count_log_lines(str(log)), n_lines),
            ('supervisor._read_confidence_actual',
             lambda: sup._read_confidence_actual(str(log)), None),
            ('gate_hold._gate_stop_recorded_for_hold',
             lambda: gate_hold._gate_stop_recorded_for_hold(
                 str(log), 'H9', ''), False),
            ('gate_hold._gate_passed_since_hold',
             lambda: gate_hold._gate_passed_since_hold(
                 str(log), '2026-01-01T00:00:00Z'), False),
            ('pusher._outbox_tail_seq',
             lambda: pusher._outbox_tail_seq(str(self.dir), TID), 1),
            ('pusher._read_outbox_entries',
             lambda: pusher._read_outbox_entries(str(self.dir), TID, 1), []),
        ]
        with mock.patch.dict(os.environ, {'FLEET_PIPELINE_LOG_DIR': ''}):
            for label, call, want in readers:
                with self.subTest(reader=label):
                    got, peak = self._peak(call)
                    self.assertEqual(got, want)
                    self.assertLess(peak, 2 * MIB, f'{label}: {peak} bytes')

    def test_no_read_asks_for_more_than_the_buffer(self):
        log = self._big('x.log', 'a|b|c|d|e')
        sizes = []
        real = os.read

        def counting(fd, n):
            sizes.append(n)
            return real(fd, n)

        with mock.patch.object(worker_file.os, 'read', counting):
            self.assertGreater(sum(1 for _ in worker_file.LogLines(log)), 0)
        self.assertGreater(len(sizes), 100)
        self.assertLessEqual(max(sizes), worker_file._LOG_CHUNK)

    def test_a_list_reader_reads_nothing_of_a_file_over_the_limit(self):
        log = self._big('y.log', 'a|b|c|d|e')
        calls = []
        real = os.read

        def counting(fd, n):
            calls.append(n)
            return real(fd, n)

        with mock.patch.object(worker_file.os, 'read', counting):
            result, _ = _quiet(
                lambda: worker_file.log_lines_path(log, limit=MIB))
        self.assertEqual(result.reason, worker_file.OVERSIZE)
        self.assertEqual(calls, [])


# ── Sites ───────────────────────────────────────────────────────────────────

class SitesAgainstTheRecordedPlainReads(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.want = json.loads(sites_mod.EXPECTED.read_text())
        _reset_reader()
        cls.got = sites_mod.run_all()

    def test_every_reader_on_every_fixture(self):
        self.assertEqual(sorted(self.got), sorted(self.want))
        checked = 0
        for fixture in sorted(self.want):
            self.assertEqual(sorted(self.got[fixture]),
                             sorted(self.want[fixture]), fixture)
            for label, value in self.want[fixture].items():
                with self.subTest(fixture=fixture, reader=label):
                    self.assertEqual(self.got[fixture][label], value)
                    checked += 1
        self.assertGreaterEqual(checked, 14 * 24)

    def test_the_recording_is_not_empty_of_meaning(self):
        # A recording of defaults would prove nothing: these values come
        # from the fixture's content, counted by hand.
        done = self.want['done-lf-nl']
        self.assertEqual(done['supervisor._sum_tokens'], 147)
        self.assertEqual(done['supervisor._count_log_lines'], 24)
        self.assertIs(done['supervisor._log_reached_terminal'], True)
        self.assertEqual(done['supervisor._read_confidence_actual'], 0.5)
        self.assertEqual(done['pusher._outbox_tail_seq'], 4)
        self.assertEqual(done['orchestration._last_log_msg'][:3],
                         ['Smooth', '42', 'a|b'])
        self.assertEqual(
            done['gate_hold._count_gate_fetch_probe_attempts'], 2)
        opened = self.want['open-crlf-nonl']
        self.assertEqual(opened['supervisor._count_log_lines'], 12)
        self.assertEqual(opened['supervisor._open_run_id'], 'TST-1-r1')
        self.assertEqual(
            opened['supervisor._find_unreleased_human_hold']['reason'],
            'a café question')
        # The two forms differ on a form feed, and each reader kept its own.
        feed = self.want['feed-lf-nl']
        self.assertEqual(feed['supervisor._count_log_lines'], 25)
        self.assertEqual(
            len(feed['supervisor log lines (every Supervisor method)']), 26)
        self.assertIn('\r', self.want['done-crlf-nl'][
            'orchestration._log_text'])


class SitesOnAFileThatIsRefused(_Tmp):
    """With a link, a FIFO or an oversize file at every name, each reader
    returns what it returns for a missing file, does not block, and the
    file is noted for the hold."""

    def test_each_reader_gives_its_cannot_read_value(self):
        want = json.loads(sites_mod.EXPECTED.read_text())['absent']
        for kind in ('link', 'fifo', 'directory', 'oversize'):
            directory = self.dir / kind
            directory.mkdir()
            paths = sites_mod.lay_out(directory, {})
            for path in paths.values():
                _plant(path, kind)
            _reset_reader()
            if kind == 'oversize':
                worker_file._limit_cache = 8
            with sites_mod.clean_env(), _Alarm(60), \
                    contextlib.redirect_stderr(io.StringIO()):
                for label, call in sites_mod.sites(directory, paths):
                    with self.subTest(kind=kind, reader=label):
                        got = json.loads(json.dumps(call()))
                        self.assertEqual(got, want[label])
            noted = worker_file.unreadable()
            for key in ('log', 'outbox', 'activity', 'heartbeat', 'ctl'):
                with self.subTest(kind=kind, noted=key):
                    self.assertEqual(noted.get(str(paths[key])),
                                     REFUSED[kind])


class LogLargerThanTheTailWindow(_Tmp):
    """The terminal check reads the tail; the loop counts read the whole
    log. Both are what the plain read gave for a log of 9 MiB."""

    def test_terminal_state_and_loop_counts(self):
        from fleetd import phase_dispatch
        log = self.dir / f'{TID}-pipeline.log'
        pad = '2026-01-01T00:00:03Z|IMPLEMENT|note|info|' + 'p' * 200
        head = ['2026-01-01T00:00:00Z|META|schema|info|1',
                '2026-01-01T00:00:01Z|VERIFY|verify|fail|attempt 1',
                '2026-01-01T00:00:02Z|VERIFY|verify|fail|attempt 2']
        body = [pad] * (9 * MIB // (len(pad) + 1))
        for tail, terminal in (
                (['2026-01-02T00:00:00Z|META|outcome|info|done: ok',
                  '2026-01-02T00:00:01Z|META|worker-exit|done|code=0'], True),
                (['2026-01-02T00:00:00Z|IMPLEMENT|implement|start|'], False)):
            with self.subTest(terminal=terminal):
                log.write_text('\n'.join(head + body + tail) + '\n')
                self.assertGreater(log.stat().st_size,
                                   worker_file.TAIL_WINDOW)
                plain = log.read_text().splitlines()
                with sites_mod.clean_env():
                    self.assertIs(
                        sup._log_reached_terminal(str(self.dir), TID),
                        terminal)
                    lines = sup._log_lines(str(log))
                    self.assertEqual(lines, plain)
                    self.assertEqual(sup._count_log_lines(str(log)),
                                     len(plain))
                    counters = phase_dispatch.resolve_loop_counters(
                        lines, [])
                self.assertEqual(
                    counters, phase_dispatch.resolve_loop_counters(plain, []))
                # The verify lines are in the head, outside the tail window.
                self.assertGreaterEqual(counters['VERIFY_ATTEMPTS'], 1)
                self.assertNotIn('VERIFY|verify', '\n'.join(
                    worker_file.log_tail_lines(log)))


# ── Hold ────────────────────────────────────────────────────────────────────

GOOD = 'TST-2'
RUNNING_LOG = ('2026-01-01T00:00:00Z|META|schema|info|1\n'
               '2026-01-01T00:00:01Z|IMPLEMENT|implement|start|\n')
TERMINAL_LOG = RUNNING_LOG + '2026-01-01T00:00:09Z|META|outcome|info|done: ok\n'


class _Fleet(unittest.TestCase):
    """A supervisor over a scratch state directory that is also the log
    directory, spawning a short real process for a worker."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.state = Path(self._tmp.name).resolve() / 'logs'
        self.state.mkdir()
        env = {k: v for k, v in os.environ.items()
               if k not in ('FLEET_CONTROL_STATE_DIR',
                            'FLEET_WORKER_EXCHANGE_DIR',
                            'FLEET_LOG_READ_LIMIT_MB')}
        env.update({'FLEET_PIPELINE_LOG_DIR': str(self.state),
                    'REPOS_ROOT': str(self.state.parent)})
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        _reset_reader()
        self.addCleanup(_reset_reader)
        self.sup = sup.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 't.pid'),
            spawn_enabled=True, max_concurrent=4)
        self.notices = []
        self.reconciled = []
        for name, fake in (
                ('_notify_control',
                 lambda thread, text: self.notices.append((thread, text))),
                ('reconcile_orphaned_tickets',
                 lambda scope_tids=None: self.reconciled.append(
                     list(scope_tids or [])))):
            patch = mock.patch.object(self.sup, name, fake)
            patch.start()
            self.addCleanup(patch.stop)
        patch = mock.patch.object(sup, '_notify_worker_event',
                                  lambda *a, **k: None)
        patch.start()
        self.addCleanup(patch.stop)
        self._pids = []
        self.addCleanup(self._kill)
        self.out = io.StringIO()

    def _kill(self):
        for pid in self._pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            try:
                os.waitpid(pid, 0)
            except ChildProcessError:
                pass

    def log(self, tid):
        return self.state / f'{tid}-pipeline.log'

    def queue(self, *tids):
        path = self.state / (
            f'fleet-{sup.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        with open(path, 'a') as fh:
            for tid in tids:
                fh.write(json.dumps({
                    'tid': tid, 'reason': 'dispatched', 'generation': 1,
                    'timestamp': datetime.now(timezone.utc).isoformat(),
                }) + '\n')

    def queued(self):
        return [e['tid'] for e in sup._read_queue_entries(self.state)]

    def cycle(self, worker='pass'):
        """The parts of one main-loop cycle that act on a ticket."""
        with _Alarm(180), contextlib.redirect_stdout(self.out), \
                contextlib.redirect_stderr(self.out):
            self.sup._log_hold_pass()
            self.sup._reap_children()
            consumed = self.sup._consume_queue(
                cmd_override=[sys.executable, '-c', worker])
        for tid in consumed:
            child = self.sup._children.get(tid)
            if child:
                self._pids.append(child['pid'])
        return consumed

    def reap_all(self):
        deadline = time.monotonic() + 150
        while len(self.sup._children) and time.monotonic() < deadline:
            with contextlib.redirect_stdout(self.out), \
                    contextlib.redirect_stderr(self.out):
                self.sup._reap_children()
            time.sleep(0.05)
        self.assertEqual(len(self.sup._children), 0, 'a worker was not reaped')

    def held(self):
        return {h['tid']: h['reason']
                for h in self.sup._health_state['log_unreadable']}

    def exit_action(self, tid, generation=1):
        record = self.state / f'{tid}-gen{generation}-exit.json'
        return json.loads(record.read_text()).get('action')


class HoldAtDispatch(_Fleet):

    def _one_kind(self, kind):
        if kind == 'oversize':
            worker_file._limit_cache = 8
        _plant(self.log(TID), kind)
        self.queue(TID, GOOD)

        # Cycle 1: the other ticket is spawned, this one is not.
        started = time.monotonic()
        consumed = self.cycle()
        elapsed = time.monotonic() - started
        self.assertEqual(consumed, {GOOD})
        self.assertEqual(self.queued(), [TID])
        self.assertIsNone(self.sup._children.get(TID))
        self.assertEqual(self.held(), {TID: REFUSED[kind]})
        self.assertLess(elapsed, 10, 'the cycle waited for the file')
        self.assertEqual(len(self.notices), 1)
        thread, text = self.notices[0]
        self.assertEqual(thread, TID)
        self.assertIn('LOG_UNREADABLE', text)
        self.assertIn(f'{TID}-pipeline.log', text)
        self.assertNotIn(str(self.state), text)
        printed = self.out.getvalue()
        self.assertEqual(printed.count(
            f'{TID} held — LOG_UNREADABLE ({REFUSED[kind]})'), 1)
        state_file = json.loads(
            (self.state / log_hold.STATE_FILE).read_text())
        self.assertEqual([(h['tid'], h['code'], h['reason'], h['file'])
                          for h in state_file['held']],
                         [(TID, 'LOG_UNREADABLE', REFUSED[kind],
                           f'{TID}-pipeline.log')])
        self.assertEqual(state_file['pid'], os.getpid())

        # Cycles 2 and 3: still held, nothing more is told.
        self.reap_all()
        for _ in range(2):
            self.assertEqual(self.cycle(), set())
        self.assertEqual(self.queued(), [TID])
        self.assertEqual(len(self.notices), 1)
        self.assertEqual(self.out.getvalue().count('held — LOG_UNREADABLE'),
                         1)

        # The file is put right: the hold clears and the ticket starts.
        if kind == 'directory':
            self.log(TID).rmdir()
        else:
            self.log(TID).unlink()
        self.log(TID).write_text(RUNNING_LOG[:20] + '\n' if kind == 'oversize'
                                 else RUNNING_LOG)
        if kind == 'oversize':
            worker_file._limit_cache = None
        self.assertEqual(self.cycle(), {TID})
        self.assertEqual(self.held(), {})
        self.assertEqual(self.queued(), [])
        self.assertIn(f'{TID} — LOG_UNREADABLE cleared', self.out.getvalue())
        self.assertEqual(json.loads(
            (self.state / log_hold.STATE_FILE).read_text())['held'], [])
        self.assertEqual(len(self.notices), 1)
        self.reap_all()

    def test_a_fifo(self):
        self._one_kind('fifo')

    def test_a_link(self):
        self._one_kind('link')

    def test_a_directory(self):
        self._one_kind('directory')

    def test_a_log_over_the_limit(self):
        self._one_kind('oversize')

    def test_a_link_to_a_terminal_log_does_not_drop_the_queue_entry(self):
        # Before: fleetd followed the link, read "done" and removed the
        # entry as stale. Now the link says nothing and the entry stays.
        _plant(self.log(TID), 'link')
        self.queue(TID)
        self.assertEqual(self.cycle(), set())
        self.assertEqual(self.queued(), [TID])
        self.assertNotIn('fleet-stale-queue-drop', self.out.getvalue())

    def test_an_unreadable_outbox_holds_the_ticket_too(self):
        self.log(TID).write_text(RUNNING_LOG)
        _plant(self.state / f'{TID}-outbox.jsonl', 'fifo')
        self.queue(TID)
        self.assertEqual(self.cycle(), set())
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})
        self.assertIn(f'{TID}-outbox.jsonl', self.notices[0][1])

    def test_a_missing_log_is_not_a_hold(self):
        self.queue(TID)
        self.assertEqual(self.cycle(), {TID})
        self.assertEqual(self.held(), {})
        self.assertEqual(self.notices, [])
        self.assertFalse((self.state / log_hold.STATE_FILE).exists())
        self.reap_all()

    def _restarted(self):
        again = sup.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 'u.pid'),
            spawn_enabled=True)
        sent = []
        with mock.patch.object(again, '_notify_control',
                               lambda thread, text: sent.append(thread)), \
                contextlib.redirect_stdout(self.out), _Alarm():
            again._log_hold_pass()
            again._log_hold_pass()
        self.assertEqual([h['tid'] for h in
                          again._health_state['log_unreadable']], [TID])
        return sent

    def test_a_restarted_fleetd_sends_the_notice_once_more(self):
        # The layout is not split: the state file is in a directory a
        # worker can write, so its "already told" entries are not used
        # (an entry there could keep a real hold quiet). One more notice
        # per restart, and no more in the passes after it.
        _plant(self.log(TID), 'fifo')
        self.queue(TID)
        self.cycle()
        self.assertEqual(len(self.notices), 1)
        self.assertEqual(self._restarted(), [TID])

    def test_a_restarted_fleetd_in_the_split_layout_does_not_send_again(
            self):
        _plant(self.log(TID), 'fifo')
        self.queue(TID)
        self.cycle()
        self.assertEqual(len(self.notices), 1)
        with mock.patch.object(log_hold.control_state, 'split',
                               lambda environ=None: True):
            self.assertEqual(self._restarted(), [])

    def test_the_hold_reconcile_pass_asks_no_gate_about_an_unreadable_log(
            self):
        rows = [{'tid': TID, 'hold_kind': 'gate', 'hold_id': 'H1'}]
        _plant(self.log(TID), 'fifo')
        asked = []
        with mock.patch.object(sup, '_store_held_tickets',
                               lambda state_dir: rows, create=True), \
                mock.patch.object(
                    sup._gate_hold_mod, 'reconcile_hold',
                    lambda *a, **k: asked.append(a) or (_ for _ in ()).throw(
                        AssertionError('the gate was asked'))), \
                contextlib.redirect_stdout(self.out), \
                contextlib.redirect_stderr(self.out), _Alarm():
            self.sup._hold_reconcile_pass()
            self.assertEqual(asked, [])
            # The same row over a log that can be read: the gate is asked.
            self.log(TID).unlink()
            self.log(TID).write_text(RUNNING_LOG)
            self.sup._hold_reconcile_pass()
            self.assertEqual(len(asked), 1)


class HoldAtReap(_Fleet):

    def _run_then_plant(self, kind):
        """Spawn the ticket, make its log unreadable while it runs, reap."""
        self.log(TID).write_text(RUNNING_LOG)
        self.queue(TID)
        self.assertEqual(self.cycle(worker='import time; time.sleep(0.3)'),
                         {TID})
        _plant(self.log(TID), kind)
        with _Alarm(60):
            self.reap_all()

    def test_the_exit_is_recorded_and_nothing_is_decided(self):
        self._run_then_plant('link')
        self.assertEqual(self.exit_action(TID),
                         'held: LOG_UNREADABLE (link)')
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.held(), {TID: worker_file.LINK})
        self.assertIn(TID, self.sup._log_hold_redrive)
        # The link's target says "done": it was not believed.
        record = json.loads(
            (self.state / f'{TID}-gen1-exit.json').read_text())
        self.assertIs(record['terminal'], False)
        self.cycle()
        self.cycle()
        self.assertEqual(self.reconciled, [])
        self.assertEqual(len(self.notices), 1)

    def test_when_the_log_is_back_and_not_terminal_the_reconcile_runs(self):
        self._run_then_plant('fifo')
        self.cycle()
        self.log(TID).unlink()
        self.log(TID).write_text(RUNNING_LOG)
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.exit_action(TID), 'reconcile-attempted')
        self.assertEqual(self.held(), {})
        self.assertEqual(self.sup._log_hold_redrive, {})
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])

    def test_when_the_log_is_back_and_terminal_nothing_is_restarted(self):
        self._run_then_plant('fifo')
        self.log(TID).unlink()
        self.log(TID).write_text(TERMINAL_LOG)
        self.cycle()
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.exit_action(TID), 'terminal')
        self.assertEqual(self.held(), {})

    def test_an_advance_decided_while_the_log_is_unreadable_is_not_acted_on(
            self):
        from fleetd import phase_dispatch
        _plant(self.log(TID), 'fifo')
        decision = phase_dispatch._terminal(0, detail='x')
        with mock.patch.object(
                sup._orchestration_mod, 'finalize_terminal',
                lambda *a, **k: self.fail('a terminal was written')), \
                contextlib.redirect_stdout(self.out), \
                contextlib.redirect_stderr(self.out), _Alarm():
            acted = self.sup._act_on_next_step_locked(
                TID, decision, None, str(self.log(TID)), '', '', 'r', {})
        self.assertIs(acted, False)
        self.assertEqual(self.sup._log_hold_redrive, {TID: ('reconcile',)})


class LogHoldsUnit(_Tmp):

    def _holds(self, clock):
        return log_hold.LogHolds(
            self.dir, lambda tid: [self.dir / f'{tid}-pipeline.log'],
            lambda: self.dir, now=lambda: clock[0])

    def test_one_notice_per_ticket_and_reason_within_a_day(self):
        clock = [1000.0]
        holds = self._holds(clock)
        path = self.dir / f'{TID}-pipeline.log'
        told = []
        for step in range(6):
            _plant(path, 'fifo')
            _quiet(lambda: holds.check(TID))
            new = holds.take_new()
            told += new
            for tid, reason, _name, notify in new:
                if notify:
                    holds.noticed(tid, reason)
            path.unlink()
            holds.check(TID)
            self.assertEqual(holds.take_cleared(), [TID])
            clock[0] += 60
        self.assertEqual([t[3] for t in told],
                         [True, False, False, False, False, False])
        # Another reason is another notice; a day later, one more.
        _plant(path, 'link')
        _quiet(lambda: holds.check(TID))
        self.assertEqual([t[1:] for t in holds.take_new()],
                         [(worker_file.LINK, path.name, True)])
        path.unlink()
        holds.check(TID)
        clock[0] += log_hold.NOTICE_AGAIN_SECS
        _plant(path, 'fifo')
        _quiet(lambda: holds.check(TID))
        self.assertEqual([t[3] for t in holds.take_new()], [True])

    def test_a_reader_refusal_between_probes_holds_the_ticket(self):
        clock = [0.0]
        holds = self._holds(clock)
        activity = self.dir / f'{TID}-activity.log'
        _plant(activity, 'fifo')
        _quiet(lambda: worker_file.log_lines(activity))
        _quiet(lambda: worker_file.log_lines(self.dir / 'other' / 'x.log'))
        self.assertEqual(holds.noted_tids(), {TID})
        self.assertEqual(holds.check(TID), worker_file.NOT_REGULAR)
        self.assertEqual(holds.snapshot()[0]['file'], activity.name)

    def test_a_full_table_still_notes_a_new_refusal(self):
        # Entries of tickets nobody reads any more must not keep the
        # newest refusal out: the oldest entry makes room.
        holds = self._holds([0.0])
        for n in range(worker_file._UNREADABLE_MAX):
            worker_file._note(str(self.dir / f'OLD-{n}-activity.log'),
                              worker_file.LINK)
        # One that is read again is not the oldest any more.
        worker_file._note(str(self.dir / 'OLD-0-activity.log'),
                          worker_file.LINK)
        activity = self.dir / f'{TID}-activity.log'
        _plant(activity, 'fifo')
        _quiet(lambda: worker_file.log_lines(activity))
        table = worker_file.unreadable()
        self.assertEqual(len(table), worker_file._UNREADABLE_MAX)
        self.assertIn(str(activity), table)
        self.assertIn(str(self.dir / 'OLD-0-activity.log'), table)
        self.assertNotIn(str(self.dir / 'OLD-1-activity.log'), table)
        self.assertIn(TID, holds.noted_tids())
        self.assertEqual(holds.check(TID), worker_file.NOT_REGULAR)

    def test_the_ticket_of_a_file_name(self):
        d = self.dir
        cases = {d / 'A-1-pipeline.log': 'A-1',
                 d / 'A-1-pipeline.log.verify-ctl': 'A-1',
                 d / 'A-1-outbox.jsonl': 'A-1',
                 d / 'A-1-activity.log': 'A-1',
                 d / '-pipeline.log': '', d / 'A-1-env.sh': '',
                 d / 'sub' / 'A-1-pipeline.log': '', 'A-1-pipeline.log': ''}
        for path, want in cases.items():
            with self.subTest(path=str(path)):
                self.assertEqual(log_hold.tid_of(path, d), want)

    def test_a_check_that_fails_reads_as_readable_and_does_not_raise(self):
        holds = log_hold.LogHolds(
            self.dir, lambda tid: 1 / 0, lambda: self.dir)
        got, err = _quiet(lambda: holds.check(TID))
        self.assertEqual(got, '')
        self.assertIn('ZeroDivisionError', err)
        self.assertNotIn(str(self.dir), err)

    def test_the_notice_names_no_path_and_no_content(self):
        for reason in (worker_file.LINK, worker_file.NOT_REGULAR,
                       worker_file.OVERSIZE, worker_file.ERROR):
            text = log_hold.notice_text(TID, reason, f'{TID}-pipeline.log')
            self.assertIn('LOG_UNREADABLE', text)
            self.assertIn(TID, text)
            self.assertNotIn('/', text)
        self.assertIn('FLEET_LOG_READ_LIMIT_MB', log_hold.notice_text(
            TID, worker_file.OVERSIZE, 'x'))


class LargestLogLine(_Fleet):

    def test_one_line_with_a_name_and_a_size_when_a_larger_log_is_seen(self):
        self.log(TID).write_text(RUNNING_LOG)
        self.queue(TID)
        # The worker lives until the last check, however slow a cycle is.
        done = self.log(TID).with_name('worker-may-end')
        self.cycle('import os, time\n'
                   f'while not os.path.exists({str(done)!r}):\n'
                   '    time.sleep(0.05)')
        size = len(RUNNING_LOG)
        line = (f'largest pipeline log seen: {TID}-pipeline.log {size} '
                f'bytes')
        self.assertEqual(self.out.getvalue().count(line), 1)
        self.cycle()
        self.assertEqual(self.out.getvalue().count('largest pipeline log'),
                         1)
        self.assertNotIn('IMPLEMENT', self.out.getvalue())
        # A log that grows a little prints nothing; a doubled one prints.
        with open(self.log(TID), 'a') as fh:
            fh.write('2026-01-01T00:00:09Z|META|note|info|x\n')
        self.cycle()
        self.assertEqual(self.out.getvalue().count('largest pipeline log'),
                         1)
        with open(self.log(TID), 'a') as fh:
            fh.write('2026-01-01T00:00:09Z|META|note|info|x\n' * 200)
        self.cycle()
        self.assertEqual(self.out.getvalue().count('largest pipeline log'),
                         2)
        done.touch()
        self.reap_all()


class ReadsPerCycle(_Fleet):
    """How often one cycle reads a queued ticket's log from its first line.
    Before this change the queue pass made two such reads per ticket per
    cycle (the terminal check and the foreign-run check); now it is one,
    plus one read of the tail."""

    def test_whole_reads_and_tail_reads_of_one_queued_ticket(self):
        self.log(TID).write_text(RUNNING_LOG)
        self.queue(TID)
        whole, tail = [], []
        real_lines, real_tail = worker_file.LogLines, \
            worker_file.read_tail_text_path

        class Counting(real_lines):
            def __init__(self, path, *a, **k):
                if str(path).endswith('-pipeline.log'):
                    whole.append(str(path))
                super().__init__(path, *a, **k)

        def counting_tail(path, *a, **k):
            tail.append(str(path))
            return real_tail(path, *a, **k)

        with mock.patch.object(worker_file, 'LogLines', Counting), \
                mock.patch.object(worker_file, 'read_tail_text_path',
                                  counting_tail), \
                mock.patch.object(sup, 'spawn_whole_ticket',
                                  lambda **k: (_ for _ in ()).throw(
                                      OSError('not spawned in this test'))):
            self.cycle()
        self.assertEqual(len(whole), 1, whole)
        self.assertEqual(len(tail), 1, tail)


# ── Static ──────────────────────────────────────────────────────────────────

#: Plain reads left in each of the five modules, with what they read. None
#: is a ticket's log, outbox, activity log, heartbeat log or env file. The
#: count only goes down: lower it in the change that moves a read.
PLAIN_READS = {
    # /proc (2), the spawn queue (3), run registry, fence, last-generation,
    # exit record, kill request and stop files (control's own, 11), the
    # HTTP token, plugin.json, the prelude's instructions file.
    'supervisor.py': 20,
    # The dispatch table, /proc, an agent definition of the plugin.
    'phase_dispatch.py': 3,
    # The gate probe's own scratch log, in a directory fleetd made.
    'gate_hold.py': 1,
    'orchestration.py': 0,
    # The board cursor (a control file since control-state-split).
    'pusher.py': 1,
}
_PLAIN = re.compile(
    r'(?<![\w.])open\(|\.read_text\(|\.read_bytes\(|\.readlines\(')


def _code_lines(path):
    """Lines of a module outside docstrings and comments, roughly: a line
    that starts a comment is dropped and so is one inside a triple quote."""
    out, in_doc = [], False
    for number, line in enumerate(path.read_text().splitlines(), 1):
        stripped = line.strip()
        quotes = stripped.count('"""') + stripped.count("'''")
        if in_doc:
            if quotes % 2:
                in_doc = False
            continue
        if quotes % 2:
            in_doc = True
            continue
        if quotes or stripped.startswith('#'):
            continue
        out.append((number, line))
    return out


class PlainReadsOnlyGoDown(unittest.TestCase):

    def test_count_per_module(self):
        for name, allowed in PLAIN_READS.items():
            with self.subTest(module=name):
                hits = [(n, line.strip())
                        for n, line in _code_lines(FLEETD / name)
                        if _PLAIN.search(line)
                        and "os.open(" not in line
                        and not re.search(r"open\([^)]*['\"][wax]", line)]
                listing = '\n'.join(f'  {name}:{n}: {text}'
                                    for n, text in hits)
                self.assertLessEqual(
                    len(hits), allowed,
                    f'{name} has {len(hits)} plain reads, {allowed} are '
                    f'allowed. Read a file a worker can write through '
                    f'fleetd/worker_file.py (LogLines, log_lines, '
                    f'log_tail_lines, read_json_path):\n{listing}')
                if len(hits) < allowed:
                    print(f'note: {name} has {len(hits)} plain reads; '
                          f'lower PLAIN_READS from {allowed}',
                          file=sys.stderr)

    def test_no_log_is_read_with_a_plain_read(self):
        # The names the converted sites used. A plain read on one of them
        # is the old form coming back.
        needle = re.compile(
            r'(?:Path\((?:log_file|hb_log_file|env_file|activity_log)\)'
            r'|\blog_file|\blog_path|\boutbox)\.read_text\('
            r'|open\((?:log_file|log_path|outbox|path)\b[^)]*\)')
        for name in PLAIN_READS:
            for number, line in _code_lines(FLEETD / name):
                if "'a'" in line or "'w'" in line:
                    continue
                self.assertIsNone(needle.search(line),
                                  f'{name}:{number}: {line.strip()}')


if __name__ == '__main__':
    unittest.main()
