"""The LOG_UNREADABLE hold and the log readers: the cases a review of the
first version asked for (control-trust-audit, slice S6).

Run: python3 -m pytest fleet-controller/fleetd/tests/test_log_hold_review.py -v

  Restart   a reap put off under a hold is done once after a fleetd
            restart, and the exit record's `terminal` field is corrected.
  Tail      a cut on a line start drops no line; the terminal check equals
            a read of the whole file.
  Limits    a file of exactly the limit is read; one byte more is refused;
            a reader cut in the middle gives its cannot-read value.
  Notices   no hold for a ticket fleetd does not know; at most five notices
            a cycle; one "deferring" line per hold.
  Loop      the main loop runs the hold pass before it reaps.
"""
import contextlib
import io
import json
import os
import socket
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import log_hold  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import supervisor as sup  # noqa: E402
from fleetd import worker_file  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import log_read_sites as sites_mod  # noqa: E402
from fleetd.tests import test_log_reads as base  # noqa: E402

TID = base.TID
GOOD = base.GOOD
MIB = 1024 * 1024


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Fleet(base._Fleet):

    def setUp(self):
        super().setUp()
        self.events = []
        patch = mock.patch.object(
            sup, '_notify_worker_event',
            lambda lib, state, tid, event, detail='': self.events.append(
                (tid, event)))
        patch.start()
        self.addCleanup(patch.stop)

    def restart(self):
        """A new fleetd over the same state directory."""
        self.sup = sup.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 't2.pid'),
            spawn_enabled=True, max_concurrent=4)
        for name, fake in (
                ('_notify_control',
                 lambda thread, text: self.notices.append((thread, text))),
                ('reconcile_orphaned_tickets',
                 lambda scope_tids=None: self.reconciled.append(
                     list(scope_tids or [])))):
            patch = mock.patch.object(self.sup, name, fake)
            patch.start()
            self.addCleanup(patch.stop)

    def run_then_plant(self, kind):
        self.log(TID).write_text(base.RUNNING_LOG)
        self.queue(TID)
        self.assertEqual(self.cycle(worker='import time; time.sleep(0.3)'),
                         {TID})
        base._plant(self.log(TID), kind)
        with base._Alarm(180):
            self.reap_all()

    def record(self, tid=TID, generation=1):
        return json.loads(
            (self.state / f'{tid}-gen{generation}-exit.json').read_text())

    def deferred_file(self):
        return self.state / log_hold.DEFERRED_FILE


# ── Restart ─────────────────────────────────────────────────────────────────

class ReapPutOffSurvivesARestart(_Fleet):

    def test_the_job_is_in_a_file_and_done_once_after_the_fix(self):
        self.run_then_plant('fifo')
        self.assertTrue(self.deferred_file().is_file())
        self.assertEqual(self.record()['action'],
                         'held: LOG_UNREADABLE (not-regular)')
        self.restart()
        self.assertEqual(list(self.sup._log_hold_redrive), [TID])
        # Read back as a replay: the generation and the exit, no entry.
        self.assertEqual(self.sup._log_hold_redrive[TID],
                         ('replay', 1, self.record()['exit_code'], 'exit'))
        # Still unreadable after the restart: held, nothing decided.
        self.cycle()
        self.cycle()
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])
        # Fixed.
        self.log(TID).unlink()
        self.log(TID).write_text(base.RUNNING_LOG)
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])
        self.assertEqual(self.record()['action'], 'reconcile-attempted')
        self.assertFalse(self.deferred_file().exists())
        self.cycle()
        self.cycle()
        self.restart()
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])

    def test_fixed_while_fleetd_was_down(self):
        self.run_then_plant('link')
        self.log(TID).unlink()
        self.log(TID).write_text(base.RUNNING_LOG)
        self.restart()
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])

    def test_a_ticket_already_queued_again_is_not_reconciled_twice(self):
        self.run_then_plant('fifo')
        self.log(TID).unlink()
        self.log(TID).write_text(base.RUNNING_LOG)
        self.restart()
        # What a start-up reconcile leaves: a queue entry.
        self.queue(TID)
        with mock.patch.object(self.sup, '_consume_queue',
                               lambda **k: set()):
            self.cycle()
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])

    def test_the_terminal_field_is_corrected_when_the_log_reads_terminal(
            self):
        self.run_then_plant('fifo')
        self.assertIs(self.record()['terminal'], False)
        self.restart()
        self.log(TID).unlink()
        self.log(TID).write_text(base.TERMINAL_LOG)
        self.cycle()
        self.assertEqual(self.record()['action'], 'terminal')
        self.assertIs(self.record()['terminal'], True)
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.events, [])

    def test_the_first_job_put_off_is_not_replaced(self):
        self.run_then_plant('fifo')
        with self.sup._state_lock:
            self.sup._log_hold_defer_locked(TID, ('reconcile',))
        self.assertEqual(self.sup._log_hold_redrive[TID][0], 'reap')
        saved = json.loads(self.deferred_file().read_text())
        self.assertEqual(saved['jobs'][TID]['how'], 'reap')

    def test_what_is_written_is_three_values_and_no_path(self):
        jobs = {'A-1': ('reap', {'generation': 3, 'pid': 7, 'phase': 'X',
                                 'log_file': '/somewhere/else',
                                 'env_file': '/somewhere/env',
                                 'aux': object()}, 1, 'exit'),
                'A-2': ('reconcile',)}
        self.assertTrue(log_hold.save_deferred(self.state, jobs))
        self.assertEqual(
            self.deferred_file().stat().st_mode & 0o777, 0o600)
        saved = json.loads(self.deferred_file().read_text())
        self.assertEqual(saved, {'jobs': {
            'A-1': {'how': 'reap', 'generation': 3, 'exit_code': 1,
                    'exit_type': 'exit'},
            'A-2': {'how': 'reconcile'}}})
        record = {'tid': 'A-1', 'generation': 3, 'exit_code': 1,
                  'exit_type': 'exit'}
        got, dropped = log_hold.load_deferred(
            self.state, lambda tid: True, lambda tid, gen: record)
        self.assertEqual(dropped, [])
        self.assertEqual(got, {'A-1': ('replay', 3, 1, 'exit'),
                               'A-2': ('reconcile',)})
        # With nobody to ask, nothing is kept.
        self.assertEqual(log_hold.load_deferred(self.state)[0], {})
        self.assertTrue(log_hold.save_deferred(self.state, {}))
        self.assertFalse(self.deferred_file().exists())

    def test_the_file_is_in_the_control_directory(self):
        control = self.state / 'control'
        with mock.patch.dict(os.environ, {
                'FLEET_CONTROL_STATE_DIR': str(control),
                'FLEET_WORKER_EXCHANGE_DIR': str(self.state / 'x'),
                'FLEET_PIPELINE_LOG_DIR': str(self.state)}):
            self.assertEqual(
                log_hold.deferred_path(self.state),
                str(control / log_hold.DEFERRED_FILE))


