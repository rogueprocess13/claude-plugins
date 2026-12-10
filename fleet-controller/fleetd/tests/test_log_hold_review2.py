"""The LOG_UNREADABLE hold: the cases the second review asked for
(control-trust-audit, slice S6).

Run: python3 -m pytest fleet-controller/fleetd/tests/test_log_hold_review2.py -v

  Stranded  a hold that clears with no stored job still takes the ticket
            up: a worker that exited while fleetd was down, a fleetd that
            stopped between the exit record and the job file, an action
            that raised.
  Replay    the exit-127 and circuit-breaker branches, the generation in
            the record, a live worker, a put-off ticket probed each pass.
  State     the state file is untrusted input and is read without a wait.
  Overseer  the report reads the state file and a pipeline log without a
            wait, shows the alert only for fleetd's own pid, and reads a
            regular file as before.
"""
import contextlib
import io
import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import log_hold  # noqa: E402
from fleetd import supervisor as sup  # noqa: E402
from fleetd import worker_file  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import test_log_hold_review as review  # noqa: E402
from fleetd.tests import test_log_reads as base  # noqa: E402

TID = base.TID


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Fleet(review._Fleet):

    def write_record(self, generation, action, code=1, etype='exit',
                     tid=TID, **more):
        record = {'tid': tid, 'generation': generation, 'exit_code': code,
                  'exit_type': etype, 'action': action}
        record.update(more)
        (self.state / f'{tid}-gen{generation}-exit.json').write_text(
            json.dumps(record))

    def started(self, generation, tid=TID):
        """What `scan_registry` leaves of a worker that is gone."""
        (self.state / f'{tid}-last-generation').write_text(
            json.dumps({'generation': generation}))

    def fix(self, text=base.RUNNING_LOG, tid=TID):
        path = self.log(tid)
        if path.is_symlink() or path.exists():
            path.unlink()
        path.write_text(text)


# ── Stranded ────────────────────────────────────────────────────────────────

