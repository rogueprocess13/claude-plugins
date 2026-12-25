"""Start records kept by a fleetd that is not managed (dispatch-faults-
everywhere, slice R1): `fleetd/start_book.py`, the queue pass that keeps a
record for a person's entry, the loop counters that count from it, and
`FLEET_START_POINT` at each spawn.

Run: python3 -m pytest fleet-controller/fleetd/tests/test_start_book.py -v

Parts:

  Rows      `row_ok` over the pipeline's case table
            (`lib/tests/fixtures/start-point/rows.tsv`), and the pipeline's
            `start_point_line` over the same table in one bash process.
  Budget    the shared reset budget over `budget.tsv`.
  Parity    200 seeded random logs (blank lines, CRLF, torn last lines,
            forged and real audit lines, `.verify-ctl` lines, caps 0 to 3)
            through the real `detect-resume.sh` and through
            `resolve_loop_counters`: the four counters are equal.
  Book      the file: `since` held from the start and written from the
            first person's entry on, kept over a restart, read again only
            when it changed, and a row the log does not agree with is no
            record.
  Queue     a fleetd with no deployment file: a person's entry gives a
            record and fleetd's audit line, the counters count from it, and
            the worker gets `FLEET_START_POINT`. What never resets.
  Managed   none of this.
"""
import contextlib
import io
import json
import os
import random
import re
import subprocess
import sys
import tempfile
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import assurance  # noqa: E402
from fleetd import facts  # noqa: E402
from fleetd import phase_dispatch as pd  # noqa: E402
from fleetd import spawn_backend  # noqa: E402
from fleetd import start_book as sb  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
PIPELINE = REPO / 'ticket-auto-pipeline'
FIXTURES = PIPELINE / 'lib' / 'tests' / 'fixtures' / 'start-point'
DETECT_RESUME = (PIPELINE / 'skills' / 'ticket-detect-resume'
                 / 'detect-resume.sh')
TS = '2026-12-18T10:00:00Z'
TID = 'T-1'


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


def _table(name):
    for line in (FIXTURES / name).read_text().splitlines():
        if line and not line.startswith('#'):
            yield line.split('\t')


def _unescape(text):
    """`printf %b` of the tables' fields (only \\n and \\r occur)."""
    return text.replace('\\n', '\n').replace('\\r', '\r')


def _number(text):
    """A JSON row holds numbers: a value the pipeline refuses by its form
    (a sign, a leading zero, letters) is kept as text, which no row
    takes."""
    return int(text) if re.fullmatch(r'0|[1-9][0-9]*', text) else text


def _row(line, epoch, ticket=TID):
    return {'ticket': ticket, 'epoch': epoch, 'generation': None,
            'by': 'person', 'entry': TS, 'log_lines': line}


def _counters(text, ctl_text, line, epoch):
    """What fleetd counts for a log `text`: from the start point when the
    log agrees with the row, else as before."""
    physical, whole = sb.physical_lines(text), sb.whole_lines(text)
    ctl = sb.physical_lines(ctl_text)
    if line and sb.row_ok(_row(line, epoch), whole, sb.cap(), TID):
        return pd.resolve_loop_counters(physical, ctl, start_point=line,
                                        whole_lines=whole)
    return pd.resolve_loop_counters(physical, ctl)


class Rows(unittest.TestCase):

    def test_the_table_in_python(self):
        for name, ticket, line, epoch, cap, want, log in _table('rows.tsv'):
            with self.subTest(name):
                row = _row(_number(line), _number(epoch), ticket)
                whole = sb.whole_lines(_unescape(log))
                got = sb.row_ok(row, whole, int(cap), TID)
                self.assertEqual(row['log_lines'] if got else 0, int(want))

    def test_the_same_table_in_bash_gives_the_same_point(self):
        cases = list(_table('rows.tsv'))
        with tempfile.TemporaryDirectory() as tmp:
            script = ['source "$1/start-point.sh"']
            for i, (name, ticket, line, epoch, cap, _w, log) in \
                    enumerate(cases):
                path = Path(tmp) / f'{i}' / f'{TID}-pipeline.log'
                path.parent.mkdir()
                path.write_bytes(_unescape(log).encode())
                script.append(
                    f'FLEET_START_POINT={ticket}:7:{line}:{epoch} '
                    f'VERIFY_RESET_MAX={cap} FLEET_WORKER_PID=1 '
                    f'FLEET_GENERATION=7 start_point_line {TID} {path}')
            env = {k: v for k, v in os.environ.items()
                   if not k.startswith('FLEET_')}
            done = subprocess.run(
                ['bash', '-c', '\n'.join(script), 'rows',
                 str(PIPELINE / 'lib')], capture_output=True, text=True,
                timeout=120, env=env)
        self.assertEqual(done.returncode, 0, done.stderr)
        got = done.stdout.split()
        self.assertEqual(len(got), len(cases))
        for (name, ticket, line, epoch, cap, want, log), bash in zip(
                cases, got):
            with self.subTest(name):
                row = _row(_number(line), _number(epoch), ticket)
                ok = sb.row_ok(row, sb.whole_lines(_unescape(log)),
                               int(cap), TID)
                self.assertEqual(str(row['log_lines'] if ok else 0), bash)

    def test_the_keys_and_the_row_check_are_the_ledgers(self):
        self.assertEqual(sb.START_KEYS, facts.START_KEYS)
        self.assertEqual(sb.PERSON, facts.enforce.PERSON)
        good = _row(3, 1)
        cases = [good, dict(good, epoch=0), dict(good, by='fleetd'),
                 dict(good, entry='2026-12-18 10:00:00'),
                 dict(good, log_lines=-1), dict(good, log_lines='3'),
                 dict(good, generation=4), dict(good, generation=True),
                 dict(good, ticket='bad id'), {**good, 'more': 1},
                 {k: v for k, v in good.items() if k != 'epoch'}]
        for row in cases:
            with self.subTest(row=row):
                self.assertEqual(sb.start_ext_ok(row),
                                 facts.start_ext_ok(row))
        self.assertEqual(sb.timestamp_ok(TS), facts.enforce.timestamp_ok(TS))

    def test_the_cap_reads_as_the_pipeline_reads_it(self):
        for raw, want in (('2', 2), ('0', 0), ('3', 3), ('02', 2), ('', 2),
                          ('x', 2), ('-1', 2), ('²', 2),
                          ('1234567890', sb.NUMBER_MAX)):
            with self.subTest(raw=raw):
                self.assertEqual(sb.cap({'VERIFY_RESET_MAX': raw}), want)
        self.assertEqual(sb.cap({}), 2)


