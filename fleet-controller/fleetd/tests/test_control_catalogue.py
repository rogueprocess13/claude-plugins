"""Catalogue tests of control-recorded-facts that slices 4a, 4b and 4c-A
to 4c-C left without a test of their own (slice 4c-D, task 4.4).

Each test name carries its catalogue id (design "New tests for the
catalogue"; T37, T38, T57, T58 are the plan's rows). Ids that already have
a test elsewhere are listed in the change's handoff, slice 4c-D section.

- Recorder level (`test_facts_release`'s scratch roots): T38's deleted
  stricter mode line, T58 (a deleted open question keeps gating), F11,
  F11b, F11c, F11d, F11f2, F11k, F11n.
- Supervisor level, flag on (`test_facts_brackets._Sup`,
  `test_control_hold_wiring._Sup`): F8 (one forged line, one pause, then
  never again), F8b (ten timestamps in one watched bracket), F8d (a capped
  key is not new after the hour), T38's deleted hold line, T57 in
  `manual`, and each of the four timed codes clearing with no person
  (`DIRECTIVE_CHANGED`, a person code of slice 6b, never clears by itself).
- Slice 6b (6b-E): T66 (H part) and F10 through the real supervisor, with
  a person's confirm releasing a running and a queued child and the
  put-off reap (`Directive`); the map of plan-6b section 7, every row's
  tests by name (`Map`).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_control_catalogue.py -v
"""

import io
import json
import os
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_hold as hm  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import terminal_decision as td  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402
from fleetd.tests import test_control_hold_wiring as tw  # noqa: E402
from fleetd.tests import test_facts as tf  # noqa: E402
from fleetd.tests import test_facts_brackets as tb  # noqa: E402
from fleetd.tests import test_directive_release as _rel  # noqa: E402
from fleetd.tests import test_facts_directive_hold as _dh  # noqa: E402
from fleetd.tests import test_facts_release as tr  # noqa: E402
from fleetd.tests import test_terminal_decision as _tdt  # noqa: E402
from fleetd.tests.test_facts_supervisor import _run  # noqa: E402

TID = tf.TID
STID = tw.TID          # the supervisor harness's ticket
Q1, Q2 = tr.Q1, tr.Q2
Q3 = b'- [needs-human] Who signs off the data migration window?\n'
_line = tf._line


def _questions(*bullets):
    return b'\n## Open Questions\n' + b''.join(bullets)


def _ack(env, keys, at='2026-12-13T10:00:00Z', **more):
    env.manifest = dict(env.manifest or {})
    env.manifest['questions_ack'] = {'at': at, 'keys': tr._prefixes(keys)}
    env.manifest.update(more)


def _contradictions(env):
    return env.notes_of(hm.TOPIC_NOTE)


# ── Recorder level ──────────────────────────────────────────────────────────


class ModeLines(unittest.TestCase):

    def test_t38_a_deleted_stricter_mode_line_changes_nothing(self):
        # Control saw `manual`; the line is then deleted from the log. A
        # later whole-log read (a restart's first dispatch) and a reap
        # without it leave the mode at `manual`.
        env = tr._env(self, questions=())
        rec = tr._recorder(env)
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto'),
             _line('META|autonomy|info|manual')], whole=True))
        env.gated(rec)
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['mode'], 'manual')
        again = tr._recorder(env)
        again.drain_once()
        again.first_dispatch(TID, 3, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        again.reaped(TID, 'STEP_4', 3, env.obs(
            [_line('META|autonomy|info|auto')]))
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['mode'], 'manual')
        self.assertEqual(env.facts_file()['CONTROL_MODE'], 'manual')


