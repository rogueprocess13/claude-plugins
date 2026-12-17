"""Who approves a plan in a managed deployment (control-enforcement, slice
E2c): the judge before each worker, the hold of the kind `decision`, its
request in the ledger, and where an answer leads.

Drives the real supervisor through `_managed.ManagedHarness`. No worker is
forked, no model runs, nothing leaves the machine. There is no route that
takes a decision yet: `decide` calls the ledger's own function.
"""

import json
import shutil
import sqlite3
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
import _unmanaged_approvals_trace  # noqa: E402
import test_enforce_start as es  # noqa: E402
from fleetd import content_id as cid  # noqa: E402
from fleetd import decisions as dc  # noqa: E402
from fleetd import enforce  # noqa: E402
from fleetd import facts as facts_mod  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import spawn_hold  # noqa: E402
from fleetd import spawner_client  # noqa: E402
from fleetd import store  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402

TID = m.TID
OPERATOR = {'id': 'someone', 'team': None}
SEMI = ('META|autonomy|info|semi-auto', 'META|complexity|info|complex')
QUESTION = '# Notes\n\n## Open Questions\n\n- [needs-human] Which one?\n'


def dispatch(h, step, index=0):
    """One step the way the queue pass and a reap start it."""
    with h.sup._state_lock:
        return h.sup._dispatch_step_locked(
            TID, step, h.table, str(h.log), '', str(h.env_file), 'x',
            sequence_index=index)


#: The last line of a reconcile worker that finished.
RECONCILED = ('GATE|reconcile|done|clean \u2014 answers recorded',)


class _Case(es._Case):

    def started(self, *args, seed=SEMI, **kwargs):
        """A ticket a person started, with its mode and class known."""
        kwargs.setdefault('complexity', 'complex')
        h = self.one_plan(self.harness(*args, seed=seed, **kwargs))
        h.begin()
        h.observe()
        return h

    def one_plan(self, h):
        """`simple-fix.md`, also for a complex ticket."""
        shutil.rmtree(h.root / 'openspec' / 'changes', ignore_errors=True)
        self.plan(h, '# Plan\n')
        return h

    def held(self, *args, **kwargs):
        """The same, held at STEP_4 and asked about."""
        h = self.started(*args, **kwargs)
        dispatch(h, 'STEP_4')
        h.passes()
        self.assertIsNotNone(h.hold())
        return h

    def requests(self, h):
        return [r for r in h.records() if r['kind'] == 'request']

    def policies(self, h):
        return [r for r in h.records() if r['kind'] == 'policy'
                and r['type'] == 'plan-approval']

    def open(self, h):
        return h.rec.ledger.index.open_request(TID, 'plan-approval')

    def decide(self, h, answer='approve', request=None):
        request = request or self.requests(h)[-1]
        return dc.record_decision(
            h.rec.ledger, request['request'], answer, OPERATOR, 'dashboard',
            None, request['content_id'], request['snapshot']['sha256'],
            lambda *a: True, lambda: cid.compute(
                TID, 'plan-approval', 'plan-v1',
                facts_mod.plan_sources(TID, str(h.root))))

    def plan(self, h, text):
        (h.ticket_dir / 'simple-fix.md').write_text(text)

    def notes(self, h, text):
        (h.ticket_dir / 'notes.md').write_text(text)

    def spawned(self, h):
        return [position for position, _gen in h.spawn_records()]

    def asked(self):
        return [text for _tid, text in self.told if ':question:' in text]


class Auto(_Case):
    """`auto` waits for nobody, whatever the class, the outcome, the risk."""

    def test_from_the_start_to_the_end(self):
        h = self.harness(complexity='complex', seed=(
            'META|complexity|info|complex', 'META|outcome-label|info|Hard',
            'IMPLEMENT|regression-risk|done|risk=high'))
        set_hold = sup_mod._store_set_hold
        made = []
        with mock.patch.object(
                sup_mod, '_store_set_hold',
                lambda *a, **k: made.append(a) or set_hold(*a, **k)):
            self.click(h)
            h.gate(0)
            h.passes()
            for lines in (ct.APPRAISE, ct.EXEC, ct.IMPLEMENT, ct.VERIFY,
                          ('PR-REVIEW|pr-review|done|OK',),
                          ('MAINTENANCE|document|done|ok',),
                          ('MAINTENANCE|wiki|done|ok',)):
                h.worker(lines, 'PASS')
                h.passes()
            if h.sup._children.get(TID):
                h.worker((), 'PASS')              # the retro
        h.drain()
        self.assertTrue(h.rec.run_done(TID), h.events)
        self.assertEqual((made, self.requests(h), self.told), ([], [], []))
        self.assertEqual(self.spawned(h)[:7], [
            'STEP_1', 'STEP_2', 'STEP_4', 'STEP_4_5', 'STEP_4_6',
            'STEP_5#0', 'STEP_5#1'])
        [policy] = self.policies(h)
        self.assertEqual((policy['rule'], policy['ext']['epoch'],
                          policy['position'], policy['answer']),
                         ('enforce', 1, 'STEP_4', 'allow'))

    def test_a_changed_plan_gets_a_fresh_decision_and_no_wait(self):
        """T92."""
        h = self.started(seed=())
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.plan(h, '# Another plan\n')
        h.worker(ct.IMPLEMENT, 'PASS')
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_4_5'])
        h.sup._children.remove(TID)
        self.assertTrue(dispatch(h, 'STEP_4'))        # verify failed
        first, second = self.policies(h)
        self.assertNotEqual(first['content_id'], second['content_id'])
        self.assertEqual((h.hold(), self.requests(h), h.waits()),
                         (None, [], ''))

    def test_the_same_plan_is_approved_once_per_run(self):
        """Also at the generation the run before used last: the record of
        that run does not count for this one."""
        h = self.started(seed=())
        with mock.patch.object(h.sup, '_resolve_generation', lambda tid: 4):
            for epoch in (1, 1, 2):
                if epoch == 2:
                    h.rec.terminal(TID, 9, 'done')
                    h.drain()
                    h.begin(2, '2026-12-12T00:00:00Z')
                    h.observe()
                with h.sup._state_lock:
                    self.assertEqual(h.sup._judge_locked(TID, 'STEP_4')[0],
                                     'spawn')
        self.assertEqual([p['ext']['epoch'] for p in self.policies(h)],
                         [1, 2])

    def test_a_no_stands_in_auto_too(self):
        h = self.started(seed=())
        self.assertTrue(dispatch(h, 'STEP_4'))
        h.sup._children.remove(TID)
        sources = facts_mod.plan_sources(TID, str(h.root))
        dc.request_and_decide(
            h.rec.ledger, TID, 'plan-approval', lambda: cid.compute(
                TID, 'plan-approval', 'plan-v1', sources), 'approve-plan',
            ['approve', 'reject'], 'reject', OPERATOR, 'dashboard',
            lambda *a: True, ext={'epoch': 1})
        self.plan(h, '# Another plan\n')
        self.assertTrue(dispatch(h, 'STEP_4_5'))   # back to the reconcile
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_3_5'])
        h.worker(RECONCILED, 'PASS')
        self.assertEqual(h.hold()['hold_reason'], 'approval-rejected')
        self.assertEqual(h.position(), 'STEP_4')
        h.passes()
        self.assertEqual(self.open(h)['ext']['reason'], 'approval-rejected')
        self.assertEqual(len(self.asked()), 1)

    def test_a_policy_decision_that_cannot_be_written(self):
        """A full disk: no worker, told at once, and it goes on later."""
        h = self.started(seed=())
        with mock.patch.object(h.rec, 'record_policy_now',
                               return_value='LEDGER_WRITE_FAILED'):
            self.assertFalse(dispatch(h, 'STEP_4'))
            h.passes(3)
        self.assertEqual((h.forks, h.waits(), h.position()),
                         ([], 'DECISION_NOT_RECORDED', 'STEP_4'))
        self.assertEqual(len(self.told), 1)
        h.passes()
        self.assertEqual((self.spawned(h), h.waits()), (['STEP_4'], ''))

    def test_one_that_does_not_count_is_not_asked_for_ever(self):
        h = self.started(seed=())
        inputs = h.rec.judge_inputs
        with mock.patch.object(
                h.rec, 'judge_inputs',
                lambda *a: inputs(*a)._replace(policy='none')):
            self.assertFalse(dispatch(h, 'STEP_4'))
        self.assertEqual(h.waits(), 'DECISION_NOT_RECORDED')
        self.assertEqual(h.hold(), None)

    def test_a_revoked_one_is_written_anew(self):
        h = self.started(seed=())
        self.assertEqual(self.judge(h), 'spawn')
        h.rec.ledger.index.revoked.add(self.policies(h)[0]['seq'])
        self.assertEqual(self.judge(h), 'spawn')
        self.assertEqual(len(self.policies(h)), 2)

    def judge(self, h):
        with h.sup._state_lock:
            return h.sup._judge_locked(TID, 'STEP_4')[0]