class Budget(unittest.TestCase):

    def test_the_table(self):
        for name, cap, start, ctl, want, log in _table('budget.tsv'):
            with self.subTest(name), mock.patch.dict(
                    os.environ, {'VERIFY_RESET_MAX': cap}):
                line, epoch = (0, 0) if start == '-' else map(
                    int, start.split(':'))
                got = _counters(_unescape(log), _unescape(ctl), line, epoch)
                self.assertEqual(got['VERIFY_ATTEMPTS'], int(want))

    def test_two_resets_and_a_start_honour_the_first_two_by_position(self):
        log = ''.join(f'{TS}|{line}\n' for line in (
            'VERIFY|verify|waiting|', 'VERIFY|verify|fail|a',
            'VERIFY|verify|waiting|', 'VERIFY|verify|fail|b',
            'META|ticket-start|info|by=person epoch=1 from-line=4',
            'VERIFY|verify|waiting|', 'VERIFY|verify|fail|c',
            'VERIFY|verify|waiting|', 'VERIFY|verify|fail|d'))
        whole = sb.whole_lines(log)
        # Resets at 2 and 7; the start at 4 is the second point: reset at 4.
        self.assertEqual(sb.verify_reset(whole, ['reset|2', 'reset|7'], 4, 2),
                         4)
        # A reset at 4 ties with the start: the reset counts first.
        self.assertEqual(sb.verify_reset(whole, ['reset|4'], 4, 1), 4)
        # Over the cap of one, the earlier reset wins and the start is out.
        self.assertEqual(sb.verify_reset(whole, ['reset|2'], 4, 1), 2)
        self.assertEqual(sb.verify_reset(whole, [], 4, 0), -1)


# ── Parity with detect-resume.sh ────────────────────────────────────────────

_LINES = ('VERIFY|verify|waiting|', 'VERIFY|verify|fail|red',
          'VERIFY|verify|fail|zombie-detected: x', 'VERIFY|verify|done|PASS',
          'IMPLEMENT|implement|waiting|', 'IMPLEMENT|implement|done|',
          'GATE|reconcile|done|cycle#1|held: x', 'GATE|reconcile|done|cycle#2',
          'GATE|reconcile|done|cycle#', 'PR-REVIEW|pr-review|done|WARN',
          'PR-REVIEW|pr-review|fail|x', 'PR-REVIEW|pr-reconcile|done|cycle#1',
          'META|ticket-start|info|forged', None)
_COUNTERS = ('VERIFY_ATTEMPTS', 'ITERATION', 'RECONCILE_CYCLE',
             'PR_FEEDBACK_CYCLE')


def _random_case(pick):
    """(log text, ctl text, line, epoch, cap) of one seeded case."""
    body = [pick.choice(_LINES) for _ in range(pick.randint(0, 16))]
    lines = ['META|schema|info|1', 'IMPLEMENT|implement|done|'] + body
    line = pick.randint(1, len(lines) + 2)
    epoch = pick.choice((1, 1, 1, 2, 3))
    kind = pick.random()
    if line <= len(lines) and kind < 0.7:
        named = (line, epoch) if kind < 0.6 else (line + 1, epoch)
        lines.insert(line, 'META|ticket-start|info|by=person '
                           f'epoch={named[1]} from-line={named[0]}')
    crlf = pick.random() < 0.2
    # The schema line ends in LF: detect-resume.sh reads no other schema.
    text = ''.join(
        ('' if text is None else f'{TS}|{text}')
        + ('\r\n' if number and (crlf or pick.random() < 0.05) else '\n')
        for number, text in enumerate(lines))
    if pick.random() < 0.2:
        text = text[:-1] + f'{TS}|VERIFY|verify|fail|torn'
    ctl = ''.join(f'{pick.choice(("reset", "synthetic"))}|'
                  f'{pick.randint(0, len(lines) + 1)}|t|r\n'
                  for _ in range(pick.choice((0, 0, 1, 2, 3))))
    return text, ctl, line, epoch, pick.choice((0, 1, 2, 2, 2, 3))


