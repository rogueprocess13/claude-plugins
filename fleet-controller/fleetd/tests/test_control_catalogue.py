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

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_control_catalogue.py -v
"""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_hold as hm  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd.tests import test_control_hold_wiring as tw  # noqa: E402
from fleetd.tests import test_facts as tf  # noqa: E402
from fleetd.tests import test_facts_brackets as tb  # noqa: E402
from fleetd.tests import test_facts_release as tr  # noqa: E402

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


if __name__ == '__main__':
    unittest.main()
