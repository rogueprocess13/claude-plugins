"""Open questions in a managed deployment (control-enforcement, slice E2d):
the hold, one request per question, what an answer releases and where it
leads, a worker's hold block, and a ticket whose pull request is merged.

Drives the real supervisor through `_managed.ManagedHarness`. No worker is
forked, no model runs, nothing leaves the machine. There is no route that
takes an answer yet: `answer` calls the ledger's own function.
"""

import hashlib
import io
import json
import os
import re
import subprocess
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
import _unmanaged_questions_trace  # noqa: E402
import test_enforce_approvals as ea  # noqa: E402
from fleetd import content_id as cid  # noqa: E402
from fleetd import decisions as dc  # noqa: E402
from fleetd import facts as facts_mod  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import redact  # noqa: E402
from fleetd import spawn_hold  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402

NOTIFY_STOP = sup_mod._notify_gate_stop  # the harness puts a stub there

TID = m.TID
TYPE = 'open-question-answer'
AUTO = ('META|autonomy|info|auto', 'META|complexity|info|simple')
VERIFIED = 'VERIFY|verify|done|pass'
PR = ('acme/web', 12)
dispatch = ea.dispatch


def bullets(*texts, mark='-'):
    return '# Notes\n\n## Open Questions\n\n' + ''.join(
        f'{mark} [needs-human] {text}\n' for text in texts)


def block(*questions, reason='stuck', **more):
    """The line the pipeline writes for a worker's hold block."""
    return 'META|human-hold|waiting|' + json.dumps({
        'parse_status': 'ok', 'reason': reason, 'blocks': 'it',
        'questions': [
            {'id': n, 'text': q} if isinstance(q, str) else {'id': n, **q}
            for n, q in enumerate(questions, 1)], **more})