class AskAPerson(_Case):

    def test_one_hold_and_one_request(self):
        """M3: a complex `semi-auto` ticket. The bash gate passes: who must
        approve is the judge's answer."""
        h = self.one_plan(self.harness(complexity='complex', seed=SEMI))
        self.click(h)
        h.gate(0)
        h.passes()
        h.worker(ct.APPRAISE, 'PASS')
        h.worker(ct.EXEC, 'PASS')
        h.passes(3)
        row = h.hold()
        self.assertEqual((row['hold_kind'], row['hold_reason'],
                          row['hold_attempts'], h.position(), h.queued()),
                         ('decision', 'approval-missing', 0, 'STEP_4', []))
        [request] = self.requests(h)
        self.assertEqual(
            {k: v for k, v in request['ext'].items() if k != 'blobs'},
            {'hold': row['hold_id'], 'epoch': 1, 'other_plan': '',
             'reason': 'approval-missing', 'mode': 'semi-auto',
             'class': 'complex', 'same_as_rejected': False,
             'risks': None, 'risk_aside': False})
        self.assertEqual(
            (request['question'], request['options'], request['generation'],
             request['position'], request['scheme'], request['plan_id']),
            ('approve-plan', ['approve', 'reject'], row['hold_generation'],
             'STEP_4', 'plan-v1', request['content_id']))
        self.assertIsNotNone(request['snapshot'])
        self.assertEqual((len(self.asked()), len(self.told)), (1, 1))
        self.assertEqual(h.waits(), '')
        # The recorder adds nothing of its own to that.
        topics = {r.get('topic') for r in h.records()}
        self.assertFalse(topics & {'approval-cleared', 'rule-mismatch'})
        self.assertEqual(self.policies(h), [])

    def test_approved_it_goes_on(self):
        h = self.held()
        self.assertTrue(self.decide(h).ok)
        h.sup._decision_hold_pass()
        self.assertEqual((h.hold(), h.position(), h.queued()),
                         (None, 'STEP_4', ['enforce-resume']))
        h.passes()
        self.assertEqual(self.spawned(h), ['STEP_4'])
        self.assertEqual(h.sup._asks, {})

    def test_rejected_it_is_reconciled_and_asked_again(self):
        h = self.held()
        self.decide(h, 'reject')
        h.sup._decision_hold_pass()
        self.assertEqual((h.hold(), h.position()), (None, 'STEP_3_5'))
        h.passes()
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        # What the agent says of it is not what the person says.
        h.worker(('GATE|reconcile|done|clean - answers recorded',), 'PASS')
        h.passes()
        self.assertEqual(h.hold()['hold_reason'], 'approval-rejected')
        first, second = self.requests(h)
        self.assertEqual(second['ext']['hold'], h.hold()['hold_id'])
        self.assertNotEqual(first['ext']['hold'], second['ext']['hold'])
        self.assertEqual(len(self.asked()), 2)
        self.assertTrue(self.decide(h).ok)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5', 'STEP_4'])

    def test_a_no_resets_no_class_and_the_worker_cannot_get_round_it(self):
        """The class changed to `simple`, the plan changed: still a person,
        also after a restart."""
        h = self.held()
        self.decide(h, 'reject')
        h.passes(2)
        h.worker(('META|complexity|info|simple',
                  'GATE|reconcile|done|clean'), 'PASS')
        self.assertEqual(h.rec.facts_of(TID)['class'], 'complex')
        self.plan(h, '# Another plan\n')
        self.restart(h)
        h.passes()
        self.assertEqual(h.rec.facts_of(TID)['class'], 'complex')
        self.assertEqual(h.hold()['hold_reason'], 'approval-rejected')
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        topics = {r.get('topic') for r in h.records()}
        self.assertNotIn('class-reset', topics)

    def test_a_no_from_a_terminal_resets_no_class_either(self):
        """Those the recorder reads itself. Made while fleetd runs, and
        while it is down."""
        for down in (False, True):
            h = self.started()
            h.gate(0)
            dispatch(h, 'STEP_3')
            h.passes()
            self.told.clear()
            if down:
                h.rec.record_spawn_now(TID, 'STEP_4', 1, None)
                h.rec.index.reap_marks.clear()
            dc.request_and_decide(
                h.rec.ledger, TID, 'plan-approval', lambda: cid.compute(
                    TID, 'plan-approval', 'plan-v1',
                    facts_mod.plan_sources(TID, str(h.root))),
                'approve-plan', ['approve', 'reject'], 'reject', OPERATOR,
                'terminal', lambda *a: True,
                ext={'epoch': 1, 'stage': 'Todo'})
            if down:
                self.restart(h)
            h.rec.release(TID)
            h.drain()
            h.sup._facts_bracket_pass(TID)
            self.assertEqual(h.rec.facts_of(TID)['class'], 'complex')
            topics = {r.get('topic') for r in h.records()}
            self.assertFalse(topics & {
                'class-reset', 'reject-not-counted',
                'approval-not-watched'})
            self.assertEqual(h.rec.take_notices(), [])
            self.assertEqual(self.told, [])

    def test_a_reconcile_that_holds_again_asks_the_person(self):
        """Its own hold would wait for the bash gate."""
        h = self.held()
        self.decide(h, 'reject')
        h.passes(2)
        h.worker(('GATE|reconcile|done|cycle#1|held: x',), 'PASS')
        self.assertEqual((h.hold()['hold_kind'], h.position()),
                         ('decision', 'STEP_4'))

    def test_a_question_comes_first(self):
        """Nobody is asked about the plan yet."""
        for mode in ((), SEMI):
            h = self.started(seed=mode)
            self.notes(h, QUESTION)
            self.assertTrue(dispatch(h, 'STEP_4'))
            h.passes()
            self.assertEqual(
                (h.waits(), h.hold()['hold_reason'], h.forks,
                 [r['type'] for r in self.requests(h)]),
                ('', 'question-open', [], ['open-question-answer']))

    def test_no_place_in_the_request_names_a_terminal_command(self):
        for reason in enforce.HOLD_REASONS[1:]:
            text = spawn_hold.ask_text(TID, {'ext': {
                'reason': reason, 'other_plan': 'openspec/changes/x'},
                'supersedes': 'x'})
            self.assertIn('dashboard', text)
            self.assertNotIn('needs a decision', text)
            for word in ('.sh', 'bash', 'terminal', '/ticket'):
                self.assertNotIn(word, text)

    def test_two_plans(self):
        """S7: one request, and it says so."""
        h = self.started()
        other = h.root / 'openspec' / 'changes' / f'{TID.lower()}-b`c d'
        other.mkdir(parents=True)
        (other / 'proposal.md').write_text('x')
        dispatch(h, 'STEP_4')
        h.passes(3)
        [request] = self.requests(h)
        name = f'openspec/changes/{TID.lower()}-b_c_d'
        self.assertEqual(request['ext']['other_plan'], name)
        self.assertEqual([f['path'] for f in request['content']['files']],
                         ['simple-fix.md'])
        [text] = self.asked()
        self.assertIn(f'There are two plans: you are asked about '
                      f'`simple-fix.md`, and `{name}` is not used', text)

    def test_back_to_the_gate_without_an_implement_step(self):
        """A position past the plan and no record that it was implemented in
        this run: the gate, then the judge of STEP_4."""
        h = self.started()
        h.gate(0)
        self.assertTrue(dispatch(h, 'STEP_5', index=1))
        self.assertIn('gate-check.sh', h.ran.read_text())
        self.assertEqual((h.forks, h.position(), h.hold()['hold_kind']),
                         ([], 'STEP_4', 'decision'))

    def test_back_waits_when_its_place_cannot_be_stored(self):
        h = self.started()
        with mock.patch.object(sup_mod, '_store_record_position',
                               return_value=None):
            self.assertFalse(dispatch(h, 'STEP_5_5'))
        self.assertEqual(h.sup._park_pending[TID][0], 'STEP_3')
        self.assertNotIn('gate-check.sh', h.ran.read_text())

    def test_the_second_worker_of_a_sequence_is_asked_about_too(self):
        h = self.started(seed=())
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        self.assertTrue(dispatch(h, 'STEP_5'))
        notes = (h.ticket_dir / 'notes.md')
        before = notes.read_bytes()
        notes.unlink()
        h.worker(('MAINTENANCE|document|done|ok',), 'PASS')
        self.assertEqual((self.spawned(h)[-1], h.waits(), h.position()),
                         ('STEP_5#0', 'NOTES_UNREADABLE', 'STEP_5#1'))
        notes.write_bytes(before)
        h.passes()
        self.assertEqual(self.spawned(h)[-1], 'STEP_5#1')


