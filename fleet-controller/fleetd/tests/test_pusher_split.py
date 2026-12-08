"""
The board pusher with `FLEET_CONTROL_STATE_DIR` set (control-state-split,
slice 7).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_pusher_split.py -v

What is held here:

- the cursor and its lock are in the control directory, the outbox stays in
  the log directory;
- a cursor an earlier version left beside the outbox is the start point of a
  board with no control cursor (three events, the first already projected:
  exactly two are projected), in both orders of old and new code;
- the pusher's interval is 45 seconds by default in the split layout and
  `FLEET_BOARD_PUSHER_INTERVAL` wins in both layouts;
- an event a fleetd worker wrote is projected within one interval (a fake
  clock drives the loop's own "is due" test), and at once when fleetd
  records the worker's exit;
- the wait is not a failure: no attempt is counted and nothing is
  dead-lettered for an event that only waited;
- with the setting unset nothing of this happens.

The cursor and driver scripts are the real ones from ticket-auto-pipeline;
the driver is a test fixture driver that records every apply call, so an
event sent twice is seen twice.
"""

import json
import os
import socket
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_state as cs  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import pusher  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
PIPELINE_LIB = REPO / 'ticket-auto-pipeline' / 'lib'
FIXTURE_DRIVERS = PIPELINE_LIB / 'tests' / 'fixtures' / 'board-drivers'
# A fixture driver that records every apply call, so a replay shows as a
# repeated seq.
BOARD = 'apply-log'
THREE = [('gate-held', {'reason': 'a'}),
         ('gate-released', {'provenance': 'human'}),
         ('human-hold-requested', {'question': 'x'})]


def _free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0))
        return s.getsockname()[1]


class _Sandbox(unittest.TestCase):
    """Three directories and an environment; `split` sets the settings."""
    split = True

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        self.logs, self.ctl, self.xch = (
            self.root / 'logs', self.root / 'ctl', self.root / 'xch')
        self.logs.mkdir()
        env = {k: v for k, v in os.environ.items()
               if k not in (cs.CONTROL_SETTING, cs.EXCHANGE_SETTING,
                            cs.LOG_SETTING, 'FLEET_BOARD_PUSHER_INTERVAL',
                            'FLEET_BOARD_MAX_ATTEMPTS', 'FLEET_WORKER_PID',
                            'FLEET_GENERATION', 'REPOS_ROOT',
                            'STATE_ROOT_STRICT', 'APPLY_LOG_FAIL')}
        env['FLEET_BOARD_DRIVERS'] = BOARD
        env[cs.LOG_SETTING] = str(self.logs)
        if self.split:
            self.ctl.mkdir(mode=0o700)
            self.xch.mkdir(mode=0o700)
            env[cs.CONTROL_SETTING] = str(self.ctl)
            env[cs.EXCHANGE_SETTING] = str(self.xch)
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    # ── helpers ──────────────────────────────────────────────────────────

    def write_outbox(self, tid, events, origin=True):
        if origin:
            (self.logs / f'.{tid}-outbox-origin.json').write_text(json.dumps(
                {'tid': tid, 'origin_seq': 0, 'kind': 'new',
                 'created_at': '2026-01-05T00:00:00Z'}))
        with open(self.logs / f'{tid}-outbox.jsonl', 'w') as handle:
            for seq, (event, data) in enumerate(events, start=1):
                handle.write(json.dumps({
                    'seq': seq, 'tid': tid, 'ts': '2026-01-05T00:00:00Z',
                    'gen': 0, 'event': event, 'data': data,
                    'from_hint': None}) + '\n')

    def append_event(self, tid, seq, event='gate-held'):
        with open(self.logs / f'{tid}-outbox.jsonl', 'a') as handle:
            handle.write(json.dumps({
                'seq': seq, 'tid': tid, 'ts': '2026-01-05T00:00:00Z',
                'gen': 0, 'event': event, 'data': {},
                'from_hint': None}) + '\n')

    def write_cursor(self, directory, tid, seq, attempts=0):
        (Path(directory) / f'.{tid}-cursor-{BOARD}.json').write_text(
            json.dumps({'tid': tid, 'board_id': BOARD, 'seq': seq,
                        'attempts': attempts,
                        'updated_at': '2026-01-01T00:00:00Z'}))

    def cursor(self, directory, tid):
        path = Path(directory) / f'.{tid}-cursor-{BOARD}.json'
        return json.loads(path.read_text()) if path.is_file() else None

    def projected(self, tid):
        path = self.logs / f'{tid}-board-calls-{BOARD}.jsonl'
        if not path.is_file():
            return []
        return [json.loads(line)['seq']
                for line in path.read_text().splitlines() if line.strip()]

    def drain(self, tid, **kwargs):
        return pusher.drain_ticket(
            tid, log_dir=self.logs, lib_dir=PIPELINE_LIB, drivers=[BOARD],
            driver_dir_override=FIXTURE_DRIVERS, **kwargs)

    def cursor_files(self, directory):
        return sorted(p.name for p in Path(directory).glob('.*-cursor-*'))