class AForgedDeferredFileRunsNothing(_Fleet):
    """The file is untrusted input: in the layout that is not split a
    worker can write it."""

    def setUp(self):
        super().setUp()
        self.advanced = []
        patch = mock.patch.object(
            sup.Supervisor, '_advance_phase_dispatch_locked',
            lambda this, tid, entry, code, etype: self.advanced.append(tid))
        patch.start()
        self.addCleanup(patch.stop)

    def exit_record(self, tid, generation, code=1, etype='exit'):
        (self.state / f'{tid}-gen{generation}-exit.json').write_text(
            json.dumps({'tid': tid, 'generation': generation,
                        'exit_code': code, 'exit_type': etype,
                        'action': 'held'}))

    def forge(self, jobs):
        self.deferred_file().write_text(json.dumps({'jobs': jobs}))

    def after_restart(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.restart()
        loaded = dict(self.sup._log_hold_redrive)
        for tid in loaded:
            self.log(tid).write_text(base.RUNNING_LOG)
        self.cycle()
        self.cycle()
        return loaded, err.getvalue()

    def assert_nothing_ran(self, loaded):
        self.assertEqual(loaded, {})
        self.assertEqual(self.events, [])
        self.assertEqual(self.reconciled, [])
        self.assertEqual(self.advanced, [])

    REAP = {'how': 'reap', 'generation': 1, 'exit_code': 1,
            'exit_type': 'exit'}

    def test_a_ticket_fleetd_does_not_know(self):
        self.forge({'ZZ-9': dict(self.REAP), 'ZZ-8': {'how': 'reconcile'}})
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('2 entries not used (unknown-ticket)', err)
        self.assertNotIn('ZZ-9', err)
        self.assertFalse(self.deferred_file().exists())

    def test_a_ticket_id_that_is_a_path(self):
        self.forge({'../../etc/x': {'how': 'reconcile'},
                    '': {'how': 'reconcile'}})
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('(ticket-id)', err)
        self.assertNotIn('etc', err)

    def test_a_path_in_the_job_is_an_extra_key(self):
        self.exit_record(TID, 1)
        for extra in ({'log_file': '/tmp/elsewhere.log'},
                      {'env_file': '/tmp/env'},
                      {'entry': {'phase': 'IMPLEMENT', 'step': 'STEP_4',
                                 'log_file': '/tmp/elsewhere.log'}},
                      {'phase': 'IMPLEMENT'}):
            with self.subTest(extra=sorted(extra)):
                self.forge({TID: dict(self.REAP, **extra)})
                loaded, err = self.after_restart()
                self.assert_nothing_ran(loaded)
                self.assertIn('(keys)', err)
        self.forge({TID: {'how': 'reconcile', 'log_file': '/tmp/x'}})
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)

    def test_a_wrong_generation(self):
        self.exit_record(TID, 1)
        self.exit_record(TID, 2)
        for job in (dict(self.REAP, generation=7),     # no such record
                    dict(self.REAP, generation=1),     # not the latest
                    dict(self.REAP, generation=2, exit_code=0),
                    dict(self.REAP, generation=2, exit_type='signal')):
            with self.subTest(job=job):
                self.forge({TID: job})
                loaded, err = self.after_restart()
                self.assert_nothing_ran(loaded)
                self.assertIn('(generation)', err)

    def test_wrong_types(self):
        self.exit_record(TID, 1)
        for change in ({'generation': '1'}, {'generation': True},
                       {'generation': 0}, {'generation': 1.0},
                       {'exit_code': '1'}, {'exit_code': 4096},
                       {'exit_code': None}, {'exit_type': 'other'},
                       {'exit_type': 3}):
            with self.subTest(change=change):
                self.forge({TID: dict(self.REAP, **change)})
                loaded, err = self.after_restart()
                self.assert_nothing_ran(loaded)
                self.assertIn('(types)', err)
        self.forge({TID: {'how': 'advance'}})
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('(how)', err)

    def test_a_linked_file(self):
        self.exit_record(TID, 1)
        target = self.state / 'elsewhere.json'
        target.write_text(json.dumps({'jobs': {TID: self.REAP}}))
        os.symlink(target, self.deferred_file())
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('(file:link)', err)
        self.assertTrue(target.exists())

    def test_a_fifo_does_not_block(self):
        os.mkfifo(self.deferred_file())
        with base._Alarm(30):
            loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('(file:not-regular)', err)

    def test_an_oversize_file(self):
        self.exit_record(TID, 1)
        self.deferred_file().write_text(
            json.dumps({'jobs': {TID: self.REAP}})
            + ' ' * log_hold.DEFERRED_LIMIT)
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('(file:oversize)', err)

    def test_too_many_jobs(self):
        self.forge({f'A-{n}': {'how': 'reconcile'}
                    for n in range(log_hold.DEFERRED_MAX_JOBS + 1)})
        loaded, err = self.after_restart()
        self.assert_nothing_ran(loaded)
        self.assertIn('(file:too-many-jobs)', err)

    def test_not_json_and_other_shapes(self):
        for text, code in (('', 'file:malformed'), ('x', 'file:malformed'),
                           ('[]', 'file:wrong-type'),
                           ('{"jobs": 3}', 'file:wrong-shape'),
                           ('{"jobs": {}, "more": 1}', 'file:wrong-shape'),
                           (json.dumps({'jobs': {TID: 5}}), 'wrong-shape')):
            with self.subTest(text=text):
                self.deferred_file().write_text(text)
                loaded, err = self.after_restart()
                self.assert_nothing_ran(loaded)
                self.assertIn(f'({code})', err)

    def test_an_honest_replay_never_advances_a_phase(self):
        self.exit_record(TID, 1)
        self.forge({TID: dict(self.REAP)})
        with mock.patch.object(sup, 'FLEET_PHASE_DISPATCH_ENABLE', True):
            loaded, err = self.after_restart()
        self.assertEqual(loaded, {TID: ('replay', 1, 1, 'exit')})
        self.assertEqual(err, '')
        self.assertEqual(self.advanced, [])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])
        self.assertEqual(self.reconciled, [[TID]])
        self.assertFalse(self.deferred_file().exists())

    def test_an_honest_job_beside_a_forged_one(self):
        self.exit_record(TID, 1)
        self.forge({TID: dict(self.REAP), 'ZZ-9': dict(self.REAP)})
        loaded, err = self.after_restart()
        self.assertEqual(list(loaded), [TID])
        self.assertIn('1 entry not used (unknown-ticket)', err)
        self.assertEqual(self.reconciled, [[TID]])