class _Case(ea._Case):

    def setUp(self):
        self.comments, self.cleared = [], []
        self.flag = 'cleared'
        for name, value in (
                ('post_human_hold_comment',
                 lambda *a, **k: self.comments.append((a, k))),
                ('clear_needs_info_on_release',
                 lambda tid, **k: self.cleared.append(tid) or self.flag),
                ('_emit_human_hold_released', lambda *a, **k: None)):
            patch = mock.patch.object(gate_hold, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    def harness(self, *args, **kwargs):
        h = super().harness(*args, **kwargs)
        # The tracker comment is a stub here, but not the harness's own.
        patch = mock.patch.object(
            gate_hold, 'clear_needs_info_on_release',
            lambda tid, **k: self.cleared.append(tid) or self.flag)
        patch.start()
        self.addCleanup(patch.stop)
        return h

    def auto(self, **kwargs):
        """An `auto` ticket, its implement step about to start."""
        return self.started(seed=AUTO, complexity='simple', **kwargs)

    def asks(self, h):
        return [r for r in h.records()
                if r['kind'] == 'request' and r['type'] == TYPE]

    def shown(self, h):
        return [r['ext']['text'] for r in self.asks(h)]

    def copy(self, h, request):
        """The content of a request again, from control's own copies."""
        blobs = Path(h.rec.root) / 'blobs'
        text = request['ext']['text'].encode()
        for name in request['ext']['blobs']:
            data = (blobs / name).read_bytes()
            for section in request['ext']['blobs']:
                got = cid.compute(
                    TID, TYPE, 'question-v1', cid.QuestionSource(
                        None, hashlib.sha256(data).hexdigest(), text=data,
                        section=(blobs / section).read_bytes()))
                if got.ok and got.content_id == request['content_id']:
                    return got
        raise AssertionError(f'no copy of {text}')

    def answer(self, h, answer='answered', request=None, channel='dashboard',
               text='The left one.'):
        request = request or self.asks(h)[-1]
        got = dc.record_decision(
            h.rec.ledger, request['request'], answer, ea.OPERATOR, channel,
            None, request['content_id'], request['snapshot']['sha256'],
            lambda *a: True, lambda: self.copy(h, request),
            ext={'text': text})
        self.assertEqual(got.code, dc.OK, got)
        return got.record

    def question_hold(self, h):
        row = h.hold()
        return row and (row['hold_reason'], row['position'])

    def intake(self, h):
        h.sup._human_hold_intake_last_run = None
        h.sup._human_hold_intake_due()

    def blocks(self, h):
        """The hold blocks a person was asked about."""
        return len({r['ext']['block'] for r in self.asks(h)} - {''})

    def log(self, h, word):
        return [line for line in h.log.read_text().splitlines()
                if word in line]


class Held(_Case):

    def test_an_auto_ticket_is_held_and_asked_once(self):
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        self.assertTrue(dispatch(h, 'STEP_4'))
        h.passes(5)
        self.assertEqual((self.question_hold(h), h.forks, h.waits()),
                         (('question-open', 'STEP_4'), [], ''))
        (request,) = self.asks(h)
        self.assertEqual(request['options'], ['answered'])
        self.assertEqual((request['ext']['key'], request['ext']['text'],
                          request['ext']['epoch'], request['position']),
                         (facts_mod.question_key('Which one?'), 'Which one?',
                          1, 'STEP_4'))
        self.assertEqual(request['plan_id'],
                         h.rec.plan_now(TID).content_id)
        self.assertEqual(len(self.asked()), 1)
        self.assertIn('`Which one?`', self.asked()[0])

    def test_at_every_step_in_every_mode(self):
        """Design 3.2: every worker from the gate's far side on."""
        for mode in ('auto', 'semi-auto', 'manual'):
            for step, index in (('STEP_3_5', 0), ('STEP_4', 0),
                                ('STEP_4_5', 0), ('STEP_4_6', 0),
                                ('PR_ITERATE', 0), ('STEP_5', 0),
                                ('STEP_5', 1), ('STEP_6', 0)):
                with self.subTest(mode=mode, step=step, index=index):
                    h = self.started(seed=(f'META|autonomy|info|{mode}',))
                    self.notes(h, bullets('Which one?'))
                    dispatch(h, step, index)
                    h.passes(2)
                    self.assertEqual((self.question_hold(h)[0], h.forks),
                                     ('question-open', []))
                    self.assertEqual(len(self.asks(h)), 1)
                    self.assertFalse(h.rec.run_done(TID))

    def test_the_worker_cannot_take_it_back(self):
        """Whatever becomes of the bullet, the section or the file."""
        for after in (bullets(), bullets(''), bullets('Which one? Yes.'),
                      bullets('Which one?').replace('- [n', '- [x] [n'),
                      bullets('~~Which one?~~ Answered: left'), '', None):
            with self.subTest(after=after):
                h = self.auto()
                self.notes(h, bullets('Which one?'))
                dispatch(h, 'STEP_4')
                h.passes()
                if after is None:
                    (h.ticket_dir / 'notes.md').unlink()
                else:
                    self.notes(h, after)
                h.passes(3)
                self.assertEqual(self.question_hold(h),
                                 ('question-open', 'STEP_4'))
                self.assertEqual((h.forks, self.shown(h)),
                                 ([], ['Which one?']))

    def test_a_changed_question_is_another_one(self):
        """An answer holds for the text the person read."""
        h = self.auto()
        self.notes(h, bullets('Which one of them is it?'))
        dispatch(h, 'STEP_4')
        h.passes()
        self.notes(h, bullets('Which one of them is it? May I drop it all?'))
        self.answer(h)
        h.passes(2)
        self.assertEqual(self.shown(h), [
            'Which one of them is it?',
            'Which one of them is it? May I drop it all?'])
        self.assertEqual((self.question_hold(h)[0], h.forks),
                         ('question-open', []))

    def test_a_question_changed_before_the_answer(self):
        h = self.auto()
        self.notes(h, bullets('Which one of them is it?'))
        dispatch(h, 'STEP_4')
        h.passes()
        self.notes(h, bullets('Which one of them is it? May I drop it all?'))
        h.passes()
        self.answer(h)
        h.passes(2)
        self.assertEqual(len(self.asks(h)), 2)
        self.assertEqual((self.question_hold(h)[0], h.forks),
                         ('question-open', []))

    def test_a_section_too_large_to_show(self):
        h = self.auto()
        self.notes(h, bullets('Which one?') + 'more\n' * 100000)
        dispatch(h, 'STEP_4')
        h.passes()
        self.assertEqual((h.waits(), self.shown(h)), ('', ['Which one?']))

    def test_a_question_without_a_text_and_a_long_one(self):
        long = 'why ' * 400
        for first, second in (('', ''), (long + 'a', long + 'b')):
            with self.subTest(first=first[-6:]):
                h = self.auto()
                self.notes(h, bullets(first, second))
                dispatch(h, 'STEP_4')
                h.passes()
                self.answer(h)
                h.passes()
                asked = self.shown(h)
                self.assertEqual(len(asked), 2)
                self.assertEqual(len({r['ext']['key']
                                      for r in self.asks(h)}), 2)
                self.answer(h)
                h.passes(2)
                self.assertEqual(self.spawned(h), ['STEP_3_5'])

    def test_the_text_is_data(self):
        h = self.auto()
        self.notes(h, bullets('A `x` <!channel> <http://a|b> ‮\x07'
                              + 'y' * 400))
        dispatch(h, 'STEP_4')
        h.passes()
        (text,) = self.asked()
        said = text.split('The worker asks: ')[1].split('. Answer it')[0]
        self.assertTrue(said.startswith("`A 'x' (!channel)"), said)
        self.assertEqual(said.count('`'), 2)
        self.assertLessEqual(len(said), spawn_hold.SHOWN_LIMIT + 2)
        for bad in '<>\x07‮':
            self.assertNotIn(bad, said)

    def test_notes_that_cannot_be_read(self):
        h = self.auto()
        (h.ticket_dir / 'notes.md').unlink()
        dispatch(h, 'STEP_4')
        h.passes()
        self.assertEqual((h.waits(), h.hold(), h.forks),
                         ('NOTES_UNREADABLE', None, []))


class Answered(_Case):

    def test_the_answer_and_only_that_releases(self):
        h = self.auto()
        self.notes(h, bullets('Which one?', 'And when?'))
        dispatch(h, 'STEP_4')
        h.passes(2)
        self.assertEqual(self.shown(h), ['Which one?'])
        self.answer(h)
        h.passes(2)
        # The next one, in the same hold.
        self.assertEqual((self.shown(h), h.forks),
                         (['Which one?', 'And when?'], []))
        self.assertEqual(len({r['ext']['hold'] for r in self.asks(h)}), 1)
        self.assertEqual(len(self.asked()), 2)
        self.answer(h)
        h.passes(2)
        self.assertEqual((h.hold(), self.spawned(h)), (None, ['STEP_3_5']))
        self.assertEqual(h.rec.open_of(TID), 'none')

    def test_the_bullet_that_stays_is_not_asked_again(self):
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        self.answer(h)
        h.passes()
        h.worker()
        h.passes(2)
        self.assertEqual((h.hold(), len(self.asks(h))), (None, 1))

    def test_an_answer_is_written_down_once(self):
        h = self.auto()
        self.notes(h, bullets('Which one?', 'And when?'))
        dispatch(h, 'STEP_4')
        h.passes()
        self.answer(h)
        h.passes(2)
        before = len(h.records())
        h.passes(3)
        self.assertEqual(len(h.records()), before)

    def test_a_question_released_before_its_answer(self):
        """The next one is asked, not that one for ever."""
        h = self.auto()
        self.notes(h, bullets('Which one?', 'And when?'))
        dispatch(h, 'STEP_4')
        h.passes()
        with h.rec._lock:
            entry, _ = h.rec.index.tickets[TID].questions.values()
            entry['state'] = facts_mod.RELEASED
        h.passes()
        self.assertEqual(self.shown(h), ['Which one?', 'And when?'])

    def test_what_does_not_count(self):
        """A decision below `enforced`, one of another run, a voided one."""
        for spoil in ('level', 'epoch', 'approval'):
            with self.subTest(spoil=spoil):
                h = self.auto()
                self.notes(h, bullets('Which one?'))
                dispatch(h, 'STEP_4')
                h.passes()
                if spoil == 'approval':
                    # A person's yes to the plan, with the key named.
                    h.rec._judge(10 ** 6, TID, 'approve', None)
                else:
                    record = self.answer(h)
                    if spoil == 'level':
                        record['assurance'] = 'cooperative'
                    else:
                        self.asks(h)
                        h.rec.ledger.index.requests[record['request']][
                            'ext']['epoch'] = 2
                h.passes(2)
                self.assertEqual((self.question_hold(h)[0], h.forks),
                                 ('question-open', []))

    def test_an_answer_in_the_back_off_is_seen_at_once(self):
        """R2: only the asking waits for its time."""
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        self.answer(h)
        for _ in range(5):
            h.sup._spawn_holds.refused(TID, 'DECISION_NOT_RECORDED', 'X')
        h.sup._ledger_passes()
        self.assertEqual(h.hold(), None)

    def test_an_answer_while_fleetd_was_down(self):
        for lost in (False, True):
            with self.subTest(store=lost):
                h = self.auto()
                self.notes(h, bullets('Which one?'))
                dispatch(h, 'STEP_4')
                h.passes()
                self.answer(h)
                self.restart(h, store_too=lost)
                if lost:
                    sup_mod._store_record_position(
                        str(h.state_dir), TID, 'STEP_4')
                    with mock.patch.object(
                            h.sup, '_ask_person_locked') as again:
                        h.queue()
                        h.passes()
                    self.assertFalse(again.called)
                h.passes(2)
                self.assertEqual((h.hold(), len(self.asks(h))), (None, 1))
                self.assertEqual(len(h.forks), 1)

    def test_an_expired_request_gets_a_successor_and_one_notice(self):
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        later = h.rec.ledger.now() + 73 * 3600
        with mock.patch.object(h.rec.ledger, 'now', lambda: later):
            h.passes()
        first, second = self.asks(h)
        self.assertEqual(second['supersedes'], first['request'])
        self.assertEqual(second['ext']['key'], first['ext']['key'])
        self.assertIn('replaces an earlier request', self.asked()[1])

    def test_a_question_then_the_plan_and_a_question_again(self):
        """One hold at a time, whichever is due."""
        h = self.started()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes(2)
        self.assertEqual([r['type'] for r in self.requests(h)], [TYPE])
        self.answer(h)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        h.worker(ea.RECONCILED, 'PASS')
        h.passes()
        self.assertEqual([r['type'] for r in self.requests(h)],
                         [TYPE, 'plan-approval'])
        # A question appears while the plan waits for a person.
        self.decide(h, request=self.requests(h)[-1])
        self.notes(h, bullets('Which one?', 'And when?'))
        h.passes(3)
        self.assertEqual(self.shown(h), ['Which one?', 'And when?'])
        self.assertEqual(self.question_hold(h)[0], 'question-open')
        self.assertEqual(self.spawned(h), ['STEP_3_5'])


class Place(_Case):
    """Where the answer leads (3.19)."""

    def verify_asked(self, text='Which one?'):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        dispatch(h, 'STEP_4_5')
        self.notes(h, bullets(text))
        h.worker((VERIFIED,), 'PASS')
        h.passes(2)
        self.assertEqual(self.question_hold(h), ('question-open', 'STEP_4_5'))
        return h

    def test_verify_runs_again_and_nothing_else(self):
        h = self.verify_asked()
        before = self.spawned(h)
        self.answer(h)
        h.passes(2)
        self.assertEqual(self.spawned(h), before + ['STEP_4_5'])
        self.assertEqual([r['type'] for r in self.requests(h)], [TYPE])

    def test_another_plan_goes_to_the_reconcile_step(self):
        """Also when it changes in the cycle of the answer."""
        for spoil in ('changed', 'gone'):
            with self.subTest(spoil=spoil):
                h = self.verify_asked()
                self.answer(h)
                if spoil == 'changed':
                    self.plan(h, '# Another plan\n')
                else:
                    (h.ticket_dir / 'simple-fix.md').unlink()
                h.passes()
                self.assertEqual(h.position(), 'STEP_3_5')

    def test_asked_before_the_implement_step(self):
        """Its answer belongs into the plan, also of the same plan."""
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        self.answer(h)
        h.passes()
        h.sup._ledger_passes()
        h.sup._children.remove(TID)
        dispatch(h, 'STEP_4')
        h.drain()
        self.assertEqual(h.rec.answered_place(TID, 'STEP_4_5'), 'STEP_3_5')

    def test_the_second_step_of_a_sequence(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        dispatch(h, 'STEP_5', 1)
        self.notes(h, bullets('Which one?'))
        h.worker(('MAINTENANCE|wiki|done|ok',), 'PASS')
        h.passes()
        self.assertEqual(self.question_hold(h), ('question-open', 'STEP_5#1'))
        self.answer(h)
        h.passes(2)
        self.assertEqual(self.spawned(h),
                         ['STEP_4', 'STEP_5#1', 'STEP_5#1'])


class Merge(_Case):

    def test_a_question_just_before_the_merge(self):
        """T: `auto`, asked by the review worker."""
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        self.assertEqual(h.sup._enforce_merge(TID, 'auto'), '')
        self.notes(h, bullets('Which one?'))
        self.assertEqual(h.sup._enforce_merge(TID, 'auto'), 'QUESTION_OPEN')
        # On record now: the worker cannot take it back.
        self.notes(h, bullets())
        self.assertEqual(h.sup._enforce_merge(TID, 'auto'), 'QUESTION_OPEN')

    def test_a_block_holds_the_merge_too(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        h.add(block('Which one?'))
        self.assertEqual(h.sup._enforce_merge(TID, 'auto'), 'QUESTION_OPEN')

    def test_a_ledger_that_does_not_answer(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        with mock.patch.object(dc, 'answers',
                               return_value=dc.Answers('BUSY', {}, {})):
            self.assertEqual(h.sup._enforce_merge(TID, 'auto'), 'NOT_READY')

    def test_the_review_runs_again_after_the_answer(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        dispatch(h, 'STEP_4_6')
        self.notes(h, bullets('Which one?'))
        h.worker(('PR-REVIEW|pr-review|done|pass',), 'PASS')
        h.passes(2)
        self.assertEqual(self.question_hold(h), ('question-open', 'STEP_4_6'))
        self.answer(h)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_4_6', 'STEP_4_6'])


class Merged(_Case):
    """3.16a: a late question does not keep a merged ticket from its end."""

    def late(self, how='merged', notes=bullets('Which one?')):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        rows = []
        h.sup._merge_poll_observations = lambda: rows
        with h.rec._lock:
            facts = h.rec.index.tickets[TID]
            facts.prs_seen.append(PR)
            if how != 'unverified':
                facts.prs_verified.append(PR)
            if how == 'over':
                facts.prs_seen_over = 1
            if how == 'two':
                facts.prs_seen.append(('acme/web', 13))
            since = facts.since
        state = {'merged': 'merged', 'closed': 'closed', 'two': 'merged',
                 'unverified': 'merged', 'old': 'merged',
                 'over': 'merged'}.get(how)
        if state:
            rows.append({'kind': 'merge', 'tid': TID, 'repo': PR[0],
                         'pr': PR[1], 'state': state,
                         'observed_at': '2000-01-01T00:00:00Z'
                         if how == 'old' else since})
        if how == 'worker':
            h.add('META|auto-merge|info|observed: merged by worker '
                  'acme/web#12', 'META|pr-auto-merge|done|12')
        if how == 'called':
            h.rec.line_written(TID, 'merge-attempt',
                               'META|pr-auto-merge|done|12')
        if notes is None:
            (h.ticket_dir / 'notes.md').unlink()
        else:
            self.notes(h, notes)
        return h

    def left(self, h):
        return [text for _tid, text in self.told if 'is merged' in text]

    def test_the_rest_is_left_out_and_the_run_ends(self):
        for index, notes, word in (
                (0, bullets('Which one?'), '`Which one?`'),
                (1, bullets('Which one?'), '`Which one?`'),
                (0, None, 'cannot be read')):
            with self.subTest(index=index, word=word):
                h = self.late(notes=notes)
                dispatch(h, 'STEP_5', index)
                h.passes(3)
                self.assertEqual((h.hold(), self.spawned(h)),
                                 (None, ['STEP_4']))
                self.assertTrue(h.rec.run_done(TID))
                self.assertEqual(len(self.log(h, 'is left out')), 1)
                (text,) = self.left(h)
                self.assertIn(word, text)
                self.assertEqual(self.asks(h), [])
                self.assertEqual(h.sup._spawn_holds.dropped(), [])
                h.passes(2)
                self.assertEqual(len(self.left(h)), 1)

    def test_told_after_a_kill_at_the_end(self):
        h = self.late()
        with mock.patch.object(h.sup, '_spawn_hold_pass'):
            dispatch(h, 'STEP_5')
            h.sup._drain_offlock()
        h.drain()
        self.assertTrue(h.rec.run_done(TID))
        self.restart(h)
        h.passes(2)
        self.assertEqual(len(self.left(h)), 1)

    def test_not_merged_by_controls_own_record_holds(self):
        for how in ('none', 'closed', 'worker', 'called', 'unverified',
                    'two', 'old', 'over'):
            for step in ('STEP_5', 'STEP_6'):
                with self.subTest(how=how, step=step):
                    h = self.late(how)
                    dispatch(h, step)
                    h.passes(2)
                    self.assertEqual(self.question_hold(h)[0],
                                     'question-open')
                    self.assertFalse(h.rec.run_done(TID))
                    self.assertEqual(self.left(h), [])
                    self.assertEqual(self.log(h, 'is left out'), [])

    def test_fleetds_own_read_at_the_merge_counts(self):
        for who in ('fleetd', 'worker'):
            h = self.late('none')
            h.rec.line_written(
                TID, 'merge-attempt',
                f'META|auto-merge|info|observed: merged by {who} '
                f'acme/web#12', {'generation': 7})
            self.assertTrue(h.sup._merged(TID))
            h.drain()
            self.restart(h)
            h.sup._merge_poll_observations = lambda: []
            with h.rec._lock:
                facts = h.rec.index.tickets[TID]
                facts.prs_seen, facts.prs_verified = [PR], [PR]
            self.assertTrue(h.sup._merged(TID))
            # A note of the run before counts for nothing.
            with h.rec._lock:
                facts.floor_gen = 7
            self.assertFalse(h.sup._merged(TID))

    def test_merged_while_the_question_waits(self):
        h = self.late('none')
        dispatch(h, 'STEP_6')
        h.passes()
        self.assertEqual(self.question_hold(h)[0], 'question-open')
        with mock.patch.object(h.sup, '_merged', return_value=True), \
                mock.patch.object(h.sup, '_merge_poll_observations',
                                  lambda: []):
            row = dict(h.hold(), position='STEP_5')
            with h.sup._state_lock:
                h.sup._question_hold_locked(row, True)
            h.passes()
        self.assertTrue(h.rec.run_done(TID))
        self.assertEqual(len([r for r in h.records()
                              if r['kind'] == 'void']), 1)

    def test_merged_with_a_question_at_an_earlier_step(self):
        """An old merged pull request does not skip what is still to do."""
        h = self.late()
        dispatch(h, 'STEP_4')
        h.passes(2)
        self.assertEqual(self.question_hold(h)[0], 'question-open')


class Block(_Case):
    """A worker's hold block (3.17, 3.18)."""

    def stopped(self, *questions, step='STEP_4', **more):
        h = self.auto()
        dispatch(h, step)
        h.worker((block(*questions, **more),))
        h.passes(2)
        return h

    def test_held_once_and_counted_once(self):
        h = self.stopped('Which one?')
        row = h.hold()
        self.assertEqual((row['hold_kind'], row['hold_reason'],
                          row['position'], self.blocks(h)),
                         ('decision', 'question-open', 'STEP_4', 1))
        for _ in range(3):
            self.intake(h)
            h.passes()
        self.assertEqual((len(self.asks(h)), len(self.asked()),
                          len(self.comments)), (1, 1, 1))
        (args, kwargs), = self.comments
        self.assertEqual(args[3], [(1, '`Which one?`')])
        self.assertTrue(kwargs['dashboard'])

    def test_the_intake_holds_a_ticket_nothing_else_goes_on_with(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.add(block('Which one?'))
        self.intake(h)
        self.assertIsNone(h.hold())  # its worker runs
        h.sup._children.remove(TID)
        self.intake(h)
        self.assertEqual(self.question_hold(h), ('question-open', 'STEP_4'))

    def test_a_tracker_comment_is_never_asked_about(self):
        with mock.patch.object(gate_hold, 'probe_human_answer') as probe:
            h = self.stopped('Which one?')
            h.hold_pass()
            self.intake(h)
            h.hold_pass()
        self.assertFalse(probe.called)
        self.assertEqual(self.question_hold(h)[0], 'question-open')

    def test_the_answer_ends_the_block(self):
        h = self.stopped('Which one?')
        self.answer(h)
        h.passes(2)
        self.assertEqual(len(self.log(h, '|META|human-hold-released|')), 1)
        self.assertEqual((self.cleared, h.hold()), ([TID], None))
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_4'])
        h.sup._children.remove(TID)
        for _ in range(2):
            self.intake(h)
            h.passes()
        row = sup_mod._store_get_ticket(str(h.state_dir), TID)
        self.assertEqual((row['held'], len(self.asks(h))), (0, 1))
        self.assertEqual(len(self.log(h, '|META|human-hold-released|')), 1)

    def test_one_of_two_answered(self):
        """M1: the rest of the block still holds."""
        h = self.stopped('Which one?', 'And when?')
        self.answer(h)
        h.passes(2)
        self.intake(h)
        self.assertEqual(self.shown(h), ['Which one?', 'And when?'])
        self.assertEqual((self.log(h, 'human-hold-released'), self.cleared),
                         ([], []))
        self.assertEqual(self.blocks(h), 1)
        self.answer(h)
        h.passes()
        self.assertIsNone(h.hold())

    def test_a_kill_before_the_line(self):
        """Between the decision, the flag, the line and the release."""
        for broken in ('flag', 'line', 'row'):
            with self.subTest(broken=broken):
                h = self.stopped('Which one?')
                self.answer(h)
                target = {
                    'flag': (gate_hold, 'clear_needs_info_on_release'),
                    'line': (sup_mod, '_append_pipeline_log_line'),
                    'row': (sup_mod, '_store_release_hold')}[broken]
                with mock.patch.object(
                        *target, side_effect=SystemExit):
                    with self.assertRaises(SystemExit):
                        h.sup._decision_hold_pass()
                self.restart(h)
                self.intake(h)
                h.passes(2)
                self.assertEqual(
                    len(self.log(h, '|META|human-hold-released|')), 1)
                self.assertEqual((h.hold(), len(self.asks(h))), (None, 1))

    def test_the_flag_could_not_be_cleared(self):
        """The ticket goes on; the intake does the rest later."""
        h = self.stopped('Which one?')
        self.answer(h)
        self.flag = 'failed'
        h.passes()
        self.assertEqual((h.hold(), self.log(h, 'human-hold-released')),
                         (None, []))
        h.sup._children.remove(TID)
        self.flag = 'cleared'
        self.intake(h)
        self.assertEqual(len(self.log(h, '|META|human-hold-released|')), 1)
        self.assertIsNone(h.hold())

    def test_a_block_that_names_no_question(self):
        """3.20: it is not released without an answer."""
        for reason in ('It is broken', ''):
            with self.subTest(reason=reason):
                h = self.stopped(reason=reason)
                h.passes(2)
                self.assertEqual(self.question_hold(h),
                                 ('question-open', 'STEP_4'))
                self.assertIn(reason or facts_mod.EMPTY_QUESTION,
                              self.shown(h)[0])
                self.answer(h)
                h.passes()
                self.assertIsNone(h.hold())

    def test_the_answers_a_worker_offers(self):
        h = self.stopped({'text': 'Which one?', 'options': [
            'left', 'Right!', 'answered', 'left', 7, 'x' * 33, 'approve',
            'reject',
            *(f'o{n}' for n in range(20))]})
        (request,) = self.asks(h)
        self.assertEqual(len(request['options']), 16)
        self.assertEqual((request['options'][:2], request['options'][-1]),
                         (['left', 'o0'], 'answered'))
        self.assertEqual(request['ext']['options_by'], 'worker')
        self.answer(h, 'left')
        h.passes()
        self.assertIsNone(h.hold())

    def test_while_the_plan_is_written(self):
        """The step that asked runs again; a bullet of its draft holds
        nothing yet."""
        h = self.auto()
        dispatch(h, 'STEP_1')
        self.notes(h, bullets('A draft?'))
        h.worker((block('Which one?'), 'APPRAISE|appraise|done|ok'), 'PASS')
        h.passes(2)
        self.assertEqual((self.question_hold(h), self.shown(h)),
                         (('question-open', 'STEP_1'), ['Which one?']))
        self.answer(h)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_1', 'STEP_1'])

    def test_a_restart_makes_no_draft_bullet_stick(self):
        h = self.auto()
        dispatch(h, 'STEP_1')
        h.worker((block('Which one?'), 'APPRAISE|appraise|done|ok'), 'PASS')
        h.passes()
        self.restart(h)
        with h.rec._lock:
            self.assertFalse(
                h.rec.index.tickets[TID].questions_gate_seen)

    def test_a_worker_that_asks_again_and_again(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        most = gate_hold.human_hold_max_attempts()
        for n in range(most):
            h.worker((block(f'Question {n}?'),))
            h.passes()
            self.assertEqual(self.blocks(h), n + 1)
            self.answer(h)
            h.passes(2)
        h.worker((block('One more?'),))
        h.passes(2)
        self.assertIsNone(h.hold())
        self.assertEqual(h.queued(), [])
        ends = [e for e in h.events if 'terminal' in e]
        self.assertEqual([e['gate_stop_code'] for e in ends],
                         ['HUMAN_HOLD_EXHAUSTED'])
        self.assertIn({'notify_gate_stop': [TID, 'HUMAN_HOLD_EXHAUSTED']},
                      h.events)
        self.intake(h)
        h.passes()
        self.assertEqual(len([e for e in h.events if 'terminal' in e]), 1)

    def test_a_hold_from_before_the_mark(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        h.add(block('Which one?'))
        sup_mod._store_set_hold(str(h.state_dir), TID, 'human', 'hold:old')
        with mock.patch.object(gate_hold, 'reconcile_hold') as probe:
            h.hold_pass()
        self.assertFalse(probe.called)
        h.passes(2)
        self.assertEqual((h.hold()['hold_kind'], self.question_hold(h)[0]),
                         ('decision', 'question-open'))
        self.assertEqual(len(self.asks(h)), 1)

    def test_the_intake_waits_for_the_ledger(self):
        h = self.auto()
        h.sup._human_hold_intake_last_run = None
        h.sup._self_check = m.self_check(False)
        with mock.patch.object(h.sup, '_human_hold_intake_pass') as intake:
            h.sup._human_hold_intake_due()
            self.assertFalse(intake.called)
            h.sup._self_check = m.self_check()
            h.sup._human_hold_intake_due()
            h.sup._human_hold_intake_due()
            self.assertEqual(intake.call_count, 1)


class LastStep(_Case):
    """S1: a ticket that is not merged ends only when fleetd knows that no
    question is open; after the retro worker too."""

    def retro(self, needed=True):
        patches = [mock.patch.object(
            module, name, return_value=sup_mod._phase_mod.RetroDecision(
                needed, (), False)) for module, name in (
                    (sup_mod._phase_mod, 'needs_retro'),
                    (sup_mod._router_step_mod, 'retro_check'))]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def at_the_end(self, how='none'):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        if how == 'merged':
            h.merge_seen(PR)
        elif how != 'none':
            h.verified(PR)
        return h

    def left(self, h):
        return [text for _tid, text in self.told if 'is merged' in text]

    def test_notes_that_cannot_be_read(self):
        for how in ('none', 'open'):
            for spoil in ('gone', 'link'):
                with self.subTest(how=how, spoil=spoil):
                    h = self.at_the_end(how)
                    notes = h.ticket_dir / 'notes.md'
                    text = notes.read_text()
                    notes.unlink()
                    if spoil == 'link':
                        notes.symlink_to('/etc/hostname')
                    self.told.clear()
                    self.assertFalse(dispatch(h, 'STEP_6'))
                    h.passes(3)
                    self.assertEqual((h.waits(), h.hold(), h.queued()),
                                     ('NOTES_UNREADABLE', None,
                                      ['enforce-resume']))
                    self.assertFalse(h.rec.run_done(TID))
                    self.assertEqual(len(self.told), 1, self.told)
                    self.restart(h)
                    h.passes(2)
                    self.assertFalse(h.rec.run_done(TID))
                    self.assertEqual(len(self.told), 1)
                    notes.unlink(missing_ok=True)
                    notes.write_text(text)
                    h.passes(2)
                    self.assertTrue(h.rec.run_done(TID))

    def test_a_slow_ledger(self):
        """A question that only the last worker's log still has."""
        h = self.at_the_end()
        h.add(block('Which one?'))
        h.sup._enforce_busy_until = time.monotonic() + 600
        self.assertFalse(dispatch(h, 'STEP_6'))
        h.drain()
        self.assertEqual((h.waits(), h.rec.run_done(TID)),
                         ('FACTS_PENDING', False))
        h.sup._enforce_busy_until = 0
        h.passes(3)
        self.assertEqual(self.shown(h), ['Which one?'])
        self.assertFalse(h.rec.run_done(TID))

    def test_a_slow_ledger_and_nothing_seen(self):
        h = self.at_the_end()
        h.sup._enforce_busy_until = time.monotonic() + 600
        self.assertFalse(dispatch(h, 'STEP_6'))
        self.assertEqual(h.waits(), 'FACTS_PENDING')
        h.sup._enforce_busy_until = 0
        h.passes(2)
        self.assertTrue(h.rec.run_done(TID))

    def test_merged_with_a_block_the_ledger_does_not_have(self):
        for busy in (False, True):
            with self.subTest(busy=busy):
                h = self.at_the_end('merged')
                self.told.clear()
                h.add(block('Which one?', 'And when?'))
                answers = dc.answers
                with mock.patch.object(
                        dc, 'answers', (lambda *a: dc.Answers(
                            'LEDGER_BUSY', {}, {})) if busy else answers):
                    self.assertTrue(dispatch(h, 'STEP_6'))
                h.passes(2)
                self.assertTrue(h.rec.run_done(TID))
                (text,) = self.left(h)
                self.assertIn('2 questions are still open', text)
                self.assertIn('The first: `Which one?`', text)
                # Its outcome is the end, not "held".
                self.assertIn('retired', self.log(
                    h, '|META|human-hold-released|')[0])

    def test_the_retro_worker_asks(self):
        for kind in ('bullet', 'block'):
            for how in ('none', 'merged'):
                with self.subTest(kind=kind, how=how):
                    h = self.at_the_end(how)
                    self.retro()
                    self.told.clear()
                    self.assertTrue(dispatch(h, 'STEP_6'))
                    self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_6'])
                    if kind == 'bullet':
                        self.notes(h, bullets('Which one?'))
                    h.worker((block('Which one?'),) if kind == 'block'
                             else (), 'PASS')
                    h.passes(2)
                    if how == 'merged':
                        self.assertTrue(h.rec.run_done(TID))
                        self.assertIn('`Which one?`', self.left(h)[0])
                        continue
                    self.assertEqual(self.question_hold(h),
                                     ('question-open', 'STEP_6'))
                    self.assertEqual(len(self.asked()), 1)
                    self.assertFalse(h.rec.run_done(TID))
                    self.answer(h)
                    h.passes(3)
                    # No second retro, and the end.
                    self.assertTrue(h.rec.run_done(TID))
                    self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_6'])

    def test_a_retro_that_takes_the_notes_away(self):
        h = self.at_the_end()
        self.retro()
        dispatch(h, 'STEP_6')
        text = (h.ticket_dir / 'notes.md').read_text()
        (h.ticket_dir / 'notes.md').unlink()
        h.worker((), 'PASS')
        h.passes(2)
        self.assertEqual((h.waits(), h.rec.run_done(TID)),
                         ('NOTES_UNREADABLE', False))
        self.notes(h, text)
        h.passes(2)
        self.assertTrue(h.rec.run_done(TID))
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_6'])

    def test_answered_is_not_left_open(self):
        """Also the outcome of the run is its end: a block whose flag could
        not be cleared has no release line yet."""
        for how in ('none', 'merged'):
            with self.subTest(how=how):
                h = self.at_the_end(how)
                self.notes(h, bullets('Which one?'))
                h.add(block('Which one?'))
                h.sup._see_questions(TID, 'STEP_4')
                h.rec.ask_question(TID, 'hold:x', 1, 'STEP_6',
                                   h.sup._open_block(TID),
                                   block=h.sup._hold_block(TID)[0])
                self.answer(h)
                self.told.clear()
                self.assertTrue(dispatch(h, 'STEP_6'))
                h.passes()
                self.assertTrue(h.rec.run_done(TID))
                self.assertEqual(self.told, [])
                self.assertEqual(
                    len(self.log(h, '|META|human-hold-released|')), 1)

    def test_a_retro_with_nothing_to_ask(self):
        h = self.at_the_end()
        self.retro()
        dispatch(h, 'STEP_6')
        h.worker((), 'PASS')
        h.drain()
        self.assertTrue(h.rec.run_done(TID))


class Poll(_Case):
    """S2: a held ticket learns of its merge through the real merge poll."""

    gone = ''

    def sweep(self, h, state='MERGED'):
        """One sweep by the real `merge-poll.sh`, GitHub a stub. The calls
        it made."""
        bin_dir = h.root / 'bin'
        bin_dir.mkdir(exist_ok=True)
        calls = h.root / 'gh-calls'
        gh = bin_dir / 'gh'
        gh.write_text(
            f'#!/bin/sh\necho "$*" >>{calls}\n'
            f'case "$3" in {self.gone or "none"}) exit 1 ;; esac\n'
            f'echo \'{{"state":"{state}","mergedAt":"2099-01-01T00:00:00Z",'
            '"mergeCommit":{"oid":"abc"},"baseRefName":"develop",'
            '"mergedBy":{"login":"x"}}\'\n')
        gh.chmod(0o755)
        calls.unlink(missing_ok=True)
        lib = HERE.parents[2] / 'ticket-auto-pipeline' / 'lib'
        with mock.patch.object(sup_mod._phase_mod, 'ticket_auto_lib_dir',
                               return_value=lib), \
                mock.patch.dict(os.environ, {
                    'PATH': f'{bin_dir}:{os.environ["PATH"]}'}):
            h.sup._merge_poll_sweep()
        return calls.read_text().splitlines() if calls.exists() else []

    def waiting(self, step, unreadable=False):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        h.verified(PR)
        if unreadable:
            (h.ticket_dir / 'notes.md').unlink()
        else:
            self.notes(h, bullets('Which one?'))
        with mock.patch.object(h.rec, 'asked_at', return_value=''):
            dispatch(h, step)
        h.passes(2)
        self.told.clear()
        return h

    def test_held_and_then_merged_by_a_person(self):
        for step in ('STEP_4_6', 'STEP_5', 'STEP_6'):
            for unreadable in (False, True):
                with self.subTest(step=step, unreadable=unreadable):
                    h = self.waiting(step, unreadable)
                    h.passes(2)
                    self.assertFalse(h.rec.run_done(TID))
                    self.assertEqual(len(self.sweep(h)), 1)
                    h.passes(3)
                    self.assertTrue(h.rec.run_done(TID))
                    self.assertIsNone(h.hold())
                    self.assertEqual(
                        len([t for _i, t in self.told if 'is merged' in t]),
                        1)
                    self.assertEqual(self.sweep(h), [])

    def test_still_open(self):
        h = self.waiting('STEP_6')
        self.assertEqual(len(self.sweep(h, 'OPEN')), 1)
        h.passes(2)
        self.assertIsNotNone(h.hold())
        self.assertEqual(self.sweep(h, 'OPEN'), [])  # ten minutes apart

    def test_held_for_longer_than_the_poll_looks_back(self):
        h = self.waiting('STEP_6')
        with h.rec._lock:
            h.rec.index.starts[TID]['ts'] = '2000-01-01T00:00:00Z'
        self.assertEqual(len(self.sweep(h)), 1)

    def test_after_a_restart_and_with_the_place_in_memory(self):
        h = self.waiting('STEP_6', True)
        with mock.patch.object(sup_mod, '_queue_append_entry',
                               side_effect=OSError(28, 'full')):
            dispatch(h, 'STEP_6')
            self.assertIn(TID, h.sup._park_pending)
            sup_mod._store_record_position(str(h.state_dir), TID, 'STEP_4')
            self.assertEqual(h.sup._merge_would_release(), {TID})
        h.sup._park_retry_locked()
        self.restart(h)
        h.passes()
        self.assertEqual(h.sup._merge_would_release(), {TID})

    def test_a_pair_that_was_not_verified_before_a_restart(self):
        h = self.waiting('STEP_6')
        with h.rec._lock:
            facts = h.rec.index.tickets[TID]
            facts.prs_verified = []
            facts.prs_seen = [PR, ('acme/web', 13)]
            facts.branch = {'ticket': 'feat/x', 'base': 'develop',
                            'integration': 'develop'}
        read = []
        h.rec._pr_read = lambda repo, n, timeout=0: read.append((repo, n))
        self.sweep(h)
        self.assertEqual(read, [PR])
        self.sweep(h)                       # that one backs off
        self.assertEqual(read, [PR, ('acme/web', 13)])

    def many(self, h, count, gone=()):
        """`count` held tickets with a pull request each; GitHub does not
        answer for those of `gone`."""
        tids = [f'T-{n:03d}' for n in range(count)]
        for n, tid in enumerate(tids):
            with h.rec._lock:
                facts = h.rec.index.ticket(tid)
                facts.since = m.CLICK
                facts.prs_seen = facts.prs_verified = [('acme/web', 100 + n)]
        self.gone = '|'.join(str(100 + n) for n in gone)
        return mock.patch.object(h.sup, '_merge_would_release',
                                 return_value=set(tids))

    def read(self, h, state='OPEN'):
        return [int(re.search(r'view (\d+)', call).group(1)) - 100
                for call in self.sweep(h, state)]

    def test_one_that_is_gone_backs_off(self):
        """R6: it takes one read, then the others have their turn."""
        h = self.auto()
        with self.many(h, 6, gone=(0, 1)):
            got = [self.read(h) for _ in range(4)]
            self.assertEqual([sorted(g) for g in got],
                             [[0, 1], [2, 3], [4, 5], []])
            turns = h.sup._merge_turns
            waits = []
            for _ in range(5):
                for key, (at, wait) in turns._read.items():
                    turns._read[key] = (at - wait, wait)
                self.assertEqual(sorted(self.read(h)), [0, 1])
                waits.append({w for _at, w in turns._read.values() if w})
            self.assertEqual(waits, [{1200}, {2400}, {3600}, {3600}, {3600}])
            # Seen again: it has no wait any more.
            for key, (at, wait) in turns._read.items():
                turns._read[key] = (at - wait, wait)
            self.gone = ''
            self.read(h)
            self.assertEqual({w for _at, w in turns._read.values()}, {0})

    def test_a_poll_that_was_killed(self):
        """No pair waits longer for it, and the next sweep takes others."""
        h = self.auto()
        with self.many(h, 4):
            with mock.patch.object(
                    sup_mod._helper, 'run_helper',
                    side_effect=subprocess.TimeoutExpired('x', 60)):
                h.sup._merge_poll_sweep()
            turns = h.sup._merge_turns
            self.assertEqual([w for _at, w in turns._read.values()], [0, 0])
            self.assertEqual([sorted(self.read(h)) for _ in range(2)],
                             [[2, 3], [0, 1]])

    def test_one_that_is_gone_is_tried_again_among_many(self):
        """The others are due every ten minutes. It comes behind the one
        read before it, and before those read after it."""
        h = self.auto()
        start = 1_000_000
        seen = {}
        pairs = [f'{tid}:o/r:{n}:{m.CLICK}'
                 for n, tid in enumerate('ABC', 1)]

        def at(after, gone=''):
            """The one pair this sweep reads."""
            with mock.patch.object(sup_mod.time, 'time',
                                   return_value=start + after):
                _merged, reads = h.sup._merge_poll_choice(pairs, 'X:o/r:9:')
                for pair in reads:
                    key = sup_mod._merge_poll_key(pair)
                    if key[0] != gone:
                        seen[key] = [('open', time.strftime(
                            '%Y-%m-%dT%H:%M:%SZ', time.gmtime(start + after)))]
                    h.sup._merge_turns.read(pair, key[0] != gone)
            return ''.join(pair[0] for pair in reads)
        with mock.patch.object(h.sup, '_merge_poll_seen', lambda: seen), \
                mock.patch.dict(os.environ,
                                {'MERGE_POLL_GIVEN_UP_PER_SWEEP': '1'}):
            self.assertEqual([at(0), at(10, 'B'), at(20), at(30)],
                             ['A', 'B', 'C', ''])
            # All are due again: in the order of their last read.
            self.assertEqual([at(1000), at(1010), at(1020)],
                             ['A', 'B', 'C'])
            # What fleetd verified itself is read by another rule.
            self.assertEqual(h.sup._merge_poll_choice(
                pairs, ','.join(pairs))[1], {})

    def test_more_than_the_limit_take_turns(self):
        """R7: the last of them are read too, and the merged ones are
        passed on in turn."""
        h = self.auto()
        h.sup.MERGE_POLL_CONTROL_LIMIT = 3
        with self.many(h, 8):
            got = [n for _ in range(4) for n in self.read(h)]
            self.assertEqual(sorted(got), list(range(8)))
            seen = {(f'T-{n:03d}', 'acme/web', str(100 + n)):
                    [('merged', m.CLICK)] for n in range(8)}
            passed = []
            with mock.patch.object(h.sup, '_merge_poll_seen',
                                   return_value=seen):
                for _ in range(3):
                    merged, reads = h.sup._merge_poll_choice(
                        h.sup._merge_poll_other_pairs(), '')
                    self.assertEqual((len(merged), reads), (3, {}))
                    passed += merged
            self.assertEqual(len(set(passed)), 8)

    def test_the_ones_to_verify_take_turns(self):
        """R6: one whose read fails has the same place in the line."""
        h = self.auto()
        pairs = {'A': [('o/r', 1)], 'B': [('o/r', 2)], 'C': [('o/r', 3)]}
        read = []

        def verify(tid, repo, number, **_k):
            read.append(tid)
            h.rec.counts['pr_reads'] += 1
            return facts_mod.PR_UNVERIFIED, None
        with mock.patch.object(h.rec, 'unverified_pairs', pairs.get), \
                mock.patch.object(h.rec, 'verify_for_use', verify):
            for _ in range(5):
                h.sup._verify_held_pairs(set(pairs))
        self.assertEqual(read, ['A', 'B', 'C'])

    def test_who_is_not_asked_for(self):
        """An earlier step, and a wait that a merge does not end."""
        h = self.waiting('STEP_4')
        self.assertEqual(h.sup._merge_would_release(), set())
        h = self.auto()
        sup_mod._store_record_position(str(h.state_dir), TID, 'STEP_6')
        h.sup._spawn_holds.refused(TID, 'PLAN_UNREADABLE')
        self.assertEqual(h.sup._merge_would_release(), set())

    def test_the_cost_of_fifty(self):
        """Two reads of GitHub per sweep, however many tickets wait."""
        h = self.auto()
        tids = [f'T-{n}' for n in range(50)]
        for n, tid in enumerate(tids):
            with h.rec._lock:
                facts = h.rec.index.ticket(tid)
                facts.since = m.CLICK
                facts.prs_seen = facts.prs_verified = [('acme/web', 100 + n)]
        with mock.patch.object(h.sup, '_merge_would_release',
                               return_value=set(tids)):
            self.assertEqual(len(h.sup._merge_poll_other_pairs()), 50)
            self.assertEqual(len(self.sweep(h, 'OPEN')), 2)


class Again(_Case):
    """S3: a block with a question that was answered is a new one."""

    def stopped(self, text='Which one?'):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.worker((block(text),))
        h.passes(2)
        self.answer(h, text='The left one.')
        h.passes(2)
        return h

    def again(self, h, text='Which one?'):
        # The log has seconds; two blocks of two workers are never alike.
        with mock.patch.object(ct, 'TS', f'2026-12-10T00:00:{len(h.forks):02d}Z'):
            h.worker((block(text),))
        h.passes(2)

    def test_asked_counted_and_told(self):
        h = self.stopped()
        self.again(h)
        self.assertEqual(self.question_hold(h), ('question-open', 'STEP_4'))
        first, second = self.asks(h)
        self.assertEqual((self.blocks(h), second['ext']['again_of']),
                         (2, first['ext']['key']))
        self.assertEqual(len(self.asked()), 2)
        self.assertIn('answered before in this run, with `The left one.`',
                      self.asked()[1])
        self.assertIn('The left one.', self.comments[-1][0][3][0][1])
        # A restart and a second read of the same line ask nothing more.
        self.restart(h)
        for _ in range(2):
            self.intake(h)
            h.passes()
        self.assertEqual((len(self.asks(h)), len(self.asked())), (2, 2))
        self.answer(h, text='Really the left one.')
        h.passes(2)
        self.assertIsNone(h.hold())
        self.assertEqual(self.spawned(h), ['STEP_4'] * 3)
        self.again(h)
        self.assertIn('with `Really the left one.`', self.asked()[-1])
        self.assertEqual(self.asks(h)[-1]['ext']['again_of'],
                         first['ext']['key'])

    def test_asked_again_with_a_slow_ledger(self):
        """Not known which block the answer was for: nothing is asked and no
        worker starts, also after a restart."""
        h = self.stopped()
        with mock.patch.object(ct, 'TS', '2026-12-10T00:00:09Z'):
            h.worker((block('Which one?'),))
        self.restart(h)
        with mock.patch.object(dc, 'answers', lambda *a, **k: dc.Answers(
                'LEDGER_BUSY', {}, {})):
            self.intake(h)
            h.passes(3)
            self.assertEqual((len(self.asks(h)), h.sup._children.get(TID)),
                             (1, None))
        h.drain()
        self.intake(h)
        h.passes(3)
        self.assertEqual((self.question_hold(h)[0], len(self.asks(h))),
                         ('question-open', 2))

    def test_a_worker_that_never_reads_the_answer_comes_to_an_end(self):
        h = self.stopped()
        for _ in range(gate_hold.human_hold_max_attempts() - 1):
            self.again(h)
            self.answer(h)
            h.passes(2)
        self.again(h)
        self.assertEqual([e['gate_stop_code'] for e in h.events
                          if 'terminal' in e], ['HUMAN_HOLD_EXHAUSTED'])

    def test_the_intake_takes_in_no_draft_of_a_running_worker(self):
        self.flag = 'failed'
        h = self.stopped()
        self.notes(h, bullets('A draft?'))
        self.intake(h)
        self.notes(h, bullets())
        h.drain()
        self.assertEqual(h.rec.open_keys(TID), [])

    def test_the_same_block_read_again(self):
        """Its release line is missing: it is answered all the same, and
        the next block is new all the same."""
        self.flag = 'failed'
        for restart in (True, False):
            h = self.stopped()
            self.assertEqual(self.log(h, 'human-hold-released'), [])
            if restart:
                self.restart(h)
                h.sup._children.remove(TID)
                self.intake(h)
                h.passes(2)
                self.assertEqual((h.hold(), len(self.asks(h))), (None, 1))
                continue
            self.again(h)
            self.assertEqual(len(self.asks(h)), 2)

    def test_the_flag_is_tried_again_while_a_worker_runs(self):
        """N7: the flag only. A line would hide a block that the worker
        writes in between."""
        self.flag = 'failed'
        h = self.stopped()
        self.assertIsNotNone(h.sup._children.get(TID))
        self.cleared.clear()
        self.flag = 'cleared'
        self.intake(h)
        self.intake(h)
        self.assertEqual((self.cleared, self.log(h, 'human-hold-released')),
                         ([TID], []))
        self.flag = 'failed'
        with mock.patch.object(ct, 'TS', '2026-12-10T00:01:00Z'):
            h.add(block('And this?'))
        self.intake(h)                      # its own question is open
        self.assertEqual(self.cleared, [TID])
        h.worker()
        h.passes(2)
        self.assertEqual(self.shown(h)[-1], 'And this?')

    def test_a_block_written_while_the_flag_is_cleared(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.worker((block('Which one?'),))
        h.passes(2)
        self.answer(h)

        def late(tid, **k):
            with mock.patch.object(ct, 'TS', '2026-12-10T00:01:00Z'):
                h.add(block('And this?'))
            return 'cleared'
        with mock.patch.object(gate_hold, 'clear_needs_info_on_release',
                               late):
            h.sup._decision_hold_pass()
        self.assertEqual(self.log(h, 'human-hold-released'), [])

    def test_a_release_line_at_a_plan_step(self):
        """N2: a worker can write one; the ledger still has the question."""
        h = self.auto()
        dispatch(h, 'STEP_1')
        h.worker((block('Which one?'), 'APPRAISE|appraise|done|ok'), 'PASS')
        h.passes()
        h.add('META|human-hold-released|info|me')
        self.restart(h, store_too=True)
        before = self.spawned(h)
        dispatch(h, 'STEP_1')
        h.passes(2)
        self.assertEqual((self.question_hold(h)[0], self.spawned(h)),
                         ('question-open', before))

    def test_a_block_after_an_answered_bullet(self):
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        self.answer(h)
        h.passes(2)
        self.again(h)
        self.assertEqual((len(self.asks(h)), self.blocks(h)), (2, 1))

    def test_killed_or_full_in_between(self):
        for broken in ('ledger', 'row', 'request'):
            with self.subTest(broken=broken):
                h = self.stopped()
                h.sup._children.remove(TID)
                h.add(block('Which one?', reason='again'))
                target = {'ledger': (dc, 'answers'),
                          'row': (sup_mod, '_store_set_hold'),
                          'request': (dc, 'create_request')}[broken]
                with mock.patch.object(*target, return_value={
                        'ledger': dc.Answers('LEDGER_BUSY', {}, {}),
                        'row': None,
                        'request': dc.Outcome('LEDGER_UNAVAILABLE')}[broken]):
                    dispatch(h, 'STEP_4')
                    h.passes(2)
                before = self.spawned(h)
                self.assertEqual(len(self.asks(h)), 1)
                self.restart(h)
                self.intake(h)
                h.passes(2)
                self.assertEqual((len(self.asks(h)), self.spawned(h)),
                                 (2, before))


class TooOften(_Case):
    """S4: the limit counts the blocks of this run, and its end is told."""

    def run_to_the_end(self, h, word=''):
        most = gate_hold.human_hold_max_attempts()
        for n in range(most + 1):
            h.worker((block(f'{word}{n}?'),))
            h.passes(2)
            if n < most:
                self.answer(h)
                h.passes(2)
        return [e for e in h.events if 'terminal' in e]

    def test_each_start_has_the_whole_limit(self):
        """A click after the stop goes on in the same run. First the
        question of the stop is asked, as one on record."""
        h = self.auto()
        dispatch(h, 'STEP_4')
        told = []
        with mock.patch.object(sup_mod, '_notify_gate_stop',
                               lambda *a, **k: told.append(a[3:5])):
            self.run_to_the_end(h, 'a')
            h.begin(epoch=1, click='2026-12-12T00:00:00Z')
            h.drain()
            dispatch(h, 'STEP_4')
            h.passes(2)
            self.assertEqual((self.question_hold(h)[0], self.shown(h)[-1]),
                             ('question-open', 'a3?'))
            self.answer(h)
            h.passes(4)
            self.assertEqual(len(self.run_to_the_end(h, 'b')), 2)
        self.assertEqual(self.shown(h), ['a0?', 'a1?', 'a2?', 'a3?',
                                         'b0?', 'b1?', 'b2?'])
        self.assertEqual(len(set(told)), 2)
        self.assertIn('`b3?`', told[1][1])

    def test_each_run_has_the_whole_limit(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        told = []
        with mock.patch.object(sup_mod, '_notify_gate_stop',
                               lambda *a, **k: told.append(a[3:5])):
            self.assertEqual(len(self.run_to_the_end(h, 'a')), 1)
            h.begin(epoch=2, click='2026-12-12T00:00:00Z')
            h.observe()
            dispatch(h, 'STEP_4')
            self.assertEqual(len(self.run_to_the_end(h, 'b')), 2)
        self.assertEqual([code for code, _ in told],
                         ['HUMAN_HOLD_EXHAUSTED'] * 2)
        (first, second) = [detail for _, detail in told]
        self.assertIn('`a3?`', first)
        self.assertIn('(run 1, ', first)
        self.assertIn('`b3?`', second)
        self.assertIn('(run 2, ', second)

    def test_gate_holds_do_not_count(self):
        h = self.auto()
        dispatch(h, 'STEP_4')
        state = str(h.state_dir)
        for n in range(5):
            sup_mod._store_set_hold(state, TID, 'gate', f'hold:{n}')
            sup_mod._store_release_hold(state, TID, f'hold:{n}')
        h.worker((block('Which one?'),))
        h.passes(2)
        self.assertEqual(self.question_hold(h)[0], 'question-open')

    def test_a_block_of_two_holds_counts_once(self):
        """The store was lost in between."""
        h = self.auto()
        with mock.patch.dict(os.environ, {'FLEET_HOLD_MAX_ATTEMPTS': '1'}):
            dispatch(h, 'STEP_4')
            h.worker((block('Which one?'),))
            h.passes(2)
            self.restart(h, store_too=True)
            sup_mod._store_record_position(str(h.state_dir), TID, 'STEP_4')
            h.queue()
            h.passes(2)
        self.assertEqual((self.question_hold(h)[0], len(self.asks(h))),
                         ('question-open', 1))

    def killed(self, name):
        h = self.auto()
        dispatch(h, 'STEP_4')
        real = getattr(sup_mod, '_notify_gate_stop')
        self.assertTrue(real)
        with mock.patch.dict(os.environ, {'FLEET_HOLD_MAX_ATTEMPTS': '1'}):
            h.worker((block('One?'),))
            h.passes(2)
            self.answer(h)
            h.passes(2)
            with mock.patch.object(sup_mod, name, side_effect=SystemExit):
                with self.assertRaises(SystemExit):
                    h.worker((block('Two?'),))
                    h.passes(2)
            h.drain()
            self.told.clear()
            self.restart(h)
            h.passes(3)
        return h

    def test_a_kill_before_the_notice(self):
        h = self.killed('_notify_gate_stop')
        self.assertEqual(len([t for _i, t in self.told if '`Two?`' in t
                              and 'is stopped' in t]), 1, self.told)
        self.assertEqual(h.sup._spawn_holds.over_notices(), [])

    def test_a_full_disk(self):
        """The notice is sent all the same, and once."""
        told = []
        h = self.auto()
        with mock.patch.object(sup_mod, '_notify_gate_stop',
                               lambda *a, **k: told.append(a[3:5])), \
                mock.patch.object(spawn_hold.worker_file, 'write_atomic_path',
                                  return_value=mock.Mock(ok=False)):
            self.stop(h, 1, '', 'x')
            h.passes(2)
        self.assertEqual([code for code, _ in told], ['RUN_STOPPED'])
        self.assertEqual([t for _i, t in self.told if 'is stopped' in t], [])

    def test_a_kill_before_the_end(self):
        """The block has its line, the run goes on: asked as a question on
        record."""
        h = self.auto()
        dispatch(h, 'STEP_4')
        with mock.patch.dict(os.environ, {'FLEET_HOLD_MAX_ATTEMPTS': '1'}):
            h.worker((block('One?'),))
            h.passes(2)
            self.answer(h)
            h.passes(2)
            h.sup._children.remove(TID)
            h.add(block('Two?'))
            with mock.patch.object(h.sup, '_act_on_next_step_locked',
                                   side_effect=SystemExit):
                with self.assertRaises(SystemExit):
                    dispatch(h, 'STEP_4')
            self.restart(h)
            dispatch(h, 'STEP_4')
            h.passes(2)
        self.assertEqual((self.question_hold(h)[0], self.shown(h)[-1]),
                         ('question-open', 'Two?'))

    def stop(self, h, *args):
        with h.sup._state_lock:
            h.sup._act_on_next_step_locked(
                TID, sup_mod._phase_mod._terminal(*args), h.table,
                str(h.log), '', str(h.env_file), 'x', None,
                step_from='STEP_4_6')

    def test_every_stop_is_told(self):
        """One with no code of its own too, and the same one of a later run;
        the code may be a worker's line."""
        told = []
        key = 'ghp_' + 'a' * 30
        h = self.auto()
        with mock.patch.object(sup_mod, '_notify_gate_stop',
                               lambda *a, **k: told.append(a[3:5])):
            self.stop(h, 1, '', 'pr-review blocked')
            h.begin(epoch=2, click='2026-12-12T00:00:00Z')
            self.stop(h, 1, '', 'pr-review blocked')
            self.stop(h, 1, key, '')
            self.stop(h, 0, '', 'pipeline complete')
        self.assertEqual([code for code, _ in told],
                         ['RUN_STOPPED', 'RUN_STOPPED', redact.MASK, ''])
        self.assertEqual(len(set(told)), 4)
        self.assertEqual(told[-1], ('', 'pipeline complete'))
        self.assertEqual(h.sup._spawn_holds.over_notices(), [])

    SLACK = 'fleet-notify: chat.postMessage '

    def test_a_stop_that_was_not_sent_is_sent_later(self):
        """R1: with the real `_notify_gate_stop` and only its process a
        stub. Slack not set up counts as told, as before."""
        def ran(code=0, out=b''):
            return lambda *a, **k: subprocess.CompletedProcess(a, code, out)

        def fails(exc):
            def run(*a, **k):
                raise exc
            return run
        ok = ran(0, b'fleet-notify: SLACK_BOT_TOKEN/SLACK_CHANNEL not '
                    b'configured \xe2\x80\x94 log-only: [T] rejected')
        for name, run, later in (
                ('sent', ran(), 0), ('not set up', ok, 0),
                ('no script', None, 1), ('non-zero', ran(1), 1),
                ('timeout', fails(subprocess.TimeoutExpired('x', 1)), 1),
                ('no start', fails(OSError(2, 'x')), 1),
                ('refused', ran(0, (self.SLACK + 'rejected x').encode()), 1),
                ('no net', ran(0, (
                    self.SLACK + 'transport failure x').encode()), 1)):
            for restart in (False, True):
                with self.subTest(name=name, restart=restart):
                    h = self.auto()
                    self.told.clear()
                    lib = h.root / 'notify'
                    lib.mkdir()
                    if run:
                        (lib / 'fleet-notify.sh').write_text('')
                    h.sup._fleet_lib_dir = str(lib)
                    with mock.patch.object(sup_mod._helper, 'run_helper',
                                           run or ran()), \
                            mock.patch.object(sup_mod, '_notify_gate_stop',
                                              NOTIFY_STOP):
                        self.stop(h, 1, 'SOME_CODE', 'x')
                    if restart:
                        self.restart(h)
                    h.passes(3)
                    self.assertEqual(len([t for _i, t in self.told
                                          if 'SOME_CODE' in t]), later)

    def test_the_pass_keeps_what_slack_refuses(self):
        h = self.auto()
        answers = [False, sup_mod.NOTICE_REFUSED, True]
        seen = []
        h.sup._notify_control = lambda tid, text: (
            seen.append(text), answers.pop(0))[1]
        holds, now = h.sup._spawn_holds, [time.time()]
        holds._now = lambda: now[0]
        holds.over(TID, spawn_hold.RUN_STOPPED, 'x')
        # It is not sent in every cycle while the chat takes nothing.
        for wait, tries in ((0, 1), (59, 1), (1, 2), (299, 2), (1, 3),
                            (9999, 3)):
            now[0] += wait
            h.passes(3)
            self.assertEqual(len(seen), tries, (wait, tries))
        self.assertEqual(answers, [])
        # A success ends the wait times: the next failure starts at one minute.
        answers += [False, True]
        holds.over(TID, spawn_hold.RUN_STOPPED, 'y')
        h.passes(1)
        now[0] += 60
        h.passes(1)
        self.assertEqual((len(seen), answers), (5, []))

    def test_one_that_is_always_refused_keeps_no_other_back(self):
        h = self.auto()
        sent = []
        h.sup._notify_control = lambda tid, text: (
            sent.append(tid) or True if tid != 'A-1' else False)
        holds, now = h.sup._spawn_holds, [time.time()]
        holds._now = lambda: now[0]
        for tid in ('A-1', 'B-1', 'C-1', 'D-1'):
            holds.over(tid, spawn_hold.RUN_STOPPED, 'x')
        for _ in range(4):
            h.passes(1)
            now[0] += 900
        self.assertEqual(sorted(sent), ['B-1', 'C-1', 'D-1'])
        self.assertEqual([row[0] for row in holds._over], ['A-1'])

    def test_what_the_notifier_says(self):
        h = self.auto()
        lib = h.root / 'notify'
        lib.mkdir()
        (lib / 'fleet-notify.sh').write_text('')
        h.sup._fleet_lib_dir = str(lib)
        say = sup_mod.Supervisor._notify_control
        for code, out, want in ((0, '', True), (3, '', 'refused'),
                                (0, self.SLACK + 'rejected', 'refused')):
            with mock.patch.object(
                    sup_mod._helper, 'run_helper', lambda *a, **k:
                    subprocess.CompletedProcess(a, code, out)):
                self.assertEqual(say(h.sup, TID, 'x'), want)

    def test_a_question_and_a_stop_at_once(self):
        """R2: the stop comes before the question was told."""
        h = self.auto()
        h.sup._spawn_holds.over(TID, spawn_hold.QUESTION_LEFT,
                                spawn_hold.left_text(['Which one?']))
        with mock.patch.object(sup_mod, '_notify_gate_stop',
                               return_value=True):
            self.stop(h, 1, 'SOME_CODE', 'x')
        h.begin(epoch=2, click='2026-12-12T00:00:00Z')
        h.sup._spawn_holds.drop(TID, spawn_hold.CANCELLED)
        h.sup._spawn_holds.begun(TID)
        h.sup._spawn_holds.save()
        self.told.clear()
        self.restart(h)
        h.passes(2)
        (text,) = [t for _i, t in self.told]
        self.assertIn('`Which one?`', text)


class OverList(unittest.TestCase):
    """R2: the notices of runs that are over, and the codes of the one
    row."""

    def holds(self, path=None):
        return spawn_hold.SpawnHolds(path, path is not None,
                                     now=lambda: 1000)

    def test_oldest_first_and_bounded(self):
        holds = self.holds()
        for n in range(spawn_hold.OVER_LIMIT):
            holds.over(f'T-{n}', spawn_hold.RUN_STOPPED, 'x')
            holds.over(f'T-{n}', spawn_hold.RUN_STOPPED, 'x')  # the same
        first = holds.over_notices()
        self.assertEqual([tid for tid, _ in first], ['T-0', 'T-1', 'T-2'])
        self.assertEqual(holds.over_notices()[0][0], 'T-3')  # in turn
        with mock.patch('sys.stderr', new_callable=io.StringIO) as err:
            holds.over('T-new', spawn_hold.RUN_STOPPED, 'x')
        self.assertIn('T-0: its notice RUN_STOPPED was not told',
                      err.getvalue())
        self.assertEqual(len(holds._over), spawn_hold.OVER_LIMIT)

    def test_the_file_holds_both_full_lists(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'hold.json'
            holds = self.holds(path)
            for n in range(spawn_hold.DROPPED_LIMIT):
                holds.drop(f'{n:064d}')
            for n in range(spawn_hold.OVER_LIMIT):
                holds.over(f'{n:064d}', spawn_hold.QUESTION_LEFT,
                           '\U0001f600' * 900)
            self.assertTrue(holds.save())
            again = self.holds(path)
            self.assertEqual(again._over, holds._over)
            self.assertEqual(len(again.dropped()), spawn_hold.DROPPED_LIMIT)

    def test_a_damaged_row(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'hold.json'
            for bad in (['T-1'], [['../x', 'RUN_STOPPED', 'x']],
                        [['T-1', 'OTHER', 'x']], 'x', [[1, 2, 3]]):
                path.write_text(json.dumps({'held': [], 'over': bad}))
                path.chmod(0o600)
                self.assertEqual(self.holds(path).over_notices(), [], bad)

    def test_an_untold_code_is_lost_only_when_it_is_untrue(self):
        s = spawn_hold
        kept = {(s.DROPPED_CODE, s.NOT_ACCEPTED),
                (s.NOT_ACCEPTED, s.DROPPED_CODE),
                (s.NOT_ACCEPTED, s.LEFT_ALONE),
                (s.CANCELLED, s.DROPPED_CODE),
                (s.LEFT_ALONE, s.NOT_ACCEPTED)}
        for first in s._ENDED_BY:
            for then in s._ENDED_BY:
                if then == first:
                    continue
                for told in (False, True):
                    with self.subTest(first=first, then=then, told=told), \
                            tempfile.TemporaryDirectory() as tmp:
                        path = Path(tmp) / 'hold.json'
                        holds = self.holds(path)
                        holds.drop('T-1', first)
                        if told:
                            holds.dropped_told('T-1')
                        holds.drop('T-1', then)
                        holds.save()
                        ((_tid, text),) = self.holds(
                            path).dropped_notices()
                        self.assertIn(s.dropped_text('T-1', then)[11:], text)
                        self.assertEqual(
                            s.dropped_text('T-1', first)[11:] in text,
                            not told and (first, then) in kept)

    def test_a_code_that_is_true_no_more(self):
        s = spawn_hold
        holds = self.holds()
        holds.drop('T-1', s.LEFT_ALONE)
        holds.drop('T-1', s.NOT_ACCEPTED)
        self.assertEqual(holds.left_alone(), {'T-1'})
        holds.taken_up('T-1')
        self.assertEqual(holds.dropped_notices(),
                         [('T-1', s.dropped_text('T-1', s.NOT_ACCEPTED))])
        holds.drop('T-2', s.CANCELLED)
        holds.drop('T-2')
        holds.not_cancelled('T-2')
        self.assertEqual([r['code'] for r in holds.dropped()],
                         [s.NOT_ACCEPTED, s.DROPPED_CODE])
        holds.drop('T-3', s.CANCELLED)
        holds.not_cancelled('T-3')
        self.assertEqual(len(holds.dropped()), 2)


class Secrets(_Case):
    """S5."""

    KEY = 'lin_api_' + 'a1B2' * 8

    def test_none_leaves(self):
        with mock.patch.dict(os.environ, {'SOME_TOKEN': 'hunter2hunter2'}):
            for kind in ('bullet', 'block'):
                h = self.auto()
                self.told.clear()
                self.comments.clear()
                text = f'Is LINEAR_API_KEY={self.KEY} or hunter2hunter2 it?'
                dispatch(h, 'STEP_4')
                if kind == 'bullet':
                    self.notes(h, bullets(text))
                h.worker((block(text),) if kind == 'block' else ())
                h.passes(2)
                (request,) = self.asks(h)
                for said in (request['ext']['text'], self.told[-1][1],
                             str(self.comments),
                             Path(h.sup._spawn_holds._path).read_text()
                             if Path(h.sup._spawn_holds._path).exists()
                             else ''):
                    self.assertNotIn(self.KEY, said)
                    self.assertNotIn('hunter2', said)
                self.assertIn('Is LINEAR_API_KEY=', request['ext']['text'])
                self.assertEqual(request['ext']['key'],
                                 facts_mod.question_key(text))

    def test_of_a_merged_ticket(self):
        said = spawn_hold.left_text([f'Is {self.KEY} it?'])
        self.assertNotIn('a1B2', said)
        self.assertNotIn('a1B2', spawn_hold.too_often_text(self.KEY))

    def test_plan_paths(self):
        h = self.auto()
        changes = h.root / 'openspec' / 'changes'
        for name in ('b', 'c'):
            (changes / f'{TID}-{name}ghp_{"x" * 30}').mkdir(parents=True)
        self.assertNotIn('xxxx', facts_mod.other_plan(TID, str(h.root)))
        (h.ticket_dir / 'simple-fix.md').unlink()
        self.assertNotIn('ghp_x', facts_mod.several_changes(
            TID, str(h.root)))

    def test_notes_with_crlf_line_endings_are_named(self):
        """The hold of a plan that cannot be read for this reason says
        what to change in the file."""
        crlf = b'# T\r\n\r\n## Complexity\r\n\r\nsimple\r\n'
        self.assertEqual(facts_mod.notes_line_endings(crlf),
                         'crlf-line-endings')
        self.assertEqual(facts_mod.enforce.CRLF_NOTES, cid.CRLF_ENDINGS)
        for other in (None, b'', b'## A\n', b'## A\x01\n', b'## A\n## A\n'):
            self.assertEqual(facts_mod.notes_line_endings(other), '')
        h = self.auto()
        self.assertEqual(h.sup._facts.plan_detail(TID), '')
        (h.ticket_dir / 'notes.md').write_bytes(crlf)
        self.assertEqual(h.sup._facts.plan_detail(TID), 'crlf-line-endings')
        said = spawn_hold.notice_text(TID, {
            'code': 'PLAN_UNREADABLE', 'detail': 'crlf-line-endings'})
        self.assertIn('CRLF line endings', said)
        self.assertIn('its notes file', said)
        plain = spawn_hold.notice_text(TID, {
            'code': 'PLAN_UNREADABLE', 'detail': ''})
        self.assertNotIn('CRLF', plain)

    def test_redact(self):
        for text in ('ghp_' + 'a' * 30, 'xoxb-1-2-abc', 'sk-' + 'a' * 24,
                     'AKIA' + 'A' * 16, 'password: "hunter22"',
                     'x ghs_' + 'a' * 30, 'https://me:pass@host/x',
                     'token: a1b2c3', 'secret: aBcDeFgH', 'password: p@sswo',
                     'token: ' + 'a' * 21, 'password=swordfish',
                     'password: swordfish', 'PASSWORD: "correct"',
                     'passwd: swordfish', 'pwd=swordfish',
                     'passphrase: correct', 'client_secret: swordfish',
                     'aws_secret_access_key = ' + 'aB3/' * 10,
                     'Authorization: Basic dXNlcjpwYXNz',
                     '"authorization": "Bearer abcdefgh"'):
            self.assertIn(redact.MASK, redact.redact(text), text)
            self.assertNotIn(text.split()[-1].strip('"'), redact.redact(text))
        for text in ('Which token: left or right?', 'Is the key=3 right?',
                     'Which one?', 'The token: production or staging?',
                     'The credential: (reset/keep) it?',
                     'Which secret: API_TOKEN, "rotate"?',
                     'Authorization: Basic or Digest?'):
            self.assertEqual(redact.redact(text), text)

    def test_redact_token_shapes(self):
        # Made-up values in the shape of a fine-grained GitHub token and of
        # a three-part web token; each has a pattern of its own.
        pat = 'github_pat_' + 'a' * 30
        web = '.'.join(('eyJ' + 'a' * 12, 'b' * 12, 'c' * 12))
        for token in (pat, web):
            self.assertEqual(redact.redact(token), redact.MASK)
            self.assertEqual(redact.redact(f'x {token} y'),
                             f'x {redact.MASK} y')
            self.assertEqual(redact.redact_lines(f'x\n{token}\ny'),
                             (f'x\n{redact.MASK}\ny', 1))

    def test_a_word_after_a_name_is_read_as_a_question(self):
        # The choice, pinned so that it is seen: one word of one case, of
        # at most 20 characters, after `token:` or `secret:` reads like
        # "The token: production or staging?" and is NOT masked. A secret
        # that is such a word goes on as it is.
        for text in ('token: swordfish', 'secret: hunter',
                     'the token: swordfish'):
            self.assertEqual(redact.redact(text), text)
        # What ends the question reading: an assignment, a name with
        # "pass" in it, a longer name of a setting, a digit, 21 characters.
        for name, value in (('token=', 'swordfish'),
                            ('password: ', 'swordfish'),
                            ('my_token: ', 'swordfish'),
                            ('token: ', 'swordfish1'),
                            ('token: ', 'a' * 21)):
            self.assertEqual(redact.redact(name + value),
                             name + redact.MASK, name + value)

    def test_short_values_of_the_environment(self):
        text = 'RUN_STOPPED at step 1 a plan'
        with mock.patch.dict(os.environ, {
                'MY_KEY': '1', 'XX_TOKEN': 'a', 'A_SECRET': 'STOPPED'}):
            self.assertEqual(redact.redact(text), text)
        with mock.patch.dict(os.environ, {'A_SECRET': 'abcd efg'}):
            self.assertEqual(redact.redact('x abcd efg'),
                             f'x {redact.MASK}')


class NotSilent(_Case):

    def test_a_ledger_or_disk_that_takes_nothing(self):
        """The hold stays, the person is told why, and the question is
        asked once the disk is back."""
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        real = dc.create_request
        with mock.patch.object(dc, 'create_request', lambda *a, **k:
                               dc.Outcome('LEDGER_UNAVAILABLE')):
            h.passes(6)
        self.assertEqual(real, dc.create_request)
        self.assertEqual((self.question_hold(h)[0], h.waits(), h.forks),
                         ('question-open', 'DECISION_NOT_RECORDED', []))
        self.assertTrue([t for _tid, t in self.told if 'ledger' in t.lower()
                         or 'recorded' in t], self.told)
        h.passes()
        self.assertEqual((h.waits(), len(self.asks(h))), ('', 1))
        self.assertEqual(len(self.asked()), 1)

    def test_a_kill_between_the_row_and_the_request(self):
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        self.assertEqual(self.asks(h), [])
        self.restart(h)
        h.passes(2)
        self.assertEqual((len(self.asks(h)), len(self.asked())), (1, 1))

    def test_a_kill_between_the_request_and_the_notice(self):
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.sup._ledger_passes()
        self.assertEqual((len(self.asks(h)), self.asked()), (1, []))
        self.restart(h)
        h.passes(2)
        self.assertEqual((len(self.asks(h)), len(self.asked())), (1, 1))

    def test_a_new_run_asks_its_own(self):
        """An answer of the run before does not answer this one's."""
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        old = self.answer(h)
        h.begin(epoch=2, click='2026-12-12T00:00:00Z')
        h.drain()
        self.assertEqual(old['answer'], 'answered')
        self.assertEqual(dc.answers(h.rec.ledger, TID, 2).by_key, {})

    def test_a_request_of_the_run_before_is_replaced(self):
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        h.begin(epoch=2, click='2026-12-12T00:00:00Z')
        h.drain()
        h.passes(2)
        first, second = self.asks(h)
        self.assertEqual((first['ext']['epoch'], second['ext']['epoch'],
                          second['supersedes']), (1, 2, first['request']))

    def test_the_store_is_lost_before_the_answer(self):
        """The same request goes on in another hold."""
        h = self.auto()
        self.notes(h, bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        self.restart(h, store_too=True)
        sup_mod._store_record_position(str(h.state_dir), TID, 'STEP_4')
        h.queue()
        h.passes(2)
        self.assertEqual((self.question_hold(h)[0], len(self.asks(h)),
                          len(self.asked())), ('question-open', 1, 1))
        self.answer(h)
        h.passes(2)
        self.assertEqual((h.hold(), len(h.forks)), (None, 1))


class Small(_Case):

    def test_quoted(self):
        self.assertEqual(spawn_hold.quoted('a\x1b[31m\u202eb\nc'),
                         '`a [31m b c`')
        self.assertEqual(spawn_hold.quoted(' \n'), '`?`')

    def test_block_questions(self):
        read = facts_mod.block_questions
        self.assertEqual(read({'questions': [{'text': 'A?'}]}), [('A?', [])])
        self.assertEqual(read({'reason': 'R'}), [('R', [])])
        # One that looks like a decision on a plan, or has a secret's shape.
        self.assertEqual(read({'questions': [{'text': 'A?', 'options': [
            'approve', 'keep', 'reject', 'sk-' + 'a' * 25]}]}),
            [('A?', ['keep'])])
        for record in ({}, {'questions': 'x'}, {'questions': [3]},
                       {'questions': [{'text': ['x']}]}):
            ((text, options),) = read(record)
            self.assertIn(facts_mod.EMPTY_QUESTION, text)
            self.assertEqual(options, [])

    def test_a_yes_that_was_taken_back_is_passed_over(self):
        """R3: the "no" before it is the person's last word."""
        h = self.held()
        self.decide(h, 'reject')
        h.passes()
        seen = dc.asked(h.rec.ledger, TID, 'hold:x')
        again = dc.create_request(
            h.rec.ledger, TID, 'plan-approval', lambda: cid.compute(
                TID, 'plan-approval', 'plan-v1',
                facts_mod.plan_sources(TID, str(h.root))),
            'q', ['approve', 'reject'], ext={'epoch': 1, 'hold': 'hold:y'})
        yes = self.decide(h, request=again.record)
        index = h.rec.ledger.index
        self.assertNotEqual(dc.asked(h.rec.ledger, TID, 'hold:x').rejected,
                            seen.rejected)
        index.revoked.add(yes.record['seq'])
        self.assertEqual(dc.asked(h.rec.ledger, TID, 'hold:x').rejected,
                         seen.rejected)


class Unmanaged(unittest.TestCase):

    def test_everything_shared_is_as_it_was(self):
        """Against a recording of the version before this slice."""
        want = json.loads((HERE / 'fixtures'
                           / 'enforce-questions-unmanaged.json').read_text())
        got = _unmanaged_questions_trace.trace()
        for key in want:
            self.assertEqual(got[key], want[key], key)
        self.assertEqual(set(got), set(want))


if __name__ == '__main__':
    unittest.main()
