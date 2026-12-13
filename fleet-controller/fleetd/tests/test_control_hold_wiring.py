"""The control hold wired into fleetd (control-recorded-facts, slice 4c-C;
design D6 "The control hold", D9).

The supervisor with the flag on (`test_facts_supervisor.FactsHarness`):
a held ticket is not dispatched from the queue and does not advance; a
reap under a hold stores a deferred job, and the step it leads to runs
when the pause ends (the per-cycle pass, with an injected clock); a new
key restarts the pause within twice the pause; the hold reconcile skips a
held ticket; `PR_UNKNOWN` pauses in `auto`, `CLASS_LOOSENED` does not;
`GET /health` (`control_facts.holds`, which `_handle_health` sends
whole) and the dashboard's status file show the holds; with the
flag off nothing is built.

The merge (`orchestration.run_auto_merge` with a real recorder, as in
`test_facts_merge.py`): F8c, six `PR_UNKNOWN` keys of one ticket in an
hour give five pauses and a count, and the sixth (capped) pair is still
never merged; the merge's live read queues a fork and a base that is
neither recorded branch (`PR_BASE_MISMATCH`) as `PR_UNKNOWN` evidence.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_control_hold_wiring.py -v
"""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_hold as hm  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402
from fleetd.tests.test_facts import TID as MERGE_TID  # noqa: E402
from fleetd.tests.test_facts_merge import (  # noqa: E402
    BRANCH, _Base as _MergeBase, _Gh, _review)
from fleetd.tests.test_facts_prs import _head, _pr  # noqa: E402
from fleetd.tests.test_facts_supervisor import FactsHarness, _run  # noqa: E402

TID = ct.TID
PAUSE = 300


class _Clock:
    def __init__(self, now=10_000.0):
        self.now = now

    def __call__(self):
        return self.now


class _Sup(unittest.TestCase):
    """A FactsHarness with the ledger read and the hold's clock injected."""

    scenario = 'auto-simple'

    def setUp(self):
        complexity, self.script = ct.scenarios()[self.scenario]
        self.h = FactsHarness(complexity)
        self.h.__enter__()
        self.addCleanup(self.h.__exit__, None, None, None)
        self.sup, self.rec = self.h.sup, self.h.rec
        self.holds = self.sup._control_holds
        self.assertIsNotNone(self.holds)
        self.clock = _Clock()
        self.holds._now = self.clock
        self.holds.pause = PAUSE
        self.h.drain()

    def hold(self, code=hm.MODE_LOOSENED, value='auto', mode='semi-auto'):
        evidence = (hm.evidence_mode(value) if code == hm.MODE_LOOSENED
                    else hm.evidence_pr('o/app', value, 'feat/other'))
        return self.holds.record(TID, code, evidence, mode=mode)

    def queued(self):
        return [e['tid'] for e in sup_mod._read_queue_entries(
            self.h.state_dir)]

    def child(self):
        return self.sup._children.get(TID)

    def notes(self, topic):
        return [r for r in self.h.records()
                if r['kind'] == 'note' and r.get('topic') == topic]

    def pass_at(self, now):
        self.clock.now = now
        self.sup._control_hold_pass()
        self.h.drain()


class QueueDispatch(_Sup):

    def test_a_held_ticket_is_not_dispatched_and_its_entry_stays(self):
        _run(self.h, self.script[:1])           # seed
        self.assertEqual(self.hold()['status'], hm.NEW)
        self.h.queue()
        self.assertIsNone(self.child())
        self.assertEqual(self.queued(), [TID])
        # The pause has not ended: still held.
        self.pass_at(self.clock.now + PAUSE - 1)
        with self.sup._state_lock:
            self.sup._consume_queue_locked()
        self.assertIsNone(self.child())
        # Ended: the queue pass dispatches it.
        self.pass_at(self.clock.now + 1)
        self.assertFalse(self.holds.is_held(TID))
        with self.sup._state_lock:
            self.sup._consume_queue_locked()
        self.sup._drain_offlock()
        self.assertIsNotNone(self.child())
        self.assertEqual(self.child()['step_id'], 'STEP_1')


class HeldReap(_Sup):

    def _to_exec(self):
        # seed, dispatch, appraise reaped, gate queued: exec is running.
        _run(self.h, self.script[:4])
        self.assertEqual(self.child()['step_id'], 'STEP_2')

    def test_a_reap_under_a_hold_is_put_off_and_runs_when_it_ends(self):
        self._to_exec()
        gen, pid = self.child()['generation'], self.child()['pid']
        self.hold()
        self.h.worker(ct.EXEC, 'PASS')
        # The worker was reaped; nothing advanced.
        self.assertIsNone(self.child())
        job = self.sup._control_hold_redrive.get(TID)
        self.assertEqual(job[0], 'reap')
        self.assertEqual((job[2], job[3]), (0, 'exit'))
        record = sup_mod._log_hold_mod.latest_exit_record(
            self.h.state_dir, TID, gen)
        self.assertEqual(record['action'], 'control-held: MODE_LOOSENED')
        # Kept in the hold file (a restart finds it).
        saved = json.loads(Path(hm.state_path(
            str(self.h.state_dir))).read_text())
        self.assertEqual(saved['deferred'][TID]['how'], 'reap')
        # Not past the pause: nothing.
        self.pass_at(self.clock.now + PAUSE - 1)
        self.assertIsNone(self.child())
        # The pause ends: the terminal check and the next step run.
        self.pass_at(self.clock.now + 1)
        self.assertIsNotNone(self.child())
        self.assertNotEqual(self.child()['pid'], pid)
        self.assertNotEqual(self.child()['step_id'], 'STEP_2')
        self.assertEqual(self.sup._control_hold_redrive, {})
        record = sup_mod._log_hold_mod.latest_exit_record(
            self.h.state_dir, TID, gen)
        self.assertEqual(record['action'], 'reconcile-pending')

    def test_a_put_off_reap_is_read_back_after_a_restart_as_a_replay(self):
        self._to_exec()
        gen = self.child()['generation']
        self.hold()
        self.h.worker(ct.EXEC, 'PASS')
        # A new process: the hold file and fleetd's own exit record.
        self.sup._control_holds = hm.ControlHolds(str(self.h.state_dir),
                                                  now=self.clock,
                                                  pause=PAUSE)
        self.sup._control_hold_redrive = {}
        self.sup._control_hold_load_deferred()
        self.assertEqual(self.sup._control_hold_redrive,
                         {TID: ('replay', gen, 0, 'exit')})
        self.assertTrue(self.sup._control_holds.is_held(TID))

    def test_a_running_worker_is_not_stopped(self):
        self._to_exec()
        pid = self.child()['pid']
        self.hold()
        self.pass_at(self.clock.now + 1)
        self.assertEqual(self.child()['pid'], pid)


