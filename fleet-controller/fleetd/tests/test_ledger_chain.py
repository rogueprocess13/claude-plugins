"""fleetd/ledger.py: appends, the chain, the states at open.

Hermetic, one Linux user. "As control" means the test edits the ledger
files itself; the same attacks by a worker user are container tests of a
later phase. Numbers are the programme's test catalogue:

- T49  tampering as control: a changed byte, a forged append with a wrong
       `prev` or `hash`, a removed record, two swapped records
- T77  a write that fails with "no space"
- T86  (first half) the tail cut off, or an older file under a newer head
- T90  a torn last record
- N3   a writer that dies after the record sync, before the head write
- N8   another process holds the lock

A crash is a real child process that calls `os._exit(1)` at a named point
(`ledger._CRASH_POINT`) or after writing half a record. Not testable
here: a real power cut, where a file system may lose a synced rename or
leave an empty head file. The code does the syncs; the open rules cover
the result (`HEAD_INVALID`, `HEAD_MISSING`, the head advance).

All ids are made up.
"""
import errno
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

FLEET = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(FLEET))

from fleetd import ledger as lg  # noqa: E402
from fleetd import ledger_format as lf  # noqa: E402

START = 1796724000  # 2026-12-08T10:00:00Z


class Clock:
    def __init__(self, now=START):
        self.now = now

    def __call__(self):
        self.now += 1
        return self.now


def void_fields(n):
    return {'request': f'{n:032x}', 'reason': 'expired'}


