"""The rules of the decision ledger (`fleetd/decisions.py`).

1. Requests: one open per ticket and type, supersede, the same-content
   call, stored copies before the record, refusals.
2. Decisions: the ten checks in their order, the repeat rule, what a
   caller who is not authorised learns (nothing), content that changed
   and came back.
3. `find_decision`: another plan, another ticket, another type; the
   latest record wins; revoked and cooperative records; a decision that
   does not agree with its request.
4. Time: expiry, a clock set back, the 24-hour forward bound.
5. Voids.
6. Two threads.
7. What the ledger answers when it cannot write.

Numbers T10 to T14, T59, N1, N2, N4, N7 and N9 are the adversarial cases
of the plan. All ids, names and texts are made up.
"""
import os
import shutil
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

FLEET = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(FLEET))

from fleetd import content_id as cid  # noqa: E402
from fleetd import decisions as dc  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import ledger_format as lf  # noqa: E402

START = 1796724000  # 2026-12-08T10:00:00Z
HOUR = 3600
TICKET = 'TST-1'
TYPE = 'plan-approval'
OPERATOR = {'id': 'U0EXAMPLE', 'team': 'T0EXAMPLE'}
OTHER = {'id': 'U0OTHER', 'team': 'T0EXAMPLE'}
OPTIONS = ['approve', 'reject']

SIMPLE = b'''# Simple fix - TST-1

## Completion Checklist

- [ ] The label reads "Save"
'''
NOTES = b'''# Working Notes - TST-1

## Complexity

**Score:** simple

## Session Log
'''


class Clock:
    """A clock a test sets. It does not move by itself."""

    def __init__(self, now=START):
        self.now = now

    def __call__(self):
        return self.now


def allow(operator, channel, type_, ticket):
    return True


def deny(operator, channel, type_, ticket):
    return False


class Base(unittest.TestCase):

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='decisions-test-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.root = os.path.join(self.tmp, 'ledger')
        self.file = os.path.join(self.root, lg.FIRST_FILE)
        self.logs = []
        self.clock = Clock()
        self.ledger = lg.Ledger(self.root, clock=self.clock,
                                log=self.logs.append)
        self.dirs = {}
        self.plan(TICKET)

    # ── The files a decision is about ──

    def plan(self, ticket, simple=SIMPLE, notes=NOTES):
        path = os.path.join(self.tmp, f'{ticket}--work')
        os.makedirs(path, exist_ok=True)
        self.dirs[ticket] = path
        Path(path, 'simple-fix.md').write_bytes(simple)
        Path(path, 'notes.md').write_bytes(notes)

    def write(self, name, data, ticket=TICKET):
        Path(self.dirs[ticket], name).write_bytes(data)

    def compute(self, ticket=TICKET, type_=TYPE):
        """A compute function bound to this ticket's files."""
        scheme = cid.TYPE_SCHEMES[type_]
        if scheme == 'plan-v1':
            sources = cid.PlanSources(self.dirs[ticket], cid.PLAN_SIMPLE)
        else:
            sources = cid.NotesSource(self.dirs[ticket])
        return lambda: cid.compute(ticket, type_, scheme, sources)

    # ── The calls ──

    def request(self, ticket=TICKET, type_=TYPE, **kwargs):
        if 'compute' not in kwargs:
            kwargs['compute'] = self.compute(ticket, type_)
        kwargs.setdefault('question', 'approve-plan')
        kwargs.setdefault('options', list(OPTIONS))
        return dc.create_request(self.ledger, ticket, type_, **kwargs)

    def asked(self, **kwargs):
        made = self.request(**kwargs)
        self.assertTrue(made.ok, (made.code, made.detail))
        return made.record

    def decide(self, request, answer='approve', **kwargs):
        """A decision call from a caller who saw this request."""
        snapshot = request['snapshot']
        kwargs.setdefault('operator', dict(OPERATOR))
        kwargs.setdefault('channel', 'dashboard')
        kwargs.setdefault('client_ref', 'card-0001')
        kwargs.setdefault('content_id', request['content_id'])
        kwargs.setdefault('snapshot_sha256',
                          snapshot['sha256'] if snapshot else None)
        kwargs.setdefault('authorise', allow)
        kwargs.setdefault('compute', self.compute(request['ticket'],
                                                  request['type']))
        return dc.record_decision(self.ledger, request['request'], answer,
                                  **kwargs)

    def find(self, record, answer='approve', **kwargs):
        return dc.find_decision(self.ledger, record['ticket'],
                                record['type'], record['scheme'],
                                record['content_id'], answer, **kwargs)

    def lines(self):
        return Path(self.file).read_bytes().split(b'\n')[:-1]

    def refused(self, outcome, code):
        self.assertFalse(outcome.ok)
        self.assertEqual(outcome.code, code, outcome.detail)
        self.assertIsNone(outcome.record)
        self.assertFalse(outcome.duplicate)
        self.assertFalse(outcome.durable)


# ── 1. Requests ─────────────────────────────────────────────────────────────