class NextStepAndHoldReconcile(_Sup):

    def test_the_next_step_is_not_acted_on(self):
        _run(self.h, self.script[:1])
        self.hold()
        with self.sup._state_lock:
            acted = self.sup._act_on_next_step_locked(
                TID, None, None, str(self.h.log), '', '', 'test', {})
        self.assertFalse(acted)
        self.assertEqual(self.sup._control_hold_redrive,
                         {TID: ('reconcile',)})

    def test_a_contradiction_found_by_the_release_step_stops_the_spawn(self):
        _run(self.h, self.script[:1])
        real = self.sup._facts_release

        def release(tid=None):
            real(tid)
            self.hold()
        with mock.patch.object(self.sup, '_facts_release', release):
            self.h.queue()
        self.assertIsNone(self.child())
        # Queued: the entry stays for the queue pass, no job is put off.
        self.assertEqual(self.queued(), [TID])
        self.assertEqual(self.sup._control_hold_redrive, {})

    def test_the_hold_reconcile_skips_a_held_ticket(self):
        _run(self.h, self.script[:1])
        self.hold()
        asked = []
        with mock.patch.object(sup_mod, '_store_held_tickets',
                               return_value=[{'tid': TID}]), \
                mock.patch.object(sup_mod._gate_hold_mod, 'reconcile_hold',
                                  lambda *a, **k: asked.append(a)):
            self.sup._hold_reconcile_pass()
        self.assertEqual(asked, [])


class Pause(_Sup):

    def test_a_new_key_restarts_the_pause_bounded_by_twice(self):
        t0 = self.clock.now
        self.hold(value='auto')
        self.clock.now = t0 + 200
        self.hold(value='semi-auto')        # a new key: restarted
        self.assertEqual(self.holds.pause_end(TID), t0 + 200 + PAUSE)
        self.clock.now = t0 + 450
        self.hold(code=hm.PR_UNKNOWN, value=12)
        # Never past twice the pause from when it was set.
        self.assertEqual(self.holds.pause_end(TID), t0 + 2 * PAUSE)
        self.pass_at(t0 + 2 * PAUSE - 1)
        self.assertTrue(self.holds.is_held(TID))
        self.pass_at(t0 + 2 * PAUSE)
        self.assertFalse(self.holds.is_held(TID))

    def test_pr_unknown_pauses_in_auto(self):
        _run(self.h, self.script[:1])
        self.rec.pr_contradiction(TID, 'o/app', 12, 'feat/other',
                                  epoch=0, generation=3, step='STEP_4_6')
        with self.rec._lock:
            self.rec.index.ticket(TID).mode = 'auto'
        self.sup._control_hold_pass()
        self.h.drain()
        self.assertTrue(self.holds.is_held(TID))
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual(len(notes), 1)
        ext = notes[0]['ext']
        self.assertEqual((ext['code'], ext['evidence'], ext['paused'],
                          ext['mode'], ext['step'], ext['generation']),
                         (hm.PR_UNKNOWN, ['o/app', '12', 'feat/other'],
                          True, 'auto', 'STEP_4_6', 3))
        self.assertTrue(any(hm.PR_UNKNOWN in t
                            for _tid, t in self.rec.take_notices()))
        # The same pull request again is one key: nothing new.
        self.rec.pr_contradiction(TID, 'o/app', 12, 'feat/other')
        self.sup._control_hold_pass()
        self.h.drain()
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)

    def test_a_settled_pr_unknown_pair_is_queued_by_the_recorder(self):
        with self.rec._lock:
            facts = self.rec.index.ticket(TID)
        result = f.VerifyResult(f.PR_UNKNOWN, 'feat/other', 'develop',
                                'OPEN')
        self.rec._settle_pr(TID, facts.epoch, ('o/app', 12), result, 4,
                            'STEP_4_5', inactive_ok=True)
        found = self.rec.take_pr_contradictions()
        self.assertEqual([(c['repo'], c['number'], c['head'], c['step'])
                          for c in found],
                         [('o/app', 12, 'feat/other', 'STEP_4_5')])
        # Settled once: a second settle queues nothing.
        self.rec._settle_pr(TID, facts.epoch, ('o/app', 12), result, 4,
                            'STEP_4_5', inactive_ok=True)
        self.assertEqual(self.rec.take_pr_contradictions(), [])

    def test_class_loosened_does_not_pause_in_auto(self):
        _run(self.h, self.script[:1])
        base = {'epoch': 0, 'generation': 2, 'step': 'STEP_4'}
        with self.sup._facts_bracket_lock:
            self.sup._facts_contradiction(
                TID, hm.CLASS_LOOSENED, hm.evidence_class('simple'), 'auto',
                base)
        self.h.drain()
        self.assertFalse(self.holds.is_held(TID))
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual([(n['ext']['code'], n['ext']['paused'])
                          for n in notes], [(hm.CLASS_LOOSENED, False)])
        self.h.queue()
        self.assertIsNotNone(self.child())

    def test_f8c_six_keys_five_pauses_then_a_count_and_a_summary(self):
        for n in range(1, 7):
            self.rec.pr_contradiction(TID, 'o/app', n, 'feat/other')
        self.sup._control_hold_pass()
        self.h.drain()
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual([n['ext']['paused'] for n in notes], [True] * 5)
        counts = self.sup._facts_bracket_counts
        self.assertEqual((counts.get('pr_unknown_new'),
                          counts.get('pr_unknown_counted')), (5, 1))
        # The summary of the counted key is the pass's own note.
        summaries = self.notes(hm.TOPIC_SUMMARY)
        self.assertEqual([(s['ext']['code'], s['ext']['count'])
                          for s in summaries], [(hm.PR_UNKNOWN, 1)])
        # Five pauses, one bound: the ticket goes on by itself after it
        # (review of #1004: F8 did not show that it proceeds).
        self.pass_at(self.clock.now + 2 * PAUSE)
        self.assertFalse(self.holds.is_held(TID))
        _run(self.h, self.script[:1])
        self.h.queue()
        self.assertIsNotNone(self.child())