class SplitCursorPlace(_Sandbox):

    def test_the_cursor_and_lock_are_in_the_control_directory(self):
        self.write_outbox('T-1', THREE)
        self.assertTrue(self.drain('T-1'))
        self.assertEqual(self.projected('T-1'), [1, 2, 3])
        self.assertEqual(self.cursor_files(self.ctl), [
            f'.T-1-cursor-{BOARD}.json', f'.T-1-cursor-{BOARD}.lock'])
        self.assertEqual(self.cursor_files(self.logs), [])
        self.assertEqual(self.cursor(self.ctl, 'T-1')['seq'], 3)

    def test_the_peek_and_the_lock_name_the_control_directory(self):
        self.write_cursor(self.ctl, 'T-2', 7)
        self.write_cursor(self.logs, 'T-2', 99)
        self.assertEqual(
            pusher._cursor_seq_fast(str(self.logs), 'T-2', BOARD), 7)
        lock = pusher._CursorLock(str(self.logs), 'T-2', BOARD)
        self.assertEqual(Path(lock._path),
                         self.ctl / f'.T-2-cursor-{BOARD}.lock')

    def test_a_caught_up_board_costs_no_process(self):
        self.write_outbox('T-3', THREE)
        self.assertTrue(self.drain('T-3'))
        with mock.patch.object(pusher.subprocess, 'run') as run:
            self.assertTrue(self.drain('T-3'))
        run.assert_not_called()

    def test_a_board_with_nothing_pending_gets_its_start_point_once(self):
        # An outbox from before projection (no origin sidecar): the start
        # is the tail, nothing is projected, and the control cursor is
        # written so the next pass takes the cheap skip.
        self.write_outbox('T-4', THREE, origin=False)
        self.assertTrue(self.drain('T-4'))
        self.assertEqual(self.projected('T-4'), [])
        self.assertEqual(self.cursor(self.ctl, 'T-4')['seq'], 3)
        with mock.patch.object(pusher.subprocess, 'run') as run:
            self.assertTrue(self.drain('T-4'))
        run.assert_not_called()