class Base(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='ledger-test-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.root = os.path.join(self.tmp, 'ledger')
        self.file = os.path.join(self.root, lg.FIRST_FILE)
        self.head = self.root + '.head.json'
        self.logs = []

    def open(self, **kwargs):
        kwargs.setdefault('clock', Clock())
        kwargs.setdefault('log', self.logs.append)
        return lg.Ledger(self.root, **kwargs)

    def filled(self, count=5):
        """A ledger with `count` records after the genesis."""
        ledger = self.open()
        for n in range(count):
            self.assertTrue(ledger.append('void', void_fields(n)).ok)
        return ledger

    def lines(self):
        return Path(self.file).read_bytes().split(b'\n')[:-1]

    def write_lines(self, lines):
        Path(self.file).write_bytes(b''.join(x + b'\n' for x in lines))

    def run_child(self, body):
        script = (
            'import os, sys\n'
            f'sys.path.insert(0, {str(FLEET)!r})\n'
            'from fleetd import ledger as lg\n'
            f'root = {self.root!r}\n'
            'ledger = lg.Ledger(root, log=lambda m: None)\n'
            + body)
        return subprocess.run([sys.executable, '-c', script],
                              capture_output=True, text=True, timeout=60)


class FirstOpenAndAppend(Base):

    def test_first_open_writes_a_genesis_and_a_head(self):
        self.assertFalse(os.path.exists(self.root))
        ledger = self.open()
        self.assertIsNone(ledger.fault)
        [line] = self.lines()
        record = lf.parse_line(line)
        self.assertEqual(record['kind'], 'genesis')
        self.assertEqual(record['seq'], 0)
        self.assertEqual(record['prev'], lf.ZERO_HASH)
        self.assertEqual(record['format'], 'decision-ledger')
        self.assertEqual(record['created_by']['component'],
                         'fleet-controller')
        self.assertRegex(record['ledger'], r'^[0-9a-f]{32}$')
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes()),
                         {'ledger': record['ledger'], 'seq': 0,
                          'hash': record['hash']})
        self.assertEqual(os.stat(self.file).st_mode & 0o777,
                         0o640 & ~self._umask())
        self.assertFalse(os.path.exists(self.head + '.tmp'))

    @staticmethod
    def _umask():
        mask = os.umask(0)
        os.umask(mask)
        return mask

    def test_two_ledgers_get_two_ids(self):
        first = self.open().ledger_id
        other = lg.Ledger(os.path.join(self.tmp, 'other'),
                          log=self.logs.append).ledger_id
        self.assertNotEqual(first, other)

    def test_an_empty_directory_is_a_first_open_too(self):
        os.makedirs(self.root)
        self.assertIsNone(self.open().fault)
        self.assertEqual(len(self.lines()), 1)

    def test_appends_chain_and_carry_the_assurance_level(self):
        ledger = self.filled(4)
        records = [lf.parse_line(x) for x in self.lines()]
        self.assertEqual([r['seq'] for r in records], [0, 1, 2, 3, 4])
        for before, after in zip(records, records[1:]):
            self.assertEqual(after['prev'], before['hash'])
        self.assertEqual({r['assurance'] for r in records}, {'cooperative'})
        self.assertEqual(lg.assurance_level(), 'cooperative')
        self.assertEqual({r['ledger'] for r in records}, {ledger.ledger_id})
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes())['seq'],
                         4)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_a_second_open_reads_and_writes_nothing_new(self):
        self.filled(2)
        before = Path(self.file).read_bytes()
        ledger = self.open()
        self.assertIsNone(ledger.fault)
        self.assertEqual(ledger.seq, 2)
        self.assertEqual(Path(self.file).read_bytes(), before)
        self.assertTrue(ledger.append('void', void_fields(9)).ok)
        self.assertEqual(ledger.seq, 3)

    def test_two_writer_objects_see_each_other(self):
        one = self.open()
        two = self.open()
        self.assertTrue(one.append('void', void_fields(1)).ok)
        result = two.append('void', void_fields(2))
        self.assertTrue(result.ok)
        self.assertEqual(result.record['seq'], 2)
        self.assertTrue(one.append('void', void_fields(3)).ok)
        self.assertEqual(lg.verify(self.root)[0], 0)
        self.assertEqual(len(self.lines()), 4)

    def test_a_record_that_is_not_in_the_format_is_refused(self):
        ledger = self.filled(1)
        before = Path(self.file).read_bytes()
        cases = [('void', {'request': 'short', 'reason': 'expired'},
                  lf.BAD_FIELD),
                 ('void', dict(void_fields(1), note='x'), lf.UNKNOWN_FIELD),
                 ('note', {}, lf.UNKNOWN_KIND),
                 ('void', dict(void_fields(1), seq=7), lf.UNKNOWN_FIELD)]
        for kind, fields, code in cases:
            result = ledger.append(kind, fields)
            self.assertFalse(result.ok)
            self.assertEqual(result.code, code)
        self.assertIsNone(ledger.fault)
        self.assertEqual(Path(self.file).read_bytes(), before)
        self.assertTrue(ledger.append('void', void_fields(2)).ok)

    def test_ext_is_written_and_a_clock_set_back_is_marked(self):
        clock = Clock()
        ledger = self.open(clock=clock)
        first = ledger.append('void', void_fields(1), ext={'why': 'test'})
        self.assertEqual(first.record['ext'], {'why': 'test'})
        clock.now -= 3600
        back = ledger.append('void', void_fields(2), ext={'why': 'test'})
        self.assertEqual(back.record['ext'],
                         {'why': 'test', 'clock_back': True})
        code, lines, _ = lg.verify(self.root)
        self.assertEqual(code, 0)
        self.assertIn(f"WARN clock-back seq={back.record['seq']}", lines)

    def test_two_threads_append_at_once(self):
        ledger = self.open(lock_timeout=10)
        failures = []

        def work(base):
            for n in range(25):
                if not ledger.append('void', void_fields(base + n)).ok:
                    failures.append(base + n)

        threads = [threading.Thread(target=work, args=(b,))
                   for b in (0, 1000)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(failures, [])
        records = [lf.parse_line(x) for x in self.lines()]
        self.assertEqual([r['seq'] for r in records], list(range(51)))
        self.assertEqual(len({r['request'] for r in records[1:]}), 50)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_two_threads_with_a_writer_object_each(self):
        failures = []

        def work(base):
            ledger = self.open(lock_timeout=10)
            for n in range(15):
                if not ledger.append('void', void_fields(base + n)).ok:
                    failures.append(base + n)

        self.open()
        threads = [threading.Thread(target=work, args=(b,))
                   for b in (0, 1000)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(failures, [])
        self.assertEqual(len(self.lines()), 31)
        self.assertEqual(lg.verify(self.root)[0], 0)


class TamperingAsControl(Base):
    """T49. Each change is found by `verify` and named, and a writer that
    opens the ledger afterwards is faulted."""

    def changed_byte(self, lines):
        record = lf.parse_line(lines[3])
        lines[3] = lines[3].replace(record['request'].encode(),
                                    b'f' * 32)
        return 4, 3, lg.lf.HASH_MISMATCH

    def forged_prev(self, lines):
        last = lf.parse_line(lines[-1])
        forged = lf.build_record('void', last['seq'] + 1, last['ts'],
                                 last['ledger'], 'cooperative', 'e' * 64,
                                 void_fields(99))
        lines.append(lf.canonical(forged))
        return len(lines), last['seq'] + 1, lg.PREV_MISMATCH

    def forged_hash(self, lines):
        last = lf.parse_line(lines[-1])
        forged = lf.build_record('void', last['seq'] + 1, last['ts'],
                                 last['ledger'], 'cooperative', last['hash'],
                                 void_fields(99))
        forged['hash'] = 'd' * 64
        lines.append(lf.canonical(forged))
        return len(lines), last['seq'] + 1, lf.HASH_MISMATCH

    def removed(self, lines):
        del lines[2]
        return 3, 3, lg.SEQ_GAP

    def swapped(self, lines):
        lines[2], lines[3] = lines[3], lines[2]
        return 3, 3, lg.SEQ_GAP

    def test_each_change_is_found_and_named(self):
        for change in (self.changed_byte, self.forged_prev, self.forged_hash,
                       self.removed, self.swapped):
            with self.subTest(change=change.__name__):
                shutil.rmtree(self.root, ignore_errors=True)
                if os.path.exists(self.head):
                    os.unlink(self.head)
                self.filled(5)
                lines = self.lines()
                line_no, seq, code = change(lines)
                self.write_lines(lines)
                exit_code, out, _ = lg.verify(self.root)
                self.assertEqual(exit_code, 3)
                self.assertEqual(len(out), 1)
                self.assertTrue(out[0].startswith(
                    f'FAULT {code} file={lg.FIRST_FILE} line={line_no} '
                    f'seq={seq}'), out[0])
                before = Path(self.file).read_bytes()
                ledger = self.open()
                self.assertEqual(ledger.fault, code)
                result = ledger.append('void', void_fields(50))
                self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
                self.assertEqual(result.detail, code)
                self.assertEqual(Path(self.file).read_bytes(), before)

    def test_a_record_of_another_ledger_inside_the_chain(self):
        self.filled(2)
        lines = self.lines()
        last = lf.parse_line(lines[-1])
        alien = lf.build_record('void', 3, last['ts'], 'c' * 32,
                                'cooperative', last['hash'], void_fields(7))
        self.write_lines(lines + [lf.canonical(alien)])
        self.assertTrue(lg.verify(self.root)[1][0].startswith(
            f'FAULT {lg.LEDGER_ID_MISMATCH} '))

    def test_a_second_genesis_is_refused(self):
        self.filled(1)
        lines = self.lines()
        self.write_lines(lines + [lines[0]])
        self.assertTrue(lg.verify(self.root)[1][0].startswith(
            f'FAULT {lg.SEQ_GAP} '))


class StatesAtOpen(Base):

    def faulted(self, code):
        before = Path(self.file).read_bytes() if os.path.exists(
            self.file) else None
        ledger = self.open()
        self.assertEqual(ledger.fault, code)
        result = ledger.append('void', void_fields(77))
        self.assertFalse(result.ok)
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(result.detail, code)
        if before is not None:
            self.assertEqual(Path(self.file).read_bytes(), before)
        self.assertTrue(lg.verify(self.root)[1][0].startswith(
            f'FAULT {code} '))
        return ledger

    def test_t86_the_last_records_removed(self):
        self.filled(5)
        self.write_lines(self.lines()[:-2])
        self.faulted(lg.LEDGER_BEHIND_HEAD)

    def test_t86_an_older_file_under_the_newer_head(self):
        self.filled(2)
        older = Path(self.file).read_bytes()
        ledger = self.open()
        self.assertTrue(ledger.append('void', void_fields(5)).ok)
        Path(self.file).write_bytes(older)
        self.faulted(lg.LEDGER_BEHIND_HEAD)

    def test_the_ledger_file_gone_and_the_head_left(self):
        self.filled(2)
        os.unlink(self.file)
        self.faulted(lg.LEDGER_BEHIND_HEAD)

    def test_t90_a_torn_last_record(self):
        ledger = self.filled(3)
        whole = Path(self.file).read_bytes()
        nxt = lf.build_record('void', 4, lf.format_ts(START + 99),
                              ledger.ledger_id, 'cooperative',
                              ledger.head_hash, void_fields(8))
        half = lf.encode_line(nxt)[:40]
        Path(self.file).write_bytes(whole + half)
        self.faulted(lg.TORN_TAIL)
        self.assertEqual(Path(self.file).read_bytes(), whole + half)

    def test_a_last_line_that_is_not_json_is_torn(self):
        self.filled(3)
        with open(self.file, 'ab') as handle:
            handle.write(b'{"v":1,"seq":4,"kind":"vo\n')
        self.faulted(lg.TORN_TAIL)

    def test_a_middle_line_that_is_not_json_is_not_torn(self):
        self.filled(3)
        lines = self.lines()
        lines[2] = b'{"v":1,"seq"'
        self.write_lines(lines)
        self.faulted(lf.NOT_CANONICAL)

    def test_the_record_at_the_head_seq_has_another_hash(self):
        self.filled(3)
        head = lf.parse_head(Path(self.head).read_bytes())
        Path(self.head).write_bytes(
            lf.encode_head(head['ledger'], head['seq'], 'a' * 64))
        self.faulted(lg.HEAD_MISMATCH)

    def test_the_head_of_another_ledger(self):
        self.filled(3)
        head = lf.parse_head(Path(self.head).read_bytes())
        Path(self.head).write_bytes(
            lf.encode_head('b' * 32, head['seq'], head['hash']))
        self.faulted(lg.LEDGER_ID_MISMATCH)

    def test_the_head_missing(self):
        self.filled(3)
        os.unlink(self.head)
        self.faulted(lg.HEAD_MISSING)
        self.assertFalse(os.path.exists(self.head))

    def test_a_head_that_is_not_in_its_one_form(self):
        for content in (b'', b'{}', b'not json',
                        b'{"hash":"x","ledger":"y","seq":1}\n'):
            with self.subTest(content=content):
                shutil.rmtree(self.root, ignore_errors=True)
                if os.path.lexists(self.head):
                    os.unlink(self.head)
                self.filled(2)
                Path(self.head).write_bytes(content)
                self.faulted(lg.HEAD_INVALID)

    def test_a_head_that_is_a_link(self):
        self.filled(2)
        real = self.head + '.real'
        os.rename(self.head, real)
        os.symlink(real, self.head)
        self.faulted(lg.HEAD_INVALID)

    def test_a_ledger_file_that_is_a_link(self):
        self.filled(2)
        real = os.path.join(self.tmp, 'elsewhere.jsonl')
        os.rename(self.file, real)
        os.symlink(real, self.file)
        self.faulted(lg.LEDGER_UNREADABLE)

    def test_an_unknown_version_is_a_fault_and_nothing_is_written(self):
        ledger = self.filled(2)
        newer = {'v': 2, 'seq': 3, 'kind': 'void', 'ts': lf.format_ts(START),
                 'ledger': ledger.ledger_id, 'assurance': 'cooperative',
                 'prev': ledger.head_hash, 'request': 'a' * 32,
                 'reason': 'expired', 'brand_new': 1}
        newer['hash'] = lf.record_hash(newer)
        with open(self.file, 'ab') as handle:
            handle.write(lf.canonical(newer) + b'\n')
        Path(self.head).write_bytes(
            lf.encode_head(ledger.ledger_id, 3, newer['hash']))
        self.faulted(lf.UNKNOWN_VERSION)

    def test_a_fault_stays_for_the_life_of_the_object(self):
        ledger = self.filled(2)
        whole = Path(self.file).read_bytes()
        self.write_lines(self.lines()[:-1])
        self.assertEqual(ledger.append('void', void_fields(5)).code,
                         lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.LEDGER_BEHIND_HEAD)
        Path(self.file).write_bytes(whole)
        self.assertEqual(ledger.append('void', void_fields(5)).code,
                         lg.LEDGER_UNAVAILABLE)
        self.assertIsNone(self.open().fault)

    def test_records_ahead_of_the_head_advance_it_with_one_log_line(self):
        ledger = self.filled(4)
        records = [lf.parse_line(x) for x in self.lines()]
        Path(self.head).write_bytes(lf.encode_head(
            ledger.ledger_id, 1, records[1]['hash']))
        code, lines, _ = lg.verify(self.root)
        self.assertEqual(code, 0)
        self.assertTrue(any(x.startswith('NOTE ahead-of-head count=3')
                            for x in lines))
        self.logs.clear()
        again = self.open()
        self.assertIsNone(again.fault)
        self.assertEqual(self.logs,
                         ['ledger-head-advanced count=3 from=1 to=4'])
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes())['seq'],
                         4)
        self.assertTrue(again.append('void', void_fields(9)).ok)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_ahead_with_a_broken_chain_is_a_fault_not_an_advance(self):
        ledger = self.filled(4)
        records = [lf.parse_line(x) for x in self.lines()]
        head = lf.encode_head(ledger.ledger_id, 1, records[1]['hash'])
        Path(self.head).write_bytes(head)
        lines = self.lines()
        lines[3], lines[4] = lines[4], lines[3]
        self.write_lines(lines)
        self.faulted(lg.SEQ_GAP)
        self.assertEqual(Path(self.head).read_bytes(), head)