class NotTheManifest(_Case):

    def test_approval_fields_in_the_manifest_approve_nothing(self):
        """T01, with the right plan binding beside them."""
        h = self.started()
        h.rec._manifest = lambda tid: {
            'stage': 'Ready', 'approved': True,
            'approval_provenance': 'human',
            'approved_plan': {'id': h.rec.plan_now(TID).content_id}}
        h.gate(0)
        self.assertTrue(dispatch(h, 'STEP_3'))
        h.passes(3)
        self.assertEqual((h.hold()['hold_reason'], h.forks),
                         ('approval-missing', []))
        self.assertEqual(len(self.requests(h)), 1)

    def test_the_facts_file_shows_no_approval_of_the_manifest(self):
        h = self.one_plan(self.harness(complexity='complex', seed=SEMI))
        h.rec._manifest = lambda tid: {
            'stage': 'Ready', 'approved': True,
            'approval_provenance': 'human'}
        h.begin()
        h.observe()
        h.gate(0)
        dispatch(h, 'STEP_3')
        h.drain()
        self.assertEqual(h.facts_file()['CONTROL_APPROVAL'], 'none')
        self.assertNotIn('approval-baseline',
                         {r.get('topic') for r in h.records()})


class PlanChanged(_Case):

    def test_between_the_click_and_the_dispatch(self):
        """T08."""
        h = self.held()
        self.decide(h)
        h.sup._decision_hold_pass()
        self.plan(h, '# Another plan\n')
        h.passes()
        self.assertEqual((h.hold()['hold_reason'], h.forks),
                         ('approval-stale', []))
        self.assertEqual(len(self.requests(h)), 2)

    def test_while_a_phase_runs(self):
        """T09 and T59: the next step that turns a plan into code asks. An
        appended amendment is a change."""
        h = self.held()
        self.decide(h)
        h.passes(2)
        with open(h.ticket_dir / 'simple-fix.md', 'a') as plan:
            plan.write('\n## Amendment #1\n\nMore.\n')
        h.worker(ct.IMPLEMENT, 'PASS')               # STEP_4_5 is free
        h.sup._children.remove(TID)
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual(h.hold()['hold_reason'], 'approval-stale')
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_4_5'])

    def test_while_a_person_is_asked(self):
        h = self.held()
        first = self.open(h)
        self.plan(h, '# Another plan\n')
        # Just after the last request: not yet, and nobody can approve.
        h.passes(2)
        self.assertEqual(self.open(h), first)
        self.assertEqual(self.decide(h).code, 'CONTENT_CHANGED')
        self.wait(h, sup_mod.ASK_AGAIN_SECS)
        h.passes(2)
        second = self.open(h)
        self.assertEqual(second['supersedes'], first['request'])
        self.assertEqual(second['ext']['hold'], first['ext']['hold'])
        self.assertEqual(self.decide(h, request=first).code,
                         'REQUEST_SUPERSEDED')
        self.assertIn('earlier request', self.asked()[-1])
        self.assertEqual((len(self.asked()), len(self.requests(h))), (2, 2))
        self.assertTrue(self.decide(h).ok)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])

    def test_a_plan_that_never_stops_changing(self):
        h = self.held()
        for n in range(20):
            self.plan(h, f'# Plan {n}\n')
            h.passes()
        self.assertEqual((len(self.requests(h)), len(self.asked())), (1, 1))

    def wait(self, h, secs):
        request, since = h.sup._asks_made[TID]
        h.sup._asks_made[TID] = (request, since - secs)