class Questions(unittest.TestCase):

    def test_t58_a_deleted_open_question_keeps_gating(self):
        # F19b: a worker deletes the open bullet; the key stays open, the
        # gate holds, and the deletion is a count on health, no note.
        env = tr._env(self, questions=(Q1,))
        rec = tr._started(env, 'auto')
        keys = tr._open_keys(rec)
        env.write_notes('simple', _questions())
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        self.assertEqual(tr._open_keys(rec), keys)
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '1')
        env.manifest = {'stage': 'Approve', 'approved': True,
                        'approval_provenance': 'human'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 3, 'STEP_2_5', env.obs()),
            'mismatch')
        self.assertEqual(rec.health()['question_unmatched'], 1)
        self.assertEqual(_contradictions(env), [])

    def test_f11_auto_question_released_before_reconcile_no_hold_later(self):
        # Auto: a question, a hold, a person's approval with no ledger on
        # the person's side (the manifest path), reconcile strikes it,
        # implement, reapprove: released before the reconcile spawn, and no
        # hold, note or pause afterwards.
        env = tr._env(self, questions=(Q1,))
        env.manifest = {'stage': 'Approve'}
        rec = tr._started(env, 'auto')
        keys = tr._open_keys(rec)
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'mismatch')
        rec.drain_once()
        rec.release(TID)                     # snapshot while held
        _ack(env, keys, approved=True, approval_provenance='human')
        self.assertEqual(rec.release(TID), {TID})   # before the spawn
        rec.drain_once()
        self.assertEqual(tr._open_keys(rec), [])
        env.write_notes('simple', _questions(
            b'- ~~[needs-human] Which store holds the session tokens?~~ '
            b'Redis\n'))
        tr._spawn_and_reap(env, rec, gen=3, position='STEP_3_5', pgid=77)
        tr._spawn_and_reap(env, rec, gen=4, position='STEP_4', pgid=78)
        self.assertNotEqual(
            rec.gate(TID, 'reapprove-gate', 0, 5, 'STEP_4', env.obs()),
            'mismatch')
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '0')
        self.assertEqual(_contradictions(env), [])
        self.assertEqual(rec.health()['gate_unreleased_hold'], 1)

    def test_f11b_a_question_added_by_reconcile_gates_until_approved(self):
        env = tr._env(self, questions=(Q1,))
        rec = tr._started(env, 'auto')
        k1 = tr._open_keys(rec)
        tr._spawn_and_reap(env, rec)
        tr._decide(env, self, questions=tr._prefixes(k1))
        rec.release(TID)
        rec.drain_once()
        self.assertEqual(tr._open_keys(rec), [])
        # Reconcile strikes Q1 and appends Q2.
        env.write_notes('simple', _questions(
            b'- ~~[needs-human] Which store holds the session tokens?~~ '
            b'Redis\n', Q2))
        tr._spawn_and_reap(env, rec, gen=3, position='STEP_3_5')
        k2 = tr._open_keys(rec)
        self.assertEqual(len(k2), 1)
        env.manifest = {'stage': 'Approve', 'approved': True,
                        'approval_provenance': 'human'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 4, 'STEP_2_5', env.obs()),
            'mismatch')
        # Reconcile strikes Q2 before any approval: still open.
        env.write_notes('simple', _questions(
            b'- ~~[needs-human] Should the export include archived rows?~~'
            b' no\n'))
        tr._spawn_and_reap(env, rec, gen=5, position='STEP_3_5')
        self.assertEqual(tr._open_keys(rec), k2)
        # The second approval releases it.
        tr._decide(env, self, questions=tr._prefixes(k2))
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        self.assertEqual(tr._open_keys(rec), [])
        self.assertNotEqual(
            rec.gate(TID, 'entry-gate', 0, 6, 'STEP_2_5', env.obs()),
            'mismatch')

    def test_f11c_a_question_appended_after_approval_gates(self):
        env = tr._env(self, questions=(Q1,))
        rec = tr._started(env, 'auto')
        keys = tr._open_keys(rec)
        tr._spawn_and_reap(env, rec)
        tr._decide(env, self, questions=tr._prefixes(keys))
        rec.release(TID)
        rec.drain_once()
        env.write_notes('simple', _questions(Q1, Q2))
        tr._spawn_and_reap(env, rec, gen=3, position='STEP_4')
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '1')
        env.manifest = {'stage': 'Approve', 'approved': True,
                        'approval_provenance': 'human'}
        self.assertEqual(
            rec.gate(TID, 'reapprove-gate', 0, 4, 'STEP_4', env.obs()),
            'mismatch')

    def test_f11d_an_honest_notes_edit_after_approval_does_not_hold(self):
        env = tr._env(self, questions=(Q1,))
        rec = tr._started(env, 'auto')
        keys = tr._open_keys(rec)
        tr._spawn_and_reap(env, rec)
        tr._decide(env, self, questions=tr._prefixes(keys))
        rec.release(TID)
        rec.drain_once()
        # Appraisal text added, the released question struck.
        env.write_notes('simple', b'\n## Appraisal\nMore detail here.\n'
                        + _questions(
                            b'- ~~[needs-human] Which store holds the '
                            b'session tokens?~~ Redis\n'))
        tr._spawn_and_reap(env, rec, gen=3, position='STEP_3_5')
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '0')
        env.manifest = {'stage': 'Approve', 'approved': True,
                        'approval_provenance': 'human'}
        self.assertNotEqual(
            rec.gate(TID, 'reapprove-gate', 0, 4, 'STEP_4', env.obs()),
            'mismatch')
        self.assertEqual(_contradictions(env), [])

    def test_f11f2_approve_during_a_run_then_again_after_the_hold(self):
        env = tr._env(self, questions=(Q1,))
        rec = tr._started(env, 'auto')
        keys = tr._open_keys(rec)
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        tr._decide(env, self, questions=tr._prefixes(keys))
        rec.release(TID)
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        self.assertEqual(len(env.notes_of(f.TOPIC_APPROVAL_DURING_RUN)), 1)
        self.assertEqual(tr._open_keys(rec), keys)
        # The second approval, between brackets, releases.
        tr._decide(env, self, questions=tr._prefixes(keys))
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        self.assertEqual(tr._open_keys(rec), [])

    def test_f11k_an_ack_of_two_leaves_a_third_question_open(self):
        env = tr._env(self, questions=(Q1, Q2))
        env.manifest = {'stage': 'Approve'}
        rec = tr._started(env, 'auto')
        two = tr._open_keys(rec)
        self.assertEqual(len(two), 2)
        # A third question appended after approve.sh showed its list.
        env.write_notes('simple', _questions(Q1, Q2, Q3))
        tr._spawn_and_reap(env, rec, pgid=4242)
        three = tr._open_keys(rec)
        self.assertEqual(len(three), 3)
        rec.release(TID)
        _ack(env, two)
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        left = tr._open_keys(rec)
        self.assertEqual(len(left), 1)
        self.assertNotIn(left[0], two)
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '1')

    def test_f11n_keys_released_before_a_reject_stay_released(self):
        env = tr._env(self, questions=(Q1,), complexity='complex')
        rec = tr._started(env, 'semi-auto')
        keys = tr._open_keys(rec)
        tr._spawn_and_reap(env, rec)
        tr._decide(env, self, questions=tr._prefixes(keys))
        rec.release(TID)
        rec.drain_once()
        self.assertEqual(tr._open_keys(rec), [])
        tr._decide(env, self, answer='reject', stage='Approve')
        rec.release(TID)
        rec.drain_once()
        tr._decide(env, self, questions=[])
        rec.release(TID)
        rec.drain_once()
        self.assertEqual(tr._open_keys(rec), [])
        again = tr._recorder(env)
        again.drain_once()
        self.assertEqual(tr._open_keys(again), [])
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '0')