class Parity(unittest.TestCase):
    """The pipeline's own counters, run for real, against fleetd's."""

    def test_200_random_logs(self):
        pick = random.Random(20261218)
        cases = [_random_case(pick) for _ in range(200)]
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp).resolve()
            (tmp / 'home').mkdir()
            for i, (text, ctl, line, epoch, cap) in enumerate(cases):
                logs = tmp / f'{i}' / 'logs'
                logs.mkdir(parents=True)
                (logs / f'{TID}-pipeline.log').write_bytes(text.encode())
                if ctl:
                    (logs / f'{TID}-pipeline.log.verify-ctl').write_bytes(
                        ctl.encode())
                (tmp / f'{i}' / 'env').write_text(
                    f'{TID}:7:{line}:{epoch} {cap}\n')
            script = r'''
for d in "$1"/[0-9]*; do
  read -r sp cap <"$d/env"
  out=$(cd "$d" && FLEET_PIPELINE_LOG_DIR="$d/logs" FLEET_START_POINT="$sp" \
    VERIFY_RESET_MAX="$cap" FLEET_WORKER_PID=1 FLEET_GENERATION=7 \
    CLAUDE_SKILLS_LIB="$2/lib" HOME="$1/home" \
    bash "$2/skills/ticket-detect-resume/detect-resume.sh" T-1 2>/dev/null)
  printf '%s\n' "$out" | awk -v d="${d##*/}" '
    $1 ~ /^(RESUME_STEP|VERIFY_ATTEMPTS|ITERATION|RECONCILE_CYCLE|PR_FEEDBACK_CYCLE):$/ {
      v[$1] = $2 }
    END { print d, v["RESUME_STEP:"], v["VERIFY_ATTEMPTS:"], v["ITERATION:"],
      v["RECONCILE_CYCLE:"], v["PR_FEEDBACK_CYCLE:"] }'
done
'''
            env = {k: v for k, v in os.environ.items()
                   if not k.startswith(('FLEET_', 'VERIFY_'))}
            done = subprocess.run(
                ['bash', '-c', script, 'parity', str(tmp), str(PIPELINE)],
                capture_output=True, text=True, timeout=600, env=env)
            self.assertEqual(done.returncode, 0, done.stderr)
            bash = {int(row.split()[0]): row.split()[1:]
                    for row in done.stdout.splitlines()}
            self.assertEqual(len(bash), len(cases))
            honoured = 0
            for i, (_t, _c, line, epoch, cap) in enumerate(cases):
                step, *counts = bash[i]
                self.assertNotIn(step, ('STEP_1', 'GATE_STILL_HELD',
                                        'REPOS_ROOT_UNRESOLVED'), i)
                # Read after the script: it may close an open bracket.
                logs = tmp / f'{i}' / 'logs'
                text = (logs / f'{TID}-pipeline.log').read_bytes().decode()
                ctl_path = logs / f'{TID}-pipeline.log.verify-ctl'
                ctl = (ctl_path.read_bytes().decode()
                       if ctl_path.exists() else '')
                with mock.patch.dict(os.environ,
                                     {'VERIFY_RESET_MAX': str(cap)}):
                    got = _counters(text, ctl, line, epoch)
                    honoured += sb.row_ok(_row(line, epoch),
                                          sb.whole_lines(text), cap, TID)
                with self.subTest(case=i):
                    self.assertEqual([str(got[n]) for n in _COUNTERS],
                                     counts)
        # The generator reaches both sides of the rule.
        self.assertGreater(honoured, 40)
        self.assertLess(honoured, 160)

    def test_bash_has_no_noted_lines_and_that_is_the_only_difference(self):
        log = [f'{TS}|PR-REVIEW|pr-review|done|WARN']
        noted = [f'{TS}|PR-REVIEW|pr-review|done|WARN'] * 3
        plain = pd.resolve_loop_counters(log, [], start_point=1)
        floored = pd.resolve_loop_counters(log, [], noted_lines=noted,
                                           start_point=1)
        later = pd.resolve_loop_counters(log, [], noted_lines=noted,
                                         start_point=1,
                                         since_ts='2026-12-18T11:00:00Z')
        self.assertEqual(plain['ITERATION'], 0)
        self.assertEqual(floored['ITERATION'], 3)
        self.assertEqual(later['ITERATION'], 0)
        self.assertEqual({k: v for k, v in floored.items()
                          if k != 'ITERATION'},
                         {k: v for k, v in plain.items()
                          if k != 'ITERATION'})