class Health(_Sup):

    def test_health_and_the_status_file_show_the_holds(self):
        self.hold()
        self.sup._facts_bracket_count('unwatched_lines', 2)
        self.sup._control_hold_defer_locked(TID)
        self.sup._facts_health()
        block = self.sup._health_state['control_facts']['holds']
        self.assertEqual([(h['tid'], h['code']) for h in block['held']],
                         [(TID, hm.MODE_LOOSENED)])
        self.assertEqual(block['held'][0]['remaining_secs'], PAUSE)
        self.assertEqual(block['unwatched_lines'], 2)
        self.assertEqual(block['brackets']['unwatched_lines'], 2)
        self.assertEqual(block['deferred'], [TID])
        self.assertEqual((block['keys'], block['pause_secs']), (1, PAUSE))
        status = json.loads(control_state.path(
            'facts-status', str(self.h.state_dir)).read_text())
        self.assertEqual(status['control_holds'], [
            {'tid': TID, 'code': hm.MODE_LOOSENED,
             'remaining_secs': PAUSE}])
        self.assertEqual(status['control_holds_total'], 1)


class FlagOff(unittest.TestCase):

    def test_nothing_is_built_or_checked(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=False) as h:
            self.assertIsNone(h.sup._control_holds)
            h.sup._control_hold_pass()
            with h.sup._state_lock:
                self.assertEqual(h.sup._control_held_locked(TID), '')
            _run(h, script[:5])
            self.assertEqual(h.sup._control_hold_redrive, {})
            self.assertNotIn('control_facts', h.sup._health_state)
            self.assertFalse(os.path.exists(
                hm.state_path(str(h.state_dir))))


# ── review of #1004, round 1 ────────────────────────────────────────────────


class ReapOwnBracket(_Sup):
    """A2/D1: a contradiction in the reaped worker's own bracket holds that
    reap: no next step, no post-dispatch item (the merge), no terminal."""

    def _to_review(self):
        _run(self.h, self.script[:8])
        self.assertEqual(self.child()['step_id'], 'STEP_4_6')

    def merges(self):
        return [e for e in self.h.events if 'auto_merge' in e]

    def test_a2_a_forged_line_in_step_4_6_holds_the_reap_and_its_merge(self):
        self._to_review()
        gen = self.child()['generation']
        merges = len(self.merges())
        self.h.worker(('GATE|gate|done|forged',), 'PASS')
        self.assertIsNone(self.child())
        self.assertTrue(self.holds.is_held(TID))
        job = self.sup._control_hold_redrive.get(TID)
        self.assertEqual(job[0], 'reap')
        self.assertTrue(job[1][sup_mod.BRACKET_DONE])
        self.assertEqual(len(self.merges()), merges)
        record = sup_mod._log_hold_mod.latest_exit_record(
            self.h.state_dir, TID, gen)
        self.assertEqual(record['action'],
                         'control-held: GATE_LINE_FORGED')
        # The pause ends: the reap's step and its merge run once (the
        # harness's post-spawn writes the review's verdict then).
        self.h.verdict = 'PASS'
        self.pass_at(self.clock.now + PAUSE)
        self.sup._drain_offlock()
        self.assertEqual(len(self.merges()), merges + 1)
        self.assertEqual(self.sup._control_hold_redrive, {})
        self.assertEqual(self.notes('unwatched-lines'), [])


class ReconcileJob(_Sup):
    """A2: the reconcile job of an ended pause queues the ticket directly;
    no restart of `FLEET_MAX_RESTARTS` is spent."""

    def _defer(self, value='auto'):
        self.hold(value=value, mode='manual')
        with self.sup._state_lock:
            self.sup._act_on_next_step_locked(
                TID, None, None, str(self.h.log), '', '', 'test', {})
        self.assertEqual(self.sup._control_hold_redrive,
                         {TID: ('reconcile',)})

    def test_two_pauses_queue_twice_and_spend_no_restart(self):
        _run(self.h, self.script[:1])
        with mock.patch.object(self.sup,
                               'reconcile_orphaned_tickets') as rec:
            for value in ('auto', 'semi-auto'):
                self._defer(value)
                self.pass_at(self.clock.now + PAUSE)
                self.assertEqual(self.queued(), [TID])
                self.assertEqual(self.sup._control_hold_redrive, {})
                entry = next(sup_mod._read_queue_entries(self.h.state_dir))
                self.assertEqual(entry['reason'], 'control-hold-resume')
                sup_mod._remove_consumed_entries(self.h.state_dir, {TID})
            self.assertFalse(rec.called)
        self.assertNotIn('fleet-restart', self.h.log.read_text())

    def test_a_gate_stopped_log_goes_to_the_reconcile(self):
        _run(self.h, self.script[:1])
        self._defer()
        self.h.add('META|gate-stop|fail|EXEC_NO_ARTIFACT')
        with mock.patch.object(self.sup,
                               'reconcile_orphaned_tickets') as rec:
            self.pass_at(self.clock.now + PAUSE)
        rec.assert_called_once_with(scope_tids=[TID])
        self.assertEqual(self.queued(), [])

    def test_a_stopped_ticket_is_left_alone(self):
        _run(self.h, self.script[:1])
        self._defer()
        with mock.patch.object(sup_mod, '_collect_stop_pinned_tids',
                               return_value={TID}), \
                mock.patch.object(self.sup,
                                  'reconcile_orphaned_tickets') as rec:
            self.pass_at(self.clock.now + PAUSE)
        self.assertFalse(rec.called)
        self.assertEqual(self.queued(), [])
        self.assertEqual(self.sup._control_hold_redrive, {})