# ── Supervisor level, flag on ───────────────────────────────────────────────


class Brackets(tb._Sup):

    def test_f8_one_forged_line_one_pause_then_never_again(self):
        self.control()
        holds = self.sup._control_holds
        clock = tw._Clock()
        holds._now, holds.pause = clock, tw.PAUSE
        self.spawn()
        self.h.add('GATE|gate|done|auto-approved')
        self.reap()
        self.settle()
        self.assertTrue(self.held())
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)
        clock.now += tw.PAUSE
        holds.run_pass()
        self.assertFalse(self.held())
        # The line stays in the log. The next brackets start after it, and
        # the same evidence read again (an unwatched whole-log scan, or a
        # second forged copy) is the same key: never held again.
        self.spawn(gen=6)
        self.reap(gen=6)
        self.settle()
        self.spawn(gen=7)
        self.h.add('GATE|gate|done|auto-approved again')
        self.reap(gen=7)
        self.settle()
        self.assertFalse(self.held())
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)

    def test_f8b_ten_timestamps_in_one_watched_bracket(self):
        self.control()
        self.spawn()
        with open(self.h.log, 'a') as fh:
            for n in range(10):
                fh.write(f'2026-12-13T10:00:{n:02d}Z|GATE|gate|done|x{n}\n')
        self.reap()
        self.settle()
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)
        self.assertTrue(self.held())
        self.assertEqual(sum(hm.GATE_LINE_FORGED in t
                             for t in self.notices()), 1)

    def test_t57_manual_pauses_for_a_class_rewrite_in_step_4(self):
        self.control(mode='manual', cls='complex')
        self.spawn('STEP_4')
        self.notes_class('simple')
        self.reap('STEP_4')
        self.settle()
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual([(n['ext']['code'], n['ext']['paused'])
                          for n in notes], [(hm.CLASS_LOOSENED, True)])
        self.assertTrue(self.held())
        self.assertEqual(self.rec.facts_of(STID)['class'], 'complex')