class ReapUnderAHoldAsksNothingOfTheLog(_Fleet):

    def test_a_link_to_a_terminal_log_is_not_followed(self):
        asked = []
        real = sup._log_reached_terminal

        def recording(state_dir, tid):
            asked.append(tid)
            return real(state_dir, tid)

        self.log(TID).write_text(base.RUNNING_LOG)
        self.queue(TID)
        self.cycle(worker='import time; time.sleep(0.3)')
        base._plant(self.log(TID), 'link')
        with mock.patch.object(sup, '_log_reached_terminal', recording), \
                base._Alarm(180):
            self.reap_all()
        self.assertEqual(asked, [])
        self.assertEqual(self.record()['action'],
                         'held: LOG_UNREADABLE (link)')
        self.assertIs(self.record()['terminal'], False)
        self.assertEqual(self.events, [])
        self.assertEqual(self.reconciled, [])
        # The link's target got no line of fleetd's.
        target = self.state / f'{TID}-pipeline.log.target'
        self.assertNotIn('worker-exit', target.read_text())


class ResumeOfAReconcileJob(_Fleet):

    def _put_off(self):
        base._plant(self.log(TID), 'fifo')
        with contextlib.redirect_stdout(self.out), \
                contextlib.redirect_stderr(self.out):
            self.sup._log_hold_pass()
            with self.sup._state_lock:
                self.sup._log_holds.check(TID)
                self.sup._log_hold_defer_locked(TID)
            self.sup._log_hold_pass()
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})
        self.log(TID).unlink()

    def test_a_queued_ticket_is_left_to_the_queue(self):
        self._put_off()
        self.log(TID).write_text(base.RUNNING_LOG)
        self.queue(TID)
        with mock.patch.object(self.sup, '_consume_queue',
                               lambda **k: set()):
            self.cycle()
        self.assertEqual(self.held(), {})
        self.assertEqual(self.reconciled, [])

    def test_a_terminal_ticket_is_not_reconciled(self):
        self._put_off()
        self.log(TID).write_text(base.TERMINAL_LOG)
        self.cycle()
        self.assertEqual(self.held(), {})
        self.assertEqual(self.reconciled, [])

    def test_a_ticket_that_is_neither_is_reconciled_once(self):
        self._put_off()
        self.log(TID).write_text(base.RUNNING_LOG)
        self.cycle()
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])

    def test_a_held_ticket_with_nothing_else_is_probed_each_pass(self):
        base._plant(self.log(TID), 'fifo')
        with self.sup._state_lock:
            self.assertEqual(self.sup._log_holds.check(TID),
                             worker_file.NOT_REGULAR)
        self.cycle()
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})
        self.assertEqual(self.sup._log_hold_redrive, {})
        self.log(TID).unlink()
        self.cycle()
        self.assertEqual(self.held(), {})


