"""
Tests for fleetd's tracker event-board pusher (fleetd/pusher.py),
tracker-event-board-pusher Phase B2 Section 5.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_pusher.py -v

Module-level tests (drain/ordering/failure-isolation) exercise pusher.py
directly against the real bash cursor/driver scripts in
ticket-auto-pipeline/lib — the same scripts outbox-drain.sh uses, so a
passing test here is evidence about the real cross-language contract, not a
mock of it. The Supervisor wiring test at the bottom reuses
test_supervisor.py's HoldReconcilePassTest stub-and-SystemExit pattern to
prove the ENABLE gate at the run_observe call site itself.
"""

import contextlib
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import pusher  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TICKET_AUTO_LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
FIXTURES_DRIVER_DIR = TICKET_AUTO_LIB / 'tests' / 'fixtures' / 'board-drivers'


def _write_outbox(log_dir, tid, events, legacy=False):
    """events: list of (event, data) tuples. Writes seq 1..N in order,
    matching events.sh's record shape closely enough for pusher.py's own
    reader (seq, event, data are the only fields it consumes).

    Also writes the origin sidecar a new outbox gets from emit_event
    (board-cursor-first-drain), so every record counts as unprojected.
    legacy=True leaves it out: an outbox written before projection existed,
    which no emit has touched since, so a cursor-less board starts at its
    tail."""
    if not legacy:
        (Path(log_dir) / f'.{tid}-outbox-origin.json').write_text(json.dumps(
            {'tid': tid, 'origin_seq': 0, 'created_at': '2026-09-20T00:00:00Z',
             'kind': 'new'}))
    outbox = Path(log_dir) / f'{tid}-outbox.jsonl'
    with open(outbox, 'w') as f:
        for i, (event, data) in enumerate(events, start=1):
            rec = {
                'seq': i, 'tid': tid, 'ts': '2026-09-20T00:00:00Z',
                'gen': 0, 'event': event, 'data': data, 'from_hint': None,
            }
            f.write(json.dumps(rec) + '\n')