class Requests(Base):
    def test_a_request_record(self):
        made = self.request(generation=3, plan_id='0123456789ab',
                            position='STEP_2_5')
        self.assertTrue(made.ok and made.durable and not made.duplicate)
        record = made.record
        computed = self.compute()()
        self.assertEqual(record['kind'], 'request')
        self.assertEqual(
            {k: record[k] for k in ('ticket', 'type', 'scheme', 'content_id',
                                    'content', 'question', 'options',
                                    'snapshot', 'generation', 'plan_id',
                                    'position', 'supersedes')},
            {'ticket': TICKET, 'type': TYPE, 'scheme': 'plan-v1',
             'content_id': computed.content_id, 'content': computed.content,
             'question': 'approve-plan', 'options': OPTIONS,
             'snapshot': computed.snapshot, 'generation': 3,
             'plan_id': '0123456789ab', 'position': 'STEP_2_5',
             'supersedes': None})
        self.assertRegex(record['request'], r'\A[0-9a-f]{32}\Z')
        self.assertEqual(record['assurance'], lg.assurance_level())
        self.assertEqual(record['expires'],
                         lf.format_ts(START + dc.DEFAULT_TTL_SECS))
        self.assertEqual(dc.DEFAULT_TTL_SECS, 72 * HOUR)

    def test_the_copies_are_stored_and_named_by_the_record(self):
        record = self.asked()
        computed = self.compute()()
        self.assertEqual(record['ext'], {'blobs': sorted(computed.blobs)})
        for name, data in computed.blobs.items():
            self.assertEqual(cid.read_blob(self.root, name), data)
        self.assertEqual(cid.read_blob(self.root,
                                       record['snapshot']['sha256']),
                         computed.display)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_the_copies_are_written_before_the_record(self):
        seen = []
        real = self.ledger.append_locked

        def spy(kind, fields, ext=None):
            seen.append(all(cid.read_blob(self.root, name) is not None
                            for name in ext['blobs']))
            return real(kind, fields, ext)
        with mock.patch.object(self.ledger, 'append_locked', spy):
            self.asked()
        self.assertEqual(seen, [True])

    def test_a_copy_that_cannot_be_stored_means_no_request(self):
        before = self.lines()
        with mock.patch.object(cid, 'store_blobs', return_value=cid.Stored(
                False, cid.BLOB_WRITE_FAILED, 'No space')):
            self.refused(self.request(), cid.BLOB_WRITE_FAILED)
        self.assertEqual(self.lines(), before)

    def test_the_same_content_writes_nothing(self):
        first = self.asked(generation=1)
        before = self.lines()
        again = self.request(generation=1)
        self.assertTrue(again.ok and again.duplicate)
        self.assertEqual(again.record, first)
        self.assertEqual(self.lines(), before)

    def test_other_content_supersedes(self):
        first = self.asked()
        self.write('simple-fix.md', SIMPLE + b'\nMore.\n')
        second = self.asked()
        self.assertEqual(second['supersedes'], first['request'])
        self.assertNotEqual(second['content_id'], first['content_id'])
        self.assertEqual(self.ledger.index.open_request(TICKET, TYPE),
                         second)
        self.refused(self.decide(first), dc.REQUEST_SUPERSEDED)

    def test_another_generation_supersedes(self):
        first = self.asked(generation=1)
        second = self.asked(generation=2)
        self.assertEqual(second['supersedes'], first['request'])
        self.assertEqual(second['content_id'], first['content_id'])

    def test_an_expired_open_request_is_superseded_not_returned(self):
        first = self.asked()
        self.clock.now += dc.DEFAULT_TTL_SECS
        second = self.asked()
        self.assertEqual(second['supersedes'], first['request'])

    def test_a_decided_request_is_not_reopened_or_named(self):
        first = self.asked()
        self.assertTrue(self.decide(first).ok)
        second = self.asked()
        self.assertIsNone(second['supersedes'])
        self.assertNotEqual(second['request'], first['request'])

    def test_one_open_request_per_ticket_and_type(self):
        self.plan('TST-2')
        risk = NOTES + b'\n## Regression Risk\n\n| a.py | TST-0 |\n'
        self.write('notes.md', risk)
        a = self.asked()
        b = self.asked(ticket='TST-2')
        c = self.asked(type_='regression-risk-ack', question='ack-risk',
                       options=['acknowledge'])
        self.assertEqual([r['supersedes'] for r in (a, b, c)],
                         [None, None, None])
        index = self.ledger.index
        self.assertEqual(index.open_request(TICKET, TYPE), a)
        self.assertEqual(index.open_request('TST-2', TYPE), b)
        self.assertEqual(index.open_request(TICKET, 'regression-risk-ack'), c)

    def test_content_that_cannot_be_read_means_no_request(self):
        before = self.lines()
        os.unlink(os.path.join(self.dirs[TICKET], 'simple-fix.md'))
        self.refused(self.request(), dc.CONTENT_UNREADABLE)
        self.write('simple-fix.md', b'x' * (cid.DISPLAY_LIMIT + 1))
        self.refused(self.request(), dc.CONTENT_TOO_LARGE_TO_SHOW)
        self.assertEqual(self.lines(), before)
        self.assertFalse(os.path.exists(os.path.join(self.root, 'blobs')))

    def test_a_compute_function_is_not_trusted(self):
        good = self.compute()()

        def boom():
            raise RuntimeError('secret path')
        cases = {
            'raises': boom,
            'gives nothing': lambda: None,
            'gives a dict': lambda: good._asdict(),
            'another ticket': self.compute_for('TST-2'),
            'another type': lambda: good._replace(type='merge'),
            'another scheme': lambda: good._replace(scheme='plan-v2'),
            'not a content record': lambda: good._replace(
                content='files'),
            'a number the format refuses': lambda: good._replace(
                content={'size': 1.5}),
        }
        before = self.lines()
        for name, compute in cases.items():
            with self.subTest(name=name):
                made = self.request(compute=compute)
                self.refused(made, dc.CONTENT_UNREADABLE)
                self.assertNotIn('secret', made.detail)
        self.assertEqual(self.lines(), before)

    def compute_for(self, ticket):
        self.plan(ticket)
        return self.compute(ticket)

    def test_the_content_id_is_computed_again_from_the_record(self):
        good = self.compute()()
        record = self.asked(
            compute=lambda: good._replace(content_id='f' * 64))
        self.assertEqual(record['content_id'], good.content_id)

    def test_known_words_and_arguments(self):
        before = self.lines()
        for type_ in ('plan-approved', 'Plan-Approval', '', None, ['merge']):
            with self.subTest(type=type_):
                self.refused(self.request(type_=type_,
                                          compute=self.compute()),
                             dc.TYPE_UNKNOWN)
        for ttl in (0, -1, True, 1.5, '72', None, 10 ** 12):
            with self.subTest(ttl=ttl):
                self.refused(self.request(ttl=ttl), dc.BAD_ARGUMENT)
        for kwargs in ({'question': 'Not A Word'}, {'options': []},
                       {'options': ['Approve']}, {'generation': -1},
                       {'plan_id': 'a\nb'}):
            with self.subTest(kwargs=kwargs):
                made = self.request(**kwargs)
                self.assertFalse(made.ok)
                self.assertIsNone(made.record)
        self.assertEqual(self.lines(), before)

    def test_an_outside_type_fails_closed(self):
        # N10 at this layer: the rule layer has no way round it either.
        made = self.request(
            type_='merge', question='merge-pr', options=['merge'],
            compute=lambda: cid.compute(TICKET, 'merge', 'merge-v1'))
        self.refused(made, dc.CONTENT_UNREADABLE)


# ── 2. Decisions ────────────────────────────────────────────────────────────

class Decisions(Base):
    def test_a_decision_record(self):
        request = self.asked()
        made = self.decide(request)
        self.assertTrue(made.ok and made.durable and not made.duplicate)
        record = made.record
        self.assertEqual(record['kind'], 'decision')
        self.assertEqual(
            {k: record[k] for k in ('request', 'ticket', 'type', 'scheme',
                                    'content_id', 'answer', 'operator',
                                    'channel', 'client_ref',
                                    'snapshot_sha256')},
            {'request': request['request'], 'ticket': TICKET, 'type': TYPE,
             'scheme': 'plan-v1', 'content_id': request['content_id'],
             'answer': 'approve', 'operator': OPERATOR,
             'channel': 'dashboard', 'client_ref': 'card-0001',
             'snapshot_sha256': request['snapshot']['sha256']})
        self.assertEqual(record['seq'], request['seq'] + 1)
        self.assertEqual(self.find(request).record, record)
        self.assertEqual(lg.verify(self.root)[0], 0)

    def test_authorise_is_asked_with_the_request_s_own_type_and_ticket(self):
        request = self.asked()
        seen = []

        def authorise(*args):
            seen.append(args)
            return True
        self.assertTrue(self.decide(request, authorise=authorise).ok)
        self.assertEqual(seen, [(OPERATOR, 'dashboard', TYPE, TICKET)])

    def test_t14_decide_twice(self):
        request = self.asked()
        first = self.decide(request)
        before = self.lines()
        again = self.decide(request)
        self.assertTrue(again.ok and again.duplicate)
        self.assertEqual(again.record, first.record)
        self.assertEqual(self.lines(), before)
        self.assertEqual(len(self.ledger.index.decisions[
            (TICKET, TYPE, 'plan-v1', request['content_id'])]), 1)

    def test_t14_the_repeat_rule_is_exact(self):
        request = self.asked()
        self.decide(request)
        before = self.lines()
        self.refused(self.decide(request, answer='reject'), dc.REQUEST_USED)
        self.refused(self.decide(request, operator=dict(OTHER)),
                     dc.REQUEST_USED)
        self.refused(self.decide(request, operator={'id': 'U0EXAMPLE',
                                                    'team': None}),
                     dc.REQUEST_USED)
        self.assertEqual(self.lines(), before)

    def test_t14_a_repeat_after_the_content_changed_is_still_the_first(self):
        # The first decision stands for the content it named. A retry of
        # the same call gets that record; it is not a new decision.
        request = self.asked()
        first = self.decide(request)
        self.write('simple-fix.md', SIMPLE + b'\nMore.\n')
        self.clock.now += 100 * HOUR
        again = self.decide(request)
        self.assertTrue(again.duplicate)
        self.assertEqual(again.record, first.record)

    def test_t12_a_used_request_takes_no_second_decision(self):
        request = self.asked()
        self.decide(request)
        self.refused(self.decide(request, answer='reject',
                                 operator=dict(OTHER)), dc.REQUEST_USED)

    def test_n9_a_card_for_older_content(self):
        request = self.asked()
        before = self.lines()
        for kwargs in ({'content_id': 'a' * 64},
                       {'snapshot_sha256': 'b' * 64},
                       {'content_id': None}, {'snapshot_sha256': None},
                       {'content_id': request['snapshot']['sha256'],
                        'snapshot_sha256': request['content_id']}):
            with self.subTest(kwargs=kwargs):
                self.refused(self.decide(request, **kwargs), dc.CLIENT_STALE)
        self.assertEqual(self.lines(), before)
        self.assertTrue(self.decide(request).ok)

    def test_n9_the_card_of_the_superseded_request(self):
        old = self.asked()
        self.write('simple-fix.md', SIMPLE + b'\nMore.\n')
        new = self.asked()
        # The old card names the old request: superseded.
        self.refused(self.decide(old), dc.REQUEST_SUPERSEDED)
        # The new request id with what the old card showed: stale.
        self.refused(self.decide(new, content_id=old['content_id'],
                                 snapshot_sha256=old['snapshot']['sha256']),
                     dc.CLIENT_STALE)

    def test_t59_content_changed_writes_nothing_and_comes_back(self):
        request = self.asked()
        before = self.lines()
        self.write('simple-fix.md',
                   SIMPLE + b'\n## Amendment #1\n\nUse a darker colour.\n')
        for _ in range(3):
            self.refused(self.decide(request), dc.CONTENT_CHANGED)
        self.assertEqual(self.lines(), before)
        self.assertEqual(self.find(request).code, dc.NO_DECISION)
        self.assertEqual(self.ledger.index.open_request(TICKET, TYPE),
                         request)
        self.write('simple-fix.md', SIMPLE)
        self.assertTrue(self.decide(request).ok)

    def test_a_ticked_box_is_not_a_change(self):
        request = self.asked()
        self.write('simple-fix.md', SIMPLE.replace(b'- [ ]', b'- [x]'))
        self.assertTrue(self.decide(request).ok)

    def test_a_changed_covered_notes_section_is_a_change(self):
        request = self.asked()
        self.write('notes.md', NOTES.replace(b'simple', b'complex'))
        self.refused(self.decide(request), dc.CONTENT_CHANGED)
        self.write('notes.md', NOTES + b'\n### 2026-01-02\n- Pushed\n')
        self.assertTrue(self.decide(request).ok)

    def test_content_that_cannot_be_read_now(self):
        request = self.asked()
        before = self.lines()
        path = os.path.join(self.dirs[TICKET], 'simple-fix.md')
        os.unlink(path)
        self.refused(self.decide(request), dc.CONTENT_UNREADABLE)
        os.symlink(os.path.join(self.dirs[TICKET], 'notes.md'), path)
        self.refused(self.decide(request), dc.CONTENT_UNREADABLE)
        os.unlink(path)
        self.write('simple-fix.md', b'x' * (cid.DISPLAY_LIMIT + 1))
        made = self.decide(request)
        self.refused(made, dc.CONTENT_UNREADABLE)
        self.assertEqual(self.lines(), before)
        self.write('simple-fix.md', SIMPLE)
        self.assertTrue(self.decide(request).ok)

    def test_a_compute_for_another_ticket_is_not_this_content(self):
        self.plan('TST-2')
        request = self.asked()
        self.refused(self.decide(request, compute=self.compute('TST-2')),
                     dc.CONTENT_UNREADABLE)
        good = self.compute()()
        self.refused(self.decide(request, compute=lambda: good._replace(
            content={'files': [], 'notes': [], 'ticket_body': None})),
            dc.CONTENT_CHANGED)

    def test_an_answer_that_is_not_an_option(self):
        request = self.asked()
        before = self.lines()
        for answer in ('maybe', 'Approve', '', None, ['approve'], 1):
            with self.subTest(answer=answer):
                self.refused(self.decide(request, answer=answer),
                             dc.ANSWER_INVALID)
        self.assertEqual(self.lines(), before)

    def test_n7_many_refused_calls_do_not_grow_the_chain(self):
        request = self.asked()
        before = Path(self.file).read_bytes()
        head = Path(self.root + '.head.json').read_bytes()
        for n in range(200):
            self.decide(request, authorise=deny)
            self.decide(request, answer='maybe')
            self.decide(request, content_id='a' * 64)
            dc.record_decision(self.ledger, f'{n:032x}', 'approve',
                               dict(OPERATOR), 'dashboard', None, 'a' * 64,
                               None, allow, self.compute())
        self.assertEqual(Path(self.file).read_bytes(), before)
        self.assertEqual(Path(self.root + '.head.json').read_bytes(), head)
        self.assertEqual(self.ledger.seq, request['seq'])