class Liveness(_Sup):
    """A3, A4, C4: put-off jobs are taken up whenever their ticket is not
    paused, each on its own, and a failing one is kept."""

    def test_a3_a_job_of_a_ticket_not_paused_is_taken_up(self):
        # A restart between the hold file's save and the resume: the job
        # is read back, the ticket has no pause.
        _run(self.h, self.script[:1])
        with self.sup._state_lock:
            self.sup._control_hold_defer_locked(TID)
        self.assertFalse(self.holds.is_held(TID))
        self.pass_at(self.clock.now + 1)
        self.assertEqual(self.queued(), [TID])
        self.assertEqual(self.sup._control_hold_redrive, {})

    def test_a3_one_failing_resume_does_not_stop_the_others(self):
        _run(self.h, self.script[:1])
        with self.sup._state_lock:
            self.sup._control_hold_redrive['AAA-1'] = ('reconcile',)
            self.sup._control_hold_defer_locked(TID)
        real = self.sup._control_hold_requeue_locked

        def requeue(tid):
            if tid == 'AAA-1':
                raise OSError('boom')
            return real(tid)
        with mock.patch.object(self.sup, '_control_hold_requeue_locked',
                               requeue):
            self.pass_at(self.clock.now + 1)
        self.assertEqual(self.queued(), [TID])
        self.assertEqual(self.sup._control_hold_redrive,
                         {'AAA-1': ('reconcile',)})
        self.assertEqual(self.sup._control_hold_tries, {'AAA-1': 1})

    def test_a4_a_job_that_keeps_failing_is_kept_with_a_slow_retry(self):
        _run(self.h, self.script[:1])
        with self.sup._state_lock:
            self.sup._control_hold_defer_locked(TID)
        tried = []

        def requeue(tid):
            tried.append(tid)
            raise OSError('boom')
        with mock.patch.object(self.sup, '_control_hold_requeue_locked',
                               requeue), \
                mock.patch.object(self.sup, '_notify_control') as notify:
            for _ in range(self.sup.CONTROL_HOLD_RESUME_TRIES):
                self.pass_at(self.clock.now + 1)
            self.assertEqual(len(tried), 3)
            self.assertEqual(notify.call_count, 1)
            self.assertIn(TID, self.sup._control_hold_redrive)
            self.assertIn(TID, self.sup._control_hold_retry_at)
            self.sup._facts_health()
            block = self.sup._health_state['control_facts']['holds']
            self.assertEqual(block['resume_failed'], [TID])
            # Not again before the slow retry is due.
            self.pass_at(self.clock.now + 60)
            self.assertEqual(len(tried), 3)
            self.pass_at(self.clock.now
                         + sup_mod._log_hold_mod.REPLAY_RETRY_SECS)
            self.assertEqual(len(tried), 4)
            self.assertEqual(notify.call_count, 1)
        # It works again: done, and the retry is cleared.
        self.pass_at(self.clock.now
                     + sup_mod._log_hold_mod.REPLAY_RETRY_SECS)
        self.assertEqual(self.sup._control_hold_redrive, {})
        self.assertEqual(self.sup._control_hold_retry_at, {})
        self.assertEqual(self.queued(), [TID])

    def test_c4_a_job_of_a_ticket_with_a_live_worker_is_dropped(self):
        _run(self.h, self.script[:4])
        pid = self.child()['pid']
        with self.sup._state_lock:
            self.sup._control_hold_defer_locked(TID)
        self.pass_at(self.clock.now + 1)
        self.assertEqual(self.sup._control_hold_redrive, {})
        self.assertEqual(self.child()['pid'], pid)
        self.assertEqual(self.queued(), [])

    def _replay(self):
        _run(self.h, self.script[:4])
        gen = self.child()['generation']
        self.hold()
        self.h.worker(ct.EXEC, 'PASS')
        self.sup._control_holds = hm.ControlHolds(
            str(self.h.state_dir), now=self.clock, pause=PAUSE)
        self.holds = self.sup._control_holds
        self.sup._control_hold_redrive = {}
        self.sup._control_hold_load_deferred()
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'replay')
        return gen

    def test_c4_a_replay_after_a_restart_queues_and_never_advances(self):
        # Round 2 nit: the replay's reconcile is the direct re-queue (no
        # `fleet-reconcile.sh`, no restart of FLEET_MAX_RESTARTS spent).
        gen = self._replay()
        with mock.patch.object(self.sup,
                               'reconcile_orphaned_tickets') as rec:
            self.pass_at(self.clock.now + PAUSE)
        self.assertFalse(rec.called)
        self.assertIsNone(self.child())
        self.assertEqual(self.queued(), [TID])
        self.assertEqual(self.sup._control_hold_redrive, {})
        record = sup_mod._log_hold_mod.latest_exit_record(
            self.h.state_dir, TID, gen)
        self.assertEqual(record['action'], 'requeued: control-hold-resume')
        self.assertNotIn('fleet-restart', self.h.log.read_text())

    def test_c4_a_replay_over_a_gate_stopped_log_goes_to_the_reconcile(self):
        gen = self._replay()
        self.h.add('META|gate-stop|fail|EXEC_NO_ARTIFACT')
        with mock.patch.object(self.sup,
                               'reconcile_orphaned_tickets') as rec:
            self.pass_at(self.clock.now + PAUSE)
        rec.assert_called_once_with(scope_tids=[TID])
        self.assertIsNone(self.child())
        self.assertEqual(self.queued(), [])
        record = sup_mod._log_hold_mod.latest_exit_record(
            self.h.state_dir, TID, gen)
        self.assertEqual(record['action'], 'reconcile-attempted')