class DrainTicketTest(unittest.TestCase):
    """5.4: a ticket with unconsumed entries is drained; cursor advances."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.ws = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def test_drain_ticket_advances_cursor_past_every_entry(self):
        _write_outbox(self.ws, 'T-1', [
            ('gate-held', {'reason': 'a'}),
            ('gate-released', {'provenance': 'human'}),
        ])
        ok = pusher.drain_ticket('T-1', log_dir=self.ws,
                                  lib_dir=TICKET_AUTO_LIB, drivers=['linear'])
        self.assertTrue(ok)
        cursor_file = self.ws / '.T-1-cursor-linear.json'
        self.assertTrue(cursor_file.is_file())
        cursor = json.loads(cursor_file.read_text())
        self.assertEqual(cursor['seq'], 2)

    def test_drain_ticket_with_no_outbox_is_a_noop(self):
        ok = pusher.drain_ticket('T-NONE', log_dir=self.ws,
                                  lib_dir=TICKET_AUTO_LIB, drivers=['linear'])
        self.assertTrue(ok)


class FirstDrainTest(unittest.TestCase):
    """board-cursor-first-drain (review ARCH-9): a cursor-less board starts at
    the outbox's origin sidecar, else its tail, so the pusher never replays
    pre-projection history. Same fixtures as the bash drain cases in
    test-board-cursor-fastforward.sh, same expected dispatch lists."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.ws = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def _audit_seqs(self, tid):
        path = self.ws / f'{tid}-board-dispatch-jsonl-audit.jsonl'
        if not path.is_file():
            return []
        return [json.loads(line)['seq'] for line in path.read_text().splitlines()
                if line.strip()]

    def _drain(self, tid):
        return pusher.drain_ticket(
            tid, log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
            driver_dir_override=FIXTURES_DRIVER_DIR, drivers=['jsonl-audit'])

    def _emit(self, tid, event, data='{}'):
        import subprocess
        env = {**os.environ, 'FLEET_PIPELINE_LOG_DIR': str(self.ws)}
        for k in ('FLEET_GENERATION', 'FLEET_STATE_DIR', 'FLEET_WORKER_PID'):
            env.pop(k, None)
        subprocess.run(['bash', str(TICKET_AUTO_LIB / 'events.sh'), 'emit',
                        tid, event, data], check=True, env=env,
                       capture_output=True)

    def test_new_ticket_projects_every_event(self):
        self._emit('T-N', 'gate-held', '{"reason":"a"}')
        self.assertTrue(self._drain('T-N'))
        self._emit('T-N', 'gate-released', '{"provenance":"human"}')
        self.assertTrue(self._drain('T-N'))
        self.assertEqual(self._audit_seqs('T-N'), [1, 2])

    def test_a_new_outbox_under_an_old_cursor_projects_again(self):
        """The outbox was removed and started again at seq 1 while the
        cursor still stands at the old tail: the board starts again at the
        origin `emit_event` reset, as the bash drain does."""
        # The fixture driver leaves out a seq it has seen, so this case
        # has its own driver, which lists every call.
        driver_dir = self.ws / 'drivers'
        driver_dir.mkdir()
        applied = self.ws / 'applied.txt'
        script = driver_dir / 'jsonl-audit.sh'
        script.write_text('#!/usr/bin/env bash\n'
                          f'echo "$4 $3" >>"{applied}"\n')
        script.chmod(script.stat().st_mode | stat.S_IEXEC)

        def drain():
            return pusher.drain_ticket(
                'T-RS', log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
                driver_dir_override=driver_dir, drivers=['jsonl-audit'])

        for n in range(3):
            self._emit('T-RS', 'gate-held', '{"reason":"a"}')
        self.assertTrue(drain())
        (self.ws / 'T-RS-outbox.jsonl').unlink()
        self._emit('T-RS', 'gate-released', '{"provenance":"human"}')
        self.assertTrue(drain())
        want = ['1 gate-held', '2 gate-held', '3 gate-held',
                '1 gate-released']
        self.assertEqual(applied.read_text().splitlines(), want)
        cursor = json.loads((self.ws / '.T-RS-cursor-jsonl-audit.json')
                            .read_text())
        self.assertEqual(cursor['seq'], 1)
        # Nothing is applied twice by a further pass.
        self.assertTrue(drain())
        self.assertEqual(applied.read_text().splitlines(), want)

    def test_a_shorter_outbox_with_no_origin_applies_nothing_again(self):
        _write_outbox(self.ws, 'T-RT', [('gate-held', {})] * 2, legacy=True)
        (self.ws / '.T-RT-cursor-jsonl-audit.json').write_text(json.dumps(
            {'tid': 'T-RT', 'board_id': 'jsonl-audit', 'seq': 12,
             'attempts': 0, 'updated_at': 'x'}))
        self.assertTrue(self._drain('T-RT'))
        self.assertEqual(self._audit_seqs('T-RT'), [])
        cursor = json.loads((self.ws / '.T-RT-cursor-jsonl-audit.json')
                            .read_text())
        self.assertEqual(cursor['seq'], 2)

    def test_an_outbox_that_cannot_be_read_keeps_the_cursor(self):
        (self.ws / '.T-RU-cursor-jsonl-audit.json').write_text(json.dumps(
            {'tid': 'T-RU', 'board_id': 'jsonl-audit', 'seq': 12,
             'attempts': 0, 'updated_at': 'x'}))
        (self.ws / 'T-RU-outbox.jsonl').write_text('not json\n')
        self.assertTrue(self._drain('T-RU'))
        cursor = json.loads((self.ws / '.T-RU-cursor-jsonl-audit.json')
                            .read_text())
        self.assertEqual(cursor['seq'], 12)

    def test_idle_legacy_ticket_dispatches_nothing(self):
        _write_outbox(self.ws, 'T-L', [('gate-held', {})] * 6, legacy=True)
        self.assertTrue(self._drain('T-L'))
        self.assertEqual(self._audit_seqs('T-L'), [])

    def test_legacy_ticket_projects_only_new_event(self):
        _write_outbox(self.ws, 'T-L', [('gate-held', {})] * 6, legacy=True)
        self._emit('T-L', 'gate-released', '{"provenance":"human"}')
        self.assertTrue(self._drain('T-L'))
        self.assertEqual(self._audit_seqs('T-L'), [7])

    def _assert_skipped(self, run_result):
        _write_outbox(self.ws, 'T-E', [('gate-held', {})] * 3)
        with mock.patch.object(pusher.subprocess, 'run',
                               wraps=pusher.subprocess.run) as run:
            real = pusher.subprocess.run

            def fake(cmd, *a, **kw):
                if len(cmd) > 2 and cmd[2] == 'get':
                    return run_result(cmd)
                return real(cmd, *a, **kw)
            run.side_effect = fake
            with mock.patch('sys.stderr') as err:
                ok = self._drain('T-E')
        self.assertFalse(ok)
        self.assertEqual(self._audit_seqs('T-E'), [])
        self.assertFalse((self.ws / '.T-E-cursor-jsonl-audit.json').exists())
        self.assertTrue(any('cursor read failed' in str(c)
                            for c in err.write.call_args_list))

    def test_cursor_get_timeout_skips_ticket(self):
        import subprocess

        def boom(cmd):
            raise subprocess.TimeoutExpired(cmd, 30)
        self._assert_skipped(boom)

    def test_cursor_get_garbage_skips_ticket(self):
        import subprocess
        self._assert_skipped(lambda cmd: subprocess.CompletedProcess(
            cmd, 0, stdout='not-a-number\n', stderr=''))