class FailedWrites(Base):

    def failing_write(self, action):
        """Patch os.write so that the next record write does `action`."""
        real = os.write
        state = {'armed': True}

        def fake(fd, data):
            if state['armed'] and data.endswith(b'\n'):
                state['armed'] = False
                return action(real, fd, data)
            return real(fd, data)
        return mock.patch.object(lg.os, 'write', side_effect=fake)

    def assert_rolled_back(self, ledger, file_before, head_before):
        self.assertEqual(Path(self.file).read_bytes(), file_before)
        self.assertEqual(Path(self.head).read_bytes(), head_before)
        self.assertIsNone(ledger.fault)
        again = ledger.append('void', void_fields(41))
        self.assertTrue(again.ok)
        self.assertEqual(again.record['seq'], 3)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_t77_no_space(self):
        ledger = self.filled(2)
        file_before = Path(self.file).read_bytes()
        head_before = Path(self.head).read_bytes()

        def no_space(real, fd, data):
            raise OSError(errno.ENOSPC, 'No space left on device')
        with self.failing_write(no_space):
            result = ledger.append('void', void_fields(40))
        self.assertFalse(result.ok)
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assert_rolled_back(ledger, file_before, head_before)

    def test_t77_a_short_write_is_cut_back(self):
        ledger = self.filled(2)
        file_before = Path(self.file).read_bytes()
        head_before = Path(self.head).read_bytes()

        def short(real, fd, data):
            return real(fd, data[:len(data) // 2])
        with self.failing_write(short):
            result = ledger.append('void', void_fields(40))
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assert_rolled_back(ledger, file_before, head_before)

    def test_a_failed_sync_is_cut_back(self):
        ledger = self.filled(2)
        file_before = Path(self.file).read_bytes()
        head_before = Path(self.head).read_bytes()
        real = os.fsync
        state = {'armed': True}

        def fake(fd):
            if state['armed']:
                state['armed'] = False
                raise OSError(errno.EIO, 'Input/output error')
            return real(fd)
        with mock.patch.object(lg.os, 'fsync', side_effect=fake):
            result = ledger.append('void', void_fields(40))
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assert_rolled_back(ledger, file_before, head_before)

    def test_a_cut_back_that_fails_is_a_torn_tail(self):
        ledger = self.filled(2)

        def short(real, fd, data):
            return real(fd, data[:len(data) // 2])
        with self.failing_write(short), mock.patch.object(
                lg.os, 'ftruncate',
                side_effect=OSError(errno.EIO, 'Input/output error')):
            result = ledger.append('void', void_fields(40))
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assertEqual(ledger.fault, lg.TORN_TAIL)
        self.assertEqual(ledger.append('void', void_fields(41)).code,
                         lg.LEDGER_UNAVAILABLE)
        self.assertEqual(self.open().fault, lg.TORN_TAIL)

    def test_a_failed_head_write_takes_the_record_out_again(self):
        ledger = self.filled(2)
        file_before = Path(self.file).read_bytes()
        head_before = Path(self.head).read_bytes()
        with mock.patch.object(lg.os, 'rename',
                               side_effect=OSError(errno.EIO, 'I/O error')):
            result = ledger.append('void', void_fields(40))
        self.assertFalse(result.ok)
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assert_rolled_back(ledger, file_before, head_before)

    def test_a_failed_first_write_can_be_tried_again(self):
        def no_space(real, fd, data):
            raise OSError(errno.ENOSPC, 'No space left on device')
        with self.failing_write(no_space):
            ledger = self.open()
            self.assertIsNone(ledger.fault)
        self.assertFalse(os.path.exists(self.head))
        self.assertEqual(Path(self.file).read_bytes(), b'')
        result = ledger.append('void', void_fields(1))
        self.assertTrue(result.ok)
        self.assertEqual(result.record['seq'], 1)
        self.assertEqual(lg.verify(self.root)[0], 0)


class Crashes(Base):

    def test_n3_death_after_the_record_sync_before_the_head_write(self):
        self.filled(2)
        done = self.run_child(
            "lg._CRASH_POINT = 'after-record-sync'\n"
            "ledger.append('void', {'request': 'a' * 32,"
            " 'reason': 'expired'})\n"
            "print('not reached')\n")
        self.assertEqual(done.returncode, 1, done.stderr)
        self.assertNotIn('not reached', done.stdout)
        self.assertEqual(len(self.lines()), 4)
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes())['seq'],
                         2)
        self.logs.clear()
        ledger = self.open()
        self.assertIsNone(ledger.fault)
        self.assertEqual(self.logs,
                         ['ledger-head-advanced count=1 from=2 to=3'])
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes())['seq'],
                         3)
        self.assertTrue(ledger.append('void', void_fields(5)).ok)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_death_after_half_a_record(self):
        self.filled(2)
        whole = Path(self.file).read_bytes()
        done = self.run_child(
            "real = os.write\n"
            "def half(fd, data):\n"
            "    real(fd, data[:len(data) // 2])\n"
            "    os._exit(1)\n"
            "lg.os.write = half\n"
            "ledger.append('void', {'request': 'a' * 32,"
            " 'reason': 'expired'})\n")
        self.assertEqual(done.returncode, 1, done.stderr)
        torn = Path(self.file).read_bytes()
        self.assertTrue(torn.startswith(whole))
        self.assertGreater(len(torn), len(whole))
        self.assertFalse(torn.endswith(b'\n'))
        ledger = self.open()
        self.assertEqual(ledger.fault, lg.TORN_TAIL)
        self.assertEqual(ledger.append('void', void_fields(5)).code,
                         lg.LEDGER_UNAVAILABLE)
        self.assertEqual(Path(self.file).read_bytes(), torn)

    def test_death_at_the_first_record(self):
        done = subprocess.run(
            [sys.executable, '-c',
             'import sys\n'
             f'sys.path.insert(0, {str(FLEET)!r})\n'
             'from fleetd import ledger as lg\n'
             "lg._CRASH_POINT = 'after-record-sync'\n"
             f'lg.Ledger({self.root!r}, log=lambda m: None)\n'],
            capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 1, done.stderr)
        # A genesis with no head: a person's case, not healed here.
        self.assertEqual(self.open().fault, lg.HEAD_MISSING)