class LegacyCursor(_Sandbox):

    def test_legacy_first_then_the_pusher_projects_exactly_two(self):
        self.write_outbox('L-1', THREE)
        self.write_cursor(self.logs, 'L-1', 1)
        before = (self.logs / f'.L-1-cursor-{BOARD}.json').read_text()
        self.assertTrue(self.drain('L-1'))
        self.assertEqual(self.projected('L-1'), [2, 3])
        self.assertEqual(self.cursor(self.ctl, 'L-1')['seq'], 3)
        # The legacy file is left as it was.
        self.assertEqual(
            (self.logs / f'.L-1-cursor-{BOARD}.json').read_text(), before)

    def test_the_legacy_position_is_adopted_even_with_nothing_pending(self):
        # Never the origin (0, which would replay three events) and never
        # the tail of a later pass.
        self.write_outbox('L-2', THREE)
        self.write_cursor(self.logs, 'L-2', 3, attempts=2)
        self.assertTrue(self.drain('L-2'))
        self.assertEqual(self.projected('L-2'), [])
        self.assertEqual(self.cursor(self.ctl, 'L-2')['seq'], 3)
        self.assertEqual(self.cursor(self.ctl, 'L-2')['attempts'], 2)

    def test_pusher_first_then_a_legacy_cursor_is_never_read(self):
        # The other order: the control cursor exists, then a command
        # without the setting writes a cursor beside the outbox, behind
        # and then ahead of it.
        self.write_outbox('L-3', THREE[:2])
        self.assertTrue(self.drain('L-3'))
        self.assertEqual(self.projected('L-3'), [1, 2])
        self.write_cursor(self.logs, 'L-3', 0)
        self.assertTrue(self.drain('L-3'))
        self.assertEqual(self.cursor(self.ctl, 'L-3')['seq'], 2)
        self.append_event('L-3', 3)
        self.write_cursor(self.logs, 'L-3', 3)
        self.assertTrue(self.drain('L-3'))
        self.assertEqual(self.projected('L-3'), [1, 2, 3])
        self.assertEqual(self.cursor(self.ctl, 'L-3')['seq'], 3)

    def test_a_legacy_seq_above_the_tail_is_cut_once(self):
        self.write_outbox('L-4', THREE)
        self.write_cursor(self.logs, 'L-4', 10 ** 9)
        self.assertTrue(self.drain('L-4'))
        self.assertEqual(self.cursor(self.ctl, 'L-4')['seq'], 3)
        self.append_event('L-4', 4)
        self.assertTrue(self.drain('L-4'))
        self.assertEqual(self.projected('L-4'), [4])

    def test_a_refused_legacy_cursor_skips_the_board(self):
        self.write_outbox('L-5', THREE)
        target = self.root / 'elsewhere.json'
        target.write_text(json.dumps({'seq': 3}))
        (self.logs / f'.L-5-cursor-{BOARD}.json').symlink_to(target)
        self.assertFalse(self.drain('L-5'))
        self.assertEqual(self.projected('L-5'), [])
        self.assertIsNone(self.cursor(self.ctl, 'L-5'))
        self.assertEqual(json.loads(target.read_text()), {'seq': 3})


class UnsetLayout(_Sandbox):
    split = False

    def test_the_cursor_is_beside_the_outbox(self):
        self.write_outbox('U-1', THREE)
        self.assertTrue(self.drain('U-1'))
        self.assertEqual(self.cursor(self.logs, 'U-1')['seq'], 3)
        self.assertFalse(self.ctl.exists())

    def test_nothing_is_written_for_a_board_with_nothing_pending(self):
        # Today's behaviour, kept: the start point is not written.
        self.write_outbox('U-2', THREE, origin=False)
        self.assertTrue(self.drain('U-2'))
        self.assertIsNone(self.cursor(self.logs, 'U-2'))

    def test_adopt_is_never_called(self):
        self.write_outbox('U-3', THREE)
        with mock.patch.object(pusher, '_cursor_adopt') as adopt:
            self.assertTrue(self.drain('U-3'))
        adopt.assert_not_called()


class Interval(unittest.TestCase):

    def test_default_is_300_unset_and_45_split(self):
        self.assertEqual(sup_mod.board_pusher_interval({}), 300)
        self.assertEqual(
            sup_mod.board_pusher_interval({cs.CONTROL_SETTING: '/ctl'}), 45)

    def test_the_setting_wins_in_both_layouts(self):
        self.assertEqual(sup_mod.board_pusher_interval(
            {'FLEET_BOARD_PUSHER_INTERVAL': '120'}), 120)
        self.assertEqual(sup_mod.board_pusher_interval(
            {'FLEET_BOARD_PUSHER_INTERVAL': '120',
             cs.CONTROL_SETTING: '/ctl'}), 120)
        self.assertEqual(sup_mod.board_pusher_interval(
            {'FLEET_BOARD_PUSHER_INTERVAL': '600',
             cs.CONTROL_SETTING: '/ctl'}), 600)

    def test_a_value_that_is_no_number_is_the_default(self):
        self.assertEqual(sup_mod.board_pusher_interval(
            {'FLEET_BOARD_PUSHER_INTERVAL': 'soon'}), 300)
        self.assertEqual(sup_mod.board_pusher_interval(
            {'FLEET_BOARD_PUSHER_INTERVAL': 'soon',
             cs.CONTROL_SETTING: '/ctl'}), 45)

    def test_the_loop_asks_the_function(self):
        source = Path(sup_mod.__file__).read_text()
        self.assertIn('interval=board_pusher_interval())', source)
        self.assertNotIn('interval=FLEET_BOARD_PUSHER_INTERVAL)', source)