class PusherPassOrderingTest(unittest.TestCase):
    """5.5: concurrent multi-ticket pushes preserve per-ticket seq order,
    verified against the jsonl-audit test fixture's recorded dispatch
    order (never the production linear driver, which is a no-op and
    records nothing observable)."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.ws = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def _audit_records(self, tid):
        path = self.ws / f'{tid}-board-dispatch-jsonl-audit.jsonl'
        if not path.is_file():
            return []
        return [json.loads(line) for line in path.read_text().splitlines()
                if line.strip()]

    def test_two_tickets_each_stay_internally_ordered(self):
        _write_outbox(self.ws, 'T-A', [
            ('gate-held', {}), ('gate-released', {}), ('blocked', {}),
        ])
        _write_outbox(self.ws, 'T-B', [
            ('gate-held', {}), ('unblocked', {}),
        ])
        results = pusher.pusher_pass(
            log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
            driver_dir_override=FIXTURES_DRIVER_DIR, drivers=['jsonl-audit'])
        self.assertEqual(results, {'T-A': True, 'T-B': True})

        a_seqs = [r['seq'] for r in self._audit_records('T-A')]
        b_seqs = [r['seq'] for r in self._audit_records('T-B')]
        self.assertEqual(a_seqs, [1, 2, 3])
        self.assertEqual(b_seqs, [1, 2])


class PusherPassFailureIsolationTest(unittest.TestCase):
    """5.6: a driver failure for one ticket does not prevent other tickets
    from draining in the same cycle."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.ws = Path(self._tmp.name)
        self._driver_tmp = tempfile.TemporaryDirectory()
        self.driver_dir = Path(self._driver_tmp.name)
        # A driver that fails only for TID "T-FAIL", succeeds (no-op) for
        # everything else — simulates one ticket's dispatch failing while
        # the driver itself is healthy for the rest of the fleet.
        script = self.driver_dir / 'flaky.sh'
        script.write_text(
            '#!/usr/bin/env bash\n'
            'tid="$2"\n'
            'if [ "$tid" = "T-FAIL" ]; then exit 1; else exit 0; fi\n'
        )
        script.chmod(script.stat().st_mode | stat.S_IEXEC)

    def tearDown(self):
        self._tmp.cleanup()
        self._driver_tmp.cleanup()

    def test_one_tickets_driver_failure_does_not_block_another(self):
        _write_outbox(self.ws, 'T-FAIL', [('gate-held', {})])
        _write_outbox(self.ws, 'T-OK', [('gate-held', {})])

        results = pusher.pusher_pass(
            log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
            driver_dir_override=self.driver_dir, drivers=['flaky'])

        self.assertEqual(results, {'T-FAIL': False, 'T-OK': True})

        fail_cursor = self.ws / '.T-FAIL-cursor-flaky.json'
        ok_cursor = self.ws / '.T-OK-cursor-flaky.json'
        # tracker-flow-projection-cutover: a failed dispatch now records an
        # attempts count (task 6.2/6.3), so the cursor file exists — but
        # its seq must still be 0 (unchanged, never advanced past a
        # failure).
        self.assertTrue(fail_cursor.is_file())
        self.assertEqual(json.loads(fail_cursor.read_text())['seq'], 0)
        self.assertEqual(json.loads(fail_cursor.read_text())['attempts'], 1)
        self.assertTrue(ok_cursor.is_file())
        self.assertEqual(json.loads(ok_cursor.read_text())['seq'], 1)