class AClearedHoldWithNoStoredJob(_Fleet):

    def test_a_worker_that_exited_while_fleetd_was_down(self):
        # Generation 2 was started and has no exit record; its log cannot
        # be read at start, so the start-up reconcile left it alone.
        self.write_record(1, 'reconcile-attempted')
        self.started(2)
        base._plant(self.log(TID), 'fifo')
        self.restart()
        self.assertEqual(self.sup._log_hold_redrive, {})
        self.cycle()
        self.cycle()
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})
        self.assertEqual(self.reconciled, [])
        self.fix()
        self.cycle()
        self.assertEqual(self.held(), {})
        self.assertEqual(self.reconciled, [[TID]])
        # No exit was recorded, so there is no exit to tell about.
        self.assertEqual(self.events, [])
        self.cycle()
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])

    def test_the_first_pass_holds_only_tickets_fleetd_knows(self):
        base._plant(self.log('ZZZ-9'), 'fifo')
        self.restart()
        self.cycle()
        self.assertEqual(self.held(), {})
        self.assertEqual(self.notices, [])

    def test_fleetd_stopped_between_the_exit_record_and_the_job_file(self):
        self.run_then_plant('fifo')
        self.assertEqual(self.record()['action'],
                         'held: LOG_UNREADABLE (not-regular)')
        self.deferred_file().unlink()
        self.restart()
        self.assertEqual(self.sup._log_hold_redrive, {})
        self.cycle()
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})
        self.fix()
        self.cycle()
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.record()['action'], 'reconcile-attempted')
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])

    def test_a_derived_replay_never_advances_a_phase(self):
        advanced = []
        self.write_record(1, 'held: LOG_UNREADABLE (link)')
        self.started(1)
        base._plant(self.log(TID), 'fifo')
        self.restart()
        self.cycle()
        self.fix()
        with mock.patch.object(sup, 'FLEET_PHASE_DISPATCH_ENABLE', True), \
                mock.patch.object(
                    sup.Supervisor, '_advance_phase_dispatch_locked',
                    lambda this, *a: advanced.append(a)):
            self.cycle()
        self.assertEqual(advanced, [])
        self.assertEqual(self.reconciled, [[TID]])

    def _held_then_fixed(self, text=base.RUNNING_LOG):
        base._plant(self.log(TID), 'fifo')
        self.restart()
        self.cycle()
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})
        self.fix(text)

    def test_an_exit_taken_up_before_the_hold_is_not_taken_up_again(self):
        for action in ('reconcile-attempted', 'terminal',
                       'skipped: exec-failure',
                       'skipped: circuit-breaker (x)', 'reconcile-pending'):
            with self.subTest(action=action):
                self.write_record(1, action)
                self.started(1)
                self._held_then_fixed()
                self.cycle()
                self.assertEqual(self.held(), {})
                self.assertEqual(self.reconciled, [])
                self.assertEqual(self.events, [])

    def test_a_fleet_kill_is_not_replayed(self):
        self.write_record(1, 'held: LOG_UNREADABLE (link)',
                          killed_by_fleet=True)
        self.started(1)
        self._held_then_fixed()
        self.cycle()
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])

    def test_a_queued_ticket_is_left_to_the_queue(self):
        self.write_record(1, 'held: LOG_UNREADABLE (link)')
        self.started(2)
        self._held_then_fixed()
        self.queue(TID)
        with mock.patch.object(self.sup, '_consume_queue',
                               lambda **k: set()):
            self.cycle()
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])

    def test_a_queued_ticket_with_a_held_exit_gets_no_second_notice(self):
        self.write_record(1, 'held: LOG_UNREADABLE (link)')
        self.started(1)
        self._held_then_fixed()
        self.queue(TID)
        with mock.patch.object(self.sup, '_consume_queue',
                               lambda **k: set()):
            self.cycle()
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])

    def test_a_held_exit_over_a_terminal_log_is_recorded_terminal(self):
        self.write_record(1, 'held: LOG_UNREADABLE (link)')
        self.started(1)
        self._held_then_fixed(base.TERMINAL_LOG)
        self.cycle()
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])
        record = json.loads(
            (self.state / f'{TID}-gen1-exit.json').read_text())
        self.assertEqual(record['action'], 'terminal')
        self.assertIs(record['terminal'], True)

    def test_a_log_that_reads_terminal_is_left(self):
        self.write_record(1, 'held: LOG_UNREADABLE (link)')
        self.started(2)
        self._held_then_fixed(base.TERMINAL_LOG)
        self.cycle()
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])

    def test_a_ticket_fleetd_never_started_is_left(self):
        # Known by its run record's name only; no generation, no exit.
        (self.state / f'{TID}-post-dispatch.json').write_text('{}')
        self._held_then_fixed()
        self.cycle()
        self.assertEqual(self.reconciled, [])

    def test_a_live_worker_is_left_to_its_own_reap(self):
        self.write_record(1, 'held: LOG_UNREADABLE (link)')
        self.started(2)
        self.fix()
        self.sup._children.add(TID, os.getpid(), generation=2)
        try:
            with self.sup._state_lock:
                self.sup._log_hold_redrive[TID] = ('reconcile',)
            with contextlib.redirect_stdout(self.out), \
                    contextlib.redirect_stderr(self.out):
                self.sup._log_hold_resume(TID)
        finally:
            self.sup._children.remove(TID)
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])
        self.assertEqual(self.sup._log_hold_redrive, {})


