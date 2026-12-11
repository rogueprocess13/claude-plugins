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

Added by the review of the first draft: readers with no lock while real
processes append (no false "behind head"), many processes appending, a
failed sync at every sync point, the write shape seen through a
recording wrapper of `os`, the segment rule for a second file, a lock
file that cannot be used, a root that is refused, and files read in
pieces.

A crash is a real child process that calls `os._exit(1)` at a named point
(`ledger._CRASH_POINT`) or after writing half a record. Not testable
here: a real power cut, where a file system may lose a synced rename or
leave an empty head file. The code does the syncs; the open rules cover
the result (`HEAD_INVALID`, `HEAD_MISSING`, the head advance).

All ids are made up.
"""
import errno
import fcntl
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
CONTENT = {'files': []}
CID = lf.content_id('TST-1', 'plan-approval', 'plan-v1', CONTENT)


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
                         {'v': 1, 'ledger': record['ledger'], 'seq': 0,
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
                 ('memo', {}, lf.UNKNOWN_KIND),
                 ('segment', {'file': 'decisions-000002.jsonl',
                              'prev_file': lg.FIRST_FILE},
                  lg.SEGMENT_INVALID),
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
                         {'why': 'test', '_clock_back': True})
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
        for content in (b'', b'[]', b'not json',
                        b'{"hash":"x","ledger":"y","seq":1,"v":1}',
                        b'{"v":1}\n', b'{"v":1}'):
            with self.subTest(content=content):
                shutil.rmtree(self.root, ignore_errors=True)
                if os.path.lexists(self.head):
                    os.unlink(self.head)
                self.filled(2)
                Path(self.head).write_bytes(content)
                self.faulted(lg.HEAD_INVALID)

    def test_a_head_of_another_version_is_a_fault_and_is_not_written(self):
        ledger = self.filled(2)
        good = lf.parse_head(Path(self.head).read_bytes())
        for head in (dict(good, v=2), dict(good, v=2, next_request_no=4),
                     {k: v for k, v in good.items() if k != 'v'}, {}):
            with self.subTest(head=sorted(head)):
                content = lf.canonical(head)
                Path(self.head).write_bytes(content)
                self.faulted(lg.HEAD_UNKNOWN_VERSION)
                self.assertEqual(Path(self.head).read_bytes(), content)
        self.assertIsNone(ledger.fault)  # not asked since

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
        # The Phase 8 crash gap: one genesis record and no head. A reader
        # still reports it as it is on disk; it writes nothing.
        self.assertFalse(os.path.exists(self.head))
        self.assertEqual(lg.open_reader(self.root).fault, lg.HEAD_MISSING)
        self.assertFalse(os.path.exists(self.head))
        # The writer heals it (control-recorded-facts D10): the head is
        # written for the genesis and appends work.
        genesis = lf.parse_canonical(self.lines()[0])
        ledger = self.open()
        self.assertIsNone(ledger.fault)
        self.assertTrue(any('ledger-head-healed' in line
                            for line in self.logs), self.logs)
        self.assertEqual(lg.read_head(self.root)[0], lf.head_fields(
            genesis['ledger'], 0, genesis['hash']))
        self.assertTrue(ledger.append('void', void_fields(1)).ok)
        self.assertEqual(len(self.lines()), 2)
        self.assertIsNone(lg.open_reader(self.root).fault)
        self.assertEqual(lg.verify(self.root)[0], 0)


class GenesisHeal(Base):
    """Only "exactly one whole, valid genesis and no head" is healed."""

    def genesis_only(self):
        ledger = self.open()
        self.assertIsNone(ledger.fault)
        os.unlink(self.head)
        return self.lines()[0]

    def test_a_lone_genesis_is_healed(self):
        self.genesis_only()
        self.assertIsNone(self.open().fault)
        self.assertTrue(os.path.exists(self.head))

    def test_two_records_and_no_head_stay_a_fault(self):
        self.filled(1)
        os.unlink(self.head)
        self.faulted(lg.HEAD_MISSING)
        self.assertFalse(os.path.exists(self.head))

    def test_a_genesis_with_torn_bytes_after_it_stays_a_fault(self):
        line = self.genesis_only()
        Path(self.file).write_bytes(line + b'\n{"v":1,')
        self.faulted(lg.HEAD_MISSING)
        self.assertFalse(os.path.exists(self.head))

    def test_a_torn_genesis_stays_a_fault(self):
        line = self.genesis_only()
        Path(self.file).write_bytes(line[:40])
        self.faulted(lg.HEAD_MISSING)
        self.assertFalse(os.path.exists(self.head))

    def test_a_record_that_is_not_a_genesis_stays_a_fault(self):
        self.filled(1)
        lines = self.lines()
        os.unlink(self.head)
        # The second record alone: its seq is 1 and its prev not zero.
        self.write_lines([lines[1]])
        ledger = self.open()
        self.assertIsNotNone(ledger.fault)
        self.assertFalse(os.path.exists(self.head))

    def test_a_head_that_is_invalid_is_not_healed(self):
        self.genesis_only()
        Path(self.head).write_bytes(b'not a head')
        self.faulted(lg.HEAD_INVALID)
        self.assertEqual(Path(self.head).read_bytes(), b'not a head')


class Reopen(Base):
    """A passing fault is tried again, at bounded intervals."""

    def setUp(self):
        super().setUp()
        self.now = [1000.0]

    def ticking(self):
        return self.open(monotonic=lambda: self.now[0])

    def test_a_chain_fault_is_never_reopened(self):
        self.filled(1)
        os.unlink(self.head)
        ledger = self.ticking()
        self.assertEqual(ledger.fault, lg.HEAD_MISSING)
        self.assertIsNone(ledger.reopen_at)
        self.now[0] += 10 ** 6
        result = ledger.reopen()
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.HEAD_MISSING)

    def test_a_refused_root_is_reopened_after_the_wait(self):
        os.mkdir(self.root)
        os.chmod(self.root, 0o500)
        self.addCleanup(os.chmod, self.root, 0o700)
        if os.access(self.root, os.W_OK):
            self.skipTest('running as a user who writes anything')
        ledger = self.ticking()
        self.assertEqual(ledger.fault, lg.LEDGER_LOCK_UNUSABLE)
        self.assertEqual(ledger.reopen_at, 1000.0 + lg.REOPEN_FIRST_SECS)
        # Too soon: nothing is tried.
        self.assertEqual(ledger.reopen().code, lg.LEDGER_REOPEN_WAIT)
        # Due, still failing: the wait doubles.
        self.now[0] = ledger.reopen_at
        self.assertEqual(ledger.reopen().code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.reopen_at,
                         self.now[0] + 2 * lg.REOPEN_FIRST_SECS)
        self.now[0] = ledger.reopen_at
        ledger.reopen()
        self.assertEqual(ledger.reopen_at,
                         self.now[0] + 4 * lg.REOPEN_FIRST_SECS)
        # The cause passes: the next due try opens it.
        os.chmod(self.root, 0o700)
        self.now[0] = ledger.reopen_at
        result = ledger.reopen()
        self.assertEqual(result.code, lg.OK)
        self.assertIsNone(ledger.fault)
        self.assertIsNone(ledger.reopen_at)
        self.assertTrue(ledger.append('void', void_fields(1)).ok)
        self.assertTrue(any('ledger-reopened' in line for line in self.logs))

    def test_the_wait_is_capped(self):
        os.mkdir(self.root)
        os.chmod(self.root, 0o500)
        self.addCleanup(os.chmod, self.root, 0o700)
        if os.access(self.root, os.W_OK):
            self.skipTest('running as a user who writes anything')
        ledger = self.ticking()
        for _ in range(12):
            self.now[0] = ledger.reopen_at
            ledger.reopen()
        self.assertEqual(ledger.reopen_at - self.now[0], lg.REOPEN_MAX_SECS)

    def test_reopen_of_a_ledger_with_no_fault_is_ok(self):
        ledger = self.ticking()
        self.assertEqual(ledger.reopen().code, lg.OK)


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
           'content_id': CID}

    def request(self, ledger, rid, supersedes=None, **changes):
        fields = dict(self.REQ, request=rid, content=CONTENT,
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
        key = ('TST-1', 'plan-approval', 'plan-v1', CID)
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
        key = ('TST-1', 'plan-approval', 'plan-v1', CID)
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
    """Roll-over is not written yet; the reader already walks the files
    and holds every file after the first to the segment rule."""

    SECOND = 'decisions-000002.jsonl'

    def forge(self, last, kind, fields):
        """The next record of the chain after `last`, built by hand."""
        return lf.build_record(kind, last['seq'] + 1,
                               lf.format_ts(START + 500 + last['seq']),
                               last['ledger'], 'cooperative', last['hash'],
                               fields)

    def two_files(self, segment_fields=None, more=1):
        """Three records in the first file; a segment record and `more`
        records in the second. Gives back the last record."""
        self.filled(2)
        last = lf.parse_line(self.lines()[-1])
        records = [self.forge(last, 'segment', segment_fields or {
            'file': self.SECOND, 'prev_file': lg.FIRST_FILE})]
        for n in range(more):
            records.append(self.forge(records[-1], 'void', void_fields(70 + n)))
        Path(self.root, self.SECOND).write_bytes(
            b''.join(lf.encode_line(r) for r in records))
        last = records[-1]
        Path(self.head).write_bytes(
            lf.encode_head(last['ledger'], last['seq'], last['hash']))
        return last

    def test_two_files_are_one_chain(self):
        last = self.two_files()
        self.assertEqual(lg.verify(self.root)[0], 0)
        reader = lg.open_reader(self.root)
        self.assertIsNone(reader.fault)
        self.assertEqual([r['seq'] for r in reader.records], [0, 1, 2, 3, 4])
        again = self.open()
        self.assertIsNone(again.fault)
        result = again.append('void', void_fields(60))
        self.assertTrue(result.ok)
        self.assertEqual(result.record['prev'], last['hash'])
        second = Path(self.root, self.SECOND).read_bytes()
        self.assertEqual(len(second.split(b'\n')), 4)
        self.assertEqual(len(self.lines()), 3)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_a_second_file_that_does_not_start_with_a_segment_record(self):
        self.filled(4)
        lines = self.lines()
        self.write_lines(lines[:3])
        Path(self.root, self.SECOND).write_bytes(
            b''.join(x + b'\n' for x in lines[3:]))
        self.faulted(lg.SEGMENT_INVALID)

    def test_an_empty_second_file_is_a_fault(self):
        ledger = self.filled(2)
        Path(self.root, self.SECOND).write_bytes(b'')
        self.assertTrue(lg.verify(self.root)[1][0].startswith(
            f'FAULT {lg.SEGMENT_INVALID} file={self.SECOND} '))
        # A writer that was open before the file appeared sees it too,
        # and does not write into either file.
        first = Path(self.file).read_bytes()
        self.assertEqual(ledger.append('void', void_fields(9)).code,
                         lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.SEGMENT_INVALID)
        self.assertEqual(Path(self.file).read_bytes(), first)
        self.assertEqual(Path(self.root, self.SECOND).read_bytes(), b'')
        self.assertEqual(self.open().fault, lg.SEGMENT_INVALID)

    def test_a_second_file_with_only_part_of_a_record(self):
        self.filled(2)
        Path(self.root, self.SECOND).write_bytes(b'{"v":1,"se')
        self.faulted(lg.SEGMENT_INVALID)

    def test_a_segment_record_that_names_other_files(self):
        for fields in ({'file': 'decisions-000003.jsonl',
                        'prev_file': lg.FIRST_FILE},
                       {'file': self.SECOND, 'prev_file': self.SECOND},
                       {'file': lg.FIRST_FILE, 'prev_file': lg.FIRST_FILE}):
            with self.subTest(fields=fields):
                shutil.rmtree(self.root, ignore_errors=True)
                if os.path.exists(self.head):
                    os.unlink(self.head)
                self.two_files(segment_fields=fields)
                self.faulted(lg.SEGMENT_INVALID)

    def test_a_segment_record_that_does_not_chain(self):
        self.two_files()
        path = Path(self.root, self.SECOND)
        lines = path.read_bytes().split(b'\n')[:-1]
        segment = lf.parse_line(lines[0])
        segment['prev'] = 'e' * 64
        segment['hash'] = lf.record_hash(segment)
        path.write_bytes(lf.encode_line(segment) + lines[1] + b'\n')
        self.faulted(lg.PREV_MISMATCH)

    def test_a_segment_record_inside_a_file_is_a_fault(self):
        self.filled(2)
        last = lf.parse_line(self.lines()[-1])
        inside = self.forge(last, 'segment', {
            'file': self.SECOND, 'prev_file': lg.FIRST_FILE})
        with open(self.file, 'ab') as handle:
            handle.write(lf.encode_line(inside))
        Path(self.head).write_bytes(
            lf.encode_head(inside['ledger'], inside['seq'], inside['hash']))
        self.faulted(lg.SEGMENT_INVALID)

    def test_the_writer_writes_no_segment_record(self):
        ledger = self.filled(1)
        before = Path(self.file).read_bytes()
        result = ledger.append('segment', {
            'file': self.SECOND, 'prev_file': lg.FIRST_FILE})
        self.assertEqual(result.code, lg.SEGMENT_INVALID)
        self.assertEqual(Path(self.file).read_bytes(), before)
        self.assertIsNone(ledger.fault)

    def test_other_names_in_the_directory_are_not_read(self):
        self.filled(1)
        for name in ('decisions-1.jsonl', 'decisions-000001.jsonl.bak',
                     'notes.txt'):
            Path(self.root, name).write_bytes(b'not a record\n')
        os.makedirs(os.path.join(self.root, 'blobs'))
        self.assertEqual(lg.verify(self.root)[0], 0)


class Recorder:
    """Stands in for `os` inside the ledger module and writes down what
    the module does to files. Everything else passes through."""

    def __init__(self, fail=None):
        self.calls = []
        self.names = {}
        self.fail = fail or (lambda call: None)

    def __getattr__(self, name):
        return getattr(os, name)

    def _note(self, *call):
        self.calls.append(call)
        self.fail(call)

    def open(self, path, flags, mode=0o777, *, dir_fd=None):
        name = os.path.basename(os.fspath(path))
        self._note('open', name, flags)
        fd = os.open(path, flags, mode, dir_fd=dir_fd)
        self.names[fd] = name
        return fd

    def close(self, fd):
        self.names.pop(fd, None)
        return os.close(fd)

    def write(self, fd, data):
        self._note('write', self.names.get(fd), bytes(data))
        return os.write(fd, data)

    def fsync(self, fd):
        self._note('fsync', self.names.get(fd))
        return os.fsync(fd)

    def ftruncate(self, fd, size):
        self._note('ftruncate', self.names.get(fd), size)
        return os.ftruncate(fd, size)

    def rename(self, old, new):
        self._note('rename', os.path.basename(old), os.path.basename(new))
        return os.rename(old, new)

    def changes(self):
        return [c for c in self.calls if c[0] != 'open']


class WriteShape(Base):
    """What one append does to the disk, call by call."""

    HEAD_NAME = 'ledger.head.json'

    def recorded(self, fail=None):
        recorder = Recorder(fail)
        return recorder, mock.patch.object(lg, 'os', recorder)

    def test_one_append_is_one_write_and_these_syncs_in_this_order(self):
        ledger = self.filled(1)
        recorder, patched = self.recorded()
        with patched:
            result = ledger.append('void', void_fields(2))
        self.assertTrue(result.ok)
        line = lf.encode_line(result.record)
        head = lf.encode_head(ledger.ledger_id, 2, result.record['hash'])
        self.assertEqual(recorder.changes(), [
            ('write', lg.FIRST_FILE, line),
            ('fsync', lg.FIRST_FILE),
            ('write', self.HEAD_NAME + '.tmp', head),
            ('fsync', self.HEAD_NAME + '.tmp'),
            ('rename', self.HEAD_NAME + '.tmp', self.HEAD_NAME),
            ('fsync', os.path.basename(self.tmp)),
        ])

    def test_the_first_record_of_a_file_also_syncs_its_directory(self):
        recorder, patched = self.recorded()
        with patched:
            ledger = self.open()
        self.assertIsNone(ledger.fault)
        genesis = Path(self.file).read_bytes()
        self.assertEqual(recorder.changes(), [
            ('write', lg.FIRST_FILE, genesis),
            ('fsync', lg.FIRST_FILE),
            ('fsync', 'ledger'),
            ('write', self.HEAD_NAME + '.tmp',
             Path(self.head).read_bytes()),
            ('fsync', self.HEAD_NAME + '.tmp'),
            ('rename', self.HEAD_NAME + '.tmp', self.HEAD_NAME),
            ('fsync', os.path.basename(self.tmp)),
        ])

    def test_the_head_temporary_file_is_made_new(self):
        ledger = self.filled(1)
        Path(self.head + '.tmp').write_bytes(b'left by a crash')
        recorder, patched = self.recorded()
        with patched:
            self.assertTrue(ledger.append('void', void_fields(2)).ok)
        [flags] = [c[2] for c in recorder.calls
                   if c[:2] == ('open', self.HEAD_NAME + '.tmp')]
        self.assertTrue(flags & os.O_EXCL)
        self.assertTrue(flags & os.O_CREAT)

    def test_no_open_follows_a_link(self):
        # Every path of the module once: first open, an append, a failed
        # head write (the cut back), a second writer object, a reader and
        # the two commands.
        def fail(call):
            if call[0] == 'rename' and state['fail_rename']:
                state['fail_rename'] = False
                raise OSError(errno.EIO, 'I/O error')
        state = {'fail_rename': False}
        recorder, patched = self.recorded(fail)
        with patched:
            ledger = self.open()
            self.assertTrue(ledger.append('void', void_fields(1)).ok)
            state['fail_rename'] = True
            self.assertEqual(ledger.append('void', void_fields(2)).code,
                             lg.LEDGER_WRITE_FAILED)
            self.assertTrue(ledger.append('void', void_fields(3)).ok)
            self.assertTrue(self.open().append('void', void_fields(4)).ok)
            self.assertIsNone(lg.open_reader(self.root).fault)
            self.assertEqual(lg.verify(self.root)[0], 0)
            self.assertEqual(lg.show(self.root, 'TST-1', 'merge', 'merge-v1',
                                     'a' * 64)[0], 1)
        opens = [c for c in recorder.calls if c[0] == 'open']
        self.assertEqual({c[1] for c in opens}, {
            'ledger', lg.FIRST_FILE, lg.LOCK_NAME, self.HEAD_NAME,
            self.HEAD_NAME + '.tmp', os.path.basename(self.tmp),
            lg.BLOBS_DIR})
        self.assertIn(('ftruncate', lg.FIRST_FILE), {c[:2] for c in
                                                     recorder.calls})
        for call in opens:
            with self.subTest(name=call[1], flags=call[2]):
                self.assertTrue(call[2] & os.O_NOFOLLOW)
                self.assertTrue(call[2] & os.O_CLOEXEC)

    def test_the_size_is_checked_again_under_the_lock(self):
        # The cheap check before the write (`_tail_is_ours`) is taken
        # out here; the write itself must still refuse a file that is
        # not as long as the writer thinks.
        ledger = self.filled(2)
        with open(self.file, 'ab') as handle:
            handle.write(b'x')
        grown = Path(self.file).read_bytes()
        with mock.patch.object(lg.Ledger, '_tail_is_ours',
                               return_value=True):
            result = ledger.append('void', void_fields(5))
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assertEqual(Path(self.file).read_bytes(), grown)
        # Without the patch the next call reads the files again.
        self.assertEqual(ledger.append('void', void_fields(5)).code,
                         lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.TORN_TAIL)

    def test_modes_do_not_depend_on_a_wide_umask(self):
        old = os.umask(0)
        self.addCleanup(os.umask, old)
        ledger = self.open()
        self.assertIsNone(ledger.fault)
        modes = {name: os.stat(path).st_mode & 0o777 for name, path in (
            ('root', self.root), ('file', self.file), ('head', self.head),
            ('lock', os.path.join(self.root, lg.LOCK_NAME)))}
        self.assertEqual(modes, {'root': 0o750, 'file': 0o640,
                                 'head': 0o640, 'lock': 0o640})


class FailedSyncs(Base):
    """An I/O error at each sync point, one at a time."""

    def failing_sync(self, number):
        """Patch os.fsync so that call `number` (from 1) fails once."""
        real = os.fsync
        state = {'calls': 0}

        def fake(fd):
            state['calls'] += 1
            if state['calls'] == number:
                raise OSError(errno.EIO, 'Input/output error')
            return real(fd)
        return mock.patch.object(lg.os, 'fsync', side_effect=fake)

    def assert_healthy(self, ledger, seq):
        """The same object appends, a new object opens, verify is clean."""
        self.assertIsNone(ledger.fault)
        result = ledger.append('void', void_fields(90))
        self.assertTrue(result.ok, result)
        self.assertEqual(result.record['seq'], seq)
        again = self.open()
        self.assertIsNone(again.fault)
        self.assertTrue(again.append('void', void_fields(91)).ok)
        code, lines, _ = lg.verify(self.root)
        self.assertEqual(code, 0, lines)
        self.assertFalse(any(x.startswith('NOTE') for x in lines))

    def test_an_append_before_the_rename_leaves_no_record(self):
        # 1: the record's sync. 2: the head temporary file's sync.
        for number in (1, 2):
            with self.subTest(sync=number):
                shutil.rmtree(self.root, ignore_errors=True)
                if os.path.exists(self.head):
                    os.unlink(self.head)
                ledger = self.filled(2)
                file_before = Path(self.file).read_bytes()
                head_before = Path(self.head).read_bytes()
                with self.failing_sync(number):
                    result = ledger.append('void', void_fields(40))
                self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
                self.assertFalse(result.ok or result.written)
                self.assertIsNone(result.record)
                self.assertEqual(Path(self.file).read_bytes(), file_before)
                self.assertEqual(Path(self.head).read_bytes(), head_before)
                self.assert_healthy(ledger, 3)

    def test_an_append_after_the_rename_stands(self):
        ledger = self.filled(2)
        file_before = Path(self.file).read_bytes()
        with self.failing_sync(3):  # the head's directory
            result = ledger.append('void', void_fields(40))
        self.assertEqual(result.code, lg.LEDGER_WRITTEN_UNSYNCED)
        self.assertFalse(result.ok)
        self.assertTrue(result.written)
        self.assertEqual(result.record['seq'], 3)
        # Never cut back: the head names the record and the file has it.
        self.assertEqual(Path(self.file).read_bytes(),
                         file_before + lf.encode_line(result.record))
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes()),
                         lf.head_fields(ledger.ledger_id, 3,
                                        result.record['hash']))
        self.assertIn(3, [r['seq'] for r in lg.open_reader(self.root).records])
        self.assertTrue(any(x.startswith('ledger-unsynced ')
                            for x in self.logs))
        self.assert_healthy(ledger, 4)

    def test_the_first_record_before_the_rename_leaves_a_first_open(self):
        # 1: the record's sync. 2: the new file's directory. 3: the head
        # temporary file.
        for number in (1, 2, 3):
            with self.subTest(sync=number):
                shutil.rmtree(self.root, ignore_errors=True)
                if os.path.exists(self.head):
                    os.unlink(self.head)
                with self.failing_sync(number):
                    ledger = self.open()
                self.assertIsNone(ledger.fault)
                self.assertFalse(os.path.exists(self.head))
                self.assertEqual(Path(self.file).read_bytes(), b'')
                # Not HEAD_MISSING: a reader sees no ledger yet.
                self.assertTrue(lg.verify(self.root)[1][0].startswith(
                    'FAULT NO_LEDGER '))
                self.assert_healthy(ledger, 1)

    def test_the_first_record_after_the_rename_stands(self):
        with self.failing_sync(4):  # the head's directory
            ledger = self.open()
        self.assertIsNone(ledger.fault)
        self.assertEqual(ledger.seq, 0)
        self.assertEqual(len(self.lines()), 1)
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes())['seq'],
                         0)
        self.assertTrue(any(x.startswith('ledger-unsynced ')
                            for x in self.logs))
        self.assert_healthy(ledger, 1)

    def test_a_failed_rename_at_the_first_record(self):
        with mock.patch.object(lg.os, 'rename',
                               side_effect=OSError(errno.EIO, 'I/O error')):
            ledger = self.open()
        self.assertIsNone(ledger.fault)
        self.assertEqual(Path(self.file).read_bytes(), b'')
        self.assertFalse(os.path.exists(self.head))
        self.assert_healthy(ledger, 1)

    def test_a_head_advance_whose_directory_sync_fails_still_opens(self):
        ledger = self.filled(3)
        records = [lf.parse_line(x) for x in self.lines()]
        Path(self.head).write_bytes(lf.encode_head(
            ledger.ledger_id, 1, records[1]['hash']))
        with self.failing_sync(2):  # 1: the temporary file. 2: directory
            again = self.open()
        self.assertIsNone(again.fault)
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes())['seq'],
                         3)
        self.assert_healthy(again, 4)


WRITER = '''
import sys, time
sys.path.insert(0, {fleet!r})
from fleetd import ledger as lg
ledger = lg.Ledger({root!r}, log=lambda m: None, lock_timeout=30)
assert ledger.fault is None, ledger.fault
got = []
for n in range({count}):
    fields = {{'request': '%032x' % ({number} * 100000 + n),
               'reason': 'expired'}}
    result = ledger.append('void', fields)
    assert result.ok, result
    got.append(result.record['seq'])
print(' '.join(str(x) for x in got))
'''

READER = '''
import os, sys
sys.path.insert(0, {fleet!r})
from fleetd import ledger as lg
root, stop = {root!r}, {stop!r}
reads, faults, last = 0, [], -1
while not os.path.exists(stop):
    reader = lg.open_reader(root)
    reads += 1
    if reader.fault:
        faults.append(reader.fault)
    elif reader.head['seq'] < last:
        faults.append('WENT_BACK')
    else:
        last = reader.head['seq']
        seqs = [r['seq'] for r in reader.records]
        if seqs != list(range(last + 1)):
            faults.append('NOT_WHOLE')
    code, shown, errors, _ = lg.show(root, 'TST-1', 'merge', 'merge-v1',
                                     'a' * 64)
    if code != 1:
        faults.append('SHOW_%d' % code)
    code, lines, _ = lg.verify(root)
    if code != 0 and not lines[0].startswith('FAULT TORN_TAIL '):
        faults.append(lines[0])
print(reads, ' | '.join(faults))
'''


class ManyProcesses(Base):
    """Real processes append while readers with no lock loop."""

    WRITERS = 4
    APPENDS = 40

    def start(self, script, **values):
        code = script.format(fleet=str(FLEET), root=self.root, **values)
        child = subprocess.Popen([sys.executable, '-c', code],
                                 stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True)
        self.addCleanup(child.wait)
        self.addCleanup(child.kill)
        return child

    def fresh(self):
        # The real clock: the child processes use it too.
        ledger = self.open(clock=time.time)
        self.assertIsNone(ledger.fault)
        return ledger

    def finish(self, child):
        out, err = child.communicate(timeout=180)
        self.assertEqual(child.returncode, 0, err)
        return out.strip()

    def test_every_process_gets_its_own_seqs_and_the_chain_is_whole(self):
        self.fresh()
        writers = [self.start(WRITER, count=self.APPENDS, number=n)
                   for n in range(self.WRITERS)]
        seqs = []
        for child in writers:
            mine = [int(x) for x in self.finish(child).split()]
            self.assertEqual(len(mine), self.APPENDS)
            self.assertEqual(mine, sorted(mine))
            seqs += mine
        total = self.WRITERS * self.APPENDS
        self.assertEqual(sorted(seqs), list(range(1, total + 1)))
        code, lines, _ = lg.verify(self.root)
        self.assertEqual((code, lines), (0, [
            f'OK ledger={lf.parse_line(self.lines()[0])["ledger"]} '
            f'records={total + 1} head_seq={total}']))
        requests = [lf.parse_line(x)['request'] for x in self.lines()[1:]]
        self.assertEqual(len(set(requests)), total)

    def test_a_reader_with_no_lock_never_sees_a_fault(self):
        # The head is read before the files. In the other order a reader
        # finds fewer records than a head that moved meanwhile and calls
        # a healthy ledger LEDGER_BEHIND_HEAD.
        self.fresh()
        stop = os.path.join(self.tmp, 'stop')
        readers = [self.start(READER, stop=stop) for _ in range(2)]
        writers = [self.start(WRITER, count=self.APPENDS, number=n)
                   for n in range(self.WRITERS)]
        reads, faults, last = 0, [], -1
        while any(child.poll() is None for child in writers):
            reader = lg.open_reader(self.root)
            reads += 1
            if reader.fault:
                faults.append(reader.fault)
            else:
                self.assertGreaterEqual(reader.head['seq'], last)
                last = reader.head['seq']
            code, lines, _ = lg.verify(self.root)
            # A record half written at this instant is a true answer of
            # `verify` (it reads to the end of the file). Nothing else is.
            if code != 0 and not lines[0].startswith('FAULT TORN_TAIL '):
                faults.append(lines[0])
        for child in writers:
            self.finish(child)
        Path(stop).write_bytes(b'')
        for child in readers:
            count, _, found = self.finish(child).partition(' ')
            reads += int(count)
            if found.strip():
                faults.append(found)
        self.assertEqual(faults, [])
        self.assertGreater(reads, 20)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_a_reader_waits_a_moment_for_the_first_head(self):
        # The first record of a new ledger is in the file a moment before
        # the head exists. A reader in that moment looks again.
        ledger = self.fresh()
        head = Path(self.head).read_bytes()
        os.unlink(self.head)

        def put_back():
            time.sleep(0.05)
            Path(self.head).write_bytes(head)
        thread = threading.Thread(target=put_back)
        thread.start()
        reader = lg.open_reader(self.root)
        thread.join()
        self.assertIsNone(reader.fault)
        self.assertEqual(reader.head['seq'], 0)
        self.assertIsNone(ledger.fault)


class ReadInPieces(Base):

    def test_small_pieces_give_the_same_answer(self):
        self.filled(6)
        whole = lg.scan(self.root)
        for size in (1, 7, 64, 4096):
            with self.subTest(size=size), mock.patch.object(
                    lg, 'READ_CHUNK', size):
                pieces = lg.scan(self.root)
                self.assertEqual(pieces.records, whole.records)
                self.assertEqual((pieces.count, pieces.last_size,
                                  pieces.last_line, pieces.error,
                                  pieces.torn),
                                 (7, whole.last_size, whole.last_line,
                                  None, None))
        with open(self.file, 'ab') as handle:
            handle.write(b'{"v":1,"se')
        with mock.patch.object(lg, 'READ_CHUNK', 5):
            torn = lg.scan(self.root).torn
        self.assertEqual(torn, {'file': lg.FIRST_FILE, 'line': 8,
                                'bytes': 10})

    def test_no_read_asks_for_more_than_one_piece(self):
        self.filled(3)
        sizes = []
        real = os.read

        def fake(fd, size):
            sizes.append(size)
            return real(fd, size)
        with mock.patch.object(lg.os, 'read', side_effect=fake):
            self.assertEqual(lg.verify(self.root)[0], 0)
        self.assertIn(lg.READ_CHUNK, sizes)
        # The head file is read with its own small limit.
        self.assertLessEqual(set(sizes) - {lg.READ_CHUNK},
                             set(range(1, lg.HEAD_LIMIT + 2)))
        self.assertLessEqual(max(sizes), lg.READ_CHUNK)

    def test_verify_keeps_no_record_and_show_keeps_them_to_the_head(self):
        ledger = self.filled(5)
        records = [lf.parse_line(x) for x in self.lines()]
        Path(self.head).write_bytes(lf.encode_head(
            ledger.ledger_id, 2, records[2]['hash']))
        none = lg.examine(self.root, lg.KEEP_NONE).scan
        self.assertEqual((none.records, none.count), ([], 6))
        to_head = lg.examine(self.root, lg.KEEP_TO_HEAD).scan
        self.assertEqual([r['seq'] for r in to_head.records], [0, 1, 2])

    def test_a_huge_file_with_no_newline_is_refused_after_one_record(self):
        self.filled(2)
        os.truncate(self.file, 6 * 1024 ** 3)  # sparse: no disk is used
        read = []
        real = os.read

        def fake(fd, size):
            data = real(fd, size)
            read.append(len(data))
            if sum(read) > 8 * lf.MAX_RECORD_BYTES:
                raise AssertionError('the reader did not stop at the limit')
            return data
        with mock.patch.object(lg.os, 'read', side_effect=fake):
            code, lines, _ = lg.verify(self.root)
            reader = lg.open_reader(self.root)
        self.assertEqual(code, 3)
        self.assertTrue(lines[0].startswith('FAULT '), lines)
        # The reader uses nothing after the head's record, so it has no
        # fault; it stopped reading at the same place.
        self.assertIsNone(reader.fault)
        self.assertEqual(len(reader.records), 3)
        self.assertLess(sum(read), 8 * lf.MAX_RECORD_BYTES)

    def test_a_file_of_nothing_but_zeros(self):
        self.filled(2)
        os.truncate(self.file, 0)
        os.truncate(self.file, 6 * 1024 ** 3)
        read = []
        real = os.read

        def fake(fd, size):
            data = real(fd, size)
            read.append(len(data))
            if sum(read) > 8 * lf.MAX_RECORD_BYTES:
                raise AssertionError('the reader did not stop at the limit')
            return data
        with mock.patch.object(lg.os, 'read', side_effect=fake):
            code, lines, _ = lg.verify(self.root)
        self.assertEqual(code, 3)
        self.assertTrue(lines[0].startswith(
            f'FAULT {lf.RECORD_TOO_LARGE} file={lg.FIRST_FILE} line=1 '))
        self.assertEqual(self.open().fault, lf.RECORD_TOO_LARGE)


class TheLockFile(Base):
    """A lock file that cannot be used is a fault of its own, not "busy"."""

    def unusable(self, ledger_before=None):
        ledger = self.open()
        self.assertEqual(ledger.fault, lg.LEDGER_LOCK_UNUSABLE)
        result = ledger.append('void', void_fields(1))
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(result.detail, lg.LEDGER_LOCK_UNUSABLE)
        code, lines, _ = lg.verify(self.root)
        self.assertEqual(code, 3)
        self.assertTrue(lines[0].startswith(
            f'FAULT {lg.LEDGER_LOCK_UNUSABLE} file={lg.LOCK_NAME} '), lines)
        # A reader needs no lock.
        self.assertIsNone(lg.open_reader(self.root).fault)

    def test_a_link(self):
        self.filled(1)
        lock = os.path.join(self.root, lg.LOCK_NAME)
        target = os.path.join(self.tmp, 'elsewhere')
        Path(target).write_bytes(b'')
        os.unlink(lock)
        os.symlink(target, lock)
        self.unusable()
        self.assertEqual(Path(target).read_bytes(), b'')

    def test_a_link_to_nothing_is_not_made_into_a_file(self):
        self.filled(1)
        lock = os.path.join(self.root, lg.LOCK_NAME)
        target = os.path.join(self.tmp, 'not-there')
        os.unlink(lock)
        os.symlink(target, lock)
        self.unusable()
        self.assertFalse(os.path.exists(target))

    def test_a_directory_and_a_fifo(self):
        for make in (os.mkdir, os.mkfifo):
            with self.subTest(make=make.__name__):
                shutil.rmtree(self.root, ignore_errors=True)
                if os.path.exists(self.head):
                    os.unlink(self.head)
                self.filled(1)
                lock = os.path.join(self.root, lg.LOCK_NAME)
                os.unlink(lock)
                make(lock)
                self.unusable()

    @unittest.skipIf(os.geteuid() == 0, 'root opens every file')
    def test_no_permission(self):
        self.filled(1)
        lock = os.path.join(self.root, lg.LOCK_NAME)
        os.chmod(lock, 0)
        self.addCleanup(os.chmod, lock, 0o640)
        self.unusable()

    def test_an_open_ledger_meets_the_bad_lock_at_its_next_append(self):
        ledger = self.filled(1)
        before = Path(self.file).read_bytes()
        lock = os.path.join(self.root, lg.LOCK_NAME)
        os.unlink(lock)
        os.mkdir(lock)
        result = ledger.append('void', void_fields(2))
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertNotEqual(result.code, lg.LEDGER_BUSY)
        self.assertEqual(ledger.fault, lg.LEDGER_LOCK_UNUSABLE)
        self.assertEqual(Path(self.file).read_bytes(), before)


class RefusedRoot(Base):
    """A writer that is refused makes nothing."""

    def refused(self):
        names = sorted(os.listdir(self.tmp))
        ledger = self.open()
        self.assertEqual(ledger.fault, lg.LEDGER_ROOT_REFUSED)
        result = ledger.append('void', void_fields(1))
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(result.detail, lg.LEDGER_ROOT_REFUSED)
        self.assertEqual(sorted(os.listdir(self.tmp)), names)
        self.assertFalse(os.path.lexists(self.head))
        self.assertFalse(os.path.lexists(self.head + '.tmp'))

    def test_a_root_that_is_a_link_to_a_directory(self):
        target = os.path.join(self.tmp, 'elsewhere')
        os.mkdir(target)
        os.symlink(target, self.root)
        self.refused()
        self.assertEqual(os.listdir(target), [])

    def test_a_root_that_is_a_link_to_nothing(self):
        target = os.path.join(self.tmp, 'not-there')
        os.symlink(target, self.root)
        self.refused()
        self.assertFalse(os.path.lexists(target))

    def test_a_root_that_is_a_file(self):
        Path(self.root).write_bytes(b'')
        self.refused()
        self.assertEqual(Path(self.root).read_bytes(), b'')

    def test_a_missing_parent_is_not_made(self):
        self.root = os.path.join(self.tmp, 'a', 'b', 'ledger')
        self.head = self.root + '.head.json'
        self.refused()
        self.assertFalse(os.path.exists(os.path.join(self.tmp, 'a')))

    def test_a_link_in_the_parents_is_allowed(self):
        real = os.path.join(self.tmp, 'real')
        os.mkdir(real)
        os.symlink(real, os.path.join(self.tmp, 'via'))
        self.root = os.path.join(self.tmp, 'via', 'ledger')
        ledger = self.open()
        self.assertIsNone(ledger.fault)
        self.assertTrue(ledger.append('void', void_fields(1)).ok)
        self.assertTrue(os.path.exists(
            os.path.join(real, 'ledger.head.json')))
        self.assertEqual(lg.verify(self.root)[0], 0)
        self.assertEqual(lg.verify(os.path.join(real, 'ledger'))[0], 0)


class FileNumbers(ManyFiles):
    """The first file is 000001 and the numbers have no gap."""

    THIRD = 'decisions-000003.jsonl'
    test_two_files_are_one_chain = None
    test_a_second_file_that_does_not_start_with_a_segment_record = None
    test_an_empty_second_file_is_a_fault = None
    test_a_second_file_with_only_part_of_a_record = None
    test_a_segment_record_that_names_other_files = None
    test_a_segment_record_that_does_not_chain = None
    test_a_segment_record_inside_a_file_is_a_fault = None
    test_the_writer_writes_no_segment_record = None
    test_other_names_in_the_directory_are_not_read = None

    def test_a_gap_in_the_numbers(self):
        # A chain that is whole in every other way: the second file is
        # named 000003 and its segment record names it.
        self.SECOND = self.THIRD
        self.two_files()
        line = lg.verify(self.root)[1][0]
        self.assertTrue(line.startswith(
            f'FAULT {lg.SEGMENT_INVALID} file={self.THIRD} '), line)
        self.faulted(lg.SEGMENT_INVALID)

    def test_a_first_file_that_is_not_000001(self):
        self.filled(2)
        os.rename(self.file, os.path.join(self.root, self.THIRD))
        self.assertTrue(lg.verify(self.root)[1][0].startswith(
            f'FAULT {lg.SEGMENT_INVALID} file={self.THIRD} '))
        self.assertEqual(self.open().fault, lg.SEGMENT_INVALID)
        self.assertFalse(os.path.exists(self.file))

    def test_a_stray_file_in_a_new_root_is_refused_at_open(self):
        for content in (b'', b'not a record\n'):
            with self.subTest(content=content):
                shutil.rmtree(self.root, ignore_errors=True)
                os.makedirs(self.root)
                stray = Path(self.root, self.THIRD)
                stray.write_bytes(content)
                ledger = self.open()
                self.assertEqual(ledger.fault, lg.SEGMENT_INVALID)
                self.assertEqual(ledger.append('void', void_fields(1)).code,
                                 lg.LEDGER_UNAVAILABLE)
                # Nothing was written: no genesis, no head.
                self.assertFalse(os.path.exists(self.file))
                self.assertFalse(os.path.exists(self.head))
                self.assertFalse(os.path.exists(self.head + '.tmp'))
                self.assertEqual(stray.read_bytes(), content)
                self.assertTrue(lg.verify(self.root)[1][0].startswith(
                    f'FAULT {lg.SEGMENT_INVALID} '))

    def test_a_stray_file_beside_an_open_ledger(self):
        ledger = self.filled(2)
        before = Path(self.file).read_bytes()
        Path(self.root, self.THIRD).write_bytes(b'')
        self.assertEqual(ledger.append('void', void_fields(9)).code,
                         lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.SEGMENT_INVALID)
        self.assertEqual(Path(self.file).read_bytes(), before)

    def test_a_file_that_is_not_the_last_ends_without_a_newline(self):
        self.two_files()
        whole = Path(self.file).read_bytes()
        self.assertTrue(whole.endswith(b'\n'))
        Path(self.file).write_bytes(whole[:-1])
        line = lg.verify(self.root)[1][0]
        self.assertTrue(line.startswith(
            f'FAULT {lg.TORN_TAIL} file={lg.FIRST_FILE} line=3 '), line)
        self.assertEqual(lg.open_reader(self.root).fault, lg.TORN_TAIL)
        self.faulted(lg.TORN_TAIL)


class WriterKeys(Base):
    """`ext` keys that start with `_` are the writer's own."""

    def test_a_caller_key_with_an_underscore_is_refused_at_append(self):
        ledger = self.filled(1)
        before = Path(self.file).read_bytes()
        head = Path(self.head).read_bytes()
        for ext in ({'_clock_back': True}, {'_mine': 1},
                    {'why': 'x', '_': None}):
            with self.subTest(ext=ext):
                result = ledger.append('void', void_fields(2), ext=ext)
                self.assertEqual(result.code, lg.EXT_KEY_RESERVED)
                self.assertFalse(result.ok or result.written)
                self.assertIsNone(result.record)
        self.assertIsNone(ledger.fault)
        self.assertEqual(Path(self.file).read_bytes(), before)
        self.assertEqual(Path(self.head).read_bytes(), head)
        ok = ledger.append('void', void_fields(2), ext={'mine_': 1, 'a_b': 2})
        self.assertTrue(ok.ok)
        self.assertEqual(ok.record['ext'], {'mine_': 1, 'a_b': 2})

    def test_the_same_refusal_inside_run_locked(self):
        ledger = self.filled(1)
        result = ledger.run_locked(lambda: ledger.append_locked(
            'void', void_fields(2), {'_x': 1}))
        self.assertEqual(result.code, lg.EXT_KEY_RESERVED)

    def test_a_reader_accepts_any_ext(self):
        # A later writer may have other keys of its own.
        ledger = self.filled(1)
        last = lf.parse_line(self.lines()[-1])
        forged = lf.build_record(
            'void', last['seq'] + 1, lf.format_ts(START + 900),
            last['ledger'], 'cooperative', last['hash'], void_fields(3),
            {'_later': {'any': ['thing']}, '_clock_back': 'yes'})
        with open(self.file, 'ab') as handle:
            handle.write(lf.encode_line(forged))
        Path(self.head).write_bytes(lf.encode_head(
            forged['ledger'], forged['seq'], forged['hash']))
        code, lines, _ = lg.verify(self.root)
        self.assertEqual(code, 0, lines)
        # Only the exact mark `true` is a clock warning.
        self.assertFalse(any(x.startswith('WARN') for x in lines))
        self.assertIsNone(lg.open_reader(self.root).fault)
        self.assertTrue(ledger.append('void', void_fields(4)).ok)

    def test_the_old_name_is_a_caller_key_like_any_other(self):
        ledger = self.filled(1)
        result = ledger.append('void', void_fields(2),
                               ext={'clock_back': True})
        self.assertTrue(result.ok)
        self.assertFalse(any(x.startswith('WARN')
                             for x in lg.verify(self.root)[1]))