class WhoMayDecide(Base):
    def test_authorise_must_say_exactly_true(self):
        request = self.asked()

        def boom(*args):
            raise RuntimeError('list not reachable')
        for name, authorise in {
                'false': deny, 'none': lambda *a: None,
                'truthy': lambda *a: 1, 'a string': lambda *a: 'yes',
                'raises': boom, 'not a function': 'allow',
                'missing': None}.items():
            with self.subTest(name=name):
                self.refused(self.decide(request, authorise=authorise),
                             dc.NOT_AUTHORISED)
        self.assertEqual(self.ledger.index.decision_of, {})

    def test_the_operator_and_the_channel_are_checked_first(self):
        request = self.asked()
        asked = []

        def authorise(*args):
            asked.append(args)
            return True
        for kwargs in ({'operator': None}, {'operator': 'U0EXAMPLE'},
                       {'operator': {'id': 'U0EXAMPLE'}},
                       {'operator': {'id': 7, 'team': None}},
                       {'operator': dict(OPERATOR, role='admin')},
                       {'channel': 'policy'}, {'channel': 'email'},
                       {'channel': None}, {'channel': ['slack']}):
            with self.subTest(kwargs=kwargs):
                self.refused(self.decide(request, authorise=authorise,
                                         **kwargs), dc.NOT_AUTHORISED)
        self.assertEqual(asked, [])

    def test_a_person_s_decision_is_never_on_the_policy_channel(self):
        request = self.asked()
        self.refused(self.decide(request, channel=lf.POLICY_CHANNEL),
                     dc.NOT_AUTHORISED)
        for channel in ('slack', 'dashboard', 'terminal'):
            with self.subTest(channel=channel):
                made = self.decide(self.asked(generation=len(channel)),
                                   channel=channel)
                self.assertEqual(made.record['channel'], channel)

    def test_a_caller_who_is_not_authorised_learns_nothing(self):
        # Every state a request can be in gives the same answer, with the
        # same (empty) detail, as a request that does not exist.
        self.plan('TST-2')
        self.plan('TST-3')
        self.plan('TST-4')
        self.plan('TST-5')
        states = {}
        states['open'] = self.asked()
        used = self.asked(ticket='TST-2')
        self.decide(used)
        states['used'] = used
        old = self.asked(ticket='TST-3')
        self.asked(ticket='TST-3', generation=2)
        states['superseded'] = old
        gone = self.asked(ticket='TST-4')
        dc.void(self.ledger, gone['request'], 'cancelled')
        states['void'] = gone
        late = self.asked(ticket='TST-5', ttl=1)
        states['expired'] = late
        changed = self.asked(ticket=TICKET, generation=9)
        states['content changed'] = changed
        self.write('simple-fix.md', SIMPLE + b'x')
        self.clock.now += 10
        before = self.lines()
        unknown = dc.record_decision(
            self.ledger, 'f' * 32, 'approve', dict(OPERATOR), 'dashboard',
            None, 'a' * 64, None, deny, self.compute())
        self.refused(unknown, dc.NOT_AUTHORISED)
        for name, request in states.items():
            for kwargs in ({}, {'answer': 'maybe'}, {'content_id': 'a' * 64}):
                with self.subTest(state=name, kwargs=kwargs):
                    made = self.decide(request, authorise=deny, **kwargs)
                    self.refused(made, dc.NOT_AUTHORISED)
                    self.assertEqual((made.code, made.detail),
                                     (unknown.code, unknown.detail))
        self.assertEqual(self.lines(), before)

    def test_an_unknown_request_is_asked_about_with_no_type_or_ticket(self):
        seen = []

        def authorise(*args):
            seen.append(args)
            return True
        made = dc.record_decision(
            self.ledger, 'f' * 32, 'approve', dict(OPERATOR), 'dashboard',
            None, 'a' * 64, None, authorise, self.compute())
        self.refused(made, dc.REQUEST_UNKNOWN)
        self.assertEqual(seen, [(OPERATOR, 'dashboard', None, None)])
        for request_id in (None, 7, ['x'], '', 'not-hex'):
            with self.subTest(request_id=request_id):
                self.refused(dc.record_decision(
                    self.ledger, request_id, 'approve', dict(OPERATOR),
                    'dashboard', None, 'a' * 64, None, allow,
                    self.compute()), dc.REQUEST_UNKNOWN)