class AnActionThatRaises(_Fleet):

    def _raising(self, times):
        real = self.sup._replay_held_reap_locked
        calls = []

        def replay(*a, **k):
            calls.append(a[0])
            if len(calls) <= times:
                raise RuntimeError('boom /secret/path')
            return real(*a, **k)
        return calls, mock.patch.object(
            self.sup, '_replay_held_reap_locked', replay)

    def test_the_job_is_kept_and_done_at_a_later_pass(self):
        self.run_then_plant('fifo')
        self.fix()
        calls, patch = self._raising(2)
        with patch:
            self.cycle()
            self.assertEqual(self.reconciled, [])
            self.assertIn(TID, self.sup._log_hold_redrive)
            self.assertTrue(self.deferred_file().is_file())
            self.cycle()
            self.assertEqual(self.reconciled, [])
            self.cycle()
        self.assertEqual(len(calls), 3)
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])
        self.assertEqual(self.sup._log_hold_redrive, {})
        self.assertFalse(self.deferred_file().exists())
        text = self.out.getvalue()
        self.assertIn('failed (RuntimeError)', text)
        self.assertNotIn('secret', text)
        with patch:
            self.cycle()
        self.assertEqual(self.reconciled, [[TID]])

    def test_the_tries_are_bounded(self):
        self.run_then_plant('fifo')
        self.fix()
        calls, patch = self._raising(99)
        with patch:
            for _ in range(8):
                self.cycle()
        # Three quick tries, then the slow cadence: no try per cycle. The
        # job is kept (test_log_hold_replay.py has the rest).
        self.assertEqual(len(calls), log_hold.REDRIVE_TRIES)
        self.assertIn(TID, self.sup._log_hold_redrive)
        self.assertTrue(self.deferred_file().is_file())
        self.assertEqual(self.reconciled, [])
        self.assertIn('given up for now', self.out.getvalue())

    def test_a_failing_reconcile_is_tried_again(self):
        self.run_then_plant('fifo')
        self.fix()
        calls = []

        def reconcile(scope_tids=None):
            calls.append(list(scope_tids or []))
            if len(calls) == 1:
                raise OSError('x')
        with mock.patch.object(self.sup, 'reconcile_orphaned_tickets',
                               reconcile):
            self.cycle()
            self.assertIn(TID, self.sup._log_hold_redrive)
            self.cycle()
        self.assertEqual(calls, [[TID], [TID]])
        self.assertEqual(self.sup._log_hold_redrive, {})

    def test_a_restart_does_not_repeat_a_reap_the_record_says_was_done(self):
        self.run_then_plant('fifo')
        saved = self.deferred_file().read_text()
        self.fix()
        self.cycle()
        self.assertEqual(self.record()['action'], 'reconcile-attempted')
        # fleetd stopped after the action and before the file was written.
        self.deferred_file().write_text(saved)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.restart()
        self.assertEqual(self.sup._log_hold_redrive, {})
        self.assertIn('(done)', err.getvalue())
        self.cycle()
        # The one reconcile from before the restart, and no second one.
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])


# ── Replay ──────────────────────────────────────────────────────────────────

class ReplayBranches(review.AForgedDeferredFileRunsNothing):

    def action(self):
        return json.loads(
            (self.state / f'{TID}-gen1-exit.json').read_text())['action']

    def test_an_exec_failure_is_skipped(self):
        self.exit_record(TID, 1, code=127)
        self.forge({TID: dict(self.REAP, exit_code=127)})
        loaded, _err = self.after_restart()
        self.assertEqual(loaded, {TID: ('replay', 1, 127, 'exit')})
        self.assertEqual(self.action(), 'skipped: exec-failure')
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])

    def test_a_signal_with_code_127_is_not_an_exec_failure(self):
        self.exit_record(TID, 1, code=127, etype='signal')
        self.forge({TID: dict(self.REAP, exit_code=127, exit_type='signal')})
        self.after_restart()
        self.assertEqual(self.reconciled, [[TID]])

    def test_a_tripped_circuit_breaker_is_skipped(self):
        self.exit_record(TID, 1)
        self.forge({TID: dict(self.REAP)})
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.restart()
        self.sup._circuit_breaker_tripped = True
        self.sup._circuit_breaker_reason = 'three fast failures'
        self.log(TID).write_text(base.RUNNING_LOG)
        self.cycle()
        self.assertEqual(
            self.action(), 'skipped: circuit-breaker (three fast failures)')
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])

    def test_the_generation_inside_the_record_is_compared(self):
        # The record's file name says generation 1; what it holds says 2.
        (self.state / f'{TID}-gen1-exit.json').write_text(json.dumps(
            {'tid': TID, 'generation': 2, 'exit_code': 1,
             'exit_type': 'exit', 'action': 'held'}))
        self.forge({TID: dict(self.REAP)})
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('(generation)', err)

    def test_the_ticket_inside_the_record_is_compared(self):
        (self.state / f'{TID}-gen1-exit.json').write_text(json.dumps(
            {'tid': 'OTHER-1', 'generation': 1, 'exit_code': 1,
             'exit_type': 'exit', 'action': 'held'}))
        self.forge({TID: dict(self.REAP)})
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('(generation)', err)