class DeadLetterTest(unittest.TestCase):
    """tracker-flow-projection-cutover task 6.3/6.8: attempts increment on
    each failed dispatch and reset on success; reaching max_attempts writes
    a dead-letter marker, raises a best-effort notification, and advances
    the cursor past the entry."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.ws = Path(self._tmp.name)
        self._driver_tmp = tempfile.TemporaryDirectory()
        self.driver_dir = Path(self._driver_tmp.name)

    def tearDown(self):
        self._tmp.cleanup()
        self._driver_tmp.cleanup()

    def _always_failing_driver(self):
        script = self.driver_dir / 'linear.sh'
        script.write_text('#!/usr/bin/env bash\nexit 1\n')
        script.chmod(script.stat().st_mode | stat.S_IEXEC)

    def test_attempts_increment_on_each_failure(self):
        self._always_failing_driver()
        _write_outbox(self.ws, 'T-DL1', [('gate-held', {})])

        pusher.drain_ticket(
            'T-DL1', log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
            driver_dir_override=self.driver_dir, drivers=['linear'],
            max_attempts=5)
        pusher.drain_ticket(
            'T-DL1', log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
            driver_dir_override=self.driver_dir, drivers=['linear'],
            max_attempts=5)

        cursor_file = self.ws / '.T-DL1-cursor-linear.json'
        self.assertEqual(json.loads(cursor_file.read_text())['attempts'], 2)
        self.assertEqual(json.loads(cursor_file.read_text())['seq'], 0)

    def test_dead_letter_at_max_attempts_writes_marker_and_advances(self):
        self._always_failing_driver()
        _write_outbox(self.ws, 'T-DL2', [('gate-held', {})])

        with mock.patch.object(pusher, '_notify_stalled') as notify:
            for _ in range(3):
                pusher.drain_ticket(
                    'T-DL2', log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
                    driver_dir_override=self.driver_dir, drivers=['linear'],
                    max_attempts=3, fleet_lib_dir=str(self.ws),
                    state_dir=str(self.ws))

        notify.assert_called_once()
        called_args = notify.call_args[0]
        self.assertEqual(called_args[2], 'T-DL2')  # tid
        self.assertEqual(called_args[4], 1)  # seq

        log_file = self.ws / 'T-DL2-pipeline.log'
        self.assertTrue(log_file.is_file())
        self.assertIn('META|board-dead-letter|warn|seq=1', log_file.read_text())

        cursor_file = self.ws / '.T-DL2-cursor-linear.json'
        cursor = json.loads(cursor_file.read_text())
        self.assertEqual(cursor['seq'], 1)
        self.assertEqual(cursor['attempts'], 0)

    def _drains_until_dead_letter(self, tid, limit=8):
        """Failed drains of one entry with no `max_attempts` given, as
        production calls it: how many it took to dead-letter (None: more
        than `limit`)."""
        self._always_failing_driver()
        _write_outbox(self.ws, tid, [('gate-held', {})])
        log_file = self.ws / f'{tid}-pipeline.log'
        with mock.patch.object(pusher, '_notify_stalled'):
            for n in range(1, limit + 1):
                pusher.drain_ticket(
                    tid, log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
                    driver_dir_override=self.driver_dir, drivers=['linear'],
                    fleet_lib_dir=str(self.ws), state_dir=str(self.ws))
                if (log_file.is_file() and 'META|board-dead-letter|warn|seq=1'
                        in log_file.read_text()):
                    return n
        return None

    def test_the_setting_is_the_cap_when_no_cap_is_passed(self):
        with mock.patch.dict(os.environ, {'FLEET_BOARD_MAX_ATTEMPTS': '2'}):
            self.assertEqual(self._drains_until_dead_letter('T-DL4'), 2)

    def test_the_cap_is_five_when_the_setting_is_unset(self):
        with mock.patch.dict(os.environ):
            os.environ.pop('FLEET_BOARD_MAX_ATTEMPTS', None)
            self.assertEqual(self._drains_until_dead_letter('T-DL5'), 5)
            self.assertEqual(pusher.DEFAULT_MAX_ATTEMPTS, 5)

    def test_a_value_that_is_no_count_reads_as_five(self):
        """The same rule as outbox-drain.sh: only digits, above 0."""
        for value in ('abc', '0', '-3', '1.5', '2 x'):
            with self.subTest(value=value), mock.patch.dict(
                    os.environ, {'FLEET_BOARD_MAX_ATTEMPTS': value}):
                pusher._bad_cap_said.clear()
                err = io.StringIO()
                with contextlib.redirect_stderr(err):
                    got = self._drains_until_dead_letter(
                        'T-DL-' + str(abs(hash(value)) % 10 ** 6))
                self.assertEqual(got, 5)
                self.assertEqual(
                    err.getvalue().count('FLEET_BOARD_MAX_ATTEMPTS'), 1,
                    err.getvalue())

    def test_blanks_around_the_number_are_left_out(self):
        with mock.patch.dict(os.environ, {'FLEET_BOARD_MAX_ATTEMPTS': ' 2 '}):
            self.assertEqual(self._drains_until_dead_letter('T-DL6'), 2)

    def test_an_empty_setting_is_five_with_no_message(self):
        with mock.patch.dict(os.environ, {'FLEET_BOARD_MAX_ATTEMPTS': ''}):
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                self.assertEqual(pusher.board_max_attempts(), 5)
            self.assertEqual(err.getvalue(), '')

    def test_success_after_failures_resets_attempts(self):
        script = self.driver_dir / 'linear.sh'
        script.write_text(
            '#!/usr/bin/env bash\n'
            'if [ -f "'
            + str(self.ws / '.fail-once')
            + '" ]; then rm -f "'
            + str(self.ws / '.fail-once')
            + '"; exit 1; fi\nexit 0\n'
        )
        script.chmod(script.stat().st_mode | stat.S_IEXEC)
        (self.ws / '.fail-once').touch()
        _write_outbox(self.ws, 'T-DL3', [('gate-held', {})])

        pusher.drain_ticket(
            'T-DL3', log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
            driver_dir_override=self.driver_dir, drivers=['linear'],
            max_attempts=5)
        pusher.drain_ticket(
            'T-DL3', log_dir=self.ws, lib_dir=TICKET_AUTO_LIB,
            driver_dir_override=self.driver_dir, drivers=['linear'],
            max_attempts=5)

        cursor_file = self.ws / '.T-DL3-cursor-linear.json'
        cursor = json.loads(cursor_file.read_text())
        self.assertEqual(cursor['seq'], 1)
        self.assertEqual(cursor['attempts'], 0)


class BoardPusherLogDirTest(unittest.TestCase):
    """tracker-flow-projection-cutover task 6.5: `_board_pusher_pass`
    resolves its log dir the same way `emit_event`/the gate-hold outbox
    reader do — FLEET_PIPELINE_LOG_DIR when set, `_state_dir` otherwise —
    rather than always passing `_state_dir` regardless of that env var."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name) / 'state'
        self.pipeline_dir = Path(self._tmp.name) / 'pipeline-logs'
        self.state_dir.mkdir()
        self.pipeline_dir.mkdir()

    def tearDown(self):
        self._tmp.cleanup()

    def test_log_dir_prefers_fleet_pipeline_log_dir_env(self):
        from fleetd.supervisor import Supervisor
        sup = Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
            port=_find_free_port(),
        )
        old = os.environ.get('FLEET_PIPELINE_LOG_DIR')
        os.environ['FLEET_PIPELINE_LOG_DIR'] = str(self.pipeline_dir)
        try:
            self.assertEqual(sup._board_pusher_log_dir(), str(self.pipeline_dir))
        finally:
            if old is None:
                os.environ.pop('FLEET_PIPELINE_LOG_DIR', None)
            else:
                os.environ['FLEET_PIPELINE_LOG_DIR'] = old

    def test_log_dir_falls_back_to_state_dir(self):
        from fleetd.supervisor import Supervisor
        sup = Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
            port=_find_free_port(),
        )
        old = os.environ.pop('FLEET_PIPELINE_LOG_DIR', None)
        try:
            self.assertEqual(sup._board_pusher_log_dir(), str(self.state_dir))
        finally:
            if old is not None:
                os.environ['FLEET_PIPELINE_LOG_DIR'] = old