class CheckOrder(Base):
    """Each call breaks one check more than the last. The answer is
    always the first broken check of the list."""

    ORDER = [dc.NOT_AUTHORISED, dc.REQUEST_SUPERSEDED, dc.REQUEST_USED,
             dc.REQUEST_EXPIRED, dc.ANSWER_INVALID, dc.CLIENT_STALE,
             dc.CONTENT_UNREADABLE, dc.CONTENT_CHANGED]

    def broken(self, first):
        """A decision call in which every check from `first` on fails."""
        index = self.ORDER.index(first)
        fails = set(self.ORDER[index:])
        kwargs = {'authorise': deny if dc.NOT_AUTHORISED in fails else allow}
        request = self.asked(ttl=10)
        if dc.REQUEST_SUPERSEDED in fails:
            self.asked(generation=2, ttl=10)
            if dc.REQUEST_USED in fails:
                # The rule layer never decides a superseded request, so
                # this record is written past it.
                self.assertTrue(self.ledger.append('decision', {
                    'request': request['request'], 'ticket': TICKET,
                    'type': TYPE, 'scheme': 'plan-v1',
                    'content_id': request['content_id'], 'answer': 'reject',
                    'operator': dict(OTHER), 'channel': 'terminal',
                    'client_ref': None, 'snapshot_sha256': None}).ok)
        elif dc.REQUEST_USED in fails:
            self.assertTrue(self.decide(request, operator=dict(OTHER)).ok)
        if dc.REQUEST_EXPIRED in fails:
            self.clock.now += 100
        answer = 'maybe' if dc.ANSWER_INVALID in fails else 'approve'
        if dc.CLIENT_STALE in fails:
            kwargs['content_id'] = 'a' * 64
        if dc.CONTENT_CHANGED in fails:
            self.write('simple-fix.md', SIMPLE + b'changed\n')
        if dc.CONTENT_UNREADABLE in fails:
            os.unlink(os.path.join(self.dirs[TICKET], 'simple-fix.md'))
        return self.decide(request, answer=answer, **kwargs)

    def test_the_first_broken_check_names_the_refusal(self):
        for first in self.ORDER:
            with self.subTest(first=first):
                self.tearDown_files()
                self.refused(self.broken(first), first)

    def tearDown_files(self):
        shutil.rmtree(self.root, ignore_errors=True)
        try:
            os.unlink(self.root + '.head.json')
        except FileNotFoundError:
            pass
        self.clock.now = START
        self.ledger = lg.Ledger(self.root, clock=self.clock,
                                log=self.logs.append)
        self.plan(TICKET)

    def test_unknown_comes_after_not_authorised_and_before_the_rest(self):
        made = dc.record_decision(
            self.ledger, 'f' * 32, 'maybe', dict(OPERATOR), 'dashboard',
            None, None, None, allow, lambda: None)
        self.refused(made, dc.REQUEST_UNKNOWN)

    def test_a_faulted_ledger_gets_no_stored_copy(self):
        self.asked()
        blobs = os.path.join(self.root, 'blobs')
        before = sorted(os.listdir(blobs))
        with open(self.file, 'ab') as handle:
            handle.write(b'not a record\n')
        self.write('simple-fix.md', SIMPLE + b'\nAlso delete the table.\n')
        new = self.compute()()
        self.assertFalse(set(new.blobs) <= set(before))
        ledger = lg.Ledger(self.root, clock=self.clock, log=self.logs.append)
        calls = []

        def compute():
            calls.append(1)
            return new
        self.refused(dc.create_request(ledger, TICKET, TYPE, compute,
                                       'approve-plan', list(OPTIONS)),
                     dc.LEDGER_UNAVAILABLE)
        self.assertEqual(calls, [])
        self.assertEqual(sorted(os.listdir(blobs)), before)

    def test_a_faulted_ledger_comes_before_everything(self):
        request = self.asked()
        with open(self.file, 'ab') as handle:
            handle.write(b'not a record\n')
        asked = []
        ledger = lg.Ledger(self.root, clock=self.clock, log=self.logs.append)
        self.assertTrue(ledger.fault)
        made = dc.record_decision(
            ledger, request['request'], 'approve', dict(OPERATOR),
            'dashboard', None, request['content_id'],
            request['snapshot']['sha256'],
            lambda *a: asked.append(a) or False, self.compute())
        self.refused(made, dc.LEDGER_UNAVAILABLE)
        self.assertEqual(asked, [])
        self.refused(dc.create_request(ledger, TICKET, TYPE, self.compute(),
                                       'approve-plan', list(OPTIONS)),
                     dc.LEDGER_UNAVAILABLE)
        self.refused(dc.void(ledger, request['request'], 'cancelled'),
                     dc.LEDGER_UNAVAILABLE)
        self.refused(dc.find_decision(ledger, TICKET, TYPE, 'plan-v1',
                                      request['content_id'], 'approve'),
                     dc.LEDGER_UNAVAILABLE)


# ── 3. find_decision ────────────────────────────────────────────────────────

class Find(Base):
    def approved(self, **kwargs):
        request = self.asked(**kwargs)
        made = self.decide(request)
        self.assertTrue(made.ok, made.code)
        return request, made.record

    def test_t10_a_decision_does_not_cover_a_new_plan(self):
        request, record = self.approved()
        self.write('simple-fix.md', SIMPLE + b'\nAlso delete the table.\n')
        now = self.compute()()
        self.assertNotEqual(now.content_id, request['content_id'])
        found = dc.find_decision(self.ledger, TICKET, TYPE, 'plan-v1',
                                 now.content_id, 'approve')
        self.refused(found, dc.NO_DECISION)
        self.assertEqual(self.find(request).record, record)

    def test_t11_a_decision_does_not_cover_another_ticket(self):
        request, _ = self.approved()
        self.plan('TST-2')
        other = self.compute('TST-2')()
        # The same bytes, another ticket: another content id.
        self.assertEqual(other.content, self.compute()().content)
        self.assertNotEqual(other.content_id, request['content_id'])
        for ticket, content_id in (('TST-2', other.content_id),
                                   ('TST-2', request['content_id'])):
            self.refused(dc.find_decision(self.ledger, ticket, TYPE,
                                          'plan-v1', content_id, 'approve'),
                         dc.NO_DECISION)

    def test_t12_a_decision_does_not_cover_another_type_or_scheme(self):
        request, _ = self.approved()
        for type_, scheme in (('regression-risk-ack', 'plan-v1'),
                              ('regression-risk-ack', 'risk-v1'),
                              ('merge', 'plan-v1'), (TYPE, 'plan-v2')):
            with self.subTest(type=type_, scheme=scheme):
                self.refused(dc.find_decision(
                    self.ledger, TICKET, type_, scheme,
                    request['content_id'], 'approve'), dc.NO_DECISION)

    def test_the_answer_is_part_of_the_question(self):
        request, record = self.approved()
        self.refused(self.find(request, answer='reject'), dc.NO_DECISION)
        self.assertEqual(self.find(request, answer='approve').record, record)

    def test_approved_then_rejected_is_not_approved(self):
        request, _ = self.approved()
        second = self.asked()
        self.assertEqual(second['content_id'], request['content_id'])
        rejected = self.decide(second, answer='reject')
        self.assertTrue(rejected.ok)
        self.refused(self.find(request, answer='approve'), dc.NO_DECISION)
        self.assertEqual(self.find(request, answer='reject').record,
                         rejected.record)

    def test_rejected_then_approved_is_approved(self):
        request = self.asked()
        self.decide(request, answer='reject')
        second = self.asked()
        approved = self.decide(second)
        self.assertEqual(self.find(request).record, approved.record)
        self.refused(self.find(request, answer='reject'), dc.NO_DECISION)

    def revoke(self, record):
        result = self.ledger.append('revoke', {
            'decision_seq': record['seq'], 'reason': 'mistake',
            'operator': dict(OPERATOR), 'channel': 'terminal'})
        self.assertTrue(result.ok, (result.code, result.detail))

    def other_plan(self):
        self.write('simple-fix.md', SIMPLE + b'\nAlso delete the table.\n')

    def test_a_revoked_approval_is_no_approval(self):
        request, record = self.approved()
        self.revoke(record)
        self.refused(self.find(request), dc.NO_DECISION)

    def test_a_revoked_approval_does_not_fall_back_to_an_earlier_one(self):
        request, _ = self.approved()
        _, second = self.approved()
        self.revoke(second)
        self.refused(self.find(request), dc.NO_DECISION)

    def test_revoking_a_rejection_brings_no_approval_back(self):
        request, _ = self.approved()
        rejected = self.decide(self.asked(), answer='reject').record
        self.revoke(rejected)
        self.refused(self.find(request), dc.NO_DECISION)
        # A new approval after it is an approval.
        _, again = self.approved()
        self.assertEqual(self.find(request).record, again)

    def test_a_rejection_of_other_content_stands_against_an_approval(self):
        """Approve A, reject B, put the files back to A: not approved."""
        first, _ = self.approved()
        self.other_plan()
        second = self.asked()
        self.assertNotEqual(second['content_id'], first['content_id'])
        rejected = self.decide(second, answer='reject')
        self.assertTrue(rejected.ok, rejected.code)
        self.write('simple-fix.md', SIMPLE)
        self.assertEqual(self.compute()().content_id, first['content_id'])
        self.refused(self.find(first), dc.NO_DECISION)
        self.refused(self.find(second), dc.NO_DECISION)
        # A later approval of A, after that rejection, is returned.
        third, approved = self.approved()
        self.assertEqual(third['content_id'], first['content_id'])
        self.assertEqual(self.find(first).record, approved)

    def test_an_approval_of_other_content_is_passed_over(self):
        first, record = self.approved()
        self.other_plan()
        second, other = self.approved()
        self.assertEqual(self.find(first).record, record)
        self.assertEqual(self.find(second).record, other)

    def test_another_type_or_ticket_does_not_stand_against_it(self):
        self.plan(TICKET, notes=NOTES + b'\n## Regression Risk\n\nrisk\n')
        request, record = self.approved()
        risk = self.asked(type_='regression-risk-ack')
        self.assertTrue(self.decide(risk, answer='reject').ok)
        self.plan('TST-2')
        other = self.asked(ticket='TST-2')
        self.assertTrue(self.decide(other, answer='reject').ok)
        self.assertEqual(self.find(request).record, record)

    def test_minimum_enforced_passes_over_cooperative_records(self):
        request, record = self.approved()
        self.assertEqual(record['assurance'], 'cooperative')
        self.assertEqual(self.find(request).record, record)
        self.assertEqual(self.find(request, minimum='cooperative').record,
                         record)
        self.refused(self.find(request, minimum='enforced'), dc.NO_DECISION)
        self.refused(self.find(request, minimum='strict'), dc.BAD_ARGUMENT)
        self.refused(self.find(request, require_person=None),
                     dc.BAD_ARGUMENT)

    def enforced(self, level):
        self.ledger = lg.Ledger(self.root, clock=self.clock,
                                log=self.logs.append,
                                assurance=lambda: level[0])

    def test_minimum_enforced_finds_an_enforced_record(self):
        level = ['enforced']
        self.enforced(level)
        request, record = self.approved()
        self.assertEqual(record['assurance'], 'enforced')
        self.assertEqual(self.find(request, minimum='enforced').record,
                         record)
        # A later cooperative approval of the same content is passed
        # over, and the enforced one under it is found.
        level[0] = 'cooperative'
        _, weak = self.approved()
        self.assertEqual(self.find(request, minimum='enforced').record,
                         record)
        self.assertEqual(self.find(request).record, weak)

    def test_a_cooperative_rejection_stands_against_enforced(self):
        """A "no" is never passed over for its level."""
        level = ['enforced']
        self.enforced(level)
        request, record = self.approved()
        level[0] = 'cooperative'
        rejected = self.decide(self.asked(), answer='reject')
        self.assertEqual(rejected.record['assurance'], 'cooperative')
        self.refused(self.find(request, minimum='enforced'), dc.NO_DECISION)
        self.refused(self.find(request), dc.NO_DECISION)

    def test_a_reader_gives_the_same_answer_without_the_lock(self):
        request, record = self.approved()
        reader = lg.open_reader(self.root)
        found = dc.find_decision(reader, TICKET, TYPE, 'plan-v1',
                                 request['content_id'], 'approve')
        self.assertEqual(found.record, record)
        self.refused(dc.find_decision(reader, 'TST-2', TYPE, 'plan-v1',
                                      request['content_id'], 'approve'),
                     dc.NO_DECISION)

    def test_a_faulted_reader_is_not_no_decision(self):
        request, _ = self.approved()
        data = Path(self.file).read_bytes()
        Path(self.file).write_bytes(data.replace(b'"approve-plan"',
                                                 b'"approve-plaN"', 1))
        reader = lg.open_reader(self.root)
        self.assertTrue(reader.fault)
        self.refused(dc.find_decision(reader, TICKET, TYPE, 'plan-v1',
                                      request['content_id'], 'approve'),
                     dc.LEDGER_UNAVAILABLE)

    def test_a_writer_object_reads_what_another_writer_wrote(self):
        other = lg.Ledger(self.root, clock=self.clock, log=self.logs.append)
        request, record = self.approved()
        found = dc.find_decision(other, TICKET, TYPE, 'plan-v1',
                                 request['content_id'], 'approve')
        self.assertEqual(found.record, record)