class APutOffTicketIsProbedEachPass(_Fleet):

    def test_a_job_whose_log_cannot_be_read_again_is_not_run(self):
        self.log(TID).write_text(base.RUNNING_LOG)
        self.cycle()                      # the first pass, with its sweep
        with self.sup._state_lock:
            self.sup._log_hold_redrive[TID] = ('reconcile',)
        # No worker, no queue entry, no hold yet, and no reader has seen
        # the file: only the job names the ticket.
        base._plant(self.log(TID), 'fifo')
        self.cycle()
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})
        self.assertEqual(self.reconciled, [])
        self.assertIn(TID, self.sup._log_hold_redrive)
        self.fix()
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])


# ── State file ──────────────────────────────────────────────────────────────

class TheStateFileIsUntrustedInput(base._Tmp):

    def holds(self, split=False, now=1000.0):
        with mock.patch.object(log_hold.control_state, 'split',
                               lambda environ=None: split):
            return log_hold.LogHolds(
                self.dir, lambda tid: [self.dir / f'{tid}-pipeline.log'],
                lambda: self.dir, now=lambda: now)

    def state(self):
        return self.dir / log_hold.STATE_FILE

    def due(self, holds, tid=TID, reason='not-regular'):
        return holds._notice_due(tid, reason)

    def test_a_fifo_at_the_name_does_not_block_the_start(self):
        os.mkfifo(self.state())
        with base._Alarm(20):
            holds = self.holds(split=True)
        self.assertEqual(holds.state_file_refused(), worker_file.NOT_REGULAR)
        self.assertTrue(self.due(holds))

    def test_a_link_is_not_followed(self):
        target = self.dir / 'elsewhere.json'
        target.write_text(json.dumps(
            {'noticed': {f'{TID}|not-regular': 999.0}}))
        self.state().symlink_to(target)
        holds = self.holds(split=True)
        self.assertEqual(holds.state_file_refused(), worker_file.LINK)
        self.assertTrue(self.due(holds))
        # The save replaces the link and leaves its target alone.
        before = target.read_text()
        path = self.dir / f'{TID}-pipeline.log'
        os.mkfifo(path)
        base._quiet(lambda: holds.check(TID))
        self.assertTrue(holds.save())
        self.assertFalse(self.state().is_symlink())
        self.assertEqual(target.read_text(), before)
        self.assertEqual(
            json.loads(self.state().read_text())['held'][0]['tid'], TID)

    def test_an_oversize_file_is_not_used(self):
        self.state().write_text(json.dumps(
            {'noticed': {f'{TID}|not-regular': 999.0},
             'pad': 'x' * (log_hold.STATE_LIMIT + 1)}))
        holds = self.holds(split=True)
        self.assertEqual(holds.state_file_refused(), worker_file.OVERSIZE)
        self.assertTrue(self.due(holds))

    def test_a_planted_entry_keeps_no_hold_quiet_in_the_plain_layout(self):
        self.state().write_text(json.dumps(
            {'pid': 1, 'held': [],
             'noticed': {f'{TID}|not-regular': 999.0}}))
        self.assertTrue(self.due(self.holds(split=False)))
        # In the control directory the entry is fleetd's own.
        self.assertFalse(self.due(self.holds(split=True)))

    def test_only_entries_of_the_known_form_are_kept(self):
        long_tid = 'A' * (log_hold.TID_MAX + 1)
        entries = {
            f'{TID}|not-regular': 999.0,           # kept
            'GOOD-2|link': 5,                      # kept
            f'{TID}|oversize': 5000.0,             # in the future
            f'{TID}|error': True,                  # not a number
            f'{TID}|link': 'yesterday',            # not a number
            f'{TID}|made-up': 1.0,                 # no such reason
            f'{long_tid}|link': 1.0,               # too long
            '../x|link': 1.0,                      # no ticket id
            f'{TID}\n|link': 1.0,                  # a trailing newline
            'no-separator': 1.0,
            f'{TID}|link|more': 1.0,
        }
        self.state().write_text(json.dumps({'noticed': entries}))
        holds = self.holds(split=True)
        self.assertEqual(sorted(holds._noticed),
                         ['GOOD-2|link', f'{TID}|not-regular'])

    def test_too_many_entries_and_other_shapes_are_not_used(self):
        many = {f'T-{n}|link': 1.0 for n in range(log_hold._NOTICED_MAX + 1)}
        for text in (json.dumps({'noticed': many}),
                     json.dumps({'noticed': [1, 2]}),
                     json.dumps([1]), 'not json', ''):
            with self.subTest(text=text[:30]):
                self.state().write_text(text)
                holds = self.holds(split=True)
                self.assertEqual(holds._noticed, {})