class LogHoldHandOff(_Sup):
    """C2, and the log hold's replay under a control hold."""

    def _to_implement(self):
        _run(self.h, self.script[:5])
        self.assertEqual(self.child()['step_id'], 'STEP_4')

    def test_c2_a_job_handed_to_the_log_hold_is_not_checked_again(self):
        self._to_implement()
        self.h.worker(('GATE|gate|done|forged',) + ct.IMPLEMENT, 'PASS')
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'reap')
        self.h.drain()
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)
        # The log is unreadable when the pause ends: the log hold takes
        # the job over.
        with mock.patch.object(self.sup, '_log_hold_reason_locked',
                               return_value='refused'):
            self.pass_at(self.clock.now + PAUSE)
        self.assertEqual(self.sup._control_hold_redrive, {})
        self.assertEqual(self.sup._log_hold_redrive[TID][0], 'reap')
        # The log is back: the replay advances and checks nothing again.
        self.sup._log_hold_resume(TID)
        self.h.drain()
        self.assertEqual(self.notes('unwatched-lines'), [])
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)
        self.assertIsNotNone(self.child())
        self.assertEqual(self.child()['step_id'], 'STEP_4_5')

    def test_the_log_hold_replay_goes_to_a_control_hold(self):
        self._to_implement()
        with mock.patch.object(self.sup, '_log_hold_reason_locked',
                               return_value='refused'):
            self.h.worker(ct.IMPLEMENT, 'PASS')
        self.assertEqual(self.sup._log_hold_redrive[TID][0], 'reap')
        self.hold()
        self.sup._log_hold_resume(TID)
        self.assertIsNone(self.child())
        self.assertEqual(self.sup._log_hold_redrive, {})
        job = self.sup._control_hold_redrive[TID]
        self.assertEqual(job[0], 'reap')
        self.assertTrue(job[1][sup_mod.BRACKET_DONE])
        self.pass_at(self.clock.now + PAUSE)
        self.assertEqual(self.child()['step_id'], 'STEP_4_5')

    def test_a_log_hold_reconcile_job_goes_to_a_control_hold(self):
        _run(self.h, self.script[:1])
        with self.sup._state_lock:
            self.sup._log_hold_defer_locked(TID)
        self.hold()
        with mock.patch.object(self.sup,
                               'reconcile_orphaned_tickets') as rec:
            self.sup._log_hold_resume(TID)
        self.assertFalse(rec.called)
        self.assertEqual(self.sup._control_hold_redrive,
                         {TID: ('reconcile',)})


class DeferredMergeUnderAHold(_Sup):

    def test_c1_a_paused_ticket_is_busy_for_the_deferred_merge(self):
        _run(self.h, self.script[:1])
        with self.sup._state_lock:
            self.assertEqual(self.sup._merge_deferred_busy_locked(TID), '')
        self.hold()
        with self.sup._state_lock:
            busy = self.sup._merge_deferred_busy_locked(TID)
        self.assertIn('control hold', busy)
        entry = {'first': self.clock.now, 'next': 0, 'delay': 1,
                 'generation': 1, 'log_file': str(self.h.log)}
        with mock.patch.object(self.sup, '_merge_deferred_stale',
                               return_value=''), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'run_auto_merge') as merge:
            self.assertFalse(self.sup._merge_deferred_try(
                TID, entry, self.clock.now))
        self.assertFalse(merge.called)


class PrItems(_Sup):

    def test_one_failing_item_does_not_lose_the_rest(self):
        _run(self.h, self.script[:1])
        self.rec.pr_contradiction(TID, 'o/app', 1, 'feat/a')
        self.rec.pr_contradiction(TID, 'o/app', 2, 'feat/b')
        real = self.holds.record
        calls = []

        def record(tid, code, evidence, **kw):
            calls.append(evidence)
            if len(calls) == 1:
                raise ValueError('boom')
            return real(tid, code, evidence, **kw)
        with mock.patch.object(self.holds, 'record', record):
            self.sup._control_hold_pass()
        self.h.drain()
        self.assertEqual(len(calls), 2)
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)

    def test_a_base_item_gets_the_base_sentence(self):
        _run(self.h, self.script[:1])
        self.rec.pr_contradiction(TID, 'o/app', 1, 'feat/a', detail='base')
        self.sup._control_hold_pass()
        texts = [t for _tid, t in self.rec.take_notices()]
        self.assertTrue(any('base is neither branch' in t for t in texts),
                        texts)


class StatusFile(_Sup):

    def test_written_once_when_nothing_changed(self):
        self.hold()
        writes = []
        real = sup_mod._worker_file.write_atomic_path

        def write(path, data, mode=0o644):
            if 'facts-status' in str(path) or str(path).endswith(
                    'control-facts-status.json'):
                writes.append(path)
            return real(path, data, mode=mode)
        with mock.patch.object(sup_mod._worker_file, 'write_atomic_path',
                               write):
            with mock.patch.object(sup_mod.os, 'getpid', return_value=1):
                self.sup._facts_status_last = None
                self.sup._control_hold_pass()
                self.sup._sync_health()
        self.assertEqual(len(writes), 1)


class PerCodeClearing(_Sup):
    """Each code's pause clears by itself through the supervisor's pass,
    and what it put off is taken up (review of #1004: this was tested at
    module level only, and through the supervisor for MODE_LOOSENED
    alone)."""

    def test_each_timed_code_clears_and_its_job_is_taken_up(self):
        _run(self.h, self.script[:1])
        cases = {hm.MODE_LOOSENED: hm.evidence_mode('auto'),
                 hm.GATE_LINE_FORGED: ('GATE', 'gate', 'done', 'STEP_4'),
                 hm.PR_UNKNOWN: hm.evidence_pr('o/app', 9, 'x'),
                 hm.CLASS_LOOSENED: hm.evidence_class('simple')}
        for code, evidence in cases.items():
            with self.subTest(code=code):
                result = self.holds.record(TID, code, evidence,
                                           mode='semi-auto')
                self.assertTrue(result['paused'])
                with self.sup._state_lock:
                    self.sup._act_on_next_step_locked(
                        TID, None, None, str(self.h.log), '', '', 'test', {})
                self.assertEqual(self.sup._control_hold_redrive,
                                 {TID: ('reconcile',)})
                self.pass_at(self.clock.now + PAUSE - 1)
                self.assertTrue(self.holds.is_held(TID))
                self.assertEqual(self.queued(), [])
                self.pass_at(self.clock.now + 1)
                self.assertFalse(self.holds.is_held(TID))
                self.assertEqual(self.sup._control_hold_redrive, {})
                self.assertEqual(self.queued(), [TID])
                sup_mod._remove_consumed_entries(self.h.state_dir, {TID})
        # The ticket goes on.
        self.h.queue()
        self.assertIsNotNone(self.child())


# ── the merge (D9) ──────────────────────────────────────────────────────────