class RelativeLogDirIsResolvedTest(unittest.TestCase):
    """state-root-anchor rollout safety: bash's lib/log-dir.sh ignores a
    relative FLEET_PIPELINE_LOG_DIR once a log-dir anchor exists, so fleetd
    must never hand one to its scripts — the pusher would otherwise lock and
    read one directory while board-cursor.sh / the driver use another."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name).resolve()
        (self.root / 'rel-logs').mkdir()
        self._cwd = os.getcwd()
        os.chdir(self.root)
        self._old_env = os.environ.pop('FLEET_PIPELINE_LOG_DIR', None)

    def tearDown(self):
        os.chdir(self._cwd)
        if self._old_env is not None:
            os.environ['FLEET_PIPELINE_LOG_DIR'] = self._old_env
        else:
            os.environ.pop('FLEET_PIPELINE_LOG_DIR', None)
        self._tmp.cleanup()

    def _drain_recording_envs(self, **kwargs):
        seen = []
        real_run = pusher.subprocess.run

        def recording_run(*args, **kw):
            env = kw.get('env') or {}
            seen.append(env.get('FLEET_PIPELINE_LOG_DIR'))
            return real_run(*args, **kw)

        _write_outbox(self.root / 'rel-logs', 'T-1', [
            ('gate-held', {'reason': 'a'}),
        ])
        with mock.patch.object(pusher.subprocess, 'run', recording_run):
            ok = pusher.drain_ticket('T-1', lib_dir=TICKET_AUTO_LIB,
                                      drivers=['linear'], **kwargs)
        return ok, seen

    def test_relative_log_dir_argument_reaches_subprocesses_absolute(self):
        ok, seen = self._drain_recording_envs(log_dir='rel-logs')
        self.assertTrue(ok)
        self.assertTrue(seen, 'expected the pusher to run bash subprocesses')
        self.assertEqual(set(seen), {str(self.root / 'rel-logs')})
        cursor = json.loads(
            (self.root / 'rel-logs' / '.T-1-cursor-linear.json').read_text())
        self.assertEqual(cursor['seq'], 1)

    def test_relative_env_reaches_subprocesses_absolute(self):
        os.environ['FLEET_PIPELINE_LOG_DIR'] = 'rel-logs'
        ok, seen = self._drain_recording_envs()
        self.assertTrue(ok)
        self.assertTrue(seen)
        self.assertEqual(set(seen), {str(self.root / 'rel-logs')})

    def test_pipeline_log_dir_is_absolute_for_every_input(self):
        self.assertEqual(pusher._pipeline_log_dir('rel-logs'),
                         self.root / 'rel-logs')
        self.assertEqual(pusher._pipeline_log_dir(), self.root / 'logs')
        os.environ['FLEET_PIPELINE_LOG_DIR'] = 'x'
        self.assertEqual(pusher._pipeline_log_dir(), self.root / 'x')

    def test_supervisor_log_dir_accessors_are_absolute(self):
        from fleetd.supervisor import Supervisor
        (self.root / 'state').mkdir()
        sup = Supervisor(
            state_dir='state',
            pidfile=str(self.root / 'state' / 'test.pid'),
            port=_find_free_port(),
        )
        for accessor in (sup._board_pusher_log_dir, sup._otel_log_dir,
                         sup._observer_log_dir):
            self.assertEqual(accessor(), str(self.root / 'state'))
        os.environ['FLEET_PIPELINE_LOG_DIR'] = 'rel-logs'
        for accessor in (sup._board_pusher_log_dir, sup._otel_log_dir,
                         sup._observer_log_dir):
            self.assertEqual(accessor(), str(self.root / 'rel-logs'))


class DiscoverOutboxTicketsTest(unittest.TestCase):
    """The pusher discovers work by glob, not a registry (design.md
    Decision 4) — this is what makes a from-cold-start sweep total."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.ws = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def test_discovers_every_outbox_file_by_glob(self):
        _write_outbox(self.ws, 'T-1', [('gate-held', {})])
        _write_outbox(self.ws, 'T-2', [('gate-held', {})])
        (self.ws / 'not-an-outbox.log').write_text('irrelevant')
        tids = pusher._discover_outbox_tickets(self.ws)
        self.assertEqual(sorted(tids), ['T-1', 'T-2'])

    def test_empty_directory_discovers_nothing(self):
        self.assertEqual(pusher._discover_outbox_tickets(self.ws), [])