class RestartPoints(_Case):
    """fleetd is stopped just before and just after each thing it does."""

    def dead_after(self, h, name):
        """Run one cycle in which nothing of `name` happens any more."""
        with mock.patch.object(*name, side_effect=SystemExit):
            with self.assertRaises(SystemExit):
                h.sup._decision_hold_pass()

    def test_after_the_row_before_the_request(self):
        h = self.started()
        dispatch(h, 'STEP_4')
        self.assertEqual((self.requests(h), self.told), ([], []))
        self.restart(h)
        h.passes(2)
        self.assertEqual((len(self.requests(h)), len(self.told)), (1, 1))

    def test_after_the_position_before_the_row(self):
        h = self.started()
        with mock.patch.object(sup_mod, '_store_set_hold',
                               side_effect=SystemExit):
            with self.assertRaises(SystemExit):
                dispatch(h, 'STEP_4')
        self.assertEqual((h.position(), h.hold()), ('STEP_4', None))

    def test_after_the_request_before_the_notice(self):
        h = self.started()
        dispatch(h, 'STEP_4')
        h.sup._decision_hold_pass()
        self.restart(h)
        h.passes(3)
        self.assertEqual((len(self.requests(h)), len(self.told)), (1, 1))

    def test_a_notice_is_not_repeated_after_a_restart(self):
        h = self.held()
        del self.told[:]
        for _ in range(2):
            self.restart(h)
            # Not ready at first: that is not "asked about no more".
            h.sup._self_check = m.self_check(False)
            h.passes()
            h.sup._self_check = m.self_check()
            with mock.patch.object(sup_mod, '_store_do', return_value=None):
                h.sup._decision_hold_pass()     # nor is no answer
            h.passes()
        self.assertEqual((len(self.requests(h)), self.told), (1, []))

    def test_one_that_could_not_be_sent_is_sent_later(self):
        h = self.started()
        dispatch(h, 'STEP_4')
        h.sup._notify_control = lambda *a: False
        h.passes()
        self.assertEqual(h.sup._spawn_holds._asked_told, {})
        self.watch(h)
        h.passes(3)
        self.assertEqual(len(self.asked()), 1)

    def test_after_the_decision_before_the_release(self):
        h = self.held()
        self.decide(h)
        self.restart(h)
        self.assertIsNotNone(h.hold())
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])

    def test_after_the_place_is_queued_before_the_release(self):
        h = self.held()
        self.decide(h, 'reject')
        self.dead_after(h, (sup_mod, '_store_release_hold'))
        self.assertEqual((h.position(), h.queued()),
                         ('STEP_3_5', ['enforce-resume']))
        self.restart(h)
        h.passes(2)
        self.assertEqual((self.spawned(h), h.queued(), h.hold()),
                         (['STEP_3_5'], [], None))

    def test_after_the_release_before_the_worker(self):
        h = self.held()
        self.decide(h)
        h.sup._decision_hold_pass()
        self.restart(h)
        h.passes()
        self.assertEqual(self.spawned(h), ['STEP_4'])

    def test_the_store_is_lost_while_a_person_is_asked(self):
        """The judge holds again, and the new hold's request replaces the
        open one, which names a hold that is gone."""
        h = self.held()
        first = self.open(h)
        self.restart(h, store_too=True)
        sup_mod._store_record_position(str(h.state_dir), TID, 'STEP_4')
        self.put(h, {'tid': TID, 'reason': 'reconcile'})
        h.passes(2)
        second = self.open(h)
        self.assertEqual(second['supersedes'], first['request'])
        self.assertEqual(second['ext']['hold'], h.hold()['hold_id'])
        self.decide(h)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])