class MergeBlock(_MergeBase):

    def _six(self):
        """Six pull requests of the ticket, each another branch's."""
        prs = [_pr(n) for n in range(12, 18)]
        log = self.head + prs
        self.rec.first_dispatch(MERGE_TID, 1,
                                self.env.obs(log[:2], whole=True))
        self.rec.drain_once()
        self.rec.reaped(MERGE_TID, 'STEP_4_5', 4,
                        self.env.obs(log, step='STEP_4_5', bracket=log))
        self.rec.drain_once()
        self.rec._pr_read = self.env.gh
        for n in range(12, 18):
            self.env.gh.answers[('o/app', n)] = _head(f'feat/other-{n}')
        self.log_path.write_text('\n'.join(log + _review(17)) + '\n')

    def test_f8c_the_sixth_capped_key_still_blocks_the_merge(self):
        self._six()
        for n in range(12, 18):
            code, _found = self.rec.verify_for_use(MERGE_TID, 'o/app', n)
            self.assertEqual(code, f.PR_UNKNOWN)
        found = self.rec.take_pr_contradictions()
        self.assertEqual([c['number'] for c in found], list(range(12, 18)))
        with tempfile.TemporaryDirectory() as tmp:
            holds = hm.ControlHolds(tmp, now=lambda: 5000.0, pause=PAUSE)
            results = [holds.record(MERGE_TID, hm.PR_UNKNOWN, hm.evidence_pr(
                c['repo'], c['number'], c['head']), mode='auto')
                for c in found]
            self.assertEqual([r['status'] for r in results],
                             [hm.NEW] * 5 + [hm.COUNTED])
            self.assertEqual([r['paused'] for r in results],
                             [True] * 5 + [False])
            # The sixth pair (COUNTED) is the one the review checked out.
            calls = len(self.env.gh.calls)
            result, gh = self.merge()
            self.assertEqual(result.status, orchestration.SKIPPED)
            self.assertEqual(gh.calls, [])
            self.assertEqual(len(self.env.gh.calls), calls)
            self.assertIn('|META|pr-auto-merge|skip|PR_UNKNOWN: PR 17 ',
                          self.text())
            # KNOWN: recorded again, still no merge.
            again = holds.record(MERGE_TID, hm.PR_UNKNOWN, hm.evidence_pr(
                found[-1]['repo'], found[-1]['number'], found[-1]['head']))
            self.assertEqual(again['status'], hm.KNOWN)
            result, gh = self.merge()
            self.assertEqual(gh.merges(), [])

    def _verified(self):
        self.ticket()
        self.env.gh.answers[('o/app', 12)] = _head(BRANCH)
        self.rec._verify_for_use(MERGE_TID, 'o/app', 12, 5, False)
        self.assertEqual(self.rec.take_pr_contradictions(), [])

    def test_a_base_mismatch_at_the_live_read_is_pr_unknown_evidence(self):
        self._verified()
        result, gh = self.merge(_Gh(base='main'))
        self.assertEqual(gh.merges(), [])
        found = self.rec.take_pr_contradictions()
        self.assertEqual([(c['repo'], c['number'], c['head'])
                          for c in found], [('o/app', 12, BRANCH)])
        # An unread base is not a contradiction (no pause), and no merge.
        result, gh = self.merge(_Gh(base=None))
        self.assertEqual(gh.merges(), [])
        self.assertEqual(self.rec.take_pr_contradictions(), [])

    def test_a_fork_at_the_live_read_is_queued_an_unread_one_is_not(self):
        self._verified()
        self.merge(_Gh(cross=True))
        self.assertEqual(len(self.rec.take_pr_contradictions()), 1)
        self.merge(_Gh(cross=None))
        self.assertEqual(self.rec.take_pr_contradictions(), [])

    def test_a_good_merge_queues_nothing(self):
        self._verified()
        result, gh = self.merge()
        self.assertEqual(len(gh.merges()), 1, self.text())
        self.assertEqual(self.rec.take_pr_contradictions(), [])


del _MergeBase    # not collected on its own here


if __name__ == '__main__':
    unittest.main()