# ── The file ────────────────────────────────────────────────────────────────

class Book(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.path = Path(self._tmp.name).resolve() / 'fleetd-starts.json'
        self.clock = [1_800_000_000]

    def book(self, trusted=False):
        return sb.StartBook(self.path, trusted, now=lambda: self.clock[0])

    def test_since_is_kept_from_the_first_persons_entry_on(self):
        book = self.book()
        self.assertTrue(sb.timestamp_ok(book.since()))
        self.assertFalse(self.path.exists())
        # Not kept yet: a restart takes its own time.
        self.clock[0] += 60
        self.assertNotEqual(self.book().since(), book.since())
        self.assertTrue(book.keep_since())
        data = json.loads(self.path.read_text())
        self.assertEqual(data, {'version': 1, 'since': book.since(),
                                'rows': {}})
        self.assertTrue(sb.timestamp_ok(book.since()))
        self.clock[0] += 3600
        self.assertEqual(self.book().since(), book.since())

    def test_a_restart_keeps_the_record(self):
        for trusted in (False, True):
            with self.subTest(trusted=trusted):
                self.path.unlink(missing_ok=True)
                book = self.book(trusted)
                self.assertEqual(book.record_start(TID, 1, TS, None, 3), '')
                again = self.book(trusted)
                self.assertEqual(again.row_of(TID), _row(3, 1))
                self.assertEqual(again.trusted, trusted)

    def test_a_damaged_file_is_written_again_with_no_rows(self):
        self.path.write_text('not json')
        with contextlib.redirect_stderr(io.StringIO()) as err:
            book = self.book()
        self.assertIn('cannot be read', err.getvalue())
        self.assertEqual(json.loads(self.path.read_text())['rows'], {})
        self.assertIsNone(book.row_of(TID))

    def test_a_removed_file_is_written_again_with_the_same_since(self):
        book = self.book()
        self.assertTrue(book.keep_since())
        since = json.loads(self.path.read_text())['since']
        self.path.unlink()
        self.clock[0] += 600
        self.assertIsNone(book.row_of(TID))     # reads again: no file
        self.assertFalse(book.kept)
        self.assertTrue(book.keep_since())
        self.assertEqual(json.loads(self.path.read_text()),
                         {'version': 1, 'since': since, 'rows': {}})
        # A fleetd that starts now reads that `since`, not its own clock.
        self.assertEqual(self.book().since(), since)

    def test_a_file_that_cannot_be_looked_at_is_not_written_over(self):
        """A stat that fails for another reason than "no such file" (no
        permission, an I/O error) says nothing about the file: it is still
        kept, so `keep_since` writes no empty record over it."""
        book = self.book()
        self.assertEqual(book.record_start(TID, 1, TS, None, 3), '')
        before = self.path.read_text()
        real = os.stat
        for error in (PermissionError(13, 'Permission denied'),
                      OSError(5, 'Input/output error')):
            with self.subTest(error=error):
                def stat(path, *args, **kwargs):
                    if str(path) == str(self.path) and not args \
                            and not kwargs:
                        raise error
                    return real(path, *args, **kwargs)
                with mock.patch.object(sb.os, 'stat', stat):
                    self.assertIsNone(book.row_of(TID))  # not readable now
                    self.assertTrue(book.kept)
                self.assertTrue(book.keep_since())
                self.assertEqual(self.path.read_text(), before)
                self.assertEqual(book.row_of(TID), _row(3, 1))

    def test_read_again_only_when_it_changed(self):
        book = self.book()
        book.record_start(TID, 1, TS, None, 3)
        reads = []
        real = sb.worker_file.read_json_path

        def counting(*a, **k):
            reads.append(a[0])
            return real(*a, **k)
        with mock.patch.object(sb.worker_file, 'read_json_path', counting):
            for _ in range(3):
                book.row_of(TID)
            self.assertEqual(reads, [])
            data = json.loads(self.path.read_text())
            data['rows'][TID]['log_lines'] = 2
            self.path.write_text(json.dumps(data) + '   ')
            self.assertEqual(book.row_of(TID)['log_lines'], 2)
        self.assertEqual(len(reads), 1)

    def test_a_row_the_log_does_not_name_is_no_record(self):
        book = self.book()
        book.keep_since()
        log = [f'{TS}|META|schema|info|1', f'{TS}|VERIFY|verify|fail|x',
               f'{TS}|VERIFY|verify|fail|y']
        # A hand-written row, no audit line.
        data = json.loads(self.path.read_text())
        data['rows'][TID] = _row(2, 1)
        self.path.write_text(json.dumps(data))
        self.assertIsNone(book.start_of(TID, log, 2))
        # The audit line makes it one; moving its line or epoch does not.
        log.insert(2, f'{TS}|META|ticket-start|info|by=person epoch=1 '
                      'from-line=2')
        self.assertEqual(book.start_of(TID, log, 2), _row(2, 1))
        for change in ({'log_lines': 3}, {'log_lines': 1}, {'epoch': 2}):
            data['rows'][TID] = dict(_row(2, 1), **change)
            self.path.write_text(json.dumps(data) + ' ' * change.get(
                'log_lines', change.get('epoch')))
            with self.subTest(change=change):
                self.assertIsNone(book.start_of(TID, log, 2))
        # A row filed under another ticket's name is dropped.
        data['rows'] = {'T-2': _row(2, 1)}
        self.path.write_text(json.dumps(data))
        self.assertIsNone(book.row_of('T-2'))

    def test_the_cap_and_a_failed_write(self):
        book = self.book()
        self.assertEqual(book.record_start(TID, 1, TS, None, 3, used=2,
                                           limit=2), sb.CAP_REACHED)
        self.assertEqual(book.record_start(TID, 3, TS, None, 3, used=2,
                                           limit=3), '')
        with mock.patch.object(sb.worker_file, 'write_atomic_path',
                               return_value=sb.worker_file._no('error')):
            self.assertEqual(book.record_start(
                TID, 1, '2026-12-18T11:00:00Z', None, 9), sb.NOT_WRITTEN)
        self.assertEqual(book.row_of(TID)['log_lines'], 3)
        self.assertEqual(book.record_start(TID, 0, TS, None, 3),
                         sb.BAD_ARGUMENT)


# ── The queue pass ──────────────────────────────────────────────────────────

def _ts(delta=0):
    return (datetime.now(timezone.utc) + timedelta(seconds=delta)).strftime(
        '%Y-%m-%dT%H:%M:%SZ')


FAULT = ('VERIFY|verify|waiting|', 'VERIFY|verify|fail|a',
         'VERIFY|verify|waiting|', 'VERIFY|verify|fail|b',
         'VERIFY|verify|waiting|', 'VERIFY|verify|fail|c')
ONE_MORE = ('VERIFY|verify|waiting|', 'VERIFY|verify|fail|d')


class _Fleet(unittest.TestCase):
    """A fleetd with no deployment file over a scratch directory that is
    both the state and the log directory; whole-ticket workers whose start
    is recorded, not made."""

    deployment = None

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.state = Path(self._tmp.name).resolve() / 'logs'
        self.state.mkdir()
        env = {k: v for k, v in os.environ.items()
               if k not in ('FLEET_CONTROL_STATE_DIR',
                            'FLEET_WORKER_EXCHANGE_DIR', 'VERIFY_RESET_MAX',
                            'FLEET_START_POINT', 'FLEET_CONTROL_FACTS')}
        env.update({'FLEET_PIPELINE_LOG_DIR': str(self.state),
                    'REPOS_ROOT': str(self.state.parent)})
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.notices = []
        self.spawned = []
        self.out = io.StringIO()
        self.sup = self.start()

    def start(self):
        """A fleetd (again: a restart)."""
        kwargs = {}
        if self.deployment is not None:
            kwargs['deployment_file'] = self.deployment
        sup = sup_mod.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 't.pid'),
            spawn_enabled=True, max_concurrent=4, **kwargs)
        sup._notify_control = (
            lambda thread, text: self.notices.append((thread, text)))
        return sup

    @property
    def log(self):
        return self.state / f'{TID}-pipeline.log'

    def add(self, *lines, end='\n'):
        with open(self.log, 'a', newline='') as fh:
            fh.write(''.join(f'{TS}|{line}{end}' for line in lines))

    def queue(self, **entry):
        entry = {'tid': TID, 'reason': 'x', **entry}
        with open(sup_mod._queue_file_path(self.state), 'a') as fh:
            fh.write(json.dumps(entry) + '\n')

    def take(self, fail=False, during=None):
        """One queue pass; the environments of the workers it started.
        `during`: called at the spawn, after the pass read the queue."""
        envs = []

        def spawn_worker(**kwargs):
            if during is not None:
                during()
            if fail:
                raise OSError('the preamble failed')
            envs.append(dict(kwargs.get('extra_env') or {}))
            return 4242, 'sid'
        with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE',
                               False), \
                mock.patch.object(sup_mod, 'spawn_worker', spawn_worker), \
                mock.patch.object(sup_mod, '_store_record_spawn'), \
                contextlib.redirect_stdout(self.out), \
                contextlib.redirect_stderr(self.out), self.sup._state_lock:
            self.sup._consume_queue_locked()
        self.sup._children.remove(TID)
        self.spawned.extend(envs)
        return envs

    def counters(self):
        lines = sup_mod._log_lines(str(self.log))
        return self.sup._loop_counters(TID, lines, str(self.log))

    def audit_lines(self):
        return [line for line in self.log.read_text().splitlines()
                if '|META|ticket-start|' in line]