class NotTied(Base):
    """A `decision` record written past the rule layer, which the format
    allows, stands for nothing."""

    def raw(self, request_id, content_id, **changes):
        fields = {'request': request_id, 'ticket': TICKET, 'type': TYPE,
                  'scheme': 'plan-v1', 'content_id': content_id,
                  'answer': 'approve', 'operator': dict(OPERATOR),
                  'channel': 'terminal', 'client_ref': None,
                  'snapshot_sha256': None}
        fields.update(changes)
        result = self.ledger.append('decision', fields)
        self.assertTrue(result.ok, (result.code, result.detail))
        return result.record

    def none_for(self, content_id, ticket=TICKET, type_=TYPE):
        self.refused(dc.find_decision(self.ledger, ticket, type_, 'plan-v1',
                                      content_id, 'approve'),
                     dc.NO_DECISION)

    def test_a_decision_with_no_request(self):
        content_id = self.compute()().content_id
        self.raw('e' * 32, content_id)
        self.none_for(content_id)

    def test_a_decision_for_other_content_than_its_request(self):
        request = self.asked()
        self.write('simple-fix.md', SIMPLE + b'\nAlso delete the table.\n')
        other = self.compute()().content_id
        self.raw(request['request'], other,
                 snapshot_sha256=request['snapshot']['sha256'])
        self.none_for(other)

    def test_a_decision_for_another_ticket_or_type_than_its_request(self):
        request = self.asked()
        shown = request['snapshot']['sha256']
        self.raw(request['request'], request['content_id'], ticket='TST-2',
                 snapshot_sha256=shown)
        self.none_for(request['content_id'], ticket='TST-2')
        second = self.asked(generation=2)
        self.raw(second['request'], second['content_id'], type='merge',
                 snapshot_sha256=shown)
        self.none_for(second['content_id'], type_='merge')

    def test_an_answer_that_was_not_an_option(self):
        request = self.asked(options=['reject'])
        self.raw(request['request'], request['content_id'],
                 snapshot_sha256=request['snapshot']['sha256'])
        self.none_for(request['content_id'])

    def test_another_snapshot_than_the_request_showed(self):
        request = self.asked()
        self.raw(request['request'], request['content_id'],
                 snapshot_sha256='c' * 64)
        self.none_for(request['content_id'])

    def test_a_second_decision_of_one_request(self):
        request = self.asked()
        rejected = self.decide(request, answer='reject')
        self.raw(request['request'], request['content_id'],
                 snapshot_sha256=request['snapshot']['sha256'])
        self.none_for(request['content_id'])
        # The untied record is the latest, so nothing stands: not the
        # hand-written approval, and not the rejection under it either.
        self.refused(dc.find_decision(
            self.ledger, TICKET, TYPE, 'plan-v1', request['content_id'],
            'reject'), dc.NO_DECISION)
        self.assertTrue(rejected.ok)

    def test_a_policy_record_needs_no_request(self):
        computed = self.compute()()
        result = self.ledger.append('policy', {
            'ticket': TICKET, 'type': TYPE, 'scheme': 'plan-v1',
            'content_id': computed.content_id, 'content': computed.content,
            'answer': 'approve', 'rule': 'auto-mode', 'generation': None,
            'position': None})
        self.assertTrue(result.ok, (result.code, result.detail))
        self.none_for(computed.content_id)
        found = dc.find_decision(self.ledger, TICKET, TYPE, 'plan-v1',
                                 computed.content_id, 'approve',
                                 require_person=False)
        self.assertEqual(found.record, result.record)

    def policy(self, content_id, content, answer='approve'):
        result = self.ledger.append('policy', {
            'ticket': TICKET, 'type': TYPE, 'scheme': 'plan-v1',
            'content_id': content_id, 'content': content,
            'answer': answer, 'rule': 'auto-mode', 'generation': None,
            'position': None})
        self.assertTrue(result.ok, (result.code, result.detail))
        return result.record

    def either(self, content_id, **kwargs):
        return dc.find_decision(self.ledger, TICKET, TYPE, 'plan-v1',
                                content_id, 'approve', require_person=False,
                                **kwargs)

    def test_a_policy_record_never_stands_against_a_person_s_no(self):
        request = self.asked()
        content_id = request['content_id']
        self.assertTrue(self.decide(request, answer='reject').ok)
        self.policy(content_id, request['content'])
        self.refused(self.either(content_id), dc.NO_DECISION)
        self.none_for(content_id)

    def test_a_person_s_no_for_other_content_stands_against_policy(self):
        first = self.compute()()
        self.policy(first.content_id, first.content)
        self.write('simple-fix.md', SIMPLE + b'\nAlso delete the table.\n')
        self.assertTrue(self.decide(self.asked(), answer='reject').ok)
        self.refused(self.either(first.content_id), dc.NO_DECISION)

    def test_a_person_s_yes_is_found_before_a_policy_record(self):
        request = self.asked()
        made = self.decide(request)
        self.policy(request['content_id'], request['content'])
        self.assertEqual(self.either(request['content_id']).record,
                         made.record)

    def test_a_policy_no_and_a_revoked_policy_record(self):
        computed = self.compute()()
        first = self.policy(computed.content_id, computed.content)
        self.policy(computed.content_id, computed.content, answer='hold')
        self.refused(self.either(computed.content_id), dc.NO_DECISION)
        again = self.policy(computed.content_id, computed.content)
        self.assertEqual(self.either(computed.content_id).record, again)
        self.assertTrue(self.ledger.append('revoke', {
            'decision_seq': again['seq'], 'reason': 'mistake',
            'operator': None, 'channel': 'policy'}).ok)
        self.refused(self.either(computed.content_id), dc.NO_DECISION)
        self.assertTrue(first)

    def test_a_policy_record_does_not_cover_other_content(self):
        first = self.compute()()
        self.policy(first.content_id, first.content)
        self.write('simple-fix.md', SIMPLE + b'\nAlso delete the table.\n')
        other = self.compute()()
        self.assertNotEqual(other.content_id, first.content_id)
        self.refused(self.either(other.content_id), dc.NO_DECISION)
        self.assertTrue(self.either(first.content_id).ok)

    def test_a_policy_record_below_the_minimum(self):
        computed = self.compute()()
        self.policy(computed.content_id, computed.content)
        self.refused(self.either(computed.content_id, minimum='enforced'),
                     dc.NO_DECISION)

    def test_a_decision_not_later_than_its_request(self):
        """The format lets a decision name a request that comes after it."""
        content_id = self.compute()().content_id
        early = 'e' * 32
        self.raw(early, content_id)
        result = self.ledger.append('request', {
            'request': early, 'ticket': TICKET, 'type': TYPE,
            'scheme': 'plan-v1', 'content_id': content_id,
            'content': self.compute()().content, 'question': 'q',
            'options': ['approve', 'reject'], 'generation': None,
            'plan_id': None, 'position': None, 'expires': None,
            'snapshot': None, 'supersedes': None})
        self.assertTrue(result.ok, (result.code, result.detail))
        index = lg.open_reader(self.root).index
        decision = index.decision_of[early]
        self.assertLess(decision['seq'], index.requests[early]['seq'])
        self.assertFalse(dc._tied(index, decision))
        self.none_for(content_id)

    def test_a_decision_after_its_request_was_void(self):
        request = self.asked()
        self.assertTrue(dc.void(self.ledger, request['request'],
                                'cancelled').ok)
        self.raw(request['request'], request['content_id'],
                 snapshot_sha256=request['snapshot']['sha256'])
        self.none_for(request['content_id'])

    def test_a_void_after_the_decision_does_not_untie_it(self):
        request = self.asked()
        made = self.decide(request)
        self.assertTrue(self.ledger.append('void', {
            'request': request['request'], 'reason': 'cancelled'}).ok)
        found = dc.find_decision(self.ledger, TICKET, TYPE, 'plan-v1',
                                 request['content_id'], 'approve')
        self.assertEqual(found.record, made.record)

    def test_a_decision_after_its_request_expired(self):
        request = self.asked(ttl=HOUR)
        self.clock.now = START + HOUR + 1
        self.raw(request['request'], request['content_id'],
                 snapshot_sha256=request['snapshot']['sha256'])
        self.none_for(request['content_id'])

    def test_a_decision_at_the_moment_of_expiry_is_tied(self):
        request = self.asked(ttl=HOUR)
        self.clock.now = START + HOUR
        record = self.raw(request['request'], request['content_id'],
                          snapshot_sha256=request['snapshot']['sha256'])
        index = lg.open_reader(self.root).index
        self.assertTrue(dc._tied(index, index.decision_of[record['request']]))