class Waiting(_Case):

    def test_an_expired_request_gets_a_successor(self):
        """The hold stays, whatever happens, and there is no limit."""
        h = self.held()
        row = h.hold()
        now = h.rec.ledger.now()
        for days in (4, 8, 12, 16):
            with mock.patch.object(h.rec.ledger, 'now',
                                   lambda d=days: now + d * 86400):
                h.passes(2)
        self.assertEqual(h.hold()['hold_id'], row['hold_id'])
        requests = self.requests(h)
        self.assertEqual(len(requests), 5)
        self.assertEqual({r['ext']['hold'] for r in requests},
                         {row['hold_id']})
        self.assertEqual(len(self.asked()), 5)

    def test_the_request_cannot_be_written(self):
        """Told at once, tried again on its time, and then asked."""
        h = self.started()
        dispatch(h, 'STEP_4')
        with mock.patch.object(dc, 'create_request', return_value=dc.Outcome(
                'LEDGER_WRITE_FAILED')) as tried:
            h.sup._decision_hold_pass()
            self.assertEqual((h.waits(), tried.call_count),
                             ('DECISION_NOT_RECORDED', 1))
            h.sup._decision_hold_pass()             # its time is not here
            self.assertEqual(tried.call_count, 1)
            h.passes(3)
            self.assertEqual(tried.call_count, 4)
        self.assertEqual((len(self.told), len(self.asked())), (1, 0))
        h.passes()
        self.assertEqual((len(self.asked()), h.waits()), (1, ''))

    def test_the_plan_cannot_be_shown_or_read(self):
        for text, code in (('# Plan\n' + 'x' * (cid.DISPLAY_LIMIT + 1),
                            'PLAN_NOT_SHOWABLE'), (None, 'PLAN_UNREADABLE')):
            h = self.started()
            dispatch(h, 'STEP_4')
            path = h.ticket_dir / 'simple-fix.md'
            if text is None:
                path.unlink()
            else:
                path.write_text(text)
            h.passes(2)
            self.assertEqual((h.waits(), self.requests(h), len(self.told)),
                             (code, [], 1))
            self.restart(h)                       # told once all the same
            h.passes(2)
            self.assertEqual((h.waits(), self.told[1:]), (code, []))
            path.write_text('# Plan\n')
            h.passes()
            self.assertEqual(len(self.asked()), 1)

    def test_a_busy_ledger(self):
        """Nothing is done on it. After half an hour a person is told."""
        h = self.held()
        self.decide(h)
        busy = dc.Asked('LEDGER_BUSY', '', None, None, set())
        with mock.patch.object(dc, 'asked', return_value=busy):
            h.passes()
            self.assertEqual((h.waits(), h.hold()['held'], len(self.told)),
                             ('FACTS_PENDING', 1, 1))
            h.passes(3)
        self.assertEqual(len(self.told), 2)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])

    def test_facts_that_are_not_settled(self):
        h = self.held()
        self.decide(h)
        with mock.patch.object(h.rec, 'settle', return_value=False):
            h.passes()
        self.assertEqual(h.waits(), 'FACTS_PENDING')
        self.assertIsNotNone(h.hold())

    def test_a_slow_ledger_does_not_starve_the_last_ticket(self):
        h = self.held()
        rows = [dict(h.hold(), tid=f'T-{n}') for n in range(1, 4)]
        seen = []

        def one(row):
            seen.append(row['tid'])
            h.sup._enforce_busy_until = time.monotonic() + 60
        with mock.patch.object(sup_mod, '_store_do', return_value=rows), \
                mock.patch.object(h.sup, '_clear_old_holds',
                                  return_value=True), \
                mock.patch.object(h.sup, '_decision_hold_locked', one):
            for _ in range(4):
                h.sup._enforce_busy_until = 0
                h.sup._decision_hold_pass()
        self.assertEqual(seen, ['T-1', 'T-2', 'T-3', 'T-1'])

    def test_a_second_click(self):
        """Of the start: the entry waits, the hold stays. Of the answer:
        the first one stands."""
        h = self.held()
        self.click(h, offset=60)
        h.passes(2)
        self.assertEqual((h.forks, len(self.requests(h))), ([], 1))
        self.assertIsNotNone(h.hold())
        self.assertTrue(self.decide(h).ok)
        self.assertTrue(self.decide(h).duplicate)
        self.assertEqual(self.decide(h, 'reject').code, 'REQUEST_USED')
        h.passes(2)
        self.assertEqual((self.spawned(h), self.queued(h)), (['STEP_4'], []))

    def test_a_cancelled_ticket(self):
        """Not asked about, told once, and asked about when that was wrong:
        a worker can write the manifest."""
        h = self.started()
        dispatch(h, 'STEP_4')
        with mock.patch.object(h.sup, '_facts_manifest',
                               lambda tid: {'stage': 'Canceled'}):
            h.passes(3)
        self.assertEqual((self.requests(h), self.told), ([], [
            (TID, spawn_hold.dropped_text(TID, 'TICKET_CANCELLED'))]))
        h.passes()
        self.assertEqual(len(self.asked()), 1)

    def test_the_row_cannot_be_written(self):
        """No hold is no reason to start, and none to stand still."""
        for answer, code in ((None, 'HOLD_STATE_UNKNOWN'), (0, '')):
            h = self.started()
            with mock.patch.object(sup_mod, '_store_set_hold',
                                   return_value=answer):
                self.assertFalse(dispatch(h, 'STEP_4'))
            self.assertEqual((h.forks, h.waits(), h.queued()),
                             ([], code, ['enforce-resume']))
            h.passes()
            self.assertIsNotNone(h.hold())
            self.assertEqual(len(self.asked()), 1)

    def test_the_place_after_an_answer_cannot_be_stored(self):
        h = self.held()
        self.decide(h, 'reject')
        with mock.patch.object(sup_mod, '_queue_append_entry',
                               side_effect=OSError(28, 'full')):
            h.passes(2)
            self.assertIsNotNone(h.hold())
            self.assertEqual(h.waits(), 'STEP_NOT_STORED')
        h.passes(3)
        self.assertEqual((self.spawned(h), h.hold()), (['STEP_3_5'], None))

    def test_not_ready(self):
        h = self.held()
        self.decide(h)
        h.sup._self_check = m.self_check(False)
        h.passes(2)
        self.assertIsNotNone(h.hold())

    def test_no_start_record_is_no_hold(self):
        h = self.harness(seed=SEMI)
        self.assertFalse(dispatch(h, 'STEP_4'))
        self.assertEqual((h.waits(), h.hold(), self.policies(h)),
                         ('NO_START_RECORD', None, []))

    def test_a_refused_start_is_judged_again(self):
        """The plan changed between two tries of the same start."""
        for change, step in ((False, 'SPAWNER_DOWN'), (True, None)):
            h = self.held()
            self.decide(h)
            with mock.patch.object(h.sup, '_enforce_guard',
                                   side_effect=sup_mod.EnforceRefused(
                                       TID, 'FACTS_PENDING')):
                h.passes(2)
            self.assertIn(TID, h.sup._spawn_retry)
            with mock.patch.object(h.sup, '_enforce_settled',
                                   side_effect=lambda tid: False):
                with h.sup._state_lock:
                    self.assertFalse(h.sup._spawn_retry_locked(TID))
            self.assertIn(TID, h.sup._spawn_retry)   # kept while it waits
            if change:
                self.plan(h, '# Another plan\n')
            with mock.patch.object(h.sup, '_dispatch_phase_locked') as full:
                h.passes()
            full.assert_not_called()
            self.assertEqual(self.spawned(h), [] if change else ['STEP_4'])
            self.assertEqual(h.hold() is not None, change)