class _Loop:
    """The pusher part of `run_observe`, with a clock the test owns: every
    `cycle` seconds the loop asks `gate_hold.is_due` with the supervisor's
    own interval and runs a real pusher pass when it is due."""

    def __init__(self, case, cycle=5):
        self.case = case
        self.cycle = cycle
        self.now = 1_000_000.0
        self.last_run = None
        self.passes = []

    def tick(self):
        self.now += self.cycle
        if gate_hold.is_due(self.last_run, now=self.now,
                            interval=sup_mod.board_pusher_interval()):
            pusher.pusher_pass(
                log_dir=self.case.logs, lib_dir=PIPELINE_LIB,
                drivers=[BOARD], driver_dir_override=FIXTURE_DRIVERS)
            self.last_run = self.now
            self.passes.append(self.now)

    def run_until(self, predicate, limit):
        start = self.now
        while not predicate() and self.now - start < limit:
            self.tick()
        return self.now - start


class BoundedLag(_Sandbox):

    def test_a_workers_event_is_projected_within_one_interval(self):
        self.write_outbox('B-1', THREE[:1])
        loop = _Loop(self)
        loop.tick()                         # the first pass: seq 1
        self.assertEqual(self.projected('B-1'), [1])
        # The worst case: the event lands right after a pass.
        self.append_event('B-1', 2)
        waited = loop.run_until(lambda: self.projected('B-1') == [1, 2], 600)
        self.assertEqual(self.projected('B-1'), [1, 2])
        self.assertLessEqual(waited, 45 + loop.cycle)
        self.assertGreaterEqual(waited, 45)
        # The wait was not a failure: no attempt counted, no dead letter.
        self.assertEqual(self.cursor(self.ctl, 'B-1')['attempts'], 0)
        self.assertFalse((self.logs / 'B-1-pipeline.log').exists())

    def test_the_given_interval_is_the_bound(self):
        os.environ['FLEET_BOARD_PUSHER_INTERVAL'] = '120'
        self.write_outbox('B-2', THREE[:1])
        loop = _Loop(self)
        loop.tick()
        self.append_event('B-2', 2)
        waited = loop.run_until(lambda: self.projected('B-2') == [1, 2], 900)
        self.assertGreaterEqual(waited, 120)
        self.assertLessEqual(waited, 120 + loop.cycle)

    def test_many_waiting_passes_count_no_attempt(self):
        # Ten passes over an outbox that grows between them, with a low
        # attempt cap: the cap counts driver failures, not waits.
        os.environ['FLEET_BOARD_MAX_ATTEMPTS'] = '2'
        self.write_outbox('B-3', THREE[:1])
        loop = _Loop(self)
        for seq in range(2, 12):
            loop.run_until(lambda: False, 45)
            self.append_event('B-3', seq)
        loop.run_until(lambda: False, 50)
        self.assertEqual(self.projected('B-3'), list(range(1, 12)))
        self.assertEqual(self.cursor(self.ctl, 'B-3')['attempts'], 0)
        self.assertFalse((self.logs / 'B-3-pipeline.log').exists())


class BoundedLagUnset(_Sandbox):
    split = False

    def test_the_interval_is_300_as_before(self):
        self.write_outbox('B-4', THREE[:1])
        loop = _Loop(self)
        loop.tick()
        self.append_event('B-4', 2)
        waited = loop.run_until(lambda: self.projected('B-4') == [1, 2], 900)
        self.assertGreaterEqual(waited, 300)
        self.assertLessEqual(waited, 300 + loop.cycle)