# ── Notices ─────────────────────────────────────────────────────────────────

class NoticesAndLines(_Fleet):

    def test_a_file_of_a_ticket_fleetd_does_not_know_is_no_hold(self):
        stray = self.state / 'ZZZ-9-pipeline.log'
        base._plant(stray, 'fifo')
        base._quiet(lambda: worker_file.log_lines(stray))
        self.assertIn(str(stray), worker_file.unreadable())
        self.cycle()
        self.cycle()
        self.assertEqual(self.held(), {})
        self.assertEqual(self.notices, [])
        self.assertFalse((self.state / log_hold.STATE_FILE).exists())

    def test_each_thing_that_makes_a_ticket_known(self):
        known = log_hold.known_on_disk
        root = self.state.parent
        self.assertFalse(known(self.state, str(root), 'K-1'))
        self.assertFalse(known(self.state, str(root), '../x'))
        for name in ('K-1-run.json', 'K-2-last-generation', 'K-3-fence',
                     'K-4-post-dispatch.json', 'K-5-gen2-exit.json'):
            (self.state / name).write_text('{}')
        for tid in ('K-1', 'K-2', 'K-3', 'K-4', 'K-5'):
            self.assertTrue(known(self.state, '', tid), tid)
        manifest = (root / '.ticket-auto' / 'initiatives' / 'E-1' /
                    'tickets' / 'K-6' / 'planner')
        manifest.mkdir(parents=True)
        (manifest / 'manifest.json').write_text('{}')
        self.assertTrue(known(self.state, str(root), 'K-6'))
        self.assertFalse(known(self.state, '', 'K-6'))

    def test_a_known_ticket_with_a_refused_file_is_held(self):
        (self.state / 'ZZZ-9-run.json').write_text('{}')
        stray = self.state / 'ZZZ-9-pipeline.log'
        base._plant(stray, 'fifo')
        base._quiet(lambda: worker_file.log_lines(stray))
        self.cycle()
        self.assertEqual(self.held(), {'ZZZ-9': worker_file.NOT_REGULAR})
        self.assertEqual(len(self.notices), 1)

    def test_at_most_five_notices_a_cycle_and_the_rest_on_later_cycles(self):
        tids = [f'CAP-{n:02d}' for n in range(12)]
        for tid in tids:
            base._plant(self.log(tid), 'fifo')
        self.queue(*tids)
        self.cycle()
        self.assertEqual(len(self.held()), 12)
        self.assertEqual(len(self.notices), log_hold.NOTICES_PER_CYCLE)
        self.assertIn('7 LOG_UNREADABLE notice(s) wait', self.out.getvalue())
        self.cycle()
        self.assertEqual(len(self.notices), 10)
        self.cycle()
        self.assertEqual(len(self.notices), 12)
        # Each hold got its own notice, once, in its own thread.
        self.assertEqual(sorted(n[0] for n in self.notices), tids)
        for thread, text in self.notices:
            self.assertIn(f'{thread} is held', text)
        self.cycle()
        self.cycle()
        self.assertEqual(len(self.notices), 12)

    def test_a_hold_is_told_only_when_its_notice_was_handed_over(self):
        # The notifier could not be run: nothing is marked, and the notice
        # goes out at the next cycle.
        base._plant(self.log(TID), 'fifo')
        self.queue(TID)
        answers = [False, False, True]
        calls = []

        def notify(thread, text):
            calls.append(thread)
            return answers[len(calls) - 1]
        with mock.patch.object(self.sup, '_notify_control', notify):
            for _ in range(5):
                self.cycle()
        self.assertEqual(calls, [TID, TID, TID])

    def test_a_postponed_notice_of_a_hold_that_ended_is_not_sent(self):
        tids = [f'CAP-{n:02d}' for n in range(7)]
        for tid in tids:
            base._plant(self.log(tid), 'fifo')
        self.queue(*tids)
        with mock.patch.object(self.sup, '_consume_queue',
                               lambda **k: set()):
            self.cycle()
            self.assertEqual(len(self.notices), 5)
            waiting = sorted(set(tids) - {n[0] for n in self.notices})
            self.log(waiting[0]).unlink()
            self.cycle()
        self.assertEqual(sorted(n[0] for n in self.notices),
                         sorted(set(tids) - {waiting[0]}))

    def test_one_deferring_line_per_hold_not_per_cycle(self):
        base._plant(self.log(TID), 'fifo')
        self.queue(TID)
        for _ in range(4):
            self.cycle()
        text = self.out.getvalue()
        self.assertEqual(text.count(f'deferring {TID}'), 1, text)
        # A new hold of the same ticket is said again.
        self.log(TID).unlink()
        with mock.patch.object(self.sup, '_consume_queue',
                               lambda **k: set()):
            self.cycle()
        base._plant(self.log(TID), 'fifo')
        self.cycle()
        self.cycle()
        self.assertEqual(self.out.getvalue().count(f'deferring {TID}'), 2)


