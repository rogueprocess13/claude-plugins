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