class _WithSupervisor(_Sandbox):

    def setUp(self):
        super().setUp()
        state = self.ctl if self.split else self.root / 'state'
        state.mkdir(exist_ok=True)
        self.sup = sup_mod.Supervisor(
            state_dir=str(state), pidfile=str(self.root / 'test.pid'),
            port=_free_port(), cycle_interval=0.05)
        real = pusher._driver_script
        patcher = mock.patch.object(
            pusher, '_driver_script',
            lambda name, lib_dir=None, driver_dir_override=None: real(
                name, lib_dir=PIPELINE_LIB,
                driver_dir_override=str(FIXTURE_DRIVERS)))
        patcher.start()
        self.addCleanup(patcher.stop)
        patcher = mock.patch.object(pusher, '_board_cursor_script',
                                    lambda lib_dir=None: (
                                        PIPELINE_LIB / 'board-cursor.sh'))
        patcher.start()
        self.addCleanup(patcher.stop)


class ExitPass(_WithSupervisor):

    def test_a_reaped_workers_events_are_projected_at_once(self):
        self.write_outbox('X-1', THREE)
        self.write_outbox('X-2', THREE[:1])
        self.sup._board_exit_pending.add('X-1')
        self.sup._board_pusher_exit_pass()
        # No interval passed, no periodic pass ran.
        self.assertIsNone(self.sup._board_pusher_last_run)
        self.assertEqual(self.projected('X-1'), [1, 2, 3])
        self.assertEqual(self.cursor(self.ctl, 'X-1')['seq'], 3)
        # Only the ticket whose worker exited.
        self.assertEqual(self.projected('X-2'), [])
        self.assertEqual(self.sup._board_exit_pending, set())

    def test_the_reap_path_calls_it_with_no_lock_held(self):
        seen = []

        def fake_reap_locked():
            self.sup._board_exit_pending.add('X-3')
            return []

        def fake_drain(tid, **kwargs):
            seen.append((tid, self.sup._state_lock._is_owned()))
            return True

        with mock.patch.object(self.sup, '_reap_children_locked',
                               fake_reap_locked), \
                mock.patch.object(self.sup, '_drain_offlock'), \
                mock.patch.object(pusher, 'drain_ticket', fake_drain):
            self.sup._reap_children()
        self.assertEqual(seen, [('X-3', False)])

    def test_the_reap_and_the_kill_record_name_the_ticket(self):
        source = Path(sup_mod.__file__).read_text()
        reap = source.split('def _reap_children_locked(self):')[1].split(
            '\n    def ')[0]
        self.assertIn('self._board_exit_note(tid)', reap)
        self.assertEqual(source.count('self._board_exit_note(tid)'), 2)
        # The one add and the one swap, both under the set's own lock.
        self.assertEqual(source.count('self._board_exit_pending.add('), 1)
        self.assertEqual(source.count('self._board_exit_pending.clear()'), 1)

    def test_an_add_during_the_pass_is_kept_for_the_next_one(self):
        seen = []

        def drain(tid, **kwargs):
            seen.append(tid)
            if tid == 'X-8':
                self.sup._board_exit_note('X-9')   # another exit, mid-pass
            return True

        self.sup._board_exit_note('X-8')
        with mock.patch.object(pusher, 'drain_ticket', drain):
            self.sup._board_pusher_exit_pass()
            self.assertEqual(self.sup._board_exit_pending, {'X-9'})
            self.sup._board_pusher_exit_pass()
        self.assertEqual(seen, ['X-8', 'X-9'])
        self.assertEqual(self.sup._board_exit_pending, set())

    def test_adds_from_many_threads_are_all_there(self):
        import threading
        threads = [threading.Thread(
            target=lambda n=n: [self.sup._board_exit_note(f'T-{n}-{i}')
                                for i in range(200)]) for n in range(8)]
        got = set()
        with mock.patch.object(pusher, 'drain_ticket',
                               lambda tid, **kw: got.add(tid) or True):
            for thread in threads:
                thread.start()
            while any(t.is_alive() for t in threads):
                self.sup._board_pusher_exit_pass(budget=60)
            for thread in threads:
                thread.join()
            self.sup._board_pusher_exit_pass(budget=60)
        self.assertEqual(len(got), 1600)

    def test_the_pass_runs_after_reconcile_and_restarts(self):
        order = []
        with mock.patch.object(self.sup, '_reap_children_locked',
                               lambda: ['X-10']), \
                mock.patch.object(self.sup, '_drain_offlock',
                                  lambda: order.append('offlock')), \
                mock.patch.object(sup_mod, '_notify_worker_event',
                                  lambda *a, **k: order.append('notify')), \
                mock.patch.object(self.sup, 'reconcile_orphaned_tickets',
                                  lambda **k: order.append('reconcile')), \
                mock.patch.object(sup_mod, '_update_exit_record_action',
                                  lambda *a, **k: order.append('record')), \
                mock.patch.object(self.sup, '_board_pusher_exit_pass',
                                  lambda: order.append('exit-pass')):
            self.sup._reap_children()
        self.assertEqual(order, ['offlock', 'notify', 'reconcile', 'record',
                                 'exit-pass'])

    def test_the_budget_stops_the_pass_and_says_how_many_are_left(self):
        import contextlib
        import io
        clock = {'now': 100.0}
        calls = []

        def slow(tid, **kwargs):
            calls.append((tid, kwargs.get('deadline')))
            clock['now'] += 6.0
            return True

        for tid in ('X-11', 'X-12', 'X-13', 'X-14'):
            self.sup._board_exit_note(tid)
        err = io.StringIO()
        with mock.patch.object(sup_mod.time, 'monotonic',
                               lambda: clock['now']), \
                mock.patch.object(pusher, 'drain_ticket', slow), \
                contextlib.redirect_stderr(err):
            self.sup._board_pusher_exit_pass()
        # Budget 10 s: the third ticket is not started (12 s used).
        self.assertEqual([tid for tid, _ in calls], ['X-11', 'X-12'])
        self.assertEqual({deadline for _, deadline in calls}, {110.0})
        self.assertIn('2 ticket(s) left for the periodic pass',
                      err.getvalue())
        self.assertEqual(self.sup._board_exit_pending, set())
        self.assertEqual(sup_mod.BOARD_EXIT_PASS_BUDGET_SECS, 10)

    def test_a_missing_pusher_is_one_loud_line(self):
        import contextlib
        import io
        self.sup._board_exit_note('X-15')
        err = io.StringIO()
        with mock.patch.object(sup_mod, '_pusher_mod', None), \
                contextlib.redirect_stderr(err):
            self.sup._board_pusher_exit_pass()
            self.assertTrue(self.sup._report_projection_unavailable())
        self.assertEqual(err.getvalue().count('PROJECTION_UNAVAILABLE'), 1)
        self.assertIn('pusher', err.getvalue())
        self.assertNotIn(str(self.ctl), err.getvalue())

    def test_a_failing_pass_does_not_stop_the_reap_path(self):
        self.sup._board_exit_pending.update({'X-4', 'X-5'})
        calls = []

        def boom(tid, **kwargs):
            calls.append(tid)
            raise RuntimeError('driver down')

        with mock.patch.object(pusher, 'drain_ticket', boom):
            self.sup._board_pusher_exit_pass()
        self.assertEqual(calls, ['X-4', 'X-5'])
        self.assertEqual(self.sup._board_exit_pending, set())

    def test_nothing_runs_during_shutdown(self):
        self.sup._board_exit_pending.add('X-6')
        self.sup._shutdown_event.set()
        with mock.patch.object(pusher, 'drain_ticket') as drain:
            self.sup._board_pusher_exit_pass()
        drain.assert_not_called()