class ReviewRound2(_Sup):
    """Review of #1004, round 2: R2-1 (a kept job never rewinds a
    ticket), R2-2 (a put-off decision is not lost), and the hand-off and
    replay nits."""

    def spawns(self):
        return [e['spawn'] for e in self.h.events if 'spawn' in e]

    def terminals(self):
        return [e for e in self.h.events if 'terminal' in e]

    def _reap_under_a_hold(self):
        _run(self.h, self.script[:4])           # exec (STEP_2) running
        self.assertEqual(self.child()['step_id'], 'STEP_2')
        gen = self.child()['generation']
        self.hold()
        self.h.worker(ct.EXEC, 'PASS')
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'reap')
        return gen

    def _fail_once(self):
        with mock.patch.object(self.sup, '_replay_held_reap_locked',
                               side_effect=OSError('boom')):
            self.pass_at(self.clock.now + PAUSE)
        self.assertFalse(self.holds.is_held(TID))
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'reap')

    def test_r2_1_a_queued_ticket_waits_for_its_kept_job(self):
        self._reap_under_a_hold()
        self._fail_once()
        before = self.spawns()
        # Something queues the ticket while the job is kept: the queue
        # pass must not dispatch it before the job has run.
        self.h.queue()
        self.assertIsNone(self.child())
        self.assertEqual(self.queued(), [TID])
        self.assertEqual(self.spawns(), before)
        # The retry runs the reap: the step after EXEC, once; the queue
        # entry added meanwhile is spent, not dispatched again later.
        self.pass_at(self.clock.now + 1)
        self.assertIsNotNone(self.child())
        nxt = self.child()['step_id']
        self.assertNotEqual(nxt, 'STEP_2')
        self.assertEqual(self.spawns(), before + [nxt])
        self.assertEqual(self.queued(), [])
        self.assertEqual(self.sup._control_hold_redrive, {})

    def test_r2_1_a_reap_job_of_a_ticket_that_moved_on_is_dropped(self):
        gen = self._reap_under_a_hold()
        self._fail_once()
        before = self.spawns()
        # The ticket was dispatched on while the job waited (the stored
        # position is a later step): the kept reap would rewind it.
        sup_mod._store_record_position(str(self.h.state_dir), TID,
                                       'STEP_4_5')
        self.pass_at(self.clock.now + 1)
        self.assertIsNone(self.child())
        self.assertEqual(self.spawns(), before)
        self.assertEqual(self.sup._control_hold_redrive, {})
        record = sup_mod._log_hold_mod.latest_exit_record(
            self.h.state_dir, TID, gen)
        self.assertTrue(record['action'].startswith('skipped: stale'),
                        record['action'])

    def test_r2_1_a_reap_job_older_than_the_last_reap_is_dropped(self):
        self._reap_under_a_hold()
        self._fail_once()
        before = self.spawns()
        self.sup._last_reaped_generation[TID] = (
            self.sup._control_hold_redrive[TID][1]['generation'] + 1)
        self.pass_at(self.clock.now + 1)
        self.assertIsNone(self.child())
        self.assertEqual(self.spawns(), before)
        self.assertEqual(self.sup._control_hold_redrive, {})

    def _to_review(self):
        _run(self.h, self.script[:8])
        self.assertEqual(self.child()['step_id'], 'STEP_4_6')

    def _review_reaped_with_a_hold_during_the_merge(self, decision):
        # `route_pr_feedback`: the review passed (next_step, under the
        # lock), then the feedback check's answer gives `decision` (the
        # settle after the off-lock items).
        passed = sup_mod._phase_mod._advance('STEP_5', 'pr-review passed')
        self._to_review()
        merge = orchestration.run_auto_merge
        feedback = orchestration.run_pr_feedback_check
        ran = []

        def held(real):
            def run(*a, **kw):
                # The hold is set while the post-dispatch items (the merge,
                # the feedback check) run off the lock.
                ran.append(real)
                self.hold()
                return real(*a, **kw)
            return run
        with mock.patch.object(orchestration, 'run_auto_merge',
                               held(merge)), \
                mock.patch.object(orchestration, 'run_pr_feedback_check',
                                  held(feedback)), \
                mock.patch.object(sup_mod._phase_mod, 'route_pr_feedback',
                                  side_effect=[passed, decision]):
            self.h.worker((), 'PASS')
            self.sup._drain_offlock()
        self.assertTrue(ran)
        self.assertIsNone(self.child())
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'next')

    def test_r2_2_a_terminal_decision_is_finalized_once_after_the_pause(self):
        self._review_reaped_with_a_hold_during_the_merge(
            sup_mod._phase_mod._terminal(0, '', 'pipeline complete'))
        spawns = self.spawns()
        self.assertEqual(self.terminals(), [])
        # Kept in the hold file as a reconcile job (a restart reads that).
        saved = json.loads(Path(hm.state_path(
            str(self.h.state_dir))).read_text())
        self.assertEqual(saved['deferred'][TID], {'how': 'reconcile'})
        self.pass_at(self.clock.now + PAUSE)
        self.sup._drain_offlock()
        self.assertEqual(len(self.terminals()), 1)
        self.assertEqual(self.terminals()[0]['terminal'], 0)
        # No respawn of the finished review, nothing queued.
        self.assertEqual(self.spawns(), spawns)
        self.assertIsNone(self.child())
        self.assertEqual(self.queued(), [])
        self.assertEqual(self.sup._control_hold_redrive, {})
        self.pass_at(self.clock.now + PAUSE)
        self.assertEqual(len(self.terminals()), 1)

    def test_r2_2_an_advance_decision_dispatches_its_step_once(self):
        self._review_reaped_with_a_hold_during_the_merge(
            sup_mod._phase_mod._advance('STEP_5', 'pr-review passed'))
        spawns = self.spawns()
        self.pass_at(self.clock.now + PAUSE)
        self.sup._drain_offlock()
        self.assertEqual(self.spawns(), spawns + ['STEP_5'])
        self.assertEqual(self.child()['step_id'], 'STEP_5')

    def test_r2_2_a_put_off_step_is_dispatched_when_the_pause_ends(self):
        # A contradiction found by the release step of a reap-driven
        # dispatch: the step itself is put off, not a reconcile.
        self._reap_under_a_hold()
        self.pass_at(self.clock.now + PAUSE)
        before = self.child()['step_id']
        real = self.sup._facts_release
        calls = []

        def release(tid=None):
            real(tid)
            calls.append(tid)
            if len(calls) == 2:
                # The reap's own release found nothing; the release of the
                # dispatch it leads to finds the contradiction.
                self.hold(value='semi-auto', mode='manual')
        with mock.patch.object(self.sup, '_facts_release', release):
            self.h.worker((), 'PASS')
        self.assertIsNone(self.child())
        job = self.sup._control_hold_redrive.get(TID)
        self.assertEqual(job[0], 'step')
        self.assertNotEqual(job[2]['step_id'], before)
        spawns = self.spawns()
        self.pass_at(self.clock.now + PAUSE)
        self.sup._drain_offlock()
        self.assertIsNotNone(self.child())
        self.assertEqual(self.spawns(), spawns + [job[2]['step_id']])
        self.assertEqual(self.queued(), [])
        self.assertEqual(self.sup._control_hold_redrive, {})

    def test_a_reap_job_replaces_a_handed_over_reconcile(self):
        _run(self.h, self.script[:1])
        with self.sup._state_lock:
            self.sup._control_hold_defer_locked(TID)
            self.sup._control_hold_defer_locked(
                TID, ('reap', {'generation': 1}, 0, 'exit'))
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'reap')
        with self.sup._state_lock:
            self.sup._control_hold_defer_locked(TID)
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'reap')