class Queue(_Fleet):

    def test_the_fault_resets_verify_attempts_and_the_worker_is_told(self):
        """Old code: VERIFY_ATTEMPTS 4, and no FLEET_START_POINT."""
        self.add(*FAULT)
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 3)
        self.queue(by='person', timestamp=_ts(1))
        envs = self.take()
        self.assertEqual(envs, [{'FLEET_START_POINT': f'{TID}:1:6:1'}])
        self.assertEqual(len(self.audit_lines()), 1)
        self.assertTrue(self.audit_lines()[0].endswith(
            '|META|ticket-start|info|by=person epoch=1 from-line=6'))
        self.add(*ONE_MORE)
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 1)
        # The record holds over a restart.
        self.sup = self.start()
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 1)
        self.assertEqual(json.loads(
            (self.state / 'fleetd-starts.json').read_text())['rows'][TID],
            _row(6, 1) | {'entry': self.sup._starts.row_of(TID)['entry']})

    def test_no_persons_entry_no_file_and_no_change(self):
        """The default deployment: entries without `by: person`."""
        self.add(*FAULT)
        for reason in ('dispatched', 'planned-dispatch from E-1'):
            self.queue(reason=reason)
            self.assertEqual(self.take(), [{}])
        self.assertFalse((self.state / 'fleetd-starts.json').exists())
        self.assertEqual(self.audit_lines(), [])
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 3)

    def test_every_counter_counts_from_the_start(self):
        self.add('PR-REVIEW|pr-review|done|WARN',
                 'PR-REVIEW|pr-reconcile|done|cycle#1',
                 'GATE|reconcile|done|cycle#1', *FAULT)
        self.queue(by='person', timestamp=_ts(1))
        self.take()
        self.assertEqual(self.counters(), {
            'ITERATION': 0, 'PR_FEEDBACK_CYCLE': 0, 'RECONCILE_CYCLE': 0,
            'VERIFY_ATTEMPTS': 0})

    def test_what_never_resets(self):
        self.add(*FAULT)
        old = _ts(-3600)
        for entry in ({}, {'by': 'person'}, {'by': 'person',
                                              'timestamp': 'yesterday'},
                      {'by': 'person', 'timestamp': old},
                      {'by': 'fleetd', 'timestamp': _ts(1)},
                      {'timestamp': _ts(1)},
                      {'reason': 'reap-resume'},
                      {'reason': 'self-check-resume'},
                      {'reason': 'control-hold-resume'},
                      {'reason': 'orphan-reconciliation'},
                      {'reason': 'planned-dispatch from E-1'}):
            with self.subTest(entry=entry):
                self.queue(**entry)
                self.assertEqual(self.take(), [{}])
                self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 3)
        self.assertEqual(self.audit_lines(), [])
        self.assertEqual(json.loads(
            (self.state / 'fleetd-starts.json').read_text())['rows'], {})

    def test_an_entry_not_newer_than_the_last_record_is_no_second_one(self):
        self.add(*FAULT)
        stamp = _ts(1)
        self.queue(by='person', timestamp=stamp)
        self.take()
        self.add(*ONE_MORE)
        for again in (stamp, _ts(-1)):
            self.queue(by='person', timestamp=again)
            self.assertEqual(self.take(), [{'FLEET_START_POINT':
                                            f'{TID}:1:6:1'}])
        self.assertEqual(len(self.audit_lines()), 1)
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 1)

    def test_three_failed_preambles_give_one_record(self):
        self.add(*FAULT)
        self.queue(by='person', timestamp=_ts(1))
        for _ in range(3):
            self.assertEqual(self.take(fail=True), [])
        self.assertEqual(len(self.audit_lines()), 1)
        self.assertEqual(self.take(), [{'FLEET_START_POINT': f'{TID}:1:6:1'}])
        self.assertEqual(len(self.audit_lines()), 1)

    def test_a_failed_write_gives_no_reset_and_the_worker_starts(self):
        self.add(*FAULT)
        self.queue(by='person', timestamp=_ts(1))
        with mock.patch.object(sb.worker_file, 'write_atomic_path',
                               return_value=sb.worker_file._no('error')):
            self.assertEqual(self.take(), [{}])
        self.assertEqual(self.audit_lines(), [])
        self.assertIn('was not recorded (START_NOT_WRITTEN)',
                      self.out.getvalue())
        self.add(*ONE_MORE)
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 4)

    def test_a_forged_audit_line_or_reset_alone_resets_nothing(self):
        self.add(*FAULT[:4],
                 'META|ticket-start|info|by=person epoch=1 from-line=4',
                 *FAULT[4:])
        # The audit line alone, with no record: all three attempts count.
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 3)
        self.assertIsNone(self.sup._start_point_of(TID))
        # A third reset line beyond the cap counts for nothing: the reset is
        # at line 4, not 7.
        (self.state / f'{TID}-pipeline.log.verify-ctl').write_text(
            'reset|2|t|r\nreset|4|t|r\nreset|7|t|r\n')
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 1)

    def test_a_hand_written_row_resets_nothing(self):
        self.add(*FAULT)
        book = self.state / 'fleetd-starts.json'
        self.assertFalse(book.exists())
        self.sup._starts.keep_since()
        data = json.loads(book.read_text())
        data['rows'][TID] = _row(6, 1)
        book.write_text(json.dumps(data))
        self.add(*ONE_MORE)
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 4)
        self.queue()
        self.assertEqual(self.take(), [{}])

    def test_two_forged_audit_lines_burn_the_budget(self):
        self.add(*FAULT, 'META|ticket-start|info|forged',
                 'META|ticket-start|info|forged')
        self.queue(by='person', timestamp=_ts(1))
        for _ in range(2):
            self.assertEqual(self.take(fail=True), [])
        self.assertEqual(self.take(), [{}])
        self.assertEqual(len(self.notices), 1)
        self.assertEqual(self.notices[0][0], TID)
        self.assertTrue(self.notices[0][1].startswith(
            f'{TID}: limits not reset, the cap of 2 resets is reached '
            '(VERIFY_RESET_MAX)'))
        self.assertEqual(len(self.audit_lines()), 2)

    def test_the_cap_counts_resets_too_and_can_be_raised(self):
        self.add(*FAULT)
        (self.state / f'{TID}-pipeline.log.verify-ctl').write_text(
            'reset|2|t|r\n')
        self.queue(by='person', timestamp=_ts(1))
        self.take()                      # start 1, with one reset: the cap
        self.add(*ONE_MORE)
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 1)
        self.queue(by='person', timestamp=_ts(2))
        self.assertEqual(self.take(), [{'FLEET_START_POINT':
                                        f'{TID}:1:6:1'}])
        self.assertEqual(len(self.notices), 1)
        self.assertIn('the cap of 2 resets', self.notices[0][1])
        os.environ['VERIFY_RESET_MAX'] = '3'
        self.queue(by='person', timestamp=_ts(3))
        self.assertEqual(self.take(), [{'FLEET_START_POINT':
                                        f'{TID}:1:9:2'}])
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 0)
        self.assertEqual(len(self.audit_lines()), 2)

    def test_blank_torn_and_crlf_lines(self):
        self.add('VERIFY|verify|waiting|', end='\r\n')
        with open(self.log, 'a') as fh:
            fh.write('\n')
        self.add('VERIFY|verify|fail|a', end='\r\n')
        with open(self.log, 'a') as fh:
            fh.write(f'{TS}|VERIFY|verify|wai')        # torn
        self.queue(by='person', timestamp=_ts(1))
        self.assertEqual(self.take(), [{'FLEET_START_POINT':
                                        f'{TID}:1:3:1'}])
        with open(self.log, newline='') as fh:
            lines = fh.read().split('\n')
        self.assertEqual(lines[3], f'{TS}|VERIFY|verify|wai')
        self.assertTrue(lines[4].endswith('epoch=1 from-line=3'))
        self.add(*ONE_MORE)
        self.assertEqual(self.counters()['VERIFY_ATTEMPTS'], 1)

    def test_a_phase_worker_gets_its_own_generation_and_a_sidecar_none(self):
        self.add(*FAULT)
        self.queue(by='person', timestamp=_ts(1))
        self.take()
        given = []
        with mock.patch.object(
                sup_mod, 'spawn_phase_worker',
                lambda *a, **k: given.append(k.get('extra_env'))
                or (_ for _ in ()).throw(OSError('stop here'))), \
                mock.patch.object(self.sup, '_resolve_generation',
                                  return_value=5), \
                contextlib.redirect_stderr(self.out):
            with self.assertRaises(OSError):
                self.sup.spawn_phase(TID, 'STEP_1', str(self.log),
                                     extra_env={'TAP_LOG': 'x'})
        self.assertEqual(given, [{'TAP_LOG': 'x',
                                  'FLEET_START_POINT': f'{TID}:5:6:1'}])
        # The value fleetd's own environment holds reaches no one.
        with mock.patch.dict(os.environ, {'FLEET_START_POINT': 'leak'}):
            for kind in (spawn_backend.KIND_WORKER,
                         spawn_backend.KIND_SIDECAR):
                env = sup_mod._build_worker_env(
                    ['true'], TID, 5, str(self.state), str(self.state),
                    None, '', None, kind=kind)
                self.assertNotIn('FLEET_START_POINT', env, kind)
            env = sup_mod._build_worker_env(
                ['true'], TID, 5, str(self.state), str(self.state), None,
                'VERIFY', {'FLEET_START_POINT': f'{TID}:5:6:1'})
            self.assertEqual(env['FLEET_START_POINT'], f'{TID}:5:6:1')

    def test_one_user_with_facts_on_keeps_the_floors(self):
        """O5: a start lifts the noted floors only in control's place."""
        self.add('PR-REVIEW|pr-review|done|WARN', *FAULT)
        noted = [f'{TS}|PR-REVIEW|pr-review|done|WARN']
        self.queue(by='person', timestamp=_ts(1))
        self.take()
        with mock.patch.object(sup_mod, '_noted_step_lines',
                               lambda tid: noted):
            self.assertEqual(self.counters()['ITERATION'], 1)
            self.sup._starts.trusted = True
            self.assertEqual(self.counters()['ITERATION'], 0)

    def test_an_entry_from_before_the_first_start_is_no_start(self):
        """Queued for an older fleetd: older than `since()`."""
        self.add(*FAULT)
        self.queue(by='person', timestamp=_ts(-60))
        self.assertEqual(self.take(), [{}])
        self.assertEqual(self.audit_lines(), [])
        # The first entry after it records (M1).
        self.queue(by='person', timestamp=_ts(1))
        self.assertEqual(self.take(), [{'FLEET_START_POINT':
                                        f'{TID}:1:6:1'}])

    def test_an_entry_queued_during_a_drain_records_after_the_restart(self):
        """review-r1 SHOULD 1: the pass that meets the entry returns early
        (a version drain, spawn off, full slots); the restart it ends in
        still takes the entry as a start. Old placement: `drop`."""
        for early in ('_version_drain', '_spawn_enabled', '_max_concurrent'):
            with self.subTest(early=early):
                self.log.unlink(missing_ok=True)
                self.add(*FAULT)
                (self.state / 'fleetd-starts.json').unlink(missing_ok=True)
                sup_mod._queue_file_path(self.state).unlink(missing_ok=True)
                self.sup = self.start()
                # This version first ran an hour ago; the entry is from
                # half an hour ago.
                self.sup._starts._since = _ts(-3600)
                self.queue(by='person', timestamp=_ts(-1800))
                setattr(self.sup, early,
                        {'_version_drain': True, '_spawn_enabled': False,
                         '_max_concurrent': 0}[early])
                with self.sup._state_lock:
                    self.assertEqual(self.sup._consume_queue_locked(), set())
                self.assertTrue(self.sup._starts.kept)
                self.sup = self.start()
                self.assertLess(self.sup._starts.since(), _ts(-1800))
                self.assertEqual(self.take(), [{'FLEET_START_POINT':
                                                f'{TID}:1:6:1'}])
                self.assertEqual(len(self.audit_lines()), 1)

    def test_a_restamp_during_the_pass_is_taken_at_the_next(self):
        """review-r1 (R2) SHOULD 1: fleet-start.sh re-stamps the entry after
        the pass read the queue and before it removed what it took. The
        pass removes only the very entry it took, so the re-stamp stays and
        the next pass records the start. Old code: removed by ticket id,
        the person's start lost."""
        self.add(*FAULT)
        self.queue(reason='planned-dispatch from E-1', timestamp=_ts(-5))
        path = sup_mod._queue_file_path(self.state)

        def restamp():
            entry = json.loads(path.read_text())
            entry.update(by='person', timestamp=_ts(1))
            path.write_text(json.dumps(entry) + '\n')
        self.assertEqual(self.take(during=restamp), [{}])
        left = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertEqual([e.get('by') for e in left], ['person'])
        self.assertEqual(self.take(), [{'FLEET_START_POINT': f'{TID}:1:6:1'}])
        self.assertEqual(len(self.audit_lines()), 1)
        self.assertFalse(path.exists() and path.read_text().strip())

    def test_the_split_keeps_the_book_in_the_control_directory(self):
        control = self.state.parent / 'control'
        control.mkdir()
        two = assurance.Deployment(assurance.TRUSTED, True, False,
                                   {'two_user': True, 'managed': False}, '')
        with mock.patch.dict(os.environ, {
                'FLEET_CONTROL_STATE_DIR': str(control)}):
            sup = sup_mod.Supervisor.__new__(sup_mod.Supervisor)
            sup._state_dir = self.state
            sup._deployment = two
            sup._start_book_init()
        self.assertTrue(sup._starts.trusted)
        self.assertEqual(Path(sup._starts.path),
                         control / 'fleetd-starts.json')
        self.assertTrue(sup._starts.keep_since())
        self.assertTrue((control / 'fleetd-starts.json').exists())
        self.assertEqual(os.listdir(self.state), [])


class Managed(unittest.TestCase):

    def test_no_book_and_no_start_point(self):
        with tempfile.TemporaryDirectory() as tmp:
            sup = sup_mod.Supervisor.__new__(sup_mod.Supervisor)
            sup._state_dir = Path(tmp)
            sup._deployment = assurance.Deployment(
                assurance.TRUSTED, True, True,
                {'two_user': True, 'managed': True}, '')
            sup._start_book_init()
            self.assertIsNone(sup._starts)
            self.assertEqual(os.listdir(tmp), [])
            self.assertEqual(sup._start_point_env(TID, 3), {})
            # A file that cannot be trusted keeps none either.
            sup._deployment = assurance.Deployment(assurance.BAD, True,
                                                   False, {}, 'X')
            sup._start_book_init()
            self.assertIsNone(sup._starts)
            self.assertEqual(os.listdir(tmp), [])


if __name__ == '__main__':
    unittest.main()