class FailedCloses(Base):
    """`close` reports an error after the bytes are synced. It must not
    undo a record, and it must not come out of the writer."""

    def failing_close(self):
        real = os.close
        self.closed = []

        def fake(fd):
            real(fd)
            self.closed.append(fd)
            raise OSError(errno.EIO, 'Input/output error')
        return mock.patch.object(lg.os, 'close', side_effect=fake)

    def test_an_append_stands(self):
        ledger = self.filled(2)
        with self.failing_close():
            result = ledger.append('void', void_fields(40))
        self.assertTrue(result.ok, result)
        self.assertEqual(result.record['seq'], 3)
        self.assertTrue(self.closed)
        self.assertIsNone(ledger.fault)
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes())['seq'],
                         3)
        self.assertEqual(lf.parse_line(self.lines()[-1]), result.record)
        self.assertTrue(ledger.append('void', void_fields(41)).ok)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_the_first_record_stands(self):
        with self.failing_close():
            ledger = self.open()
            self.assertIsNone(ledger.fault)
            self.assertEqual(ledger.seq, 0)
            self.assertTrue(ledger.append('void', void_fields(1)).ok)
        self.assertEqual(lf.parse_head(Path(self.head).read_bytes())['seq'],
                         1)
        self.assertEqual(len(self.lines()), 2)
        self.assertIsNone(self.open().fault)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_a_second_open_a_reader_and_the_commands(self):
        self.filled(2)
        with self.failing_close():
            again = self.open()
            self.assertIsNone(again.fault)
            self.assertIsNone(lg.open_reader(self.root).fault)
            self.assertEqual(lg.verify(self.root)[0], 0)
            self.assertIsNone(lg.lock_problem(self.root))
        self.assertTrue(self.closed)

    def test_a_busy_lock_and_a_bad_lock(self):
        self.filled(1)
        quick = self.open(lock_timeout=0.05)
        holder = os.open(os.path.join(self.root, lg.LOCK_NAME), os.O_RDWR)
        fcntl.flock(holder, fcntl.LOCK_EX)
        try:
            with self.failing_close():
                self.assertEqual(quick.append('void', void_fields(2)).code,
                                 lg.LEDGER_BUSY)
                self.assertEqual(self.open(lock_timeout=0.05).fault, None)
        finally:
            os.close(holder)
        self.assertIsNone(quick.fault)
        self.assertTrue(self.closed)
        # A lock file that cannot be locked: the descriptor's close fails
        # too, and the answer is still the fault.
        with self.failing_close(), mock.patch.object(
                lg.fcntl, 'flock',
                side_effect=OSError(errno.ENOLCK, 'No locks available')):
            result = quick.append('void', void_fields(3))
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(quick.fault, lg.LEDGER_LOCK_UNUSABLE)