class BoardPusherEnableGateTest(unittest.TestCase):
    """FLEET_BOARD_PUSHER_ENABLE defaults on (fleet-controller 0.51.0,
    after board-cursor-first-drain's live check); only an explicit
    `false` turns it off. With the flag false, run_observe never invokes
    the pusher pass — proven at the actual run_observe call site, using
    the same stub-and-SystemExit pattern
    test_supervisor.py's HoldReconcilePassTest uses for the analogous
    hold-reconcile pass."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def _stubbed_supervisor(self, calls):
        from fleetd.supervisor import Supervisor
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            port=_find_free_port(),
            cycle_interval=0.05,
        )

        def record(name):
            def _fn(*args, **kwargs):
                calls.append(name)
                return None
            return _fn

        sup.scan_workers = record('scan_workers')
        sup.reconcile_orphaned_tickets = record('reconcile_orphaned_tickets')
        sup.run_detection_cycle = record('run_detection_cycle')
        sup._reap_children = record('_reap_children')
        sup._process_kill_requests = record('_process_kill_requests')
        sup._consume_queue = record('_consume_queue')
        sup._hold_reconcile_pass = record('_hold_reconcile_pass')
        sup._human_hold_intake_pass = record('_human_hold_intake_pass')

        def _board_pusher_pass():
            calls.append('_board_pusher_pass')
            raise SystemExit(0)

        sup._board_pusher_pass = _board_pusher_pass
        return sup

    def _flag_value(self, env_value):
        """The module-level flag as a fresh interpreter parses it, with
        FLEET_BOARD_PUSHER_ENABLE unset (None) or set to env_value."""
        env = {k: v for k, v in os.environ.items()
               if k != 'FLEET_BOARD_PUSHER_ENABLE'}
        if env_value is not None:
            env['FLEET_BOARD_PUSHER_ENABLE'] = env_value
        fleet_root = Path(__file__).resolve().parents[2]
        proc = subprocess.run(
            [sys.executable, '-c',
             'import fleetd.supervisor as s; '
             'print(s.FLEET_BOARD_PUSHER_ENABLE)'],
            cwd=str(fleet_root), env=env, capture_output=True, text=True,
            timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout.strip().splitlines()[-1]

    def test_default_is_on_and_only_false_disables(self):
        self.assertEqual(self._flag_value(None), 'True',
                         'FLEET_BOARD_PUSHER_ENABLE must default to true')
        self.assertEqual(self._flag_value('true'), 'True')
        self.assertEqual(self._flag_value('false'), 'False')

    def test_disabled_never_calls_board_pusher_pass(self):
        import fleetd.supervisor as sup_mod
        old = sup_mod.FLEET_BOARD_PUSHER_ENABLE
        sup_mod.FLEET_BOARD_PUSHER_ENABLE = False
        self.addCleanup(setattr, sup_mod, 'FLEET_BOARD_PUSHER_ENABLE', old)

        calls = []
        sup = self._stubbed_supervisor(calls)

        # The loop would otherwise run forever with nothing to raise
        # SystemExit — bound it via cycle_interval + a stop after one pass
        # by making _consume_queue itself raise once recorded, mirroring
        # HoldReconcilePassTest's own bound-the-loop trick applied to a
        # pass that (correctly) never fires here.
        call_count = {'n': 0}
        orig_consume = sup._consume_queue

        def _consume_queue_then_exit(*args, **kwargs):
            orig_consume(*args, **kwargs)
            call_count['n'] += 1
            if call_count['n'] >= 1:
                raise SystemExit(0)

        sup._consume_queue = _consume_queue_then_exit

        with self.assertRaises(SystemExit):
            sup.run_observe()

        self.assertNotIn('_board_pusher_pass', calls,
                         'run_observe must not call _board_pusher_pass '
                         'while FLEET_BOARD_PUSHER_ENABLE is false')

    def test_enabled_calls_board_pusher_pass(self):
        import fleetd.supervisor as sup_mod
        old = sup_mod.FLEET_BOARD_PUSHER_ENABLE
        sup_mod.FLEET_BOARD_PUSHER_ENABLE = True
        try:
            calls = []
            sup = self._stubbed_supervisor(calls)
            with self.assertRaises(SystemExit):
                sup.run_observe()
            self.assertIn('_board_pusher_pass', calls,
                          'run_observe must call _board_pusher_pass when '
                          'FLEET_BOARD_PUSHER_ENABLE is true')
        finally:
            sup_mod.FLEET_BOARD_PUSHER_ENABLE = old


def _find_free_port():
    """A port the OS gives. A fixed one gave every test run on the machine
    the same port (test_supervisor.py's start tests flaked on it). No health
    endpoint is waited for here, so there is no answer to check the owner
    of: a fleetd in this process binds the port itself."""
    import socket
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


if __name__ == '__main__':
    unittest.main()