class ReviewRound3(_Sup):
    """Review of #1004, round 3: R3-1 (a queued ticket keeps its put-off
    decision), R3-2 (a half start is the flag off), R3-3 (a queue entry
    is spent after the off-lock drain) and the nits."""

    spawns = ReviewRound2.spawns
    terminals = ReviewRound2.terminals
    _reap_under_a_hold = ReviewRound2._reap_under_a_hold
    _fail_once = ReviewRound2._fail_once
    _to_review = ReviewRound2._to_review
    _review_reaped_with_a_hold_during_the_merge = (
        ReviewRound2._review_reaped_with_a_hold_during_the_merge)

    def _finalize_writes_the_outcome(self):
        """As `pipeline-finalize.sh` does: a finished ticket's log ends in
        its outcome line (the harness only records the call)."""
        real = orchestration.finalize_terminal

        def finalize(*a, **kw):
            found = real(*a, **kw)
            if a[2] == 0:
                self.h.add('META|outcome|done|completed')
            return found
        return mock.patch.object(orchestration, 'finalize_terminal',
                                 finalize)

    def add_entry(self, reason='dispatched'):
        """A queue entry, with no queue pass (as another process adds
        one)."""
        qfile = (self.h.state_dir
                 / f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        with open(qfile, 'a') as fh:
            fh.write(json.dumps({'tid': TID, 'reason': reason,
                                 'queued_at': ct.TS}) + '\n')

    def consume(self):
        with self.sup._state_lock:
            self.sup._consume_queue_locked()
        self.sup._drain_offlock()

    def test_r3_1_a_queued_ticket_keeps_its_terminal_decision(self):
        real_hold = self.hold

        def hold_and_queue(*a, **kw):
            if not self.queued():
                self.add_entry()
            return real_hold(*a, **kw)
        with mock.patch.object(self, 'hold', hold_and_queue):
            self._review_reaped_with_a_hold_during_the_merge(
                sup_mod._phase_mod._terminal(0, '', 'pipeline complete'))
        self.assertEqual(self.queued(), [TID])
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'next')
        spawns = self.spawns()
        # The queue pass waits for the job while the pause lasts.
        self.consume()
        self.assertEqual(self.spawns(), spawns)
        with self._finalize_writes_the_outcome():
            self.pass_at(self.clock.now + PAUSE)
            self.sup._drain_offlock()
            self.consume()
        self.assertEqual(len(self.terminals()), 1)
        self.assertEqual(self.spawns(), spawns)
        self.assertIsNone(self.child())
        self.assertEqual(self.sup._control_hold_redrive, {})
        self.pass_at(self.clock.now + PAUSE)
        self.consume()
        self.assertEqual(len(self.terminals()), 1)
        self.assertEqual(self.spawns(), spawns)

    def test_r3_1_a_finalized_decision_is_not_finalized_again(self):
        self._review_reaped_with_a_hold_during_the_merge(
            sup_mod._phase_mod._terminal(0, '', 'pipeline complete'))
        with mock.patch.object(sup_mod, '_notify_gate_stop',
                               side_effect=OSError('boom')), \
                mock.patch('sys.stderr'):
            self.pass_at(self.clock.now + PAUSE)
        self.assertEqual(len(self.terminals()), 1)
        self.assertEqual(self.sup._control_hold_redrive, {})
        for _ in range(3):
            self.pass_at(self.clock.now + PAUSE)
        self.assertEqual(len(self.terminals()), 1)

    def test_r3_2_a_half_start_is_the_flag_off(self):
        _run(self.h, self.script[:1])           # seed
        with self.sup._state_lock:
            self.sup._control_hold_defer_locked(TID)
        # A new process: the hold file has the job; a later start step
        # fails.
        self.sup.control_facts_stop()
        self.sup._facts = None
        self.sup._control_holds = None
        self.sup._control_hold_redrive = {}
        with mock.patch.object(self.sup, '_facts_start_tickets',
                               side_effect=OSError('boom')), \
                mock.patch('sys.stderr'):
            self.assertIsNone(self.sup.control_facts_start(threaded=False))
        self.h.rec = None
        self.assertIsNone(self.sup._control_holds)
        self.assertEqual(self.sup._control_hold_redrive, {})
        # The queue pass dispatches the ticket.
        self.h.queue()
        self.assertIsNotNone(self.child())
        self.assertEqual(self.queued(), [])

    def test_r3_3_an_entry_is_spent_after_the_off_lock_drain(self):
        _run(self.h, self.script[:5])           # implement (STEP_4) running
        self.assertEqual(self.child()['step_id'], 'STEP_4')
        self.hold()
        self.h.worker(ct.IMPLEMENT, 'PASS')
        self.assertIsNone(self.child())
        self.assertEqual(self.sup._control_hold_redrive[TID][0], 'reap')
        self.add_entry()
        # The replayed reap reads the worker's result again (the harness
        # writes it from `verdict`).
        self.h.verdict = 'PASS'
        before = self.spawns()
        offlock = []
        real = self.sup._run_offlock_job

        def run(job):
            offlock.append(job['tid'])
            # The worker is not started yet: the entry is still there.
            self.assertIsNone(self.child())
            return real(job)
        with mock.patch.object(self.sup, '_run_offlock_job', run):
            self.pass_at(self.clock.now + PAUSE)
        self.assertEqual(offlock, [TID])
        self.assertIsNotNone(self.child())
        nxt = self.child()['step_id']
        self.assertEqual(self.spawns(), before + [nxt])
        self.assertEqual(self.queued(), [])
        self.consume()
        self.assertEqual(self.spawns(), before + [nxt])

    def test_the_job_wait_line_is_not_a_control_hold_and_is_said_again(self):
        self._reap_under_a_hold()
        self._fail_once()
        self.sup._control_hold_told.discard(TID)
        self.add_entry()
        with mock.patch('builtins.print') as out:
            self.consume()
        said = ' '.join(str(c.args[0]) for c in out.call_args_list)
        self.assertIn('a job a control hold put off is still to run', said)
        self.assertNotIn('control hold (', said)
        # The job runs: the next deferring line is said again.
        self.pass_at(self.clock.now + 1)
        self.assertNotIn(TID, self.sup._control_hold_told)

    def test_a_ticket_with_a_job_is_busy_for_the_hold_reconcile(self):
        self._reap_under_a_hold()
        self._fail_once()
        probed = []
        with mock.patch.object(sup_mod, '_store_held_tickets',
                               return_value=[{'tid': TID, 'hold_id': 1}]), \
                mock.patch.object(sup_mod._gate_hold_mod, 'reconcile_hold',
                                  side_effect=lambda *a, **k:
                                  probed.append(a) or None):
            self.sup._hold_reconcile_pass()
        self.assertEqual(probed, [])

    def test_a_ticket_with_a_job_is_busy_for_the_log_hold_resume(self):
        self._reap_under_a_hold()
        self._fail_once()
        job = self.sup._control_hold_redrive[TID]
        before = self.spawns()
        with self.sup._state_lock:
            self.sup._log_hold_redrive[TID] = ('reconcile',)
        with mock.patch.object(self.sup, 'reconcile_orphaned_tickets') as rc:
            self.assertTrue(self.sup._log_hold_resume_once(TID))
        rc.assert_not_called()
        self.assertEqual(self.spawns(), before)
        self.assertEqual(self.sup._control_hold_redrive[TID], job)