# ── Overseer ────────────────────────────────────────────────────────────────

class OverseerReadsWithoutAWait(base._Tmp):

    def setUp(self):
        super().setUp()
        self.report = review.OverseerAlert._report(self)
        self.logs = self.dir / 'logs'
        self.logs.mkdir()
        self.pidfile = self.dir / 'fleetd.pid'
        env = {k: v for k, v in os.environ.items()
               if k not in ('FLEET_CONTROL_STATE_DIR',)}
        env.update({'FLEETD_PIDFILE': str(self.pidfile),
                    'TICKET_TMP_DIR': str(self.dir / 'no-scratch')})
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.pidfile.write_text(f'{os.getpid()}\n0.0.0\n')

    HELD = [{'tid': 'T-1', 'reason': 'link', 'file': 'T-1-pipeline.log'}]

    def state(self, pid=None, held=None):
        path = self.logs / log_hold.STATE_FILE
        if path.is_symlink() or path.exists():
            path.unlink()
        path.write_text(json.dumps(
            {'pid': os.getpid() if pid is None else pid,
             'held': self.HELD if held is None else held}))
        return path

    def alert(self):
        with base._Alarm(20):
            return self.report.fleetd_log_unreadable_alert(str(self.dir))

    def test_the_alert_with_fleetd_s_own_pid(self):
        self.state()
        self.assertIn('T-1 T-1-pipeline.log (link)', self.alert())

    def test_another_live_pid_is_not_fleetd(self):
        self.state(pid=os.getppid())
        self.assertIsNone(self.alert())
        # ... and neither is a pidfile that names another process.
        self.state()
        self.pidfile.write_text(f'{os.getppid()}\n')
        self.assertIsNone(self.alert())

    def test_no_pidfile_no_alert(self):
        self.state()
        self.pidfile.unlink()
        self.assertIsNone(self.alert())
        # A link is not a pidfile; neither is text.
        real = self.dir / 'real.pid'
        real.write_text(f'{os.getpid()}\n')
        self.pidfile.symlink_to(real)
        self.assertIsNone(self.alert())
        self.pidfile.unlink()
        self.pidfile.write_text('not a pid\n')
        self.assertIsNone(self.alert())

    def test_the_pidfile_in_the_scratch_and_the_control_directory(self):
        self.state()
        self.pidfile.unlink()
        other = self.dir / 'other'
        other.mkdir()
        (other / 'fleetd.pid').write_text(f'{os.getpid()}\n')
        with mock.patch.dict(os.environ, {'FLEETD_PIDFILE': '',
                                          'TICKET_TMP_DIR': str(other)}):
            self.assertIsNotNone(self.alert())
        with mock.patch.dict(os.environ, {
                'FLEETD_PIDFILE': '',
                'FLEET_CONTROL_STATE_DIR': str(other)}):
            self.assertIsNotNone(self.alert())

    def test_a_fifo_or_a_link_at_the_state_file(self):
        path = self.state()
        real = self.dir / 'real.json'
        path.rename(real)
        path.symlink_to(real)
        self.assertIsNone(self.alert())
        path.unlink()
        os.mkfifo(path)
        self.assertIsNone(self.alert())

    def test_an_oversize_state_file(self):
        path = self.state()
        data = json.loads(path.read_text())
        data['pad'] = 'x' * (256 * 1024)
        path.write_text(json.dumps(data))
        self.assertIsNone(self.alert())

    def test_the_whole_value_must_have_the_form(self):
        self.state(held=[
            {'tid': 'T-1\n', 'reason': 'link'},
            {'tid': 'T-2', 'reason': 'link\n'},
            {'tid': 'A' * 65, 'reason': 'link'},
            {'tid': 'T-4', 'reason': 'link', 'file': 'T-4-pipeline.log\n'},
            {'tid': 'A' * 64, 'reason': 'link'}])
        text = self.alert()
        self.assertIn('2 ticket(s) held', text)
        self.assertIn('T-4 (link)', text)
        self.assertIn('A' * 64 + ' (link)', text)
        self.assertNotIn('A' * 65, text)
        self.assertNotIn('\n', text)

    LOG = ('2026-01-01T00:00:00Z|META|schema|info|1\n'
           'junk line\n'
           '2026-01-01T00:00:01Z|IMPLEMENT|implement|start|a|b\n'
           '\n'
           '2026-01-01T00:00:09Z|META|outcome|info|completed: STEP_6\n')

    def old_parse(self, path):
        """`parse_pipeline_log` as it was: a plain open."""
        events = []
        try:
            with open(path) as f:
                for line in f:
                    ev = self.report.parse_log_line(line)
                    if ev:
                        events.append(ev)
        except OSError:
            pass
        return events

    def test_a_regular_pipeline_log_is_read_as_before(self):
        for name, text in (('T-1', self.LOG), ('T-2', ''),
                           ('T-3', self.LOG.rstrip('\n')),
                           ('T-4', self.LOG * 300)):
            with self.subTest(name=name):
                path = self.logs / f'{name}-pipeline.log'
                path.write_text(text)
                new = self.report.parse_pipeline_log(str(path))
                self.assertEqual(new, self.old_parse(str(path)))
        self.assertEqual(len(self.report.parse_pipeline_log(
            str(self.logs / 'T-1-pipeline.log'))), 3)
        # A missing file and a link to a regular file: as before too.
        missing = str(self.logs / 'T-9-pipeline.log')
        self.assertEqual(self.report.parse_pipeline_log(missing),
                         self.old_parse(missing))
        link = self.logs / 'T-8-pipeline.log'
        link.symlink_to(self.logs / 'T-1-pipeline.log')
        self.assertEqual(self.report.parse_pipeline_log(str(link)),
                         self.old_parse(str(link)))

    def test_a_fifo_pipeline_log_or_heartbeat_log_does_not_block(self):
        os.mkfifo(self.logs / 'T-1-pipeline.log')
        os.mkfifo(self.logs / 'T-1-heartbeat.log')
        (self.logs / 'T-2-pipeline.log').mkdir()
        with base._Alarm(20):
            self.assertEqual(self.report.parse_pipeline_log(
                str(self.logs / 'T-1-pipeline.log')), [])
            self.assertEqual(self.report.parse_pipeline_log(
                str(self.logs / 'T-2-pipeline.log')), [])
            for name in dir(self.report):
                fn = getattr(self.report, name)
                if name in ('load_last_heartbeats', 'parse_heartbeats',
                            'last_heartbeats'):
                    fn(str(self.logs))