class ExitPassUnset(_WithSupervisor):
    split = False

    def test_a_missing_module_says_nothing_in_todays_layout(self):
        import contextlib
        import io
        err = io.StringIO()
        with mock.patch.object(sup_mod, '_pusher_mod', None), \
                mock.patch.object(sup_mod, '_gate_hold_mod', None), \
                contextlib.redirect_stderr(err):
            self.assertFalse(self.sup._report_projection_unavailable())
        self.assertEqual(err.getvalue(), '')

    def test_no_exit_pass_in_todays_layout(self):
        self.write_outbox('X-7', THREE)
        self.sup._board_exit_pending.add('X-7')
        with mock.patch.object(pusher, 'drain_ticket') as drain:
            self.sup._board_pusher_exit_pass()
        drain.assert_not_called()
        self.assertEqual(self.sup._board_exit_pending, set())
        self.assertEqual(self.projected('X-7'), [])


class DeadlineInDrain(_Sandbox):

    def test_no_driver_call_starts_after_the_deadline(self):
        self.write_outbox('D-1', THREE)
        self.assertFalse(self.drain('D-1', deadline=0.0))
        self.assertEqual(self.projected('D-1'), [])
        self.assertTrue(self.drain('D-1'))
        self.assertEqual(self.projected('D-1'), [1, 2, 3])