class OutcomeUnknown(Base):
    """The head write fails and the record cannot be taken out again."""

    def both_fail(self):
        error = OSError(errno.EIO, 'Input/output error')
        return (mock.patch.object(lg.os, 'rename', side_effect=error),
                mock.patch.object(lg.os, 'ftruncate', side_effect=error))

    def test_the_answer_is_not_a_plain_failure(self):
        ledger = self.filled(2)
        file_before = Path(self.file).read_bytes()
        head_before = Path(self.head).read_bytes()
        self.logs.clear()
        rename, truncate = self.both_fail()
        with rename, truncate:
            result = ledger.append('void', void_fields(40))
        self.assertEqual(result.code, lg.LEDGER_OUTCOME_UNKNOWN)
        self.assertNotEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assertFalse(result.ok or result.written)
        self.assertIsNone(result.record)
        self.assertIsNone(ledger.fault)
        self.assertTrue(any(x.startswith('ledger-outcome-unknown seq=3 ')
                            for x in self.logs), self.logs)
        # The record is in the file and the head is the one from before.
        now = Path(self.file).read_bytes()
        self.assertTrue(now.startswith(file_before))
        left = lf.parse_line(now[len(file_before):-1])
        self.assertEqual(left['seq'], 3)
        self.assertEqual(Path(self.head).read_bytes(), head_before)
        # A reader does not use it yet.
        self.assertEqual(len(lg.open_reader(self.root).records), 3)
        # The next use of the writer adopts it: the caller who re-reads
        # finds the record, and a blind retry would be a second record.
        self.logs.clear()
        after = ledger.append('void', void_fields(41))
        self.assertTrue(after.ok)
        self.assertEqual(after.record['seq'], 4)
        self.assertEqual(after.record['prev'], left['hash'])
        self.assertIn('ledger-head-advanced count=1 from=2 to=3', self.logs)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_a_head_failure_with_a_good_cut_back_stays_a_plain_failure(self):
        ledger = self.filled(2)
        rename, _ = self.both_fail()
        with rename:
            result = ledger.append('void', void_fields(40))
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assertEqual(len(self.lines()), 3)

    def test_at_the_first_record_the_ledger_is_left_without_a_head(self):
        rename, truncate = self.both_fail()
        with rename, truncate:
            ledger = self.open()
        self.assertTrue(any(x.startswith('ledger-outcome-unknown seq=0 ')
                            for x in self.logs), self.logs)
        self.assertEqual(len(self.lines()), 1)
        self.assertFalse(os.path.exists(self.head))
        # One genesis and no head: since control-recorded-facts the
        # writer heals it at its next use and the append goes on.
        result = ledger.append('void', void_fields(1))
        self.assertEqual(result.code, lg.OK)
        self.assertEqual(result.record['seq'], 1)
        self.assertIsNone(ledger.fault)
        self.assertTrue(any('ledger-head-healed' in x for x in self.logs))
        self.assertEqual(lg.verify(self.root)[0], 0)