class LastStep(_Case):
    """STEP_6: the judge is asked for a retro worker only, and a retro is
    no reason to keep a ticket from its end."""

    def last(self, needed, **kwargs):
        h = self.started(**kwargs)
        sup_mod._store_record_position(str(h.state_dir), TID, 'STEP_6')
        for module, name in ((sup_mod._phase_mod, 'needs_retro'),
                             (sup_mod._router_step_mod, 'retro_check')):
            patch = mock.patch.object(
                module, name, return_value=sup_mod._phase_mod.RetroDecision(
                    needed, (), False))
            patch.start()
            self.addCleanup(patch.stop)
        return h

    def left_out(self, h):
        return [line.split('|')[4].split(': ')[1]
                for line in h.log.read_text().splitlines()
                if '|META|retro|skip|' in line]

    def ended(self, h, *why):
        h.drain()
        self.assertTrue(h.rec.run_done(TID))
        self.assertEqual((h.forks, h.waits(), h.hold(), self.left_out(h)),
                         ([], '', None, list(why)))
        self.assertNotIn(TID, h.sup._spawn_retry)

    def test_nobody_is_asked_when_there_is_no_retro(self):
        for spoil in ('gone', 'slow'):
            h = self.last(False, seed=())
            h.merge_seen()  # else the ticket waits, for its question
            if spoil == 'gone':
                (h.ticket_dir / 'notes.md').unlink()
            else:
                h.sup._enforce_busy_until = time.monotonic() + 60
            with mock.patch.object(h.sup, '_judge_locked') as judge:
                self.assertTrue(dispatch(h, 'STEP_6'))
            judge.assert_not_called()
            self.ended(h)

    def test_a_retro_that_may_not_run_is_left_out(self):
        for spoil, why in (('gone', 'NOTES_UNREADABLE'),
                           ('never', 'STEP_3'), ('slow', 'FACTS_PENDING')):
            h = self.last(True, seed=())
            h.merge_seen()
            if spoil == 'gone':
                (h.ticket_dir / 'notes.md').unlink()
            elif spoil == 'slow':
                h.sup._enforce_busy_until = time.monotonic() + 60
            if spoil != 'never':
                h.rec.record_spawn_now(TID, 'STEP_4', 1, None)
            self.assertTrue(dispatch(h, 'STEP_6'))
            self.ended(h, why)

    def test_one_that_may_run_runs(self):
        h = self.last(True, seed=())
        h.rec.record_spawn_now(TID, 'STEP_4', 1, None)
        self.assertTrue(dispatch(h, 'STEP_6'))
        self.assertEqual((len(h.forks), self.left_out(h)), (1, []))
        self.assertFalse(h.rec.run_done(TID))

    def failing(self, exc):
        h = self.last(True, seed=())
        h.merge_seen()
        h.rec.record_spawn_now(TID, 'STEP_4', 1, None)
        self.fail_with(h, exc)
        return h

    def fail_with(self, h, exc):
        h.sup._enforce_guard = mock.Mock(side_effect=exc)

    def test_one_that_does_not_start(self):
        for exc, why in (
                (sup_mod.EnforceRefused(TID, 'SPAWN_NOT_RECORDED'),
                 'SPAWN_NOT_RECORDED'),
                (spawner_client.SpawnerError('NOT_ALLOWED', ''),
                 'NOT_ALLOWED'), (OSError(28, 'full'), 'OSError')):
            h = self.failing(exc)
            self.assertTrue(dispatch(h, 'STEP_6'))
            self.ended(h, why)

    def test_one_that_waits_and_then_does_not_start(self):
        """What goes away by itself is waited for; a fleetd that is not
        ready closes nothing either."""
        for again, why in ((sup_mod.EnforceRefused(TID, 'JUDGE_AGAIN'),
                            'JUDGE_AGAIN'), (None, 'NOTES_UNREADABLE')):
            for first in (sup_mod.EnforceRefused(TID, 'NOT_READY'),
                          spawner_client.SpawnerError('LIMIT_REACHED'),
                          spawner_client.SpawnerError('X', unknown=True)):
                h = self.failing(first)
                self.assertFalse(dispatch(h, 'STEP_6'))
                h.drain()
                self.assertFalse(h.rec.run_done(TID))
                self.assertIn(TID, h.sup._spawn_retry)
                if again:
                    self.fail_with(h, again)
                else:
                    (h.ticket_dir / 'notes.md').unlink()
                h.passes()
                self.ended(h, why)
                self.assertEqual(h.queued(), [])

    def test_stopped_after_the_line(self):
        """The next fleetd ends the run."""
        h = self.last(True, seed=())
        with mock.patch.object(h.sup, '_act_on_next_step_locked',
                               side_effect=SystemExit):
            with self.assertRaises(SystemExit):
                dispatch(h, 'STEP_6')
        self.restart(h)
        self.assertEqual(h.position(), 'STEP_6')
        self.assertTrue(dispatch(h, 'STEP_6'))
        self.ended(h, 'STEP_3', 'STEP_3')


class SlowLedger(_Case):
    """Every answer is slow, and the busy time is over before each cycle."""

    def cycles(self, h, n):
        with mock.patch.object(sup_mod, 'ENFORCE_SLOW_SECS', 0):
            for _ in range(n):
                h.sup._enforce_busy_until = 0
                h.passes()

    def test_the_two_passes_take_turns(self):
        h = self.started()
        dispatch(h, 'STEP_4')
        rec, other = h.rec, 'T-2'
        rec.record_start(other, 1, m.CLICK, 1, 0)
        self.put(h, {'tid': other, 'reason': 'dispatched'})
        asked = []
        with mock.patch.object(h.sup, '_spawn_retry_locked',
                               lambda tid: asked.append(tid) or False):
            self.cycles(h, 4)
            self.assertEqual(len(self.asked()), 1)
            self.assertTrue(self.decide(h).ok)
            self.cycles(h, 2)
        self.assertIsNone(h.hold())
        self.assertIn(other, asked)

    def test_one_that_is_not_looked_at_is_told(self):
        h = self.started()
        dispatch(h, 'STEP_4')
        with mock.patch.object(h.sup, '_enforce_busy', return_value=True):
            h.passes()
            self.assertEqual((h.waits(), self.told), ('FACTS_PENDING', []))
            h.passes(2)
        self.assertEqual(len(self.told), 1)
        h.passes()
        self.assertEqual((h.waits(), len(self.asked())), ('', 1))

    def test_another_code_stays(self):
        h = self.held()
        h.sup._spawn_holds.refused(TID, 'PLAN_UNREADABLE')
        with mock.patch.object(h.sup, '_enforce_busy', return_value=True):
            h.sup._decision_hold_pass()
        self.assertEqual(h.waits(), 'PLAN_UNREADABLE')


class SameAsRejected(_Case):

    def flags(self, h):
        return [r['ext']['same_as_rejected'] for r in self.requests(h)]

    def test_a_reconcile_that_changed_nothing(self):
        h = self.held()
        self.decide(h, 'reject')
        h.passes(2)
        h.worker(RECONCILED, 'PASS')
        self.restart(h)
        h.passes(2)
        self.assertEqual(self.flags(h), [False, True])
        self.assertIn('the same as one that a person rejected',
                      self.asked()[-1])
        self.restart(h)
        h.passes(2)
        self.assertEqual(self.flags(h), [False, True])
        self.assertEqual(len(self.told), 2)

    def test_changed_and_changed_back(self):
        h = self.held()
        old = (h.ticket_dir / 'simple-fix.md').read_text()
        self.decide(h, 'reject')
        h.passes(2)
        self.plan(h, '# Another plan\n')
        h.worker(RECONCILED, 'PASS')
        h.passes()
        for text, want in ((old, True), ('# Third\n', False)):
            self.plan(h, text)
            self.restart(h)                  # the five minutes begin again
            h.passes()
            self.assertEqual(self.flags(h)[-1], want)
            self.assertEqual('rejected:' in self.asked()[-1], want)

    def test_an_earlier_one_of_two(self):
        h = self.held()
        old = (h.ticket_dir / 'simple-fix.md').read_text()
        for text in ('# Another plan\n', old):
            self.decide(h, 'reject')
            h.passes(2)
            self.plan(h, text)
            h.worker(RECONCILED, 'PASS')
            h.passes()
        self.assertEqual(self.flags(h), [False, False, True])

    def test_one_that_was_approved_after_is_not(self):
        h = self.held()
        self.decide(h, 'reject')
        h.passes(2)
        h.worker(RECONCILED, 'PASS')
        h.passes()
        self.decide(h)
        self.assertEqual(
            dc.asked(h.rec.ledger, TID, 'x').rejected, set())