class AttemptsPerWindow(_Sandbox):
    """S2: in the split layout at most one attempt is counted per 300
    seconds for a (ticket, board), so the 45 second interval and the exit
    pass do not shorten the outage that is tolerated."""

    def setUp(self):
        super().setUp()
        os.environ['APPLY_LOG_FAIL'] = '1'
        self.notices = []
        patcher = mock.patch.object(
            pusher, '_notify_stalled',
            lambda *args, **kwargs: self.notices.append(args))
        patcher.start()
        self.addCleanup(patcher.stop)

    def age_last_attempt(self, tid, seconds):
        path = self.ctl / f'.{tid}-cursor-{BOARD}.json'
        data = json.loads(path.read_text())
        data['failed_at'] -= seconds
        path.write_text(json.dumps(data))

    def dead_lettered(self, tid):
        log = self.logs / f'{tid}-pipeline.log'
        return log.is_file() and 'board-dead-letter' in log.read_text()

    def test_27_failed_passes_in_20_minutes_are_not_a_dead_letter(self):
        # 45 s apart for 20 minutes: 27 passes. Counted attempts: one per
        # 300 s, so four, below the cap of five.
        self.write_outbox('A-1', THREE[:1])
        for index in range(27):
            self.assertFalse(self.drain('A-1'))
            self.age_last_attempt('A-1', 45)
        self.assertEqual(len(self.projected('A-1')), 27)
        self.assertEqual(self.cursor(self.ctl, 'A-1')['attempts'], 4)
        self.assertFalse(self.dead_lettered('A-1'))
        self.assertEqual(self.notices, [])

    def test_the_fifth_window_is_the_dead_letter_as_at_300_seconds(self):
        self.write_outbox('A-2', THREE[:1])
        for index in range(4):
            self.assertFalse(self.drain('A-2'))
            self.age_last_attempt('A-2', 300)
        self.assertFalse(self.dead_lettered('A-2'))
        self.drain('A-2')                    # the fifth counted attempt
        self.assertTrue(self.dead_lettered('A-2'))
        self.assertEqual(len(self.notices), 1)
        self.assertEqual(self.cursor(self.ctl, 'A-2')['seq'], 1)

    def test_a_success_resets_the_count_and_the_stamp(self):
        self.write_outbox('A-3', THREE[:1])
        self.assertFalse(self.drain('A-3'))
        os.environ.pop('APPLY_LOG_FAIL')
        self.assertTrue(self.drain('A-3'))
        cursor = self.cursor(self.ctl, 'A-3')
        self.assertEqual(cursor['attempts'], 0)
        self.assertNotIn('failed_at', cursor)


class AttemptsUnset(_Sandbox):
    split = False

    def test_every_failed_pass_counts_as_before(self):
        os.environ['APPLY_LOG_FAIL'] = '1'
        self.write_outbox('A-4', THREE[:1])
        with mock.patch.object(pusher, '_notify_stalled', lambda *a, **k: 0):
            for index in range(4):
                self.assertFalse(self.drain('A-4'))
            cursor = self.cursor(self.logs, 'A-4')
            self.assertEqual(cursor['attempts'], 4)
            self.assertNotIn('failed_at', cursor)
            self.drain('A-4')
        self.assertIn('board-dead-letter',
                      (self.logs / 'A-4-pipeline.log').read_text())