# ── 4. Time ─────────────────────────────────────────────────────────────────

class Time(Base):
    def test_t13_decide_after_expiry(self):
        request = self.asked(ttl=HOUR)
        before = self.lines()
        self.clock.now = START + HOUR
        self.refused(self.decide(request), dc.REQUEST_EXPIRED)
        self.clock.now = START + 100 * HOUR
        self.refused(self.decide(request), dc.REQUEST_EXPIRED)
        self.assertEqual(self.lines(), before)
        self.assertEqual(self.find(request).code, dc.NO_DECISION)

    def test_the_last_second_before_expiry(self):
        request = self.asked(ttl=HOUR)
        self.clock.now = START + HOUR - 1
        self.assertTrue(self.decide(request).ok)

    def test_the_default_is_72_hours(self):
        request = self.asked()
        self.clock.now = START + 72 * HOUR - 1
        self.assertTrue(self.decide(request).ok)
        late = self.asked(generation=2)
        self.clock.now += 72 * HOUR
        self.refused(self.decide(late), dc.REQUEST_EXPIRED)

    def test_n4_a_clock_set_back_after_a_later_record(self):
        request = self.asked(ttl=HOUR)
        self.clock.now = START + 2 * HOUR
        self.plan('TST-2')
        later = self.asked(ticket='TST-2')       # a record after the expiry
        self.clock.now = START + 60              # the clock is set back
        self.refused(self.decide(request), dc.REQUEST_EXPIRED)
        self.assertEqual(self.logs, [])
        # The next record is marked, and its own time is the clock's.
        made = self.decide(later)
        self.assertTrue(made.ok, made.code)
        self.assertIs(made.record['ext'][lg.CLOCK_BACK], True)
        self.assertEqual(made.record['ts'], lf.format_ts(START + 60))
        self.assertIn(f"WARN clock-back seq={made.record['seq']}",
                      lg.verify(self.root)[1])

    def test_n4_a_new_request_under_a_clock_set_back_expires_from_the_last_record(self):
        self.asked(ttl=HOUR)
        self.clock.now = START + 2 * HOUR
        self.plan('TST-2')
        self.asked(ticket='TST-2')
        self.clock.now = START + 60
        self.plan('TST-3')
        made = self.asked(ticket='TST-3', ttl=HOUR)
        self.assertEqual(made['expires'], lf.format_ts(START + 3 * HOUR))

    def test_the_limit_with_no_later_record(self):
        # Stated in the docs: with no record after the expiry, a clock
        # set back makes the request open again.
        request = self.asked(ttl=HOUR)
        self.clock.now = START + 2 * HOUR
        self.refused(self.decide(request), dc.REQUEST_EXPIRED)
        self.clock.now = START + 60
        self.assertTrue(self.decide(request).ok)

    def test_the_24_hour_forward_bound(self):
        # One record written under a clock that ran 30 days ahead. Later
        # requests are not all expired at once: past 24 hours the clock
        # is used, and the log says so.
        request = self.asked(ttl=HOUR)
        self.clock.now = START + 30 * 24 * HOUR
        self.plan('TST-2')
        self.asked(ticket='TST-2')
        self.clock.now = START + 60
        made = self.decide(request)
        self.assertTrue(made.ok, made.code)
        self.assertEqual(len(self.logs), 1)
        self.assertIn('ledger-clock-ahead', self.logs[0])
        self.assertIn(lf.format_ts(START + 30 * 24 * HOUR), self.logs[0])

    def test_a_decision_is_never_written_after_the_expiry(self):
        # The clock moves while the content is read again: the record's
        # time would be after `expires`, and such a record stands for
        # nothing.
        request = self.asked(ttl=HOUR)
        compute = self.compute()

        def slow():
            found = compute()
            self.clock.now = START + HOUR + 1
            return found

        self.clock.now = START + HOUR - 1
        before = self.ledger.seq
        self.refused(self.decide(request, compute=slow), dc.REQUEST_EXPIRED)
        self.assertEqual(self.ledger.seq, before)
        # One that ends in time is written, and agrees with its request.
        self.clock.now = START + HOUR - 1
        made = self.decide(request)
        self.assertTrue(made.ok, made.code)
        self.assertTrue(dc._tied(self.ledger.index, made.record))

    def test_the_clock_ahead_line_is_written_once_per_last_record(self):
        for ticket in ('TST-2', 'TST-3', 'TST-4'):
            self.plan(ticket)
            self.asked(ticket=ticket)
        self.clock.now = START + 30 * 24 * HOUR
        self.plan('TST-5')
        self.asked(ticket='TST-5')
        self.clock.now = START + 60
        for _ in range(10):
            code, views = dc.open_requests(self.ledger, [TYPE])
            self.assertEqual((code, len(views)), (dc.OK, 4))
        self.assertEqual(len(self.logs), 1, self.logs)
        # A later record further ahead is another line.
        self.clock.now = START + 60 * 24 * HOUR
        self.plan('TST-6')
        self.asked(ticket='TST-6')
        self.clock.now = START + 60
        dc.open_requests(self.ledger, [TYPE])
        dc.open_requests(self.ledger, [TYPE])
        self.assertEqual(len(self.logs), 2, self.logs)
        self.assertIn(lf.format_ts(START + 60 * 24 * HOUR), self.logs[1])

    def test_the_bound_is_exactly_24_hours(self):
        self.assertEqual(dc.CLOCK_AHEAD_BOUND_SECS, 24 * HOUR)
        for ahead, expired in ((24 * HOUR, True), (24 * HOUR + 1, False)):
            with self.subTest(ahead=ahead):
                shutil.rmtree(self.root)
                os.unlink(self.root + '.head.json')
                self.clock.now = START
                self.logs.clear()
                self.ledger = lg.Ledger(self.root, clock=self.clock,
                                        log=self.logs.append)
                request = self.asked(ttl=HOUR)
                self.clock.now = START + 60 + ahead
                self.plan('TST-2')
                self.asked(ticket='TST-2')
                self.clock.now = START + 60
                made = self.decide(request)
                self.assertEqual(made.code, dc.REQUEST_EXPIRED if expired
                                 else dc.OK)
                self.assertEqual(bool(self.logs), not expired)

    def test_effective_time(self):
        self.asked()
        self.assertEqual(self.ledger.last_ts, START)
        cases = [(START - 10, START), (START, START), (START + 5, START + 5),
                 (START - 24 * HOUR, START), (START - 24 * HOUR - 1,
                                              START - 24 * HOUR - 1)]
        for now, want in cases:
            with self.subTest(now=now - START):
                self.clock.now = now
                self.assertEqual(self.ledger.run_locked(
                    lambda: dc.effective_time(self.ledger)), want)

    def test_expiry_is_computed_and_never_written(self):
        request = self.asked(ttl=HOUR)
        before = self.lines()
        self.clock.now = START + 2 * HOUR
        self.decide(request)
        self.find(request)
        self.assertEqual(self.lines(), before)
        self.assertNotIn(request['request'], self.ledger.index.voids)