class SmallThings(_Case):

    def test_tries_are_counted_by_code_and_detail(self):
        """R4: what came before under the same code is another reason."""
        now = [1000]
        holds = spawn_hold.SpawnHolds(None, False, now=lambda: now[0])
        waits = []
        for detail in ('a', 'a', 'a', 'b', 'b'):
            holds.refused(TID, 'PLAN_UNREADABLE', detail)
            waits.append(holds._rows[TID]['again'] - now[0])
        self.assertEqual(waits, [60, 300, 900, 60, 300])
        # The spawner's codes, managed or not, are as they were.
        for detail in ('a', 'b', 'c'):
            holds.refused(TID, spawn_hold.EXCHANGE_NAME_TAKEN, detail)
        self.assertEqual(holds._rows[TID]['tries'], 3)

    def test_notices_in_turn(self):
        holds = spawn_hold.SpawnHolds(None, False)
        asks = {f'T-{n}': {'request': str(n)} for n in range(1, 6)}
        seen = [[t for t, _r, _x in holds.asked_notices(asks)]
                for _ in range(2)]
        self.assertEqual(seen, [['T-1', 'T-2', 'T-3'],
                                ['T-4', 'T-5', 'T-1']])
        holds.asked_told('T-1', '1')
        self.assertEqual([t for t, _r, _x in holds.asked_notices(asks)],
                         ['T-2', 'T-3', 'T-4'])
        for n in range(1, 6):
            holds.drop(f'T-{n}')
        seen = [t for _ in range(2) for t, _x in holds.dropped_notices()]
        self.assertEqual(set(seen), set(asks))
        waits = {tid: [('CANCELLED', 'x')] for tid in asks}
        seen = [t for _ in range(2) for t, *_x in holds.blocked_notices(waits)]
        self.assertEqual(set(seen), set(asks))

    def test_a_store_that_cannot_be_read_loses_no_mark(self):
        h = self.started()
        dispatch(h, 'STEP_4')
        (h.ticket_dir / 'simple-fix.md').unlink()
        h.passes()
        real = sup_mod._store_do
        with mock.patch.object(
                sup_mod, '_store_do', lambda state, act, what: None
                if what == 'held tickets' else real(state, act, what)), \
                mock.patch.object(sup_mod, '_store_held_tickets',
                                  return_value=[]):
            h.sup._spawn_hold_pass()
        h.passes(2)
        self.assertEqual((h.waits(), len(self.told)), ('PLAN_UNREADABLE', 1))

    def test_a_stage_put_right_takes_the_row_away(self):
        h = self.started()
        dispatch(h, 'STEP_4')
        for stage, rows in (('Canceled', 1), (None, 1), ('Ready', 0)):
            with mock.patch.object(h.sup, '_facts_manifest',
                                   lambda tid, s=stage: {'stage': s}):
                h.passes()
            self.assertEqual(len(h.sup._spawn_holds.dropped()), rows, stage)

    def test_two_openspec_changes_are_named(self):
        for mode, held in (((), False), (SEMI, False), (SEMI, True)):
            h = self.started(seed=mode)
            if held:
                dispatch(h, 'STEP_4')
            (h.ticket_dir / 'simple-fix.md').unlink()
            for name in ('a', 'b|c' + 'x' * 60):
                (h.root / 'openspec' / 'changes'
                 / f'{TID.lower()}-{name}').mkdir(parents=True)
            if not held:
                dispatch(h, 'STEP_4')
            h.passes(2)
            [(_tid, text)] = self.told
            self.assertIn('more than one openspec change', text)
            self.assertIn(f'changes.{TID.lower()}-a.{TID.lower()}-b_cxxx',
                          text)


class OtherHolds(_Case):
    """A gate's and a human hold of a managed deployment."""

    def test_the_gate_intake_does_not_run(self):
        """A worker can write that event."""
        h = self.started()
        found = {'data': {'reason': 'complex-ticket'}}
        with mock.patch.object(sup_mod, '_find_unreleased_gate_hold',
                               return_value=found):
            h.sup._gate_hold_intake_pass()
            self.assertIsNone(h.hold())
            h.sup._deployment = m.TWO_USER
            h.sup._gate_hold_intake_pass()
        self.assertEqual(h.hold()['hold_kind'], 'gate')

    def test_a_released_one_goes_on(self):
        """Nothing else would take the ticket up."""
        h = self.started(seed=())
        h.gate(1)
        self.assertTrue(dispatch(h, 'STEP_3'))
        self.assertEqual(h.hold()['hold_kind'], 'gate')
        h.gate(0)
        with mock.patch.object(sup_mod, '_queue_append_entry',
                               side_effect=OSError(28, 'full')):
            h.hold_pass()
        self.assertIsNotNone(h.hold())
        h.gate(0)
        h.hold_pass()
        self.assertEqual((h.hold(), h.queued()), (None, ['enforce-resume']))
        h.passes()
        self.assertEqual(self.spawned(h), ['STEP_3_5'])

    def test_a_row_that_was_not_written(self):
        h = self.started(seed=())
        h.gate(1)
        with mock.patch.object(sup_mod, '_store_set_hold',
                               return_value=None):
            self.assertFalse(dispatch(h, 'STEP_3'))
        self.assertEqual((h.waits(), h.position(), h.queued()),
                         ('HOLD_STATE_UNKNOWN', 'STEP_3', ['enforce-resume']))

    def test_the_hold_pass_leaves_a_decision_alone(self):
        h = self.held()
        self.decide(h)
        with mock.patch.object(gate_hold, 'reconcile_hold') as asked:
            h.hold_pass()
        asked.assert_not_called()
        self.assertIsNotNone(h.hold())