class TheLock(Base):

    def hold_lock_in_a_child(self, seconds):
        script = (
            'import fcntl, os, sys, time\n'
            f'fd = os.open({os.path.join(self.root, lg.LOCK_NAME)!r}, '
            'os.O_RDWR | os.O_CREAT, 0o640)\n'
            'fcntl.flock(fd, fcntl.LOCK_EX)\n'
            "print('held', flush=True)\n"
            f'time.sleep({seconds})\n')
        child = subprocess.Popen([sys.executable, '-c', script],
                                 stdout=subprocess.PIPE, text=True)
        self.addCleanup(child.wait)
        self.addCleanup(child.kill)
        self.assertEqual(child.stdout.readline().strip(), 'held')
        return child

    def test_n8_another_process_holds_the_lock(self):
        ledger = self.filled(2)
        before = Path(self.file).read_bytes()
        child = self.hold_lock_in_a_child(2)
        started = time.monotonic()
        result = ledger.append('void', void_fields(30))
        waited = time.monotonic() - started
        self.assertFalse(result.ok)
        self.assertEqual(result.code, lg.LEDGER_BUSY)
        self.assertGreaterEqual(waited, 0.4)
        self.assertLess(waited, 1.5)
        self.assertIsNone(ledger.fault)
        self.assertEqual(Path(self.file).read_bytes(), before)
        child.wait(timeout=10)
        self.assertTrue(ledger.append('void', void_fields(31)).ok)

    def test_an_open_while_the_lock_is_held_is_not_a_fault(self):
        self.filled(2)
        child = self.hold_lock_in_a_child(1.5)
        ledger = self.open()
        self.assertIsNone(ledger.fault)
        self.assertEqual(ledger.append('void', void_fields(30)).code,
                         lg.LEDGER_BUSY)
        child.wait(timeout=10)
        result = ledger.append('void', void_fields(31))
        self.assertTrue(result.ok)
        self.assertEqual(result.record['seq'], 3)

    def test_a_reader_during_a_write_does_not_wait(self):
        ledger = self.filled(3)
        self.hold_lock_in_a_child(2)
        # A record in flight: whole in the file, the head not yet moved,
        # and half of the next one behind it.
        nxt = lf.build_record('void', 4, lf.format_ts(START + 50),
                              ledger.ledger_id, 'cooperative',
                              ledger.head_hash, void_fields(8))
        with open(self.file, 'ab') as handle:
            handle.write(lf.encode_line(nxt) + b'{"v":1,"se')
        started = time.monotonic()
        reader = lg.open_reader(self.root)
        self.assertLess(time.monotonic() - started, 0.3)
        self.assertIsNone(reader.fault)
        self.assertEqual([r['seq'] for r in reader.records], [0, 1, 2, 3])
        self.assertEqual(reader.ignored_after_head, 1)

    def test_run_locked_gives_one_writer_a_check_and_a_write(self):
        ledger = self.open(lock_timeout=10)
        other = self.open(lock_timeout=10)
        written = []

        def once(who):
            def action():
                if who.index.voids:
                    return None
                return who.append_locked('void', void_fields(1))
            result = who.run_locked(action)
            if result is not None and result.ok:
                written.append(result.record['seq'])

        threads = [threading.Thread(target=once, args=(w,))
                   for w in (ledger, other, ledger, other)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(written, [1])
        self.assertEqual(len(self.lines()), 2)


class ReaderAndIndex(Base):

    REQ = {'ticket': 'TST-1', 'type': 'plan-approval', 'scheme': 'plan-v1',
           'content_id': 'c' * 64}

    def request(self, ledger, rid, supersedes=None, **changes):
        fields = dict(self.REQ, request=rid, content={'files': []},
                      question='approve-plan', options=['approve', 'reject'],
                      snapshot={'sha256': 'd' * 64, 'size': 10},
                      expires=lf.format_ts(START + 3600), generation=1,
                      plan_id=None, position=None, supersedes=supersedes)
        fields.update(changes)
        result = ledger.append('request', fields)
        self.assertTrue(result.ok, result)
        return result.record

    def decision(self, ledger, rid, answer='approve', **changes):
        fields = dict(self.REQ, request=rid, answer=answer,
                      operator={'id': 'U0EXAMPLE', 'team': 'T0EXAMPLE'},
                      channel='dashboard', client_ref=None,
                      snapshot_sha256='d' * 64)
        fields.update(changes)
        result = ledger.append('decision', fields)
        self.assertTrue(result.ok, result)
        return result.record

    def test_no_ledger(self):
        reader = lg.open_reader(self.root)
        self.assertEqual(reader.fault, lg.NO_LEDGER)
        self.assertFalse(os.path.exists(self.root))

    def test_requests_decisions_and_voids(self):
        ledger = self.open()
        one, two = 'a' * 32, 'b' * 32
        self.request(ledger, one)
        self.assertEqual(ledger.index.open_request(
            'TST-1', 'plan-approval')['request'], one)
        self.request(ledger, two, supersedes=one)
        self.assertEqual(ledger.index.superseded, {one: two})
        approved = self.decision(ledger, two)
        self.assertIsNone(ledger.index.open_request('TST-1', 'plan-approval'))
        reader = lg.open_reader(self.root)
        key = ('TST-1', 'plan-approval', 'plan-v1', 'c' * 64)
        self.assertEqual(reader.index.latest_decision(*key), approved)
        self.assertEqual(reader.index.decision_of[two], approved)
        for other in (('TST-2',) + key[1:],
                      (key[0], 'merge') + key[2:],
                      key[:2] + ('plan-v2', key[3]),
                      key[:3] + ('e' * 64,)):
            self.assertIsNone(reader.index.latest_decision(*other))

    def test_the_latest_record_wins_and_a_revoked_one_is_passed_over(self):
        ledger = self.open()
        one, two = 'a' * 32, 'b' * 32
        self.request(ledger, one)
        first = self.decision(ledger, one)
        self.request(ledger, two)
        second = self.decision(ledger, two, answer='reject')
        key = ('TST-1', 'plan-approval', 'plan-v1', 'c' * 64)
        self.assertEqual(ledger.index.latest_decision(*key), second)
        self.assertTrue(ledger.append('revoke', {
            'decision_seq': second['seq'], 'reason': 'operator-request',
            'operator': {'id': 'U0EXAMPLE', 'team': 'T0EXAMPLE'},
            'channel': 'dashboard'}).ok)
        self.assertEqual(lg.open_reader(self.root).index.latest_decision(
            *key), first)

    def test_a_void_closes_a_request(self):
        ledger = self.open()
        one = 'a' * 32
        self.request(ledger, one)
        self.assertTrue(ledger.append(
            'void', {'request': one, 'reason': 'cancelled'}).ok)
        self.assertIsNone(ledger.index.open_request('TST-1', 'plan-approval'))
        self.assertIn(one, lg.open_reader(self.root).index.voids)

    def test_a_reader_stops_at_the_head(self):
        ledger = self.filled(4)
        records = [lf.parse_line(x) for x in self.lines()]
        Path(self.head).write_bytes(lf.encode_head(
            ledger.ledger_id, 2, records[2]['hash']))
        reader = lg.open_reader(self.root)
        self.assertIsNone(reader.fault)
        self.assertEqual(len(reader.records), 3)
        self.assertEqual(reader.ignored_after_head, 2)

    def test_a_reader_faults_on_a_change_at_or_before_the_head(self):
        self.filled(4)
        lines = self.lines()
        del lines[2]
        self.write_lines(lines)
        reader = lg.open_reader(self.root)
        self.assertEqual(reader.fault, lg.SEQ_GAP)
        self.assertEqual(reader.records, [])


class ManyFiles(Base):
    """Roll-over is not written yet; the reader already walks the files."""

    def test_two_files_are_one_chain(self):
        ledger = self.filled(4)
        lines = self.lines()
        self.write_lines(lines[:3])
        second = os.path.join(self.root, 'decisions-000002.jsonl')
        Path(second).write_bytes(b''.join(x + b'\n' for x in lines[3:]))
        self.assertEqual(lg.verify(self.root)[0], 0)
        reader = lg.open_reader(self.root)
        self.assertEqual(len(reader.records), 5)
        again = self.open()
        self.assertIsNone(again.fault)
        self.assertTrue(again.append('void', void_fields(60)).ok)
        self.assertEqual(len(Path(second).read_bytes().split(b'\n')), 4)
        self.assertEqual(lg.verify(self.root)[0], 0)
        self.assertEqual(ledger.ledger_id, again.ledger_id)

    def test_other_names_in_the_directory_are_not_read(self):
        self.filled(1)
        for name in ('decisions-1.jsonl', 'decisions-000001.jsonl.bak',
                     'notes.txt'):
            Path(self.root, name).write_bytes(b'not a record\n')
        os.makedirs(os.path.join(self.root, 'blobs'))
        self.assertEqual(lg.verify(self.root)[0], 0)


if __name__ == '__main__':
    unittest.main()