# ── 5. Voids ────────────────────────────────────────────────────────────────

class Voids(Base):
    def test_a_void_closes_the_request(self):
        request = self.asked()
        made = dc.void(self.ledger, request['request'], 'cancelled')
        self.assertTrue(made.ok and made.durable and not made.duplicate)
        self.assertEqual((made.record['kind'], made.record['request'],
                          made.record['reason']),
                         ('void', request['request'], 'cancelled'))
        self.assertIsNone(self.ledger.index.open_request(TICKET, TYPE))
        self.refused(self.decide(request), dc.REQUEST_SUPERSEDED)
        after = self.asked()
        self.assertIsNone(after['supersedes'])

    def test_every_known_reason_and_no_other(self):
        for n, reason in enumerate(lf.VOID_REASONS):
            with self.subTest(reason=reason):
                request = self.asked(generation=n)
                self.assertTrue(dc.void(self.ledger, request['request'],
                                        reason).ok)
        request = self.asked(generation=99)
        before = self.lines()
        for reason in ('because', 'Expired', '', None, ['expired']):
            with self.subTest(reason=reason):
                self.refused(dc.void(self.ledger, request['request'], reason),
                             dc.REASON_UNKNOWN)
        self.assertEqual(self.lines(), before)

    def test_a_second_void_is_the_first(self):
        request = self.asked()
        first = dc.void(self.ledger, request['request'], 'cancelled')
        before = self.lines()
        again = dc.void(self.ledger, request['request'], 'expired')
        self.assertTrue(again.ok and again.duplicate)
        self.assertEqual(again.record, first.record)
        self.assertEqual(self.lines(), before)

    def test_refusals(self):
        before_any = self.lines()
        for request_id in ('f' * 32, None, 7):
            self.refused(dc.void(self.ledger, request_id, 'cancelled'),
                         dc.REQUEST_UNKNOWN)
        self.assertEqual(self.lines(), before_any)
        used = self.asked()
        self.decide(used)
        old = self.asked(generation=2)
        self.asked(generation=3)
        before = self.lines()
        self.refused(dc.void(self.ledger, used['request'], 'cancelled'),
                     dc.REQUEST_USED)
        self.refused(dc.void(self.ledger, old['request'], 'superseded'),
                     dc.REQUEST_SUPERSEDED)
        self.assertEqual(self.lines(), before)

    def test_an_expired_request_may_be_voided_for_clarity(self):
        request = self.asked(ttl=1)
        self.clock.now += 10
        self.assertTrue(dc.void(self.ledger, request['request'],
                                'expired').ok)


# ── 6. Two threads ──────────────────────────────────────────────────────────