class Predicate(unittest.TestCase):

    def ask(self, answer, **row):
        return gate_hold.reconcile_hold(
            None, 'T-1', {'hold_kind': 'decision', 'hold_id': 'h',
                          'position': 'STEP_4', **row}, '/nowhere',
            decision_probe=lambda: answer)

    def test_the_answers(self):
        for answer, action, step in (
                ('approve', 'release', 'STEP_4'),
                ('reject', 'release', 'STEP_3_5'),
                ('', 'hold', 'STEP_4'), ('maybe', 'hold', 'STEP_4')):
            got = self.ask(answer)
            self.assertEqual((got.action, got.position, got.hold_id),
                             (action, step, 'h'))

    def test_no_limit_and_no_say_for_the_log(self):
        self.assertEqual(self.ask('', reconcile_cycle=99).action, 'hold')
        with mock.patch.object(gate_hold, '_gate_stop_recorded_for_hold',
                               return_value=True):
            self.assertEqual(self.ask('approve').action, 'release')


class Asked(_Case):
    """`decisions.asked`: which decision answers a hold."""

    def test_only_one_that_names_the_hold(self):
        h = self.held()
        hold = h.hold()['hold_id']
        asked = dc.asked(h.rec.ledger, TID, hold)
        self.assertEqual((asked.answer, asked.request['ext']['hold']),
                         ('', hold))
        compute = (lambda: cid.compute(
            TID, 'plan-approval', 'plan-v1',
            facts_mod.plan_sources(TID, str(h.root))))
        for ext, answer in (({}, ''), ({'hold': 'another'}, ''),
                            ({'hold': hold}, 'approve')):
            dc.request_and_decide(
                h.rec.ledger, TID, 'plan-approval', compute, 'approve-plan',
                ['approve', 'reject'], 'approve', OPERATOR, 'terminal',
                lambda *a: True, ext=ext)
            self.assertEqual(dc.asked(h.rec.ledger, TID, hold).answer, answer)
        self.assertEqual(dc.asked(h.rec.ledger, 'T-9', hold).answer, '')

    def test_a_record_that_fits_no_request(self):
        h = self.held()
        self.decide(h)
        with mock.patch.object(dc, '_tied', return_value=False):
            self.assertEqual(dc.asked(h.rec.ledger, TID,
                                      h.hold()['hold_id']).answer, '')


class Store(unittest.TestCase):
    """`decision` in an existing store (no new schema version)."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / 'fleet-state.db'
        with store.FleetStore(self.path) as st:
            st.record_position('T-1', 'STEP_4')
            st.set_hold('T-1', 'gate', 'g', 'why', 3)
            st.record_position('T-2', 'STEP_5#1')

    def rows(self):
        with store.FleetStore(self.path) as st:
            return [tuple(row) for row in st.conn.execute(
                'SELECT * FROM tickets ORDER BY tid')]

    def schema(self):
        # Not through the store: opening it makes an index that is missing.
        conn = sqlite3.connect(self.path)
        self.addCleanup(conn.close)
        return sorted(
            (kind, name, (sql or '').replace(
                store._DECISION_CHECK, store._HOLD_CHECK).replace(
                    '"tickets"', 'tickets'))
            for kind, name, sql in conn.execute(
                'SELECT type, name, sql FROM sqlite_master'))

    def test_the_first_one_widens_the_table_and_keeps_everything(self):
        rows, schema = self.rows(), self.schema()
        with store.FleetStore(self.path) as st:
            st._allow_decision_holds()
            self.assertEqual(st.version(), store.SCHEMA_VERSION)
        self.assertEqual((self.schema(), self.rows()), (schema, rows))
        with store.FleetStore(self.path) as st:
            for n in (1, 2):
                self.assertEqual(st.set_hold('T-2', 'decision', f'd{n}',
                                             'r', 4), 1)
                row = st.get_ticket('T-2')
                self.assertEqual((row['hold_kind'], row['hold_attempts'],
                                  row['position']),
                                 ('decision', 0, 'STEP_5#1'))
                self.assertEqual(st.set_hold('T-2', 'decision', 'd9'), 0)
                st.release_hold('T-2', f'd{n}')
            with self.assertRaises(sqlite3.IntegrityError):
                st.set_hold('T-2', 'other', 'x')

    def test_one_that_fails_changes_nothing(self):
        rows, schema = self.rows(), self.schema()
        with store.FleetStore(self.path) as st:
            real = st.conn

            class Broken:
                def __getattr__(self, name):
                    return getattr(real, name)

                def __setattr__(self, name, value):
                    setattr(real, name, value)

                def execute(self, sql, *args):
                    if 'RENAME' in sql:
                        raise sqlite3.OperationalError('disk full')
                    return real.execute(sql, *args)
            st._conn = Broken()
            with self.assertRaises(sqlite3.OperationalError):
                st.set_hold('T-2', 'decision', 'd')
            st._conn = real
            self.assertFalse(real.in_transaction)
        self.assertEqual((self.rows(), self.schema()), (rows, schema))
        with store.FleetStore(self.path) as st:
            self.assertEqual(st.set_hold('T-2', 'decision', 'd'), 1)

    def test_other_holds_leave_the_table_as_it_is(self):
        with store.FleetStore(self.path) as st:
            st.set_hold('T-2', 'human', 'h')
            sql = st.conn.execute("SELECT sql FROM sqlite_master WHERE "
                                  "name = 'tickets'").fetchone()['sql']
        self.assertIn(store._HOLD_CHECK, sql)

    def test_an_unknown_table_is_refused(self):
        with store.FleetStore(self.path) as st:
            with mock.patch.object(store, '_HOLD_CHECK', 'CHECK (other)'), \
                    self.assertRaises(sqlite3.DatabaseError):
                st.set_hold('T-2', 'decision', 'd')


class NotManaged(_Case):

    def test_everything_shared_is_as_it_was(self):
        """Against a recording of the version before this slice."""
        want = json.loads((HERE / 'fixtures'
                           / 'enforce-approvals-unmanaged.json').read_text())
        got = _unmanaged_approvals_trace.trace()
        for key in want:
            self.assertEqual(got[key], want[key], key)
        self.assertEqual(set(got), set(want))

    def test_a_two_user_fleetd_asks_nothing_of_this(self):
        h = self.harness(deployment=m.TWO_USER)
        with mock.patch.multiple(
                h.rec, judge_inputs=mock.DEFAULT, question=mock.DEFAULT,
                record_policy_now=mock.DEFAULT) as asked, \
                mock.patch.object(h.sup, '_judged_locked') as judged:
            h.queue()
            h.sup._children.remove(TID)
            dispatch(h, 'STEP_4')
            h.sup._children.remove(TID)
            dispatch(h, 'STEP_5')
            h.passes(2)
            for name, call in {**asked, 'judged': judged}.items():
                self.assertFalse(call.called, name)
        self.assertEqual(len(h.forks), 3)


if __name__ == '__main__':
    unittest.main()