class ProjectionMarker(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        self.repos = self.root / 'repos'
        self.repos.mkdir()
        self.marker = self.repos / '.ticket-auto' / 'projection-by-fleetd'
        self.split_env = {'REPOS_ROOT': str(self.repos),
                          cs.CONTROL_SETTING: str(self.root / 'ctl')}
        self.unset_env = {'REPOS_ROOT': str(self.repos)}

    def test_written_in_the_split_layout_and_names_no_path(self):
        self.assertEqual(cs.sync_projection_marker(self.split_env), 'written')
        text = self.marker.read_text()
        self.assertEqual(text, cs.PROJECTION_MARKER_TEXT)
        self.assertNotIn('/', text)
        self.assertEqual(cs.sync_projection_marker(self.split_env), 'written')

    def test_removed_when_the_setting_is_unset(self):
        cs.sync_projection_marker(self.split_env)
        self.assertEqual(cs.sync_projection_marker(self.unset_env), 'removed')
        self.assertFalse(self.marker.exists())
        self.assertEqual(cs.sync_projection_marker(self.unset_env), 'absent')

    def test_unset_and_never_set_touches_nothing(self):
        self.assertEqual(cs.sync_projection_marker(self.unset_env), 'absent')
        self.assertEqual(list(self.repos.iterdir()), [])

    def test_no_repos_root_writes_nothing(self):
        with mock.patch.object(cs, 'repos_root', lambda *a, **k: None):
            self.assertEqual(cs.sync_projection_marker(
                {cs.CONTROL_SETTING: '/ctl'}), 'no-root')

    def test_a_link_at_the_name_is_replaced_not_followed(self):
        target = self.root / 'elsewhere'
        target.write_text('keep')
        self.marker.parent.mkdir()
        self.marker.symlink_to(target)
        self.assertEqual(cs.sync_projection_marker(self.split_env), 'written')
        self.assertFalse(self.marker.is_symlink())
        self.assertEqual(target.read_text(), 'keep')
        # Removal takes the name away, never what a link names.
        self.marker.unlink()
        self.marker.symlink_to(target)
        self.assertEqual(cs.sync_projection_marker(self.unset_env), 'removed')
        self.assertEqual(target.read_text(), 'keep')

    def test_the_name_is_the_one_the_drain_reads(self):
        drain = (REPO / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
                 / 'outbox-drain.sh').read_text()
        self.assertIn(f'.ticket-auto/{cs.PROJECTION_MARKER}', drain)

    def test_fleetd_syncs_it_at_start(self):
        source = Path(sup_mod.__file__).read_text()
        body = source.split('def run_observe(self')[1].split('\n    def ')[0]
        self.assertIn('self.ensure_projection_marker()', body)
        self.assertIn('self._report_projection_unavailable()', body)


class ProjectionUnavailableRefusal(unittest.TestCase):

    def test_named_when_a_module_cannot_be_loaded(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = {cs.CONTROL_SETTING: f'{tmp}/ctl',
                   cs.EXCHANGE_SETTING: f'{tmp}/xch',
                   cs.LOG_SETTING: f'{tmp}/logs'}
            found = cs.refusals(f'{tmp}/old', env, requires=lambda: {},
                                modules_missing=['pusher'])
            codes = [r.code for r in found]
            self.assertIn('PROJECTION_UNAVAILABLE', codes)
            message = [r for r in found
                       if r.code == 'PROJECTION_UNAVAILABLE'][0].message
            self.assertIn('pusher', message)
            self.assertNotIn(tmp, message)
            found = cs.refusals(f'{tmp}/old', env, requires=lambda: {},
                                modules_missing=[])
            self.assertNotIn('PROJECTION_UNAVAILABLE',
                             [r.code for r in found])

    def test_both_modules_load_here(self):
        self.assertEqual(cs.projection_modules_missing(), [])

    def test_unset_is_never_refused(self):
        self.assertEqual(cs.refusals('/x', {}, modules_missing=['pusher']),
                         [])


if __name__ == '__main__':
    sys.exit(unittest.main())