class ReviewGaps(Base):
    """Checks that a second review found no test for."""

    HEAD_NAME = 'ledger.head.json'

    def test_a_cut_back_after_a_failed_record_write_is_synced(self):
        ledger = self.filled(1)
        size = os.path.getsize(self.file)

        def fail(call):
            if call[0] == 'write' and call[1] == lg.FIRST_FILE:
                raise OSError(errno.ENOSPC, 'No space left on device')
        recorder = Recorder(fail)
        with mock.patch.object(lg, 'os', recorder):
            result = ledger.append('void', void_fields(2))
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assertEqual([c[:2] for c in recorder.changes()], [
            ('write', lg.FIRST_FILE),
            ('ftruncate', lg.FIRST_FILE),
            ('fsync', lg.FIRST_FILE),
        ])
        self.assertEqual(recorder.changes()[1][2], size)

    def test_a_cut_back_after_a_failed_head_write_is_synced(self):
        ledger = self.filled(1)
        size = os.path.getsize(self.file)

        def fail(call):
            if call[0] == 'rename':
                raise OSError(errno.EIO, 'I/O error')
        recorder = Recorder(fail)
        with mock.patch.object(lg, 'os', recorder):
            result = ledger.append('void', void_fields(2))
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assertEqual([c[:2] for c in recorder.changes()][-3:], [
            ('rename', self.HEAD_NAME + '.tmp'),
            ('ftruncate', lg.FIRST_FILE),
            ('fsync', lg.FIRST_FILE),
        ])
        self.assertEqual(recorder.changes()[-2][2], size)
        self.assertEqual(os.path.getsize(self.file), size)

    def test_a_short_write_of_the_head_is_a_failed_write(self):
        ledger = self.filled(2)
        file_before = Path(self.file).read_bytes()
        head_before = Path(self.head).read_bytes()
        real = os.write

        def fake(fd, data):
            if data.endswith(b'\n'):
                return real(fd, data)
            return real(fd, data[:len(data) // 2])
        with mock.patch.object(lg.os, 'write', side_effect=fake):
            result = ledger.append('void', void_fields(40))
        self.assertEqual(result.code, lg.LEDGER_WRITE_FAILED)
        self.assertIn('short write', result.detail)
        self.assertEqual(Path(self.file).read_bytes(), file_before)
        self.assertEqual(Path(self.head).read_bytes(), head_before)
        self.assertTrue(ledger.append('void', void_fields(41)).ok)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_verify_keeps_no_record_in_memory(self):
        self.filled(6)
        seen = []
        real = lg.examine

        def fake(root, keep=lg.KEEP_ALL, settle=True):
            state = real(root, keep, settle)
            seen.append(state)
            return state
        with mock.patch.object(lg, 'examine', side_effect=fake):
            self.assertEqual(lg.verify(self.root)[0], 0)
        [state] = seen
        self.assertEqual(state.scan.count, 7)
        self.assertEqual(state.scan.records, [])

    # The three parts of "the tail is still ours", each alone.

    def test_tail_check_the_size(self):
        ledger = self.filled(2)
        with open(self.file, 'ab') as handle:
            handle.write(b'x')
        grown = Path(self.file).read_bytes()
        # Found before any write is tried: a fault, not a failed write.
        result = ledger.append('void', void_fields(5))
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.TORN_TAIL)
        self.assertEqual(Path(self.file).read_bytes(), grown)

    def test_tail_check_the_bytes(self):
        # The last record replaced by another of the same length.
        ledger = self.filled(2)
        lines = self.lines()
        last = lf.parse_line(lines[-1])
        other = lf.build_record('void', last['seq'], last['ts'],
                                last['ledger'], 'cooperative', last['prev'],
                                void_fields(9))
        swapped = lf.canonical(other)
        self.assertEqual(len(swapped), len(lines[-1]))
        self.write_lines(lines[:-1] + [swapped])
        changed = Path(self.file).read_bytes()
        result = ledger.append('void', void_fields(5))
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.HEAD_MISMATCH)
        self.assertEqual(Path(self.file).read_bytes(), changed)

    def test_tail_check_the_head(self):
        ledger = self.filled(3)
        records = [lf.parse_line(x) for x in self.lines()]
        # The head set back: the writer reads again and says so.
        Path(self.head).write_bytes(lf.encode_head(
            ledger.ledger_id, 1, records[1]['hash']))
        self.logs.clear()
        self.assertTrue(ledger.append('void', void_fields(5)).ok)
        self.assertIn('ledger-head-advanced count=2 from=1 to=3', self.logs)
        # The head replaced by something else: a fault, and no write.
        Path(self.head).write_bytes(b'not a head')
        before = Path(self.file).read_bytes()
        result = ledger.append('void', void_fields(6))
        self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.HEAD_INVALID)
        self.assertEqual(Path(self.file).read_bytes(), before)
        self.assertEqual(Path(self.head).read_bytes(), b'not a head')

    def test_a_faulted_object_reads_and_writes_nothing_more(self):
        ledger = self.filled(4)
        records = [lf.parse_line(x) for x in self.lines()]
        whole = Path(self.file).read_bytes()
        self.write_lines(self.lines()[:-1])
        self.assertEqual(ledger.append('void', void_fields(5)).code,
                         lg.LEDGER_UNAVAILABLE)
        self.assertEqual(ledger.fault, lg.LEDGER_BEHIND_HEAD)
        # The files are put back in a state a new object would heal by
        # moving the head. The faulted object must not do even that.
        Path(self.file).write_bytes(whole)
        set_back = lf.encode_head(ledger.ledger_id, 1, records[1]['hash'])
        Path(self.head).write_bytes(set_back)
        self.logs.clear()
        with mock.patch.object(lg, 'examine',
                               side_effect=AssertionError('read again')), \
                mock.patch.object(lg.os, 'open',
                                  side_effect=AssertionError('opened')):
            for _ in range(2):
                result = ledger.append('void', void_fields(5))
                self.assertEqual(result.code, lg.LEDGER_UNAVAILABLE)
                self.assertEqual(result.detail, lg.LEDGER_BEHIND_HEAD)
            inside = ledger.run_locked(lambda: 'ran')
            self.assertEqual(inside.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(self.logs, [])
        self.assertEqual(Path(self.head).read_bytes(), set_back)
        self.assertEqual(ledger.fault, lg.LEDGER_BEHIND_HEAD)

    def test_a_fault_inside_run_locked_stops_the_next_append_there(self):
        ledger = self.filled(2)
        real = os.write
        state = {'armed': True}

        def short(fd, data):
            if state['armed'] and data.endswith(b'\n'):
                state['armed'] = False
                return real(fd, data[:len(data) // 2])
            return real(fd, data)

        def action():
            first = ledger.append_locked('void', void_fields(40))
            second = ledger.append_locked('void', void_fields(41))
            return first, second
        with mock.patch.object(lg.os, 'write', side_effect=short), \
                mock.patch.object(lg.os, 'ftruncate', side_effect=OSError(
                    errno.EIO, 'Input/output error')):
            first, second = ledger.run_locked(action)
        self.assertEqual(first.code, lg.LEDGER_WRITE_FAILED)
        self.assertEqual(second.code, lg.LEDGER_UNAVAILABLE)
        self.assertEqual(second.detail, lg.TORN_TAIL)

    def test_a_first_record_that_is_written_but_not_synced_is_loaded(self):
        real = os.fsync
        state = {'calls': 0}

        def fake(fd):
            state['calls'] += 1
            if state['calls'] == 4:  # the head's directory
                raise OSError(errno.EIO, 'Input/output error')
            return real(fd)
        with mock.patch.object(lg.os, 'fsync', side_effect=fake):
            ledger = self.open()
        self.assertIsNone(ledger.fault)
        # The object knows its record: the next append reads nothing
        # again.
        with mock.patch.object(lg, 'examine',
                               side_effect=AssertionError('read again')):
            result = ledger.append('void', void_fields(1))
        self.assertTrue(result.ok, result)
        self.assertEqual(result.record['seq'], 1)

    def test_a_fifo_as_a_ledger_file(self):
        self.filled(1)
        os.unlink(self.file)
        os.mkfifo(self.file)
        code, lines, _ = lg.verify(self.root)
        self.assertEqual(code, 3)
        self.assertTrue(lines[0].startswith(
            f'FAULT {lg.LEDGER_UNREADABLE} file={lg.FIRST_FILE} '), lines)
        self.assertEqual(lg.open_reader(self.root).fault,
                         lg.LEDGER_UNREADABLE)
        ledger = self.open()
        self.assertEqual(ledger.fault, lg.LEDGER_UNREADABLE)
        self.assertEqual(ledger.append('void', void_fields(2)).code,
                         lg.LEDGER_UNAVAILABLE)

    def test_a_fifo_as_the_first_file_of_a_new_root(self):
        os.makedirs(self.root)
        os.mkfifo(self.file)
        ledger = self.open()
        self.assertEqual(ledger.fault, lg.LEDGER_UNREADABLE)
        self.assertFalse(os.path.exists(self.head))


if __name__ == '__main__':
    unittest.main()
