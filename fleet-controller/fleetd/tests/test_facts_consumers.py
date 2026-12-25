"""control-recorded-facts slice 3: what fleetd gives the consumers of its
facts.

- `Recorder.gate` answers at once, before the next spawn (T52): `policy`
  (and the facts file says so before the call returns), `human`,
  `mismatch`, or None before the ledger was read.
- A person's manifest approval: `human-observed` and one `approval-observed`
  note, or `human` when the ledger holds the person's terminal decision.
- `last_spawn_step`, `past_gate`, `ensure_file` before the first read.
- `_gate_reconcile_held(strict=True)`: no clean line in the bracket holds.
- The person-side switch file: written at start, removed at stop, only our
  own; never written with the flag off.
- An adopted position past the gate is lowered (D7).
- Where a person's shell finds the ledger: Python, the bash twin and
  fleetd's own state directory agree (parity), and the env-check answer.

Not a security boundary (one Linux user). No network, no model.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_facts_flag as cff  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import phase_dispatch as pd  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import terminal_decision as td  # noqa: E402
from fleetd.tests import test_facts as tf  # noqa: E402
from fleetd.tests.test_facts_supervisor import FactsHarness  # noqa: E402
from fleetd.tests.test_terminal_decision import Pty  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
LIB = REPO / 'ticket-auto-pipeline' / 'lib'
FLEET_LIB = REPO / 'fleet-controller' / 'lib'
TID = tf.TID
_line = tf._line


def _loaded(env, mode='auto'):
    rec = env.recorder()
    rec.first_dispatch(TID, 1, env.obs(
        [_line(f'META|autonomy|info|{mode}')], whole=True))
    rec.drain_once()
    return rec


class GateAnswer(unittest.TestCase):

    def test_policy_answer_and_file_before_the_drain(self):
        env = tf._Env(self)
        rec = _loaded(env)
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'policy')
        # Written by the call itself: the spawn that follows reads it.
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')

    def test_hold_before_the_ledger_is_read_none_for_a_failed_gate(self):
        env = tf._Env(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        # S2: before the first read the pass must not rest on worker
        # inputs: `hold`, decided again by the gate hold's next probe.
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'hold')
        rec.drain_once()
        self.assertIsNone(
            rec.gate(TID, 'entry-gate', 1, 2, 'STEP_2_5', env.obs()))
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'policy')

    def test_a_faulted_ledger_is_today_s_inputs(self):
        env = tf._Env(self)
        rec = env.recorder()
        rec.state = 'fault'
        self.assertIsNone(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()))

    def test_gate_never_waits_and_loading_says_so(self):
        """SHOULD-FIX 2: no wait under the supervisor lock; `loading()` is
        what the supervisor defers on."""
        import time
        env = tf._Env(self)
        rec = env.recorder()
        self.assertTrue(rec.loading())
        began = time.monotonic()
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()), 'hold')
        self.assertLess(time.monotonic() - began, 1.0)
        rec.drain_once()
        self.assertFalse(rec.loading())

    def test_a_ledger_busy_before_the_first_read_becomes_a_fault(self):
        """Round 3 S1: a lock held by another process before the first
        read counts as a fault after OPEN_BUSY_FAULT_SECS: today's inputs,
        one log line and one notice; the ledger is read when it frees."""
        from fleetd import ledger as lg
        env = tf._Env(self)
        rec = env.recorder()
        now = [1000.0]
        rec._clock = lambda: now[0]
        busy = mock.patch.object(lg.Ledger, 'run_locked',
                                 lambda self, action: lg.Result(
                                     lg.LEDGER_BUSY))
        with busy:
            rec.drain_once()
            self.assertTrue(rec.loading())
            now[0] += f.OPEN_BUSY_FAULT_SECS - 1
            rec.drain_once()
            self.assertTrue(rec.loading())
            self.assertEqual(
                rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
                'hold')
            now[0] += 2
            rec.drain_once()
            self.assertFalse(rec.loading())
            self.assertEqual(rec.state, 'fault')
            self.assertIsNone(
                rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()))
            rec.drain_once()
            now[0] += 100
            rec.drain_once()
        told = [t for _tid, t in env.notices if 'locked by another' in t]
        self.assertEqual(len(told), 1)
        self.assertEqual(
            len([x for x in env.lines if f.LEDGER_BUSY in x]), 1)
        # The lock is released: the next drain reads the ledger.
        rec.drain_once()
        self.assertEqual(rec.state, 'ok')
        self.assertFalse(rec.loading())

    def test_ensure_file_says_unavailable_before_the_first_read(self):
        env = tf._Env(self)
        rec = env.recorder()
        self.assertTrue(rec.ensure_file(TID))
        self.assertEqual(env.facts_file()['CONTROL_FACTS_STATE'],
                         f.STATE_UNAVAILABLE)

    def test_mismatch_when_a_person_is_needed_and_only_policy_stands(self):
        env = tf._Env(self, complexity='complex')
        rec = _loaded(env, 'semi-auto')
        env.gated(rec)
        rec.drain_once()
        env.write_notes('simple')
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'mismatch')
        # S3: no approval stands in the facts while the ticket is held.
        self.assertEqual(env.facts_file().get('CONTROL_APPROVAL'), 'none')
        rec.drain_once()
        self.assertEqual(env.facts_file().get('CONTROL_APPROVAL'), 'none')

    def test_mismatch_after_a_policy_approval_clears_it(self):
        env = tf._Env(self, complexity='complex')
        rec = _loaded(env, 'auto')
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'policy')
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')
        # The mode tightens; the bash gate passes on the policy approval.
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        self.assertEqual(
            rec.gate(TID, 'reapprove-gate', 0, 3, 'STEP_4',
                     env.obs([_line('META|autonomy|info|semi-auto')])),
            'mismatch')
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'none')

    def test_mismatch_when_a_person_is_needed_and_no_approval_shows(self):
        """S2: fleetd needs a person; a manifest with no person's approval
        (unreadable, not approved, no provenance) never lets the bash pass
        stand."""
        for manifest in (None, {'stage': 'Ready', 'approved': False,
                                'approval_provenance': 'human'},
                         {'stage': 'Ready', 'approved': True}):
            with self.subTest(manifest=manifest):
                env = tf._Env(self, complexity='complex')
                rec = _loaded(env, 'semi-auto')
                env.manifest = manifest
                self.assertEqual(
                    rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5',
                             env.obs()), 'mismatch')
                self.assertEqual(env.facts_file()['CONTROL_APPROVAL'],
                                 'none')

    def test_human_observed_then_a_note(self):
        env = tf._Env(self, complexity='complex')
        rec = _loaded(env, 'semi-auto')
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'human'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'human')
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'],
                         f.HUMAN_OBSERVED)
        rec.drain_once()
        notes = env.notes_of(f.TOPIC_APPROVAL_OBSERVED)
        self.assertEqual(len(notes), 1)
        self.assertEqual(notes[0]['ticket'], TID)
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'],
                         f.HUMAN_OBSERVED)

    def test_a_note_whose_outcome_is_not_known_is_written_once(self):
        """The note of a `human` or `plan` job is in the ledger and the
        append answered "not known": the next drain finds it by the job's
        intent and writes no second one."""
        for topic in (f.TOPIC_APPROVAL_OBSERVED, f.TOPIC_PLAN_UNREADABLE):
            with self.subTest(topic=topic):
                human = topic == f.TOPIC_APPROVAL_OBSERVED
                env = tf._Env(self, complexity='complex' if human
                              else 'simple')
                rec = _loaded(env, 'semi-auto' if human else 'auto')
                if human:
                    env.manifest = {'stage': 'Ready', 'approved': True,
                                    'approval_provenance': 'human'}
                else:
                    (env.tdir / 'simple-fix.md').unlink()
                rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
                real = rec.ledger.append
                lost = []

                def unknown(kind, fields, ext=None):
                    result = real(kind, fields, ext)
                    if fields.get('topic') != topic or lost:
                        return result
                    self.assertTrue(result.ok, result)
                    lost.append(result)
                    return lg.Result(lg.LEDGER_OUTCOME_UNKNOWN)
                with mock.patch.object(rec.ledger, 'append', unknown):
                    rec.drain_once()
                    self.assertEqual(len(lost), 1)
                    rec.drain_once()
                    rec.drain_once()
                self.assertEqual(len(env.notes_of(topic)), 1)

    def test_a_terminal_decision_for_the_plan_makes_it_human(self):
        env = tf._Env(self, complexity='complex')
        rec = _loaded(env, 'semi-auto')
        pty = Pty(self)
        sources = f.plan_sources(TID, str(env.repos))
        made = td.decide(
            lg.Ledger(str(env.ledger_dir), log=lambda line: None), TID,
            'plan-approval',
            lambda: td.cid.compute(TID, 'plan-approval', 'plan-v1', sources),
            td.PLAN_QUESTION, td.PLAN_OPTIONS, 'approve', environ={},
            opener=pty.opener)
        self.assertTrue(made.ok, (made.code, made.detail))
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'human'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], f.HUMAN)
        self.assertEqual(env.notes_of(f.TOPIC_APPROVAL_OBSERVED), [])


class ApprovalInStep(unittest.TestCase):
    """S3: the approval in the facts follows the manifest and the latest
    policy record."""

    def _policy_ids(self, env):
        return [r['content_id'] for r in env.policies('plan-approval')]

    def test_cleared_when_the_manifest_approval_clears(self):
        env = tf._Env(self)
        rec = _loaded(env)
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')
        # implement-complete clears the approval; fleetd sees it at the reap.
        env.manifest = {'stage': 'Review', 'approved': False}
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'none')
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL_CONTENT_ID'], '')
        # A start (restart) sees the same, also with only a policy record
        # in the ledger.
        again = env.recorder()
        again.drain_once()
        again.start_tickets([(TID, 2, env.obs(), 'STEP_4_5')])
        again.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'none')

    def test_content_id_follows_the_latest_policy_record(self):
        """Plan A, then B, then A again: the facts name the plan as it is
        now, never a stale id."""
        env = tf._Env(self, plan_bytes=b'# A\n')
        rec = _loaded(env)
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        a_id = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        self.assertEqual(self._policy_ids(env), [a_id])
        (env.tdir / 'simple-fix.md').write_bytes(b'# B\n')
        rec.spawned(TID, 'STEP_4', 3)
        rec.drain_once()
        b_id = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        self.assertNotEqual(b_id, a_id)
        self.assertEqual(self._policy_ids(env)[-1], b_id)
        (env.tdir / 'simple-fix.md').write_bytes(b'# A\n')
        rec.spawned(TID, 'STEP_4_5', 4)
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL_CONTENT_ID'],
                         a_id)
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')


    # ── S3: a clear survives a restart (an `approval-cleared` note) ──

    def _approval_after_restart(self, env):
        again = env.recorder()
        again.drain_once()
        text = f.render(again.index.ticket(TID))
        values = dict(line.split('=', 1) for line in text.splitlines())
        return again, values['CONTROL_APPROVAL']

    def test_manifest_clear_survives_a_restart(self):
        env = tf._Env(self)
        rec = _loaded(env)
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        self.assertEqual(self._approval_after_restart(env)[1], 'policy')
        env.manifest = {'stage': 'Review', 'approved': False}
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        notes = env.notes_of(f.TOPIC_APPROVAL_CLEARED)
        self.assertEqual(len(notes), 1)
        self.assertEqual(notes[0]['reason'], f.CLEAR_MANIFEST)
        # Rebuilt from the ledger alone, before any boundary: none.
        self.assertEqual(self._approval_after_restart(env)[1], 'none')
        # A second boundary with the approval still cleared adds no note.
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        self.assertEqual(len(env.notes_of(f.TOPIC_APPROVAL_CLEARED)), 1)

    def test_mismatch_clear_survives_a_restart(self):
        env = tf._Env(self)
        rec = _loaded(env)
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        self.assertEqual(self._approval_after_restart(env)[1], 'policy')
        # The ticket turns manual: a later gate pass is a mismatch.
        obs = env.obs([_line('META|autonomy|info|manual')], whole=True)
        self.assertEqual(
            rec.gate(TID, 'reapprove-gate', 0, 3, 'STEP_3', obs), 'mismatch')
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'none')
        self.assertEqual(self._approval_after_restart(env)[1], 'none')

    def test_the_clear_lands_after_an_undrained_gate_s_policy_record(self):
        """NIT 4: a mismatch clear taken while an earlier passing gate's
        intent has not drained yet lands after that gate's policy record,
        so a restart reads `none`."""
        env = tf._Env(self)
        rec = _loaded(env)
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'policy')
        # No drain in between: the policy record is not a job yet.
        obs = env.obs([_line('META|autonomy|info|manual')], whole=True)
        self.assertEqual(
            rec.gate(TID, 'reapprove-gate', 0, 3, 'STEP_3', obs), 'mismatch')
        rec.drain_once()
        rec.drain_once()
        order = [r.get('topic') or r.get('type') for r in env.records()
                 if r.get('ticket') == TID or (r.get('ext') or {}).get(
                     'ticket') == TID]
        self.assertIn('plan-approval', order)
        self.assertIn(f.TOPIC_APPROVAL_CLEARED, order)
        self.assertLess(order.index('plan-approval'),
                        order.index(f.TOPIC_APPROVAL_CLEARED))
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'none')
        self.assertEqual(self._approval_after_restart(env)[1], 'none')

    def test_a_gate_after_the_clear_sets_it_again_after_a_restart(self):
        env = tf._Env(self, plan_bytes=b'# A\n')
        rec = _loaded(env)
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        env.manifest = {'stage': 'Review', 'approved': False}
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        # A reapprove gate passes on policy after the clear, on a new plan.
        (env.tdir / 'simple-fix.md').write_bytes(b'# B\n')
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        self.assertEqual(
            rec.gate(TID, 'reapprove-gate', 0, 3, 'STEP_3', env.obs()),
            'policy')
        rec.drain_once()
        b_id = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        again, approval = self._approval_after_restart(env)
        self.assertEqual(approval, 'policy')
        self.assertEqual(again.index.ticket(TID).approval, ('policy', b_id))

    def test_a_baseline_never_brings_a_cleared_approval_back(self):
        index = f.FactsIndex()
        index.apply_approval_cleared({'ticket': TID, 'reason': 'mismatch',
                                      'epoch': 0, 'generation': 2})
        index.apply_approval_baseline({'ticket': TID, 'provenance': 'policy',
                                       'plan_id': 'x' * 12, 'epoch': 0,
                                       'generation': 3})
        self.assertEqual(index.ticket(TID).approval, ('none', None))
        # A late re-derived entry-gate record does not either; a plan-changed
        # record leaves it none.
        for rule, ext in (('entry-gate', {'epoch': 0, 'late': True}),
                          ('plan-changed', {'epoch': 0})):
            index.add({'kind': 'policy', 'ticket': TID,
                       'type': 'plan-approval', 'rule': rule,
                       'content_id': 'y' * 12, 'ext': ext})
            self.assertEqual(index.ticket(TID).approval, ('none', None))
        # A clear of an older epoch changes nothing in a newer one.
        later = f.FactsIndex()
        later.apply_approval_baseline({'ticket': TID, 'provenance': 'policy',
                                       'plan_id': 'z' * 12, 'epoch': 2,
                                       'generation': 5})
        later.apply_approval_cleared({'ticket': TID, 'reason': 'mismatch',
                                      'epoch': 1, 'generation': 4})
        self.assertEqual(later.ticket(TID).approval, ('policy', 'z' * 12))

    def test_cleared_ext_shape(self):
        ok = {'ticket': TID, 'reason': 'manifest-cleared', 'epoch': 0,
              'generation': None}
        self.assertTrue(f.approval_cleared_ext_ok(ok))
        for bad in ({**ok, 'reason': 'other'}, {**ok, 'epoch': 'x'},
                    {**ok, 'ticket': '../x'}, {**ok, 'generation': 'g'},
                    'nope'):
            self.assertFalse(f.approval_cleared_ext_ok(bad))


class Baseline(unittest.TestCase):
    """M2 (design D3a): a ticket already past the gate when the flag is
    turned on, auto and semi-auto at STEP_4: no hold at implement."""

    def _start(self, env, mode, provenance, position='STEP_4'):
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': provenance}
        rec = env.recorder()
        rec.drain_once()
        rec.start_tickets([(TID, 3, env.obs(
            [_line(f'META|autonomy|info|{mode}')], whole=True), position)])
        rec.drain_once()
        return rec

    def test_policy_approval_at_step_4_auto_and_semi_auto(self):
        for mode in ('auto', 'semi-auto'):
            with self.subTest(mode=mode):
                env = tf._Env(self)
                self._start(env, mode, 'policy')
                plan = td.cid.compute(TID, 'plan-approval', 'plan-v1',
                                      f.plan_sources(TID, str(env.repos)))
                facts = env.facts_file()
                self.assertEqual(facts['CONTROL_APPROVAL'], 'policy')
                self.assertEqual(facts['CONTROL_APPROVAL_CONTENT_ID'],
                                 plan.content_id)
                notes = env.notes_of(f.TOPIC_APPROVAL_BASELINE)
                self.assertEqual([(n['provenance'], n['plan_id'])
                                  for n in notes],
                                 [('policy', plan.content_id)])
                self.assertEqual(_implement_gate(env), 0)
                # Without the baseline approval the same gate refuses
                # (CONTROL_APPROVAL_MISSING): the test means something.
                path = env.facts_dir / f'{TID}.facts'
                path.write_text(''.join(
                    line + '\n' for line in path.read_text().splitlines()
                    if not line.startswith('CONTROL_APPROVAL')))
                self.assertEqual(_implement_gate(env), 1)

    def test_person_s_approval_is_human_observed(self):
        env = tf._Env(self, complexity='complex')
        self._start(env, 'semi-auto', 'human')
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'],
                         f.HUMAN_OBSERVED)

    def test_policy_approval_where_a_person_is_needed_gets_no_note(self):
        env = tf._Env(self, complexity='complex')
        self._start(env, 'semi-auto', 'policy')
        self.assertEqual(env.notes_of(f.TOPIC_APPROVAL_BASELINE), [])
        self.assertNotIn(env.facts_file()['CONTROL_APPROVAL'],
                         ('policy', 'human', 'human-observed'))

    def test_a_restart_reads_the_note_back(self):
        env = tf._Env(self)
        self._start(env, 'auto', 'policy')
        before = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        again = env.recorder()
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['approval'], ('policy', before))
        # A ticket with facts gets no second baseline note.
        again.start_tickets([(TID, 3, env.obs(), 'STEP_4')])
        again.drain_once()
        self.assertEqual(len(env.notes_of(f.TOPIC_APPROVAL_BASELINE)), 1)
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')


def _implement_gate(env):
    """gate-check.sh --mode implement (the CLI ticket-implement Step 1
    runs) over the facts file fleetd wrote and a manifest with a policy
    approval at Ready: its exit code."""
    root = env.root / 'gc'
    ws = env.root / 'ws'
    tdir = ws / f'{TID}--thing'
    tdir.mkdir(parents=True, exist_ok=True)
    (tdir / 'notes.md').write_bytes((env.tdir / 'notes.md').read_bytes())
    (tdir / 'simple-fix.md').write_bytes(
        (env.tdir / 'simple-fix.md').read_bytes())
    root.mkdir(exist_ok=True)
    # The same ticket folder under REPOS_ROOT too: the 4.4b check computes
    # the plan's plan-v1 id there (terminal_decision.py plan-id), as fleetd
    # does, and refuses when it cannot (fail closed, review of #1002).
    copy = root / f'{TID}--thing'
    copy.mkdir(exist_ok=True)
    for name in ('notes.md', 'simple-fix.md'):
        (copy / name).write_bytes((env.tdir / name).read_bytes())
    log = ws / f'{TID}-pipeline.log'
    log.write_text('2026-01-01T00:00:00Z|META|autonomy|info|auto\n')
    home = env.root / 'home'
    home.mkdir(exist_ok=True)
    base = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
            'HOME': str(home), 'REPOS_ROOT': str(root),
            'CLAUDE_SKILLS_LIB': str(LIB)}
    made = subprocess.run(
        ['bash', '-c', 'source "$1/manifest-write.sh" && '
         'write_ticket_manifest "$2" INIT-1 feature "[]" >/dev/null && '
         'set_ticket_approval "$2" true policy >/dev/null && '
         'set_ticket_stage "$2" Ready >/dev/null', '_', str(LIB), TID],
        capture_output=True, text=True, env=base)
    if made.returncode != 0:
        print(made.stdout, made.stderr)
        return -1
    out = subprocess.run(
        ['bash', str(LIB / 'gate-check.sh'), TID, '-', '-', '--mode',
         'implement'],
        cwd=str(ws), capture_output=True, text=True,
        env=dict(base, TAP_LOG=str(log),
                 FLEET_CONTROL_FACTS_DIR=str(env.facts_dir)))
    if out.returncode != 0:
        print(out.stdout, out.stderr)
    return out.returncode


class Positions(unittest.TestCase):

    def test_past_gate(self):
        for pos in ('STEP_4', 'STEP_4_5', 'STEP_5', 'STEP_5#1', 'STEP_5_5',
                    'STEP_6', 'PR_ITERATE'):
            self.assertTrue(f.past_gate(pos), pos)
        for pos in ('', None, 'STEP_1', 'STEP_2_5', 'STEP_3', 'STEP_3_5',
                    'STEP_40', 'done'):
            self.assertFalse(f.past_gate(pos), pos)

    def test_last_spawn_step_is_the_highest_generation(self):
        env = tf._Env(self)
        rec = _loaded(env)
        self.assertIsNone(rec.last_spawn_step(TID))
        rec.spawned(TID, 'STEP_2', 2)
        rec.spawned(TID, 'STEP_4', 3)
        self.assertEqual(rec.last_spawn_step(TID), 'STEP_4')
        rec.drain_once()
        self.assertEqual(rec.last_spawn_step(TID), 'STEP_4')

    def test_step_order_is_the_table_s(self):
        # The table's steps, plus the retired comment reconcile step: an
        # older fleetd's stored position may still name it, and it keeps
        # its place after STEP_5.
        table = pd.DispatchTable.load()
        steps = [s for s in table.step_ids() if s not in ('done', '*')]
        self.assertNotIn('STEP_5_5', steps)
        steps.insert(steps.index('STEP_5') + 1, 'STEP_5_5')
        self.assertEqual(f.STEP_ORDER, tuple(steps))

    def test_lower_adopted_never_moves_forward(self):
        cases = (
            ('STEP_4', 'STEP_5', 'STEP_4'),       # never forward (A, B, C)
            ('STEP_5', 'STEP_4', 'STEP_4'),
            ('STEP_5#2', 'STEP_5#1', 'STEP_5#1'),
            ('STEP_5#1', 'STEP_5#2', 'STEP_5#1'),
            ('STEP_5', 'STEP_2', 'STEP_3'),       # pre-gate: the gate
            ('STEP_5', 'STEP_3_5', 'STEP_3'),
            ('STEP_5', None, 'STEP_3'),           # no spawn
            ('STEP_5', 'BOGUS', 'STEP_3'),
            ('STEP_2', 'STEP_5', 'STEP_2'),       # not past the gate
        )
        for adopted, last, want in cases:
            with self.subTest(adopted=adopted, last=last):
                self.assertEqual(f.lower_adopted(adopted, last), want)

    def test_scenario_a_a_done_epoch_s_spawns_do_not_count(self):
        """Epoch 1 ended `done` after a STEP_5 spawn; a person ran the
        ticket again while fleetd was down and fleetd adopts it at STEP_4:
        the gate, not STEP_5."""
        env = tf._Env(self)
        rec = _loaded(env)
        rec.spawned(TID, 'STEP_4', 2)
        rec.spawned(TID, 'STEP_5', 3)
        rec.terminal(TID, 3, 'done')
        rec.drain_once()
        self.assertIsNone(rec.last_spawn_step(TID))
        self.assertEqual(rec.lowered_position(TID, 'STEP_4'), 'STEP_3')
        # A new epoch's dispatch: still none of the old spawns.
        rec.first_dispatch(TID, 4, env.obs())
        self.assertEqual(rec.lowered_position(TID, 'STEP_4'), 'STEP_3')
        rec.drain_once()
        self.assertEqual(rec.lowered_position(TID, 'STEP_4'), 'STEP_3')
        # After a restart, from the ledger alone.
        again = env.recorder()
        again.drain_once()
        self.assertEqual(again.lowered_position(TID, 'STEP_4'), 'STEP_3')
        # The new epoch's own spawn counts.
        rec.spawned(TID, 'STEP_4', 5)
        self.assertEqual(rec.lowered_position(TID, 'STEP_5'), 'STEP_4')

    def test_scenario_b_a_reject_then_an_old_step_5_spawn(self):
        env = tf._Env(self)
        rec = _loaded(env)
        rec.spawned(TID, 'STEP_5', 3)
        rec.drain_once()
        # A reject starts no epoch; the old STEP_5 spawn is the last one.
        self.assertEqual(rec.lowered_position(TID, 'STEP_4'), 'STEP_4')

    def test_scenario_c_verify_failed_back_to_step_4_then_restart(self):
        env = tf._Env(self)
        rec = _loaded(env)
        rec.spawned(TID, 'STEP_4', 2)
        rec.spawned(TID, 'STEP_5', 3)
        rec.drain_once()
        again = env.recorder()
        again.drain_once()
        self.assertEqual(again.lowered_position(TID, 'STEP_4'), 'STEP_4')

    def test_pre_gate_and_no_spawn_go_to_the_gate(self):
        env = tf._Env(self)
        rec = _loaded(env)
        self.assertEqual(rec.lowered_position(TID, 'STEP_5'), 'STEP_3')
        rec.spawned(TID, 'STEP_2', 2)
        self.assertEqual(rec.lowered_position(TID, 'STEP_5'), 'STEP_3')

    def test_strict_reconcile_holds_without_a_clean_line(self):
        held = ['2026|GATE|reconcile|done|cycle#1|held: 1 open']
        clean = ['2026|GATE|reconcile|done|clean — answers recorded']
        self.assertFalse(pd._gate_reconcile_held([]))
        self.assertTrue(pd._gate_reconcile_held([], strict=True))
        self.assertTrue(pd._gate_reconcile_held(held, strict=True))
        self.assertFalse(pd._gate_reconcile_held(clean, strict=True))


class Switch(unittest.TestCase):

    def _complexity(self):
        from fleetd.tests import _cycle_trace as ct
        return ct.scenarios()['auto-simple'][0]

    def test_written_at_start_removed_at_stop(self):
        with FactsHarness(self._complexity()) as h:
            path = control_state.path('facts-switch', str(h.state_dir))
            text = path.read_text()
            self.assertIn(f'FLEETD_PID={os.getpid()}\n', text)
            self.assertRegex(text, r'FLEETD_START=[0-9]+\n')
            h.sup.control_facts_stop()
            self.assertFalse(path.exists())

    def test_another_fleetd_s_file_is_left(self):
        with FactsHarness(self._complexity()) as h:
            path = control_state.path('facts-switch', str(h.state_dir))
            path.write_text('FLEETD_PID=1\nFLEETD_START=5\n')
            h.sup.control_facts_stop()
            self.assertEqual(path.read_text(),
                             'FLEETD_PID=1\nFLEETD_START=5\n')

    def test_flag_off_writes_no_switch(self):
        with FactsHarness(self._complexity(), flag=False) as h:
            self.assertIsNone(h.rec)
            self.assertFalse(control_state.path(
                'facts-switch', str(h.state_dir)).exists())

    def test_adopted_past_the_gate_is_lowered(self):
        with FactsHarness(self._complexity()) as h:
            with mock.patch.object(sup_mod, '_store_record_position') as rp:
                self.assertEqual(h.sup._facts_lower_adopted(TID, 'STEP_5'),
                                 'STEP_3')
                self.assertEqual(h.sup._facts_lower_adopted(TID, 'STEP_2'),
                                 'STEP_2')
            self.assertEqual(rp.call_count, 1)
        with FactsHarness(self._complexity(), flag=False) as h:
            self.assertEqual(h.sup._facts_lower_adopted(TID, 'STEP_5'),
                             'STEP_5')


class _InheritingHarness(FactsHarness):
    """A harness whose fleetd inherits a stale FLEET_CONTROL_FACTS_DIR."""

    def _env(self):
        super()._env()
        os.environ['FLEET_CONTROL_FACTS_DIR'] = '/nonexistent'


class InheritedFactsDir(unittest.TestCase):
    """S1: a FLEET_CONTROL_FACTS_DIR fleetd inherited (a service unit, a
    shell) is dropped at start: no helper of a flag-off fleetd sees it, and
    the hold reconcile keeps its shortcut (`facts_on=False`)."""

    def _complexity(self):
        from fleetd.tests import _cycle_trace as ct
        return ct.scenarios()['auto-simple'][0]

    def test_flag_off_drops_the_name(self):
        from fleetd import helper, store
        self.addCleanup(os.environ.pop, 'FLEET_CONTROL_FACTS_DIR', None)
        with _InheritingHarness(self._complexity(), flag=False) as h:
            self.assertIsNone(h.rec)
            self.assertNotIn('FLEET_CONTROL_FACTS_DIR', os.environ)
            self.assertNotIn('FLEET_CONTROL_FACTS_DIR',
                             helper.environ_with({}))
            self.assertEqual(h.sup._facts_hold_probes(TID, {}, ''), {})
            with store.open_store(str(h.state_dir)) as st:
                st.set_hold(TID, 'gate', f'hold:{TID}:g0:a1', 'complex')
            seen = []
            gh = sup_mod._gate_hold_mod
            with mock.patch.object(
                    gh, 'reconcile_hold',
                    lambda *a, **k: seen.append(k.get('facts_on'))
                    or mock.Mock(action=gh.HOLD)):
                h.sup.acquire_lock()
                try:
                    h.sup._hold_reconcile_pass()
                finally:
                    h.sup.release_lock()
            self.assertEqual(seen, [False])

    def test_flag_on_sets_fleetd_s_own_value(self):
        self.addCleanup(os.environ.pop, 'FLEET_CONTROL_FACTS_DIR', None)
        with _InheritingHarness(self._complexity()) as h:
            self.assertEqual(
                os.environ['FLEET_CONTROL_FACTS_DIR'],
                str(control_state.path('facts', str(h.state_dir))))


class HoldAnswers(unittest.TestCase):

    def test_hold_and_mismatch_keep_a_probe_held(self):
        from fleetd.tests import _cycle_trace as ct
        complexity = ct.scenarios()['auto-simple'][0]
        gh = sup_mod._gate_hold_mod
        for answer, held in (('hold', True), ('mismatch', True),
                             ('policy', False), (None, False)):
            with self.subTest(answer=answer), FactsHarness(complexity) as h:
                with mock.patch.object(gh, 'run_entry_gate',
                                       lambda tid, **kw: (
                                           gh.GATE_ENTRY_PASS, ['x'])), \
                        mock.patch.object(h.sup, '_facts_gate',
                                          lambda *a, **kw: answer):
                    probes = h.sup._facts_hold_probes(TID, {}, '')
                    code, _lines = probes['entry_gate'](TID)
                self.assertEqual(code == gh.GATE_ENTRY_HELD, held)


class NeverInherited(unittest.TestCase):

    def test_facts_dir_only_from_fleetd_s_own_value(self):
        from fleetd import spawn_backend as sb
        from fleetd import worker_env as we
        inherited = {'PATH': '/usr/bin', 'FLEET_CONTROL_FACTS_DIR': '/stale'}
        for mode in (we.MODE_INHERIT, we.MODE_ALLOWLIST):
            with self.subTest(mode=mode):
                env = we.build_env(sb.KIND_WORKER, mode, inherited, {}, None)
                self.assertNotIn('FLEET_CONTROL_FACTS_DIR', env)
                env = we.build_env(sb.KIND_WORKER, mode, inherited,
                                   {'FLEET_CONTROL_FACTS_DIR': '/ctl/f'},
                                   None)
                self.assertEqual(env['FLEET_CONTROL_FACTS_DIR'], '/ctl/f')
                env = we.build_env(sb.KIND_SIDECAR, mode, inherited, {},
                                   None)
                self.assertNotIn('FLEET_CONTROL_FACTS_DIR', env)


def _bash_root(env, repos):
    out = subprocess.run(
        ['bash', '-c', 'source "$1"; control_facts_control_root "$2"', '_',
         str(LIB / 'control-facts.sh'), repos],
        env={'PATH': '/usr/bin:/bin', **env}, capture_output=True, text=True)
    return out.stdout.strip() if out.returncode == 0 else None


def _fleet_config_root(env, repos):
    out = subprocess.run(
        ['bash', '-c', 'source "$1"; _fleet_control_dir "$2"', '_',
         str(FLEET_LIB / 'fleet-config.sh'), repos],
        env={'PATH': '/usr/bin:/bin', 'HOME': '/nonexistent', **env},
        capture_output=True, text=True)
    return out.stdout.strip().splitlines()[-1] if out.returncode == 0 \
        and out.stdout.strip() else None


class LedgerResolution(unittest.TestCase):
    """The person-side rule, the bash twin, fleetd's own state directory
    (run from REPOS_ROOT) and fleet-config.sh give one control root."""

    CASES = (
        {},
        {'FLEET_STATE_DIR': '/srv/state'},
        {'FLEET_CONTROL_STATE_DIR': '/srv/control/'},
        {'FLEET_CONTROL_STATE_DIR': '/srv/control',
         'FLEET_STATE_DIR': '/srv/state'},
    )

    def test_parity(self):
        repos = '/srv/tickets'
        for env in self.CASES:
            with self.subTest(env=env):
                py = td.state_dir(env, repos)
                self.assertEqual(str(py), _bash_root(env, repos))
                with mock.patch.dict(os.environ, env, clear=True), \
                        mock.patch.object(sup_mod, 'FLEET_STATE_DIR',
                                          env.get('FLEET_STATE_DIR', '')), \
                        mock.patch.object(sup_mod, 'DEFAULT_WORKSPACE',
                                          repos):
                    self.assertEqual(str(sup_mod._resolve_state_dir())
                                     .rstrip('/'), str(py))
                fc = _fleet_config_root(env, repos)
                if fc is not None:
                    self.assertEqual(fc.rstrip('/'), str(py))
                self.assertEqual(
                    td.ledger_root(env, repos),
                    control_state.path('ledger', str(py), env))
        # FLEETD_WORKSPACE: fleetd's own default when FLEET_STATE_DIR is
        # unset; the person's shell and the bash twin read it too.
        env = {'FLEETD_WORKSPACE': '/srv/ws'}
        self.assertEqual(str(td.state_dir(env, repos)), '/srv/ws')
        self.assertEqual(_bash_root(env, repos), '/srv/ws')

    def test_relative_control_dir_finds_nothing(self):
        env = {'FLEET_CONTROL_STATE_DIR': 'rel'}
        self.assertIsNone(td.state_dir(env, '/r'))
        self.assertIsNone(_bash_root(env, '/r'))
        self.assertIsNone(td.ledger_root(env, '/r'))

    def test_env_check_answer(self):
        state, _detail = cff.ledger_path_state(
            {'REPOS_ROOT': '/srv/t'}, cwd='/srv/t')
        self.assertEqual(state, 'ok')
        state, detail = cff.ledger_path_state(
            {'REPOS_ROOT': '/srv/t', 'FLEET_STATE_DIR': '/srv/s'})
        self.assertEqual(state, 'warn')
        self.assertIn('FLEET_STATE_DIR=/srv/s', detail)
        state, _detail = cff.ledger_path_state(
            {'FLEET_CONTROL_STATE_DIR': 'rel'})
        self.assertEqual(state, 'unknown')

    def test_approve_sh_facts_dir_is_control_state_s(self):
        """approve.sh names the facts directory itself (ticket-facts);
        it must be control_state's `facts` kind."""
        text = (REPO / 'ticket-auto-pipeline' / 'skills' / 'ticket-approve'
                / 'approve.sh').read_text()
        import re
        found = re.search(r'^CF_FACTS_KIND_DIR="([^"]+)"$', text, re.M)
        self.assertIsNotNone(found)
        self.assertEqual(found.group(1),
                         control_state.path('facts', '/x').name)

    def test_cli_is_silent_with_no_ledger(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = subprocess.run(
                [sys.executable, str(Path(td.__file__)), 'plan-approval',
                 '--ticket', TID, '--repos-root', tmp],
                env={'PATH': '/usr/bin:/bin'}, capture_output=True,
                text=True, stdin=subprocess.DEVNULL)
        self.assertEqual((out.returncode, out.stdout, out.stderr),
                         (0, '', ''))


if __name__ == '__main__':
    unittest.main()