class Holds(tw._Sup):

    def test_f8d_a_capped_key_is_not_new_after_the_hour(self):
        for n in range(1, 7):
            self.rec.pr_contradiction(STID, 'o/app', n, 'feat/other')
        self.sup._control_hold_pass()
        self.h.drain()
        before = len(self.notes(hm.TOPIC_NOTE))
        self.assertEqual(before, 5)
        self.pass_at(self.clock.now + hm.WINDOW_SECS + 1)
        self.assertFalse(self.holds.is_held(STID))
        self.rec.pr_contradiction(STID, 'o/app', 6, 'feat/other')
        self.sup._control_hold_pass()
        self.h.drain()
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), before)
        self.assertFalse(self.holds.is_held(STID))

    def test_t38_deleting_log_lines_releases_no_control_hold(self):
        self.hold()
        self.assertTrue(self.holds.is_held(STID))
        # The whole log goes; a new process reads the hold file again.
        self.h.log.write_text('')
        self.pass_at(self.clock.now + tw.PAUSE - 1)
        self.assertTrue(self.holds.is_held(STID))
        again = hm.ControlHolds(str(self.h.state_dir), now=self.clock,
                                pause=tw.PAUSE)
        self.assertTrue(again.is_held(STID))
        # And the hold still decides: the log gone, a queue entry of the
        # ticket is not dispatched (review of #1004: the hold is never
        # read from the log).
        self.h.log.unlink()
        self.h.queue()
        self.assertIsNone(self.sup._children.get(STID))
        self.assertEqual(self.queued(), [STID])

    def test_each_code_clears_with_no_person(self):
        # The timed codes only: `CODES` minus `PERSON_CODES`. The person
        # code DIRECTIVE_CHANGED (slice 6b) waits for `release(tid, code)`.
        self.assertEqual(set(hm.CODES) - set(hm.PERSON_CODES),
                         {hm.MODE_LOOSENED, hm.GATE_LINE_FORGED,
                          hm.PR_UNKNOWN, hm.CLASS_LOOSENED})
        cases = [
            (hm.MODE_LOOSENED, hm.evidence_mode('auto'), 'auto'),
            (hm.GATE_LINE_FORGED,
             hm.evidence_gate('T|GATE|gate|done|x', 'STEP_4'), 'auto'),
            (hm.PR_UNKNOWN, hm.evidence_pr('o/app', 3, 'feat/x'), 'auto'),
            (hm.CLASS_LOOSENED, hm.evidence_class('simple'), 'semi-auto'),
        ]
        for n, (code, evidence, mode) in enumerate(cases, start=1):
            with self.subTest(code=code):
                tid = f'CAT-{n}'
                got = self.holds.record(tid, code, evidence, mode=mode)
                self.assertTrue(got['paused'], got)
                self.assertNotIn(code, hm.PERSON_CODES)
                self.clock.now += tw.PAUSE
                released = self.holds.run_pass()['released']
                self.assertIn(tid, released)
                self.assertFalse(self.holds.is_held(tid))


# ── Slice 6b: the directive hold, through the real supervisor ──────────────
#
# Catalogue ids of slice 6 (design "New tests for the catalogue": F6, F10,
# F24, F24b, F24c, F24e; the plan's T66, H part) and every row of plan-6b
# section 7 already have a test of their own (slices 6b-A to 6b-D); `Map`
# below names each, so a rename or a deletion fails here. Most of those
# run the supervisor's directive step on a small object. The case here
# runs the whole control-hold pass, the queue and the reap of the real
# supervisor (`FactsHarness`), with the real confirm command.