# ── Tail ────────────────────────────────────────────────────────────────────

class TailWindow(base._Tmp):

    def test_a_cut_on_a_line_start_drops_no_line(self):
        path = self.dir / 'x.log'
        lines = [f'line-{n:04d}' for n in range(100)]
        path.write_text('\n'.join(lines) + '\n')
        per = len(lines[0]) + 1
        for keep in (1, 2, 37):
            got = worker_file.read_tail_text_path(path, window=keep * per)
            self.assertEqual(got.reason, 'tail')
            self.assertEqual(got.data.splitlines(), lines[-keep:])
        # A cut inside a line drops that partial line only.
        got = worker_file.read_tail_text_path(path, window=3 * per - 4)
        self.assertEqual(got.data.splitlines(), lines[-2:])
        got = worker_file.read_tail_text_path(path, window=3 * per + 4)
        self.assertEqual(got.data.splitlines(), lines[-3:])
        # The whole file, and a window of exactly its size.
        for window in (100 * per, 100 * per + 1, None):
            got = worker_file.read_tail_text_path(path, window=window)
            self.assertEqual(got.reason, '')
            self.assertEqual(got.data.splitlines(), lines)

    def test_the_default_window_is_eight_mebibytes(self):
        self.assertEqual(worker_file.TAIL_WINDOW, 8 * MIB)
        path = self.dir / 'x.log'
        line = 'y' * 1023 + '\n'
        path.write_text(line * (9 * 1024))
        got = worker_file.read_tail_text_path(path)
        self.assertEqual(got.reason, 'tail')
        self.assertEqual(len(got.data), 8 * MIB)

    def _terminal(self, text):
        log = self.dir / f'{TID}-pipeline.log'
        log.write_text(text)
        with sites_mod.clean_env():
            return sup._log_reached_terminal(str(self.dir), TID)

    def test_a_marker_followed_by_more_than_the_window_of_harmless_lines(
            self):
        exit_line = ('2026-01-02T00:00:01Z|META|worker-exit|done|code=0 '
                     + 'p' * 200 + '\n')
        many = exit_line * (9 * MIB // len(exit_line))
        self.assertGreater(len(many), worker_file.TAIL_WINDOW)
        head = base.RUNNING_LOG
        done = '2026-01-02T00:00:00Z|META|outcome|info|done: ok\n'
        held = '2026-01-02T00:00:00Z|META|outcome|info|held: gate\n'
        self.assertIs(self._terminal(head + done + many), True)
        self.assertIs(self._terminal(head + held + many), False)
        self.assertIs(self._terminal(head + many), False)
        self.assertIs(self._terminal(many), False)

    def test_a_cut_exactly_at_the_marker_line(self):
        done = '2026-01-02T00:00:00Z|META|outcome|info|done: ok\n'
        exit_line = '2026-01-02T00:00:01Z|META|worker-exit|done|code=0\n'
        tail = done + exit_line * 3
        pad_line = '2026-01-01T00:00:03Z|IMPLEMENT|note|info|' + 'p' * 58 + '\n'
        # The window starts exactly on the marker line.
        room = worker_file.TAIL_WINDOW - len(tail)
        text = pad_line * (room // len(pad_line) + 2000)
        text = text[:len(text) - (len(text) % len(pad_line))]
        with mock.patch.object(worker_file, 'TAIL_WINDOW', len(tail)):
            self.assertIs(self._terminal(text + tail), True)
            log = self.dir / f'{TID}-pipeline.log'
            self.assertEqual(worker_file.log_tail_lines(log)[0],
                             done.rstrip('\n'))
        with mock.patch.object(worker_file, 'TAIL_WINDOW', len(tail) - 1):
            self.assertIs(self._terminal(text + tail), True)

    def test_the_whole_file_answer_for_logs_around_the_window(self):
        pad = '2026-01-01T00:00:03Z|IMPLEMENT|note|info|pad\n'
        done = '2026-01-02T00:00:00Z|META|outcome|info|done: ok\n'
        exit_line = '2026-01-02T00:00:01Z|META|worker-exit|done|code=0\n'
        cases = [(pad * 5 + done, True), (pad * 5 + done + exit_line * 40,
                                          True),
                 (pad * 5 + exit_line * 40, False),
                 (done + pad * 40, False), (exit_line * 40, False),
                 (pad * 3 + done + exit_line * 2 + pad + exit_line * 30,
                  False)]
        for window in (len(exit_line), 3 * len(exit_line) + 5, 400, 10 ** 6):
            with mock.patch.object(worker_file, 'TAIL_WINDOW', window):
                for text, want in cases:
                    with self.subTest(window=window, text=len(text)):
                        self.assertIs(self._terminal(text), want)


# ── Limits ──────────────────────────────────────────────────────────────────

class Limits(base._Tmp):

    def test_exactly_the_limit_is_read_and_one_byte_more_is_refused(self):
        path = self.dir / f'{TID}-pipeline.log'
        path.write_bytes(b'a' * 99 + b'\n')
        for limit, ok in ((100, True), (99, False), (101, True)):
            with self.subTest(limit=limit):
                probe, _ = base._quiet(
                    lambda: worker_file.probe_log_path(path, limit))
                lines, _ = base._quiet(
                    lambda: worker_file.log_lines_path(path, limit))
                text, _ = base._quiet(
                    lambda: worker_file.log_text_path(path, limit))
                log = worker_file.LogLines(path, limit)
                got, _ = base._quiet(lambda: list(log))
                self.assertIs(probe.ok, ok)
                self.assertIs(lines.ok, ok)
                self.assertIs(text.ok, ok)
                self.assertIs(log.ok, ok)
                if ok:
                    self.assertEqual(probe.data, 100)
                    self.assertEqual(got, ['a' * 99 + '\n'])
                    self.assertEqual(text.data, 'a' * 99 + '\n')
                else:
                    for result in (probe, lines, text):
                        self.assertEqual(result.reason, worker_file.OVERSIZE)
                    self.assertEqual(log.reason, worker_file.OVERSIZE)

    def test_the_probe_opens_no_file_and_one_directory_for_a_ticket(self):
        log = self.dir / f'{TID}-pipeline.log'
        outbox = self.dir / f'{TID}-outbox.jsonl'
        log.write_text('x\n')
        base._plant(outbox, 'fifo')
        opened = []
        real = os.open

        def counting(path, *a, **k):
            opened.append(str(path))
            return real(path, *a, **k)

        with mock.patch.object(os, 'open', counting):
            got = worker_file.probe_log_paths([log, outbox, self.dir / 'no'])
        self.assertEqual([r.ok for r in got], [True, False, False])
        self.assertEqual([r.reason for r in got[1:]],
                         [worker_file.NOT_REGULAR, worker_file.ABSENT])
        self.assertEqual(opened, [str(self.dir)])
        self.assertEqual(worker_file.unreadable(),
                         {str(outbox): worker_file.NOT_REGULAR})

    @unittest.skipIf(os.geteuid() == 0, 'root may read every file')
    def test_the_probe_of_a_file_that_may_not_be_read(self):
        path = self.dir / f'{TID}-pipeline.log'
        path.write_text('x\n')
        path.chmod(0)
        self.addCleanup(path.chmod, 0o600)
        self.assertEqual(worker_file.probe_log_path(path).reason,
                         worker_file.ERROR)

    def test_a_text_read_cut_in_the_middle_is_a_refusal(self):
        path = self.dir / f'{TID}-pipeline.log'
        path.write_text('first\n')
        log = worker_file.LogLines(path, limit=10)
        self.assertTrue(log.ok)
        with open(path, 'a') as fh:
            fh.write('second line that passes the limit\n')
        got, _ = base._quiet(log.read)
        self.assertIsNone(got)
        self.assertEqual(log.reason, worker_file.OVERSIZE)

    def test_the_limit_setting_never_raises(self):
        default = worker_file.LOG_READ_LIMIT
        for raw in ('9' * 5000, '9' * 13, '1' + '0' * 4400, '٣', '-1',
                    '0', '1e3', ' ', 'x' * 100000):
            with self.subTest(raw=raw[:12]):
                worker_file._reported.clear()
                got, err = base._quiet(lambda: worker_file.log_read_limit(
                    {worker_file.LOG_READ_SETTING: raw}))
                self.assertEqual(got, default)
                if raw.strip():
                    self.assertIn(worker_file.LOG_READ_SETTING, err)
                self.assertLess(len(err), 400)
        self.assertEqual(worker_file.log_read_limit(
            {worker_file.LOG_READ_SETTING: '999999999999'}),
            999999999999 * MIB)


class ReadersCutInTheMiddle(base._Tmp):
    """A file that passes the size check at open and is longer than the
    limit when read: every reader that counts, sums or collects gives its
    cannot-read value, never the part it had read."""

    LABELS = ('supervisor._sum_tokens', 'supervisor._count_log_lines',
              'supervisor._read_confidence_actual',
              'supervisor log lines (every Supervisor method)',
              'gate_hold._gate_passed_since_hold',
              'gate_hold._gate_stop_recorded_for_hold',
              'gate_hold._count_gate_fetch_probe_attempts',
              'orchestration._last_log_msg', 'orchestration._log_text',
              'pusher._read_outbox_entries', 'pusher._outbox_tail_seq')

    def test_each_reader(self):
        expected = json.loads(sites_mod.EXPECTED.read_text())
        want = expected['absent']
        whole = expected['done-lf-nl']
        files = sites_mod.fixtures()['done-lf-nl']
        paths = sites_mod.lay_out(self.dir, files)
        real = worker_file._open_regular

        def small_at_open(dirfd, name):
            fd, st = real(dirfd, name)
            if fd is None:
                return fd, st
            fake = os.stat_result(
                tuple(st)[:6] + (0,) + tuple(st)[7:10])
            return fd, fake

        for label, call in sites_mod.sites(self.dir, paths):
            if label not in self.LABELS:
                continue
            with self.subTest(reader=label):
                self.assertNotEqual(whole[label], want[label],
                                    'the fixture must not read as absent')
                base._reset_reader()
                # The cut is after the first token line, the first probe
                # line and the first gate line; after one outbox entry.
                worker_file._limit_cache = (
                    150 if label.startswith('pusher.') else 700)
                with sites_mod.clean_env(), base._Alarm(180), \
                        mock.patch.object(worker_file, '_open_regular',
                                          small_at_open), \
                        contextlib.redirect_stderr(io.StringIO()):
                    got = json.loads(json.dumps(call()))
                self.assertEqual(got, want[label])


class MergeReadersAndBytesThatAreNotUtf8(base._Tmp):
    """Before the hardened reader a log with bytes that are not UTF-8 was
    "no readable log" to the merge rule's text reader. It still is, so no
    merge that was blocked for such a log is allowed now."""

    def test_the_text_reader_and_the_mode(self):
        log = self.dir / f'{TID}-pipeline.log'
        log.write_bytes(
            b'2026-01-01T00:00:00Z|META|autonomy|info|auto\n'
            b'2026-01-01T00:00:01Z|PR-REVIEW|pr-review|done|OK\n'
            b'2026-01-01T00:00:02Z|META|note|info|\xff\xfe\n')
        with sites_mod.clean_env():
            self.assertIsNone(orchestration._log_text(str(log)))
            self.assertEqual(orchestration.effective_autonomy(str(log)),
                             'manual')
            self.assertEqual(orchestration._review_terminal(str(log)), '')
        # Not a refusal: nothing is noted, so no ticket is held for it.
        self.assertEqual(worker_file.unreadable(), {})
        log.write_bytes(b'2026-01-01T00:00:01Z|PR-REVIEW|pr-review|done|OK\n')
        with sites_mod.clean_env():
            self.assertEqual(orchestration._review_terminal(str(log)),
                             'done|OK')


class OverseerAlert(base._Tmp):
    """ticket-overseer's report has the same fact as one alert line."""

    def _report(self):
        import importlib.util
        path = (Path(__file__).resolve().parents[3] / 'ticket-auto-pipeline'
                / 'skills' / 'ticket-overseer' / 'report.py')
        if not path.is_file():
            self.skipTest('ticket-auto-pipeline is not beside this plugin')
        spec = importlib.util.spec_from_file_location('overseer_report', path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_the_alert(self):
        report = self._report()
        logs = self.dir / 'logs'
        logs.mkdir()
        state = logs / log_hold.STATE_FILE
        alert = report.fleetd_log_unreadable_alert
        # The alert counts only for the pid of fleetd's own pidfile; this
        # process stands in for fleetd.
        pidfile = self.dir / 'fleetd.pid'
        pidfile.write_text(f'{os.getpid()}\n')
        patcher = mock.patch.dict(os.environ,
                                  {'FLEETD_PIDFILE': str(pidfile)})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.assertIsNone(alert(str(self.dir)))
        state.write_text(json.dumps({'pid': os.getpid(), 'held': [
            {'tid': 'T-1', 'reason': 'oversize', 'file': 'T-1-pipeline.log'},
            {'tid': 'T-2', 'reason': 'link', 'file': '../x'},
            {'tid': 'bad id', 'reason': 'link'}, 'junk']}))
        text = alert(str(self.dir))
        self.assertIn('LOG_UNREADABLE', text)
        self.assertIn('2 ticket(s) held', text)
        self.assertIn('T-1 T-1-pipeline.log (oversize), T-2 (link)', text)
        self.assertIn('FLEET_LOG_READ_LIMIT_MB', text)
        self.assertNotIn('..', text)
        self.assertNotIn('bad id', text)
        state.write_text(json.dumps({'pid': os.getpid(), 'held': [
            {'tid': 'T-2', 'reason': 'link', 'file': 'T-2-outbox.jsonl'}]}))
        self.assertNotIn('FLEET_LOG_READ_LIMIT_MB', alert(str(self.dir)))
        # A fleetd that no longer runs, an empty list, a file that is junk.
        state.write_text(json.dumps({'pid': 2 ** 22 + 12345, 'held': [
            {'tid': 'T-2', 'reason': 'link'}]}))
        self.assertIsNone(alert(str(self.dir)))
        state.write_text(json.dumps({'pid': os.getpid(), 'held': []}))
        self.assertIsNone(alert(str(self.dir)))
        state.write_text('not json')
        self.assertIsNone(alert(str(self.dir)))


# ── Loop ────────────────────────────────────────────────────────────────────

class MainLoop(_Fleet):

    def test_the_hold_pass_runs_each_cycle_before_the_reap(self):
        calls = []

        def record(name, stop_after=None):
            def _fn(*a, **k):
                calls.append(name)
                if stop_after and calls.count(name) >= stop_after:
                    raise SystemExit(0)
                return None
            return _fn

        real_pass = self.sup._log_hold_pass

        def hold_pass():
            calls.append('_log_hold_pass')
            real_pass()

        base._plant(self.log(TID), 'fifo')
        self.queue(TID)
        self.sup._cycle_interval = 0.01
        # A port the OS gives: the default one (FLEETD_PORT, 21001) belongs
        # to a fleetd that runs on this machine, and the test then failed.
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.bind(('127.0.0.1', 0))
            self.sup._port = probe.getsockname()[1]
        stubs = {
            'scan_workers': record('scan_workers'),
            'run_detection_cycle': record('run_detection_cycle'),
            'lib_sync_cycle': record('lib_sync_cycle'),
            'version_check_cycle': record('version_check_cycle'),
            '_process_kill_requests': record('_process_kill_requests'),
            '_hold_reconcile_pass': record('_hold_reconcile_pass'),
            '_human_hold_intake_pass': record('_human_hold_intake_pass'),
            '_board_pusher_pass': record('_board_pusher_pass'),
            '_reap_children': record('_reap_children'),
            '_consume_queue': record('_consume_queue', stop_after=2),
            '_log_hold_pass': hold_pass,
        }
        with contextlib.ExitStack() as stack:
            for name, fake in stubs.items():
                if hasattr(self.sup, name):
                    stack.enter_context(
                        mock.patch.object(self.sup, name, fake))
            stack.enter_context(contextlib.redirect_stdout(self.out))
            stack.enter_context(contextlib.redirect_stderr(self.out))
            stack.enter_context(base._Alarm(180))
            with self.assertRaises(SystemExit):
                self.sup.run_observe()
        self.assertEqual(calls.count('_log_hold_pass'), 2, calls)
        order = [c for c in calls
                 if c in ('_log_hold_pass', '_reap_children',
                          '_consume_queue')]
        self.assertEqual(order[:3], ['_log_hold_pass', '_reap_children',
                                     '_consume_queue'])
        self.assertEqual(self.held(), {TID: worker_file.NOT_REGULAR})


if __name__ == '__main__':
    unittest.main()