# ── One directory open per pass ─────────────────────────────────────────────

class OneDirectoryOpenPerPass(base._Tmp):

    def setUp(self):
        super().setUp()
        self.addCleanup(worker_file.dir_pass_end)
        for n in range(4):
            (self.dir / f'T-{n}-pipeline.log').write_text(base.RUNNING_LOG)
        self.paths = [str(self.dir / f'T-{n}-pipeline.log') for n in range(4)]

    def opens(self, call):
        real = os.open
        seen = []

        def counting(path, flags, *a, **k):
            if flags & os.O_DIRECTORY:
                seen.append(path)
            return real(path, flags, *a, **k)
        with mock.patch.object(os, 'open', counting):
            call()
        return len(seen)

    def read_all(self):
        for path in self.paths:
            self.assertEqual(''.join(worker_file.LogLines(path)),
                             base.RUNNING_LOG)
            self.assertTrue(worker_file.read_text_path(path).ok)
        self.assertTrue(all(r.ok for r in
                            worker_file.probe_log_paths(self.paths)))

    def test_without_a_pass_each_read_opens_the_directory(self):
        self.assertEqual(self.opens(self.read_all), 9)

    def test_inside_a_pass_the_directory_is_opened_once(self):
        with worker_file.dir_pass():
            self.assertEqual(self.opens(self.read_all), 1)
            self.assertEqual(self.opens(self.read_all), 0)
        self.assertEqual(self.opens(self.read_all), 9)

    def test_begin_and_end_and_a_nested_block(self):
        worker_file.dir_pass_begin()
        with worker_file.dir_pass():
            self.assertEqual(self.opens(self.read_all), 1)
        # The inner block did not end the cycle's pass.
        self.assertEqual(self.opens(self.read_all), 0)
        kept = [fd for fd, _when in worker_file._DIR_PASS.kept.values()]
        worker_file.dir_pass_begin()
        for fd in kept:
            with self.assertRaises(OSError):
                os.fstat(fd)
        self.assertEqual(self.opens(self.read_all), 1)
        kept = [fd for fd, _when in worker_file._DIR_PASS.kept.values()]
        worker_file.dir_pass_end()
        for fd in kept:
            with self.assertRaises(OSError):
                os.fstat(fd)
        self.assertEqual(self.opens(self.read_all), 9)

    def test_a_kept_descriptor_is_opened_again_after_its_time(self):
        with worker_file.dir_pass(), \
                mock.patch.object(worker_file, 'DIR_PASS_SECS', 0.0):
            self.assertEqual(self.opens(self.read_all), 9)

    def test_a_link_planted_inside_a_pass_is_still_refused(self):
        with worker_file.dir_pass():
            self.read_all()
            base._plant(self.paths[0], 'link')
            base._plant(self.paths[1], 'fifo')
            with base._Alarm(20):
                log = base._quiet(lambda: worker_file.LogLines(self.paths[0]))[0]
                self.assertEqual(log.reason, worker_file.LINK)
                self.assertEqual(
                    base._quiet(lambda: worker_file.read_text_path(
                        self.paths[1]))[0].reason, worker_file.NOT_REGULAR)
                reasons = [r.reason for r in
                           worker_file.probe_log_paths(self.paths)]
            self.assertEqual(reasons, [worker_file.LINK,
                                       worker_file.NOT_REGULAR, '', ''])

    def test_a_missing_directory_and_a_bad_name(self):
        with worker_file.dir_pass():
            self.assertEqual(worker_file.read_text_path(
                str(self.dir / 'none' / 'x.log')).reason, worker_file.ABSENT)
            self.assertEqual(worker_file.read_text_path(
                str(self.dir) + '/').reason, worker_file.BAD_NAME)

    def test_a_write_opens_its_parent_afresh(self):
        target = str(self.dir / 'out.json')
        with worker_file.dir_pass():
            self.read_all()
            self.assertEqual(self.opens(
                lambda: worker_file.write_atomic_path(target, b'{}')), 1)

    def test_another_thread_has_its_own_pass(self):
        import threading
        counts = []
        with worker_file.dir_pass():
            self.read_all()
            thread = threading.Thread(
                target=lambda: counts.append(self.opens(self.read_all)))
            thread.start()
            thread.join()
        self.assertEqual(counts, [9])

    def test_the_memo_lives_as_long_as_the_pass(self):
        calls = []

        def make():
            calls.append(1)
            return len(calls)
        self.assertEqual(worker_file.pass_memo('k', make), 1)
        self.assertEqual(worker_file.pass_memo('k', make), 2)
        with worker_file.dir_pass():
            self.assertEqual(worker_file.pass_memo('k', make), 3)
            self.assertEqual(worker_file.pass_memo('k', make), 3)
            self.assertEqual(worker_file.pass_memo('other', make), 4)
            with mock.patch.object(worker_file, 'DIR_PASS_SECS', -1.0):
                self.assertEqual(worker_file.pass_memo('k', make), 5)
        self.assertEqual(worker_file.pass_memo('k', make), 6)

    def test_the_log_directory_follows_the_setting_inside_a_pass(self):
        other = self.dir / 'other'
        other.mkdir()
        env = {'FLEET_PIPELINE_LOG_DIR': str(self.dir), 'REPOS_ROOT': ''}
        with mock.patch.dict(os.environ, env), worker_file.dir_pass():
            state = str(self.dir / 'state')
            self.assertEqual(str(sup._pipeline_log_dir(state)), str(self.dir))
            with mock.patch.dict(os.environ,
                                 {'FLEET_PIPELINE_LOG_DIR': str(other)}):
                self.assertEqual(str(sup._pipeline_log_dir(state)),
                                 str(other))
            asked = []
            real = sup._control_state.log_dir

            def counting(*a, **k):
                asked.append(1)
                return real(*a, **k)
            with mock.patch.object(sup._control_state, 'log_dir', counting):
                for _ in range(5):
                    sup._pipeline_log_dir(state)
            self.assertEqual(asked, [])


if __name__ == '__main__':
    unittest.main()
