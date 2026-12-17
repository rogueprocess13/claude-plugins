"""Open questions in a managed deployment (control-enforcement, slice E2d):
the hold, one request per question, what an answer releases and where it
leads, a worker's hold block, and a ticket whose pull request is merged.

Drives the real supervisor through `_managed.ManagedHarness`. No worker is
forked, no model runs, nothing leaves the machine. There is no route that
takes an answer yet: `answer` calls the ledger's own function.
"""

import hashlib
import json
import sys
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
from fleetd import spawn_hold  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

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
        h.sup._children.remove(TID)
        dispatch(h, 'STEP_4')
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
                               return_value=dc.Answers('BUSY', {})):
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
                          row['position'], row['hold_attempts']),
                         ('decision', 'question-open', 'STEP_4', 1))
        for _ in range(3):
            self.intake(h)
            h.passes()
        self.assertEqual((h.hold()['hold_attempts'], len(self.asks(h)),
                          len(self.asked()), len(self.comments)),
                         (1, 1, 1, 1))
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
        self.assertEqual((self.question_hold(h), h.hold()['hold_attempts']),
                         (('question-open', 'STEP_4'), 1))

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
        self.assertEqual((row['held'], row['hold_attempts'],
                          len(self.asks(h))), (0, 1, 1))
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
        self.assertEqual(h.hold()['hold_attempts'], 1)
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
            'left', 'Right!', 'answered', 'left', 7, 'x' * 33,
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
            self.assertEqual(h.hold()['hold_attempts'], n + 1)
            self.answer(h)
            h.passes(2)
        h.worker((block('One more?'),))
        h.passes(2)
        self.assertIsNone(h.hold())
        self.assertEqual(h.queued(), [])
        print('EV', h.events, h.log.read_text()[-600:])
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