class Threads(Base):
    def together(self, *calls):
        barrier = threading.Barrier(len(calls))
        results = [None] * len(calls)

        def run(index, call):
            barrier.wait(10)
            results[index] = call()
        threads = [threading.Thread(target=run, args=(i, call))
                   for i, call in enumerate(calls)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(30)
            self.assertFalse(thread.is_alive())
        return results

    def test_n1_two_requests_for_one_ticket_and_type(self):
        for round_ in range(10):
            with self.subTest(round=round_):
                first, second = self.together(
                    lambda r=round_: self.request(generation=2 * r),
                    lambda r=round_: self.request(generation=2 * r + 1))
                self.assertTrue(first.ok and second.ok)
                records = sorted((first.record, second.record),
                                 key=lambda r: r['seq'])
                self.assertEqual(records[1]['supersedes'],
                                 records[0]['request'])
                index = self.ledger.index
                self.assertEqual(index.open_request(TICKET, TYPE),
                                 records[1])
                still_open = [rid for rid, r in index.requests.items()
                              if rid not in index.superseded
                              and rid not in index.voids
                              and rid not in index.decision_of]
                self.assertEqual(still_open, [records[1]['request']])

    def test_n1_two_calls_for_the_same_content(self):
        first, second = self.together(lambda: self.request(generation=1),
                                      lambda: self.request(generation=1))
        self.assertEqual(first.record, second.record)
        self.assertEqual(sorted([first.duplicate, second.duplicate]),
                         [False, True])
        self.assertEqual(len(self.ledger.index.requests), 1)

    def test_n2_two_decisions_with_different_answers(self):
        for round_ in range(10):
            with self.subTest(round=round_):
                request = self.asked(generation=round_)
                before = len(self.lines())
                results = self.together(
                    lambda: self.decide(request, answer='approve'),
                    lambda: self.decide(request, answer='reject',
                                        operator=dict(OTHER)))
                self.assertEqual(sorted(r.code for r in results),
                                 [dc.OK, dc.REQUEST_USED])
                self.assertEqual(len(self.lines()), before + 1)
                winner = next(r for r in results if r.ok)
                self.assertEqual(
                    self.ledger.index.decision_of[request['request']],
                    winner.record)

    def test_n2_two_writer_objects(self):
        other = lg.Ledger(self.root, clock=self.clock, log=self.logs.append)
        request = self.asked()
        snapshot = request['snapshot']['sha256']
        results = self.together(
            lambda: self.decide(request, answer='approve'),
            lambda: dc.record_decision(
                other, request['request'], 'reject', dict(OTHER), 'slack',
                None, request['content_id'], snapshot, allow, self.compute()))
        self.assertEqual(sorted(r.code for r in results),
                         [dc.OK, dc.REQUEST_USED])


# ── 7. When the ledger cannot write ─────────────────────────────────────────

class LedgerAnswers(Base):
    def test_a_busy_ledger_is_not_a_refusal_of_the_request(self):
        request = self.asked()
        busy = lg.Result(lg.LEDGER_BUSY)
        with mock.patch.object(self.ledger, 'run_locked', return_value=busy):
            self.refused(self.decide(request), lg.LEDGER_BUSY)
            self.refused(self.request(generation=5), lg.LEDGER_BUSY)
            self.refused(dc.void(self.ledger, request['request'],
                                 'cancelled'), lg.LEDGER_BUSY)
            self.refused(self.find(request), lg.LEDGER_BUSY)

    def test_written_but_not_synced_is_a_record(self):
        request = self.asked()
        real = self.ledger.append_locked

        def unsynced(kind, fields, ext=None):
            result = real(kind, fields, ext)
            return lg.Result(lg.LEDGER_WRITTEN_UNSYNCED, result.record,
                             'directory sync failed')
        with mock.patch.object(self.ledger, 'append_locked', unsynced):
            made = self.decide(request)
        self.assertTrue(made.ok)
        self.assertFalse(made.durable)
        self.assertEqual(made.code, lg.LEDGER_WRITTEN_UNSYNCED)
        self.assertEqual(made.record['kind'], 'decision')
        again = self.decide(request)
        self.assertTrue(again.duplicate and again.durable)
        self.assertEqual(again.record, made.record)

    def test_a_failed_write_is_no_record(self):
        request = self.asked()
        failed = lg.Result(lg.LEDGER_WRITE_FAILED, detail='record: No space')
        with mock.patch.object(self.ledger, 'append_locked',
                               return_value=failed):
            self.refused(self.decide(request), lg.LEDGER_WRITE_FAILED)
        self.assertTrue(self.decide(request).ok)

    def test_outcome_unknown_then_the_same_call_finds_the_record(self):
        # The record is in the file and the caller was told "unknown".
        # The same call again reads the ledger first and gets the record
        # as a repeat: one decision, not two.
        request = self.asked()
        real = self.ledger.append_locked

        def unknown(kind, fields, ext=None):
            result = real(kind, fields, ext)
            self.assertTrue(result.ok)
            return lg.Result(lg.LEDGER_OUTCOME_UNKNOWN,
                             detail='head: I/O error')
        with mock.patch.object(self.ledger, 'append_locked', unknown):
            made = self.decide(request)
        self.refused(made, lg.LEDGER_OUTCOME_UNKNOWN)
        before = self.lines()
        again = self.decide(request)
        self.assertTrue(again.ok and again.duplicate)
        self.assertEqual(self.lines(), before)
        # And for a request: the call again returns the adopted one.
        with mock.patch.object(self.ledger, 'append_locked', unknown):
            lost = self.request(generation=7)
        self.refused(lost, lg.LEDGER_OUTCOME_UNKNOWN)
        count = len(self.lines())
        found = self.request(generation=7)
        self.assertTrue(found.ok and found.duplicate)
        self.assertEqual(len(self.lines()), count)

    def test_no_ext_key_of_the_writer_is_used(self):
        request = self.asked()
        self.assertFalse([key for key in request['ext']
                          if key.startswith('_')])
        text = (FLEET / 'fleetd' / 'decisions.py').read_text()
        self.assertNotIn("'_", text)


class Words(unittest.TestCase):
    def test_the_rule_layer_uses_the_format_s_tables(self):
        # The rule layer's types: the format's known words, plus the types
        # only a policy record carries (control-recorded-facts).
        self.assertEqual(set(cid.TYPE_SCHEMES), set(dc.TYPES))
        self.assertEqual(dc.TYPES, lf.TYPES + ('phase-spawn',))
        self.assertEqual(dc.POLICY_ONLY_TYPES, ('phase-spawn',))
        self.assertIn(lf.POLICY_CHANNEL, lf.CHANNELS)
        self.assertEqual(set(dc.ASSURANCE_RANK), {'cooperative', 'enforced'})



# ── control-recorded-facts slice 1: policy records and one-lock decisions ──

def position_compute(ticket=TICKET, position='STEP_5#1', plan_id=None):
    facts = {'ticket': ticket, 'position': position, 'plan_id': plan_id}
    return lambda: cid.compute(ticket, 'phase-spawn', 'position-v1',
                               fetch=lambda *_: dict(facts), display=False)


class RecordPolicy(Base):

    def policy(self, **kwargs):
        kwargs.setdefault('compute', position_compute())
        kwargs.setdefault('rule', 'phase-dispatch')
        return dc.record_policy(self.ledger, TICKET, 'phase-spawn', **kwargs)

    def test_a_phase_spawn_policy_record(self):
        made = self.policy(generation=3, position='STEP_5#1')
        self.assertTrue(made.ok, (made.code, made.detail))
        self.assertFalse(made.duplicate)
        record = made.record
        self.assertEqual(record['kind'], 'policy')
        self.assertEqual(record['type'], 'phase-spawn')
        self.assertEqual(record['scheme'], 'position-v1')
        self.assertEqual(record['answer'], 'allow')
        self.assertEqual(record['rule'], 'phase-dispatch')
        self.assertEqual(record['content'], {
            'ticket': TICKET, 'position': 'STEP_5#1', 'plan_id': None})
        self.assertEqual(record['content_id'], lf.content_id(
            TICKET, 'phase-spawn', 'position-v1', record['content']))
        # display=False: no display copy is stored, so no blob is named.
        self.assertEqual(record['ext'][lg.BLOBS_KEY], [])

    def test_the_same_spawn_twice_is_one_record(self):
        first = self.policy(generation=3, position='STEP_5#1')
        again = self.policy(generation=3, position='STEP_5#1')
        self.assertTrue(again.duplicate)
        self.assertEqual(again.record['seq'], first.record['seq'])
        other = self.policy(generation=4, position='STEP_5#1')
        self.assertFalse(other.duplicate)
        self.assertEqual(len(lg.open_reader(self.root).records), 3)

    def test_repeat_by_content_id_only(self):
        compute = self.compute()
        first = dc.record_policy(self.ledger, TICKET, TYPE, compute,
                                 'entry-gate', answer='approve',
                                 generation=1,
                                 repeat_by=('scheme', 'content_id', 'answer'))
        again = dc.record_policy(self.ledger, TICKET, TYPE, compute,
                                 'entry-gate', answer='approve',
                                 generation=2,
                                 repeat_by=('scheme', 'content_id', 'answer'))
        self.assertTrue(first.ok and again.duplicate)

    def test_refusals_write_nothing(self):
        cases = [
            (dict(type_='not-a-type'), dc.TYPE_UNKNOWN),
            (dict(repeat_by=('ticket',)), dc.BAD_ARGUMENT),
            (dict(ext=['x']), dc.BAD_ARGUMENT),
        ]
        for kwargs, code in cases:
            type_ = kwargs.pop('type_', 'phase-spawn')
            made = dc.record_policy(self.ledger, TICKET, type_,
                                    position_compute(), 'phase-dispatch',
                                    **kwargs)
            self.assertEqual(made.code, code, kwargs)
        self.assertEqual(len(lg.open_reader(self.root).records), 1)

    def test_find_decision_passes_a_policy_record_over(self):
        compute = self.compute()
        made = dc.record_policy(self.ledger, TICKET, TYPE, compute,
                                'entry-gate', answer='approve')
        self.assertTrue(made.ok)
        identity = made.record['content_id']
        person = dc.find_decision(self.ledger, TICKET, TYPE, 'plan-v1',
                                  identity, 'approve')
        self.assertFalse(person.ok)
        either = dc.find_decision(self.ledger, TICKET, TYPE, 'plan-v1',
                                  identity, 'approve', require_person=False)
        self.assertTrue(either.ok, (either.code, either.detail))

    def test_a_person_cannot_be_asked_about_a_phase_spawn(self):
        made = self.request(type_='phase-spawn', compute=position_compute())
        self.assertEqual(made.code, dc.TYPE_UNKNOWN)


class RequestAndDecide(Base):

    def both(self, **kwargs):
        kwargs.setdefault('compute', self.compute())
        kwargs.setdefault('question', 'approve-plan')
        kwargs.setdefault('options', list(OPTIONS))
        kwargs.setdefault('answer', 'approve')
        kwargs.setdefault('operator', dict(OPERATOR))
        kwargs.setdefault('channel', 'terminal')
        kwargs.setdefault('authorise', allow)
        return dc.request_and_decide(self.ledger, TICKET, TYPE, **kwargs)

    def test_request_and_decision_in_one_hold(self):
        holds = []
        real = self.ledger.run_locked

        def counting(action):
            holds.append(1)
            return real(action)
        with mock.patch.object(self.ledger, 'run_locked', counting):
            made = self.both(ext={'request_by': 'terminal'})
        self.assertTrue(made.ok, (made.code, made.detail))
        self.assertEqual(len(holds), 1)
        self.assertEqual(made.request['kind'], 'request')
        self.assertEqual(made.record['kind'], 'decision')
        self.assertEqual(made.record['request'], made.request['request'])
        self.assertEqual(made.record['ext']['request_by'], 'terminal')
        self.assertEqual(made.record['seq'], made.request['seq'] + 1)
        found = dc.find_decision(self.ledger, TICKET, TYPE, 'plan-v1',
                                 made.record['content_id'], 'approve')
        self.assertTrue(found.ok, (found.code, found.detail))

    def test_an_open_request_is_superseded(self):
        old = self.asked()
        made = self.both()
        self.assertEqual(made.request['supersedes'], old['request'])

    def test_refusals_write_nothing(self):
        before = len(lg.open_reader(self.root).records)
        cases = [
            (dict(authorise=deny), dc.NOT_AUTHORISED),
            (dict(answer='maybe'), dc.ANSWER_INVALID),
            (dict(ttl=0), dc.BAD_ARGUMENT),
            (dict(ext='x'), dc.BAD_ARGUMENT),
        ]
        for kwargs, code in cases:
            self.assertEqual(self.both(**kwargs).code, code, kwargs)
        made = dc.request_and_decide(
            self.ledger, TICKET, 'phase-spawn', position_compute(),
            'q', ['allow'], 'allow', dict(OPERATOR), 'terminal', allow)
        self.assertEqual(made.code, dc.TYPE_UNKNOWN)
        self.assertEqual(len(lg.open_reader(self.root).records), before)

    def test_unreadable_content_writes_nothing(self):
        os.unlink(os.path.join(self.dirs[TICKET], 'simple-fix.md'))
        made = self.both()
        self.assertFalse(made.ok)
        self.assertEqual(len(lg.open_reader(self.root).records), 1)


if __name__ == '__main__':
    unittest.main()