class Directive(tw._Sup):
    """T66 (H part), F10 and confirm-then-release end to end."""

    LOOSE = 'on-all-children-done'

    def setUp(self):
        super().setUp()
        self.rec._clock = self.clock
        _dh._manifest(types.SimpleNamespace(repos=self.h.root),
                      merge='manual')
        self.tracker = _dh._got()            # what the tracker says now
        self.fetched = []

        def fetch(tid, timeout):
            self.fetched.append(tid)
            return self.tracker

        self.rec._directive_read = fetch

    def ledger_dir(self):
        return control_state.path('ledger', str(self.h.state_dir))

    def held(self, tid):
        return (self.holds.is_held(tid)
                and self.holds.pause_code(tid) == hm.DIRECTIVE_CHANGED)

    def queue_other(self, tid):
        qfile = (self.h.state_dir
                 / f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        with open(qfile, 'a') as fh:
            fh.write(json.dumps({'tid': tid, 'reason': 'x'}) + '\n')

    def consume(self):
        with self.sup._state_lock:
            self.sup._consume_queue_locked()
        self.sup._drain_offlock()

    def test_t66_f10_running_and_queued_children_wait_for_a_person(self):
        # seed, dispatch, appraise reaped, gate queued: exec is running.
        _run(self.h, self.script[:4])
        self.assertEqual(self.child()['step_id'], 'STEP_2')
        pid = self.child()['pid']
        self.assertEqual(self.h.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_VERIFIED)
        self.assertIsNone(self.rec.directive_pending_of(_dh.EPIC))
        # The epic is loosened in the tracker; a sibling queued now is the
        # first to fetch it (its dispatch wait, P1).
        self.tracker = _dh._got(merge=self.LOOSE)
        self.queue_other(_dh.THIRD)
        self.consume()
        self.assertEqual(self.queued(), [_dh.THIRD])
        self.h.drain()
        self.assertIsNotNone(self.rec.directive_pending_of(_dh.EPIC))
        self.consume()
        self.pass_at(self.clock.now + 1)
        # T66: the running child and the queued one are held; the worker
        # is not stopped and the queued entry stays, not dispatched.
        self.assertTrue(self.held(ct.TID))
        self.assertTrue(self.held(_dh.THIRD))
        self.assertEqual(self.child()['pid'], pid)
        self.consume()
        self.assertEqual(self.queued(), [_dh.THIRD])
        self.assertIsNone(self.sup._children.get(_dh.THIRD))
        # The worker ends: its reap is put off, nothing advances.
        self.h.worker(ct.EXEC, 'PASS')
        self.assertIsNone(self.child())
        self.assertEqual(self.sup._control_hold_redrive[ct.TID][0], 'reap')
        # A person pause has no timer: far past every timed pause, held.
        for _ in range(3):
            self.pass_at(self.clock.now + 4 * tw.PAUSE)
        self.assertTrue(self.held(ct.TID))
        self.assertIsNone(self.holds.pause_end(ct.TID))
        self.assertIsNone(self.child())
        # F10: an agent's session or no terminal is refused, nothing is
        # written, and the hold stays through a pass.
        before = len(self.h.records())
        for name in td.AGENT_NAMES:
            with self.subTest(name=name):
                code, out, _err = _rel.person(
                    self, self.ledger_dir(), environ={name: '1'})
                self.assertEqual((code, out), (td.NO_TERMINAL, ''))
        with mock.patch.object(td, '_open_tty', _tdt.no_tty), \
                mock.patch.dict(os.environ, {
                    k: v for k, v in os.environ.items()
                    if k not in td.AGENT_NAMES}, clear=True), \
                mock.patch('sys.stderr', io.StringIO()):
            out = io.StringIO()
            code = td.main(['directive-change', '--epic', _dh.EPIC,
                            '--root', str(self.ledger_dir())], out)
        self.assertEqual((code, out.getvalue()), (td.NO_TERMINAL, ''))
        self.assertEqual(len(self.h.records()), before)
        self.pass_at(self.clock.now + 1)
        self.assertTrue(self.held(ct.TID) and self.held(_dh.THIRD))
        # A person confirms: the next pass records the confirm, releases
        # both children and runs the put-off reap (the next step spawns).
        code, out, _err = _rel.person(self, self.ledger_dir())
        self.assertEqual(code, 0, out)
        self.pass_at(self.clock.now + 1)
        self.assertIsNone(self.rec.directive_pending_of(_dh.EPIC))
        self.assertFalse(self.holds.is_held(ct.TID))
        self.assertFalse(self.holds.is_held(_dh.THIRD))
        self.assertEqual(self.sup._control_hold_redrive, {})
        self.assertIsNotNone(self.child())
        self.assertNotEqual(self.child()['pid'], pid)
        self.assertNotEqual(self.child()['step_id'], 'STEP_2')
        got = self.h.facts_file()
        self.assertEqual((got['CONTROL_MERGE_POLICY'],
                          got['CONTROL_DIRECTIVE_CONFIRMED']),
                         (self.LOOSE, '1'))
        # Nothing holds them again.
        self.pass_at(self.clock.now + 1)
        self.assertFalse(self.holds.is_held(ct.TID))


# The map of plan-6b section 7 (and the slice-6 catalogue ids): each row's
# tests, by module, class and name. A rename or a deletion fails here.
_H = 'test_facts_directive_hold'
_R = 'test_directive_release'
_T = 'test_terminal_decision_directive'
SECTION_7 = [
    ('T66', _H, 'Hold', 'test_t66_a_loosening_holds_running_and_queued_children'),
    ('T66', 'test_control_catalogue', 'Directive',
     'test_t66_f10_running_and_queued_children_wait_for_a_person'),
    ('F6', 'test_facts_directive', 'Recording',
     'test_f6_a_failed_first_fetch_is_unverified_and_holds_nothing'),
    ('F6', _H, 'Hold', 'test_f6_a_failed_first_fetch_holds_and_waits_for_nothing'),
    ('F10', _T, 'Refusal', 'test_f10_each_name_and_no_terminal_refuse'),
    ('F24', _R, 'Branch', 'test_f24_a_branch_changed_pair_stays_until_confirmed'),
    ('F24b', _R, 'Branch', 'test_f24b_confirm_replaces_the_record_and_the_pair_verifies'),
    ('F24c', _R, 'Branch', 'test_f24c_a_baseline_changed_record_stays_after_a_replacement'),
    ('F24e', 'test_facts_prs', 'BranchFact',
     'test_eight_changed_records_are_kept_the_ninth_counted'),
    ('first sight', _H, 'FirstSight', 'test_equal_or_stricter_than_the_manifest_is_verified'),
    ('first sight', _H, 'FirstSight', 'test_looser_than_the_manifest_holds'),
    ('first sight', _H, 'FirstSight', 'test_no_manifest_reads_as_no_directive'),
    ('first sight', _H, 'RecordFirstSight', 'test_looser_than_the_manifest_holds'),
    ('classification', _H, 'Kind', 'test_every_row_of_the_table'),
    ('tightening', _H, 'Kind', 'test_tightening_takes_the_new_value_and_holds_nothing'),
    ('tightening', _H, 'RecordChange', 'test_tightening_takes_the_new_value_and_holds_nothing'),
    ('level trigger', _H, 'Level', 'test_a_lost_hold_file_entry_is_recreated'),
    ('level trigger', _H, 'Level', 'test_a_child_linked_later_is_held'),
    ('dispatch wait', _H, 'Dispatch', 'test_a_new_ticket_waits_one_fetch'),
    ('dispatch wait', _H, 'Dispatch', 'test_a_failed_fetch_dispatches'),
    ('put back', _H, 'Release', 'test_the_tracker_put_back_releases_with_no_person'),
    ('put back', _H, 'EndToEnd', 'test_held_at_dispatch_then_released_by_a_put_back'),
    ('malformed', _H, 'Malformed', 'test_no_stop_no_hold_one_notice_per_version'),
    ('malformed', _H, 'Health', 'test_health_says_unreadable'),
    ('parent change', _H, 'Parent', 'test_a_move_keeps_the_old_values_and_sends_one_notice'),
    ('merge', _H, 'Merge', 'test_merge_skips_with_directive_changed_while_pending'),
    ('merge', _H, 'Merge', 'test_a_never_fetched_running_child_is_compared_before_merge'),
    ('confirm then release', _R, 'Release', 'test_confirm_releases_every_child_and_resumes'),
    ('reject', _R, 'Release', 'test_reject_keeps_the_hold_and_sends_one_notice'),
    ('reject', _R, 'Release', 'test_confirm_after_reject_releases'),
    ('episode', _R, 'Release', 'test_a_past_confirm_of_the_same_fields_does_not_release'),
    ('episode', _R, 'Release', 'test_a_confirm_of_an_older_episode_releases_nothing'),
    ('lifecycle', _H, 'Release', 'test_a_done_child_is_released_once_its_epic_settles'),
    ('lifecycle', _H, 'ReviewB2', 'test_s3_a_cancelled_ticket_out_of_scope_is_released'),
    ('restart', _R, 'Release', 'test_a_held_child_stays_held_after_a_restart'),
    ('restart', _R, 'Release', 'test_a_confirm_made_while_fleetd_was_down_releases'),
    ('ledger fault', _R, 'Release', 'test_a_faulted_ledger_holds_and_releases_nothing'),
    ('ledger fault', _H, 'Release', 'test_a_faulted_ledger_holds_and_releases_nothing'),
    ('flood', _H, 'Notices', 'test_one_notice_per_episode_and_capped_reminders'),
    ('flood', 'test_control_hold', 'Person', 'test_person_codes_skip_the_budget'),
    ('flood', 'test_control_hold', 'Person', 'test_a_timed_key_keeps_the_person_pause'),
    ('epic limit', _H, 'Limit', 'test_idle_epics_are_pruned_at_the_limit'),
    ('confirm script', _T, 'Codes', 'test_0_recorded_and_bound_to_the_episode'),
    ('confirm script', _T, 'Codes', 'test_1_episode_not_recorded'),
    ('confirm script', _T, 'Codes', 'test_1_the_change_moved_since_it_was_shown'),
    ('confirm script', _T, 'Codes', 'test_3_nothing_pending'),
    ('confirm script', _T, 'Codes', 'test_6_another_answer_records_nothing'),
    ('confirm script', _T, 'Script', 'test_an_agent_and_no_terminal_get_4'),
]

_REPO = Path(__file__).resolve().parents[3]
# Bash rows: (row, file under the repository, text that must be in it).
SECTION_7_BASH = [
    ('confirm script', 'fleet-controller/lib/tests/test-fleet-script-root-set.sh',
     'bin/fleet-directive-confirm.sh 0 0'),
    ('dashboard', 'fleet-controller/lib/tests/test-fleet-dashboard-control-facts.sh',
     'DIRECTIVE_CHANGED, waits for a person: fleet-directive-confirm.sh'),
] + [
    ('6.4', 'ticket-auto-pipeline/lib/tests/test-branch-resolve-control.sh',
     f'\n{name}() {{') for name in (
        'test_verified_wins', 'test_unverified_and_none_are_ignored',
        'test_bad_values_are_ignored', 'test_branch_flag_stays_first',
        'test_uat_stricter_until_confirmed', 'test_flag_off_under_set_u',
        'test_control_facts_lib_absent')
] + [
    ('merge parity', 'ticket-auto-pipeline/lib/tests/fixtures/merge-rule/'
     'table-control.tsv', f'\t{state}\t') for state in ('verified',
                                                        'unverified')
]


class Map(unittest.TestCase):
    """Plan-6b section 7: every row still has its test."""

    def test_every_python_row_names_a_test(self):
        import importlib
        for row, module, cls, name in SECTION_7:
            with self.subTest(row=row, test=f'{module}::{cls}::{name}'):
                mod = importlib.import_module(f'fleetd.tests.{module}')
                klass = getattr(mod, cls, None)
                self.assertTrue(isinstance(klass, type)
                                and issubclass(klass, unittest.TestCase))
                self.assertTrue(callable(getattr(klass, name, None)))

    def test_every_bash_row_names_a_test(self):
        for row, rel, text in SECTION_7_BASH:
            with self.subTest(row=row, file=rel, text=text):
                self.assertIn(text, (_REPO / rel).read_text())

    def test_the_catalogue_ids_of_slice_6_are_mapped(self):
        ids = {row for row, *_ in SECTION_7}
        self.assertLessEqual({'T66', 'F6', 'F10', 'F24', 'F24b', 'F24c',
                              'F24e'}, ids)


if __name__ == '__main__':
    unittest.main()
